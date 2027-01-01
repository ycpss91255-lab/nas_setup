#!/usr/bin/env bats

load helper

setup() {
    common_setup
    R="$T/repo"; export ONBOARD_ROOT="$R"
    mkdir -p "$R/desktop"
    printf '[ "$1" = check ] && exit 2\nexit 1\n' > "$R/desktop/install-desktop-fixes.sh"
    for f in onboard/hostname.sh onboard/admin-account.sh onboard/remove-tailscale.sh onboard/time-sync.sh onboard/apt-hold.sh onboard/language.sh \
             onboard/verify.sh ldap/fix-local-uid.sh ldap/install-sssd-ldap.sh ldap/install-home-perms.sh ldap/install-nas-folders.sh \
             onboard/docker-engine.sh onboard/docker-gc.sh ldap/install-docker-access.sh ldap/install-rootless-docker.sh syslog/install-syslog.sh onboard/host-audit.sh onboard/server-mode.sh onboard/host-noise.sh onboard/sshd-log.sh onboard/mdns.sh onboard/reboot.sh ldap/nas-nfs-access.sh; do
        mkdir -p "$R/$(dirname "$f")"
        printf '#!/bin/bash\necho "%s $*" >> %s/log/steps\n' "$f" "$T" > "$R/$f"
    done
    mkdir -p "$R/tools"; cp /repo/tools/images-common.sh "$R/tools/"
    mkdir -p "$R/monitor/client"
    ssh-keygen -q -t ed25519 -N '' -f "$T/key"
    cat > "$T/onboard.conf" <<CONF
NAS=192.0.2.10
LDAP_DOMAIN=example.org
SCAN_USER=reader
SUBNET=192.0.2.0/24
ADMIN_USER=opsadmin
ADMIN_PUBKEY=$T/key.pub
PERSONAL=homes:nas-home
SHARED=lab-share:nas-lab-share
SKIP=monitor
NAS_NFS_ADMIN=nasadmin
CLASS_cluster_ALLOW=grp-a
CLASS_cluster_SUDO=grp-a
CLASS_bare_ALLOW=grp-a
CLASS_bare_SUDO=grp-a
CLASS_bare_PERSONAL=none
CLASS_bare_SHARED=none
CONF
    IP=192.0.2.25
    stub ssh 'for a; do case "$a" in *SSH_CONNECTION*) echo "$IP" ;; *mktemp*) echo /tmp/onboard.rd ;; *"onboard/onboard.sh here"*) echo "REMOTE $a" >> '"$T"'/log/steps ;; esac; done; [ -t 0 ] || cat >/dev/null'
    export IP
}
teardown() { common_teardown; }

no() { if "$@"; then return 1; fi; }
ob() { bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host node-01.lab --class "${CLS:-cluster}" --name node-01 --skip verify,reboot "$@"; }
order() { cut -d' ' -f1 "$T/log/steps" 2>/dev/null | tr '\n' ' '; }

@test "onboard nfs:遠端模式在執行目標機器的步驟前,用這台電腦把目標 IP 加進 NAS 的 NFS 允許名單" {
    run ob
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(order)" = "ldap/nas-nfs-access.sh REMOTE " ]
    grep -q '^ldap/nas-nfs-access.sh add --nas 192.0.2.10 --ip 192.0.2.25 --share homes,lab-share --user nasadmin --yes' "$T/log/steps"
}

@test "onboard nfs:只加類別要掛的資料夾" {
    printf 'CLASS_solo_ALLOW=grp-a\nCLASS_solo_SUDO=grp-a\nCLASS_solo_SHARED=none\n' >> "$T/onboard.conf"
    CLS=solo run ob
    echo "$output"
    [ "$status" -eq 0 ]
    grep '^ldap/nas-nfs-access.sh' "$T/log/steps" | grep -q -- '--share homes --user'
}

@test "onboard nfs:IP 不在 SUBNET 時提示改用實驗室網段連線或手動執行" {
    IP=100.100.1.2 run ob --skip tailscale
    [ "$status" -ne 0 ]
    [[ "$output" == *"實驗室網段"* ]]
    [[ "$output" == *"nas-nfs-access.sh add"* ]]
}

@test "onboard nfs:分兩段登入時只在做 folders 的那一段之前加一次" {
    run ob --login installer
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(order)" = "REMOTE ldap/nas-nfs-access.sh REMOTE " ]
    [ "$(grep -c '^ldap/nas-nfs-access.sh' "$T/log/steps")" -eq 1 ]
}

@test "onboard nfs:--nas-pw-file 傳給 --password-file" {
    printf 'pw\n' > "$T/naspw"; chmod 600 "$T/naspw"
    run ob --nas-pw-file "$T/naspw"
    echo "$output"
    [ "$status" -eq 0 ]
    grep '^ldap/nas-nfs-access.sh' "$T/log/steps" | grep -q -- "--password-file $T/naspw"
}

@test "onboard nfs:--nas-pw-file 在 repo 裡時停止,不會被打包送到目標機器" {
    printf 'pw\n' > "$R/onboard/naspw"; chmod 600 "$R/onboard/naspw"
    run ob --nas-pw-file "$R/onboard/naspw"
    echo "$output"
    [ "$status" -ne 0 ]
    no grep -q 'REMOTE\|nas-nfs-access' "$T/log/steps"
}

@test "onboard nfs:SHARED 逗號後有空白時也能取出資料夾名稱" {
    sed -i 's/^SHARED=.*/SHARED=lab-share:nas-lab-share, public-share:nas-public-share/' "$T/onboard.conf"
    run ob
    echo "$output"
    [ "$status" -eq 0 ]
    grep '^ldap/nas-nfs-access.sh' "$T/log/steps" | grep -q -- '--share homes,lab-share,public-share --user'
}

@test "onboard nfs:目標機器沒有 tailscale0 時(遠端 ip 指令失敗)照常取得 IP" {
    stub ssh 'for a; do case "$a" in *SSH_CONNECTION*) echo "$IP"; [[ "$a" == *"true" ]] || exit 1 ;; *mktemp*) echo /tmp/onboard.rd ;; *"onboard/onboard.sh here"*) echo "REMOTE $a" >> '"$T"'/log/steps ;; esac; done; [ -t 0 ] || cat >/dev/null'
    run ob
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^ldap/nas-nfs-access.sh add --nas 192.0.2.10 --ip 192.0.2.25' "$T/log/steps"
}

@test "onboard nfs:失敗訊息不說目標機器沒有改動" {
    printf '#!/bin/bash\nexit 3\n' > "$R/ldap/nas-nfs-access.sh"
    run ob --login installer
    [ "$status" -ne 0 ]
    [[ "$output" != *"目標機器還沒有改動"* ]]
    [[ "$output" == *"folders"* ]]
}

@test "onboard nfs:SUBNET 的數字有前導零時照十進位比對" {
    sed -i 's#^SUBNET=.*#SUBNET=192.0.2.024/29#' "$T/onboard.conf"
    run ob
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^ldap/nas-nfs-access.sh add' "$T/log/steps"
}

@test "onboard nfs:--nas-pw-file 權限不是 600 時停止,不連線" {
    printf 'pw\n' > "$T/naspw"; chmod 644 "$T/naspw"
    run ob --nas-pw-file "$T/naspw"
    [ "$status" -ne 0 ]
    [[ "$output" == *"600"* ]]
    no grep -q 'REMOTE\|nas-nfs-access' "$T/log/steps" 2>/dev/null
}

@test "onboard nfs:跳過 folders 或沒做到 folders 時不改 NAS" {
    run ob --skip folders
    [ "$status" -eq 0 ]
    no grep -q '^ldap/nas-nfs-access.sh' "$T/log/steps"
    rm -f "$T/log/steps"
    run ob --until ldap
    [ "$status" -eq 0 ]
    no grep -q '^ldap/nas-nfs-access.sh' "$T/log/steps"
}

@test "onboard nfs:類別不掛 NAS 資料夾時不改 NAS" {
    CLS=bare run ob
    echo "$output"
    [ "$status" -eq 0 ]
    no grep -q '^ldap/nas-nfs-access.sh' "$T/log/steps"
}

@test "onboard nfs:設定檔沒有 NAS_NFS_ADMIN 時不改 NAS,提示手動執行的指令" {
    sed -i '/^NAS_NFS_ADMIN=/d' "$T/onboard.conf"
    run ob
    echo "$output"
    [ "$status" -eq 0 ]
    no grep -q '^ldap/nas-nfs-access.sh' "$T/log/steps"
    [[ "$output" == *"nas-nfs-access.sh add"*"192.0.2.25"* ]]
}

@test "onboard nfs:目標 IP 不在 SUBNET 時停止,不執行目標機器的步驟" {
    IP=198.51.100.7 run ob
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"SUBNET"* ]]
    no grep -q 'REMOTE\|nas-nfs-access' "$T/log/steps"
}

@test "onboard nfs:NFS 允許名單失敗時停止,不執行目標機器的步驟" {
    printf '#!/bin/bash\nexit 3\n' > "$R/ldap/nas-nfs-access.sh"
    run ob
    echo "$output"
    [ "$status" -ne 0 ]
    no grep -q 'REMOTE' "$T/log/steps"
}

@test "onboard nfs:here 模式不改 NAS" {
    stub systemctl '[ "$1" = list-units ]'
    run bash /repo/onboard/onboard.sh here --config "$T/onboard.conf" --class cluster --name node-01 --skip verify
    echo "$output"
    [ "$status" -eq 0 ]
    no grep -q '^ldap/nas-nfs-access.sh' "$T/log/steps"
}

@test "onboard nfs:設定檔有 NAS_SSH 時傳給 nas-nfs-access 改根目錄 ACL 用" {
    printf 'NAS_SSH=nas-admin\n' >> "$T/onboard.conf"
    run ob
    echo "$output"
    [ "$status" -eq 0 ]
    grep '^ldap/nas-nfs-access.sh' "$T/log/steps" | grep -q -- '--ssh nas-admin'
}

@test "onboard nfs:安裝帳號的密碼檔只給目標機器的 ssh,不交給 NAS 那一步" {
    printf '#!/bin/bash\necho "ldap/nas-nfs-access.sh $* askpass=${SSH_ASKPASS:-none} pw=${ONBOARD_SSH_PW:-none}" >> %s/log/steps\n' "$T" > "$R/ldap/nas-nfs-access.sh"
    printf 'pw-x\n' > "$T/lpw"; cp "$T/lpw" "$T/bpw"; chmod 600 "$T/lpw" "$T/bpw"
    run ob --login installer --login-pw-file "$T/lpw" --bind-pw-file "$T/bpw" --from uid
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^ldap/nas-nfs-access.sh add .*askpass=none pw=none$' "$T/log/steps"
}
