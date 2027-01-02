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
    cat /etc/fstab > "$T/state/loaded"
    : > "$T/state/managers"; : > "$T/state/busy"; : > "$T/state/sessions"
    stub getent 'case "$2" in sss) exit 2 ;; old-nas.lab.example|nas-new.lab.example) echo "192.0.2.10 STREAM $2" ;; other.lab.example) echo "192.0.2.99 STREAM $2" ;; *) exit 2 ;; esac'
    stub openssl 'if [ -e "'"$T"'/state/badcert" ]; then echo "Verify return code: 62"; exit 1; fi; echo "Verify return code: 0 (ok)"'
    stub timeout 'case "$*" in *"/dev/tcp/"*) exit 0 ;; esac; [ "$1" != -s ] || shift 2; shift; exec "$@"'
    stub findmnt 'case "$*" in *--verify*) exit 0 ;; esac; cat "'"$T"'/state/mounts"'
    stub systemd-escape 'for a; do case "$a" in /*) p="${a#/}" ;; esac; done; echo "${p//\//_}.mount"'
    stub systemctl 'S="'"$T"'/state"
case "$1" in
    stop) f="${2%.mount}"; f="${f##*_}"; grep -qx "$f" "$S/busy" && exit 1; sed -i "\\#^/mnt/nas/$f #d" "$S/mounts" ;;
    daemon-reload) cat /etc/fstab > "$S/loaded" ;;
    list-units) cat "$S/managers" ;;
    restart) [ ! -e "$S/fail-$2" ] || { rm -f "$S/fail-$2"; exit 1; } ;;
esac
exit 0'
    stub stat 'case "$*" in "/mnt/nas/"*) ;; *) exec /usr/bin/stat "$@" ;; esac
m="${1%/.}"; S="'"$T"'/state"
grep -q "^$m " "$S/mounts" && exit 0
src="$(awk -v m="$m" "\$2==m{print \$1}" "$S/loaded")"
case "$src" in nas-new*) [ ! -e "$S/nomount" ] && [ ! -e "$S/nomount-${m##*/}" ] || exit 1 ;; esac
echo "$m $src" >> "$S/mounts"'
    stub sssctl 'printf "Online status: Online\nActive servers:\nLDAP: %s\n" "$(sed -n "s#^ldap_uri = ldaps://\(.*\):636#\1#p" /etc/sssd/sssd.conf)"'
    stub rsyslogd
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

@test "nas-name:資料夾名稱和舊名稱相同時,只換來源主機" {
    echo "$OLD:/$OLD /mnt/nas/$OLD nfs4 hard 0 0" >> /etc/fstab
    echo "shared $OLD nas-share" >> /etc/nas-folders.conf
    cat /etc/fstab > "$T/state/loaded"
    run go --no-remount
    [ "$status" -eq 3 ]
    grep -qx "$NEW:/$OLD /mnt/nas/$OLD nfs4 hard 0 0" /etc/fstab
    grep -qx "shared $OLD nas-share" /etc/nas-folders.conf
    grep -qx "nas $NEW" /etc/nas-folders.conf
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

@test "nas-name:登入畫面與執行 sudo 的管理帳號不算使用中" {
    printf '2 greeter gdm-greeter\n3 manager-early gdm-greeter\n4 manager admin\n' > "$T/state/sessions"
    printf 'user@121.service loaded active running x\nuser@60578.service loaded active running x\nuser@5000.service loaded active running x\n' > "$T/state/managers"
    SUDO_UID=5000 run go
    [ "$status" -eq 0 ]
}

@test "nas-name:登出後還有使用者服務在跑時只改設定檔" {
    printf 'user@5000.service loaded active running x\nuser@1000000.service loaded active running x\n' > "$T/state/managers"
    SUDO_UID=5000 run go
    [ "$status" -eq 3 ]
    [ "$(grep -c "^$NEW:/" /etc/fstab)" -eq 3 ]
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

@test "nas-name:同一個帳號的其他登入、排程工作、查不到登入狀態都不卸載" {
    echo '7 user root' > "$T/state/sessions"
    SUDO_USER=root run go
    [ "$status" -eq 3 ]
    refute stopped
    echo '8 background alice' > "$T/state/sessions"
    run go
    [ "$status" -eq 3 ]
    refute stopped
    stub loginctl 'exit 1'
    run go
    [ "$status" -eq 3 ]
    refute stopped
}

@test "nas-name:第二個掛載失敗時,已換好的掛載也換回舊名稱" {
    before="$(snap)"; : > "$T/state/nomount-lab-share"
    run go
    [ "$status" -eq 2 ]
    [ "$(snap)" = "$before" ]
    [ "$(grep -c " $OLD:/" "$T/state/mounts")" -eq 3 ]
}

@test "nas-name:外部指令剛好回 3 時也要還原,結束碼 2" {
    before="$(snap)"
    stub systemctl 'case "$1" in daemon-reload) exit 3 ;; esac; exit 0'
    run go
    [ "$status" -eq 2 ]
    [ "$(snap)" = "$before" ]
}

@test "nas-name:sssd 只換 ldap_uri 與註解,查詢範圍與網域不動" {
    printf '# LDAP server: %s\nldap_user_search_base = ou=%s,dc=old-nas,dc=com\n' "$OLD" "$OLD" >> /etc/sssd/sssd.conf
    run go
    [ "$status" -eq 0 ]
    grep -qx "# LDAP server: $NEW" /etc/sssd/sssd.conf
    grep -qx "ldap_user_search_base = ou=$OLD,dc=old-nas,dc=com" /etc/sssd/sssd.conf
}

@test "nas-name:sssd 還沒連上新名稱時不算成功" {
    before="$(snap)"
    stub sssctl 'printf "Online status: Online\nActive servers:\nLDAP: not connected\nDiscovered LDAP servers:\n- nas-new.lab.example\n"'
    stub sleep
    run go
    [ "$status" -eq 2 ]
    [ "$(snap)" = "$before" ]
}

@test "nas-name:設定檔是符號連結時停止,不修改" {
    mv /etc/nas-folders.conf "$T/real.conf"; ln -s "$T/real.conf" /etc/nas-folders.conf
    before="$(snap)"
    run go
    [ "$status" -eq 2 ]
    [ "$(snap)" = "$before" ]
    grep -qx "nas $OLD" "$T/real.conf"
}

@test "nas-name:沒有自動掛載的不卸載" {
    stub systemctl 'case "$*" in "is-active --quiet "*.automount) exit 3 ;; esac; exit 0'
    stub systemd-escape 'for a; do case "$a" in --suffix=*) x="${a#*=}" ;; /*) p="${a#/}" ;; esac; done; echo "${p//\//_}.$x"'
    run go
    [ "$status" -eq 3 ]
    refute stopped
}

@test "nas-name:chrony 的 conf.d 也會換" {
    mkdir -p /etc/chrony/conf.d; printf 'server %s iburst\n' "$OLD" > /etc/chrony/conf.d/nas.conf
    run go
    [ "$status" -eq 0 ]
    grep -qx "server $NEW iburst" /etc/chrony/conf.d/nas.conf
}

@test "nas-name:監控容器跟著主機的掛載不算使用中,另外綁進容器的才算" {
    stub cat 'case "$*" in *mountinfo*) /usr/bin/cat "'"$T"'/state/mountinfo"; exit 1 ;; *) exec /usr/bin/cat "$@" ;; esac'
    echo "50 40 0:60 / /data rw - nfs4 $OLD:/homes rw" > "$T/state/mountinfo"
    run go
    [ "$status" -eq 3 ]
    refute stopped
    echo "50 40 0:60 / /mnt/nas/homes rw - nfs4 $OLD:/homes rw" > "$T/state/mountinfo"
    run go
    [ "$status" -eq 3 ]
    refute stopped
    echo "50 40 0:60 / /host/mnt/nas/homes ro master:1 - nfs4 $OLD:/homes rw" > "$T/state/mountinfo"
    run go
    [ "$status" -eq 0 ]
}

@test "nas-name:主機沒有裝目前語系時不印 perl 警告" {
    LC_TIME=xx_YY.UTF-8 run go
    [ "$status" -eq 0 ]
    [[ "$output" != *"perl: warning"* ]]
}

@test "nas-name:只補換掛載時失敗,掛載換回舊名稱,設定檔維持新名稱" {
    run go --no-remount
    [ "$status" -eq 3 ]
    after="$(snap)"; : > "$T/state/nomount-lab-share"
    run go
    [ "$status" -eq 2 ]
    [ "$(grep -c " $OLD:/" "$T/state/mounts")" -eq 3 ]
    [ "$(snap)" = "$after" ]
}

@test "nas-name:fstab 已是新名稱、其他設定還是舊的,掛載失敗也換回舊掛載" {
    run go --no-remount
    printf 'server %s iburst\n' "$OLD" > /etc/chrony/sources.d/nas.sources
    before="$(snap)"; : > "$T/state/nomount-lab-share"
    run go
    [ "$status" -eq 2 ]
    [ "$(grep -c " $OLD:/" "$T/state/mounts")" -eq 3 ]
    [ "$(snap)" = "$before" ]
    cmp /etc/fstab "$T/state/loaded"
}

@test "nas-name:fstab 是符號連結時,補換掛載失敗不會清空它" {
    run go --no-remount
    before="$(sha256sum < /etc/fstab)"; mount_file="$T/fstab.real"
    stub cp 'args=(); for a; do [ "$a" != /etc/fstab ] || a="'"$T"'/fstab.link"; args+=("$a"); done; exec /usr/bin/cp "${args[@]}"'
    /usr/bin/cp /etc/fstab "$mount_file"; ln -s "$mount_file" "$T/fstab.link"
    : > "$T/state/nomount-lab-share"
    stub mv 'rm -f "'"$T"'/fstab.real"; exec /usr/bin/mv "$@"'
    run go
    [ "$status" -eq 2 ]
    [ "$(sha256sum < /etc/fstab)" = "$before" ]
    [ -s /etc/fstab ]
}

@test "nas-name:備份寫不進去時停止,fstab 不變、掛載不動" {
    run go --no-remount
    before="$(snap)"
    stub cp 'exit 1'
    run go
    [ "$status" -eq 2 ]
    [ "$(snap)" = "$before" ]
    refute stopped
}

@test "nas-name:查不到某個登入的類別時不卸載" {
    stub loginctl 'case "$1" in list-sessions) echo 9 ;; *) exit 1 ;; esac'
    run go
    [ "$status" -eq 3 ]
    refute stopped
}

@test "nas-name:還原途中收到中斷訊號,仍會還原完" {
    before="$(snap)"; : > "$T/state/fail-sssd"
    real="$(command -v systemctl)"; mv "$real" "$real.orig"
    stub systemctl '[ "$1" != daemon-reload ] || [ -e "'"$T"'/state/fail-sssd" ] || kill -TERM "$PPID"; exec "'"$real"'.orig" "$@"'
    run go
    [ "$status" -eq 2 ]
    [ "$(snap)" = "$before" ]
    [[ "$output" == *"失敗,還原設定"* ]]
    calls | grep -q '^timeout -s KILL 20 stat /mnt/nas/'
    ! ls -d /run/nas-name.* 2>/dev/null
}

@test "nas-name:shellcheck" { shellcheck -S warning /repo/onboard/nas-name.sh; }
