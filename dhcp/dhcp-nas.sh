#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'HELP'
用法: bash dhcp-nas.sh <command> --nas <SSH_TARGET> [--site <DIR>] [--dir <DIR>] [--force]

指令:
  stage   複製檔案、建置映像檔並測試，不建立服務容器
  start   啟動服務，顯示最近 20 行紀錄
  stop    停止並移除服務容器
  reload  更新私人設定，測試後重新載入或重啟
  check   唯讀檢查，顯示 OK/WARN，結束狀態為 0

選項:
  --nas   必填，user@host 或 SSH config 名稱
  --site  stage、reload 必填，內含 site.conf 和 hosts 的本機目錄
  --dir   NAS 目錄，預設 /share/Container/dhcp，必須是絕對路徑
  --force 允許 start 在 NAS eth0 使用 DHCP 時繼續
  -h, --help 顯示說明
HELP
}

fail() { printf '%s\n' "$*" >&2; exit 1; }
quote() { printf "'%s'" "${1//\'/\'\\\'\'}"; }

command_name=${1:-}
case "$command_name" in
    -h|--help|'') usage; exit 0 ;;
    stage|start|stop|reload|check) shift ;;
    *) fail "未知指令: $command_name" ;;
esac
NAS=
site=
dir=/share/Container/dhcp
force=false
while (($#)); do
    case "$1" in
        --nas|--site|--dir)
            (($# >= 2)) || fail "$1 缺少值"
            [[ -n $2 ]] || fail "$1 不可空白"
            case "$1" in
                --nas) NAS=$2 ;;
                --site) site=$2 ;;
                --dir) dir=$2 ;;
            esac
            shift 2 ;;
        --force) force=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) fail "未知選項: $1" ;;
    esac
done
[[ -n $NAS && $NAS != -* ]] || fail '請提供 --nas <SSH_TARGET>'
[[ $dir == /* ]] || fail '--dir 必須是絕對路徑'
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
qdir=$(quote "$dir")
remote_init=$(cat <<'REMOTE'
set -eu
docker="$(getcfg container-station Install_Path -f /etc/config/qpkg.conf)/bin/docker"
config_test() {
    "$docker" run --rm --network none \
        -v "$dir/dnsmasq.conf:/etc/dnsmasq.conf:ro" \
        -v "$dir/site:/etc/dnsmasq-site:ro" \
        lab-dhcp:2.91-r1 --test
}
running() {
    [ "$("$docker" inspect -f '{{.State.Running}}' lab-dhcp 2>/dev/null)" = true ]
}
REMOTE
)
ssh_command() {
    local ssh_args=("$NAS" "$1")
    ssh "${ssh_args[@]}"
}
remote() {
    local remote_command="dir=$qdir
$remote_init
$1"
    ssh_command "$remote_command"
}
copy_site() {
    tar -cf - -C "$site" site.conf hosts | ssh_command "tar -xf - -C $qdir/site"
}
if [[ $command_name == stage || $command_name == reload ]]; then
    [[ -n $site ]] || fail '此指令需要 --site <DIR>'
    [[ -f $site/site.conf && -f $site/hosts ]] || fail '--site 必須包含 site.conf 和 hosts'
fi
case "$command_name" in
    stage)
        ssh_command "mkdir -p $qdir/site $qdir/leases"
        tar -cf - -C "$script_dir" Dockerfile compose.yaml dnsmasq.conf |
            ssh_command "tar -xf - -C $qdir"
        copy_site
        remote "$(cat <<'REMOTE'
"$docker" compose -f "$dir/compose.yaml" build
config_test
REMOTE
)"
        printf '未建立或啟動服務容器。啟動方式:\nbash %q start --nas %q --dir %q\n' "${BASH_SOURCE[0]}" "$NAS" "$dir"
        ;;
    start)
        remote "force=$force
$(cat <<'REMOTE'
value=$(getcfg eth0 "Use DHCP" -f /etc/config/uLinux.conf)
if [ "$(printf "%s" "$value" | tr "[:lower:]" "[:upper:]")" = TRUE ] && [ "$force" != true ]; then
    printf "%s\n" "拒絕啟動: NAS eth0 仍使用 DHCP，請先設定固定 IP；必要時使用 --force。" >&2
    exit 1
fi
"$docker" compose -f "$dir/compose.yaml" up -d --no-build
"$docker" logs --tail 20 lab-dhcp
REMOTE
)"
        ;;
    stop)
        remote "$(cat <<'REMOTE'
"$docker" compose -f "$dir/compose.yaml" down
REMOTE
)"
        ;;
    reload)
        changed=true
        if ssh_command "cmp - $qdir/site/site.conf" < "$site/site.conf"; then
            changed=false
        fi
        copy_site
        remote "changed=$changed
$(cat <<'REMOTE'
config_test
if running; then
    if [ "$changed" = true ]; then
        "$docker" restart lab-dhcp
    else
        "$docker" kill -s HUP lab-dhcp
    fi
else
    printf "%s\n" "容器未執行，只更新設定。"
fi
REMOTE
)"
        ;;
    check)
        if ! remote "$(cat <<'REMOTE'
for spec in "eth0:Use DHCP" "DHCP Server:Enable"; do
    section=${spec%%:*}
    key=${spec#*:}
    if value=$(getcfg "$section" "$key" -f /etc/config/uLinux.conf) && [ -n "$value" ]; then
        case "$(printf "%s" "$value" | tr "[:lower:]" "[:upper:]")" in
            TRUE) printf "WARN [%s] %s = %s\n" "$section" "$key" "$value" ;;
            FALSE) printf "OK [%s] %s = %s\n" "$section" "$key" "$value" ;;
            *) printf "WARN [%s] %s = %s (無法判定)\n" "$section" "$key" "$value" ;;
        esac
    else
        printf "WARN 無法讀取 [%s] %s\n" "$section" "$key"
    fi
done
printf "%s\n" "OK 檢查原則: NAS 使用固定 IP，QNAP 內建 DHCP Server 必須關閉。"
if listeners=$(netstat -lunp 2>&1); then
    matches=$(printf "%s\n" "$listeners" | awk '/:67 /')
    if [ -n "$matches" ]; then
        printf "WARN UDP :67 監聽者(請確認介面):\n%s\n" "$matches"
    else
        printf "%s\n" "OK 未發現 UDP :67 監聽者"
    fi
else
    printf "WARN netstat 失敗: %s\n" "$listeners"
fi
if processes=$(ps w 2>&1); then
    printf "%s\n" "OK DHCP 程序清單(請核對):"
    printf "%s\n" "$processes" | awk '/dhcpd|dnsmasq/ && !/ssh|sh -c|awk/ {print}'
else
    printf "WARN ps 失敗: %s\n" "$processes"
fi
printf "%s\n" "OK Container Station 在 docker0/lxcbr0/lxdbr0 的 dhcpd 屬預期程序。"
if "$docker" image inspect lab-dhcp:2.91-r1 >/dev/null 2>&1; then
    printf "%s\n" "OK 映像檔 lab-dhcp:2.91-r1 存在"
else
    printf "%s\n" "WARN 映像檔 lab-dhcp:2.91-r1 不存在或無法存取"
fi
if state=$("$docker" inspect -f '{{.State.Status}}' lab-dhcp 2>/dev/null); then
    case "$state" in
        running) printf "OK 容器狀態: %s\n" "$state" ;;
        *) printf "WARN 容器狀態: %s\n" "$state" ;;
    esac
else
    printf "%s\n" "WARN 容器狀態: not created (或無法存取 Docker)"
fi
if [ ! -f "$dir/dnsmasq.conf" ] || [ ! -f "$dir/site/site.conf" ] || [ ! -f "$dir/site/hosts" ]; then
    printf "WARN %s 還沒有設定檔(尚未 stage),略過設定測試\n" "$dir"
elif ! "$docker" image inspect lab-dhcp:2.91-r1 >/dev/null 2>&1; then
    printf "%s\n" "WARN 沒有映像檔，略過設定測試"
elif config_test; then
    printf "%s\n" "OK 設定測試通過"
else
    printf "%s\n" "WARN 設定測試失敗"
fi
if running; then
    if [ -r "$dir/leases/dnsmasq.leases" ]; then
        count=$(wc -l < "$dir/leases/dnsmasq.leases")
        printf "OK 租約檔行數: %s\n" "$count"
    else
        printf "%s\n" "WARN 租約檔不存在或不可讀取"
    fi
fi
REMOTE
)"; then
            printf '%s\n' 'WARN NAS 檢查無法完成' >&2
        fi
        exit 0
        ;;
esac
