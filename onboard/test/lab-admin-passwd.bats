#!/usr/bin/env bats

load helper

HOSTS=(h1 h2 h3)

setup() {
    common_setup
    OLD="Old$RANDOM$RANDOM-a1A"
    NEW="New$RANDOM$RANDOM-b2B"
    for h in "${HOSTS[@]}"; do
        useradd -m -s /bin/bash -G sudo "$h"
        printf '%s:%s\n' "$h" "$OLD" | chpasswd
    done
    cat > "$T/bin/ssh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$T/log/ssh-args"
env >> "$T/log/ssh-env"
host=""; cmd=""
while [ \$# -gt 0 ]; do
    case "\$1" in
        -o|-l|-p|-i|-F) shift 2 ;;
        -*) shift ;;
        *) if [ -z "\$host" ]; then host="\$1"; shift; else cmd="\$*"; break; fi ;;
    esac
done
echo "\$host" >> "$T/log/ssh-hosts"
printf '%s\n' "\$cmd" >> "$T/log/ssh-cmds"
[ -e "$T/down-\$host" ] && { echo "ssh: connect to host \$host: No route to host" >&2; exit 255; }
if [ -e "$T/break-verify-\$host" ] && [[ "\$cmd" == *SUDO_RC* ]]; then cat > /dev/null; echo "SUDO_RC=1"; exit 0; fi
id "\$host" >/dev/null 2>&1 || { echo "ssh: Could not resolve hostname \$host" >&2; exit 255; }
exec runuser -u "\$host" -- bash -c "\$cmd"
EOF
    chmod +x "$T/bin/ssh"
    ( while :; do ps -eo args >> "$T/log/ps"; sleep 0.05; done ) 3>&- &
    echo $! > "$T/watch.pid"
    SETUP_DONE=1
    setup_done
}

teardown() {
    [ "${SETUP_DONE:-}" = 1 ] && [ -n "${T:-}" ] && [ -d "$T" ] || return 0
    [ -f "$T/watch.pid" ] && kill "$(cat "$T/watch.pid")" 2>/dev/null || true
    for h in "${HOSTS[@]}"; do userdel -r "$h" 2>/dev/null || true; rm -f "/etc/sudoers.d/90-$h"; done
    common_teardown
}

run_s() {
    local input="$1"; shift
    printf '%s' "$input" > "$T/tty-in"
    run env LAB_ADMIN_PASSWD_TTY="$T/tty-in" bash /repo/onboard/lab-admin-passwd.sh "$@"
}
sudo_ok() { printf '%s\n' "$2" | runuser -u "$1" -- bash -c 'sudo -k -S -p "" true' 2>/dev/null; }
leaked() {
    [ -f "$T/watch.pid" ] && { kill "$(cat "$T/watch.pid")" 2>/dev/null; wait "$(cat "$T/watch.pid")" 2>/dev/null || true; rm -f "$T/watch.pid"; }
    grep -rIlF -- "$1" "$T/log" /etc /root /home /var /tmp 2>/dev/null | grep -v '^/etc/shadow' | grep -v "^$T/tty-in$" || true
}
three() { printf '%s\n%s\n%s\n' "$OLD" "$NEW" "$NEW"; }

@test "lab-admin-passwd:--help 是中文說明,結束碼 0" {
    run bash /repo/onboard/lab-admin-passwd.sh --help
    [ "$status" -eq 0 ]
    [[ "$output" == *用法* ]]
    [[ "$output" == *--dry-run* ]]
}

@test "lab-admin-passwd:沒有主機時失敗" {
    run_s "$(three)"
    [ "$status" -ne 0 ]
    [[ "$output" == *主機* ]]
}

@test "lab-admin-passwd:每台都改成新密碼,舊密碼 sudo 失敗" {
    run_s "$(three)" h1 h2 h3
    echo "$output"
    [ "$status" -eq 0 ]
    for h in h1 h2 h3; do
        sudo_ok "$h" "$NEW"
        ! sudo_ok "$h" "$OLD"
    done
    [[ "$output" == *h3* ]]
}

@test "lab-admin-passwd:--hosts-file 讀主機清單,略過空行與 # 註解" {
    printf '# list\nh1\n\n  h2  \n' > "$T/hosts"
    run_s "$(three)" --hosts-file "$T/hosts"
    echo "$output"
    [ "$status" -eq 0 ]
    sudo_ok h1 "$NEW"
    sudo_ok h2 "$NEW"
    sudo_ok h3 "$OLD"
}

@test "lab-admin-passwd:兩次新密碼不一樣時不連任何主機" {
    run_s "$(printf '%s\n%s\n%s\n' "$OLD" "$NEW" "${NEW}x")" h1
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/ssh-hosts" ]
    sudo_ok h1 "$OLD"
}

@test "lab-admin-passwd:新密碼和舊密碼一樣時不連任何主機" {
    run_s "$(printf '%s\n%s\n%s\n' "$OLD" "$OLD" "$OLD")" h1
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/ssh-hosts" ]
}

@test "lab-admin-passwd:空白密碼時不連任何主機" {
    run_s "$(printf '%s\n\n\n' "$OLD")" h1
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/ssh-hosts" ]
}

@test "lab-admin-passwd:第二台舊密碼不對時停下,第三台不碰,列出已完成與未處理" {
    printf 'h2:%s\n' "Other$RANDOM-x9X" | chpasswd
    run_s "$(three)" h1 h2 h3
    echo "$output"
    [ "$status" -ne 0 ]
    sudo_ok h1 "$NEW"
    ! sudo_ok h2 "$NEW"
    sudo_ok h3 "$OLD"
    ! grep -qx h3 "$T/log/ssh-hosts"
    [[ "$output" == *已完成*h1* ]]
    [[ "$output" == *失敗*h2* ]]
    [[ "$output" == *未處理*h3* ]]
}

@test "lab-admin-passwd:連不上時停下,後面的主機不碰" {
    touch "$T/down-h2"
    run_s "$(three)" h1 h2 h3
    echo "$output"
    [ "$status" -ne 0 ]
    sudo_ok h1 "$NEW"
    sudo_ok h3 "$OLD"
    ! grep -qx h3 "$T/log/ssh-hosts"
}

@test "lab-admin-passwd:新連線驗證失敗時,用保留的 session 還原舊密碼" {
    touch "$T/break-verify-h1"
    run_s "$(three)" h1 h2
    echo "$output"
    [ "$status" -ne 0 ]
    sudo_ok h1 "$OLD"
    ! sudo_ok h1 "$NEW"
    sudo_ok h2 "$OLD"
    [[ "$output" == *還原* ]]
}

@test "lab-admin-passwd:NOPASSWD: ALL 的主機不改,停下" {
    echo 'h1 ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/90-h1
    chmod 440 /etc/sudoers.d/90-h1
    run_s "$(three)" h1 h2
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *NOPASSWD* ]]
    rm -f /etc/sudoers.d/90-h1
    sudo_ok h1 "$OLD"
    ! sudo_ok h1 "$NEW"
    sudo_ok h2 "$OLD"
}

@test "lab-admin-passwd:--dry-run 只檢查登入與舊密碼 sudo,不改密碼,不問新密碼" {
    run_s "$(printf '%s\n' "$OLD")" --dry-run h1 h2
    echo "$output"
    [ "$status" -eq 0 ]
    sudo_ok h1 "$OLD"
    sudo_ok h2 "$OLD"
    [[ "$output" == *dry-run* ]]
}

@test "lab-admin-passwd:--dry-run 舊密碼不對時失敗" {
    run_s "$(printf '%s\n' "Wrong$RANDOM-c3C")" --dry-run h1
    [ "$status" -ne 0 ]
    sudo_ok h1 "$OLD"
}

@test "lab-admin-passwd:驗證用新連線,ssh 不共用 ControlMaster,從不使用 sudo -n" {
    run_s "$(three)" h1
    [ "$status" -eq 0 ]
    [ "$(grep -cx h1 "$T/log/ssh-hosts")" -ge 3 ]
    ! grep -v 'ControlPath=none' "$T/log/ssh-args" | grep -q .
    grep -q 'BatchMode=yes' "$T/log/ssh-args"
    ! grep -qE 'sudo[^|;]* -n( |$)' "$T/log/ssh-cmds"
    ! grep -q -- '-n true' "$T/log/ssh-cmds"
}

@test "lab-admin-passwd:明碼不出現在參數、環境變數、ps、遠端指令或檔案" {
    run_s "$(three)" h1 h2
    [ "$status" -eq 0 ]
    [ -z "$(leaked "$OLD")" ]
    [ -z "$(leaked "$NEW")" ]
    [[ "$output" != *"$OLD"* ]]
    [[ "$output" != *"$NEW"* ]]
}

@test "lab-admin-passwd:不認得的參數時失敗" {
    run_s "$(three)" --bogus h1
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/ssh-hosts" ]
}

@test "lab-admin-passwd:主機名稱不合規則時不連" {
    run_s "$(three)" 'h1;rm'
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/ssh-hosts" ]
}

@test "lab-admin-passwd:shellcheck 沒有警告" {
    LC_ALL=C.UTF-8 shellcheck -S warning /repo/onboard/lab-admin-passwd.sh
}
