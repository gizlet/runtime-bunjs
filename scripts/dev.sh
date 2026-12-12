#!/bin/sh
set -eu

cd "$(dirname "$0")/.."
project=$PWD
dist=${GIZLET_DIST:-"$project/dist"}
if [ -z "${PYTHON:-}" ]; then
    for cand in python3 python3.14 python3.13 python3.12 python3.11 /opt/homebrew/bin/python3 /usr/local/bin/python3; do
        if command -v "$cand" >/dev/null 2>&1 && "$cand" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 11) else 1)' 2>/dev/null; then
            python=$cand
            break
        fi
    done
    [ -n "${python:-}" ] || { echo "Python 3.11 or newer is required." >&2; exit 1; }
else
    python=$PYTHON
fi

if [ -n "${BAZEL:-}" ]; then
    bazel=$BAZEL
elif command -v bazel >/dev/null 2>&1; then
    bazel=bazel
elif [ -x /opt/homebrew/bin/bazel ]; then
    bazel=/opt/homebrew/bin/bazel
else
    bazel=bazel
fi

export PATH="$HOME/.cargo/bin:/usr/local/cargo/bin:$PATH"
target=aarch64-unknown-linux-gnu

run_bazel() {
    subcmd=$1
    shift
    if [ -n "${BAZEL_JOBS:-}" ]; then
        "$bazel" "$subcmd" --jobs="$BAZEL_JOBS" "$@"
    else
        "$bazel" "$subcmd" "$@"
    fi
}

case ${1:-} in
    build)
        run_bazel build //runtime:gizlet-bun //runtime:runtime //runtime:bun-license
        ;;
    test)
        sh -n runtime/package_bun.sh bazel/build_runtime1_fixture.sh scripts/dev.sh scripts/ci.sh
        bash -n runtime/smoke_bun.sh
        "$python" -m py_compile scripts/manifest.py scripts/pack.py scripts/notice.py scripts/sources.py scripts/test_packaging.py
        "$python" scripts/test_packaging.py
        run_bazel test --test_output=errors //runtime:gizlet_bun_unit_test //runtime:bun_smoke_test
        run_bazel build //runtime:gizlet-bun //runtime:runtime //runtime:bun-license
        ;;
    package)
        if [ "$#" -gt 2 ] || [ "${2:-$target}" != "$target" ]; then
            echo "This project packages $target." >&2
            exit 2
        fi
        run_bazel build //runtime:gizlet-bun //runtime:runtime //runtime:bun-license
        mkdir -p "$dist"
        staging=$(mktemp -d)
        trap 'rm -rf "$staging"' EXIT
        mkdir -p "$staging/bin" "$staging/licenses"
        install -m 0755 bazel-bin/runtime/gizlet-bun "$staging/bin/gizlet-bun"
        install -m 0644 bazel-bin/runtime/runtime.sqfs "$staging/runtime.sqfs"
        install -m 0644 LICENSE "$staging/LICENSE"
        install -m 0644 LICENSE "$staging/licenses/io.gizlet.runtime-bunjs-MIT.txt"
        install -m 0644 bazel-bin/runtime/bun-LICENSE.md "$staging/licenses/bun-LICENSE.md"
        "$python" scripts/manifest.py gizlet.toml "$staging/manifest.json"
        version=$("$python" -c 'import json, sys; print(json.load(open(sys.argv[1]))["version"])' "$staging/manifest.json")
        "$python" scripts/notice.py "$project" "$version" "$staging/NOTICE.md"
        "$python" scripts/pack.py "$staging" "$dist"
        ;;
    smoke)
        gzl=$(ls -t "$dist"/io.gizlet.runtime-bunjs-*-"$target"-lite.gzl 2>/dev/null | head -n 1 || true)
        [ -n "$gzl" ] || { echo "No .gzl package found in $dist; run '$0 package' first." >&2; exit 2; }
        work=$(mktemp -d)
        trap 'rm -rf "$work"' EXIT
        "$python" -I -m zipfile -e "$gzl" "$work/pkg"
        if command -v sha256sum >/dev/null 2>&1; then
            (cd "$work/pkg" && sha256sum --quiet -c CHECKSUMS)
        else
            (cd "$work/pkg" && shasum -a 256 -c CHECKSUMS >/dev/null)
        fi
        cmp -s "$work/pkg/runtime.sqfs" "$project/bazel-bin/runtime/runtime.sqfs" || {
            echo "Packaged runtime.sqfs differs from bazel-bin/runtime/runtime.sqfs" >&2
            exit 1
        }
        cmp -s "$work/pkg/bin/gizlet-bun" "$project/bazel-bin/runtime/gizlet-bun" || {
            echo "Packaged bin/gizlet-bun differs from bazel-bin/runtime/gizlet-bun" >&2
            exit 1
        }
        [ -f "$work/pkg/NOTICE.md" ] || { echo "Missing NOTICE.md in .gzl" >&2; exit 1; }
        [ -f "$work/pkg/licenses/bun-LICENSE.md" ] || { echo "Missing licenses/bun-LICENSE.md in .gzl" >&2; exit 1; }
        "$python" - "$work/pkg/manifest.json" "$project/gizlet.toml" <<'PY'
import json, sys, tomllib
m = json.loads(open(sys.argv[1]).read())
t = tomllib.loads(open(sys.argv[2]).read())
pkg = t["packages"][0]
assert m["schema"] == 3, m
assert m["kind"] == "runtime", m
assert m["id"] == t["id"] == "io.gizlet.runtime-bunjs", m
assert m["name"] == t["name"], m
assert m["version"] == t["version"], m
assert m["runtime"] == t.get("runtime", 1) == 1, m
assert m["target"] == pkg["target"], m
assert m["tier"] == pkg["tier"], m
assert m["entry"] == pkg["entry"] == "bin/gizlet-bun", m
assert m["rootfs"] == pkg["rootfs"] == "runtime.sqfs", m
assert m["mount_names"] == pkg["mount_names"] == ["bun.squashfs", "bunjs.squashfs"], m
PY
        run_bazel test --test_output=errors //runtime:bun_smoke_test
        echo "Smoke verification passed for $gzl"
        ;;
    sources)
        GIZLET_DIST="$dist" "$python" scripts/sources.py
        ;;
    *)
        echo "Usage: $0 build|test|package [TARGET]|smoke|sources" >&2
        exit 2
        ;;
esac
