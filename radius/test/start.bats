#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"
    export T
    export LDAP_HOST=192.0.2.2 LDAP_BASE_DN=dc=example,dc=com LDAP_BIND_USER=reader WIFI_GROUP=wifi CLIENT_IP=192.0.2.1
    mkdir -p /opt/wifi /etc/freeradius/sites-enabled /etc/freeradius/mods-enabled /etc/freeradius/policy.d "$T/bin"
    cp -r /repo/radius/conf/. /opt/wifi/
    mkdir /opt/wifi/certs /opt/wifi/secrets
    for f in ca.pem server.pem server.key; do echo test > "/opt/wifi/certs/$f"; done
    printf 'reader-pw\n' > /opt/wifi/secrets/ldap_bind_pw
    printf 'shared-secret\n' > /opt/wifi/secrets/radius_secret
    echo 'auth = no' > /etc/freeradius/radiusd.conf
    getent group freerad >/dev/null || groupadd freerad
    printf '#!/bin/sh\nprintf %%s "$LDAP_BIND_PW" > "$T/ldap_bind_pw"\nprintf %%s "$RADIUS_SECRET" > "$T/radius_secret"\n' > "$T/bin/freeradius"
    chmod +x "$T/bin/freeradius"
    PATH="$T/bin:$PATH"
}

teardown() {
    rm -rf "$T" /opt/wifi /etc/freeradius
}

start() { sh /opt/wifi/start.sh; }

@test "密碼檔結尾的換行不算密碼" {
    printf 'shared-secret\r\n' > /opt/wifi/secrets/radius_secret
    start
    [ "$(cat "$T/radius_secret")" = shared-secret ]
    [ "$(cat "$T/ldap_bind_pw")" = reader-pw ]
}

@test "密碼前後的空白保留" {
    printf ' shared secret \n' > /opt/wifi/secrets/radius_secret
    start
    [ "$(cat "$T/radius_secret"; echo .)" = ' shared secret .' ]
}

@test "密碼檔開頭的 UTF-8 BOM 不算密碼" {
    printf '\357\273\277shared-secret\r\n' > /opt/wifi/secrets/radius_secret
    printf '\357\273\277reader-pw\r\n' > /opt/wifi/secrets/ldap_bind_pw
    start
    [ "$(cat "$T/radius_secret")" = shared-secret ]
    [ "$(cat "$T/ldap_bind_pw")" = reader-pw ]
}

@test "密碼檔沒有內容時停止，並說明是哪個檔" {
    for f in ldap_bind_pw radius_secret; do
        cp "/opt/wifi/secrets/$f" "$T/backup"
        for content in '' '\n' '\r\n\r\n' '\357\273\277' '\357\273\277\r\n'; do
            printf "$content" > "/opt/wifi/secrets/$f"
            run start
            [ "$status" -ne 0 ]
            [[ "$output" == *"secrets/$f"* ]]
            [ ! -e "$T/radius_secret" ]
        done
        cp "$T/backup" "/opt/wifi/secrets/$f"
    done
}

@test "沒有密碼檔時停止，並說明是哪個檔" {
    for f in ldap_bind_pw radius_secret; do
        mv "/opt/wifi/secrets/$f" "$T/backup"
        run start
        [ "$status" -ne 0 ]
        [[ "$output" == *"secrets/$f"* ]]
        [ ! -e "$T/radius_secret" ]
        mv "$T/backup" "/opt/wifi/secrets/$f"
    done
}
