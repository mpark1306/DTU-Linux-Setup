"""TPM2 Re-bind, kørt med falske clevis, cryptsetup, mokutil og lsblk.

På en disk uden TPM-binding sagde modulet "Every binding works. The machine
will unlock itself at the next boot." Der var ingen binding, og maskinen bad
stadig om adgangskoden ved opstart (HP ZBook, 11/12 2026).
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent.parent / "scripts"


class TestRebind(unittest.TestCase):
    def run_rebind(self, clevis_list: str, unlocks: bool = True):
        tmp = Path(tempfile.mkdtemp(prefix="dtu-rebind-"))
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        (tmp / "ubuntu").mkdir()
        shutil.copy(SCRIPTS / "ubuntu" / "tpm2-rebind.sh", tmp / "ubuntu")
        # Scriptet kræver root. Kun den kontrol er slået fra i kopien.
        (tmp / "common.sh").write_text(
            (SCRIPTS / "common.sh").read_text() + "\nneed_root() { :; }\n")
        bin_ = tmp / "bin"
        bin_.mkdir()
        for name, body in {
            "mokutil": 'echo "SecureBoot enabled"',
            "lsblk": 'echo "faldisk crypto_LUKS"',
            "cryptsetup": "exit 0",
            "clevis": f'case "$1 $2" in "luks list") printf "%s" "{clevis_list}";; '
                      f'"luks pass") exit {0 if unlocks else 1};; esac',
        }.items():
            (bin_ / name).write_text(f"#!/bin/sh\n{body}\n")
            (bin_ / name).chmod(0o755)
        return subprocess.run(
            ["bash", str(tmp / "ubuntu" / "tpm2-rebind.sh")], capture_output=True,
            text=True, stdin=subprocess.DEVNULL, timeout=30,
            env={**os.environ, "PATH": f"{bin_}:{os.environ['PATH']}",
                 "SITE_CONF": "/findes/ikke", "DTU_CRYPTTAB": "/findes/ikke"})

    def test_a_disk_without_a_binding_is_not_reported_as_fine(self):
        proc = self.run_rebind(clevis_list="")
        out = proc.stdout + proc.stderr
        self.assertNotIn("Every binding works", out)
        self.assertIn("TPM2 Auto-Unlock", out)
        # GUI'en viser kun grønt eller rødt, ud fra exitkoden.
        self.assertNotEqual(proc.returncode, 0)

    def test_a_working_binding_is_left_alone(self):
        proc = self.run_rebind(clevis_list='1: tpm2 \'{"hash":"sha256"}\'\n')
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("Every binding works", proc.stdout)


if __name__ == "__main__":
    unittest.main()
