common_setup() {
    unset T
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"; mkdir -p "$T/bin" "$T/log"
    export T PATH="$T/bin:$PATH"
}
setup_done() { : > "$T/.setup-done"; }
setup_ok() { [ -n "${T:-}" ] && [ -f "$T/.setup-done" ]; }
restore() { [[ "$1" == "$T"/* ]] && [ -f "$1" ] && cat "$1" > "$2"; }
common_teardown() { setup_ok || return 0; rm -rf "$T"; }
stub() {
    if [ "$1" = ssh ] && [ -f "$T/boot_id" ]; then
        set -- ssh 'if [[ "$*" == *"/proc/sys/kernel/random/boot_id"* ]]; then cat "$T/boot_id"; exit 0; fi'$'\n'"${2:-exit 0}"
    fi
    printf '#!/bin/bash\necho "$(basename "$0") $*" >> "%s/log/calls"\n%s\n' "$T" "${2:-exit 0}" > "$T/bin/$1"
    chmod +x "$T/bin/$1"
}
calls() { cat "$T/log/calls" 2>/dev/null || true; }
