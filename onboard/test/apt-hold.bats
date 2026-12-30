#!/usr/bin/env bats

load helper

setup() {
    common_setup
    dir=/etc/apt/apt.conf.d
    f="$dir/99zz-lab-auto-upgrades"
    orig="$dir/.99zz-lab-auto-upgrades.onboard-orig"
    absent="$dir/.99zz-lab-auto-upgrades.onboard-absent"
    mkdir -p "$dir"
    rm -f "$f" "$orig" "$absent"
    cat > "$T/expected" <<'CONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Package-Blacklist {
    "nvidia-";
    "libnvidia-";
    "xserver-xorg-video-nvidia";
    "cuda";
    "linux-";
    "docker";
    "containerd";
};
CONF
    setup_done
}
teardown() { setup_ok || return 0; rm -f "$f" "$orig" "$absent"; common_teardown; }
s() { bash /repo/onboard/apt-hold.sh "$@"; }

@test "apt-hold:新建設定檔時權限為 0644 並留下空白標記" {
    s here
    cmp "$T/expected" "$f"
    [ "$(stat -c %a "$f")" = 644 ]
    [ -f "$absent" ]
    [ ! -s "$absent" ]
    [ ! -e "$orig" ]
}

@test "apt-hold:重跑時不改檔也不備份" {
    s here
    touch -d @1000000000 "$f"
    s here
    [ "$(stat -c %Y "$f")" = 1000000000 ]
    [ ! -e "$orig" ]
    [ -f "$absent" ]
}

@test "apt-hold:check 確認內容與權限,多一個換行或權限錯誤都失敗" {
    s here
    run s check
    [ "$status" -eq 0 ]
    [ -n "$output" ]
    chmod 600 "$f"
    run s check
    [ "$status" -eq 1 ]
    [ -n "$output" ]
    chmod 644 "$f"
    printf '\n' >> "$f"
    run s check
    [ "$status" -eq 1 ]
    [ -n "$output" ]
}

@test "apt-hold:內容相同但權限錯誤時 here 修正權限並備份原檔" {
    cp "$T/expected" "$f"
    chmod 600 "$f"
    s here
    [ "$(stat -c %a "$f")" = 644 ]
    [ "$(stat -c %a "$orig")" = 600 ]
    s check
    s remove
    [ "$(stat -c %a "$f")" = 600 ]
}

@test "apt-hold:check 找不到設定檔時失敗" {
    run s check
    [ "$status" -eq 1 ]
    [ -n "$output" ]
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
    chmod 644 "$f"
    s here
    [ ! -e "$orig" ]
    [ ! -e "$absent" ]
    s remove
    cmp "$T/expected" "$f"
}

@test "apt-hold:--dry-run 不寫入檔案也不移除設定" {
    s here --dry-run
    [ ! -e "$f" ]
    [ ! -e "$orig" ]
    [ ! -e "$absent" ]
    s here
    s remove --dry-run
    cmp "$T/expected" "$f"
    [ -f "$absent" ]
}
