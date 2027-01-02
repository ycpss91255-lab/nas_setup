#!/usr/bin/env bats

load helper

setup() {
    common_setup
    stub ldapsearch 'echo "LDAPTLS_CACERT=${LDAPTLS_CACERT-<unset>} LDAPTLS_REQCERT=$LDAPTLS_REQCERT" >> "$T/log/env"'
    printf 'x\n' > "$T/ca.pem"
}
teardown() { common_teardown; }

src() {
    bash -c 'source /repo/ldap/install-sssd-ldap.sh; SSSD_CONF="$T/sssd.conf"; STATE_FILE="$T/state"; backup() { :; }; chown() { :; }; install() { :; }; '"$1"
}

@test "install-sssd-ldap:--tls-reqcert 接受 hard" {
    run src 'parse_opts --from-deploy --tls-reqcert hard; echo "$TLS_REQCERT"'
    [ "$status" -eq 0 ]
    [ "${lines[-1]}" = hard ]
}

@test "install-sssd-ldap:--tls-cacert 寫進 sssd.conf" {
    run src 'parse_opts --from-deploy --tls-reqcert hard --tls-cacert "$T/ca.pem"; set_domain example.org; LDAP_HOST=nas.example.org; write_sssd_conf'
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx "ldap_tls_cacert = $T/ca.pem" "$T/sssd.conf"
    grep -qx 'ldap_tls_reqcert = hard' "$T/sssd.conf"
}

@test "install-sssd-ldap:什麼都沒給時寫 hard 與實驗室 CA" {
    src 'NAS_LDAP_CA="$T/ca.pem"; parse_opts --from-deploy; keep_tls; set_domain example.org; LDAP_HOST=nas.example.org; write_sssd_conf'
    grep -qx "ldap_tls_cacert = $T/ca.pem" "$T/sssd.conf"
    grep -qx 'ldap_tls_reqcert = hard' "$T/sssd.conf"
}

@test "install-sssd-ldap:只給 --tls-reqcert demand 時仍寫 ldap_tls_cacert" {
    src 'NAS_LDAP_CA="$T/ca.pem"; parse_opts --from-deploy --tls-reqcert demand; keep_tls; set_domain example.org; LDAP_HOST=nas.example.org; write_sssd_conf'
    grep -qx "ldap_tls_cacert = $T/ca.pem" "$T/sssd.conf"
    grep -qx 'ldap_tls_reqcert = demand' "$T/sssd.conf"
}

@test "install-sssd-ldap:不接受 never、allow、try" {
    for m in never allow try; do
        run src "parse_opts --from-deploy --tls-reqcert $m"
        [ "$status" -ne 0 ]
        [[ "$output" == *--tls-reqcert* ]]
    done
}

@test "install-sssd-ldap:--tls-cacert 的檔案不存在時停止" {
    run src 'parse_opts --from-deploy --tls-cacert "$T/none.pem"; check_tls_cacert "$TLS_CACERT"'
    [ "$status" -ne 0 ]
}

@test "install-sssd-ldap:查詢 NAS 時用 --tls-cacert 的 CA" {
    src 'parse_opts --from-deploy --tls-reqcert hard --tls-cacert "$T/ca.pem"; LDAP_HOST=nas.example.org; ldap_query_as uid=r pw -b dc=x'
    grep -qx "LDAPTLS_CACERT=$T/ca.pem LDAPTLS_REQCERT=hard" "$T/log/env"
}

@test "install-sssd-ldap:沒給 --tls-cacert 時查詢用 hard 與實驗室 CA" {
    src 'NAS_LDAP_CA="$T/ca.pem"; parse_opts --from-deploy; LDAP_HOST=nas.example.org; ldap_query_as uid=r pw -b dc=x'
    grep -qx "LDAPTLS_CACERT=$T/ca.pem LDAPTLS_REQCERT=hard" "$T/log/env"
}

@test "install-sssd-ldap:管理電腦可用 LDAPTLS_CACERT 指定 CA" {
    LDAPTLS_CACERT="$T/pc.pem" src 'parse_opts --from-deploy; LDAP_HOST=nas.example.org; ldap_query_as uid=r pw -b dc=x'
    grep -qx "LDAPTLS_CACERT=$T/pc.pem LDAPTLS_REQCERT=hard" "$T/log/env"
}

@test "install-sssd-ldap:deploy 的電腦沒有實驗室 CA 時在查詢前停止" {
    run src 'NAS_LDAP_CA="$T/none.pem"; INSTALL_ALL_SECRETS="$T/none" deploy_tool --nas 192.0.2.10 --domain example.org'
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$T/none.pem"* ]]
    [ ! -e "$T/log/env" ]
}

@test "install-sssd-ldap:deploy 模式不接受 --tls-cacert(路徑是目標機器上的)" {
    run src 'parse_opts --tls-cacert /nonexistent/ca.pem; deploy_tool --tls-cacert /nonexistent/ca.pem'
    [ "$status" -ne 0 ]
    [[ "$output" == *install-ldap-ca.sh* ]]
}

@test "install-sssd-ldap:已裝 LDAP CA 而沒給 --tls-reqcert 時沿用 hard 與 CA" {
    run src 'NAS_LDAP_CA="$T/ca.pem"; parse_opts --from-deploy; keep_tls; echo "$TLS_REQCERT $TLS_CACERT"'
    echo "$output"
    [ "${lines[-1]}" = "hard $T/ca.pem" ]
}

mkca() {
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$1" -keyout "$T/$1.key" -out "$T/$1.pem" \
        -addext basicConstraints=critical,CA:TRUE >/dev/null 2>&1
}

start_nas() {
    mkca lab; mkca other
    openssl req -newkey rsa:2048 -nodes -subj /CN=nas -keyout "$T/nas.key" -out "$T/nas.csr" >/dev/null 2>&1
    printf 'subjectAltName=IP:127.0.0.1\n' > "$T/ext"
    openssl x509 -req -in "$T/nas.csr" -CA "$T/lab.pem" -CAkey "$T/lab.key" -CAcreateserial -days 2 \
        -extfile "$T/ext" -out "$T/nas.pem" >/dev/null 2>&1
    PORT=$((20000 + RANDOM % 20000)); export PORT
    openssl s_server -accept "127.0.0.1:$PORT" -cert "$T/nas.pem" -key "$T/nas.key" -www >/dev/null 2>&1 3>&- &
    SERVER=$!
    for _ in $(seq 50); do (: </dev/tcp/127.0.0.1/"$PORT") 2>/dev/null && break; sleep 0.1; done
}

tool() {
    src 'NAS_LDAP_CA="$T/lab.pem"; LDAP_PORT=$PORT; STATE_DIR="$T/statedir"
         apt_q() { echo "apt $*" >> "$T/log/apt"; exit 7; }
         install_tool --nas 127.0.0.1 --domain example.org '"$*"
}

refused() {
    echo "$output"
    [ "$status" -ne 0 ] && [ "$status" -ne 7 ] && [ ! -e "$T/log/apt" ] && [ ! -e "$T/sssd.conf" ] && [ ! -e "$T/statedir" ]
}

@test "install-sssd-ldap:正確的實驗室 CA 通過檢查，才開始安裝" {
    start_nas
    run tool
    kill "$SERVER"
    echo "$output"
    [ "$status" -eq 7 ]
    grep -qx 'apt update' "$T/log/apt"
}

@test "install-sssd-ldap:沒有實驗室 CA 時停止，沒有跑 apt" {
    start_nas
    rm "$T/lab.pem"
    run tool
    kill "$SERVER"
    refused
    [[ "$output" == *"$T/lab.pem"* ]]
}

@test "install-sssd-ldap:CA 簽不出 NAS 憑證時停止，沒有跑 apt" {
    start_nas
    run tool --tls-cacert '"$T/other.pem"'
    kill "$SERVER"
    refused
    [[ "$output" == *"$T/other.pem"* ]]
}
