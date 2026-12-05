#!/usr/bin/env python3
"""Interactively prepare and optionally upload GitHub release environment secrets.

Run from the repository root: python3 scripts/setup_release_secrets.py
No key, password or encoded secret is printed to stdout.
"""

import base64
from getpass import getpass
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile

from configure_release_secrets import validate


ROOT = Path(__file__).resolve().parent.parent
SIGNING_DIR = Path.home() / ".local/share/kiyora/android-signing"
KEYSTORE = SIGNING_DIR / "release.p12"
PROPERTIES = SIGNING_DIR / "keystore.properties"
ENV_FILE = ROOT / "release-secrets.env"


def ask_telegram() -> str:
    print("\nTelegram API: https://my.telegram.org/apps")
    while True:
        raw_id = input("api_id (число): ").strip()
        if raw_id.isascii() and raw_id.isdecimal() and int(raw_id) > 0:
            api_id = int(raw_id)
            break
        print("Нужен положительный числовой api_id.")
    while True:
        api_hash = getpass("api_hash (32 hex-символа, скрытый ввод): ").strip()
        if re.fullmatch(r"[0-9a-fA-F]{32}", api_hash):
            break
        print("Нужны ровно 32 символа 0–9, a–f.")
    return json.dumps({"api_id": api_id, "api_hash": api_hash}, separators=(",", ":"))


def keytool(*args: str, password: str) -> bool:
    env = os.environ.copy()
    env["KIYORA_SETUP_STOREPASS"] = password
    try:
        result = subprocess.run(
            ["keytool", *args, "-storepass:env", "KIYORA_SETUP_STOREPASS"],
            env=env,
            capture_output=True,
            check=False,
        )
    except FileNotFoundError as exc:
        raise RuntimeError("Нужен установленный JDK с keytool") from exc
    return result.returncode == 0


def get_existing_key() -> tuple[str, str, str]:
    alias = input("Alias ключа [kiyora]: ").strip() or "kiyora"
    for _ in range(3):
        password = getpass("Пароль существующего release.p12: ")
        if keytool("-list", "-keystore", str(KEYSTORE), "-storetype", "PKCS12", "-alias", alias, password=password):
            key_password = getpass("Пароль самого ключа [Enter = тот же]: ") or password
            return alias, password, key_password
        print("Пароль либо alias неверны. Попробуй снова.")
    raise RuntimeError("Не удалось открыть существующий ключ. Он не был изменён.")


def create_key() -> tuple[str, str, str]:
    if KEYSTORE.exists():
        print("ВНИМАНИЕ: другой ключ подписи нарушит совместимость обновлений старых APK.")
        if input('Чтобы заменить ключ, введи слово "НОВЫЙ": ').strip() != "НОВЫЙ":
            raise RuntimeError("Замена ключа отменена; старый файл сохранён.")
    alias = "kiyora"
    while True:
        password = getpass("Придумай пароль ключа (от 6 ASCII-символов): ")
        if len(password) < 6 or not password.isascii() or any(c in "\r\n\\" for c in password):
            print("Пароль должен быть ASCII, не короче 6 символов, без обратного слеша.")
            continue
        if getpass("Повтори пароль: ") == password:
            break
        print("Пароли не совпали.")

    SIGNING_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(SIGNING_DIR, 0o700)
    with tempfile.TemporaryDirectory(prefix=".new-keystore-", dir=SIGNING_DIR) as tmp:
        draft = Path(tmp) / "release.p12"
        ok = keytool(
            "-genkeypair", "-keystore", str(draft), "-storetype", "PKCS12",
            "-alias", alias, "-keyalg", "RSA", "-keysize", "3072",
            "-validity", "10000", "-dname", "CN=Kiyora", "-noprompt",
            password=password,
        )
        if not ok or not draft.exists():
            raise RuntimeError("keytool не смог создать новый PKCS#12 ключ")
        os.chmod(draft, 0o600)
        if not keytool("-list", "-keystore", str(draft), "-storetype", "PKCS12", "-alias", alias, password=password):
            raise RuntimeError("Созданный ключ не прошёл проверку keytool")
        if KEYSTORE.exists():
            suffix = secrets.token_hex(5)
            backup = SIGNING_DIR / f"release.p12.backup-{suffix}"
            if PROPERTIES.exists():
                properties_backup = SIGNING_DIR / f"keystore.properties.backup-{suffix}"
                PROPERTIES.rename(properties_backup)
                print(f"Предыдущие параметры подписи сохранены: {properties_backup}")
            KEYSTORE.rename(backup)
            print(f"Предыдущий ключ сохранён: {backup}")
        draft.replace(KEYSTORE)
    return alias, password, password


def write_private(path: Path, contents: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor, draft_name = tempfile.mkstemp(prefix=".kiyora-secret-", dir=path.parent)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
            stream.write(contents)
        os.chmod(draft_name, 0o600)
        os.replace(draft_name, path)
    finally:
        if os.path.exists(draft_name):
            os.unlink(draft_name)


def main() -> int:
    print("Настройка production-секретов Kiyora. Секреты не выводятся в терминал.")
    telegram_json = ask_telegram()
    SIGNING_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(SIGNING_DIR, 0o700)
    if KEYSTORE.is_file():
        print(f"\nНайден Android keystore: {KEYSTORE}")
        mode = input("[1] Использовать его, [2] создать новый [1]: ").strip() or "1"
        if mode not in {"1", "2"}:
            raise ValueError("Выбери 1 или 2")
    else:
        print("\nAndroid keystore отсутствует: создаём новый.")
        mode = "2"
    alias, store_password, key_password = get_existing_key() if mode == "1" else create_key()
    os.chmod(KEYSTORE, 0o600)
    for value in (store_password, key_password):
        if not value or any(c in "\r\n\\" for c in value) or not value.isascii():
            raise ValueError("Для signing.properties нужны непустые ASCII-пароли без обратного слеша")
    if any(c in "\r\n=" for c in alias):
        raise ValueError("Некорректный alias ключа")

    props = (
        "storeFile=release.p12\n"
        f"storePassword={store_password}\n"
        f"keyAlias={alias}\n"
        f"keyPassword={key_password}\n"
        "storeType=PKCS12\n"
    )
    write_private(PROPERTIES, props)
    b64_key = base64.b64encode(KEYSTORE.read_bytes()).decode("ascii")
    b64_props = base64.b64encode(props.encode("utf-8")).decode("ascii")
    write_private(ENV_FILE, (
        f"KIYORA_TELEGRAM_CONFIG_JSON={telegram_json}\n"
        f"KIYORA_ANDROID_KEYSTORE_BASE64={b64_key}\n"
        f"KIYORA_ANDROID_SIGNING_PROPERTIES_BASE64={b64_props}\n"
    ))
    validate(ENV_FILE)
    print("\n✓ release-secrets.env заполнен и проверен (chmod 600).")
    print("✓ keystore.properties и release.p12 сохранены локально (chmod 600).")
    upload = input("Загрузить три секрета в GitHub Environment release? [Y/n]: ").strip().lower()
    if upload not in {"", "y", "yes", "д", "да"}:
        print("GitHub не изменён. Для загрузки: python3 scripts/configure_release_secrets.py")
        return 0
    subprocess.run([sys.executable, str(ROOT / "scripts/configure_release_secrets.py")], cwd=ROOT, check=True)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (KeyboardInterrupt, EOFError):
        print("\nНастройка отменена.", file=sys.stderr)
        raise SystemExit(130)
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as error:
        print(f"Ошибка: {error}", file=sys.stderr)
        raise SystemExit(1)
