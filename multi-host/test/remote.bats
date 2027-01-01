#!/usr/bin/env bats
load helper

setup_file() {
    [ -f /.dockerenv ] && [ "$EUID" = 0 ] || skip "只在測試容器以 root 執行"
    start_hosts
}

teardown_file() {
    stop_hosts
}

remote_case() {
    : > "$LAB/auth"
    mkdir -p 'src/bin' 'src/data files'
    echo 資料 > 'src/data files/a'
    echo 設定 > src/config
    script=$T/src/bin/work.sh
    { echo '#!/usr/bin/env bash'; cat; } > "$script"
    chmod 755 "$script"
    remote=(run --root "$T/src" --yes)
    sudo_args=(--sudo --password-file "$LAB/password")
}

@test "不同帳號執行，保留相對路徑、空白、引號和空參數，結束時清除目錄" {
    remote_case <<'SH'
set -eu
base=$(realpath "$(dirname "$0")/..")
[[ -f $base/bin/work.sh && $base != "$3" ]]
[[ $(cat "$base/data files/a") == 資料 && $(cat "$base/config") == 設定 ]]
[[ $# == 4 && $2 == "a b'\"\$x" && -z $4 && /dev/null -ef /proc/$$/fd/0 ]]
printf '%s %s %s\n' "$1" "$(id -un)" "$base"
SH
    printf 'alpha node1\nbeta node2\ngamma node3\n' > hosts
    cli "${remote[@]}" --hosts-file hosts --only beta,alpha --with "$T/src/data files" --with "$T/src/config" "$script" '{host}' "a b'\"\$x" "$T/src" ''
    [ "$status" = 0 ]
    grep -q '^alpha mht1 /' log/alpha.log
    grep -q '^beta mht2 /' log/beta.log
    [ ! -e log/gamma.log ]
    local dir
    while read -r dir; do
        [ ! -e "$dir" ]
    done < <(awk '/^(alpha|beta) mht/{print $3}' log/*.log)
}

@test "預演不連線，首台無法連線就換下一台，錯誤密碼只驗證一次" {
    remote_case <<'SH'
echo 不該執行
SH
    echo wrong > wrong
    chmod 600 wrong
    local args=("${remote[@]}" --hosts offline,node3,node1,node2 --sudo --password-file "$T/wrong")
    cli "${args[@]}" --dry-run "$script"
    [ "$status" = 0 ]
    [ ! -s "$LAB/auth" ]
    cli "${args[@]}" "$script"
    [ "$status" = 1 ]
    [ "$(cat "$LAB/auth")" = mht1 ]
    run grep -rF 不該執行 log
    [ "$status" = 1 ]
}

@test "腳本回傳 69、77、255 都記為腳本失敗，後續主機仍會執行" {
    remote_case <<'SH'
echo "已執行 $1"
case $1 in
    red) exit 69 ;;
    green) exit 77 ;;
    blue) exit 255 ;;
esac
SH
    printf 'red node1\ngreen node2\nblue node3\nlast node1\n' > hosts
    cli "${remote[@]}" --jobs 1 --hosts-file hosts "$script" '{host}'
    [ "$status" = 1 ]
    [[ $output != *結果不明* && $output != *密碼錯誤* && $output != *連不上* ]]
    local host code
    for host in red green blue last; do
        grep -Fx "已執行 $host" "log/$host.log"
    done
    for code in 69 77 255; do
        grep -E "(^|[^0-9])$code([^0-9]|$)" <<< "$output"
    done
    retry_command
    [[ $retry == *'--hosts-file hosts'* && $retry == *'--only red,green,blue '* ]]
}

@test "使用別名清單重跑只送到失敗主機，sudo 執行時沒有終端機" {
    remote_case <<'SH'
[[ $EUID == 0 && ! -t 0 ]] || exit 5
echo "$1" >> "$2/ran"
if [[ $1 == west && ! -f $2/retry ]]; then exit 6; fi
SH
    printf 'east node1\nwest node2\n' > hosts
    cli "${remote[@]}" "${sudo_args[@]}" --hosts-file hosts --jobs 1 "$script" '{host}' "$T"
    [ "$status" = 1 ]
    [ "$(cat ran)" = $'east\nwest' ]
    retry_command
    [[ $retry == *'--hosts-file hosts'* && $retry == *'--only west '* ]]
    touch retry
    timeout 30 bash -c "$retry"
    [ "$(cat ran)" = $'east\nwest\nwest' ]
}

@test "連不上只跳過該台，第二輪套用首台限制和自訂成功碼" {
    remote_case <<'SH'
echo "已執行 $1"
exit 8
SH
    cli "${remote[@]}" --hosts offline,node1,node2 --first-alone --ok-codes 0,8 "$script" '{host}'
    [ "$status" = 1 ]
    grep -Fx '已執行 node1' log/node1.log
    grep -Fx '已執行 node2' log/node2.log
    retry_command
    [[ $retry == *'--hosts offline '* ]]
    cli "${remote[@]}" --hosts node1,node3 --first-alone "$script" '{host}'
    [ "$status" = 1 ]
    if [[ -e log/node3.log ]]; then
        run grep -F 已執行 log/node3.log
        [ "$status" = 1 ]
    fi
}

@test "主機的 sudo 不用密碼時也能收到檔案並執行" {
    remote_case <<'SH'
echo "$EUID $(cat "$(dirname "$0")/../config")"
SH
    cli "${remote[@]}" "${sudo_args[@]}" --hosts node3 --with "$T/src/config" "$script"
    [ "$status" = 0 ]
    grep -Fx '0 設定' log/node3.log
    run grep -rFf "$LAB/password" log
    [ "$status" = 1 ]
}

@test "沒有用 sudo 時登入檢查失敗不說成密碼錯誤" {
    remote_case <<'SH'
echo 不該執行
SH
    usermod -s /bin/false mht2
    cli "${remote[@]}" --hosts node2 "$script"
    usermod -s /bin/dash mht2
    [ "$status" = 1 ]
    [[ $output != *密碼錯誤* ]]
    run grep -F 不該執行 log/node2.log
    [ "$status" = 1 ]
}

@test "傳送範圍裡有密碼檔或檔案讀不到時不連線，--dry-run 在腳本後面時交給腳本" {
    remote_case <<'SH'
echo "收到 $1"
SH
    printf 'x\n' > own-password
    chmod 600 own-password
    ln own-password 'src/data files/link'
    cli "${remote[@]}" --hosts node1 --sudo --password-file "$T/own-password" --with "$T/src/data files" "$script" a
    [ "$status" = 2 ]
    [ ! -e log ]
    chmod -R a+rX "$T" && chmod 000 src/config
    run runuser -u nobody -- env MH_LOG_DIR=/tmp/mh-nobody setsid --wait bash "$MH" "${remote[@]}" --hosts node1 --with "$T/src/config" "$script"
    printf '%s\n' "$output"
    [ "$status" = 1 ]
    [[ $output == *沒有連線* && $output == *'未執行 1 台'* && $output == *只重跑這些主機* ]]
    [ -z "$(ls -A /tmp/mh-nobody)" ]
    rmdir /tmp/mh-nobody
    cli "${remote[@]}" --hosts node1 "$script" --dry-run
    [ "$status" = 0 ]
    grep -Fx '收到 --dry-run' log/node1.log
}

@test "遠端沒有執行腳本時不會因為自訂成功碼而算成功" {
    remote_case <<'SH'
echo 不該執行
SH
    printf '#!/bin/sh\nexit 1\n' > "$LAB/mktemp"
    chmod 755 "$LAB/mktemp"
    usermod -s "$LAB/shell" mht2
    printf '#!/bin/sh\nPATH=%s:$PATH exec /bin/dash "$@"\n' "$LAB" > "$LAB/shell"
    chmod 755 "$LAB/shell"
    cli "${remote[@]}" --hosts node2 --ok-codes 0,1 "$script"
    usermod -s /bin/dash mht2
    rm "$LAB/mktemp"
    [ "$status" = 1 ]
    [[ $output == *'失敗 1 台'* ]]
}

@test "執行到一半斷線時停止派工，腳本維持主機原本的 umask" {
    remote_case <<'SH'
umask
p=$PPID
while [ "$p" -gt 1 ]; do
    if [ "$(cat "/proc/$p/comm")" = sshd-session ] || [ "$(cat "/proc/$p/comm")" = sshd ]; then kill -9 "$p" 2>/dev/null && break; fi
    p=$(awk '/^PPid/{print $2}' "/proc/$p/status")
done
sleep 20
SH
    cli "${remote[@]}" --hosts node1,node2,node3 --disruptive "$script"
    [ "$status" = 1 ]
    [[ $output == *'失敗 1 台，未執行 2 台'* ]]
    grep -Fx "$(ssh node1 umask)" log/node1.log
    grep -F 結果不明 log/node1.log
}

@test "傳檔中斷或剛送完就斷線時不留下執行中的腳本" {
    mkdir -p src
    echo 'trap "echo 收到 >> $1; exit 0" TERM; echo 開始 >> $1; for i in $(seq 100); do sleep .1; done; echo 跑完 >> $1' > src/a.sh
    echo 附檔 > src/b
    tar -C src -b 1 -cf all.tar a.sh b
    size=$(stat -c %s src/a.sh)
    run bash -c 'source "$MH"; { echo MH-BEGIN; head -c "$1" all.tar; } | mh_receive a.sh "$T/mark"' _ "$((512 + (size + 511) / 512 * 512))"
    [[ $output != *RC* ]]
    [ ! -e mark ]
    for i in 1 2 3 4 5; do
        run timeout 15 bash -c 'source "$MH"; { echo MH-BEGIN; cat all.tar; echo MH-END; } | mh_receive a.sh "$T/mark"'
        [ "$status" = 0 ]
    done
    run grep -F 跑完 mark
    [ "$status" = 1 ]
}

@test "篩選名稱打錯時不執行" {
    remote_case <<'SH'
echo 不該執行
SH
    cli "${remote[@]}" --hosts node1 --only node1,nod2 "$script"
    [ "$status" = 2 ]
    [ ! -e log/node1.log ]
}

monitor_run() {
    remote_case <<'SH'
set -eu
trap 'echo TERM > "$1/term"; sleep .4; echo 已清理 > "$1/clean"; exit 0' TERM
realpath "$(dirname "$0")/.." > "$1/dir"
sleep 45 &
echo "$!" > "$1/child"
echo "$$" > "$1/ready"
wait "$!"
SH
    mkdir local-tmp
    export TMPDIR="$T/local-tmp"
    run timeout -k 3 75 python3 - "$1" bash "$MH" "${remote[@]}" "${sudo_args[@]}" --hosts node1 "$script" "$T" <<'PY'
from pathlib import Path
import os, pwd, signal, stat, subprocess, sys, time

def until(condition, seconds=15):
    end = time.monotonic() + seconds
    while not condition():
        assert time.monotonic() < end, "等待逾時"
        time.sleep(.05)

def processes():
    result = {}
    for p in Path("/proc").glob("[0-9]*"):
        try:
            fields = (p / "stat").read_bytes().rsplit(b") ", 1)[1].split()
            if fields[0] != b"Z":
                result[int(p.name)] = (p / "comm").read_text().strip()
        except (FileNotFoundError, ProcessLookupError):
            pass
    return result

def check_password():
    password = Path(os.environ["LAB"]) / "password"
    secret = password.read_bytes().strip()
    for p in Path("/proc").glob("[0-9]*"):
        for name in ("cmdline", "environ"):
            try:
                assert secret not in (p / name).read_bytes(), f"密碼出現在 {p}/{name}"
            except (PermissionError, FileNotFoundError, ProcessLookupError):
                pass
    for root in ("/tmp", "/var/tmp", "/home", "/root", os.getcwd()):
        for p in Path(root).rglob("*"):
            try:
                if p != password and stat.S_ISREG(p.lstat().st_mode):
                    with p.open("rb") as f:
                        tail = b""
                        while chunk := f.read(65536):
                            assert secret not in tail + chunk, f"密碼出現在 {p}"
                            tail = chunk[-len(secret):]
            except FileNotFoundError:
                pass

before = processes()
with open("screen", "w") as screen:
    proc = subprocess.Popen(sys.argv[2:], stdin=subprocess.DEVNULL, stdout=screen,
                            stderr=screen, start_new_session=True)
    try:
        until(lambda: Path("ready").exists() and Path("ready").stat().st_size)
        directory = Path("dir").read_text().strip()
        assert directory and Path(directory).is_dir()
        running = processes()
        new = running.keys() - before.keys()
        assert {int(Path(f).read_text()) for f in ("ready", "child")} <= new
        check_password()
        if sys.argv[1] == "interrupt":
            proc.send_signal(signal.SIGINT)
            time.sleep(.1)
            if proc.poll() is None:
                proc.send_signal(signal.SIGTERM)
            assert proc.wait(40) == 130
        else:
            uid = pwd.getpwnam("mht1").pw_uid
            sessions = [pid for pid in new if running[pid].startswith("sshd")
                        and f"Uid:\t{uid}\t" in Path(f"/proc/{pid}/status").read_text()]
            assert len(sessions) == 1
            os.kill(sessions[0], signal.SIGKILL)
            assert proc.wait(40) == 1
            assert "結果不明" in Path("screen").read_text() + Path("log/node1.log").read_text()
        until(lambda: Path("clean").exists() and not Path(directory).exists())
        assert Path("term").read_text().strip() == "TERM"
        until(lambda: not (processes().keys() - before.keys()))
        assert not list(Path("local-tmp").iterdir())
        check_password()
    finally:
        if proc.poll() is None:
            proc.terminate()
            proc.wait(35)
PY
    printf '%s\n' "$output"
    [ "$status" = 0 ]
}

@test "中斷兩次仍完成遠端 TERM 清理，沒有殘留程序、暫存目錄或密碼外洩" {
    monitor_run interrupt
}

@test "執行期間 SSH 中斷時回報結果不明並清理遠端群組" {
    monitor_run disconnect
}
