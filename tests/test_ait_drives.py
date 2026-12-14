"""M- og O-drevet, som en AIT-supporters scripts viste, at de faktisk ligger.

AIT-supporten fik M- og O-drevet til at virke på en test-PC med
//<filserver>/users/<bruger> eller users/usersN/<bruger> (N = 0..15)
og //<filserver>/Department/<institut>[/<undermappe>], med DFS slået
til. Vi ledte i Users$/Users0..9 med nodfs, som netop forhindrer DFS i at
sende videre, og O-drevet blev slet ikke sat op for AIT.

Og en forkert adgangskode gav 10 afviste logins under scanningen (HP ZBook,
14/12 2026). AIT-supportens script stopper ved det første.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent.parent / "scripts"


class Sandbox(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="dtu-ait-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.calls = self.tmp / "calls"
        self.fstab = self.tmp / "fstab"
        self.fstab.write_text("")
        common = self.tmp / "common.sh"
        common.write_text((SCRIPTS / "common.sh").read_text().replace("/etc/fstab", str(self.fstab)))
        self.common = common

    def fake_mount(self, ok_path: str = "", wrong_password: bool = False):
        """Som mount.cifs: lykkes kun på ok_path, ellers 'findes ikke' eller
        'adgang nægtet', når adgangskoden er forkert."""
        body = f'''#!/bin/sh
echo "mount $*" >> {self.calls}
case "$3" in
  {ok_path or "//ingen/sti"}) exit 0 ;;
esac
'''
        body += ('echo "mount error(13): Permission denied" >&2; exit 32\n' if wrong_password
                 else 'echo "mount error(2): No such file or directory" >&2; exit 32\n')
        for name, b in {"mount": body, "umount": "#!/bin/sh\nexit 0\n",
                        "systemctl": "#!/bin/sh\nexit 0\n"}.items():
            (self.bin / name).write_text(b)
            (self.bin / name).chmod(0o755)

    def sh(self, code: str, **env):
        proc = subprocess.run(
            ["bash", "-c", f'source "{self.common}"; {code}'], capture_output=True, text=True,
            env={**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}",
                 "SITE_CONF": "/findes/ikke", **env})
        mounts = self.calls.read_text().splitlines() if self.calls.exists() else []
        return proc, mounts

    def find(self, cache=None):
        cache = cache or self.tmp / "cache"
        return self.sh(f'cifs_find_mdrive_path fileserver.example.org users mpark /c 1 1 "{cache}"; echo "rc=$?"')


class TestFindingTheMDrive(Sandbox):
    def test_directly_under_users(self):
        self.fake_mount("//fileserver.example.org/users/mpark")
        proc, mounts = self.find()
        self.assertIn("users/mpark\nrc=0", proc.stdout)
        self.assertEqual(len(mounts), 1)

    def test_in_one_of_the_numbered_folders_up_to_15(self):
        self.fake_mount("//fileserver.example.org/users/users12/mpark")
        proc, _ = self.find()
        self.assertIn("users/users12/mpark\nrc=0", proc.stdout)

    def test_users0_is_also_searched(self):
        self.fake_mount("//fileserver.example.org/users/users0/mpark")
        proc, _ = self.find()
        self.assertIn("users/users0/mpark\nrc=0", proc.stdout)

    def test_a_wrong_password_stops_after_one_attempt(self):
        """Hvert forsøg er et forkert login i AD."""
        self.fake_mount(wrong_password=True)
        proc, mounts = self.find()
        self.assertIn("rc=2", proc.stdout)
        self.assertEqual(len(mounts), 1)

    def test_not_found_anywhere(self):
        self.fake_mount()
        proc, mounts = self.find()
        self.assertIn("rc=1", proc.stdout)
        self.assertEqual(len(mounts), 17)

    def test_the_cached_folder_is_tried_first(self):
        cache = self.tmp / "cache"
        cache.write_text("users/users7/mpark")
        self.fake_mount("//fileserver.example.org/users/users7/mpark")
        proc, mounts = self.find(cache)
        self.assertIn("users/users7/mpark\nrc=0", proc.stdout)
        self.assertEqual(len(mounts), 1)

    def test_dfs_is_allowed_while_searching(self):
        """nodfs forhindrer DFS-roden i at sende videre til den rigtige server."""
        self.fake_mount("//fileserver.example.org/users/mpark")
        _, mounts = self.find()
        self.assertNotIn("nodfs", mounts[0])


class TestTheODrive(Sandbox):
    def o(self, answer: str):
        proc, _ = \
            self.sh(f'ait_o_share {answer!r}; echo "rc=$?"')
        return proc.stdout

    def test_an_institute(self):
        self.assertEqual(self.o("ADM"), "Department/ADM\nrc=0\n")

    def test_an_institute_and_a_folder_with_stray_slashes(self):
        self.assertEqual(self.o(" /ADM/IT/ "), "Department/ADM/IT\nrc=0\n")

    def test_empty_means_no_o_drive(self):
        self.assertEqual(self.o(""), "rc=1\n")

    def test_no_way_out_of_department(self):
        self.assertEqual(self.o("../2adm$"), "rc=1\n")


class TestFstabLines(Sandbox):
    def test_a_folder_with_spaces_is_written_so_fstab_can_read_it(self):
        self.fake_mount()
        self.sh(f'cifs_setup_share fileserver.example.org "Department/ADM/Fælles mappe" "{self.tmp}/O" /c "$(id -u)" "$(id -g)" "$CIFS_DFS_OPTS"')
        line = self.fstab.read_text()
        self.assertIn("//fileserver.example.org/Department/ADM/Fælles\\040mappe ", line)
        self.assertNotIn("nodfs", line)
        self.assertEqual(len(line.split()), 6, line)

    def test_a_short_server_name_gets_the_domain(self):
        proc, _ = self.sh('SITE_AD_REALM=example.org; cifs_fqdn fileserver; echo; cifs_fqdn fileserver.example.org')
        self.assertEqual(proc.stdout.split(), ["fileserver.example.org", "fileserver.example.org"])


class TestWhichODrive(Sandbox):
    """Brugerens svar vinder, derefter sidste valg, derefter profilen."""

    def pick(self, conf: str | None = None, **env):
        drives = self.tmp / "drives.conf"
        if conf is not None:
            drives.write_text(conf)
        proc, _ = self.sh('ait_pick_o_share; echo "rc=$?"', DTU_DRIVES_CONF=str(drives), **env)
        return proc.stdout

    def test_the_users_answer(self):
        self.assertEqual(self.pick("O_SHARE=Department/OLD\n", DTU_AIT_O_PATH="ADM/IT"),
                         "Department/ADM/IT\nrc=0\n")

    def test_an_empty_answer_means_no_o_drive(self):
        self.assertEqual(self.pick("O_SHARE=Department/OLD\n", DTU_AIT_O_PATH=""), "rc=0\n")

    def test_a_bad_answer_means_no_o_drive_and_says_so(self):
        out = self.pick(DTU_AIT_O_PATH="../x")
        self.assertEqual(out.splitlines()[-1], "rc=0")
        self.assertNotIn("Department", out)

    def test_no_answer_keeps_the_last_choice(self):
        self.assertEqual(self.pick("DEPARTMENT=ait\nO_SHARE=Department/ADM\n",
                                   SITE_AIT_O_SHARE="2adm$/AIT"), "Department/ADM\nrc=0\n")

    def test_no_answer_and_no_last_choice_uses_the_profile(self):
        self.assertEqual(self.pick(SITE_AIT_O_SHARE="2adm$/AIT"), "2adm$/AIT\nrc=0\n")


class TestTheModule(unittest.TestCase):
    """Det, der ikke kan køres uden root, læses i stedet."""

    def setUp(self):
        body = (SCRIPTS / "ubuntu/qdrive.sh").read_text()
        start = body.index('if [[ "$DEPARTMENT" == "ait" ]]')
        self.ait = body[start:body.index("\nfi\n", start)]

    def test_both_drives_are_mounted_with_dfs(self):
        setups = [l for l in self.ait.splitlines() if "cifs_setup_share " in l]
        self.assertEqual(len(setups), 2)
        for line in setups:
            self.assertIn("$CIFS_DFS_OPTS", line)

    def test_the_o_drive_reaches_fstab_only_if_it_could_be_opened(self):
        test = self.ait.index('if cifs_test_mount "$SERVER" "$O_SHARE"')
        setup = self.ait.index('cifs_setup_share "$SERVER" "$O_SHARE"')
        orelse = self.ait.index("else", test)
        self.assertLess(test, setup)
        self.assertLess(setup, orelse)

    def test_the_choice_is_remembered(self):
        self.assertIn('echo "O_SHARE=${O_SHARE}"', self.ait)

    def test_the_gui_may_pass_the_answer(self):
        from dtu_sustain_setup.env_loader import KNOWN_VARS
        self.assertIn("DTU_AIT_O_PATH", KNOWN_VARS)


class TestTheQuestion(unittest.TestCase):
    """GUI'en spørger om institutmappen, kun for AIT og kun for drev-modulet."""

    def setUp(self):
        try:
            from dtu_sustain_setup import prompts
        except Exception as exc:  # pragma: no cover - afhænger af om PyQt6 findes
            self.skipTest(f"PyQt6 mangler: {exc}")
        self.prompts = prompts
        self.tmp = Path(tempfile.mkdtemp(prefix="dtu-ait-gui-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.conf = self.tmp / "drives.conf"

    def ask(self, answer=("", True), overrides=None):
        from unittest import mock
        with mock.patch.object(self.prompts.QInputDialog, "getText", return_value=answer) as dlg:
            got = self.prompts.ask_ait_o_path(None, overrides or {}, drives_conf=self.conf)
        return got, dlg

    def test_the_answer_is_passed_on(self):
        got, _ = self.ask(("  ADM/IT ", True))
        self.assertEqual(got, "ADM/IT")

    def test_an_empty_answer_is_a_choice_too(self):
        got, _ = self.ask(("", True))
        self.assertEqual(got, "")

    def test_cancel_stops_the_run(self):
        got, _ = self.ask(("ADM", False))
        self.assertIsNone(got)

    def test_the_last_choice_is_suggested(self):
        self.conf.write_text("DEPARTMENT=ait\nO_SHARE=Department/ADM/IT\n")
        _, dlg = self.ask()
        self.assertIn("ADM/IT", dlg.call_args.args + tuple(dlg.call_args.kwargs.values()))

    def test_an_env_file_answers_without_a_dialog(self):
        got, dlg = self.ask(overrides={"DTU_AIT_O_PATH": "ADM"})
        self.assertEqual(got, "ADM")
        dlg.assert_not_called()

    def test_only_ait_and_only_the_drive_module_asks(self):
        ask = self.prompts.needs_ait_o_path
        self.assertTrue(ask("ait", ["qdrive"]))
        self.assertTrue(ask("ait", ["followme", "qdrive"]))
        self.assertFalse(ask("sustain", ["qdrive"]))
        self.assertFalse(ask("ait", ["followme"]))


class TestTheFirstLoginQuestion(unittest.TestCase):
    """Første login spørger AIT-brugeren og sender svaret videre til root."""

    def setUp(self):
        text = (SCRIPTS / "dtu-first-login.sh").read_text()
        a = text.index('O_PATH_EXPORT=""')
        b = text.index('if [[ "$DEPARTMENT" == "ait" ]] && needs drives; then')
        self.func = text[a:b]
        self.tmp = Path(tempfile.mkdtemp(prefix="dtu-ait-fl-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.conf = self.tmp / "drives.conf"

    def ask(self, answer: str | None):
        reply = "return 1" if answer is None else f"printf '%s\\n' {answer!r}"
        code = "\n".join([
            "set -euo pipefail", "DEPT_LABEL=AIT", f"DTU_DRIVES_CONF={self.conf}",
            f'get_text() {{ printf "%s\\n" "$3" > {self.tmp}/suggested; {reply}; }}',
            self.func,
            'line="$(ait_o_question)"; echo "LINE[$line]"',
            'eval "$line"; echo "VALUE[${DTU_AIT_O_PATH-unset}]"',
        ])
        proc = subprocess.run(["bash", "-c", code], capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout

    def test_the_answer_reaches_root_as_typed(self):
        self.assertIn("VALUE[ADM/Fælles mappe]", self.ask("ADM/Fælles mappe"))

    def test_an_answer_cannot_run_code_as_root(self):
        self.assertIn("VALUE[$(touch /tmp/x)]", self.ask("$(touch /tmp/x)"))

    def test_cancel_passes_nothing(self):
        out = self.ask(None)
        self.assertIn("LINE[]", out)
        self.assertIn("VALUE[unset]", out)

    def test_the_last_choice_is_suggested(self):
        self.conf.write_text("O_SHARE=Department/ADM/IT\n")
        self.ask("ADM")
        self.assertEqual((self.tmp / "suggested").read_text(), "ADM/IT\n")

    def test_the_answer_goes_into_the_drive_wrapper(self):
        text = (SCRIPTS / "dtu-first-login.sh").read_text()
        wrapper = text[text.index('pkexec bash -s <<WRAPEOF >"${QDRIVE_LOG}"'):]
        wrapper = wrapper[:wrapper.index("WRAPEOF\n", 40)]
        self.assertIn("${O_PATH_EXPORT:-}", wrapper)


if __name__ == "__main__":
    unittest.main()
