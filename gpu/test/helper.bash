SCRIPT=/repo/gpu/install-rootless-gpu.sh

common_setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"
    R="$T/root"
    mkdir -p "$T/bin" "$T/log" "$R/etc/nvidia-container-runtime" "$R/etc/docker" "$R/etc/cdi" "$R/var/run/cdi" "$R/dev" "$R/var/lib/rootless-gpu"
    export T R PATH="$T/bin:$PATH" RG_ROOT="$R" RG_DOCKER="$T/bin/docker"
    mkdir -p "$R/run/user/5001"
    (cd "$R/run/user/5001" && perl -MSocket -e 'socket(S, AF_UNIX, SOCK_STREAM, 0) && bind(S, sockaddr_un("docker.sock")) or die $!')
    printf 'disable-require = false\n[nvidia-container-cli]\n#no-cgroups = false\nldconfig = "@/sbin/ldconfig"\n' > "$R/etc/nvidia-container-runtime/config.toml"
    printf '{"runtimes":{"nvidia":{"args":[],"path":"nvidia-container-runtime"}}}\n' > "$R/etc/docker/daemon.json"
    stub systemctl 'case "$*" in
        is-enabled*) [ "${!#}" = "nvidia-cdi-refresh.${FAKE_ENABLED_UNIT:-}" ] || exit 1; echo enabled ;;
        "start nvidia-cdi-refresh.service")
            echo generated > "$R/var/run/cdi/nvidia.yaml"
            echo nvidia.com/gpu=all > "$T/cdi-list" ;;
    esac'
    stub udevadm
    stub systemd-tmpfiles
    stub runuser 'while [ "$1" != "--" ]; do shift; done; shift; exec "$@"'
    stub getent 'case "$*" in "passwd alice") echo "alice:x:5001:5001::/home/alice:/bin/bash" ;; *) exit 2 ;; esac'
    stub nvidia-ctk 'case "$*" in
        --version) echo "NVIDIA Container Toolkit CLI version ${FAKE_CTK_VERSION:-1.20.0}" ;;
        "cdi list") cat "$T/cdi-list" 2>/dev/null ;;
        "cdi generate --output="*)
            echo generated > "${3#--output=}" || exit 1
            if [ -z "${FAKE_EMPTY_LIST:-}" ]; then echo nvidia.com/gpu=all > "$T/cdi-list"; fi ;;
    esac'
    stub id 'case "$*" in -u) echo 0 ;; "-nG "*) echo "${FAKE_GROUPS:-users}" ;; *) /usr/bin/id "$@" ;; esac'
}

common_teardown() { rm -rf "$T"; }

stub() {
    printf '#!/bin/bash\necho "$(basename "$0") $*" >> "%s/log/calls"\n%s\n' "$T" "${2:-exit 0}" > "$T/bin/$1"
    chmod +x "$T/bin/$1"
}

calls() { cat "$T/log/calls" 2>/dev/null || true; }

x86_gpu() { : > "$R/dev/nvidiactl"; }

jetson_gpu() {
    : > "$R/dev/nvmap"
    echo "# R39 (release), REVISION: 2.2" > "$R/etc/nv_tegra_release"
}

jetson_render_nodes() {
    mkdir -p "$R/sys/bus/host1x" "$R/sys/bus/platform" "$R/sys/class/drm/renderD128/device" "$R/sys/class/drm/renderD129/device"
    ln -s "$R/sys/bus/host1x" "$R/sys/class/drm/renderD128/device/subsystem"
    ln -s "$R/sys/bus/platform" "$R/sys/class/drm/renderD129/device/subsystem"
}

with_refresh_unit() {
    mkdir -p "$R/usr/lib/systemd/system"
    : > "$R/usr/lib/systemd/system/nvidia-cdi-refresh.path"
    : > "$R/usr/lib/systemd/system/nvidia-cdi-refresh.service"
}

with_cdi_spec() {
    printf 'cdiVersion: 0.7.0\nkind: nvidia.com/gpu\n' > "$R/var/run/cdi/nvidia.yaml"
    printf 'nvidia.com/gpu=0\nnvidia.com/gpu=all\n' > "$T/cdi-list"
}

snapshot_globals() {
    sha256sum "$R/etc/nvidia-container-runtime/config.toml" "$R/etc/docker/daemon.json" > "$T/globals.sha"
}

globals_unchanged() { sha256sum -c --quiet "$T/globals.sha"; }

refute_calls() {
    if calls | grep -q -E -e "$1"; then
        echo "不應該出現的呼叫:$(calls | grep -E -e "$1")" >&2
        return 1
    fi
}
