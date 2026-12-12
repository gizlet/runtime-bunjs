#!/usr/bin/env python3
"""Collects pinned Bun, JavaScriptCore/WebKit, and TinyCC sources, Bun LICENSE.md, and packaging files into dist/sources/."""

from concurrent.futures import ThreadPoolExecutor
import gzip
import hashlib
import io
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

# Patched oven-sh/WebKit source paths compiled/linked into Bun (JavaScriptCore,
# WebCore, WTF, bmalloc, CMake build system, ThirdParty unifdef/capstone, ICU hooks).
WEBKIT_SPARSE_DIRS = (
    "icu",
    "Source/cmake",
    "Source/bmalloc",
    "Source/WTF",
    "Source/JavaScriptCore",
    "Source/ThirdParty/unifdef",
    "Source/ThirdParty/capstone",
    "Source/WebCore",
)
WEBKIT_ROOT_FILES = (
    "CMakeLists.txt",
    "CMakePresets.json",
    "Dockerfile",
    "ReadMe.md",
    "Source/CMakeLists.txt",
)
WEBKIT_EXTRA_BLOBS = (
    "Tools/Scripts/check-classinfo-uniqueness.py",
)


class _HashingWriter:
    def __init__(self, inner) -> None:
        self._inner = inner
        self._offset = 0
        self.hasher = hashlib.sha256()

    def write(self, data: bytes) -> int:
        self.hasher.update(data)
        written = self._inner.write(data)
        self._offset += written
        return written

    def tell(self) -> int:
        return self._offset

    def flush(self) -> None:
        self._inner.flush()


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


def _verify_gzip_tar_sha256(path: Path) -> str:
    with gzip.open(path, "rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def _add_normalized_entry(archive: tarfile.TarFile, path: Path, arcname: str) -> None:
    st = path.lstat()
    info = tarfile.TarInfo(arcname)
    info.uid = 0
    info.gid = 0
    info.uname = ""
    info.gname = ""
    info.mtime = EPOCH
    if path.is_symlink():
        info.type = tarfile.SYMTYPE
        info.linkname = os.readlink(path)
        info.mode = 0o777
        archive.addfile(info)
    elif path.is_dir():
        info.type = tarfile.DIRTYPE
        info.mode = 0o755
        archive.addfile(info)
    else:
        info.type = tarfile.REGTYPE
        info.mode = 0o755 if (st.st_mode & 0o111) else 0o644
        info.size = st.st_size
        with path.open("rb") as fh:
            archive.addfile(info, fh)


def fetch_verified_webkit(
    repo_url: str,
    commit: str,
    expected_tree: str,
    expected_tar_sha256: str,
    destination: Path,
    cache_dir: Path | None = None,
) -> None:
    if cache_dir is not None:
        cache_dir.mkdir(parents=True, exist_ok=True)
        cached = cache_dir / destination.name
        if cached.is_file():
            try:
                if _verify_gzip_tar_sha256(cached) == expected_tar_sha256:
                    shutil.copy2(cached, destination)
                    return
            except (OSError, EOFError, gzip.BadGzipFile):
                pass

    last_err: Exception | None = None
    for attempt in range(4):
        try:
            with TemporaryDirectory() as tmp:
                repo = Path(tmp) / "webkit"
                repo.mkdir()
                subprocess.run(["git", "init", "-q"], cwd=repo, check=True)
                subprocess.run(["git", "remote", "add", "origin", repo_url], cwd=repo, check=True)
                subprocess.run(
                    ["git", "fetch", "-q", "--depth=1", "--filter=blob:none", "origin", commit],
                    cwd=repo,
                    check=True,
                )
                got_commit = subprocess.check_output(
                    ["git", "rev-parse", "FETCH_HEAD"], cwd=repo, text=True
                ).strip()
                if got_commit != commit:
                    raise ValueError(f"WebKit commit mismatch: expected {commit}, got {got_commit}")
                got_tree = subprocess.check_output(
                    ["git", "rev-parse", "FETCH_HEAD^{tree}"], cwd=repo, text=True
                ).strip()
                if got_tree != expected_tree:
                    raise ValueError(f"WebKit tree mismatch: expected {expected_tree}, got {got_tree}")

                subprocess.run(["git", "sparse-checkout", "init", "--cone"], cwd=repo, check=True)
                subprocess.run(["git", "sparse-checkout", "set", *WEBKIT_SPARSE_DIRS], cwd=repo, check=True)
                subprocess.run(
                    ["git", "-c", "core.autocrlf=false", "-c", "core.eol=lf", "checkout", "-q", "--detach", "FETCH_HEAD"],
                    cwd=repo,
                    check=True,
                )

                prefix = f"WebKit-{commit[:12]}"
                part = destination.with_suffix(destination.suffix + ".part")
                with part.open("wb") as raw, gzip.GzipFile(
                    filename="", mode="wb", fileobj=raw, mtime=0, compresslevel=6
                ) as gz:
                    hashing = _HashingWriter(gz)
                    with tarfile.open(fileobj=hashing, mode="w", format=tarfile.GNU_FORMAT) as archive:
                        for rel in WEBKIT_ROOT_FILES:
                            _add_normalized_entry(archive, repo / rel, f"{prefix}/{rel}")
                        for rel in WEBKIT_SPARSE_DIRS:
                            base = repo / rel
                            for cur, dirs, files in os.walk(base):
                                cur_p = Path(cur)
                                real_dirs = []
                                entries = list(files)
                                for d in dirs:
                                    if (cur_p / d).is_symlink():
                                        entries.append(d)
                                    else:
                                        real_dirs.append(d)
                                dirs[:] = sorted(real_dirs)
                                for name in sorted(entries):
                                    f = cur_p / name
                                    _add_normalized_entry(
                                        archive, f, f"{prefix}/{f.relative_to(repo).as_posix()}"
                                    )
                        for rel in WEBKIT_EXTRA_BLOBS:
                            blob = subprocess.check_output(["git", "show", f"FETCH_HEAD:{rel}"], cwd=repo)
                            info = tarfile.TarInfo(f"{prefix}/{rel}")
                            info.uid = 0
                            info.gid = 0
                            info.uname = ""
                            info.gname = ""
                            info.mtime = EPOCH
                            info.mode = 0o755
                            info.size = len(blob)
                            archive.addfile(info, io.BytesIO(blob))

                got_tar_sha = hashing.hasher.hexdigest()
                if got_tar_sha != expected_tar_sha256:
                    part.unlink(missing_ok=True)
                    raise ValueError(
                        f"WebKit tar SHA-256 mismatch: expected {expected_tar_sha256}, got {got_tar_sha}"
                    )
                part.rename(destination)
                if cache_dir is not None:
                    shutil.copy2(destination, cache_dir / destination.name)
                return
        except (subprocess.CalledProcessError, OSError) as err:
            last_err = err
            time.sleep(min(2**attempt, 16))
    raise RuntimeError(f"Failed fetching WebKit {commit} from {repo_url}: {last_err}")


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

        http_tasks = [
            (up["BUN_SOURCE_URL"], up["BUN_SOURCE_SHA256"], upstream_dir / up["BUN_SOURCE_ARCHIVE"]),
            (up["BUN_TINYCC_URL"], up["BUN_TINYCC_SHA256"], upstream_dir / up["BUN_TINYCC_ARCHIVE"]),
            (up["BUN_LICENSE_URL"], up["BUN_LICENSE_SHA256"], licenses_dir / "bun-LICENSE.md"),
        ]
        with ThreadPoolExecutor(max_workers=4) as workers:
            futures = [workers.submit(fetch_verified, url, sha, dest, cache_dir) for url, sha, dest in http_tasks]
            futures.append(
                workers.submit(
                    fetch_verified_webkit,
                    up["BUN_WEBKIT_REPO"],
                    up["BUN_WEBKIT_COMMIT"],
                    up["BUN_WEBKIT_TREE"],
                    up["BUN_WEBKIT_TAR_SHA256"],
                    upstream_dir / up["BUN_WEBKIT_ARCHIVE"],
                    cache_dir,
                )
            )
            for fut in futures:
                fut.result()

        out_tar = dist_sources / f"{pkg_id}-{version}-source.tar"
        with tarfile.open(out_tar, "w", format=tarfile.GNU_FORMAT) as archive:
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
