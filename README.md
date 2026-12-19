# gizlet/runtime-bunjs

Shared Bun 1.4.5 JavaScript/TypeScript ARM64 runtime (`io.gizlet.runtime-bunjs`) for Gizlet OS.

It is a Schema 3 `kind = "runtime"` package built with **Bazel + `@gizlet_os`**. `bin/bun` runs on the shared Gizlet OS `Runtime 1` (Debian `forky`), so the package bundles no shared libraries (no `libc6`, Mesa, ALSA or SDL2). The Runtime 1 test fixture follows the same Debian snapshot as gizlet/os `runtime/packages.json`.

Invariants for contributors: [AGENTS.md](AGENTS.md). Cross-repo runner contract: [runtimes.md](https://github.com/gizlet/skill/blob/main/skills/gizlet-dev/references/runtimes.md).

## Using it in an app

Gizlet OS has no system `bun`. A JavaScript or TypeScript app names this runtime as its `runner` and points `entry` at its script:

```toml
[[packages]]
target = "aarch64-unknown-linux-gnu"
tier = "lite"
runner = "github.com/gizlet/runtime-bunjs"
entry = "index.js"
```

Gizlet OS then starts the runner as the app's user:

```sh
bin/gizlet-bun run --dir=<app_or_payload_dir> --entry=<relpath> --save=<save_dir> [-- <args...>]
```

`bin/gizlet-bun` is a static (musl) Rust runner. It:

- requires `--entry` to be a canonical relative path to a regular file inside `--dir` (`..` and symlink escapes are rejected);
- sets the working directory to `--dir` and points `HOME`, `TMPDIR`, `BUN_TMPDIR`, `BUN_INSTALL_CACHE_DIR` and the XDG directories under `--save`, so it works for an unprivileged per-app UID against a read-only app directory;
- prepends `libexec/gizlet-bun/path` to `PATH`, so child `bun`/`bunx` calls (`Bun.spawn(["bun", ...])`, `#!/usr/bin/env bun`) also go through Runtime 1;
- `exec`s `bin/bun` through `<Runtime 1>/bin/gizlet-run`, or `<Runtime 1>/lib/ld-linux-aarch64.so.1 --library-path <Runtime 1>/lib` when that is absent.

Any invocation that is not `run` followed by `--dir`/`--entry`/`--save`, and any call as `bun` or `bunx`, passes its arguments straight through to `bin/bun` on Runtime 1. How Runtime 1 is located and the full environment contract are in [AGENTS.md](AGENTS.md).

The package also declares `mount_names = ["bun.squashfs", "bunjs.squashfs"]`, kept only for compatibility with existing `runtime-pm` ports. New apps use the runner above.

## `runtime.sqfs` contents

| Path | What |
| --- | --- |
| `bin/bun` | Upstream `bun-linux-aarch64` release, pinned by SHA-256 in `runtime/upstream.bzl` |
| `bin/gizlet-bun` | The runner (also shipped at the `.gzl` root as the package `entry`) |
| `libexec/gizlet-bun/path/{bun,bunx,gizlet-bun}` | `PATH` shims to `bin/gizlet-bun` |
| `bun`, `bin/bunx`, `usr/bin/{bun,bunx,gizlet-bun}` | Relative convenience symlinks |
| `usr/share/doc/`, `usr/share/licenses/bun/` | Bun and repository license notices |

## Build, test and package

```sh
./scripts/dev.sh build    # Bazel build of the runner, runtime.sqfs and Bun license
./scripts/dev.sh test     # syntax checks, Python packaging tests, Rust unit tests, krun VM smoke test
./scripts/dev.sh package  # builds dist/io.gizlet.runtime-bunjs-*.gzl
./scripts/dev.sh smoke    # verifies the .gzl CHECKSUMS, manifest and binary parity, then the VM smoke test
./scripts/dev.sh sources  # writes dist/sources/*-NOTICE.md and *-source.tar
./scripts/ci.sh           # full CI pipeline
```
