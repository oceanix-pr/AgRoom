#!/usr/bin/env python3
"""Regression checks for version allocation and stale build rejection."""

from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import version
import release_privacy


class ReleaseVersionTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.project = Path(self.temporary.name)
        self.spec = self.project / "project.yml"
        self.spec.write_text('settings:\n  base:\n    MARKETING_VERSION: "1.2.9"\n    CURRENT_PROJECT_VERSION: "87"\n')
        self.pbx = self.project / "AgRoom.xcodeproj/project.pbxproj"
        self.pbx.parent.mkdir()
        self.pbx.write_text('MARKETING_VERSION = 1.2.9;\nCURRENT_PROJECT_VERSION = 87;\n')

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

    def test_failed_generation_restores_both_version_files(self):
        original = (self.spec.read_bytes(), self.pbx.read_bytes())

        def fail(*args, **kwargs):
            self.pbx.write_text("incomplete project")
            raise subprocess.CalledProcessError(1, "xcodegen")

        with patch.object(version.subprocess, "run", side_effect=fail):
            with self.assertRaises(subprocess.CalledProcessError):
                version.bump(self.project, "patch")
        self.assertEqual((self.spec.read_bytes(), self.pbx.read_bytes()), original)

    def test_dry_run_does_not_change_versions_or_invoke_generator(self):
        original = self.spec.read_bytes()
        with patch.object(version.subprocess, "run") as generator:
            self.assertEqual(version.bump(self.project, "minor", True), version.Version("1.3.0", 88))
            generator.assert_not_called()
        self.assertEqual(self.spec.read_bytes(), original)

    def test_stale_generated_project_is_rejected(self):
        self.pbx.write_text('MARKETING_VERSION = 1.2.8;\nCURRENT_PROJECT_VERSION = 87;\n')
        with self.assertRaises(ValueError):
            version.check_project(self.project)

    def test_frameworks_may_inherit_but_cannot_pin_a_different_build(self):
        self.spec.write_text(self.spec.read_text() + 'targets:\n  Framework:\n    settings:\n      CURRENT_PROJECT_VERSION: "$(inherited)"\n')
        self.pbx.write_text(self.pbx.read_text() + 'CURRENT_PROJECT_VERSION = "$(inherited)";\n')
        self.assertEqual(version.check_project(self.project).build, 87)
        self.pbx.write_text(self.pbx.read_text() + 'CURRENT_PROJECT_VERSION = 1;\n')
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
