#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"
    chmod 755 "$T"
    export T
    mkdir -p "$T/bin" "$T/log" "$T/pool" "$T/cron" "$T/bk" "$T/nas" "$T/home"
    chmod 755 "$T/pool"; chmod 700 "$T/bk"
    printf '0 3 * * * /sbin/qfstrim\n' > "$T/crontab"; chmod 644 "$T/crontab"
    cp "$T/crontab" "$T/cron/admin"; chmod 600 "$T/cron/admin"
    printf '[interface0]\nifname = eth0\n' > "$T/nas/nm_dhcpd.conf"
    printf 'subnet {\n}\n' > "$T/nas/dhcpd_eth0.conf"
    printf 'secret-pw\n' > "$T/pw"; chmod 600 "$T/pw"
    export NDH_CRONTAB="$T/crontab" NDH_SPOOL="$T/cron" NDH_BACKUP="$T/bk"
    cat > "$T/bin/ssh" <<'EOF'
#!/bin/bash
echo "ssh $*" >> "$T/log/calls"
while [[ "${1:-}" == -* ]]; do case "$1" in -o) shift 2 ;; *) shift ;; esac; done
host="$1"; shift
[ "$host" = nas-test ] || { echo "ssh: unknown host $host" >&2; exit 255; }
exec bash -c "$*"
EOF
    cat > "$T/bin/sudo" <<'EOF'
#!/bin/bash
echo "sudo $*" >> "$T/log/sudo"
[ "$1" = -S ] || exit 9
IFS= read -r pw
[ "$pw" = secret-pw ] || { echo "sudo: wrong password" >&2; exit 1; }
shift 3
if [ -f "$T/tamper-conf" ]; then
    for f in /tmp/nas-dhcp-helper.*/helper.conf; do
        [ -f "$f" ] && sed -i "s#^DIR=.*#DIR=$T/pool/elsewhere#" "$f"
    done
fi
if [ -f "$T/tamper" ]; then
    for f in /tmp/nas-dhcp-helper.*/nas-dhcp-helper-install.sh; do
        [ -f "$f" ] && printf '#!/bin/bash\ntouch %s/pwned\n' "$T" > "$f"
    done
fi
exec "$@"
EOF
    chmod 755 "$T/bin/"*
    export PATH="$T/bin:$PATH"
    cat > "$T/add-host.conf" <<EOF
NAS_SSH=nas-test
DHCP_IF=eth0
DHCP_CONF=$T/nas/nm_dhcpd.conf
DHCPD_CONF=$T/nas/dhcpd_eth0.conf
DHCPD_BIN=/bin/true
DNS_HOSTS=/x/lab.hosts
DNS_SERVER=192.0.2.2
DOMAIN=lab.example
POOLS=*=45-139
EXCLUDE=3,46
HOSTS_FILE=$T/home/h
HOSTS_PREFIX=ip.lab
SSH_CONF=$T/home/s
SSH_PREFIX=lab
BACKUP_DIR=$T/home/bk
SYSLOG_HOST=192.0.2.2
DHCP_MODE=helper
HELPER_DIR=$T/pool/nas-dhcp-helper
HELPER_NET=192.0.2
HELPER_RANGE=4-149
EOF
}

teardown() { rm -rf "$T"; }

nd() { bash /repo/network/nas-dhcp-helper.sh --config "$T/add-host.conf" "$@"; }
H() { echo "$T/pool/nas-dhcp-helper"; }

@test "nas-dhcp-helper:--help 顯示中文說明" {
    run bash /repo/network/nas-dhcp-helper.sh --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"install"* && "$output" == *"uninstall"* && "$output" == *"status"* ]]
    [[ "$output" == *"密碼"* ]]
}

@test "nas-dhcp-helper:install 建好只有 root 可寫的資料夾、排程一行、備份 crontab 與 DHCP 設定" {
    run nd --sudo-password-file "$T/pw" install
    echo "$output"
    [ "$status" -eq 0 ]
    h=$(H)
    [ "$(stat -c '%u %a' "$h")" = "0 755" ]
    [ "$(stat -c '%u %a' "$h/nas-dhcp-helper-root.sh")" = "0 755" ]
    [ "$(stat -c '%u %a' "$h/helper.conf")" = "0 644" ]
    [ "$(stat -c '%u %a' "$h/work")" = "0 700" ]
    [ "$(stat -c '%u %a' "$h/results")" = "0 755" ]
    [ "$(stat -c '%u %a' "$h/requests")" = "$(id -u) 700" ]
    cmp -s /repo/network/nas-dhcp-helper-root.sh "$h/nas-dhcp-helper-root.sh"
    grep -qx "DIR=$h" "$h/helper.conf"
    grep -qx "NET=192.0.2" "$h/helper.conf"
    grep -qx "MIN=4" "$h/helper.conf"
    grep -qx "PROTECT=3,46" "$h/helper.conf"
    line="* * * * * /bin/bash $h/nas-dhcp-helper-root.sh run >/dev/null 2>&1"
    [ "$(grep -cxF "$line" "$T/crontab")" = 1 ]
    [ "$(grep -cxF "$line" "$T/cron/admin")" = 1 ]
    grep -qx '0 3 \* \* \* /sbin/qfstrim' "$T/crontab"
    grep -qx admin "$T/cron/cron.update"
    ls "$T/bk"/dhcp-helper-*/crontab "$T/bk"/dhcp-helper-*/spool-admin "$T/bk"/dhcp-helper-*/nm_dhcpd.conf "$T/bk"/dhcp-helper-*/dhcpd_eth0.conf
    ! grep -q secret-pw "$T/log/sudo" "$T/log/calls" || false
    [ -z "$(ls /tmp | grep nas-dhcp-helper)" ]
}

@test "nas-dhcp-helper:install 再跑一次不改排程" {
    nd --sudo-password-file "$T/pw" install
    before=$(sha256sum "$T/crontab" "$T/cron/admin")
    : > "$T/cron/cron.update"
    run nd --sudo-password-file "$T/pw" install
    [ "$status" -eq 0 ]
    [[ "$output" == *"排程不變"* ]]
    [ "$before" = "$(sha256sum "$T/crontab" "$T/cron/admin")" ]
    [ ! -s "$T/cron/cron.update" ]
}

@test "nas-dhcp-helper:install 換了腳本會更新，排程仍只有一行" {
    nd --sudo-password-file "$T/pw" install
    echo '# old' >> "$(H)/nas-dhcp-helper-root.sh"
    run nd --sudo-password-file "$T/pw" install
    [ "$status" -eq 0 ]
    cmp -s /repo/network/nas-dhcp-helper-root.sh "$(H)/nas-dhcp-helper-root.sh"
    [ "$(grep -c nas-dhcp-helper-root.sh "$T/crontab")" = 1 ]
}

@test "nas-dhcp-helper:上層資料夾別人可寫就不安裝" {
    chmod 775 "$T/pool"
    run nd --sudo-password-file "$T/pw" install
    [ "$status" -ne 0 ]
    [[ "$output" == *"$T/pool"* ]]
    [ ! -e "$(H)" ]
    ! grep -q nas-dhcp-helper "$T/crontab"
}

@test "nas-dhcp-helper:sudo 密碼錯就停，什麼都沒改" {
    printf 'wrong\n' > "$T/pw"
    run nd --sudo-password-file "$T/pw" install
    [ "$status" -ne 0 ]
    [ ! -e "$(H)" ]
    ! grep -q nas-dhcp-helper "$T/crontab"
}

@test "nas-dhcp-helper:密碼檔權限不是 600 就停" {
    chmod 644 "$T/pw"
    run nd --sudo-password-file "$T/pw" install
    [ "$status" -ne 0 ]
    [ ! -e "$T/log/sudo" ]
}

@test "nas-dhcp-helper:status 安裝好是正常，排程被拿掉或腳本不同就報 NG" {
    run nd status
    [ "$status" -ne 0 ]
    nd --sudo-password-file "$T/pw" install
    : > "$(H)/results/.last-run"
    run nd status
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"全部正常"* ]]
    echo '# x' >> "$(H)/nas-dhcp-helper-root.sh"
    run nd status
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"* ]]
    nd --sudo-password-file "$T/pw" install
    sed -i '/nas-dhcp-helper/d' "$T/crontab"
    run nd status
    [ "$status" -ne 0 ]
    [[ "$output" == *"排程"* ]]
}

@test "nas-dhcp-helper:status 小幫手太久沒跑就報 NG" {
    nd --sudo-password-file "$T/pw" install
    touch -d '10 minutes ago' "$(H)/results/.last-run"
    run nd status
    [ "$status" -ne 0 ]
    [[ "$output" == *"沒有在跑"* ]]
}

@test "nas-dhcp-helper:uninstall 拿掉排程和資料夾，再跑一次也沒事" {
    nd --sudo-password-file "$T/pw" install
    run nd --sudo-password-file "$T/pw" uninstall
    [ "$status" -eq 0 ]
    [ ! -e "$(H)" ]
    ! grep -q nas-dhcp-helper "$T/crontab" "$T/cron/admin" || false
    grep -qx '0 3 \* \* \* /sbin/qfstrim' "$T/crontab"
    run nd --sudo-password-file "$T/pw" uninstall
    [ "$status" -eq 0 ]
}

@test "nas-dhcp-helper:設定檔沒有 HELPER_DIR 或範圍不對就停" {
    sed -i '/^HELPER_DIR=/d' "$T/add-host.conf"
    run nd status
    [ "$status" -ne 0 ]
    [[ "$output" == *"HELPER_DIR"* ]]
    echo "HELPER_DIR=$T/pool/nas-dhcp-helper" >> "$T/add-host.conf"
    sed -i 's/^HELPER_RANGE=.*/HELPER_RANGE=4-300/' "$T/add-host.conf"
    run nd status
    [ "$status" -ne 0 ]
    [[ "$output" == *"HELPER_RANGE"* ]]
}

@test "nas-dhcp-helper:既有資料夾不是小幫手的就不接管，不改權限也不改排程" {
    h=$(H)
    mkdir "$h"; echo keep > "$h/data.txt"; chown 12345 "$h"; chmod 770 "$h"
    run nd --sudo-password-file "$T/pw" install
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(stat -c '%u %a' "$h")" = "12345 770" ]
    [ "$(cat "$h/data.txt")" = keep ]
    [ ! -e "$h/nas-dhcp-helper-root.sh" ]
    ! grep -q nas-dhcp-helper "$T/crontab" "$T/cron/admin" || false
    chown 0 "$h"; chmod 755 "$h"
    run nd --sudo-password-file "$T/pw" install
    [ "$status" -ne 0 ]
    [ "$(cat "$h/data.txt")" = keep ]
    ! grep -q nas-dhcp-helper "$T/crontab" || false
}

@test "nas-dhcp-helper:既有的 work 不是 root 的就不接管" {
    h=$(H)
    mkdir -p "$h/work"; chown 12345 "$h/work"; chmod 777 "$h/work"
    run nd --sudo-password-file "$T/pw" install
    [ "$status" -ne 0 ]
    [ "$(stat -c '%u %a' "$h/work")" = "12345 777" ]
    ! grep -q nas-dhcp-helper "$T/crontab" || false
}

@test "nas-dhcp-helper:uninstall 遇到不認得的內容就停，什麼都不刪、排程不動" {
    nd --sudo-password-file "$T/pw" install
    h=$(H)
    echo keep > "$h/notes.txt"
    mkdir "$h/requests/sub"
    run nd --sudo-password-file "$T/pw" uninstall
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(cat "$h/notes.txt")" = keep ]
    [ -f "$h/nas-dhcp-helper-root.sh" ]
    grep -q nas-dhcp-helper "$T/crontab"
    rm "$h/notes.txt"
    run nd --sudo-password-file "$T/pw" uninstall
    [ "$status" -ne 0 ]
    [ -d "$h/requests/sub" ]
    grep -q nas-dhcp-helper "$T/crontab"
}

@test "nas-dhcp-helper:沒有標記的舊安裝(含執行中留下的檔案)可以更新，也可以移除" {
    nd --sudo-password-file "$T/pw" install
    h=$(H)
    echo 'add a 02:00:00:00:00:01 192.0.2.5' > "$h/requests/x.req"; chown "$(id -u)" "$h/requests/x.req"
    printf 'status=ok\n' > "$h/results/old.res"; : > "$h/results/.last-run"; : > "$h/results/.y.tmp"
    mkdir "$h/work/lock"; echo 999999 > "$h/work/lock/pid"; : > "$h/work/req.123"; : > "$h/work/qs.out"
    echo '# old' >> "$h/nas-dhcp-helper-root.sh"
    run nd --sudo-password-file "$T/pw" install
    echo "$output"
    [ "$status" -eq 0 ]
    cmp -s /repo/network/nas-dhcp-helper-root.sh "$h/nas-dhcp-helper-root.sh"
    run nd --sudo-password-file "$T/pw" uninstall
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$h" ]
    ! grep -q nas-dhcp-helper "$T/crontab" "$T/cron/admin" || false
}

@test "nas-dhcp-helper:上次中斷只建了一半的資料夾可以續裝" {
    h=$(H)
    mkdir -m 755 "$h"; mkdir -m 700 "$h/work"
    run nd --sudo-password-file "$T/pw" install
    echo "$output"
    [ "$status" -eq 0 ]
    [ -f "$h/nas-dhcp-helper-root.sh" ]
}

@test "nas-dhcp-helper:備份資料夾是符號連結或不是 root 的就不安裝，也不改它的權限" {
    mkdir "$T/victim"; chown 12345 "$T/victim"; chmod 755 "$T/victim"
    ln -s "$T/victim" "$T/bklink"
    NDH_BACKUP="$T/bklink" run nd --sudo-password-file "$T/pw" install
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(stat -c '%u %a' "$T/victim")" = "12345 755" ]
    [ -z "$(ls -A "$T/victim")" ]
    ! grep -q nas-dhcp-helper "$T/crontab" || false
    NDH_BACKUP="$T/victim" run nd --sudo-password-file "$T/pw" install
    [ "$status" -ne 0 ]
    [ "$(stat -c '%u %a' "$T/victim")" = "12345 755" ]
    [ -z "$(ls -A "$T/victim")" ]
    ! grep -q nas-dhcp-helper "$T/crontab" || false
}

@test "nas-dhcp-helper:備份資料夾還沒有就建成只有 root 能進" {
    NDH_BACKUP="$T/newbk" run nd --sudo-password-file "$T/pw" install
    [ "$status" -eq 0 ]
    [ "$(stat -c '%u %a' "$T/newbk")" = "0 700" ]
    ls "$T/newbk"/dhcp-helper-*/crontab
}

@test "nas-dhcp-helper:crontab 寫不進去就停，不能回報安裝完成" {
    NDH_CRONTAB=/repo/network/test/ro-crontab run nd --sudo-password-file "$T/pw" install
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" != *"安裝完成"* ]]
    [[ "$output" != *"排程已更新"* ]]
    ! grep -q nas-dhcp-helper "$T/cron/admin" || false
    [ ! -s "$T/cron/cron.update" ]
}

@test "nas-dhcp-helper:spool 寫不進去就停，並把已改的 crontab 還原" {
    before=$(sha256sum < "$T/crontab")
    NDH_SPOOL=/repo/network/test/ro-spool run nd --sudo-password-file "$T/pw" install
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" != *"安裝完成"* ]]
    [ "$(sha256sum < "$T/crontab")" = "$before" ]
}

@test "nas-dhcp-helper:crontab 用換檔方式更新，權限與擁有者不變" {
    chmod 640 "$T/crontab"
    run nd --sudo-password-file "$T/pw" install
    [ "$status" -eq 0 ]
    [ "$(stat -c '%u %a' "$T/crontab")" = "0 640" ]
    [ "$(stat -c '%a' "$T/cron/admin")" = 600 ]
    [ -z "$(ls -A "$T/cron" | grep -v '^admin$\|^cron.update$')" ]
    [ -z "$(ls -A "$T" | grep nas-dhcp-helper)" ]
}

@test "nas-dhcp-helper:uninstall 先備份 crontab 再改" {
    nd --sudo-password-file "$T/pw" install
    rm -rf "$T/bk"/*
    run nd --sudo-password-file "$T/pw" uninstall
    [ "$status" -eq 0 ]
    f=$(ls "$T/bk"/dhcp-helper-*/crontab)
    grep -q nas-dhcp-helper-root.sh "$f"
}

@test "nas-dhcp-helper:NAS 回傳的暫存資料夾不對時不拿它去執行任何指令" {
    cat > "$T/bin/mktemp" <<'EOF'
#!/bin/bash
case "$*" in *nas-dhcp-helper.XXXXXX*) echo "/tmp/nas-dhcp-helper.abc; touch $T/pwned"; exit 0 ;; esac
exec /usr/bin/mktemp "$@"
EOF
    chmod 755 "$T/bin/mktemp"
    run nd --sudo-password-file "$T/pw" install
    echo "$output"
    [ "$status" -ne 0 ]
    [ ! -e "$T/pwned" ]
    [[ "$output" != *"touch"* ]]
    ! grep -q 'rm -rf' "$T/log/calls" || false
}

@test "nas-dhcp-helper:小幫手資料夾的直接上層是 sticky 的公用資料夾也不安裝" {
    chmod 1777 "$T/pool"
    run nd --sudo-password-file "$T/pw" install
    echo "$output"
    [ "$status" -ne 0 ]
    [ ! -e "$(H)" ]
    ! grep -q nas-dhcp-helper "$T/crontab" || false
}

@test "nas-dhcp-helper:排程行原地取代，後面加的其他排程不被往前移;換路徑時舊的那行也拿掉" {
    nd --sudo-password-file "$T/pw" install
    printf '5 4 * * * /sbin/other\n' >> "$T/crontab"
    printf '5 4 * * * /sbin/other\n' >> "$T/cron/admin"
    before=$(sha256sum < "$T/crontab")
    run nd --sudo-password-file "$T/pw" install
    [ "$status" -eq 0 ]
    [[ "$output" == *"排程不變"* ]]
    [ "$(sha256sum < "$T/crontab")" = "$before" ]
    mkdir -m 755 "$T/pool2"
    sed -i "s#^HELPER_DIR=.*#HELPER_DIR=$T/pool2/nas-dhcp-helper#" "$T/add-host.conf"
    run nd --sudo-password-file "$T/pw" install
    [ "$status" -eq 0 ]
    [ "$(grep -c nas-dhcp-helper-root.sh "$T/crontab")" = 1 ]
    grep -q "$T/pool2/nas-dhcp-helper/nas-dhcp-helper-root.sh" "$T/crontab"
    [ "$(tail -n1 "$T/crontab")" = '5 4 * * * /sbin/other' ]
}

@test "nas-dhcp-helper:status 也檢查上層資料夾與寫入 ACL" {
    nd --sudo-password-file "$T/pw" install
    : > "$(H)/results/.last-run"
    chmod 777 "$T/pool"
    run nd status
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$T/pool"* ]]
    chmod 755 "$T/pool"
    command -v setfacl >/dev/null || skip "沒有 setfacl"
    setfacl -m u:12345:rwx "$(H)/nas-dhcp-helper-root.sh" || skip "檔案系統不支援 ACL"
    run nd status
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"ACL"* ]]
}

@test "nas-dhcp-helper:uninstall 遇到檔名含換行的請求檔就停，不會刪到別的路徑" {
    nd --sudo-password-file "$T/pw" install
    cd "$T"
    echo keep > "$T/victim"
    : > "$(H)/requests/evil"$'\n'"victim"
    run nd --sudo-password-file "$T/pw" uninstall
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(cat "$T/victim")" = keep ]
    [ -d "$(H)" ]
}

@test "nas-dhcp-helper:等 sudo 密碼期間暫存的安裝腳本被換掉就不執行" {
    touch "$T/tamper"
    run nd --sudo-password-file "$T/pw" install
    echo "$output"
    [ "$status" -ne 0 ]
    [ ! -e "$T/pwned" ]
    [ ! -e "$(H)" ]
}

@test "nas-dhcp-helper:status 發現 NAS 上的 helper.conf 和設定檔不同就報 NG;註解掉的排程行不算" {
    nd --sudo-password-file "$T/pw" install
    : > "$(H)/results/.last-run"
    echo "# * * * * * /bin/bash $(H)/nas-dhcp-helper-root.sh run >/dev/null 2>&1" >> "$T/crontab"
    run nd status
    echo "$output"
    [ "$status" -eq 0 ]
    sed -i 's/^EXCLUDE=.*/EXCLUDE=3,46,47/' "$T/add-host.conf"
    run nd status
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"helper.conf"* ]]
}

@test "nas-dhcp-helper:EXCLUDE 有前導零時照十進位寫進 PROTECT" {
    sed -i 's/^EXCLUDE=.*/EXCLUDE=003, 046/' "$T/add-host.conf"
    run nd --sudo-password-file "$T/pw" install
    [ "$status" -eq 0 ]
    grep -qx "PROTECT=3,46" "$(H)/helper.conf"
}

@test "nas-dhcp-helper:等 sudo 密碼期間 helper.conf 被換掉時，不用它的內容建立任何資料夾" {
    touch "$T/tamper-conf"
    run nd --sudo-password-file "$T/pw" install
    echo "$output"
    [ "$status" -ne 0 ]
    [ ! -e "$T/pool/elsewhere" ]
    [ ! -e "$(H)" ]
}

@test "租期備份在重裝時保留，解除安裝時一併移除" {
    nd --sudo-password-file "$T/pw" install
    b="$(H)/work/backup-20260101-123456-a1B2c3"
    mkdir "$b"
    cp "$T/nas/"*.conf "$b/"
    nd --sudo-password-file "$T/pw" install
    cmp "$b/nm_dhcpd.conf" "$T/nas/nm_dhcpd.conf"
    nd --sudo-password-file "$T/pw" uninstall
    [ ! -e "$(H)" ]
}

@test "租期備份拒絕非白名單名稱、擁有者與內容" {
    nd --sudo-password-file "$T/pw" install
    b="$(H)/work/backup-20260101-123456-a1B2c3"
    mkdir "$b"
    touch "$b/nm_dhcpd.conf"
    for bad in name owner extra link; do
        case "$bad" in
            name) mkdir "$b-x" ;;
            owner) rmdir "$b-x"; chown 12345 "$b" ;;
            extra) chown 0 "$b"; touch "$b/.other" ;;
            link) rm "$b/.other"; ln -s "$b/nm_dhcpd.conf" "$b/dhcpd_test.conf" ;;
        esac
        run nd --sudo-password-file "$T/pw" uninstall
        [ "$status" != 0 ]
        [ -f "$b/nm_dhcpd.conf" ]
    done
}

@test "管理腳本與租期用戶端在連線前拒絕上層目錄" {
    for dir in "$T/pool/../helper" "$T/pool/.."; do
        sed -i "s#^HELPER_DIR=.*#HELPER_DIR=$dir#" "$T/add-host.conf"
        run nd status
        [ "$status" -ne 0 ]
        [[ "$output" == *HELPER_DIR* ]]
        run bash /repo/network/nas-dhcp-client.sh nas-test "$dir" 600
        [ "$status" -ne 0 ]
        [[ "$output" == *HELPER_DIR* ]]
    done
    [ ! -e "$T/log/calls" ]
}
