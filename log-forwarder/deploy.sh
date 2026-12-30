#!/usr/bin/env bash
set -euo pipefail

NAS="${NAS:-}"
SYSLOG_HOST="${SYSLOG_HOST:-}"
ROUTER_IP="${ROUTER_IP:-}"
REMOTE_DIR="${REMOTE_DIR:-/share/Container/log-forwarder}"
read -r -a SSH_CMD <<<"${SSH:-ssh}"

FILES=(compose.yaml fluent-bit.yaml docker-meta.lua)
YES=0
DRY_RUN=0
REMOVE=0

usage() {
    cat <<EOF
用法:[SSH="ssh <選項>"] $(basename "$0") --nas <SSH 目標> --syslog-host <NAS 的區網 IP> [--router-ip <IP>] [-y] [--dry-run]
      $(basename "$0") remove --nas <SSH 目標> [-y] [--dry-run]

把 log-forwarder 的設定上傳到 NAS 的 $REMOTE_DIR,再用 Container Station 的 docker compose 啟動。
重複執行是安全的：檔案沒變、權限正確、上次部署有完成，就不重建容器。

  remove           停止並移除部署，有備份就還原舊設定
  --nas <SSH 目標>  NAS 的 SSH 目標(可用 ~/.ssh/config 的名稱)
  --syslog-host <IP>
                   紀錄送到哪：填 NAS 自己的區網 IP(也可用環境變數 SYSLOG_HOST)。
                   不能填 127.0.0.1 等本機位址:QNAP 的 Syslog 伺服器會丟掉本機送來的紀錄。
                   會寫進 NAS 上的 $REMOTE_DIR/.env。
  --router-ip <IP> 也轉送路由器的 syslog(UDP 5514),只收這個來源 IP(也可用環境變數 ROUTER_IP)。
                   沒給就不轉送路由器;重跑時沒給會關掉路由器轉送。
  -y               不詢問，直接執行
  --dry-run        只列出要做的事，不改 NAS
EOF
}

[ "${1:-}" != remove ] || { REMOVE=1; shift; }
while [ $# -gt 0 ]; do
    case "$1" in
        --nas) [ $# -ge 2 ] || { usage >&2; exit 2; }; NAS="$2"; shift 2 ;;
        --syslog-host) [ $# -ge 2 ] || { usage >&2; exit 2; }; SYSLOG_HOST="$2"; shift 2 ;;
        --router-ip) [ $# -ge 2 ] || { usage >&2; exit 2; }; ROUTER_IP="$2"; shift 2 ;;
        -y|--yes) YES=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "不認得的參數:$1" >&2; usage >&2; exit 2 ;;
    esac
done
[ -n "$NAS" ] || { usage >&2; exit 2; }
if [ "$REMOVE" -eq 1 ]; then SYSLOG_HOST=""; ROUTER_IP=""; fi
[ "$REMOVE" -eq 1 ] || [ -n "$SYSLOG_HOST" ] || { echo "缺少 --syslog-host:請填 NAS 的區網 IP" >&2; usage >&2; exit 2; }

local_address() {
    local h n
    h="$(printf %s "$1" | tr '[:upper:]' '[:lower:]')"
    case "$h" in
        localhost | localhost.* | localhost6 | localhost6.* | ip6-localhost | ip6-loopback | 0.0.0.0 | 127.* | 0177.* | 00177.* | 0x7f.* | 0x07f.* | 0x007f.*) return 0 ;;
        *:*) [[ "$h" =~ ^[0:]*1?$ || "$h" =~ ^[0:]*ffff:(127\.|7f[0-9a-f]{2}:) ]]; return ;;
    esac
    if [[ "$h" =~ ^0x[0-9a-f]{1,8}$ ]]; then
        n=$((16#${h#0x}))
    elif [[ "$h" =~ ^0[0-7]{1,11}$ ]]; then
        n=$((8#$h))
    elif [[ "$h" =~ ^[0-9]{1,10}$ ]]; then
        n=$((10#$h))
    else
        return 1
    fi
    [ "$n" -eq 0 ] || [ $((n >> 24)) -eq 127 ]
}
case "$SYSLOG_HOST" in
    -* | *[!A-Za-z0-9.:-]*) echo "--syslog-host 只能有英數字、點、冒號、減號:$SYSLOG_HOST" >&2; exit 1 ;;
esac
case "$REMOTE_DIR" in
    /*) ;;
    *) echo "REMOTE_DIR 要是絕對路徑:$REMOTE_DIR" >&2; exit 1 ;;
esac
case "$REMOTE_DIR" in
    *[!A-Za-z0-9._/-]*) echo "REMOTE_DIR 只能有英數字、點、底線、斜線、減號:$REMOTE_DIR" >&2; exit 1 ;;
    */) echo "REMOTE_DIR 結尾不能有斜線:$REMOTE_DIR" >&2; exit 1 ;;
esac
case "$ROUTER_IP" in
    -* | *[!0-9.]*) echo "--router-ip 只能是 IPv4 位址:$ROUTER_IP" >&2; exit 1 ;;
esac
if local_address "$SYSLOG_HOST"; then
    echo "SYSLOG_HOST 不能是本機位址($SYSLOG_HOST):QNAP 的 Syslog 伺服器會丟掉 127.0.0.1 送來的紀錄，請填 NAS 的區網 IP" >&2
    exit 1
fi

UPLOADS=("${FILES[@]}" .env)
BACKUP="$REMOTE_DIR.before-deploy"
confirm() {
    if [ "$DRY_RUN" -eq 1 ]; then
        echo "(--dry-run,未變更 NAS)"
        exit 0
    fi
    if [ "$YES" -ne 1 ]; then
        read -r -p "確定執行?[y/N] " ans
        case "$ans" in y|Y|yes) ;; *) echo "取消"; exit 1 ;; esac
    fi
}
remote() { "${SSH_CMD[@]}" "$NAS" "$@" </dev/null; }
upload() { "${SSH_CMD[@]}" "$NAS" "$@"; }

DOCKER="$(remote 'p="$(getcfg container-station Install_Path -f /etc/config/qpkg.conf)"; [ -n "$p" ] && [ -x "$p/bin/docker" ] && echo "$p/bin/docker"')" || true
[ -n "$DOCKER" ] || { echo "NAS 上找不到 Container Station 的 docker,請先安裝 Container Station" >&2; exit 1; }

if [ "$REMOVE" -eq 0 ]; then
    cd "$(dirname "$0")"
    for f in "${FILES[@]}" images.lock; do
        [ -f "$f" ] || { echo "找不到 $f" >&2; exit 1; }
    done

    ENV_FILE="$(mktemp)"
    trap 'rm -f "$ENV_FILE"' EXIT
    printf 'SYSLOG_HOST=%s\n' "$SYSLOG_HOST" > "$ENV_FILE"
    [ -z "$ROUTER_IP" ] || printf 'ROUTER_IP=%s\n' "$ROUTER_IP" >> "$ENV_FILE"
    source_of() { if [ "$1" = .env ]; then echo "$ENV_FILE"; else echo "$1"; fi; }

    SSH="${SSH:-ssh}" DOCKER="$DOCKER" bash ../tools/check-images.sh --nas "$NAS" images.lock || exit 1
fi

DIR_KIND="$(remote "if [ -L '$REMOTE_DIR' ]; then echo link; elif [ ! -e '$REMOTE_DIR' ]; then echo missing; elif [ ! -d '$REMOTE_DIR' ]; then echo other; elif cd '$REMOTE_DIR' && [ -O . ]; then echo ok; else echo notmine; fi" || true)"
case "$DIR_KIND" in
    ok | missing) ;;
    link) echo "$REMOTE_DIR 是符號連結，不部署" >&2; exit 1 ;;
    notmine) echo "$REMOTE_DIR 不是 SSH 帳號擁有的，擁有者可以換掉裡面的檔案，不部署" >&2; exit 1 ;;
    other) echo "$REMOTE_DIR 不是資料夾，不部署" >&2; exit 1 ;;
    *) echo "查不到 $REMOTE_DIR 的狀態，不部署" >&2; exit 1 ;;
esac
if [ "$REMOVE" -eq 1 ]; then
    echo "停止並移除 $NAS 上的 log-forwarder,清理 $REMOTE_DIR 裡的部署檔案"
    echo "需要 $BACKUP 才能移除並還原，若有 compose.yaml 就啟動舊設定"
    confirm
    remote "set -e
        dir='$REMOTE_DIR'
        bak='$BACKUP'
        cleanup() {
            for f in ${UPLOADS[*]} .absent; do
                rm -f \"\$bak.removing/\$f\"
            done
            rm -f \"\$bak.removing/.deploy-backup\"
            rmdir \"\$bak.removing\"
        }
        reject_removing() {
            echo '$BACKUP.removing 已存在且不是 remove 留下的，不移除' >&2
            exit 1
        }
        if [ -e \"\$bak.removing\" ] || [ -L \"\$bak.removing\" ]; then
            if [ ! -d \"\$bak.removing\" ] || [ -L \"\$bak.removing\" ] || [ ! -O \"\$bak.removing\" ]; then
                reject_removing
            fi
            if [ ! -f \"\$bak.removing/.deploy-backup\" ] || [ -L \"\$bak.removing/.deploy-backup\" ]; then
                for f in \"\$bak.removing\"/* \"\$bak.removing\"/.[!.]* \"\$bak.removing\"/..?*; do
                    [ -e \"\$f\" ] || [ -L \"\$f\" ] || continue
                    reject_removing
                done
            fi
            cleanup
            if [ ! -e \"\$bak\" ] && [ ! -L \"\$bak\" ]; then
                exit 0
            fi
        fi
        if [ -L \"\$bak\" ] || [ ! -d \"\$bak\" ] || [ ! -O \"\$bak\" ]; then
            echo '無法確認備份目錄 $BACKUP,不移除' >&2
            exit 1
        fi
        for path in \"\$bak\"/* \"\$bak\"/.[!.]* \"\$bak\"/..?*; do
            [ -e \"\$path\" ] || [ -L \"\$path\" ] || continue
            name=\"\${path##*/}\"
            if [ -f \"\$path\" ] && [ ! -L \"\$path\" ]; then
                for f in ${UPLOADS[*]} .absent .deploy-backup; do
                    [ \"\$name\" != \"\$f\" ] || continue 2
                done
            fi
            echo \"\$bak 裡有不認得的檔案 \$name,不移除\" >&2
            exit 1
        done
        if [ -d \"\$dir\" ]; then
            cd \"\$dir\"
            if [ -f compose.yaml ] && [ ! -L compose.yaml ]; then
                LOG_FORWARDER_DIR='$REMOTE_DIR' '$DOCKER' compose -f compose.yaml down
            fi
            rm -f .redeploy-pending
            for f in ${UPLOADS[*]}; do
                rm -f \"\$f\" \".\$f.new\"
            done
            rmdir state 2>/dev/null || true
            for f in * .[!.]* ..?*; do
                [ -e \"\$f\" ] || [ -L \"\$f\" ] || continue
                echo \"保留 \$dir/\$f\"
            done
            cd /
            rmdir \"\$dir\" 2>/dev/null || true
        fi
        if [ ! -f \"\$bak/.absent\" ]; then
            mkdir -p \"\$dir\"
            cd \"\$dir\"
            [ -O . ] || { echo '$REMOTE_DIR 不是 SSH 帳號擁有的，不還原' >&2; exit 1; }
            { ! command -v setfacl >/dev/null 2>&1 || setfacl -b .; }
            chmod 755 .
            chmod ug-s,-t .
            for f in ${UPLOADS[*]}; do
                if [ -f \"\$bak/\$f\" ]; then cp -p \"\$bak/\$f\" .; fi
            done
            if [ -f compose.yaml ]; then
                LOG_FORWARDER_DIR='$REMOTE_DIR' '$DOCKER' compose -f compose.yaml up -d
            fi
        fi
        : > \"\$bak/.deploy-backup\"
        if [ -e \"\$bak.removing\" ] || [ -L \"\$bak.removing\" ]; then
            reject_removing
        fi
        mv \"\$bak\" \"\$bak.removing\"
        cleanup"
    exit 0
fi

CHANGED=()
for f in "${UPLOADS[@]}"; do
    local_sum="$(sha256sum "$(source_of "$f")" | cut -d' ' -f1)"
    remote_sum="$(remote "if [ -f '$REMOTE_DIR/$f' ] && [ ! -L '$REMOTE_DIR/$f' ]; then sha256sum '$REMOTE_DIR/$f' 2>/dev/null | cut -d' ' -f1; fi" || true)"
    [ "$local_sum" = "$remote_sum" ] || CHANGED+=("$f")
done
OWNER_OUT="$(remote "cd '$REMOTE_DIR' 2>/dev/null || { echo __end__; exit 0; }; for f in ${UPLOADS[*]}; do if [ -L \"\$f\" ]; then echo \"\$f\"; elif [ -e \"\$f\" ]; then [ -f \"\$f\" ] && [ -O \"\$f\" ] || echo \"\$f\"; fi; done; echo __end__" || true)"
[ "${OWNER_OUT##*__end__}" = "" ] && [[ "$OWNER_OUT" == *__end__ ]] || { echo "查不到 $REMOTE_DIR 裡檔案的擁有者，不部署" >&2; exit 1; }
while IFS= read -r n; do
    [ -n "$n" ] && [ "$n" != __end__ ] || continue
    case " ${CHANGED[*]} " in
        *" $n "*) ;;
        *) CHANGED+=("$n"); echo "注意:$REMOTE_DIR/$n 不是 SSH 帳號擁有的一般檔案(擁有者不對或是符號連結),內容相同也重新上傳(換成新檔)" >&2 ;;
    esac
done <<<"$OWNER_OUT"
PENDING="$(remote "if [ -e '$REMOTE_DIR/.redeploy-pending' ] || [ -L '$REMOTE_DIR/.redeploy-pending' ]; then echo yes; else echo no; fi" || true)"
case "$PENDING" in yes | no) ;; *) echo "查不到 $REMOTE_DIR 的部署標記，不部署" >&2; exit 1 ;; esac
RUNNING="$(remote "'$DOCKER' inspect -f '{{.State.Running}}' log-forwarder 2>/dev/null" || true)"
WANT_MODES="755 644 644 644 600"
PERM_FILES=". ${FILES[*]} .env"
KNOWN=" ${FILES[*]} .env state .redeploy-pending "
perm_now() {
    remote "cd '$REMOTE_DIR' 2>/dev/null || { echo missing; exit 0; }; stat -c '%a' $PERM_FILES 2>/dev/null | tr '\n' ' '; if command -v getfacl >/dev/null 2>&1 && command -v setfacl >/dev/null 2>&1; then o=\$(getfacl -s -p -P $PERM_FILES 2>/dev/null) || { echo err; exit 0; }; printf '%s\n' \"\$o\" | grep -c '^# file' || true; else echo noacl; fi" || echo err
}
PERM_NOW="$(perm_now)"
PERM_FIX=0
case "$PERM_NOW" in
    "$WANT_MODES 0" | "$WANT_MODES noacl" | missing) ;;
    *) PERM_FIX=1 ;;
esac
if [ "$PERM_FIX" -eq 1 ] && [ "${#CHANGED[@]}" -lt "${#UPLOADS[@]}" ]; then
    echo "注意:權限或 ACL 和預期不同(可能被放寬過，或少了檔案),別人可能還開著舊檔，全部重新上傳(換成新檔)並重建容器" >&2
    CHANGED=("${UPLOADS[@]}")
fi
if [ "$(remote "command -v getfacl >/dev/null 2>&1 && command -v setfacl >/dev/null 2>&1 && echo yes" || true)" != yes ]; then
    echo "NAS 上沒有 getfacl/setfacl,沒辦法檢查與拿掉額外的 ACL(上傳的檔案可能被其他帳號寫入),不部署" >&2
    exit 1
fi
check_state() {
    local kind
    kind="$(remote "cd '$REMOTE_DIR' 2>/dev/null || exit 0; if [ -L state ]; then echo link; elif [ -e state ] && [ ! -d state ]; then echo other; elif [ -d state ]; then [ \"\$(stat -c %u state)\" = 0 ] || echo 擁有者不是 root; m=\$(stat -c %a state); case \"\${m#\"\${m%???}\"}\" in 7[0145][0145]) ;; *) echo 權限不對 ;; esac; fi" || echo err)"
    [ -z "$kind" ] && return 0
    echo "$REMOTE_DIR/state 不安全($(printf '%s' "$kind" | tr '\n' ' ')),容器會把它當成可寫的暫存目錄掛進去。確認後手動刪掉再重跑" >&2
    return 1
}
check_state || exit 1
UNKNOWN=()
while IFS= read -r n; do
    [ -n "$n" ] || continue
    case "$KNOWN" in *" $n "*) ;; *) UNKNOWN+=("$n") ;; esac
done < <(remote "cd '$REMOTE_DIR' 2>/dev/null && ls -A" || true)
[ "${#UNKNOWN[@]}" -eq 0 ] || echo "注意:$REMOTE_DIR 裡有不認得的檔案:${UNKNOWN[*]}(不會處理，確認後手動刪掉)" >&2
prep_dir() {
    remote "[ ! -L '$REMOTE_DIR' ] && mkdir -p '$REMOTE_DIR' && cd '$REMOTE_DIR' && [ -O . ] && { ! command -v setfacl >/dev/null 2>&1 || setfacl -b .; } && chmod 755 . && chmod ug-s,-t ."
}
fix_perms() {
    remote "cd '$REMOTE_DIR' && { ! command -v setfacl >/dev/null 2>&1 || setfacl -b $PERM_FILES; } && chmod 755 . && chmod ug-s,-t . && chmod 644 ${FILES[*]} && chmod 600 .env" || return 1
    case "$(perm_now)" in
        "$WANT_MODES 0" | "$WANT_MODES noacl") return 0 ;;
        *) return 1 ;;
    esac
}

echo "NAS:$NAS"
echo "目錄:$REMOTE_DIR"
echo "Syslog:$SYSLOG_HOST:514(TCP)"
if [ -n "$ROUTER_IP" ]; then echo "路由器:$ROUTER_IP → UDP 5514"; else echo "路由器：不轉送"; fi
if [ "${#CHANGED[@]}" -eq 0 ]; then
    echo "要上傳的檔案：無(都和 NAS 上的一樣)"
else
    echo "要上傳的檔案:${CHANGED[*]}"
fi
if [ "${#CHANGED[@]}" -gt 0 ]; then
    echo "容器：重新建立 log-forwarder"
elif [ "$PENDING" = yes ]; then
    echo "容器：重新建立 log-forwarder(上次部署沒有完成)"
elif [ "$RUNNING" = "true" ]; then
    echo "容器:log-forwarder 已在執行，不變動"
else
    echo "容器：啟動 log-forwarder"
fi

[ "$PERM_FIX" -eq 0 ] || echo "權限：要修正(目錄 755、設定檔 644、.env 600,拿掉額外的 ACL)"
if [ "${#CHANGED[@]}" -eq 0 ] && [ "$RUNNING" = "true" ] && [ "$PERM_FIX" -eq 0 ] && [ "$PENDING" != yes ]; then
    echo "不需要變更"
    exit 0
fi
confirm

if [ "$DIR_KIND" = ok ]; then
    remote "set -e
        if [ ! -e '$BACKUP' ] && [ ! -L '$BACKUP' ]; then
            cd '$REMOTE_DIR'
            tmp=\$(mktemp -d '$BACKUP.XXXXXX')
            for f in ${UPLOADS[*]}; do
                if [ -f \"\$f\" ] && [ ! -L \"\$f\" ]; then cp -p \"\$f\" \"\$tmp/\"; fi
            done
            mv \"\$tmp\" '$BACKUP'
        fi"
fi
prep_dir || { echo "無法建立或收緊 $REMOTE_DIR(目錄要是 SSH 帳號擁有的)" >&2; exit 1; }
if [ "$DIR_KIND" = missing ]; then
    remote "set -e
        if [ ! -e '$BACKUP' ] && [ ! -L '$BACKUP' ]; then
            tmp=\$(mktemp -d '$BACKUP.XXXXXX')
            : > \"\$tmp/.absent\"
            mv \"\$tmp\" '$BACKUP'
        fi"
fi
if [ "${#CHANGED[@]}" -gt 0 ]; then
    remote "umask 077 && rm -f '$REMOTE_DIR/.redeploy-pending' && set -C && : > '$REMOTE_DIR/.redeploy-pending'" || { echo "無法在 $REMOTE_DIR 建立標記檔" >&2; exit 1; }
    PENDING=yes
fi
for f in "${CHANGED[@]}"; do
    upload "umask 077 && rm -f '$REMOTE_DIR/.$f.new' && set -C && cat > '$REMOTE_DIR/.$f.new' && if [ -L '$REMOTE_DIR/$f' ]; then rm -f '$REMOTE_DIR/$f'; elif [ -d '$REMOTE_DIR/$f' ]; then rm -f '$REMOTE_DIR/.$f.new'; echo '$REMOTE_DIR/$f 是資料夾' >&2; exit 3; fi && mv '$REMOTE_DIR/.$f.new' '$REMOTE_DIR/$f'" < "$(source_of "$f")" || { echo "無法上傳 $f" >&2; exit 1; }
done
fix_perms || { echo "無法修正 $REMOTE_DIR 的權限(修正後檢查仍不對)" >&2; exit 1; }
for f in "${UPLOADS[@]}"; do
    local_sum="$(sha256sum "$(source_of "$f")" | cut -d' ' -f1)"
    remote_sum="$(remote "if [ -f '$REMOTE_DIR/$f' ] && [ ! -L '$REMOTE_DIR/$f' ]; then sha256sum '$REMOTE_DIR/$f' 2>/dev/null | cut -d' ' -f1; fi" || true)"
    [ "$local_sum" = "$remote_sum" ] || { echo "收緊權限後 $REMOTE_DIR/$f 的內容和要部署的不同，不啟動容器。確認後重跑" >&2; exit 1; }
done
check_state || exit 1
[ "$PERM_FIX" -eq 0 ] || echo "權限已修正"
if [ "${#CHANGED[@]}" -eq 0 ] && [ "$RUNNING" = "true" ] && [ "$PENDING" != yes ]; then
    echo "log-forwarder 已在執行，設定沒變，不重建容器"
    exit 0
fi

if [ "${#CHANGED[@]}" -gt 0 ] || [ "$PENDING" = yes ]; then
    remote "cd '$REMOTE_DIR' && LOG_FORWARDER_DIR='$REMOTE_DIR' '$DOCKER' compose -f compose.yaml up -d --force-recreate"
else
    remote "cd '$REMOTE_DIR' && LOG_FORWARDER_DIR='$REMOTE_DIR' '$DOCKER' compose -f compose.yaml up -d"
fi

state() { remote "'$DOCKER' inspect -f '{{.State.Running}}' log-forwarder 2>/dev/null" || true; }
restarts() { remote "'$DOCKER' inspect -f '{{.RestartCount}}' log-forwarder 2>/dev/null" || true; }
fail() {
    echo "$1,最後的紀錄:" >&2
    remote "'$DOCKER' logs --tail 30 log-forwarder" >&2 || true
    exit 1
}
for _ in $(seq 1 15); do
    RUNNING="$(state)"
    [ "$RUNNING" = "true" ] && break
    sleep 2
done
[ "$RUNNING" = "true" ] || fail "log-forwarder 沒有在執行"
BEFORE="$(restarts)"
sleep "${READY_WAIT:-15}"
RUNNING="$(state)"
AFTER="$(restarts)"
[ "$RUNNING" = "true" ] && [ "$BEFORE" = "$AFTER" ] || fail "log-forwarder 啟動後一直重啟(設定可能有錯)"
remote "rm -f '$REMOTE_DIR/.redeploy-pending'" || true
echo "log-forwarder 已在執行。到 NAS 網頁 Syslog 伺服器 → Syslog 檢視器確認收到容器的紀錄(見 README「部署後確認」)。"
