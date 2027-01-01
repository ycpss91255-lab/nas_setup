#!/usr/bin/env bats

load helper

setup() {
    common_setup
    unset APT_WAIT_TIMEOUT APT_WAIT_INTERVAL
    stub sleep
    export PATH="/repo/onboard/apt-bin:$PATH"
    wait_message='系統正在更新套件清單，等它做完（最多 15 分鐘）'
    setup_done
}
teardown() { common_teardown; }

wrapped() {
    /repo/onboard/apt-bin/apt-get "$@" 2>"$T/stderr"
}

@test "apt-get update:清單鎖失敗兩次後成功，只提示一次，保留參數和輸出" {
    stub apt-get '
        [[ "$PATH" != *"/repo/onboard/apt-bin"* ]] || exit 1
        [[ $# == 3 && $1 == -o && $2 == "Dir::Etc=/tmp/a b" && $3 == update ]] || exit 2
        n=$(grep -c "^apt-get " "$T/log/calls")
        echo "attempt $n"
        if [ "$n" -lt 3 ]; then
            echo "無法取得 /var/lib/apt/lists/lock" >&2
            exit 100
        fi'
    run wrapped -o "Dir::Etc=/tmp/a b" update
    [ "$status" -eq 0 ]
    [ "$(calls | grep -c '^apt-get ')" -eq 3 ]
    [ "$(calls | grep -c '^sleep 5$')" -eq 2 ]
    [ "$output" = $'attempt 1\nattempt 2\nattempt 3' ]
    [ "$(cat "$T/stderr")" = "$wait_message" ]
}

@test "apt-get update:其他錯誤不重試，保留結束碼和 stderr" {
    stub apt-get 'echo "E: /var/lib/dpkg/lock-frontend" >&2; exit 42'
    run wrapped update
    [ "$status" -eq 42 ]
    [ "$(calls)" = 'apt-get update' ]
    [ "$(cat "$T/stderr")" = 'E: /var/lib/dpkg/lock-frontend' ]
}

@test "apt-get update:清單鎖逾時後保留結束碼和最後一次錯誤" {
    stub apt-get 'echo "E: /var/lib/apt/lists/lock" >&2; exit 100'
    APT_WAIT_TIMEOUT=4 APT_WAIT_INTERVAL=2 run wrapped update
    [ "$status" -eq 100 ]
    [ "$(calls)" = $'apt-get update\nsleep 2\napt-get update\nsleep 2\napt-get update' ]
    [ "$(cat "$T/stderr")" = "$wait_message
E: /var/lib/apt/lists/lock" ]
}

@test "apt-get install:參數只有部分符合 update，遇到清單鎖也不重試" {
    stub apt-get 'echo "E: /var/lib/apt/lists/lock" >&2; exit 100'
    run wrapped install -y update-manager
    [ "$status" -eq 100 ]
    [ "$(calls)" = 'apt-get install -y update-manager' ]
    [ "$(cat "$T/stderr")" = 'E: /var/lib/apt/lists/lock' ]
}
