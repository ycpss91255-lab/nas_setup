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
    run env PATH="$PWD:$PATH" EVENT="${event:-pull_request}" GROUP_BASE=base CHANGED="$1" GITHUB_OUTPUT="$PWD/results" bash diff.sh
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

@test "PR 只跑 Ubuntu 26.04，合併隊伍跑 26.04、24.04、22.04，跳板機不跑 22.04" {
    run_diff unrelated
    [ "$status" -eq 0 ]
    grep -Fx 'ubuntu=["26.04"]' results
    grep -Fx 'ubuntu-jump=["26.04"]' results
    rm results
    event=merge_group run_diff unrelated
    [ "$status" -eq 0 ]
    grep -Fx 'ubuntu=["26.04","24.04","22.04"]' results
    grep -Fx 'ubuntu-jump=["26.04","24.04"]' results
}

@test "harness、onboard、jump、gateway 的 Ubuntu 版本都由 changes 決定" {
    local job versions
    for job in harness onboard jump gateway; do
        versions=ubuntu
        case "$job" in jump|gateway) versions=ubuntu-jump ;; esac
        awk -v job="  $job:" '$0 == job { found = 1; next } found && /^  [^ ]/ { exit } found { print }' "$workflow" > job
        grep -Fx "        ubuntu: \${{ fromJSON(needs.changes.outputs.$versions) }}" job
        grep -F '          UBUNTU: ${{ matrix.ubuntu }}' job
        grep -E '^    needs: changes$' job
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

@test "Linux 的測試腳本都在容器裡執行，不直接在 runner 上跑" {
    local direct
    direct="$(grep -vE '^ *flag ' "$workflow" | grep -oE '(test/in-docker\.sh +)?[A-Za-z0-9_./-]+\.sh\b' | grep -vE '^test/in-docker\.sh ' | sort -u)"
    echo "$direct"
    [ "$(printf '%s\n' "$direct")" = "$(printf '%s\n' gateway/test/run.sh jump/test/run.sh onboard/test/fleet-run.sh onboard/test/run.sh test/run.sh test/vm/run.sh tools/test/run.sh welcome-mail/test/run.sh | sort)" ]
}

@test "in-docker.sh:沒給腳本或腳本不存在時失敗" {
    run bash /repo/test/in-docker.sh
    [ "$status" -eq 1 ]
    [[ "$output" == *用法* ]]
    run bash /repo/test/in-docker.sh no/such.sh
    [ "$status" -eq 1 ]
}

@test "虛擬機測試:合併前一定跑，PR 只在相關檔案改動時跑" {
    grep -qx "    if: github.event_name == 'merge_group' || needs.changes.outputs.vm == 'true'" "$workflow"
    run_diff onboard/apt-hold.sh
    grep -qx 'vm=true' results
    rm results
    run_diff dns/Corefile.example
    grep -qx 'vm=false' results
}

@test "虛擬機測試:沒有 KVM 時顯示警告，測試失敗時不會被當成成功" {
    extract_run '  vm:' > vm.sh
    mkdir -p test/vm
    printf 'exit 7\n' > test/vm/run.sh
    export UBUNTU=26.04 GITHUB_STEP_SUMMARY="$PWD/summary"
    sed 's#/dev/kvm#/no/kvm#' vm.sh > none.sh
    run bash none.sh
    [ "$status" -eq 0 ]
    [[ "$output" == *"::warning::"* ]]
    grep -q '沒有跑' summary
    sed 's#/dev/kvm#/dev/null#' vm.sh > has.sh
    run bash has.sh
    [ "$status" -eq 7 ]
}
