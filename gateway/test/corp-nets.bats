setup() {
    export T="$BATS_TEST_TMPDIR" PATH="$BATS_TEST_TMPDIR:$PATH"
    cd "$T"
    export CORP_NETS_CONF="$T/conf"
    tool="$BATS_TEST_DIRNAME/../corp-nets.sh"
    master="$T/vault/corp-nets.csv"
    installed="$T/jump/corp-nets.csv"
    mkdir jump
    cat > ssh <<'SH'
#!/usr/bin/env bash
set -eu
cmd="${!#}"
if [[ "$cmd" == *"mv "* && -e "$T/race" ]]; then
    echo changed >> "$T/vault/corp-nets.csv"
fi
exec sh -c "${cmd//\/etc\/lab-split/$T\/jump}"
SH
    cat > sudo <<'SH'
#!/usr/bin/env bash
set -eu
[[ "$1" == -S && "$2" == -p && "$3" == "" ]]
read -r secret
[[ "$secret" == "$(cat "$T/key")" ]]
shift 3
if [[ "$1" == install ]]; then
    [[ "$*" == "install -o root -g root -m 600 "* ]]
    shift 5
    exec install "$@"
fi
exec "$@"
SH
    cat > jump/corp-routes.sh <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$T/actions"
test ! -e "$T/fail"
SH
    chmod +x ssh sudo jump/corp-routes.sh
    printf 'example\n' > key
    cp key token
    chmod 600 key token
    echo '{"token":"example","data_source":"example","pages":[],"page_size":1,"schema":{"網段":{"type":"title"},"用途":{"type":"rich_text"},"申請人":{"type":"rich_text"},"日期":{"type":"rich_text"},"備註":{"type":"rich_text"}}}' > state
    python3 "$BATS_TEST_DIRNAME/notion-fake.py" state log port 3>&- &
    pid=$!
    for i in {1..100}; do
        [[ ! -s port ]] || break
        sleep .02
    done
    cat > conf <<CONF
NAS=nas.example
DIR=$T/vault
JUMP=jump.example
SUDO_PW_FILE=$T/key
NOTION_TOKEN_FILE=$T/token
NOTION_DATA_SOURCE=example
NOTION_API=http://localhost:$(cat port)
CONF
    printf '網段,用途,申請人,日期,備註\n198.51.100.0/24,,,,\n' > input
    "$tool" import --csv input
}

teardown() {
    kill "$pid"
}

@test "首次匯入、新增、更新與移除同步唯讀鏡像" {
    [ "$(stat -c %a vault)" = 700 ]
    [ "$(stat -c %a "$master")" = 600 ]
    "$tool" add --net 192.0.2.1 --purpose 'a,b' --applicant example --note example
    "$tool" list | grep -F "$(date +%F)"
    cmp "$master" "$installed"
    grep -Fx 'sync --full' actions
    grep -F '2025-09-03' log
    jq -e '.pages[1].properties["用途"].rich_text[0].text.content == "a,b"' state
    sed -i 's/a,b/example/' "$master"
    "$tool" sync-to-notion
    jq -e '.pages|length == 2 and .[1].properties["用途"].rich_text[0].text.content == "example"' state
    "$tool" remove --net 192.0.2.1/32
    jq -e '.pages[1].in_trash' state
    ls vault/backup/corp-nets.csv.* jump/corp-nets.csv.bak-*
}

@test "錯誤輸入、刪光與並行修改停止" {
    cp "$master" before
    run "$tool" add --net 198.51.100.1/24
    [ "$status" -ne 0 ]
    run "$tool" remove --net 198.51.100.0/24
    [ "$status" -ne 0 ]
    cat input input > bad
    run "$tool" import --csv bad
    [ "$status" -ne 0 ]
    cmp before "$master"
    touch race
    run "$tool" add --net 203.0.113.1
    [ "$status" -ne 0 ]
    grep changed "$master"
    cmp before "$installed"
}

@test "apply 失敗還原，重跑不寫 Notion" {
    cp "$installed" before
    echo '192.0.2.1,,,,' >> "$master"
    touch fail
    run "$tool" apply
    [ "$status" -ne 0 ]
    cmp before "$installed"
    rm fail
    "$tool" apply
    cmp "$master" "$installed"
    jq -e '.pages|length == 1' state
}

@test "Notion 權限與封存保護，失敗保留已套用的名單" {
    chmod 644 token
    run "$tool" add --net 192.0.2.1
    [ "$status" -ne 0 ]
    [[ "$output" == *sync-to-notion* ]]
    grep 192.0.2.1 "$master"
    cmp "$master" "$installed"
    chmod 600 token
    for i in 2 3 4; do echo "192.0.2.$i,,,," >> "$master"; done
    "$tool" sync-to-notion
    cp input "$master"
    run "$tool" sync-to-notion
    [ "$status" -ne 0 ]
    "$tool" sync-to-notion --allow-removed
    jq -e '[.pages[]|select(.in_trash)]|length == 4' state
    head -1 input > "$master"
    run "$tool" sync-to-notion
    [ "$status" -ne 0 ]
    "$tool" sync-to-notion --allow-removed
    jq -e 'all(.pages[]; .in_trash)' state
}

@test "Notion API 拒絕寫入後可重試，跳板機首次套用失敗不殘留新檔" {
    echo invalid > token
    run "$tool" add --net 203.0.113.2 --date 2026-01-01
    [ "$status" -ne 0 ]
    [[ "$output" == *sync-to-notion* ]]
    grep -F 2026-01-01 "$installed"
    cmp "$master" "$installed"
    cp key token
    "$tool" sync-to-notion
    jq -e '.pages|length == 2' state
    rm "$installed"
    touch fail
    run "$tool" apply
    [ "$status" -ne 0 ]
    [ ! -e "$installed" ]
}
