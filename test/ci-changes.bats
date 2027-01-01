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
    cp /repo/test/ci-changed.sh diff.sh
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
    diff) echo "$3" > base-used; echo "$CHANGED" ;;
    *) exit 1 ;;
esac
EOF
    chmod +x git
}

run_diff() {
    run env PATH="$PWD:$PATH" EVENT="${event:-pull_request}" GROUP_BASE=base-of-group CHANGED="$1" GITHUB_OUTPUT="$PWD/results" bash diff.sh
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

@test "只改判斷腳本時啟用所有測試" {
    run_diff test/ci-changed.sh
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

job() {
    awk -v name="  $1:" '$0 == name { found = 1; print; next } found && /^  [a-z]/ { exit } found' "$workflow"
}

@test "每個判斷結果都有工作在用，用到的也都有定義" {
    awk '{ print $1 }' flags | sort > defined
    grep -oE '(steps\.diff|needs\.changes)\.outputs\.[a-z-]+' "$workflow" | sed 's/.*\.//' | sort -u > used
    diff defined used
}

@test "只有 macOS、Windows 的測試要等 changes,其他工作直接開始" {
    for name in $(awk '/^jobs:/ { jobs = 1; next } jobs && /^  [a-z-]+:$/ { gsub(/[ :]/, ""); print }' "$workflow"); do
        case "$name" in
            radius-macos|radius-windows) job "$name" | grep -qx '    needs: changes' ;;
            ci-rollup) ;;
            *) [ "$(job "$name" | grep -c '^    needs:')" -eq 0 ] ;;
        esac
    done
}

@test "每個測試都配對到自己的判斷結果，空值時照跑，services 前一項失敗後面仍跑" {
    for name in changes onboard monitor services; do
        job "$name" | awk -v job="$name" '
            /^      - / { cond = "-" }
            /^      - if: / { cond = $0; sub(/^      - if: /, "", cond) }
            /^        run: bash / || /^      - run: bash / { sub(/.*run: bash /, ""); print job "|" $1 "|" cond }
        '
    done | grep -v '|test/ci-changed.sh|-$' > actual
    cat > expected <<'EOF'
changes|radius/client/build-kit.sh|steps.diff.outputs.radius-windows != 'false'
onboard|onboard/test/run.sh|steps.diff.outputs.onboard != 'false'
onboard|onboard/test/fleet-run.sh|steps.diff.outputs.onboard != 'false'
onboard|onboard/test/run.sh|steps.diff.outputs.onboard != 'false' && matrix.ubuntu == '24.04'
monitor|monitor/test/zabbix-alert.sh|steps.diff.outputs.monitor != 'false'
services|radius/test/run.sh|${{ !cancelled() && steps.diff.outputs.radius != 'false' }}
services|log-forwarder/test/run.sh|${{ !cancelled() && steps.diff.outputs.log-forwarder != 'false' }}
services|log-forwarder/test/parallel-test.sh|${{ !cancelled() && steps.diff.outputs.log-forwarder != 'false' }}
services|log-forwarder/test/deploy-test.sh|${{ !cancelled() && steps.diff.outputs.log-forwarder != 'false' }}
services|dns/test/run.sh|${{ !cancelled() && steps.diff.outputs.dns != 'false' }}
services|jump/test/run.sh|${{ !cancelled() && steps.diff.outputs.jump != 'false' }}
services|gateway/test/run.sh|${{ !cancelled() && steps.diff.outputs.gateway != 'false' }}
services|tools/test/run.sh|${{ !cancelled() && steps.diff.outputs.tools != 'false' }}
services|welcome-mail/test/run.sh|${{ !cancelled() && steps.diff.outputs.welcome-mail != 'false' }}
services|syslog-watch/test/run.sh|${{ !cancelled() && steps.diff.outputs.syslog-watch != 'false' }}
services|login-watch/test/run.sh|${{ !cancelled() && steps.diff.outputs.login-watch != 'false' }}
EOF
    diff expected actual
    job radius-macos | grep -qx "    if: needs.changes.outputs.radius-macos != 'false'"
    job radius-windows | grep -qx "    if: needs.changes.outputs.radius-windows != 'false'"
}

@test "合併隊伍用整組的起點比較，PR 用目標分支比較" {
    event=merge_group run_diff radius/client/x
    [ "$(cat base-used)" = base-of-group ]
    event=pull_request run_diff radius/client/x
    [ "$(cat base-used)" = base ]
}

rollup() {
    run env RESULTS="$1" bash rollup.sh
}

@test "ci-rollup 只接受 macOS、Windows 略過，其他沒成功就失敗" {
    extract_run '  ci-rollup:' > rollup.sh
    rollup '{"harness":{"result":"success"},"radius-macos":{"result":"skipped"},"radius-windows":{"result":"skipped"}}'
    [ "$status" -eq 0 ]
    for bad in '"harness":{"result":"skipped"}' '"onboard":{"result":"failure"}' '"services":{"result":"cancelled"}' '"radius-windows":{"result":"failure"}'; do
        rollup "{\"monitor\":{\"result\":\"success\"},$bad}"
        [ "$status" -ne 0 ]
        [[ "$output" == *"::error::"* ]]
    done
}

@test "syslog-watch、login-watch 由 services 執行，不進 harness" {
    for name in syslog-watch login-watch; do
        [ -d "/repo/$name" ] || continue
        grep -F -- "-path ./$name " /repo/test/run.sh
    done
}
