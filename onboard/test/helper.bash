common_setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"; mkdir -p "$T/bin" "$T/log"
    export T PATH="$T/bin:$PATH"
}
common_teardown() { rm -rf "$T"; }
stub() {
    printf '#!/bin/bash\necho "$(basename "$0") $*" >> "%s/log/calls"\n%s\n' "$T" "${2:-exit 0}" > "$T/bin/$1"
    chmod +x "$T/bin/$1"
}
calls() { cat "$T/log/calls" 2>/dev/null || true; }
