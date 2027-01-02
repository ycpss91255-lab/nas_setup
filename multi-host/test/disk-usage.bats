#!/usr/bin/env bats
load helper

S=/repo/multi-host/disk-usage.sh
RL=/var/lib/rootless-docker

setup_file() {
    [ -f /.dockerenv ] && [ "$EUID" = 0 ] || skip "只在測試容器以 root 執行"
    start_hosts
    useradd -m -u 4001 du-alice
    useradd -m -u 4002 du-bob
    echo 'du-alice:40000:1000' >> /etc/subuid
    mb() { head -c "$(($1 * 1048576))" /dev/urandom > "$2"; }
    mb 3 /home/du-alice/data
    chown du-alice /home/du-alice/data
    mb 1 /home/du-alice/root-owned
    ln /home/du-alice/data /home/du-alice/hardlink
    mkdir -p "$RL/4001" "$RL/4002" /srv/du /var/tmp/du /var/lib/docker/du /var/lib/rancher/du
    mb 5 "$RL/4001/layer"; chown 40999 "$RL/4001/layer"
    mb 2 "$RL/4002/layer"
    mb 4 /srv/du/alice; chown du-alice /srv/du/alice
    mb 1 /var/tmp/du/sub; chown 40005 /var/tmp/du/sub
    mb 6 /srv/du/gone; chown 5555 /srv/du/gone
    mb 7 /srv/du/system; chown 500 /srv/du/system
    : > /srv/du/empty; chown 5556 /srv/du/empty
    mb 8 /var/lib/docker/du/layer; chown du-bob /var/lib/docker/du/layer
    mb 8 /var/lib/rancher/du/layer; chown du-bob /var/lib/rancher/du/layer
}

teardown_file() {
    [ -f /.dockerenv ] && [ "$EUID" = 0 ] || return 0
    userdel -r du-alice; userdel -r du-bob
    sed -i '/^du-alice:/d' /etc/subuid
    rm -rf "$RL" /srv/du /var/tmp/du /var/lib/docker/du /var/lib/rancher/du
    stop_hosts
}

mib() { awk -F '\t' -v u="$1" -v f="$2" '$1=="DU" && $2==u {printf "%d\n", $f/1048576}' <<< "$output"; }

@test "disk-usage:家目錄、rootless、其他分開歸屬，硬連結只算一次" {
    run bash "$S" --collect
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(mib du-alice 3)" = 4 ]
    [ "$(mib du-alice 4)" = 5 ]
    [ "$(mib du-alice 5)" = 5 ]
    [ "$(mib du-bob 4)" = 2 ]
    [ "$(mib du-bob 5)" = 0 ]
    [ "$(mib 5555 5)" = 6 ]
    ! awk -F '\t' '$1=="DU"{print $2}' <<< "$output" | grep -qxE 'root|500|40005|40999' || false
    grep -qx $'DU-END\t0' <<< "$output"
}

@test "disk-usage:不改任何檔案" {
    snap() { find /home /srv/du /var/tmp/du "$RL" -printf '%p %s %u %m %T@ %C@\n' | sort; }
    before="$(snap)"
    bash "$S" --collect > /dev/null
    [ "$(snap)" = "$before" ]
}

fake_findmnt() {
    mkdir -p "$T/bin"
    printf '#!/bin/bash\n%s\nexec %q "$@"\n' "$1" "$(command -v findmnt)" > "$T/bin/findmnt"
    chmod 755 "$T/bin/findmnt"
}

@test "disk-usage:網路檔案系統上的家目錄不算" {
    fake_findmnt '[[ " $* " != *" -T /home/du-alice "* ]] || { echo nfs4; exit 0; }'
    PATH="$T/bin:$PATH" run bash "$S" --collect
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(mib du-alice 3)" = 0 ]
    [ "$(mib du-alice 4)" = 5 ]
}

@test "disk-usage:排除目錄底下另掛的磁碟不算" {
    fake_findmnt '[[ " $* " != *MAJ:MIN* ]] || { "'"$(command -v findmnt)"'" "$@"; echo "250:1 / ext4 /var/lib/docker/du"; exit 0; }'
    PATH="$T/bin:$PATH" run bash "$S" --collect
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(mib du-bob 5)" = 0 ]
}

@test "disk-usage:家目錄是其他本機目錄的 bind mount 時不重複算來源" {
    dev="$(findmnt -n -o MAJ:MIN /)"
    fake_findmnt '[[ " $* " != *MAJ:MIN* ]] || { "'"$(command -v findmnt)"'" "$@"; echo "'"$dev"' /srv/du ext4 /home/du-alice"; exit 0; }'
    PATH="$T/bin:$PATH" run bash "$S" --collect
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(mib du-alice 5)" = 1 ]
}

@test "disk-usage:另掛在家目錄底下的本機磁碟會另外掃描" {
    mkdir /home/du-bob/disk
    fake_findmnt '[[ " $* " != *MAJ:MIN* ]] || { "'"$(command -v findmnt)"'" "$@"; echo "250:2 / ext4 /home/du-bob/disk"; exit 0; }'
    printf '#!/bin/bash\necho "$1" >> %q\nexec %q "$@"\n' "$T/finds" "$(command -v find)" > "$T/bin/find"
    chmod 755 "$T/bin/find"
    PATH="$T/bin:$PATH" run bash "$S" --collect
    rmdir /home/du-bob/disk
    [ "$status" -eq 0 ]
    [ "$(grep -cx /home/du-bob/disk "$T/finds")" = 1 ]
}

@test "disk-usage:rootless 目錄查不到檔案系統時不回報成功" {
    fake_findmnt '[[ " $* " != *" -T /var/lib/rootless-docker/4001 "* ]] || exit 1'
    PATH="$T/bin:$PATH" run bash "$S" --collect
    [ "$status" -ne 0 ]
    [[ $output != *DU-END* ]]
}

@test "disk-usage:整個 /home 是 bind mount 時不重複算來源" {
    dev="$(findmnt -n -o MAJ:MIN /)"
    fake_findmnt '[[ " $* " != *MAJ:MIN* ]] || { "'"$(command -v findmnt)"'" "$@"; echo "'"$dev"' /srv/du ext4 /home"; exit 0; }'
    PATH="$T/bin:$PATH" run bash "$S" --collect
    [ "$status" -eq 0 ]
    [ "$(mib du-alice 5)" = 1 ]
}

@test "disk-usage:家目錄裡的 bind mount 不算在家目錄(由來源那邊算)" {
    mkdir /home/du-bob/project
    head -c 3145728 /dev/urandom > /home/du-bob/project/data
    chown du-bob /home/du-bob/project/data
    fake_findmnt '[[ " $* " != *MAJ:MIN* ]] || { "'"$(command -v findmnt)"'" "$@"; echo "250:3 /project ext4 /home/du-bob/project"; exit 0; }'
    PATH="$T/bin:$PATH" run bash "$S" --collect
    rm -rf /home/du-bob/project
    [ "$status" -eq 0 ]
    [ "$(mib du-bob 3)" = 0 ]
}

@test "disk-usage:單一 rootless 目錄是 bind mount 時不重複算來源" {
    dev="$(findmnt -n -o MAJ:MIN /)"
    fake_findmnt '[[ " $* " != *MAJ:MIN* ]] || { "'"$(command -v findmnt)"'" "$@"; echo "'"$dev"' /srv/du ext4 /var/lib/rootless-docker/4001"; exit 0; }'
    PATH="$T/bin:$PATH" run bash "$S" --collect
    [ "$status" -eq 0 ]
    [ "$(mib du-alice 5)" = 1 ]
}

@test "disk-usage:同一顆磁碟掛兩處時只掃一次" {
    mkdir /home/du-bob/disk
    fake_findmnt '[[ " $* " != *MAJ:MIN* ]] || { "'"$(command -v findmnt)"'" "$@"; echo "250:4 / ext4 /srv/du"; echo "250:4 / ext4 /home/du-bob/disk"; exit 0; }'
    printf '#!/bin/bash\necho "$1" >> %q\nexec %q "$@"\n' "$T/finds" "$(command -v find)" > "$T/bin/find"
    chmod 755 "$T/bin/find"
    PATH="$T/bin:$PATH" run bash "$S" --collect
    rmdir /home/du-bob/disk
    [ "$status" -eq 0 ]
    [ "$(grep -cxE '/srv/du|/home/du-bob/disk' "$T/finds")" = 1 ]
}

@test "disk-usage:掛載清單或彙整失敗時不回報成功" {
    fake_findmnt '[[ " $* " != *MAJ:MIN* ]] || exit 1'
    PATH="$T/bin:$PATH" run bash "$S" --collect
    [ "$status" -ne 0 ]
    [[ $output != *DU-END* ]]
    rm "$T/bin/findmnt"
    printf '#!/bin/bash\nexit 137\n' > "$T/bin/awk"
    chmod 755 "$T/bin/awk"
    PATH="$T/bin:$PATH" run bash "$S" --collect
    [ "$status" -ne 0 ]
    [[ $output != *DU-END* ]]
}

du_cli() {
    local lang="$1"; shift
    run env LANG="$lang" LC_ALL= LC_MESSAGES= LANGUAGE= XDG_STATE_HOME="$T/state" timeout -k 4 50 setsid --wait bash "$S" "$@"
    printf '%s\n' "$output"
}

@test "disk-usage:彙整多台成一張表，中文系統顯示中文，不留記錄檔" {
    du_cli zh_TW.UTF-8 --hosts node1,node2 --password-file "$LAB/password"
    [ "$status" -eq 0 ]
    [[ $output == *主機*使用者*家目錄*其他*合計* ]]
    grep -Eq '^node1 +du-alice +4\.0MiB +5\.0MiB +5\.0MiB +14MiB' <<< "$output"
    grep -Eq '^node2 +du-alice ' <<< "$output"
    grep -Eq '^du-alice +28MiB' <<< "$output"
    [[ $output != *DU-END* ]]
    ! grep -q '5556' <<< "$output" || false
    [ -z "$(find "$T/state" -name '*.log' 2>/dev/null)" ]
}

@test "disk-usage:其他語言顯示英文，--lang 優先" {
    du_cli ja_JP.UTF-8 --hosts node1 --password-file "$LAB/password"
    [ "$status" -eq 0 ]
    [[ $output == *Host*User*Home*Other*Total* ]]
    [[ $output != *使用者* ]]
    du_cli C --lang zh --hosts node1 --password-file "$LAB/password"
    [[ $output == *使用者* ]]
}

@test "disk-usage:連不上的主機明列為失敗，不顯示成 0，其他主機照常列出" {
    du_cli C --hosts offline,node1 --password-file "$LAB/password"
    [ "$status" -ne 0 ]
    grep -Eq '^node1 +du-alice ' <<< "$output"
    ! grep -Eq '^offline +du-' <<< "$output" || false
    [[ $output == *"Not collected: offline"* ]]
}

@test "disk-usage:沒給主機時顯示用法" {
    du_cli C
    [ "$status" -ne 0 ]
    [[ $output == *Usage* ]]
}
