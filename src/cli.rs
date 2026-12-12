//! CLI parsing, path validation, and Runtime 1 invocation planning for `gizlet-bun`.

use std::collections::HashMap;
use std::ffi::{OsStr, OsString};
use std::os::unix::ffi::OsStrExt;
use std::path::{Path, PathBuf};

pub const DEFAULT_RUNTIME_1: &str = "/data/device/runtime/1";
pub const RUNTIME_1_CANDIDATES: [&str; 3] = [
    "/run/gizlet-ota-runtime",
    "/data/device/runtime/1-current",
    DEFAULT_RUNTIME_1,
];

pub const USAGE: &str = "\
usage: gizlet-bun run --dir=<dir> --entry=<relpath> --save=<save_dir> [-- <args...>]
       gizlet-bun [bun arguments...]";

/// Relevant environment inputs captured for deterministic testing.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct EnvConfig {
    pub app_id: Option<String>,
    pub app_dir: Option<PathBuf>,
    pub save_dir: Option<PathBuf>,
    pub runtime_1: Option<PathBuf>,
    pub runner_root: Option<PathBuf>,
    pub payload_root: Option<PathBuf>,
    pub path_env: Option<OsString>,
    pub openssl_modules: Option<OsString>,
}

/// Validated Gizlet Launcher invocation (`gizlet-bun run --dir=... --entry=... --save=...`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RunConfig {
    pub dir: PathBuf,
    pub entry: String,
    pub save: PathBuf,
    pub args: Vec<OsString>,
    pub env: EnvConfig,
}

/// Top-level execution mode.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Command {
    /// Gizlet OS Launcher runner protocol (`run --dir=... --entry=... --save=...`).
    Run(Box<RunConfig>),
    /// Direct passthrough to `bin/bun` (preserves all arguments verbatim).
    Passthrough {
        args: Vec<OsString>,
        env: Box<EnvConfig>,
    },
}

/// Resolved executable + arguments to invoke `bin/bun` against Runtime 1.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LoaderInvocation {
    pub program: PathBuf,
    pub args: Vec<OsString>,
    pub openssl_modules: Option<PathBuf>,
}

fn non_empty_str(map: &HashMap<String, OsString>, key: &str) -> Option<String> {
    map.get(key)
        .and_then(|v| v.to_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

fn non_empty_path(map: &HashMap<String, OsString>, key: &str) -> Option<PathBuf> {
    map.get(key)
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
}

pub fn env_config_from_map(map: &HashMap<String, OsString>) -> EnvConfig {
    EnvConfig {
        app_id: non_empty_str(map, "GIZLET_APP_ID"),
        app_dir: non_empty_path(map, "GIZLET_APP_DIR"),
        save_dir: non_empty_path(map, "GIZLET_SAVE_DIR"),
        runtime_1: non_empty_path(map, "GIZLET_RUNTIME_1"),
        runner_root: non_empty_path(map, "GIZLET_RUNNER_ROOT"),
        payload_root: non_empty_path(map, "GIZLET_PAYLOAD_ROOT"),
        path_env: map.get("PATH").filter(|v| !v.is_empty()).cloned(),
        openssl_modules: map.get("OPENSSL_MODULES").filter(|v| !v.is_empty()).cloned(),
    }
}

pub fn env_config_from_process() -> EnvConfig {
    let map: HashMap<String, OsString> = std::env::vars_os()
        .filter_map(|(k, v)| k.into_string().ok().map(|ks| (ks, v)))
        .collect();
    env_config_from_map(&map)
}

fn strip_flag_prefix<'a>(arg: &'a OsStr, prefix: &str) -> Option<&'a OsStr> {
    arg.as_bytes()
        .strip_prefix(prefix.as_bytes())
        .map(OsStr::from_bytes)
}

fn is_gizlet_flag(arg: &OsStr) -> bool {
    let b = arg.as_bytes();
    matches!(b, b"--dir" | b"--entry" | b"--save")
        || b.starts_with(b"--dir=")
        || b.starts_with(b"--entry=")
        || b.starts_with(b"--save=")
}

/// Returns `true` when `args` uses the Gizlet OS Launcher runner protocol
/// (`run` followed by at least one `--dir`, `--entry`, or `--save` flag before `--`).
/// Direct invocations like `gizlet-bun --version`, `gizlet-bun -e ...`, or
/// `gizlet-bun run script.js` return `false` and pass straight through to `bin/bun`.
pub fn is_gizlet_run_invocation(args: &[OsString]) -> bool {
    if args.first().map(|a| a.as_bytes()) != Some(b"run") {
        return false;
    }
    for arg in &args[1..] {
        if arg.as_bytes() == b"--" {
            break;
        }
        if is_gizlet_flag(arg) {
            return true;
        }
    }
    false
}

/// Validates `--entry`: must be a canonical relative POSIX path inside `--dir`
/// with no absolute prefix, backslashes, NUL bytes, colons, empty segments, `.` or `..`.
pub fn validate_entry_relpath(entry: &str) -> Result<String, String> {
    if entry.is_empty() {
        return Err("--entry must not be empty".into());
    }
    if entry.starts_with('/') || entry.contains(['\\', '\0', ':']) {
        return Err(format!("--entry {entry:?} must be a relative POSIX path"));
    }
    for seg in entry.split('/') {
        if seg.is_empty() || seg == "." || seg == ".." {
            return Err(format!(
                "--entry {entry:?} must not contain empty, '.' or '..' segments"
            ));
        }
    }
    Ok(entry.to_string())
}

/// Parses `argv[1..]` into either Gizlet runner mode or direct Bun passthrough mode.
pub fn parse_args(args: &[OsString], env: EnvConfig) -> Result<Command, String> {
    if !is_gizlet_run_invocation(args) {
        return Ok(Command::Passthrough {
            args: args.to_vec(),
            env: Box::new(env),
        });
    }

    let mut dir: Option<PathBuf> = None;
    let mut entry: Option<String> = None;
    let mut save: Option<PathBuf> = None;
    let mut pass_args: Vec<OsString> = Vec::new();

    let rest = &args[1..];
    let mut i = 0;
    while i < rest.len() {
        let arg = &rest[i];
        if arg.as_bytes() == b"--" {
            pass_args.extend(rest[i + 1..].iter().cloned());
            break;
        }
        if let Some(val) = strip_flag_prefix(arg, "--dir=") {
            dir = Some(PathBuf::from(val));
        } else if arg.as_bytes() == b"--dir" {
            i += 1;
            let val = rest.get(i).ok_or("--dir requires a value")?;
            dir = Some(PathBuf::from(val));
        } else if let Some(val) = strip_flag_prefix(arg, "--entry=") {
            let text = val
                .to_str()
                .ok_or("--entry must be valid UTF-8")?
                .to_string();
            entry = Some(text);
        } else if arg.as_bytes() == b"--entry" {
            i += 1;
            let val = rest.get(i).ok_or("--entry requires a value")?;
            let text = val
                .to_str()
                .ok_or("--entry must be valid UTF-8")?
                .to_string();
            entry = Some(text);
        } else if let Some(val) = strip_flag_prefix(arg, "--save=") {
            save = Some(PathBuf::from(val));
        } else if arg.as_bytes() == b"--save" {
            i += 1;
            let val = rest.get(i).ok_or("--save requires a value")?;
            save = Some(PathBuf::from(val));
        } else {
            return Err(format!("unexpected argument {arg:?}\n{USAGE}"));
        }
        i += 1;
    }

    let dir = dir
        .or_else(|| env.payload_root.clone())
        .or_else(|| env.app_dir.clone())
        .filter(|p| !p.as_os_str().is_empty())
        .ok_or_else(|| {
            format!("missing --dir (or GIZLET_PAYLOAD_ROOT / GIZLET_APP_DIR)\n{USAGE}")
        })?;
    let entry_raw = entry.ok_or_else(|| format!("missing --entry\n{USAGE}"))?;
    let entry = validate_entry_relpath(&entry_raw)?;
    let save = save
        .or_else(|| env.save_dir.clone())
        .filter(|p| !p.as_os_str().is_empty())
        .ok_or_else(|| format!("missing --save (or GIZLET_SAVE_DIR)\n{USAGE}"))?;

    Ok(Command::Run(Box::new(RunConfig {
        dir,
        entry,
        save,
        args: pass_args,
        env,
    })))
}

/// Resolves the active Gizlet OS Runtime 1 root.
/// When `GIZLET_RUNTIME_1` is set, uses it strictly; otherwise probes the
/// standard Gizlet OS Runtime 1 mount points in priority order.
pub fn resolve_runtime_1<F>(env_rt1: Option<&Path>, is_file: F) -> PathBuf
where
    F: Fn(&Path) -> bool,
{
    if let Some(rt) = env_rt1.filter(|p| !p.as_os_str().is_empty()) {
        return rt.to_path_buf();
    }
    for cand in RUNTIME_1_CANDIDATES {
        let root = Path::new(cand);
        if is_file(&root.join("bin/gizlet-run"))
            || is_file(&root.join("lib/ld-linux-aarch64.so.1"))
        {
            return root.to_path_buf();
        }
    }
    PathBuf::from(DEFAULT_RUNTIME_1)
}

/// Locates `bin/bun` from `GIZLET_RUNNER_ROOT` (mounted `runtime.sqfs`) or
/// alongside the current executable (`/proc/self/exe`).
pub fn resolve_bun_bin<F>(
    runner_root: Option<&Path>,
    self_exe: Option<&Path>,
    is_file: F,
) -> Result<PathBuf, String>
where
    F: Fn(&Path) -> bool,
{
    let mut candidates = Vec::new();
    if let Some(root) = runner_root.filter(|p| !p.as_os_str().is_empty()) {
        candidates.push(root.join("bin/bun"));
        candidates.push(root.join("bun"));
    }
    if let Some(exe_dir) = self_exe.and_then(Path::parent) {
        candidates.push(exe_dir.join("bun"));
        if let Some(parent) = exe_dir.parent() {
            candidates.push(parent.join("bin/bun"));
        }
    }

    for cand in &candidates {
        if is_file(cand) {
            return Ok(cand.clone());
        }
    }

    let tried = candidates
        .iter()
        .map(|p| p.display().to_string())
        .collect::<Vec<_>>()
        .join(", ");
    Err(format!(
        "could not locate bun binary (checked: {tried}); set GIZLET_RUNNER_ROOT to the mounted runtime.sqfs root"
    ))
}

/// Plans how to execute `bun_bin` against `runtime_1`: prefers `bin/gizlet-run`
/// when present, otherwise invokes `lib/ld-linux-aarch64.so.1 --library-path <rt1>/lib`.
pub fn build_loader_invocation<F>(
    runtime_1: &Path,
    bun_bin: &Path,
    bun_args: &[OsString],
    is_file: F,
) -> Result<LoaderInvocation, String>
where
    F: Fn(&Path) -> bool,
{
    let gizlet_run = runtime_1.join("bin/gizlet-run");
    if is_file(&gizlet_run) {
        let mut args = Vec::with_capacity(1 + bun_args.len());
        args.push(bun_bin.as_os_str().to_os_string());
        args.extend(bun_args.iter().cloned());
        return Ok(LoaderInvocation {
            program: gizlet_run,
            args,
            openssl_modules: None,
        });
    }

    let loader = runtime_1.join("lib/ld-linux-aarch64.so.1");
    if is_file(&loader) {
        let libdir = runtime_1.join("lib");
        let mut args = Vec::with_capacity(3 + bun_args.len());
        args.push(OsString::from("--library-path"));
        args.push(libdir.into_os_string());
        args.push(bun_bin.as_os_str().to_os_string());
        args.extend(bun_args.iter().cloned());
        return Ok(LoaderInvocation {
            program: loader,
            args,
            openssl_modules: Some(runtime_1.join("lib/ossl-modules")),
        });
    }

    Err(format!(
        "Runtime 1 at {} has neither bin/gizlet-run nor lib/ld-linux-aarch64.so.1",
        runtime_1.display()
    ))
}

/// Builds a `PATH` string with `bin_dir` prepended unless already first.
pub fn prepend_path(bin_dir: &Path, existing: Option<&OsStr>) -> OsString {
    let mut out = bin_dir.as_os_str().to_os_string();
    if let Some(prev) = existing.filter(|v| !v.is_empty()) {
        if prev.as_bytes() == bin_dir.as_os_str().as_bytes()
            || prev
                .as_bytes()
                .strip_prefix(bin_dir.as_os_str().as_bytes())
                .is_some_and(|rest| rest.starts_with(b":"))
        {
            return prev.to_os_string();
        }
        out.push(":");
        out.push(prev);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn os(items: &[&str]) -> Vec<OsString> {
        items.iter().map(OsString::from).collect()
    }

    #[test]
    fn parses_gizlet_run_equals_and_space_flags() {
        let cmd = parse_args(
            &os(&[
                "run",
                "--dir=/data/apps/demo",
                "--entry",
                "src/index.ts",
                "--save=/data/saves/demo",
                "--",
                "--port=8080",
                "--version",
            ]),
            EnvConfig::default(),
        )
        .unwrap();

        match cmd {
            Command::Run(cfg) => {
                assert_eq!(cfg.dir, PathBuf::from("/data/apps/demo"));
                assert_eq!(cfg.entry, "src/index.ts");
                assert_eq!(cfg.save, PathBuf::from("/data/saves/demo"));
                assert_eq!(cfg.args, os(&["--port=8080", "--version"]));
            }
            other => panic!("expected Run, got {other:?}"),
        }
    }

    #[test]
    fn env_fallbacks_work_in_gizlet_run_mode() {
        let mut map = HashMap::new();
        map.insert("GIZLET_PAYLOAD_ROOT".into(), "/run/gizlet/payload".into());
        map.insert("GIZLET_APP_DIR".into(), "/data/apps/demo".into());
        map.insert("GIZLET_SAVE_DIR".into(), "/data/saves/demo".into());
        map.insert("GIZLET_RUNTIME_1".into(), "/custom/rt1".into());
        map.insert("GIZLET_RUNNER_ROOT".into(), "/mnt/bun".into());
        let env = env_config_from_map(&map);

        let cmd = parse_args(&os(&["run", "--entry=index.js"]), env).unwrap();
        let Command::Run(cfg) = cmd else {
            panic!("expected Run");
        };
        assert_eq!(cfg.dir, PathBuf::from("/run/gizlet/payload"));
        assert_eq!(cfg.entry, "index.js");
        assert_eq!(cfg.save, PathBuf::from("/data/saves/demo"));
        assert_eq!(cfg.env.runtime_1, Some(PathBuf::from("/custom/rt1")));
        assert_eq!(cfg.env.runner_root, Some(PathBuf::from("/mnt/bun")));
    }

    #[test]
    fn direct_invocations_pass_through_to_bun() {
        for argv in [
            &[][..],
            &["--version"][..],
            &["--help"][..],
            &["-e", "console.log(1)"][..],
            &["index.js", "--foo"][..],
            &["run", "index.js"][..],
            &["run", "--watch", "dev.ts"][..],
            &["run", "--", "--dir=/not-gizlet"][..],
        ] {
            let cmd = parse_args(&os(argv), EnvConfig::default()).unwrap();
            match cmd {
                Command::Passthrough { args, .. } => assert_eq!(args, os(argv)),
                other => panic!("expected Passthrough for {argv:?}, got {other:?}"),
            }
        }
    }

    #[test]
    fn rejects_path_traversal_and_unsafe_entry_paths() {
        for bad in [
            "",
            "/etc/passwd",
            "../escape.js",
            "a/../b.js",
            "a/b/../../c.js",
            "./index.js",
            "a/./index.js",
            "a//index.js",
            "index.js/",
            "a\\b.js",
            "C:index.js",
            "bad\0.js",
        ] {
            assert!(
                validate_entry_relpath(bad).is_err(),
                "{bad:?} should be rejected"
            );
            let res = parse_args(
                &os(&["run", "--dir=/app", &format!("--entry={bad}"), "--save=/save"]),
                EnvConfig::default(),
            );
            assert!(res.is_err(), "parse_args should reject --entry={bad:?}");
        }
        assert_eq!(validate_entry_relpath("index.js").unwrap(), "index.js");
        assert_eq!(
            validate_entry_relpath("dist/my app.ts").unwrap(),
            "dist/my app.ts"
        );
    }

    #[test]
    fn rejects_incomplete_or_unknown_gizlet_run_flags() {
        let env = EnvConfig::default();
        assert!(parse_args(&os(&["run", "--dir=/a", "--save=/s"]), env.clone()).is_err());
        assert!(parse_args(&os(&["run", "--entry=index.js", "--save=/s"]), env.clone()).is_err());
        assert!(parse_args(&os(&["run", "--dir=/a", "--entry=index.js"]), env.clone()).is_err());
        assert!(parse_args(&os(&["run", "--dir"]), env.clone()).is_err());
        assert!(parse_args(
            &os(&["run", "--dir=/a", "--entry=index.js", "--save=/s", "--bogus"]),
            env
        )
        .is_err());
    }

    #[test]
    fn resolves_runtime1_and_loader_with_gizlet_run_preference() {
        let rt1 = resolve_runtime_1(Some(Path::new("/tmp/rt1")), |_| false);
        assert_eq!(rt1, PathBuf::from("/tmp/rt1"));

        let auto_ota = resolve_runtime_1(None, |p| p == Path::new("/run/gizlet-ota-runtime/bin/gizlet-run"));
        assert_eq!(auto_ota, PathBuf::from("/run/gizlet-ota-runtime"));

        let via_gizlet_run = build_loader_invocation(
            Path::new("/rt1"),
            Path::new("/mnt/bun/bin/bun"),
            &os(&["/app/index.js", "arg1"]),
            |p| p == Path::new("/rt1/bin/gizlet-run"),
        )
        .unwrap();
        assert_eq!(via_gizlet_run.program, PathBuf::from("/rt1/bin/gizlet-run"));
        assert_eq!(
            via_gizlet_run.args,
            os(&["/mnt/bun/bin/bun", "/app/index.js", "arg1"])
        );
        assert_eq!(via_gizlet_run.openssl_modules, None);

        let via_ldso = build_loader_invocation(
            Path::new("/rt1"),
            Path::new("/mnt/bun/bin/bun"),
            &os(&["/app/index.js", "arg1"]),
            |p| p == Path::new("/rt1/lib/ld-linux-aarch64.so.1"),
        )
        .unwrap();
        assert_eq!(
            via_ldso.program,
            PathBuf::from("/rt1/lib/ld-linux-aarch64.so.1")
        );
        assert_eq!(
            via_ldso.args,
            os(&["--library-path", "/rt1/lib", "/mnt/bun/bin/bun", "/app/index.js", "arg1"])
        );
        assert_eq!(
            via_ldso.openssl_modules,
            Some(PathBuf::from("/rt1/lib/ossl-modules"))
        );

        assert!(build_loader_invocation(
            Path::new("/empty"),
            Path::new("/mnt/bun/bin/bun"),
            &[],
            |_| false
        )
        .is_err());
    }

    #[test]
    fn resolves_bun_from_runner_root_or_sibling() {
        let from_runner = resolve_bun_bin(
            Some(Path::new("/mnt/runtime-bunjs")),
            Some(Path::new("/pkg/bin/gizlet-bun")),
            |p| p == Path::new("/mnt/runtime-bunjs/bin/bun"),
        )
        .unwrap();
        assert_eq!(from_runner, PathBuf::from("/mnt/runtime-bunjs/bin/bun"));

        let from_sibling = resolve_bun_bin(
            None,
            Some(Path::new("/mnt/runtime-bunjs/bin/gizlet-bun")),
            |p| p == Path::new("/mnt/runtime-bunjs/bin/bun"),
        )
        .unwrap();
        assert_eq!(from_sibling, PathBuf::from("/mnt/runtime-bunjs/bin/bun"));

        assert!(resolve_bun_bin(None, Some(Path::new("/pkg/bin/gizlet-bun")), |_| false).is_err());
    }

    #[test]
    fn prepends_path_without_duplication() {
        assert_eq!(
            prepend_path(Path::new("/mnt/bun/bin"), Some(OsStr::new("/usr/bin:/bin"))),
            OsString::from("/mnt/bun/bin:/usr/bin:/bin")
        );
        assert_eq!(
            prepend_path(Path::new("/mnt/bun/bin"), Some(OsStr::new("/mnt/bun/bin:/usr/bin"))),
            OsString::from("/mnt/bun/bin:/usr/bin")
        );
        assert_eq!(
            prepend_path(Path::new("/mnt/bun/bin"), None),
            OsString::from("/mnt/bun/bin")
        );
    }
}
