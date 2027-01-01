#!/usr/bin/env bash
set -euo pipefail
umask 022

usage() {
    cat <<'EOF'
用法:
  sudo install-rootless-gpu.sh here      讓這台的 rootless docker 能用 GPU(CDI)
  sudo install-rootless-gpu.sh remove    還原 here 做過的事
  sudo install-rootless-gpu.sh check [--user <帳號>]
                                         檢查主機設定，指定帳號時用該帳號的 rootless docker 跑一次 GPU 容器

不改 /etc/nvidia-container-runtime/config.toml 與 /etc/docker/daemon.json,
不重啟 docker、containerd、k3s。
EOF
    exit "${1:-0}"
}

ROOT="${RG_ROOT:-}"
CDI_ETC="$ROOT/etc/cdi"
CDI_RUN="$ROOT/var/run/cdi"
UNIT_DIRS=("$ROOT/usr/lib/systemd/system" "$ROOT/lib/systemd/system" "$ROOT/etc/systemd/system")
TMPFILES="$ROOT/etc/tmpfiles.d/nas-rootless-gpu.conf"
UDEV_RULE="$ROOT/etc/udev/rules.d/99-zz-nas-gpu-all-users.rules"
STATE_DIR="$ROOT/var/lib/rootless-gpu"
STATE="$STATE_DIR/state"
IMAGE="${RG_IMAGE:-ubuntu:24.04}"

die()  { echo "錯誤:$*" >&2; exit 1; }
log()  { echo "==> $*"; }

need_root() { [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"; }

gpu_kind() {
    if [ -e "$ROOT/etc/nv_tegra_release" ]; then echo jetson
    elif [ -e "$ROOT/dev/nvidiactl" ] || [ -e "$ROOT/proc/driver/nvidia/version" ]; then echo nvidia
    else echo none
    fi
}

has_refresh_unit() {
    local d
    for d in "${UNIT_DIRS[@]}"; do
        [ -e "$d/nvidia-cdi-refresh.${1:-path}" ] && return 0
    done
    return 1
}

host1x_render() {
    local d
    for d in "$ROOT"/sys/class/drm/renderD*; do
        [ -e "$d/device/subsystem" ] || continue
        if [ "$(basename "$(readlink -f "$d/device/subsystem")")" = host1x ]; then
            echo "/dev/dri/$(basename "$d")"
            return 0
        fi
    done
    return 1
}

has_gpu_spec() {
    local out
    out="$(nvidia-ctk cdi list 2>/dev/null)" || return 1
    grep -qx 'nvidia.com/gpu=all' <<< "$out"
}

record() { did "$1" && return 0; mkdir -p "$STATE_DIR"; echo "$1" >> "$STATE"; }
did() { [ -f "$STATE" ] && grep -qx "$1" "$STATE"; }

write_if_changed() {
    local f="$1" content="$2"
    if [ -f "$f" ] && [ "$(cat "$f")" = "$content" ]; then
        chmod 0644 "$f" || die "無法設定 $f 權限"
        return 1
    fi
    mkdir -p "$(dirname "$f")"
    printf '%s\n' "$content" > "$f" || die "無法寫入 $f"
    chmod 0644 "$f" || die "無法設定 $f 權限"
}

udev_text() {
    cat <<'EOF'
KERNEL=="nvmap", MODE="0444"
SUBSYSTEM=="nvidia-gpu", KERNEL=="nvhost-as-gpu|nvhost-ctrl-gpu|nvhost-gpu|nvhost-tsg-gpu|nvhost-nvsched-gpu", MODE="0666"
SUBSYSTEM=="nvidia-gpu-v2", KERNEL=="as|channel|ctrl|tsg|nvsched", MODE="0666"
SUBSYSTEM=="drm", KERNEL=="renderD*", SUBSYSTEMS=="host1x", MODE="0666"
EOF
}

ensure_cdi_dir() {
    [ -d "$1" ] && return 0
    mkdir -m 0755 "$1"
    record "$2"
}

ensure_run_cdi() {
    if write_if_changed "$TMPFILES" 'd /run/cdi 0755 root root -'; then
        record tmpfiles
        log "寫入 $TMPFILES"
    fi
    ensure_cdi_dir "$CDI_RUN" dir-run
}

enable_unit() {
    [ "$(systemctl is-enabled "$1" 2>/dev/null || true)" = enabled ] && return 0
    systemctl enable "$1"
    record "$2"
}

ensure_spec() {
    if has_gpu_spec; then
        log "已經有 nvidia.com/gpu 的 CDI spec,不重新產生"
        return
    fi
    if has_refresh_unit; then
        enable_unit nvidia-cdi-refresh.path refresh
        enable_unit nvidia-cdi-refresh.service refresh-service
        [ -e "$CDI_RUN/nvidia.yaml" ] || record spec-run
        systemctl start nvidia-cdi-refresh.path
        systemctl start nvidia-cdi-refresh.service
        has_gpu_spec || die "nvidia-cdi-refresh 沒有產生 nvidia.com/gpu 的 CDI spec,請看 journalctl -u nvidia-cdi-refresh.service"
        if [ -f "$CDI_RUN/nvidia.yaml" ]; then chmod 0644 "$CDI_RUN/nvidia.yaml"; fi
        log "啟用 nvidia-cdi-refresh,spec 產生在 /var/run/cdi"
    else
        ensure_cdi_dir "$CDI_ETC" dir-etc
        if [ -f "$CDI_ETC/nvidia.yaml" ] && ! did spec-etc && ! did spec-etc-backup; then
            mkdir -p "$STATE_DIR"
            cp -p "$CDI_ETC/nvidia.yaml" "$STATE_DIR/nvidia.yaml"
            record spec-etc-backup
        fi
        nvidia-ctk cdi generate --output="$CDI_ETC/nvidia.yaml"
        record spec-etc
        has_gpu_spec || die "nvidia-ctk 沒有產生 nvidia.com/gpu 的 CDI spec"
        chmod 0644 "$CDI_ETC/nvidia.yaml"
        log "產生 $CDI_ETC/nvidia.yaml"
    fi
}

ensure_udev() {
    if write_if_changed "$UDEV_RULE" "$(udev_text)"; then
        record udev
        log "寫入 $UDEV_RULE(所有人都能用 GPU)"
    fi
    udevadm control --reload
    udevadm trigger --settle --action=change --subsystem-match=nvidia-gpu --subsystem-match=nvidia-gpu-v2
    udevadm trigger --settle --action=change --sysname-match=nvmap
    udevadm trigger --settle --action=change --subsystem-match=drm --sysname-match='renderD*'
}

here_main() {
    need_root
    local kind
    kind="$(gpu_kind)"
    if [ "$kind" = none ]; then
        log "這台沒有 NVIDIA GPU,不用設定"
        return 0
    fi
    command -v nvidia-ctk >/dev/null 2>&1 || die "找不到 nvidia-ctk,請先安裝 nvidia-container-toolkit"
    ensure_run_cdi
    ensure_spec
    [ "$kind" = jetson ] && ensure_udev
    log "完成。之前就在跑的 rootless dockerd 如果看不到 GPU,請該使用者執行 systemctl --user restart docker"
}

remove_main() {
    need_root
    if did refresh; then
        systemctl disable --now nvidia-cdi-refresh.path || true
    fi
    if did refresh-service; then
        systemctl disable nvidia-cdi-refresh.service || true
        did spec-run && rm -f "$CDI_RUN/nvidia.yaml"
    fi
    if did spec-etc-backup; then
        if [ -f "$STATE_DIR/nvidia.yaml" ]; then
            mv -f "$STATE_DIR/nvidia.yaml" "$CDI_ETC/nvidia.yaml"
        else
            echo "警告：找不到備份 $STATE_DIR/nvidia.yaml，保留現有的 $CDI_ETC/nvidia.yaml，繼續清理。" >&2
        fi
    elif did spec-etc; then
        rm -f "$CDI_ETC/nvidia.yaml"
    fi
    if did dir-etc && [ -d "$CDI_ETC" ]; then
        rmdir --ignore-fail-on-non-empty "$CDI_ETC"
    fi
    if did dir-run && [ -d "$CDI_RUN" ]; then
        rmdir --ignore-fail-on-non-empty "$CDI_RUN"
    fi
    if did udev; then
        rm -f "$UDEV_RULE"
        udevadm control --reload
        udevadm trigger --settle --action=change --subsystem-match=nvidia-gpu --subsystem-match=nvidia-gpu-v2
        udevadm trigger --settle --action=change --sysname-match=nvmap
        udevadm trigger --settle --action=add --subsystem-match=drm --sysname-match='renderD*'
    fi
    did tmpfiles && rm -f "$TMPFILES"
    rm -f "$STATE"
    log "已還原"
}

check_host() {
    local rc=0 unit
    has_gpu_spec || { echo "  NG   找不到 nvidia.com/gpu=all 的 CDI spec"; rc=1; }
    [ -f "$TMPFILES" ] || { echo "  NG   找不到 $TMPFILES"; rc=1; }
    if [ "$(gpu_kind)" = jetson ] && [ ! -f "$UDEV_RULE" ]; then
        echo "  NG   找不到 Jetson 的 udev 規則 $UDEV_RULE"
        rc=1
    fi
    if { has_refresh_unit || has_refresh_unit service; } && ! grep -Fqs 'nvidia.com/gpu' "$CDI_ETC"/*.{yaml,yml,json}; then
        for unit in nvidia-cdi-refresh.path nvidia-cdi-refresh.service; do
            if [ "$(systemctl is-enabled "$unit" 2>/dev/null || true)" != enabled ]; then
                echo "  NG   $unit 未永久啟用"
                rc=1
            fi
        done
    fi
    [ "$rc" -ne 0 ] || echo "  OK   rootless GPU 主機設定完整"
    return "$rc"
}

check_main() (
    local user="$1" uid out check_home
    [ -n "$user" ] || usage 2
    need_root
    uid="$(getent passwd "$user" | cut -d: -f3)" || uid=""
    [ -n "$uid" ] || die "找不到帳號 $user"
    local runtime="/run/user/$uid"
    if [ ! -S "$ROOT$runtime/docker.sock" ]; then
        echo "  NG   $user 的 rootless dockerd 沒有在跑"
        return 1
    fi
    check_home="$(runuser -u "$user" -- mktemp -d /tmp/rootless-gpu.XXXXXXXXXX)"
    trap 'runuser -u "$user" -- rm -rf -- "$check_home"' EXIT
    as_user() {
        runuser -u "$user" -- env -i PATH=/usr/bin:/bin HOME="$check_home" DOCKER_CONFIG="$check_home" \
            XDG_RUNTIME_DIR="$runtime" DOCKER_HOST="unix://$runtime/docker.sock" \
            "${RG_DOCKER:-/usr/bin/docker}" "$@"
    }
    if ! out="$(as_user info 2>/dev/null)" || ! grep -q 'nvidia.com/gpu=all' <<< "$out"; then
        echo "  NG   $user 的 rootless docker 看不到 nvidia.com/gpu=all;請該使用者執行 systemctl --user restart docker"
        return 1
    fi
    if out="$(as_user run --rm --device nvidia.com/gpu=all "$IMAGE" nvidia-smi -L 2>&1)"; then
        echo "  OK   $user 的 rootless docker 可以用 GPU:$out"
    else
        echo "  NG   $user 的 rootless docker 跑 GPU 容器失敗:$out"
        return 1
    fi
    [ "$(gpu_kind)" = jetson ] || return 0
    local node
    if ! node="$(host1x_render)"; then
        echo "  NG   找不到 host1x 的 render node,CUDA 會用不了"
        return 1
    fi
    if out="$(as_user run --rm --device nvidia.com/gpu=all "$IMAGE" sh -c "[ -c \"\$1\" ] && : <> \"\$1\"" _ "$node" 2>&1)"; then
        echo "  OK   $user 的 rootless 容器可以讀寫 $node"
    else
        echo "  NG   $user 的 rootless 容器打不開 $node(CUDA 會失敗,請先執行 here):$out"
        return 1
    fi
)

main() {
    [ $# -ge 1 ] || usage 2
    local cmd="$1"; shift
    case "$cmd" in
        here) here_main ;;
        remove) remove_main ;;
        check)
            if [ $# -eq 0 ]; then check_host; return; fi
            local user=""
            while [ $# -gt 0 ]; do
                case "$1" in
                    --user) [ $# -ge 2 ] || usage 2; user="$2"; shift 2 ;;
                    *) usage 2 ;;
                esac
            done
            check_main "$user"
            ;;
        -h|--help) usage 0 ;;
        *) usage 2 ;;
    esac
}

main "$@"
