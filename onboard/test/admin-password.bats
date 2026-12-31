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
