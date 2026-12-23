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
