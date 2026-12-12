#!/usr/bin/env python3
"""Unit tests for Schema 3 runtime manifest, .gzl packaging, and notice generation."""

import json
from pathlib import Path
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
import zipfile

PROJECT = Path(__file__).resolve().parent.parent


def minimal_aarch64_elf() -> bytes:
    # Minimal 64-byte ELF64 little-endian AArch64 ET_DYN header.
    hdr = bytearray(64)
    hdr[0:4] = b"\x7fELF"
    hdr[4] = 2  # ELFCLASS64
    hdr[5] = 1  # ELFDATA2LSB
    hdr[6] = 1  # EV_CURRENT
    struct.pack_into("<HH", hdr, 16, 3, 183)  # ET_DYN, EM_AARCH64
    return bytes(hdr)


class PackagingTests(unittest.TestCase):
    def test_manifest_sets_schema3_entry_rootfs_and_mount_names(self) -> None:
        with TemporaryDirectory() as tmp:
            out = Path(tmp) / "manifest.json"
            subprocess.run(
                [sys.executable, str(PROJECT / "scripts/manifest.py"), str(PROJECT / "gizlet.toml"), str(out)],
                check=True,
            )
            manifest = json.loads(out.read_text(encoding="utf-8"))
            self.assertEqual(manifest["schema"], 3)
            self.assertEqual(manifest["kind"], "runtime")
            self.assertEqual(manifest["id"], "io.gizlet.runtime-bunjs")
            self.assertEqual(manifest["runtime"], 1)
            self.assertEqual(manifest["target"], "aarch64-unknown-linux-gnu")
            self.assertEqual(manifest["tier"], "lite")
            self.assertEqual(manifest["entry"], "bin/gizlet-bun")
            self.assertEqual(manifest["rootfs"], "runtime.sqfs")
            self.assertEqual(manifest["mount_names"], ["bun.squashfs", "bunjs.squashfs"])
            self.assertNotIn("license", manifest)
            self.assertNotIn("links", manifest)

    def test_pack_creates_valid_schema3_gzl_with_aarch64_entry(self) -> None:
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            stage = root / "stage"
            dist = root / "dist"
            (stage / "bin").mkdir(parents=True)
            subprocess.run(
                [sys.executable, str(PROJECT / "scripts/manifest.py"), str(PROJECT / "gizlet.toml"), str(stage / "manifest.json")],
                check=True,
            )
            (stage / "bin/gizlet-bun").write_bytes(minimal_aarch64_elf())
            (stage / "bin/gizlet-bun").chmod(0o755)
            (stage / "runtime.sqfs").write_bytes(b"hsqs" + b"\x00" * 64)
            (stage / "LICENSE").write_text("MIT\n", encoding="utf-8")
            subprocess.run(
                [sys.executable, str(PROJECT / "scripts/pack.py"), str(stage), str(dist)],
                check=True,
            )
            gzls = list(dist.glob("*.gzl"))
            self.assertEqual(len(gzls), 1)
            with zipfile.ZipFile(gzls[0]) as archive:
                names = set(archive.namelist())
                self.assertIn("manifest.json", names)
                self.assertIn("bin/gizlet-bun", names)
                self.assertIn("runtime.sqfs", names)
                self.assertIn("CHECKSUMS", names)
                manifest = json.loads(archive.read("manifest.json"))
                self.assertEqual(manifest["schema"], 3)
                self.assertEqual(manifest["entry"], "bin/gizlet-bun")

    def test_pack_rejects_non_elf_entry(self) -> None:
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            stage = root / "stage"
            dist = root / "dist"
            (stage / "bin").mkdir(parents=True)
            subprocess.run(
                [sys.executable, str(PROJECT / "scripts/manifest.py"), str(PROJECT / "gizlet.toml"), str(stage / "manifest.json")],
                check=True,
            )
            (stage / "bin/gizlet-bun").write_text("#!/bin/sh\necho hi\n", encoding="utf-8")
            (stage / "bin/gizlet-bun").chmod(0o755)
            (stage / "runtime.sqfs").write_bytes(b"hsqs" + b"\x00" * 64)
            res = subprocess.run(
                [sys.executable, str(PROJECT / "scripts/pack.py"), str(stage), str(dist)],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("ELF", res.stderr)

    def test_notice_includes_pinned_bun_webkit_tinycc_and_rt1_snapshot(self) -> None:
        with TemporaryDirectory() as tmp:
            out = Path(tmp) / "NOTICE.md"
            subprocess.run(
                [sys.executable, str(PROJECT / "scripts/notice.py"), str(PROJECT), "1.4.5.1-dev.1", str(out)],
                check=True,
            )
            text = out.read_text(encoding="utf-8")
            self.assertIn("bun-v1.4.5", text)
            self.assertIn("18656a3bf0ea5641f5796ae4213b75255579a70a0fded2f337933785568cdf84", text)
            self.assertIn("362fe32c954ec829240bd7429c53d705eef08c6bfa45ffc2d02005f857cba4dd", text)
            self.assertIn("JavaScriptCore", text)
            self.assertIn("webkit-d6375c72affe.tar.gz", text)
            self.assertIn("TinyCC", text)
            self.assertIn("20261208T000000Z", text)
            self.assertIn("io.gizlet.runtime-bunjs-1.4.5.1-dev.1-source.tar", text)


if __name__ == "__main__":
    unittest.main()
