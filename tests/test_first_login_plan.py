"""Hvad første login beder om, og hvad den kører.

HP ZBook, 26.04, 14/12 2026: drevene blev sat op fra programmet, efter at
første login var fejlet. Velkomstdialogen kom alligevel ved hvert login og
ville sætte alt op forfra, med nye prøvemonteringer mod drevene. Og teksten
nævnte "FollowMe printers" også for AIT, der får WebPrint.
"""

from __future__ import annotations

import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "scripts" / "dtu-first-login.sh"


def section(start: str, end: str) -> str:
    text = SCRIPT.read_text(encoding="utf-8")
    a, b = text.find(start), text.find(end)
    assert 0 <= a < b, f"markørerne {start!r}/{end!r} findes ikke længere"
    return text[a:b]


class Plan(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="dtu-plan-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.home = self.tmp / "home"
        self.home.mkdir()
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.conf = self.tmp / "drives.conf"
        self.fstab = self.tmp / "fstab"
        self.fstab.write_text("")
        self.printers = ""
        self.wifi_device = True
        self.wifi_identity = ""

    def stubs(self):
        devs = "wlp0s20f3:wifi\nenp0:ethernet" if self.wifi_device else "enp0:ethernet"
        for name, body in {
            "lpstat": f'printf "%s" "{self.printers}"',
            "nmcli": f'''case "$*" in
  *"device"*) printf "%s\\n" "{devs}";;
  *"connection show uuid"*) case "$*" in *ssid*) echo DTUSecure;; *) echo "{self.wifi_identity}";; esac;;
  *"connection show"*) [ -n "{self.wifi_identity}" ] && echo "u1:802-11-wireless";;
esac''',
            "kdialog": f'echo "$*" >> {self.tmp}/dialogs',
        }.items():
            (self.bin / name).write_text(f"#!/bin/sh\n{body}\n")
            (self.bin / name).chmod(0o755)

    def run_plan(self, dept="sustain", user="alice"):
        self.stubs()
        code = "\n".join([
            "set -euo pipefail", f"DEPARTMENT={dept}", "DIALOG=kdialog",
            f"MARKER={self.home}/.config/done",
            section("# ── Helper functions", "# ── Keyboard layout"),
            "change_local_admin_password() { echo ADMINPW >> " + f"{self.tmp}/dialogs; }}",
            section("# ── Department labels", "# ── Keyboard layout, before"),
            "echo FORTSAETTER",
        ])
        env = {"PATH": f"{self.bin}:/usr/bin:/bin", "HOME": str(self.home),
               "USER": user, "DTU_DRIVES_CONF": str(self.conf),
               "DTU_FSTAB": str(self.fstab)}
        proc = subprocess.run(["bash", "-c", code], capture_output=True,
                              text=True, env=env, timeout=20)
        dialogs = (self.tmp / "dialogs").read_text() if (self.tmp / "dialogs").exists() else ""
        return proc, dialogs

    def drives_done_for(self, user):
        creds = self.home / f".smbcred-x"
        creds.write_text("username=x\n")
        self.conf.write_text(f"DEPARTMENT=sustain\nUSERNAME={user}\n")
        self.fstab.write_text(f"//s/q /mnt/Qdrev cifs credentials={creds},uid=1 0 0\n")

    # ── teksten ──
    def test_a_new_sustain_user_is_told_about_all_three(self):
        proc, dialogs = self.run_plan()
        self.assertIn("FORTSAETTER", proc.stdout, proc.stderr)
        for item in ("Q and P network drives", "FollowMe printers", "DTUSecure Wi-Fi"):
            self.assertIn(item, dialogs)

    def test_ait_is_told_about_its_own_printing(self):
        _, dialogs = self.run_plan(dept="ait")
        self.assertIn("O and M network drives", dialogs)
        self.assertIn("WebPrint", dialogs)
        self.assertNotIn("FollowMe", dialogs)

    # ── det, der allerede virker ──
    def test_drives_set_up_for_this_user_are_not_mentioned(self):
        self.drives_done_for("alice")
        _, dialogs = self.run_plan()
        self.assertNotIn("network drives", dialogs)
        self.assertIn("FollowMe printers", dialogs)

    def test_drives_set_up_for_someone_else_still_count_as_missing(self):
        self.drives_done_for("bob")
        _, dialogs = self.run_plan()
        self.assertIn("Q and P network drives", dialogs)

    def test_a_machine_without_wifi_is_not_offered_wifi(self):
        self.wifi_device = False
        _, dialogs = self.run_plan()
        self.assertNotIn("Wi-Fi", dialogs)

    def test_when_nothing_is_missing_there_is_no_dialog_and_it_is_marked_done(self):
        self.drives_done_for("alice")
        self.printers = "FollowMe-MFP-KM-PCL\nFollowMe-Plot-HPZ9-PCL\n"
        self.wifi_identity = "alice@win.dtu.dk"
        proc, dialogs = self.run_plan()
        self.assertNotIn("FORTSAETTER", proc.stdout)
        self.assertNotIn("Welcome", dialogs)
        self.assertIn("ADMINPW", dialogs)
        self.assertTrue((self.home / ".config" / "done").exists())


class TestOnlyMissingStepsRun(unittest.TestCase):
    def test_each_step_is_guarded_by_the_plan(self):
        for start, end, step in (
            ("# ── Run drive setup", "# ── Run FollowMe setup", "drives"),
            ("# ── Run FollowMe setup", "# ── Run WiFi setup", "printers"),
            ("# ── Run WiFi setup", "# ── Skift koden", "wifi"),
        ):
            with self.subTest(step=step):
                self.assertRegex(section(start, end), rf"if needs {step}; then")

    def test_the_marker_is_only_written_when_nothing_is_missing(self):
        """Ellers bliver et trin, der fejlede, aldrig prøvet igen."""
        tail = section("# ── Mark as done", "show_message \"${DEPT_LABEL} – Finished\"")
        self.assertIn("missing_steps", tail)


if __name__ == "__main__":
    unittest.main()
