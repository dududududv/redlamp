"""Offline fixtures only. Synthetic reason strings are not proposed release declarations."""

import plistlib
import subprocess
import tempfile
import unittest
from pathlib import Path

import check_privacy_manifest as gate


def fixture():
    return {
        "NSPrivacyTracking": False,
        "NSPrivacyCollectedDataTypes": [],
        "NSPrivacyAccessedAPITypes": [
            {"NSPrivacyAccessedAPIType": name, "NSPrivacyAccessedAPITypeReasons": ["ABCD.1"]}
            for name in sorted(gate.CATEGORIES)
        ],
    }


class ManifestTests(unittest.TestCase):
    def setUp(self):
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.app = Path(root.name) / "Test App.app"
        self.path = self.app / "Contents/Resources/PrivacyInfo.xcprivacy"
        self.path.parent.mkdir(parents=True)
        self.reference = Path(root.name) / "reviewed"

    def test_bundle_gate(self):
        script = Path(__file__).with_name("check-release-bundle.sh")

        def rejected(message, *options):
            result = subprocess.run(["bash", script, "--app-store", *options, self.app],
                                    capture_output=True, text=True, check=False)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(message, result.stderr)

        rejected("missing or linked privacy manifest")
        rejected("unknown option", "--allow-no-privacy-manifest")
        for payload in (b"", b"broken", plistlib.dumps({})):
            self.path.write_bytes(payload)
            rejected("PrivacyInfo.xcprivacy")

    def test_reference_is_required_and_encoding_independent(self):
        self.path.write_bytes(plistlib.dumps(fixture(), fmt=plistlib.FMT_BINARY))
        with self.assertRaisesRegex(ValueError, "missing reviewed"):
            gate.check(self.path, self.reference)
        self.reference.write_bytes(plistlib.dumps(fixture()))
        gate.check(self.path, self.reference)
        changed = fixture()
        changed["NSPrivacyAccessedAPITypes"][0]["NSPrivacyAccessedAPITypeReasons"] = ["1234.2"]
        self.path.write_bytes(plistlib.dumps(changed))
        with self.assertRaisesRegex(ValueError, "differs"):
            gate.check(self.path, self.reference)

    def test_rejects_missing_and_duplicate_categories_and_placeholder_reasons(self):
        doc = fixture()
        rows = doc["NSPrivacyAccessedAPITypes"]
        first = rows.pop()
        with self.assertRaises(ValueError):
            gate.validate(doc)
        rows.extend([first, first])
        with self.assertRaises(ValueError):
            gate.validate(doc)
        rows.pop()
        for reasons in ([], ["TODO"], [" "], ["ABCD.1", "ABCD.1"], [1], "ABCD.1"):
            first["NSPrivacyAccessedAPITypeReasons"] = reasons
            with self.assertRaises(ValueError):
                gate.validate(doc)

    def test_rejects_incomplete_collection_and_tracking(self):
        for patch in ({"NSPrivacyTracking": 0}, {"NSPrivacyTracking": True},
                      {"NSPrivacyTrackingDomains": ["test.invalid"]},
                      {"NSPrivacyCollectedDataTypes": [{}]}, {"NSPrivacyCollectedDataTypes": False}):
            with self.assertRaises(ValueError):
                gate.validate({**fixture(), **patch})


if __name__ == "__main__":
    unittest.main()
