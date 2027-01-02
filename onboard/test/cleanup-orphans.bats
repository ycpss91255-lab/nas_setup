#!/usr/bin/env bats

load helper

setup() {
    common_setup
    stub systemctl
    { ls -d /root/backup-* 2>/dev/null || true; } > "$T/backups.pre"
    { ls -d /etc/sudoers.d/* 2>/dev/null || true; } > "$T/sudoers.d.pre"
    for f in sudoers subuid subgid nsswitch.conf group; do cp -a "/etc/$f" "$T/$f.orig"; done
    sed -i '/^%admin[[:space:]]/d' /etc/sudoers
    useradd -m -u 2000 alice
    grep -q '^alice:' /etc/subuid || echo 'alice:200000:65536' >> /etc/subuid
    grep -q '^alice:' /etc/subgid || echo 'alice:200000:65536' >> /etc/subgid
    SETUP_DONE=1
    setup_done
}
teardown() {
    [ "${SETUP_DONE:-}" = 1 ] && [ -n "${T:-}" ] && [ -d "$T" ] || return 0
    userdel -r alice 2>/dev/null || true
    groupdel admin 2>/dev/null || true
    local f b
    for f in /etc/sudoers.d/*; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        grep -qxF "$f" "$T/sudoers.d.pre" || rm -f "$f"
    done
    for f in sudoers subuid subgid nsswitch.conf group; do
        if [ -f "$T/$f.orig" ]; then cat "$T/$f.orig" > "/etc/$f"; fi
    done
    for b in /root/backup-*; do
        [ -e "$b" ] || continue
        grep -qxF "$b" "$T/backups.pre" || rm -rf "$b"
    done
    common_teardown
}
s() { bash /repo/onboard/cleanup-orphans.sh "$@"; }
put() { printf '%s\n' "${@:2}" > "/etc/sudoers.d/$1"; chmod 0440 "/etc/sudoers.d/$1"; }

@test "cleanup-orphans:沒有孤兒時 check 成功" {
    put 50-alice 'alice ALL=(ALL) ALL'
    run s check
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "cleanup-orphans:整檔都指向不存在帳號的 sudoers.d 檔移走並備份" {
    put 50-old-admin 'old-admin ALL=(ALL) NOPASSWD: ALL'
    run s check
    [ "$status" -ne 0 ]
    [[ "$output" == *"50-old-admin"* ]]
    [[ "$output" == *"old-admin"* ]]
    run s here
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e /etc/sudoers.d/50-old-admin ]
    grep -rq 'old-admin ALL' /root/backup-*/
    visudo -c
    run s check
    [ "$status" -eq 0 ]
}

@test "cleanup-orphans:同一檔只刪孤兒行,其他行留著" {
    put 60-mixed '# team rules' 'Defaults:alice !lecture' 'alice ALL=(ALL) ALL' '%old-team ALL=(ALL) ALL' 'bob ALL=(ALL) NOPASSWD: ALL' 'User_Alias OPS = alice'
    run s check
    [ "$status" -ne 0 ]
    [[ "$output" == *"%old-team"* ]]
    [[ "$output" == *"bob"* ]]
    run s here
    [ "$status" -eq 0 ]
    grep -qx 'alice ALL=(ALL) ALL' /etc/sudoers.d/60-mixed
    grep -qx '# team rules' /etc/sudoers.d/60-mixed
    grep -qx 'Defaults:alice !lecture' /etc/sudoers.d/60-mixed
    grep -qx 'User_Alias OPS = alice' /etc/sudoers.d/60-mixed
    run grep -q 'old-team' /etc/sudoers.d/60-mixed
    [ "$status" -ne 0 ]
    run grep -q '^bob' /etc/sudoers.d/60-mixed
    [ "$status" -ne 0 ]
    [ "$(stat -c %a /etc/sudoers.d/60-mixed)" = 440 ]
}

@test "cleanup-orphans:檔名含 . 的 sudoers.d 檔分開報告,不動" {
    put 70-old.conf 'old-admin ALL=(ALL) ALL'
    run s check
    echo "$output"
    [[ "$output" == *"70-old.conf"* ]]
    [[ "$output" == *"不會載入"* ]]
    run s here
    [ "$status" -eq 0 ]
    grep -qx 'old-admin ALL=(ALL) ALL' /etc/sudoers.d/70-old.conf
}

@test "cleanup-orphans:visudo 檢查失敗時還原" {
    put 60-mixed 'alice ALL=(ALL) ALL' 'bob ALL=(ALL) ALL'
    cp -a /etc/sudoers.d/60-mixed "$T/before"
    stub visudo 'exit 1'
    run s here
    [ "$status" -ne 0 ]
    [[ "$output" == *"還原"* ]]
    cmp /etc/sudoers.d/60-mixed "$T/before"
}

@test "cleanup-orphans:subuid/subgid 刪掉不存在帳號的行" {
    echo 'old-admin:400000:65536' >> /etc/subuid
    echo 'old-admin:400000:65536' >> /etc/subgid
    run s check
    [ "$status" -ne 0 ]
    [[ "$output" == *"subuid"* ]]
    run s here
    [ "$status" -eq 0 ]
    run grep -q '^old-admin:' /etc/subuid
    [ "$status" -ne 0 ]
    run grep -q '^old-admin:' /etc/subgid
    [ "$status" -ne 0 ]
    grep -q '^alice:' /etc/subuid
    grep -q '^alice:' /etc/subgid
    grep -q '^old-admin:' /root/backup-*/subuid
}

@test "cleanup-orphans:admin 群組不存在時刪 /etc/sudoers 的 %admin" {
    cat "$T/sudoers.orig" > /etc/sudoers
    run s check
    [ "$status" -ne 0 ]
    [[ "$output" == *"%admin"* ]]
    run s here
    [ "$status" -eq 0 ]
    run grep -q '^%admin' /etc/sudoers
    [ "$status" -ne 0 ]
    grep -q '^%sudo' /etc/sudoers
    grep -q '^root' /etc/sudoers
    visudo -c
}

@test "cleanup-orphans:admin 群組存在時 %admin 留著" {
    cat "$T/sudoers.orig" > /etc/sudoers
    groupadd admin
    run s here
    [ "$status" -eq 0 ]
    grep -q '^%admin' /etc/sudoers
}

@test "cleanup-orphans:access-sync 正在修改時 here 停止，不改檔" {
    put 50-old-admin 'old-admin ALL=(ALL) ALL'
    install -d -m 0700 /var/lib/onboard-access
    exec 8>/var/lib/onboard-access/lock
    flock -n 8
    run s here
    exec 8>&-
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"access-sync 正在修改"* ]]
    [ -e /etc/sudoers.d/50-old-admin ]
    run s here
    [ "$status" -eq 0 ]
    [ ! -e /etc/sudoers.d/50-old-admin ]
}

@test "cleanup-orphans:--dry-run 不改任何東西" {
    put 50-old-admin 'old-admin ALL=(ALL) ALL'
    echo 'old-admin:400000:65536' >> /etc/subuid
    run s here --dry-run
    [ "$status" -eq 0 ]
    [ -e /etc/sudoers.d/50-old-admin ]
    grep -q '^old-admin:' /etc/subuid
    run ls -d /root/backup-* 2>/dev/null
    [ "$status" -ne 0 ]
}

@test "cleanup-orphans:有用 sss 但 sssd 沒在跑時拒絕" {
    sed -i 's/^passwd:.*/passwd: files sss/; s/^group:.*/group: files sss/' /etc/nsswitch.conf
    stub systemctl 'exit 3'
    put 50-old-admin 'old-admin ALL=(ALL) ALL'
    run s here
    [ "$status" -ne 0 ]
    [[ "$output" == *"sssd"* ]]
    [ -e /etc/sudoers.d/50-old-admin ]
}

sss_on() { sed -i 's/^passwd:.*/passwd: files sss/; s/^group:.*/group: files sss/' /etc/nsswitch.conf; }

@test "cleanup-orphans:sssd 在跑但 LDAP 離線時只列出不刪" {
    sss_on
    stub sssctl 'case "$1" in domain-list) echo example.org ;; domain-status) echo "Online status: Offline" ;; esac'
    put 50-old-admin '%old-team ALL=(ALL) ALL'
    echo 'old-admin:400000:65536' >> /etc/subuid
    run s here
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"%old-team"* ]]
    [[ "$output" == *"不刪"* ]]
    [ -e /etc/sudoers.d/50-old-admin ]
    grep -q '^old-admin:' /etc/subuid
}

@test "cleanup-orphans:沒有 sssctl 無法確認 LDAP 在線時只列出不刪" {
    sss_on
    put 50-old-admin '%old-team ALL=(ALL) ALL'
    run s here
    [ "$status" -ne 0 ]
    [ -e /etc/sudoers.d/50-old-admin ]
}

@test "cleanup-orphans:sssd 在跑且 LDAP 在線時才刪" {
    sss_on
    stub sssctl 'case "$1" in domain-list) echo example.org ;; domain-status) echo "Online status: Online" ;; esac'
    put 50-old-admin '%old-team ALL=(ALL) ALL'
    run s here
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e /etc/sudoers.d/50-old-admin ]
}

@test "cleanup-orphans:含空白的群組名(跳脫或引號)存在時不刪" {
    echo 'lab users:x:3100:alice' >> /etc/group
    put 60-space '%lab\ users ALL=(ALL) ALL' '"%lab users" ALL=(ALL) ALL' 'bob ALL=(ALL) ALL'
    visudo -c
    run s here
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qxF '%lab\ users ALL=(ALL) ALL' /etc/sudoers.d/60-space
    grep -qxF '"%lab users" ALL=(ALL) ALL' /etc/sudoers.d/60-space
    run grep -q '^bob' /etc/sudoers.d/60-space
    [ "$status" -ne 0 ]
}

@test "cleanup-orphans:含空白的群組名不存在時才刪" {
    put 60-space '%old\ team ALL=(ALL) ALL' 'alice ALL=(ALL) ALL'
    run s here
    [ "$status" -eq 0 ]
    run grep -q 'old' /etc/sudoers.d/60-space
    [ "$status" -ne 0 ]
    grep -qx 'alice ALL=(ALL) ALL' /etc/sudoers.d/60-space
}

@test "cleanup-orphans:引號沒有結束等無法解析的行不刪" {
    put 60-odd '"%lab users ALL=(ALL) ALL'
    stub visudo 'exit 0'
    run s here
    [ "$status" -eq 0 ]
    grep -qxF '"%lab users ALL=(ALL) ALL' /etc/sudoers.d/60-odd
}

@test "cleanup-orphans:visudo 檢查失敗時印出 visudo 的訊息" {
    put 60-mixed 'alice ALL=(ALL) ALL' 'bob ALL=(ALL) ALL'
    stub visudo 'echo "parse error in /etc/sudoers.d/60-mixed near line 1" >&2; exit 1'
    run s here
    [ "$status" -ne 0 ]
    [[ "$output" == *"parse error in /etc/sudoers.d/60-mixed"* ]]
}

@test "cleanup-orphans:setup 沒做完時 teardown 不動真實檔案(#259)" {
    put 99-sentinel 'alice ALL=(ALL) ALL'
    mkdir -p /root/backup-sentinel
    cp -a /etc/sudoers "$T/sudoers.now"
    run bash -c 'cd /repo/onboard/test && source helper.bash && source <(sed -n "/^setup()/,/^s()/p" cleanup-orphans.bats) && T="" && unset SETUP_DONE && teardown'
    [ -e /etc/sudoers.d/99-sentinel ]
    [ -d /root/backup-sentinel ]
    cmp /etc/sudoers "$T/sudoers.now"
    getent passwd alice >/dev/null
    rm -rf /root/backup-sentinel
}

@test "cleanup-orphans:多個帳號的清單只拿掉不存在的名稱,不刪整行" {
    put 60-list 'missing , alice ALL=(ALL) NOPASSWD: ALL' 'bob,alice ALL=(ALL) /usr/bin/true'
    run s here
    echo "$output"
    [ "$status" -eq 0 ]
    cat /etc/sudoers.d/60-list
    grep -qx 'alice ALL=(ALL) NOPASSWD: ALL' /etc/sudoers.d/60-list
    grep -qx 'alice ALL=(ALL) /usr/bin/true' /etc/sudoers.d/60-list
    visudo -c
    sudo -l -U alice | grep -q 'NOPASSWD: ALL'
}

@test "cleanup-orphans:清單裡的名稱全部不存在時才刪整行" {
    put 60-list 'bob, %old-team ALL=(ALL) ALL' 'alice ALL=(ALL) ALL'
    run s here
    [ "$status" -eq 0 ]
    run grep -c . /etc/sudoers.d/60-list
    [ "$output" = 1 ]
    grep -qx 'alice ALL=(ALL) ALL' /etc/sudoers.d/60-list
}

@test "cleanup-orphans:只剩 #include 的檔案不當成只剩註解" {
    install -d -m 0750 "$T/inc"
    printf 'alice ALL=(ALL) NOPASSWD: ALL\n' > "$T/inc/real"; chmod 0440 "$T/inc/real"
    put 60-inc 'bob ALL=(ALL) ALL' "#include $T/inc/real"
    visudo -c
    run s here
    echo "$output"
    [ "$status" -eq 0 ]
    [ -e /etc/sudoers.d/60-inc ]
    grep -qxF "#include $T/inc/real" /etc/sudoers.d/60-inc
    sudo -l -U alice | grep -q 'NOPASSWD: ALL'
}

@test "cleanup-orphans:結尾是反斜線的註解不當成續行" {
    put 60-bs 'bob ALL=(ALL) ALL # note \' 'alice ALL=(ALL) ALL' '# only comment \' 'bob ALL=(ALL) /usr/bin/true'
    visudo -c
    run s here
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'alice ALL=(ALL) ALL' /etc/sudoers.d/60-bs
    run grep -c '^bob' /etc/sudoers.d/60-bs
    [ "$output" = 0 ]
}

@test "cleanup-orphans:寫入途中失敗時原檔不會被截斷" {
    put 60-mixed 'alice ALL=(ALL) ALL' 'bob ALL=(ALL) ALL'
    echo 'old-admin:400000:65536' >> /etc/subuid
    cp -a /etc/sudoers.d/60-mixed "$T/before"
    cp -a /etc/subuid "$T/subuid.before"
    stub cat 'exit 1'
    run s here
    rm -f "$T/bin/cat"
    grep -qx 'alice ALL=(ALL) ALL' /etc/sudoers.d/60-mixed
    grep -q '^alice:' /etc/subuid
    visudo -c
}

@test "cleanup-orphans:換上新檔失敗時原檔不變、結束碼非零" {
    put 60-mixed 'alice ALL=(ALL) ALL' 'bob ALL=(ALL) ALL'
    cp -a /etc/sudoers.d/60-mixed "$T/before"
    stub mv 'exit 1'
    run s here
    [ "$status" -ne 0 ]
    cmp /etc/sudoers.d/60-mixed "$T/before"
    [ -z "$(find /etc/sudoers.d -name '.cleanup-orphans.*')" ]
}

@test "cleanup-orphans:sudoers.d 裡的 symlink 不跟著改,分開列出" {
    install -d -m 0750 "$T/cfg"
    printf 'bob ALL=(ALL) ALL\nalice ALL=(ALL) ALL\n' > "$T/cfg/real"; chmod 0440 "$T/cfg/real"
    cp -a "$T/cfg/real" "$T/cfg/before"
    ln -s "$T/cfg/real" /etc/sudoers.d/70-link
    run s here
    echo "$output"
    cmp "$T/cfg/real" "$T/cfg/before"
    [ -L /etc/sudoers.d/70-link ]
    [[ "$output" == *"symlink"* ]]
}

@test "cleanup-orphans:#<uid> 寫的規則不算註解" {
    put 60-uid 'bob ALL=(ALL) ALL' '#2000 ALL=(ALL) NOPASSWD: ALL'
    visudo -c
    run s here
    echo "$output"
    [ "$status" -eq 0 ]
    [ -e /etc/sudoers.d/60-uid ]
    grep -qx '#2000 ALL=(ALL) NOPASSWD: ALL' /etc/sudoers.d/60-uid
    sudo -l -U alice | grep -q 'NOPASSWD: ALL'
}
