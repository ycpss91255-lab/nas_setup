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
    run mk --dns nas.example.org,nas --ip 10.0.0.10,127.0.0.1
    echo "$output"
    [ "$status" -eq 0 ]
    for f in ca.key ca.pem server.key server.pem; do [ -s "$OUT/$f" ]; done
    [ "$(san)" = "DNS:nas.example.org,DNS:nas,IPAddress:10.0.0.10,IPAddress:127.0.0.1" ]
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
    run mk --ip 10.0.0.10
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
    mk --dns nas.example.org --ip 10.0.0.10
    ca="$(sha256sum < "$OUT/ca.pem")"; old="$(sha256sum < "$OUT/server.pem")"
    run mk --renew
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(sha256sum < "$OUT/ca.pem")" = "$ca" ]
    [ "$(sha256sum < "$OUT/server.pem")" != "$old" ]
    [ "$(san)" = "DNS:nas.example.org,IPAddress:10.0.0.10" ]
    openssl verify -CAfile "$OUT/ca.pem" "$OUT/server.pem"
}

@test "make-ldap-ca:--renew 可以改 SAN" {
    mk --dns nas.example.org --permit-dns example.org,nas --permit-ip 10.0.0.0/8,127.0.0.0/8
    mk --renew --dns nas.example.org,nas --ip 10.0.0.10
    [ "$(san)" = "DNS:nas.example.org,DNS:nas,IPAddress:10.0.0.10" ]
}

@test "make-ldap-ca:--renew 只給 --dns 時保留原本的 IP,只給 --ip 時保留原本的名稱" {
    mk --dns nas.example.org --ip 10.0.0.10,127.0.0.1 --permit-dns example.org,nas --permit-ip 10.0.0.0/8,127.0.0.0/8
    mk --renew --dns nas.example.org,nas
    [ "$(san)" = "DNS:nas.example.org,DNS:nas,IPAddress:10.0.0.10,IPAddress:127.0.0.1" ]
    mk --renew --ip 10.0.0.11,127.0.0.1
    [ "$(san)" = "DNS:nas.example.org,DNS:nas,IPAddress:10.0.0.11,IPAddress:127.0.0.1" ]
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

vfy() { openssl verify -CAfile "$OUT/ca.pem" -purpose sslserver "$@" "$OUT/server.pem"; }
nc() { openssl x509 -in "$OUT/ca.pem" -noout -ext nameConstraints; }

@test "make-ldap-ca:CA 有 critical 名稱限制,預設只准 --dns 的名稱、--ip 的位址與回送網段" {
    mk --dns nas.example.org,nas --ip 10.1.2.3,127.0.0.1
    openssl x509 -in "$OUT/ca.pem" -noout -text | grep -q 'X509v3 Name Constraints: critical'
    nc
    nc | grep -q 'DNS:nas.example.org'
    nc | grep -q 'IP:10.1.2.3/255.255.255.255'
    nc | grep -q 'IP:127.0.0.0/255.0.0.0'
    run mk --renew --ip 10.1.2.4
    [ "$status" -ne 0 ]
}

@test "make-ldap-ca:沒給 --ip 時,IP 仍受限制" {
    mk --dns nas.example.org
    run mk --renew --ip 10.1.2.3
    [ "$status" -ne 0 ]
}

@test "make-ldap-ca:--permit-ip 網段內換網段只改 IP 就能換發" {
    mk --dns nas-1.lab.example,nas,ip.alias.nas,localhost --ip 10.1.2.3,127.0.0.1 --permit-dns lab.example,nas,nas-1,localhost --permit-ip 10.0.0.0/8,172.16.0.0/12,127.0.0.0/8
    nc | grep -q 'IP:172.16.0.0/255.240.0.0'
    mk --renew --dns other.lab.example,nas --ip 172.20.1.2,127.0.0.1
    mk --renew --ip 10.200.7.7,127.0.0.1
    vfy -verify_ip 10.200.7.7
}

@test "make-ldap-ca:限制以外的名稱與公開 IP 換發不出來,原本的伺服器憑證不變" {
    mk --dns nas.lab.example --permit-dns lab.example --permit-ip 10.0.0.0/8,172.16.0.0/12
    old="$(sha256sum < "$OUT/server.pem")"
    for args in "--dns www.example.com" "--dns nas.lab.example,evillab.example" "--ip 8.8.8.8" "--ip 172.32.0.1"; do
        run mk --renew $args
        echo "$args: $output"
        [ "$status" -ne 0 ]
        [ "$(sha256sum < "$OUT/server.pem")" = "$old" ]
    done
}

@test "make-ldap-ca:--ca-name 設定 CA 名稱" {
    mk --dns nas.example.org --ca-name "Lab CA 2"
    [ "$(openssl x509 -in "$OUT/ca.pem" -noout -subject -nameopt RFC2253)" = "subject=CN=Lab CA 2" ]
}

@test "make-ldap-ca:--permit-dns、--permit-ip、--ca-name 格式不對或和 --renew 一起給時停止" {
    run mk --dns nas.example.org --permit-dns 'a b'
    [ "$status" -ne 0 ]
    run mk --dns nas.example.org --permit-ip 10.0.0.0
    [ "$status" -ne 0 ]
    run mk --dns nas.example.org --permit-ip 10.0.0.0/33
    [ "$status" -ne 0 ]
    run mk --dns nas.example.org --ca-name 'x/O=y'
    [ "$status" -ne 0 ]
    [ ! -e "$OUT/ca.key" ]
    mk --dns nas.example.org
    run mk --renew --permit-dns example.org
    [ "$status" -ne 0 ]
}

@test "make-ldap-ca:--permit-dns、--permit-ip 含換行時停止,不建出沒有限制的 CA" {
    run mk --dns nas.example.org --permit-ip $'\n10.0.0.0/8'
    [ "$status" -ne 0 ]
    run mk --dns nas.example.org --permit-dns $'\nexample.org'
    [ "$status" -ne 0 ]
    [ ! -e "$OUT/ca.key" ]
}
