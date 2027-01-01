#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"
    export S TZ=UTC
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
import datetime
import os
from pathlib import Path
import runpy
import socket
import sys
import threading
import time

root = Path(os.environ["S"])
offset = datetime.timedelta(days=int(os.environ.get("ADVANCE_DAYS", "0")))
clock = time.time
time.time = lambda: clock() + offset.total_seconds()

class DateTime(datetime.datetime):
    @classmethod
    def now(cls, tz=None):
        return super().now(tz) + offset

    @classmethod
    def utcnow(cls):
        return super().utcnow() + offset

datetime.datetime = DateTime

def usage(path):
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

cleanup_run() {
    run python3 -I "$S/run.py" "$script" --dir "$logs" --state "$state" --host 192.0.2.2 "$@"
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$S/unexpected" ]
}

alerts() {
    [ "$(grep -c '^<27>' "$S/wire")" -eq "$1" ]
}

@test "只刪除過期檔案，每次只送一行資訊，不發警報" {
    rotated "$old"
    rotated "$old.1"
    rotated "$today" "$recent"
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
    cleanup_run
    [ -f "$logs/$old" ]
    [[ $output == *"$old"* ]] || grep -F "$old" "$S/wire"
}

@test "空間達門檻依日期與數字序號刪除，低於門檻立即停止" {
    rotated "$old.11" "$recent"
    for suffix in '' .2 .10; do
        rotated "$today$suffix" invalid
    done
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
    echo "91 $unit" > "$S/usage"
    cleanup_run
    [ ! -e "$logs/$today" ]
    [ ! -e "$logs/$today.2" ]
    [ -f "$logs/$today.10" ]
    [ "$(wc -l < "$S/calls")" -eq 2 ]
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

@test "無檔案可刪時每次事件只警告一次，距最後一次達門檻超過七天才再送" {
    echo 90 > "$S/usage"
    cleanup_run
    alerts 1
    grep -F 'Syslog storage: space reached 90% and there are no old logs left to delete; new logs may be lost.' "$S/wire"
    [ -s "$state" ]
    ADVANCE_DAYS=6 cleanup_run
    alerts 0
    ADVANCE_DAYS=8 cleanup_run
    alerts 0
    ADVANCE_DAYS=16 cleanup_run
    alerts 1
}

@test "警報傳送失敗下次重試" {
    echo 90 > "$S/usage"
    touch "$S/offline"
    cleanup_run
    [ -n "$output" ]
    rm "$S/offline"
    cleanup_run
    alerts 1
    cleanup_run
    alerts 0
}

@test "狀態損壞視為空白，成功傳送後恢復抑制重複警報" {
    echo '{' > "$state"
    echo 90 > "$S/usage"
    cleanup_run
    alerts 1
    python3 -I -m json.tool "$state"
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

@test "拒絕無效天數、百分比、目錄、缺少必要參數與本機回送位址" {
    [ -f "$script" ]
    rotated "$old"
    dir=(--dir "$logs")
    history=(--state "$state")
    host=(--host 192.0.2.2)
    reject() {
        run python3 -I "$S/run.py" "$script" "$@"
        [ "$status" -ne 0 ]
        [ ! -e "$S/unexpected" ]
        [ -f "$logs/$old" ]
    }
    reject "${dir[@]}" "${history[@]}"
    reject "${dir[@]}" "${host[@]}"
    reject "${history[@]}" "${host[@]}"
    reject "${dir[@]}" "${history[@]}" --host "$(python3 -I -c 'import socket; print(socket.gethostbyname("localhost"))')"
    reject --dir "$S/missing" "${history[@]}" "${host[@]}"
    for option in '--days 0' '--percent 0' '--percent 100'; do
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
    cleanup_run
    [ -f "$logs/$old" ]
    [ ! -s "$S/wire" ]
    exec 9>&-
}
