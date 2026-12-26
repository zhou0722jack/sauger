"""Selection checks using only small, synthetic metadata and empty stubs."""
import argparse
import json
from pathlib import Path
import tempfile
import unittest

import local_sdk


class SelectionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name)
        self.bundle = self.base / "darwin.artifactbundle"
        self.platform = self.bundle / "Developer/Platforms/iPhoneOS.platform"
        self.sdk = self.platform / "Developer/SDKs/iPhoneOS.sdk"
        self.sdk.mkdir(parents=True)
        (self.platform / "Info.plist").touch()
        (self.bundle / "toolset-swb.json").touch()
        (self.bundle / "swift-sdk.json").write_text(json.dumps({
            "targetTriples": {local_sdk.DEVICE: {"sdkRootPath": str(self.sdk.relative_to(self.bundle))}}}))
        self.settings = self.sdk / "SDKSettings.json"
        self.info = dict(Version="26.5", CanonicalName="iphoneos26.5",
                         SupportedTargets={"iphoneos": {"Archs": ["arm64"]}})
        self.settings.write_text(json.dumps(self.info))
        (self.sdk / "usr/include").mkdir(parents=True)
        (self.sdk / "usr/lib").mkdir()
        (self.sdk / "usr/lib/libSystem.tbd").touch()
        for rel in ["usr/lib/swift/Swift.swiftmodule", "System/Library/Frameworks/SwiftUI.framework/Modules/SwiftUI.swiftmodule"]:
            path = self.sdk / rel
            path.mkdir(parents=True)
            (path / "arm64e-apple-ios.swiftinterface").write_text(
                "// Apple Swift version 6.3.2\n// -target arm64e-apple-ios26.5\n")
        self.args = argparse.Namespace(sdk_version="26.5", sdk_path=self.bundle, check_sdk=True)

    def test_missing_and_wrong_sdk_do_not_choose_default(self):
        self.args.sdk_path = None
        with self.assertRaisesRegex(ValueError, "specified together"):
            local_sdk.select(self.args)
        self.args.sdk_path = self.base / "missing"
        with self.assertRaisesRegex(ValueError, "does not exist"):
            local_sdk.select(self.args)
        self.args.sdk_path = self.sdk
        self.settings.unlink()
        with self.assertRaisesRegex(ValueError, "SDKSettings"):
            local_sdk.select(self.args)
        for change, reason in [({"Version":"27.3"}, "found '27.3'"),
                               ({"CanonicalName":"iphonesimulator26.5"}, "Expected iphoneos"),
                               ({"SupportedTargets":{}}, "arm64")]:
            self.settings.write_text(json.dumps(self.info | change))
            with self.assertRaisesRegex(ValueError, reason):
                local_sdk.select(self.args)

    def test_bundle_and_path_must_match(self):
        root, bundle, _ = local_sdk.select(self.args, release=True)
        self.assertEqual((root, bundle), (self.sdk, self.bundle))
        self.args.sdk_path = self.sdk
        self.assertEqual(local_sdk.select(self.args, release=True)[0], self.sdk)
        (self.sdk.parent / "iPhoneOS27.3.sdk").mkdir()
        with self.assertRaisesRegex(ValueError, "only the selected SDK"):
            local_sdk.select(self.args, release=True)

    def test_reject_mixed_build_evidence(self):
        metadata = local_sdk.inspect(self.sdk, "26.5")
        folder = self.base / ".build/out/Intermediates.noindex/XCBuildData/test.xcbuilddata"
        folder.mkdir(parents=True)
        commands = {"SDKROOT:iphoneos26.5:SwiftDriver Compilation": {},
                    "SDKROOT:iphoneos26.5:CompileC main.m": {},
                    "SDKROOT:iphoneos26.5:Ld": {"args": ["-emit-executable", "-sdk", str(self.sdk),
                                                         "-Xclang-linker", "-isysroot", "-Xclang-linker", str(self.sdk)]}}
        manifest = folder / "manifest.json"
        manifest.write_text(json.dumps({"commands":commands}))
        self.assertEqual(local_sdk.audit_build(self.base, self.sdk, metadata), ["Clang", "Swift", "link"])
        commands["SDKROOT:iphoneos27.3:Ld"] = {}
        manifest.write_text(json.dumps({"commands":commands}))
        with self.assertRaisesRegex(ValueError, "Unexpected build task SDK"):
            local_sdk.audit_build(self.base, self.sdk, metadata)
        del commands["SDKROOT:iphoneos27.3:Ld"]
        commands["SDKROOT:iphoneos26.5:Ld"]["args"][-1] = str(self.base)
        manifest.write_text(json.dumps({"commands":commands}))
        with self.assertRaisesRegex(ValueError, "Unexpected -isysroot"):
            local_sdk.audit_build(self.base, self.sdk, metadata)


if __name__ == "__main__":
    unittest.main()
