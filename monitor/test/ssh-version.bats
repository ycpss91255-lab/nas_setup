#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"; export S
    export PATH="$S:$PATH"
    cat > "$S/ssh" <<'F'
#!/bin/bash
case "$1" in
    -V) echo "OpenSSH_${VER}p1 Ubuntu, OpenSSL 3.0" >&2; exit 0 ;;
    -G) exit 0 ;;
esac
[ -z "${SSH_ASKPASS_REQUIRE:-}" ] || echo askpass >> "$S/calls"
[ "$KEY" = 1 ] || exit 255
echo key >> "$S/calls"
F
    ln -s ssh "$S/scp"
    chmod +x "$S/ssh"
    mkdir "$S/secrets"; echo pw > "$S/secrets/host-node1"
    touch "$S/calls"
}

teardown() { rm -rf "$S"; }

run_script() {
    export VER="$2" KEY="$3" INSTALL_ALL_SECRETS="$S/secrets"
    run bash "/repo/$1" --host node1 --yes < /dev/null
    echo "$output"; cat "$S/calls"
}

old_password() {
    run_script "$1" 8.2 0
    [ "$status" -ne 0 ]
    [[ "$output" == *"OpenSSH 8.4"* ]]
    if grep -q askpass "$S/calls"; then false; fi
}

new_password() { run_script "$1" 8.4 0; grep -q askpass "$S/calls"; [[ "$output" != *"OpenSSH 8.4"* ]]; }

old_key() { run_script "$1" 8.2 1; grep -q key "$S/calls"; [[ "$output" != *"OpenSSH 8.4"* ]]; }

@test "node-exporter:ssh 太舊又要用密碼時,說明原因並停止" { old_password monitor/client/install-node-exporter.sh; }
@test "gpu-exporter:ssh 太舊又要用密碼時,說明原因並停止" { old_password monitor/client/install-gpu-exporter.sh; }
@test "desktop:ssh 太舊又要用密碼時,說明原因並停止" { old_password desktop/install-desktop-fixes.sh; }
@test "ssh 夠新時照常用密碼登入" {
    for f in monitor/client/install-node-exporter.sh monitor/client/install-gpu-exporter.sh desktop/install-desktop-fixes.sh; do
        : > "$S/calls"; new_password "$f"
    done
}
@test "ssh 太舊但能用 key 登入時不受影響" {
    for f in monitor/client/install-node-exporter.sh monitor/client/install-gpu-exporter.sh desktop/install-desktop-fixes.sh; do
        : > "$S/calls"; old_key "$f"
    done
}
