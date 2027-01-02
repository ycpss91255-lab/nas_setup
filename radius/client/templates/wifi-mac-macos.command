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
detect_lang() {
    local lang
    lang="$(defaults read -g AppleLanguages 2>/dev/null | awk 'NR==2 {gsub(/[",[:space:]]/, ""); print}')" || lang=""
    if [ -z "$lang" ]; then
        lang="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
        case "$lang" in
            ''|C|C.*|POSIX) ;;
            *) [ -z "${LANGUAGE:-}" ] || lang="${LANGUAGE%%:*}" ;;
        esac
    fi
    case "$lang" in [zZ][hH]*) UI_LANG=zh ;; esac
}
detect_lang
scan_lang "$@"

SEP=$'\037'

built_in() {
    [ "$(ioreg -r -k "BSD Name" -d 1 -l 2>/dev/null | awk -v dev="\"$1\"" '
        /\+-o / { name = built = "" }
        /"BSD Name" = / { name = $NF }
        /"IOBuiltin" = / { built = $NF }
        name == dev && built != "" && !found { print built; found = 1 }
    ')" = Yes ]
} </dev/null

adapters() {
    local port dev key value current type
    networksetup -listallhardwareports | while IFS=: read -r key value; do
        value="${value# }"
        case "$key" in
            "Hardware Port") port="$value" ;;
            Device) dev="$value" ;;
            "Ethernet Address")
                current="$(ifconfig "$dev" 2>/dev/null </dev/null | awk '$1=="ether" {print $2}')" || current=""
                [[ "$value" =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ ]] || value=unknown
                type=Wired
                case "$port" in
                    Wi-Fi*|AirPort*)
                        built_in "$dev" || continue
                        type=Wi-Fi
                        ;;
                esac
                printf '%s\n' "$port ($dev)$SEP$type$SEP${current:-$value}$SEP$value"
                ;;
        esac
    done
}

pick() {
    awk -F"$SEP" -v OFS="$SEP" '$2 == "Wi-Fi" {n++; name = $1; mac = $4} END {if (n == 1) print name, mac}' <<< "$data"
}

render() {
    local marker="$1" name type current permanent
    t "Hostname: " "主機名稱："
    printf '%s\n' "$host"
    while IFS="$SEP" read -r name type current permanent; do
        [ -n "$name" ] || continue
        if [ "$type" = Wi-Fi ]; then
            t "$name (Wi-Fi) MAC: $current" "$name （無線網卡）MAC 位址：$current"
        else
            t "$name (Wired) MAC: $current" "$name （有線）MAC 位址：$current"
        fi
        if [ "$permanent" = unknown ]; then
            t "  Permanent MAC: unknown" "  永久 MAC 位址：未知"
        elif [ "$current" != "$permanent" ]; then
            t "  Permanent MAC: $permanent" "  永久 MAC 位址：$permanent"
        fi
        if [ "$type" = Wi-Fi ]; then printf '%s' "$marker"; fi
        printf '\n'
    done <<< "$data"
}

advice() {
    if [ "$address" = unknown ]; then
        say "Permanent address not found. Do not register the address above. Turn off random hardware addresses for this adapter, then run this script again." "查不到永久位址，不要登記上面的位址。請先關掉這張網卡的隨機硬體位址，再重跑這個腳本"
    else
        say "Register this address: $address" "請登記這個位址：$address"
    fi
}

host="$(hostname)"
data="$(adapters)"
IFS="$SEP" read -r picked address <<< "$(pick)"
if [ -z "$picked" ]; then
    say "Contact the lab administrator." "請聯絡管理員。"
    exit 1
fi
report="$(UI_LANG=en; render '  <== Wi-Fi'; advice)"
here="$(cd "$(dirname "$0")" && pwd)"
umask 077
for dir in "$here" "$HOME/Desktop" "$HOME"; do
    path="$dir/mac-$host.txt"
    [ -d "$dir" ] && [ ! -L "$path" ] || continue
    if printf '%s\n' "$report" 2>/dev/null > "$path"; then
        render ''
        printf '%s\n' "$path"
        say "Give this file to the lab administrator" "把這個檔案交給管理員"
        advice
        exit 0
    fi
done
say "Cannot save the file" "無法儲存檔案" >&2
exit 1
