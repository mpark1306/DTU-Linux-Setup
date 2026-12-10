"""Synkroniseringen af hjemmemappen, kørt mod midlertidige mapper.

På én Sustain-maskine blev den aldrig færdig mellem 19. august og 10. december
2026: rsync fejlede på genveje på skrivebordet, der er symlinks, `set -e`
stoppede scriptet, og Documents og Pictures blev aldrig kopieret. Testene
kører derfor de rigtige scripts med den rigtige rsync og ser på, hvad der
kommer over.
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

REPO = Path(__file__).resolve().parent.parent
SCRIPTS = REPO / "scripts"


def executable(path: Path, body: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body, encoding="utf-8")
    path.chmod(0o755)


class Sandbox(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="dtu-sync-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.home = self.tmp / "home"
        self.net = self.tmp / "net"
        self.bin = self.tmp / "bin"
        for d in (self.home, self.net, self.bin):
            d.mkdir()
        self.env = {"PATH": f"{self.bin}:{os.environ['PATH']}",
                    "HOME": str(self.home), "USER": "alice", "LC_ALL": "C"}


@unittest.skipUnless(shutil.which("rsync"), "rsync er ikke installeret")
class TestSync(Sandbox):
    def setUp(self):
        super().setUp()
        # Netværksdrevet er en almindelig mappe her, så kun spørgsmålet om
        # den er et mountpoint besvares af en stub. Den siger kun ja til stier
        # i sandkassen: læser scriptet ved en fejl maskinens egen drives.conf,
        # skal det springe over og ikke skrive på et rigtigt netværksdrev.
        # Det skete, da testene blev skrevet (10/12 2026).
        executable(self.bin / "mountpoint", f"""#!/bin/sh
for a; do last=$a; done
case "$last" in {self.tmp}/*) exit ${{FAKE_MOUNT_RC:-0}} ;; esac
exit 1
""")
        for d in ("Desktop", "Documents", "Pictures"):
            (self.home / d).mkdir()
        (self.home / "Documents" / "opgave.txt").write_text("vigtigt")
        (self.home / "Pictures" / "foto.txt").write_text("billede")
        self.remote = self.net / "Personal" / "alice"
        self.conf = self.tmp / "drives.conf"
        self.write_conf("USERNAME=alice")

    def write_conf(self, *extra: str):
        self.conf.write_text("\n".join([
            "DEPARTMENT=sustain", f"MOUNT_POINT={self.net}",
            f"REMOTE_BASE={self.remote}", *extra]) + "\n")

    def sync(self, **env):
        return subprocess.run(
            ["bash", str(SCRIPTS / "sync-homedir.sh")],
            env={**self.env, "DTU_DRIVES_CONF": str(self.conf), **env},
            capture_output=True, text=True, timeout=60)

    def log(self) -> str:
        p = self.home / ".local/share/sync-homedir.log"
        return p.read_text() if p.exists() else ""

    def test_all_three_folders_arrive(self):
        (self.home / "Desktop" / "note.txt").write_text("n")
        self.assertEqual(self.sync().returncode, 0, self.log())
        for rel in ("Desktop/note.txt", "Documents/opgave.txt", "Pictures/foto.txt"):
            with self.subTest(rel=rel):
                self.assertTrue((self.remote / rel).is_file())

    def test_a_shortcut_on_the_desktop_is_not_an_error(self):
        """SMB-drevet afviser symlinks, så de må slet ikke sendes."""
        (self.home / "Desktop" / "app.desktop").symlink_to("/findes/ikke.desktop")
        self.assertEqual(self.sync().returncode, 0, self.log())
        self.assertFalse(os.path.lexists(self.remote / "Desktop" / "app.desktop"))
        self.assertTrue((self.remote / "Documents" / "opgave.txt").is_file())

    @unittest.skipIf(os.geteuid() == 0, "root kan læse alt")
    def test_a_failing_folder_does_not_stop_the_others(self):
        secret = self.home / "Desktop" / "laast.txt"
        secret.write_text("x")
        secret.chmod(0)
        rc = self.sync().returncode
        self.assertTrue((self.remote / "Documents" / "opgave.txt").is_file())
        self.assertTrue((self.remote / "Pictures" / "foto.txt").is_file())
        # systemd og RepairBooth ser kun exitkoden.
        self.assertNotEqual(rc, 0, "en mappe fejlede, men kørslen melder succes")

    def test_a_newer_file_on_the_drive_is_kept(self):
        target = self.remote / "Documents" / "opgave.txt"
        target.parent.mkdir(parents=True)
        target.write_text("nyere fra en anden maskine")
        local = self.home / "Documents" / "opgave.txt"
        os.utime(local, (1_000_000_000, 1_000_000_000))
        self.sync()
        self.assertEqual(target.read_text(), "nyere fra en anden maskine")

    def test_another_users_files_do_not_land_in_the_owners_folder(self):
        """drives.conf kender én bruger, og drevet er monteret som den."""
        self.write_conf("USERNAME=bob")
        self.assertEqual(self.sync().returncode, 0)
        self.assertEqual(list(self.net.iterdir()), [])

    def test_the_owner_is_recognised_whatever_the_case(self):
        self.write_conf("USERNAME=Alice")
        self.sync()
        self.assertTrue((self.remote / "Documents" / "opgave.txt").is_file())

    def test_an_old_conf_without_username_still_syncs(self):
        self.write_conf()
        self.assertEqual(self.sync().returncode, 0, self.log())
        self.assertTrue((self.remote / "Documents" / "opgave.txt").is_file())

    def test_no_drive_is_skipped_quietly(self):
        self.assertEqual(self.sync(FAKE_MOUNT_RC="1").returncode, 0)
        self.assertEqual(list(self.net.iterdir()), [])

    def test_a_drive_that_refuses_is_tried_once_and_reported(self):
        """En armet automount ligner et mountpoint, også når adgangskoden er
        forkert, og hver adgang er et login-forsøg mod AD."""
        self.write_conf("USERNAME=alice")
        shutil.rmtree(self.net)
        calls = self.tmp / "calls"
        for tool in ("mkdir", "rsync"):
            real = shutil.which(tool)
            executable(self.bin / tool,
                       f'#!/bin/sh\necho "{tool} $*" >> {calls}\nexec {real} "$@"\n')
        self.assertNotEqual(self.sync().returncode, 0)
        touched = calls.read_text() if calls.exists() else ""
        self.assertNotIn(str(self.net), touched)

    def test_a_huge_log_is_cut_down(self):
        """Den gamle fejl skrev 31 MB log på én maskine."""
        p = self.home / ".local/share/sync-homedir.log"
        p.parent.mkdir(parents=True)
        p.write_text("gammel linje\n" * 600_000)
        self.sync()
        self.assertLess(p.stat().st_size, 1_000_000)
        self.assertIn("finished", p.read_text())


class TestDeployment(Sandbox):
    """setup-sync-homedir.sh køres med sine stier flyttet til en temp-mappe."""

    def deploy(self) -> Path:
        root = self.tmp / "root"
        for d in ("usr/local/bin", "etc/profile.d"):
            (root / d).mkdir(parents=True, exist_ok=True)
        executable(self.bin / "apt-get", "#!/bin/sh\nexit 0\n")
        work = self.tmp / "scripts"
        if not work.exists():
            shutil.copytree(SCRIPTS, work)
            setup = work / "setup-sync-homedir.sh"
            body = setup.read_text()
            body = body.replace('"/usr/local/bin/', f'"{root}/usr/local/bin/')
            body = body.replace('"/etc/', f'"{root}/etc/')
            body = body.replace("$EUID -ne 0", "1 -eq 0")
            setup.write_text(body)
        proc = subprocess.run(["bash", str(work / "setup-sync-homedir.sh")],
                              env=self.env, capture_output=True, text=True)
        m = re.search(r"/tmp/sync-homedir-backup-\w+", proc.stdout)
        if m:
            self.addCleanup(shutil.rmtree, m.group(0), ignore_errors=True)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        return root

    def test_the_tested_script_is_the_one_that_is_deployed(self):
        """Der var tre kopier. Den med fejlhåndtering blev aldrig udrullet."""
        deployed = self.deploy() / "usr/local/bin/sync-homedir.sh"
        self.assertEqual(deployed.read_text(), (SCRIPTS / "sync-homedir.sh").read_text())
        self.assertEqual(stat.S_IMODE(deployed.stat().st_mode), 0o755)

    def test_no_other_script_carries_its_own_copy(self):
        for path in SCRIPTS.rglob("*.sh"):
            with self.subTest(script=path.name):
                self.assertNotRegex(path.read_text(), r'cat > "\$SYNC_SCRIPT"')

    def test_it_does_not_run_every_half_minute(self):
        """Med en gammel adgangskode er hver kørsel et login-forsøg."""
        timer = self.deploy() / "etc/skel/.config/systemd/user/sync-homedir.timer"
        value = re.search(r"^OnUnitActiveSec=(.+)$", timer.read_text(), re.M).group(1)
        out = subprocess.run(["systemd-analyze", "timespan", value],
                             capture_output=True, text=True, env=self.env).stdout
        usec = int(re.search(r"(?:μs|us): (\d+)", out).group(1))
        self.assertGreaterEqual(usec, 30 * 60 * 1_000_000)


class TestLoginTrigger(TestDeployment):
    """profile.d-scriptet køres i den login-shell, brugeren venter på."""

    test_the_tested_script_is_the_one_that_is_deployed = None
    test_no_other_script_carries_its_own_copy = None
    test_it_does_not_run_every_half_minute = None

    def setUp(self):
        super().setUp()
        self.calls = self.tmp / "systemctl-calls"
        # Som den rigtige: start af en oneshot venter på at den er færdig,
        # medmindre --no-block er givet.
        executable(self.bin / "systemctl", f"""#!/bin/sh
echo "$*" >> {self.calls}
case "$*" in
  *--no-block*) ;;
  *start*sync-homedir.service*) sleep 20 ;;
esac
""")
        self.root = self.deploy()
        self.units = self.home / ".config/systemd/user"

    def login(self, **env):
        trigger = self.tmp / "login.sh"
        trigger.write_text((self.root / "etc/profile.d/sync-homedir-login.sh")
                           .read_text().replace("/etc/skel", f"{self.root}/etc/skel"))
        return subprocess.run(["sh", "-c", f". {trigger}; echo videre"],
                              env={**self.env, **env}, capture_output=True,
                              text=True, timeout=5)

    def test_login_does_not_wait_for_the_sync(self):
        self.assertIn("videre", self.login().stdout)
        self.assertIn("start", self.calls.read_text())

    def test_an_existing_user_gets_the_new_timer(self):
        """Skel kopieres kun, når en konto oprettes."""
        self.units.mkdir(parents=True)
        for f in ("sync-homedir.timer", "sync-homedir.service"):
            (self.units / f).write_text("[Timer]\nOnUnitActiveSec=30s\n")
        self.login()
        self.assertNotIn("30s", (self.units / "sync-homedir.timer").read_text())
        self.assertRegex(self.calls.read_text(), r"restart.*sync-homedir\.timer")

    def test_an_up_to_date_timer_is_not_restarted(self):
        shutil.copytree(self.root / "etc/skel/.config/systemd/user", self.units)
        self.login()
        self.assertNotIn("restart", self.calls.read_text())

    def test_an_account_without_the_units_does_not_start_syncing(self):
        """En lokal administrator skal ikke pludselig kopiere sine filer."""
        self.login()
        self.assertFalse((self.units / "sync-homedir.timer").exists())

    def test_root_is_left_alone(self):
        self.login(USER="root")
        self.assertFalse(self.calls.exists())


if __name__ == "__main__":
    unittest.main()
