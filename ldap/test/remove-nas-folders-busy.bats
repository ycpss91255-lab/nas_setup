#!/usr/bin/env bats

setup() {
    unset H
    S="$(mktemp -d)"; export S
    H="$(mktemp -d /home/rnf-test.XXXXXX)"; export H
    export PATH="$S/bin:$PATH"
    mkdir -p "$S/bin" "$S/etc" "$S/nas/homes" "$S/nas/share"
    : > "$S/busy"; : > "$S/lazy"
    {
        echo "# base"
        echo "# BEGIN nas-folders (managed by install-nas-folders.sh)"
        echo "192.0.2.10:/homes $S/nas/homes nfs4 hard 0 0"
        echo "192.0.2.10:/share $S/nas/share nfs4 hard 0 0"
        echo "# END nas-folders"
    } > "$S/etc/fstab"
    printf '%s\n' "nas 192.0.2.10" "personal homes nas-home" "shared share nas-share" > "$S/etc/nas-folders.conf"
    printf '%s\n' "$S/nas/homes 192.0.2.10:/homes rw" "$S/nas/share 192.0.2.10:/share rw" > "$S/mounts"
    ln -s "$S/nas/homes/alice" "$H/nas-home"

    fake findmnt <<'F'
[ ! -e "$S/findmnt-fail" ] || exit 1
cols=TARGET,SOURCE; path=""; verify=0
while [ $# -gt 0 ]; do
    case "$1" in
        --verify) verify=1 ;;
        -o) cols="$2"; shift ;;
        -t|--tab-file) shift ;;
        /*) path="$1" ;;
    esac
    shift
done
[ "$verify" = 0 ] || exit 0
awk -v p="$path" -v c="$cols" '
    function emit(target,source,fstype,options) {
        v["TARGET"]=target; v["SOURCE"]=source; v["FSTYPE"]=fstype; v["OPTIONS"]=options
        n=split(c,a,","); l=""; for(i=1;i<=n;i++) l=l (i>1?" ":"") v[a[i]]; print l; f=1 }
    BEGIN { if (p=="") emit("/","/dev/root","ext4","rw") }
    p=="" || $1==p { emit($1,$2,"nfs4",$3) }
    END { exit !f }' "$S/mounts"
F
    fake systemd-escape <<'F'
for a in "$@"; do case "$a" in --suffix=*) x="${a#--suffix=}" ;; /*) p="$a" ;; esac; done
echo "$p.$x"
F
    fake systemctl <<'F'
echo "$*" >> "$S/systemctl.log"
if [ -e "$S/start-fail" ] && [ "$1" = start ]; then exit 1; fi
if [ -e "$S/fail-after" ] && [ "$*" = "$(cat "$S/fail-after")" ]; then touch "$S/findmnt-fail"; fi
[ "$1" = stop ] || exit 0
shift; rc=0
for u in "$@"; do
    m="${u%.*}"
    grep -q "^$m " "$S/mounts" || continue
    if grep -qx "$m" "$S/busy"; then
        case "$u" in *.mount) rc=1; continue ;; esac
        echo "$m" >> "$S/lazy"
    fi
    sed -i "\\#^$m #d" "$S/mounts"
done
exit $rc
F
    fake umount <<'F'
l=0; [ "$1" = -l ] && { l=1; shift; }
if grep -qx "$1" "$S/busy"; then [ "$l" = 1 ] || exit 32; echo "$1" >> "$S/lazy"; fi
sed -i "\\#^$1 #d" "$S/mounts"
F
}

teardown() { rm -rf "$S"; [ -z "${H:-}" ] || rm -rf "$H"; }

fake() { { echo '#!/bin/bash'; cat; } > "$S/bin/$1"; chmod +x "$S/bin/$1"; }

remove() {
    run bash -c '
        source /repo/ldap/remove-nas-folders.sh
        FSTAB="$S/etc/fstab"; CONF="$S/etc/nas-folders.conf"; MNT_BASE="$S/nas"
        PAM_PROFILE="$S/etc/pam-profile"; HOOK="$S/etc/hook"
        main here'
    echo "$output"
}

@test "移除:卸載、還原 fstab、刪掉連結與設定" {
    remove
    [ "$status" -eq 0 ]
    [ ! -s "$S/mounts" ]
    [ "$(cat "$S/etc/fstab")" = "# base" ]
    [ ! -L "$H/nas-home" ]
    [ ! -e "$S/etc/nas-folders.conf" ]
}

@test "移除:掛載使用中時停止,不強制卸載、不改設定" {
    echo "$S/nas/share" > "$S/busy"
    cp "$S/etc/fstab" "$S/fstab.before"
    remove
    [ "$status" -ne 0 ]
    [[ "$output" == *使用中*"$S/nas/share"* ]]
    [ ! -s "$S/lazy" ]
    grep -q "^$S/nas/share " "$S/mounts"
    cmp "$S/etc/fstab" "$S/fstab.before"
    [ -L "$H/nas-home" ]
    [ -e "$S/etc/nas-folders.conf" ]
    : > "$S/busy"
    remove
    [ "$status" -eq 0 ]
    [ ! -s "$S/mounts" ]
}

@test "移除:查詢掛載失敗時停止,不改設定" {
    touch "$S/findmnt-fail"
    cp "$S/etc/fstab" "$S/fstab.before"
    remove
    [ "$status" -ne 0 ]
    [[ "$output" == *無法查詢掛載* ]]
    cmp "$S/etc/fstab" "$S/fstab.before"
    [ -L "$H/nas-home" ]
    [ -e "$S/etc/nas-folders.conf" ]
    grep -q "^$S/nas/homes " "$S/mounts"
    grep -q "^$S/nas/share " "$S/mounts"
}

@test "移除:逐一卸載並停 automount,使用中就還原已停的 automount" {
    echo "$S/nas/share" > "$S/busy"
    cp "$S/etc/fstab" "$S/fstab.before"
    remove
    [ "$status" -ne 0 ]
    [[ "$output" == *使用中* ]]
    [[ "$output" == *"$S/nas/share"* ]]
    [ ! -s "$S/lazy" ]
    cmp "$S/etc/fstab" "$S/fstab.before"
    stop_homes="$(grep -nxF "stop $S/nas/homes.automount" "$S/systemctl.log" | head -n 1)"
    stop_share="$(grep -nxF "stop $S/nas/share.mount" "$S/systemctl.log" | head -n 1)"
    start_homes="$(grep -nxF "start $S/nas/homes.automount" "$S/systemctl.log" | tail -n 1)"
    [ "${stop_homes%%:*}" -lt "${stop_share%%:*}" ]
    [ "${stop_share%%:*}" -lt "${start_homes%%:*}" ]
    run grep -qxF "stop $S/nas/share.automount" "$S/systemctl.log"
    [ "$status" -eq 1 ]
}

@test "移除:後面的掛載查詢失敗時還原前面已停的 automount" {
    echo "stop $S/nas/homes.automount" > "$S/fail-after"
    cp "$S/etc/fstab" "$S/fstab.before"
    remove
    [ "$status" -ne 0 ]
    [[ "$output" == *無法查詢掛載* ]]
    grep -qxF "start $S/nas/homes.automount" "$S/systemctl.log"
    cmp "$S/etc/fstab" "$S/fstab.before"
    [ -L "$H/nas-home" ]
    [ -e "$S/etc/nas-folders.conf" ]
}

@test "移除:還原 automount 失敗時警告" {
    echo "$S/nas/share" > "$S/busy"
    touch "$S/start-fail"
    remove
    [ "$status" -ne 0 ]
    [[ "$output" == *使用中* ]]
    [[ "$output" == *無法還原* ]]
    [[ "$output" == *"$S/nas/homes"* ]]
}
