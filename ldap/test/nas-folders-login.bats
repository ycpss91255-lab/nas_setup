#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"; export S; chmod 755 "$S"
    export PATH="$S/bin:$PATH"
    mkdir -p "$S/bin" /home/a.lin
    chown 1000001:1000000 /home/a.lin
    printf '#!/bin/sh\n[ "$1" = -s ] && { echo "$4:*:1000001:1000000:x:/home/$4:/bin/bash"; exit; }\nexec /usr/bin/getent "$@"\n' > "$S/bin/getent"
    printf '#!/bin/bash\nexec /usr/bin/setpriv "${@/--init-groups/--clear-groups}"\n' > "$S/bin/setpriv"
    chmod +x "$S/bin/getent" "$S/bin/setpriv"
    echo "shared share nas-share" > "$S/conf"
    bash -c 'source /repo/ldap/install-nas-folders.sh
        HOOK="$S/hook"; CONF="$S/conf"; MNT_BASE="$S/nas"; write_hook' >/dev/null
}

teardown() { userdel axlin 2>/dev/null || true; userdel a.lin 2>/dev/null || true; groupdel lgrp-other 2>/dev/null || true; groupdel lgrp-member 2>/dev/null || true; rm -rf "$S" /home/a.lin; }

login() { PAM_TYPE=open_session PAM_USER="$1" run bash "$S/hook"; echo "$output"; }

@test "登入:LDAP 帳號名稱含「.」,不能誤認成別的本機帳號" {
    useradd -M axlin
    login a.lin
    [ "$(readlink /home/a.lin/nas-share)" = "$S/nas/share" ]
}

@test "登入:本機帳號不處理" {
    echo "a.lin:x:1000001:1000000::/home/a.lin:/bin/sh" >> /etc/passwd
    login a.lin
    sed -i '/^a\.lin:/d' /etc/passwd
    [ ! -L /home/a.lin/nas-share ]
}

group_env() {
    GRP_OK="$(getent group 1000000 | cut -d: -f1 || true)"
    [ -n "$GRP_OK" ] || { groupadd -g 1000000 lgrp-member; GRP_OK=lgrp-member; }
    groupadd -g 1000555 lgrp-other 2>/dev/null || true
    printf 'nas 127.0.0.1\nshared lab-share nas-lab-share\nshared public-share nas-public-share\nlink lab-share nas-share\n' > "$S/conf"
    useradd -M -u 1000001 -g 1000000 -d /home/a.lin a.lin
    sed -i '/^a\.lin:/d' /etc/passwd
    printf '#!/bin/sh\ncase "$1 $2 $3" in "-s sss passwd") echo "$4:*:1000001:1000000:x:/home/$4:/bin/bash"; exit ;; "-s sss group") exec /usr/bin/getent group "$4" ;; "-s sss initgroups") echo "$4 1000000"; exit ;; esac\nexec /usr/bin/getent "$@"\n' > "$S/bin/getent"
    printf '#!/bin/sh\necho "$*" >> "%s/syslog"\n' "$S" > "$S/bin/logger"; chmod +x "$S/bin/logger"
    bash -c 'source /repo/ldap/install-nas-folders.sh
        HOOK="$S/hook"; CONF="$S/conf"; GROUPS_CONF="$S/groups"; MNT_BASE="$S/nas"; write_hook' >/dev/null
}
groups_of() { printf '%s\n' "$@" > "$S/groups"; }
links() { (cd /home/a.lin && for l in nas-lab-share nas-public-share nas-share; do [ -L "$l" ] && printf '%s ' "$l"; done; true); }

@test "登入:沒有群組對照檔時全部建立" {
    group_env
    login a.lin
    [ "$(links)" = "nas-lab-share nas-public-share nas-share " ]
}

@test "登入:群組成員建立限定的連結,任一群組符合即可" {
    group_env
    groups_of "lab-share lgrp-other" "lab-share $GRP_OK"
    login a.lin
    [ "$(links)" = "nas-lab-share nas-public-share nas-share " ]
}

@test "登入:非成員不建立限定資料夾的連結,舊相容連結同一條件" {
    group_env
    groups_of "lab-share lgrp-other"
    login a.lin
    [ "$(links)" = "nas-public-share " ]
}

@test "登入:非成員已有的本系統連結移除,含指向舊 share 的相容連結" {
    group_env
    ln -s "$S/nas/lab-share" /home/a.lin/nas-lab-share
    ln -s "$S/nas/share" /home/a.lin/nas-share
    groups_of "lab-share lgrp-other"
    login a.lin
    [ "$(links)" = "nas-public-share " ]
}

@test "登入:非成員的同名連結指向 NAS 以外或同名檔案,不動它" {
    group_env
    ln -s /srv/other /home/a.lin/nas-lab-share
    : > /home/a.lin/nas-share
    groups_of "lab-share lgrp-other"
    login a.lin
    [ "$(readlink /home/a.lin/nas-lab-share)" = /srv/other ]
    [ -f /home/a.lin/nas-share ]
}

@test "登入:查不到群組時維持原狀,已有的保留、沒有的不建" {
    group_env
    ln -s "$S/nas/lab-share" /home/a.lin/nas-lab-share
    groups_of "lab-share lgrp-missing"
    login a.lin
    [ "$(links)" = "nas-lab-share nas-public-share " ]
    grep -q '查不到群組' "$S/syslog"
}

@test "登入:群組只查 LDAP,本機同名群組不算數" {
    group_env
    sed -i 's|exec /usr/bin/getent group "$4"|echo "$4:*:1000000:"; exit|' "$S/bin/getent"
    sed -i 's|^exec /usr/bin/getent "\$@"|[ "$1" = group ] \&\& { echo "$2:*:4000:"; exit; }\n&|' "$S/bin/getent"
    groups_of "lab-share lgrp-other"
    login a.lin
    [ "$(links)" = "nas-lab-share nas-public-share nas-share " ]
}

@test "登入:群組查詢卡住時逾時當成查不到,只查一次,其他連結照常建立" {
    group_env
    ln -s "$S/nas/lab-share" /home/a.lin/nas-lab-share
    sed -i "s|exec /usr/bin/getent group \"\$4\"|echo x >> $S/lookups; sleep 30|" "$S/bin/getent"
    groups_of "lab-share lgrp-other"
    SECONDS=0
    login a.lin
    [ "$SECONDS" -lt 10 ]
    [ "$(wc -l < "$S/lookups")" -eq 1 ]
    [ "$(links)" = "nas-lab-share nas-public-share " ]
}

@test "登入:群組查詢回傳的內容沒有 GID 時維持原狀" {
    group_env
    ln -s "$S/nas/lab-share" /home/a.lin/nas-lab-share
    sed -i 's|exec /usr/bin/getent group "$4"|echo "getent (GNU libc) 2.43"; exit|' "$S/bin/getent"
    groups_of "lab-share lgrp-other"
    login a.lin
    [ "$(links)" = "nas-lab-share nas-public-share " ]
}

@test "登入:查詢卡住的群組很多時有總時限,其他連結照常建立" {
    group_env
    sed -i 's|exec /usr/bin/getent group "$4"|sleep 30|' "$S/bin/getent"
    groups_of "lab-share g1" "lab-share g2" "lab-share g3" "lab-share g4" "lab-share g5" "lab-share g6" "lab-share g7" "lab-share g8" "lab-share g9" "lab-share g10"
    SECONDS=0
    login a.lin
    [ "$SECONDS" -lt 15 ]
    [ "$(links)" = "nas-public-share " ]
}

@test "登入:多個受限資料夾時使用者的群組只查一次" {
    group_env
    sed -i 's|echo "$4 1000000"; exit|echo x >> '"$S"'/lookups; exit 1|' "$S/bin/getent"
    groups_of "lab-share lgrp-other" "public-share lgrp-other"
    login a.lin
    [ "$(wc -l < "$S/lookups")" -eq 1 ]
    [ "$(links)" = "" ]
}

@test "登入:補充群組查不到時維持原狀,不能只憑主要群組就移除" {
    group_env
    ln -s "$S/nas/lab-share" /home/a.lin/nas-lab-share
    sed -i 's|echo "$4 1000000"; exit|echo "$4"; exit|' "$S/bin/getent"
    groups_of "lab-share lgrp-other"
    login a.lin
    [ "$(links)" = "nas-lab-share nas-public-share " ]
}

@test "登入:補充群組裡的成員也算,本機群組不算" {
    group_env
    sed -i 's|echo "$4 1000000"; exit|echo "$4 1000000 1000555"; exit|' "$S/bin/getent"
    groups_of "lab-share lgrp-other"
    login a.lin
    [ "$(links)" = "nas-lab-share nas-public-share nas-share " ]
}
