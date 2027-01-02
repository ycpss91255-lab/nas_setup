#!/usr/bin/env bats

setup() {
    unset T
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T=$(mktemp -d)
    export T
    export HOME="$T"
    CA=/repo/radius/client/test/fixtures/test-ca.pem
    . /repo/radius/client/test/guide-helper.bash
    test_guide
    export PATH="$T/bin:$PATH"
    mkdir -p "$T/bin" "$T/nas/a" "$T/local" "$T/remote"
    echo keep > "$T/nas/a/notes"
    echo keep > "$T/local/notes"
    echo keep > "$T/remote/notes"
    printf 'host source\n' > "$T/hosts"
    printf 'a=team\n' > "$T/map"
    printf '| 主機 | 完整名稱 |\n|---|---|\n| host | `host.example.org` |\n' > "$T/template"
    echo 'host.example.org ssh-ed25519 AAAA' > "$T/known_hosts"
    cat > "$T/kit.conf" <<EOF
SSID=Test
CA=$CA
GUIDE=guide
OUT=out
PUBLISH=local
PUBLISH_NO_SUMS=nas:$T/remote
EOF
    cat > "$T/config" <<EOF
WIFI_CONFIG=kit.conf
SSH_HOSTS=~/hosts
SSH_TEMPLATE=template
SSH_MAP=map
SSH_KNOWN_HOSTS=known_hosts
SSH_NAS=nas
SSH_DEST=$T/nas
SSH_GID_HOST=gid
SSH_ADMIN_GROUP=root
EOF
    cat > "$T/bin/ssh" <<'SH'
#!/bin/bash
set -eu
echo "$*" >> "$T/calls"
while [[ $1 != -- ]]; do shift; done
case "$2" in
    source) echo simple_allow_groups=team ;;
    source-b) echo simple_allow_groups=team-b ;;
    gid) printf 'team:x:5201:\nteam-b:x:5202:\n' ;;
    nas) exec sh -c "$3" ;;
    *) exit 255 ;;
esac
SH
    cat > "$T/bin/docker" <<'SH'
#!/bin/bash
set -eu
echo "$*" >> "$T/docker"
if [[ $1 == build ]]; then [[ $* == "build -q -t nas-setup-kit-pdf "*/radius/client/pdf ]]; exit; fi
[[ $* == "run --rm -i --network none nas-setup-kit-pdf" ]]
cd "$(mktemp -d "$T/pdf.XXXXXX")"
tar -xf -
[[ ! -e "$T/fail-pdf" ]]
find . -name '*.md' | while read -r md; do cp "$md" "${md%.md}.pdf"; done
find . -name '*.pdf' | tar -cf - -T -
SH
    chmod +x "$T/bin/"*
}

teardown() { [ -z "${T:-}" ] || rm -rf -- "$T"; }

guides() { bash /repo/onboard/publish-guides.sh --config "$T/config" "$@"; }

snapshot() {
    find "$T/local" "$T/remote" "$T/nas" -type f -printf '%p %i %T@ %C@\n' | sort
}

@test "一次更新兩份說明，保留其他檔案，再跑不改檔案和權限" {
    before=$(snapshot)
    guides
    cmp "$T/template" "$T/nas/a/README.pdf"
    cmp /repo/onboard/user-ssh-key.sh "$T/nas/a/user-ssh-key.sh"
    cmp /repo/onboard/user-ssh-key.ps1 "$T/nas/a/user-ssh-key.ps1"
    (cd "$T/local" && sha256sum -c 管理員用/SHA256SUMS)
    (cd "$T/remote" && sha256sum -c "$T/local/管理員用/SHA256SUMS")
    [ ! -e "$T/remote/管理員用/SHA256SUMS" ]
    grep -q '\.pdf$' "$T/local/管理員用/SHA256SUMS"
    [ "$(snapshot | grep '/notes ')" = "$before" ]
    before=$(snapshot)
    dir=$(stat -c %z "$T/nas/a")
    run guides
    [ "$status" -eq 0 ]
    [[ $output == *未變更:a* ]]
    [ "$(snapshot)" = "$before" ]
    [ "$(stat -c %z "$T/nas/a")" = "$dir" ]
}

@test "預演只在暫存區建置，列出本機、遠端和 SSH 差異" {
    before=$(snapshot)
    run guides --dry-run
    [ "$status" -eq 0 ]
    [[ $output == *"$T/local/"* && $output == *"nas:$T/remote/"* && $output == *"a/README.pdf"* ]]
    [[ $output == *"預演不列出 Wi-Fi 發佈時會清掉的舊版檔案"* ]]
    [ ! -e "$T/out" ]
    [ "$(snapshot)" = "$before" ]
    guides
    before=$(snapshot)
    out=$(stat -c '%i %y' "$T/out/管理員用/SHA256SUMS")
    run guides --dry-run
    [ "$status" -eq 0 ]
    [[ $output == *未變更:a* && $output != *將更新* && $output != *"$T/remote/管理員用/SHA256SUMS"* ]]
    [ "$(snapshot)" = "$before" ]
    [ "$(stat -c '%i %y' "$T/out/管理員用/SHA256SUMS")" = "$out" ]
}

add_signature() {
    printf '\r\n# SIG # Begin signature block\r\n# test\r\n# SIG # End signature block\r\n' >> "$1"
}

@test "預演將內容相同的已簽章腳本列為未變更" {
    guides
    script=Windows/scripts/wifi-setup-windows.ps1
    add_signature "$T/remote/$script"
    run guides --dry-run
    [ "$status" -eq 0 ]
    [[ $output == *"未變更:nas:$T/remote/$script"* ]]
}

@test "預演列完需重新簽章的腳本、其他檔案和 SSH 差異後失敗" {
    guides
    script=Windows/scripts/wifi-setup-windows.ps1
    for dest in "$T/local" "$T/remote"; do
        echo old >> "$dest/$script"
        add_signature "$dest/$script"
    done
    run guides --dry-run
    [ "$status" -ne 0 ]
    [[ $output == *"需重新簽章:$T/local/$script"*"需重新簽章:nas:$T/remote/$script"* ]]
    [[ $output == *"未變更:nas:$T/remote/Windows/wifi-ca.crt"*未變更:a/README.pdf*先正式執行一次產生成品*先重新簽章*"$T/out"* ]]
}

@test "遠端腳本需重新簽章時兩邊都不發佈，補簽後保留簽章並更新 Wi-Fi 和 SSH" {
    guides
    script=Windows/scripts/wifi-setup-windows.ps1
    echo old >> "$T/remote/$script"
    add_signature "$T/remote/$script"
    echo old >> "$T/local/Windows/wifi-windows.cmd"
    sed -i 's/AAAA/CCCC/' "$T/known_hosts"
    before=$(snapshot)
    run guides
    [ "$status" -ne 0 ]
    [[ $output == *"需重新簽章:nas:$T/remote/$script"*先重新簽章*"$T/out"* ]]
    ! grep -E '^(將更新|未變更):|先正式執行' <<< "$output" || false
    [ "$(snapshot)" = "$before" ]

    add_signature "$T/out/$script"
    cp "$T/out/$script" "$T/signed"
    cp "$T/signed" "$T/local/$script"
    cp "$T/signed" "$T/remote/$script"
    guides
    cmp "$T/signed" "$T/local/$script"
    cmp "$T/signed" "$T/remote/$script"
    cmp "$T/out/Windows/wifi-windows.cmd" "$T/local/Windows/wifi-windows.cmd"
    cmp "$T/known_hosts" "$T/nas/a/known_hosts"
}

@test "各代號只發佈自己的主機公鑰，公鑰變更時預演只列出該代號更新" {
    echo 'second source-b' >> "$T/hosts"
    echo 'b=team-b' >> "$T/map"
    echo '| second | `second.example.org` |' >> "$T/template"
    echo 'second.example.org ssh-ed25519 BBBB' >> "$T/known_hosts"
    guides
    cmp <(head -n 1 "$T/known_hosts") "$T/nas/a/known_hosts"
    cmp <(tail -n 1 "$T/known_hosts") "$T/nas/b/known_hosts"
    before=$(snapshot)
    sed -i 's/AAAA/CCCC/' "$T/known_hosts"
    run guides --dry-run
    [ "$status" -eq 0 ]
    [[ $output == *將更新:a/known_hosts* && $output == *未變更:b/known_hosts* ]]
    [ "$(snapshot)" = "$before" ]
}

@test "缺少 SSH_KNOWN_HOSTS 時在檢查設定停止，兩邊都不發佈" {
    before=$(snapshot)
    sed -i '/^SSH_KNOWN_HOSTS=/d' "$T/config"
    run guides
    [ "$status" -ne 0 ]
    [[ $output == *檢查設定失敗*缺少欄位:SSH_KNOWN_HOSTS* ]]
    ! [ -e "$T/calls" ] || false
    [ "$(snapshot)" = "$before" ]
}

@test "Wi-Fi 建置失敗不發佈" {
    before=$(snapshot)
    echo CA_SHA256=00 >> "$T/kit.conf"
    run guides
    [ "$status" -ne 0 ]
    [[ $output == *Wi-Fi*建置* ]]
    grep -q '^run ' "$T/docker"
    [ "$(snapshot)" = "$before" ]
}

@test "SSH 轉檔失敗不發佈" {
    before=$(snapshot)
    touch "$T/fail-pdf"
    run guides
    [ "$status" -ne 0 ]
    [[ $output == *SSH*建置* ]]
    [ "$(snapshot)" = "$before" ]
}

@test "有主機略過就停止" {
    before=$(snapshot)
    echo 'lost offline' >> "$T/hosts"
    run guides
    [ "$status" -eq 3 ]
    [[ $output == *略過*lost* ]]
    [ ! -e "$T/docker" ]
    [ "$(snapshot)" = "$before" ]
}

@test "主機只在清單或只在範本時兩邊都不發佈" {
    before=$(snapshot)
    echo 'extra source' >> "$T/hosts"
    run guides
    [ "$status" -ne 0 ]
    [[ $output == *"範本沒有 extra"* ]]
    [ "$(snapshot)" = "$before" ]
    sed -i '$d' "$T/hosts"
    echo '| unknown |' >> "$T/template"
    run guides
    [ "$status" -ne 0 ]
    [[ $output == *"主機清單沒有 unknown"* ]]
    [ "$(snapshot)" = "$before" ]
}

@test "NAS 目的地不存在或查不到群組 GID 時兩邊都不發佈" {
    before=$(snapshot)
    sed -i '/^SSH_DEST=/s|$|/missing|' "$T/config"
    run guides
    [ "$status" -ne 0 ]
    [[ $output == *目的地不存在*"SSH 檢查失敗"* ]]
    [ "$(snapshot)" = "$before" ]
    sed -i 's|/missing$||' "$T/config"
    sed -i 's/team:x/other:x/' "$T/bin/ssh"
    run guides
    [ "$status" -ne 0 ]
    [[ $output == *查不到*"SSH 檢查失敗"* ]]
    [ "$(snapshot)" = "$before" ]
}

@test "SSH_DEST 必須以斜線開頭" {
    for dest in nas '~/nas'; do
        sed -i "s|^SSH_DEST=.*|SSH_DEST=$dest|" "$T/config"
        run guides
        [ "$status" -ne 0 ]
        [[ $output == *檢查設定失敗*SSH_DEST* ]]
        [ ! -e "$T/calls" ]
    done
}

@test "設定有誤或缺少輸入檔時不連線" {
    cp "$T/config" "$T/base"
    for line in 'UNKNOWN=1' 'SSH_MAP=map' 'SSH_PASSWORD_FILE=$(touch "$T/bad")' 'bad'; do
        cat "$T/base" > "$T/config"
        echo "$line" >> "$T/config"
        run guides
        [ "$status" -ne 0 ]
        [ ! -e "$T/calls" ]
        [ ! -e "$T/bad" ]
    done
    sed '/SSH_NAS=/d' "$T/base" > "$T/config"
    run guides
    [ "$status" -ne 0 ]
    [ ! -e "$T/calls" ]
}

@test "預演指出預設 ACL 差異，正式執行修復資料夾和檔案 ACL" {
    guides
    setfacl -k "$T/nas/a"
    run guides --dry-run
    [ "$status" -eq 0 ]
    [[ $output == *將更新:a* ]]
    [ -z "$(getfacl -cd "$T/nas/a")" ]
    guides
    getfacl -cdn "$T/nas/a" | grep -Fx 'group:5201:r-x'
    setfacl -m g:5300:r-- "$T/nas/a/README.md"
    guides
    ! getfacl -cn "$T/nas/a/README.md" | grep -q 5300 || false
}

@test "只有擁有者不同時預演列出更新，正式發佈修復資料夾和五份檔案" {
    guides
    for path in "$T/nas/a" "$T/nas/a/"{README.md,README.pdf,known_hosts,user-ssh-key.sh,user-ssh-key.ps1}; do
        chown nobody "$path"
        run guides --dry-run
        [ "$status" -eq 0 ]
        [[ $output == *將更新:a* ]]
        ! [ -O "$path" ] || false
        run guides
        [ "$status" -eq 0 ]
        [[ $output != *將更新:a* ]]
        [ -O "$path" ]
    done
}

@test "發佈後核對能抓出內容、擁有者或 ACL 異常並列出代號" {
    cat > "$T/bin/setfacl" <<'SH'
#!/bin/bash
set -e
/usr/bin/setfacl "$@"
if [[ $1 == -m && $2 == *g:5201:r-x* ]]; then
    case "$fault" in
        acl) chmod 600 ./a/README.md ;;
        content) echo bad > ./a/README.pdf ;;
        owner) chown nobody ./a/user-ssh-key.sh ;;
    esac
fi
SH
    chmod +x "$T/bin/setfacl"
    for fault in acl content owner; do
        export fault
        run guides
        [ "$status" -ne 0 ]
        [[ $output == *核對失敗:a* ]]
    done
}
