#!/usr/bin/env python3
"""Правка конфигов после стандартной регистрации GitLab Runner."""

import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile


SOCKET_VOLUME = "/var/run/docker.sock:/var/run/docker.sock"
PULL_POLICIES = ["always", "if-not-present"]
DOCKER_KEYS = ("allowed_pull_policies", "tls_verify", "volumes")
HEADER_RE = re.compile(r"^[ \t]*\[\[?([^\]\n]+)\]\]?[ \t]*(?:#.*)?$")
KEY_RE = re.compile(r"^([ \t]*)([A-Za-z0-9_-]+)[ \t]*=[ \t]*(.*)$")


# ------------------------------- запись файлов -------------------------------

def backup_path(path):
    path = Path(path)
    return path.with_name(path.name + ".serverconfig.bak")


def write_config(path, content, default_mode=0o600, validate=None):
    """Атомарная запись с сохранением прав и резервной копией исходного файла."""
    path = Path(path)
    if path.exists() and path.read_text(encoding="utf-8") == content:
        return False
    path.parent.mkdir(parents=True, exist_ok=True)
    original = path.stat() if path.exists() else None
    fd, temporary = tempfile.mkstemp(prefix=path.name + ".", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as stream:
            os.fchmod(stream.fileno(), stat.S_IMODE(original.st_mode) if original else default_mode)
            if original:
                os.fchown(stream.fileno(), original.st_uid, original.st_gid)
            stream.write(content)
        if validate:
            validate(temporary)
        if original:
            backup = backup_path(path)
            shutil.copy2(path, backup)
            os.chown(backup, original.st_uid, original.st_gid)
            print("Резервная копия: {}".format(backup))
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
    return True


def drop_backup(path):
    """Резервная копия нужна только до успешного применения: потом удаляем."""
    backup = backup_path(path)
    if backup.exists():
        backup.unlink()
        print("Временная копия удалена: {}".format(backup))


def restore_previous(path, existed):
    path = Path(path)
    backup = backup_path(path)
    if existed and backup.exists():
        os.replace(backup, path)
    elif not existed and path.exists():
        path.unlink()


def restart_service(name, config_path, existed):
    """Перезапуск службы с откатом конфига, если она не поднялась."""
    systemctl = shutil.which("systemctl")
    if not systemctl:
        print("systemctl не найден: конфиг применится при следующем запуске {}.".format(name))
        drop_backup(config_path)
        return
    active = subprocess.run([systemctl, "is-active", "--quiet", name], check=False)
    if active.returncode != 0:
        print("Служба {} не запущена: конфиг применится при следующем запуске.".format(name))
        drop_backup(config_path)
        return
    try:
        subprocess.run([systemctl, "restart", name], check=True)
    except subprocess.CalledProcessError:
        restore_previous(config_path, existed)
        subprocess.run([systemctl, "restart", name], check=False)
        raise RuntimeError("Не удалось перезапустить {}; предыдущий конфиг восстановлен".format(name))
    print("Служба {} перезапущена.".format(name))
    drop_backup(config_path)


# ------------------------------ разбор config.toml ---------------------------

def parse_headers(lines):
    headers = []
    for index, line in enumerate(lines):
        match = HEADER_RE.match(line)
        if match:
            headers.append((match.group(1).strip(), index))
    return headers


def runner_block(lines):
    """Границы последнего [[runners]] блока: (start, end) по индексам строк."""
    headers = parse_headers(lines)
    positions = [index for index, (name, _) in enumerate(headers) if name == "runners"]
    if not positions:
        return None
    position = positions[-1]
    start = headers[position][1]
    end = len(lines)
    for name, index in headers[position + 1:]:
        if name == "runners" or not name.startswith("runners."):
            end = index
            break
    return start, end


def read_value(lines, index):
    """Значение ключа, включая многострочный массив."""
    match = KEY_RE.match(lines[index])
    value = match.group(3).strip()
    last = index
    while value.count("[") > value.count("]") and last + 1 < len(lines):
        last += 1
        value += " " + lines[last].strip()
    if value.startswith("[") and "]" in value:
        value = value[:value.rindex("]") + 1]
    return value, last


def find_key(lines, start, end, key):
    for index in range(start, end):
        match = KEY_RE.match(lines[index])
        if match and match.group(2) == key:
            return read_value(lines, index)[0]
    return None


def unquote(item):
    if len(item) >= 2 and item[0] == item[-1] and item[0] in "\"'":
        return item[1:-1]
    return item


def parse_array(value):
    text = value.strip()
    if not (text.startswith("[") and text.endswith("]")):
        return None
    items, current, quote = [], [], None
    for char in text[1:-1]:
        if quote:
            current.append(char)
            if char == quote:
                quote = None
        elif char in "\"'":
            quote = char
            current.append(char)
        elif char == ",":
            items.append("".join(current).strip())
            current = []
        else:
            current.append(char)
    tail = "".join(current).strip()
    if tail:
        items.append(tail)
    return [item for item in items if item]


def find_docker_table(lines, start, end):
    for name, index in parse_headers(lines):
        if start < index < end and name == "runners.docker":
            return index
    return None


def rewrite_docker_table(lines, start, end):
    """Правит [runners.docker] последнего раннера, добавляя секцию при необходимости."""
    docker_index = find_docker_table(lines, start, end)
    if docker_index is None:
        lines[end:end] = ["  [runners.docker]"]
        start, end = runner_block(lines)
        docker_index = find_docker_table(lines, start, end)

    body_start = docker_index + 1
    body_end = next(
        (index for name, index in parse_headers(lines) if docker_index < index < end),
        end,
    )
    body = lines[body_start:body_end]

    entries = {}
    index = 0
    while index < len(body):
        match = KEY_RE.match(body[index])
        if match:
            value, last = read_value(body, index)
            entries[match.group(2)] = value
            index = last + 1
        else:
            index += 1

    volumes_value = entries.get("volumes")
    items = [] if volumes_value is None else parse_array(volumes_value)
    if items is None:
        raise ValueError("runners.docker.volumes должен быть массивом")
    if SOCKET_VOLUME not in [unquote(item) for item in items]:
        items.append(json.dumps(SOCKET_VOLUME))

    values = {
        "allowed_pull_policies": "[{}]".format(
            ", ".join(json.dumps(item) for item in PULL_POLICIES)
        ),
        "tls_verify": "false",
        "volumes": "[{}]".format(", ".join(items)),
    }

    new_body = []
    index = 0
    while index < len(body):
        match = KEY_RE.match(body[index])
        if match and match.group(2) in values:
            key = match.group(2)
            new_body.append("{}{} = {}".format(match.group(1), key, values.pop(key)))
            index = read_value(body, index)[1] + 1
            continue
        new_body.append(body[index])
        index += 1
    for key in DOCKER_KEYS:
        if key in values:
            new_body.append("  {} = {}".format(key, values.pop(key)))

    lines[body_start:body_end] = new_body


def configure_runners(path):
    path = Path(path)
    lines = path.read_text(encoding="utf-8").splitlines()

    block = runner_block(lines)
    if block is None:
        raise ValueError("В {} нет зарегистрированных runners".format(path))
    start, end = block

    executor = unquote(find_key(lines, start, end, "executor") or "")
    if executor != "docker":
        print("Выбран executor '{}': настройки runners.docker не менялись.".format(executor or "не задан"))
        return

    name = unquote(find_key(lines, start, end, "name") or "")
    rewrite_docker_table(lines, start, end)

    content = "\n".join(lines) + "\n"
    if not write_config(path, content, default_mode=0o600):
        print("Конфиг {} уже содержит нужные настройки.".format(path))
        drop_backup(path)
        return
    print("Раннер{}: добавлены allowed_pull_policies, tls_verify = false и docker.sock.".format(
        " '{}'".format(name) if name else ""
    ))
    print("ВНИМАНИЕ: смонтированный docker.sock даёт заданиям права root на этом хосте.")
    restart_service("gitlab-runner", path, existed=True)


# ---------------------------------- Docker DNS -------------------------------

def docker_dns_addresses(host_dns):
    addresses = []
    for value in list(host_dns) + ["8.8.8.8", "1.1.1.1"]:
        try:
            address = ipaddress.ip_address(value)
        except ValueError:
            continue
        # Локальный stub хоста и scoped/link-local IPv6 недоступны как DNS
        # по этому же адресу в сетевом namespace контейнера.
        if address.is_loopback or address.is_unspecified or address.is_multicast:
            continue
        if address.version == 6 and (address.is_link_local or "%" in value):
            continue
        value = str(address)
        if value not in addresses:
            addresses.append(value)
    return addresses


def configure_dns(path, host_dns):
    path = Path(path)
    existed = path.exists()
    document = json.loads(path.read_text(encoding="utf-8")) if existed else {}
    if not isinstance(document, dict):
        raise ValueError("{} должен содержать JSON-объект".format(path))
    document["dns"] = docker_dns_addresses(host_dns)
    document["dns-opts"] = ["timeout:3", "attempts:2"]
    content = json.dumps(document, indent=2, ensure_ascii=False) + "\n"

    dockerd = shutil.which("dockerd")

    def validate(temporary):
        if not dockerd:
            return
        try:
            subprocess.run(
                [dockerd, "--validate", "--config-file", temporary],
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        except subprocess.CalledProcessError:
            # Старые версии dockerd не знают --validate: пишем без проверки.
            print("Предупреждение: dockerd --validate не принял конфиг, записываю без проверки.", file=sys.stderr)
        except OSError as error:
            print("Предупреждение: не удалось запустить dockerd --validate: {}".format(error), file=sys.stderr)

    changed = write_config(path, content, default_mode=0o644, validate=validate)
    print("DNS Docker: {}".format(", ".join(document["dns"])))
    if not changed or not dockerd:
        drop_backup(path)
        return
    restart_service("docker", path, existed)


def main():
    if len(sys.argv) < 3 or sys.argv[1] not in ("runners", "dns"):
        raise ValueError("Использование: configure_runner.py runners|dns ПУТЬ [DNS ...]")
    if sys.argv[1] == "runners":
        configure_runners(sys.argv[2])
    else:
        configure_dns(sys.argv[2], sys.argv[3:])


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        print("Ошибка настройки GitLab Runner/Docker: {}".format(error), file=sys.stderr)
        sys.exit(1)
