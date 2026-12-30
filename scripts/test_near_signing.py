"""Synthetic, non-signable fixtures. Run with python scripts/test_near_signing.py."""
import datetime
import io
import json
import plistlib
import tempfile
import unittest
import zipfile
from contextlib import ExitStack, redirect_stdout
from pathlib import Path

import prepare_near_signing as signing
from check_tunnel_signing import APP_ID, GROUPS, KEYCHAIN, NAMES, NETWORK, TEAM, check_targets

GROUP = "group.example.near"
APP = "org.example.near"


def profile(bundle):
    # The App ID prefix deliberately differs from the Team ID.
    return {
        "ApplicationIdentifierPrefix": ["PREFIX0001"], "TeamIdentifier": ["TEAM000001"],
        "DeveloperCertificates": [b"fixture"], "ProvisionedDevices": ["test-device"],
        "ExpirationDate": datetime.datetime(2099, 1, 1),
        "Entitlements": {
            APP_ID: "PREFIX0001." + bundle, TEAM: "TEAM000001",
            GROUPS: ["group.unrelated", GROUP], NETWORK: ["packet-tunnel-provider", "dns-proxy"],
            KEYCHAIN: ["PREFIX0001.*", "com.apple.token"],
        },
    }


class SigningTests(unittest.TestCase):
    def setUp(self):
        self.profiles = [profile(APP + suffix) for suffix in ("", ".vpn", ".status")]
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.folder = Path(self.temp.name)
        stack = ExitStack()
        self.addCleanup(stack.close)
        stack.enter_context(redirect_stdout(io.StringIO()))

    def test_generated_files(self):
        targets = signing.plan(self.profiles, GROUP)
        signing.generate_project(self.folder, targets)
        spec = json.loads((self.folder / "targets.json").read_bytes())
        for name, (info, ent, _) in zip(NAMES, targets):
            settings = spec["targets"][name]["settings"]["base"]
            self.assertEqual(settings["PRODUCT_BUNDLE_IDENTIFIER"], info["CFBundleIdentifier"])
            for key, expected in (("INFOPLIST_FILE", dict(info, CFBundleIdentifier="$(PRODUCT_BUNDLE_IDENTIFIER)")),
                                  ("CODE_SIGN_ENTITLEMENTS", ent)):
                path = self.folder / Path(settings[key]).name
                self.assertEqual(plistlib.loads(path.read_bytes()), expected)
            self.assertEqual(ent[GROUPS], [GROUP])
            if name == "NearWidget":
                self.assertNotIn(KEYCHAIN, ent)
                self.assertNotIn(NETWORK, ent)
            else:
                self.assertEqual(ent[KEYCHAIN], [ent[APP_ID], "PREFIX0001.com.near.app.NearPair"])
                self.assertEqual(ent[NETWORK], ["packet-tunnel-provider"])

    def test_missing_or_reused(self):
        with self.assertRaisesRegex(ValueError, "NearTunnel.*NearWidget"):
            signing.plan([self.profiles[0], None, None], GROUP)
        with self.assertRaisesRegex(ValueError, "distinct"):
            signing.plan([self.profiles[0]] * 3, GROUP)

    def test_reject_mismatches(self):
        for key, value in ((GROUPS, ["group.other"]), (KEYCHAIN, ["TEAM000001.*"]), (NETWORK, []),
                           (APP_ID, "PREFIX0001.org.other.vpn"), (APP_ID, "PREFIX0001.*"),
                           (TEAM, "OTHERTEAM1")):
            with self.subTest(key=key), self.assertRaises(ValueError):
                tunnel = profile(APP + ".vpn")
                tunnel["Entitlements"][key] = value
                signing.plan([self.profiles[0], tunnel, self.profiles[2]], GROUP)
        for key, value in (("ExpirationDate", datetime.datetime(2001, 1, 1)),
                           ("DeveloperCertificates", [b"other"]), ("ProvisionedDevices", ["other"])):
            with self.subTest(key=key), self.assertRaises(ValueError):
                widget = profile(APP + ".status")
                widget[key] = value
                signing.plan(self.profiles[:2] + [widget], GROUP)

    def test_resigner_changes(self):
        for index, key, value in ((2, KEYCHAIN, ["PREFIX0001.com.near.app.NearPair"]),
                                  (1, KEYCHAIN, ["PREFIX0001." + APP + ".vpn"]), (0, NETWORK, []),
                                  (1, APP_ID, "PREFIX0001." + APP), (0, GROUPS, [GROUP, "group.unrelated"])):
            targets = signing.plan(self.profiles, GROUP)
            targets[index][1][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                check_targets(targets, True)
        targets = signing.plan(self.profiles, GROUP)
        targets[2][0]["NearTunnelGroup"] = "group.other"
        with self.assertRaisesRegex(ValueError, "NearWidget"):
            check_targets(targets, True)

    def test_legacy_rule_requires_exact_commit(self):
        targets = signing.plan(self.profiles, GROUP)[:2]
        for info, ent, profile_data in targets:
            del info["NearTunnelGroup"]
            ent[GROUPS] = ["group.com.near.app.WQ"]
            profile_data["Entitlements"][GROUPS] = ent[GROUPS]
            del ent[KEYCHAIN]
        targets[0][0]["NearBuildCommit"] = "ae3b85a"
        check_targets(targets, True)
        targets[0][0]["NearBuildCommit"] = "0ec9970"
        with self.assertRaisesRegex(ValueError, "NearTunnelGroup"):
            check_targets(targets, True)

    def test_archive(self):
        targets = signing.plan(self.profiles, GROUP)
        source, result = self.folder / "in.ipa", self.folder / "out.ipa"
        with zipfile.ZipFile(source, "w") as z:
            for name in NAMES:
                path = "Payload/Near.app/" + ("" if name == "Near" else "PlugIns/" + name + ".appex/")
                z.writestr(path + "Info.plist", plistlib.dumps({"CFBundleExecutable": name,
                           "NearTunnelGroup": "group.old", "NearBuildCommit": "test"}))
                z.writestr(path + name, b"unchanged")
        before = source.read_bytes()
        signing.prepare_ipa(source, result, targets)
        self.assertEqual(before, source.read_bytes())
        with zipfile.ZipFile(result) as z:
            for file in z.namelist():
                if file.endswith("Info.plist"):
                    info = plistlib.loads(z.read(file))
                    index = NAMES.index(info["CFBundleExecutable"])
                    self.assertEqual(info["CFBundleIdentifier"], targets[index][0]["CFBundleIdentifier"])
                    self.assertEqual(info["NearTunnelGroup"], GROUP)
                    self.assertEqual(info["NearBuildCommit"], "test")
                else:
                    self.assertEqual(z.read(file), b"unchanged")


if __name__ == "__main__":
    unittest.main()
