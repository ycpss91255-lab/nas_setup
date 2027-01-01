#!/usr/bin/env bats

load helper

setup() {
    common_setup
    unset APT_CONFIG
    stub pgrep 'exit 1'
    stub systemctl '[ "$1" = list-units ]'
    echo 00000000-0000-4000-8000-000000000001 > "$T/boot_id"
    R="$T/repo"; export ONBOARD_ROOT="$R"
    for f in desktop/install-desktop-fixes.sh onboard/hostname.sh onboard/admin-account.sh onboard/remove-tailscale.sh onboard/time-sync.sh onboard/apt-hold.sh onboard/language.sh \
             onboard/session-key.sh onboard/reboot.sh onboard/verify.sh ldap/fix-local-uid.sh ldap/install-ldap-ca.sh ldap/install-sssd-ldap.sh ldap/install-home-perms.sh ldap/install-nas-folders.sh monitor/client/install-gpu-exporter.sh \
             onboard/docker-engine.sh onboard/docker-gc.sh ldap/install-docker-access.sh ldap/install-rootless-docker.sh syslog/install-syslog.sh onboard/host-audit.sh onboard/server-mode.sh onboard/host-noise.sh onboard/sshd-log.sh onboard/mdns.sh monitor/client/install-node-exporter.sh onboard/remove-account.sh; do
        mkdir -p "$R/$(dirname "$f")"
        printf '#!/bin/bash\necho "%s $* secrets=${INSTALL_ALL_SECRETS:+$(cat "$INSTALL_ALL_SECRETS/bind")}" >> %s/log/steps\n' "$f" "$T" > "$R/$f"
    done
    mkdir -p "$R/tools"
    cp /repo/tools/images-common.sh "$R/tools/"
    image=prom/node-exporter:v0.0.1
    amd_digest=$(printf 'sha256:%064d' 1)
    arm_digest=$(printf 'sha256:%064d' 2)
    amd_id=$(printf 'sha256:%064d' 3)
    arm_id=$(printf 'sha256:%064d' 4)
    echo "$image $amd_digest $amd_id" > "$R/monitor/client/images-amd64.lock"
    echo "$image $arm_digest $arm_id" > "$R/monitor/client/images-arm64.lock"
    echo "IMAGE=\"$image\"" >> "$R/monitor/client/install-node-exporter.sh"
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

@test "onboard here:自動更新結束才開始，只提示一次" {
    stub pgrep '[ "$(grep -c "^pgrep " "$T/log/calls")" -le 2 ]'
    stub sleep 'echo "sleep $1" >> "$T/log/steps"'
    run h --class cluster --until hostname
    [ "$status" -eq 0 ]
    [ "$(grep -Fc '系統正在自動更新，等它做完（最多 15 分鐘）' <<< "$output")" -eq 1 ]
    [ "$(steps)" = $'sleep\nsleep\nonboard/hostname.sh' ]
    [ "$(calls | grep -c '^sleep 5$')" -eq 2 ]
    [ "$(calls | grep -Fxc 'pgrep -x apt|apt-get|dpkg|apt[.]systemd[.]dai')" -eq 3 ]
}

@test "onboard here:自動更新逾時不執行步驟" {
    stub pgrep
    stub sleep
    APT_WAIT_TIMEOUT=5 run h --class cluster --until hostname
    [ "$status" -ne 0 ]
    [[ "$output" == *"5 秒"* ]]
    [ "$(calls | grep -c '^sleep 5$')" -eq 1 ]
    [ -z "$(steps)" ]
}

@test "onboard here:保留已有的 APT_CONFIG，沒有更新就不提示" {
    echo 'echo "$APT_CONFIG"' >> "$R/onboard/hostname.sh"
    APT_CONFIG="$T/custom.conf" run h --class cluster --until hostname
    [ "$status" -eq 0 ]
    [[ "$output" == *"$T/custom.conf"* && "$output" != *系統正在自動更新* ]]
}

@test "onboard here:步驟和 env 都用 PATH 開頭的 apt-get 包裝腳本，不重複加入" {
    local bin="$R/onboard/apt-bin"
    mkdir -p "$bin"
    stub apt-get 'echo "$DEBIAN_FRONTEND $*"'
    mv "$T/bin/apt-get" "$bin/"
    stub apt-get 'exit 1'
    cat >> "$R/onboard/hostname.sh" <<'EOF'
bin="$ONBOARD_ROOT/onboard/apt-bin"
[[ "$(command -v apt-get)" == "$bin/apt-get" ]] || exit 1
[[ "$PATH" == "$bin:"* && "$PATH" != "$bin:$bin:"* ]] || exit 1
[[ "$(env DEBIAN_FRONTEND=noninteractive apt-get update)" == "noninteractive update" ]]
EOF
    run h --class cluster --until hostname
    [ "$status" -eq 0 ]
    PATH="$bin:$PATH" run h --class cluster --until hostname
    [ "$status" -eq 0 ]
}

@test "onboard here:dry-run 和只做 verify 都不檢查更新" {
    echo 'test -z "${APT_CONFIG+x}"' >> "$R/onboard/verify.sh"
    run h --class cluster --dry-run
    [ "$status" -eq 0 ]
    run h --class cluster --from verify
    [ "$status" -eq 0 ]
    [[ "$(calls)" != *pgrep* ]]
}

@test "onboard here:依序執行每一步" {
    run h --class cluster
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(steps | tr '\n' ' ')" = "onboard/hostname.sh onboard/admin-account.sh onboard/remove-tailscale.sh onboard/time-sync.sh onboard/apt-hold.sh ldap/fix-local-uid.sh ldap/install-sssd-ldap.sh ldap/install-home-perms.sh onboard/language.sh ldap/install-nas-folders.sh onboard/docker-engine.sh ldap/install-rootless-docker.sh ldap/install-docker-access.sh onboard/docker-gc.sh syslog/install-syslog.sh onboard/host-audit.sh onboard/host-noise.sh onboard/sshd-log.sh onboard/mdns.sh onboard/reboot.sh onboard/verify.sh " ]
}

@test "onboard here:所有類別都執行 apthold" {
    for c in cluster gpu jetson field jump dgx; do
        : > "$T/log/steps"
        run bash /repo/onboard/onboard.sh here --config /repo/onboard/onboard.conf.example --class "$c" --name node-01 --from apthold --until apthold
        [ "$status" -eq 0 ]
        grep -q '^onboard/apt-hold.sh here secrets=' "$T/log/steps"
    done
}

@test "onboard here:jump 類別略過 mdns" {
    run h --class jump --from noise --until mdns
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^onboard/host-noise.sh ' "$T/log/steps"
    grep -q "^onboard/sshd-log.sh here secrets=" "$T/log/steps"
    ! grep -q '^onboard/mdns.sh ' "$T/log/steps" || false
}

@test "onboard here:dgx 類別執行 apthold" {
    printf 'CLASS_dgx_ALLOW=grp-a\nCLASS_dgx_SUDO=grp-a\n' >> "$T/onboard.conf"
    run h --class dgx --from apthold
    [ "$status" -eq 0 ]
    grep -q '^onboard/apt-hold.sh here secrets=' "$T/log/steps"
}

@test "onboard here:未設 SERVER 時跳過 servermode,驗證也不檢查" {
    run h --class jump --from servermode --until verify
    [ "$status" -eq 0 ]
    ! grep -q '^onboard/server-mode.sh ' "$T/log/steps" || false
    grep '^onboard/verify.sh' "$T/log/steps" | grep -vq -- '--server-mode'
}

@test "onboard here:SERVER=yes 時執行 servermode 並驗證" {
    echo CLASS_jump_SERVER=yes >> "$T/onboard.conf"
    run h --class jump --from servermode --until verify
    [ "$status" -eq 0 ]
    grep -q '^onboard/server-mode.sh here secrets=' "$T/log/steps"
    grep '^onboard/verify.sh' "$T/log/steps" | grep -qw -- '--server-mode'
    : > "$T/log/steps"
    echo CLASS_jump_SKIP=servermode >> "$T/onboard.conf"
    run h --class jump --from servermode --until verify
    [ "$status" -eq 0 ]
    ! grep -q '^onboard/server-mode.sh ' "$T/log/steps" || false
}

@test "onboard here:SERVER=yes 時跳過桌面修正" {
    echo CLASS_cluster_SERVER=yes >> "$T/onboard.conf"
    export DESKTOP_RC=0
    run h --class cluster --from desktop --until desktop
    [ "$status" -eq 0 ]
    [[ "$output" == *server*桌面修正不適用* ]]
    [[ "$output" != *"desktop check"* ]]
    [ ! -e "$T/log/steps" ]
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
    grep -q '^步驟:.* noise sshdlog mdns monitor reboot gpu-exporter cleanup verify' <<< "$output"
    grep -q '^步驟:.* timesync apthold uid ldapca ldap desktop homes sessionkey language folders engine rootless ' <<< "$output"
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
    run h --class cluster --from ldap --skip syslog,engine,docker,dockergc,rootless
    [ "$status" -eq 0 ]
    [ "$(steps | tr '\n' ' ')" = "ldap/install-sssd-ldap.sh ldap/install-home-perms.sh onboard/language.sh ldap/install-nas-folders.sh onboard/host-audit.sh onboard/host-noise.sh onboard/sshd-log.sh onboard/mdns.sh onboard/reboot.sh onboard/verify.sh " ]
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

@test "server-mode:範例設定的叢集類別保留桌面,其他有 ALLOW 的類別都設 SERVER=yes" {
    local conf=/repo/onboard/onboard.conf.example c
    local -a classes
    mapfile -t classes < <(sed -n 's/^CLASS_\(.*\)_ALLOW=.*/\1/p' "$conf")
    [ "${#classes[@]}" -gt 0 ]
    for c in "${classes[@]}"; do
        if [ "$c" = cluster ]; then
            grep -Fxq CLASS_cluster_SERVER=no "$conf"
            continue
        fi
        grep -Fxq "CLASS_${c}_SERVER=yes" "$conf"
    done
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

@test "onboard here:驗證帶入這個類別應該掛的 NAS 資料夾" {
    run h --class cluster
    [ "$status" -eq 0 ]
    grep '^onboard/verify.sh' "$T/log/steps" | grep -Eq -- '--folders homes,share( |$)'
    run h --class jump
    [ "$status" -eq 0 ]
    grep '^onboard/verify.sh' "$T/log/steps" | grep -Eq -- '--folders homes( |$)'
}

@test "onboard here:個人與共用資料夾都是 none 時驗證帶 --no-folders" {
    printf 'CLASS_bare_ALLOW=grp-a\nCLASS_bare_SUDO=grp-a\nCLASS_bare_PERSONAL=none\nCLASS_bare_SHARED=none\n' >> "$T/onboard.conf"
    run h --class bare --from verify
    [ "$status" -eq 0 ]
    grep '^onboard/verify.sh' "$T/log/steps" | grep -q -- '--no-folders'
    ! grep '^onboard/verify.sh' "$T/log/steps" | grep -q -- '--folders' || false
}

@test "onboard here:傳給 verify 的 WIFI_GROUP 會去掉結尾空白" {
    printf 'WIFI_GROUP=guest-wifi \n' >> "$T/onboard.conf"
    run h --class cluster --from verify
    [ "$status" -eq 0 ]
    grep '^onboard/verify.sh' "$T/log/steps" | grep -q -- '--wifi-group guest-wifi --'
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
    [ "$(steps | tr '\n' ' ')" = "monitor/client/install-node-exporter.sh onboard/reboot.sh monitor/client/install-gpu-exporter.sh onboard/verify.sh " ]
    grep -q "^monitor/client/install-gpu-exporter.sh here --src $T/stage/gpu" "$T/log/steps"
}

@test "onboard here:沒有 GPU 的類別不裝 GPU exporter" {
    sed -i 's/^SKIP=monitor$/SKIP=/' "$T/onboard.conf"
    run h --class cluster --from monitor
    [ "$status" -eq 0 ]
    ! grep -q install-gpu-exporter "$T/log/steps" || false
}

@test "onboard:兩個平台的 lock 各有一行，映像檔名稱符合安裝腳本且 Image ID 不同" {
    local arch file ref first_id
    ref="$(sed -n 's/^IMAGE="\(.*\)"$/\1/p' /repo/monitor/client/install-node-exporter.sh)"
    for arch in amd64 arm64; do
        file="/repo/monitor/client/images-$arch.lock"
        [ "$(awk 'END {print NR}' "$file")" -eq 1 ]
        source /repo/tools/images-common.sh
        read_lock "$file"
        [ "${#LOCK_REFS[@]}" -eq 1 ]
        [ "${LOCK_REFS[0]}" = "$ref" ]
        if [ "$arch" = amd64 ]; then first_id="${LOCK_IDS[0]}"; fi
    done
    [ "$first_id" != "${LOCK_IDS[0]}" ]
}

stub_monitor_docker() {
    printf '[{"Config":"blobs/sha256/%s"}]\n' "${1#sha256:}" > "$T/manifest.json"
    tar -cf "$T/image.tar" -C "$T" manifest.json
    export IMAGE_ARCH=amd64
    stub docker 'case "$1" in
        image) case "$*" in
            *Architecture*) echo "$IMAGE_ARCH" ;;
            *) [ -e "$T/pulled" ] && echo sha256:new || echo sha256:old ;;
        esac ;;
        pull) touch "$T/pulled" ;;
        save) if [ "$2" = -o ]; then cp "$T/image.tar" "$3"; else cat "$T/image.tar"; fi ;;
    esac'
}

stub_monitor_ssh() {
    export TARGET_INFO="$1"
    stub ssh 'for a; do case "$a" in
        *mktemp*) echo /tmp/onboard.rd ;;
        *uname*) echo "$TARGET_INFO" ;;
        *PubkeyAuthentication=no*) echo "Permission denied (publickey)"; exit 1 ;;
        "tar -xf"*) cat > "$T/phase.tar"; tar -tf "$T/phase.tar" >> "$T/tarlist"
            if tar -tf "$T/phase.tar" | grep -q stage/node-exporter.meta; then mv "$T/phase.tar" "$T/sent.tar"; fi
            exit 0 ;;
    esac; done; [ -t 0 ] || cat >/dev/null'
}

stage_monitor() {
    sed -i 's/^SKIP=monitor$/SKIP=/' "$T/onboard.conf"
    mkdir -p "$T/stage"
    stub_monitor_docker "$amd_id"
    cp "$T/image.tar" "$T/stage/node-exporter.tar"
    echo "$image amd64 $amd_id" > "$T/stage/node-exporter.meta"
}

@test "onboard here:有預先存好的 node-exporter 映像檔時先 docker load" {
    stage_monitor
    rm "$T/stage/node-exporter.meta"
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
    printf '#!/bin/bash\nset -euo pipefail\nfetch_for() { touch "$1/$2-$3"; }\nMODE=remote\necho should-not-run >&2; exit 9\n' > "$R/monitor/client/install-gpu-exporter.sh"
    stub_monitor_docker "$amd_id"
    stub_monitor_ssh "x86_64 nvidia"
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class gpu --name node-01
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep -Fxq "docker pull --platform linux/amd64 $image@$amd_digest"
    calls | grep -Fxq "docker tag $image@$amd_digest $image"
    [ "$(tar -xOf "$T/sent.tar" stage/node-exporter.meta)" = "$image amd64 $amd_id" ]
    calls | grep 'docker save -o ' | grep -Fq "node-exporter.tar $image"
    grep -Fxq 'tools/images-common.sh' "$T/tarlist"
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

@test "onboard:範例設定的 jump 類別掛個人與共用資料夾" {
    run bash /repo/onboard/onboard.sh here --config /repo/onboard/onboard.conf.example --class jump --name node-01 --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    grep 'install-nas-folders.sh install' <<< "$output" | grep -q -- '--personal homes:nas-home --shared lab-share:nas-lab-share --shared public-share:nas-public-share '
    grep 'onboard/verify.sh here' <<< "$output" | grep -Evq -- '--no-shared|--no-folders'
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
    run h --class cluster --skip syslog --skip engine --skip docker --skip dockergc --skip rootless --from folders
    [ "$status" -eq 0 ]
    [ "$(steps | tr '\n' ' ')" = "ldap/install-nas-folders.sh onboard/host-audit.sh onboard/host-noise.sh onboard/sshd-log.sh onboard/mdns.sh onboard/reboot.sh onboard/verify.sh " ]
}

@test "onboard:install-gpu-exporter.sh 沒有 MODE=remote 時停止,不 source" {
    gpu_conf
    printf '#!/bin/bash\ntouch %s/sourced\n' "$T" > "$R/monitor/client/install-gpu-exporter.sh"
    stub_monitor_docker "$amd_id"
    stub_monitor_ssh "x86_64 nvidia"
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class gpu --name node-01
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"MODE=remote"* ]]
    [ ! -e "$T/sourced" ]
    ! calls | grep -q 'onboard/onboard.sh here' || false
}

@test "onboard:電腦端 pull 改到既有的 tag 時,save 後改回原本的映像檔" {
    sed -i 's/^SKIP=monitor$/SKIP=/' "$T/onboard.conf"
    stub_monitor_docker "$arm_id"
    stub_monitor_ssh "aarch64 none"
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep -Fxq "docker pull --platform linux/arm64 $image@$arm_digest"
    calls | grep -Fxq "docker tag $image@$arm_digest $image"
    [ "$(tar -xOf "$T/sent.tar" stage/node-exporter.meta)" = "$image arm64 $arm_id" ]
    calls | grep -q 'docker tag sha256:old prom/node-exporter:v0.0.1'
}

@test "onboard:電腦端存出的 Image ID 與 lock 不同時停止，不執行遠端 here" {
    sed -i 's/^SKIP=monitor$/SKIP=/' "$T/onboard.conf"
    stub_monitor_docker "$arm_id"
    stub_monitor_ssh "x86_64 none"
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --from monitor --until monitor
    [ "$status" -ne 0 ]
    calls | grep -q 'docker save -o '
    ! calls | grep -q 'onboard/onboard.sh here' || false
}

@test "onboard here:載入的映像檔架構不對時停止" {
    stage_monitor
    export IMAGE_ARCH=arm64
    run h --class cluster --from monitor --until monitor --stage "$T/stage"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"amd64"* ]]
    ! steps | grep -q install-node-exporter || false
}

@test "onboard here:載入的映像檔架構與 Image ID 正確時繼續" {
    stage_monitor
    run h --class cluster --from monitor --until monitor --stage "$T/stage"
    [ "$status" -eq 0 ]
    [ "$(calls | grep -E '^docker (load|save) ')" = "docker load -i $T/stage/node-exporter.tar
docker save $image" ]
    grep -q install-node-exporter "$T/log/steps"
}

@test "onboard here:載入後存出的 Image ID 不同時顯示期望的 ID 並停止" {
    stage_monitor
    stub_monitor_docker "$arm_id"
    run h --class cluster --from monitor --until monitor --stage "$T/stage"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$amd_id"* ]]
    calls | grep -Fxq "docker save $image"
    ! steps | grep -q install-node-exporter || false
}

@test "onboard here:node-exporter.meta 只有兩欄時停止" {
    stage_monitor
    echo "$image amd64" > "$T/stage/node-exporter.meta"
    run h --class cluster --from monitor --until monitor --stage "$T/stage"
    [ "$status" -ne 0 ]
    ! steps | grep -q install-node-exporter || false
}

@test "onboard:遠端模式把 --stage 的 rootless/ 帶到目標機器(#242 B-M4c)" {
    gpu_conf
    printf '#!/bin/bash\nset -euo pipefail\nfetch_for() { touch "$1/$2-$3"; }\nMODE=remote\nexit 9\n' > "$R/monitor/client/install-gpu-exporter.sh"
    stub_monitor_docker "$amd_id"
    mkdir -p "$T/st/rootless"
    : > "$T/st/rootless/docker-ce-rootless-extras_29.0.0-1~ubuntu.24.04~noble_amd64.deb"
    stub_monitor_ssh "x86_64 nvidia"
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
    [ "$(steps | tr '\n' ' ')" = "onboard/hostname.sh onboard/admin-account.sh onboard/remove-tailscale.sh onboard/time-sync.sh onboard/apt-hold.sh ldap/install-sssd-ldap.sh ldap/fix-local-uid.sh ldap/install-home-perms.sh onboard/language.sh ldap/install-nas-folders.sh onboard/docker-engine.sh ldap/install-rootless-docker.sh ldap/install-docker-access.sh onboard/docker-gc.sh syslog/install-syslog.sh onboard/host-audit.sh onboard/host-noise.sh onboard/sshd-log.sh onboard/mdns.sh onboard/reboot.sh onboard/verify.sh " ]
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

one_remote() { bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host node-01 --class cluster --name node-01 --skip verify,reboot --no-nfs-allow --one-session "$@"; }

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

stub_early_systemd_exit() {
    export UNIT_STATE="$1"
    export UNIT_EXEC=${UNIT_EXEC-'{ path=/bin/bash ; argv[]=/bin/bash /tmp/onboard.rd/onboard/onboard.sh here --in-unit ; }'}
    stub ssh 'for a; do
        case "$a" in
            *SSH_CONNECTION*) echo 192.0.2.160 ;;
            *mktemp*) echo /tmp/onboard.rd ;;
            *"sudo bash"*) [ -z "$HANGUP" ] || kill -HUP "$PPID"; exit 1 ;;
            *"tail -n"*) echo remote-log-line; exit 0 ;;
            *"systemctl show -p ActiveState --value onboard-t592"*) [ -n "$UNIT_STATE" ] || exit 1; echo "$UNIT_STATE"; [ -z "${SLOW_SECOND_LINE:-}" ] || sleep 0.3; echo "$UNIT_EXEC" || exit 141; exit 0 ;;
            *"test -r /var/log/onboard/t592.log"*) exit 0 ;;
            *"cat /var/log/onboard/t592.rc"*) echo 0; exit 0 ;;
        esac
    done; [ -t 0 ] || cat >/dev/null'
}

@test "onboard:--one-session 的 systemd-run 提早結束但服務仍是 active 時,保留暫存目錄並用管理帳號讀記錄與結束碼" {
    stub_early_systemd_exit active
    run one_remote --session-id t592 --login installer
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"remote-log-line"* ]]
    calls | grep 'tail -n' | grep -q 'BatchMode=yes.*opsadmin@node-01'
    calls | grep -qF 'cat /var/log/onboard/t592.rc'
    calls | grep -qF 'rm -f /tmp/onboard.rd/bind'
    ! calls | grep -qF 'rm -rf /tmp/onboard.rd' || false
}

@test "onboard:--one-session 的同名服務是 active 但 ExecStart 指向別次的暫存目錄時,刪掉本次暫存目錄並回報失敗,不讀舊記錄與結束碼" {
    export UNIT_EXEC='{ path=/bin/bash ; argv[]=/bin/bash /tmp/onboard.other/onboard/onboard.sh here --in-unit ; }'
    stub_early_systemd_exit active
    run one_remote --session-id t592 --login installer
    echo "$output"
    [ "$status" -ne 0 ]
    calls | grep -qF 'rm -rf /tmp/onboard.rd'
    ! calls | grep -qE 'test -r /var/log/onboard/|tail -n|cat /var/log/onboard/' || false
}

@test "onboard:--one-session 的 systemd-run 提早結束但服務仍是 activating 時,保留暫存目錄並重新連線讀記錄" {
    stub_early_systemd_exit activating
    run one_remote --session-id t592 --login installer
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"remote-log-line"* ]]
    ! calls | grep -qF 'rm -rf /tmp/onboard.rd' || false
}

@test "onboard:--one-session 的 systemd-run 提早結束且服務是 inactive 時,刪掉暫存目錄並回報失敗,不重新連線讀記錄" {
    stub_early_systemd_exit inactive
    run one_remote --session-id t592 --login installer
    echo "$output"
    [ "$status" -ne 0 ]
    calls | grep -qF 'systemctl show -p ActiveState --value onboard-t592'
    calls | grep -qF 'rm -rf /tmp/onboard.rd'
    ! calls | grep -qE 'test -r /var/log/onboard/|tail -n|cat /var/log/onboard/' || false
}

@test "onboard:--one-session 的 systemd-run 提早結束且查不到服務狀態時,只刪密碼檔並提示暫存目錄,不等重新連線就回報失敗" {
    stub_early_systemd_exit ""
    printf 's3cret-pw\n' > "$T/bind"; chmod 600 "$T/bind"
    run timeout 30 bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host node-01 --class cluster --name node-01 --skip verify --no-nfs-allow --one-session --session-id t592 --login installer --bind-pw-file "$T/bind" --renew-wait 1
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$status" -ne 124 ]
    printf '%s\n' "$output" | grep -v '複製腳本到' | grep -qF '/tmp/onboard.rd'
    calls | grep -qF 'systemctl show -p ActiveState --value onboard-t592'
    calls | grep -qF 'rm -f /tmp/onboard.rd/bind'
    ! calls | grep -qF 'rm -rf /tmp/onboard.rd' || false
    ! calls | grep -qE 'test -r /var/log/onboard/|tail -n|cat /var/log/onboard/' || false
}

@test "onboard:--one-session 執行中管理端終端機被關掉、服務還在跑或查不到狀態時,保留腳本目錄、刪密碼檔並請執行中的服務停止" {
    export HANGUP=1
    for st in active activating ""; do
        : > "$T/log/calls"
        stub_early_systemd_exit "$st"
        run one_remote --session-id t592 --login installer
        echo "$output"
        [ "$status" -eq 129 ]
        calls | grep -qF 'sudo bash /tmp/onboard.rd/'
        calls | grep -qF 'rm -f /tmp/onboard.rd/bind'
        if [ -n "$st" ]; then
            calls | grep 'installer@node-01' | grep -qF 'touch /tmp/onboard.rd/stop'
            [[ "$output" == *"已請 node-01 做完目前步驟就停"* ]]
        fi
        ! calls | grep -qF 'rm -rf /tmp/onboard.rd' || false
    done
}

@test "onboard:--one-session 執行中管理端終端機被關掉、服務沒在跑時,照樣刪掉腳本目錄" {
    export HANGUP=1
    for st in inactive failed; do
        : > "$T/log/calls"
        stub_early_systemd_exit "$st"
        run one_remote --session-id t592 --login installer
        echo "$output"
        [ "$status" -eq 129 ]
        calls | grep -qF 'rm -rf /tmp/onboard.rd'
        [[ "$(calls)" != *"/tmp/onboard.rd/stop"* ]]
    done
}

@test "onboard:--one-session 查服務狀態時輸出分兩次送到,仍讀得到第一行的狀態並刪掉腳本目錄" {
    export HANGUP=1 SLOW_SECOND_LINE=1
    stub_early_systemd_exit inactive
    run one_remote --session-id t592 --login installer
    echo "$output"
    [ "$status" -eq 129 ]
    calls | grep -qF 'rm -rf /tmp/onboard.rd'
}

@test "onboard:非 one-session 執行中終端機被關掉時,直接刪掉腳本目錄,不查服務狀態" {
    export HANGUP=1
    stub_early_systemd_exit active
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host node-01 --class cluster --name node-01 --skip verify --no-nfs-allow
    echo "$output"
    [ "$status" -eq 129 ]
    calls | grep -qF 'rm -rf /tmp/onboard.rd'
    ! calls | grep -qF 'systemctl show -p ActiveState' || false
}

one_host_stubs() {
    stub systemd-run 'e=(T="$T"); while [ $# -gt 0 ] && [ "$1" != -- ]; do case "$1" in --setenv=*) e+=("${1#--setenv=}") ;; esac; shift; done; shift; echo unit-start >> "$T/log/steps"; exec env -i "${e[@]}" "$@"'
    stub systemctl 'case "$*" in "show -p ActiveState --value "*) echo inactive; exit 0 ;; *NetworkManager*) exit 0 ;; esac; [ "$1" = list-units ]'
    stub nmcli 'case "$*" in *"GENERAL.CON-UUID device show eth1") echo u-1 ;; *"ipv4.method connection show uuid u-1") cat "$T/method" 2>/dev/null || echo auto ;; "connection up uuid u-1 ifname eth1") echo renew >> "$T/log/steps"; touch "$T/renewed" ;; esac'
    stub ip 'case "$*" in "-o link show") echo "1: lo: <LOOPBACK> mtu 65536 link/loopback 00:00:00:00:00:00 brd 00:00:00:00:00:00"; echo "2: eth1: <BROADCAST> mtu 1500 link/ether 02:00:00:00:00:01 brd ff:ff:ff:ff:ff:ff" ;; "-4 -o addr show dev eth1") if [ -f "$T/renewed" ]; then echo "2: eth1    inet 192.0.2.45/24 brd 192.0.2.255 scope global eth1"; else echo "2: eth1    inet 192.0.2.160/24 brd 192.0.2.255 scope global eth1"; fi ;; esac'
    printf 's3cret-pw\n' > "$T/bind"; chmod 600 "$T/bind"
}
one_here() { h --class cluster --one-session --connect-ip 192.0.2.160 --renew-to 192.0.2.45 --renew-mac 02:00:00:00:00:01 --renew-wait 3 "$@"; }

@test "onboard here:--one-session 在 systemd 的暫時服務裡跑,續租排在 folders 前面,記錄與結束碼寫在 /var/log/onboard" {
    one_host_stubs
    [ "$(cat /repo/onboard/apt-wait.conf)" = 'DPkg::Lock::Timeout "900";' ]
    for f in hostname time-sync; do
        echo 'test "$APT_CONFIG" = "$ONBOARD_ROOT/onboard/apt-wait.conf"' >> "$R/onboard/$f.sh"
    done
    run one_here --session-id t3 --bind-pw-file "$T/bind"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(calls | grep -c '^systemd-run')" -eq 1 ]
    [ "$(calls | grep -c '^pgrep ')" -eq 1 ]
    [ "$(steps | tr '\n' ' ')" = "onboard/hostname.sh onboard/admin-account.sh unit-start onboard/remove-tailscale.sh onboard/time-sync.sh onboard/apt-hold.sh ldap/fix-local-uid.sh ldap/install-sssd-ldap.sh ldap/install-home-perms.sh onboard/language.sh renew ldap/install-nas-folders.sh onboard/docker-engine.sh ldap/install-rootless-docker.sh ldap/install-docker-access.sh onboard/docker-gc.sh syslog/install-syslog.sh onboard/host-audit.sh onboard/host-noise.sh onboard/sshd-log.sh onboard/mdns.sh onboard/reboot.sh onboard/verify.sh " ]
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
    stub systemctl 'case "$*" in "show -p ActiveState --value "*) echo inactive; exit 0 ;; *systemd-networkd*) exit 0 ;; esac; [ "$1" = list-units ]'
    stub ip 'case "$*" in "-o link show") echo "1: lo: <LOOPBACK> mtu 65536 link/ether 02:00:00:00:00:01 brd ff:ff:ff:ff:ff:ff" ;; "-4 -o addr show dev lo") if [ -f "$T/renewed" ]; then echo "1: lo    inet 192.0.2.45/24 scope global lo"; else echo "1: lo    inet 192.0.2.160/24 scope global lo"; fi ;; esac'
    stub networkctl 'case "$*" in --help) echo "  reconfigure DEVICES..." ;; "reconfigure lo") echo renew >> "$T/log/steps"; touch "$T/renewed" ;; esac'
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

@test "onboard here:--one-session 的 systemd-networkd 沒有 networkctl reconfigure 時,在任何步驟前就停止" {
    one_host_stubs
    stub systemctl 'case "$*" in "show -p ActiveState --value "*) echo inactive; exit 0 ;; *systemd-networkd*) exit 0 ;; esac; [ "$1" = list-units ]'
    stub ip 'case "$*" in "-o link show") echo "1: lo: <LOOPBACK> mtu 65536 link/ether 02:00:00:00:00:01 brd ff:ff:ff:ff:ff:ff" ;; "-4 -o addr show dev lo") if [ -f "$T/renewed" ]; then echo "1: lo    inet 192.0.2.45/24 scope global lo"; else echo "1: lo    inet 192.0.2.160/24 scope global lo"; fi ;; esac'
    stub networkctl 'case "$*" in --help) echo "  status DEVICES..." ;; esac'
    mkdir -p /run/systemd/netif/leases; touch "/run/systemd/netif/leases/$(cat /sys/class/net/lo/ifindex)"
    run one_here --session-id t31 --bind-pw-file "$T/bind"
    echo "$output"
    rm -f "/run/systemd/netif/leases/$(cat /sys/class/net/lo/ifindex)" /var/log/onboard/t31.*
    [ "$status" -ne 0 ]
    [[ "$output" == *"networkctl reconfigure"* ]]
    run test -s "$T/log/steps"
    [ "$status" -eq 1 ]
    run grep -q '^systemd-run' "$T/log/calls"
    [ "$status" -eq 1 ]
    run grep -q '^networkctl reconfigure' "$T/log/calls"
    [ "$status" -eq 1 ]
}

@test "onboard here:--one-session 換到保留的 IP 後重新啟動執行中的 sssd,驗證時 LDAP 不會因為剛換 IP 而離線" {
    one_host_stubs
    stub systemctl 'case "$*" in "show -p ActiveState --value "*) echo inactive; exit 0 ;; *NetworkManager*) exit 0 ;; "is-active --quiet sssd") exit 0 ;; "try-restart sssd") echo sssd-restart >> "$T/log/steps"; exit 0 ;; esac; [ "$1" = list-units ]'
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
    stub systemctl 'case "$*" in *NetworkManager*) exit 0 ;; "show -p ActiveState --value onboard-t24") echo inactive; exit 0 ;; esac; [ "$1" = list-units ]'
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
        stub systemctl "case \"\$*\" in *NetworkManager*) exit 0 ;; \"show -p ActiveState --value onboard-t25\") [ -f \"\$T/launched\" ] || { echo inactive; touch \"\$T/launched\"; exit 0; }; echo '$st'; [ -n '$st' ] || exit 1 ;; esac; [ \"\$1\" = list-units ]"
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

@test "onboard here:--one-session 的 systemd-run 以 0 結束但主機沒有留下結束碼時,不當成完成" {
    one_host_stubs
    stub systemd-run 'exit 0'
    for st in active inactive; do
        stub systemctl "case \"\$*\" in *NetworkManager*) exit 0 ;; \"show -p ActiveState --value onboard-t32\") [ -f \"\$T/launched\" ] || { echo inactive; touch \"\$T/launched\"; exit 0; }; echo $st; exit 0 ;; esac; [ \"\$1\" = list-units ]"
        rm -f "$T/launched"
        before="$(ls -d /run/onboard-work.* 2>/dev/null | sort)"
        run one_here --session-id t32 --bind-pw-file "$T/bind"
        echo "$output"
        after="$(ls -d /run/onboard-work.* 2>/dev/null | sort)"
        new="$(comm -13 <(echo "$before") <(echo "$after") | grep . || true)"
        rm -rf $new; rm -f /var/log/onboard/t32.*
        [ "$status" -eq 1 ]
    done
}

@test "onboard here:--one-session 查 unit 狀態的指令失敗時,就算有輸出也不刪密碼暫存目錄" {
    one_host_stubs
    stub systemd-run 'exit 1'
    stub systemctl 'case "$*" in *NetworkManager*) exit 0 ;; "show -p ActiveState --value onboard-t29") [ -f "$T/launched" ] || { echo inactive; touch "$T/launched"; exit 0; }; echo inactive; exit 1 ;; esac; [ "$1" = list-units ]'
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
    stub systemctl 'case "$*" in *NetworkManager*) exit 0 ;; "show -p ActiveState --value onboard-t26") echo active ;; esac; [ "$1" = list-units ]'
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
    [[ "$output" == *install-sssd-ldap.sh*"desktop/install-desktop-fixes.sh here --yes"*install-home-perms.sh*install-syslog.sh*"onboard/host-noise.sh here"*"onboard/sshd-log.sh here"*"onboard/mdns.sh here"*verify.sh* ]]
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
    [[ "${L[1]}" == *"opsadmin@192.0.2.21"*"--from tailscale --until monitor"* ]]
    [[ "${L[2]}" == *"opsadmin@192.0.2.21"*"--from reboot"* ]]
    [[ "${L[2]}" == *"--remove-account installer"*"--admin-key-checked"* ]]
    [[ "${L[1]}" != *"--remove-account"* ]]
    kc="$(calls | grep -n 'BatchMode=yes.*opsadmin@192.0.2.21 true' | head -n1 | cut -d: -f1)"
    c3="$(calls | grep -n -- '--from reboot' | head -n1 | cut -d: -f1)"
    [ -n "$kc" ] && [ "$kc" -lt "$c3" ]
}

@test "onboard:管理帳號的 key 登入失敗時不刪安裝帳號,停下說明" {
    printf 'LDAP_CHECK_USER=alice\n' >> "$T/onboard.conf"
    stub ssh 'case "$*" in *PubkeyAuthentication=no*) echo "Permission denied (publickey)." >&2; exit 255 ;; esac; if [ "${!#}" = true ] && [[ "$*" == *opsadmin@* ]]; then exit 255; fi; for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --login installer --remove-account installer
    echo "$output"
    [ "$status" -ne 0 ]
    ! calls | grep -q -- '--from cleanup' || false
    ! calls | grep -q -- '--from reboot' || false
    [[ "$output" == *"沒有刪"* ]]
}

@test "onboard:--skip cleanup 時不刪安裝帳號" {
    stub ssh 'case "$*" in *PubkeyAuthentication=no*) echo "Permission denied (publickey)." >&2; exit 255 ;; esac; for a; do case "$a" in *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host 192.0.2.21 --class cluster --name node-01 --login installer --remove-account installer --skip cleanup
    echo "$output"
    [ "$status" -eq 0 ]
    ! calls | grep -q -- '--from cleanup' || false
    [ "$(calls | grep -c 'onboard/onboard.sh here')" -eq 3 ]
    calls | grep 'onboard/onboard.sh here' | grep -q -- '--from reboot'
    ! calls | grep 'onboard/onboard.sh here' | grep -q -- '--remove-account' || false
}

@test "onboard:--one-session 加 --remove-account 時,刪帳號那一段用名稱連線,不再續租、不用暫時服務" {
    printf 'LDAP_CHECK_USER=alice\n' >> "$T/onboard.conf"
    stub ssh 'case "$*" in *PubkeyAuthentication=no*) echo "Permission denied (publickey)." >&2; exit 255 ;; esac; for a; do case "$a" in *SSH_CONNECTION*) echo 192.0.2.160 ;; *mktemp*) echo /tmp/onboard.rd ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host node-01 --class cluster --name node-01 --no-nfs-allow --one-session --session-id t9 --login installer --connect-ip 192.0.2.160 --host-key-alias ip.lab.node-01 --renew-to 192.0.2.45 --renew-mac 02:00:00:00:00:01 --renew-wait 1 --remove-account installer
    echo "$output"
    [ "$status" -eq 0 ]
    first="$(calls | grep 'onboard/onboard.sh here' | head -n1)"
    last="$(calls | grep 'onboard/onboard.sh here' | tail -n1)"
    [ "$(calls | grep -c 'onboard/onboard.sh here')" -eq 2 ]
    [[ "$first" == *"installer@node-01"*"--until monitor"*"--one-session"* ]]
    [[ "$last" == *"--remove-account installer"* ]]
    [[ "$last" == *"opsadmin@node-01"*"--from reboot"* ]]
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

@test "onboard here:reboot 預設 manual，依類別傳入 GPU 和允許的帳號" {
    run h --class cluster --from reboot --until reboot
    [ "$status" -eq 0 ]
    [[ "$(cat "$T/log/steps")" == *"reboot.sh here "*"--mode manual"* ]]
    [[ "$(cat "$T/log/steps")" != *--gpu* ]]
    gpu_conf
    run h --class gpu --from reboot --until reboot --login installer --reboot auto
    [ "$status" -eq 0 ]
    line="$(tail -1 "$T/log/steps")"
    [[ "$line" == *"--mode auto"* && "$line" == *--gpu* ]]
    grep -Eq -- '--allow-users (opsadmin,installer|installer,opsadmin)( |$)' <<< "$line"
    run h --class cluster --from reboot --until reboot --remove-account olduser
    [ "$status" -eq 0 ]
    tail -1 "$T/log/steps" | grep -Eq -- '--allow-users (opsadmin,olduser|olduser,opsadmin)( |$)'
}

@test "onboard here:reboot 原樣傳回 4 和 5，其他錯誤照常停止" {
    for rc in 4 5 1; do
        echo "exit $rc" > "$R/onboard/reboot.sh"
        run h --class cluster --from reboot
        [ "$status" -eq "$rc" ]
        [ ! -s "$T/log/steps" ]
        if [ "$rc" = 1 ]; then
            [[ "$output" == *失敗*"--from reboot"* ]]
        else
            [[ "$output" != *失敗* ]]
        fi
    done
}

reboot_ssh() {
    hk_stubs
    mv "$T/boot_id" "$T/old-id"
    stub sleep
    stub ssh 'case "$*" in
        "-G "*) printf "hostname 192.0.2.21\nport 22\nhostkeyalias ip.lab.node-01\nuserknownhostsfile %s\n" "$T/kh"; exit 0 ;;
        *mktemp*) echo /tmp/onboard.rd; exit 0 ;;
        *"systemctl is-system-running --wait"*)
            case "${BOOT_STATE:-running}" in
                degraded) echo degraded; exit 1 ;;
                timeout) exit 124 ;;
                *) echo running; exit 0 ;;
            esac ;;
        *"/proc/sys/kernel/random/boot_id"*|*"onboard/onboard.sh here"*)
            for a; do
                case "$a" in UserKnownHostsFile=*) cat "${a#*=}" >> "$T/pins" ;; esac
            done ;;
    esac
    case "$*" in
        *"/proc/sys/kernel/random/boot_id"*)
            n=$(grep -c /proc/sys/kernel/random/boot_id "$T/log/calls")
            case "$n" in
                1|3) cat "$T/old-id" ;;
                2) exit 255 ;;
                *) if [ -f "$T/stuck" ]; then cat "$T/old-id"; else echo 00000000-0000-4000-8000-000000000002; fi ;;
            esac ;;
        *"onboard/onboard.sh here"*)
            n=$(grep -c "onboard/onboard.sh here" "$T/log/calls")
            rc="$(sed -n "${n}p" "$T/results")"
            exit "${rc:-1}" ;;
        *) [ -t 0 ] || cat >/dev/null ;;
    esac'
}
reboot_remote() {
    timeout 12 bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host node-01 --class cluster --name node-01 \
        --hostkey-fp "$FP" --from reboot --until reboot --reboot auto "$@"
}

@test "onboard:boot_id 改變後等 running 或 degraded，最多等 120 秒" {
    reboot_ssh
    for state in running degraded; do
        export BOOT_STATE="$state"
        : > "$T/log/calls"
        printf '5\n0\n' > "$T/results"
        run reboot_remote
        [ "$status" -eq 0 ]
        [[ "$output" != *開機就緒逾時* ]]
        events="$(calls | awk '/\/boot_id/{print "id"} /onboard\/onboard.sh here/{print "here"} /is-system-running/{print "wait"}')"
        [ "$events" = $'id\nhere\nid\nid\nid\nwait\nhere' ]
        calls | grep -q 'StrictHostKeyChecking=yes.*opsadmin@node-01 timeout 120 systemctl is-system-running --wait$'
    done
}

@test "onboard:只用剩餘秒數等開機，逾時提醒一次仍重跑第二段" {
    reboot_ssh
    export BOOT_STATE=timeout
    printf '5\n0\n' > "$T/results"
    run reboot_remote --reboot-wait 45
    [ "$status" -eq 0 ]
    calls | grep -Eq 'opsadmin@node-01 timeout ([1-9]|[1-3][0-9]|4[0-5]) systemctl is-system-running --wait$'
    [ "$(grep -c 開機就緒逾時 <<< "$output")" -eq 1 ]
    calls | grep 'onboard/onboard.sh here' | grep -q -- '--rebooted'
}

@test "onboard:從 reboot 續跑到重開後都用目前 IP 和金鑰別名" {
    reboot_ssh
    printf '5\n0\n' > "$T/results"
    run reboot_remote --one-session --connect-ip 192.0.2.160 --host-key-alias ip.lab.node-01 --renew-to 192.0.2.45 --renew-mac 02:00:00:00:00:01
    [ "$status" -eq 0 ]
    [ "$(calls | grep -c 'onboard/onboard.sh here')" -eq 2 ]
    ! calls | grep '^ssh ' | grep -vF 'HostName=192.0.2.160' || false
    ! calls | grep '^ssh ' | grep -vF 'HostKeyAlias=ip.lab.node-01' || false
    [[ "$(calls)" != *"--renew-to"* ]]
}

@test "onboard:從 gpu-exporter、cleanup 或 verify 續跑用目前 IP 和別名且不續租" {
    stub ssh 'case "$*" in
        *PubkeyAuthentication=no*) echo "Permission denied (publickey)." >&2; exit 255 ;;
        *mktemp*) echo /tmp/onboard.rd ;;
        *) [ -t 0 ] || cat >/dev/null ;;
    esac'
    for step in gpu-exporter cleanup verify; do
        : > "$T/log/calls"
        run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host node-01 --class cluster --name node-01 --from "$step" --one-session --connect-ip 192.0.2.160 --host-key-alias ip.lab.node-01 --renew-to 192.0.2.45 --renew-mac 02:00:00:00:00:01
        [ "$status" -eq 0 ]
        calls | grep -q 'HostName=192.0.2.160.*HostKeyAlias=ip.lab.node-01.*opsadmin@node-01 true'
        calls | grep -q "HostName=192.0.2.160.*HostKeyAlias=ip.lab.node-01.*onboard/onboard.sh here.*--from $step"
        calls | grep -q 'HostName=192.0.2.160.*HostKeyAlias=ip.lab.node-01.*PubkeyAuthentication=no'
        [[ "$(calls)" != *"--renew-to"* ]]
    done
}

@test "onboard:從 reboot 跳過 cleanup 只允許安裝帳號留在線上，仍用管理帳號登入" {
    reboot_ssh
    echo 0 > "$T/results"
    run reboot_remote --one-session --login installer --skip cleanup
    [ "$status" -eq 0 ]
    calls | grep -q 'opsadmin@node-01.*onboard/onboard.sh here.*--login installer'
    [[ "$(calls)" != *installer@* && "$(calls)" != *--remove-account* ]]
}

@test "onboard:未指定指紋時只固定掃描命中的第二把已知金鑰" {
    reboot_ssh
    echo 0 > "$T/results"
    printf 'ip.lab.node-01 %s\nip.lab.node-01 %s\n' "$(cat "$T/hk2.pub")" "$(cat "$T/hk.pub")" > "$T/kh"
    run hk_remote --from reboot --until reboot --reboot auto
    [ "$status" -eq 0 ]
    calls | grep -q '^ssh-keyscan '
    [ "$(cut -d' ' -f1-3 "$T/pins" | sort -u)" = "ip.lab.node-01 $(cut -d' ' -f1,2 "$T/hk.pub")" ]
}

@test "onboard:未指定指紋且掃描未命中任何已知金鑰時不登入" {
    reboot_ssh
    echo 0 > "$T/results"
    printf 'ip.lab.node-01 %s\nip.lab.node-01 %s\n' "$(cat "$T/hk2.pub")" "$(cat "$T/key.pub")" > "$T/kh"
    run hk_remote --from reboot --until reboot --reboot auto
    [ "$status" -eq 1 ]
    calls | grep -q '^ssh-keyscan '
    ! calls | grep '^ssh ' | grep -v '^ssh -G ' || false
}

@test "onboard:斷線或 boot_id 沒變時繼續等，變更後用同一把主機金鑰重跑第二段" {
    reboot_ssh
    printf '5\n0\n' > "$T/results"
    run reboot_remote --reboot-wait 60
    echo "$output"
    [ "$status" -eq 0 ]
    events="$(calls | awk '/\/boot_id/{print "id"} /onboard\/onboard.sh here/{print "here"} /^sleep /{print $2}')"
    [ "$events" = $'id\nhere\n5\nid\n5\nid\n5\nid\nhere' ]
    [ "$(calls | grep -c 'BatchMode=yes.*opsadmin@node-01.*\/boot_id')" -eq 4 ]
    [ "$(calls | grep -E '/boot_id|onboard/onboard.sh here' | grep -c 'StrictHostKeyChecking=yes')" -eq 6 ]
    [ "$(grep -Fxc "ip.lab.node-01 $(cut -d' ' -f1,2 "$T/hk.pub")" "$T/pins")" -eq 6 ]
    [ "$(calls | grep 'onboard/onboard.sh here' | grep -- '--from reboot' | grep -- '--until reboot' | grep -c -- '--reboot auto')" -eq 2 ]
}

@test "onboard:等重開逾時就停止，提示查看主控台及從 reboot 接續" {
    reboot_ssh
    touch "$T/stuck"
    echo 5 > "$T/results"
    run reboot_remote --reboot-wait 1
    [ "$status" -eq 1 ]
    [[ "$output" == *主控台* && "$output" == *"--from reboot"* ]]
    [ "$(calls | grep -c 'onboard/onboard.sh here')" -eq 1 ]
}

@test "onboard:第二段再回 5 時停止，不再等下一次重開" {
    reboot_ssh
    printf '5\n5\n0\n' > "$T/results"
    run reboot_remote
    [ "$status" -eq 1 ]
    [ "$(calls | grep -c 'onboard/onboard.sh here')" -eq 2 ]
    [ "$(calls | grep -c /boot_id)" -eq 4 ]
}

@test "onboard:第二段回 4 時提示重開後從 reboot 接續" {
    reboot_ssh
    echo 4 > "$T/results"
    run reboot_remote
    [ "$status" -eq 4 ]
    [[ "$output" == *重開*"--from reboot"* ]]
    [ "$(calls | grep -c 'onboard/onboard.sh here')" -eq 1 ]
}

@test "onboard:第一段缺 docker 回 3 時不進入 reboot" {
    stub ssh 'case "$*" in
        *mktemp*) echo /tmp/onboard.rd ;;
        *ActiveState*) echo inactive ;;
        *"onboard/onboard.sh here"*) exit 3 ;;
        *) [ -t 0 ] || cat >/dev/null ;;
    esac'
    run bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host node-01 --class cluster --name node-01 \
        --from rootless --one-session --stop-without-docker
    [ "$status" -eq 3 ]
    [ "$(calls | grep -c 'onboard/onboard.sh here')" -eq 1 ]
    [[ "$(calls)" != *boot_id* && "$(calls)" != *"--from reboot"* ]]
}

personal() {
    ssh-keygen -q -t ed25519 -N '' -f "$T/personal"
    printf 'SESSION_USER=ldapuser\nSSH_IDENTITY=%s/personal\n' "$T" >> "$T/onboard.conf"
    printf 'personal-s3cret\n' > "$T/spw"; chmod 600 "$T/spw"
}

@test "未設 SESSION_USER 維持原本 SSH 參數並略過 sessionkey" {
    run h --class cluster --from sessionkey --until sessionkey
    [ "$status" -eq 0 ]
    [[ "$output" == *sessionkey:不用做* ]]
    pw_stubs
    run pw_remote --until timesync
    [ "$status" -eq 0 ]
    calls | grep -q 'PasswordAuthentication=yes installer@'
    calls | grep -q 'ControlPersist=600 opsadmin@'
    [[ "$(calls)" != *session.pub* && "$(calls)" != *BatchMode* ]]
}

@test "個人帳號格式、同名、缺私鑰設定或公鑰都在連線前拒絕" {
    stub ssh
    for name in opsadmin Bad.name ldapuser; do
        echo "SESSION_USER=$name" >> "$T/onboard.conf"
        run one_remote --until admin
        [ "$status" -ne 0 ]
        [[ "$output" == *SESSION_USER* ]]
    done
    echo "SSH_IDENTITY=$T/missing" >> "$T/onboard.conf"
    run one_remote
    [ "$status" -ne 0 ]
    [[ "$output" == *missing.pub* ]]
    [ -z "$(calls)" ]
}

@test "個人帳號拒絕拆段及不安全的密碼檔" {
    personal
    run pw_remote --until admin
    [ "$status" -ne 0 ]
    [[ "$output" == *new-host.sh* && "$output" == *--one-session* ]]
    cp "$T/spw" "$R/pw"; chmod 644 "$T/spw"
    for f in "$T/spw" "$R/pw"; do
        run one_remote --session-pw-file "$f"
        [ "$status" -ne 0 ]
        [[ "$output" == *--session-pw-file* ]]
    done
    [ -z "$(calls)" ]
}

@test "個人公鑰在 homes 後續租前安裝，記錄只授權本人，重開與驗證帶入帳號和備援公鑰" {
    personal
    one_host_stubs
    stub getent 'echo ldapuser:x:1001:1001::/home/ldapuser:/bin/bash'
    stub runuser 'exit 1'
    stub setfacl
    stub chgrp
    run one_here --session-id personal --from homes --login installer --session-pubkey "$T/personal.pub"
    [ "$status" -eq 0 ]
    [[ "$(steps | tr '\n' ' ')" == *"install-home-perms.sh onboard/session-key.sh onboard/language.sh renew ldap/install-nas-folders.sh"* ]]
    grep -Fq "session-key.sh here --user ldapuser --pubkey $T/personal.pub" "$T/log/steps"
    grep -q -- '--allow-users .*ldapuser' "$T/log/steps"
    grep -Fq -- "--admin-pubkey $T/key.pub" "$T/log/steps"
    calls | grep -q "setfacl -m u:ldapuser:x /var/log/onboard"
    for ext in log rc; do calls | grep -q "setfacl -m u:ldapuser:r /var/log/onboard/personal.$ext"; done
    [[ "$(calls)" != *chgrp* ]]
    rm -f /var/log/onboard/personal.*
}

@test "沒有可用 ACL 時只有個人帳號可讀記錄與結束碼" {
    one_host_stubs
    personal
    stub getent 'echo ldapuser:x:65534:65534::/home/ldapuser:/bin/bash'
    stub chown '[ "$1" = ldapuser ] && /usr/bin/chown nobody "$2"'
    stub setfacl 'exit 1'
    run one_here --session-id fallback --from timesync --until timesync
    [ "$status" -eq 0 ]
    for ext in log rc; do
        [ "$(stat -c %U:%a /var/log/onboard/fallback."$ext")" = nobody:400 ]
    done
    rm -f /var/log/onboard/fallback.*
}

@test "從 timesync 到 sessionkey 用安裝帳號，從 folders 起只用個人金鑰與 sudo 標準輸入" {
    personal
    pw_stubs
    for start in timesync sessionkey folders engine; do
        : > "$T/log/calls"
        run pw_remote --from "$start" --until engine --session-pw-file "$T/spw" --bind-pw-file "$T/bpw"
        [ "$status" -eq 0 ]
        [[ "$(calls)" != *opsadmin@* && "$output$(calls)" != *s3cret* ]]
        if [[ "$start" = timesync || "$start" = sessionkey ]]; then
            calls | grep -q 'installer@.*sudo bash.*--session-pubkey /tmp/onboard.rd/session.pub'
            [[ "$(calls)" != *ldapuser@* ]]
        else
            calls | grep -q 'BatchMode=yes.*PreferredAuthentications=publickey.*ldapuser@.*sudo -S'
            [[ "$(calls)" != *installer@* && "$(calls)" != *PasswordAuthentication=yes* ]]
            [ "$(cat "$T/stdin-0")" = $'personal-s3cret\n--onboard-secrets--' ]
        fi
    done
}

@test "個人帳號斷線後用金鑰讀進度，未給密碼檔由 sudo 詢問" {
    personal
    stub ssh 'case "$*" in *mktemp*) echo /tmp/onboard.rd ;; *"sudo bash"*) exit 255 ;; *"cat /var/log/onboard/"*) echo 0 ;; *) cat >/dev/null ;; esac'
    run one_remote --from folders
    [ "$status" -eq 0 ]
    calls | grep -q 'ssh -t .*ldapuser@.*sudo bash'
    calls | grep -q 'BatchMode=yes.*PreferredAuthentications=publickey.*ldapuser@.*cat /var/log/onboard/'
    [[ "$(calls)" != *opsadmin@* ]]
}

@test "備援帳號重新上線允許 agent 金鑰，登入密碼只交給 sudo" {
    personal
    hk_stubs
    pw_stubs
    sed -i '3i if [ "$1" = -G ]; then printf "hostname 192.0.2.21\\nport 22\\nuserknownhostsfile %s\\n" "$T/kh"; exit 0; fi' "$T/bin/ssh"
    run pw_remote --hostkey-fp "$FP" --login opsadmin --one-session --until admin --login-pw-file "$T/lpw" --admin-pw-file "$T/apw"
    [ "$status" -eq 0 ]
    calls | grep -q 'PreferredAuthentications=publickey.*opsadmin@.*sudo -S.*--until admin'
    [[ "$(calls)" != *IdentitiesOnly=yes* && "$(calls)" != *PubkeyAuthentication=no* ]]
    [ "$(calls | grep -v '^ssh -G ' | grep opsadmin@ | grep -Fvc -- '-o IdentitiesOnly=no')" -eq 0 ]
    [ ! -f "$T/askpass-out" ]
    [ "$(cat "$T/stdin-0")" = $'login-s3cret\n--onboard-secrets--\nadmin admin-s3cret' ]
}

@test "備援帳號重新上線從 reboot 改用個人帳號且不刪帳號" {
    personal
    reboot_ssh
    sed -i '3i if [[ "$*" == *PubkeyAuthentication=no* ]]; then echo "Permission denied (publickey)" >&2; exit 255; fi' "$T/bin/ssh"
    printf '0\n5\n0\n' > "$T/results"
    run reboot_remote --from hostname --until verify --one-session --login opsadmin
    [ "$status" -eq 0 ]
    calls | grep -q 'opsadmin@.*sudo bash.*--until monitor'
    calls | grep -q 'ldapuser@.*sudo bash.*--from reboot'
    [[ "$(calls)" != *--remove-account* ]]
    run h --class cluster --login opsadmin --session-pubkey "$T/personal.pub"
    [ "$status" -eq 0 ]
    [[ "$(steps)" == *admin-account.sh* && "$(steps)" != *remove-account.sh* ]]
}

resume_as_admin() {
    personal
    reboot_ssh
    sed -i '3i if [[ "$*" == *PubkeyAuthentication=no* ]]; then echo "Permission denied (publickey)" >&2; exit 255; fi' "$T/bin/ssh"
    admin="$(sed -n 's/^ADMIN_USER=//p' "$T/onboard.conf")"
    session="$(sed -n 's/^SESSION_USER=//p' "$T/onboard.conf")"
    printf '0\n0\n' > "$T/results"
    run reboot_remote --from tailscale --until verify --one-session --login "$admin" "$@"
    [ "$status" -eq 0 ]
    [[ "$(calls)" != *--remove-account* ]]
}

@test "備援帳號從 tailscale 續跑，從 reboot 起改用個人帳號" {
    resume_as_admin
    calls | grep -q "$admin@.*sudo bash.*--from tailscale --until monitor"
    calls | grep -q "$session@.*sudo bash.*--from reboot --until verify"
}

check_cleanup_session() {
    resume_as_admin "$@"
    calls | grep -q "$admin@.*sudo bash.*--from tailscale --until gpu-exporter"
    mapfile -t checks < <(calls | grep -E "$session@[^ ]+ (true$|.*sudo bash.*onboard/onboard.sh here)")
    [[ "${checks[0]}" == *"PreferredAuthentications=publickey"*"$session@"*" true" ]]
    [[ "${checks[1]}" == *"sudo bash"*"--from cleanup --until verify"* ]]
}

@test "備援帳號指定 --skip reboot，從 cleanup 起確認個人金鑰並改用個人帳號" {
    check_cleanup_session --skip reboot
}

@test "備援帳號依類別跳過 reboot，從 cleanup 起確認個人金鑰並改用個人帳號" {
    echo CLASS_cluster_SKIP=reboot >> "$T/onboard.conf"
    check_cleanup_session
}

@test "上線、重開、清理與驗證全程只對備援帳號檢查拒絕密碼" {
    personal
    reboot_ssh
    sed -i '3i if [[ "$*" == *opsadmin@* ]]; then echo "Permission denied (publickey)" >&2; exit 255; fi' "$T/bin/ssh"
    printf '0\n5\n0\n' > "$T/results"
    run reboot_remote --from hostname --until verify --one-session --login installer --remove-account installer
    [ "$status" -eq 0 ]
    [[ "$output" == *"ldapuser 用 key 登入成功"*"opsadmin 不接受密碼登入"* ]]
    [ "$(calls | grep -c opsadmin@)" -eq 1 ]
    calls | grep -q 'PubkeyAuthentication=no opsadmin@'
    calls | grep -q 'installer@.*cat > /tmp/onboard.rd/session.pub'
    calls | grep -q 'ldapuser@.*--remove-account installer'
    calls | grep -q 'ldapuser@.*boot_id'
    calls | grep -q 'ldapuser@.*is-system-running'
    [ "$(calls | grep ldapuser@ | grep -vc 'BatchMode=yes.*PreferredAuthentications=publickey')" -eq 0 ]
    [ "$(calls | grep ldapuser@ | grep -Fvc -- "-i $T/personal -o IdentitiesOnly=yes")" -eq 0 ]
}

@test "個人金鑰驗證失敗就停止清理" {
    personal
    stub ssh 'case "$*" in *"ldapuser@node-01 true") exit 255 ;; esac'
    run one_remote --from cleanup --remove-account installer
    [ "$status" -ne 0 ]
    [[ "$output" == *"ldapuser 用 key 登入"*"沒有刪 installer"* ]]
    [[ "$(calls)" != *"sudo bash"* && "$(calls)" != *opsadmin@* ]]
}

@test "安裝與個人 sudo 密碼分段傳遞，備援密碼只送到 admin" {
    personal
    hk_stubs
    pw_stubs
    sed -i '3i if [ "$1" = -G ]; then printf "hostname 192.0.2.21\\nport 22\\nuserknownhostsfile %s\\n" "$T/kh"; exit 0; fi' "$T/bin/ssh"
    run pw_remote --hostkey-fp "$FP" --skip reboot --remove-account installer --login-pw-file "$T/lpw" --admin-pw-file "$T/apw" \
        --bind-pw-file "$T/bpw" --session-pw-file "$T/spw" --one-session
    [ "$status" -eq 0 ]
    [ "$(cat "$T/stdin-0")" = $'login-s3cret\n--onboard-secrets--\nadmin admin-s3cret\nbind bind-s3cret' ]
    [ "$(cat "$T/stdin-1")" = $'personal-s3cret\n--onboard-secrets--' ]
    [[ "$output$(calls)$(cat "$T/log/env")" != *s3cret* ]]
    [[ "$(calls)" != *opsadmin@* ]]
}

@test "onboard 在連線前拒絕與 SESSION_USER 同名的安裝帳號" {
    personal
    stub ssh
    run one_remote --login ldapuser
    [ "$status" -ne 0 ]
    [[ "$output" == *安裝帳號請另外取名* ]]
    [ -z "$(calls)" ]
}

@test "遠端連線前拒絕無效、多行或含 PRIVATE KEY 的個人公鑰" {
    personal
    stub ssh
    stub ssh-keyscan
    key="$(cat "$T/personal.pub")"
    for value in 'ssh-ed25519 bad' "host $key" "$key"$'\n'"$key" "$key PRIVATE KEY"; do
        echo "$value" > "$T/personal.pub"
        run one_remote --login installer
        [ "$status" -ne 0 ]
        [[ "$output" == *personal.pub* ]]
        [ -z "$(calls)" ]
    done
}

@test "SESSION_USER 與本機帳號同名時不授權記錄與結束碼" {
    one_host_stubs
    printf 'SESSION_USER=nobody\nSSH_IDENTITY=%s/key\n' "$T" >> "$T/onboard.conf"
    stub setfacl 'exit 1'
    run one_here --session-id localuser --from timesync --until timesync
    [ "$status" -eq 0 ]
    [[ "$(calls)" != *setfacl* ]]
    for ext in log rc; do
        [ "$(stat -c %U:%a /var/log/onboard/localuser."$ext")" = root:600 ]
    done
    rm -f /var/log/onboard/localuser.*
}

@test "個人帳號重連多等 900 秒並提示用安裝帳號查看記錄" {
    personal
    stub sleep
    stub ssh 'case "$*" in *mktemp*) echo /tmp/onboard.rd ;; *"sudo bash"*|*"test -r /var/log/onboard/"*) exit 255 ;; *) cat >/dev/null ;; esac'
    run one_remote --from timesync --until timesync --login installer --session-id waiting --renew-wait 5
    [ "$status" -ne 0 ]
    [[ "$output" == *"sessionkey 完成前連不上是預期的"*"905 秒"*"installer@node-01"*"sudo tail /var/log/onboard/waiting.log"* ]]
    [ "$(calls | grep -c 'ldapuser@node-01 test -r /var/log/onboard/waiting.log')" -eq 181 ]
    run one_remote --from timesync --until timesync --login installer --session-id waiting --renew-wait 5 --connect-ip 192.0.2.160
    [ "$status" -ne 0 ]
    [[ "$output" == *"ssh -t installer@192.0.2.160 sudo tail /var/log/onboard/waiting.log"* ]]
}

@test "onboard info:只在有設定 SSH_IDENTITY 時列出 identity" {
    run bash /repo/onboard/onboard.sh info --config "$T/onboard.conf" --class cluster
    [ "$status" -eq 0 ]
    ! grep -q '^identity' <<< "$output" || false
    echo "SSH_IDENTITY=$T/key" >> "$T/onboard.conf"
    run bash /repo/onboard/onboard.sh info --config "$T/onboard.conf" --class cluster
    [ "$status" -eq 0 ]
    grep -Fxq "identity $T/key" <<< "$output"
}

@test "onboard here:別的 onboard 服務還在執行，請先等它結束，不啟動新工作" {
    one_host_stubs
    stub systemctl 'case "$1" in
        show) echo inactive ;;
        list-units) echo "onboard-previous.service loaded active running" ;;
    esac'
    ONBOARD_PREVIOUS_WAIT=0 run h --class cluster --one-session --session-id next --until timesync
    [ "$status" -ne 0 ]
    calls | grep -Fxq "systemctl list-units --no-legend --state=active,activating,deactivating onboard-*.service"
    [[ "$output" == *上一次*等* ]]
    [ -z "$(steps)" ]
    [[ "$(calls)" != *systemd-run* ]]
}

@test "onboard here:從 reboot、cleanup 或 verify 續跑時，上一次的服務還在執行就停下" {
    stub systemctl '[ "$1" != list-units ] || echo "onboard-previous.service loaded active running"'
    for s in reboot cleanup verify; do
        ONBOARD_PREVIOUS_WAIT=0 run h --class cluster --from "$s"
        echo "$output"
        [ "$status" -ne 0 ]
        [[ "$output" == *上一次*等* ]]
        [ -z "$(steps)" ]
    done
}

@test "onboard here:查不到上一次服務的狀態時停下，不續跑" {
    stub systemctl '[ "$1" != list-units ] || exit 1'
    for s in reboot verify; do
        ONBOARD_PREVIOUS_WAIT=0 run h --class cluster --from "$s"
        echo "$output"
        [ "$status" -ne 0 ]
        [[ "$output" == *查不到*服務* ]]
        [ -z "$(steps)" ]
    done
}

@test "onboard here:上一次的服務正要結束時等它結束再做" {
    stub sleep
    stub systemctl 'if [ "$1" = list-units ] && [ "$(grep -c "^systemctl list-units" "$T/log/calls")" -le 2 ]; then echo "onboard-previous.service loaded active running"; fi'
    run h --class cluster --from verify
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(steps)" = onboard/verify.sh ]
    [ "$(calls | grep -c '^sleep 1$')" -eq 2 ]
}

abort_follow() {
    hk_stubs
    printf 'adm-s3cret\n' > "$T/apw"; chmod 600 "$T/apw"
    mv "$T/bin/ssh" "$T/bin/plain"
    stub ssh 'case "$*" in
        *"sudo bash"*) exit 255 ;;
        *"HostName=192.0.2.160"*"test -r"*|*"installer@node-01 "*systemctl*|*"installer@node-01 touch"*) exit 255 ;;
        *"/tmp/onboard.rd/stop"*) cat > "$T/stop-input"; exit "${STOP_RC:-0}" ;;
        *"test -r /var/log/onboard/"*) exit 0 ;;
        *"tail -n"*) kill -TERM "$PPID"; exit 0 ;;
        *"systemctl show"*) echo active; exit 0 ;;
    esac
    exec "$T/bin/plain" "$@"'
    run timeout 60 bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host node-01 --class cluster --name node-01 --skip verify,reboot \
        --no-nfs-allow --one-session --session-id abort --from timesync --until folders --login installer --hostkey-fp "$FP" \
        --connect-ip 192.0.2.160 --renew-to 192.0.2.45 --renew-mac 02:00:00:00:00:01 --renew-wait 1 "$@"
    echo "$output"
    calls
    [ "$status" -eq 143 ]
}

@test "onboard:換 IP 後重新連線看進度時被中斷，用管理帳號從新的連線請主機停下" {
    abort_follow --admin-pw-file "$T/apw"
    line="$(calls | grep '/tmp/onboard.rd/stop')"
    [[ "$line" == *"opsadmin@node-01"*"sudo -S"* && "$line" != *HostName=192.0.2.160* ]]
    [ "$(cat "$T/stop-input")" = adm-s3cret ]
    [[ "$output" == *"已請 node-01 做完目前步驟就停"* ]]
    [[ "$output$(calls)" != *adm-s3cret* ]]
    ! calls | grep -qF 'rm -rf /tmp/onboard.rd' || false
}

@test "onboard:中斷時通知不到主機就警告，沒有 sudo 密碼時不試 sudo" {
    export STOP_RC=1
    abort_follow
    [[ "$output" == *"警告"*"無法通知 node-01 停止"* ]]
    [[ "$(calls | grep '/tmp/onboard.rd/stop')" != *sudo* ]]
}

@test "onboard:準備映像檔途中被中斷，先改回原本的 tag 才放掉鎖" {
    stage_monitor
    stub_monitor_ssh "x86_64 none"
    export XDG_RUNTIME_DIR="$T"
    stub docker 'case "$1" in
        image) [ -e "$T/tagged" ] && echo sha256:new || echo sha256:old ;;
        tag) if [ "$2" = sha256:old ]; then
                sleep 0.3
                flock -n "$T/nas_setup-images-$UID.lock" true && touch "$T/unlocked"
                rm "$T/tagged"
            else touch "$T/tagged"; fi ;;
        save) touch "$T/saving"; exec sleep 20 ;;
    esac'
    export T; export -f prepare_monitor
    for sig in TERM INT HUP; do
        rm -f "$T/saving"
        python3 -c 'import os,signal,sys
for s in (signal.SIGINT,signal.SIGHUP,signal.SIGTERM): signal.signal(s,signal.SIG_DFL)
os.setsid(); os.execvp("bash",["bash","-c","prepare_monitor node-01"])' > "$T/out" 2>&1 &
        p=$!
        for i in {1..100}; do [ ! -e "$T/saving" ] || break; sleep 0.1; done
        [ -e "$T/saving" ]
        kill -"$sig" -- "-$p"
        rc=0; wait "$p" || rc=$?
        [ "$rc" -ne 0 ]
        for i in {1..50}; do flock -n "$T/nas_setup-images-$UID.lock" true && break; sleep 0.1; done
        flock -n "$T/nas_setup-images-$UID.lock" true
        [ ! -e "$T/tagged" ]
        [ ! -e "$T/unlocked" ]
    done
}

stop_after_uid() {
    one_host_stubs
    local rd
    rd="$(mktemp -d /tmp/onboard.XXXXXX)"
    cp -r "$R/." "$rd/"
    cp /repo/onboard/onboard.sh "$rd/onboard/"
    echo 'touch "$ONBOARD_ROOT/stop"' >> "$rd/ldap/fix-local-uid.sh"
    ONBOARD_ROOT="$rd" run bash "$rd/onboard/onboard.sh" here --config "$T/onboard.conf" --name node-01 --class cluster \
        --one-session --session-id stoptest --bind-pw-file "$T/bind" --from uid --until folders "$@"
    rm -rf "$rd"
    echo "$output"
    [ "$status" -eq 6 ]
    [ "$(cat /var/log/onboard/stoptest.rc)" = 6 ]
    rm -f /var/log/onboard/stoptest.{rc,log}
}

@test "onboard here:步驟中收到 stop，做完這一步才停，回傳 6" {
    stop_after_uid --skip ldapca
    [ "$(steps)" = $'unit-start\nldap/fix-local-uid.sh' ]
    [[ "$output" == *"收到停止要求，從 ldap 接著做（--from ldap）"* ]]
}

@test "onboard here:設定個人帳號時 uid 之後收到 stop 仍做完 sessionkey" {
    personal
    stop_after_uid --session-pubkey "$T/personal.pub"
    [ "$(steps)" = $'unit-start\nldap/fix-local-uid.sh\nldap/install-sssd-ldap.sh\nldap/install-home-perms.sh\nonboard/session-key.sh' ]
    [[ "$output" == *"收到停止要求，從 language 接著做（--from language）"* ]]
}

prepare_monitor() {
    bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host "$1" --class cluster --name "$1" --from monitor --until monitor
}

@test "onboard:兩台同時準備映像檔，從 pull 到還原 tag 都不重疊" {
    stage_monitor
    export XDG_RUNTIME_DIR="$T"
    stub ssh 'case "${!#}" in
        *uname*) echo "x86_64 none" ;;
        *mktemp*) echo /tmp/onboard.rd ;;
        *) cat >/dev/null ;;
    esac'
    stub docker '
    if [[ "$1" != image ]] && flock -n "$T/nas_setup-images-$UID.lock" true; then
        touch "$T/unlocked"
        exit 1
    fi
    case "$1" in
        image) [ -d "$T/pulling" ] && echo sha256:new || echo sha256:old ;;
        pull) mkdir "$T/pulling" || exit 1; sleep 0.5 ;;
        tag) if [ "$2" = sha256:old ]; then rmdir "$T/pulling"; fi ;;
        save) cp "$T/image.tar" "$3" ;;
    esac'
    prepare_monitor node-01 > "$T/first" 2>&1 &
    first=$!
    prepare_monitor node-02 > "$T/second" 2>&1 &
    second=$!
    rc=0
    wait "$first" || rc=$?
    wait "$second" || rc=$?
    [ "$rc" -eq 0 ]
    [ -f "$T/nas_setup-images-$UID.lock" ]
    [ ! -e "$T/unlocked" ]
    [ ! -d "$T/pulling" ]
    [ "$(calls | awk '/^docker pull / {print "pull"} /^docker tag sha256:old / {print "restore"}')" = $'pull\nrestore\npull\nrestore' ]
}

@test "onboard:映像檔鎖是符號連結時不執行 pull" {
    stage_monitor
    stub_monitor_ssh "x86_64 none"
    export XDG_RUNTIME_DIR="$T"
    touch "$T/other"
    ln -s "$T/other" "$T/nas_setup-images-$UID.lock"
    run prepare_monitor node-01
    [ "$status" -ne 0 ]
    [[ "$(calls)" != *"docker pull"* ]]
}

@test "onboard here:類別 ALLOW 含設備群組時停下" {
    printf 'DEVICE_GROUP=example-group\n' >> "$T/onboard.conf"
    sed -i '/^CLASS_cluster_ALLOW=/s/$/,example-group/' "$T/onboard.conf"
    run h --class cluster
    [ "$status" -ne 0 ]
    [[ "$output" == *"CLASS_cluster_ALLOW"*"設備群組"*"example-group"* ]]
    [ -z "$(steps)" ]
}

@test "onboard here:類別 SUDO 含大小寫不同的設備群組時停下" {
    printf 'DEVICE_GROUP=example-group\n' >> "$T/onboard.conf"
    sed -i '/^CLASS_cluster_SUDO=/s/$/,EXAMPLE-GROUP/' "$T/onboard.conf"
    run h --class cluster
    [ "$status" -ne 0 ]
    [[ "$output" == *"CLASS_cluster_SUDO"*"設備群組"* ]]
    [ -z "$(steps)" ]
}

@test "onboard here:把設定檔的設備群組交給 verify" {
    printf 'DEVICE_GROUP=example-group\n' >> "$T/onboard.conf"
    run h --class cluster --from verify
    [ "$status" -eq 0 ]
    grep -Eq '^onboard/verify\.sh .*--device-group example-group( |$)' "$T/log/steps"
}
