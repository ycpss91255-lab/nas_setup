#!/usr/bin/env bats

load helper

setup() {
    common_setup
    chmod 711 "$T"
    ssh-keygen -q -t ed25519 -N '' -f "$T/key"
    stub getent 'case "$2" in
        absent) exit 2 ;;
        small) echo "small:x:999:999::$T/home:/bin/bash" ;;
        *) echo "$2:x:65534:65534::$T/home:/bin/bash" ;;
    esac'
    stub mkhomedir_helper 'install -d -o nobody -m 700 "$T/home"'
    stub runuser '[[ "$1 $2 $3" = "-u ldapuser --" ]] || exit 1
shift 3
exec /usr/sbin/runuser -u nobody -- "$@"'
    dir="$T/home/.ssh"; keys="$dir/authorized_keys"
    setup_done
}
teardown() { common_teardown; }
s() { bash /repo/onboard/session-key.sh "$1" --user "${2:-ldapuser}" --pubkey "$T/key.pub"; }

@test "session-key 拒絕查無帳號、低 UID 與本機帳號" {
    for u in absent small nobody; do
        run s here "$u"
        [ "$status" -ne 0 ]
    done
    [[ "$(calls)" != *mkhomedir_helper* && "$(calls)" != *runuser* ]]
}

@test "session-key 建家目錄後仍不存在就停" {
    stub mkhomedir_helper
    run s here
    [ "$status" -ne 0 ]
    calls | grep -qx 'mkhomedir_helper ldapuser 0077'
    [ ! -d "$T/home" ]
}

@test "session-key 以本人身分安裝、重跑不重複、移除保留其他行" {
    s here
    calls | grep -q '^runuser -u ldapuser --'
    [ "$(stat -c %u:%a "$dir" "$keys")" = $'65534:700\n65534:600' ]
    ssh-keygen -q -t ed25519 -N '' -f "$T/other"
    cat "$T/other.pub" >> "$keys"
    printf '# 保留' >> "$keys"
    cp "$keys" "$T/before"
    sed -i 's/$/ changed/' "$T/key.pub"
    s here
    s check
    cmp "$keys" "$T/before"
    s remove
    tail -n +2 "$T/before" > "$T/expected"
    cmp "$keys" "$T/expected"
    run s check
    [ "$status" -ne 0 ]
}

@test "session-key 檢查目錄與公鑰檔的權限和擁有者" {
    s here
    for f in "$keys" "$dir"; do
        chmod o+r "$f"
        run s check
        [ "$status" -ne 0 ]
        s here
        chown root "$f"
        run s check
        [ "$status" -ne 0 ]
        chown nobody "$f"
        s check
    done
}

@test "session-key 三種操作都拒絕符號連結" {
    s here
    for f in "$keys" "$dir"; do
        mv "$f" "$f.orig"
        ln -s "$f.orig" "$f"
        for op in here check remove; do
            run s "$op"
            [ "$status" -ne 0 ]
        done
        rm "$f"
        mv "$f.orig" "$f"
    done
    cmp "$keys" "$T/key.pub"
}

@test "session-key 已有限制選項的同一把公鑰時不另加無限制的副本" {
    s here
    sed -i 's/^/restrict /' "$keys"
    s here
    s check
    [ "$(cat "$keys")" = "restrict $(cat "$T/key.pub")" ]
    s remove
    [ ! -s "$keys" ]
}
