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
    local port dev current type key value
    networksetup -listallhardwareports | while IFS=: read -r key value; do
        value="${value# }"
        case "$key" in
            "Hardware Port") port="$value" ;;
            Device) dev="$value" ;;
            "Ethernet Address")
                current="$(ifconfig "$dev" | awk '$1=="ether" {print $2}')" || current=""
                type=Wired
                case "$port" in Wi-Fi*|AirPort*) type=Wi-Fi ;; esac
                row "$port ($dev)" "$type" "${current:-$value}" "$value"
                ;;
        esac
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
