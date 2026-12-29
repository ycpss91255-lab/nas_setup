#!/usr/bin/env bats

setup() {
    [ -f "${RADIUS_TEST_DOCKERENV:-/.dockerenv}" ] || skip "只在測試容器裡跑"
    [ ! -e /out ] && [ ! -L /out ] || skip "/out 已經存在，不動它"
    T="$(mktemp -d)"
    OUT="$T/certs"
    export REAL_OPENSSL
    REAL_OPENSSL="$(command -v openssl)"
    mkdir "$T/bin"
    cat > "$T/bin/docker" <<'EOF'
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
EOF
    cat > "$T/bin/openssl" <<'EOF'
#!/bin/bash
if [ -n "${FAIL_ON:-}" ] && [[ " $* " == *" $FAIL_ON "* ]]; then
    echo "openssl 故障測試" >&2
    exit 1
fi
exec "$REAL_OPENSSL" "$@"
EOF
    cat > "$T/bin/mv" <<'EOF'
#!/bin/bash
if [ -n "${FAIL_MV:-}" ] && [[ "${!#}" == server.pem ]] && [ ! -e "$FAIL_MV_DONE" ]; then
    touch "$FAIL_MV_DONE"
    exit 1
fi
exec /bin/mv "$@"
EOF
    export FAIL_MV_DONE="$T/mv-failed"
    chmod +x "$T/bin/"*
    PATH="$T/bin:$PATH"
    export DOCKER_USER_LOG="$T/docker-user"
    SETUP_DONE=1
}

teardown() {
    [ "${SETUP_DONE:-}" = 1 ] || return 0
    case "${T:-}" in
        /tmp/tmp.*) ;;
        *) return 0 ;;
    esac
    [ ! -L /out ] || case "$(readlink /out)" in "$T"/*) rm -f /out ;; esac
    rm -rf "$T"
}

certs() { bash /repo/radius/make-certs.sh --out "$OUT" "$@"; }
name() { openssl x509 -in "$OUT/server.pem" -noout -ext subjectAltName | sed -n 's/.*DNS://p'; }
pair_matches() {
    [ "$(openssl x509 -in "$OUT/server.pem" -noout -pubkey)" = "$(openssl pkey -in "$OUT/server.key" -pubout)" ]
}
state() { (cd "$OUT" && sha256sum ./*); }

fake_id() {
    printf '#!/bin/bash\ncase "$1" in -u|-g) echo 1000000 ;; *) exec /usr/bin/id "$@" ;; esac\n' > "$T/bin/id"
    chmod +x "$T/bin/id"
}

@test "產生的伺服器憑證由 CA 簽發，名稱、用途、私鑰都正確" {
    certs --name radius.example.com
    openssl verify -CAfile "$OUT/ca.pem" -purpose sslserver -verify_hostname radius.example.com "$OUT/server.pem"
    pair_matches
}

@test "換發後 CA 不變，伺服器憑證是新的" {
    certs
    ca="$(sha256sum < "$OUT/ca.pem")"
    old="$(sha256sum < "$OUT/server.pem")"
    certs --renew
    [ "$ca" = "$(sha256sum < "$OUT/ca.pem")" ]
    [ "$old" != "$(sha256sum < "$OUT/server.pem")" ]
    pair_matches
}

@test "換發時簽發失敗，原本的憑證和私鑰都不變，也不留下多的檔案" {
    certs
    before="$(state)"
    FAIL_ON=-req run certs --renew
    [ "$status" -ne 0 ]
    [ "$before" = "$(state)" ]
    [ "$(ls -A "$OUT" | wc -l)" -eq 4 ]
}

@test "新檔案換到一半失敗，會還原成原本的憑證和私鑰" {
    certs
    before="$(state)"
    FAIL_MV=1 run certs --renew
    [ "$status" -ne 0 ]
    [ "$before" = "$(state)" ]
    [ "$(ls -A "$OUT" | wc -l)" -eq 4 ]
}

@test "第一次產生失敗後可以直接重跑" {
    FAIL_ON=-req run certs
    [ "$status" -ne 0 ]
    certs
    pair_matches
}

@test "換發不加 --name 時沿用原本的自訂名稱" {
    certs --name radius.example.com
    certs --renew
    [ "$(name)" = radius.example.com ]
}

@test "換發指定不同的名稱時停止，不改檔案" {
    certs --name radius.example.com
    before="$(state)"
    run certs --renew --name other.example.com
    [ "$status" -ne 0 ]
    [[ "$output" == *radius.example.com* ]]
    [ "$before" = "$(state)" ]
}

@test "CA 和私鑰不成對時，換發停止，不改檔案" {
    certs
    openssl genrsa -out "$OUT/ca.key" 2048
    before="$(state)"
    run certs --renew
    [ "$status" -ne 0 ]
    [ "$before" = "$(state)" ]
}

@test "openssl 失敗時看得到錯誤訊息" {
    FAIL_ON=-req run certs
    [ "$status" -ne 0 ]
    [[ "$output" == *"openssl 故障測試"* ]]
}

@test "CA 不能再簽發下一層 CA" {
    certs
    openssl x509 -in "$OUT/ca.pem" -noout -ext basicConstraints | grep -q 'pathlen:0'
}

@test "私鑰只有自己能讀" {
    certs
    [ "$(stat -c %a "$OUT/ca.key" "$OUT/server.key" | sort -u)" = 600 ]
}

@test "setup 跳過時,teardown 不動真實位置的 /out" {
    teardown
    unset SETUP_DONE
    mkdir -p /out
    echo keep > /out/sentinel
    outside="$(unset SETUP_DONE T; RADIUS_TEST_DOCKERENV=/nonexistent; skip() { echo "skip: $*"; exit 0; }; setup)" || true
    (unset SETUP_DONE T; teardown) || true
    existing="$(unset SETUP_DONE T; skip() { echo "skip: $*"; exit 0; }; setup)" || true
    (unset SETUP_DONE T; teardown) || true
    echo "$outside / $existing"
    [ "$outside" = "skip: 只在測試容器裡跑" ]
    [ "$existing" = "skip: /out 已經存在，不動它" ]
    echo "/out: $(ls -A /out 2>&1 | tr '\n' ' ')"
    [ "$(cat /out/sentinel)" = keep ]
    [ "$(ls -A /out)" = sentinel ]
    rm -rf /out
}

@test "一般 docker:容器用執行者的 uid:gid" {
    fake_id
    certs
    [ "$(cat "$DOCKER_USER_LOG")" = 1000000:1000000 ]
}

@test "rootless docker:容器用 0:0(對應回執行者),不用超出 userns 範圍的 uid" {
    fake_id; FAKE_ROOTLESS=1 certs
    [ "$(cat "$DOCKER_USER_LOG")" = 0:0 ]
    [ -s "$OUT/server.pem" ]
}

@test "連不到 docker(docker info 失敗)時停止，不啟動容器" {
    FAKE_INFO_FAIL=1 run certs
    [ "$status" -ne 0 ]
    [[ "$output" == *docker* ]]
    [ ! -e "$DOCKER_USER_LOG" ]
    [ ! -e "$OUT/server.pem" ]
}
