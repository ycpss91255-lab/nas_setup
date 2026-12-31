#!/usr/bin/env bats

load helper

setup() {
    common_setup
    : > "$T/pkgs"
    hostname > "$T/avahi-name"
    stub dpkg-query 'grep -qx -- "${@: -1}" "$T/pkgs" && printf "install ok installed" || exit 1'
    stub apt-get '[ ! -e "$T/apt-fail" ] || exit 100; case " $* " in *" install "*) for a; do case "$a" in -*|install|*=*) ;; *) echo "$a" >> "$T/pkgs" ;; esac; done ;; esac'
    stub systemctl 'case " $* " in *" is-enabled "*) [ -e "$T/enabled" ] ;; *" is-active "*) [ -e "$T/active" ] ;; *" enable "*) [ ! -e "$T/enable-fail" ] || exit 1; touch "$T/enabled" "$T/active" ;; *" restart "*) touch "$T/active"; echo 1 > "$T/avahi-state"; [ -e "$T/sticky-name" ] || hostname > "$T/avahi-name" ;; esac'
    stub busctl '[ -e "$T/active" ] && [ ! -e "$T/busctl-fail" ] || exit 1; case " $* " in *" GetState "*) st="$(cat "$T/avahi-state" 2>/dev/null || echo 2)"; if [ "$st" = 1 ]; then [ ! -e "$T/late-collide" ] || echo "$(hostname)-2" > "$T/avahi-name"; echo 2 > "$T/avahi-state"; fi; printf "i %s\n" "$st" ;; *) printf "s \"%s\"\n" "$(cat "$T/avahi-name")" ;; esac'
    stub sleep
    setup_done
}
teardown() { common_teardown; }
m() { bash /repo/onboard/mdns.sh "$@"; }
ready() { printf 'avahi-daemon\nlibnss-mdns\n' > "$T/pkgs"; touch "$T/enabled" "$T/active"; }

@test "mdns:全新主機安裝 avahi-daemon 與 libnss-mdns 並啟用" {
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep 'apt-get .*install' | grep -q 'avahi-daemon'
    calls | grep 'apt-get .*install' | grep -q 'libnss-mdns'
    calls | grep -q 'systemctl .*enable --now avahi-daemon'
}

@test "mdns:已安裝並啟用時跳過，不呼叫 apt 也不重啟" {
    ready
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    if calls | grep -q 'apt-get'; then false; fi
    if calls | grep -Eq 'systemctl (.* )?(enable|restart|start|stop) '; then false; fi
}

@test "mdns:已安裝但沒有啟用時只啟用" {
    ready
    rm -f "$T/enabled" "$T/active"
    run m here
    [ "$status" -eq 0 ]
    if calls | grep -q 'apt-get'; then false; fi
    calls | grep -q 'systemctl .*enable --now avahi-daemon'
}

@test "mdns:只缺 libnss-mdns 時只裝它" {
    ready
    printf 'avahi-daemon\n' > "$T/pkgs"
    run m here
    [ "$status" -eq 0 ]
    calls | grep 'apt-get .*install' | grep -q 'libnss-mdns'
    if calls | grep 'apt-get .*install' | grep -q 'avahi-daemon'; then false; fi
}

@test "mdns:apt 失敗時回傳失敗，不啟用" {
    touch "$T/apt-fail"
    run m here
    [ "$status" -ne 0 ]
    [[ "$output" == *"apt-get update 失敗"* ]]
    if calls | grep -q 'systemctl .*enable'; then false; fi
}

@test "mdns:廣播的名稱不是目前的 hostname 時重啟 avahi-daemon" {
    ready
    echo old-name > "$T/avahi-name"
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    if calls | grep -q 'apt-get'; then false; fi
    if calls | grep -q 'systemctl .*enable --now'; then false; fi
    calls | grep -q 'systemctl .*restart avahi-daemon'
    [[ "$output" == *"$(hostname).local"* ]]
}

@test "mdns:check 廣播舊名稱時失敗，不重啟" {
    ready
    echo old-name > "$T/avahi-name"
    run m check
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"old-name"* ]]
    if calls | grep -q 'systemctl .*restart'; then false; fi
}

@test "mdns:不寫 avahi 的設定與別名" {
    run m here
    [ "$status" -eq 0 ]
    [ ! -e /etc/avahi/avahi-daemon.conf ]
    [ ! -e /etc/avahi/hosts ]
}

@test "mdns:check 已就緒時成功並列出 mDNS 名稱" {
    ready
    run m check
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"$(hostname).local"* ]]
}

@test "mdns:check 沒有安裝或沒有啟用時失敗" {
    run m check
    [ "$status" -ne 0 ]
    [[ "$output" == *"未安裝"* ]]
    ready
    rm -f "$T/active"
    run m check
    [ "$status" -ne 0 ]
    [[ "$output" == *"未啟用或未執行"* ]]
}

@test "mdns:不認得的子指令顯示用法並失敗" {
    run m bogus
    [ "$status" -ne 0 ]
    [[ "$output" == *"用法"* ]]
}

@test "mdns:在執行但沒有 enabled、廣播舊名稱時也重啟" {
    ready
    rm -f "$T/enabled"
    echo old-name > "$T/avahi-name"
    run m here
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep -q 'systemctl .*restart avahi-daemon'
}

@test "mdns:重啟後廣播名稱仍不符時失敗，不顯示已就緒" {
    ready
    echo other-name > "$T/avahi-name"
    touch "$T/sticky-name"
    run m here
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" != *"已就緒"* ]]
    [[ "$output" == *"other-name"* ]]
}

@test "mdns:重啟後等 Avahi 註冊完成再比對，名稱衝突變成 -2 時失敗" {
    ready
    echo old-name > "$T/avahi-name"
    touch "$T/late-collide"
    run m here
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" != *"已就緒"* ]]
    [[ "$output" == *"$(hostname)-2"* ]]
}

@test "mdns:取不到 Avahi 廣播名稱時失敗" {
    ready
    touch "$T/busctl-fail"
    run m here
    [ "$status" -ne 0 ]
    [[ "$output" == *"無法取得 Avahi 廣播名稱"* ]]
}

@test "mdns:systemctl enable 失敗時回傳失敗" {
    ready
    rm -f "$T/enabled" "$T/active"
    touch "$T/enable-fail"
    run m here
    [ "$status" -ne 0 ]
    [[ "$output" == *"啟用 avahi-daemon 失敗"* ]]
    [[ "$output" != *"已就緒"* ]]
}
