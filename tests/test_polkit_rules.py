"""Hvad polkit-reglerne giver lov til, når de køres sammen.

48-domain-users.rules gav YES til alt, der begyndte med
"org.freedesktop.packagekit." og "org.freedesktop.NetworkManager.". Det
omfattede installation af usignerede lokale pakker, hvis installationsscripts
kører som root, og læsning af adgangskoden i systemets WiFi-profil.

Reglerne er JavaScript. De køres her i Qt's motor i samme rækkefølge, som
polkit læser filerne, og svaret er det første, der ikke er NOT_HANDLED.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

try:
    from PyQt6.QtCore import QCoreApplication
    from PyQt6.QtQml import QJSEngine
except ImportError:
    QJSEngine = None

UBUNTU = Path(__file__).resolve().parent.parent / "scripts" / "ubuntu"

HARNESS = """
var polkit = {Result: {YES: "yes", NOT_HANDLED: null}, rules: [],
              addRule: function (f) { this.rules.push(f); }};
function ask(id, groups, local) {
    var subject = {local: local, active: local,
                   isInGroup: function (g) { return groups.indexOf(g) !== -1; }};
    for (var i = 0; i < polkit.rules.length; i++) {
        var r = polkit.rules[i]({id: id}, subject);
        if (r !== null && r !== undefined) return r;
    }
    return "default";
}
"""


def rule_files() -> list[tuple[str, str]]:
    found = {}
    for script in ("automount.sh", "polkit.sh", "rdp.sh"):
        text = (UBUNTU / script).read_text()
        for name, tag, body in re.findall(
                r"tee /etc/polkit-1/rules\.d/(\S+\.rules) > /dev/null <<'?(\w+)'?\n"
                r"(.*?)\n\2\n", text, re.S):
            found[name] = (body.replace("${ADMIN_GROUP_LC_NODASH}", "itadmins")
                               .replace("${ADMIN_GROUP}", "IT-Admins"))
    return sorted(found.items())


@unittest.skipIf(QJSEngine is None, "PyQt6.QtQml mangler")
class TestRules(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QCoreApplication.instance() or QCoreApplication([])

    def setUp(self):
        self.engine = QJSEngine()
        self.engine.evaluate(HARNESS)
        files = rule_files()
        self.assertEqual([n for n, _ in files],
                         ["45-desktop-users.rules", "45-xrdp.rules",
                          "48-domain-users.rules", "49-domain-admins.rules"])
        for name, body in files:
            result = self.engine.evaluate(body, name)
            self.assertFalse(result.isError(), f"{name}: {result.toString()}")

    def ask(self, action, group="domain users", local=True):
        call = f'ask("{action}", ["{group}"], {str(local).lower()})'
        return self.engine.evaluate(call).toString()

    def each(self, prefix, names, want, **kw):
        for name in names:
            with self.subTest(action=name, **kw):
                self.assertEqual(self.ask(prefix + name, **kw), want)

    def test_users_can_still_install_and_update_from_known_sources(self):
        self.each("org.freedesktop.packagekit.",
                  ["package-install", "system-update", "system-sources-refresh",
                   "package-eula-accept", "trigger-offline-update"], "yes")

    def test_nothing_that_gives_root_through_packagekit(self):
        for group in ("domain users", "Domain Users", "IT-Admins"):
            self.each("org.freedesktop.packagekit.",
                      ["package-install-untrusted", "system-sources-configure",
                       "system-trust-signing-key", "package-downgrade"],
                      "default", group=group)

    def test_users_cannot_remove_packages(self):
        """Ellers kan Defender afinstalleres."""
        self.each("org.freedesktop.packagekit.", ["package-remove"], "default")

    def test_users_cannot_start_a_release_upgrade(self):
        """Den går gennem dtu-upgrade-2604."""
        self.each("org.freedesktop.packagekit.",
                  ["upgrade-system", "trigger-offline-upgrade"], "default")

    def test_users_can_still_handle_their_own_network(self):
        self.each("org.freedesktop.NetworkManager.",
                  ["network-control", "settings.modify.own", "wifi.scan",
                   "enable-disable-wifi", "enable-disable-network",
                   "enable-disable-wwan"], "yes")

    def test_connections_for_the_whole_machine_are_closed(self):
        """Den, der må ændre dem, kan også læse adgangskoden i dem."""
        self.each("org.freedesktop.NetworkManager.",
                  ["settings.modify.system", "settings.modify.hostname",
                   "settings.modify.global-dns", "reload"], "default")

    def test_flatpak_apps_yes_but_no_new_sources(self):
        self.each("org.freedesktop.Flatpak.",
                  ["app-install", "app-update", "app-uninstall",
                   "runtime-install", "runtime-update", "runtime-uninstall",
                   "appstream-update", "metadata-update"], "yes")
        self.each("org.freedesktop.Flatpak.",
                  ["install-bundle", "configure-remote", "configure"], "default")

    def test_an_action_nobody_has_considered_is_not_granted(self):
        for prefix in ("packagekit", "NetworkManager", "Flatpak"):
            self.each(f"org.freedesktop.{prefix}.", ["something-new"], "default")

    def test_a_remote_session_gets_nothing(self):
        self.each("org.freedesktop.packagekit.", ["package-install"],
                  "default", local=False)

    def test_admins_keep_the_tools_own_modules(self):
        self.assertEqual(self.ask("dk.dtu.sustain.setup.run-module",
                                  group="IT-Admins"), "yes")


if __name__ == "__main__":
    unittest.main()
