setup() {
    script="$BATS_TEST_DIRNAME/../share-account.sh"
    export T="$BATS_TEST_TMPDIR" SSH="$BATS_TEST_TMPDIR/ssh -T"
    secret='  AdminSecret!?\$  '
    printf '%s\n' "$secret" ignored-line > "$T/admin"
    chmod 600 "$T/admin"
    args=(--nas ops@nas --admin-user .ops_1 --share-user _mail-1
          --share-password-file /vault/mail --share-path "/Docs/新人 資料" --admin-password-file "$T/admin")
    cat > "$T/ssh" <<'EOF'
#!/bin/bash
set -eu
echo "$1 $2" >> "$T/calls"
printf '%s\n' "$@" >> "$T/log"
env >> "$T/log"
cat > "$T/input"
cmd=${3//\/usr\/local\/Python3\/bin\/python3/$T/python}
bash -c "$cmd" < "$T/input"
EOF
    cat > "$T/python" <<'EOF'
#!/bin/bash
set -eu
printf '%s\n' "$@" > "$T/args"
env >> "$T/log"
IFS= read -r admin
[[ $admin == .ops_1 ]]
IFS= read -r password
printf '%s\n' "$password" > "$T/received"
shift
[[ $1 == -c ]] && shift 2
[[ ${1##*/} == share_account.py ]]
dir=$(cd "$(dirname "$1")" && pwd)
echo "$dir" > "$T/dir"
test -f "$dir/share_link.py"
exit "${RESULT:-0}"
EOF
    chmod +x "$T/ssh" "$T/python"
}

@test "install 一次 SSH 傳送密碼第一行與兩個模組，轉交所有參數並清理暫存目錄" {
    run bash "$script" install "${args[@]}" --deny-share Home --deny-share Other
    [ "$status" -eq 0 ]
    [ "$(cat "$T/calls")" = "-T ops@nas" ]
    grep -Fq /usr/local/Python3/bin/python3 "$T/log"
    [[ "$output" != *AdminSecret* && "$output" != *ignored-line* ]]
    run grep -aE 'AdminSecret|ignored-line|[.]ops_1' "$T/log" "$T/args"
    [ "$status" -eq 1 ]
    [ "$(sed -n 2p "$T/input")" = "$secret" ]
    [ "$(cat "$T/received")" = "$secret" ]
    tail -n+3 "$T/input" > "$T/archive"
    [ "$(tar -tf "$T/archive" | sort)" = $'share_account.py\nshare_link.py' ]
    tar -xOf "$T/archive" share_account.py | cmp - "$BATS_TEST_DIRNAME/../share_account.py"
    tar -xOf "$T/archive" share_link.py | cmp - "$BATS_TEST_DIRNAME/../../radius/share_link.py"
    for value in install "${args[@]:4:6}" Home Other; do
        grep -Fxq -- "$value" "$T/args"
    done
    [ "$(grep -c '^--deny-share$' "$T/args")" -eq 2 ]
    grep -q 'mktemp -d' "$T/log"
    [ -s "$T/dir" ] && [ ! -e "$(cat "$T/dir")" ]
}

@test "check 和 remove 可指定 Python，失敗也會清理並回傳結束碼" {
    export RESULT=7
    for action in check remove; do
        run bash "$script" "$action" "${args[@]}" --nas-python "$T/python"
        [ "$status" -eq 7 ]
        grep -Fxq "$action" "$T/args"
        [ ! -e "$(cat "$T/dir")" ]
        [[ "$output" != *AdminSecret* ]]
    done
    [ "$(wc -l < "$T/calls")" -eq 2 ]
    ! grep -F /usr/local/Python3/bin/python3 "$T/log" || false
}

usage_error() {
    run bash "$script" "$@"
    [ "$status" -eq 2 ]
    [ ! -e "$T/calls" ]
}

@test "必要參數不能從環境變數取得" {
    export NAS=nas ADMIN_USER=ops SHARE_USER=mail SHARE_PASSWORD_FILE=/vault/mail SHARE_PATH=/Docs/new
    for action in install check remove; do
        for i in 0 2 4 6 8; do
            usage_error "$action" "${args[@]:0:i}" "${args[@]:i+2}"
        done
    done
}

@test "拒絕未知指令、未知選項、缺值與非 install 的 --deny-share" {
    usage_error
    usage_error send "${args[@]}"
    usage_error install "${args[@]}" --unknown
    for action in check remove; do usage_error "$action" "${args[@]}" --deny-share Home; done
    for opt in --nas --admin-user --share-user --share-path --share-password-file --admin-password-file --nas-python --deny-share; do
        usage_error install "${args[@]}" "$opt"
        usage_error install "$opt" "${args[@]}"
    done
}

invalid() {
    local option=${args[$1-1]}
    run --separate-stderr bash "$script" install "${args[@]:0:$1}" "$2" "${args[@]:$1+1}"
    [ "$status" -eq 1 ]
    case "$option" in
        --admin-password-file) [[ "$stderr" == *"$option"* || "$stderr" == *管理員密碼* ]] ;;
        --share-user) [[ "$stderr" == *"$option"* || "$stderr" == *分享帳號* ]] ;;
        *) [[ "$stderr" == *"$option"* ]] ;;
    esac
    [ ! -e "$T/calls" ]
}

@test "拒絕不合法的名稱、路徑與 SSH 主機" {
    args+=(--deny-share Home --nas-python "$T/python")
    for pos in 3 5 13; do
        for bad in -x 'a b' 'a;b' a/b a..b; do invalid "$pos" "$bad"; done
    done
    invalid 5 "${args[3]}"
    invalid 5 1001
    invalid 1 -option
    for pos in 7 9 11 15; do invalid "$pos" relative; done
    for pos in 1 7 9 11 15; do
        for bad in $'a\nb' $'a\tb' 'a"b' "a'b" 'a\b' a..b; do invalid "$pos" "/Docs/$bad"; done
    done
    for bad in / /Docs /Docs/ //new /Docs//; do invalid 9 "$bad"; done
}

@test "本機管理員密碼檔須存在、權限為 600 且第一行非空" {
    for mode in 644 400 660; do
        chmod "$mode" "$T/admin"
        invalid 11 "$T/admin"
    done
    chmod 600 "$T/admin"
    : > "$T/admin"
    invalid 11 "$T/admin"
    printf '\nignored-line\n' > "$T/admin"
    invalid 11 "$T/admin"
    invalid 11 "$T/missing"
}

@test "沒有終端機時不讀環境變數或管線中的密碼" {
    export ADMIN_PASSWORD_FILE="$T/admin"
    run setsid --wait bash "$script" check "${args[@]:0:10}" < "$T/admin"
    [ "$status" -eq 1 ]
    [ ! -e "$T/calls" ]
}

@test "終端機只詢問一次且不回顯" {
    run timeout 5 python3 - "$script" "${args[@]:0:10}" <<'PY'
import os, pty, signal, sys, termios, time
pid, fd = pty.fork()
if not pid:
    signal.alarm(3)
    os.execlp("bash", "bash", sys.argv[1], "check", *sys.argv[2:])
while termios.tcgetattr(fd)[3] & termios.ECHO:
    time.sleep(.01)
os.write(fd, b"PromptSecret\n")
try:
    while True:
        chunk = os.read(fd, 4096)
        if not chunk:
            break
        sys.stdout.buffer.write(chunk)
except OSError:
    pass
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
PY
    [ "$status" -eq 0 ]
    [ -n "$output" ]
    [[ "$output" != *PromptSecret* ]]
    [ "$(cat "$T/received")" = PromptSecret ]
    ! grep -F PromptSecret "$T/log" "$T/args" || false
}

@test "預設的 ssh 不配置終端機" {
    unset SSH
    PATH="$T:$PATH" run bash "$script" check "${args[@]}"
    [ "$status" -eq 0 ]
    [ "$(cat "$T/calls")" = "-T ops@nas" ]
}
