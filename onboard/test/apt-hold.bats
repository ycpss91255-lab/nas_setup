#!/usr/bin/env bats

load helper

setup() {
    common_setup
    dir=/etc/apt/apt.conf.d
    f="$dir/99zz-lab-auto-upgrades"
    state=/var/lib/onboard/apt-hold
    orig="$state/99zz-lab-auto-upgrades.orig"
    absent="$state/99zz-lab-auto-upgrades.absent"
    mkdir -p "$dir"
    rm -rf "$state"
    rm -f "$f"
    cp /repo/onboard/test/fixtures/99zz-lab-auto-upgrades "$T/expected"
    echo enabled > "$T/enabled"
    echo active > "$T/active"
    : > "$T/hold"
    stub systemctl '
        case "$*" in
            "disable --now apt-daily-upgrade.timer")
                echo disabled > "$T/enabled"
                echo inactive > "$T/active" ;;
            "enable --now apt-daily-upgrade.timer")
                echo enabled > "$T/enabled"
                echo active > "$T/active" ;;
            "enable apt-daily-upgrade.timer") echo enabled > "$T/enabled" ;;
            "start apt-daily-upgrade.timer") echo active > "$T/active" ;;
            *is-enabled*apt-daily-upgrade.timer*)
                cat "$T/enabled"
                grep -qx enabled "$T/enabled" ;;
            *is-active*apt-daily-upgrade.timer*)
                cat "$T/active"
                grep -qx active "$T/active" || exit 3 ;;
            *) exit 1 ;;
        esac'
    stub snap '
        case "$*" in
            "refresh --time --abs-time")
                echo "timer: 00:00~24:00/4"
                cat "$T/hold" ;;
            "refresh --hold") echo "hold: forever" > "$T/hold" ;;
            "refresh --unhold") : > "$T/hold" ;;
            "set system refresh.hold="*) echo "hold: ${3#*=}" > "$T/hold" ;;
            *) exit 1 ;;
        esac'
    stub apt-config '
        case "$2" in
            APT::Periodic::Unattended-Upgrade) echo "$2 \"${EFFECTIVE:-0}\";" ;;
            APT::Periodic::Update-Package-Lists) echo "$2 \"${LISTS:-1}\";" ;;
        esac'
    setup_done
}
teardown() {
    setup_ok || return 0
    rm -rf "$state"
    rm -f "$f" "$dir"/.99zz-lab-auto-upgrades.* "$dir/10lab-test-other" "$dir/50lab-test-target"
    common_teardown
}
s() { bash /repo/onboard/apt-hold.sh "$@"; }

@test "apt-hold:新建設定檔並留下空白標記" {
    s here
    cmp "$T/expected" "$f"
    [ -f "$absent" ]
    [ ! -s "$absent" ]
    [ ! -e "$orig" ]
}

@test "apt-hold:新建設定檔權限 644,一般使用者 check 通過" {
    s here
    [ "$(stat -c %a "$f")" = 644 ]
    chmod 755 "$T" "$T/bin" "$T/log" "$T/bin/"*
    chmod 644 "$T/enabled" "$T/active" "$T/hold"
    : > "$T/log/calls"
    chown 65534 "$T/log/calls"
    run setpriv --reuid=65534 --regid=65534 --clear-groups bash /repo/onboard/apt-hold.sh check
    [ "$status" -eq 0 ]
    calls | grep -q '^systemctl .*is-enabled'
    calls | grep -q '^systemctl .*is-active'
    calls | grep -qx 'snap refresh --time --abs-time'
    calls | grep -Fxq 'apt-config dump APT::Periodic::Unattended-Upgrade'
}

@test "apt-hold:重跑時不改檔也不備份" {
    s here
    touch -d @1000000000 "$f"
    s here
    [ "$(stat -c %Y "$f")" = 1000000000 ]
    [ ! -e "$orig" ]
    [ -f "$absent" ]
}

@test "apt-hold:check 確認內容,多一個換行就失敗" {
    s here
    run s check
    [ "$status" -eq 0 ]
    [ -n "$output" ]
    printf '\n' >> "$f"
    run s check
    [ "$status" -eq 1 ]
    [[ "$output" == *99zz-lab-auto-upgrades* ]]
}

@test "apt-hold:check 找不到設定檔時失敗" {
    run s check
    [ "$status" -eq 1 ]
    [[ "$output" == *99zz-lab-auto-upgrades* ]]
}

@test "apt-hold:remove 刪除新建的設定檔與標記,可重跑" {
    s here
    s remove
    [ ! -e "$f" ]
    [ ! -e "$absent" ]
    s remove
}

@test "apt-hold:只備份一次,remove 完整還原原檔" {
    printf 'APT::Periodic::Unattended-Upgrade "0";' > "$T/before"
    cp "$T/before" "$f"
    s here
    cmp "$T/expected" "$f"
    cmp "$T/before" "$orig"
    [ ! -e "$absent" ]
    printf '\n' >> "$f"
    s here
    s remove
    cmp "$T/before" "$f"
    [ ! -e "$orig" ]
}

@test "apt-hold:原檔內容相同時不留紀錄,remove 保留原檔" {
    cp "$T/expected" "$f"
    s here
    [ ! -e "$orig" ]
    [ ! -e "$absent" ]
    s remove
    cmp "$T/expected" "$f"
}

@test "apt-hold:原檔不同時 apt.conf.d 只多出設定檔,其他檔案不變" {
    printf 'other\n' > "$dir/10lab-test-other"
    before="$(ls -A "$dir")"
    find -L "$dir" -maxdepth 1 -type f -exec sha256sum {} + > "$T/checksums"
    printf 'APT::Periodic::Unattended-Upgrade "0";' > "$f"
    s here
    [ "$(ls -A "$dir")" = "$(printf '%s\n' "$before" 99zz-lab-auto-upgrades | sort)" ]
    sha256sum -c "$T/checksums"
}

@test "apt-hold:寫入中被強制中止時 apt.conf.d 不留暫存檔" {
    printf 'APT::Periodic::Unattended-Upgrade "0";' > "$f"
    before="$(ls -A "$dir")"
    stub chmod 'kill -9 $PPID'
    run s here
    [ "$status" -ne 0 ]
    [ "$(ls -A "$dir")" = "$before" ]
}

@test "apt-hold:原檔是相對符號連結時 remove 還原連結" {
    printf 'APT::Periodic::Unattended-Upgrade "0";' > "$dir/50lab-test-target"
    cp "$dir/50lab-test-target" "$T/target"
    ln -s 50lab-test-target "$f"
    s here
    cmp "$T/expected" "$f"
    printf '\n' >> "$f"
    s here
    s remove
    [ -L "$f" ]
    [ "$(readlink "$f")" = 50lab-test-target ]
    cmp "$T/target" "$dir/50lab-test-target"
    [ ! -e "$orig" ] && [ ! -L "$orig" ]
}

@test "apt-hold:原檔是失效符號連結時 remove 還原連結" {
    ln -s 50lab-test-missing "$f"
    s here
    cmp "$T/expected" "$f"
    [ ! -e "$absent" ]
    s remove
    [ -L "$f" ]
    [ "$(readlink "$f")" = 50lab-test-missing ]
    [ ! -e "$orig" ] && [ ! -L "$orig" ]
}

@test "apt-hold:備份中斷時不留下殘缺備份" {
    printf 'APT::Periodic::Unattended-Upgrade "0";' > "$T/before"
    cp "$T/before" "$f"
    mkdir -p "$T/failcp"
    printf '#!/bin/sh\nfor a; do d=$a; done\nprintf x > "$d"\nexit 1\n' > "$T/failcp/cp"
    chmod +x "$T/failcp/cp"
    run env PATH="$T/failcp:$PATH" bash /repo/onboard/apt-hold.sh here
    [ "$status" -ne 0 ]
    [ ! -e "$orig" ]
    cmp "$T/before" "$f"
    s here
    cmp "$T/before" "$orig"
}

@test "apt-hold:設定檔相同仍停用升級 timer 與 snap,只記一次,remove 可重跑" {
    cp "$T/expected" "$f"
    s here
    [ "$(cat "$state/timer")" = "enabled active" ]
    [ -f "$state/snap" ]
    touch -d @1000000000 "$state/timer" "$state/snap"
    s here
    [ "$(stat -c %Y "$state/timer")" = 1000000000 ]
    [ "$(stat -c %Y "$state/snap")" = 1000000000 ]
    [ "$(cat "$T/enabled")" = disabled ]
    [ "$(cat "$T/active")" = inactive ]
    [ "$(grep -cx 'systemctl disable --now apt-daily-upgrade.timer' "$T/log/calls")" = 1 ]
    [ "$(grep -cx 'snap refresh --hold' "$T/log/calls")" = 1 ]
    s check
    s remove
    [ ! -e "$state/timer" ]
    [ ! -e "$state/snap" ]
    s remove
    [ "$(grep -cx 'systemctl enable apt-daily-upgrade.timer' "$T/log/calls")" = 1 ]
    [ "$(grep -cx 'snap refresh --unhold' "$T/log/calls")" = 1 ]
    ! calls | grep -E 'mask|apt-daily\.timer' || false
}

@test "apt-hold:timer 只有 enabled 或只有 active 都要停用並照原狀還原,不動已無限期暫停的 snap" {
    cp "$T/expected" "$f"
    echo 'hold: forever' > "$T/hold"
    for mode in enabled active; do
        echo disabled > "$T/enabled"
        echo inactive > "$T/active"
        echo "$mode" > "$T/$mode"
        run s check
        [ "$status" -eq 1 ]
        [[ "$output" == *apt-daily-upgrade.timer* ]]
        before="$(cat "$T/enabled" "$T/active")"
        s here
        [ ! -e "$state/snap" ]
        s check
        s remove
        [ "$(cat "$T/enabled" "$T/active")" = "$before" ]
    done
    ! calls | grep -E 'snap refresh --(un)?hold' || false
}

@test "apt-hold:timer 已停用時不記錄也不還原,只還原 snap" {
    echo disabled > "$T/enabled"
    echo inactive > "$T/active"
    s here
    [ ! -e "$state/timer" ]
    [ -f "$state/snap" ]
    s remove
    calls | grep -qx 'snap refresh --unhold'
    ! calls | grep -E '^systemctl (disable|enable|mask)' || false
}

@test "apt-hold:check 拒絕被其他設定蓋掉的生效值" {
    s here
    EFFECTIVE=1 run s check
    [ "$status" -eq 1 ]
    [[ "$output" == *Unattended-Upgrade* ]]
    calls | grep -Fxq 'apt-config dump APT::Periodic::Unattended-Upgrade'
    LISTS=0 run s check
    [ "$status" -eq 1 ]
    [[ "$output" == *Update-Package-Lists* ]]
}

@test "apt-hold:從舊版設定直接重跑,保留原有備份,remove 還原" {
    printf 'APT::Periodic::Unattended-Upgrade "1";\nUnattended-Upgrade::Package-Blacklist {\n    "nvidia-";\n};\n' > "$T/old"
    printf 'APT::Periodic::Unattended-Upgrade "0";' > "$T/before"
    for kind in absent orig; do
        mkdir -p "$state"
        cp "$T/old" "$f"
        if [ "$kind" = absent ]; then : > "$absent"; else cp "$T/before" "$orig"; fi
        s here
        s check
        cmp "$T/expected" "$f"
        [ "$kind" = absent ] || cmp "$T/before" "$orig"
        s remove
        if [ "$kind" = absent ]; then [ ! -e "$f" ]; else cmp "$T/before" "$f"; fi
        rm -f "$f"
    done
}

@test "apt-hold:remove 還原原本有期限的 snap 暫停,已過期的改為解除" {
    later="$(date -u -d '+30 days' +%FT%TZ)"
    echo "hold: $later" > "$T/hold"
    s here
    s check
    s remove
    [ "$(cat "$T/hold")" = "hold: $later" ]
    echo 'hold: 2026-12-14T12:57:00Z' > "$T/hold"
    s here
    s remove
    [ ! -s "$T/hold" ]
}

@test "apt-hold:沒有 hold、過期或有期限皆不通過,here 改為無限期" {
    s here
    for when in '' '2026-12-14T12:57:00Z' '+3 days' '+90 days' '+20 years'; do
        : > "$T/hold"
        if [ -n "$when" ]; then
            echo "hold: $(date -u -d "$when" +%FT%TZ)" > "$T/hold"
        fi
        run s check
        [ "$status" -eq 1 ]
        [[ "${output,,}" == *snap* ]]
        s here
        s check
    done
    calls | grep -qx 'snap refresh --time --abs-time'
}

@test "apt-hold:PATH 缺少 systemctl 或 snap 時略過該項" {
    mkdir "$T/path"
    ln -s /usr/bin/* "$T/path/"
    rm -f "$T/path/systemctl" "$T/path/snap"
    for cmd in systemctl snap; do
        mv "$T/bin/$cmd" "$T/$cmd"
        PATH="$T/bin:$T/path" s here
        cmp "$T/expected" "$f"
        if [ "$cmd" = systemctl ]; then
            [ ! -e "$state/timer" ]
            [ -f "$state/snap" ]
        else
            [ -f "$state/timer" ]
            [ ! -e "$state/snap" ]
        fi
        PATH="$T/bin:$T/path" s check
        PATH="$T/bin:$T/path" s remove
        mv "$T/$cmd" "$T/bin/$cmd"
    done
}
