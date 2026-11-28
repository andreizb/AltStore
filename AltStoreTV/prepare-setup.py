#!/usr/bin/env python3
"""Prepare private AltStore setup files for an exported Apple TV app container."""

import argparse
import getpass
import os
import plistlib
import re
import uuid
import warnings
from pathlib import Path
from xml.parsers.expat import ExpatError


def pairing_port(value):
    port = int(value)
    if not 1 <= port <= 65535:
        raise argparse.ArgumentTypeError("The pairing port must be between 1 and 65535.")
    return port


def pairing_setup(record_path, port):
    record_bytes = record_path.read_bytes()
    record = plistlib.loads(record_bytes)
    if (
        not isinstance(record, dict)
        or not isinstance(record.get("identifier"), str)
        or not record["identifier"]
        or any(
            not isinstance(record.get(key), bytes) or len(record[key]) != 32
            for key in ("public_key", "private_key")
        )
    ):
        raise ValueError("Provide the RemotePairing plist produced during Apple TV pairing.")
    return {"record": record_bytes, "port": port}


def bundle_identifier(value):
    pattern = r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+"
    if not re.fullmatch(pattern, value):
        raise argparse.ArgumentTypeError("Use a dot-separated bundle identifier.")
    return value


def bundle_identifier_pair(value):
    original, separator, installed = value.partition("=")
    if not separator:
        raise argparse.ArgumentTypeError("Use ORIGINAL=REGISTERED for two bundle identifiers.")
    return bundle_identifier(original), bundle_identifier(installed)


def signing_setup(args):
    signing = {
        "certificate": args.certificate.read_bytes(),
        "deviceIdentifier": args.device_id,
        "profiles": [profile.read_bytes() for profile in args.profile],
    }
    if args.team_key:
        signing["provisioningKey"] = {
            "issuerID": str(uuid.UUID(args.issuer_id)),
            "keyID": args.key_id,
            "privateKeyPEM": args.team_key.read_text(encoding="utf-8"),
        }
    if args.bundle_id:
        signing["bundleIdentifiers"] = dict(args.bundle_id)
    if args.bundle_prefix:
        signing["bundleIdentifierPrefix"] = args.bundle_prefix

    with warnings.catch_warnings():
        warnings.simplefilter("error", getpass.GetPassWarning)
        password = getpass.getpass("PKCS#12 password (leave blank if empty): ")
    if password:
        signing["certificatePassword"] = password
    return signing


def write_setup_files(directory, configurations):
    files = {
        directory / name: plistlib.dumps(value, fmt=plistlib.FMT_BINARY)
        for name, value in configurations.items()
    }
    directory.mkdir(parents=True, exist_ok=True)
    pending = {}
    for path, contents in files.items():
        if path.is_symlink():
            raise FileExistsError(f"A setup file already exists at {path}.")
        if path.exists():
            if not path.is_file() or path.read_bytes() != contents:
                raise FileExistsError(f"A different setup file already exists at {path}.")
        else:
            pending[path] = contents

    created = []
    try:
        for path, contents in pending.items():
            descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            created.append(path)
            with os.fdopen(descriptor, "wb") as file:
                file.write(contents)
    except (OSError, KeyboardInterrupt):
        for path in created:
            path.unlink(missing_ok=True)
        raise
    return files


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app-data", required=True, type=Path, help="Exported app container's AppData directory")
    parser.add_argument("--pairing-record", required=True, type=Path, help="Apple TV RemotePairing plist")
    parser.add_argument("--port", required=True, type=pairing_port, help="Port of this Apple TV's paired service")
    parser.add_argument("--certificate", type=Path, help="Optional development PKCS#12 file")
    parser.add_argument("--device-id", help="Apple TV device identifier for signing")
    parser.add_argument("--profile", action="append", default=[], type=Path, help="A tvOS development profile, repeat for each app or extension")
    parser.add_argument("--bundle-id", action="append", default=[], type=bundle_identifier_pair,
                        metavar="ORIGINAL=REGISTERED", help="An alternate registered bundle identifier for a catalog app")
    parser.add_argument("--bundle-prefix", type=bundle_identifier,
                        help="Register new bundle identifiers under this prefix using the team key")
    parser.add_argument("--team-key", type=Path, help="Optional App Store Connect team .p8 key for renewal")
    parser.add_argument("--issuer-id", help="App Store Connect team API issuer ID")
    parser.add_argument("--key-id", help="App Store Connect team API key ID")
    args = parser.parse_args()

    if not args.app_data.is_dir():
        parser.error("Provide the AppData directory inside the exported .xcappdata container.")
    team_fields = (args.team_key, args.issuer_id, args.key_id)
    if any(team_fields) and not all(team_fields):
        parser.error("Provide --team-key, --issuer-id, and --key-id together.")
    if args.bundle_prefix and not args.team_key:
        parser.error("--bundle-prefix requires an App Store Connect team key.")
    if not args.certificate and (args.device_id or args.profile or args.team_key or args.bundle_id):
        parser.error("Signing options require --certificate.")
    if args.certificate and (not args.device_id or not (args.profile or args.team_key)):
        parser.error("Provide --device-id and at least one --profile or an App Store Connect team key.")
    if any(len(set(identifiers)) != len(args.bundle_id) for identifiers in (
        (original.lower() for original, _ in args.bundle_id),
        (installed.lower() for _, installed in args.bundle_id),
    )):
        parser.error("Each original and registered bundle identifier can be used once.")

    try:
        configurations = {"AltStorePairing.plist": pairing_setup(args.pairing_record, args.port)}
        if args.certificate:
            configurations["AltStoreSigning.plist"] = signing_setup(args)
        paths = write_setup_files(args.app_data / "Library" / "Caches", configurations)
    except (OSError, EOFError, ValueError, plistlib.InvalidFileException, ExpatError) as error:
        parser.exit(1, f"Could not prepare setup files: {error}\n")
    except getpass.GetPassWarning:
        parser.exit(1, "Run this command in a terminal to enter the certificate password privately.\n")
    except KeyboardInterrupt:
        parser.exit(130, "Setup was interrupted. Run the same command to continue.\n")

    for path in paths:
        print(f"Setup file ready at {path}")


if __name__ == "__main__":
    main()
