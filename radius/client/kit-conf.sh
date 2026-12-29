KIT_PUBLISH=()
KIT_PUBLISH_BACKUP=()

kit_conf_path() {
    local v="$1" base="$2"
    case "$v" in
        "~/"*) printf '%s\n' "$HOME/${v#\~/}" ;;
        /*) printf '%s\n' "$v" ;;
        *) printf '%s\n' "$base/$v" ;;
    esac
}

kit_remote() { [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._@-]*: ]]; }

kit_name_ok() {
    case "$1" in
        ""|-*|.*|*/*|*[[:space:]]*|*"*"*|*"?"*|*:*|*"\\"*|*"["*|*"]"*|*"#"*|*"%"*|*"("*|*")"*) return 1 ;;
    esac
}

kit_path_ok() {
    local part parts
    case "$1" in ""|/*|*/|*//*|*[[:space:]]*) return 1 ;; esac
    IFS=/ read -r -a parts <<<"$1"
    for part in "${parts[@]}"; do kit_name_ok "$part" || return 1; done
}

kit_conf_load() {
    local file="$1" base line key val n=0 prev=""
    [ -f "$file" ] || die "找不到設定檔:$file"
    base="$(cd "$(dirname "$file")" && pwd)"
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        line="${line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
        [[ "$line" =~ ^([A-Z0-9_]+)=(.*)$ ]] || die "設定檔第 $n 行看不懂:$line"
        key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
        [ "$key" != PUBLISH_BACKUP ] || [ "$prev" = PUBLISH ] || die "設定檔第 $n 行:PUBLISH_BACKUP 要緊接在 PUBLISH 下一行"
        prev="$key"
        val="${val#"${val%%[![:space:]]*}"}"; val="${val%"${val##*[![:space:]]}"}"
        [ -n "$val" ] || die "設定檔第 $n 行:$key 沒有填值"
        case "$key" in
            SSID) CONF_SSID="$val" ;;
            CA) CONF_CA="$(kit_conf_path "$val" "$base")" ;;
            CA_SHA256) CONF_EXPECT="$val" ;;
            SERVER_NAME) CONF_SERVER_NAME="$val" ;;
            GUIDE) if [ "$val" = repo ]; then CONF_GUIDE=repo; else CONF_GUIDE="$(kit_conf_path "$val" "$base")"; fi ;;
            GUIDE_NAME) CONF_GUIDE_NAME="$val" ;;
            OUT) CONF_OUT="$(kit_conf_path "$val" "$base")" ;;
            PUBLISH)
                if kit_remote "$val"; then KIT_PUBLISH+=("$val")
                else KIT_PUBLISH+=("$(kit_conf_path "$val" "$base")"); fi
                KIT_PUBLISH_BACKUP+=("") ;;
            PUBLISH_BACKUP)
                local i=$((${#KIT_PUBLISH[@]} - 1))
                [ "$i" -ge 0 ] || die "設定檔第 $n 行:PUBLISH_BACKUP 要寫在對應的 PUBLISH 下一行"
                [ -z "${KIT_PUBLISH_BACKUP[$i]}" ] || die "設定檔第 $n 行:同一個 PUBLISH 只能有一個 PUBLISH_BACKUP"
                if kit_remote "${KIT_PUBLISH[$i]}"; then KIT_PUBLISH_BACKUP[i]="$val"
                else KIT_PUBLISH_BACKUP[i]="$(kit_conf_path "$val" "$base")"; fi ;;
            *) die "設定檔第 $n 行:不認得 $key" ;;
        esac
    done < "$file"
}
