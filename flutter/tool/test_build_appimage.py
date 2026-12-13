"""Packaging regressions that do not need Flutter, FUSE, or network access."""

import hashlib
import io
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from build_appimage import APP_ID, pinned_asset, stage_appdir
from verify_linux_package import extract_bundle


class AppImageTests(unittest.TestCase):
    def test_relocated_apprun_preserves_arguments_and_resolves_bundle(self):
        with tempfile.TemporaryDirectory(prefix="kiyora appimage test ") as temporary:
            root = Path(temporary)
            bundle = root / "bundle"
            bundle.mkdir()
            executable = bundle / "kiyora"
            executable.write_text("#!/bin/sh\nprintf '%s\\n' \"$PWD\" \"$APPDIR\" \"$LD_LIBRARY_PATH\" \"$XDG_DATA_DIRS\" \"$@\"\n")
            executable.chmod(0o755)
            (bundle / "native").mkdir()
            external_library = root / "original library"
            external_library.write_bytes(b"library")
            (bundle / "native/libtdjson.so").symlink_to(external_library)
            icon = root / "icon.png"
            icon.write_bytes(b"icon fixture")
            appdir = root / "KIYORA.AppDir"
            stage_appdir(bundle, icon, appdir)
            relocated = root / "relocated app with spaces"
            appdir.rename(relocated)
            external_library.unlink()
            self.assertEqual((relocated / "native/libtdjson.so").read_bytes(), b"library")
            self.assertEqual((relocated / ".DirIcon").read_bytes(), icon.read_bytes())
            desktop = (relocated / f"{APP_ID}.desktop").read_text()
            self.assertIn("Exec=kiyora\n", desktop)
            self.assertIn(f"Icon={APP_ID}\n", desktop)
            self.assertEqual((relocated / f"{APP_ID}.png").read_bytes(), icon.read_bytes())
            env = dict(os.environ, LD_LIBRARY_PATH="/example/lib", XDG_DATA_DIRS="/example/share")
            result = subprocess.check_output([str(relocated / "AppRun"), "--example", "a b"],
                                             cwd=root, env=env, text=True)
            self.assertEqual(result.splitlines(), [str(root), str(relocated),
                             f"{relocated}/lib:/example/lib", f"{relocated}/usr/share:/example/share",
                             "--example", "a b"])

    def test_cached_asset_is_reused_only_when_digest_matches(self):
        with tempfile.TemporaryDirectory() as temporary:
            cache = Path(temporary)
            url = "https://example.invalid/appimagetool"
            payload = b"pinned executable"
            sha256 = hashlib.sha256(payload).hexdigest()
            with patch("build_appimage.urllib.request.urlopen", return_value=io.BytesIO(payload)) as download:
                path = pinned_asset(cache, url, sha256)
                self.assertTrue(os.access(path, os.X_OK))
                self.assertEqual(pinned_asset(cache, url, sha256), path)
                download.assert_called_once()
            path.write_bytes(b"damaged cache")
            with patch("build_appimage.urllib.request.urlopen", return_value=io.BytesIO(payload)) as download:
                self.assertEqual(pinned_asset(cache, url, sha256).read_bytes(), payload)
                download.assert_called_once()

    def test_download_digest_mismatch_fails_without_caching(self):
        with tempfile.TemporaryDirectory() as temporary:
            cache = Path(temporary)
            with patch("build_appimage.urllib.request.urlopen", return_value=io.BytesIO(b"wrong")):
                with self.assertRaisesRegex(RuntimeError, "SHA256 mismatch"):
                    pinned_asset(cache, "https://example.invalid/runtime", "0" * 64)
            self.assertEqual(list(cache.iterdir()), [])

    def test_rejects_non_appimage_even_with_correct_extension(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            fake = root / "kiyora.AppImage"
            fake.write_text("not an AppImage")
            fake.chmod(0o755)
            with self.assertRaisesRegex(SystemExit, "not a type-2 AppImage"):
                extract_bundle(fake, root)


if __name__ == "__main__":
    unittest.main()
