#!/usr/bin/env bash
set -euo pipefail
unset CDPATH

here=$(cd "$(dirname "$0")" && pwd)

usage() {
    cat <<'TXT'
依各主機的實際設定產生機器說明，按群組分資料夾發佈到 NAS。

用法:
  bash host-guide.sh collect --hosts FILE --facts DIR [--password-file FILE] [--collect-cmd CMD] [--cluster-host DEST]
  bash host-guide.sh build --hosts FILE --map FILE --facts DIR --domain DOMAIN --out DIR [--admin-code CODE] [--pdf-cmd CMD] [--port-note TEXT] [--purpose FILE]
  bash host-guide.sh publish --out DIR --map FILE --nas DEST --dest DIR --gid-host DEST [--admin-group NAME] [--dry-run|--diff]
  bash host-guide.sh run --config FILE [--dry-run]

  collect  主機清單每行「主機名稱 ssh目的地」，唯讀讀取後每台寫一個檔。讀不到的不沿用舊檔，結束碼 3；一台都沒讀到是 4。
           --collect-cmd 用自己的指令以 root 執行腳本，呼叫方式是「CMD ssh目的地 腳本檔」。
           --cluster-host 指定 k3s 控制節點，另外讀取節點和 runner 狀態。
  build    對照檔每行「代號=群組」。代號 admin(或 --admin-code)產生管理者文件，其他代號只列該群組能登入的主機。
  publish  用 ssh-guide.sh 把各代號的 README.md 和 README.pdf 發佈到 NAS。
  run      讀設定檔，依序 collect、build、publish。--dry-run 只比對，不寫入 NAS。
           一台都沒讀到就停止。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
quote() { printf "'%s'" "${1//\'/\'\\\'\'}"; }

hosts="" facts="" password="" cluster="" map="" domain="" out="" admin_code=admin pdf="" port_note=""
nas="" dest="" gid_host="" admin_group=administrators config="" mode=()
collect_cmd="" purpose="" preview=""
work=""

cleanup() { [[ -z $work ]] || rm -rf -- "${work:?}"; }
trap cleanup EXIT

parse() {
    while (($#)); do
        case "$1" in
            -h|--help) usage 0 ;;
            --dry-run|--diff) mode=("$1"); shift; continue ;;
        esac
        [[ -n ${2:-} ]] || die "參數不完整:$1"
        case "$1" in
            --hosts) hosts=$2 ;;
            --facts) facts=$2 ;;
            --password-file) password=$2 ;;
            --cluster-host) cluster=$2 ;;
            --map) map=$2 ;;
            --domain) domain=$2 ;;
            --out) out=$2 ;;
            --admin-code) admin_code=$2 ;;
            --pdf-cmd) pdf=$2 ;;
            --port-note) port_note=$2 ;;
            --purpose) purpose=$2 ;;
            --collect-cmd) collect_cmd=$2 ;;
            --nas) nas=$2 ;;
            --dest) dest=$2 ;;
            --gid-host) gid_host=$2 ;;
            --admin-group) admin_group=$2 ;;
            --config) config=$2 ;;
            *) die "不認得的參數:$1(請看 --help)" ;;
        esac
        shift 2
    done
}

remote_root() {
    local target=$1 script=$2
    local ssh=(ssh -o BatchMode=yes -o ConnectTimeout=8 -- "$target")
    if [[ -n $collect_cmd ]]; then
        [[ -n $work ]] || work=$(mktemp -d) || return 1
        printf '%s\n' "$script" > "$work/remote.sh" || return 1
        timeout 120 bash -c "$collect_cmd \"\$@\"" collect "$target" "$work/remote.sh" </dev/null
    elif [[ -n $password ]]; then
        { cat -- "$password" && echo; } | "${ssh[@]}" "sudo -S -p '' sh -c $(quote "$script")"
    else
        "${ssh[@]}" "sh -c $(quote "$script")" </dev/null
    fi
}

cluster_probe='
set -eu
k3s kubectl get nodes -o jsonpath="{range .items[*]}node{\"\\t\"}{.metadata.name}{\"\\t\"}{.status.conditions[?(@.type==\"Ready\")].status}{\"\\t\"}{.status.allocatable.cpu}{\"\\t\"}{.status.allocatable.memory}{\"\\t\"}{.spec.unschedulable}{\"\\t\"}{.spec.taints[*].key}{\"\\n\"}{end}"
k3s kubectl get autoscalingrunnersets -A -o jsonpath="{range .items[*]}runner{\"\\t\"}{.metadata.name}{\"\\t\"}{.spec.minRunners}{\"\\t\"}{.spec.maxRunners}{\"\\n\"}{end}"
'

collect() {
    local name target extra status=0 probe result found=0
    [[ -f $hosts && -n $facts ]] || die "要給 --hosts 和 --facts"
    [[ -z $password || -r $password ]] || die "讀不到密碼檔:$password"
    mkdir -p -- "$facts"
    [[ -n $work ]] || work=$(mktemp -d)
    probe=$(<"$here/host-probe.sh")
    while read -r name target extra <&3 || [[ -n $name ]]; do
        [[ -z $name || $name == '#'* ]] && continue
        [[ $name =~ ^[a-z0-9-]+$ && -n $target && -z $extra ]] || die "主機清單格式不對:$name"
        if result=$(remote_root "$target" "$probe") && [[ $result == *$'\nallow\t'* ]]; then
            printf '%s\n' "$result" > "$facts/$name"
            found=$((found + 1))
        else
            rm -f -- "${facts:?}/${name:?}" || die "刪不掉舊資料:$name"
            echo "略過 $name:連線失敗或讀不到可登入群組" >&2
            status=3
        fi
    done 3< "$hosts"
    ((found)) || { echo "一台都沒讀到" >&2; return 4; }
    if [[ -n $cluster ]]; then
        if result=$(remote_root "$cluster" "$cluster_probe"); then
            printf '%s\n' "$result" > "$facts/_cluster"
        else
            rm -f -- "${facts:?}/_cluster"
            echo "略過 CI 叢集:讀取失敗" >&2
            status=3
        fi
    fi
    return "$status"
}

codes() { sed -n 's/^\([a-z0-9-]*\)=.*/\1/p' "$map"; }

build() {
    local code
    [[ -f $map && -n $out ]] || die "要給 --map 和 --out"
    [[ -n $work ]] || work=$(mktemp -d)
    python3 "$here/host-guide.py" --hosts "$hosts" --map "$map" --facts "$facts" \
        --domain "$domain" --out "$work/md" --admin-code "$admin_code" --port-note "$port_note" \
        --purpose "$purpose"
    if [[ -n $pdf ]]; then
        mkdir "$work/pdf"
        tar -C "$work/md" -cf - . | bash -c "$pdf" | tar -C "$work/pdf" --no-same-owner -xf -
        for code in $(codes); do
            [[ -f $work/pdf/$code/README.pdf && ! -L $work/pdf/$code/README.pdf ]] || die "轉檔缺少 $code/README.pdf"
        done
    fi
    for code in $(codes); do
        [[ ! -L $out/$code ]] || die "子資料夾是符號連結:$out/$code"
        mkdir -p -- "$out/$code"
        cp -- "$work/md/$code/README.md" "$out/$code/README.md"
        if [[ -n $pdf ]]; then
            cp -- "$work/pdf/$code/README.pdf" "$out/$code/README.pdf"
        else
            rm -f -- "${out:?}/${code:?}/README.pdf"
        fi
    done
}

publish() {
    bash "$here/ssh-guide.sh" publish --out "$out" --map "$map" --nas "$nas" --dest "$dest" \
        --gid-host "$gid_host" --admin-group "$admin_group" --files README.md,README.pdf "${mode[@]}"
}

run_all() {
    local line key value base image=nas-setup-kit-pdf
    [[ -f $config && -r $config ]] || die "讀不到設定檔:$config"
    base=$(cd -- "$(dirname -- "$config")" && pwd)
    while IFS= read -r line || [[ -n $line ]]; do
        [[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue
        [[ $line =~ ^([A-Z_]+)=(.+)$ ]] || die "設定格式不對:$line"
        key=${BASH_REMATCH[1]}
        value=${BASH_REMATCH[2]}
        case "$key" in
            HOSTS|MAP|FACTS|PASSWORD_FILE|PURPOSE) [[ $value == /* ]] || value=$base/$value ;;
        esac
        case "$key" in
            HOSTS) hosts=$value ;;
            MAP) map=$value ;;
            FACTS) facts=$value ;;
            PASSWORD_FILE) password=$value ;;
            CLUSTER_HOST) cluster=$value ;;
            DOMAIN) domain=$value ;;
            PORT_NOTE) port_note=$value ;;
            PURPOSE) purpose=$value ;;
            COLLECT_CMD) collect_cmd=$value ;;
            PDF_CMD) pdf=$value ;;
            PREVIEW) preview=$value ;;
            NAS) nas=$value ;;
            DEST) dest=$value ;;
            GID_HOST) gid_host=$value ;;
            ADMIN_GROUP) admin_group=$value ;;
            *) die "不認得欄位:$key" ;;
        esac
    done < "$config"
    for value in "$hosts" "$map" "$facts" "$domain" "$nas" "$dest" "$gid_host"; do
        [[ -n $value ]] || die "設定檔缺少必要欄位"
    done
    [[ $dest == /*[!/]* ]] || die "DEST 必須是絕對路徑"
    export HOST_GUIDE_DIR=$here HOST_GUIDE_CONF_DIR=$base
    work=$(mktemp -d)
    out=$work/out
    local result=0 command
    collect || result=$?
    case $result in
        0) ;;
        3) echo "有主機沒讀到，一般使用者文件不列出這些主機" >&2 ;;
        4) die "一台都沒讀到，沒有產生也沒有發佈" ;;
        *) exit 1 ;;
    esac
    if [[ -z $pdf ]]; then
        docker build -q -t "$image" "$here/../radius/client/pdf" >/dev/null
        pdf="docker run --rm -i --network none $image"
    fi
    build
    if [[ ${mode[*]} == --dry-run ]]; then
        mode=(--diff)
    else
        command="[ -d $(quote "$dest") ] || { mkdir $(quote "$dest") && setfacl -m g::--- $(quote "$dest"); }"
        if [[ $preview == yes ]]; then
            local q
            q=$(quote "$dest")
            command="set -e; $command; setfacl -m g::---,o::--- $q"
            command+="; acl=\$(getfacl -cpn $q); for g in \$(printf '%s\n' \"\$acl\" | sed -n 's/^group:\([1-9][0-9]*\):.*/\1/p'); do setfacl -x g:\$g $q; setfacl -d -x g:\$g $q; done"
            command+="; acl=\$(getfacl -cpn $q); r=0; printf '%s\n' \"\$acl\" | grep -qE '^group:[1-9]|^other::.*[rwx]|^group::.*[rwx]' || r=\$?; [ \$r -eq 1 ]"
        fi
        ssh -o BatchMode=yes -- "$nas" "$command" </dev/null || die "NAS 目的地權限設定失敗，沒有發佈"
        mode=()
    fi
    publish
}

action=${1:-}
case "$action" in
    -h|--help) usage 0 ;;
    collect|build|publish|run) shift ;;
    *) usage ;;
esac
parse "$@"
case "$action" in
    run) run_all ;;
    *) "$action" ;;
esac
