#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
建立本機管理帳號:只能用 key 從實驗室網段 SSH 登入,
在機器前面可以用密碼登入,有 sudo(有 docker 群組時也加入)。

用法(在目標機器上,用 root 執行):
  sudo bash admin-account.sh here  --user NAME --pubkey FILE --subnet CIDR [--uid N] [--dry-run]
  sudo bash admin-account.sh check --user NAME --subnet CIDR [--pubkey FILE]

  --user NAME     帳號名稱
  --pubkey FILE   要放進 authorized_keys 的公鑰檔(可以有多行)
  --subnet CIDR   允許 SSH 連入的網段,例如 192.0.2.0/24
  --uid N         UID 與 GID(5000 以上);預設用 5000 以上第一個沒被用的編號
  --password-file FILE  帳號還沒有密碼時,用這個檔案(600,第一行)設定密碼,不用終端機
  --password-hash-stdin  從標準輸入讀一行 SHA-512 crypt 雜湊，只設定尚未有密碼的帳號，不能搭配 --password-file
  --dry-run       只顯示會做什麼,不修改

會做的事:
  - 建立帳號(UID 與 GID 相同,家目錄 /home/NAME),加入 sudo 群組
  - 寫入 /etc/ssh/sshd_config.d/50-NAME.conf:這個帳號只能用 key、網段外的連線拒絕
  - sshd -t 檢查失敗時還原 drop-in,不重新載入 sshd
  - 用 sshd -T 確認設定真的生效,其他帳號的設定沒有改變
  - 帳號還沒有密碼時,在終端機上用 passwd 設定(sudo 與主控台登入要用);沒有終端機時只提醒
sshd_config 沒有 Include /etc/ssh/sshd_config.d/*.conf 時停止,不建立帳號。
TXT
    exit "${1:-1}"
}

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }
warn() { echo "警告:$*" >&2; }

USER_NAME=""; PUBKEY=""; SUBNET=""; WANT_UID=""; DRY=0; PW_FILE=""; HASH_STDIN=0
UID_START=5000
STAMP="$(date +%Y%m%d)"
SSHD_CONFIG="/etc/ssh/sshd_config"
DROPIN_DIR="/etc/ssh/sshd_config.d"
SSHD="$(command -v sshd 2>/dev/null || echo /usr/sbin/sshd)"

parse() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --user)    USER_NAME="${2:?}"; shift 2 ;;
            --pubkey)  PUBKEY="${2:?}"; shift 2 ;;
            --subnet)  SUBNET="${2:?}"; shift 2 ;;
            --uid)     WANT_UID="${2:?}"; shift 2 ;;
            --password-hash-stdin) HASH_STDIN=1; shift ;;
            --password-file) PW_FILE="${2:?}"; shift 2 ;;
            --dry-run) DRY=1; shift ;;
            -h|--help) usage 0 ;;
            *)         die "不認得的參數:$1(請看 --help)" ;;
        esac
    done
    [[ "$USER_NAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "--user 不合規則:${USER_NAME:-<空白>}"
    [[ "$SUBNET" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})/([0-9]|[12][0-9]|3[0-2])$ ]] \
        || die "--subnet 要是 IPv4 CIDR,例如 192.0.2.0/24:${SUBNET:-<空白>}"
    local o; for o in "${BASH_REMATCH[@]:1:4}"; do [ "$o" -le 255 ] || die "--subnet 不合規則:$SUBNET"; done
    [ "${SUBNET#*/}" -gt 0 ] || die "--subnet 不能是 /0"
    [ "$(net_addr)" = "${SUBNET%/*}" ] || die "--subnet 要寫網路位址,例如 $(net_addr)/${SUBNET#*/}"
    if [ -n "$WANT_UID" ]; then
        [[ "$WANT_UID" =~ ^[0-9]+$ ]] && [ "$WANT_UID" -ge "$UID_START" ] && [ "$WANT_UID" -lt 60000 ] \
            || die "--uid 要介於 ${UID_START} 和 59999 之間"
    fi
    DROPIN="$DROPIN_DIR/50-${USER_NAME}.conf"
    if [ -n "$PW_FILE" ]; then
        [ "$HASH_STDIN" = 0 ] || die "--password-hash-stdin 和 --password-file 不能一起用"
        [ -r "$PW_FILE" ] || die "讀不到 --password-file:$PW_FILE"
        case "$(stat -c %a "$PW_FILE")" in 600|400) ;; *) die "--password-file 的權限要是 600(chmod 600 $PW_FILE)" ;; esac
    fi
}

net_addr() {
    local net="${SUBNET%/*}" bits="${SUBNET#*/}" mask
    mask=$(( bits == 0 ? 0 : (0xFFFFFFFF << (32-bits)) & 0xFFFFFFFF ))
    int2ip $(( $(ip2int "$net") & mask ))
}
ip2int() { local IFS=.; read -r a b c d <<< "$1"; echo $(( (a<<24)|(b<<16)|(c<<8)|d )); }
int2ip() { echo "$(( ($1>>24)&255 )).$(( ($1>>16)&255 )).$(( ($1>>8)&255 )).$(( $1&255 ))"; }
in_subnet() {
    local net="${SUBNET%/*}" bits="${SUBNET#*/}" mask
    mask=$(( bits == 0 ? 0 : (0xFFFFFFFF << (32-bits)) & 0xFFFFFFFF ))
    [ $(( $(ip2int "$1") & mask )) -eq $(( $(ip2int "$net") & mask )) ]
}
inside_ip() {
    local net="${SUBNET%/*}" bits="${SUBNET#*/}" mask base
    mask=$(( bits == 0 ? 0 : (0xFFFFFFFF << (32-bits)) & 0xFFFFFFFF ))
    base=$(( $(ip2int "$net") & mask ))
    [ "$bits" -ge 31 ] && int2ip "$base" || int2ip $(( base + 1 ))
}
outside_ip() { local c; for c in 198.51.100.1 203.0.113.1 192.0.2.1; do in_subnet "$c" || { echo "$c"; return; }; done; }

eff() { "$SSHD" -T -C "user=$1,host=onboard-check,addr=$2" 2>/dev/null; }

dropin_text() {
    cat <<TXT
Match User ${USER_NAME}
    AuthenticationMethods publickey
    PasswordAuthentication no
    KbdInteractiveAuthentication no
Match User ${USER_NAME} Address *,!${SUBNET}
    DenyUsers ${USER_NAME}
TXT
}

vals() { awk -v k="$1" '$1==k{for(i=2;i<=NF;i++) print $i}' <<< "$2"; }

glob_re() { sed -e 's/[][\.^$+(){}|]/\\&/g' -e 's/\*/.*/g' -e 's/?/./g' <<< "$1"; }
glob_match() { local re; re="$(glob_re "$1")"; [[ "$2" =~ ^${re}$ ]]; }

host_match() {
    local pat="$1" addr="$2"
    if [[ "$pat" == */* ]]; then
        [[ "$pat" =~ ^[0-9.]+/([0-9]|[12][0-9]|3[0-2])$ ]] || return 1
        local bits="${pat#*/}" mask
        mask=$(( bits == 0 ? 0 : (0xFFFFFFFF << (32-bits)) & 0xFFFFFFFF ))
        [ $(( $(ip2int "$addr") & mask )) -eq $(( $(ip2int "${pat%/*}") & mask )) ]
    else
        glob_match "$pat" "$addr"
    fi
}

user_match() {
    local pat="$1" user="$2" addr="$3"
    if [[ "$pat" == *@* ]]; then
        glob_match "${pat%%@*}" "$user" && host_match "${pat#*@}" "$addr"
    else
        glob_match "$pat" "$user"
    fi
}

any_user() {
    local list="$1" user="$2" addr="$3" p
    while read -r p; do [ -n "$p" ] && user_match "$p" "$user" "$addr" && return 0; done <<< "$list"
    return 1
}

any_group() {
    local list="$1" p g; shift
    while read -r p; do
        [ -n "$p" ] || continue
        for g in "$@"; do glob_match "$p" "$g" && return 0; done
    done <<< "$list"
    return 1
}

sshd_effective_ok() {
    local in out grps=() l ia oa
    ia="$(inside_ip)"; oa="$(outside_ip)"
    in="$(eff "$USER_NAME" "$ia")"
    out="$(eff "$USER_NAME" "$oa")"
    if id "$USER_NAME" >/dev/null 2>&1; then read -ra grps <<< "$(id -nG "$USER_NAME")"; else grps=(sudo); fi
    grep -qx 'authenticationmethods publickey' <<< "$in" || { echo "網段內登入沒有限制只能用 key"; return 1; }
    grep -qx 'passwordauthentication no' <<< "$in" || { echo "網段內登入還接受密碼"; return 1; }
    l="$(vals denyusers "$in")"
    ! any_user "$l" "$USER_NAME" "$ia" || { echo "網段內登入被 DenyUsers 擋掉"; return 1; }
    l="$(vals denygroups "$in")"
    ! any_group "$l" "${grps[@]}" || { echo "網段內登入被 DenyGroups 擋掉"; return 1; }
    l="$(vals allowusers "$in")"
    [ -z "$l" ] || any_user "$l" "$USER_NAME" "$ia" || { echo "AllowUsers 沒有包含 ${USER_NAME},網段內也登入不了"; return 1; }
    l="$(vals allowgroups "$in")"
    [ -z "$l" ] || any_group "$l" "${grps[@]}" || { echo "AllowGroups 沒有包含 ${USER_NAME} 的群組,網段內也登入不了"; return 1; }
    l="$(vals denyusers "$out")"
    any_user "$l" "$USER_NAME" "$oa" || { echo "網段外的連線沒有被拒絕"; return 1; }
}

free_id() { ! getent passwd "$1" >/dev/null && ! getent group "$1" >/dev/null; }

pick_uid() {
    if [ -n "$WANT_UID" ]; then free_id "$WANT_UID" || die "UID/GID ${WANT_UID} 已經被使用"; echo "$WANT_UID"; return; fi
    local n="$UID_START"
    while ! free_id "$n"; do n=$((n+1)); [ "$n" -lt 60000 ] || die "5000~59999 沒有可用的編號"; done
    echo "$n"
}

key_lines() { grep -E '^(ssh-|ecdsa-|sk-)' "$PUBKEY"; }

install_keys() {
    local home dir f line body
    home="$(getent passwd "$USER_NAME" | cut -d: -f6)"
    dir="$home/.ssh"; f="$dir/authorized_keys"
    install -d -m0700 -o "$USER_NAME" -g "$(id -g "$USER_NAME")" "$dir"
    [ -f "$f" ] || install -m0600 -o "$USER_NAME" -g "$(id -g "$USER_NAME")" /dev/null "$f"
    while IFS= read -r line; do
        body="$(awk '{print $2}' <<< "$line")"
        if grep -qF -- "$body" "$f"; then log "authorized_keys 已有這把 key"; else log "加入 key 到 $f"; printf '%s\n' "$line" >> "$f"; fi
    done < <(key_lines)
    chown "$USER_NAME:$(id -g "$USER_NAME")" "$f"; chmod 0600 "$f"
}

write_dropin() {
    local want prev=""
    want="$(dropin_text)"
    if [ "$(cat "$DROPIN" 2>/dev/null)" = "$want" ]; then log "$DROPIN 已經正確"; return 0; fi
    if [ -e "$DROPIN" ]; then
        [ -e "$DROPIN.bak-$STAMP" ] || cp -a "$DROPIN" "$DROPIN.bak-$STAMP"
        prev="$(mktemp)"; cp -a "$DROPIN" "$prev"
    fi
    log "寫入 $DROPIN"
    printf '%s\n' "$want" > "$DROPIN"; chmod 0644 "$DROPIN"
    if ! "$SSHD" -t 2>&1; then
        if [ -n "$prev" ]; then cat "$prev" > "$DROPIN"; rm -f "$prev"; else rm -f "$DROPIN"; fi
        die "sshd -t 檢查失敗,已把 ${DROPIN} 還原成這次執行前的內容,沒有重新載入 sshd"
    fi
    [ -z "$prev" ] || rm -f "$prev"
    log "重新載入 sshd"
    systemctl reload ssh 2>/dev/null || systemctl reload sshd
}

here() {
    local password_hash
    if [ "$HASH_STDIN" = 1 ]; then
        set +x
        export -n password_hash
        IFS= read -r password_hash || die "讀不到密碼雜湊"
        [[ "$password_hash" =~ ^\$6\$[./A-Za-z0-9]{1,16}\$[./A-Za-z0-9]{86}$ ]] || die "密碼雜湊格式不對"
    fi
    [ "$DRY" -eq 1 ] || [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    [ -r "$PUBKEY" ] || die "讀不到公鑰檔:${PUBKEY:-<空白>}"
    key_lines >/dev/null && ssh-keygen -l -f "$PUBKEY" >/dev/null 2>&1 || die "$PUBKEY 不是 SSH 公鑰"
    grep -Eiq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config\.d/\*\.conf' "$SSHD_CONFIG" \
        || die "$SSHD_CONFIG 沒有 Include /etc/ssh/sshd_config.d/*.conf,drop-in 不會生效;先補上 Include 再執行"
    getent group sudo >/dev/null || die "沒有 sudo 群組"
    local uid="" groups=sudo before
    getent group docker >/dev/null && groups=sudo,docker
    if id "$USER_NAME" >/dev/null 2>&1; then
        [ "$(id -u "$USER_NAME")" -ge "$UID_START" ] || warn "${USER_NAME} 的 UID $(id -u "$USER_NAME") 小於 ${UID_START},會和 LDAP 或 fix-local-uid 的範圍衝突"
        log "${USER_NAME} 已存在,確認群組 ${groups}"
    else
        uid="$(pick_uid)"
        log "建立 ${USER_NAME}(UID/GID ${uid},群組 ${groups})"
    fi
    if [ "$DRY" -eq 1 ]; then
        echo "  (dry-run) authorized_keys 加入 $(key_lines | wc -l) 把 key"
        echo "  (dry-run) 寫入 $DROPIN:"; dropin_text | sed 's/^/    /'
        return 0
    fi
    "$SSHD" -t || die "目前的 sshd 設定就有錯,先修好再執行"
    before="$(eff onboard-probe "$(inside_ip)")"
    write_dropin
    if [ -n "$uid" ]; then
        groupadd -g "$uid" "$USER_NAME"
        useradd -m -u "$uid" -g "$uid" -s /bin/bash -G "$groups" "$USER_NAME"
    else
        usermod -aG "$groups" "$USER_NAME"
    fi
    install_keys
    sshd_effective_ok || die "sshd 設定沒有生效,請檢查 $DROPIN 與 sshd_config 的順序"
    [ "$(eff onboard-probe "$(inside_ip)")" = "$before" ] || die "其他帳號的 sshd 設定改變了,請檢查 $DROPIN"
    case "$(passwd -S "$USER_NAME" 2>/dev/null | awk '{print $2}')" in
        P) ;;
        *)  if [ -n "$PW_FILE" ]; then log "用密碼檔設定 ${USER_NAME} 的密碼(sudo 與主控台登入用,SSH 不接受密碼)"
                printf '%s:%s\n' "$USER_NAME" "$(head -n1 "$PW_FILE")" | chpasswd || die "${USER_NAME} 的密碼沒有設定成功"
            elif [ "$HASH_STDIN" = 1 ]; then
                printf '%s:%s\n' "$USER_NAME" "$password_hash" | chpasswd -e || die "${USER_NAME} 的密碼沒有設定成功"
            elif [ -t 0 ]; then log "設定 ${USER_NAME} 的密碼(sudo 與主控台登入用,SSH 不接受密碼)"; passwd "$USER_NAME"
            else warn "${USER_NAME} 還沒有密碼:在機器前面執行 sudo passwd ${USER_NAME}(sudo 要用)"; fi ;;
    esac
    log "${USER_NAME} 完成:只能用 key、只接受 ${SUBNET} 的 SSH 連線"
}

check() {
    local bad=0 f
    id "$USER_NAME" >/dev/null 2>&1 || { echo "沒有 ${USER_NAME} 這個帳號"; return 1; }
    [ "$(id -u "$USER_NAME")" -ge "$UID_START" ] || { echo "${USER_NAME} 的 UID 小於 ${UID_START}"; bad=1; }
    id -nG "$USER_NAME" | grep -qw sudo || { echo "${USER_NAME} 不在 sudo 群組"; bad=1; }
    f="$(getent passwd "$USER_NAME" | cut -d: -f6)/.ssh/authorized_keys"
    [ -s "$f" ] || { echo "${USER_NAME} 沒有 authorized_keys"; bad=1; }
    sshd_effective_ok || bad=1
    if [ -n "$PUBKEY" ]; then
        local expected actual fp missing=()
        expected="$(ssh-keygen -lf "$PUBKEY" 2>/dev/null | awk '{print $2}')" || die "讀不到 SSH 公鑰：$PUBKEY"
        actual="$(ssh-keygen -lf "$f" 2>/dev/null | awk '{print $2}')" || actual=""
        while IFS= read -r fp; do
            grep -Fxq -- "$fp" <<< "$actual" || missing+=("$fp")
        done <<< "$expected"
        if [ "${#missing[@]}" -gt 0 ]; then echo "$USER_NAME 的 authorized_keys 缺少公鑰：${missing[*]}"; bad=1; fi
    fi
    [ "$bad" -eq 0 ] && echo "${USER_NAME}:只能用 key、只接受 ${SUBNET}"
    return "$bad"
}

cmd="${1:-}"; [ $# -gt 0 ] && shift
case "$cmd" in
    here)  parse "$@"; here ;;
    check) parse "$@"; check ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
