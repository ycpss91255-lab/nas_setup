#!/usr/bin/env bats

load helper

setup() {
    common_setup
    stub systemctl
    stub loginctl
    stub pgrep 'exit 1'
    stub crontab 'exit 1'
    { ls -d /root/backup-* 2>/dev/null || true; } > "$T/backups.pre"
    cp -a /etc/subuid "$T/subuid.orig" 2>/dev/null || : > "$T/subuid.orig"
    cp -a /etc/subgid "$T/subgid.orig" 2>/dev/null || : > "$T/subgid.orig"
    useradd -m -u 1500 -s /bin/bash old-admin
    install -d -o 2000 -g 2000 -m 0750 /home/alice
    echo 'alice:*:2000:2000:Alice:/home/alice:/bin/bash' > "$T/ldap.passwd"
    stub getent 'a=("$@"); [ "${a[0]}" = -s ] && { [ "${a[1]}" = sss ] || exec /usr/bin/getent "$@"; a=("${a[@]:2}"); }; if [ "${a[0]}" = passwd ] && [ -n "${a[1]:-}" ] && l="$(awk -F: -v u="${a[1]}" "\$1 == u" '"$T"'/ldap.passwd)" && [ -n "$l" ]; then echo "$l"; exit 0; fi; [ "$1" = -s ] && exit 2; exec /usr/bin/getent "$@"'
    grep -q '^old-admin:' /etc/subuid || echo 'old-admin:300000:65536' >> /etc/subuid
    grep -q '^old-admin:' /etc/subgid || echo 'old-admin:300000:65536' >> /etc/subgid
    H=/home/old-admin
    mkdir -p "$H/proj/sub" "$H/.ssh"
    echo one > "$H/proj/file-a"
    head -c 4096 /dev/urandom > "$H/proj/sub/file-b"
    echo spaced > "$H/proj/with space.txt"
    echo key > "$H/.ssh/authorized_keys"
    ln -s proj/file-a "$H/link-a"
    ln -s /nonexistent/target "$H/dangling"
    chown -R old-admin:old-admin "$H"
    (cd "$H" && find . -type f -print0 | sort -z | xargs -0 sha256sum) > "$T/pre.sha"
    SETUP_DONE=1
    setup_done
}
teardown() {
    [ "${SETUP_DONE:-}" = 1 ] && [ -n "${T:-}" ] && [ -d "$T" ] || return 0
    userdel -r old-admin 2>/dev/null || true
    userdel -r alice 2>/dev/null || true
    userdel bob 2>/dev/null || true
    rm -rf /srv/old-admin /home/bob
    groupdel old-admin 2>/dev/null || true
    rm -rf /home/old-admin /home/alice /var/lib/systemd/linger/old-admin
    local b
    for b in /root/backup-*; do
        [ -e "$b" ] || continue
        grep -qxF "$b" "$T/backups.pre" || rm -rf "$b"
    done
    if [ -f "$T/subuid.orig" ]; then cat "$T/subuid.orig" > /etc/subuid; fi
    if [ -f "$T/subgid.orig" ]; then cat "$T/subgid.orig" > /etc/subgid; fi
    common_teardown
}
s() { bash /repo/onboard/migrate-local-account.sh "$@"; }
tty_s() { script -qec "bash /repo/onboard/migrate-local-account.sh $*" /dev/null; }
D=/home/alice/from-old-admin
untouched() {
    getent passwd old-admin >/dev/null
    [ -d /home/old-admin/proj ]
    [ ! -e "$D" ]
    grep -q '^old-admin:' /etc/subuid
}

@test "migrate:--delete 並輸入帳號名稱確認後,搬到 from-<舊帳號>/,刪帳號、群組、subuid/subgid" {
    run tty_s here --local old-admin --ldap alice --delete <<< old-admin
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"old-admin:x:1500:"* ]]
    [[ "$output" == *"files="* ]]
    [ -d "$D" ]
    [ ! -e /home/old-admin ]
    (cd "$D" && sha256sum --quiet -c "$T/pre.sha")
    [ "$(readlink "$D/link-a")" = proj/file-a ]
    [ "$(readlink "$D/dangling")" = /nonexistent/target ]
    [ -z "$(find "$D" ! -uid 2000)" ]
    run getent passwd old-admin
    [ "$status" -ne 0 ]
    run getent group old-admin
    [ "$status" -ne 0 ]
    run grep -q '^old-admin:' /etc/subuid
    [ "$status" -ne 0 ]
    run grep -q '^old-admin:' /etc/subgid
    [ "$status" -ne 0 ]
    b="$(ls -d /root/backup-*)"
    for f in passwd shadow group gshadow subuid subgid; do grep -q '^old-admin:' "$b/$f"; done
    ls "$b"/*manifest* >/dev/null
    ls /home/alice/HANDOVER-from-old-admin.md >/dev/null
    [ "$(stat -c %u /home/alice/HANDOVER-from-old-admin.md)" = 2000 ]
}

@test "migrate:搬完檔案內容不一致時停下,不刪帳號(關鍵)" {
    stub mv '/usr/bin/mv "$@"; echo changed >> "${@: -1}/proj/file-a"'
    run s here --local old-admin --ldap alice
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"不一致"* ]]
    getent passwd old-admin >/dev/null
    getent group old-admin >/dev/null
    grep -q '^old-admin:' /etc/subuid
    grep -q '^old-admin:' /etc/subgid
}

@test "migrate:搬完少了檔案時停下,不刪帳號" {
    stub mv '/usr/bin/mv "$@"; rm -f "${@: -1}/proj/sub/file-b"'
    run s here --local old-admin --ldap alice
    [ "$status" -ne 0 ]
    [[ "$output" == *"不一致"* ]]
    getent passwd old-admin >/dev/null
}

@test "migrate:搬完 symlink 目標不同時停下,不刪帳號" {
    stub mv '/usr/bin/mv "$@"; ln -sfn /etc/other "${@: -1}/dangling"'
    run s here --local old-admin --ldap alice
    [ "$status" -ne 0 ]
    [[ "$output" == *"不一致"* ]]
    getent passwd old-admin >/dev/null
}

@test "migrate:有執行中的程序就停,什麼都不動" {
    stub pgrep 'echo "4242 sleep 100"; exit 0'
    run s here --local old-admin --ldap alice
    [ "$status" -ne 0 ]
    [[ "$output" == *"程序"* ]]
    untouched
}

@test "migrate:有 crontab 就停" {
    stub crontab 'echo "* * * * * /home/old-admin/job.sh"; exit 0'
    run s here --local old-admin --ldap alice
    [ "$status" -ne 0 ]
    [[ "$output" == *"crontab"* ]]
    untouched
}

@test "migrate:開了 linger 就停" {
    mkdir -p /var/lib/systemd/linger; : > /var/lib/systemd/linger/old-admin
    run s here --local old-admin --ldap alice
    [ "$status" -ne 0 ]
    [[ "$output" == *"linger"* ]]
    untouched
}

@test "migrate:有使用者 systemd unit 就停" {
    mkdir -p /home/old-admin/.config/systemd/user
    : > /home/old-admin/.config/systemd/user/job.service
    run s here --local old-admin --ldap alice
    [ "$status" -ne 0 ]
    [[ "$output" == *"systemd"* ]]
    untouched
}

@test "migrate:目的地已存在就停" {
    mkdir "$D"
    run s here --local old-admin --ldap alice
    [ "$status" -ne 0 ]
    [[ "$output" == *"已存在"* ]]
    getent passwd old-admin >/dev/null
    [ -d /home/old-admin/proj ]
    [ -z "$(ls -A "$D")" ]
}

@test "migrate:uid 小於 1000 的系統帳號拒絕" {
    run s here --local daemon --ldap alice
    [ "$status" -ne 0 ]
    [[ "$output" == *"系統帳號"* ]]
    getent passwd daemon >/dev/null
}

@test "migrate:LDAP 帳號查不到就停" {
    run s here --local old-admin --ldap bob
    [ "$status" -ne 0 ]
    untouched
}

@test "migrate:沒有 --delete 時搬完只鎖定帳號,不刪帳號、群組、subuid/subgid" {
    echo 'old-admin:Old-Pass-1' | chpasswd
    run s here --local old-admin --ldap alice < /dev/null
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e /home/old-admin ]
    (cd "$D" && sha256sum --quiet -c "$T/pre.sha")
    [ -z "$(find "$D" ! -uid 2000)" ]
    getent passwd old-admin >/dev/null
    [ "$(getent passwd old-admin | cut -d: -f7)" = /usr/sbin/nologin ]
    [[ "$(getent shadow old-admin | cut -d: -f2)" == '!'* ]]
    [ "$(getent shadow old-admin | cut -d: -f8)" = 1 ]
    getent group old-admin >/dev/null
    grep -q '^old-admin:' /etc/subuid
    grep -q '^old-admin:' /etc/subgid
    grep -q '鎖定' /home/alice/HANDOVER-from-old-admin.md
    [[ "$output" == *"--delete"* ]]
}

@test "migrate:--delete 但確認輸入的不是帳號名稱時不刪,只鎖定,結束碼非零" {
    run tty_s here --local old-admin --ldap alice --delete <<< yes
    echo "$output"
    [ "$status" -ne 0 ]
    [ -d "$D/proj" ]
    getent passwd old-admin >/dev/null
    [ "$(getent passwd old-admin | cut -d: -f7)" = /usr/sbin/nologin ]
    grep -q '^old-admin:' /etc/subuid
}

@test "migrate:--delete 的確認不能用管線餵進去" {
    run s here --local old-admin --ldap alice --delete <<< old-admin
    echo "$output"
    [ "$status" -ne 0 ]
    getent passwd old-admin >/dev/null
    grep -q '^old-admin:' /etc/subuid
}

@test "migrate:只鎖定後 LDAP 帳號改過資料,--delete 仍顯示差異並可確認刪除" {
    s here --local old-admin --ldap alice < /dev/null
    echo new > "$D/added-by-alice"
    chown 3000:3000 "$D/added-by-alice"
    run tty_s here --local old-admin --ldap alice --delete <<< old-admin
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"不一致"* ]]
    run getent passwd old-admin
    [ "$status" -ne 0 ]
    [ -f "$D/added-by-alice" ]
    [ "$(stat -c %u:%g "$D/added-by-alice")" = 3000:3000 ]
}

@test "migrate:帳號已經不在時,沒有 --delete 不刪群組和 subuid/subgid" {
    s here --local old-admin --ldap alice < /dev/null
    userdel old-admin
    groupadd -g 1500 old-admin 2>/dev/null || true
    grep -q '^old-admin:' /etc/subuid || echo 'old-admin:300000:65536' >> /etc/subuid
    run s here --local old-admin --ldap alice < /dev/null
    echo "$output"
    [ "$status" -eq 0 ]
    getent group old-admin >/dev/null
    grep -q '^old-admin:' /etc/subuid
    [[ "$output" == *"--delete"* ]]
}

@test "migrate:內容像交接說明但不是這次寫的檔案不被附加" {
    printf '# old-admin 帳號交接(2000-01-01)\n\n本機帳號 `old-admin`(uid 1500,gid 1500)copy\n' > "$T/fake"
    s here --local old-admin --ldap alice < /dev/null
    cp "$T/fake" /home/alice/HANDOVER-from-old-admin.md
    chown 2000:2000 /home/alice/HANDOVER-from-old-admin.md
    tty_s here --local old-admin --ldap alice --delete <<< old-admin
    cmp "$T/fake" /home/alice/HANDOVER-from-old-admin.md
}

@test "migrate:LDAP 帳號自己的同名交接檔不被附加" {
    printf 'mine\n' > /home/alice/HANDOVER-from-old-admin.md
    chown 2000:2000 /home/alice/HANDOVER-from-old-admin.md
    s here --local old-admin --ldap alice < /dev/null
    tty_s here --local old-admin --ldap alice --delete <<< old-admin
    [ "$(cat /home/alice/HANDOVER-from-old-admin.md)" = mine ]
}

@test "migrate:--delete 但沒有輸入確認時不刪" {
    run s here --local old-admin --ldap alice --delete < /dev/null
    [ "$status" -ne 0 ]
    getent passwd old-admin >/dev/null
    getent group old-admin >/dev/null
}

@test "migrate:先只鎖定,之後再用 --delete 確認刪除" {
    s here --local old-admin --ldap alice < /dev/null
    getent passwd old-admin >/dev/null
    run tty_s here --local old-admin --ldap alice --delete <<< old-admin
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"old-admin:x:1500:"* ]]
    run getent passwd old-admin
    [ "$status" -ne 0 ]
    run grep -q '^old-admin:' /etc/subuid
    [ "$status" -ne 0 ]
    (cd "$D" && sha256sum --quiet -c "$T/pre.sha")
}

@test "migrate:--delete --dry-run 不問確認也不改任何東西" {
    run s here --local old-admin --ldap alice --delete --dry-run < /dev/null
    [ "$status" -eq 0 ]
    untouched
}

@test "migrate:--dry-run 不改任何東西" {
    run s here --local old-admin --ldap alice --dry-run
    [ "$status" -eq 0 ]
    untouched
    run ls -d /root/backup-* 2>/dev/null
    [ "$status" -ne 0 ]
}

@test "migrate:LDAP 帳號沒有家目錄時先建立(0750)" {
    rm -rf /home/alice
    run s here --local old-admin --ldap alice
    [ "$status" -eq 0 ]
    [ "$(stat -c '%a %u' /home/alice)" = "750 2000" ]
    [ -d "$D/proj" ]
}

@test "migrate:做完再跑一次不出錯" {
    s here --local old-admin --ldap alice < /dev/null
    run s here --local old-admin --ldap alice < /dev/null
    [ "$status" -eq 0 ]
    tty_s here --local old-admin --ldap alice --delete <<< old-admin
    run s here --local old-admin --ldap alice < /dev/null
    [ "$status" -eq 0 ]
    [[ "$output" == *"已經處理過"* ]]
}

@test "migrate:check 有阻擋項目時失敗,沒有時成功" {
    run s check --local old-admin --ldap alice
    [ "$status" -eq 0 ]
    stub pgrep 'echo "4242 sleep 100"; exit 0'
    run s check --local old-admin --ldap alice
    [ "$status" -ne 0 ]
    untouched
}

@test "migrate:帳號名稱完全比對,. 不當成萬用字元" {
    run s here --local old.admin --ldap alice
    echo "$output"
    [ "$status" -ne 0 ]
    untouched
    [ ! -e /home/alice/from-old.admin ]
}

@test "migrate:舊家目錄不在 /home/<帳號> 這一層時停" {
    mkdir -p /srv
    usermod -d /srv/old-admin -m old-admin
    run s here --local old-admin --ldap alice
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"/home"* ]]
    getent passwd old-admin >/dev/null
    [ -d /srv/old-admin/proj ]
    [ ! -e "$D" ]
}

@test "migrate:舊家目錄和其他帳號共用時停" {
    useradd -M -d /home/old-admin -u 1600 bob
    run s here --local old-admin --ldap alice
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"共用"* ]]
    untouched
}

@test "migrate:舊家目錄是掛載點時停" {
    stub mountpoint 'exit 0'
    run s here --local old-admin --ldap alice
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"掛載點"* ]]
    untouched
}

@test "migrate:來源和目的地不在同一個檔案系統時停" {
    stub stat 'if [ "${*: -1}" = /home/old-admin ] && [[ "$*" == *%d* ]]; then echo 4242; else exec /usr/bin/stat "$@"; fi'
    run s here --local old-admin --ldap alice
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"檔案系統"* ]]
    untouched
}

@test "migrate:subuid/subgid 以 uid 數字寫的行,數字沒有別的帳號用時才刪" {
    echo '1500:500000:65536' >> /etc/subuid
    run tty_s here --local old-admin --ldap alice --delete <<< old-admin
    [ "$status" -eq 0 ]
    run grep -q '^1500:' /etc/subuid
    [ "$status" -ne 0 ]
}

@test "migrate:subuid/subgid 以 uid 數字寫的行,數字還有別的帳號用時留著" {
    useradd -o -u 1500 -M bob
    echo '1500:500000:65536' >> /etc/subuid
    run tty_s here --local old-admin --ldap alice --delete <<< old-admin
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^1500:' /etc/subuid
    run grep -q '^old-admin:' /etc/subuid
    [ "$status" -ne 0 ]
}

@test "migrate:setup 沒做完時 teardown 不動真實檔案(#259)" {
    echo 'sentinel-user:900000:65536' >> /etc/subuid
    mkdir -p /root/backup-sentinel
    run bash -c 'cd /repo/onboard/test && load() { source "$1.bash"; } && source <(sed -n "/^setup()/,/^s()/p" migrate-local-account.bats) && T="" && unset SETUP_DONE && teardown'
    grep -q '^sentinel-user:' /etc/subuid
    [ -d /root/backup-sentinel ]
    getent passwd old-admin >/dev/null
    rm -rf /root/backup-sentinel
}

@test "migrate:交接說明的位置事先放了 symlink 時不跟著寫" {
    echo original > "$T/victim"
    ln -s "$T/victim" /home/alice/HANDOVER-from-old-admin.md
    run s here --local old-admin --ldap alice
    echo "$output"
    [ "$(cat "$T/victim")" = original ]
    [ "$(stat -c %u "$T/victim")" = 0 ]
    [ -L /home/alice/HANDOVER-from-old-admin.md ]
    [[ "$output" == *"交接說明"* ]]
}

@test "migrate:--ldap 是本機帳號(不在 LDAP)時拒絕" {
    useradd -M -u 2100 bob
    run s here --local old-admin --ldap bob
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"LDAP"* ]]
    untouched
}

@test "migrate:LDAP 帳號在 /etc/passwd 也有同名本機帳號時拒絕" {
    useradd -M -u 2200 -d /home/alice alice
    run s here --local old-admin --ldap alice
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"本機"* ]]
    untouched
}

@test "migrate:LDAP 帳號 uid 小於 1000 時拒絕" {
    echo 'alice:*:500:500:Alice:/home/alice:/bin/bash' > "$T/ldap.passwd"
    run s here --local old-admin --ldap alice
    echo "$output"
    [ "$status" -ne 0 ]
    untouched
}

@test "migrate:舊家目錄的擁有者不是舊帳號時停" {
    chown 0:0 /home/old-admin
    run s here --local old-admin --ldap alice
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"擁有者"* ]]
    untouched
}

@test "migrate:LDAP 帳號的家目錄不在 /home/<帳號> 這一層時停" {
    echo 'alice:*:2000:2000:Alice:/srv/alice:/bin/bash' > "$T/ldap.passwd"
    run s here --local old-admin --ldap alice
    echo "$output"
    [ "$status" -ne 0 ]
    untouched
    [ ! -e /srv/alice ]
}

@test "migrate:LDAP 帳號的家目錄是 symlink 時停" {
    rm -rf /home/alice
    install -d -o 2000 -g 2000 "$T/elsewhere"
    ln -s "$T/elsewhere" /home/alice
    run s here --local old-admin --ldap alice
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"symlink"* ]]
    untouched
    [ -z "$(ls -A "$T/elsewhere")" ]
    rm -f /home/alice
}

@test "migrate:搬完後 chown 失敗,重跑會接著做完" {
    stub chown 'exit 1'
    run s here --local old-admin --ldap alice
    [ "$status" -ne 0 ]
    rm -f "$T/bin/chown"
    getent passwd old-admin >/dev/null
    run tty_s here --local old-admin --ldap alice --delete <<< old-admin
    echo "$output"
    [ "$status" -eq 0 ]
    run getent passwd old-admin
    [ "$status" -ne 0 ]
    [ -z "$(find "$D" ! -uid 2000)" ]
    run grep -q '^old-admin:' /etc/subuid
    [ "$status" -ne 0 ]
    (cd "$D" && sha256sum --quiet -c "$T/pre.sha")
}

@test "migrate:刪帳號後的步驟失敗,重跑會補完" {
    stub mktemp 'exit 1'
    run tty_s here --local old-admin --ldap alice --delete <<< old-admin
    [ "$status" -ne 0 ]
    rm -f "$T/bin/mktemp"
    run getent passwd old-admin
    [ "$status" -ne 0 ]
    run s here --local old-admin --ldap alice --delete
    echo "$output"
    [ "$status" -eq 0 ]
    run grep -q '^old-admin:' /etc/subuid
    [ "$status" -ne 0 ]
    run grep -q '^old-admin:' /etc/subgid
    [ "$status" -ne 0 ]
    [ -f /home/alice/HANDOVER-from-old-admin.md ]
}
