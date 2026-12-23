#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"; export S
    export PATH="$S:$PATH"
    printf '#!/bin/bash\nexit 0\n' | tee "$S/rsyslogd" "$S/logger" > "$S/systemctl"
    cat > "$S/timedatectl" <<'F'
#!/bin/bash
echo "$*" >> "$S/calls"
case "$*" in
    *Timezone*) echo Asia/Taipei ;;
    *NTPSynchronized*) [ "$SYNC" = none ] && exit 1; echo "$SYNC" ;;
esac
F
    chmod +x "$S"/*
    mkdir -p /etc/rsyslog.d
}

teardown() { rm -rf "$S"; rm -f /etc/rsyslog.d/90-nas-syslog.conf; }

install_with() { export SYNC="$1"; run bash /repo/syslog/install-syslog.sh here --nas 192.0.2.10 --timezone none; echo "$output"; }

@test "時間沒有同步時警告,但照常裝完、不改校時設定" {
    install_with no
    [ "$status" -eq 0 ]
    [[ "$output" == *警告*時間*同步* ]]
    [ -f /etc/rsyslog.d/90-nas-syslog.conf ]
    if grep -q set- "$S/calls"; then false; fi
}

@test "時間已同步或查不到時不警告" {
    install_with yes
    [ "$status" -eq 0 ]
    [[ "$output" != *同步* ]]
    install_with none
    [ "$status" -eq 0 ]
    [[ "$output" != *同步* ]]
}

@test "check 會列出時間有沒有同步" {
    export SYNC=no
    run bash /repo/syslog/install-syslog.sh check
    echo "$output"
    [[ "$output" == *"時間同步"*$'\n'"no"* ]]
}
