"""Regression tests for the real X11 window selection and close path."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

import smoke_linux_ci as smoke


class SmokeTests(unittest.TestCase):
    def test_selects_only_owned_visible_managed_window_with_delete_protocol(self):
        process = Mock(pid=100)
        clients = "\n".join(
            f"0x{index:08x} 0 {pid} 10 20 {width} 720 localhost KIYORA"
            for index, pid, width in [(1, 90, 1280), (2, 101, 1280),
                                      (3, 101, 1280), (4, 101, 1280),
                                      (5, 101, 100), (6, 101, 1280)]
        )

        def query(*args):
            if args[0] == "wmctrl":
                return clients
            index = int(args[2], 16)
            if args[0] == "xprop":
                klass = '"Other", "Other"' if index == 2 else '"kiyora", "KIYORA"'
                protocol = "WM_TAKE_FOCUS" if index == 3 else "WM_DELETE_WINDOW, WM_TAKE_FOCUS"
                return f"WM_CLASS(STRING) = {klass}\nWM_PROTOCOLS(ATOM): protocols  {protocol}\n"
            return "Map State: IsUnMapped" if index == 4 else "Map State: IsViewable"

        with patch.object(smoke, "query", side_effect=query), \
                patch.object(smoke.os, "getpgid", side_effect=lambda pid: 100 if pid == 101 else 90):
            self.assertEqual(smoke.managed_window(process), ("0x00000006", 1280, 720))

    def test_resize_and_unmap_restart_settle_timer(self):
        process = Mock()
        process.poll.return_value = None
        now = 0.0
        first = ("0x01", 1280, 720)
        resized = ("0x01", 1278, 720)

        def sleep(duration):
            nonlocal now
            now += duration

        def window(_process):
            if now < 1:
                return first
            if now < 1.5:
                return None
            return resized

        with patch.object(smoke.time, "monotonic", side_effect=lambda: now), \
                patch.object(smoke.time, "sleep", side_effect=sleep), \
                patch.object(smoke, "managed_window", side_effect=window):
            self.assertEqual(smoke.wait_for_window(process), "0x01")
        self.assertGreaterEqual(now, 1.5 + smoke.WINDOW_SETTLE_SECONDS)

    def test_timed_out_candidate_does_not_hide_other_managed_windows(self):
        process = Mock(pid=100)

        def query(*args):
            if args[0] == "wmctrl":
                return ("0x01 0 101 10 20 1280 720 localhost KIYORA\n"
                        "0x02 0 101 10 20 1280 720 localhost KIYORA")
            if args[2] == "0x01":
                raise subprocess.TimeoutExpired(args, 3)
            if args[0] == "xprop":
                return ('WM_CLASS(STRING) = "kiyora", "KIYORA"\n'
                        'WM_PROTOCOLS(ATOM): protocols  WM_DELETE_WINDOW\n')
            return "Map State: IsViewable"

        with patch.object(smoke, "query", side_effect=query), \
                patch.object(smoke.os, "getpgid", return_value=100):
            self.assertEqual(smoke.managed_window(process), ("0x02", 1280, 720))

    def test_failed_window_listing_restarts_settle_timer(self):
        process = Mock()
        process.poll.return_value = None
        now = 0.0
        candidate = ("0x01", 1280, 720)

        def sleep(duration):
            nonlocal now
            now += duration

        def window(_process):
            if 1 <= now < 1.5:
                raise subprocess.TimeoutExpired(["wmctrl", "-lpG"], 3)
            return candidate

        with patch.object(smoke.time, "monotonic", side_effect=lambda: now), \
                patch.object(smoke.time, "sleep", side_effect=sleep), \
                patch.object(smoke, "managed_window", side_effect=window):
            self.assertEqual(smoke.wait_for_window(process), "0x01")
        self.assertGreaterEqual(now, 1.5 + smoke.WINDOW_SETTLE_SECONDS)

    def test_persistent_window_query_failure_still_fails_smoke(self):
        process = Mock()
        process.poll.return_value = None
        now = 0.0

        def sleep(duration):
            nonlocal now
            now += duration

        with patch.object(smoke.time, "monotonic", side_effect=lambda: now), \
                patch.object(smoke.time, "sleep", side_effect=sleep), \
                patch.object(smoke, "managed_window", side_effect=subprocess.CalledProcessError(1, "wmctrl")):
            with self.assertRaisesRegex(RuntimeError, "No stable, visible KIYORA window"):
                smoke.wait_for_window(process, timeout=1)

    def test_early_exit_is_a_failure_even_if_status_zero(self):
        process = Mock()
        process.poll.return_value = 0
        with self.assertRaisesRegex(RuntimeError, "before normal close.*status 0"):
            smoke.wait_for_window(process)
        with patch.object(smoke.subprocess, "run") as run:
            with self.assertRaisesRegex(RuntimeError, "before normal close.*status 0"):
                smoke.close_window(process, "0x01")
            run.assert_not_called()

    def test_nonzero_close_status_fails_and_is_reported(self):
        process = Mock()
        process.poll.return_value = None
        process.wait.return_value = 139
        with patch.object(smoke.subprocess, "run") as run:
            with self.assertRaisesRegex(RuntimeError, "status 139"):
                smoke.close_window(process, "0x01")
            run.assert_called_once_with(["wmctrl", "-ic", "0x01"], check=True, timeout=3)

    def test_real_gtk_window_resize_and_normal_close(self):
        # Use the same Openbox/Xvfb/GTK tools as the release smoke. The fixture
        # deliberately resizes after mapping and rejects an early WM close.
        required = ("xvfb-run", "Xvfb", "xauth", "openbox", "wmctrl", "xprop",
                    "xwininfo", "dbus-run-session", "cc", "pkg-config")
        missing = [name for name in required if not shutil.which(name)]
        if missing:
            if os.environ.get("CI") == "true":
                self.fail(f"Missing CI smoke dependencies: {missing}")
            self.skipTest(f"Missing X11 test dependencies: {missing}")
        with tempfile.TemporaryDirectory(prefix="kiyora-gtk-fixture-") as temporary:
            root = Path(temporary)
            source = root / "fixture.c"
            source.write_text(r'''
#include <gtk/gtk.h>
static gint64 resized_at;
static int result = 1;
static gboolean resize_window(gpointer window) {
    gtk_window_resize(GTK_WINDOW(window), 1100, 650);
    resized_at = g_get_monotonic_time();
    return G_SOURCE_REMOVE;
}
static gboolean close_window(GtkWidget *widget, GdkEvent *event, gpointer data) {
    result = !resized_at || g_get_monotonic_time() - resized_at < 1800000;
    gtk_main_quit();
    return FALSE;
}
int main(int argc, char **argv) {
    gtk_init(&argc, &argv);
    GtkWidget *window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
    gtk_window_set_wmclass(GTK_WINDOW(window), "kiyora", "KIYORA");
    gtk_window_set_title(GTK_WINDOW(window), "KIYORA");
    gtk_window_set_default_size(GTK_WINDOW(window), 1280, 720);
    g_signal_connect(window, "delete-event", G_CALLBACK(close_window), NULL);
    gtk_widget_show_all(window);
    g_timeout_add(500, resize_window, window);
    gtk_main();
    return result;
}
''')
            flags = subprocess.check_output(["pkg-config", "--cflags", "--libs", "gtk+-3.0"], text=True).split()
            binary = root / "kiyora"
            subprocess.run(["cc", str(source), "-o", str(binary), *flags], check=True, timeout=30)
            # The fixture stands in for the executable AppImage runtime; CI
            # additionally launches the actual generated AppImage.
            image = root / "fixture.AppImage"
            binary.rename(image)
            result = subprocess.run(["xvfb-run", "-a", "-s", "-screen 0 1600x1000x24",
                                     sys.executable, str(Path(smoke.__file__)), str(image)],
                                    capture_output=True, text=True, timeout=80)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("window mapped and closed normally", result.stdout)


if __name__ == "__main__":
    unittest.main()
