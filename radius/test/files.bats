#!/usr/bin/env bats

@test "radius 的設定檔、compose 和腳本沒有註解" {
    cd /repo/radius
    found="$(grep -nE '(^|[[:space:]])#([[:space:]]|$)' compose.yaml make-certs.sh test-login.sh conf/clients.conf conf/start.sh conf/wifi-log.sh conf/mods/* conf/policy/* conf/sites/* test/compose.test.yaml test/Dockerfile test/ldap.sh || true)"
    found="$found$(grep -nE '^[[:space:]]*#([^!]|$)' test/run.sh || true)"
    [ -z "$found" ] || { echo "$found"; false; }
}

@test "make-certs.sh --help 顯示用法和產生的檔案" {
    run bash /repo/radius/make-certs.sh --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"--out"* ]]
    [[ "$output" == *"--renew"* ]]
    [[ "$output" == *ca.key* ]]
    [[ "$output" == *server.pem* ]]
}

@test "帳號存不存在的判斷只放在 control,不會從請求來" {
    grep -qF '%{control:Tmp-String-1}' /repo/radius/conf/policy/wifi
    ! grep -nE '%\{Tmp-String-1\}|request:Tmp-String-1' /repo/radius/conf/policy/wifi
}
