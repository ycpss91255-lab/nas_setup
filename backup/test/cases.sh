#!/usr/bin/env bash
set -uo pipefail
S=/src/nas-backup-to-usb.sh
FAILED=0
check() {
    if [ "$2" = "$3" ]; then echo "ok      $1"; else echo "not ok  $1"; echo "        預期:$2"; echo "        實際:$3"; FAILED=1; fi
}
setup() {
    T=$(mktemp -d)
    mkdir -p "$T/src/ldap" "$T/src/@Recycle" "$T/src/keys" "$T/usb"
    echo data > "$T/src/ldap/a.exp"
    echo junk > "$T/src/@Recycle/old"
    head -c 48 /dev/urandom | base64 > "$T/src/keys/usb-backup.key"
    chmod 600 "$T/src/keys/usb-backup.key"
    echo other > "$T/src/keys/other"
}
run() { NOW="$1" bash "$S" --src "$T/src" --dest "$T/usb/nas-backup" --key "$T/src/keys/usb-backup.key" "${@:2}"; }

setup
run 20261223 >/dev/null 2>&1
check "產生每日加密檔" "yes" "$([ -f "$T/usb/nas-backup/daily/nas-backup-20261223.tar.gz.enc" ] && echo yes || echo no)"
check "加密檔不是明文 tar" "no" "$(gzip -t "$T/usb/nas-backup/daily/nas-backup-20261223.tar.gz.enc" 2>/dev/null && echo yes || echo no)"
OUT=$(mktemp -d)
openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass file:"$T/src/keys/usb-backup.key" -in "$T/usb/nas-backup/daily/nas-backup-20261223.tar.gz.enc" | tar xzf - -C "$OUT"
check "用金鑰可以還原內容" "data" "$(cat "$OUT/ldap/a.exp" 2>/dev/null)"
check "不備份 @Recycle" "no" "$([ -e "$OUT/@Recycle" ] && echo yes || echo no)"
check "不備份加密金鑰本身" "no" "$([ -e "$OUT/keys/usb-backup.key" ] && echo yes || echo no)"
check "keys 內其他檔案照常備份" "other" "$(cat "$OUT/keys/other" 2>/dev/null)"
check "有 sha256 檔且相符" "OK" "$(cd "$T/usb/nas-backup/daily" && sha256sum -c nas-backup-20261223.tar.gz.enc.sha256 2>/dev/null | awk '{print $2}')"
check "週三不產生每週檔" "0" "$(ls "$T/usb/nas-backup/weekly" 2>/dev/null | wc -l)"
check "不留暫存檔" "0" "$(find "$T/usb" -name '*.tmp*' | wc -l)"

run 20261227 >/dev/null 2>&1
check "週日另存每週檔" "yes" "$([ -f "$T/usb/nas-backup/weekly/nas-backup-20261227.tar.gz.enc" ] && echo yes || echo no)"

setup
for d in 01 02 03 04 05 06 07 08 09 10; do run 202612$d >/dev/null 2>&1; done
check "每日只保留 7 份" "7" "$(ls "$T/usb/nas-backup/daily" | grep -c '\.enc$')"
check "保留最新的每日檔" "nas-backup-20261210.tar.gz.enc" "$(ls "$T/usb/nas-backup/daily" | grep '\.enc$' | sort | tail -1)"
check "刪掉最舊的每日檔" "no" "$([ -e "$T/usb/nas-backup/daily/nas-backup-20261203.tar.gz.enc" ] && echo yes || echo no)"
check "sha256 檔跟著刪" "7" "$(ls "$T/usb/nas-backup/daily" | grep -c '\.sha256$')"

setup
for d in 20261101 20261108 20261115 20261122 20261129 20261206; do run $d >/dev/null 2>&1; done
check "每週只保留 4 份" "4" "$(ls "$T/usb/nas-backup/weekly" | grep -c '\.enc$')"
check "保留最新的每週檔" "nas-backup-20261206.tar.gz.enc" "$(ls "$T/usb/nas-backup/weekly" | grep '\.enc$' | sort | tail -1)"

setup
run 20261223 --keep-daily 2 >/dev/null 2>&1
run 20261224 --keep-daily 2 >/dev/null 2>&1
run 20261225 --keep-daily 2 >/dev/null 2>&1
check "--keep-daily 可調" "2" "$(ls "$T/usb/nas-backup/daily" | grep -c '\.enc$')"

setup
rmdir "$T/usb"
run 20261223 >/dev/null 2>&1; RC=$?
check "USB 沒掛載時失敗" "1" "$RC"
check "USB 沒掛載時不建立目的地" "no" "$([ -e "$T/usb" ] && echo yes || echo no)"

setup
rm "$T/src/keys/usb-backup.key"
run 20261223 >/dev/null 2>&1; RC=$?
check "沒有金鑰時失敗" "1" "$RC"
check "沒有金鑰時不產生檔案" "0" "$(find "$T/usb" -type f | wc -l)"

setup
chmod 644 "$T/src/keys/usb-backup.key"
run 20261223 >/dev/null 2>&1; RC=$?
check "金鑰權限不是 600 時失敗" "1" "$RC"

setup
bash "$S" --init-key "$T/new.key" >/dev/null 2>&1
check "--init-key 建立 600 金鑰" "600" "$(stat -c %a "$T/new.key" 2>/dev/null)"
check "--init-key 金鑰長度足夠" "yes" "$([ "$(wc -c < "$T/new.key")" -ge 32 ] && echo yes || echo no)"
bash "$S" --init-key "$T/new.key" >/dev/null 2>&1; RC=$?
check "--init-key 不覆蓋既有金鑰" "1" "$RC"

listen() {
    rm -f "$T/port" "$T/recv"
    python3 -c '
import socket,sys
s=socket.socket(); s.bind(("127.0.0.1",0)); s.listen(5)
open(sys.argv[1],"w").write(str(s.getsockname()[1]))
out=open(sys.argv[2],"ab",buffering=0)
while True:
    c,_=s.accept()
    while True:
        d=c.recv(4096)
        if not d: break
        out.write(d)
    c.close()
' "$T/port" "$T/recv" &
    LPID=$!
    for _ in $(seq 50); do [ -s "$T/port" ] && break; sleep 0.1; done
}
waitrecv() { for _ in $(seq 30); do grep -q "$1" "$T/recv" 2>/dev/null && break; sleep 0.1; done; }

setup
listen
run 20261223 --syslog-host 127.0.0.1 --syslog-port "$(cat "$T/port")" >/dev/null 2>&1; RC=$?
waitrecv 完成
check "--syslog-host 時成功" "0" "$RC"
check "--syslog-host 用 TCP 送完成紀錄" "yes" "$(grep -Eq '^<13>[A-Z][a-z]{2} [ 0-9][0-9] [0-9:]{8} [^ ]+ nas-backup-usb: 完成 ' "$T/recv" 2>/dev/null && echo yes || echo no)"
rmdir "$T/usb/nas-backup/weekly" 2>/dev/null
rm -rf "$T/usb"
run 20261224 --syslog-host 127.0.0.1 --syslog-port "$(cat "$T/port")" >/dev/null 2>&1
waitrecv error
check "失敗時以 user.err 送出" "yes" "$(grep -Eq '^<11>.* nas-backup-usb: error: ' "$T/recv" 2>/dev/null && echo yes || echo no)"
kill "$LPID" 2>/dev/null; wait "$LPID" 2>/dev/null

setup
ERR=$(run 20261223 --syslog-host 127.0.0.1 --syslog-port 1 2>&1 >/dev/null); RC=$?
check "syslog 連不上時備份照常完成" "0" "$RC"
check "syslog 連不上時 stderr 有警告" "yes" "$(printf '%s' "$ERR" | grep -q syslog && echo yes || echo no)"
check "syslog 連不上時仍產生備份" "yes" "$([ -f "$T/usb/nas-backup/daily/nas-backup-20261223.tar.gz.enc" ] && echo yes || echo no)"

setup
run 20261223 --syslog-host 127.0.0.1 --syslog-port abc >/dev/null 2>&1; RC=$?
check "--syslog-port 不是數字時報錯" "2" "$RC"

setup
( umask 000; run 20261223 >/dev/null 2>&1 )
check "umask 000 下備份檔仍是 600" "600" "$(stat -c %a "$T/usb/nas-backup/daily/nas-backup-20261223.tar.gz.enc" 2>/dev/null)"
check "umask 000 下 sha256 檔仍是 600" "600" "$(stat -c %a "$T/usb/nas-backup/daily/nas-backup-20261223.tar.gz.enc.sha256" 2>/dev/null)"
( umask 000; run 20261227 >/dev/null 2>&1 )
check "umask 000 下每週檔仍是 600" "600" "$(stat -c %a "$T/usb/nas-backup/weekly/nas-backup-20261227.tar.gz.enc" 2>/dev/null)"
check "已存在的 sha256 檔改成 600" "600" "$(chmod 644 "$T/usb/nas-backup/daily/nas-backup-20261223.tar.gz.enc.sha256"; ( umask 000; run 20261223 >/dev/null 2>&1 ); stat -c %a "$T/usb/nas-backup/daily/nas-backup-20261223.tar.gz.enc.sha256")"

setup
run 20261223 --bogus >/dev/null 2>&1; RC=$?
check "未知參數報錯" "2" "$RC"

[ "$FAILED" = 0 ] && echo "全部通過"
exit "$FAILED"
