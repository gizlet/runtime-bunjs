//! `gizlet-bun`: Gizlet OS Schema 3 runner for the shared Bun JS/TS ARM64 runtime.
//!
//! Invoked by Gizlet OS Launcher as:
//!   `bin/gizlet-bun run --dir=<dir> --entry=<relpath> --save=<save_dir> [-- <args...>]`
//! or directly as a passthrough wrapper around `bin/bun` against Gizlet OS Runtime 1.

mod cli;

use cli::{
    Command, RunConfig, build_loader_invocation, derive_runtime_root, env_config_from_process,
    parse_invocation, prepend_path, resolve_bun_bin, resolve_runtime_1, resolve_shim_dir,
};
use std::ffi::OsString;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command as ProcessCommand, ExitCode};

fn is_executable_file(path: &Path) -> bool {
    fs::metadata(path).is_ok_and(|m| m.is_file() && (m.permissions().mode() & 0o111 != 0))
}

fn prepare_writable_dirs(save: &Path) -> Result<WritableDirs, String> {
    fs::create_dir_all(save)
        .map_err(|e| format!("failed to create save directory {}: {e}", save.display()))?;
    let save_root = fs::canonicalize(save)
        .map_err(|e| format!("failed to resolve save directory {}: {e}", save.display()))?;
    let dirs = WritableDirs {
        home: save_root.join("home"),
        tmp: save_root.join("tmp"),
        cache: save_root.join("cache"),
        bun_cache: save_root.join("cache/bun"),
        config: save_root.join("config"),
        data: save_root.join("data"),
        save_root,
    };
    for dir in [
        &dirs.home,
        &dirs.tmp,
        &dirs.cache,
        &dirs.bun_cache,
        &dirs.config,
        &dirs.data,
    ] {
        fs::create_dir_all(dir)
            .map_err(|e| format!("failed to create writable directory {}: {e}", dir.display()))?;
    }
    Ok(dirs)
}

struct WritableDirs {
    save_root: PathBuf,
    home: PathBuf,
    tmp: PathBuf,
    cache: PathBuf,
    bun_cache: PathBuf,
    config: PathBuf,
    data: PathBuf,
}

fn resolve_verified_entry(dir: &Path, entry: &str) -> Result<(PathBuf, PathBuf), String> {
    let canon_dir = fs::canonicalize(dir)
        .map_err(|e| format!("--dir {} is not accessible: {e}", dir.display()))?;
    if !canon_dir.is_dir() {
        return Err(format!("--dir {} is not a directory", dir.display()));
    }

    let joined = canon_dir.join(entry);
    let canon_entry = fs::canonicalize(&joined).map_err(|e| {
        format!(
            "--entry {:?} not found under {}: {e}",
            entry,
            canon_dir.display()
        )
    })?;
    if !canon_entry.starts_with(&canon_dir) {
        return Err(format!(
            "--entry {:?} resolves outside --dir {} ({})",
            entry,
            canon_dir.display(),
            canon_entry.display()
        ));
    }
    if !canon_entry.is_file() {
        return Err(format!(
            "--entry {:?} ({}) is not a regular file",
            entry,
            canon_entry.display()
        ));
    }
    Ok((canon_dir, canon_entry))
}

#[allow(clippy::too_many_arguments)]
fn exec_bun(
    runtime_1: &Path,
    runner_root: Option<&Path>,
    bun_bin: &Path,
    bun_args: &[OsString],
    run_ctx: Option<(&RunConfig, &Path, &WritableDirs)>,
    openssl_env_present: bool,
    existing_path: Option<&std::ffi::OsStr>,
) -> ExitCode {
    let inv = match build_loader_invocation(runtime_1, bun_bin, bun_args, is_executable_file) {
        Ok(inv) => inv,
        Err(err) => {
            eprintln!("gizlet-bun: {err}");
            return ExitCode::from(127);
        }
    };

    let mut cmd = ProcessCommand::new(&inv.program);
    cmd.args(&inv.args);

    if let Some(ossl_dir) = &inv.openssl_modules
        && !openssl_env_present
        && ossl_dir.is_dir()
    {
        cmd.env("OPENSSL_MODULES", ossl_dir);
    }

    // Export Runtime 1 and runner root plus the Runtime 1-aware PATH shim directory
    // (`libexec/gizlet-bun/path`) so child `bun`/`bunx` invocations (e.g. `Bun.spawn(["bun", ...])`
    // or `#!/usr/bin/env bun`) always route through `gizlet-bun` + Runtime 1 instead of
    // executing raw `bin/bun` against the host system loader.
    cmd.env("GIZLET_RUNTIME_1", runtime_1);
    if let Some(root) = derive_runtime_root(runner_root, bun_bin) {
        cmd.env("GIZLET_RUNNER_ROOT", &root);
    }
    if let Some(shim_dir) = resolve_shim_dir(runner_root, bun_bin, |p| p.is_dir()) {
        cmd.env("PATH", prepend_path(&shim_dir, existing_path));
    }

    if let Some((cfg, canon_dir, dirs)) = run_ctx {
        cmd.current_dir(canon_dir)
            .env("HOME", &dirs.home)
            .env("TMPDIR", &dirs.tmp)
            .env("BUN_TMPDIR", &dirs.tmp)
            .env("BUN_INSTALL_CACHE_DIR", &dirs.bun_cache)
            .env("XDG_CACHE_HOME", &dirs.cache)
            .env("XDG_CONFIG_HOME", &dirs.config)
            .env("XDG_DATA_HOME", &dirs.data)
            .env("GIZLET_SAVE_DIR", &dirs.save_root);
        if cfg.env.app_dir.is_none() {
            cmd.env("GIZLET_APP_DIR", canon_dir);
        }
    }

    let err = cmd.exec();
    eprintln!(
        "gizlet-bun: failed to exec {} (for {}): {err}",
        inv.program.display(),
        bun_bin.display()
    );
    let code = match err.kind() {
        std::io::ErrorKind::PermissionDenied => 126,
        _ => 127,
    };
    ExitCode::from(code)
}

fn main() -> ExitCode {
    let mut raw_args = std::env::args_os();
    let argv0 = raw_args.next();
    let args: Vec<OsString> = raw_args.collect();
    let env = env_config_from_process();
    let self_exe = std::env::current_exe().ok();

    let cmd = match parse_invocation(argv0.as_deref(), &args, env) {
        Ok(cmd) => cmd,
        Err(err) => {
            eprintln!("gizlet-bun: {err}");
            return ExitCode::from(2);
        }
    };

    match cmd {
        Command::Run(cfg) => {
            let (canon_dir, canon_entry) = match resolve_verified_entry(&cfg.dir, &cfg.entry) {
                Ok(pair) => pair,
                Err(err) => {
                    eprintln!("gizlet-bun: {err}");
                    return ExitCode::from(2);
                }
            };
            let dirs = match prepare_writable_dirs(&cfg.save) {
                Ok(dirs) => dirs,
                Err(err) => {
                    eprintln!("gizlet-bun: {err}");
                    return ExitCode::from(1);
                }
            };
            let bun_bin = match resolve_bun_bin(
                cfg.env.runner_root.as_deref(),
                self_exe.as_deref(),
                is_executable_file,
            ) {
                Ok(p) => fs::canonicalize(&p).unwrap_or(p),
                Err(err) => {
                    eprintln!("gizlet-bun: {err}");
                    return ExitCode::from(127);
                }
            };
            let runtime_1_raw = resolve_runtime_1(cfg.env.runtime_1.as_deref(), is_executable_file);
            let runtime_1 = fs::canonicalize(&runtime_1_raw).unwrap_or(runtime_1_raw);

            let mut bun_args = Vec::with_capacity(1 + cfg.args.len());
            bun_args.push(canon_entry.into_os_string());
            bun_args.extend(cfg.args.iter().cloned());

            exec_bun(
                &runtime_1,
                cfg.env.runner_root.as_deref(),
                &bun_bin,
                &bun_args,
                Some((&cfg, &canon_dir, &dirs)),
                cfg.env.openssl_modules.is_some(),
                cfg.env.path_env.as_deref(),
            )
        }
        Command::Passthrough { args, env } => {
            let bun_bin = match resolve_bun_bin(
                env.runner_root.as_deref(),
                self_exe.as_deref(),
                is_executable_file,
            ) {
                Ok(p) => fs::canonicalize(&p).unwrap_or(p),
                Err(err) => {
                    eprintln!("gizlet-bun: {err}");
                    return ExitCode::from(127);
                }
            };
            let runtime_1_raw = resolve_runtime_1(env.runtime_1.as_deref(), is_executable_file);
            let runtime_1 = fs::canonicalize(&runtime_1_raw).unwrap_or(runtime_1_raw);

            exec_bun(
                &runtime_1,
                env.runner_root.as_deref(),
                &bun_bin,
                &args,
                None,
                env.openssl_modules.is_some(),
                env.path_env.as_deref(),
            )
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn make_temp_dir(label: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path = std::env::temp_dir().join(format!(
            "gizlet-bun-test-{label}-{}-{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&path).unwrap();
        path
    }

    #[test]
    fn resolve_verified_entry_blocks_symlink_escape() {
        let root = make_temp_dir("symlink");
        let app = root.join("app");
        fs::create_dir_all(&app).unwrap();
        let outside = root.join("outside.js");
        fs::write(&outside, "console.log('escaped');\n").unwrap();
        fs::write(app.join("index.js"), "console.log('ok');\n").unwrap();
        symlink(&outside, app.join("escape.js")).unwrap();

        let (canon_dir, canon_entry) = resolve_verified_entry(&app, "index.js").unwrap();
        assert_eq!(canon_entry, canon_dir.join("index.js"));

        let err = resolve_verified_entry(&app, "escape.js").unwrap_err();
        assert!(err.contains("outside"), "unexpected error: {err}");

        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn prepare_writable_dirs_creates_expected_layout() {
        let root = make_temp_dir("save");
        let save = root.join("nested/save");
        let dirs = prepare_writable_dirs(&save).unwrap();
        assert!(dirs.save_root.is_absolute());
        assert!(dirs.home.is_dir());
        assert!(dirs.tmp.is_dir());
        assert!(dirs.cache.is_dir());
        assert!(dirs.bun_cache.is_dir());
        assert!(dirs.config.is_dir());
        assert!(dirs.data.is_dir());
        assert!(dirs.home.starts_with(&dirs.save_root));
        assert!(dirs.tmp.starts_with(&dirs.save_root));
        assert!(dirs.bun_cache.starts_with(&dirs.save_root));
        fs::remove_dir_all(&root).unwrap();
    }
}
