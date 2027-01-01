#!/usr/bin/env bats

load helper
load packages

setup() {
    package_setup
    SCRIPT=/repo/gpu/install-container-toolkit.sh
    export FINGERPRINT=C95B321B61E88C1809C4F759DDCAE044F796ECB0
    key=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
    list="$R/etc/apt/sources.list.d/nvidia-container-toolkit.list"
    stub curl 'while [ "$#" -gt 0 ]; do
        if [ "$1" = -o ]; then echo key > "$2"; exit; fi
        shift
    done; echo key'
    stub gpg 'case "$*" in
        *--show-keys*) cat "$T/keys" ;;
        *--dearmor*)
            while [ "$#" -gt 0 ]; do
                case "$1" in -o|--output) echo binary > "$2"; exit ;; esac
                shift
            done
            echo binary ;;
    esac'
    printf 'pub:::::::::\nfpr:::::::::%s:\nsub:::::::::\nfpr:::::::::BAD:\n' "$FINGERPRINT" > "$T/keys"
    snapshot_globals
}
teardown() { common_teardown; }

@test "toolkit 在 Jetson 和 DGX 不呼叫 apt" {
    vendor_images
}

@test "toolkit 沒有 NVIDIA 顯示卡時略過" {
    no_display
}

@test "主金鑰指紋不符、只有子金鑰相符或有多把主金鑰時拒絕安裝" {
    for type in bad sub pub; do
        case "$type" in
            bad) printf 'pub:::::::::\nfpr:::::::::BAD:\n' ;;
            sub) printf 'pub:::::::::\nfpr:::::::::BAD:\nsub:::::::::\nfpr:::::::::%s:\n' "$FINGERPRINT" ;;
            pub) printf 'pub:::::::::\nfpr:::::::::%s:\npub:::::::::\nfpr:::::::::BAD:\n' "$FINGERPRINT" ;;
        esac > "$T/keys"
        run bash "$SCRIPT" here
        [ "$status" -eq 1 ]
        [[ "$output" == *指紋* || "$output" == *主金鑰* ]]
        [ ! -e "$R$key" ]
        [ ! -e "$list" ]
        refute_calls '^apt'
    done
}

@test "toolkit 設定簽章來源，重跑不重裝、不改 Docker 或 hold" {
    run bash "$SCRIPT" here
    [ "$status" -eq 0 ]
    calls | grep -F 'https://nvidia.github.io/libnvidia-container/gpgkey'
    calls | grep '^gpg .*--show-keys' | grep -- --with-colons
    [ -s "$R$key" ]
    grep -F "signed-by=$key" "$list" | grep -F 'https://nvidia.github.io/libnvidia-container/stable/deb/$(ARCH) /'
    grep -qx nvidia-container-toolkit "$T/installed"
    refute_calls '^(apt-mark|docker|systemctl|nvidia-ctk runtime)'
    : > "$T/log/calls"
    run bash "$SCRIPT" here
    [ "$status" -eq 0 ]
    refute_calls '^(apt|curl|gpg|docker|systemctl|nvidia-ctk runtime)'
    globals_unchanged
    run bash "$SCRIPT" remove
    [ "$status" -eq 0 ]
    calls | grep -E '^apt-get .*(remove|purge) .*nvidia-container-toolkit'
}

@test "既有 toolkit 不重裝也不移除，check 依 nvidia-ctk 判斷" {
    echo nvidia-container-toolkit > "$T/installed"
    run bash "$SCRIPT" here
    [ "$status" -eq 0 ]
    run bash "$SCRIPT" remove
    refute_calls '^(apt|curl|gpg)'
    run bash "$SCRIPT" check
    [ "$status" -eq 0 ]
    rm "$T/bin/nvidia-ctk"
    run bash "$SCRIPT" check
    [ "$status" -eq 1 ]
    [[ "$output" == *nvidia-ctk* ]]
}

@test "toolkit 安裝禁止移除其他套件" {
    run bash "$SCRIPT" here
    [ "$status" -eq 0 ]
    calls | grep '^apt-get .*install .*nvidia-container-toolkit' | grep -w -- --no-remove
}
