package_setup() {
    common_setup
    export GPU_ROOT="$R"
    mkdir -p "$R"/{boot,etc/apt/sources.list.d,usr/share/keyrings,proc/driver/nvidia,sys/bus/pci/devices/01}
    echo ID=ubuntu > "$R/etc/os-release"
    echo 0x10de > "$R/sys/bus/pci/devices/01/vendor"
    echo 0x030200 > "$R/sys/bus/pci/devices/01/class"
    : > "$T/installed"
    : > "$T/holds"
    : > "$T/simulation"
    stub uname 'case "$1" in -m) echo x86_64 ;; -r) echo 6.8.0-9-generic ;; esac'
    stub dpkg-query '
        found=1
        while read -r pkg; do
            match=0; patterns=0
            for arg; do
                [[ "$arg" == -* ]] && continue
                patterns=1
                [[ "$pkg" == $arg ]] && match=1
            done
            (( match || !patterns )) || continue
            found=0
            case "$*" in
                *db:Status-Abbrev*Package*) echo "ii  $pkg" ;;
                *db:Status-Abbrev*) echo "ii " ;;
                *Status*) echo "install ok installed" ;;
                *) echo "$pkg" ;;
            esac
        done < "$T/installed"
        exit "$found"'
    stub apt-get '
        case " $* " in
            *" -s "*) cat "$T/simulation" ;;
            *" install "*)
                for p; do
                    case "$p" in linux-*|nvidia-*) echo "$p" >> "$T/installed" ;; esac
                done
                sort -u -o "$T/installed" "$T/installed" ;;
        esac'
    stub apt-mark 'case "$1" in
        showhold) cat "$T/holds" ;;
        hold) shift; printf "%s\n" "$@" >> "$T/holds" ;;
    esac'
    stub apt 'exit 1'
    stub docker 'exit 1'
    stub curl 'exit 1'
}

skip_packages() {
    local action
    for action in here check; do
        if [ "$action" = here ]; then run bash "$SCRIPT" here "$@"
        else run bash "$SCRIPT" check; fi
        [ "$status" -eq 0 ]
        [ "${#lines[@]}" -eq 1 ]
        [ -n "$output" ]
    done
    refute_calls '^(apt|dpkg-query|curl|gpg|modinfo|nvidia-smi|systemctl|docker)'
    [ ! -e "$R/run/reboot-required" ]
    [ ! -e "$R/etc/apt/sources.list.d/nvidia-container-toolkit.list" ]
    [ ! -e "$R/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg" ]
}

vendor_images() {
    local marker
    for marker in nv_tegra_release dgx-release; do
        touch "$R/etc/$marker"
        skip_packages "$@"
        rm "$R/etc/$marker"
    done
    rm "$R/sys/bus/pci/devices/01/vendor"
    touch "$R/etc/nv_tegra_release"
    skip_packages "$@"
}

no_display() {
    echo 0x040300 > "$R/sys/bus/pci/devices/01/class"
    mkdir -p "$R/sys/bus/pci/devices/02"
    echo 0x8086 > "$R/sys/bus/pci/devices/02/vendor"
    echo 0x030000 > "$R/sys/bus/pci/devices/02/class"
    skip_packages "$@"
}
