#!/usr/bin/env bash
set -euo pipefail
export GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=10" GH_PROMPT_DISABLED=1

usage() {
    cat <<'TXT'
主機新增、改名、移除後，在私有 repo 開 PR 更新正本:dns/lab.hosts、network/README.md 的設備表。
改名和移除也會更新 access/hosts.csv。在暫時的 worktree 修改，不動主分支和你的工作目錄。

用法:
  bash inventory-pr.sh add    <名稱> <MAC> <IP> [<名稱> <MAC> <IP> ...] [--config FILE]
  bash inventory-pr.sh rename <舊名稱> <新名稱> [--config FILE]
  bash inventory-pr.sh remove <名稱> [--config FILE]
  bash inventory-pr.sh check  [--config FILE]     比對 NAS 使用中的 DNS 和正本，只讀取

  --config FILE  和 add-host.sh 共用的設定檔，預設是環境變數 ADD_HOST_CONF,
                 沒有的話是 repo 上一層的 conf/add-host.conf

設定檔的 INVENTORY_REPO 是私有 repo 在這台電腦的位置。
沒設定、有未提交的改動或開 PR 失敗時不改任何東西，列出還缺的行。

結束碼:0 = 已開 PR、PR 已經開著或不用改，1 = 參數不對或 check 有差異，3 = 沒有完成，要手動處理
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FILES=(dns/lab.hosts network/README.md access/hosts.csv)
CONFIG="${ADD_HOST_CONF:-}"; WORK=""; REPO=""
declare -A C=()
cleanup() {
    [ -n "$WORK" ] || return 0
    [ ! -e "$WORK/tree" ] || git -C "$REPO" worktree remove --force "$WORK/tree" >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap cleanup EXIT

pos=()
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help) usage 0 ;;
        --config)  CONFIG="${2:?--config 要給值}"; shift 2 ;;
        -*)        die "不認得的參數:$1(請看 --help)" ;;
        *)         pos+=("$1"); shift ;;
    esac
done
[ ${#pos[@]} -gt 0 ] || usage 1
ACTION="${pos[0]}"; ARGS=("${pos[@]:1}")

name_ok() { [[ "$1" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || die "名稱不合規則:$1"; }
case "$ACTION" in
    add)
        [ ${#ARGS[@]} -gt 0 ] && [ $(( ${#ARGS[@]} % 3 )) -eq 0 ] || die "add 要給 <名稱> <MAC> <IP>"
        for ((i=0; i<${#ARGS[@]}; i+=3)); do
            name_ok "${ARGS[i]}"
            [[ "${ARGS[i+1]}" =~ ^[0-9a-f]{2}(:[0-9a-f]{2}){5}$ ]] || die "MAC 格式不對:${ARGS[i+1]}"
            python3 -c 'import ipaddress,sys; ipaddress.IPv4Address(sys.argv[1])' "${ARGS[i+2]}" 2>/dev/null || die "IP 格式不對:${ARGS[i+2]}"
        done ;;
    rename) [ ${#ARGS[@]} -eq 2 ] || die "rename 要給 <舊名稱> <新名稱>"; name_ok "${ARGS[0]}"; name_ok "${ARGS[1]}" ;;
    remove) [ ${#ARGS[@]} -eq 1 ] || die "remove 要給 <名稱>"; name_ok "${ARGS[0]}" ;;
    check)  [ ${#ARGS[@]} -eq 0 ] || die "check 不接受名稱" ;;
    *)      usage 1 ;;
esac

[ -n "$CONFIG" ] || CONFIG="$(cd "$HERE/../.." && pwd)/conf/add-host.conf"
[ -r "$CONFIG" ] || die "讀不到設定檔:$CONFIG"
for k in NAS_SSH DNS_HOSTS DOMAIN HOSTS_PREFIX INVENTORY_REPO; do
    C[$k]="$(awk -v k="$k" 'index($0,k"=")==1{v=substr($0,length(k)+2)} END{sub(/ +$/,"",v); print v}' "$CONFIG")"
done
for k in DOMAIN HOSTS_PREFIX; do [ -n "${C[$k]}" ] || die "設定檔缺少 $k"; done
REPO="${C[INVENTORY_REPO]}"
[[ "$REPO" != \~/* ]] || REPO="$HOME/${REPO#\~/}"
TODAY="$(date +%F)"
WORK="$(mktemp -d)"
MAIN=""

edit() { python3 -B "$HERE/inventory.py" "$1" "$2" "${C[DOMAIN]}" "${C[HOSTS_PREFIX]}" "${@:3}"; }

apply() {
    if [ "$ACTION" = add ]; then edit add "$1" "$TODAY" "${ARGS[@]}"; else edit "$ACTION" "$1" "${ARGS[@]}"; fi
}

missing() {
    echo "正本沒有更新:$1" >&2
    if [ -d "$WORK/new" ]; then
        diff -ur "$WORK/old" "$WORK/new" | grep -E '^(\+\+\+ |[-+][^-+])' | sed "s#^+++ $WORK/new/\([^[:space:]]*\).*#\1:#" >&2 || true
    else
        case "$ACTION" in
            add)    echo "正本還沒有的才要補:" >&2; edit lines - "$TODAY" "${ARGS[@]}" >&2 ;;
            rename) echo "${FILES[*]}:把 ${ARGS[0]} 改成 ${ARGS[1]}" >&2 ;;
            remove) echo "${FILES[*]}:只刪 ${ARGS[0]} 的名稱。同一行還有其他名稱時保留那一行" >&2 ;;
        esac
    fi
    exit 3
}

extract() {
    local f
    for f in "${FILES[@]}"; do
        mkdir -p "$2/$(dirname "$f")"
        [[ "$(git -C "$REPO" ls-tree "$1" -- "$f")" == 100* ]] || return 1
        git -C "$REPO" show "$1:$f" > "$2/$f" 2>/dev/null || return 1
    done
}

[ -n "$REPO" ] || missing "設定檔沒有 INVENTORY_REPO"
git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || missing "INVENTORY_REPO 不是 git repo"
REPO="$(cd "$REPO" && pwd)"
timeout 60 git -C "$REPO" fetch -q origin 2>/dev/null || missing "私有 repo 連不到遠端"
MAIN="$(git -C "$REPO" symbolic-ref -q --short refs/remotes/origin/HEAD || echo origin/main)"
extract "$MAIN" "$WORK/old" || missing "私有 repo 的主分支缺少 ${FILES[*]} 其中的檔案"

if [ "$ACTION" = check ]; then
    [ -n "${C[NAS_SSH]}" ] && [ -n "${C[DNS_HOSTS]}" ] || die "設定檔缺少 NAS_SSH 或 DNS_HOSTS"
    timeout 60 ssh -o BatchMode=yes -o ConnectTimeout=10 "${C[NAS_SSH]}" "cat ${C[DNS_HOSTS]}" </dev/null > "$WORK/live" || { echo "錯誤:讀不到 NAS 的 DNS 清單" >&2; exit 3; }
    python3 -B "$HERE/inventory.py" check "$WORK/live" "$WORK/old" || { echo "NAS 使用中的 DNS 和正本不同" >&2; exit 1; }
    log "NAS 使用中的 DNS 和正本一致"
    exit 0
fi

cp -r "$WORK/old" "$WORK/edit"
apply "$WORK/edit" || missing "和正本現有的內容衝突"
mv "$WORK/edit" "$WORK/new"
same=0
if diff -rq "$WORK/old" "$WORK/new" >/dev/null; then same=1; fi

ALL=("${ARGS[@]}"); step=1
case "$ACTION" in add) step=3 ;; rename) step=2 ;; esac

cd "$REPO"
timeout 60 gh pr list --state open --limit 200 --json headRefName,url \
    --jq '.[]|select(.headRefName|startswith("inventory/"))|[.headRefName,.url]|@tsv' > "$WORK/prs" || {
    [ "$same" = 0 ] || missing "主分支已經正確，不用補內容。只是查不到有沒有相反的 PR"
    missing "查不到私有 repo 的 PR 清單"
}
unchanged() {
    rm -rf "$WORK/pr" "$WORK/pr.new"
    extract "$1" "$WORK/pr" || return 2
    cp -r "$WORK/pr" "$WORK/pr.new"
    apply "$WORK/pr.new" 2>/dev/null || return 2
    diff -rq "$WORK/pr" "$WORK/pr.new" >/dev/null
}
included() {
    if [ "$ACTION" = add ]; then
        unchanged "$1" && ! unchanged "$2"
        return
    fi
    rm -rf "$WORK/pr" "$WORK/pr.new"
    extract "$1" "$WORK/pr" && extract "$2" "$WORK/pr.new" &&
        apply "$WORK/pr.new" 2>/dev/null && diff -rq "$WORK/pr" "$WORK/pr.new" >/dev/null
}
opened=""
while IFS=$'\t' read -r b url; do
    base="$(git merge-base "$MAIN" "origin/$b")" || continue
    opposite=0
    for ((i=0; i<${#ALL[@]}; i+=step)); do
        ARGS=("${ALL[@]:i:step}")
        if unchanged "$MAIN" && unchanged "$base" && ! unchanged "origin/$b"; then opposite=1; fi
    done
    ARGS=("${ALL[@]}")
    [ "$opposite" = 0 ] || missing "開著的 PR 和這次相反，合併後正本會錯，請先處理它:$url"
    if [ "$same" = 0 ] && included "origin/$b" "$base"; then opened="$url"; fi
done < "$WORK/prs"
if [ -n "$opened" ]; then log "更新正本的 PR 已經開著:$opened"; exit 0; fi
if [ "$same" = 1 ]; then log "正本不用改"; exit 0; fi
[ -z "$(git status --porcelain)" ] || missing "私有 repo 有未提交的改動，沒有動它"

what=(); note=""
for ((i=0; i<${#ARGS[@]}; i+=step)); do what+=("${ARGS[i]}"); done
case "$ACTION" in
    add)    title="feat(network): 新增 ${what[*]}"; note="設備表的「設備」欄和登入權限表(${FILES[2]})要另外補。" ;;
    rename) title="fix(network): ${ARGS[0]} 改名為 ${ARGS[1]}" ;;
    remove) title="fix(network): 移除 ${ARGS[0]}" ;;
esac
branch="inventory/$ACTION-${what[0]}-$(date +%Y%m%d-%H%M%S)"
printf 'NAS 的設定已經改好，這個 PR 更新正本。%s\n\n由 nas_setup 的 network/inventory-pr.sh 產生。\n' "$note" > "$WORK/body"
git worktree add -q --detach "$WORK/tree" "$MAIN" || missing "不能建立暫時的 worktree"
cp -r "$WORK/new/." "$WORK/tree/"
git -C "$WORK/tree" commit -qam "$title" || missing "提交失敗"
timeout 60 git -C "$WORK/tree" push -q origin "HEAD:refs/heads/$branch" || missing "推送失敗"
if ! url="$(cd "$WORK/tree" && timeout 60 gh pr create --head "$branch" --base "${MAIN#origin/}" --title "$title" --body-file "$WORK/body")"; then
    url="$(timeout 60 gh pr list --state open --head "$branch" --json url --jq '.[].url')" || {
        echo "警告:不確定 PR 有沒有開成，保留遠端分支 $branch" >&2
        missing "開 PR 沒有回應"
    }
    if [ -z "$url" ]; then
        timeout 60 git push -q origin --delete "$branch" || echo "警告:遠端分支 $branch 沒有刪掉" >&2
        missing "開 PR 失敗"
    fi
fi
log "已開 PR 更新正本:$url"
