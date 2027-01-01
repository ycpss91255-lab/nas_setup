#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"
    export T HOME="$T/home" PATH="$T/bin:$PATH" GIT_CONFIG_NOSYSTEM=1
    mkdir -p "$T/bin" "$T/home" "$T/log" "$T/work" "$T/src/dns" "$T/src/network" "$T/src/access"
    git config --global user.name tester
    git config --global user.email tester
    git config --global init.defaultBranch main
    cat > "$T/src/dns/lab.hosts" <<'EOF'
192.0.2.1      gate-01.lab.example  jump.lab.example  ip.lab.gate-01
192.0.2.21     node-01.lab.example  ip.lab.node-01
192.0.2.45     box-01.lab.example  ip.lab.box-01
EOF
    cat > "$T/src/network/README.md" <<'EOF'
# 網路

| 步驟 | 狀態 |
|---|---|
| box-01 | 完成 |

## IP 與名稱

| 名稱(`.lab.example`) | 設備 | MAC | IP | 給 IP 的方式 | 盤點 |
|---|---|---|---|---|---|
| gate-01、jump | 跳板 | 02:00:00:00:00:01 | 192.0.2.1 | 固定 | 已確認 |
| node-01 | nuc | 02:00:00:00:01:01 | 192.0.2.21 | NAS 保留 | 已確認 |
| box-01 | server | 02:00:00:00:01:45 | 192.0.2.45 | NAS 保留 | 已確認 |

說明文字
EOF
    printf '\xef\xbb\xbf主機,允許登入,sudo,備註\r\nnode-01,"管理者, 一般使用者",管理者,\r\nbox-01,管理者,管理者,node-01 的備機\r\n' > "$T/src/access/hosts.csv"
    git -C "$T/src" init -q
    git -C "$T/src" add -A
    git -C "$T/src" commit -qm init
    git clone -q --bare "$T/src" "$T/origin.git"
    git clone -q "$T/origin.git" "$T/repo"
    cp "$T/src/dns/lab.hosts" "$T/live.hosts"
    cat > "$T/conf" <<EOF
NAS_SSH=nas-test
DNS_HOSTS=$T/live.hosts
DOMAIN=lab.example
HOSTS_PREFIX=ip.lab
POOLS=node-*=20-29 *=45-139
INVENTORY_REPO=$T/repo
EOF
    : > "$T/prs"
    cat > "$T/bin/gh" <<'EOF'
#!/bin/bash
echo "gh $*" >> "$T/log/calls"
case "$1 $2" in
    "pr list") [ ! -e "$T/gh-down" ] || exit 1; if [ "$5" = --head ]; then awk -F'\t' -v b="$6" '$1==b {print $2}' "$T/prs"; else cat "$T/prs"; fi ;;
    "pr create")
        [ ! -e "$T/gh-create-drop" ] || touch "$T/gh-down"
        [ ! -e "$T/gh-create-fail" ] || exit 1
        while [ $# -gt 0 ]; do case "$1" in --head) b="$2" ;; --body-file) cp "$2" "$T/body" ;; esac; shift; done
        n=$(( $(wc -l < "$T/prs") + 1 ))
        printf '%s\thttps://example.test/pull/%s\n' "$b" "$n" >> "$T/prs"
        [ ! -e "$T/gh-create-late" ] || exit 124
        echo "https://example.test/pull/$n" ;;
    *) exit 9 ;;
esac
EOF
    cat > "$T/bin/ssh" <<'EOF'
#!/bin/bash
echo "ssh $*" >> "$T/log/calls"
[ ! -e "$T/ssh-down" ] || exit 255
exec bash -c "${!#}"
EOF
    chmod +x "$T/bin/"*
    before="$(state)"
}

teardown() { [ -z "${T:-}" ] || rm -rf "$T"; }

state() { echo "$(git -C "$T/repo" rev-parse HEAD) $(git -C "$T/repo" branch --list) $(git -C "$T/origin.git" rev-parse main)"; }
inv() { bash /repo/network/inventory-pr.sh "$@" --config "$T/conf"; }
branches() { git -C "$T/origin.git" for-each-ref --format='%(refname:short)' refs/heads/inventory; }
show() { git -C "$T/origin.git" show "$(branches | tail -n 1):$1"; }
changed() { git -C "$T/origin.git" diff --shortstat main "$(branches)"; }
untouched() {
    [ "$before" = "$(state)" ]
    [ "$(git -C "$T/repo" worktree list | wc -l)" -eq 1 ]
}
merge_pr() {
    git -C "$T/origin.git" update-ref refs/heads/main "$(git -C "$T/origin.git" rev-parse "$(branches | tail -n 1)")"
    : > "$T/prs"
}
new=(node-05 02:00:00:00:00:05 192.0.2.25)
dns_line="192.0.2.25     node-05.lab.example  ip.lab.node-05"
row="| node-05 | 待補 | 02:00:00:00:00:05 | 192.0.2.25 | NAS 保留 |"

@test "inventory-pr:新增主機時開一個 PR 補上 DNS 清單和設備表，不動主分支和工作目錄" {
    run inv add "${new[@]}"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *https://example.test/pull/1* ]]
    [ "$(branches | wc -l)" -eq 1 ]
    [ "$(show dns/lab.hosts | sed -n 3p)" = "$dns_line" ]
    [[ "$(show network/README.md | sed -n 13p)" == "$row"*加入* ]]
    [ "$(changed)" = " 2 files changed, 2 insertions(+)" ]
    grep -q '登入權限表' "$T/body"
    untouched
    [ -z "$(git -C "$T/repo" status --porcelain)" ]
}

@test "inventory-pr:一次多台只開一個 PR，已經在正本的不重複" {
    run inv add "${new[@]}" node-01 02:00:00:00:01:01 192.0.2.21 zz-09 02:00:00:00:00:99 192.0.2.99
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$T/prs")" -eq 1 ]
    [ "$(changed)" = " 2 files changed, 4 insertions(+)" ]
    [[ "$(show dns/lab.hosts | tail -n 1)" == 192.0.2.99* ]]
}

@test "inventory-pr:重跑時 PR 還開著或已合併都不再開新的" {
    inv add "${new[@]}"
    run inv add "${new[@]}"
    [ "$status" -eq 0 ]
    [[ "$output" == *https://example.test/pull/1* ]]
    [ "$(wc -l < "$T/prs")" -eq 1 ]
    merge_pr
    run inv add "${new[@]}"
    [ "$status" -eq 0 ]
    [[ "$output" == *不用改* ]]
    [ "$(branches | wc -l)" -eq 1 ]
}

@test "inventory-pr:改名時更新三個檔案，其他欄位不變" {
    run inv rename box-01 server-07
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(show dns/lab.hosts | tail -n 1)" = "192.0.2.45     server-07.lab.example  ip.lab.server-07" ]
    show network/README.md | grep -Fxq '| server-07 | server | 02:00:00:00:01:45 | 192.0.2.45 | NAS 保留 | 已確認 |'
    show network/README.md | grep -Fxq '| box-01 | 完成 |'
    show access/hosts.csv | grep -q $'^server-07,管理者,管理者,node-01 的備機\r$'
    [ "$(changed)" = " 3 files changed, 3 insertions(+), 3 deletions(-)" ]
    untouched
}

@test "inventory-pr:改名保留同一行的其他名稱" {
    run inv rename gate-01 gate-02
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(show dns/lab.hosts | head -n 1)" = "192.0.2.1      gate-02.lab.example  jump.lab.example  ip.lab.gate-02" ]
    show network/README.md | grep -q '^| gate-02、jump | 跳板 |'
}

@test "inventory-pr:移除主機時三個檔案各少一行，名稱相近的不受影響" {
    run inv remove node-01
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(changed)" = " 3 files changed, 3 deletions(-)" ]
    [[ "$(show dns/lab.hosts)" != *node-01* ]]
    show access/hosts.csv | grep -q '^box-01,.*node-01 的備機'
    merge_pr
    run inv remove node-01
    [ "$status" -eq 0 ]
    [[ "$output" == *不用改* ]]
}

@test "inventory-pr:私有 repo 有未提交的改動時不動它，列出缺的行" {
    echo draft >> "$T/repo/network/README.md"
    sum="$(sha256sum "$T/repo/network/README.md")"
    run inv add "${new[@]}"
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$output" == *"$dns_line"* && "$output" == *"$row"* ]]
    [ "$sum" = "$(sha256sum "$T/repo/network/README.md")" ]
    untouched
    [ -z "$(branches)" ]
}

@test "inventory-pr:沒設定私有 repo 位置時列出缺的行" {
    sed -i '/^INVENTORY_REPO=/d' "$T/conf"
    run inv add "${new[@]}"
    [ "$status" -eq 3 ]
    [[ "$output" == *INVENTORY_REPO* && "$output" == *"$dns_line"* && "$output" == *"$row"* ]]
    run inv remove node-01
    [ "$status" -eq 3 ]
    [[ "$output" == *node-01* ]]
    run inv rename node-01 node-03
    [ "$status" -eq 3 ]
    [[ "$output" == *node-01*node-03* ]]
    [ ! -e "$T/log/calls" ]
}

@test "inventory-pr:正本的內容和要寫的不同、IP 已給別台或新名稱已存在時停下" {
    for a in "add node-01 02:00:00:00:01:01 192.0.2.29" "add node-01 02:00:00:00:01:09 192.0.2.21" \
             "add node-05 02:00:00:00:00:05 192.0.2.45" "rename node-01 box-01" "remove gate-01"; do
        run inv $a
        echo "$a: $output"
        [ "$status" -eq 3 ]
        [[ "$output" == *手動* ]]
    done
    [ -z "$(branches)" ]
    untouched
}

@test "inventory-pr:查不到 PR 清單、開 PR 失敗或讀不到遠端時列出缺的行，不留下分支" {
    touch "$T/gh-down"
    run inv add "${new[@]}"
    [ "$status" -eq 3 ]
    rm "$T/gh-down"; touch "$T/gh-create-fail"
    run inv add "${new[@]}"
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$output" == *"$row"* ]]
    [ -z "$(branches)" ]
    untouched
    git -C "$T/repo" remote set-url origin "$T/missing.git"
    run inv add "${new[@]}"
    [ "$status" -eq 3 ]
    [[ "$output" == *"$row"* ]]
}

@test "inventory-pr:開著的舊 PR 沒有這次的移除或改名時照樣開新的" {
    inv add "${new[@]}"
    git -C "$T/src" pull -q "$T/origin.git" main
    printf '192.0.2.99     zz-09.lab.example  ip.lab.zz-09\n' >> "$T/src/dns/lab.hosts"
    git -C "$T/src" commit -qam more
    git -C "$T/src" push -q "$T/origin.git" HEAD:main
    run inv remove zz-09
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$T/prs")" -eq 2 ]
    run inv remove zz-09
    [ "$status" -eq 0 ]
    [[ "$output" == *https://example.test/pull/2* ]]
    [ "$(wc -l < "$T/prs")" -eq 2 ]
}

@test "inventory-pr:開著的改名 PR 不會被當成已經移除" {
    inv rename box-01 server-07
    run inv remove box-01
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$T/prs")" -eq 2 ]
}

@test "inventory-pr:一次多台時其中一台有相反的 PR 也停下" {
    inv remove node-01
    run inv add node-01 02:00:00:00:01:01 192.0.2.21 "${new[@]}"
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$output" == *https://example.test/pull/1* ]]
    [ "$(wc -l < "$T/prs")" -eq 1 ]
}

@test "inventory-pr:已有新增的 PR 時，仍檢查清單後面相反的 PR" {
    inv remove node-01
    inv add "${new[@]}"
    tac "$T/prs" > "$T/prs.new"
    mv "$T/prs.new" "$T/prs"
    run inv add node-01 02:00:00:00:01:01 192.0.2.21 "${new[@]}"
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$output" == *相反*https://example.test/pull/1* ]]
}

@test "inventory-pr:改名只換設備名稱，括號裡的說明不動" {
    sed -i 's/^| box-01 | server/| box-09（原名 box-01）、box-01 | server/' "$T/src/network/README.md"
    git -C "$T/src" commit -qam note
    git -C "$T/src" push -q "$T/origin.git" HEAD:main
    run inv rename box-01 server-07
    [ "$status" -eq 0 ]
    show network/README.md | grep -q '^| box-09（原名 box-01）、server-07 | server'
}

@test "inventory-pr:開 PR 沒有回應時先查有沒有開成，不刪掉 PR 的分支" {
    touch "$T/gh-create-late"
    run inv add "${new[@]}"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *https://example.test/pull/1* ]]
    [ -n "$(branches)" ]
    : > "$T/prs"
    touch "$T/gh-create-drop"
    run inv remove node-01
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$output" == *保留遠端分支* ]]
    [ "$(branches | grep -c .)" -eq 2 ]
}

@test "inventory-pr:開著的移除 PR 不會被當成已經改名" {
    inv remove box-01
    run inv rename box-01 server-07
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$T/prs")" -eq 2 ]
}

@test "inventory-pr:同一行有其他名稱時，手動說明只叫人刪那個名稱" {
    sed -i 's/ip.lab.box-01/& other-01.lab.example/' "$T/src/dns/lab.hosts"
    git -C "$T/src" commit -qam shared
    git -C "$T/src" push -q "$T/origin.git" HEAD:main
    run inv remove box-01
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$output" == *只刪*box-01*保留* ]]
    [[ "$output" != *"刪掉 box-01 那一行"* ]]
}

@test "inventory-pr:一次多台時其中一台衝突，仍列出要補的行" {
    run inv add "${new[@]}" node-01 02:00:00:00:01:01 192.0.2.29
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$output" == *"$dns_line"* && "$output" == *"$row"* && "$output" == *手動* ]]
}

@test "inventory-pr:正本是符號連結時不跟著寫到別處" {
    cp "$T/src/access/hosts.csv" "$T/outside.csv"
    ln -sf "$T/outside.csv" "$T/src/access/hosts.csv"
    git -C "$T/src" commit -qam link
    git -C "$T/src" push -q "$T/origin.git" HEAD:main
    sum="$(sha256sum "$T/outside.csv")"
    run inv add "${new[@]}"
    [ "$status" -eq 3 ]
    [ "$sum" = "$(sha256sum "$T/outside.csv")" ]
    [ -z "$(branches)" ]
}

@test "inventory-pr:相對路徑也會清掉暫時的 worktree，改名不動註解" {
    sed -i 's#^INVENTORY_REPO=.*#INVENTORY_REPO=repo#' "$T/conf"
    sed -i '/box-01/s/$/ # 原本是 box-01.lab.example 的位址/' "$T/src/dns/lab.hosts"
    git -C "$T/src" commit -qam note
    git -C "$T/src" push -q "$T/origin.git" HEAD:main
    cd "$T"
    run inv rename box-01 server-07
    [ "$status" -eq 0 ]
    show dns/lab.hosts | grep -q 'ip.lab.server-07 # 原本是 box-01.lab.example 的位址$'
    [ "$(git -C "$T/repo" worktree list | wc -l)" -eq 1 ]
}

@test "inventory-pr:開著的 PR 和這次相反時停下並指出那個 PR" {
    inv remove node-01
    run inv add node-01 02:00:00:00:01:01 192.0.2.21
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$output" == *https://example.test/pull/1* ]]
    : > "$T/prs"
    inv add "${new[@]}"
    run inv remove node-05
    echo "$output"
    [ "$status" -eq 3 ]
    [[ "$output" == *https://example.test/pull/1* ]]
    [ "$(wc -l < "$T/prs")" -eq 1 ]
}

@test "inventory-pr:改名找不到舊名稱時停下" {
    run inv rename node-77 node-78
    [ "$status" -eq 3 ]
    [[ "$output" == *找不到*node-77* ]]
}

@test "inventory-pr:遠端指令有時限，不等人輸入" {
    printf '#!/bin/bash\necho "timeout $*" >> "$T/log/calls"\nshift\nexec "$@"\n' > "$T/bin/timeout"; chmod +x "$T/bin/timeout"
    run inv add "${new[@]}"
    [ "$status" -eq 0 ]
    for c in 'git .*fetch' 'git .*push' 'gh pr list' 'gh pr create'; do grep -Eq "^timeout [0-9]+ $c" "$T/log/calls"; done
    grep -q 'GIT_TERMINAL_PROMPT=0' /repo/network/inventory-pr.sh
}

@test "inventory-pr:check 比對 NAS 使用中的 DNS 和正本，忽略順序、空白和註解" {
    { echo '# note'; sort -r "$T/live.hosts" | sed 's/  */ /g'; } > "$T/x"; mv "$T/x" "$T/live.hosts"
    run inv check
    echo "$output"
    [ "$status" -eq 0 ]
    sed -i 's/^192.0.2.21 .*/192.0.2.21 ip.lab.node-01 node-01.lab.example/' "$T/live.hosts"
    run inv check
    [ "$status" -eq 1 ]
    echo '192.0.2.25 node-05.lab.example ip.lab.node-05' >> "$T/live.hosts"
    sed -i '/box-01/d' "$T/live.hosts"
    run inv check
    echo "$output"
    [ "$status" -eq 1 ]
    grep -q '只有 NAS 有.*192.0.2.25 .*node-05' <<< "$output"
    grep -q '只有正本有.*192.0.2.45 .*box-01' <<< "$output"
    touch "$T/ssh-down"
    run inv check
    [ "$status" -eq 3 ]
    [ -z "$(branches)" ]
}

@test "inventory-pr:參數不對時不做事" {
    for a in "" "add node-05" "add node-05 bad 192.0.2.25" "add Node 02:00:00:00:00:05 192.0.2.25" \
             "add node-05 02:00:00:00:00:05 192.0.2.999" "rename node-01" "remove" "other x"; do
        run inv $a
        echo "$a: $output"
        [ "$status" -ne 0 ]
        [ "$status" -ne 127 ]
    done
    [ ! -e "$T/log/calls" ]
}
