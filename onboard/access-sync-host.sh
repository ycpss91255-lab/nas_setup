#!/usr/bin/env bash
set -euo pipefail

R="${ACCESS_ROOT:-}"
SSSD_CONF="$R/etc/sssd/sssd.conf"
SSSD_SNIPPETS="$R/etc/sssd/conf.d"
SUDOERS="$R/etc/sudoers"
SUDOERS_D="$R/etc/sudoers.d"
SUDOERS_FILE="$SUDOERS_D/90-ldap-groups"
PASSWD="$R/etc/passwd"
GROUP="$R/etc/group"
STATE="$R/var/lib/onboard-access"
UNIT_PREFIX="onboard-access-rollback-"
INCLUDEDIR_RE='^[@#]includedir[[:space:]]+("/etc/sudoers\.d/?"|/etc/sudoers\.d/?)$'

die() { echo "錯誤:$*" >&2; exit 1; }

sssd_get() {
    awk -v k="$1" '
        /^[[:space:]]*\[/ { d = ($0 ~ /^[[:space:]]*\[domain\//) }
        d && $0 ~ "^[[:space:]]*" k "[[:space:]]*=" { sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]+$/, ""); v = $0; f = 1 }
        END { if (f) print v }
    ' "$SSSD_CONF"
}

domain_count() { grep -cE '^[[:space:]]*\[domain/' "$SSSD_CONF" || true; }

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
    [ -r "$1" ] || { echo "錯誤:讀不到 $1" >&2; return 1; }
    awk '{ sub(/[[:space:]]+$/, "") }
         buf == "" && /^[[:space:]]*#/ && !/^[[:space:]]*#([0-9]|include)/ { next }
         /\\$/ { sub(/\\$/, ""); buf = buf $0 " "; next }
         { $0 = buf $0; buf = ""; gsub(/[[:space:]]+/, " "); sub(/^ /, ""); sub(/ $/, "") }
         /^$/ { next }
         { print }
         END { if (buf != "") { gsub(/[[:space:]]+/, " ", buf); sub(/^ /, "", buf); sub(/ $/, "", buf); print buf } }' "$1"
}

collect() {
    local addr="${1:-}" f l rel k v out
    addr="${addr%%\%*}"
    [[ "$addr" =~ ^[0-9A-Fa-f.:]+$ ]] || addr=""
    [ -r "$PASSWD" ] && [ -r "$GROUP" ] || die "讀不到 passwd 或 group"
    echo "ACCESS:begin"
    if [ -e "$SSSD_CONF" ]; then
        [ -r "$SSSD_CONF" ] || die "讀不到 $SSSD_CONF"
        echo "sssd=present"
        echo "domains=$(domain_count)"
        echo "provider=$(sssd_get access_provider)"
        echo "allow_groups=$(csv_norm "$(sssd_get simple_allow_groups)")"
        echo "allow_lines=$(grep -cE '^[[:space:]]*simple_allow_groups[[:space:]]*=' "$SSSD_CONF" || true)"
        echo "dup_keys=$(grep -oE '^[[:space:]]*(access_provider|simple_[a-z_]+)[[:space:]]*=' "$SSSD_CONF" | tr -d ' \t=' | sort | uniq -d | paste -sd, - || true)"
        echo "allow_users=$(csv_norm "$(sssd_get simple_allow_users)")"
        echo "deny_groups=$(csv_norm "$(sssd_get simple_deny_groups)")"
        echo "deny_users=$(csv_norm "$(sssd_get simple_deny_users)")"
    else
        echo "sssd=missing"
    fi
    for f in "$SSSD_SNIPPETS"/*.conf; do
        [ -f "$f" ] || continue
        while IFS= read -r l; do echo "snippet=${f#"$R"}|${l}"; done < <(grep -E '^[[:space:]]*((access_provider|simple_[a-z_]+|domains)[[:space:]]*=|\[domain/)' "$f" || true)
    done
    [ ! -e "$SUDOERS_FILE" ] || echo "ldap_sudo_present=1"
    [ ! -L "$SSSD_CONF" ] || echo "sssd_symlink=1"
    if [ -r "$SUDOERS" ] && sudo_lines "$SUDOERS" | grep -qE "$INCLUDEDIR_RE"; then echo "sudoers_d=1"; else echo "sudoers_d=0"; fi
    while IFS= read -r f; do
        rel="${f#"$R"}"
        out="$(sudo_lines "$f")"
        while IFS= read -r l; do
            [ -n "$l" ] || continue
            if [[ "$l" =~ ^[@#]include ]]; then
                if [ "$f" = "$SUDOERS_FILE" ]; then echo "ldap_sudo=${l}"
                elif ! [[ "$l" =~ $INCLUDEDIR_RE ]]; then echo "sudo_include=${rel}|${l}"; fi
                continue
            fi
            if [[ "$l" == Defaults* ]]; then
                [[ "$l" != *'!authenticate'* ]] || echo "nopasswd=${rel}|${l}"
                [ "$f" != "$SUDOERS_FILE" ] || echo "ldap_sudo=${l}"
                continue
            fi
            [[ "$l" != *NOPASSWD* ]] || echo "nopasswd=${rel}|${l}"
            if [ "$f" = "$SUDOERS_FILE" ]; then echo "ldap_sudo=${l}"; continue; fi
            if [ "$f" = "$SUDOERS" ] && [[ "$l" =~ ^(root|%sudo|%admin)[[:space:]] ]]; then continue; fi
            echo "sudo_rule=${rel}|${l}"
        done <<< "$out"
    done < <(live_sudo_files)
    awk -F: 'NR==FNR { if ($1 ~ /^(sudo|admin|wheel|docker|lxd)$/) { g[$3]=$1; n=split($4,m,","); for(i=1;i<=n;i++) if(m[i]!="") print "priv_member=" $1 "|" m[i] }; next }
             ($4 in g) { print "priv_member=" g[$4] "|" $1 }' "$GROUP" "$PASSWD" | sort -u
    for g in sudo admin wheel docker lxd; do
        [ -z "$(getent -s sss group "$g" 2>/dev/null || true)" ] || echo "sss_priv_group=$g"
    done
    for f in "$R/etc/ssh/sshd_config" "$R/etc/ssh/sshd_config.d"/*.conf; do
        [ -f "$f" ] || continue
        grep -hiE '^[[:space:]]*match[[:space:]]' "$f" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s/[[:space:]]+/ /g; s/^[Mm][Aa][Tt][Cc][Hh] /Match /; s/^/sshd_match=/' || true
    done
    awk -F: '($3>=1000 && $3!=65534) || ($3==0 && $1!="root") { print "local=" $1 "|" $3 "|" $7 }' "$PASSWD" \
        | grep -vE '\|(/usr)?/s?bin/(nologin|false|sync|halt|shutdown)$' || true
    awk -F: '{ print "loginable=" $1 "|" $7 }' "$PASSWD" | grep -vE '\|(/usr)?/s?bin/(nologin|false|sync|halt|shutdown)$|\|$' | sed 's/|.*//' || true
    if [ -n "$addr" ] && out="$(sshd -T -C "user=access-sync-probe,host=${addr},addr=${addr}" 2>/dev/null)"; then
        echo "sshd_ok=1"
        while read -r k v; do
            case "${k,,}" in allowgroups|allowusers|denygroups|denyusers) echo "sshd_${k,,}=${v// /,}" ;; esac
        done <<< "$out"
    else
        echo "sshd_ok=0"
    fi
    echo "ACCESS:end"
}

config_issues() {
    command -v sssctl >/dev/null 2>&1 || { echo "找不到 sssctl,無法驗證設定"; return 0; }
    local a b
    a="$(sssctl config-check -c "$2" 2>&1 || true)"
    b="$(sssctl config-check -c "$1" 2>&1 || true)"
    [[ "$a" == *"Issues identified"* && "$b" == *"Issues identified"* ]] || { echo "sssctl config-check 沒有產生驗證結果:$(tail -1 <<< "$b")"; return 0; }
    comm -13 <(grep '^\[' <<< "$a" | sort -u) <(grep '^\[' <<< "$b" | sort -u) | paste -sd';' - || true
}

write_restore() {
    local dir="$1" stamp="$2" sssd_changed="$3" f
    {
        echo '#!/bin/bash'
        echo 'rc=0'
        printf 'if [ -z "${ACCESS_SYNC_LOCK_HELD:-}" ]; then exec 9>%q; flock 9 || { echo "拿不到鎖,不還原" >&2; logger -p auth.notice -t onboard-access "access-sync: $(hostname) 拿不到鎖,沒有還原 %s" || true; exit 4; }; fi\n' "$STATE/lock" "$stamp"
        printf 'if [ -z "${ACCESS_SYNC_FORCE:-}" ] && [ -e %q ]; then echo "這次 apply 已經確認,不還原(要還原請用 restore)" >&2; exit 0; fi\n' "$dir/committed"
        printf 'if [ -s %q ] && ! sha256sum --status -c %q; then echo "檔案在這次 apply 之後又被改過,不還原" >&2; systemctl stop %q 2>/dev/null; exit 3; fi\n' "$dir/expected" "$dir/expected" "${UNIT_PREFIX}${stamp}.timer"
        printf 'if [ -f %q ]; then while IFS= read -r p; do [ ! -e "$p" ] || { echo "$p 在這次 apply 刪除後又被建立,不還原" >&2; systemctl stop %q 2>/dev/null; exit 3; }; done < %q; fi\n' "$dir/expected-absent" "${UNIT_PREFIX}${stamp}.timer" "$dir/expected-absent"
        for f in "$SSSD_CONF" "$SUDOERS_FILE"; do
            if [ -e "$dir/${f##*/}" ]; then printf 'cp -a %q %q || rc=1\n' "$dir/${f##*/}" "$f"
            else printf 'rm -f %q || rc=1\n' "$f"; fi
        done
        if [ "$sssd_changed" = 1 ]; then
            echo 'systemctl restart sssd || rc=1'
            echo 'systemctl is-active --quiet sssd || rc=1'
            echo 'sss_cache -E 2>/dev/null || true'
        fi
        printf 'systemctl stop %q 2>/dev/null || true\n' "${UNIT_PREFIX}${stamp}.timer"
        printf ': > %q\n' "$dir/restored"
        printf 'logger -p auth.notice -t onboard-access "access-sync: $(hostname) 還原 %s 結果 $rc" || true\n' "$stamp"
        echo 'exit $rc'
    } > "$dir/restore.sh"
    chmod 700 "$dir/restore.sh"
}

backup_files() {
    local dir="$1" f
    for f in "$SSSD_CONF" "$SUDOERS_FILE"; do
        [ ! -e "$f" ] || cp -a "$f" "$dir/${f##*/}"
    done
}

MOD=0; DIR=""; TMPS=(); UNIT=""
on_exit() {
    local rc=$? t
    for t in "${TMPS[@]}"; do rm -f "$t"; done
    [ "$rc" -ne 0 ] || return 0
    if [ "$MOD" -eq 0 ]; then
        [ -z "$UNIT" ] || [ "$UNIT" = none ] || systemctl stop "${UNIT}.timer" 2>/dev/null || true
        echo "unchanged=1"
    elif ACCESS_SYNC_LOCK_HELD=1 bash "$DIR/restore.sh" >&2; then echo "rolled_back=1"
    else echo "rollback_failed=1"; fi
    exit "$rc"
}

schedule_rollback() {
    [ -z "$UNIT" ] || return 0
    if command -v systemd-run >/dev/null 2>&1 && [ "$2" -gt 0 ]; then
        systemd-run --quiet --unit "${UNIT_PREFIX}$1" --on-active="$2" /bin/bash "$DIR/restore.sh" >/dev/null \
            || die "無法排定逾時自動還原"
        UNIT="${UNIT_PREFIX}$1"
        echo "watchdog=${UNIT}"
    else
        UNIT=none
        echo "警告:沒有 systemd-run,不排定逾時自動還原" >&2
    fi
}

apply() {
    local f allow="$1" sudo_g="$2" stamp="$3" set_allow="$4" set_sudo="$5" wait="$6" tmp msg="" new g pending
    [[ "$stamp" =~ ^[0-9]{8}-[0-9]{6}-[0-9]+$ ]] || die "時間戳記格式不對:$stamp"
    [[ "$wait" =~ ^[0-9]+$ ]] || die "逾時秒數不對:$wait"
    [ -n "$allow" ] || die "允許登入的群組是空的"
    install -d -m0700 "$STATE"
    exec 9>"$STATE/lock"
    flock -n 9 || die "這台主機有另一個 access-sync 正在修改"
    DIR="$STATE/$stamp"
    [ ! -e "$DIR" ] || die "備份目錄已經存在:$DIR"
    pending="$(systemctl list-units --all --no-legend --plain --state=active,activating,deactivating,reloading "${UNIT_PREFIX}*" 2>/dev/null)" || die "查不到逾時自動還原的狀態,不修改"
    [ -z "$pending" ] || die "還有未完成的逾時自動還原,先確認上一次 apply 的結果:${pending%%$'\n'*}"
    install -d -m0700 "$DIR"
    trap on_exit EXIT
    if [ "$set_allow" = 1 ]; then
        [ ! -L "$SSSD_CONF" ] || die "$SSSD_CONF 是符號連結,不修改"
        [ -z "$(grep -oE '^[[:space:]]*(access_provider|simple_[a-z_]+)[[:space:]]*=' "$SSSD_CONF" | tr -d ' \t=' | sort | uniq -d)" ] || die "sssd 有重複的 access_provider 或 simple_* 設定,不修改"
        for f in "$SSSD_SNIPPETS"/*.conf; do
            [ ! -f "$f" ] || ! grep -qE '^[[:space:]]*((access_provider|simple_[a-z_]+|domains)[[:space:]]*=|\[domain/)' "$f" || die "${f#"$R"} 覆寫了登入設定,不修改"
        done
        [ "$(domain_count)" = 1 ] || die "sssd 有 $(domain_count) 個 domain,不修改"
        [ "$(sssd_get access_provider)" = simple ] || die "access_provider 不是 simple,不修改"
    fi
    backup_files "$DIR"
    write_restore "$DIR" "$stamp" "$set_allow"
    echo "backup=$DIR"
    if [ "$set_allow" = 1 ]; then
        tmp="$(mktemp "${SSSD_CONF}.XXXXXX")"; TMPS+=("$tmp")
        cp -a "$SSSD_CONF" "$tmp"
        if [ -n "$(grep -E '^[[:space:]]*simple_allow_groups[[:space:]]*=' "$SSSD_CONF" || true)" ]; then
            awk -v v="$allow" '
                /^[[:space:]]*\[/ { d = ($0 ~ /^[[:space:]]*\[domain\//) }
                d && /^[[:space:]]*simple_allow_groups[[:space:]]*=/ { if (!done) print "simple_allow_groups = " v; done = 1; next }
                { print }
            ' "$SSSD_CONF" > "$tmp"
        else
            awk -v v="$allow" '
                /^[[:space:]]*\[/ { d = ($0 ~ /^[[:space:]]*\[domain\//) }
                { print }
                d && !done && /^[[:space:]]*access_provider[[:space:]]*=/ { print "simple_allow_groups = " v; done = 1 }
            ' "$SSSD_CONF" > "$tmp"
        fi
        grep -qx "simple_allow_groups = ${allow}" "$tmp" || die "無法在 $SSSD_CONF 寫入 simple_allow_groups"
        new="$(config_issues "$tmp" "$SSSD_CONF")"
        [ -z "$new" ] || die "sssctl config-check 在修改後多出問題:${new}"
        schedule_rollback "$stamp" "$wait"
        MOD=1
        mv -f "$tmp" "$SSSD_CONF"
        msg+=" 登入群組=${allow}"
    fi
    if [ "$set_sudo" = 1 ]; then
        if [ -z "$sudo_g" ]; then
            schedule_rollback "$stamp" "$wait"
            MOD=1
            rm -f "$SUDOERS_FILE"
            msg+=" sudo 群組=(無)"
        else
            tmp="$(mktemp "${SUDOERS_FILE}.XXXXXX")"; TMPS+=("$tmp")
            { echo "# Managed by access-sync.sh (${stamp})"
              IFS=',' read -ra _g <<< "$sudo_g"
              for g in "${_g[@]}"; do [ -z "$g" ] || echo "%${g} ALL=(ALL:ALL) ALL"; done; } > "$tmp"
            chown root:root "$tmp"
            chmod 0440 "$tmp"
            visudo -cf "$tmp" >/dev/null || die "產生的 sudoers 沒通過 visudo 檢查"
            schedule_rollback "$stamp" "$wait"
            MOD=1
            mv -f "$tmp" "$SUDOERS_FILE"
            msg+=" sudo 群組=${sudo_g}"
        fi
        if [ -z "$R" ]; then visudo -c >/dev/null || die "修改後整份 sudoers 沒通過 visudo -c"; fi
    fi
    if [ "$set_allow" = 1 ]; then
        systemctl restart sssd || die "sssd 重新啟動失敗"
        sss_cache -E 2>/dev/null || true
        systemctl is-active --quiet sssd || die "sssd 沒有在執行"
    fi
    IFS=',' read -ra _g <<< "${allow},${sudo_g}"
    for g in "${_g[@]}"; do
        [ -z "$g" ] || getent group "$g" >/dev/null || die "修改後查不到群組 ${g}(NSS/sssd 解析不到)"
    done
    for f in "$SSSD_CONF" "$SUDOERS_FILE"; do [ ! -e "$f" ] || sha256sum "$f"; done > "$DIR/expected"
    for f in "$SSSD_CONF" "$SUDOERS_FILE"; do [ -e "$f" ] || echo "$f"; done > "$DIR/expected-absent"
    trap - EXIT
    logger -p auth.notice -t onboard-access "access-sync: $(hostname)${msg}(備份 ${DIR})" || echo "警告:logger 失敗,這次修改沒有送 syslog" >&2
    echo "applied=1"
}

commit() {
    stamp_ok "$1"
    [ -d "$STATE/$1" ] || die "找不到 $STATE/$1"
    exec 9>"$STATE/lock"
    flock -w 60 9 || die "等不到鎖,沒有確認"
    [ ! -e "$STATE/$1/restored" ] || die "逾時自動還原已經執行,設定已改回"
    : > "$STATE/$1/committed"
    systemctl stop "${UNIT_PREFIX}$1.timer" 2>/dev/null || true
    echo "committed=1"
}

stamp_ok() { [[ "${1:-}" =~ ^[0-9]{8}-[0-9]{6}-[0-9]+$ ]] || die "時間戳記格式不對:${1:-}"; }

case "${1:-}" in
    collect) collect "${2:-}" ;;
    apply)   shift; [ $# -eq 6 ] || die "apply 要 6 個參數"; apply "$@" ;;
    commit)  commit "${2:-}" ;;
    restore) stamp_ok "${2:-}"; [ -f "$STATE/$2/restore.sh" ] || die "找不到 $STATE/$2/restore.sh"; ACCESS_SYNC_FORCE=1 bash "$STATE/$2/restore.sh"; echo "restored=1" ;;
    *)       die "用法:access-sync-host.sh collect [ADDR] | apply ALLOW SUDO STAMP SET_ALLOW SET_SUDO WAIT | commit STAMP | restore STAMP" ;;
esac
