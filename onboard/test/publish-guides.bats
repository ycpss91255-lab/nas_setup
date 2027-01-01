#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    export T="$BATS_TEST_TMPDIR"
    export HOME="$T"
    CA=/repo/radius/client/test/fixtures/test-ca.pem
    . /repo/radius/client/test/guide-helper.bash
    test_guide
    export PATH="$T/bin:$PATH"
    mkdir -p "$T/bin" "$T/nas/a" "$T/local" "$T/remote"
    echo keep > "$T/nas/a/notes"
    echo keep > "$T/local/old.mobileconfig"
    echo keep > "$T/remote/notes"
    printf 'host source\n' > "$T/hosts"
    printf 'a=team\n' > "$T/map"
    printf '| 主機 |\n|---|\n| host |\n' > "$T/template"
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
    gid) echo team:x:5201: ;;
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

guides() { bash /repo/onboard/publish-guides.sh --config "$T/config" "$@"; }

snapshot() {
    find "$T/local" "$T/remote" "$T/nas" -type f -printf '%p %i %T@ %C@\n' | sort
}

@test "一次更新兩份說明，保留其他檔案，再跑不改檔案和權限" {
    before=$(snapshot)
    guides
    cmp "$T/template" "$T/nas/a/README.pdf"
    cmp /repo/onboard/user-ssh-key.sh "$T/nas/a/user-ssh-key.sh"
    (cd "$T/local" && sha256sum -c 管理員用/SHA256SUMS)
    (cd "$T/remote" && sha256sum -c "$T/local/管理員用/SHA256SUMS")
    [ ! -e "$T/remote/管理員用/SHA256SUMS" ]
    grep -q '\.pdf$' "$T/local/管理員用/SHA256SUMS"
    [ "$(snapshot | grep -E '/(notes|old.mobileconfig) ')" = "$before" ]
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

@test "發佈後核對能抓出內容或 ACL 異常並列出代號" {
    cat > "$T/bin/setfacl" <<'SH'
#!/bin/bash
set -e
/usr/bin/setfacl "$@"
if [[ $1 == -m && $2 == *g:5201:r-x* ]]; then
    if [[ $fault == acl ]]; then chmod 600 ./a/README.md; else echo bad > ./a/README.pdf; fi
fi
SH
    chmod +x "$T/bin/setfacl"
    for fault in acl content; do
        export fault
        run guides
        [ "$status" -ne 0 ]
        [[ $output == *核對失敗:a* ]]
    done
}
