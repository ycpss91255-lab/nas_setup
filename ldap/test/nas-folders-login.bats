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

teardown() { userdel axlin 2>/dev/null || true; userdel a.lin 2>/dev/null || true; rm -rf "$S" /home/a.lin; }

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
