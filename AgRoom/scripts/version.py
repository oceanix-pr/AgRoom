#!/usr/bin/env python3
"""Keep release versions in project.yml; verify generated projects and built bundles."""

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


@dataclass(frozen=True)
class Version:
    marketing: str
    build: int

    @property
    def tag(self):
        return "v" + self.marketing


def read_version(project):
    text = (project / "project.yml").read_text()
    settings = re.search(r"(?ms)^settings:\n(.*?)(?=^\S|\Z)", text)
    base = re.search(r"(?ms)^  base:\n(.*?)(?=^  \S|\Z)", settings.group(1)) if settings else None
    if base is None:
        raise ValueError("project.yml must define settings.base")
    values = {}
    for key in ("MARKETING_VERSION", "CURRENT_PROJECT_VERSION"):
        # Reject target/config overrides: each field has a single owner.
        definitions = re.findall(r'(?m)^\s*' + key + r'\s*:\s*([^\n]+)', text)
        concrete = [value for value in definitions if value.strip() != '"$(inherited)"']
        if len(concrete) != 1:
            raise ValueError(f"project.yml must define {key} exactly once")
        match = re.search(r'(?m)^    ' + key + r': "([^"\n]+)"$', base.group(1))
        if not match:
            raise ValueError(f"{key} must be a quoted value in settings.base")
        values[key] = match.group(1)
    marketing, build = values["MARKETING_VERSION"], values["CURRENT_PROJECT_VERSION"]
    if not SEMVER.fullmatch(marketing) or not re.fullmatch(r"[1-9][0-9]*", build):
        raise ValueError("Invalid release version or build number in project.yml")
    return Version(marketing, int(build))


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
    mode = path.stat().st_mode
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
    text = (project / "AgRoom.xcodeproj/project.pbxproj").read_text()
    for key, value in (("MARKETING_VERSION", expected.marketing),
                       ("CURRENT_PROJECT_VERSION", str(expected.build))):
        matches = re.findall(r"\b" + key + r" = \"?([^;\"\n]+)\"?;", text)
        if value not in matches or any(item not in (value, "$(inherited)") for item in matches):
            raise ValueError(f"Generated {key} is stale; run xcodegen generate")
    return expected


def bump(project, mode, dry_run=False):
    with version_lock(project):
        updated = next_version(read_version(project), mode)
        if dry_run:
            return updated
        spec = project / "project.yml"
        pbx = project / "AgRoom.xcodeproj/project.pbxproj"
        original_spec = spec.read_bytes()
        original_pbx = pbx.read_bytes() if pbx.exists() else None
        text = original_spec.decode()
        for key, value in (("MARKETING_VERSION", updated.marketing),
                           ("CURRENT_PROJECT_VERSION", str(updated.build))):
            text = re.sub(r'(?m)^(    ' + key + r': )"[^"\n]+"$',
                          lambda match: match.group(1) + '"' + value + '"', text)
        try:
            atomic_write(spec, text.encode())
            subprocess.run(["xcodegen", "generate", "--spec", str(spec), "--quiet"],
                           cwd=project, check=True, capture_output=True)
            check_project(project)
        except BaseException:
            atomic_write(spec, original_spec)
            if original_pbx is not None:
                atomic_write(pbx, original_pbx)
            elif pbx.exists():
                pbx.unlink()
            raise
        return updated


def verify_app(project, app, distribution=None):
    expected = check_project(project)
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
                expected.marketing, str(expected.build)):
            raise ValueError("Built AgRoom bundle version does not match project.yml")
        if bundle == app and distribution and info.get("AgRoomDistribution") != distribution:
            raise ValueError("Built App distribution marker does not match the requested mode")
    return expected


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    show = commands.add_parser("show")
    show.add_argument("--json", action="store_true")
    change = commands.add_parser("bump")
    change.add_argument("mode", nargs="?", default="build")
    change.add_argument("--dry-run", action="store_true")
    commands.add_parser("check")
    verify = commands.add_parser("verify-app")
    verify.add_argument("app", type=Path)
    verify.add_argument("--distribution", choices=("development", "unnotarized-test"))
    args = parser.parse_args()
    try:
        if args.command == "bump":
            value = bump(PROJECT, args.mode, args.dry_run)
        elif args.command == "check":
            value = check_project(PROJECT)
        elif args.command == "verify-app":
            value = verify_app(PROJECT, args.app, args.distribution)
        else:
            value = read_version(PROJECT)
        if args.command == "show" and args.json:
            print(json.dumps({"version": value.marketing, "build": value.build, "tag": value.tag}))
        else:
            print(f"{value.marketing} ({value.build}) · {value.tag}")
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        message = str(error) if isinstance(error, ValueError) else "Version operation failed; check XcodeGen and file access"
        print("error: " + message, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
