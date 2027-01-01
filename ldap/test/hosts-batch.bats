#!/usr/bin/env bats

DISRUPTIVE=(install-nas-folders remove-nas-folders)
ALL=(install-nas-folders remove-nas-folders install-docker-access)

setup() {
    [ -f /.dockerenv ] && [ "$EUID" = 0 ] || skip "只在測試容器以 root 執行"
    T="$(mktemp -d)"
    export T XDG_STATE_HOME="$T/state"
    cat > "$T/run.sh" <<'R'
source "/repo/ldap/$1.sh"; shift
echo "$$" > "$T/pid"
check_ssh_version() { :; }
ssh_resolve() { :; }
ask_settings() { NAS_HOST=192.0.2.10; P_KIND=(shared); P_FOLDER=(box); P_REL=("my box"); }
ask_hosts() {
    local h i=0 pws=($PWS)
    for h in $HOSTS; do
        T_HOST+=("$h"); T_USER+=(u); T_SHOW+=("u@$h"); T_ROOT+=(0); T_INFO+=("")
        ( umask 077; echo "${pws[$i]:-pw}" > "$WORK/pw.$i" ); i=$((i + 1))
    done
}
event() { echo "$*" >> "$T/events"; }
r_open() {
    event "登入 ${T_HOST[$1]}"
    case " $KEYONLY " in *" ${T_HOST[$1]} "*) echo 'u@host: Permission denied (publickey).' >&2; return 255 ;; esac
    case " $OFFLINE " in *" ${T_HOST[$1]} "*) echo 'ssh: connect to host: Connection refused' >&2; return 255 ;; esac
    : > "$WORK/pw.$1.asked"
    case " $WRONG " in *" ${T_HOST[$1]} "*) echo 'u@host: Permission denied (password).' >&2; return 255 ;; esac
}
r_scp() { :; }
r_ssh() {
    case "$2" in
        'id -u') echo 1000 ;;
        *mktemp*) mkdir -p "$T/remote"; mktemp -d "$T/remote/XXXXXX" ;;
        'rm -rf '*) bash -c "$2" ;;
        getent*) echo 2000 ;;
        *nsswitch*) return 1 ;;
    esac
}
r_ssh_in() {
    local h="${T_HOST[$1]}" n
    cat > /dev/null
    case "$2" in
        *' -v') case " $NOSUDO " in *" $h "*) return 1 ;; esac; return 0 ;;
        *installed*) if [ "$h" = "$ABSENT" ]; then echo absent; else echo installed; fi; return 0 ;;
    esac
    event "開始 $h"
    echo "==> 步驟 $h"
    : > "$T/in.$h"
    if [ -n "$BARRIER" ] && [ "$h" != "$FIRST" ]; then
        for n in {1..200}; do
            [ "$(ls "$T"/in.* | grep -v "/in.$FIRST\$" | wc -l)" -lt "$BARRIER" ] || break
            sleep .05
        done
        [ "$n" -lt 200 ] || { event "沒有重疊 $h"; return 1; }
    fi
    [ "$h" != "$HOLD" ] || sleep 30
    event "結束 $h"
    case " $FAIL " in *" $h "*) return 77 ;; esac
}
main --yes "$@"
R
    export HOSTS='' PWS='' WRONG='' OFFLINE='' ABSENT='' BARRIER='' FIRST='' HOLD='' FAIL='' NOSUDO='' KEYONLY=''
}

teardown() {
    [ -n "${T:-}" ] || return 0
    rm -rf "$T"
}

batch() {
    rm -f "$T/events" "$T"/in.*
    touch "$T/events"
    run timeout -k 3 60 script -qec "bash $T/run.sh $*" /dev/null
    output="${output//$'\r'/}"
    echo "$output"
    cat "$T/events"
}

events() { grep "^$1 " "$T/events" | sort | tr '\n' ' '; }
retry_line() { grep -A1 '^只重跑這些主機:$' <<< "$output" | tail -1; }

@test "資料夾安裝與移除先做一台，成功後其他台同時做" {
    for s in "${DISRUPTIVE[@]}"; do
        HOSTS='a b c d' FIRST=a BARRIER=2 batch "$s"
        [ "$status" -eq 0 ]
        [ "$(events 結束)" = '結束 a 結束 b 結束 c 結束 d ' ]
        [ "$(grep -E '^(開始|結束) ' "$T/events" | head -2 | tr '\n' ' ')" = '開始 a 結束 a ' ]
        [[ $output == *'總共 4 台,完成或不用處理 4 台,例外 0 台'* ]]
        [[ $output != *只重跑這些主機* ]]
    done
}

@test "docker 權限兩台直接同時做" {
    HOSTS='a b' BARRIER=2 batch install-docker-access
    [ "$status" -eq 0 ]
    [ "$(events 結束)" = '結束 a 結束 b ' ]
}

@test "docker 權限一台失敗其他照做，給可以直接用的重跑指令" {
    HOSTS='a b c' FAIL=a batch install-docker-access --group "'my group'" --jobs 1
    [ "$status" -eq 1 ]
    [ "$(events 結束)" = '結束 a 結束 b 結束 c ' ]
    [[ $output == *'總共 3 台,完成或不用處理 2 台,例外 1 台'* && $output != *未執行* ]]
    [ "$(retry_line)" = 'bash /repo/ldap/install-docker-access.sh --yes --jobs 1 --group my\ group --host u@a' ]
    HOSTS='a b' FAIL=b batch install-docker-access --remove
    [ "$status" -eq 1 ]
    [[ $(retry_line) == *' --remove --host u@b' ]]
}

@test "資料夾安裝失敗就不再開始下一台，重跑指令保留設定並列出沒做的" {
    HOSTS='a b c' FAIL=a batch install-nas-folders
    [ "$status" -eq 1 ]
    [ "$(events 開始)" = '開始 a ' ]
    [[ $output == *'失敗    u@a'*'未執行  u@b'*'未執行  u@c'* ]]
    [[ $(retry_line) == *' --nas 192.0.2.10 --shared box:my\ box --host u@a,u@b,u@c' ]]
}

@test "每台各有紀錄檔，同一組密碼先試一台，錯了不拿去試其他主機" {
    for s in "${ALL[@]}"; do
        rm -rf "$T/state"
        HOSTS='a b c d' PWS='p1 p1 p2 p1' WRONG='a b d' batch "$s"
        [ "$status" -eq 1 ]
        [ "$(events 登入)" = '登入 a 登入 c ' ]
        [ "$(events 結束)" = '結束 c ' ]
        [[ $output == *'用同一組密碼,那台沒有通過,這台沒有試'* ]]
        [[ $output == *'跳過    u@b:和 u@a 用同一組密碼'* && $output != *'/b.log'* ]]
        [[ $(retry_line) == *'u@a'*'u@b'*'u@d'* && $(retry_line) != *'u@c'* ]]
        for h in a c; do [ -s "$(find "$T/state" -name "$h.log")" ]; done
        ! grep -rqE '\b(p1|p2)\b' "$T/state" || false
    done
}

@test "連不上的主機不能證明密碼正確，下一台仍單獨先試" {
    HOSTS='a b c' OFFLINE=a WRONG='b c' batch install-docker-access
    [ "$status" -eq 1 ]
    [ "$(grep '^登入 ' "$T/events" | tr '\n' ' ')" = '登入 a 登入 b ' ]
    HOSTS='a b c' OFFLINE=a batch install-docker-access
    [ "$status" -eq 1 ]
    [ "$(events 結束)" = '結束 b 結束 c ' ]
}

@test "沒有送出密碼就被拒絕的主機只算自己失敗" {
    for s in "${ALL[@]}"; do
        HOSTS='a b c' KEYONLY=a batch "$s"
        [ "$status" -eq 1 ]
        [ "$(events 結束)" = '結束 b 結束 c ' ]
        [[ $output != *'用同一組密碼'* ]]
    done
}

@test "沒裝過的機器不用移除，不算失敗，檢查的提醒會顯示" {
    HOSTS='a b c' ABSENT=b batch remove-nas-folders
    [ "$status" -eq 0 ]
    [ "$(events 結束)" = '結束 a 結束 c ' ]
    [[ $output == *不用移除*u@b* ]]
    HOSTS='a b' batch install-nas-folders
    [[ $output == *'u@b 看起來還沒設 LDAP 登入'*摘要* ]]
}

@test "重複的目標機器在檢查前停下" {
    HOSTS='a a' batch install-docker-access
    [ "$status" -ne 0 ]
    [[ $output == *目標機器重複* ]]
    [ ! -s "$T/events" ]
}

@test "中斷時停下進行中的工作並清掉兩邊的暫存" {
    for s in "${ALL[@]}"; do
        rm -rf "$T/events" "$T/pid" "$T/remote"
        HOSTS='a b c' HOLD=a script -qec "bash $T/run.sh $s --jobs 1" /dev/null > "$T/out" 2>&1 < /dev/null 3>&- &
        job=$!
        for _ in {1..200}; do if grep -qs '^開始 a' "$T/events"; then break; fi; sleep .05; done
        kill -TERM "$(cat "$T/pid")"
        rc=0
        wait "$job" || rc=$?
        cat "$T/out" "$T/events"
        [ "$rc" -eq 143 ]
        [ "$(events 開始)" = '開始 a ' ]
        [ -z "$(events 結束)" ]
        [ -z "$(ls -A "$T/remote")" ]
        [ -z "$(find /tmp -maxdepth 1 \( -name 'nas-folders*' -o -name 'docker-access*' \))" ]
        grep -q '已中斷' "$T/out"
        grep -q '重跑前請先確認' "$T/out"
        grep -A1 '^只重跑這些主機' "$T/out" | grep -q 'u@a,u@b,u@c'
    done
}

@test "單台不載入多台模組，輸出照舊" {
    for s in "${ALL[@]}"; do
        HOSTS=a FAIL=a batch "$s"
        [ "$status" -eq 1 ]
        [[ $output == *'==> 檢查 u@a'*'  通過    u@a'*'==> ========== u@a =========='*'==> 步驟 a'*'==> 結果'*'  失敗    u@a'* ]]
        [[ $output != *只重跑這些主機* ]]
        [ ! -e "$T/state" ]
    done
}

@test "主機清單檔只問一次密碼，同時數量不合規則就停" {
    printf 'n1 u@h1 # 說明\nn2 u@h2\n' > "$T/hosts"
    sed -i '/^ask_hosts() {/,/^}/d' "$T/run.sh"
    cat > "$T/drive.py" <<'PY'
import os, pty, sys
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", os.environ["T"] + "/run.sh", *sys.argv[1:]])
data = b""
asked = 0
while True:
    try:
        chunk = os.read(fd, 4096)
    except OSError:
        break
    if not chunk:
        break
    data += chunk
    while data.count("的密碼:".encode()) > asked:
        asked += 1
        os.write(fd, b"secret-word\n")
print(data.decode(errors="replace").replace("\r", ""))
print("詢問", asked)
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
PY
    for s in "${ALL[@]}"; do
        : > "$T/events"
        run timeout 60 python3 "$T/drive.py" "$s" --hosts-file "$T/hosts"
        echo "$output"
        [ "$status" -eq 0 ]
        [[ $output == *'詢問 1'* && $output != *secret-word* ]]
        [ "$(events 結束)" = '結束 h1 結束 h2 ' ]
        for j in 0 51 x; do
            batch "$s" --hosts-file "$T/hosts" --jobs "$j"
            [ "$status" -ne 0 ]
            [ ! -s "$T/events" ]
        done
    done
}

@test "sudo 驗證失敗時，同一組密碼也不拿去試其他主機" {
    for s in "${ALL[@]}"; do
        HOSTS='a b c' PWS='p1 p1 p2' NOSUDO=a batch "$s"
        [ "$status" -eq 1 ]
        [ "$(events 登入)" = '登入 a 登入 c ' ]
        [ "$(events 結束)" = '結束 c ' ]
    done
}

@test "全部沒通過檢查時仍有總數與重跑指令，沒裝過的也算進總數" {
    for s in "${ALL[@]}"; do
        HOSTS='a b' OFFLINE='a b' batch "$s"
        [ "$status" -eq 1 ]
        [[ $output == *'例外 2 台'* && $(retry_line) == *' --host u@a,u@b' ]]
    done
    HOSTS='a b c' ABSENT=b batch remove-nas-folders
    [[ $output == *'總共 3 台'* ]]
    sed -i 's/"$h" = "$ABSENT"/-n "$ABSENT"/' "$T/run.sh"
    HOSTS='a b' ABSENT=all batch remove-nas-folders
    [ "$status" -eq 0 ]
    [[ $output == *'總共 2 台'* ]]
}
