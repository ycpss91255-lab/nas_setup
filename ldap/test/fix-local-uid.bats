#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"; export S
    R=/var/lib/fix-local-uid-restore
    PIDS=()
    userdel -r ubuntu 2>/dev/null || true
    useradd -m -u 1000 -s /bin/bash olduser
}

teardown() {
    [ ${#PIDS[@]} -eq 0 ] || kill -9 "${PIDS[@]}" 2>/dev/null || true
    chattr -i "$S/locked" 2>/dev/null || true
    rm -rf "$S" /srv/work /var/lib/rancher /var/lib/kubelet /var/lib/docker /data /etc/docker /etc/rancher /etc/systemd/system/k3s.service
    userdel -r olduser 2>/dev/null || true
    rm -rf /var/lib/fix-local-uid-restore /var/lib/fix-local-uid /home/olduser /home/moved /var/lib/systemd/linger
    groupdel other 2>/dev/null || true
    groupdel olduser 2>/dev/null || true
    for f in /etc/login.defs /etc/adduser.conf; do [ ! -e "$f.bak-fix-local-uid" ] || mv "$f.bak-fix-local-uid" "$f"; done
}

in_script() {
    run bash -c '
        source /repo/ldap/fix-local-uid.sh
        findmnt() { echo "/ ext4 rw"; }
        loginctl() { :; }
        SKIP_DIRS+=(/repo)
        proc_cgroup() { if grep -qx "$1" "$S/container-pids" 2>/dev/null; then echo "0::$CGROUP"; else cat "/proc/$1/cgroup"; fi; }
        eval "$1"' _ "$1"
}

owned() { mkdir -p "$(dirname "$1")"; echo x > "$1"; chown 1000:1000 "$1"; }
uid_of() { stat -c %u "$1"; }

start_container_process() {
    local r="$S/root" f
    mkdir -p "$r/bin"; cp "$(command -v bash)" "$r/bin/bash"
    for f in $(ldd "$(command -v bash)" | grep -oE '/[^ ]+'); do mkdir -p "$r$(dirname "$f")"; cp -L "$f" "$r$f"; done
    mkfifo "$r/wait"; chmod 666 "$r/wait"; chmod 755 "$S" "$r"
    chroot --userspec=1000:1000 "$r" /bin/bash -c 'read -r _ <>/wait' >/dev/null 2>&1 3>&- &
    CTR=$!; PIDS+=("$CTR"); echo "$CTR" > "$S/container-pids"
    sleep 0.5
}

start_user_process() {
    setpriv --reuid=1000 --regid=1000 --clear-groups sleep 300 >/dev/null 2>&1 3>&- &
    USR=$!; PIDS+=("$USR")
    sleep 0.5
}

refute() { if "$@"; then return 1; fi; }

running() { [ -d "/proc/$1" ] && ! grep -q '^State:.*Z' "/proc/$1/status"; }

@test "改號:K3s、kubelet 底下容器使用者的檔案不改" {
    owned /var/lib/rancher/k3s/storage/pvc-1/data
    owned /var/lib/kubelet/pods/p1/volumes/v/data
    owned /srv/work/mine
    in_script 'fix_user olduser 1000 5000'
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(uid_of /srv/work/mine)" = 5000 ]
    [ "$(uid_of /home/olduser)" = 5000 ]
    [ "$(uid_of /var/lib/rancher/k3s/storage/pvc-1/data)" = 1000 ]
    [ "$(uid_of /var/lib/kubelet/pods/p1/volumes/v/data)" = 1000 ]
}

@test "改號:資料目錄改到別處(docker data-root、k3s data-dir、符號連結)也不改" {
    mkdir -p /etc/docker /etc/rancher/k3s /etc/systemd/system
    echo '{ "data-root": "/data/docker" }' > /etc/docker/daemon.json
    echo 'data-dir: "/data/k3s-a"' > /etc/rancher/k3s/config.yaml
    printf 'ExecStart=/usr/local/bin/k3s \\\n    server \\\n\t'"'--data-dir' \\\\\n\t'/data/k3s-b' \\\\\n" > /etc/systemd/system/k3s.service
    owned /data/link/vol/data; ln -s /data/link /var/lib/docker
    owned /data/docker/volumes/data; owned /data/k3s-a/data; owned /data/k3s-b/data; owned /data/mine
    in_script 'fix_user olduser 1000 5000'
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(uid_of /data/mine)" = 5000 ]
    for f in /data/link/vol/data /data/docker/volumes/data /data/k3s-a/data /data/k3s-b/data; do
        echo "$f"; [ "$(uid_of "$f")" = 1000 ]
    done
}

@test "改號:只結束帳號自己的程式,同編號的容器程序不動" {
    for CGROUP in /system.slice/docker-0123.scope /docker/0123 \
        /kubepods.slice/kubepods-besteffort.slice/kubepods-besteffort-pod1.slice/cri-containerd-0123.scope \
        /kubepods/besteffort/pod1/0123; do
        export CGROUP; echo "$CGROUP"
        start_container_process; start_user_process
        in_script 'stop_user olduser 1000'
        echo "$output"
        [ "$status" -eq 0 ]
        running "$CTR"
        if running "$USR"; then false; fi
        kill -9 "$CTR"; rm -rf "$S/root"
    done
}

@test "改號:有同編號的容器程序在跑時照樣改得完" {
    export CGROUP=/system.slice/docker-0123.scope
    start_container_process
    in_script 'fix_user olduser 1000 5000'
    echo "$output"
    [ "$status" -eq 0 ]
    running "$CTR"
    [ "$(id -u olduser)" = 5000 ]
}

@test "改號:使用者自己的 rootless 容器仍算他的程式" {
    export CGROUP=/user.slice/user-1000.slice/app.slice/docker-0123.scope
    start_container_process
    in_script 'stop_user olduser 1000'
    [ "$status" -eq 0 ]
    if running "$CTR"; then false; fi
}

run_here() {
    in_script '
        [ -z "${KILL_AT:-}" ] || chown() { [ "${@: -1}" != "$KILL_AT" ] || kill -9 $$; command chown "$@"; }
        getent() {
            [ "$1 $2" = "-s sss" ] || { command getent "$@"; return; }
            [ "${4,,}" = olduser ] && echo "olduser:*:1000001:1000000:x:${LDAP_HOME:-/home/olduser}:/bin/bash"
        }
        sss_cache() { :; }
        unset SUDO_USER
        '"${EXTRA:-}"'
        main here '"${1:-}"
}

@test "改號中途斷線後重跑:把剩下的檔案改完" {
    owned /srv/work/a; owned /srv/work/b
    export KILL_AT=/srv/work/a
    run_here
    [ "$status" -eq 137 ]
    [ "$(id -u olduser)" = 5000 ]
    [ "$(uid_of /srv/work/a)" = 1000 ]
    unset KILL_AT
    run_here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(uid_of /srv/work/a)" = 5000 ]
    [ "$(uid_of /srv/work/b)" = 5000 ]
    run_here
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *不需要修改* ]]
}

@test "併入 LDAP 中途斷線後重跑:家目錄與群組改完、搬到 LDAP 的路徑" {
    owned /srv/work/a
    export LDAP_HOME=/home/moved KILL_AT=/home/olduser
    run_here "--merge-to-ldap olduser"
    [ "$status" -eq 137 ]
    refute grep -q '^olduser:' /etc/passwd
    [ "$(uid_of /home/olduser)" = 1000 ]
    unset KILL_AT
    run_here "--merge-to-ldap olduser"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(stat -c %u:%g /home/moved)" = 1000001:1000000 ]
    [ "$(stat -c %u:%g /srv/work/a)" = 1000001:1000000 ]
    [ ! -e /home/olduser ]
}

@test "從自己的電腦重跑:有沒做完的改號不能當成不需要修改" {
    owned /srv/work/a
    export KILL_AT=/srv/work/a
    run_here
    [ "$status" -eq 137 ]
    in_script '
        fix_newuser_defaults
        T_HOST=(n1); T_USER=(admin); T_SHOW=(admin@n1); T_ROOT=(0); T_PLAN=("")
        r_open() { :; }; r_ssh() { shift; bash -c "$*"; }; r_scp() { cp "$3" "$2/"; }
        rc=0; precheck 0 || rc=$?
        echo "rc=$rc ${T_PLAN[0]} $REASON"'
    echo "$output"
    [[ "$output" == *"rc=0 "* ]]
}

@test "舊編號已經給了別的帳號時不續做" {
    owned /srv/work/a
    export KILL_AT=/srv/work/a
    run_here
    unset KILL_AT
    useradd -M -u 1000 other
    run_here
    echo "$output"
    userdel other
    [ "$status" -ne 0 ]
    [ "$(uid_of /srv/work/a)" = 1000 ]
}

@test "有檔案改不了擁有者時算失敗,重跑會再試" {
    owned /srv/work/a
    in_script 'chown() { return 1; }; unset SUDO_USER; main here'
    echo "$output"
    [ "$status" -ne 0 ]
    run_here
    [ "$status" -eq 0 ]
    [ "$(uid_of /srv/work/a)" = 5000 ]
}

@test "併入 LDAP:本機與 LDAP 帳號大小寫不同時,linger 給 LDAP 的名稱" {
    usermod -l OldUser olduser
    mkdir -p /var/lib/systemd/linger; touch /var/lib/systemd/linger/OldUser
    in_script '
        loginctl() { echo "$*" >> "$S/loginctl"; }
        sss_cache() { echo "$*" >> "$S/sss_cache"; }
        getent() {
            [ "$1 $2" = "-s sss" ] || { command getent "$@"; return; }
            [ "$4" = olduser ] && echo "olduser:*:1000001:1000000:x:/home/olduser:/bin/bash"
        }
        unset SUDO_USER
        main here --merge-to-ldap olduser'
    echo "$output"; cat "$S/loginctl" "$S/sss_cache"
    rm -f /var/lib/systemd/linger/OldUser
    [ "$status" -eq 0 ]
    grep -qx "disable-linger OldUser" "$S/loginctl"
    grep -qx "enable-linger olduser" "$S/loginctl"
    grep -qx -- "-u olduser" "$S/sss_cache"
}

LINGER='loginctl() { case "$1" in disable-linger) rm -f "/var/lib/systemd/linger/$2" ;; enable-linger) [ -z "${LINGER_FAIL:-}" ] || return 1; touch "/var/lib/systemd/linger/$2" ;; esac; }'
LINGER_KILL='loginctl() { [ "$1" != disable-linger ] || { rm -f "/var/lib/systemd/linger/$2"; kill -9 $$; }; }'

with_linger() { mkdir -p /var/lib/systemd/linger; touch /var/lib/systemd/linger/olduser; }

@test "找檔案失敗時算失敗,記錄保留,重跑會再試" {
    owned /srv/work/a
    EXTRA='find() { command find "$@"; return 1; }' run_here
    echo "$output"
    [ "$status" -ne 0 ]
    [ -f /var/lib/fix-local-uid/olduser ]
    run_here
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e /var/lib/fix-local-uid/olduser ]
}

@test "併入 LDAP 續做:同名群組被重建成別的編號時停下" {
    owned /srv/work/a
    export KILL_AT=/home/olduser
    run_here "--merge-to-ldap olduser"
    [ "$status" -eq 137 ]
    unset KILL_AT
    groupadd -g 6000 olduser
    run_here "--merge-to-ldap olduser"
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(getent group olduser | cut -d: -f3)" = 6000 ]
    [ -f /var/lib/fix-local-uid/olduser ]
}

@test "併入 LDAP 續做:舊群組編號被別的群組佔用時停下" {
    owned /srv/work/a
    export KILL_AT=/home/olduser
    run_here "--merge-to-ldap olduser"
    [ "$status" -eq 137 ]
    unset KILL_AT
    groupadd -g 1000 other
    run_here "--merge-to-ldap olduser"
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(stat -c %g /srv/work/a)" = 1000 ]
    [ -f /var/lib/fix-local-uid/olduser ]
}

@test "改號:記錄寫好、還沒改號就中斷,重跑恢復 linger" {
    with_linger
    EXTRA="$LINGER_KILL" run_here
    echo "$status $output"
    [ "$status" -eq 137 ]
    [ "$(id -u olduser)" = 1000 ]
    export LINGER_FAIL=1
    in_script "$LINGER"'; resume_pending'
    echo "$output"
    unset LINGER_FAIL
    [ "$status" -ne 0 ]
    grep -q ':1$' /var/lib/fix-local-uid/olduser
    in_script "$LINGER"'; resume_pending'
    echo "$output"
    [ "$status" -eq 0 ]
    [ -e /var/lib/systemd/linger/olduser ]
    [ ! -e /var/lib/fix-local-uid/olduser ]
}

@test "併入 LDAP:記錄寫好、還沒刪帳號就中斷,重跑恢復 linger" {
    with_linger
    EXTRA="$LINGER_KILL" run_here "--merge-to-ldap olduser"
    echo "$status $output"
    [ "$status" -eq 137 ]
    grep -q '^olduser:' /etc/passwd
    in_script "$LINGER"'; resume_pending'
    echo "$output"
    [ "$status" -eq 0 ]
    [ -e /var/lib/systemd/linger/olduser ]
    [ ! -e /var/lib/fix-local-uid/olduser ]
}

@test "改號:linger 設定失敗時算失敗,記錄保留,重跑會再試" {
    with_linger
    export LINGER_FAIL=1
    EXTRA="$LINGER" run_here
    echo "$output"
    unset LINGER_FAIL
    [ "$status" -ne 0 ]
    [ -f /var/lib/fix-local-uid/olduser ]
    EXTRA="$LINGER" run_here
    echo "$output"
    [ "$status" -eq 0 ]
    [ -e /var/lib/systemd/linger/olduser ]
    [ ! -e /var/lib/fix-local-uid/olduser ]
}

@test "併入 LDAP:linger 設定失敗時算失敗,記錄保留,重跑會再試" {
    with_linger
    export LINGER_FAIL=1
    EXTRA="$LINGER" run_here "--merge-to-ldap olduser"
    echo "$output"
    unset LINGER_FAIL
    [ "$status" -ne 0 ]
    [ -f /var/lib/fix-local-uid/olduser ]
    EXTRA="$LINGER" run_here "--merge-to-ldap olduser"
    echo "$output"
    [ "$status" -eq 0 ]
    [ -e /var/lib/systemd/linger/olduser ]
    [ ! -e /var/lib/fix-local-uid/olduser ]
}

remote_precheck() {
    userdel -r olduser
    export FAIL_READ="${1:-}"
    in_script '
        fix_newuser_defaults
        WORK="$S"; touch "$WORK/pw.0"
        T_HOST=(n1); T_USER=(admin); T_SHOW=(admin@n1); T_ROOT=(0); T_PLAN=("")
        if [ "$FAIL_READ" = merge_check ]; then MERGE=(olduser); fi
        r_open() { :; }
        r_ssh_in() { :; }
        r_ssh() {
            shift
            case "$FAIL_READ:$*" in
                "name:id -un"|"uid:id -u"|\
                conflicts:awk*"\$1 \"(\" \$3 \")\""*" /etc/passwd"|\
                group:awk*" /etc/group"|\
                primary:awk*"\$3<60000"*" /etc/passwd"|\
                newuser_missing:*"; newuser_missing $NEW_UID_START"|\
                pending_names:*"; pending_names"|\
                merge_check:*"; merge_check olduser"*)
                    touch "$S/disconnected"
                    return 255 ;;
            esac
            bash -c "$*"
        }
        rc=0; precheck 0 || rc=$?
        echo "rc=$rc $REASON"'
    echo "$output"
    [ "$status" -eq 0 ]
    if [ -n "$FAIL_READ" ]; then
        [ -f "$S/disconnected" ]
        [[ "${lines[-1]}" == "rc=1 "?* ]]
    else
        [[ "${lines[-1]}" == "rc=2 "* ]]
    fi
}

@test "從自己的電腦查上次沒做完的記錄時連線失敗要回報錯誤" {
    remote_precheck pending_names
}

@test "從自己的電腦查登入帳號時連線中斷要回報錯誤" {
    remote_precheck name
}

@test "從自己的電腦查登入 uid 時連線中斷即使 sudo 成功也要回報錯誤" {
    remote_precheck uid
}

@test "從自己的電腦查撞號帳號時連線中斷要回報錯誤" {
    remote_precheck conflicts
}

@test "從自己的電腦查群組成員時連線中斷要回報錯誤" {
    remote_precheck group
}

@test "從自己的電腦查主要群組時連線中斷要回報錯誤" {
    remote_precheck primary
}

@test "從自己的電腦查新帳號設定時連線中斷要回報錯誤" {
    remote_precheck newuser_missing
}

@test "從自己的電腦用 --merge-to-ldap 查併入帳號時連線中斷要回報錯誤" {
    remote_precheck merge_check
}

@test "從自己的電腦檢查時連線正常且不需要修改仍回傳 2" {
    remote_precheck
}

@test "帳號名稱以 . 開頭時列出記錄,略過 .、.. 和寫到一半的記錄" {
    in_script '
        state_save .alice "fix:.alice:1001:5001:0"
        state_save bob "fix:bob:1002:5002:0"
        touch "$STATE_DIR/.x:tmp"
        pending_names | LC_ALL=C sort'
    [ "$status" -eq 0 ]
    [ "$output" = $'.alice\nbob' ]
}

@test "帳號名稱以 . 開頭時,改號中途斷線後重跑會把剩下的檔案改完" {
    userdel -r olduser
    useradd -M -u 1000 -s /bin/bash .alice
    owned /srv/work/a
    export KILL_AT=/srv/work/a
    run_here
    [ "$status" -eq 137 ]
    [ "$(uid_of /srv/work/a)" = 1000 ]
    unset KILL_AT
    run_here
    echo "$output"
    new="$(id -u .alice)"
    userdel .alice
    [ "$status" -eq 0 ]
    [ "$new" = 5000 ]
    [ "$(uid_of /srv/work/a)" = 5000 ]
    [ ! -e /var/lib/fix-local-uid/.alice ]
}

@test "從自己的電腦把 pending_names 送到遠端 bash 執行也會列出 .alice" {
    in_script '
        state_save .alice "fix:.alice:1001:5001:0"
        bash -c "STATE_DIR=$STATE_DIR; $(declare -f pending_names); pending_names"'
    [ "$status" -eq 0 ]
    [ "$output" = .alice ]
}

@test "帳號名稱以 .tmp 結尾時記錄不會被略過或覆寫" {
    in_script '
        state_save a.tmp "fix:a.tmp:1001:5001:0"
        state_save a "fix:a:1002:5002:0"
        echo "names=$(pending_names | sort | tr "\n" " ")"
        cat "$STATE_DIR/a.tmp"'
    echo "$output"
    [[ "$output" == *"names=a a.tmp "* ]]
    [[ "$output" == *"fix:a.tmp:1001:5001:0"* ]]
}

prepare_restore() {
    usermod -g 0 olduser
    gpasswd -a olduser users
    groupdel olduser
    owned /srv/work/a
    cp /etc/login.defs "$S/login.defs"
    cp /etc/adduser.conf "$S/adduser.conf"
    run_here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(id -u olduser)" = 5000 ]
    [ "$(id -g olduser)" = 5000 ]
    ! grep -q '^users:.*olduser' /etc/group || false
    [ "$(stat -c '%u %a' "$R")" = '0 700' ]
    [ ! -e /var/lib/fix-local-uid ]
    cp /etc/login.defs "$S/after"
}

@test "restore 只在本機執行,無記錄或多帶參數時停止" {
    in_script 'main restore'
    [ "$status" -ne 0 ]
    [[ "$output" == *沒有可還原的記錄* ]]
    prepare_restore
    in_script 'main restore --host node'
    [ "$status" -ne 0 ]
    [ "$(id -u olduser)" = 5000 ]
    in_script 'main --help'
    [[ "$output" == *"restore [--dry-run]"*無法還原* ]]
}

@test "restore 預覽不動檔案,正式執行按反序還原並移除備份和記錄" {
    prepare_restore
    run_here
    [ "$status" -eq 0 ]
    cp -a "$R" "$S/records"
    in_script 'main restore --dry-run'
    [ "$status" -eq 0 ]
    [[ "$output" == *login.defs*adduser.conf*主要群組*刪除同名群組*加回群組*5000*1000* ]]
    diff -r "$R" "$S/records"
    cmp "$S/after" /etc/login.defs
    [ "$(id -g olduser)" = 5000 ]
    [ "$(uid_of /srv/work/a)" = 5000 ]
    ! grep -q '^users:.*olduser' /etc/group || false
    in_script 'main restore'
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *login.defs*adduser.conf*主要群組*加回群組*"uid 5000 -> 1000"* ]]
    cmp "$S/login.defs" /etc/login.defs
    cmp "$S/adduser.conf" /etc/adduser.conf
    [ ! -e /etc/login.defs.bak-fix-local-uid ]
    [ ! -e /etc/adduser.conf.bak-fix-local-uid ]
    [ "$(id -g olduser)" = 0 ]
    ! getent group olduser || false
    grep -q '^users:.*olduser' /etc/group
    [ "$(id -u olduser)" = 1000 ]
    [ "$(uid_of /srv/work/a)" = 1000 ]
    [ "$(uid_of /home/olduser)" = 1000 ]
    [ ! -e "$R" ]
}

@test "restore 預檢未完成工作、本人、舊 uid 本機或 getent 撞號、帳號改號或消失,全部不改" {
    prepare_restore
    cp -a "$R" "$S/records"
    for reason in pending sudo local nss changed missing; do
        case "$reason" in
            pending) in_script 'state_save olduser fix:olduser:1000:5000:0; main restore' ;;
            sudo) in_script 'SUDO_USER=olduser main restore' ;;
            local) useradd -M -u 1000 other; in_script 'getent() { return 2; }; main restore' ;;
            nss) in_script 'getent() { if [ "$*" = "passwd 1000" ]; then echo "remote:x:1000:100::/:/bin/bash"; else command getent "$@"; fi; }; main restore' ;;
            changed) usermod -u 5002 olduser; in_script 'main restore' ;;
            missing) userdel olduser; in_script 'main restore' ;;
        esac
        echo "$reason $output"
        [ "$status" -ne 0 ]
        diff -r "$R" "$S/records"
        cmp "$S/after" /etc/login.defs
        [ -f /etc/adduser.conf.bak-fix-local-uid ]
        ! grep -q '^users:.*olduser' /etc/group || false
        case "$reason" in
            pending) rm -rf /var/lib/fix-local-uid ;;
            local) userdel other ;;
        esac
    done
}

@test "restore 設定檔或備份被改過時保留該項,其他照做,修好能重跑" {
    prepare_restore
    cp /etc/adduser.conf.bak-fix-local-uid "$S/bak"
    echo changed >> /etc/login.defs
    echo changed >> /etc/adduser.conf.bak-fix-local-uid
    in_script 'main restore'
    [ "$status" -eq 1 ]
    [[ "$output" == *login.defs*跳過*adduser.conf*跳過* ]]
    grep -qx changed /etc/login.defs
    grep -qx changed /etc/adduser.conf.bak-fix-local-uid
    [ "$(id -u olduser)" = 1000 ]
    [ -f /etc/login.defs.bak-fix-local-uid ]
    cp "$S/bak" /etc/adduser.conf.bak-fix-local-uid
    cp "$S/after" /etc/login.defs
    in_script 'main restore'
    [ "$status" -eq 0 ]
    cmp "$S/login.defs" /etc/login.defs
    cmp "$S/adduser.conf" /etc/adduser.conf
    [ ! -e "$R" ]
}

@test "restore 改號後掃描失敗,重跑接續檔案與 linger,保留原有同名群組" {
    usermod -g 100 olduser
    owned /srv/work/a
    with_linger
    run_here
    [ "$status" -eq 0 ]
    in_script "$LINGER"'; owned_files() { return 1; }; main restore'
    [ "$status" -ne 0 ]
    [ "$(id -u olduser)" = 1000 ]
    [ "$(id -g olduser)" = 100 ]
    getent group olduser
    [ "$(uid_of /srv/work/a)" = 5000 ]
    [ -d "$R" ]
    rm -f /var/lib/systemd/linger/olduser
    in_script "$LINGER"'; main restore'
    [ "$status" -eq 0 ]
    [ "$(uid_of /srv/work/a)" = 1000 ]
    [ -e /var/lib/systemd/linger/olduser ]
    [ ! -e "$R" ]
}

@test "restore 新建的同名群組已有成員就保留,群組外的檔案 gid 不動" {
    prepare_restore
    gpasswd -a root olduser
    chgrp 5000 /srv/work/a
    in_script 'main restore'
    [ "$status" -eq 0 ]
    grep -q '^olduser:.*root' /etc/group
    [ "$(stat -c %g /srv/work/a)" = 5000 ]
    [ ! -e "$R" ]
}

@test "再次改號仍還原第一次的 uid" {
    prepare_restore
    EXTRA=CONFLICT_MAX=5999 run_here '--uid 6000'
    [ "$status" -eq 0 ]
    [ "$(id -u olduser)" = 6000 ]
    in_script 'main restore'
    [ "$status" -eq 0 ]
    [ "$(id -u olduser)" = 1000 ]
    [ "$(id -g olduser)" = 0 ]
}

@test "併入 LDAP 後不再還原之前的帳號記錄" {
    run_here
    [ "$status" -eq 0 ]
    run_here '--merge-to-ldap olduser'
    [ "$status" -eq 0 ]
    in_script 'main restore'
    [ "$status" -eq 0 ]
    ! grep -q '^olduser:' /etc/passwd || false
    [ ! -e "$R" ]
}

@test "here 記錄寫不進去時不改號" {
    touch "$R"
    run_here
    [ "$status" -ne 0 ]
    [ "$(id -u olduser)" = 1000 ]
}

@test "restore 刪群組前中斷,重跑從刪群組接續" {
    prepare_restore
    in_script 'groupdel() { return 1; }; main restore'
    [ "$status" -ne 0 ]
    [ "$(id -g olduser)" = 0 ]
    [ "$(id -u olduser)" = 5000 ]
    [ ! -e /etc/login.defs.bak-fix-local-uid ]
    getent group olduser
    run_here
    [ "$status" -ne 0 ]
    [[ "$output" == *還原尚未完成*重跑*restore* ]]
    [ "$(id -g olduser)" = 0 ]
    in_script 'main restore'
    [ "$status" -eq 0 ]
    ! getent group olduser || false
    [ "$(id -u olduser)" = 1000 ]
    [ ! -e "$R" ]
}

@test "restore 改號前中斷,重跑保留原來的 linger" {
    with_linger
    run_here
    [ "$status" -eq 0 ]
    in_script "$LINGER_KILL"'; main restore'
    [ "$status" -eq 137 ]
    [ "$(id -u olduser)" = 5000 ]
    [ ! -e /var/lib/systemd/linger/olduser ]
    run_here
    [ "$status" -ne 0 ]
    [[ "$output" == *還原尚未完成*重跑*restore* ]]
    in_script "$LINGER"'; main restore'
    [ "$status" -eq 0 ]
    [ "$(id -u olduser)" = 1000 ]
    [ -e /var/lib/systemd/linger/olduser ]
    [ ! -e "$R" ]
}

@test "restore 不覆蓋另改的主要群組" {
    prepare_restore
    usermod -g 100 olduser
    in_script 'main restore'
    [ "$status" -ne 0 ]
    [[ "$output" == *主要群組*重跑*here*"$R/gid:olduser"*確認*刪除*重跑* ]]
    [ "$(id -g olduser)" = 100 ]
    cmp "$S/after" /etc/login.defs
    getent group olduser
}

@test "兩個帳號曾用過同一個舊 uid 時整批停止" {
    run_here
    [ "$status" -eq 0 ]
    useradd -M -u 1000 other
    run_here
    [ "$status" -eq 0 ]
    in_script 'main restore'
    userdel other
    [ "$status" -ne 0 ]
    [[ "$output" == *同一個*1000* ]]
    [ "$(id -u olduser)" = 5000 ]
    [ -f /etc/login.defs.bak-fix-local-uid ]
}

@test "只移出群組 100 的帳號改號也會擋下整批還原" {
    usermod -u 5500 olduser
    gpasswd -a olduser users
    run_here
    [ "$status" -eq 0 ]
    usermod -u 5501 olduser
    in_script 'main restore'
    [ "$status" -ne 0 ]
    [ -f /etc/login.defs.bak-fix-local-uid ]
    ! grep -q '^users:.*olduser' /etc/group || false
    usermod -u 5500 olduser
    in_script 'main restore'
    [ "$status" -eq 0 ]
    grep -q '^users:.*olduser' /etc/group
    [ "$(id -u olduser)" = 5500 ]
}

@test "here 有備份但沒有記錄,只有與現況相同的備份能還原" {
    cp /etc/login.defs "$S/before"
    cp /etc/login.defs /etc/login.defs.bak-fix-local-uid
    cp /etc/adduser.conf /etc/adduser.conf.bak-fix-local-uid
    echo >> /etc/adduser.conf
    cp /etc/adduser.conf.bak-fix-local-uid "$S/orig"
    run_here
    [ "$status" -eq 0 ]
    [[ "$output" == *adduser.conf*沒有還原記錄* ]]
    [ -s "$R/conf:login.defs" ]
    [ ! -e "$R/conf:adduser.conf" ]
    in_script 'main restore'
    [ "$status" -eq 0 ]
    cmp "$S/before" /etc/login.defs
    grep -qx 'FIRST_UID=5000' /etc/adduser.conf
    [ ! -e /etc/login.defs.bak-fix-local-uid ]
    cmp "$S/orig" /etc/adduser.conf.bak-fix-local-uid
}

@test "here 設定檔或備份被改過,警告後只刪該項記錄,照常修改" {
    prepare_restore
    echo >> /etc/login.defs
    echo >> /etc/adduser.conf.bak-fix-local-uid
    cp /etc/adduser.conf.bak-fix-local-uid "$S/bak"
    run_here '--uid 6000'
    [ "$status" -eq 0 ]
    [[ "$output" == *login.defs*之後無法自動還原這個檔案*adduser.conf*之後無法自動還原這個檔案* ]]
    [ ! -e "$R/conf:login.defs" ]
    [ ! -e "$R/conf:adduser.conf" ]
    [ -f "$R/uid:olduser" ]
    grep -Eq '^UID_MIN[[:space:]]+6000$' /etc/login.defs
    grep -qx 'FIRST_UID=6000' /etc/adduser.conf
    cmp "$S/login.defs" /etc/login.defs.bak-fix-local-uid
    cmp "$S/bak" /etc/adduser.conf.bak-fix-local-uid
}

@test "here 建好同名群組後中斷,重跑接續,還原時刪除該群組" {
    usermod -u 5500 -g 0 olduser
    groupdel olduser
    EXTRA='groupadd() { command groupadd "$@"; exit 42; }' run_here
    [ "$status" -eq 42 ]
    grep -qx '5500 0 5500 pending' "$R/gid:olduser"
    getent group olduser
    run_here
    [ "$status" -eq 0 ]
    [ "$(id -g olduser)" = 5500 ]
    grep -qx '5500 0 5500 1' "$R/gid:olduser"
    in_script 'main restore'
    [ "$status" -eq 0 ]
    [ "$(id -g olduser)" = 0 ]
    ! getent group olduser || false
}

@test "here 帳號刪除重建後重新記錄主要群組和群組 100 成員" {
    usermod -u 5500 -g 0 olduser
    gpasswd -a olduser users
    run_here
    [ "$status" -eq 0 ]
    grep -qx 5500 "$R/member:olduser"
    grep -qx '5500 0 1000 0' "$R/gid:olduser"
    userdel olduser
    getent group olduser || groupadd -g 1000 olduser
    useradd -M -u 5501 -g 0 -G users olduser
    run_here
    [ "$status" -eq 0 ]
    grep -qx 5501 "$R/member:olduser"
    grep -qx '5501 0 1000 0' "$R/gid:olduser"
    [ "$(id -g olduser)" = 1000 ]
    ! grep -q '^users:.*olduser' /etc/group || false
    in_script 'main restore'
    [ "$status" -eq 0 ]
    [ "$(id -g olduser)" = 0 ]
    grep -q '^users:.*olduser' /etc/group
    getent group olduser
}

@test "here 手動改過 uid 後再改號,還原到這次的舊 uid" {
    run_here
    [ "$status" -eq 0 ]
    usermod -u 1002 olduser
    run_here '--uid 6000'
    [ "$status" -eq 0 ]
    grep -qx '1002 6000' "$R/uid:olduser"
    in_script 'main restore'
    [ "$status" -eq 0 ]
    [ "$(id -u olduser)" = 1002 ]
}

@test "here 改號不把別的 uid 的群組記錄套到新帳號" {
    prepare_restore
    usermod -u 1002 olduser
    run_here '--uid 6000'
    [ "$status" -eq 0 ]
    grep -qx '1002 6000' "$R/uid:olduser"
    grep -qx '5000 0 5000 1' "$R/gid:olduser"
    grep -qx 5000 "$R/member:olduser"
    in_script 'main restore'
    [ "$status" -ne 0 ]
    [[ "$output" == *uid*不符*"$R/gid:olduser"*確認*刪除*重跑* ]]
    [ "$(id -u olduser)" = 6000 ]
}

@test "here 群組 100 裡有已不存在的帳號時照常完成" {
    sed -i -E 's/^(users:x:100:).*/\1ghost,olduser/' /etc/group
    run_here
    [ "$status" -eq 0 ]
    ! grep -q '^users:.*olduser' /etc/group || false
    [ ! -e "$R/member:ghost" ]
    [ "$(id -u olduser)" != 1000 ]
}

@test "群組 100 的 LDAP 成員用 id 核對 uid,執行 sudo 的本人也能加回" {
    sed -i -E 's/^(users:x:100:).*/\1ldapu/' /etc/group
    mock='
        getent() {
            if [ "$*" = "passwd ldapu" ]; then echo "ldapu:x:6001:5000::/home/ldapu:/bin/bash"
            else command getent "$@"; fi
        }
        id() {
            if [ "$*" = "-u ldapu" ]; then getent passwd ldapu | cut -d: -f3
            else command id "$@"; fi
        }
        gpasswd() {
            if [ "$2" = ldapu ]; then echo "$*" >> "$S/groups"
            else command gpasswd "$@"; fi
        }'
    EXTRA="$mock" run_here
    [ "$status" -eq 0 ]
    grep -qx 6001 "$R/member:ldapu"
    grep -qx -- '-d ldapu users' "$S/groups"
    sed -i 's/^users:x:100:ldapu$/users:x:100:/' /etc/group
    in_script "$mock"'
        SUDO_USER=ldapu SUDO_UID=6001 main restore'
    [ "$status" -eq 0 ]
    grep -qx -- '-a ldapu users' "$S/groups"
    [ ! -e "$R" ]
}

@test "restore 在修改前檢查同名群組和本機群組 100" {
    prepare_restore
    groupmod -n other olduser
    in_script 'main restore'
    [ "$status" -ne 0 ]
    [[ "$output" == *同名群組與記錄不符*"$R/gid:olduser"* ]]
    cmp "$S/after" /etc/login.defs
    groupmod -n olduser other
    cp /etc/group "$S/group"
    sed -i '/^[^:]*:[^:]*:100:/d' /etc/group
    in_script 'main restore'
    cp "$S/group" /etc/group
    [ "$status" -ne 0 ]
    [[ "$output" == *找不到本機群組*100*"$R/member:olduser"* ]]
    cmp "$S/after" /etc/login.defs
    [ "$(id -g olduser)" = 5000 ]
}

@test "here 警告後重寫空白和不完整的記錄" {
    usermod -g 0 olduser
    gpasswd -a olduser users
    install -d -m700 "$R"
    touch "$R/uid:olduser" "$R/member:olduser" "$R/conf:login.defs"
    printf '1000 0 1000 1' > "$R/gid:olduser"
    run_here
    [ "$status" -eq 0 ]
    for f in uid:olduser gid:olduser member:olduser conf:login.defs; do
        [[ "$output" == *"警告:$R/$f"* ]]
        [ "$(stat -c %a "$R/$f")" = 600 ]
    done
    grep -qx '1000 5000' "$R/uid:olduser"
    grep -qx '5000 0 1000 0' "$R/gid:olduser"
    grep -qx 5000 "$R/member:olduser"
    in_script 'main restore'
    [ "$status" -eq 0 ]
    [ "$(id -u olduser)" = 1000 ]
    getent group olduser
}

@test "restore 讀不懂記錄時列出路徑,整批停止" {
    prepare_restore
    for f in uid:olduser gid:olduser member:olduser conf:login.defs; do
        mv "$R/$f" "$S/original"
        : > "$R/$f"
        in_script 'main restore'
        [ "$status" -ne 0 ]
        [[ "$output" == *讀不懂*"$R/$f"*確認*刪除*重跑* ]]
        [ -f "$R/$f" ]
        cmp "$S/after" /etc/login.defs
        mv "$S/original" "$R/$f"
    done
}

@test "save_restore 暫存檔 sync 失敗不覆蓋原記錄" {
    in_script 'save_restore uid:olduser "1000 5000"
        sync() { [ -s "$1" ] && [[ "$1" = "$RESTORE_DIR"/.tmp.* ]] && exit 42; }
        save_restore uid:olduser "1000 6000"'
    [ "$status" -eq 42 ]
    grep -qx '1000 5000' "$R/uid:olduser"
}

@test "只有主要群組要改回 100 也要先確認本機群組存在" {
    usermod -g 100 olduser
    run_here
    [ "$status" -eq 0 ]
    cp /etc/group "$S/group"
    sed -i '/^[^:]*:[^:]*:100:/d' /etc/group
    in_script 'main restore'
    cp "$S/group" /etc/group
    [ "$status" -ne 0 ]
    [[ "$output" == *找不到本機群組*100*"$R/gid:olduser"* ]]
    [ -f /etc/login.defs.bak-fix-local-uid ]
}

@test "還原中斷的帳號已刪除時,here 仍能處理其他帳號" {
    install -d -m700 "$R"
    echo '1003 5003 1' > "$R/uid:ghost"
    echo '5003 0 5003 1 restore' > "$R/gid:ghost"
    run_here
    [ "$status" -eq 0 ]
    [[ "$output" == *ghost*不存在*"$R/uid:ghost"* ]]
    [ "$(id -u olduser)" = 5000 ]
}

@test "設定檔記錄損毀且備份和現況不同,here 清掉記錄,restore 略過該檔" {
    cp /etc/login.defs /etc/login.defs.bak-fix-local-uid
    echo >> /etc/login.defs
    install -d -m700 "$R"
    : > "$R/conf:login.defs"
    run_here
    [ "$status" -eq 0 ]
    [ ! -e "$R/conf:login.defs" ]
    in_script 'main restore'
    [ "$status" -eq 0 ]
    [ "$(id -u olduser)" = 1000 ]
}

fake_docker() {
    mkdir -p "$S/bin"
    export PATH="$S/bin:$PATH"
    printf '%s\n' "$@" > "$S/sources"
    cat > "$S/bin/docker" <<'EOF'
#!/bin/bash
echo "$1" >> "$S/docker-calls"
[ "$1" != "${DOCKER_FAIL:-}" ] || exit 1
case "$1" in
    ps)
        for arg in "$@"; do
            case "$arg" in
                --all|--all=true|-a*|-[^-]*a*) echo stopped; break ;;
            esac
        done
        ;;
    inspect) cat "$S/sources" ;;
    *) exit 1 ;;
esac
EOF
    printf '#!/bin/sh\necho "/ ext4 rw"\n' > "$S/bin/findmnt"
    chmod +x "$S/bin/docker" "$S/bin/findmnt"
}

save_before_bind_check() {
    gpasswd -a olduser users
    cp /etc/group /etc/login.defs "$S/"
}

check_bind_unchanged() {
    [ "$(id -u olduser)" = 1000 ]
    cmp "$S/group" /etc/group
    cmp "$S/login.defs" /etc/login.defs
}

@test "改號:非互動時列出受影響的 bind mount,帳號、群組與新帳號設定都不改" {
    owned "/srv/work/my data/sub/file"
    fake_docker "/srv/work/my data"
    save_before_bind_check
    run_here </dev/null
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"/srv/work/my data"* && "$output" == *--allow-bind-mounts* ]]
    check_bind_unchanged
    [ "$(uid_of "/srv/work/my data/sub/file")" = 1000 ]
}

@test "改號:只有 --yes 不算同意修改 bind mount" {
    owned /srv/work/a
    fake_docker /srv/work
    run_here --yes </dev/null
    [ "$status" -ne 0 ]
    [[ "$output" == *"/srv/work"* && "$output" == *--allow-bind-mounts* ]]
    [ "$(id -u olduser)" = 1000 ]
}

@test "改號:有 --allow-bind-mounts 時列出來源,底下的檔案照改" {
    owned /srv/work/a
    fake_docker /srv/work
    run_here --allow-bind-mounts </dev/null
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"/srv/work"* ]]
    [ "$(id -u olduser)" = 5000 ]
    [ "$(uid_of /srv/work/a)" = 5000 ]
}

@test "改號:bind mount 底下只有舊 gid 相同的檔案不擋" {
    owned /srv/work/a
    chown 0 /srv/work/a
    fake_docker /srv/work
    run_here </dev/null
    [ "$status" -eq 0 ]
    [ "$(id -u olduser)" = 5000 ]
}

@test "改號:bind mount 來源是 / 不擋" {
    owned /srv/work/a
    fake_docker /
    run_here </dev/null
    [ "$status" -eq 0 ]
    [ "$(uid_of /srv/work/a)" = 5000 ]
}

@test "改號:docker ps 或 inspect 失敗時非互動就停止" {
    fake_docker /srv/work
    for DOCKER_FAIL in ps inspect; do
        export DOCKER_FAIL
        run_here </dev/null
        echo "$output"
        [ "$status" -ne 0 ]
        [[ "$output" == *--allow-bind-mounts* ]]
        [ "$(id -u olduser)" = 1000 ]
    done
}

@test "改號:沒有 docker 指令時照樣改號" {
    if command -v docker >/dev/null; then
        mkdir "$S/bin"
        for f in /usr/bin/* /usr/sbin/*; do
            [ "${f##*/}" = docker ] || ln -sf "$f" "$S/bin/"
        done
        EXTRA='export PATH="$S/bin"'
    fi
    EXTRA="${EXTRA:-:}"'; if command -v docker; then exit 1; fi'
    owned /srv/work/a
    run_here </dev/null
    [ "$status" -eq 0 ]
    [ "$(uid_of /srv/work/a)" = 5000 ]
}

@test "restore:bind mount 底下有要還原的檔案時先列出並停止,明確同意才還原" {
    owned /srv/work/a
    run_here
    [ "$status" -eq 0 ]
    fake_docker /srv/work
    cp /etc/login.defs "$S/after"
    in_script 'main restore --dry-run </dev/null'
    [ "$status" -eq 0 ]
    [[ "$output" == */srv/work* ]]
    for DOCKER_FAIL in none ps; do
        export DOCKER_FAIL
        in_script 'main restore </dev/null'
        [ "$status" -ne 0 ]
        [[ "$output" == *--allow-bind-mounts* ]]
        [ "$(id -u olduser)" = 5000 ]
        cmp "$S/after" /etc/login.defs
    done
    in_script 'main restore --allow-bind-mounts </dev/null'
    [ "$status" -eq 0 ]
    [ "$(id -u olduser)" = 1000 ]
    [ "$(uid_of /srv/work/a)" = 1000 ]
    [ ! -e "$R" ]
}

@test "restore 只還原主要群組時，掛載來源不在家目錄路徑下也要列出" {
    mkdir -p "$R"
    echo "1000 100 1000 0" > "$R/gid:$(id -nu 1000)"
    owned /srv/work/a
    fake_docker /srv/work
    in_script 'main restore </dev/null'
    [ "$status" -ne 0 ]
    [[ "$output" == */srv/work*--allow-bind-mounts* ]]
    [ "$(id -g 1000)" = 1000 ]
}

@test "restore 只還原主要群組時先列出受影響的容器掛載，明確同意才還原" {
    local user home
    user="$(id -nu 1000)"
    home="$(getent passwd 1000 | cut -d: -f6)"
    owned "$home/work/a"
    mkdir -p "$R"
    echo "1000 100 1000 0" > "$R/gid:$user"
    fake_docker "$home/work"

    in_script 'main restore </dev/null'
    [ "$status" -ne 0 ]
    [[ "$output" == *"$home/work"*--allow-bind-mounts* ]]
    [ "$(id -g "$user")" = 1000 ]
    [ "$(stat -c %g "$home/work/a")" = 1000 ]
    [ -f "$R/gid:$user" ]

    in_script 'main restore --allow-bind-mounts </dev/null'
    [ "$status" -eq 0 ]
    [ "$(id -g "$user")" = 100 ]
    [ "$(stat -c %g "$home/work/a")" = 100 ]
}

restore_three_hosts() {
    owned /srv/work/a
    run_here
    [ "$status" -eq 0 ]
    fake_docker "$1"
    mkdir "$S"/{0,1,2}
    touch "$S"/{0,2}/sources
    cp "$S/sources" "$S/1/"
    export INSTALL_ALL_SECRETS="$S"
    in_script '
        ssh() { return 1; }; scp() { return 1; }; check_ssh_version() { :; }
        ask_hosts() { T_HOST=(0 1 2); T_SHOW=("${T_HOST[@]}"); }
        r_open() { :; }
        r_scp() { cp "$3" "$2/"; }
        r_ssh() {
            local fail=""
            [ "$1" != 1 ] || fail="${FAIL_ONE:-}"
            case "$2" in
                *"fix-local-uid.sh restore"|*"fix-local-uid.sh restore --allow-bind-mounts")
                    echo "$1" >> "$S/modified" ;;
                *) DOCKER_FAIL="$fail" S="$S/$1" bash -c "$2" ;;
            esac
        }
        main restore --host 0,1,2 --yes '"${2:-}"' </dev/null'
    [ "$status" -ne 0 ]
}

@test "restore 多台還原時先查完所有容器掛載，任一台受影響且未同意就全部不改" {
    restore_three_hosts /srv/work
    [ ! -e "$S/modified" ]
    [[ "$output" == */srv/work*--allow-bind-mounts* ]]
    for i in 0 1 2; do
        grep -qx inspect "$S/$i/docker-calls"
    done
}

@test "restore 多台還原時任一台查不到容器掛載就全部不改" {
    export FAIL_ONE=ps
    restore_three_hosts /srv/empty
    [ ! -e "$S/modified" ]
    [[ "$output" == *"1:無法檢查還原的容器掛載"* && "$output" == *"沒有修改任何東西"* ]]
}

@test "restore 加 --allow-bind-mounts 時跳過查不到容器掛載的機器並還原其餘機器" {
    export FAIL_ONE=ps
    restore_three_hosts /srv/empty --allow-bind-mounts
    [ "$(cat "$S/modified")" = $'0\n2' ]
}

restore_with_failed_bind_check() {
    export INSTALL_ALL_SECRETS="$S"
    in_script '
        ssh() { return 1; }; scp() { return 1; }; check_ssh_version() { :; }
        ask_hosts() { T_HOST=(0 1 2); T_SHOW=("${T_HOST[@]}"); }
        r_open() { :; }
        r_ssh() {
            case "$2" in
                "id -un"|"id -u") echo 0 ;;
                *"echo present"*) echo present ;;
                *) return 1 ;;
            esac
        }
        remote_script() {
            case "$2" in
                "bind-mounts --restore")
                    echo "$1" >> "$S/checked"
                    [ "$1" != 1 ] ;;
                restore|restore\ *) echo "$1" >> "$S/modified" ;;
                *) return 1 ;;
            esac
        }
        main restore --host 0,1,2 --yes '"$*" </dev/null
    [ "$status" -ne 0 ]
    [ "$(cat "$S/checked")" = $'0\n1\n2' ]
    [[ "$output" == *"1:無法檢查還原的容器掛載"* ]]
}

@test "restore 多台還原時任一台 bind-mounts --restore 失敗就全部不還原" {
    restore_with_failed_bind_check
    [ ! -e "$S/modified" ]
    [[ "$output" == *"沒有修改任何東西"* && "$output" == *--allow-bind-mounts* ]]
}

@test "restore 加 --allow-bind-mounts 時跳過 bind-mounts --restore 失敗的機器並還原其餘機器" {
    restore_with_failed_bind_check --allow-bind-mounts
    [ "$(cat "$S/modified")" = $'0\n2' ]
}

@test "沒有要改號或併入的帳號時不查 docker" {
    userdel -r olduser
    fake_docker /
    export DOCKER_FAIL=ps
    run_here </dev/null
    [ "$status" -eq 0 ]
    [ ! -e "$S/docker-calls" ]
}

@test "bind-mounts:只列出受影響的來源,含停止的容器、來源本身與空白路徑,不重複也不修改" {
    owned "/srv/work/my data/sub/file"
    owned /var/lib/docker/volume/a
    mkdir /srv/work/empty /srv/work/mine
    chown 1000 /srv/work/mine
    fake_docker / /srv/work/empty /srv/work/missing /var/lib/docker/volume \
        "/srv/work/my data" /srv/work/mine "/srv/work/my data"
    save_before_bind_check
    in_script 'main bind-mounts'
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(printf '%s\n' "$output" | LC_ALL=C sort)" = $'/srv/work/mine\n/srv/work/my data' ]
    check_bind_unchanged
    [ "$(uid_of "/srv/work/my data/sub/file")" = 1000 ]
    [ "$(uid_of /srv/work/mine)" = 1000 ]
}

@test "bind-mounts:查不到時只在 stderr 說明原因" {
    fake_docker /srv/work
    export DOCKER_FAIL=inspect
    in_script 'main bind-mounts 2>"$S/error"'
    [ "$status" -ne 0 ]
    [ -z "$output" ]
    [ -s "$S/error" ]
    grep -qx inspect "$S/docker-calls"
}

@test "併入 LDAP:bind mount 底下有舊 uid 或只有同名主要群組的 gid 都要列出並停止" {
    owned /srv/work/user/a
    owned /srv/work/group/a
    chgrp 0 /srv/work/user/a
    chown 0 /srv/work/group/a
    fake_docker /srv/work/user /srv/work/group
    run_here "--merge-to-ldap olduser" </dev/null
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"/srv/work/user"* && "$output" == *"/srv/work/group"* ]]
    [ "$(id -u olduser)" = 1000 ]
    [ "$(stat -c %g /srv/work/group/a)" = 1000 ]
}

merge_bind_mounts() {
    in_script '
        getent() {
            [ "$1 $2" = "-s sss" ] || { command getent "$@"; return; }
            echo "olduser:*:1000001:1000000:x:/home/olduser:/bin/bash"
        }
        main bind-mounts --merge-to-ldap olduser'
}

@test "bind-mounts:併入 LDAP 時同名主要群組還有其他成員就不列出只有舊 gid 的來源" {
    owned /srv/work/a
    chown 0 /srv/work/a
    fake_docker /srv/work
    merge_bind_mounts
    [ "$status" -eq 0 ]
    [ "$output" = /srv/work ]
    gpasswd -a root olduser
    merge_bind_mounts
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

remote_bind_check() {
    owned /srv/work/a
    fake_docker /srv/work
    export INSTALL_ALL_SECRETS="$S"
    in_script '
        CFG_YES="${TEST_CFG_YES:-0}"
        ssh() { :; }; scp() { :; }; check_ssh_version() { :; }
        ask_hosts() { T_HOST=(n1); T_USER=(admin); T_SHOW=(admin@n1); T_ROOT=(0); T_PLAN=(""); }
        r_open() { :; }
        r_scp() { cp "$3" "$2/"; }
        r_ssh() {
            shift
            case " $* " in
                *" here "*) echo "$*" > "$S/here" ;;
                *) bash -c "$*" ;;
            esac
        }
        main '"$1" </dev/null
    echo "$output"
}

@test "從自己的電腦改號:非互動時 --yes 和 CFG_YES 都不能代替同意修改 bind mount" {
    remote_bind_check --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *"admin@n1"*"/srv/work"*"摘要"*"/srv/work"* ]]
    [ ! -e "$S/here" ]
    export TEST_CFG_YES=1
    remote_bind_check ""
    [ "$status" -ne 0 ]
    [[ "$output" == *"/srv/work"* ]]
    [ ! -e "$S/here" ]
}

@test "從自己的電腦改號:查不到 bind mount 時列為跳過並說明原因" {
    export DOCKER_FAIL=ps
    remote_bind_check --yes
    [ "$status" -ne 0 ]
    [[ "$output" == *"跳過"*"admin@n1:"?* ]]
    grep -qx ps "$S/docker-calls"
    [ ! -e "$S/here" ]
}

@test "從自己的電腦改號:明確同意後才對目標機器帶 --allow-bind-mounts" {
    remote_bind_check "--yes --allow-bind-mounts"
    [ "$status" -eq 0 ]
    [[ "$output" == *"/srv/work"* ]]
    grep -w -- --allow-bind-mounts "$S/here"
}

@test "bind-mounts:來源本身是符號連結時看連結指到的資料夾" {
    owned /srv/work/real/file
    ln -s /srv/work/real /srv/work/link
    fake_docker /srv/work/link
    in_script 'main bind-mounts'
    [ "$status" -eq 0 ]
    [ "$output" = /srv/work/link ]
}

with_mounts() {
    printf '%s\n' "$@" > "$S/mounts"
    in_script 'findmnt() { cat "$S/mounts"; }; main bind-mounts'
}

@test "bind-mounts:不在改號範圍的檔案系統(proc、NFS、唯讀)不列也不搜尋" {
    owned /srv/work/nfs/a; owned /srv/work/ro/a
    fake_docker /proc /srv/work/nfs /srv/work/ro
    find() { echo "find $*" >> "$S/find"; command find "$@"; }; export -f find
    with_mounts "/ ext4 rw" "/proc proc rw" "/srv/work/nfs nfs4 rw" "/srv/work/ro ext4 ro"
    echo "$output"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ ! -e "$S/find" ]
}

@test "bind-mounts:來源底下另掛的本機磁碟也要查" {
    owned /srv/work/nfs/disk/a
    fake_docker /srv/work/nfs
    with_mounts "/ ext4 rw" "/srv/work/nfs nfs4 rw" "/srv/work/nfs/disk ext4 rw"
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$output" = /srv/work/nfs ]
}

@test "bind-mounts:來源裡面只有略過清單的目錄有舊編號時不列" {
    owned /var/lib/rancher/k3s/a
    fake_docker /var/lib/rancher /var/lib
    in_script 'main bind-mounts'
    echo "$output"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "上次沒做完的帳號也要先檢查 bind mount" {
    owned /srv/work/a
    usermod -u 5000 olduser
    mkdir -p /var/lib/fix-local-uid; echo fix:olduser:1000:5000:0 > /var/lib/fix-local-uid/olduser
    fake_docker /srv/work
    run_here </dev/null
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == */srv/work* ]]
    [ "$(uid_of /srv/work/a)" = 1000 ]
    [ -e /var/lib/fix-local-uid/olduser ]
}

@test "上次併入 LDAP 沒做完時，只剩舊群組的來源也要列出" {
    mkdir -p /srv/work /var/lib/fix-local-uid
    echo x > /srv/work/g; chown 0:1000 /srv/work/g
    userdel olduser 2>/dev/null; rm -rf /home/olduser
    echo merge:olduser:1000:1000:/home/olduser:1000001:1000000:/home/olduser:olduser:0:olduser > /var/lib/fix-local-uid/olduser
    fake_docker /srv/work
    in_script 'main bind-mounts'
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$output" = /srv/work ]
}
