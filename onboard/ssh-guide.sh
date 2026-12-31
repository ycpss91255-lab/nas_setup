#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
依 SSSD 可登入群組製作 SSH 連線說明。

用法:
  bash ssh-guide.sh collect --hosts FILE [--password-file FILE] [--ssh-opt OPT]...
  bash ssh-guide.sh build --template FILE --map FILE --access FILE --out DIR [--pdf-cmd CMD]
  bash ssh-guide.sh publish --out DIR --map FILE --nas ADDR --dest DIR [--gid-host ADDR] [--admin-group NAME] [--dry-run]

  collect  主機清單每行「主機名稱 ssh目的地」。輸出以 Tab 分隔的主機名稱與群組清單，有略過時回傳 3。
  build    對照檔每行「代號=群組」。轉檔指令從 stdin 讀 Markdown tar，從 stdout 回傳 PDF tar。
  publish  發布對照檔列出的指南到既有目錄。--gid-host 指定透過 SSH 查詢群組 GID 的主機，預設在 NAS 查詢。--dry-run 只列出遠端指令。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }

HOSTS="" PASSWORD_FILE="" TEMPLATE="" MAP="" ACCESS="" OUT="" PDF_CMD=""
NAS="" DEST="" GID_HOST="" ADMIN=administrators DRY=0
SSH_OPTS=() CODES=()
declare -A GROUP_MAP=() GIDS=()

parse() {
    while (($#)); do
        case "$1" in
            -h|--help) usage 0 ;;
            --dry-run) [[ $ACTION == publish ]] || usage; DRY=1; shift; continue ;;
        esac
        [[ -n ${2:-} ]] || die "參數不完整:$1"
        case "$ACTION:$1" in
            collect:--hosts) HOSTS=$2 ;;
            collect:--password-file) PASSWORD_FILE=$2 ;;
            collect:--ssh-opt) SSH_OPTS+=("$2") ;;
            build:--template) TEMPLATE=$2 ;;
            build:--access) ACCESS=$2 ;;
            build:--pdf-cmd) PDF_CMD=$2 ;;
            build:--map|publish:--map) MAP=$2 ;;
            build:--out|publish:--out) OUT=$2 ;;
            publish:--nas) NAS=$2 ;;
            publish:--gid-host) GID_HOST=$2 ;;
            publish:--dest) DEST=$2 ;;
            publish:--admin-group) ADMIN=$2 ;;
            *) die "不認得的參數:$1(請看 --help)" ;;
        esac
        shift 2
    done
}

read_config() {
    local cmd="sh -c 'cat /etc/sssd/sssd.conf; cat /etc/sssd/conf.d/*.conf 2>/dev/null; true'"
    local ssh=(ssh -o BatchMode=yes -o ConnectTimeout=5 "${SSH_OPTS[@]}" -- "$1")
    if [[ -n $PASSWORD_FILE ]]; then
        { cat -- "$PASSWORD_FILE" && echo; } | "${ssh[@]}" "sudo -S -p '' $cmd"
    else
        "${ssh[@]}" "$cmd" </dev/null
    fi
}

collect() {
    local host target extra groups status=0
    [[ -f $HOSTS && -r $HOSTS ]] || die "讀不到主機清單:$HOSTS"
    [[ -z $PASSWORD_FILE || ( -f $PASSWORD_FILE && -r $PASSWORD_FILE ) ]] || die "讀不到密碼檔:$PASSWORD_FILE"
    while read -r host target extra || [[ -n $host ]]; do
        [[ -z $host || $host == '#'* ]] && continue
        [[ -n $target && -z $extra ]] || die "主機清單格式不對:$host"
        if groups=$(read_config "$target" | awk '
            /^[[:space:]]*simple_allow_groups[[:space:]]*=/ {
                sub(/^[^=]*=/, "")
                gsub(/[[:space:]]/, "")
                groups = $0
            }
            END { if (!length(groups)) exit 1; print groups }
        '); then
            printf '%s\t%s\n' "$host" "$groups"
        else
            echo "略過 $host:連線失敗或讀不到可登入群組" >&2
            status=3
        fi
    done < "$HOSTS"
    return "$status"
}

load_map() {
    local line code group LC_ALL=C
    [[ -n $OUT ]] || die "要給 --out"
    [[ -f $MAP && -r $MAP ]] || die "讀不到對照檔:$MAP"
    while IFS= read -r line || [[ -n $line ]]; do
        [[ $line =~ ^([a-z0-9-]+)=([^=,:]+)$ ]] || die "對照檔格式不對:$line"
        code=${BASH_REMATCH[1]}
        group=${BASH_REMATCH[2]}
        [[ ! -v GROUP_MAP[$code] ]] || die "代號重複:$code"
        CODES+=("$code")
        GROUP_MAP[$code]=$group
    done < "$MAP"
    (("${#CODES[@]}")) || die "對照檔是空的"
}

render() {
    local code
    for code in "${CODES[@]}"; do
        mkdir -- "$WORK/$code"
        : > "$WORK/$code/filter"
    done
    awk -F '\t' -v dir="$WORK" '
        FILENAME == ARGV[1] {
            split($0, pair, "=")
            group[pair[1]] = pair[2]
            next
        }
        FILENAME == ARGV[2] {
            hosts[$1] = 1
            n = split($2, list, ",")
            for (i = 1; i <= n; i++) allowed[$1, list[i]] = 1
            next
        }
        {
            if (!table && /^[[:space:]]*\|[[:space:]]*:?-+:?[[:space:]]*\|/) {
                table = 1
                next
            }
            if (!/^[[:space:]]*\|/) table = 0
            if (!table) next
            split($0, cells, /\|/)
            row = cells[2]
            gsub(/^[[:space:]`]+|[[:space:]`]+$/, "", row)
            seen[row] = 1
            for (code in group) {
                if ((row, group[code]) in allowed) {
                    count[code]++
                } else {
                    file = dir "/" code "/filter"
                    print FNR "d" > file
                }
            }
        }
        END {
            for (host in hosts)
                if (!(host in seen)) print "範本沒有 " host > "/dev/stderr"
            for (code in group)
                if (!count[code]) {
                    print "錯誤:代號 " code " 沒有可列出的主機" > "/dev/stderr"
                    exit 1
                }
        }
    ' "$MAP" "$ACCESS" "$TEMPLATE"
    for code in "${CODES[@]}"; do
        sed -f "$WORK/$code/filter" -- "$TEMPLATE" > "$WORK/$code/連線說明.md"
        rm -- "$WORK/$code/filter"
    done
}

convert_pdf() {
    local md pdf
    mkdir "$WORK/pdf"
    (cd -- "$OUT" && find . -type f -name '*.md' -print0) > "$WORK/list"
    tar -C "$OUT" -cf - --null -T "$WORK/list" | bash -c "$PDF_CMD" | tar -C "$WORK/pdf" -xf -
    while IFS= read -r -d '' md; do
        pdf=${md%.md}.pdf
        [[ -f $WORK/pdf/$pdf && ! -L $WORK/pdf/$pdf ]] || die "轉檔缺少 $pdf"
    done < "$WORK/list"
    while IFS= read -r -d '' md; do
        pdf=${md%.md}.pdf
        mv -fT -- "$WORK/pdf/$pdf" "$OUT/$pdf"
    done < "$WORK/list"
}

build() {
    local code
    [[ -f $TEMPLATE && -r $TEMPLATE ]] || die "讀不到範本:$TEMPLATE"
    [[ -f $ACCESS && -r $ACCESS ]] || die "讀不到登入清單:$ACCESS"
    WORK=$(mktemp -d)
    trap 'rm -rf -- "$WORK"' EXIT
    render
    mkdir -p -- "$OUT"
    for code in "${CODES[@]}"; do
        rm -rf -- "${OUT:?}/${code:?}"
        mv -- "$WORK/$code" "$OUT/$code"
    done
    if [[ -n $PDF_CMD ]]; then convert_pdf; fi
}

quote() {
    printf "'%s'" "${1//\'/\'\\\'\'}"
}

lookup_gids() {
    local code group gid entries cmd='getent group' LC_ALL=C
    local -A by_group=()
    for code in "${CODES[@]}"; do
        cmd+=" $(quote "${GROUP_MAP[$code]}")"
        if ((DRY)); then GIDS[$code]="<gid:$code>"; fi
    done
    if ((DRY)); then
        printf 'ssh -o BatchMode=yes -- %s %s\n' "$(quote "$GID_HOST")" "$(quote "$cmd")"
        return
    fi
    entries=$(ssh -o BatchMode=yes -- "$GID_HOST" "$cmd" </dev/null) || die "查詢群組 gid 失敗"
    while IFS=: read -r group _ gid _; do
        [[ -n $group && $gid =~ ^[0-9]+$ ]] || die "群組 gid 不合法:$group"
        by_group[$group]=$gid
    done <<< "$entries"
    for code in "${CODES[@]}"; do
        group=${GROUP_MAP[$code]}
        GIDS[$code]=${by_group[$group]:-}
        [[ -n ${GIDS[$code]} ]] || die "查不到 $code 的群組"
    done
}

remote_commands() {
    local i code
    cat <<SH
set -eu
dest=$(quote "$DEST")
admin=$(quote "$ADMIN")
[ -d "\$dest" ] || { echo "錯誤:目的地不存在:\$dest" >&2; exit 1; }
CDPATH='' cd -- "\$dest"
umask 077
SH
    for i in "${!CODES[@]}"; do
        code=${CODES[i]}
        if [[ -n $GID_HOST ]]; then
            printf "gid%s='%s'\n" "$i" "${GIDS[$code]}"
        else
            cat <<SH
entry=\$(getent group $(quote "${GROUP_MAP[$code]}")) || { echo '錯誤:查不到 $code 的群組' >&2; exit 1; }
gid$i=\$(printf '%s\n' "\$entry" | cut -s -d: -f3)
case "\$gid$i" in ''|*[!0-9]*) echo '錯誤:$code 的 gid 不合法' >&2; exit 1 ;; esac
SH
        fi
        echo "[ ! -L './$code' ] || exit 1"
    done
    cat <<'SH'
tmp=$(mktemp -d ./.guide.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
tar -C "$tmp" -xf -
SH
    for i in "${!CODES[@]}"; do
        code=${CODES[i]}
        cat <<SH
gid=\$gid$i
mkdir -p './$code'
setfacl -b './$code'
setfacl -k './$code'
chmod 750 './$code'
setfacl -m "g:\$admin:r-x,g:\$gid:r-x" './$code'
setfacl -d -m "g:\$admin:r-x,g:\$gid:r-x" './$code'
(
    cd "\$tmp"
    setfacl -b './$code/連線說明.md' './$code/連線說明.pdf'
    chmod 640 './$code/連線說明.md' './$code/連線說明.pdf'
    setfacl -m "g:\$admin:r--,g:\$gid:r--" './$code/連線說明.md' './$code/連線說明.pdf'
    mv './$code/連線說明.md' './$code/連線說明.pdf' '../$code/'
)
SH
    done
}

publish() {
    local code file cmd
    local files=()
    [[ -n $NAS && -n $DEST ]] || die "要給 --nas 和 --dest"
    [[ $ADMIN != *[:,]* && $ADMIN != *$'\n'* ]] || die "管理群組格式不對"
    if [[ -n $GID_HOST ]]; then lookup_gids; fi
    cmd=$(remote_commands)
    if ((DRY)); then
        printf '%s\n' "$cmd"
        return
    fi
    for code in "${CODES[@]}"; do
        for file in "$code"/連線說明.{md,pdf}; do
            [[ -f $OUT/$file && ! -L $OUT/$file ]] || die "缺少一般檔案:$OUT/$file"
            files+=("$file")
        done
    done
    tar -C "$OUT" -cf - -- "${files[@]}" | ssh -- "$NAS" "$cmd"
}

ACTION=${1:-}
case "$ACTION" in
    -h|--help) usage 0 ;;
    collect|build|publish) shift ;;
    *) usage ;;
esac
parse "$@"
case "$ACTION" in
    collect) collect ;;
    build) load_map; build ;;
    publish) load_map; publish ;;
esac
