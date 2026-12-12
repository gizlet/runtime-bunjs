# gizlet/runtime-bunjs

Shared Bun 1.4.5 JavaScript/TypeScript ARM64 runtime (`io.gizlet.runtime-bunjs`) for Gizlet OS.

Built with **Bazel + `@gizlet_os`** as a Schema 3 `kind = "runtime"` package sharing Gizlet OS `Runtime 1` (`Debian forky` snapshot `20261208T000000Z`), with zero bundled `libc6`, Mesa, ALSA, or SDL2 libraries.

## Runner CLI (`bin/gizlet-bun`)

- **Gizlet OS Launcher mode**:
  ```sh
  bin/gizlet-bun run --dir=<app_or_payload_dir> --entry=<relpath> --save=<save_dir> [-- <args...>]
  ```
  Validates `<entry>` is a canonical relative path inside `--dir` (blocking `..` and symlink escapes), points `HOME`, `TMPDIR`, `BUN_INSTALL_CACHE_DIR`, and XDG directories under `<save>` for unprivileged non-root UID 20000+ execution with read-only app directories, and `exec`s `bin/bun` through `Runtime 1/bin/gizlet-run` (falling back to `Runtime 1/lib/ld-linux-aarch64.so.1 --library-path <rt1>/lib`).
- **Direct passthrough mode**:
  Invocations without Gizlet `run --dir=... / --entry=... / --save=...` flags pass all arguments straight through to `bin/bun` against `Runtime 1`.
- Raw `bin/bun` (plus relative `bun`, `bin/bunx`, `usr/bin/bun`, `usr/bin/gizlet-bun` symlinks) is also included inside `runtime.sqfs`.

## Build, Test & Package

```sh
./scripts/dev.sh test     # syntax, Python packaging tests, Rust unit tests, krun VM smoke test
./scripts/dev.sh package  # builds dist/io.gizlet.runtime-bunjs-*.gzl
./scripts/dev.sh smoke    # verifies .gzl CHECKSUMS, manifest, binary parity, and VM smoke test
./scripts/dev.sh sources  # generates dist/sources/*-NOTICE.md and *-source.tar
./scripts/ci.sh           # full CI pipeline
```
