#!/usr/bin/env bats

FILES=(/etc/bash.bashrc /etc/sudoers /etc/hosts /etc/fstab /etc/ssh/sshd_config /etc/passwd /etc/shadow /etc/group /etc/gshadow)
EXTRA=(/etc/sudoers.d/90-test /etc/ssh/sshd_config.d/50-opsadmin.conf /etc/ssh/sshd_config.d/05-test.conf
       /etc/ssh/sshd_config.d/10-test.conf /etc/hosts.bak-guard /etc/cloud /etc/sssd /etc/chrony
       /etc/systemd/timesyncd.conf /etc/systemd/timesyncd.conf.d /etc/apt/sources.list.d/tailscale.list
       /etc/apt/sources.list.d/docker.sources /etc/apt/keyrings/docker.asc
       /etc/apt/preferences.d/docker-official /etc/apt/preferences.d/nvidia-test /etc/apt/sources.list.d/zz-test-guard.sources
       /var/lib/tailscale /etc/apt/apt.conf.d/90-server-mode-keep /etc/systemd/system/docker.socket.d /run/docker.sock /etc/nas-folders.conf /home/opsadmin /home/olduser
       /etc/sudoers.d/90-fleet /etc/ssh/sshd_config.d/50-admin-user.conf /etc/rsyslog.d/90-nas-syslog.conf
       /etc/subuid /etc/subgid /home/old-admin /home/admin-user /home/bob
       /etc/sudoers.d/99-guard /etc/nsswitch.conf /root/backup-guard /srv/old-admin /var/lib/systemd/linger
       /root/.ssh /etc/sudoers.d/90-alice /etc/ssh/sshd_config.d/50-old-admin.conf /var/spool/cron/crontabs
       /etc/rsyslog.d/40-nas-audit-filter.conf /etc/rsyslog.d/10-sshd-log.conf
       /etc/ssh/sshd_config.d/10-sshd-log.conf /etc/ssh/sshd_config.d/05-sshd-log-test.conf
       /etc/apt/apt.conf.d/99zz-lab-auto-upgrades /var/lib/onboard/apt-hold /var/lib/onboard/language /etc/default/locale /etc/locale.conf /home/langa /home/alice /etc/audit /etc/profile.d/nas-history.sh /usr/local/bin/systemctl "/etc/guard.bak-$(date +%Y%m%d)")
TARGETS=(access-sync admin-account admin-key admin-password admin-rename apt-hold apt-wait cleanup-orphans docker-engine docker-gc first-login fleet fleet/hosts host-audit host-noise hostname lab-admin-passwd language ldap-ca mdns migrate-local-account new-host nfs-access onboard publish-guides reboot release-upgrade remove-account remove-tailscale server-mode session-key ssh-guide sshd-glob sshd-log sudo-variant time-sync user-ssh-key verify wifi-group)

wifi_group() { sed -n 's/^[[:space:]]*WIFI_GROUP:[[:space:]]*"\([^"]*\)".*/\1/p' /repo/radius/compose.yaml; }

snap() {
    local p
    for p in "${FILES[@]}" "${EXTRA[@]}"; do
        if [ -e "$p" ]; then
            find "$p" | sort | while IFS= read -r f; do
                if [ -f "$f" ]; then sha256sum "$f"; else echo "dir $f"; fi
            done
        else
            echo "missing $p"
        fi
    done
    getent passwd opsadmin olduser admin-user bob alice old-admin installer ldapuser | cut -d: -f1
    getent group docker "$W" admin-user bob alice old-admin admin | cut -d: -f1
}

setup() {
    unset G
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    [ -f /etc/ssh/sshd_config ] || skip "需要 onboard/test 的測試映像"
    G="$(mktemp -d)"
    W="$(wifi_group)"
    local p
    mkdir -p "$G/orig"
    for p in "${FILES[@]}"; do cp -a "$p" "$G/orig/$(basename "$p")"; done
    for p in "${EXTRA[@]}"; do [ ! -e "$p" ] || printf '%s\n' "${p#/}"; done > "$G/extra.list"
    tar -C / -cpf "$G/extra.tar" -T "$G/extra.list"
    for p in /etc/sudoers /etc/hosts /etc/fstab /etc/ssh/sshd_config; do printf 'guard %s\n' "$p" > "$p"; done
    for p in /etc/sudoers.d/90-test /etc/ssh/sshd_config.d/50-opsadmin.conf /etc/ssh/sshd_config.d/05-test.conf \
             /etc/ssh/sshd_config.d/10-test.conf /etc/hosts.bak-guard /etc/cloud/cloud.cfg /etc/sssd/sssd.conf \
             /etc/chrony/chrony.conf /etc/systemd/timesyncd.conf /etc/systemd/timesyncd.conf.d/guard.conf \
             /etc/apt/sources.list.d/tailscale.list /var/lib/tailscale/tailscaled.state \
             /etc/apt/sources.list.d/docker.sources /etc/apt/keyrings/docker.asc \
             /etc/apt/preferences.d/docker-official /etc/apt/preferences.d/nvidia-test /etc/apt/sources.list.d/zz-test-guard.sources /etc/apt/apt.conf.d/99zz-lab-auto-upgrades \
             /var/lib/onboard/apt-hold/timer /var/lib/onboard/apt-hold/snap /var/lib/onboard/language/guard /etc/default/locale /etc/locale.conf /home/langa/guard \
             /etc/systemd/system/docker.socket.d/ldap-docker-access.conf /run/docker.sock /etc/nas-folders.conf \
             /etc/sudoers.d/90-fleet /etc/ssh/sshd_config.d/50-admin-user.conf /etc/rsyslog.d/90-nas-syslog.conf \
             /etc/rsyslog.d/10-sshd-log.conf /etc/ssh/sshd_config.d/10-sshd-log.conf /etc/ssh/sshd_config.d/05-sshd-log-test.conf \
             /etc/subuid /etc/subgid /home/old-admin/guard \
             /root/.ssh/config /etc/sudoers.d/90-alice /etc/ssh/sshd_config.d/50-old-admin.conf \
             /var/spool/cron/crontabs/old-admin /home/alice/guard /usr/local/bin/systemctl "/etc/guard.bak-$(date +%Y%m%d)" \
             /etc/sudoers.d/99-guard /root/backup-guard/guard /srv/old-admin/guard \
             /var/lib/systemd/linger/old-admin; do
        mkdir -p "$(dirname "$p")"
        printf 'guard %s\n' "$p" > "$p"
    done
    useradd -m -s /bin/bash opsadmin
    useradd -m -s /bin/bash olduser
    useradd -m -s /bin/bash admin-user
    useradd -m -s /bin/bash bob
    useradd -m -s /bin/bash alice
    useradd -m -s /bin/bash old-admin
    groupadd admin
    groupadd docker
    groupadd "$W"
    mv /.dockerenv /.dockerenv.guard
    snap > "$G/before"
}

teardown() {
    [ ! -e /.dockerenv.guard ] || mv /.dockerenv.guard /.dockerenv
    [ -n "${G:-}" ] && [ -d "$G/orig" ] || return 0
    local p
    for p in "${EXTRA[@]}"; do rm -rf "$p"; done
    [ ! -f "$G/extra.tar" ] || tar -C / -xpf "$G/extra.tar"
    for p in "${FILES[@]}"; do [ ! -f "$G/orig/$(basename "$p")" ] || cat "$G/orig/$(basename "$p")" > "$p"; done
    rm -rf "$G"
}

guard() {
    run env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin HOME=/root bats --tap "/repo/onboard/test/$1.bats"
    echo "$output"
    grep -q '# skip' <<< "$output"
    diff "$G/before" <(snap)
    [ "$status" -eq 0 ]
}

@test "teardown 防護:清單涵蓋 onboard/test 的每個 bats" {
    local want got
    want="$(printf '%s\n' "${TARGETS[@]}" | sort)"
    got="$(find /repo/onboard/test -name '*.bats' ! -name teardown-guard.bats -printf '%P\n' | sed 's/\.bats$//' | sort)"
    [ "$want" = "$got" ]
    local t
    for t in "${TARGETS[@]}"; do
        grep -qxF "@test \"teardown 防護:$t.bats 在非容器環境不動真實檔案\" { guard $t; }" "$BATS_TEST_FILENAME" || { echo "缺少 guard 測試:$t"; return 1; }
    done
}

@test "teardown 防護:access-sync.bats 在非容器環境不動真實檔案" { guard access-sync; }
@test "teardown 防護:admin-account.bats 在非容器環境不動真實檔案" { guard admin-account; }
@test "teardown 防護:apt-hold.bats 在非容器環境不動真實檔案" { guard apt-hold; }
@test "teardown 防護:apt-wait.bats 在非容器環境不動真實檔案" { guard apt-wait; }
@test "teardown 防護:admin-key.bats 在非容器環境不動真實檔案" { guard admin-key; }
@test "teardown 防護:admin-password.bats 在非容器環境不動真實檔案" { guard admin-password; }
@test "teardown 防護:admin-rename.bats 在非容器環境不動真實檔案" { guard admin-rename; }
@test "teardown 防護:docker-engine.bats 在非容器環境不動真實檔案" { guard docker-engine; }
@test "teardown 防護:docker-gc.bats 在非容器環境不動真實檔案" { guard docker-gc; }
@test "teardown 防護:first-login.bats 在非容器環境不動真實檔案" { guard first-login; }
@test "teardown 防護:host-noise.bats 在非容器環境不動真實檔案" { guard host-noise; }
@test "teardown 防護:hostname.bats 在非容器環境不動真實檔案" { guard hostname; }
@test "teardown 防護:new-host.bats 在非容器環境不動真實檔案" { guard new-host; }
@test "teardown 防護:nfs-access.bats 在非容器環境不動真實檔案" { guard nfs-access; }
@test "teardown 防護:onboard.bats 在非容器環境不動真實檔案" { guard onboard; }
@test "teardown 防護:reboot.bats 在非容器環境不動真實檔案" { guard reboot; }
@test "teardown 防護:remove-account.bats 在非容器環境不動真實檔案" { guard remove-account; }
@test "teardown 防護:publish-guides.bats 在非容器環境不動真實檔案" { guard publish-guides; }
@test "teardown 防護:release-upgrade.bats 在非容器環境不動真實檔案" { guard release-upgrade; }
@test "teardown 防護:remove-tailscale.bats 在非容器環境不動真實檔案" { guard remove-tailscale; }
@test "teardown 防護:session-key.bats 在非容器環境不動真實檔案" { guard session-key; }
@test "teardown 防護:server-mode.bats 在非容器環境不動真實檔案" { guard server-mode; }
@test "teardown 防護:sudo-variant.bats 在非容器環境不動真實檔案" { guard sudo-variant; }
@test "teardown 防護:time-sync.bats 在非容器環境不動真實檔案" { guard time-sync; }
@test "teardown 防護:user-ssh-key.bats 在非容器環境不動真實檔案" { guard user-ssh-key; }
@test "teardown 防護:host-audit.bats 在非容器環境不動真實檔案" { guard host-audit; }
@test "teardown 防護:verify.bats 在非容器環境不動真實檔案" { guard verify; }
@test "teardown 防護:wifi-group.bats 在非容器環境不動真實檔案" { guard wifi-group; }
@test "teardown 防護:cleanup-orphans.bats 在非容器環境不動真實檔案" { guard cleanup-orphans; }
@test "teardown 防護:migrate-local-account.bats 在非容器環境不動真實檔案" { guard migrate-local-account; }
@test "teardown 防護:ssh-guide.bats 在非容器環境不動真實檔案" { guard ssh-guide; }
@test "teardown 防護:sshd-glob.bats 在非容器環境不動真實檔案" { guard sshd-glob; }
@test "teardown 防護:sshd-log.bats 在非容器環境不動真實檔案" { guard sshd-log; }
@test "teardown 防護:fleet.bats 在非容器環境不動真實檔案" { guard fleet; }
@test "teardown 防護:fleet/hosts.bats 在非容器環境不動真實檔案" { guard fleet/hosts; }
@test "teardown 防護:ldap-ca.bats 在非容器環境不動真實檔案" { guard ldap-ca; }
@test "teardown 防護:lab-admin-passwd.bats 在非容器環境不動真實檔案" { guard lab-admin-passwd; }
@test "teardown 防護:mdns.bats 在非容器環境不動真實檔案" { guard mdns; }
@test "teardown 防護:language.bats 在非容器環境不動真實檔案" { guard language; }
