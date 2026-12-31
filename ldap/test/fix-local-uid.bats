#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"; export S
    PIDS=()
    userdel -r ubuntu 2>/dev/null || true
    useradd -m -u 1000 -s /bin/bash olduser
}

teardown() {
    [ ${#PIDS[@]} -eq 0 ] || kill -9 "${PIDS[@]}" 2>/dev/null || true
    chattr -i "$S/locked" 2>/dev/null || true
    rm -rf "$S" /srv/work /var/lib/rancher /var/lib/kubelet /var/lib/docker /data /etc/docker /etc/rancher /etc/systemd/system/k3s.service
    userdel -r olduser 2>/dev/null || true
    rm -rf /var/lib/fix-local-uid /home/olduser /home/moved /var/lib/systemd/linger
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
        r_open() { :; }; r_ssh() { shift; bash -c "$*"; }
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
