#!/usr/bin/env bats

extract_run() {
    awk -v marker="$1" '
        $0 == marker { found = 1 }
        found && /^        run: \|$/ { body = 1; next }
        body && NF && !/^          / { exit }
        body { print substr($0, 11) }
    ' "$workflow"
}

setup() {
    cd "$(mktemp -d)"
    workflow=/repo/.github/workflows/ci.yml
    extract_run '      - id: diff' > diff.sh
    awk '$1 == "flag" { print $2, $3 }' diff.sh > flags
    [ -s flags ]
    while read -r name entry; do
        mkdir -p "$(dirname "$entry")"
        touch "$entry"
    done < flags
    cat > git <<'EOF'
#!/bin/bash
case "$1" in
    rev-parse) echo base ;;
    diff) echo "$CHANGED" ;;
    *) exit 1 ;;
esac
EOF
    chmod +x git
}

run_diff() {
    run env PATH="$PWD:$PATH" EVENT=pull_request CHANGED="$1" GITHUB_OUTPUT="$PWD/results" bash diff.sh
}

@test "只改 radius/client 時啟用三個 radius 測試，略過 dns" {
    run_diff radius/client/x
    [ "$status" -eq 0 ]
    grep -Fx radius=true results
    grep -Fx radius-macos=true results
    grep -Fx radius-windows=true results
    grep -Fx dns=false results
}

@test "改 .github 時啟用所有測試" {
    run_diff .github/workflows/ci.yml
    [ "$status" -eq 0 ]
    while read -r name entry; do
        grep -Fx "$name=true" results
    done < flags
}

@test "缺少任一入口測試檔時失敗並指出檔名" {
    while read -r name entry; do
        rm "$entry"
        run_diff unrelated
        [ "$status" -ne 0 ]
        [[ "$output" == *"::error::入口測試檔不存在:$name $entry"* ]]
        touch "$entry"
    done < flags
}

@test "所有入口測試檔都存在於 repo" {
    while read -r name entry; do
        [ -f "/repo/$entry" ]
    done < flags
}

@test "ci-rollup 依賴所有其他 job" {
    awk '/^jobs:$/ { jobs = 1; next }
         jobs && /^[^ ]/ { exit }
         jobs && /^  [[:alnum:]_-]+:$/ && $1 != "ci-rollup:" { sub(/:$/, ""); print $1 }
    ' "$workflow" > jobs
    grep -Fx changes jobs
    awk '/^  ci-rollup:$/ { rollup = 1; next }
         rollup && /^  [^ ]/ { exit }
         rollup && /^    needs:/ { sub(/^    needs: \[/, ""); sub(/\]$/, ""); print }
    ' "$workflow" | tr -s ', ' '\n' > needs
    while read -r job; do
        grep -Fx "$job" needs
    done < jobs
}

@test "syslog-watch 由獨立工作執行" {
    run_diff syslog-watch/syslog_watch.py
    [ "$status" -eq 0 ]
    grep -Fx syslog-watch=true results
    grep -F 'syslog-watch: ${{ steps.diff.outputs.syslog-watch }}' "$workflow"
    grep -F 'run: bash syslog-watch/test/run.sh' "$workflow"
    grep -F -- '-path ./syslog-watch ' /repo/test/run.sh
}
