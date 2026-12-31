setup() {
    export T="$BATS_TEST_TMPDIR" PATH="$BATS_TEST_DIRNAME:$PATH"
    cd "$T"
    tool="$BATS_TEST_DIRNAME/../cutover.sh"
    touch mode hosts
    python3 "$BATS_TEST_DIRNAME/fake-nas.py" 3>&- &
    server=$!
    for i in {1..100}; do [ ! -s port ] || break; sleep .03; done
    [ -s port ]
    echo pw+xyz > pw
    chmod 600 pw
    cp "$BATS_TEST_DIRNAME/../cutover.conf.example" conf
    cat >> conf <<CFG
NAS_WEB=http://127.0.0.1:$(cat port)
NAS_USER=owner
NAS_PW_FILE=$T/pw
SUDO_PW_FILE=$T/pw
BACKUP_DIR=$T/backups
CFG
}

teardown() {
    kill "$server" || true
    wait "$server" || true
}

@test "單獨執行 preflight 檢查 hosts 目錄權限，不建立交易或寫入 NAS" {
    run "$tool" --config conf preflight
    echo "$output"
    [ "$status" = 0 ]
    [[ "$output" == *"SIM OK"* ]]
    grep -Fq 'test -w "$(dirname "$1")"' ssh.log
    [ ! -e calls ]
    [ ! -e backups ]
    [ ! -e writes ]
}

@test "單獨執行 preflight 遇到 hosts 所在目錄不可寫時說明原因並停止" {
    echo "$T" > readonly
    run "$tool" --config conf preflight
    [ "$status" != 0 ]
    grep -Fq 'test -w "$(dirname "$1")"' ssh.log
    [[ "$output" == *"hosts 檔可讀寫且所在目錄可寫"* ]]
    [[ "$(cat ssh.log)" != *router-status* ]]
    [ ! -e calls ]
    [ ! -e backups ]
    [ ! -e writes ]
}
