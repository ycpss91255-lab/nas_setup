#!/usr/bin/env bats

PATHS=(/usr/bin/docker /usr/bin/loginctl /run/docker.sock /run/rootless-docker /var/lib/rootless-docker
       /etc/nvidia-container-runtime /etc/rootless-docker /etc/systemd/system/docker.socket.d
       /etc/systemd/system/user@.service.d /etc/systemd/user/docker.service /etc/profile.d/rootless-docker.sh
       /usr/local/sbin/lab-rootless-docker /usr/local/bin/docker /var/lib/systemd/linger/rlu5)
TARGETS=(install-rootless-docker install-docker-access install-docker-access-remove-summary install-docker-access-acl)

snap() {
    local p
    for p in "${PATHS[@]}" /etc/subuid /etc/subgid /etc/pam.d/common-session; do
        if [ -e "$p" ]; then
            find "$p" | sort | while IFS= read -r f; do
                if [ -f "$f" ]; then sha256sum "$f"; else echo "dir $f"; fi
            done
        else
            echo "missing $p"
        fi
    done
}

setup() {
    unset G
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    G="$(mktemp -d)"
    local p
    for p in "${PATHS[@]}" /etc/subuid /etc/subgid /etc/pam.d/common-session; do [ ! -e "$p" ] || printf '%s\n' "${p#/}"; done > "$G/orig.list"
    tar -C / -cpf "$G/orig.tar" -T "$G/orig.list"
    for p in /usr/bin/docker /usr/bin/loginctl /run/docker.sock /run/rootless-docker/guard /var/lib/rootless-docker/1000005/guard \
             /etc/nvidia-container-runtime/config.toml /etc/rootless-docker/auto-linger /etc/systemd/system/docker.socket.d/guard.conf \
             /etc/systemd/system/user@.service.d/guard.conf /etc/systemd/user/docker.service /etc/profile.d/rootless-docker.sh \
             /usr/local/sbin/lab-rootless-docker /var/lib/systemd/linger/rlu5; do
        mkdir -p "$(dirname "$p")"
        printf 'guard %s\n' "$p" > "$p"
    done
    ln -sfn /usr/local/sbin/lab-rootless-docker /usr/local/bin/docker
    printf 'guard:2000000000:65536\n' > /etc/subuid
    printf 'guard:2000000000:65536\n' > /etc/subgid
    mv /.dockerenv /.dockerenv.guard
    snap > "$G/before"
}

teardown() {
    [ ! -e /.dockerenv.guard ] || mv /.dockerenv.guard /.dockerenv
    [ -n "${G:-}" ] && [ -f "$G/orig.tar" ] || return 0
    local p
    for p in "${PATHS[@]}"; do rm -rf "$p"; done
    tar -C / -xpf "$G/orig.tar"
    rm -rf "$G"
}

guard() {
    run env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin HOME=/root bats --tap "/repo/ldap/test/$1.bats"
    echo "$output"
    grep -q '# skip' <<< "$output"
    diff "$G/before" <(snap)
    [ "$status" -eq 0 ]
}

@test "ldap teardown 防護:install-rootless-docker.bats 在非容器環境不動真實檔案" { guard install-rootless-docker; }
@test "ldap teardown 防護:install-docker-access.bats 在非容器環境不動真實檔案" { guard install-docker-access; }
@test "ldap teardown 防護:install-docker-access-remove-summary.bats 在非容器環境不動真實檔案" { guard install-docker-access-remove-summary; }
@test "ldap teardown 防護:install-docker-access-acl.bats 在非容器環境不動真實檔案" { guard install-docker-access-acl; }
