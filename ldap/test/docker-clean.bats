#!/usr/bin/env bats

load helper

S=/repo/ldap/install-rootless-docker.sh
C=/repo/ldap/docker-clean.sh
UNIT=/etc/systemd/user/docker.service
SELFDST=/usr/local/sbin/lab-rootless-docker
CLEAN=/usr/local/bin/docker-clean

setup() {
    common_setup
    unset LC_ALL LC_MESSAGES LANGUAGE
    export LANG=zh_TW.UTF-8
    getent group docker >/dev/null || groupadd -r docker
    for u in dcu1:4101 dcu2:4102; do
        useradd -M -u "${u#*:}" -s /bin/bash "${u%:*}"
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
    rm -rf /home/dcu1 /home/dcu2
    userdel dcu1; userdel dcu2
    rm -f "$UNIT" /etc/systemd/system/lab-rootless-linger.service "$SELFDST" "$CLEAN" /usr/local/bin/docker /usr/bin/docker /run/docker.sock
    rm -f /etc/profile.d/rootless-docker.sh /etc/systemd/system/user@.service.d/rootless-docker-*.conf
    rmdir /etc/systemd/system/user@.service.d 2>/dev/null || true
    common_teardown
}
s() { bash "$S" "$@"; }

clean_setup() {
    install -m755 "$C" "$CLEAN"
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
    "inspect "*) [ ! -e $T/gone ] || exit 1; echo sha256:used ;;
    "image rm") [ ! -e $T/rmfail ] || exit 1 ;;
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

homes() { local u; for u in dcu1 dcu2; do install -d -m750 -o "$u" -g "$u" "/home/$u"; done; }
as() { local who="$1"; shift; run runuser -u "$who" -- env HOME="/home/$who" PATH="/home/$who/.local/bin:/usr/local/bin:/usr/bin:/bin" "$@"; echo "$output"; }

@test "docker-clean:用 root 安裝放系統位置，全部使用者都能用，可以移除" {
    homes
    run bash "$C" install
    [ "$status" -eq 0 ]
    [ "$(stat -c '%U %a %F' "$CLEAN")" = 'root 755 regular file' ]
    cmp "$C" "$CLEAN"
    for u in dcu1 dcu2; do as "$u" docker-clean --help; [ "$status" -eq 0 ]; done
    [ ! -e /home/dcu1/.local ]; [ ! -e /root/.local/bin/docker-clean ]
    run "$CLEAN" remove
    [ "$status" -eq 0 ]
    [ ! -e "$CLEAN" ]
}

@test "docker-clean:一般使用者安裝只放自己的目錄，別人沒有，不依賴系統那份，可以移除" {
    homes
    as dcu1 bash "$C" install
    [ "$status" -eq 0 ]
    [ ! -e "$CLEAN" ]
    [ "$(stat -c '%U %a %F' /home/dcu1/.local/bin/docker-clean)" = 'dcu1 755 regular file' ]
    as dcu1 docker-clean --help
    [ "$status" -eq 0 ]
    as dcu2 docker-clean --help
    [ "$status" -eq 127 ]
    as dcu1 docker-clean remove
    [ "$status" -eq 0 ]
    [ ! -e /home/dcu1/.local/bin/docker-clean ]
}

@test "docker-clean:status 列出兩個位置的版本、是否相同、會用到哪一份" {
    homes
    as dcu1 bash "$C" status
    [ "$status" -eq 0 ]
    [ "$(grep -c 沒有安裝 <<< "$output")" -eq 2 ]
    bash "$C" install
    as dcu1 docker-clean status
    [[ "$output" == *"會用到:$CLEAN"* ]]
    as dcu1 docker-clean install
    as dcu1 docker-clean status
    v="$(sha256sum "$C" | cut -c1-8)"
    [ "$(grep -c "版本 $v" <<< "$output")" -eq 2 ]
    [[ "$output" == *兩份相同* ]]
    [[ "$output" == *"會用到:/home/dcu1/.local/bin/docker-clean"* ]]
    echo '# old' >> "$CLEAN"
    as dcu1 docker-clean status
    [[ "$output" == *兩份的版本不同*"$CLEAN install"* ]]
    as dcu1 "$CLEAN" install
    as dcu1 docker-clean status
    [[ "$output" == *兩份相同* ]]
}

@test "docker-clean:同名的別的檔案不覆蓋也不移除" {
    homes
    printf '#!/bin/sh\n# 用法:docker-clean [install|remove|status]\n' > "$CLEAN"
    for a in install remove; do
        run bash "$C" "$a"
        [ "$status" -ne 0 ]
        [[ "$output" == *"$CLEAN"* ]]
    done
    [ "$(sed 1q "$CLEAN")" = '#!/bin/sh' ]
    rm "$CLEAN"; ln -s "$C" "$CLEAN"
    run bash "$C" install
    [ "$status" -ne 0 ]
    [ -L "$CLEAN" ]
}

@test "docker-clean:here 一起裝系統那份；名稱是別的檔案時停止；check 缺少時列 NG，remove 會拿掉" {
    printf '#!/bin/sh\n# 用法:docker-clean [install|remove|status]\n' > "$CLEAN"; chmod 755 "$CLEAN"
    run s check
    grep -q "NG .*$CLEAN" <<< "$output"
    run s remove
    [ -e "$CLEAN" ]
    run s here
    [ "$status" -ne 0 ]
    [[ "$output" == *"$CLEAN"* ]]
    [ ! -e "$UNIT" ]
    rm "$CLEAN"; s here
    cmp "$C" "$CLEAN"
    run s check
    grep -q "OK .*$CLEAN" <<< "$output"
    rm "$CLEAN"
    run s check
    grep -q "NG .*$CLEAN" <<< "$output"
    s here
    s remove
    [ ! -e "$CLEAN" ]
}

@test "docker-clean:here 旁邊沒有 docker-clean.sh 時提示並繼續" {
    cp "$S" "$T/install-rootless-docker.sh"
    run bash "$T/install-rootless-docker.sh" here
    [ "$status" -eq 0 ]
    [[ "$output" == *沒有*docker-clean.sh* ]]
    [ ! -e "$CLEAN" ]
    [ -e "$UNIT" ]
}

@test "docker-clean:系統那份的擁有者或權限不對時，重新安裝會改回來，check 會列 NG" {
    s here
    for m in "dcu1 755" "root 777"; do
        chown "${m% *}" "$CLEAN"; chmod "${m#* }" "$CLEAN"
        run s check
        grep -q "NG .*$CLEAN" <<< "$output"
        run "$CLEAN" install
        [ "$status" -ne 0 ]
        [[ "$output" == *docker-clean.sh\ install* ]]
        bash "$C" install
        [ "$(stat -c '%U %a' "$CLEAN")" = 'root 755' ]
    done
}

@test "docker-clean:讀不到容器清單時停止不刪；映像刪不掉時說明" {
    clean_setup
    : > "$T/gone"
    clean_as dcu1 y
    [ "$status" -ne 0 ]
    [[ "$output" == *沒有清理*再試一次* ]]
    ! grep -qE 'prune| rm ' "$T/docker-calls" || false
    rm "$T/gone"; : > "$T/rmfail"
    clean_as dcu1 y
    [ "$status" -eq 0 ]
    [[ "$output" == *刪除了\ 0\ 個*1\ 個沒有刪掉* ]]
}

@test "docker-clean:remote 會一起複製 docker-clean.sh，複製失敗時不執行 here" {
    stub ssh 'echo "ssh $*" >> "$T/calls"; case "$*" in *mktemp*) echo /tmp/rootless-docker.abc123 ;; esac'
    stub scp 'echo "scp $*" >> "$T/calls"; case "$*" in *docker-clean.sh*) [ ! -e "$T/scpfail" ] ;; esac'
    run s remote --host node
    [ "$status" -eq 0 ]
    grep -q "^scp .*$C node:/tmp/rootless-docker.abc123/docker-clean.sh" "$T/calls"
    grep -q 'sudo bash .* here' "$T/calls"
    : > "$T/calls"; : > "$T/scpfail"
    run s remote --host node
    [ "$status" -ne 0 ]
    ! grep -q 'sudo bash' "$T/calls" || false
}

no_zh() { local rc=0; LC_ALL=C.UTF-8 grep -P '[\x{3000}-\x{9fff}\x{ff00}-\x{ffef}]' <<< "$1" || rc=$?; [ "$rc" -eq 1 ]; }

@test "docker-clean:系統語言是 zh 開頭用中文，其他用英文，--lang 優先" {
    chk() { local want="$1"; shift; run env -u LANG "$@" --help; [ "$status" -eq 0 ]; [[ "$output" == *"$want"*docker-clean* ]] || { echo "$* -> $output"; return 1; }; }
    for l in zh_TW.UTF-8 zh_CN.UTF-8 zh_HK zh ZH_TW; do chk 用法 LANG="$l" bash "$C"; done
    for l in en_US.UTF-8 ja_JP.UTF-8 C C.UTF-8 POSIX '' xx; do chk Usage LANG="$l" bash "$C"; done
    chk Usage bash "$C"
    chk Usage LANG=zh_TW.UTF-8 LC_ALL=en_US.UTF-8 bash "$C"
    chk 用法 LANG=en_US.UTF-8 LC_MESSAGES=zh_TW.UTF-8 bash "$C"
    chk 用法 LANG=en_US.UTF-8 LANGUAGE=zh_TW:en bash "$C"
    chk Usage LANG=C LANGUAGE=zh_TW bash "$C"
    chk Usage LANG=zh_TW.UTF-8 bash "$C" --lang en
    chk 用法 LANG=C bash "$C" --lang zh
    for a in '' fr; do
        run bash "$C" --lang $a
        [ "$status" -eq 2 ]
        [[ "$output" == *--lang* ]]
    done
}

@test "docker-clean:英文畫面沒有中文，兩種語言都輸入 y 確認，執行的指令相同" {
    clean_setup
    clean_as dcu1 y LANG=zh_TW.UTF-8
    cp "$T/docker-calls" "$T/zh-calls"; : > "$T/docker-calls"
    clean_as dcu1 y LANG=en_US.UTF-8
    [ "$status" -eq 0 ]
    [[ "$output" == *"build cache"*3GB*sha256:old*"deleted: 1."* ]]
    no_zh "$output"
    diff "$T/zh-calls" "$T/docker-calls"
    : > "$T/prunefail"; : > "$T/rmfail"
    clean_as dcu1 y LANG=C; no_zh "$output"; [[ "$output" == *Warning*Warning* ]]
    clean_as dcu1 n LANG=C; no_zh "$output"; [[ "$output" == *"Nothing was deleted"* ]]
    : > "$T/gone"; clean_as dcu1 y LANG=C; no_zh "$output"; [[ "$output" == *Error* ]]
    rm "$T/gone"; printf 'Build Cache\t0B\n' > "$T/df"; : > "$T/images"
    clean_as dcu1 y LANG=C; no_zh "$output"
    echo '[]' > "$T/security"; clean_as dcu1 y LANG=C; no_zh "$output"
    clean_as dcu2 y LANG=C; no_zh "$output"
    run env LANG=C docker-clean; no_zh "$output"
}

@test "docker-clean:英文的安裝、狀態、移除沒有中文" {
    homes
    export LANG=C
    for a in install status; do run bash "$C" $a; [ "$status" -eq 0 ]; no_zh "$output"; done
    as dcu1 bash "$C" install; no_zh "$output"
    echo '# old' >> "$CLEAN"
    as dcu1 docker-clean status; no_zh "$output"; [[ "$output" == *"$CLEAN install"* ]]
    chmod 777 "$CLEAN"; run "$CLEAN" install; [ "$status" -ne 0 ]; no_zh "$output"
    for a in remove remove status; do run bash "$C" $a; [ "$status" -eq 0 ]; no_zh "$output"; done
    printf '#!/bin/sh\n' > "$CLEAN"
    for a in install remove status; do run bash "$C" $a; no_zh "$output"; done
}
