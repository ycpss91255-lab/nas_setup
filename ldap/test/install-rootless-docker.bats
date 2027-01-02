#!/usr/bin/env bats

load helper

S=/repo/ldap/install-rootless-docker.sh
UNIT=/etc/systemd/user/docker.service
PROFILE=/etc/profile.d/rootless-docker.sh
PAMP=/usr/share/pam-configs/rootless-docker
PREP=/etc/systemd/system/user@.service.d/rootless-docker-prepare.conf
DELEGATE=/etc/systemd/system/user@.service.d/rootless-docker-delegate.conf
SELFDST=/usr/local/sbin/lab-rootless-docker
BOOT=/etc/systemd/system/lab-rootless-linger.service
WRAP=/usr/local/bin/docker

setup() {
    common_setup
    getent group docker >/dev/null || groupadd docker
    for u in rlu5:1000005 rlu6:1000006 rlmax:1002247 rlover:1002248 rladm:1000007; do
        id "${u%:*}" >/dev/null 2>&1 || useradd -M -u "${u#*:}" -s /bin/bash "${u%:*}"
    done
    id rllocal >/dev/null 2>&1 || useradd -M -u 1500 -s /bin/bash rllocal
    usermod -aG docker rladm
    cp -a /etc/subuid "$T/subuid.orig" 2>/dev/null || : > "$T/subuid.orig"
    cp -a /etc/subgid "$T/subgid.orig" 2>/dev/null || : > "$T/subgid.orig"
    : > /etc/subuid; : > /etc/subgid
    cp -a /etc/pam.d/common-session "$T/common-session.orig"
    [ ! -e /etc/pam.d/common-session-noninteractive ] || cp -a /etc/pam.d/common-session-noninteractive "$T/common-session-noninteractive.orig"
    mkdir -p "$T/contrib"
    printf '#!/bin/sh\n' > "$T/contrib/dockerd-rootless.sh"; chmod 755 "$T/contrib/dockerd-rootless.sh"
    stub dockerd
    stub dpkg 'case "$1" in -S) echo "${FAKE_PKG:-docker.io}: $2" ;; -L) echo /usr/share/doc/x; echo '"$T"'/contrib/dockerd-rootless.sh ;; --print-architecture) echo amd64 ;; esac'
    stub dpkg-query 'case "$*" in *Version*) echo "${FAKE_DOCKER_VER:-5:29.1.3-1~ubuntu.24.04~noble}"; exit 0 ;; esac; for p in ${FAKE_INSTALLED:-}; do [ "${@: -1}" = "$p" ] && { echo "install ok installed"; exit 0; }; done; exit 1'
    stub dpkg-deb 'f="$(basename "$2" .deb)"; v="${f#*_}"; a="${v##*_}"; v="${v%_*}"; case "$3" in Package) echo "${f%%_*}" ;; Version) echo "5:$v" ;; Architecture) echo "$a" ;; esac'
    stub apt-get
    stub systemctl 'case "$*" in *"-p Listen"*) echo "/run/docker.sock (Stream)" ;; esac; exit 0'
    stub loginctl
    stub apparmor_parser
    stub pam-auth-update 'if [ "$2" = rootless-docker ] && [ "$1" = --enable ]; then echo "session optional pam_exec.so quiet /usr/bin/timeout 10 /usr/local/sbin/lab-rootless-docker pam" >> /etc/pam.d/common-session; fi; if [ "$1" = --remove ]; then sed -i "/lab-rootless-docker/d" /etc/pam.d/common-session; fi'
    for c in rootlesskit slirp4netns newuidmap newgidmap; do stub "$c"; done
    printf '#!/bin/sh\necho "loginctl $*" >> %s/log/calls\n' "$T" > /usr/bin/loginctl; chmod 755 /usr/bin/loginctl
    printf '#!/bin/sh\necho "real-docker DOCKER_HOST=${DOCKER_HOST:-} $*"\n' > /usr/bin/docker; chmod 755 /usr/bin/docker
    make_socket /run/docker.sock
    if [ ! -e /usr/lib/systemd/user/dbus.socket ]; then mkdir -p /usr/lib/systemd/user; : > /usr/lib/systemd/user/dbus.socket; touch "$T/dbus.created"; fi
    setup_done
}
teardown() {
    setup_ok || return 0
    rm -f "$UNIT" "$PROFILE" "$PAMP" "$DELEGATE" "$PREP" "$SELFDST" "$WRAP" /usr/local/bin/docker-clean /usr/local/bin/lab-journal /etc/systemd/system/lab-journal.socket /etc/systemd/system/lab-journal@.service /usr/bin/docker /usr/bin/loginctl /run/docker.sock /run/lock/rootless-docker-subid.lock
    rm -f "$BOOT" /var/lib/systemd/linger/rlgone
    [ ! -e "$T/fake-flock" ] || rm -f /usr/sbin/flock
    rm -rf /run/rootless-docker
    rmdir /etc/systemd/system/user@.service.d 2>/dev/null || true
    rm -rf /var/lib/rootless-docker /run/user/1000005 /etc/nvidia-container-runtime /etc/rootless-docker
    rm -f /var/lib/systemd/linger/rlu5 /var/lib/systemd/linger/rladm /var/lib/systemd/linger/rllocal
    cp -a "$T/subuid.orig" /etc/subuid; cp -a "$T/subgid.orig" /etc/subgid
    cp -a "$T/common-session.orig" /etc/pam.d/common-session
    if [ -e "$T/common-session-noninteractive.orig" ]; then cp -a "$T/common-session-noninteractive.orig" /etc/pam.d/common-session-noninteractive; else rm -f /etc/pam.d/common-session-noninteractive; fi
    [ ! -e "$T/dbus.created" ] || rm -f /usr/lib/systemd/user/dbus.socket
    common_teardown
}
s() { bash "$S" "$@"; }

@test "rootless:here 在 docker.io 機器裝 Ubuntu 套件並部署 user unit、profile、user@ 準備步驟、cgroup 委派" {
    run s here
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep -q '^apt-get .*install.* uidmap rootlesskit slirp4netns dbus-user-session'
    grep -qx "ExecStart=$T/contrib/dockerd-rootless.sh --data-root /var/lib/rootless-docker/%U" "$UNIT"
    grep -qx 'Environment=DOCKERD_ROOTLESS_ROOTLESSKIT_NET=slirp4netns' "$UNIT"
    grep -qx "ExecCondition=$SELFDST eligible" "$UNIT"
    grep -qx 'Type=notify' "$UNIT"
    [ "$(stat -c %a /var/lib/rootless-docker)" = 711 ]
    grep -qx 'Delegate=cpu cpuset io memory pids' "$DELEGATE"
    [ "$(readlink "$WRAP")" = "$SELFDST" ]
    cmp "$S" "$SELFDST"
    grep -qx "ExecStartPre=+-/bin/bash -p $SELFDST prepare %i" "$PREP"
    [ ! -e "$PAMP" ]
    ! grep -q lab-rootless-docker /etc/pam.d/common-session /etc/pam.d/common-session-noninteractive 2>/dev/null || false
    grep -q DOCKER_HOST "$PROFILE"
}

@test "rootless:重跑結果相同,已有的套件不再安裝" {
    s here
    FAKE_INSTALLED="uidmap rootlesskit slirp4netns dbus-user-session acl" run s here
    [ "$status" -eq 0 ]
    [ "$(grep -c 'prepare %i' "$PREP")" -eq 1 ]
    [ "$(calls | grep -c '^apt-get .*install')" -eq 1 ]
}

@test "rootless:docker-ce 沒有 rootless-extras 也沒給 --stage 時停止,不改任何檔案" {
    FAKE_PKG=docker-ce run s here
    [ "$status" -ne 0 ]
    [[ "$output" == *"docker-ce-rootless-extras"* ]]
    [ ! -e "$UNIT" ]
    [ ! -e "$WRAP" ]
}

@test "rootless:docker-ce 用 --stage 裡的 rootless-extras deb" {
    mkdir -p "$T/stage"; : > "$T/stage/docker-ce-rootless-extras_29.1.3-1~ubuntu.24.04~noble_amd64.deb"
    FAKE_PKG=docker-ce run s here --stage "$T/stage"
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep -q "apt-get .*install.* $T/stage/docker-ce-rootless-extras_29.1.3-1~ubuntu.24.04~noble_amd64.deb"
    ! calls | grep -q 'install.* rootlesskit' || false
}

@test "rootless:/usr/local/bin/docker 已經是別的檔案時停止" {
    printf '#!/bin/sh\n' > "$WRAP"
    run s here
    [ "$status" -ne 0 ]
    [ ! -L "$WRAP" ]
    [ ! -e "$UNIT" ]
}

@test "rootless:subid 依 uid 算出固定範圍,subuid 與 subgid 相同,重跑不重複" {
    run s subid --user rlu5
    [ "$status" -eq 0 ]
    [ "$(cat /etc/subuid)" = "1000005:2000327680:65536" ]
    [ "$(cat /etc/subgid)" = "1000005:2000327680:65536" ]
    s subid --user rlu5
    s subid --user rlu6
    [ "$(cat /etc/subuid)" = "$(printf '1000005:2000327680:65536\n1000006:2000393216:65536')" ]
}

@test "rootless:subid 的上限是 uid 1002247(範圍不碰 systemd 的 foreign UID 範圍 2147352576 起),超過就拒絕" {
    run s subid --user rlmax
    [ "$status" -eq 0 ]
    grep -qx '1002247:2147259392:65536' /etc/subuid
    run s subid --user rlover
    [ "$status" -ne 0 ]
    ! grep -q '^1002248:' /etc/subuid || false
}

@test "rootless:subid 不覆蓋同一個 uid 已有的其他範圍,也不配和別人重疊的範圍" {
    printf 'rlu5:300000:65536\n' > /etc/subuid
    run s subid --user rlu5
    [ "$status" -ne 0 ]
    [ "$(cat /etc/subuid)" = "rlu5:300000:65536" ]
    printf 'someone:2000390000:10000\n' > /etc/subuid; : > /etc/subgid
    run s subid --user rlu6
    [ "$status" -ne 0 ]
    ! grep -q '^1000006:' /etc/subuid || false
}

@test "rootless:本機帳號(uid 不在 LDAP 範圍)不配" {
    run s subid --user rllocal
    [ "$status" -ne 0 ]
    [ ! -s /etc/subuid ]
}

@test "rootless:prepare(user@ 啟動前)配 subid、建 0700 的 data-root;本機帳號不動" {
    run s prepare 1500
    [ "$status" -eq 0 ]
    [ ! -s /etc/subuid ]
    run s prepare 1000005
    [ "$status" -eq 0 ]
    grep -qx '1000005:2000327680:65536' /etc/subuid
    [ "$(stat -c '%a %u' /var/lib/rootless-docker/1000005)" = "700 1000005" ]
}

@test "rootless:eligible 只對 LDAP 範圍、不在 docker 群組、有 subuid 的帳號成立" {
    s here
    s subid --user rlu5
    s subid --user rladm
    runuser -u rlu5 -- bash "$SELFDST" eligible
    ! runuser -u rlu6 -- bash "$SELFDST" eligible || false
    ! runuser -u rladm -- bash "$SELFDST" eligible || false
    ! runuser -u rllocal -- bash "$SELFDST" eligible || false
}

@test "rootless:docker 指令對 rootless 帳號指向自己的 socket,第一次用時啟動 daemon;docker 群組照舊" {
    s here
    s subid --user rlu5
    s subid --user rladm
    install -d -m700 -o rlu5 /run/user/1000005
    stub systemctl 'echo "systemctl $*" >> '"$T"'/log/calls; perl -MIO::Socket::UNIX -e "IO::Socket::UNIX->new(Type=>SOCK_STREAM(),Local=>shift,Listen=>1)" /run/user/1000005/docker.sock'
    chmod 755 "$T" "$T/bin"; chmod 777 "$T/log"; touch "$T/log/calls"; chmod 666 "$T/log/calls"
    run runuser -u rlu5 -- env PATH="$T/bin:/usr/local/bin:/usr/bin:/bin" docker ps
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"real-docker DOCKER_HOST=unix:///run/user/1000005/docker.sock ps"* ]]
    calls | grep -q 'systemctl --user --no-block enable --now docker.service'
    run runuser -u rladm -- env PATH="$T/bin:/usr/local/bin:/usr/bin:/bin" docker ps
    [[ "$output" == "real-docker DOCKER_HOST= ps" ]]
    run runuser -u rlu5 -- env PATH="$T/bin:/usr/local/bin:/usr/bin:/bin" DOCKER_HOST=tcp://192.0.2.5:2375 docker ps
    [[ "$output" == "real-docker DOCKER_HOST=tcp://192.0.2.5:2375 ps" ]]
}

@test "rootless:profile.d 只對 rootless 帳號設 DOCKER_HOST" {
    s here
    s subid --user rlu5
    s subid --user rladm
    [ "$(runuser -u rlu5 -- sh -c ". $PROFILE; echo \$DOCKER_HOST")" = "unix:///run/user/1000005/docker.sock" ]
    [ -z "$(runuser -u rladm -- sh -c ". $PROFILE; echo \$DOCKER_HOST")" ]
}

@test "rootless:GPU 機器還沒裝 rootless GPU 時提示執行 install-rootless-gpu.sh,不改 nvidia 設定" {
    rm -rf /etc/cdi /var/run/cdi /etc/tmpfiles.d/nas-rootless-gpu.conf
    mkdir -p /etc/nvidia-container-runtime
    printf '[nvidia-container-cli]\n#no-cgroups = false\n' > /etc/nvidia-container-runtime/config.toml
    cp /etc/nvidia-container-runtime/config.toml "$T/nv.orig"
    stub nvidia-smi
    run s here
    [ "$status" -eq 0 ]
    [[ "$output" == *"install-rootless-gpu.sh here"* ]]
    [[ "$output" != *"尚未支援"* ]]
    cmp /etc/nvidia-container-runtime/config.toml "$T/nv.orig"
    run s check
    [[ "$output" == *"install-rootless-gpu.sh here"* ]]
    [[ "$output" != *"尚未支援"* ]]
}

@test "rootless:有 tmpfiles 設定與 nvidia CDI spec 時提示 --device nvidia.com/gpu=all" {
    rm -rf /etc/cdi /var/run/cdi /etc/tmpfiles.d/nas-rootless-gpu.conf
    stub nvidia-smi
    mkdir -p /etc/tmpfiles.d /var/run/cdi
    echo 'd /run/cdi 0755 root root -' > /etc/tmpfiles.d/nas-rootless-gpu.conf
    printf 'cdiVersion: 0.5.0\nkind: nvidia.com/gpu\n' > /var/run/cdi/nvidia.yaml
    run s here
    [ "$status" -eq 0 ]
    [[ "$output" == *"--device nvidia.com/gpu=all"* ]]
    [[ "$output" != *"尚未支援"* ]]
    [[ "$output" != *"install-rootless-gpu.sh here"* ]]
    run s check
    [[ "$output" == *"--device nvidia.com/gpu=all"* ]]
    [[ "$output" != *"尚未支援"* ]]
}

@test "rootless:只有 tmpfiles 設定、沒有 CDI spec 時仍提示執行 install-rootless-gpu.sh" {
    rm -rf /etc/cdi /var/run/cdi /etc/tmpfiles.d/nas-rootless-gpu.conf
    stub nvidia-smi
    mkdir -p /etc/tmpfiles.d
    echo 'd /run/cdi 0755 root root -' > /etc/tmpfiles.d/nas-rootless-gpu.conf
    run s check
    [[ "$output" == *"install-rootless-gpu.sh here"* ]]
    [[ "$output" != *"--device nvidia.com/gpu=all"* ]]
}

@test "rootless:check 在 rootful socket 有額外 ACL 時失敗" {
    gpasswd -d rladm docker >/dev/null
    s here
    run s check
    echo "$output"
    [ "$status" -eq 0 ]
    setfacl -m g:1000005:rw /run/docker.sock
    run s check
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"ACL"* ]]
}

@test "rootless:check --user 確認帳號碰不到 rootful socket" {
    gpasswd -d rladm docker >/dev/null
    s here
    s subid --user rlu5
    run s check --user rlu5
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"*"rlu5"*"rootful"* ]]
    setfacl -m u:1000005:rw /run/docker.sock
    run s check --user rlu5
    [ "$status" -ne 0 ]
}

@test "rootless:check --user 在使用者 daemon 有回應時確認是 rootless" {
    gpasswd -d rladm docker >/dev/null
    s here
    s subid --user rlu5
    install -d -m700 -o rlu5 /run/user/1000005
    make_socket /run/user/1000005/bus
    make_socket /run/user/1000005/docker.sock; chown rlu5 /run/user/1000005/docker.sock
    printf '#!/bin/sh\ncase "$*" in *SecurityOptions*) echo "[\\"name=seccomp\\",\\"name=rootless\\"]" ;; esac\n' > /usr/bin/docker
    run s check --user rlu5
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"*"rootless daemon"* ]]
    printf '#!/bin/sh\nexit 1\n' > /usr/bin/docker
    run s check --user rlu5
    [ "$status" -ne 0 ]
}

@test "rootless:check 沒有部署時失敗" {
    run s check
    [ "$status" -ne 0 ]
}

@test "rootless:remove 拿掉系統設定,保留 subuid 與使用者的 data-root" {
    s here
    s here
    s prepare 1000005
    install -d -m700 -o rlu5 /run/user/1000005
    make_socket /run/user/1000005/docker.sock
    stub systemctl 'case "$*" in *"show -p FragmentPath --value docker.service"*) echo /etc/systemd/user/docker.service ;; esac; exit 0'
    run s remove
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$UNIT" ]; [ ! -e "$PROFILE" ]; [ ! -e "$PAMP" ]; [ ! -e "$DELEGATE" ]; [ ! -e "$WRAP" ]; [ ! -e "$SELFDST" ]
    ! grep -q lab-rootless-docker /etc/pam.d/common-session || false
    grep -q '^1000005:' /etc/subuid
    [ -d /var/lib/rootless-docker/1000005 ]
    [ -x /usr/bin/docker ]
    calls | grep -q 'systemctl --user -M rlu5@ stop docker.service'
    calls | grep -q 'loginctl disable-linger rlu5'

}

@test "rootless:linger 只對 rootless 帳號開關" {
    s here
    s subid --user rlu5
    run s linger --user rlu5
    [ "$status" -eq 0 ]
    calls | grep -q 'loginctl enable-linger rlu5'
    run s linger --user rlu5 --off
    calls | grep -q 'loginctl disable-linger rlu5'
    run s linger --user rladm
    [ "$status" -ne 0 ]
    ! calls | grep -q 'enable-linger rladm' || false
}

@test "rootless:remote 需要 --host" {
    run s remote
    [ "$status" -ne 0 ]
}

@test "rootless:dockerd 屬於 docker.io-app、腳本在 docker.io 套件時也找得到 dockerd-rootless.sh" {
    stub dpkg 'case "$1" in -S) case "$2" in *"*"*) echo "docker.io: '"$T"'/contrib/dockerd-rootless.sh" ;; *) echo "docker.io-app: $2" ;; esac ;; -L) [ "$2" = docker.io ] && echo '"$T"'/contrib/dockerd-rootless.sh ;; esac; exit 0'
    run s here
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx "ExecStart=$T/contrib/dockerd-rootless.sh --data-root /var/lib/rootless-docker/%U" "$UNIT"
    calls | grep -q 'install.* rootlesskit'
}

wait_call() { local i; for i in $(seq 1 50); do calls | grep -q "$1" && return 0; sleep 0.1; done; return 1; }

@test "rootless:prepare 預設替 rootless 帳號開 linger(#64 決定 2),不擋啟動" {
    run s prepare 1000005
    [ "$status" -eq 0 ]
    wait_call 'loginctl enable-linger rlu5'
}

@test "rootless:prepare 不替 docker 群組、本機帳號開 linger,已經開的不再呼叫" {
    s prepare 1000007
    s prepare 1500
    mkdir -p /var/lib/systemd/linger; : > /var/lib/systemd/linger/rlu5
    s prepare 1000005
    sleep 1
    ! calls | grep -q 'enable-linger' || false
}

@test "rootless:linger --off 之後 prepare 不再自動開,linger 再開時恢復" {
    s subid --user rlu5
    run s linger --user rlu5 --off
    [ "$status" -eq 0 ]
    grep -qx rlu5 /etc/rootless-docker/no-linger
    s prepare 1000005
    sleep 1
    ! calls | grep -q 'enable-linger' || false
    run s linger --user rlu5
    [ "$status" -eq 0 ]
    ! grep -qx rlu5 /etc/rootless-docker/no-linger || false
    calls | grep -q 'loginctl enable-linger rlu5'
}

@test "rootless:prepare 不讀 BASH_ENV、ENV,也不用呼叫端的 PATH(#242 H3)" {
    s here
    printf 'touch %s/pwned\n' "$T" > "$T/evil.sh"
    mkdir -p "$T/evilbin"
    printf '#!/bin/sh\ntouch %s/pwned-path\nexec /usr/bin/id "$@"\n' "$T" > "$T/evilbin/id"; chmod 755 "$T/evilbin/id"
    cmd="$(sed -n 's/^ExecStartPre=+-//p' "$PREP")"
    cmd="${cmd//%i/1000005}"
    run env BASH_ENV="$T/evil.sh" ENV="$T/evil.sh" PATH="$T/evilbin:/usr/sbin:/usr/bin:/sbin:/bin" $cmd
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e "$T/pwned" ]
    [ ! -e "$T/pwned-path" ]
    grep -qx '1000005:2000327680:65536' /etc/subuid
}

@test "rootless:lock 放在 root 專用的 /run/rootless-docker,別人先建的舊 lock 檔不影響(#242 H4)" {
    mkdir -p /run/lock; : > /run/lock/rootless-docker-subid.lock; chown rlu6 /run/lock/rootless-docker-subid.lock
    run s subid --user rlu5
    [ "$status" -eq 0 ]
    [ "$(stat -c '%a %U' /run/rootless-docker)" = "700 root" ]
    grep -qx '1000005:2000327680:65536' /etc/subuid
}

@test "rootless:寫檔失敗時 here 失敗(#242 H5)" {
    mkdir -p "$PROFILE"
    run s here
    rmdir "$PROFILE"
    [ "$status" -ne 0 ]
}

@test "rootless:subuid 衝突時 subgid 也不寫,範圍不對的帳號不算 rootless(#242 M1)" {
    printf 'rlu5:300000:65536\n' > /etc/subuid
    run s subid --user rlu5
    [ "$status" -ne 0 ]
    [ ! -s /etc/subgid ]
    s here
    printf '1000005:300000:65536\n' > /etc/subuid; printf '1000005:300000:65536\n' > /etc/subgid
    ! runuser -u rlu5 -- bash "$SELFDST" eligible || false
}

@test "rootless:check --user 在 runuser 失敗時列 NG(#242 M7)" {
    gpasswd -d rladm docker >/dev/null
    s here
    s subid --user rlu5
    stub runuser 'exit 1'
    run s check --user rlu5
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"* ]]
}

@test "rootless:已經有別人的檔案時 here 停止不覆蓋,remove 也不刪(#242 M8)" {
    mkdir -p "$(dirname "$UNIT")"; printf '[Service]\nExecStart=/bin/true\n' > "$UNIT"
    run s here
    [ "$status" -ne 0 ]
    [ "$(cat "$UNIT")" = "$(printf '[Service]\nExecStart=/bin/true')" ]
    [ ! -e "$PROFILE" ]
    rm -f "$UNIT"
    ln -s /nonexistent "$WRAP"
    run s here
    [ "$status" -ne 0 ]
    rm -f "$WRAP"
    s here
    printf 'export FOO=1\n' > "$PROFILE"
    run s remove
    [ -e "$PROFILE" ]
}

@test "rootless:check 在 rootful socket 不是 root:docker 660、或 LDAP 帳號在 docker 群組時失敗(#242 H2)" {
    gpasswd -d rladm docker >/dev/null
    s here
    run s check
    [ "$status" -eq 0 ]
    chown root:root /run/docker.sock
    run s check
    [ "$status" -ne 0 ]
    chown root:docker /run/docker.sock
    usermod -aG docker rlu6
    run s check
    gpasswd -d rlu6 docker
    [ "$status" -ne 0 ]
    [[ "$output" == *"rlu6"* ]]
}

@test "rootless:profile.d 在已設 DOCKER_CONTEXT 時不設 DOCKER_HOST(#242 L1)" {
    s here
    s subid --user rlu5
    [ -z "$(runuser -u rlu5 -- env DOCKER_CONTEXT=x sh -c ". $PROFILE; echo \$DOCKER_HOST")" ]
}

@test "rootless:here 之後 /etc/pam.d 沒有任何一行會以 root 執行這支腳本(#242 C-H1)" {
    s here
    ! grep -rq 'lab-rootless-docker\|install-rootless-docker' /etc/pam.d || false
}

@test "rootless:check 在 sssd 開了 id mapping 或 max_id 碰到 subuid 範圍時失敗(#242 C-M1)" {
    gpasswd -d rladm docker >/dev/null
    s here
    mkdir -p /etc/sssd
    printf '[domain/x]\nmin_id = 1000000\nmax_id = 0\n' > /etc/sssd/sssd.conf
    run s check
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"sssd"* ]]
    printf '[domain/x]\nldap_id_mapping = true\n' > /etc/sssd/sssd.conf
    run s check
    [ "$status" -ne 0 ]
    [[ "$output" == *"ldap_id_mapping"* ]]
    printf '[domain/x]\nmin_id = 1000000\nmax_id = 2100000000\n' > /etc/sssd/sssd.conf
    run s check
    rm -rf /etc/sssd
    [ "$status" -ne 0 ]
    [[ "$output" == *"max_id"* ]]
}

@test "rootless:check --user 對超過上限的 uid 明確列 NG 並寫出上限(#242 C-M1)" {
    s here
    run s check --user rlover
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"1002247"* ]]
}

@test "rootless:linger 的帳號名稱照字面比對,數字 uid 換成帳號名稱再記錄(#242 B-H5)" {
    id r.u8 >/dev/null 2>&1 || useradd -M -u 1000008 -s /bin/bash r.u8
    s here
    s subid --user r.u8
    s subid --user rlu5
    mkdir -p /etc/rootless-docker
    printf 'rxu8\nr.u8\n' > /etc/rootless-docker/no-linger
    run s linger --user r.u8
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx rxu8 /etc/rootless-docker/no-linger
    ! grep -qxF 'r.u8' /etc/rootless-docker/no-linger || false
    run s linger --off --user 1000005
    [ "$status" -eq 0 ]
    grep -qx rlu5 /etc/rootless-docker/no-linger
    ! grep -qx 1000005 /etc/rootless-docker/no-linger || false
    calls | grep -q 'loginctl disable-linger rlu5'
    run s linger --user 1000005
    [ "$status" -eq 0 ]
    ! grep -qx rlu5 /etc/rootless-docker/no-linger || false
}

@test "rootless:check 不是 root 執行時停止,不會把 runuser 失敗當成 OK(#242 B-H1)" {
    s here
    run runuser -u rlu5 -- bash "$S" check --user rlu5
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"要用 root 執行"* ]]
}

@test "rootless:here 移除舊版的 PAM 設定(#242 B-M6)" {
    printf 'Name: rootless docker\nSession:\n\toptional pam_exec.so quiet /usr/bin/timeout 10 /usr/local/sbin/lab-rootless-docker pam\n' > "$PAMP"
    echo "session optional pam_exec.so quiet /usr/bin/timeout 10 /usr/local/sbin/lab-rootless-docker pam" >> /etc/pam.d/common-session
    run s here
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep -q '^pam-auth-update --remove rootless-docker'
    [ ! -e "$PAMP" ]
    ! grep -q lab-rootless-docker /etc/pam.d/common-session || false
}

@test "rootless:舊版的 PAM 設定拿不掉時 here 停止(#242 B-M6)" {
    printf 'Name: rootless docker\nSession:\n\toptional pam_exec.so quiet /usr/bin/timeout 10 /usr/local/sbin/lab-rootless-docker pam\n' > "$PAMP"
    echo "session optional pam_exec.so quiet /usr/bin/timeout 10 /usr/local/sbin/lab-rootless-docker pam" >> /etc/pam.d/common-session
    stub pam-auth-update 'exit 1'
    run s here
    [ "$status" -ne 0 ]
    [ -e "$PAMP" ]
}

@test "rootless:check 在 /etc/pam.d 還有呼叫這支腳本時失敗(#242 B-H3)" {
    gpasswd -d rladm docker >/dev/null
    s here
    echo "session optional pam_exec.so quiet /usr/local/sbin/lab-rootless-docker pam" > /etc/pam.d/common-session-noninteractive
    run s check
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"common-session-noninteractive"* ]]
}

@test "rootless:check 在 getfacl 不能用時列 NG(#242 B-H2)" {
    gpasswd -d rladm docker >/dev/null
    s here
    run s check
    [ "$status" -eq 0 ]
    stub getfacl 'exit 1'
    run s check
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"getfacl"* ]]
}

@test "rootless:check 在 dbus-user-session 沒裝時列 NG(#242 B-L3)" {
    gpasswd -d rladm docker >/dev/null
    s here
    run s check
    [ "$status" -eq 0 ]
    mv /usr/lib/systemd/user/dbus.socket "$T/dbus.socket.moved"
    run s check
    mv "$T/dbus.socket.moved" /usr/lib/systemd/user/dbus.socket
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"dbus-user-session"* ]]
}

@test "rootless:docker --version、--help 不啟動 daemon,沒有 XDG_RUNTIME_DIR 時補上(#242 B-L1)" {
    s here
    s subid --user rlu5
    install -d -m700 -o rlu5 /run/user/1000005
    stub systemctl 'echo "systemctl $* XDG=${XDG_RUNTIME_DIR:-}" >> '"$T"'/log/calls; perl -MIO::Socket::UNIX -e "IO::Socket::UNIX->new(Type=>SOCK_STREAM(),Local=>shift,Listen=>1)" /run/user/1000005/docker.sock'
    chmod 755 "$T" "$T/bin"; chmod 777 "$T/log"; touch "$T/log/calls"; chmod 666 "$T/log/calls"
    for a in --version -v --help -h help; do
        run runuser -u rlu5 -- env -u XDG_RUNTIME_DIR PATH="$T/bin:/usr/local/bin:/usr/bin:/bin" docker "$a"
        [ "$status" -eq 0 ]
    done
    ! calls | grep -q 'enable --now' || false
    run runuser -u rlu5 -- env -u XDG_RUNTIME_DIR PATH="$T/bin:/usr/local/bin:/usr/bin:/bin" docker ps
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep -q 'enable --now docker.service XDG=/run/user/1000005'
}

@test "rootless:check --user 用 root 建的空 DOCKER_CONFIG、新的 session、stdin 是 /dev/null 執行 docker(#242 再審 H-1)" {
    gpasswd -d rladm docker >/dev/null
    s here
    s subid --user rlu5
    install -d -m700 -o rlu5 /run/user/1000005
    make_socket /run/user/1000005/bus
    make_socket /run/user/1000005/docker.sock; chown rlu5 /run/user/1000005/docker.sock
    rm -f /tmp/rl-docker-env
    printf '#!/bin/sh\necho "cfg=${DOCKER_CONFIG:-} sid=$(cut -d" " -f6 /proc/$$/stat) in=$(readlink /proc/$$/fd/0)" > /tmp/rl-docker-env\nd="${DOCKER_CONFIG:-}"; [ -n "$d" ] && echo "owner=$(stat -c %%U "$d") n=$(ls -A "$d" | wc -l)" >> /tmp/rl-docker-env\necho "[\\"name=rootless\\"]"\n' > /usr/bin/docker
    run s check --user rlu5
    echo "$output"; cat /tmp/rl-docker-env
    [ "$status" -eq 0 ]
    mysid="$(cut -d' ' -f6 /proc/$$/stat)"
    grep -q '^cfg=/' /tmp/rl-docker-env
    ! grep -q "sid=${mysid} " /tmp/rl-docker-env || false
    grep -q 'in=/dev/null' /tmp/rl-docker-env
    grep -qx 'owner=root n=0' /tmp/rl-docker-env
    d="$(sed -n 's/^cfg=\([^ ]*\) .*/\1/p' /tmp/rl-docker-env)"
    [ ! -e "$d" ]
    rm -f /tmp/rl-docker-env
}

@test "rootless:check --user 在使用者的 docker.sock 不回應時不會卡住(#242 再審 H-1)" {
    gpasswd -d rladm docker >/dev/null
    s here
    s subid --user rlu5
    install -d -m700 -o rlu5 /run/user/1000005
    make_socket /run/user/1000005/bus
    make_socket /run/user/1000005/docker.sock; chown rlu5 /run/user/1000005/docker.sock
    printf '#!/bin/sh\nexec sleep 120\n' > /usr/bin/docker
    start=$(date +%s)
    run timeout 60 bash "$S" check --user rlu5
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$status" -ne 124 ]
    [ $(( $(date +%s) - start )) -lt 40 ]
    [[ "$output" == *"NG"*"rootless daemon"* ]]
}

@test "rootless:pam-configs 已不在但 /etc/pam.d 還有舊行時 here 停止,不裝腳本(#242 再審 M-1)" {
    rm -f "$PAMP"
    echo "session optional pam_exec.so quiet /usr/bin/timeout 10 /usr/local/sbin/lab-rootless-docker pam" >> /etc/pam.d/common-session
    run s here
    echo "$output"
    [ "$status" -ne 0 ]
    [ ! -e "$SELFDST" ]
    [ ! -e "$UNIT" ]
}

@test "rootless:pam-auth-update 成功但沒有拿掉舊行時 here 停止並保留 profile(#242 再審 M-1)" {
    printf 'Name: rootless docker\nSession:\n\toptional pam_exec.so quiet /usr/bin/timeout 10 /usr/local/sbin/lab-rootless-docker pam\n' > "$PAMP"
    echo "session optional pam_exec.so quiet /usr/bin/timeout 10 /usr/local/sbin/lab-rootless-docker pam" >> /etc/pam.d/common-session
    stub pam-auth-update 'echo "Local modifications to /etc/pam.d/common-*, not updating."; exit 0'
    run s here
    echo "$output"
    [ "$status" -ne 0 ]
    [ -e "$PAMP" ]
    [ ! -e "$SELFDST" ]
}

@test "rootless:remove 在 pam-auth-update 失敗時失敗,保留 profile(#242 再審 M-1)" {
    s here
    printf 'Name: rootless docker\nSession:\n\toptional pam_exec.so quiet /usr/bin/timeout 10 /usr/local/sbin/lab-rootless-docker pam\n' > "$PAMP"
    echo "session optional pam_exec.so quiet /usr/bin/timeout 10 /usr/local/sbin/lab-rootless-docker pam" >> /etc/pam.d/common-session
    stub pam-auth-update 'exit 1'
    run s remove
    echo "$output"
    [ "$status" -ne 0 ]
    [ -e "$PAMP" ]
}

@test "rootless:remove 在 /etc/pam.d 還有舊行(profile 不在)時失敗(#242 再審 M-1)" {
    s here
    echo "session optional pam_exec.so quiet /usr/bin/timeout 10 /usr/local/sbin/lab-rootless-docker pam" >> /etc/pam.d/common-session
    run s remove
    echo "$output"
    [ "$status" -ne 0 ]
}

@test "rootless:prepare 配不到 subuid 時不建 data-root(#242 再審 Low-6)" {
    s here
    install -d -m0755 /run/rootless-docker
    run s prepare 1000005
    [ "$status" -eq 0 ]
    [ ! -e /var/lib/rootless-docker/1000005 ]
}

@test "rootless:usage 不再提 PAM(#242 再審 Low-11)" {
    run s --help
    [[ "$output" != *PAM* ]]
}

U5=1000005
U6=1000006

mgr_systemctl() {
    stub systemctl 'case "$*" in
*"-p Listen"*) echo "/run/docker.sock (Stream)" ;;
"list-units --type=service --state=running --no-legend --plain user@*.service") [ -z "${FAKE_LIST_FAIL:-}" ] || exit 1; for u in ${FAKE_RUNNING:-}; do echo "user@$u.service loaded active running User Manager for UID $u"; done ;;
"is-active --quiet user@"*) u="${3#user@}"; u="${u%.service}"; [[ " ${FAKE_RUNNING:-} " == *" $u "* ]] ;;
"--user -M "*"@ daemon-reload") [ -z "${FAKE_RELOAD_FAIL:-}" ] || exit 1 ;;
"show -p NeedDaemonReload --value user@"*) echo "${FAKE_NDR:-no}" ;;
"show -p DropInPaths --value user@"*) echo "${FAKE_DROPINS-/usr/lib/systemd/system/user@.service.d/timeout.conf /etc/systemd/system/user@.service.d/rootless-docker-delegate.conf /etc/systemd/system/user@.service.d/rootless-docker-prepare.conf}" ;;
esac'
}

@test "rootless:here 替安裝前就在跑的 user manager 補 subuid/subgid、data-root 並 daemon-reload,不自動重啟" {
    mgr_systemctl
    FAKE_RUNNING="1000005 1000007 1500" run s here
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx '1000005:2000327680:65536' /etc/subuid
    grep -qx '1000005:2000327680:65536' /etc/subgid
    [ "$(stat -c '%a %u' /var/lib/rootless-docker/1000005)" = "700 1000005" ]
    calls | grep -qx 'systemctl --user -M rlu5@ daemon-reload'
    ! calls | grep -q 'restart user@' || false
    [[ "$output" == *"subid --user rlu5 --restart"* ]]
    ! grep -q '^1000007:' /etc/subuid || false
    ! calls | grep -qE -- '-M (rladm|rllocal)@' || false
}

@test "rootless:here 不碰已經配好 subuid 與 data-root 的帳號" {
    mgr_systemctl
    printf '1000006:2000393216:65536\n' > /etc/subuid; printf '1000006:2000393216:65536\n' > /etc/subgid
    install -d -m0711 /var/lib/rootless-docker; install -d -m0700 -o 1000006 /var/lib/rootless-docker/1000006
    FAKE_RUNNING=1000006 run s here
    [ "$status" -eq 0 ]
    ! calls | grep -q 'restart user@' || false
    [ "$(stat -c '%a %u' /var/lib/rootless-docker/1000006)" = "700 1000006" ]
    [ "$(cat /etc/subuid)" = "1000006:2000393216:65536" ]
    [[ "$output" != *"subid --user rlu6"* ]]
}

@test "rootless:here 重跑時補上次沒建好的 data-root" {
    mgr_systemctl
    printf '1000006:2000393216:65536\n' > /etc/subuid; printf '1000006:2000393216:65536\n' > /etc/subgid
    FAKE_RUNNING=1000006 run s here
    [ "$status" -eq 0 ]
    [ "$(stat -c '%a %u' /var/lib/rootless-docker/1000006)" = "700 1000006" ]
    calls | grep -qx 'systemctl --user -M rlu6@ daemon-reload'
}

@test "rootless:here 遇到 subuid 範圍衝突時只警告,不 reload" {
    mgr_systemctl
    printf 'rlu5:300000:65536\n' > /etc/subuid
    FAKE_RUNNING=1000005 run s here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat /etc/subuid)" = "rlu5:300000:65536" ]
    ! calls | grep -q -- '-M rlu5@' || false
    [[ "$output" == *"rlu5 的 subuid/subgid 沒有配"* ]]
}

@test "rootless:here 列不出正在跑的 user manager 時失敗" {
    mgr_systemctl
    FAKE_LIST_FAIL=1 run s here
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"列不出正在跑的 user manager"* ]]
}

@test "rootless:here 的 daemon-reload 失敗時警告" {
    mgr_systemctl
    FAKE_RUNNING=1000005 FAKE_RELOAD_FAIL=1 run s here
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"rlu5 的 user manager daemon-reload 失敗"* ]]
}

@test "rootless:subid 對在跑的 user manager 只 daemon-reload,加 --restart 才重啟" {
    mgr_systemctl
    FAKE_RUNNING=1000005 run s subid --user rlu5
    [ "$status" -eq 0 ]
    calls | grep -qx 'systemctl --user -M rlu5@ daemon-reload'
    ! calls | grep -q 'restart user@' || false
    s here >/dev/null
    FAKE_RUNNING=1000005 run s subid --user rlu5 --restart
    [ "$status" -eq 0 ]
    [ "$(calls | grep -c "^systemctl restart user@${U5}.service$")" -eq 1 ]
    run s subid --user rlu6 --restart
    [ "$status" -eq 0 ]
    ! calls | grep -q "restart user@${U6}" || false
}

@test "rootless:subid --restart 不重啟 docker 群組帳號的 user manager" {
    mgr_systemctl
    s here >/dev/null
    FAKE_RUNNING=1000007 run s subid --user rladm --restart
    [ "$status" -ne 0 ]
    ! calls | grep -q 'restart user@' || false
}

@test "rootless:subid 給數字 uid 時用帳號名稱,不會繞過 no-linger" {
    mgr_systemctl
    install -d -m0755 /etc/rootless-docker; echo rlu5 > /etc/rootless-docker/no-linger
    FAKE_RUNNING=1000005 run s subid --user 1000005
    [ "$status" -eq 0 ]
    sleep 1
    calls | grep -qx 'systemctl --user -M rlu5@ daemon-reload'
    ! calls | grep -q 'enable-linger' || false
}

@test "rootless:對使用者 user manager 的 systemctl 有 timeout,卡住的 manager 不會讓 here 停住" {
    mgr_systemctl
    stub timeout 'shift 3; exec "$@"'
    FAKE_RUNNING=1000005 run s here
    [ "$status" -eq 0 ]
    calls | grep -qx 'timeout -k 3 10 systemctl --user -M rlu5@ daemon-reload'
}

@test "rootless:subid --restart 在還沒執行 here(沒有 cgroup 委派設定)時不重啟" {
    mgr_systemctl
    FAKE_RUNNING=1000005 run s subid --user rlu5 --restart
    echo "$output"
    [ "$status" -ne 0 ]
    ! calls | grep -q 'restart user@' || false
    [[ "$output" == *"先執行 here"* ]]
}

@test "rootless:重跑 here 時檔案沒變也 daemon-reload,上次 reload 失敗可以補(#242 C-4)" {
    s here
    : > "$T/log/calls"
    run s here
    [ "$status" -eq 0 ]
    [ "$(calls | grep -cx 'systemctl daemon-reload')" -eq 1 ]
}

@test "rootless:check 確認正在跑的 user manager 已載入兩個 drop-in、不需要 daemon-reload(#242 C-4)" {
    gpasswd -d rladm docker >/dev/null
    mgr_systemctl
    s here
    FAKE_RUNNING=1000005 run s check
    echo "$output"
    [ "$status" -eq 0 ]
    FAKE_RUNNING=1000005 FAKE_NDR=yes run s check
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"daemon-reload"* ]]
    FAKE_RUNNING=1000005 FAKE_DROPINS=/usr/lib/systemd/system/user@.service.d/timeout.conf run s check
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"rootless-docker-prepare.conf"* ]]
    FAKE_RUNNING=1000005 FAKE_LIST_FAIL=1 run s check
    [ "$status" -ne 0 ]
}

@test "rootless:讀 subuid 失敗時兩邊都不寫(#242 C-5)" {
    stub awk 'exit 2'
    run s subid --user rlu5
    echo "$output"
    [ "$status" -ne 0 ]
    [ ! -s /etc/subuid ]
    [ ! -s /etc/subgid ]
}

@test "rootless:subuid、subgid 最後一行沒有換行時不接在同一行(#242 C-5)" {
    printf 'other:100000:65536' > /etc/subuid
    printf 'other:100000:65536' > /etc/subgid
    run s subid --user rlu5
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat /etc/subuid)" = "$(printf 'other:100000:65536\n1000005:2000327680:65536')" ]
    [ "$(cat /etc/subgid)" = "$(printf 'other:100000:65536\n1000005:2000327680:65536')" ]
}

@test "rootless:here 會裝 acl,check、verify 才讀得到 socket 的 ACL(#242 C-8)" {
    run s here
    [ "$status" -eq 0 ]
    calls | grep -q '^apt-get .*install.* uidmap rootlesskit slirp4netns dbus-user-session acl'
}

@test "rootless:remote 的 --host 不能以 - 開頭(#242 C-13)" {
    stub ssh; stub scp
    for h in -V -4.example; do
        run s remote --host "$h"
        [ "$status" -ne 0 ]
    done
    ! calls | grep -q '^ssh\|^scp' || false
}

@test "rootless:--stage 裡沒有 deb 時說明要放什麼,不是無聲結束(#242 C-13)" {
    mkdir -p "$T/stage"
    FAKE_PKG=docker-ce run s here --stage "$T/stage"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"docker-ce-rootless-extras"* ]]
    [ ! -e "$UNIT" ]
}

@test "rootless:--stage 依 deb 的 Package、Version、Architecture 選和 docker-ce 相同的版本(#242 C-13)" {
    mkdir -p "$T/stage"
    for f in 29.1.3-1~ubuntu.24.04~noble_arm64 29.1.3-1~ubuntu.24.04~noble_amd64 29.10.0-1~ubuntu.24.04~noble_amd64; do
        : > "$T/stage/docker-ce-rootless-extras_$f.deb"
    done
    FAKE_PKG=docker-ce run s here --stage "$T/stage"
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep -q "apt-get .*install.* $T/stage/docker-ce-rootless-extras_29.1.3-1~ubuntu.24.04~noble_amd64.deb"
    ! calls | grep '^apt-get' | grep -q 'arm64.deb\|29.10.0' || false
}

@test "rootless:--stage 沒有和 docker-ce 同版本的 deb 時停止,不改檔案(#242 C-13)" {
    mkdir -p "$T/stage"
    : > "$T/stage/docker-ce-rootless-extras_29.10.0-1~ubuntu.24.04~noble_amd64.deb"
    FAKE_PKG=docker-ce run s here --stage "$T/stage"
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"29.1.3"* ]]
    [ ! -e "$UNIT" ]
    ! calls | grep -q '^apt-get' || false
}

@test "rootless:--stage 給相對路徑時 apt-get 拿到絕對路徑,相依套件都在時不跑 apt-get update(#242 C-13)" {
    mkdir -p "$T/stage"
    : > "$T/stage/docker-ce-rootless-extras_29.1.3-1~ubuntu.24.04~noble_amd64.deb"
    cd "$T"
    FAKE_PKG=docker-ce FAKE_INSTALLED="uidmap slirp4netns dbus-user-session acl" run bash "$S" here --stage stage
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep -q "apt-get .*install.* $T/stage/docker-ce-rootless-extras_29.1.3-1~ubuntu.24.04~noble_amd64.deb"
    ! calls | grep -q '^apt-get .*update' || false
}

@test "rootless:docker 指令對不是 rootless 的帳號不設 XDG_RUNTIME_DIR(#242 C-A7)" {
    s here
    printf '#!/bin/sh\necho "xdg=${XDG_RUNTIME_DIR:-none}"\n' > /usr/bin/docker
    run runuser -u rladm -- env -u XDG_RUNTIME_DIR PATH="/usr/local/bin:/usr/bin:/bin" docker ps
    echo "$output"
    [ "$output" = "xdg=none" ]
}

@test "rootless:user unit 變了時對正在跑的 rootless user manager 補 daemon-reload(#242 C-A9)" {
    mgr_systemctl
    s here
    s prepare 1000005
    stub dockerd-rootless.sh
    FAKE_RUNNING=1000005 run s here
    echo "$output"
    [ "$status" -eq 0 ]
    grep -q "^ExecStart=$T/bin/dockerd-rootless.sh " "$UNIT"
    calls | grep -qx 'systemctl --user -M rlu5@ daemon-reload'
    ! calls | grep -q -- '-M rladm@' || false
}

rm_systemctl() {
    stub systemctl 'case "$*" in
*"-p Listen"*) echo "/run/docker.sock (Stream)" ;;
*"show -p FragmentPath --value docker.service"*) [ -z "${FAKE_FRAG_FAIL:-}" ] || exit 1; echo "${FAKE_FRAG-/etc/systemd/user/docker.service}" ;;
*"stop docker.service"*) [ ! -e /etc/systemd/system/user@.service.d/rootless-docker-prepare.conf ] || echo "prep-present" >> '"$T"'/log/calls; exit "${FAKE_STOP_RC:-0}" ;;
esac; exit 0'
}
rm_setup() {
    s here
    s prepare 1000005
    install -d -m700 -o rlu5 /run/user/1000005
    make_socket /run/user/1000005/docker.sock
    rm_systemctl
}

@test "rootless:remove 先拿掉設定再停 daemon,停的時候有 timeout(#242 C-6 C-A3)" {
    rm_setup
    stub timeout 'shift 3; exec "$@"'
    run s remove
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep -q '^timeout .* systemctl --user -M rlu5@ stop docker.service'
    ! calls | grep -q prep-present || false
}

@test "rootless:remove 不停使用者自己的 docker.service(#242 C-6)" {
    rm_setup
    FAKE_FRAG=/home/rlu5/.config/systemd/user/docker.service run s remove
    echo "$output"
    [ "$status" -eq 0 ]
    ! calls | grep -q 'stop docker.service' || false
    [[ "$output" == *"rlu5"*"保留"* ]]
}

@test "rootless:remove 停不下 daemon 或查不到 unit 來源時結束碼非零,重跑會再試(#242 C-6)" {
    rm_setup
    FAKE_STOP_RC=1 run s remove
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" != *"已移除系統設定"* ]]
    FAKE_FRAG_FAIL=1 run s remove
    [ "$status" -ne 0 ]
    run s remove
    [ "$status" -eq 0 ]
    [ "$(calls | grep -c 'rlu5@ stop docker.service')" -ge 2 ]
}

@test "rootless:remove 關不掉的 linger 留在 auto-linger,結束碼非零;linger 已經不在的算完成(#242 C-6)" {
    s here
    mkdir -p /etc/rootless-docker /var/lib/systemd/linger
    printf 'rlu5\nrladm\nrllocal\n' > /etc/rootless-docker/auto-linger
    : > /var/lib/systemd/linger/rlu5; : > /var/lib/systemd/linger/rladm
    printf '#!/bin/sh\necho "loginctl $*" >> %s/log/calls\ncase "$2" in rlu5|rllocal) exit 1 ;; rladm) rm -f /var/lib/systemd/linger/rladm ;; esac\n' "$T" > "$T/bin/loginctl"
    run s remove
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(cat /etc/rootless-docker/auto-linger)" = rlu5 ]
}

@test "rootless:linger 手動開或關都從 auto-linger 拿掉,remove 不再關它(#242 C-11 C-A8)" {
    s here
    s subid --user rlu5
    s subid --user rlu6
    mkdir -p /etc/rootless-docker
    printf 'rlu5\nrlu6\n' > /etc/rootless-docker/auto-linger
    run s linger --user rlu5
    [ "$status" -eq 0 ]
    [ "$(cat /etc/rootless-docker/auto-linger)" = rlu6 ]
    run s linger --user rlu6 --off
    [ "$status" -eq 0 ]
    ! grep -qx rlu6 /etc/rootless-docker/auto-linger || false
}

@test "rootless:linger 更新 no-linger 時 grep 失敗就停止,不清空清單(#242 C-A8)" {
    s here
    s subid --user rlu5
    mkdir -p /etc/rootless-docker
    printf 'other\nrlu5\n' > /etc/rootless-docker/no-linger
    stub grep 'case "$1" in -vxF) exit 2 ;; esac; exec /usr/bin/grep "$@"'
    run s linger --user rlu5
    echo "$output"
    [ "$status" -ne 0 ]
    [ "$(cat /etc/rootless-docker/no-linger)" = "$(printf 'other\nrlu5')" ]
}

@test "rootless:delegate、profile、unit 內容和這支腳本產生的不同時不覆蓋也不刪(#242 C-12)" {
    mkdir -p "$(dirname "$DELEGATE")"
    printf '[Service]\nDelegate=cpu cpuset io memory pids\nMemoryMax=1G\n' > "$DELEGATE"
    run s here
    [ "$status" -ne 0 ]
    grep -qx 'MemoryMax=1G' "$DELEGATE"
    rm -f "$DELEGATE"
    s here
    printf '\nexport FOO=1\n' >> "$PROFILE"
    printf 'Environment=FOO=1\n' >> "$UNIT"
    run s remove
    [ -e "$PROFILE" ]
    [ -e "$UNIT" ]
}

@test "rootless:已部署的檔案與舊版腳本,重跑新的 here 成功且不重啟 user manager(#242 C-12 相容)" {
    mkdir -p /etc/systemd/user /etc/systemd/system/user@.service.d /etc/profile.d /usr/local/sbin /var/lib/rootless-docker
    printf '%s\n' '[Unit]' 'Description=Docker Application Container Engine (Rootless)' 'Documentation=https://docs.docker.com/go/rootless/' '' '[Service]' \
        "Environment=PATH=$T/contrib:/usr/sbin:/usr/bin:/sbin:/bin" 'Environment=DOCKERD_ROOTLESS_ROOTLESSKIT_NET=slirp4netns' \
        'Environment=DOCKERD_ROOTLESS_ROOTLESSKIT_PORT_DRIVER=builtin' 'ExecCondition=/usr/local/sbin/lab-rootless-docker eligible' \
        "ExecStart=$T/contrib/dockerd-rootless.sh --data-root /var/lib/rootless-docker/%U" 'ExecReload=/bin/kill -s HUP $MAINPID' \
        'TimeoutSec=0' 'RestartSec=2' 'Restart=always' 'StartLimitBurst=3' 'StartLimitInterval=60s' 'LimitNOFILE=infinity' 'LimitNPROC=infinity' \
        'LimitCORE=infinity' 'TasksMax=infinity' 'Delegate=yes' 'Type=notify' 'NotifyAccess=all' 'KillMode=mixed' '' '[Install]' 'WantedBy=default.target' > "$UNIT"
    printf '[Service]\nDelegate=cpu cpuset io memory pids\n' > "$DELEGATE"
    printf '[Service]\nExecStartPre=+-/bin/bash -p /usr/local/sbin/lab-rootless-docker prepare %%i\n' > "$PREP"
    printf '%s\n' 'if [ -z "${DOCKER_HOST:-}" ] && [ -z "${DOCKER_CONTEXT:-}" ] && [ -x /usr/local/sbin/lab-rootless-docker ] && /usr/local/sbin/lab-rootless-docker eligible 2>/dev/null; then' \
        '    DOCKER_HOST="unix:///run/user/$(id -u)/docker.sock"' '    export DOCKER_HOST' 'fi' > "$PROFILE"
    printf '#!/usr/bin/env bash\nSELF_DST=/usr/local/sbin/lab-rootless-docker\necho old\n' > "$SELFDST"; chmod 755 "$SELFDST"
    ln -s "$SELFDST" "$WRAP"
    mkdir -p /etc/rootless-docker; echo rlu5 > /etc/rootless-docker/auto-linger
    printf '1000005:2000327680:65536\n' > /etc/subuid; printf '1000005:2000327680:65536\n' > /etc/subgid
    install -d -m0700 -o 1000005 /var/lib/rootless-docker/1000005
    cp "$UNIT" "$T/unit.before"
    mgr_systemctl
    FAKE_RUNNING=1000005 run s here
    echo "$output"
    [ "$status" -eq 0 ]
    cmp "$S" "$SELFDST"
    cmp "$UNIT" "$T/unit.before"
    ! calls | grep -q 'restart user@' || false
    [ "$(cat /etc/rootless-docker/auto-linger)" = rlu5 ]
    rm_systemctl
    s remove
    [ ! -e "$UNIT" ]; [ ! -e "$DELEGATE" ]; [ ! -e "$PREP" ]; [ ! -e "$PROFILE" ]
}

@test "rootless:check 在 docker 群組有查不到的成員、或 docker gid 在 sssd 的 LDAP id 範圍內時列 NG(#242 C-7)" {
    gpasswd -d rladm docker >/dev/null
    s here
    run s check
    [ "$status" -eq 0 ]
    cp -a /etc/group "$T/group.orig"
    sed -i 's/^\(docker:[^:]*:[^:]*:\)\(.*\)$/\1\2,ghostmember/; s/^\(docker:[^:]*:[^:]*:\),/\1/' /etc/group
    run s check
    cat "$T/group.orig" > /etc/group
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"ghostmember"* ]]
    mkdir -p /etc/sssd
    printf '[domain/x]\nmin_id = 1\n' > /etc/sssd/sssd.conf
    run s check
    rm -rf /etc/sssd
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"min_id"* ]]
}

@test "rootless:check --user 對還沒登入過的帳號、還沒用過 docker 的帳號只提示,不列 NG(#242 C-A1)" {
    gpasswd -d rladm docker >/dev/null
    s here
    run s check --user rlu5
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"rlu5"*"還沒登入"* ]]
    s prepare 1000005
    install -d -m700 -o rlu5 /run/user/1000005
    make_socket /run/user/1000005/bus
    stub systemctl 'case "$*" in *"-p Listen"*) echo "/run/docker.sock (Stream)" ;; *"is-enabled docker.service"*) echo disabled; exit 1 ;; esac; exit 0'
    run s check --user rlu5
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"rlu5"*"還沒用過 docker"* ]]
    stub systemctl 'case "$*" in *"-p Listen"*) echo "/run/docker.sock (Stream)" ;; *"is-enabled docker.service"*) echo enabled ;; esac; exit 0'
    printf '#!/bin/sh\nexit 1\n' > /usr/bin/docker
    run s check --user rlu5
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"rootless daemon"* ]]
}

@test "rootless:沒有 docker 群組時 check 不會中途結束(#242 R2-A1)" {
    s here
    chown root:root /run/docker.sock
    groupdel docker
    run s check
    groupadd docker
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"/etc/pam.d"* ]]
}

@test "rootless:check --user 查不到 docker.service 狀態(逾時等)時列 NG,只有明確 disabled 才提示(#242 R2-C1)" {
    gpasswd -d rladm docker >/dev/null
    s here
    s prepare 1000005
    install -d -m700 -o rlu5 /run/user/1000005
    make_socket /run/user/1000005/bus
    stub systemctl 'case "$*" in *"-p Listen"*) echo "/run/docker.sock (Stream)" ;; *"is-enabled docker.service"*) exit 124 ;; esac; exit 0'
    run s check --user rlu5
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"docker.service"* ]]
}

@test "rootless:prepare 等鎖期間帳號被 linger --off,拿到鎖後不再開 linger(#242 R2-C2)" {
    s subid --user rlu5
    install -d -m0700 /run/rootless-docker
    ( exec 8>/run/rootless-docker/linger.lock; flock 8; sleep 3 ) &
    sleep 0.5
    s prepare 1000005 &
    p=$!
    sleep 1
    mkdir -p /etc/rootless-docker; echo rlu5 > /etc/rootless-docker/no-linger
    wait "$p"
    wait
    sleep 1
    ! calls | grep -q 'enable-linger rlu5' || false
    ! grep -qx rlu5 /etc/rootless-docker/auto-linger 2>/dev/null || false
}

@test "rootless:linger --off 時 disable-linger 失敗,帳號留在 auto-linger(#242 R2-C3)" {
    s here
    s subid --user rlu5
    mkdir -p /etc/rootless-docker /var/lib/systemd/linger
    echo rlu5 > /etc/rootless-docker/auto-linger
    : > /var/lib/systemd/linger/rlu5
    printf '#!/bin/sh\necho "loginctl $*" >> %s/log/calls\nexit 1\n' "$T" > "$T/bin/loginctl"
    run s linger --user rlu5 --off
    echo "$output"
    [ "$status" -ne 0 ]
    grep -qx rlu5 /etc/rootless-docker/auto-linger
}

@test "rootless:有雜湊紀錄時,改過 ExecStart 的 unit 不算這支腳本的(#242 R2-C4)" {
    s here
    printf '#!/bin/sh\n' > "$T/contrib/custom.sh"; chmod 755 "$T/contrib/custom.sh"
    sed -i "s#^ExecStart=$T/contrib/dockerd-rootless.sh #ExecStart=$T/contrib/custom.sh #" "$UNIT"
    grep -q custom.sh "$UNIT"
    run s remove
    echo "$output"
    [ -e "$UNIT" ]
    grep -q custom.sh "$UNIT"
}

@test "rootless:here 寫入新 unit 後、更新雜湊前中斷,重跑能完成(#242 R3)" {
    s here
    sed -i "s#^[0-9a-f]\{64\}  $UNIT\$#$(printf '0%.0s' $(seq 1 64))  $UNIT#" /etc/rootless-docker/managed.sha256
    grep -q "^0\{64\}  $UNIT\$" /etc/rootless-docker/managed.sha256
    run s here
    echo "$output"
    [ "$status" -eq 0 ]
    grep -qx "$(sha256sum "$UNIT")" /etc/rootless-docker/managed.sha256
    sed -i "s#^[0-9a-f]\{64\}  $UNIT\$#$(printf '0%.0s' $(seq 1 64))  $UNIT#" /etc/rootless-docker/managed.sha256
    stub systemctl 'case "$*" in *"show -p FragmentPath --value docker.service"*) echo /etc/systemd/user/docker.service ;; esac; exit 0'
    run s remove
    [ "$status" -eq 0 ]
    [ ! -e "$UNIT" ]
}

boot_stubs() {
    rm -rf /var/lib/systemd/linger; mkdir -p /var/lib/systemd/linger
    stub sleep 'echo x >> "$T/slept"; [ "$(wc -l < "$T/slept")" -ne "${LDAP_BACK_AFTER:-0}" ] || touch "$T/ldap-up"'
    stub systemctl 'case "$*" in "is-active --quiet user@"*) [ -e "$T/active" ] ;; esac'
    stub loginctl 'touch "$T/active"'
}
slept() { if [ -e "$T/slept" ]; then wc -l < "$T/slept"; else echo 0; fi; }

@test "rootless:here 裝開機補啟動的服務並啟用，remove 停用並刪掉(#624)" {
    FAKE_INSTALLED="uidmap rootlesskit slirp4netns dbus-user-session acl" run s here
    [ "$status" -eq 0 ]
    grep -qxF "ExecStart=/bin/bash -p $SELFDST linger-boot" "$BOOT"
    grep -q '^After=.*sssd.service' "$BOOT"
    grep -qx 'WantedBy=multi-user.target' "$BOOT"
    calls | grep -q 'systemctl enable lab-rootless-linger.service'
    run s remove
    [ "$status" -eq 0 ]
    [ ! -e "$BOOT" ]
    calls | grep -q 'systemctl disable --now lab-rootless-linger.service'
}

@test "rootless:check 會報開機補啟動的服務沒有啟用(#624)" {
    FAKE_INSTALLED="uidmap rootlesskit slirp4netns dbus-user-session acl" s here
    stub systemctl 'case "$*" in "is-enabled --quiet lab-rootless-linger.service") exit 1 ;; esac'
    run s check
    [[ "$output" == *NG*lab-rootless-linger.service* ]]
}

@test "rootless:linger-boot 開機時帳號查不到，查得到之後才補啟動(#624)" {
    boot_stubs
    touch /var/lib/systemd/linger/rlu5
    stub id '[ "$1 $2" != "-u rlu5" ] || [ -e "$T/ldap-up" ] || exit 1; exec /usr/bin/id "$@"'
    LDAP_BACK_AFTER=3 run s linger-boot
    [ "$status" -eq 0 ]
    [ "$(calls | grep -c 'loginctl enable-linger rlu5')" -eq 1 ]
    [ "$(slept)" -eq 4 ]
}

@test "rootless:linger-boot 服務是 failed 時補啟動，都在跑就馬上結束(#624)" {
    boot_stubs
    touch /var/lib/systemd/linger/rlu5
    run s linger-boot
    [ "$status" -eq 0 ]
    calls | grep -q 'loginctl enable-linger rlu5'
    : > "$T/log/calls"; rm -f "$T/slept"
    run s linger-boot
    [ "$status" -eq 0 ]
    [ "$(slept)" -eq 0 ]
    if calls | grep -q enable-linger; then return 1; fi
}

@test "rootless:linger-boot 不動不在 rootless 範圍的本機帳號(#624)" {
    boot_stubs
    touch /var/lib/systemd/linger/rllocal
    run s linger-boot
    [ "$status" -eq 0 ]
    [ "$(slept)" -eq 0 ]
    if calls | grep -q enable-linger; then return 1; fi
}

@test "rootless:linger-boot 一直查不到的帳號最多試一天，結束碼 0(#624)" {
    boot_stubs
    touch /var/lib/systemd/linger/rlgone
    run s linger-boot
    [ "$status" -eq 0 ]
    [ "$(slept)" -eq 1440 ]
    if calls | grep -q enable-linger; then return 1; fi
}

@test "rootless:linger-boot 等待期間 linger 被關掉就不再打開(#624)" {
    boot_stubs
    touch /var/lib/systemd/linger/rlu5
    stub flock 'rm -f /var/lib/systemd/linger/rlu5'
    run s linger-boot
    [ "$status" -eq 0 ]
    if calls | grep -q enable-linger; then return 1; fi
}

@test "rootless:linger-boot 名稱是數字又查不到時，不拿同 uid 的別人來補啟動(#624)" {
    boot_stubs
    touch /var/lib/systemd/linger/1000005
    run s linger-boot
    [ "$status" -eq 0 ]
    if calls | grep -q enable-linger; then return 1; fi
}

@test "rootless:remove 停用不了開機補啟動的服務時停止，不刪任何檔案(#624)" {
    FAKE_INSTALLED="uidmap rootlesskit slirp4netns dbus-user-session acl" s here
    stub systemctl 'case "$*" in "disable --now lab-rootless-linger.service") exit 1 ;; esac'
    run s remove
    [ "$status" -ne 0 ]
    [ -e "$BOOT" ]
    [ -e "$UNIT" ]
    [ -e "$SELFDST" ]
}

@test "rootless:linger-boot 查得到帳號但一直起不來時，試 5 次就放棄(#624)" {
    boot_stubs
    stub loginctl ':'
    touch /var/lib/systemd/linger/rlu5
    run s linger-boot
    [ "$status" -eq 0 ]
    [ "$(calls | grep -c 'loginctl enable-linger rlu5')" -eq 5 ]
    [ "$(slept)" -le 5 ]
    [[ "$output" == *rlu5* ]]
}

@test "rootless:linger-boot 不處理管理員關掉 linger 的帳號(#624)" {
    boot_stubs
    touch /var/lib/systemd/linger/rlu5
    mkdir -p /etc/rootless-docker; echo rlu5 > /etc/rootless-docker/no-linger
    run s linger-boot
    [ "$status" -eq 0 ]
    [ "$(slept)" -eq 0 ]
    if calls | grep -q enable-linger; then return 1; fi
}

@test "rootless:linger-boot 帳號又查不到時重新計算次數，恢復後還會補啟動(#624)" {
    boot_stubs
    touch /var/lib/systemd/linger/rlu5 "$T/ldap-up"
    stub sleep 'echo x >> "$T/slept"; n=$(wc -l < "$T/slept"); [ "$n" -ne 4 ] || rm -f "$T/ldap-up"; [ "$n" -ne 6 ] || touch "$T/ldap-up"'
    stub id '[ "$1 $2" != "-u rlu5" ] || [ -e "$T/ldap-up" ] || exit 1; exec /usr/bin/id "$@"'
    stub loginctl '[ ! -e "$T/slept" ] || [ "$(wc -l < "$T/slept")" -lt 8 ] || touch "$T/active"'
    run s linger-boot
    [ "$status" -eq 0 ]
    [ -e "$T/active" ]
}

@test "rootless:linger-boot logind 已有這個使用者時，改由 systemd 重新啟動 failed 的服務(#624)" {
    boot_stubs
    touch /var/lib/systemd/linger/rlu5
    stub loginctl ':'
    stub systemctl 'case "$*" in "is-active --quiet user@"*) [ -e "$T/active" ] ;; *start*user@1000005.service) touch "$T/active" ;; esac'
    run s linger-boot
    [ "$status" -eq 0 ]
    [ -e "$T/active" ]
    [ "$(slept)" -eq 1 ]
}

@test "rootless:linger-boot sssd 沒起來時不計次數，超過 5 次後恢復仍會補啟動(#624)" {
    boot_stubs
    touch /var/lib/systemd/linger/rlu5
    stub loginctl ':'
    stub systemctl 'up() { [ -e "$T/slept" ] && [ "$(wc -l < "$T/slept")" -ge 8 ]; }
case "$*" in "is-active --quiet user@"*) [ -e "$T/active" ] ;; "is-active --quiet sssd"*) up ;; *start*user@1000005.service) ! up || touch "$T/active" ;; esac'
    run s linger-boot
    [ "$status" -eq 0 ]
    [ -e "$T/active" ]
}

@test "rootless:prepare 等鎖時 remove 已經執行，就不再開 linger(#715)" {
    s subid --user rlu5
    install -d -m0700 /run/rootless-docker
    ( exec 8>/run/rootless-docker/linger.lock; flock 8; sleep 3 ) &
    sleep 0.5
    s prepare 1000005 &
    p=$!
    sleep 1
    touch /run/rootless-docker/removed
    wait "$p"
    wait
    sleep 1
    [ ! -e /etc/rootless-docker/auto-linger ]
    if calls | grep -q enable-linger; then return 1; fi
}

@test "rootless:prepare 背景開 linger 前名單被 remove 清掉，就不開(#715)" {
    touch "$T/fake-flock"
    cat > /usr/sbin/flock <<SH
#!/bin/sh
[ "\$4" = sh ] || exec /usr/bin/flock "\$@"
rm -f /etc/rootless-docker/auto-linger
/usr/bin/flock "\$@"
touch $T/bg
SH
    chmod 755 /usr/sbin/flock
    s prepare 1000005
    for i in $(seq 1 50); do [ ! -e "$T/bg" ] || break; sleep 0.1; done
    [ -e "$T/bg" ]
    if calls | grep -q enable-linger; then return 1; fi
}

@test "rootless:remove 留下已移除的標記，重新安裝時清掉，prepare 恢復開 linger(#715)" {
    export FAKE_INSTALLED="uidmap rootlesskit slirp4netns dbus-user-session acl"
    s here
    s remove
    [ -e /run/rootless-docker/removed ]
    s here
    [ ! -e /run/rootless-docker/removed ]
    s prepare 1000005
    wait_call 'loginctl enable-linger rlu5'
}

@test "rootless:remove 會等正在寫 auto-linger 的 prepare，寫好的名單一併清掉(#715)" {
    stub flock '[ "$*" != "-w 10 8" ] || { mkdir -p /etc/rootless-docker; echo rlu5 > /etc/rootless-docker/auto-linger; }; shift 3; [ $# -eq 0 ] || exec "$@"'
    run s remove
    [ "$status" -eq 0 ]
    [ ! -e /etc/rootless-docker/auto-linger ]
    calls | grep -q 'loginctl disable-linger rlu5'
}

@test "rootless:重新安裝中途失敗時保留已移除的標記(#715)" {
    export FAKE_INSTALLED="uidmap rootlesskit slirp4netns dbus-user-session acl"
    s here
    s remove
    stub systemctl '[ "$*" != daemon-reload ]'
    run s here
    [ "$status" -ne 0 ]
    [ -e /run/rootless-docker/removed ]
    stub systemctl '[ "$1" != enable ]'
    run s here
    [ "$status" -ne 0 ]
    [ -e /run/rootless-docker/removed ]
}

@test "rootless:here 一起裝 lab-journal,check 檢查它,remove 移除" {
    run s here; echo "$output"
    [ "$status" -eq 0 ]
    [ -x /usr/local/bin/lab-journal ]; [ -f /etc/systemd/system/lab-journal.socket ]
    run s check; echo "$output"
    [[ "$output" == *"OK   /etc/systemd/system/lab-journal.socket"* ]]
    rm -f /etc/systemd/system/lab-journal.socket
    run s check
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG   /etc/systemd/system/lab-journal.socket"* ]]
    s here
    run s remove; echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e /usr/local/bin/lab-journal ]; [ ! -e /etc/systemd/system/lab-journal.socket ]
}
