#!/usr/bin/env bats

load helper

setup() {
    common_setup
    stub apt-get
    stub systemctl "case \"\$1 \${@: -1}\" in 'stop '*.mount) m=\"\${@: -1}\"; sed -i \"\\#^\${m%.mount}\\\$#d\" $T/mounted ;; esac"
    stub timeout 'case "$*" in *systemctl*|*getent*|*" id "*) shift; exec "$@" ;; esac; exit 0'
    stub systemd-escape 'echo "${@: -1}.${2#--suffix=}"'
    stub pam-auth-update 'echo "session optional pam_exec.so /usr/local/sbin/nas-folders-login" >> /etc/pam.d/common-session'
    stub umount "sed -i \"\\#^\${@: -1}\\\$#d\" $T/mounted"
    cat > "$T/bin/findmnt" <<STUB
#!/bin/bash
echo "findmnt \$*" >> "$T/log/calls"
case "\$1" in --verify) exit 0 ;; -rn) sed 's#^/mnt/nas/\\(.*\\)\$#&  192.0.2.10:/\\1 rw,addr=192.0.2.10#' "$T/mounted"; exit 0 ;; esac
grep -qx -- "\${@: -1}" "$T/mounted"
STUB
    chmod +x "$T/bin/findmnt"
    : > "$T/mounted"
    cp -a /etc/fstab "$T/fstab.orig"
    cp -a /etc/pam.d/common-session "$T/cs.orig"
    cp -a /etc/passwd "$T/passwd.orig"
    sed -i '/^ubuntu:/d' /etc/passwd
    rm -f /etc/nas-folders.conf /etc/nas-folders-groups.conf
}
teardown() {
    cp -a "$T/fstab.orig" /etc/fstab
    cp -a "$T/cs.orig" /etc/pam.d/common-session
    cp -a "$T/passwd.orig" /etc/passwd
    rm -rf /home/ldapu
    rm -rf /etc/nas-folders.conf /etc/nas-folders-groups.conf /mnt/nas /usr/local/sbin/nas-folders-login /usr/share/pam-configs/nas-folders /etc/fstab.bak-nas-folders
    common_teardown
}
inst() { bash /repo/ldap/install-nas-folders.sh install --nas 192.0.2.10 --yes "$@"; }
block() { awk '/^# BEGIN nas-folders/{p=1;next} /^# END nas-folders/{p=0} p' /etc/fstab; }
mounted() { printf '%s\n' "$@" > "$T/mounted"; }

@test "install-nas-folders:預設掛 homes、lab-share、public-share 三個 nfs4" {
    mounted /mnt/nas/homes /mnt/nas/lab-share /mnt/nas/public-share
    run inst
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(block | awk '{print $2}' | tr '\n' ' ')" = "/mnt/nas/homes /mnt/nas/lab-share /mnt/nas/public-share " ]
    [ "$(block | awk '$3=="nfs4"' | wc -l)" -eq 3 ]
    grep -qx 'shared lab-share nas-lab-share' /etc/nas-folders.conf
    grep -qx 'shared public-share nas-public-share' /etc/nas-folders.conf
    ! grep -q '^shared share ' /etc/nas-folders.conf
}

@test "install-nas-folders:pam_exec 只在 open_session 時執行" {
    mounted /mnt/nas/homes /mnt/nas/lab-share /mnt/nas/public-share
    run inst
    [ "$status" -eq 0 ]
    local line
    line=$(grep -F 'pam_exec.so' /usr/share/pam-configs/nas-folders | tr -s '\t ' ' ')
    [ "${line# }" = "optional pam_exec.so quiet type=open_session /usr/bin/timeout 20 /usr/local/sbin/nas-folders-login" ]
}

@test "install-nas-folders:掛載選項有 nosuid、nodev" {
    mounted /mnt/nas/homes /mnt/nas/lab-share /mnt/nas/public-share
    run inst
    [ "$status" -eq 0 ]
    while read -r _ _ _ o _; do
        [[ ",$o," == *,nosuid,* ]] && [[ ",$o," == *,nodev,* ]] || { echo "$o"; return 1; }
    done < <(block)
}

@test "install-nas-folders:有一個沒掛成 nfs4 就失敗" {
    mounted /mnt/nas/homes /mnt/nas/lab-share
    run inst
    [ "$status" -ne 0 ]
    [[ "$output" == *"掛載失敗:/mnt/nas/public-share"* ]]
}

@test "install-nas-folders:用預設重跑時,舊的 share 對應由 ~/nas-share 相容連結取代並卸載" {
    printf 'nas 192.0.2.10\npersonal homes nas-home\nshared share nas-share\n' > /etc/nas-folders.conf
    { echo '# BEGIN nas-folders (managed by install-nas-folders.sh)'
      for f in homes share; do echo "192.0.2.10:/$f /mnt/nas/$f nfs4 vers=4.1 0 0"; done
      echo '# END nas-folders'; } >> /etc/fstab
    mounted /mnt/nas/homes /mnt/nas/share /mnt/nas/lab-share /mnt/nas/public-share
    run inst
    echo "$output"
    [ "$status" -eq 0 ]
    ! grep -q '^shared share ' /etc/nas-folders.conf || false
    grep -qx 'link lab-share nas-share' /etc/nas-folders.conf
    ! block | grep -q ' /mnt/nas/share ' || false
    calls | grep -q 'systemctl stop /mnt/nas/share.mount'
}

@test "install-nas-folders:--remove-shared 卸載舊的 share,~/nas-share 列入 retired" {
    printf 'nas 192.0.2.10\npersonal homes nas-home\nshared share nas-share\nshared lab-share nas-lab-share\nshared public-share nas-public-share\n' > /etc/nas-folders.conf
    { echo '# BEGIN nas-folders (managed by install-nas-folders.sh)'
      for f in homes share lab-share public-share; do echo "192.0.2.10:/$f /mnt/nas/$f nfs4 vers=4.1 0 0"; done
      echo '# END nas-folders'; } >> /etc/fstab
    mounted /mnt/nas/homes /mnt/nas/share /mnt/nas/lab-share /mnt/nas/public-share
    run inst --remove-shared share
    echo "$output"
    [ "$status" -eq 0 ]
    ! grep -q '^shared share ' /etc/nas-folders.conf || false
    grep -qx 'retired nas-share' /etc/nas-folders.conf
    grep -qx 'personal homes nas-home' /etc/nas-folders.conf
    grep -qx 'shared lab-share nas-lab-share' /etc/nas-folders.conf
    ! block | grep -q ' /mnt/nas/share ' || false
    [ "$(block | wc -l)" -eq 3 ]
    calls | grep -q 'systemctl stop /mnt/nas/share.mount'
    ! grep -qx /mnt/nas/share "$T/mounted"
}

@test "install-nas-folders:同一個資料夾又要加又要移除就停下" {
    run inst --shared share:nas-share --remove-shared share
    [ "$status" -ne 0 ]
    [ ! -e /etc/nas-folders.conf ]
}

@test "install-nas-folders:從 PC 部署時把 --remove-shared 轉給機器" {
    source /repo/ldap/install-nas-folders.sh
    r_ssh() { [ "$2" = "umask 077; mktemp -d /tmp/nas-folders.XXXXXX" ] && echo /tmp/x; return 0; }
    r_scp() { :; }
    r_ssh_in() { shift; echo "$*" >> "$T/log/remote"; }
    T_ROOT=(0); T_SHOW=(u@h); WORK="$T"; : > "$T/pw.0"
    parse_opts --nas 192.0.2.10 --shared lab-share:nas-lab-share --remove-shared share
    set_nas 192.0.2.10
    P_KIND=(shared); P_FOLDER=(lab-share); P_REL=(nas-lab-share)
    run_on 0
    grep -q -- '--remove-shared share' "$T/log/remote"
}

@test "install-all:預設轉給 install-nas-folders 的是 lab-share、public-share" {
    run bash -c 'eval "$(grep "^CFG_SHARED=" /repo/ldap/install-all.sh)"; echo "$CFG_SHARED"'
    [ "$output" = "lab-share:nas-lab-share,public-share:nas-public-share" ]
}

@test "install-nas-folders:share 改名 lab-share 後,~/nas-share 留成指向 lab-share 的相容連結" {
    printf 'nas 192.0.2.10\npersonal homes nas-home\nshared share nas-share\n' > /etc/nas-folders.conf
    { echo '# BEGIN nas-folders (managed by install-nas-folders.sh)'
      for f in homes share; do echo "192.0.2.10:/$f /mnt/nas/$f nfs4 vers=4.1 0 0"; done
      echo '# END nas-folders'; } >> /etc/fstab
    mounted /mnt/nas/homes /mnt/nas/share /mnt/nas/lab-share /mnt/nas/public-share
    run inst --personal homes:nas-home --shared lab-share:nas-lab-share --shared public-share:nas-public-share --extra-link lab-share:nas-share --remove-shared share
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx 'link lab-share nas-share' /etc/nas-folders.conf
    ! grep -q '^retired nas-share' /etc/nas-folders.conf || false
    ! block | grep -q ' /mnt/nas/share ' || false
    [ "$(block | wc -l)" -eq 3 ]
    calls | grep -q 'systemctl stop /mnt/nas/share.mount'
}

@test "install-nas-folders:登入時把舊的 ~/nas-share 改指向 lab-share" {
    mounted /mnt/nas/homes /mnt/nas/lab-share /mnt/nas/public-share
    run inst
    [ "$status" -eq 0 ]
    grep -qx 'link lab-share nas-share' /etc/nas-folders.conf
    useradd -M -d /home/ldapu -u 1999990 ldapu
    mkdir -p /home/ldapu && chown ldapu /home/ldapu
    ln -s /mnt/nas/share /home/ldapu/nas-share
    stub getent "echo 'ldapu:x:1999990:1999990::/home/ldapu:/bin/bash'"
    sed -i '/^ldapu:/d' /etc/passwd
    stub logger
    printf '#!/bin/bash\nwhile [ "$1" != -- ]; do shift; done; shift; exec "$@"\n' > "$T/bin/setpriv"; chmod +x "$T/bin/setpriv"
    PAM_TYPE=open_session PAM_USER=ldapu run bash /usr/local/sbin/nas-folders-login
    [ "$(readlink /home/ldapu/nas-share)" = /mnt/nas/lab-share ]
    [ "$(readlink /home/ldapu/nas-public-share)" = /mnt/nas/public-share ]
    rm -rf /home/ldapu
}

@test "install-nas-folders:--extra-link 轉給機器" {
    source /repo/ldap/install-nas-folders.sh
    r_ssh() { [ "$2" = "umask 077; mktemp -d /tmp/nas-folders.XXXXXX" ] && echo /tmp/x; return 0; }
    r_scp() { :; }
    r_ssh_in() { shift; echo "$*" >> "$T/log/remote"; }
    T_ROOT=(0); T_SHOW=(u@h); WORK="$T"; : > "$T/pw.0"
    parse_opts --nas 192.0.2.10
    set_nas 192.0.2.10
    ask_settings
    run_on 0
    grep -q -- '--extra-link lab-share:nas-share' "$T/log/remote"
}

three() { mounted /mnt/nas/homes /mnt/nas/lab-share /mnt/nas/public-share; }
groups_conf() { grep -v '^#' /etc/nas-folders-groups.conf; }
sss_groups() { stub getent 'case "$1 $2 $3" in "-s sss initgroups") echo "$4 $(/usr/bin/id -G "$4")"; exit ;; "-s sss "*) exec /usr/bin/getent "$3" "$4" ;; esac; exec /usr/bin/getent "$@"'; }
both() { inst --shared lab-share:nas-lab-share --shared public-share:nas-public-share "$@"; }

@test "install-nas-folders:--shared-group 寫入對照檔,群組名稱可含空白" {
    three
    run both --shared-group lab-share:grp-a --shared-group "lab-share:Grp B"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(groups_conf)" = $'lab-share grp-a\nlab-share Grp B' ]
    grep -q 'GROUPS_CONF=/etc/nas-folders-groups.conf' /usr/local/sbin/nas-folders-login
}

@test "install-nas-folders:沒給群組時不建立對照檔,重跑時保留原本的" {
    three
    run inst
    [ "$status" -eq 0 ]
    [ ! -e /etc/nas-folders-groups.conf ]
    run inst --shared-group lab-share:grp-a
    [ "$status" -eq 0 ]
    run inst
    [ "$status" -eq 0 ]
    [ "$(groups_conf)" = "lab-share grp-a" ]
}

@test "install-nas-folders:只給 --shared-group 時不套用預設的掛載與相容連結" {
    three
    run inst --shared lab-share:nas-lab-share
    [ "$status" -eq 0 ]
    mounted /mnt/nas/lab-share
    run inst --shared-group lab-share:grp-a
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(grep -v '^#' /etc/nas-folders.conf)" = $'nas 192.0.2.10\nshared lab-share nas-lab-share' ]
    [ "$(groups_conf)" = "lab-share grp-a" ]
}

@test "install-nas-folders:--shared-group 取代該資料夾的群組;none 與 --remove-shared 拿掉" {
    three
    run both --shared-group lab-share:grp-a --shared-group public-share:grp-p
    [ "$status" -eq 0 ]
    run inst --shared-group lab-share:grp-c
    [ "$status" -eq 0 ]
    [ "$(groups_conf)" = $'public-share grp-p\nlab-share grp-c' ]
    run inst --shared-group lab-share:none
    [ "$status" -eq 0 ]
    [ "$(groups_conf)" = "public-share grp-p" ]
    mounted /mnt/nas/homes /mnt/nas/lab-share
    run inst --remove-shared public-share
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e /etc/nas-folders-groups.conf ]
}

@test "install-nas-folders:--shared-group 指到沒有對應的資料夾就停下,不做任何修改" {
    three
    run both --shared-group lab-shar:grp-a
    [ "$status" -ne 0 ]
    [[ "$output" == *lab-shar* ]]
    [ ! -e /etc/nas-folders.conf ]
    [ ! -e /etc/nas-folders-groups.conf ]
}

@test "install-nas-folders:查不到的群組要警告" {
    three
    run both --shared-group lab-share:grp-missing
    [ "$status" -eq 0 ]
    [[ "$output" == *"查不到群組"*grp-missing* ]]
}

@test "install-nas-folders:check 列出對照與使用者的判定" {
    three
    groupadd -g 1999991 grp-no
    useradd -M -d /home/ldapc -u 1999990 ldapc
    sss_groups
    run both --extra-link lab-share:nas-share --shared-group lab-share:grp-no
    [ "$status" -eq 0 ]
    run bash /repo/ldap/install-nas-folders.sh check ldapc
    userdel ldapc; groupdel grp-no
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"lab-share grp-no"* ]]
    [[ "$output" == *"~/nas-lab-share(shared):不在群組"* ]]
    [[ "$output" == *"~/nas-share(link):不在群組"* ]]
    [[ "$output" == *"~/nas-public-share(shared):不限群組"* ]]
}

@test "install-nas-folders:--shared-group 轉給機器" {
    source /repo/ldap/install-nas-folders.sh
    r_ssh() { [ "$2" = "umask 077; mktemp -d /tmp/nas-folders.XXXXXX" ] && echo /tmp/x; return 0; }
    r_scp() { :; }
    r_ssh_in() { shift; echo "$*" >> "$T/log/remote"; }
    T_ROOT=(0); T_SHOW=(u@h); WORK="$T"; : > "$T/pw.0"
    parse_opts --nas 192.0.2.10 --shared-group "lab-share:Grp B"
    set_nas 192.0.2.10
    ask_settings
    run_on 0
    grep -qF -- '--shared-group lab-share:Grp\ B' "$T/log/remote"
}

@test "install-nas-folders:CFG_SHARED_GROUPS 有設時仍可 --remove-shared 該資料夾" {
    three
    sed 's/^CFG_SHARED_GROUPS=""/CFG_SHARED_GROUPS="lab-share:grp-a"/' /repo/ldap/install-nas-folders.sh > "$T/inst.sh"
    run bash "$T/inst.sh" install --nas 192.0.2.10 --yes
    [ "$status" -eq 0 ]
    mounted /mnt/nas/homes /mnt/nas/lab-share /mnt/nas/public-share
    run bash "$T/inst.sh" install --nas 192.0.2.10 --yes --remove-shared lab-share
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e /etc/nas-folders-groups.conf ]
}

@test "install-nas-folders:純數字的群組名稱會被 getent 當成 GID,要拒絕" {
    three
    run both --shared-group lab-share:12345
    [ "$status" -ne 0 ]
    [ ! -e /etc/nas-folders-groups.conf ]
}

@test "install-nas-folders:- 開頭的群組名稱會被 getent 當成選項,要拒絕" {
    three
    run both --shared-group lab-share:--version
    [ "$status" -ne 0 ]
    [ ! -e /etc/nas-folders-groups.conf ]
}
