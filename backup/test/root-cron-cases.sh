#!/usr/bin/env bash
set -uo pipefail
R=/repo
S=$R/backup/nas-root-cron.sh
FAILED=0
check() {
    if [ "$2" = "$3" ]; then echo "ok      $1"; else echo "not ok  $1"; echo "        預期:$2"; echo "        實際:$3"; FAILED=1; fi
}
has() { if printf '%s' "$2" | grep -qF -- "$3"; then echo "ok      $1"; else echo "not ok  $1"; echo "        找不到:$3"; echo "$2" | sed 's/^/        | /' | head -40; FAILED=1; fi; }
hasnt() { if printf '%s' "$2" | grep -qF -- "$3"; then echo "not ok  $1"; echo "        不該有:$3"; FAILED=1; else echo "ok      $1"; fi; }

acl_extra() {
    python3 - "$1" <<'PY'
import os,struct,sys
p=sys.argv[1]
out=[]
for a in ("system.posix_acl_access","system.posix_acl_default"):
    try: b=os.getxattr(p,a)
    except OSError: continue
    for i in range(4,len(b),8):
        t,_,_=struct.unpack("<HHI",b[i:i+8])
        if a.endswith("default") or t in (2,8,0x10): out.append(a.split("_")[-1]+":"+str(t))
print(" ".join(out) or "none")
PY
}

mkfake() {
    B=$(mktemp -d)
    mkdir -p "$B/bin" "$B/share/nas-backup/scripts" "$B/etc" "$B/spool" "$B/usb/nas-backup/daily" "$B/usb/nas-backup/weekly" "$B/home"
    cat > "$B/bin/docker" <<'EOF'
#!/bin/bash
echo "docker $*" >> "$CALLS"
[ "$1" = run ] || exit 0
shift
envs=()
inner=""
srcd=$(mktemp -d)
while [ $# -gt 0 ]; do
    case "$1" in
        --rm|-i) shift ;;
        --network|--user|-u) shift 2 ;;
        -v)
            src=${2%%:*}; rest=${2#*:}; dst=${rest%%:*}
            [ -e "$src" ] || mkdir -p "$src"
            case "$dst" in
                /nrc-inner.sh) inner=$src ;;
                /nb) envs+=("NB=$src") ;;
                /cfg/crontab) envs+=("CFG=$src") ;;
                /spool) envs+=("SPOOLD=$src") ;;
                /usb) envs+=("USBD=$src") ;;
                /restore) envs+=("RESTORE=$src") ;;
                /p) envs+=("PD=$src") ;;
                /src/*) cp "$src" "$srcd/${dst#/src/}"; envs+=("SRCD=$srcd") ;;
                *) echo "fake docker: 不認得的掛載 $dst" >&2; exit 99 ;;
            esac
            shift 2 ;;
        -e) envs+=("$2"); shift 2 ;;
        -*) shift ;;
        *) break ;;
    esac
done
shift
[ "${1:-}" = sh ] && [ "${2:-}" = /nrc-inner.sh ] && { shift 2; set -- busybox sh "$inner" "$@"; }
env "${envs[@]}" "$@"
rc=$?
rm -rf "$srcd"
exit $rc
EOF
    cat > "$B/bin/ps" <<'EOF'
#!/bin/sh
echo "  PID USER       VSZ STAT COMMAND"
[ -n "${MANY_PROCS:-}" ] && seq 1 20000 | sed 's/$/ admin 100 S \/bin\/sleep 1000/'
[ -n "${NO_CROND:-}" ] || echo "17316 admin     10920 S   /usr/sbin/crond -d 9 -c /tmp/cron/crontabs"
EOF
    chmod 755 "$B/bin/docker" "$B/bin/ps"
    printf '0 3 * * * /sbin/qfstrim\n0 4 * * * /sbin/hwclock -s\n' > "$B/etc/crontab"
    chmod 666 "$B/etc/crontab"
    cp "$B/etc/crontab" "$B/spool/admin"
    chmod 600 "$B/spool/admin"
    chown 1000:100 "$B/share/nas-backup/scripts"
    chmod 777 "$B/share/nas-backup/scripts"
    setfacl -m u:1000:rwx,g:0:rwx,d:u:1000:rwx "$B/share/nas-backup/scripts"
    head -c 48 /dev/urandom | base64 > "$B/key"
    chmod 600 "$B/key"
    cat > "$B/cfg.env" <<EOF
DOCKER=$B/bin/docker
IMAGE=test-image
NAS_BACKUP=$B/share/nas-backup
CRONTAB=$B/etc/crontab
SPOOL=$B/spool
SYSLOG_HOST=192.0.2.10
USB_DEST=$B/usb/nas-backup
USB_KEY=$B/key
EOF
    export CALLS="$B/calls"
    : > "$CALLS"
}
nrc() { PATH="$B/bin:$PATH" bash "$S" --config "$B/cfg.env" "$@"; }
mkbackup() {
    T=$(mktemp -d)
    mkdir -p "$T/ldap" "$T/keys"
    echo data > "$T/ldap/a.exp"
    chown 1234:5678 "$T/ldap/a.exp"
    echo other > "$T/keys/other"
    f="$B/usb/nas-backup/daily/nas-backup-$1.tar.gz.enc"
    tar -czf - -C "$T" . | openssl enc -aes-256-cbc -salt -pbkdf2 -iter 200000 -pass file:"$B/key" -out "$f"
    ( cd "$B/usb/nas-backup/daily" && sha256sum "nas-backup-$1.tar.gz.enc" > "nas-backup-$1.tar.gz.enc.sha256" )
    chmod 600 "$f" "$f.sha256"
    rm -rf "$T"
}
mkfake
OUT=$(nrc --help 2>&1); RC=$?
check "--help 結束碼 0" "0" "$RC"
has "--help 是中文並列出指令" "$OUT" "status"
has "--help 列出 deploy" "$OUT" "deploy"
has "--help 列出 usb-restore" "$OUT" "usb-restore"
hasnt "--help 不列出舊項目" "$OUT" "fix-homes"

mkfake
cp "$B/etc/crontab" "$B/before"
scripts="$B/share/nas-backup/scripts"
before_acl=$(acl_extra "$scripts")
OUT=$(nrc deploy fix-homes 2>&1); RC=$?
check "deploy fix-homes 結束碼 2" "2" "$RC"
has "拒絕舊項目" "$OUT" "不認得的 deploy 項目"
check "拒絕舊項目時 crontab 不變" "same" "$(cmp -s "$B/before" "$B/etc/crontab" && echo same || echo diff)"
check "拒絕舊項目時 crontab 權限不變" "666" "$(stat -c %a "$B/etc/crontab")"
check "拒絕舊項目時 scripts 仍是空的" "" "$(ls -A "$scripts")"
check "拒絕舊項目時 scripts 權限不變" "777 1000:100" "$(stat -c '%a %u:%g' "$scripts")"
check "拒絕舊項目時 scripts ACL 不變" "$before_acl" "$(acl_extra "$scripts")"

mkfake
printf 'FIX_HOMES_GID=1000000\n' >> "$B/cfg.env"
OUT=$(nrc deploy all 2>&1); RC=$?
check "舊設定不影響 deploy all" "0" "$RC"
check "deploy all 只部署 USB 備份腳本" "nas-backup-to-usb.sh" "$(ls -A "$B/share/nas-backup/scripts")"
check "deploy all 有 USB 備份排程" "1" "$(grep -cF nas-backup-to-usb.sh "$B/etc/crontab")"
hasnt "deploy all 不加入舊排程" "$(cat "$B/etc/crontab")" "fix-homes.sh"

mkfake
old_line="*/15 * * * * /bin/bash $B/share/nas-backup/scripts/fix-homes.sh --homes /share/homes --gid 1000000 --syslog-host 192.0.2.10 >/dev/null 2>&1"
echo "$old_line" >> "$B/etc/crontab"
cp "$B/etc/crontab" "$B/spool/admin"
OUT=$(nrc deploy usb-backup 2>&1); RC=$?
check "已有舊排程時 deploy usb-backup 成功" "0" "$RC"
check "deploy usb-backup 原樣保留舊排程" "$old_line" "$(grep -F fix-homes.sh "$B/etc/crontab")"
mkbackup "$(date +%Y%m%d)"
OUT=$(nrc status 2>&1); RC=$?
check "已有舊排程時 status 通過" "0" "$RC"

mkfake
OUT=$(nrc deploy usb-backup 2>&1); RC=$?
check "deploy usb-backup 成功" "0" "$RC"
UB="$B/share/nas-backup/scripts/nas-backup-to-usb.sh"
check "usb-backup 腳本內容與 repo 相同" "$(sha256sum < $R/backup/nas-backup-to-usb.sh)" "$(sha256sum < "$UB" 2>/dev/null)"
check "usb-backup 腳本 root 擁有 755" "755 0:0" "$(stat -c '%a %u:%g' "$UB" 2>/dev/null)"
check "scripts 資料夾改成 root 755" "755 0:0" "$(stat -c '%a %u:%g' "$B/share/nas-backup/scripts")"
check "scripts 資料夾沒有多餘 ACL" "none" "$(acl_extra "$B/share/nas-backup/scripts")"
check "usb-backup 腳本沒有多餘 ACL" "none" "$(acl_extra "$UB")"
check "crontab 改成 644" "644 0:0" "$(stat -c '%a %u:%g' "$B/etc/crontab")"
LINE_UB="30 2 * * * /bin/bash $UB --dest $B/usb/nas-backup --src $B/share/nas-backup --key $B/key --syslog-host 192.0.2.10 >/dev/null 2>&1"
check "crontab 有 usb-backup 一行" "$LINE_UB" "$(grep -F nas-backup-to-usb.sh "$B/etc/crontab")"
check "原本的排程保留且順序不變" "0 3 * * * /sbin/qfstrim|0 4 * * * /sbin/hwclock -s" "$(grep -vF nas-backup-to-usb.sh "$B/etc/crontab" | paste -sd'|')"
check "spool 與 crontab 相同" "same" "$(cmp -s "$B/etc/crontab" "$B/spool/admin" && echo same || echo diff)"
check "spool 保持 600" "600" "$(stat -c %a "$B/spool/admin")"
check "有通知 crond 重新載入" "admin" "$(cat "$B/spool/cron.update" 2>/dev/null)"
check "修改前的 crontab 有備份" "1" "$(ls "$B/share/nas-backup/root-cron-backup/" 2>/dev/null | grep -c '^crontab\.config\.')"
check "備份資料夾 700" "700" "$(stat -c %a "$B/share/nas-backup/root-cron-backup" 2>/dev/null)"
has "docker 用 --network none" "$(cat "$CALLS")" "--network none"
hasnt "docker 不掛整個根目錄" "$(cat "$CALLS")" "-v /:"

cp "$B/etc/crontab" "$B/before"
rm -f "$B/spool/cron.update"
OUT=$(nrc deploy usb-backup 2>&1); RC=$?
check "重跑 deploy 成功" "0" "$RC"
check "重跑 crontab 不變" "same" "$(cmp -s "$B/before" "$B/etc/crontab" && echo same || echo diff)"
check "重跑沒有變動就不通知 crond" "no" "$([ -e "$B/spool/cron.update" ] && echo yes || echo no)"
has "重跑印出沒有變動" "$OUT" "排程不變"

sed -i 's#--syslog-host 192.0.2.10#--syslog-host 192.0.2.11#' "$B/etc/crontab"
printf '0 5 * * * /bin/true\n' >> "$B/etc/crontab"
cp "$B/etc/crontab" "$B/spool/admin"
nrc deploy usb-backup >/dev/null 2>&1
check "設定改了就原地取代舊行" "0 3 * * * /sbin/qfstrim|0 4 * * * /sbin/hwclock -s|$LINE_UB|0 5 * * * /bin/true" "$(paste -sd'|' "$B/etc/crontab")"

mkfake
echo old > "$B/share/nas-backup/scripts/nas-backup-to-usb.sh"
nrc deploy usb-backup >/dev/null 2>&1
check "取代前的舊腳本有備份(600)" "600 old" "$(f=$(ls "$B/share/nas-backup/root-cron-backup/"nas-backup-to-usb.sh.* 2>/dev/null | head -1); [ -n "$f" ] && echo "$(stat -c %a "$f") $(cat "$f")")"

mkfake
sed -i 's/^SYSLOG_HOST=.*/SYSLOG_HOST="1.2.3.4 ; rm -rf x"/' "$B/cfg.env"
nrc deploy usb-backup >/dev/null 2>&1; RC=$?
check "syslog host 含空白分號時拒絕" "2" "$RC"
check "拒絕時 crontab 不變" "0 3 * * * /sbin/qfstrim|0 4 * * * /sbin/hwclock -s" "$(paste -sd'|' "$B/etc/crontab")"

mkfake
printf 'USB_MAX_AGE_DAYS=abc\n' >> "$B/cfg.env"
nrc deploy usb-backup >/dev/null 2>&1; RC=$?
check "USB_MAX_AGE_DAYS 不是數字時拒絕 deploy" "2" "$RC"

mkfake
printf 'USB_SCHEDULE="*/15 * * * * %%"\n' >> "$B/cfg.env"
nrc deploy usb-backup >/dev/null 2>&1; RC=$?
check "排程格式錯誤時拒絕" "2" "$RC"

mkfake
sed -i '/^USB_DEST=/d' "$B/cfg.env"
nrc deploy usb-backup >/dev/null 2>&1; RC=$?
check "沒設 USB_DEST 時拒絕" "2" "$RC"

mkfake
nrc deploy usb-backup >/dev/null 2>&1
mkbackup "$(date +%Y%m%d)"
OUT=$(nrc status 2>&1); RC=$?
check "部署後 status 全部通過" "0" "$RC"
hasnt "status 沒有 NG" "$OUT" "NG"
has "status 檢查 crond" "$OUT" "crond"
has "status 檢查 USB 備份" "$OUT" "nas-backup-$(date +%Y%m%d).tar.gz.enc"

cp "$B/etc/crontab" "$B/good"
grep -vF nas-backup-to-usb.sh "$B/good" > "$B/etc/crontab"
OUT=$(nrc status 2>&1); RC=$?
check "排程被刪掉時 status 失敗" "1" "$RC"
has "status 指出 usb-backup 排程" "$OUT" "NG  nas-backup-to-usb.sh 排程有 0 行"
cat "$B/good" > "$B/etc/crontab"

chmod 666 "$B/etc/crontab"
OUT=$(nrc status 2>&1); RC=$?
check "crontab 權限被改回 666 時 status 失敗" "1" "$RC"
chmod 644 "$B/etc/crontab"

echo "x" >> "$B/spool/admin"
OUT=$(nrc status 2>&1); RC=$?
check "spool 與 crontab 不同時 status 失敗" "1" "$RC"
cp "$B/etc/crontab" "$B/spool/admin"

echo "# x" >> "$B/share/nas-backup/scripts/nas-backup-to-usb.sh"
OUT=$(nrc status 2>&1); RC=$?
check "腳本內容與 repo 不同時 status 失敗" "1" "$RC"
cp $R/backup/nas-backup-to-usb.sh "$B/share/nas-backup/scripts/nas-backup-to-usb.sh"

setfacl -m u:1000:rwx "$B/share/nas-backup/scripts/nas-backup-to-usb.sh"
OUT=$(nrc status 2>&1); RC=$?
check "腳本有其他帳號可寫的 ACL 時 status 失敗" "1" "$RC"
setfacl -b "$B/share/nas-backup/scripts/nas-backup-to-usb.sh"

chown 1000:100 "$B/share/nas-backup/scripts"
OUT=$(nrc status 2>&1); RC=$?
check "scripts 資料夾擁有者不是 root 時 status 失敗" "1" "$RC"
chown 0:0 "$B/share/nas-backup/scripts"

OUT=$(MANY_PROCS=1 nrc status 2>&1); RC=$?
check "行程很多時仍找得到 crond" "0" "$RC"

OUT=$(NO_CROND=1 nrc status 2>&1); RC=$?
check "crond 沒在跑時 status 失敗" "1" "$RC"

chmod 644 "$B/usb/nas-backup/daily/"*.enc
OUT=$(nrc status 2>&1); RC=$?
check "USB 備份檔不是 600 時 status 失敗" "1" "$RC"
chmod 600 "$B/usb/nas-backup/daily/"*.enc

OUT=$(nrc status 2>&1); RC=$?
check "恢復後 status 再次通過" "0" "$RC"

mkfake
nrc deploy usb-backup >/dev/null 2>&1
mkbackup 20200101
OUT=$(nrc status 2>&1); RC=$?
check "USB 最新備份太舊時 status 失敗" "1" "$RC"

mkfake
chmod 666 "$B/etc/crontab"
OUT=$(nrc fix-perms 2>&1); RC=$?
check "fix-perms 成功" "0" "$RC"
check "fix-perms 後 crontab 644" "644 0:0" "$(stat -c '%a %u:%g' "$B/etc/crontab")"
check "fix-perms 後 scripts 沒有多餘 ACL" "none" "$(acl_extra "$B/share/nas-backup/scripts")"

mkfake
mkbackup 20261229
OUT=$(nrc usb-verify --date 20261229 2>&1); RC=$?
check "usb-verify 成功" "0" "$RC"
has "usb-verify 檢查 sha256" "$OUT" "sha256 OK"
has "usb-verify 列出筆數" "$OUT" "筆"
echo junk >> "$B/usb/nas-backup/daily/nas-backup-20261229.tar.gz.enc"
OUT=$(nrc usb-verify --date 20261229 2>&1); RC=$?
check "備份檔被改過時 usb-verify 失敗" "1" "$RC"

mkfake
mkbackup 20261229
OUT=$(nrc usb-verify 2>&1); RC=$?
check "usb-verify 沒給日期用最新一份" "0" "$RC"
has "usb-verify 印出檔名" "$OUT" "nas-backup-20261229.tar.gz.enc"

mkfake
mkbackup 20261229
OUT=$(nrc usb-restore --date 20261229 --to "$B/home/restore-test" 2>&1); RC=$?
check "usb-restore 成功" "0" "$RC"
check "還原內容正確" "data" "$(cat "$B/home/restore-test/data/ldap/a.exp" 2>/dev/null)"
check "還原保留數字擁有者" "1234:5678" "$(stat -c '%u:%g' "$B/home/restore-test/data/ldap/a.exp" 2>/dev/null)"
check "還原資料夾 700" "700" "$(stat -c %a "$B/home/restore-test" 2>/dev/null)"
OUT=$(nrc usb-restore --date 20261229 --to "$B/home/restore-test" 2>&1); RC=$?
check "還原目的地已存在時拒絕" "2" "$RC"
OUT=$(nrc usb-restore --date 20261229 --to "$B/share/nas-backup/restore" 2>&1); RC=$?
check "還原到備份資料夾底下時拒絕" "2" "$RC"
check "拒絕時沒有建立資料夾" "no" "$([ -e "$B/share/nas-backup/restore" ] && echo yes || echo no)"
OUT=$(nrc usb-restore --date 20261229 --to restore-rel 2>&1); RC=$?
check "還原目的地不是絕對路徑時拒絕" "2" "$RC"
OUT=$(nrc usb-restore-clean --to "$B/home/restore-test" 2>&1); RC=$?
check "usb-restore-clean 成功" "0" "$RC"
check "usb-restore-clean 刪掉還原資料夾" "no" "$([ -e "$B/home/restore-test" ] && echo yes || echo no)"

mkfake
printf '# 0 1 * * * /bin/bash %s/share/nas-backup/scripts/nas-backup-to-usb.sh --disabled\n0 2 * * * /bin/bash %s/share/nas-backup/scripts/nas-backup-to-usb.sh.old --x\n' "$B" "$B" >> "$B/etc/crontab"
cp "$B/etc/crontab" "$B/spool/admin"
nrc deploy usb-backup >/dev/null 2>&1
check "註解掉的排程保留" "1" "$(grep -c '^# 0 1 .*nas-backup-to-usb.sh --disabled' "$B/etc/crontab")"
check "名稱相似的排程保留" "1" "$(grep -c 'nas-backup-to-usb.sh.old --x' "$B/etc/crontab")"
check "usb-backup 排程只有一行" "1" "$(grep -v '^#' "$B/etc/crontab" | grep -c 'nas-backup-to-usb.sh --')"

mkfake
mkdir -p "$B/real-nb"
mv "$B/share/nas-backup/scripts" "$B/real-nb/"
rmdir "$B/share/nas-backup"
ln -s "$B/real-nb" "$B/share/nas-backup"
printf '*/15 * * * * /bin/bash %s/real-nb/scripts/nas-backup-to-usb.sh --old\n' "$B" >> "$B/etc/crontab"
cp "$B/etc/crontab" "$B/spool/admin"
nrc deploy usb-backup >/dev/null 2>&1; RC=$?
check "實際路徑寫的舊排程取代時 deploy 成功" "0" "$RC"
check "實際路徑寫的舊排程也被取代" "30 2 * * * /bin/bash $B/share/nas-backup/scripts/nas-backup-to-usb.sh --dest $B/usb/nas-backup --src $B/share/nas-backup --key $B/key --syslog-host 192.0.2.10 >/dev/null 2>&1" "$(grep -F nas-backup-to-usb.sh "$B/etc/crontab")"
mkbackup "$(date +%Y%m%d)"
OUT=$(nrc status 2>&1); RC=$?
check "實際路徑取代後 status 通過" "0" "$RC"

mkfake
printf '0 9 * * * /bin/true\n' > "$B/orig"
cat "$B/orig" > "$B/etc/crontab"
cp "$B/etc/crontab" "$B/spool/admin"
nrc deploy all >/dev/null 2>&1
check "deploy all 保留最原始的 crontab 備份" "yes" "$(for f in "$B/share/nas-backup/root-cron-backup/"crontab.config.*; do cmp -s "$f" "$B/orig" && echo yes; done | head -1)"

mkfake
chmod 775 "$B/share/nas-backup"
setfacl -m u:1000:rwx,d:u:1000:rwx "$B/share/nas-backup"
before_acl=$(acl_extra "$B/share/nas-backup")
nrc deploy all >/dev/null 2>&1
check "預設 deploy 不改備份資料夾本身的權限" "775" "$(stat -c %a "$B/share/nas-backup")"
check "預設 deploy 不改備份資料夾本身的 ACL" "$before_acl" "$(acl_extra "$B/share/nas-backup")"
mkbackup "$(date +%Y%m%d)"
OUT=$(nrc status 2>&1); RC=$?
check "預設 status 不因備份資料夾本身可寫而失敗" "0" "$RC"
has "預設 status 提醒備份資料夾本身可寫" "$OUT" "注意"
nrc fix-perms >/dev/null 2>&1
check "預設 fix-perms 不改備份資料夾本身" "775 $before_acl" "$(stat -c %a "$B/share/nas-backup") $(acl_extra "$B/share/nas-backup")"
printf 'TIGHTEN_NAS_BACKUP=yes\n' >> "$B/cfg.env"
OUT=$(nrc status 2>&1); RC=$?
check "TIGHTEN_NAS_BACKUP=yes 時 status 失敗" "1" "$RC"
nrc fix-perms >/dev/null 2>&1
check "TIGHTEN_NAS_BACKUP=yes 時 fix-perms 收緊備份資料夾本身" "755 none" "$(stat -c %a "$B/share/nas-backup") $(acl_extra "$B/share/nas-backup")"
sed -i '/^TIGHTEN_NAS_BACKUP=/d' "$B/cfg.env"

mkfake
rm -f "$B/spool/admin"
ln -s "$B/etc/crontab" "$B/spool/admin"
chmod 644 "$B/etc/crontab"
OUT=$(nrc deploy usb-backup 2>&1); RC=$?
check "開機後 spool 是連到 crontab 的符號連結時 deploy 成功" "0" "$RC"
check "符號連結保留" "yes" "$([ -L "$B/spool/admin" ] && echo yes || echo no)"
check "crontab 有新排程" "1" "$(grep -c nas-backup-to-usb.sh "$B/etc/crontab")"
check "仍通知 crond 重新載入" "admin" "$(cat "$B/spool/cron.update" 2>/dev/null)"
OUT=$(nrc status 2>&1)
hasnt "spool 是連到 crontab 的符號連結時 status 沒有 spool NG" "$(echo "$OUT" | grep NG | grep -E 'spool|admin')" "NG"
mkfake
nrc deploy all >/dev/null 2>&1
mkbackup "$(date +%Y%m%d)"
OUT=$(nrc status 2>&1); RC=$?
check "spool 權限測試前 status 通過" "0" "$RC"
chmod 644 "$B/spool/admin"
OUT=$(nrc status 2>&1); RC=$?
check "spool 權限不是 600 時 status 失敗" "1" "$RC"
nrc fix-perms >/dev/null 2>&1
check "fix-perms 修 spool 權限" "600 0:0" "$(stat -c '%a %u:%g' "$B/spool/admin")"
echo secret > "$B/outside"; chmod 600 "$B/outside"
OUT=$(nrc status 2>&1); RC=$?
check "符號連結測試前 status 通過" "0" "$RC"
ln -s "$B/outside" "$B/share/nas-backup/scripts/link.sh"
OUT=$(nrc status 2>&1); RC=$?
check "scripts 裡有符號連結時 status 失敗" "1" "$RC"
nrc fix-perms >/dev/null 2>&1
check "fix-perms 不跟隨符號連結" "600" "$(stat -c %a "$B/outside")"
rm -f "$B/share/nas-backup/scripts/link.sh"

mkfake
OUT=$(PATH="$B/bin:$PATH" bash "$S" --config "$B/nope.env" status 2>&1); RC=$?
check "設定檔不存在時報錯" "2" "$RC"
grep -v '^USB_' "$B/cfg.env" > "$B/empty.env"
OUT=$(PATH="$B/bin:$PATH" bash "$S" --config "$B/empty.env" deploy all 2>&1); RC=$?
check "沒填 USB_DEST 時 deploy all 結束碼 2" "2" "$RC"
has "沒填 USB_DEST 時 deploy all 說明原因" "$OUT" "設定檔沒有任何要部署的項目"
nrc fix-perms >/dev/null 2>&1
OUT=$(PATH="$B/bin:$PATH" bash "$S" --config "$B/empty.env" status 2>&1); RC=$?
check "沒填 USB_DEST 時其他檢查都是 ok" "" "$(echo "$OUT" | grep '^NG' | grep -v 'USB_DEST 沒填')"
check "沒有任何項目時 status 失敗" "1" "$RC"
has "status 指出 USB_DEST 沒填" "$OUT" "USB_DEST 沒填"
nrc deploy all >/dev/null 2>&1
mkbackup "$(date +%Y%m%d)"
OUT=$(nrc status 2>&1); RC=$?
check "crontab 不存在測試前 status 通過" "0" "$RC"
sed -i "s#^CRONTAB=.*#CRONTAB=$B/etc/missing#" "$B/cfg.env"
OUT=$(nrc status 2>&1); RC=$?
check "crontab 不存在時 status 失敗" "1" "$RC"
check "crontab 不存在時不會被建成資料夾" "no" "$([ -e "$B/etc/missing" ] && echo yes || echo no)"

mkfake
printf 'USB_KEY=%s/other.key\n' "$B" >> "$B/cfg.env"
nrc deploy usb-backup >/dev/null 2>&1
has "自訂金鑰時排程帶 --key" "$(cat "$B/etc/crontab")" "--key $B/other.key"

mkfake
printf 'USB_SCHEDULE="*/0 * * * *"\n' >> "$B/cfg.env"
nrc deploy usb-backup >/dev/null 2>&1; RC=$?
check "間隔 0 的排程拒絕" "2" "$RC"

mkfake
mkbackup 20261228
mkbackup 20261229
cp "$B/usb/nas-backup/daily/nas-backup-20261228.tar.gz.enc.sha256" "$B/usb/nas-backup/daily/nas-backup-20261229.tar.gz.enc.sha256"
OUT=$(nrc usb-verify --date 20261229 2>&1); RC=$?
check "sha256 檔指向別天時 usb-verify 失敗" "1" "$RC"

mkfake
mkbackup 20261229
nrc usb-restore --date 20261229 --to "$B/home/r1" >/dev/null 2>&1
check "還原的資料在 data 底下" "data" "$(cat "$B/home/r1/data/ldap/a.exp" 2>/dev/null)"
check "還原資料夾沒有多餘 ACL" "none" "$(acl_extra "$B/home/r1")"
mkdir "$B/home/r2"
ln -s "$B/home/r2" "$B/home/r3"
OUT=$(nrc usb-restore-clean --to "$B/home/r3" 2>&1); RC=$?
check "usb-restore-clean 拒絕符號連結" "2" "$RC"
nrc usb-restore-clean --to "$B/home/r1" >/dev/null 2>&1
check "usb-restore-clean 刪掉自己建的資料夾" "no" "$([ -e "$B/home/r1" ] && echo yes || echo no)"

mkfake
mkdir -p "$B/share/nas-backup/keys"
chown 1000:100 "$B/share/nas-backup/keys"; chmod 755 "$B/share/nas-backup/keys"
ln -s keys "$B/share/nas-backup/root-cron-backup"
OUT=$(nrc deploy usb-backup 2>&1); RC=$?
check "備份資料夾是符號連結時 deploy 失敗" "1" "$RC"
check "不改符號連結指向的資料夾" "755 1000:100" "$(stat -c '%a %u:%g' "$B/share/nas-backup/keys")"
rm -f "$B/share/nas-backup/root-cron-backup"
nrc deploy usb-backup >/dev/null 2>&1
mkbackup "$(date +%Y%m%d)"
OUT=$(nrc status 2>&1); RC=$?
check "備份資料夾符號連結測試前 status 通過" "0" "$RC"
mv "$B/share/nas-backup/root-cron-backup" "$B/share/nas-backup/keys/rcb"
ln -s keys/rcb "$B/share/nas-backup/root-cron-backup"
OUT=$(nrc status 2>&1); RC=$?
check "備份資料夾是符號連結時 status 失敗" "1" "$RC"
rm -f "$B/share/nas-backup/root-cron-backup"

mkfake
OUT=$(nrc usb-verify --date 19990101 2>&1)
hasnt "錯誤訊息不帶結束碼" "$OUT" ".enc 1"

mkfake
nrc deploy all >/dev/null 2>&1
mkbackup "$(date +%Y%m%d)"
mkbackup 29991231
OUT=$(nrc status 2>&1); RC=$?
check "未來日期的備份檔讓 status 失敗" "1" "$RC"

mkfake
mkbackup 20261229
mkdir -p /zz-top-$$ && : > /zz-top-$$/.nas-root-cron-restore
OUT=$(nrc usb-restore-clean --to /zz-top-$$ 2>&1); RC=$?
check "usb-restore-clean 拒絕第一層資料夾" "2" "$RC"
check "第一層資料夾還在" "yes" "$([ -d /zz-top-$$ ] && echo yes || echo no)"
rm -rf /zz-top-$$
hasnt "不會把 / 掛進容器" "$(cat "$CALLS")" "-v /:/p"
OUT=$(nrc usb-restore --date 20261229 --to "$B/home/r9/" 2>&1); RC=$?
check "--to 結尾有 / 時拒絕" "2" "$RC"
mkdir -p "$B/home/planted"
: > "$B/home/planted/.nas-root-cron-restore"
chown 1000:100 "$B/home/planted/.nas-root-cron-restore"
OUT=$(nrc usb-restore-clean --to "$B/home/planted" 2>&1); RC=$?
check "標記檔不是 root 擁有時拒絕刪除" "2" "$RC"
check "拒絕時資料夾還在" "yes" "$([ -d "$B/home/planted" ] && echo yes || echo no)"

mkfake
mkbackup 20261229
mkdir -p "$B/home/acl"
setfacl -m d:u:1000:rwx,u:1000:rwx "$B/home/acl"
echo junk >> "$B/usb/nas-backup/daily/nas-backup-20261229.tar.gz.enc"
( cd "$B/usb/nas-backup/daily" && sha256sum nas-backup-20261229.tar.gz.enc > nas-backup-20261229.tar.gz.enc.sha256 )
nrc usb-restore --date 20261229 --to "$B/home/acl/r" >/dev/null 2>&1; RC=$?
check "解密失敗時 usb-restore 失敗" "1" "$RC"
check "解密失敗時還原資料夾沒有繼承來的 ACL" "none" "$(acl_extra "$B/home/acl/r")"
check "解密失敗時 data 沒有繼承來的 ACL" "none" "$([ -d "$B/home/acl/r/data" ] && acl_extra "$B/home/acl/r/data" || echo none)"
check "還原資料夾擁有者是 root" "0:0" "$(stat -c %u:%g "$B/home/acl/r")"

mkfake
sed -i "s#^NAS_BACKUP=.*#NAS_BACKUP=$B/share/nas-backup/#" "$B/cfg.env"
nrc deploy usb-backup >/dev/null 2>&1; RC=$?
check "NAS_BACKUP 結尾有 / 時拒絕" "2" "$RC"

mkfake
sed -i "s#^USB_DEST=.*#USB_DEST=usb/nas-backup#" "$B/cfg.env"
nrc deploy usb-backup >/dev/null 2>&1; RC=$?
check "USB_DEST 不是絕對路徑時拒絕" "2" "$RC"

mkfake
printf 'USB_MAX_AGE_DAYS=2d\n' >> "$B/cfg.env"
nrc status >/dev/null 2>&1; RC=$?
check "USB_MAX_AGE_DAYS 不是數字時拒絕" "2" "$RC"

mkfake
rm -f "$B/spool/admin"
ln -s "$B/elsewhere" "$B/spool/admin"
nrc deploy usb-backup >/dev/null 2>&1; RC=$?
check "spool 是符號連結時 deploy 失敗" "1" "$RC"
check "不寫到符號連結指向的地方" "no" "$([ -e "$B/elsewhere" ] && echo yes || echo no)"

mkfake
nrc deploy all >/dev/null 2>&1
mkbackup "$(date +%Y%m%d)"
mkdir -p "$B/x"
mv "$B/spool" "$B/x/spool"
chmod 755 "$B/x"
sed -i "s#^SPOOL=.*#SPOOL=$B/x/spool#" "$B/cfg.env"
OUT=$(nrc status 2>&1); RC=$?
check "spool 上層測試前 status 通過" "0" "$RC"
chmod 777 "$B/x"
OUT=$(nrc status 2>&1); RC=$?
check "spool 的上層其他帳號可寫時 status 失敗" "1" "$RC"
has "status 指出 spool 上層" "$OUT" "NG  上層資料夾 $B/x "

mkfake
nrc deploy all >/dev/null 2>&1
mkbackup "$(date +%Y%m%d)"
mv "$B/share/nas-backup" "$B/real2"
ln -s "$B/real2" "$B/share/nas-backup"
OUT=$(nrc status 2>&1); RC=$?
check "NAS_BACKUP 是 root 的符號連結時 status 通過" "0" "$RC"
rm -f "$B/share/nas-backup"
mv "$B/real2" "$B/share/nas-backup"
mv "$B/share/nas-backup" "$B/real2"
ln -s "$B/real2" "$B/share/nas-backup"
chown -h 1000:100 "$B/share/nas-backup"
OUT=$(nrc status 2>&1); RC=$?
check "NAS_BACKUP 符號連結不是 root 擁有時 status 失敗" "1" "$RC"

mkfake
nrc deploy all >/dev/null 2>&1
mkbackup "$(date +%Y%m%d)"
mkdir -p "$B/x"
mv "$B/spool" "$B/x/spool"
chmod 777 "$B/x"
sed -i "s#^SPOOL=.*#SPOOL=$B/x/spool#" "$B/cfg.env"
printf 'ACCEPT_WRITABLE="/tmp %s/x"\n' "$B" >> "$B/cfg.env"
OUT=$(nrc status 2>&1); RC=$?
check "已接受的上層資料夾不算失敗" "0" "$RC"
has "已接受的上層資料夾印注意" "$OUT" "注意"
check "預設已接受 /tmp" "yes" "$(grep -q '^ACCEPT_WRITABLE="/tmp"$' "$S" && echo yes || echo no)"

mkfake
nrc deploy all >/dev/null 2>&1
mkbackup "$(date +%Y%m%d)"
setfacl -m u:1000:rwx,g:0:rwx,d:u:1000:rwx "$B/share/nas-backup/root-cron-backup"
OUT=$(nrc status 2>&1); RC=$?
check "預設時 root-cron-backup 繼承的 ACL 不算失敗" "0" "$RC"
has "預設時 root-cron-backup 繼承的 ACL 印注意" "$OUT" "root-cron-backup"
printf 'TIGHTEN_NAS_BACKUP=yes\n' >> "$B/cfg.env"
OUT=$(nrc status 2>&1); RC=$?
check "TIGHTEN_NAS_BACKUP=yes 時 root-cron-backup 的 ACL 算失敗" "1" "$RC"

mkfake
mkdir -p "$B/home/important"
echo keep > "$B/home/important/f"
OUT=$(nrc usb-restore-clean --to "$B/home/important" 2>&1); RC=$?
check "usb-restore-clean 拒絕刪不是 usb-restore 建的資料夾" "2" "$RC"
check "拒絕時資料保留" "keep" "$(cat "$B/home/important/f" 2>/dev/null)"
OUT=$(nrc usb-restore-clean --to "$B/home/important/.." 2>&1); RC=$?
check "usb-restore-clean 拒絕 .." "2" "$RC"
check "拒絕 .. 時資料保留" "keep" "$(cat "$B/home/important/f" 2>/dev/null)"
OUT=$(nrc usb-restore-clean --to "$B/share/nas-backup" 2>&1); RC=$?
check "usb-restore-clean 拒絕刪備份資料夾本身" "2" "$RC"
check "備份資料夾還在" "yes" "$([ -d "$B/share/nas-backup/scripts" ] && echo yes || echo no)"

mkfake
OUT=$(nrc bogus 2>&1); RC=$?
check "未知指令報錯" "2" "$RC"

[ "$FAILED" = 0 ] && echo "全部通過"
exit "$FAILED"
