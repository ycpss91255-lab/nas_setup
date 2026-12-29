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

@test "sssd.conf 的 [sssd] 只有新舊版本都接受的選項" {
    write_sssd_conf
    run python3 -I - "$SSSD_CONF" <<'PY'
import configparser, sys
c = configparser.ConfigParser(interpolation=None)
c.read(sys.argv[1])
print(";".join(f"{k}={v}" for k, v in sorted(c["sssd"].items())))
PY
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$output" = "domains=example.com;services=nss, pam" ]
}
