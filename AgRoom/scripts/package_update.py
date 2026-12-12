#!/usr/bin/env python3
"""Prepare an AgRoom release locally. Never publish or export signing secrets."""
import argparse
import base64
from email.utils import formatdate
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import xml.etree.ElementTree as ET

import version

ACCOUNT = "com.agroom.app.sparkle"
FEED = "https://raw.githubusercontent.com/oceanix-pr/AgRoom/updates/stable/appcast.xml"
RELEASES = "https://github.com/oceanix-pr/AgRoom/releases/download"
NS = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
ET.register_namespace("sparkle", NS[1:-1])


def checked_base64(value, length):
    if len(base64.b64decode(value, validate=True)) != length:
        raise ValueError("Invalid Sparkle public key or signature")
    return value


def public_key(project, tools, signing):
    pin = project / "Config/UpdatePublicKey.txt"
    if pin.exists():
        expected = checked_base64(pin.read_text().strip(), 32)
        if not signing:
            return expected
    else:
        # Only establish trust once. Never replace a pinned key on another machine.
        subprocess.run([tools / "generate_keys", "--account", ACCOUNT], check=True, stdout=subprocess.DEVNULL)
        expected = None
    key = checked_base64(subprocess.check_output(
        [tools / "generate_keys", "--account", ACCOUNT, "-p"], text=True).strip(), 32)
    if expected is None:
        with pin.open("x") as output:
            output.write(key + "\n")
    elif expected != key:
        raise ValueError("Sparkle Keychain identity does not match Config/UpdatePublicKey.txt")
    return key


def check_updater(app, key):
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    if (info.get("SUFeedURL") != FEED or info.get("SUPublicEDKey") != key
            or any(info.get(k) is not True for k in ("SUEnableAutomaticChecks", "SURequireSignedFeed",
                                                    "SUVerifyUpdateBeforeExtraction"))
            or any(info.get(k) is not False for k in ("SUAllowsAutomaticUpdates", "SUAutomaticallyUpdate",
                                                     "SUEnableSystemProfiling"))
            or info.get("SUSignedFeedFailureExpirationInterval") != 0
            or not (app / "Contents/Frameworks/Sparkle.framework/Sparkle").is_file()):
        raise ValueError("Packaged Sparkle configuration or framework is missing or incorrect")


def make_feed(dmg, release, signature):
    expected = f"AgRoom-{release.marketing}-{release.build}-macos-arm64-unnotarized-test.dmg"
    if dmg.name != expected or not dmg.stat().st_size:
        raise ValueError("Unexpected update image")
    rss = ET.Element("rss", version="2.0")
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "AgRoom"
    item = ET.SubElement(channel, "item")
    ET.SubElement(item, "title").text = f"AgRoom {release.marketing} (Unnotarized test)"
    ET.SubElement(item, "pubDate").text = formatdate(usegmt=True)
    ET.SubElement(item, NS + "version").text = str(release.build)
    ET.SubElement(item, NS + "shortVersionString").text = release.marketing
    ET.SubElement(item, NS + "minimumSystemVersion").text = "15.0"
    ET.SubElement(item, "enclosure", {
        "url": f"{RELEASES}/{release.tag}/{dmg.name}", "length": str(dmg.stat().st_size),
        "type": "application/octet-stream", NS + "edSignature": checked_base64(signature, 64),
    })
    ET.indent(rss)
    return ET.tostring(rss, encoding="utf-8", xml_declaration=True)


def sign_update(tools, dmg, release):
    sign = [tools / "sign_update", "--account", ACCOUNT]
    signature = subprocess.check_output([*sign, "-p", dmg], text=True).strip()
    feed = dmg.with_suffix(".appcast.xml")
    feed.write_bytes(make_feed(dmg, release, signature))
    subprocess.run([*sign, "--verify", dmg, signature], check=True)
    subprocess.run([*sign, "-p", feed], check=True)
    subprocess.run([*sign, "--verify", feed], check=True)
    return feed


def finalize(project, files, mode, release):
    # Stage and dist are on the same filesystem. Never overwrite a previous release.
    linked = []
    try:
        for source in files:
            target = project / ".build/dist" / source.name
            os.link(source, target)
            linked.append(target)
        if mode:
            version.bump(project, mode, expected=release)
        elif version.check_project(project) != release:
            raise ValueError("Preallocated release changed during packaging")
    except BaseException:
        for target in linked:
            target.unlink(missing_ok=True)
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["plan", "key", "finish"])
    parser.add_argument("--bump", default="patch")
    parser.add_argument("--distribution", choices=["development", "unnotarized-test"], required=True)
    parser.add_argument("--tools", type=Path)
    parser.add_argument("--app", type=Path)
    parser.add_argument("--dmg", type=Path)
    args = parser.parse_args()
    project = version.PROJECT
    signing = args.distribution == "unnotarized-test"
    if args.action == "plan":
        current = version.check_project(project)
        planned = version.next_version(current, args.bump) if args.bump else current
        print(planned.marketing, planned.build)
        return
    if not args.tools:
        parser.error("--tools is required")
    key = public_key(project, args.tools, signing)
    if args.action == "key":
        print(key)
        return
    if not args.app or not args.dmg:
        parser.error("--app and --dmg are required")
    release = version.verify_app(project, args.app, args.distribution, planned_bump=args.bump)
    check_updater(args.app, key)
    files = [args.dmg, args.dmg.with_suffix(".dmg.sha256")]
    if signing:
        files.append(sign_update(args.tools, args.dmg, release))
    finalize(project, files, args.bump, release)


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError:
        sys.exit("error: Sparkle signing failed. Check the login Keychain and com.agroom.app.sparkle identity.")
    except (OSError, ValueError) as error:
        sys.exit(f"error: {error}")
