#!/usr/bin/env bats

@test "radius 的設定檔、compose 和腳本沒有註解" {
    cd /repo/radius
    found="$(grep -nE '(^|[[:space:]])#([[:space:]]|$)' compose.yaml make-certs.sh test-login.sh conf/clients.conf conf/start.sh conf/wifi-log.sh conf/mods/* conf/policy/* conf/sites/* test/compose.test.yaml test/Dockerfile test/ldap.sh wifi-allow.sh test/notion-fake.py || true)"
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

@test "compose 用 name:tag 加 pull_policy: never,版本固定在 images.lock" {
    cd /repo/radius
    grep -qxF '    image: freeradius/freeradius-server:3.2.11' compose.yaml
    grep -qxF '    pull_policy: never' compose.yaml
    [ "$(awk 'NF {print $1}' images.lock)" = freeradius/freeradius-server:3.2.11 ]
    digest="$(awk 'NF {print $2}' images.lock)"
    grep -qF "freeradius/freeradius-server:3.2.11@$digest" make-certs.sh
}

@test "連 LDAP 時用 LDAP 的 CA 驗證伺服器憑證" {
    cd /repo/radius
    tls="$(awk '/^[[:space:]]*tls[[:space:]]*\{/{f=1} f{print} f&&/^[[:space:]]*\}[[:space:]]*$/{exit}' conf/mods/ldap)"
    echo "$tls"
    grep -q "require_cert = 'demand'" <<<"$tls"
    grep -qF 'ca_file = ${certdir}/ldap/ca.pem' <<<"$tls"
    ! grep -q "require_cert = 'never'" conf/mods/ldap
}

@test "端對端測試用 docker save 的設定 digest 比對 images.lock 的 Image ID(containerd 儲存也適用)" {
    cd /repo/radius
    grep -q 'tar_image_id' test/run.sh
    ! grep -q "{{.Id}}" test/run.sh
}

@test "端對端測試自己指定 LDAP 查詢帳號，不靠 compose.yaml 的預設值" {
    cd /repo/radius/test
    user="$(sed -n 's/^      LDAP_BIND_USER: "\(.*\)"$/\1/p' compose.test.yaml)"
    [ -n "$user" ]
    grep -qF "user $user \"\$READER_PW\"" ldap.sh
    ! grep -qF "LDAP_BIND_USER: \"$user\"" ../compose.yaml
}
