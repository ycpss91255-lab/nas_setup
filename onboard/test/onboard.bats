#!/usr/bin/env bats

load helper

setup() {
    common_setup
    R="$T/repo"; export ONBOARD_ROOT="$R"
    for f in desktop/install-desktop-fixes.sh onboard/hostname.sh onboard/admin-account.sh onboard/remove-tailscale.sh onboard/time-sync.sh onboard/apt-hold.sh \
             onboard/verify.sh ldap/fix-local-uid.sh ldap/install-ldap-ca.sh ldap/install-sssd-ldap.sh ldap/install-home-perms.sh ldap/install-nas-folders.sh monitor/client/install-gpu-exporter.sh \
             onboard/docker-engine.sh ldap/install-docker-access.sh ldap/install-rootless-docker.sh syslog/install-syslog.sh onboard/host-audit.sh onboard/host-noise.sh onboard/mdns.sh monitor/client/install-node-exporter.sh onboard/remove-account.sh; do
        mkdir -p "$R/$(dirname "$f")"
        printf '#!/bin/bash\necho "%s $* secrets=${INSTALL_ALL_SECRETS:+$(cat "$INSTALL_ALL_SECRETS/bind")}" >> %s/log/steps\n' "$f" "$T" > "$R/$f"
    done
    sed -i '2i if [ "$1" = check ]; then echo "desktop check"; exit "${DESKTOP_RC:-2}"; fi' "$R/desktop/install-desktop-fixes.sh"
    ssh-keygen -q -t ed25519 -N '' -f "$T/key"
    cat > "$T/onboard.conf" <<CONF
NAS=192.0.2.10
LDAP_DOMAIN=example.org
SCAN_USER=reader
SUBNET=192.0.2.0/24
ADMIN_USER=opsadmin
ADMIN_PUBKEY=$T/key.pub
TIMEZONE=Asia/Taipei
PERSONAL=homes:nas-home
SHARED=share:nas-share
SKIP=monitor
CLASS_cluster_ALLOW=grp-a,grp-b
CLASS_cluster_SUDO=grp-a
CLASS_jump_ALLOW=grp-a
CLASS_jump_SUDO=grp-a
CLASS_jump_DOCKER=remove
CLASS_jump_ROOTLESS=no
CLASS_jump_SHARED=none
CONF
    rm -f /etc/systemd/system/docker.socket.d/ldap-docker-access.conf /usr/local/sbin/lab-rootless-docker
    setup_done
}
teardown() { setup_ok || return 0; rm -f /etc/systemd/system/docker.socket.d/ldap-docker-access.conf /usr/local/sbin/lab-rootless-docker; common_teardown; }
h() { bash /repo/onboard/onboard.sh here --config "$T/onboard.conf" --name node-01 "$@"; }
steps() { cut -d' ' -f1 "$T/log/steps" 2>/dev/null || true; }

@test "onboard here:依序執行每一步" {
    run h --class cluster
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(steps | tr '\n' ' ')" = "onboard/hostname.sh onboard/admin-account.sh onboard/remove-tailscale.sh onboard/time-sync.sh ldap/fix-local-uid.sh ldap/install-sssd-ldap.sh ldap/install-home-perms.sh ldap/install-nas-folders.sh onboard/docker-engine.sh ldap/install-rootless-docker.sh ldap/install-docker-access.sh syslog/install-syslog.sh onboard/host-audit.sh onboard/host-noise.sh onboard/mdns.sh onboard/verify.sh " ]
}

@test "onboard here:非 dgx 類別略過 apthold" {
    run h --class cluster --from apthold
    [ "$status" -eq 0 ]
    ! grep -q '^onboard/apt-hold.sh ' "$T/log/steps" || false
}

@test "onboard here:jump 類別略過 mdns" {
    run h --class jump --from noise --until mdns
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^onboard/host-noise.sh ' "$T/log/steps"
    ! grep -q '^onboard/mdns.sh ' "$T/log/steps" || false
}

@test "onboard here:dgx 類別執行 apthold" {
    printf 'CLASS_dgx_ALLOW=grp-a\nCLASS_dgx_SUDO=grp-a\n' >> "$T/onboard.conf"
    run h --class dgx --from apthold
    [ "$status" -eq 0 ]
    grep -q '^onboard/apt-hold.sh here secrets=' "$T/log/steps"
}

@test "onboard here:參數照設定檔與類別帶入" {
    run h --class cluster
    [ "$status" -eq 0 ]
    grep -q '^onboard/hostname.sh here --name node-01' "$T/log/steps"
    grep -q "^onboard/admin-account.sh here --user opsadmin --pubkey $T/key.pub --subnet 192.0.2.0/24" "$T/log/steps"
    grep -q '^onboard/time-sync.sh here --server 192.0.2.10' "$T/log/steps"
    grep -q '^ldap/install-sssd-ldap.sh install --nas reader@192.0.2.10 --domain example.org --allow-groups grp-a,grp-b --sudo-groups grp-a' "$T/log/steps"
    grep -q '^ldap/install-nas-folders.sh install --nas 192.0.2.10 --personal homes:nas-home --shared share:nas-share' "$T/log/steps"
    grep -q '^ldap/install-home-perms.sh install --admin-group grp-a --yes' "$T/log/steps"
    grep -q '^ldap/install-docker-access.sh remove --yes' "$T/log/steps"
    grep -q '^onboard/docker-engine.sh here' "$T/log/steps"
    grep -q '^ldap/install-rootless-docker.sh here' "$T/log/steps"
    grep '^onboard/verify.sh' "$T/log/steps" | grep -q -- '--docker remove .*--rootless yes'
    grep -q '^syslog/install-syslog.sh here --nas 192.0.2.10 --timezone Asia/Taipei --yes' "$T/log/steps"
}

@test "onboard:--help 的步驟清單和實際步驟一致" {
    run bash /repo/onboard/onboard.sh --help
    grep -q '^步驟:.* timesync apthold uid ldapca ldap desktop homes folders engine ' <<< "$output"
}

@test "onboard here:家目錄群組用類別的第一個 sudo 群組，沒有 sudo 群組就不做" {
    printf 'CLASS_multi_ALLOW=grp-a,grp-b\nCLASS_multi_SUDO=grp-b , grp-a\nCLASS_nosudo_ALLOW=grp-a\nCLASS_nosudo_SUDO=none\n' >> "$T/onboard.conf"
    run h --class multi
    [ "$status" -eq 0 ]
    grep -q '^ldap/install-home-perms.sh install --admin-group grp-b --yes' "$T/log/steps"
    : > "$T/log/steps"
    run h --class nosudo
    [ "$status" -eq 0 ]
    ! grep -q '^ldap/install-home-perms.sh' "$T/log/steps"
}

@test "onboard here:某一步失敗就停下並說明怎麼接著做" {
    printf '#!/bin/bash\necho "onboard/time-sync.sh $*" >> %s/log/steps\nexit 3\n' "$T" > "$R/onboard/time-sync.sh"
    run h --class cluster
    [ "$status" -ne 0 ]
    [[ "$output" == *"timesync"* ]]
    [[ "$output" == *"--from timesync"* ]]
    [ "$(steps | tail -1)" = onboard/time-sync.sh ]
}

@test "onboard here:--skip 與 --from" {
    run h --class cluster --from ldap --skip syslog,engine,docker,rootless
    [ "$status" -eq 0 ]
    [ "$(steps | tr '\n' ' ')" = "ldap/install-sssd-ldap.sh ldap/install-home-perms.sh ldap/install-nas-folders.sh onboard/host-audit.sh onboard/host-noise.sh onboard/mdns.sh onboard/verify.sh " ]
}

@test "onboard here:不認得的步驟或類別時停止,不執行任何步驟" {
    run h --class cluster --skip nosuch
    [ "$status" -ne 0 ]
    run h --class nosuch
    [ "$status" -ne 0 ]
    [ ! -e "$T/log/steps" ]
}

@test "onboard here:查詢帳號密碼用檔案交給 sssd,不放在命令列" {
    printf 's3cret-pw\n' > "$T/bind"; chmod 600 "$T/bind"
    run h --class cluster --bind-pw-file "$T/bind"
    [ "$status" -eq 0 ]
    grep '^ldap/install-sssd-ldap.sh' "$T/log/steps" | grep -q 'secrets=s3cret-pw'
    ! grep -v '^ldap/install-sssd-ldap.sh' "$T/log/steps" | grep -q 's3cret-pw' || false
    ! grep 's3cret-pw' "$T/log/steps" | sed 's/secrets=.*//' | grep -q 's3cret-pw' || false
}

@test "onboard here:設定檔有不合格式的行時停止" {
    printf 'NAS=$(id)\n' >> "$T/onboard.conf"
    run h --class cluster
    [ "$status" -ne 0 ]
    [ ! -e "$T/log/steps" ]
}

@test "onboard here:設定檔缺必要的值時停止" {
    sed -i '/^SUBNET=/d' "$T/onboard.conf"
    run h --class cluster
    [ "$status" -ne 0 ]
    [[ "$output" == *"SUBNET"* ]]
}

@test "onboard here:jump 類別只給設定的群組、不掛共用資料夾、移除 docker 權限" {
    mkdir -p /etc/systemd/system/docker.socket.d; : > /etc/systemd/system/docker.socket.d/ldap-docker-access.conf
    run h --class jump
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q -- '--allow-groups grp-a --sudo-groups grp-a' "$T/log/steps"
    grep '^ldap/install-nas-folders.sh' "$T/log/steps" | grep -q -- '--personal homes:nas-home'
    ! grep '^ldap/install-nas-folders.sh' "$T/log/steps" | grep -q -- '--shared' || false
    grep -q '^ldap/install-docker-access.sh remove --yes' "$T/log/steps"
    ! grep -q '^ldap/install-docker-access.sh install' "$T/log/steps" || false
    ! grep -q '^ldap/install-rootless-docker.sh' "$T/log/steps" || false
    grep '^onboard/verify.sh' "$T/log/steps" | grep -q -- '--rootless no'
}

@test "onboard here:沒有 drop-in 也呼叫 remove(socket 上可能還留著 ACL)" {
    run h --class jump
    [ "$status" -eq 0 ]
    grep -q '^ldap/install-docker-access.sh remove --yes' "$T/log/steps"
}

@test "onboard here:CLASS_*_DOCKER=install 不再提供,停止不執行任何步驟" {
    printf 'CLASS_cluster_DOCKER=install\n' >> "$T/onboard.conf"
    run h --class cluster
    [ "$status" -ne 0 ]
    [[ "$output" == *"#64"* ]]
    [ ! -e "$T/log/steps" ]
}

@test "onboard here:ROOTLESS=no 的類別有 rootless 設定時移除" {
    mkdir -p /usr/local/sbin; : > /usr/local/sbin/lab-rootless-docker
    run h --class jump
    [ "$status" -eq 0 ]
    grep -q '^ldap/install-rootless-docker.sh remove' "$T/log/steps"
}

@test "onboard here:CLASS_*_ROOTLESS 只能是 yes 或 no" {
    printf 'CLASS_cluster_ROOTLESS=maybe\n' >> "$T/onboard.conf"
    run h --class cluster
    [ "$status" -ne 0 ]
    [ ! -e "$T/log/steps" ]
}

@test "onboard here:--dry-run 只列出步驟" {
    run h --class cluster --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"hostname"* ]]
    [ ! -e "$T/log/steps" ]
}

@test "onboard:遠端模式密碼不出現在 ssh 參數" {
    printf 's3cret-pw\n' > "$T/bind"; chmod 600 "$T/bind"
    stub ssh 'for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --bind-pw-file "$T/bind"
    echo "$output"
    ! calls | grep -q 's3cret-pw' || false
    calls | grep -q 'onboard/onboard.sh here'
    calls | grep 'onboard/onboard.sh here' | grep -q -- '--class cluster'
    calls | grep -q 'rm -rf /tmp/onboard.rd'
}

@test "onboard:遠端模式 --dry-run 不連線" {
    stub ssh
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --dry-run
    [ "$status" -eq 0 ]
    ! calls | grep -q ssh || false
}

@test "測試中途的否定斷言必須明確處理失敗" {
    find "$BATS_TEST_DIRNAME" \( -name '*.bats' -o -name '*.bash' \) -exec awk -f "$BATS_TEST_DIRNAME/check-negations.awk" {} +
}

@test "否定斷言掃描會抓出中途未處理失敗或吞掉失敗的命令" {
    local sample="$BATS_TEST_TMPDIR/bad.bats"
    printf '%s\n' '@test "中途" {' '    ! cmd' '    next_cmd' '}' \
        '@test "單行" { ! cmd; next_cmd; }' \
        '@test "清理" { ! cmd || cleanup; next_cmd; }' \
        '@test "成功" { ! cmd || return 0; next_cmd; }' \
        '@test "非行尾" { ! cmd || false || true; next_cmd; }' \
        '@test "heredoc" {' '    cat <<- "TAG"' '}' $'\tTAG' '    ! cmd' '    next_cmd' '}' \
        '@test "內層區塊" { a || { cleanup; return 1; }; ! cmd; next_cmd; }' \
        '@test "分支" { if a; then ! cmd; else ! cmd; fi; }' \
        '@test "迴圈" { while a; do ! cmd; done; }' \
        '@test "群組" { { ! cmd; }; next_cmd; }' \
        '@test "子殼層" { ( ! cmd; next_cmd ); next_cmd; }' \
        '@test "右側" { a && ! b; next_cmd; }' \
        '@test "here-string" {' '    cat <<< value' '    ! cmd' '    next_cmd' '}' \
        'helper() { ! cmd; next_cmd; }' > "$sample"
    run awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample"
    [ "$status" -eq 1 ]
    [ "${#lines[@]}" -eq 15 ]
    [[ "${lines[0]}" == "$sample:2:"* ]]
}

@test "否定斷言掃描允許末行、續行和明確回報失敗的分支" {
    local sample="$BATS_TEST_TMPDIR/good.bats"
    printf '%s\n' '@test "末行" {' '    ! cmd' '    }' \
        '@test "單行" { cmd; ! cmd; }' \
        '@test "中途" { ! cmd || false; next_cmd; }' \
        '@test "續行" {' '    ! cmd \' '        || return 1' \
        '    ! cmd || exit 2' '    next_cmd' '}' \
        '@test "heredoc" {' "    cat <<'TAG'" '}' '! ignored' 'next_cmd' 'TAG' '    ! cmd' '}' \
        '@test "內層區塊" { a || { cleanup; return 1; }; ! cmd; }' \
        '@test "分支" { if a; then ! cmd || false; fi; }' \
        '@test "子殼層" { ( ! cmd || false ); next_cmd; }' \
        '@test "右側" { a && ! b || return 1; next_cmd; }' \
        'helper() { next_cmd; ! cmd; }' > "$sample"
    awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample"
}

@test "否定區塊、條件群組和內層函式結束後仍會掃描" {
    local sample="$BATS_TEST_TMPDIR/groups.bash"
    cat > "$sample" <<'SAMPLE'
function outer {
    ! { a | b; }; next_cmd
    ! after_group; next_cmd
    if { a; }; then x; elif { b; }; then y; fi
    while { a; }; do x; done
    until { b; }; do y; done
    ! after_condition; next_cmd
    f() {
        ! nested; next_cmd
    }
    function g { ! inside; next_cmd; }
    ! after_function; next_cmd
    cmd || ! rhs; next_cmd
}
h1() { true; }; h2() { ! second; next_cmd; }
SAMPLE
    printf '%s\n' '@test "一" { true; }; @test "二" { ! second_test; next_cmd; }' >> "$sample"
    run awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample"
    [ "$status" -eq 1 ]
    [ "${#lines[@]}" -eq 9 ]
    local n
    for n in 2 3 7 9 11 12 13 15 16; do
        [[ "$output" == *"$sample:$n:"* ]]
    done
}

@test "群組結尾可接重導向、管線、失敗分支或子殼層結尾" {
    local sample="$BATS_TEST_TMPDIR/groups.bats"
    printf '%s\n' '@test "群組" {' > "$sample"
    cat >> "$sample" <<'SAMPLE'
    { a; b; } 2>/dev/null
    { a; }>"$T/out"
    { a; }| grep x
    { a; } || return 1
    ({ a; })
    ! last
}
helper() { ! middle; next_cmd; }
SAMPLE
    run awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample"
    [ "$status" -eq 1 ]
    [ "${#lines[@]}" -eq 1 ]
    [[ "$output" == "$sample:9:"* ]]
}

@test "條件內的否定、受保護的否定和末行否定區塊都合法" {
    local sample="$BATS_TEST_TMPDIR/conditions.bats"
    printf '%s\n' '@test "條件" {' > "$sample"
    cat >> "$sample" <<'SAMPLE'
    if a && ! b; then x; elif c && ! d; then y; fi
    while a && ! b; do x; done
    until c && ! d; do y; done
    if ! { a; }; then x; fi
    cmd || ! a || false; next_cmd
    ! { a; b; } || false; next_cmd
    ! { c; } || return 1; next_cmd
    f() {
        ! last
    }
    function g { ! last; }
    ! { a | b; }
}
function helper() { ! last; }
SAMPLE
    awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample"
}

@test "heredoc 完整分隔符後恢復掃描" {
    local sample="$BATS_TEST_TMPDIR/words.bats"
    printf '%s\n' '@test "完整分隔符" {' > "$sample"
    cat >> "$sample" <<'SAMPLE'
    cat <<'END-TAG'
END
! ignored; next_cmd
END-TAG
    cat <<EOF-1
}
EOF-1
    cat <<"END.TAG 2"
}
END.TAG 2
    cat <<\END.3
}
END.3
    ! after; next_cmd
}
SAMPLE
    run awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample"
    [ "$status" -eq 1 ]
    [ "${#lines[@]}" -eq 1 ]
    [[ "$output" == "$sample:15:"* ]]
}

@test "case 分支、換行函式和子殼層內的中途否定都會回報" {
    local sample="$BATS_TEST_TMPDIR/scope.bash" n
    cat > "$sample" <<'SAMPLE'
my-helper()
{
    case "$x" in a) { cmd; } ;; b) ! branch; next_cmd ;; esac
    ! after_case; next_cmd
    case "$x" in
        (a|b) ! another; next_cmd ;;
    esac
    ( ! middle; next_cmd )
}
helper() ( ! middle; next_cmd )
function my-other { ! middle; next_cmd; }
helper()
{
    ! middle; next_cmd
}
SAMPLE
    run awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample"
    [ "$status" -eq 1 ]
    [ "${#lines[@]}" -eq 7 ]
    for n in 3 4 6 8 10 11 14; do
        [[ "$output" == *"$sample:$n:"* ]]
    done
}

@test "引號和條件結束後恢復掃描並拒絕會吞掉失敗的分支" {
    local sample="$BATS_TEST_TMPDIR/guards.bash" n
    cat > "$sample" <<'SAMPLE'
helper() {
    stub cmd 'text
} if <<TAG # ! ignored; next_cmd
end'; ! after_single; next_cmd
    echo "text
} while <<TAG # ! ignored; next_cmd
end"; ! after_double; next_cmd
    if ((x == 1)) then ! inside; fi
    while (cmd) do ! inside; done
    ! after_condition; next_cmd
    ! cmd || false && other; next_cmd
    ! { cmd; } || false && other; next_cmd
    ! cmd || { echo "err"; return 0; }; next_cmd
    echo "$(cmd "arg # }")"; ! after_nested; next_cmd
    x=$(( 1 << 24 )); ! after_shift; next_cmd
}
SAMPLE
    run awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample"
    [ "$status" -eq 1 ]
    [ "${#lines[@]}" -eq 10 ]
    for n in 4 7 8 9 10 11 12 13 14 15; do
        [[ "$output" == *"$sample:$n:"* ]]
    done
}

@test "子殼層末行、條件和明確離開的分支都合法" {
    local sample="$BATS_TEST_TMPDIR/valid.bash"
    cat > "$sample" <<'SAMPLE'
my-helper()
{
    case "$x" in a) { ! cmd || false; } ;; *) ! cmd || exit 2 ;; esac
    ( ! cmd ); next_cmd
    ( ! cmd || false; next_cmd )
    if ((x == 1)) then ! cmd || false; fi
    while ( ! cmd ) do next_cmd; done
    ! cmd || return 1 && other; next_cmd
    ! cmd || exit 2 && other; next_cmd
    ! cmd || { echo "err"; return 1; }; next_cmd
    x=$(( 1 << 24 ))
    echo "$(cmd "arg # }")"
    stub cmd 'text
} if <<TAG # ! ignored; next_cmd
end'
    echo "text
} while <<TAG # ! ignored; next_cmd
end"
}
function my-other { ! last; }
helper() ( ! last )
SAMPLE
    awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample"
}

@test "切換檔案和掃描結束都會回報未閉合或異常的解析狀態" {
    local sample="$BATS_TEST_TMPDIR/incomplete.bash" good="$BATS_TEST_TMPDIR/valid.bats"
    printf '%s\n' '@test "合法" { ! last; }' > "$good"
    local bad
    for bad in 'helper() {' 'cat <<END-TAG' '}' 'helper() { if cmd; }' \
        "echo 'open" 'echo "open' 'if_missing() { while cmd; }' 'if cmd' 'case x in a) true' 'helper() ( true'; do
        printf '%s\n' 'true' "$bad" 'next_cmd' > "$sample"
        run awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$sample" "$good"
        [ "$status" -eq 1 ]
        [ "${#lines[@]}" -eq 1 ]
        [[ "$output" == "$sample:2:"* ]]
        run awk -f "$BATS_TEST_DIRNAME/check-negations.awk" "$good" "$sample"
        [ "$status" -eq 1 ]
        [ "${#lines[@]}" -eq 1 ]
        [[ "$output" == "$sample:2:"* ]]
    done
}

@test "onboard:shellcheck 沒有警告" {
    LC_ALL=C.UTF-8 run shellcheck -S warning -x /repo/onboard/*.sh
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "onboard:腳本沒有註解行" {
    run grep -nE '^\s*#([^!]|$)' /repo/onboard/*.sh
    [ "$status" -ne 0 ]
}

@test "onboard here:--until 做到那一步為止" {
    run h --class cluster --until admin
    [ "$status" -eq 0 ]
    [ "$(steps | tr '\n' ' ')" = "onboard/hostname.sh onboard/admin-account.sh " ]
}

@test "onboard:用安裝系統的帳號登入時,只做到管理帳號,其餘改用管理帳號登入" {
    stub ssh 'for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --login installer
    echo "$output"
    first="$(calls | grep 'onboard/onboard.sh here' | sed -n 1p)"
    second="$(calls | grep 'onboard/onboard.sh here' | sed -n 2p)"
    [[ "$first" == *"installer@192.0.2.21"* ]]
    [[ "$first" == *"--until admin"* ]]
    [[ "$second" == *"opsadmin@192.0.2.21"* ]]
    [[ "$second" == *"--from tailscale"* ]]
}

@test "onboard:onboard.conf.example 每個類別都讀得進來" {
    for c in cluster gpu jetson field jump dgx; do
        run bash /repo/onboard/onboard.sh here --config /repo/onboard/onboard.conf.example --class "$c" --name node-01 --dry-run
        echo "$output"
        [ "$status" -eq 0 ]
    done
}

@test "onboard here:jump 類別原本有共用資料夾時,先移除 NAS 資料夾設定再只裝個人資料夾" {
    mkdir -p "$R/ldap"; printf '#!/bin/bash\necho "ldap/remove-nas-folders.sh $*" >> %s/log/steps\n' "$T" > "$R/ldap/remove-nas-folders.sh"
    printf 'personal homes nas-home\nshared share nas-share\n' > /etc/nas-folders.conf
    run h --class jump --from folders --until folders
    rm -f /etc/nas-folders.conf
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(steps | tr '\n' ' ')" = "ldap/remove-nas-folders.sh ldap/install-nas-folders.sh " ]
    grep -q '^ldap/remove-nas-folders.sh here' "$T/log/steps"
}

@test "onboard here:jump 類別沒有共用資料夾時不移除" {
    mkdir -p "$R/ldap"; printf '#!/bin/bash\necho "ldap/remove-nas-folders.sh $*" >> %s/log/steps\n' "$T" > "$R/ldap/remove-nas-folders.sh"
    printf 'personal homes nas-home\n' > /etc/nas-folders.conf
    run h --class jump --from folders --until folders
    rm -f /etc/nas-folders.conf
    [ "$status" -eq 0 ]
    [ "$(steps | tr '\n' ' ')" = "ldap/install-nas-folders.sh " ]
}

@test "onboard here:jump 類別的驗證帶入可登入群組與不掛共用資料夾" {
    run h --class jump
    [ "$status" -eq 0 ]
    grep '^onboard/verify.sh' "$T/log/steps" | grep -q -- '--allow-groups grp-a'
    grep '^onboard/verify.sh' "$T/log/steps" | grep -q -- '--no-shared'
}

@test "onboard here:只有驗證沒過時,說明步驟都完成了,結束碼 2" {
    printf '#!/bin/bash\nexit 1\n' > "$R/onboard/verify.sh"
    run h --class cluster
    echo "$output"
    [ "$status" -eq 2 ]
    [[ "$output" == *"步驟都完成"* ]]
}

@test "onboard here:個人與共用資料夾都是 none 時不呼叫 install,有設定時移除" {
    mkdir -p "$R/ldap"; printf '#!/bin/bash\necho "ldap/remove-nas-folders.sh $*" >> %s/log/steps\n' "$T" > "$R/ldap/remove-nas-folders.sh"
    printf 'CLASS_bare_ALLOW=grp-a\nCLASS_bare_SUDO=grp-a\nCLASS_bare_PERSONAL=none\nCLASS_bare_SHARED=none\n' >> "$T/onboard.conf"
    run h --class bare --from folders --until folders
    [ "$status" -eq 0 ]
    [ ! -e "$T/log/steps" ]
    printf 'personal homes nas-home\n' > /etc/nas-folders.conf
    run h --class bare --from folders --until folders
    rm -f /etc/nas-folders.conf
    [ "$status" -eq 0 ]
    [ "$(steps | tr '\n' ' ')" = "ldap/remove-nas-folders.sh " ]
}

@test "onboard here:類別的 PASSWORD_LOGIN_OK 帶給驗證" {
    printf 'CLASS_kept_ALLOW=grp-a\nCLASS_kept_SUDO=grp-a\nCLASS_kept_PASSWORD_LOGIN_OK=keptuser\n' >> "$T/onboard.conf"
    run h --class kept --from verify
    [ "$status" -eq 0 ]
    grep '^onboard/verify.sh' "$T/log/steps" | grep -q -- '--password-login-ok keptuser'
}

@test "onboard here:沒有設定 PASSWORD_LOGIN_OK 時驗證不帶這個參數" {
    run h --class cluster --from verify
    [ "$status" -eq 0 ]
    ! grep '^onboard/verify.sh' "$T/log/steps" | grep -q -- '--password-login-ok'
}

@test "onboard here:個人與共用資料夾都是 none 時驗證帶 --no-folders" {
    printf 'CLASS_bare_ALLOW=grp-a\nCLASS_bare_SUDO=grp-a\nCLASS_bare_PERSONAL=none\nCLASS_bare_SHARED=none\n' >> "$T/onboard.conf"
    run h --class bare --from verify
    [ "$status" -eq 0 ]
    grep '^onboard/verify.sh' "$T/log/steps" | grep -q -- '--no-folders'
}

@test "onboard:SSH 連線本身走 tailscale(IPv6)時停止,不執行任何步驟" {
    stub ssh 'for a; do case "$a" in *SSH_CONNECTION*) echo fd7a:115c:a1e0::5 ;; *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"tailscale"* ]]
    ! calls | grep -q 'onboard/onboard.sh here' || false
}

@test "onboard:SSH 連線走 tailscale0 網卡時也停止" {
    stub ssh 'for a; do case "$a" in *SSH_CONNECTION*) printf "192.0.2.21\n5: tailscale0    inet 192.0.2.21/32\n" ;; *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01
    [ "$status" -ne 0 ]
    ! calls | grep -q 'onboard/onboard.sh here' || false
}

@test "onboard:目標機器沒有 tailscale0 網卡時照常執行" {
    stub ip 'echo "Device \"tailscale0\" does not exist." >&2; exit 1'
    stub ssh 'for a; do case "$a" in *SSH_CONNECTION*) SSH_CONNECTION="198.51.100.9 50000 192.0.2.21 22" bash -c "$a"; exit $? ;; *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --until tailscale
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep -q 'onboard/onboard.sh here'
}

@test "onboard:遠端模式不認得的步驟時不連線" {
    stub ssh
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --skip nosuch
    [ "$status" -ne 0 ]
    ! calls | grep -q ssh || false
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --from verify --until hostname
    [ "$status" -ne 0 ]
    ! calls | grep -q ssh || false
}

@test "onboard:密碼檔權限不是 600 時停止" {
    printf 'pw\n' > "$T/bind"; chmod 644 "$T/bind"
    stub ssh
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --bind-pw-file "$T/bind"
    [ "$status" -ne 0 ]
    [[ "$output" == *"600"* ]]
    ! calls | grep -q ssh || false
}

@test "onboard:複製的 tar 不含設定檔與密碼檔,密碼只送到要做 ldap 的那一段" {
    printf 's3cret-pw\n' > "$T/bind"; chmod 600 "$T/bind"
    printf 'x\n' > "$R/onboard/onboard.conf"; printf 'x\n' > "$R/onboard/a.pw"
    stub ssh 'for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; "tar -xf"*) tar -tf - > '"$T"'/tarlist; exit 0 ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --login installer --bind-pw-file "$T/bind"
    echo "$output"
    ! grep -q 'onboard/onboard.conf' "$T/tarlist" || false
    ! grep -q 'a.pw' "$T/tarlist" || false
    [ "$(calls | grep -c 'cat > /tmp/onboard.rd/bind')" -eq 1 ]
    calls | grep 'installer@' | grep -vq 'cat > /tmp/onboard.rd/bind'
    ! calls | grep 'installer@' | grep -q 'cat > /tmp/onboard.rd/bind' || false
}

@test "onboard:沒有做到 verify 時不做電腦端的管理帳號檢查" {
    stub ssh 'for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --until ldap
    echo "$output"
    [ "$status" -eq 0 ]
    ! calls | grep -q 'PubkeyAuthentication=no' || false
}

@test "onboard here:不是 root 時停止" {
    run su nobody -s /bin/bash -c "ONBOARD_ROOT=$R bash /repo/onboard/onboard.sh here --config $T/onboard.conf --class cluster --name node-01"
    [ "$status" -ne 0 ]
    [[ "$output" == *"root"* ]]
}

gpu_conf() { printf 'CLASS_gpu_ALLOW=grp-a\nCLASS_gpu_SUDO=grp-a\nCLASS_gpu_GPU=yes\n' >> "$T/onboard.conf"; sed -i 's/^SKIP=monitor$/SKIP=/' "$T/onboard.conf"; }

@test "onboard here:gpu 類別在 monitor 之後裝 GPU exporter,用預先下載的檔案" {
    gpu_conf
    mkdir -p "$T/stage/gpu"
    run h --class gpu --from monitor --stage "$T/stage"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(steps | tr '\n' ' ')" = "monitor/client/install-node-exporter.sh monitor/client/install-gpu-exporter.sh onboard/verify.sh " ]
    grep -q "^monitor/client/install-gpu-exporter.sh here --src $T/stage/gpu" "$T/log/steps"
}

@test "onboard here:沒有 GPU 的類別不裝 GPU exporter" {
    sed -i 's/^SKIP=monitor$/SKIP=/' "$T/onboard.conf"
    run h --class cluster --from monitor
    [ "$status" -eq 0 ]
    ! grep -q install-gpu-exporter "$T/log/steps" || false
}

@test "onboard here:有預先存好的 node-exporter 映像檔時先 docker load" {
    sed -i 's/^SKIP=monitor$/SKIP=/' "$T/onboard.conf"
    mkdir -p "$T/stage"; : > "$T/stage/node-exporter.tar"
    stub docker
    run h --class cluster --from monitor --until monitor --stage "$T/stage"
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep -q "docker load -i $T/stage/node-exporter.tar"
    grep -q '^monitor/client/install-node-exporter.sh here' "$T/log/steps"
}

@test "onboard here:驗證帶入 monitor 與 GPU exporter" {
    gpu_conf
    run h --class gpu --from verify
    [ "$status" -eq 0 ]
    grep '^onboard/verify.sh' "$T/log/steps" | grep -q -- '--gpu-exporter'
    grep '^onboard/verify.sh' "$T/log/steps" | grep -vq -- 'monitor,'
}

@test "onboard:遠端模式在這台電腦準備 node-exporter 映像檔與 GPU exporter 檔案" {
    gpu_conf
    printf 'IMAGE="prom/node-exporter:v0.0.1"\n' > "$R/monitor/client/install-node-exporter.sh"
    printf '#!/bin/bash\nset -euo pipefail\nfetch_for() { touch "$1/$2-$3"; }\nMODE=remote\necho should-not-run >&2; exit 9\n' > "$R/monitor/client/install-gpu-exporter.sh"
    stub docker 'if [ "$1" = save ]; then : > "$3"; fi'
    stub ssh 'for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; *uname*) printf "x86_64 nvidia\n" ;; "tar -xf"*) tar -tf - > '"$T"'/tarlist; exit 0 ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class gpu --name node-01
    echo "$output"
    calls | grep -q 'docker pull --platform linux/amd64 prom/node-exporter:v0.0.1'
    calls | grep -q 'docker save -o'
    grep -q 'stage/node-exporter.tar' "$T/tarlist"
    grep -q 'stage/gpu/nvidia-x86_64' "$T/tarlist"
    calls | grep 'onboard/onboard.sh here' | grep -q -- '--stage /tmp/onboard.rd/stage'
}

@test "onboard:install-gpu-exporter.sh 的 MODE=remote 之前只有設定與函式" {
    run bash -c 'source <(sed "/^MODE=remote/,\$d" /repo/monitor/client/install-gpu-exporter.sh); declare -F fetch_for get_file nvidia_file >/dev/null && echo defined'
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$output" = defined ]
}

@test "onboard:走 tailscale 但跳過 tailscale 步驟時照常執行" {
    stub ssh 'for a; do case "$a" in *SSH_CONNECTION*) printf "192.0.2.21\n5: tailscale0    inet 192.0.2.21/32\n" ;; *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --skip tailscale
    echo "$output"
    calls | grep -q 'onboard/onboard.sh here'
}

@test "onboard:範例設定檔 cluster、gpu、jetson 不跳過 monitor,gpu、jetson 裝 GPU exporter" {
    for c in cluster gpu jetson; do
        run bash /repo/onboard/onboard.sh here --config /repo/onboard/onboard.conf.example --class "$c" --name node-01 --dry-run
        [[ "$output" == *"monitor"* ]]
    done
    for c in gpu jetson; do
        run bash /repo/onboard/onboard.sh here --config /repo/onboard/onboard.conf.example --class "$c" --name node-01 --dry-run
        [[ "$output" == *"install-gpu-exporter.sh"* ]]
    done
}

@test "onboard:範例設定的 jetson 類別讓管理者、GPU 使用者、Jetson 使用者登入" {
    run bash /repo/onboard/onboard.sh here --config /repo/onboard/onboard.conf.example --class jetson --name node-01 --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    grep 'install-sssd-ldap.sh' <<< "$output" | grep -q -- '--allow-groups group-admins,group-gpu,group-jetson '
    grep 'install-sssd-ldap.sh' <<< "$output" | grep -Eq -- '--sudo-groups group-admins( |$)'
}

@test "onboard:範例設定的 jump 類別讓管理者與一般使用者登入,只有管理者 sudo" {
    run bash /repo/onboard/onboard.sh here --config /repo/onboard/onboard.conf.example --class jump --name node-01 --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    grep 'install-sssd-ldap.sh' <<< "$output" | grep -q -- '--allow-groups group-admins,group-users '
    grep 'install-sssd-ldap.sh' <<< "$output" | grep -Eq -- '--sudo-groups group-admins( |$)'
}

@test "onboard:範例設定的 jump 類別不裝監控,驗證不查 9100" {
    run bash /repo/onboard/onboard.sh here --config /repo/onboard/onboard.conf.example --class jump --name node-01 --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" != *"install-node-exporter.sh"* ]]
    [[ "$output" != *"install-gpu-exporter.sh"* ]]
    grep 'onboard/verify.sh' <<< "$output" | grep -Eq -- '--skip [^ ]*monitor'
}

@test "onboard:範例設定的 jump 類別也裝 rootless docker" {
    run bash /repo/onboard/onboard.sh here --config /repo/onboard/onboard.conf.example --class jump --name node-01 --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"install-rootless-docker.sh here"* ]]
    [[ "$output" != *"install-rootless-docker.sh remove"* ]]
    [[ "$output" == *"install-docker-access.sh remove"* ]]
}

@test "onboard:範例設定的 dgx 類別也裝 rootless docker,拿掉 LDAP 群組的 rootful 權限" {
    run bash /repo/onboard/onboard.sh here --config /repo/onboard/onboard.conf.example --class dgx --name node-01 --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"install-rootless-docker.sh here"* ]]
    [[ "$output" != *"install-rootless-docker.sh remove"* ]]
    [[ "$output" == *"install-docker-access.sh remove"* ]]
    grep 'onboard/verify.sh' <<< "$output" | grep -q -- '--docker remove .*--rootless yes'
}

@test "onboard:範例設定的 dgx 類別不跳過 docker 與 rootless" {
    grep -q '^CLASS_dgx_ALLOW=' /repo/onboard/onboard.conf.example
    ! grep -E '^CLASS_dgx_SKIP=' /repo/onboard/onboard.conf.example | grep -Eq '(=|,)(docker|rootless)(,|$)' || false
    ! grep -Eq '^CLASS_dgx_(DOCKER=skip|ROOTLESS=no)$' /repo/onboard/onboard.conf.example || false
}

@test "onboard:範例設定的 jump 類別讓管理者與一般使用者登入,只有管理者有 sudo" {
    run bash /repo/onboard/onboard.sh here --config /repo/onboard/onboard.conf.example --class jump --name node-01 --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    grep 'install-sssd-ldap.sh install' <<< "$output" | grep -q -- '--allow-groups group-admins,group-users --sudo-groups group-admins '
    grep 'onboard/verify.sh' <<< "$output" | grep -q -- '--sudo-groups group-admins --allow-groups group-admins,group-users '
}

@test "onboard here:--skip 給多次時合併" {
    run h --class cluster --skip syslog --skip engine --skip docker --skip rootless --from folders
    [ "$status" -eq 0 ]
    [ "$(steps | tr '\n' ' ')" = "ldap/install-nas-folders.sh onboard/host-audit.sh onboard/host-noise.sh onboard/mdns.sh onboard/verify.sh " ]
}

@test "onboard:install-gpu-exporter.sh 沒有 MODE=remote 時停止,不 source" {
    gpu_conf
    printf 'IMAGE="prom/node-exporter:v0.0.1"\n' > "$R/monitor/client/install-node-exporter.sh"
    printf '#!/bin/bash\ntouch %s/sourced\n' "$T" > "$R/monitor/client/install-gpu-exporter.sh"
    stub docker 'if [ "$1" = save ]; then : > "$3"; fi'
    stub ssh 'for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; *uname*) printf "x86_64 nvidia\n" ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class gpu --name node-01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"MODE=remote"* ]]
    [ ! -e "$T/sourced" ]
    ! calls | grep -q 'onboard/onboard.sh here' || false
}

@test "onboard:電腦端 pull 改到既有的 tag 時,save 後改回原本的映像檔" {
    sed -i 's/^SKIP=monitor$/SKIP=/' "$T/onboard.conf"
    printf 'IMAGE="prom/node-exporter:v0.0.1"\n' > "$R/monitor/client/install-node-exporter.sh"
    stub docker 'case "$1" in image) [ -e '"$T"'/pulled ] && echo sha256:new || echo sha256:old ;; pull) touch '"$T"'/pulled ;; save) : > "$3" ;; esac'
    stub ssh 'for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; *uname*) printf "aarch64 none\n" ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01
    echo "$output"
    calls | grep -q 'docker pull --platform linux/arm64 prom/node-exporter:v0.0.1'
    calls | grep -q 'docker tag sha256:old prom/node-exporter:v0.0.1'
}

@test "onboard here:載入的映像檔架構不對時停止" {
    sed -i 's/^SKIP=monitor$/SKIP=/' "$T/onboard.conf"
    mkdir -p "$T/stage"; : > "$T/stage/node-exporter.tar"
    printf 'prom/node-exporter:v0.0.1 amd64\n' > "$T/stage/node-exporter.meta"
    stub docker 'case "$1" in image) echo arm64 ;; esac'
    run h --class cluster --from monitor --until monitor --stage "$T/stage"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"amd64"* ]]
    ! grep -q install-node-exporter "$T/log/steps" || false
}

@test "onboard here:載入的映像檔架構正確時繼續" {
    sed -i 's/^SKIP=monitor$/SKIP=/' "$T/onboard.conf"
    mkdir -p "$T/stage"; : > "$T/stage/node-exporter.tar"
    printf 'prom/node-exporter:v0.0.1 amd64\n' > "$T/stage/node-exporter.meta"
    stub docker 'case "$1" in image) echo amd64 ;; esac'
    run h --class cluster --from monitor --until monitor --stage "$T/stage"
    [ "$status" -eq 0 ]
    grep -q install-node-exporter "$T/log/steps"
}

@test "onboard:遠端模式把 --stage 的 rootless/ 帶到目標機器(#242 B-M4c)" {
    gpu_conf
    printf 'IMAGE="prom/node-exporter:v0.0.1"\n' > "$R/monitor/client/install-node-exporter.sh"
    printf '#!/bin/bash\nset -euo pipefail\nfetch_for() { touch "$1/$2-$3"; }\nMODE=remote\nexit 9\n' > "$R/monitor/client/install-gpu-exporter.sh"
    stub docker 'if [ "$1" = save ]; then : > "$3"; fi'
    mkdir -p "$T/st/rootless"
    : > "$T/st/rootless/docker-ce-rootless-extras_29.0.0-1~ubuntu.24.04~noble_amd64.deb"
    stub ssh 'for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; *uname*) printf "x86_64 nvidia\n" ;; "tar -xf"*) tar -tf - > '"$T"'/tarlist; exit 0 ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class gpu --name node-01 --stage "$T/st"
    echo "$output"
    grep -q 'stage/rootless/docker-ce-rootless-extras_29.0.0-1~ubuntu.24.04~noble_amd64.deb' "$T/tarlist"
    calls | grep 'onboard/onboard.sh here' | grep -q -- '--stage /tmp/onboard.rd/stage'
}

@test "onboard here:設定檔沒寫 SHARED 時預設掛 lab-share、public-share" {
    sed -i '/^SHARED=/d' "$T/onboard.conf"
    run h --class cluster
    [ "$status" -eq 0 ]
    grep -q '^ldap/install-nas-folders.sh install --nas 192.0.2.10 --personal homes:nas-home --shared lab-share:nas-lab-share --shared public-share:nas-public-share --yes' "$T/log/steps"
}

@test "onboard here:--merge-to-ldap 在還沒裝 LDAP 的新機器上,先裝 LDAP 再併入" {
    printf '#!/bin/bash\necho "ldap/install-sssd-ldap.sh $*" >> %s/log/steps\ntouch %s/sssd-installed\n' "$T" "$T" > "$R/ldap/install-sssd-ldap.sh"
    printf '#!/bin/bash\necho "ldap/fix-local-uid.sh $*" >> %s/log/steps\ncase " $* " in *" --merge-to-ldap "*) [ -e %s/sssd-installed ] || { echo "LDAP 查不到(這台裝好 LDAP 了嗎?)" >&2; exit 1; } ;; esac\n' "$T" "$T" > "$R/ldap/fix-local-uid.sh"
    run h --class cluster --merge-to-ldap alice
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(steps | tr '\n' ' ')" = "onboard/hostname.sh onboard/admin-account.sh onboard/remove-tailscale.sh onboard/time-sync.sh ldap/install-sssd-ldap.sh ldap/fix-local-uid.sh ldap/install-home-perms.sh ldap/install-nas-folders.sh onboard/docker-engine.sh ldap/install-rootless-docker.sh ldap/install-docker-access.sh syslog/install-syslog.sh onboard/host-audit.sh onboard/host-noise.sh onboard/mdns.sh onboard/verify.sh " ]
    grep -q '^ldap/install-sssd-ldap.sh .*--merge-to-ldap alice' "$T/log/steps"
    grep -q '^ldap/fix-local-uid.sh here --yes --merge-to-ldap alice' "$T/log/steps"
}

@test "onboard here:沒有 --merge-to-ldap 時 uid 仍在 ldap 前面" {
    run h --class cluster --from uid --until ldap
    [ "$status" -eq 0 ]
    [ "$(steps | tr '\n' ' ')" = "ldap/fix-local-uid.sh ldap/install-sssd-ldap.sh " ]
}

@test "onboard:遠端模式 --merge-to-ldap 時,目標機器收到併入參數與新順序的範圍" {
    stub ssh 'for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --merge-to-ldap alice --from ldap --until uid
    echo "$output"
    here="$(calls | grep 'onboard/onboard.sh here')"
    [[ "$here" == *"--from ldap"* ]]
    [[ "$here" == *"--until uid"* ]]
    [[ "$here" == *"--merge-to-ldap alice"* ]]
}

@test "onboard:--merge-to-ldap 含管理帳號時停止,不執行任何步驟" {
    run h --class cluster --merge-to-ldap alice,opsadmin
    [ "$status" -ne 0 ]
    [[ "$output" == *"opsadmin"* ]]
    [ ! -s "$T/log/steps" ]
}

one_remote() { bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host node-01 --class cluster --name node-01 --skip verify --no-nfs-allow --one-session "$@"; }

@test "onboard:--one-session 時整台只問一次 sudo,用安裝帳號從現在的 IP 連線,續租交給主機" {
    printf 's3cret-pw\n' > "$T/bind"; chmod 600 "$T/bind"
    stub ssh 'for a; do case "$a" in *SSH_CONNECTION*) echo 192.0.2.160 ;; *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run one_remote --session-id t1 --login installer --bind-pw-file "$T/bind" --connect-ip 192.0.2.160 --host-key-alias ip.lab.node-01 --renew-to 192.0.2.45 --renew-mac 02:00:00:00:00:01 --renew-wait 5
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(calls | grep -c sudo)" -eq 1 ]
    line="$(calls | grep sudo)"
    [[ "$line" == *"-o HostName=192.0.2.160 -o HostKeyAlias=ip.lab.node-01"* ]]
    [[ "$line" == *"installer@node-01"* ]]
    [[ "$line" == *"--one-session --session-id t1 --renew-wait 5 --renew-to 192.0.2.45 --renew-mac 02:00:00:00:00:01 --connect-ip 192.0.2.160"* ]]
    [[ "$line" != *"--until"* ]]
    ! calls | grep -q 's3cret-pw'
}

@test "onboard:--one-session 的連線中斷時,用管理帳號的 key 重新連線讀主機上的記錄與結束碼,不再問 sudo" {
    echo 0 > "$T/rc"
    stub ssh 'for a; do case "$a" in *SSH_CONNECTION*) echo 192.0.2.160 ;; *mktemp*) echo /tmp/onboard.rd ;; *"sudo bash"*) exit 255 ;; *"test -r /var/log/onboard/t2.log"*) exit 0 ;; *"tail -n"*) echo remote-log-line; exit 0 ;; *"cat /var/log/onboard/t2.rc"*) cat "$T/rc"; exit 0 ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run one_remote --session-id t2 --login installer --connect-ip 192.0.2.160 --renew-to 192.0.2.45 --renew-mac 02:00:00:00:00:01 --renew-wait 1
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"remote-log-line"* ]]
    [ "$(calls | grep -c sudo)" -eq 1 ]
    calls | grep 'tail -n' | grep -q 'BatchMode=yes.*opsadmin@node-01'
    ! calls | grep -q 'rm -rf /tmp/onboard.rd' || false
    echo 2 > "$T/rc"; : > "$T/log/calls"
    run one_remote --session-id t2 --login installer --connect-ip 192.0.2.160 --renew-to 192.0.2.45 --renew-mac 02:00:00:00:00:01 --renew-wait 1
    [ "$status" -eq 2 ]
    echo 3 > "$T/rc"
    run one_remote --session-id t2 --stop-without-docker
    [ "$status" -eq 3 ]
    [[ "$output" == *"--from rootless"* ]]
}

@test "onboard:--one-session 重新連線後 unit 已經結束卻沒有結束碼時停下,不一直等" {
    stub ssh 'for a; do case "$a" in *SSH_CONNECTION*) echo 192.0.2.160 ;; *mktemp*) echo /tmp/onboard.rd ;; *"sudo bash"*) exit 255 ;; *"test -r /var/log/onboard/t28.log"*) exit 0 ;; *"tail -n"*) echo remote-log-line; exit 0 ;; *"cat /var/log/onboard/t28.rc"*) exit 0 ;; *"systemctl show -p ActiveState --value onboard-t28") echo failed; exit 0 ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run timeout 30 bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host node-01 --class cluster --name node-01 --skip verify --no-nfs-allow --one-session --session-id t28 --login installer --renew-wait 1
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$status" -ne 124 ]
    [[ "$output" == *"/var/log/onboard/t28.log"* ]]
    calls | grep 'tail -n' | grep -q 'ActiveState'
}

one_host_stubs() {
    stub systemd-run 'e=(T="$T"); while [ $# -gt 0 ] && [ "$1" != -- ]; do case "$1" in --setenv=*) e+=("${1#--setenv=}") ;; esac; shift; done; shift; echo unit-start >> "$T/log/steps"; exec env -i "${e[@]}" "$@"'
    stub systemctl 'case "$*" in "show -p ActiveState --value "*) echo inactive; exit 0 ;; *NetworkManager*) exit 0 ;; esac; exit 1'
    stub nmcli 'case "$*" in *"GENERAL.CON-UUID device show eth1") echo u-1 ;; *"ipv4.method connection show uuid u-1") cat "$T/method" 2>/dev/null || echo auto ;; "connection up uuid u-1 ifname eth1") echo renew >> "$T/log/steps"; touch "$T/renewed" ;; esac'
    stub ip 'case "$*" in "-o link show") echo "1: lo: <LOOPBACK> mtu 65536 link/loopback 00:00:00:00:00:00 brd 00:00:00:00:00:00"; echo "2: eth1: <BROADCAST> mtu 1500 link/ether 02:00:00:00:00:01 brd ff:ff:ff:ff:ff:ff" ;; "-4 -o addr show dev eth1") if [ -f "$T/renewed" ]; then echo "2: eth1    inet 192.0.2.45/24 brd 192.0.2.255 scope global eth1"; else echo "2: eth1    inet 192.0.2.160/24 brd 192.0.2.255 scope global eth1"; fi ;; esac'
    printf 's3cret-pw\n' > "$T/bind"; chmod 600 "$T/bind"
}
one_here() { h --class cluster --one-session --connect-ip 192.0.2.160 --renew-to 192.0.2.45 --renew-mac 02:00:00:00:00:01 --renew-wait 3 "$@"; }

@test "onboard here:--one-session 在 systemd 的暫時服務裡跑,續租排在 folders 前面,記錄與結束碼寫在 /var/log/onboard" {
    one_host_stubs
    run one_here --session-id t3 --bind-pw-file "$T/bind"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(calls | grep -c '^systemd-run')" -eq 1 ]
    [ "$(steps | tr '\n' ' ')" = "onboard/hostname.sh onboard/admin-account.sh unit-start onboard/remove-tailscale.sh onboard/time-sync.sh ldap/fix-local-uid.sh ldap/install-sssd-ldap.sh ldap/install-home-perms.sh renew ldap/install-nas-folders.sh onboard/docker-engine.sh ldap/install-rootless-docker.sh ldap/install-docker-access.sh syslog/install-syslog.sh onboard/host-audit.sh onboard/host-noise.sh onboard/mdns.sh onboard/verify.sh " ]
    grep -q 'install-sssd-ldap.sh .* secrets=s3cret-pw' "$T/log/steps"
    [ "$(cat /var/log/onboard/t3.rc)" = 0 ]
    grep -q 'renew' /var/log/onboard/t3.log
    ! grep -q 's3cret-pw' /var/log/onboard/t3.log || false
    rm -f /var/log/onboard/t3.*
}

@test "onboard here:--one-session 沒有密碼檔時一開始就問 LDAP 查詢帳號的密碼,不顯示" {
    one_host_stubs
    run bash -c "printf 'pw-typed\n' | ONBOARD_ROOT=$R bash /repo/onboard/onboard.sh here --config $T/onboard.conf --name node-01 --class cluster --one-session --session-id t4"
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q 'install-sssd-ldap.sh .* secrets=pw-typed' "$T/log/steps"
    [[ "$output" != *"pw-typed"* ]]
    rm -f /var/log/onboard/t4.*
}

@test "onboard here:--one-session 已經在保留的 IP 時不續租" {
    one_host_stubs; touch "$T/renewed"
    run one_here --session-id t5 --bind-pw-file "$T/bind"
    [ "$status" -eq 0 ]
    ! grep -qx renew "$T/log/steps" || false
    rm -f /var/log/onboard/t5.*
}

@test "onboard here:--one-session 網卡不是 DHCP 時一開始就停,不執行任何步驟" {
    one_host_stubs; echo manual > "$T/method"
    run one_here --session-id t6 --bind-pw-file "$T/bind"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"DHCP"* ]]
    [ ! -s "$T/log/steps" ]
    ! calls | grep -q '^systemd-run'
}

@test "onboard here:--one-session 這次連線的 IP 不在那張網卡上時停止" {
    one_host_stubs
    run h --class cluster --one-session --session-id t7 --bind-pw-file "$T/bind" --connect-ip 192.0.2.99 --renew-to 192.0.2.45 --renew-mac 02:00:00:00:00:01
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/steps" ]
}

@test "onboard here:--stop-without-docker 時主機沒有 docker 就在 monitor 前停下,結束碼 3" {
    command -v docker >/dev/null 2>&1 && skip "測試容器有 docker"
    one_host_stubs; touch "$T/renewed"
    sed -i '/^SKIP=monitor$/d' "$T/onboard.conf"
    echo 'CLASS_cluster_ROOTLESS=no' >> "$T/onboard.conf"
    run h --class cluster --one-session --session-id t8 --bind-pw-file "$T/bind" --stop-without-docker
    rc="$(cat /var/log/onboard/t8.rc)" || rc=""
    echo "$output"
    rm -f /var/log/onboard/t8.*
    [ "$status" -eq 3 ]
    grep -q '^syslog/install-syslog.sh' "$T/log/steps"
    ! grep -q 'install-node-exporter' "$T/log/steps" || false
    [ "$rc" = 3 ]
    [[ "$output" == *"--from monitor"* ]]
}

@test "onboard here:--stop-without-docker 時主機沒有 docker,rootless 預設開啟,就在 rootless 前停下,結束碼 3" {
    command -v docker >/dev/null 2>&1 && skip "測試容器有 docker"
    one_host_stubs; touch "$T/renewed"
    sed -i '/^SKIP=monitor$/d' "$T/onboard.conf"
    run h --class cluster --one-session --session-id t30 --bind-pw-file "$T/bind" --stop-without-docker
    rc="$(cat /var/log/onboard/t30.rc)" || rc=""
    echo "$output"
    rm -f /var/log/onboard/t30.*
    [ "$status" -eq 3 ]
    grep -q '^ldap/install-nas-folders.sh' "$T/log/steps"
    ! grep -q '^ldap/install-rootless-docker.sh' "$T/log/steps" || false
    ! grep -q '^ldap/install-docker-access.sh' "$T/log/steps" || false
    ! grep -q '^syslog/install-syslog.sh' "$T/log/steps" || false
    [ "$rc" = 3 ]
    [[ "$output" == *"--from rootless"* ]]
}

@test "onboard here:--one-session 的密碼檔在上傳的暫存目錄時,搬走後刪掉,步驟照常拿到密碼" {
    one_host_stubs
    d="$(mktemp -d /tmp/onboard.XXXXXX)"; cp "$T/bind" "$d/bind"; chmod 600 "$d/bind"
    run one_here --session-id t20 --bind-pw-file "$d/bind"
    echo "$output"
    left=0; [ ! -e "$d/bind" ] || left=1
    rm -rf "$d"; rm -f /var/log/onboard/t20.*
    [ "$status" -eq 0 ]
    grep -q 'install-sssd-ldap.sh .* secrets=s3cret-pw' "$T/log/steps"
    [ "$left" -eq 0 ]
}

@test "onboard here:--one-session 的網卡由 systemd-networkd 管理時,用 reconfigure 重新要 IP(renew 只續舊租約,換不到保留的 IP)" {
    one_host_stubs
    stub systemctl 'case "$*" in "show -p ActiveState --value "*) echo inactive; exit 0 ;; *systemd-networkd*) exit 0 ;; esac; exit 1'
    stub ip 'case "$*" in "-o link show") echo "1: lo: <LOOPBACK> mtu 65536 link/ether 02:00:00:00:00:01 brd ff:ff:ff:ff:ff:ff" ;; "-4 -o addr show dev lo") if [ -f "$T/renewed" ]; then echo "1: lo    inet 192.0.2.45/24 scope global lo"; else echo "1: lo    inet 192.0.2.160/24 scope global lo"; fi ;; esac'
    stub networkctl 'case "$*" in "reconfigure lo") echo renew >> "$T/log/steps"; touch "$T/renewed" ;; esac'
    mkdir -p /run/systemd/netif/leases; touch "/run/systemd/netif/leases/$(cat /sys/class/net/lo/ifindex)"
    run one_here --session-id t21 --bind-pw-file "$T/bind"
    echo "$output"
    rm -f "/run/systemd/netif/leases/$(cat /sys/class/net/lo/ifindex)" /var/log/onboard/t21.*
    [ "$status" -eq 0 ]
    calls | grep -qx 'networkctl reconfigure lo'
    run grep -q '^networkctl renew' "$T/log/calls"
    [ "$status" -ne 0 ]
    grep -qx renew "$T/log/steps"
}

@test "onboard here:--one-session 換到保留的 IP 後重新啟動執行中的 sssd,驗證時 LDAP 不會因為剛換 IP 而離線" {
    one_host_stubs
    stub systemctl 'case "$*" in "show -p ActiveState --value "*) echo inactive; exit 0 ;; *NetworkManager*) exit 0 ;; "is-active --quiet sssd") exit 0 ;; "try-restart sssd") echo sssd-restart >> "$T/log/steps"; exit 0 ;; esac; exit 1'
    run one_here --session-id t22 --bind-pw-file "$T/bind"
    echo "$output"
    rm -f /var/log/onboard/t22.*
    [ "$status" -eq 0 ]
    [ "$(steps | grep -E '^(renew|sssd-restart|ldap/install-nas-folders.sh)$' | tr '\n' ' ')" = "renew sssd-restart ldap/install-nas-folders.sh " ]
}

@test "onboard here:--one-session 只有 ldap 拿得到密碼,TMPDIR 不是 /tmp 時密碼暫存目錄也會清掉" {
    one_host_stubs
    mkdir -p "$T/tmpd"
    TMPDIR="$T/tmpd" run one_here --session-id t23 --bind-pw-file "$T/bind"
    echo "$output"
    rm -f /var/log/onboard/t23.*
    [ "$status" -eq 0 ]
    grep -q 'install-sssd-ldap.sh .* secrets=s3cret-pw' "$T/log/steps"
    [ "$(grep -c 'secrets=s3cret-pw' "$T/log/steps")" -eq 1 ]
    [ -z "$(ls -A "$T/tmpd")" ]
}

@test "onboard here:--one-session 的 systemd-run 沒有啟動成功時,密碼暫存目錄也會清掉" {
    one_host_stubs
    stub systemd-run 'exit 1'
    stub systemctl 'case "$*" in *NetworkManager*) exit 0 ;; "show -p ActiveState --value onboard-t24") echo inactive; exit 0 ;; esac; exit 1'
    before="$(ls -d /run/onboard-work.* 2>/dev/null | wc -l)"
    run one_here --session-id t24 --bind-pw-file "$T/bind"
    echo "$output"
    rm -f /var/log/onboard/t24.*
    [ "$status" -ne 0 ]
    [ "$(ls -d /run/onboard-work.* 2>/dev/null | wc -l)" -eq "$before" ]
}

@test "onboard here:--one-session 的 systemd-run 提早結束、但 unit 還在跑或查不到狀態時,不刪密碼暫存目錄" {
    one_host_stubs
    stub systemd-run 'exit 1'
    for st in activating ""; do
        stub systemctl "case \"\$*\" in *NetworkManager*) exit 0 ;; \"show -p ActiveState --value onboard-t25\") [ -f \"\$T/launched\" ] || { echo inactive; touch \"\$T/launched\"; exit 0; }; echo '$st'; [ -n '$st' ] || exit 1 ;; esac; exit 1"
        rm -f "$T/launched"
        before="$(ls -d /run/onboard-work.* 2>/dev/null | sort)"
        run one_here --session-id t25 --bind-pw-file "$T/bind"
        echo "$output"
        after="$(ls -d /run/onboard-work.* 2>/dev/null | sort)"
        new="$(comm -13 <(echo "$before") <(echo "$after") | grep . || true)"
        rm -rf $new; rm -f /var/log/onboard/t25.*
        [ "$status" -ne 0 ]
        [ -n "$new" ]
    done
}

@test "onboard here:--one-session 查 unit 狀態的指令失敗時,就算有輸出也不刪密碼暫存目錄" {
    one_host_stubs
    stub systemd-run 'exit 1'
    stub systemctl 'case "$*" in *NetworkManager*) exit 0 ;; "show -p ActiveState --value onboard-t29") [ -f "$T/launched" ] || { echo inactive; touch "$T/launched"; exit 0; }; echo inactive; exit 1 ;; esac; exit 1'
    before="$(ls -d /run/onboard-work.* 2>/dev/null | sort)"
    run one_here --session-id t29 --bind-pw-file "$T/bind"
    echo "$output"
    after="$(ls -d /run/onboard-work.* 2>/dev/null | sort)"
    new="$(comm -13 <(echo "$before") <(echo "$after") | grep . || true)"
    rm -rf $new; rm -f /var/log/onboard/t29.*
    [ "$status" -ne 0 ]
    [ -n "$new" ]
}

@test "onboard here:同一個 session 的 unit 還在跑時一開始就停,不建密碼暫存目錄" {
    one_host_stubs
    stub systemctl 'case "$*" in *NetworkManager*) exit 0 ;; "show -p ActiveState --value onboard-t26") echo active ;; esac; exit 1'
    before="$(ls -d /run/onboard-work.* 2>/dev/null | wc -l)"
    run one_here --session-id t26 --bind-pw-file "$T/bind"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"onboard-t26"* ]]
    ! calls | grep -q '^systemd-run' || return 1
    [ "$(ls -d /run/onboard-work.* 2>/dev/null | wc -l)" -eq "$before" ]
}

@test "onboard here:--in-unit 寫不了結束碼時,密碼暫存目錄還是會清掉" {
    one_host_stubs; touch "$T/renewed"
    w="$(mktemp -d /run/onboard-work.XXXXXX)"; cp "$T/bind" "$w/bind"
    mkdir -p /var/log/onboard/t27.rc
    INSTALL_ALL_SECRETS="$w" run h --class cluster --session-id t27 --in-unit
    echo "$output"
    left=0; [ ! -e "$w" ] || left=1
    rm -rf "$w" /var/log/onboard/t27.*
    [ "$left" -eq 0 ]
}

@test "onboard:--one-session 的 ssh 帶 ServerAlive,換 IP 後連線會在幾十秒內結束" {
    stub ssh 'for a; do case "$a" in *SSH_CONNECTION*) echo 192.0.2.160 ;; *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run one_remote --session-id t9 --connect-ip 192.0.2.160 --renew-to 192.0.2.45 --renew-mac 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    calls | grep sudo | grep -q 'ServerAliveInterval='
    calls | grep sudo | grep -q 'ServerAliveCountMax='
}

@test "onboard:--one-session 的 ssh 被訊號結束(例如安裝帳號被登出)時也改成重新連線,不刪主機上的暫存目錄" {
    echo 0 > "$T/rc"
    stub ssh 'for a; do case "$a" in *SSH_CONNECTION*) echo 192.0.2.160 ;; *mktemp*) echo /tmp/onboard.rd ;; *"sudo bash"*) exit 129 ;; *"test -r /var/log/onboard/"*) exit 0 ;; *"tail -n"*) echo remote-log-line; exit 0 ;; *"cat /var/log/onboard/"*) cat "$T/rc"; exit 0 ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run one_remote --session-id t10 --login installer
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"remote-log-line"* ]]
    ! calls | grep -q 'rm -rf /tmp/onboard.rd'
}

@test "onboard:保留的 IP 連不上時,也試舊的 IP 讀主機上的結果" {
    stub ssh 'for a; do case "$a" in *SSH_CONNECTION*) echo 192.0.2.160 ;; *mktemp*) echo /tmp/onboard.rd ;; *"sudo bash"*) exit 255 ;; esac; done; case "$*" in *HostName=192.0.2.160*"test -r /var/log/onboard/"*) exit 0 ;; *HostName=192.0.2.160*"tail -n"*) echo old-ip-log; exit 0 ;; *HostName=192.0.2.160*"cat /var/log/onboard/"*) echo 1; exit 0 ;; *"test -r /var/log/onboard/"*|*"tail -n"*|*"cat /var/log/onboard/"*) exit 255 ;; esac; [ -t 0 ] || cat >/dev/null'
    run one_remote --session-id t11 --connect-ip 192.0.2.160 --host-key-alias ip.lab.node-01 --renew-to 192.0.2.45 --renew-mac 02:00:00:00:00:01 --renew-wait 1
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"old-ip-log"* ]]
    calls | grep 'cat /var/log/onboard/t11.rc' | grep -q 'HostKeyAlias=ip.lab.node-01'
}

@test "桌面修正在 ldap 之後，主機降噪在 syslog 之後" {
    export DESKTOP_RC=0
    run h --class cluster --dry-run
    [ "$status" = 0 ]
    [[ "$output" == *install-sssd-ldap.sh*"desktop/install-desktop-fixes.sh here --yes"*install-home-perms.sh*install-syslog.sh*"onboard/host-noise.sh here"*"onboard/mdns.sh here"*verify.sh* ]]
}

@test "沒有 gdm3 時跳過桌面修正" {
    stub dpkg-query 'exit 1'
    run h --class cluster --from desktop --until desktop
    [ "$status" = 0 ]
    [[ "$output" == *desktop*不用做* ]]
    [ ! -e "$T/log/steps" ]
}

@test "有 gdm3 但桌面檢查不適用就顯示原因並繼續" {
    stub dpkg-query 'echo installed'
    sed -i 's/desktop check/不是 Ubuntu/' "$R/desktop/install-desktop-fixes.sh"
    run h --class cluster --from desktop --until homes
    [ "$status" = 0 ]
    [[ "$output" == *"不是 Ubuntu"*不用做* ]]
    [ "$(steps)" = ldap/install-home-perms.sh ]
}

@test "桌面檢查成功才執行 here，其他錯誤中止" {
    export DESKTOP_RC=1
    run h --class cluster --from desktop --until desktop
    [ "$status" = 1 ]
    [ ! -e "$T/log/steps" ]
    export DESKTOP_RC=0
    run h --class cluster --from desktop --until desktop
    [ "$status" = 0 ]
    [[ "$output" == *"desktop check"* ]]
    grep -F 'desktop/install-desktop-fixes.sh here --yes' "$T/log/steps"
}

@test "onboard:用安裝帳號登入的那一段 ssh 允許密碼登入(蓋過 ssh 設定的 Match),管理帳號那一段不允許" {
    stub ssh 'for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --login installer
    echo "$output"
    calls | grep 'installer@192.0.2.21' | grep -q -- '-o PasswordAuthentication=yes'
    [ "$(calls | grep 'installer@192.0.2.21' | grep -vc -- '-o PasswordAuthentication=yes')" -eq 0 ]
    ! calls | grep 'opsadmin@192.0.2.21' | grep -q PasswordAuthentication || false
}

@test "onboard:--one-session 用安裝帳號連線時允許密碼登入,重新連線用管理帳號時不允許" {
    stub ssh 'for a; do case "$a" in *SSH_CONNECTION*) echo 192.0.2.160 ;; *mktemp*) echo /tmp/onboard.rd ;; *"sudo bash"*) exit 255 ;; *"test -r /var/log/onboard/t41.log"*) exit 0 ;; *"tail -n"*) exit 0 ;; *"cat /var/log/onboard/t41.rc"*) echo 0; exit 0 ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run one_remote --session-id t41 --login installer --connect-ip 192.0.2.160 --renew-to 192.0.2.45 --renew-mac 02:00:00:00:00:01 --renew-wait 1
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep 'sudo bash' | grep -q -- '-o PasswordAuthentication=yes'
    ! calls | grep 'opsadmin@node-01' | grep -q PasswordAuthentication || false
}

hk_stubs() {
    ssh-keygen -q -t ed25519 -N '' -f "$T/hk"; ssh-keygen -q -t ed25519 -N '' -f "$T/hk2"
    FP="$(ssh-keygen -lf "$T/hk.pub" | awk '{print $2}')"; FP2="$(ssh-keygen -lf "$T/hk2.pub" | awk '{print $2}')"
    : > "$T/kh"
    stub ssh 'if [ "$1" = -G ]; then printf "hostname 192.0.2.21\nport 22\nhostkeyalias ip.lab.node-01\nuserknownhostsfile %s ~/.ssh/known_hosts2\n" "$T/kh"; exit 0; fi; for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    stub ssh-keyscan 'echo "192.0.2.21 $(cut -d" " -f1,2 "$T/hk.pub")"'
}
hk_remote() { bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host node-01 --class cluster --name node-01 --skip verify "$@"; }

@test "onboard:--hostkey-fp 相符時把主機金鑰用別名寫進 known_hosts,之後的連線不再接受別的金鑰" {
    hk_stubs
    run hk_remote --hostkey-fp "$FP"
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx "ip.lab.node-01 $(cut -d' ' -f1,2 "$T/hk.pub")" "$T/kh"
    calls | grep 'sudo bash' | grep -q -- '-o StrictHostKeyChecking=yes'
}

@test "onboard:--hostkey-fp 不符時停下,不登入、不寫 known_hosts" {
    hk_stubs
    run hk_remote --hostkey-fp "$FP2"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"指紋"* ]]
    ! calls | grep -q 'sudo' || false
    [ ! -s "$T/kh" ]
}

@test "onboard:known_hosts 已經有這台但指紋不同時停下,不改 known_hosts" {
    hk_stubs
    echo "ip.lab.node-01 $(cut -d' ' -f1,2 "$T/hk2.pub")" > "$T/kh"
    before="$(sha256sum < "$T/kh")"
    run hk_remote --hostkey-fp "$FP"
    echo "$output"
    [ "$status" -ne 0 ]
    ! calls | grep -q 'sudo' || false
    [ "$(sha256sum < "$T/kh")" = "$before" ]
}

@test "onboard:known_hosts 已經有相同的金鑰時不再掃描" {
    hk_stubs
    echo "ip.lab.node-01 $(cut -d' ' -f1,2 "$T/hk.pub")" > "$T/kh"
    run hk_remote --hostkey-fp "$FP"
    [ "$status" -eq 0 ]
    ! calls | grep -q '^ssh-keyscan' || false
    [ "$(wc -l < "$T/kh")" -eq 1 ]
}

@test "onboard:沒給 --hostkey-fp 時不自己掃描,交給 ssh 顯示指紋並詢問" {
    hk_stubs
    run hk_remote
    [ "$status" -eq 0 ]
    ! calls | grep -q '^ssh-keyscan' || false
    ! calls | grep -q 'StrictHostKeyChecking=yes' || false
}

@test "onboard:--hostkey-fp 格式不對時停下,不連線" {
    hk_stubs
    run hk_remote --hostkey-fp 'MD5:aa:bb'
    [ "$status" -ne 0 ]
    ! calls | grep -q '^ssh' || false
}

pw_stubs() {
    printf 'login-s3cret\n' > "$T/lpw"; printf 'admin-s3cret\n' > "$T/apw"; chmod 600 "$T/lpw" "$T/apw"
    stub ssh 'echo "env ${SSH_ASKPASS_REQUIRE:-none} $*" >> "$T/log/env"
if [ -n "${SSH_ASKPASS:-}" ]; then
    "$SSH_ASKPASS" "installer@node-01 password: " > "$T/askpass-out" 2>/dev/null
    "$SSH_ASKPASS" "Are you sure you want to continue connecting (yes/no)? " > "$T/askpass-other" 2>/dev/null < /dev/null; echo $? > "$T/askpass-other-rc"
fi
for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; *"--secrets-stdin"*) n="$(find "$T" -maxdepth 1 -name "stdin-*" | wc -l)"; cat > "$T/stdin-$n"; exit 0 ;; esac; done; [ -t 0 ] || cat >/dev/null'
    printf 'bind-s3cret\n' > "$T/bpw"; chmod 600 "$T/bpw"
}
pw_remote() { bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --login installer --skip verify "$@"; }

@test "onboard:--login-pw-file 時安裝帳號那一段用 SSH_ASKPASS 從檔案帶 ssh 密碼,只試一次,其他提示不給密碼" {
    pw_stubs
    run pw_remote --login-pw-file "$T/lpw" --admin-pw-file "$T/apw" --bind-pw-file "$T/bpw"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat "$T/askpass-out")" = login-s3cret ]
    [ "$(cat "$T/askpass-other-rc")" -ne 0 ]
    ! grep -q s3cret "$T/askpass-other" || false
    grep 'installer@192.0.2.21' "$T/log/env" | grep -q '^env force '
    calls | grep 'installer@192.0.2.21' | grep -q -- '-o NumberOfPasswordPrompts=1'
    [ -z "$(grep 'opsadmin@192.0.2.21' "$T/log/env" | grep -v '^env none ')" ]
    ! calls | grep -q s3cret || false
}

@test "onboard:沒給密碼檔時照舊,ssh 與 sudo 由終端機問" {
    pw_stubs
    run pw_remote
    [ "$status" -eq 0 ]
    [ -z "$(grep -v '^env none ' "$T/log/env")" ]
    ! calls | grep -q 'sudo -S' || false
    calls | grep 'onboard/onboard.sh here' | grep -q '^ssh -t '
}

@test "onboard:密碼檔權限不是 600 或放在 repo 裡時停止,不連線" {
    pw_stubs
    chmod 644 "$T/lpw"
    run pw_remote --login-pw-file "$T/lpw"
    [ "$status" -ne 0 ]
    printf 'z\n' > "$R/onboard/x.pw"; chmod 600 "$R/onboard/x.pw"
    run pw_remote --admin-pw-file "$R/onboard/x.pw"
    [ "$status" -ne 0 ]
    ! calls | grep -q '^ssh' || false
}

@test "onboard here:--admin-pw-file 交給 admin 步驟;放在上傳的暫存目錄時用完就刪" {
    d="$(mktemp -d /tmp/onboard.XXXXXX)"
    printf 'admin-s3cret\n' > "$d/admin.pw"; chmod 600 "$d/admin.pw"
    run h --class cluster --until timesync --admin-pw-file "$d/admin.pw" < /dev/null
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q "^onboard/admin-account.sh here .*--password-file $d/admin.pw" "$T/log/steps"
    [ ! -e "$d/admin.pw" ]
    rm -rf "$d"
}

@test "onboard here:沒給 --remove-account 時 cleanup 不用做" {
    run h --class cluster
    [ "$status" -eq 0 ]
    ! grep -q remove-account "$T/log/steps" || false
    [[ "$output" == *"cleanup:不用做"* ]]
}

@test "onboard here:--remove-account 時在 verify 前刪安裝帳號,帶入管理帳號與 LDAP 檢查帳號" {
    printf 'LDAP_CHECK_USER=alice\n' >> "$T/onboard.conf"
    run h --class cluster --remove-account installer --admin-key-checked
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(steps | tail -n 2 | tr '\n' ' ')" = "onboard/remove-account.sh onboard/verify.sh " ]
    grep -q '^onboard/remove-account.sh here --user installer --admin opsadmin --subnet 192.0.2.0/24 --ldap-user alice' "$T/log/steps"
}

@test "onboard:--remove-account 不能是管理帳號或 root" {
    run h --class cluster --remove-account opsadmin
    [ "$status" -ne 0 ]
    run h --class cluster --remove-account root
    [ "$status" -ne 0 ]
    [ ! -e "$T/log/steps" ]
}

@test "onboard:--remove-account 時先做完其他步驟,用管理帳號的 key 確認能登入,才用管理帳號刪安裝帳號並驗證" {
    printf 'LDAP_CHECK_USER=alice\n' >> "$T/onboard.conf"
    stub ssh 'case "$*" in *PubkeyAuthentication=no*) echo "Permission denied (publickey)." >&2; exit 255 ;; esac; for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --login installer --remove-account installer
    echo "$output"
    [ "$status" -eq 0 ]
    mapfile -t L < <(calls | grep 'onboard/onboard.sh here')
    [ "${#L[@]}" -eq 3 ]
    [[ "${L[0]}" == *"installer@192.0.2.21"*"--until admin"* ]]
    [[ "${L[1]}" == *"opsadmin@192.0.2.21"*"--from tailscale --until gpu-exporter"* ]]
    [[ "${L[2]}" == *"opsadmin@192.0.2.21"*"--from cleanup"* ]]
    [[ "${L[2]}" == *"--remove-account installer"*"--admin-key-checked"* ]]
    [[ "${L[1]}" != *"--remove-account"* ]]
    kc="$(calls | grep -n 'BatchMode=yes.*opsadmin@192.0.2.21 true' | head -n1 | cut -d: -f1)"
    c3="$(calls | grep -n -- '--from cleanup' | head -n1 | cut -d: -f1)"
    [ -n "$kc" ] && [ "$kc" -lt "$c3" ]
}

@test "onboard:管理帳號的 key 登入失敗時不刪安裝帳號,停下說明" {
    printf 'LDAP_CHECK_USER=alice\n' >> "$T/onboard.conf"
    stub ssh 'case "$*" in *PubkeyAuthentication=no*) echo "Permission denied (publickey)." >&2; exit 255 ;; esac; if [ "${!#}" = true ] && [[ "$*" == *opsadmin@* ]]; then exit 255; fi; for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --login installer --remove-account installer
    echo "$output"
    [ "$status" -ne 0 ]
    ! calls | grep -q -- '--from cleanup' || false
    [[ "$output" == *"沒有刪"* ]]
}

@test "onboard:--skip cleanup 時不刪安裝帳號" {
    stub ssh 'case "$*" in *PubkeyAuthentication=no*) echo "Permission denied (publickey)." >&2; exit 255 ;; esac; for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --login installer --remove-account installer --skip cleanup
    echo "$output"
    [ "$status" -eq 0 ]
    ! calls | grep -q -- '--from cleanup' || false
    [ "$(calls | grep -c 'onboard/onboard.sh here')" -eq 2 ]
}

@test "onboard:--one-session 加 --remove-account 時,刪帳號那一段用名稱連線,不再續租、不用暫時服務" {
    printf 'LDAP_CHECK_USER=alice\n' >> "$T/onboard.conf"
    stub ssh 'case "$*" in *PubkeyAuthentication=no*) echo "Permission denied (publickey)." >&2; exit 255 ;; esac; for a; do case "$a" in *SSH_CONNECTION*) echo 192.0.2.160 ;; *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host node-01 --class cluster --name node-01 --no-nfs-allow --one-session --session-id t9 --login installer --connect-ip 192.0.2.160 --host-key-alias ip.lab.node-01 --renew-to 192.0.2.45 --renew-mac 02:00:00:00:00:01 --renew-wait 1 --remove-account installer
    echo "$output"
    [ "$status" -eq 0 ]
    first="$(calls | grep 'onboard/onboard.sh here' | head -n1)"
    last="$(calls | grep 'onboard/onboard.sh here' | tail -n1)"
    [[ "$first" == *"installer@node-01"*"--until gpu-exporter"*"--one-session"* ]]
    [[ "$last" == *"opsadmin@node-01"*"--from cleanup"* ]]
    [[ "$last" != *"HostName=192.0.2.160"* ]]
    [[ "$last" != *"--renew-to"* ]]
    [[ "$last" != *"--one-session"* ]]
}

@test "onboard here:沒經過管理端確認 key 登入就不刪安裝帳號,停下說明" {
    printf 'LDAP_CHECK_USER=alice\n' >> "$T/onboard.conf"
    run h --class cluster --from cleanup --remove-account installer
    echo "$output"
    [ "$status" -ne 0 ]
    ! grep -q remove-account "$T/log/steps" 2>/dev/null || false
    [[ "$output" == *"沒有刪"* ]]
}

@test "onboard:--remove-account 只能是 --login 的帳號" {
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --login installer --remove-account alice
    [ "$status" -ne 0 ]
    [[ "$output" == *"--login"* ]]
}

@test "onboard:--hostkey-fp 時之後每個 ssh 連線都只信任比對過的那把金鑰,包括刪帳號前的 key 檢查與重新連線" {
    hk_stubs
    printf 'LDAP_CHECK_USER=alice\n' >> "$T/onboard.conf"
    stub ssh 'if [ "$1" = -G ]; then printf "hostname 192.0.2.21\nport 22\nhostkeyalias ip.lab.node-01\nuserknownhostsfile %s ~/.ssh/known_hosts2\n" "$T/kh"; exit 0; fi; echo "$*" >> "$T/log/ssh-all"; case "$*" in *PubkeyAuthentication=no*) echo "Permission denied (publickey)." >&2; exit 255 ;; esac; for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host node-01 --class cluster --name node-01 --login installer --remove-account installer --hostkey-fp "$FP"
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q 'opsadmin@node-01 true' "$T/log/ssh-all"
    while IFS= read -r l; do
        [[ "$l" == *"-O exit"* ]] && continue
        [[ "$l" == *"GlobalKnownHostsFile=/dev/null"* ]] && [[ "$l" == *"StrictHostKeyChecking=yes"* ]] && [[ "$l" == *"KnownHostsCommand=none"* ]] && [[ "$l" == *"VerifyHostKeyDNS=no"* ]] && [[ "$l" == *"UpdateHostKeys=no"* ]] && [[ "$l" == *"HostKeyAlias=ip.lab.node-01"* ]] || { echo "沒有限制金鑰:$l"; false; }
        pin="$(sed -n 's/.*UserKnownHostsFile=\([^ ]*\).*/\1/p' <<< "$l")"
        [ -n "$pin" ] && [ "$pin" != "$T/kh" ] || { echo "沒有用比對過的金鑰檔:$l"; false; }
    done < "$T/log/ssh-all"
}

@test "onboard:--hostkey-fp 時 known_hosts 裡同一台的其他金鑰不會被接受" {
    hk_stubs
    printf 'ip.lab.node-01 %s\nip.lab.node-01 %s\n' "$(cut -d' ' -f1,2 "$T/hk.pub")" "$(cut -d' ' -f1,2 "$T/hk2.pub")" > "$T/kh"
    stub ssh 'if [ "$1" = -G ]; then printf "hostname 192.0.2.21\nport 22\nhostkeyalias ip.lab.node-01\nuserknownhostsfile %s ~/.ssh/known_hosts2\n" "$T/kh"; exit 0; fi; for a; do case "$a" in UserKnownHostsFile=*) cp "${a#UserKnownHostsFile=}" "$T/pinned" 2>/dev/null ;; *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run hk_remote --hostkey-fp "$FP"
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx "ip.lab.node-01 $(cut -d' ' -f1,2 "$T/hk.pub")" "$T/pinned"
    ! grep -qF "$(cut -d' ' -f2 "$T/hk2.pub")" "$T/pinned" || false
}

@test "onboard:已經過了 admin、續跑 --from cleanup 不帶 --login 時,照樣用管理帳號刪安裝帳號" {
    printf 'LDAP_CHECK_USER=alice\n' >> "$T/onboard.conf"
    stub ssh 'case "$*" in *PubkeyAuthentication=no*) echo "Permission denied (publickey)." >&2; exit 255 ;; esac; for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --from cleanup --remove-account installer
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep 'onboard/onboard.sh here' | grep -q -- 'opsadmin@192.0.2.21.*--from cleanup.*--remove-account installer'
}

@test "onboard:有密碼檔時密碼不放到目標機器上,經 ssh 的標準輸入交給 sudo -S 和 here" {
    pw_stubs
    run pw_remote --login-pw-file "$T/lpw" --admin-pw-file "$T/apw" --bind-pw-file "$T/bpw"
    echo "$output"
    [ "$status" -eq 0 ]
    ! calls | grep -qE 'cat > /tmp/onboard.rd/(sudo.pw|admin.pw|bind)' || false
    first="$(calls | grep 'onboard/onboard.sh here' | sed -n 1p)"
    second="$(calls | grep 'onboard/onboard.sh here' | sed -n 2p)"
    [[ "$first" == *"installer@192.0.2.21 IFS= read -r p;"*"| sudo -S -p '' -v;"*"&& sudo bash /tmp/onboard.rd/onboard/onboard.sh here"*"--secrets-stdin"* ]]
    [[ "$second" == *"opsadmin@192.0.2.21 IFS= read -r p;"*"| sudo -S -p '' -v;"*"&& sudo bash /tmp/onboard.rd/onboard/onboard.sh here"*"--secrets-stdin"* ]]
    [[ "$first" != *"sudo -S -p '' bash"* ]]
    [[ "$first" != *"--admin-pw-file"* ]] && [[ "$first" != *"--bind-pw-file"* ]]
    [ "$(cat "$T/stdin-0")" = "$(printf 'login-s3cret\n--onboard-secrets--\nadmin admin-s3cret')" ]
    [ "$(cat "$T/stdin-1")" = "$(printf 'admin-s3cret\n--onboard-secrets--\nbind bind-s3cret')" ]
    ! calls | grep -q s3cret || false
}

@test "onboard:做 ldap 的那一段用密碼檔、卻沒給 --bind-pw-file 時停下,不連線" {
    pw_stubs
    run pw_remote --login-pw-file "$T/lpw" --admin-pw-file "$T/apw"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--bind-pw-file"* ]]
    ! calls | grep -q '^ssh' || false
}

@test "onboard:有 --login 和 --admin-pw-file 但沒給 --login-pw-file 時停下,不連線" {
    pw_stubs
    run pw_remote --admin-pw-file "$T/apw" --bind-pw-file "$T/bpw"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--login-pw-file"* ]]
    ! calls | grep -q '^ssh' || false
}

@test "onboard:每一段建暫存目錄前先刪掉同一個帳號以前留下的密碼檔" {
    pw_stubs
    run pw_remote
    [ "$status" -eq 0 ]
    m="$(calls | grep mktemp | head -n1)"
    [[ "$m" == *"find /tmp -maxdepth 2 -path '/tmp/onboard.*/*' -user"*"-name '*.pw'"*"-name bind"*"-delete"*"mktemp -d /tmp/onboard.XXXXXX"* ]]
}

@test "onboard here:--secrets-stdin 從標準輸入讀密碼,略過 sudo 沒讀走的那一行,admin 用完就刪" {
    printf '#!/bin/bash\nwhile [ $# -gt 0 ]; do [ "$1" = --password-file ] && { echo "admin pw=$(head -n1 "$2") file=$2" >> %s/log/steps; }; shift; done\n' "$T" > "$R/onboard/admin-account.sh"
    printf '#!/bin/bash\necho "sssd bind=$(cat "$INSTALL_ALL_SECRETS/bind") work=$INSTALL_ALL_SECRETS tmp=${TMPDIR:-}" >> %s/log/steps\n' "$T" > "$R/ldap/install-sssd-ldap.sh"
    run h --class cluster --until ldap --secrets-stdin < <(printf 'leftover\n--onboard-secrets--\nadmin  adm in-s3cret \nbind b p\n')
    echo "$output"
    [ "$status" -eq 0 ]
    line="$(grep '^admin pw=' "$T/log/steps")"
    [[ "$line" == "admin pw= adm in-s3cret  file=/run/onboard-secrets."* ]]
    [ ! -e "${line##*file=}" ]
    sl="$(grep '^sssd ' "$T/log/steps")"
    [[ "$sl" == "sssd bind=b p work=/run/onboard-work."*" tmp=/run/onboard-work."* ]]
    [ -z "$(ls -d /run/onboard-secrets.* /run/onboard-work.* 2>/dev/null)" ]
}

@test "onboard here:dgx 類別和其他類別一樣刪安裝帳號" {
    printf 'CLASS_dgx_ALLOW=grp-a\nCLASS_dgx_SUDO=grp-a\nLDAP_CHECK_USER=alice\n' >> "$T/onboard.conf"
    run h --class dgx --from cleanup --remove-account installer --admin-key-checked
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^onboard/remove-account.sh here --user installer' "$T/log/steps"
}

@test "onboard here:--secrets-stdin 沒收到分隔行時停下,不做任何步驟" {
    run h --class cluster --until timesync --secrets-stdin < <(printf 'admin x\n')
    echo "$output"
    [ "$status" -ne 0 ]
    [ ! -e "$T/log/steps" ]
}

@test "onboard:密碼檔最後沒有換行時,stdin 的每一行仍分開,ssh 用 -T 不配置終端機" {
    pw_stubs
    printf 'login-s3cret' > "$T/lpw"; printf 'admin-s3cret' > "$T/apw"
    run pw_remote --login-pw-file "$T/lpw" --admin-pw-file "$T/apw" --bind-pw-file "$T/bpw"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat "$T/stdin-0")" = "$(printf 'login-s3cret\n--onboard-secrets--\nadmin admin-s3cret')" ]
    calls | grep -- '--secrets-stdin' | grep -q '^ssh -T '
}

@test "onboard:沒給 --login 又從頭開始時,--remove-account 停下(續跑過了 admin 才可以不帶 --login)" {
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --remove-account alice
    [ "$status" -ne 0 ]
    [[ "$output" == *"--login"* ]]
    ! calls | grep -q 'onboard.sh here' || false
}

@test "onboard:清掉舊密碼檔時只刪 10 分鐘以前的" {
    pw_stubs
    run pw_remote
    [ "$status" -eq 0 ]
    calls | grep mktemp | head -n1 | grep -q -- '-mmin +10'
}

@test "onboard here:互動模式的 --bind-pw-file 在上傳的暫存目錄時,讀進來後馬上刪掉" {
    d="$(mktemp -d /tmp/onboard.XXXXXX)"
    printf 'b-pw\n' > "$d/bind"; chmod 600 "$d/bind"
    printf '#!/bin/bash\n[ -e %s/bind ] && echo "sssd sees-upload" >> %s/log/steps; echo "sssd $(cat "$INSTALL_ALL_SECRETS/bind")" >> %s/log/steps\n' "$d" "$T" "$T" > "$R/ldap/install-sssd-ldap.sh"
    run h --class cluster --until ldap --bind-pw-file "$d/bind"
    echo "$output"
    left=0; [ ! -e "$d/bind" ] || left=1
    rm -rf "$d"
    [ "$status" -eq 0 ]
    grep -qx 'sssd b-pw' "$T/log/steps"
    ! grep -q sees-upload "$T/log/steps" || false
    [ "$left" -eq 0 ]
}

@test "onboard:有 --login-pw-file、要做 admin 卻沒給 --admin-pw-file 時停下,不連線(沒有終端機設不了管理帳號密碼)" {
    pw_stubs
    run pw_remote --login-pw-file "$T/lpw" --bind-pw-file "$T/bpw"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--admin-pw-file"* ]]
    ! calls | grep -q '^ssh' || false
}

@test "onboard here:--one-session 加 --secrets-stdin 時,LDAP 步驟在暫時服務裡拿到密碼,TMPDIR 在 /run,結束後清掉" {
    one_host_stubs
    printf '#!/bin/bash\necho "sssd bind=$(cat "$INSTALL_ALL_SECRETS/bind") tmp=${TMPDIR:-}" >> %s/log/steps\n' "$T" > "$R/ldap/install-sssd-ldap.sh"
    run one_here --session-id t40 --secrets-stdin < <(printf 'x\n--onboard-secrets--\nbind s3cret-pw\n')
    echo "$output"
    rm -f /var/log/onboard/t40.*
    [ "$status" -eq 0 ]
    grep -q '^sssd bind=s3cret-pw tmp=/run/onboard-work\.' "$T/log/steps"
    [ -z "$(ls -d /run/onboard-secrets.* /run/onboard-work.* 2>/dev/null)" ]
}

@test "onboard here:類別的 OFFLINE_DAYS 帶給 install-sssd-ldap" {
    printf 'CLASS_field_ALLOW=grp-a\nCLASS_field_SUDO=grp-a\nCLASS_field_OFFLINE_DAYS=0\n' >> "$T/onboard.conf"
    run h --class field --from ldap --until ldap
    echo "$output"
    [ "$status" -eq 0 ]
    grep '^ldap/install-sssd-ldap.sh' "$T/log/steps" | grep -q -- '--offline-days 0'
}

@test "onboard here:沒有設定 OFFLINE_DAYS 時不帶 --offline-days(預設 30 天)" {
    run h --class cluster --from ldap --until ldap
    [ "$status" -eq 0 ]
    ! grep '^ldap/install-sssd-ldap.sh' "$T/log/steps" | grep -q -- '--offline-days'
}

@test "onboard:OFFLINE_DAYS 不是數字時停止，不執行任何步驟" {
    printf 'CLASS_field_ALLOW=grp-a\nCLASS_field_SUDO=grp-a\nCLASS_field_OFFLINE_DAYS=forever\n' >> "$T/onboard.conf"
    run h --class field
    echo "$output"
    [ "$status" -ne 0 ]
    [ ! -e "$T/log/steps" ]
}

@test "onboard:範例設定的 field 類別離線不過期，和 jetson 一樣的群組與 GPU" {
    run bash /repo/onboard/onboard.sh here --config /repo/onboard/onboard.conf.example --class field --name node-01 --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    grep 'install-sssd-ldap.sh' <<< "$output" | grep -q -- '--offline-days 0'
    grep 'install-sssd-ldap.sh' <<< "$output" | grep -q -- '--allow-groups group-admins,group-gpu,group-jetson '
    grep -q 'install-gpu-exporter.sh' <<< "$output"
    run bash /repo/onboard/onboard.sh here --config /repo/onboard/onboard.conf.example --class jetson --name node-01 --dry-run
    ! grep 'install-sssd-ldap.sh' <<< "$output" | grep -q -- '--offline-days'
}

@test "onboard here:要併入 LDAP 的帳號還是本機帳號時,cleanup 停下不刪" {
    printf 'LDAP_CHECK_USER=alice\n' >> "$T/onboard.conf"
    useradd -M mergeme
    run h --class cluster --from cleanup --remove-account mergeme --merge-to-ldap Mergeme --admin-key-checked
    userdel mergeme
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"還沒有併入"* ]]
    ! grep -q remove-account "$T/log/steps" 2>/dev/null || false
}

@test "onboard:--bind-pw-file 放在 repo 裡時停止,不連線" {
    pw_stubs
    printf 'z\n' > "$R/onboard/bind-password"; chmod 600 "$R/onboard/bind-password"
    run pw_remote --bind-pw-file "$R/onboard/bind-password"
    echo "$output"
    [ "$status" -ne 0 ]
    ! calls | grep -q '^ssh' || false
}

@test "onboard:cleanup 前的步驟都跳過時,直接做 cleanup" {
    printf 'LDAP_CHECK_USER=alice\n' >> "$T/onboard.conf"
    stub ssh 'case "$*" in *PubkeyAuthentication=no*) echo "Permission denied (publickey)." >&2; exit 255 ;; esac; for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --from gpu-exporter --skip gpu-exporter --remove-account installer
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(calls | grep -c 'onboard/onboard.sh here')" -eq 1 ]
    calls | grep 'onboard/onboard.sh here' | grep -q -- '--from cleanup'
}
