#!/usr/bin/env bash
set -euo pipefail

STEPS=(hostname admin tailscale timesync apthold uid ldapca ldap desktop homes sessionkey folders engine rootless docker syslog hostaudit servermode noise mdns monitor portpolicy reboot gpu-exporter cleanup verify)

usage() {
    cat <<'TXT'
新機器一鍵上線:從管理用電腦登入新機器,依序執行每一步的腳本,最後驗證。
任何一步失敗就停下,說明怎麼從那一步接著做。也可以轉換已經上線的機器(例如改成 jump 類別),
每一步都可以重複執行。

用法(在管理用電腦上):
  bash onboard.sh --config onboard.conf --host ADDR --class CLASS --name HOSTNAME [選項]
列出類別的步驟與資料夾(給 new-host.sh 用,不連線):
  bash onboard.sh info --config onboard.conf --class CLASS [--merge-to-ldap LIST]
在目標機器上直接執行(已經把 repo 放到機器上時):
  sudo bash onboard.sh here --config onboard.conf --class CLASS --name HOSTNAME [選項]

  --config FILE        站點設定檔(不進 repo,格式見 onboard.conf.example)
  --host ADDR          目標機器的 IP 或 ssh 設定名稱
  --login USER         第一次登入用的帳號,預設用 SESSION_USER，沒設定時用 ADMIN_USER
                       重新上線可給 ADMIN_USER 的值，先用 ssh-add 載入金鑰。此帳號會保留，密碼只給 sudo。
                       若已設定 SESSION_USER，從 reboot 起確認其金鑰可登入並改用該帳號。跳過 reboot 時從 cleanup 起切換。
                       (全新機器還沒有管理帳號時,用安裝系統時建立的帳號)
  --class CLASS        機器類別,對應設定檔的 CLASS_<類別>_* 值
  --name HOSTNAME      主機名稱
  --skip LIST          跳過的步驟,逗號分隔
  --from STEP          從這一步開始
  --until STEP         做到這一步為止
  --bind-pw-file FILE  LDAP 查詢帳號的密碼檔(600);沒給就在 ldap 那一步當場輸入
  --nas-pw-file FILE   NAS 管理員(NAS_NFS_ADMIN)的密碼檔(600);沒給就當場輸入
  --login-pw-file FILE (遠端)--login 帳號的密碼檔(600):一般安裝帳號的 ssh 用它登入(只試一次),那一段的 sudo 也用它;沒給就當場輸入
  --admin-pw-file FILE 管理帳號的密碼檔(600):admin 那一步帳號還沒有密碼時用它設定,
                       用管理帳號登入那一段的 sudo 也用它。此檔優先於 ADMIN_PW_NAS。
                       有 --login-pw-file 且要做 admin 時，可用 NAS_SSH 在 NAS 計算 ADMIN_PW_NAS 的雜湊
  --session-pw-file FILE 個人管理帳號的 sudo 密碼檔(600，不能放在 repo 裡)，沒給就當場輸入
  --session-pubkey FILE (here)個人管理帳號的公鑰檔
  --merge-to-ldap LIST 和 LDAP 帳號同名、要併入 LDAP 的本機帳號(這時 ldap 改在 uid 前面做)
  --pubkey FILE        (here)管理帳號的公鑰檔,預設是設定檔的 ADMIN_PUBKEY
  --ldap-ca FILE       (here)LDAP CA 憑證,預設是設定檔的 LDAP_CA
  --port-policy DIR    (here)對外 port 限制的設定資料夾,預設是設定檔的 PORT_POLICY;PORT_POLICY 空白時不套用
  --stage DIR          (here)預先下載的檔案:node-exporter.tar、gpu/、rootless/
                       (遠端)只用 DIR/rootless:docker-ce-rootless-extras_*.deb,帶到目標機器
  --no-nfs-allow       不在 folders 之前改 NAS 的 NFS 允許名單(new-host.sh 已經一次處理好)
  --one-session        reboot 之前用一個 SSH 連線、sudo 只問一次:hostname、admin 在連線裡做,之後在目標機器的 systemd 暫時服務裡跑,
                       記錄在目標機器的 /var/log/onboard/;連線中斷(換 IP、安裝帳號被登出)時,
                       改用 SESSION_USER（沒設定時用 ADMIN_USER）的 key 重新連線接著看進度。沒給 --bind-pw-file 時 sudo 之後先問 LDAP 查詢帳號密碼
  --hostkey-fp FP      (遠端)第一次連線前掃描主機金鑰,和這個指紋(SHA256:...)比對;不符就停下,不登入。
                       相符時用 ssh 設定的別名寫進 known_hosts。沒給時由 ssh 顯示指紋並詢問
  --connect-ip IP      (--one-session)這次從這個 IP 連線(主機還沒換到保留的 IP 時)
  --host-key-alias A   (--one-session)和 --connect-ip 一起用的主機金鑰別名
  --renew-to IP        (--one-session)在 folders 之前讓 --renew-mac 那張網卡重新取得 IP,等它換到這個 IP
  --renew-mac MAC      (--one-session)要換 IP 的網卡 MAC
  --renew-wait SEC     (--one-session)最多等幾秒換到 --renew-to,預設 180
  --reboot auto|manual 需要重開機時自動重開一次或手動處理，預設 manual
  --reboot-wait SEC    等待重開機的秒數，預設 600
  --remove-account USER 上線最後(cleanup,在 verify 前)刪掉安裝系統時建立的這個本機帳號,連同家目錄。
                       遠端模式先做完其他步驟,從這台電腦確認 SESSION_USER（沒設定時用 ADMIN_USER）能用 key 登入，再用同一帳號登入,
                       在主機上確認 LDAP_CHECK_USER 用 getent 查得到、結束這個帳號的程序後 userdel -r;
                       任何一項沒過就停下,不刪。沒給時 cleanup 不用做;--skip cleanup 跳過
  --stop-without-docker (--one-session)在第一個需要 docker 的步驟前檢查,沒有就停下,結束碼 3
                        需要 docker 的步驟有 rootless(ROOTLESS=yes,預設)和 monitor
  --dry-run            只列出會執行的步驟
  -h, --help           顯示這份說明

結束碼:0 = 完成且驗證通過,2 = 步驟都完成但驗證有問題,3 = 主機沒有 docker,停在 rootless 或 monitor 前(--stop-without-docker),
        4 = 請重開機後從 reboot 續跑，5 = here 已排定重開機，其他 = 某一步失敗

步驟:hostname admin tailscale timesync apthold uid ldapca ldap desktop homes sessionkey folders engine rootless docker syslog hostaudit servermode noise mdns monitor portpolicy reboot gpu-exporter cleanup verify
遠端模式做到 folders 時,先在這台電腦用 ldap/nas-nfs-access.sh 把目標 IP 加進 NAS 的 NFS 允許名單
(設定檔要有 NAS_NFS_ADMIN)。
monitor 與 gpu-exporter 需要的映像檔、檔案在這台電腦下載(固定版本),再複製到目標機器,目標機器不用連外。
密碼不放在命令列:sudo 由 sudo 自己問,查詢帳號密碼用檔案或當場輸入。
TXT
    exit "${1:-1}"
}

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }

SELF="$(readlink -f "${BASH_SOURCE[0]}")"
ROOT="${ONBOARD_ROOT:-$(dirname "$(dirname "$SELF")")}"
MODE=remote; CONFIG=""; HOST=""; LOGIN=""; CLASS=""; NAME=""; SKIP_ARG=""; FROM=""; UNTIL=""
REBOOT_MODE=manual; REBOOT_WAIT=600; REBOOTED=0
BIND_FILE=""; NAS_PW_FILE=""; TARGET_IP=""; MERGE=""; PUBKEY=""; LDAPCA=""; PORTS=""; CONFIRM_LATER=0; STAGE=""; NO_NFS=0; ONE=0; IN_UNIT=0; SESSION_ID=""; CONNECT_IP=""; KEY_ALIAS=""; RENEW_TO=""; RENEW_MAC=""; RENEW_WAIT=180; STOP_NO_DOCKER=0; HOSTKEY_FP=""; LOGIN_PW=""; ADMIN_PW=""; REMOVE=""; KEYOK=0; HK_OPTS=(); SECRETS_STDIN=0; SIN=""
RDEV=""; RENEW_CMD=(); FOLLOW_RC=0; FG=0; SECRETS=""; LOGF=""; RCF=""; UNIT_ARGS=(); DRY=0; WORK=""; IDENT=""; PHASE_DIR=""; PHASE_TARGET=""; SSH_OPTS=()
SESSION_USER=""; SESSION_PW=""; SESSION_PUBKEY=""
declare -A C=()
FOLDERS_CONF="/etc/nas-folders.conf"
ROOTLESS_MARK="/usr/local/sbin/lab-rootless-docker"

cleanup() { [ -z "$WORK" ] || rm -rf "$WORK"; [ -z "${SECRETS:-}" ] || rm -rf "$SECRETS"; [ -z "${SIN:-}" ] || rm -rf "$SIN"; }
trap cleanup EXIT

parse() {
    case "${1:-}" in here|info) MODE="$1"; shift ;; esac
    while [ $# -gt 0 ]; do
        case "$1" in
            --rebooted|--bind-pw-file|--one-session|--in-unit|--hostkey-fp|--login-pw-file|--admin-pw-file|--session-pw-file|--admin-key-checked|--secrets-stdin) ;;
            --*) UNIT_ARGS+=("$1"); case "$1" in --confirm-later|--no-nfs-allow|--dry-run|--stop-without-docker|-h|--help) ;; *) UNIT_ARGS+=("${2:-}") ;; esac ;;
        esac
        case "$1" in
            --config)        CONFIG="${2:?}"; shift 2 ;;
            --host)          HOST="${2:?}"; shift 2 ;;
            --login)         LOGIN="${2:?}"; shift 2 ;;
            --class)         CLASS="${2:?}"; shift 2 ;;
            --name)          NAME="${2:?}"; shift 2 ;;
            --skip)          SKIP_ARG="${SKIP_ARG:+${SKIP_ARG},}${2:-}"; shift 2 ;;
            --from)          FROM="${2:?}"; shift 2 ;;
            --until)         UNTIL="${2:?}"; shift 2 ;;
            --bind-pw-file)  BIND_FILE="${2:?}"; shift 2 ;;
            --nas-pw-file)   NAS_PW_FILE="${2:?}"; shift 2 ;;
            --login-pw-file) LOGIN_PW="${2:?}"; shift 2 ;;
            --remove-account) REMOVE="${2:?}"; shift 2 ;;
            --admin-key-checked) KEYOK=1; shift ;;
            --secrets-stdin) SECRETS_STDIN=1; shift ;;
            --session-pw-file) SESSION_PW="${2:?}"; shift 2 ;;
            --session-pubkey) SESSION_PUBKEY="${2:?}"; shift 2 ;;
            --admin-pw-file) ADMIN_PW="${2:?}"; shift 2 ;;
            --merge-to-ldap) MERGE="${2:?}"; shift 2 ;;
            --pubkey)        PUBKEY="${2:?}"; shift 2 ;;
            --ldap-ca)       LDAPCA="${2:?}"; shift 2 ;;
            --confirm-later) CONFIRM_LATER=1; shift ;;
            --port-policy)   PORTS="${2:?}"; shift 2 ;;
            --stage)         STAGE="${2:?}"; shift 2 ;;
            --no-nfs-allow)  NO_NFS=1; shift ;;
            --one-session)   ONE=1; shift ;;
            --in-unit)       IN_UNIT=1; shift ;;
            --session-id)    SESSION_ID="${2:?}"; shift 2 ;;
            --connect-ip)    CONNECT_IP="${2:?}"; shift 2 ;;
            --host-key-alias) KEY_ALIAS="${2:?}"; shift 2 ;;
            --hostkey-fp)    HOSTKEY_FP="${2:?}"; shift 2 ;;
            --renew-to)      RENEW_TO="${2:?}"; shift 2 ;;
            --renew-mac)     RENEW_MAC="${2:?}"; shift 2 ;;
            --reboot)        REBOOT_MODE="${2:?--reboot 要給值}"; shift 2 ;;
            --reboot-wait)   REBOOT_WAIT="${2:?--reboot-wait 要給值}"; shift 2 ;;
            --rebooted)      REBOOTED=1; shift ;;
            --renew-wait)    RENEW_WAIT="${2:?}"; shift 2 ;;
            --stop-without-docker) STOP_NO_DOCKER=1; shift ;;
            --dry-run)       DRY=1; shift ;;
            -h|--help)       usage 0 ;;
            *)               die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
}

load_config() {
    [[ "$REBOOT_MODE" = auto || "$REBOOT_MODE" = manual ]] || die "--reboot 要給 auto 或 manual"
    [[ "$REBOOT_WAIT" =~ ^[0-9]{1,6}$ ]] || die "--reboot-wait 要是秒數"
    [ -r "$CONFIG" ] || die "讀不到設定檔:${CONFIG:-<沒給 --config>}"
    local line n=0 re='^([A-Z][A-Z0-9_]*|CLASS_[a-z0-9]+_[A-Z][A-Z_]*)=([A-Za-z0-9._@:/,~ +%-]*)$'
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n+1))
        [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
        [[ "$line" =~ $re ]] || die "設定檔第 ${n} 行格式不對(只能是 KEY=值,值不能有引號、\$、;):$line"
        C["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
    done < "$CONFIG"
    local k
    for k in NAS LDAP_DOMAIN SUBNET ADMIN_USER ADMIN_PUBKEY; do [ -n "${C[$k]:-}" ] || die "設定檔缺少 $k"; done
    if [ -n "${C[ADMIN_PW_NAS]:-}" ]; then
        [[ "${C[ADMIN_PW_NAS]}" =~ ^/[A-Za-z0-9._/-]+$ ]] || die "ADMIN_PW_NAS 要是 NAS 上的絕對路徑"
        [[ "${C[NAS_SSH]:-}" =~ ^[A-Za-z0-9_][A-Za-z0-9._@-]*$ ]] || die "設定 ADMIN_PW_NAS 時要有有效的 NAS_SSH"
    fi
    SESSION_USER="$(cfg SESSION_USER)"
    if [ -n "$SESSION_USER" ]; then
        [ "$LOGIN" != "$SESSION_USER" ] || die "--login 和 SESSION_USER 同名，安裝帳號請另外取名"
        [[ "$SESSION_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "SESSION_USER 不合規則：$SESSION_USER"
        [ "$SESSION_USER" != "$(cfg ADMIN_USER)" ] || die "SESSION_USER 不能和 ADMIN_USER 相同"
        [ -n "$(cfg SSH_IDENTITY)" ] || die "設定 SESSION_USER 時要給 SSH_IDENTITY，指向個人管理帳號的私鑰"
    fi
    [ -n "$CLASS" ] || die "要給 --class"
    [[ "$CLASS" =~ ^[a-z0-9]+$ ]] && [ -n "${C[CLASS_${CLASS}_ALLOW]:-}" ] || die "設定檔沒有類別 ${CLASS}(CLASS_${CLASS}_ALLOW)"
    [ -n "${C[CLASS_${CLASS}_SUDO]:-}" ] || die "設定檔缺少 CLASS_${CLASS}_SUDO(不給 sudo 就寫 none)"
    [ "$MODE" = info ] || [[ "$NAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || die "--name 不合規則:${NAME:-<空白>}"
    [ -z "$MERGE" ] || [[ "$MERGE" =~ ^[A-Za-z0-9._,-]+$ ]] || die "--merge-to-ldap 不合規則:$MERGE"
    [[ ",${MERGE,,}," != *",$(cfg ADMIN_USER | tr "[:upper:]" "[:lower:]"),"* ]] || die "--merge-to-ldap 不能包含管理帳號 $(cfg ADMIN_USER)"
    [ -z "$MERGE" ] || merge_order
    if [ -n "$REMOVE" ]; then
        [[ "$REMOVE" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "--remove-account 不合規則:$REMOVE"
        [ "$REMOVE" != root ] && [ "$REMOVE" != "$(cfg ADMIN_USER)" ] || die "--remove-account 不能是 root 或管理帳號:$REMOVE"
    fi
    case "$(cls DOCKER remove)" in
        remove|skip) ;;
        install) die "CLASS_${CLASS}_DOCKER=install 不再提供:LDAP 帳號改用 rootless docker(#64),改成 remove 或拿掉這行" ;;
        *) die "CLASS_${CLASS}_DOCKER 只能是 remove、skip" ;;
    esac
    case "$(cls ROOTLESS yes)" in yes|no) ;; *) die "CLASS_${CLASS}_ROOTLESS 只能是 yes、no" ;; esac
    [ -z "$(cls OFFLINE_DAYS)" ] || { [[ "$(cls OFFLINE_DAYS)" =~ ^(0|[1-9][0-9]{0,4})$ ]] && [ "$(cls OFFLINE_DAYS)" -le 24855 ]; } \
        || die "CLASS_${CLASS}_OFFLINE_DAYS 要是 0 到 24855 的整數，不能有前導零(0 = 不過期)"
    check_wifi_group
    check_ldap_ca
}

ldap_ca_file() { if [ -n "$LDAPCA" ]; then printf '%s' "$LDAPCA"; elif [ -n "$(cfg LDAP_CA)" ]; then home_path "$(cfg LDAP_CA)"; fi; }

check_ldap_ca() {
    [ -n "$(cfg LDAP_CA)" ] || [ -n "$LDAPCA" ] || return 0
    case "$(cfg TLS_REQCERT)" in demand|hard) ;; *) die "有 LDAP_CA 時 TLS_REQCERT 要是 demand 或 hard(現在是 $(cfg TLS_REQCERT allow))" ;; esac
    [ -r "$(ldap_ca_file)" ] || die "讀不到 LDAP_CA:$(ldap_ca_file)"
}

check_wifi_group() {
    local w e k g
    w="$(cfg WIFI_GROUP lab-wifi)"; e="$(cfg EVERYONE_GROUP "Domain Users")"
    for k in "${!C[@]}"; do
        [[ "$k" =~ ^CLASS_[a-z0-9]+_(ALLOW|SUDO)$ ]] || continue
        IFS=',' read -ra _wg <<< "${C[$k]}"
        for g in "${_wg[@]}"; do
            g="${g#"${g%%[![:space:]]*}"}"; g="${g%"${g##*[![:space:]]}"}"
            [ "${g,,}" != "${w,,}" ] || die "${k} 含 Wi-Fi 群組 ${w}。Wi-Fi 群組只給無線登入，不能放進主機登入或 sudo 的群組"
            [ -z "$e" ] || [ "${g,,}" != "${e,,}" ] || die "${k} 含所有 LDAP 帳號都有的群組 ${e}(只在 Wi-Fi 群組的人也會有)。主機登入和 sudo 要用指定的群組"
        done
    done
}

cfg() { printf '%s' "${C[$1]:-${2:-}}"; }
cls() { local k="CLASS_${CLASS}_$1"; if [ -n "${C[$k]+x}" ]; then printf '%s' "${C[$k]}"; else printf '%s' "${2:-}"; fi; }
home_path() { local p="$1"; [[ "$p" != \~/* ]] || p="$HOME/${p#\~/}"; printf '%s' "$p"; }

port_dir() { if [ -n "$PORTS" ]; then printf '%s' "$PORTS"; else home_path "$(cfg PORT_POLICY)"; fi; }

port_class() {
    [ -r "$1" ] || return 0
    sed -n 's/^CLASS=//p' "$1" | tail -n1
}

port_used() {
    [ -n "$(cfg PORT_POLICY)" ] && [[ "$(skip_set)" != *",portpolicy,"* ]] || return 1
    [ "$CLASS" != field ] || [ "$(port_class "$(port_dir)/$NAME.conf")" = field ]
}

port_enforced() {
    local d host class
    port_used || return 1
    d="$(port_dir)"; host="$d/$NAME.conf"
    class="$(port_class "$host")"
    [ "$(sed -n 's/^ENFORCE=//p' "$d/default.conf" ${class:+"$d/class-$class.conf"} "$host" | tail -n1)" != no ]
}

port_check() {
    local d
    port_used || return 0
    d="$(port_dir)"
    [ -r "$d/default.conf" ] || die "讀不到 PORT_POLICY 的 $d/default.conf"
    [ -r "$d/$NAME.conf" ] || die "PORT_POLICY 缺少這台的設定 $d/$NAME.conf,先建立再執行,或加 --skip portpolicy"
    PP_HOST="$NAME" bash "$ROOT/port-policy/port-policy.sh" render --config "$d" >/dev/null || die "$d 的 port 限制設定不合格"
}

skip_set() {
    local s all
    all=",$(cfg SKIP),$(cls SKIP),${SKIP_ARG},"
    IFS=',' read -ra _sk <<< "$all"
    for s in "${_sk[@]}"; do
        [ -n "$s" ] || continue
        [[ " ${STEPS[*]} " == *" $s "* ]] || die "不認得的步驟:$s(可用:${STEPS[*]})"
    done
    for s in "$FROM" "$UNTIL"; do
        [ -z "$s" ] || [[ " ${STEPS[*]} " == *" $s "* ]] || die "不認得的步驟:$s(可用:${STEPS[*]})"
    done
    printf '%s' "$all"
}

selected_steps() {
    local skip s started=0
    skip="$(skip_set)"
    port_used || skip+="portpolicy,"
    [ -n "$FROM" ] || started=1
    for s in "${STEPS[@]}"; do
        [ "$s" = "$FROM" ] && started=1
        [ "$started" -eq 1 ] || continue
        [[ "$skip" == *",$s,"* ]] || echo "$s"
        [ "$s" != "$UNTIL" ] || break
    done
}

step_cmd() {
    local sudo_g personal shared p rc=0
    sudo_g="$(cls SUDO)"; [ "$sudo_g" != none ] || sudo_g=""
    personal="$(cls PERSONAL "$(cfg PERSONAL homes:nas-home)")"
    shared="$(cls SHARED "$(cfg SHARED lab-share:nas-lab-share,public-share:nas-public-share)")"
    CMD=(); PRE=()
    case "$1" in
        hostname)  CMD=(onboard/hostname.sh here --name "$NAME") ;;
        admin)     CMD=(onboard/admin-account.sh here --user "$(cfg ADMIN_USER)" --pubkey "${PUBKEY:-$(home_path "$(cfg ADMIN_PUBKEY)")}" --subnet "$(cfg SUBNET)")
                   [ -z "$(cfg ADMIN_UID)" ] || CMD+=(--uid "$(cfg ADMIN_UID)")
                   [ -z "$ADMIN_PW" ] || CMD+=(--password-file "$ADMIN_PW") ;;
        tailscale) CMD=(onboard/remove-tailscale.sh here) ;;
        timesync)  CMD=(onboard/time-sync.sh here --server "$(cfg NAS)") ;;
        apthold)   [ "$CLASS" = dgx ] || return 0
                   CMD=(onboard/apt-hold.sh here) ;;
        uid)       CMD=(ldap/fix-local-uid.sh here --yes)
                   [ -z "$MERGE" ] || CMD+=(--merge-to-ldap "$MERGE") ;;
        ldapca)    [ -n "$(ldap_ca_file)" ] || return 0
                   CMD=(ldap/install-ldap-ca.sh install --ca "$(ldap_ca_file)" --reqcert "$(cfg TLS_REQCERT)" --nas "$(cfg NAS)") ;;
        ldap)      CMD=(ldap/install-sssd-ldap.sh install --nas "$(cfg SCAN_USER ldap-reader)@$(cfg NAS)" --domain "$(cfg LDAP_DOMAIN)"
                        --allow-groups "$(cls ALLOW)" --sudo-groups "$sudo_g")
                   [ -z "$(cfg TLS_REQCERT)" ] || CMD+=(--tls-reqcert "$(cfg TLS_REQCERT)")
                   [ -z "$(ldap_ca_file)" ] || CMD+=(--tls-cacert /etc/ssl/nas-ldap-ca.pem)
                   [ -z "$MERGE" ] || CMD+=(--merge-to-ldap "$MERGE")
                   [ -z "$(cls OFFLINE_DAYS)" ] || CMD+=(--offline-days "$(cls OFFLINE_DAYS)")
                   CMD+=(--yes) ;;
        desktop)   if [ "$(cls SERVER no)" = yes ]; then
                       log "server 類別,桌面修正不適用"
                       return 0
                   fi
                   bash "$ROOT/desktop/install-desktop-fixes.sh" check || rc=$?
                   case "$rc" in
                       0) CMD=(desktop/install-desktop-fixes.sh here --yes) ;;
                       2) return 0 ;;
                       *) return "$rc" ;;
                   esac ;;
        homes)     [ -n "$sudo_g" ] || return 0
                   p="${sudo_g%%,*}"; p="${p#"${p%%[![:space:]]*}"}"; p="${p%"${p##*[![:space:]]}"}"
                   CMD=(ldap/install-home-perms.sh install --admin-group "$p" --yes) ;;
        sessionkey) [ -n "$SESSION_USER" ] || return 0
                   [ -n "$SESSION_PUBKEY" ] || die "sessionkey 要給 --session-pubkey"
                   CMD=(onboard/session-key.sh here --user "$SESSION_USER" --pubkey "$SESSION_PUBKEY") ;;
        folders)   if [ "$personal" = none ] && [ "$shared" = none ]; then
                       [ ! -f "$FOLDERS_CONF" ] || CMD=(ldap/remove-nas-folders.sh here)
                       return 0
                   fi
                   if [ "$shared" = none ] && grep -q '^shared[[:space:]]' "$FOLDERS_CONF" 2>/dev/null; then PRE=(ldap/remove-nas-folders.sh here); fi
                   CMD=(ldap/install-nas-folders.sh install --nas "$(cfg NAS)")
                   if [ "$personal" != none ]; then IFS=',' read -ra _pp <<< "$personal"; for p in "${_pp[@]}"; do CMD+=(--personal "$p"); done; fi
                   if [ "$shared" != none ];   then IFS=',' read -ra _pp <<< "$shared";   for p in "${_pp[@]}"; do CMD+=(--shared "$p"); done; fi
                   CMD+=(--yes) ;;
        engine)    CMD=(onboard/docker-engine.sh here) ;;
        docker)    [ "$(cls DOCKER remove)" != remove ] || CMD=(ldap/install-docker-access.sh remove --yes) ;;
        rootless)  if [ "$(cls ROOTLESS yes)" = yes ]; then
                       CMD=(ldap/install-rootless-docker.sh here)
                       [ -z "$STAGE" ] || [ ! -d "$STAGE/rootless" ] || CMD+=(--stage "$STAGE/rootless")
                   elif [ -e "$ROOTLESS_MARK" ]; then
                       CMD=(ldap/install-rootless-docker.sh remove)
                   fi ;;
        syslog)    CMD=(syslog/install-syslog.sh here --nas "$(cfg NAS)" --timezone "$(cfg TIMEZONE Asia/Taipei)" --yes) ;;
        hostaudit) CMD=(onboard/host-audit.sh here) ;;
        servermode) [ "$(cls SERVER no)" = yes ] || return 0
                   CMD=(onboard/server-mode.sh here) ;;
        noise)     CMD=(onboard/host-noise.sh here) ;;
        mdns)      [ "$CLASS" != jump ] || return 0
                   CMD=(onboard/mdns.sh here) ;;
        monitor)   CMD=(monitor/client/install-node-exporter.sh here) ;;
        portpolicy) port_used || return 0
                   export PP_HOST="$NAME"
                   CMD=(port-policy/port-policy.sh add --config "$(port_dir)") ;;
        reboot)    local users
                   users="$(cfg ADMIN_USER)"
                   [ -z "$SESSION_USER" ] || users+=",$SESSION_USER"
                   [ -z "$LOGIN" ] || users+=",$LOGIN"
                   [ -z "$REMOVE" ] || [ "$REMOVE" = "$LOGIN" ] || users+=",$REMOVE"
                   CMD=(onboard/reboot.sh here --mode "$REBOOT_MODE" --allow-users "$users")
                   [ "$(cls GPU no)" != yes ] || CMD+=(--gpu) ;;
        gpu-exporter)
                   [ "$(cls GPU no)" = yes ] || return 0
                   CMD=(monitor/client/install-gpu-exporter.sh here)
                   [ -z "$STAGE" ] || [ ! -d "$STAGE/gpu" ] || CMD+=(--src "$STAGE/gpu") ;;
        cleanup)   [ -n "$REMOVE" ] || return 0
                   [ "$KEYOK" -eq 1 ] || die "cleanup 要從管理端用遠端模式執行(先確認 ${SESSION_USER:-$(cfg ADMIN_USER)} 能用 key 登入),沒有刪 $REMOVE"
                   [[ ",${MERGE,,}," != *",${REMOVE,,},"* ]] || ! awk -F: -v u="$REMOVE" '$1==u{f=1} END{exit !f}' /etc/passwd \
                       || die "$REMOVE 還沒有併入 LDAP(還是本機帳號),沒有刪;先加 --from uid 做完併入"
                   CMD=(onboard/remove-account.sh here --user "$REMOVE" --admin "$(cfg ADMIN_USER)" --subnet "$(cfg SUBNET)")
                   [ -z "$(cfg LDAP_CHECK_USER)" ] || CMD+=(--ldap-user "$(cfg LDAP_CHECK_USER)") ;;
        verify)    CMD=(onboard/verify.sh here --name "$NAME" --nas "$(cfg NAS)" --admin "$(cfg ADMIN_USER)" --subnet "$(cfg SUBNET)"
                        --sudo-groups "$sudo_g" --allow-groups "$(cls ALLOW)" --docker "$(cls DOCKER remove)" --rootless "$(cls ROOTLESS yes)" --wifi-group "$(cfg WIFI_GROUP lab-wifi)" --everyone-group "$(cfg EVERYONE_GROUP "Domain Users")" --skip "$(skip_set | sed 's/^,*//; s/,*$//')")
                   [ -z "$SESSION_USER" ] || CMD+=(--admin-pubkey "${PUBKEY:-$(home_path "$(cfg ADMIN_PUBKEY)")}")
                   [ "$shared" != none ] || CMD+=(--no-shared)
                   [ "$personal" != none ] || [ "$shared" != none ] || CMD+=(--no-folders)
                   [ "$(cls GPU no)" != yes ] || [[ "$(skip_set)" == *",gpu-exporter,"* ]] || CMD+=(--gpu-exporter)
                   [ "$(cls SERVER no)" != yes ] || [[ "$(skip_set)" == *",servermode,"* ]] || CMD+=(--server-mode)
                   [ -z "$(cls PASSWORD_LOGIN_OK)" ] || CMD+=(--password-login-ok "$(cls PASSWORD_LOGIN_OK)")
                   [ -z "$(ldap_ca_file)" ] || CMD+=(--ldap-ca)
                   ! port_enforced || CMD+=(--port-policy)
                   [ -z "$(cfg LDAP_CHECK_USER)" ] || CMD+=(--ldap-user "$(cfg LDAP_CHECK_USER)") ;;
    esac
}

check_bind_file() {
    local f opt
    for opt in bind-pw-file nas-pw-file login-pw-file admin-pw-file session-pw-file; do
        case "$opt" in bind-pw-file) f="$BIND_FILE" ;; nas-pw-file) f="$NAS_PW_FILE" ;; login-pw-file) f="$LOGIN_PW" ;; session-pw-file) f="$SESSION_PW" ;; *) f="$ADMIN_PW" ;; esac
        [ -n "$f" ] || continue
        [ -r "$f" ] || die "讀不到 --${opt}:$f"
        { [ "$opt" = bind-pw-file ] && [ "$MODE" = here ]; } || { [ "$MODE" = here ] && [[ "$(dirname "$f")" =~ ^/tmp/onboard\.[A-Za-z0-9]+$ ]]; } || case "$(readlink -f "$f")/" in "$(readlink -f "$ROOT")"/*) die "--${opt} 不能放在 repo 裡(會被打包送到目標機器):$f" ;; esac
        case "$(stat -c %a "$f")" in 600|400) ;; *) die "--${opt} 的權限要是 600(chmod 600 $f)" ;; esac
    done
}

ip_in_subnet() {
    local ip="$1" net="${2%/*}" bits="${2#*/}" a b mask
    [[ "$ip" =~ ^[0-9]+(\.[0-9]+){3}$ ]] && [[ "$net" =~ ^[0-9]+(\.[0-9]+){3}$ ]] && [[ "$bits" =~ ^[0-9]+$ ]] || return 1
    [ "$bits" -le 32 ] || return 1
    to_int() {
        local IFS=. o
        for o in $1; do [ "$((10#$o))" -le 255 ] || return 1; done
        read -r o1 o2 o3 o4 <<< "$1"
        echo $(( (10#$o1 << 24) | (10#$o2 << 16) | (10#$o3 << 8) | 10#$o4 ))
    }
    local o1 o2 o3 o4
    a="$(to_int "$ip")" && b="$(to_int "$net")" || return 1
    mask=$(( bits == 0 ? 0 : (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF ))
    [ $(( a & mask )) -eq $(( b & mask )) ]
}

wants_folders() {
    local personal shared
    personal="$(cls PERSONAL "$(cfg PERSONAL homes:nas-home)")"
    shared="$(cls SHARED "$(cfg SHARED lab-share:nas-lab-share,public-share:nas-public-share)")"
    [ "$personal" != none ] || [ "$shared" != none ]
}

folder_shares() {
    local personal shared p q out=()
    personal="$(cls PERSONAL "$(cfg PERSONAL homes:nas-home)")"
    shared="$(cls SHARED "$(cfg SHARED lab-share:nas-lab-share,public-share:nas-public-share)")"
    for p in "$personal" "$shared"; do
        [ "$p" != none ] || continue
        IFS=',' read -ra _fs <<< "$p"
        for q in "${_fs[@]}"; do q="${q#"${q%%[![:space:]]*}"}"; q="${q%"${q##*[![:space:]]}"}"; [ -z "$q" ] || out+=("${q%%:*}"); done
    done
    (IFS=,; printf '%s' "${out[*]}")
}

nfs_allow() {
    local admin cmd
    wants_folders || return 0
    [ "$NO_NFS" -eq 0 ] || { log "NAS 的 NFS 允許名單由 new-host.sh 處理,這裡不改"; return 0; }
    admin="$(cfg NAS_NFS_ADMIN)"
    cmd=(ldap/nas-nfs-access.sh add --nas "$(cfg NAS)" --ip "${TARGET_IP:-<目標 IP>}" --share "$(folder_shares)")
    if [ -z "$admin" ]; then
        log "設定檔沒有 NAS_NFS_ADMIN,NAS 的 NFS 允許名單沒有自動處理;還沒加的話先執行:bash ${cmd[*]} --user <NAS 管理員>"
        return 0
    fi
    ip_in_subnet "$TARGET_IP" "$(cfg SUBNET)" || die "這次 SSH 連到的目標 IP ${TARGET_IP:-<讀不到>} 不在 SUBNET $(cfg SUBNET)(例如走 tailscale 或 IPv6),不加進 NAS 的 NFS 允許名單。請從實驗室網段用 IPv4 連線,或先手動執行:bash ${cmd[*]} --user ${admin}"
    cmd+=(--user "$admin" --yes)
    [ -z "$(cfg NAS_SSH)" ] || cmd+=(--ssh "$(cfg NAS_SSH)")
    [ -z "$NAS_PW_FILE" ] || cmd+=(--password-file "$NAS_PW_FILE")
    log "把 ${TARGET_IP} 加進 NAS 的 NFS 允許名單(${cmd[0]})"
    env -u SSH_ASKPASS -u SSH_ASKPASS_REQUIRE -u ONBOARD_SSH_PW bash "$ROOT/${cmd[0]}" "${cmd[@]:1}" || die "NAS 的 NFS 允許名單沒有改成功(NAS 上可能已改了部分資料夾,看上面的訊息);folders 和之後的步驟都還沒做。修好後加 --from folders 重跑"
}

plan_steps() {
    skip_set >/dev/null
    if [ -n "$FROM" ] && [ -n "$UNTIL" ] && [ "$(step_index "$FROM")" -gt "$(step_index "$UNTIL")" ]; then
        die "--from ${FROM} 在 --until ${UNTIL} 後面"
    fi
    mapfile -t todo < <(selected_steps)
    [ ${#todo[@]} -gt 0 ] || die "沒有要執行的步驟(檢查 --from、--until、--skip)"
    DOCKER_STEP=""
    if [[ " ${todo[*]} " == *" rootless "* ]] && [ "$(cls ROOTLESS yes)" = yes ]; then
        DOCKER_STEP=rootless
    elif [[ " ${todo[*]} " == *" monitor "* ]]; then
        DOCKER_STEP=monitor
    fi
}

check_one() {
    [ "$ONE" -eq 1 ] || [ "$IN_UNIT" -eq 1 ] || return 0
    [[ "$SESSION_ID" =~ ^[A-Za-z0-9-]{1,64}$ ]] || [ "$MODE" != here ] || die "--one-session 要給 --session-id(英數字與 -)"
    [ -z "$CONNECT_IP" ] || [[ "$CONNECT_IP" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "--connect-ip 不正確:$CONNECT_IP"
    [ -z "$KEY_ALIAS" ] || [[ "$KEY_ALIAS" =~ ^[A-Za-z0-9._-]+$ ]] || die "--host-key-alias 不正確:$KEY_ALIAS"
    [[ "$RENEW_WAIT" =~ ^[0-9]{1,4}$ ]] || die "--renew-wait 要是秒數"
    [ -z "$RENEW_TO" ] && [ -z "$RENEW_MAC" ] && return 0
    [[ "$RENEW_TO" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || die "--renew-to 不正確:${RENEW_TO:-<空白>}"
    RENEW_MAC="${RENEW_MAC,,}"
    [[ "$RENEW_MAC" =~ ^[0-9a-f]{2}(:[0-9a-f]{2}){5}$ ]] || die "--renew-mac 不正確:${RENEW_MAC:-<空白>}"
}

has_ip() { ip -4 -o addr show dev "$1" 2>/dev/null | grep -qF " $2/"; }

renew_check() {
    local uuid method idx networkctl_help
    RDEV="$(ip -o link show 2>/dev/null | awk -v m="$RENEW_MAC" '{for(i=1;i<NF;i++) if($i=="link/ether" && tolower($(i+1))==m){n=$2; sub(/:$/,"",n); sub(/@.*/,"",n); print n; exit}}')"
    [ -n "$RDEV" ] || die "找不到 MAC 是 ${RENEW_MAC} 的網卡"
    if has_ip "$RDEV" "$RENEW_TO"; then log "${RDEV} 已經是保留的 ${RENEW_TO},不用重新取得 IP"; RENEW_TO=""; return 0; fi
    [ -z "$CONNECT_IP" ] || has_ip "$RDEV" "$CONNECT_IP" || die "這次 SSH 連到的 ${CONNECT_IP} 不在 ${RDEV}(${RENEW_MAC})上,不換 IP"
    if systemctl is-active --quiet NetworkManager && uuid="$(nmcli -g GENERAL.CON-UUID device show "$RDEV" 2>/dev/null)" && [ -n "$uuid" ]; then
        method="$(nmcli -g ipv4.method connection show uuid "$uuid" 2>/dev/null || true)"
        [ "$method" = auto ] || die "${RDEV} 的 IPv4 設定是 ${method:-<讀不到>},不是 DHCP(auto);先改成 DHCP 再執行"
        RENEW_CMD=(nmcli connection up uuid "$uuid" ifname "$RDEV")
    elif systemctl is-active --quiet systemd-networkd && idx="$(cat "/sys/class/net/${RDEV}/ifindex" 2>/dev/null)" && [ -e "/run/systemd/netif/leases/${idx}" ]; then
        networkctl_help="$(networkctl --help 2>/dev/null)" || networkctl_help=""
        [[ $networkctl_help =~ (^|[[:space:]])reconfigure([[:space:]]|$) ]] || die "這台的 systemd 太舊，沒有 networkctl reconfigure，無法自動換到保留的 IP ${RENEW_TO}，請先在主控台換到保留的 IP 再執行"
        RENEW_CMD=(networkctl reconfigure "$RDEV")
    else
        die "${RDEV} 不是由 NetworkManager 或 systemd-networkd 用 DHCP 管理,無法自動換到保留的 IP ${RENEW_TO}"
    fi
}

renewed() {
    systemctl is-active --quiet sssd || return 0
    log "【renew】重新啟動 sssd(IP 換了,讓它馬上重新連 LDAP)"
    systemctl try-restart sssd || log "  sssd 重新啟動失敗,繼續"
}

renew_now() {
    local t rc=0
    log "【renew】${RDEV} 重新取得 IP,換到保留的 ${RENEW_TO}(SSH 連線會中斷,管理用電腦會改用${SESSION_USER:-管理帳號}重新連線)"
    "${RENEW_CMD[@]}" || rc=$?
    [ "$rc" -eq 0 ] || log "  ${RENEW_CMD[0]} 結束碼 ${rc},繼續等 ${RENEW_TO}"
    for ((t=0; t<RENEW_WAIT; t++)); do
        if has_ip "$RDEV" "$RENEW_TO"; then log "【renew】${RDEV} 已經是 ${RENEW_TO}"; RENEW_TO=""; renewed; return 0; fi
        sleep 1
    done
    has_ip "$RDEV" "$RENEW_TO" && { RENEW_TO=""; renewed; return 0; }
    die "${RDEV} 在 ${RENEW_WAIT} 秒內沒有換到 ${RENEW_TO}(在主控台看 ip -4 addr;DHCP 伺服器要回應這台的保留)"
}

share_log() {
    local g f
    if [ -n "$SESSION_USER" ]; then
        awk -F: -v u="$SESSION_USER" '$1==u{exit 1}' /etc/passwd || return 0
        getent passwd "$SESSION_USER" >/dev/null || return 0
        if ! runuser -u "$SESSION_USER" -- test -x /var/log/onboard; then
            setfacl -m "u:$SESSION_USER:x" /var/log/onboard 2>/dev/null || chmod o+x /var/log/onboard
        fi
        for f in "$LOGF" "$RCF"; do
            [ -f "$f" ] || continue
            setfacl -m "u:$SESSION_USER:r" "$f" 2>/dev/null || { chmod 0400 "$f"; chown "$SESSION_USER" "$f"; }
        done
        return 0
    fi
    g="$(id -gn "$(cfg ADMIN_USER)" 2>/dev/null)" || return 0
    for f in "$LOGF" "$RCF"; do
        [ -n "$f" ] && [ -f "$f" ] || continue
        chgrp "$g" "$f" 2>/dev/null && chmod 640 "$f" || true
    done
}

one_session_prepare() {
    local w v
    command -v systemd-run >/dev/null 2>&1 || die "目標機器沒有 systemd-run,不能用 --one-session"
    case "$(unit_state)" in inactive|failed) ;; *) die "systemd 的 onboard-${SESSION_ID} 還在跑或查不到狀態,換一個 --session-id 或等它結束" ;; esac
    [ -z "$RENEW_TO" ] || renew_check
    w="$(mktemp -d /run/onboard-work.XXXXXX)"; chmod 700 "$w"; WORK="$w"
    if [ -n "$BIND_FILE" ]; then
        ( umask 077; head -n1 "$BIND_FILE" > "$w/bind" )
        [[ "$(dirname "$BIND_FILE")" =~ ^/tmp/onboard\.[A-Za-z0-9]+$ ]] && rm -f "$BIND_FILE"
    elif [[ " ${todo[*]} " == *" ldap "* ]]; then
        read -rsp "LDAP 查詢帳號 $(cfg SCAN_USER ldap-reader) 的密碼:" v || true; echo
        [ -n "$v" ] || die "沒有輸入 LDAP 查詢帳號的密碼"
        ( umask 077; printf '%s\n' "$v" > "$w/bind" ); v=""
    fi
    if [ -z "$SESSION_USER" ] || [ ! -d /var/log/onboard ]; then install -d -m 755 /var/log/onboard; fi
    LOGF="/var/log/onboard/${SESSION_ID}.log"; RCF="/var/log/onboard/${SESSION_ID}.rc"
    [ -z "$SESSION_USER" ] || rm -f "$LOGF"
    rm -f "$RCF"; ( umask 077; : > "$LOGF" ); share_log
    SECRETS="$w"; WORK=""; FG=1
}

unit_state() { local s; s="$(systemctl show -p ActiveState --value "onboard-${SESSION_ID}" 2>/dev/null)" || return 0; printf "%s" "$s"; }

one_session_launch() {
    local w="$SECRETS" rc=0
    SECRETS=""
    log "接下來的步驟在 systemd 的暫時服務 onboard-${SESSION_ID} 裡跑(SSH 中斷也會繼續),記錄:${LOGF}"
    systemd-run --quiet --collect --pipe --wait --unit "onboard-${SESSION_ID}" \
        --setenv=INSTALL_ALL_SECRETS="$w" --setenv=ONBOARD_ROOT="$ROOT" --setenv=PATH="$PATH" \
        -- /bin/bash "$SELF" here "${UNIT_ARGS[@]}" --in-unit || rc=$?
    if [ -s "$RCF" ]; then rc="$(head -n1 "$RCF")"
    else
        [ "$rc" -ne 0 ] || rc=1
        case "$(unit_state)" in
            inactive|failed) rm -rf "$w" ;;
            *) echo "警告:onboard-${SESSION_ID} 還在跑或查不到狀態,密碼暫存目錄 ${w} 留給它;結束後請確認已刪除" >&2 ;;
        esac
    fi
    exit "$rc"
}

unit_done() {
    local rc="$1" rd
    cleanup
    [ -z "$SESSION_USER" ] || umask 077
    printf '%s\n' "$rc" > "$RCF" || true
    share_log
    rd="$(dirname "$(dirname "$SELF")")"
    [[ "$rd" =~ ^/tmp/onboard\.[A-Za-z0-9]+$ ]] && rm -rf "$rd"
    return 0
}

unit_start() {
    LOGF="/var/log/onboard/${SESSION_ID}.log"; RCF="/var/log/onboard/${SESSION_ID}.rc"
    trap '' HUP
    exec > >(tee --output-error=warn -a "$LOGF") 2>&1
    WORK="${INSTALL_ALL_SECRETS:-}"; unset INSTALL_ALL_SECRETS
    [[ "$WORK" =~ ^/run/onboard-work\.[A-Za-z0-9]+$ ]] || WORK=""
    trap 'unit_done $?' EXIT
    [ -z "$RENEW_TO" ] || renew_check
}

valid_hash() (
    [[ "$1" =~ ^\$6\$[./A-Za-z0-9]{1,16}\$[./A-Za-z0-9]{86}$ ]]
)

read_secrets() {
    local line seen=0
    export -n line
    [ -z "${C[ADMIN_PW_NAS]:-}" ] || set +x
    SIN="$(mktemp -d /run/onboard-secrets.XXXXXX)"; chmod 700 "$SIN"
    while IFS= read -r line || [ -n "$line" ]; do
        if [ "$seen" -eq 0 ]; then [ "$line" != --onboard-secrets-- ] || seen=1; continue; fi
        case "$line" in
            "adminhash "*) ADMIN_HASH="${line#adminhash }"; valid_hash "$ADMIN_HASH" || die "管理帳號密碼雜湊格式不對" ;;
            "admin "*) ( umask 077; printf '%s\n' "${line#admin }" > "$SIN/admin" ); ADMIN_PW="$SIN/admin" ;;
            "bind "*)  ( umask 077; printf '%s\n' "${line#bind }" > "$SIN/bind" ); BIND_FILE="$SIN/bind" ;;
        esac
    done
    exec < /dev/null
    [ "$seen" -eq 1 ] || die "沒有從標準輸入收到密碼(少了分隔行),沒有做任何步驟"
}

wait_for_apt() {
    local waited=0 limit="${APT_WAIT_TIMEOUT:-900}"
    while pgrep -x 'apt|apt-get|dpkg|apt[.]systemd[.]dai' >/dev/null; do
        [ "$waited" -ne 0 ] || log "系統正在自動更新，等它做完（最多 15 分鐘）"
        [ "$waited" -lt "$limit" ] || die "已等待 ${limit} 秒，系統仍在更新，尚未執行任何步驟。請等更新完成後重試"
        sleep 5
        waited=$((waited + 5))
    done
}

require_port_confirmation() {
    [ ! -d /run/lab-ports ] || die "port 限制還沒確認。開新的 SSH 連線執行 sudo bash /run/lab-ports/lab-ports confirm，再加 --from reboot 接著做"
}

here_main() {
    local ADMIN_HASH=""
    export -n ADMIN_HASH
    [ "$DRY" -eq 1 ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    load_config
    check_one
    plan_steps
    port_check
    if [ "$IN_UNIT" -eq 1 ]; then unit_start
    else
        [ "$SECRETS_STDIN" -eq 0 ] || read_secrets
        check_bind_file
        [ "$ONE" -eq 0 ] || [ "$DRY" -eq 1 ] || one_session_prepare
        if [ -n "$BIND_FILE" ] && [ "$FG" -eq 0 ] && [ "$DRY" -eq 0 ]; then
            WORK="$(mktemp -d /run/onboard-work.XXXXXX)"; chmod 700 "$WORK"
            ( umask 077; head -n1 "$BIND_FILE" > "$WORK/bind" )
            if [[ "$(dirname "$BIND_FILE")" =~ ^/tmp/onboard\.[A-Za-z0-9]+$ ]]; then rm -f "$BIND_FILE"; fi
        fi
        [ -z "$SIN" ] || rm -f "$SIN/bind"
    fi
    log "$(hostname) 上線:類別 ${CLASS},主機名稱 ${NAME},步驟 ${todo[*]}"
    if [ "$DRY" -eq 0 ] && [ "${todo[*]}" != verify ]; then
        export APT_CONFIG="${APT_CONFIG-$ROOT/onboard/apt-wait.conf}"
        [[ ${PATH%%:*} == "$ROOT/onboard/apt-bin" ]] || export PATH="$ROOT/onboard/apt-bin:$PATH"
        [ "$IN_UNIT" -eq 1 ] || wait_for_apt
    fi
    local i=0 s rc
    for s in "${todo[@]}"; do
        i=$((i+1))
        if [ "$FG" -eq 1 ] && [ "$(step_index "$s")" -gt "$(step_index admin)" ]; then one_session_launch; fi
        if [ "$IN_UNIT" -eq 1 ] && [ "$(step_index "$s")" -le "$(step_index admin)" ]; then continue; fi
        if [ -n "$RENEW_TO" ] && [ "$IN_UNIT" -eq 1 ] && [ "$(step_index "$s")" -ge "$(step_index folders)" ]; then renew_now; fi
        if [ "$STOP_NO_DOCKER" -eq 1 ] && [ "$s" = "$DOCKER_STEP" ] && ! command -v docker >/dev/null 2>&1; then
            echo "錯誤:這台還沒有 docker,${s} 需要它。裝好 docker 後從 ${s} 接著做(--from ${s})" >&2
            exit 3
        fi
        if [ "$DRY" -eq 0 ] && [[ "$s" =~ ^(reboot|gpu-exporter|cleanup|verify)$ ]] && port_used; then require_port_confirmation; fi
        step_cmd "$s"
        if [ ${#CMD[@]} -eq 0 ]; then log "【${i}/${#todo[@]}】${s}:不用做"; continue; fi
        log "【${i}/${#todo[@]}】${s}:${CMD[0]}"
        if [ "$DRY" -eq 1 ]; then
            [ ${#PRE[@]} -eq 0 ] || printf '  (dry-run) bash %s\n' "${PRE[*]}"
            printf '  (dry-run) bash %s\n' "${CMD[*]}"; continue
        fi
        rc=0
        if [ "$s" = hostaudit ] && port_enforced; then install -d -m 0755 /etc/nftables.d; fi
        if [ "$s" = reboot ] && [ "$REBOOTED" -eq 1 ]; then
            bash "$ROOT/onboard/reboot.sh" check || die "重開後仍需重開機，請查看主控台，修好後加 --from reboot 接著做"
            continue
        fi
        if [ "$s" = monitor ] && [ -n "$STAGE" ] && [ -f "$STAGE/node-exporter.tar" ]; then
            log "  載入預先下載的映像檔 $STAGE/node-exporter.tar"
            docker load -i "$STAGE/node-exporter.tar" || die "第 ${i} 步 ${s} 失敗:docker load 失敗。修好後加 --from ${s} 重跑"
            if [ -f "$STAGE/node-exporter.meta" ]; then
                local img want got expected extra meta
                mapfile -t meta < "$STAGE/node-exporter.meta"
                [ "${#meta[@]}" -eq 1 ] && read -r img want expected extra <<< "${meta[0]}" && [ -n "$expected" ] && [ -z "$extra" ] \
                    || die "第 ${i} 步 ${s} 失敗:node-exporter.meta 應有映像檔、架構、Image ID 三欄。修好後加 --from ${s} 重跑"
                got="$(docker image inspect --format '{{.Architecture}}' "$img" 2>/dev/null || true)"
                [ "$got" = "$want" ] || die "第 ${i} 步 ${s} 失敗:載入的 ${img} 是 ${got:-<找不到>},這台需要 ${want}"
                got="$(
                    source "$ROOT/tools/images-common.sh" || exit 1
                    tmp="$(mktemp)" || exit 1
                    trap 'rm -f "$tmp"' EXIT
                    docker save "$img" > "$tmp" && tar_image_id "$tmp"
                )" || die "第 ${i} 步 ${s} 失敗:無法讀取 ${img} 的 Image ID。修好後加 --from ${s} 重跑"
                [ "$got" = "$expected" ] || die "第 ${i} 步 ${s} 失敗:${img} 的 Image ID 不符，期望 ${expected}，實際 ${got}。修好後加 --from ${s} 重跑"
            fi
        fi
        if [ ${#PRE[@]} -gt 0 ]; then
            log "  先執行 ${PRE[0]}(拿掉這個類別不要的設定)"
            bash "$ROOT/${PRE[0]}" "${PRE[@]:1}" || rc=$?
            [ "$rc" -eq 0 ] || die "第 ${i} 步 ${s} 失敗(${PRE[0]},結束碼 ${rc})。修好後加 --from ${s} 重跑"
        fi
        if [ "$s" = admin ] && [ -n "$ADMIN_HASH" ]; then
            printf '%s\n' "$ADMIN_HASH" | bash "$ROOT/${CMD[0]}" "${CMD[@]:1}" --password-hash-stdin || rc=$?
            unset ADMIN_HASH
        elif [ "$s" = ldap ] && [ -n "$WORK" ]; then
            INSTALL_ALL_SECRETS="$WORK" TMPDIR="$WORK" bash "$ROOT/${CMD[0]}" "${CMD[@]:1}" || rc=$?
        else
            bash "$ROOT/${CMD[0]}" "${CMD[@]:1}" || rc=$?
        fi
        if [ "$s" = reboot ] && [[ "$rc" = 4 || "$rc" = 5 ]]; then exit "$rc"; fi
        if [ "$rc" -ne 0 ] && [ "$s" = verify ]; then
            echo "錯誤:步驟都完成了,但驗證有問題(看上面的 NG)。修好後加 --from verify 重新驗證" >&2
            exit 2
        fi
        [ "$rc" -eq 0 ] || die "第 ${i} 步 ${s} 失敗(結束碼 ${rc})。修好後加 --from ${s} 重跑,前面的步驟不會再做"
        if [ "$s" = portpolicy ] && [ "$CONFIRM_LATER" -eq 0 ]; then require_port_confirmation; fi
        if [ "$s" = admin ] && [ -n "$ADMIN_PW" ] && { [ "$(dirname "$ADMIN_PW")" = "${SIN:-/nonexistent}" ] || [[ "$(dirname "$ADMIN_PW")" =~ ^/tmp/onboard\.[A-Za-z0-9]+$ ]]; }; then rm -f "$ADMIN_PW"; fi
        [ "$IN_UNIT" -eq 0 ] || share_log
    done
    [ "$FG" -eq 0 ] || one_session_launch
    [ -z "$RENEW_TO" ] || [ "$IN_UNIT" -eq 0 ] || renew_now
    log "完成:$(hostname)"
}

merge_order() {
    local i out=()
    for i in "${STEPS[@]}"; do
        case "$i" in uid) ;; ldap) out+=(ldap uid) ;; *) out+=("$i") ;; esac
    done
    STEPS=("${out[@]}")
}

step_index() { local i; for i in "${!STEPS[@]}"; do [ "${STEPS[$i]}" = "$1" ] && { echo "$i"; return; }; done; echo -1; }

in_cgnat() { local IFS=. a b _c _d; read -r a b _c _d <<< "$1"; [ "$a" = 100 ] && [ "$b" -ge 64 ] && [ "$b" -le 127 ]; }

refuse_tailscale() {
    local info ip ts=0
    info="$(ssh "${SSH_OPTS[@]}" "$1" 'set -- $SSH_CONNECTION; echo "$3"; ip -o addr show dev tailscale0 2>/dev/null || true' </dev/null)" || die "無法登入 $1"
    ip="$(head -1 <<< "$info")"
    TARGET_IP="$ip"
    [ -n "$ip" ] || return 0
    if [[ "$ip" =~ ^[0-9]+(\.[0-9]+){3}$ ]] && in_cgnat "$ip"; then ts=1; fi
    [[ "${ip,,}" != fd7a:115c:a1e0:* ]] || ts=1
    if tail -n +2 <<< "$info" | grep -qF " ${ip}/"; then ts=1; fi
    [ "$ts" -eq 1 ] || return 0
    if [ "$2" -eq 1 ]; then
        die "這次 SSH 連線是走 tailscale(${ip}),tailscale 這一步會移除 tailscale 而斷線;請從實驗室網段直接連線,或加 --skip tailscale"
    fi
    echo "警告:這次 SSH 連線是走 tailscale(${ip}),這一段不會移除 tailscale,繼續執行" >&2
}

stage_files() (
    local target="$1" mon="$2" gpu="$3" dir="$WORK/stage" arch kind image platform
    read -r arch kind < <(ssh "${SSH_OPTS[@]}" "$target" '
        k=none
        if [ -e /etc/nv_tegra_release ]; then k=jetson
        elif [ -e /dev/nvidiactl ] || command -v nvidia-smi >/dev/null 2>&1; then k=nvidia
        else
            for dev in /sys/bus/pci/devices/*; do
                if grep -qsx 0x10de "$dev/vendor" && grep -qs "^0x03" "$dev/class"; then k=nvidia; break; fi
            done
        fi
        printf "%s %s\n" "$(uname -m)" "$k"' </dev/null) || die "無法讀取 ${target} 的架構"
    case "$arch" in x86_64) platform=linux/amd64 ;; aarch64) platform=linux/arm64 ;; *) die "不支援的架構:${arch:-<空白>}" ;; esac
    local prev now lock pinned got saved=0
    rm -rf "$dir"; mkdir -p "$dir"
    if [ "$mon" -eq 1 ]; then
        image="$(sed -n 's/^IMAGE="\(.*\)"$/\1/p' "$ROOT/monitor/client/install-node-exporter.sh" | head -1)"
        [ -n "$image" ] || die "讀不到 install-node-exporter.sh 的 IMAGE"
        source "$ROOT/tools/images-common.sh"
        lock="$ROOT/monitor/client/images-${platform#linux/}.lock"
        read_lock "$lock" || die "無法讀取 $lock"
        [ "${#LOCK_REFS[@]}" -eq 1 ] || die "$lock 應只有一個映像檔"
        [ "${LOCK_REFS[0]}" = "$image" ] || die "$lock 的 ${LOCK_REFS[0]} 與 install-node-exporter.sh 的 ${image} 不符"
        pinned="$image@${LOCK_DIGESTS[0]}"
        command -v docker >/dev/null 2>&1 || die "這台電腦沒有 docker,無法準備 ${image}(或加 --skip monitor)"
        log "在這台電腦準備 ${image}(${platform})"
        prev="$(docker image inspect --format '{{.Id}}' "$image" 2>/dev/null || true)"
        docker pull --platform "$platform" "$pinned" >/dev/null || die "docker pull ${pinned} 失敗"
        docker tag "$pinned" "$image" || die "docker tag ${pinned} 失敗"
        docker save -o "$dir/node-exporter.tar" "$image" && saved=1
        now="$(docker image inspect --format '{{.Id}}' "$image" 2>/dev/null || true)"
        if [ -n "$prev" ] && [ "$prev" != "$now" ]; then
            log "把這台電腦的 ${image} 改回原本的映像檔"
            docker tag "$prev" "$image" || echo "警告:${image} 沒有改回原本的映像檔(${prev})" >&2
        fi
        [ "$saved" -eq 1 ] || die "docker save ${image} 失敗"
        got="$(tar_image_id "$dir/node-exporter.tar")" || die "無法讀取 ${image} 的 Image ID"
        [ "$got" = "${LOCK_IDS[0]}" ] || die "${image} 的 Image ID 不符，期望 ${LOCK_IDS[0]}，實際 ${got}"
        printf '%s %s %s\n' "$image" "${platform#linux/}" "$got" > "$dir/node-exporter.meta"
    fi
    if [ "$gpu" -eq 1 ]; then
        [ "$kind" != none ] || die "${HOST} 沒有 NVIDIA GPU,這個類別不該裝 GPU exporter(設定 CLASS_${CLASS}_GPU)"
        log "在這台電腦下載並比對 GPU exporter 的檔案(${kind}、${arch})"
        mkdir -p "$dir/gpu"
        bash -c 'set -euo pipefail; source <(sed "/^MODE=remote/,\$d" "$1"); fetch_for "$2" "$3" "$4"' _ \
            "$ROOT/monitor/client/install-gpu-exporter.sh" "$dir/gpu" "$kind" "$arch" || die "GPU exporter 的檔案準備失敗"
    fi
)

phase_has() {
    local step="$1" from="$2" until="$3" st si
    si="$(step_index "$step")"
    [ -z "$from" ] || [ "$si" -ge "$(step_index "$from")" ] || return 1
    [ -z "$until" ] || [ "$si" -le "$(step_index "$until")" ] || return 1
    for st in "${todo[@]}"; do [ "$st" != "$step" ] || return 0; done
    return 1
}

sudo_file() {
    if [ -n "$SESSION_USER" ] && [ "$1" = "$SESSION_USER" ]; then printf '%s' "$SESSION_PW"
    elif [ "$1" = "$LOGIN" ] && [ -n "$LOGIN_PW" ]; then printf '%s' "$LOGIN_PW"
    elif [ "$1" = "$(cfg ADMIN_USER)" ]; then printf '%s' "$ADMIN_PW"; fi
}

identity_opts() {
    local -n opts="$1"
    if [ "$2" = "$LOGIN" ] && [ "$LOGIN" = "$(cfg ADMIN_USER)" ]; then
        opts+=(-o IdentitiesOnly=no)
        [ -z "$IDENT" ] || opts+=(-i "$(home_path "$IDENT")")
    elif [ -n "$IDENT" ]; then
        opts+=(-i "$(home_path "$IDENT")" -o IdentitiesOnly=yes)
    fi
}

run_phase() {
    local target="$1" from="$2" until="$3" key="$4" bind="$5" rd
    SSH_OPTS=(-o ControlMaster=auto -o "ControlPath=$WORK/cm-%C" -o ControlPersist=600)
    [ -z "$CONNECT_IP" ] || SSH_OPTS+=(-o "HostName=$CONNECT_IP")
    [ -z "$KEY_ALIAS" ] || SSH_OPTS+=(-o "HostKeyAlias=$KEY_ALIAS")
    [ "$ONE" -eq 0 ] || SSH_OPTS+=(-o ServerAliveInterval=10 -o ServerAliveCountMax=3)
    identity_opts SSH_OPTS "${target%@*}"
    if [ -n "$SESSION_USER" ] && [ "${target%@*}" = "$SESSION_USER" ]; then SSH_OPTS+=(-o BatchMode=yes -o PreferredAuthentications=publickey)
    elif [ "${target%@*}" != "$(cfg ADMIN_USER)" ]; then SSH_OPTS+=(-o PasswordAuthentication=yes)
    elif [ "${target%@*}" = "$LOGIN" ] || [ -n "$ADMIN_PW" ] || [ "$from" = reboot ]; then SSH_OPTS+=(-o BatchMode=yes -o PreferredAuthentications=publickey); fi
    SSH_OPTS=("${HK_OPTS[@]}" "${SSH_OPTS[@]}")
    local user="${target%@*}" spw=""
    spw="$(sudo_file "$user")"
    if [ -n "$LOGIN_PW" ] && [ "$user" = "$LOGIN" ] && [ "$user" != "$(cfg ADMIN_USER)" ] && [ "$user" != "$SESSION_USER" ]; then
        cat > "$WORK/askpass" <<'SH'
#!/bin/sh
case "$1" in *assword*) exec head -n1 "$ONBOARD_SSH_PW" ;; esac
[ ! -f "${0%/*}/hostkey" ] || exit 1
{ exec 3<>/dev/tty; } 2>/dev/null || exit 1
printf '%s ' "$1" >&3
IFS= read -r a <&3
printf '%s\n' "$a"
SH
        chmod 700 "$WORK/askpass"
        export SSH_ASKPASS="$WORK/askpass" SSH_ASKPASS_REQUIRE=force ONBOARD_SSH_PW
        ONBOARD_SSH_PW="$(readlink -f "$LOGIN_PW")"
        SSH_OPTS+=(-o NumberOfPasswordPrompts=1)
    fi
    local ts=0 mon=0 gpu=0 staged=0
    phase_has tailscale "$from" "$until" && ts=1
    phase_has monitor "$from" "$until" && mon=1
    phase_has gpu-exporter "$from" "$until" && [ "$(cls GPU no)" = yes ] && gpu=1
    refuse_tailscale "$target" "$ts"
    if phase_has folders "$from" "$until"; then nfs_allow; fi
    if [ "$mon" -eq 1 ] || [ "$gpu" -eq 1 ]; then stage_files "$target" "$mon" "$gpu"; staged=1; fi
    if [ -n "$STAGE" ] && [ -d "$STAGE/rootless" ] && phase_has rootless "$from" "$until"; then
        [ "$staged" -eq 1 ] || { rm -rf "$WORK/stage"; mkdir -p "$WORK/stage"; }
        cp -r "$STAGE/rootless" "$WORK/stage/rootless" || die "無法準備 $STAGE/rootless"
        log "帶 $STAGE/rootless 到目標機器(rootless docker 的套件)"
        staged=1
    fi
    rd="$(ssh "${SSH_OPTS[@]}" "$target" "umask 077; find /tmp -maxdepth 2 -path '/tmp/onboard.*/*' -user \"\$(id -un)\" -mmin +10 \\( -name '*.pw' -o -name bind \\) -delete 2>/dev/null; mktemp -d /tmp/onboard.XXXXXX" </dev/null)" || die "無法登入 ${target}"
    [[ "$rd" =~ ^/tmp/onboard\.[A-Za-z0-9]+$ ]] || die "目標機器回傳的暫存目錄不對:$rd"
    PHASE_TARGET="$target"; PHASE_DIR="$rd"
    log "複製腳本到 ${target}:${rd}"
    local extra=() mods=() keep_out=()
    ! port_used || mods=(port-policy/port-policy.sh)
    if [ -n "$(cfg PORT_POLICY)" ] && [ -d "$(port_dir)" ]; then
        local rel
        rel="$(realpath --relative-to="$ROOT" "$(port_dir)")"
        if [[ "$rel/" != ../* ]]; then
            mapfile -t keep_out < <(cd "$ROOT" && find "$rel" -maxdepth 1 -name '*.conf' ! -path onboard/apt-wait.conf -printf '--exclude=%p\n')
        fi
    fi
    [ "$staged" -eq 0 ] || extra=(-C "$WORK" stage)
    tar --exclude='*.pw' --exclude='*.key' --exclude=onboard.conf --exclude='*.bak-*' --anchored --no-wildcards "${keep_out[@]}" -cf - -C "$ROOT" onboard ldap desktop syslog monitor/client tools/images-common.sh "${mods[@]}" "${extra[@]}" | ssh "${SSH_OPTS[@]}" "$target" "tar -xf - -C $rd" || die "複製腳本失敗"
    ssh "${SSH_OPTS[@]}" "$target" "cat > $rd/onboard.conf" < "$CONFIG"
    ssh "${SSH_OPTS[@]}" "$target" "cat > $rd/admin.pub" < "$key"
    local args=(here --config "$rd/onboard.conf" --class "$CLASS" --name "$NAME" --pubkey "$rd/admin.pub")
    if [ -n "$SESSION_USER" ]; then
        ssh "${SSH_OPTS[@]}" "$target" "cat > $rd/session.pub" < "$SESSION_PUBKEY"
        args+=(--session-pubkey "$rd/session.pub")
    fi
    if [ -n "$(ldap_ca_file)" ]; then ssh "${SSH_OPTS[@]}" "$target" "cat > $rd/ldap-ca.pem" < "$(ldap_ca_file)"; args+=(--ldap-ca "$rd/ldap-ca.pem"); fi
    if port_used; then
        local port_dir_path port_class_name
        port_dir_path="$(port_dir)"
        port_class_name="$(port_class "$port_dir_path/$NAME.conf")"
        tar -cf - -C "$port_dir_path" default.conf ${port_class_name:+"class-$port_class_name.conf"} "$NAME.conf" | ssh "${SSH_OPTS[@]}" "$target" "mkdir $rd/ports && tar -xf - -C $rd/ports" || die "複製 port 限制的設定失敗"
        args+=(--port-policy "$rd/ports")
        [ "$until" != portpolicy ] || args+=(--confirm-later)
    fi
    local sadm=0 nas_hash=0
    if [ -n "${C[ADMIN_PW_NAS]:-}" ] && [ -z "$ADMIN_PW" ] && [ -n "$LOGIN_PW" ] && phase_has admin "$from" "$until"; then
        nas_hash=1
        [ -n "$spw" ] || spw="$LOGIN_PW"
    fi
    if [ -n "$spw" ]; then
        args+=(--secrets-stdin)
        [ -z "$ADMIN_PW" ] || ! phase_has admin "$from" "$until" || sadm=1
    elif [ "$bind" -eq 1 ]; then ssh "${SSH_OPTS[@]}" "$target" "umask 077; cat > $rd/bind" < "$BIND_FILE"; args+=(--bind-pw-file "$rd/bind"); fi
    [ -z "$SKIP_ARG" ] || args+=(--skip "$SKIP_ARG")
    [ -z "$from" ] || args+=(--from "$from")
    [ -z "$until" ] || args+=(--until "$until")
    [ -z "$MERGE" ] || args+=(--merge-to-ldap "$MERGE")
    if phase_has reboot "$from" "$until"; then
        args+=(--reboot "$REBOOT_MODE")
        [ "$REBOOTED" -eq 0 ] || args+=(--rebooted)
        [ -z "${LOGIN:-$REMOVE}" ] || args+=(--login "${LOGIN:-$REMOVE}")
    fi
    if [ -n "$REMOVE" ] && phase_has cleanup "$from" "$until"; then args+=(--remove-account "$REMOVE" --admin-key-checked); fi
    [ "$staged" -eq 0 ] || args+=(--stage "$rd/stage")
    if [ "$ONE" -eq 1 ]; then
        args+=(--one-session --session-id "$SESSION_ID" --renew-wait "$RENEW_WAIT")
        [ -z "$RENEW_TO" ] || args+=(--renew-to "$RENEW_TO" --renew-mac "$RENEW_MAC")
        [ -z "$RENEW_TO" ] || [ -z "$TARGET_IP" ] || args+=(--connect-ip "$TARGET_IP")
        [ "$STOP_NO_DOCKER" -eq 0 ] || args+=(--stop-without-docker)
    fi
    log "在 ${HOST} 上用 ${target%@*} 執行"
    local rc=0
    if [ -n "$spw" ]; then
        local admin_hash=""
        if [ "$nas_hash" = 1 ]; then
            set +x
            export -n admin_hash
            admin_hash="$(ssh -o BatchMode=yes -o ConnectTimeout=10 "${C[NAS_SSH]}" "openssl passwd -6 -stdin < ${C[ADMIN_PW_NAS]}" </dev/null 2>/dev/null)" || die "無法從 NAS 取得管理帳號密碼雜湊"
            valid_hash "$admin_hash" || die "NAS 回傳的管理帳號密碼雜湊格式不對"
        fi
        ssh -T "${SSH_OPTS[@]}" "$target" "IFS= read -r p; printf '%s\\n' \"\$p\" | sudo -S -p '' -v; r=\$?; p=; [ \$r -eq 0 ] && sudo bash $rd/onboard/onboard.sh $(printf '%q ' "${args[@]}")" < <(
            printf '%s\n' "$(head -n1 "$spw")" --onboard-secrets--
            [ -z "$admin_hash" ] || printf 'adminhash %s\n' "$admin_hash"
            [ "$sadm" -eq 0 ] || printf 'admin %s\n' "$(head -n1 "$ADMIN_PW")"
            [ "$bind" -eq 0 ] || printf 'bind %s\n' "$(head -n1 "$BIND_FILE")"
        ) || rc=$?
        unset admin_hash
    else
        ssh -t "${SSH_OPTS[@]}" "$target" "sudo bash $rd/onboard/onboard.sh $(printf '%q ' "${args[@]}")" || rc=$?
    fi
    if [ "$ONE" -eq 1 ] && [ "$rc" -ge 128 ]; then
        PHASE_DIR=""
        ssh "${SSH_OPTS[@]}" -O exit "$target" >/dev/null 2>&1 || true
        follow_session
        rc="$FOLLOW_RC"
    else
        FOLLOW_RC="$rc"
        phase_end "$target" "$rd"
        rc="$FOLLOW_RC"
    fi
    [ "$rc" -eq 0 ] || [ "$rc" -eq 2 ] || { [ "$ONE" -eq 1 ] && [ "$rc" -eq 3 ]; } \
        || { [ "$from" = reboot ] && [[ "$rc" = 4 || "$rc" = 5 ]]; } || die "${HOST} 上線沒有完成,看上面的訊息"
    PHASE_RC="$rc"
    unset SSH_ASKPASS SSH_ASKPASS_REQUIRE ONBOARD_SSH_PW
}

confirm_ports() {
    local target="$1" o=("${HK_OPTS[@]}" -o ControlPath=none -o ConnectTimeout=10) state spw rc=0
    local confirm_cmd="bash /run/lab-ports/lab-ports confirm"
    if [ -z "$RENEW_TO" ]; then
        [ -z "$CONNECT_IP" ] || o+=(-o "HostName=$CONNECT_IP")
        [ -z "$KEY_ALIAS" ] || o+=(-o "HostKeyAlias=$KEY_ALIAS")
    fi
    [ -z "$IDENT" ] || o+=(-i "$(home_path "$IDENT")" -o IdentitiesOnly=yes)
    [ -z "$SESSION_USER" ] || o+=(-o PreferredAuthentications=publickey)
    state="$(ssh "${o[@]}" -o BatchMode=yes "$target" 'if [ -e /etc/lab-ports.off ]; then echo off; elif [ -e /run/lab-ports/rules.nft ]; then echo pending; else echo none; fi' </dev/null)" \
        || die "套用 port 限制後連不上 ${HOST},沒有確認,會自動退回。檢查設定後加 --from portpolicy 接著做"
    case "$state" in
        off) log "${HOST} 已在本機關閉 port 限制,不用確認"; return 0 ;;
        pending) ;;
        *) ! port_enforced || die "${HOST} 沒有等待確認的 port 限制(可能逾時已退回),加 --from portpolicy 接著做"
           return 0 ;;
    esac
    log "【portpolicy】用新的 SSH 連線確認 port 限制"
    spw="$(sudo_file "${target%@*}")"
    if [ -n "$spw" ]; then
        ssh -T "${o[@]}" -o BatchMode=yes "$target" "IFS= read -r p; printf '%s\\n' \"\$p\" | sudo -S -p '' -v; r=\$?; p=; [ \$r -eq 0 ] && sudo $confirm_cmd" < <(printf '%s\n' "$(head -n1 "$spw")") || rc=$?
    else
        ssh -t "${o[@]}" "$target" "sudo $confirm_cmd" || rc=$?
    fi
    [ "$rc" -eq 0 ] || die "port 限制沒有確認,會自動退回。修好後加 --from portpolicy 接著做"
}

hostkey_check() {
    local target="$1" g hn port alias kh name known fps="" scan h t k f ok="" o=()
    [ -z "$CONNECT_IP" ] || o+=(-o "HostName=$CONNECT_IP")
    [ -z "$KEY_ALIAS" ] || o+=(-o "HostKeyAlias=$KEY_ALIAS")
    g="$(ssh -G "${o[@]}" "$target" 2>/dev/null)" || die "ssh -G ${target} 失敗,讀不到 ssh 設定"
    hn="$(awk '$1=="hostname"{print $2; exit}' <<< "$g")"; port="$(awk '$1=="port"{print $2; exit}' <<< "$g")"
    alias="$(awk '$1=="hostkeyalias"{print $2; exit}' <<< "$g")"; kh="$(awk '$1=="userknownhostsfile"{print $2; exit}' <<< "$g")"
    [ -n "$hn" ] && [ -n "$kh" ] || die "讀不到 ${target} 的 ssh 設定(hostname、userknownhostsfile)"
    kh="$(home_path "$kh")"; name="$hn"; [ "${port:-22}" = 22 ] || name="[${hn}]:${port}"; [ -z "$alias" ] || name="$alias"
    local pin="$WORK/hostkey" hka="${alias:-$hn}"
    HK_OPTS=(-o "HostKeyAlias=$hka" -o "UserKnownHostsFile=$pin" -o GlobalKnownHostsFile=/dev/null -o StrictHostKeyChecking=yes -o KnownHostsCommand=none -o VerifyHostKeyDNS=no -o UpdateHostKeys=no)
    if [ -f "$kh" ] && known="$(ssh-keygen -F "$name" -f "$kh" 2>/dev/null | grep -v '^#')" && [ -n "$known" ]; then
        if [ -z "$HOSTKEY_FP" ] && [[ "$known" == *$'\n'* ]]; then
            scan="$(ssh-keyscan -T 10 -p "${port:-22}" "$hn" 2>/dev/null | awk '!/^#/ && NF >= 3 {print $2, $3}')" || true
        fi
        while read -r h t k; do
            [ -n "${k:-}" ] || continue
            if [ -z "$HOSTKEY_FP" ]; then
                [[ "$h" != @* ]] || die "請先核對 $kh 裡 $name 的主機金鑰標記"
                if [[ "$known" == *$'\n'* ]]; then
                    grep -Fxq "$t ${k%%[[:space:]]*}" <<< "$scan" || continue
                fi
            fi
            f="$(ssh-keygen -lf - <<< "$h $t $k" 2>/dev/null | awk '{print $2}')"
            [ -n "$HOSTKEY_FP" ] || HOSTKEY_FP="$f"
            fps="${fps:+$fps }$f"
            [ "$f" != "$HOSTKEY_FP" ] || ok="$t $k"
        done <<< "$known"
        [ -n "$HOSTKEY_FP" ] || die "${hn} 掃描到的主機金鑰和 ${kh} 裡 ${name} 的金鑰都不符，沒有登入"
        [ -n "$ok" ] || die "${kh} 裡 ${name} 的主機金鑰指紋是 ${fps},不是 ${HOSTKEY_FP},沒有登入;比對主控台上的指紋後手動處理 known_hosts"
        printf '%s %s\n' "$hka" "$ok" > "$pin"
        log "主機金鑰和 known_hosts 一致:${name} ${HOSTKEY_FP}(這次只信任這把)"
        return 0
    fi
    [ -n "$HOSTKEY_FP" ] || die "找不到 $name 的主機金鑰，請比對主控台並提供 --hostkey-fp"
    scan="$(ssh-keyscan -T 10 -p "${port:-22}" "$hn" 2>/dev/null)" || true
    while read -r h t k; do
        [ -n "${k:-}" ] && [[ "$h" != \#* ]] || continue
        f="$(ssh-keygen -lf - <<< "$name $t $k" 2>/dev/null | awk '{print $2}')"
        [ -n "$f" ] || continue
        fps="${fps:+$fps }$f"
        [ "$f" != "$HOSTKEY_FP" ] || ok="$t $k"
    done <<< "$scan"
    [ -n "$ok" ] || die "${hn} 的主機金鑰指紋(${fps:-掃描不到})和 --hostkey-fp ${HOSTKEY_FP} 不符,沒有登入,也沒有寫入 known_hosts"
    mkdir -p "$(dirname "$kh")"
    printf '%s %s\n' "$name" "$ok" >> "$kh"
    printf '%s %s\n' "$hka" "$ok" > "$pin"
    log "主機金鑰指紋相符(${HOSTKEY_FP}),已寫入 ${kh}(${name})"
}

follow_session() {
    local admin o f t=0 lim n=0 r via st hint=""
    admin="${SESSION_USER:-$(cfg ADMIN_USER)}"; f="/var/log/onboard/${SESSION_ID}"
    o=("${HK_OPTS[@]}" -o BatchMode=yes -o ControlPath=none -o ConnectTimeout=10 -o ServerAliveInterval=10 -o ServerAliveCountMax=3)
    identity_opts o "$admin"
    [ -z "$SESSION_USER" ] || o+=(-o PreferredAuthentications=publickey)
    local -a vias=("")
    [ -z "$CONNECT_IP" ] || vias+=("$CONNECT_IP")
    lim=$((RENEW_WAIT + 180))
    log "和 ${HOST} 的連線中斷了(換 IP 或安裝帳號被登出時是預期的),步驟在主機上繼續跑;改用 ${admin} 的 key 重新連線看進度"
    if [ -n "$SESSION_USER" ]; then
        lim=$((RENEW_WAIT + 900))
        log "sessionkey 完成前連不上是預期的"
        [ -z "$LOGIN" ] || hint="。可用安裝帳號登入查看：ssh -t ${LOGIN}@${CONNECT_IP:-$HOST} sudo tail ${f}.log"
    fi
    : > "$WORK/follow"
    while :; do
        local -a vo=()
        for via in "${vias[@]}"; do
            vo=()
            [ -z "$via" ] || { vo=(-o "HostName=$via"); [ -z "$KEY_ALIAS" ] || vo+=(-o "HostKeyAlias=$KEY_ALIAS"); }
            if ssh "${o[@]}" "${vo[@]}" "${admin}@${HOST}" "test -r ${f}.log" </dev/null >/dev/null 2>&1; then via="ok:$via"; break; fi
        done
        if [[ "$via" != ok:* ]]; then
            t=$((t + 5))
            [ "$t" -lt "$lim" ] || die "${lim} 秒內沒辦法用 ${admin} 連回 ${HOST}${CONNECT_IP:+ 或 ${CONNECT_IP}} 讀進度;在主機主控台看 ${f}.log 與 ${f}.rc,修好後照上面的訊息用 --from 接著做${hint}"
            sleep 5; continue
        fi
        [ "$n" -gt 0 ] || log "${HOST} 上的記錄(${f}.log,前面可能和上面重複):"
        ssh "${o[@]}" "${vo[@]}" "${admin}@${HOST}" "tail -n +$((n + 1)) -f ${f}.log & t=\$!; while [ ! -s ${f}.rc ]; do [ \"\$(systemctl show -p ActiveState --value onboard-${SESSION_ID})\" = active ] || { sleep 2; break; }; sleep 2; done; sleep 1; kill \$t" </dev/null | tee -a "$WORK/follow" || true
        n="$(wc -l < "$WORK/follow")"
        r="$(ssh "${o[@]}" "${vo[@]}" "${admin}@${HOST}" "cat ${f}.rc" </dev/null 2>/dev/null | head -n1)" || r=""
        if [[ "$r" =~ ^[0-9]+$ ]]; then FOLLOW_RC="$r"; return 0; fi
        st="$(ssh "${o[@]}" "${vo[@]}" "${admin}@${HOST}" "systemctl show -p ActiveState --value onboard-${SESSION_ID}" </dev/null 2>/dev/null | head -n1)" || st=""
        case "$st" in inactive|failed) die "${HOST} 上的 onboard-${SESSION_ID} 已經結束(${st}),但沒有留下結束碼;在主機主控台看 ${f}.log,修好後照上面的訊息用 --from 接著做" ;; esac
        t=0
    done
}

phase_cleanup() {
    [ -n "${PHASE_DIR:-}" ] || return 0
    ssh "${SSH_OPTS[@]}" "$PHASE_TARGET" "rm -rf $PHASE_DIR" </dev/null >/dev/null 2>&1 || true
    ssh "${SSH_OPTS[@]}" -O exit "$PHASE_TARGET" >/dev/null 2>&1 || true
    PHASE_DIR=""
}

phase_abort() {
    local st
    if [ "$ONE" -eq 1 ] && [ -n "${PHASE_DIR:-}" ]; then
        st="$(ssh "${SSH_OPTS[@]}" "$PHASE_TARGET" "systemctl show -p ActiveState --value onboard-${SESSION_ID}" </dev/null 2>/dev/null | head -n1)" || st=""
        case "$st" in
            inactive|failed) ;;
            *)
                ssh "${SSH_OPTS[@]}" "$PHASE_TARGET" "rm -f $PHASE_DIR/bind" </dev/null >/dev/null 2>&1 || true
                ssh "${SSH_OPTS[@]}" -O exit "$PHASE_TARGET" >/dev/null 2>&1 || true
                PHASE_DIR="" ;;
        esac
    fi
    phase_cleanup
}

phase_end() {
    local target="$1" rd="$2" info st exec_start=""
    if [ "$ONE" -eq 0 ] || [ "$FOLLOW_RC" -eq 0 ]; then phase_cleanup; return 0; fi
    info="$(ssh "${SSH_OPTS[@]}" "$target" "systemctl show -p ActiveState --value onboard-${SESSION_ID}; systemctl show -p ExecStart --value onboard-${SESSION_ID}" </dev/null 2>/dev/null)" || info=""
    st="${info%%$'\n'*}"
    [[ "$info" != *$'\n'* ]] || exec_start="${info#*$'\n'}"
    case "$st" in
        inactive|failed) phase_cleanup; return 0 ;;
        active|activating|reloading|deactivating)
            if [ -n "$exec_start" ] && [[ "$exec_start" != *"$rd/"* ]]; then phase_cleanup; return 0; fi ;;
        *) exec_start="" ;;
    esac
    ssh "${SSH_OPTS[@]}" "$target" "rm -f $rd/bind" </dev/null || log "$rd/bind 可能還在，請在服務結束後一起刪除。"
    PHASE_DIR=""
    ssh "${SSH_OPTS[@]}" -O exit "$target" >/dev/null 2>&1 || true
    [ -n "$exec_start" ] || die "查不到 onboard-${SESSION_ID} 的狀態，服務可能還在執行。暫存目錄 $rd 已保留在 ${target}，請確認服務結束後手動刪除。記錄在 /var/log/onboard/${SESSION_ID}.log"
    follow_session
}

boot_id() {
    local id limit="$1"; shift
    id="$(timeout "$limit" ssh "$@" cat /proc/sys/kernel/random/boot_id </dev/null 2>/dev/null)" || return 1
    [[ "$id" =~ ^[[:xdigit:]]{8}(-[[:xdigit:]]{4}){3}-[[:xdigit:]]{12}$ ]] || return 1
    echo "$id"
}

remote_main() {
    [ -n "$HOST" ] || die "要給 --host(在目標機器上執行請用 here)"
    [ -z "$HOSTKEY_FP" ] || [[ "$HOSTKEY_FP" =~ ^SHA256:[A-Za-z0-9+/]{43}$ ]] || die "--hostkey-fp 要是 SHA256:<43 個字元>(ssh-keygen -lf 的格式):$HOSTKEY_FP"
    load_config
    plan_steps
    port_check
    check_bind_file
    [ -z "$REMOVE" ] || [ -n "$LOGIN" ] || [ "$(step_index "${FROM:-hostname}")" -gt "$(step_index admin)" ] || die "沒給 --login 時,--remove-account 只能用在過了 admin 的續跑(--from 在 admin 之後):$REMOVE"
    [ -z "$REMOVE" ] || [ -z "$LOGIN" ] || [ "$REMOVE" = "$LOGIN" ] || die "--remove-account 只能是 --login 的帳號(${LOGIN:-沒給 --login}):$REMOVE"
    local admin key login has_ldap=0 has_verify=0 st
    for st in "${todo[@]}"; do
        [ "$st" != ldap ] || has_ldap=1
        [ "$st" != verify ] || has_verify=1
    done
    [ -n "$BIND_FILE" ] || has_ldap=0
    admin="${SESSION_USER:-$(cfg ADMIN_USER)}"; IDENT="$(cfg SSH_IDENTITY)"
    key="$(home_path "$(cfg ADMIN_PUBKEY)")"
    [ -r "$key" ] || die "讀不到 ADMIN_PUBKEY:$key"
    login="${LOGIN:-$admin}"
    if [ -n "$SESSION_USER" ]; then
        SESSION_PUBKEY="$(home_path "$IDENT").pub"
        [ -f "$SESSION_PUBKEY" ] && [ -r "$SESSION_PUBKEY" ] || die "讀不到 SSH_IDENTITY 的公鑰：$SESSION_PUBKEY"
        awk '!/^(ssh-|ecdsa-|sk-)/ || /PRIVATE KEY/{bad=1} END{exit (bad || NR != 1)}' "$SESSION_PUBKEY" &&
            ssh-keygen -lf - < "$SESSION_PUBKEY" >/dev/null 2>&1 || die "需要單行 SSH 公鑰：$SESSION_PUBKEY"
        if [ -n "$LOGIN" ] && [ "$ONE" -eq 0 ] && [[ " ${todo[*]} " == *" admin "* ]]; then
            die "設定 SESSION_USER 且用 --login 做 admin 時，請用 new-host.sh 或加 --one-session"
        fi
        [ "$(step_index "${todo[0]}")" -le "$(step_index sessionkey)" ] || login="$SESSION_USER"
    fi
    check_one
    [ "$ONE" -eq 0 ] || [ -n "$SESSION_ID" ] || SESSION_ID="$(date +%Y%m%d%H%M%S)-$$"
    local ai fx ui split=0 mu="$UNTIL" second="" main=1 ports=0
    if [[ " ${todo[*]} " == *" portpolicy "* ]] && port_used; then
        ports=1; mu=portpolicy
        for st in "${todo[@]}"; do
            if [ "$(step_index "$st")" -gt "$(step_index portpolicy)" ]; then second="$st"; break; fi
        done
    elif [[ " ${todo[*]} " == *" reboot "* ]]; then
        second=reboot; mu=monitor
    elif [ "$(step_index "${todo[0]}")" -gt "$(step_index reboot)" ]; then
        second="${todo[0]}"
    elif [[ " ${todo[*]} " == *" cleanup "* &&
            ( -n "$REMOVE" || ( -n "$SESSION_USER" && "$LOGIN" = "$(cfg ADMIN_USER)" ) ) ]]; then
        second=cleanup; mu="gpu-exporter"
    fi
    if [ "${todo[0]}" = "$second" ]; then main=0; login="$admin"; RENEW_TO=""; RENEW_MAC=""; fi
    ai="$(step_index admin)"; fx="$(step_index "${FROM:-hostname}")"; ui="$(step_index "${mu:-verify}")"
    [ "$login" = "$admin" ] || [ "$fx" -gt "$ai" ] || [ "$ui" -le "$ai" ] || split=1
    if [ "$ONE" -eq 1 ] || [ -n "$SESSION_USER" ]; then split=0; fi
    local lu="$login" lpw=""
    [ "$split" -eq 0 ] || lu="$admin"
    lpw="$(sudo_file "$lu")"
    [ -z "$lpw" ] || [ -n "$BIND_FILE" ] || [[ " ${todo[*]} " != *" ldap "* ]] || die "用密碼檔時沒有終端機可以輸入,要做 ldap 也要給 --bind-pw-file"
    [ -z "$LOGIN_PW" ] || [ "$login" = "$admin" ] || [[ " ${todo[*]} " != *" admin "* ]] || [ -n "${ADMIN_PW:-${C[ADMIN_PW_NAS]:-}}" ] || die "給了 --login-pw-file 又要做 admin 時,也要給 --admin-pw-file(沒有終端機可以設定管理帳號的密碼)"
    [ -z "$ADMIN_PW" ] || [ "$login" = "$admin" ] || [[ " ${todo[*]} " != *" admin "* ]] || [ -n "$LOGIN_PW" ] || die "有 --login 時,--admin-pw-file 要和 --login-pw-file 一起給(密碼經 ssh 的標準輸入傳過去,不放到目標機器上)"
    if [ "$DRY" -eq 1 ]; then
        if [ "$ONE" -eq 1 ]; then log "會用 ${login} 登入 ${HOST}${CONNECT_IP:+(${CONNECT_IP})},依序執行:${todo[*]}${RENEW_TO:+;folders 之前換到 ${RENEW_TO}}"
        elif [ "$split" -eq 1 ]; then log "會用 ${login} 登入 ${HOST} 做到 admin,再用 ${admin} 做其餘步驟:${todo[*]}"
        else log "會用 ${login} 登入 ${HOST},依序執行:${todo[*]}"; fi
        [ -z "$second" ] || log "從 ${second} 起確認 ${admin} 能用 key 登入，再用 ${admin} 執行"
        return 0
    fi
    if [[ " ${todo[*]} " == *" gpu-exporter "* ]] && [ "$(cls GPU no)" = yes ]; then
        grep -q '^MODE=remote' "$ROOT/monitor/client/install-gpu-exporter.sh" \
            || die "install-gpu-exporter.sh 找不到 MODE=remote,無法只載入它的下載函式"
    fi
    WORK="$(mktemp -d)"; chmod 700 "$WORK"
    trap 'phase_abort; cleanup' EXIT
    if [ -n "$HOSTKEY_FP" ] || { [ "$ONE" -eq 1 ] && [ -n "${ADMIN_PW:-$SESSION_PW}" ]; }; then
        hostkey_check "${login}@${HOST}"
    fi
    if [ "$main" -eq 0 ]; then :
    elif [ "$split" -eq 1 ]; then
        run_phase "${login}@${HOST}" "$FROM" admin "$key" 0
        run_phase "${admin}@${HOST}" "${STEPS[$((ai+1))]}" "$mu" "$key" "$has_ldap"
    else
        run_phase "${login}@${HOST}" "$FROM" "$mu" "$key" "$has_ldap"
    fi
    if [ "${PHASE_RC:-0}" -eq 3 ]; then
        echo "錯誤:${HOST} 還沒有 docker,${DOCKER_STEP} 需要它。裝好 docker 後從 ${DOCKER_STEP} 接著做(--from ${DOCKER_STEP})" >&2
        exit 3
    fi
    [ "$ports" -eq 0 ] || confirm_ports "${admin}@${HOST}"
    local route=()
    if [ -n "$second" ]; then
        ONE=0; STOP_NO_DOCKER=0
        if [ "$main" -eq 1 ]; then CONNECT_IP=""; KEY_ALIAS=""; RENEW_TO=""; RENEW_MAC=""; fi
        [ -z "$CONNECT_IP" ] || route+=(-o "HostName=$CONNECT_IP")
        [ -z "$KEY_ALIAS" ] || route+=(-o "HostKeyAlias=$KEY_ALIAS")
        if [ "$second" = reboot ] && [ "$REBOOT_MODE" = auto ] && [ -z "$HOSTKEY_FP" ]; then
            hostkey_check "${admin}@${HOST}"
        fi
        local ko=("${HK_OPTS[@]}" "${route[@]}" -o BatchMode=yes -o ControlPath=none -o ConnectTimeout=10 -o PreferredAuthentications=publickey)
        identity_opts ko "$admin"
        log "【${second}】確認 ${admin} 能用 key 登入 ${HOST}"
        ssh "${ko[@]}" "${admin}@${HOST}" true </dev/null >/dev/null 2>&1 || die "${admin} 用 key 登入 ${HOST} 失敗${REMOVE:+，沒有刪 $REMOVE}，修好後加 --from ${second} 接著做"
        local before after deadline left
        if [ "$second" = reboot ]; then
            before="$(boot_id 15 "${ko[@]}" "${admin}@${HOST}")" || die "讀不到 ${HOST} 的 boot_id，請檢查主控台後加 --from reboot 接著做"
        fi
        run_phase "${admin}@${HOST}" "$second" "$UNTIL" "$key" 0
        if [ "$PHASE_RC" -eq 5 ]; then
            log "等 ${HOST} 重開機，最多 ${REBOOT_WAIT} 秒"
            deadline=$((SECONDS + 10#$REBOOT_WAIT))
            while true; do
                left=$((deadline - SECONDS))
                if [ "$left" -le 5 ]; then
                    [ "$left" -le 0 ] || sleep "$left"
                    die "等待重開機逾時，請查看主控台，修好後加 --from reboot 接著做"
                fi
                sleep 5
                left=$((deadline - SECONDS))
                [ "$left" -gt 0 ] || continue
                [ "$left" -le 10 ] || left=10
                after="$(boot_id "$left" "${ko[@]}" "${admin}@${HOST}")" && [ "$after" != "$before" ] && break
            done
            left=$((deadline - SECONDS))
            [ "$left" -le 120 ] || left=120
            local state=""
            if [ "$left" -gt 0 ]; then
                state="$(timeout "$left" ssh "${ko[@]}" "${admin}@${HOST}" timeout "$left" systemctl is-system-running --wait </dev/null 2>/dev/null)" || true
            fi
            [[ "$state" = running || "$state" = degraded ]] || log "提醒：等待 ${HOST} 開機就緒逾時，繼續執行"
            REBOOTED=1
            run_phase "${admin}@${HOST}" reboot "$UNTIL" "$key" 0
            [ "$PHASE_RC" -ne 5 ] || die "重開後仍需重開機，請查看主控台，修好後加 --from reboot 接著做"
        fi
        if [ "$PHASE_RC" -eq 4 ]; then
            echo "${HOST} 請重開機後加 --from reboot 接著做" >&2
            exit 4
        fi
    fi
    [ "$has_verify" -eq 0 ] || client_checks "$admin" "${route[@]}"
    [ "${PHASE_RC:-0}" -eq 0 ] || { echo "錯誤:${HOST} 的步驟都完成了,但驗證有問題(看上面的 NG)" >&2; exit 2; }
    log "${HOST} 上線完成"
}

client_checks() {
    local admin="$1" o=("${HK_OPTS[@]}" "${@:2}" -o BatchMode=yes -o ControlPath=none -o ConnectTimeout=10) out bad=0
    [[ "$(skip_set)" != *",admin,"* ]] || return 0
    identity_opts o "$admin"
    local key_opts=()
    [ -z "$SESSION_USER" ] || key_opts=(-o PreferredAuthentications=publickey)
    log "從這台電腦檢查管理帳號 ${admin}"
    if ssh "${o[@]}" "${key_opts[@]}" "${admin}@${HOST}" true </dev/null >/dev/null 2>&1; then echo "  OK   ${admin} 用 key 登入成功"
    else echo "  NG   ${admin} 用 key 登入失敗"; bad=1; fi
    admin="$(cfg ADMIN_USER)"
    out="$(ssh "${o[@]}" -o PubkeyAuthentication=no "${admin}@${HOST}" true </dev/null 2>&1 || true)"
    if [[ "$out" == *"Permission denied (publickey)"* ]]; then echo "  OK   ${admin} 不接受密碼登入"
    else echo "  NG   ${admin} 的密碼登入沒有被拒絕:$(tail -1 <<< "$out")"; bad=1; fi
    [ "$bad" -eq 0 ] || PHASE_RC=2
}

info_main() {
    load_config
    local skip
    skip="$(skip_set)"
    [ -n "$(cfg PORT_POLICY)" ] || [[ "$skip" == *",portpolicy,"* ]] || skip+="portpolicy,"
    echo "steps ${STEPS[*]}"
    echo "shares $(if wants_folders; then folder_shares; fi)"
    echo "admin $(cfg ADMIN_USER)"
    echo "identity $(home_path "$(cfg SSH_IDENTITY)")"
    if [ -n "${C[ADMIN_PW_NAS]:-}" ]; then
        echo "admin-pw-nas ${C[ADMIN_PW_NAS]}"
        echo "nas-ssh ${C[NAS_SSH]}"
    fi
    [ -z "$SESSION_USER" ] || echo "session $SESSION_USER"
    echo "skip $(tr -s ',' <<< "$skip" | sed 's/^,//; s/,$//')"
    echo "rootless $(cls ROOTLESS yes)"
    echo "docker $(cls DOCKER remove)"
    echo "gpu $(cls GPU no)"
    echo "allow $(cls ALLOW)"
    echo "ldap-check $(cfg LDAP_CHECK_USER)"
}

parse "$@"
case "$MODE" in here) here_main ;; info) info_main ;; *) remote_main ;; esac
