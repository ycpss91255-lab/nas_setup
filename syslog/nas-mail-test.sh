#!/usr/bin/env bash
set -euo pipefail

NAS=""
TO=""
DRY=0
read -r -a SSH_CMD <<<"${SSH:-ssh}"
PYTHON="${NAS_PYTHON:-/usr/local/bin/python2.7}"

usage() {
    cat <<EOF
用法:[SSH="ssh <選項>"] $(basename "$0") --nas <SSH 目標> [--to <收件信箱>] [--dry-run]

讓 NAS 的「通知中心」寄一封測試信，效果和網頁上 通知中心 → 寄件者設定 → 電子郵件 →「傳送測試信」相同，
不用登入網頁，也不改任何設定。

  --nas <SSH 目標>   NAS 的 SSH 名稱(~/.ssh/config 的 Host)或 帳號@位址;帳號要在 administrators 群組
  --to <收件信箱>    收件者;不給就用通知中心已設定的第一個電子郵件收件者
  --dry-run          只檢查寄件者和收件者讀得到，不寄信
  -h, --help         顯示這段說明

寄件者用通知中心設定的電子郵件寄件者(有多個時用系統預設那個)。
結束碼:0 = NAS 已寄出(或 --dry-run 檢查通過);1 = NAS 回報失敗或設定讀不到;
       2 = 參數錯誤;3 = SSH 連不到 NAS。
「已寄出」代表 NAS 寄件成功，請到收件匣確認收到。
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --nas) NAS="${2:-}"; shift; [ $# -eq 0 ] || shift ;;
        --to)
            [ -n "${2:-}" ] || { echo "--to 要給收件信箱" >&2; exit 2; }
            TO="$2"; shift 2 ;;
        --dry-run) DRY=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "不認得的參數:$1" >&2; usage >&2; exit 2 ;;
    esac
done
[ -n "$NAS" ] || { echo "要給 --nas" >&2; usage >&2; exit 2; }
if [ -n "$TO" ] && ! [[ "$TO" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; then
    echo "收件信箱格式不對:$TO" >&2
    exit 2
fi

REMOTE_ARGS=()
[ -z "$TO" ] || REMOTE_ARGS+=(--to "$TO")
[ "$DRY" -eq 0 ] || REMOTE_ARGS+=(--dry-run)

set +e
OUT="$("${SSH_CMD[@]}" "$NAS" "$PYTHON" - "${REMOTE_ARGS[@]}" <<'PY'
import ctypes, json, os, pwd, sys, threading

args = sys.argv[1:]
to = args[args.index('--to') + 1] if '--to' in args else None
dry = '--dry-run' in args

L = ctypes.CDLL('/usr/local/lib/libqservice.so')
L.qs_io_create.restype = ctypes.c_void_p
L.qs_io_write.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t]
L.qs_io_size.argtypes = [ctypes.c_void_p]
L.qs_io_size.restype = ctypes.c_size_t
L.qs_io_read.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
L.qs_io_read.restype = ctypes.c_void_p
L.qs_io_free.argtypes = [ctypes.c_void_p]
L.qs_call.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_int, ctypes.c_int]

def say(*parts):
    os.write(1, (' '.join(parts) + '\n').encode('utf-8'))

def drain(fd, out):
    chunks = []
    while True:
        b = os.read(fd, 65536)
        if not b:
            break
        chunks.append(b)
    os.close(fd)
    out.append(b''.join(chunks))

def call(method, body):
    body = dict(body)
    body['__USER__'] = pwd.getpwuid(os.getuid()).pw_name
    body['__REMOTE__'] = '127.0.0.1'
    s = json.dumps(body).encode('utf-8')
    r, w = os.pipe()
    got = []
    t = threading.Thread(target=drain, args=(r, got))
    t.daemon = True
    t.start()
    saved = os.dup(1)
    os.dup2(w, 1)
    os.close(w)
    try:
        io = L.qs_io_create()
        L.qs_io_write(io, s, len(s))
        rc = L.qs_call(b'nc', method.encode('utf-8'), io, 180, 1)
        n = L.qs_io_size(io)
        p = L.qs_io_read(io, 0)
        direct = ctypes.string_at(p, n) if p and n else b''
        L.qs_io_free(io)
    finally:
        os.dup2(saved, 1)
        os.close(saved)
    t.join(200)
    raw = direct or (got[0] if got else b'')
    if rc != 0:
        return None
    text = raw.decode('utf-8', 'replace').replace('\r\n', '\n')
    body = text.split('\n\n', 1)[1] if '\n\n' in text else text
    try:
        return json.loads(body)
    except ValueError:
        return None

def pick(resp, key):
    items = [x for x in (resp or {}).get('data') or [] if x.get('status') == 1 and x.get(key)]
    items.sort(key=lambda x: not x.get('system'))
    return items[0] if items else None

sender = pick(call('get_channel_sender', {'type': 1}), 'email')
if not sender:
    say('ERROR no-sender')
    sys.exit(0)
say('SENDER', sender.get('alias') or sender['email'])
if not to:
    rcv = pick(call('get_channel_receiver', {'type': 1}), 'email')
    if not rcv:
        say('ERROR no-receiver')
        sys.exit(0)
    to = rcv['email']
say('TO', to)
if dry:
    say('CHECKED')
    sys.exit(0)
res = call('add_channel_sender_mail_test', {'sender': {'id': sender['id']}, 'receiver': {'email': to}, 'language': 'TCH'})
if res is None:
    say('ERROR no-response')
    sys.exit(0)
say('RESULT', str(res.get('status')), str(res.get('error', '')))
PY
)"
RC=$?
set -e
if [ "$RC" -eq 255 ]; then
    echo "失敗:SSH 連不到 $NAS" >&2
    exit 3
fi

SENDER="" RCPT="" RESULT="" ERRCODE="" ERR="" CHECKED=0
while read -r key a b; do
    case "$key" in
        SENDER) SENDER="$a" ;;
        TO) RCPT="$a" ;;
        RESULT) RESULT="$a"; ERRCODE="${b:-}" ;;
        ERROR) ERR="$a" ;;
        CHECKED) CHECKED=1 ;;
    esac
done <<<"$OUT"

[ -z "$SENDER" ] || echo "寄件者:$SENDER"
[ -z "$RCPT" ] || echo "收件者:$RCPT"
case "$ERR" in
    no-sender) echo "失敗:通知中心沒有啟用中的電子郵件寄件者" >&2; exit 1 ;;
    no-receiver) echo "失敗:通知中心沒有電子郵件收件者，用 --to 指定" >&2; exit 1 ;;
    ?*) echo "失敗:NAS 沒有回應($ERR)" >&2; exit 1 ;;
esac
if [ "$DRY" -eq 1 ] && [ "$CHECKED" -eq 1 ]; then
    echo "檢查通過(--dry-run,沒有寄出)"
    exit 0
fi
if [ "$RESULT" = 200 ]; then
    echo "成功:NAS 已寄出測試信給 $RCPT,請到收件匣確認"
    exit 0
fi
if [ -n "$RESULT" ]; then
    echo "失敗:NAS 回報狀態 $RESULT${ERRCODE:+(錯誤碼 $ERRCODE)},到 通知中心 → 寄件者設定 檢查電子郵件設定" >&2
else
    echo "失敗:沒有拿到 NAS 的結果(SSH 結束碼 $RC)" >&2
fi
exit 1
