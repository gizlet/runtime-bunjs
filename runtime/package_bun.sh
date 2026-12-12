#!/bin/sh
# Packs bin/bun, bin/gizlet-bun, Runtime 1-aware PATH shims, relative symlinks,
# and license notices into a deterministic runtime.sqfs with zero duplicate
# libc6 / Mesa / ALSA / SDL2.
set -eu

out=$1
root=/tmp/runtime-root
mkdir -p \
    "$root/bin" \
    "$root/libexec/gizlet-bun/path" \
    "$root/usr/bin" \
    "$root/usr/share/doc/bun" \
    "$root/usr/share/doc/runtime-bunjs" \
    "$root/usr/share/licenses/bun"

# Keep raw Bun ELF binary at bin/bun and static Rust runner at bin/gizlet-bun.
install -m 0755 /in/bun "$root/bin/bun"
install -m 0755 /in/gizlet-bun "$root/bin/gizlet-bun"

# Dedicated Runtime 1-aware PATH shim directory prepended by gizlet-bun so
# child `bun`/`bunx`/`gizlet-bun` invocations (e.g. `Bun.spawn(["bun", ...])`
# and `#!/usr/bin/env bun`) always route through gizlet-bun + Runtime 1 instead
# of directly executing raw bin/bun with the host system ELF interpreter.
ln -s ../../../bin/gizlet-bun "$root/libexec/gizlet-bun/path/bun"
ln -s ../../../bin/gizlet-bun "$root/libexec/gizlet-bun/path/bunx"
ln -s ../../../bin/gizlet-bun "$root/libexec/gizlet-bun/path/gizlet-bun"

# Relative convenience symlinks inside runtime.sqfs.
ln -s bin/bun "$root/bun"
ln -s gizlet-bun "$root/bin/bunx"
ln -s ../../bin/gizlet-bun "$root/usr/bin/bun"
ln -s ../../bin/gizlet-bun "$root/usr/bin/bunx"
ln -s ../../bin/gizlet-bun "$root/usr/bin/gizlet-bun"

# License and copyright notices.
install -m 0644 /in/bun-LICENSE.md "$root/usr/share/doc/bun/copyright"
install -m 0644 /in/bun-LICENSE.md "$root/usr/share/licenses/bun/LICENSE.md"
install -m 0644 /in/repo-LICENSE "$root/usr/share/doc/runtime-bunjs/copyright"

# Verify binary architectures and linking invariants.
readelf -h "$root/bin/gizlet-bun" | grep -q 'Machine:.*AArch64' || {
    echo "ERROR: bin/gizlet-bun is not an AArch64 ELF" >&2
    exit 1
}
if readelf -lW "$root/bin/gizlet-bun" | grep -q 'INTERP'; then
    echo "ERROR: bin/gizlet-bun must be statically linked" >&2
    exit 1
fi

readelf -h "$root/bin/bun" | grep -q 'Machine:.*AArch64' || {
    echo "ERROR: bin/bun is not an AArch64 ELF" >&2
    exit 1
}
if readelf -dW "$root/bin/bun" | grep -qE '\((RPATH|RUNPATH)\)'; then
    echo "ERROR: unexpected RPATH/RUNPATH in bin/bun:" >&2
    readelf -dW "$root/bin/bun" | grep -E '\((RPATH|RUNPATH)\)' >&2
    exit 1
fi

# Assert zero forbidden system libraries or shared objects exist in runtime.sqfs.
forbidden=$(find "$root" \( \( -type f -o -type l \) \( \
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
if [ -n "$forbidden" ]; then
    echo "ERROR: forbidden system or shared libraries present in runtime.sqfs:" >&2
    echo "$forbidden" >&2
    exit 1
fi

abs_links=$(find "$root" -type l -lname '/*')
[ -z "$abs_links" ] || { echo "ERROR: absolute symlinks in runtime.sqfs: $abs_links" >&2; exit 1; }

epoch=$SOURCE_DATE_EPOCH
find "$root" -exec touch -h -d "@$epoch" {} +
unset SOURCE_DATE_EPOCH
mkdir -p "$(dirname "/out/$out")"
mksquashfs "$root" "/out/$out" -comp zstd -b 1M -noappend -no-xattrs -all-root \
    -all-time "$epoch" -mkfs-time "$epoch" -no-progress -quiet
