import plistlib
import re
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
        # Text stays for Paprika/Notes/OurGroceries; the documented
        # WithMaxCount keys add browser product pages (Safari and other
        # iOS browsers) — no files, images or movies are declared. (The
        # boolean SupportsWebURL/SupportsWebPageWithURL spellings are not
        # recognised by the system; see VALIDATION.md 13 December 2026.)
        ios = Path(__file__).resolve().parents[1]
        share_info = plistlib.loads((ios / "ListRunnerShare" / "Info.plist").read_bytes())
        extension = share_info["NSExtension"]
        self.assertEqual(extension["NSExtensionPointIdentifier"], "com.apple.share-services")
        self.assertEqual(
            extension["NSExtensionPrincipalClass"], "$(PRODUCT_MODULE_NAME).ShareViewController")
        rule = extension["NSExtensionAttributes"]["NSExtensionActivationRule"]
        self.assertTrue(rule["NSExtensionActivationSupportsText"])
        self.assertEqual(rule["NSExtensionActivationSupportsWebURLWithMaxCount"], 1)
        self.assertEqual(rule["NSExtensionActivationSupportsWebPageWithMaxCount"], 1)
        self.assertEqual(set(rule), {"NSExtensionActivationSupportsText",
                                     "NSExtensionActivationSupportsWebURLWithMaxCount",
                                     "NSExtensionActivationSupportsWebPageWithMaxCount"})

    def test_every_model_configuration_disables_cloudkit_mirroring(self):
        # Lead guard: SwiftData must never start its own CloudKit mirroring
        # (it conflicts with the unique attributes and the CKSyncEngine
        # layer is the only sync path). Every ModelConfiguration in the
        # app and extensions must say cloudKitDatabase: .none explicitly.
        roots = [Path(__file__).resolve().parents[1] / name
                 for name in ("ListRunner", "ListRunnerWidgets", "ListRunnerShare")]
        offenders = []
        for root in roots:
            for swift in root.rglob("*.swift"):
                for line in swift.read_text().splitlines():
                    stripped = line.strip()
                    if "ModelConfiguration(" in line and not stripped.startswith("//"):
                        if "cloudKitDatabase: .none" not in line:
                            offenders.append(f"{swift.name}: {stripped}")
        self.assertEqual(offenders, [])

    def test_icloud_entitlement_only_where_sync_may_run(self):
        # The iCloud container entitlement may only be carried by the app
        # target's Debug configuration until the container is registered
        # and the feature switch is flipped for Release (step 7). Release
        # builds and both extensions keep today's App-Group-only file, so
        # the nightly TestFlight archive cannot break on an unregistered
        # container. The separate ListRunnerSharingTest variant (step 7
        # two-account device test) is the one other carrier: Debug only,
        # its own development container, no App Group (checked below).
        containers = {
            "com.adrianzafir.listrunner": ["iCloud.com.adrianzafir.listrunner"],
            "com.adrianzafir.listrunner.sharingtest": [
                "iCloud.com.adrianzafir.listrunner.sharingtest"],
        }
        ios = Path(__file__).resolve().parents[1]
        project = (ios / "ListRunner.xcodeproj" / "project.pbxproj").read_text()
        blocks = re.findall(
            r"/\* (Debug|Release) \*/ = \{\s*isa = XCBuildConfiguration;(.*?)name = \1;",
            project, re.S)
        checked = 0
        for config, body in blocks:
            entitlements = re.search(r"CODE_SIGN_ENTITLEMENTS = ([^;]+);", body)
            bundle_id = re.search(r"PRODUCT_BUNDLE_IDENTIFIER = ([^;]+);", body)
            if not entitlements or not bundle_id:
                continue
            checked += 1
            path = ios / entitlements.group(1)
            values = plistlib.loads(path.read_bytes())
            carries_icloud = "com.apple.developer.icloud-container-identifiers" in values
            may_carry = (bundle_id.group(1) in containers and config == "Debug")
            self.assertEqual(
                carries_icloud, may_carry,
                f"{bundle_id.group(1)} ({config}) via {entitlements.group(1)}")
            # Push (step 4) follows the same scope: aps-environment only
            # where sync/sharing may run. Release stays without it.
            self.assertEqual(
                "aps-environment" in values, may_carry,
                f"aps-environment for {bundle_id.group(1)} ({config})")
            if carries_icloud:
                self.assertEqual(
                    values["com.apple.developer.icloud-container-identifiers"],
                    containers[bundle_id.group(1)])
        self.assertGreater(checked, 0)

    def test_sharing_test_variant_is_isolated_and_debug_only(self):
        # The sharing-test variant must never touch the real app's data on
        # either phone: separate bundle ID and container (above), no App
        # Group (app-private persistent store instead), no Release
        # configuration (a development-signed Debug build cannot be
        # uploaded for distribution), and no URL scheme or Siri alternate
        # name that could route the real app's widgets/shortcuts to it.
        ios = Path(__file__).resolve().parents[1]
        project = (ios / "ListRunner.xcodeproj" / "project.pbxproj").read_text()
        blocks = re.findall(
            r"/\* (Debug|Release) \*/ = \{\s*isa = XCBuildConfiguration;(.*?)name = \1;",
            project, re.S)
        test_configs = [
            config for config, body in blocks
            if "PRODUCT_BUNDLE_IDENTIFIER = com.adrianzafir.listrunner.sharingtest;" in body
        ]
        self.assertEqual(test_configs, ["Debug"])

        entitlements = plistlib.loads(
            (ios / "ListRunnerSharingTest/ListRunnerSharingTest.entitlements").read_bytes())
        self.assertNotIn("com.apple.security.application-groups", entitlements)
        self.assertEqual(entitlements["aps-environment"], "development")

        info = plistlib.loads(
            (ios / "ListRunnerSharingTest/Info.plist").read_bytes())
        self.assertEqual(info["CFBundleDisplayName"], "ListRunner Sharing Test")
        self.assertTrue(info["CKSharingSupported"])
        self.assertNotIn("CFBundleURLTypes", info)
        self.assertNotIn("INAlternativeAppNames", info)

        # Code selection: the test container and the app-private store are
        # chosen by the same compilation condition, and the store branch
        # precedes every other launch path (including the UI-test env).
        cloud_sync = (ios / "ListRunner/CloudSync.swift").read_text()
        self.assertIn("iCloud.com.adrianzafir.listrunner.sharingtest", cloud_sync)
        self.assertIn("LISTRUNNER_SHARING_TEST", cloud_sync)
        recovery = (ios / "ListRunner/RecoveryServices.swift").read_text()
        self.assertLess(recovery.index("#if LISTRUNNER_SHARING_TEST"),
                        recovery.index("LISTRUNNER_UI_TEST_SESSION"))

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
