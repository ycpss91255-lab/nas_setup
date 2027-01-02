#!/usr/bin/env bats

setup() {
    [ -f "${FLEET_DOCKERENV:-/.dockerenv}" ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"
    export T
    export PATH="$T/bin:$PATH"
    script="$BATS_TEST_DIRNAME/../ssh-guide.sh"
    mkdir -p "$T/bin" "$T/remote"
    printf 'team-1=grp-a\nb=grp-b\n' > "$T/map"
    : > "$T/known_hosts"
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
        cmd="$*"
        PATH="$T/remote-run:$PATH" exec sh -c "${cmd//\/etc\/sssd/$T/sssd}" ;;
    dest-x|dest-y)
        cat > "$T/$dest.stdin"
        cat "$T/$dest.conf" ;;
    *) exit 255 ;;
esac
SH
    chmod +x "$T/bin/ssh"
}

teardown() { rm -rf "$T"; }

guide() { bash "$script" "$@"; }

@test "ssh-guide 沒有註解行" {
    run grep -nE '^\s*#([^!]|$)' "$script"
    [ "$status" -eq 1 ]
}

@test "ssh-guide --help 列出四個子命令" {
    run guide --help
    [ "$status" -eq 0 ]
    [[ "$output" == *hostkeys* && "$output" == *--domain* && "$output" == *--known-hosts* && "$output" == *collect* && "$output" == *build* && "$output" == *publish* ]]
}

@test "ssh-guide --help 說明新檔名與必要選項" {
    run guide --help
    [ "$status" -eq 0 ]
    [[ "$output" == *README.md* && "$output" == *README.pdf* ]]
    grep -E 'build .*user-ssh-key\.sh' <<< "$output"
    grep -E 'publish .*user-ssh-key\.sh' <<< "$output"
    [[ "$output" == *--gid-host* && "$output" != *"[--gid-host"* && "$output" != *--ssh-opt* ]]
}

@test "README 說明發布需要 PDF 並示範指定 --gid-host" {
    local doc
    doc=$(sed -n '/^### 分組製作 SSH 連線說明$/,/^##/p' "$BATS_TEST_DIRNAME/../README.md")
    [[ "$doc" == *README.md* && "$doc" == *README.pdf* ]]
    grep -Ei '(publish|發布).*(需|須|要).*PDF|PDF.*才能(發布| publish)' <<< "$doc"
    grep -E 'ssh-guide.sh publish .*--gid-host ' <<< "$doc"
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
    run collect
    [ "$status" -eq 0 ]
    [ "$output" = $'host-a\tgrp-a,grp-b\nhost-b\tgrp-b' ]
    [ "$(wc -l < "$T/ssh")" -eq 2 ]
    while read -r line; do
        [[ "$line" == *"-o BatchMode=yes"*"-o ConnectTimeout=5"*" -- "* ]]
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
    [ "$(grep -Fc "sudo -S -p '' sh -c " "$T/ssh")" -eq 2 ]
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

@test "collect 拒絕 --ssh-opt" {
    hosts
    run collect --ssh-opt -T
    [ "$status" -ne 0 ]
    [ ! -e "$T/ssh" ]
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
    guide build --template "$T/template" --map "$T/map" --access "$T/access" --known-hosts "$T/known_hosts" --out "$T/out" "$@" 2>"$T/err"
}

@test "build 精確比對群組，依範本順序保留原文，警告缺列並保留其他資料夾" {
    template
    mkdir -p "$T/out/old" "$T/out/b"
    echo keep > "$T/out/old/file"
    echo stale > "$T/out/b/README.md"
    run build
    [ "$status" -eq 0 ]
    grep -Fq '範本沒有 host-e' "$T/err"
    diff -u <(sed '/^| host-[bd] /d' "$T/template") "$T/out/team-1/README.md"
    diff -u <(sed '/^| host-[ad] /d' "$T/template") "$T/out/b/README.md"
    [ "$(cat "$T/out/old/file")" = keep ]
}

@test "build --strict 列出雙向缺漏的主機且不輸出檔案" {
    template
    run build --strict
    [ "$status" -ne 0 ]
    grep -Fq '範本沒有 host-e' "$T/err"
    grep -Fq '主機清單沒有 host-d' "$T/err"
    [ ! -e "$T/out" ]
}

@test "build 從腳本旁複製 user-ssh-key.sh，和 README.md 一樣從工作目錄移入每個代號" {
    template
    cp "$script" "$T/ssh-guide.sh"
    script="$T/ssh-guide.sh"
    cp "$BATS_TEST_DIRNAME/../user-ssh-key.sh" "$T/user-ssh-key.sh"
    printf '\n' >> "$T/user-ssh-key.sh"
    cat > "$T/bin/mv" <<'SH'
#!/bin/bash
set -euo pipefail
echo "$*" >> "$T/moves"
exec /bin/mv "$@"
SH
    chmod +x "$T/bin/mv"
    mkdir -p "$T/out/b"
    ln -s "$T/map" "$T/out/b/known_hosts"
    ln -s "$T/map" "$T/out/b/user-ssh-key.sh"
    run build
    [ "$status" -eq 0 ]
    for code in team-1 b; do
        [ ! -L "$T/out/$code/user-ssh-key.sh" ]
        cmp "$T/user-ssh-key.sh" "$T/out/$code/user-ssh-key.sh"
        grep -F -- " $T/out/$code/README.md" "$T/moves" | sed 's/README\.md/user-ssh-key.sh/g' > "$T/expected"
        grep -q -- '^-fT ' "$T/expected"
        grep -F -- " $T/out/$code/user-ssh-key.sh" "$T/moves" > "$T/actual"
        cmp "$T/expected" "$T/actual"
        [ ! -L "$T/out/$code/known_hosts" ]
        sed 's/user-ssh-key.sh/known_hosts/g' "$T/expected" > "$T/expected-keys"
        grep -F -- " $T/out/$code/known_hosts" "$T/moves" > "$T/actual"
        cmp "$T/expected-keys" "$T/actual"
    done
}

@test "build 將含等號的相對路徑當成檔案讀取" {
    template
    cd "$T"
    for file in map access template; do
        mv "$file" "$file=test"
    done
    run guide build --map map=test --access access=test --known-hosts known_hosts --template template=test --out out
    [ "$status" -eq 0 ]
    diff -u <(sed '/^| host-[bd] /d' template=test) out/team-1/README.md
}

@test "build 保留代號資料夾內的其他檔案" {
    template
    mkdir -p "$T/out/b/sub"
    echo keep > "$T/out/b/notes.md"
    echo keep > "$T/out/b/sub/file"
    run build
    [ "$status" -eq 0 ]
    [ "$(cat "$T/out/b/notes.md")" = keep ]
    [ "$(cat "$T/out/b/sub/file")" = keep ]
}

@test "build 表格中途有資料行缺少開頭直線時失敗" {
    template
    sed -i 's/^| host-b/host-b/' "$T/template"
    run build
    [ "$status" -ne 0 ]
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
find . -type f | sort > "$T/sent"
shopt -s globstar
files=()
for md in **/*.md; do
    [[ "$md" != "${1:-}" ]] || continue
    cp "$md" "${md%.md}.pdf"
    files+=("${md%.md}.pdf")
done
mkdir -p old
echo extra > old/README.pdf
echo extra > b/other.pdf
tar -cf - "${files[@]/#/./}" ./old/README.pdf ./b/other.pdf
SH
    chmod +x "$T/bin/convert-guide"
}

@test "build 只轉換對照檔中的 README.md 並只解回對應的 README.pdf" {
    template
    converter
    mkdir -p "$T/out/old" "$T/out/b"
    echo keep > "$T/out/old/README.md"
    echo keep > "$T/out/b/other.md"
    echo stale > "$T/out/b/README.pdf"
    run build --pdf-cmd convert-guide
    [ "$status" -eq 0 ]
    [ "$(cat "$T/sent")" = $'./b/README.md\n./team-1/README.md' ]
    [ ! -e "$T/out/old/README.pdf" ]
    [ ! -e "$T/out/b/other.pdf" ]
    for name in team-1/README b/README; do
        cmp "$BATS_TEST_DIRNAME/../user-ssh-key.sh" "$T/out/${name%/*}/user-ssh-key.sh"
        cmp "$T/out/$name.md" "$T/out/$name.pdf"
    done
}

@test "build 轉檔成功但少一份 PDF 時失敗" {
    template
    converter
    mkdir -p "$T/out/b"
    echo stale > "$T/out/b/README.pdf"
    run build --pdf-cmd 'convert-guide b/README.md'
    [ "$status" -ne 0 ]
    [ -f "$T/pdf/team-1/README.pdf" ]
}

@test "build 拒絕轉檔結果中的符號連結與錯誤檔案類型" {
    template
    echo 'b=grp-b' > "$T/map"
    for kind in pdf-link pdf-dir code-file code-link; do
        mkdir -p "$T/$kind/target"
        cd "$T/$kind"
        echo pdf > target/README.pdf
        case "$kind" in
            pdf-link) mkdir b; ln -s ../target/README.pdf b/README.pdf ;;
            pdf-dir) mkdir -p b/README.pdf ;;
            code-file) touch b ;;
            code-link) ln -s target b ;;
        esac
        tar -cf result.tar target b
        run build --pdf-cmd 'cat >/dev/null && cat result.tar'
        [ "$status" -ne 0 ]
        [ ! -e "$T/out/b/README.pdf" ]
    done
}

nas() {
    mkdir -p "$T/dest/old"
    echo keep > "$T/dest/old/README.md"
    for code in team-1 b old; do
        mkdir -p "$T/out/$code"
        echo "$code keys" > "$T/out/$code/known_hosts"
        echo "$code script" > "$T/out/$code/user-ssh-key.sh"
        for ext in md pdf; do
            echo "$code $ext" > "$T/out/$code/README.$ext"
        done
    done
    printf 'grp-b:x:5202:\ngrp-a:x:5201:\n' > "$T/groups"
    cat > "$T/remote/setfacl" <<'SH'
#!/bin/bash
set -euo pipefail
echo "$PWD $*" >> "$T/acl"
[[ -z ${FAIL_FILE_ACL:-} || "$*" != *"u::rw-,"* ]] || exit 1
SH
    cat > "$T/remote/getfacl" <<'SH'
#!/bin/bash
set -eu
path=${!#}
if [[ -d $path ]]; then owner=rwx; perm=r-x; else owner=rw-; perm=r--; fi
line=$(grep -F " $path" "$T/acl" | tail -1)
[[ $line == *g:*":$perm,g:"* ]] || exit 0
admin=${line#*,g:}
admin=${admin#*,g:}
admin=${admin%%:*}
gid=${line##*,g:}
gid=${gid%%:*}
[[ $* != *-n* ]] || admin=5300
printf 'user::%s\ngroup::---\ngroup:%s:%s\ngroup:%s:%s\nmask::%s\nother::---\n' "$owner" "$gid" "$perm" "$admin" "$perm" "$perm"
SH
    chmod +x "$T/remote/"*
}

publish() {
    guide publish --out "$T/out" --map "$T/map" --nas host-nas --dest "$T/dest" "$@"
}

@test "publish --dry-run 列出各代號的權限設定，不連線也不處理舊代號" {
    nas
    run publish --dry-run --gid-host host-gid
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
    [[ "$output" == *user-ssh-key.sh* && "$output" == *known_hosts* ]]
    echo "team-1=grp-a" > "$T/map"
    run publish --dry-run --gid-host host-gid
    [ "$status" -eq 0 ]
    [ ! -e "$T/ssh" ]
    [[ "$output" == *grp-a* && "$output" != *grp-b* ]]
}

check_access() {
    local code="$1" gid="$2" dir="$T/dest/$1" file
    [ "$(stat -c %a "$dir")" = 700 ]
    grep -E "(^|[ /])$code(/| |$)" "$T/acl" > "$T/$code.acl"
    grep -Eq -- ' -[^ ]*b( |$)' "$T/$code.acl"
    local acl="u::rwx,g::---,o::---,g:grp-admin:r-x,g:$gid:r-x"
    grep -Fxq -- "$T/dest -m $acl ./$code" "$T/$code.acl"
    grep -Fq -- " -d -m $acl ./$code" "$T/$code.acl"
    for file in README.md README.pdf user-ssh-key.sh known_hosts; do
        cmp "$T/out/$code/$file" "$dir/$file"
        [ "$(stat -c %a "$dir/$file")" = 600 ]
        grep -F "./$code/$file" "$T/$code.acl" | grep -Fq -- " -b "
        grep -F "./$code/$file" "$T/$code.acl" | grep -Fq -- " -m u::rw-,g::---,o::---,g:grp-admin:r--,g:$gid:r-- "
    done
}

@test "publish 保留目的地的既有檔案" {
    nas
    mkdir "$T/dest/b"
    for ext in md pdf; do
        echo keep > "$T/dest/b/連線說明.$ext"
    done
    run publish --gid-host host-gid
    [ "$status" -eq 0 ]
    for ext in md pdf; do
        [ "$(cat "$T/dest/b/連線說明.$ext")" = keep ]
    done
    [ "$(cat "$T/dest/old/README.md")" = keep ]
    [ ! -e "$T/dest/old/README.pdf" ]
    [ ! -e "$T/dest/old/user-ssh-key.sh" ]
}

@test "publish 在 NAS 解 tar 時不沿用封存檔的擁有者" {
    nas
    run publish --gid-host host-gid
    [ "$status" -eq 0 ]
    grep -Eq '^tar .*--no-same-owner( |$)' "$T/nas-command"
}

@test "publish 關閉目錄後才放入新檔，四份檔案 ACL 都設好才開放目錄與預設 ACL" {
    nas
    echo 'b=grp-b' > "$T/map"
    cat > "$T/remote/mv" <<'SH'
#!/bin/bash
set -euo pipefail
echo "mv $*" >> "$T/acl"
exec /bin/mv "$@"
SH
    cat > "$T/remote/chmod" <<'SH'
#!/bin/bash
set -euo pipefail
echo "chmod $*" >> "$T/acl"
exec /bin/chmod "$@"
SH
    chmod +x "$T/remote/mv" "$T/remote/chmod"
    run publish --gid-host host-gid --admin-group grp-admin
    [ "$status" -eq 0 ]
    check_access b 5202
    for file in README.md README.pdf user-ssh-key.sh known_hosts; do
        awk -v file="$file" '
            / -b \.\/b$/ { cleared = NR }
            / -k \.\/b$/ { defaults = NR }
            / -m u::rwx,g::---,o::--- \.\/b$/ { closed = NR }
            /^mv / {
                if (!cleared || !defaults || closed <= cleared || closed <= defaults) exit 1
                if (index($0, file)) moved = NR
            }
            index($0, file) && / -b / && moved { reset = NR }
            index($0, file) && /^chmod 600 / && reset { mode = NR }
            index($0, file) && / -m u::rw-,/ && mode { ready = NR }
            / -m u::rwx,.*g:grp-admin:/ { if (!ready) exit 1 }
            END { if (!ready) exit 1 }
        ' "$T/acl"
    done
}

@test "publish 設定檔案 ACL 失敗時目錄維持關閉" {
    nas
    mkdir "$T/dest/team-1"
    export FAIL_FILE_ACL=1
    run publish --gid-host host-gid --admin-group grp-admin
    [ "$status" -ne 0 ]
    grep -Fq 'u::rw-,' "$T/acl"
    grep -Fxq "$T/dest -m u::rwx,g::---,o::--- ./team-1" "$T/acl"
    ! grep -Fq 'g:grp-admin:r-x' "$T/acl" || false
}

@test "publish --gid-host 一次查詢所有群組，NAS 使用數字 gid 設定 ACL" {
    nas
    run publish --gid-host host-gid --admin-group grp-admin
    [ "$status" -eq 0 ]
    [ "$(grep -F host-gid "$T/ssh")" = "-o BatchMode=yes -- host-gid getent group 'grp-a' 'grp-b'" ]
    [ "$(cat "$T/connections")" = host-nas ]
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

@test "publish 即使預覽也必須給 --gid-host" {
    nas
    run publish
    [ "$status" -ne 0 ]
    [[ "$output" == *--gid-host* ]]
    run publish --dry-run
    [ "$status" -ne 0 ]
    [[ "$output" == *--gid-host* ]]
    [ ! -e "$T/ssh" ]
}

@test "publish 缺 README.pdf 時提示先轉檔，不連 NAS" {
    nas
    rm "$T/out/b/README.pdf"
    run publish --gid-host host-gid
    [ "$status" -ne 0 ]
    [[ "$output" == *"先用 --pdf-cmd 產生 PDF"* ]]
    [ ! -e "$T/connections" ]
}

@test "publish 缺 user-ssh-key.sh 時不連 NAS" {
    nas
    rm "$T/out/b/user-ssh-key.sh"
    run publish --gid-host host-gid
    [ "$status" -ne 0 ]
    [ ! -e "$T/connections" ]
}

@test "publish 的 user-ssh-key.sh 是指向一般檔案的符號連結時不連 NAS" {
    nas
    ln -sf ../team-1/user-ssh-key.sh "$T/out/b/user-ssh-key.sh"
    run publish --gid-host host-gid
    [ "$status" -ne 0 ]
    [ ! -e "$T/connections" ]
}

@test "publish 子資料夾是符號連結時印出錯誤並停止" {
    nas
    ln -s old "$T/dest/team-1"
    run publish --gid-host host-gid
    [ "$status" -ne 0 ]
    [ "$(cat "$T/connections")" = host-nas ]
    [[ "$output" == *錯誤* && "$output" == *team-1* ]]
    [ -L "$T/dest/team-1" ]
    [ "$(cat "$T/dest/old/README.md")" = keep ]
    [ ! -e "$T/acl" ]
}

@test "publish 目的地不存在時失敗，不建立目的地" {
    nas
    mv "$T/dest" "$T/other"
    run publish --gid-host host-gid
    [ "$status" -ne 0 ]
    [ ! -e "$T/dest" ]
}

remote_config() {
    mkdir -p "$T/remote-run" "$T/sssd/conf.d"
    echo 'host-c dest-z' > "$T/hosts"
    echo 'simple_allow_groups = grp-a' > "$T/sssd/sssd.conf"
    cat > "$T/remote-run/cat" <<'SH'
#!/bin/bash
for f in "$@"; do
    [[ "$f" != */unreadable.conf ]] || exit 1
done
exec /bin/cat "$@"
SH
    chmod +x "$T/remote-run/cat"
}

@test "collect 沒有 conf.d 設定檔時仍讀到 sssd.conf 的群組" {
    remote_config
    cat > "$T/remote-run/sudo" <<'SH'
#!/bin/bash
[ "$1" = -S ] && shift
[ "$1" = -p ] && shift 2
cat > /dev/null
exec "$@"
SH
    chmod +x "$T/remote-run/sudo"
    printf 'pw' > "$T/password"
    run collect --password-file "$T/password"
    [ "$status" -eq 0 ]
    [ "$output" = $'host-c\tgrp-a' ]
}

@test "collect 讀取 conf.d 的設定" {
    remote_config
    echo 'simple_allow_groups = grp-b' > "$T/sssd/conf.d/override.conf"
    run collect
    [ "$status" -eq 0 ]
    [ "$output" = $'host-c\tgrp-b' ]
}

@test "collect 在沒有結尾換行的主設定與各 conf.d 檔案之間分行" {
    remote_config
    printf 'simple_allow_groups=grp-a' > "$T/sssd/sssd.conf"
    for name in b c; do
        printf 'simple_allow_groups=grp-%s' "$name" > "$T/sssd/conf.d/$name.conf"
        run collect
        [ "$status" -eq 0 ]
        [ "$output" = $'host-c\tgrp-'"$name" ]
    done
}

@test "collect 只去除值兩端及逗號兩側的空白，保留群組名稱內的空白" {
    remote_config
    printf 'simple_allow_groups = \tgrp  a \t,  grp b ,\tgrp c  \n' > "$T/sssd/sssd.conf"
    run collect
    [ "$status" -eq 0 ]
    [ "$output" = $'host-c\tgrp  a,grp b,grp c' ]
}

check_skipped_host() {
    echo 'host-b dest-y' >> "$T/hosts"
    echo 'simple_allow_groups=grp-b' > "$T/dest-y.conf"
    run collect
    [ "$status" -eq 3 ]
    [ "$output" = $'host-b\tgrp-b' ]
    grep -Fq '略過 host-c:' "$T/err"
}

@test "collect 缺少 sssd.conf 時即使 conf.d 有群組也略過主機" {
    remote_config
    mv "$T/sssd/sssd.conf" "$T/sssd/conf.d/override.conf"
    check_skipped_host
}

@test "collect 任一 conf.d 設定檔讀取失敗就略過主機" {
    remote_config
    touch "$T/sssd/conf.d/unreadable.conf"
    echo 'simple_allow_groups = grp-a' > "$T/sssd/conf.d/z.conf"
    check_skipped_host
}

hostkeys() {
    guide hostkeys --hosts "$T/hosts" --domain example.org 2>"$T/err"
}

@test "hostkeys 沿用主機清單，嚴格驗證，主機轉小寫並只保留有效類型與 base64" {
    hosts
    sed -i 's/host-a/Host-A/' "$T/hosts"
    cat > "$T/dest-x.conf" <<'KEYS'
ssh-ed25519 AAAA user-a
ssh-dss AAAA
ssh-rsa A==A
ssh-rsa AAA
ssh-rsa AAA!
ssh-rsa A===
ecdsa-sha2-nistp256 YQ== comment
KEYS
    echo 'ssh-rsa YWI= comment' > "$T/dest-y.conf"
    run hostkeys
    [ "$status" -eq 0 ]
    [ "$output" = $'host-a.example.org ssh-ed25519 AAAA\nhost-a.example.org ecdsa-sha2-nistp256 YQ==\nhost-b.example.org ssh-rsa YWI=' ]
    for dest in dest-x dest-y; do
        grep -qxF -- "-o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes -- $dest cat /etc/ssh/ssh_host_*_key.pub" "$T/ssh"
        [ ! -s "$T/$dest.stdin" ]
    done
}

@test "hostkeys 需要 domain 與 hosts，連線失敗或無有效行警告後繼續" {
    hosts
    run guide hostkeys --hosts "$T/hosts"
    [ "$status" -eq 1 ]
    run guide hostkeys --domain example.org
    [ "$status" -eq 1 ]
    [ ! -e "$T/ssh" ]
    printf 'host-c host-z\nhost-a dest-x\nhost-b dest-y' > "$T/hosts"
    echo 'ssh-rsa AAAA' > "$T/dest-y.conf"
    run hostkeys
    [ "$status" -eq 3 ]
    [ "$output" = 'host-b.example.org ssh-rsa AAAA' ]
    grep -F '略過 host-c' "$T/err"
    grep -F '略過 host-a' "$T/err"
}

@test "build 必須給 --known-hosts，拒絕雜湊、標記與逗號清單" {
    template
    run guide build --template "$T/template" --map "$T/map" --access "$T/access" --out "$T/out"
    [ "$status" -eq 1 ]
    [[ "$output" == *--known-hosts* ]]
    for host in '|1|AAAA|BBBB' '@revoked host-a' 'host-a,host-b'; do
        echo "$host ssh-rsa AAAA" > "$T/known_hosts"
        run build
        [ "$status" -eq 1 ]
        [ ! -e "$T/out/b/known_hosts" ]
    done
}

@test "build 只依各組完整名稱欄的反引號主機保留多把金鑰，缺少時警告" {
    template
    cat > "$T/template" <<'MD'
其他 `host-d.example.org`

| 主機 | 備註 | 完整名稱 |
|---|---|---|
| host-a | `host-b.example.org` | `Host-A.Example.Org` |
| host-b | | `host-b.example.org` |
| host-c | | `host-c.example.org` |
| host-a | | host-d.example.org |
MD
    cat > "$T/known_hosts" <<'KEYS'
host-a.example.org ssh-rsa AAAA
host-b.example.org ssh-ed25519 BBBB
host-a.example.org ssh-ed25519 CCCC
host-d.example.org ssh-rsa DDDD
KEYS
    run build
    [ "$status" -eq 0 ]
    grep -F 'host-c.example.org' "$T/err"
    diff <(grep '^host-a' "$T/known_hosts") "$T/out/team-1/known_hosts"
    diff <(grep '^host-b' "$T/known_hosts") "$T/out/b/known_hosts"
}

@test "publish 缺 known_hosts 或為符號連結時拒絕連線" {
    nas
    rm "$T/out/b/known_hosts"
    run publish --gid-host host-gid
    [ "$status" -eq 1 ]
    ln -s ../team-1/known_hosts "$T/out/b/known_hosts"
    run publish --gid-host host-gid
    [ "$status" -eq 1 ]
    [ ! -e "$T/ssh" ]
}

many_ssh() {
    { printf '#!/bin/bash\n'
      cat <<'SH'
while [[ $1 == -* ]]; do case $1 in -o|-l) shift 2 ;; *) shift ;; esac; done
dest=$1; shift
echo "$dest" >> "$T/dests"
env >> "$T/env"
[[ $dest != dest-down ]] || exit 255
meet=$dest
if [[ -d $T/meet ]]; then
    : > "$T/meet/$meet"
    for _ in $(seq 100); do [[ $(find "$T/meet" -type f | wc -l) -ge 2 ]] && { : > "$T/overlap"; break; }; sleep 0.1; done
fi
if [[ $* == *sudo* ]]; then
    IFS= read -r p
    cat > /dev/null
    echo "$dest" >> "$T/tried"
    if [[ $p != good ]]; then echo MH-ASKED >&2; exit 1; fi
    if [[ $* == *MH-ASKED* ]]; then echo MH-ASKED >&2; exit 0; fi
fi
if [[ $* == *ssh_host_* ]]; then echo 'ssh-ed25519 QUJD'; exit 0; fi
[[ $dest != dest-1 ]] || sleep 0.5
printf '# ssh-guide\nldap_default_authtok = secret-bind\nsimple_allow_groups = grp-%s\n' "${dest#dest-}"
SH
    } > "$T/bin/ssh"
    chmod +x "$T/bin/ssh"
    export XDG_STATE_HOME="$T/state"
    printf 'host-1 dest-1\nhost-x dest-down\nhost-2 dest-2\n' > "$T/hosts"
}

@test "collect 多台同時收集，輸出照清單順序，一台連不上其他照做，列出重跑指令" {
    many_ssh; mkdir "$T/meet"
    run collect --jobs 3
    cat "$T/err"
    [ "$status" -eq 3 ]
    [ "$output" = $'host-1\tgrp-1\nhost-2\tgrp-2' ]
    [ -e "$T/overlap" ]
    grep -Fq '略過 host-x:連線失敗' "$T/err"
    list=$(grep -A1 只重跑這些主機 "$T/err" | tail -1 | awk '{print $NF}')
    [ "$(cat "$list")" = 'host-x dest-down' ]
    grep -q '^成功 2 台，失敗 1 台，未執行 0 台' "$T/err"
    grep -q '^host-x .*連不上' "$T/err"
    ! grep -rq secret-bind "$T/state" || false
}

@test "hostkeys 多台輸出照清單順序" {
    many_ssh
    printf 'host-1 dest-1\nhost-2 dest-2\n' > "$T/hosts"
    run guide hostkeys --hosts "$T/hosts" --domain example.org
    [ "$status" -eq 0 ]
    [ "$(grep -v '開始\|完成\|成功' <<< "$output")" = $'host-1.example.org ssh-ed25519 QUJD\nhost-2.example.org ssh-ed25519 QUJD' ]
}

@test "collect 多台密碼錯誤只試一台，結束碼 3" {
    many_ssh
    echo bad > "$T/password"
    run collect --password-file "$T/password"
    cat "$T/err"
    [ "$status" -eq 3 ]
    [ -z "$output" ]
    [ "$(cat "$T/tried")" = dest-1 ]
    grep -Fq '略過 host-2:前面有主機密碼錯誤' "$T/err"
    grep -q '^成功 0 台，失敗 1 台，未執行 2 台' "$T/err"
    echo good > "$T/password"
    export password=x mh_password=x
    run collect --password-file "$T/password"
    [ "$output" = $'host-1\tgrp-1\nhost-2\tgrp-2' ]
    ! grep -Eq '^(mh_)?password=good' "$T/env" || false
}

@test "collect 多台全部成功也列總數，單台不列" {
    many_ssh
    printf 'host-1 dest-1\nhost-2 dest-2\n' > "$T/hosts"
    run collect
    [ "$status" -eq 0 ]
    grep -q '^成功 2 台，失敗 0 台，未執行 0 台' "$T/err"
    printf 'host-1 dest-1\n' > "$T/hosts"
    run collect
    [ "$output" = $'host-1\tgrp-1' ]
    ! grep -q '台，失敗' "$T/err" || false
}

@test "collect 多台的重跑清單固定兩欄，能直接拿去用" {
    many_ssh
    printf 'host-1 dest-1\ndest-down dest-down\n' > "$T/hosts"
    run collect
    list=$(grep -A1 只重跑這些主機 "$T/err" | tail -1 | awk '{print $NF}')
    [ "$(cat "$list")" = 'dest-down dest-down' ]
}

@test "collect 拒絕重複的主機與不合法的 --jobs" {
    many_ssh
    printf 'host-1 dest-1\nhost-1 dest-2\n' > "$T/hosts"
    run collect
    [ "$status" -ne 0 ]
    [ ! -e "$T/dests" ]
    printf 'host-1 dest-1\nhost-2 dest-2\n' > "$T/hosts"
    run collect --jobs 0
    [ "$status" -ne 0 ]
    [ ! -e "$T/dests" ]
}
