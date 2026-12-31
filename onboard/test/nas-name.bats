#!/usr/bin/env bats

load helper

OLD=old-nas.lab.example
NEW=nas-new.lab.example
PATHS="/etc/fstab /etc/nas-folders.conf /etc/sssd /etc/rsyslog.d/90-nas-syslog.conf /etc/rsyslog.d/40-nas-audit-filter.conf /etc/chrony"

setup() {
    common_setup
    cp -a /etc/fstab "$T/fstab.orig"
    rm -rf /etc/nas-folders.conf /etc/sssd /etc/chrony
    mkdir -p /etc/sssd /etc/chrony/sources.d "$T/state"
    {
        echo "# BEGIN nas-folders (managed by install-nas-folders.sh)"
        for f in homes lab-share public-share; do echo "$OLD:/$f /mnt/nas/$f nfs4 hard,x-systemd.automount 0 0"; done
        echo "# END nas-folders"
    } > /etc/fstab
    printf 'nas %s\npersonal homes nas-home\n' "$OLD" > /etc/nas-folders.conf
    printf '[sssd]\ndomains = old-nas.com\n[domain/old-nas.com]\nldap_uri = ldaps://%s:636\nldap_search_base = dc=old-nas,dc=com\nldap_tls_reqcert = hard\nldap_tls_cacert = /etc/sssd/ca.pem\n' "$OLD" > /etc/sssd/sssd.conf
    chmod 600 /etc/sssd/sssd.conf
    printf 'action(type="omfwd" target="%s" port="514")\n' "$OLD" > /etc/rsyslog.d/90-nas-syslog.conf
    printf 'action(type="omfwd" target="%s" port="514")\n' "$OLD" > /etc/rsyslog.d/40-nas-audit-filter.conf
    printf 'server %s iburst\n' "$OLD" > /etc/chrony/sources.d/nas.sources
    for f in homes lab-share public-share; do echo "/mnt/nas/$f $OLD:/$f"; done > "$T/state/mounts"
    : > "$T/state/busy"; : > "$T/state/sessions"
    stub getent 'case "$2" in old-nas.lab.example|nas-new.lab.example) echo "192.0.2.10 STREAM $2" ;; other.lab.example) echo "192.0.2.99 STREAM $2" ;; *) exit 2 ;; esac'
    stub openssl 'if [ -e "'"$T"'/state/badcert" ]; then echo "Verify return code: 62"; exit 1; fi; echo "Verify return code: 0 (ok)"'
    stub timeout 'case "$*" in *"/dev/tcp/"*) exit 0 ;; esac; shift; exec "$@"'
    stub findmnt 'case "$*" in *--verify*) exit 0 ;; esac; cat "'"$T"'/state/mounts"'
    stub systemd-escape 'for a; do case "$a" in /*) p="${a#/}" ;; esac; done; echo "${p//\//_}.mount"'
    stub systemctl 'S="'"$T"'/state"
case "$1" in
    stop) f="${2%.mount}"; f="${f##*_}"; grep -qx "$f" "$S/busy" && exit 1; sed -i "\\#^/mnt/nas/$f #d" "$S/mounts" ;;
    restart) [ ! -e "$S/fail-$2" ] || { rm -f "$S/fail-$2"; exit 1; } ;;
esac
exit 0'
    stub stat 'case "$*" in "/mnt/nas/"*) ;; *) exec /usr/bin/stat "$@" ;; esac
m="${1%/.}"; S="'"$T"'/state"
grep -q "^$m " "$S/mounts" && exit 0
src="$(awk -v m="$m" "\$2==m{print \$1}" /etc/fstab)"
case "$src" in nas-new*) [ ! -e "$S/nomount" ] || exit 1 ;; esac
echo "$m $src" >> "$S/mounts"'
    stub sssctl 'echo "Online status: Online"'
    stub rsyslogd
    stub logger
    stub pgrep 'exit 1'
    stub loginctl 'S="'"$T"'/state/sessions"
case "$1" in
    list-sessions) cut -d" " -f1 "$S" ;;
    show-session) while read -r i c u; do [ "$i" != "$2" ] || printf "Class=%s\nName=%s\n" "$c" "$u"; done < "$S" ;;
esac'
    setup_done
}
teardown() {
    setup_ok || return 0
    cat "$T/fstab.orig" > /etc/fstab
    rm -rf /etc/nas-folders.conf /etc/sssd /etc/chrony /etc/rsyslog.d/90-nas-syslog.conf /etc/rsyslog.d/40-nas-audit-filter.conf
    common_teardown
}
n() { bash /repo/onboard/nas-name.sh "$@"; }
go() { n here --from "$OLD" --to "$NEW" "$@"; }
snap() { find $PATHS -type f | sort | xargs cat | sha256sum; }
refute() { if "$@"; then return 1; fi; }
stopped() { grep -q '^systemctl stop' "$T/log/calls"; }

@test "nas-name:所有設定換成新名稱,LDAP base 與網域不動" {
    run go
    [ "$status" -eq 0 ]
    [ "$(grep -c "^$NEW:/" /etc/fstab)" -eq 3 ]
    grep -qx "nas $NEW" /etc/nas-folders.conf
    grep -qx "ldap_uri = ldaps://$NEW:636" /etc/sssd/sssd.conf
    grep -qx 'ldap_search_base = dc=old-nas,dc=com' /etc/sssd/sssd.conf
    grep -qx 'domains = old-nas.com' /etc/sssd/sssd.conf
    [ "$(/usr/bin/stat -c %a /etc/sssd/sssd.conf)" = 600 ]
    grep -q "target=\"$NEW\"" /etc/rsyslog.d/90-nas-syslog.conf
    grep -q "target=\"$NEW\"" /etc/rsyslog.d/40-nas-audit-filter.conf
    grep -qx "server $NEW iburst" /etc/chrony/sources.d/nas.sources
}

@test "nas-name:沒人使用時三個掛載都換成新名稱,不留備份" {
    run go
    [ "$status" -eq 0 ]
    [ "$(grep -c " $NEW:/" "$T/state/mounts")" -eq 3 ]
    [ "$(wc -l < "$T/state/mounts")" -eq 3 ]
    [ -z "$(find $PATHS -name '*.bak*')" ]
    [ -z "$(find /run -maxdepth 1 -name 'nas-name.*')" ]
}

@test "nas-name:有使用者登入時只改設定檔,不卸載,結束碼 3" {
    echo '7 user alice' > "$T/state/sessions"
    run go
    [ "$status" -eq 3 ]
    [ "$(grep -c "^$NEW:/" /etc/fstab)" -eq 3 ]
    [ "$(grep -c " $OLD:/" "$T/state/mounts")" -eq 3 ]
    refute stopped
}

@test "nas-name:linger 的 manager 與登入畫面不算有人登入" {
    printf '1 manager alice\n2 greeter gdm-greeter\n3 manager-early gdm-greeter\n' > "$T/state/sessions"
    run go
    [ "$status" -eq 0 ]
}

@test "nas-name:有容器在跑時只改設定檔" {
    stub pgrep 'case "$*" in *containerd-shim*) echo 99; exit 0 ;; esac; exit 1'
    run go
    [ "$status" -eq 3 ]
    refute stopped
}

@test "nas-name:--no-remount 只改設定檔" {
    run go --no-remount
    [ "$status" -eq 3 ]
    [ "$(grep -c " $OLD:/" "$T/state/mounts")" -eq 3 ]
}

@test "nas-name:卸載失敗(使用中)時不強制,其他照換,結束碼 3" {
    echo homes > "$T/state/busy"
    run go
    [ "$status" -eq 3 ]
    grep -qx "/mnt/nas/homes $OLD:/homes" "$T/state/mounts"
    grep -qx "/mnt/nas/lab-share $NEW:/lab-share" "$T/state/mounts"
    refute grep -Eq '^umount|--force' "$T/log/calls"
}

@test "nas-name:新名稱掛不起來時全部還原" {
    before="$(snap)"; : > "$T/state/nomount"
    run go
    [ "$status" -eq 2 ]
    [ "$(snap)" = "$before" ]
    [ "$(grep -c " $OLD:/" "$T/state/mounts")" -eq 3 ]
}

@test "nas-name:服務重啟失敗時全部還原,掛載沒動" {
    before="$(snap)"; : > "$T/state/fail-rsyslog"
    run go
    [ "$status" -eq 2 ]
    [ "$(snap)" = "$before" ]
    refute stopped
}

@test "nas-name:sssd 沒有上線時全部還原" {
    before="$(snap)"
    stub sssctl 'echo "Online status: Offline"'
    stub sleep
    run go
    [ "$status" -eq 2 ]
    [ "$(snap)" = "$before" ]
}

@test "nas-name:新舊名稱不是同一個位址、憑證不含新名稱時不修改" {
    before="$(snap)"
    run n here --from "$OLD" --to other.lab.example
    [ "$status" -eq 2 ]
    [ "$(snap)" = "$before" ]
    : > "$T/state/badcert"
    run go
    [ "$status" -eq 2 ]
    [ "$(snap)" = "$before" ]
}

@test "nas-name:名稱只是別的名稱的一部分時不換" {
    printf '# x-%s %s.example %s\n' "$OLD" "$OLD" "$OLD" >> /etc/nas-folders.conf
    run go
    [ "$status" -eq 0 ]
    grep -qx "# x-$OLD $OLD.example $NEW" /etc/nas-folders.conf
}

@test "nas-name:重跑不改檔案、不重啟服務;反向可以換回來" {
    before="$(snap)"
    go
    : > "$T/log/calls"
    run go
    [ "$status" -eq 0 ]
    refute grep -q '^systemctl' "$T/log/calls"
    run n here --from "$NEW" --to "$OLD"
    [ "$status" -eq 0 ]
    [ "$(snap)" = "$before" ]
}

@test "nas-name:之前只改設定檔的主機,重跑時補換掛載" {
    run go --no-remount
    [ "$status" -eq 3 ]
    run go
    [ "$status" -eq 0 ]
    [ "$(grep -c " $NEW:/" "$T/state/mounts")" -eq 3 ]
}

@test "nas-name:check 只讀,有舊名稱回 1,只剩掛載回 3,全部換完回 0" {
    before="$(snap)"
    run n check --from "$OLD" --to "$NEW"
    [ "$status" -eq 1 ]
    [[ "$output" == *"/etc/fstab"* ]]
    [ "$(snap)" = "$before" ]
    run go --no-remount
    run n check --from "$OLD" --to "$NEW"
    [ "$status" -eq 3 ]
    run go
    run n check --from "$OLD" --to "$NEW"
    [ "$status" -eq 0 ]
}

@test "nas-name:沒有掛載與 sssd 的主機只換 syslog 與校時" {
    printf '# base\n' > /etc/fstab; rm -rf /etc/nas-folders.conf /etc/sssd; : > "$T/state/mounts"
    run go
    [ "$status" -eq 0 ]
    grep -q "target=\"$NEW\"" /etc/rsyslog.d/90-nas-syslog.conf
    refute grep -q 'sssd' "$T/log/calls"
}

@test "nas-name:shellcheck" { shellcheck -S warning /repo/onboard/nas-name.sh; }
