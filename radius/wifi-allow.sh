#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
Wi-Fi MAC 白名單：帳密正確、而且裝置的 MAC 在白名單裡才能連 Wi-Fi。
裝置有綁 LDAP 帳號時，只有那個帳號能用這台裝置連線。

用法:
  bash radius/wifi-allow.sh list          --file 白名單檔
  bash radius/wifi-allow.sh add           --file 白名單檔 MAC 名稱 [LDAP帳號] [--nas NAS]
  bash radius/wifi-allow.sh remove        --file 白名單檔 MAC [--nas NAS]
  bash radius/wifi-allow.sh sync-from-csv --file 白名單檔 --csv 匯出檔 [--allow-removed] [--nas NAS]
  bash radius/wifi-allow.sh mode          --file 白名單檔 report|enforce [--nas NAS]

選項:
  --file FILE       白名單檔(私有 repo 的 wifi/wifi-macs.txt);沒有就建立
  --csv FILE        Notion 設備總表「Wi-Fi 白名單」檢視匯出的 CSV
  --allow-removed   sync-from-csv 會移除超過 3 筆時，確定要移除
  --nas HOST        改完上傳到 NAS(ssh 主機名稱)並重新啟動 wifi-radius 容器
  --dir DIR         NAS 上的設定資料夾(預設 /share/Container/wifi-radius)
  -h, --help        顯示這段說明

白名單檔每行:MAC 名稱 [LDAP帳號],另有一行 mode report 或 mode enforce。

說明:
  MAC 可以寫 aa:bb:cc:dd:ee:ff、AA-BB-CC-DD-EE-FF 或 aabb.ccdd.eeff,一律存成大寫加減號。
  名稱裡的空白、#、控制字元會換成底線;名稱空白但有帳號時存成 -。
  LDAP 帳號只能有英數字、點、底線、減號，不能用 - 開頭。沒有帳號的裝置(實驗室主機)只看 MAC。
  mode report:不在名單或帳號不符的裝置照樣放行，只記一筆 notice(先看會擋到誰)。
  mode enforce:不在名單或帳號不符的裝置直接拒絕(預設)。
  sync-from-csv 會讓白名單和 CSV 一樣：只收 Ethernet/Wi-Fi 是 Wi-Fi(或空白)且有 MAC 的列，
    帳號取「使用者」欄。CSV 有密碼類欄位時停止。
  同樣的內容重跑不會改檔案，NAS 上已經一樣時也不會重新啟動。
  上傳前先在 NAS 的 DIR/backup/ 備份舊檔;重新啟動後沒有正常啟動就還原舊檔再啟動一次。
TXT
}

die() { echo "錯誤:$*" >&2; exit 1; }

CMD="${1:-}"
case "$CMD" in
    -h | --help) usage; exit 0 ;;
    list | add | remove | sync-from-csv | mode) shift ;;
    '') usage >&2; exit 1 ;;
    *) die "不認得的指令:$CMD(看 --help)" ;;
esac

FILE="" NAS="" DIR=/share/Container/wifi-radius CSV="" ALLOW_REMOVED=0 ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --file) FILE="${2:?--file 要給檔名}"; shift 2 ;;
        --csv) CSV="${2:?--csv 要給檔名}"; shift 2 ;;
        --nas) NAS="${2:?--nas 要給主機}"; shift 2 ;;
        --dir) DIR="${2:?--dir 要給資料夾}"; shift 2 ;;
        --allow-removed) ALLOW_REMOVED=1; shift ;;
        -h | --help) usage; exit 0 ;;
        --*) die "不認得的選項:$1(看 --help)" ;;
        *) ARGS+=("$1"); shift ;;
    esac
done
[ -n "$FILE" ] || die "要給 --file(白名單檔，通常是私有 repo 的 wifi/wifi-macs.txt)"
case "$NAS" in -*) die "--nas 不能用 - 開頭:$NAS" ;; esac

norm_mac() {
    local m="$1"
    [[ "$m" =~ ^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$ || "$m" =~ ^[0-9A-Fa-f]{4}\.[0-9A-Fa-f]{4}\.[0-9A-Fa-f]{4}$ ]] || return 1
    m="${m//[:.-]/}"
    m="${m^^}"
    printf '%s-%s-%s-%s-%s-%s' "${m:0:2}" "${m:2:2}" "${m:4:2}" "${m:6:2}" "${m:8:2}" "${m:10:2}"
}

valid_user() { [ -z "$1" ] || [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }

clean_name() { local n="${1//[[:space:][:cntrl:]#]/_}"; printf %s "$n"; }

MODE=enforce
ORDER=()
declare -A NAME=() USER_OF=()
load() {
    [ -e "$FILE" ] || return 0
    local n=0 line mac nm usr extra
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        line="${line%$'\r'}"
        line="${line#$'\xef\xbb\xbf'}"
        read -r mac nm usr extra <<<"$line"
        case "$mac" in '' | '#'*) continue ;; esac
        if [ "$mac" = mode ]; then
            [ -z "$usr$extra" ] || die "$FILE 第 $n 行:mode 只能是 report 或 enforce"
            case "$nm" in report | enforce) MODE="$nm" ;; *) die "$FILE 第 $n 行:mode 只能是 report 或 enforce" ;; esac
            continue
        fi
        mac="$(norm_mac "$mac")" || die "$FILE 第 $n 行:MAC 不合法"
        [ -z "$extra" ] || die "$FILE 第 $n 行:要寫「MAC 名稱 [LDAP帳號]」,名稱不能有空白"
        valid_user "$usr" || die "$FILE 第 $n 行:LDAP 帳號不合法"
        [ -z "${NAME[$mac]+x}" ] || die "$FILE 第 $n 行:MAC $mac 重複"
        ORDER+=("$mac")
        NAME[$mac]="$nm"
        USER_OF[$mac]="$usr"
    done < "$FILE"
}

render() {
    printf 'mode %s\n' "$MODE"
    local m line
    for m in "${ORDER[@]}"; do
        line="$m"
        if [ -n "${USER_OF[$m]}" ]; then line="$line ${NAME[$m]:--} ${USER_OF[$m]}"
        elif [ -n "${NAME[$m]}" ]; then line="$line ${NAME[$m]}"; fi
        printf '%s\n' "$line"
    done
}

save() {
    local tmp
    tmp="$(mktemp "$FILE.XXXXXX")"
    render > "$tmp"
    if [ -f "$FILE" ] && cmp -s "$tmp" "$FILE"; then
        rm -f "$tmp"
        echo "白名單沒有變動:$FILE"
    else
        chmod 644 "$tmp"
        mv -f "$tmp" "$FILE"
        echo "已更新白名單:$FILE(模式 $MODE,共 ${#ORDER[@]} 台)"
    fi
}

csv_rows() {
    python3 -I - "$CSV" <<'PY'
import csv, re, sys
path = sys.argv[1]
secret = re.compile(r"password|passwd|passphrase|pwd|secret|token|密碼|密码|口令|帳密", re.I)
def fail(msg):
    print(f"錯誤:{msg}", file=sys.stderr)
    sys.exit(1)
with open(path, encoding="utf-8-sig", newline="") as f:
    rows = list(csv.reader(f))
if not rows:
    fail(f"CSV 是空的:{path}")
head = [h.strip() for h in rows[0]]
for h in head:
    if secret.search(h):
        fail(f"CSV 有密碼類欄位「{h}」,不處理:{path}。請只匯出 Notion 設備總表的「Wi-Fi 白名單」檢視")
low = [h.lower() for h in head]
mac_i = next((i for i, h in enumerate(low) if h in ("mac", "mac addr", "mac address")), None)
if mac_i is None:
    fail(f"CSV 沒有 MAC 欄:{path}")
name_i = next((i for i, h in enumerate(head) if h in ("名稱", "Name")), 0)
user_i = next((i for i, h in enumerate(head) if h == "使用者"), None)
wifi_i = next((i for i, h in enumerate(low) if h == "ethernet/wi-fi"), None)
fmt = re.compile(r"([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}|[0-9A-Fa-f]{4}\.[0-9A-Fa-f]{4}\.[0-9A-Fa-f]{4}")
uid = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
for n, row in enumerate(rows[1:], 2):
    cell = lambda i: row[i].strip() if i is not None and i < len(row) else ""
    mac = cell(mac_i).replace("\\", "")
    if not mac:
        continue
    if wifi_i is not None and cell(wifi_i) not in ("", "Wi-Fi"):
        continue
    name = re.sub(r"[\s#\x00-\x1f\x7f]", "_", cell(name_i))
    user = cell(user_i)
    if not fmt.fullmatch(mac):
        fail(f"CSV 第 {n} 行({name or '沒有名稱'})的 MAC 不合法:{mac}")
    if user and not uid.fullmatch(user):
        fail(f"CSV 第 {n} 行({name or '沒有名稱'})的使用者不合法:{user}")
    print(f"{mac}\t{name}\t{user}")
PY
}

push() {
    [ -n "$NAS" ] || return 0
    local q remote
    q="$(printf %q "$DIR")"
    remote="$(ssh -n -- "$NAS" "cat $q/wifi-macs.txt 2>/dev/null || true")"
    if [ "$remote" = "$(cat "$FILE")" ]; then
        echo "NAS 上的白名單已經一樣，不重新啟動"
        return 0
    fi
    local docker="${WIFI_ALLOW_DOCKER:-}" wait="${WIFI_ALLOW_WAIT:-30}"
    [[ "$wait" =~ ^[0-9]+$ ]] || die "WIFI_ALLOW_WAIT 要是數字"
    ssh -- "$NAS" "set -eu
d=$q
D=$(printf %q "$docker")
[ -n \"\$D\" ] || D=\"\$(command -v docker || ls -d /share/*/.qpkg/container-station/bin/docker 2>/dev/null | head -1)\"
[ -n \"\$D\" ] || { echo '錯誤:NAS 上找不到 docker' >&2; exit 1; }
mkdir -p \"\$d/backup\"
bak=
if [ -f \"\$d/wifi-macs.txt\" ]; then bak=\"\$d/backup/wifi-macs.txt.\$(date +%Y%m%d-%H%M%S)\"; cp -p \"\$d/wifi-macs.txt\" \"\$bak\"; echo \"已備份 NAS 上的舊白名單:\$bak\"; fi
cat > \"\$d/.wifi-macs.txt.new\"
chmod 600 \"\$d/.wifi-macs.txt.new\"
mv -f \"\$d/.wifi-macs.txt.new\" \"\$d/wifi-macs.txt\"
ready() {
    t=\"\$(date -u +%Y-%m-%dT%H:%M:%SZ)\"
    \"\$D\" restart wifi-radius >/dev/null
    i=0
    while [ \$i -lt $wait ]; do
        if [ \"\$(\"\$D\" inspect -f '{{.State.Status}}' wifi-radius 2>/dev/null)\" = running ] && \"\$D\" logs --since \"\$t\" wifi-radius 2>&1 | grep -q 'Ready to process requests'; then return 0; fi
        sleep 1
        i=\$((i + 1))
    done
    return 1
}
if ready; then echo '已重新啟動 wifi-radius,Ready to process requests'; exit 0; fi
\"\$D\" logs --tail 5 wifi-radius 2>&1 | sed 's/^/  /' >&2 || true
if [ -n \"\$bak\" ]; then
    cp -p \"\$bak\" \"\$d/wifi-macs.txt\"
    if ready; then echo '錯誤:新的白名單啟動失敗，已還原舊檔並重新啟動' >&2; else echo '錯誤:新的白名單啟動失敗，已還原舊檔，但重新啟動仍失敗，請看容器紀錄' >&2; fi
else
    echo '錯誤:新的白名單啟動失敗,NAS 上原本沒有白名單可還原，請看容器紀錄' >&2
fi
exit 1" < "$FILE"
}

load
case "$CMD" in
    list)
        echo "模式:$MODE(共 ${#ORDER[@]} 台)"
        for m in "${ORDER[@]}"; do printf '%s %s %s\n' "$m" "${NAME[$m]:--}" "${USER_OF[$m]}"; done
        exit 0
        ;;
    add)
        [ ${#ARGS[@]} -ge 1 ] && [ ${#ARGS[@]} -le 3 ] || die "add 要給 MAC、名稱，可以再加 LDAP 帳號"
        mac="$(norm_mac "${ARGS[0]}")" || die "MAC 不合法:${ARGS[0]}"
        name="$(clean_name "${ARGS[1]:-}")"
        usr="${ARGS[2]:-}"
        valid_user "$usr" || die "LDAP 帳號不合法:$usr"
        [ -n "${NAME[$mac]+x}" ] || ORDER+=("$mac")
        NAME[$mac]="$name"
        USER_OF[$mac]="$usr"
        ;;
    remove)
        [ ${#ARGS[@]} -eq 1 ] || die "remove 要給一個 MAC"
        mac="$(norm_mac "${ARGS[0]}")" || die "MAC 不合法:${ARGS[0]}"
        if [ -z "${NAME[$mac]+x}" ]; then
            echo "不在名單:$mac"
        else
            unset 'NAME[$mac]' 'USER_OF[$mac]'
            keep=()
            for m in "${ORDER[@]}"; do [ "$m" = "$mac" ] || keep+=("$m"); done
            ORDER=(${keep[@]+"${keep[@]}"})
            echo "已移除:$mac"
        fi
        ;;
    mode)
        [ ${#ARGS[@]} -eq 1 ] || die "mode 要給 report 或 enforce"
        case "${ARGS[0]}" in report | enforce) MODE="${ARGS[0]}" ;; *) die "mode 只能是 report 或 enforce:${ARGS[0]}" ;; esac
        ;;
    sync-from-csv)
        [ -n "$CSV" ] || die "sync-from-csv 要給 --csv"
        [ -r "$CSV" ] || die "讀不到 --csv:$CSV"
        [ ${#ARGS[@]} -eq 0 ] || die "sync-from-csv 不用其他參數:${ARGS[*]}"
        rows="$(csv_rows)" || exit 1
        NEW=()
        declare -A NEWNAME=() NEWUSER=()
        while IFS=$'\t' read -r raw name usr; do
            [ -n "$raw" ] || continue
            mac="$(norm_mac "$raw")" || die "MAC 不合法:$raw"
            if [ -n "${NEWNAME[$mac]+x}" ]; then
                [ "${NEWNAME[$mac]}|${NEWUSER[$mac]}" = "$name|$usr" ] || die "CSV 裡 MAC $mac 重複，而且名稱或使用者不同(${NEWNAME[$mac]} / $name),請先修正 Notion"
                continue
            fi
            NEW+=("$mac")
            NEWNAME[$mac]="$name"
            NEWUSER[$mac]="$usr"
        done <<<"$rows"
        removed=()
        for m in "${ORDER[@]}"; do [ -n "${NEWNAME[$m]+x}" ] || removed+=("$m ${NAME[$m]}"); done
        if [ ${#removed[@]} -gt 3 ] && [ "$ALLOW_REMOVED" = 0 ]; then
            printf '錯誤:會移除 %s 台(超過 3 台):\n' "${#removed[@]}" >&2
            printf '  %s\n' "${removed[@]}" >&2
            die "確定要移除就加 --allow-removed;否則檢查 CSV 是不是匯出了別的檢視或少了列"
        fi
        for r in ${removed[@]+"${removed[@]}"}; do echo "移除:$r"; done
        ORDER=(${NEW[@]+"${NEW[@]}"})
        NAME=() USER_OF=()
        for m in ${NEW[@]+"${NEW[@]}"}; do NAME[$m]="${NEWNAME[$m]}"; USER_OF[$m]="${NEWUSER[$m]}"; done
        ;;
esac
save
push
