#!/usr/bin/env bash
set -euo pipefail

R="${ACCESS_ROOT:-}"
SSSD_CONF="$R/etc/sssd/sssd.conf"
SUDOERS="$R/etc/sudoers"
SUDOERS_D="$R/etc/sudoers.d"
SUDOERS_FILE="$SUDOERS_D/90-ldap-groups"
PASSWD="$R/etc/passwd"
GROUP="$R/etc/group"
STATE="$R/var/lib/onboard-access"

die() { echo "錯誤:$*" >&2; exit 1; }

sssd_get() {
    [ -r "$SSSD_CONF" ] || return 0
    awk -v k="$1" '
        /^[[:space:]]*\[/ { d = ($0 ~ /^[[:space:]]*\[domain\//) }
        d && $0 ~ "^[[:space:]]*" k "[[:space:]]*=" { sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); print; exit }
    ' "$SSSD_CONF"
}

csv_norm() { tr ',' '\n' <<< "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^$' | paste -sd, - || true; }

live_sudo_files() {
    [ ! -f "$SUDOERS" ] || echo "$SUDOERS"
    local f b
    for f in "$SUDOERS_D"/*; do
        [ -f "$f" ] || continue
        b="${f##*/}"
        [[ "$b" == *.* || "$b" == *~ ]] && continue
        echo "$f"
    done
}

sudo_lines() {
    sed -e 's/[[:space:]]*$//' "$1" | grep -vE '^[[:space:]]*(#|$|Defaults|@include|@includedir)' || true
}

collect() {
    echo "ACCESS:begin"
    if [ -r "$SSSD_CONF" ]; then echo "sssd=present"; else echo "sssd=missing"; fi
    echo "provider=$(sssd_get access_provider)"
    echo "allow_groups=$(csv_norm "$(sssd_get simple_allow_groups)")"
    echo "allow_users=$(csv_norm "$(sssd_get simple_allow_users)")"
    echo "deny_groups=$(csv_norm "$(sssd_get simple_deny_groups)")"
    echo "deny_users=$(csv_norm "$(sssd_get simple_deny_users)")"
    local f l rel
    while IFS= read -r f; do
        rel="${f#"$R"}"
        while IFS= read -r l; do
            [ -n "$l" ] || continue
            [[ "$l" != *NOPASSWD* ]] || echo "nopasswd=${rel}|${l}"
            if [ "$f" = "$SUDOERS_FILE" ]; then echo "ldap_sudo=${l}"; continue; fi
            if [ "$f" = "$SUDOERS" ] && [[ "$l" =~ ^(root|%sudo|%admin)[[:space:]] ]]; then continue; fi
            echo "sudo_rule=${rel}|${l}"
        done < <(sudo_lines "$f")
    done < <(live_sudo_files)
    if [ -r "$GROUP" ]; then
        awk -F: '$1=="sudo"||$1=="admin"||$1=="wheel" { n=split($4,m,","); for(i=1;i<=n;i++) if(m[i]!="") print "sudo_member=" m[i] }' "$GROUP"
    fi
    if [ -r "$PASSWD" ]; then
        awk -F: '($3>=1000 && $3!=65534) || ($3==0 && $1!="root") { print "local=" $1 "|" $3 "|" $7 }' "$PASSWD" \
            | grep -vE '\|(/usr)?/s?bin/(nologin|false|sync|halt|shutdown)$' || true
    fi
    local addr="${1:-}" k v
    [[ "$addr" =~ ^[0-9A-Fa-f.:]+$ ]] || addr=127.0.0.1
    while read -r k v; do
        case "${k,,}" in allowgroups|allowusers|denygroups|denyusers) echo "sshd_${k,,}=${v// /,}" ;; esac
    done < <(sshd -T -C "user=access-sync-probe,host=$(hostname),addr=${addr}" 2>/dev/null || true)
    echo "ACCESS:end"
}

backup_files() {
    local dir="$1" f
    install -d -m0700 "$STATE" "$dir"
    for f in "$SSSD_CONF" "$SUDOERS_FILE"; do
        if [ -e "$f" ]; then cp -a "$f" "$dir/${f##*/}"; else : > "$dir/${f##*/}.absent"; fi
    done
}

restore_files() {
    local dir="$1" f
    [ -d "$dir" ] || die "找不到備份目錄 $dir"
    for f in "$SSSD_CONF" "$SUDOERS_FILE"; do
        if [ -e "$dir/${f##*/}" ]; then cp -a "$dir/${f##*/}" "$f"
        elif [ -e "$dir/${f##*/}.absent" ]; then rm -f "$f"; fi
    done
    systemctl restart sssd || true
    sss_cache -E 2>/dev/null || true
    logger -p auth.notice -t onboard-access "access-sync: $(hostname) 還原 ${dir}" || true
}

config_issues() {
    command -v sssctl >/dev/null 2>&1 || return 0
    comm -13 <(sssctl config-check -c "$2" 2>&1 | grep '^\[' | sort -u) <(sssctl config-check -c "$1" 2>&1 | grep '^\[' | sort -u) | paste -sd';' - || true
}

sudoers_content() {
    local g
    IFS=',' read -ra _g <<< "$1"
    for g in "${_g[@]}"; do [ -z "$g" ] || echo "%${g} ALL=(ALL:ALL) ALL"; done
}

apply() {
    local allow="$1" sudo_g="$2" stamp="$3" set_allow="$4" set_sudo="$5" dir tmp msg=""
    [[ "$stamp" =~ ^[0-9]{8}-[0-9]{6}$ ]] || die "時間戳記格式不對:$stamp"
    [ -n "$allow" ] || die "允許登入的群組是空的"
    dir="$STATE/$stamp"
    backup_files "$dir"
    echo "backup=$dir"
    if [ "$set_allow" = 1 ]; then
        [ "$(sssd_get access_provider)" = simple ] || die "access_provider 不是 simple,不修改"
        [ -n "$(sssd_get simple_allow_groups)" ] || die "$SSSD_CONF 沒有 simple_allow_groups,不修改"
        tmp="$(mktemp "${SSSD_CONF}.XXXXXX")"
        cp -a "$SSSD_CONF" "$tmp"
        awk -v v="$allow" '
            /^[[:space:]]*\[/ { d = ($0 ~ /^[[:space:]]*\[domain\//) }
            d && /^[[:space:]]*simple_allow_groups[[:space:]]*=/ { print "simple_allow_groups = " v; next }
            { print }
        ' "$SSSD_CONF" > "$tmp"
        local new
        new="$(config_issues "$tmp" "$SSSD_CONF")"
        [ -z "$new" ] || { rm -f "$tmp"; die "sssctl config-check 在修改後多出問題,沒有修改:${new}"; }
        mv -f "$tmp" "$SSSD_CONF"
        msg+=" 登入群組=${allow}"
    fi
    if [ "$set_sudo" = 1 ]; then
        if [ -z "$sudo_g" ]; then
            rm -f "$SUDOERS_FILE"
            msg+=" sudo 群組=(無)"
        else
            tmp="$(mktemp)"
            { echo "# Managed by access-sync.sh (${stamp})"; sudoers_content "$sudo_g"; } > "$tmp"
            visudo -cf "$tmp" >/dev/null || { rm -f "$tmp"; restore_files "$dir"; die "產生的 sudoers 沒通過 visudo 檢查,已還原"; }
            install -m0440 -o root -g root "$tmp" "$SUDOERS_FILE" 2>/dev/null || install -m0440 "$tmp" "$SUDOERS_FILE"
            rm -f "$tmp"
            msg+=" sudo 群組=${sudo_g}"
        fi
    fi
    if [ "$set_allow" = 1 ]; then
        systemctl restart sssd || { restore_files "$dir"; die "sssd 重新啟動失敗,已還原"; }
        sss_cache -E 2>/dev/null || true
        systemctl is-active --quiet sssd || { restore_files "$dir"; die "sssd 沒有在執行,已還原"; }
    fi
    logger -p auth.notice -t onboard-access "access-sync: $(hostname)${msg}(備份 ${dir})" || true
    echo "applied=1"
}

case "${1:-}" in
    collect) collect "${2:-}" ;;
    apply)   shift; [ $# -eq 5 ] || die "apply 要 5 個參數"; apply "$@" ;;
    restore) shift; [[ "${1:-}" =~ ^/.*/onboard-access/[0-9]{8}-[0-9]{6}$ ]] || die "備份目錄不對:${1:-}"; restore_files "$1" ;;
    *)       die "用法:access-sync-host.sh collect | apply ALLOW SUDO STAMP SET_ALLOW SET_SUDO | restore DIR" ;;
esac
