#!/usr/bin/env bats

T=""

setup() {
    [ -f "${FLEET_DOCKERENV:-/.dockerenv}" ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"
    unset LC_ALL LC_MESSAGES LANGUAGE
    export LANG=zh_TW.UTF-8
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
    KNOWN="$HOME/.ssh/known_hosts"
    printf '%s ssh-ed25519 AAAA\n' "$A" "$B" "$C" host-d.example.org > "$KNOWN"
    : > "$T/calls"
    cat > "$T/bin/ssh" <<'SSH'
#!/usr/bin/env bash
set -euo pipefail
if [ "$1" = -V ]; then
    echo "${VERSION:-OpenSSH_9.0p1}" >&2
    exit 0
fi
echo call >> "$T/calls"
log="$T/log/$(wc -l < "$T/calls")"
printf '%s\n' "$@" > "$log.args"
cat > "$log.stdin"
if [ -f "$T/replacement" ]; then
    mv "$T/replacement" "$HOME/.ssh/key-a.pub"
fi
while [ "$#" -gt 0 ]; do
    case "$1" in
        -F|-o|-i) shift 2 ;;
        -*) shift ;;
        *) break ;;
    esac
done
host="${1#*@}"
shift
if grep -qxF PreferredAuthentications=none "$log.args"; then
    [ -z "${SSH_ASKPASS-}${LAB_SSH_PASSWORD-}${SSH_ASKPASS_REQUIRE-}" ] || exit 1
    echo "指紋 $host" >&2
    [ ! -f "$T/verify-$host" ] || { cat "$T/verify-$host" >&2; exit 255; }
    if [ -f "$T/accept-$host" ]; then
        echo "$host ssh-ed25519 AAAA" >> "$HOME/.ssh/known_hosts"
    fi
    exit 255
fi
if [ "$*" = true ]; then
    [ -z "${SSH_ASKPASS-}${LAB_SSH_PASSWORD-}${SSH_ASKPASS_REQUIRE-}" ] || exit 1
    [ ! -f "$T/probe-$host" ] || { cat "$T/probe-$host" >&2; exit 255; }
else
    if [ -n "${SSH_ASKPASS-}" ]; then
        [ "$SSH_ASKPASS_REQUIRE" = force ]
        [ "$(stat -c %a "$SSH_ASKPASS")" = 700 ]
        [ "$(stat -c %a "${SSH_ASKPASS%/*}")" = 700 ]
        [[ $SSH_ASKPASS == "$HOME/.ssh/"*/askpass ]]
        if "$SSH_ASKPASS" 'Confirm fingerprint?' > "$log.other"; then exit 1; fi
        [ ! -s "$log.other" ]
        actual=$("$SSH_ASKPASS" "user@$host's password: ")
        [ "$actual" = "$EXPECTED" ]
        [[ $(cat "$SSH_ASKPASS") != *"$actual"* ]]
        if grep -raqF -e "$actual" "$HOME"; then exit 1; fi
        echo "$SSH_ASKPASS" >> "$T/askpass"
    else
        echo "逐台詢問 $host" >&2
    fi
    [ ! -f "$T/password-$host" ] || { cat "$T/password-$host" >&2; exit 255; }
fi
case "$host" in
    host-a.example.org|host-d.example.org|Host-B.Example.Org) ;;
    host-b.example.org) if [ "$*" = true ]; then exit 255; fi ;;
    *) exit 255 ;;
esac
export HOME="$T/remote/$host"
mkdir -p "$HOME"
cd "$HOME"
export PATH="$T/remote-bin:$PATH"
sh -c "$*" < "$log.stdin"
SSH
    cat > "$T/bin/ssh-keygen" <<'KEYGEN'
#!/usr/bin/env bash
set -euo pipefail
if [ "$1" = -F ]; then
    [ -z "${SSH_ASKPASS-}${LAB_SSH_PASSWORD-}${SSH_ASKPASS_REQUIRE-}" ]
    file="${4:-$HOME/.ssh/known_hosts}"
    echo "$2 $file" >> "$T/lookups"
    [ -f "$file" ] || exit 1
    awk -v host="$2" 'tolower($1)==tolower(host) { print "# Host " host; print; found=1 } END { exit !found }' "$file"
    exit
fi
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

assert_rejected_key() {
    local action
    for action in setup remove; do
        run invoke "$action" --key "$KEY"
        [ "$status" -ne 0 ]
        [ ! -s "$T/calls" ]
    done
}

assert_password_login() {
    grep -qxF NumberOfPasswordPrompts=1 "$1"
    grep -qxF PreferredAuthentications=password "$1"
    grep -qxF KbdInteractiveAuthentication=no "$1"
    grep -qxF PubkeyAuthentication=no "$1"
}

fail_first() {
    sed -i '4a | `short-c` | - | `host-c.example.org` |' "$GUIDE"
}

@test "user-ssh-key:腳本沒有註解行,啟用嚴格模式" {
    grep -qxF 'set -euo pipefail' "$SCRIPT"
    run grep -nE '^[[:space:]]*#([^!]|$)' "$SCRIPT"
    [ "$status" -eq 1 ]
}

@test "user-ssh-key:變數後面緊接中文時要加大括號,避免 macOS 的 bash 3.2 當成變數名稱" {
    run env LC_ALL=C grep -naE '\$[A-Za-z_][A-Za-z0-9_]*[^ -~]' "$SCRIPT"
    [ "$status" -eq 1 ]
}

@test "user-ssh-key:--help 顯示中文用法" {
    run bash "$SCRIPT" --help
    [ "$status" -eq 0 ]
    for word in 用法 setup remove '[--guide' '[--user' README.md --key --new --yes; do
        [[ "$output" == *"$word"* ]]
    done
    grep -E 'bash user-ssh-key\.sh( *$| +\[setup\])|不帶參數|無參數|未指定.*setup|預設.*setup' <<< "$output"
}

@test "user-ssh-key:不帶參數時從腳本旁讀取 README.md，詢問帳號並設定金鑰" {
    cp "$SCRIPT" "$T/user-ssh-key.sh"
    cd "$HOME"
    run bash "$T/user-ssh-key.sh" <<< "$NAME"$'\ny'
    [ "$status" -eq 0 ]
    grep -qxF "$NAME@$A" "$T/log/1.args"
    grep -qxF "$NAME@$B" "$T/log/2.args"
    cmp "$KEY.pub" "$AUTH"
    grep -qxF "Host short-a $A" "$LAB"
    grep -qxF "Host short-b $B" "$LAB"
}

@test "user-ssh-key:remove 也可省略帳號與說明，本機沒有設定檔時仍可移除" {
    cp "$SCRIPT" "$T/user-ssh-key.sh"
    cd "$HOME"
    run bash "$T/user-ssh-key.sh" remove --key "$KEY" <<< "$NAME"$'\ny'
    [ "$status" -eq 0 ]
    grep -qxF "$NAME@$A" "$T/log/1.args"
    grep -qxF "$NAME@$B" "$T/log/2.args"
    [ ! -e "$LAB" ]
}

@test "user-ssh-key:腳本旁缺 README.md 時顯示路徑並提示下載整個資料夾，不連線" {
    cp "$SCRIPT" "$T/bin/user-ssh-key.sh"
    cd "$T"
    run bash "$T/bin/user-ssh-key.sh" <<< "$NAME"$'\ny'
    [ "$status" -ne 0 ]
    [[ "$output" == *"$T/bin/README.md"* ]]
    [[ "$output" == *下載* && "$output" == *整* && "$output" == *資料夾* ]]
    [ ! -s "$T/calls" ]
}

@test "user-ssh-key:選單不列沒有私鑰的公鑰" {
    printf '%s\n' 'ssh-ed25519 AAAAorphan user-a' > "$HOME/.ssh/a-orphan.pub"
    run bash "$SCRIPT" setup --user "$NAME" --guide "$GUIDE" <<< 'y'
    [ "$status" -eq 0 ]
    [[ "$output" != *a-orphan* ]]
    cmp "$KEY.pub" "$AUTH"
}

@test "user-ssh-key:互動輸入的帳號也要通過格式檢查" {
    run bash "$SCRIPT" setup --guide "$GUIDE" --key "$KEY" <<< $'-user-a\ny'
    [ "$status" -ne 0 ]
    [ ! -s "$T/calls" ]
}

@test "user-ssh-key:--yes 缺 --user 時即使 stdin 有帳號也拒絕且不讀取" {
    echo "$NAME" > "$T/input"
    {
        run bash "$SCRIPT" setup --guide "$GUIDE" --key "$KEY" --yes
        [ "$status" -ne 0 ]
        [[ "$output" == *--user* ]]
        read -r remaining
        [ "$remaining" = "$NAME" ]
    } < "$T/input"
    [ ! -s "$T/calls" ]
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
        grep -qxF "IdentityFile=\"$KEY\"" "$T/log/$i.args"
        grep -qxF PreferredAuthentications=publickey "$T/log/$i.args"
        [ ! -s "$T/log/$i.stdin" ]
        [ "$(tail -1 "$T/log/$i.args")" = true ]
    done
    assert_password_login "$T/log/3.args"
}

@test "user-ssh-key:探測、安裝與移除都指定 -F /dev/null" {
    run install_key
    [ "$status" -eq 0 ]
    run invoke remove --key "$KEY"
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$T/calls")" -eq 5 ]
    for args in "$T/log/"*.args; do
        grep -qxF ConnectTimeout=10 "$args"
        grep -qxF StrictHostKeyChecking=yes "$args"
        grep -A1 -xF -- -F "$args" | grep -qxF /dev/null
    done
}

@test "user-ssh-key:完整名稱只差大小寫的已設定主機只連一次" {
    sed -i '/short-b/d' "$GUIDE"
    echo '| `short-alt` | - | `Host-A.Example.Org` |' >> "$GUIDE"
    run install_key
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$T/calls")" -eq 1 ]
    grep -qxF "$NAME@$A" "$T/log/1.args"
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

@test "user-ssh-key:--key 路徑含引號、反斜線、百分號或換行時不連線" {
    local base="$KEY" char
    for char in "'" '"' '\' '%' '$' $'\n'; do
        KEY="$base$char-b"
        cp "$base.pub" "$KEY.pub"
        assert_rejected_key
    done
}

@test "user-ssh-key:--new 路徑含引號、反斜線、百分號或換行時不連線" {
    local char
    for char in "'" '"' '\' '%' '$' $'\n'; do
        run invoke setup --new "$KEY$char-b"
        [ "$status" -ne 0 ]
        [ ! -s "$T/calls" ]
    done
}

@test "user-ssh-key:互動選到含引號、反斜線、百分號或換行的路徑時不連線" {
    local char
    for char in "'" '"' '\' '%' '$' $'\n'; do
        mv "$KEY.pub" "$KEY$char-b.pub"
        mv "$KEY" "$KEY$char-b"
        run bash "$SCRIPT" setup --user "$NAME" --guide "$GUIDE" <<< 'y'
        [ "$status" -ne 0 ]
        [ ! -s "$T/calls" ]
        mv "$KEY$char-b.pub" "$KEY.pub"
        mv "$KEY$char-b" "$KEY"
    done
}

@test "user-ssh-key:含空白的路徑在探測與單台主機設定各有一個雙引號包住的 IdentityFile" {
    sed -i '/short-b/d' "$GUIDE"
    mv "$KEY.pub" "$KEY b.pub"
    KEY="$KEY b"
    run install_key
    [ "$status" -eq 0 ]
    [ "$(grep -ci 'IdentityFile' "$T/log/1.args")" -eq 1 ]
    grep -A1 -xF -- -o "$T/log/1.args" | grep -qxF "IdentityFile=\"$KEY\""
    [ "$(grep -ci '^[[:space:]]*IdentityFile' "$LAB")" -eq 1 ]
    sed 's/^[[:space:]]*//' "$LAB" | grep -qxF "IdentityFile \"$KEY\""
}

@test "user-ssh-key:.pub 是私鑰時不連線" {
    printf '%s\n' '-----BEGIN OPENSSH PRIVATE KEY-----' 'private-marker-a' '-----END OPENSSH PRIVATE KEY-----' > "$KEY.pub"
    assert_rejected_key
}

@test "user-ssh-key:.pub 是空檔時不連線" {
    : > "$KEY.pub"
    assert_rejected_key
}

@test "user-ssh-key:.pub 以 -m0 開頭時不連線" {
    printf '%s\n' '-m0' > "$KEY.pub"
    assert_rejected_key
}

@test "user-ssh-key:.pub 第二行沒有結尾換行也拒絕連線" {
    printf '%s' 'ssh-ed25519 AAAAother user-b' >> "$KEY.pub"
    assert_rejected_key
}

@test "user-ssh-key:.pub 的金鑰資料含非法字元時不連線" {
    printf '%s\n' 'ssh-ed25519 AAAA! user-a' > "$KEY.pub"
    assert_rejected_key
}

@test "user-ssh-key:.pub 沒有結尾換行時安裝與移除只傳一行含換行的公鑰" {
    cp "$KEY.pub" "$T/expected"
    printf '%s' "$(cat "$T/expected")" > "$KEY.pub"
    run install_key
    [ "$status" -eq 0 ]
    diff "$T/expected" "$T/log/3.stdin"
    run invoke remove --key "$KEY"
    [ "$status" -eq 0 ]
    diff "$T/expected" "$T/log/4.stdin"
    diff "$T/expected" "$T/log/5.stdin"
}

@test "user-ssh-key:首次探測時 .pub 被替換仍只傳已驗證的公鑰" {
    cp "$KEY.pub" "$T/expected"
    printf '%s\n' 'ssh-ed25519 AAAAother user-b' > "$T/replacement"
    run install_key
    [ "$status" -eq 0 ]
    [ ! -e "$T/replacement" ]
    diff "$T/expected" "$T/log/3.stdin"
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

@test "user-ssh-key:authorized_keys 末尾沒換行時保留原行並另起一行安裝" {
    mkdir -p "$(dirname "$AUTH")"
    printf '%s' 'ssh-ed25519 AAAAother user-b' > "$AUTH"
    printf '%s\n' "$(cat "$AUTH")" > "$T/expected"
    cat "$KEY.pub" >> "$T/expected"
    run install_key
    [ "$status" -eq 0 ]
    diff "$T/expected" "$AUTH"
}

@test "user-ssh-key:authorized_keys 含非 UTF-8 註解時 setup 不重複加入公鑰" {
    mkdir -p "$(dirname "$AUTH")"
    printf '# \377\n' > "$T/expected"
    cat "$KEY.pub" >> "$T/expected"
    cp "$T/expected" "$AUTH"
    LC_ALL=C.UTF-8 run install_key
    [ "$status" -eq 0 ]
    cmp "$T/expected" "$AUTH"
    grep -qF 'LC_ALL=C grep -a -qxF -e "$k"' "$T/log/3.args"
}

@test "user-ssh-key:remove 完整保留 authorized_keys 的非 UTF-8 註解" {
    mkdir -p "$(dirname "$AUTH")"
    printf '# \377\n' > "$T/keep"
    cat "$T/keep" "$KEY.pub" > "$AUTH"
    LC_ALL=C.UTF-8 run invoke remove --key "$KEY"
    [ "$status" -eq 0 ]
    cmp "$T/keep" "$AUTH"
    grep -qF 'LC_ALL=C grep -a -vxF -e "$k"' "$T/log/2.args"
}

@test "user-ssh-key:遠端 grep 錯誤時安裝與移除都失敗且保留原檔" {
    mkdir -p "$(dirname "$AUTH")" "$T/remote-bin"
    printf '%s\n' '#!/bin/sh' 'exit 2' > "$T/remote-bin/grep"
    chmod +x "$T/remote-bin/grep"
    printf '%s\n' 'ssh-ed25519 AAAAother user-b' > "$T/expected"
    cp "$T/expected" "$AUTH"
    run install_key
    [ "$status" -eq 3 ]
    diff "$T/expected" "$AUTH"
    run invoke remove --key "$KEY"
    [ "$status" -eq 3 ]
    diff "$T/expected" "$AUTH"
}

@test "user-ssh-key:失敗主機只試一次 key 和一次密碼,繼續處理其他主機" {
    fail_first
    run install_key
    [ "$status" -eq 3 ]
    [[ "$output" == *"失敗 $C"* ]]
    [ "$(wc -l < "$T/calls")" -eq 5 ]
    grep -qxF "$NAME@$C" "$T/log/1.args"
    grep -qxF "$NAME@$C" "$T/log/4.args"
    assert_password_login "$T/log/4.args"
    diff "$KEY.pub" "$AUTH"
}

@test "user-ssh-key:建立 config 和每台主機設定,重跑內容相同" {
    run install_key
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$HOME/.ssh")" = 700 ]
    [ "$(stat -c %a "$HOME/.ssh/config.d")" = 700 ]
    [ "$(stat -c %a "$CONFIG")" = 600 ]
    [ "$(stat -c %a "$LAB")" = 600 ]
    [ "$(head -1 "$CONFIG")" = 'Include config.d/*.conf' ]
    awk 'NF { $1=$1; print }' "$LAB" > "$T/actual"
    diff - "$T/actual" <<EOF
Host short-a $A
HostName $A
User $NAME
IdentityFile "$KEY"
IdentitiesOnly yes
Host short-b $B
HostName $B
User $NAME
IdentityFile "$KEY"
IdentitiesOnly yes
EOF
    cp "$LAB" "$T/expected"
    chmod 644 "$LAB"
    run install_key
    [ "$status" -eq 0 ]
    diff "$T/expected" "$LAB"
    [ "$(stat -c %a "$LAB")" = 600 ]
}

setup_two_guides() {
    cat > "$T/bin/mktemp" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
tmp="$(/usr/bin/mktemp "$@")"
if [ "$(dirname "$tmp")" = "$T/home/.ssh/config.d" ]; then
    stat -c '%d:%i' "$tmp" >> "$T/temp-files"
fi
printf '%s\n' "$tmp"
SH
    chmod +x "$T/bin/mktemp"
    mkdir "$T/grp-b"
    sed -e '/short-a/d' -e 's/short-b/short-alt/' -e 's/host-b.example.org/Host-B.Example.Org/' "$GUIDE" > "$T/grp-b/README.md"
    echo '| `short-d` | - | `host-d.example.org` |' >> "$T/grp-b/README.md"
    run install_key
    [ "$status" -eq 0 ]
    : > "$T/temp-files"
    GUIDE="$T/grp-b/README.md"
    NAME=user-b
    run install_key
    [ "$status" -eq 0 ]
}

assert_lab() {
    grep -Fxq "$(stat -c '%d:%i' "$LAB")" "$T/temp-files"
    [ "$(stat -c %a "$LAB")" = 600 ]
    [ "$(find "$(dirname "$LAB")" -mindepth 1)" = "$LAB" ]
    awk '
        /^Host / { if (block) print block; block = $2 " " tolower($3); next }
        $1 == "HostName" { $2 = tolower($2) }
        NF { $1=$1; block = block " " $0 }
        END { if (block) print block }
    ' "$LAB" | LC_ALL=C sort > "$T/blocks"
    diff -u - "$T/blocks"
}

@test "user-ssh-key:第二份說明依完整名稱忽略大小寫替換重疊區塊，重跑與切回第一份都不重複" {
    setup_two_guides
    assert_lab <<EOF
short-a $A HostName $A User user-a IdentityFile "$KEY" IdentitiesOnly yes
short-alt $B HostName $B User user-b IdentityFile "$KEY" IdentitiesOnly yes
short-d host-d.example.org HostName host-d.example.org User user-b IdentityFile "$KEY" IdentitiesOnly yes
EOF
    cp "$LAB" "$T/expected"
    run install_key
    [ "$status" -eq 0 ]
    cmp "$T/expected" "$LAB"
    GUIDE="$T/README.md"
    NAME=user-a
    : > "$T/temp-files"
    run install_key
    [ "$status" -eq 0 ]
    assert_lab <<EOF
short-a $A HostName $A User user-a IdentityFile "$KEY" IdentitiesOnly yes
short-b $B HostName $B User user-a IdentityFile "$KEY" IdentitiesOnly yes
short-d host-d.example.org HostName host-d.example.org User user-b IdentityFile "$KEY" IdentitiesOnly yes
EOF
}

@test "user-ssh-key:remove 只移除第二份的主機，最後一份移除後才刪檔" {
    setup_two_guides
    grep -ixF "Host short-alt $B" "$LAB"
    sed -i 's/host-b.example.org/Host-B.Example.Org/g' "$LAB"
    sed -i 's/Host-B.Example.Org/host-b.example.org/g' "$GUIDE"
    chmod 644 "$LAB"
    : > "$T/temp-files"
    run invoke remove --key "$KEY"
    [ "$status" -eq 0 ]
    assert_lab <<EOF
short-a $A HostName $A User user-a IdentityFile "$KEY" IdentitiesOnly yes
EOF
    GUIDE="$T/README.md"
    NAME=user-a
    run invoke remove --key "$KEY"
    [ "$status" -eq 0 ]
    [ ! -e "$LAB" ]
    [ -z "$(find "$(dirname "$LAB")" -mindepth 1)" ]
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
        assert_password_login "$T/log/$i.args"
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

interactive() {
    bash "$SCRIPT" "$1" --guide "$GUIDE" "${@:2}"
}

lab() {
    mkdir -p "$HOME/.ssh/config.d"
    printf 'Host short-a %s\n    User %s\n    IdentityFile "%s"\n' "$A" "$NAME" "$KEY" > "$LAB"
    printf 'Host short-b %s\n    User %s\n    IdentityFile "%s"\n' "$B" "$NAME" "$KEY" >> "$LAB"
}

@test "user-ssh-key:沿用唯一帳號和說明內帶引號的金鑰，只確認一次，先列主機" {
    cp "$KEY.pub" "$KEY b.pub"
    KEY="$KEY b"
    lab
    printf 'Host other %s\n User %s\n IdentityFile other\n' "$C" "$NAME" >> "$LAB"
    run interactive setup <<< y
    [ "$status" -eq 0 ]
    [[ "$output" != *"SSH 登入帳號"* ]]
    [[ "$output" == *"$A"*"$B"*"$NAME"*"$KEY.pub"* ]]
    [ "$(grep -o '確定' <<< "$output" | wc -l)" -eq 1 ]
    grep -qxF "$NAME@$A" "$T/log/1.args"
    grep -qxF "IdentityFile=\"$KEY\"" "$T/log/1.args"
    run interactive remove <<< y
    [ "$status" -eq 0 ]
    cmp "$KEY.pub" "$T/log/4.stdin"
}

@test "user-ssh-key:多帳號可按 Enter 採用本機帳號，明確參數優先於設定" {
    lab
    echo ' User user-b' >> "$LAB"
    run interactive setup <<< $'\ny'
    [ "$status" -eq 0 ]
    [[ "$output" == *"SSH 登入帳號 [$(id -un)]: "* ]]
    grep -qxF "$(id -un)@$A" "$T/log/1.args"
    cp "$KEY.pub" "$KEY-b.pub"
    run interactive setup --user user-b --key "$KEY-b" <<< y
    [ "$status" -eq 0 ]
    grep -qxF "user-b@$A" "$T/log/4.args"
    grep -qxF "IdentityFile=\"$KEY-b\"" "$T/log/4.args"
    run invoke setup --new "$KEY-new"
    [ "$status" -eq 0 ]
    cmp "$KEY-new.pub" "$T/log/9.stdin"
}

@test "user-ssh-key:--yes 即使已有設定仍需明確帳號與金鑰" {
    lab
    for action in setup remove; do
        run interactive "$action" --yes --key "$KEY"
        [ "$status" -eq 1 ]
        [[ "$output" == *--user* ]]
        run invoke "$action"
        [ "$status" -eq 1 ]
        [[ "$output" == *--key* ]]
    done
    [ ! -s "$T/calls" ]
}

@test "user-ssh-key:沒有重疊區塊時 setup 沿用全檔唯一金鑰，remove 不猜" {
    mkdir -p "$HOME/.ssh/config.d"
    cp "$KEY.pub" "$KEY-b.pub"
    printf 'Host other %s\n IdentityFile %s-b\n' "$C" "$KEY" > "$LAB"
    run interactive remove --user "$NAME" <<< y
    [ "$status" -eq 1 ]
    [[ "$output" == *--key* ]]
    run interactive setup --user "$NAME" <<< y
    [ "$status" -eq 0 ]
    grep -qxF "IdentityFile=\"$KEY-b\"" "$T/log/1.args"
}

@test "user-ssh-key:remove 缺設定、金鑰不唯一或缺公鑰時要求 --key，setup 可退回唯一配對" {
    for reason in missing multiple orphan; do
        case "$reason" in
            multiple) lab; echo " IdentityFile $KEY-b" >> "$LAB" ;;
            orphan) lab; sed -i 's/key-a/key-b/g' "$LAB" ;;
        esac
        run interactive remove --user "$NAME" <<< y
        [ "$status" -eq 1 ]
        [[ "$output" == *--key* ]]
    done
    [ ! -s "$T/calls" ]
    run interactive setup <<< y
    [ "$status" -eq 0 ]
    cmp "$KEY.pub" "$AUTH"
}

@test "user-ssh-key:沒有配對時直接建立預設金鑰，不覆蓋任何一半" {
    rm "$KEY"
    default="$HOME/.ssh/id_ed25519"
    for file in "$default" "$default.pub"; do
        touch "$file"
        run interactive setup --user "$NAME" <<< y
        [ "$status" -eq 1 ]
        [[ "$output" == *金鑰已存在* ]]
        rm "$file"
    done
    run interactive setup --user "$NAME" <<< y
    [ "$status" -eq 0 ]
    [ "$(cat "$T/keygen")" = "-t ed25519 -f $default" ]
    cmp "$default.pub" "$AUTH"
}

@test "user-ssh-key:多組配對保留選單與新建選項" {
    touch "$HOME/.ssh/key-z"
    cp "$KEY.pub" "$HOME/.ssh/key-z.pub"
    run interactive setup --user "$NAME" <<< $'2\ny'
    [ "$status" -eq 0 ]
    [[ "$output" == *建立新的* ]]
    grep -qxF "IdentityFile=\"$HOME/.ssh/key-z\"" "$T/log/1.args"
}

@test "user-ssh-key:發佈檔涵蓋的主機一律嚴格驗證，成功後補換行與缺行，remove 不寫入" {
    mkdir "$T/site a"
    GUIDE="$T/site a/README.md"
    cp "$T/README.md" "$GUIDE"
    pub="$T/site a/known_hosts"
    printf '%s ssh-ed25519 AAAA\n%s ssh-rsa BBBB\n%s ssh-ed25519 CCCC\n' "$A" "$A" "$B" > "$pub"
    printf '%s ssh-ed25519 AAAA' "$A" > "$KNOWN"
    run install_key
    [ "$status" -eq 0 ]
    [[ "$output" != *核對指紋* ]]
    cmp "$pub" "$KNOWN"
    run install_key
    [ "$status" -eq 0 ]
    cmp "$pub" "$KNOWN"
    rm "$KNOWN"
    run invoke remove --key "$KEY"
    [ "$status" -eq 0 ]
    [ ! -e "$KNOWN" ]
    run install_key
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$KNOWN")" = 600 ]
    cmp "$pub" "$KNOWN"
    for args in "$T/log/"*.args; do
        grep -qxF StrictHostKeyChecking=yes "$args"
        grep -qxF "UserKnownHostsFile=\"$pub\"" "$args"
        grep -qxF GlobalKnownHostsFile=/dev/null "$args"
    done
}

@test "user-ssh-key:發佈檔路徑拒絕特殊字元" {
    for char in "'" '"' '\' '%' '$' $'\n' $'\t'; do
        mkdir "$T/site$char-a"
        GUIDE="$T/site$char-a/README.md"
        cp "$T/README.md" "$GUIDE"
        cp "$KNOWN" "${GUIDE%/*}/known_hosts"
        run install_key
        [ "$status" -eq 1 ]
        [[ "$output" == *known_hosts* ]]
    done
    [ ! -s "$T/calls" ]
}

@test "user-ssh-key:發佈檔缺主機先核對，未接受就跳過，已知主機不用問" {
    echo "$A ssh-ed25519 AAAA" > "$T/known_hosts"
    rm "$KNOWN"
    run install_key
    [ "$status" -eq 3 ]
    [[ "$output" == *請向管理員核對指紋*失敗*"$B"* ]]
    [[ "$output" != *登入密碼* ]]
    [ "$(wc -l < "$T/calls")" -eq 2 ]
    grep -qxF "$NAME@$B" "$T/log/2.args"
    grep -qxF StrictHostKeyChecking=ask "$T/log/2.args"
    grep -qxF PreferredAuthentications=none "$T/log/2.args"
    [ ! -s "$T/log/2.stdin" ]
    [ "$(grep -Fc "$B $KNOWN" "$T/lookups")" -eq 2 ]
    cmp "$KNOWN" "$T/known_hosts"
}

@test "user-ssh-key:remove 所有未知指紋先確認，才問一次共用密碼" {
    rm "$KNOWN"
    touch "$T/accept-$A" "$T/accept-$B"
    export EXPECTED=secret
    run interactive remove --user "$NAME" --key "$KEY" --yes <<< "$EXPECTED"
    [ "$status" -eq 0 ]
    [[ "$output" == *"指紋 $A"*"指紋 $B"*"登入密碼（所有主機共用，不會顯示）: "* ]]
    [ "$(grep -o 登入密碼 <<< "$output" | wc -l)" -eq 1 ]
    for i in 1 2; do
        grep -qxF PreferredAuthentications=none "$T/log/$i.args"
        grep -A1 -xF -- -F "$T/log/$i.args" | grep -qxF /dev/null
        [ ! -s "$T/log/$i.stdin" ]
    done
    [ "$(wc -l < "$T/askpass")" -eq 2 ]
    run grep -E 'StrictHostKeyChecking=(accept-new|no)' "$T/log/"*.args
    [ "$status" -eq 1 ]
}

shared() {
    interactive "$1" --user "$NAME" --key "$KEY" --yes
}

@test "user-ssh-key:全部探測完成才問密碼，8.4 共用密碼不落地且清除 askpass" {
    export EXPECTED='  secret $ # \ *  ' VERSION=OpenSSH_8.4p1
    touch "$T/probe-$A"
    run shared setup <<< "$EXPECTED"
    [ "$status" -eq 0 ]
    [[ "$output" == *"完成，之後用 ssh <短名稱> 連線"* ]]
    [ "$(grep -o 登入密碼 <<< "$output" | wc -l)" -eq 1 ]
    for i in 1 2; do
        grep -qxF PreferredAuthentications=publickey "$T/log/$i.args"
        assert_password_login "$T/log/$((i+2)).args"
    done
    [ "$(wc -l < "$T/askpass")" -eq 2 ]
    while read -r path; do [ ! -e "${path%/*}" ]; done < "$T/askpass"
    [[ "$output" != *"$EXPECTED"* ]]
    run grep -raF -e "$EXPECTED" "$T/log" "$HOME"
    [ "$status" -eq 1 ]
}

@test "user-ssh-key:探測都成功時不問密碼" {
    sed -i '/short-b/d' "$GUIDE"
    run install_key
    [ "$status" -eq 0 ]
    [[ "$output" != *登入密碼* && "$output" == *完成* ]]
    [ ! -e "$T/askpass" ]
}

@test "user-ssh-key:舊版、空密碼、EOF 都逐台詢問且顯示 stderr，舊版不讀密碼" {
    export VERSION=OpenSSH_8.3p1
    echo 'Permission denied' > "$T/password-$A"
    run shared remove <<< secret
    [ "$status" -eq 3 ]
    [[ "$output" != *登入密碼* && "$output" == *"逐台詢問 $A"*"Permission denied"*"逐台詢問 $B"* ]]
    export VERSION=OpenSSH_10.0
    run shared remove <<< ''
    [ "$status" -eq 3 ]
    [[ "$output" == *登入密碼*"逐台詢問 $B"* ]]
    run shared remove </dev/null
    [ "$status" -eq 3 ]
    [[ "$output" == *登入密碼*"逐台詢問 $B"* ]]
    [ ! -e "$T/askpass" ]
}

@test "user-ssh-key:首台共用密碼被拒立即停止，不更新本機設定，即使已有金鑰探測成功" {
    export EXPECTED=secret
    echo '| short-d | - | `host-d.example.org` |' >> "$GUIDE"
    touch "$T/probe-host-d.example.org"
    echo "$NAME@$B: Permission denied (publickey,password)." > "$T/password-$B"
    cp "$KNOWN" "$T/known_hosts"
    rm "$KNOWN"
    run shared setup <<< "$EXPECTED"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Permission denied"*"登入密碼錯誤或帳號沒有權限，已停止，沒有再試其他主機"* ]]
    [ "$(wc -l < "$T/calls")" -eq 4 ]
    [ ! -e "$LAB" ]
    [ ! -e "$CONFIG" ]
    [ ! -e "$KNOWN" ]
    path=$(cat "$T/askpass")
    [ ! -e "${path%/*}" ]
}

@test "user-ssh-key:已有密碼登入成功，後續拒絕只算單台失敗" {
    export EXPECTED=secret
    echo '| short-d | - | `host-d.example.org` |' >> "$GUIDE"
    echo "$NAME@$B: Permission denied (publickey,password)." > "$T/password-$B"
    run shared remove <<< "$EXPECTED"
    [ "$status" -eq 3 ]
    [[ "$output" == *"Permission denied"*"失敗 $B"* ]]
    [ "$(wc -l < "$T/askpass")" -eq 3 ]
}

@test "user-ssh-key:金鑰不符不重試，不加入失敗主機，繼續其他主機" {
    echo 'Host key verification failed.' > "$T/probe-$A"
    cp "$KNOWN" "$T/known_hosts"
    rm "$KNOWN"
    run install_key
    [ "$status" -eq 3 ]
    [[ "$output" == *"主機金鑰不符 $A，請找管理員"* && "$output" != *完成* ]]
    [ "$(grep -hxF "$NAME@$A" "$T/log/"*.args | wc -l)" -eq 1 ]
    [ "$(cat "$KNOWN")" = "$B ssh-ed25519 AAAA" ]
    cmp "$KEY.pub" "$AUTH"
    mv "$T/probe-$A" "$T/password-$A"
    run invoke remove --key "$KEY"
    [ "$status" -eq 3 ]
    [[ "$output" == *"Host key verification failed"*"主機金鑰不符 $A，請找管理員"* ]]
    [ ! -s "$AUTH" ]
}

@test "user-ssh-key:setup 混用發佈與手動核對，核對後嚴格探測再送密碼" {
    echo "$A ssh-ed25519 BBBB" > "$T/known_hosts"
    rm "$KNOWN"
    touch "$T/accept-$B"
    export EXPECTED=secret
    run shared setup <<< "$EXPECTED"
    [ "$status" -eq 0 ]
    [[ "$output" == *"指紋 $B"*登入密碼* ]]
    grep -qxF "UserKnownHostsFile=\"$T/known_hosts\"" "$T/log/1.args"
    grep -qxF PreferredAuthentications=none "$T/log/2.args"
    grep -qxF PreferredAuthentications=publickey "$T/log/3.args"
    assert_password_login "$T/log/4.args"
    for i in 3 4; do
        grep -qxF StrictHostKeyChecking=yes "$T/log/$i.args"
        run grep -F KnownHostsFile "$T/log/$i.args"
        [ "$status" -eq 1 ]
    done
    grep -qxF "$A ssh-ed25519 BBBB" "$KNOWN"
    grep -qxF "$B ssh-ed25519 AAAA" "$KNOWN"
    cmp "$KEY.pub" "$AUTH"
}

@test "user-ssh-key:發佈檔是符號連結時不採用，指紋核對失敗不送密碼" {
    mv "$KNOWN" "$T/keys"
    ln -s "$T/keys" "$T/known_hosts"
    echo 'Host key verification failed.' > "$T/verify-$A"
    touch "$T/accept-$B"
    run invoke remove --key "$KEY"
    [ "$status" -eq 3 ]
    [[ "$output" == *"失敗 $A，沒有確認主機指紋"* ]]
    [ "$(wc -l < "$T/calls")" -eq 3 ]
    grep -qxF "$NAME@$B" "$T/log/3.args"
    assert_password_login "$T/log/3.args"
}

@test "user-ssh-key:遠端指令自己回報 Permission denied 時只算單台失敗，不說密碼錯誤" {
    echo 'sh: cannot create authorized_keys: Permission denied' > "$T/password-$B"
    export EXPECTED=secret
    run shared setup <<< "$EXPECTED"
    [ "$status" -eq 3 ]
    [[ "$output" == *"失敗 $B"* && "$output" != *登入密碼錯誤* ]]
}

@test "user-ssh-key:完整名稱含大寫而 ssh 回報小寫時，密碼錯誤仍只試一台" {
    sed -i 's/host-a.example.org/HOST-A.Example.Org/; s/host-b.example.org/HOST-B.Example.Org/' "$GUIDE"
    export EXPECTED=secret
    for message in "$NAME@$A: Permission denied (publickey,password)." "Received disconnect from $A port 22:2: Too many authentication failures"; do
        rm -f "$T/askpass"
        echo "$message" > "$T/password-HOST-A.Example.Org"
        run shared remove <<< "$EXPECTED"
        [ "$status" -eq 1 ]
        [[ "$output" == *登入密碼錯誤或帳號沒有權限* ]]
        [ "$(wc -l < "$T/askpass")" -eq 1 ]
    done
}

@test "user-ssh-key:用 bash -x 執行也不印出共用密碼" {
    export EXPECTED=secret-x
    run bash -x "$SCRIPT" remove --guide "$GUIDE" --user "$NAME" --key "$KEY" --yes <<< "$EXPECTED"
    [[ "$output" == *登入密碼* ]]
    [[ "$output" != *"$EXPECTED"* ]]
}

@test "user-ssh-key:沒給 --lang 時依語系選語言，中文用繁體中文，其他用英文" {
    for l in zh_TW.UTF-8 zh_CN.UTF-8; do
        LANG=$l run bash "$SCRIPT" --help
        [ "$status" -eq 0 ]
        [[ "$output" == 用法* ]]
    done
    for l in C en_US.UTF-8 ja_JP.UTF-8; do
        LANG=$l run bash "$SCRIPT" --help
        [ "$status" -eq 0 ]
        [[ "$output" == Usage* ]]
    done
    LANG=en_US.UTF-8 LANGUAGE=zh_TW:en run bash "$SCRIPT" --help
    [[ "$output" == 用法* ]]
    LC_ALL=C LANGUAGE=zh_TW run bash "$SCRIPT" --help
    [[ "$output" == *Usage* && "$output" != *用法* ]]
}

@test "user-ssh-key:macOS 先看系統第一個語言，讀不到才看語系" {
    printf '#!/bin/sh\necho Darwin\n' > "$T/bin/uname"
    printf '#!/bin/sh\ncat "%s/langs"\n' "$T" > "$T/bin/defaults"
    chmod +x "$T/bin/uname" "$T/bin/defaults"
    printf '(\n    "en-TW",\n    "zh-Hant-TW"\n)\n' > "$T/langs"
    run bash "$SCRIPT" --help
    [[ "$output" == Usage* ]]
    printf '(\n    "zh-Hant-TW",\n    en\n)\n' > "$T/langs"
    LANG=C run bash "$SCRIPT" --help
    [[ "$output" == 用法* ]]
    rm "$T/langs"
    run bash "$SCRIPT" --help
    [[ "$output" == 用法* ]]
}

@test "user-ssh-key:--lang 優先於語系，可放在任何位置，省略動作時仍執行 setup" {
    run bash "$SCRIPT" --lang en --help
    [[ "$output" == Usage* ]]
    run bash "$SCRIPT" setup --help --lang en
    [[ "$output" == Usage* ]]
    LANG=C run bash "$SCRIPT" --help --lang zh
    [[ "$output" == 用法* ]]
    cp "$SCRIPT" "$T/user-ssh-key.sh"
    run bash "$T/user-ssh-key.sh" --lang en <<< "$NAME"$'\ny'
    [ "$status" -eq 0 ]
    cmp "$KEY.pub" "$AUTH"
    grep -qxF "Host short-a $A" "$LAB"
    for bad in fr ''; do
        run bash "$SCRIPT" --lang $bad
        [ "$status" -eq 2 ]
        [[ "$output" == *--lang*en*zh* ]]
    done
}

@test "user-ssh-key:--lang en 安裝、移除與失敗訊息都沒有中文，中文表頭仍讀得到主機" {
    printf '%s\n' 'ssh-ed25519 AAAAb user-a' > "$HOME/.ssh/key-b.pub"
    echo x > "$HOME/.ssh/key-b"
    run bash "$SCRIPT" --lang en setup --guide "$GUIDE" <<< "$NAME"$'\n1\ny\n'
    [ "$status" -eq 0 ]
    [[ "$output" == *"Create a new key"*"Configured $A"*"Done. Connect with ssh <short name>"* ]]
    shown="$output"
    run invoke remove --lang en --key "$KEY"
    [ "$status" -eq 0 ]
    shown="$shown$output"
    fail_first
    run invoke setup --lang en --key "$KEY"
    [ "$status" -eq 3 ]
    [[ "$output" == *"Failed: $C"* ]]
    shown="$shown$output"
    run invoke setup --lang en --key "$T/none"
    [ "$status" -eq 1 ]
    [[ "$output" == "Error: Public key not found: $T/none.pub"* ]]
    shown="$shown$output"
    run python3 -I -c 'import re, sys; sys.exit(bool(re.search("[\u4e00-\u9fff]", sys.argv[1].replace("逐台詢問", "").replace("指紋", ""))))' "$shown"
    [ "$status" -eq 0 ]
}

old_name_config() {
    mkdir -p "$HOME/.ssh/config.d"
    for short in short-a Short-B; do
        printf 'Host %s %s.old.example.org\n    HostName %s.old.example.org\n    User %s\n    IdentityFile "%s"\n    IdentitiesOnly yes\n\n' \
            "$short" "$short" "$short" "$NAME" "$KEY"
    done > "$LAB"
    printf 'Host other %s\n    IdentityFile "%s-other"\n' "$C" "$KEY" >> "$LAB"
}

@test "user-ssh-key:完整名稱改過後重跑 setup，以短名稱取代舊區塊" {
    old_name_config
    run install_key
    [ "$status" -eq 0 ]
    run grep -F .old.example.org "$LAB"
    [ "$status" -eq 1 ]
    [ "$(grep -c '^Host ' "$LAB")" -eq 3 ]
    grep -qxF "Host other $C" "$LAB"
}

@test "user-ssh-key:完整名稱改過後 remove 沿用舊區塊的金鑰並清掉舊區塊" {
    old_name_config
    run interactive remove --user "$NAME" <<< y
    [ "$status" -eq 0 ]
    run grep -F .old.example.org "$LAB"
    [ "$status" -eq 1 ]
    grep -qxF "Host other $C" "$LAB"
}
