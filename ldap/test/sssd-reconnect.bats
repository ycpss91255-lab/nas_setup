#!/usr/bin/env bats

load helper

PW='s3cret pw!'

setup() {
    common_setup
    S="$T/state"; mkdir -p "$S"
    export S MH_LOG_DIR="$T/mh"
    mkstub ssh <<'EOF'
if [ "$1" = -G ]; then
    h="${*: -1}"; u=""
    [[ "$h" != *@* ]] || { u="${h%@*}"; h="${h#*@}"; }
    [ ! -e "$S/resolve" ] || h="$(awk -v a="$h" -v u="$u" -v d="$h" '$1==a && $2==u {d=$3} END {print d}' "$S/resolve")"
    printf 'hostname %s\nport 22\n' "$h"
    exit 0
fi
printf 'ssh-full %s\n' "$*" >> "$T/log/argv"
opts=()
while [ $# -gt 0 ]; do
    case "$1" in
        -o|-i|-l|-p) opts+=("$1" "$2"); shift 2 ;;
        --) shift; break ;;
        -*) opts+=("$1"); shift ;;
        *) break ;;
    esac
done
target="$1"; shift
printf 'ssh %s\n' "$target $*" >> "$T/log/argv"
export HOST="${target#*@}"
[ -e "$S/$HOST.down" ] && { echo "ssh: connect to host $HOST: No route to host" >&2; exit 255; }
if [ -e "$S/$HOST.cut" ] && [[ "$*" == *base64* ]]; then bash -c "$*" | head -n 2; exit 1; fi
if [ -e "$S/$HOST.drop" ]; then bash -c "$*"; exit 255; fi
exec bash -c "$*"
EOF
    mkstub sudo <<'EOF'
echo "$HOST sudo" >> "$T/log/calls"
printf 'sudo %s\n' "$*" >> "$T/log/argv"
case " $* " in *" -S "*) ;; *) echo "sudo: a terminal is required" >&2; exit 1 ;; esac
while [ $# -gt 0 ]; do
    case "$1" in
        -p) prompt="$2"; shift 2 ;;
        -u) shift 2 ;;
        -*) shift ;;
        *) break ;;
    esac
done
if [ ! -e "$S/$HOST.nopasswd" ]; then
    printf '%s' "$prompt" >&2
    IFS= read -r got || got=""
    [ "$got" = "$(cat "$T/pw")" ] || { echo "sudo: 1 incorrect password attempt" >&2; exit 1; }
fi
exec "$@"
EOF
    mkstub sssctl <<'EOF'
echo "$HOST sssctl $*" >> "$T/log/calls"
if IFS= read -r -t 0.2 x; then echo "$HOST STDIN $x" >> "$T/log/calls"; fi
case "$1" in
    domain-list)
        if [ -e "$S/$HOST.domains" ]; then cat "$S/$HOST.domains"; else echo example.test; fi ;;
    domain-status)
        d="${*: -1}"
        f="$S/$HOST.$d"; [ -e "$f" ] || f="$S/$HOST"
        if [ -e "$S/$HOST.stale" ] && [ ! -e "$S/$HOST.probed" ]; then echo "Online status: Online"; exit 0; fi
        if [ -e "$S/$HOST.delay" ]; then
            n="$(cat "$S/$HOST.delay")"
            if [ "$n" -gt 0 ]; then echo $((n - 1)) > "$S/$HOST.delay"; echo "Online status: Offline"; exit 0; fi
        fi
        st="$(cat "$f")"
        case "$st" in Online|Offline) echo "Online status: $st" ;; *) echo "Unable to get online status"; exit 1 ;; esac ;;
esac
EOF
    mkstub systemctl <<'EOF'
echo "$HOST systemctl $*" >> "$T/log/calls"
if IFS= read -r -t 0.2 x; then echo "$HOST STDIN $x" >> "$T/log/calls"; fi
case "$1" in
    is-active) if [ -e "$S/$HOST.inactive" ]; then echo inactive; exit 3; else echo active; fi ;;
    restart)
        if [ -e "$S/meet" ]; then
            touch "$S/meet.$HOST"
            for ((i=0; i<200; i++)); do if [ "$HOST" = h1 ] || [ "$(ls "$S" | grep -c '^meet\.')" -ge 3 ]; then break; fi; /usr/bin/sleep .05; done
            [ "$i" -lt 200 ] || exit 1
        fi
        if [ -e "$S/$HOST.term" ]; then kill -TERM "$(cat "$T/main")"; /usr/bin/sleep 20; fi
        [ -e "$S/$HOST.restart_rc" ] && exit "$(cat "$S/$HOST.restart_rc")"
        [ -e "$S/$HOST.delay_after" ] && cp "$S/$HOST.delay_after" "$S/$HOST.delay"
        rm -f "$S/$HOST.stale"
        if [ -e "$S/$HOST.fixable" ]; then
            echo Online > "$S/$HOST"
            for f in "$S/$HOST".*.dom; do [ -e "$f" ] && echo Online > "${f%.dom}"; done
        fi
        exit 0 ;;
esac
EOF
    mkstub sss_cache <<'EOF'
echo "$HOST sss_cache $*" >> "$T/log/calls"
[ "$1" = -u ] && touch "$S/$HOST.probed"
exit "$(cat "$S/$HOST.sss_cache_rc" 2>/dev/null || echo 0)"
EOF
    mkstub getent <<'EOF'
echo "$HOST getent $*" >> "$T/log/calls"
if IFS= read -r -t 0.2 x; then echo "$HOST STDIN $x" >> "$T/log/calls"; fi
if [ -e "$S/$HOST.stale" ] && [ -e "$S/$HOST.probed" ]; then echo Offline > "$S/$HOST"; echo "alice:x:2001:2001::/:/bin/sh"; exit 0; fi
[ -e "$S/$HOST.nouser" ] && exit 2
[ "$(cat "$S/$HOST")" = Online ] || [ -e "$S/$HOST.cached" ] || exit 2
echo "alice:*:2001:2001::/home/alice:/bin/bash"
EOF
    mkstub sleep <<'EOF'
exit 0
EOF
    printf '%s' "$PW" > "$T/pw"
    : > "$T/log/calls"
}
teardown() { common_teardown; }

mkstub() { { echo '#!/bin/bash'; cat; } > "$T/bin/$1"; chmod +x "$T/bin/$1"; }
host() { echo "$2" > "$S/$1"; }
reconnect() { printf '%s\n' "$PW" | bash /repo/ldap/sssd-reconnect.sh --password-stdin --user alice --wait 3 "$@"; }
row() { grep -E "^\| $1 \|" <<< "$output"; }
nocall() { if grep -qF -- "$1" "$T/log/calls" 2>/dev/null; then echo "不該呼叫:$1"; return 1; fi; }
hcalls() { grep -E "^$1 " "$T/log/calls" 2>/dev/null || true; }

@test "sssd-reconnect:--help 是中文說明" {
    run bash /repo/ldap/sssd-reconnect.sh --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"用法"* ]]
    [[ "$output" == *"--dry-run"* ]]
    [[ "$output" == *"--inventory"* ]]
}

@test "sssd-reconnect:沒給主機或 --user 就停止" {
    run bash -c "printf 'x\n' | bash /repo/ldap/sssd-reconnect.sh --password-stdin --user alice"
    [ "$status" -eq 1 ]
    [[ "$output" == *"主機"* ]]
    run bash -c "printf 'x\n' | bash /repo/ldap/sssd-reconnect.sh --password-stdin h1"
    [ "$status" -eq 1 ]
    [[ "$output" == *"--user"* ]]
}

@test "sssd-reconnect:不合規則的主機名稱就停止" {
    run reconnect 'bad;host'
    [ "$status" -eq 1 ]
    [ ! -e "$T/log/argv" ]
}

@test "sssd-reconnect:沒有終端機也沒有 --password-stdin 就停止,不連線" {
    run bash -c "bash /repo/ldap/sssd-reconnect.sh --user alice h1 </dev/null"
    [ "$status" -eq 1 ]
    [[ "$output" == *"--password-stdin"* ]]
    [ ! -e "$T/log/argv" ]
}

@test "sssd-reconnect:Online 的主機不清快取、不重啟" {
    host h1 Online
    run reconnect h1
    echo "$output"
    [ "$status" -eq 0 ]
    nocall 'h1 sss_cache -E'
    nocall 'h1 systemctl restart'
    [[ "$(row h1)" == *"Online"*"不用"*"OK"* ]]
}

@test "sssd-reconnect:Offline 的主機清快取、重啟後變 Online" {
    host h1 Offline; touch "$S/h1.fixable"
    run reconnect h1
    echo "$output"
    [ "$status" -eq 0 ]
    hcalls h1 | grep -qx 'h1 sss_cache -E'
    hcalls h1 | grep -qx 'h1 systemctl restart sssd'
    [ "$(hcalls h1 | grep -n "sss_cache -E" | cut -d: -f1)" -lt "$(hcalls h1 | grep -n 'systemctl restart' | cut -d: -f1)" ]
    [[ "$(row h1)" == *"Offline"*"已重連"*"Online"*"OK"* ]]
}

@test "sssd-reconnect:重啟後還是 Offline 算失敗" {
    host h1 Offline
    run reconnect h1
    echo "$output"
    [ "$status" -eq 2 ]
    hcalls h1 | grep -q 'systemctl restart sssd'
    [[ "$(row h1)" == *"失敗"* ]]
}

@test "sssd-reconnect:sss_cache 失敗也會重啟 sssd" {
    host h1 Offline; touch "$S/h1.fixable"; echo 1 > "$S/h1.sss_cache_rc"
    run reconnect h1
    echo "$output"
    hcalls h1 | grep -q 'systemctl restart sssd'
    [ "$status" -eq 0 ]
}

@test "sssd-reconnect:--dry-run 只檢查,不清快取、不重啟" {
    host h1 Offline; touch "$S/h1.fixable" "$S/h1.cached"
    host h2 Online
    run reconnect --dry-run h1 h2
    echo "$output"
    [ "$status" -eq 2 ]
    nocall 'sss_cache'
    nocall 'systemctl restart'
    hcalls h1 | grep -q 'sssctl domain-status'
    [[ "$(row h1)" == *"Offline"*"會重連"* ]]
    [[ "$(row h2)" == *"Online"*"OK"* ]]
}

@test "sssd-reconnect:驗證用 getent -s sss 查指定帳號" {
    host h1 Online
    run reconnect h1
    [ "$status" -eq 0 ]
    hcalls h1 | grep -qx 'h1 getent -s sss passwd alice'
}

@test "sssd-reconnect:Online 但查不到帳號算失敗" {
    host h1 Online; touch "$S/h1.nouser"
    run reconnect h1
    echo "$output"
    [ "$status" -eq 2 ]
    [[ "$(row h1)" == *"查不到"*"失敗"* ]]
}

@test "sssd-reconnect:一台連不上,其他台照跑,每台一列" {
    host h1 Online; touch "$S/h1.down"
    host h2 Offline; touch "$S/h2.fixable"
    run reconnect h1 h2
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$(row h1)" == *"連不上"* ]]
    [[ "$(row h2)" == *"已重連"*"OK"* ]]
}

@test "sssd-reconnect:sudo 密碼錯誤標成密碼錯誤,不動作" {
    host h1 Offline; touch "$S/h1.fixable"
    printf '%s' 'other' > "$T/pw"
    run reconnect h1
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$(row h1)" == *"密碼錯誤"* ]]
    nocall 'sss_cache'
}

@test "sssd-reconnect:sudo 密碼只走標準輸入,不出現在參數與輸出" {
    host h1 Offline; touch "$S/h1.fixable"
    host h2 Online; touch "$S/h2.nopasswd"
    run reconnect h1 h2
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(grep -cF -- "$PW" "$T/log/argv")" -eq 0 ]
    [[ "$output" != *"$PW"* ]]
    grep -q 'sudo -S' "$T/log/argv"
}

@test "sssd-reconnect:sssd 沒在執行不動作,另外列出" {
    host h1 Offline; touch "$S/h1.inactive"
    run reconnect h1
    echo "$output"
    [ "$status" -eq 2 ]
    nocall 'h1 sssctl'
    nocall 'h1 systemctl restart'
    [[ "$(row h1)" == *"sssd 沒在執行"* ]]
}

@test "sssd-reconnect:多個網域有一個 Offline 就重連,implicit_files 不算" {
    printf '%s\n' implicit_files a.test b.test > "$S/h1.domains"
    host h1 Offline
    echo Online > "$S/h1.a.test"
    echo Offline > "$S/h1.b.test"; touch "$S/h1.b.test.dom" "$S/h1.fixable"
    run reconnect h1
    echo "$output"
    [ "$status" -eq 0 ]
    nocall 'h1 sssctl domain-status -o implicit_files'
    hcalls h1 | grep -q 'systemctl restart sssd'
}

@test "sssd-reconnect:--inventory 讀清單,跳過註解與空行,和參數合併" {
    host h1 Online; host h2 Online; host h3 Online
    printf '# 註解\nh1\n\n  h2  \n' > "$T/inv"
    run reconnect --inventory "$T/inv" h3
    echo "$output"
    [ "$status" -eq 0 ]
    row h1; row h2; row h3
    [ "$(grep -c '^| h' <<< "$output")" -eq 3 ]
}

@test "sssd-reconnect:主機重複就停止" {
    run reconnect --hosts h1,h2 h1
    [ "$status" -eq 1 ]
    [[ "$output" == *"重複"* ]]
}

@test "sssd-reconnect:清單結尾是註解或空行也照常執行" {
    host h1 Online
    printf 'h1\n# 最後一行是註解\n\n' > "$T/inv"
    run reconnect --inventory "$T/inv"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$(row h1)" == *"OK"* ]]
}

@test "sssd-reconnect:選項少了值就停止,不會把下一個選項當成值" {
    run reconnect --identity --dry-run h1
    [ "$status" -eq 1 ]
    [ ! -e "$T/log/argv" ]
    run bash -c "printf 'x\n' | bash /repo/ldap/sssd-reconnect.sh --password-stdin h1 --user"
    [ "$status" -eq 1 ]
    [[ "$output" == *"--user"* ]]
}

@test "sssd-reconnect:私鑰讀不到、帳號是純數字、密碼空白都在連線前停止" {
    run reconnect --identity "$T/nokey" h1
    [ "$status" -eq 1 ]
    run bash -c "printf 'x\n' | bash /repo/ldap/sssd-reconnect.sh --password-stdin --user 1234 h1"
    [ "$status" -eq 1 ]
    run bash -c "printf '\n' | bash /repo/ldap/sssd-reconnect.sh --password-stdin --user alice h1"
    [ "$status" -eq 1 ]
    [ ! -e "$T/log/argv" ]
}

@test "sssd-reconnect:--wait 有前導 0 也當十進位" {
    host h1 Offline; touch "$S/h1.fixable"
    run bash -c "printf '%s\n' '$PW' | bash /repo/ldap/sssd-reconnect.sh --password-stdin --user alice --wait 08 h1"
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "sssd-reconnect:重啟後過幾秒才回到 Online 要等它" {
    host h1 Offline; touch "$S/h1.fixable"; echo 2 > "$S/h1.delay_after"
    run reconnect h1
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$(row h1)" == *"已重連"*"Online"*"OK"* ]]
}

@test "sssd-reconnect:等超過 --wait 還沒 Online 算失敗" {
    host h1 Offline; touch "$S/h1.fixable"; echo 50 > "$S/h1.delay_after"
    run reconnect h1
    echo "$output"
    [ "$status" -eq 2 ]
    [[ "$(row h1)" == *"已重啟"*"Offline"*"失敗"* ]]
}

@test "sssd-reconnect:systemctl restart 失敗算失敗" {
    host h1 Offline; touch "$S/h1.fixable"; echo 1 > "$S/h1.restart_rc"
    run reconnect h1
    echo "$output"
    [ "$status" -eq 2 ]
    [[ "$(row h1)" == *"重啟失敗"*"失敗"* ]]
}

@test "sssd-reconnect:停擺期間沒查詢過、看起來 Online 的主機,先讓它實際查一次再判斷" {
    host h1 Online; touch "$S/h1.stale"
    run reconnect h1
    echo "$output"
    [ "$status" -eq 2 ]
    hcalls h1 | grep -qx 'h1 sss_cache -u alice'
    hcalls h1 | grep -q 'systemctl restart sssd'
    [[ "$(row h1)" == *"Offline"*"失敗"* ]]
}

@test "sssd-reconnect:查不到狀態不動作,算失敗" {
    host h1 Weird
    run reconnect h1
    echo "$output"
    [ "$status" -eq 2 ]
    nocall 'h1 systemctl restart'
    [[ "$(row h1)" == *"查不到狀態"*"失敗"* ]]
}

@test "sssd-reconnect:沒有 sssctl 不動作" {
    host h1 Offline; rm "$T/bin/sssctl"
    run reconnect h1
    echo "$output"
    [ "$status" -eq 2 ]
    nocall 'h1 systemctl restart'
    [[ "$(row h1)" == *"沒有 sssctl"* ]]
}

@test "sssd-reconnect:遠端中途斷掉算中途失敗;ssh 回 255 一律算連不上" {
    host h1 Online; touch "$S/h1.cut"
    host h2 Online; touch "$S/h2.drop"
    run reconnect h2
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$(row h2)" == *"連不上"* ]]
    run reconnect h1 h2
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$(row h1)" == *"中途失敗"* ]]
    [[ "$(row h2)" == *"連不上"* ]]
    nocall 'systemctl restart'
}

@test "sssd-reconnect:sudo 密碼錯誤就停,不再連後面的主機" {
    host h1 Online; host h2 Online
    printf '%s' 'other' > "$T/pw"
    run reconnect h1 h2
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$(row h1)" == *"密碼錯誤"* ]]
    [[ "$(row h2)" == *"未執行"* ]]
    [ "$(grep -c '^ssh h2' "$T/log/argv")" -eq 0 ]
}

@test "sssd-reconnect:用 sudo -S -k、ssh 不配終端機,沒被 sudo 讀走的密碼也讀不到" {
    host h1 Online; touch "$S/h1.nopasswd"
    run reconnect h1
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q "sudo -S -k -p" "$T/log/argv"
    grep '^ssh-full' "$T/log/argv" | grep -q 'RequestTTY=no'
    grep '^ssh-full' "$T/log/argv" | grep -q 'BatchMode=yes'
    nocall 'STDIN'
}

@test "sssd-reconnect:多個網域第一個 Offline 也會重連" {
    printf '%s\n' a.test b.test > "$S/h1.domains"
    host h1 Offline
    echo Offline > "$S/h1.a.test"; touch "$S/h1.a.test.dom"
    echo Online > "$S/h1.b.test"; touch "$S/h1.fixable"
    run reconnect h1
    echo "$output"
    [ "$status" -eq 0 ]
    hcalls h1 | grep -q 'domain-status -o a.test'
    hcalls h1 | grep -q 'domain-status -o b.test'
    hcalls h1 | grep -q 'systemctl restart sssd'
}

@test "sssd-reconnect:--all 連 Online 的主機也清快取並重啟" {
    host h1 Online; touch "$S/h1.fixable"
    run reconnect --all h1
    echo "$output"
    [ "$status" -eq 0 ]
    hcalls h1 | grep -qx 'h1 sss_cache -E'
    hcalls h1 | grep -qx 'h1 systemctl restart sssd'
}

@test "sssd-reconnect:說明與文件用中性的 sudo 密碼描述" {
    run bash /repo/ldap/sssd-reconnect.sh --help
    [ "$status" -eq 0 ]
    [[ "$output" != *"共用"* ]]
    sec="$(sed -n '/^# sssd-reconnect/,/^# /p' /repo/ldap/README.md | grep 'sudo 密碼')"
    [ -n "$sec" ]
    [[ "$sec" != *"共用"* ]]
    [[ "$sec" != *"問一次"* ]]
    [[ "$output" != *"拿去試其他主機"* ]]
    [[ "$output" != *"問一次"* ]]
}

@test "sssd-reconnect:終端機提示寫出登入帳號" {
    host h1 Online
    run script -qec "bash /repo/ldap/sssd-reconnect.sh --user alice --login lab-admin --wait 3 h1" /dev/null <<< "$PW"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"lab-admin 的 sudo 密碼"* ]]
    [[ "$output" != *"共用"* ]]
    run script -qec "bash /repo/ldap/sssd-reconnect.sh --user alice --wait 3 h1" /dev/null <<< "$PW"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"登入帳號的 sudo 密碼"* ]]
    [[ "$output" != *"共用"* ]]
}

@test "sssd-reconnect:多台時先做一台，再同時重啟其他台，表格照輸入順序" {
    touch "$S/meet"
    for h in h1 h2 h3 h4 h5; do host "$h" Offline; touch "$S/$h.fixable"; done
    run reconnect h1 h2 h3 h4 h5
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(grep -o '^| h[1-5]' <<< "$output" | tr -d '| \n')" = h1h2h3h4h5 ]
    [[ "$output" == *"總共 5 台,OK 5 台,例外 0 台"* ]]
    [ "$(grep -c '^sudo -S -k -p SR-ASKED true' "$T/log/argv")" -eq 1 ]
    ! grep -rqF -- "$PW" "$T/mh" || false
}

@test "sssd-reconnect:排在前面的主機不用重啟時，第一台要重啟的仍單獨先做" {
    host h1 Online
    host h2 Online; touch "$S/h2.inactive"
    host h3 Offline
    host h4 Offline; touch "$S/h4.fixable"
    host h5 Offline; touch "$S/h5.fixable"
    host h6 Offline; touch "$S/h6.fixable"
    run reconnect h1 h2 h3 h4 h5 h6
    echo "$output"
    [ "$status" -eq 2 ]
    grep -q 'h3 systemctl restart' "$T/log/calls"
    nocall 'h4 systemctl restart'
    nocall 'h5 systemctl restart'
    nocall 'h6 systemctl restart'
    [[ "$(row h1)" == *"OK"* ]]
    [[ "$(row h4)" == *"未執行"* ]]
}

@test "sssd-reconnect:重啟後沒恢復就不再重啟還沒做的，連不上與沒動作的不影響其他台" {
    host h1 Online; touch "$S/h1.down"
    host h2 Online; touch "$S/h2.nouser"
    host h3 Offline
    host h4 Offline; touch "$S/h4.fixable"
    run reconnect --jobs 2 h1 h2 h3 h4
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$(row h1)" == *"連不上"* ]]
    [[ "$(row h2)" == *"查不到"*"失敗"* ]]
    [[ "$(row h3)" == *"已重啟"*"失敗"* ]]
    [[ "$(row h4)" == *"未執行"* ]]
    nocall 'h4 systemctl restart'
    [[ "$output" == *"--user alice --wait 3 --jobs 2 --hosts h1,h2,h3,h4"* ]]
}

@test "sssd-reconnect:等待時間到了才恢復的主機算成功，其他台繼續" {
    for h in h1 h2; do host "$h" Offline; touch "$S/$h.fixable"; done
    echo 1 > "$S/h1.delay_after"
    run bash -c 'printf "%s\n" "$1" | bash /repo/ldap/sssd-reconnect.sh --password-stdin --user alice --wait 0 h1 h2' _ "$PW"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$(row h1)" == *"已重啟"*"OK"* ]]
    [[ "$(row h2)" == *"OK"* ]]
}

@test "sssd-reconnect:免密碼的主機不能證明密碼正確，錯誤時全部都不動" {
    host h1 Offline; touch "$S/h1.nopasswd" "$S/h1.fixable"
    host h2 Offline; host h3 Offline
    printf '%s' other > "$T/pw"
    run reconnect h1 h2 h3
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$(row h1)" == *"未執行"* ]]
    [[ "$(row h2)" == *"密碼錯誤"* ]]
    [[ "$(row h3)" == *"未執行"* ]]
    nocall 'systemctl restart'
    [ "$(grep -c '^ssh h3' "$T/log/argv")" -eq 0 ]
}

@test "sssd-reconnect:密碼被拒的訊息是其他語系時也停止" {
    host h1 Online; host h2 Online
    printf '%s' other > "$T/pw"
    sed -i 's/sudo: 1 incorrect password attempt/密碼不對/' "$T/bin/sudo"
    run reconnect h1 h2
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$(row h1)" == *"密碼錯誤"* ]]
    [[ "$(row h2)" == *"未執行"* ]]
}

@test "sssd-reconnect:--dry-run 多台時，一台中途失敗其他台照查" {
    host h1 Online; touch "$S/h1.drop"
    host h2 Online
    run reconnect --dry-run h1 h2
    echo "$output"
    [[ "$(row h2)" == *"OK"* ]]
}

@test "sssd-reconnect:收到 TERM 時停派並回傳 143" {
    for h in h1 h2 h3; do host "$h" Offline; touch "$S/$h.fixable"; done
    touch "$S/h1.term"
    printf '%s\n' "$PW" > "$T/in"
    run bash -c 'echo $$ > "$T/main"; exec bash /repo/ldap/sssd-reconnect.sh --password-stdin --user alice --wait 3 h1 h2 h3 < "$T/in"'
    echo "$output"
    [ "$status" -eq 143 ]
    [[ "$(row h1)" == *"已中斷"* ]]
    [[ "$(row h2)" == *"未執行"* ]]
    nocall 'h2 systemctl restart'
}

@test "sssd-reconnect:兩個名稱用登入帳號解析後指到同一台時，連線前停止" {
    for h in h1 h2 h3 h4; do host "$h" Online; done
    printf 'h2 op same\nh3 op same\n' > "$S/resolve"
    run reconnect --login op --all --jobs 2 h1 h2 h3 h4
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"h2 和 h3 是同一台"* ]]
    nocall 'systemctl restart'
    ! grep -q '^ssh ' "$T/log/argv" || false
}
