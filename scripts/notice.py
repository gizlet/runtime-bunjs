#!/usr/bin/env python3
"""Writes NOTICE.md for io.gizlet.runtime-bunjs from gizlet.toml, runtime/upstream.bzl, and Runtime 1 lock."""

import json
import re
import sys
import tomllib
from pathlib import Path


def parse_upstream(path: Path) -> dict[str, str]:
    text = path.read_text(encoding="utf-8")
    raw: dict[str, str] = {}
    for key in (
        "BUN_TAG",
        "BUN_VERSION",
        "BUN_BINARY_ARCHIVE",
        "BUN_BINARY_SHA256",
        "BUN_LICENSE_SHA256",
        "BUN_SOURCE_SHA256",
        "BUN_WEBKIT_REPO",
        "BUN_WEBKIT_COMMIT",
        "BUN_WEBKIT_TREE",
        "BUN_WEBKIT_TAR_SHA256",
        "BUN_TINYCC_COMMIT",
        "BUN_TINYCC_SHA256",
    ):
        match = re.search(rf'^{key}\s*=\s*"([^"]+)"', text, re.M)
        if not match:
            raise ValueError(f"{path}: missing {key}")
        raw[key] = match.group(1)

    tag = raw["BUN_TAG"]
    wk = raw["BUN_WEBKIT_COMMIT"]
    tcc = raw["BUN_TINYCC_COMMIT"]
    raw["BUN_BINARY_URL"] = f"https://github.com/oven-sh/bun/releases/download/{tag}/{raw['BUN_BINARY_ARCHIVE']}"
    raw["BUN_LICENSE_URL"] = f"https://raw.githubusercontent.com/oven-sh/bun/{tag}/LICENSE.md"
    raw["BUN_SOURCE_ARCHIVE"] = f"{tag}.tar.gz"
    raw["BUN_SOURCE_URL"] = f"https://github.com/oven-sh/bun/archive/refs/tags/{tag}.tar.gz"
    raw["BUN_WEBKIT_ARCHIVE"] = f"webkit-{wk[:12]}.tar.gz"
    raw["BUN_TINYCC_ARCHIVE"] = f"tinycc-{tcc[:12]}.tar.gz"
    raw["BUN_TINYCC_URL"] = f"https://github.com/oven-sh/tinycc/archive/{tcc}.tar.gz"
    return raw


def main() -> None:
    if len(sys.argv) != 4:
        sys.exit(f"usage: {sys.argv[0]} PROJECT_DIR VERSION OUTPUT_MD")

    project = Path(sys.argv[1]).resolve()
    version = sys.argv[2]
    output = Path(sys.argv[3])

    spec = tomllib.loads((project / "gizlet.toml").read_text(encoding="utf-8"))
    up = parse_upstream(project / "runtime/upstream.bzl")
    rt1_lock = json.loads((project / "debian/runtime1/packages.lock.json").read_text(encoding="utf-8"))

    pkg = spec["packages"][0]
    mount_names = ", ".join(f"`{name}`" for name in pkg.get("mount_names", []))
    release = f"https://github.com/gizlet/runtime-bunjs/releases/tag/v{version}"

    lines = [
        f"# {spec['name']} ({spec['id']}) {version}: notices",
        "",
        f"This package provides the Gizlet Schema 3 shared runtime `{spec['id']}`",
        f"(entry `{pkg['entry']}`, mount aliases: {mount_names}) for `aarch64-unknown-linux-gnu`,",
        f"validated against Gizlet OS `Runtime 1` Debian `{rt1_lock['suite']}` snapshot",
        f"`{rt1_lock['snapshot']}` (`https://snapshot.debian.org/archive/debian/{rt1_lock['snapshot']}/`).",
        "",
        "## Runtime 1 alignment & excluded libraries",
        "",
        "`runtime.sqfs` ships only the pinned `bin/bun` executable, the statically linked",
        "Rust `bin/gizlet-bun` runner, Runtime 1-aware PATH shims (`libexec/gizlet-bun/path/`),",
        "relative convenience symlinks, and copyright notices.",
        "It bundles **zero** shared libraries and excludes `libc6`, `ld-linux-aarch64.so.1`,",
        "`libm`, `libpthread`, `libdl`, `libstdc++6`, `libgcc_s`, Mesa (`libEGL*`, `libGLES*`,",
        "`libgbm*`, `libdrm*`, `dri/*`), ALSA (`libasound*`), and `libSDL2*`, reusing Gizlet OS",
        "`Runtime 1` at run time via `Runtime 1/bin/gizlet-run` or `Runtime 1/lib/ld-linux-aarch64.so.1`.",
        "",
        "## Upstream & bundled components",
        "",
        f"- **Bun** (`{up['BUN_TAG']}`, v{up['BUN_VERSION']}): MIT License (with statically linked third-party libraries detailed in `licenses/bun-LICENSE.md`)",
        f"  - Release binary: `{up['BUN_BINARY_URL']}`",
        f"  - Binary SHA-256: `{up['BUN_BINARY_SHA256']}`",
        f"  - Verbatim license & third-party notices: `{up['BUN_LICENSE_URL']}` (SHA-256 `{up['BUN_LICENSE_SHA256']}`)",
        f"  - Source archive: `{up['BUN_SOURCE_URL']}` (SHA-256 `{up['BUN_SOURCE_SHA256']}`)",
        "- **JavaScriptCore / WebKit** (statically linked into Bun): LGPL-2 / BSD licenses",
        f"  - Patched upstream repository: `{up['BUN_WEBKIT_REPO']}` (commit `{up['BUN_WEBKIT_COMMIT']}`, tree `{up['BUN_WEBKIT_TREE']}`)",
        f"  - Corresponding source included in `-source.tar` as `upstream/{up['BUN_WEBKIT_ARCHIVE']}` (uncompressed tar SHA-256 `{up['BUN_WEBKIT_TAR_SHA256']}`)",
        "  - Per Bun's `LICENSE.md`, users may modify and relink JavaScriptCore against Bun using",
        "    `git clone https://github.com/oven-sh/WebKit vendor/WebKit`, `bun sync-webkit-source`, and `bun run build:local`.",
        "- **TinyCC** (statically linked into Bun for `bun:ffi`): LGPL-2.1",
        f"  - Source archive: `{up['BUN_TINYCC_URL']}` (SHA-256 `{up['BUN_TINYCC_SHA256']}`)",
        "- **Additional statically linked libraries in Bun** (BoringSSL, Brotli, libarchive, lol-html, lsquic, mimalloc, zstd, simdutf, uSockets, zlib-ng, c-ares, ICU, libjpeg-turbo, libspng, libwebp, Highway, etc.):",
        "  - Full per-component license list and attributions are included verbatim in `licenses/bun-LICENSE.md`",
        "    inside the `.gzl` package and at `/usr/share/doc/bun/copyright` and `/usr/share/licenses/bun/LICENSE.md` inside `runtime.sqfs`.",
        "- **Gizlet `gizlet-bun` runner & Bazel packaging**: MIT License (`https://github.com/gizlet/runtime-bunjs`)",
        "",
        "## Corresponding source",
        "",
        f"The corresponding source archive is attached to {release} as",
        f"`{spec['id']}-{version}-source.tar`, containing the pinned Bun (`{up['BUN_TAG']}`),",
        f"patched JavaScriptCore/WebKit (`{up['BUN_WEBKIT_COMMIT'][:12]}`), and",
        f"TinyCC (`{up['BUN_TINYCC_COMMIT'][:12]}`) source archives, Bun's verbatim `LICENSE.md`,",
        "and this repository's Rust runner source, Bazel rules, and packaging scripts.",
        "",
        "### Runtime 1 ABI baseline packages (not bundled in `runtime.sqfs`)",
        "",
        "| Package | Version |",
        "| --- | --- |",
    ]
    for p in rt1_lock["packages"]:
        if p["name"] in ("libc6", "libgcc-s1", "libstdc++6", "zlib1g"):
            lines.append(f"| {p['name']} | {p['version']} |")

    output.parent.mkdir(parents=True, exist_ok=True)
    output.write_text("\n".join(lines) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
