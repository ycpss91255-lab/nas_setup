#!/usr/bin/env bats

load helper

not() { ! "$@"; }

PORT=2223

setup() {
    common_setup
    useradd -m -s /bin/bash -G sudo alice
    OLD="Old-$RANDOM$RANDOM-a"
    NEW="New-$RANDOM$RANDOM-b"
    printf 'alice:%s\n' "$OLD" | chpasswd -c SHA512
    ssh-keygen -q -t ed25519 -N '' -C alice-key -f "$T/key"
    O=(--host 127.0.0.1 --port "$PORT" --user alice --key "$T/key" --ssh-option StrictHostKeyChecking=no --ssh-option UserKnownHostsFile=/dev/null)
    install -d -m0700 -o alice -g alice /home/alice/.ssh
    install -m0600 -o alice -g alice "$T/key.pub" /home/alice/.ssh/authorized_keys
    for c in ssh openssl chpasswd; do
        printf '#!/bin/bash\n{ echo "ARGS: $*"; env; } >> %s/log/%s\n/usr/bin/ps -eww -o args >> %s/log/ps\nexec %s "$@"\n' "$T" "$c" "$T" "$(command -v "$c")" > "$T/bin/$c"
        chmod +x "$T/bin/$c"
    done
    if [ -e /etc/sudoers.d/90-alice ]; then cp -a /etc/sudoers.d/90-alice "$T/sudoers-90-alice"; fi
    SETUP_DONE=1
    setup_done
}
teardown() {
    [ "${SETUP_DONE:-}" = 1 ] && [ -n "${T:-}" ] && [ -d "$T" ] || return 0
    [ -f "$T/watch.pid" ] && kill "$(cat "$T/watch.pid")" 2>/dev/null || true
    [ -f "$T/sshd.pid" ] && kill "$(cat "$T/sshd.pid")" 2>/dev/null || true
    userdel -r alice 2>/dev/null || true
    if [ -e "$T/sudoers-90-alice" ]; then cp -a "$T/sudoers-90-alice" /etc/sudoers.d/90-alice; else rm -f /etc/sudoers.d/90-alice; fi
    common_teardown
}
start_sshd() {
    printf 'Port %s\nListenAddress 127.0.0.1\nHostKey /etc/ssh/ssh_host_ed25519_key\nPidFile %s/sshd.pid\nUsePAM no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\n' "$PORT" "$T" > "$T/sshd_config"
    /usr/sbin/sshd -f "$T/sshd_config" 3>&-
    for _ in $(seq 1 20); do [ -s "$T/sshd.pid" ] && break; sleep 0.1; done
}
watch_ps() {
    ( while :; do ps -eww -o args >> "$T/log/ps"; sleep 0.05; done ) 3>&- &
    echo $! > "$T/watch.pid"
}
s() { bash /repo/onboard/admin-password.sh "$@"; }
hash_of() { getent shadow "$1" | cut -d: -f2; }
pw_ok() {
    local h salt; h="$(hash_of "$1")"; salt="$(cut -d'$' -f3 <<< "$h")"
    [ "$(printf '%s\n' "$2" | openssl passwd -6 -salt "$salt" -stdin)" = "$h" ]
}
sudo_ok() { printf '%s\n' "$1" | runuser -u alice -- bash -c 'sudo -k; sudo -S -p "" true' 2>/dev/null; }
leaked() {
    [ -f "$T/watch.pid" ] && { kill "$(cat "$T/watch.pid")" 2>/dev/null; wait "$(cat "$T/watch.pid")" 2>/dev/null; rm -f "$T/watch.pid"; }
    grep -rIlF -f <(printf '%s\n' "$1") "$T/log" /etc /root /home /var /tmp 2>/dev/null | grep -v '^/etc/shadow' || true
}

@test "admin-password:here 從 stdin 讀密碼,passwd -S 是 P,hash 生效" {
    run s here --user alice <<< "$NEW"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(passwd -S alice | awk '{print $2}')" = P ]
    hash_of alice | grep -q '^\$6\$'
    pw_ok alice "$NEW"
    not pw_ok alice "$OLD"
}

@test "admin-password:here 的明碼不出現在命令列參數、環境變數、檔案、ps" {
    watch_ps
    run s here --user alice <<< "$NEW"
    [ "$status" -eq 0 ]
    [ -s "$T/log/openssl" ]
    [ -s "$T/log/chpasswd" ]
    grep -qF 'admin-password.sh here' "$T/log/ps"
    [ -z "$(leaked "$NEW")" ]
}

@test "admin-password:remote 經 ssh stdin 送 hash,新密碼能 sudo、舊的不行" {
    start_sshd
    run s remote "${O[@]}" <<< "$(printf '%s\n%s\n' "$NEW" "$OLD")"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(passwd -S alice | awk '{print $2}')" = P ]
    pw_ok alice "$NEW"
    sudo_ok "$NEW"
    not sudo_ok "$OLD"
}

@test "admin-password:remote 的明碼與 hash 都不在 ssh 參數、遠端指令、環境變數、ps、檔案" {
    start_sshd
    watch_ps
    run s remote "${O[@]}" <<< "$(printf '%s\n%s\n' "$NEW" "$OLD")"
    [ "$status" -eq 0 ]
    [ -s "$T/log/ssh" ]
    grep -q 'ARGS: .*alice@127.0.0.1' "$T/log/ssh"
    grep -q chpasswd "$T/log/ps"
    [ -z "$(leaked "$NEW")" ]
    [ -z "$(leaked "$OLD")" ]
    h="$(hash_of alice)"
    not grep -qF -- "$h" "$T/log/ssh" "$T/log/ps"
}

@test "admin-password:remote 目前的 sudo 密碼錯誤時失敗,密碼不變" {
    start_sshd
    before="$(hash_of alice)"
    run s remote "${O[@]}" <<< "$(printf '%s\n%s\n' "$NEW" "wrong-pass")"
    [ "$status" -ne 0 ]
    [ "$(hash_of alice)" = "$before" ]
}

@test "admin-password:--hash-file 權限不是 600 時拒絕,是 600 時套用" {
    h="$(printf '%s\n' "$NEW" | openssl passwd -6 -stdin)"
    printf '%s\n' "$h" > "$T/hash"; chmod 0644 "$T/hash"
    run s here --user alice --hash-file "$T/hash"
    [ "$status" -ne 0 ]
    pw_ok alice "$OLD"
    chmod 0600 "$T/hash"
    run s here --user alice --hash-file "$T/hash"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(hash_of alice)" = "$h" ]
}

@test "admin-password:--hash-file 內容不是密碼 hash 時拒絕" {
    printf 'plain-text\n' > "$T/hash"; chmod 0600 "$T/hash"
    run s here --user alice --hash-file "$T/hash"
    [ "$status" -ne 0 ]
    pw_ok alice "$OLD"
}

@test "admin-password:空白密碼拒絕" {
    run s here --user alice <<< ""
    [ "$status" -ne 0 ]
    pw_ok alice "$OLD"
}

@test "admin-password:--dry-run 不改密碼" {
    run s here --user alice --dry-run <<< "$NEW"
    [ "$status" -eq 0 ]
    pw_ok alice "$OLD"
}

@test "admin-password:check 沒有密碼時失敗,有密碼時成功" {
    usermod -p '!' alice
    run s check --user alice
    [ "$status" -ne 0 ]
    s here --user alice <<< "$NEW"
    run s check --user alice
    [ "$status" -eq 0 ]
}

@test "admin-password:沒有這個帳號時拒絕" {
    run s here --user nobody-here <<< "$NEW"
    [ "$status" -ne 0 ]
}

@test "admin-password:remote 遠端 sudo 是 NOPASSWD、沒加 --no-sudo-password 時也成功" {
    start_sshd
    printf 'alice ALL=(ALL) NOPASSWD: ALL\n' > /etc/sudoers.d/90-alice; chmod 0440 /etc/sudoers.d/90-alice
    run s remote "${O[@]}" <<< "$(printf '%s\n%s\n' "$NEW" "whatever")"
    echo "$output"
    [ "$status" -eq 0 ]
    pw_ok alice "$NEW"
}

@test "admin-password:remote 加 --hash-file 時 stdin 第一行是目前的 sudo 密碼" {
    start_sshd
    h="$(printf '%s\n' "$NEW" | openssl passwd -6 -stdin)"
    printf '%s\n' "$h" > "$T/hash"; chmod 0600 "$T/hash"
    run s remote "${O[@]}" --hash-file "$T/hash" <<< "$OLD"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(hash_of alice)" = "$h" ]
}

@test "admin-password:setup 跳過時 teardown 不動真實檔案(#259)" {
    printf 'alice ALL=(ALL) ALL\n' > /etc/sudoers.d/90-alice; chmod 0440 /etc/sudoers.d/90-alice
    ( unset T SETUP_DONE; teardown ) || true
    [ -e /etc/sudoers.d/90-alice ]
    id alice
    [ -d /home/alice ]
}

@test "admin-password:--hash-file 的 hash 格式不完整時拒絕" {
    for h in '$6$invalid' '$6$salt$short' '$y$x'; do
        printf '%s\n' "$h" > "$T/hash"; chmod 0600 "$T/hash"
        run s here --user alice --hash-file "$T/hash"
        echo "$h -> $status"
        [ "$status" -ne 0 ]
    done
    pw_ok alice "$OLD"
}

@test "admin-password:用 sudo 執行時,--hash-file 可以是執行 sudo 的人自己的檔案" {
    h="$(printf '%s\n' "$NEW" | openssl passwd -6 -stdin)"
    printf '%s\n' "$h" > "$T/hash"; chmod 0600 "$T/hash"; chown alice "$T/hash"
    SUDO_UID="$(id -u alice)" run s here --user alice --hash-file "$T/hash"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(hash_of alice)" = "$h" ]
    useradd -m bob-x
    SUDO_UID="$(id -u bob-x)" run s here --user alice --hash-file "$T/hash"
    userdel -r bob-x
    [ "$status" -ne 0 ]
}

many() {
    local h
    mkdir "$T/pw"
    for h in "$@"; do printf '%s' "$OLD" > "$T/pw/$h"; done
    { printf '#!/bin/bash\n'
      cat <<'STUB'
printf '%s\n' "$*" >> "$T/log/ssh-args"
env >> "$T/log/ssh-env"
host=""
while [ $# -gt 0 ]; do
    case "$1" in -o|-l|-i|-p) shift 2 ;; -*) shift ;; *) if [ -z "$host" ]; then host="${1#*@}"; shift; else break; fi ;; esac
done
cmd="$*"
echo "$(date +%s%N) $host" >> "$T/log/order"
[ "$host" != down ] || exit 255
f="$T/pw/$host"; meet="$host"
case "$cmd" in
    *"getent shadow"*)
        IFS= read -r p; IFS= read -r h
        [ ! -e "$T/reject-$host" ] || exit 1
        if [ -e "$T/nopw-$host" ]; then [ "${h#*:}" = "$(cat "$f.hash")" ] && echo hash
        else [ "$p" = "$(cat "$f")" ] && echo sudo; fi ;;
    *MH-ASKED*)
        IFS= read -r p; echo "$host" >> "$T/log/tried"
        [ -e "$T/nopw-$host" ] && exit 0
        printf MH-ASKED >&2
        [ "$p" = "$(cat "$f")" ] ;;
    *chpasswd*)
STUB
      echo 'if [ "$host" != h1 ]; then'; meet_code; echo fi
      cat <<'STUB'
        IFS= read -r p; IFS= read -r h; h="${h:-$p}"
        [ -e "$T/nopw-$host" ] || [ "$p" = "$(cat "$f")" ] || { echo "$host" >> "$T/log/tried"; exit 3; }
        printf '%s' "${h#*:}" > "$f.hash"
        cat "$T/new" > "$f"
        [ ! -e "$T/hang-$host" ] || { : > "$T/started"; exec sleep 60; } ;;
    "passwd -S") echo "alice P" ;;
    *"sudo -S"*) IFS= read -r p; [ ! -e "$T/reject-$host" ] && [ "$p" = "$(cat "$f")" ] ;;
esac
STUB
    } > "$T/bin/ssh"
    chmod +x "$T/bin/ssh"
    printf '%s' "$NEW" > "$T/new"
}
m() { s remote --user alice --key "$T/key" "$@"; }
both() { printf '%s\n%s\n' "$NEW" "${1:-$OLD}"; }

@test "admin-password 多台:先一台,通過後其他台同時改,明碼不在參數與環境變數" {
    many h1 h2 h3 h4 h5
    mkdir "$T/meet"
    export PW=x HASH=x SUDO_PW=x mh_password=x password=x
    run m --host h1,h2,h3 --host h4,h5 <<< "$(both)"
    echo "$output"
    [ "$status" -eq 0 ]
    [ -e "$T/overlap" ]
    for h in h1 h2 h3 h4 h5; do [ "$(cat "$T/pw/$h")" = "$NEW" ]; done
    [[ "$output" == *"成功 5 台"* ]]
    not grep -qF -e "$NEW" -e "$OLD" "$T/log/ssh-args" "$T/log/ssh-env"
    not grep -rqF -e "$NEW" -e "$OLD" "$T/state"
}

@test "admin-password 多台:連不上的略過,其他照做,列出重跑指令" {
    many h1 h2
    run m --host down,h1,h2 <<< "$(both)"
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(cat "$T/pw/h1")$(cat "$T/pw/h2")" = "$NEW$NEW" ]
    [ "$(cat "$(retry_list "$output")")" = down ]
}

@test "admin-password 多台:sudo 密碼錯誤只試一台,都不改;免密碼的第一台不算確認過" {
    many h1 h2 h3
    touch "$T/nopw-h1"
    run m --host h1,h2,h3 <<< "$(both wrong)"
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(tr '\n' ' ' < "$T/log/tried")" = 'h1 h2 ' ]
    for h in h1 h2 h3; do [ "$(cat "$T/pw/$h")" = "$OLD" ]; done
}

@test "admin-password 多台:確認密碼時連不上的主機在總表列為連不上" {
    many h1 h2
    run m --host down,h1,h2 <<< "$(both wrong)"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"down "*連不上* ]]
    [[ "$output" == *"失敗 2 台，未執行 1 台"* ]]
}

@test "admin-password 多台:主機 sudo 免密碼時用 hash 確認新密碼,對不上就停" {
    many h1 h2
    touch "$T/nopw-h1" "$T/nopw-h2"
    run m --host h1,h2 --no-sudo-password <<< "$NEW"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *hash* ]]
    not grep -q '新密碼可以 sudo' <<< "$output"
    touch "$T/reject-h1"
    printf '%s' "$OLD" > "$T/pw/h2"
    run m --host h1,h2 --no-sudo-password <<< "$NEW"
    [ "$status" -eq 1 ]
    [ "$(cat "$T/pw/h2")" = "$OLD" ]
}

@test "admin-password 多台:真的 sshd 與 sudo,要密碼和免密碼都能確認新密碼" {
    start_sshd
    run s remote "${O[@]}" --host down.invalid <<< "$(both)"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"新密碼可以 sudo"* ]]
    pw_ok alice "$NEW"
    echo 'alice ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/90-alice
    chmod 440 /etc/sudoers.d/90-alice
    run s remote "${O[@]}" --host localhost --no-sudo-password <<< "$OLD"
    echo "$output"
    [[ "$output" == *"hash 和新密碼一致"* ]]
    pw_ok alice "$OLD"
}

@test "admin-password:--jobs 不合法時不連線" {
    run s remote "${O[@]}" --jobs 0 <<< "$(both)"
    [ "$status" -eq 1 ]
    [[ "$output" == *--jobs* ]]
}

@test "admin-password 多台:某台密碼不同時停止派工,其他沒試過的不再試" {
    many h1 h2 h3
    printf other > "$T/pw/h2"
    run m --host h1,h2,h3 <<< "$(both)"
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(cat "$T/pw/h1")" = "$NEW" ]
    [ "$(cat "$T/pw/h3")" = "$OLD" ]
    [[ "$output" == *"h2 "*密碼錯誤* ]]
}

@test "admin-password 多台:第一台新密碼不能 sudo 時其他台不改" {
    many h1 h2
    touch "$T/reject-h1"
    run m --host h1,h2 <<< "$(both)"
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(cat "$T/pw/h2")" = "$OLD" ]
}

@test "admin-password 多台:--hash-file 拒絕,不連線" {
    many h1 h2
    printf '%s\n' "$NEW" | openssl passwd -6 -stdin > "$T/hash"; chmod 600 "$T/hash"
    run m --host h1,h2 --hash-file "$T/hash" <<< "$OLD"
    [ "$status" -eq 1 ]
    [[ "$output" == *"--hash-file"* ]]
    [ ! -e "$T/log/order" ]
}

@test "admin-password 多台:中斷時停下,提醒先確認密碼" {
    many h1 h2
    touch "$T/hang-h1"
    both > "$T/in"
    setsid bash /repo/onboard/admin-password.sh remote --user alice --key "$T/key" --host h1,h2 < "$T/in" > "$T/out" 2>&1 3>&- &
    p=$!
    await "$T/started"
    kill -TERM "$p"
    rc=0; wait "$p" || rc=$?
    cat "$T/out"
    [ "$rc" -eq 143 ]
    grep -q 'h1 在途中被中斷' "$T/out"
    [ "$(cat "$T/pw/h2")" = "$OLD" ]
}

@test "admin-password 多台:check 每台各自列出" {
    many h1 h2
    run s check --user alice --key "$T/key" --host h1,h2
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(grep -c '有密碼' <<< "$output")" -eq 2 ]
}
