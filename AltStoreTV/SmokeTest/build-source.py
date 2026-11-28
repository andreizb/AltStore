#!/usr/bin/env python3
"""Build an Apple TV test IPA and its AltStore source on a Mac with Xcode."""

import argparse
import hashlib
import json
import plistlib
import re
import subprocess
import tempfile
import zipfile
from pathlib import Path
from urllib.parse import urlsplit


def https_directory(value):
    try:
        url = urlsplit(value)
        port = url.port
    except ValueError as error:
        raise argparse.ArgumentTypeError("Use a valid HTTPS URL.") from error
    if (
        url.scheme != "https"
        or not url.hostname
        or port == 0
        or url.username is not None
        or url.password is not None
        or url.query
        or url.fragment
        or any(character.isspace() for character in value)
    ):
        raise argparse.ArgumentTypeError("Use the HTTPS directory where both generated files will be hosted.")
    return url.geturl().rstrip("/") + "/"


def bundle_identifier(value):
    if not re.fullmatch(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", value):
        raise argparse.ArgumentTypeError("Use a dot-separated bundle identifier.")
    return value


def deployment_target():
    config = Path(__file__).resolve().parents[1] / "AltStoreTV.xcconfig"
    for line in config.read_text().splitlines():
        key, _, value = line.partition("=")
        if key.strip() == "TVOS_DEPLOYMENT_TARGET":
            return value.strip()
    raise ValueError("Set TVOS_DEPLOYMENT_TARGET in AltStoreTV.xcconfig.")


def build_source(directory, base_url, identifier, include_update=False):
    name = "AltStore tvOS Test"
    executable_name = "SmokeTest"
    minimum_version = deployment_target()

    payload = directory / "Payload"
    app = payload / "SmokeTest.app"
    app.mkdir(parents=True)
    executable = app / executable_name
    sdk = subprocess.check_output(["xcrun", "--sdk", "appletvos", "--show-sdk-path"], text=True).strip()
    subprocess.run([
        "xcrun", "--sdk", "appletvos", "swiftc", "-parse-as-library", "-O",
        "-target", f"arm64-apple-tvos{minimum_version}", "-sdk", sdk,
        str(Path(__file__).resolve().with_name("SmokeTestApp.swift")), "-o", str(executable),
    ], check=True)

    info = app / "Info.plist"
    manifest = {
        "CFBundleDevelopmentRegion": "en",
        "CFBundleDisplayName": name,
        "CFBundleExecutable": executable_name,
        "CFBundleIdentifier": identifier,
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": executable_name,
        "CFBundlePackageType": "APPL",
        "CFBundleSupportedPlatforms": ["AppleTVOS"],
        "DTPlatformName": "appletvos",
        "MinimumOSVersion": minimum_version,
        "UIDeviceFamily": [3],
    }

    releases = [("SmokeTest.ipa", "1.0", "1")]
    if include_update:
        releases.insert(0, ("SmokeTest-1.1.ipa", "1.1", "2"))

    packages = []
    versions = []
    for filename, version, build in releases:
        manifest["CFBundleShortVersionString"] = version
        manifest["CFBundleVersion"] = build
        info.write_bytes(plistlib.dumps(manifest, fmt=plistlib.FMT_BINARY))
        package = directory / filename
        with zipfile.ZipFile(package, "w", zipfile.ZIP_DEFLATED) as archive:
            for item in (info, executable):
                archive.write(item, item.relative_to(directory).as_posix())
        packages.append(package)
        versions.append({
            "version": version,
            "buildVersion": build,
            "minOSVersion": minimum_version,
            "downloadURL": base_url + package.name,
            "sha256": hashlib.sha256(package.read_bytes()).hexdigest(),
        })

    catalog = directory / "source.json"
    catalog.write_text(json.dumps({
        "name": "AltStore tvOS Test Source",
        "apps": [{
            "name": name,
            "bundleIdentifier": identifier,
            "localizedDescription": "Use the saved test value to check that refresh and updates preserve app data.",
            "versions": versions,
        }],
    }, indent=2) + "\n", encoding="utf-8")
    return packages, catalog


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--base-url", required=True, type=https_directory)
    parser.add_argument("--bundle-id", type=bundle_identifier, default="io.altstore.tvossmoketest")
    parser.add_argument("--include-update", action="store_true", help="Include a second release for testing updates.")
    args = parser.parse_args()
    try:
        args.output.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=args.output) as staging:
            packages, catalog = build_source(Path(staging), args.base_url, args.bundle_id, args.include_update)
            for file in (*packages, catalog):
                file.replace(args.output / file.name)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Could not build the test source: {error}\n")
    print(args.base_url + catalog.name)


if __name__ == "__main__":
    main()
