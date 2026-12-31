"""Exercise the internal-only export command without an Apple account or network."""

import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import testflight
from verify_iphone import verify_export_compliance, verify_upload_sdk, verify_cloud_bundle


class TestFlightTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.archive = self.root / "Keyline iPhone.xcarchive"
        self.event = self.root / "event.json"
        self.write_inputs(testflight="true", iphone_only="false")
        self.placeholder = "-----BEGIN PRIVATE KEY-----\ndGVzdA==\n-----END PRIVATE KEY-----"
        env = patch.dict(os.environ, {
            "RUNNER_TEMP": str(self.root),
            "GITHUB_EVENT_NAME": "workflow_dispatch",
            "GITHUB_REPOSITORY": "dpinney/keyline",
            "GITHUB_REF": "refs/heads/main",
            "GITHUB_EVENT_PATH": str(self.event),
            "APPLE_TEAM_ID": "A123456789",
            "ASC_KEY_ID": "B123456789",
            "ASC_ISSUER_ID": "01234567-abcd-1234-abcd-0123456789ab",
            "ASC_PRIVATE_KEY": self.placeholder,
        }, clear=True)
        env.start()
        self.addCleanup(env.stop)
        command = patch.object(subprocess, "run")
        self.run_xcode = command.start()
        self.addCleanup(command.stop)

    def write_inputs(self, **inputs):
        self.event.write_text(json.dumps({"inputs": inputs}))

    def test_cloud_bundle_requires_quick_actions_and_only_expected_extensions(self):
        app = self.archive / "Products/Applications/Keyline.app"
        info = plistlib.loads((testflight.CONFIG / "Info.plist").read_bytes())
        with self.assertRaises(SystemExit):
            verify_cloud_bundle(app, info)
        for name, (suffix, _) in testflight.EXTENSIONS.items():
            path = app / "PlugIns" / (name + ".appex")
            path.mkdir(parents=True)
            folder = "KeyboardKit/Keyboard" if suffix == "Keyboard" else "Sharing"
            ext = plistlib.loads((testflight.CONFIG.parent / folder / "Info.plist").read_bytes())
            ext.update(CFBundleExecutable=name, CFBundleIdentifier="org.pinney.keyline." + suffix)
            (path / "Info.plist").write_bytes(plistlib.dumps(ext))
            (path / name).touch()
            (path / "PrivacyInfo.xcprivacy").touch()
            if suffix == "Keyboard":
                (path / "fixtures.json").touch()
        verify_cloud_bundle(app, info)
        keyboard = app / "PlugIns/KeylineKeyboard.appex/Info.plist"
        original = keyboard.read_bytes()
        ext = plistlib.loads(original)
        ext["NSExtension"]["NSExtensionAttributes"]["RequestsOpenAccess"] = True
        keyboard.write_bytes(plistlib.dumps(ext))
        with self.assertRaisesRegex(SystemExit, "Full Access"):
            verify_cloud_bundle(app, info)
        keyboard.write_bytes(original)
        for key in ("NSCalendarsFullAccessUsageDescription", "NSContactsUsageDescription",
                    "NSRemindersFullAccessUsageDescription", "NSCameraUsageDescription"):
            with self.assertRaises(SystemExit):
                verify_cloud_bundle(app, {k: v for k, v in info.items() if k != key})
        with self.assertRaises(SystemExit):
            verify_cloud_bundle(app, dict(info, NSAppDataUsageDescription="Unexpected"))
        (app / "PlugIns/Old.appex").mkdir(parents=True)
        with self.assertRaises(SystemExit):
            verify_cloud_bundle(app, info)

    def test_sandbox_has_selected_folder_only_and_no_library_exceptions(self):
        required = {"com.apple.security.files.bookmarks.app-scope", "com.apple.security.files.user-selected.read-write",
                    "com.apple.security.app-sandbox", "com.apple.security.network.client",
                    "com.apple.security.personal-information.calendars",
                    "com.apple.security.personal-information.addressbook"}
        for name in ("Keyline.macOS-Local", "Keyline.macOS", "Keyline.iOS"):
            entitlements = plistlib.loads((testflight.CONFIG / (name + ".entitlements")).read_bytes())
            groups = entitlements.pop("keychain-access-groups", [])
            self.assertEqual(len(groups), 0 if name.endswith("-Local") else 1)
            expected = {"com.apple.security.application-groups": ["group.org.pinney.KeylineKeyboard"]}
            self.assertEqual(entitlements, expected if name == "Keyline.iOS" else dict.fromkeys(required, True))

    def test_export_compliance_requires_a_boolean_declaration(self):
        key = "ITSAppUsesNonExemptEncryption"
        verify_export_compliance({key: False})
        for info in [{}, {key: "false"}, {key: 0}, {key: True}]:
            with self.subTest(info=info), self.assertRaisesRegex(SystemExit, "export compliance"):
                verify_export_compliance(info)

    def test_device_sdk_is_independent_of_the_deployment_target(self):
        for sdk in ["iphoneos27.0", "iphoneos27.2.1", "iphoneos28.0"]:
            verify_upload_sdk({"DTSDKName": sdk, "MinimumOSVersion": "17.0"})
        for sdk in ["iphoneos26.5", "iphonesimulator27.1", "iphoneos27beta", "", None]:
            with self.subTest(sdk=sdk), self.assertRaisesRegex(SystemExit, "iOS 27 SDK"):
                verify_upload_sdk({"DTSDKName": sdk, "MinimumOSVersion": "27.0"})
        self.run_xcode.assert_not_called()

    def test_upload_requires_an_explicit_main_dispatch(self):
        for event, ref in [("push", "heads/main"), ("pull_request", "pull/3/merge"),
                           ("workflow_dispatch", "tags/v1"), ("workflow_dispatch", "heads/topic")]:
            with self.subTest(event=event, ref=ref), patch.dict(os.environ, GITHUB_EVENT_NAME=event, GITHUB_REF="refs/" + ref):
                with self.assertRaises(SystemExit):
                    testflight.upload(self.archive)
        with patch.dict(os.environ, GITHUB_REPOSITORY="someone/keyline"), self.assertRaises(SystemExit):
            testflight.upload(self.archive)
        for inputs in [{}, {"testflight": "false"}, {"testflight": "true", "iphone_only": "true"},
                       {"testflight": "true", "testflight_status": "true"}]:
            self.write_inputs(**inputs)
            with self.assertRaises(SystemExit):
                testflight.upload(self.archive)
        self.run_xcode.assert_not_called()

    def test_rejects_missing_or_invalid_credentials(self):
        for name, value in [("APPLE_TEAM_ID", ""), ("ASC_ISSUER_ID", "text"),
                            ("ASC_KEY_ID", "../outside"), ("ASC_PRIVATE_KEY", "not a key")]:
            with self.subTest(name=name), patch.dict(os.environ, {name: value}):
                with self.assertRaisesRegex(SystemExit, name):
                    testflight.upload(self.archive)
        self.run_xcode.assert_not_called()

    def test_keychain_keeps_the_original_app_group_only(self):
        signatures = {}
        def simulate(args, **kwargs):
            self.assertEqual(args[0], "/usr/bin/codesign")
            if "-d" in args:
                return subprocess.CompletedProcess(args, 0, stdout=signatures[args[-1]])
            self.assertIn("-", args)
            signatures[args[-1]] = Path(args[args.index("--entitlements") + 1]).read_bytes()
        self.run_xcode.side_effect = simulate
        app = self.root / "Keyline.app"
        testflight.prepare_keychain_access(app, "A123456789", self.root)
        self.assertEqual(list(signatures), [str(app / "PlugIns/KeylineKeyboard.appex"),
                                            str(app / "PlugIns/KeylineShare.appex"), str(app)])
        for data in signatures.values():
            self.assertEqual(plistlib.loads(data)["com.apple.security.application-groups"],
                             ["group.org.pinney.KeylineKeyboard"])
        groups = [plistlib.loads(value)["keychain-access-groups"] for value in signatures.values()
                  if "keychain-access-groups" in plistlib.loads(value)]
        self.assertEqual(groups, [["A123456789.org.pinney.keyline"]])

    @patch.object(testflight, "prepare_keychain_access")
    def test_internal_only_export_and_private_key_lifetime(self, prepare):
        def inspect(args, check):
            def option(flag):
                return args[args.index(flag) + 1]
            self.assertTrue(check)
            self.assertEqual(args[:2], ["xcodebuild", "-exportArchive"])
            self.assertIn("-allowProvisioningUpdates", args)
            self.assertEqual(option("-archivePath"), str(self.archive))
            self.assertEqual(option("-authenticationKeyID"), os.environ["ASC_KEY_ID"])
            self.assertEqual(option("-authenticationKeyIssuerID"), os.environ["ASC_ISSUER_ID"])
            options = plistlib.loads(Path(option("-exportOptionsPlist")).read_bytes())
            self.assertEqual(options["method"], "app-store-connect")
            self.assertEqual(options["signingStyle"], "automatic")
            self.assertEqual(options["destination"], "upload")
            self.assertEqual(options["teamID"], os.environ["APPLE_TEAM_ID"])
            self.assertIs(options["testFlightInternalTestingOnly"], True)
            self.assertIs(options["manageAppVersionAndBuildNumber"], True)
            self.assertNotIn("ASC_PRIVATE_KEY", os.environ)
            self.assertNotIn(self.placeholder, " ".join(args))
            key = Path(option("-authenticationKeyPath"))
            self.assertEqual(key.stat().st_mode & 0o777, 0o600)
            self.assertEqual(key.read_text().strip(), self.placeholder)

        self.run_xcode.side_effect = inspect
        testflight.upload(self.archive)
        prepare.assert_called_once()
        self.run_xcode.assert_called_once()
        self.assertEqual(list(self.root.rglob("*.p8")), [])

    @patch.object(testflight, "prepare_keychain_access")
    def test_failed_export_removes_key_and_fails_job(self, _prepare):
        self.run_xcode.side_effect = subprocess.CalledProcessError(1, "xcodebuild")
        with self.assertRaises(subprocess.CalledProcessError):
            testflight.upload(self.archive)
        self.assertEqual(list(self.root.rglob("*.p8")), [])

    def test_verify_embedded_google_configuration_before_signing(self):
        app = self.archive / "Products/Applications/Keyline.app"
        app.mkdir(parents=True)
        props = {"ApplicationPath": "Applications/Keyline.app"}
        (self.archive / "Info.plist").write_bytes(plistlib.dumps({"ApplicationProperties": props}))
        info = {"CFBundleIdentifier": "org.pinney.keyline", "CFBundleSupportedPlatforms": ["iPhoneOS"],
                "CFBundleShortVersionString": "0.9.0", "CFBundleVersion": "26"}
        for client in ("", "10-abc.apps.googleusercontent.com"):
            with self.subTest(client=client), patch.object(testflight, "verify") as verify:
                os.environ["KEYLINE_GOOGLE_CLIENT_ID"] = client
                info["GIDClientID"] = "11-other.apps.googleusercontent.com"
                (app / "Info.plist").write_bytes(plistlib.dumps(info))
                with self.assertRaisesRegex(SystemExit, "Google Drive"):
                    testflight.check_archive(self.archive)
                verify.assert_not_called()
                info["GIDClientID"] = testflight.google_client()
                info["CFBundleURLTypes"] = [{"CFBundleURLSchemes": [".".join(reversed(info["GIDClientID"].split(".")))]}]
                (app / "Info.plist").write_bytes(plistlib.dumps(info))
                testflight.check_archive(self.archive)
                verify.assert_called_once_with(app)
        self.run_xcode.assert_not_called()

    def test_rejects_a_simulator_or_different_app(self):
        app = self.archive / "Products/Applications/Keyline.app"
        app.mkdir(parents=True)
        props = {"ApplicationPath": "Applications/Keyline.app"}
        (self.archive / "Info.plist").write_bytes(plistlib.dumps({"ApplicationProperties": props}))
        for bundle, platform in [("org.pinney.keyline", "iPhoneSimulator"), ("other.app", "iPhoneOS")]:
            info = {"CFBundleIdentifier": bundle, "CFBundleSupportedPlatforms": [platform]}
            (app / "Info.plist").write_bytes(plistlib.dumps(info))
            with self.assertRaisesRegex(SystemExit, "iPhoneOS"):
                testflight.check_archive(self.archive)
        self.run_xcode.assert_not_called()

    def test_mac_accepts_only_native_archive_without_updater(self):
        contents = self.archive / "Products/Applications/Keyline.app/Contents"
        contents.mkdir(parents=True)
        props = {"ApplicationPath": "Applications/Keyline.app"}
        (self.archive / "Info.plist").write_bytes(plistlib.dumps({"ApplicationProperties": props}))
        for file in [contents / "MacOS/Keyline", contents / "Resources/AppIcon.icns",
                     self.archive / "dSYMs/Keyline.app.dSYM/Contents/Resources/DWARF/Keyline"]:
            file.parent.mkdir(exist_ok=True, parents=True)
            file.write_bytes(b"test")
        client = testflight.google_client()
        scheme = ".".join(reversed(client.split(".")))
        self.assertIn("KEYLINE_GOOGLE_URL_SCHEME = " + scheme,
                      (testflight.CONFIG / "Defaults.xcconfig").read_text())
        valid = dict(CFBundleIdentifier="org.pinney.keyline", CFBundleSupportedPlatforms=["MacOSX"],
                     CFBundleVersion="32", CFBundleShortVersionString="0.12.0", KeylineTestFlight=True,
                     ITSAppUsesNonExemptEncryption=False, LSApplicationCategoryType="public.app-category.utilities",
                     GIDClientID=client, CFBundleURLTypes=[dict(CFBundleURLSchemes=[scheme])])
        def save(**changes):
            (contents / "Info.plist").write_bytes(plistlib.dumps(dict(valid, **changes)))
        for change in [dict(KeylineLocalUpdates=True), dict(KeylineTestFlight=False),
                       dict(CFBundleSupportedPlatforms=["iPhoneOS"]), dict(CFBundleURLTypes=[])]:
            save(**change)
            with self.assertRaises(SystemExit):
                testflight.check_mac_archive(self.archive)
        save()
        testflight.check_mac_archive(self.archive)
        (contents / "Helpers").mkdir()
        with self.assertRaises(SystemExit):
            testflight.check_mac_archive(self.archive)

    @patch.object(testflight, "prepare_mac_access")
    def test_mac_and_phone_cannot_cross_dispatch(self, prepare):
        with self.assertRaises(SystemExit):
            testflight.upload(self.archive, mac=True)
        self.write_inputs(mac_testflight="true", testflight="true")
        with self.assertRaises(SystemExit):
            testflight.upload(self.archive, mac=True)
        self.write_inputs(mac_testflight="true")
        with self.assertRaises(SystemExit):
            testflight.upload(self.archive)
        def inspect(args, check):
            options = plistlib.loads(Path(args[args.index("-exportOptionsPlist") + 1]).read_bytes())
            self.assertIs(options["testFlightInternalTestingOnly"], True)
            self.assertEqual(options["destination"], "upload")
        self.run_xcode.side_effect = inspect
        testflight.upload(self.archive, mac=True)
        prepare.assert_called_once()
        self.run_xcode.assert_called_once()


if __name__ == "__main__":
    unittest.main()
