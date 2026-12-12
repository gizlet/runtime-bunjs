#!/bin/bash
# Smoke verification for io.gizlet.runtime-bunjs inside the krun VM / namespace:
#   1. Unpacks runtime.sqfs and asserts zero duplicate libc6 / Mesa / ALSA / SDL2.
#   2. Verifies bin/gizlet-bun (static AArch64 ELF) matches outer binary, and bin/bun
#      resolves all dynamic symbols cleanly against Runtime 1 (Debian forky 20261208T000000Z).
#   3. Verifies direct passthrough mode (--version, -e, bun run with app flags named --dir/--entry/--save).
#   4. Runs bin/gizlet-bun run --dir=... --entry=... --save=... under unprivileged
#      non-root UID 20001 / GID 20001 with --no-new-privs and read-only app dir:
#        - JS + TS execution
#        - File I/O in GIZLET_SAVE_DIR (and read-only app dir enforcement)
#        - Local HTTP server + fetch round-trip on 127.0.0.1
#        - Runtime 1 glibc mapping verified via /proc/self/maps
#        - Spawned child `Bun.spawnSync(["bun", ...])` and `#!/usr/bin/env bun` both route
#          through Runtime 1 via `libexec/gizlet-bun/path` (verified via child `/proc/self/maps`)
#        - Pass-through CLI args after `--` (including `--version`)
#        - Both direct ld-linux-aarch64.so.1 fallback and Runtime 1 bin/gizlet-run path
#        - Exit code propagation (42)
#   5. Rejects `..`, absolute, and symlink-escape entry traversal without running target.
set -euo pipefail

sqfs=$1
rt1_tar=$2
outer_runner=$3

work=$(mktemp -d "${TEST_TMPDIR:-/tmp}/bun-smoke.XXXXXX")
cleanup() {
    chmod -R u+w "$work" 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT
chmod 0755 "$work"

step() { printf '==> %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

# Ensure loopback interface is up inside libkrun microVM for local HTTP tests.
if [ -x /bin/busybox ]; then
    /bin/busybox ip link set lo up 2>/dev/null || true
fi

step "Unpack runtime.sqfs and Runtime 1 fixture"
rootfs="$work/rootfs"
rt1="$work/rt1"
mkdir -p "$rt1"
unsquashfs -q -no-xattrs -d "$rootfs" "$sqfs"
tar -xzf "$rt1_tar" -C "$rt1"
chmod -R a+rX "$rootfs" "$rt1"

step "Verify runtime.sqfs invariants and zero duplicate system libraries"
forbidden=$(find "$rootfs" \( \( -type f -o -type l \) \( \
    -name 'libc.so*' -o -name 'ld-linux-aarch64.so*' -o \
    -name 'libm.so*' -o -name 'libmvec.so*' -o -name 'libpthread.so*' -o \
    -name 'libdl.so*' -o -name 'librt.so*' -o -name 'libresolv.so*' -o \
    -name 'libstdc++*' -o -name 'libgcc_s*' -o \
    -name 'libEGL*' -o -name 'libGLES*' -o -name 'libGLX*' -o \
    -name 'libOpenGL*' -o -name 'libGLdispatch*' -o -name 'libglvnd*' -o \
    -name 'libgbm*' -o -name 'libdrm*' -o -name 'libgallium*' -o \
    -name 'libglapi*' -o -name 'libLLVM*' -o \
    -name 'libasound*' -o -name 'libSDL2*' -o -name 'libSDL3*' -o -name 'libSDL*' -o \
    -name '*.so' -o -name '*.so.*' \
\) \) -o -type d -name 'dri' -o -type d -name 'gconv' -o -type d -name 'alsa-lib')
[ -z "$forbidden" ] || fail "forbidden libraries in runtime.sqfs: $forbidden"

abs_links=$(find "$rootfs" -type l -lname '/*')
[ -z "$abs_links" ] || fail "absolute symlinks in runtime.sqfs: $abs_links"

for req in \
    bun \
    bin/bun \
    bin/bunx \
    bin/gizlet-bun \
    libexec/gizlet-bun/path/bun \
    libexec/gizlet-bun/path/bunx \
    libexec/gizlet-bun/path/gizlet-bun \
    usr/bin/bun \
    usr/bin/bunx \
    usr/bin/gizlet-bun \
    usr/share/doc/bun/copyright \
    usr/share/licenses/bun/LICENSE.md \
    usr/share/doc/runtime-bunjs/copyright; do
    [ -e "$rootfs/$req" ] || fail "missing $req in runtime.sqfs"
done

cmp -s "$outer_runner" "$rootfs/bin/gizlet-bun" || fail "outer bin/gizlet-bun differs from runtime.sqfs"
readelf -h "$rootfs/bin/gizlet-bun" | grep -q 'Machine:.*AArch64' || fail "bin/gizlet-bun not AArch64"
if readelf -lW "$rootfs/bin/gizlet-bun" | grep -q 'INTERP'; then
    fail "bin/gizlet-bun must be statically linked"
fi

step "Verify zero unresolved dynamic symbols in bin/bun against Runtime 1"
ld_out=$("$rt1/lib/ld-linux-aarch64.so.1" --library-path "$rt1/lib" --list "$rootfs/bin/bun" 2>&1) || {
    echo "$ld_out" >&2
    fail "ld-linux-aarch64.so.1 --list failed for bin/bun"
}
echo "$ld_out"
if printf '%s\n' "$ld_out" | grep -q 'not found'; then
    fail "unresolved dynamic symbols in bin/bun"
fi
for needed in libc.so.6 libm.so.6 libdl.so.2 libpthread.so.0; do
    printf '%s\n' "$ld_out" | grep -Fq "$needed => $rt1/lib/" || \
        fail "bin/bun did not resolve $needed from Runtime 1 ($rt1/lib)"
done

step "Verify direct passthrough mode"
ver_sibling=$(GIZLET_RUNTIME_1="$rt1" "$rootfs/bin/gizlet-bun" --version)
echo "Bun version (sibling): $ver_sibling"
[ "$ver_sibling" = "1.4.5" ] || fail "unexpected Bun version: $ver_sibling"

eval_out=$(GIZLET_RUNTIME_1="$rt1" GIZLET_RUNNER_ROOT="$rootfs" "$outer_runner" -e 'console.log(6 * 7)')
[ "$eval_out" = "42" ] || fail "expected 42 from -e, got: $eval_out"

step "Prepare read-only app directory and UID 20001 save directory"
app_dir="$work/app"
save_dir="$work/save"
outside_js="$work/outside.js"
mkdir -p "$app_dir/sub" "$save_dir"

cat > "$outside_js" <<'EOF'
import { writeFileSync } from "node:fs";
writeFileSync(process.env.GIZLET_SAVE_DIR + "/pwned.txt", "ESCAPED\n");
console.log("SHOULD_NOT_RUN");
EOF
chmod 0644 "$outside_js"

cat > "$app_dir/sub/helper.ts" <<'EOF'
export interface Greeting {
  runtime: string;
  answer: number;
}

export function buildGreeting(name: string): Greeting {
  return { runtime: `bun:${name}`, answer: 6 * 7 };
}
EOF

cat > "$app_dir/sub/tool.ts" <<'EOF'
console.log("TOOL_ARGS", JSON.stringify(process.argv.slice(2)));
EOF

cat > "$app_dir/sub/shebang.js" <<'EOF'
#!/usr/bin/env bun
import { readFileSync } from "node:fs";
const rt1 = process.env.GIZLET_RUNTIME_1;
const maps = readFileSync("/proc/self/maps", "utf8");
if (!maps.includes(`${rt1}/lib/libc.so.6`)) {
  throw new Error(`shebang bun did not map Runtime 1 libc from ${rt1}/lib/libc.so.6`);
}
console.log("SHEBANG_RT1_OK", process.argv.slice(2).join(","));
EOF

cat > "$app_dir/index.js" <<'EOF'
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { buildGreeting } from "./sub/helper.ts";

const uid = process.getuid();
const gid = process.getgid();
if (uid !== 20001 || gid !== 20001) {
  throw new Error(`expected uid/gid 20001, got ${uid}:${gid}`);
}

const saveDir = process.env.GIZLET_SAVE_DIR;
if (!saveDir) throw new Error("GIZLET_SAVE_DIR missing");
for (const key of ["HOME", "TMPDIR", "BUN_INSTALL_CACHE_DIR", "XDG_CACHE_HOME"]) {
  const val = process.env[key] || "";
  if (!val.startsWith(saveDir + "/")) {
    throw new Error(`${key}=${val} is not inside GIZLET_SAVE_DIR=${saveDir}`);
  }
}

// Verify Runtime 1's glibc is mapped in this Bun process.
const rt1 = process.env.GIZLET_RUNTIME_1;
const maps = readFileSync("/proc/self/maps", "utf8");
if (!maps.includes(`${rt1}/lib/libc.so.6`)) {
  throw new Error(`process did not map Runtime 1 libc from ${rt1}/lib/libc.so.6`);
}

// Verify PATH resolves `bun` to the Runtime 1-aware shim, never raw bin/bun.
const whichBun = Bun.which("bun") || "";
if (!whichBun.endsWith("/libexec/gizlet-bun/path/bun")) {
  throw new Error(`expected Bun.which("bun") to resolve shim, got ${whichBun}`);
}

// Verify spawned `bun` subprocess routes through Runtime 1 (not host glibc).
const child = Bun.spawnSync([
  "bun",
  "-e",
  'import { readFileSync } from "node:fs"; const rt1 = process.env.GIZLET_RUNTIME_1; const m = readFileSync("/proc/self/maps", "utf8"); if (!m.includes(rt1 + "/lib/libc.so.6")) { process.exit(91); } console.log("CHILD_BUN_RT1_OK");',
]);
if (child.exitCode !== 0 || !child.stdout.toString().includes("CHILD_BUN_RT1_OK")) {
  throw new Error(`spawned bun failed: rc=${child.exitCode} out=${child.stdout.toString()} err=${child.stderr.toString()}`);
}

// Verify `#!/usr/bin/env bun` script routes through Runtime 1 as well.
const shebang = Bun.spawnSync([join(process.cwd(), "sub/shebang.js"), "one", "two"]);
if (shebang.exitCode !== 0 || !shebang.stdout.toString().includes("SHEBANG_RT1_OK one,two")) {
  throw new Error(`shebang bun failed: rc=${shebang.exitCode} out=${shebang.stdout.toString()} err=${shebang.stderr.toString()}`);
}

// Verify read-only app directory rejects writes.
let appDirReadOnly = false;
try {
  writeFileSync(join(process.cwd(), "should-fail.txt"), "nope");
} catch (err) {
  appDirReadOnly = err && (err.code === "EACCES" || err.code === "EROFS");
}
if (!appDirReadOnly) {
  throw new Error("expected read-only app dir to reject write under UID 20001");
}

// File I/O inside GIZLET_SAVE_DIR + TypeScript helper.
const greeting = buildGreeting("gizlet");
const saveFile = join(saveDir, "state.json");
const payload = {
  uid,
  gid,
  greeting,
  args: process.argv.slice(2),
};
writeFileSync(saveFile, JSON.stringify(payload, null, 2));
const roundTrip = JSON.parse(readFileSync(saveFile, "utf8"));
if (roundTrip.greeting.answer !== 42) {
  throw new Error(`unexpected roundTrip: ${JSON.stringify(roundTrip)}`);
}

// Local HTTP server + fetch round-trip on 127.0.0.1.
const server = Bun.serve({
  hostname: "127.0.0.1",
  port: 0,
  fetch(req) {
    const url = new URL(req.url);
    return Response.json({
      ok: true,
      path: url.pathname,
      query: url.searchParams.get("k"),
      runtime: greeting.runtime,
    });
  },
});

try {
  const res = await fetch(`http://127.0.0.1:${server.port}/ping?k=gizlet`);
  if (!res.ok) throw new Error(`HTTP status ${res.status}`);
  const body = await res.json();
  if (!body.ok || body.path !== "/ping" || body.query !== "gizlet") {
    throw new Error(`unexpected HTTP body: ${JSON.stringify(body)}`);
  }
  writeFileSync(join(saveDir, "http.json"), JSON.stringify(body));
} finally {
  server.stop(true);
}

console.log("BUN_RUNNER_SMOKE_OK", JSON.stringify(process.argv.slice(2)));
EOF

cat > "$app_dir/sub/exit42.ts" <<'EOF'
const code: number = 40 + 2;
console.log(`EXITING_${code}`);
process.exit(code);
EOF

ln -s "$outside_js" "$app_dir/escape_link.js"

# Lock app_dir strictly read-only (root-owned 0555/0444, shebang script 0555)
# and save_dir owned by UID 20001 (0700).
find "$app_dir" -type f -exec chmod 0444 {} +
chmod 0555 "$app_dir/sub/shebang.js"
find "$app_dir" -type d -exec chmod 0555 {} +
chown -R 20001:20001 "$save_dir"
chmod 0700 "$save_dir"

# Copy outer runner to a world-executable path accessible to UID 20001.
pkg_entry="$work/pkg/bin/gizlet-bun"
mkdir -p "$work/pkg/bin"
install -m 0755 "$outer_runner" "$pkg_entry"
chmod -R a+rX "$work/pkg"

step "Run Gizlet runner mode as non-root UID 20001 with NoNewPrivileges (ld.so path)"
run_out=$(setpriv --reuid=20001 --regid=20001 --clear-groups --no-new-privs \
    env -i \
        PATH=/usr/bin:/bin \
        HOME=/home \
        TMPDIR=/nonexistent \
        GIZLET_APP_ID=io.test.bun-smoke \
        GIZLET_APP_DIR="$app_dir" \
        GIZLET_SAVE_DIR="$save_dir" \
        GIZLET_RUNTIME_1="$rt1" \
        GIZLET_RUNNER_ROOT="$rootfs" \
        GIZLET_RUNTIMES_JSON='[]' \
        "$pkg_entry" run \
            --dir="$app_dir" \
            --entry="index.js" \
            --save="$save_dir" \
            -- --version --flag=ok "hello world")
echo "$run_out"
printf '%s\n' "$run_out" | grep -Fq 'BUN_RUNNER_SMOKE_OK ["--version","--flag=ok","hello world"]' || \
    fail "unexpected runner output: $run_out"
[ -f "$save_dir/state.json" ] || fail "missing state.json in save dir"
[ -f "$save_dir/http.json" ] || fail "missing http.json in save dir"
[ -d "$save_dir/home" ] && [ -d "$save_dir/tmp" ] && [ -d "$save_dir/cache/bun" ] || \
    fail "missing writable HOME/TMPDIR/BUN_INSTALL_CACHE_DIR under save dir"

step "Verify direct passthrough 'bun run tool.ts --dir=assets --entry=a --save=b' as UID 20001"
pt_out=$(setpriv --reuid=20001 --regid=20001 --clear-groups --no-new-privs \
    env -i \
        PATH=/usr/bin:/bin \
        HOME="$save_dir/home" \
        TMPDIR="$save_dir/tmp" \
        GIZLET_RUNTIME_1="$rt1" \
        GIZLET_RUNNER_ROOT="$rootfs" \
        "$pkg_entry" run "$app_dir/sub/tool.ts" --dir=assets --entry=a --save=b)
echo "$pt_out"
printf '%s\n' "$pt_out" | grep -Fq 'TOOL_ARGS ["--dir=assets","--entry=a","--save=b"]' || \
    fail "passthrough run tool.ts with --dir/--entry/--save failed: $pt_out"

step "Verify Runtime 1 bin/gizlet-run execution path under UID 20001"
rt1_with_run="$work/rt1-with-run"
cp -a "$rt1" "$rt1_with_run"
mkdir -p "$rt1_with_run/bin"
cat > "$rt1_with_run/bin/gizlet-run" <<EOF
#!/bin/sh
set -eu
printf 'used-gizlet-run\n' > "\$GIZLET_SAVE_DIR/gizlet-run.marker"
exec "$rt1_with_run/lib/ld-linux-aarch64.so.1" --library-path "$rt1_with_run/lib" "\$@"
EOF
chmod 0755 "$rt1_with_run/bin/gizlet-run"
chmod -R a+rX "$rt1_with_run"

save_dir_run="$work/save-run"
mkdir -p "$save_dir_run"
chown 20001:20001 "$save_dir_run"
chmod 0700 "$save_dir_run"

run2_out=$(setpriv --reuid=20001 --regid=20001 --clear-groups --no-new-privs \
    env -i \
        PATH=/usr/bin:/bin \
        HOME=/home \
        GIZLET_APP_ID=io.test.bun-smoke \
        GIZLET_APP_DIR="$app_dir" \
        GIZLET_SAVE_DIR="$save_dir_run" \
        GIZLET_RUNTIME_1="$rt1_with_run" \
        GIZLET_RUNNER_ROOT="$rootfs" \
        "$pkg_entry" run --dir="$app_dir" --entry="index.js" --save="$save_dir_run" -- alpha)
printf '%s\n' "$run2_out" | grep -Fq 'BUN_RUNNER_SMOKE_OK ["alpha"]' || \
    fail "gizlet-run path failed: $run2_out"
[ -f "$save_dir_run/gizlet-run.marker" ] || fail "expected Runtime 1 bin/gizlet-run to be invoked"

step "Verify TypeScript entry and exact exit code propagation (42)"
set +e
exit_out=$(setpriv --reuid=20001 --regid=20001 --clear-groups --no-new-privs \
    env -i \
        PATH=/usr/bin:/bin \
        HOME=/home \
        GIZLET_RUNTIME_1="$rt1" \
        GIZLET_RUNNER_ROOT="$rootfs" \
        "$pkg_entry" run --dir="$app_dir" --entry="sub/exit42.ts" --save="$save_dir" 2>&1)
exit_rc=$?
set -e
echo "exit42 output: $exit_out (rc=$exit_rc)"
[ "$exit_rc" -eq 42 ] || fail "expected exit code 42, got $exit_rc"
printf '%s\n' "$exit_out" | grep -Fq 'EXITING_42' || fail "missing EXITING_42 output"

step "Verify path traversal and symlink escape rejection"
for bad_entry in "../outside.js" "sub/../../outside.js" "/etc/passwd" "./index.js" "escape_link.js"; do
    set +e
    bad_out=$(setpriv --reuid=20001 --regid=20001 --clear-groups --no-new-privs \
        env -i \
            PATH=/usr/bin:/bin \
            HOME=/home \
            GIZLET_SAVE_DIR="$save_dir" \
            GIZLET_RUNTIME_1="$rt1" \
            GIZLET_RUNNER_ROOT="$rootfs" \
            "$pkg_entry" run --dir="$app_dir" --entry="$bad_entry" --save="$save_dir" 2>&1)
    bad_rc=$?
    set -e
    echo "rejected $bad_entry (rc=$bad_rc): $bad_out"
    [ "$bad_rc" -ne 0 ] || fail "expected failure for --entry=$bad_entry"
done
[ ! -e "$save_dir/pwned.txt" ] || fail "outside.js was executed despite traversal check!"

echo "smoke_bun.sh: all checks passed"
