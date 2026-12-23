#!/usr/bin/env bats

setup() {
    S="$(mktemp -d)"; export S
    export PATH="$S:$PATH"
    cat > "$S/docker" <<'F'
#!/bin/bash
case "$1" in
    info) ;;
    inspect)
        [ -e "$S/args" ] || exit 1
        case "$*" in
            *State.Running*) echo true ;;
            *) img=""; args=(); while IFS= read -r a; do
                   if [ -n "$img" ]; then args+=("$a"); else case "$a" in prom/*) img="$a" ;; esac; fi
               done < "$S/args"
               echo "$img ${args[*]} uts=host" ;;
        esac ;;
    run) shift; printf '%s\n' "$@" > "$S/args"; echo run >> "$S/runs" ;;
    exec) echo "node_load1 0.1" ;;
esac
F
    chmod +x "$S/docker"
}

teardown() { rm -rf "$S"; }

excluded() { grep -qE "$(sed -n 's/^--collector.filesystem.fs-types-exclude=//p' "$S/args")" <<< "$1"; }

@test "node-exporter 不查詢 NFS 掛載(NAS 停機會卡住),其他類型維持預設" {
    run bash /repo/monitor/client/install-node-exporter.sh here
    echo "$output"; cat "$S/args"
    [ "$status" -eq 0 ]
    grep -q '^--collector.filesystem.fs-types-exclude=.' "$S/args"
    for t in nfs nfs4 autofs overlay squashfs proc; do
        echo "$t"
        excluded "$t"
    done
    for t in ext4 xfs btrfs vfat tmpfs; do echo "$t"; if excluded "$t"; then false; fi; done
}

@test "node-exporter 設定沒變時重跑不重建容器" {
    bash /repo/monitor/client/install-node-exporter.sh here
    run bash /repo/monitor/client/install-node-exporter.sh here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$S/runs")" -eq 1 ]
}
