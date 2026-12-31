#!/usr/bin/env bash
set -euo pipefail
root="${1:?要給 repo 根目錄}"
cd "$root"
mapfile -t ignored < <(grep -E '^(jump|gateway)/' .gitignore 2>/dev/null | sed 's#/$##' || true)
skip() {
    local f="$1" p
    for p in "${ignored[@]}"; do
        [ -n "$p" ] || continue
        case "$f" in "$p"|"$p"/*) return 0 ;; esac
        if [[ "$p" == "gateway/*.conf" && "$f" == gateway/*.conf && "${f%/*}" == gateway ]]; then return 0; fi
    done
    return 1
}
dirs=(./jump)
if [[ -d ./gateway ]]; then dirs+=(./gateway); fi
rc=0
while IFS= read -r -d '' f; do
    f="${f#./}"
    skip "$f" && continue
    case "$f" in
        *.py|*.sh|*.bash|*.bats|*.example|*.nft|*.service|*.yaml|*/Dockerfile)
            if grep -nE '^[[:space:]]*#([^!]|$)' "$f" | grep -vqE '^1:#!'; then
                echo "有註解行:$f"; rc=1
            fi ;;
    esac
    if grep -oE '\b([0-9]{1,3}\.){3}[0-9]{1,3}\b' "$f" | grep -vqE '^(192\.0\.2|198\.51\.100|203\.0\.113)\.[0-9]+$|^127\.[0-9.]+$|^255\.255\.255\.0$|^0\.0\.0\.0$|^224\.0\.0\.251$'; then
        echo "有 RFC5737 以外的 IPv4:$f"; rc=1
    fi
done < <(find "${dirs[@]}" -type f ! -path '*/__pycache__/*' -print0)
exit "$rc"
