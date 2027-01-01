#!/usr/bin/env bats
load helper

@test "沒有終端機就不執行，預演列出主機、命令與同時數量" {
    cli each --hosts a,b -- touch '{host}'
    [ "$status" -ne 0 ]
    cli each --hosts alpha,beta --jobs 2 --dry-run -- touch '{host}'
    [ "$status" = 0 ]
    [[ $output == *alpha* && $output == *beta* && $output == *touch* && $output == *2* ]]
    for file in a b alpha beta; do [ ! -e "$file" ]; done
}

@test "拒絕不合法的同時數量和根目錄外的路徑" {
    for jobs in 0 51 abc; do
        cli each --hosts a --jobs "$jobs" --yes -- true
        [ "$status" = 2 ]
    done
    cli each --only a.b --yes -- true
    [ "$status" = 2 ]
    mkdir root
    touch root/ok outside
    cli run --hosts a --dry-run --root root outside
    [ "$status" = 2 ]
    cli run --hosts a --dry-run --root root --with outside root/ok
    [ "$status" = 2 ]
}

@test "each 替換名稱與目標，重跑保留引號和選項且只執行失敗的主機" {
    cat > check <<'SH'
printf '%s\n' "$1" >> ran
[[ $2 == "a b'\"" ]] || exit 8
if [[ $1 == b:b && ! -e retry ]]; then exit 9; fi
exit 3
SH
    cli each --yes --hosts a,b --hosts c --jobs 1 --ok-codes 3 -- bash check '{host}:{target}' "a b'\""
    [ "$status" = 1 ]
    [ "$(cat ran)" = $'a:a\nb:b\nc:c' ]
    retry_command
    [[ $retry == *'--hosts b '* && $retry != *'--hosts a'* && $retry != *'--hosts c'* ]]
    touch retry
    timeout 15 bash -c "$retry"
    [ "$(cat ran)" = $'a:a\nb:b\nc:c\nb:b' ]
}

@test "each 依名稱篩選，分別替換主機名稱與 SSH 目標" {
    printf 'east user@node1\nwest node2\n' > hosts
    cli each --yes --hosts-file hosts --only east -- printf '%s\n' '名稱={host}' '目標={target}'
    [ "$status" = 0 ]
    grep -Fx '名稱=east' log/east.log
    grep -Fx '目標=user@node1' log/east.log
    [ ! -e log/west.log ]
}

@test "README 列出的遠端指令都能預演，verify 附帶了它用到的全部腳本" {
    cp -a /repo/multi-host /repo/onboard /repo/ldap /repo/gpu "$T/"
    touch admin.pub ca.pem
    printf 'host-a\nhost-b alice@host-b\n' > hosts
    local n=0 line name
    while IFS= read -r line; do
        eval "bash multi-host/multi-host.sh run --dry-run ${line#run }"
        n=$((n+1))
    done < <(sed -nE 's/^\| `[^`]+` \| `(run [^`]+)`.*/\1/p' multi-host/README.md)
    [ "$n" -eq 17 ]
    line=$(grep -F '| `onboard/verify.sh` |' multi-host/README.md)
    while IFS= read -r name; do
        name=$(realpath -m --relative-to=. "onboard/$name")
        [[ $line == *"--with $name "* ]]
    done < <(grep -oE '\$DIR/[^"]+\.sh' onboard/verify.sh | sed 's/^\$DIR.//' | sort -u)
}
