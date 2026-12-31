#!/usr/bin/env bats

setup() {
    export T="$BATS_TEST_TMPDIR"
    export PATH="$T/bin:$PATH"
    script="$BATS_TEST_DIRNAME/../ssh-guide.sh"
    mkdir -p "$T/bin" "$T/remote"
    printf 'team-1=grp-a\nb=grp-b\n' > "$T/map"
    cat > "$T/bin/ssh" <<'SH'
#!/bin/bash
set -euo pipefail
echo "$*" >> "$T/ssh"
while (($#)); do
    case "$1" in
        -o|-p|-i) shift 2 ;;
        --) shift; break ;;
        -*) shift ;;
        *) break ;;
    esac
done
dest="$1"
shift
case "$dest" in
    host-gid) cat "$T/groups" ;;
    host-nas)
        echo "$dest" >> "$T/connections"
        echo "$*" >> "$T/nas-command"
        PATH="$T/remote:$PATH" exec sh -c "$*" ;;
    dest-z)
        PATH="$T/remote-run:$PATH" exec sh -c "$*" ;;
    dest-x|dest-y)
        cat > "$T/$dest.stdin"
        cat "$T/$dest.conf" ;;
    *) exit 255 ;;
esac
SH
    chmod +x "$T/bin/ssh"
}

guide() { bash "$script" "$@"; }

@test "ssh-guide 沒有註解行" {
    run grep -nE '^\s*#([^!]|$)' "$script"
    [ "$status" -eq 1 ]
}

@test "ssh-guide --help 列出三個子命令" {
    run guide --help
    [ "$status" -eq 0 ]
    [[ "$output" == *collect* && "$output" == *build* && "$output" == *publish* ]]
}

collect() {
    guide collect --hosts "$T/hosts" "$@" 2>"$T/err"
}

hosts() {
    printf '# hosts\n\nhost-a dest-x\nhost-b dest-y\n' > "$T/hosts"
    printf 'simple_deny_groups = grp-c\n  simple_allow_groups  =  grp-a , grp-b  \n' > "$T/dest-x.conf"
    echo 'simple_allow_groups=grp-b' > "$T/dest-y.conf"
}

@test "collect 依目的地讀取設定，保留主機名稱，無密碼檔時直接讀取" {
    hosts
    run collect --ssh-opt -T --ssh-opt -q
    [ "$status" -eq 0 ]
    [ "$output" = $'host-a\tgrp-a,grp-b\nhost-b\tgrp-b' ]
    [ "$(wc -l < "$T/ssh")" -eq 2 ]
    while read -r line; do
        [[ "$line" == *"-o BatchMode=yes"*"-o ConnectTimeout=5"*"-T -q "* ]]
        [[ "$line" == *"sh -c 'cat /etc/sssd/sssd.conf; cat /etc/sssd/conf.d/*.conf 2>/dev/null; true'"* ]]
        [[ "$line" != *sudo* ]]
    done < "$T/ssh"
}

@test "collect 每台都從 stdin 收到密碼與換行，命令列不用 sudo -n 也不含密碼" {
    hosts
    printf 'test secret' > "$T/password"
    echo 'test secret' > "$T/expected"
    run collect --password-file "$T/password"
    [ "$status" -eq 0 ]
    cmp "$T/expected" "$T/dest-x.stdin"
    cmp "$T/expected" "$T/dest-y.stdin"
    [ "$(grep -Fc "sudo -S -p '' sh -c 'cat /etc/sssd/sssd.conf; cat /etc/sssd/conf.d/*.conf 2>/dev/null; true'" "$T/ssh")" -eq 2 ]
    ! grep -E 'sudo -n|test secret' "$T/ssh" || false
}

@test "collect 連線失敗或讀不到設定時警告，繼續收集並回傳 3" {
    hosts
    printf 'host-c host-z\nhost-a dest-x\nhost-b dest-y\n' > "$T/hosts"
    rm "$T/dest-x.conf"
    run collect
    [ "$status" -eq 3 ]
    [ "$output" = $'host-b\tgrp-b' ]
    grep -Fq '略過 host-c:' "$T/err"
    grep -Fq '略過 host-a:' "$T/err"
}

template() {
    cat > "$T/template" <<'MD'
連線方式

| 主機 | 說明 |
|---|---|
| `host-c` | 共用 |
| host-b | 乙 |
| host-a | 甲 |
| host-d | 未收集 |

保留 host-d 與 `host-a`。
MD
    printf 'host-a\tgrp-a\nhost-b\tgrp-ab,grp-b\nhost-c\tgrp-b,grp-a\nhost-e\tgrp-c\n' > "$T/access"
}

build() {
    guide build --template "$T/template" --map "$T/map" --access "$T/access" --out "$T/out" "$@" 2>"$T/err"
}

@test "build 精確比對群組，依範本順序保留原文，警告缺列並保留其他資料夾" {
    template
    mkdir -p "$T/out/old" "$T/out/b"
    echo keep > "$T/out/old/file"
    echo stale > "$T/out/b/連線說明.md"
    run build
    [ "$status" -eq 0 ]
    grep -Fq '範本沒有 host-e' "$T/err"
    diff -u <(sed '/^| host-[bd] /d' "$T/template") "$T/out/team-1/連線說明.md"
    diff -u <(sed '/^| host-[ad] /d' "$T/template") "$T/out/b/連線說明.md"
    [ "$(cat "$T/out/old/file")" = keep ]
}

@test "build 群組只有範本外的主機時失敗" {
    template
    echo 'c=grp-c' >> "$T/map"
    run build
    [ "$status" -ne 0 ]
}

@test "build 拒絕重複代號" {
    template
    echo 'b=grp-a' >> "$T/map"
    run build
    [ "$status" -ne 0 ]
}

@test "build 拒絕不合法代號" {
    template
    for code in A a_b a.b; do
        echo "$code=grp-a" > "$T/map"
        run build
        [ "$status" -ne 0 ]
    done
}

converter() {
    cat > "$T/bin/convert-guide" <<'SH'
#!/bin/bash
set -euo pipefail
mkdir "$T/pdf"
cd "$T/pdf"
tar -xf -
shopt -s globstar
files=()
for md in **/*.md; do
    [[ "$md" != "${1:-}" ]] || continue
    cp "$md" "${md%.md}.pdf"
    files+=("${md%.md}.pdf")
done
tar -cf - "${files[@]}"
SH
    chmod +x "$T/bin/convert-guide"
}

@test "build 將輸出目錄所有 Markdown 以相對路徑送去轉檔並解回 PDF" {
    template
    converter
    mkdir -p "$T/out/old"
    echo keep > "$T/out/old/other.md"
    run build --pdf-cmd convert-guide
    [ "$status" -eq 0 ]
    for name in team-1/連線說明 b/連線說明 old/other; do
        cmp "$T/out/$name.md" "$T/out/$name.pdf"
    done
}

@test "build 轉檔成功但少一份 PDF 時失敗" {
    template
    converter
    run build --pdf-cmd 'convert-guide b/連線說明.md'
    [ "$status" -ne 0 ]
    [ -f "$T/pdf/team-1/連線說明.pdf" ]
}

nas() {
    mkdir -p "$T/dest/old"
    echo keep > "$T/dest/old/連線說明.md"
    for code in team-1 b old; do
        mkdir -p "$T/out/$code"
        for ext in md pdf; do
            echo "$code $ext" > "$T/out/$code/連線說明.$ext"
        done
    done
    cat > "$T/remote/getent" <<'SH'
#!/bin/bash
set -euo pipefail
echo "$*" >> "$T/getent"
case "$*" in
    'group grp-a') echo 'grp-a:x:4101:' ;;
    'group grp-b') [ ! -f "$T/missing" ] || exit 2; echo 'grp-b:x:4102:' ;;
    *) exit 2 ;;
esac
SH
    cat > "$T/remote/setfacl" <<'SH'
#!/bin/bash
set -euo pipefail
echo "$PWD $*" >> "$T/acl"
SH
    chmod +x "$T/remote/"*
}

publish() {
    guide publish --out "$T/out" --map "$T/map" --nas host-nas --dest "$T/dest" "$@"
}

@test "publish --dry-run 列出各代號的權限設定，不連線也不處理舊代號" {
    nas
    run publish --dry-run
    [ "$status" -eq 0 ]
    [ ! -e "$T/ssh" ]
    [[ "$output" == *team-1* && "$output" == *grp-a* && "$output" == *grp-b* ]]
    [[ "$output" != *grp-c* && "$output" != *old/* ]]
    for group in grp-a grp-b; do
        grep -E "getent.*group.*$group" <<< "$output"
    done
    for cmd in setfacl chmod; do
        [ "$(grep -o "$cmd" <<< "$output" | wc -l)" -ge 2 ]
    done
    [[ "$output" == *"chmod 700"* && "$output" == *"chmod 600"* ]]
    echo "team-1=grp-a" > "$T/map"
    run publish --dry-run
    [ "$status" -eq 0 ]
    [ ! -e "$T/ssh" ]
    [[ "$output" == *grp-a* && "$output" != *grp-b* ]]
}

check_access() {
    local code="$1" gid="$2" dir="$T/dest/$1" ext
    [ "$(stat -c %a "$dir")" = 700 ]
    grep -E "(^|[ /])$code(/| |$)" "$T/acl" > "$T/$code.acl"
    grep -Eq -- ' -[^ ]*b( |$)' "$T/$code.acl"
    grep -F "g:grp-admin:r-x,g:$gid:r-x" "$T/$code.acl" | grep -Eq -- ' -m '
    grep -E -- '( -[dm]*d[dm]* |default:|d:g:)' "$T/$code.acl" | grep -Fq "g:$gid:r-x"
    for ext in md pdf; do
        cmp "$T/out/$code/連線說明.$ext" "$dir/連線說明.$ext"
        [ "$(stat -c %a "$dir/連線說明.$ext")" = 600 ]
        grep -F "連線說明.$ext" "$T/$code.acl" | grep -Fq "g:grp-admin:r--,g:$gid:r--"
    done
}

@test "publish 一次 ssh 傳送兩份指南，依 NAS gid 設定目錄、預設及檔案 ACL" {
    nas
    run publish --admin-group grp-admin
    [ "$status" -eq 0 ]
    [ "$(cat "$T/connections")" = host-nas ]
    grep -Fxq 'group grp-a' "$T/getent"
    grep -Fxq 'group grp-b' "$T/getent"
    check_access team-1 4101
    check_access b 4102
    [ "$(cat "$T/dest/old/連線說明.md")" = keep ]
    [ ! -e "$T/dest/old/連線說明.pdf" ]
}

@test "publish --gid-host 一次查詢所有群組，NAS 指令直接使用數字 gid" {
    nas
    printf 'grp-b:x:5202:\ngrp-a:x:5201:\n' > "$T/groups"
    run publish --gid-host host-gid --admin-group grp-admin
    [ "$status" -eq 0 ]
    [ "$(grep -F host-gid "$T/ssh")" = "-o BatchMode=yes -- host-gid getent group 'grp-a' 'grp-b'" ]
    grep -Fq 5201 "$T/nas-command"
    grep -Fq 5202 "$T/nas-command"
    ! grep -Fq getent "$T/nas-command" || false
    check_access team-1 5201
    check_access b 5202
}

@test "publish --gid-host 缺少一個群組時失敗且不連 NAS" {
    nas
    echo 'grp-a:x:5201:' > "$T/groups"
    run publish --gid-host host-gid
    [ "$status" -ne 0 ]
    [ "$(cat "$T/ssh")" = "-o BatchMode=yes -- host-gid getent group 'grp-a' 'grp-b'" ]
    [ ! -e "$T/connections" ]
}

@test "publish --dry-run --gid-host 不連線，列出查詢指令與各代號的 gid 佔位" {
    nas
    run publish --dry-run --gid-host host-gid
    [ "$status" -eq 0 ]
    [ ! -e "$T/ssh" ]
    grep -E 'host-gid.*getent group.*grp-a.*grp-b' <<< "$output"
    [[ "$output" == *'<gid:team-1>'* && "$output" == *'<gid:b>'* ]]
}

@test "publish 查不到 gid 就停止，不以群組名稱替代" {
    nas
    touch "$T/missing"
    run publish
    [ "$status" -ne 0 ]
    grep -Fxq 'group grp-b' "$T/getent"
    if [ -e "$T/acl" ]; then
        ! grep -Fq 'g:grp-b:' "$T/acl" || false
    fi
}

@test "publish 目的地不存在時失敗，不建立目的地" {
    nas
    mv "$T/dest" "$T/other"
    run publish
    [ "$status" -ne 0 ]
    [ ! -e "$T/dest" ]
}

@test "collect 沒有 conf.d 設定檔時仍讀到 sssd.conf 的群組" {
    mkdir -p "$T/remote-run"
    cat > "$T/remote-run/sudo" <<'SH'
#!/bin/bash
[ "$1" = -S ] && shift
[ "$1" = -p ] && shift 2
cat > /dev/null
exec "$@"
SH
    cat > "$T/remote-run/cat" <<'SH'
#!/bin/bash
for f in "$@"; do
    case "$f" in
        /etc/sssd/sssd.conf) printf 'simple_allow_groups = grp-a\n' ;;
        *) echo "cat: $f: No such file or directory" >&2; exit 1 ;;
    esac
done
SH
    chmod +x "$T/remote-run/sudo" "$T/remote-run/cat"
    echo 'host-c dest-z' > "$T/hosts"
    printf 'pw' > "$T/password"
    run bash "$script" collect --hosts "$T/hosts" --password-file "$T/password"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [ "$output" = $'host-c\tgrp-a' ]
}
