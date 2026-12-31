"""Fixture-only checks. No network, signing key or Apple account access."""
from pathlib import Path
import sys
import unittest
from unittest.mock import patch, Mock
import importlib.util

directory = Path(__file__).resolve().parents[1]
with patch.dict(sys.modules, store_preflight=Mock()):
    spec = importlib.util.spec_from_file_location("migration", directory / "keyboard_migration.py")
    migration = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(migration)


class KeyboardMigration(unittest.TestCase):
    def setUp(self):
        self.state = "IN_BETA_TESTING"
        self.expired = False
        self.patches = []
        self.old_bundle = "org.pinney.KeylineKeyboard"

    def api(self, path, payload=None):
        if payload:
            self.assertEqual(path, "/v1/builds/" + "a" * 36)
            self.assertEqual(payload["data"]["attributes"], {"expired": True})
            self.expired = True
            self.patches.append(path)
            return payload
        old = migration.STANDALONE in path
        if path.startswith("/v1/apps/"):
            return {"data": {"id": path.split("/")[-1], "attributes": {
                "bundleId": self.old_bundle if old else "org.pinney.keyline"}}}
        result = {"data": [], "included": []}
        for idx, platform in enumerate(["IOS"] if old else ["IOS", "MAC_OS"]):
            bid = ("a" if old else "bc"[idx]) * 36
            row = {"id": bid, "type": "builds", "attributes": {"expired": old and self.expired,
                   "version": "3.1" if old else "34", "processingState": "VALID"}, "relationships": {}}
            for name, attributes in [("preReleaseVersion", {"platform": platform,
                    "version": "1.0" if old else "1.1.0"}),
                    ("buildBetaDetail", {"internalBuildState": self.state if idx else "IN_BETA_TESTING"})]:
                rel = {"id": bid, "type": name + "s"}
                row["relationships"][name] = {"data": rel}
                result["included"].append({**rel, "attributes": attributes})
            result["data"].append(row)
        return result

    def test_inactive_mac_and_wrong_identity_stop_retirement(self):
        self.state = "READY_FOR_BETA_TESTING"
        with self.assertRaises(SystemExit):
            migration.run(True, self.api)
        self.state = "IN_BETA_TESTING"
        self.old_bundle = "org.pinney.keyline"
        with self.assertRaises(SystemExit):
            migration.run(True, self.api)
        self.assertEqual(self.patches, [])

    def test_preview_then_expire_standalone_only_once(self):
        migration.run(False, self.api)
        self.assertEqual(self.patches, [])
        migration.run(True, self.api)
        migration.run(True, self.api)
        self.assertEqual(len(self.patches), 1)
