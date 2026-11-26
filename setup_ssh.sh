#!/usr/bin/env bash
set -eu

SCRIPT_DIR=$(dirname "$(readlink -f "$0")")
source "$SCRIPT_DIR/utils.sh"

SSH_CONFIG="/etc/ssh/ssh_config"
SSHD_CONFIG="/etc/ssh/sshd_config"
SSH_SERV="ssh"
SSH_BACKUP=""
REMOVE_DROPINS=no
SSH_COMMITTED=no

# Задаём параметр глобально до Include/Match и удаляем его прежние значения
# в основном файле, включая Match. Остальные настройки не меняем.
set_sshd_option() {
    local key=$1 value=$2 tmp
    tmp=$(mktemp "${SSHD_CONFIG}.XXXXXX")
    awk -v key="$key" -v value="$value" '
        BEGIN { print key " " value }
        {
            line = tolower($0)
            if (line ~ "^[[:space:]]*#?[[:space:]]*" tolower(key) "([[:space:]=]|$)") next
            print
        }
    ' "$SSHD_CONFIG" > "$tmp"
    chmod --reference="$SSHD_CONFIG" "$tmp"
    chown --reference="$SSHD_CONFIG" "$tmp"
    mv "$tmp" "$SSHD_CONFIG"
}

remove_ssh_dropin_includes() {
    local conf=$1 tmp
    [ -f "$conf" ] || return 0
    tmp=$(mktemp "${conf}.XXXXXX")
    # В Include может быть несколько путей: остальные включения сохраняем.
    awk '
        {
            line = $0
            sub(/^[[:space:]]*/, "", line)
            if (tolower(line) !~ /^include[[:space:]=]/) { print; next }
            sub(/^[^[:space:]=]+[[:space:]=]*/, "", line)
            count = split(line, paths, /[[:space:]]+/)
            result = "Include"; kept = 0; removed = 0; comment = ""
            for (i = 1; i <= count; i++) {
                if (paths[i] ~ /^#/) {
                    for (; i <= count; i++) comment = comment " " paths[i]
                    break
                }
                path = paths[i]
                gsub(/["\047]/, "", path)
                if (path ~ /(^|\/)sshd?_config[.]d(\/|$)/) {
                    removed = 1
                } else {
                    result = result " " paths[i]; kept++
                }
            }
            if (!removed) print
            else if (kept) print result comment
        }
    ' "$conf" > "$tmp"
    chmod --reference="$conf" "$tmp"
    chown --reference="$conf" "$tmp"
    mv "$tmp" "$conf"
}

add_ssh_key() {
    local user entry uid gid home auth_keys auth_dir key_file public_key effective
    local client_ip client_port server_ip server_port
    read -r client_ip client_port server_ip server_port <<< "${SSH_CONNECTION:-127.0.0.1 0 127.0.0.1 22}"

    while true; do
        # Отказ пользователя (Ctrl-D) — не ошибка: выходим без изменений.
        if ! read -r -p "Для какого пользователя добавить ключ? [${SUDO_USER:-root}]: " user; then
            echo "Добавление ключа отменено."
            return 0
        fi
        user=${user:-${SUDO_USER:-root}}
        if entry=$(getent passwd "$user"); then
            break
        fi
        echo "Пользователь '$user' не найден."
    done
    IFS=: read -r user _ uid gid _ home _ <<< "$entry"

    # Учитываем нестандартный AuthorizedKeysFile и Match выбранного пользователя.
    effective=$("$SSHD_BIN" -T -C "user=$user,host=$(hostname),addr=$client_ip,laddr=$server_ip,lport=$NEW_SSH_PORT")
    auth_keys=$(printf '%s\n' "$effective" | awk '$1 == "authorizedkeysfile" { print $2; exit }')
    if [ -z "$auth_keys" ] || [ "$auth_keys" = "none" ]; then
        echo "Ошибка: AuthorizedKeysFile для '$user' отключён. Ключ не добавлен."
        return 1
    fi
    auth_keys=${auth_keys//%h/$home}
    auth_keys=${auth_keys//%u/$user}
    auth_keys=${auth_keys//%U/$uid}
    auth_keys=${auth_keys//%%/%}
    case "$auth_keys" in
        /*) ;;
        *) auth_keys="$home/$auth_keys" ;;
    esac
    auth_dir=$(dirname "$auth_keys")

    echo "Существующие SSH-ключи пользователя $user ($auth_keys; отпечатки и комментарии):"
    if [ -s "$auth_keys" ]; then
        ssh-keygen -lf "$auth_keys" || echo "Не удалось прочитать некоторые ключи."
    else
        echo "Ключей пока нет."
    fi

    key_file=$(mktemp)
    while true; do
        if ! read -r -p "Вставьте новый публичный SSH-ключ одной строкой: " public_key; then
            rm -f "$key_file"
            echo "Добавление ключа отменено."
            return 0
        fi
        printf '%s\n' "$public_key" > "$key_file"
        if [ -n "$public_key" ] && ssh-keygen -lf "$key_file" >/dev/null 2>&1; then
            break
        fi
        echo "Ошибка: некорректный публичный SSH-ключ."
    done
    rm -f "$key_file"

    if [ "$auth_dir" = "$home/.ssh" ]; then
        install -d -m 0700 -o "$uid" -g "$gid" "$auth_dir"
    elif [ ! -d "$auth_dir" ]; then
        install -d -m 0755 "$auth_dir"
    fi
    touch "$auth_keys"
    if ! grep -qxF -- "$public_key" "$auth_keys"; then
        # Отдельный перенос защищает от склеивания с последним ключом без LF.
        printf '\n%s\n' "$public_key" >> "$auth_keys"
    fi
    chown "$uid:$gid" "$auth_keys"
    chmod 0600 "$auth_keys"
    set_sshd_option PubkeyAuthentication yes
    echo "Ключ добавлен для $user."
}

restart_ssh_service() {
    local socket=""
    if systemctl is-active --quiet ssh.socket; then
        socket=ssh.socket
    elif systemctl is-active --quiet sshd.socket; then
        socket=sshd.socket
    fi
    # На Ubuntu с sshd-socket-generator это также обновляет ListenStream.
    systemctl daemon-reload || return 1
    if [ -n "$socket" ]; then
        # ssh.socket объявлен с Conflicts=ssh.service: одновременный рестарт двух
        # юнитов ломает транзакцию systemd, поэтому трогаем только активный сокет.
        systemctl restart "$socket" || return 1
        # Старые socket units и ручные overrides могут игнорировать Port.
        if ! systemctl show --property=Listen --value "$socket" | awk -v port="$NEW_SSH_PORT" '
            { for (i = 1; i <= NF; i++) if ($i ~ "(^|:)" port "$") found = 1 }
            END { exit !found }
        '; then
            echo "Ошибка: $socket не подхватил порт $NEW_SSH_PORT. Проверьте его ListenStream/генератор."
            return 1
        fi
    else
        systemctl restart "${SSH_SERV}.service" || return 1
    fi
}

restore_ssh_config() {
    local name
    for name in ssh_config sshd_config; do
        if [ -e "$SSH_BACKUP/$name" ]; then
            cp -a "$SSH_BACKUP/$name" "/etc/ssh/$name"
        fi
    done
    if [ "$REMOVE_DROPINS" = yes ]; then
        for name in ssh_config.d sshd_config.d; do
            rm -rf -- "/etc/ssh/$name"
            if [ -e "$SSH_BACKUP/$name" ] || [ -L "$SSH_BACKUP/$name" ]; then
                cp -a "$SSH_BACKUP/$name" "/etc/ssh/$name"
            fi
        done
    fi
}

rollback_ssh_on_exit() {
    local status=$?
    trap - EXIT
    if [ -n "$SSH_BACKUP" ] && [ "$SSH_COMMITTED" != yes ]; then
        echo "Изменения SSH не применены: восстанавливаю конфигурацию из $SSH_BACKUP."
        restore_ssh_config
    fi
    exit "$status"
}

# Есть ли хотя бы один непустой authorized_keys у локальных пользователей.
has_any_authorized_key() {
    local entry user home file
    while IFS=: read -r user _ _ _ _ home _; do
        if [ -z "$home" ] || [ ! -d "$home" ]; then
            continue
        fi
        for file in "$home/.ssh/authorized_keys" "$home/.ssh/authorized_keys2"; do
            if [ -s "$file" ]; then
                return 0
            fi
        done
    done < <(getent passwd)
    return 1
}

setup_ssh() {
    local input_port name old_port disable_password=no disable_root=no
    if [ "$EUID" -ne 0 ]; then
        echo "Требуются права root"
        return 1
    fi
    SSHD_BIN=$(command -v sshd || echo /usr/sbin/sshd)
    if [ ! -x "$SSHD_BIN" ] || [ ! -f "$SSHD_CONFIG" ]; then
        echo "Ошибка: OpenSSH server не установлен."
        return 1
    fi
    if systemctl list-unit-files ssh.service 2>/dev/null | grep -q '^ssh.service'; then
        SSH_SERV="ssh"
    elif systemctl list-unit-files sshd.service 2>/dev/null | grep -q '^sshd.service'; then
        SSH_SERV="sshd"
    fi
    "$SSHD_BIN" -t
    old_port=$(get_current_ssh_port)

    echo "----- Настройка SSH -----"
    while true; do
        read -r -p "Введите новый порт SSH [1-65535, default: 8777]: " input_port
        input_port=${input_port:-8777}
        if validate_range "$input_port" 1 65535; then
            NEW_SSH_PORT=$((10#$input_port))
            break
        fi
        echo "Ошибка: введите число от 1 до 65535."
    done

    SSH_BACKUP=$(mktemp -d /etc/ssh/serverconfig-backup.XXXXXX)
    chmod 0700 "$SSH_BACKUP"
    for name in ssh_config sshd_config ssh_config.d sshd_config.d; do
        if [ -e "/etc/ssh/$name" ] || [ -L "/etc/ssh/$name" ]; then
            cp -a "/etc/ssh/$name" "$SSH_BACKUP/$name"
        fi
    done
    trap rollback_ssh_on_exit EXIT
    echo "Резервная копия конфигурации: $SSH_BACKUP"

    echo "При удалении .d их настройки перестанут действовать; копии останутся в резервной папке."
    if ask_yn "Удалить папки .d из настроек SSH и SSHD?" "n"; then
        REMOVE_DROPINS=yes
        remove_ssh_dropin_includes "$SSH_CONFIG"
        remove_ssh_dropin_includes "$SSHD_CONFIG"
        rm -rf -- /etc/ssh/ssh_config.d /etc/ssh/sshd_config.d
    fi

    set_sshd_option Port "$NEW_SSH_PORT"
    set_sshd_option MaxAuthTries 3
    set_sshd_option ClientAliveInterval 40
    set_sshd_option ClientAliveCountMax 5

    if ask_yn "Добавить новый SSH-ключ в authorized_keys?" "n"; then
        # Отказ от ввода ключа обрабатывается внутри (return 0),
        # сюда приходит только реальная ошибка.
        if ! add_ssh_key; then
            echo "Ошибка добавления ключа: настройки SSH не применены."
            return 1
        fi
    fi
    if ask_yn "Отключить вход по паролю?" "n"; then
        # Без ключей отключение пароля отрезает доступ: спрашиваем отдельно.
        if ! has_any_authorized_key &&
            ! ask_yn "Ключей не найдено: после отключения пароля можно потерять доступ. Продолжить?" "n"; then
            echo "Отключение входа по паролю пропущено."
        else
            disable_password=yes
            set_sshd_option PasswordAuthentication no
            set_sshd_option PermitEmptyPasswords no
            set_sshd_option KbdInteractiveAuthentication no
            # Убираем старый алиас, в том числе из Match в основном файле.
            sed -i '/^[[:space:]]*ChallengeResponseAuthentication[[:space:]=]/Id' "$SSHD_CONFIG"
        fi
    fi
    if ask_yn "Запретить вход root по ssh?" "n"; then
        disable_root=yes
        set_sshd_option PermitRootLogin no
    fi

    if [ "$disable_password" = yes ] || [ "$disable_root" = yes ]; then
        echo "ВНИМАНИЕ: убедитесь, что проверен вход по ключу; при запрете root нужен другой пользователь с sudo."
    fi
    if [ "$REMOVE_DROPINS" = no ]; then
        echo "Папки .d сохранены: их блоки Match могут задавать индивидуальные исключения."
        echo "ВНИМАНИЕ: если в .d задан свой Port, sshd будет слушать ОБА порта,"
        echo "          а файрвол и fail2ban откроют только $NEW_SSH_PORT."
        echo "          Проверьте: sshd -T | grep '^port'"
    fi
    echo "Не закрывайте текущую сессию до проверки нового подключения и доступа к порту $NEW_SSH_PORT в файрволе."

    if ! "$SSHD_BIN" -t || { [ -f "$SSH_CONFIG" ] && ! ssh -G -F "$SSH_CONFIG" localhost >/dev/null; }; then
        echo "Ошибка проверки SSH. Перезапуск отменён."
        return 1
    fi
    if ! "$SSHD_BIN" -T | awk -v port="$NEW_SSH_PORT" '
        $1 == "listenaddress" && $2 ~ ":" port "$" { found = 1 }
        END { exit !found }
    '; then
        echo "Ошибка: ListenAddress не позволяет слушать выбранный порт $NEW_SSH_PORT."
        return 1
    fi
    if ! restart_ssh_service; then
        echo "Ошибка перезапуска SSH: восстанавливаю конфигурацию."
        # Восстанавливаем один раз: SSH_COMMITTED=yes не даст EXIT-ловушке
        # повторить восстановление и вывести то же сообщение ещё раз.
        restore_ssh_config
        SSH_COMMITTED=yes
        NEW_SSH_PORT=$old_port
        restart_ssh_service || true
        return 1
    fi
    SSH_COMMITTED=yes
    # Настройки применены и проверены: временная копия больше не нужна.
    rm -rf -- "$SSH_BACKUP"
    SSH_BACKUP=""
    echo "SSH настроен, порт $NEW_SSH_PORT."
}

setup_ssh
