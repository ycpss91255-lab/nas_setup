#!/usr/bin/env bats

load helper

S=/repo/onboard/migrate-runner-rootless.sh
RU=rru
RUID=1000101
RT=/run/user/1000101
UNIT=/etc/systemd/user/docker.service
LAB=/usr/local/sbin/lab-rootless-docker
LINGER=/var/lib/systemd/linger/rru
BK=/root/onboard-backup
SECRET=glrt-AbCdEfSECRET123

make_socket() {
    rm -f "$1"
    perl -MIO::Socket::UNIX -e 'IO::Socket::UNIX->new(Type=>SOCK_STREAM(),Local=>shift,Listen=>1) or die $!' "$1"
}

write_docker_stub() {
    cat > "$T/bin/docker" <<'EOF'
#!/bin/bash
T=__T__
mode=rootful
case "${DOCKER_HOST:-}" in unix:///run/user/*) mode=rootless ;; esac
echo "docker[$mode] HOME=${HOME:-} $*" >> "$T/log/calls"
st="$T/state/$mode"
case "$1" in
    info) [ ! -e "$st/down" ] || exit 1; echo "Server: $mode" ;;
    image) [ "$2" = inspect ] || exit 0; grep -qxF -- "$3" "$st/images"; exit $? ;;
    images) cat "$st/images" ;;
    save) [ ! -e "$T/state/save-fail" ] || exit 1; shift; for a in "$@"; do case "$a" in -*) ;; *) echo "TAR:$a" ;; esac; done ;;
    load) while IFS= read -r l; do i="${l#TAR:}"; echo "$i" >> "$st/images"; echo "Loaded image: $i"; done ;;
    system) echo "TYPE TOTAL ACTIVE SIZE" ;;
    inspect) echo '/gitlab-runner [{"Type":"bind","Source":"/srv/x","Destination":"/etc/gitlab-runner"}]' ;;
    exec) cat "$T/state/verify" ;;
    compose)
        shift
        while [ $# -gt 0 ]; do case "$1" in -f|--file|--project-directory|-p|--project-name) shift 2 ;; *) break ;; esac; done
        case "$1" in
            ps) [ ! -e "$st/up" ] || echo "cid-$mode" ;;
            down) rm -f "$st/up" ;;
            up) touch "$st/up" ;;
        esac ;;
esac
exit 0
EOF
    sed -i "s|__T__|$T|" "$T/bin/docker"
    chmod +x "$T/bin/docker"
}

write_config() {
    cat > "$T/runner/config/config.toml" <<EOF
concurrent = 2

[[runners]]
  name = "r1"
  url = "https://gitlab.example.org"
  token = "$SECRET"
  executor = "docker"
  [runners.docker]
    image = "ubuntu:22.04"
    privileged = false
    volumes = [
      "/cache",
      "$T/ccache:/var/cache/ci-cache",
      "$T/newcache:/newcache:rw",
      "$T/ro:/data:ro",
      "named-vol:/named",
    ]
EOF
    chmod 600 "$T/runner/config/config.toml"
}

setup() {
    common_setup
    id "$RU" >/dev/null 2>&1 || useradd -m -u "$RUID" -s /bin/bash "$RU"
    getent group docker >/dev/null || { groupadd docker; touch "$T/docker-group.created"; }
    cp -a /etc/subuid "$T/subuid.orig" 2>/dev/null || : > "$T/subuid.orig"
    cp -a /etc/subgid "$T/subgid.orig" 2>/dev/null || : > "$T/subgid.orig"
    printf '%s:2000006464:65536\n' "$RUID" > /etc/subuid
    printf '%s:2000006464:65536\n' "$RUID" > /etc/subgid
    mkdir -p /etc/systemd/user /usr/local/sbin /var/lib/systemd/linger "$RT" "$T/state/rootful" "$T/state/rootless"
    printf '[Service]\nExecStart=/usr/bin/dockerd-rootless.sh\n' > "$UNIT"
    printf '#!/bin/sh\n[ "$1" = eligible ] || exit 0\n[ ! -e %s/state/not-eligible ]\n' "$T" > "$LAB"; chmod 755 "$LAB"
    : > "$LINGER"
    chown "$RU:$RU" "$RT"; chmod 700 "$RT"
    make_socket "$RT/bus"
    make_socket "$RT/docker.sock"
    write_docker_stub
    printf '#!/bin/bash\necho "runuser $*" >> %s/log/calls\nwhile [ $# -gt 0 ] && [ "$1" != -- ]; do shift; done\nshift\nexec "$@"\n' "$T" > "$T/bin/runuser"
    chmod +x "$T/bin/runuser"
    stub systemctl
    stub sleep
    printf '%s\n' gitlab/gitlab-runner:v17.0.0 gitlab/gitlab-runner-helper:x86_64-v17.0.0 \
        registry.gitlab.com/gitlab-org/gitlab-runner/gitlab-runner-helper:x86_64-v17.0.0 \
        ubuntu:22.04 alpine:3.20 python:3.12 other/unrelated:1 > "$T/state/rootful/images"
    printf '%s\n' python:3.12 > "$T/state/rootless/images"
    touch "$T/state/rootful/up"
    printf 'Runtime platform  arch=amd64 os=linux\nVerifying runner... is valid    correlation_id=c1 runner=%s runner_name=r1 token=%s\n' "$SECRET" "$SECRET" > "$T/state/verify"
    mkdir -p "$T/runner/config" "$T/ccache/sub" "$T/ro"
    : > "$T/ccache/sub/obj.o"
    : > "$T/ro/data.txt"
    cat > "$T/runner/compose.yaml" <<'EOF'
services:
  gitlab-runner:
    image: gitlab/gitlab-runner:v17.0.0
    container_name: gitlab-runner
    restart: always
    volumes:
      - ./config:/etc/gitlab-runner
      - /var/run/docker.sock:/var/run/docker.sock
EOF
    write_config
    printf 'abcdef0123\n' > "$T/runner/config/.runner_system_id"; chmod 600 "$T/runner/config/.runner_system_id"
    printf '%s\n' alpine:3.20 '# 註解' python:3.12 'registry.example.org/*' missing/img:1 '' > "$T/runner/image-allowlist.txt"
    cp -a "$T/runner/compose.yaml" "$T/compose.orig"
    rm -rf "$BK" /etc/systemd/system/docker.service.d
    setup_done
}

teardown() {
    setup_ok || return 0
    rm -rf "$BK" "$RT" "$UNIT" "$LAB" "$LINGER" /etc/systemd/system/docker.service.d
    rmdir /etc/systemd/user 2>/dev/null || true
    cp -a "$T/subuid.orig" /etc/subuid; cp -a "$T/subgid.orig" /etc/subgid
    userdel -r "$RU" 2>/dev/null || true
    [ ! -e "$T/docker-group.created" ] || groupdel docker 2>/dev/null || true
    common_teardown
}

s() { bash "$S" "$@"; }
mig() { s here --dir "$T/runner" --user "$RU" "$@"; }
owner() { stat -c %U "$1"; }
line_of() { calls | grep -n -m1 -e "$1" | cut -d: -f1; }
no_down() { if calls | grep -q 'docker\[rootful\] .*compose.* down'; then echo "rootful 被 down 了"; return 1; fi; [ -e "$T/state/rootful/up" ]; }
untouched() {
    no_down
    cmp "$T/compose.orig" "$T/runner/compose.yaml"
    [ "$(owner "$T/runner/config/config.toml")" = root ]
    [ "$(owner "$T/ccache")" = root ]
    if calls | grep -q 'docker\[rootless\] .* load'; then echo "已經載入映像"; return 1; fi
}
no_secret() {
    if grep -q SECRET123 <<< "$output"; then echo "輸出含 token"; return 1; fi
    if calls | grep -q SECRET123; then echo "指令參數含 token"; return 1; fi
}

@test "runner-rootless:here 把 compose 的 docker.sock 改成帳號的 rootless socket,留 .bak" {
    run mig
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qF -- "- $RT/docker.sock:/var/run/docker.sock" "$T/runner/compose.yaml"
    if grep -qF -- '- /var/run/docker.sock:' "$T/runner/compose.yaml"; then return 1; fi
    cmp "$T/compose.orig" "$T/runner/compose.yaml.bak-$(date +%Y%m%d)"
}

@test "runner-rootless:here 把 runner 目錄裡 root 的檔案改成帳號擁有" {
    run mig
    [ "$status" -eq 0 ]
    [ "$(owner "$T/runner/config/config.toml")" = "$RU" ]
    [ "$(owner "$T/runner/config/.runner_system_id")" = "$RU" ]
    [ "$(owner "$T/runner/config")" = "$RU" ]
    [ "$(stat -c %a "$T/runner/config/config.toml")" = 600 ]
}

@test "runner-rootless:here 會寫入的 volumes 改成帳號擁有,:ro 與容器內路徑不動,不存在的建立" {
    run mig
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(owner "$T/ccache")" = "$RU" ]
    [ "$(owner "$T/ccache/sub/obj.o")" = "$RU" ]
    [ -d "$T/newcache" ]
    [ "$(owner "$T/newcache")" = "$RU" ]
    [ "$(owner "$T/ro")" = root ]
    [ "$(owner "$T/ro/data.txt")" = root ]
    [ ! -e /cache ]
    [ ! -e "$T/runner/named-vol" ]
}

@test "runner-rootless:here 先備份到 /root/onboard-backup(0700),原本的擁有者也存下來" {
    run mig
    echo "$output"
    [ "$status" -eq 0 ]
    local d; d="$(ls -d "$BK"/gitlab_runner-"$(date +%Y%m%d)"*)"
    [ "$(echo "$d" | wc -l)" -eq 1 ]
    [ "$(stat -c '%a %U' "$d")" = "700 root" ]
    cmp "$T/compose.orig" "$d/compose.yaml"
    grep -qF "$SECRET" "$d/config/config.toml"
    cmp "$T/runner/image-allowlist.txt" "$d/image-allowlist.txt"
    grep -q '/etc/gitlab-runner' "$d/mounts.txt"
    grep -q '^other/unrelated:1' "$d/images.txt"
    grep -q 'TYPE' "$d/system-df.txt"
    grep -q 'config/config.toml$' "$d/root-owned.txt"
    grep -q 'config/.runner_system_id$' "$d/root-owned.txt"
    grep -q "# owner: root" "$d/volumes.acl"
    grep -q "ccache" "$d/volumes.acl"
    if grep -q "$T/ro" "$d/volumes.acl"; then echo ":ro 的路徑不該列"; return 1; fi
}

@test "runner-rootless:here 搬 runner、helper(兩種名稱)、允許清單、config.toml 的映像,不刪 rootful 的" {
    run mig
    echo "$output"
    [ "$status" -eq 0 ]
    local i
    for i in gitlab/gitlab-runner:v17.0.0 gitlab/gitlab-runner-helper:x86_64-v17.0.0 \
             registry.gitlab.com/gitlab-org/gitlab-runner/gitlab-runner-helper:x86_64-v17.0.0 \
             ubuntu:22.04 alpine:3.20 python:3.12; do
        grep -qxF "$i" "$T/state/rootless/images" || { echo "沒有搬 $i"; return 1; }
    done
    if grep -qxF other/unrelated:1 "$T/state/rootless/images"; then echo "不該搬 other/unrelated"; return 1; fi
    if calls | grep -q 'docker\[rootful\] .*save.*python:3.12'; then echo "rootless 已有 python:3.12,不用再搬"; return 1; fi
    if calls | grep -qE 'docker\[rootful\] .*(rmi|image rm|image prune|system prune)'; then echo "刪了 rootful 的映像"; return 1; fi
    [ "$(grep -c . "$T/state/rootful/images")" -eq 7 ]
    [[ "$output" == *"missing/img:1"* ]]
    calls | grep -q 'runuser -u rru -- '
    calls | grep -q "docker\[rootless\] HOME=/home/$RU load"
}

@test "runner-rootless:here 允許清單的萬用字元不搬也不報錯" {
    run mig
    [ "$status" -eq 0 ]
    if calls | grep -q 'registry.example.org'; then echo "萬用字元被當成映像"; return 1; fi
}

@test "runner-rootless:here 依序啟用 rootless daemon、搬映像、rootful down、rootless up、verify" {
    run mig
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep -q "runuser -u $RU -- .*systemctl --user enable --now docker"
    calls | grep -q "XDG_RUNTIME_DIR=$RT"
    local en ld dn up vf
    en="$(line_of 'systemctl --user enable --now docker')"
    ld="$(line_of 'docker\[rootless\] .* load')"
    dn="$(line_of 'docker\[rootful\] .*compose.* down')"
    up="$(line_of 'docker\[rootless\] .*compose.* up -d')"
    vf="$(line_of 'docker\[rootless\] .*exec .*gitlab-runner verify')"
    [ -n "$en" ] && [ -n "$ld" ] && [ -n "$dn" ] && [ -n "$up" ] && [ -n "$vf" ]
    [ "$en" -lt "$ld" ] && [ "$ld" -lt "$dn" ] && [ "$dn" -lt "$up" ] && [ "$up" -lt "$vf" ]
    [ ! -e "$T/state/rootful/up" ]
    [ -e "$T/state/rootless/up" ]
    if calls | grep -q 'docker\[rootless\] .*compose.* down'; then return 1; fi
    if calls | grep -q 'docker\[rootful\] .*compose.* up'; then return 1; fi
}

@test "runner-rootless:here 顯示 is valid,輸出與指令參數都沒有 token" {
    run mig
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"is valid"* ]]
    no_secret
}

@test "runner-rootless:verify 沒有 is valid 時失敗" {
    printf 'Verifying runner... is not valid  runner=%s\n' "$SECRET" > "$T/state/verify"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"verify"* ]]
    no_secret
}

@test "runner-rootless:兩個 runner 只有一個 is valid 時失敗" {
    write_config
    printf '\n[[runners]]\n  name = "r2"\n  token = "glrt-OtherSECRET123"\n  executor = "docker"\n  [runners.docker]\n    image = "ubuntu:22.04"\n' >> "$T/runner/config/config.toml"
    printf 'Verifying runner... is valid    runner=%s\nVerifying runner... is not valid  runner=glrt-OtherSECRET123\n' "$SECRET" > "$T/state/verify"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"verify"* ]]
    [[ "$output" == *"is not valid"* ]]
    no_secret
}

@test "runner-rootless:重跑沒事:不再 down、不再搬映像,第一次的備份與 .bak 保留" {
    mig
    local first loads; first="$(ls -d "$BK"/gitlab_runner-* | head -n1)"
    loads="$(calls | grep -c 'docker\[rootless\] .* load')"
    cp "$first/root-owned.txt" "$T/root-owned.first"
    run mig
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(calls | grep -c 'docker\[rootful\] .*compose.* down')" -eq 1 ]
    [ "$(calls | grep -c 'docker\[rootless\] .* load')" -eq "$loads" ]
    cmp "$T/root-owned.first" "$first/root-owned.txt"
    cmp "$T/compose.orig" "$T/runner/compose.yaml.bak-$(date +%Y%m%d)"
    [ "$(ls -d "$BK"/gitlab_runner-* | wc -l)" -eq 2 ]
    [ "$(grep -c "$RT/docker.sock:/var/run/docker.sock" "$T/runner/compose.yaml")" -eq 1 ]
    [[ "$output" == *"is valid"* ]]
}

@test "runner-rootless:--dry-run 不改任何東西" {
    run mig --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    untouched
    [ ! -e "$BK" ]
    [ ! -e "$T/newcache" ]
    if calls | grep -q 'systemctl'; then echo "dry-run 動了 systemctl"; return 1; fi
    if calls | grep -qE 'docker\[rootless\] .*compose.* up'; then return 1; fi
    ! ls "$T/runner/compose.yaml.bak-"* 2>/dev/null
}

@test "runner-rootless:privileged = true 時停下,說明 rootless 不支援" {
    sed -i 's/privileged = false/privileged = true/' "$T/runner/config/config.toml"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"privileged"* ]]
    [[ "$output" == *"rootless"* ]]
    untouched
    [ ! -e "$BK" ]
}

@test "runner-rootless:builds_dir 是符號連結路徑時停下" {
    mkdir -p "$T/real"; ln -s "$T/real" "$T/link"
    sed -i "s|executor = \"docker\"|executor = \"docker\"\n  builds_dir = \"$T/link/builds\"|" "$T/runner/config/config.toml"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"builds_dir"* ]]
    [[ "$output" == *"$T/real/builds"* ]]
    untouched
}

@test "runner-rootless:builds_dir 是實際路徑時照常進行" {
    sed -i "s|executor = \"docker\"|executor = \"docker\"\n  builds_dir = \"$T/builds\"|" "$T/runner/config/config.toml"
    run mig
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "runner-rootless:帳號在本機 docker 群組時停下" {
    usermod -aG docker "$RU"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"docker 群組"* ]]
    untouched
}

@test "runner-rootless:還沒裝 rootless docker 時停下" {
    rm -f "$UNIT"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"install-rootless-docker.sh"* ]]
    untouched
}

@test "runner-rootless:帳號不是 rootless 帳號(eligible 不過)時停下" {
    touch "$T/state/not-eligible"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"rootless 帳號"* ]]
    untouched
}

@test "runner-rootless:沒開 linger 時停下" {
    rm -f "$LINGER"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"linger"* ]]
    untouched
}

@test "runner-rootless:帳號的 user manager 沒在跑時停下" {
    rm -f "$RT/bus"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$RT/bus"* ]]
    untouched
}

@test "runner-rootless:帳號不存在時停下" {
    run s here --dir "$T/runner" --user nosuchuser
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"nosuchuser"* ]]
    untouched
}

@test "runner-rootless:沒有 compose 檔時停下" {
    rm -f "$T/runner/compose.yaml"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"compose"* ]]
    no_down
}

@test "runner-rootless:docker-compose.yml 也認得" {
    mv "$T/runner/compose.yaml" "$T/runner/docker-compose.yml"
    run mig
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qF -- "- $RT/docker.sock:/var/run/docker.sock" "$T/runner/docker-compose.yml"
}

@test "runner-rootless:compose 沒有掛 docker.sock 時停下" {
    sed -i '/docker.sock/d' "$T/runner/compose.yaml"
    cp -a "$T/runner/compose.yaml" "$T/compose.orig"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"docker.sock"* ]]
    untouched
}

@test "runner-rootless:compose 沒有掛 /etc/gitlab-runner 時停下" {
    sed -i '/etc\/gitlab-runner/d' "$T/runner/compose.yaml"
    cp -a "$T/runner/compose.yaml" "$T/compose.orig"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"/etc/gitlab-runner"* ]]
    untouched
}

@test "runner-rootless:config.toml 的 volumes 掛 rootful docker.sock 時停下,不改 socket 擁有者" {
    sed -i "s|\"/cache\",|\"/cache\",\n      \"/var/run/docker.sock:/var/run/docker.sock\",|" "$T/runner/config/config.toml"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"docker.sock"* ]]
    untouched
}

@test "runner-rootless:會寫入的 volume 是系統目錄時停下,不改擁有者" {
    sed -i "s|\"/cache\",|\"/cache\",\n      \"/etc:/host-etc\",|" "$T/runner/config/config.toml"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"/etc"* ]]
    [ "$(owner /etc)" = root ]
    [ "$(owner /etc/passwd)" = root ]
    untouched
}

@test "runner-rootless:會寫入的 volume 裡有別的帳號的檔案時停下" {
    chown nobody "$T/ccache/sub/obj.o"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$T/ccache"* ]]
    [ "$(owner "$T/ccache/sub/obj.o")" = nobody ]
    untouched
}

@test "runner-rootless:volume 路徑經過符號連結時停下" {
    ln -s "$T/ccache" "$T/cachelink"
    sed -i "s|\"$T/ccache:|\"$T/cachelink:|" "$T/runner/config/config.toml"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$T/cachelink"* ]]
    [ "$(owner "$T/ccache")" = root ]
    untouched
}

@test "runner-rootless:rootless daemon 起不來時停下,rootful runner 不動" {
    touch "$T/state/rootless/down"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"rootless daemon"* ]]
    no_down
    cmp "$T/compose.orig" "$T/runner/compose.yaml"
}

@test "runner-rootless:搬映像失敗時停下,rootful runner 繼續跑" {
    touch "$T/state/save-fail"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"搬映像失敗"* ]]
    no_down
    cmp "$T/compose.orig" "$T/runner/compose.yaml"
    [ "$(owner "$T/runner/config/config.toml")" = root ]
}

@test "runner-rootless:不是 root 時 here 停下" {
    run /usr/sbin/runuser -u "$RU" -- env PATH="$PATH" bash "$S" here --dir "$T/runner" --user "$RU"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"要用 root 執行"* ]]
    untouched
}

@test "runner-rootless:參數不對時停下" {
    run s here --dir "$T/runner"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--user"* ]]
    run s here --user "$RU"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--dir"* ]]
    run s here --dir "$T/runner" --user "$RU" --bogus
    [ "$status" -ne 0 ]
    [[ "$output" == *"--bogus"* ]]
    run s here --dir "$T/nope" --user "$RU"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$T/nope"* ]]
    untouched
}

@test "runner-rootless:check 在搬之前失敗,搬完後通過,都不改東西" {
    run s check --dir "$T/runner" --user "$RU"
    echo "$output"
    [ "$status" -ne 0 ]
    untouched
    [ ! -e "$BK" ]
    no_secret
    mig
    : > "$T/log/calls"
    cp -a "$T/runner/compose.yaml" "$T/compose.after"
    run s check --dir "$T/runner" --user "$RU"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"is valid"* ]]
    no_secret
    cmp "$T/compose.after" "$T/runner/compose.yaml"
    if calls | grep -qE 'systemctl|compose.* (up|down)| load|save'; then echo "check 改了東西"; return 1; fi
}

@test "runner-rootless:check 發現 privileged 時失敗" {
    mig
    sed -i 's/privileged = false/privileged = true/' "$T/runner/config/config.toml"
    run s check --dir "$T/runner" --user "$RU"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"privileged"* ]]
}

@test "runner-rootless:--help 正常結束" {
    run s --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"here"* ]]
    [[ "$output" == *"check"* ]]
}

@test "runner-rootless:腳本沒有註解行" {
    run grep -nE '^[[:space:]]*#' "$S"
    [ "$status" -ne 0 ] || [ "$output" = "1:#!/usr/bin/env bash" ]
}

@test "runner-rootless:compose 與 .bak 保持 root 擁有" {
    run mig
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(owner "$T/runner/compose.yaml")" = root ]
    [ "$(owner "$T/runner/compose.yaml.bak-$(date +%Y%m%d)")" = root ]
    [ "$(owner "$T/runner/image-allowlist.txt")" = root ]
}

@test "runner-rootless:重跑時 config.toml 已不是 root 擁有,不依它把 root 的目錄交給帳號" {
    mig
    mkdir -p "$T/rootdir"; : > "$T/rootdir/important"
    sed -i "s|\"/cache\",|\"/cache\",\n      \"$T/rootdir:/x\",|" "$T/runner/config/config.toml"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$T/rootdir"* ]]
    [ "$(owner "$T/rootdir")" = root ]
    [ "$(owner "$T/rootdir/important")" = root ]
}

@test "runner-rootless:重跑時 config.toml 已不是 root 擁有,不建立新的 volume 目錄" {
    mig
    sed -i "s|\"/cache\",|\"/cache\",\n      \"$T/fresh:/x\",|" "$T/runner/config/config.toml"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [ ! -e "$T/fresh" ]
}

@test "runner-rootless:volume 裡有 root 擁有、多個硬連結的檔案時停下" {
    ln "$T/ccache/sub/obj.o" "$T/hardlink"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"硬連結"* ]]
    untouched
}

@test "runner-rootless:volume 主機路徑結尾有 / 也接受" {
    sed -i "s|\"$T/ccache:|\"$T/ccache/:|" "$T/runner/config/config.toml"
    run mig
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(owner "$T/ccache/sub/obj.o")" = "$RU" ]
}

@test "runner-rootless:/etc/gitlab-runner 用 named volume 時停下並說明" {
    sed -i 's|- ./config:/etc/gitlab-runner|- runner-config:/etc/gitlab-runner|' "$T/runner/compose.yaml"
    cp -a "$T/runner/compose.yaml" "$T/compose.orig"
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"named volume"* ]]
    untouched
}

@test "runner-rootless:check 在帳號的 docker.sock 不在時不呼叫 rootless docker(避免啟動 daemon)" {
    mig
    rm -f "$RT/docker.sock"
    : > "$T/log/calls"
    run s check --dir "$T/runner" --user "$RU"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"$RT/docker.sock"* ]]
    if calls | grep -q 'docker\[rootless\]'; then echo "check 呼叫了 rootless docker"; return 1; fi
}

UDROP=/home/rru/.config/systemd/user/docker.service.d/min-api-version.conf
min_api() {
    mkdir -p /etc/systemd/system/docker.service.d
    printf '[Service]\nEnvironment=%s\n' "$1" > /etc/systemd/system/docker.service.d/min-api-version.conf
}

@test "runner-rootless:rootful 有 DOCKER_MIN_API_VERSION 時帳號的 user unit 也設,daemon-reload 後重啟" {
    min_api DOCKER_MIN_API_VERSION=1.40
    run mig
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'Environment=DOCKER_MIN_API_VERSION=1.40' "$UDROP"
    grep -qx '\[Service\]' "$UDROP"
    calls | grep -q "runuser -u $RU -- .*mkdir -p /home/rru/.config/systemd/user/docker.service.d"
    calls | grep -q "runuser -u $RU -- .*tee $UDROP"
    local rl rs ld
    rl="$(line_of "runuser -u $RU -- .*systemctl --user daemon-reload")"
    rs="$(line_of "runuser -u $RU -- .*systemctl --user restart docker")"
    ld="$(line_of 'docker\[rootless\] .* load')"
    [ -n "$rl" ] && [ -n "$rs" ] && [ -n "$ld" ]
    [ "$rl" -lt "$rs" ] && [ "$rs" -lt "$ld" ]
}

@test "runner-rootless:DOCKER_MIN_API_VERSION 有引號或和其他變數寫在同一行也認得" {
    min_api '"FOO=bar" "DOCKER_MIN_API_VERSION=1.41"'
    run mig
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'Environment=DOCKER_MIN_API_VERSION=1.41' "$UDROP"
}

@test "runner-rootless:重跑時 DOCKER_MIN_API_VERSION 已設好就不再重啟" {
    min_api DOCKER_MIN_API_VERSION=1.40
    mig
    : > "$T/log/calls"
    run mig
    echo "$output"
    [ "$status" -eq 0 ]
    if calls | grep -q 'systemctl --user restart docker'; then echo "不該重啟"; return 1; fi
}

@test "runner-rootless:rootful 沒有 DOCKER_MIN_API_VERSION 時不建立 user drop-in" {
    run mig
    [ "$status" -eq 0 ]
    [ ! -e "$UDROP" ]
    if calls | grep -q 'systemctl --user restart docker'; then return 1; fi
}

@test "runner-rootless:DOCKER_MIN_API_VERSION 的值不合格式時停下" {
    min_api 'DOCKER_MIN_API_VERSION=1.40;rm'
    run mig
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"DOCKER_MIN_API_VERSION"* ]]
    [ ! -e "$UDROP" ]
    untouched
}

@test "runner-rootless:--dry-run 不寫 DOCKER_MIN_API_VERSION" {
    min_api DOCKER_MIN_API_VERSION=1.40
    run mig --dry-run
    [ "$status" -eq 0 ]
    [ ! -e "$UDROP" ]
}

@test "runner-rootless:check 發現帳號沒設 rootful 的 DOCKER_MIN_API_VERSION 時失敗" {
    mig
    min_api DOCKER_MIN_API_VERSION=1.40
    run s check --dir "$T/runner" --user "$RU"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"DOCKER_MIN_API_VERSION"* ]]
    [ ! -e "$UDROP" ]
}
