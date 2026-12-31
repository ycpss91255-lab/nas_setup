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

@test "--offline-days 0 寫成不過期(場域主機)" {
    parse_opts --from-deploy --offline-days 0
    write_sssd_conf
    run conf_value pam offline_credentials_expiration
    echo "$output"
    [ "$output" = 0 ]
    [ "$(conf_value domain/example.com cache_credentials)" = true ]
}

@test "--offline-days 寫入指定的天數" {
    parse_opts --from-deploy --offline-days 7
    write_sssd_conf
    [ "$(conf_value pam offline_credentials_expiration)" = 7 ]
}

@test "--offline-days 格式不對、有前導零或大到 sssd 會溢位時停止" {
    for v in abc 007 -1 24856 ""; do
        run bash -c 'source /repo/ldap/install-sssd-ldap.sh; parse_opts --from-deploy --offline-days "$1"' _ "$v"
        echo "$v: $output"
        [ "$status" -ne 0 ]
        grep -q -- '--offline-days 要是' <<< "$output"
    done
    run bash -c 'source /repo/ldap/install-sssd-ldap.sh; parse_opts --from-deploy --offline-days'
    echo "沒給值: $output"
    [ "$status" -ne 0 ]
    grep -q -- '--offline-days 要是' <<< "$output"
}

@test "--offline-days 接受上限 24855" {
    parse_opts --from-deploy --offline-days 24855
    write_sssd_conf
    [ "$(conf_value pam offline_credentials_expiration)" = 24855 ]
}

@test "deploy 模式把 --offline-days 帶給目標機器" {
    run bash -c '
        source /repo/ldap/install-sssd-ldap.sh
        parse_opts --from-deploy --offline-days 0
        SELF=/x/install-sssd-ldap.sh; WORK=/w; T_ROOT=(1); T_HOST=(h)
        r_ssh() { [ "$2" = "umask 077; mktemp -d /tmp/sssd-ldap.XXXXXX" ] && { echo /tmp/sssd-ldap.A1b2C3; return 0; }; echo "CMD: $2"; }
        r_scp() { :; }; drop_rdir() { :; }
        run_on 0'
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q -- '^CMD: .* --offline-days 0' <<< "$output"
}

@test "沒給 --offline-days 時 deploy 不帶這個參數，目標機器用預設 30 天" {
    run bash -c '
        source /repo/ldap/install-sssd-ldap.sh
        parse_opts --from-deploy
        SELF=/x/install-sssd-ldap.sh; WORK=/w; T_ROOT=(1); T_HOST=(h)
        r_ssh() { [ "$2" = "umask 077; mktemp -d /tmp/sssd-ldap.XXXXXX" ] && { echo /tmp/sssd-ldap.A1b2C3; return 0; }; echo "CMD: $2"; }
        r_scp() { :; }; drop_rdir() { :; }
        run_on 0'
    echo "$output"
    [ "$status" -eq 0 ]
    ! grep -q -- '--offline-days' <<< "$output"
}
