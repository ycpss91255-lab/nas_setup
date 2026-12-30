#!/usr/bin/env bash
set -euo pipefail
UI_LANG=en
t() { if [ "$UI_LANG" = zh ]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }
say() { t "$1" "$2"; echo; }
scan_lang() {
    while [ "$#" -gt 0 ]; do
        if [ "$1" = --lang ]; then
            case "${2-}" in
                en|zh) UI_LANG="$2" ;;
                *) t "Error: --lang requires en or zh" "錯誤:--lang 要接 en 或 zh" >&2; echo >&2; exit 2 ;;
            esac
        fi
        shift
    done
}
scan_lang "$@"

adapters() {
    local sys="${LAB_WIFI_SYSFS:-/sys/class/net}" dev current permanent type
    ip -o link | awk '{
        dev=$2; sub(/[@:].*/, "", dev)
        mac=perm=""
        for (i=3; i<NF; i++) {
            if ($i=="link/ether") mac=$(i+1)
            if ($i=="permaddr") perm=$(i+1)
        }
        if (mac) print dev, mac, perm
    }' | while read -r dev current permanent; do
        [ "$dev" != lo ] && [ -e "$sys/$dev/device" ] || continue
        type=Wired
        if [ -d "$sys/$dev/wireless" ]; then type=Wi-Fi; fi
        if [ -z "$permanent" ]; then
            permanent="$current"
            if [ "$(cat "$sys/$dev/addr_assign_type" 2>/dev/null || echo 0)" != 0 ]; then permanent=unknown; fi
        fi
        row "$dev" "$type" "$current" "$permanent"
    done
}

row() {
    printf '%s (%s) MAC: %s' "$1" "$2" "$3"
    if [ "$3" != "$4" ]; then printf '  Permanent MAC: %s' "$4"; fi
    if [ "$2" = Wi-Fi ]; then printf '  <== Wi-Fi'; fi
    printf '\n'
}

name="$(hostname)"
report="$(printf 'Hostname: %s\n' "$name"; adapters)"
here="$(cd "$(dirname "$0")" && pwd)"
umask 077
for dir in "$here" "$HOME/Desktop" "$HOME"; do
    path="$dir/mac-$name.txt"
    [ -d "$dir" ] && [ ! -L "$path" ] || continue
    if printf '%s\n' "$report" 2>/dev/null > "$path"; then
        if [ "$UI_LANG" = zh ]; then
            sed '1s/^Hostname: /主機名稱：/;s/ (Wi-Fi) MAC: / （無線網卡）MAC 位址：/;s/ (Wired) MAC: / （有線）MAC 位址：/;s/  Permanent MAC: unknown/  永久 MAC 位址：未知/;s/  Permanent MAC: /  永久 MAC 位址：/;s/  <== Wi-Fi$/  <== 無線網卡/' <<< "$report"
        else
            printf '%s\n' "$report"
        fi
        printf '%s\n' "$path"
        say "Give this file to the lab administrator" "把這個檔案交給管理者"
        exit 0
    fi
done
say "Cannot save the file" "無法儲存檔案" >&2
exit 1
