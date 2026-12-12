#!/usr/bin/env python3
"""Regression checks for version allocation, local auto-bump, and stale build rejection."""

import base64
import os
from pathlib import Path
import shutil
import subprocess
import xml.etree.ElementTree as ET
from unittest.mock import patch
import plistlib
import tempfile
import unittest

import version
import release_privacy
import package_update


class ReleaseVersionTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.project = Path(self.temporary.name)
        config_dir = self.project / "Config"
        config_dir.mkdir()
        self.version_cfg = config_dir / "Version.xcconfig"
        self.version_cfg.write_text("MARKETING_VERSION = 1.2.9\nCURRENT_PROJECT_VERSION = 87\n")
        self.debug_cfg = config_dir / "Debug.xcconfig"
        self.debug_cfg.write_text('#include "Signing.xcconfig"\n#include "Version.xcconfig"\n#include? "Version.local.xcconfig"\n')
        self.release_cfg = config_dir / "Release.xcconfig"
        self.release_cfg.write_text('#include "Signing.xcconfig"\n#include "Version.xcconfig"\n')
        self.spec = self.project / "project.yml"
        self.spec.write_text(
            "configFiles:\n"
            "  Debug: Config/Debug.xcconfig\n"
            "  Release: Config/Release.xcconfig\n"
            "settings:\n"
            "  base:\n"
            "    SWIFT_VERSION: \"6.0\"\n"
        )
        self.pbx = self.project / "AgRoom.xcodeproj/project.pbxproj"
        self.pbx.parent.mkdir()
        self.pbx.write_text(
            "baseConfigurationReference = AAA /* Debug.xcconfig */;\n"
            "baseConfigurationReference = BBB /* Release.xcconfig */;\n"
            'CURRENT_PROJECT_VERSION = "$(inherited)";\n'
        )

    def test_builds_keep_increasing_across_release_versions(self):
        current = version.read_version(self.project)
        for mode, expected in (("build", "1.2.9"), ("patch", "1.2.10"),
                               ("minor", "1.3.0"), ("major", "2.0.0"), ("2.4.0", "2.4.0")):
            with self.subTest(mode=mode):
                self.assertEqual(version.next_version(current, mode), version.Version(expected, 88))

    def test_rejects_duplicate_overrides_and_invalid_versions(self):
        for mode in ("1.2.9", "1.0.0", "01.3.0", "1.3", "-1.0.0", "garbage"):
            with self.subTest(mode=mode), self.assertRaises(ValueError):
                version.next_version(version.read_version(self.project), mode)
        self.spec.write_text(self.spec.read_text() + '    CURRENT_PROJECT_VERSION: "88"\n')
        with self.assertRaises(ValueError):
            version.read_version(self.project)

    def test_bump_updates_version_xcconfig_without_touching_pbxproj(self):
        original_pbx = self.pbx.read_bytes()
        updated = version.bump(self.project, "patch")
        self.assertEqual(updated, version.Version("1.2.10", 88))
        self.assertEqual(version.read_version(self.project), updated)
        self.assertEqual(self.pbx.read_bytes(), original_pbx)

    def test_failed_check_restores_version_xcconfig(self):
        original = self.version_cfg.read_bytes()
        self.pbx.write_text("CURRENT_PROJECT_VERSION = 1;\n")
        with self.assertRaises(ValueError):
            version.bump(self.project, "patch")
        self.assertEqual(self.version_cfg.read_bytes(), original)

    def test_dry_run_does_not_change_version_files(self):
        original = self.version_cfg.read_bytes()
        self.assertEqual(version.bump(self.project, "minor", True), version.Version("1.3.0", 88))
        self.assertEqual(self.version_cfg.read_bytes(), original)
        self.assertEqual(version.bump_local(self.project, True), version.Version("1.2.9", 88))
        self.assertFalse((self.project / "Config/Version.local.xcconfig").exists())

    def test_bump_local_monotonically_tracks_base_and_local_builds(self):
        first = version.bump_local(self.project)
        self.assertEqual(first, version.Version("1.2.9", 88))
        second = version.bump_local(self.project)
        self.assertEqual(second, version.Version("1.2.9", 89))
        # Release config stays untouched by local debug bumps.
        self.assertEqual(version.read_version(self.project), version.Version("1.2.9", 87))
        # If base version jumps ahead (e.g. git pull), next local build jumps above base.
        self.version_cfg.write_text("MARKETING_VERSION = 1.3.0\nCURRENT_PROJECT_VERSION = 120\n")
        third = version.bump_local(self.project)
        self.assertEqual(third, version.Version("1.3.0", 121))

    def test_stale_generated_project_or_hardcoded_pbx_override_is_rejected(self):
        self.pbx.write_text(self.pbx.read_text() + "CURRENT_PROJECT_VERSION = 1;\n")
        with self.assertRaises(ValueError):
            version.check_project(self.project)

    def test_release_xcconfig_must_not_include_local_override(self):
        self.release_cfg.write_text('#include "Version.xcconfig"\n#include? "Version.local.xcconfig"\n')
        with self.assertRaises(ValueError):
            version.check_project(self.project)

    def test_frameworks_may_inherit_but_cannot_pin_a_different_build(self):
        self.spec.write_text(self.spec.read_text() + 'targets:\n  Framework:\n    settings:\n      CURRENT_PROJECT_VERSION: "$(inherited)"\n')
        self.assertEqual(version.check_project(self.project).build, 87)
        self.pbx.write_text(self.pbx.read_text() + "CURRENT_PROJECT_VERSION = 1;\n")
        with self.assertRaises(ValueError):
            version.check_project(self.project)

    def test_stale_embedded_runner_or_distribution_is_rejected(self):
        app = self.project / "AgRoom.app"
        main = app / "Contents/Info.plist"
        runner = app / "Contents/Helpers/AgRoomRunnerWork.app/Contents/Info.plist"
        info = {"CFBundleIdentifier": "com.agroom.app", "CFBundleShortVersionString": "1.2.9",
                "CFBundleVersion": "87", "AgRoomDistribution": "unnotarized-test"}
        for path in (main, runner):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(plistlib.dumps(info))
        self.assertEqual(version.verify_app(self.project, app, "unnotarized-test"), version.Version("1.2.9", 87))
        with self.assertRaises(ValueError):
            version.verify_app(self.project, app, "development")
        info["CFBundleVersion"] = "86"
        runner.write_bytes(plistlib.dumps(info))
        with self.assertRaises(ValueError):
            version.verify_app(self.project, app)

    def test_verify_app_supports_local_debug_build_only_when_allowed(self):
        version.bump_local(self.project)  # 88
        app = self.project / "AgRoom.app"
        main = app / "Contents/Info.plist"
        runner = app / "Contents/Helpers/AgRoomRunnerWork.app/Contents/Info.plist"
        info = {"CFBundleIdentifier": "com.agroom.app", "CFBundleShortVersionString": "1.2.9",
                "CFBundleVersion": "88", "AgRoomDistribution": "development"}
        for path in (main, runner):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(plistlib.dumps(info))
        with self.assertRaises(ValueError):
            version.verify_app(self.project, app, "development", allow_local_build=False)
        self.assertEqual(
            version.verify_app(self.project, app, "development", allow_local_build=True),
            version.Version("1.2.9", 88),
        )

    def test_packages_commit_once_and_rollback_on_collision_or_stale_version(self):
        dist = self.project / ".build/dist"
        dist.mkdir(parents=True)
        image = self.project / "test.dmg"
        checksum = self.project / "test.dmg.sha256"
        image.write_bytes(b"image")
        checksum.write_bytes(b"checksum")
        old = dist / checksum.name
        old.write_bytes(b"existing release")
        planned = version.Version("1.2.10", 88)
        with self.assertRaises(FileExistsError):
            package_update.finalize(self.project, [image, checksum], "patch", planned)
        self.assertEqual(old.read_bytes(), b"existing release")
        self.assertFalse((dist / image.name).exists())
        self.assertEqual(version.read_version(self.project), version.Version("1.2.9", 87))
        old.unlink()
        package_update.finalize(self.project, [image, checksum], "patch", planned)
        self.assertEqual(version.read_version(self.project), planned)
        other = self.project / "other.dmg"
        other.write_bytes(b"next")
        with self.assertRaises(ValueError):
            package_update.finalize(self.project, [other], "patch", planned)
        self.assertFalse((dist / other.name).exists())
        package_update.finalize(self.project, [other], "patch", version.Version("1.2.11", 89))
        self.assertEqual(version.read_version(self.project), version.Version("1.2.11", 89))

    def test_sparkle_feed_binds_release_tag_build_and_exact_image(self):
        release = version.Version("1.2.10", 88)
        dmg = self.project / "AgRoom-1.2.10-88-macos-arm64-unnotarized-test.dmg"
        dmg.write_bytes(b"image")
        signature = base64.b64encode(bytes(range(64))).decode()
        item = ET.fromstring(package_update.make_feed(dmg, release, signature)).find("channel/item")
        ns = package_update.NS
        self.assertEqual(item.findtext(ns + "version"), "88")
        self.assertEqual(item.findtext(ns + "shortVersionString"), "1.2.10")
        enclosure = item.find("enclosure")
        self.assertEqual(enclosure.get("url"), "https://github.com/oceanix-pr/AgRoom/releases/download/v1.2.10/" + dmg.name)
        self.assertEqual(enclosure.get("length"), "5")
        self.assertEqual(enclosure.get(ns + "edSignature"), signature)
        with self.assertRaises(ValueError):
            package_update.make_feed(dmg, release, "invalid")
        with self.assertRaises(ValueError):
            package_update.make_feed(dmg, version.Version("1.2.10", 89), signature)

    def test_sparkle_key_is_pinned_and_never_replaced_by_another_signer(self):
        key = base64.b64encode(bytes(range(32))).decode()
        with patch.object(subprocess, "run") as create, patch.object(subprocess, "check_output", return_value=key):
            self.assertEqual(package_update.public_key(self.project, self.project, True), key)
            create.assert_called_once()
        with patch.object(subprocess, "check_output", return_value=base64.b64encode(bytes(32)).decode()):
            with self.assertRaises(ValueError):
                package_update.public_key(self.project, self.project, True)
        self.assertEqual(package_update.public_key(self.project, self.project, False), key)

    def test_updater_requires_framework_signed_feed_and_confirmed_installation(self):
        app = self.project / "AgRoom.app"
        framework = app / "Contents/Frameworks/Sparkle.framework/Sparkle"
        framework.parent.mkdir(parents=True)
        key = base64.b64encode(bytes(range(32))).decode()
        plist = app / "Contents/Info.plist"
        info = plistlib.loads((version.PROJECT / "Sources/AgRoom/Info.plist").read_bytes())
        info["SUPublicEDKey"] = key
        plist.write_bytes(plistlib.dumps(info))
        with self.assertRaises(ValueError):
            package_update.check_updater(app, key)
        framework.touch()
        package_update.check_updater(app, key)
        for field, invalid in [("SURequireSignedFeed", False), ("SUAllowsAutomaticUpdates", True),
                               ("SUVerifyUpdateBeforeExtraction", False), ("SUFeedURL", "http://invalid")]:
            with self.subTest(field=field), self.assertRaises(ValueError):
                plist.write_bytes(plistlib.dumps({**info, field: invalid}))
                package_update.check_updater(app, key)

    def test_archive_increments_patch_but_normal_release_only_increments_build(self):
        scripts = self.project / "scripts"
        scripts.mkdir()
        for name in ("version.py", "auto-bump-build.sh"):
            shutil.copy(version.PROJECT / "scripts" / name, scripts / name)
        for action, skip, wanted in [("build", "0", version.Version("1.2.9", 88)),
                                     ("install", "0", version.Version("1.2.10", 89)),
                                     ("install", "1", version.Version("1.2.10", 89))]:
            subprocess.run([scripts / "auto-bump-build.sh"], check=True,
                           env={**os.environ, "CONFIGURATION": "Release", "ACTION": action,
                                "XCODE_RUNNING_FOR_PREVIEWS": "0", "AGROOM_SKIP_AUTO_BUMP": skip})
            self.assertEqual(version.read_version(self.project), wanted)

    def test_package_guard_rejects_private_paths_and_credentials(self):
        app = self.project / "AgRoom.app"
        (app / "Contents").mkdir(parents=True)
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({}))
        binary = app / "Contents/example"
        binary.write_bytes(b"/Users/" + b"private-fixture/path.o\0" + b"sk-" + b"A" * 40)
        kinds = {kind for _, kind in release_privacy.inspect(app)}
        self.assertEqual(kinds, {"developer-home-path", "api-token"})
        binary.write_bytes(b"/Users/runner/work/llama.cpp/src/ggml.c\0")
        self.assertEqual(release_privacy.inspect(app), [])

    def test_package_guard_rejects_private_files_and_escaping_links(self):
        app = self.project / "AgRoom.app"
        (app / "Contents").mkdir(parents=True)
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({}))
        (app / "Contents/.env").write_text("fixture")
        (app / "Contents/link").symlink_to(self.project)
        self.assertEqual({kind for _, kind in release_privacy.inspect(app)},
                         {"private-build-file", "escaping-symlink"})


if __name__ == "__main__":
    unittest.main()
