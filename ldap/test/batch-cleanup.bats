#!/usr/bin/env bats

setup() {
    T="$(mktemp -d)"
    export T
}

teardown() { rm -rf "$T"; }

run_cleanup() {
    bash -euc '
        case "$1" in
            */desktop/install-desktop-fixes.sh|*/monitor/client/install-*-exporter.sh)
                T_RDIR=()
                source <(sed -n "/^cleanup() {/,/^}/p" "$1")
                ;;
            *) source "$1" ;;
        esac
        ssh() {
            case " $* " in
                *" -O exit "*) touch "$T/closed"; return 255 ;;
            esac
        }
        WORK="$T/work"
        set -e
        trap "$2" EXIT
    ' _ "$BATS_TEST_DIRNAME/../../$1" "$2"
}

check_cleanup() {
    mkdir "$T/work"
    echo SECRETPW > "$T/work/pw.0"
    run_cleanup "$1" "$2"
    [ ! -e "$T/work" ]
    [ ! -e "$T/closed" ]

    mkdir "$T/work"
    echo SECRETPW > "$T/work/pw.0"
    python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$T/work/cm-0"
    run_cleanup "$1" "$2" || true
    [ -e "$T/closed" ]
    [ ! -e "$T/work" ]
}

@test "install-desktop-fixes.sh:沒有共用連線或關閉連線失敗時都刪除 WORK" {
    check_cleanup desktop/install-desktop-fixes.sh cleanup
}

@test "fix-local-uid.sh:沒有共用連線或關閉連線失敗時都刪除 WORK" {
    check_cleanup ldap/fix-local-uid.sh cleanup
}

@test "install-docker-access.sh:沒有共用連線或關閉連線失敗時都刪除 WORK" {
    check_cleanup ldap/install-docker-access.sh deploy_cleanup
}

@test "install-nas-folders.sh:沒有共用連線或關閉連線失敗時都刪除 WORK" {
    check_cleanup ldap/install-nas-folders.sh deploy_cleanup
}

@test "remove-nas-folders.sh:沒有共用連線或關閉連線失敗時都刪除 WORK" {
    check_cleanup ldap/remove-nas-folders.sh cleanup
}

@test "remove-sssd-ldap.sh:沒有共用連線或關閉連線失敗時都刪除 WORK" {
    check_cleanup ldap/remove-sssd-ldap.sh cleanup
}

@test "install-gpu-exporter.sh:沒有共用連線或關閉連線失敗時都刪除 WORK" {
    check_cleanup monitor/client/install-gpu-exporter.sh cleanup
}

@test "install-node-exporter.sh:沒有共用連線或關閉連線失敗時都刪除 WORK" {
    check_cleanup monitor/client/install-node-exporter.sh cleanup
}

@test "install-syslog.sh:沒有共用連線或關閉連線失敗時都刪除 WORK" {
    check_cleanup syslog/install-syslog.sh cleanup
}

@test "remove-syslog.sh:沒有共用連線或關閉連線失敗時都刪除 WORK" {
    check_cleanup syslog/remove-syslog.sh cleanup
}
