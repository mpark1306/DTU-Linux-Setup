"""Netværks-hook'en til drevene, som den ligger på en rigtig maskine.

De andre tests læser kildeteksten. Derfor opdagede ingen, at hook'en aldrig
har kørt: dtu-drives-reselect.sh blev installeret i /usr/local/bin uden
common.sh og stoppede på linje 17 på hver maskine siden v1.4.0.
"""

from __future__ import annotations

import os
import re
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SCRIPTS = REPO / "scripts"


class Sandbox(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="dtu-hook-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)


@unittest.skipIf(os.geteuid() == 0, "scriptet ville køre rigtigt som root")
class TestInstalledReselect(Sandbox):
    def install(self) -> Path:
        """Kør install-linjerne fra deploy-scriptet mod en temp-mappe."""
        local = self.tmp / "usr/local"
        (local / "bin").mkdir(parents=True)
        body = (SCRIPTS / "deploy-drives-autoswitch.sh").read_text()
        lines = [ln for ln in body.splitlines()
                 if re.match(r"(install |NOTIFY_SCRIPT=|RESELECT_SCRIPT=)", ln)]
        script = "\n".join(lines).replace("/usr/local", str(local))
        subprocess.run(["bash", "-euc", script], check=True,
                       env={**os.environ, "SCRIPT_DIR": str(SCRIPTS)})
        return local / "bin" / "dtu-drives-reselect.sh"

    def test_it_gets_past_loading_its_helpers(self):
        proc = subprocess.run(["bash", str(self.install())], capture_output=True,
                              text=True, env={**os.environ,
                                              "DTU_DRIVES_CONF": "/findes/ikke"})
        self.assertNotIn("No such file", proc.stderr)
        # Som almindelig bruger er root-kontrollen det første, den møder.
        self.assertIn("Must run as root", proc.stdout + proc.stderr)

    def test_it_loads_the_profile_of_the_machines_department(self):
        """common.sh læser kun dtu-<afdeling>.env, når DTU_DEPARTMENT er sat,
        og det er den ikke, når NetworkManager kalder."""
        (self.tmp / "common.sh").write_text('echo "dept=${DTU_DEPARTMENT:-}"; exit 0\n')
        shutil.copy(SCRIPTS / "dtu-drives-reselect.sh", self.tmp)
        conf = self.tmp / "drives.conf"
        conf.write_text("DEPARTMENT=sustain\nTARGET=dfs-root\n")
        env = {k: v for k, v in os.environ.items() if k != "DTU_DEPARTMENT"}
        out = subprocess.run(["bash", str(self.tmp / "dtu-drives-reselect.sh")],
                             capture_output=True, text=True,
                             env={**env, "DTU_DRIVES_CONF": str(conf)}).stdout
        self.assertIn("dept=sustain", out)


class TestDispatcherHook(Sandbox):
    def fire(self, reselect: str, *events, expect_runs: int):
        """Kør den genererede hook med et falsk reselect-script."""
        deploy = (SCRIPTS / "deploy-drives-autoswitch.sh").read_text()
        hook = re.search(r'cat > "\$DISPATCHER_HOOK" <<HOOK\n(.*?)\nHOOK\n',
                         deploy, re.S).group(1).replace("\\$", "$")
        self.runs, self.notified = self.tmp / "runs", self.tmp / "notified"
        tools = self.tmp / "bin"
        tools.mkdir()
        for name, body in {
            "reselect": f"echo run >> {self.runs}\nN=$(wc -l < {self.runs})\n{reselect}",
            "notify": f"echo $1 >> {self.notified}",
            "loginctl": 'case "$*" in list*) echo 1;; *Type*) echo wayland;; *) echo alice;; esac',
        }.items():
            (tools / name).write_text(f"#!/bin/sh\n{body}\n")
            (tools / name).chmod(0o755)
        for old, new in (("/usr/local/bin/dtu-drives-reselect.sh", f"{tools}/reselect"),
                         ("${NOTIFY_SCRIPT}", f"{tools}/notify"),
                         ("RETRY_AFTER=15", "RETRY_AFTER=1"),
                         ("/var/lock/", f"{self.tmp}/"), ("/var/log/", f"{self.tmp}/")):
            self.assertIn(old, hook)
            hook = hook.replace(old, new)
        path = self.tmp / "hook"
        path.write_text(hook)
        for iface, action in events:
            # timeout: NetworkManager venter på scriptet, så det skal vende
            # tilbage med det samme.
            subprocess.run(["bash", str(path), iface, action], timeout=1,
                           env={**os.environ, "PATH": f"{tools}:{os.environ['PATH']}"})
            time.sleep(0.3)
        deadline = time.time() + 15
        while time.time() < deadline and self.count(self.runs) < expect_runs:
            time.sleep(0.1)
        time.sleep(1.5)
        self.assertEqual(self.count(self.runs), expect_runs)

    @staticmethod
    def count(path: Path) -> int:
        return len(path.read_text().splitlines()) if path.exists() else 0

    def test_a_change_during_a_run_is_not_lost(self):
        """Kablet trækkes ud, og WiFi kommer op mens den første kørsel stadig
        leder. Blev den anden hændelse smidt væk, forblev drevene slået fra."""
        self.fire("sleep 2", ("eth0", "down"), ("wlan0", "up"), expect_runs=2)

    def test_a_short_gap_between_networks_is_not_announced(self):
        self.fire("[ $N -gt 1 ] || exit 75", ("eth0", "down"), expect_runs=2)
        self.assertEqual(self.count(self.notified), 0)

    def test_the_user_is_told_once_when_nothing_answers(self):
        """To hændelser for ét skift skal ikke give to beskeder."""
        self.fire("exit 75", ("eth0", "down"), ("wlan0", "up"), expect_runs=3)
        self.assertEqual(self.notified.read_text().split(), ["alice"])

    def test_other_events_are_ignored(self):
        self.fire("exit 0", ("eth0", "dhcp4-change"), expect_runs=0)


class TestStoppingADeadDrive(Sandbox):
    """Målt i en VM 10/12 2026: er serveren væk, blokerer "systemctl stop" i
    minutter, så længe drevet er monteret. "umount -l" kobler det fra med det
    samme, men vender selv først tilbage, når kernen giver op."""

    def stop(self, mounts: str):
        (self.tmp / "mounts").write_text(mounts)
        tools = self.tmp / "bin"
        tools.mkdir()
        m = self.tmp / "mounts"
        for name, body in {
            # Som kernen: væk fra tabellen straks, men processen hænger.
            "umount": f'echo "umount $*" >> {self.tmp}/calls; sed -i "/ cifs /d" {m}; sleep 8',
            # Som systemd: kører kommandoen et andet sted og vender tilbage.
            "systemd-run": 'while [ "${1#-}" != "$1" ]; do shift; done; "$@" >/dev/null 2>&1 &',
            "systemctl": f'echo "systemctl $*" >> {self.tmp}/calls; '
                         f'! grep -q " cifs " {m} || sleep 8',
        }.items():
            (tools / name).write_text(f"#!/bin/sh\n{body}\n")
            (tools / name).chmod(0o755)
        start = time.time()
        subprocess.run(["bash", "-euc", f'source "{SCRIPTS}/common.sh"; '
                        'cifs_stop_automount /mnt/Findesikke'], check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                       env={"PATH": f"{tools}:{os.environ['PATH']}",
                            "SITE_CONF": "/findes/ikke", "DTU_MOUNTS": str(m)})
        return time.time() - start, (self.tmp / "calls").read_text()

    def test_it_does_not_wait_for_the_server(self):
        took, calls = self.stop(
            "systemd-1 /mnt/Findesikke autofs rw 0 0\n"
            "//s/q /mnt/Findesikke cifs rw 0 0\n")
        self.assertLess(took, 4)
        self.assertIn("umount -l /mnt/Findesikke", calls)
        self.assertIn("systemctl stop", calls)

    def test_a_drive_that_is_not_mounted_is_not_unmounted(self):
        _, calls = self.stop("systemd-1 /mnt/Findesikke autofs rw 0 0\n"
                             "//s/q /mnt/Andet ext4 rw 0 0\n")
        self.assertNotIn("umount", calls)
        self.assertIn("systemctl stop", calls)


class TestFstabBackups(Sandbox):
    def test_only_the_newest_backups_are_kept(self):
        """Hook'en skriver fstab om ved hvert målskift, altså flere gange om
        dagen på en bærbar."""
        fstab = self.tmp / "fstab"
        fstab.write_text("x\n")
        for i in range(10, 22):
            (self.tmp / f"fstab.bak-dtu-202612{i}000000").write_text(str(i))
        (self.tmp / "fstab.bak-egen").write_text("brugerens egen")
        subprocess.run(["bash", "-c", f'source "{SCRIPTS}/common.sh"; '
                        f'fstab_prune_backups "{fstab}"'], check=True,
                       env={**os.environ, "SITE_CONF": "/findes/ikke"})
        left = sorted(p.name for p in self.tmp.glob("fstab.bak-dtu-*"))
        self.assertEqual(left, [f"fstab.bak-dtu-202612{i}000000" for i in range(17, 22)])
        self.assertTrue((self.tmp / "fstab.bak-egen").exists())


class TestQdriveRemembersTheShare(Sandbox):
    def drives_conf(self, **env) -> str:
        """Den blok i qdrive.sh, der skriver drives.conf for Sustain."""
        body = (SCRIPTS / "ubuntu/qdrive.sh").read_text()
        sustain = body[body.index('echo "sustain" >'):]
        block = re.search(r'^\{\n.*?^\} > "\$\{DTU_SETUP_DIR\}/drives\.conf"\n',
                          sustain, re.S | re.M).group(0)
        base = {"DTU_SETUP_DIR": str(self.tmp), "USERNAME": "u",
                "MOUNTPOINT": "/mnt/Qdrev", "M_SUBDIR": "", "PATH": os.environ["PATH"]}
        subprocess.run(["bash", "-euc", block], check=True, env={**base, **env})
        return (self.tmp / "drives.conf").read_text()

    def test_on_a_network_without_qumulo(self):
        """Kørt igen på DFS-roden skrev den filen forfra uden navnet, og så
        kunne maskinen aldrig finde tilbage."""
        text = self.drives_conf(TARGET_LABEL="dfs-root", Q_SHARE_PATH="Qdrev/SUS",
                                QUMULO_SHARE="ex-q$")
        self.assertIn("Q_SHARE_QUMULO=ex-q$\n", text)

    def test_an_unknown_share_is_not_written_as_empty(self):
        text = self.drives_conf(TARGET_LABEL="dfs-root", Q_SHARE_PATH="Qdrev/SUS",
                                QUMULO_SHARE="")
        self.assertNotIn("Q_SHARE_QUMULO", text)


if __name__ == "__main__":
    unittest.main()
