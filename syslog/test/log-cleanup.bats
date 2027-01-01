#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"
    export S TZ=UTC LC_ALL=C.UTF-8
    NOW=$(date +%s)
    export NOW
    script="$BATS_TEST_DIRNAME/../log-cleanup.py"
    logs="$S/logs"
    state="$S/state/history.json"
    mkdir "$logs" "$S/state"
    old=messages_2000_01_01
    today=messages_$(date +%Y_%m_%d)
    recent=$(date -d yesterday +%FT%TZ)
    stale=2000-01-01T12:00:00Z
    echo 50 > "$S/usage"
    cat > "$S/run.py" <<'PY'
import ast
import datetime
import fcntl
import os
from pathlib import Path
import pwd
import runpy
import socket
import sys
import threading
import time

for name in ("argparse", "ipaddress", "pathlib"):
    sys.modules[name] = None

allowed = "collections datetime fcntl json os pwd re socket stat sys tempfile time".split()
for node in ast.walk(ast.parse(Path(sys.argv[1]).read_text())):
    if isinstance(node, ast.Import):
        assert all(alias.name in allowed for alias in node.names)
    elif isinstance(node, ast.ImportFrom):
        assert node.module in allowed

root = Path(os.environ["S"])
state = root / "state/history.json"
if "--user" in sys.argv:
    pwd.getpwnam = lambda name: pwd.getpwuid(0)
measured = False

def audit(event, args):
    if event == "os.remove" and os.path.dirname(args[0]) == str(root / "logs"):
        assert measured
        if os.environ.get("FAIL_DELETE"):
            raise PermissionError(args[0])
    if event == "open" and isinstance(args[0], str) and Path(args[0]).parent == root / "logs":
        (root / "opened").touch()
    if event == "open" and args[0] == os.environ.get("FAIL_READ"):
        raise PermissionError(args[0])
    if event == "os.rename" and args[1] == str(state):
        if os.environ.get("FAIL_STATE"):
            raise PermissionError(args[1])
        (root / "saved").write_bytes(Path(args[0]).read_bytes())

sys.addaudithook(audit)
offset = datetime.timedelta(days=int(os.environ.get("ADVANCE_DAYS", "0")))
time.time = lambda: float(os.environ["NOW"]) + offset.total_seconds()

def sleep(seconds):
    lock = (root / "state/history.json.lock").open("a")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        (root / "slept").write_text(str(seconds))

time.sleep = sleep

class DateTime(datetime.datetime):
    @classmethod
    def now(cls, tz=None):
        return cls.fromtimestamp(time.time(), tz)

    @classmethod
    def utcnow(cls):
        return cls.utcfromtimestamp(time.time())

datetime.datetime = DateTime

def usage(path):
    global measured
    assert not measured
    measured = True
    assert Path(path) == root / "logs"
    with (root / "calls").open("a") as calls:
        print(path, file=calls)
    values = (root / "usage").read_text().split()
    used = int(values[0])
    unit = int(values[1]) if len(values) > 1 else 8192
    return os.statvfs_result((512, 512, 100 * unit, (100 - used) * unit,
                              0, 0, 0, 0, 0, 255))

os.statvfs = usage
listener = socket.socket()
listener.bind(("localhost", 0))
listener.listen()
address = listener.getsockname()
connect = socket.create_connection

def redirect(destination, *args, **kwargs):
    if destination != ("192.0.2.2", address[1]):
        (root / "unexpected").write_text(str(destination))
        raise OSError("unexpected destination")
    if (root / "offline").exists():
        assert state.read_bytes() == (root / "saved").read_bytes()
        (root / "before-send").write_bytes(state.read_bytes())
        raise ConnectionRefusedError()
    return connect(address, *args, **kwargs)

def collect():
    with (root / "wire").open("wb") as out:
        while True:
            conn, _ = listener.accept()
            with conn:
                data = conn.makefile("rb").read()
                if data == b"stop":
                    return
                out.write(data)

socket.create_connection = redirect
thread = threading.Thread(target=collect, daemon=True)
thread.start()
sys.argv = sys.argv[1:] + ["--port", str(address[1])]
try:
    runpy.run_path(sys.argv[0], run_name="__main__")
finally:
    with connect(address) as stop:
        stop.sendall(b"stop")
    thread.join(3)
    assert not thread.is_alive()
PY
}

teardown() { rm -rf "$S"; }

rotated() {
    printf '<14>1 %s nas app - - - test\n' "${2:-$stale}" > "$logs/$1"
    touch -d '300 days ago' "$logs/$1"
}

invoke_cleanup() {
    python3 -I "$S/run.py" "$script" "$@" >"$S/stdout" 2>"$S/stderr"
}

cleanup_run() {
    run invoke_cleanup --dir "$logs" --state "$state" --host 192.0.2.2 "$@"
    output=$(<"$S/stdout")
    stderr=$(<"$S/stderr")
    echo "$output $stderr"
    [ "$status" -eq "${expected_status:-0}" ]
    [ ! -e "$S/unexpected" ]
}

warning() {
    [ -n "$stderr" ]
    [ "$(grep -c '^<28>' "$S/wire")" -eq 1 ]
    grep '^<28>.*syslog-cleanup' "$S/wire"
}

alerts() {
    [ "$(grep -c '^<27>' "$S/wire")" -eq "$1" ]
}

@test "每分鐘檢查未達門檻時不開啟任何紀錄、不輸出也不改狀態" {
    rotated "$old" invalid
    rotated "$old.1"
    rotated messages
    cp -a "$logs" "$S/before"
    echo 89 > "$S/usage"
    for day in 0 1 7; do
        ADVANCE_DAYS=$day cleanup_run --space-only
        [ ! -e "$S/opened" ]
        [[ ! -s "$S/wire" && ! -s "$S/stdout" && ! -s "$S/stderr" ]]
        [ ! -e "$S/saved" ]
        if [ "$day" = 0 ]; then
            [ ! -e "$state" ]
            printf '{"started":%s.0,"last_active":%s.0,"pending":null}\n' "$NOW" "$NOW" > "$state"
            cp "$state" "$S/history"
            touch -d yesterday "$state" "$S/history"
        else
            cmp "$S/history" "$state"
            [ ! "$state" -nt "$S/history" ]
        fi
        diff -r "$S/before" "$logs"
    done
    [ "$(wc -l < "$S/calls")" -eq 3 ]
    [ ! -e "$S/slept" ]
}

@test "時鐘回調數分鐘仍算同一事件，不重複寄信" {
    later=$((NOW + 300))
    printf '{"started":%s.0,"last_active":%s.0,"pending":null}\n' "$later" "$later" > "$state"
    echo 90 > "$S/usage"
    for _ in 1 2; do
        cleanup_run --space-only
        [ ! -s "$S/wire" ]
    done
}

@test "每分鐘檢查剛達門檻時先刪過期檔，空間足夠就不提前刪除也不寄信" {
    rotated "$old"
    rotated "$today" "$recent"
    echo "90 $(stat -c %b "$logs/$old")" > "$S/usage"
    cleanup_run --space-only
    [ ! -e "$logs/$old" ]
    [ -f "$logs/$today" ]
    [ "$(wc -l < "$S/calls")" -eq 1 ]
    [ "$(wc -l < "$S/wire")" -eq 1 ]
    grep '^<30>.*過期紀錄 1 個.*提前刪除 0 個' "$S/wire"
    [ "$(<"$S/slept")" -eq 15 ]
    alerts 0
}

@test "只刪除過期檔案，每次只送一行資訊，不發警報" {
    rotated "$old"
    rotated "$old.1"
    rotated "$today" "$recent"
    echo "91 $(stat -c %b "$logs/$old")" > "$S/usage"
    cleanup_run --dry-run
    [[ $output == *"$old.1"* && $output != *"$today"* ]]
    cleanup_run
    [ ! -e "$logs/$old" ]
    [ ! -e "$logs/$old.1" ]
    [ -f "$logs/$today" ]
    [ "$(wc -l < "$S/wire")" -eq 1 ]
    grep '^<30>.*syslog-cleanup' "$S/wire"
    alerts 0
}

@test "兩種規則都略過使用中、名稱或日期錯誤、連結、目錄與剛輪替的檔案" {
    for name in messages other "$old.gz" "$old.0" "$old.01" messages_2001_02_29 messages_2000_13_01; do
        rotated "$name"
    done
    mkdir "$logs/$old.3"
    rotated "$old.3/$old"
    touch -d '300 days ago' "$logs/$old.3"
    ln -s messages "$logs/$old.4"
    touch -h -d '300 days ago' "$logs/$old.4"
    rotated "$old.5"
    touch -d '5 minutes ago' "$logs/$old.5"
    cp -a "$logs" "$S/before"
    for percent in 50 99; do
        echo "$percent" > "$S/usage"
        cleanup_run
        diff -r --no-dereference "$S/before" "$logs"
    done
}

@test "取整份檔案最新時間，不受最後一行時鐘錯誤影響" {
    rotated "$old"
    printf '<14>1 %s nas app - - - ok\n<14>1 %s nas app - - - slow\n' "$recent" "$stale" >> "$logs/$old"
    touch -d '300 days ago' "$logs/$old"
    cleanup_run
    [ -f "$logs/$old" ]
}

@test "修改時間或檔名日期尚未過期就保留" {
    rotated "$old"
    touch -d yesterday "$logs/$old"
    rotated "$today"
    cleanup_run
    [ -f "$logs/$old" ]
    [ -f "$logs/$today" ]
}

@test "無有效時間戳記時保留並記錄警告" {
    rotated "$old" invalid
    rotated "$old.1" invalid
    cleanup_run
    [ -f "$logs/$old" ]
    [[ $stderr == *"$old"* ]]
    warning
    alerts 0
}

@test "讀取失敗時保留並警告" {
    rotated "$old"
    FAIL_READ="$logs/$old" cleanup_run
    [ -f "$logs/$old" ]
    warning
    alerts 0
}

@test "達門檻但無法刪除時合併警告並送出刪除失敗警報" {
    rotated "$today.1"
    rotated "$today"
    echo 90 > "$S/usage"
    expected_status=1 FAIL_DELETE=1 cleanup_run
    [ -f "$logs/$today.1" ]
    [ -f "$logs/$today" ]
    warning
    alerts 1
    grep -F 'Syslog storage: space reached 90% but old logs could not be deleted; new logs may be lost.' "$S/wire"
}

@test "空間達門檻依日期、修改時間與數字序號刪除，低於門檻立即停止" {
    rotated "$old.11" "$recent"
    for suffix in '' .2 .10 .11; do
        rotated "$today$suffix" invalid
    done
    touch -d '301 days ago' "$logs/$today.11"
    touch -r "$logs/$today" "$logs/$today.2" "$logs/$today.10"
    unit=$(stat -c %b "$logs/$today")
    [ "$unit" -gt 0 ]
    echo "90 $unit" > "$S/usage"
    cleanup_run
    [ ! -e "$logs/$old.11" ]
    [ -f "$logs/$today" ]
    [ -f "$logs/$today.2" ]
    [ -f "$logs/$today.10" ]
    alerts 1
    grep '^<27>.*syslog-cleanup' "$S/wire" | grep -F "Syslog storage: old logs were deleted early because space reached 90%; the oldest log left is from $(date +%F) (target 180 days)."
    echo "92 $unit" > "$S/usage"
    cleanup_run --dry-run
    [[ $output == *"$today.11"* && $output == *"$today.2"* && $output != *"$today.10"* ]]
    cleanup_run --space-only
    grep '^<30>.*提前刪除 3 個' "$S/wire"
    [ ! -e "$logs/$today" ]
    [ ! -e "$logs/$today.11" ]
    [ ! -e "$logs/$today.2" ]
    [ -f "$logs/$today.10" ]
    [ "$(wc -l < "$S/calls")" -eq 3 ]
    alerts 0
}

@test "未達九成不提前刪除，指定門檻與天數反映在警報" {
    rotated "$old" "$recent"
    rotated "$old.1" "$recent"
    echo "89 $(stat -c %b "$logs/$old")" > "$S/usage"
    cleanup_run
    [ -f "$logs/$old" ]
    [ -f "$logs/$old.1" ]
    alerts 0
    cleanup_run --percent 89 --days 30
    [ ! -e "$logs/$old" ]
    [ -f "$logs/$old.1" ]
    alerts 1
    grep -F 'Syslog storage: old logs were deleted early because space reached 89%; the oldest log left is from 2000-01-01 (target 30 days).' "$S/wire"
}

@test "每分鐘反覆達門檻只寄一次，距最後一次達門檻超過七天才重啟事件" {
    echo 90 > "$S/usage"
    cleanup_run --space-only
    alerts 1
    grep -F 'Syslog storage: space reached 90% and there are no old logs left to delete; new logs may be lost.' "$S/wire"
    check_state
    for day in 0 6 13; do
        ADVANCE_DAYS=$day cleanup_run --space-only
        [ ! -s "$S/wire" ]
        check_state 0 "$day"
    done
    ADVANCE_DAYS=14 cleanup_run
    alerts 0
    check_state 0 14
    ADVANCE_DAYS=22 cleanup_run --space-only
    alerts 1
    check_state 22 22
}

check_state() {
    cmp "$S/saved" "$state"
    python3 - "$state" "${1:-0}" "${2:-0}" "${3:-}" <<'PY'
import json, os, sys
state = json.load(open(sys.argv[1]))
for key, days in zip(("started", "last_active"), sys.argv[2:4]):
    assert isinstance(state[key], float)
    assert state[key] == int(os.environ["NOW"]) + int(days) * 86400
assert state["pending"] == (sys.argv[4] or None)
PY
}

recovered() {
    alerts 1
    grep '^<27>.*syslog-cleanup' "$S/wire" | grep -F "$1"
    if [ -e "$state" ]; then
        python3 - "$state" <<'PY'
import json, sys
state = json.load(open(sys.argv[1]))
assert state["started"] is None and state["pending"] is None
PY
    fi
}

@test "距最後達門檻超過七天才寄一次恢復信，列出事件起訖日與實際門檻" {
    echo 85 > "$S/usage"
    cleanup_run --percent 85
    alerts 1
    ADVANCE_DAYS=4 cleanup_run --space-only --percent 85
    alerts 0
    echo 84 > "$S/usage"
    ADVANCE_DAYS=11 cleanup_run --space-only --percent 85
    [ ! -s "$S/wire" ]
    check_state 0 4
    ADVANCE_DAYS=12 FAIL_STATE=1 cleanup_run --space-only
    [ -n "$stderr" ]
    [ ! -s "$S/wire" ]
    check_state 0 4
    ADVANCE_DAYS=12 cleanup_run --space-only --percent 85
    recovered "Syslog storage: back to normal; space was at or above 85% between $(date -d "@$NOW" +%F) and $(date -d "@$((NOW + 4*86400))" +%F)."
    ADVANCE_DAYS=13 cleanup_run --space-only --percent 85
    [ ! -s "$S/wire" ]
    ADVANCE_DAYS=14 cleanup_run --percent 85
    alerts 0
}

@test "完整清理寄恢復信失敗先保存，試跑略過，下次每分鐘檢查重試一次" {
    echo 90 > "$S/usage"
    cleanup_run --space-only
    alerts 1
    echo 50 > "$S/usage"
    touch "$S/offline"
    ADVANCE_DAYS=8 cleanup_run
    [ -n "$stderr" ]
    cmp "$S/before-send" "$state"
    day=$(date -d "@$NOW" +%F)
    message="Syslog storage: back to normal; space was at or above 90% between $day and $day."
    check_state 0 0 "$message"
    rm "$S/offline" "$S/saved"
    ADVANCE_DAYS=9 cleanup_run --space-only --dry-run
    [ ! -s "$S/wire" ]
    [ ! -e "$S/saved" ]
    cmp "$S/before-send" "$state"
    ADVANCE_DAYS=9 cleanup_run --space-only --percent 85
    recovered "$message"
    ADVANCE_DAYS=10 cleanup_run
    alerts 0
}

@test "警報傳送失敗後即使空間已足夠也重試原訊息" {
    echo 90 > "$S/usage"
    touch "$S/offline"
    cleanup_run
    [ -n "$stderr" ]
    cmp "$S/before-send" "$state"
    message='Syslog storage: space reached 90% and there are no old logs left to delete; new logs may be lost.'
    check_state 0 0 "$message"
    rm "$S/offline"
    echo 50 > "$S/usage"
    cleanup_run --dry-run
    [ ! -s "$S/wire" ]
    cmp "$S/before-send" "$state"
    cleanup_run
    alerts 1
    grep -F "$message" "$S/wire"
    check_state
    echo 90 > "$S/usage"
    cleanup_run
    alerts 0
}

@test "待寄的發生信優先於恢復信，每次只寄一封" {
    echo 90 > "$S/usage"
    touch "$S/offline"
    cleanup_run --space-only
    rm "$S/offline"
    echo 50 > "$S/usage"
    ADVANCE_DAYS=8 cleanup_run --space-only
    alerts 1
    grep '^<27>.*space reached 90% and there are no old logs' "$S/wire"
    check_state
    ADVANCE_DAYS=8 cleanup_run
    recovered 'Syslog storage: back to normal;'
}

@test "待寄的信超過七天後又達門檻，改寄新事件的發生信" {
    echo 90 > "$S/usage"
    touch "$S/offline"
    cleanup_run --space-only
    rm "$S/offline"
    ADVANCE_DAYS=8 cleanup_run --space-only
    alerts 1
    check_state 8 8
    echo 50 > "$S/usage"
    touch "$S/offline"
    ADVANCE_DAYS=16 cleanup_run --space-only
    grep -F 'back to normal' "$state"
    rm "$S/offline"
    echo 90 > "$S/usage"
    ADVANCE_DAYS=17 cleanup_run --space-only
    alerts 1
    grep '^<27>.*space reached 90% and there are no old logs' "$S/wire"
    check_state 17 17
}

@test "每分鐘檢查的判讀、讀取、刪除、狀態寫入及整體失敗警告只送標準錯誤" {
    echo 90 > "$S/usage"
    FAIL_STATE=1 cleanup_run --space-only
    [ -n "$stderr" ]
    [ ! -s "$S/wire" ]
    expected_status=1 cleanup_run --space-only --dir "$S/missing"
    [ -n "$stderr" ]
    [ ! -s "$S/wire" ]
    rotated "$old" invalid
    rotated "$old.1"
    expected_status=1 FAIL_READ="$logs/$old.1" FAIL_DELETE=1 cleanup_run --space-only
    [[ $stderr == *找不到有效時間戳記* && $stderr == *讀取失敗* && $stderr == *刪除失敗* ]]
    [ "$(wc -l < "$S/wire")" -eq 1 ]
    grep '^<27>.*old logs could not be deleted' "$S/wire"
}

@test "狀態寫入失敗時只警告，不留暫存檔" {
    cleanup_run
    cp -a "$S/state" "$S/before"
    echo 90 > "$S/usage"
    FAIL_STATE=1 cleanup_run
    warning
    alerts 0
    diff -r "$S/before" "$S/state"
}

@test "整個清理無法執行時送出警告" {
    rotated "$old"
    expected_status=1 cleanup_run --state "$S/missing/history.json"
    [ -f "$logs/$old" ]
    warning
    expected_status=1 cleanup_run --dir "$S/missing"
    warning
    alerts 0
}

@test "狀態損壞視為空白，成功傳送後恢復抑制重複警報" {
    echo 90 > "$S/usage"
    printf '{"last_active":%s.0,"pending":"Syslog storage: obsolete"}\n' "$NOW" > "$state"
    cleanup_run --space-only
    alerts 1
    grep '^<27>.*space reached 90%' "$S/wire"
    check_state
    printf '{"started":null,"last_active":%s.0,"pending":null}\n' "$NOW" > "$state"
    cleanup_run
    alerts 1
    check_state
    echo '{' > "$state"
    cleanup_run
    alerts 1
    check_state
    cleanup_run
    alerts 0
}

@test "試跑列出兩種刪除原因，不改檔案或狀態也不傳送" {
    rotated "$old"
    rotated "$today" "$recent"
    echo 95 > "$S/usage"
    echo '{}' > "$state"
    cp "$state" "$S/before"
    cp -a "$logs" "$S/original"
    cleanup_run --dry-run
    [[ $output == *"$old"* && $output == *"$today"* ]]
    [[ $output =~ 過期|天|age && $output =~ 空間|容量|space|% ]]
    diff -r "$S/original" "$logs"
    cmp "$S/before" "$state"
    [ ! -s "$S/wire" ]
}

@test "拒絕無效天數、百分比、目錄、缺少必要參數、無效位址與 UID 為 0 的帳號" {
    [ -f "$script" ]
    rotated "$old"
    dir=(--dir "$logs")
    history=(--state "$state")
    host=(--host 192.0.2.2)
    reject() {
        run python3 -I "$S/run.py" "$script" "$@"
        [ "$status" -ne 0 ]
        [[ $output != *Traceback* ]]
        LC_ALL=C grep -q '[^ -~]' <<< "$output"
        [ ! -e "$S/unexpected" ]
        [ -f "$logs/$old" ]
    }
    reject "${dir[@]}" "${history[@]}"
    reject "${dir[@]}" "${host[@]}"
    reject "${history[@]}" "${host[@]}"
    for address in 127.0.0.1 127.1.2.3 0.0.0.0 192.0.2.256 192.1 2001:db8::1 nas; do
        reject "${dir[@]}" "${history[@]}" --host "$address"
    done
    reject "${dir[@]}" "${history[@]}" "${host[@]}" --user admin
    reject --dir "$S/missing" "${history[@]}" "${host[@]}"
    for option in --unknown '--days bad' '--days 0' '--percent 0' '--percent 100'; do
        reject "${dir[@]}" "${history[@]}" "${host[@]}" $option
    done
}

@test "鎖定中正常結束且不刪除" {
    cleanup_run
    rotated "$old"
    lock=$(find "$S/state" -type f ! -path "$state")
    [ -f "$lock" ]
    exec 9<>"$lock"
    flock -n 9
    echo 90 > "$S/usage"
    cleanup_run --space-only
    [ -f "$logs/$old" ]
    [ ! -s "$S/wire" ]
    cleanup_run
    [ -f "$logs/$old" ]
    [ ! -s "$S/wire" ]
    exec 9>&-
}
