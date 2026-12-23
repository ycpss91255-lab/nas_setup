LOCK_REFS=()
LOCK_DIGESTS=()
LOCK_IDS=()

is_sha256() { [[ "$1" =~ ^sha256:[0-9a-f]{64}$ ]]; }

read_lock() {
    local file="$1" n=0 line ref digest id extra
    [ -f "$file" ] || { echo "找不到 lock 檔:$file" >&2; return 2; }
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        [ -n "${line//[[:space:]]/}" ] || continue
        read -r ref digest id extra <<<"$line"
        if [ -z "$id" ] || [ -n "$extra" ] || [[ "$ref" == *@* ]] || [[ "$ref" != *:* ]] || ! is_sha256 "$digest" || ! is_sha256 "$id"; then
            echo "$file 第 $n 行格式錯誤，應為:<name:tag> <sha256:digest> <sha256:image id>" >&2
            return 2
        fi
        LOCK_REFS+=("$ref")
        LOCK_DIGESTS+=("$digest")
        LOCK_IDS+=("$id")
    done < "$file"
}

remote() { "${SSH_CMD[@]}" "$NAS" "$@" </dev/null; }

find_remote_docker() {
    [ -z "${DOCKER:-}" ] || return 0
    DOCKER="$(remote 'p="$(getcfg container-station Install_Path -f /etc/config/qpkg.conf)"; [ -n "$p" ] && [ -x "$p/bin/docker" ] && echo "$p/bin/docker"')" || true
    [ -n "$DOCKER" ] || { echo "NAS 上找不到 Container Station 的 docker,請先安裝 Container Station" >&2; return 1; }
}

remote_id() { remote "'$DOCKER' image inspect -f '{{.Id}}' '$1' 2>/dev/null" || true; }

tar_image_id() {
    local hex
    hex="$(tar -xOf "$1" manifest.json | sed -n 's/.*"Config":"[^"]*\([0-9a-f]\{64\}\)[^"]*".*/\1/p')"
    [ -n "$hex" ] && echo "sha256:$hex"
}
