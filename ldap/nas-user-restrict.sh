#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
把一個 NAS(QTS)使用者的應用程式權限全部關閉,可選擇刪除他在 NAS 上的家目錄。
在管理用電腦上執行,用 ssh 連到 NAS,在 NAS 上登入一次後用 qcli_users 修改。

用法:
  bash nas-user-restrict.sh --nas SSH名稱 [--remove-home] <使用者>

  --nas NAME      NAS 的 ssh 設定名稱(必填)
  --remove-home   列出 /share/homes/<使用者> 的內容,確認後刪除
  -h, --help      顯示這份說明

執行時在終端機依序輸入:
  NAS 帳號 [ycpss91255]:  直接按 Enter 用預設帳號
  NAS 密碼:               輸入時不顯示
  兩步驟驗證碼:            輸入時會顯示;帳號沒開兩步驟驗證就直接按 Enter

關閉的權限:AFP、FTP、SAMBA、WEBDAV、Qsync、Music Station、Multimedia Station、
Photo Station、Download Station、Video Station、File Station(WFM)。
改完會讀回來,任何一項不是 0 就回傳失敗。可以重複執行。
--remove-home 要用和 ssh 登入相同的 NAS 帳號,刪除時用同一組密碼給 sudo。
結束時登出 NAS。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }

NAS=""; TARGET=""; REMOVE=0; DEFAULT_ACCOUNT=ycpss91255; have_target=0
while [ $# -gt 0 ]; do
    case "$1" in
        --nas)         [ $# -ge 2 ] || die "--nas 後面要接 ssh 名稱"; NAS="$2"; shift 2 ;;
        --remove-home) REMOVE=1; shift ;;
        -h|--help)     usage 0 ;;
        --)            shift; [ $# -eq 1 ] || die "只能指定一個使用者"; TARGET="$1"; have_target=1; shift ;;
        -*)            die "不認得的參數:$1(請看 --help)" ;;
        *)             [ "$have_target" -eq 0 ] || die "只能指定一個使用者"; TARGET="$1"; have_target=1; shift ;;
    esac
done

valid_name() { [[ "$1" =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*$ ]] && [ "$1" != . ] && [ "$1" != .. ] && [ ${#1} -le 64 ]; }

[ -n "$NAS" ] || die "要給 --nas <NAS 的 ssh 設定名稱>,例如 --nas nas-admin(請看 --help)"
[[ "$NAS" =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]] || die "--nas 名稱不正確:$NAS"
[ "$have_target" -eq 1 ] || die "要指定使用者(請看 --help)"
valid_name "$TARGET" || die "使用者名稱不正確:$TARGET(只能用英數字 . _ -,不能 - 開頭)"

{ exec 3<>/dev/tty; } 2>/dev/null || die "需要互動式終端機輸入密碼"
printf 'NAS 帳號 [%s]:' "$DEFAULT_ACCOUNT" >&3
IFS= read -r ACCOUNT <&3 || true
ACCOUNT="${ACCOUNT:-$DEFAULT_ACCOUNT}"
valid_name "$ACCOUNT" || die "NAS 帳號不正確:$ACCOUNT"
printf 'NAS 密碼:' >&3
IFS= read -rs PW <&3 || true
printf '\n' >&3
[ -n "$PW" ] || die "密碼是空的"
[[ "$PW" != *$'\n'* ]] || die "密碼不能有換行"
printf '兩步驟驗證碼:' >&3
IFS= read -r OTP <&3 || true
[ -z "$OTP" ] || [[ "$OTP" =~ ^[0-9]{4,10}$ ]] || die "兩步驟驗證碼只能是數字"

read -r -d '' REMOTE <<'EOF' || true
set -uf
U="$1"; RM="$2"; ACC="$3"
FIELDS="AFP FTP SAMBA WEBDAV Qsync MUSIC_STATION MULTIMEDIA_STATION PHOTO_STATION DOWNLOAD_STATION VIDEO_STATION WFM"
OTP_KEY=security_code
HOMES=/share/homes
SID=""; PW=""; OTP=""
die() { echo "錯誤:$*"; exit 1; }
logout() {
    [ -n "$SID" ] || return 0
    qcli_admin -o "logoutsid=$SID" >/dev/null 2>&1 || true
    printf 'logout=1&del_client=1&user=%s&sid=%s' "$ACC" "$SID" | curl -sk --max-time 10 --data @- "$WEB/cgi-bin/authLogout.cgi" >/dev/null 2>&1 || true
    echo "==> 已登出 NAS"
}
trap logout EXIT
xml_field() {
    local v
    v="$(printf '%s\n' "$1" | sed -n "s/.*<$2>\(.*\)<\/$2>.*/\1/p" | head -n1)"
    v="${v#<![CDATA[}"; printf '%s' "${v%]]>}"
}
IFS= read -r PW || die "沒有收到密碼"
IFS= read -r OTP || OTP=""
if [ "$RM" = 1 ]; then
    me="$(id -un)"
    [ "$me" = "$ACC" ] || die "--remove-home 要用和 ssh 相同的帳號登入(ssh 是 ${me},輸入的是 ${ACC});sudo 只認 ssh 帳號的密碼"
fi
for c in curl base64 qcli_users qcli_admin; do command -v "$c" >/dev/null 2>&1 || die "NAS 上找不到 $c"; done
[ "$RM" = 0 ] || command -v sudo >/dev/null 2>&1 || die "NAS 上找不到 sudo"
PORT="$(getcfg Stunnel Port -d 443 2>/dev/null || echo 443)"
[[ "$PORT" =~ ^[0-9]+$ ]] || PORT=443
WEB="https://127.0.0.1:$PORT"
B64="$(printf '%s' "$PW" | base64 | tr -d '\n' | sed 's/+/%2B/g; s#/#%2F#g; s/=/%3D/g')"
resp="$( { printf 'user=%s&pwd=%s&remme=0&serviceKey=1' "$ACC" "$B64"; [ -z "$OTP" ] || printf '&%s=%s' "$OTP_KEY" "$OTP"; } | curl -sk --max-time 20 --data @- "$WEB/cgi-bin/authLogin.cgi" || true)"
B64=""; OTP=""
[ -n "$resp" ] || die "連不到 NAS 的登入服務($WEB)"
[[ "$resp" == *"<authPassed>"* ]] || die "NAS 登入服務的回應不是預期的格式($WEB),沒有改任何設定"
if [ "$(xml_field "$resp" authPassed)" != 1 ]; then
    if [ "$(xml_field "$resp" need_2sv)" = 1 ] || [ "$(xml_field "$resp" need_2_step_verification)" = 1 ]; then
        die "${ACC} 開了兩步驟驗證,驗證碼沒輸入、錯誤或已過期,登入 NAS 失敗"
    fi
    die "登入 NAS 失敗(${ACC}),帳號或密碼錯誤"
fi
SID="$(xml_field "$resp" authSid)"
[[ "$SID" =~ ^[A-Za-z0-9]+$ ]] || { SID=""; die "NAS 沒有回傳 session"; }
echo "==> 已登入 NAS(${ACC})"
[ "$(xml_field "$resp" isAdmin)" = 1 ] || die "${ACC} 不是 NAS 管理員"
args=""
for f in $FIELDS; do args="$args $f=0"; done
echo "==> 關閉 ${U} 的應用程式權限"
out="$(qcli_users -K "username=$U" $args "sid=$SID" 2>&1)"; rc=$?
[ -z "$out" ] || printf '%s\n' "$out"
[ "$rc" -eq 0 ] || die "qcli_users -K 失敗(結束碼 $rc)"
out="$(qcli_users -k "username=$U" "sid=$SID" 2>&1)"; rc=$?
echo "==> 讀回 ${U} 的應用程式權限:"
printf '%s\n' "$out"
[ "$rc" -eq 0 ] || die "qcli_users -k 失敗(結束碼 $rc)"
[ -n "$out" ] || die "讀回是空的,無法確認"
vals=""
prev=""
while IFS= read -r line; do
    set -- $prev
    hs="$*"; n=$#; known=0
    for h in "$@"; do case " $FIELDS " in *" $h "*) known=$((known + 1)) ;; esac; done
    set -- $line
    if [ "$known" -ge 2 ] && [ "$#" -eq "$n" ]; then
        for h in $hs; do
            case " $FIELDS " in *" $h "*) vals="$vals $h=$1" ;; esac
            shift
        done
    fi
    for f in $FIELDS; do
        re="(^|[^A-Za-z_])${f}[[:space:]]*[:=][[:space:]]*([0-9]+)([^0-9]|$)"
        if [[ "$line" =~ $re ]]; then vals="$vals $f=${BASH_REMATCH[2]}"; fi
    done
    prev="$line"
done <<< "$out"
bad=""
for f in $FIELDS; do
    v=""
    for kv in $vals; do [ "${kv%%=*}" != "$f" ] || v="${kv#*=}"; done
    if [ -z "$v" ]; then bad="$bad ${f}(讀不到)"; elif [ "$v" != 0 ]; then bad="$bad ${f}=${v}"; fi
done
[ -z "$bad" ] || die "${U} 還有權限沒關閉或無法確認:${bad}"
echo "==> ${U} 的應用程式權限都已關閉"
[ "$RM" = 1 ] || exit 0
S() { printf '%s\n' "$PW" | sudo -S -p '' "$@"; }
S true >/dev/null 2>&1 || die "sudo 失敗(密碼錯誤或 ${ACC} 不能用 sudo)"
H="$HOMES/$U"
if ! S test -e "$H" && ! S test -L "$H"; then echo "==> ${U} 沒有家目錄(${H}),不用刪"; exit 0; fi
! S test -L "$H" || die "${H} 是連結,不處理"
base="$(readlink -f "$HOMES")"
real="$(S readlink -f "$H")"
[ -n "$base" ] && [ "$real" = "$base/$U" ] || die "${H} 的實際位置(${real})不在 ${base} 底下,不處理"
S test -d "$real" || die "${H} 不是目錄,不處理"
echo "==> ${H}(${real})的內容:"
S ls -la "$real"
echo "@@ASK_DELETE@@"
IFS= read -r ans || ans=n
if [ "$ans" != y ]; then echo "==> 沒有刪除 ${H}"; exit 0; fi
S rm -rf -- "$real" || die "刪除 ${real} 失敗"
! S test -e "$real" || die "${real} 還在,刪除失敗"
echo "==> 已刪除 ${H}"
EOF

sq() { printf "'%s'" "${1//\'/\'\\\'\'}"; }
RCMD="bash -c $(sq "$REMOTE") nas-user-restrict $(sq "$TARGET") $REMOVE $(sq "$ACCOUNT")"

D="$(mktemp -d)"
trap 'rm -rf "$D"' EXIT
trap '' PIPE
mkfifo -m 600 "$D/in" "$D/out"
ssh -T "$NAS" "$RCMD" <"$D/in" >"$D/out" 2>&1 &
pid=$!
exec 6>"$D/in" 5<"$D/out"
printf '%s\n%s\n' "$PW" "$OTP" >&6 || true
PW=""; OTP=""
while IFS= read -r line <&5; do
    if [ "$line" = "@@ASK_DELETE@@" ]; then
        printf '確定刪除? [y/N] ' >&3
        IFS= read -r a <&3 || a=""
        if [ "${a,,}" = y ]; then printf 'y\n' >&6 || true; else printf 'n\n' >&6 || true; fi
    else
        printf '%s\n' "$line"
    fi
done
exec 6>&- 5<&- 3>&-
rc=0
wait "$pid" || rc=$?
exit "$rc"
