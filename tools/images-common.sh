LOCK_REFS=()
LOCK_DIGESTS=()
LOCK_IDS=()

REF_LABEL='[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?'
REF_HOST="((localhost|${REF_LABEL}(\.${REF_LABEL})+)(:[0-9]+)?|${REF_LABEL}:[0-9]+)"
REF_PART='[a-z0-9]+(([.]|_{1,2}|-+)[a-z0-9]+)*'
REF_TAG='[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}'
REF_RE="^(${REF_HOST}/)?${REF_PART}(/${REF_PART})*:${REF_TAG}\$"

is_sha256() { [[ "$1" =~ ^sha256:[0-9a-f]{64}$ ]]; }
is_ref() { [[ "$1" =~ $REF_RE ]]; }

lock_index() {
    local i
    for i in "${!LOCK_REFS[@]}"; do
        [ "${LOCK_REFS[$i]}" != "$1" ] || { echo "$i"; return 0; }
    done
    return 1
}

read_lock() {
    local file="$1" n=0 line ref digest id extra i
    [ -f "$file" ] || { echo "找不到 lock 檔:$file" >&2; return 2; }
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        line="${line%$'\r'}"
        [ -n "${line//[[:space:]]/}" ] || continue
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        ref="" digest="" id="" extra=""
        read -r ref digest id extra <<<"$line"
        if [ -z "$id" ] || [ -n "$extra" ] || ! is_ref "$ref" || ! is_sha256 "$digest" || ! is_sha256 "$id"; then
            echo "$file 第 $n 行格式錯誤，應為:<name:tag> <sha256:digest> <sha256:image id>(名稱只能有小寫英數字與 . _ - / :)" >&2
            return 2
        fi
        if i="$(lock_index "$ref")"; then
            if [ "${LOCK_DIGESTS[$i]}" != "$digest" ] || [ "${LOCK_IDS[$i]}" != "$id" ]; then
                echo "$file 第 $n 行:$ref 已經出現過，但 digest 或 image id 不同" >&2
                return 2
            fi
            continue
        fi
        LOCK_REFS+=("$ref")
        LOCK_DIGESTS+=("$digest")
        LOCK_IDS+=("$id")
    done < "$file"
}

check_nas_arg() {
    [ -n "$NAS" ] && [[ "$NAS" != -* ]]
}

check_docker_arg() {
    [ -z "${DOCKER:-}" ] || [[ "$DOCKER" =~ ^/[A-Za-z0-9._/-]+$ ]] || {
        echo "DOCKER 要是絕對路徑，只能有英數字與 . _ - /:$DOCKER" >&2
        return 2
    }
}

remote() { "${SSH_CMD[@]}" "$NAS" "$@" </dev/null; }

check_ssh() {
    remote true >/dev/null 2>&1 || { echo "連不到 NAS($NAS),請確認 SSH 目標與金鑰" >&2; return 3; }
}

find_remote_docker() {
    [ -z "${DOCKER:-}" ] || return 0
    DOCKER="$(remote 'p="$(getcfg container-station Install_Path -f /etc/config/qpkg.conf)"; [ -n "$p" ] && [ -x "$p/bin/docker" ] && echo "$p/bin/docker"')" || true
    [ -n "$DOCKER" ] || { echo "NAS 上找不到 Container Station 的 docker,請先安裝 Container Station" >&2; return 1; }
    check_docker_arg
}

remote_id() { remote "$(printf '%q image inspect -f %q %q' "$DOCKER" '{{.Id}}' "$1") 2>/dev/null" || true; }

remote_load() { "${SSH_CMD[@]}" "$NAS" "$(printf '%q load' "$DOCKER")"; }

tar_image_id() {
    local hex
    hex="$(tar -xOf "$1" manifest.json | sed -n 's/.*"Config":"[^"]*\([0-9a-f]\{64\}\)[^"]*".*/\1/p')"
    [ -n "$hex" ] && echo "sha256:$hex"
}
