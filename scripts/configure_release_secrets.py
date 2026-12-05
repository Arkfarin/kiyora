#!/usr/bin/env python3
"""Validate and upload Kiyora release secrets without printing their values."""

import argparse
import base64
import binascii
import json
import re
import stat
import subprocess
import sys
from pathlib import Path


SECRET_NAMES = (
    "KIYORA_TELEGRAM_CONFIG_JSON",
    "KIYORA_ANDROID_KEYSTORE_BASE64",
    "KIYORA_ANDROID_SIGNING_PROPERTIES_BASE64",
)
REPO = "Arkfarin/kiyora"


def validate(path: Path) -> None:
    if not path.is_file():
        raise ValueError(f"Missing file: {path}")
    if stat.S_IMODE(path.stat().st_mode) & 0o077:
        raise ValueError(f"Private file {path} must have mode 600 (chmod 600 {path})")

    values = {}
    for lineno, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        if "=" not in line:
            raise ValueError(f"Line {lineno} must be KEY=VALUE")
        name, value = line.split("=", 1)
        if name not in SECRET_NAMES or name in values:
            raise ValueError(f"Unexpected or duplicate secret name on line {lineno}: {name}")
        if not value or value.startswith(("REPLACE", "TODO", "<")):
            raise ValueError(f"Missing real value for {name}")
        values[name] = value

    missing = set(SECRET_NAMES) - values.keys()
    if missing:
        raise ValueError(f"Missing secret names: {', '.join(sorted(missing))}")

    try:
        telegram = json.loads(values["KIYORA_TELEGRAM_CONFIG_JSON"])
    except json.JSONDecodeError as exc:
        raise ValueError("Telegram configuration must be valid single-line JSON") from exc
    if not isinstance(telegram, dict) or type(telegram.get("api_id")) is not int or telegram["api_id"] <= 0:
        raise ValueError("Telegram configuration requires a positive integer api_id")
    if not re.fullmatch(r"[0-9a-fA-F]{32}", str(telegram.get("api_hash", ""))):
        raise ValueError("Telegram configuration requires a 32-character hexadecimal api_hash")

    def decode(name: str) -> bytes:
        try:
            return base64.b64decode(values[name], validate=True)
        except (ValueError, binascii.Error) as exc:
            raise ValueError(f"{name} is not valid Base64") from exc

    keystore = decode("KIYORA_ANDROID_KEYSTORE_BASE64")
    if len(keystore) < 200 or not keystore.startswith(b"\x30"):
        raise ValueError("Keystore must be the Base64 of an existing binary PKCS#12 file")

    try:
        properties = decode("KIYORA_ANDROID_SIGNING_PROPERTIES_BASE64").decode("utf-8")
    except UnicodeDecodeError as exc:
        raise ValueError("Signing properties must decode to UTF-8 text") from exc
    parsed = {}
    for line in properties.splitlines():
        line = line.strip()
        if not line or line.startswith(("#", "!")):
            continue
        if "=" not in line:
            raise ValueError("Signing properties must contain KEY=VALUE lines")
        name, value = line.split("=", 1)
        parsed[name.strip()] = value.strip()
    required = ("storeFile", "storePassword", "keyAlias", "keyPassword")
    if any(not parsed.get(name) for name in required):
        raise ValueError("Signing properties missing storeFile/storePassword/keyAlias/keyPassword")
    if parsed["storeFile"] != "release.p12":
        raise ValueError("Signing storeFile must be release.p12 to match the CI signing path")
    if parsed.get("storeType", "PKCS12").upper() != "PKCS12":
        raise ValueError("Signing storeType must be PKCS12")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--file", type=Path, default=Path("release-secrets.env"))
    parser.add_argument("--check-only", action="store_true")
    args = parser.parse_args()
    try:
        validate(args.file)
    except (OSError, ValueError) as exc:
        print(f"Release secrets not configured: {exc}", file=sys.stderr)
        return 1
    print("All three release secret values passed local validation (values hidden).")
    if args.check_only:
        return 0
    subprocess.run(
        ["gh", "secret", "set", "-R", REPO, "--env", "release", "--env-file", str(args.file)],
        check=True,
    )
    print("Uploaded three secrets to the GitHub `release` environment.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
