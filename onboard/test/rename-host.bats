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
    echo node-1.lab.example > "$N/exporter"
    export BACKUP="$T/backups/20260101-010101-rename-node-1-731"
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
BACKUP_DIR=$T/backups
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
        bak="$R/etc/hosts.bak-$(date +%Y%m%d)"
        if [ ! -e "$bak" ]; then
            cp "$R/etc/hostname" "$bak" || exit 1
            echo "$bak" > "$T/hosts-backup"
        fi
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
    stub systemctl 'case "$*" in
    "is-active --quiet rsyslog") [ -f "$T/active" ] ;;
    "show rsyslog -p ActiveEnterTimestamp --value") echo "2020-01-01 00:00:00 UTC" ;;
    "restart rsyslog") echo restart >> "$T/events" ;;
    *) exit 3 ;;
esac'
    stub sudo '[ "$TTY" = yes ] || exit 1
export AS_ROOT=yes
exec "$@"'
    stub ssh 'if [ "$1" = -G ]; then echo "user alice"; exit 0; fi
export TTY=no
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
mkdir -p "$BACKUP" || exit 1
cp "$N/nm.conf" "$BACKUP/nas-nm.conf" || exit 1
echo "$BACKUP" > "$ADD_HOST_BACKUP_RECORD" || exit 1
echo "備份:$BACKUP"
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
        if [[ " $* " == *" --check "* ]]; then
            echo check >> "$T/events"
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
        grep -q node-2 "$N/nodes.yml" && grep -q node-2 "$N/access" || exit 1
        echo node-2.lab.example > "$N/exporter"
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
        for f in node-1 node-2 node-1.md node-2.md node-10.md history/audit; do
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
    if grep -Ex 'network|tty|hostname|mdns|update|start|mv' "$T/events"; then false; fi
    if calls | grep -E '^(sudo |git .* (commit|push) )'; then false; fi
}

@test "改名:先查 hostid，再改網路、known_hosts、主機、Zabbix 和 repo，只用一次 ssh -t 與 sudo" {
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

@test "改名:成功後沒有狀態檔就拒絕再次改名" {
    apply_name
    before="$(snapshot)"
    : > "$T/events"
    : > "$T/log/calls"
    touch "$T/new-only"
    run apply_name
    echo "$output"
    [ "$status" -ne 0 ]
    [ ! -e "$STATE" ]
    no_changes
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

@test "改名:網路改完即更新兩份 known_hosts 即使主機步驟失敗" {
    echo node-1 > "$R/etc/peer.conf"
    run apply_name
    [ "$status" -ne 0 ]
    grep -qx node-2 "$N/dhcp"
    [[ "$output" == *"/etc/peer.conf"* ]]
    diff -u "$T/expected" "$T/known-before-host"
    diff -u "$T/expected" "$T/old-before-host"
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
    [ ! -e "$STATE" ]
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
