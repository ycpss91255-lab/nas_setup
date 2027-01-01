#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"; export T MH_LOG_DIR="$T/log" FAIL="" MODE=""
    mkdir -p "$T/bin" "$T/r/ldap" "$T/r/syslog" "$T/r/monitor/client"
    export PATH="$T/bin:$PATH"
    cp /repo/ldap/install-all.sh "$T/r/ldap/"
    cp -r /repo/multi-host "$T/r/"
    cat > "$T/bin/ssh" <<'SH'
#!/bin/bash
h="${*: -2:1}"
echo "$h" >> "$T/logins"
case "$h" in
    down*) echo "No route to host" >&2; exit 255 ;;
    *) [ "$h" != keyonly ] || exit 0
       "$SSH_ASKPASS" > "$T/seen-pw"
       [ "$MODE" != twice ] || { "$SSH_ASKPASS" >> "$T/seen-pw"; exit 255; }
       [ "$MODE" != badpw ] || { echo 拒絕登入 >&2; exit 255; } ;;
esac
SH
    chmod +x "$T/bin/ssh"
    sed -i '2i if [ "$1" = -G ]; then h="${*: -1}"; case "$h" in match*) [[ "$*" == *User=alice* ]] \&\& h=same; echo "hostname $h" ;; alias*) echo "hostname same" ;; six*) echo "hostname ::ffff:192.0.2.1" ;; *) echo "hostname $h" ;; esac; echo "port 22"; exit 0; fi' "$T/bin/ssh"
    for s in 1:ldap/install-sssd-ldap 2:ldap/fix-local-uid 3:ldap/install-nas-folders 4:syslog/install-syslog \
             5:monitor/client/install-node-exporter 6:ldap/install-docker-access; do
        { printf '#!/bin/bash\nn=%s\n' "${s%%:*}"; cat <<'SH'; } > "$T/r/${s#*:}.sh"
all="$*"
while [ $# -gt 0 ]; do [ "$1" != --host ] || hosts="$2"; shift; done
echo "$n $hosts" >> "$T/steps"
echo "$n $all" >> "$T/args"
if [ "$MODE" = "term$n" ]; then trap 'echo "$n" >> "$T/stopped"; exit 143' TERM; kill -TERM "$MAIN"; sleep 20 & wait; fi
IFS=, read -ra list <<< "$hosts"
rc=0
for h in "${list[@]}"; do
    a="${h##*@}"
    [ -r "$INSTALL_ALL_SECRETS/host-$a" ] || rc=9
    if [[ " $FAIL " == *" auth$n:$a "* ]]; then echo "alice@$a: Permission denied (publickey,password)." >&2; rc=1
    elif [[ " $FAIL " == *" quiet$n:$a "* ]]; then echo "  跳過    alice@$a:SSH 密碼登入失敗"; rc=1
    elif [[ " $FAIL " == *" net$n:$a "* ]]; then echo "ssh: connect to host $a port 22: No route to host" >&2; echo "  跳過    alice@$a:SSH 密碼登入失敗"; rc=1
    elif [[ " $FAIL " == *" sudo$n:$a "* ]]; then echo "  跳過    alice@$a:alice 無法使用 docker(不在 docker 群組,sudo 也失敗)"; rc=1
    elif [[ " $FAIL " == *" $n:$a "* ]]; then echo "步驟 $n 壞在 $a"; rc=1
    elif [ -n "${INSTALL_ALL_RESULTS:-}" ]; then echo "$a" >> "$INSTALL_ALL_RESULTS"; fi
done
if [ "$MODE" = overlap ] && [ "$n" -ge 4 ]; then
    touch "$T/meet-$n-$a"
    for ((i=0; i<200; i++)); do [ "$(ls "$T" | grep -c "^meet-$n-")" -lt 3 ] || break; sleep .05; done
    [ "$i" -lt 200 ] || rc=1
fi
exit "$rc"
SH
    done
}
teardown() { [ -z "${T:-}" ] || rm -rf "$T"; }

all() {
    printf 'a\nb\nc\nc\nc\nc\n' | bash -c 'export MAIN=$$; exec bash "$@"' _ "$T/r/ldap/install-all.sh" --scan-user reader --nas 192.0.2.10 \
        --domain example.com --ldap-admin alice --allow-groups g --sudo-groups g -y --password-stdin "$@"
}
later() {
    printf 'c\n' | bash -c 'export MAIN=$$; exec bash "$@"' _ "$T/r/ldap/install-all.sh" --nas 192.0.2.10 --ldap-admin alice -y --password-stdin "$@"
}

@test "步驟順序不變，第 4 步以後每台同時做" {
    MODE=overlap run all --host op@n1,op@n2,op@n3
    echo "$output"; cat "$T/steps"
    [ "$status" -eq 0 ]
    [ "$(cut -d' ' -f1 "$T/steps" | uniq | tr '\n' ' ')" = "1 2 3 4 5 6 " ]
    [ "$(head -2 "$T/steps")" = $'1 op@n1,op@n2,op@n3\n2 alice@n1,alice@n2,alice@n3' ]
    [ "$(grep -c '^6 ' "$T/steps")" -eq 3 ]
    [[ "$output" == *"總共 3 台,完成 3 台,例外 0 台"*"全部完成"* ]]
    [ ! -e "$T/logins" ]
}

@test "某台失敗就不做那台後面的步驟，其他台繼續，重跑指令依步驟分開" {
    FAIL="2:n1 3:n4 6:n3" run all --jobs 2 --host op@n1,op@n2,op@n3,op@n4
    echo "$output"; cat "$T/steps"
    [ "$status" -eq 1 ]
    ! grep -E '^[3-6] alice@n1$' "$T/steps" || false
    ! grep -E '^[4-6] alice@n4$' "$T/steps" || false
    [ "$(grep -c 'alice@n2$' "$T/steps")" -ge 4 ]
    grep -q "步驟 3 壞在 n4" "$T/log/n4.log"
    [[ "$output" == *"總共 4 台,完成 1 台,例外 3 台"* ]]
    [[ "$output" == *"--from 2 --host op@n1"*"--from 3 --host op@n4"*"--from 6 --host op@n3"* ]]
    [[ "$output" == *"--jobs 2"*"--from 2"* ]]
    [[ "$output" != *"全部完成"* ]]
    grep -q '^1 .*--jobs 2' "$T/args"
    ! grep -q '^3 .*--jobs' "$T/args" || false
}

@test "全部失敗就不做後面的步驟" {
    FAIL="1:n1 1:n2" run all --host op@n1,op@n2
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(wc -l < "$T/steps")" -eq 1 ]
    [[ "$output" == *"例外 2 台"*"--from 1 --host op@n1,op@n2"* ]]
}

@test "從第 3 步開始時先用一台確認密碼，密碼錯誤不試其他台" {
    MODE=badpw run later --from 3 --host op@down1,op@n1,op@n2
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(tr '\n' ' ' < "$T/logins")" = "down1 n1 " ]
    [ ! -e "$T/steps" ]
    [[ "$output" == *"密碼錯誤"*"--from 3 --host op@down1,op@n1,op@n2"* ]]
}

@test "第 3 步以後有一台密碼錯誤就不再試還沒做的" {
    FAIL="auth3:n2" run later --from 3 --jobs 1 --host op@n1,op@n2,op@n3
    echo "$output"
    [ "$status" -eq 1 ]
    ! grep -q '^3 alice@n3' "$T/steps" || false
    grep -q '^6 alice@n1' "$T/steps"
    [[ "$output" == *"失敗(密碼被拒或無法使用 sudo)  n2"*"未執行  n3"*"--from 3 --host op@n2,op@n3"* ]]
}

@test "第 5 步有一台 docker 不能用，其他台照做" {
    FAIL="sudo5:n2" run later --from 5 --jobs 1 --host op@n1,op@n2,op@n3
    echo "$output"
    [ "$status" -eq 1 ]
    grep -q '^5 alice@n3' "$T/steps"
    [[ "$output" == *"失敗  n2"* ]]
}

@test "第 3 步先做一台，失敗就不做其他台" {
    FAIL="3:n1" run later --from 3 --host op@n1,op@n2,op@n3
    echo "$output"; cat "$T/steps"
    [ "$status" -eq 1 ]
    [ "$(grep '^3 ' "$T/steps")" = "3 alice@n1" ]
    [[ "$output" == *"未執行  n2"*"未執行  n3"* ]]
}

@test "第 3 步第一台連不上時換下一台先做" {
    FAIL="net3:n1" run later --from 3 --host op@n1,op@n2,op@n3
    echo "$output"; cat "$T/steps"
    [ "$status" -eq 1 ]
    grep -q '^3 alice@n2' "$T/steps"
    grep -q '^3 alice@n3' "$T/steps"
}

@test "第 3 步登入失敗沒有說明原因時停止，連不上的不影響其他台" {
    FAIL="quiet3:n2" run later --from 3 --jobs 1 --host op@n1,op@n2,op@n3
    echo "$output"
    [ "$status" -eq 1 ]
    ! grep -q '^3 alice@n3' "$T/steps" || false
    rm "$T/steps"
    FAIL="net3:n2" run later --from 3 --jobs 1 --host op@n1,op@n2,op@n3
    echo "$output"
    [ "$status" -eq 1 ]
    grep -q '^3 alice@n3' "$T/steps"
}

@test "兩個名稱指到同一台時，從第 3 步開始也在連線前停止" {
    for n in alias six; do
        run later --from 3 --host "op@${n}1,op@${n}2"
        echo "$output"
        [ "$status" -eq 1 ]
        [[ "$output" == *"重複"* ]]
        [ ! -e "$T/steps" ]
        [ ! -e "$T/logins" ]
    done
}

@test "只有用 LDAP 帳號解析時指到同一台，也在連線前停止" {
    run later --from 3 --host op@match1,op@match2
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"重複"* ]]
    [ ! -e "$T/steps" ]
    [ ! -e "$T/logins" ]
}

@test "空的主機清單停止，不改用 CFG_HOSTS" {
    sed -i 's/^CFG_HOSTS=.*/CFG_HOSTS="op@n1"/' "$T/r/ldap/install-all.sh"
    grep -q '^CFG_HOSTS="op@n1"' "$T/r/ldap/install-all.sh"
    printf '# 空的\n\n' > "$T/hosts"
    run all --hosts-file "$T/hosts"
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"主機清單是空的"* ]]
    [ ! -e "$T/steps" ]
}

@test "確認密碼時同一次登入只送一次密碼" {
    MODE=twice run later --from 3 --host op@n1,op@n2
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(cat "$T/seen-pw")" = c ]
    [ "$(tr '\n' ' ' < "$T/logins")" = "n1 " ]
    [[ "$output" == *"密碼錯誤"* ]]
}

@test "沒有真的問密碼就登入成功，不算確認過密碼" {
    MODE=badpw run later --from 3 --host op@keyonly,op@n1,op@n2
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(tr '\n' ' ' < "$T/logins")" = "keyonly n1 " ]
    [ ! -e "$T/steps" ]
}

@test "從第 3 步開始時一台確認過就繼續" {
    run later --from 3 --host op@n1,op@n2
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat "$T/logins")" = n1 ]
    [ "$(cat "$T/seen-pw")" = c ]
    [ "$(wc -l < "$T/steps")" -eq 8 ]
}

@test "第 1 步與第 3 步收到 TERM 都停下子工作並清掉密碼" {
    for n in 1 3; do
        rm -rf "$T/log" "$T/steps" "$T/stopped"
        MODE="term$n" run all --host op@n1,op@n2
        echo "$output"
        [ "$status" -eq 143 ]
        grep -q "$n" "$T/stopped"
        ! grep -q "^$((n+1)) " "$T/steps" || false
        [[ "$output" == *"--from $n --host op@n1,op@n2"* ]]
        ! find /tmp -maxdepth 1 -name 'install-all.*' | grep . || false
    done
}

@test "單台照舊：輸出直接顯示，不建立紀錄檔" {
    FAIL="2:n1" run all --host op@n1
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"步驟 2 壞在 n1"*"第 2 步有機器失敗或被跳過"* ]]
    [[ "$output" != *"總共"* ]]
    [ ! -e "$T/log" ]
}

@test "--hosts-file 加入主機，重複的主機停止" {
    printf 'x op@n1\nn2\n' > "$T/hosts"
    run all --hosts-file "$T/hosts"
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^1 op@n1,n2$' "$T/steps"
    rm "$T/steps"
    run all --host op@n1,other@n1
    [ "$status" -eq 1 ]
    [[ "$output" == *"重複"* ]]
    [ ! -e "$T/steps" ]
}

@test "沒有 -y 時第 3 步以後每步確認一次，Ctrl-C 停止整批" {
    export SHELL=/bin/bash
    sed -i 's/^    flush_stdin$/    :/' "$T/r/ldap/install-all.sh"
    run timeout 60 script -qec "bash $T/r/ldap/install-all.sh --from 3 --nas 192.0.2.10 --ldap-admin alice --host op@n1,op@n2 --no-syslog --no-monitor" /dev/null <<< $'y\nc\ny\nn'
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$(wc -l < "$T/steps")" -eq 2 ]
    [[ "$output" == *"執行第 6 步"*"--from 6 --host op@n1,op@n2"* ]]
    python3 - "$T" <<'PY'
import os, pty, signal, sys, time
T = sys.argv[1]
open(T + "/r/ldap/install-sssd-ldap.sh", "w").write('read -r x\necho "GOT $x"\ntrap "echo child-int; exit 130" INT\nwhile :; do sleep .1; done\n')
pid, fd = pty.fork()
if not pid:
    os.execlp("bash", "bash", T + "/r/ldap/install-all.sh", "--nas", "192.0.2.10", "--domain", "example.com", "--scan-user", "r", "--ldap-admin", "alice", "--host", "op@n1,op@n2")
data, sent = b"", 0
steps = [("開始?[y/N]", "y\n"), ("r 的密碼:", "a\n"), ("op@n1 的密碼:", "b\n"), ("沿用前一個輸入):", "\n"), ("alice 的密碼:", "c\n"), ("install-sssd-ldap.sh)\r\n", "hello\n"), ("GOT hello", "\x03")]
signal.alarm(40)
signal.signal(signal.SIGALRM, lambda *a: (print("停在", sent, repr(data.decode(errors="replace")), flush=True), os._exit(9)))
while True:
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    data += chunk
    if sent < len(steps) and steps[sent][0].encode() in data:
        data = data[data.index(steps[sent][0].encode()) + len(steps[sent][0].encode()):]
        time.sleep(.5)
        os.write(fd, steps[sent][1].encode())
        sent += 1
print(data.decode(errors="replace"))
assert sent == len(steps), sent
assert b"child-int" in data
assert os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]) == 130
PY
}
