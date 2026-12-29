KIT_CONF_DEFAULT="$HOME/.config/lab-wifi/kit.conf"
KIT_PUBLISH=()

kit_conf_path() {
    local v="$1" base="$2"
    case "$v" in
        "~/"*) printf '%s\n' "$HOME/${v#\~/}" ;;
        /*) printf '%s\n' "$v" ;;
        *) printf '%s\n' "$base/$v" ;;
    esac
}

kit_conf_load() {
    local file="$1" base line key val n=0
    [ -f "$file" ] || die "找不到設定檔:$file"
    base="$(cd "$(dirname "$file")" && pwd)"
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        line="${line%$'\r'}"
        [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
        [[ "$line" =~ ^([A-Z0-9_]+)=(.*)$ ]] || die "設定檔第 $n 行看不懂:$line"
        key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
        case "$key" in
            SSID) CONF_SSID="$val" ;;
            CA) CONF_CA="$(kit_conf_path "$val" "$base")" ;;
            CA_SHA256) CONF_EXPECT="$val" ;;
            SERVER_NAME) CONF_SERVER_NAME="$val" ;;
            GUIDE) CONF_GUIDE="$(kit_conf_path "$val" "$base")" ;;
            GUIDE_NAME) CONF_GUIDE_NAME="$val" ;;
            OUT) CONF_OUT="$(kit_conf_path "$val" "$base")" ;;
            PUBLISH)
                if [[ "$val" =~ ^[A-Za-z0-9._@-]+: ]]; then KIT_PUBLISH+=("$val")
                else KIT_PUBLISH+=("$(kit_conf_path "$val" "$base")"); fi ;;
            *) die "設定檔第 $n 行:不認得 $key" ;;
        esac
    done < "$file"
}
