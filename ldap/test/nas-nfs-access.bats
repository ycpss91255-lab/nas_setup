#!/usr/bin/env bats

load helper

S=/repo/ldap/nas-nfs-access.sh

no() { if "$@"; then return 1; fi; }
enc() { printf '%s' "$1" | base64 -w0 | sed 's/+/%2B/g; s#/#%2F#g; s/=/%3D/g'; }

nfs_xml() {
    local share="$1" access="$2" ips="$3" perm="${4:-}" n i out=""
    IFS=',' read -ra _ip <<< "$ips"; n=${#_ip[@]}
    rep() { local v="$1" o=""; for ((i = 0; i < n; i++)); do o+="${o:+,}$v"; done; printf '%s' "$o"; }
    [ -n "$perm" ] || perm="$(rep rw)"
    out="<shareNFS><shareName><![CDATA[$share]]></shareName><access><![CDATA[$access]]></access>"
    out+="<allowIp><![CDATA[$ips]]></allowIp><auth_sys><![CDATA[$(rep 1)]]></auth_sys>"
    out+="<krb5><![CDATA[$(rep 0)]]></krb5><krb5i><![CDATA[$(rep 0)]]></krb5i><krb5p><![CDATA[$(rep 0)]]></krb5p>"
    out+="<permission><![CDATA[$perm]]></permission><sync><![CDATA[0]]></sync><wdelay><![CDATA[1]]></wdelay><secure><![CDATA[1]]></secure>"
    out+="<squash_option><![CDATA[$(rep root_squash)]]></squash_option><anonymous_uid><![CDATA[$(rep 65534)]]></anonymous_uid>"
    out+="<anonymous_user><![CDATA[$(rep guest)]]></anonymous_user><anonymous_gid><![CDATA[$(rep 65534)]]></anonymous_gid>"
    out+="<anonymous_group><![CDATA[$(rep guest)]]></anonymous_group></shareNFS>"
    printf '<?xml version="1.0" encoding="UTF-8" ?>\n<QDocRoot version="1.0">\n%s\n<Result><![CDATA[0]]></Result></QDocRoot>\n' "$out" > "$T/nas/$share.xml"
}

fake_ssh() {
    cat > "$T/bin/ssh" <<STUB
#!/bin/bash
N="$T/nas"
printf 'ssh' >> "$T/log/calls"; printf ' %q' "\$@" >> "$T/log/calls"; echo >> "$T/log/calls"
[ "\$1" != -G ] || exit 255
[ ! -e "\$N/ssh-down" ] || exit 255
cmd="\${@: -1}"
[[ "\$cmd" == *"' rootacl "* ]] || exit 9
read -ra w <<< "\${cmd##*\' rootacl }"
cat > "\$N/rootacl-stdin"
mode="\${w[0]}"
for a in "\${w[@]:2}"; do
    s="\${a%%=*}"
    if [ "\$mode" = set ] && [ ! -e "\$N/ignore-acl-set" ]; then printf '%s' "\${a#*=}" > "\$N/\$s.acl"; fi
    printf '%s=%s\\n' "\$s" "\$(cat "\$N/\$s.acl")"
done
STUB
    chmod +x "$T/bin/ssh"
}

setup() {
    common_setup
    mkdir -p "$T/nas" "$T/bk"
    export HOME="$T/home"; mkdir -p "$HOME"
    printf 'adminpw-s3cret\n' > "$T/pw"; chmod 600 "$T/pw"
    : > "$T/nas/admin"
    for s in homes lab-share public-share; do nfs_xml "$s" TRUE 192.0.2.21,192.0.2.22; done
    cat > "$T/bin/curl" <<STUB
#!/bin/bash
N="$T/nas"
printf 'curl' >> "$T/log/calls"; printf ' %q' "\$@" >> "$T/log/calls"; echo >> "$T/log/calls"
url=""; declare -A P=(); body=""
while [ \$# -gt 0 ]; do
    case "\$1" in
        --data) body="\$2"; shift 2 ;;
        --data-urlencode) k="\${2%%=*}"; P[\$k]="\${2#*=}"; shift 2 ;;
        --max-time|-o|-w) shift 2 ;;
        -*) shift ;;
        *) url="\$1"; shift ;;
    esac
done
case "\$url" in
    *authLogout.cgi*) printf '%s\n' "\$body" > "\$N/logout-body"; echo '<QDocRoot/>' ;;
    *authLogin.cgi*)
        [ "\${body#@}" = "\$body" ] || body="\$(cat "\${body#@}")"
        printf '%s\n' "\$body" > "\$N/login-body"
        if [ -e "\$N/need2sv" ] && [[ "\$body" != *"security_code=\$(cat "\$N/need2sv")"* || ! -s "\$N/need2sv" ]]; then tag="\$(cat "\$N/need2sv-tag" 2>/dev/null || echo need_2sv)"; echo "<QDocRoot><authPassed><![CDATA[0]]></authPassed><\$tag><![CDATA[1]]></\$tag><isAdmin><![CDATA[1]]></isAdmin></QDocRoot>"; exit 0; fi
        if [ -e "\$N/badlogin" ]; then echo '<QDocRoot><authPassed><![CDATA[0]]></authPassed></QDocRoot>'; exit 0; fi
        adm=0; [ -e "\$N/admin" ] && adm=1
        echo "<QDocRoot><authPassed><![CDATA[1]]></authPassed><authSid><![CDATA[sid123]]></authSid><isAdmin><![CDATA[\$adm]]></isAdmin></QDocRoot>" ;;
    *action=set_share_nfs_control*)
        s="\${P[sharename]}"
        { for k in "\${!P[@]}"; do printf '%s=%s\n' "\$k" "\${P[\$k]}"; done; } | sort > "\$N/\$s.set"
        echo "\$s" >> "\$N/sets"
        printf 'UVRT:UVRTRA==' > "\$N/\$s.acl"
        if [ ! -e "\$N/ignore-set" ]; then
            f="\$N/\$s.xml"; x="\$(cat "\$f")"
            for k in allowIp permission squash_option auth_sys krb5 krb5i krb5p; do
                x="\$(sed "s#<\$k><!\[CDATA\[[^]]*\]\]></\$k>#<\$k><![CDATA[\${P[\$k]}]]></\$k>#" <<< "\$x")"
            done
            x="\$(sed "s#<anonymous_uid><!\[CDATA\[[^]]*\]\]>#<anonymous_uid><![CDATA[\${P[anonymous_user]}]]>#; s#<anonymous_gid><!\[CDATA\[[^]]*\]\]>#<anonymous_gid><![CDATA[\${P[anonymous_group]}]]>#" <<< "\$x")"
            printf '%s\n' "\$x" > "\$f"
        fi
        if [ "\$s" = "\$(cat "\$N/fail-set" 2>/dev/null)" ]; then echo '<QDocRoot><Result><![CDATA[-1]]></Result></QDocRoot>'; exit 0; fi
        echo '<QDocRoot><Result><![CDATA[0]]></Result></QDocRoot>' ;;
    *share_nfs_control*)
        s="\$(sed -n 's/.*sharename=\([^&]*\).*/\1/p' <<< "\$body")"
        [ -n "\$s" ] || s="\${P[sharename]}"
        s="\${s//%2D/-}"
        cat "\$N/\$s.xml" 2>/dev/null || echo '<QDocRoot><Result><![CDATA[-1]]></Result></QDocRoot>' ;;
    *) echo "unexpected url \$url" >&2; exit 7 ;;
esac
STUB
    chmod +x "$T/bin/curl"
    for s in homes lab-share public-share; do printf 'T1JJRy0lcw==:REVG' > "$T/nas/$s.acl"; done
    fake_ssh
    stub getent 'case "$2" in 192.0.2.21) echo "192.0.2.21      node-21.lab.example" ;; *) exit 2 ;; esac'
}
teardown() { common_teardown; }

run_s() { run bash "$S" "$@" --nas 192.0.2.10 --user admin --password-file "$T/pw" --backup-dir "$T/bk" --yes; }
field() { grep "^$2=" "$T/nas/$1.set" | cut -d= -f2-; }
ips_of() { sed -n 's/.*<allowIp><!\[CDATA\[\([^]]*\)\]\]>.*/\1/p' "$T/nas/$1.xml"; }

@test "nas-nfs-access:add 把 IP 加到三個標準資料夾,其他設定照舊" {
    run_s add --ip 192.0.2.25
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(sort "$T/nas/sets" | tr '\n' ' ')" = "homes lab-share public-share " ]
    for s in homes lab-share public-share; do
        [ "$(field "$s" allowIp)" = "192.0.2.21,192.0.2.22,192.0.2.25" ]
        [ "$(field "$s" permission)" = "rw,rw,rw" ]
        [ "$(field "$s" squash_option)" = "root_squash,root_squash,root_squash" ]
        [ "$(field "$s" anonymous_user)" = "65534,65534,65534" ]
        [ "$(field "$s" anonymous_group)" = "65534,65534,65534" ]
        [ "$(field "$s" auth_sys)" = "1,1,1" ]
        [ "$(field "$s" krb5)" = "0,0,0" ]
        [ "$(field "$s" access)" = "TRUE" ]
        [ "$(field "$s" sync)" = "0" ]
        [ "$(field "$s" wdelay)" = "1" ]
        [ "$(field "$s" secure)" = "1" ]
    done
}

@test "nas-nfs-access:改之前先備份每個資料夾的設定(600)" {
    run_s add --ip 192.0.2.25
    [ "$status" -eq 0 ]
    for s in homes lab-share public-share; do
        f="$(ls "$T"/bk/*"$s".pre.xml)"
        grep -q '192.0.2.21,192.0.2.22]]' "$f"
        no grep -q '192.0.2.25' "$f"
        [ "$(stat -c %a "$f")" = 600 ]
    done
}

@test "nas-nfs-access:已經在名單裡就不改(可重複執行)" {
    run_s add --ip 192.0.2.22
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$T/nas/sets" ]
}

@test "nas-nfs-access:remove 拿掉 IP,其他主機各自的設定對齊不變" {
    nfs_xml homes TRUE 192.0.2.21,192.0.2.25,192.0.2.22 rw,rw,ro
    run_s remove --ip 192.0.2.25
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(field homes allowIp)" = "192.0.2.21,192.0.2.22" ]
    [ "$(field homes permission)" = "rw,ro" ]
    [ "$(ips_of homes)" = "192.0.2.21,192.0.2.22" ]
}

@test "nas-nfs-access:remove 不在名單裡就不改" {
    run_s remove --ip 192.0.2.99
    [ "$status" -eq 0 ]
    [ ! -e "$T/nas/sets" ]
}

@test "nas-nfs-access:remove 後名單會變空時停止" {
    for s in homes lab-share public-share; do nfs_xml "$s" TRUE 192.0.2.25; done
    run_s remove --ip 192.0.2.25
    [ "$status" -ne 0 ]
    [ ! -e "$T/nas/sets" ]
}

@test "nas-nfs-access:--share 只改指定的資料夾" {
    run_s add --ip 192.0.2.25 --share homes
    [ "$status" -eq 0 ]
    [ "$(cat "$T/nas/sets")" = "homes" ]
}

@test "nas-nfs-access:沒有開 NFS 的資料夾停止,任何資料夾都不改" {
    nfs_xml public-share FALSE 192.0.2.21,192.0.2.22
    run_s add --ip 192.0.2.25
    [ "$status" -ne 0 ]
    [[ "$output" == *"public-share"* ]]
    [ ! -e "$T/nas/sets" ]
}

@test "nas-nfs-access:各欄位筆數和 IP 數不同時停止,不改" {
    nfs_xml lab-share TRUE 192.0.2.21,192.0.2.22 rw,rw,rw,rw
    run_s add --ip 192.0.2.25
    [ "$status" -ne 0 ]
    [ ! -e "$T/nas/sets" ]
}

@test "nas-nfs-access:讀不到資料夾設定時停止" {
    rm -f "$T/nas/lab-share.xml"
    run_s add --ip 192.0.2.25
    [ "$status" -ne 0 ]
    [ ! -e "$T/nas/sets" ]
}

@test "nas-nfs-access:帳號不是 NAS 管理員時停止" {
    rm -f "$T/nas/admin"
    run_s add --ip 192.0.2.25
    [ "$status" -ne 0 ]
    [ ! -e "$T/nas/sets" ]
}

@test "nas-nfs-access:登入失敗時停止" {
    : > "$T/nas/badlogin"
    run_s add --ip 192.0.2.25
    [ "$status" -ne 0 ]
    [ ! -e "$T/nas/sets" ]
}

@test "nas-nfs-access:帳號開了兩步驟驗證時說明原因並停止" {
    : > "$T/nas/need2sv"
    run_s add --ip 192.0.2.25
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"兩步驟驗證"* ]]
    [ ! -e "$T/nas/sets" ]
}

@test "nas-nfs-access:兩步驟驗證用 --otp 帶驗證碼,驗證碼不出現在 curl 參數" {
    printf '246810' > "$T/nas/need2sv"
    run_s add --ip 192.0.2.25 --otp 246810
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(sort "$T/nas/sets" | tr '\n' ' ')" = "homes lab-share public-share " ]
    grep -q 'security_code=246810' "$T/nas/login-body"
    grep -qF "pwd=$(enc adminpw-s3cret)" "$T/nas/login-body"
    no grep -q '246810' "$T/log/calls"
}

@test "nas-nfs-access:兩步驟驗證碼錯誤時停止,不改" {
    printf '246810' > "$T/nas/need2sv"
    run_s add --ip 192.0.2.25 --otp 999999
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"驗證碼"* ]]
    [ ! -e "$T/nas/sets" ]
}

@test "nas-nfs-access:沒有 --otp 時在終端機問兩步驟驗證碼" {
    printf '246810' > "$T/nas/need2sv"
    run script -qec "bash $S list --nas 192.0.2.10 --user admin --password-file $T/pw --backup-dir $T/bk" /dev/null < <(printf '\n246810\n')
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"請輸入兩步驟驗證碼:"* ]]
    [[ "$output" == *"lab-share"* ]]
}

@test "nas-nfs-access:--otp 格式不對時停止,不連線" {
    run_s add --ip 192.0.2.25 --otp '12;3'
    [ "$status" -ne 0 ]
    [ ! -e "$T/log/calls" ]
}

@test "nas-nfs-access:沒給 --user 也沒有終端機時停止,不連線,沒有預設帳號" {
    run bash "$S" list --nas 192.0.2.10 --password-file "$T/pw" --backup-dir "$T/bk" < /dev/null
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--user"* ]]
    [ ! -e "$T/log/calls" ]
    no grep -q 'USER_NAME="admin"' "$S"
}

@test "nas-nfs-access:沒給 --user 時在終端機問帳號" {
    run script -qec "bash $S list --nas 192.0.2.10 --password-file $T/pw --backup-dir $T/bk" /dev/null <<< "opsnas"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"NAS 帳號: "* ]]
    grep -q '^user=opsnas&' "$T/nas/login-body"
}

@test "nas-nfs-access:有終端機時問帳號,--user 是預設值,直接 Enter 就用它" {
    run script -qec "bash $S list --nas 192.0.2.10 --user admin --password-file $T/pw --backup-dir $T/bk" /dev/null <<< ""
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"NAS 帳號 [admin]: "* ]]
    grep -q '^user=admin&' "$T/nas/login-body"
}

@test "nas-nfs-access:有預設帳號時輸入別的帳號會改用輸入的" {
    run script -qec "bash $S list --nas 192.0.2.10 --user admin --password-file $T/pw --backup-dir $T/bk" /dev/null <<< "opsnas"
    [ "$status" -eq 0 ]
    grep -q '^user=opsnas&' "$T/nas/login-body"
}

@test "nas-nfs-access:沒有密碼檔時在終端機問密碼,不顯示密碼" {
    run script -qec "bash $S list --nas 192.0.2.10 --user admin --backup-dir $T/bk" /dev/null < <(printf '\ntty-s3cret\n')
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"NAS admin 的密碼: "* ]]
    grep -qF "pwd=$(enc tty-s3cret)&" "$T/nas/login-body"
}

@test "nas-nfs-access:沒有密碼檔也沒有終端機時停止,不連線" {
    run bash "$S" list --nas 192.0.2.10 --user admin --backup-dir "$T/bk" < /dev/null
    [ "$status" -ne 0 ]
    [ ! -e "$T/log/calls" ]
}

@test "nas-nfs-access:--config 讀 NAS_SSH 與 NAS_USER" {
    stub ssh 'case "$*" in "-G nas-alias") echo "hostname 192.0.2.10" ;; *) exit 255 ;; esac'
    printf 'NAS_SSH=nas-alias\nNAS_USER=cfgadmin\nOTHER=x\n' > "$T/site.conf"
    run bash "$S" list --config "$T/site.conf" --password-file "$T/pw" --backup-dir "$T/bk" < /dev/null
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q '^user=cfgadmin&' "$T/nas/login-body"
    grep -q 'https://192.0.2.10/cgi-bin/authLogin.cgi' "$T/log/calls"
}

@test "nas-nfs-access:--user 優先於設定檔的 NAS_USER" {
    printf 'NAS_USER=cfgadmin\n' > "$T/site.conf"
    run bash "$S" list --config "$T/site.conf" --nas 192.0.2.10 --user admin --password-file "$T/pw" --backup-dir "$T/bk" < /dev/null
    [ "$status" -eq 0 ]
    grep -q '^user=admin&' "$T/nas/login-body"
}

@test "nas-nfs-access:一次加多個 --ip,只登入一次" {
    run_s add --ip 192.0.2.25 --ip 192.0.2.26
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(grep -c authLogin.cgi "$T/log/calls")" -eq 1 ]
    [ "$(sort "$T/nas/sets" | tr '\n' ' ')" = "homes lab-share public-share " ]
    for s in homes lab-share public-share; do
        [ "$(field "$s" allowIp)" = "192.0.2.21,192.0.2.22,192.0.2.25,192.0.2.26" ]
        [ "$(field "$s" permission)" = "rw,rw,rw,rw" ]
        [ "$(field "$s" squash_option)" = "root_squash,root_squash,root_squash,root_squash" ]
        [ "$(field "$s" auth_sys)" = "1,1,1,1" ]
    done
}

@test "nas-nfs-access:--ip 可以用逗號分隔,重複的只加一次" {
    run_s add --ip 192.0.2.25,192.0.2.26 --ip 192.0.2.25
    [ "$status" -eq 0 ]
    [ "$(field homes allowIp)" = "192.0.2.21,192.0.2.22,192.0.2.25,192.0.2.26" ]
}

@test "nas-nfs-access:多個 --ip 裡已經在名單的不重複加" {
    run_s add --ip 192.0.2.22 --ip 192.0.2.26
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(field homes allowIp)" = "192.0.2.21,192.0.2.22,192.0.2.26" ]
}

@test "nas-nfs-access:多個 --ip 都已經在名單就不改" {
    run_s add --ip 192.0.2.21 --ip 192.0.2.22
    [ "$status" -eq 0 ]
    [ ! -e "$T/nas/sets" ]
}

@test "nas-nfs-access:一次 remove 多個 --ip,其他主機的選項不變" {
    nfs_xml homes TRUE 192.0.2.21,192.0.2.25,192.0.2.22,192.0.2.26 rw,rw,ro,rw
    run_s remove --ip 192.0.2.25 --ip 192.0.2.26 --share homes
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(field homes allowIp)" = "192.0.2.21,192.0.2.22" ]
    [ "$(field homes permission)" = "rw,ro" ]
}

@test "nas-nfs-access:一次 remove 多個 --ip 會讓名單變空時停止" {
    run_s remove --ip 192.0.2.21 --ip 192.0.2.22
    [ "$status" -ne 0 ]
    [ ! -e "$T/nas/sets" ]
}

@test "nas-nfs-access:多個 --ip 有一個格式不對就停止,不連線" {
    run_s add --ip 192.0.2.25 --ip 192.0.2.300
    [ "$status" -ne 0 ]
    [ ! -e "$T/log/calls" ]
}

@test "nas-nfs-access:密碼的 base64 含 + / = 時做 URL 編碼" {
    printf 'ab~\n' > "$T/pw"
    run_s list
    [ "$status" -eq 0 ]
    grep -qF "pwd=YWJ%2B&" "$T/nas/login-body"
}

@test "nas-nfs-access:登入回 need_2_step_verification 也問驗證碼" {
    printf '246810' > "$T/nas/need2sv"; printf 'need_2_step_verification' > "$T/nas/need2sv-tag"
    run_s list --otp 246810
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q 'security_code=246810' "$T/nas/login-body"
}

@test "nas-nfs-access:回應的資料夾名稱不對時停止,不改" {
    sed -i 's/<shareName><!\[CDATA\[lab-share\]\]>/<shareName><![CDATA[other]]>/' "$T/nas/lab-share.xml"
    run_s add --ip 192.0.2.25
    [ "$status" -ne 0 ]
    [ ! -e "$T/nas/sets" ]
}

@test "nas-nfs-access:回應缺少名單欄位時停止,不改" {
    sed -i 's#<allowIp>[^/]*</allowIp>##; s#<permission>[^/]*</permission>##' "$T/nas/homes.xml"
    run_s add --ip 192.0.2.25
    echo "$output"
    [ "$status" -ne 0 ]
    [ ! -e "$T/nas/sets" ]
}

@test "nas-nfs-access:欄位有空值或結尾多逗號時停止,不改" {
    nfs_xml homes TRUE 192.0.2.21,192.0.2.22 rw,rw,
    run_s add --ip 192.0.2.25
    [ "$status" -ne 0 ]
    [ ! -e "$T/nas/sets" ]
    nfs_xml homes TRUE 192.0.2.21,192.0.2.22 rw,
    run_s add --ip 192.0.2.25
    [ "$status" -ne 0 ]
    [ ! -e "$T/nas/sets" ]
}

@test "nas-nfs-access:remove 拿掉同一個 IP 的每一筆" {
    nfs_xml homes TRUE 192.0.2.25,192.0.2.21,192.0.2.25 rw,ro,rw
    run_s remove --ip 192.0.2.25 --share homes
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(field homes allowIp)" = "192.0.2.21" ]
    [ "$(field homes permission)" = "ro" ]
}

@test "nas-nfs-access:第二個資料夾失敗時停,列出已改好的和狀態不明的" {
    printf 'lab-share' > "$T/nas/fail-set"
    run_s add --ip 192.0.2.25
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(cat "$T/nas/sets" | tr '\n' ' ')" = "homes lab-share " ]
    [[ "$output" == *"已經改好的:homes"* ]]
    [[ "$output" == *"lab-share"*"狀態不明"* ]]
}

@test "nas-nfs-access:備份檔名含 NAS 位址,不會互相覆寫" {
    run_s add --ip 192.0.2.25
    [ "$status" -eq 0 ]
    ls "$T"/bk/ | grep -q '192.0.2.10'
}

@test "nas-nfs-access:套用後讀回來不對時失敗,後面的資料夾不改" {
    : > "$T/nas/ignore-set"
    run_s add --ip 192.0.2.25
    [ "$status" -ne 0 ]
    [ "$(wc -l < "$T/nas/sets")" -eq 1 ]
}

@test "nas-nfs-access:remove 的 IP 還在名單的網段裡時失敗並說明" {
    nfs_xml homes TRUE 192.0.2.0/24
    run_s remove --ip 192.0.2.25 --share homes
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"網段"* ]]
    [ ! -e "$T/nas/sets" ]
}

@test "nas-nfs-access:密碼不出現在 curl 參數,登入後登出" {
    run_s add --ip 192.0.2.25
    [ "$status" -eq 0 ]
    b64="$(printf 'adminpw-s3cret' | base64 -w0)"
    no grep -q 'adminpw-s3cret' "$T/log/calls"
    no grep -qF "$b64" "$T/log/calls"
    grep -qF "pwd=$(enc adminpw-s3cret)" "$T/nas/login-body"
    grep -q 'authLogout.cgi' "$T/log/calls"
    grep -q 'logout=1' "$T/nas/logout-body"
}

@test "nas-nfs-access:密碼檔權限不是 600 時停止,不連線" {
    chmod 644 "$T/pw"
    run_s add --ip 192.0.2.25
    [ "$status" -ne 0 ]
    [[ "$output" == *"600"* ]]
    [ ! -e "$T/log/calls" ]
}

@test "nas-nfs-access:IP 格式不對時停止,不連線" {
    run_s add --ip '192.0.2.25;x'
    [ "$status" -ne 0 ]
    [ ! -e "$T/log/calls" ]
    run_s add --ip 192.0.2.256
    [ "$status" -ne 0 ]
    [ ! -e "$T/log/calls" ]
}

@test "nas-nfs-access:--dry-run 只列出會改什麼" {
    run_s add --ip 192.0.2.25 --dry-run
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$T/nas/sets" ]
    [[ "$output" == *"homes"* ]]
}

@test "nas-nfs-access:list 三個資料夾相同時只列一次,每行一台,顯示主機名稱" {
    run_s list
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"三個資料夾的清單相同"* ]]
    grep -qx '  node-21 (192.0.2.21)' <<< "$output"
    grep -qx '  192.0.2.22' <<< "$output"
    [ "$(grep -c '192.0.2.21' <<< "$output")" -eq 1 ]
    [ ! -e "$T/nas/sets" ]
}

@test "nas-nfs-access:list 資料夾清單不同時分開列,有中文標題" {
    nfs_xml lab-share TRUE 192.0.2.21
    run_s list
    echo "$output"
    [ "$status" -eq 0 ]
    no grep -q '清單相同' <<< "$output"
    grep -q '^homes(共 2 台)' <<< "$output"
    grep -q '^lab-share(共 1 台)' <<< "$output"
    [ "$(grep -c 'node-21 (192.0.2.21)' <<< "$output")" -eq 3 ]
}

@test "nas-nfs-access:list 先用 NAS 的 DNS 反查名稱,查不到才用本機" {
    stub dig 'case "$*" in *"-x 192.0.2.22"*"@192.0.2.10"*) echo "nas-22.lab.example." ;; *) exit 0 ;; esac'
    stub getent 'case "$2" in 192.0.2.21) echo "192.0.2.21      node-21.lab.example" ;; 192.0.2.22) echo "192.0.2.22      ip.local-alias" ;; *) exit 2 ;; esac'
    run_s list
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx '  nas-22 (192.0.2.22)' <<< "$output"
    grep -qx '  node-21 (192.0.2.21)' <<< "$output"
}

@test "nas-nfs-access:兩步驟驗證碼輸入時會顯示,密碼不顯示" {
    grep -qE "tty_read \"NAS \\\$\{USER_NAME\} 的密碼: \" 1" "$S"
    grep -qE "tty_read '請輸入兩步驟驗證碼: ' 0" "$S"
}

@test "nas-nfs-access:shellcheck 沒有警告" {
    LC_ALL=C.UTF-8 run shellcheck -S warning -x "$S"
    echo "$output"
    [ "$status" -eq 0 ]
}

@test "nas-nfs-access:腳本沒有註解行" {
    run grep -nE '^\s*#([^!]|$)' "$S"
    [ "$status" -ne 0 ]
}

@test "nas-nfs-access:存檔後三個資料夾根目錄的 ACL 改回存檔前的樣子" {
    run_s add --ip 192.0.2.25
    echo "$output"
    [ "$status" -eq 0 ]
    for s in homes lab-share public-share; do [ "$(cat "$T/nas/$s.acl")" = 'T1JJRy0lcw==:REVG' ]; done
    grep -q '^ssh -T 192.0.2.10 ' "$T/log/calls"
    grep -q 'setxattr' "$T/nas/rootacl-stdin"
}

@test "nas-nfs-access:remove 後根目錄的 ACL 也改回存檔前的樣子" {
    run_s remove --ip 192.0.2.22
    echo "$output"
    [ "$status" -eq 0 ]
    for s in homes lab-share public-share; do [ "$(cat "$T/nas/$s.acl")" = 'T1JJRy0lcw==:REVG' ]; done
}

@test "nas-nfs-access:存檔前的根目錄 ACL 存在備份資料夾(600)" {
    run_s add --ip 192.0.2.25
    [ "$status" -eq 0 ]
    for s in homes lab-share public-share; do
        f="$(ls "$T"/bk/*"-$s".root-acl)"
        [ "$(cat "$f")" = "$s=T1JJRy0lcw==:REVG" ]
        [ "$(stat -c %a "$f")" = 600 ]
    done
}

@test "nas-nfs-access:讀不到根目錄 ACL(ssh 連不上)時全部都不改" {
    touch "$T/nas/ssh-down"
    run_s add --ip 192.0.2.25
    echo "$output"
    [ "$status" -ne 0 ]
    [ ! -e "$T/nas/sets" ]
    [[ "$output" == *"根目錄"* ]]
}

@test "nas-nfs-access:改回後讀回來不一樣就停止" {
    touch "$T/nas/ignore-acl-set"
    run_s add --ip 192.0.2.25
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(cat "$T/nas/sets")" = homes ]
    [[ "$output" == *"根目錄"* ]]
}

@test "nas-nfs-access:--dry-run 和 list 不碰根目錄 ACL" {
    run_s add --ip 192.0.2.25 --dry-run
    [ "$status" -eq 0 ]
    run_s list
    [ "$status" -eq 0 ]
    no grep -q 'rootacl' "$T/log/calls"
}

@test "nas-nfs-access:--ssh 與設定檔的 NAS_SSH 指定改根目錄 ACL 用的 ssh 名稱" {
    run_s add --ip 192.0.2.25 --ssh nas-admin
    [ "$status" -eq 0 ]
    grep -q '^ssh -T nas-admin .*rootacl get' "$T/log/calls"
    rm -f "$T/log/calls" "$T/nas/sets"
    printf 'NAS_SSH=nas-cfg\n' > "$T/site.conf"
    run_s add --ip 192.0.2.26 --config "$T/site.conf"
    [ "$status" -eq 0 ]
    grep -q '^ssh -T nas-cfg .*rootacl set' "$T/log/calls"
}

@test "nas-nfs-access:已經在名單裡、不用改時不碰根目錄 ACL" {
    run_s add --ip 192.0.2.22
    [ "$status" -eq 0 ]
    no grep -q 'rootacl' "$T/log/calls"
}

@test "nas-nfs-access:--no-user-prompt 時有終端機也不問帳號,直接用 --user" {
    run script -qec "bash $S list --nas 192.0.2.10 --user admin --no-user-prompt --password-file $T/pw --backup-dir $T/bk" /dev/null <<< "opsnas"
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" != *"NAS 帳號"* ]]
    grep -q '^user=admin&' "$T/nas/login-body"
}

@test "nas-nfs-access:--no-user-prompt 但沒有帳號時停止,不連線" {
    run script -qec "bash $S list --nas 192.0.2.10 --no-user-prompt --password-file $T/pw --backup-dir $T/bk" /dev/null <<< "opsnas"
    [ "$status" -ne 0 ]
    [ ! -e "$T/log/calls" ]
}
