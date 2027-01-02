#!/usr/bin/env bats

load helper

HOSTS=(h1 h2 h3 h4)

setup() {
    common_setup
    OLD="Old$RANDOM$RANDOM-a1A:% \$\"'\\x"
    NEW="New$RANDOM$RANDOM-b2B:% \$\"'\\y"
    for h in "${HOSTS[@]}"; do
        useradd -m -s /bin/bash -G sudo "$h"
        printf '%s:%s\n' "$h" "$OLD" | chpasswd
    done
    cat > "$T/bin/ssh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$T/log/ssh-args"
printf '%s\0' "\$*" >> "$T/log/ssh-calls"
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
if [ -e "$T/hang-\$host" ] && [[ "\$cmd" == *SUDO_RC* ]]; then : > "$T/started"; exec sleep 50; fi
if [[ "\$cmd" == *"LAP ASK"* ]]; then
    echo "\$(date +%s%N) \$host start" >> "$T/log/order"
    if [ -d "$T/meet" ] && [ "\$host" != h1 ]; then
        : > "$T/meet/\$host"
        for _ in \$(seq 100); do [ "\$(find "$T/meet" -type f | wc -l)" -ge 2 ] && { : > "$T/overlap"; break; }; sleep 0.1; done
    fi
fi
if [ -e "$T/break-verify-\$host" ] && [[ "\$cmd" == *SUDO_RC* ]]; then cat > /dev/null; echo "SUDO_RC=1 BADPW=0"; exit 0; fi
id "\$host" >/dev/null 2>&1 || { echo "ssh: Could not resolve hostname \$host" >&2; exit 255; }
if [ -e "$T/slow-\$host" ] && [[ "\$cmd" == *"LAP ASK"* ]]; then
    runuser -u "\$host" -- bash -c "\$cmd" | while IFS= read -r l; do
        printf '%s\n' "\$l"
        if [ "\$l" = "LAP COMMITTED" ]; then : > "$T/started"; sleep 5; fi
    done
    exit 0
fi
if [ -e "$T/drop-\$host" ] && [[ "\$cmd" == *"LAP ASK"* ]]; then
    d="\$(mktemp -d)"; mkfifo "\$d/i" "\$d/o"
    exec 3<&0
    cat <&3 > "\$d/i" & cp=\$!
    runuser -u "\$host" -- bash -c "\$cmd" < "\$d/i" > "\$d/o" 2>&1 &
    while IFS= read -r l; do
        printf '%s\n' "\$l"
        if [ "\$l" = "LAP CHANGED" ]; then kill -KILL "\$cp"; exit 255; fi
    done < "\$d/o"
    exit 255
fi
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
    for h in "${HOSTS[@]}"; do pkill -u "$h" 2>/dev/null || true; userdel -r "$h" 2>/dev/null || true; rm -f "/etc/sudoers.d/90-$h"; done
    common_teardown
}

not() { ! "$@"; }
run_s() {
    local input="$1"; shift
    local q; q="$(printf '%q ' "$@")"
    run bash -c 'feed() { sleep 0.5; while IFS= read -r l || [ -n "$l" ]; do printf "%s\n" "$l"; sleep 0.4; done; sleep 0.3; }; feed | script -qec "$1" /dev/null' _ "bash /repo/onboard/lab-admin-passwd.sh $q" <<< "$input"
}
sudo_ok() { printf '%s\n' "$2" | runuser -u "$1" -- bash -c 'sudo -k -S -p "" true' 2>/dev/null; }
leaked() {
    [ -f "$T/watch.pid" ] && { kill "$(cat "$T/watch.pid")" 2>/dev/null; wait "$(cat "$T/watch.pid")" 2>/dev/null || true; rm -f "$T/watch.pid"; }
    grep -rIlF -f <(printf '%s\n' "$1") "$T/log" /etc /root /home /var /tmp 2>/dev/null | grep -v '^/etc/shadow' || true
}
three() { printf '%s\n%s\n%s' "$OLD" "$NEW" "$NEW"; }
nopw() { echo "$1 ALL=(ALL) NOPASSWD: $2" > "/etc/sudoers.d/90-$1"; chmod 440 "/etc/sudoers.d/90-$1"; }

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

@test "lab-admin-passwd:沒有終端機時不讀密碼、不連線" {
    run setsid bash /repo/onboard/lab-admin-passwd.sh h1 < /dev/null
    [ "$status" -ne 0 ]
    [[ "$output" == */dev/tty* ]]
    [ ! -s "$T/log/ssh-hosts" ]
}

@test "lab-admin-passwd:每台都改成新密碼,舊密碼 sudo 失敗" {
    run_s "$(three)" h1 h2 h3
    echo "$output"
    [ "$status" -eq 0 ]
    for h in h1 h2 h3; do
        sudo_ok "$h" "$NEW"
        not sudo_ok "$h" "$OLD"
    done
    [[ "$output" == *全部完成*h3* ]]
}

@test "lab-admin-passwd:--hosts-file 讀主機清單,略過空行與 # 註解" {
    printf '# list\nh1\n\n  h2  # second\n' > "$T/hosts"
    run_s "$(three)" --hosts-file "$T/hosts"
    echo "$output"
    [ "$status" -eq 0 ]
    sudo_ok h1 "$NEW"
    sudo_ok h2 "$NEW"
    sudo_ok h3 "$OLD"
}

@test "lab-admin-passwd:--hosts-file 一行兩台時失敗,不連線" {
    printf 'h1 h2\n' > "$T/hosts"
    run_s "$(three)" --hosts-file "$T/hosts"
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/ssh-hosts" ]
}

@test "lab-admin-passwd:兩次新密碼不一樣時不連任何主機" {
    run_s "$(printf '%s\n%s\n%s' "$OLD" "$NEW" "${NEW}x")" h1
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/ssh-hosts" ]
    sudo_ok h1 "$OLD"
}

@test "lab-admin-passwd:新密碼和舊密碼一樣時不連任何主機" {
    run_s "$(printf '%s\n%s\n%s' "$OLD" "$OLD" "$OLD")" h1
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/ssh-hosts" ]
}

@test "lab-admin-passwd:空白密碼時不連任何主機" {
    run_s "$(printf '%s\n\n' "$OLD")" h1
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/ssh-hosts" ]
}

@test "lab-admin-passwd:第二台舊密碼不對時停下,只試一次,第三台不碰,列出已完成與未處理" {
    printf 'h2:%s\n' "Other$RANDOM-x9X" | chpasswd
    run_s "$(three)" h1 h2 h3
    echo "$output"
    [ "$status" -ne 0 ]
    sudo_ok h1 "$NEW"
    not sudo_ok h2 "$NEW"
    sudo_ok h3 "$OLD"
    not grep -qx h3 "$T/log/ssh-hosts"
    [ "$(grep -cx h2 "$T/log/ssh-hosts")" -eq 1 ]
    [[ "$output" == *已完成*h1* ]]
    [[ "$output" == *失敗*h2* ]]
    [[ "$output" == *未處理*h3* ]]
}

@test "lab-admin-passwd:一開始就連不上的略過,其他主機照做" {
    touch "$T/down-h2"
    run_s "$(three)" h1 h2 h3
    echo "$output"
    [ "$status" -ne 0 ]
    sudo_ok h1 "$NEW"
    sudo_ok h2 "$OLD"
    sudo_ok h3 "$NEW"
    [[ "$output" == *失敗*h2* ]]
}

@test "lab-admin-passwd:新密碼驗證失敗時用保留的 session 還原,不再試舊密碼" {
    touch "$T/break-verify-h1"
    run_s "$(three)" h1 h2
    echo "$output"
    [ "$status" -ne 0 ]
    sudo_ok h1 "$OLD"
    not sudo_ok h1 "$NEW"
    sudo_ok h2 "$OLD"
    [[ "$output" == *還原* ]]
    [ "$(grep -c SUDO_RC "$T/log/ssh-cmds")" -eq 1 ]
}

@test "lab-admin-passwd:舊密碼也還能 sudo 時(指令限定 NOPASSWD)還原,停下" {
    nopw h1 /usr/bin/true
    run_s "$(three)" h1 h2
    echo "$output"
    [ "$status" -ne 0 ]
    rm -f /etc/sudoers.d/90-h1
    sudo_ok h1 "$OLD"
    not sudo_ok h1 "$NEW"
    sudo_ok h2 "$OLD"
    [[ "$output" == *還原* ]]
}

@test "lab-admin-passwd:NOPASSWD: ALL 的主機不改,停下" {
    nopw h1 ALL
    run_s "$(three)" h1 h2
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *NOPASSWD* ]]
    rm -f /etc/sudoers.d/90-h1
    sudo_ok h1 "$OLD"
    not sudo_ok h1 "$NEW"
    sudo_ok h2 "$OLD"
}

@test "lab-admin-passwd:sudo 不要密碼(!authenticate)時不送密碼、不改" {
    if sudo --version | grep -q sudo-rs; then skip "sudo-rs 不支援 !authenticate"; fi
    echo 'Defaults:h1 !authenticate' > /etc/sudoers.d/90-h1
    chmod 440 /etc/sudoers.d/90-h1
    run_s "$(three)" h1
    echo "$output"
    [ "$status" -ne 0 ]
    rm -f /etc/sudoers.d/90-h1
    sudo_ok h1 "$OLD"
}

@test "lab-admin-passwd:保留的 session 在改完後中斷,遠端自動還原,回報狀態" {
    touch "$T/drop-h1"
    run_s "$(three)" h1 h2
    echo "$output"
    [ "$status" -ne 0 ]
    sleep 1
    sudo_ok h1 "$OLD"
    not sudo_ok h1 "$NEW"
    sudo_ok h2 "$OLD"
    [[ "$output" == *中斷* ]]
    [[ "$output" == *未處理*h2* ]]
}

@test "lab-admin-passwd:sudo lecture 不影響流程" {
    echo 'Defaults lecture=always' > /etc/sudoers.d/90-h1
    chmod 440 /etc/sudoers.d/90-h1
    run_s "$(three)" h1
    echo "$output"
    rm -f /etc/sudoers.d/90-h1
    [ "$status" -eq 0 ]
    sudo_ok h1 "$NEW"
}

@test "lab-admin-passwd:--dry-run 只檢查登入與舊密碼 sudo,不改 shadow,不問新密碼" {
    before="$(getent shadow h1 h2)"
    run_s "$(printf '%s' "$OLD")" --dry-run h1 h2
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(getent shadow h1 h2)" = "$before" ]
    [[ "$output" == *dry-run* ]]
    [[ "$output" != *新密碼* ]]
}

@test "lab-admin-passwd:--dry-run 舊密碼不對時失敗" {
    run_s "$(printf '%s' "Wrong$RANDOM-c3C")" --dry-run h1
    [ "$status" -ne 0 ]
    sudo_ok h1 "$OLD"
}

@test "lab-admin-passwd:每次 ssh 都是新連線(不共用 ControlMaster),從不使用 sudo -n" {
    run_s "$(three)" h1
    [ "$status" -eq 0 ]
    [ "$(grep -cx h1 "$T/log/ssh-hosts")" -eq 3 ]
    while IFS= read -r -d '' c; do
        [[ "$c" == *"ControlPath=none"* ]]
        [[ "$c" == *"ControlMaster=no"* ]]
        [[ "$c" == *"BatchMode=yes"* ]]
    done < "$T/log/ssh-calls"
    not grep -qE 'sudo( +-[a-zA-Z]+)* +-[a-zA-Z]*n' "$T/log/ssh-cmds"
}

@test "lab-admin-passwd:明碼不出現在參數、環境變數、ps、遠端指令、檔案或輸出" {
    export OLD_PW=x NEW_PW=y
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

@test "lab-admin-passwd 多台:先一台,通過後其他台同時換" {
    mkdir "$T/meet"
    run_s "$(three)" h1 h2 h3 h4
    echo "$output"
    [ "$status" -eq 0 ]
    [ -e "$T/overlap" ]
    for h in h1 h2 h3 h4; do sudo_ok "$h" "$NEW"; done
    [ "$(sed -n 1p "$T/log/order" | awk '{print $2}')" = h1 ]
}

@test "lab-admin-passwd 多台:紀錄檔沒有明碼,列出只重跑失敗與未處理主機的指令" {
    printf 'h2:%s\n' "Other$RANDOM-x9X" | chpasswd
    run_s "$(three)" h1 h2 h3
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(tr '\n' ' ' < "$(retry_list "$output")")" = 'h2 h3 ' ]
    [ -s "$(find "$T/state" -name h2.log)" ]
    not grep -rqF -e "$OLD" -e "$NEW" "$T/state"
}

@test "lab-admin-passwd 多台:送出密碼後遠端直接結束也不拿去試下一台" {
    echo 'Defaults:h1 passwd_tries=1' > /etc/sudoers.d/90-h1
    chmod 440 /etc/sudoers.d/90-h1
    printf 'h1:%s\n' "Other$RANDOM-x9X" | chpasswd
    run_s "$(three)" h1 h2 h3
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(sort -u "$T/log/ssh-hosts")" = h1 ]
}

@test "lab-admin-passwd 多台:換到一半被中斷時還原那一台,其他台不動,不留 ssh" {
    touch "$T/hang-h1"
    printf '%s\n' "$(three)" > "$T/in"
    bash -c 'feed() { sleep 1; while IFS= read -r l; do printf "%s\n" "$l"; sleep 0.4; done < "$T/in"; sleep 30; }; feed | script -qec "bash /repo/onboard/lab-admin-passwd.sh h1 h2; echo rc=\$? > $T/rc" /dev/null' > "$T/out" 2>&1 3>&- &
    await "$T/started"
    sudo_ok h1 "$NEW"
    pkill -TERM -o -f '^bash /repo/onboard/lab-admin-passwd.sh h1 h2$'
    await "$T/rc"
    cat "$T/out"
    [ "$(cat "$T/rc")" = rc=143 ]
    sudo_ok h1 "$OLD"
    not sudo_ok h1 "$NEW"
    sudo_ok h2 "$OLD"
    grep -q '還原舊密碼' "$T/out"
    not pgrep -f '^sleep 50$'
    not pgrep -u h1
}

@test "lab-admin-passwd 多台:已經換好才被中斷時算完成,不列入重跑" {
    touch "$T/slow-h1"
    printf '%s\n' "$(three)" > "$T/in"
    bash -c 'feed() { sleep 1; while IFS= read -r l; do printf "%s\n" "$l"; sleep 0.4; done < "$T/in"; sleep 20; }; feed | script -qec "bash /repo/onboard/lab-admin-passwd.sh h1 h2; echo rc=\$? > $T/rc" /dev/null' > "$T/out" 2>&1 3>&- &
    await "$T/started"
    sleep 1
    pkill -TERM -o -f '^bash /repo/onboard/lab-admin-passwd.sh h1 h2$'
    await "$T/rc"
    cat "$T/out"
    [ "$(cat "$T/rc")" = rc=143 ]
    sudo_ok h1 "$NEW"
    sudo_ok h2 "$OLD"
    grep -q '已完成:h1' "$T/out"
    [ "$(cat "$(retry_list "$(cat "$T/out")")")" = h2 ]
}

@test "lab-admin-passwd:主機重複時不連" {
    run_s "$(three)" h1 h1
    [ "$status" -ne 0 ]
    [ ! -s "$T/log/ssh-hosts" ]
}
