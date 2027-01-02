common_setup() {
    unset T
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"; mkdir -p "$T/bin" "$T/log"
    export T PATH="$T/bin:$PATH"
    printf 'ca\n' > "$T/lab-ca.pem"; export ONBOARD_LAB_CA="$T/lab-ca.pem"
}
setup_done() { : > "$T/.setup-done"; }
setup_ok() { [ -n "${T:-}" ] && [ -f "$T/.setup-done" ]; }
restore() { [[ "$1" == "$T"/* ]] && [ -f "$1" ] && cat "$1" > "$2"; }
common_teardown() { setup_ok || return 0; rm -rf "$T"; }
stub() {
    printf '#!/bin/bash\necho "$(basename "$0") $*" >> "%s/log/calls"\n%s\n' "$T" "${2:-exit 0}" > "$T/bin/$1"
    chmod +x "$T/bin/$1"
}
calls() { cat "$T/log/calls" 2>/dev/null || true; }
