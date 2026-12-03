#!/usr/bin/env python3
"""Reject developer home paths, credentials and private build files before packaging."""
from pathlib import Path
import re
import sys


PATTERNS = {
    # runner is the verified upstream GitHub Actions build identity, not a developer account.
    "developer-home-path": rb"(?:/Users/|/home/)(?!runner/)[^/\s\x00\"<>]{1,64}/",
    "private-key": rb"-----BEGIN (?:RSA |EC |OPENSSH |ENCRYPTED )?PRIVATE KEY-----",
    "api-token": rb"(?<![A-Za-z0-9])(?:sk-(?:proj-|ant-api\d+-)?[A-Za-z0-9_-]{24,}|gh[pousr]_[A-Za-z0-9]{25,}|github_pat_[A-Za-z0-9_]{30,}|AIza[0-9A-Za-z_-]{30,}|AKIA[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]{20,})",
}
PRIVATE_SUFFIXES = {".p8", ".p12", ".pfx", ".keychain-db", ".mobileprovision", ".provisionprofile", ".sqlite", ".xcresult", ".dSYM"}


def inspect(app):
    if not (app / "Contents/Info.plist").is_file():
        raise ValueError("App Info.plist is missing")
    findings = []
    for path in sorted(app.rglob("*")):
        relative = str(path.relative_to(app))
        if path.is_symlink():
            if not path.resolve().is_relative_to(app.resolve()):
                findings.append((relative, "escaping-symlink"))
            continue
        if path.suffix in PRIVATE_SUFFIXES or path.name == ".env" or path.name.startswith(".env."):
            findings.append((relative, "private-build-file"))
        if not path.is_file():
            continue
        data = path.read_bytes()
        for kind, pattern in PATTERNS.items():
            if re.search(pattern, data):
                findings.append((relative, kind))
    return findings


def main():
    if len(sys.argv) != 2:
        print("Usage: release_privacy.py AgRoom.app", file=sys.stderr)
        return 1
    try:
        findings = inspect(Path(sys.argv[1]))
    except (OSError, ValueError):
        print("error: Cannot inspect the release app", file=sys.stderr)
        return 1
    if findings:
        for path, kind in findings:
            print(f"error: {kind}: {path}", file=sys.stderr)
        return 1
    print("Release app privacy guard passed; manual resource and signing identity review is still required.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
