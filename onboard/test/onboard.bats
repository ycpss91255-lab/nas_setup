#!/usr/bin/env bats

load helper

setup() {
    common_setup
    R="$T/repo"; export ONBOARD_ROOT="$R"
    for f in onboard/hostname.sh onboard/admin-account.sh onboard/remove-tailscale.sh onboard/time-sync.sh \
             onboard/verify.sh ldap/fix-local-uid.sh ldap/install-ldap-ca.sh ldap/install-sssd-ldap.sh ldap/install-home-perms.sh ldap/install-nas-folders.sh monitor/client/install-gpu-exporter.sh \
             ldap/install-docker-access.sh ldap/install-rootless-docker.sh syslog/install-syslog.sh monitor/client/install-node-exporter.sh; do
        mkdir -p "$R/$(dirname "$f")"
        printf '#!/bin/bash\necho "%s $* secrets=${INSTALL_ALL_SECRETS:+$(cat "$INSTALL_ALL_SECRETS/bind")}" >> %s/log/steps\n' "$f" "$T" > "$R/$f"
    done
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
    [ "$(steps | tr '\n' ' ')" = "onboard/hostname.sh onboard/admin-account.sh onboard/remove-tailscale.sh onboard/time-sync.sh ldap/fix-local-uid.sh ldap/install-sssd-ldap.sh ldap/install-home-perms.sh ldap/install-nas-folders.sh ldap/install-rootless-docker.sh ldap/install-docker-access.sh syslog/install-syslog.sh onboard/verify.sh " ]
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
    grep -q '^ldap/install-rootless-docker.sh here' "$T/log/steps"
    grep '^onboard/verify.sh' "$T/log/steps" | grep -q -- '--docker remove .*--rootless yes'
    grep -q '^syslog/install-syslog.sh here --nas 192.0.2.10 --timezone Asia/Taipei --yes' "$T/log/steps"
}

@test "onboard:--help 的步驟清單和實際步驟一致" {
    run bash /repo/onboard/onboard.sh --help
    grep -q '^步驟:.* ldap homes folders ' <<< "$output"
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
    run h --class cluster --from ldap --skip syslog,docker,rootless
    [ "$status" -eq 0 ]
    [ "$(steps | tr '\n' ' ')" = "ldap/install-sssd-ldap.sh ldap/install-home-perms.sh ldap/install-nas-folders.sh onboard/verify.sh " ]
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
    for c in cluster gpu jetson jump; do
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

@test "onboard:範例設定的 jump 類別讓管理者與一般使用者登入,只有管理者有 sudo" {
    run bash /repo/onboard/onboard.sh here --config /repo/onboard/onboard.conf.example --class jump --name node-01 --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    grep 'install-sssd-ldap.sh install' <<< "$output" | grep -q -- '--allow-groups group-admins,group-users --sudo-groups group-admins '
    grep 'onboard/verify.sh' <<< "$output" | grep -q -- '--sudo-groups group-admins --allow-groups group-admins,group-users '
}

@test "onboard here:--skip 給多次時合併" {
    run h --class cluster --skip syslog --skip docker --skip rootless --from folders
    [ "$status" -eq 0 ]
    [ "$(steps | tr '\n' ' ')" = "ldap/install-nas-folders.sh onboard/verify.sh " ]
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
    [ "$(steps | tr '\n' ' ')" = "onboard/hostname.sh onboard/admin-account.sh onboard/remove-tailscale.sh onboard/time-sync.sh ldap/install-sssd-ldap.sh ldap/fix-local-uid.sh ldap/install-home-perms.sh ldap/install-nas-folders.sh ldap/install-rootless-docker.sh ldap/install-docker-access.sh syslog/install-syslog.sh onboard/verify.sh " ]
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
