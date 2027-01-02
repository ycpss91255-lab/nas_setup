#!/usr/bin/env bats

load helper

setup() {
    common_setup
    R="$T/repo"; export ONBOARD_ROOT="$R"
    for f in desktop/install-desktop-fixes.sh onboard/hostname.sh onboard/admin-account.sh onboard/remove-tailscale.sh onboard/time-sync.sh onboard/apt-hold.sh onboard/language.sh \
             onboard/verify.sh ldap/fix-local-uid.sh ldap/install-ldap-ca.sh ldap/install-sssd-ldap.sh ldap/install-home-perms.sh ldap/install-nas-folders.sh \
             onboard/docker-engine.sh onboard/docker-gc.sh ldap/install-docker-access.sh ldap/install-rootless-docker.sh syslog/install-syslog.sh onboard/host-audit.sh onboard/host-noise.sh onboard/sshd-log.sh onboard/mdns.sh monitor/client/install-node-exporter.sh; do
        mkdir -p "$R/$(dirname "$f")"
        printf '#!/bin/bash\necho "%s $*" >> %s/log/steps\n' "$f" "$T" > "$R/$f"
    done
    mkdir -p "$R/tools"; cp /repo/tools/images-common.sh "$R/tools/"
    ssh-keygen -q -t ed25519 -N '' -f "$T/key"
    printf 'ca\n' > "$T/ldap-ca.pem"
    cat > "$T/onboard.conf" <<CONF
NAS=nas.example.org
LDAP_DOMAIN=example.org
SCAN_USER=reader
TLS_REQCERT=hard
LDAP_CA=$T/ldap-ca.pem
SUBNET=192.0.2.0/24
ADMIN_USER=opsadmin
ADMIN_PUBKEY=$T/key.pub
SKIP=monitor
CLASS_cluster_ALLOW=grp-a,grp-b
CLASS_cluster_SUDO=grp-a
CONF
}
teardown() { common_teardown; }
h() { bash /repo/onboard/onboard.sh here --config "$T/onboard.conf" --name node-01 --class cluster "$@"; }
steps() { cut -d' ' -f1 "$T/log/steps" 2>/dev/null || true; }

@test "onboard ldapca:有 LDAP_CA 時在 ldap 之前放 CA,ldap 與 verify 都帶入 CA" {
    run h
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(steps | grep -n . | grep -E 'install-ldap-ca|install-sssd-ldap' | cut -d: -f2 | tr '\n' ' ')" = "ldap/install-ldap-ca.sh ldap/install-sssd-ldap.sh " ]
    grep -q "^ldap/install-ldap-ca.sh install --ca $T/ldap-ca.pem --reqcert hard --nas nas.example.org" "$T/log/steps"
    grep '^ldap/install-sssd-ldap.sh' "$T/log/steps" | grep -q -- '--tls-reqcert hard --tls-cacert /etc/ssl/nas-ldap-ca.pem'
    grep '^onboard/verify.sh' "$T/log/steps" | grep -q -- '--ldap-ca'
}

@test "onboard ldapca:here 模式 --ldap-ca 優先於設定檔" {
    printf 'other\n' > "$T/other.pem"
    h --ldap-ca "$T/other.pem"
    grep -q "^ldap/install-ldap-ca.sh install --ca $T/other.pem " "$T/log/steps"
}

@test "onboard ldapca:沒有 LDAP_CA 時不做這一步、不帶 CA" {
    sed -i '/^LDAP_CA=/d' "$T/onboard.conf"
    run h
    echo "$output"
    [ "$status" -eq 0 ]
    ! grep -q install-ldap-ca "$T/log/steps" || false
    ! grep -q -- '--tls-cacert' "$T/log/steps" || false
    ! grep '^onboard/verify.sh' "$T/log/steps" | grep -q -- '--ldap-ca'
}

@test "onboard ldapca:有 LDAP_CA 但 TLS_REQCERT 不是 demand 或 hard 時停止" {
    sed -i 's/^TLS_REQCERT=.*/TLS_REQCERT=allow/' "$T/onboard.conf"
    run h
    [ "$status" -ne 0 ]
    [[ "$output" == *TLS_REQCERT* ]]
    [ ! -e "$T/log/steps" ]
}

@test "onboard ldapca:LDAP_CA 讀不到時停止" {
    sed -i "s|^LDAP_CA=.*|LDAP_CA=$T/none.pem|" "$T/onboard.conf"
    run h
    [ "$status" -ne 0 ]
    [ ! -e "$T/log/steps" ]
}

@test "onboard ldapca:遠端模式把 CA 複製到目標機器並交給 here" {
    stub ssh 'for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; "cat > /tmp/onboard.rd/ldap-ca.pem") cat > '"$T"'/sent-ca; exit 0 ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01
    echo "$output"
    cmp "$T/ldap-ca.pem" "$T/sent-ca"
    calls | grep 'onboard/onboard.sh here' | grep -q -- '--ldap-ca /tmp/onboard.rd/ldap-ca.pem'
}

@test "onboard ldapca:--from ldapca 可以只重做這一步" {
    run h --from ldapca --until ldapca
    [ "$status" -eq 0 ]
    [ "$(steps)" = ldap/install-ldap-ca.sh ]
}

@test "onboard ldapca:複製到目標機器的 tar 不含私鑰" {
    mkdir -p "$R/ldap/certs"; printf 'k\n' > "$R/ldap/certs/ca.key"; printf 'k\n' > "$R/ldap/certs/server.key"
    stub ssh 'for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; "tar -xf"*) tar -tf - > '"$T"'/tarlist; exit 0 ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01
    echo "$output"
    grep -q 'ldap/install-ldap-ca.sh' "$T/tarlist"
    grep -qx desktop/install-desktop-fixes.sh "$T/tarlist"
    ! grep -q '\.key$' "$T/tarlist"
}

@test "onboard ldapca:沒有 LDAP_CA 時 TLS_REQCERT=allow 也停止" {
    sed -i '/^LDAP_CA=/d; s/^TLS_REQCERT=.*/TLS_REQCERT=allow/' "$T/onboard.conf"
    run h
    [ "$status" -ne 0 ]
    [[ "$output" == *TLS_REQCERT* ]]
    [ ! -e "$T/log/steps" ]
}

@test "onboard ldapca:沒有 LDAP_CA、目標機器也沒有實驗室 CA 時第一步之前就停止" {
    sed -i '/^LDAP_CA=/d' "$T/onboard.conf"
    ONBOARD_LAB_CA="$T/none.pem" run h
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$T/none.pem"* ]]
    [ ! -e "$T/log/steps" ]
}

@test "onboard ldapca:沒有實驗室 CA 但不做 ldap 步驟時照常執行" {
    sed -i '/^LDAP_CA=/d' "$T/onboard.conf"
    ONBOARD_LAB_CA="$T/none.pem" run h --until uid
    [ "$status" -eq 0 ]
}

@test "onboard ldapca:遠端模式目標機器沒有實驗室 CA 時，動手之前就停止" {
    sed -i '/^LDAP_CA=/d' "$T/onboard.conf"
    stub ssh 'for a; do case "$a" in "test -r /etc/ssl/nas-ldap-ca.pem") exit 1 ;; *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    for login in "" other; do
        run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 ${login:+--login "$login"}
        echo "$output"
        [ "$status" -ne 0 ]
        [[ "$output" == */etc/ssl/nas-ldap-ca.pem* ]]
    done
    ! calls | grep -qE 'tar -xf|mktemp|onboard.sh here' || false
}

@test "onboard ldapca:有 LDAP_CA 但跳過 ldapca 且目標沒有實驗室 CA 時第一步之前就停止" {
    ONBOARD_LAB_CA="$T/none.pem" run h --skip ldapca
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$T/none.pem"* ]]
    [ ! -e "$T/log/steps" ]
}
