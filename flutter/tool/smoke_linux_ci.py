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


POLL_INTERVAL = 0.25
WINDOW_SETTLE_SECONDS = 2.0


def query(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.DEVNULL,
                                   timeout=3)


def managed_window(process):
    """Only a visible, managed application window can receive a normal close."""
    for line in query("wmctrl", "-lpG").splitlines():
        fields = line.split(maxsplit=8)
        if len(fields) < 8 or not re.fullmatch(r"0x[0-9a-fA-F]+", fields[0]):
            continue
        window = fields[0]
        try:
            pid = int(fields[2])
            if pid <= 0 or os.getpgid(pid) != process.pid:
                continue
            # wmctrl enumerates the WM's client list, not temporary GTK children.
            props = query("xprop", "-id", window, "WM_CLASS", "WM_PROTOCOLS")
            if not re.search(r'^WM_CLASS\(STRING\) = .*"(?:kiyora|io\.github\.arkfarin\.kiyora)"',
                             props, re.M | re.I):
                continue
            if not re.search(r"^WM_PROTOCOLS\(ATOM\):.*\bWM_DELETE_WINDOW\b", props, re.M):
                continue
            attrs = query("xwininfo", "-id", window)
            if "Map State: IsViewable" not in attrs:
                continue
            width, height = map(int, fields[5:7])
            if width >= 720 and height >= 540:
                return window, width, height
        except (ProcessLookupError, ValueError, subprocess.SubprocessError):
            # X11 windows and their owning processes can disappear between queries.
            continue
    return None


def wait_for_window(process, timeout=45):
    deadline = time.monotonic() + timeout
    previous = None
    since = None
    while time.monotonic() < deadline:
        code = process.poll()
        if code is not None:
            raise RuntimeError(f"Application exited before normal close (status {code})")
        try:
            current = managed_window(process)
        except subprocess.SubprocessError:
            # A busy X server can temporarily fail the client-list query.
            # Require a fresh uninterrupted settling interval before close.
            current = None
        now = time.monotonic()
        if current != previous:
            previous, since = current, now
        elif current is not None and since is not None and now - since >= WINDOW_SETTLE_SECONDS:
            # Mapping follows the first Flutter frame, but Openbox may still
            # configure a new client size. Do not tear down the renderer during
            # this initial configure/paint cycle.
            if process.poll() is None:
                return current[0]
        time.sleep(POLL_INTERVAL)
    raise RuntimeError(f"No stable, visible KIYORA window; last candidate: {previous}")


def close_window(process, window):
    code = process.poll()
    if code is not None:
        raise RuntimeError(f"Application exited before normal close (status {code})")
    # EWMH close request, equivalent to a normal window manager close.
    subprocess.run(["wmctrl", "-ic", window], check=True, timeout=3)
    code = process.wait(timeout=20)
    if code != 0:
        raise RuntimeError(f"Application exited unsuccessfully (status {code})")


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
                                     stderr=subprocess.DEVNULL, timeout=3).returncode != 0:
                    if wm.poll() is not None or time.monotonic() >= deadline:
                        raise RuntimeError("Openbox did not become ready")
                    time.sleep(0.2)
                process = subprocess.Popen(["dbus-run-session", "--", str(bundle / "kiyora")],
                                           cwd=root, env=env, stdout=log, stderr=log,
                                           start_new_session=True)
                window = wait_for_window(process)
                close_window(process, window)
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
