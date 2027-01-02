#!/usr/bin/env bats
load helper

S=/repo/multi-host/disk-usage.sh
RL=/var/lib/rootless-docker

setup_file() {
    [ -f /.dockerenv ] && [ "$EUID" = 0 ] || skip "只在測試容器以 root 執行"
    start_hosts
    useradd -m -u 4001 du-alice
    useradd -m -u 4002 du-bob
    echo 'du-alice:300000:65536' >> /etc/subuid
    mb() { head -c "$(($1 * 1048576))" /dev/urandom > "$2"; }
    mb 3 /home/du-alice/data
    chown du-alice /home/du-alice/data
    mb 1 /home/du-alice/root-owned
    ln /home/du-alice/data /home/du-alice/hardlink
    mkdir -p "$RL/4001" "$RL/4002" /srv/du /var/tmp/du /var/lib/docker/du /var/lib/rancher/du
    mb 5 "$RL/4001/layer"; chown 300999 "$RL/4001/layer"
    mb 2 "$RL/4002/layer"
    mb 4 /srv/du/alice; chown du-alice /srv/du/alice
    mb 1 /var/tmp/du/sub; chown 300005 /var/tmp/du/sub
    mb 6 /srv/du/gone; chown 5555 /srv/du/gone
    mb 7 /srv/du/system; chown 500 /srv/du/system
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
    ! awk -F '\t' '$1=="DU"{print $2}' <<< "$output" | grep -qxE 'root|500|300005|300999' || false
    grep -qx $'DU-END\t0' <<< "$output"
}

@test "disk-usage:不改任何檔案" {
    snap() { find /home /srv/du /var/tmp/du "$RL" -printf '%p %s %u %m %T@ %C@\n' | sort; }
    before="$(snap)"
    bash "$S" --collect > /dev/null
    [ "$(snap)" = "$before" ]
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
