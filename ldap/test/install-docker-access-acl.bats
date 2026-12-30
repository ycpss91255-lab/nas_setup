#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"; mkdir "$T/bin"; export T PATH="$T/bin:$PATH"
    SOCK="$T/docker.sock"; DROPIN=/etc/systemd/system/docker.socket.d/ldap-docker-access.conf
    python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$SOCK"
    getent group docker >/dev/null || groupadd docker
    chown root:docker "$SOCK"; chmod 660 "$SOCK"
    printf '#!/bin/sh\ncase "$1" in show) echo "%s (Stream)" ;; esac\n' "$SOCK" > "$T/bin/systemctl"
    cat > "$T/bin/getent" <<'SH'
#!/bin/sh
case "$2" in g1) echo "g1:*:1000001:" ;; g2) echo "g2:*:1000002:" ;; *) exit 2 ;; esac
SH
    chmod +x "$T/bin/"*
}
teardown() { [ -f /.dockerenv ] || return 0; rm -rf "$T" /etc/systemd/system/docker.socket.d; }

s() { bash /repo/ldap/install-docker-access.sh "$@"; }
acl() { getfacl -cpn "$SOCK" | grep -c "group:$1:rw-"; }
break_setfacl_x() {
    printf '#!/bin/sh\n[ "$1" != -x ] || exit 1\nexec /usr/bin/setfacl "$@"\n' > "$T/bin/setfacl"; chmod +x "$T/bin/setfacl"
}

@test "安裝、換群組、移除都正常" {
    s install --yes --group g1
    [ "$(acl 1000001)" -eq 1 ]
    s install --yes --group g2
    [ "$(acl 1000001)" -eq 0 ]
    [ "$(acl 1000002)" -eq 1 ]
    run s remove --yes
    [ "$status" -eq 0 ]
    [ "$(acl 1000002)" -eq 0 ]
    [ ! -e "$DROPIN" ]
}

@test "ACL 已經不在時移除一樣成功" {
    s install --yes --group g1
    setfacl -b "$SOCK"
    run s remove --yes
    [ "$status" -eq 0 ]
    [ ! -e "$DROPIN" ]
}

@test "移除時 ACL 拿不掉要回報失敗,修好後再跑一次就能拿掉" {
    s install --yes --group g1
    break_setfacl_x
    run s remove --yes
    [ "$status" -ne 0 ]
    [[ "$output" != *"已移除"* ]]
    rm "$T/bin/setfacl"
    run s remove --yes
    [ "$status" -eq 0 ]
    [ "$(acl 1000001)" -eq 0 ]
}

@test "換群組時舊 ACL 拿不掉要回報失敗,修好後重跑就能拿掉" {
    s install --yes --group g1
    break_setfacl_x
    run s install --yes --group g2
    [ "$status" -ne 0 ]
    rm "$T/bin/setfacl"
    run s install --yes --group g2
    [ "$status" -eq 0 ]
    [ "$(acl 1000001)" -eq 0 ]
    [ "$(acl 1000002)" -eq 1 ]
}
