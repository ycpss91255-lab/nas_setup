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
HOSTS_PREFIX=ip.lab
DNS_HOSTS=/etc/lab.hosts
DOMAIN=lab.test
CONF
    printf '192.0.2.5 node-05.lab.test ip.lab.node-05\n' > "$T/dns"
    cp "$T/dns" "$T/getent"
    cat > "$T/exports" <<'EXPORTS'
"/share/data/homes" 192.0.2.50(rw) 192.0.2.5(ro)
"/share/data/other" 192.0.2.50(rw)
/share/data/work 192.0.2.5(rw)
EXPORTS
    echo nas-test > "$T/nas"
    echo sudo-test > "$T/sudo"
    chmod 600 "$T/nas"
    chmod 400 "$T/sudo"
    echo node-05 > "$T/hostname"
    echo 'ops pts/0' > "$T/who"
    echo 'root /usr/bin/containerd-shim-runc-v2' > "$T/ps"
    printf 'nas-gpu-exporter\nnas-node-exporter\n' > "$T/docker"
    touch "$T/log/steps" "$T/log/modules"
    for tool in hostname who ps docker getent; do
        stub "$tool" "cat '$T/$tool'"
    done
    stub nc "[[ ! -e '$T/down' ]]"
    stub setsid "exec /usr/bin/setsid \"\$@\""
    stub ssh "$(cat <<'SSH'
case "${!#}" in
    node-05) [[ $1 == -G ]] || exit 1; cat "$T/alias" 2>/dev/null || echo "hostname node-05" ;;
    "cat /etc/lab.hosts") cat "$T/dns" ;;
    "cat /etc/exports") cat "$T/exports" ;;
    "bash -s")
        if [[ -e $T/down || -e $T/denied ]]; then cat >/dev/null; exit 255; fi
        exec bash -s ;;
    "mktemp -d /tmp/remove-host.XXXXXX") echo /tmp/remove-host.ABC123 ;;
    "tar -xf - -C /tmp/remove-host.ABC123") tar -tf - > "$T/tar" ;;
    "sudo -S "*)
        echo "here ${!#}" >> "$T/log/steps"
        cat > "$T/stdin"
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
    exit 0
fi
[[ ${FAIL:-} != "$id" ]] || exit 1
if [[ $id != add-host.sh ]]; then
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
syslog/remove-syslog.sh here
ldap/install-docker-access.sh remove --yes
ldap/install-rootless-docker.sh remove
ldap/remove-nas-folders.sh here
ldap/install-home-perms.sh remove
desktop/remove-desktop-fixes.sh here
ldap/remove-sssd-ldap.sh here
ldap/install-ldap-ca.sh remove
onboard/apt-hold.sh remove
STEPS
    while read -r mod _; do
        cat > "$R/$mod" <<'STUB'
echo "${0#"$ONBOARD_ROOT"/} $*" >> "$T/log/modules"
[[ /dev/stdin -ef /dev/null && ${FAIL:-} != "${0##*/}" ]]
STUB
    done < "$T/expected"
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
    common_teardown
}

steps() { cat "$T/log/steps"; }
apply_remove() { "${tty[@]}" -- "${cmd[@]}" --apply "${pw[@]}" "$@"; }

@test "預覽只做唯讀檢查，不問密碼、不寫狀態" {
    run "${cmd[@]}"
    [ "$status" -eq 0 ]
    [[ $output == *要做*homes,work*保留不刪* && $output != *密碼* ]]
    [ "$(steps)" = "add-host.sh remove node-05 --config $ADD_HOST_CONF --dry-run" ]
    [[ $(calls) != *sudo* && $(calls) != *mktemp* && ! -e $XDG_STATE_HOME ]]
    [[ $(calls) == *HostKeyAlias=ip.lab.node-05*"-i $HOME/identity -o IdentitiesOnly=yes ops@192.0.2.5"* ]]
}

@test "輸入錯誤名稱時零改動" {
    run python3 /repo/network/test/tty-drive.py '請重新輸入主機名稱' 'node-06\n' -- "${cmd[@]}" --apply
    [ "$status" -eq 1 ]
    [[ $output == *名稱不符* && $output != *密碼* ]]
    [[ $(calls) != *mktemp* && ! -e $XDG_STATE_HOME ]]
    [ "$(wc -l < "$T/log/steps")" -eq 1 ]
}

@test "在線移除依序執行，密碼只從檔案和標準輸入傳入" {
    echo 'hostkeyalias ip.lab.node-05' > "$T/alias"
    run apply_remove --nas-user other
    [ "$status" -eq 2 ]
    [[ $output == *移除結果*完成*主機端*未涵蓋*重建* && $output != *全部完成* ]]
    auth="--user other --password-file $T/nas --yes"
    [ "$(steps)" = "add-host.sh remove node-05 --config $ADD_HOST_CONF --dry-run
here sudo -S -p '' bash /tmp/remove-host.ABC123/onboard/remove-host.sh here --name node-05 --admin ops
add-node.sh remove --host node-05 --config $ADD_HOST_CONF $auth
nas-nfs-access.sh remove --config $ADD_HOST_CONF --ip 192.0.2.5 --share homes,work $auth
add-host.sh remove node-05 --config $ADD_HOST_CONF --yes" ]
    [[ $(calls) == *"ops@node-05 bash -s"*"rm -rf -- /tmp/remove-host.ABC123"*"setsid -w bash $R/monitor/zabbix/add-node.sh"*"setsid -w bash $R/ldap/nas-nfs-access.sh"* ]]
    cmp "$T/sudo" "$T/stdin"
    grep -qx onboard/remove-host.sh "$T/tar"
    [ "$(stat -c %a "$XDG_STATE_HOME/remove-host/node-05")" = 600 ]
}

@test "終端機可改 NAS 帳號，兩個密碼不回顯且暫存檔會刪除" {
    run "${tty[@]}" 'NAS 帳號' 'other\n' 'NAS 密碼' 'nas-test\n' 'sudo 密碼' 'sudo-test\n' -- "${cmd[@]}" --apply
    [ "$status" -eq 2 ]
    [[ $output == *"NAS 帳號 [owner]"* && $output != *nas-test* && $output != *sudo-test* ]]
    cmp "$T/sudo" "$T/stdin"
    [[ $(steps) == *"--user other"* ]]
    file="$(awk '/^add-node.sh/{print $(NF-1)}' "$T/log/steps")"
    [[ -n $file && ! -e $file ]]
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
            docker) echo training > "$T/docker"; expected=training ;;
            ps) echo 'visitor /usr/bin/containerd-shim-runc-v2 -id job' > "$T/ps"; expected=job ;;
            hostname) echo node-06 > "$T/hostname"; expected=node-06 ;;
        esac
        run "${here[@]}"
        [ "$status" -eq 3 ]
        [[ $output == *"$expected"* && ! -s $T/log/modules ]]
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

@test "SSH 失敗會區分關機與登入失敗" {
    touch "$T/down"
    run "${cmd[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *22*--offline* ]]
    mv "$T/down" "$T/denied"
    run "${cmd[@]}"
    [ "$status" -eq 1 ]
    [[ $output == *登入失敗* && $output != *--offline* ]]
}

@test "沒有 add-node 仍會移除 NFS 和網路紀錄" {
    rm "$R/monitor/zabbix/add-node.sh"
    run apply_remove
    [ "$status" -eq 2 ]
    [[ $output == *移除結果*未涵蓋*Zabbix* ]]
    [[ $(steps) == *nas-nfs-access*add-host.sh*--yes* && $(steps) != *add-node* ]]
}

@test "任一 NAS 或網路步驟失敗都停下，DNS 消失後可從狀態檔續跑" {
    for step in add-node.sh nas-nfs-access.sh add-host.sh; do
        cp "$T/dns" "$T/getent"
        rm -f "$XDG_STATE_HOME/remove-host/node-05"
        : > "$T/log/steps"
        export FAIL=$step
        run apply_remove
        [ "$status" -eq 1 ]
        [[ $output == *"$step 失敗"*修好後再跑一次同一個指令會接著做* ]]
        [[ $(tail -1 "$T/log/steps") == "$step "* && $(steps) == *"here sudo"* ]]
        unset FAIL
        : > "$T/getent"
        : > "$T/log/steps"
        run "${tty[@]}" -- "${cmd[@]}" --apply --nas-pw-file "$T/nas"
        [ "$status" -eq 2 ]
        [[ $output == *上次已處理* && $output != *"sudo 密碼"* ]]
        [[ $(steps) != *"here sudo"* && $(steps) == *"--ip 192.0.2.5"*add-host.sh*--yes* ]]
    done
}

@test "連線說明只移除第一欄相同的行，備份權限為 600，重跑不再備份" {
    for f in hosts.list access.tsv; do
        printf 'node-050\tnode-05\nnode-05\tentry\n# 保留' > "$T/$f"
        cp "$T/$f" "$T/$f.orig"
    done
    for _ in 1 2; do
        run apply_remove --guide-dir "$T"
        [ "$status" -eq 2 ]
        [[ $output == *未涵蓋*"ssh-guide.sh build"*"ssh-guide.sh publish"* ]]
        for f in hosts.list access.tsv; do
            cmp "$T/$f.orig" "$T/$f".bak-remove-host-*
            [ "$(stat -c %a "$T/$f".bak-remove-host-*)" = 600 ]
            [ "$(cat "$T/$f")" = $'node-050\tnode-05\n# 保留' ]
        done
    done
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

@test "沒給 --user 就停，不用設定檔的共用管理帳號" {
    run bash /repo/onboard/remove-host.sh node-05 --config "$T/onboard.conf"
    [ "$status" -eq 1 ]
    [[ $output == *"--user"* ]]
    [ ! -s "$T/log/steps" ]
}
