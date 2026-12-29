#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
把名稱和 LDAP 帳號不同的本機帳號換成 LDAP 帳號:
家目錄整個搬到 LDAP 帳號家目錄底下的 from-<舊帳號>/,確認內容一致後鎖定本機帳號。
刪除本機帳號要另外加 --delete,並在確認時輸入舊帳號名稱。

用法(在目標機器上,用 root 執行):
  sudo bash migrate-local-account.sh here  --local <舊帳號> --ldap <LDAP 帳號> [--delete] [--dry-run]
  sudo bash migrate-local-account.sh check --local <舊帳號> --ldap <LDAP 帳號>

遇到下列情況會停下,什麼都不改:
  舊帳號 uid < 1000(系統帳號)、LDAP 帳號查不到、舊帳號有執行中的程序、
  crontab、linger、~/.config/systemd/user 底下有 unit、目的地已存在、
  --ldap 不是 LDAP 帳號(只查 sss)或有同名本機帳號、舊家目錄不在 /home/<帳號>、
  擁有者不對、和其他帳號共用、是掛載點、和目的地不在同一個檔案系統。
中途失敗時重跑會接著做(家目錄已搬走時先確認和上次的清單一致)。

會做的事:
  1. 備份 passwd、shadow、group、gshadow、subuid、subgid 到 /root/backup-<日期>/
  2. LDAP 帳號沒有家目錄就建立(0750,內容來自 /etc/skel)
  3. 搬家目錄前後各做一份清單(每個檔案的 sha256、symlink 目標、檔案數、位元組),
     不一致就停下,不刪帳號,資料留在目的地
  4. 一致才 chown 成 LDAP 帳號,鎖定本機帳號(鎖密碼、帳號到期、shell 改 /usr/sbin/nologin)
  5. 有 --delete 時，顯示帳號與搬移結果，在終端機輸入舊帳號名稱確認後才 userdel(不加 -r)、
     刪同名群組、刪 subuid/subgid 的行;沒有確認就只鎖定，結束碼非零
  6. LDAP 帳號家目錄留一份 HANDOVER-from-<舊帳號>.md
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

DRY=0
DELETE=0
SKIP_CHOWN=0
OLD=""
NEW=""
STAMP="$(date +%Y%m%d)"
BACKUP="/root/backup-$STAMP"
NAME_RE='^[a-z_][a-z0-9_.-]*$'

manifest() {
    (
        cd "$1"
        find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
        find . -type l -printf 'symlink %p -> %l\n' | LC_ALL=C sort
        printf 'files=%s dirs=%s links=%s bytes=%s\n' \
            "$(find . -type f | wc -l)" "$(find . -type d | wc -l)" "$(find . -type l | wc -l)" \
            "$(find . -type f -printf '%s\n' | awk '{s+=$1} END {print s+0}')"
    )
}

load() {
    [ -n "$OLD" ] && [ -n "$NEW" ] || die "要給 --local 和 --ldap(請看 --help)"
    [[ "$OLD" =~ $NAME_RE ]] || die "帳號名稱不合法:$OLD"
    [[ "$NEW" =~ $NAME_RE ]] || die "帳號名稱不合法:$NEW"
    [ "$OLD" != "$NEW" ] || die "--local 和 --ldap 相同;同名的帳號請用 fix-local-uid.sh --merge-to-ldap"
    local ent
    [ -z "$(awk -F: -v u="$NEW" '$1 == u' /etc/passwd)" ] \
        || die "$NEW 在 /etc/passwd 有同名的本機帳號,不能當成 LDAP 帳號(同名帳號請用 fix-local-uid.sh --merge-to-ldap)"
    ent="$(getent -s sss passwd "$NEW")" || die "LDAP 查不到帳號 $NEW(只查 sss;sssd 有在跑嗎?)"
    NEW_UID="$(cut -d: -f3 <<<"$ent")"
    NEW_GID="$(cut -d: -f4 <<<"$ent")"
    NEW_HOME="$(cut -d: -f6 <<<"$ent")"
    [[ "$NEW_UID" =~ ^[0-9]+$ ]] && [ "$NEW_UID" -ge 1000 ] || die "LDAP 帳號 $NEW 的 uid $NEW_UID 小於 1000,不處理"
    [[ "$NEW_HOME" =~ ^/home/[^/]+$ ]] || die "$NEW 的家目錄 $NEW_HOME 不在 /home/<帳號> 這一層,不處理"
    [ ! -L "$NEW_HOME" ] || die "$NEW 的家目錄 $NEW_HOME 是 symlink,不處理"
    DEST="$NEW_HOME/from-$OLD"
    NOTE="$NEW_HOME/HANDOVER-from-$OLD.md"
    ent="$(awk -F: -v u="$OLD" '$1 == u {print; exit}' /etc/passwd)"
    if [ -z "$ent" ]; then
        DONE=1
        return 0
    fi
    DONE=0
    MOVED=0
    OLD_UID="$(cut -d: -f3 <<<"$ent")"
    OLD_GID="$(cut -d: -f4 <<<"$ent")"
    OLD_HOME="$(cut -d: -f6 <<<"$ent")"
    [ "$OLD_UID" -ge 1000 ] || die "$OLD 是系統帳號(uid $OLD_UID < 1000),不處理"
    [ "$OLD_UID" != "$NEW_UID" ] || die "$OLD 和 $NEW 的 uid 相同($OLD_UID)"
    [[ "$OLD_HOME" =~ ^/home/[^/]+$ ]] || die "$OLD 的家目錄 $OLD_HOME 不在 /home/<帳號> 這一層,不處理"
    if [ ! -e "$OLD_HOME" ] && [ ! -L "$OLD_HOME" ] && [ -d "$DEST" ] && [ ! -L "$DEST" ]; then
        MOVED=1
        return 0
    fi
    [ -d "$OLD_HOME" ] && [ ! -L "$OLD_HOME" ] || die "$OLD 的家目錄不存在或是 symlink:$OLD_HOME"
    [ "$(stat -c %u "$OLD_HOME")" = "$OLD_UID" ] || die "$OLD_HOME 的擁有者不是 $OLD(uid $OLD_UID),不處理"
    local other
    other="$(awk -F: -v u="$OLD" -v h="$OLD_HOME" '$1 != u && ($6 == h || index($6, h "/") == 1) {print $1}' /etc/passwd | paste -sd, -)"
    [ -z "$other" ] || die "$OLD 的家目錄 $OLD_HOME 和其他帳號共用:$other"
    ! mountpoint -q "$OLD_HOME" || die "$OLD 的家目錄 $OLD_HOME 是掛載點,不處理"
    other="$(awk -v h="$OLD_HOME/" 'index($2, h) == 1 {print $2}' /proc/mounts | paste -sd, -)"
    [ -z "$other" ] || die "$OLD 的家目錄底下有掛載點:$other"
    case "$NEW_HOME/" in "$OLD_HOME"/*) die "$NEW 的家目錄在 $OLD 的家目錄裡面,不能搬" ;; esac
}

blockers() {
    local out
    if out="$(pgrep -a -u "$OLD" 2>/dev/null)"; then
        echo "有執行中的程序:"; sed 's/^/    /' <<<"$out"
    fi
    if command -v crontab >/dev/null 2>&1 && out="$(crontab -l -u "$OLD" 2>/dev/null)"; then
        echo "有 crontab:"; sed 's/^/    /' <<<"$out" | head -20
    elif [ -e "/var/spool/cron/crontabs/$OLD" ]; then
        echo "有 crontab:/var/spool/cron/crontabs/$OLD"
    fi
    [ ! -e "/var/lib/systemd/linger/$OLD" ] || echo "開了 linger(/var/lib/systemd/linger/$OLD)"
    local ud="$OLD_HOME/.config/systemd/user"
    [ "$MOVED" -eq 0 ] || ud="$DEST/.config/systemd/user"
    if [ -d "$ud" ] && [ -n "$(find "$ud" -mindepth 1 -print -quit)" ]; then
        echo "有使用者 systemd unit:"; find "$ud" -mindepth 1 | sed 's/^/    /' | head -20
    fi
    [ "$MOVED" -eq 0 ] || return 0
    if [ -e "$DEST" ] || [ -L "$DEST" ]; then echo "目的地已存在:$DEST"; fi
    local tgt="$NEW_HOME"
    [ -d "$tgt" ] || tgt="$(dirname "$NEW_HOME")"
    if [ "$(stat -c %d "$OLD_HOME")" != "$(stat -c %d "$tgt")" ]; then
        echo "$OLD_HOME 和 $tgt 不在同一個檔案系統(mv 會變成複製再刪除,中途失敗兩邊各剩一半),請手動複製"
    fi
}

summary() {
    echo "舊帳號      :$OLD(uid $OLD_UID,家目錄 $OLD_HOME)"
    echo "LDAP 帳號   :$NEW(uid $NEW_UID,gid $NEW_GID,家目錄 $NEW_HOME)"
    echo "目的地      :$DEST"
    echo "備份        :$BACKUP"
}

check() {
    load
    if [ "$DONE" -eq 1 ]; then
        [ -e "$DEST" ] || die "本機沒有帳號 $OLD"
        log "$OLD 已經處理過(資料在 $DEST);here 會補做剩下的步驟"
        return 0
    fi
    [ "$MOVED" -eq 0 ] || { log "$OLD 的家目錄已經搬到 $DEST,帳號沒有刪除;要刪除請用 here --delete"; return 0; }
    summary
    local b; b="$(blockers)"
    if [ -n "$b" ]; then echo "$b"; echo "有上面的項目,不能搬"; return 1; fi
    echo "可以搬"
}

backup_files() {
    install -d -m 0700 "$BACKUP"
    local f
    for f in passwd shadow group gshadow subuid subgid; do
        [ -e "/etc/$f" ] || continue
        [ -e "$BACKUP/$f" ] || cp -a "/etc/$f" "$BACKUP/$f"
        cp -a "/etc/$f" "$BACKUP/$f.before-$OLD"
    done
}

ensure_new_home() {
    [ ! -d "$NEW_HOME" ] || return 0
    log "建立 $NEW 的家目錄 $NEW_HOME"
    install -d -o "$NEW_UID" -g "$NEW_GID" -m 0750 "$NEW_HOME"
    cp -a /etc/skel/. "$NEW_HOME/"
    chown -R "$NEW_UID:$NEW_GID" "$NEW_HOME"
    chmod 0750 "$NEW_HOME"
}

drop_sub_lines() {
    local f tmp n="$OLD_UID"
    if getent passwd "$OLD_UID" >/dev/null; then
        echo "uid $OLD_UID 還有其他帳號在用,subuid/subgid 裡以 $OLD_UID 開頭的行留著" >&2
        n=""
    fi
    for f in /etc/subuid /etc/subgid; do
        [ -e "$f" ] || continue
        tmp="$(mktemp "$f.migrate.XXXXXX")"
        if awk -F: -v u="$OLD" -v n="$n" '$1 != u && (n == "" || $1 != n)' "$f" > "$tmp" \
            && chown --reference="$f" "$tmp" && chmod --reference="$f" "$tmp" && mv -f "$tmp" "$f"; then
            continue
        fi
        rm -f "$tmp"
        die "寫入 $f 失敗,原檔沒有改變"
    done
}

write_note() {
    local src="$BACKUP/HANDOVER-from-$OLD.md"
    printf '%s %s 帳號交接(%s)\n\n' '#' "$OLD" "$(date +%F)" > "$src"
    cat >> "$src" <<TXT
本機帳號 \`$OLD\`(uid $OLD_UID,gid $OLD_GID)$1,家目錄 \`$OLD_HOME\` 整個搬到 \`$DEST\`(含點檔)。

- 搬移前檢查:沒有執行中的程序、crontab、linger、使用者 systemd unit。
- 搬移前後的檔案清單(sha256、symlink 目標、檔案數、位元組)一致,清單在 \`$BACKUP/\`。
- \`.ssh/authorized_keys\` 等設定只是搬過來,沒有啟用;需要的自己挑出來用。
- 帳號資料庫的備份在 \`$BACKUP/\`。
TXT
    if [ -e "$NOTE" ] || [ -L "$NOTE" ]; then
        echo "警告:$NOTE 已經存在(或是 symlink),沒有寫交接說明;內容在 $src" >&2
        return 0
    fi
    if ! ( umask 027; dd if="$src" of="$NOTE" conv=excl oflag=nofollow status=none ) 2>/dev/null; then
        echo "警告:無法建立 $NOTE,沒有寫交接說明;內容在 $src" >&2
        return 0
    fi
    chown -h "$NEW_UID:$NEW_GID" "$NOTE"
}

own_note() {
    [ -f "$NOTE" ] && [ ! -L "$NOTE" ] && [ "$(stat -c %u "$NOTE")" = "$NEW_UID" ] || return 1
    local src; src="$(latest "HANDOVER-from-$OLD.md")"
    [ -n "$src" ] && [ -f "$src" ] || return 1
    cmp -s -n "$(stat -c %s "$src")" "$src" "$NOTE"
}
note_locked() { [ -e "$NOTE" ] && ! [ -L "$NOTE" ] && ! own_note && { echo "警告:$NOTE 已經存在，不是這支腳本寫的，沒有寫交接說明" >&2; return 0; }; own_note || write_note "已鎖定(沒有刪除;要刪除請用 here --delete)"; }
note_deleted() {
    if [ -e "$NOTE" ] && ! [ -L "$NOTE" ] && ! own_note; then
        echo "警告:$NOTE 已經存在，不是這支腳本寫的，沒有補上刪除紀錄" >&2
        return 0
    fi
    if own_note; then
        printf '\n- %s:確認後刪除了本機帳號 `%s`。\n' "$(date +%F)" "$OLD" \
            | dd of="$NOTE" oflag=append,nofollow conv=notrunc status=none 2>/dev/null \
            || echo "警告:無法在 $NOTE 補上刪除紀錄" >&2
        return 0
    fi
    write_note "已刪除"
}

latest() { find /root -maxdepth 2 -path "/root/backup-*/$1" 2>/dev/null | sort | tail -1; }

leftovers() {
    local ent
    ent="$(f="$(latest "passwd.before-$OLD")"; [ -z "$f" ] || awk -F: -v u="$OLD" '$1 == u {print; exit}' "$f")"
    OLD_UID="$(cut -d: -f3 <<<"$ent")"
    OLD_GID="$(cut -d: -f4 <<<"$ent")"
    OLD_HOME="$(cut -d: -f6 <<<"$ent")"
    if [ -n "$(awk -F: -v u="$OLD" '$1 == u' /etc/group)" ]; then
        log "刪除剩下的群組 $OLD"
        groupdel "$OLD" || echo "警告:群組 $OLD 刪不掉,請手動處理" >&2
    fi
    if [ -n "$OLD_UID" ]; then
        drop_sub_lines
        if [ ! -e "$NOTE" ] && [ ! -L "$NOTE" ]; then install -d -m 0700 "$BACKUP"; write_note "已刪除"; fi
    else
        OLD_UID=""
        echo "警告:找不到 $OLD 的備份紀錄,subuid/subgid 只刪名稱相同的行,沒有寫交接說明" >&2
        drop_sub_lines
    fi
}

here() {
    [ "$DRY" -eq 1 ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    load
    if [ "$DONE" -eq 1 ]; then
        [ -e "$DEST" ] || die "本機沒有帳號 $OLD"
        if [ "$DELETE" -eq 0 ]; then
            log "$OLD 已經處理過(資料在 $DEST);剩下的同名群組、subuid/subgid 要清請加 --delete"
            return 0
        fi
        [ "$DRY" -eq 1 ] || leftovers
        log "$OLD 已經處理過(資料在 $DEST)"
        return 0
    fi
    if [ "$MOVED" -eq 1 ]; then
        summary
        local b; b="$(blockers)"
        [ -z "$b" ] || { echo "$b"; die "有上面的項目,先和本人確認處理完再跑"; }
        local pre post
        pre="$(latest "migrate-$OLD-manifest-pre.txt")"
        post="$(latest "migrate-$OLD-manifest-post.txt")"
        [ -n "$pre" ] && [ -n "$post" ] || die "$OLD 的家目錄已經不在,但找不到搬移時的清單,請手動確認 $DEST"
        cmp -s "$pre" "$post" || die "上次搬移前後的清單不一致($pre、$post),請手動確認 $DEST"
        local cur
        cur="$(manifest "$DEST")" || die "讀不到 $DEST 的檔案清單,請手動確認"
        if [ "$cur" != "$(cat "$pre")" ]; then
            locked || die "$DEST 和上次搬移前的清單不一致,請手動確認"
            echo "注意:$DEST 和搬移時的清單不一致($OLD 已鎖定，可能是 $NEW 改過;不再 chown):"
            diff "$pre" - <<<"$cur" | head -20 || true
            SKIP_CHOWN=1
        else
            log "家目錄已經搬到 $DEST,內容和上次的清單一致,接著做"
        fi
        [ "$DRY" -eq 0 ] || { echo "  (dry-run) 接著$([ "$SKIP_CHOWN" -eq 1 ] || echo " chown、")鎖定帳號$([ "$DELETE" -eq 0 ] || echo "、確認後 userdel、清理")"; return 0; }
        BACKUP="$(dirname "$pre")"
        PRE="$pre"
        finish
        return 0
    fi
    summary
    local b; b="$(blockers)"
    [ -z "$b" ] || { echo "$b"; die "有上面的項目,先和本人確認處理完再跑"; }
    if [ "$DRY" -eq 1 ]; then
        echo "  (dry-run) 備份帳號檔到 $BACKUP"
        echo "  (dry-run) mv $OLD_HOME $DEST,前後比對檔案清單"
        echo "  (dry-run) chown -R -h $NEW_UID:$NEW_GID $DEST"
        echo "  (dry-run) 鎖定 $OLD(鎖密碼、shell 改 /usr/sbin/nologin)"
        [ "$DELETE" -eq 0 ] || echo "  (dry-run) 輸入 $OLD 確認後 userdel $OLD、groupdel $OLD、刪 subuid/subgid 的 $OLD"
        return 0
    fi
    backup_files
    ensure_new_home
    local pre="$BACKUP/migrate-$OLD-manifest-pre.txt" post="$BACKUP/migrate-$OLD-manifest-post.txt"
    manifest "$OLD_HOME" > "$pre"
    log "搬移前:$(tail -1 "$pre")"
    log "mv $OLD_HOME $DEST"
    mv -T "$OLD_HOME" "$DEST"
    manifest "$DEST" > "$post"
    log "搬移後:$(tail -1 "$post")"
    if ! cmp -s "$pre" "$post"; then
        diff "$pre" "$post" | head -20 >&2 || true
        die "搬移前後內容不一致,沒有刪除帳號 $OLD。資料在 $DEST,清單在 $pre、$post"
    fi
    PRE="$pre"
    finish
}

locked() {
    [ "$(awk -F: -v u="$OLD" '$1 == u {print $7; exit}' /etc/passwd)" = /usr/sbin/nologin ] \
        && [ "$(awk -F: -v u="$OLD" '$1 == u {print $8; exit}' /etc/shadow)" = 1 ]
}

lock_account() {
    log "鎖定本機帳號 $OLD(鎖密碼、帳號設為到期、shell 改 /usr/sbin/nologin)"
    usermod -L -e 1 -s /usr/sbin/nologin "$OLD"
}

confirm_delete() {
    echo "======== 確認刪除本機帳號 ========"
    echo "帳號      :$(awk -F: -v u="$OLD" '$1 == u {print; exit}' /etc/passwd)"
    echo "群組      :$(id -nG "$OLD" 2>/dev/null || true)"
    echo "資料      :$DEST"
    echo "搬移前    :$(tail -1 "$PRE")"
    echo "搬移後    :$(manifest "$DEST" | tail -1)"
    echo "清單      :$PRE"
    echo "=================================="
    local ans=""
    if [ ! -t 0 ]; then
        echo "要在終端機上執行，並親自輸入帳號名稱確認(不接受管線或檔案輸入)" >&2
        return 1
    fi
    printf '輸入帳號名稱 %s 確認刪除:' "$OLD"
    IFS= read -r ans || ans=""
    echo
    [ "$ans" = "$OLD" ]
}

finish() {
    if [ "$SKIP_CHOWN" -eq 0 ]; then
        log "內容一致,chown 成 $NEW"
        chown -R -h "$NEW_UID:$NEW_GID" "$DEST"
    fi
    lock_account
    if [ "$DELETE" -eq 0 ]; then
        note_locked
        log "完成。$OLD 已鎖定，沒有刪除;要刪除請加 --delete 重跑。$NEW 登入後資料在 ~/from-$OLD/"
        return 0
    fi
    if ! confirm_delete; then
        note_locked
        die "沒有確認,$OLD 沒有刪除，只鎖定;資料在 $DEST"
    fi
    log "刪除本機帳號 $OLD"
    userdel "$OLD"
    if getent group "$OLD" >/dev/null; then
        groupdel "$OLD" || echo "警告:群組 $OLD 刪不掉(可能還是別人的主要群組),請手動處理" >&2
    fi
    drop_sub_lines
    note_deleted
    log "完成。$NEW 登入後資料在 ~/from-$OLD/,交接說明在 $NOTE"
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
while [ $# -gt 0 ]; do
    case "$1" in
        --local) OLD="${2:-}"; shift 2 || die "--local 要給帳號" ;;
        --ldap) NEW="${2:-}"; shift 2 || die "--ldap 要給帳號" ;;
        --dry-run) DRY=1; shift ;;
        --delete) DELETE=1; shift ;;
        -h|--help) usage 0 ;;
        *) die "不認得的參數:$1(請看 --help)" ;;
    esac
done
case "$cmd" in
    here)  here ;;
    check) check ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
