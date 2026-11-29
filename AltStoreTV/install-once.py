#!/usr/bin/env python3
"""Install or recover AltStore TV using an existing Xcode account and signing identity."""

import argparse
import datetime
import hashlib
import json
import os
import platform
import plistlib
import re
import signal
import subprocess
import sys
import tempfile
from pathlib import Path


REPOSITORY = "https://github.com/andreizb/AltStore.git"
SOURCE_REVISION = "867589ac58369d7609c1b31742cde176942ef430"
RUST_VERSION = "1.100.1"
RUSTUP_VERSION = "1.28.2"
RUSTUP_HASHES = {
    "arm64": ("aarch64-apple-darwin", "20ef5516c31b1ac2290084199ba77dbbcaa1406c45c1d978ca68558ef5964ef5"),
    "x86_64": ("x86_64-apple-darwin", "9c331076f62b4d0edeae63d9d1c9442d5fe39b37b05025ec8d41c5ed35486496"),
}
UDID = re.compile(r"(?:[0-9a-f]{8}-[0-9a-f]{16}|[0-9a-f]{40})", re.IGNORECASE)
BUNDLE_ID = re.compile(r"[a-z0-9-]+(?:\.[a-z0-9-]+)+", re.IGNORECASE)
TEAM_ID = re.compile(r"[A-Z0-9]{10}")
XCRUN = "/usr/bin/xcrun"
SECURITY = "/usr/bin/security"


class InstallError(Exception):
    pass


class Interrupted(KeyboardInterrupt):
    def __init__(self, signum):
        self.signum = signum


def interrupt(signum, _frame):
    raise Interrupted(signum)


def run(stage, command, *, directory, environment, capture=False, input_data=None):
    with subprocess.Popen(
        command, cwd=directory, env=environment, start_new_session=True,
        stdin=subprocess.PIPE if input_data is not None else subprocess.DEVNULL,
        stdout=subprocess.PIPE if capture else subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    ) as process:
        try:
            output, _ = process.communicate(input=input_data)
        except KeyboardInterrupt:
            for signum in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
                signal.signal(signum, signal.SIG_IGN)
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGTERM)
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait()
            raise
        if process.returncode:
            raise InstallError(f"{stage} failed (exit {process.returncode}).")
        return output if capture else None


def label(value, fallback):
    if not isinstance(value, str):
        return fallback
    value = "".join(character for character in value if character.isprintable())
    value = re.sub(r"\S+@\S+", "[account]", value)
    value = re.sub(r"\b(?:[0-9a-f]{8}-[0-9a-f]{16}|[0-9a-f]{40})\b", "[identifier]", value, flags=re.IGNORECASE)
    value = re.sub(r"\b[A-Z0-9]{10}\b", "[team]", value)
    return value.strip()[:100] or fallback


def choose(options, prompt, *, confirm=False):
    if len(options) == 1 and not confirm:
        return options[0][0]
    try:
        with open("/dev/tty", encoding="utf-8") as terminal_input, open("/dev/tty", "w", encoding="utf-8") as terminal:
            terminal.write(f"\n{prompt}\n")
            for number, (_, name) in enumerate(options, 1):
                terminal.write(f"  {number}. {name}\n")
            terminal.write("Enter a number to continue, or press Return to cancel: ")
            terminal.flush()
            answer = terminal_input.readline().strip()
    except OSError:
        raise InstallError("A selection is required. Run this command in an interactive Terminal window.") from None
    if answer.isascii() and answer.isdecimal() and len(answer) <= len(str(len(options))):
        index = int(answer)
        if 1 <= index <= len(options):
            return options[index - 1][0]
    raise InstallError("No selection confirmed. AltStore was left in place.")


def apple_tv(devices, requested):
    matches = {}
    for device in devices:
        properties = device.get("properties", {})
        hardware = {**device.get("hardwareProperties", {}), **properties}
        connection = {**device.get("connectionProperties", {}), **properties}
        udid = hardware.get("udid") or device.get("udid") or device.get("identifier", "")
        if (
            hardware.get("productType", "").startswith("AppleTV")
            and connection.get("pairingState") == "paired"
            and isinstance(udid, str) and UDID.fullmatch(udid)
            and (requested is None or requested.casefold() == udid.casefold())
        ):
            name = properties.get("name") or device.get("deviceProperties", {}).get("name")
            matches[udid.upper()] = f'{label(name, "Apple TV")} · device ending {udid[-4:]}'
    if not matches:
        raise InstallError("No matching paired Apple TV was found. Check Xcode Device Hub.")
    return choose(list(matches.items()), "Select the Apple TV to use.")


def existing_app(apps, requested):
    candidates = [
        app for app in apps
        if isinstance(app.get("bundleIdentifier"), str)
        and BUNDLE_ID.fullmatch(app["bundleIdentifier"])
        and (str(app.get("name") or "").casefold() in {"altstore", "altstoretv", "altstore tv"}
             or str(app.get("displayName") or "").casefold() in {"altstore", "altstore tv"}
             or app["bundleIdentifier"] == "com.rileytestut.AltStore.TV"
             or app["bundleIdentifier"].casefold().startswith("local.altstore.tv."))
    ]
    if requested:
        existing = next((app for app in apps if app.get("bundleIdentifier") == requested), None)
        if existing:
            return existing
        if candidates:
            raise InstallError("An existing AltStore uses another bundle identifier. No app was overwritten.")
        return None
    if not candidates:
        return None
    return choose([(app, label(app["bundleIdentifier"], "AltStore TV")) for app in candidates],
                  "Select the existing AltStore copy to recover.")


def installed_team(app):
    if app is None:
        return None
    team = app.get("teamIdentifier")
    application_identifier = app.get("applicationIdentifier")
    prefix = application_identifier.partition(".")[0] if isinstance(application_identifier, str) else None
    if isinstance(team, str) and TEAM_ID.fullmatch(team):
        return team
    return prefix if prefix and TEAM_ID.fullmatch(prefix) else None


def development_identities(command):
    identities = command("Reading existing signing identities", [SECURITY, "find-identity", "-v", "-p", "codesigning"], capture=True)
    valid = set(re.findall(rb"\b([A-Fa-f0-9]{40})\b", identities.upper()))
    certificates = command("Reading Apple Development certificates", [SECURITY, "find-certificate", "-a", "-c", "Apple Development", "-p"], capture=True)
    found = {}
    for pem in re.findall(rb"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", certificates, re.DOTALL):
        subject = command("Reading certificate identity", ["/usr/bin/openssl", "x509", "-noout", "-subject", "-nameopt", "RFC2253"], capture=True, input_data=pem)
        team = re.search(rb"(?:^subject=\s*|,)OU=([A-Z0-9]{10})(?:,|\s*$)", subject)
        if team is None:
            continue
        der = command("Reading certificate fingerprint", ["/usr/bin/openssl", "x509", "-outform", "DER"], capture=True, input_data=pem)
        fingerprint = hashlib.sha1(der).hexdigest().upper().encode()
        if fingerprint in valid:
            common_name = re.search(rb"(?:^subject=\s*|,)CN=((?:\\.|[^,])*)", subject)
            name = label(common_name[1].decode(errors="replace") if common_name else None, "Apple Development")
            found[fingerprint.decode()] = (team[1].decode(), name)
    return found


def signing_identity(identities, requested, app):
    owner = installed_team(app)
    if owner and requested and requested != owner:
        raise InstallError("The requested signing team differs from the installed app. No app was overwritten.")
    team = owner or requested
    options = [
        ((certificate_team, fingerprint), f"{name} · certificate ending {fingerprint[-4:]}")
        for fingerprint, (certificate_team, name) in identities.items()
        if team is None or certificate_team == team
    ]
    if not options:
        message = ("The installed app's team has no matching Apple Development identity on this Mac. No app was overwritten."
                   if owner else "No matching Apple Development identity was found. Check Xcode Accounts.")
        raise InstallError(message)
    prompt = ("Xcode did not report the installed app’s team. Confirm the original signing identity."
              if app is not None and owner is None else "Select the intended Apple Development signing identity.")
    return choose(options, prompt, confirm=app is not None and owner is None)


def verify_profile(profile, team, bundle, device, fingerprint, now):
    entitlements = profile.get("Entitlements", {})
    identifiers = {f"{prefix}.{bundle}" for prefix in profile.get("ApplicationIdentifierPrefix", [])}
    if (
        team not in profile.get("TeamIdentifier", [])
        or entitlements.get("com.apple.developer.team-identifier") != team
        or entitlements.get("application-identifier") not in identifiers
        or not any(item.casefold() == device.casefold() for item in profile.get("ProvisionedDevices", []))
        or not any(hashlib.sha1(cert).hexdigest().upper() == fingerprint for cert in profile.get("DeveloperCertificates", []))
    ):
        raise InstallError("The profile does not authorize the expected team, app, certificate, and Apple TV.")
    expiry = profile.get("ExpirationDate")
    if not isinstance(expiry, datetime.datetime):
        raise InstallError("The profile has no expiration date.")
    if expiry.tzinfo is None:
        expiry = expiry.replace(tzinfo=datetime.timezone.utc)
    if expiry <= now:
        raise InstallError("Xcode returned an expired profile. Reauthenticate the requested team in Xcode.")
    return expiry


def prepare_source(work, environment):
    source = work / "source"
    source.mkdir()
    def git(*arguments, capture=False):
        return run("Fetching pinned AltStore source", ["/usr/bin/git", *arguments],
                   directory=source, environment=environment, capture=capture)

    git("init", "--quiet")
    git("remote", "add", "origin", REPOSITORY)
    git("fetch", "--no-tags", "--depth", "1", "origin", SOURCE_REVISION)
    git("checkout", "--quiet", "--detach", "FETCH_HEAD")
    if git("rev-parse", "HEAD", capture=True).decode().strip() != SOURCE_REVISION:
        raise InstallError("GitHub returned an unexpected source revision.")
    git("submodule", "update", "--init", "--recursive", "--depth", "1")
    return source


def build_libraries(work, source, environment):
    arch = platform.machine()
    if arch not in RUSTUP_HASHES:
        raise InstallError("This Mac architecture is unsupported.")
    triple, digest = RUSTUP_HASHES[arch]
    installer = work / "rustup-init"
    run("Downloading temporary Rust tools", [
        "/usr/bin/curl", "--fail", "--silent", "--show-error", "--location", "--proto", "=https",
        "--proto-redir", "=https", "--output", str(installer),
        f"https://static.rust-lang.org/rustup/archive/{RUSTUP_VERSION}/{triple}/rustup-init",
    ], directory=work, environment=environment)
    if hashlib.sha256(installer.read_bytes()).hexdigest() != digest:
        raise InstallError("The temporary Rust installer checksum does not match.")
    installer.chmod(0o700)
    environment["RUSTUP_HOME"] = str(work / "rustup")
    environment["RUSTUP_INIT_SKIP_PATH_CHECK"] = "yes"
    environment["CARGO_HOME"] = str(work / "cargo")
    environment["RUSTUP_TOOLCHAIN"] = RUST_VERSION
    environment["PATH"] = f"{work / 'cargo/bin'}:/usr/bin:/bin:/usr/sbin:/sbin"
    run("Preparing Rust inside the temporary directory", [
        str(installer), "-y", "--no-modify-path", "--profile", "minimal",
        "--default-toolchain", RUST_VERSION,
        "--target", "aarch64-apple-tvos", "--target", "aarch64-apple-tvos-sim",
    ], directory=work, environment=environment)
    for script in ("build-idevice.sh", "build-signing.sh"):
        run(f"Building {script}", ["/bin/bash", str(source / "AltStoreTV" / script)],
            directory=source, environment=environment)


def install(args, work):
    scratch = work / "tmp"
    scratch.mkdir()
    environment = dict(os.environ, TMPDIR=str(scratch) + "/", XDG_CACHE_HOME=str(work / "cache"),
                       GIT_CONFIG_GLOBAL="/dev/null", GIT_TERMINAL_PROMPT="0")

    def command(stage, arguments, **options):
        return run(stage, arguments, directory=work, environment=environment, **options)

    def device_result(stage, filename, arguments):
        output = work / filename
        command(stage, [XCRUN, "devicectl", *arguments, "--json-output", str(output)])
        return json.loads(output.read_text(encoding="utf-8"))["result"]

    command("Checking the installed Xcode tvOS SDK", [XCRUN, "--sdk", "appletvos", "--show-sdk-path"])
    device = apple_tv(device_result("Finding the paired Apple TV", "devices.json", ["list", "devices"])["devices"],
                      args.device)
    list_apps = ["device", "info", "apps", "--device", device]
    apps = device_result("Reading installed apps", "before.json", list_apps)["apps"]
    existing = existing_app(apps, args.bundle_id)
    team, identity = signing_identity(development_identities(command), args.team, existing)
    new_identifier = "local.altstore.tv." + hashlib.sha256(team.encode()).hexdigest()[:12]
    bundle = existing["bundleIdentifier"] if existing else args.bundle_id or new_identifier
    print("Downloading the pinned source and building in temporary storage…", flush=True)
    source = prepare_source(work, environment)
    build_libraries(work, source, environment)
    derived = work / "DerivedData"

    print("Asking Xcode for a valid tvOS profile and signing AltStore…", flush=True)
    command("Xcode build and signing for the requested team", [
        XCRUN, "xcodebuild", "-workspace", str(source / "AltStore.xcworkspace"), "-scheme", "AltStoreTV",
        "-configuration", "Debug", "-destination", f"platform=tvOS,id={device}",
        "-derivedDataPath", str(derived), "-clonedSourcePackagesDirPath", str(work / "SourcePackages"),
        "-disablePackageRepositoryCache", "-onlyUsePackageVersionsFromResolvedFile", "-allowProvisioningUpdates",
        f"DEVELOPMENT_TEAM={team}", f"PRODUCT_BUNDLE_IDENTIFIER={bundle}", f"CODE_SIGN_IDENTITY={identity}",
        "build",
    ])
    app = derived / "Build/Products/Debug-appletvos/AltStoreTV.app"
    with (app / "Info.plist").open("rb") as file:
        info = plistlib.load(file)
    if info.get("CFBundleIdentifier") != bundle or "AppleTVOS" not in info.get("CFBundleSupportedPlatforms", []):
        raise InstallError("The build output is not the expected Apple TV app.")
    profile = plistlib.loads(command("Reading the signed provisioning profile", [
        SECURITY, "cms", "-D", "-i", str(app / "embedded.mobileprovision"),
    ], capture=True))
    expiry = verify_profile(profile, team, bundle, device, identity, datetime.datetime.now(datetime.timezone.utc))
    if existing and isinstance(existing.get("applicationIdentifier"), str):
        new_app_identifier = profile["Entitlements"]["application-identifier"]
        if existing["applicationIdentifier"] != new_app_identifier:
            raise InstallError("The new profile changes the installed application identity. No app was overwritten.")
    command("Verifying the app signature", ["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)])
    command("Verifying the development certificate", [
        "/usr/bin/codesign", "-d", "--extract-certificates", str(app),
    ])
    certificate = work / "codesign0"
    if not certificate.is_file() or hashlib.sha1(certificate.read_bytes()).hexdigest().upper() != identity:
        raise InstallError("Xcode used a different signing certificate.")
    print("Installing over the existing copy, if present…", flush=True)
    device_result("Installing AltStore TV", "install.json", ["device", "install", "app", "--device", device, str(app)])
    apps = device_result("Verifying the installed app", "after.json", list_apps)["apps"]
    if not any(item.get("bundleIdentifier") == bundle for item in apps):
        raise InstallError("Installation returned successfully, but Xcode did not list the expected app afterward.")
    return expiry


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--team", help="Use a particular existing Apple Developer Team ID")
    parser.add_argument("--device", help="Hardware UDID when there is more than one paired Apple TV")
    parser.add_argument("--bundle-id", help="Existing AltStore bundle identifier when discovery is ambiguous")
    args = parser.parse_args()
    if args.team and not TEAM_ID.fullmatch(args.team):
        parser.error("--team must be a 10-character Team ID")
    if args.device and not UDID.fullmatch(args.device):
        parser.error("--device must be the Apple TV hardware UDID")
    if args.bundle_id and not BUNDLE_ID.fullmatch(args.bundle_id):
        parser.error("--bundle-id must be a dot-separated bundle identifier")
    if sys.platform != "darwin":
        parser.error("This command requires macOS with Xcode already installed.")

    for signum in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(signum, interrupt)
    try:
        with tempfile.TemporaryDirectory(prefix="altstore-tv-once-", dir="/private/tmp") as temporary:
            expiry = install(args, Path(temporary))
    except Interrupted as interrupted:
        print("Interrupted. Temporary installer files were removed.", file=sys.stderr)
        return 128 + interrupted.signum
    except InstallError as error:
        print(f"AltStore TV install failed. {error}", file=sys.stderr)
        return 1
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        print("AltStore TV install failed. The local build, device, or profile information could not be read.", file=sys.stderr)
        return 1
    print(f"Verified AltStore TV. Signing profile expires {expiry.astimezone().isoformat(timespec='minutes')}.")
    print("Temporary installer files removed.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
