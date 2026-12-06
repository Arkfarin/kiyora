#!/usr/bin/env python3
import struct
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

from verify_android_package import REQUIRED, verify, verify_elf


def elf(machine=183, alignment=16384):
    ident = b"\x7fELF\x02\x01" + bytes(10)
    header = struct.pack("<16sHHIQQQIHHHHHH", ident, 3, machine, 1,
                         0, 64, 0, 0, 64, 56, 1, 0, 0, 0)
    segment = struct.pack("<IIQQQQQQ", 1, 5, 0, 0, 0, 120, 120, alignment)
    return header + segment


class PackageTests(unittest.TestCase):
    def test_rejects_4k_and_wrong_machine(self):
        verify_elf(elf(), "arm64-v8a", "test.so")
        with self.assertRaisesRegex(ValueError, "16 KiB"):
            verify_elf(elf(alignment=4096), "arm64-v8a", "test.so")
        with self.assertRaisesRegex(ValueError, "does not match"):
            verify_elf(elf(machine=62), "arm64-v8a", "test.so")

    def test_checks_every_requested_abi(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "app.apk"
            with zipfile.ZipFile(path, "w") as archive:
                archive.writestr("AndroidManifest.xml", b"manifest fixture")
                for library in REQUIRED:
                    archive.writestr(f"lib/arm64-v8a/{library}", elf())
            verify(path, ["arm64-v8a"])
            with self.assertRaisesRegex(ValueError, "x86_64: missing"):
                verify(path, ["arm64-v8a", "x86_64"])

    def test_dual_abi_apk_and_unexpected_abi(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "app.apk"
            with zipfile.ZipFile(path, "w") as archive:
                archive.writestr("AndroidManifest.xml", b"manifest fixture")
                for abi, machine in [("arm64-v8a", 183), ("x86_64", 62)]:
                    for library in REQUIRED:
                        archive.writestr(f"lib/{abi}/{library}", elf(machine=machine))
            verify(path, ["arm64-v8a", "x86_64"])
            with self.assertRaisesRegex(ValueError, "Unexpected native ABI"):
                verify(path, ["arm64-v8a"])

    def test_rejects_non_apk_and_nested_module_layout(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "app.zip"
            with zipfile.ZipFile(path, "w") as archive:
                archive.writestr("base/manifest/AndroidManifest.xml", b"manifest fixture")
                for library in REQUIRED:
                    archive.writestr(f"base/lib/arm64-v8a/{library}", elf())
            with self.assertRaisesRegex(ValueError, "Expected an .apk"):
                verify(path, ["arm64-v8a"])
            renamed = path.with_suffix(".apk")
            path.rename(renamed)
            with self.assertRaisesRegex(ValueError, "root AndroidManifest"):
                verify(renamed, ["arm64-v8a"])
            with zipfile.ZipFile(renamed, "a") as archive:
                archive.writestr("AndroidManifest.xml", b"manifest fixture")
            with self.assertRaisesRegex(ValueError, "Invalid APK native library path"):
                verify(renamed, ["arm64-v8a"])

    def test_rejects_invalid_zip_and_empty_abi_selection(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "app.apk"
            path.write_bytes(b"not a zip")
            with self.assertRaises(zipfile.BadZipFile):
                verify(path, ["arm64-v8a"])
            for abis in [[], ["armeabi-v7a"], ["arm64-v8a", "arm64-v8a"]]:
                with self.assertRaisesRegex(ValueError, "Expected unique"):
                    verify(path, abis)

    def test_cli_reports_invalid_package(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "app.apk"
            path.write_bytes(b"invalid archive")
            result = subprocess.run(
                [sys.executable, str(Path(__file__).with_name("verify_android_package.py")), str(path)],
                capture_output=True, text=True,
            )
            self.assertEqual(result.returncode, 1)
            self.assertIn("Android package verification failed:", result.stderr)

    def test_rejects_misaligned_additional_library(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "app.apk"
            with zipfile.ZipFile(path, "w") as archive:
                archive.writestr("AndroidManifest.xml", b"manifest fixture")
                for library in REQUIRED:
                    archive.writestr(f"lib/arm64-v8a/{library}", elf())
                archive.writestr("lib/arm64-v8a/libextra.so", elf(alignment=4096))
            with self.assertRaisesRegex(ValueError, "16 KiB"):
                verify(path, ["arm64-v8a"])


if __name__ == "__main__":
    unittest.main()
