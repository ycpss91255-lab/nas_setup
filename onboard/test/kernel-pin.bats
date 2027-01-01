#!/usr/bin/env bats

load helper

setup() {
    common_setup
    export KP_ROOT="$T/root" old=7.0.0-1-generic new=7.0.0-2-generic
    conf="$KP_ROOT/etc/default/grub.d/zz-lab-kernel-pin.cfg"
    cfg="$KP_ROOT/boot/grub/grub.cfg"
    state="$KP_ROOT/var/lib/onboard/kernel-pin"
    want="gnulinux-advanced-uuid>gnulinux-$old-advanced-uuid"
    mkdir -p "$KP_ROOT/boot/grub" "$KP_ROOT/etc/default" "$KP_ROOT/sys/module/nvidia" "$KP_ROOT/var/lib"
    for k in "$old" "$new"; do echo x > "$KP_ROOT/boot/vmlinuz-$k"; echo x > "$KP_ROOT/boot/initrd.img-$k"; done
    echo 1 > "$KP_ROOT/sys/module/nvidia/version"
    stub grub-mkconfig '
        [ -z "$FAIL_MKCONFIG" ] || exit 1
        d=0
        f="$KP_ROOT/etc/default/grub.d/zz-lab-kernel-pin.cfg"
        if [ -f "$f" ]; then . "$f"; d=$GRUB_DEFAULT; fi
        [ -z "$IGNORE_PIN" ] || d=0
        echo "set default=\"$d\""
        echo "submenu x \$menuentry_id_option '"'gnulinux-advanced-uuid'"' {"
        for k in "$new" "$old"; do echo "menuentry x \$menuentry_id_option '"'gnulinux-\$k-advanced-uuid'"' {"; done'
    stub grub-script-check '[ -z "$BAD_SYNTAX" ] || exit 1'
    stub lsinitramfs
    stub modinfo '[ "$2" = "$old" ]'
    stub dpkg-query 'echo "ii  linux-image-$old"; echo "ii  linux-modules-$old"; echo "rc  linux-modules-extra-$old"'
    stub apt-mark 'case "$1" in showauto) echo "linux-image-$old";; esac'
    grub-mkconfig > "$cfg"
    cp "$cfg" "$T/before"
    : > "$T/log/calls"
    setup_done
}
teardown() { common_teardown; }
s() { bash /repo/onboard/kernel-pin.sh "$@"; }

@test "kernel-pin:固定舊核心，備份原設定，套件標成手動安裝，可重跑" {
    s here "$old"
    [ "$(cat "$conf")" = "GRUB_DEFAULT=\"$want\"" ]
    grep -Fqx "set default=\"$want\"" "$cfg"
    cmp "$T/before" "$state"/grub.cfg-*
    calls | grep -qx "apt-mark manual linux-image-$old linux-modules-$old"
    : > "$T/log/calls"
    s here "$old"
    ! calls | grep -E 'grub-mkconfig|apt-mark' || false
    s check "$old"
}

@test "kernel-pin:產生失敗、語法錯誤或預設項目不符時不改開機設定" {
    for v in FAIL_MKCONFIG BAD_SYNTAX IGNORE_PIN; do
        run env "$v=1" bash /repo/onboard/kernel-pin.sh here "$old"
        [ "$status" -ne 0 ]
        cmp "$T/before" "$cfg"
        [ ! -e "$conf" ]
        [ -z "$(ls -A "$KP_ROOT/boot/grub" | grep -v '^grub.cfg$' || true)" ]
    done
}

@test "kernel-pin:核心不存在或沒有 NVIDIA 模組時拒絕，不改設定" {
    run s here 9.9.9-9-generic
    [ "$status" -ne 0 ]
    run s here "$new"
    [ "$status" -ne 0 ]
    [[ "$output" == *NVIDIA* ]]
    cmp "$T/before" "$cfg"
    [ ! -e "$conf" ]
}

@test "kernel-pin:remove 還原預設項目與套件標記，失敗時保留固定" {
    s here "$old"
    run env FAIL_MKCONFIG=1 bash /repo/onboard/kernel-pin.sh remove
    [ "$status" -ne 0 ]
    s check "$old"
    s remove
    cmp "$T/before" "$cfg"
    [ ! -e "$conf" ]
    calls | grep -qx "apt-mark auto linux-image-$old"
    run s check "$old"
    [ "$status" -ne 0 ]
    s remove
}
