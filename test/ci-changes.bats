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

@test "ci-rollup 依賴 probe 以外的所有 job" {
    awk '/^jobs:$/ { jobs = 1; next }
         jobs && /^[^ ]/ { exit }
         jobs && /^  [[:alnum:]_-]+:$/ && $1 != "ci-rollup:" && $1 != "probe:" { sub(/:$/, ""); print $1 }
    ' "$workflow" > jobs
    grep -Fx changes jobs
    awk '/^  ci-rollup:$/ { rollup = 1; next }
         rollup && /^  [^ ]/ { exit }
         rollup && /^    needs:/ { sub(/^    needs: \[/, ""); sub(/\]$/, ""); print }
    ' "$workflow" | tr -s ', ' '\n' > needs
    while read -r job; do
        grep -Fx "$job" needs
    done < jobs
    run grep -Fx probe needs
    [ "$status" -eq 1 ]
}

@test "修改 tools 時啟用 dns" {
    run_diff tools/stage-image.sh
    [ "$status" -eq 0 ]
    grep -Fx dns=true results
}

@test "修改映像檔共用函式時啟用 welcome-mail" {
    run_diff tools/images-common.sh
    [ "$status" -eq 0 ]
    grep -Fx welcome-mail=true results
}

job() {
    awk -v name="  $1:" '$0 == name { found = 1; print; next } found && /^  [a-z]/ { exit } found' "$workflow"
}

@test "每個判斷結果都有工作在用，用到的也都有定義" {
    awk '{ print $1 }' flags | sort > defined
    grep -oE '(steps\.diff|needs\.changes)\.outputs\.[a-z-]+' "$workflow" | sed 's/.*\.//' | sort -u > used
    diff defined used
}

@test "只有 macOS、Windows 的測試要等 changes、harness 要等 plan,其他工作直接開始" {
    for name in $(awk '/^jobs:/ { jobs = 1; next } jobs && /^  [a-z-]+:$/ { gsub(/[ :]/, ""); print }' "$workflow"); do
        case "$name" in
            radius-macos|radius-windows) job "$name" | grep -qx '    needs: changes' ;;
            harness) job "$name" | grep -qx '    needs: plan' ;;
            ci-rollup) ;;
            *) [ "$(job "$name" | grep -c '^    needs:')" -eq 0 ] ;;
        esac
    done
}

@test "每個測試都配對到自己的判斷結果，空值時照跑，services 前一項失敗後面仍跑" {
    for name in changes onboard restore-ldap monitor services; do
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
restore-ldap|ldap/test/restore-ldap-test.sh|steps.diff.outputs.restore-ldap != 'false'
monitor|monitor/test/zabbix-alert.sh|steps.diff.outputs.monitor != 'false'
services|radius/test/run.sh|${{ !cancelled() && steps.diff.outputs.radius != 'false' }}
services|log-forwarder/test/run.sh|${{ !cancelled() && steps.diff.outputs.log-forwarder != 'false' }}
services|log-forwarder/test/parallel-test.sh|${{ !cancelled() && steps.diff.outputs.log-forwarder != 'false' }}
services|log-forwarder/test/deploy-test.sh|${{ !cancelled() && steps.diff.outputs.log-forwarder != 'false' }}
services|dns/test/run.sh|${{ !cancelled() && steps.diff.outputs.dns != 'false' }}
services|jump/test/run.sh|${{ !cancelled() && steps.diff.outputs.jump != 'false' }}
services|jump/test/run.sh|${{ !cancelled() && github.event_name == 'merge_group' && steps.diff.outputs.jump != 'false' }}
services|gateway/test/run.sh|${{ !cancelled() && steps.diff.outputs.gateway != 'false' }}
services|gateway/test/run.sh|${{ !cancelled() && github.event_name == 'merge_group' && steps.diff.outputs.gateway != 'false' }}
services|tools/test/run.sh|${{ !cancelled() && steps.diff.outputs.tools != 'false' }}
services|welcome-mail/test/run.sh|${{ !cancelled() && steps.diff.outputs.welcome-mail != 'false' }}
services|syslog-watch/test/run.sh|${{ !cancelled() && steps.diff.outputs.syslog-watch != 'false' }}
services|login-watch/test/run.sh|${{ !cancelled() && steps.diff.outputs.login-watch != 'false' }}
services|port-policy/test/run.sh|${{ !cancelled() && steps.diff.outputs.port-policy != 'false' }}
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

@test "ci-rollup 在 harness 任何一份失敗、取消或略過，或 plan 沒成功時都失敗" {
    extract_run '  ci-rollup:' > rollup.sh
    for name in harness plan; do
        for result in failure cancelled skipped; do
            rollup "{\"monitor\":{\"result\":\"success\"},\"$name\":{\"result\":\"$result\"}}"
            [ "$status" -ne 0 ]
            [[ "$output" == *"::error::$name: $result"* ]]
        done
    done
}

@test "harness 的每一份只跑 plan 分給它的測試檔，主機和映像也由 plan 決定" {
    job harness > job
    grep -Fx '      matrix: ${{ fromJSON(needs.plan.outputs.matrix) }}' job
    grep -Fx '    runs-on: ${{ matrix.runner }}' job
    grep -Fx '    container: ${{ matrix.image }}' job
    grep -Fx '        run: bash test/run.sh ${{ matrix.files }}' job
    grep -Fx '      fail-fast: false' job
}

@test "外部 PR 和切換成 github 時不用自己的主機" {
    job probe | grep -Fx "    if: vars.HARNESS_RUNNER != 'github' && (github.event_name == 'merge_group' || github.event.pull_request.head.repo.full_name == github.repository)"
    grep -c 'x86-cpu' "$workflow" > count
    [ "$(cat count)" -eq 1 ]
    job probe | grep -Fx '    runs-on: x86-cpu-1'
}

@test "syslog-watch、login-watch 由 services 執行，不進 harness" {
    for name in syslog-watch login-watch; do
        grep -F -- "-path ./$name " /repo/test/run.sh
    done
}

@test "PR 只跑 Ubuntu 26.04，合併隊伍跑 26.04、24.04、22.04，不必等 changes" {
    job plan | grep -Fx "      VERSIONS: \${{ github.event_name == 'merge_group' && '[\"26.04\",\"24.04\",\"22.04\"]' || '[\"26.04\"]' }}"
    job harness | grep -Fx '          UBUNTU: ${{ matrix.ubuntu }}'
    job onboard > job
    grep -Fx "        ubuntu: \${{ fromJSON(github.event_name == 'merge_group' && '[\"26.04\",\"24.04\",\"22.04\"]' || '[\"26.04\"]') }}" job
    grep -F '          UBUNTU: ${{ matrix.ubuntu }}' job
}

@test "jump、gateway 在合併隊伍多跑一次 24.04" {
    job services > job
    for name in jump gateway; do
        grep -B3 -Fx "        run: bash $name/test/run.sh" job | grep -A3 "merge_group" | grep -Fx '          UBUNTU: "24.04"'
    done
}

@test "測試映像檔與執行腳本預設都是 Ubuntu 26.04" {
    local f
    for f in test onboard/test jump/test gateway/test; do
        grep -Fx 'ARG UBUNTU=26.04' "/repo/$f/Dockerfile"
        grep -Fx 'UBUNTU="${UBUNTU:-26.04}"' "/repo/$f/run.sh"
    done
    grep -Fx 'UBUNTU="${UBUNTU:-26.04}"' /repo/onboard/test/fleet-run.sh
    grep -Fx 'IMAGE="${TEST_IMAGE:-ubuntu:26.04}"' /repo/tools/test/run.sh
    grep -Fx 'IMAGE="nas-setup-test:26.04"' /repo/radius/client/test/run-windows.sh
}
