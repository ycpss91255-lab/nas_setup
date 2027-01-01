#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
依 SSSD 可登入群組製作 SSH 連線說明。

用法:
  bash ssh-guide.sh collect --hosts FILE [--password-file FILE]
  bash ssh-guide.sh hostkeys --hosts FILE --domain DOMAIN
  bash ssh-guide.sh build --template FILE --map FILE --access FILE --known-hosts FILE --out DIR [--pdf-cmd CMD]
  bash ssh-guide.sh publish --out DIR --map FILE --nas ADDR --dest DIR --gid-host ADDR [--admin-group NAME] [--dry-run]

  collect  主機清單每行「主機名稱 ssh目的地」。輸出以 Tab 分隔的主機名稱與群組清單，有略過時回傳 3。
  hostkeys 使用相同主機清單，透過已驗證的 SSH 連線輸出 known_hosts，略過主機時回傳 3。
  build    對照檔每行「代號=群組」。每個代號產生 README.md、known_hosts 並複製 user-ssh-key.sh、user-ssh-key.ps1。轉檔指令從 stdin 讀 README.md 的 tar，從 stdout 回傳 README.pdf 的 tar。
  publish  發布 README.md、README.pdf、known_hosts 和 user-ssh-key.sh、user-ssh-key.ps1 到既有目錄。--gid-host 指定透過 SSH 查詢群組 GID 的主機。--dry-run 只列出遠端指令。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }

HOSTS="" PASSWORD_FILE="" TEMPLATE="" MAP="" ACCESS="" OUT="" PDF_CMD=""
NAS="" DEST="" GID_HOST="" ADMIN=administrators DRY=0 DOMAIN="" KNOWN=""
CODES=()
declare -A GROUP_MAP=() GIDS=()

parse() {
    while (($#)); do
        case "$1" in
            -h|--help) usage 0 ;;
            --dry-run) [[ $ACTION == publish ]] || usage; DRY=1; shift; continue ;;
        esac
        [[ -n ${2:-} ]] || die "參數不完整:$1"
        case "$ACTION:$1" in
            hostkeys:--domain) DOMAIN=$2 ;;
            build:--known-hosts) KNOWN=$2 ;;
            collect:--hosts|hostkeys:--hosts) HOSTS=$2 ;;
            collect:--password-file) PASSWORD_FILE=$2 ;;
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
    local cmd="sh -c 'set -e; cat /etc/sssd/sssd.conf; echo; dir=/etc/sssd/conf.d; if [ -d \"\$dir\" ]; then [ -r \"\$dir\" ] && [ -x \"\$dir\" ] || exit 1; fi; for file in \"\$dir\"/*.conf; do [ -e \"\$file\" ] || [ -L \"\$file\" ] || continue; cat \"\$file\"; echo; done'"
    local ssh=(ssh -o BatchMode=yes -o ConnectTimeout=5 -- "$1")
    if [[ -n $PASSWORD_FILE ]]; then
        { cat -- "$PASSWORD_FILE" && echo; } | "${ssh[@]}" "sudo -S -p '' $cmd"
    else
        "${ssh[@]}" "$cmd" </dev/null
    fi
}

read_hostkeys() {
    ssh -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=yes -- "$2" \
        'cat /etc/ssh/ssh_host_*_key.pub' </dev/null |
        LC_ALL=C awk -v host="$1.$DOMAIN" '
            $1 ~ /^(ssh-ed25519|ecdsa-sha2-[a-zA-Z0-9-]+|ssh-rsa)$/ &&
            $2 ~ /^[A-Za-z0-9+\/]+=?=?$/ && length($2) % 4 == 0 {
                print tolower(host), $1, $2
                valid = 1
            }
            END { if (!valid) exit 1 }
        '
}

collect() {
    local host target extra groups keys status=0
    [[ $ACTION != hostkeys || -n $DOMAIN ]] || die "要給 --domain"
    [[ -f $HOSTS && -r $HOSTS ]] || die "讀不到主機清單:$HOSTS"
    [[ -z $PASSWORD_FILE || ( -f $PASSWORD_FILE && -r $PASSWORD_FILE ) ]] || die "讀不到密碼檔:$PASSWORD_FILE"
    while read -r host target extra || [[ -n $host ]]; do
        [[ -z $host || $host == '#'* ]] && continue
        [[ -n $target && -z $extra ]] || die "主機清單格式不對:$host"
        if [[ $ACTION == hostkeys ]]; then
            if keys=$(read_hostkeys "$host" "$target"); then
                printf '%s\n' "$keys"
            else
                echo "略過 $host:連線失敗或沒有有效的主機公鑰" >&2
                status=3
            fi
        elif groups=$(read_config "$target" | awk '
            /^[[:space:]]*simple_allow_groups[[:space:]]*=/ {
                sub(/^[^=]*=[[:space:]]*/, "")
                sub(/[[:space:]]+$/, "")
                gsub(/[[:space:]]*,[[:space:]]*/, ",")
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

filter_keys() {
    awk '
        FILENAME == ARGV[1] {
            if (!/\|/) { col = 0; next }
            n = split($0, cells, /\|/)
            for (i = 1; i <= n; i++) {
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", cells[i])
                if (cells[i] == "完整名稱") col = i
            }
            if (col && cells[col] ~ /^`[a-zA-Z0-9][a-zA-Z0-9.-]*\.[a-zA-Z0-9-]+`$/)
                wanted[tolower(substr(cells[col], 2, length(cells[col])-2))] = 1
            next
        }
        !NF || /^[[:space:]]*#/ { next }
        $1 ~ /^[|@]/ || $1 ~ /,/ {
            print "錯誤:known_hosts 格式不支援:" $1 > "/dev/stderr"
            exit 1
        }
        tolower($1) in wanted { print; found[tolower($1)] = 1 }
        END {
            for (host in wanted)
                if (!(host in found)) print "警告:known_hosts 缺少 " host > "/dev/stderr"
        }
    ' "$WORK/$1/README.md" - < "$KNOWN" > "$WORK/$1/known_hosts"
}

render() {
    local code path
    local inputs=()
    for path in "$MAP" "$ACCESS" "$TEMPLATE"; do
        [[ $path == /* ]] || path=./$path
        inputs+=("$path")
    done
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
            if (/^[[:space:]]*$/) table = 0
            if (!table) next
            if (!/^\|/) {
                print "錯誤:範本第 " FNR " 行缺少開頭的 |" > "/dev/stderr"
                exit 1
            }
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
    ' "${inputs[@]}"
    for code in "${CODES[@]}"; do
        sed -f "$WORK/$code/filter" -- "$TEMPLATE" > "$WORK/$code/README.md"
        filter_keys "$code"
        cp -- "$(dirname "$0")/user-ssh-key.sh" "$WORK/$code/user-ssh-key.sh"
        cp -- "$(dirname "$0")/user-ssh-key.ps1" "$WORK/$code/user-ssh-key.ps1"
        rm -- "$WORK/$code/filter"
    done
}

convert_pdf() {
    local code pdf
    local markdown=()
    for code in "${CODES[@]}"; do
        markdown+=("$code/README.md")
    done
    mkdir "$WORK/.pdf"
    tar -C "$WORK" -cf - -- "${markdown[@]}" | bash -c "$PDF_CMD" | tar -C "$WORK/.pdf" --no-same-owner -xf -
    for code in "${CODES[@]}"; do
        [[ -d $WORK/.pdf/$code && ! -L $WORK/.pdf/$code ]] || die "轉檔目錄不合法:$code"
        pdf=$code/README.pdf
        [[ -f $WORK/.pdf/$pdf && ! -L $WORK/.pdf/$pdf ]] || die "轉檔缺少 $pdf"
    done
}

build() {
    local code
    [[ -f $TEMPLATE && -r $TEMPLATE ]] || die "讀不到範本:$TEMPLATE"
    [[ -f $KNOWN && -r $KNOWN ]] || die "請用 --known-hosts 指定可讀的檔案:$KNOWN"
    [[ -f $ACCESS && -r $ACCESS ]] || die "讀不到登入清單:$ACCESS"
    WORK=$(mktemp -d)
    trap 'rm -rf -- "$WORK"' EXIT
    render
    if [[ -n $PDF_CMD ]]; then convert_pdf; fi
    for code in "${CODES[@]}"; do
        [[ ! -L $OUT/$code ]] || die "子資料夾是符號連結:$OUT/$code"
        mkdir -p -- "$OUT/$code"
        mv -fT -- "$WORK/$code/README.md" "$OUT/$code/README.md"
        mv -fT -- "$WORK/$code/known_hosts" "$OUT/$code/known_hosts"
        mv -fT -- "$WORK/$code/user-ssh-key.sh" "$OUT/$code/user-ssh-key.sh"
        mv -fT -- "$WORK/$code/user-ssh-key.ps1" "$OUT/$code/user-ssh-key.ps1"
        if [[ -n $PDF_CMD ]]; then
            mv -fT -- "$WORK/.pdf/$code/README.pdf" "$OUT/$code/README.pdf"
        else
            rm -f -- "$OUT/$code/README.pdf"
        fi
    done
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
        printf "gid%s='%s'\n" "$i" "${GIDS[$code]}"
        echo "[ ! -L './$code' ] || { echo '錯誤:子資料夾是符號連結:$code' >&2; exit 1; }"
    done
    cat <<'SH'
tmp=$(mktemp -d ./.guide.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
tar -C "$tmp" --no-same-owner -xf -
SH
    for i in "${!CODES[@]}"; do
        code=${CODES[i]}
        cat <<SH
gid=\$gid$i
mkdir -p './$code'
setfacl -b './$code'
chmod 700 './$code'
setfacl -k './$code'
setfacl -m 'u::rwx,g::---,o::---' './$code'
mv "\$tmp/$code/README.md" "\$tmp/$code/README.pdf" "\$tmp/$code/user-ssh-key.sh" "\$tmp/$code/user-ssh-key.ps1" "\$tmp/$code/known_hosts" './$code/'
setfacl -b './$code/README.md' './$code/README.pdf' './$code/user-ssh-key.sh' './$code/user-ssh-key.ps1' './$code/known_hosts'
chmod 600 './$code/README.md' './$code/README.pdf' './$code/user-ssh-key.sh' './$code/user-ssh-key.ps1' './$code/known_hosts'
setfacl -m "u::rw-,g::---,o::---,g:\$admin:r--,g:\$gid:r--" './$code/README.md' './$code/README.pdf' './$code/user-ssh-key.sh' './$code/user-ssh-key.ps1' './$code/known_hosts'
setfacl -d -m "u::rwx,g::---,o::---,g:\$admin:r-x,g:\$gid:r-x" './$code'
setfacl -m "u::rwx,g::---,o::---,g:\$admin:r-x,g:\$gid:r-x" './$code'
SH
    done
}

publish() {
    local code file cmd
    local files=()
    [[ -n $NAS && -n $DEST ]] || die "要給 --nas 和 --dest"
    [[ $ADMIN != *[:,]* && $ADMIN != *$'\n'* ]] || die "管理群組格式不對"
    [[ -n $GID_HOST ]] || die "要給 --gid-host"
    for code in "${CODES[@]}"; do
        [[ ! -L $OUT/$code ]] || die "子資料夾是符號連結:$OUT/$code"
        ((DRY)) && continue
        file=$OUT/$code/README.pdf
        [[ -f $file && ! -L $file ]] || die "缺少一般檔案:$file，先用 --pdf-cmd 產生 PDF"
        file=$OUT/$code/README.md
        [[ -f $file && ! -L $file ]] || die "缺少一般檔案:$file"
        file=$OUT/$code/user-ssh-key.sh
        [[ -f $file && ! -L $file ]] || die "缺少一般檔案:$file"
        file=$OUT/$code/user-ssh-key.ps1
        [[ -f $file && ! -L $file ]] || die "缺少一般檔案:$file"
        file=$OUT/$code/known_hosts
        [[ -f $file && ! -L $file ]] || die "缺少一般檔案:$file"
        files+=("$code"/README.{md,pdf} "$code/user-ssh-key.sh" "$code/user-ssh-key.ps1" "$code/known_hosts")
    done
    lookup_gids
    cmd=$(remote_commands)
    if ((DRY)); then
        printf '%s\n' "$cmd"
        return
    fi
    tar -C "$OUT" -cf - -- "${files[@]}" | ssh -- "$NAS" "$cmd"
}

ACTION=${1:-}
case "$ACTION" in
    -h|--help) usage 0 ;;
    collect|hostkeys|build|publish) shift ;;
    *) usage ;;
esac
parse "$@"
case "$ACTION" in
    collect|hostkeys) collect ;;
    build) load_map; build ;;
    publish) load_map; publish ;;
esac
