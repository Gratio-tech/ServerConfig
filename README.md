# Server Auto-Deploy Script

Скрипты для быстрой базовой настройки VPS/VDS (Debian/Ubuntu/RHEL).

---

## Структура файлов

* `deploy.sh` — основной скрипт (поддерживает локальный и удаленный запуск).
* `setup_ssh.sh` — модуль настройки SSH (порт, ключи, запрет пароля/root, чистка `.d`).
* `setup_nginx.sh` — модуль настройки Nginx.
* `setup_firewall.sh` — модуль настройки Firewall.
* `configure_runner.py` — пост-настройка GitLab Runner и DNS для Docker.
* `custom-motd.sh` — шаблон приветствия SSH (MOTD).
* `utils.sh` — общие функции и валидация.
* `configs` — папка с конфигами:
* `cheatsheets` — папка с подсказками для [cheat](https://github.com/cheat/cheat)

---

## Основные возможности

* **Модульность**: Возможность пропустить базовую настройку и запустить только нужные этапы (Nginx, Firewall).
* **Remote Deploy**: Автоматическое копирование проекта и запуск на удаленном сервере одной командой.
* **Security**: Смена порта SSH, добавление ключей в `authorized_keys`, отключение входа по паролю и по root, удаление дроп-инов `/etc/ssh/*.d`, Fail2Ban, настройка Firewall (UFW/Firewalld) с поддержкой сокращений (`a`/`d`).
* **System**: Hostname, Timezone, IPv6 off, оптимизация `journald`, интерактивный Swap.
* **Software**: Установка Docker, Nginx, NVM, Certbot, GitLab Runner, подсказки с [cheat](https://github.com/cheat/cheat)
* **GitLab Runner**: Автонастройка docker-executor (`allowed_pull_policies`, `tls_verify = false`, проброс `docker.sock`) и DNS для Docker в `/etc/docker/daemon.json`.

---

## Инструкция по использованию

### 1. Удаленный запуск (с вашей машины)

Если у вас установлен Git Bash (Windows) или Linux/macOS, не нужно вручную копировать файлы. Запустите:

```bash
chmod +x deploy.sh
./deploy.sh -remote

```

Скрипт запросит IP, порт и пользователя, сам создаст временную папку на сервере, скопирует структуру и запустит установку.

### 2. Локальный запуск (на сервере)

Если файлы уже на сервере:

```bash
chmod +x deploy.sh
sudo ./deploy.sh

```

---

## Настройка конфигураций

### Firewall (`configs/firewall.conf`)

Формат: `действие|направление|порт/протокол`.
Поддерживаются сокращения: `allow` (`a`), `deny` (`d`).

```text
allow|in|80/tcp
a|in|443/tcp

```

### Nginx (`configs/nginx_base.conf`)

Используйте переменную `{{DOMAIN}}` в шаблоне. Скрипт автоматически заменит её на введенный вами домен.

### Подсказки cheat sheets
Скрипт позволяет добавить свои подсказки командам через (cheat)[https://github.com/cheat/cheat].

Чтобы добавить свои, кладите файлы в структуру:

```text
cheatsheets/
└── ru/
    ├── docker
    └── nginx
```

Файлы для `cheat` — plain-text без расширения. Имя файла совпадает с именем подсказки: `cheat nginx`

Для нового языка добавте каталог рядом с `ru`, например:

```text
cheatsheets/en/nginx
```

Затем добавьте код языка в `select_cheats_language()` в `deploy.sh`.

---

## SSH (`setup_ssh.sh`)

Модуль запускается из `deploy.sh` и спрашивает:

* новый порт SSH (по умолчанию `8777`);
* удалять ли дроп-ины `/etc/ssh/ssh_config.d` и `/etc/ssh/sshd_config.d` вместе с их `Include` в основных конфигах;
* добавить ли новый публичный ключ в `authorized_keys` (существующие ключи показываются с отпечатками и комментариями);
* отключать ли вход по паролю (`PasswordAuthentication no`, `PermitEmptyPasswords no`, `KbdInteractiveAuthentication no`); если ключей не найдено, потребуется отдельное подтверждение;
* запрещать ли вход root по ssh (`PermitRootLogin no`).

Перед изменениями конфиги копируются в `/etc/ssh/serverconfig-backup.*`, применяются только после проверки `sshd -t`, а при ошибке перезапуска восстанавливаются из копии. После успеха копия удаляется.

Если отказаться от удаления `.d`, в них останутся действующие директивы: `Port` в sshd складывается, поэтому при наличии своего порта в дроп-ине sshd будет слушать оба.

## GitLab Runner и DNS для Docker

Ставится из официального репозитория GitLab. После стандартной регистрации `configure_runner.py` смотрит executor в `/etc/gitlab-runner/config.toml` и, если это `docker`, дописывает в `[runners.docker]`:

* `allowed_pull_policies = ["always", "if-not-present"]`;
* `tls_verify = false`;
* `/var/run/docker.sock:/var/run/docker.sock` в `volumes`.

> `docker.sock` даёт заданиям GitLab Runner права root на этом хосте — используйте только на доверенных серверах.

Дополнительно в `/etc/docker/daemon.json` прописываются DNS основного интерфейса (плюс `8.8.8.8` и `1.1.1.1`) и `dns-opts` с таймаутами. Если контейнеры не резолвят имена — проверьте этот файл; напоминание выводится в MOTD.

## Возможные проблемы
При попытке запуска скрипта на хосте:
```bash
 -bash: ./deploy.sh: cannot execute: required file not found
```
Проверьте как сохранены переносы строк в файле (если правили скрипт на Windows машине, могли сохраниться в формате CRLF).

Для смены переносов строк на LF прямо на сервере запустите в папке куда копировали скрипт:
```bash
sed -i 's/\r$//' deploy.sh setup_ssh.sh setup_firewall.sh setup_nginx.sh utils.sh custom-motd.sh
```
