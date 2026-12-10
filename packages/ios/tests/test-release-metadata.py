import plistlib
import unittest
from pathlib import Path


class ReleaseMetadataTests(unittest.TestCase):
    def setUp(self):
        path = Path(__file__).resolve().parents[1] / "ListRunner" / "Info.plist"
        self.info = plistlib.loads(path.read_bytes())

    def test_versions_follow_xcode_settings(self):
        self.assertEqual(self.info["CFBundleShortVersionString"], "$(MARKETING_VERSION)")
        self.assertEqual(self.info["CFBundleVersion"], "$(CURRENT_PROJECT_VERSION)")

    def test_identity_and_permission_are_preserved(self):
        self.assertEqual(self.info["CFBundleIdentifier"], "$(PRODUCT_BUNDLE_IDENTIFIER)")
        self.assertEqual(self.info["CFBundleDisplayName"], "ListRunner")
        self.assertTrue(self.info["NSRemindersFullAccessUsageDescription"])

    def test_share_extension_accepts_text_only(self):
        ios = Path(__file__).resolve().parents[1]
        share_info = plistlib.loads((ios / "ListRunnerShare" / "Info.plist").read_bytes())
        extension = share_info["NSExtension"]
        self.assertEqual(extension["NSExtensionPointIdentifier"], "com.apple.share-services")
        self.assertEqual(
            extension["NSExtensionPrincipalClass"], "$(PRODUCT_MODULE_NAME).ShareViewController")
        rule = extension["NSExtensionAttributes"]["NSExtensionActivationRule"]
        self.assertTrue(rule["NSExtensionActivationSupportsText"])
        self.assertEqual(set(rule), {"NSExtensionActivationSupportsText"})

    def test_app_groups_match_between_app_and_share_extension(self):
        ios = Path(__file__).resolve().parents[1]
        expected = ["group.com.adrianzafir.listrunner"]
        for path in (ios / "ListRunner" / "ListRunner.entitlements",
                     ios / "ListRunnerShare" / "ListRunnerShare.entitlements"):
            entitlements = plistlib.loads(path.read_bytes())
            self.assertEqual(
                entitlements["com.apple.security.application-groups"], expected)


if __name__ == "__main__":
    unittest.main()
