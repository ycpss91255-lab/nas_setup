#!/usr/bin/env bash
set -euo pipefail
args=()
G=""
N=""
NOTTY=""
while [ $# -gt 0 ]; do
    case "$1" in
        -G) G=1; shift ;;
        -n) N=1; shift ;;
        -T) NOTTY=1; shift ;;
        -o) shift 2 ;;
        --) shift; args+=("$@"); break ;;
        -*) shift ;;
        *) args+=("$1"); shift ;;
    esac
done
if [ -z "$N" ] && [ ! -t 0 ]; then
    cat >> "$FAKE_DIR/ssh-stdin"
fi
target="${args[0]}"
if [ -n "$G" ]; then
    echo "$target" >> "$FAKE_DIR/ssh-G-called"
    h="$(awk -v t="$target" '$1==t{print $2}' "$FAKE_DIR/sshmap")"
    echo "hostname ${h:-$target}"
    echo "user someone"
    yes "sendenv LANG LC_ALL LC_CTYPE LC_MESSAGES" | head -n 5000 || true
    exit 0
fi
cmd="${args[*]:1}"
echo "$cmd" >> "$FAKE_DIR/ssh-nas-called"
if [ -n "${FAKE_REQUEST_TTY:-}" ] && [ -z "$NOTTY" ]; then
    echo "Console Management - Main menu"
    exit 1
fi
[ -z "${FAKE_SLEEP:-}" ] || sleep "$FAKE_SLEEP"
case "$cmd" in
    "cat "*) f="${cmd#cat }"; { cat "$FAKE_DIR$f" 2>&1 1>&3 | sed "s#$FAKE_DIR##" >&2; } 3>&1 ;;
    *) exit 99 ;;
esac
