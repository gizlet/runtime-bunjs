#!/usr/bin/env python3
"""Collects pinned Bun & TinyCC source archives, Bun LICENSE.md, and packaging files into dist/sources/."""

from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
from tempfile import TemporaryDirectory
import time
import tomllib
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

from notice import parse_upstream

EPOCH = int(os.environ.get("SOURCE_DATE_EPOCH", "1795325029"))
IGNORE_DIRS = {".git", "dist", "target", ".cache", "build", "__pycache__"}


def fetch_verified(url: str, sha256: str, destination: Path, cache_dir: Path | None = None) -> None:
    if cache_dir is not None:
        cache_dir.mkdir(parents=True, exist_ok=True)
        cached = cache_dir / destination.name
        if cached.is_file():
            with cached.open("rb") as stream:
                if hashlib.file_digest(stream, "sha256").hexdigest() == sha256:
                    shutil.copy2(cached, destination)
                    return

    last_err: Exception | None = None
    for attempt in range(6):
        try:
            req = Request(url, headers={"User-Agent": "gizlet-runtime-bunjs-sources/1.0"})
            part = destination.with_suffix(destination.suffix + ".part")
            with urlopen(req, timeout=180) as response, part.open("wb") as stream:
                shutil.copyfileobj(response, stream)
            with part.open("rb") as stream:
                got = hashlib.file_digest(stream, "sha256").hexdigest()
            if got != sha256:
                part.unlink(missing_ok=True)
                raise ValueError(f"SHA-256 mismatch for {url}: expected {sha256}, got {got}")
            part.rename(destination)
            if cache_dir is not None:
                shutil.copy2(destination, cache_dir / destination.name)
            return
        except (HTTPError, URLError, TimeoutError) as err:
            last_err = err
            time.sleep(min(2**attempt, 20))
    raise RuntimeError(f"Failed fetching {url}: {last_err}")


def add_normalized(archive: tarfile.TarFile, path: Path, arcname: str) -> None:
    info = archive.gettarinfo(str(path), arcname=arcname)
    info.uid = 0
    info.gid = 0
    info.uname = ""
    info.gname = ""
    info.mtime = EPOCH
    if info.isreg():
        info.mode = 0o755 if (path.stat().st_mode & 0o111) else 0o644
        with path.open("rb") as fh:
            archive.addfile(info, fh)
    else:
        if info.isdir():
            info.mode = 0o755
        archive.addfile(info)


def iter_packaging_files(project: Path):
    for root, dirs, files in os.walk(project):
        dirs[:] = sorted(
            d for d in dirs
            if d not in IGNORE_DIRS and not d.startswith(("bazel-", ".bazel"))
        )
        root_path = Path(root)
        for name in sorted(files):
            if name in {".git", ".DS_Store"} or name.endswith((".pyc", ".gzl", ".sqfs")):
                continue
            path = root_path / name
            if path.is_symlink():
                continue
            yield path


def main() -> None:
    project = Path(__file__).resolve().parent.parent
    dist = Path(os.environ.get("GIZLET_DIST", str(project / "dist")))
    dist_sources = dist / "sources"
    dist_sources.mkdir(parents=True, exist_ok=True)
    cache_dir = project / ".cache/sources"

    spec = tomllib.loads((project / "gizlet.toml").read_text(encoding="utf-8"))
    pkg_id = spec["id"]
    version = spec["version"]
    up = parse_upstream(project / "runtime/upstream.bzl")

    notice_path = dist_sources / f"{pkg_id}-{version}-NOTICE.md"
    subprocess.run(
        [sys.executable, str(project / "scripts/notice.py"), str(project), version, str(notice_path)],
        check=True,
    )

    with TemporaryDirectory() as tmp:
        stage = Path(tmp)
        upstream_dir = stage / "upstream"
        licenses_dir = stage / "licenses"
        upstream_dir.mkdir()
        licenses_dir.mkdir()

        tasks = [
            (up["BUN_SOURCE_URL"], up["BUN_SOURCE_SHA256"], upstream_dir / up["BUN_SOURCE_ARCHIVE"]),
            (up["BUN_TINYCC_URL"], up["BUN_TINYCC_SHA256"], upstream_dir / up["BUN_TINYCC_ARCHIVE"]),
            (up["BUN_LICENSE_URL"], up["BUN_LICENSE_SHA256"], licenses_dir / "bun-LICENSE.md"),
        ]
        with ThreadPoolExecutor(max_workers=3) as workers:
            futures = [workers.submit(fetch_verified, url, sha, dest, cache_dir) for url, sha, dest in tasks]
            for fut in futures:
                fut.result()

        out_tar = dist_sources / f"{pkg_id}-{version}-source.tar"
        with tarfile.open(out_tar, "w") as archive:
            for item in sorted(upstream_dir.iterdir()):
                add_normalized(archive, item, f"upstream/{item.name}")
            for item in sorted(licenses_dir.iterdir()):
                add_normalized(archive, item, f"licenses/{item.name}")
            for pkg_file in iter_packaging_files(project):
                rel = pkg_file.relative_to(project).as_posix()
                add_normalized(archive, pkg_file, f"packaging/{rel}")

    print(f"Generated {notice_path} and {out_tar}")


if __name__ == "__main__":
    main()
