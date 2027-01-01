ROOT="${GPU_ROOT:-}"

die() { echo "錯誤：$*" >&2; exit 1; }

gpu_target() {
    local dev
    if [ -e "$ROOT/etc/nv_tegra_release" ] || [ -e "$ROOT/etc/dgx-release" ]; then
        echo "  OK   廠商映像已提供 NVIDIA 驅動與 toolkit，略過"
        exit 0
    fi
    for dev in "$ROOT"/sys/bus/pci/devices/*; do
        [ -r "$dev/vendor" ] && [ -r "$dev/class" ] || continue
        [[ "$(< "$dev/vendor")" = 0x10de && "$(< "$dev/class")" == 0x03* ]] && return 0
    done
    [ "${1:-}" != --require-gpu ] || die "類別選錯，這台沒有 NVIDIA 顯示卡，請確認 GPU 設定"
    echo "  OK   沒有 NVIDIA 顯示卡，略過"
    exit 0
}

installed_packages() {
    { dpkg-query -W -f='${db:Status-Abbrev} ${Package}\n' || [ "$?" -eq 1 ]; } | awk '$1 ~ /^[ih]i$/ {print $2}' | sort -u
}

remove_packages() {
    local state="$1" packages=() holds=() plan extra
    [ -s "$state/packages" ] || die "沒有這支腳本的安裝紀錄，停止移除"
    mapfile -t packages < "$state/packages"
    plan="$(LC_ALL=C apt-get -s remove "${packages[@]}")"
    extra="$(awk '/^Remv / {print $2}' <<< "$plan" | grep -Fvx -f "$state/packages" || true)"
    [ -z "$extra" ] || die "還會移除其他套件，停止移除：$extra"
    if [ -s "$state/holds" ]; then
        mapfile -t holds < "$state/holds"
        apt-mark unhold "${holds[@]}"
        rm -f "$state/holds"
    fi
    DEBIAN_FRONTEND=noninteractive apt-get -y remove "${packages[@]}" </dev/null
    rm -f "$state/packages" "$state/installing"
}
