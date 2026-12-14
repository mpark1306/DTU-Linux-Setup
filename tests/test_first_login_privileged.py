"""Første login's tre blokke, der kører et modul som root (drev, print, WiFi).

HP ZBook, 26.04, 14/12 2026: brugeren godkendte, pkexec startede, og drevene
blev aldrig sat op. Tre fejl oven i hinanden:

1. Wrapperen skrev selv i loggen, som brugeren havde oprettet i /tmp. Med
   fs.protected_regular=2 må root ikke det (bevist i en VM), så modulet
   startede aldrig.
2. Fejlede pkexec, stoppede scriptet på "wait" under set -e, før fejlbeskeden.
3. Bjælken lukkes med qdbus, som ikke findes på 26.04 (der hedder den qdbus6),
   så den blev stående og lignede et program, der hang.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent.parent / "scripts" / "dtu-first-login.sh"
BLOCKS = {
    "drives": ("# ── Run drive setup", "# ── Run FollowMe setup", "QDRIVE"),
    "followme": ("# ── Run FollowMe setup", "# ── Run WiFi setup", "FOLLOWME"),
}


def body() -> str:
    return SCRIPT.read_text(encoding="utf-8")


def slice_(start: str, end: str) -> str:
    text = body()
    a, b = text.find(start), text.find(end)
    assert 0 <= a < b, f"markørerne {start!r}/{end!r} findes ikke længere"
    return text[a:b]


class TestPrivilegedBlocks(unittest.TestCase):
    def run_block(self, name: str, pkexec_rc: int):
        tmp = Path(tempfile.mkdtemp(prefix="dtu-fl-"))
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        calls, bin_ = tmp / "calls", tmp / "bin"
        bin_.mkdir()
        scripts = tmp / "scripts"
        scripts.mkdir()
        for mod in ("qdrive.sh", "followme.sh"):
            (scripts / mod).write_text('echo "modulet koerte som $(id -un)"\n')
        stubs = {
            # Som pkexec: kører det, den får på stdin, eller afviser.
            "pkexec": f'echo "pkexec $*" >> {calls}\n'
                      + ('exec "$@"' if pkexec_rc == 0 else
                         f'echo "Error executing command as another user: Not authorized" >&2; exit {pkexec_rc}'),
            "kdialog": f'echo "kdialog $*" >> {calls}\n'
                       'case "$*" in *--progressbar*) echo "org.kde.kdialog-1 /ProgressDialog";; esac',
            "qdbus6": f'echo "qdbus6 $*" >> {calls}',
        }
        for n, b in stubs.items():
            (bin_ / n).write_text(f"#!/bin/sh\n{b}\n")
            (bin_ / n).chmod(0o755)
        start, end, prefix = BLOCKS[name]
        helpers = slice_("# ── Helper functions", "# ── Keyboard layout")
        code = "\n".join([
            "set -euo pipefail", "DIALOG=kdialog", "DEPT_LABEL=Test",
            "DRIVE_TEXT=drevene", "DEPARTMENT=sustain", f"SCRIPTS_DIR={scripts}",
            "DTU_USERNAME=u DTU_PASSWORD=p LOGIN_USER=u", helpers,
            # Blokkene køres her, som når trinnet mangler for brugeren.
            "needs() { return 0; }",
            slice_(start, end), f'echo "LOG=${prefix}_LOG"', "echo blokken-faerdig",
        ])
        env = {"PATH": f"{bin_}:/usr/bin:/bin", "HOME": str(tmp)}
        proc = subprocess.run(["bash", "-c", code], capture_output=True,
                              text=True, env=env, timeout=30)
        log = re.search(r"^LOG=(.+)$", proc.stdout, re.M)
        if log:
            self.addCleanup(lambda p=log.group(1): os.path.exists(p) and os.remove(p))
        return proc, (calls.read_text() if calls.exists() else ""), log

    def test_the_module_runs_and_its_output_reaches_the_log(self):
        for name in BLOCKS:
            with self.subTest(block=name):
                proc, calls, log = self.run_block(name, 0)
                self.assertIn("blokken-faerdig", proc.stdout, proc.stderr)
                self.assertIn("modulet koerte", Path(log.group(1)).read_text())
                self.assertIn("--msgbox", calls)

    def test_a_failed_pkexec_shows_an_error_instead_of_stopping(self):
        for name in BLOCKS:
            with self.subTest(block=name):
                proc, calls, log = self.run_block(name, 126)
                self.assertIn("blokken-faerdig", proc.stdout, proc.stderr)
                self.assertIn("--error", calls)
                # Så kan IT se, hvorfor det fejlede.
                self.assertIn("Not authorized", Path(log.group(1)).read_text())

    def test_the_progress_bar_is_closed_on_26_04(self):
        _, calls, _ = self.run_block("drives", 0)
        self.assertRegex(calls, r"qdbus6 org\.kde\.kdialog-1 /ProgressDialog close")

    def test_root_never_opens_the_users_log_itself(self):
        """Kan ikke genskabes uden root, så det er en tekstregel. Det, root
        kører, er det, der står mellem WRAPEOF-markørerne."""
        for wrapper in re.findall(r"<<WRAPEOF[^\n]*\n(.*?)\nWRAPEOF", body(), re.S):
            with self.subTest(wrapper=wrapper.splitlines()[-1][:60]):
                self.assertNotRegex(wrapper, r"_LOG")


if __name__ == "__main__":
    unittest.main()
