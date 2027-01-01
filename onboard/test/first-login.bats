#!/usr/bin/env bats

load helper

PORT=22722

setup() {
    common_setup
    R="$T/repo"; export ONBOARD_ROOT="$R"
    mkdir -p "$R/onboard" "$R/ldap" "$R/desktop" "$R/syslog" "$R/monitor/client" "$R/tools"
    cp /repo/onboard/onboard.sh "$R/onboard/"
    cp /repo/tools/images-common.sh "$R/tools/"
    printf '#!/bin/bash\necho "hostname.sh $* uid=$(id -u)" >> %s/log/steps\n' "$T" > "$R/onboard/hostname.sh"
    ssh-keygen -q -t ed25519 -N '' -f "$T/key"
    cat > "$T/onboard.conf" <<CONF
NAS=192.0.2.10
LDAP_DOMAIN=example.org
SUBNET=127.0.0.0/8
ADMIN_USER=opsadmin
ADMIN_PUBKEY=$T/key.pub
CLASS_cluster_ALLOW=grp-a
CLASS_cluster_SUDO=grp-a
CONF
    useradd -m -s /bin/bash -G sudo installer
    printf 'installer:Inst-pw-1x\n' | chpasswd
    printf 'Inst-pw-1x\n' > "$T/lpw"; chmod 600 "$T/lpw"
    : > "$T/kh"
    printf 'Port %s\nListenAddress 127.0.0.1\nHostKey /etc/ssh/ssh_host_ed25519_key\nPidFile %s/sshd.pid\nUsePAM no\nPasswordAuthentication yes\nKbdInteractiveAuthentication no\n' "$PORT" "$T" > "$T/sshd_config"
    /usr/sbin/sshd -f "$T/sshd_config"
    for _ in $(seq 1 20); do [ -s "$T/sshd.pid" ] && break; sleep 0.1; done
    mkdir -p /root/.ssh
    if [ -e /root/.ssh/config ]; then cp -a /root/.ssh/config "$T/root-ssh-config"; fi
    cat > /root/.ssh/config <<CONF
Host node-01
    HostName 127.0.0.1
    Port $PORT
    HostKeyAlias ip.lab.node-01
    UserKnownHostsFile $T/kh
Match originalhost node-01 user *,!opsadmin
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    PubkeyAuthentication no
CONF
    FP="$(ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub | awk '{print $2}')"
    printf '#!/bin/bash\n[ "$1" = list-units ]\n' > /usr/local/bin/systemctl; chmod +x /usr/local/bin/systemctl
    setup_done
}
teardown() {
    setup_ok || return 0
    rm -f /usr/local/bin/systemctl
    [ -f "$T/sshd.pid" ] && kill "$(cat "$T/sshd.pid")" 2>/dev/null || true
    rm -f /etc/sudoers.d/90-test
    pkill -KILL -u installer 2>/dev/null || true
    userdel -r installer 2>/dev/null || true
    if [ -e "$T/root-ssh-config" ]; then cp -a "$T/root-ssh-config" /root/.ssh/config; else rm -f /root/.ssh/config; fi
    common_teardown
}
first() { bash /repo/onboard/onboard.sh --config "$T/onboard.conf" --host node-01 --class cluster --name node-01 --login installer --until hostname "$@" < /dev/null; }

@test "first-login:ssh 設定關掉一般帳號的密碼登入時,用密碼檔登入安裝帳號、sudo 不用問,主機金鑰比對後寫進 known_hosts" {
    run first --login-pw-file "$T/lpw" --hostkey-fp "$FP"
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^hostname.sh here --name node-01 uid=0$' "$T/log/steps"
    grep -q '^ip.lab.node-01 ssh-ed25519 ' "$T/kh"
    [[ "$output" != *"Inst-pw-1x"* ]]
    [ -z "$(find /tmp -maxdepth 2 -path '/tmp/onboard.*' -name '*.pw' 2>/dev/null)" ]
}

@test "first-login:主機金鑰指紋不符時不登入,不寫 known_hosts" {
    run first --login-pw-file "$T/lpw" --hostkey-fp SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
    echo "$output"
    [ "$status" -ne 0 ]
    [ ! -e "$T/log/steps" ]
    [ ! -s "$T/kh" ]
}

@test "first-login:密碼錯時只試一次就停" {
    printf 'wrong-pw\n' > "$T/bad"; chmod 600 "$T/bad"
    run timeout 60 bash -c 'bash /repo/onboard/onboard.sh --config "$1/onboard.conf" --host node-01 --class cluster --name node-01 --login installer --until hostname --login-pw-file "$1/bad" --hostkey-fp "$2" < /dev/null' _ "$T" "$FP"
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$status" -ne 124 ]
    [ ! -e "$T/log/steps" ]
}

@test "first-login:known_hosts 已經有同一台的其他金鑰時,只接受 --hostkey-fp 指定的那把" {
    ssh-keygen -q -t ed25519 -N '' -f "$T/other"
    OFP="$(ssh-keygen -lf "$T/other.pub" | awk '{print $2}')"
    printf 'ip.lab.node-01 %s\nip.lab.node-01 %s\n' "$(cut -d' ' -f1,2 "$T/other.pub")" "$(cut -d' ' -f1,2 /etc/ssh/ssh_host_ed25519_key.pub)" > "$T/kh"
    run first --login-pw-file "$T/lpw" --hostkey-fp "$OFP"
    echo "$output"
    [ "$status" -ne 0 ]
    [ ! -e "$T/log/steps" ]
}

@test "first-login:--admin-pw-file 上傳到主機後 admin 那一步讀得到,用完就刪" {
    printf '#!/bin/bash\nwhile [ $# -gt 0 ]; do [ "$1" = --password-file ] && echo "admin-account.sh pw=$(head -n1 "$2")" >> %s/log/steps; shift; done\n' "$T" > "$R/onboard/admin-account.sh"
    printf 'Adm-pw-2y\n' > "$T/apw"; chmod 600 "$T/apw"
    run first --login-pw-file "$T/lpw" --hostkey-fp "$FP" --admin-pw-file "$T/apw" --until admin
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'admin-account.sh pw=Adm-pw-2y' "$T/log/steps"
    [ -z "$(find /tmp -maxdepth 2 -path '/tmp/onboard.*' -name '*.pw' 2>/dev/null)" ]
}

@test "first-login:sudo 不用密碼(NOPASSWD)時,後面的管理帳號密碼照樣交給 admin 那一步" {
    printf 'installer ALL=(ALL:ALL) NOPASSWD: ALL\n' > /etc/sudoers.d/90-test; chmod 440 /etc/sudoers.d/90-test
    printf '#!/bin/bash\nwhile [ $# -gt 0 ]; do [ "$1" = --password-file ] && echo "admin-account.sh pw=$(head -n1 "$2")" >> %s/log/steps; shift; done\n' "$T" > "$R/onboard/admin-account.sh"
    printf 'Adm-pw-3z\n' > "$T/apw"; chmod 600 "$T/apw"
    run first --login-pw-file "$T/lpw" --hostkey-fp "$FP" --admin-pw-file "$T/apw" --until admin
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'admin-account.sh pw=Adm-pw-3z' "$T/log/steps"
}

nas_setup() {
    printf 'NAS_SSH=vault\nADMIN_PW_NAS=/private/admin\n' >> "$T/onboard.conf"
    stub ssh '
if [[ "$*" == *"vault openssl passwd -6 -stdin < /private/admin" ]]; then
    if [ -f "$T/bad" ]; then echo invalid-secret; exit 0; fi
    printf "example-%s\n" secret | openssl passwd -6 -salt test -stdin
    exit
fi
exec /usr/bin/ssh "$@"'
}

@test "first-login:NAS 雜湊錯誤時不執行步驟也不印內容" {
    nas_setup
    touch "$T/bad"
    run first --login-pw-file "$T/lpw" --hostkey-fp "$FP" --until admin
    [ "$status" -ne 0 ]
    [[ "$(calls)" == *"vault openssl passwd"* && "$(calls)" != *"--secrets-stdin"* ]]
    [ ! -e "$T/log/steps" ]
    [[ "$output" != *invalid-secret* ]]
}

@test "first-login:NAS 密碼與雜湊不進命令列、環境、輸出或目標暫存檔" {
    nas_setup
    cat > "$R/onboard/admin-account.sh" <<'SH'
[[ "$*" == *--password-hash-stdin* ]] || exit 1
IFS= read -r received || exit 1
plain=example-""secret
[ "$received" = "$(printf '%s\n' "$plain" | openssl passwd -6 -salt test -stdin)" ] || exit 1
for secret in "$plain" "$received"; do
    if grep -aFqf <(printf '%s\n' "$secret") /proc/[0-9]*/{cmdline,environ} 2>/dev/null; then exit 1; fi
    if grep -rFqf <(printf '%s\n' "$secret") /run/onboard-secrets.* /tmp/onboard.*; then exit 1; fi
done
exit 0
SH
    run first --login-pw-file "$T/lpw" --hostkey-fp "$FP" --until admin
    [ "$status" -eq 0 ]
    hash="$(printf 'example-secret\n' | openssl passwd -6 -salt test -stdin)"
    [[ "$output$(calls)" != *"$hash"* && "$output$(calls)" != *example-secret* ]]
}

@test "first-login:本機管理密碼檔優先，不向 NAS 取雜湊" {
    nas_setup
    echo '[[ "$*" == *--password-file* ]]' > "$R/onboard/admin-account.sh"
    run first --login-pw-file "$T/lpw" --admin-pw-file "$T/lpw" --hostkey-fp "$FP" --until admin
    [ "$status" -eq 0 ]
    [[ "$(calls)" != *"vault openssl"* ]]
}
