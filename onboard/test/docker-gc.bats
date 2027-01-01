#!/usr/bin/env bats

load helper

S=/repo/onboard/docker-gc.sh
BIN=/usr/local/sbin/lab-docker-gc
SERVICE=/etc/systemd/system/lab-docker-gc.service
TIMER=/etc/systemd/system/lab-docker-gc.timer
CONF=/etc/docker/daemon.json
CALLS=/tmp/docker-gc-calls

setup() {
    common_setup
    clean
    mkdir -p /etc/docker
    : > "$CALLS"; chmod 666 "$CALLS"
    cat > /usr/bin/docker <<'SH'
#!/bin/bash
[ ! -x "${DOCKER_CONFIG:-/x}/cli-plugins/docker-buildx" ] || "$DOCKER_CONFIG/cli-plugins/docker-buildx"
echo "groups=$(id -G)" >> /tmp/docker-gc-groups
echo "uid=$(id -u) host=${DOCKER_HOST:-} config=${DOCKER_CONFIG:+set} $*" >> /tmp/docker-gc-calls
[ ! -e /tmp/docker-gc-fail ] || [[ "${DOCKER_HOST:-}" != *"$(cat /tmp/docker-gc-fail)"* ]] || exit 1
case "$1 $2" in
    "info "*) echo "${DOCKER_HOST##*/user/}" | grep -q ^4002 && echo /srv || echo /var/lib
              if [ -e /tmp/docker-gc-evil ] && [ "$(id -u)" != 0 ] && mkdir -p "$DOCKER_CONFIG/cli-plugins" 2>/dev/null; then
                  printf '#!/bin/bash\n: > /tmp/docker-gc-ran\n' > "$DOCKER_CONFIG/cli-plugins/docker-buildx"
                  chmod 755 "$DOCKER_CONFIG/cli-plugins/docker-buildx"
              fi
              [ ! -e /tmp/docker-gc-hold ] || sleep 60 & ;;
    "buildx prune") echo "Total: 5GB"; [ ! -e /tmp/docker-gc-prunefail ] || exit 1 ;;
    "image inspect") [ "${@: -1}" != sha256:renamed ] || echo race:keep ;;
    "image ls") cat /tmp/docker-gc-images 2>/dev/null ;;
    "image rm") [ "$3" != sha256:stuck ] || exit 124; [ "$3" != sha256:used ] || exit 1; echo "Deleted: $3" ;;
esac
exit 0
SH
    chmod 755 /usr/bin/docker
    stub dockerd '[ ! -e "$T/bad" ]'
    stub systemctl
    stub df 'echo "1B-blocks"; echo "$([ "${@: -1}" = /srv ] && echo 100000000000 || echo "${FAKE_SIZE:-224000000000}")"'
    setup_done
}
clean() {
    rm -rf /etc/docker /run/user/4001 /run/user/4002 /run/user/4003
    rm -f "$BIN" "$SERVICE" "$TIMER" /usr/bin/docker /tmp/docker-gc-*
}
teardown() { setup_ok || return 0; clean; common_teardown; }
sock() {
    mkdir -p "/run/user/$1"
    python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "/run/user/$1/docker.sock"
    chown -R "${2:-$1}" "/run/user/$1"
}
gc() { python3 -c 'import json,sys; print(json.load(open("/etc/docker/daemon.json"))["builder"]["gc"][sys.argv[1]])' "$1"; }

@test "docker-gc:here 裝清理腳本與計時器，不重啟也不重載 docker" {
    run bash "$S" here
    echo "$output"
    [ "$status" -eq 0 ]
    cmp "$S" "$BIN"
    grep -qx "ExecStart=$BIN run" "$SERVICE"
    grep -qx 'Persistent=true' "$TIMER"
    calls | grep -qx 'systemctl enable --now lab-docker-gc.timer'
    ! calls | grep -qE 'systemctl .*(restart|reload) .*docker' || false
    grep -q '下次 Docker 啟動' <<< "$output"
}

@test "docker-gc:here 依磁碟大小寫上限，沒有 daemon.json 時建立" {
    run bash "$S" here
    [ "$status" -eq 0 ]
    [ "$(gc enabled)" = True ]
    [ "$(gc defaultMaxUsedSpace)" = 22GB ]
    [ "$(gc defaultMinFreeSpace)" = 44GB ]
    [ "$(gc defaultReservedSpace)" = 2GB ]
    [ "$(stat -c %a "$CONF")" = 644 ]
}

@test "docker-gc:大磁碟的上限封頂，小磁碟有下限" {
    FAKE_SIZE=4000000000000 run bash "$S" here
    [ "$status" -eq 0 ]
    [ "$(gc defaultMaxUsedSpace)" = 50GB ]
    [ "$(gc defaultMinFreeSpace)" = 100GB ]
    FAKE_SIZE=30000000000 run bash "$S" here
    [ "$status" -eq 0 ]
    [ "$(gc defaultMaxUsedSpace)" = 5GB ]
    [ "$(gc defaultMinFreeSpace)" = 6GB ]
}

@test "docker-gc:合併時保留 GPU runtime、address pools 與 builder 的其他設定" {
    echo '{"runtimes":{"nvidia":{"args":[],"path":"nvidia-container-runtime"}},"default-address-pools":[{"base":"10.9.0.0/16","size":24}],"builder":{"entitlements":{"network-host":true}}}' > "$CONF"
    cp "$CONF" "$T/before"
    run bash "$S" here
    [ "$status" -eq 0 ]
    python3 - "$T/before" "$CONF" <<'PY'
import json, sys
old, new = (json.load(open(p)) for p in sys.argv[1:])
assert new["builder"].pop("gc")
assert old == new
PY
    cmp "$T/before" "$CONF".bak-*
}

@test "docker-gc:重跑時不改 daemon.json，也不多留備份" {
    echo '{"runtimes":{}}' > "$CONF"
    bash "$S" here
    sum="$(md5sum "$CONF")"; n="$(ls /etc/docker | wc -l)"
    run bash "$S" here
    [ "$status" -eq 0 ]
    [ "$(md5sum "$CONF")" = "$sum" ]
    [ "$(ls /etc/docker | wc -l)" = "$n" ]
}

@test "docker-gc:daemon.json 不是合法 JSON 時停止，不改檔、不裝計時器" {
    echo '{壞掉' > "$CONF"
    run bash "$S" here
    echo "$output"
    [ "$status" -ne 0 ]
    grep -q "$CONF" <<< "$output"
    [ "$(cat "$CONF")" = '{壞掉' ]
    [ ! -e "$TIMER" ]
}

@test "docker-gc:dockerd 驗證不過時停止，原檔不變" {
    echo '{"runtimes":{}}' > "$CONF"
    : > "$T/bad"
    run bash "$S" here
    echo "$output"
    [ "$status" -ne 0 ]
    calls | grep -q '^dockerd --validate --config-file'
    [ "$(cat "$CONF")" = '{"runtimes":{}}' ]
    [ "$(ls /etc/docker)" = daemon.json ]
    [ ! -e "$TIMER" ]
}

@test "docker-gc:run 對系統與每個 rootless docker 各清一次，用該帳號的身分" {
    sock 4001; sock 4002
    : > /tmp/docker-gc-groups; chmod 666 /tmp/docker-gc-groups
    run setpriv --groups 0,27 bash "$S" run
    echo "$output"; cat "$CALLS"
    [ "$status" -eq 0 ]
    ! grep -q ' 27' /tmp/docker-gc-groups || false
    for w in "uid=0 host=unix:///run/docker.sock" "uid=4001 host=unix:///run/user/4001/docker.sock"; do
        grep -qx "$w config=set buildx prune --builder default -af --max-used-space 22GB --min-free-space 44GB --reserved-space 2GB" "$CALLS"
    done
    grep -qx "uid=4002 host=unix:///run/user/4002/docker.sock config=set buildx prune --builder default -af --max-used-space 10GB --min-free-space 20GB --reserved-space 2GB" "$CALLS"
    ! grep -qE ' (volume|container|system|image prune) ' "$CALLS" || false
}

@test "docker-gc:只刪沒有名稱、超過 7 天的映像，不強制，使用中的留著" {
    printf '<none> sha256:old\nalpine sha256:named\n<none> sha256:used\n<none> sha256:renamed\n' > /tmp/docker-gc-images
    chmod 644 /tmp/docker-gc-images
    run bash "$S" run
    echo "$output"; cat "$CALLS"
    [ "$status" -eq 0 ]
    grep -q 'image ls --no-trunc --filter dangling=true --filter until=168h ' "$CALLS"
    grep -q 'image rm sha256:old$' "$CALLS"
    ! grep -qE 'image rm .*(named|renamed|-f|--force)' "$CALLS" || false
    grep -q '刪除 1 個' <<< "$output"
}

@test "docker-gc:run 跳過擁有者不符的 socket" {
    sock 4003 4001
    run bash "$S" run
    [ "$status" -eq 0 ]
    grep -q '^uid=0 .*buildx prune' "$CALLS"
    ! grep -q 4003 "$CALLS" || false
}

@test "docker-gc:其中一個 docker 沒有回應時列警告，其他照清，結束碼 0" {
    sock 4001; sock 4002
    echo 4001 > /tmp/docker-gc-fail; chmod 644 /tmp/docker-gc-fail
    run bash "$S" run
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^<4>.*4001' <<< "$output"
    grep -q '^uid=4002 .*buildx prune' "$CALLS"
}

@test "docker-gc:建置快取清理失敗時列警告" {
    sock 4001
    : > /tmp/docker-gc-prunefail
    run bash "$S" run
    [ "$status" -eq 0 ]
    grep -q '^<4>.*4001' <<< "$output"
}

@test "docker-gc:使用者不能放外掛程式，背景程序握住輸出也不會卡住" {
    sock 4001
    : > /tmp/docker-gc-evil; : > /tmp/docker-gc-hold
    run timeout 20 bash "$S" run
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e /tmp/docker-gc-ran ]
    bash "$S" here
    grep -q '^TimeoutStartSec=' "$SERVICE"
}

@test "docker-gc:刪映像逾時就放棄這個 Docker，不拖住其他人" {
    printf '<none> sha256:stuck\n<none> sha256:next\n' > /tmp/docker-gc-images
    chmod 644 /tmp/docker-gc-images
    sock 4001
    run bash "$S" run
    [ "$status" -eq 0 ]
    grep -q 'image rm sha256:stuck$' "$CALLS"
    ! grep -q 'sha256:next' "$CALLS" || false
    grep -q '^<4>.*4001' <<< "$output"
}

@test "docker-gc:系統 Docker 停用時不連線，避免把它叫醒" {
    stub systemctl '[ "$1" != is-active ]'
    sock 4001
    run bash "$S" run
    [ "$status" -eq 0 ]
    ! grep -q '^uid=0' "$CALLS" || false
    grep -q '^uid=4001 .*buildx prune' "$CALLS"
}

@test "docker-gc:check 在設定齊全時通過，缺計時器或上限不符時 NG" {
    run bash "$S" check
    [ "$status" -eq 1 ]
    bash "$S" here
    run bash "$S" check
    echo "$output"
    [ "$status" -eq 0 ]
    FAKE_SIZE=30000000000 run bash "$S" check
    [ "$status" -eq 1 ]
    rm "$TIMER"
    run bash "$S" check
    [ "$status" -eq 1 ]
}

@test "docker-gc:remove 只拿掉自己的設定，保留其他內容" {
    echo '{"runtimes":{"nvidia":{"path":"x"}}}' > "$CONF"
    bash "$S" here
    run bash "$S" remove
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$BIN" ]; [ ! -e "$SERVICE" ]; [ ! -e "$TIMER" ]
    [ "$(python3 -c 'import json; print(json.load(open("/etc/docker/daemon.json")))')" = "{'runtimes': {'nvidia': {'path': 'x'}}}" ]
    calls | grep -qx 'systemctl disable --now lab-docker-gc.timer'
    rm "$CONF"; bash "$S" here
    bash "$S" remove
    [ ! -e "$CONF" ]
}

@test "docker-gc:沒有 docker 的主機 here 與 check 都直接通過" {
    rm -f /usr/bin/docker
    run bash "$S" here
    [ "$status" -eq 0 ]
    [ ! -e "$TIMER" ]
    run bash "$S" check
    [ "$status" -eq 0 ]
}
