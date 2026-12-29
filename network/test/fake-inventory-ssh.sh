#!/usr/bin/env bash
set -euo pipefail
args=()
G=""
while [ $# -gt 0 ]; do
    case "$1" in
        -G) G=1; shift ;;
        -o) shift 2 ;;
        --) shift; args+=("$@"); break ;;
        -*) shift ;;
        *) args+=("$1"); shift ;;
    esac
done
target="${args[0]}"
if [ -n "$G" ]; then
    echo "$target" >> "$FAKE_DIR/ssh-G-called"
    h="$(awk -v t="$target" '$1==t{print $2}' "$FAKE_DIR/sshmap")"
    echo "hostname ${h:-$target}"
    echo "user someone"
    exit 0
fi
cmd="${args[*]:1}"
echo "$cmd" >> "$FAKE_DIR/ssh-nas-called"
case "$cmd" in
    "cat "*) f="${cmd#cat }"; cat "$FAKE_DIR$f" ;;
    *) exit 99 ;;
esac
