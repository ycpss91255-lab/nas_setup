#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"; mkdir "$T/bin" "$T/pid"; export T
    export PATH="$T/bin:$PATH" MH_LOG_DIR="$T/log" MODE=""
    printf '#!/bin/sh\necho "OpenSSH_9.6p1" >&2\n' > "$T/bin/ssh"
    cp "$T/bin/ssh" "$T/bin/scp"; cp "$T/bin/ssh" "$T/bin/ldapsearch"; chmod +x "$T/bin/"*
    cat > "$T/fake.sh" <<'SH'
add_host() {
    local i=${#T_HOST[@]} h="${1##*@}" u=""
    [[ "$1" != *@* ]] || u="${1%@*}"
    T_HOST+=("$h"); T_USER+=("$u"); T_SHOW+=("${u:-admin}@$h"); T_ROOT+=(0); T_CONFLICT+=(""); T_MERGE+=("")
    T_PLAN+=(""); T_INFO+=("")
    echo "${h##*-}" > "$WORK/pw.$i"
}
meet() {
    local n
    : > "$T/$1.${T_HOST[$2]}"
    for ((n=0; n<200; n++)); do
        [ "$(find "$T" -maxdepth 1 -name "$1.*" | wc -l)" -lt "$3" ] || return 0
        sleep .05
    done
    return 1
}
precheck() {
    local h="${T_HOST[$1]}"
    REASON=""
    echo "$h" >> "$T/checked"
    [[ "$h" == down* ]] || : > "$WORK/pw.$1.asked"
    case "$h" in
        bad*) echo "拒絕登入" >&2; REASON="SSH 密碼登入失敗"; return 1 ;;
        nosudo*) REASON="admin 無法使用 sudo(密碼錯誤或沒有 sudo 權限)"; return 1 ;;
        down*) echo "ssh: connect to host $h: No route to host" >&2; REASON="SSH 密碼登入失敗"; return 1 ;;
        skip*) REASON="不符合條件"; return 1 ;;
        none*) REASON="不用處理"; return 2 ;;
    esac
    [[ "$h" != conf* ]] || T_CONFLICT[$1]=alice
    T_ROOT[$1]=1; T_PLAN[$1]="計畫 $h"; T_INFO[$1]="uid=1000005"$'\n'"  家目錄 $h"
    if [ "$MODE" = check-overlap ]; then meet check "$1" 2 || return 1; fi
    if [ "$MODE" = check-term ]; then T_RDIR[$1]=/tmp/left; touch "$T/running"; sleep 30 & meet check "$1" 2 || { touch "$T/nomeet"; return 1; }; kill -TERM $$; wait; fi
}
run_on() {
    local h="${T_HOST[$1]}" n
    echo "$h" >> "$T/ran"
    echo "RUN $h root=${T_ROOT[$1]}"
    case "$MODE" in
        overlap)
            n="$(wc -l < "$T/ran")"
            if [ "$h" = a1 ]; then sleep .5; [ "$(wc -l < "$T/ran")" -eq 1 ] || return 1; touch "$T/go.a1"; return 0; fi
            meet go "$1" 3 || return 1 ;;
        term) T_RDIR[$1]=/tmp/left; sleep 30 & kill -TERM $$; wait ;;
        drop) return 77 ;;
    esac
    case "$h" in fail*) echo "壞在這裡" >&2; return 1 ;; esac
}
run_self() { echo "$2 $3 $4" >> "$T/self"; run_on "$1"; }
r_ssh() { echo "${T_HOST[$1]} $2" >> "$T/rssh"; }
ask_nas() { :; }; check_nas() { :; }; nas_login() { :; }; choose_groups() { :; }; fetch_ldap_users() { :; }
confirm_deleted_on_nas() { :; }
SH
}
teardown() { [ -z "${T:-}" ] || rm -rf "$T"; }

ALL="install remove fix cleanup"
go() {
    local s="$1" f args="--yes"
    shift
    case "$s" in
        install) f=install-sssd-ldap.sh ;;
        remove) f=remove-sssd-ldap.sh ;;
        fix) f=fix-local-uid.sh ;;
        cleanup) f=cleanup-ldap-user.sh; args="--yes --user alice" ;;
    esac
    script -qec "bash -c 'source /repo/ldap/$f; source $T/fake.sh; main \"\$@\"' _ $args $(printf '%q ' "$@")" /dev/null </dev/null
}
fresh() { rm -rf "$T/log" "$T/checked" "$T/ran" "$T/rssh" "$T/self" "$T/running" "$T"/go.* "$T"/check.*; }
tmp_left() { find /tmp -maxdepth 1 \( -name 'sssd-deploy.*' -o -name 'sssd-remove.*' -o -name 'fix-uid.*' -o -name 'ldap-user-rm.*' \) | grep .; }

@test "五台時先單獨做第一台，再兩台同時做，每台一份紀錄" {
    for s in $ALL; do
        fresh
        MODE=overlap run go "$s" --host a1,a2,a3,a4,a5
        echo "$s: $output"
        [ "$status" -eq 0 ]
        [ "$(wc -l < "$T/ran")" -eq 5 ]
        for h in a1 a2 a3 a4 a5; do grep -q "RUN $h root=1" "$T/log/$h.log"; done
        [[ "$output" == *"總共 5 台,完成或不用處理 5 台,例外 0 台"* ]]
        [[ "$output" != *"只重跑"* ]]
    done
}

@test "檢查階段同時進行，結果帶回主程式" {
    for s in $ALL; do
        fresh
        MODE=check-overlap run go "$s" --host x-1,y-2
        echo "$s: $output"
        [ "$status" -eq 0 ]
        grep -q "root=1" "$T/log/x-1.log"
    done
    [[ "$output" == *"家目錄 x-1"*"家目錄 y-2"* ]]
    grep -q "^clean alice 1000005" "$T/self"
}

@test "檢查不過的主機不影響其他台，重跑指令只有例外" {
    for s in $ALL; do
        fresh
        run go "$s" --jobs 3 --host down1-1,root@skip1-2,ok1-3,ok2-4
        echo "$s: $output"
        [ "$status" -eq 1 ]
        [ "$(sort "$T/ran" | tr '\n' ' ')" = "ok1-3 ok2-4 " ]
        [[ "$output" == *"總共 4 台,完成或不用處理 2 台,例外 2 台"* ]]
        [[ "$output" == *"--yes"*"--jobs 3 --host down1-1,root@skip1-2"* ]]
    done
}

@test "修改失敗就不再開始還沒做的，列為未執行並放進重跑指令" {
    for s in $ALL; do
        fresh
        run go "$s" --host fail1-1,ok1-2
        echo "$s: $output"
        [ "$status" -eq 1 ]
        [ "$(cat "$T/ran")" = fail1-1 ]
        grep -q 壞在這裡 "$T/log/fail1-1.log"
        [[ "$output" == *"未執行"*"ok1-2"* ]]
        [[ "$output" == *"--host fail1-1,ok1-2"* ]]
    done
}

@test "修改階段回傳 77 不會被當成密碼錯誤" {
    MODE=drop run go install --host a-1,b-2
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"失敗    admin@a-1"* ]]
}

@test "密碼錯誤時不拿同一組密碼試其他台，別組密碼照做，不重試" {
    for s in $ALL; do
        fresh
        run go "$s" --host bad1-p,ok1-p,ok2-p,ok3-q
        echo "$s: $output"
        [ "$status" -eq 1 ]
        [ "$(sort "$T/checked" | tr '\n' ' ')" = "bad1-p ok3-q " ]
        [ "$(cat "$T/ran")" = ok3-q ]
        [[ "$output" == *"同一組密碼"* ]]
        [[ "$output" == *"--host bad1-p,ok1-p,ok2-p"* ]]
    done
}

@test "第一台連不上時換下一台確認密碼，有一台通過才同時檢查其他台" {
    run go install --host down1-p,bad1-p,ok1-p
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(tr '\n' ' ' < "$T/checked")" = "down1-p bad1-p " ]
    [ ! -e "$T/ran" ]
}

@test "sudo 密碼錯誤也不拿同一組密碼試其他台" {
    for s in $ALL; do
        fresh
        run go "$s" --host nosudo1-p,ok1-p,ok2-q
        echo "$s: $output"
        [ "$status" -eq 1 ]
        [ "$(sort "$T/checked" | tr '\n' ' ')" = "nosudo1-p ok2-q " ]
        [[ "$output" == *"無法使用 sudo(密碼錯誤或沒有 sudo 權限)"* ]]
    done
}

@test "紀錄資料夾不能用時停止，不會一直重試" {
    : > "$T/log"
    for s in $ALL; do
        run timeout 20 bash -c "$(declare -f go); MH_LOG_DIR=$T/log go $s --host ok1-1,ok2-2"
        echo "$s: $output"
        [ "$status" -ne 0 ]
        [ "$status" -ne 124 ]
        [ ! -e "$T/ran" ]
        [[ "$output" == *"例外 2 台"*"--host ok1-1,ok2-2"* ]]
    done
}

@test "全部不用處理時也列出總數" {
    for s in remove fix cleanup; do
        fresh
        run go "$s" --host none1-1,none2-2
        echo "$s: $output"
        [ "$status" -eq 0 ]
        [[ "$output" == *"總共 2 台,完成或不用處理 2 台,例外 0 台"* ]]
    done
}

@test "有同名帳號而整批停止時也列出總數和重跑指令" {
    run go install --host conf1-1,ok1-2
    echo "$output"
    [ "$status" -eq 1 ]
    [ ! -e "$T/ran" ]
    [[ "$output" == *"例外 2 台"*"--host conf1-1,ok1-2"* ]]
}

@test "不用處理的主機不算例外" {
    for s in remove fix cleanup; do
        fresh
        run go "$s" --host none1-1,ok1-2
        echo "$s: $output"
        [ "$status" -eq 0 ]
        [[ "$output" == *"例外 0 台"* ]]
    done
}

@test "修改中收到 TERM 回傳 143，停派、刪遠端與本機暫存" {
    for s in $ALL; do
        fresh
        MODE=term run go "$s" --host a-1,b-2,c-3,d-4
        echo "$s: $output"
        [ "$status" -eq 143 ]
        [ "$(wc -l < "$T/ran")" -eq 1 ]
        grep -q "a-1 rm -rf '/tmp/left'" "$T/rssh"
        [[ "$output" == *"已中斷"*"a-1"* ]]
        [[ "$output" == *"--host a-1,b-2,c-3,d-4"* ]]
        ! tmp_left || false
    done
}

@test "檢查中收到 TERM 回傳 143，沒有修改" {
    for s in $ALL; do
        fresh
        MODE=check-term run go "$s" --host a-1,b-2
        echo "$s: $output"
        [ "$status" -eq 143 ]
        [ ! -e "$T/nomeet" ]
        [ ! -e "$T/ran" ]
        [[ "$output" == *"--host a-1,b-2"* ]]
        grep -q "a-1 rm -rf '/tmp/left'" "$T/rssh"
        ! tmp_left || false
    done
}

@test "單台不載入共用模組，輸出直接顯示" {
    for s in $ALL; do
        fresh
        run go "$s" --host root@ok1-1
        echo "$s: $output"
        [ "$status" -eq 0 ]
        [[ "$output" == *"檢查 root@ok1-1"*"=========="*"RUN ok1-1"*"完成    "*"ok1-1"* ]]
        [[ "$output" != *"總共"* ]]
        [ ! -e "$T/log" ]
        run go "$s" --host fail1-1
        [ "$status" -eq 1 ]
    done
}

@test "--hosts-file 和 --host 一起用，重複的主機在連線前停止" {
    printf '# 註解\nnode root@ok1-1\n\nok2-2\n' > "$T/hosts"
    for s in $ALL; do
        fresh
        run go "$s" --hosts-file "$T/hosts" --host fail3-3
        echo "$s: $output"
        [ "$status" -eq 1 ]
        [ "$(sort "$T/checked" | tr '\n' ' ')" = "fail3-3 ok1-1 ok2-2 " ]
        [[ "$output" == *"只重跑"* ]]
        [[ "${output##*只重跑}" != *hosts-file* ]]
        fresh
        run go "$s" --host ok1-1,root@ok1-1
        [ "$status" -eq 1 ]
        [[ "$output" == *"重複"* ]]
        [ ! -e "$T/checked" ]
    done
}

@test "只有帶登入帳號解析時指到同一台，也在連線前停止" {
    cat > "$T/bin/ssh" <<'SH'
#!/bin/bash
[ "$1" = -G ] || { echo "OpenSSH_9.6p1" >&2; exit 0; }
h="${*: -1}"
[[ "$*" != *User=root* ]] || h=same
printf 'hostname %s\nport 22\n' "$h"
SH
    for s in $ALL; do
        fresh
        run go "$s" --host root@ok1-1,root@ok2-2
        echo "$s: $output"
        [ "$status" -eq 1 ]
        [[ "$output" == *"重複"* ]]
        [ ! -e "$T/checked" ]
    done
}

@test "--jobs 超出範圍時停止" {
    for n in 0 51 x; do
        for s in $ALL; do
            run go "$s" --jobs "$n" --host ok1-1,ok2-2
            [ "$status" -eq 1 ]
            [ ! -e "$T/checked" ]
        done
    done
}

@test "給 install-all 的結果檔只列做完的主機，不印重跑指令" {
    export INSTALL_ALL_RESULTS="$T/results" INSTALL_ALL_SECRETS="$T/secrets"
    run go fix --host none1-1,ok1-2,skip1-3
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(sort "$T/results" | tr '\n' ' ')" = "none1-1 ok1-2 " ]
    [[ "$output" != *"只重跑"* ]]
}

lab() {
    local more="${1:-UsePAM no}"
    rm "$T/bin/ssh" "$T/bin/scp"
    mkdir -p /run/sshd /root/.ssh
    echo 'root:right pw' | chpasswd
    ssh-keygen -q -t ed25519 -N '' -f "$T/key"
    local n i
    rm -f /root/.ssh/known_hosts
    : > /root/.ssh/config
    for n in 1 2 3 4; do
        printf 'ListenAddress 127.0.0.1\nPort 2310%s\nHostKey %s\nPidFile %s\nPasswordAuthentication yes\nPermitRootLogin yes\n%b\n' \
            "$n" "$T/key" "$T/pid/$n" "$more" > "$T/sshd-$n"
        /usr/sbin/sshd -E "$T/auth-$n" -f "$T/sshd-$n" 3>&-
        printf 'Host node%s\n    HostName 127.0.0.1\n    Port 2310%s\n    User root\n' "$n" "$n" >> /root/.ssh/config
        for ((i=0; i<100; i++)); do [ ! -s "$T/pid/$n" ] || break; sleep .05; done
    done
    mkdir -p /var/lib/install-sssd-ldap
    echo recorded=1 > /var/lib/install-sssd-ldap/state
}
unlab() {
    cat "$T"/pid/* | xargs -r kill || true
    rm -rf /root/.ssh/config /root/.ssh/known_hosts /var/lib/install-sssd-ldap
}
real_remove() {
    printf '%s' 'run_on() { r_ssh "$1" "echo SAME-CONNECTION"; }' > "$T/real.sh"
    python3 - "$1" "$T" <<'PY'
import os, pty, sys
pw, T = sys.argv[1:]
pid, fd = pty.fork()
if not pid:
    os.execlp("bash", "bash", "-c", 'source /repo/ldap/remove-sssd-ldap.sh; source "$T/real.sh"; main --yes --host node1,node2,node3,node4')
data, seen = b"", 0
while True:
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    data += chunk
    while data.count("的密碼:".encode()) > seen:
        seen += 1
        import time
        time.sleep(.5)
        os.write(fd, pw.encode() + b"\n")
print(data.decode(errors="replace"))
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
PY
}

@test "真的 sshd：檢查時建立的連線留到修改時用，每台只登入一次" {
    lab
    run timeout 100 bash -c "$(declare -f real_remove); real_remove 'right pw'"
    echo "$output"
    cat "$T"/auth-*
    accepted="$(cat "$T"/auth-* | grep -c 'Accepted password')"
    left="$(pgrep -f 'ssh: .*\[mux\]' || true)"
    unlab
    [ "$status" -eq 0 ]
    [ "$accepted" -eq 4 ]
    [ -z "$left" ]
    for n in 1 2 3 4; do grep -q SAME-CONNECTION "$T/log/node$n.log"; done
    ! grep -rF 'right pw' "$T/log" || false
    ! grep -F 'right pw' <<< "$output" || false
}

@test "真的 sshd：密碼錯誤只試第一台" {
    lab
    run timeout 100 bash -c "$(declare -f real_remove); real_remove 'wrong pw'"
    echo "$output"
    cat "$T/log/node1.log" "$T/auth-1"
    failed="$(cat "$T"/auth-* | grep -c 'Failed password' || true)"
    unlab
    [ "$status" -eq 1 ]
    [ "$failed" -eq 1 ]
    [[ "$output" == *"密碼錯誤"* ]]
}

@test "真的 sshd：主機同時開兩種密碼登入時，錯的密碼也只送一次" {
    lab 'UsePAM yes\nKbdInteractiveAuthentication yes\nLogLevel VERBOSE'
    run timeout 100 bash -c "$(declare -f real_remove); real_remove 'wrong pw'"
    echo "$output"
    cat "$T/log/node1.log" "$T/auth-1"
    failed="$(cat "$T"/auth-* | grep -Ec '^Failed (password|keyboard-interactive)' || true)"
    unlab
    [ "$status" -eq 1 ]
    [ "$failed" -eq 1 ]
    [[ "$output" == *"密碼錯誤"* ]]
}
