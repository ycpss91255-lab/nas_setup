#!/usr/bin/env bats

load helper

setup() {
    common_setup
    export HOME="$T/home" N="$T/nas" R="$T/host" G="$T/docs"
    export ROOT="$T/src" CONF="$BATS_TEST_TMPDIR/rename-host.conf"
    mkdir -p "$HOME/.ssh" "$N/secrets" "$R/etc" "$G/.git" "$G/history" "$ROOT/onboard" "$ROOT/monitor/zabbix" "$T/conf"
    if [ -f /repo/onboard/rename-host.sh ]; then cp /repo/onboard/rename-host.sh "$ROOT/onboard/"; fi
    touch "$ROOT/monitor/zabbix/zabbix-rename-host.py"
    printf 'node-1\n' | tee "$R/etc/hostname" "$R/mdns" "$N/zabbix" > "$N/dhcp"
    printf '192.0.2.21 node-1.lab.example ip.lab.node-1\n' > "$N/dns"
    cp "$N/dns" "$HOME/hosts"
    printf 'Host lab.node-1\n' > "$HOME/config"
    printf 'node-1 lab.node-1\n' > "$HOME/list"
    printf 'node-1 node-10\n' | tee "$G/node-1" "$G/history/audit" "$G/untracked" > "$HOME/readme"
    printf 'alice bob node-1|node-10\nbob alice node-.*\n' > "$N/access"
    printf -- "- targets: ['node-1.lab.example:9100']\n  labels: {host: node-1, gpu: jetson}\n" > "$N/nodes.yml"
    cat > "$HOME/.ssh/known_hosts" <<'KEYS'
node-1,node-1.lab.example,ip.lab.node-1,lab.node-1 ssh-ed25519 AAAAalice alice@node-1
node-10 ssh-ed25519 AAAAbob
|1|AAAAAAAAAAAAAAAAAAAAAAAAAAA=|BBBBBBBBBBBBBBBBBBBBBBBBBBA= ssh-ed25519 AAAAhash
KEYS
    cp "$HOME/.ssh/known_hosts" "$HOME/.ssh/known_hosts.old"
    sed '1s/node-1/node-2/g;1s/alice@node-2/alice@node-1/' "$HOME/.ssh/known_hosts" > "$T/expected"
    cat > "$T/add.conf" <<CONF
NAS_SSH=nas-test
DOMAIN=lab.example
HOSTS_PREFIX=ip.lab
SSH_PREFIX=lab
DNS_HOSTS=$N/dns
DHCP_CONF=$N/nm.conf
DHCP_IF=eth0
HOSTS_FILE=$HOME/hosts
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
CONF
    cp "$CONF" "$T/conf/rename-host.conf"
    : > "$T/events"
    fake_host
    fake_nas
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
        echo hostname >> "$T/events"
        echo node-2 > "$R/etc/hostname" ;;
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
    check) cmp "$R/etc/hostname" "$R/mdns" ;;
    *) exit 2 ;;
esac
SH
    chmod +x "$ROOT/onboard/"*.sh
    stub hostname 'cat "$R/etc/hostname"'
    stub hostnamectl 'cat "$R/etc/hostname"'
    stub sleep 'echo sleep >> "$T/events"
exec /usr/bin/sleep "$@"'
    stub systemctl 'exit 3'
    stub sudo '[ "$TTY" = yes ] || exit 1
export AS_ROOT=yes
exec "$@"'
    stub ssh 'export TTY=no
while [[ "$1" == -* ]]; do
    case "$1" in
        -t|-tt) TTY=yes; shift ;;
        -o|-i|-p|-F|-l) shift 2 ;;
        *) shift ;;
    esac
done
target=${1#*@}
shift
case "$target" in
    nas-test) export ON_NAS=yes ;;
    node-[12]|lab.node-[12])
        [ ! -f "$T/down" ] || exit 255
        if [ -f "$T/new-only" ] && [[ "$target" == *node-1 ]]; then exit 255; fi
        [ "$TTY" = no ] || echo tty >> "$T/events"
        export RENAME_ROOT="$R" ;;
    *) exit 255 ;;
esac
exec bash -c "$*"'
}

fake_nas() {
    stub add-host '[[ "$*" == "rename node-1 node-2"* ]] || exit 2
[[ " $* " == *" --config $T/add.conf "* ]] || exit 2
[[ " $* " != *" --dry-run "* ]] || exit 0
grep -qx node-1 "$N/dhcp" || exit 0
echo network >> "$T/events"
sed -i s/node-1/node-2/g "$N/dhcp" "$N/nm.conf" "$N/dns" "$HOME/hosts" "$HOME/config" "$HOME/list"'
    stub docker '[ "$ON_NAS" = yes ] || exit 2
case "$1" in
    inspect)
        case "$*" in
            *State.Running*)
                state=false
                if [ -f "$T/busy" ]; then
                    state=true
                    [ -f "$T/stuck" ] || rm "$T/busy"
                fi
                echo "$state" >> "$T/events"
                echo "$state" ;;
            *Image*) echo fake-image ;;
            *Network*) echo fake-net ;;
            *) exit 2 ;;
        esac ;;
    run)
        [[ " $* " == *" --rm "* && "$*" == *fake-image* && "$*" == *fake-net* ]] || exit 2
        [[ "$*" == *"zabbix-rename-host.py"* && "$*" == *"node-1 node-2"* ]] || exit 2
        if [[ " $* " == *" --check "* ]]; then
            echo check >> "$T/events"
        elif grep -qx node-1 "$N/zabbix"; then
            echo update >> "$T/events"
            echo node-2 > "$N/zabbix"
        fi
        echo "host=$(cat "$N/zabbix") hostid=731" ;;
    start)
        [ "$*" = "start -a zabbix-setup" ] || exit 2
        echo start >> "$T/events"
        grep -q node-2 "$N/nodes.yml" && grep -q node-2 "$N/access" || exit 1
        [ ! -f "$T/created" ] || echo "host created: node-2"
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
        for f in node-1 node-2 history/audit; do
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
    if grep -Ex 'network|tty|hostname|mdns|update|start|mv' "$T/events"; then false; fi
    if calls | grep -E '^(sudo |git .* (commit|push) )'; then false; fi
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
    [[ "$(tr '\n' ' ' < "$T/events")" == *"check "*"network "*"tty "*"hostname "*"mdns "*"update "*"false "*"start "*"check "*"mv "* ]]
    [ "$(stat -c '%i %u %g %a' "$N/nodes.yml" "$N/access")" = "$attrs" ]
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

@test "改名:重跑可用新名連線，檔案與主機狀態不再變更" {
    apply_name
    before="$(snapshot)"
    : > "$T/events"
    : > "$T/log/calls"
    touch "$T/new-only"
    run apply_name
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(snapshot)" = "$before" ]
    grep -E '^ssh .*node-2( |$)' "$T/log/calls"
    if grep -Ex 'network|update|mv' "$T/events"; then false; fi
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
