#!/bin/bash
set -u

host="${1:-}"
port="${2:-514}"
window="${3:-600}"
tz="${4:-+00:00}"
status="${5:-}"
body="${6:-}"
state="${ZABBIX_SYSLOG_STATE:-/tmp/zabbix-syslog}"

case "$(printf %s "$host" | tr '[:upper:]' '[:lower:]')" in
    "" | 127.* | localhost | localhost.* | ::1 | 0:0:0:0:0:0:0:1 | 0.0.0.0 | :: | ::ffff:127.*)
        echo "syslog host must be the NAS LAN address, not '$host'" >&2; exit 1 ;;
esac
[[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || { echo "bad syslog port '$port'" >&2; exit 1; }
[[ "$window" =~ ^[0-9]+$ ]] || { echo "bad rate limit '$window'" >&2; exit 1; }
[[ "$tz" =~ ^([+-])([0-9]{2}):([0-9]{2})$ ]] || { echo "bad time zone offset '$tz'" >&2; exit 1; }
offset=$(( (10#${BASH_REMATCH[2]} * 3600 + 10#${BASH_REMATCH[3]} * 60) * (${BASH_REMATCH[1]}1) ))

field() { printf '%s\n' "$body" | sed -n "s/^$1=//p" | head -n 1 | tr -d '\r"' ; }
zhost="$(field host)"
trigger="$(field trigger)"
event="$(field event)"
triggerid="$(field trigger_id)"
[[ "$event" =~ ^[0-9]+$ ]] && [[ "$triggerid" =~ ^[0-9]+$ ]] || { echo "message has no event / trigger_id" >&2; exit 1; }

mkdir -p "$state"
now="$(date +%s)"
case "$status" in
    PROBLEM)
        last="$(cat "$state/trigger-$triggerid" 2>/dev/null || echo 0)"
        if [ $((now - last)) -lt "$window" ]; then
            echo "suppressed event $event: trigger $triggerid already sent $((now - last))s ago" >&2
            exit 0
        fi ;;
    RECOVERY)
        if [ ! -e "$state/event-$event" ]; then
            echo "suppressed recovery of event $event: its problem was not sent" >&2
            exit 0
        fi ;;
    *) echo "unknown status '$status'" >&2; exit 1 ;;
esac

if [ "$status" = PROBLEM ]; then
    stamp="$(field since)"
else
    stamp="$(field recovered)"
fi
[[ "$stamp" =~ ^[0-9]+$ ]] || stamp="$now"
time="$(date -u -d "@$((10#$stamp + offset))" '+%H:%M')"

case "$trigger" in
    "Host down:"*)
        problem="主機下線:$zhost,$time 確認下線，已連續 3 次(每 30 分鐘一次)沒有回應"
        recovery="主機恢復:$zhost,$time 恢復回應" ;;
    "Lab uplink down"*)
        problem="實驗室對外線路中斷:$zhost,$time 起連不到外網"
        recovery="實驗室對外線路恢復:$zhost,$time 恢復" ;;
    "Lab DNS: no answer over UDP" | "Lab DNS: no answer over TCP")
        query=一般查詢
        [[ "$trigger" == *TCP ]] && query=備援查詢
        problem="實驗室 DNS 沒有回應($query),$time 起"
        recovery="實驗室 DNS 恢復回應($query),$time" ;;
    "Lab DNS: wrong answer")
        problem="實驗室 DNS 回答錯誤,$time 起"
        recovery="實驗室 DNS 回答恢復正常,$time" ;;
    "Lab DNS: checker agent unavailable")
        problem="DNS 檢查程式離線,$time 起無法檢查 DNS"
        recovery="DNS 檢查程式恢復,$time" ;;
    "NAS: no ICMP reply")
        problem="NAS 沒有回應連線測試,$time 起"
        recovery="NAS 恢復回應連線測試,$time" ;;
    *)
        if [[ "$trigger" =~ ^NAS:\ TCP\ ([0-9]+)\ not\ answering$ ]]; then
            problem="NAS 的 ${BASH_REMATCH[1]} 埠沒有回應,$time 起"
            recovery="NAS 的 ${BASH_REMATCH[1]} 埠恢復回應,$time"
        elif [[ "$trigger" =~ ^Lab\ certificates:\ (.+:[0-9]+)\ has\ no\ data$ ]]; then
            problem="憑證檢查沒有資料:${BASH_REMATCH[1]},$time 起拿不到憑證資訊"
            recovery="憑證檢查恢復:${BASH_REMATCH[1]},$time 恢復取得資料"
        elif [[ "$trigger" =~ ^Lab\ certificates:\ (.+:[0-9]+)\ expires\ in\ less\ than\ ([0-9]+)\ days$ ]]; then
            problem="憑證快到期:${BASH_REMATCH[1]} 的憑證剩不到 ${BASH_REMATCH[2]} 天,$time 發現"
            recovery="憑證到期提醒解除:${BASH_REMATCH[1]} 的憑證已更新,$time"
        elif [[ "$trigger" =~ ^Lab\ certificates:\ (.+:[0-9]+)\ not\ valid\ for\ the\ lab\ CA$ ]]; then
            problem="憑證無效:${BASH_REMATCH[1]} 的憑證不是實驗室 CA 簽發或已失效,$time 起"
            recovery="憑證恢復有效:${BASH_REMATCH[1]},$time"
        elif [[ "$trigger" =~ ^Lab\ certificates:\ CA\ expires\ in\ less\ than\ ([0-9]+)\ days$ ]]; then
            problem="實驗室 CA 快到期：剩不到 ${BASH_REMATCH[1]} 天,$time 發現"
            recovery="實驗室 CA 到期提醒解除,$time"
        else
            problem="監控告警:主機 $zhost 有未分類的異常，事件編號 $event,請到監控網頁查看"
            recovery="監控恢復:主機 $zhost 的異常(事件編號 $event)已恢復,$time"
        fi ;;
esac
message="$problem"
[ "$status" = RECOVERY ] && message="$recovery"
line="<27>$(date -u -d "@$((now + offset))" '+%b %e %H:%M:%S') zabbix zabbix-alert: $message"
timeout 10 bash -c 'printf "%s\n" "$1" > "/dev/tcp/$2/$3"' _ "$line" "$host" "$port" || { echo "cannot send to $host:$port" >&2; exit 1; }

if [ "$status" = PROBLEM ]; then
    echo "$now" > "$state/trigger-$triggerid"
    : > "$state/event-$event"
else
    rm -f "$state/event-$event"
fi
find "$state" -type f -mmin +10080 -delete 2>/dev/null || true
