#!/usr/bin/env bash
set -euo pipefail

CONF="${WIFI_ALLOW_CONF:-${XDG_CONFIG_HOME:-$HOME/.config}/nas_setup/wifi-allow.conf}"

usage() {
    cat <<TXT
Wi-Fi MAC 白名單：裝置的 MAC 在名單上，而且用有效的 LDAP 帳號和密碼登入，才能連 Wi-Fi。
密碼一定要輸入；名單只決定「哪些裝置可以連」,使用者只是紀錄(誰的裝置),不限制用哪個帳號登入。

名單的主檔在 NAS 上(DIR/wifi-macs.csv)。每次修改都是：從 NAS 讀名單 → 修改 → 寫回 NAS
(先備份舊檔)→ 重新啟動 wifi-radius → 同步到 Notion 設備總表(唯讀的鏡像)。

用法:
  bash radius/wifi-allow.sh list
  bash radius/wifi-allow.sh import-file 檔案 [使用者] [--category 個人裝置|網路孔]
  bash radius/wifi-allow.sh add MAC 名稱 [使用者] [--category 個人裝置|網路孔]
  bash radius/wifi-allow.sh remove MAC
  bash radius/wifi-allow.sh migrate [--file 舊名單路徑]
  bash radius/wifi-allow.sh mode report|enforce
  bash radius/wifi-allow.sh sync-to-notion [--allow-removed]
  bash radius/wifi-allow.sh import-csv --csv 匯出檔 [--allow-removed]
  bash radius/wifi-allow.sh restore [備份檔名] [--allow-removed]

選項:
  --nas HOST        NAS 的 ssh 主機名稱(預設讀設定檔的 NAS=)
  --dir DIR         NAS 上的設定資料夾(預設讀設定檔的 DIR=,沒有就是 /share/Container/wifi-radius)
  --file FILE       改本機的名單檔，不連 NAS(測試或離線用;不能和 sync-to-notion 或 restore 一起用)
  --category 類別   個人裝置(預設)或網路孔;重新 add 同一個 MAC 沒給時沿用原本的
  --csv FILE        import-csv 用:Notion「Wi-Fi 白名單」檢視匯出的 CSV(只在第一次匯入時用)
  --allow-removed   import-csv 或 restore 會移除超過 3 筆、或同步 Notion 會取消超過 3 列(或 NAS 名單是空的)時，確定要做
  -h, --help        顯示這段說明

設定檔:$CONF
  (可用環境變數 WIFI_ALLOW_CONF 換位置)每行 KEY=VALUE:
  NAS=NAS 的 ssh 主機名稱
  DIR=NAS 上的設定資料夾
  NOTION_TOKEN_FILE=Notion integration token 檔(權限 600)
  NOTION_DATA_SOURCE=設備總表的 data source ID

說明:
  MAC 可以寫 aa:bb:cc:dd:ee:ff、AA-BB-CC-DD-EE-FF 或 aabb.ccdd.eeff,一律存成大寫加減號。
  名稱可以有空白、逗號、雙引號;tab、換行等控制字元換成空白。
  使用者只是紀錄，可以不給;要給時只能有英數字、點、底線、減號，不能用 - 開頭。
  修改已有的裝置時沒給使用者就沿用原本的;要清空就給 -。
  --file 的名單檔新建時權限 600,已有的保留原本的權限。
  CSV 表頭為 MAC,名稱,使用者,類別，空欄留空。模式另存於同目錄的 wifi-mode.conf。
  migrate 保留 wifi-macs.txt，轉出同目錄的 wifi-macs.csv 和 wifi-mode.conf，已有 CSV 就停止。
  mode report:不在名單的裝置照樣放行，只記一筆 notice。mode enforce:不在名單的裝置直接拒絕(預設)。
  ssh 用 BatchMode,不會問密碼；連不上或 NAS 上讀不到名單時停止，不會寫出不完整的名單。
  從讀取到寫回之間，NAS 上的名單被別人改過、或別人正在修改時停止，重跑一次即可。
  新名單傳到 NAS 後先核對內容，傳送不完整時不寫入。設定資料夾或 backup 其他帳號可寫、是符號連結時停止。
  docker 從 PATH 或 Container Station 的套件設定找，不會到共用資料夾裡找。
  除了 restore，內容沒有變動時不寫檔、不重新啟動。重新啟動要確認容器真的重新啟動並出現 Ready,
    否則還原舊檔再啟動一次。寫入後還沒確認就中斷時，重跑同一個指令會再套用一次。
  Notion 同步失敗時 NAS 上的修改仍然有效，照提示修好後跑 sync-to-notion。
  sync-to-notion 只從 NAS 上的主檔同步;同一時間只有一個同步，拿到同步鎖、等修改完成後重新讀 NAS 的名單。
    會取消超過 3 列的勾選、或 NAS 名單是空的但 Notion 有勾選時停止，要加 --allow-removed。
  sync-to-notion 只寫名稱、類別、MAC、使用者、Ethernet/Wi-Fi 和「Wi-Fi 白名單」勾選，不會寫密碼。
    名單上的裝置會勾選「Wi-Fi 白名單」,不在名單的取消勾選(不刪除那一列)。
  import-csv 把 CSV 的名單整份匯入(取代 NAS 上的名單),之後一律用 add / remove。
    CSV 有「Wi-Fi 白名單」欄時只收勾選的列;匯入結果是 0 台時停止。
  restore 從 NAS 的 DIR/backup/ 還原名單和模式。省略檔名時只列出備份(由新到舊)，回傳非 0。
    只接受 wifi-macs.csv.20261230-101500.1234 這類檔名，不含路徑。備份是 0 台而現行名單有裝置時停止，要加 --allow-removed。
TXT
}

die() { echo "錯誤:$*" >&2; exit 1; }

CMD="${1:-}"
case "$CMD" in
    -h | --help) usage; exit 0 ;;
    list | add | import-file | remove | migrate | mode | sync-to-notion | import-csv | restore) shift ;;
    sync-from-csv) die "sync-from-csv 已停用：名單的主檔改在 NAS 上。第一次匯入請用 import-csv,之後用 add / remove(看 --help)" ;;
    '') usage >&2; exit 1 ;;
    *) die "不認得的指令:$CMD(看 --help)" ;;
esac

declare -A CFG=()
if [ -f "$CONF" ]; then
    while IFS= read -r cline || [ -n "$cline" ]; do
        cline="${cline%$'\r'}"
        case "$cline" in '' | '#'*) continue ;; esac
        key="${cline%%=*}"
        case "$key" in
            NAS | DIR | NOTION_TOKEN_FILE | NOTION_DATA_SOURCE | NOTION_API) CFG[$key]="${cline#*=}" ;;
            *) die "設定檔 $CONF 有不認得的設定:$key" ;;
        esac
    done < "$CONF"
fi

FILE="" NAS="${CFG[NAS]:-}" DIR="${CFG[DIR]:-/share/Container/wifi-radius}" CSV="" ALLOW_REMOVED=0 CATEGORY="" ARGS=()
while [ $# -gt 0 ]; do
    case "$1" in
        --file) FILE="${2:?--file 要給檔名}"; shift 2 ;;
        --csv) CSV="${2:?--csv 要給檔名}"; shift 2 ;;
        --nas) NAS="${2:?--nas 要給主機}"; shift 2 ;;
        --dir) DIR="${2:?--dir 要給資料夾}"; shift 2 ;;
        --category) CATEGORY="${2:?--category 要給類別}"; shift 2 ;;
        --allow-removed) ALLOW_REMOVED=1; shift ;;
        -h | --help) usage; exit 0 ;;
        --*) die "不認得的選項:$1(看 --help)" ;;
        *) ARGS+=("$1"); shift ;;
    esac
done
case "$NAS" in -*) die "--nas 不能用 - 開頭:$NAS" ;; esac
[ "$CMD" != sync-to-notion ] || [ -z "$FILE" ] || die "sync-to-notion 只從 NAS 上的主檔同步，不能用 --file"
[ -n "$FILE" ] || [ -n "$NAS" ] || die "要給 --nas(或在設定檔 $CONF 寫 NAS=主機名稱);只改本機檔案用 --file"
case "$CATEGORY" in '' | 個人裝置 | 網路孔) ;; *) die "--category 只能是 個人裝置 或 網路孔:$CATEGORY" ;; esac

norm_mac() {
    local m="$1"
    [[ "$m" =~ ^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$ || "$m" =~ ^[0-9A-Fa-f]{4}\.[0-9A-Fa-f]{4}\.[0-9A-Fa-f]{4}$ ]] || return 1
    m="${m//[:.-]/}"
    m="${m^^}"
    printf '%s-%s-%s-%s-%s-%s' "${m:0:2}" "${m:2:2}" "${m:4:2}" "${m:6:2}" "${m:8:2}" "${m:10:2}"
}

valid_user() { [ -z "$1" ] || [ "$1" = - ] || [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; }

clean_name() {
    local n="${1//[[:cntrl:]]/ }"
    n="${n#"${n%%[![:space:]]*}"}"
    n="${n%"${n##*[![:space:]]}"}"
    printf %s "${n:--}"
}

import_file() {
    local file="$1" line host raw mac
    local pattern='^(.+) \(Wi-Fi\) MAC: ([^[:space:]]+)(  Permanent MAC: ([^[:space:]]+))?  <== Wi-Fi$'
    local unmarked='^(.+) \(Wi-Fi\) MAC: ([^[:space:]]+)(  Permanent MAC: ([^[:space:]]+))?$'
    local adapters=() others=()
    [ -f "$file" ] && [ -r "$file" ] || die "$file 不存在、不是一般檔案或無法讀取"
    python3 -c 'import sys, unicodedata as u; t = open(sys.argv[1], "rb").read().decode(); sys.exit(any(u.category(c) == "Cc" and c not in "\t\r\n" for c in t))' "$file" 2>/dev/null ||
        die "$file 不是 UTF-8 文字檔或含有控制字元，請使用者重跑 MAC 腳本再交一次"
    {
        IFS= read -r line || [ -n "$line" ] || die "第一行要有 Hostname"
        line="${line#$'\xef\xbb\xbf'}"
        line="${line%$'\r'}"
        [[ "$line" == 'Hostname: '* ]] || die "第一行要有 Hostname"
        host="$(clean_name "${line#Hostname: }")"
        [ "$host" != - ] || die "Hostname 不能是空的"
        while IFS= read -r line || [ -n "$line" ]; do
            line="${line%$'\r'}"
            if [[ "$line" =~ $unmarked ]]; then others+=("${BASH_REMATCH[1]} ${BASH_REMATCH[4]:-${BASH_REMATCH[2]}}"); fi
            [[ "$line" == *'<== Wi-Fi' ]] || continue
            [[ "$line" =~ $pattern ]] || die "Wi-Fi 網卡的 MAC 格式不合法:$line"
            raw="${BASH_REMATCH[4]:-${BASH_REMATCH[2]}}"
            adapters+=("${BASH_REMATCH[1]} $raw")
        done
    } < "$file"
    if [ ${#adapters[@]} -eq 0 ] && [ ${#others[@]} -gt 0 ]; then
        printf '  %s\n' "${others[@]}" >&2
        die "有 Wi-Fi 網卡但都沒有標記，請問使用者要用哪一張，再用 add 指定 MAC"
    fi
    [ ${#adapters[@]} -gt 0 ] || die "沒有 Wi-Fi 網卡"
    if [ ${#adapters[@]} -gt 1 ]; then
        printf '  %s\n' "${adapters[@]}" >&2
        die "有多張 Wi-Fi 網卡，請改用 add 指定 MAC"
    fi
    [ "$raw" != unknown ] || die "永久 MAC 是 unknown，請使用者關掉隨機 MAC 再跑一次，或改用 add 指定 MAC"
    mac="$(norm_mac "$raw")" || die "MAC 不合法:$raw"
    (( (16#${mac:0:2} & 2) == 0 )) || die "$mac 是本機管理位址，可能是隨機 MAC，請使用者關掉隨機 MAC 再跑一次"
    echo "讀到主機名稱:$host，Wi-Fi MAC:$mac"
    CMD=add
    ARGS=("$mac" "$host" "${@:2}")
}

if [ "$CMD" = import-file ]; then
    [ ${#ARGS[@]} -ge 1 ] && [ ${#ARGS[@]} -le 2 ] || die "import-file 要給檔案，可以再加使用者(看 --help)"
    import_file "${ARGS[@]}"
fi

read_mode() {
    if [ ! -e "$1" ] && [ ! -L "$1" ]; then echo missing; return; fi
    [ -f "$1" ] && [ ! -L "$1" ] && awk '
        { sub(/\r$/, "") }
        NR == 1 && /^WIFI_MAC_MODE=(report|enforce)$/ { split($0, a, "="); mode=a[2] }
        END { if (NR != 1 || !mode) exit 1; print mode }
    ' "$1" || { echo "wifi-mode.conf 只能寫一行 WIFI_MAC_MODE=report 或 WIFI_MAC_MODE=enforce" >&2; return 1; }
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
SSH_OPTS=(-o BatchMode=yes -o ServerAliveInterval=10 -o ServerAliveCountMax=3)
SUM=""
if [ "$CMD" = restore ]; then
    [ -z "$FILE" ] || die "restore 不能和 --file 一起用"
    if [ ${#ARGS[@]} -eq 0 ]; then
        q="$(printf %q "$DIR/backup")"
        ssh "${SSH_OPTS[@]}" -n -- "$NAS" "[ -d $q ] && [ ! -L $q ] && cd $q && ls -1dt wifi-macs.csv.*" \
            || die "讀不到 NAS 上的備份"
        exit 1
    fi
    [[ ${#ARGS[@]} -eq 1 && ${ARGS[0]} =~ ^wifi-macs\.csv\.[0-9]{8}-[0-9]{6}\.[0-9]+$ ]] || die "restore 要給一個合法的備份檔名(不含路徑)"
fi
MODE=enforce
SOURCE=wifi-macs.csv
if [ "$CMD" = migrate ]; then
    [ ${#ARGS[@]} -eq 0 ] || die "migrate 不用其他參數"
    SOURCE=wifi-macs.txt
fi
if [ -z "$FILE" ] && [ "$CMD" != sync-to-notion ]; then
    FILE="$WORK/$SOURCE"
    ssh "${SSH_OPTS[@]}" -n -- "$NAS" "$(printf 'set -eu\nd=%q source=%q\n' "$DIR" "$SOURCE")
$(declare -f read_mode)
read_mode \"\$d/wifi-mode.conf\"
cat \"\$d/\$source\"" > "$WORK/input" || die "讀不到 NAS($NAS)上的 $DIR/$SOURCE,沒有修改任何東西"
    { IFS= read -r OLD_MODE; cat > "$FILE"; } < "$WORK/input"
    SUM="$(cksum < "$FILE")"
elif [ -n "$FILE" ]; then
    MODE_FILE="$(dirname -- "$FILE")/wifi-mode.conf"
    OLD_MODE="$(read_mode "$MODE_FILE")" || exit 1
fi
if [ "$CMD" != sync-to-notion ] && [ "$CMD" != migrate ] && [ "$OLD_MODE" != missing ]; then MODE="$OLD_MODE"; fi

ORDER=()
declare -A NAME=() USER_OF=() CAT=()
load_legacy() {
    [ -f "$FILE" ] || die "讀不到舊名單 $FILE"
    local n=0 line mac nm usr cat extra f
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        line="${line%$'\r'}"
        line="${line#$'\xef\xbb\xbf'}"
        [[ "$line" =~ [^[:space:]] ]] || continue
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        if [[ "$line" == *$'\t'* ]]; then
            [[ "$line" != *$'\t\t'* && "$line" != $'\t'* && "$line" != *$'\t' ]] || die "$FILE 第 $n 行:用 tab 分隔時，空的欄位要寫 -"
            IFS=$'\t' read -r -a f <<<"$line"
            [ ${#f[@]} -le 4 ] || die "$FILE 第 $n 行:最多 4 欄(MAC 名稱 使用者 類別)"
            if [ "${f[0]}" = mode ]; then
                [ ${#f[@]} -eq 2 ] || die "$FILE 第 $n 行:mode 只能是 report 或 enforce"
                case "${f[1]}" in report | enforce) MODE="${f[1]}" ;; *) die "$FILE 第 $n 行:mode 只能是 report 或 enforce" ;; esac
                continue
            fi
            mac="${f[0]}" nm="${f[1]:--}" usr="${f[2]:--}" cat="${f[3]:--}"
        else
            read -r mac nm usr extra <<<"$line"
            [ -z "$extra" ] || die "$FILE 第 $n 行:舊格式要寫「MAC 名稱 [使用者]」"
            if [ "$mac" = mode ]; then
                [ -z "$usr" ] || die "$FILE 第 $n 行:mode 只能是 report 或 enforce"
                case "$nm" in report | enforce) MODE="$nm" ;; *) die "$FILE 第 $n 行:mode 只能是 report 或 enforce" ;; esac
                continue
            fi
            nm="${nm:--}" usr="${usr:--}" cat=-
        fi
        mac="$(norm_mac "$mac")" || die "$FILE 第 $n 行:MAC 不合法"
        valid_user "$usr" || die "$FILE 第 $n 行:使用者不合法"
        [ -z "${NAME[$mac]+x}" ] || die "$FILE 第 $n 行:MAC $mac 重複"
        ORDER+=("$mac")
        [ "$nm" != - ] || nm=""
        [ "$usr" != - ] || usr=""
        [ "$cat" != - ] || cat=""
        NAME[$mac]="$nm"
        USER_OF[$mac]="$usr"
        CAT[$mac]="$cat"
    done < "$FILE"
}

load() {
    [ -e "$FILE" ] || return 0
    python3 -I - "$FILE" > "$WORK/fields" <<'PY' || die "無法讀取 $FILE"
import csv, re, sys
with open(sys.argv[1], encoding="utf-8-sig", newline="") as f:
    lines = f.readlines()
reader = csv.reader(lines, strict=True)
field = r'(?:[^",\r\n]*|"(?:[^"]|"")*")'
record = re.compile(','.join([field]*4) + r'(?:\r?\n)?')
start = 0
for row in reader:
    raw = ''.join(lines[start:reader.line_num])
    if not record.fullmatch(raw) or '\0' in raw:
        sys.exit(f"第 {start+1} 行:欄數或引號不合法")
    if start == 0:
        if row != ["MAC", "名稱", "使用者", "類別"]:
            sys.exit("CSV 表頭不正確")
    else:
        sys.stdout.buffer.write(('\0'.join([str(start+1), *row])+'\0').encode())
    start = reader.line_num
if not start:
    sys.exit("CSV 缺少表頭")
PY
    local n raw mac nm usr cat
    while IFS= read -r -d '' n; do
        IFS= read -r -d '' raw && IFS= read -r -d '' nm && IFS= read -r -d '' usr && IFS= read -r -d '' cat || die "CSV 資料不完整"
        mac="$(norm_mac "$raw")" || die "$FILE 第 $n 行:MAC 不合法"
        [ "$usr" != - ] && valid_user "$usr" || die "$FILE 第 $n 行:使用者不合法"
        [ -z "${NAME[$mac]+x}" ] || die "$FILE 第 $n 行:MAC $mac 重複"
        ORDER+=("$mac")
        NAME[$mac]="$nm"
        USER_OF[$mac]="$usr"
        CAT[$mac]="$cat"
    done < "$WORK/fields"
}

render() {
    local m v sep
    printf '\357\273\277MAC,名稱,使用者,類別\r\n'
    for m in ${ORDER[@]+"${ORDER[@]}"}; do
        sep=""
        for v in "$m" "${NAME[$m]}" "${USER_OF[$m]}" "${CAT[$m]}"; do
            case "$v" in
                *,*|*\"*|*$'\r'*|*$'\n'*) v="\"${v//\"/\"\"}\"" ;;
            esac
            printf '%s%s' "$sep" "$v"
            sep=,
        done
        printf '\r\n'
    done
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
cat_i = next((i for i, h in enumerate(head) if h == "類別"), None)
wifi_i = next((i for i, h in enumerate(low) if h == "ethernet/wi-fi"), None)
wl_i = next((i for i, h in enumerate(low) if h == "wi-fi 白名單"), None)
fmt = re.compile(r"([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}|[0-9A-Fa-f]{4}\.[0-9A-Fa-f]{4}\.[0-9A-Fa-f]{4}")
uid = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")
for n, row in enumerate(rows[1:], 2):
    cell = lambda i: row[i].strip() if i is not None and i < len(row) else ""
    mac = cell(mac_i).replace("\\", "")
    if not mac:
        continue
    if wifi_i is not None and cell(wifi_i) not in ("", "Wi-Fi"):
        continue
    if wl_i is not None and cell(wl_i).lower() not in ("yes", "true", "1", "✓", "☑", "checked"):
        continue
    name = re.sub(r"\s+", " ", re.sub(r"[\x00-\x1f\x7f]", " ", cell(name_i))).strip()
    user = cell(user_i)
    cat = cell(cat_i)
    if not fmt.fullmatch(mac):
        fail(f"CSV 第 {n} 行({name or '沒有名稱'})的 MAC 不合法:{mac}")
    if user and not uid.fullmatch(user):
        fail(f"CSV 第 {n} 行({name or '沒有名稱'})的使用者不合法:{user}")
    print(f"{mac}\t{name or '-'}\t{user or '-'}\t{cat if cat in ('個人裝置', '網路孔') else '-'}")
PY
}

PUSH_SH="$(cat <<'SH'
umask 077
fail() { echo "錯誤:$*" >&2; exit 1; }
myu="$(id -u)"
safe() {
    o="$(stat -c '%u %g %a' "$1" 2>/dev/null)" || return 1
    set -- $o
    case "$1" in 0 | "$myu") ;; *) return 1 ;; esac
    [ $((0$3 & 02)) -eq 0 ] || return 1
    [ $((0$3 & 020)) -eq 0 ] || [ "$2" = 0 ]
}
[ -d "$d" ] && [ ! -L "$d" ] || fail "找不到設定資料夾 $d"
safe "$d" || fail "設定資料夾 $d 不是管理員擁有，或其他帳號可寫，沒有寫入。請在 NAS 上把權限改成只有管理員能寫(例如 chmod 700 $d)"
f="$d/wifi-macs.csv"
m="$d/wifi-mode.conf"
src="$d/$source"
lk="$d/.wifi-macs.lock"
mkdir "$lk" 2>/dev/null || fail "另一個修改正在進行(鎖:$lk),沒有寫入。等對方完成後重跑;確定沒有人在改(例如上次中途斷線)時，在 NAS 上刪除這個資料夾再重跑"
trap 'rm -rf "$lk"' EXIT
trap 'exit 1' HUP INT TERM PIPE
chmod 700 "$lk"
[ -z "$(ls -A "$lk")" ] || fail "鎖 $lk 裡有不明的檔案，沒有寫入"
regular() { [ -f "$1" ] && [ ! -L "$1" ] && safe "$1"; }
regular "$src" || fail "$src 不是一般檔案或權限不對，沒有寫入"
if [ "$cmd" = migrate ]; then
    [ ! -e "$f" ] && [ ! -L "$f" ] || fail "$f 已存在"
fi
if [ -e "$m" ] || [ -L "$m" ]; then regular "$m" || fail "$m 權限不對"; fi
current="$(read_mode "$m")" || exit 1
[ "$current" = "$oldmode" ] && [ "$(cksum < "$src")" = "$sum" ] || { echo '錯誤:讀取之後 NAS 上的名單被改過，沒有寫入。請重跑一次' >&2; exit 3; }
p="$d/.wifi-macs.pending"
if [ "$only_pending" = 1 ] && [ ! -e "$p" ] && [ ! -L "$p" ]; then exit 10; fi
cat > "$lk/new"
[ "$(cksum < "$lk/new")" = "$newsum" ] || fail "收到的新名單不完整(傳送中斷?),NAS 上的名單沒有改"
chmod 600 "$lk/new"
if [ -n "$D" ]; then
    D="$(command -v "$D" || true)"
else
    D="$(command -v docker || true)"
    if [ -z "$D" ]; then
        g="$(command -v getcfg || true)"
        [ -n "$g" ] || [ ! -x /sbin/getcfg ] || g=/sbin/getcfg
        if [ -n "$g" ]; then
            i="$("$g" container-station Install_Path -f /etc/config/qpkg.conf 2>/dev/null || true)"
            [ -z "$i" ] || D="$i/bin/docker"
        fi
    fi
fi
[ -n "$D" ] && [ -x "$D" ] || fail 'NAS 上找不到 docker(Container Station 沒有安裝或沒有啟動?),沒有寫入'
R="$(readlink -f "$D")"
safe "$R" && safe "$(dirname "$R")" && safe "$(dirname "$D")" || fail "docker($D → $R)或它所在的資料夾不是管理員擁有，或其他帳號可寫，不執行、沒有寫入"
b="$d/backup"
[ ! -L "$b" ] || fail "$b 是符號連結，沒有寫入"
if [ -d "$b" ]; then
    safe "$b" || fail "$b 不是管理員擁有，或其他帳號可寫，沒有寫入。請在 NAS 上 chmod 700 $b"
else
    mkdir "$b"
    chmod 700 "$b"
fi
good=""
if [ -e "$p" ] || [ -L "$p" ]; then
    [ -f "$p" ] && [ ! -L "$p" ] && safe "$p" || fail "未套用標記 $p 不是一般檔案或權限不對，沒有寫入。確認後刪除它再重跑"
    o="$(cat "$p")"
    o="${o#"$b"/}"
    case "$o" in */* | *..* | '') fail "未套用標記 $p 的內容不對，沒有寫入。確認後刪除它再重跑" ;; esac
    case "$o" in wifi-macs.csv.[0-9]* | wifi-macs.txt.[0-9]*) ;; *) fail "未套用標記 $p 的內容不對，沒有寫入。確認後刪除它再重跑" ;; esac
    good="$b/$o"
    gm="$b/wifi-mode.conf.${o#wifi-macs.???.}"
    regular "$good" || fail "未套用標記指向的備份 $good 不存在、是符號連結或權限不對，沒有寫入。確認後刪除 $p 再重跑"
    regular "$gm" || fail "未套用標記指向的模式備份 $gm 不存在或權限不對"
fi
stamp="$(date +%Y%m%d-%H%M%S).$$"
bak="$b/$source.$stamp"
mbak="$b/wifi-mode.conf.$stamp"
cat "$src" > "$lk/bak"
if [ "$current" = missing ]; then : > "$lk/mbak"; else cat "$m" > "$lk/mbak"; fi
chmod 600 "$lk/bak" "$lk/mbak"
mv -f "$lk/bak" "$bak"
mv -f "$lk/mbak" "$mbak"
echo "已備份 NAS 上的舊名單與模式:$bak $mbak"
if [ -z "$good" ]; then good="$bak"; gm="$mbak"; fi
printf '%s\n' "${good##*/}" > "$lk/pending"
chmod 600 "$lk/pending"
mv -f "$lk/pending" "$p"
case "$cmd" in
    mode) mv -f "$lk/new" "$m" ;;
    migrate | restore)
        list_first=0
        if [ "$cmd" = restore ] && [ "$mode" = report ]; then
            mv -f "$lk/new" "$f"
            list_first=1
        fi
        if [ "$mode" = missing ]; then rm -f "$m"; else
            printf 'WIFI_MAC_MODE=%s\n' "$mode" > "$lk/mode"
            chmod 600 "$lk/mode"
            mv -f "$lk/mode" "$m"
        fi
        if [ "$list_first" = 0 ]; then mv -f "$lk/new" "$f"; fi
        ;;
    *) mv -f "$lk/new" "$f" ;;
esac
ready() {
    before="$("$D" inspect -f '{{.State.StartedAt}}' wifi-radius 2>/dev/null || true)"
    "$D" restart wifi-radius >/dev/null || return 1
    n=0
    while [ "$n" -lt "$wait" ]; do
        st="$("$D" inspect -f '{{.State.Status}} {{.State.StartedAt}}' wifi-radius 2>/dev/null || true)"
        case "$st" in
            "running "*)
                at="${st#running }"
                if [ -n "$at" ] && [ "$at" != "$before" ] && "$D" logs --since "$at" wifi-radius 2>&1 | grep -q 'Ready to process requests'; then return 0; fi
                ;;
        esac
        sleep 1
        n=$((n + 1))
    done
    return 1
}
if ready; then
    rm -f "$p"
    echo '已重新啟動 wifi-radius,Ready to process requests'
    exit 0
fi
"$D" logs --tail 5 wifi-radius 2>&1 | sed 's/^/  /' >&2 || true
restore() {
    cat "$1" > "$lk/restore" && chmod 600 "$lk/restore" && mv -f "$lk/restore" "$2"
}
if [ -s "$gm" ]; then restore "$gm" "$m" || fail "還原 $gm 失敗"; else rm -f "$m"; fi
case "${good##*/}" in
    wifi-macs.txt.*) rm -f "$f" ;;
    *) restore "$good" "$f" || fail "新的名單啟動失敗，還原舊檔($good)也失敗，請在 NAS 上手動還原" ;;
esac
if ready; then
    rm -f "$p"
    echo '錯誤:新的名單啟動失敗，已還原舊檔並重新啟動' >&2
else
    echo "錯誤:新的名單啟動失敗，已還原舊檔($good),但重新啟動仍失敗，請看容器紀錄;修好後重跑同一個指令會再套用一次" >&2
fi
exit 1
SH
)"

push() {
    local only="$1" docker="${WIFI_ALLOW_DOCKER:-}" wait="${WIFI_ALLOW_WAIT:-30}" newsum
    [[ "$wait" =~ ^[0-9]+$ ]] || die "WIFI_ALLOW_WAIT 要是數字"
    newsum="$(cksum < "$WORK/new")"
    ssh "${SSH_OPTS[@]}" -- "$NAS" "$(printf 'set -eu\nd=%q sum=%q newsum=%q only_pending=%q D=%q wait=%q source=%q cmd=%q oldmode=%q mode=%q\n' "$DIR" "$SUM" "$newsum" "$only" "$docker" "$wait" "$SOURCE" "$CMD" "$OLD_MODE" "$MODE")
$(declare -f read_mode)
$PUSH_SH" < "$WORK/new"
}

LOCK_SH="$(cat <<'SH'
umask 077
lk="$d/.wifi-notion.lock"
ml="$d/.wifi-macs.lock"
take() {
    i=0
    while ! mkdir "$1" 2>/dev/null; do
        [ -e "$1" ] || [ -L "$1" ] || { echo "error 無法建立 $1"; exit 0; }
        if [ "$i" -ge "$w" ]; then echo "$2 $1"; exit 0; fi
        sleep 1
        i=$((i + 1))
    done
}
take "$lk" busy
mh=0
trap '[ "$mh" = 0 ] || rmdir "$ml" 2>/dev/null; rm -rf "$lk"' EXIT
trap 'exit 1' HUP INT TERM PIPE
chmod 700 "$lk"
take "$ml" editing
mh=1
if [ -e "$d/.wifi-macs.pending" ] || [ -L "$d/.wifi-macs.pending" ]; then echo pending; exit 0; fi
myu="$(id -u)"
safe() {
    o="$(stat -c '%u %g %a' "$1" 2>/dev/null)" || return 1
    set -- $o
    case "$1" in 0 | "$myu") ;; *) return 1 ;; esac
    [ $((0$3 & 02)) -eq 0 ] || return 1
    [ $((0$3 & 020)) -eq 0 ] || [ "$2" = 0 ]
}
[ ! -L "$d" ] && safe "$d" || { echo "error 設定資料夾 $d 不是管理員擁有，或其他帳號可寫"; exit 0; }
[ -f "$d/wifi-macs.csv" ] && [ ! -L "$d/wifi-macs.csv" ] && safe "$d/wifi-macs.csv" || { echo "error 讀不到 $d/wifi-macs.csv,或它不是一般檔案、不是管理員擁有、其他帳號可寫"; exit 0; }
if [ -e "$d/wifi-mode.conf" ] || [ -L "$d/wifi-mode.conf" ]; then
    safe "$d/wifi-mode.conf" && read_mode "$d/wifi-mode.conf" >/dev/null 2>&1 || { echo "error wifi-mode.conf 格式或權限不對"; exit 0; }
fi
cat "$d/wifi-macs.csv" > "$lk/snap" 2>/dev/null || { echo "error 讀不到 $d/wifi-macs.csv"; exit 0; }
chmod 600 "$lk/snap"
rmdir "$ml"
mh=0
echo "locked $(wc -c < "$lk/snap" | tr -d ' ')"
cat "$lk/snap"
echo __wifi-allow-end__
cat > /dev/null
SH
)"

LOCK_IN="" LOCK_OUT="" LOCK_PID=""
sync_release() {
    [ -z "$LOCK_IN" ] || exec {LOCK_IN}>&-
    [ -z "$LOCK_OUT" ] || exec {LOCK_OUT}<&-
    if [ "${1:-}" = kill ] && [ -n "$LOCK_PID" ]; then
        pkill -P "$LOCK_PID" 2>/dev/null || true
        kill "$LOCK_PID" 2>/dev/null || true
    fi
    [ -z "$LOCK_PID" ] || wait "$LOCK_PID" 2>/dev/null || true
    LOCK_IN="" LOCK_OUT="" LOCK_PID=""
}

notion_sync() {
    local tokfile="${CFG[NOTION_TOKEN_FILE]:-}" ds="${CFG[NOTION_DATA_SOURCE]:-}"
    [ -n "$tokfile" ] && [ -n "$ds" ] || { echo "設定檔 $CONF 沒有 NOTION_TOKEN_FILE、NOTION_DATA_SOURCE" >&2; return 1; }
    [ -r "$tokfile" ] || { echo "讀不到 Notion token 檔:$tokfile" >&2; return 1; }
    local lockw="${WIFI_ALLOW_LOCK_WAIT:-120}" st="" rc=0
    [[ "$lockw" =~ ^[0-9]+$ ]] || { echo "WIFI_ALLOW_LOCK_WAIT 要是數字" >&2; return 1; }
    coproc SYNC_LOCK { ssh "${SSH_OPTS[@]}" -- "$NAS" "$(printf 'set -eu\nd=%q w=%q\n' "$DIR" "$lockw")
$(declare -f read_mode)
$LOCK_SH" 2>&1 || true; printf '\n'; cat > /dev/null; }
    LOCK_PID="${SYNC_LOCK_PID:-}" LOCK_OUT="${SYNC_LOCK[0]:-}" LOCK_IN="${SYNC_LOCK[1]:-}"
    [ -z "$LOCK_OUT" ] || IFS= read -r -t $((lockw + 60)) st <&"$LOCK_OUT" || true
    case "$st" in
        locked\ *) ;;
        pending) echo "NAS 上的名單有還沒確認套用的修改(上次中途中斷，或重新啟動失敗),沒有同步 Notion。重跑上次的指令完成套用後再同步" >&2; sync_release; return 1 ;;
        busy\ *) echo "另一個 Notion 同步正在進行(鎖:${st#busy }),等了 $lockw 秒仍未結束。確定沒有人在同步時，在 NAS 上刪除這個資料夾再重跑" >&2; sync_release; return 1 ;;
        editing\ *) echo "另一個修改正在進行(鎖:${st#editing }),等了 $lockw 秒仍未結束，沒有同步 Notion。等對方完成後跑 sync-to-notion" >&2; sync_release; return 1 ;;
        error\ *) echo "NAS 上的同步失敗:${st#error }" >&2; sync_release; return 1 ;;
        *) echo "取得 NAS 上的同步鎖失敗:${st:-連不上 NAS}" >&2; sync_release kill; return 1 ;;
    esac
    local len="${st#locked }"
    [[ "$len" =~ ^[0-9]+$ ]] || { echo "NAS 回傳的名單長度不對:$len" >&2; sync_release kill; return 1; }
    local rw="${WIFI_ALLOW_READ_WAIT:-30}"
    [[ "$rw" =~ ^[0-9]+$ ]] || { echo "WIFI_ALLOW_READ_WAIT 要是數字" >&2; sync_release; return 1; }
    local rd rrc=0
    exec {rd}<&"$LOCK_OUT"
    (
        LC_ALL=C
        data="" end=""
        IFS= read -r -N "$len" -t "$rw" data <&"$rd" || exit 1
        [ "${#data}" -eq "$len" ] || exit 1
        IFS= read -r -t "$rw" end <&"$rd" || exit 1
        [ "$end" = __wifi-allow-end__ ] || exit 1
        printf '%s' "$data"
    ) > "$WORK/sync.csv" || rrc=$?
    exec {rd}<&-
    [ "$rrc" = 0 ] || { echo "從 NAS 讀到的名單不完整(傳送中斷?),沒有同步 Notion" >&2; sync_release kill; return 1; }
    (
        ORDER=() FILE="$WORK/sync.csv"
        NAME=() USER_OF=() CAT=()
        load
        render > "$WORK/entries" || exit 1
        printf '%s\n' "${#ORDER[@]}" > "$WORK/count" || exit 1
    ) || { sync_release; return 1; }
    ALLOW_REMOVED="$ALLOW_REMOVED" EXPECT="$(cat "$WORK/count")" NOTION_TOKEN_FILE="$tokfile" NOTION_DATA_SOURCE="$ds" NOTION_API="${CFG[NOTION_API]:-https://api.notion.com}" ENTRIES="$WORK/entries" python3 -I - <<'PY' || rc=$?
import json, os, re, stat, sys, time, urllib.error, urllib.request
VERSION = "2025-09-03"
WL = "Wi-Fi 白名單"
NEED = {"名稱": "title", "類別": "select", "MAC": "rich_text", "使用者": "rich_text", "Ethernet/Wi-Fi": "select", WL: "checkbox"}
tokfile = os.environ["NOTION_TOKEN_FILE"]
ds = os.environ["NOTION_DATA_SOURCE"]
api = os.environ["NOTION_API"].rstrip("/")
def fail(msg):
    print(f"錯誤:{msg}", file=sys.stderr)
    sys.exit(1)
if os.stat(tokfile).st_mode & 0o077:
    fail(f"Notion token 檔的權限要是 600:{tokfile}")
token = open(tokfile, encoding="utf-8").read().strip()
if not token:
    fail(f"Notion token 檔是空的:{tokfile}")
import csv
with open(os.environ["ENTRIES"], encoding="utf-8-sig", newline="") as f:
    reader = csv.reader(f, strict=True)
    next(reader)
    want = list(reader)
if not os.environ.get("EXPECT", "").isdigit() or len(want) != int(os.environ["EXPECT"]) or any(len(row) != 4 for row in want):
    fail("要同步的名單不完整，沒有寫入 Notion")
def call(method, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    for attempt in range(6):
        req = urllib.request.Request(api + path, data=data, method=method, headers={
            "Authorization": "Bearer " + token, "Notion-Version": VERSION, "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                return json.load(r)
        except urllib.error.HTTPError as e:
            if e.code in (429, 529) or (e.code >= 500 and method == "GET"):
                try:
                    wait = float(e.headers.get("Retry-After") or 2 ** attempt)
                except ValueError:
                    wait = 2 ** attempt
                time.sleep(min(wait, 60) if wait >= 0 else 0)
                continue
            detail = e.read().decode(errors="replace")[:300]
            fail(f"Notion API {method} {path.split('?')[0]} 回 {e.code}:{detail}")
        except (urllib.error.URLError, OSError) as e:
            fail(f"連不上 Notion API({api}):{e}")
    fail(f"Notion API {method} 重試多次仍失敗")
def norm(m):
    m = re.sub(r"[:.\-\s\\]", "", m or "").upper()
    return "-".join(m[i:i + 2] for i in range(0, 12, 2)) if re.fullmatch(r"[0-9A-F]{12}", m) else None
def text(prop):
    if not prop:
        return ""
    return "".join(t.get("plain_text") or t.get("text", {}).get("content", "") for t in prop.get(prop.get("type"), []) or [])
def sel(prop):
    return ((prop or {}).get("select") or {}).get("name", "")
def rt(s):
    return [{"type": "text", "text": {"content": s}}] if s else []
schema = call("GET", f"/v1/data_sources/{ds}").get("properties", {})
missing = [k for k, t in NEED.items() if schema.get(k, {}).get("type") != t]
if missing:
    fail("Notion 設備總表缺少欄位(或型別不對):" + "、".join(f"{k}({NEED[k]})" for k in missing))
pages, cursor = [], None
while True:
    body = {"page_size": 100}
    if cursor:
        body["start_cursor"] = cursor
    res = call("POST", f"/v1/data_sources/{ds}/query", body)
    pages += res.get("results", [])
    if not res.get("has_more"):
        break
    cursor = res.get("next_cursor")
by_mac = {}
for p in pages:
    m = norm(text(p["properties"].get("MAC")))
    if m:
        by_mac.setdefault(m, []).append(p)
listed = {w[0] for w in want}
drop = [p for p in pages if (p["properties"].get(WL) or {}).get("checkbox") and norm(text(p["properties"].get("MAC"))) not in listed]
if drop and (len(drop) > 3 or not want) and os.environ.get("ALLOW_REMOVED") != "1":
    for p in drop:
        print(f"  {text(p['properties'].get('MAC'))} {text(p['properties'].get('名稱'))}", file=sys.stderr)
    fail(f"會取消 {len(drop)} 列的「Wi-Fi 白名單」勾選(" + ("NAS 名單是空的" if not want else "超過 3 列") + "),沒有寫入 Notion。確定要取消就加 --allow-removed;否則先檢查 NAS 上的名單")
conflicts, created, updated, unchecked = [], 0, 0, 0
for mac, name, user, cat in want:
    rows = by_mac.get(mac, [])
    if len(rows) > 1:
        conflicts.append(f"{mac}:Notion 裡有 {len(rows)} 列同 MAC,沒有同步")
        continue
    if rows and sel(rows[0]["properties"].get("Ethernet/Wi-Fi")) == "Ethernet":
        conflicts.append(f"{mac}:Notion 裡同 MAC 的是 Ethernet(有線)網卡「{text(rows[0]['properties'].get('名稱'))}」,沒有同步")
        continue
    if not rows:
        props = {"名稱": {"title": rt(name)}, "MAC": {"rich_text": rt(mac)}, "使用者": {"rich_text": rt(user)},
                 "類別": {"select": {"name": cat or "個人裝置"}}, "Ethernet/Wi-Fi": {"select": {"name": "Wi-Fi"}}, WL: {"checkbox": True}}
        call("POST", "/v1/pages", {"parent": {"type": "data_source_id", "data_source_id": ds}, "properties": props})
        created += 1
        continue
    p = rows[0]
    pr = p["properties"]
    props = {}
    if text(pr.get("名稱")) != name:
        props["名稱"] = {"title": rt(name)}
    if text(pr.get("使用者")) != user:
        props["使用者"] = {"rich_text": rt(user)}
    if cat and sel(pr.get("類別")) != cat:
        props["類別"] = {"select": {"name": cat}}
    if sel(pr.get("Ethernet/Wi-Fi")) != "Wi-Fi":
        props["Ethernet/Wi-Fi"] = {"select": {"name": "Wi-Fi"}}
    if not (pr.get(WL) or {}).get("checkbox"):
        props[WL] = {"checkbox": True}
    if props:
        call("PATCH", f"/v1/pages/{p['id']}", {"properties": props})
        updated += 1
for p in pages:
    pr = p["properties"]
    if (pr.get(WL) or {}).get("checkbox") and norm(text(pr.get("MAC"))) not in listed:
        call("PATCH", f"/v1/pages/{p['id']}", {"properties": {WL: {"checkbox": False}}})
        unchecked += 1
print(f"Notion 已同步:新增 {created} 列、更新 {updated} 列、取消勾選 {unchecked} 列(名單共 {len(want)} 台)")
for c in conflicts:
    print("錯誤:" + c, file=sys.stderr)
sys.exit(1 if conflicts else 0)
PY
    sync_release
    return "$rc"
}

if [ "$CMD" = migrate ]; then
    target="$(dirname -- "$FILE")/wifi-macs.csv"
    [ ! -e "$target" ] && [ ! -L "$target" ] || die "$target 已存在"
    load_legacy
    FILE="$target"
elif [ "$CMD" = restore ] && ! (load) >/dev/null 2>&1; then
    [ "$ALLOW_REMOVED" = 1 ] || die "現行名單格式有誤，無法計算會移除幾台;確定要還原就加 --allow-removed"
elif [ "$CMD" != sync-to-notion ]; then
    load
fi
case "$CMD" in
    list)
        echo "模式:$MODE(共 ${#ORDER[@]} 台)"
        for m in ${ORDER[@]+"${ORDER[@]}"}; do printf '%s\t%s\t%s\t%s\n' "$m" "${NAME[$m]}" "${USER_OF[$m]}" "${CAT[$m]}"; done
        exit 0
        ;;
    sync-to-notion)
        [ ${#ARGS[@]} -eq 0 ] || die "sync-to-notion 不用其他參數:${ARGS[*]}"
        notion_sync
        exit $?
        ;;
    add)
        [ ${#ARGS[@]} -ge 2 ] && [ ${#ARGS[@]} -le 3 ] || die "add 要給 MAC、名稱，可以再加使用者(看 --help)"
        mac="$(norm_mac "${ARGS[0]}")" || die "MAC 不合法:${ARGS[0]}"
        name="$(clean_name "${ARGS[1]}")"
        [ "$name" != - ] || name=""
        usr="${ARGS[2]:-}"
        valid_user "$usr" || die "使用者不合法:$usr"
        if [ -n "${NAME[$mac]+x}" ]; then
            usr="${usr:-${USER_OF[$mac]}}"
            cat="${CATEGORY:-${CAT[$mac]}}"
        else
            ORDER+=("$mac")
            cat="${CATEGORY:-個人裝置}"
        fi
        NAME[$mac]="$name"
        [ "$usr" != - ] || usr=""
        USER_OF[$mac]="$usr"
        CAT[$mac]="$cat"
        ;;
    remove)
        [ ${#ARGS[@]} -eq 1 ] || die "remove 要給一個 MAC"
        mac="$(norm_mac "${ARGS[0]}")" || die "MAC 不合法:${ARGS[0]}"
        if [ -z "${NAME[$mac]+x}" ]; then
            echo "不在名單:$mac"
        else
            unset 'NAME[$mac]' 'USER_OF[$mac]' 'CAT[$mac]'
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
    restore)
        OLD=(${ORDER[@]+"${ORDER[@]}"})
        declare -A OLDNAME=()
        for m in ${OLD[@]+"${OLD[@]}"}; do OLDNAME[$m]="${NAME[$m]}"; done
        ssh "${SSH_OPTS[@]}" -n -- "$NAS" "
            $(declare -f read_mode)
            d=$(printf %q "$DIR/backup")
            f=\$d/${ARGS[0]}
            m=\$d/wifi-mode.conf.${ARGS[0]#wifi-macs.csv.}
            myu=\$(id -u) || exit 1
            [ -d \"\$d\" ] && [ -f \"\$f\" ] && [ -f \"\$m\" ] || exit 1
            for p in \"\$d\" \"\$f\" \"\$m\"; do
                [ ! -L \"\$p\" ] || exit 1
                o=\$(stat -c '%u %g %a' \"\$p\") || exit 1
                set -- \$o
                [ \"\$1\" = 0 ] || [ \"\$1\" = \"\$myu\" ] || exit 1
                [ \$((0\$3 & 02)) -eq 0 ] || exit 1
                [ \$((0\$3 & 020)) -eq 0 ] || [ \"\$2\" = 0 ] || exit 1
            done
            if [ -s \"\$m\" ]; then read_mode \"\$m\" || exit 1; else echo missing; fi
            cat \"\$f\"" > "$WORK/input" || die "讀不到 NAS 上的備份:${ARGS[0]}"
        current="$FILE"
        FILE="$WORK/backup"
        { IFS= read -r MODE; cat > "$FILE"; } < "$WORK/input"
        ORDER=() NAME=() USER_OF=() CAT=()
        load
        FILE="$current"
        removed=()
        for m in ${OLD[@]+"${OLD[@]}"}; do [ -n "${NAME[$m]+x}" ] || removed+=("$m ${OLDNAME[$m]}"); done
        if [ ${#ORDER[@]} -eq 0 ] && [ ${#removed[@]} -gt 0 ] && [ "$ALLOW_REMOVED" = 0 ]; then
            die "備份是 0 台，還原會清空名單(現有 ${#removed[@]} 台)。確定要清空就加 --allow-removed"
        fi
        if [ ${#removed[@]} -gt 3 ] && [ "$ALLOW_REMOVED" = 0 ]; then
            printf '錯誤:會移除 %s 台(超過 3 台):\n' "${#removed[@]}" >&2
            printf '  %s\n' "${removed[@]}" >&2
            die "確定要移除就加 --allow-removed"
        fi
        for r in ${removed[@]+"${removed[@]}"}; do echo "移除:$r"; done
        ;;
    import-csv)
        [ -n "$CSV" ] || die "import-csv 要給 --csv"
        [ -r "$CSV" ] || die "讀不到 --csv:$CSV"
        [ ${#ARGS[@]} -eq 0 ] || die "import-csv 不用其他參數:${ARGS[*]}"
        rows="$(csv_rows)" || exit 1
        NEW=()
        declare -A NEWNAME=() NEWUSER=() NEWCAT=()
        while IFS=$'\t' read -r raw name usr cat; do
            [ -n "$raw" ] || continue
            mac="$(norm_mac "$raw")" || die "MAC 不合法:$raw"
            if [ -n "${NEWNAME[$mac]+x}" ]; then
                [ "${NEWNAME[$mac]}|${NEWUSER[$mac]}|${NEWCAT[$mac]}" = "$name|$usr|$cat" ] || die "CSV 裡 MAC $mac 重複，而且內容不同(${NEWNAME[$mac]} / $name),請先修正"
                continue
            fi
            NEW+=("$mac")
            NEWNAME[$mac]="$name"
            NEWUSER[$mac]="$usr"
            NEWCAT[$mac]="$cat"
        done <<<"$rows"
        [ ${#NEW[@]} -gt 0 ] || die "CSV 裡沒有要匯入的裝置(0 台),沒有修改。檢查是不是匯出了別的檢視"
        removed=()
        for m in ${ORDER[@]+"${ORDER[@]}"}; do [ -n "${NEWNAME[$m]+x}" ] || removed+=("$m ${NAME[$m]}"); done
        if [ ${#removed[@]} -gt 3 ] && [ "$ALLOW_REMOVED" = 0 ]; then
            printf '錯誤:會移除 %s 台(超過 3 台):\n' "${#removed[@]}" >&2
            printf '  %s\n' "${removed[@]}" >&2
            die "確定要移除就加 --allow-removed;否則檢查 CSV 是不是匯出了別的檢視或少了列"
        fi
        for r in ${removed[@]+"${removed[@]}"}; do echo "移除:$r"; done
        ORDER=(${NEW[@]+"${NEW[@]}"})
        NAME=() USER_OF=() CAT=()
        for m in ${NEW[@]+"${NEW[@]}"}; do
            NAME[$m]="${NEWNAME[$m]}"
            USER_OF[$m]="${NEWUSER[$m]}"
            CAT[$m]="${NEWCAT[$m]}"
            [ "${NAME[$m]}" != - ] || NAME[$m]=""
            [ "${USER_OF[$m]}" != - ] || USER_OF[$m]=""
            [ "${CAT[$m]}" != - ] || CAT[$m]=""
        done
        ;;
esac

write_local() {
    local tmp
    tmp="$(mktemp "$2.XXXXXX")"
    if [ "$CMD" = migrate ] && [ "$2" = "$FILE" ]; then
        if ! cat "$1" > "$tmp" || ! ln "$tmp" "$2"; then
            rm -f "$tmp"
            die "無法建立 $2，不覆蓋已有的名單"
        fi
        rm -f "$tmp"
    else
        [ ! -e "$2" ] || cp -p "$2" "$tmp"
        cat "$1" > "$tmp"
        mv -f "$tmp" "$2"
    fi
}

printf 'WIFI_MAC_MODE=%s\n' "$MODE" > "$WORK/mode"
if [ "$CMD" = mode ]; then
    cp "$WORK/mode" "$WORK/new"
    unchanged=0
    [ "$MODE" != "$OLD_MODE" ] || unchanged=1
else
    render > "$WORK/new"
    unchanged=0
    if [ "$CMD" != restore ] && [ -f "$FILE" ] && cmp -s "$WORK/new" "$FILE"; then unchanged=1; fi
fi
if [ "$unchanged" = 1 ]; then
    rc=10
    [ -z "$SUM" ] || push 1 || rc=$?
    case "$rc" in
        10) echo "名單沒有變動" ;;
        0) echo "名單沒有變動，上次中斷的修改已重新套用" ;;
        *) exit 1 ;;
    esac
elif [ -z "$SUM" ]; then
    if [ "$CMD" = mode ]; then
        write_local "$WORK/new" "$MODE_FILE"
    else
        write_local "$WORK/new" "$FILE"
        [ "$CMD" != migrate ] || write_local "$WORK/mode" "$MODE_FILE"
    fi
    echo "已更新名單:$FILE(模式 $MODE,共 ${#ORDER[@]} 台)"
else
    push 0 || exit 1
    echo "已更新 NAS 上的名單(模式 $MODE,共 ${#ORDER[@]} 台)"
fi
[ -n "$SUM" ] || exit 0
if ! notion_sync; then
    echo "注意:NAS 上的名單已是最新，但 Notion 未同步。修好上面的問題後跑:bash radius/wifi-allow.sh sync-to-notion" >&2
fi
