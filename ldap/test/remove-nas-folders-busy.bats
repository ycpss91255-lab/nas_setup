#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"; export S
    export PATH="$S/bin:$PATH"
    mkdir -p "$S/bin" "$S/etc" "$S/nas/homes" "$S/nas/share" /home/alice/work
    : > "$S/busy"; : > "$S/lazy"
    {
        echo "# base"
        echo "# BEGIN nas-folders (managed by install-nas-folders.sh)"
        echo "192.0.2.10:/homes $S/nas/homes nfs4 hard 0 0"
        echo "192.0.2.10:/share $S/nas/share nfs4 hard 0 0"
        echo "# END nas-folders"
    } > "$S/etc/fstab"
    printf '%s\n' "nas 192.0.2.10" "personal homes nas-home" "shared share nas-share" "retired work/old-nas" > "$S/etc/nas-folders.conf"
    printf '%s\n' "$S/nas/homes 192.0.2.10:/homes rw" "$S/nas/share 192.0.2.10:/share rw" > "$S/mounts"
    ln -s "$S/nas/homes/alice" /home/alice/nas-home

    fake findmnt <<'F'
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
    p=="" || $1==p { v["TARGET"]=$1; v["SOURCE"]=$2; v["FSTYPE"]="nfs4"; v["OPTIONS"]=$3
        n=split(c,a,","); l=""; for(i=1;i<=n;i++) l=l (i>1?" ":"") v[a[i]]; print l; f=1 }
    END { exit !f }' "$S/mounts"
F
    fake systemd-escape <<'F'
for a in "$@"; do case "$a" in --suffix=*) x="${a#--suffix=}" ;; /*) p="$a" ;; esac; done
echo "$p.$x"
F
    fake systemctl <<'F'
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

teardown() { rm -rf "$S" /home/alice; }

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
    [ ! -L /home/alice/nas-home ]
    [ ! -e "$S/etc/nas-folders.conf" ]
}

@test "移除:改過對應後留下的舊連結也刪掉" {
    ln -s "$S/nas/homes/alice" /home/alice/work/old-nas
    remove
    [ "$status" -eq 0 ]
    [ ! -L /home/alice/work/old-nas ]
}

@test "移除:舊路徑不是指向 NAS 掛載的連結時保留" {
    ln -s /srv/other /home/alice/work/old-nas
    remove
    [ "$status" -eq 0 ]
    [ -L /home/alice/work/old-nas ]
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
    [ -L /home/alice/nas-home ]
    [ -e "$S/etc/nas-folders.conf" ]
    : > "$S/busy"
    remove
    [ "$status" -eq 0 ]
    [ ! -s "$S/mounts" ]
}
