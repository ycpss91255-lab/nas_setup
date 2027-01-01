common_setup() {
    unset T
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"; mkdir -p "$T/bin" "$T/log"
    export T PATH="$T/bin:$PATH" XDG_STATE_HOME="$T/state"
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

meet_code() {
    cat <<'CODE'
if [ -d "$T/meet" ]; then
    : > "$T/meet/$meet"
    for _ in $(seq 100); do
        n=$(find "$T/meet" -type f | wc -l)
        if [ "$n" -ge 2 ]; then break; fi
        sleep 0.1
    done
    if [ "$n" -ge 2 ]; then : > "$T/overlap"; fi
fi
CODE
}
await() {
    local _
    for _ in $(seq 150); do [ -e "$1" ] && return 0; sleep 0.1; done
    return 1
}
retry_list() { printf '%s\n' "$1" | tr -d '\r' | sed -n '/只重跑這些主機/{n;s/.* //;p;q}' | sed 's/ *$//'; }
