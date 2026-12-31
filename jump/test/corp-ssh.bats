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

teardown() { common_teardown; }

unchanged() {
    nft list chain inet lab_guard forward
    nft list table inet lab_split
    cat "$R/etc/nftables.d/lab-guard.nft"
}

spoof_first() {
    nft list chain inet lab_guard input > "$T/input"
    [ "$(grep -c 'comment "corp-antispoof"' "$T/input")" = 1 ]
    [ "$(grep -m1 -F iifname "$T/input" | sed 's/^[[:space:]]*//')" = 'iifname "corp0" ip saddr 192.0.2.0/24 drop comment "corp-antispoof"' ]
}

effective() {
    sshd -T -f "$main" -C "user=$1,addr=$2,host=x,laddr=203.0.113.2,lport=22"
}

check_jump() {
    effective operator "$1" | grep -Fx 'denyusers operator'
    effective guest "$1" > "$T/result"
    [[ $(cat "$T/result") != *"denyusers "* ]]
    grep -Fx 'allowtcpforwarding local' "$T/result"
    grep -Fx 'permitopen *:22' "$T/result"
    grep -Fx 'permittunnel no' "$T/result"
    grep -Fx 'allowagentforwarding no' "$T/result"
    grep -Fx 'allowstreamlocalforwarding no' "$T/result"
    grep -Fx 'x11forwarding no' "$T/result"
    grep -Fx 'authenticationmethods any' "$T/result"
    grep -Fx 'passwordauthentication yes' "$T/result"
    grep -Fx 'pubkeyauthentication yes' "$T/result"
    effective guest 192.0.2.8 | grep -Fx 'allowtcpforwarding no'
}

@test "重複開放只新增一條規則，一般使用者可從指定網段跳板，管理者不行，關閉後完整還原" {
    effective operator 192.0.2.8 > "$T/lab"
    effective operator 198.51.100.8 | grep -Fx 'denyusers operator'
    "$script" allow
    "$script" allow
    nft list chain inet lab_guard input > "$T/input"
    [ "$(grep -c 'comment "corp-ssh"' "$T/input")" = 1 ]
    grep -F 'iifname "corp0" ip saddr { 198.51.100.0/25, 203.0.113.0/28 } tcp dport 22 ct state new accept comment "corp-ssh"' "$T/input"
    [ "$(grep -c 'comment "corp-ping"' "$T/input")" = 1 ]
    grep -F 'iifname "corp0" icmp type echo-request accept comment "corp-ping"' "$T/input"
    [ "$(grep -c 'comment "corp-antispoof"' "$T/input")" = 0 ]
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
    run "$script" install --dry-run --corp-if corp0 --corp-nets 198.51.100.0/25 --admin-user operator --lab-net 192.0.2.0/24
    [ "$status" = 0 ]
    [[ "$output" == *lab-corp-ssh-restore.service* ]]
    [[ "$output" == *"$completion"* ]]
    [ ! -e "$completion" ]
    [ ! -e "$mode" ]
    [ ! -e "$R/etc/lab-corp-ssh.conf" ]
    [ ! -e "$R/usr/local/sbin/lab-corp-ssh" ]
    [ -z "$(calls)" ]
}

@test "指定 --corp-nets any 預覽不寫檔，正式安裝不改動 nft 規則與 sshd 設定" {
    rm "$R/etc/lab-corp-ssh.conf"
    args=(install --corp-if corp0 --corp-nets any --admin-user root --lab-net 192.0.2.0/24)
    sed 's/operator/root/g' "$drop" > "$main.d/50-root.conf"
    cp "$main.d/50-root.conf" "$T/root-original"
    "$script" "${args[@]}" --dry-run
    [ ! -e "$R/etc/lab-corp-ssh.conf" ]
    [ ! -e "$R/usr/local/sbin/lab-corp-ssh" ]
    [ ! -e "$completion" ]
    [ ! -e "$mode" ]
    [ ! -e "$unit" ]
    diff "$T/before" <(nft list ruleset)
    cmp "$T/root-original" "$main.d/50-root.conf"
    "$script" "${args[@]}"
    grep -Fx 'CORP_SSH_NETS=any' "$R/etc/lab-corp-ssh.conf"
    diff "$T/before" <(nft list ruleset)
    cmp "$T/root-original" "$main.d/50-root.conf"
}

@test "安裝依帳號選檔，接受指定路徑，拒絕缺檔或管理者條件不唯一" {
    args=(install --corp-if corp0 --corp-nets 198.51.100.0/25 --admin-user root --lab-net 192.0.2.0/24)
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
        if [ "$pattern" = '^Match all' ]; then
            en='Expected exactly one Match all directive'; zh='找不到唯一的 Match all 條件'
        else
            en='Expected exactly one Match User *,!operator Address directive'; zh='找不到唯一符合設定的 Match User *,!operator Address 條件'
        fi
        for action in d p; do
            sed "/$pattern/$action" "$T/original" > "$drop"
            run "$script" install --dry-run --corp-if corp0 --corp-nets 198.51.100.0/25 --admin-user operator --lab-net 192.0.2.0/24
            [ "$status" != 0 ]
            [[ "$output" == *"$en"* || "$output" == *"$zh"* ]]
        done
    done
}

@test "公司端一般使用者無法用密碼或 key 登入時開放失敗並還原" {
    for setting in 'PasswordAuthentication no' 'PubkeyAuthentication no' 'AuthenticationMethods publickey,password'; do
        printf '%s\nInclude %s/*.conf\n' "$setting" "$main.d" > "$main"
        run "$script" allow
        [ "$status" != 0 ]
        cmp "$T/original" "$drop"
        diff "$T/before" <(nft list ruleset)
    done
}

@test "公司端以空格分隔擇一的 AuthenticationMethods 可開放" {
    printf '%s\nInclude %s/*.conf\n' 'AuthenticationMethods publickey password' "$main.d" > "$main"
    run "$script" allow
    [ "$status" = 0 ]
}

@test "公司端混合多重驗證與單獨 password 的 AuthenticationMethods 可開放" {
    printf '%s\nInclude %s/*.conf\n' 'AuthenticationMethods publickey,password password' "$main.d" > "$main"
    run "$script" allow
    [ "$status" = 0 ]
}

@test "公司端 AuthenticationMethods 只有 password 時可開放" {
    printf '%s\nInclude %s/*.conf\n' 'AuthenticationMethods password' "$main.d" > "$main"
    run "$script" allow
    [ "$status" = 0 ]
}

@test "公司端 AuthenticationMethods 為 password,publickey password 時可開放" {
    printf '%s\nInclude %s/*.conf\n' 'AuthenticationMethods password,publickey password' "$main.d" > "$main"
    run "$script" allow
    [ "$status" = 0 ]
}

@test "單一來源網段可重複開放並辨識狀態" {
    sed -i 's|^CORP_SSH_NETS=.*|CORP_SSH_NETS=198.51.100.0/25|' "$R/etc/lab-corp-ssh.conf"
    "$script" allow
    "$script" allow
    nft list chain inet lab_guard input | grep -F 'ip saddr 198.51.100.0/25 tcp dport 22'
    run "$script" status
    [ "$status" = 0 ]
    [[ "$output" == *nft*allow*sshd*allow* ]]
}

@test "設定為 any 時 status/allow/deny/restore 都正常" {
    sed -i 's|^CORP_SSH_NETS=.*|CORP_SSH_NETS=any|' "$R/etc/lab-corp-ssh.conf"
    run "$script" status
    [ "$status" = 0 ]
    [[ "$output" == *"nft deny"*"icmp deny"*"sshd deny"* ]]
    "$script" allow
    "$script" allow
    nft list chain inet lab_guard input > "$T/input"
    [ "$(grep -c 'comment "corp-ssh"' "$T/input")" = 1 ]
    grep -F 'iifname "corp0" tcp dport 22 ct state new accept comment "corp-ssh"' "$T/input"
    [ "$(grep -c 'comment "corp-ping"' "$T/input")" = 1 ]
    spoof_first
    diff "$T/others" <(unchanged)
    for addr in 198.51.100.200 203.0.113.200; do
        check_jump "$addr"
    done
    run "$script" status
    [ "$status" = 0 ]
    [[ "$output" == *"nft allow"*"icmp allow"*"sshd allow"* ]]
    "$script" deny
    diff "$T/before" <(nft list ruleset)
    cmp "$T/original" "$drop"
    grep -Fx deny "$mode"
    run "$script" status
    [ "$status" = 0 ]
    [[ "$output" == *"nft deny"*"icmp deny"*"sshd deny"* ]]
    "$script" allow
    nft -f "$R/etc/nftables.d/lab-guard.nft"
    : > "$T/log/calls"
    LAB_CORP_SSH_BOOT=1 "$script" restore
    calls | grep -Fx 'logger -t lab-corp-ssh -p authpriv.notice restore state=allow result=ok'
    spoof_first
    run "$script" status
    [ "$status" = 0 ]
    [[ "$output" == *"nft allow"*"icmp allow"*"sshd allow"* ]]
}

@test "any 模式缺少或順序錯誤的防偽造規則會被偵測並由 allow 補回最前面" {
    sed -i 's|^CORP_SSH_NETS=.*|CORP_SSH_NETS=any|' "$R/etc/lab-corp-ssh.conf"
    "$script" allow
    handle=$(nft -a list chain inet lab_guard input | awk '/comment "corp-antispoof"/ {print $NF}')
    nft delete rule inet lab_guard input handle "$handle"
    run "$script" status
    [ "$status" = 1 ]
    [[ "$output" == *Inconsistent* ]]
    "$script" allow
    spoof_first
    handle=$(nft -a list chain inet lab_guard input | awk '/comment "corp-antispoof"/ {print $NF}')
    nft delete rule inet lab_guard input handle "$handle"
    nft add rule inet lab_guard input iifname corp0 ip saddr 192.0.2.0/24 drop comment '"corp-antispoof"'
    run "$script" status
    [ "$status" = 1 ]
    [[ "$output" == *Inconsistent* ]]
    "$script" allow
    spoof_first
    run "$script" status
    [ "$status" = 0 ]
    handle=$(nft -a list chain inet lab_guard input | awk '/comment "corp-ssh"/ {print $NF}')
    nft delete rule inet lab_guard input handle "$handle"
    "$script" allow
    spoof_first
    run "$script" status
    [ "$status" = 0 ]
    [[ "$output" == *"nft allow"*"icmp allow"*"sshd allow"* ]]
    "$script" deny
    diff "$T/before" <(nft list ruleset)
}

@test "any 模式寫入防偽造規則的 nft 呼叫失敗或中止時不會只留下放行規則" {
    sed -i 's|^CORP_SSH_NETS=.*|CORP_SSH_NETS=any|' "$R/etc/lab-corp-ssh.conf"
    export REAL_NFT="$(command -v nft)"
    cat > "$T/nft-wrap" <<'EOS'
#!/bin/bash
body="$*"
if [ "$*" = "-f -" ]; then
    cat > "$T/nft-in"
    set -- -f "$T/nft-in"
    body="$(cat "$T/nft-in")"
fi
if [[ "$body" == *corp-antispoof* ]]; then
    "$REAL_NFT" list chain inet lab_guard input > "$T/at-drop"
    [ "$SPOOF_FAIL" = kill ] && kill -9 "$PPID"
    exit 1
fi
exec "$REAL_NFT" "$@"
EOS
    chmod +x "$T/nft-wrap"
    cp "$T/nft-wrap" "$T/bin/nft"
    SPOOF_FAIL=exit run "$script" allow
    [ "$status" != 0 ]
    [ "$(grep -cE 'accept comment "corp-(ssh|ping)"' "$T/at-drop")" = 0 ]
    rm "$T/bin/nft"
    diff "$T/before" <(nft list ruleset)
    cp "$T/nft-wrap" "$T/bin/nft"
    SPOOF_FAIL=kill run "$script" allow
    [ "$status" != 0 ]
    rm "$T/bin/nft"
    nft list chain inet lab_guard input > "$T/input"
    [ "$(grep -cE 'accept comment "corp-(ssh|ping)"' "$T/input")" = 0 ]
    "$script" deny
    diff "$T/before" <(nft list ruleset)
    "$script" allow
    handle=$(nft -a list chain inet lab_guard input | awk '/comment "corp-ssh"/ {print $NF}')
    nft delete rule inet lab_guard input handle "$handle"
    cp "$T/nft-wrap" "$T/bin/nft"
    SPOOF_FAIL=kill run "$script" allow
    [ "$status" != 0 ]
    rm "$T/bin/nft"
    spoof_first
    "$script" deny
    diff "$T/before" <(nft list ruleset)
}

fail_nft_delete() {
    export REAL_NFT="$(command -v nft)"
    export FAIL_HANDLE="$(nft -a list chain inet lab_guard input | awk -v tag="$1" '$0 ~ "comment \"" tag "\"" {print $NF}')"
    cat > "$T/bin/nft" <<'EOS'
#!/bin/bash
body="$*"
if [ "$*" = "-f -" ]; then
    cat > "$T/nft-in"
    set -- -f "$T/nft-in"
    body="$(cat "$T/nft-in")"
fi
[[ "$body" =~ (^|[[:space:]])delete\ rule.*handle\ $FAIL_HANDLE($|[[:space:]]) ]] && exit 1
exec "$REAL_NFT" "$@"
EOS
    chmod +x "$T/bin/nft"
}

@test "any 模式 deny 刪除放行規則失敗時保留防偽造規則" {
    sed -i 's|^CORP_SSH_NETS=.*|CORP_SSH_NETS=any|' "$R/etc/lab-corp-ssh.conf"
    "$script" allow
    fail_nft_delete corp-ssh
    run "$script" deny
    [ "$status" != 0 ]
    rm "$T/bin/nft"
    spoof_first
    nft list chain inet lab_guard input > "$T/input"
    [ "$(grep -c 'comment "corp-ssh"' "$T/input")" = 1 ]
    "$script" deny
    diff "$T/before" <(nft list ruleset)
}

@test "指定網段模式 deny 刪除單條規則失敗時仍刪除其他放行規則" {
    "$script" allow
    fail_nft_delete corp-ping
    run "$script" deny
    [ "$status" != 0 ]
    rm "$T/bin/nft"
    nft list chain inet lab_guard input > "$T/input"
    [ "$(grep -c 'comment "corp-ssh"' "$T/input")" = 0 ]
    [ "$(grep -c 'comment "corp-ping"' "$T/input")" = 1 ]
    "$script" deny
    diff "$T/before" <(nft list ruleset)
}

@test "指定網段模式 deny 刪除 corp-ssh 失敗時仍刪除 corp-ping" {
    "$script" allow
    fail_nft_delete corp-ssh
    run "$script" deny
    [ "$status" != 0 ]
    rm "$T/bin/nft"
    nft list chain inet lab_guard input > "$T/input"
    [ "$(grep -c 'comment "corp-ssh"' "$T/input")" = 1 ]
    [ "$(grep -c 'comment "corp-ping"' "$T/input")" = 0 ]
    "$script" deny
    diff "$T/before" <(nft list ruleset)
    cmp "$T/original" "$drop"
}

@test "指定網段模式 allow 逐條新增規則，單條失敗後自動關閉還原" {
    export REAL_NFT="$(command -v nft)"
    cat > "$T/bin/nft" <<'EOS'
#!/bin/bash
body="$*"
if [ "$*" = "-f -" ]; then
    cat > "$T/nft-in"
    set -- -f "$T/nft-in"
    body="$(cat "$T/nft-in")"
fi
if [[ "$body" == *"insert rule"* && "$body" == *'comment "corp-ping"'* ]]; then
    "$REAL_NFT" list chain inet lab_guard input > "$T/at-fail"
    exit 1
fi
exec "$REAL_NFT" "$@"
EOS
    chmod +x "$T/bin/nft"
    run "$script" allow
    [ "$status" != 0 ]
    rm "$T/bin/nft"
    [ "$(grep -c 'comment "corp-ssh"' "$T/at-fail")" = 1 ]
    grep -F 'ip saddr { 198.51.100.0/25, 203.0.113.0/28 } tcp dport 22' "$T/at-fail"
    [ "$(grep -c 'comment "corp-antispoof"' "$T/at-fail")" = 0 ]
    diff "$T/before" <(nft list ruleset)
}

@test "指定網段模式出現防偽造規則時狀態不一致" {
    "$script" allow
    nft insert rule inet lab_guard input iifname corp0 ip saddr 192.0.2.0/24 drop comment '"corp-antispoof"'
    run "$script" status
    [ "$status" = 1 ]
    [[ "$output" == *Inconsistent* ]]
    "$script" deny
    diff "$T/before" <(nft list ruleset)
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
    nft -f "$R/etc/nftables.d/lab-guard.nft"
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
    args=(install --corp-if corp0 --corp-nets '198.51.100.0/25,203.0.113.0/28' --admin-user root --lab-net 192.0.2.0/24)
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
    args[2]=corp1
    run "$script" "${args[@]}"
    [ "$status" != 0 ]
    grep -Fx CORP_IF=corp0 "$R/etc/lab-corp-ssh.conf"
    diff "$T/allowed" <(nft list ruleset)
    cmp "$T/current" "$drop"
    cmp "$T/original" "${mode%/*}/original"
}

@test "全域 DenyUsers 只在樣式擋到公司端一般使用者時使開放失敗並還原" {
    for pattern in '*' 'corp-*'; do
        printf 'DenyUsers %s\nInclude %s/*.conf\n' "$pattern" "$main.d" > "$main"
        run "$script" allow
        [ "$status" != 0 ]
        cmp "$T/original" "$drop"
        diff "$T/before" <(nft list ruleset)
    done
    printf 'DenyUsers someone-else\nInclude %s/*.conf\n' "$main.d" > "$main"
    run "$script" allow
    [ "$status" = 0 ]
}

@test "公司端允許 StreamLocal 或 X11 轉送時開放失敗並還原" {
    for setting in AllowStreamLocalForwarding X11Forwarding; do
        sed "/$setting no/d" "$T/original" > "$drop"
        cp "$drop" "$T/expected"
        printf '%s yes\nInclude %s/*.conf\n' "$setting" "$main.d" > "$main"
        run "$script" allow
        [ "$status" != 0 ]
        cmp "$T/expected" "$drop"
        diff "$T/before" <(nft list ruleset)
    done
}

@test "相鄰來源網段經 nft 合併後可重複開放且三層狀態都是 allow" {
    sed -i 's|^CORP_SSH_NETS=.*|CORP_SSH_NETS=198.51.100.0/25,198.51.100.128/25|' "$R/etc/lab-corp-ssh.conf"
    "$script" allow
    "$script" allow
    run "$script" status
    [ "$status" = 0 ]
    [[ "$output" == *"nft allow"*"icmp allow"*"sshd allow"* ]]
    handle=$(nft -a list chain inet lab_guard input | awk '/comment "corp-ssh"/ {print $NF}')
    nft replace rule inet lab_guard input handle "$handle" iifname corp0 ip saddr 198.51.100.0-198.51.100.254 tcp dport 22 ct state new accept comment '"corp-ssh"'
    run "$script" status
    [ "$status" = 1 ]
    "$script" deny
    sed -i 's|^CORP_SSH_NETS=.*|CORP_SSH_NETS=198.51.100.0/26,198.51.100.64/26,198.51.100.128/26|' "$R/etc/lab-corp-ssh.conf"
    "$script" allow
    run "$script" status
    [ "$status" = 0 ]
}

@test "備份為空時 deny 失敗但不清空 drop-in 且移除放行規則" {
    "$script" allow
    : > "$R/var/lib/lab-corp-ssh/original"
    run "$script" deny
    [ "$status" != 0 ]
    [ -s "$drop" ]
    diff "$T/before" <(nft list ruleset)
}

@test "deny 成功後移除備份檔名" {
    "$script" allow
    "$script" deny
    [ ! -e "$R/var/lib/lab-corp-ssh/filename" ]
}

@test "缺少 inet lab_guard input 鏈時安裝失敗且不寫入檔案" {
    rm "$R/etc/lab-corp-ssh.conf"
    sed 's/operator/root/g' "$drop" > "$main.d/50-root.conf"
    nft flush chain inet lab_guard input
    nft delete chain inet lab_guard input
    run "$script" install --corp-if corp0 --corp-nets 198.51.100.0/25 --admin-user root --lab-net 192.0.2.0/24
    [ "$status" != 0 ]
    [ ! -e "$R/etc/lab-corp-ssh.conf" ]
    [ ! -e "$R/usr/local/sbin/lab-corp-ssh" ]
    [ ! -e "$mode" ]
    [ ! -e "$completion" ]
    [ ! -e "$unit" ]
}

@test "開放後設定檔的實驗室網段被改掉時 deny 仍能還原" {
    "$script" allow
    sed -i 's|^LAB_NET=.*|LAB_NET=192.0.2.0/25|' "$R/etc/lab-corp-ssh.conf"
    "$script" deny
    cmp "$T/original" "$drop"
    diff "$T/before" <(nft list ruleset)
}

@test "備份前面有別的帳號的同型 Match 區塊時 deny 仍能還原" {
    printf 'Match User *,!other Address *,!203.0.113.0/24\n    MaxSessions 5\n' | cat - "$T/original" > "$drop"
    cp "$drop" "$T/expected"
    "$script" allow
    "$script" deny
    cmp "$T/expected" "$drop"
    grep -Fx deny "$mode"
}

@test "冷開機還沒有 /run/sshd 時 restore 仍能還原 allow" {
    "$script" allow
    nft -f "$R/etc/nftables.d/lab-guard.nft"
    rm -rf "$R/run/sshd"
    real="$(command -v sshd)"
    stub sshd "[ -d '$R/run/sshd' ] || exit 255; exec $real \"\$@\""
    LAB_CORP_SSH_BOOT=1 "$script" restore
    grep -Fx allow "$mode"
}
