#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    SETUP_DONE=1
    T="$(mktemp -d)"
    OUT="$T/ca"
    mkdir "$T/bin"
    cat > "$T/bin/docker" <<'STUB'
#!/bin/bash
if [ "$1" = info ]; then
    [ "$2 $3" = '-f {{.SecurityOptions}}' ] || { echo "unexpected info args: $*" >&2; exit 1; }
    [ "${FAKE_INFO_FAIL:-0}" = 1 ] && { echo 'Cannot connect to the Docker daemon' >&2; exit 1; }
    [ "${FAKE_ROOTLESS:-0}" = 1 ] && echo '[name=seccomp,profile=builtin name=rootless name=cgroupns]' || echo '[name=seccomp,profile=builtin]'
    exit 0
fi
vars=()
while [ $# -gt 0 ]; do
    case "$1" in
        -u) echo "$2" > "$DOCKER_USER_LOG"; shift 2 ;;
        -e) vars+=("$2"); shift 2 ;;
        -v) rm -f /out; ln -s "${2%%:*}" /out; shift 2 ;;
        -c) script="$2"; shift 2 ;;
        *) shift ;;
    esac
done
exec env "${vars[@]}" sh -c "$script"
STUB
    chmod +x "$T/bin/docker"
    PATH="$T/bin:$PATH"
    export DOCKER_USER_LOG="$T/docker-user"
}

teardown() {
    [ -n "${SETUP_DONE:-}" ] || return 0
    rm -rf "$T" /out
}

mk() { bash /repo/ldap/make-ldap-ca.sh --out "$OUT" "$@"; }
san() { openssl x509 -in "$OUT/server.pem" -noout -ext subjectAltName | tail -n +2 | tr -d ' '; }

fake_id() {
    printf '#!/bin/bash\ncase "$1" in -u|-g) echo 1000000 ;; *) exec /usr/bin/id "$@" ;; esac\n' > "$T/bin/id"
    chmod +x "$T/bin/id"
}

@test "make-ldap-ca:產生 CA 與伺服器憑證，名稱與 IP 都寫進 SAN 並通過驗證" {
    run mk --dns nas.example.org,nas --ip 192.0.2.10,127.0.0.1
    echo "$output"
    [ "$status" -eq 0 ]
    for f in ca.key ca.pem server.key server.pem; do [ -s "$OUT/$f" ]; done
    [ "$(san)" = "DNS:nas.example.org,DNS:nas,IPAddress:192.0.2.10,IPAddress:127.0.0.1" ]
    openssl verify -CAfile "$OUT/ca.pem" -purpose sslserver -verify_hostname nas.example.org "$OUT/server.pem"
    openssl verify -CAfile "$OUT/ca.pem" -purpose sslserver -verify_ip 127.0.0.1 "$OUT/server.pem"
    ! openssl verify -CAfile "$OUT/ca.pem" -purpose sslserver -verify_hostname other.example.org "$OUT/server.pem"
}

@test "make-ldap-ca:私鑰 600、資料夾 700,伺服器私鑰是 PKCS#8" {
    mk --dns nas.example.org
    [ "$(stat -c %a "$OUT")" = 700 ]
    [ "$(stat -c %a "$OUT/ca.key")" = 600 ]
    [ "$(stat -c %a "$OUT/server.key")" = 600 ]
    [ "$(stat -c %a "$OUT/ca.pem")" = 644 ]
    head -1 "$OUT/server.key" | grep -qx -- '-----BEGIN PRIVATE KEY-----'
}

@test "make-ldap-ca:CA 10 年、是 CA,伺服器憑證不是 CA 且只給伺服器用" {
    mk --dns nas.example.org
    openssl x509 -in "$OUT/ca.pem" -noout -ext basicConstraints | grep -q 'CA:TRUE'
    openssl x509 -in "$OUT/ca.pem" -noout -checkend $((3649*86400))
    run openssl x509 -in "$OUT/ca.pem" -noout -checkend $((3651*86400))
    [ "$status" -ne 0 ]
    openssl x509 -in "$OUT/server.pem" -noout -ext basicConstraints | grep -q 'CA:FALSE'
    openssl x509 -in "$OUT/server.pem" -noout -ext extendedKeyUsage | grep -q 'TLS Web Server Authentication'
    [ "$(openssl x509 -in "$OUT/server.pem" -noout -subject -nameopt RFC2253)" = "subject=CN=nas.example.org" ]
}

@test "make-ldap-ca:CA 名稱和 Wi-Fi 的 CA 不同" {
    mk --dns nas.example.org
    ! openssl x509 -in "$OUT/ca.pem" -noout -subject | grep -qi 'radius'
}

@test "make-ldap-ca:沒給 --dns 時停止" {
    run mk --ip 192.0.2.10
    [ "$status" -ne 0 ]
    [[ "$output" == *--dns* ]]
    [ ! -e "$OUT/ca.key" ]
}

@test "make-ldap-ca:名稱或 IP 格式不對時停止" {
    run mk --dns 'bad name'
    [ "$status" -ne 0 ]
    run mk --dns nas.example.org --ip 300.1.1.1
    [ "$status" -ne 0 ]
    run mk --dns nas.example.org --ip nas
    [ "$status" -ne 0 ]
}

@test "make-ldap-ca:已有檔案時不覆蓋" {
    mk --dns nas.example.org
    before="$(sha256sum "$OUT/ca.key")"
    run mk --dns nas.example.org
    [ "$status" -ne 0 ]
    [ "$(sha256sum "$OUT/ca.key")" = "$before" ]
}

@test "make-ldap-ca:--renew 沿用 CA,換發的憑證沿用原本的 SAN" {
    mk --dns nas.example.org --ip 192.0.2.10
    ca="$(sha256sum < "$OUT/ca.pem")"; old="$(sha256sum < "$OUT/server.pem")"
    run mk --renew
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(sha256sum < "$OUT/ca.pem")" = "$ca" ]
    [ "$(sha256sum < "$OUT/server.pem")" != "$old" ]
    [ "$(san)" = "DNS:nas.example.org,IPAddress:192.0.2.10" ]
    openssl verify -CAfile "$OUT/ca.pem" "$OUT/server.pem"
}

@test "make-ldap-ca:--renew 可以改 SAN" {
    mk --dns nas.example.org
    mk --renew --dns nas.example.org,nas --ip 192.0.2.10
    [ "$(san)" = "DNS:nas.example.org,DNS:nas,IPAddress:192.0.2.10" ]
}

@test "make-ldap-ca:--renew 只給 --dns 時保留原本的 IP,只給 --ip 時保留原本的名稱" {
    mk --dns nas.example.org --ip 192.0.2.10,127.0.0.1
    mk --renew --dns nas.example.org,nas
    [ "$(san)" = "DNS:nas.example.org,DNS:nas,IPAddress:192.0.2.10,IPAddress:127.0.0.1" ]
    mk --renew --ip 192.0.2.11,127.0.0.1
    [ "$(san)" = "DNS:nas.example.org,DNS:nas,IPAddress:192.0.2.11,IPAddress:127.0.0.1" ]
}

@test "make-ldap-ca:--renew 沒有 CA 時停止" {
    run mk --renew --dns nas.example.org
    [ "$status" -ne 0 ]
    [ ! -e "$OUT/server.pem" ]
}

@test "make-ldap-ca:--help 說明 ca.key 不能上傳" {
    run bash /repo/ldap/make-ldap-ca.sh --help
    [ "$status" -eq 0 ]
    [[ "$output" == *ca.key* ]]
    [[ "$output" == *--renew* ]]
}

@test "make-ldap-ca:一般 docker 時容器用執行者的 uid:gid" {
    fake_id
    mk --dns ldap
    [ "$(cat "$DOCKER_USER_LOG")" = 1000000:1000000 ]
}

@test "make-ldap-ca:rootless docker 時容器用 0:0(對應回執行者)" {
    fake_id; FAKE_ROOTLESS=1 mk --dns ldap
    [ "$(cat "$DOCKER_USER_LOG")" = 0:0 ]
    [ -s "$OUT/server.pem" ]
}

@test "make-ldap-ca:連不到 docker(docker info 失敗)時停止，不啟動容器" {
    FAKE_INFO_FAIL=1 run mk --dns ldap
    [ "$status" -ne 0 ]
    [[ "$output" == *docker* ]]
    [ ! -e "$DOCKER_USER_LOG" ]
    [ ! -e "$OUT/server.pem" ]
}

short_ca() {
    mkdir "$OUT"
    openssl req -x509 -newkey rsa:2048 -nodes -days "$1" -subj /CN=Test \
        -keyout "$OUT/ca.key" -out "$OUT/ca.pem" -addext basicConstraints=critical,CA:TRUE
}

expiry() {
    date -u -d "$(openssl x509 -in "$OUT/$1.pem" -noout -enddate | cut -d= -f2)" +%s
}

@test "make-ldap-ca:換發最多用到 CA 剩下的完整天數" {
    short_ca 120
    mk --renew --dns nas.example.test
    [ "$(expiry server)" -le "$(expiry ca)" ]
    openssl x509 -in "$OUT/server.pem" -noout -checkend $((118*86400))
}

@test "make-ldap-ca:換發時剛好滿整數天，下一秒才簽發也不超過 CA 期限" {
    short_ca 120
    local now
    now=$(($(expiry ca) - 120*86400))
    printf '#!/bin/bash\n[ "$*" != +%%s ] || { echo %s; exit; }\nexec /usr/bin/date "$@"\n' "$now" > "$T/bin/date"
    chmod +x "$T/bin/date"
    sleep 1
    mk --renew --dns nas.example.test
    [ "$(expiry server)" -le "$(expiry ca)" ]
}

@test "make-ldap-ca:CA 剩不到 90 天時要求重建，保留原本的憑證" {
    short_ca 89
    cp "$OUT/ca.pem" "$OUT/server.pem"
    run mk --renew --dns nas.example.test
    [ "$status" -ne 0 ]
    [[ "$output" == *90*新*CA* ]]
    cmp "$OUT/ca.pem" "$OUT/server.pem"
}

@test "make-ldap-ca:CA 剩 91 天仍能換發，伺服器憑證不超過 CA 期限" {
    short_ca 91
    sleep 1
    mk --renew --dns nas.example.test
    [ "$(expiry server)" -le "$(expiry ca)" ]
    openssl verify -CAfile "$OUT/ca.pem" "$OUT/server.pem"
}
