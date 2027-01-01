#!/usr/bin/env bats

load helper

setup() {
    common_setup
    export HOME="$T/home" N="$T/nas" R="$T/host" G="$T/docs"
    export ROOT="$T/src" CONF="$BATS_TEST_TMPDIR/rename-host.conf"
    mkdir -p "$HOME/.ssh" "$N/secrets" "$R/etc" "$G/.git" "$G/history" "$ROOT/onboard" "$ROOT/monitor/zabbix" "$T/conf"
    if [ -f /repo/onboard/rename-host.sh ]; then cp /repo/onboard/rename-host.sh "$ROOT/onboard/"; fi
    mkdir -p "$ROOT/network"
    if [ -f /repo/network/rename_state.py ]; then cp /repo/network/rename_state.py "$ROOT/network/"; fi
    export STATE="$T/backups/rename-host/node-1-node-2.state"
    touch "$ROOT/monitor/zabbix/zabbix-rename-host.py"
    printf 'node-1\n' | tee "$R/etc/hostname" "$R/mdns" "$N/zabbix" > "$N/dhcp"
    printf '192.0.2.21 node-1.lab.example ip.lab.node-1\n' > "$N/dns"
    echo "127.0.1.1 node-1" > "$R/etc/hosts"
    echo node-1.lab.example > "$N/exporter"
    export BACKUP="$T/backups/20260101-010101-rename-node-1-731"
    printf 'Host lab.node-1\n' > "$HOME/config"
    printf 'node-1 lab.node-1\n' > "$HOME/list"
    printf 'node-1 node-10\n' | tee "$G/node-1" "$G/history/audit" "$G/untracked" > "$HOME/readme"
    printf 'alice bob node-1|node-10\nbob alice node-.*\nops admins super\n' > "$N/access"
    printf -- "- targets: ['node-1.lab.example:9100']\n  labels: {host: node-1, gpu: jetson}\n" > "$N/nodes.yml"
    cat > "$HOME/.ssh/known_hosts" <<'KEYS'
node-1,node-1.lab.example,ip.lab.node-1,lab.node-1 ssh-ed25519 AAAAalice alice@node-1
node-10 ssh-ed25519 AAAAbob
|1|AAAAAAAAAAAAAAAAAAAAAAAAAAA=|BBBBBBBBBBBBBBBBBBBBBBBBBBA= ssh-ed25519 AAAAhash
KEYS
    cp "$HOME/.ssh/known_hosts" "$HOME/.ssh/known_hosts.old"
    cp "$HOME/.ssh/known_hosts" "$T/original-keys"
    sed '1s/node-1/node-2/g;1s/alice@node-2/alice@node-1/' "$HOME/.ssh/known_hosts" > "$T/expected"
    cat > "$T/add.conf" <<CONF
NAS_SSH=nas-test
DOMAIN=lab.example
HOSTS_PREFIX=ip.lab
SSH_PREFIX=lab
BACKUP_DIR=$T/backups
DNS_HOSTS=$N/dns
DNS_SERVER=192.0.2.53
DHCP_CONF=$N/nm.conf
DHCP_IF=eth0
SSH_CONF=$HOME/config
HOSTS_LIST=$HOME/list
CONF
    printf '[interface0]\nifname = eth0\nreserved_ip = [{"Device_name":"node-1","MAC_address":"02:00:00:00:01:01","IP_address":"192.0.2.21","ifname":"eth0"}]\n' > "$N/nm.conf"
    cat > "$CONF" <<CONF
NAS_SSH=nas-test
DOMAIN=lab.example
HOSTS_PREFIX=ip.lab
SSH_PREFIX=lab
ADD_HOST=$T/bin/add-host
ADD_HOST_CONF=$T/add.conf
ZBX_DIR=$N
NODES_FILE=$N/nodes.yml
ACCESS_FILE=$N/access
SECRETS_DIR=$N/secrets
DOCKER=$T/bin/docker
ZBX_WAIT=2
REPO_EXCLUDE=history/*
LOCAL_FILES=$HOME/readme
DNS_WAIT=0
CONF
    cp "$CONF" "$T/conf/rename-host.conf"
    : > "$T/events"
    fake_host
    fake_nas
    cp "$T/bin/add-host" "$ROOT/network/add-host.sh"
    fake_dns
    fake_git
    setup_done
}

teardown() { common_teardown; }

fake_host() {
    cat > "$ROOT/onboard/hostname.sh" <<'SH'
#!/bin/bash
case "$*" in
    "here --name node-2")
        [ "$AS_ROOT" = yes ] || exit 1
        if [ -f "$T/cut-hostname" ]; then
            cp "$STATE" "$T/state-before-hostname" || exit 1
        fi
        bak="$R/etc/hosts.bak-$(date +%Y%m%d)"
        if [ ! -e "$bak" ]; then
            cp "$R/etc/hosts" "$bak" || exit 1
            echo "$bak" > "$T/hosts-backup"
        fi
        sed -i -E "s/^127[.]0[.]1[.]1[[:space:]].*/127.0.1.1 node-2/" "$R/etc/hosts" || exit 1
        echo hostname >> "$T/events"
        echo node-2 > "$R/etc/hostname"
        if [ -f "$T/cut-hostname" ]; then
            # 中斷遠端包裝程式，讓 finally 沒機會補回別名。
            [ "$(readlink "/proc/$PPID/cwd")" = "$PWD" ] || exit 1
            [[ "$PWD" == /tmp/rename-host.* ]] || exit 1
            kill -KILL "$PPID" || exit 1
        fi ;;
    "check --name node-2") grep -qx node-2 "$R/etc/hostname" ;;
    *) exit 2 ;;
esac
SH
    cat > "$ROOT/onboard/mdns.sh" <<'SH'
#!/bin/bash
case "$1" in
    here)
        [ "$AS_ROOT" = yes ] || exit 1
        echo mdns >> "$T/events"
        cp "$R/etc/hostname" "$R/mdns" ;;
    check)
        if [ "$#" = 1 ]; then
            cmp "$R/etc/hostname" "$R/mdns"
        else
            [ "$*" = "check --name node-2" ] || exit 2
            echo "probe $3" >> "$T/events"
            [ ! -f "$T/probe-fail" ] || exit 1
            case "${PROBE_IP:-}" in
                ""|192.0.2.21) ;;
                *) echo "$3.local 已被別台使用($PROBE_IP)" >&2; exit 1 ;;
            esac
        fi ;;
    *) exit 2 ;;
esac
SH
    chmod +x "$ROOT/onboard/"*.sh
    stub hostname 'cat "$R/etc/hostname"'
    stub dpkg-query '[ ! -f "$T/no-avahi" ] || exit 1
printf "install ok installed"'
    stub hostnamectl 'cat "$R/etc/hostname"'
    stub sleep 'echo sleep >> "$T/events"
exec /usr/bin/sleep "$@"'
    stub systemctl 'case "$*" in
    "is-active --quiet rsyslog") [ -f "$T/active" ] ;;
    "show rsyslog -p ActiveEnterTimestamp --value") echo "2020-01-01 00:00:00 UTC" ;;
    "restart rsyslog") echo restart >> "$T/events" ;;
    *) exit 3 ;;
esac'
    stub sudo '[ "$TTY" = yes ] || exit 1
export AS_ROOT=yes
exec "$@"'
    stub ssh 'if [ "$1" = -G ]; then
    if [ -f "$T/ssh-wildcard" ]; then
        exec /usr/bin/ssh -F "${SSH_MAIN:-$HOME/config}" "$@"
    fi
    echo "user alice"
    grep -i "^IdentityFile " "$HOME/config" | tr A-Z a-z
    exit 0
fi
export TTY=no
declare -A options
while [[ "$1" == -* ]]; do
    case "$1" in
        -t|-tt) TTY=yes; shift ;;
        -o)
            name=${2%%=*}
            options[$name]=${options[$name]-${2#*=}}
            shift 2 ;;
        -i|-p|-F|-l) shift 2 ;;
        *) shift ;;
    esac
done
target=${1#*@}
shift
case "$target" in
    nas-test)
        export ON_NAS=yes
        if [ -f "$T/readonly" ] && [ "$EUID" = 0 ]; then
            exec setpriv --bounding-set=-dac_override bash -c "$*"
        fi ;;
    node-[12]|lab.node-[12])
        [ ! -f "$T/down" ] || exit 255
        if [ -f "$T/new-only" ] && [[ "$target" == *node-1 ]]; then exit 255; fi
        if [ "$TTY" = yes ]; then
            cp "$HOME/.ssh/known_hosts" "$T/known-before-host"
            cp "$HOME/.ssh/known_hosts.old" "$T/old-before-host"
            echo tty >> "$T/events"
        fi
        if [[ "$*" == *"ssh_host_*_key.pub"* && -n ${options[UserKnownHostsFile]} ]]; then
            file=${options[UserKnownHostsFile]}
            [[ -f "$file" && "$file" != "$HOME/.ssh/known_hosts" ]] || exit 255
            [[ ${options[HostKeyAlias]} == rename-host-baseline &&
               ${options[HostName]} == 192.0.2.21 &&
               ${options[GlobalKnownHostsFile]} == /dev/null &&
               ${options[ControlPath]} == none &&
               ${options[KnownHostsCommand]} == none &&
               ${options[VerifyHostKeyDNS]} == no &&
               ${options[StrictHostKeyChecking]} == yes &&
               ${options[UpdateHostKeys]} == no &&
               ${options[BatchMode]} == yes ]] || exit 255
            cat "$file" > "$T/probe-keys"
            grep -Fxq "rename-host-baseline ${RESPONDER_KEY:-ssh-ed25519 AAAAalice}" "$file" || exit 255
        fi
        export RENAME_ROOT="$R" ;;
    *) exit 255 ;;
esac
exec bash -c "$*"'
}

fake_nas() {
    stub add-host '[[ "$*" == "rename node-1 node-2"* ]] || exit 2
conf=$(sed -E "s/.* --config ([^ ]+) .*/\\1/" <<< " $* ")
if [[ " $* " == *" --dry-run "* ]]; then
    backups=$(sed -n "s/^BACKUP_DIR=//p" "$conf")
    python3 "$ROOT/network/rename_state.py" read "$backups/rename-host/node-1-node-2.state" node-1 node-2 "$RENAME_HOSTID" "$HOME/config" lab lab.example "$(cat "$N/dhcp")" 02:00:00:00:01:01 192.0.2.21 > /dev/null || exit 1
    exit 0
fi
[ "$conf" = "$T/add.conf" ] || exit 2
grep -qx node-1 "$N/dhcp" || exit 0
[ ! -f "$T/stop-network" ] || exit 1
echo "dns-exporter $(cat "$N/exporter")" >> "$T/events"
echo network >> "$T/events"
[ ! -f "$T/busy-after-network" ] || touch "$T/busy"
mkdir -p "$BACKUP" || exit 1
cp "$N/nm.conf" "$BACKUP/nas-nm.conf" || exit 1
echo "$BACKUP" > "$ADD_HOST_BACKUP_RECORD" || exit 1
echo "備份:$BACKUP"
if [ -f "$T/dual" ]; then
    sed -i -E "s/\[\{[^}]+\},/[/" "$N/nm.conf"
fi
sed -i s/node-1/node-2/g "$N/dhcp" "$N/nm.conf" "$N/dns" "$HOME/config" "$HOME/list" || exit 1
sed -i "s/ node-2[.]lab[.]example$/& ip.lab.node-2/" "$N/dns" || exit 1
for step in dhcp dns ssh; do
    python3 "$ROOT/network/rename_state.py" "$step" "$STATE" node-1 node-2 "$RENAME_HOSTID" "$HOME/config" lab lab.example || exit 1
done'
    stub docker '[ "$ON_NAS" = yes ] || exit 2
case "$1" in
    inspect)
        case "$*" in
            *Mounts*|"inspect zabbix-setup")
                mounts=$(cat <<JSON
[{"Type":"bind","Source":"${MOUNT_NODES:-$N/nodes.yml}","Destination":"/run/zabbix/nodes.yml","RW":false},
 {"Type":"bind","Source":"${MOUNT_ACCESS:-$N/access}","Destination":"/run/zabbix/access","RW":false}]
JSON
)
                if [ "$*" = "inspect zabbix-setup" ]; then
                    echo "[{\"Mounts\":$mounts}]"
                else
                    echo "$mounts"
                fi ;;
            *State.Running*)
                if [ -f "$T/inspect-fail" ]; then
                    echo inspect-fail >> "$T/events"
                    exit 1
                fi
                state=false
                if [ -f "$T/busy" ]; then
                    state=true
                    [ -f "$T/stuck" ] || rm "$T/busy"
                fi
                echo "$state" >> "$T/events"
                echo "$state" ;;
            *State.Status*)
                [ -f "$T/prior-success" ] || exit 2
                echo "exited 0 2026-01-01T00:00:00Z" ;;
            *Image*) echo fake-image ;;
            *Network*) echo fake-net ;;
            *) exit 2 ;;
        esac ;;
    logs)
        [ -f "$T/prior-success" ] || exit 2
        echo "setup done: 1" ;;
    run)
        [[ " $* " == *" --rm "* && "$*" == *fake-image* && "$*" == *fake-net* ]] || exit 2
        [[ "$*" == *"zabbix-rename-host.py"* && "$*" == *"node-1 node-2"* ]] || exit 2
        if [ -d "$T/api" ]; then
            while [ "$1" != /zabbix-rename-host.py ]; do shift || exit 2; done
            shift
            export FAKE_HOSTS="{\"$(cat "$N/zabbix")\":\"731\"}" SECRETS_DIR="$N/secrets"
            report=$(mktemp "$T/api/calls.XXXXXX")
            python3 /repo/monitor/test/zabbix-fake.py /repo/monitor/zabbix/zabbix-rename-host.py "$report" "$@" || exit 1
            if grep -q host.update "$report"; then echo node-2 > "$N/zabbix"; fi
            exit 0
        fi
        if [[ " $* " == *" --check "* ]]; then
            if grep -qx start "$T/events"; then
                cp "$HOME/.ssh/known_hosts" "$T/known-final-check"
                cp "$HOME/.ssh/known_hosts.old" "$T/old-final-check"
            fi
            echo check >> "$T/events"
        elif [[ " $* " == *" --exporter-host "* ]]; then
            [[ " $* " == *" --expected-hostid ${FAKE_ID:-731} "* ]] || exit 2
            while [ "$1" != --exporter-host ]; do shift || exit 2; done
            echo exporter >> "$T/events"
            echo "$2" > "$N/exporter"
        elif grep -qx node-1 "$N/zabbix"; then
            echo update >> "$T/events"
            echo node-2 > "$N/zabbix"
        fi
        echo "host=$(cat "$N/zabbix") hostid=${FAKE_ID:-731}"
        echo "{\$NODE_EXPORTER_HOST}=$(cat "$N/exporter")" ;;
    start)
        [ "$*" = "start -a zabbix-setup" ] || exit 2
        [ ! -f "$T/interrupt" ] || exit 1
        echo start >> "$T/events"
        grep -q node-2 "$N/nodes.yml" && { grep -q node-2 "$N/access" || [ -f "$T/no-rule" ]; } || exit 1
        if [ ! -f "$T/stale-exporter" ]; then
            grep -Eo "[a-zA-Z0-9.-]+:[0-9]+" "$N/nodes.yml" | head -n 1 | cut -d: -f1 > "$N/exporter"
        fi
        [ ! -f "$T/created" ] || echo "host created: ${CREATED_HOST:-node-2}"
        echo "setup done: 1" ;;
    *) exit 2 ;;
esac'
}

fake_git() {
    stub git 'if [ "$1" = -C ]; then cd "$2" || exit 1; shift 2; fi
[ "$PWD" = "$G" ] || exit 2
case "$1" in
    rev-parse)
        case "$2" in
            --show-toplevel) pwd ;;
            --is-inside-work-tree) echo true ;;
            *) exit 2 ;;
        esac ;;
    ls-files)
        for f in node-1 node-2 node-1.md node-2.md node-10.md node-1.conf node-2.conf node-1.node-1 node-2.node-1 node-1.conf.node-1 node-2.conf.node-1 node-1.node-2 node-2.node-2 history/audit docs/hosts.md node-1/node-2/x node-1/node-2/x/y node-2/node-1/x node-2/node-1/x/y; do
            [ -f "$f" ] || continue
            if [[ " $* " == *" -z "* ]]; then printf "%s\0" "$f"; else echo "$f"; fi
        done ;;
    mv)
        shift
        [ "$1" != -- ] || shift
        cmp "$HOME/.ssh/known_hosts" "$T/expected" || exit 1
        echo mv >> "$T/events"
        exec mv "$@" ;;
    *) exit 2 ;;
esac'
}

rename_host() {
    local mode=$1
    shift
    bash "$ROOT/onboard/rename-host.sh" "$mode" node-1 node-2 --config "$CONF" --repo "$G" "$@"
}

apply_name() { rename_host here --yes "$@"; }

snapshot() {
    find "$HOME" "$N" "$R" "$G" -type f -exec sha256sum {} + | sort
}

no_changes() {
    [ "$(snapshot)" = "$before" ]
    [ ! -e "$BACKUP" ]
    if grep -Ex 'exporter|network|tty|hostname|mdns|update|start|mv' "$T/events"; then false; fi
    if calls | grep -E '^(sudo |git .* (commit|push) )'; then false; fi
}

@test "改名：等到 zabbix-setup 停止才首次寫入保留 IP" {
    touch "$T/busy"
    run apply_name
    [ "$status" -eq 0 ]
    [[ "$(sed '/^exporter$/q' "$T/events" | tr '\n' ' ')" == *"true "*"sleep "*"false "*"exporter " ]]
}

@test "改名：等待 zabbix-setup 逾時就停止且不寫入保留 IP" {
    touch "$T/busy" "$T/stuck"
    run apply_name
    [ "$status" -ne 0 ]
    [[ "$output" == *逾時* ]]
    if grep -Ex 'exporter|network' "$T/events"; then false; fi
}

@test "改名：查詢 zabbix-setup 執行狀態失敗就停止且不寫入保留 IP" {
    touch "$T/inspect-fail"
    run apply_name
    [ "$status" -ne 0 ]
    grep -Fxq inspect-fail "$T/events"
    if grep -Ex 'exporter|network' "$T/events"; then false; fi
}

@test "改名：首次修改 DNS 時 NODE_EXPORTER_HOST 已是保留 IP，完成後是新 FQDN" {
    run apply_name
    [ "$status" -eq 0 ]
    [ "$(grep -m1 "^dns-exporter " "$T/events")" = "dns-exporter 192.0.2.21" ]
    grep -Fxq node-2.lab.example "$N/exporter"
}

@test "改名：修改 DNS 前中斷，NODE_EXPORTER_HOST 已是 IP 仍可續跑" {
    touch "$T/stop-network"
    run apply_name
    [ "$status" -ne 0 ]
    grep -Fxq 192.0.2.21 "$N/exporter"
    rm "$T/stop-network"
    run apply_name
    [ "$status" -eq 0 ]
    grep -Fxq node-2.lab.example "$N/exporter"
    assert_done
}

@test "改名：setup 成功但 NODE_EXPORTER_HOST 仍是 IP 時拒絕完成，續跑補做 setup" {
    touch "$T/stale-exporter"
    run apply_name
    [ "$status" -ne 0 ]
    grep -Fxq 192.0.2.21 "$N/exporter"
    rm "$T/stale-exporter"
    run apply_name
    [ "$status" -eq 0 ]
    [ "$(grep -cx start "$T/events")" -eq 2 ]
    grep -Fxq node-2.lab.example "$N/exporter"
    assert_done
}

@test "改名：--dry-run 列出 NODE_EXPORTER_HOST 的保留 IP 且不修改 Zabbix" {
    before="$(snapshot)"
    run apply_name --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *'先把 {$NODE_EXPORTER_HOST} 改成 192.0.2.21'* ]]
    no_changes
}

@test "改名:先查 hostid，再改網路、主機、Zabbix、known_hosts 和 repo，只用一次 ssh -t 與 sudo" {
    attrs="$(stat -c '%i %u %g %a' "$N/nodes.yml" "$N/access")"
    run apply_name
    echo "$output"
    cat "$T/events"
    [ "$status" -eq 0 ]
    grep -q '^add-host rename node-1 node-2 ' "$T/log/calls"
    [ "$(grep -cx tty "$T/events")" -eq 1 ]
    [ "$(grep -c '^sudo ' "$T/log/calls")" -eq 1 ]
    [[ "$(tr '\n' ' ' < "$T/events")" == *"check "*"network "*"tty "*"hostname "*"mdns "*"update "*"start "*"check "*"mv "* ]]
    [ "$(stat -c '%i %u %g %a' "$N/nodes.yml" "$N/access")" = "$attrs" ]
    cmp "$T/original-keys" "$T/known-final-check"
    cmp "$T/original-keys" "$T/old-final-check"
    grep -Fq node-2.lab.example:9100 "$N/nodes.yml"
    grep -Eq 'host: +node-2([, }]|$)' "$N/nodes.yml"
    grep -Fq 'gpu: jetson' "$N/nodes.yml"
    grep -Fxq 'alice bob node-2|node-10' "$N/access"
    grep -Fxq 'bob alice node-.*' "$N/access"
}

@test "改名:預設讀上一層 conf，--dry-run 列計畫且不修改" {
    before="$(snapshot)"
    run bash "$ROOT/onboard/rename-host.sh" here node-1 node-2 --repo "$G" --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *node-1* && "$output" == *node-2* && "$output" == *known_hosts* ]]
    no_changes
}

@test "改名:check 略過歷史，只有本機文件殘留時指出位置並回非零" {
    apply_name
    : > "$T/events"
    : > "$T/log/calls"
    before="$(snapshot)"
    run rename_host check
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *OK* && "$output" == *"歷史(不改)"*history/audit* ]]
    no_changes
    echo node-1 >> "$HOME/readme"
    before="$(snapshot)"
    run rename_host check
    [ "$status" -ne 0 ]
    [[ "$output" == *"舊名仍在:"*readme* ]]
    no_changes
}

@test "改名:check 主機連不上要列無法檢查並回非零" {
    apply_name
    : > "$T/events"
    : > "$T/log/calls"
    touch "$T/down"
    before="$(snapshot)"
    run rename_host check
    [ "$status" -ne 0 ]
    [[ "$output" == *"無法檢查:"* ]]
    no_changes
}

@test "改名:access 符合的行數相同但權限集合不同也要停" {
    printf 'alice alice node-[1].*\nbob bob node-[2].*\n' > "$N/access"
    cp "$N/access" "$T/original"
    run apply_name
    [ "$status" -ne 0 ]
    [[ "$output" == *access* ]]
    cmp "$N/access" "$T/original"
    if grep -qx start "$T/events"; then false; fi
}

@test "改名:zabbix-setup 在跑就等到停止才啟動" {
    touch "$T/busy"
    run apply_name
    [ "$status" -eq 0 ]
    [[ "$(tr '\n' ' ' < "$T/events")" == *"true "*"sleep "*"false "*"start "* ]]
    [ "$(grep -cx start "$T/events")" -eq 1 ]
}

@test "改名:zabbix-setup 一直在跑，等到逾時就停" {
    touch "$T/busy" "$T/stuck"
    run timeout 12 bash "$ROOT/onboard/rename-host.sh" here node-1 node-2 --config "$CONF" --repo "$G" --yes
    [ "$status" -ne 0 ]
    [ "$status" -ne 124 ]
    [[ "$output" == *逾時* ]]
    grep -qx true "$T/events"
    grep -qx sleep "$T/events"
    grep -qx node-1 "$N/zabbix"
    if grep -qx start "$T/events"; then false; fi
}

@test "改名:即使 setup done，出現 host created: 新名仍算失敗" {
    touch "$T/created"
    run apply_name
    [ "$status" -ne 0 ]
    grep -qx start "$T/events"
    [[ "$output" == *"host created: node-2"* ]]
    [ -f "$G/node-1" ]
}

@test "改名:兩份 known_hosts 只換主機欄，保留金鑰與註解，雜湊只回報" {
    run apply_name
    [ "$status" -eq 0 ]
    [[ "$output" == *雜湊* ]]
    diff -u "$T/expected" "$HOME/.ssh/known_hosts"
    diff -u "$T/expected" "$HOME/.ssh/known_hosts.old"
}

@test "改名:用 git mv 換檔名，排除項列為歷史，不改未追蹤檔與較長名稱" {
    run apply_name
    [ "$status" -eq 0 ]
    [[ "$output" == *"歷史(不改)"*history/audit* ]]
    grep -qx mv "$T/events"
    [ ! -e "$G/node-1" ]
    [ "$(cat "$G/node-2")" = "node-2 node-10" ]
    [ "$(cat "$HOME/readme")" = "node-2 node-10" ]
    [ "$(cat "$G/history/audit")" = "node-1 node-10" ]
    [ "$(cat "$G/untracked")" = "node-1 node-10" ]
    if grep -E '^git .*\b(commit|push)\b' "$T/log/calls"; then false; fi
}

@test "改名:完成紀錄一致時重跑成功，不再執行變更" {
    apply_name
    before="$(snapshot)"
    : > "$T/events"
    : > "$T/log/calls"
    touch "$T/new-only"
    stamp="$(stat -c '%i %y' "$STATE" 2>/dev/null || true)"
    run apply_name
    echo "$output"
    [ "$status" -eq 0 ]
    assert_done
    [ "$(stat -c '%i %y' "$STATE")" = "$stamp" ]
    no_changes
    if grep -q "^add-host " "$T/log/calls"; then false; fi
}

@test "改名:舊名等於新名，連線前就停" {
    run bash "$ROOT/onboard/rename-host.sh" here node-1 node-1 --config "$CONF" --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *相同* ]]
    [ ! -s "$T/log/calls" ]
}

@test "改名:舊名或新名不合法，連線前就停" {
    for pair in 'bad_name node-2' 'node-1 node-2-' 'node-1 bad_name'; do
        read -r old new <<< "$pair"
        run bash "$ROOT/onboard/rename-host.sh" here "$old" "$new" --config "$CONF" --yes
        [ "$status" -ne 0 ]
        [[ "$output" == *名稱* ]]
        [ ! -s "$T/log/calls" ]
    done
}

@test "改名:setup 前逾時後重跑不能沿用改名前的成功日誌" {
    touch "$T/busy" "$T/stuck"
    run apply_name
    [ "$status" -ne 0 ]
    [[ "$output" == *逾時* ]]
    if grep -qx start "$T/events"; then false; fi
    rm "$T/busy" "$T/stuck"
    touch "$T/prior-success"
    run apply_name
    [ "$status" -eq 0 ]
    [ "$(grep -cx start "$T/events")" -eq 1 ]
    grep -Fxq node-2.lab.example "$N/exporter"
}

@test "改名:檔案已改但 NODE_EXPORTER_HOST 仍指向舊名要補跑 setup" {
    touch "$T/interrupt"
    run apply_name
    [ "$status" -ne 0 ]
    rm "$T/interrupt"
    echo node-1.lab.example > "$N/exporter"
    touch "$T/prior-success"
    : > "$T/events"
    run apply_name
    [ "$status" -eq 0 ]
    [ "$(grep -cx start "$T/events")" -eq 1 ]
    grep -Fxq node-2.lab.example "$N/exporter"
}

@test "改名:setup 停止後才更新 Zabbix 主機" {
    touch "$T/busy"
    run apply_name
    [ "$status" -eq 0 ]
    [[ "$(tr '\n' ' ' < "$T/events")" == *"true "*"sleep "*"false "*"update "*"start "* ]]
}

@test "改名:網路改名後 setup 又開始執行時，再等它停止才更新 Zabbix 主機" {
    touch "$T/busy-after-network"
    run apply_name
    [ "$status" -eq 0 ]
    [[ "$(sed '1,/^network$/d' "$T/events" | tr '\n' ' ')" == *"true "*"sleep "*"false "*"update "*"start "* ]]
}

assert_readonly_nas() {
    touch "$T/readonly"
    chmod 444 "$N/$1"
    run apply_name
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$1"* ]]
    grep -qx node-1 "$N/zabbix"
    if grep -Ex 'update|start' "$T/events"; then false; fi
}

@test "改名:nodes.yml 無法寫入時不更新 Zabbix" {
    assert_readonly_nas nodes.yml
}

@test "改名:access 無法寫入時不更新 Zabbix" {
    assert_readonly_nas access
}

host_files() {
    labels="$R/etc/rancher/k3s/config.yaml.d/labels.yaml"
    key="$R/etc/ssh/ssh_host_ed25519_key"
    mkdir -p "${labels%/*}" "${key%/*}"
    printf 'node-label:\n  - ci-cluster/host=node-1\n  - ci-cluster/peer=node-10\n' > "$labels"
    echo 'ssh-ed25519 AAAAalice alice@node-1' > "$key.pub"
    echo private > "$key"
    touch "$T/active"
}

@test "改名:--dry-run 分列主機步驟與 Zabbix 改名並保留 hostid" {
    host_files
    before="$(snapshot)"
    run rename_host here --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    no_changes
    plan="$output"
    for step in hostname mdns k3s '\.pub' rsyslog zabbix; do
        grep -Eiq "$step" <<< "$plan"
        if [ "$step" = zabbix ]; then
            grep -Ei "$step" <<< "$plan" | grep -Ei 'node-1.*node-2|改名|rename'
        fi
        plan="$(sed -E "/$step/Id" <<< "$plan")"
    done
    [[ "$output" == *hostid=731* ]]
}

@test "改名:--dry-run 顯示 nodes.yml 和 access 改前改後的差異行" {
    before="$(snapshot)"
    run rename_host here --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    no_changes
    for name in node-1 node-2; do
        grep -F -- "- targets: ['$name.lab.example:9100']" <<< "$output"
        grep -F "labels: {host: $name, gpu: jetson}" <<< "$output"
        grep -F "alice bob $name|node-10" <<< "$output"
    done
}

@test "改名:git mv 保留副檔名且文件連結指向新檔" {
    echo node-1 > "$G/node-1.md"
    echo node-10 > "$G/node-10.md"
    echo '[node-1](node-1.md)' > "$G/node-1"
    run apply_name
    [ "$status" -eq 0 ]
    grep -Fxq '[node-2](node-2.md)' "$G/node-2"
    grep -Eq '^git .*mv (-- )?node-1\.md node-2\.md$' "$T/log/calls"
    [ ! -e "$G/node-1.md" ]
    grep -Fxq node-2 "$G/node-2.md"
    grep -Fxq node-10 "$G/node-10.md"
}

@test "改名:替換 k3s 的 ci-cluster/host 且不啟動或重啟 k3s" {
    host_files
    run apply_name
    [ "$status" -eq 0 ]
    diff -u - "$labels" <<'YAML'
node-label:
  - ci-cluster/host=node-2
  - ci-cluster/peer=node-10
YAML
    if grep -E '^systemctl .*start .*k3s' "$T/log/calls"; then false; fi
}

@test "改名:只替換 .pub 註解並保留公私鑰" {
    host_files
    run apply_name
    [ "$status" -eq 0 ]
    [ "$(cat "$key.pub")" = 'ssh-ed25519 AAAAalice alice@node-2' ]
    [ "$(cat "$key")" = private ]
}

@test "改名:rsyslog 執行中才重啟" {
    host_files
    touch "$T/interrupt"
    run apply_name
    [ "$status" -ne 0 ]
    rm "$T/interrupt"
    [ "$(grep -cx restart "$T/events")" -eq 1 ]
    rm "$T/active"
    : > "$T/events"
    run apply_name
    [ "$status" -eq 0 ]
    if grep -qx restart "$T/events"; then false; fi
}

@test "改名:成功後移除本次產生的 hosts 日期備份" {
    run apply_name
    [ "$status" -eq 0 ]
    [ -s "$T/hosts-backup" ]
    [ ! -e "$(cat "$T/hosts-backup")" ]
}

@test "改名:保留原有的同日 hosts 備份" {
    bak="$R/etc/hosts.bak-$(date +%Y%m%d)"
    echo '192.0.2.21 node-1' > "$bak"
    run apply_name
    [ "$status" -eq 0 ]
    grep -Fxq '192.0.2.21 node-1' "$bak"
}

@test "改名:/etc 殘留舊名要列出路徑並停止" {
    echo node-1.lab.example > "$R/etc/peer.conf"
    run apply_name
    [ "$status" -ne 0 ]
    [[ "$output" == *舊名仍在*"/etc/peer.conf"* ]]
    if grep -Ex 'update|start' "$T/events"; then false; fi
}

@test "改名:成功後刪除本次 add-host 備份" {
    run apply_name
    [ "$status" -eq 0 ]
    [[ "$output" == *"$BACKUP"* ]]
    [ ! -e "$BACKUP" ]
}

@test "改名:主機步驟失敗時兩份 known_hosts 維持原樣" {
    echo node-1 > "$R/etc/peer.conf"
    run apply_name
    [ "$status" -ne 0 ]
    grep -qx node-2 "$N/dhcp"
    [[ "$output" == *"/etc/peer.conf"* ]]
    for file in "$T/known-before-host" "$T/old-before-host" "$HOME/.ssh/known_hosts" "$HOME/.ssh/known_hosts.old"; do
        cmp "$T/original-keys" "$file"
    done
}

@test "改名:中斷時保留 add-host 備份並在重跑成功後刪除" {
    echo node-1 > "$R/etc/peer.conf"
    run apply_name
    [ "$status" -ne 0 ]
    [[ "$output" == *"$BACKUP"* ]]
    grep -Fq node-1 "$BACKUP/nas-nm.conf"
    rm "$R/etc/peer.conf"
    run apply_name
    [ "$status" -eq 0 ]
    [ "$(grep -cx network "$T/events")" -eq 1 ]
    [ ! -e "$BACKUP" ]
}

@test "改名:access 保留字不可作為新舊名稱" {
    before="$(snapshot)"
    for word in super -; do
        for pair in "node-1 $word" "$word node-2"; do
            read -r from to <<< "$pair"
            run bash "$ROOT/onboard/rename-host.sh" here "$from" "$to" --config "$CONF" --yes
            [ "$status" -ne 0 ]
            [[ "$output" == *access* ]]
            [ ! -s "$T/log/calls" ]
            no_changes
        done
    done
}

@test "改名:四種新名已有不同金鑰時兩份 known_hosts 都不能改" {
    for alias in node-2 node-2.lab.example ip.lab.node-2 lab.node-2; do
        cp "$HOME/.ssh/known_hosts" "$HOME/.ssh/known_hosts.old"
        echo "$alias ssh-ed25519 AAAAother" >> "$HOME/.ssh/known_hosts.old"
        before="$(snapshot)"
        run apply_name
        [ "$status" -ne 0 ]
        [[ "$output" == *known_hosts*金鑰* ]]
        no_changes
    done
}

interrupt_setup() {
    touch "$T/interrupt"
    run apply_name
    [ "$status" -ne 0 ]
    grep -q node-2 "$N/access"
    grep -qx node-2 "$N/zabbix"
    rm "$T/interrupt"
    : > "$T/events"
}

@test "改名:固定 IP 且有上次成功紀錄，中斷後仍須執行 setup" {
    sed -i s/node-1.lab.example/192.0.2.21/ "$N/nodes.yml"
    echo 192.0.2.21 > "$N/exporter"
    touch "$T/prior-success"
    interrupt_setup
    [ "$(stat -c %a "$STATE")" = 600 ]
    for field in node-1 node-2 731 192.0.2.21 02:00:00:00:01:01 zabbix-setup; do
        grep -Fq "$field" "$STATE"
    done
    touch "$T/new-only"
    run apply_name
    [ "$status" -eq 0 ]
    [ "$(grep -cx start "$T/events")" = 1 ]
    assert_done
}

@test "改名:續跑拒絕不同 hostid、MAC 或 IP" {
    interrupt_setup
    export FAKE_ID=852
    run apply_name
    [ "$status" -ne 0 ]
    [[ "$output" == *hostid* ]]
    unset FAKE_ID
    cp "$N/nm.conf" "$T/orig"
    for change in s/01:01/01:09/ s/192.0.2.21/192.0.2.99/; do
        sed "$change" "$T/orig" > "$N/nm.conf"
        run apply_name
        [ "$status" -ne 0 ]
    done
    if grep -Ex 'tty|start|mv' "$T/events"; then false; fi
}

@test "改名:check 拒絕缺少新名、DNS IP 不符與重複保留" {
    apply_name
    for file in "$HOME/config" "$HOME/list" "$N/nodes.yml" "$N/access" "$N/dns" "$N/nm.conf"; do
        cp "$file" "$T/save"
        case "$file" in
            */dns) sed -i s/192.0.2.21/192.0.2.99/ "$file" ;;
            */nm.conf) sed -i -E 's/\[(\{.*\})\]/[\1,\1]/' "$file" ;;
            *) : > "$file" ;;
        esac
        run rename_host check
        echo "$file $output"
        [ "$status" -ne 0 ]
        [[ "$output" == *缺少* || "$output" == *舊名仍在* ]]
        mv "$T/save" "$file"
    done
}

assert_done() {
    [ "$(stat -c %a "$STATE")" = 600 ]
    python3 - "$STATE" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
assert s["mac"] == "02:00:00:00:01:01" and s["ip"] == "192.0.2.21"
assert s["hostid"] == "731" and s["access"] == [1, 2]
assert "AAAAalice" in str(s["keys"])
assert not s["pending"] and "done" in [v for k, v in s.items() if k != "dhcp"]
PY
}

@test "改名:完成後 hostid、MAC、IP 或現行金鑰改變就拒絕重跑" {
    apply_name
    assert_done
    cp "$N/nm.conf" "$T/saved-nm"
    for field in hostid mac ip keys; do
        cp "$T/saved-nm" "$N/nm.conf"
        unset FAKE_ID
        case "$field" in
            hostid) export FAKE_ID=852 ;;
            mac) sed -i s/01:01/01:09/ "$N/nm.conf" ;;
            ip) sed -i s/192.0.2.21/192.0.2.99/ "$N/nm.conf" ;;
            keys) sed -i s/AAAAalice/AAAAother/ "$HOME/.ssh/known_hosts" ;;
        esac
        : > "$T/events"
        : > "$T/log/calls"
        before="$(snapshot)"
        run apply_name
        [ "$status" -ne 0 ]
        no_changes
        assert_done
    done
}

@test "改名:接續單獨 add-host 已改 DHCP 的進度，補上 hostid、keys 與 access" {
    python3 "$ROOT/network/rename_state.py" init "$STATE" node-1 node-2 "" "$HOME/config" lab lab.example node-1 02:00:00:00:01:01 192.0.2.21
    sed -i s/node-1/node-2/g "$N/nm.conf"
    python3 "$ROOT/network/rename_state.py" dhcp "$STATE" node-1 node-2 "" "$HOME/config" lab lab.example
    touch "$T/interrupt"
    run apply_name
    [ "$status" -ne 0 ]
    grep -qx node-2 "$N/zabbix"
    for value in 731 AAAAalice access zabbix-setup; do grep -Fq "$value" "$STATE"; done
    rm "$T/interrupt"
    run apply_name
    [ "$status" -eq 0 ]
    assert_done
    [ "$(grep -cx network "$T/events")" = 1 ]
}

@test "改名:known_hosts.old 的退役金鑰不可替新名背書" {
    sed -i s/AAAAalice/AAAAretired/ "$HOME/.ssh/known_hosts.old"
    echo 'node-2 ssh-ed25519 AAAAretired' | tee -a "$HOME/.ssh/known_hosts" >> "$T/expected"
    before="$(snapshot)"
    run apply_name
    [ "$status" -ne 0 ]
    [[ "$output" == *known_hosts* ]]
    no_changes
}

@test "改名:access 不得讓 node-1-gpu 失去權限或讓 node-2-gpu 取得權限" {
    for peer in node-1-gpu node-2-gpu; do
        printf -- "- targets: ['%s.lab.example:9100']\n  labels: {host: %s}\n" "$peer" "$peer" >> "$N/nodes.yml"
    done
    echo 'alice bob node-1(-gpu)?' > "$N/access"
    before="$(snapshot)"
    run apply_name
    [ "$status" -ne 0 ]
    [[ "$output" == *access* ]]
    no_changes
}

@test "改名:nodes.yml 必須恰有一筆舊名且 target 與標籤一致" {
    cp "$N/nodes.yml" "$T/node"
    for fault in missing duplicate wrong shared; do
        case "$fault" in
            missing) sed s/node-1/node-10/g "$T/node" > "$N/nodes.yml" ;;
            duplicate) cat "$T/node" "$T/node" > "$N/nodes.yml" ;;
            shared)
                cp "$T/node" "$N/nodes.yml"
                sed 's/9100/9200/;s/host: node-1/host: service-b/' "$T/node" >> "$N/nodes.yml" ;;
            wrong) sed '1s/node-1/node-10/' "$T/node" > "$N/nodes.yml" ;;
        esac
        before="$(snapshot)"
        run apply_name
        [ "$status" -ne 0 ]
        [[ "$output" == *nodes.yml* ]]
        no_changes
    done
}

@test "改名:NAS access 覆寫到一半失敗時還原原檔並保留 inode" {
    cp "$N/access" "$T/saved"
    attrs="$(stat -c '%i %u %g %a' "$N/access")"
    stub cat 'if [ "$ON_NAS" = yes ] && [ /proc/self/fd/1 -ef "$N/access" ] && [ ! -e "$T/partial" ]; then
    touch "$T/partial"
    printf broken
    exit 1
fi
exec /bin/cat "$@"'
    run apply_name
    [ -f "$T/partial" ]
    [ "$status" -ne 0 ]
    cmp "$T/saved" "$N/access"
    [ "$(stat -c '%i %u %g %a' "$N/access")" = "$attrs" ]
    if grep -qx start "$T/events"; then false; fi
    run apply_name
    [ "$status" -eq 0 ]
    grep -Fxq 'alice bob node-2|node-10' "$N/access"
}

check_failure() {
    before="$(snapshot)"
    run rename_host check
    echo "$output"
    [ "$status" -ne 0 ]
    grep -E "舊名仍在:|無法檢查:" <<< "$output" | grep -F "$1"
    [ "$(snapshot)" = "$before" ]
}

fake_dns() {
    stub dig 'rcode=NOERROR
stale=0
if [ -s "$T/stale-alias" ] && [[ " $* " == *" ip.lab.node-2 "* ]]; then
    stale=$(cat "$T/stale-alias")
    echo $((stale - 1)) > "$T/stale-alias"
fi
case " $* " in
    *" ip.lab.node-2 "*) [ "$stale" -le 0 ] || rcode=NXDOMAIN ;;&
    *" -x "*|*" PTR "*) answer="${PTR:-node-2.lab.example}." ;;
    *" ip.lab.node-2 "*)
        if [ "$rcode" = NXDOMAIN ]; then :
        elif [ -n "$ALIAS_IP" ] || grep -qwF ip.lab.node-2 "$N/dns"; then answer="${ALIAS_IP:-192.0.2.21}"
        else rcode=NXDOMAIN; fi ;;
    *" node-2.lab.example "*) answer=${FQDN_IP:-192.0.2.21} ;;
    *" node-1.lab.example "*|*" ip.lab.node-1 "*)
        if [ -n "$OLD_IP" ]; then answer="$OLD_IP"
        else rcode="${OLD_RCODE:-NXDOMAIN}"; fi ;;
    *) exit 2 ;;
esac
# dig +short 遇到 SERVFAIL 或 REFUSED 也會回 0 且沒有答案。
if [[ " $* " != *" +short "* || " $* " == *" +comments "* ]]; then
    echo ";; ->>HEADER<<- opcode: QUERY, status: $rcode, id: 1"
fi
if [ -n "$answer" ]; then echo "$answer"; fi'
}

dns_fixture() {
    apply_name
    run rename_host check
    [ "$status" -eq 0 ]
}

@test "改名:check 拒絕 DNS 反解仍指向舊名" {
    dns_fixture
    export PTR=node-1.lab.example
    check_failure "NAS DNS"
}

@test "改名:check 拒絕 DNS 別名解析到錯誤 IP" {
    dns_fixture
    export ALIAS_IP=192.0.2.99
    check_failure "NAS DNS"
}

@test "改名:check 拒絕 DNS 舊名仍可解析" {
    dns_fixture
    export OLD_IP=192.0.2.21
    check_failure "NAS DNS"
}

@test "改名:舊狀態檔 dns_alias 為 false 時 check 仍要求 NAS DNS 別名" {
    apply_name
    python3 - "$STATE" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    state = json.load(f)
state["dns_alias"] = False
with open(sys.argv[1], "w") as f:
    json.dump(state, f)
PY
    rename_host check
    sed -i 's/ ip.lab.node-2$//' "$N/dns"
    check_failure "NAS DNS"
}

@test "改名:check 拒絕 nodes.yml 有新標籤但 target 指向其他主機" {
    apply_name
    sed -i '1s/node-2/node-10/' "$N/nodes.yml"
    check_failure nodes.yml
}

@test "改名:check 拒絕 access 少了一條原本命中的規則" {
    apply_name
    sed -i '2d' "$N/access"
    check_failure access
}

@test "改名:check 沒有命中任何 access 規則也能通過" {
    printf 'alice bob node-10\nops admins super\n' > "$N/access"
    touch "$T/no-rule"
    apply_name
    run rename_host check
    echo "$output"
    [ "$status" -eq 0 ]
    grep -Fxq 'alice bob node-10' "$N/access"
}

@test "改名:check 拒絕完成後被替換的 Zabbix hostid" {
    apply_name
    export FAKE_ID=852
    check_failure Zabbix
}

assert_atomic_edit() {
    export FAIL_PATH="$1" PYTHONPATH="$T"
    cp "$1" "$T/saved"
    cat > "$T/sitecustomize.py" <<'PY'
import os, sys
target = os.environ["FAIL_PATH"]
def inject(event, args):
    if event == "open" and args[0] == target and args[2] & os.O_TRUNC:
        kind = "truncate"
    elif event == "os.rename" and args[1] == target:
        kind = "rename"
    else:
        return
    with open(os.environ["T"] + "/fault", "w") as f:
        f.write(kind)
    raise OSError("simulated write failure")
sys.addaudithook(inject)
PY
    run apply_name
    [ "$status" -ne 0 ]
    cmp "$T/saved" "$1"
    grep -qx rename "$T/fault"
}

@test "改名:repo 暫存檔換名失敗保留未提交的原文" {
    echo draft >> "$G/node-1"
    assert_atomic_edit "$G/node-1"
}

@test "改名:LOCAL_FILES 暫存檔換名失敗保留原文" {
    assert_atomic_edit "$HOME/readme"
}

@test "改名:known_hosts 暫存檔換名失敗保留現行金鑰" {
    assert_atomic_edit "$HOME/.ssh/known_hosts"
}

@test "改名:known_hosts.old 暫存檔換名失敗保留原文" {
    assert_atomic_edit "$HOME/.ssh/known_hosts.old"
}

@test "改名:有進度且 DHCP 新舊兩筆身分相同時交給 add-host 接續" {
    touch "$T/stop-network"
    run apply_name
    [ "$status" -ne 0 ]
    [ -f "$STATE" ]
    rm "$T/stop-network"
    touch "$T/dual"
    sed -i -E 's/\[(\{.*\})\]/[\1,\1]/;s/node-1/node-2/2' "$N/nm.conf"
    grep -q node-1 "$N/nm.conf"
    grep -q node-2 "$N/nm.conf"
    run apply_name
    [ "$status" -eq 0 ]
    [ "$(grep -cx network "$T/events")" = 1 ]
    [ "$(grep -o node-2 "$N/nm.conf" | wc -l)" = 1 ]
    assert_done
}

@test "改名:check 拒絕只剩 Host 而遺失原有 SSH 身分設定" {
    echo 'IdentityFile ~/.ssh/test-key' >> "$HOME/config"
    apply_name
    sed -i '/IdentityFile/d' "$HOME/config"
    check_failure "$HOME/config"
}

dns_unavailable() {
    check_failure "NAS DNS"
    [[ "$output" == *"無法檢查:NAS DNS"* ]]
}

@test "改名:check 未設 DNS_SERVER 時無法檢查 NAS DNS" {
    dns_fixture
    sed -i '/^DNS_SERVER=/d' "$T/add.conf"
    dns_unavailable
}

@test "改名:check 舊名回 SERVFAIL 不能當作 NXDOMAIN" {
    dns_fixture
    export OLD_RCODE=SERVFAIL
    dns_unavailable
}

@test "改名:check 舊名回 REFUSED 不能當作 NXDOMAIN" {
    dns_fixture
    export OLD_RCODE=REFUSED
    dns_unavailable
}

@test "改名:check 未設 SSH_CONF 不可略過" {
    apply_name
    sed -i '/^SSH_CONF=/d' "$T/add.conf"
    run rename_host check
    [ "$status" -ne 0 ]
    [[ "$output" == *SSH_CONF* ]]
}

@test "改名:check 無狀態檔時拒絕空白 access" {
    apply_name
    rm "$STATE"
    : > "$N/access"
    check_failure "$N/access"
}

@test "改名:check 無狀態檔時四種舊名都已移除且新名有金鑰即可通過" {
    apply_name
    rm "$STATE"
    before="$(snapshot)"
    run rename_host check
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$STATE" ]
    [ "$(snapshot)" = "$before" ]
    for name in node-1 node-1.lab.example ip.lab.node-1 lab.node-1; do
        echo "$name ssh-ed25519 AAAAalice" >> "$HOME/.ssh/known_hosts"
        check_failure known_hosts
        cp "$T/expected" "$HOME/.ssh/known_hosts"
    done
    sed -i '1d' "$HOME/.ssh/known_hosts" "$HOME/.ssh/known_hosts.old"
    check_failure known_hosts
}

@test "改名:NAS DNS 原本只有 FQDN 時同一行補別名，重跑和 check 都成功" {
    echo '192.0.2.21 node-1.lab.example' > "$N/dns"
    apply_name
    [ "$(cat "$N/dns")" = '192.0.2.21 node-2.lab.example ip.lab.node-2' ]
    before="$(snapshot)"
    : > "$T/events"
    : > "$T/log/calls"
    run apply_name
    echo "$output"
    [ "$status" -eq 0 ]
    no_changes
    run rename_host check
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "改名:check 拒絕改名前已有的 NAS DNS 別名消失" {
    apply_name
    sed -i 's/ ip.lab.node-2$//' "$N/dns"
    check_failure "NAS DNS"
}

@test "改名:check 多筆 PTR 其中一筆為新名 FQDN 即通過" {
    dns_fixture
    export PTR=$'other.lab.example.\nnode-2.lab.example'
    rename_host check
}

@test "改名:HOSTS_LIST 原本沒有這台時不新增，check 也通過" {
    echo 'node-3 lab.node-3' > "$HOME/list"
    apply_name
    [ "$(cat "$HOME/list")" = 'node-3 lab.node-3' ]
    rename_host check
}

@test "改名:setup done 但 host created: 其他主機仍算失敗" {
    touch "$T/created"
    export CREATED_HOST=node-10
    run apply_name
    [ "$status" -ne 0 ]
    grep -qx start "$T/events"
    [[ "$output" == *"host created: node-10"* ]]
    [ -f "$G/node-1" ]
}

@test "改名:ADD_HOST 與同一 repo 的 network/add-host.sh 內容不同時修改前停下" {
    echo '# different version' >> "$T/bin/add-host"
    before="$(snapshot)"
    run apply_name
    [ "$status" -ne 0 ]
    [ ! -e "$STATE" ]
    no_changes
}

@test "B8-1 check 拒絕新舊 FQDN 同時出現在 PTR" {
    dns_fixture
    export PTR=$'node-1.lab.example.\nnode-2.lab.example'
    check_failure "NAS DNS"
}

@test "B8-2 check 有狀態檔且原本無命中規則時仍拒絕空白 access" {
    printf 'ops admins super\nalice bob node-10\n' > "$N/access"
    touch "$T/no-rule"
    apply_name
    python3 -c 'import json,sys; assert json.load(open(sys.argv[1]))["access"] == []' "$STATE"
    rename_host check
    : > "$N/access"
    check_failure access
}

@test "B8-3 check 拒絕 API 和設定已改名但 zabbix-setup 仍 pending" {
    sed -i '1d' "$HOME/.ssh/known_hosts" "$HOME/.ssh/known_hosts.old"
    : > "$HOME/readme"
    touch "$T/interrupt"
    run bash "$ROOT/onboard/rename-host.sh" here node-1 node-2 --config "$CONF" --yes
    [ "$status" -ne 0 ]
    grep -qx node-2 "$N/zabbix"
    grep -Fq 'host: node-2' "$N/nodes.yml"
    grep -Fq 'node-2|node-10' "$N/access"
    python3 -c 'import json,sys; assert "zabbix-setup" in json.load(open(sys.argv[1]))["pending"]' "$STATE"
    rm "$T/interrupt"
    before="$(snapshot)"
    run bash "$ROOT/onboard/rename-host.sh" check node-1 node-2 --config "$CONF"
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(snapshot)" = "$before" ]
}

missing_zabbix_peer() {
    mkdir "$T/api"
    echo fake > "$N/secrets/admin_password"
    printf -- "- targets: ['node-10.lab.example:9100']\n  labels: {host: node-10}\n" >> "$N/nodes.yml"
}

@test "N10 setup 前以 host.get 查出 nodes.yml 的 node-10 不存在，說明並停止" {
    missing_zabbix_peer
    touch "$T/created"
    export CREATED_HOST=node-10
    run apply_name
    echo "$output"
    [ "$status" -ne 0 ]
    if calls | grep -F "docker start -a zabbix-setup"; then false; fi
    [[ "$output" == *node-10* ]]
    assert_peer_queried
}

assert_peer_queried() {
    python3 - "$T/api"/calls.* <<'PY'
import json, sys
queries = [c["params"] for path in sys.argv[1:] for c in json.load(open(path))["calls"]
           if c["method"] == "host.get"]
assert any("host" not in q.get("filter", {}) or "node-10" in q["filter"]["host"] for q in queries), queries
PY
}

@test "N12 只有萬用字元的 ssh 設定完成改名後可重跑且不修改" {
    printf 'Host lab.node-*\n    User alice\n    IdentityFile ~/.ssh/lab\n' > "$HOME/config"
    cp "$HOME/config" "$T/wildcard"
    apply_name
    cmp "$T/wildcard" "$HOME/config"
    : > "$T/events"
    : > "$T/log/calls"
    before="$(snapshot)"
    run apply_name
    echo "$output"
    [ "$status" -eq 0 ]
    no_changes
}

@test "N13 root 包裝呼叫 hostname.sh 後保留 127.0.1.1 其他別名" {
    echo '127.0.1.1 node-1 node-1.lab.example service-alias node-10' > "$R/etc/hosts"
    apply_name
    grep -qx hostname "$T/events"
    awk '$1 == "127.0.1.1" {$1=$1; print}' "$R/etc/hosts" |
        grep -Fxq '127.0.1.1 node-2 node-2.lab.example service-alias node-10'
}

@test "N14 追蹤檔案的上層目錄是符號連結時不得修改 repo 外檔案" {
    mkdir "$T/outside"
    echo node-1 > "$T/outside/hosts.md"
    ln -s "$T/outside" "$G/docs"
    run apply_name
    grep -qx node-1 "$T/outside/hosts.md"
    [ "$status" -ne 0 ]
}

@test "N14 --repo 本身是符號連結時不得改動連結目標" {
    ln -s "$G" "$T/link"
    G="$T/link"
    run apply_name
    grep -Fxq 'node-1 node-10' "$T/docs/node-1"
    [ "$status" -ne 0 ]
}

@test "N14 --repo 的上層目錄是符號連結時不得改動連結目標" {
    mkdir "$T/outside"
    mv "$G" "$T/outside/docs"
    ln -s "$T/outside" "$T/link"
    G="$T/link/docs"
    run apply_name
    grep -Fxq 'node-1 node-10' "$T/outside/docs/node-1"
    [ "$status" -ne 0 ]
}

blocked_probe() {
    before="$(snapshot)"
    run apply_name
    [ "$status" -ne 0 ]
    grep -qx 'probe node-2' "$T/events"
    no_changes
}

@test "N15 新名由其他 IP 廣播時在任何修改前停止" {
    export PROBE_IP=192.0.2.99
    blocked_probe
    [[ "$output" == *node-2.local*192.0.2.99* ]]
}

@test "N15 新名由本機 IP 廣播時先探測再繼續改名" {
    export PROBE_IP=192.0.2.21
    apply_name
    [[ "$(tr '\n' ' ' < "$T/events")" == *"probe node-2 "*"network "* ]]
}

@test "N15 探測失敗時不改 DHCP、DNS、主機與 Zabbix" {
    touch "$T/probe-fail"
    blocked_probe
}

@test "B9-1 check 拒絕 PTR 同時含新名 FQDN 與 HOSTS_PREFIX 舊別名" {
    dns_fixture
    export PTR=$'node-2.lab.example.\nip.lab.node-1'
    check_failure "NAS DNS"
}

access_fixture() {
    printf 'ops admins super\nteam users node-1\n' > "$N/access"
    apply_name
    [ -s "$STATE" ]
    rename_host check
}

@test "B9-2 check 拒絕 access 同一命中行的權限名稱被替換" {
    access_fixture
    sed -i '2s/^team /other /' "$N/access"
    check_failure access
}

@test "B9-2 check 拒絕 access 同一命中行的 LDAP 群組被替換" {
    access_fixture
    sed -i '2s/ users / other /' "$N/access"
    check_failure access
}

@test "B9-2 check 拒絕 access 同一命中行新增 dashboard 權限" {
    access_fixture
    sed -i '2s/$/ dashboard/' "$N/access"
    check_failure access
}

@test "B9-2 check 拒絕 access 唯一的 super 規則被註解" {
    access_fixture
    sed -i '1s/^/# /' "$N/access"
    check_failure access
}

mount_mismatch() {
    run apply_name
    echo "$output"
    [ "$status" -ne 0 ]
    grep -qx node-1 "$N/zabbix"
    if grep -Ex 'update|start' "$T/events"; then false; fi
    [[ "$output" == *"$1"* ]]
}

@test "B9-3 setup 掛載另一份 nodes.yml 時在 host.update 前停止" {
    export MOUNT_NODES="$N/stale-nodes.yml"
    cp "$N/nodes.yml" "$MOUNT_NODES"
    mount_mismatch nodes
}

@test "B9-3 setup 掛載另一份 access 時在 host.update 前停止" {
    export MOUNT_ACCESS="$N/stale-access"
    cp "$N/access" "$MOUNT_ACCESS"
    mount_mismatch access
}

interrupt_hostname() {
    echo '127.0.1.1 node-1 node-1.lab.example service-alias node-10' > "$R/etc/hosts"
    echo '127.0.1.1 unrelated' > "$R/etc/hosts.bak-$(date +%Y%m%d)"
    touch "$T/cut-hostname"
    run apply_name
    echo "$output"
    [ "$status" -ne 0 ]
    grep -qx node-2 "$R/etc/hostname"
    grep -Fxq '127.0.1.1 node-2' "$R/etc/hosts"
    rm "$T/cut-hostname"
}

@test "B9-4 呼叫 hostname.sh 前狀態檔已保存 127.0.1.1 別名" {
    interrupt_hostname
    grep -Fq service-alias "$T/state-before-hostname"
    grep -Fq node-10 "$T/state-before-hostname"
    grep -Eq 'node-[12][.]lab[.]example' "$T/state-before-hostname"
}

@test "B9-4 hostname.sh 改完即中斷，重跑補回 FQDN 與其他別名" {
    interrupt_hostname
    apply_name
    awk '$1 == "127.0.1.1" {$1=$1; print}' "$R/etc/hosts" |
        grep -Fxq '127.0.1.1 node-2 node-2.lab.example service-alias node-10'
}

@test "改名：DNS 改完後中斷、巨集又被寫回舊名時，重跑先改回保留 IP 再更新 Zabbix 主機" {
    interrupt_hostname
    echo node-1.lab.example > "$N/exporter"
    : > "$T/events"
    apply_name
    [[ "$(sed '/^update$/q' "$T/events" | tr '\n' ' ')" == *"exporter "*"update " ]]
    grep -Fxq node-2.lab.example "$N/exporter"
}

@test "B9-5 新名不再符合 SSH 萬用字元時在呼叫網路修改前停止且不修改" {
    printf 'Host lab.node-1*\n    User alice\n    IdentityFile ~/.ssh/lab\n    HostKeyAlias lab-key\n' > "$HOME/config"
    touch "$T/ssh-wildcard"
    before="$(snapshot)"
    run apply_name
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"ssh -G"* ]]
    no_changes
}

@test "B9-6 兩份 known_hosts 改寫帶 port 的舊名與別名，保留金鑰和註解" {
    for file in "$HOME/.ssh/known_hosts"{,.old}; do
        echo '[node-1]:2222 ssh-ed25519 AAAAport node-1' >> "$file"
        echo '[lab.node-1]:2222,[ip.lab.node-1]:2222,[node-1.lab.example]:2222 ssh-ed25519 AAAAport' >> "$file"
    done
    echo '[node-2]:2222 ssh-ed25519 AAAAport node-1' >> "$T/expected"
    echo '[lab.node-2]:2222,[ip.lab.node-2]:2222,[node-2.lab.example]:2222 ssh-ed25519 AAAAport' >> "$T/expected"
    apply_name
    cmp "$T/expected" "$HOME/.ssh/known_hosts"
    cmp "$T/expected" "$HOME/.ssh/known_hosts.old"
}

@test "B9-6 check 拒絕 known_hosts 殘留帶 port 的舊名" {
    dns_fixture
    echo '[node-1]:2222 ssh-ed25519 AAAAport' >> "$HOME/.ssh/known_hosts"
    check_failure known_hosts
}

@test "B9-6 check 拒絕 known_hosts.old 殘留帶 port 的舊別名" {
    dns_fixture
    echo '[lab.node-1]:2222 ssh-ed25519 AAAAport' >> "$HOME/.ssh/known_hosts.old"
    check_failure known_hosts.old
}

reject_missing_peer() {
    missing_zabbix_peer
    before="$(snapshot)"
    run rename_host here "$@"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *node-10* ]]
    assert_peer_queried
    no_changes
}

@test "P1 nodes.yml 其他主機不存在於 Zabbix 時在 preflight 停止且不修改" {
    reject_missing_peer --yes
}

@test "P1 dry-run 也要報出 nodes.yml 缺少的 Zabbix 主機且不修改" {
    reject_missing_peer --dry-run
}

@test "P2 --repo 第二個 git mv 目的地已存在時整份 repo 維持原樣" {
    echo 'see node-1' > "$G/node-1.md"
    echo 'keep this document' > "$G/node-2.md"
    cp -a "$G" "$T/repo-before"
    run apply_name
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *node-2.md* ]]
    diff -r "$T/repo-before" "$G"
    if grep -qx mv "$T/events"; then false; fi
}

explicit_access_fixture() {
    printf 'ops admins super\nteam users -\nother guests -\n' > "$N/access"
    sed -i 's/host: node-1,/host: node-1, access: team,/' "$N/nodes.yml"
    touch "$T/no-rule"
}

change_explicit_access() {
    case "$1" in
        label) sed -i 's/access: team/access: other/' "$N/nodes.yml" ;;
        name) sed -i 's/^team /spare /' "$N/access" ;;
        pattern) sed -i 's/^team users -$/team users box-.*/' "$N/access" ;;
        group) sed -i 's/^team users -$/team guests -/' "$N/access" ;;
        dashboard) sed -i 's/^team users -$/team users - dashboard/' "$N/access" ;;
    esac
}

reject_explicit_access_resume() {
    explicit_access_fixture
    touch "$T/interrupt"
    run apply_name
    [ "$status" -ne 0 ]
    grep -qx node-2 "$N/zabbix"
    grep -Fq 'access: team' "$N/nodes.yml"
    python3 -c 'import json,sys; assert "zabbix-setup" in json.load(open(sys.argv[1]))["pending"]' "$STATE"
    rm "$T/interrupt"
    : > "$T/events"
    change_explicit_access "$1"
    run apply_name
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *access* ]]
    if grep -qx start "$T/events"; then false; fi
}

reject_explicit_access_check() {
    explicit_access_fixture
    apply_name
    [ -s "$STATE" ]
    rename_host check
    change_explicit_access "$1"
    check_failure access
}

@test "B10-2 labels.access 改指另一權限時續跑在 setup 前停止" {
    reject_explicit_access_resume label
}

@test "B10-2 明確授權行的群組改變時續跑在 setup 前停止" {
    reject_explicit_access_resume group
}

@test "B10-2 明確授權行新增 dashboard 時續跑在 setup 前停止" {
    reject_explicit_access_resume dashboard
}

@test "B10-2 check 拒絕 labels.access 改指另一權限" {
    reject_explicit_access_check label
}

@test "B10-2 check 拒絕明確授權行的群組改變" {
    reject_explicit_access_check group
}

@test "B10-2 check 拒絕明確授權行新增 dashboard" {
    reject_explicit_access_check dashboard
}

@test "B10-2 明確授權行改名時續跑在 setup 前停止" {
    reject_explicit_access_resume name
}

@test "B10-2 check 拒絕明確授權行改名" {
    reject_explicit_access_check name
}

@test "B10-2 明確授權行改成仍不命中的正規式時續跑在 setup 前停止" {
    reject_explicit_access_resume pattern
}

@test "B10-2 check 拒絕明確授權行改成仍不命中的正規式" {
    reject_explicit_access_check pattern
}

@test "B10-3 主設定萬用字元失效，只有代入預演站點檔才會改變 User，網路修改前停止" {
    touch "$T/ssh-wildcard"
    export SSH_MAIN="$HOME/.ssh/config"
    printf 'Host lab.node-1*\n    User alice\nHost *\n    Include %s/site.inc\nHost *\n    User alice\n' "$HOME/.ssh" > "$SSH_MAIN"
    printf 'Include %s/config\n' "$HOME" > "$HOME/.ssh/site.inc"
    printf 'Host lab.node-1\n    User bob\n' > "$HOME/config"
    # 舊名先命中 alice，新名目前也落在 alice。站點改名後新名會先命中 bob。
    ssh -G lab.node-1 | grep -qx 'user alice'
    ssh -G lab.node-2 | grep -qx 'user alice'
    before="$(snapshot)"
    run apply_name
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"ssh -G"* ]]
    no_changes
}

@test "B10-4 有狀態檔且新名明文遺失時，舊名雜湊仍命中原金鑰也不能通過 check" {
    keys="$HOME/.ssh/known_hosts"
    ssh-keygen -q -t ed25519 -N '' -C test -f "$T/key"
    printf 'node-1 %s\n' "$(cat "$T/key.pub")" > "$T/hash"
    ssh-keygen -H -f "$T/hash"
    grep -q '^|1|' "$T/hash"
    sed -i '1s/^node-1,//' "$keys"
    cat "$T/hash.old" "$T/hash" >> "$keys"
    sed '1s/node-1/node-2/g;1s/alice@node-2/alice@node-1/;s/^node-1 /node-2 /' "$keys" > "$T/expected"
    apply_name
    [ -s "$STATE" ]
    rename_host check
    ssh-keygen -F node-2 -f "$keys" | grep -F "$(cat "$T/key.pub")"
    sed -i '/^node-2 /d' "$keys"
    ssh-keygen -F node-1 -f "$keys" | grep '^|1|' | grep -F "$(cat "$T/key.pub")"
    run ssh-keygen -F node-2 -f "$keys"
    [ "$status" -eq 1 ]
    check_failure known_hosts
}

@test "B10-5 同批 git mv 兩個來源指向同一目的地，preflight 停止且整份 repo 不變" {
    rm "$G/node-1"
    mkdir -p "$G/node-1/node-2" "$G/node-2/node-1"
    echo 'first node-1' > "$G/node-1/node-2/x"
    echo 'second node-1' > "$G/node-2/node-1/x"
    cp -a "$G" "$T/repo-before"
    before="$(snapshot)"
    run apply_name
    echo "$output"
    [ "$status" -ne 0 ]
    diff -r "$T/repo-before" "$G"
    no_changes
}

reject_nas_answer() {
    before="$(snapshot)"
    run apply_name
    echo "$output"
    [ "$status" -ne 0 ]
    calls | grep '^dig ' | grep -F '@192.0.2.53 ' | grep -F "$1"
    no_changes
}

@test "B10-6 onboard 新 FQDN 在 NAS DNS 指到其他 IP，網路修改前停止" {
    export FQDN_IP=192.0.2.99
    reject_nas_answer node-2.lab.example
}

@test "B10-6 onboard 新別名在 NAS DNS 指到其他 IP，網路修改前停止" {
    export ALIAS_IP=192.0.2.99
    reject_nas_answer ip.lab.node-2
}

rename_hash_only() {
    local keys="$HOME/.ssh/$1"
    ssh-keygen -q -t ed25519 -N '' -C test -f "$T/key"
    printf 'node-1 %s\n' "$(cat "$T/key.pub")" > "$T/hash"
    ssh-keygen -H -f "$T/hash"
    sed -i '1s/^node-1,//' "$keys"
    cat "$T/hash" >> "$keys"
    ssh-keygen -F node-1 -f "$keys" | grep '^|1|' | grep -F "$(cat "$T/key.pub")"
    sed '1s/^node-2,//' "$T/expected" > "$T/hash-expected"
    cat "$T/hash" >> "$T/hash-expected"
    if [ "$1" = known_hosts ]; then cp "$T/hash-expected" "$T/expected"; fi
    apply_name
    assert_done
    cmp "$T/hash-expected" "$keys"
    run rename_host check
    echo "$output"
    [ "$status" -eq 0 ]
    cmp "$T/hash-expected" "$keys"
    printf 'node-2 %s\n' "$(cat "$T/key.pub")" > "$T/extra"
    ssh-keygen -H -f "$T/extra"
    cat "$T/extra" >> "$keys"
    check_failure "$1"
}

prepare_key_roundtrip() {
    mkdir -p "$R/etc/ssh"
    ssh-keygen -q -t ecdsa -N '' -C test -f "$T/key"
    cp "$T/key.pub" "$R/etc/ssh/ssh_host_ecdsa_key.pub"
    printf 'ip.lab.node-1 %s\n' "$(cat "$T/key.pub")" > "$T/hash"
    ssh-keygen -H -f "$T/hash"
    tee -a "$HOME/.ssh/known_hosts" "$T/expected" < "$T/hash" >> "$T/original-keys"
    apply_name
    cmp "$T/expected" "$HOME/.ssh/known_hosts"
    ssh-keygen -F ip.lab.node-1 -f "$HOME/.ssh/known_hosts" | grep -v '^#' | cmp "$T/hash" -
    sed -i 's/node-1/node-temp/g;s/node-2/node-1/g;s/node-temp/node-2/g' \
        "$ROOT/onboard/hostname.sh" "$ROOT/onboard/mdns.sh" "$T/bin/"{add-host,docker,dig}
    cp "$T/bin/add-host" "$ROOT/network/add-host.sh"
    STATE="$T/backups/rename-host/node-2-node-1.state"
    export BACKUP="$T/backups/20260101-010102-rename-node-2-731"
    : > "$T/events"
    : > "$T/log/calls"
}

rename_back() {
    bash "$ROOT/onboard/rename-host.sh" "$1" node-2 node-1 --config "$CONF" --yes
}

@test "改名預演：只用基準金鑰驗證額外公鑰的 SSH 探測" {
    mkdir -p "$R/etc/ssh"
    echo "ssh-ed25519 AAAAextra" > "$R/etc/ssh/ssh_host_ed25519_key.pub"
    echo "node-2 ssh-ed25519 AAAAextra" >> "$HOME/.ssh/known_hosts"
    before="$(snapshot)"
    apply_name --dry-run --user ops
    [ "$(cat "$T/probe-keys")" = "rename-host-baseline ssh-ed25519 AAAAalice" ]
    calls | grep -F "ssh_host_*_key.pub" | grep -F -- "-l ops"
    no_changes
}

@test "改名預演：目的地 [node-2]:2222 多出的金鑰須用 2222 埠及該埠的基準金鑰探測" {
    mkdir -p "$R/etc/ssh"
    export RESPONDER_KEY="ssh-ed25519 AAAAport"
    echo "[node-1]:2222 $RESPONDER_KEY" >> "$HOME/.ssh/known_hosts"
    echo "[node-2]:2222 ssh-ed25519 AAAAextra" >> "$HOME/.ssh/known_hosts"
    echo "ssh-ed25519 AAAAextra" > "$R/etc/ssh/ssh_host_ed25519_key.pub"
    apply_name --dry-run
    [ "$(cat "$T/probe-keys")" = "rename-host-baseline $RESPONDER_KEY" ]
    calls | grep -F "ssh_host_*_key.pub" | grep -F -- " -p 2222 "
}

@test "改名續跑：目的地金鑰屬於回應 IP 的別台主機時停下" {
    echo node-1 > "$R/etc/peer.conf"
    run apply_name
    [ "$status" -ne 0 ]
    grep -qx node-2 "$N/dhcp"
    [ ! -e "$T/probe-keys" ]
    rm "$R/etc/peer.conf"
    mkdir -p "$R/etc/ssh"
    export RESPONDER_KEY="ssh-ed25519 AAAAother"
    echo "$RESPONDER_KEY" > "$R/etc/ssh/ssh_host_ed25519_key.pub"
    echo "node-2 $RESPONDER_KEY" >> "$HOME/.ssh/known_hosts"
    before="$(snapshot)"
    run apply_name
    [ "$status" -ne 0 ]
    [[ "$output" == *known_hosts*金鑰不同* ]]
    [ "$(cat "$T/probe-keys")" = "rename-host-baseline ssh-ed25519 AAAAalice" ]
    [ "$(snapshot)" = "$before" ]
}

@test "改名：目的地有額外公鑰但該名稱沒有基準金鑰時不探測就停下" {
    mkdir -p "$R/etc/ssh"
    echo "ssh-ed25519 AAAAalice" > "$R/etc/ssh/ssh_host_ed25519_key.pub"
    sed -i '1s/^node-1,//' "$HOME/.ssh/known_hosts"
    echo "node-2 ssh-ed25519 AAAAalice" >> "$HOME/.ssh/known_hosts"
    before="$(snapshot)"
    run apply_name
    [ "$status" -ne 0 ]
    [[ "$output" == *known_hosts*金鑰不同* ]]
    if calls | grep -F "ssh_host_*_key.pub"; then false; fi
    no_changes
}

@test "改名：目的地多出 @revoked 或 @cert-authority 同鑰列時停下" {
    mkdir -p "$R/etc/ssh"
    echo "ssh-ed25519 AAAAalice" > "$R/etc/ssh/ssh_host_ed25519_key.pub"
    for marker in @revoked @cert-authority; do
        cp "$T/original-keys" "$HOME/.ssh/known_hosts"
        echo "$marker node-2 ssh-ed25519 AAAAalice" >> "$HOME/.ssh/known_hosts"
        before="$(snapshot)"
        run apply_name
        [ "$status" -ne 0 ]
        [[ "$output" == *known_hosts*金鑰不同* ]]
        [ ! -e "$STATE" ]
        no_changes
    done
}

@test "改名後改回：舊名雜湊列符合主機公鑰時保留原列，改回與 check 都成功" {
    prepare_key_roundtrip
    rename_back here
    rename_back check
    rm "$STATE"
    rename_back check
    cmp "$T/original-keys" "$HOME/.ssh/known_hosts"
    rm "$R/etc/ssh/ssh_host_ecdsa_key.pub"
    run rename_back check
    [ "$status" -ne 0 ]
    [[ "$output" == *known_hosts*金鑰不同* ]]
}

@test "改名後改回：舊名雜湊列是別台的金鑰時停下且不修改" {
    prepare_key_roundtrip
    ssh-keygen -q -t ecdsa -N '' -C test -f "$T/other"
    cp "$T/other.pub" "$R/etc/ssh/ssh_host_ecdsa_key.pub"
    before="$(snapshot)"
    run rename_back here
    [ "$status" -ne 0 ]
    [[ "$output" == *known_hosts*金鑰不同* ]]
    [ ! -e "$STATE" ]
    no_changes
}

@test "B11-3 known_hosts 舊名僅有雜湊列，改名保留原列且 check 成功，新名多出雜湊金鑰才拒絕" {
    rename_hash_only known_hosts
}

@test "B11-3 known_hosts.old 舊名僅有雜湊列，改名保留原列且 check 成功，新名多出雜湊金鑰才拒絕" {
    rename_hash_only known_hosts.old
}

reject_nested_destinations() {
    rm "$G/node-1"
    mkdir -p "$G/$(dirname "$1")" "$G/$(dirname "$2")"
    echo 'first node-1' > "$G/$1"
    echo 'second node-1' > "$G/$2"
    cp -a "$G" "$T/repo-before"
    before="$(snapshot)"
    run apply_name
    echo "$output"
    [ "$status" -ne 0 ]
    diff -r "$T/repo-before" "$G"
    no_changes
}

@test "B11-4 同批 git mv 前一目的地是後一目的地的父路徑，preflight 停止且整份 repo 不變" {
    reject_nested_destinations node-1/node-2/x node-2/node-1/x/y
}

@test "B11-4 同批 git mv 後一目的地是前一目的地的父路徑，preflight 停止且整份 repo 不變" {
    reject_nested_destinations node-1/node-2/x/y node-2/node-1/x
}

@test "C1 check 遇到 NAS DNS 快取尚未更新時等到快取過期再判定" {
    apply_name
    echo 1 > "$T/stale-alias"
    sed -i 's/^DNS_WAIT=.*/DNS_WAIT=4/' "$CONF"
    run rename_host check
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"NAS DNS 快取"* ]]
    [[ "$output" == *"OK NAS DNS"* ]]
}

@test "C1 check 等到 DNS_WAIT 仍未更新才回報 NAS DNS 失敗" {
    apply_name
    echo 99 > "$T/stale-alias"
    sed -i 's/^DNS_WAIT=.*/DNS_WAIT=1/' "$CONF"
    check_failure "NAS DNS"
}

@test "C2 主機沒裝 mDNS 時改名不安裝，只探測名稱衝突，check 略過 mDNS" {
    touch "$T/no-avahi"
    run apply_name
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'probe node-2' "$T/events"
    if grep -qx mdns "$T/events"; then false; fi
    [ "$(cat "$R/mdns")" = node-1 ]
    run rename_host check
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"略過 mDNS"* ]]
}

pristine() {
    mkdir -p "$T/pristine"
    for d in "$HOME" "$N" "$R" "$G"; do cp -a "$d" "$T/pristine/$(basename "$d")"; done
}

restore_pristine() {
    for d in "$HOME" "$N" "$R" "$G"; do
        rm -rf "$d"
        cp -a "$T/pristine/$(basename "$d")" "$d"
    done
}

reverse_done() {
    python3 - "$STATE" "$T/backups/rename-host/node-2-node-1.state" "${1:-}" <<'PY2'
import json, os, sys
s = json.load(open(sys.argv[1]))
s["old"], s["new"] = s["new"], s["old"]
if sys.argv[3]:
    s["hostid"] = sys.argv[3]
fd = os.open(sys.argv[2], os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
os.write(fd, json.dumps(s).encode())
os.close(fd)
PY2
    touch -d '-1 minute' "$STATE"
}

reverse_mac() {
    python3 - "$T/backups/rename-host/node-2-node-1.state" <<'PY2'
import json, sys
s = json.load(open(sys.argv[1]))
s["mac"] = "02:00:00:00:01:09"
open(sys.argv[1], "w").write(json.dumps(s))
PY2
}

superseded_fixture() {
    pristine
    apply_name
    restore_pristine
    reverse_done
    cp "$STATE" "$T/done-state"
    : > "$T/events"
}

keeps_done_state() {
    echo "$output"
    [ "$status" -ne 0 ]
    cmp "$STATE" "$T/done-state"
    if grep -qx network "$T/events"; then false; fi
}

@test "C3 改名後改回、再改一次：自動清除舊的完成紀錄並重新改名" {
    pristine
    apply_name
    assert_done
    restore_pristine
    reverse_done
    : > "$T/events"
    run apply_name
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"清除舊的完成紀錄"* ]]
    grep -qx network "$T/events"
    grep -qx hostname "$T/events"
    assert_done
    [ "$(cat "$R/etc/hostname")" = node-2 ]
    [ -f "$T/backups/rename-host/node-2-node-1.state" ]
    run rename_host check
    [ "$status" -eq 0 ]
    : > "$T/events"
    run apply_name
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" != *"清除舊的完成紀錄"* ]]
    if grep -qx network "$T/events"; then false; fi
}

@test "C7 改回後再改名：預檢失敗時保留舊的完成紀錄" {
    superseded_fixture
    export ALIAS_IP=192.0.2.99
    run apply_name
    keeps_done_state
}

@test "C7 改回後再改名：沒有確認就停時保留舊的完成紀錄" {
    superseded_fixture
    run rename_host here < /dev/null
    keeps_done_state
}

@test "C7 改回後再改名：改回紀錄 MAC 不同時不清除" {
    superseded_fixture
    reverse_mac
    run apply_name
    keeps_done_state
}

@test "C7 改回後再改名：DHCP 現況與完成紀錄不符時不清除" {
    superseded_fixture
    sed -i s/01:01/01:09/ "$N/nm.conf"
    run apply_name
    keeps_done_state
}

@test "C7 改回後再改名：預演成功且不動完成紀錄" {
    superseded_fixture
    run rename_host here --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    cmp "$STATE" "$T/done-state"
    if grep -qx network "$T/events"; then false; fi
}

@test "C7 無關的反向紀錄格式不符時不影響改名與重跑" {
    mkdir -p "$T/backups/rename-host"
    echo '{}' > "$T/backups/rename-host/node-2-node-1.state"
    chmod 644 "$T/backups/rename-host/node-2-node-1.state"
    apply_name
    assert_done
    run apply_name
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "C8 副檔名等於新名時檔名與引用一致" {
    echo x > "$G/node-1.node-2"
    echo 'see node-1.node-2' > "$G/node-1"
    run apply_name
    [ "$status" -eq 0 ]
    [ -f "$G/node-2.node-2" ]
    grep -Fxq 'see node-2.node-2' "$G/node-2"
}

@test "C7 反向紀錄缺少 hostid 時不影響重跑" {
    apply_name
    python3 - "$STATE" "$T/backups/rename-host/node-2-node-1.state" <<'PY2'
import json, os, sys
s = json.load(open(sys.argv[1]))
s["old"], s["new"] = s["new"], s["old"]
del s["hostid"]
fd = os.open(sys.argv[2], os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
os.write(fd, json.dumps(s).encode())
os.close(fd)
PY2
    touch -d '-1 minute' "$STATE"
    run apply_name
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "C7 同一台改回時換過 IP，仍清除舊的完成紀錄並重新改名" {
    superseded_fixture
    python3 - "$T/backups/rename-host/node-2-node-1.state" <<'PY2'
import json, sys
s = json.load(open(sys.argv[1]))
s["ip"] = "192.0.2.22"
open(sys.argv[1], "w").write(json.dumps(s))
PY2
    touch -d '+1 minute' "$T/backups/rename-host/node-2-node-1.state"
    sed -i s/192.0.2.21/192.0.2.22/g "$N/nm.conf" "$N/dns"
    export FQDN_IP=192.0.2.22 ALIAS_IP=192.0.2.22
    run apply_name
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"清除舊的完成紀錄"* ]]
    grep -qx network "$T/events"
    [ "$(cat "$R/etc/hostname")" = node-2 ]
    python3 - "$STATE" <<'PY2'
import json, sys
s = json.load(open(sys.argv[1]))
assert s["status"] == "done" and s["ip"] == "192.0.2.22" and not s["pending"]
PY2
}

@test "C7 改回後再改名：Zabbix hostid 與舊完成紀錄不同時不清除" {
    superseded_fixture
    export FAKE_ID=852
    run apply_name
    keeps_done_state
}

@test "C8 保留副檔名只用在 repo 追蹤檔的檔名，其他文字照常替換與檢查" {
    echo 'alias node-2.node-1 ip.lab.node-1' > "$HOME/readme"
    run apply_name
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat "$HOME/readme")" = "alias node-2.node-2 ip.lab.node-2" ]
    echo 'left node-2.node-1' >> "$HOME/readme"
    check_failure "$HOME/readme"
}

@test "C10 DNS_WAIT 為負數或無限大時說明設定錯誤" {
    for v in -1 inf nan; do
        sed -i "s/^DNS_WAIT=.*/DNS_WAIT=$v/" "$CONF"
        run rename_host check
        [ "$status" -ne 0 ]
        [[ "$output" == *DNS_WAIT* ]]
    done
}

@test "C9 --user 可用大寫與數字帳號，check 也用同一帳號連目標主機" {
    run apply_name --user Ops01
    [ "$status" -eq 0 ]
    : > "$T/log/calls"
    run rename_host check --user Ops01
    echo "$output"
    [ "$status" -eq 0 ]
    grep -E '^ssh .*-l Ops01 .*lab\.node-[12] ' "$T/log/calls"
    if grep -E '^ssh .*lab\.node-[12] ' "$T/log/calls" | grep -v -- '-l Ops01'; then false; fi
}

@test "C10 DNS_WAIT 不是數字時說明設定錯誤" {
    sed -i 's/^DNS_WAIT=.*/DNS_WAIT=abc/' "$CONF"
    run rename_host check
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *DNS_WAIT* ]]
}

@test "C3 改回紀錄的 hostid 不同時不清除完成紀錄" {
    pristine
    apply_name
    cp "$STATE" "$T/done-state"
    restore_pristine
    reverse_done 999
    : > "$T/events"
    run apply_name
    echo "$output"
    [ "$status" -ne 0 ]
    cmp "$STATE" "$T/done-state"
    if grep -qx network "$T/events"; then false; fi
}

@test "C3 改回紀錄比完成紀錄舊時只做檢查" {
    pristine
    apply_name
    cp "$STATE" "$T/done-state"
    restore_pristine
    reverse_done
    touch -d '-1 day' "$T/backups/rename-host/node-2-node-1.state"
    : > "$T/events"
    run apply_name
    [ "$status" -ne 0 ]
    cmp "$STATE" "$T/done-state"
    if grep -qx network "$T/events"; then false; fi
}

@test "C4 檔名為「舊名.副檔名」時用 git mv 改檔名並更新引用" {
    echo node-1 > "$G/node-1.conf"
    echo 'include node-1.conf' > "$G/node-1"
    run apply_name
    echo "$output"
    [ "$status" -eq 0 ]
    grep -Eq '^git .*mv (-- )?node-1\.conf node-2\.conf$' "$T/log/calls"
    [ ! -e "$G/node-1.conf" ]
    grep -Fxq node-2 "$G/node-2.conf"
    grep -Fxq 'include node-2.conf' "$G/node-2"
}

@test "C5 第一次沒給 --repo，完成後 check 指出文件殘留並提醒第一次就要給 --repo" {
    run bash "$ROOT/onboard/rename-host.sh" here node-1 node-2 --config "$CONF" --yes
    [ "$status" -eq 0 ]
    [ "$(cat "$G/node-1")" = "node-1 node-10" ]
    run rename_host check
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"舊名仍在:$G/node-1"* ]]
    [[ "$output" == *"第一次執行就要給 --repo"* ]]
    [ "$(cat "$G/node-1")" = "node-1 node-10" ]
}

@test "C6 --user 指定主機管理帳號，只用在目標主機連線，不用在 NAS" {
    run apply_name --user ops
    echo "$output"
    [ "$status" -eq 0 ]
    grep -E '^ssh .*-l ops .*lab\.node-[12] ' "$T/log/calls"
    if grep -E '^ssh .*lab\.node-[12] ' "$T/log/calls" | grep -v -- '-l ops'; then false; fi
    if grep -E '^ssh .*-l ops .*nas-test ' "$T/log/calls"; then false; fi
    run rename_host check --user ops
    [ "$status" -eq 0 ]
}

@test "C6 --user 不合法時連線前就停" {
    run apply_name --user 'a b'
    [ "$status" -ne 0 ]
    if grep -q '^ssh ' "$T/log/calls"; then false; fi
}

stop_old_in_extension() {
    echo x > "$G/$1"
    echo "see $1" > "$G/node-1"
    cp -a "$G" "$T/repo-before"
    before="$(snapshot)"
    run apply_name
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$1"* ]]
    diff -r "$T/repo-before" "$G"
    no_changes
}

@test "C11 副檔名含舊名時在任何修改前停止" {
    stop_old_in_extension node-1.node-1
}

@test "C11 多段副檔名含舊名時在任何修改前停止" {
    stop_old_in_extension node-1.conf.node-1
}

@test "C11 副檔名含舊名的符號連結照舊略過，不擋改名" {
    ln -s node-1 "$G/node-1.node-1"
    run apply_name
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"略過連結或子模組"*node-1.node-1* ]]
}

@test "C12 repo 檔名搬移後，repo 與 LOCAL_FILES 的引用一致，點分名稱照完整名稱替換" {
    echo x > "$G/node-1.conf"
    printf 'see node-1.conf\nhost node-2.node-1.lab\n' > "$G/node-1"
    echo x > "$G/node-2.node-1"
    echo 'see node-1.conf' > "$HOME/readme"
    run apply_name
    echo "$output"
    [ "$status" -eq 0 ]
    [ -f "$G/node-2.conf" ]
    grep -Fxq 'see node-2.conf' "$G/node-2"
    grep -Fxq 'host node-2.node-2.lab' "$G/node-2"
    grep -Fxq 'see node-2.conf' "$HOME/readme"
    run rename_host check
    [ "$status" -eq 0 ]
}

@test "C13 check 拒絕新 FQDN 與別名分成兩行" {
    apply_name
    python3 - "$N/dns" <<'PY'
import sys
p = sys.argv[1]
lines = []
for line in open(p).read().splitlines():
    f = line.split()
    if "node-2.lab.example" in f and "ip.lab.node-2" in f:
        lines += [f[0] + " node-2.lab.example", f[0] + " ip.lab.node-2"]
    else:
        lines.append(line)
open(p, "w").write("\n".join(lines) + "\n")
PY
    check_failure "NAS DNS"
}
