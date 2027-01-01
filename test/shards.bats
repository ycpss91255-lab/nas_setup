#!/usr/bin/env bats

setup() {
    TMP="$(mktemp -d)"
    bash /repo/test/run.sh --list > "$TMP/files"
}

teardown() { rm -rf "$TMP"; }

plan() {
    python3 -I /repo/test/shards.py plan "$@" > "$TMP/matrix"
}

check() {
    run python3 -I /repo/test/shards.py check "$1" "$2"
    echo "$output"
}

edit() {
    python3 -I - "$TMP/matrix" "$1" <<'PY'
import json, sys
path, code = sys.argv[1:]
m = json.load(open(path))
exec(code)
json.dump(m, open(path, "w"))
PY
}

@test "run.sh --list 列出所有測試檔，和實際執行的相同" {
    mkdir "$TMP/bin"
    printf '#!/bin/bash\nprintf "%%s\\n" "$@" >> "%s/args"\n' "$TMP" > "$TMP/bin/docker"
    chmod +x "$TMP/bin/docker"
    PATH="$TMP/bin:$PATH" bash /repo/test/run.sh
    grep '\.bats$' "$TMP/args" > "$TMP/ran"
    [ -s "$TMP/files" ]
    diff "$TMP/files" "$TMP/ran"
}

@test "拆份:每個版本的每個測試檔剛好各跑一次，兩種主機都一樣" {
    local host
    for host in cluster github; do
        plan "$host" '["26.04","24.04","22.04"]'
        check "$TMP/matrix" '["26.04","24.04","22.04"]'
        [ "$status" -eq 0 ]
        for v in 26.04 24.04 22.04; do
            python3 -I -c 'import json,sys
for e in json.load(open(sys.argv[1]))["include"]:
    if e["ubuntu"] == sys.argv[2]: print("\n".join(e["files"].split()))' "$TMP/matrix" "$v" | sort > "$TMP/got"
            sort "$TMP/files" | diff - "$TMP/got"
        done
    done
}

@test "拆份檢查:漏掉一個測試檔時失敗並指出檔名" {
    plan cluster '["26.04"]'
    edit 'f = m["include"][0]["files"].split(); m["include"][0]["files"] = " ".join(f[1:]); open(path + ".name", "w").write(f[0])'
    check "$TMP/matrix" '["26.04"]'
    [ "$status" -ne 0 ]
    [[ "$output" == *"::error::"*"$(cat "$TMP/matrix.name")"* ]]
}

@test "拆份檢查:同一個測試檔跑兩次時失敗並指出檔名" {
    plan cluster '["26.04"]'
    edit 'f = m["include"][0]["files"].split()[0]; m["include"][1]["files"] += " " + f; open(path + ".name", "w").write(f)'
    check "$TMP/matrix" '["26.04"]'
    [ "$status" -ne 0 ]
    [[ "$output" == *"::error::"*"$(cat "$TMP/matrix.name")"* ]]
}

@test "拆份檢查:少一份、少一個版本、完全沒有內容時都失敗" {
    plan cluster '["26.04"]'
    edit 'del m["include"][0]'
    check "$TMP/matrix" '["26.04"]'
    [ "$status" -ne 0 ]
    plan cluster '["26.04","24.04"]'
    edit 'm["include"] = m["include"][:-1]'
    check "$TMP/matrix" '["26.04","24.04"]'
    [ "$status" -ne 0 ]
    plan cluster '["26.04"]'
    check "$TMP/matrix" '["26.04","24.04"]'
    [ "$status" -ne 0 ]
    echo '{"include":[]}' > "$TMP/matrix"
    check "$TMP/matrix" '["26.04"]'
    [ "$status" -ne 0 ]
}

@test "拆份檢查:有一份沒有測試檔時失敗，不能變成跑全部" {
    plan cluster '["26.04"]'
    edit 'm["include"].append(dict(m["include"][0], shard="empty", files=""))'
    check "$TMP/matrix" '["26.04"]'
    [ "$status" -ne 0 ]
    [[ "$output" == *"::error::"*"empty"* ]]
}

@test "拆份:GitHub 主機的每一份都不用容器" {
    plan github '["26.04"]'
    run grep -c x86-cpu "$TMP/matrix"
    [ "$output" = 0 ]
    edit 'assert all(e["runner"] == "ubuntu-latest" and e["image"] == "" for e in m["include"])'
}

@test "拆份:主機種類不認得時失敗" {
    run python3 -I /repo/test/shards.py plan other '["26.04"]'
    [ "$status" -ne 0 ]
}

@test "拆份:要用大 uid 的測試檔只在 GitHub 主機跑，其他的都在自己的主機" {
    plan cluster '["26.04","24.04"]'
    [ -s /repo/test/github-only.txt ]
    python3 -I - "$TMP/matrix" <<'PY'
import json, sys
only = set(open("/repo/test/github-only.txt").read().split())
for version in ("26.04", "24.04"):
    shards = [e for e in json.load(open(sys.argv[1]))["include"] if e["ubuntu"] == version]
    github = [e for e in shards if e["runner"] == "ubuntu-latest"]
    assert len(github) == 1 and github[0]["image"] == ""
    assert set(github[0]["files"].split()) == only
    assert all(e["image"] for e in shards if e not in github)
    assert len({e["shard"] for e in shards}) == len(shards)
PY
}

@test "拆份:github-only.txt 裡不存在的測試檔會讓檢查失敗" {
    cp -r /repo/test "$TMP/test"
    echo ./no/such.bats >> "$TMP/test/github-only.txt"
    run python3 -I "$TMP/test/shards.py" plan cluster '["26.04"]'
    [ "$status" -ne 0 ]
    [[ "$output" == *"./no/such.bats"* ]]
}

@test "拆份檢查:檔名會被 shell 展開或切開時失敗並指出檔名" {
    local name
    for name in 'a[1].bats' 'a b.bats' 'a$x.bats'; do
        rm -rf "$TMP/repo"
        mkdir -p "$TMP/repo/x"
        cp -r /repo/test "$TMP/repo/test"
        : > "$TMP/repo/test/github-only.txt"
        : > "$TMP/repo/x/$name"
        python3 -I "$TMP/repo/test/shards.py" plan cluster '["26.04"]' > "$TMP/matrix"
        run python3 -I "$TMP/repo/test/shards.py" check "$TMP/matrix" '["26.04"]'
        echo "$output"
        [ "$status" -ne 0 ]
        [[ "$output" == *"::error::檔名"*"./x/${name%% *}"* ]]
    done
}

@test "拆份:每一份裡的測試檔順序和完整執行時相同" {
    local host
    for host in cluster github; do
        plan "$host" '["26.04"]'
        python3 -I - "$TMP/matrix" "$TMP/files" <<'PY'
import json, sys
order = open(sys.argv[2]).read().split()
for e in json.load(open(sys.argv[1]))["include"]:
    files = e["files"].split()
    assert files == sorted(files, key=order.index), (e["shard"], files)
PY
    done
}
