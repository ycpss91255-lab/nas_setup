#!/usr/bin/env bash

UI_LANG=en
t() { if [ "$UI_LANG" = zh ]; then printf '%s' "$2"; else printf '%s' "$1"; fi; }
say() { t "$1" "$2"; echo; }

detect_lang() {
    local lang="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
    case "$lang" in
        ''|C|C.*|POSIX) ;;
        *) [ -z "${LANGUAGE:-}" ] || lang="${LANGUAGE%%:*}" ;;
    esac
    case "$lang" in [zZ][hH]*) UI_LANG=zh ;; esac
}

usage() {
    if [ "$UI_LANG" = zh ]; then
        cat <<'TXT'
用法:bash multi-host/disk-usage.sh (--hosts 主機,... | --hosts-file 檔案) [選項]

列出每台主機上各使用者用掉的本機磁碟空間。唯讀，不刪不改任何檔案。

  --hosts 主機,...        要查的主機，可重複
  --hosts-file 檔案       主機清單檔，可重複
  --only 名稱,...         只查清單裡的這幾台
  --user 帳號             SSH 登入帳號(要有 sudo 權限)
  --password-file 檔案    sudo 密碼檔(權限 600 或 400)，省略時當場詢問
  --jobs 數量             同時查幾台，預設 5
  --lang zh|en            顯示語言，預設跟系統語言相同，中文以外用英文
TXT
    else
        cat <<'TXT'
Usage: bash multi-host/disk-usage.sh (--hosts host,... | --hosts-file file) [options]

Show how much local disk space each user takes on every host. Read only: nothing is deleted or changed.

  --hosts host,...        hosts to check, repeatable
  --hosts-file file       file with a list of hosts, repeatable
  --only name,...         only these hosts from the list
  --user name             SSH login account (needs sudo)
  --password-file file    sudo password file (mode 600 or 400); asked for when omitted
  --jobs n                hosts checked at the same time, default 5
  --lang zh|en            output language, default: system language, English unless it is Chinese
TXT
    fi
}

scan() {
    local cat="$1" uid="$2" path="$3"
    shift 3
    find "$path" -ignore_readdir_race -xdev "$@" -printf "$cat $uid %y %n %D:%i %b\n" 2>/dev/null || echo E
}

literal() { sed 's/[][\\*?]/\\&/g' <<< "$1"; }

on_local_disk() {
    local type
    type="$(findmnt -n -o FSTYPE -T "$1")" || return 2
    case $type in nfs*|cifs|smb*|fuse*|autofs|tmpfs|9p|ceph) return 1 ;; esac
}

inner_binds() {
    local path
    inner=()
    for path in "${mounts[@]}"; do
        [[ "${origin[$path]}" != / && "$path" == "$1"/* ]] || continue
        inner+=(-path "$(literal "$path")" -prune -o)
    done
}

walk() {
    local rootless=/var/lib/rootless-docker dir uid root path list dev fsroot type target rc
    local -a homes=() skip=() excluded=() mounts=() roots=(/) prune=() sources=() inner=() owned=()
    local -A device=() origin=() done_device=()
    list="$(findmnt -rn -o MAJ:MIN,FSROOT,FSTYPE,TARGET)" || { echo F; return; }
    while read -r dev fsroot type target; do
        target="$(printf '%b' "$target")"
        [ -n "$target" ] || continue
        device[$target]=$dev
        origin[$target]="$(printf '%b' "$fsroot")"
        mounts+=("$target")
        case $type in
            ext2|ext3|ext4|xfs|btrfs|zfs|f2fs) [ "$fsroot" != / ] || roots+=("$target") ;;
        esac
    done <<< "$list"
    for dir in /home/*; do
        [ -d "$dir" ] && [ ! -L "$dir" ] || continue
        rc=0
        on_local_disk "$dir" || rc=$?
        [ "$rc" -ne 2 ] || echo F
        if [ "$rc" -ne 0 ]; then excluded+=("$dir"); continue; fi
        uid="$(stat -c %u -- "$dir")" || continue
        [ "$uid" -ge 1000 ] && [ "$uid" -ne 65534 ] || continue
        homes+=("$dir")
        inner_binds "$dir"
        scan h "$uid" "$dir" "${inner[@]}"
    done
    for dir in "$rootless"/[0-9]*; do
        [ -d "$dir" ] && [[ "${dir##*/}" =~ ^[0-9]+$ ]] || continue
        rc=0
        on_local_disk "$dir" || rc=$?
        [ "$rc" -ne 2 ] || echo F
        [ "$rc" -eq 0 ] || continue
        owned+=("$dir")
        inner_binds "$dir"
        scan r "${dir##*/}" "$dir" "${inner[@]}"
    done
    excluded+=("$rootless" /var/lib/docker /var/lib/containerd /var/lib/rancher /var/lib/kubelet)
    skip=("${homes[@]}" "${excluded[@]}")
    for path in "${mounts[@]}"; do
        [ "${origin[$path]}" != / ] || continue
        for dir in "${skip[@]}" "${owned[@]}"; do
            [[ "$dir" != "$path" && "$dir" != "$path"/* ]] || { sources+=("$path"); break; }
        done
    done
    for root in "${roots[@]}"; do
        for path in "${excluded[@]}"; do
            [[ "$root" != "$path" && "$root" != "$path"/* ]] || continue 2
        done
        dev="${device[$root]:-$root}"
        [ -z "${done_device[$dev]:-}" ] || continue
        done_device[$dev]=1
        prune=()
        for path in "${skip[@]}"; do prune+=(-path "$(literal "$path")" -prune -o); done
        for path in "${mounts[@]}"; do
            [ "$path" != "$root" ] && [ "${device[$path]}" = "${device[$root]:-}" ] || continue
            for dir in "${skip[@]}"; do
                [[ "$path" != "$dir"/* ]] || continue 2
            done
            prune+=(-path "$(literal "$path")" -prune -o)
        done
        for path in "${sources[@]}"; do
            [ "${device[$path]}" = "${device[$root]:-}" ] || continue
            prune+=(-path "$(literal "${root%/}${origin[$path]}")" -prune -o)
        done
        scan o %U "$root" "${prune[@]}"
    done
}

owner_of() {
    local uid="$1" name start count
    if [ "$uid" -ge 1000 ] && { [ "$uid" -lt 61184 ] || [ "$uid" -gt 65534 ]; }; then
        name="$(getent passwd "$uid" | cut -d: -f1)"
        if [ -n "$name" ]; then echo "$name"; return; fi
    fi
    while IFS=: read -r name start count; do
        if [[ "$start" =~ ^[0-9]+$ && "$count" =~ ^[0-9]+$ ]] && [ "$uid" -ge "$start" ] && [ "$uid" -lt $((start + count)) ]; then
            if [[ "$name" =~ ^[0-9]+$ ]]; then owner_of "$name"; else echo "$name"; fi
            return
        fi
    done < <(cat /etc/subuid 2>/dev/null)
    if [ "$uid" -ge 1000 ] && { [ "$uid" -lt 61184 ] || [ "$uid" -gt 65534 ]; }; then echo "$uid"; fi
}

collect() {
    [ "$EUID" -eq 0 ] || { say "Root is required" "需要 root" >&2; return 1; }
    renice -n 19 -p $$ > /dev/null 2>&1
    ionice -c3 -p $$ > /dev/null 2>&1
    local cat uid bytes name bad=0 complete=0
    local -A home=() rootless=() other=() seen=()
    while read -r cat uid bytes; do
        if [ "$cat" = E ]; then bad=1; continue; fi
        if [ "$cat" = OK ]; then complete=1; continue; fi
        name="$(owner_of "$uid")"
        [ -n "$name" ] || continue
        seen[$name]=1
        case $cat in
            h) home[$name]=$((${home[$name]:-0} + bytes)) ;;
            r) rootless[$name]=$((${rootless[$name]:-0} + bytes)) ;;
            o) other[$name]=$((${other[$name]:-0} + bytes)) ;;
        esac
    done < <(walk | awk '
        $1 == "E" { bad = 1; next }
        $1 == "F" { failed = 1; next }
        $3 != "d" && $4 > 1 { if ($5 in linked) { if (--linked[$5] == 0) delete linked[$5]; next } linked[$5] = $4 - 1 }
        { sum[$1 " " $2] += $6 * 512 }
        END { for (k in sum) printf "%s %.0f\n", k, sum[k]; if (bad) print "E"; if (!failed) print "OK" }')
    [ "$complete" = 1 ] || { say "Collection failed" "收集失敗" >&2; return 1; }
    for name in "${!seen[@]}"; do
        printf 'DU\t%s\t%s\t%s\t%s\n' "$name" "${home[$name]:-0}" "${rootless[$name]:-0}" "${other[$name]:-0}"
    done
    printf 'DU-END\t%s\n' "$bad"
}

size() { numfmt --to=iec-i --suffix=B --round=nearest "$1"; }

width() {
    local LC_ALL=C.UTF-8 ascii
    ascii="${1//[![:ascii:]]/}"
    echo $((${#1} * 2 - ${#ascii}))
}

align() {
    local -a lines=() cells widths=()
    local line i w
    mapfile -t lines
    for line in "${lines[@]}"; do
        IFS=$'\t' read -r -a cells <<< "$line"
        for i in "${!cells[@]}"; do
            w="$(width "${cells[i]}")"
            [ "$w" -le "${widths[i]:-0}" ] || widths[i]=$w
        done
    done
    for line in "${lines[@]}"; do
        IFS=$'\t' read -r -a cells <<< "$line"
        for i in "${!cells[@]}"; do
            printf '%s' "${cells[i]}"
            [ "$i" -eq $((${#cells[@]} - 1)) ] || printf '%*s' $((widths[i] - $(width "${cells[i]}") + 2)) ''
        done
        echo
    done
}

report() {
    local host user h r o total bad failed='' partial=''
    local -A sum=()
    local rows
    rows="$(t $'Host\tUser\tHome\tRootless Docker\tOther\tTotal' $'主機\t使用者\t家目錄\trootless Docker\t其他\t合計')"
    for host in "${MH_ORDER[@]}"; do
        bad="$(awk -F '\t' '$1 == "DU-END" { print $2 }' "$MH_LOG_DIR/$host.log" 2>/dev/null)"
        if [ "${MH_STATE[$host]}" != ok ] || [ -z "$bad" ]; then failed+=" $host(${MH_STATE[$host]})"; continue; fi
        [ "$bad" = 0 ] || partial+=" $host"
        while IFS=$'\t' read -r total user h r o; do
            sum[$user]=$((${sum[$user]:-0} + total))
            rows+=$'\n'"$host"$'\t'"$user"$'\t'"$(size "$h")"$'\t'"$(size "$r")"$'\t'"$(size "$o")"$'\t'"$(size "$total")"
        done < <(awk -F '\t' -v OFS='\t' '$1 == "DU" && $3 + $4 + $5 > 0 { printf "%.0f\t%s\t%s\t%s\t%s\n", $3 + $4 + $5, $2, $3, $4, $5 }' "$MH_LOG_DIR/$host.log" | sort -t $'\t' -k1,1nr -k2,2)
    done
    align <<< "$rows"
    if [ ${#sum[@]} -gt 0 ]; then
        echo
        {
            t $'User\tTotal on all hosts' $'使用者\t全部主機合計'
            echo
            for user in "${!sum[@]}"; do printf '%s\t%s\n' "${sum[$user]}" "$user"; done | sort -t $'\t' -k1,1nr -k2,2 |
                while IFS=$'\t' read -r total user; do printf '%s\t%s\n' "$user" "$(size "$total")"; done
        } | align
    fi
    echo
    say "Local disks only: home folders on the NAS and system-owned data (system Docker, k3s) are not counted." \
        "只算本機磁碟:NAS 上的家目錄和系統的資料(系統 Docker、k3s)沒有算在內。"
    if [ -n "$partial" ]; then
        say "Some files could not be read, numbers may be too low:$partial" "有檔案讀不到，數字可能偏低:$partial" >&2
    fi
    if [ -n "$failed" ]; then
        say "Not collected:$failed (logs: $MH_LOG_DIR)" "沒有查到:$failed(紀錄:$MH_LOG_DIR)" >&2
        return 1
    fi
}

main() {
    local -a args=()
    local self root rc=0 original
    set +ax
    detect_lang
    while [ $# -gt 0 ]; do
        case $1 in
            --lang)
                case ${2-} in
                    en|zh) UI_LANG=$2 ;;
                    *) say "--lang takes en or zh" "--lang 要接 en 或 zh" >&2; return 2 ;;
                esac
                shift 2 ;;
            -h|--help) usage; return 0 ;;
            --hosts|--hosts-file|--only|--user|--password-file|--jobs)
                [ $# -ge 2 ] || { usage >&2; return 2; }
                args+=("$1" "$2"); shift 2 ;;
            *) usage >&2; return 2 ;;
        esac
    done
    [[ " ${args[*]} " == *" --hosts"* ]] || { usage >&2; return 2; }
    self="$(readlink -f "${BASH_SOURCE[0]}")"
    root="$(dirname "$self")"
    source "$root/multi-host.sh" || return 1
    original="$(declare -f mh_ask_password)"
    eval "du_${original}"
    mh_ask_password() { du_mh_ask_password "$1" "$(t 'sudo password: ' 'sudo 密碼：')"; }
    MH_LOG_DIR="$(mktemp -d)" || return 1
    MH_ORDER=()
    mh_cli run --sudo --yes --root "$root" "${args[@]}" "$self" --collect > "$MH_LOG_DIR/run.txt" 2>&1 || rc=$?
    if [ ${#MH_ORDER[@]} -eq 0 ]; then
        cat "$MH_LOG_DIR/run.txt" >&2
        rm -rf "$MH_LOG_DIR"
        return "${rc:-1}"
    fi
    if report; then rm -rf "$MH_LOG_DIR"; else return 1; fi
}

if [ "${1-}" = --collect ]; then
    collect
else
    main "$@"
fi
