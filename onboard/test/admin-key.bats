#!/usr/bin/env bats

load helper

not() { ! "$@"; }

PORT=2222
AK=/home/alice/.ssh/authorized_keys

setup() {
    common_setup
    useradd -m -s /bin/bash alice
    usermod -p '*' alice
    ssh-keygen -q -t ed25519 -N '' -C old-key -f "$T/old"
    ssh-keygen -q -t ed25519 -N '' -C new-key -f "$T/new"
    ssh-keygen -q -t ed25519 -N '' -C other-key -f "$T/other"
    install -d -m0700 -o alice -g alice /home/alice/.ssh
    cat "$T/old.pub" "$T/other.pub" > "$AK"
    chown alice:alice "$AK"; chmod 0600 "$AK"
    if [ -e /root/.ssh/config ]; then cp -a /root/.ssh/config "$T/root-ssh-config"; fi
    start_sshd
    SETUP_DONE=1
    setup_done
}
teardown() {
    [ "${SETUP_DONE:-}" = 1 ] && [ -n "${T:-}" ] && [ -d "$T" ] || return 0
    [ -S "$T/cm" ] && ssh -S "$T/cm" -O exit host-a 2>/dev/null || true
    [ -f "$T/sshd.pid" ] && kill "$(cat "$T/sshd.pid")" 2>/dev/null || true
    for p in "$T"/h*.pid; do [ -f "$p" ] && kill "$(cat "$p")" 2>/dev/null || true; done
    userdel -r alice 2>/dev/null || true
    if [ -e "$T/root-ssh-config" ]; then cp -a "$T/root-ssh-config" /root/.ssh/config; else rm -f /root/.ssh/config; fi
    common_teardown
}
start_sshd() {
    [ -f "$T/sshd.pid" ] && { kill "$(cat "$T/sshd.pid")"; sleep 0.3; }
    printf 'Port %s\nListenAddress 127.0.0.1\nHostKey /etc/ssh/ssh_host_ed25519_key\nPidFile %s/sshd.pid\nUsePAM no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nAuthorizedKeysFile .ssh/authorized_keys\n%s\n' \
        "$PORT" "$T" "${1:-}" > "$T/sshd_config"
    /usr/sbin/sshd -f "$T/sshd_config"
    for _ in $(seq 1 20); do [ -s "$T/sshd.pid" ] && break; sleep 0.1; done
}
O=(--host 127.0.0.1 --port "$PORT" --user alice --ssh-option StrictHostKeyChecking=no --ssh-option UserKnownHostsFile=/dev/null)
s() { bash /repo/onboard/admin-key.sh "$@"; }
rotate() { s rotate "${O[@]}" --old-key "$T/old" --new-key "$T/new" "$@"; }
login() { ssh -n -p "$PORT" -o BatchMode=yes -o IdentitiesOnly=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -i "$1" alice@127.0.0.1 true; }
body() { cut -d' ' -f2 "$1"; }

@test "admin-key:測試環境的 sshd 用舊 key 可以登入" {
    login "$T/old"
    not login "$T/new"
}

@test "admin-key:rotate 加入新 key、確認能登入後移除舊 key,其他 key 保留" {
    run rotate
    echo "$output"
    [ "$status" -eq 0 ]
    login "$T/new"
    not login "$T/old"
    not grep -qF "$(body "$T/old.pub")" "$AK"
    grep -qF "$(body "$T/new.pub")" "$AK"
    grep -qF "$(body "$T/other.pub")" "$AK"
    [ "$(stat -c '%a %U' "$AK")" = "600 alice" ]
}

@test "admin-key:rotate 前備份 authorized_keys" {
    run rotate
    [ "$status" -eq 0 ]
    grep -qF "$(body "$T/old.pub")" "$AK.bak-$(date +%Y%m%d)"
}

@test "admin-key:新 key 實際登入不了時不刪任何 key,結束碼非零" {
    ssh-keygen -q -t ed25519 -N '' -C wrong -f "$T/wrong"
    cp "$T/wrong.pub" "$T/new.pub"
    run rotate
    echo "$output"
    [ "$status" -ne 0 ]
    grep -qF "$(body "$T/old.pub")" "$AK"
    grep -qF "$(body "$T/other.pub")" "$AK"
    login "$T/old"
}

@test "admin-key:sshd 不接受新 key 的類型時不刪舊 key" {
    ssh-keygen -q -t rsa -b 2048 -N '' -C new-rsa -f "$T/rsa"
    start_sshd 'PubkeyAcceptedAlgorithms ssh-ed25519'
    run s rotate "${O[@]}" --old-key "$T/old" --new-key "$T/rsa"
    echo "$output"
    [ "$status" -ne 0 ]
    grep -qF "$(body "$T/old.pub")" "$AK"
    login "$T/old"
}

@test "admin-key:舊 key 登入不了時停止,不改 authorized_keys" {
    ssh-keygen -q -t ed25519 -N '' -C stranger -f "$T/stranger"
    cp -a "$AK" "$T/ak.before"
    run s rotate "${O[@]}" --old-key "$T/stranger" --new-key "$T/new"
    [ "$status" -ne 0 ]
    cmp "$AK" "$T/ak.before"
}

@test "admin-key:可以重複執行" {
    rotate
    run rotate
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(grep -cF "$(body "$T/new.pub")" "$AK")" -eq 1 ]
    not grep -qF "$(body "$T/old.pub")" "$AK"
}

@test "admin-key:--dry-run 不改 authorized_keys" {
    cp -a "$AK" "$T/ak.before"
    run rotate --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    cmp "$AK" "$T/ak.before"
}

@test "admin-key:新舊 key 相同時拒絕" {
    run s rotate "${O[@]}" --old-key "$T/old" --new-key "$T/old"
    [ "$status" -ne 0 ]
    grep -qF "$(body "$T/old.pub")" "$AK"
}

@test "admin-key:check 列出指紋,--expect 確認只剩指定的 key" {
    fp_old="$(ssh-keygen -lf "$T/old.pub" | awk '{print $2}')"
    run s check "${O[@]}" --key "$T/old"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"$fp_old"* ]]
    run s check "${O[@]}" --key "$T/old" --expect "$T/old.pub"
    [ "$status" -ne 0 ]
    run s check "${O[@]}" --key "$T/old" --expect "$T/old.pub" --expect "$T/other.pub"
    [ "$status" -eq 0 ]
    rotate
    run s check "${O[@]}" --key "$T/new" --expect "$T/new.pub" --expect "$T/other.pub"
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "admin-key:參數不完整時拒絕" {
    run s rotate --host 127.0.0.1 --user alice --old-key "$T/old"
    [ "$status" -ne 0 ]
    run s rotate "${O[@]}" --old-key "$T/old" --new-key "$T/missing"
    [ "$status" -ne 0 ]
}

@test "admin-key:ssh config 對主機設了舊 key 時,新 key 登入不了不能誤判成功" {
    mkdir -p /root/.ssh
    printf 'Host 127.0.0.1\n    IdentityFile %s/old\n' "$T" > /root/.ssh/config
    ssh-keygen -q -t ed25519 -N '' -C wrong -f "$T/wrong"
    cp "$T/wrong.pub" "$T/new.pub"
    run rotate
    echo "$output"
    [ "$status" -ne 0 ]
    grep -qF "$(body "$T/old.pub")" "$AK"
    login "$T/old"
}

@test "admin-key:ssh config 的主機別名可以用,設定裡的舊 key 不會被拿來移除舊 key" {
    mkdir -p /root/.ssh
    printf 'Host host-a\n    HostName 127.0.0.1\n    Port %s\n    IdentityFile %s/old\n    StrictHostKeyChecking no\n    UserKnownHostsFile /dev/null\n' "$PORT" "$T" > /root/.ssh/config
    run s rotate --host host-a --user alice --old-key "$T/old" --new-key "$T/new"
    echo "$output"
    [ "$status" -eq 0 ]
    not grep -qF "$(body "$T/old.pub")" "$AK"
    run s check --host host-a --user alice --key "$T/new" --expect "$T/new.pub" --expect "$T/other.pub"
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "admin-key:setup 跳過時 teardown 不動真實檔案(#259)" {
    mkdir -p /root/.ssh
    printf 'Host sentinel\n' > /root/.ssh/config
    ( unset T SETUP_DONE; teardown ) || true
    [ "$(cat /root/.ssh/config)" = 'Host sentinel' ]
    id alice
    [ -s "$AK" ]
}

@test "admin-key:authorized_keys 最後一行沒有換行時也能正確加入與移除" {
    printf '%s' "$(cut -d' ' -f1,2 "$T/old.pub")" > "$AK"
    run rotate
    echo "$output"; cat "$AK"
    [ "$status" -eq 0 ]
    login "$T/new"
    not login "$T/old"
    [ "$(grep -c . "$AK")" -eq 1 ]
}

@test "admin-key:移除舊 key 時用新檔案整個取代 authorized_keys" {
    ino="$(stat -c %i "$AK")"
    run rotate
    [ "$status" -eq 0 ]
    [ "$(stat -c %i "$AK")" != "$ino" ]
    [ "$(stat -c '%a %U' "$AK")" = "600 alice" ]
}

@test "admin-key:新 key 登入不了時，這次加進去的新公鑰會拿掉" {
    ssh-keygen -q -t ed25519 -N '' -C wrong -f "$T/wrong"
    cp "$T/wrong.pub" "$T/new.pub"
    run rotate
    echo "$output"
    [ "$status" -ne 0 ]
    not grep -qF "$(body "$T/wrong.pub")" "$AK"
    grep -qF "$(body "$T/old.pub")" "$AK"
    login "$T/old"
}

ssh_cfg() {
    mkdir -p /root/.ssh
    printf 'Host jump\n    HostName 127.0.0.1\n    Port %s\n    User alice\n    IdentityFile %s/other\n    IdentitiesOnly yes\nHost host-a\n    HostName 127.0.0.1\n    Port %s\n%s\nHost *\n    StrictHostKeyChecking no\n    UserKnownHostsFile /dev/null\n' "$PORT" "$T" "$PORT" "$1" > /root/.ssh/config
}

@test "admin-key:ssh config 的 ProxyJump 可以用" {
    ssh_cfg '    ProxyJump jump'
    run s rotate --host host-a --user alice --old-key "$T/old" --new-key "$T/new"
    echo "$output"
    [ "$status" -eq 0 ]
    not grep -qF "$(body "$T/old.pub")" "$AK"
}

@test "admin-key:ssh config 開了 ControlMaster、已有連線時照樣實際用 key 登入" {
    ssh_cfg "$(printf '    ControlMaster auto\n    ControlPath %s/cm\n    ControlPersist 60' "$T")"
    ssh -fN -i "$T/old" -o IdentitiesOnly=yes alice@host-a 3>&-
    [ -S "$T/cm" ]
    run s rotate --host host-a --user alice --old-key "$T/old" --new-key "$T/new"
    echo "$output"
    [ "$status" -eq 0 ]
    not grep -qF "$(body "$T/old.pub")" "$AK"
}

many() {
    local i d
    mkdir -p /root/.ssh
    : > /root/.ssh/config
    for i in "$@"; do
        d="/home/alice/h$i"
        install -d -m0700 -o alice -g alice "$d" "$d/.ssh"
        install -m0600 -o alice -g alice "$AK" "$d/.ssh/authorized_keys"
        printf 'Port %s\nListenAddress 127.0.0.1\nHostKey /etc/ssh/ssh_host_ed25519_key\nPidFile %s/h%s.pid\nUsePAM no\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nAuthorizedKeysFile %s/.ssh/authorized_keys\nSetEnv HOME=%s\n' \
            "$((2300+i))" "$T" "$i" "$d" "$d" > "$T/h$i.conf"
        /usr/sbin/sshd -f "$T/h$i.conf" 3>&-
        printf 'Host h%s\n    HostName 127.0.0.1\n    Port %s\n' "$i" "$((2300+i))" >> /root/.ssh/config
        await "$T/h$i.pid"
    done
    printf 'Host down\n    HostName 127.0.0.1\n    Port 2399\nHost *\n    StrictHostKeyChecking no\n    UserKnownHostsFile /dev/null\n' >> /root/.ssh/config
    { printf '#!/bin/bash\nfor a in "$@"; do case "$a" in alice@h*) meet="${a#alice@}" ;; esac; done\n'
      echo 'change=read; [[ "$*" != *"bash -s -- "* ]] || change=change'
      echo 'if [ -e "$T/hang-$meet" ] && [ ! -e "$T/started" ] && grep -q " $meet change$" "$T/log/order"; then : > "$T/started"; exec sleep 60; fi'
      echo 'if [ -e "$T/back-$meet" ] && [[ "$*" == *"-i $T/old "* ]]; then if [ -e "$T/back-seen" ]; then cat "$T/old.pub" >> "/home/alice/$meet/.ssh/authorized_keys"; rm "$T/back-$meet"; fi; : > "$T/back-seen"; fi'
      printf 'echo "$(date +%%s%%N) $meet $change" >> "$T/log/order"\n'
      echo 'if [ -e "$T/lost-$meet" ] && [[ "$*" == *"-i $T/old "* ]] && [ "$(grep -c " $meet change$" "$T/log/order")" -ge 2 ]; then cat "$T/lost-$meet" >&2; exit 255; fi'
      echo 'if [ -e "$T/refuse-$meet" ] && [[ "$*" == *"-i $T/new "* ]]; then echo "Permission denied (publickey)." >&2; exit 255; fi'
      echo 'if [ "$change" = change ] && [ "$meet" != h1 ]; then'; meet_code; echo fi
      echo 'exec /usr/bin/ssh "$@"'; } > "$T/bin/ssh"
    chmod +x "$T/bin/ssh"
}
ak() { cat "/home/alice/h$1/.ssh/authorized_keys"; }
m() { s rotate --user alice --old-key "$T/old" --new-key "$T/new" "$@"; }

@test "admin-key 多台:先一台,通過後其他台同時換" {
    many 1 2 3 4 5
    mkdir "$T/meet"
    run m --host h1,h2 --host h3 --host h4,h5
    echo "$output"
    [ "$status" -eq 0 ]
    [ -e "$T/overlap" ]
    for i in 1 2 3 4 5; do
        ak "$i" | grep -qF "$(body "$T/new.pub")"
        not grep -qF "$(body "$T/old.pub")" "/home/alice/h$i/.ssh/authorized_keys"
    done
    [ "$(awk '$2=="h1"{t=$1} END{print t}' "$T/log/order")" -lt "$(awk '$2!="h1" && $3=="change"{print $1; exit}' "$T/log/order")" ]
    [[ "$output" == *"成功 5 台"* ]]
}

@test "admin-key 多台:連不上的略過,其他照做,列出重跑指令" {
    many 1 2
    printf 'down\nh1\nx2 h2\n' > "$T/list"
    run m --hosts-file "$T/list"
    echo "$output"
    [ "$status" -eq 1 ]
    ak 1 | grep -qF "$(body "$T/new.pub")"
    ak 2 | grep -qF "$(body "$T/new.pub")"
    [[ "$output" == *"down "*連不上* ]]
    [ "$(cat "$(retry_list "$output")")" = down ]
}

@test "admin-key 多台:第一台新 key 登入不了時拿掉新公鑰,其他台不動" {
    many 1 2 3
    ssh-keygen -q -t ed25519 -N '' -C wrong -f "$T/wrong"
    cp "$T/wrong.pub" "$T/new.pub"
    run m --host h1,h2,h3
    echo "$output"
    [ "$status" -eq 1 ]
    for i in 1 2 3; do cmp "/home/alice/h$i/.ssh/authorized_keys" "$AK"; done
    [[ "$output" == *"未執行 2 台"* ]]
}

@test "admin-key 多台:check 列出每台結果" {
    many 1 2
    run s check --host h1,h2 --user alice --key "$T/old" --expect "$T/old.pub" --expect "$T/other.pub"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"== h1"*"== h2"* ]]
}

@test "admin-key 多台:第一台早就換好時不算先試過,下一台失敗就停" {
    many 1 2 3 4 5
    bash /repo/onboard/admin-key.sh rotate --user alice --old-key "$T/old" --new-key "$T/new" --host h1
    touch "$T/refuse-h2"
    run m --host h1,h2,h3,h4,h5
    echo "$output"
    [ "$status" -eq 1 ]
    for i in 2 3 4 5; do cmp "/home/alice/h$i/.ssh/authorized_keys" "$AK"; done
}

@test "admin-key 多台:確認舊 key 失效時斷線不算通過,其他台不動" {
    many 1 2 3
    echo 'Connection timed out' > "$T/lost-h1"
    run m --host h1,h2
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"無法確認舊 key 已失效"* ]]
    cmp /home/alice/h2/.ssh/authorized_keys "$AK"
    printf 'jump: Permission denied (publickey).\nConnection closed by UNKNOWN port 65535\n' > "$T/lost-h2"
    run m --host h2,h3
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"無法確認舊 key 已失效"* ]]
}

@test "admin-key 多台:檢查時已換好,之後舊 key 又能登入的主機不動" {
    many 1 2
    bash /repo/onboard/admin-key.sh rotate --user alice --old-key "$T/old" --new-key "$T/new" --host h1
    bash /repo/onboard/admin-key.sh rotate --user alice --old-key "$T/old" --new-key "$T/new" --host h2
    : > "$T/log/order"
    touch "$T/back-h2"
    run m --host h1,h2
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"可能有人同時在換,沒有修改"* ]]
    grep -qF "$(body "$T/old.pub")" /home/alice/h2/.ssh/authorized_keys
    [ "$(grep -c ' h2 change$' "$T/log/order" || true)" -eq 0 ]
}

@test "admin-key 多台:清單的 SSH 目標可以帳號@主機" {
    many 1 2
    printf 'a alice@h1\nb alice@h2\n' > "$T/list"
    run m --hosts-file "$T/list"
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "admin-key:--jobs 不合法時不連線" {
    run rotate --jobs 0
    [ "$status" -eq 1 ]
    [[ "$output" == *--jobs* ]]
}

@test "admin-key 多台:中斷時新公鑰原本就在就保留" {
    cat "$T/new.pub" >> "$AK"
    many 1 2
    touch "$T/hang-h1"
    setsid bash /repo/onboard/admin-key.sh rotate --user alice --old-key "$T/old" --new-key "$T/new" --host h1,h2 > "$T/out" 2>&1 3>&- &
    p=$!
    await "$T/started"
    kill -TERM "$p"
    rc=0; wait "$p" || rc=$?
    cat "$T/out"
    [ "$rc" -eq 143 ]
    cmp /home/alice/h1/.ssh/authorized_keys "$AK"
}

@test "admin-key 多台:中斷時拿掉剛加入的新公鑰,舊 key 還能用,其他台不動" {
    many 1 2
    touch "$T/hang-h1"
    setsid bash /repo/onboard/admin-key.sh rotate --user alice --old-key "$T/old" --new-key "$T/new" --host h1,h2 > "$T/out" 2>&1 3>&- &
    p=$!
    await "$T/started"
    kill -TERM "$p"
    rc=0; wait "$p" || rc=$?
    cat "$T/out"
    [ "$rc" -eq 143 ]
    cmp /home/alice/h1/.ssh/authorized_keys "$AK"
    grep -q '已拿掉剛加入的新公鑰' "$T/out"
    cmp /home/alice/h2/.ssh/authorized_keys "$AK"
    not pgrep -f '^sleep 60$'
}
