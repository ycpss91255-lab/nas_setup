#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"; export S
    export PATH="$S/bin:$PATH"
    mkdir -p "$S/bin" "$S/etc" "$S/nas"
    : > "$S/mounts"; : > "$S/busy"; : > "$S/calls"; : > "$S/lazy"
    printf '# base\n' > "$S/etc/fstab"; : > "$S/fstab-bad"

    fake findmnt <<'F'
cols=TARGET,SOURCE; path=""; verify=0
while [ $# -gt 0 ]; do
    case "$1" in
        --verify) verify=1 ;;
        -o) cols="$2"; shift ;;
        --tab-file) tab="$2"; shift ;;
        -t) shift ;;
        /*) path="$1" ;;
    esac
    shift
done
[ "$verify" = 0 ] || { ! grep -qf "$S/fstab-bad" "$tab"; exit; }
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
echo "$*" >> "$S/calls"
[ "$1" = stop ] || exit 0
shift; rc=0
for u in "$@"; do
    case "$u" in
        *.automount)
            m="${u%.automount}"
            grep -qx "$m" "$S/busy" && grep -q "^$m " "$S/mounts" && echo "$m" >> "$S/lazy"
            sed -i "\\#^$m #d" "$S/mounts" ;;
        *.mount)
            m="${u%.mount}"
            if grep -qx "$m" "$S/busy"; then rc=1; else sed -i "\\#^$m #d" "$S/mounts"; fi ;;
    esac
done
exit $rc
F
    fake umount <<'F'
l=0; [ "$1" = -l ] && { l=1; shift; }
if grep -qx "$1" "$S/busy"; then [ "$l" = 1 ] || exit 32; echo "$1" >> "$S/lazy"; fi
sed -i "\\#^$1 #d" "$S/mounts"
F
    fake timeout <<'F'
case "$*" in *"/dev/tcp/"*) exit 0 ;; esac
shift; exec "$@"
F
    fake stat <<'F'
m="${1%/.}"
grep -q "^$m " "$S/mounts" && exit 0
line="$(awk -v m="$m" '$2==m{print $2, $1}' "$S/etc/fstab")"
[ -n "$line" ] || exit 1
echo "$line rw,addr=${SERVER_ADDR:-192.0.2.20}" >> "$S/mounts"
F
}

teardown() { rm -rf "$S"; }

fake() { { echo '#!/bin/bash'; cat; } > "$S/bin/$1"; chmod +x "$S/bin/$1"; }

refute() { if "$@"; then return 1; fi; }

old_fstab() {
    {
        echo "# BEGIN nas-folders (managed by install-nas-folders.sh)"
        for f in "$@"; do echo "192.0.2.10:/$f $S/nas/$f nfs4 hard 0 0"; done
        echo "# END nas-folders"
    } >> "$S/etc/fstab"
}
mounted() { mkdir -p "$S/nas/$1"; echo "$S/nas/$1 $2 rw,addr=${3:-192.0.2.10}" >> "$S/mounts"; }

apply_remove() {
    run bash -c '
        source /repo/ldap/install-nas-folders.sh
        FSTAB="$S/etc/fstab"; CONF="$S/etc/nas-folders.conf"; MNT_BASE="$S/nas"; CONFLICT_SH=true
        apt_q() { :; }; write_hook() { :; }; write_pam() { :; }
        install_tool --from-deploy --yes --nas 192.0.2.10 --shared homes:nas-homes --remove-shared "$1"' _ "$1"
}

symlink_fstab() {
    mkdir "$S/real"
    mv "$S/etc/fstab" "$S/real/fstab"
    ln -s "$S/real/fstab" "$S/etc/fstab"
    cp "$S/real/fstab" "$S/before"
}

apply() {
    run bash -c '
        source /repo/ldap/install-nas-folders.sh
        FSTAB="$S/etc/fstab"; CONF="$S/etc/nas-folders.conf"; MNT_BASE="$S/nas"; CONFLICT_SH=true
        apt_q() { :; }; write_hook() { :; }; write_pam() { :; }
        nas="$1"; shift; args=()
        for f in "$@"; do args+=(--shared "$f:nas-$f"); done
        install_tool --from-deploy --yes --nas "$nas" "${args[@]}"' _ "$@"
}

@test "NAS 位址改變:舊掛載沒人用時,換成新位址" {
    old_fstab homes; mounted homes 192.0.2.10:/homes
    apply 192.0.2.20 homes
    echo "$output"; cat "$S/mounts"
    [ "$status" -eq 0 ]
    grep -q "^$S/nas/homes 192.0.2.20:/homes " "$S/mounts"
}

@test "NAS 位址改變:舊掛載使用中時算失敗,而且不強制卸載" {
    old_fstab homes; mounted homes 192.0.2.10:/homes
    echo "$S/nas/homes" > "$S/busy"
    apply 192.0.2.20 homes
    echo "$output"; cat "$S/mounts"
    [ "$status" -ne 0 ]
    [[ "$output" == *使用中*192.0.2.10:/homes* ]]
    [[ "$output" != *"掛載成功:$S/nas/homes"* ]]
    [ ! -s "$S/lazy" ]
    grep -q "^$S/nas/homes 192.0.2.10:/homes " "$S/mounts"
    grep -q "^192.0.2.20:/homes " "$S/etc/fstab"
}

@test "使用中失敗後重跑:fstab 已是新位址,仍要認出舊掛載" {
    old_fstab homes; mounted homes 192.0.2.10:/homes
    echo "$S/nas/homes" > "$S/busy"
    apply 192.0.2.20 homes
    apply 192.0.2.20 homes
    [ "$status" -ne 0 ]
    : > "$S/busy"
    apply 192.0.2.20 homes
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q "^$S/nas/homes 192.0.2.20:/homes " "$S/mounts"
}

@test "用主機名稱設定、名稱改指到新 IP:連著舊 IP 的掛載要重掛" {
    fake getent <<'F'
[ "$1" = ahosts ] && echo "192.0.2.20 STREAM nas.example.com"
F
    old_fstab homes; mounted homes nas.example.com:/homes 192.0.2.10
    apply nas.example.com homes
    echo "$output"; cat "$S/mounts"
    [ "$status" -eq 0 ]
    grep -q "addr=192.0.2.20" "$S/mounts"
}

@test "來源沒變的掛載不動它(使用中也算成功)" {
    old_fstab homes; mounted homes 192.0.2.10:/homes
    echo "$S/nas/homes" > "$S/busy"
    apply 192.0.2.10 homes
    echo "$output"
    [ "$status" -eq 0 ]
    refute grep -q '^stop' "$S/calls"
}

@test "不再使用的掛載:沒人用就停用並移除目錄" {
    old_fstab homes data; mounted homes 192.0.2.10:/homes; mounted data 192.0.2.10:/data
    apply 192.0.2.10 homes
    echo "$output"
    [ "$status" -eq 0 ]
    refute grep -q "/data " "$S/mounts"
    [ ! -d "$S/nas/data" ]
}

@test "不再使用的掛載:使用中時算失敗,不強制卸載,重跑也認得出來" {
    old_fstab homes data; mounted homes 192.0.2.10:/homes; mounted data 192.0.2.10:/data
    echo "$S/nas/data" > "$S/busy"
    for _ in 1 2; do
        apply 192.0.2.10 homes
        echo "$output"
        [ "$status" -ne 0 ]
        [[ "$output" == *使用中*"$S/nas/data"* ]] || [[ "$output" == *"$S/nas/data"*使用中* ]]
        [ ! -s "$S/lazy" ]
        grep -q "/data " "$S/mounts"
    done
}

@test "新的 fstab 檢查不過時不寫入,並停止" {
    old_fstab homes; mounted homes 192.0.2.10:/homes
    cp "$S/etc/fstab" "$S/before"
    printf 'nas 192.0.2.10\nshared homes nas-homes\n' > "$S/etc/nas-folders.conf"
    cp "$S/etc/nas-folders.conf" "$S/conf-before"
    echo "192.0.2.20:/homes" > "$S/fstab-bad"
    apply 192.0.2.20 homes
    echo "$output"
    [ "$status" -ne 0 ]
    cmp "$S/etc/fstab" "$S/before"
    cmp "$S/etc/nas-folders.conf" "$S/conf-before"
    [ "$(ls "$S/etc" | grep -c fstab)" -eq 2 ]
    grep -q "192.0.2.10:/homes" "$S/mounts"
}

@test "fstab 已更新、systemctl 失敗時,nas-folders 設定也是新的" {
    old_fstab homes data; mounted homes 192.0.2.10:/homes; mounted data 192.0.2.10:/data
    printf 'nas 192.0.2.10\nshared homes nas-homes\nshared data nas-data\n' > "$S/etc/nas-folders.conf"
    mv "$S/bin/systemctl" "$S/bin/systemctl-ok"
    fake systemctl <<'F'
[ "$1" != daemon-reload ] || exit 1
exec "$S/bin/systemctl-ok" "$@"
F
    apply_remove data
    echo "$output"
    [ "$status" -ne 0 ]
    run grep -c '/data ' "$S/etc/fstab"
    [ "$output" = 0 ]
    grep -qx 'retired nas-data' "$S/etc/nas-folders.conf"
    grep -qx 'shared homes nas-homes' "$S/etc/nas-folders.conf"
}

@test "原本的 fstab 就有別的問題時只警告" {
    echo "UUID=missing /data ext4 defaults 0 2" >> "$S/etc/fstab"
    echo "UUID=missing" > "$S/fstab-bad"
    apply 192.0.2.20 homes
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *警告*fstab* ]]
    grep -q "^192.0.2.20:/homes " "$S/etc/fstab"
}

@test "fstab 是符號連結時,保留連結和真檔權限,以一般檔案備份原內容" {
    symlink_fstab
    chmod 640 "$S/real/fstab"
    apply 192.0.2.20 homes
    echo "$output"
    [ "$status" -eq 0 ]
    [ -L "$S/etc/fstab" ]
    [ "$S/etc/fstab" -ef "$S/real/fstab" ]
    grep -Fxq '# base' "$S/real/fstab"
    grep -Fq "192.0.2.20:/homes $S/nas/homes nfs4 " "$S/real/fstab"
    [ "$(/usr/bin/stat -c %a "$S/real/fstab")" = 640 ]
    [ -f "$S/etc/fstab.bak-nas-folders" ]
    [ ! -L "$S/etc/fstab.bak-nas-folders" ]
    cmp "$S/etc/fstab.bak-nas-folders" "$S/before"
}

@test "fstab 是符號連結且新內容檢查不過時,停止並保留連結和真檔,清除暫存檔" {
    symlink_fstab
    echo "192.0.2.20:/homes" > "$S/fstab-bad"
    apply 192.0.2.20 homes
    echo "$output"
    [ "$status" -ne 0 ]
    [ -L "$S/etc/fstab" ]
    [ "$S/etc/fstab" -ef "$S/real/fstab" ]
    cmp "$S/real/fstab" "$S/before"
    [ -z "$(find "$S/real" "$S/etc" -name '*.new.*' -print -quit)" ]
    [ ! -s "$S/mounts" ]
}

@test "寫入 fstab 途中失敗時,原檔保持完整" {
    old_fstab homes
    cp "$S/etc/fstab" "$S/before"
    fake mv <<'F'
if [ "${!#}" = "$S/etc/fstab" ]; then
    printf '%s\n' "${@: -2:1}" > "$S/mv-source"
    exit 1
fi
exec /bin/mv "$@"
F
    fake cat <<'F'
[ /proc/self/fd/1 -ef "$S/etc/fstab" ] && exit 1
exec /bin/cat "$@"
F
    apply 192.0.2.20 homes
    echo "$output"
    [ "$status" -ne 0 ]
    cmp "$S/etc/fstab" "$S/before"
    read -r src < "$S/mv-source"
    [ "$(dirname -- "$src")" -ef "$S/etc" ]
}

@test "更新 fstab 後權限不變" {
    chown 65534:65534 "$S/etc/fstab"
    chmod 640 "$S/etc/fstab"
    apply 192.0.2.20 homes
    [ "$status" -eq 0 ]
    [ "$(/usr/bin/stat -c %u:%g:%a "$S/etc/fstab")" = 65534:65534:640 ]
}
