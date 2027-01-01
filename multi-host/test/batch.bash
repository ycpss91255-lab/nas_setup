lab_setup() {
    S=''
    [ -f /.dockerenv ] && [ "$EUID" = 0 ] || skip "只在測試容器以 root 執行"
    S="$(mktemp -d)"
    export S PATH="$S/bin:$PATH" XDG_STATE_HOME="$S/state" TMPDIR="$S"
    mkdir -p "$S/bin" "$S/remote" "$S/secrets"
    touch "$S/runs" "$S/tries" "$S/calls"
    cat > "$S/payload" <<'F'
#!/bin/bash
echo "$HOST $*" >> "$S/runs"
case "$*" in *check*)
    if [ -e "$S/checkhang" ]; then touch "$S/started.$HOST"; exec sleep 30; fi
    cat "$S/check"; exit 0 ;; esac
if [ -e "$S/child" ]; then
    (trap '' TERM; exec bash -c 'sleep 3; touch "$S/child.$HOST"') &
    touch "$S/started.$HOST"
    wait
fi
if [ -e "$S/hang" ]; then
    trap 'echo "$HOST" >> "$S/stopped"; exit 143' TERM
    touch "$S/started.$HOST"
    while :; do sleep .1; done
fi
touch "$S/started.$HOST"
for h in $(cat "$S/together" 2>/dev/null); do
    for ((n=0; n<200; n++)); do [ ! -e "$S/started.$h" ] || break; sleep .05; done
    [ -e "$S/started.$h" ] || { echo "$h 沒有同時執行"; exit 9; }
done
[ ! -e "$S/$HOST.fail" ] || exit 1
touch "$S/finished.$HOST"
F
    cat > "$S/bin/ssh" <<'F'
#!/bin/bash
ctl='' open=0 batch=0 op=''
while [ $# -gt 0 ]; do
    case "$1" in
        -V) echo 'OpenSSH_9.6p1' >&2; exit 0 ;;
        -G) exit 0 ;;
        -O) op="$2"; shift 2 ;;
        -o) case "$2" in ControlPath=*) ctl="${2#*=}" ;; BatchMode=yes) batch=1 ;; esac; shift 2 ;;
        -fN) open=1; shift ;;
        -*) shift ;;
        *) break ;;
    esac
done
export HOST="$1"; shift
[[ "${pw:-}${key:-}${_v:-}" != *right* ]] || echo "$HOST" >> "$S/leaked"
if [ "$op" = exit ]; then rm -f "$ctl"; exit 0; fi
if [ "$open" = 1 ]; then
    echo "$HOST $batch" >> "$S/calls"
    if [ -e "$S/$HOST.offline" ]; then echo 'No route to host' >&2; exit 255; fi
    if [ "$batch" = 1 ]; then
        [ ! -e "$S/$HOST.nokey" ] || { echo 'Permission denied (publickey,password).' >&2; exit 255; }
    else
        echo "ssh $HOST" >> "$S/tries"
        [ ! -e "$S/$HOST.toomany" ] || { echo 'Received disconnect: Too many authentication failures' >&2; exit 255; }
        [ "$("$SSH_ASKPASS")" = right ] || { echo 'Permission denied (publickey,password).' >&2; exit 255; }
    fi
    python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$ctl"
    exit 0
fi
if [ -e "$S/slow" ] && [[ "$*" == *mktemp* ]]; then
    mktemp -d /tmp/nas-slow.XXXXXX > /dev/null; touch "$S/started.$HOST"; exec sleep 30
fi
if [ -z "$ctl" ]; then echo "$HOST 單台" >> "$S/runs"; exit 0; fi
[ -S "$ctl" ] || exit 255
if [ -e "$S/checkhang" ] && [[ "$*" == rm* ]]; then exit 255; fi
export PATH="$S/remote:$PATH"
setsid bash -c "$*" <&0 &
pid=$!
rc=0; wait "$pid" || rc=$?
case "$*" in *"tar -xf - -C "*) dir="${*##*-C \'}"; for f in "${dir%%\'*}"/*.sh; do cp "$S/payload" "$f"; done ;; esac
exit "$rc"
F
    cat > "$S/bin/scp" <<'F'
#!/bin/bash
dest="${*: -1}"; dest="${dest#*:}"
for a; do case "$a" in *.sh) cp "$S/payload" "$dest$(basename "$a")" ;; esac; done
F
    cat > "$S/remote/sudo" <<'F'
#!/bin/bash
pw=0 check=0 ask=''
while [ $# -gt 0 ]; do
    case "$1" in
        -S) pw=1; shift ;;
        -v) check=1; shift ;;
        -p) ask="$2"; shift 2 ;;
        -*) shift ;;
        *) break ;;
    esac
done
[ "$check" = 0 ] || [ ! -e "$S/freecheck" ] || exit 0
if [ ! -e "$S/$HOST.nopw" ]; then
    [ "$pw" = 1 ] || exit 1
    printf %s "$ask" >&2
    IFS= read -r line || exit 1
    echo "sudo $HOST" >> "$S/tries"
    [ ! -e "$S/$HOST.drop" ] || exit 255
    [ "$line" = right ] && [ ! -e "$S/$HOST.nosudo" ] || { echo 'Sorry, try again.' >&2; exit 1; }
fi
[ "$check" = 1 ] && exit 0
export BY_SUDO=1
exec "$@"
F
    printf '#!/bin/bash\n[ "$1" = -u ] && echo 1000\n' > "$S/remote/id"
    printf '#!/bin/bash\n[ ! -e "$S/$HOST.sudodocker" ] || [ -n "${BY_SUDO:-}" ]\n' > "$S/remote/docker"
    printf '#!/bin/bash\nexit 0\n' > "$S/remote/timeout"
    chmod +x "$S/bin/"* "$S/remote/"* "$S/payload"
}

lab_teardown() {
    [ -n "${S:-}" ] || return 0
    rm -rf "$S" /tmp/nas-*
}

lab_passwords() {
    local h
    for h in a b c; do echo "$1" > "$S/secrets/host-$h"; done
    export INSTALL_ALL_SECRETS="$S/secrets"
}

lab_run() {
    if [ -n "${LAB_TTY:-}" ]; then run timeout -k 3 60 script -qec "bash /repo/$*" /dev/null < /dev/null
    else run timeout -k 3 60 setsid --wait bash "/repo/$@" < /dev/null; fi
    output="${output//$'\r'/}"
    echo "$output"; echo "-- runs"; cat "$S/runs"; echo "-- tries"; cat "$S/tries"
}

no_leftovers() { ! compgen -G '/tmp/nas-*' || false; }

runs_together() {
    lab_passwords right
    echo a b c > "$S/together"
    lab_run "$@" --host a,b,c
    [ "$status" -eq 0 ]
    [ "$(grep -vc check "$S/runs")" -eq 3 ]
    [[ "$output" == *"成功 3 台，失敗 0 台，未執行 0 台"* ]]
    [[ "$output" != *只重跑* ]]
    no_leftovers
}

limits_jobs() {
    lab_passwords right
    echo a b > "$S/together"
    printf 'one a\ntwo b\n' > "$S/hosts"
    lab_run "$@" --hosts-file "$S/hosts" --jobs 2
    [ "$status" -eq 0 ]
    lab_run "$@" --host a,b --jobs 0
    [ "$status" -ne 0 ]
    [[ "$output" == *"1 到 50"* ]]
    rm "$S"/started.*
    sed -i 's/n<200/n<20/' "$S/payload"
    lab_run "$@" --host a,b --jobs 1
    [ "$status" -ne 0 ]
}

one_fails() {
    lab_passwords right
    touch "$S/b.fail"
    lab_run "$@" --host a,u@b,c
    [ "$status" -eq 1 ]
    [ -e "$S/finished.a" ]; [ -e "$S/finished.c" ]
    [[ "$output" == *"成功 2 台，失敗 1 台，未執行 0 台"* ]]
    retry="$(grep -A1 '只重跑' <<< "$output" | tail -n1)"
    [[ "$retry" == bash\ *" --host u@b" ]]
    grep -q -- '--jobs 10' <<< "$retry"
    rm "$S/b.fail"; : > "$S/runs"
    if [ -n "${LAB_TTY:-}" ]; then run script -qec "$retry" /dev/null < /dev/null
    else run bash -c "$retry < /dev/null"; fi
    echo "$output"; cat "$S/runs"
    [ "$status" -eq 0 ]
    [ "$(grep -vc check "$S/runs")" -eq 1 ]
    no_leftovers
}

one_offline() {
    lab_passwords right
    touch "$S/b.offline"
    lab_run "$@" --host a,b,c
    [ "$status" -eq 1 ]
    [ -e "$S/finished.a" ]; [ -e "$S/finished.c" ]; [ ! -e "$S/started.b" ]
    [[ "$output" == *"成功 2 台，失敗 0 台，未執行 1 台"* ]]
    [[ "$output" == *"--host b" ]]
}

wrong_password() {
    lab_passwords wrong
    touch "$S"/{a,b,c}.nokey
    lab_run "$@" --host a,b,c
    [ "$status" -ne 0 ]
    [ ! -s "$S/runs" ]
    [ "$(grep -c '^ssh' "$S/tries")" -eq 1 ]
    [[ "$output" == *沒有再試* ]]
    [[ "$output" == *"成功 0 台，失敗 0 台，未執行 3 台"* ]]
    [[ "$output" == *"--host a,b,c"* ]]
}

rejected_later() {
    lab_passwords right
    touch "$S"/{a,b,c}.nokey "$S/b.toomany"
    lab_run "$@" --host a,b,c --jobs 1
    [ "$status" -ne 0 ]
    [ -e "$S/finished.a" ]; [ ! -e "$S/started.b" ]
    ! grep -q ' c$' "$S/tries" || false
    [[ "$output" == *"成功 1 台，失敗 0 台，未執行 2 台"* ]]
    grep -rq 沒有再試 "$S/state" --include=c.log
}

no_sudo_keeps_others() {
    lab_passwords right
    touch "$S"/{a,b,c}.nokey "$S/b.nosudo"
    lab_run "$@" --host a,b,c --jobs 1
    [ "$status" -ne 0 ]
    [ -e "$S/finished.a" ]; [ ! -e "$S/started.b" ]; [ -e "$S/finished.c" ]
    [[ "$output" == *"成功 2 台，失敗 0 台，未執行 1 台"* ]]
}

key_login_rejected_later() {
    lab_passwords right
    touch "$S/b.nosudo"
    lab_run "$@" --host a,b,c --jobs 1
    [ "$status" -ne 0 ]
    [ ! -e "$S/started.b" ]
    ! grep -q ' c$' "$S/tries" || false
}

free_sudo_proves_nothing() {
    lab_passwords wrong
    touch "$S/a.nopw" "$S"/{a,b,c}.sudodocker
    lab_run "$@" --host a,b,c
    [ "$status" -ne 0 ]
    [ -e "$S/finished.a" ]; [ ! -e "$S/started.b" ]; [ ! -e "$S/started.c" ]
    [ "$(grep -c '^sudo' "$S/tries")" -eq 1 ]
}

docker_sudo_rejected() {
    lab_passwords wrong
    touch "$S/freecheck" "$S"/{a,b,c}.sudodocker
    lab_run "$@" --host a,b,c --jobs 1
    [ "$status" -ne 0 ]
    [ ! -s "$S/runs" ]
    [ "$(grep -c '^sudo' "$S/tries")" -eq 1 ]
}

empty_password() {
    lab_passwords right
    touch "$S/b.nokey"; : > "$S/secrets/host-b"
    lab_run "$@" --host a,b
    [ "$status" -ne 0 ]
    [ -e "$S/finished.a" ]; [ ! -e "$S/started.b" ]
    grep -rq 沒有密碼 "$S/state" --include=b.log
}

rejected_keeps_others() {
    lab_passwords right
    touch "$S"/{a,b,c}.nokey "$S/b.nosudo"
    echo other > "$S/secrets/host-b"
    lab_run "$@" --host b,a,c --jobs 1
    [ "$status" -ne 0 ]
    [ -e "$S/finished.a" ]; [ -e "$S/finished.c" ]; [ ! -e "$S/started.b" ]
}

too_many_failures() {
    lab_passwords right
    touch "$S"/{a,b,c}.nokey "$S/a.toomany"
    lab_run "$@" --host a,b,c
    [ "$status" -ne 0 ]
    [ "$(grep -c '^ssh' "$S/tries")" -eq 1 ]
}

dropped_during_check() {
    lab_passwords right
    touch "$S/a.drop"
    lab_run "$@" --host a,b,c
    [ "$status" -ne 0 ]
    [ ! -e "$S/started.a" ]; [ -e "$S/finished.b" ]; [ -e "$S/finished.c" ]
}

unknown_after_interrupt() {
    printf '#!/bin/bash\nexit 3\n' > "$S/remote/pgrep"
    chmod +x "$S/remote/pgrep"
    touch "$S/hang"
    interrupted_run "$@"
    [ "$(grep -c '請登入確認' "$S/out")" -eq 2 ]
    [ "$(compgen -G '/tmp/nas-*' | wc -l)" -eq 2 ]
    pkill -f '^bash /tmp/nas-' || true
    while pgrep -f '^bash /tmp/nas-' > /dev/null; do sleep .1; done
}

interrupted_before_start() {
    touch "$S/slow"
    interrupted_run "$@"
    [ "$(grep -c '請登入確認' "$S/out")" -eq 2 ]
}

no_exported_password() {
    lab_passwords right
    touch "$S"/{a,b}.nokey
    export pw=x key=x _v=x
    lab_run "$@" --host a,b
    unset pw key _v
    [ "$status" -eq 0 ]
    [ ! -e "$S/leaked" ]
}

waits_for_children() {
    touch "$S/child"
    rm -f "$S/hang"
    interrupted_run "$@"
    [ -e "$S/child.a" ]; [ -e "$S/child.b" ]
    no_leftovers
}

other_password_continues() {
    lab_passwords right
    touch "$S"/{a,b,c}.nokey
    echo wrong > "$S/secrets/host-a"
    lab_run "$@" --host a,b,c
    [ "$status" -ne 0 ]
    [ "$(grep -c '^ssh a$' "$S/tries")" -eq 1 ]
    [ ! -e "$S/started.a" ]; [ -e "$S/finished.b" ]; [ -e "$S/finished.c" ]
    ! grep -rE 'wrong|right' "$S/state" || false
}

interrupted() {
    touch "$S/hang"
    interrupted_run "$@"
    [ "$(sort "$S/stopped" | paste -sd,)" = a,b ]
    no_leftovers
}

interrupted_run() {
    local pid rc=0 n
    lab_passwords right
    if [ -n "${LAB_TTY:-}" ]; then script -qec "exec bash /repo/$* --host a,b" /dev/null < /dev/null > "$S/out" 2>&1 3>&- &
    else setsid bash "/repo/$@" --host a,b < /dev/null > "$S/out" 2>&1 3>&- & fi
    pid=$!
    for ((n=0; n<300; n++)); do [ ! -e "$S/started.a" ] || [ ! -e "$S/started.b" ] || break; sleep .1; done
    [ -e "$S/started.b" ]
    sleep .3
    kill -TERM "$(pgrep -of "^bash /repo/${1%%/*}/")"
    wait "$pid" || rc=$?
    cat "$S/out" "$S/runs"
    [ "$rc" -eq 143 ]
}

same_host_twice() {
    lab_passwords right
    lab_run "$@" --host a,u@a
    [ "$status" -ne 0 ]
    [ ! -s "$S/runs" ]
    [[ "$output" == *同一台* ]]
}
