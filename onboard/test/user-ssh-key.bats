#!/usr/bin/env bats

T=""

setup() {
    [ -f "${FLEET_DOCKERENV:-/.dockerenv}" ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"
    export T HOME="$T/home" PATH="$T/bin:$PATH"
    SCRIPT="$BATS_TEST_DIRNAME/../user-ssh-key.sh"
    GUIDE="$T/README.md"
    KEY="$HOME/.ssh/key-a"
    CONFIG="$HOME/.ssh/config"
    LAB="$HOME/.ssh/config.d/lab-hosts.conf"
    NAME=user-a
    A=host-a.example.org
    B=host-b.example.org
    C=host-c.example.org
    AUTH="$T/remote/$B/.ssh/authorized_keys"
    mkdir -p "$HOME/.ssh" "$T/bin" "$T/log"
    printf '%s\n' 'private-marker-a' > "$KEY"
    printf '%s\n' 'ssh-ed25519 AAAAkeyA user-a' > "$KEY.pub"
    cat > "$GUIDE" <<'GUIDE'
其他服務 `other.example.org`

| 短名稱 | 備註 | 完整名稱 |
| --- | --- | --- |
| `short-a` | `note-a.example.org` | `host-a.example.org` |
| `short-b` | `note-b.example.org` | `host-b.example.org` |
GUIDE
    : > "$T/calls"
    cat > "$T/bin/ssh" <<'SSH'
#!/usr/bin/env bash
set -euo pipefail
echo call >> "$T/calls"
log="$T/log/$(wc -l < "$T/calls")"
printf '%s\n' "$@" > "$log.args"
cat > "$log.stdin"
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o|-i) shift 2 ;;
        -*) shift ;;
        *) break ;;
    esac
done
host="${1#*@}"
shift
case "$host" in
    host-a.example.org) ;;
    host-b.example.org) if [ "$*" = true ]; then exit 255; fi ;;
    *) exit 255 ;;
esac
export HOME="$T/remote/$host"
mkdir -p "$HOME"
cd "$HOME"
sh -c "$*" < "$log.stdin"
SSH
    cat > "$T/bin/ssh-keygen" <<'KEYGEN'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$T/keygen"
[ "$1" = -t ] && [ "$2" = ed25519 ] && [ "$3" = -f ] || exit 1
printf '%s\n' 'private-marker-new' > "$4"
printf '%s\n' 'ssh-ed25519 AAAAnew user-a' > "$4.pub"
KEYGEN
    chmod +x "$T/bin/ssh" "$T/bin/ssh-keygen"
}

teardown() {
    [ -n "${T:-}" ] || return 0
    rm -rf "$T"
}

invoke() {
    local action="$1"
    shift
    bash "$SCRIPT" "$action" --user "$NAME" --guide "$GUIDE" --yes "$@" < /dev/null
}

install_key() { invoke setup --key "$KEY"; }

fail_first() {
    sed -i '4a | `short-c` | - | `host-c.example.org` |' "$GUIDE"
}

@test "user-ssh-key:腳本沒有註解行,啟用嚴格模式" {
    grep -qxF 'set -euo pipefail' "$SCRIPT"
    run grep -nE '^[[:space:]]*#([^!]|$)' "$SCRIPT"
    [ "$status" -eq 1 ]
}

@test "user-ssh-key:--help 顯示中文用法" {
    run bash "$SCRIPT" --help
    [ "$status" -eq 0 ]
    for word in 用法 setup remove --guide --user --key --new --yes; do
        [[ "$output" == *"$word"* ]]
    done
}

@test "user-ssh-key:只取完整名稱欄,已設定的主機只試一次" {
    run install_key
    [ "$status" -eq 0 ]
    [[ "$output" == *已設定* ]]
    [ "$(wc -l < "$T/calls")" -eq 3 ]
    grep -qxF "$NAME@$A" "$T/log/1.args"
    grep -qxF "$NAME@$B" "$T/log/2.args"
    grep -qxF "$NAME@$B" "$T/log/3.args"
    for i in 1 2; do
        grep -qxF BatchMode=yes "$T/log/$i.args"
        grep -qxF IdentitiesOnly=yes "$T/log/$i.args"
        grep -A1 -xF -- -i "$T/log/$i.args" | grep -qxF "$KEY"
        [ "$(tail -1 "$T/log/$i.args")" = true ]
    done
    grep -qxF NumberOfPasswordPrompts=1 "$T/log/3.args"
    grep -qxF PreferredAuthentications=keyboard-interactive,password "$T/log/3.args"
}

@test "user-ssh-key:找不到完整名稱欄就停止" {
    sed -i 's/完整名稱/其他/' "$GUIDE"
    run install_key
    [ "$status" -ne 0 ]
    [ ! -s "$T/calls" ]
}

@test "user-ssh-key:--key 只透過 stdin 傳公鑰,私鑰不出現在任何呼叫" {
    run install_key
    [ "$status" -eq 0 ]
    diff "$KEY.pub" "$T/log/3.stdin"
    run grep -F private-marker-a "$T/log/"*
    [ "$status" -eq 1 ]
    rm "$KEY"
    run install_key
    [ "$status" -eq 0 ]
}

@test "user-ssh-key:缺少公鑰就停止" {
    rm "$KEY.pub"
    run install_key
    [ "$status" -ne 0 ]
    [ ! -s "$T/calls" ]
}

@test "user-ssh-key:--yes 必須指定 key" {
    run invoke setup
    [ "$status" -ne 0 ]
    [ ! -e "$T/keygen" ]
    [ ! -s "$T/calls" ]
}

@test "user-ssh-key:--new 不覆蓋既有私鑰" {
    rm "$KEY.pub"
    run invoke setup --new "$KEY"
    [ "$status" -ne 0 ]
    [ "$(cat "$KEY")" = private-marker-a ]
    [ ! -e "$T/keygen" ]
    [ ! -s "$T/calls" ]
}

@test "user-ssh-key:--new 產生 ed25519 並安裝新公鑰" {
    run invoke setup --new "$KEY-new"
    [ "$status" -eq 0 ]
    [ "$(cat "$T/keygen")" = "-t ed25519 -f $KEY-new" ]
    diff "$KEY-new.pub" "$AUTH"
}

@test "user-ssh-key:密碼登入後加入公鑰,重跑不重複" {
    run install_key
    [ "$status" -eq 0 ]
    diff "$KEY.pub" "$AUTH"
    run install_key
    [ "$status" -eq 0 ]
    diff "$KEY.pub" "$AUTH"
    [ "$(stat -c %a "$AUTH")" = 600 ]
    [ "$(stat -c %a "$(dirname "$AUTH")")" = 700 ]
}

@test "user-ssh-key:失敗主機只試一次 key 和一次密碼,繼續處理其他主機" {
    fail_first
    run install_key
    [ "$status" -eq 3 ]
    [[ "$output" == *"失敗 $C"* ]]
    [ "$(wc -l < "$T/calls")" -eq 5 ]
    grep -qxF "$NAME@$C" "$T/log/1.args"
    grep -qxF "$NAME@$C" "$T/log/2.args"
    grep -qxF NumberOfPasswordPrompts=1 "$T/log/2.args"
    diff "$KEY.pub" "$AUTH"
}

@test "user-ssh-key:建立 config 和每台主機設定,重跑內容相同" {
    run install_key
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$HOME/.ssh")" = 700 ]
    [ "$(stat -c %a "$HOME/.ssh/config.d")" = 700 ]
    [ "$(stat -c %a "$CONFIG")" = 600 ]
    [ "$(head -1 "$CONFIG")" = 'Include config.d/*.conf' ]
    awk 'NF { $1=$1; print }' "$LAB" > "$T/actual"
    diff - "$T/actual" <<EOF
Host short-a $A
HostName $A
User $NAME
IdentityFile $KEY
IdentitiesOnly yes
Host short-b $B
HostName $B
User $NAME
IdentityFile $KEY
IdentitiesOnly yes
EOF
    cp "$LAB" "$T/expected"
    echo 'Host obsolete' >> "$LAB"
    run install_key
    [ "$status" -eq 0 ]
    diff "$T/expected" "$LAB"
}

@test "user-ssh-key:Include 只加一次且在既有設定之前" {
    echo 'Host *' > "$CONFIG"
    run install_key
    [ "$status" -eq 0 ]
    run install_key
    [ "$status" -eq 0 ]
    diff - "$CONFIG" <<'EOF'
Include config.d/*.conf
Host *
EOF
}

@test "user-ssh-key:remove 只刪完全相同的行,保留 Include 和本機 key" {
    mkdir -p "$T/remote/$A/.ssh"
    touch "$T/remote/$A/.ssh/authorized_keys"
    mkdir -p "$(dirname "$AUTH")" "$HOME/.ssh/config.d"
    echo 'Include config.d/*.conf' > "$CONFIG"
    touch "$LAB"
    cp "$KEY.pub" "$T/public"
    printf '%s\n' 'ssh-ed25519 AAAAother user-b' "$(cat "$KEY.pub") extra" > "$T/keep"
    cat "$T/keep" "$KEY.pub" > "$AUTH"
    run invoke remove --key "$KEY"
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$T/calls")" -eq 2 ]
    grep -qxF "$NAME@$A" "$T/log/1.args"
    grep -qxF "$NAME@$B" "$T/log/2.args"
    for i in 1 2; do
        grep -qxF NumberOfPasswordPrompts=1 "$T/log/$i.args"
        diff "$T/public" "$T/log/$i.stdin"
    done
    diff "$T/keep" "$AUTH"
    [ "$(stat -c %a "$AUTH")" = 600 ]
    [ ! -e "$LAB" ]
    grep -qxF 'Include config.d/*.conf' "$CONFIG"
    [ "$(cat "$KEY")" = private-marker-a ]
    diff "$T/public" "$KEY.pub"
}

@test "user-ssh-key:remove 失敗不重試,其他主機仍移除最後一行" {
    mkdir -p "$T/remote/$A/.ssh"
    touch "$T/remote/$A/.ssh/authorized_keys"
    fail_first
    mkdir -p "$(dirname "$AUTH")"
    cp "$KEY.pub" "$AUTH"
    run invoke remove --key "$KEY"
    [ "$status" -eq 3 ]
    [ "$(wc -l < "$T/calls")" -eq 3 ]
    grep -qxF "$NAME@$C" "$T/log/1.args"
    [ -f "$AUTH" ]
    [ ! -s "$AUTH" ]
}
