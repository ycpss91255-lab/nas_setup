#!/usr/bin/env bats

setup() {
    source /repo/ldap/install-sssd-ldap.sh
    set +u
    TMP="$(mktemp -d)"
    SSSD_CONF="$TMP/sssd.conf"
    STATE_FILE="$TMP/state"
    : > "$STATE_FILE"
    LDAP_HOST=192.0.2.10
    LDAP_PORT=636
    SSSD_DOMAIN=example.com
    BASE_DN=dc=example,dc=com
    USER_BASE="ou=people,$BASE_DN"
    GROUP_BASE="ou=group,$BASE_DN"
    BIND_DN="uid=ldap-reader,$USER_BASE"
    BIND_PW=test-only
    ALLOW_GROUPS=lab-users
}

teardown() { rm -rf "$TMP"; }

conf_value() {
    python3 -I - "$SSSD_CONF" "$1" "$2" <<'PY'
import configparser, sys
c = configparser.ConfigParser(interpolation=None)
c.read(sys.argv[1])
print(c.get(sys.argv[2], sys.argv[3], fallback="(沒有設定)"))
PY
}

@test "離線登入期限是上次線上登入後 30 天" {
    write_sssd_conf
    run conf_value pam offline_credentials_expiration
    echo "$output"
    [ "$output" = 30 ]
    [ "$(conf_value domain/example.com cache_credentials)" = true ]
}

@test "--no-cache-credentials 仍然關閉離線登入" {
    parse_opts --no-cache-credentials
    write_sssd_conf
    [ "$(conf_value domain/example.com cache_credentials)" = false ]
}

@test "每次登入都重新查群組，有執行中的程式也一樣" {
    write_sssd_conf
    run conf_value pam pam_initgroups_scheme
    echo "$output"
    [ "$output" = always ]
}
