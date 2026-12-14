"""Netværksdrevene er kun for den bruger, de er monteret som.

De blev monteret med dir_mode=0770 og brugerens primære gruppe, som for alle
er "domain users". Enhver anden domænebruger på maskinen kunne derfor læse og
skrive i den førstes P- og M-drev med den førstes rettigheder.
"""

from __future__ import annotations

import os
import re
import shutil
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent.parent / "scripts"


class TestDriveModes(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="dtu-modes-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.fstab = self.tmp / "fstab"
        self.fstab.write_text("UUID=1 / ext4 defaults 0 1\n")
        (self.tmp / "bin").mkdir()
        for tool in ("systemctl", "umount"):
            p = self.tmp / "bin" / tool
            p.write_text("#!/bin/sh\nexit 0\n")
            p.chmod(0o755)
        # fstab-stien står i funktionerne, så den flyttes i en kopi.
        common = self.tmp / "common.sh"
        common.write_text((SCRIPTS / "common.sh").read_text()
                          .replace("/etc/fstab", str(self.fstab)))

    def run_common(self, code):
        env = {"PATH": f"{self.tmp}/bin:{os.environ['PATH']}",
               "SITE_CONF": "/findes/ikke", "MP": str(self.tmp / "mnt")}
        subprocess.run(["bash", "-euc", f'source "{self.tmp}/common.sh"; {code}'],
                       env=env, check=True, capture_output=True, text=True)

    def assert_owner_only(self, line):
        self.assertIn("dir_mode=0700", line)
        self.assertIn("file_mode=0600", line)
        # Målt i en VM 14/12 2026: med standarden (60) hang en åben mappe
        # i 206 s, når serveren forsvandt, med 10 i 56 s. Udfald på 15 og
        # 30 s gav ingen fejl med nogen af dem.
        self.assertEqual(line.count("echo_interval=10"), 1, line)

    def test_q_and_p_drive(self):
        self.run_common('SERVER=s Q_SHARE_PATH=q P_SHARE_PATH=p CIFS_OPTS=serverino; '
                        'sustain_write_fstab "$MP/Q" "$MP/P" /c "$(id -u)" "$(id -g)"')
        lines = [ln for ln in self.fstab.read_text().splitlines() if " cifs " in ln]
        self.assertEqual(len(lines), 2)
        for ln in lines:
            self.assert_owner_only(ln)
        self.assertEqual(stat.S_IMODE((self.tmp / "mnt/P").stat().st_mode), 0o700)

    def test_m_and_o_drive(self):
        self.run_common('cifs_setup_share s p "$MP/M" /c "$(id -u)" "$(id -g)"')
        self.assert_owner_only(self.fstab.read_text())
        self.assertEqual(stat.S_IMODE((self.tmp / "mnt/M").stat().st_mode), 0o700)

    def test_the_lines_the_module_writes_itself(self):
        body = (SCRIPTS / "ubuntu/qdrive.sh").read_text()
        lines = "\n".join(re.findall(r"^(?:P_)?FSTAB_LINE=.*$", body, re.M))
        self.run_common(
            'SERVER=s SHARE_PATH=q P_SHARE_PATH=p MOUNTPOINT=/q P_MOUNTPOINT=/p '
            'CREDS_FILE=/c UID_NUM=1 GID_NUM=1 CIFS_OPTS=serverino; '
            f'{lines}\nprintf "%s\\n%s\\n" "$FSTAB_LINE" "$P_FSTAB_LINE" > "{self.fstab}"')
        written = self.fstab.read_text().splitlines()
        self.assertEqual(len(written), 2)
        for ln in written:
            self.assert_owner_only(ln)

    def test_a_machine_already_set_up_is_tightened(self):
        old = ("UUID=1 / ext4 defaults 0 1\n"
               "//s/q$ /mnt/Qdrev cifs credentials=/c,dir_mode=0770,file_mode=0660,nofail 0 0\n"
               "//s/x /mnt/lab cifs credentials=/d,dir_mode=0770,file_mode=0660 0 0\n")
        self.fstab.write_text(old)
        self.run_common(f'cifs_tighten_fstab "{self.fstab}"')
        root, q, lab = self.fstab.read_text().splitlines()
        self.assert_owner_only(q)
        # En anden kørsel må ikke tilføje den igen.
        self.run_common(f'cifs_tighten_fstab "{self.fstab}"')
        self.assertEqual(self.fstab.read_text().splitlines()[1], q)
        self.assertIn("credentials=/c", q)
        # Et drev, nogen selv har sat op, er ikke vores.
        self.assertEqual([root, lab], [old.splitlines()[0], old.splitlines()[2]])
        self.assertEqual(len(list(self.tmp.glob("fstab.bak-dtu-*"))), 1)

    def test_nothing_is_written_when_nothing_needs_it(self):
        self.run_common(f'cifs_tighten_fstab "{self.fstab}"')
        self.assertEqual(list(self.tmp.glob("fstab.bak-dtu-*")), [])


if __name__ == "__main__":
    unittest.main()
