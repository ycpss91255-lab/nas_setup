#!/usr/bin/env bats

service() { awk -v s="  $1:" '$0==s {p=1; next} /^  [a-z]/ {p=0} p' /repo/monitor/zabbix/compose.yaml; }
secrets_of() { service "$1" | sed -nE 's#^ *- /share/Container/monitor/zabbix/(secrets[^:]*):.*#\1#p' | sort | paste -sd' '; }

@test "db、server、web 只拿得到資料庫密碼" {
    for s in db server web; do
        echo "$s: $(secrets_of "$s")"
        [ "$(secrets_of "$s")" = "secrets/db_password" ]
    done
}

@test "setup 只拿得到自己要用的密碼" {
    echo "$(secrets_of setup)"
    [ "$(secrets_of setup)" = "secrets/admin_password secrets/ldap_bind_password secrets/provision" ]
}

@test "provision 唯讀、只留需要的 capability" {
    [ "$(secrets_of provision)" = "secrets/provision" ]
    service provision | grep -qx '    read_only: true'
    service provision | grep -qx '    cap_drop: \[ALL\]'
    service provision | grep -q 'no-new-privileges:true'
}

@test "setup 和 alert 的狀態檔目錄掛在同一個保留的位置" {
    for s in setup alert; do
        service "$s" | grep -qx '      - /share/Container/monitor/zabbix/state:/run/zabbix/state'
    done
}
