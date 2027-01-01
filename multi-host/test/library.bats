#!/usr/bin/env bats
load helper

@test "ShellCheck 檢查多台執行模組" {
    shellcheck "$MH"
}

@test "載入沒有副作用，嚴格模式下保留選項、監控模式與中斷處理" {
    library 'set -euo pipefail' manual <<'SH'
trap 'echo 原本' INT TERM HUP
for mode in +m -m; do
    set -euo pipefail
    set "$mode"
    set +o > before
    trap -p >> before
    source "$MH" > stdout 2> stderr
    set +o > after
    trap -p >> after
    cmp before after
    [[ ! -s stdout && ! -s stderr ]]
    task() { false; echo 不應執行; }
    rc=0
    mh_run -- task one || rc=$?
    [[ $rc == 1 && ${MH_STATE[one]} == fail && ${MH_RC[one]} == 1 ]]
    set +o > after
    trap -p >> after
    cmp before after
done
SH
}

@test "乾淨環境未開 errexit 時失敗後繼續執行" {
    library '' <<'SH'
task() { false; echo 完成; }
mh_run -- task a || exit 1
[[ ${MH_STATE[a]} == ok ]] && grep -qx 完成 "$MH_LOG_DIR/a.log"
SH
}

@test "合併清單並拒絕重複名稱與不合法的名稱或目標" {
    library <<'SH'
printf '  # 略過\n\n a   u@host:22 # 說明\nb\n' > hosts
mh_hosts_file hosts
mh_hosts_list c-d.x,user@node_1
[[ ${MH_HOSTS[*]} == 'a b c-d.x user@node_1' ]]
[[ ${MH_TARGET[a]} == u@host:22 && ${MH_TARGET[b]} == b && ${MH_TARGET[user@node_1]} == user@node_1 ]]
for name in a -bad a/b 'a b' 'a$b'; do
    rc=0
    mh_hosts_list "$name" 2>err || rc=$?
    [[ $rc == 2 && -s err ]]
done
for row in 'x -bad' 'bad/name target' 'b other'; do
    echo "$row" > hosts
    rc=0
    mh_hosts_file hosts 2>err || rc=$?
    [[ $rc == 2 && -s err ]]
done
SH
}

@test "部分失敗照順序列出，輸出、回傳資料與記錄檔分開且權限正確" {
    library <<'SH'
umask 000
unset MH_LOG_DIR
task() {
    [[ /dev/null -ef /proc/$BASHPID/fd/0 ]]
    echo "輸出 $1"
    echo "錯誤 $1" >&2
    echo "$1" > "$MH_OUT"
    case $1 in
        z) return 8 ;;
        a) return 69 ;;
        *) return 3 ;;
    esac
}
rc=0
mh_run --jobs 1 --ok-codes 0,3 -- task z a u@h:2 >stdout 2>stderr || rc=$?
[[ $rc == 1 && ! -s stdout && -s stderr ]]
[[ $MH_LOG_DIR == "$XDG_STATE_HOME"/nas_setup/multi-host-*-* ]]
[[ $(stat -c %a "$MH_LOG_DIR") == 700 ]]
[[ ${MH_STATE[z]} == fail && ${MH_STATE[a]} == unreachable && ${MH_STATE[u@h:2]} == ok ]]
[[ $(mh_failed) == $'z\na' ]]
mh_summary >summary 2>&1
tail -1 summary | grep -E '成功[^0-9]*1.*失敗[^0-9]*2.*未執行[^0-9]*0'
for h in z a u@h:2; do
    log=$MH_LOG_DIR/$h.log
    [[ $(stat -c %a "$log") == 600 && ${MH_SEC[$h]} =~ ^[0-9]+$ ]]
    [[ $(cat "$(mh_out "$h")") == "$h" ]]
    grep -Fx "輸出 $h" "$log"
    grep -Fx "錯誤 $h" "$log"
    [[ $(grep -Ec '輸出|錯誤' "$log") == 2 ]]
    if [[ $h != u@h:2 ]]; then grep -F "$log" summary; fi
done
mh_run --ok-codes 3 -- task u@h:2
[[ $(grep -Fxc '輸出 u@h:2' "$log") == 2 ]]
SH
}

@test "首台連不上換下一台，首台失敗或密碼錯誤就停止派工" {
    library <<'SH'
task() {
    echo "$1" >> ran
    case $1 in
        down) return 69 ;;
        bad) return 6 ;;
        wrong) return 77 ;;
    esac
}
for hosts in 'bad b c' 'down bad c' 'down b c'; do
    : > ran
    read -ra list <<< "$hosts"
    rc=0
    mh_run --first-alone -- task "${list[@]}" || rc=$?
    [[ $rc == 1 ]]
    case $hosts in
        'bad b c') [[ $(cat ran) == bad && ${MH_STATE[b]} == skipped && ${MH_STATE[c]} == skipped ]] ;;
        'down bad c') [[ $(cat ran) == $'down\nbad' && ${MH_STATE[c]} == skipped ]] ;;
        *) [[ ${MH_STATE[down]} == unreachable && ${MH_STATE[b]} == ok && ${MH_STATE[c]} == ok ]] ;;
    esac
done
: > ran
rc=0
mh_run --jobs 1 -- task wrong b c || rc=$?
[[ $rc == 1 && $(cat ran) == wrong && ${MH_STATE[wrong]} == auth && ${MH_STATE[c]} == skipped ]]
SH
}

@test "工作確實同時執行，jobs 限制兩台，破壞性操作限制一半且失敗後停止" {
    library <<'SH'
task() {
    printf '+%s\n' "$1" >> events
    if [[ $1 == first ]]; then
        sleep .2
    elif [[ $1 == a || $1 == b ]]; then
        touch "$1"
        until [[ -e a && -e b ]]; do sleep .02; done
        sleep .3
    fi
    printf -- '-%s\n' "$1" >> events
}
check() {
    awk '/^\+/{n++; if(n>max)max=n} /^-/{n--} END{exit !(max==2 && n==0)}' events
}
mh_run --jobs 2 -- task a b c d e
check
rm events a b
mh_run --jobs 5 --disruptive -- task first a b c d
[[ $(head -2 events) == $'+first\n-first' ]]
check
fail() {
    echo "$1" >> ran
    case $1 in
        down) return 69 ;;
        bad) return 7 ;;
    esac
}
rc=0
mh_run --disruptive --jobs 1 -- fail first down bad last || rc=$?
[[ $rc == 1 && $(cat ran) == $'first\ndown\nbad' && ${MH_STATE[last]} == skipped ]]
SH
}

@test "進度只印有變動的最後一行，去掉控制字元並限制長度" {
    library <<'SH'
task() {
    printf '忽略這行\nSTEP 舊\nSTEP 新\007%0100d尾端\n' 0
    sleep 3
    echo 'STEP 完成'
    sleep 2
}
mh_run --progress '^STEP' -- task a 2>progress
[[ $(grep -c 'STEP 新' progress) == 1 && $(grep -c 'STEP 完成' progress) == 1 ]]
[[ $(grep 'STEP 新' progress) != *$(printf '%080d' 0)* ]]
[[ $(cat progress) != *$'\007'* && $(cat progress) != *尾端* && $(cat progress) != *忽略這行* ]]
SH
}

@test "背景工作從終端機讀取時終止整組並標記需要輸入" {
    pty_case <<'SH'
set -euo pipefail
source "$MH"
task() { cat </dev/tty & wait "$!"; }
rc=0
mh_run -- task a || rc=$?
[[ $rc == 1 && ${MH_STATE[a]} == input ]]
SH
}

@test "密碼檔只接受非空的一般檔案，權限只能為 400 或 600" {
    library <<'SH'
printf '第一行\n第二行\n' > pass
for mode in 400 600; do
    chmod "$mode" pass
    mh_read_password_file secret pass
    [[ $secret == 第一行 ]]
done
touch empty
chmod 600 empty
chmod 640 pass
for path in pass empty . /dev/null missing; do
    if mh_read_password_file secret "$path"; then exit 1; fi
done
SH
}

@test "中斷密碼輸入後恢復終端機顯示" {
    pty_case interrupt <<'SH'
source "$MH"
trap ':' INT
if mh_ask_password secret PASSWORD; then exit 1; fi
SH
}

@test "從終端機讀取密碼時空白行重問，保留密碼中的空格" {
    pty_case read <<'SH'
set -euo pipefail
source "$MH"
mh_ask_password secret PASSWORD
[[ $secret == 'abc def' ]]
SH
}

@test "沒有終端機時無法詢問密碼" {
    run timeout 5 setsid --wait bash -c 'source "$MH" || exit 2; if mh_ask_password secret PASSWORD; then exit 1; fi' </dev/null
    [ "$status" = 0 ]
}

@test "密碼錯誤後不開新工作，讓執行中的工作完成" {
    library <<'SH'
task() {
    case $1 in
        busy)
            touch started
            until [[ -e wrong ]]; do sleep .02; done
            sleep .5
            echo 完成 > done ;;
        auth)
            until [[ -e started ]]; do sleep .02; done
            touch wrong
            return 77 ;;
        *) touch unexpected ;;
    esac
}
rc=0
mh_run --jobs 2 -- task busy auth later || rc=$?
[[ $rc == 1 && ${MH_STATE[busy]} == ok && ${MH_RC[auth]} == 77 ]]
[[ ${MH_STATE[later]} == skipped && ! -e unexpected && -s done ]]
SH
}

@test "環境沒有 HOME 時仍可使用指定的記錄目錄" {
    printf '%s\n' 'set -euo pipefail' 'source "$MH"' 'task() { echo 完成; }' 'mh_run -- task a' > case.sh
    run env -i PATH="$PATH" MH="$MH" MH_LOG_DIR="$T/log" bash case.sh
    [ "$status" = 0 ]
    grep -Fx 完成 log/a.log
}
