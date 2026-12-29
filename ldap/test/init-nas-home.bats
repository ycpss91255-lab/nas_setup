#!/usr/bin/env bats

load helper

setup() {
    common_setup
    printf 'Secret-pw1\n' > "$T/pw"; chmod 600 "$T/pw"
    cat > "$T/bin/ssh" <<'S'
#!/bin/bash
args="$*"
printf '%s\n' "$args" >> "$T/log/ssh-args"
case "$args" in
    -G*) echo "hostname 10.0.0.9"; exit 0 ;;
esac
cat > "$T/log/stdin"
if [[ "$args" == *ldapsearch* ]]; then
    cp "$T/log/stdin" "$T/log/lookup-stdin"
    [ -n "${LOOKUP_RC:-}" ] && exit "$LOOKUP_RC"
    for u in alice bob ghost; do
        [[ "$args" == *" $u"* ]] || continue
        case "$u" in
            alice) echo "alice 2001 1234" ;;
            bob)   echo "bob 2002 1234" ;;
            ghost) echo "ghost - -" ;;
        esac
    done
    exit 0
fi
if [[ "$args" == *docker* ]]; then
    cp "$T/log/stdin" "$T/log/create-stdin"
    for e in $(grep -o -- '--entry [^ ]*' <<<"$args" | cut -d' ' -f2); do
        echo "created ${e%%:*}"
    done
    exit 0
fi
exit 9
S
    chmod +x "$T/bin/ssh"
}
teardown() { common_teardown; }

run_init() { bash /repo/ldap/init-nas-home.sh --nas nas1 --bind-pw-file "$T/pw" "$@"; }

@test "init-nas-home:查到 uid 就在 NAS 用一次性容器建家目錄" {
    run run_init --user alice,bob
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q -- '--entry alice:2001:1234' "$T/log/ssh-args"
    grep -q -- '--entry bob:2002:1234' "$T/log/ssh-args"
    grep -q -- '--network none' "$T/log/ssh-args"
    grep -q -- '--rm' "$T/log/ssh-args"
    cmp -s "$T/log/create-stdin" /repo/ldap/nas-mkhome.py
    [[ "$output" == *"created alice"* ]]
    [[ "$output" == *"created bob"* ]]
}

@test "init-nas-home:不需要使用者密碼，查詢帳號密碼只走 stdin" {
    run run_init --user alice
    [ "$status" -eq 0 ]
    ! grep -q 'Secret-pw1' "$T/log/ssh-args"
    [ "$(cat "$T/log/lookup-stdin")" = "Secret-pw1" ]
    ! grep -q 'authLogin' "$T/log/ssh-args"
}

@test "init-nas-home:預設查詢帳號 ldap-reader,可用 --bind-user 改" {
    run run_init --user alice
    grep -q 'ldap-reader' "$T/log/ssh-args"
    : > "$T/log/ssh-args"
    run run_init --user alice --bind-user other-reader
    [ "$status" -eq 0 ]
    grep -q 'other-reader' "$T/log/ssh-args"
}

@test "init-nas-home:LDAP 找不到的帳號列為失敗，其他照做" {
    run run_init --user alice,ghost
    echo "$output"
    [ "$status" -eq 1 ]
    grep -q -- '--entry alice:2001:1234' "$T/log/ssh-args"
    ! grep -q -- '--entry ghost' "$T/log/ssh-args"
    [[ "$output" == *ghost* ]]
}

@test "init-nas-home:查詢失敗就不建" {
    LOOKUP_RC=3 run run_init --user alice
    [ "$status" -ne 0 ]
    ! grep -q docker "$T/log/ssh-args"
}

@test "init-nas-home:帳號名稱不正確就不連 NAS" {
    run run_init --user 'a;b'
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/ssh-args" ] || ! grep -q ldapsearch "$T/log/ssh-args"
}
