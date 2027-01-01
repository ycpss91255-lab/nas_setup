#!/usr/bin/env bats

setup() {
    unset H
    S="$(mktemp -d)"; export S
    H="$(mktemp -d /home/rnf-test.XXXXXX)"; export H
    export PATH="$S/bin:$PATH"
    mkdir -p "$S/bin" "$S/etc" "$S/nas/homes" "$S/nas/share"
    : > "$S/busy"; : > "$S/lazy"; : > "$S/masked"; : > "$S/race"; : > "$S/stop-auto-fail"
    printf '%s\n' "$S/nas/homes" "$S/nas/share" > "$S/auto-active"
    echo profile > "$S/etc/pam-profile"; echo hook > "$S/etc/hook"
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
echo "${p//-/\\x2d}.$x"
F
    fake systemctl <<'F'
echo "$*" >> "$S/systemctl.log"
q=0; [ "$1" = is-active ] && [ "$2" = --quiet ] && q=1
cmd="$1"; shift; [ "$q" = 1 ] && shift; [ "${1:-}" = --runtime ] && shift
[ "$cmd" = show ] && u="${!#}" || u="$1"
m="${u%.*}"
m="${m//\\x2d/-}"
has() { grep -qxF "$2" "$S/$1"; }
del() { sed -i "\\#^$2\$#d" "$S/$1"; }
case "$cmd" in
    show)
        has query-fail "$u" 2>/dev/null && exit 1
        if has auto-active "$m"; then echo active; else echo inactive; fi ;;
    is-active)
        has query-fail "$u" 2>/dev/null && exit 1
        has auto-active "$m"; exit $? ;;
    is-enabled)
        has query-fail "$u" 2>/dev/null && exit 1
        if has masked "$u"; then echo masked-runtime; exit 1; fi
        echo static ;;
    mask) [ ! -e "$S/mask-fail" ] || exit 1; echo "$u" >> "$S/masked" ;;
    unmask) ! grep -qxF "$u" "$S/unmask-fail" 2>/dev/null || exit 1; del masked "$u" ;;
    start)
        [ ! -e "$S/start-fail" ] || exit 1
        case "$u" in *.automount) has auto-active "$m" || echo "$m" >> "$S/auto-active" ;; esac ;;
    stop)
        if [ -e "$S/fail-after" ] && [ "stop $u" = "$(cat "$S/fail-after")" ]; then touch "$S/findmnt-fail"; fi
        case "$u" in
            *.mount)
                grep -q "^$m " "$S/mounts" || exit 0
                has busy "$m" && exit 1
                sed -i "\\#^$m #d" "$S/mounts" ;;
            *.automount)
                has stop-auto-fail "$m" && exit 1
                if has auto-active "$m" && has race "$m" && ! has masked "$m.mount"; then
                    grep -q "^$m " "$S/mounts" || echo "$m 192.0.2.10:/x rw" >> "$S/mounts"
                    echo "$m" >> "$S/busy"
                fi
                del auto-active "$m"
                if grep -q "^$m " "$S/mounts"; then
                    has busy "$m" && echo "$m" >> "$S/lazy"
                    sed -i "\\#^$m #d" "$S/mounts"
                fi ;;
        esac ;;
esac
exit 0
F
    fake pam-auth-update <<'F'
echo "$*" >> "$S/pam.log"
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
    [ ! -e "$S/etc/pam-profile" ]
    [ ! -e "$S/etc/hook" ]
    [ ! -s "$S/masked" ]
    [ ! -s "$S/lazy" ]
    [ ! -s "$S/auto-active" ]
    grep -qxF -- '--remove nas-folders' "$S/pam.log"
}

assert_settings_preserved() {
    [ -L "$H/nas-home" ]
    [ -e "$S/etc/nas-folders.conf" ]
    [ -e "$S/etc/pam-profile" ]
    [ -e "$S/etc/hook" ]
    [ ! -e "$S/pam.log" ]
}

@test "移除:conf 還在、fstab 沒有管理段落但 NFS 還掛著時停止,不改設定" {
    echo "# base" > "$S/etc/fstab"
    cp "$S/mounts" "$S/mounts.before"
    remove
    [ "$status" -ne 0 ]
    [[ "$output" == *設定都沒有改* ]]
    [[ "$output" == *"$S/nas/homes"* ]]
    assert_settings_preserved
    [ "$(cat "$S/etc/fstab")" = "# base" ]
    cmp "$S/mounts" "$S/mounts.before"
}

@test "移除:conf 還在、fstab 沒有管理段落且查詢掛載失敗時停止,不改設定" {
    echo "# base" > "$S/etc/fstab"
    cp "$S/mounts" "$S/mounts.before"
    touch "$S/findmnt-fail"
    remove
    [ "$status" -ne 0 ]
    [[ "$output" == *無法查詢掛載* ]]
    assert_settings_preserved
    [ "$(cat "$S/etc/fstab")" = "# base" ]
    cmp "$S/mounts" "$S/mounts.before"
}

@test "移除:conf 還在、fstab 不存在且沒有掛載時停止,不改設定" {
    rm "$S/etc/fstab"
    : > "$S/mounts"
    remove
    [ "$status" -ne 0 ]
    [[ "$output" == *無法讀取* ]]
    assert_settings_preserved
    [ ! -e "$S/etc/fstab" ]
    [ ! -s "$S/mounts" ]
}

@test "移除:conf 還在、fstab 沒有管理段落且沒有 NFS 掛載時照常移除" {
    echo "# base" > "$S/etc/fstab"
    : > "$S/mounts"
    remove
    [ "$status" -eq 0 ]
    [ "$(cat "$S/etc/fstab")" = "# base" ]
    [ ! -L "$H/nas-home" ]
    [ ! -e "$S/etc/nas-folders.conf" ]
    [ ! -e "$S/etc/pam-profile" ]
    [ ! -e "$S/etc/hook" ]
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
    [ -e "$S/etc/pam-profile" ]
    [ -e "$S/etc/hook" ]
    [ ! -e "$S/pam.log" ]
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

@test "移除:查詢 automount 狀態失敗時停止並還原,不改設定" {
    echo "$S/nas/share.automount" > "$S/query-fail"
    cp "$S/etc/fstab" "$S/fstab.before"
    remove
    [ "$status" -ne 0 ]
    [[ "$output" == *無法查詢* ]]
    grep -qxF "$S/nas/homes" "$S/auto-active"
    grep -qxF "$S/nas/share" "$S/auto-active"
    grep -q "^$S/nas/share " "$S/mounts"
    run grep -qxF "mask --runtime $S/nas/share.mount" "$S/systemctl.log"
    [ "$status" -eq 1 ]
    run grep -qF "stop $S/nas/share" "$S/systemctl.log"
    [ "$status" -eq 1 ]
    [ ! -s "$S/masked" ]
    cmp "$S/etc/fstab" "$S/fstab.before"
    [ -e "$S/etc/pam-profile" ]
    [ -e "$S/etc/hook" ]
    [ ! -e "$S/pam.log" ]
}

@test "移除:使用中時還原 automount,不 lazy 卸載、不留 mask" {
    echo "$S/nas/share" > "$S/busy"
    cp "$S/etc/fstab" "$S/fstab.before"
    remove
    [ "$status" -ne 0 ]
    [[ "$output" == *使用中*"$S/nas/share"* ]]
    [ ! -s "$S/lazy" ]
    grep -q "^$S/nas/share " "$S/mounts"
    grep -qxF "$S/nas/homes" "$S/auto-active"
    grep -qxF "$S/nas/share" "$S/auto-active"
    [ ! -s "$S/masked" ]
    cmp "$S/etc/fstab" "$S/fstab.before"
    [ -e "$S/etc/pam-profile" ]
    [ -e "$S/etc/hook" ]
    [ ! -e "$S/pam.log" ]
}

@test "移除:確認卸載後 automount 又觸發掛載時,不會 lazy 卸載" {
    echo "$S/nas/share" > "$S/race"
    remove
    [ "$status" -eq 0 ]
    [ ! -s "$S/lazy" ]
    [ ! -s "$S/mounts" ]
    [ ! -s "$S/auto-active" ]
    [ ! -s "$S/masked" ]
    [ "$(cat "$S/etc/fstab")" = "# base" ]
    [ ! -L "$H/nas-home" ]
    [ ! -e "$S/etc/nas-folders.conf" ]
    [ ! -e "$S/etc/pam-profile" ]
    [ ! -e "$S/etc/hook" ]
    grep -qxF -- '--remove nas-folders' "$S/pam.log"
}

@test "移除:原本沒掛載,停 automount 前又被觸發掛載時,不會 lazy 卸載" {
    echo "$S/nas/share" > "$S/race"
    sed -i "\\#^$S/nas/share #d" "$S/mounts"
    remove
    [ "$status" -eq 0 ]
    [ ! -s "$S/lazy" ]
    [ ! -s "$S/mounts" ]
    [ ! -s "$S/auto-active" ]
    [ ! -s "$S/masked" ]
    [ "$(cat "$S/etc/fstab")" = "# base" ]
    [ ! -L "$H/nas-home" ]
    [ ! -e "$S/etc/nas-folders.conf" ]
    [ ! -e "$S/etc/pam-profile" ]
    [ ! -e "$S/etc/hook" ]
    grep -qxF -- '--remove nas-folders' "$S/pam.log"
}

@test "移除:停 automount 失敗時停止並還原,不改設定" {
    echo "$S/nas/share" > "$S/stop-auto-fail"
    cp "$S/etc/fstab" "$S/fstab.before"
    remove
    [ "$status" -ne 0 ]
    grep -qxF "$S/nas/homes" "$S/auto-active"
    [ ! -s "$S/masked" ]
    cmp "$S/etc/fstab" "$S/fstab.before"
    [ -e "$S/etc/pam-profile" ]
    [ -e "$S/etc/nas-folders.conf" ]
}

@test "移除:暫時停用掛載失敗時停止,不改設定" {
    touch "$S/mask-fail"
    cp "$S/etc/fstab" "$S/fstab.before"
    remove
    [ "$status" -ne 0 ]
    [ ! -s "$S/lazy" ]
    grep -qxF "$S/nas/homes" "$S/auto-active"
    grep -qxF "$S/nas/share" "$S/auto-active"
    cmp "$S/etc/fstab" "$S/fstab.before"
    [ -e "$S/etc/pam-profile" ]
    run grep -qF "unmask --runtime" "$S/systemctl.log"
    [ "$status" -eq 1 ]
}

@test "移除:使用中時不啟動原本沒啟用的 automount" {
    echo "$S/nas/share" > "$S/busy"
    echo "$S/nas/share" > "$S/auto-active"
    remove
    [ "$status" -ne 0 ]
    [[ "$output" == *使用中*"$S/nas/share"* ]]
    run grep -qxF "start $S/nas/homes.automount" "$S/systemctl.log"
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

@test "移除:卸載 .mount 不另外加逾時" {
    fake timeout <<'F'
touch "$S/timeout-used"
exit 124
F
    remove
    [ "$status" -eq 0 ]
    [ ! -e "$S/timeout-used" ]
    [ ! -s "$S/mounts" ]
}

@test "移除:原本就有的 runtime 遮罩不解除" {
    echo "$S/nas/homes.mount" > "$S/masked"
    remove
    [ "$status" -eq 0 ]
    grep -qxF "$S/nas/homes.mount" "$S/masked"
    run grep -qF "unmask --runtime $S/nas/homes.mount" "$S/systemctl.log"
    [ "$status" -eq 1 ]
    [ "$(cat "$S/etc/fstab")" = "# base" ]
}

@test "移除:查詢掛載失敗時不解除原本就有的遮罩" {
    echo "$S/nas/homes.mount" > "$S/masked"
    touch "$S/findmnt-fail"
    remove
    [ "$status" -ne 0 ]
    grep -qxF "$S/nas/homes.mount" "$S/masked"
    run grep -qF "unmask --runtime $S/nas/homes.mount" "$S/systemctl.log"
    [ "$status" -eq 1 ]
}

@test "移除:使用中且解除遮罩失敗時另外警告並附手動指令" {
    echo "$S/nas/share" > "$S/busy"
    echo "$S/nas/share.mount" > "$S/unmask-fail"
    remove
    [ "$status" -ne 0 ]
    [[ "$output" == *使用中* ]]
    [[ "$output" == *"systemctl unmask --runtime $S/nas/share.mount"* ]]
}

@test "移除:掛載點名稱有連字號時,警告裡的手動 unmask 指令可直接複製執行" {
    sed -i "/^# END nas-folders/i 192.0.2.10:/lab-share $S/nas/lab-share nfs4 hard 0 0" "$S/etc/fstab"
    mkdir "$S/nas/lab-share"
    echo "$S/nas/lab-share 192.0.2.10:/lab-share rw" >> "$S/mounts"
    echo "$S/nas/lab-share" >> "$S/auto-active"
    echo "$S/nas/lab-share" >> "$S/busy"
    u="$S/nas/lab\\x2dshare.mount"
    echo "$u" > "$S/unmask-fail"
    remove
    [ "$status" -ne 0 ]
    [[ "$output" == *使用中* ]]
    cmd="$(echo "$output" | grep -o 'systemctl unmask --runtime .*')"
    : > "$S/systemctl.log"
    rm -f "$S/unmask-fail"
    bash -c "$cmd"
    grep -qxF "unmask --runtime $u" "$S/systemctl.log"
}

@test "移除:掛載點名稱有連字號且還原 automount 失敗時,警告裡的手動 start 指令可直接複製執行" {
    sed -i "/^192\.0\.2\.10:\/share /i 192.0.2.10:/lab-share $S/nas/lab-share nfs4 hard 0 0" "$S/etc/fstab"
    mkdir "$S/nas/lab-share"
    echo "$S/nas/lab-share 192.0.2.10:/lab-share rw" >> "$S/mounts"
    echo "$S/nas/lab-share" >> "$S/auto-active"
    echo "$S/nas/share" > "$S/busy"
    touch "$S/start-fail"
    u="$S/nas/lab\\x2dshare.automount"
    remove
    [ "$status" -ne 0 ]
    [[ "$output" == *使用中*"$S/nas/share"* ]]
    grep -qxF "start $u" "$S/systemctl.log"
    cmd="$(printf '%s\n' "$output" | grep -o 'systemctl start .*' | grep -F lab)"
    : > "$S/systemctl.log"
    rm "$S/start-fail"
    bash -c "$cmd"
    grep -qxF "start $u" "$S/systemctl.log"
}

@test "移除:查詢 .mount 啟用狀態失敗時停止並還原,不解除原本就有的遮罩" {
    echo "$S/nas/share.mount" > "$S/query-fail"
    echo "$S/nas/share.mount" > "$S/masked"
    cp "$S/etc/fstab" "$S/fstab.before"
    remove
    [ "$status" -ne 0 ]
    [[ "$output" == *無法查詢* ]]
    grep -qxF "$S/nas/share.mount" "$S/masked"
    run grep -qxF "mask --runtime $S/nas/share.mount" "$S/systemctl.log"
    [ "$status" -eq 1 ]
    run grep -qxF "unmask --runtime $S/nas/share.mount" "$S/systemctl.log"
    [ "$status" -eq 1 ]
    run grep -qF "stop $S/nas/share" "$S/systemctl.log"
    [ "$status" -eq 1 ]
    grep -qxF "$S/nas/homes" "$S/auto-active"
    grep -qxF "$S/nas/share" "$S/auto-active"
    cmp "$S/etc/fstab" "$S/fstab.before"
    [ -e "$S/etc/pam-profile" ]
    [ -e "$S/etc/hook" ]
    [ ! -e "$S/pam.log" ]
}
