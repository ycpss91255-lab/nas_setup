#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
場域主機的本機帳號,--role 決定種類:
  admin   管理帳號:sudo(和實驗室管理帳號相同的群組),SSH 只能用自己的專用 key
  deploy  正式部署帳號:沒有 sudo、不在 docker 群組,用 rootless docker,開機自動啟動(linger),SSH 只能用 key
兩種的 SSH 都不限來源網段。帳號名稱用 --user 指定,不能和既有的本機帳號或目錄帳號同名。

用法(在目標機器上,用 root 執行):
  sudo bash field-account.sh add    --role ROLE --user NAME [--pubkey FILE] [--uid N] [--password-file FILE] [--dry-run]
  sudo bash field-account.sh check  --role ROLE --user NAME [--pubkey FILE]
  sudo bash field-account.sh remove --role ROLE --user NAME [--dry-run]

用法(在管理用電腦上,可以一次多台,同時執行):
  bash field-account.sh add|check|remove --host HOST [--host HOST ...] --sudo-pw-file FILE [--login USER] --role ROLE --user NAME ...

  --role ROLE           admin 或 deploy
  --user NAME           帳號名稱
  --pubkey FILE         公鑰檔;add 會讓 authorized_keys 和它完全一樣(舊的 key 不留)。admin 一定要給
  --password-file FILE  只給 admin:sudo 與主控台登入用的密碼檔(600)
  --uid N               UID 與 GID(5000 以上);預設用 5000 以上第一個沒被用的編號
  --dry-run             只顯示會做什麼,不修改
  --host HOST           目標機器(IP 或 ssh 設定名稱),可以給多次
  --login USER          登入目標機器用的管理帳號,預設照 ssh 設定
  --sudo-pw-file FILE   登入帳號的 sudo 密碼檔(600);只有一台時可以不給,在終端機輸入

密碼:admin 沒給 --password-file 時在終端機上用 passwd 輸入;deploy 只能在終端機輸入(給了 --pubkey 就不問)。
deploy 要先裝好 rootless docker(上線步驟 rootless)。
remove 會終止這個帳號的程式與容器、刪除帳號與家目錄、拿掉它的 sshd 設定;只處理這支腳本建立的同一種帳號。
TXT
    exit "${1:-1}"
}

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
eval "$(sed '/^cmd="\${1:-}"/,$d; /^usage() {$/,/^}$/d' "$(dirname "$SELF")/admin-account.sh")"

ROLE=""; MARK=""
USER_NAME=""; PUBKEY=""; PWFILE=""; SUDO_PWFILE=""; LOGIN=""; WANT_UID=""; DRY=0; HOSTS=()
OUTSIDE=(192.0.2.1 198.51.100.1 203.0.113.1)

secret_file() {
    [ -r "$1" ] || die "讀不到密碼檔:$1"
    case "$(stat -c %a "$1")" in 600|400) ;; *) die "密碼檔的權限要是 600(chmod 600 $1)" ;; esac
}

parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --role)          ROLE="${2:?}"; shift 2 ;;
            --user)          USER_NAME="${2:?}"; shift 2 ;;
            --pubkey)        PUBKEY="${2:?}"; shift 2 ;;
            --password-file) PWFILE="${2:?}"; shift 2 ;;
            --uid)           WANT_UID="${2:?}"; shift 2 ;;
            --dry-run)       DRY=1; shift ;;
            --host)          HOSTS+=("${2:?}"); shift 2 ;;
            --login)         LOGIN="${2:?}"; shift 2 ;;
            --sudo-pw-file)  SUDO_PWFILE="${2:?}"; shift 2 ;;
            -h|--help)       usage 0 ;;
            *)               die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    case "$ROLE" in admin|deploy) MARK="lab-field-$ROLE" ;; *) die "--role 要是 admin 或 deploy" ;; esac
    [ "$ROLE" = admin ] || [ -z "$PWFILE" ] || die "deploy 帳號的密碼只能在終端機輸入,不收 --password-file"
    [[ "$USER_NAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "--user 不合規則:${USER_NAME:-<空白>}"
    if [ -n "$WANT_UID" ]; then
        [[ "$WANT_UID" =~ ^[0-9]+$ ]] && [ "$WANT_UID" -ge "$UID_START" ] && [ "$WANT_UID" -lt 60000 ] \
            || die "--uid 要介於 ${UID_START} 和 59999 之間"
    fi
    if [ "$ACTION" = add ] && [ "$ROLE" = admin ]; then
        [ -r "$PUBKEY" ] || die "讀不到公鑰檔:${PUBKEY:-<空白>}"
    fi
    if [ -n "$PUBKEY" ]; then
        [ -r "$PUBKEY" ] && key_lines >/dev/null && ssh-keygen -l -f "$PUBKEY" >/dev/null 2>&1 || die "$PUBKEY 不是 SSH 公鑰"
    fi
    [ -z "$PWFILE" ] || secret_file "$PWFILE"
    [ -z "$SUDO_PWFILE" ] || secret_file "$SUDO_PWFILE"
    DROPIN="$DROPIN_DIR/60-field-account-${USER_NAME}.conf"
}

local_line() { awk -F: -v u="$USER_NAME" '$1==u' /etc/passwd; }
ours() { [ "$(local_line | cut -d: -f5)" = "$MARK" ]; }

refuse_others() {
    if [ -n "$(local_line)" ]; then
        ours || die "${USER_NAME} 是既有的帳號,不是這支腳本建立的場域 ${ROLE} 帳號,不動它"
    else
        ! getent passwd "$USER_NAME" >/dev/null || die "${USER_NAME} 是目錄帳號,換一個名稱"
        ! getent group "$USER_NAME" >/dev/null || die "已經有名為 ${USER_NAME} 的群組,換一個名稱"
    fi
}

dropin_text() {
    echo "Match User ${USER_NAME}"
    cat <<TXT
    AuthenticationMethods publickey
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    AuthorizedKeysFile .ssh/authorized_keys
    AuthorizedKeysCommand none
TXT
}

want_groups() {
    [ "$ROLE" = admin ] || return 0
    if getent group docker >/dev/null; then echo sudo,docker; else echo sudo; fi
}

sshd_problem() {
    local a out l grps=()
    IFS=, read -ra grps <<< "$(want_groups)"
    grps+=("$USER_NAME")
    for a in "${OUTSIDE[@]}" 10.0.0.1; do
        out="$(eff "$USER_NAME" "$a")"
        grep -qx 'authenticationmethods publickey' <<< "$out" || { echo "沒有限制只能用 key"; return 1; }
        grep -qx 'passwordauthentication no' <<< "$out" || { echo "還接受密碼"; return 1; }
        grep -qx 'authorizedkeysfile .ssh/authorized_keys' <<< "$out" || { echo "AuthorizedKeysFile 不是只有 .ssh/authorized_keys"; return 1; }
        l="$(vals denyusers "$out")"
        ! any_user "$l" "$USER_NAME" "$a" || { echo "從 ${a} 登入會被 DenyUsers 擋掉"; return 1; }
        l="$(vals denygroups "$out")"
        ! any_group "$l" "${grps[@]}" || { echo "從 ${a} 登入會被 DenyGroups 擋掉"; return 1; }
        l="$(vals allowusers "$out")"
        [ -z "$l" ] || any_user "$l" "$USER_NAME" "$a" || { echo "AllowUsers 沒有包含 ${USER_NAME}"; return 1; }
        l="$(vals allowgroups "$out")"
        [ -z "$l" ] || any_group "$l" "${grps[@]}" || { echo "AllowGroups 沒有包含 ${USER_NAME} 的群組"; return 1; }
    done
}

reload_ssh() {
    if systemctl is-active --quiet ssh.socket && ! systemctl is-active --quiet ssh && ! systemctl is-active --quiet sshd; then
        log "ssh.socket 等待連線,不用重新載入"
        return 0
    fi
    systemctl reload ssh 2>/dev/null || systemctl reload sshd
}

write_field_dropin() {
    local prev="" why
    if [ -e "$DROPIN" ]; then prev="$(mktemp)"; cat "$DROPIN" > "$prev"; fi
    log "寫入 $DROPIN"
    dropin_text > "$DROPIN"; chmod 0644 "$DROPIN"
    if ! "$SSHD" -t 2>&1; then why="sshd -t 檢查失敗"
    elif ! why="$(sshd_problem)"; then :
    elif [ "$(eff onboard-probe "${OUTSIDE[0]}")" != "$1" ]; then why="其他帳號的 sshd 設定改變了"
    else why=""; fi
    if [ -n "$why" ]; then
        if [ -n "$prev" ]; then cat "$prev" > "$DROPIN"; rm -f "$prev"; else rm -f "$DROPIN"; fi
        die "${why};已還原 ${DROPIN},沒有建立或修改帳號"
    fi
    [ -z "$prev" ] || rm -f "$prev"
    reload_ssh || die "sshd 重新載入失敗"
}

password_status() { passwd -S "$USER_NAME" 2>/dev/null | awk '{print $2}'; }

rootless_script() {
    local c
    for c in "$(command -v dockerd-rootless.sh 2>/dev/null || true)" /usr/share/docker.io/contrib/dockerd-rootless.sh; do
        [ -z "$c" ] || [ ! -x "$c" ] || { echo "$c"; return 0; }
    done
    return 1
}

unit_text() {
    cat <<TXT
[Unit]
Description=Docker Application Container Engine (Rootless)

[Service]
Environment=PATH=$(dirname "$1"):/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=$1
ExecReload=/bin/kill -s HUP \$MAINPID
TimeoutSec=0
RestartSec=2
Restart=always
LimitNOFILE=infinity
LimitNPROC=infinity
LimitCORE=infinity
TasksMax=infinity
Delegate=yes
Type=notify
NotifyAccess=all
KillMode=mixed

[Install]
WantedBy=default.target
TXT
}

as_user() {
    local uid home
    uid="$(id -u "$USER_NAME")"; home="$(local_line | cut -d: -f6)"
    (cd / && runuser -u "$USER_NAME" -- env HOME="$home" XDG_RUNTIME_DIR="/run/user/$uid" "$@")
}

user_unit() { timeout -k 3 120 systemctl --user -M "${USER_NAME}@" "$@"; }

put_keys() {
    key_lines | as_user sh -c 'umask 077; mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh" && rm -f "$HOME/.ssh/authorized_keys" && cat > "$HOME/.ssh/authorized_keys"'
}

setup_rootless() {
    local uid
    uid="$(id -u "$USER_NAME")"
    grep -q "^${USER_NAME}:" /etc/subuid && grep -q "^${USER_NAME}:" /etc/subgid \
        || die "/etc/subuid、/etc/subgid 沒有 ${USER_NAME} 的範圍,rootless docker 不能用"
    unit_text "$1" | as_user sh -c 'umask 077; d="$HOME/.config/systemd/user"; mkdir -p "$d/default.target.wants" && rm -f "$d/docker.service" && cat > "$d/docker.service" && ln -sfn ../docker.service "$d/default.target.wants/docker.service"' \
        || die "寫入 rootless docker 的 user unit 失敗"
    as_user docker context inspect rootless >/dev/null 2>&1 \
        || as_user docker context create rootless --docker "host=unix:///run/user/$uid/docker.sock" >/dev/null \
        || die "建立 docker context 失敗"
    as_user docker context use rootless >/dev/null || die "切換 docker context 失敗"
    loginctl enable-linger "$USER_NAME" || die "開 linger 失敗"
    timeout -k 3 120 systemctl start "user@${uid}.service" && user_unit daemon-reload && user_unit start docker.service \
        || die "rootless docker 沒有啟動;看 journalctl _UID=${uid},修好後重跑 add"
}

do_add() {
    [ "$ROLE" = admin ] || [[ "$USER_NAME" != @(admin|wheel) ]] || die "部署帳號不能叫 ${USER_NAME}:同名群組會被 sudo 規則給權限,換一個名稱"
    refuse_others
    grep -Eiq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SSHD_CONFIG" \
        || die "$SSHD_CONFIG 沒有 Include /etc/ssh/sshd_config.d/*.conf,drop-in 不會生效;先補上 Include 再執行"
    local groups uid="" before home line sh=""
    groups="$(want_groups)"
    if [ -z "$(local_line)" ]; then
        [ ! -e "/home/$USER_NAME" ] || die "/home/${USER_NAME} 已經存在,不沿用裡面的檔案;移走後再執行"
    elif [ "$ROLE" = deploy ]; then
        local g; g="$(id -nG "$USER_NAME" | tr ' ' '\n' | grep -xE 'sudo|admin|wheel|docker' | paste -sd, || true)"
        [ -z "$g" ] || die "${USER_NAME} 在 ${g} 群組,部署帳號不能有;用 gpasswd -d 拿掉後再執行"
    fi
    if [ "$ROLE" = admin ]; then getent group sudo >/dev/null || die "沒有 sudo 群組"
    else
        sh="$(rootless_script)" && command -v docker >/dev/null || die "這台沒有 rootless docker,先執行上線步驟 engine 與 rootless"
    fi
    if [ -z "$(local_line)" ]; then uid="$(pick_uid)"; log "建立 ${USER_NAME}(${ROLE},UID/GID ${uid}${groups:+,群組 ${groups}})"
    else log "${USER_NAME} 已存在,確認設定"; fi
    if [ "$DRY" -eq 1 ]; then
        [ -z "$PUBKEY" ] || echo "  (dry-run) authorized_keys 換成 $(key_lines | wc -l) 把 key"
        echo "  (dry-run) 寫入 $DROPIN:"; dropin_text | sed 's/^/    /'
        return 0
    fi
    "$SSHD" -t || die "目前的 sshd 設定就有錯,先修好再執行"
    before="$(eff onboard-probe "${OUTSIDE[0]}")"
    write_field_dropin "$before"
    if [ -n "$uid" ]; then
        groupadd -g "$uid" "$USER_NAME"
        useradd -m -c "$MARK" -u "$uid" -g "$uid" -s /bin/bash ${groups:+-G "$groups"} "$USER_NAME"
    elif [ -n "$groups" ]; then
        usermod -aG "$groups" "$USER_NAME"
    fi
    home="$(local_line | cut -d: -f6)"
    [ -z "$PUBKEY" ] || put_keys || die "寫入 authorized_keys 失敗"
    if [ -n "$PWFILE" ]; then
        line="$(head -n1 "$PWFILE")"
        [ -n "$line" ] || die "密碼檔是空的"
        printf '%s:%s\n' "$USER_NAME" "$line" | chpasswd || die "設定密碼失敗"
    elif [ "$(password_status)" != P ] && { [ "$ROLE" = admin ] || [ ! -s "$home/.ssh/authorized_keys" ]; }; then
        if [ -t 0 ]; then log "設定 ${USER_NAME} 的密碼(SSH 不接受密碼)"; passwd "$USER_NAME"
        else warn "${USER_NAME} 還沒有密碼:在這台執行 sudo passwd ${USER_NAME}"; fi
    fi
    [ "$ROLE" = admin ] || setup_rootless "$sh"
    log "${USER_NAME}(${ROLE})完成"
}

do_check() {
    local bad=0 home f why g
    ours || { echo "沒有場域 ${ROLE} 帳號 ${USER_NAME}"; return 1; }
    home="$(local_line | cut -d: -f6)"; f="$home/.ssh/authorized_keys"
    [ "$(id -u "$USER_NAME")" -ge "$UID_START" ] || { echo "${USER_NAME} 的 UID 小於 ${UID_START}"; bad=1; }
    if [ "$ROLE" = admin ]; then
        id -nG "$USER_NAME" | tr ' ' '\n' | grep -qx sudo || { echo "${USER_NAME} 不在 sudo 群組"; bad=1; }
        [ "$(password_status)" = P ] || { echo "${USER_NAME} 沒有可用的密碼,不能 sudo"; bad=1; }
        [ -s "$f" ] || { echo "${USER_NAME} 沒有 authorized_keys"; bad=1; }
    else
        for g in sudo admin wheel docker; do
            ! id -nG "$USER_NAME" | tr ' ' '\n' | grep -qx "$g" || { echo "${USER_NAME} 在 ${g} 群組"; bad=1; }
        done
        [ -s "$f" ] || [ "$(password_status)" = P ] || { echo "${USER_NAME} 沒有 authorized_keys 也沒有密碼"; bad=1; }
        [ -e "/var/lib/systemd/linger/$USER_NAME" ] || { echo "${USER_NAME} 沒有開 linger"; bad=1; }
        [ -f "$home/.config/systemd/user/docker.service" ] || { echo "沒有 rootless docker 的 user unit"; bad=1; }
        user_unit is-active --quiet docker.service || { echo "rootless docker 沒有在跑"; bad=1; }
        as_user docker info --format '{{.SecurityOptions}}' 2>/dev/null | grep -q rootless || { echo "docker 不是 rootless"; bad=1; }
    fi
    if [ -n "$PUBKEY" ] && [ "$(cat "$f" 2>/dev/null)" != "$(key_lines)" ]; then echo "authorized_keys 和 --pubkey 不一樣"; bad=1; fi
    why="$(sshd_problem)" || { echo "$why"; bad=1; }
    [ "$bad" -eq 0 ] && echo "${USER_NAME}(${ROLE}):檢查通過"
    return "$bad"
}

do_remove() {
    [ "${SUDO_USER:-}" != "$USER_NAME" ] || die "不能用 ${USER_NAME} 自己移除自己,改用實驗室管理帳號"
    if [ -n "$(local_line)" ]; then
        ours || die "${USER_NAME} 不是這支腳本建立的場域 ${ROLE} 帳號,不動它"
    elif [ ! -e "$DROPIN" ]; then
        log "沒有場域帳號 ${USER_NAME},不用做"; return 0
    fi
    if [ "$DRY" -eq 1 ]; then echo "  (dry-run) 終止 ${USER_NAME} 的程式、刪除帳號與家目錄、拿掉 ${DROPIN}"; return 0; fi
    if [ -n "$(local_line)" ]; then
        local uid i; uid="$(id -u "$USER_NAME")"
        usermod -L -e 1 "$USER_NAME"
        loginctl disable-linger "$USER_NAME" 2>/dev/null || true
        loginctl terminate-user "$USER_NAME" 2>/dev/null || true
        systemctl stop "user@${uid}.service" "user-${uid}.slice" 2>/dev/null || true
        pkill -KILL -u "$uid" 2>/dev/null || true
        for i in 1 2 3 4 5 6 7 8 9 10; do pgrep -u "$uid" >/dev/null 2>&1 || break; sleep 1; done
        userdel -r "$USER_NAME" 2> >(grep -v 'mail spool' >&2) || die "userdel ${USER_NAME} 失敗"
        ! getent group "$USER_NAME" >/dev/null || groupdel "$USER_NAME"
        rm -f "/run/sudo/ts/$USER_NAME" "/run/sudo-rs/ts/$USER_NAME" "/run/sudo-rs/ts/$uid"
    fi
    rm -f "$DROPIN"
    "$SSHD" -t || die "移除 ${DROPIN} 後 sshd -t 檢查失敗,沒有重新載入 sshd"
    reload_ssh || die "sshd 重新載入失敗"
    log "${USER_NAME} 已移除"
}

SSH=()
one_host() {
    local h="$1" target rd rc=0 args=("$ACTION" --role "$ROLE" --user "$USER_NAME")
    target="${LOGIN:+$LOGIN@}$h"
    rd="$("${SSH[@]}" "$target" 'umask 077; mktemp -d /tmp/field-account.XXXXXX' </dev/null)" || { echo "無法登入 $target"; return 1; }
    [[ "$rd" =~ ^/tmp/field-account\.[A-Za-z0-9]+$ ]] || { echo "暫存目錄不對:$rd"; return 1; }
    tar -C "$(dirname "$SELF")" -cf - field-account.sh admin-account.sh | "${SSH[@]}" "$target" "tar -xf - -C $rd" || rc=1
    if [ "$rc" -eq 0 ] && [ -n "$PUBKEY" ]; then "${SSH[@]}" "$target" "umask 077; cat > $rd/key.pub" < "$PUBKEY" || rc=1; args+=(--pubkey "$rd/key.pub"); fi
    if [ "$rc" -eq 0 ] && [ -n "$PWFILE" ]; then "${SSH[@]}" "$target" "umask 077; cat > $rd/pw" < "$PWFILE" || rc=1; args+=(--password-file "$rd/pw"); fi
    [ -z "$WANT_UID" ] || args+=(--uid "$WANT_UID")
    [ "$DRY" -eq 0 ] || args+=(--dry-run)
    if [ "$rc" -eq 0 ]; then
        local run; run="$(printf '%q ' bash "$rd/field-account.sh" "${args[@]}")"
        if [ -n "$SUDO_PWFILE" ]; then
            "${SSH[@]}" "$target" "sudo -S -p '' bash -c $(printf '%q' "exec $run </dev/null")" < "$SUDO_PWFILE" || rc=$?
        else
            "${SSH[@]}" -t "$target" "sudo $run" || rc=$?
        fi
    fi
    "${SSH[@]}" "$target" "rm -rf $rd" </dev/null || echo "警告:${h} 的暫存目錄 ${rd} 沒有刪掉"
    return "$rc"
}

remote() {
    [ "${#HOSTS[@]}" -eq 1 ] || [ -n "$SUDO_PWFILE" ] || die "一次多台要給 --sudo-pw-file"
    SSH=(ssh -o ConnectTimeout=10)
    [ -z "$SUDO_PWFILE" ] || SSH+=(-o BatchMode=yes)
    if [ -z "$SUDO_PWFILE" ]; then one_host "${HOSTS[0]}"; return; fi
    local i work failed=()
    local -a pids=()
    work="$(mktemp -d)"
    for i in "${!HOSTS[@]}"; do one_host "${HOSTS[$i]}" > "$work/$i" 2>&1 & pids+=($!); done
    for i in "${!HOSTS[@]}"; do
        wait "${pids[$i]}" || failed+=("${HOSTS[$i]}")
        echo "--- ${HOSTS[$i]}"; cat "$work/$i"
    done
    rm -rf "$work"
    echo "共 ${#HOSTS[@]} 台,成功 $(( ${#HOSTS[@]} - ${#failed[@]} )),失敗 ${#failed[@]}${failed:+:${failed[*]}}"
    [ "${#failed[@]}" -eq 0 ]
}

ACTION="${1:-}"; [ $# -gt 0 ] && shift
case "$ACTION" in
    add|check|remove) parse_args "$@" ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
if [ "${#HOSTS[@]}" -gt 0 ]; then remote; exit; fi
[ "$DRY" -eq 1 ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
"do_$ACTION"
