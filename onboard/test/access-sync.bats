#!/usr/bin/env bats

load helper

S=/repo/onboard/access-sync.sh
FX=/repo/onboard/test/access

setup() {
    common_setup
    for c in systemctl systemd-run sss_cache logger getent; do stub "$c"; done
    cat > "$T/bin/sssctl" <<EOF
#!/bin/bash
echo "sssctl \$*" >> "$T/log/calls"
f=/etc/sssd/sssd.conf
while [ \$# -gt 0 ]; do case "\$1" in -c) f="\$2"; shift 2 ;; --config=*) f="\${1#--config=}"; shift ;; *) shift ;; esac; done
n=0
echo "Issues identified by validators: x"
grep -q '^config_file_version' "\$f" && { echo "[rule/allowed_sssd_options]: Attribute 'config_file_version' is not allowed in section 'sssd'."; n=1; }
grep -q 'group-broken' "\$f" && { echo "[rule/x]: group-broken is not valid"; n=1; }
exit \$n
EOF
    chmod +x "$T/bin/sssctl"
    cat > "$T/bin/ssh" <<EOF
#!/bin/bash
echo "ssh \$*" >> "$T/log/ssh"
host=""; fresh=0
while [ \$# -gt 0 ]; do
    case "\$1" in
        -o) [ "\$2" != ControlPath=none ] || fresh=1; shift 2 ;;
        -O) exit 0 ;;
        -i|-l|-p|-F) shift 2 ;;
        -*) shift ;;
        *) host="\$1"; shift; break ;;
    esac
done
host="\${host#*@}"
[ -d "$T/hosts/\$host" ] || { echo "ssh: connect to host \$host: No route to host" >&2; exit 255; }
if [ "\$fresh" -eq 1 ] && [ -f "$T/hosts/\$host.verify-fail" ]; then echo "Permission denied" >&2; exit 255; fi
export ACCESS_ROOT="$T/hosts/\$host"
export SSH_CONNECTION="192.0.2.50 40000 192.0.2.1 22"
exec bash -c "\$*"
EOF
    cat > "$T/bin/sudo" <<'EOF'
#!/bin/bash
while [ $# -gt 0 ]; do
    case "$1" in
        -S) [ -n "${FAKE_SUDO_NOPASSWD:-}" ] || IFS= read -r _ || true; shift ;;
        -p) shift 2 ;;
        -n|-k) shift ;;
        *) break ;;
    esac
done
exec "$@"
EOF
    cat > "$T/bin/sshd" <<EOF
#!/bin/bash
cat "\${ACCESS_ROOT}/sshd-T" 2>/dev/null || true
EOF
    chmod +x "$T/bin/ssh" "$T/bin/sudo" "$T/bin/sshd"
    printf 'pw\n' > "$T/pw"; chmod 600 "$T/pw"
}
teardown() { common_teardown; }

mkhost() {
    local h="$1" allow="$2" sudo_g="$3" r="$T/hosts/$1"
    mkdir -p "$r/etc/sssd" "$r/etc/sudoers.d" "$r/var/lib"
    cat > "$r/etc/sssd/sssd.conf" <<EOF
[sssd]
config_file_version = 2
domains = example.org

[domain/example.org]
id_provider = ldap
access_provider = simple
simple_allow_groups = ${allow}
ldap_uri = ldaps://192.0.2.10:636
EOF
    chmod 600 "$r/etc/sssd/sssd.conf"
    printf 'root\tALL=(ALL:ALL) ALL\n%%sudo\tALL=(ALL:ALL) ALL\n@includedir /etc/sudoers.d\n' > "$r/etc/sudoers"
    if [ -n "$sudo_g" ]; then
        { echo "# Managed by install-sssd-ldap.sh (20261201-000000)"
          IFS=',' read -ra gs <<< "$sudo_g"
          for g in "${gs[@]}"; do echo "%${g} ALL=(ALL:ALL) ALL"; done; } > "$r/etc/sudoers.d/90-ldap-groups"
    fi
    echo "#README" > "$r/etc/sudoers.d/README"
    printf 'root:x:0:0:root:/root:/bin/bash\nopsadmin:x:5000:5000::/home/opsadmin:/bin/bash\nsvc:x:5001:5001::/nonexistent:/usr/sbin/nologin\n' > "$r/etc/passwd"
    printf 'sudo:x:27:opsadmin\ndocker:x:115:opsadmin\n' > "$r/etc/group"
    : > "$r/sshd-T"
}

csv() { printf '主機,允許登入,sudo,保留本機帳號\n'; printf '%s\n' "$@"; }

run_sync() { run bash "$S" "$@" --roles "$FX/roles.conf" --sudo-pw-file "$T/pw"; }

@test "desired:Notion 匯出(BOM、CRLF、多選、多餘欄位、備註換行)解析成每台的群組" {
    run bash "$S" desired --csv "$FX/notion-export.csv" --roles "$FX/roles.conf"
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "host-a	group-admins,group-users	group-admins	" ]
    [ "${lines[1]}" = "host-b	group-admins,group-gpu,group-gpu-old	group-admins	vendor" ]
    [ "${#lines[@]}" -eq 2 ]
}

@test "desired:允許登入空白是錯誤(sssd simple 空白等於全部放行)" {
    run bash "$S" desired --csv "$FX/empty-allow.csv" --roles "$FX/roles.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *"允許登入"* ]]
}

@test "desired:不認得的角色是錯誤" {
    run bash "$S" desired --csv "$FX/unknown-role.csv" --roles "$FX/roles.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *"訪客"* ]]
}

@test "desired:主機重複是錯誤" {
    run bash "$S" desired --csv "$FX/dup-host.csv" --roles "$FX/roles.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *"host-a"* ]]
}

@test "desired:缺少必要欄位是錯誤" {
    run bash "$S" desired --csv "$FX/missing-col.csv" --roles "$FX/roles.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *"sudo"* ]]
}

@test "desired:sudo 的角色不在允許登入裡是錯誤" {
    run bash "$S" desired --csv "$FX/sudo-not-allowed.csv" --roles "$FX/roles.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *"一般使用者"* ]]
}

@test "desired:Wi-Fi 群組不能放進登入" {
    run bash "$S" desired --csv "$FX/wifi.csv" --roles "$FX/roles-wifi.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *"lab-wifi"* ]]
}

@test "check:和 CSV 一致時結束碼 0" {
    mkhost host-a "group-users, group-admins" group-admins
    csv 'host-a,"管理者, 一般使用者",管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 0 ]
    [[ "$output" == *"host-a"*"沒有偏差"* ]]
}

@test "check:登入群組多一個、sudo 少一個時列出偏差，結束碼 2,不改檔" {
    mkhost host-a "group-admins,group-users" ""
    before="$(sha256sum "$T/hosts/host-a/etc/sssd/sssd.conf")"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"登入"*"多出"*"group-users"* ]]
    [[ "$output" == *"sudo"*"缺少"*"group-admins"* ]]
    [ "$before" = "$(sha256sum "$T/hosts/host-a/etc/sssd/sssd.conf")" ]
}

@test "check:其他 sudoers、NOPASSWD、sudo 群組成員、可登入的本機帳號都列為偏差;保留的本機帳號不算" {
    mkhost host-a "group-admins" group-admins
    r="$T/hosts/host-a"
    echo 'bob ALL=(ALL) NOPASSWD: ALL' > "$r/etc/sudoers.d/50-bob"
    echo 'eve ALL=(ALL) ALL' > "$r/etc/sudoers.d/60-old.bak"
    printf 'vendor:x:5002:5002::/home/vendor:/bin/bash\nbob:x:1001:1001::/home/bob:/bin/bash\n' >> "$r/etc/passwd"
    printf 'sudo:x:27:opsadmin,vendor,bob\n' > "$r/etc/group"
    csv 'host-a,管理者,管理者,vendor' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"50-bob"* ]]
    [[ "$output" == *"NOPASSWD"* ]]
    [[ "$output" != *"60-old.bak"* ]]
    [[ "$output" == *"sudo 群組"*"bob"* ]]
    [[ "$output" == *"本機帳號"*"bob"* ]]
    [[ "$output" != *"vendor"* ]]
    [[ "$output" != *"svc"* ]]
}

@test "check:CSV 標了保留但主機上沒有這個本機帳號也是偏差" {
    mkhost host-a "group-admins" group-admins
    csv 'host-a,管理者,管理者,vendor' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"vendor"* ]]
}

@test "check:sshd AllowGroups 擋掉 CSV 的群組時列為偏差" {
    mkhost host-a "group-admins,group-users" group-admins
    printf 'allowgroups group-admins\n' > "$T/hosts/host-a/sshd-T"
    csv 'host-a,"管理者, 一般使用者",管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"AllowGroups"*"group-users"* ]]
}

@test "check:連不上的主機結束碼 3,其他主機照樣比對" {
    mkhost host-a "group-admins" group-admins
    csv 'host-a,管理者,管理者,' 'host-z,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 3 ]
    [[ "$output" == *"host-a"*"沒有偏差"* ]]
    [[ "$output" == *"host-z"*"連不上"* ]]
}

@test "check:--hosts 只處理指定主機，不在 CSV 的主機是錯誤" {
    mkhost host-a "group-admins" group-admins
    csv 'host-a,管理者,管理者,' 'host-z,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 0 ]
    [[ "$output" != *"host-z"* ]]
    run_sync check --csv "$T/a.csv" --hosts host-q
    [ "$status" -ne 0 ]
    [[ "$output" == *"host-q"* ]]
}

@test "apply:沒給 --hosts 就拒絕" {
    mkhost host-a "group-admins" group-admins
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--hosts"* ]]
}

@test "apply --dry-run:列出會改的內容，檔案不變" {
    mkhost host-a "group-admins,group-users" group-admins
    before="$(cd "$T/hosts/host-a" && find etc -type f -exec sha256sum {} + | sort)"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a --dry-run
    [ "$status" -eq 0 ]
    [[ "$output" == *"simple_allow_groups = group-admins"* ]]
    [[ "$output" == *"dry-run"* ]]
    [ "$before" = "$(cd "$T/hosts/host-a" && find etc -type f -exec sha256sum {} + | sort)" ]
    [ ! -d "$T/hosts/host-a/var/lib/onboard-access" ]
}

@test "apply:修正登入與 sudo 群組、備份、送 syslog,之後 check 為零" {
    mkhost host-a "group-admins,group-users" group-admins
    csv 'host-a,"管理者, GPU 使用者","管理者, GPU 使用者",' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 0 ]
    r="$T/hosts/host-a"
    grep -qx 'simple_allow_groups = group-admins,group-gpu,group-gpu-old' "$r/etc/sssd/sssd.conf"
    grep -qx 'ldap_uri = ldaps://192.0.2.10:636' "$r/etc/sssd/sssd.conf"
    [ "$(stat -c %a "$r/etc/sssd/sssd.conf")" = 600 ]
    grep -qx '%group-gpu ALL=(ALL:ALL) ALL' "$r/etc/sudoers.d/90-ldap-groups"
    [ "$(stat -c %a "$r/etc/sudoers.d/90-ldap-groups")" = 440 ]
    ls "$r"/var/lib/onboard-access/*/sssd.conf
    grep -q 'systemctl restart sssd' "$T/log/calls"
    grep -q 'logger .*onboard-access' "$T/log/calls"
    grep -q 'ControlPath=none' "$T/log/ssh"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 0 ]
}

@test "apply:重跑不做任何變更，檔案 hash 不變" {
    mkhost host-a "group-admins,group-users" group-admins
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 0 ]
    h1="$(cd "$T/hosts/host-a" && find etc -type f -exec sha256sum {} + | sort)"
    n1="$(ls "$T/hosts/host-a/var/lib/onboard-access" | wc -l)"
    : > "$T/log/calls"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 0 ]
    [[ "$output" == *"不用改"* ]]
    [ "$h1" = "$(cd "$T/hosts/host-a" && find etc -type f -exec sha256sum {} + | sort)" ]
    [ "$n1" = "$(ls "$T/hosts/host-a/var/lib/onboard-access" | wc -l)" ]
    ! grep -q 'systemctl restart' "$T/log/calls"
}

@test "apply:CSV 拿掉全部 sudo 時移除 sudoers drop-in" {
    mkhost host-a "group-admins" group-admins
    printf '主機,允許登入,sudo\nhost-a,管理者,\n' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 0 ]
    [ ! -e "$T/hosts/host-a/etc/sudoers.d/90-ldap-groups" ]
}

@test "apply:新連線驗證失敗時還原備份，結束碼 1" {
    mkhost host-a "group-admins,group-users" group-admins
    before="$(cd "$T/hosts/host-a" && find etc -type f -exec sha256sum {} + | sort)"
    touch "$T/hosts/host-a.verify-fail"
    csv 'host-a,管理者,,' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 1 ]
    [[ "$output" == *"還原"* ]]
    [ "$before" = "$(cd "$T/hosts/host-a" && find etc -type f -exec sha256sum {} + | sort)" ]
    [ "$(grep -c 'systemctl restart sssd' "$T/log/calls")" -ge 2 ]
}

@test "apply:不刪本機帳號，只列出要手動處理，結束碼 2" {
    mkhost host-a "group-admins,group-users" group-admins
    printf 'bob:x:1001:1001::/home/bob:/bin/bash\n' >> "$T/hosts/host-a/etc/passwd"
    before="$(sha256sum "$T/hosts/host-a/etc/passwd")"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 2 ]
    [[ "$output" == *"手動"*"bob"* ]]
    grep -qx 'simple_allow_groups = group-admins' "$T/hosts/host-a/etc/sssd/sssd.conf"
    [ "$before" = "$(sha256sum "$T/hosts/host-a/etc/passwd")" ]
}

@test "apply:access_provider 不是 simple 時不改，列為要手動處理" {
    mkhost host-a "group-admins" group-admins
    sed -i 's/^access_provider = simple/access_provider = permit/' "$T/hosts/host-a/etc/sssd/sssd.conf"
    before="$(sha256sum "$T/hosts/host-a/etc/sssd/sssd.conf")"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 2 ]
    [[ "$output" == *"access_provider"* ]]
    [ "$before" = "$(sha256sum "$T/hosts/host-a/etc/sssd/sssd.conf")" ]
}

@test "apply:sssd.conf 原本的擁有者群組與權限不變(640)" {
    mkhost host-a "group-admins,group-users" group-admins
    chmod 640 "$T/hosts/host-a/etc/sssd/sssd.conf"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 0 ]
    [ "$(stat -c %a "$T/hosts/host-a/etc/sssd/sssd.conf")" = 640 ]
}

@test "apply:sssctl config-check 原本就有的警告不擋，修改後多出的問題才還原" {
    mkhost host-a "group-admins,group-users" group-admins
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 0 ]
    grep -q 'sssctl config-check' "$T/log/calls"
    printf 'ADMIN_USER=opsadmin\n管理者=group-admins\n壞掉=group-broken\n' > "$T/broken.conf"
    before="$(sha256sum "$T/hosts/host-a/etc/sssd/sssd.conf")"
    printf '主機,允許登入,sudo\nhost-a,"管理者, 壞掉",管理者\n' > "$T/b.csv"
    run bash "$S" apply --csv "$T/b.csv" --roles "$T/broken.conf" --sudo-pw-file "$T/pw" --hosts host-a
    [ "$status" -eq 1 ]
    [[ "$output" == *"config-check"* ]]
    [ "$before" = "$(sha256sum "$T/hosts/host-a/etc/sssd/sssd.conf")" ]
}

@test "check:收集腳本從 stdin 送，ssh 命令列(sudo 會記錄)不含腳本內容;sudo 每次都驗密碼" {
    mkhost host-a "group-admins" group-admins
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 0 ]
    ! grep -q 'SUDOERS_FILE' "$T/log/ssh" || false
    grep -q 'sudo -S -k' "$T/log/ssh"
    [ "$(wc -c < "$T/log/ssh")" -lt 2000 ]
}

@test "desired:sudo 空白、保留本機帳號有值時欄位不會錯位" {
    printf '主機,允許登入,sudo,保留本機帳號\nhost-a,管理者,,vendor\n' > "$T/a.csv"
    run bash "$S" desired --csv "$T/a.csv" --roles "$FX/roles.conf"
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "host-a	group-admins		vendor" ]
}

@test "check:目標的 sudo 沒有讀密碼(NOPASSWD)時不會把密碼當指令執行，也不會印出密碼" {
    mkhost host-a "group-admins" group-admins
    printf 'PWSECRET-123\n' > "$T/pw2"; chmod 600 "$T/pw2"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    FAKE_SUDO_NOPASSWD=1 run bash "$S" check --csv "$T/a.csv" --roles "$FX/roles.conf" --sudo-pw-file "$T/pw2"
    [ "$status" -eq 3 ]
    [[ "$output" != *"PWSECRET"* ]]
}

@test "check:sshd -T 每個 AllowGroups 項目各一行時全部算進去" {
    mkhost host-a "group-admins,group-users" group-admins
    printf 'allowgroups group-admins\nallowgroups group-users\n' > "$T/hosts/host-a/sshd-T"
    csv 'host-a,"管理者, 一般使用者",管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 0 ]
}

@test "desired:資料列欄位數和檔頭不同是錯誤" {
    printf '主機,允許登入,sudo\nhost-a,管理者\n' > "$T/a.csv"
    run bash "$S" desired --csv "$T/a.csv" --roles "$FX/roles.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *"欄位數"* ]]
}

@test "desired:檔頭重複的欄位是錯誤" {
    printf '主機,允許登入,sudo,SUDO\nhost-a,管理者,管理者,\n' > "$T/a.csv"
    run bash "$S" desired --csv "$T/a.csv" --roles "$FX/roles.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *"重複"* ]]
}

@test "desired:納管欄空白是錯誤(Notion 核取方塊一定是 Yes 或 No)" {
    printf '主機,允許登入,sudo,納管\nhost-a,管理者,管理者,\n' > "$T/a.csv"
    run bash "$S" desired --csv "$T/a.csv" --roles "$FX/roles.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *"納管"* ]]
}

@test "desired:角色對照檔角色重複、保留設定空白都是錯誤" {
    printf 'ADMIN_USER=opsadmin\n管理者=group-admins\n管理者=group-users\n' > "$T/r1.conf"
    run bash "$S" desired --csv "$FX/notion-export.csv" --roles "$T/r1.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *"重複"* ]]
    printf 'ADMIN_USER=opsadmin\nWIFI_GROUP=\n管理者=group-admins\n' > "$T/r2.conf"
    run bash "$S" desired --csv "$FX/notion-export.csv" --roles "$T/r2.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *"WIFI_GROUP"* ]]
}

@test "check:sssd 有多個 domain 時列為手動，apply 不改" {
    mkhost host-a "group-admins,group-users" group-admins
    printf '\n[domain/other.example]\naccess_provider = simple\nsimple_allow_groups = x\n' >> "$T/hosts/host-a/etc/sssd/sssd.conf"
    before="$(sha256sum "$T/hosts/host-a/etc/sssd/sssd.conf")"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 2 ]
    [[ "$output" == *"domain"* ]]
    [ "$before" = "$(sha256sum "$T/hosts/host-a/etc/sssd/sssd.conf")" ]
}

@test "check:sssd conf.d 片段覆寫登入設定時列為手動" {
    mkhost host-a "group-admins" group-admins
    mkdir -p "$T/hosts/host-a/etc/sssd/conf.d"
    printf '[domain/example.org]\naccess_provider = permit\n' > "$T/hosts/host-a/etc/sssd/conf.d/10-x.conf"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"conf.d"* ]]
}

@test "check:數字 UID 的 sudoers 規則、主要群組是 sudo 的帳號都列出" {
    mkhost host-a "group-admins" group-admins
    r="$T/hosts/host-a"
    echo '#1001 ALL=(ALL) ALL' > "$r/etc/sudoers.d/50-uid"
    printf 'carol:x:5005:27::/home/carol:/usr/sbin/nologin\n' >> "$r/etc/passwd"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"#1001"* ]]
    [[ "$output" == *"sudo 群組"*"carol"* ]]
}

@test "check:sshd -T 失敗時列為手動，不當成沒有限制" {
    mkhost host-a "group-admins" group-admins
    printf '#!/bin/bash\nexit 255\n' > "$T/bin/sshd"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"sshd"* ]]
}

@test "apply:CSV 沒有 sudo 而 90-ldap-groups 只剩註解時也移除" {
    mkhost host-a "group-admins" ""
    echo '# Managed by install-sssd-ldap.sh' > "$T/hosts/host-a/etc/sudoers.d/90-ldap-groups"
    printf '主機,允許登入,sudo\nhost-a,管理者,\n' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 0 ]
    [ ! -e "$T/hosts/host-a/etc/sudoers.d/90-ldap-groups" ]
}

@test "apply:sssd.conf 換好後 sudoers 寫入失敗，兩個檔案都還原並回報已還原" {
    mkhost host-a "group-admins,group-users" group-admins
    before="$(cd "$T/hosts/host-a" && find etc -type f -exec sha256sum {} + | sort)"
    printf '#!/bin/bash\n[[ "$*" == *90-ldap-groups* ]] && exit 1\nexit 0\n' > "$T/bin/chown"; chmod +x "$T/bin/chown"
    csv 'host-a,"管理者, GPU 使用者","管理者, GPU 使用者",' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 1 ]
    [[ "$output" == *"已還原"* ]]
    [ "$before" = "$(cd "$T/hosts/host-a" && find etc -type f -exec sha256sum {} + | sort)" ]
}

@test "apply:修改前排定逾時自動還原，驗證通過後取消" {
    mkhost host-a "group-admins,group-users" group-admins
    stub systemd-run
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 0 ]
    grep -q 'systemd-run .*--on-active' "$T/log/calls"
    grep -q 'systemctl stop onboard-access-rollback-' "$T/log/calls"
    ls "$T"/hosts/host-a/var/lib/onboard-access/*/restore.sh
}

@test "apply:sssctl config-check 本身執行失敗(沒有驗證結果)時不修改" {
    mkhost host-a "group-admins,group-users" group-admins
    printf '#!/bin/bash\necho "sssctl: cannot read config" >&2\nexit 3\n' > "$T/bin/sssctl"
    before="$(sha256sum "$T/hosts/host-a/etc/sssd/sssd.conf")"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 1 ]
    [ "$before" = "$(sha256sum "$T/hosts/host-a/etc/sssd/sssd.conf")" ]
}

@test "check:--hosts 重複的主機只處理一次" {
    mkhost host-a "group-admins" group-admins
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv" --hosts host-a,host-a
    [ "$status" -eq 0 ]
    [ "$(grep -c '^== host-a' <<< "$output")" -eq 1 ]
}

@test "check:密碼檔沒有結尾換行也能用" {
    mkhost host-a "group-admins" group-admins
    printf 'pw' > "$T/pw3"; chmod 600 "$T/pw3"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run bash "$S" check --csv "$T/a.csv" --roles "$FX/roles.conf" --sudo-pw-file "$T/pw3"
    [ "$status" -eq 0 ]
}

@test "desired:主機可以是 FQDN;角色名稱含逗號、WIFI_GROUP 多個群組時逐一檢查" {
    printf '主機,允許登入,sudo\nhost-a.lab.example,管理者,管理者\n' > "$T/a.csv"
    run bash "$S" desired --csv "$T/a.csv" --roles "$FX/roles.conf"
    [ "$status" -eq 0 ]
    [[ "${lines[0]}" == host-a.lab.example* ]]
    printf 'ADMIN_USER=opsadmin\nWIFI_GROUP=lab-wifi,lab-wifi-old\n管理者=group-admins\n訪客=lab-wifi-old\n' > "$T/r.conf"
    run bash "$S" desired --csv "$T/a.csv" --roles "$T/r.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *"lab-wifi-old"* ]]
    printf 'ADMIN_USER=opsadmin\n管理者,其他=group-admins\n' > "$T/r2.conf"
    run bash "$S" desired --csv "$T/a.csv" --roles "$T/r2.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *"逗號"* ]]
}

@test "check:Defaults !authenticate 與跨行規則都列出" {
    mkhost host-a "group-admins" group-admins
    r="$T/hosts/host-a"
    echo 'Defaults:%group-users !authenticate' > "$r/etc/sudoers.d/40-noauth"
    printf 'dave ALL=(ALL) \\\n    NOPASSWD: ALL\n' > "$r/etc/sudoers.d/45-dave"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"!authenticate"* ]]
    [[ "$output" == *"NOPASSWD"*"dave"* || "$output" == *"dave"*"NOPASSWD"* ]]
}

@test "check:DenyUsers 只有 root 不算偏差;保留的本機帳號 uid 小於 1000 也算存在" {
    mkhost host-a "group-admins" group-admins
    printf 'denyusers root\n' > "$T/hosts/host-a/sshd-T"
    printf 'vendor:x:999:999::/home/vendor:/bin/bash\n' >> "$T/hosts/host-a/etc/passwd"
    csv 'host-a,管理者,管理者,vendor' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 0 ]
}

@test "apply:access_provider 是 simple 但沒有 simple_allow_groups(全部放行)時補上" {
    mkhost host-a "group-admins" group-admins
    sed -i '/^simple_allow_groups/d' "$T/hosts/host-a/etc/sssd/sssd.conf"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 0 ]
    grep -qx 'simple_allow_groups = group-admins' "$T/hosts/host-a/etc/sssd/sssd.conf"
    [ "$(grep -c simple_allow_groups "$T/hosts/host-a/etc/sssd/sssd.conf")" -eq 1 ]
}

@test "apply:修改後查不到的群組(NSS 解析不到)就還原" {
    mkhost host-a "group-admins,group-users" group-admins
    printf '#!/bin/bash\n[ "$1" = group ] && [ "$2" = group-gpu-old ] && exit 2\nexit 0\n' > "$T/bin/getent"; chmod +x "$T/bin/getent"
    before="$(cd "$T/hosts/host-a" && find etc -type f -exec sha256sum {} + | sort)"
    csv 'host-a,"管理者, GPU 使用者",管理者,' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 1 ]
    [[ "$output" == *"group-gpu-old"* ]]
    [ "$before" = "$(cd "$T/hosts/host-a" && find etc -type f -exec sha256sum {} + | sort)" ]
}

@test "apply:修改前就失敗時不留下逾時自動還原(timer 不排定或已取消)" {
    mkhost host-a "group-admins,group-users" group-admins
    stub systemd-run
    printf 'ADMIN_USER=opsadmin\n管理者=group-admins\n壞掉=group-broken\n' > "$T/broken.conf"
    printf '主機,允許登入,sudo\nhost-a,"管理者, 壞掉",管理者\n' > "$T/b.csv"
    run bash "$S" apply --csv "$T/b.csv" --roles "$T/broken.conf" --sudo-pw-file "$T/pw" --hosts host-a
    [ "$status" -eq 1 ]
    if grep -q 'systemd-run' "$T/log/calls"; then grep -q 'systemctl stop onboard-access-rollback-' "$T/log/calls"; fi
}

@test "apply:restore.sh 遇到檔案已被之後的修改換掉時不還原" {
    mkhost host-a "group-admins,group-users" group-admins
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 0 ]
    r="$T/hosts/host-a"
    sed -i 's/^simple_allow_groups = .*/simple_allow_groups = group-admins,group-later/' "$r/etc/sssd/sssd.conf"
    rm "$r"/var/lib/onboard-access/*/committed
    run env ACCESS_ROOT="$r" bash "$r"/var/lib/onboard-access/*/restore.sh
    [ "$status" -ne 0 ]
    grep -qx 'simple_allow_groups = group-admins,group-later' "$r/etc/sssd/sssd.conf"
}

@test "check:sshd 有 Match Group 或其他帳號的 Match User 區塊時列為手動" {
    mkhost host-a "group-admins" group-admins
    r="$T/hosts/host-a"
    mkdir -p "$r/etc/ssh/sshd_config.d"
    printf 'Match User opsadmin Address *,!192.0.2.0/24\n    DenyUsers opsadmin\n' > "$r/etc/ssh/sshd_config.d/50-opsadmin.conf"
    printf 'Include /etc/ssh/sshd_config.d/*.conf\n' > "$r/etc/ssh/sshd_config"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 0 ]
    printf 'Match Group group-users\n    DenyUsers *\n' > "$r/etc/ssh/sshd_config.d/60-x.conf"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"Match Group group-users"* ]]
}

@test "check:本機 docker 群組成員與 LDAP 同名的特權群組都列出" {
    mkhost host-a "group-admins" group-admins
    printf 'sudo:x:27:opsadmin\ndocker:x:115:opsadmin,eve\n' > "$T/hosts/host-a/etc/group"
    printf '#!/bin/bash\n[ "$1" = -s ] && [ "$3" = group ] && [ "$4" = admin ] && { echo "admin:*:1000099:"; exit 0; }\n[ "$1" = -s ] && exit 2\nexit 0\n' > "$T/bin/getent"; chmod +x "$T/bin/getent"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"docker"*"eve"* ]]
    [[ "$output" == *"LDAP"*"admin"* ]]
}

@test "check:同一個 domain 裡 simple_allow_groups 寫了兩次列為手動" {
    mkhost host-a "group-admins" group-admins
    sed -i 's/^simple_allow_groups = .*/&\nsimple_allow_groups = group-users/' "$T/hosts/host-a/etc/sssd/sssd.conf"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"兩次"* || "$output" == *"重複"* ]]
}

@test "check:角色對照檔宣告的 sshd Match 區塊列為已知，不算偏差;宣告了卻不存在算偏差" {
    mkhost host-a "group-admins" group-admins
    r="$T/hosts/host-a"
    mkdir -p "$r/etc/ssh/sshd_config.d"
    printf 'Match Group  group-gpu,!group-admins\n    ForceCommand /usr/sbin/nologin\n' > "$r/etc/ssh/sshd_config.d/60-jump-only.conf"
    { cat "$FX/roles.conf"; echo 'SSHD_MATCH:host-a=Match Group group-gpu,!group-admins'; } > "$T/r.conf"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run bash "$S" check --csv "$T/a.csv" --roles "$T/r.conf" --sudo-pw-file "$T/pw"
    [ "$status" -eq 0 ]
    [[ "$output" == *"已知"*"Match Group group-gpu,!group-admins"* ]]
    rm "$r/etc/ssh/sshd_config.d/60-jump-only.conf"
    run bash "$S" check --csv "$T/a.csv" --roles "$T/r.conf" --sudo-pw-file "$T/pw"
    [ "$status" -eq 2 ]
    [[ "$output" == *"宣告"*"Match Group group-gpu,!group-admins"* ]]
}

@test "desired:SSHD_MATCH 指到 CSV 裡沒有的主機是錯誤" {
    { cat "$FX/roles.conf"; echo 'SSHD_MATCH:host-zz=Match Group group-gpu'; } > "$T/r.conf"
    run bash "$S" desired --csv "$FX/notion-export.csv" --roles "$T/r.conf"
    [ "$status" -ne 0 ]
    [[ "$output" == *"host-zz"* ]]
}

@test "apply:CSV 移除 sudoers 後有人重建了這個檔，restore.sh 不覆蓋" {
    mkhost host-a "group-admins" group-admins
    printf '主機,允許登入,sudo\nhost-a,管理者,\n' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 0 ]
    r="$T/hosts/host-a"
    echo '%group-new ALL=(ALL:ALL) ALL' > "$r/etc/sudoers.d/90-ldap-groups"
    rm "$r"/var/lib/onboard-access/*/committed
    run env ACCESS_ROOT="$r" bash "$r"/var/lib/onboard-access/*/restore.sh
    [ "$status" -ne 0 ]
    grep -qx '%group-new ALL=(ALL:ALL) ALL' "$r/etc/sudoers.d/90-ldap-groups"
}

@test "apply:sssd.conf 是符號連結時不修改" {
    mkhost host-a "group-admins,group-users" group-admins
    r="$T/hosts/host-a"
    mv "$r/etc/sssd/sssd.conf" "$r/etc/sssd/real.conf"
    ln -s real.conf "$r/etc/sssd/sssd.conf"
    before="$(sha256sum "$r/etc/sssd/real.conf")"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -ne 0 ]
    [ "$before" = "$(sha256sum "$r/etc/sssd/real.conf")" ]
    [ -L "$r/etc/sssd/sssd.conf" ]
}

@test "check:/etc/sudoers 沒有載入 sudoers.d 時列為手動" {
    mkhost host-a "group-admins" group-admins
    sed -i '/includedir/d' "$T/hosts/host-a/etc/sudoers"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"sudoers.d"* ]]
}

@test "apply:simple_allow_groups 重複或 conf.d 有覆寫時不自動修改" {
    mkhost host-a "group-admins,group-users" group-admins
    sed -i 's/^simple_allow_groups = .*/&\nsimple_allow_groups = group-users/' "$T/hosts/host-a/etc/sssd/sssd.conf"
    before="$(sha256sum "$T/hosts/host-a/etc/sssd/sssd.conf")"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 2 ]
    [ "$before" = "$(sha256sum "$T/hosts/host-a/etc/sssd/sssd.conf")" ]
}

@test "check:90-ldap-groups 裡的 Defaults !authenticate 會被修正" {
    mkhost host-a "group-admins" group-admins
    echo 'Defaults:%group-admins !authenticate' >> "$T/hosts/host-a/etc/sudoers.d/90-ldap-groups"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"apply 會修正"*"90-ldap-groups"* ]]
}

@test "check:小寫 match、Match User *,!管理帳號、DenyGroups 萬用字元都列為手動" {
    mkhost host-a "group-admins" group-admins
    r="$T/hosts/host-a"
    mkdir -p "$r/etc/ssh/sshd_config.d"
    printf 'match group group-x\n    PermitTTY no\n' > "$r/etc/ssh/sshd_config.d/61.conf"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"group group-x"* ]]
    printf 'Match User *,!opsadmin Address *,!192.0.2.0/24\n    DenyUsers *\n' > "$r/etc/ssh/sshd_config.d/61.conf"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    rm "$r/etc/ssh/sshd_config.d/61.conf"
    printf 'denygroups group-*\n' > "$r/sshd-T"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"group-*"* ]]
}

@test "check:註解行尾的反斜線不吃掉下一行規則;%#gid 規則列出,#% 開頭是註解" {
    mkhost host-a "group-admins" group-admins
    r="$T/hosts/host-a"
    printf '# old note \\\nfrank ALL=(ALL) NOPASSWD: ALL\n%%#1500 ALL=(ALL) ALL\n#%%1600 ALL=(ALL) ALL\n' > "$r/etc/sudoers.d/50-frank"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"frank"* ]]
    [[ "$output" == *"%#1500"* ]]
    [[ "$output" != *"1600"* ]]
}

@test "check:90-ldap-groups 裡的 include 會被修正" {
    mkhost host-a "group-admins" group-admins
    echo '@include /etc/other-sudoers' >> "$T/hosts/host-a/etc/sudoers.d/90-ldap-groups"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"apply 會修正"*"90-ldap-groups"* ]]
}

@test "check:sssd 同一個設定寫兩次時以最後一行為準;access_provider 重複列為手動" {
    mkhost host-a "group-admins" group-admins
    sed -i 's/^access_provider = simple/&\naccess_provider = permit/' "$T/hosts/host-a/etc/sssd/sssd.conf"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"permit"* ]]
}

@test "check:conf.d 片段新增 domain 時列為手動" {
    mkhost host-a "group-admins" group-admins
    mkdir -p "$T/hosts/host-a/etc/sssd/conf.d"
    printf '[domain/extra]\nid_provider = files\n' > "$T/hosts/host-a/etc/sssd/conf.d/20-extra.conf"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"domain/extra"* ]]
}

@test "check:宣告的 Match 比對不受行尾空白與主機名稱大小寫影響" {
    mkhost host-a "group-admins" group-admins
    r="$T/hosts/host-a"
    mkdir -p "$r/etc/ssh/sshd_config.d"
    printf 'Match Group group-gpu   \n    PermitTTY no\n' > "$r/etc/ssh/sshd_config.d/60.conf"
    { cat "$FX/roles.conf"; echo 'SSHD_MATCH:HOST-A=Match Group group-gpu'; } > "$T/r.conf"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run bash "$S" check --csv "$T/a.csv" --roles "$T/r.conf" --sudo-pw-file "$T/pw"
    [ "$status" -eq 0 ]
}

@test "apply:access_provider 重複時登入群組不同也不自動修改" {
    mkhost host-a "group-admins,group-users" group-admins
    sed -i 's/^access_provider = simple/access_provider = permit\n&/' "$T/hosts/host-a/etc/sssd/sssd.conf"
    before="$(sha256sum "$T/hosts/host-a/etc/sssd/sssd.conf")"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 2 ]
    [ "$before" = "$(sha256sum "$T/hosts/host-a/etc/sssd/sssd.conf")" ]
}

@test "apply:還有執行中或排定的逾時還原時不修改;查詢失敗也不修改" {
    mkhost host-a "group-admins,group-users" group-admins
    before="$(sha256sum "$T/hosts/host-a/etc/sssd/sssd.conf")"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    printf '#!/bin/bash\necho "systemctl $*" >> "%s"\n[ "$1" = list-units ] && echo "onboard-access-rollback-x.service loaded activating start"\nexit 0\n' "$T/log/calls" > "$T/bin/systemctl"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 1 ]
    [[ "$output" == *"逾時自動還原"* ]]
    [ "$before" = "$(sha256sum "$T/hosts/host-a/etc/sssd/sssd.conf")" ]
    printf '#!/bin/bash\n[ "$1" = list-units ] && exit 1\nexit 0\n' > "$T/bin/systemctl"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 1 ]
    [ "$before" = "$(sha256sum "$T/hosts/host-a/etc/sssd/sssd.conf")" ]
}

@test "commit 與逾時還原互斥：已確認後 timer 觸發的 restore.sh 不還原;已還原後不能確認" {
    mkhost host-a "group-admins,group-users" group-admins
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 0 ]
    r="$T/hosts/host-a"
    d="$(ls -d "$r"/var/lib/onboard-access/2*)"
    st="${d##*/}"
    H="$(dirname "$S")/access-sync-host.sh"
    run env ACCESS_ROOT="$r" bash "$H" commit "$st"
    [ "$status" -eq 0 ]
    [[ "$output" == *"committed=1"* ]]
    after="$(sha256sum "$r/etc/sssd/sssd.conf")"
    run env ACCESS_ROOT="$r" bash "$d/restore.sh"
    [ "$status" -eq 0 ]
    [ "$after" = "$(sha256sum "$r/etc/sssd/sssd.conf")" ]
    rm "$d/committed"
    run env ACCESS_ROOT="$r" bash "$d/restore.sh"
    [ "$status" -eq 0 ]
    [ "$after" != "$(sha256sum "$r/etc/sssd/sssd.conf")" ]
    run env ACCESS_ROOT="$r" bash "$H" commit "$st"
    [ "$status" -ne 0 ]
    [[ "$output" != *"committed=1"* ]]
}

@test "restore.sh:apply 後兩個檔都不存在時仍可還原" {
    mkhost host-a "group-admins" group-admins
    r="$T/hosts/host-a"
    rm "$r/etc/sssd/sssd.conf"
    printf '主機,允許登入,sudo\nhost-a,管理者,\n' > "$T/a.csv"
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ ! -e "$r/etc/sudoers.d/90-ldap-groups" ]
    d="$(ls -d "$r"/var/lib/onboard-access/2*)"
    run env ACCESS_ROOT="$r" ACCESS_SYNC_FORCE=1 bash "$d/restore.sh"
    [ "$status" -eq 0 ]
    [ -e "$r/etc/sudoers.d/90-ldap-groups" ]
}

@test "check:90-ldap-groups 的 include 只列為 apply 會修正，不列手動;apply 後沒有偏差" {
    mkhost host-a "group-admins" group-admins
    echo '@include /etc/other-sudoers' >> "$T/hosts/host-a/etc/sudoers.d/90-ldap-groups"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [[ "$output" != *"要手動處理"* ]]
    run_sync apply --csv "$T/a.csv" --hosts host-a
    [ "$status" -eq 0 ]
}

@test "check:sssd.conf 是符號連結時列為手動，不預告自動修正" {
    mkhost host-a "group-admins,group-users" group-admins
    r="$T/hosts/host-a"
    mv "$r/etc/sssd/sssd.conf" "$r/etc/sssd/real.conf"
    ln -s real.conf "$r/etc/sssd/sssd.conf"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 2 ]
    [[ "$output" == *"符號連結"* ]]
    [[ "$output" != *"apply 會修正"* ]]
}

@test "check:@includedir 結尾斜線或雙引號也算有載入 sudoers.d" {
    mkhost host-a "group-admins" group-admins
    sed -i 's|^[@#]includedir .*|@includedir "/etc/sudoers.d/"|' "$T/hosts/host-a/etc/sudoers"
    grep -q 'includedir "/etc/sudoers.d/"' "$T/hosts/host-a/etc/sudoers"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run_sync check --csv "$T/a.csv"
    [ "$status" -eq 0 ]
}

@test "check:角色對照檔的 SSHD_MATCH 寫小寫 match 或多個空白也能對上" {
    mkhost host-a "group-admins" group-admins
    r="$T/hosts/host-a"
    mkdir -p "$r/etc/ssh/sshd_config.d"
    printf 'Match Group group-gpu\n    PermitTTY no\n' > "$r/etc/ssh/sshd_config.d/60.conf"
    { cat "$FX/roles.conf"; echo 'SSHD_MATCH:host-a=match   Group group-gpu'; } > "$T/r.conf"
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    run bash "$S" check --csv "$T/a.csv" --roles "$T/r.conf" --sudo-pw-file "$T/pw"
    [ "$status" -eq 0 ]
}

@test "desired:Notion 標題欄叫「名稱」時當成「主機」" {
    printf '名稱,允許登入,sudo,保留本機帳號,納管,備註\nhost-a,管理者,管理者,,Yes,\n' > "$T/a.csv"
    run bash "$S" desired --csv "$T/a.csv" --roles "$FX/roles.conf"
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "host-a	group-admins	group-admins	" ]
}

@test "desired:同時有「主機」和「名稱」時用「主機」" {
    printf '主機,名稱,允許登入,sudo\nhost-a,eth0,管理者,管理者\n' > "$T/a.csv"
    run bash "$S" desired --csv "$T/a.csv" --roles "$FX/roles.conf"
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "host-a	group-admins	group-admins	" ]
}

@test "desired:CSV 有密碼類欄位就拒絕(避免整個資料庫匯出被 commit)" {
    for col in Password password 密碼 'User/Password' 'sudo 密碼' passwd; do
        printf '名稱,允許登入,sudo,User,%s\nhost-a,管理者,管理者,u,secret-value\n' "$col" > "$T/a.csv"
        run bash "$S" desired --csv "$T/a.csv" --roles "$FX/roles.conf"
        [ "$status" -ne 0 ]
        [[ "$output" == *"密碼"* ]]
        [[ "$output" == *"主機權限"* ]]
        [[ "$output" != *"secret-value"* ]]
    done
}

@test "desired:不用的欄位(User、MAC 等)照樣略過" {
    printf '名稱,允許登入,sudo,User,MAC\nhost-a,管理者,管理者,u,00:11\n' > "$T/a.csv"
    run bash "$S" desired --csv "$T/a.csv" --roles "$FX/roles.conf"
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "host-a	group-admins	group-admins	" ]
}

@test "import:新 CSV 少了原本納管的主機就報錯，不覆蓋" {
    printf '主機,允許登入,sudo,納管\nhost-a,管理者,管理者,Yes\nhost-b,管理者,管理者,Yes\nhost-c,管理者,,No\n' > "$T/old.csv"
    cp "$T/old.csv" "$T/old.bak"
    printf '名稱,允許登入,sudo,納管\nhost-a,管理者,管理者,Yes\n' > "$T/new.csv"
    run bash "$S" import --csv "$T/new.csv" --roles "$FX/roles.conf" --into "$T/old.csv"
    [ "$status" -ne 0 ]
    [[ "$output" == *"host-b"* ]]
    [[ "$output" != *"host-c"* ]]
    cmp "$T/old.csv" "$T/old.bak"
}

@test "import:--allow-removed 列出的主機可以拿掉，其他照樣檢查後覆蓋" {
    printf '主機,允許登入,sudo,納管\nhost-a,管理者,管理者,Yes\nhost-b,管理者,管理者,Yes\n' > "$T/old.csv"
    printf '名稱,允許登入,sudo,納管\nHOST-A,管理者,管理者,Yes\n' > "$T/new.csv"
    run bash "$S" import --csv "$T/new.csv" --roles "$FX/roles.conf" --into "$T/old.csv" --allow-removed host-b
    [ "$status" -eq 0 ]
    cmp "$T/new.csv" "$T/old.csv"
}

@test "import:新 CSV 有密碼類欄位時不覆蓋" {
    printf '主機,允許登入,sudo\nhost-a,管理者,管理者\n' > "$T/old.csv"
    cp "$T/old.csv" "$T/old.bak"
    printf '名稱,允許登入,sudo,Password\nhost-a,管理者,管理者,x\n' > "$T/new.csv"
    run bash "$S" import --csv "$T/new.csv" --roles "$FX/roles.conf" --into "$T/old.csv"
    [ "$status" -ne 0 ]
    cmp "$T/old.csv" "$T/old.bak"
}

@test "import:原本的表不存在時直接建立" {
    printf '名稱,允許登入,sudo\nhost-a,管理者,管理者\n' > "$T/new.csv"
    run bash "$S" import --csv "$T/new.csv" --roles "$FX/roles.conf" --into "$T/none.csv"
    [ "$status" -eq 0 ]
    cmp "$T/new.csv" "$T/none.csv"
}

many() {
    local h
    : > "$T/a.csv"
    { printf '主機,允許登入,sudo,保留本機帳號\n'; for h in "$@"; do mkhost "$h" "group-admins,group-users" group-admins; echo "$h,管理者,管理者,"; done; } > "$T/a.csv"
    { printf '#!/bin/bash\nall="$*"\n'
      printf 'for a in "$@"; do a="${a#*@}"; [ -d "%s/hosts/$a" ] && meet="$a"; done\n' "$T"
      cat <<'STUB'
kind=other; [[ "$all" != *"access-sync-host apply "* ]] || kind=apply
echo "$(date +%s%N) $meet $kind" >> "$T/log/order"
if [[ "$all" == *MH-ASKED* ]]; then
    IFS= read -r p
    echo "$meet" >> "$T/log/tried"
    [ ! -e "$T/badpw" ] || { echo "MH-ASKEDSorry" >&2; exit 1; }
    echo MH-ASKED >&2; exit 0
fi
case "$all" in *"access-sync-host ${WAITFOR:-none} "*) skip='' ;; *) skip=1 ;; esac
STUB
      echo 'if [ -z "$skip" ]; then'; meet_code; echo fi
      printf 'if [ -e "%s/hang-$meet" ] && [[ "$all" == *"access-sync-host apply "* ]]; then : > "%s/started"; exec sleep 60; fi\n' "$T" "$T"
      cat <<'STUB'
if [ -e "$T/offline" ] && [ ! -e "$T/seen-$meet" ] && [[ "$all" == *"access-sync-host collect"* ]]; then : > "$T/seen-$meet"; exit 255; fi
if [ -e "$T/back-$meet" ] && [[ "$all" == *"access-sync-host collect"* ]]; then
    if [ -e "$T/back-seen-$meet" ]; then sed -i 's/^simple_allow_groups = .*/simple_allow_groups = group-users/' "$T/hosts/$meet/etc/sssd/sssd.conf"; fi
    : > "$T/back-seen-$meet"
fi
if [ -e "$T/race-$meet" ] && [[ "$all" == *"access-sync-host collect"* ]]; then
    if [ -e "$T/race-seen" ]; then sed -i 's/^simple_allow_groups = .*/simple_allow_groups = group-admins/' "$T/hosts/$meet/etc/sssd/sssd.conf"; fi
    : > "$T/race-seen"
fi
STUB
      printf 'exec "%s/bin/ssh-real" "$@"\n' "$T"
    } > "$T/bin/ssh-new"
    chmod +x "$T/bin/ssh-new"
    mv "$T/bin/ssh" "$T/bin/ssh-real"; mv "$T/bin/ssh-new" "$T/bin/ssh"
}

@test "check 多台:同時收集，輸出照表格順序，連不上的不影響其他台" {
    many host-a host-b host-c
    rm -rf "$T/hosts/host-b"
    mkdir "$T/meet"
    WAITFOR=collect run_sync check --csv "$T/a.csv" --jobs 3
    echo "$output"
    [ "$status" -eq 3 ]
    [ -e "$T/overlap" ]
    [ "$(grep -o '^== host-.' <<< "$output" | tr -d '\n')" = '== host-a== host-b== host-c' ]
    [[ "$output" == *"host-c"*"登入群組多出"* ]]
    [ "$(cat "$(retry_list "$output")")" = host-b ]
}

@test "apply 多台:先一台，通過後其他台同時改" {
    many host-1 host-2 host-3 host-4 host-5
    mkdir "$T/meet"
    : > "$T/meet/solo"
    run_sync apply --csv "$T/a.csv" --hosts host-1,host-2,host-3,host-4,host-5
    echo "$output"
    [ "$status" -eq 0 ]
    for h in 1 2 3 4 5; do grep -qx 'simple_allow_groups = group-admins' "$T/hosts/host-$h/etc/sssd/sssd.conf"; done
    last1="$(awk '$2=="host-1"{t=$1} END{print t}' "$T/log/order")"
    first2="$(awk '$2!="host-1" && $3=="apply"{print $1; exit}' "$T/log/order")"
    [ "$last1" -lt "$first2" ]
}

@test "apply 多台:第一台之後真的有兩台同時" {
    many host-1 host-2 host-3 host-4
    bash "$S" apply --csv "$T/a.csv" --roles "$FX/roles.conf" --sudo-pw-file "$T/pw" --hosts host-1
    mkdir "$T/meet"
    WAITFOR=apply run_sync apply --csv "$T/a.csv" --hosts host-1,host-2,host-3,host-4
    echo "$output"
    [ "$status" -eq 0 ]
    [ -e "$T/overlap" ]
}

@test "apply 多台:第一台不用改時不算先試過，下一台驗證失敗其他台都不動" {
    many host-1 host-2 host-3 host-4 host-5
    bash "$S" apply --csv "$T/a.csv" --roles "$FX/roles.conf" --sudo-pw-file "$T/pw" --hosts host-1
    touch "$T/hosts/host-2.verify-fail"
    before="$(sha256sum "$T"/hosts/host-*/etc/sssd/sssd.conf)"
    run bash "$S" apply --csv "$T/a.csv" --roles "$FX/roles.conf" --login root --hosts host-1,host-2,host-3,host-4,host-5
    echo "$output"
    [ "$status" -eq 1 ]
    [ "$before" = "$(sha256sum "$T"/hosts/host-*/etc/sssd/sssd.conf)" ]
    [ "$(grep -c ' apply$' "$T/log/order")" -eq 2 ]
    [ "$(grep -o '^== host-.' <<< "$output" | tr -d '\n')" = '== host-1== host-2== host-3== host-4== host-5' ]
}

@test "apply 多台:檢查後第一台被別人改好時停下，其他台不動" {
    many host-1 host-2 host-3 host-4
    touch "$T/race-host-1"
    run_sync apply --csv "$T/a.csv" --hosts host-1,host-2,host-3,host-4
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"可能有人同時在改"* ]]
    not_applied="$(grep -c ' apply$' "$T/log/order" || true)"
    [ "$not_applied" -eq 0 ]
}

@test "apply 多台:檢查時連不上的主機恢復後不用改，不算先試過" {
    many host-1 host-2 host-3 host-4
    sed -i 's/^simple_allow_groups = .*/simple_allow_groups = group-admins/' "$T/hosts/host-1/etc/sssd/sssd.conf"
    touch "$T/offline"
    run_sync apply --csv "$T/a.csv" --hosts host-1,host-2,host-3,host-4
    echo "$output"
    [ "$status" -eq 1 ]
    [ -e "$T/seen-host-4" ]
    [ "$(grep -c ' apply$' "$T/log/order" || true)" -eq 0 ]
}

@test "apply 多台:檢查時不用改，之後變成要改的主機不動" {
    many host-1 host-2 host-3 host-4
    sed -i 's/^simple_allow_groups = .*/simple_allow_groups = group-admins/' "$T"/hosts/host-*/etc/sssd/sssd.conf
    touch "$T/back-host-2" "$T/back-host-3"
    run_sync apply --csv "$T/a.csv" --hosts host-1,host-2,host-3,host-4
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"可能有人同時在改"* ]]
    [ "$(grep -c ' apply$' "$T/log/order" || true)" -eq 0 ]
}

@test "apply 多台:第一台驗證失敗時還原，其他台不動，結束碼 1" {
    many host-a host-b host-c
    touch "$T/hosts/host-a.verify-fail"
    before="$(sha256sum "$T"/hosts/host-*/etc/sssd/sssd.conf)"
    run bash "$S" apply --csv "$T/a.csv" --roles "$FX/roles.conf" --login root --hosts host-a,host-b,host-c
    echo "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"已還原"* ]]
    [ "$before" = "$(sha256sum "$T"/hosts/host-*/etc/sssd/sssd.conf)" ]
    [ "$(cat "$(retry_list "$output")" | tr '\n' ' ')" = 'host-a host-b host-c ' ]
}

@test "apply 多台:sudo 密碼錯誤只試一台，都不修改" {
    many host-a host-b
    touch "$T/badpw"
    before="$(sha256sum "$T"/hosts/host-*/etc/sssd/sssd.conf)"
    run_sync apply --csv "$T/a.csv" --hosts host-a,host-b
    echo "$output"
    [ "$status" -eq 3 ]
    [ "$(cat "$T/log/tried")" = host-a ]
    [ "$before" = "$(sha256sum "$T"/hosts/host-*/etc/sssd/sssd.conf)" ]
}

@test "apply 多台:中斷時停下，說明逾時會自動還原，清掉暫存" {
    many host-a host-b
    touch "$T/hang-host-a"
    mkdir "$T/tmp"
    TMPDIR="$T/tmp" setsid bash "$S" apply --csv "$T/a.csv" --roles "$FX/roles.conf" --sudo-pw-file "$T/pw" --hosts host-a,host-b > "$T/out" 2>&1 3>&- &
    p=$!
    await "$T/started"
    kill -TERM "$p"
    rc=0; wait "$p" || rc=$?
    cat "$T/out"
    [ "$rc" -eq 143 ]
    grep -q '被中斷.*300 秒內自動還原' "$T/out"
    [ -z "$(ls -A "$T/tmp")" ]
    grep -qx 'simple_allow_groups = group-admins,group-users' "$T/hosts/host-b/etc/sssd/sssd.conf"
}

@test "--hosts-file:可以指定 SSH 目標，主機要在 CSV" {
    mkhost real-a "group-admins" group-admins
    csv 'host-a,管理者,管理者,' > "$T/a.csv"
    echo 'host-a real-a' > "$T/list"
    run_sync check --csv "$T/a.csv" --hosts-file "$T/list"
    echo "$output"
    [ "$status" -eq 0 ]
    echo host-q > "$T/list"
    run_sync apply --csv "$T/a.csv" --hosts-file "$T/list"
    [ "$status" -eq 1 ]
}
