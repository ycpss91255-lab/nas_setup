#!/usr/bin/env bash
set -uo pipefail

usage() {
    cat <<'TXT'
檢查納管主機上有沒有 VPN 或打洞程式。唯讀，不安裝任何東西，結束後不在主機留下檔案。

用法
  bash security/vpn-check.sh [--config 檔案] [--hosts 名稱,...] [--jobs 數量]

選項
  --config 檔案      設定檔，預設 ~/.config/nas_setup/vpn-check.conf
  --hosts 名稱,...   只檢查這幾台，名稱要在主機清單裡，不受 SKIP 影響
  --jobs 數量        同時檢查幾台，預設 10
  -h, --help         顯示說明

結束碼
  0 全部讀完，沒有執行中的 VPN 或打洞程式
  1 有執行中的 VPN 或打洞程式，或有主機沒檢查完
  2 參數或設定錯誤
TXT
}

die() { echo "錯誤：$1" >&2; exit 2; }

read_config() {
    local line key value
    [[ -f $1 && -r $1 ]] || die "讀不到設定檔 $1，請照 security/vpn-check.conf.example 建立"
    while IFS= read -r line || [[ $line ]]; do
        line=${line%$'\r'}
        [[ $line && $line != \#* ]] || continue
        key=${line%%=*} value=${line#*=}
        [[ $line == *=* ]] || die '設定檔每行要寫成 鍵=值'
        case $key in
            HOSTS_FILE)
                [[ $value == /* ]] || value=$(dirname -- "$1")/$value
                sources+=(--hosts-file "$value")
                mh_hosts_file "$value" || exit 2 ;;
            ADMIN_USER) admin=$value ;;
            PASSWORD_FILE) password_file=$value ;;
            SKIP) skip=$value ;;
            ALLOW)
                [[ $value =~ ^[^,]+,[^,]+,[^,]+$ ]] || die 'ALLOW 要寫成 主機,使用者,名稱'
                allow+=("$value") ;;
            *) die "設定檔不認得 $key" ;;
        esac
    done < "$1"
    [[ ! $password_file || $password_file == /* ]] || password_file=$(dirname -- "$1")/$password_file
}

allowed() {
    local rule host user name
    for rule in "${allow[@]}"; do
        IFS=, read -r host user name <<< "$rule"
        [[ $1 == $host && $2 == $user && $3 == $name ]] && return 0
    done
    return 1
}

section() {
    printf '\n## %s\n' "$1"
    shift
    if (( $# )); then printf '%s\n' "$@"; else echo 無; fi
}

read_host() {
    local host=$1 log=$MH_LOG_DIR/$1.log class kind user name detail line ended='' run=0 gaps=0 reason
    if [[ -f $log ]]; then
        while IFS= read -r line; do
            [[ $line == VPN$'\t'* ]] || continue
            IFS=$'\t' read -r _ class kind user name detail <<< "$line"
            line="$host  $kind  $user  $name  $detail"
            case $class in
                END) ended=1 ;;
                GAP) gaps=$((gaps+1)); [[ $user == - ]] || detail="使用者 $user，$detail"; missing+=("$host  $kind  $detail") ;;
                RUN)
                    if allowed "$host" "$user" "$name"; then permitted+=("$line"); else run=$((run+1)); running+=("$line"); fi ;;
                INST)
                    if allowed "$host" "$user" "$name"; then permitted+=("$line"); else installed+=("$line"); fi ;;
                DESK) desktops+=("$line") ;;
                *) gaps=$((gaps+1)); missing+=("$host  結果  看不懂的內容") ;;
            esac
        done < "$log"
    fi
    if [[ ! $ended || ${state[$host]:-} != 成功 ]]; then
        gaps=$((gaps+1))
        reason=$(grep -av $'^VPN\t' "$log" 2>/dev/null | tr -d '\000-\010\013-\037' | grep . | tail -1)
        missing+=("$host  整台  沒檢查完：${state[$host]:-未執行}${reason:+，${reason:0:120}}")
    fi
    if (( run || gaps )); then
        line=$host
        (( run )) && line+="  執行中的 VPN 或打洞程式 $run 項"
        (( gaps )) && line+="  沒讀到 $gaps 項"
        exceptions+=("$line")
    else
        passed=$((passed+1))
    fi
}

main() {
    local config=${XDG_CONFIG_HOME:-${HOME:-}/.config}/nas_setup/vpn-check.conf only='' jobs=10
    local admin='' password_file='' skip='' here rc=0 host summary line
    local passed=0
    local -a allow=() sources=() hosts=() chosen=() command=() running=() installed=() desktops=() permitted=() missing=() exceptions=()
    local -A state=()
    while (( $# )); do
        case $1 in
            -h|--help) usage; return 0 ;;
            --config|--hosts|--jobs)
                (( $# >= 2 )) && [[ $2 ]] || die "$1 缺少內容"
                case $1 in
                    --config) config=$2 ;;
                    --hosts) only=$2 ;;
                    --jobs) jobs=$2 ;;
                esac
                shift 2 ;;
            *) die "不認得 $1" ;;
        esac
    done
    here=$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
    source "$here/../multi-host/multi-host.sh"
    read_config "$config"
    [[ ${MH_HOSTS[*]:-} ]] || die '設定檔沒有 HOSTS_FILE，或主機清單是空的'
    if [[ $only ]]; then
        IFS=, read -ra chosen <<< "$only"
        for host in "${chosen[@]}"; do
            [[ ${MH_TARGET[$host]+x} ]] || die "主機清單沒有 $host"
            [[ " ${hosts[*]} " == *" $host "* ]] || hosts+=("$host")
        done
        chosen=()
    else
        hosts=("${MH_HOSTS[@]}")
    fi
    for host in "${hosts[@]}"; do
        if [[ ! $only && ,$skip, == *,"$host",* ]]; then
            missing+=("$host  整台  設定為跳過，沒有檢查")
            exceptions+=("$host  跳過")
        else
            chosen+=("$host")
        fi
    done
    if (( ${#chosen[@]} )); then
        MH_LOG_DIR=$(mktemp -d) || return 1
        export MH_LOG_DIR
        trap 'rm -rf -- "$MH_LOG_DIR"' EXIT
        command=(bash "$here/../multi-host/multi-host.sh" run "${sources[@]}" --only "$(IFS=,; echo "${chosen[*]}")" --jobs "$jobs" --sudo --yes --with "$here/vpn-ports.conf")
        [[ $admin ]] && command+=(--user "$admin")
        [[ $password_file ]] && command+=(--password-file "$password_file")
        summary=$("${command[@]}" "$here/vpn-scan.sh") || rc=$?
        (( rc != 2 && rc < 128 )) || return "$rc"
        while read -r host _ _ line; do
            line=${line%% /*}
            [[ ${MH_TARGET[$host]+x} ]] && state[$host]=$line
        done <<< "$summary"
    fi
    for host in "${chosen[@]}"; do read_host "$host"; done
    section '執行中的 VPN 或打洞程式' "${running[@]}"
    section '只有安裝或設定檔' "${installed[@]}"
    section '遠端桌面（不算例外）' "${desktops[@]}"
    section '已允許' "${permitted[@]}"
    section '沒讀到的項目' "${missing[@]}"
    section '例外主機' "${exceptions[@]}"
    printf '\n總共 %d 台，通過 %d 台，例外 %d 台\n' "${#hosts[@]}" "$passed" "${#exceptions[@]}"
    (( ${#exceptions[@]} == 0 ))
}

main "$@"
