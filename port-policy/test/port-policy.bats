#!/usr/bin/env bats

PP=/repo/port-policy/port-policy.sh
NET=/repo/port-policy/test/net.py

stub() { printf '#!/bin/bash\necho "$(basename "$0") $*" >> "%s/calls"\n%s\n' "$T" "${2:-exit 0}" > "$T/bin/$1"; chmod +x "$T/bin/$1"; }
calls() { cat "$T/calls"; }
ext() { nsenter --net=/run/netns/ext "$@"; }
ctr() { nsenter --net=/run/netns/ctr "$@"; }
probe() { ext python3 "$NET" probe "$@"; }
pp() {
    if [ "$1" = confirm ] && [ -z "${SAME:-}" ]; then login self $((++LOGIN)); fi
    bash "$PP" "$@"
}
table() { nft list table inet lab_ports >/dev/null 2>&1; }

serve() {
    local out="$T/serve.$RANDOM" n=$#
    "${IN[@]}" python3 "$NET" serve "$@" > "$out" 3>&- &
    PIDS+=($!)
    for _ in $(seq 50); do [ "$(grep -c ready "$out")" -lt "$n" ] || return 0; sleep 0.1; done
    return 1
}

login() { mkdir -p "$T/proc/$1"; printf %s "$2" > "$T/proc/$1/sessionid"; }

arrives() {
    local out="$T/recv.$RANDOM"
    python3 "$NET" recv "$1" "$3" > "$out" 3>&- & local pid=$!
    for _ in $(seq 50); do if grep -q ready "$out"; then break; fi; sleep 0.1; done
    ext python3 "$NET" send "$@"
    wait "$pid"
    tail -n 1 "$out"
}

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T=$(mktemp -d); mkdir -p "$T/bin" "$T/root/etc/systemd/system" "$T/root/run" "$T/root/var/lib"
    : > "$T/calls"; PIDS=(); IN=(); LOGIN=100
    export PP_PROC="$T/proc" T PP_ROOT="$T/root" PATH="$T/bin:$PATH"
    login self 2; login 100 1
    stub systemctl 'case "$1" in is-enabled) [ -e "$T/enabled" ];; enable) touch "$T/enabled";; disable) rm -f "$T/enabled";; esac'
    stub systemd-run
    stub sshd 'echo "port ${SSHD_PORT:-22}"'
    cat > "$T/conf" <<'C'
USER_PORTS=20000-29999
SYSTEM_TCP=22,9100
SYSTEM_UDP=5353
INTERNAL_IFS=docker0,br-*,veth*
CONFIRM_MIN=5
C
    ip link set lo up
    ip netns add ext; ip netns add ctr
    ip link add lan0 type veth peer name p0 netns ext
    ip link add docker0 type veth peer name p0 netns ctr
    ip addr add 192.0.2.1/24 dev lan0; ip -6 addr add fd01::1/64 dev lan0 nodad; ip link set lan0 up
    ip addr add 198.51.100.1/24 dev docker0; ip link set docker0 up
    for n in ext ctr; do nsenter --net=/run/netns/$n ip link set lo up; nsenter --net=/run/netns/$n ip link set p0 up; done
    ext ip addr add 192.0.2.2/24 dev p0; ext ip -6 addr add fd01::2/64 dev p0 nodad; ext ip route add default via 192.0.2.1
    ctr ip addr add 198.51.100.2/24 dev p0; ctr ip route add default via 198.51.100.1
    READY=1
}

teardown() {
    [ "${READY:-}" = 1 ] || return 0
    for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
    nft flush ruleset
    for l in lan0 docker0 wlan9 br-ab12; do ip link del $l 2>/dev/null || true; done
    ip netns del ext; ip netns del ctr
    rm -rf "$T"
}

publish() {
    nft -f - <<'N'
table ip t_nat {
    chain pre { type nat hook prerouting priority -100; tcp dport { 8080, 20080 } fib daddr type local dnat to 198.51.100.2:80; udp dport { 8080, 20080 } fib daddr type local dnat to 198.51.100.2:80; }
}
N
    IN=(nsenter --net=/run/netns/ctr); serve tcp:80 udp:80; IN=()
}

@test "對照組:沒有規則時高位 port 連得到" {
    serve tcp:8000 udp:8000
    publish
    [ "$(probe tcp 192.0.2.1 8000)" = open ]
    [ "$(probe udp fd01::1 8000)" = open ]
    [ "$(probe tcp 192.0.2.1 8080)" = open ]
}

@test "套用後只有系統 port 與使用者範圍連得到,其他立刻拒絕,IPv4、IPv6 都一樣" {
    serve tcp:22 tcp:8000 tcp:19999 tcp:20000 tcp:29999 tcp:30000 udp:5353 udp:8000 udp:20000
    pp add --config "$T/conf"
    for h in 192.0.2.1 fd01::1; do
        for p in 22 20000 29999; do [ "$(probe tcp $h $p)" = open ]; done
        for p in 8000 19999 30000; do [ "$(probe tcp $h $p)" = refused ]; done
        for p in 5353 20000; do [ "$(probe udp $h $p)" = open ]; done
        [ "$(probe udp $h 8000)" = refused ]
    done
}

@test "Docker 轉址的 port 也受限,依對外的 port 判斷" {
    publish
    pp add --config "$T/conf"
    [ "$(probe tcp 192.0.2.1 8080)" = refused ]
    [ "$(probe udp 192.0.2.1 8080)" = refused ]
    [ "$(probe tcp 192.0.2.1 20080)" = open ]
    [ "$(probe udp 192.0.2.1 20080)" = open ]
}

@test "本機、容器連本機、主動對外與轉發不受影響" {
    serve tcp:8000
    IN=(nsenter --net=/run/netns/ext); serve tcp:7000 udp:7000
    IN=(nsenter --net=/run/netns/ctr); serve tcp:6000; IN=()
    pp add --config "$T/conf"
    [ "$(python3 "$NET" probe tcp 127.0.0.1 8000)" = open ]
    [ "$(python3 "$NET" probe tcp 192.0.2.1 8000)" = open ]
    [ "$(ctr python3 "$NET" probe tcp 198.51.100.1 8000)" = open ]
    [ "$(python3 "$NET" probe tcp 192.0.2.2 7000)" = open ]
    [ "$(python3 "$NET" probe udp 192.0.2.2 7000)" = open ]
    [ "$(probe tcp 198.51.100.2 6000)" = open ]
}

@test "新接上的網卡自動納入限制" {
    pp add --config "$T/conf"
    ip link add wlan9 type veth peer name p9 netns ext
    ip addr add 203.0.113.1/24 dev wlan9; ip link set wlan9 up
    ext ip addr add 203.0.113.2/24 dev p9; ext ip link set p9 up
    serve tcp:8000
    [ "$(probe tcp 203.0.113.1 8000)" = refused ]
}

@test "SCTP、DCCP、UDP-Lite 不能繞過限制,ICMP 照常" {
    for n in 132 33 136; do [ "$(arrives $n 192.0.2.1 8000)" = got ]; done
    pp add --config "$T/conf"
    for n in 132 33 136; do [ "$(arrives $n 192.0.2.1 8000)" = none ]; done
    python3 "$NET" recv 1 8000 > "$T/icmp" 3>&- & local pid=$!
    for _ in $(seq 50); do if grep -q ready "$T/icmp"; then break; fi; sleep 0.1; done
    ext python3 "$NET" send 1 192.0.2.1 8000
    wait "$pid"; grep -q got "$T/icmp"
}

@test "IPv6 anycast 位址不能繞過限制" {
    [ "$(arrives udp fd01:: 8000)" = got ]
    pp add --config "$T/conf"
    [ "$(arrives udp fd01:: 8000)" = none ]
    [ "$(arrives udp fd01:: 20000)" = got ]
}

@test "內部介面的萬用字元不受目前資料夾的檔名影響" {
    mkdir "$T/cwd"; touch "$T/cwd/br-zzz"; cd "$T/cwd"
    pp add --config "$T/conf"
    ip link add br-ab12 type veth peer name p9 netns ext
    ip addr add 203.0.113.1/24 dev br-ab12; ip link set br-ab12 up
    ext ip addr add 203.0.113.2/24 dev p9; ext ip link set p9 up
    serve tcp:8000
    [ "$(probe tcp 203.0.113.1 8000)" = open ]
    [ "$(probe tcp 192.0.2.1 8000)" = refused ]
}

@test "多播只收清單內的 port" {
    pp add --config "$T/conf"
    for p in 7400 20150; do
        python3 "$NET" listen-multicast 192.0.2.1 $p > "$T/mc.$p" 3>&- & PIDS+=($!)
        for _ in $(seq 30); do grep -q ready "$T/mc.$p" && break; sleep 0.1; done
        ext python3 "$NET" multicast 192.0.2.2 $p
    done
    sleep 3.5
    grep -q none "$T/mc.7400"
    grep -q got "$T/mc.20150"
}

@test "多播搜尋設備的回覆預設被擋,開放暫用範圍後收得到" {
    ext python3 "$NET" device 192.0.2.2 3702 > "$T/dev" 3>&- & PIDS+=($!)
    for _ in $(seq 50); do if grep -q ready "$T/dev"; then break; fi; sleep 0.1; done
    [ "$(python3 "$NET" discover 192.0.2.1 3702)" = found ]
    pp add --config "$T/conf"
    [ "$(python3 "$NET" discover 192.0.2.1 3702)" = none ]
    [ "$(python3 "$NET" probe udp 192.0.2.2 3702)" = open ]
    sed -i 's/^SYSTEM_UDP=.*/SYSTEM_UDP=5353,32768-60999/' "$T/conf"
    pp add --config "$T/conf"
    [ "$(python3 "$NET" discover 192.0.2.1 3702)" = found ]
}

@test "套用時已建立的連線不中斷,對外連線的回應也不會被擋" {
    serve tcp:8000
    IN=(nsenter --net=/run/netns/ext); serve tcp:7000; IN=()
    mkfifo "$T/f1" "$T/f2"; exec 7<>"$T/f1" 8<>"$T/f2"
    ext python3 "$NET" keep 192.0.2.1 8000 < "$T/f1" > "$T/k1" 3>&- & PIDS+=($!)
    python3 "$NET" keep 192.0.2.2 7000 < "$T/f2" > "$T/k2" 3>&- & PIDS+=($!)
    for _ in $(seq 30); do grep -q ready "$T/k1" && grep -q ready "$T/k2" && break; sleep 0.1; done
    pp add --config "$T/conf"
    echo >&7; echo >&8; sleep 0.5
    grep -q alive "$T/k1"; grep -q alive "$T/k2"
    exec 7>&- 8>&-
}

@test "相容模式:核心缺功能時 TCP 仍完整限制,UDP 只放行系統暫用範圍" {
    real=$(command -v nft)
    stub nft "case \" \$* \" in *' -c '*) f=\${!#}; ! grep -qE 'fib|ct state|reject' \"\$f\" || exit 1;; esac; exec $real \"\$@\""
    serve tcp:8000 tcp:20000 tcp:40000 udp:8000 udp:20000 udp:40000
    IN=(nsenter --net=/run/netns/ext); serve udp:7000; IN=()
    run pp add --config "$T/conf"
    [ "$status" -eq 0 ]
    [[ "$output" == *相容模式* ]]
    [ "$(probe tcp 192.0.2.1 8000)" = timeout ]
    [ "$(probe tcp 192.0.2.1 40000)" = timeout ]
    [ "$(probe tcp fd01::1 20000)" = open ]
    [ "$(probe udp 192.0.2.1 8000)" = timeout ]
    [ "$(probe udp 192.0.2.1 20000)" = open ]
    [ "$(probe udp 192.0.2.1 40000)" = open ]
    [ "$(python3 "$NET" probe udp 192.0.2.2 7000)" = open ]
    pp confirm
    run pp check
    [ "$status" -eq 0 ]
    [[ "$output" == *相容模式* ]]
    [[ "$output" == *udp/8000* ]]
    [[ "$output" != *udp/40000* ]]
}

@test "add 先排自動退回再載入,確認前不寫入 /etc 也不設開機啟用" {
    stub systemd-run 'nft list table inet lab_ports >/dev/null 2>&1 && echo TOO-LATE >> "$T/calls"; exit 0'
    pp add --config "$T/conf"
    calls | grep -q '^systemd-run .*--on-active=5min'
    ! calls | grep -q TOO-LATE || false
    [ ! -e "$PP_ROOT/etc/lab-ports.conf" ]
    [ ! -e "$T/enabled" ]
    run pp check
    [ "$status" -ne 0 ]
    [[ "$output" == *還沒確認* ]]
}

@test "排不到自動退回時不載入規則" {
    stub systemd-run 'exit 1'
    run pp add --config "$T/conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *錯誤* ]]
    ! table || false
}

@test "還沒確認又重新套用時,檢查失敗保留原本的自動退回,排程失敗或中斷就退回" {
    real=$(command -v nft)
    pp add --config "$T/conf"
    : > "$T/calls"
    stub nft "case \" \$* \" in *' -c '*) exit 1;; esac; exec $real \"\$@\""
    run pp add --config "$T/conf"
    [ "$status" -ne 0 ]
    table
    [ -f "$PP_ROOT/run/lab-ports/rules.nft" ]
    ! calls | grep -q 'stop lab-ports-rollback' || false
    rm "$T/bin/nft"; hash -r
    for fail in 'exit 1' 'kill -TERM $PPID; exit 0'; do
        stub systemd-run
        pp add --config "$T/conf"
        table
        stub systemd-run "$fail"
        run pp add --config "$T/conf"
        [ "$status" -ne 0 ]
        ! table || false
    done
}

@test "confirm 中途失敗後退回,仍是上一版" {
    pp add --config "$T/conf"; pp confirm
    cp "$T/conf" "$T/old"
    sed -i 's/^SYSTEM_TCP=.*/SYSTEM_TCP=22/' "$T/conf"
    pp add --config "$T/conf"
    stub systemctl '[ "$1" != daemon-reload ]'
    run pp confirm
    [ "$status" -ne 0 ]
    pp rollback
    serve tcp:9100
    [ "$(probe tcp 192.0.2.1 9100)" = open ]
    cmp "$T/old" "$PP_ROOT/etc/lab-ports.conf"
}

@test "第一次 confirm 中途失敗後退回,不留下規則與檔案" {
    pp add --config "$T/conf"
    stub systemctl '[ "$1" != enable ]'
    run pp confirm
    [ "$status" -ne 0 ]
    pp rollback
    ! table || false
    [ -z "$(find "$PP_ROOT" -type f ! -name lab-ports.lock)" ]
}

@test "沒有等待確認的套用時,rollback 說明只是重新載入" {
    pp add --config "$T/conf"; pp confirm
    run pp rollback
    [[ "$output" != *已退回* ]]
    table
}

@test "沒確認就退回:第一次套用回到沒有規則,更新設定回到上一版" {
    pp add --config "$T/conf"
    pp rollback
    ! table || false
    pp add --config "$T/conf"; pp confirm
    sed -i 's/^SYSTEM_TCP=.*/SYSTEM_TCP=22/' "$T/conf"
    pp add --config "$T/conf"
    serve tcp:9100
    [ "$(probe tcp 192.0.2.1 9100)" = refused ]
    pp rollback
    [ "$(probe tcp 192.0.2.1 9100)" = open ]
    pp check
}

@test "confirm 寫入設定並設開機啟用,取消自動退回,check 通過,可重跑" {
    pp add --config "$T/conf"; pp confirm
    calls | grep -q 'systemctl stop lab-ports-rollback.timer'
    [ -e "$T/enabled" ]
    cmp "$T/conf" "$PP_ROOT/etc/lab-ports.conf"
    nft delete table inet lab_ports
    nft -f "$PP_ROOT/etc/nftables.d/lab-ports.nft"
    pp check
    pp add --config "$T/conf"; pp confirm; pp check
    run pp confirm
    [ "$status" -ne 0 ]
}

@test "只有套用之後才登入的連線能確認" {
    SAME=1
    login self 7; login 200 8; login 300 4294967295
    pp add --config "$T/conf"
    for n in 7 3 8 4294967295; do
        login self $n
        run pp confirm
        [ "$status" -ne 0 ]
        [[ "$output" == *新的* ]]
    done
    login self 9
    pp confirm
}

@test "刪不掉規則時退回要回報失敗,保留資料讓排程重試" {
    real=$(command -v nft)
    pp add --config "$T/conf"
    calls | grep -q '^systemd-run .*Restart=on-failure'
    stub nft "[ \"\$1\" != delete ] || exit 1; exec $real \"\$@\""
    run pp rollback
    [ "$status" -ne 0 ]
    [[ "$output" != *已退回* ]]
    [ -d "$PP_ROOT/run/lab-ports" ]
    rm "$T/bin/nft"; hash -r
    pp rollback
    ! table || false
}

@test "載入規則前一刻才登入的連線也不能確認" {
    real=$(command -v nft)
    stub nft "case \" \$* \" in *' -c '*) ;; *' -f '*) mkdir -p $T/proc/50; printf 50 > $T/proc/50/sessionid;; esac; exec $real \"\$@\""
    pp add --config "$T/conf"
    SAME=1; login self 50
    run pp confirm
    [ "$status" -ne 0 ]
    login self 51; pp confirm
}

@test "查不到規則或 remove 刪不掉時,保留資料與自動退回" {
    real=$(command -v nft)
    pp add --config "$T/conf"
    for bad in list delete; do
        : > "$T/calls"
        stub nft "[ \"\$1\" != $bad ] || exit 1; exec $real \"\$@\""
        for c in rollback remove; do
            run pp $c
            [ "$status" -ne 0 ]
            [ -f "$PP_ROOT/run/lab-ports/rules.nft" ]
            ! calls | grep -q 'stop lab-ports' || false
        done
    done
}

@test "一般帳號不能佔住鎖,擋掉自動退回" {
    pp add --config "$T/conf"
    chmod a+rx "$T" "$PP_ROOT" "$PP_ROOT/run"
    [ "$(stat -c %a "$PP_ROOT/run/lab-ports.lock")" = 600 ]
    setpriv --reuid=65534 --regid=65534 --clear-groups flock "$PP_ROOT/run" sleep 20 3>&- & PIDS+=($!)
    sleep 0.5
    timeout 5 bash "$PP" rollback
    ! table || false
}

@test "重新套用時舊的退不掉就停止,不取消原本的自動退回" {
    real=$(command -v nft)
    pp add --config "$T/conf"
    : > "$T/calls"
    stub nft "[ \"\$1\" != delete ] || exit 1; exec $real \"\$@\""
    stub systemd-run 'exit 1'
    run pp add --config "$T/conf"
    [ "$status" -ne 0 ]
    ! calls | grep -q 'stop lab-ports-rollback' || false
    [ -f "$PP_ROOT/run/lab-ports/rules.nft" ]
}

@test "confirm 進行中計時到期,退回要等它完成" {
    pp add --config "$T/conf"
    stub systemctl '[ "$1" != enable ] || { touch "$T/mid"; sleep 2; }'
    pp confirm 3>&- &
    for _ in $(seq 50); do [ ! -e "$T/mid" ] || break; sleep 0.1; done
    pp rollback
    wait $!
    table
    [ -e "$PP_ROOT/etc/lab-ports.conf" ]
    [ -e "$PP_ROOT/etc/nftables.d/lab-ports.nft" ]
}

@test "DHCP 例外只給真正的 DHCP 回應" {
    serve udp:68 udp:546
    pp add --config "$T/conf"
    for h in 192.0.2.1 fd01::1; do for p in 68 546; do [ "$(probe udp $h $p)" = refused ]; done; done
    [ "$(probe udp 192.0.2.1 546 547)" = refused ]
    [ "$(probe udp fd01::1 68 67)" = refused ]
    [ "$(probe udp 192.0.2.1 68 67)" = open ]
}

@test "核心功能齊全但規則檢查失敗時直接停止,不改用相容模式" {
    real=$(command -v nft)
    stub nft "case \" \$* \" in *' -c '*) ! grep -q udplite \"\${!#}\" || ! grep -q 'ct state' \"\${!#}\" || exit 1;; esac; exec $real \"\$@\""
    run pp add --config "$T/conf"
    [ "$status" -ne 0 ]
    [[ "$output" != *相容模式* ]]
    ! table || false
}

@test "設定沒包含 SSH 的 port 時拒絕套用" {
    export SSHD_PORT=2222
    run pp add --config "$T/conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *2222* ]]
    ! table || false
}

@test "設定格式錯誤時拒絕套用" {
    for l in 'USER_PORTS=20000' 'USER_PORTS=30000-20000' 'SYSTEM_TCP=22;x' 'SYSTEM_TCP=22,70000' 'SYSTEM_UDP=1-99999' 'SYSTEM_TCP=022' 'INTERNAL_IFS=a"b' 'INTERNAL_IFS=*' 'INTERNAL_IFS=a*b' 'OTHER=1'; do
        cp "$T/conf" "$T/bad"; sed -i "/^${l%%=*}=/d" "$T/bad"; echo "$l" >> "$T/bad"
        run pp add --config "$T/bad"
        [ "$status" -ne 0 ]
        [[ "$output" == *錯誤* ]]
    done
    ! table || false
}

@test "check 發現規則被改、被刪或沒有開機啟用" {
    pp add --config "$T/conf"; pp confirm
    nft insert rule inet lab_ports pre accept
    run pp check; [ "$status" -ne 0 ]
    nft delete table inet lab_ports
    run pp check; [ "$status" -ne 0 ]
    nft -f "$PP_ROOT/etc/nftables.d/lab-ports.nft"; pp check
    rm "$T/enabled"
    run pp check; [ "$status" -ne 0 ]
}

@test "check 列出正在監聽但外面連不到的 port" {
    serve tcp:8000 tcp:20000 udp:68 udp:546
    pp add --config "$T/conf"; pp confirm
    run pp check
    [ "$status" -eq 0 ]
    [[ "$output" == *tcp/8000* ]]
    [[ "$output" != *tcp/20000* ]]
    [[ "$output" == *udp/68* ]]
    [[ "$output" == *udp/546* ]]
}

@test "remove 清掉規則與檔案,保留其他規則表,可重跑" {
    nft add table inet other
    pp add --config "$T/conf"; pp confirm; pp remove
    ! table || false
    nft list table inet other
    [ ! -e "$T/enabled" ]
    [ -z "$(find "$PP_ROOT" -type f ! -name lab-ports.lock)" ]
    pp remove
    run pp check; [ "$status" -ne 0 ]
}

@test "show 給一般帳號用:列出範圍,說明單一 port 能不能用" {
    pp add --config "$T/conf"; pp confirm
    chmod -R a+rX "$T"
    as() { setpriv --reuid=65534 --regid=65534 --clear-groups env PP_ROOT="$PP_ROOT" PATH="$PATH" bash "$PP_ROOT/usr/local/bin/lab-ports" "$@"; }
    run as show
    [[ "$output" == *20000-29999* ]]
    run as show 8888
    [ "$status" -eq 1 ]
    [[ "$output" == *連不到* ]]
    [[ "$output" == *"ssh -L"* ]]
    run as show 20080
    [ "$status" -eq 0 ]
    run as show 22
    [[ "$output" == *系統* ]]
    run as add --config "$T/conf"
    [ "$status" -ne 0 ]
    run env PP_ROOT="$T/none" bash "$PP" show 8888
    [[ "$output" == *沒有限制* ]]
}

@test "登入提示寫出可用範圍與查詢指令" {
    pp add --config "$T/conf"; pp confirm
    run "$PP_ROOT/etc/update-motd.d/60-lab-ports"
    [[ "$output" == *20000-29999* ]]
    [[ "$output" == *"lab-ports show"* ]]
}

confdir() {
    mkdir -p "$T/d"; cp "$T/conf" "$T/d/default.conf"
    echo ENFORCE=no > "$T/d/class-field.conf"
    export PP_HOST=box
}

@test "設定資料夾:場域類別預設不套用,單台可以打開,也可以單台關閉" {
    confdir
    echo CLASS=field > "$T/d/box.conf"
    run pp add --config "$T/d"
    [ "$status" -eq 0 ]
    [[ "$output" == *不套用* ]]
    ! table || false
    ! calls | grep -q systemd-run || false
    printf 'CLASS=field\nENFORCE=yes\nSYSTEM_TCP=22,9100,49100\n' > "$T/d/box.conf"
    serve tcp:49100 tcp:8000
    pp add --config "$T/d"; pp confirm; pp check
    [ "$(probe tcp 192.0.2.1 49100)" = open ]
    [ "$(probe tcp 192.0.2.1 8000)" = refused ]
    echo ENFORCE=no > "$T/d/box.conf"
    pp add --config "$T/d"
    ! table || false
    [ ! -e "$T/enabled" ]
    [ "$(probe tcp 192.0.2.1 8000)" = open ]
}

@test "設定資料夾:沒有主機檔用共用設定,類別檔不存在或設定寫錯就停止" {
    confdir
    pp add --config "$T/d"; table; pp rollback
    for l in CLASS=none CLASS=../x CLASS= ENFORCE=maybe; do
        echo "$l" > "$T/d/box.conf"
        run pp add --config "$T/d"
        [ "$status" -ne 0 ]
        [[ "$output" == *錯誤* ]]
    done
    rm "$T/d/default.conf"; echo ENFORCE=no > "$T/d/box.conf"
    run pp add --config "$T/d"
    [ "$status" -ne 0 ]
    ! table || false
}

@test "off 在本機關閉後,重開機與重跑 add 都不會加回,on 再確認才恢復" {
    serve tcp:8000
    pp add --config "$T/conf"; pp confirm
    grep -qx "ConditionPathExists=!/etc/lab-ports.off" "$PP_ROOT/etc/systemd/system/lab-ports.service"
    pp off
    ! table || false
    [ "$(probe tcp 192.0.2.1 8000)" = open ]
    [ -e "$PP_ROOT/etc/lab-ports.off" ]
    [ ! -e "$T/enabled" ]
    run pp check
    [ "$status" -eq 0 ]
    [[ "$output" == *本機關閉* ]]
    run pp show 8000
    [[ "$output" == *沒有限制* ]]
    [ -z "$("$PP_ROOT/etc/update-motd.d/60-lab-ports")" ]
    : > "$T/calls"
    run pp add --config "$T/conf"
    [ "$status" -eq 0 ]
    [[ "$output" == *本機關閉* ]]
    ! table || false
    ! calls | grep -q systemd-run || false
    pp rollback
    ! table || false
    pp on
    table
    [ -e "$PP_ROOT/etc/lab-ports.off" ]
    pp rollback
    ! table || false
    pp on; pp confirm; pp check
    [ ! -e "$PP_ROOT/etc/lab-ports.off" ]
    [ -e "$T/enabled" ]
    [ "$(probe tcp 192.0.2.1 8000)" = refused ]
}

@test "off 可重跑,等待確認時也能關;remove 保留關閉的記錄" {
    pp add --config "$T/conf"
    pp off; pp off
    ! table || false
    [ ! -d "$PP_ROOT/run/lab-ports" ]
    run pp add --config "$T/conf"
    ! table || false
    pp remove
    [ -e "$PP_ROOT/etc/lab-ports.off" ]
    run pp on
    [ "$status" -eq 0 ]
    [ ! -e "$PP_ROOT/etc/lab-ports.off" ]
    ! table || false
    pp add --config "$T/conf"
    table
}

@test "off 刪不掉規則時要回報失敗,但已記錄關閉" {
    real=$(command -v nft)
    pp add --config "$T/conf"; pp confirm
    stub nft "[ \"\$1\" != delete ] || exit 1; exec $real \"\$@\""
    run pp off
    [ "$status" -ne 0 ]
    [ -e "$PP_ROOT/etc/lab-ports.off" ]
    run pp check
    [ "$status" -ne 0 ]
}

@test "off 中途失敗後,舊的 confirm 不能取消關閉;重跑 add 會再卸載" {
    real=$(command -v nft)
    pp add --config "$T/conf"; pp confirm
    pp add --config "$T/conf"
    stub nft "[ \"\$1\" != delete ] || exit 1; exec $real \"\$@\""
    run pp off
    [ "$status" -ne 0 ]
    run pp confirm
    [ "$status" -ne 0 ]
    [ -e "$PP_ROOT/etc/lab-ports.off" ]
    run pp add --config "$T/conf"
    [ "$status" -ne 0 ]
    rm "$T/bin/nft"; hash -r
    : > "$T/calls"
    pp add --config "$T/conf"
    ! table || false
    calls | grep -q 'stop lab-ports-rollback.timer'
    calls | grep -q 'stop lab-ports-rollback.service'
}

@test "on 等待確認時重跑 add,不卸載也不停掉自動退回" {
    pp add --config "$T/conf"; pp confirm; pp off; pp on
    : > "$T/calls"
    pp add --config "$T/conf"
    table
    [ -e "$PP_ROOT/run/lab-ports/on" ]
    ! calls | grep -q 'stop lab-ports-rollback' || false
}

@test "on 等待確認時又 off,就算寫入磁碟失敗也不能再確認" {
    pp add --config "$T/conf"; pp confirm; pp off; pp on
    stub sync 'exit 1'
    run pp off
    [ "$status" -ne 0 ]
    run pp confirm
    [ "$status" -ne 0 ]
    [ -e "$PP_ROOT/etc/lab-ports.off" ]
}

@test "on 等待確認時 show 說明已有限制,confirm 中途失敗會回到關閉" {
    pp add --config "$T/conf"; pp confirm; pp off; pp on
    run pp show 8000
    [ "$status" -eq 1 ]
    [[ "$output" == *連不到* ]]
    stub systemctl '[ "$1" != enable ]'
    run pp confirm
    [ "$status" -ne 0 ]
    pp rollback
    ! table || false
    [ -e "$PP_ROOT/etc/lab-ports.off" ]
}

@test "off 之後查不到規則時 check 要失敗;提示的指令一定存在;關閉記錄會寫進磁碟" {
    real=$(command -v nft)
    stub sync
    pp off
    calls | grep -q "^sync .*lab-ports.off"
    run pp check
    [[ "$output" == *port-policy.sh\ on* ]]
    stub nft "[ \"\$1\" != list ] || exit 1; exec $real \"\$@\""
    run pp check
    [ "$status" -ne 0 ]
}

@test "off 與 remove 會停掉還在重試的自動退回" {
    for c in off remove; do
        : > "$T/calls"
        pp $c
        calls | grep -q 'systemctl stop lab-ports-rollback.service'
    done
}

@test "類別檔的 port 蓋過共用設定,CLASS 不能寫在共用設定,add 印出用了哪些設定檔" {
    confdir
    printf 'SYSTEM_TCP=22,9100,7777\n' > "$T/d/class-field.conf"; echo CLASS=field > "$T/d/box.conf"
    serve tcp:7777
    run pp add --config "$T/d"
    [ "$status" -eq 0 ]
    [[ "$output" == *default.conf*class-field.conf*box.conf* ]]
    [ "$(probe tcp 192.0.2.1 7777)" = open ]
    echo CLASS=field >> "$T/d/default.conf"
    run pp add --config "$T/d"
    [ "$status" -ne 0 ]
}
