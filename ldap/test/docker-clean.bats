#!/usr/bin/env bats

load helper

S=/repo/ldap/install-rootless-docker.sh
UNIT=/etc/systemd/user/docker.service
SELFDST=/usr/local/sbin/lab-rootless-docker
CLEAN=/usr/local/bin/docker-clean

setup() {
    common_setup
    getent group docker >/dev/null || groupadd docker
    for u in dcu1:4101 dcu2:4102; do
        id "${u%:*}" >/dev/null 2>&1 || useradd -M -u "${u#*:}" -s /bin/bash "${u%:*}"
    done
    mkdir -p "$T/contrib"
    printf '#!/bin/sh\n' > "$T/contrib/dockerd-rootless.sh"; chmod 755 "$T/contrib/dockerd-rootless.sh"
    stub dockerd
    stub dpkg 'case "$1" in -S) echo "docker.io: $2" ;; -L) echo '"$T"'/contrib/dockerd-rootless.sh ;; esac'
    stub dpkg-query 'echo "install ok installed"'
    stub apt-get
    stub systemctl
    stub loginctl
    make_socket /run/docker.sock
    setup_done
}
teardown() {
    setup_ok || return 0
    rm -rf /run/user/4101 /run/rootless-docker /etc/rootless-docker /var/lib/rootless-docker
    rm -f "$UNIT" "$SELFDST" "$CLEAN" /usr/local/bin/docker /usr/bin/docker /run/docker.sock
    rm -f /etc/profile.d/rootless-docker.sh /etc/systemd/system/user@.service.d/rootless-docker-*.conf
    rmdir /etc/systemd/system/user@.service.d 2>/dev/null || true
    common_teardown
}
s() { bash "$S" "$@"; }

clean_setup() {
    ln -s "$SELFDST" "$CLEAN"; install -m755 "$S" "$SELFDST"
    install -d -m700 -o dcu1 /run/user/4101
    make_socket /run/user/4101/docker.sock
    chown dcu1:dcu1 /run/user/4101/docker.sock
    chmod 755 "$T"; : > "$T/docker-calls"; chmod 666 "$T/docker-calls"
    cat > /usr/bin/docker <<SH
#!/bin/bash
echo "\${DOCKER_HOST:-none} \${DOCKER_CONTEXT:-none} \${BUILDX_BUILDER:-none} \$*" >> $T/docker-calls
case "\$1 \$2" in
    "info "*) cat $T/security ;;
    "system df") [[ "\$*" != *--format* ]] && echo "TYPE TOTAL" || cat $T/df ;;
    "image ls") cat $T/images ;;
    "ps -aq") echo c1 ;;
    "inspect "*) echo sha256:used ;;
    "image inspect") [ "\${@: -1}" != sha256:renamed ] || echo keep:1 ;;
    "builder prune") [ ! -e $T/prunefail ] || exit 1 ;;
esac
SH
    chmod 755 /usr/bin/docker
    echo '["name=seccomp","name=rootless"]' > "$T/security"
    printf 'Images\t1GB (50%%)\nBuild Cache\t3GB\n' > "$T/df"
    printf '<none>\tsha256:old\t1GB\t2 weeks ago\n<none>\tsha256:renamed\t1GB\t2 weeks ago\n<none>\tsha256:used\t2GB\t3 weeks ago\nalpine\tsha256:digest\t8MB\t3 weeks ago\n' > "$T/images"
}
clean_as() { local who="$1" answer="$2"; shift 2; run runuser -u "$who" -- env PATH=/usr/local/bin:/usr/bin:/bin "$@" bash -c "printf '%s' '$answer' | docker-clean"; echo "$output"; cat "$T/docker-calls"; }

@test "docker-clean:先列出用量與會刪的項目，回答 y 才清自己的建置快取與沒有名稱的映像" {
    clean_setup
    clean_as dcu1 y DOCKER_HOST=unix:///run/docker.sock DOCKER_CONTEXT=other BUILDX_BUILDER=mine
    [ "$status" -eq 0 ]
    [[ "$output" == *"建置快取"*3GB*sha256:old* ]]
    [[ "$output" != *sha256:used* ]]; [[ "$output" != *sha256:digest* ]]
    grep -q ' builder prune -af$' "$T/docker-calls"
    [ "$(grep -o ' image rm .*' "$T/docker-calls")" = ' image rm sha256:old' ]
    ! grep -vq '^unix:///run/user/4101/docker.sock none default ' "$T/docker-calls" || false
    ! grep -qE ' (system prune|image prune|volume|container|rmi)( |$)' "$T/docker-calls" || false
}

@test "docker-clean:沒有回答 y 時什麼都不刪" {
    clean_setup
    for a in '' n; do
        clean_as dcu1 "$a"
        [ "$status" -eq 0 ]
        [[ "$output" == *沒有刪除* ]]
    done
    ! grep -qE 'prune| rm ' "$T/docker-calls" || false
}

@test "docker-clean:建置快取清不掉時說明，映像照清" {
    clean_setup
    : > "$T/prunefail"
    clean_as dcu1 y
    [ "$status" -eq 0 ]
    [[ "$output" == *警告*建置快取* ]]
    grep -q ' image rm sha256:old$' "$T/docker-calls"
}

@test "docker-clean:沒有可以清的東西時直接結束，不詢問" {
    clean_setup
    printf 'Build Cache\t0B\n' > "$T/df"; : > "$T/images"
    clean_as dcu1 y
    [ "$status" -eq 0 ]
    [[ "$output" == *沒有可以清的* ]]
    ! grep -q prune "$T/docker-calls" || false
}

@test "docker-clean:沒有自己的 rootless Docker 時結束，不連系統 Docker" {
    clean_setup
    clean_as dcu2 y DOCKER_HOST=unix:///run/docker.sock
    [ "$status" -eq 0 ]
    [[ "$output" == *沒有執行中的* ]]
    rm /run/user/4101/docker.sock; ln -s /run/docker.sock /run/user/4101/docker.sock
    clean_as dcu1 y
    [[ "$output" == *沒有執行中的* ]]
    [ ! -s "$T/docker-calls" ]
}

@test "docker-clean:不接受 root，連到的 Docker 不是 rootless 時停止" {
    clean_setup
    run docker-clean < /dev/null
    [ "$status" -ne 0 ]
    [[ "$output" == *不要用\ sudo* ]]
    [ ! -s "$T/docker-calls" ]
    echo '["name=seccomp"]' > "$T/security"
    clean_as dcu1 y
    [ "$status" -ne 0 ]
    [[ "$output" == *不是\ rootless* ]]
    ! grep -q prune "$T/docker-calls" || false
}

@test "docker-clean:名稱已經是別的檔案時 here 停止；裝好後 check 通過，缺少時列 NG，remove 會拿掉" {
    printf '#!/bin/sh\n' > "$CLEAN"
    run s here
    [ "$status" -ne 0 ]
    [[ "$output" == *"$CLEAN"* ]]
    [ ! -e "$UNIT" ]
    rm "$CLEAN"; s here
    [ "$(readlink "$CLEAN")" = "$SELFDST" ]
    run s check
    grep -q "OK .*$CLEAN" <<< "$output"
    rm "$CLEAN"
    run s check
    grep -q "NG .*$CLEAN" <<< "$output"
    s here
    s remove
    [ ! -L "$CLEAN" ]
}
