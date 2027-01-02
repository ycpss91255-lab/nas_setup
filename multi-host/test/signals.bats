#!/usr/bin/env bats
load helper

@test "中斷只停止自己的群組，第二次中斷仍等 EXIT 清理並還原 trap" {
    library <<'SH'
task() {
    trap 'echo start > cleaning; while [[ ! -e second && -d /proc/$parent ]]; do sleep .02; done; sleep .4; echo done > cleaned' EXIT
    echo "$BASHPID" > "$1"
    while :; do sleep .1; done
}
trap 'echo original >> original' TERM INT HUP
trap -p > before
sleep 15 &
other=$!
parent=$BASHPID
(
    until [[ -s a ]]; do sleep .02; done
    kill -TERM "$parent"
    until [[ -s cleaning ]]; do kill -0 "$parent"; sleep .02; done
    kill -INT "$parent"
    touch second
) &
rc=0
mh_run --jobs 1 --grace 3 -- task a b || rc=$?
[[ $rc == 143 && ${MH_STATE[a]} == stopped && ${MH_STATE[b]} == skipped ]]
[[ ! -e b && ! -e original && $(cat cleaned) == done && ! -d /proc/$(cat a) ]]
trap -p > after
cmp before after
kill -0 "$other"
kill "$other"
wait "$other" || :
SH
}

@test "忽略 TERM 的工作到寬限時間後才被強制結束" {
    library <<'SH'
task() {
    trap '' TERM
    echo "$BASHPID" > pid
    exec sleep 30
}
parent=$BASHPID
( until [[ -s pid ]]; do sleep .02; done; kill -HUP "$parent" ) &
start=$SECONDS
rc=0
mh_run --grace 2 -- task a || rc=$?
[[ $rc == 129 && ${MH_STATE[a]} == stopped && ! -d /proc/$(cat pid) ]]
(( SECONDS - start >= 2 && SECONDS - start < 10 ))
SH
}

@test "漏收第一次 TERM 的指令到寬限時間再收一次，收尾照常執行" {
    library <<'SH'
task() {
    trap 'echo done > cleaned' EXIT
    bash -c 'n=0; trap "n=\$((n+1)); ((n<2)) || exit 0" TERM; echo ready > ready; while :; do sleep .05; done'
}
parent=$BASHPID
( until [[ -s ready ]]; do sleep .02; done; kill -TERM "$parent" ) &
start=$SECONDS
rc=0
mh_run --grace 2 -- task a || rc=$?
[[ $rc == 143 && ${MH_STATE[a]} == stopped && $(cat cleaned) == done ]]
(( SECONDS - start >= 2 ))
SH
}

@test "共用設定依序寫入，鎖逾時回傳 75，背景程序不持有鎖" {
    library <<'SH'
write() {
    echo start >> order
    until [[ -e release ]]; do sleep .05; done
    sleep 6 </dev/null >/dev/null 2>&1 &
    echo "$!" > child
    echo end >> order
}
mh_shared write &
first=$!
until [[ -s order ]]; do sleep .02; done
rc=0
MH_LOCK_WAIT=1 mh_shared touch unexpected 2>err || rc=$?
[[ $rc == 75 && ! -e unexpected && -s err ]]
MH_LOCK_WAIT=2 mh_shared echo next >> order 2>waiting &
second=$!
until [[ -s waiting ]]; do sleep .02; done
touch release
wait "$first" "$second"
[[ $(cat order) == $'start\nend\nnext' && $(grep -c 正在等待共用設定鎖 waiting) == 1 ]]
kill "$(cat child)"
SH
}

@test "十個共用設定命令同時讀改寫，十筆都保留" {
    library <<'SH'
update() {
    local old
    old=$(cat data)
    sleep .05
    printf '%s%s\n' "$old" "$1" > data
}
: > data
pids=()
for i in {0..9}; do
    mh_shared update "$i" &
    pids+=("$!")
done
for pid in "${pids[@]}"; do wait "$pid"; done
[[ $(fold -w1 data | sort | tr -d '\n') == 0123456789 ]]
SH
}

@test "共用設定保留 stdin，中斷時等待命令完成並保留原始結束碼" {
    library <<'SH'
write() {
    read -r value
    echo ready > ready
    grep -F '正在寫共用設定，寫完才會停' err > early
    sleep .5
    echo "$value" > done
    return 9
}
parent=$BASHPID
( until [[ -e ready ]]; do sleep .02; done; kill -INT "$parent" ) &
rc=0
mh_shared write <<<內容 2>err || rc=$?
[[ $rc == 130 && $MH_SHARED_RC == 9 && $(cat done) == 內容 ]]
[[ -s early ]]
SH
}

@test "拒絕其他使用者預先建立的共用鎖和符號連結" {
    library <<'SH'
lock=/tmp/nas_setup-shared-$UID.lock
rm -f "$lock"
trap 'rm -f "$lock"' EXIT
touch target
ln -s "$T/target" "$lock"
if mh_shared touch unexpected; then exit 1; fi
rm "$lock"
touch "$lock"
chown 65534 "$lock"
if mh_shared touch unexpected; then exit 1; fi
[[ ! -e unexpected ]]
SH
}

@test "整個前景群組收到 Ctrl-C 時不拖延，也不留下工作" {
    cat > job.sh <<'SH'
source "$MH"
task() { echo "$BASHPID" >> pids; exec sleep 9; }
mh_run -- task a b
SH
    mkdir slow
    printf '#!/bin/sh\nsleep .3\nexec %s "$@"\n' "$(command -v ps)" > slow/ps
    chmod 755 slow/ps
    local i start leader PATH="$T/slow:$PATH"
    for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
        : > pids
        MH="$MH" MH_LOG_DIR="$T/log$i" python3 -c 'import os, signal; os.setsid(); signal.signal(signal.SIGINT, signal.SIG_DFL); os.execvp("bash", ["bash", "job.sh"])' >/dev/null 2>&1 &
        leader=$!
        until [ "$(wc -l < pids)" = 2 ]; do sleep .02; done
        sleep ".$((i * 7 % 10))$i"
        start=$SECONDS
        kill -INT -- "-$leader"
        [ $((i % 2)) = 0 ] || { sleep .05; kill -INT -- "-$leader" 2>/dev/null || :; }
        wait "$leader" || :
        [ $((SECONDS - start)) -le 3 ]
        while read -r p; do [ ! -d "/proc/$p" ]; done < pids
    done
}
