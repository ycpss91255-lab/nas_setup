#!/usr/bin/env bash
set -euo pipefail
usage() {
    cat <<'EOF'
節點本機 /home 底下 LDAP 帳號的家目錄：擁有者是使用者本人，群組改成管理員群組，權限 0750。
管理員群組的人進得去、列得出內容；其他使用者進不去。只改家目錄那一層，裡面的檔案不動。

  sudo bash install-home-perms.sh install --admin-group <群組> [--yes]
  sudo bash install-home-perms.sh apply
  sudo bash install-home-perms.sh remove [--restore-perms]

install  寫入 /etc/nas-home-perms.conf、登入時執行的 /usr/local/sbin/nas-home-perms,
         和 PAM 設定 nas-home-perms(pam_mkhomedir umask=0077 建家目錄，接著改群組和權限),
         再把現有的家目錄一起改。之後新建的家目錄一建立就是 0750、管理員群組。
apply    只改現有的家目錄(用 install 存的群組);有改不成功的結束碼 1。
remove   拿掉 PAM 設定與登入程式。加 --restore-perms 才還原群組、權限與 ACL。
         要還原家目錄，請先執行 remove --restore-perms 再移除 LDAP。
         這版以前改過的家目錄沒有記錄，不還原。

只處理：不在 /etc/passwd、getent 查得到的帳號，家目錄是 /home/<一層>、是資料夾不是連結、
擁有者是本人、不在 NFS 上，而且群組還是帳號的主要群組(沒改過)。家目錄那一層的 ACL(含 default)會拿掉。
已經改過、或使用者自己換過群組的家目錄不動；主要群組就是管理員群組的帳號也不動。
管理員群組查不到時不改，登入照常，下次登入再試。
EOF
}
die() { echo "錯誤:$*" >&2; exit 1; }
SAVE=/var/lib/nas-home-perms
CONF=/etc/nas-home-perms.conf
HOOK=/usr/local/sbin/nas-home-perms
PROFILE=/usr/share/pam-configs/nas-home-perms

read_home() {
    local entry last=""
    {
        IFS= read -r path && read -r old gid admin pending || return 1
        while IFS= read -r entry; do
            [ -n "$entry" ] || continue
            [[ "$entry" =~ ^(default:)?(user|group|mask|other):[0-9]*:[r-][w-][x-]([[:space:]]+#.*)?$ ]] || return 1
            last="$entry"
        done
        [[ -z "$entry" && ( -z "$last" || "$last" = other::* || "$last" = default:other::* ) ]] || return 1
    } < "$1" || return 1
    [[ "$path" =~ ^/home/[^./][^/]*$ && "$old" =~ ^[0-7]{1,4}$ &&
       "$gid" =~ ^[0-9]+$ && "$admin" =~ ^[0-9]+$ && ( -z "$pending" || "$pending" = restore ) ]]
}

write_hook() {
    install -d -m0755 "$(dirname "$HOOK")"
    cat > "$HOOK.new" <<'HOOK'
#!/bin/bash -p
set -u
PATH=/usr/sbin:/usr/bin:/sbin:/bin
SAVE=/var/lib/nas-home-perms
CONF=/etc/nas-home-perms.conf
say() { logger -t nas-home-perms -- "$*" 2>/dev/null || true; }
HOOK
    declare -f read_home >> "$HOOK.new"
    cat >> "$HOOK.new" <<'HOOK'
save_home() (
    local tmp mode path old gid admin pending resume=0
    umask 077
    install -d -m0700 "$SAVE" || return 1
    exec 9< "$SAVE" || return 1
    flock 9 || return 1
    if [ -e "$SAVE/$uid" ]; then
        if ! read_home "$SAVE/$uid"; then
            say "警告:$SAVE/$uid 記錄不完整，改記現況"
            if [ "${1:-}" = --all ]; then echo "警告:$SAVE/$uid 記錄不完整，改記現況" >&2; fi
        elif [ "$path" = "$home" ] && [ "$gid" = "$pgid" ]; then
            if [ "$pending" = restore ] && { [ "$current" = "$gid" ] || [ "$current" = "$admin" ]; }; then
                resume=1
            elif [ "$admin" = "$agid" ] && [ "$current" = "$pgid" ]; then
                return 0
            fi
        fi
    fi
    if [ "$resume" = 1 ]; then
        mode="$old"
    else
        [ "$current" = "$pgid" ] || return 1
        mode="$(stat -c %a "$home")" || return 1
    fi
    tmp="$(mktemp "$SAVE/.tmp.XXXXXX")" || return 1
    trap 'rm -f "$tmp"' EXIT
    printf '%s\n%s %s %s\n' "$home" "$mode" "$pgid" "$agid" > "$tmp" || return 1
    if [ "$resume" = 1 ]; then
        tail -n +3 "$SAVE/$uid" >> "$tmp" || return 1
    elif [ "${acl:10:1}" = + ]; then
        getfacl -cpn "$home" >> "$tmp" || return 1
    fi
    sync "$tmp" || return 1
    mv -T "$tmp" "$SAVE/$uid"
)
fix_one() {
    local u="$1" ent name uid pgid home grp agid fs acl current path old gid admin pending
    case "$u" in ""|-*|*[!A-Za-z0-9._@-]*) return 0 ;; esac
    cut -d: -f1 /etc/passwd | grep -qxF -- "$u" && return 0
    ent="$(getent passwd -- "$u")" || return 0
    IFS=: read -r name _ uid pgid _ home _ <<<"$ent"
    [ "$name" = "$u" ] || return 0
    case "$home" in /home/*/*|/home/.*) return 0 ;; /home/?*) ;; *) return 0 ;; esac
    [ ! -L "$home" ] && [ -d "$home" ] || return 0
    [ "$(stat -c %u "$home")" = "$uid" ] || return 0
    fs="$(stat -f -c %T "$home")" || return 0
    case "$fs" in ""|nfs*|autofs|cifs|smb*|fuse*) return 0 ;; esac
    current="$(stat -c %g "$home")" || return 0
    if [ "$current" != "$pgid" ]; then
        [ "${2:-}" = --all ] && [ -f "$SAVE/$uid" ] && read_home "$SAVE/$uid" &&
            [ "$pending" = restore ] && [ "$path" = "$home" ] && [ "$gid" = "$pgid" ] &&
            [ "$admin" = "$current" ] || return 0
    fi
    grp="$(head -n1 "$CONF" 2>/dev/null)"
    [ -n "$grp" ] || return 0
    agid="$(getent group -- "$grp" | cut -s -d: -f3)"
    [ -n "$agid" ] || { say "$u: 查不到管理員群組 $grp,$home 先不改"; return 1; }
    [ "$agid" != "$pgid" ] || return 0
    acl="$(ls -ld -- "$home")" || { say "$u: $home 讀不到權限，先不改"; return 1; }
    if [ "${acl:10:1}" = + ]; then
        command -v setfacl >/dev/null 2>&1 || { say "$u: $home 有 ACL 但沒有 setfacl,先不改"; return 1; }
    fi
    save_home "${2:-}" || { say "$u: $home 無法記錄原狀，先不改"; return 1; }
    if [ "${acl:10:1}" = + ]; then
        setfacl -b "$home" || { say "$u: $home 拿掉 ACL 失敗"; return 1; }
    fi
    chmod 00700 "$home" || { say "$u: $home 改權限失敗"; return 1; }
    chgrp -h "+$agid" "$home" || { say "$u: $home 改群組失敗"; return 1; }
    if chmod 00750 "$home"; then
        say "$u: $home 改成群組 $grp、0750"
        echo "$home"
    else
        chgrp -h "+$pgid" "$home" || true
        say "$u: $home 改權限失敗，群組改回"
        return 1
    fi
}
if [ "${1:-}" = --all ]; then
    rc=0
    for d in /home/*; do
        [ ! -L "$d" ] && [ -d "$d" ] || continue
        n="$(getent passwd "$(stat -c %u "$d")" | cut -d: -f1)" || continue
        [ "$(getent passwd "$n" | cut -d: -f6)" = "$d" ] || continue
        fix_one "$n" --all || rc=1
    done
    exit "$rc"
fi
[ "${PAM_TYPE:-}" = open_session ] || exit 0
fix_one "${PAM_USER:-}" >/dev/null || true
exit 0
HOOK
    chmod 755 "$HOOK.new"
    mv -f "$HOOK.new" "$HOOK"
}

write_pam() {
    cat > "$PROFILE" <<EOF
Name: Private LDAP homes, admin group can enter (install-home-perms.sh)
Default: no
Priority: 1
Session-Type: Additional
Session-Interactive-Only: yes
Session:
	optional	pam_mkhomedir.so umask=0077
	optional	pam_exec.so quiet type=open_session seteuid /usr/bin/timeout 10 ${HOOK}
EOF
    DEBIAN_FRONTEND=noninteractive pam-auth-update --enable nas-home-perms
    grep -q "$HOOK" /etc/pam.d/common-session || die "pam-auth-update 沒有加進 /etc/pam.d/common-session"
}

restore_home() (
    local file="$1" uid="${1##*/}" path old gid admin pending home acl ent perm current tmp fs
    [[ "$uid" =~ ^[0-9]+$ ]] && read_home "$file" || die "讀不懂 $file"
    home="$path"
    [ ! -L "$home" ] || return 1
    if [ ! -e "$home" ]; then echo "==> $home 不存在，略過並保留記錄 $file"; return; fi
    ent="$(getent passwd "$uid")" || return 1
    [ "$(cut -d: -f6 <<< "$ent")" = "$home" ] && [ -d "$home" ] || return 1
    [ "$(stat -c %u "$home")" = "$uid" ] || return 1
    fs="$(stat -f -c %T "$home")" || return 1
    case "$fs" in ""|nfs*|autofs|cifs|smb*|fuse*) return 1 ;; esac
    current="$(stat -c %g "$home")" || return 1
    acl="$(tail -n +3 "$file")" || return 1
    if [ "$pending" = restore ]; then
        [ "$current" = "$admin" ] || [ "$current" = "$gid" ] || return 1
    else
        [ "$current" = "$admin" ] && [ "$(stat -c %a "$home")" = 750 ] || return 1
        perm="$(ls -ld -- "$home")" || return 1
        [ "${perm:10:1}" != + ] || return 1
        tmp="$(mktemp "$SAVE/.tmp.XXXXXX")" || return 1
        trap 'rm -f "$tmp"' EXIT
        sed '2s/$/ restore/' "$file" > "$tmp" || return 1
        sync "$tmp" && mv -T "$tmp" "$file" || return 1
    fi
    chmod 00700 "$home" || return 1
    chgrp -h "+$gid" "$home" || return 1
    if { [ -z "$acl" ] || setfacl --set-file=- "$home" <<< "$acl"; } && chmod "0$old" "$home"; then
        echo "==> 已還原 $home"
        rm "$file"
    else
        chmod 00700 "$home"
        return 1
    fi
)

need_root() { [ "$(id -u)" -eq 0 ] || die "要用 sudo 執行"; }

cmd="${1:-}"; [ $# -eq 0 ] || shift
case "$cmd" in
    install)
        GROUP=""
        while [ $# -gt 0 ]; do
            case "$1" in
                --admin-group) [ $# -ge 2 ] || die "--admin-group 要接一個值"; GROUP="$2"; shift 2 ;;
                --yes) shift ;;
                -h|--help) usage; exit 0 ;;
                *) usage >&2; exit 2 ;;
            esac
        done
        [[ "$GROUP" =~ ^[A-Za-z_][A-Za-z0-9._-]*$ ]] || die "--admin-group 要給群組名稱(英數字、. _ -,要用英文字母或 _ 開頭)"
        need_root
        printf '%s\n' "$GROUP" > "$CONF.new"; chmod 644 "$CONF.new"; mv -f "$CONF.new" "$CONF"
        write_hook
        write_pam
        echo "==> 新建的家目錄：群組 $GROUP、0750。現有的家目錄："
        "$HOOK" --all || echo "警告:有家目錄沒改成功(管理員群組查得到嗎?),修好後執行 apply" >&2
        ;;
    apply)
        [ $# -eq 0 ] || { usage >&2; exit 2; }
        need_root
        [ -x "$HOOK" ] && [ -s "$CONF" ] || die "還沒 install"
        "$HOOK" --all
        ;;
    remove)
        [ $# -eq 0 ] || { [ $# -eq 1 ] && [ "$1" = --restore-perms ]; } || { usage >&2; exit 2; }
        need_root
        if [ -f "$PROFILE" ]; then DEBIAN_FRONTEND=noninteractive pam-auth-update --package --remove nas-home-perms || true; fi
        ! grep -q "$HOOK" /etc/pam.d/common-session 2>/dev/null || die "PAM 設定拿不掉，停止;修好後再執行一次"
        rm -f "$PROFILE" "$HOOK" "$CONF"
        if [ $# -eq 0 ]; then
            echo "==> 已移除"
            if compgen -G "$SAVE/[0-9]*" >/dev/null; then
                echo "保留記錄，可再執行 remove --restore-perms 還原"
            fi
            exit 0
        fi
        for file in "$SAVE"/[0-9]*; do
            [ -f "$file" ] || continue
            [[ "${file##*/}" =~ ^[0-9]+$ ]] && read_home "$file" || die "讀不懂 $file，請確認後刪除該檔再重跑"
        done
        rc=0
        for file in "$SAVE"/[0-9]*; do
            [ -f "$file" ] || continue
            if ! restore_home "$file"; then
                echo "警告:$file $(head -n1 "$file") 現況不符或還原失敗，跳過並保留記錄，若記錄已過期，請確認後刪除該檔再重跑" >&2
                rc=1
            fi
        done
        exit "$rc"
        ;;
    -h|--help) usage ;;
    *) usage >&2; exit 2 ;;
esac
