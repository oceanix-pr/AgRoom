#!/usr/bin/env python3
"""Keep release versions in Config/Version.xcconfig; verify project config and built bundles."""

import argparse
from contextlib import contextmanager
from dataclasses import dataclass
import fcntl
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile

PROJECT = Path(__file__).resolve().parents[1]
SEMVER = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")
BUILD_RE = re.compile(r"[1-9][0-9]*")


@dataclass(frozen=True)
class Version:
    marketing: str
    build: int

    @property
    def tag(self):
        return "v" + self.marketing


def _version_xcconfig(project):
    return project / "Config/Version.xcconfig"


def _local_version_xcconfig(project):
    return project / "Config/Version.local.xcconfig"


def _parse_xcconfig_values(path):
    values = {}
    for raw_line in path.read_text().splitlines():
        line = raw_line.split("//", 1)[0].strip()
        if not line or line.startswith("#include"):
            continue
        match = re.fullmatch(r"([A-Z0-9_]+)\s*=\s*(.+)", line)
        if not match:
            continue
        key, value = match.group(1), match.group(2).strip()
        if key in values:
            raise ValueError(f"{path.name} must define {key} at most once")
        values[key] = value
    return values


def _check_project_yml_has_no_concrete_overrides(project):
    spec = project / "project.yml"
    if not spec.exists():
        raise ValueError("project.yml is missing")
    text = spec.read_text()
    for key in ("MARKETING_VERSION", "CURRENT_PROJECT_VERSION"):
        definitions = re.findall(r'(?m)^\s*' + key + r'\s*:\s*([^\n]+)', text)
        concrete = [value for value in definitions if value.strip() not in ('"$(inherited)"', "$(inherited)")]
        if concrete:
            raise ValueError(f"project.yml must not hardcode {key}; maintain it in Config/Version.xcconfig")
    for config_name, expected_path in (("Debug", "Config/Debug.xcconfig"), ("Release", "Config/Release.xcconfig")):
        if not re.search(r'(?m)^\s*' + config_name + r'\s*:\s*' + re.escape(expected_path) + r'\s*$', text):
            raise ValueError(f"project.yml configFiles.{config_name} must point to {expected_path}")


def read_version(project):
    version_file = _version_xcconfig(project)
    if not version_file.exists():
        raise ValueError("Config/Version.xcconfig is missing")
    _check_project_yml_has_no_concrete_overrides(project)
    values = _parse_xcconfig_values(version_file)
    marketing = values.get("MARKETING_VERSION", "")
    build = values.get("CURRENT_PROJECT_VERSION", "")
    if not SEMVER.fullmatch(marketing) or not BUILD_RE.fullmatch(build):
        raise ValueError("Invalid release version or build number in Config/Version.xcconfig")
    return Version(marketing, int(build))


def read_local_build(project):
    local_file = _local_version_xcconfig(project)
    if not local_file.exists():
        return None
    values = _parse_xcconfig_values(local_file)
    build = values.get("CURRENT_PROJECT_VERSION", "")
    if not build:
        return None
    if not BUILD_RE.fullmatch(build):
        raise ValueError("Invalid local build number in Config/Version.local.xcconfig")
    return int(build)


def next_version(current, mode):
    parts = tuple(map(int, current.marketing.split(".")))
    if mode == "build":
        marketing = current.marketing
    elif mode in ("patch", "minor", "major"):
        index = {"major": 0, "minor": 1, "patch": 2}[mode]
        updated = list(parts)
        updated[index] += 1
        updated[index + 1:] = [0] * (2 - index)
        marketing = ".".join(map(str, updated))
    elif SEMVER.fullmatch(mode):
        if tuple(map(int, mode.split("."))) <= parts:
            raise ValueError("An explicit release version must be newer than the current version")
        marketing = mode
    else:
        raise ValueError("Use build, patch, minor, major, or X.Y.Z")
    # Builds never reset across marketing versions, preserving update order.
    return Version(marketing, current.build + 1)


def atomic_write(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    mode = path.stat().st_mode if path.exists() else 0o644
    fd, temporary = tempfile.mkstemp(prefix="." + path.name, dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as output:
            output.write(data)
        os.chmod(temporary, mode)
        os.replace(temporary, path)
    finally:
        Path(temporary).unlink(missing_ok=True)


@contextmanager
def version_lock(project):
    directory = project / ".build"
    directory.mkdir(exist_ok=True)
    with (directory / "version.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def check_project(project):
    expected = read_version(project)
    debug_cfg = project / "Config/Debug.xcconfig"
    release_cfg = project / "Config/Release.xcconfig"
    if not debug_cfg.exists() or '#include "Version.xcconfig"' not in debug_cfg.read_text():
        raise ValueError('Config/Debug.xcconfig must include "Version.xcconfig"')
    if not release_cfg.exists() or '#include "Version.xcconfig"' not in release_cfg.read_text():
        raise ValueError('Config/Release.xcconfig must include "Version.xcconfig"')
    if "Version.local.xcconfig" in release_cfg.read_text():
        raise ValueError("Config/Release.xcconfig must not include Version.local.xcconfig")

    pbx = project / "AgRoom.xcodeproj/project.pbxproj"
    text = pbx.read_text()
    for name in ("Debug.xcconfig", "Release.xcconfig"):
        if name not in text:
            raise ValueError(f"Generated project is missing {name}; run xcodegen generate")
    for key in ("MARKETING_VERSION", "CURRENT_PROJECT_VERSION"):
        matches = re.findall(r"\b" + key + r' = "?([^;"\n]+)"?;', text)
        if any(item != "$(inherited)" for item in matches):
            raise ValueError(f"Generated {key} overrides Config/Version.xcconfig; run xcodegen generate")
    return expected


def _format_version_xcconfig(version):
    return (
        "// Single source of truth for AgRoom release version and build number.\n"
        "// Updated via ./bump_version.sh, scripts/package.sh, or Release/Archive builds.\n"
        f"MARKETING_VERSION = {version.marketing}\n"
        f"CURRENT_PROJECT_VERSION = {version.build}\n"
    )


def bump(project, mode, dry_run=False, expected=None):
    with version_lock(project):
        updated = next_version(read_version(project), mode)
        if expected is not None and updated != expected:
            raise ValueError("Release version changed during packaging; retry with the new baseline")
        if dry_run:
            return updated
        version_file = _version_xcconfig(project)
        original = version_file.read_bytes()
        try:
            atomic_write(version_file, _format_version_xcconfig(updated).encode())
            if (project / "AgRoom.xcodeproj/project.pbxproj").exists():
                check_project(project)
        except BaseException:
            atomic_write(version_file, original)
            raise
        return updated


def bump_local(project, dry_run=False):
    with version_lock(project):
        base = read_version(project)
        current_local = read_local_build(project) or 0
        next_build = max(base.build, current_local) + 1
        updated = Version(base.marketing, next_build)
        if dry_run:
            return updated
        content = (
            "// Auto-generated local Debug build number (gitignored).\n"
            f"CURRENT_PROJECT_VERSION = {next_build}\n"
        )
        atomic_write(_local_version_xcconfig(project), content.encode())
        return updated


def verify_app(project, app, distribution=None, allow_local_build=False, planned_bump=None):
    expected = check_project(project)
    if planned_bump:
        expected = next_version(expected, planned_bump)
    expected_build = expected.build
    if allow_local_build:
        local_build = read_local_build(project)
        if local_build is not None:
            expected_build = local_build
    bundles = [app] + sorted(app.rglob("*.app")) + sorted(app.rglob("*.framework"))
    for bundle in bundles:
        candidates = [bundle / "Contents/Info.plist", bundle / "Resources/Info.plist"]
        info_path = next((path for path in candidates if path.exists()), None)
        if info_path is None:
            if bundle == app or bundle.name.startswith("AgRoom"):
                raise ValueError("AgRoom bundle Info.plist is missing")
            continue
        with info_path.open("rb") as source:
            info = plistlib.load(source)
        if bundle == app and info.get("CFBundleIdentifier") != "com.agroom.app":
            raise ValueError("Unexpected main App bundle identifier")
        if not info.get("CFBundleIdentifier", "").startswith("com.agroom."):
            continue
        if (info.get("CFBundleShortVersionString"), info.get("CFBundleVersion")) != (
                expected.marketing, str(expected_build)):
            raise ValueError("Built AgRoom bundle version does not match Config/Version.xcconfig")
        if bundle == app and distribution and info.get("AgRoomDistribution") != distribution:
            raise ValueError("Built App distribution marker does not match the requested mode")
    return Version(expected.marketing, expected_build)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    show = commands.add_parser("show")
    show.add_argument("--json", action="store_true")
    change = commands.add_parser("bump")
    change.add_argument("mode", nargs="?", default="build")
    change.add_argument("--dry-run", action="store_true")
    local_change = commands.add_parser("bump-local")
    local_change.add_argument("--dry-run", action="store_true")
    commands.add_parser("check")
    verify = commands.add_parser("verify-app")
    verify.add_argument("app", type=Path)
    verify.add_argument("--distribution", choices=("development", "unnotarized-test"))
    builds = verify.add_mutually_exclusive_group()
    builds.add_argument("--allow-local-build", action="store_true")
    builds.add_argument("--planned-bump")
    args = parser.parse_args()
    try:
        if args.command == "bump":
            value = bump(PROJECT, args.mode, args.dry_run)
        elif args.command == "bump-local":
            value = bump_local(PROJECT, args.dry_run)
        elif args.command == "check":
            value = check_project(PROJECT)
        elif args.command == "verify-app":
            value = verify_app(PROJECT, args.app, args.distribution, args.allow_local_build, args.planned_bump)
        else:
            value = read_version(PROJECT)
        if args.command == "show" and args.json:
            print(json.dumps({"version": value.marketing, "build": value.build, "tag": value.tag}))
        else:
            print(f"{value.marketing} ({value.build}) · {value.tag}")
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        message = str(error) if isinstance(error, ValueError) else "Version operation failed; check file access"
        print("error: " + message, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
