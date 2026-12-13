#!/usr/bin/env python3
"""Turn a prepared Linux x86_64 Flutter bundle into a type-2 AppImage."""

import argparse
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import urllib.request


APP_ID = "io.github.arkfarin.kiyora"
TOOL_ASSETS = (
    (
        "https://github.com/AppImage/appimagetool/releases/download/1.9.1/appimagetool-x86_64.AppImage",
        "ed4ce84f0d9caff66f50bcca6ff6f35aae54ce8135408b3fa33abfc3cb384eb0",
    ),
    (
        "https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-x86_64",
        "2fca8b443c92510f1483a883f60061ad09b46b978b2631c807cd873a47ec260d",
    ),
)
APP_RUN = """#!/bin/sh
set -eu
APPDIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
export APPDIR
export LD_LIBRARY_PATH="$APPDIR/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export XDG_DATA_DIRS="$APPDIR/usr/share:${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
exec "$APPDIR/kiyora" "$@"
"""
DESKTOP = f"""[Desktop Entry]
Type=Application
Name=KIYORA
Comment=Personal Telegram music library
Exec=kiyora
Icon={APP_ID}
Terminal=false
Categories=AudioVideo;Audio;Music;
StartupWMClass={APP_ID}
"""


def digest(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def pinned_asset(cache, url, sha256):
    """Reuse only verified bytes; a changed upstream asset is a hard failure."""
    cache.mkdir(parents=True, exist_ok=True)
    destination = cache / (sha256[:12] + "-" + url.rsplit("/", 1)[1])
    if not destination.is_file() or digest(destination) != sha256:
        with tempfile.NamedTemporaryFile(dir=cache, delete=False) as temporary:
            downloaded = Path(temporary.name)
        try:
            with urllib.request.urlopen(url, timeout=60) as response, downloaded.open("wb") as target:
                shutil.copyfileobj(response, target)
            if digest(downloaded) != sha256:
                raise RuntimeError(f"SHA256 mismatch for {url}")
            downloaded.replace(destination)
        finally:
            downloaded.unlink(missing_ok=True)
    destination.chmod(0o755)
    return destination


def stage_appdir(bundle, icon, appdir):
    """Keep executable-relative Flutter and TDLib paths identical to the bundle."""
    if not (bundle / "kiyora").is_file() or not os.access(bundle / "kiyora", os.X_OK):
        raise RuntimeError("Prepared bundle lacks an executable kiyora")
    # Dereference build-tree symlinks so the AppImage never relies on the SDK
    # or build tree remaining on the user's machine.
    shutil.copytree(bundle, appdir)
    launcher = appdir / "AppRun"
    launcher.write_text(APP_RUN, encoding="utf-8")
    launcher.chmod(0o755)
    desktop_dir = appdir / "usr/share/applications"
    desktop_dir.mkdir(parents=True)
    desktop = desktop_dir / f"{APP_ID}.desktop"
    desktop.write_text(DESKTOP, encoding="utf-8")
    (appdir / desktop.name).symlink_to(desktop.relative_to(appdir))
    icon_dir = appdir / "usr/share/icons/hicolor/256x256/apps"
    icon_dir.mkdir(parents=True)
    staged_icon = icon_dir / f"{APP_ID}.png"
    shutil.copy2(icon, staged_icon)
    (appdir / staged_icon.name).symlink_to(staged_icon.relative_to(appdir))
    (appdir / ".DirIcon").symlink_to(staged_icon.name)


def build_appimage(bundle, output, icon, cache):
    if os.uname().machine != "x86_64":
        raise RuntimeError("Linux x86_64 host required")
    bundle, output, icon, cache = (p.resolve() for p in (bundle, output, icon, cache))
    if output.suffix != ".AppImage":
        raise ValueError("Output must end with .AppImage")
    output.parent.mkdir(parents=True, exist_ok=True)
    tool, runtime = (pinned_asset(cache, *asset) for asset in TOOL_ASSETS)
    with tempfile.TemporaryDirectory(prefix="kiyora-appimage-", dir=output.parent) as temporary:
        temporary = Path(temporary)
        appdir = temporary / "KIYORA.AppDir"
        stage_appdir(bundle, icon, appdir)
        built = temporary / output.name
        # No FUSE mount or mutable runtime download, including in CI containers.
        env = dict(os.environ, ARCH="x86_64", APPIMAGE_EXTRACT_AND_RUN="1")
        subprocess.run([str(tool), "--runtime-file", str(runtime), "--no-appstream",
                        str(appdir), str(built)], env=env, check=True)
        if not built.is_file() or not built.stat().st_size:
            raise RuntimeError("appimagetool produced no AppImage")
        built.chmod(0o755)
        built.replace(output)
    return output


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("bundle", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--icon", type=Path,
                        default=Path(__file__).resolve().parents[2] / "rust/icons/128x128@2x.png")
    parser.add_argument("--cache", type=Path, help="Cache for pinned packaging tools")
    args = parser.parse_args()
    print(build_appimage(args.bundle, args.output, args.icon,
                         args.cache or args.output.parent / ".appimage-tools"))


if __name__ == "__main__":
    main()
