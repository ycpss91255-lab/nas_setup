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
