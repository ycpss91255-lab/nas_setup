#!/usr/bin/env bats

load helper

setup() {
    common_setup
    wipe_net
    stub systemctl
    stub logger
    dummy_ifaces
    script=/repo/jump/corp-ssh.sh
    mode="$R/var/lib/lab-corp-ssh/mode"
    completion="$R/usr/share/bash-completion/completions/lab-corp-ssh"
    unit="$R/etc/systemd/system/lab-corp-ssh-restore.service"
    main="$R/etc/ssh/sshd_config"
    drop="$main.d/50-operator.conf"
    mkdir -p "$main.d"
    echo "Include $main.d/*.conf" > "$main"
    cat > "$drop" <<'TXT'
Match User operator
    AuthenticationMethods publickey
    PasswordAuthentication no
Match User operator Address *,!192.0.2.0/24
    DenyUsers operator
Match User *,!operator Address *,!192.0.2.0/24
    DenyUsers *
Match all
    AllowTcpForwarding no
    AllowStreamLocalForwarding no
    AllowAgentForwarding no
    PermitTunnel no
    X11Forwarding no
TXT
    cp "$drop" "$T/original"
    cat > "$R/etc/lab-corp-ssh.conf" <<'TXT'
CORP_IF=corp0
CORP_SSH_NETS=198.51.100.0/25,203.0.113.0/28
ADMIN_USER=operator
LAB_NET=192.0.2.0/24
CORP_GROUP=corpgrp
SSHD_DROPIN=/etc/ssh/sshd_config.d/50-operator.conf
TXT
    cat > "$R/etc/nftables.d/lab-guard.nft" <<'TXT'
table inet lab_guard
delete table inet lab_guard
table inet lab_guard {
    chain input {
        type filter hook input priority filter - 10; policy accept;
        iifname "corp0" ct state established,related accept
        iifname "corp0" counter drop
    }
    chain forward {
        type filter hook forward priority filter; policy accept;
        iifname "corp0" drop
    }
}
table inet lab_split {
    chain other {
        tcp dport 22 drop
    }
}
TXT
    nft -f "$R/etc/nftables.d/lab-guard.nft"
    nft list ruleset > "$T/before"
    unchanged > "$T/others"
    sshd -t -f "$main"
}

teardown() {
    local p
    for p in "${T:-/nonexistent}"/*.pid; do
        [ -f "$p" ] && kill "$(cat "$p")" 2>/dev/null || true
    done
    common_teardown
}

lab_open() {
    local i
    printf 'permitopen'
    for i in $(seq 1 254); do printf ' 192.0.2.%s:22' "$i"; done
    echo
}

unchanged() {
    nft list chain inet lab_guard forward
    nft list table inet lab_split
    cat "$R/etc/nftables.d/lab-guard.nft"
}

effective() {
    sshd -T -f "$main" -C "user=$1,addr=$2,host=x,laddr=203.0.113.2,lport=22"
}

check_jump() {
    effective operator "$1" | grep -Fx 'denyusers operator'
    effective guest "$1" > "$T/result"
    [[ $(cat "$T/result") != *"denyusers "* ]]
    grep -Fx 'allowtcpforwarding local' "$T/result"
    grep -Fx "$(lab_open)" "$T/result"
    grep -Fx 'allowgroups corpgrp' "$T/result"
    grep -Fx 'permittunnel no' "$T/result"
    grep -Fx 'allowagentforwarding no' "$T/result"
    grep -Fx 'allowstreamlocalforwarding no' "$T/result"
    grep -Fx 'x11forwarding no' "$T/result"
    grep -Fx 'authenticationmethods any' "$T/result"
    grep -Fx 'passwordauthentication yes' "$T/result"
    grep -Fx 'pubkeyauthentication yes' "$T/result"
    effective guest 192.0.2.8 | grep -Fx 'allowtcpforwarding no'
    for addr in 127.0.0.1 ::1 fe80::1; do
        effective guest "$addr" > "$T/result"
        grep -Fx 'denyusers *' "$T/result"
        grep -Fx 'allowtcpforwarding no' "$T/result"
    done
}

@test "重複開放只新增一條規則，一般使用者可從指定網段跳板，管理者不行，關閉後完整還原" {
    effective operator 192.0.2.8 > "$T/lab"
    effective operator 198.51.100.8 | grep -Fx 'denyusers operator'
    "$script" allow
    "$script" allow
    nft list chain inet lab_guard input > "$T/input"
    [ "$(grep -c 'comment "corp-ssh"' "$T/input")" = 1 ]
    grep -F 'iifname "corp0" ip saddr != 192.0.2.0/24 tcp dport 22 ct state new accept comment "corp-ssh"' "$T/input"
    [ "$(grep -c 'comment "corp-ping"' "$T/input")" = 1 ]
    grep -F 'iifname "corp0" icmp type echo-request accept comment "corp-ping"' "$T/input"
    [ "$(grep -c 'comment "corp-lo"' "$T/input")" = 1 ]
    grep -F 'iifname "lo" tcp dport 22 ct state new reject with tcp reset comment "corp-lo"' "$T/input"
    diff "$T/others" <(unchanged)
    diff "$T/lab" <(effective operator 192.0.2.8)
    for addr in 198.51.100.8 203.0.113.8; do
        check_jump "$addr"
    done
    effective operator 198.51.100.200 | grep -Fx 'denyusers operator'
    effective guest 198.51.100.200 | grep -Fx 'denyusers *'
    "$script" deny
    "$script" deny
    effective guest 198.51.100.8 | grep -Fx 'denyusers *'
    diff "$T/before" <(nft list ruleset)
    cmp "$T/original" "$drop"
    calls | grep -Fx 'systemctl reload ssh'
    [ "$(calls | grep -c '^logger -t lab-corp-ssh -p authpriv.notice .*allow')" = 2 ]
    [ "$(calls | grep -c '^logger -t lab-corp-ssh -p authpriv.notice .*deny')" = 2 ]
}

@test "狀態分層顯示，規則消失時提示關閉" {
    run "$script" status
    [ "$status" = 0 ]
    [[ "$output" == *nft*deny*sshd*deny*corp0* ]]
    "$script" allow
    run "$script" status
    [ "$status" = 0 ]
    [[ "$output" == *nft*allow*sshd*allow* ]]
    nft flush chain inet lab_guard input
    run "$script" status
    [ "$status" != 0 ]
    [[ "$output" == *Inconsistent*deny* ]]
}

@test "已開放時驗證失敗也會關閉兩層" {
    "$script" allow
    echo InvalidDirective >> "$main"
    run "$script" allow
    [ "$status" != 0 ]
    diff "$T/before" <(nft list ruleset)
    cmp "$T/original" "$drop"
}

@test "重新載入失敗時還原" {
    stub systemctl '[[ "$1" != reload ]]'
    run "$script" allow
    [ "$status" != 0 ]
    cmp "$T/original" "$drop"
    diff "$T/before" <(nft list ruleset)
}

@test "設定檔不執行指令且拒絕非法網段" {
    for value in "\$(touch $T/bad)" 198.51.100.0/33 0.0.0.0/0; do
        sed -i "s|^CORP_SSH_NETS=.*|CORP_SSH_NETS=$value|" "$R/etc/lab-corp-ssh.conf"
        run "$script" allow
        [ "$status" != 0 ]
        [ ! -e "$T/bad" ]
    done
}

@test "預覽安裝不寫入檔案也不啟用服務" {
    rm "$R/etc/lab-corp-ssh.conf"
    run "$script" install --dry-run --corp-if corp0 --corp-nets 198.51.100.0/25 --admin-user operator --lab-net 192.0.2.0/24 --corp-group corpgrp
    [ "$status" = 0 ]
    [[ "$output" == *lab-corp-ssh-restore.service* ]]
    [[ "$output" == *"$completion"* ]]
    [ ! -e "$completion" ]
    [ ! -e "$mode" ]
    [ ! -e "$R/etc/lab-corp-ssh.conf" ]
    [ ! -e "$R/usr/local/sbin/lab-corp-ssh" ]
    [ -z "$(calls)" ]
}

@test "安裝依帳號選檔，接受指定路徑，拒絕缺檔或管理者條件不唯一" {
    args=(install --corp-if corp0 --corp-nets 198.51.100.0/25 --admin-user root --lab-net 192.0.2.0/24 --corp-group corpgrp)
    run "$script" "${args[@]}"
    [ "$status" != 0 ]
    cp "$drop" "$main.d/50-root.conf"
    run "$script" "${args[@]}"
    [ "$status" != 0 ]
    sed 's/operator/root/g' "$drop" > "$main.d/50-root.conf"
    "$script" "${args[@]}"
    grep -Fx 'SSHD_DROPIN=/etc/ssh/sshd_config.d/50-root.conf' "$R/etc/lab-corp-ssh.conf"
    grep -E '^Before=.*ssh\.socket' "$unit"
    grep -Fx deny "$mode"
    mv "$main.d/50-root.conf" "$main.d/custom.conf"
    args+=(--sshd-dropin /etc/ssh/sshd_config.d/custom.conf)
    "$script" "${args[@]}"
    grep -Fx 'SSHD_DROPIN=/etc/ssh/sshd_config.d/custom.conf' "$R/etc/lab-corp-ssh.conf"
    echo 'Match User root Address *,!192.0.2.0/24' >> "$main.d/custom.conf"
    run "$script" "${args[@]}"
    [ "$status" != 0 ]
}

@test "ssh.service 未啟動時開關都不重新載入" {
    stub systemctl 'if [[ "$1" == is-active ]]; then echo inactive; exit 3; fi'
    "$script" allow
    "$script" deny
    calls | grep '^systemctl is-active'
    ! calls | grep '^systemctl reload'
}

@test "缺少全域禁轉送時開放失敗並還原" {
    sed -i '/^Match all/,$d' "$drop"
    cp "$drop" "$T/original"
    run "$script" allow
    [ "$status" != 0 ]
    cmp "$T/original" "$drop"
    diff "$T/before" <(nft list ruleset)
}

@test "指定網段外的一般使用者未被拒絕時開放失敗並還原" {
    sed -i '/DenyUsers [*]/d' "$drop"
    cp "$drop" "$T/original"
    run "$script" allow
    [ "$status" != 0 ]
    cmp "$T/original" "$drop"
    diff "$T/before" <(nft list ruleset)
}

@test "一般使用者的 Match 條件與 Match all 都必須唯一" {
    for pattern in '^Match User [*]' '^Match all'; do
        for action in d p; do
            sed "/$pattern/$action" "$T/original" > "$drop"
            run "$script" install --dry-run --corp-if corp0 --admin-user operator --lab-net 192.0.2.0/24 --corp-group corpgrp
            [ "$status" != 0 ]
        done
    done
}

@test "單一來源網段可重複開放並辨識狀態" {
    sed -i 's|^CORP_SSH_NETS=.*|CORP_SSH_NETS=198.51.100.0/25|' "$R/etc/lab-corp-ssh.conf"
    "$script" allow
    "$script" allow
    nft list chain inet lab_guard input | grep -F 'iifname "corp0" ip saddr != 192.0.2.0/24 tcp dport 22'
    run "$script" status
    [ "$status" = 0 ]
    [[ "$output" == *nft*allow*sshd*allow* ]]
}

@test "遺失備份檔名仍刪除規則並重新載入，保留備份供修復" {
    "$script" allow
    rm "$R/var/lib/lab-corp-ssh/filename"
    : > "$T/log/calls"
    run "$script" deny
    [ "$status" != 0 ]
    calls | grep -Fx 'systemctl reload ssh'
    diff "$T/before" <(nft list ruleset)
    cmp "$T/original" "$R/var/lib/lab-corp-ssh/original"
}

@test "restore reapplies saved access after guard reload and defaults to deny" {
    "$script" allow
    grep -Fx allow "$mode"
    [ "$(stat -c '%u:%g %a' "$mode")" = '0:0 644' ]
    [ "$(stat -c '%u:%g %a' "${mode%/*}")" = '0:0 700' ]
    nft flush chain inet lab_guard input
    : > "$T/log/calls"
    LAB_CORP_SSH_BOOT=1 "$script" restore
    calls | grep -Fx 'logger -t lab-corp-ssh -p authpriv.notice restore state=allow result=ok'
    [[ "$(calls)" != *systemctl* ]]
    run "$script" status
    [ "$status" = 0 ]
    [[ "$output" == *"icmp allow"* ]]
    for value in deny invalid missing; do
        "$script" allow
        case "$value" in
            deny) "$script" deny; grep -Fx deny "$mode" ;;
            invalid) echo invalid > "$mode" ;;
            missing) rm "$mode" ;;
        esac
        "$script" restore
        grep -Fx deny "$mode"
        cmp "$T/original" "$drop"
        run "$script" status
        [ "$status" = 0 ]
        [[ "$output" == *"icmp deny"* ]]
    done
    calls | grep -Fx 'logger -t lab-corp-ssh -p authpriv.notice restore state=deny result=ok'
}

@test "failed allow restore logs failure and saves successful fallback deny" {
    "$script" allow
    echo 'invalid' >> "$R/etc/lab-corp-ssh.conf"
    run "$script" restore
    [ "$status" != 0 ]
    calls | grep -Fx 'logger -t lab-corp-ssh -p authpriv.notice restore state=allow result=failed'
    grep -Fx deny "$mode"
    diff "$T/before" <(nft list ruleset)
    cmp "$T/original" "$drop"
}

@test "status detects missing ping and supports either language anywhere" {
    "$script" allow
    handle=$(nft -a list chain inet lab_guard input | awk '/comment "corp-ping"/ {print $NF}')
    nft delete rule inet lab_guard input handle "$handle"
    run "$script" status
    [ "$status" = 1 ]
    [[ "$output" == *"icmp deny"*Inconsistent* ]]
    run "$script" --lang zh status
    [ "$status" = 1 ]
    [[ "$output" == *不一致* ]]
    run "$script" invalid --lang en
    [[ "$output" == *Error*Usage* ]]
    run "$script" status --lang bad
    [ "$status" != 0 ]
    [[ "$output" == *"--lang"* ]]
}

@test "upgrade while allowed preserves live settings and installs restore and completion" {
    sed -i 's/operator/root/g' "$drop" "$R/etc/lab-corp-ssh.conf"
    drop="$main.d/50-root.conf"
    mv "$main.d/50-operator.conf" "$drop"
    cp "$drop" "$T/original"
    args=(install --corp-if corp0 --corp-nets '198.51.100.0/25,203.0.113.0/28' --admin-user root --lab-net 192.0.2.0/24 --corp-group corpgrp)
    "$script" allow
    rm -f "$mode"
    old="$R/etc/systemd/system/lab-corp-ssh-reset.service"
    touch "$old"
    nft list ruleset > "$T/allowed"
    cp "$drop" "$T/current"
    "$script" "${args[@]}" --lang en
    grep -Fx allow "$mode"
    [ ! -e "$old" ]
    calls | grep -Fx 'systemctl disable lab-corp-ssh-reset.service'
    calls | grep -Fx 'systemctl daemon-reload'
    calls | grep -Fx 'systemctl enable lab-corp-ssh-restore.service'
    grep -Fx 'DefaultDependencies=no' "$unit"
    grep -Fx 'After=sysinit.target lab-guard.service' "$unit"
    grep -Fx 'Before=ssh.service ssh.socket' "$unit"
    grep -Fx 'Environment=LAB_CORP_SSH_BOOT=1' "$unit"
    grep -Fx 'ExecStart=/usr/local/sbin/lab-corp-ssh restore' "$unit"
    cmp /repo/jump/lab-corp-ssh.bash-completion "$completion"
    [ "$(stat -c %a "$completion")" = 644 ]
    bash -c 'source "$1" && complete -p lab-corp-ssh' bash "$completion"
    bash -c 'source "$1"; COMP_WORDS=(lab-corp-ssh install --corp-g); COMP_CWORD=2; _lab_corp_ssh; printf "%s\n" "${COMPREPLY[@]}"' bash "$completion" | grep -Fx -- --corp-group
    args[2]=corp1
    run "$script" "${args[@]}"
    [ "$status" != 0 ]
    grep -Fx CORP_IF=corp0 "$R/etc/lab-corp-ssh.conf"
    diff "$T/allowed" <(nft list ruleset)
    cmp "$T/current" "$drop"
    cmp "$T/original" "${mode%/*}/original"
}

@test "any 允許一般使用者從非實驗室來源使用跳板，管理者仍被拒絕" {
    sed -i 's/^CORP_SSH_NETS=.*/CORP_SSH_NETS=any/' "$R/etc/lab-corp-ssh.conf"
    "$script" allow
    "$script" status
    check_jump 198.51.100.200
    diff "$T/others" <(unchanged)
    "$script" deny
    cmp "$T/original" "$drop"
}

@test "install 省略公司網段時預設 any" {
    "$script" install --dry-run --corp-if corp0 --admin-user operator --lab-net 192.0.2.0/24 --corp-group corpgrp
}

@test "公司網段不可與實驗室或 loopback 重疊，實驗室網段過大與缺少群組都拒絕" {
    base=(install --dry-run --corp-if corp0 --admin-user operator)
    "$script" "${base[@]}" --lab-net 192.0.2.0/24 --corp-group corpgrp
    for nets in 192.0.2.0/25 192.0.2.0/23 127.0.0.0/8 198.51.100.0/25,192.0.2.128/25; do
        run "$script" "${base[@]}" --lab-net 192.0.2.0/24 --corp-group corpgrp --corp-nets "$nets"
        [ "$status" != 0 ]
    done
    run "$script" "${base[@]}" --lab-net 0.0.0.0/8 --corp-group corpgrp
    [ "$status" != 0 ]
    run "$script" "${base[@]}" --lab-net 192.0.2.0/24
    [ "$status" != 0 ]
    run "$script" "${base[@]}" --lab-net 192.0.2.0/24 --corp-group 'bad group'
    [ "$status" != 0 ]
}

@test "前面的設定關掉密碼登入時開放失敗並還原，無關的 DenyUsers 不影響" {
    printf 'Match all\n    PasswordAuthentication no\n' > "$main.d/10-cloud.conf"
    run "$script" allow
    [ "$status" != 0 ]
    cmp "$T/original" "$drop"
    diff "$T/before" <(nft list ruleset)
    rm "$main.d/10-cloud.conf"
    printf 'PasswordAuthentication no\n' > "$main.d/10-cloud.conf"
    sed -i '1i DenyUsers otheruser' "$main"
    "$script" allow
    effective guest 198.51.100.8 | grep -Fx 'passwordauthentication yes'
    "$script" deny
    cmp "$T/original" "$drop"
}

@test "any 也只解除 IPv4 公司來源，loopback 與 IPv6 仍全擋" {
    sed -i 's/^CORP_SSH_NETS=.*/CORP_SSH_NETS=any/' "$R/etc/lab-corp-ssh.conf"
    "$script" allow
    check_jump 198.51.100.200
    "$script" deny
}

@test "實際連線：公司端只有群組成員能登入並跳到實驗室主機" {
    ip link del corp0
    ip link del labx0
    ip netns add corp
    ip netns add lab
    ip link add corp0 type veth peer name c0 netns corp
    ip link add labx0 type veth peer name l0 netns lab
    ip addr add 203.0.113.2/28 dev corp0
    ip link set corp0 up
    ip addr add 192.0.2.1/24 dev labx0
    ip link set labx0 up
    nsx corp ip addr add 203.0.113.5/28 dev c0
    nsx corp ip link set c0 up
    nsx corp ip link set lo up
    nsx lab ip addr add 192.0.2.9/24 dev l0
    nsx lab ip link set l0 up
    nsx lab ip link set lo up
    getent group corpgrp >/dev/null || groupadd corpgrp
    for u in corpuser localuser operator; do
        id "$u" >/dev/null 2>&1 || useradd -m -N -s /bin/bash "$u"
    done
    usermod -aG corpgrp corpuser
    usermod -p '*' operator
    printf 'corpuser:Corp-pass-1\nlocaluser:Local-pass-1\n' | chpasswd
    ssh-keygen -q -t ed25519 -N '' -f "$T/id"
    for u in corpuser localuser operator root; do
        h="$(getent passwd "$u" | cut -d: -f6)"
        mkdir -p "$h/.ssh"
        cp "$T/id.pub" "$h/.ssh/authorized_keys"
        chown -R "$u:" "$h/.ssh"
        chmod 700 "$h/.ssh"
        chmod 600 "$h/.ssh/authorized_keys"
    done
    printf '#!/bin/sh\necho "$PW"\n' > "$T/askpass"
    chmod +x "$T/askpass"
    "$script" allow
    /usr/sbin/sshd -f "$main" -o PidFile="$T/sshd.pid" -E "$T/sshd.log"
    nsx lab /usr/sbin/sshd -o PidFile="$T/lab.pid" -E "$T/lab.log"
    sleep 1
    opts=(-F /dev/null -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5)
    key() { nsx "$1" timeout 15 ssh "${opts[@]}" -o BatchMode=yes -i "$T/id" "${@:2}"; }
    pass() { PW="$2" SSH_ASKPASS="$T/askpass" SSH_ASKPASS_REQUIRE=force DISPLAY=x nsx corp timeout 15 ssh "${opts[@]}" -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive -o NumberOfPasswordPrompts=1 "$1" true; }
    refused() { [ "$status" = 255 ] && [[ "$output" == *"Permission denied"* ]]; }
    hop() { key corp -W "$1" corpuser@203.0.113.2 < /dev/null > "$T/hop" 2> "$T/hop.err" || true; head -c 7 "$T/hop"; }
    key corp corpuser@203.0.113.2 true
    pass corpuser@203.0.113.2 Corp-pass-1
    run pass localuser@203.0.113.2 Local-pass-1
    refused
    for u in root localuser operator; do
        run key corp "$u@203.0.113.2" true
        refused
        key lab "$u@192.0.2.1" true
    done
    [ "$(hop 192.0.2.9:22)" = SSH-2.0 ]
    [ "$(hop 192.0.2.1:22)" != SSH-2.0 ]
    [ "$(hop 127.0.0.1:22)" != SSH-2.0 ]
    [ "$(hop 198.51.100.9:22)" != SSH-2.0 ]
    grep -q 'prohibited' "$T/hop.err"
    "$script" deny
    kill -HUP "$(cat "$T/sshd.pid")"
    sleep 1
    run key corp -o ConnectTimeout=3 corpuser@203.0.113.2 true
    [ "$status" = 255 ]
    [[ "$output" == *"timed out"* ]]
    key lab operator@192.0.2.1 true
}
