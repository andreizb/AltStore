#!/usr/bin/env python3
"""Build, sign, and reinstall this project's AltStoreTV on a paired Apple TV."""

import argparse
import datetime
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
UTC = datetime.timezone.utc
INTERVAL = 15 * 60
RENEW_BEFORE = datetime.timedelta(hours=48)


def arguments():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True, metavar="UDID", help="Apple TV hardware UDID shown in Xcode")
    parser.add_argument("--team", required=True, metavar="ID", help="Team ID used for the existing AltStore TV install")
    parser.add_argument("--bundle-id", required=True, help="Bundle identifier of the existing AltStore TV install")
    parser.add_argument("--watch", action="store_true", help="Stay running and retry renewal every 15 minutes when due")
    args = parser.parse_args()

    for pattern, value, message in (
        (r"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}|[0-9A-Fa-f]{40}", args.device,
         "--device must be the hardware UDID from Xcode, not the TV name."),
        (r"[A-Z0-9]{10}", args.team, "--team must be a 10-character Apple Developer Team ID."),
        (r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+", args.bundle_id, "--bundle-id must be a dot-separated identifier."),
    ):
        if not re.fullmatch(pattern, value):
            parser.error(message)

    return args


def check_prerequisites():
    if sys.platform != "darwin":
        raise ValueError("This helper requires macOS with Xcode and the tvOS SDK.")
    for path in (
        ROOT / "build/idevice-tvos/IDevice.xcframework",
        ROOT / "build/signing-tvos/AltStoreTVSigning.xcframework",
    ):
        if not (path / "Info.plist").is_file():
            raise ValueError(f"Missing {path.name}. Prepare the tvOS libraries using the checkout instructions first.")
    subprocess.run(["/usr/bin/xcrun", "--sdk", "appletvos", "--show-sdk-path"], check=True)


def verify_bundle(app, profile, args, now):
    with (app / "Info.plist").open("rb") as file:
        info = plistlib.load(file)
    if info.get("CFBundleIdentifier") != args.bundle_id or "AppleTVOS" not in info.get("CFBundleSupportedPlatforms", []):
        raise ValueError("The build does not match the requested bundle identifier and Apple TV platform.")

    entitlements = profile.get("Entitlements", {})
    identifier_prefixes = profile.get("ApplicationIdentifierPrefix", [])
    application_identifiers = {f"{prefix}.{args.bundle_id}" for prefix in identifier_prefixes}
    if (
        args.team not in profile.get("TeamIdentifier", [])
        or entitlements.get("com.apple.developer.team-identifier") != args.team
        or entitlements.get("application-identifier") not in application_identifiers
    ):
        raise ValueError("The profile belongs to a different team or app. Check the original signing settings.")
    if not any(device.casefold() == args.device.casefold() for device in profile.get("ProvisionedDevices", [])):
        raise ValueError("The profile does not include this Apple TV.")

    expiration = profile.get("ExpirationDate")
    if not isinstance(expiration, datetime.datetime):
        raise ValueError("The provisioning profile has no expiration date.")
    if expiration.tzinfo is None:
        expiration = expiration.replace(tzinfo=UTC)
    if expiration <= now:
        raise ValueError("Xcode did not issue a valid profile. Check the Apple Account in Xcode.")
    return expiration


def refresh(args, derived_data, last_installed):
    products = derived_data / "Build/Products/Debug-appletvos"
    app = products / "AltStoreTV.app"
    if app.is_dir():
        # Force a new signing pass inside this run's temporary build directory.
        shutil.rmtree(app)

    subprocess.run([
        "/usr/bin/xcrun", "xcodebuild",
        "-workspace", str(ROOT / "AltStore.xcworkspace"),
        "-scheme", "AltStoreTV",
        "-configuration", "Debug",
        "-destination", f"platform=tvOS,id={args.device}",
        "-derivedDataPath", str(derived_data),
        "-allowProvisioningUpdates",
        "-allowProvisioningDeviceRegistration",
        "-quiet",
        f"DEVELOPMENT_TEAM={args.team}",
        f"PRODUCT_BUNDLE_IDENTIFIER={args.bundle_id}",
        "build",
    ], cwd=ROOT, check=True)
    profile = plistlib.loads(subprocess.check_output([
        "/usr/bin/security", "cms", "-D", "-i", str(app / "embedded.mobileprovision"),
    ]))
    expires = verify_bundle(app, profile, args, datetime.datetime.now(UTC))
    if last_installed is not None and expires <= last_installed:
        print("Xcode returned the same or an earlier expiration. Waiting for a newer profile.", flush=True)
        return last_installed

    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    subprocess.run([
        "/usr/bin/xcrun", "devicectl", "device", "install", "app", "--device", args.device, str(app),
    ], check=True, timeout=120)
    print(f"AltStore TV reinstalled. Profile expires {expires.isoformat(timespec='seconds')}.", flush=True)
    return expires


def main():
    args = arguments()
    errors = (OSError, ValueError, plistlib.InvalidFileException, subprocess.SubprocessError)
    try:
        check_prerequisites()
        with tempfile.TemporaryDirectory(prefix="altstore-tv-refresh-") as work:
            derived_data = Path(work) / "DerivedData"
            last_installed = None
            while True:
                now = datetime.datetime.now(UTC)
                if last_installed is None or last_installed <= now + RENEW_BEFORE:
                    try:
                        last_installed = refresh(args, derived_data, last_installed)
                    except errors as error:
                        if not args.watch:
                            raise
                        print(f"Refresh failed. Retrying in 15 minutes. {error}", file=sys.stderr, flush=True)
                if not args.watch:
                    return 0
                time.sleep(INTERVAL)
    except KeyboardInterrupt:
        return 130
    except errors as error:
        print(f"Refresh failed. {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
