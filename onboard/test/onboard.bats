#!/usr/bin/env bats

load helper

setup() {
    common_setup
    R="$T/repo"; export ONBOARD_ROOT="$R"
    for f in desktop/install-desktop-fixes.sh onboard/hostname.sh onboard/admin-account.sh onboard/remove-tailscale.sh onboard/time-sync.sh onboard/apt-hold.sh onboard/language.sh \
             onboard/verify.sh onboard/field-account.sh ldap/fix-local-uid.sh ldap/install-ldap-ca.sh ldap/install-sssd-ldap.sh ldap/install-home-perms.sh onboard/language.sh ldap/install-nas-folders.sh monitor/client/install-gpu-exporter.sh \
             onboard/docker-engine.sh onboard/docker-gc.sh ldap/install-docker-access.sh ldap/install-rootless-docker.sh syslog/install-syslog.sh onboard/host-audit.sh onboard/host-noise.sh onboard/sshd-log.sh onboard/mdns.sh monitor/client/install-node-exporter.sh; do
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

@test "onboard here:依序執行每一步" {
    run h --class cluster
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(steps | tr '\n' ' ')" = "onboard/hostname.sh onboard/admin-account.sh onboard/remove-tailscale.sh onboard/time-sync.sh onboard/apt-hold.sh ldap/fix-local-uid.sh ldap/install-sssd-ldap.sh ldap/install-home-perms.sh onboard/language.sh ldap/install-nas-folders.sh onboard/docker-engine.sh ldap/install-rootless-docker.sh ldap/install-docker-access.sh onboard/docker-gc.sh syslog/install-syslog.sh onboard/host-audit.sh onboard/host-noise.sh onboard/sshd-log.sh onboard/mdns.sh onboard/verify.sh " ]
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
    grep -q '^步驟:.* timesync apthold uid ldapca ldap desktop homes language folders engine ' <<< "$output"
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
    [ "$(steps | tr '\n' ' ')" = "ldap/install-sssd-ldap.sh ldap/install-home-perms.sh onboard/language.sh ldap/install-nas-folders.sh onboard/host-audit.sh onboard/host-noise.sh onboard/sshd-log.sh onboard/mdns.sh onboard/verify.sh " ]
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

@test "onboard:onboard.conf.example 每個類別都讀得進來" {
    for c in cluster gpu jetson field jump dgx; do
        run bash /repo/onboard/onboard.sh here --config /repo/onboard/onboard.conf.example --class "$c" --name node-01 --dry-run --field-admin fieldop --field-pubkey "$T/key.pub"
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
    [ "$(steps | tr '\n' ' ')" = "monitor/client/install-node-exporter.sh monitor/client/install-gpu-exporter.sh onboard/verify.sh " ]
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
        "tar -xf"*) cat > "$T/sent.tar"; tar -tf "$T/sent.tar" > "$T/tarlist"; exit $? ;;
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
    [ "$(steps | tr '\n' ' ')" = "ldap/install-nas-folders.sh onboard/host-audit.sh onboard/host-noise.sh onboard/sshd-log.sh onboard/mdns.sh onboard/verify.sh " ]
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
    [ "$(steps | tr '\n' ' ')" = "onboard/hostname.sh onboard/admin-account.sh onboard/remove-tailscale.sh onboard/time-sync.sh onboard/apt-hold.sh ldap/install-sssd-ldap.sh ldap/fix-local-uid.sh ldap/install-home-perms.sh onboard/language.sh ldap/install-nas-folders.sh onboard/docker-engine.sh ldap/install-rootless-docker.sh ldap/install-docker-access.sh onboard/docker-gc.sh syslog/install-syslog.sh onboard/host-audit.sh onboard/host-noise.sh onboard/sshd-log.sh onboard/mdns.sh onboard/verify.sh " ]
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

@test "onboard:--one-session 執行中管理端終端機被關掉、服務還在跑或查不到狀態時,不刪腳本目錄,只刪密碼檔" {
    export HANGUP=1
    for st in active activating ""; do
        : > "$T/log/calls"
        stub_early_systemd_exit "$st"
        run one_remote --session-id t592 --login installer
        echo "$output"
        [ "$status" -eq 129 ]
        calls | grep -qF 'sudo bash /tmp/onboard.rd/'
        calls | grep -qF 'rm -f /tmp/onboard.rd/bind'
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
    [ "$(steps | tr '\n' ' ')" = "onboard/hostname.sh onboard/admin-account.sh unit-start onboard/remove-tailscale.sh onboard/time-sync.sh onboard/apt-hold.sh ldap/fix-local-uid.sh ldap/install-sssd-ldap.sh ldap/install-home-perms.sh onboard/language.sh renew ldap/install-nas-folders.sh onboard/docker-engine.sh ldap/install-rootless-docker.sh ldap/install-docker-access.sh onboard/docker-gc.sh syslog/install-syslog.sh onboard/host-audit.sh onboard/host-noise.sh onboard/sshd-log.sh onboard/mdns.sh onboard/verify.sh " ]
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
    stub systemctl 'case "$*" in "show -p ActiveState --value "*) echo inactive; exit 0 ;; *systemd-networkd*) exit 0 ;; esac; exit 1'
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
    before="$(ls -d /tmp/tmp.* 2>/dev/null | wc -l)"
    run one_here --session-id t24 --bind-pw-file "$T/bind"
    echo "$output"
    rm -f /var/log/onboard/t24.*
    [ "$status" -ne 0 ]
    [ "$(ls -d /tmp/tmp.* 2>/dev/null | wc -l)" -eq "$before" ]
}

@test "onboard here:--one-session 的 systemd-run 提早結束、但 unit 還在跑或查不到狀態時,不刪密碼暫存目錄" {
    one_host_stubs
    stub systemd-run 'exit 1'
    for st in activating ""; do
        stub systemctl "case \"\$*\" in *NetworkManager*) exit 0 ;; \"show -p ActiveState --value onboard-t25\") [ -f \"\$T/launched\" ] || { echo inactive; touch \"\$T/launched\"; exit 0; }; echo '$st'; [ -n '$st' ] || exit 1 ;; esac; exit 1"
        rm -f "$T/launched"
        before="$(ls -d /tmp/tmp.* 2>/dev/null | sort)"
        run one_here --session-id t25 --bind-pw-file "$T/bind"
        echo "$output"
        after="$(ls -d /tmp/tmp.* 2>/dev/null | sort)"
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
        stub systemctl "case \"\$*\" in *NetworkManager*) exit 0 ;; \"show -p ActiveState --value onboard-t32\") [ -f \"\$T/launched\" ] || { echo inactive; touch \"\$T/launched\"; exit 0; }; echo $st; exit 0 ;; esac; exit 1"
        rm -f "$T/launched"
        before="$(ls -d /tmp/tmp.* 2>/dev/null | sort)"
        run one_here --session-id t32 --bind-pw-file "$T/bind"
        echo "$output"
        after="$(ls -d /tmp/tmp.* 2>/dev/null | sort)"
        new="$(comm -13 <(echo "$before") <(echo "$after") | grep . || true)"
        rm -rf $new; rm -f /var/log/onboard/t32.*
        [ "$status" -eq 1 ]
    done
}

@test "onboard here:--one-session 查 unit 狀態的指令失敗時,就算有輸出也不刪密碼暫存目錄" {
    one_host_stubs
    stub systemd-run 'exit 1'
    stub systemctl 'case "$*" in *NetworkManager*) exit 0 ;; "show -p ActiveState --value onboard-t29") [ -f "$T/launched" ] || { echo inactive; touch "$T/launched"; exit 0; }; echo inactive; exit 1 ;; esac; exit 1'
    before="$(ls -d /tmp/tmp.* 2>/dev/null | sort)"
    run one_here --session-id t29 --bind-pw-file "$T/bind"
    echo "$output"
    after="$(ls -d /tmp/tmp.* 2>/dev/null | sort)"
    new="$(comm -13 <(echo "$before") <(echo "$after") | grep . || true)"
    rm -rf $new; rm -f /var/log/onboard/t29.*
    [ "$status" -ne 0 ]
    [ -n "$new" ]
}

@test "onboard here:同一個 session 的 unit 還在跑時一開始就停,不建密碼暫存目錄" {
    one_host_stubs
    stub systemctl 'case "$*" in *NetworkManager*) exit 0 ;; "show -p ActiveState --value onboard-t26") echo active ;; esac; exit 1'
    before="$(ls -d /tmp/tmp.* 2>/dev/null | wc -l)"
    run one_here --session-id t26 --bind-pw-file "$T/bind"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"onboard-t26"* ]]
    ! calls | grep -q '^systemd-run' || return 1
    [ "$(ls -d /tmp/tmp.* 2>/dev/null | wc -l)" -eq "$before" ]
}

@test "onboard here:--in-unit 寫不了結束碼時,密碼暫存目錄還是會清掉" {
    one_host_stubs; touch "$T/renewed"
    w="$(mktemp -d /tmp/tmp.XXXXXXXXXX)"; cp "$T/bind" "$w/bind"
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
    run bash /repo/onboard/onboard.sh here --config /repo/onboard/onboard.conf.example --class field --name node-01 --dry-run --field-admin fieldop --field-pubkey "$T/key.pub"
    echo "$output"
    [ "$status" -eq 0 ]
    grep 'install-sssd-ldap.sh' <<< "$output" | grep -q -- '--offline-days 0'
    grep 'install-sssd-ldap.sh' <<< "$output" | grep -q -- '--allow-groups group-admins,group-gpu,group-jetson '
    grep -q 'install-gpu-exporter.sh' <<< "$output"
    run bash /repo/onboard/onboard.sh here --config /repo/onboard/onboard.conf.example --class jetson --name node-01 --dry-run
    ! grep 'install-sssd-ldap.sh' <<< "$output" | grep -q -- '--offline-days'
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

field_conf() { printf 'FIELD_DEPLOY_USER=shipper\nCLASS_field_ALLOW=grp-a,grp-field\nCLASS_field_SUDO=grp-a\n' >> "$T/onboard.conf"; }
fa=(--field-admin fieldop)

@test "onboard:--field 沿用主機原本的類別群組,離線不過期,並建兩個場域帳號" {
    field_conf
    run h --class cluster --field "${fa[@]}" --field-pubkey "$T/key.pub" --field-deploy-pubkey "$T/key.pub"
    echo "$output"
    [ "$status" -eq 0 ]
    all="$(steps | tr '\n' ' ')"
    [[ "$all" == *"onboard/admin-account.sh onboard/field-account.sh onboard/remove-tailscale.sh "* ]]
    [[ "$all" == *"ldap/install-rootless-docker.sh onboard/field-account.sh ldap/install-docker-access.sh "* ]]
    grep '^ldap/install-sssd-ldap.sh' "$T/log/steps" | grep -q -- '--allow-groups grp-a,grp-b --sudo-groups grp-a '
    grep '^ldap/install-sssd-ldap.sh' "$T/log/steps" | grep -q -- '--offline-days 0'
    grep -qx "onboard/field-account.sh add --role admin --user fieldop --pubkey $T/key.pub secrets=" "$T/log/steps"
    grep -qx "onboard/field-account.sh add --role deploy --user shipper --pubkey $T/key.pub secrets=" "$T/log/steps"
}

@test "onboard:--class field 一樣建兩個場域帳號,部署帳號的公鑰可以不給" {
    field_conf
    run h --class field "${fa[@]}" --field-pubkey "$T/key.pub"
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx "onboard/field-account.sh add --role deploy --user shipper secrets=" "$T/log/steps"
}

@test "onboard:場域主機缺帳號名或公鑰時,改主機前就停下" {
    field_conf
    for a in "--field-admin fieldop" "--field-pubkey $T/key.pub" "" "--field-admin opsadmin --field-pubkey $T/key.pub" \
             "--field-admin shipper --field-pubkey $T/key.pub" "--field-admin fieldop --field-pubkey $T/key.pub --field-deploy-pubkey $T/none"; do
        run h --class cluster --field $a
        [ "$status" -ne 0 ]
        [[ "$output" == *"--field-"* || "$output" == *"FIELD_DEPLOY_USER"* ]]
        [ ! -e "$T/log/steps" ]
    done
    sed -i '/DEPLOY_USER/d' "$T/onboard.conf"
    run h --class field "${fa[@]}" --field-pubkey "$T/key.pub"
    [ "$status" -ne 0 ]
    [[ "$output" == *"FIELD_DEPLOY_USER"* ]]
    [ ! -e "$T/log/steps" ]
}

@test "onboard:部署帳號名稱是 admin 或 wheel 時,改主機前就停下" {
    field_conf
    for u in admin wheel; do
        sed -i "s/^FIELD_DEPLOY_USER=.*/FIELD_DEPLOY_USER=$u/" "$T/onboard.conf"
        run h --class field "${fa[@]}" --field-pubkey "$T/key.pub"
        [ "$status" -ne 0 ]
        [[ "$output" == *"FIELD_DEPLOY_USER"* ]]
        [ ! -e "$T/log/steps" ]
    done
}

@test "onboard:場域主機可以用 --skip 略過兩個場域帳號" {
    field_conf
    run h --class field --skip field-admin,field-deploy --until rootless
    echo "$output"
    [ "$status" -eq 0 ]
    ! steps | grep -q field-account || false
}

@test "onboard:不是場域主機不建場域帳號,給了參數也一樣" {
    field_conf
    run h --class cluster "${fa[@]}" --field-pubkey "$T/key.pub"
    echo "$output"
    [ "$status" -eq 0 ]
    ! steps | grep -q field-account || false
    ! grep '^ldap/install-sssd-ldap.sh' "$T/log/steps" | grep -q -- '--offline-days'
}

@test "onboard here:SHARED_GROUPS 只把這台有掛的共用資料夾傳給 install-nas-folders" {
    sed -i 's/^SHARED=.*/SHARED=lab-share:nas-lab-share,public-share:nas-public-share/' "$T/onboard.conf"
    echo 'SHARED_GROUPS=lab-share:grp-a,lab-share:Grp B,other:grp-x' >> "$T/onboard.conf"
    run h --class cluster
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^ldap/install-nas-folders.sh install .*--shared-group lab-share:grp-a --shared-group lab-share:Grp B --yes' "$T/log/steps"
    ! grep -q 'other:grp-x' "$T/log/steps" || false
}

@test "onboard here:SHARED_GROUPS 格式不對就停下" {
    echo 'SHARED_GROUPS=grp-a' >> "$T/onboard.conf"
    run h --class cluster
    [ "$status" -ne 0 ]
    [[ "$output" == *SHARED_GROUPS* ]]
}

@test "onboard here:主機上原本就掛著的共用資料夾也套用 SHARED_GROUPS" {
    sed -i 's/^SHARED=.*/SHARED=public-share:nas-public-share/' "$T/onboard.conf"
    echo 'SHARED_GROUPS=lab-share:grp-a' >> "$T/onboard.conf"
    printf 'personal homes nas-home\nshared lab-share nas-lab-share\n' > /etc/nas-folders.conf
    run h --class cluster --from folders --until folders
    rm -f /etc/nas-folders.conf
    [ "$status" -eq 0 ]
    grep -q '^ldap/install-nas-folders.sh install .*--shared-group lab-share:grp-a' "$T/log/steps"
}
