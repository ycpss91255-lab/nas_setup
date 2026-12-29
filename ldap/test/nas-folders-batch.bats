#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"; export S
    export PATH="$S:$PATH"
    printf '#!/bin/sh\nexit 0\n' > "$S/ssh"; cp "$S/ssh" "$S/scp"; chmod +x "$S/ssh" "$S/scp"
}
teardown() { rm -rf "$S"; }

batch() {
    cat > "$S/run" <<'R'
source "$1"
check_ssh_version() { :; }; ask_settings() { :; }; ask_nas() { :; }; confirm() { :; }
ask_hosts() { T_HOST=(a b); T_USER=("" ""); T_SHOW=(u@a u@b); T_ROOT=(1 1); }
r_open() { [ "$PRE" != ssh ] || [ "$1" != 1 ]; }
r_ssh_in() { :; }
r_ssh() {
    case "$*" in
        *"id -u"*) echo 0 ;;
        *"$CONF"*) if [ "$1" = 1 ]; then
                       case "$PRE" in absent) echo absent; return 0 ;; lost) return 255 ;; err) return 2 ;; esac
                   fi
                   echo installed ;;
        *"/etc/passwd"*) ;;
    esac
}
run_on() { [ "$RUN" != fail ] || [ "$1" != 1 ]; }
main --yes
R
    PRE="$2" RUN="$3" run script -qec "bash $S/run /repo/$1" /dev/null
    echo "$output"
}

@test "ldap/install-nas-folders.sh:全部完成時結束碼 0" {
    batch ldap/install-nas-folders.sh ok ok
    [ "$status" -eq 0 ]
}

@test "ldap/install-nas-folders.sh:有一台失敗就回傳非零" {
    batch ldap/install-nas-folders.sh ok fail
    [ "$status" -ne 0 ]
    [[ "$output" == *失敗*u@b* ]]
}

@test "ldap/install-nas-folders.sh:有一台檢查沒過被跳過就回傳非零" {
    batch ldap/install-nas-folders.sh ssh ok
    [ "$status" -ne 0 ]
    [[ "$output" == *完成*u@a* ]]
}

@test "ldap/remove-nas-folders.sh:全部完成時結束碼 0" {
    batch ldap/remove-nas-folders.sh ok ok
    [ "$status" -eq 0 ]
}

@test "ldap/remove-nas-folders.sh:有一台失敗就回傳非零" {
    batch ldap/remove-nas-folders.sh ok fail
    [ "$status" -ne 0 ]
    [[ "$output" == *失敗*u@b* ]]
}

@test "ldap/remove-nas-folders.sh:有一台檢查沒過被跳過就回傳非零" {
    batch ldap/remove-nas-folders.sh ssh ok
    [ "$status" -ne 0 ]
    [[ "$output" == *完成*u@a* ]]
}

@test "ldap/remove-nas-folders.sh:沒裝過的機器不用移除,不算失敗" {
    batch ldap/remove-nas-folders.sh absent ok
    [ "$status" -eq 0 ]
    [[ "$output" == *不用移除*u@b* ]]
}

@test "ldap/remove-nas-folders.sh:檢查途中斷線不能當成沒裝過" {
    batch ldap/remove-nas-folders.sh lost ok
    [ "$status" -ne 0 ]
    [[ "$output" == *"SSH 連線中斷"* ]]
    [[ "$output" == *完成*u@a* ]]
}

@test "ldap/remove-nas-folders.sh:檢查指令出錯不能當成沒裝過" {
    batch ldap/remove-nas-folders.sh err ok
    [ "$status" -ne 0 ]
    [[ "$output" != *不用移除*u@b* ]]
}

real_check() {
    bash -c '
        source /repo/ldap/remove-nas-folders.sh
        WORK="$S"; : > "$S/pw.0"
        CONF="$S/conf"; PAM_PROFILE="$S/pam"; FSTAB="$S/fstab"
        T_HOST=(h0); T_SHOW=(admin@h0); T_ROOT=(0); T_USER=(admin)
        r_open() { :; }
        r_ssh() { case "$2" in "id -u") echo 1000 ;; *) echo plain >> "$S/how"; bash -c "$2" ;; esac; }
        r_ssh_in() {
            cat >/dev/null
            case "$2" in *"-v") return 0 ;; esac
            echo sudo >> "$S/how"; bash -c "${2#"sudo -S -p '"''"' "}"
        }
        rc=0; precheck 0 || rc=$?; echo "RC=$rc"; echo "$REASON"
    '
}

@test "ldap/remove-nas-folders.sh:非 root 時用 sudo 檢查，分得出有裝、沒裝" {
    : > "$S/fstab"; : > "$S/conf"
    run real_check; echo "$output"; [[ "$output" == *"RC=0"* ]]
    mv "$S/conf" "$S/conf.off"
    run real_check; echo "$output"; [[ "$output" == *"RC=2"* ]]
    [ "$(sort -u "$S/how")" = sudo ]
}

@test "ldap/remove-nas-folders.sh:實際的檢查讀不到 fstab 時算無法確認" {
    run real_check; echo "$output"
    [[ "$output" == *"RC=1"* ]]
    [[ "$output" == *"無法確認"* ]]
}
