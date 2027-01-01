#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"; export T
    mkdir -p "$T/r/ldap" "$T/r/syslog" "$T/r/monitor/client"
    cp /repo/ldap/install-all.sh "$T/r/ldap/"
    cp -r /repo/multi-host "$T/r/"
    export MH_LOG_DIR="$T/log"
    for s in ldap/install-sssd-ldap ldap/fix-local-uid ldap/install-nas-folders syslog/install-syslog \
             monitor/client/install-node-exporter ldap/install-docker-access; do
        cat > "$T/r/$s.sh" <<'SH'
#!/bin/bash
echo "STEP $(basename "$0" .sh) $*"
echo "KEYS $(ls "$INSTALL_ALL_SECRETS" | tr '\n' ' ')"
SH
    done
}
teardown() { rm -rf "$T"; }

all() {
    printf 'a\nb\nc\nd\ne\n' | bash "$T/r/ldap/install-all.sh" --scan-user reader --nas 192.0.2.10 --domain example.com \
        --host "$1" --ldap-admin alice --allow-groups g --sudo-groups g -y --password-stdin
}

@test "--host 逗號後有空白時,密碼檔名稱和機器位址一致" {
    run all "admin@192.0.2.21, 192.0.2.22 ,node3"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"KEYS bind host-192.0.2.21 host-192.0.2.22 host-node3 "* ]]
    [[ "$output" == *"STEP fix-local-uid --host alice@192.0.2.21,alice@192.0.2.22,alice@node3"* ]]
}

@test "--host 只有空白的項目略過" {
    run all "admin@192.0.2.21, "
    [ "$status" -eq 0 ]
    [[ "$output" == *"STEP install-sssd-ldap"*"--host admin@192.0.2.21 "* ]]
}

@test "--host 項目中間有空白時停止,不會黏成另一個位址" {
    run all "admin@192.0.2.2 1,node3"
    [ "$status" -ne 0 ]
    [[ "$output" != *"192.0.2.21"* ]]
    [[ "$output" != *"STEP"* ]]
}

@test "--host 含換行時停止" {
    run all $'admin@192.0.2.2\n1,node3'
    [ "$status" -ne 0 ]
    [[ "$output" != *"STEP"* ]]
}

@test "說明與提示用中性的空行沿用描述" {
    run bash /repo/ldap/install-all.sh --help
    [[ "$output" == *"第二台起空行 = 沿用前一個輸入"* ]]
    [[ "$output" != *"跟上一台"* ]]
    run grep -c "跟上一台" /repo/ldap/install-all.sh /repo/README.md
    [ "$status" -eq 1 ]
}

interactive_host() {
    python3 - "$1" "$T/r/ldap/install-all.sh" <<'PY'
import os, subprocess, sys, termios
master, slave = os.openpty()
attr = termios.tcgetattr(slave)
attr[0] &= ~termios.ICRNL
termios.tcsetattr(slave, termios.TCSANOW, attr)
os.write(master, (sys.argv[1] + "\nn\nn\n").encode())
cmd = ["bash", sys.argv[2], "--scan-user", "reader", "--nas", "192.0.2.10", "--domain", "example.com",
       "--ldap-admin", "alice", "--allow-groups", "g", "--sudo-groups", "g"]
sys.exit(subprocess.run(cmd, stdin=slave, timeout=5).returncode)
PY
}

@test "互動輸入的機器名稱中間有空白時停止" {
    run interactive_host "admin@node 1"
    [ "$status" -ne 0 ]
    [[ "$output" == *錯誤*空白* ]]
    [[ "$output" != *摘要* ]]
}

@test "互動輸入的機器名稱含 CR 時停止" {
    run interactive_host $'admin@node1\r'
    [ "$status" -ne 0 ]
    [[ "$output" == *錯誤* ]]
    [[ "$output" != *摘要* ]]
}

@test "--host 含 CR 時停止" {
    run all $'admin@node1\r'
    [ "$status" -ne 0 ]
    [[ "$output" != *STEP* ]]
}

configure_hosts() {
    export TEST_HOSTS="$1"
    sed -i 's/^CFG_HOSTS=.*/CFG_HOSTS="$TEST_HOSTS"/' "$T/r/ldap/install-all.sh"
}

@test "CFG_HOSTS 含 CR 時停止" {
    configure_hosts $'admin@node1\r'
    run bash "$T/r/ldap/install-all.sh" --scan-user reader --nas 192.0.2.10 --domain example.com \
        --ldap-admin alice --allow-groups g --sudo-groups g -y --password-stdin <<< $'a\nb\nc'
    [ "$status" -ne 0 ]
    [[ "$output" != *STEP* ]]
}

@test "已給 --host 時忽略含換行的 CFG_HOSTS" {
    configure_hosts $'admin@bad\nhost'
    run all admin@node1
    [ "$status" -eq 0 ]
    [[ "$output" == *"STEP install-sssd-ldap"*"--host admin@node1 "* ]]
    [[ "$output" != *bad* ]]
}
