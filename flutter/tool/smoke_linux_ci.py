#!/usr/bin/env python3
"""Launch the extracted release under an isolated X11 CI session."""
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tarfile
import tempfile
import time


def main():
    archive = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory(prefix="kiyora-ci-window-") as tmp:
        root = Path(tmp)
        bundle = root / "bundle with spaces"
        bundle.mkdir()
        with tarfile.open(archive) as source:
            source.extractall(bundle, filter="data")
        data = root / "data"
        data.mkdir(mode=0o700)
        env = dict(os.environ, GDK_BACKEND="x11", KIYORA_DATA_DIR=str(data),
                   LIBGL_ALWAYS_SOFTWARE="1")
        for name in ("KIYORA_NATIVE_LIBRARY", "KIYORA_TDJSON", "KIYORA_NATIVE_RESOURCES"):
            env.pop(name, None)
        with tempfile.TemporaryFile() as log:
            wm = subprocess.Popen(["openbox"], stdout=log, stderr=log)
            process = None
            try:
                deadline = time.monotonic() + 10
                while subprocess.run(["wmctrl", "-m"], stdout=subprocess.DEVNULL,
                                     stderr=subprocess.DEVNULL).returncode != 0:
                    if wm.poll() is not None or time.monotonic() >= deadline:
                        raise RuntimeError("Openbox did not become ready")
                    time.sleep(0.2)
                process = subprocess.Popen(["dbus-run-session", "--", str(bundle / "kiyora")],
                                           cwd=root, env=env, stdout=log, stderr=log,
                                           start_new_session=True)
                deadline = time.monotonic() + 45
                window = None
                while time.monotonic() < deadline and process.poll() is None:
                    tree = subprocess.check_output(["xwininfo", "-root", "-tree"], text=True)
                    for candidate in re.findall(r"^\s*(0x[0-9a-f]+)\s+.*$", tree, re.M):
                        try:
                            info = subprocess.check_output(["xprop", "-id", candidate, "WM_CLASS"],
                                                           text=True, stderr=subprocess.DEVNULL)
                            if "kiyora" in info.lower():
                                attrs = subprocess.check_output(["xwininfo", "-id", candidate],
                                                                text=True, stderr=subprocess.DEVNULL)
                                if "Map State: IsViewable" in attrs:
                                    window = candidate
                                    break
                        except subprocess.CalledProcessError:
                            # X11 helper windows can disappear between queries.
                            continue
                    if window:
                        break
                    time.sleep(0.5)
                if not window:
                    raise RuntimeError("No visible KIYORA window")
                # EWMH close request, equivalent to a normal window manager close.
                subprocess.run(["wmctrl", "-ic", window], check=True)
                if process.wait(timeout=20) != 0:
                    raise RuntimeError("Application exited unsuccessfully")
                print("Linux X11 window mapped and closed normally.")
            except Exception:
                log.seek(0)
                print(log.read().decode(errors="replace")[-8000:], file=sys.stderr)
                raise
            finally:
                if process is not None and process.poll() is None:
                    os.killpg(process.pid, signal.SIGTERM)
                    try:
                        process.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        os.killpg(process.pid, signal.SIGKILL)
                        process.wait()
                wm.terminate()
                wm.wait(timeout=5)


if __name__ == "__main__":
    main()
