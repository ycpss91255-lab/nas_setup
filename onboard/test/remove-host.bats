#!/usr/bin/env bats

load helper

setup() {
    common_setup
    R="$T/repo"
    export ONBOARD_ROOT="$R" XDG_STATE_HOME="$T/state" ADD_HOST_CONF="$T/add-host.conf"
    mkdir -p "$R"/{onboard,network,ldap,desktop,syslog,monitor/{client,zabbix},tools}
    cp /repo/onboard/remove-host.sh "$R/onboard/"
    touch "$R/tools/images-common.sh"
    cmd=(bash /repo/onboard/remove-host.sh node-05 --user ops --config "$T/onboard.conf")
    here=(bash /repo/onboard/remove-host.sh here --name node-05 --admin ops)
    tty=(python3 /repo/network/test/tty-drive.py '請重新輸入主機名稱' 'node-05\n')
    pw=(--nas-pw-file "$T/nas" --sudo-pw-file "$T/sudo")
    printf 'ADMIN_USER=shared\nSSH_IDENTITY=~/identity\n' > "$T/onboard.conf"
    cat > "$ADD_HOST_CONF" <<'CONF'
NAS_SSH=store
NAS_USER=owner
DHCP_MODE=helper
DHCP_IF=eth0
HOSTS_PREFIX=ip.lab
DNS_HOSTS=/etc/lab.hosts
DOMAIN=lab.test
CONF
    printf '192.0.2.5 node-05.lab.test ip.lab.node-05\n' > "$T/dns"
    cp "$T/dns" "$T/getent"
    touch "$T/dhcpd"
    cat > "$T/exports" <<'EXPORTS'
"/share/data/homes" 192.0.2.50(rw) 192.0.2.5(ro)
"/share/data/other" 192.0.2.50(rw)
/share/data/work 192.0.2.5(rw) 192.0.2.6(ro)
EXPORTS
    printf '%s data/%s\n' homes homes other other work work only only > "$T/share-links"
    echo nas-test > "$T/nas"
    echo sudo-test > "$T/sudo"
    chmod 600 "$T/nas"
    chmod 400 "$T/sudo"
    echo node-05 > "$T/hostname"
    echo 'ops pts/0' > "$T/who"
    : > "$T/ps"
    printf 'nas-gpu-exporter\nnas-node-exporter\n' > "$T/docker"
    touch "$T/log/steps" "$T/log/modules"
    echo '1000 ops' > "$T/processes"
    echo '1 1000 ops seat0' > "$T/loginctl"
    for tool in hostname who docker; do
        stub "$tool" "cat '$T/$tool'"
    done
    stub loginctl 'case "$*" in
        "list-sessions --no-legend") cat "$T/loginctl" ;;
        "show-session "*" -p Class --value") if [[ -f $T/class-$2 ]]; then cat "$T/class-$2"; else echo user; fi ;;
        *) exit 1 ;;
    esac'
    stub ps 'case "$*" in
        "-eo uid=,user:256=,unit=,uunit=,comm=") cat "$T/processes" ;;
        "-eo uid=,user:256=") awk "{print \$1, \$2}" "$T/processes" ;;
        *) cat "$T/ps" ;;
    esac'
    stub getent 'if [[ $1 == -s ]]; then [[ $* == "-s files passwd ops" && ! -e $T/ldap-only ]]; elif [[ $* == "passwd shared" ]]; then false; else cat "$T/getent"; fi'
    stub id 'if [[ $1 == -Gn ]]; then echo "$2"; else exec /usr/bin/id "$@"; fi'
    stub nc "[[ ! -e '$T/down' ]]"
    stub setsid 'if [[ -e $T/no-setsid ]]; then shift; exec "$@"; fi
exec /usr/bin/setsid "$@"'
    stub ssh "$(cat <<'SSH'
case "${!#}" in
    node-05) [[ $1 == -G ]] || exit 1; cat "$T/alias" 2>/dev/null || echo "hostname node-05" ;;
    "cat /etc/lab.hosts") cat "$T/dns" ;;
    "cat /etc/dhcp/dhcpd_eth0.conf"|"cat /custom/dhcpd.conf") cat "$T/dhcpd" ;;
    "cat /etc/exports") cat "$T/exports" ;;
    "for l in /share/*;"*) [[ ! -e $T/links-fail ]] || exit 1; cat "$T/share-links" ;;
    "bash -s")
        if [[ -e $T/down || -e $T/denied ]]; then cat >/dev/null; exit 255; fi
        exec bash -s ;;
    "mktemp -d /tmp/remove-host.XXXXXX") echo /tmp/remove-host.ABC123 ;;
    "tar -xf - -C /tmp/remove-host.ABC123") tar -tf - > "$T/tar" ;;
    "sudo -S -k -p '' bash -c '(( EUID == 0 ))'")
        cat > "$T/probe-stdin"
        [[ ! -e $T/sudo-denied ]] ;;
    "sudo -S "*)
        echo "here ${!#}" >> "$T/log/steps"
        cat > "$T/stdin"
        if [[ ${!#} == "sudo -S -p '' bash /tmp/remove-host.ABC123/onboard/remove-host.sh here --check-only --name node-05 --admin ops --protect shared" ]]; then
            exec bash "$ONBOARD_ROOT/onboard/remove-host.sh" here --check-only --name node-05 --admin ops --protect shared
        fi
        if [[ -e $T/run-here && ${!#} == *" here --name node-05 --admin ops --protect shared" ]]; then
            exec bash "$ONBOARD_ROOT/onboard/remove-host.sh" here --name node-05 --admin ops --protect shared
        fi
        if [[ -e $T/run-here && ${!#} == *" here --name node-05 --admin ops" ]]; then
            exec bash "$ONBOARD_ROOT/onboard/remove-host.sh" here --name node-05 --admin ops
        fi
        exit "${HOST_RC:-0}" ;;
    "rm -rf -- /tmp/remove-host.ABC123") exit 0 ;;
    *) exit 99 ;;
esac
SSH
)"
    for mod in network/add-host ldap/nas-nfs-access monitor/zabbix/add-node; do
        cat > "$R/$mod.sh" <<'STUB'
id=${0##*/}
echo "$id $*" >> "$T/log/steps"
if [[ $* == *--dry-run* ]]; then
    [[ -z ${REJECT:-} ]] || exit 1
    if [[ -f $T/second-plan ]] && grep -q '^here sudo' "$T/log/steps"; then
        cat "$T/second-plan"
    elif [[ -e $T/no-network ]]; then
        echo "沒有 $2 的設定，沒有變更"
    else
        echo "IP:${PLAN_IP:-192.0.2.5}  MAC:02:00:00:00:00:05"
    fi
    exit 0
fi
[[ ${FAIL:-} != "$id" ]] || exit 1
if [[ $id != add-host.sh ]]; then
    if { exec 3<>/dev/tty; } 2>/dev/null; then exit 1; fi
    [[ ! -t 0 && ${!#} == --yes ]] || exit 1
    file=${@: -2:1}
    [[ $(stat -c %a "$file") == 600 ]] || exit 1
    cmp "$file" "$T/nas" || exit 1
fi
STUB
    done
    cat > "$T/expected" <<'STEPS'
monitor/client/remove-gpu-exporter.sh here
monitor/client/remove-node-exporter.sh here
onboard/host-audit.sh remove
onboard/sshd-log.sh remove
syslog/remove-syslog.sh here
onboard/docker-gc.sh remove
ldap/install-docker-access.sh remove --yes
ldap/install-rootless-docker.sh remove
ldap/remove-nas-folders.sh here
ldap/install-home-perms.sh remove
desktop/remove-desktop-fixes.sh here
ldap/install-ldap-ca.sh remove
ldap/remove-sssd-ldap.sh here
onboard/apt-hold.sh remove
STEPS
    while read -r mod _; do
        cat > "$R/$mod" <<'STUB'
echo "${0#"$ONBOARD_ROOT"/} $*" >> "$T/log/modules"
[[ /dev/stdin -ef /dev/null && ${FAIL:-} != "${0##*/}" ]]
STUB
    done < "$T/expected"
    cat > "$R/onboard/publish-guides.sh" <<'STUB'
echo "publish-guides.sh $*" >> "$T/log/steps"
[[ /dev/stdin -ef /dev/null ]] || exit 1
if [[ ${FAIL:-} == publish-guides.sh ]]; then echo "需重新簽章:wifi/setup.ps1" >&2; exit 1; fi
STUB
    setup_done
}

teardown() {
    setup_ok || return 0
    if [[ -e $T/audit-created ]]; then rm -f /etc/profile.d/nas-history.sh; fi
    if [[ -e $T/ca-created ]]; then rm -f /etc/ssl/nas-ldap-ca.pem; fi
    if [[ ${home_dir:-} == /home/test.?????? ]]; then
        rm -f -- "$home_dir/keep"
        rmdir -- "$home_dir"
    fi
    if [[ -e $T/socket-created ]]; then rm -f /var/run/docker.sock; fi
    if [[ -e $T/device-created ]]; then rm -rf /usr/local/bin/lab-device /etc/lab-device /var/lib/lab-device "${device_files[@]}"; fi
    common_teardown
}

make_socket() {
    if [[ ! -S /var/run/docker.sock ]]; then
        python3 -c 'import socket; socket.socket(socket.AF_UNIX).bind("/var/run/docker.sock")'
        touch "$T/socket-created"
    fi
}

steps() { cat "$T/log/steps"; }
guide_conf() {
    printf 'WIFI_CONFIG=wifi.conf\nSSH_HOSTS=hosts\nSSH_TEMPLATE=template.md\nSSH_MAP=map\nSSH_DEST=/share/ssh\n' > "$T/guide.conf"
    touch "$T/hosts" "$T/template.md"
}
apply_remove() { "${tty[@]}" -- "${cmd[@]}" --apply "${pw[@]}" "$@"; }

@test "預覽只做唯讀檢查，不問密碼、不寫狀態" {
    run "${cmd[@]}"
    [ "$status" -eq 0 ]
    [[ $output == *要做*homes,work*保留不刪* && $output != *密碼* ]]
    [ "$(steps)" = "add-host.sh remove node-05 --config $ADD_HOST_CONF --dry-run" ]
    [[ $(calls) != *sudo* && $(calls) != *mktemp* ]]
    [ ! -e "$XDG_STATE_HOME" ]
    [[ $(calls) == *HostKeyAlias=ip.lab.node-05*"-i $HOME/identity -o IdentitiesOnly=yes ops@192.0.2.5"* ]]
}

@test "輸入錯誤名稱時零改動" {
    run python3 /repo/network/test/tty-drive.py '請重新輸入主機名稱' 'node-06\n' -- "${cmd[@]}" --apply
    [ "$status" -eq 1 ]
    [[ $output == *名稱不符* && $output != *密碼* ]]
    [[ $(calls) != *mktemp* ]]
    [ ! -e "$XDG_STATE_HOME" ]
    [ "$(wc -l < "$T/log/steps")" -eq 1 ]
}

@test "在線移除依序執行，密碼只從檔案和標準輸入傳入" {
    echo 'hostkeyalias ip.lab.node-05' > "$T/alias"
    run apply_remove --nas-user other
    [ "$status" -eq 2 ]
    [[ $output == *移除結果*完成*主機端*未涵蓋*SSH* && $output != *"ssh-guide.sh build"* ]]
    auth="--user other --password-file $T/nas --yes"
    [ "$(steps)" = "add-host.sh remove node-05 --config $ADD_HOST_CONF --dry-run
here sudo -S -p '' bash /tmp/remove-host.ABC123/onboard/remove-host.sh here --name node-05 --admin ops --protect shared
add-host.sh remove node-05 --config $ADD_HOST_CONF --dry-run
add-node.sh remove --host node-05 --config $ADD_HOST_CONF $auth
nas-nfs-access.sh remove --config $ADD_HOST_CONF --ip 192.0.2.5 --share homes,work $auth
add-host.sh remove node-05 --config $ADD_HOST_CONF --yes" ]
    [[ $(calls) == *"ops@node-05 bash -s"*"rm -rf -- /tmp/remove-host.ABC123"*"setsid -w bash $R/monitor/zabbix/add-node.sh"*"setsid -w bash $R/ldap/nas-nfs-access.sh"* ]]
    cmp "$T/sudo" "$T/stdin"
    grep -qx onboard/remove-host.sh "$T/tar"
    [ "$(cat "$XDG_STATE_HOME/remove-host/node-05")" = "192.0.2.5 done net" ]
}

@test "終端機可改 NAS 帳號，兩個密碼不回顯且暫存檔會刪除" {
    run "${tty[@]}" 'NAS 帳號' 'other\n' 'NAS 密碼' 'nas-test\n' 'sudo 密碼' 'sudo-test\n' -- "${cmd[@]}" --apply
    [ "$status" -eq 2 ]
    [[ $output == *"NAS 帳號 [owner]"* && $output != *nas-test* && $output != *sudo-test* ]]
    cmp "$T/sudo" "$T/stdin"
    cmp "$T/sudo" "$T/probe-stdin"
    [[ $(calls) != *"sudo -n"* ]]
    [[ $(steps) == *"--user other"* ]]
    file="$(awk '/^add-node.sh/{print $(NF-1)}' "$T/log/steps")"
    [[ -n $file ]]
    [ ! -e "$file" ]
}

@test "主機端成功後 IP 或 MAC 改變就要求重新預覽，NAS 不動" {
    for plan in 'IP:192.0.2.6  MAC:02:00:00:00:00:05' 'IP:192.0.2.5  MAC:02:00:00:00:00:06' 'IP:192.0.2.5  MAC:無' ''; do
        : > "$T/log/steps"
        echo "$plan" > "$T/second-plan"
        run apply_remove
        [ "$status" -eq 1 ]
        [[ $output == *重新預覽* && $(steps) == *--dry-run*"here sudo"*--dry-run ]]
        [[ $(steps) != *add-node.sh* && $(steps) != *nas-nfs-access.sh* && $(steps) != *--yes* ]]
        rm "$XDG_STATE_HOME/remove-host/node-05"
    done
}

@test "預覽沒有 IP 與 MAC，第二次出現就停止" {
    touch "$T/no-network"
    echo 'IP:192.0.2.5  MAC:02:00:00:00:00:05' > "$T/second-plan"
    run apply_remove
    [ "$status" -eq 1 ]
    [[ $output == *重新預覽* && $(steps) != *--yes* ]]
}

@test "主機端失敗或被擋下都不修改 NAS" {
    for code in 1 3; do
        export HOST_RC=$code
        run apply_remove
        [ "$status" -eq "$code" ]
        [[ $output == *修好後再跑一次同一個指令會接著做* ]]
        [[ $(steps) != *--yes* && $(calls) == *"rm -rf -- /tmp/remove-host.ABC123"* ]]
        [[ ! -e $XDG_STATE_HOME ]]
    done
}

@test "here 遇到其他登入者、系統容器、rootless 容器或名稱不符都停止" {
    for fixture in who docker ps hostname; do
        case "$fixture" in
            who) echo 'visitor pts/1' > "$T/who"; expected=visitor ;;
            docker) make_socket; echo training > "$T/docker"; expected=training ;;
            ps) echo 'visitor /usr/bin/containerd-shim-runc-v2 -id job' > "$T/ps"; expected=job ;;
            hostname) echo node-06 > "$T/hostname"; expected=node-06 ;;
        esac
        run "${here[@]}"
        [ "$status" -eq 3 ]
        [[ $output == *"$expected"* ]]
        [ ! -s "$T/log/modules" ]
        : > "$T/$fixture"
    done
}

@test "here 只有管理員與 exporter 時按順序移除十二項並列出保留的家目錄" {
    if [[ ! -e /etc/profile.d/nas-history.sh ]]; then touch /etc/profile.d/nas-history.sh "$T/audit-created"; fi
    if [[ ! -e /etc/ssl/nas-ldap-ca.pem ]]; then touch /etc/ssl/nas-ldap-ca.pem "$T/ca-created"; fi
    home_dir="$(mktemp -d /home/test.XXXXXX)"
    touch "$home_dir/keep"
    run "${here[@]}"
    [ "$status" -eq 0 ]
    [[ $output == *保留，沒有刪*"$home_dir"*root*"/var/lib/rootless-docker"* && -f $home_dir/keep ]]
    cmp "$T/expected" "$T/log/modules"
}

device_files=(/etc/lab-device/config /etc/lab-device/devices.csv /var/lib/lab-device/state.json /etc/udev/rules.d/71-lab-device.rules
    /etc/systemd/system/lab-device-sync.service /etc/systemd/system/lab-device-sync.timer)
device_module() {
    touch "$T/device-created"
    printf '#!/bin/bash\necho "lab-device $*" >> %q\nexit "$(cat %q 2>/dev/null || echo 0)"\n' "$T/log/modules" "$T/device-rc" > /usr/local/bin/lab-device
    chmod 755 /usr/local/bin/lab-device
}

@test "here 有外接設備授權時在 Docker 與 LDAP 之前移除，再刪掉程式" {
    device_module
    run "${here[@]}"
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e /usr/local/bin/lab-device ]
    [ "$(grep -c '^lab-device' "$T/log/modules")" -eq 1 ]
    [ "$(grep -A1 '^lab-device remove-all$' "$T/log/modules" | tail -n1)" = 'ldap/install-docker-access.sh remove --yes' ]
}

@test "here 外接設備授權移除失敗就停止，保留程式供重跑" {
    device_module
    echo 1 > "$T/device-rc"
    run "${here[@]}"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ $output == *外接設備授權*失敗* ]]
    [ -x /usr/local/bin/lab-device ]
    [[ $(cat "$T/log/modules") != *install-docker-access* ]]
}

@test "here 外接設備授權只剩設定沒有程式時停止" {
    touch "$T/device-created"
    for f in "${device_files[@]}"; do
        mkdir -p "$(dirname "$f")"
        touch "$f"
        run "${here[@]}"
        echo "$output"
        [ "$status" -eq 1 ]
        [[ $output == *"$f"*device-access.sh* ]]
        [[ $(cat "$T/log/modules") != *install-docker-access* ]]
        rm "$f"
    done
}

@test "here 沒有外接設備授權就略過，移除結果提示管理端的設備對應表" {
    run "${here[@]}"
    [ "$status" -eq 0 ]
    [[ $output == *已經沒有外接設備授權* ]]
    run "${cmd[@]}"
    [[ ${output##*保留不還原} == *設備對應表*手動*node-05*"不要用 deploy.sh remove"* ]]
}

@test "here 模組失敗就印出名稱，不執行後續模組" {
    run env FAIL=remove-syslog.sh "${here[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *"remove-syslog.sh 失敗"* ]]
    [[ $(cat "$T/log/modules") != *install-docker-access* ]]
}

@test "離線只探測連接埠，不登入主機，照常清 NAS" {
    touch "$T/down"
    run apply_remove --offline
    [ "$status" -eq 2 ]
    [[ $output == *移除結果*沒有清到*主機端* ]]
    [[ $(calls) != *ops@* && $(steps) == *add-node.sh*nas-nfs-access.sh*add-host.sh*--yes* ]]
}

@test "連接埠通時拒絕離線模式" {
    run "${cmd[@]}" --offline
    [ "$status" -eq 1 ]
    [[ $output == *不能使用*--offline* && $(steps) != *--yes* ]]
}

@test "預覽 SSH 失敗回傳 1，區分關機與登入失敗" {
    touch "$T/down"
    run "${cmd[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *22*--offline*未檢查* ]]
    mv "$T/down" "$T/denied"
    run "${cmd[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *登入失敗*未檢查* && $output != *--offline* ]]
    [[ $(calls) != *sudo* && $(calls) != *mktemp* ]]
}

assert_no_changes() {
    [ "$(steps)" = "add-host.sh remove node-05 --config $ADD_HOST_CONF --dry-run" ]
    [[ $(calls) != *mktemp* ]]
    [ ! -e "$T/tar" ]
    [ ! -e "$XDG_STATE_HOME" ]
    [ ! -s "$T/log/modules" ]
}

@test "非互動金鑰登入失敗時 --apply 在任何改動前停止" {
    touch "$T/denied"
    run apply_remove
    [ "$status" -eq 1 ]
    [[ $output == *登入失敗* && $(calls) != *sudo* ]]
    grep -q 'BatchMode=yes.*PreferredAuthentications=publickey.*ops@192.0.2.5 bash -s' "$T/log/calls"
    assert_no_changes
}

@test "sudo 預檢失敗時 --apply 在遠端建目錄與修改 NAS 前停止" {
    touch "$T/sudo-denied"
    run apply_remove
    [ "$status" -eq 1 ]
    [[ $output == *sudo* && $output != *sudo-test* && $(calls) != *"sudo -n"* ]]
    cmp "$T/sudo" "$T/probe-stdin"
    assert_no_changes
}

@test "沒有 add-node 仍會移除 NFS 和網路紀錄" {
    rm "$R/monitor/zabbix/add-node.sh"
    guide_conf
    run apply_remove --guide-config "$T/guide.conf"
    [ "$status" -eq 2 ]
    [[ $output == *移除結果*未涵蓋*Zabbix* ]]
    [[ $(steps) == *nas-nfs-access*add-host.sh*--yes* && $(steps) != *add-node* ]]
}

@test "任一 NAS 或網路步驟失敗都停下，DNS 消失後可從狀態檔續跑" {
    for step in add-node.sh nas-nfs-access.sh add-host.sh; do
        rm -f "$T/no-network"
        cp "$T/dns" "$T/getent"
        rm -f "$XDG_STATE_HOME/remove-host/node-05"
        : > "$T/log/steps"
        export FAIL=$step
        run apply_remove
        [ "$status" -eq 1 ]
        [[ $output == *"$step 失敗"*修好後再跑一次同一個指令會接著做* ]]
        [[ $(tail -1 "$T/log/steps") == "$step "* && $(steps) == *"here sudo"* ]]
        [ "$(stat -c %a "$XDG_STATE_HOME/remove-host/node-05")" = 600 ]
        touch "$T/no-network"
        unset FAIL
        : > "$T/getent"
        : > "$T/log/steps"
        run apply_remove
        [ "$status" -eq 2 ]
        [[ $output == *上次已處理* && $output != *"sudo 密碼"* ]]
        [[ $(steps) == *"here --check-only"*"--ip 192.0.2.5"*add-host.sh*--yes* ]]
    done
}

@test "連線說明只移除主機清單與範本中這台的行，備份權限為 600，接著自動重建發佈，重跑不再備份" {
    export HOME="$T/home"
    guide_conf
    sed -i 's|^SSH_TEMPLATE=.*|SSH_TEMPLATE=~/template.md|' "$T/guide.conf"
    mkdir -p "$HOME"
    printf 'node-050 ip.lab.node-05\nnode-05 ip.lab.node-05\n# 保留' > "$T/hosts"
    printf '| 主機 | 完整名稱 |\n|---|---|\n| node-050 | `node-050.lab.test` |\n| `node-05` | `node-05.lab.test` |\n\n```text\n| node-05 | 範例 |\n```' > "$HOME/template.md"
    cp "$T/hosts" "$T/hosts.orig"
    cp "$HOME/template.md" "$T/template.orig"
    for round in 1 2; do
        : > "$T/log/steps"
        run apply_remove --guide-config "$T/guide.conf"
        [ "$status" -eq 0 ]
        [[ $output != *未涵蓋* && $output != *"ssh-guide.sh build"* ]]
        cmp "$T/hosts.orig" "$T/hosts".bak-remove-host-*
        cmp "$T/template.orig" "$HOME/template.md".bak-remove-host-*
        [ "$(stat -c %a "$T/hosts".bak-remove-host-*)" = 600 ]
        [ "$(stat -c %a "$HOME/template.md".bak-remove-host-*)" = 600 ]
        [ "$(cat "$T/hosts")" = $'node-050 ip.lab.node-05\n# 保留' ]
        [ "$(cat "$HOME/template.md")" = $'| 主機 | 完整名稱 |\n|---|---|\n| node-050 | `node-050.lab.test` |\n\n```text\n| node-05 | 範例 |\n```' ]
        if ((round == 1)); then
            [[ $(steps) == *"add-host.sh remove node-05 --config $ADD_HOST_CONF --yes"*"publish-guides.sh --config $T/guide.conf"* ]]
        else
            [[ $(steps) != *publish-guides.sh* ]]
        fi
    done
}

@test "預覽列出要改的連線說明清單與自動重建發佈，不執行發佈" {
    guide_conf
    echo 'node-05 ip.lab.node-05' > "$T/hosts"
    run "${cmd[@]}" --guide-config "$T/guide.conf"
    [ "$status" -eq 0 ]
    [[ $output == *要做*"$T/hosts"*重建與發佈* && $(steps) != *publish-guides.sh* ]]
}

@test "沒有 publish-guides.sh 時清單照改，重建發佈列為未涵蓋並提示指令" {
    guide_conf
    echo 'node-05 ip.lab.node-05' > "$T/hosts"
    rm "$R/onboard/publish-guides.sh"
    run apply_remove --guide-config "$T/guide.conf"
    [ "$status" -eq 2 ]
    [ ! -s "$T/hosts" ]
    [[ $output == *未涵蓋*重建與發佈*"publish-guides.sh --config $T/guide.conf"* ]]
}

@test "發佈失敗（如已簽章腳本要重新簽章）時停下並保留狀態與金鑰，重跑會再發佈" {
    guide_conf
    echo 'node-05 ip.lab.node-05' > "$T/hosts"
    mkdir -p "$T/home/.ssh"
    key="$(ssh-keygen -q -t ed25519 -N '' -f "$T/hk" <<< y >/dev/null; cut -d' ' -f1,2 "$T/hk.pub")"
    printf 'ip.lab.node-05 %s\n' "$key" > "$T/home/.ssh/known_hosts"
    cp "$T/home/.ssh/known_hosts" "$T/original"
    HOME="$T/home" FAIL=publish-guides.sh run apply_remove --guide-config "$T/guide.conf"
    [ "$status" -eq 1 ]
    [[ $output == *需重新簽章*重建或發佈失敗*修好後再跑一次同一個指令會接著做* ]]
    [ -f "$XDG_STATE_HOME/remove-host/node-05" ]
    cmp "$T/home/.ssh/known_hosts" "$T/original"
    touch "$T/no-network"
    : > "$T/getent"
    echo '192.0.2.9 node-09.lab.test ip.lab.node-09' > "$T/dns"
    : > "$T/log/steps"
    HOME="$T/home" run apply_remove --guide-config "$T/guide.conf"
    [ "$status" -eq 0 ]
    [[ $(steps) == *"publish-guides.sh --config $T/guide.conf"* ]]
    [ ! -e "$XDG_STATE_HOME/remove-host/node-05" ]
    ! ssh-keygen -F ip.lab.node-05 -f "$T/home/.ssh/known_hosts" >/dev/null || false
}

@test "連線說明設定檔缺少 SSH_HOSTS 或 SSH_TEMPLATE 時停止" {
    for key in SSH_HOSTS SSH_TEMPLATE; do
        guide_conf
        sed -i "/^$key=/d" "$T/guide.conf"
        run "${cmd[@]}" --guide-config "$T/guide.conf"
        [ "$status" -eq 1 ]
        [[ $output == *"$key"* ]]
    done
}

@test "預覽後才加進範本的這台紀錄，修改前重新核對也會拿掉並發佈" {
    guide_conf
    sed -i '2i if [[ $* == *--dry-run* ]] \&\& grep -q -- --dry-run "$T/log/steps"; then printf "|---|\\n| node-05 | x |\\n" > "$T/template.md"; fi' "$R/network/add-host.sh"
    run apply_remove --guide-config "$T/guide.conf"
    [ "$status" -eq 0 ]
    [ "$(cat "$T/template.md")" = '|---|' ]
    [[ $(steps) == *"publish-guides.sh --config $T/guide.conf"* ]]
}

@test "全部完成後重跑同一指令回 0 並顯示已移除，不要求 --ip、不問密碼" {
    guide_conf
    run apply_remove --guide-config "$T/guide.conf"
    [ "$status" -eq 0 ]
    touch "$T/no-network"
    : > "$T/getent"
    echo '192.0.2.9 node-09.lab.test ip.lab.node-09' > "$T/dns"
    : > "$T/log/steps"
    : > "$T/log/calls"
    for mode in preview apply; do
        if [[ $mode == apply ]]; then run "${cmd[@]}" --apply --guide-config "$T/guide.conf"; else run "${cmd[@]}" --guide-config "$T/guide.conf"; fi
        [ "$status" -eq 0 ]
        [[ $output == *已移除* && $output != *--ip* && $output != *密碼* ]]
    done
    [[ $(steps) != *--yes* && $(calls) != *ops@* ]]
}

@test "查不到 IP 但 NAS 仍有這台的 DNS 或 DHCP 紀錄時不當成已移除" {
    touch "$T/no-network"
    : > "$T/getent"
    echo '192.0.2.9 node-09.lab.test ip.lab.node-09' > "$T/dns"
    printf 'host node-05 {\n  hardware ethernet 02:00:00:00:00:05;\n}\n' > "$T/dhcpd"
    run "${cmd[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *DHCP*--ip* && $output != *已移除* ]]
    : > "$T/dhcpd"
    echo '192.0.2.5 ip.lab.node-05' > "$T/dns"
    run "${cmd[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *DNS*--ip* && $output != *已移除* ]]
}

@test "預覽與移除結果最後列出保留不還原的 mdns、noise、time-sync" {
    run "${cmd[@]}"
    [ "$status" -eq 0 ]
    [[ ${output##*保留不還原} == *mdns*noise*time-sync* && ${output##*保留不還原} != *主機端* ]]
    run apply_remove
    [ "$status" -eq 2 ]
    [[ ${output##*移除結果} == *保留不還原*mdns*avahi*noise*time-sync*chrony* ]]
}

@test "api 模式在任何查詢前停止" {
    echo DHCP_MODE=api >> "$ADD_HOST_CONF"
    run "${cmd[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *DHCP_MODE=helper* && -z $(calls) ]]
}

@test "指定 IP 不可與查詢結果衝突或屬於另一台主機" {
    run "${cmd[@]}" --ip 192.0.2.6
    [ "$status" -eq 1 ]
    [[ $output == *--ip*不同* ]]
    : > "$T/getent"
    run "${cmd[@]}" --ip 192.0.2.5
    [ "$status" -eq 0 ]
    [[ $output == *192.0.2.5* ]]
    echo '192.0.2.5 node-06.lab.test ip.lab.node-06' > "$T/dns"
    run "${cmd[@]}" --ip 192.0.2.5
    [ "$status" -eq 1 ]
    [[ $output == *屬於別的名稱* ]]
}

@test "拒絕權限過寬或位在 repo 的密碼檔" {
    chmod 644 "$T/nas"
    run "${cmd[@]}" --nas-pw-file "$T/nas"
    [ "$status" -eq 1 ]
    [[ $output == *600* ]]
    cp "$T/sudo" "$R/password"
    run "${cmd[@]}" --sudo-pw-file "$R/password"
    [ "$status" -eq 1 ]
    [[ $output == *repo* ]]
}

@test "預檢拒絕基礎設施時直接停止" {
    run env REJECT=1 "${cmd[@]}" --apply
    [ "$status" -eq 1 ]
    [[ $output == *add-host*預檢失敗* && $(calls) != *ssh* && $(steps) != *--yes* ]]
}

@test "預覽會攔下登入者與 rootless 容器，主機名稱不符回傳 1" {
    echo 'visitor pts/1' >> "$T/who"
    echo 'worker containerd-shim -id batch' >> "$T/ps"
    run "${cmd[@]}"
    [ "$status" -eq 3 ]
    [[ $output == *visitor*worker* && $(calls) != *sudo* ]]
    echo node-06 > "$T/hostname"
    run "${cmd[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *hostname*node-06* && $(steps) != *--yes* ]]
}

@test "提供所有密碼仍不能略過終端機確認" {
    run /usr/bin/setsid -w "${cmd[@]}" --apply "${pw[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *沒有終端機* && $(steps) != *--yes* ]]
    run "${cmd[@]}" --apply --yes
    [ "$status" -eq 1 ]
    [[ $output == *不認得*--yes* ]]
}

@test "沒有監控模組且 NFS 已無該 IP 時不問 NAS 密碼" {
    rm "$R/monitor/zabbix/add-node.sh"
    : > "$T/exports"
    run "${tty[@]}" -- "${cmd[@]}" --apply --sudo-pw-file "$T/sudo"
    [ "$status" -eq 2 ]
    [[ $output == *已經沒有*NFS* && $output != *密碼* ]]
    [[ $(steps) != *nas-nfs-access* && $(steps) == *add-host.sh*--yes* ]]
}

@test "省略 --user 時以設定檔的 ADMIN_USER 登入並執行 sudo" {
    sed -i 's/^ADMIN_USER=.*/ADMIN_USER=ops/' "$T/onboard.conf"
    run "${tty[@]}" -- bash /repo/onboard/remove-host.sh node-05 --config "$T/onboard.conf" --apply "${pw[@]}"
    [ "$status" -eq 2 ]
    [[ $(calls) == *"ops@192.0.2.5 bash -s"*"ops@192.0.2.5 sudo -S"*"mktemp -d"* ]]
    [[ $(steps) == *"here --name node-05 --admin ops"* ]]
    cmp "$T/sudo" "$T/probe-stdin"
}

@test "ADMIN_USER 與待刪服務帳號同名時即使指定 --user 也停止" {
    for account in nas-gpu-exporter malcontent-webd malcontent-timer-ext-agent malcontent-timerd; do
        echo "ADMIN_USER=$account" > "$T/onboard.conf"
        run apply_remove
        [ "$status" -eq 1 ]
        [[ $output == *服務帳號* ]]
        [ ! -s "$T/log/steps" ]
    done
}

@test "主機移除保留 ADMIN_USER 的帳號、密碼與 authorized_keys" {
    touch "$T/run-here"
    echo ADMIN_USER=ops > "$T/onboard.conf"
    for tool in userdel usermod passwd groupdel; do stub "$tool"; done
    sed -e 's|^PREFIX=.*|PREFIX="$T/gpu"|' -e 's|^UNIT=.*|UNIT="$T/gpu.service"|' \
        /repo/monitor/client/remove-gpu-exporter.sh > "$R/monitor/client/remove-gpu-exporter.sh"
    export HOME="$T/home"
    mkdir -p "$HOME/.ssh"
    echo test-key > "$HOME/.ssh/authorized_keys"
    run "${tty[@]}" -- bash /repo/onboard/remove-host.sh node-05 --config "$T/onboard.conf" --apply "${pw[@]}"
    [ "$status" -eq 2 ]
    grep -qx 'userdel nas-gpu-exporter' "$T/log/calls"
    ! grep -E '^(userdel|usermod|passwd) .*ops' "$T/log/calls" || false
    [ "$(cat "$HOME/.ssh/authorized_keys")" = test-key ]
    [ -s "$T/log/modules" ]
}

@test "待移除的 LDAP sudo 規則涵蓋管理帳號時停止" {
    sed -i "s|/etc/sudoers.d/90-ldap-groups|$T/rules|g" "$R/onboard/remove-host.sh"
    stub id 'echo "ops staff"'
    echo '%staff ALL=(ALL:ALL) ALL' > "$T/rules"
    run bash "$R/onboard/remove-host.sh" here --name node-05 --admin ops
    [ "$status" -eq 3 ]
    [[ $output == *sudo* ]]
    [ ! -s "$T/log/modules" ]
}

@test "LDAP sudo 規則與管理帳號的群組大小寫不同時仍停止" {
    sed -i "s|/etc/sudoers.d/90-ldap-groups|$T/rules|g" "$R/onboard/remove-host.sh"
    stub id 'echo "ops staff"'
    echo '%Staff ALL=(ALL:ALL) ALL' > "$T/rules"
    run bash "$R/onboard/remove-host.sh" here --name node-05 --admin ops
    [ "$status" -eq 3 ]
    [[ $output == *sudo* ]]
    [ ! -s "$T/log/modules" ]
}

@test "指定 --user 與 ADMIN_USER 不同時仍保護 ADMIN_USER 的 sudo 群組" {
    touch "$T/run-here"
    sed -i "s|/etc/sudoers.d/90-ldap-groups|$T/rules|g" "$R/onboard/remove-host.sh"
    stub getent 'if [[ $1 == -s ]]; then [[ $4 == ops || $4 == shared ]]; else cat "$T/getent"; fi'
    stub id 'if [[ $2 == shared ]]; then echo "shared staff"; else echo ops; fi'
    echo '%staff ALL=(ALL:ALL) ALL' > "$T/rules"
    run apply_remove
    [ "$status" -eq 3 ]
    [[ $output == *sudo*權限* && $(steps) != *--yes* ]]
    [ ! -s "$T/log/modules" ]
}

@test "缺少 --user 和 ADMIN_USER 時在查詢前停止" {
    : > "$T/onboard.conf"
    run bash /repo/onboard/remove-host.sh node-05 --config "$T/onboard.conf"
    [ "$status" -eq 1 ]
    [[ $output == *"--user"*ADMIN_USER* ]]
    [ ! -s "$T/log/steps" ]
}

@test "who 空白仍攔下其他使用者的程序" {
    : > "$T/who"
    printf '1001 visitor\n65534 nobody\n0 root\n' >> "$T/processes"
    for mode in preview here; do
        if [[ $mode == preview ]]; then run "${cmd[@]}"; else run "${here[@]}"; fi
        [ "$status" -eq 3 ]
        [[ $output == *visitor* && $output != *nobody* ]]
        [ ! -s "$T/log/modules" ]
    done
}

@test "預覽與 here 都攔下 loginctl 的其他工作階段" {
    echo '2 1000000 visitor - -' >> "$T/loginctl"
    for mode in preview here; do
        if [[ $mode == preview ]]; then run "${cmd[@]}"; else run "${here[@]}"; fi
        [ "$status" -eq 3 ]
        [[ $output == *visitor* ]]
        [ ! -s "$T/log/modules" ]
        [[ $(calls) == *"loginctl show-session 2 -p Class --value"* ]]
    done
}

@test "全部完成後移除狀態檔，同名同 IP 再移除會重新登入" {
    guide_conf
    run apply_remove --guide-config "$T/guide.conf"
    [ "$status" -eq 0 ]
    [ ! -e "$XDG_STATE_HOME/remove-host/node-05" ]
    : > "$T/log/steps"
    run apply_remove --guide-config "$T/guide.conf"
    [ "$status" -eq 0 ]
    [[ $(steps) == *"here sudo"* ]]
}

@test "還有未涵蓋項目時保留狀態檔，重跑不當成已移除，補上發佈腳本後會發佈" {
    guide_conf
    echo 'node-05 ip.lab.node-05' > "$T/hosts"
    mv "$R/onboard/publish-guides.sh" "$T/publish-guides.sh"
    run apply_remove --guide-config "$T/guide.conf"
    [ "$status" -eq 2 ]
    [ "$(cat "$XDG_STATE_HOME/remove-host/node-05")" = "192.0.2.5 done net publish" ]
    touch "$T/no-network"
    : > "$T/getent"
    echo '192.0.2.9 node-09.lab.test ip.lab.node-09' > "$T/dns"
    run "${cmd[@]}" --guide-config "$T/guide.conf"
    [ "$status" -eq 0 ]
    [[ $output != *已移除* && $output == *未涵蓋*重建與發佈* ]]
    mv "$T/publish-guides.sh" "$R/onboard/publish-guides.sh"
    : > "$T/log/steps"
    run apply_remove --guide-config "$T/guide.conf"
    [ "$status" -eq 0 ]
    [[ $(steps) == *"publish-guides.sh --config $T/guide.conf"* ]]
    [ ! -e "$XDG_STATE_HOME/remove-host/node-05" ]
}

@test "已移除時一併拿掉管理電腦 known_hosts 裡這台名稱的殘留金鑰" {
    mkdir -p "$T/home/.ssh"
    key="$(ssh-keygen -q -t ed25519 -N '' -f "$T/hk" <<< y >/dev/null; cut -d' ' -f1,2 "$T/hk.pub")"
    printf 'ip.lab.node-05 %s\nip.lab.node-06 %s\n' "$key" "$key" > "$T/home/.ssh/known_hosts"
    ssh-keygen -H -f "$T/home/.ssh/known_hosts" >/dev/null 2>&1
    printf 'ip.lab.node-05,ip.lab.node-07 %s\n' "$key" >> "$T/home/.ssh/known_hosts"
    cp "$T/home/.ssh/known_hosts" "$T/original"
    touch "$T/no-network"
    : > "$T/getent"
    echo '192.0.2.9 node-09.lab.test ip.lab.node-09' > "$T/dns"
    guide_conf
    HOME="$T/home" run "${cmd[@]}" --guide-config "$T/guide.conf"
    [ "$status" -eq 0 ]
    cmp "$T/home/.ssh/known_hosts" "$T/original"
    HOME="$T/home" run "${cmd[@]}" --apply --guide-config "$T/guide.conf"
    [ "$status" -eq 0 ]
    [[ $output == *known_hosts*已移除* ]]
    ! ssh-keygen -F ip.lab.node-05 -f "$T/home/.ssh/known_hosts" >/dev/null || false
    ssh-keygen -F ip.lab.node-06 -f "$T/home/.ssh/known_hosts" >/dev/null
    grep -qx "ip.lab.node-07 $key" "$T/home/.ssh/known_hosts"
    cmp "$T/home/.ssh/known_hosts.old" "$T/original"
}

@test "沒有連線說明設定檔或缺少 add-node 時，已移除仍回 2" {
    touch "$T/no-network"
    : > "$T/getent"
    echo '192.0.2.9 node-09.lab.test ip.lab.node-09' > "$T/dns"
    run "${cmd[@]}"
    [ "$status" -eq 2 ]
    [[ $output == *已移除*未涵蓋*連線說明* ]]
    guide_conf
    rm "$R/monitor/zabbix/add-node.sh"
    run "${cmd[@]}" --guide-config "$T/guide.conf"
    [ "$status" -eq 2 ]
    [[ $output == *已移除*未涵蓋*Zabbix* ]]
    mkdir -p "$T/home/.ssh"
    key="$(ssh-keygen -q -t ed25519 -N '' -f "$T/hk" <<< y >/dev/null; cut -d' ' -f1,2 "$T/hk.pub")"
    printf 'ip.lab.node-05 %s\n' "$key" > "$T/home/.ssh/known_hosts"
    cp "$T/home/.ssh/known_hosts" "$T/original"
    HOME="$T/home" run "${cmd[@]}" --apply --guide-config "$T/guide.conf"
    [ "$status" -eq 2 ]
    cmp "$T/home/.ssh/known_hosts" "$T/original"
    [[ $output == *"ssh-keygen -R ip.lab.node-05"* ]]
}

@test "狀態檔存在但內容不對時停止，不當成已移除" {
    touch "$T/no-network"
    : > "$T/getent"
    echo '192.0.2.9 node-09.lab.test ip.lab.node-09' > "$T/dns"
    guide_conf
    mkdir -p "$XDG_STATE_HOME/remove-host"
    for content in '' '192.0.2.5 maybe' '192.0.2.5 done extra' $'192.0.2.5 done\n192.0.2.5 pending net publish'; do
        printf '%s\n' "$content" > "$XDG_STATE_HOME/remove-host/node-05"
        chmod 600 "$XDG_STATE_HOME/remove-host/node-05"
        run "${cmd[@]}" --guide-config "$T/guide.conf"
        [ "$status" -eq 1 ]
        [[ $output == *狀態檔* && $output != *已移除* ]]
    done
}

@test "還有未涵蓋項目時保留 known_hosts 金鑰，之後在線續跑才登得進去" {
    mkdir -p "$T/home/.ssh"
    key="$(ssh-keygen -q -t ed25519 -N '' -f "$T/hk" <<< y >/dev/null; cut -d' ' -f1,2 "$T/hk.pub")"
    printf 'ip.lab.node-05 %s\n' "$key" > "$T/home/.ssh/known_hosts"
    cp "$T/home/.ssh/known_hosts" "$T/original"
    HOME="$T/home" run apply_remove
    [ "$status" -eq 2 ]
    cmp "$T/home/.ssh/known_hosts" "$T/original"
    [[ $output == *known_hosts*續跑* ]]
}

@test "清單原本就沒有這台時，只因其他項目未涵蓋而續跑不會要求發佈" {
    guide_conf
    mv "$R/onboard/publish-guides.sh" "$T/publish-guides.sh"
    mv "$R/monitor/zabbix/add-node.sh" "$T/add-node.sh"
    run apply_remove --guide-config "$T/guide.conf"
    [ "$status" -eq 2 ]
    mv "$T/add-node.sh" "$R/monitor/zabbix/add-node.sh"
    touch "$T/no-network"
    : > "$T/getent"
    echo '192.0.2.9 node-09.lab.test ip.lab.node-09' > "$T/dns"
    : > "$T/log/steps"
    run apply_remove --guide-config "$T/guide.conf"
    [ "$status" -eq 0 ]
    [[ $output != *重建與發佈* && $(steps) == *add-node.sh* ]]
    [ ! -e "$XDG_STATE_HOME/remove-host/node-05" ]
}

@test "上次已拿掉網路設定卻又出現同名紀錄時停止，不沿用舊的完成狀態" {
    run apply_remove
    [ "$status" -eq 2 ]
    [ "$(cat "$XDG_STATE_HOME/remove-host/node-05")" = "192.0.2.5 done net" ]
    : > "$T/log/steps"
    : > "$T/log/modules"
    run apply_remove
    [ "$status" -eq 1 ]
    [[ $output == *狀態檔*重新上線* ]]
    [[ $(steps) != *"here "* && $(steps) != *add-node* ]]
    [ ! -s "$T/log/modules" ]
}

@test "getent 查不到時使用 add-host 的 IP" {
    : > "$T/getent"
    run "${cmd[@]}"
    [ "$status" -eq 0 ]
    [[ $(calls) == *"ops@192.0.2.5 bash -s"* ]]
}

@test "add-host 的 IP 與 getent、狀態檔或指定值衝突就停" {
    mkdir -p "$XDG_STATE_HOME/remove-host"
    (umask 077; echo '192.0.2.6 done' > "$XDG_STATE_HOME/remove-host/node-05")
    run "${cmd[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *狀態檔*不同* ]]
    rm "$XDG_STATE_HOME/remove-host/node-05"
    echo '192.0.2.6 node-05' > "$T/getent"
    run "${cmd[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *getent*不同* ]]
    : > "$T/getent"
    run "${cmd[@]}" --ip 192.0.2.6
    [ "$status" -eq 1 ]
    [[ $output == *--ip*不同* && $(calls) != *ops@* ]]
}

@test "NFS 網段涵蓋目標 IP 時預檢停止" {
    echo '/share/data/work 192.0.2.0/29(rw)' > "$T/exports"
    run "${cmd[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *"網段仍允許這個 IP，要先決定怎麼處理"* ]]
    echo '/share/data/work 192.0.2.8/29(rw)' > "$T/exports"
    run "${cmd[@]}"
    [ "$status" -eq 0 ]
}

@test "NAS_SSH 含 @ 在查詢前停止" {
    echo NAS_SSH=owner@store >> "$ADD_HOST_CONF"
    run "${cmd[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *NAS_SSH*nas-nfs-access.sh*@* ]]
    [ ! -s "$T/log/steps" ]
}

@test "離線預檢缺少 nc 和 timeout 就停止" {
    mkdir "$T/path"
    for tool in bash dirname readlink awk cat basename python3; do
        ln -s "$(command -v "$tool")" "$T/path/$tool"
    done
    for tool in ssh getent; do ln -s "$T/bin/$tool" "$T/path/$tool"; done
    run env PATH="$T/path" "${cmd[@]}" --offline
    [ "$status" -eq 1 ]
    [[ $output == *nc*timeout* ]]
}

@test "here 沒有 Docker socket 略過檢查，有 socket 才攔下查詢失敗" {
    [[ ! -e /var/run/docker.sock ]] || skip "已有 Docker socket"
    stub docker 'exit 1'
    run "${here[@]}"
    [ "$status" -eq 0 ]
    [[ $(calls) != *"docker ps"* ]]
    make_socket
    run "${here[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *無法檢查系統* ]]
}

@test "here 拒絕只存在於 LDAP 的管理帳號" {
    touch "$T/ldap-only"
    run "${here[@]}"
    [ "$status" -eq 3 ]
    [[ $output == *ops*本機帳號* ]]
    [ ! -s "$T/log/modules" ]
}

@test "離線續跑認得上次已完成的主機端" {
    export FAIL=add-node.sh
    run apply_remove
    [ "$status" -eq 1 ]
    unset FAIL
    touch "$T/down"
    guide_conf
    run apply_remove --offline --guide-config "$T/guide.conf"
    [ "$status" -eq 0 ]
    [[ $output == *移除結果*完成（上次已處理）* && $output != *沒有清到* ]]
    [ ! -e "$XDG_STATE_HOME/remove-host/node-05" ]
}

@test "有監控模組且連線說明原本沒有這台時回 0" {
    guide_conf
    run apply_remove --guide-config "$T/guide.conf"
    [ "$status" -eq 0 ]
    [[ $output != *未涵蓋* && $output != *"ssh-guide.sh publish"* ]]
    [ ! -e "$XDG_STATE_HOME/remove-host/node-05" ]
}

@test "連線說明與 HOSTS_LIST 指向同一檔案時停止" {
    guide_conf
    ln -s "$T/hosts" "$T/network-list"
    echo "HOSTS_LIST=$T/network-list" >> "$ADD_HOST_CONF"
    run "${cmd[@]}" --guide-config "$T/guide.conf"
    [ "$status" -eq 1 ]
    [[ $output == *HOSTS_LIST* ]]
    [ ! -s "$T/log/steps" ]
}

@test "確認與密碼提示只寫到終端機" {
    run "${tty[@]}" 'NAS 帳號' 'owner\n' 'NAS 密碼' 'nas-test\n' 'sudo 密碼' 'sudo-test\n' -- bash -c 'exec "$@" 2> >(tee "$T/stderr")' _ "${cmd[@]}" --apply
    [ "$status" -eq 2 ]
    [ ! -s "$T/stderr" ]
}

@test "NAS 模組若仍可開啟控制終端機就失敗" {
    touch "$T/no-setsid"
    guide_conf
    run apply_remove --guide-config "$T/guide.conf"
    [ "$status" -eq 1 ]
    [[ $output == *"add-node.sh 失敗"* ]]
    rm "$T/no-setsid"
    run apply_remove --guide-config "$T/guide.conf"
    [ "$status" -eq 0 ]
    [ ! -e "$XDG_STATE_HOME/remove-host/node-05" ]
}

@test "保留清單區分人用帳號與模組建立的系統帳號" {
    run "${cmd[@]}"
    [ "$status" -eq 0 ]
    [[ $output == *人用的本機帳號*nas-gpu-exporter*malcontent* && $output != *所有本機帳號* ]]
}

check_both() {
    local mode
    for mode in preview here; do
        if [[ $mode == preview ]]; then run "${cmd[@]}"; else run "${here[@]}"; fi
        [ "$status" -eq "$1" ] || return 1
        [[ $output == *"${2:-}"* ]] || return 1
    done
}

linger() {
    cat > "$T/processes" <<'PS'
1000000 visitor user@1000000.service init.scope systemd
1000000 visitor user@1000000.service init.scope (sd-pam)
1000000 visitor user@1000000.service docker.service rootlesskit
1000000 visitor user@1000000.service docker.service dockerd
1000000 visitor user@1000000.service docker.service containerd
PS
}

done_state() {
    mkdir -p "$XDG_STATE_HOME/remove-host"
    (umask 077; echo "${1:-192.0.2.5} done" > "$XDG_STATE_HOME/remove-host/node-05")
}

@test "預覽與 here 放行只有 linger 的使用者管理程序與 Docker 服務" {
    linger
    check_both 0
}

@test "預覽與 here 仍攔下 linger 下的 rootless shim" {
    linger
    echo 'visitor /usr/bin/containerd-shim-runc-v2 -namespace moby -id batch' > "$T/ps"
    check_both 3 batch
    [[ $output != *仍有程序的帳號* ]]
    [ ! -s "$T/log/modules" ]
}

@test "預覽與 here 放行登入畫面、動態帳號與 manager 工作階段" {
    for uid in 60578 60705 61184 65519; do
        echo "$uid gdm session-8.scope - greeter" >> "$T/processes"
        echo "$uid $uid gdm - -" >> "$T/loginctl"
    done
    printf '2 999 system - -\n3 1001 greeter - -\n4 1002 manager - -\n5 1003 early - -\n' >> "$T/loginctl"
    echo greeter > "$T/class-3"
    echo manager > "$T/class-4"
    echo manager-early > "$T/class-5"
    check_both 0
}

@test "預覽與 here 放行 linger 下的 dbus、pipewire 等桌面背景服務" {
    linger
    printf '1000000 visitor user@1000000.service %s\n' 'dbus.service dbus-daemon' 'pipewire.service pipewire' \
        'wireplumber.service wireplumber' 'xdg-permission-store.service xdg-permission-' >> "$T/processes"
    check_both 0
}

@test "預覽與 here 攔下 linger 下自訂的使用者服務，包括借用桌面服務字首的名稱" {
    for unit in job.service xdg-training.service gvfs-job.service; do
        linger
        echo "1000000 visitor user@1000000.service $unit worker" >> "$T/processes"
        check_both 3 "loginctl terminate-user visitor"
    done
}

@test "預覽與 here 攔下 app scope 並提示結束帳號程序" {
    linger
    echo '1000000 visitor user@1000000.service app-editor.scope editor' >> "$T/processes"
    check_both 3 "loginctl terminate-user visitor"
}

@test "預覽與 here 攔下 session scope 的 tmux、nohup 與 UID 不符的服務" {
    linger
    for unit in 'session-2.scope - tmux' 'session-3.scope - nohup' 'user@1000002.service docker.service dockerd'; do
        echo "1000001 worker $unit" >> "$T/processes"
        check_both 3 worker
        [[ $output != *visitor* ]]
        [ ! -s "$T/log/modules" ]
        linger
    done
}

@test "預覽與 here 列出並攔下所有非 moby 的 root shim" {
    make_socket
    printf 'root containerd-shim -namespace k8s.io -id k3s\nroot /usr/bin/containerd-shim-runc-v2 -id unknown\nroot containerd-shim -namespace moby2 -id other\n' > "$T/ps"
    check_both 3 k3s
    [[ $output == *unknown*other* ]]
    [ ! -s "$T/log/modules" ]
}

@test "moby shim 缺少 socket 時攔下，有 socket 時由 here 查 Docker" {
    [[ ! -e /var/run/docker.sock ]] || skip "已有 Docker socket"
    echo 'root /usr/bin/containerd-shim-runc-v2 -namespace moby -id job' > "$T/ps"
    check_both 3 job
    [ ! -s "$T/log/modules" ]
    make_socket
    check_both 0
    echo training >> "$T/docker"
    run "${here[@]}"
    [ "$status" -eq 3 ]
    [[ $output == *training* ]]
}

@test "目標 DNS 仍在但 DHCP 已配給別台時停止" {
    printf 'host 192.0.2.5 {\n fixed-address 192.0.2.5;\n #dev_name "node-06";\n}\n' > "$T/dhcpd"
    run apply_remove
    [ "$status" -eq 1 ]
    [[ $output == *DHCP*192.0.2.5* && $(calls) != *ops@* && $(steps) != *--yes* ]]
}

@test "目標 DHCP 仍在但同 IP 的 DNS 行有別台名稱時停止" {
    echo 'host node-05 { fixed-address 192.0.2.5; }' > "$T/dhcpd"
    echo '192.0.2.5 node-05.lab.test ip.lab.node-05 node-06.lab.test' > "$T/dns"
    run apply_remove
    [ "$status" -eq 1 ]
    [[ $output == *DNS*屬於別的名稱* && $(calls) != *ops@* && $(steps) != *--yes* ]]
}

@test "DNS 與 DHCP 都屬於目標時放行 dev_name 或 host 名稱" {
    for source in dev_name host; do
        if [[ $source == dev_name ]]; then
            printf 'host 192.0.2.5 {\n #dev_name "node-05";\n fixed-address 192.0.2.5;\n}\n' > "$T/dhcpd"
        else
            touch "$T/no-network"
            echo 'host node-05 { fixed-address 192.0.2.5; }' > "$T/dhcpd"
        fi
        run "${cmd[@]}"
        [ "$status" -eq 0 ]
        [[ $(calls) == *"cat /etc/lab.hosts"*"cat /etc/dhcp/dhcpd_eth0.conf"*ops@* ]]
    done
}

@test "add-host 沒有 IP 時也查核 getent 對應的 NAS DNS 名稱" {
    touch "$T/no-network"
    echo '192.0.2.5 ip.lab.node-06' > "$T/dns"
    run "${cmd[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *屬於別的名稱* && $(calls) != *ops@* ]]
}

@test "add-host 沒有 IP 時逐一檢查 getent、狀態檔與指定 IP 的 DHCP 保留" {
    touch "$T/no-network"
    printf 'host other {\n fixed-address 192.0.2.5;\n}\n' > "$T/dhcpd"
    for source in getent argument state; do
        extra=()
        case $source in
            argument) : > "$T/getent"; extra=(--ip 192.0.2.5) ;;
            state) done_state; echo DHCPD_CONF=/custom/dhcpd.conf >> "$ADD_HOST_CONF" ;;
        esac
        run "${cmd[@]}" "${extra[@]}"
        [ "$status" -eq 1 ]
        [[ $output == *DHCP*192.0.2.5* && $(calls) != *ops@* ]]
    done
    [[ $(calls) == *"cat /etc/dhcp/dhcpd_eth0.conf"*"cat /custom/dhcpd.conf"* ]]
    echo 'host other { fixed-address 192.0.2.50; } # fixed-address 192.0.2.5;' > "$T/dhcpd"
    run "${cmd[@]}"
    [ "$status" -eq 0 ]
}

@test "add-host 沒有 IP 時任兩個來源衝突都停止" {
    touch "$T/no-network"
    done_state 192.0.2.6
    run "${cmd[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *狀態檔*不同* ]]
    : > "$T/getent"
    run "${cmd[@]}" --ip 192.0.2.5
    [ "$status" -eq 1 ]
    [[ $output == *狀態檔*不同* ]]
    rm "$XDG_STATE_HOME/remove-host/node-05"
    cp "$T/dns" "$T/getent"
    run "${cmd[@]}" --ip 192.0.2.6
    [ "$status" -eq 1 ]
    [[ $output == *--ip*不同* && $(calls) != *ops@* ]]
}

@test "NFS 只剩這個 IP 時預檢停止，不呼叫主機端與 add-node" {
    echo '/share/data/only 192.0.2.5(rw)' >> "$T/exports"
    run apply_remove
    [ "$status" -eq 1 ]
    [[ $output == *only*名單會變空* && $(calls) != *ops@* ]]
    [[ $(steps) != *add-node* && $(steps) != *--yes* ]]
    [ ! -e "$XDG_STATE_HOME" ]
}

@test "done 續跑攔下有 socket 的 moby 工作容器，NAS 不動" {
    done_state
    make_socket
    echo 'root containerd-shim -namespace moby -id job' > "$T/ps"
    echo training >> "$T/docker"
    run apply_remove
    [ "$status" -eq 3 ]
    [[ $output == *training* && $(calls) == *"docker ps"* ]]
    [[ $(steps) != *--yes* && -f $XDG_STATE_HOME/remove-host/node-05 ]]
    [ ! -s "$T/log/modules" ]
    cmp "$T/sudo" "$T/stdin"
}

@test "done 續跑再問 sudo 密碼，唯讀檢查通過後直接清 NAS" {
    done_state
    make_socket
    run "${tty[@]}" 'sudo 密碼' 'sudo-test\n' -- "${cmd[@]}" --apply --nas-pw-file "$T/nas"
    [ "$status" -eq 2 ]
    grep -qx onboard/remove-host.sh "$T/tar"
    cmp "$T/sudo" "$T/stdin"
    [[ $(calls) == *"docker ps"* ]]
    [ ! -s "$T/log/modules" ]
    [[ $(steps) == *"here --check-only"*add-node.sh*nas-nfs-access.sh*add-host.sh*--yes* ]]
}

@test "done 續跑遇到登入者回 3，NAS 不動" {
    done_state
    echo 'visitor pts/1' >> "$T/who"
    run apply_remove
    [ "$status" -eq 3 ]
    [[ $output == *visitor* && $(calls) != *sudo* && $(steps) != *--yes* ]]
    [ -f "$XDG_STATE_HOME/remove-host/node-05" ]
}

@test "done 續跑仍核對 hostname、容器與離線狀態" {
    done_state
    echo node-06 > "$T/hostname"
    run "${cmd[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *hostname* ]]
    echo node-05 > "$T/hostname"
    echo 'visitor containerd-shim -id batch' > "$T/ps"
    run "${cmd[@]}"
    [ "$status" -eq 3 ]
    touch "$T/down"
    run "${cmd[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *--offline* ]]
}

@test "所有主機 SSH 固定已確認的 IP 與 HostKeyAlias，保留名稱規則" {
    echo 'hostname 192.0.2.99' > "$T/alias"
    run apply_remove
    [ "$status" -eq 2 ]
    mapfile -t connections < <(grep ' ops@' "$T/log/calls")
    [ "${#connections[@]}" -eq 6 ]
    for line in "${connections[@]}"; do
        [[ $line == *"-o HostName=192.0.2.5 -o HostKeyAlias=ip.lab.node-05 "*"ops@node-05 "* ]]
    done
    rm "$T/alias" "$XDG_STATE_HOME/remove-host/node-05"
    run "${cmd[@]}"
    [ "$status" -eq 0 ]
    [[ $(calls) == *"-o HostName=192.0.2.5 -o HostKeyAlias=ip.lab.node-05 "*"ops@192.0.2.5 bash -s"* ]]
}

@test "狀態檔 IP 不符時列出路徑並提示確認後刪除" {
    done_state 192.0.2.6
    run "${cmd[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *"$XDG_STATE_HOME/remove-host/node-05"*確認*刪除* ]]
    [ -f "$XDG_STATE_HOME/remove-host/node-05" ]
}

@test "使用說明以名稱占位並說明 linger、登入畫面與移除限制" {
    run "${cmd[@]}" --help
    [ "$status" -eq 0 ]
    [[ $output == *"<名稱> [--user NAME]"*linger*登入畫面*工作階段*容器*NFS*"root:docker 660"*ADMIN_USER* ]]
}

@test "完成後拿掉管理電腦 known_hosts 裡這台的舊金鑰，其他行保留" {
    mkdir -p "$T/home/.ssh"
    key="$(ssh-keygen -q -t ed25519 -N '' -f "$T/hk" <<< y >/dev/null; cut -d' ' -f1,2 "$T/hk.pub")"
    printf 'ip.lab.node-05 %s\n192.0.2.5 %s\nip.lab.node-06 %s\n' "$key" "$key" "$key" > "$T/home/.ssh/known_hosts"
    guide_conf
    HOME="$T/home" run apply_remove --guide-config "$T/guide.conf"
    [ "$status" -eq 0 ]
    [ -z "$(grep -E '^(ip\.lab\.node-05|192\.0\.2\.5) ' "$T/home/.ssh/known_hosts")" ]
    grep -q '^ip.lab.node-06 ' "$T/home/.ssh/known_hosts"
    [[ $output == *"known_hosts"* ]]
}

@test "known_hosts 共用一行時只拿掉這台的名稱，雜湊紀錄逐筆比對，備份保留原檔" {
    mkdir -p "$T/home/.ssh"
    key="$(ssh-keygen -q -t ed25519 -N '' -f "$T/hk" <<< y >/dev/null; cut -d' ' -f1,2 "$T/hk.pub")"
    printf 'ip.lab.node-05 %s\nip.lab.node-06 %s\n' "$key" "$key" > "$T/hashed"
    ssh-keygen -H -f "$T/hashed" >/dev/null 2>&1
    known="$T/home/.ssh/known_hosts"
    { printf '  ip.lab.node-05,ip.lab.node-06 %s\n\t192.0.2.5,192.0.2.6 %s\n' "$key" "$key"; cat "$T/hashed"; } > "$known"
    cp "$known" "$T/original"
    guide_conf
    HOME="$T/home" run apply_remove --guide-config "$T/guide.conf"
    [ "$status" -eq 0 ]
    grep -qx "  ip.lab.node-06 $key" "$known"
    grep -qx $'\t'"192.0.2.6 $key" "$known"
    [ "$(grep -c '^|1|' "$known")" -eq 1 ]
    ssh-keygen -F ip.lab.node-06 -f "$known" | grep -q '^|1|'
    ssh-keygen -F 192.0.2.6 -f "$known" >/dev/null
    ! ssh-keygen -F ip.lab.node-05 -f "$known" >/dev/null || false
    ! ssh-keygen -F 192.0.2.5 -f "$known" >/dev/null || false
    cmp "$known.old" "$T/original"
}

@test "離線移除主機端尚未完成時保留 known_hosts 讓之後續跑" {
    mkdir -p "$T/home/.ssh"
    key="$(ssh-keygen -q -t ed25519 -N '' -f "$T/hk" <<< y >/dev/null; cut -d' ' -f1,2 "$T/hk.pub")"
    printf 'ip.lab.node-05 %s\n192.0.2.5 %s\n' "$key" "$key" > "$T/home/.ssh/known_hosts"
    cp "$T/home/.ssh/known_hosts" "$T/original"
    touch "$T/down"
    HOME="$T/home" run apply_remove --offline
    [ "$status" -eq 2 ]
    cmp "$T/home/.ssh/known_hosts" "$T/original"
    [[ $output == *known_hosts*續跑* ]]
}

@test "修改 NAS 前重新核對 IP 歸屬，期間被配給別台就不動 NAS" {
    sed -i '2i if [[ $* == *--dry-run* && -f $T/dns-after ]] \&\& grep -q -- --dry-run "$T/log/steps"; then cp "$T/dns-after" "$T/dns"; fi' "$R/network/add-host.sh"
    echo '192.0.2.5 node-06.lab.test ip.lab.node-06' > "$T/dns-after"
    run apply_remove
    [ "$status" -eq 1 ]
    [[ $output == *"NAS DNS 屬於別的名稱"* ]]
    [[ $(steps) != *add-node.sh* && $(steps) != *nas-nfs-access.sh* && $(steps) != *"node-05 --config $ADD_HOST_CONF --yes"* ]]
}

@test "連線說明清單更新失敗時保留 known_hosts，之後仍能續跑" {
    mkdir -p "$T/home/.ssh"
    key="$(ssh-keygen -q -t ed25519 -N '' -f "$T/hk" <<< y >/dev/null; cut -d' ' -f1,2 "$T/hk.pub")"
    printf 'ip.lab.node-05 %s\n' "$key" > "$T/home/.ssh/known_hosts"
    cp "$T/home/.ssh/known_hosts" "$T/original"
    guide_conf
    echo 'node-05 x' > "$T/hosts"
    touch "$T/hosts.bak-remove-host-fixed"
    stub date 'echo fixed'
    HOME="$T/home" run apply_remove --guide-config "$T/guide.conf"
    [ "$status" -eq 1 ]
    cmp "$T/home/.ssh/known_hosts" "$T/original"
}

@test "ADMIN_USER 可用 ssh-agent 並保留指定金鑰" {
    run "${cmd[@]}"
    [ "$status" -eq 0 ]
    probe=$(grep ' bash -s$' "$T/log/calls")
    [[ $probe == *"-o IdentitiesOnly=yes"* && $probe == *"-i $HOME/identity "* ]]
    sed -i "s/^ADMIN_USER=.*/ADMIN_USER=${cmd[4]}/" "$T/onboard.conf"
    for identity in yes no; do
        : > "$T/log/calls"
        run "${cmd[@]}"
        [ "$status" -eq 0 ]
        probe=$(grep ' bash -s$' "$T/log/calls")
        [[ $probe == *"-o IdentitiesOnly=no"* && $probe != *IdentitiesOnly=yes* ]]
        if [[ $identity == yes ]]; then
            [[ $probe == *"-i $HOME/identity "* ]]
            sed -i '/^SSH_IDENTITY=/d' "$T/onboard.conf"
        else
            [[ $probe != *" -i "* ]]
        fi
    done
}

protected_accounts() {
    admin=${here[-1]}
    protect=$(sed -n 's/^ADMIN_USER=//p' "$T/onboard.conf")
    here[1]="$R/onboard/remove-host.sh"
    here+=(--protect "$protect")
    stub getent '[[ $* == "-s files passwd "* || $1 == passwd ]]'
    stub id 'if [[ ${!#} == "${member:-}" ]]; then echo "${!#} nas-gpu-exporter"; else echo "${!#}"; fi'
    sed -i "s|/etc/rootless-docker|$T/rootless-docker|g" "${here[1]}"
    mkdir "$T/rootless-docker"
}

@test "here 與 --check-only 攔下受保護的 GPU 群組成員" {
    protected_accounts
    for member in "$admin" "$protect"; do
        export member
        for mode in --check-only ''; do
            run "${here[@]}" ${mode:+"$mode"}
            [ "$status" -eq 3 ]
            [ ! -s "$T/log/modules" ]
            [[ $output == *nas-gpu-exporter* ]]
            if [[ $member == "$admin" ]]; then
                [[ $output =~ 登入|管理|--admin ]]
            else
                [[ $output =~ 保護|備援|ADMIN_USER|--protect ]]
            fi
        done
    done
}

@test "here 與 --check-only 攔下受保護的自動 linger 帳號" {
    protected_accounts
    for account in "$admin" "$protect"; do
        echo "$account" > "$T/rootless-docker/auto-linger"
        for mode in --check-only ''; do
            run "${here[@]}" ${mode:+"$mode"}
            [ "$status" -eq 3 ]
            [ ! -s "$T/log/modules" ]
            [ "$(cat "$T/rootless-docker/auto-linger")" = "$account" ]
            [[ $output == *linger* && $output =~ 先.*(移|刪|拿掉|處理|停用|關閉) ]]
        done
    done
}

@test "主機端擋下時只有管理端印一次續跑提示" {
    touch "$T/ldap-only" "$T/run-here"
    hint='修好後再跑一次同一個指令會接著做'
    run apply_remove
    [ "$status" -eq 3 ]
    [[ $(steps) == *"here sudo"* ]]
    [ "$(grep -Fo "$hint" <<< "$output" | wc -l)" -eq 1 ]
    run "${here[@]}"
    [ "$status" -eq 3 ]
    [[ $output != *"$hint"* ]]
}

@test "查不到 IP 顯示已移除時說明未核對 NFS 允許名單與 Zabbix" {
    touch "$T/no-network"
    : > "$T/getent"
    : > "$T/dns"
    guide_conf
    for mode in '' --apply; do
        run "${cmd[@]}" --guide-config "$T/guide.conf" ${mode:+"$mode"}
        [ "$status" -eq 0 ]
        [[ $output == *已移除* ]]
        warning=$(grep 'NFS.*Zabbix' <<< "$output")
        [[ $warning =~ (未|沒有|無法|沒能).*核對 && $warning == *允許名單* ]]
    done
}

@test "保留 known_hosts 時提示同名重裝後先移除別名金鑰" {
    alias_name=$(awk '{print $3}' "$T/getent")
    mkdir -p "$T/home/.ssh"
    known="$T/home/.ssh/known_hosts"
    ssh-keygen -q -t ed25519 -N '' -f "$T/hk"
    printf '%s %s\n' "$alias_name" "$(cat "$T/hk.pub")" > "$known"
    cp "$known" "$T/original"
    HOME="$T/home" run apply_remove
    [ "$status" -eq 2 ]
    cmp "$known" "$T/original"
    [[ $output == *重裝* && $output == *同名* && $output == *"ssh-keygen -R $alias_name"* ]]
}

@test "非本機帳號預覽成功並提示 --apply 會停下及改用本機管理帳號" {
    touch "$T/ldap-only"
    run "${cmd[@]}"
    [ "$status" -eq 0 ]
    [[ $(calls) == *"getent -s files passwd ${cmd[4]}"* ]]
    grep -E -- '--apply.*停.*本機管理帳號' <<< "$output"
}

@test "NFS 用共用資料夾的名稱，不用改名前的底層目錄名稱" {
    cat > "$T/exports" <<'EXPORTS'
"/share/VOL1/homes" 192.0.2.50(rw) 192.0.2.5(ro)
"/share/NFSv=4/homes" 192.0.2.50(rw) 192.0.2.5(ro)
"/share/VOL2/oldname" 192.0.2.50(rw) 192.0.2.5(rw)
"/share/NFSv=4/newname" 192.0.2.50(rw) 192.0.2.5(rw)
EXPORTS
    printf 'homes VOL1/homes\nnewname VOL2/oldname\n' > "$T/share-links"
    run apply_remove
    [ "$status" -eq 2 ]
    [[ $(steps) == *"nas-nfs-access.sh remove "*"--share homes,newname "* ]]
}

@test "NFS 匯出路徑對不到共用資料夾名稱時在預檢停止" {
    echo '"/share/VOL2/homes" 192.0.2.50(rw) 192.0.2.5(rw)' > "$T/exports"
    for links in 'homes VOL1/homes' ''; do
        echo "$links" > "$T/share-links"
        run apply_remove
        [ "$status" -eq 1 ]
        [[ $output == *VOL2/homes*共用資料夾* && $(steps) != *--yes* ]]
        [ ! -s "$T/log/modules" ]
    done
}

@test "查不到 NAS 共用資料夾名稱時在預檢停止" {
    touch "$T/links-fail"
    run apply_remove
    [ "$status" -eq 1 ]
    [[ $output == *共用資料夾* && $(steps) != *--yes* ]]
    [ ! -s "$T/log/modules" ]
}

@test "查不到保護帳號的群組時停止" {
    protected_accounts
    stub id 'exit 1'
    run "${here[@]}"
    [ "$status" -eq 3 ]
    [[ $output == *群組* ]]
    [ ! -s "$T/log/modules" ]
}

@test "備援帳號只存在 LDAP 時停止" {
    protected_accounts
    stub getent '[[ $1 == passwd || $* == "-s files passwd ops" ]]'
    run "${here[@]}"
    [ "$status" -eq 3 ]
    [[ $output == *本機帳號* ]]
    [ ! -s "$T/log/modules" ]
}

@test "狀態檔說主機端已完成但主機又有上線設定時停止" {
    sed "s|/etc/sssd/sssd.conf|$T/sssd.conf|g" /repo/onboard/remove-host.sh > "$R/onboard/remove-host.sh"
    echo '# Managed by install-sssd-ldap.sh' > "$T/sssd.conf"
    run bash "$R/onboard/remove-host.sh" here --check-only --name node-05 --admin ops
    [ "$status" -eq 3 ]
    [[ $output == *重新上線* ]]
    rm "$T/sssd.conf"
    run bash "$R/onboard/remove-host.sh" here --check-only --name node-05 --admin ops
    [ "$status" -eq 0 ]
}
