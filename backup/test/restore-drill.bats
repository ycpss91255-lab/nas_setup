#!/usr/bin/env bats

setup() {
    TMP="$(mktemp -d)"
    mkdir -p "$TMP/bin" "$TMP/r/nas-backup/ldap" "$TMP/r/nas-backup/nas-config"
    printf 'ldapbackup' > "$TMP/r/nas-backup/ldap/LDAP_Backup.exp"
    printf 'cfg' > "$TMP/r/nas-backup/nas-config/x_settings_2026-12-26.bin"
    mkdir -p "$TMP/r/nas-backup/vault/secrets"
    printf 'x' > "$TMP/r/nas-backup/vault/secrets/mail-app-pw"
    printf 'x' > "$TMP/r/nas-backup/vault/secrets/mail-sender"
    local f
    for f in dns/Corefile dns/lab.hosts log-forwarder/.env monitor/zabbix/ldap.conf \
        monitor/zabbix/nodes.yml monitor/zabbix/secrets/a wifi-radius/clients.conf \
        wifi-radius/secrets/a wifi-radius/certs/server.key welcome-mail/.env \
        monitor/zabbix-https/.env syslog-watch/.env login-watch/.env; do
        mkdir -p "$TMP/r/Container/$(dirname "$f")"
        printf 'x' > "$TMP/r/Container/$f"
    done
    printf 'T '"$(date -d '1 day ago' +%s)"'\nE 6\nU 1001\nU 1002\nU 1003\nG 2001\nG 2002\n' > "$TMP/drill.out"
    cat > "$TMP/bin/docker" <<EOF
#!/bin/bash
echo "\$*" >> "$TMP/docker.log"
[ "\$1" = run ] || exit 0
cat > "$TMP/stdin"
[ ! -e "$TMP/drill.fail" ] || { echo "匯入失敗" >&2; exit 1; }
cat "$TMP/drill.out"
EOF
    cat > "$TMP/bin/ldapsearch" <<EOF
#!/bin/bash
echo "\$*" >> "$TMP/ldapsearch.log"
[ ! -e "$TMP/live.fail" ] || exit 49
cat "$TMP/live.ldif"
EOF
    chmod +x "$TMP/bin/"*
    live 1001 20260101000000Z posixAccount uidNumber > "$TMP/live.ldif"
    live 1002 20260101000000Z posixAccount uidNumber >> "$TMP/live.ldif"
    live 1003 20260101000000Z posixAccount uidNumber >> "$TMP/live.ldif"
    live 2001 20260101000000Z posixGroup gidNumber >> "$TMP/live.ldif"
    live 2002 20260101000000Z posixGroup gidNumber >> "$TMP/live.ldif"
    printf 'pw\n' > "$TMP/pw"; chmod 600 "$TMP/pw"; printf 'ca' > "$TMP/ca.pem"
    LIVE=(--nas nas.example.com --domain example.com --ca "$TMP/ca.pem" --bind-pw-file "$TMP/pw")
}

teardown() { rm -rf "$TMP"; }

live() {
    printf 'dn: uid=secretname%s,dc=example,dc=com\nobjectClass: top\nobjectClass: %s\n%s: %s\n' "$1" "$3" "$4" "$1"
    [ "$3" = posixGroup ] || printf 'gidNumber: 2001\n'
    printf 'createTimestamp: %s\n\n' "$2"
}

drill() { PATH="$TMP/bin:$PATH" run bash /repo/backup/restore-drill.sh "$@"; echo "$output"; }

@test "restore-drill:備份齊全時通過並顯示數量" {
    drill --restored "$TMP/r"
    [ "$status" -eq 0 ]
    [[ "$output" == *"帳號 3"* ]]
    [[ "$output" == *"群組 2"* ]]
    [[ "$output" == *"LDAP 備份日期 $(date -d '1 day ago' +%F)"* ]]
    [[ "$output" == *"演練通過"* ]]
    [[ "$output" == *"沒有和正式 LDAP 比對"* ]]
}

@test "restore-drill:LDAP 備份超過 8 天時不通過" {
    sed -i "s/^T .*/T $(date -d '9 days ago' +%s)/" "$TMP/drill.out"
    drill --restored "$TMP/r"
    [ "$status" -eq 1 ]
    [[ "$output" == *"LDAP 備份超過 8 天"* ]]
}

@test "restore-drill:系統設定檔超過 8 天時不通過" {
    touch -d '9 days ago' "$TMP/r/nas-backup/nas-config/x_settings_2026-12-26.bin"
    drill --restored "$TMP/r"
    [ "$status" -eq 1 ]
    [[ "$output" == *"系統設定檔超過 8 天"* ]]
}

@test "restore-drill:匯入容器不接網路、用完就刪、不掛載資料夾,備份從標準輸入送進去" {
    drill --restored "$TMP/r"
    grep '^run ' "$TMP/docker.log" > "$TMP/run"
    [ "$(wc -l < "$TMP/run")" -eq 1 ]
    grep -q -- '--rm' "$TMP/run"
    grep -q -- '--network none' "$TMP/run"
    grep -q -- '--tmpfs /work' "$TMP/run"
    ! grep -qE -- ' -v |--volume|--mount' "$TMP/run" || false
    [ "$(cat "$TMP/stdin")" = ldapbackup ]
}

@test "restore-drill:匯入失敗時不通過" {
    touch "$TMP/drill.fail"
    drill --restored "$TMP/r"
    [ "$status" -eq 1 ]
    [[ "$output" != *"演練通過"* ]]
}

@test "restore-drill:匯入後沒有帳號時不通過" {
    printf 'T '"$(date +%s)"'\nE 0\n' > "$TMP/drill.out"
    drill --restored "$TMP/r"
    [ "$status" -eq 1 ]
}

@test "restore-drill:沒有 LDAP 備份時不通過" {
    rm "$TMP/r/nas-backup/ldap/LDAP_Backup.exp"
    drill --restored "$TMP/r"
    [ "$status" -eq 1 ]
    [[ "$output" == *"LDAP_Backup.exp"* ]]
}

@test "restore-drill:缺 NAS 系統設定檔時不通過" {
    rm "$TMP/r/nas-backup/nas-config/"*
    drill --restored "$TMP/r"
    [ "$status" -eq 1 ]
    [[ "$output" == *"nas-config"* ]]
}

@test "restore-drill:歡迎信密碼檔缺少或寄件者檔案為空時不通過" {
    rm "$TMP/r/nas-backup/vault/secrets/mail-app-pw"
    : > "$TMP/r/nas-backup/vault/secrets/mail-sender"
    drill --restored "$TMP/r"
    [ "$status" -eq 1 ]
    [[ "$output" == *"缺少 nas-backup/vault/secrets/mail-app-pw"* ]]
    [[ "$output" == *"缺少 nas-backup/vault/secrets/mail-sender"* ]]
}

@test "restore-drill:缺隱藏檔或空資料夾時列出每一個缺的項目" {
    rm "$TMP/r/Container/log-forwarder/.env" "$TMP/r/Container/wifi-radius/secrets/a"
    : > "$TMP/r/Container/welcome-mail/.env"
    drill --restored "$TMP/r"
    [ "$status" -eq 1 ]
    [[ "$output" == *"缺少 log-forwarder/.env"* ]]
    [[ "$output" == *"缺少 wifi-radius/secrets"* ]]
    [[ "$output" == *"缺少 welcome-mail/.env"* ]]
}

@test "restore-drill:缺少新加入備份的服務時不通過" {
    rm "$TMP/r/Container/monitor/zabbix-https/.env" "$TMP/r/Container/syslog-watch/.env" "$TMP/r/Container/login-watch/.env"
    drill --restored "$TMP/r"
    [ "$status" -eq 1 ]
    [[ "$output" == *"缺少 monitor/zabbix-https/.env"* ]]
    [[ "$output" == *"缺少 syslog-watch/.env"* ]]
    [[ "$output" == *"缺少 login-watch/.env"* ]]
}

@test "restore-drill:密碼資料夾只有空檔時不通過" {
    : > "$TMP/r/Container/wifi-radius/secrets/a"
    drill --restored "$TMP/r"
    [ "$status" -eq 1 ]
    [[ "$output" == *"缺少 wifi-radius/secrets"* ]]
}

@test "restore-drill:系統設定檔只顯示日期,不顯示檔名" {
    touch -d '2 days ago' "$TMP/r/nas-backup/nas-config/x_settings_2026-12-26.bin"
    drill --restored "$TMP/r"
    [[ "$output" == *"NAS 系統設定檔 $(date -d '2 days ago' +%F)"* ]]
    [[ "$output" != *x_settings* ]]
}

@test "restore-drill:和正式 LDAP 一致時通過" {
    drill --restored "$TMP/r" "${LIVE[@]}"
    [ "$status" -eq 0 ]
    grep -q 'ldaps://nas.example.com' "$TMP/ldapsearch.log"
    ! grep -q ' pw' "$TMP/ldapsearch.log" || false
}

@test "restore-drill:備份之後才建立的帳號不算缺" {
    live 1009 "$(date -u +%Y%m%d%H%M%SZ)" posixAccount uidNumber >> "$TMP/live.ldif"
    drill --restored "$TMP/r" "${LIVE[@]}"
    [ "$status" -eq 0 ]
    [[ "$output" == *"備份後新增 1"* ]]
}

@test "restore-drill:備份之前就有的帳號或群組不在備份裡時不通過" {
    live 1009 20260101000000Z posixAccount uidNumber >> "$TMP/live.ldif"
    live 2009 20260101000000Z posixGroup gidNumber >> "$TMP/live.ldif"
    drill --restored "$TMP/r" "${LIVE[@]}"
    [ "$status" -eq 1 ]
    [[ "$output" == *"備份缺少 2"* ]]
}

@test "restore-drill:讀不到正式 LDAP 時不通過" {
    touch "$TMP/live.fail"
    drill --restored "$TMP/r" "${LIVE[@]}"
    [ "$status" -eq 1 ]
    [[ "$output" == *"讀不到正式 LDAP"* ]]
    [[ "$output" != *"演練通過"* ]]
}

@test "restore-drill:輸出沒有帳號名稱與編號" {
    live 1009 20260101000000Z posixAccount uidNumber >> "$TMP/live.ldif"
    drill --restored "$TMP/r" "${LIVE[@]}"
    [[ "$output" != *secretname* ]]
    [[ "$output" != *1009* ]]
    [[ "$output" != *1001* ]]
}

@test "restore-drill:只給一部分正式 LDAP 參數或密碼檔權限太寬時拒絕" {
    drill --restored "$TMP/r" --nas nas.example.com
    [ "$status" -ne 0 ]
    chmod 644 "$TMP/pw"
    drill --restored "$TMP/r" "${LIVE[@]}"
    [ "$status" -ne 0 ]
    [ ! -e "$TMP/ldapsearch.log" ]
}
