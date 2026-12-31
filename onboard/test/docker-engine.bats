#!/usr/bin/env bats

load helper

STATE=/var/lib/onboard/restore/docker-engine

S=/repo/onboard/docker-engine.sh
SRC=/etc/apt/sources.list.d/docker.sources
KEY=/etc/apt/keyrings/docker.asc
FPR=9DC858229FC7DD38854AE2D88D81803C0EBFCD88
NVIDIA_PIN=/etc/apt/preferences.d/nvidia-test
PIN=/etc/apt/preferences.d/docker-official
PIN_TEXT='Package: docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras
Pin: origin download.docker.com
Pin-Priority: 700'

setup() {
    common_setup
    rm -rf "$STATE"
    rm -f "$SRC" "$KEY" "$PIN" "$NVIDIA_PIN"
    stub curl 'while [ $# -gt 0 ]; do if [ "$1" = -o ]; then echo "fake key" > "$2"; fi; shift; done'
    stub gpg 'echo "pub:-:4096:1:8D81803C0EBFCD88:1487788586:::-:::scESA::::::23::0:"; echo "fpr:::::::::${FAKE_FPR:-'"$FPR"'}:"'
    stub apt-get
    stub systemctl
    stub docker 'echo nas-node-exporter'
    stub dpkg-query 'p="${@: -1}"; case ",${FAKE_INSTALLED:-}," in *",$p,"*) printf "install ok installed" ;; *) exit 1 ;; esac'
    setup_done
}
teardown() {
    setup_ok || return 0
    rm -rf "$STATE"
    rm -f "$SRC" "$KEY" "$PIN" "$NVIDIA_PIN" /etc/apt/sources.list.d/zz-test-*
    common_teardown
}
dgx_source() { mkdir -p /etc/apt/sources.list.d; printf 'Types: deb\nURIs: https://repo.download.nvidia.com/baseos/ubuntu/noble/arm64/\nSuites: noble\nComponents: common\n' > /etc/apt/sources.list.d/zz-test-dgx.sources; }
official_installed() { export FAKE_INSTALLED=docker-ce,docker-ce-cli,containerd.io,docker-buildx-plugin,docker-compose-plugin,docker-ce-rootless-extras; }

@test "docker-engine:here 用官方 keyring 與 deb822 來源,換掉 Ubuntu 的 docker.io 並裝官方套件" {
    export FAKE_INSTALLED=docker.io,docker-compose-v2,docker-buildx,containerd,runc,rootlesskit
    run bash "$S" here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat "$KEY")" = "fake key" ]
    [ "$(stat -c %a "$KEY")" = 644 ]
    . /etc/os-release
    grep -qx 'URIs: https://download.docker.com/linux/ubuntu' "$SRC"
    grep -qx "Suites: ${UBUNTU_CODENAME:-$VERSION_CODENAME}" "$SRC"
    grep -qx "Architectures: $(dpkg --print-architecture)" "$SRC"
    grep -qx "Signed-By: $KEY" "$SRC"
    calls | grep -q '^curl .*https://download.docker.com/linux/ubuntu/gpg'
    line="$(calls | grep '^apt-get .*install')"
    for p in docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras \
             docker.io- docker-compose-v2- docker-buildx- containerd- runc- rootlesskit-; do
        [[ " $line " == *" $p "* ]]
    done
    [[ "$line" != *purge* ]]
    calls | grep -q '^systemctl enable --now docker.socket docker.service'
}

@test "docker-engine:--help 說明 check 檢查官方套件、來源與 pin" {
    run bash "$S" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *"官方套件、來源與 pin"* ]]
    [[ "$output" != *"檢查是不是官方套件"* ]]
}

stub_apt_removals() {
    export FAKE_INSTALLED=docker.io,containerd,runc,ca-certificates,curl,gpg
    export EXTRA_REMOVAL="${1:-}"
    stub apt-get 'case "$*" in
        -s|"-s "*|*" -s "*|*" -s")
            printf "Remv %s\n" docker.io containerd runc
            if [ -n "$EXTRA_REMOVAL" ]; then echo "Remv $EXTRA_REMOVAL"; fi ;;
    esac'
}

@test "docker-engine:here 先模擬安裝,只移除 docker.io、containerd、runc 時繼續安裝" {
    stub_apt_removals
    run bash "$S" here
    [ "$status" -eq 0 ]
    mapfile -t installs < <(calls | grep -E '^apt-get (.* )?install( |$)')
    [[ " ${installs[0]} " == *" -s "* ]]
    [[ " ${installs[1]} " == *" docker-ce "* ]]
    [[ " ${installs[1]} " != *" -s "* ]]
    simulated="${installs[0]} "
    [ "${simulated/ -s / }" = "${installs[1]} " ]
}

@test "docker-engine:here 模擬時發現會移除 nvidia-jetpack 就列出套件並停止安裝" {
    stub_apt_removals nvidia-jetpack
    run bash "$S" here
    [ "$status" -ne 0 ]
    [[ "$output" == *"nvidia-jetpack"* ]]
    mapfile -t installs < <(calls | grep -E '^apt-get (.* )?install( |$)')
    [ "${#installs[@]}" -eq 1 ]
    [[ " ${installs[0]} " == *" -s "* ]]
}

@test "docker-engine:金鑰指紋不符時停止,不寫來源、不裝套件" {
    export FAKE_INSTALLED=ca-certificates,curl,gpg
    export FAKE_FPR=0000000000000000000000000000000000000000
    run bash "$S" here
    [ "$status" -ne 0 ]
    [[ "$output" == *"指紋"* ]]
    [ ! -e "$SRC" ]
    [ ! -e "$KEY" ]
    ! calls | grep -q '^apt-get .*install' || false
}

stub_extra_key() {
    stub gpg 'echo "pub:-:4096:1:8D81803C0EBFCD88:1487788586:::-:::scESA::::::23::0:"
        echo "fpr:::::::::'"$FPR"':"
        echo "'"$1"':-:4096:1:0123456789ABCDEF:1487788586::::::e:"
        echo "fpr:::::::::0123456789ABCDEF012345670123456789ABCDEF:"'
}

@test "docker-engine:here 金鑰檔多了一把主金鑰時停止,不寫金鑰、不裝套件" {
    export FAKE_INSTALLED=ca-certificates,curl,gpg
    stub_extra_key pub
    run bash "$S" here
    [ "$status" -ne 0 ]
    [ ! -e "$KEY" ]
    ! calls | grep -q '^apt-get .*install' || false
}

@test "docker-engine:here 接受 Docker 主金鑰後面不同指紋的子金鑰" {
    export FAKE_INSTALLED=ca-certificates,curl,gpg
    stub_extra_key sub
    run bash "$S" here
    [ "$status" -eq 0 ]
    [ "$(cat "$KEY")" = "fake key" ]
}

@test "docker-engine:here 用暫存目錄當 gpg 的 --homedir,不建立 ~/.gnupg" {
    export HOME="$T/home"
    mkdir -p "$HOME"
    run bash "$S" here
    [ "$status" -eq 0 ]
    line="$(calls | grep '^gpg ')"
    [[ "$line" =~ [[:space:]]--homedir[[:space:]]+(/[^[:space:]]+) ]]
    [[ "${BASH_REMATCH[1]}" != "$HOME" && "${BASH_REMATCH[1]}" != "$HOME/"* ]]
    [ ! -e "$HOME/.gnupg" ]
}

@test "docker-engine:here 下載金鑰前先裝缺少的 ca-certificates、curl、gpg" {
    export FAKE_INSTALLED=
    run bash "$S" here
    [ "$status" -eq 0 ]
    mapfile -t steps < <(calls | grep -E '^apt-get (.* )?install( |$)|^curl ')
    [[ "${steps[0]}" == "apt-get "* ]]
    for p in --no-install-recommends ca-certificates curl gpg; do
        [[ " ${steps[0]} " == *" $p "* ]]
    done
    [[ " ${steps[0]} " != *" -s "* ]]
    [[ "${steps[1]}" == "curl "* ]]
}

@test "docker-engine:here 已裝 ca-certificates、curl、gpg 時不重裝" {
    export FAKE_INSTALLED=ca-certificates,curl,gpg
    run bash "$S" here
    [ "$status" -eq 0 ]
    calls | grep -q '^curl .*https://download.docker.com/linux/ubuntu/gpg'
    ! calls | grep -E '^apt-get (.* )?install ' | grep -Eq ' (ca-certificates|curl|gpg)( |$)' || false
}

@test "docker-engine:已經是官方套件時不移除任何套件" {
    export FAKE_INSTALLED=docker-ce,docker-ce-cli,containerd.io,docker-buildx-plugin,docker-compose-plugin,docker-ce-rootless-extras
    run bash "$S" here
    [ "$status" -eq 0 ]
    line="$(calls | grep '^apt-get .*install')"
    [[ "$line" != *"- "* ]]
    [[ "$line" != *-  ]]
}

@test "docker-engine:check 在 docker.io 還在時列 NG" {
    export FAKE_INSTALLED=docker.io,containerd,runc
    run bash "$S" check
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"docker.io"* ]]
    [[ "$output" == *"NG"*"docker-ce"* ]]
}

@test "docker-engine:check 在官方套件與來源都在時全部 OK" {
    export FAKE_INSTALLED=docker-ce,docker-ce-cli,containerd.io,docker-buildx-plugin,docker-compose-plugin,docker-ce-rootless-extras
    run bash "$S" here
    [ "$status" -eq 0 ]
    run bash "$S" check
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" != *"NG"* ]]
}

@test "docker-engine:不是 root 時停止" {
    stub id 'echo 1000'
    run bash "$S" here
    [ "$status" -ne 0 ]
    ! calls | grep -q '^apt-get' || false
}

@test "docker-engine：舊格式的 zz-test-docker.list 直接刪除，只留 deb822 的來源" {
    export FAKE_INSTALLED=docker-ce,docker-ce-cli,containerd.io,docker-buildx-plugin,docker-compose-plugin,docker-ce-rootless-extras
    echo 'deb [arch=amd64 signed-by=/usr/share/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu jammy stable' > /etc/apt/sources.list.d/zz-test-docker.list
    echo 'deb https://example.org/other stable main' > /etc/apt/sources.list.d/zz-test-other.list
    run bash "$S" here
    echo "$output"
    [ "$status" -eq 0 ]
    [ ! -e /etc/apt/sources.list.d/zz-test-docker.list ]
    [ -e /etc/apt/sources.list.d/zz-test-other.list ]
    ! compgen -G '/var/backups/docker-apt-*' || false
    [ -z "$(find /etc/apt -name '*.bak-*' -print -quit)" ]
    [ -f "$SRC" ]
}

@test "docker-engine:重跑時不升級已經裝好的套件(不重啟 docker)" {
    export FAKE_INSTALLED=docker-ce,docker-ce-cli,containerd.io,docker-buildx-plugin,docker-compose-plugin,docker-ce-rootless-extras
    run bash "$S" here
    [ "$status" -eq 0 ]
    calls | grep '^apt-get .*install' | grep -q -- '--no-upgrade'
}

upgrade_setup() {
    export FAKE_INSTALLED="${1:-docker-ce,docker-ce-cli,containerd.io,docker-buildx-plugin,docker-compose-plugin,docker-ce-rootless-extras}"
    stub dpkg-query 'p="${@: -1}"; case "$*" in *Version*) if [ "$p" = containerd.io ]; then n=$(cat "'"$T"'/vq" 2>/dev/null || echo 0); echo $((n+1)) > "'"$T"'/vq"; if [ "$n" -eq 0 ] || [ -n "${FAKE_SAME:-}" ]; then echo 2.2.5; else echo 2.4.3; fi; else echo 1; fi; exit 0 ;; esac; case ",${FAKE_INSTALLED}," in *",$p,"*) printf "install ok installed" ;; *) case ",${FAKE_HELD:-}," in *",$p,"*) printf "hold ok installed" ;; *) exit 1 ;; esac ;; esac'
    stub apt-get "${3:-exit 0}"
    stub ps "${2:-exit 1}"
}

@test "docker-engine:upgrade 只用 --only-upgrade --no-remove 升級已裝的 docker 套件與 toolkit,不改來源" {
    upgrade_setup docker-ce,docker-ce-cli,containerd.io,docker-buildx-plugin,docker-compose-plugin,docker-ce-rootless-extras,nvidia-container-toolkit,nvidia-container-toolkit-base,libnvidia-container1,libnvidia-container-tools
    run bash "$S" upgrade
    echo "$output"
    [ "$status" -eq 0 ]
    u="$(calls | grep -n '^apt-get .*update' | head -n1 | cut -d: -f1)"
    i="$(calls | grep -n '^apt-get .*install' | head -n1 | cut -d: -f1)"
    [ -n "$u" ]
    [ -n "$i" ]
    [ "$u" -lt "$i" ]
    line="$(calls | grep '^apt-get .*install')"
    [[ "$line" == *"--only-upgrade"* ]]
    [[ "$line" == *"--no-remove"* ]]
    for p in docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras \
             nvidia-container-toolkit nvidia-container-toolkit-base libnvidia-container1 libnvidia-container-tools; do
        [[ " $line " == *" $p "* ]]
    done
    [[ "$line" != *"- "* ]]
    [ ! -e "$SRC" ]
    ! calls | grep -q '^curl' || false
}

@test "docker-engine:upgrade 只帶已裝的套件(沒裝的 docker 套件與 toolkit 不帶)" {
    upgrade_setup docker-ce,docker-ce-cli,containerd.io
    run bash "$S" upgrade
    [ "$status" -eq 0 ]
    line="$(calls | grep '^apt-get .*install')"
    for p in docker-ce docker-ce-cli containerd.io; do [[ " $line " == *" $p "* ]]; done
    for p in docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras nvidia-container-toolkit libnvidia-container1; do
        [[ " $line " != *" $p "* ]]
    done
}

@test "docker-engine:upgrade 在還沒裝 docker-ce 時停止，提示先跑 here" {
    upgrade_setup docker.io,containerd,runc
    run bash "$S" upgrade
    [ "$status" -ne 0 ]
    [[ "$output" == *"沒有 docker-ce"*"here"* ]]
    ! calls | grep -q '^apt-get .*install' || false
}

@test "docker-engine:upgrade 升級 containerd.io 後列出在跑的 rootless daemon 要重啟，不自己重啟" {
    upgrade_setup "" 'printf "alice\nbob\nalice\n"'
    run bash "$S" upgrade
    echo "$output"
    [ "$status" -eq 0 ]
    calls | grep -q '^ps -C rootlesskit -o user'
    [[ "$output" == *"alice"* ]]
    [[ "$output" == *"bob"* ]]
    [ "$(grep -o 'alice' <<<"$output" | wc -l)" -eq 1 ]
    [[ "$output" == *"systemctl --user restart docker"* ]]
    [[ "$output" == *"停止"* ]]
    ! calls | grep -q '^systemctl .*restart' || false
}

@test "docker-engine:upgrade containerd.io 沒變時不要求重啟 rootless daemon" {
    export FAKE_SAME=1
    upgrade_setup "" 'printf "alice\n"'
    run bash "$S" upgrade
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" != *"systemctl --user restart docker"* ]]
}

@test "docker-engine:upgrade 先列出會跟著重啟的 rootful 容器" {
    upgrade_setup
    run bash "$S" upgrade
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"rootful"*"nas-node-exporter"* ]]
    d="$(calls | grep -n '^docker ps' | head -n1 | cut -d: -f1)"
    i="$(calls | grep -n '^apt-get .*install' | head -n1 | cut -d: -f1)"
    [ -n "$d" ]
    [ -n "$i" ]
    [ "$d" -lt "$i" ]
}

@test "docker-engine:upgrade 把 hold 住的套件當成已裝，交給 apt 處理 hold" {
    export FAKE_HELD=docker-ce,nvidia-container-toolkit
    upgrade_setup docker-ce-cli,containerd.io
    run bash "$S" upgrade
    echo "$output"
    [ "$status" -eq 0 ]
    line="$(calls | grep '^apt-get .*install')"
    [[ " $line " == *" docker-ce "* ]]
    [[ " $line " == *" nvidia-container-toolkit "* ]]
}

@test "docker-engine:upgrade apt 失敗但 containerd.io 已換版時，仍提示 rootless 重啟再回報失敗" {
    upgrade_setup "" 'printf "alice\n"' 'case "$*" in *install*) exit 100 ;; esac'
    run bash "$S" upgrade
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"alice"* ]]
    [[ "$output" == *"systemctl --user restart docker"* ]]
    [[ "$output" == *"失敗"* ]]
}

@test "docker-engine:upgrade 不動既有的來源、金鑰、舊格式來源與 preferences" {
    upgrade_setup
    mkdir -p /etc/apt/keyrings /etc/apt/preferences.d /etc/apt/sources.list.d
    echo src-sentinel > "$SRC"; echo key-sentinel > "$KEY"
    echo 'deb https://download.docker.com/linux/ubuntu noble stable' > /etc/apt/sources.list.d/docker.list
    echo pin-sentinel > /etc/apt/preferences.d/docker-official
    run bash "$S" upgrade
    r="$status"
    a="$(cat "$SRC")"; b="$(cat "$KEY")"; c="$(cat /etc/apt/sources.list.d/docker.list)"; d="$(cat /etc/apt/preferences.d/docker-official)"
    rm -f /etc/apt/sources.list.d/docker.list /etc/apt/preferences.d/docker-official
    [ "$r" -eq 0 ]
    [ "$a" = src-sentinel ]
    [ "$b" = key-sentinel ]
    [ "$d" = pin-sentinel ]
    [ "$c" = 'deb https://download.docker.com/linux/ubuntu noble stable' ]
}

@test "docker-engine:多餘的參數(例如 --dry-run)時停止，不執行升級" {
    upgrade_setup
    run bash "$S" upgrade --dry-run
    [ "$status" -ne 0 ]
    ! calls | grep -q '^apt-get' || false
}

@test "docker-engine:upgrade 不是 root 時停止" {
    stub id 'echo 1000'
    run bash "$S" upgrade
    [ "$status" -ne 0 ]
    [[ "$output" == *"root"* ]]
    ! calls | grep -q '^apt-get' || false
}

@test "docker-engine:here 在有 DGX OS 來源的機器寫 pin,只讓 6 個 docker 套件走官方來源" {
    official_installed; dgx_source; rm -f "$PIN"
    run bash "$S" here
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$(cat "$PIN")" = "$PIN_TEXT" ]
    [ "$(stat -c %a "$PIN")" = 644 ]
}

@test "docker-engine:here 在沒有 NVIDIA 來源的機器寫入 Docker 官方 pin" {
    official_installed; rm -f "$PIN"
    run bash "$S" here
    [ "$status" -eq 0 ]
    cmp "$PIN" <(printf '%s\n' "$PIN_TEXT")
    [ "$(stat -c %a "$PIN")" = 644 ]
}

assert_pin_unchanged_on_rerun() {
    official_installed; rm -f "$PIN"
    run bash "$S" here
    [ "$status" -eq 0 ]
    m1="$(stat -c %Y.%i "$PIN")"
    sleep 1
    run bash "$S" here
    [ "$status" -eq 0 ]
    [ "$(stat -c %Y.%i "$PIN")" = "$m1" ]
    [ "$(cat "$PIN")" = "$PIN_TEXT" ]
}

@test "docker-engine:here 在有 DGX OS 來源的機器重跑時 pin 不變" {
    dgx_source
    assert_pin_unchanged_on_rerun
}

@test "docker-engine:here 在沒有 NVIDIA 來源的機器重跑時 pin 不變" {
    assert_pin_unchanged_on_rerun
}

@test "docker-engine:here 在 Jetson 寫入 Docker 官方 pin,保留既有的 NVIDIA pin" {
    official_installed; rm -f "$PIN"; mkdir -p /etc/apt/sources.list.d /etc/apt/preferences.d
    echo 'deb https://repo.download.nvidia.com/jetson/common r39.2 main' > /etc/apt/sources.list.d/zz-test-jetson.list
    printf 'Package: *\nPin: origin repo.download.nvidia.com\nPin-Priority: 600\n' > "$T/nvidia-test"
    cp "$T/nvidia-test" "$NVIDIA_PIN"
    run bash "$S" here
    [ "$status" -eq 0 ]
    cmp "$T/nvidia-test" "$NVIDIA_PIN"
    cmp "$PIN" <(printf '%s\n' "$PIN_TEXT")
    [ "$(stat -c %a "$PIN")" = 644 ]
}

@test "docker-engine:check 在沒有 NVIDIA 來源的機器沒有 pin 時列 NG" {
    official_installed
    run bash "$S" here
    [ "$status" -eq 0 ]
    rm -f "$PIN"
    run bash "$S" check
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"docker-official"* ]]
}

@test "docker-engine:check 在沒有 NVIDIA 來源的機器 pin 正確時 OK" {
    official_installed
    run bash "$S" here
    [ "$status" -eq 0 ]
    run bash "$S" check
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"*"docker-official"* ]]
}

@test "docker-engine:check 在 pin 優先權錯誤時列 NG，here 修正後再檢查為 OK" {
    official_installed
    run bash "$S" here
    [ "$status" -eq 0 ]
    printf '%s\n' "${PIN_TEXT/700/500}" > "$PIN"
    run bash "$S" check
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"docker-official"* ]]
    run bash "$S" here
    [ "$status" -eq 0 ]
    cmp "$PIN" <(printf '%s\n' "$PIN_TEXT")
    run bash "$S" check
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"*"docker-official"* ]]
}

@test "docker-engine:check 在 DGX OS 來源的機器沒有 pin 時列 NG" {
    official_installed; dgx_source
    run bash "$S" here
    [ "$status" -eq 0 ]
    rm -f "$PIN"
    run bash "$S" check
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"docker-official"* ]]
}

@test "docker-engine:check 在 DGX OS 來源的機器 pin 正確時 OK" {
    official_installed; dgx_source
    run bash "$S" here
    run bash "$S" check
    echo "$output"
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK"*"docker-official"* ]]
}

@test "docker-engine：只有舊版 Docker 來源時，check 提示轉換，執行 here 後通過" {
    official_installed
    legacy=/etc/apt/sources.list.d/zz-test-docker.list
    echo 'deb https://download.docker.com/linux/ubuntu noble stable' > "$legacy"
    run bash "$S" check
    [ "$status" -ne 0 ]
    [[ "$output" == *"NG"*"舊格式"*"$legacy"*"sudo bash onboard/docker-engine.sh here"*"docker.sources"* ]]
    [[ "$output" != *"沒有官方 apt 來源"* ]]
    run bash "$S" here
    [ "$status" -eq 0 ]
    run bash "$S" check
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK   apt 來源 $SRC"* ]]
}

@test "docker-engine：缺少前置套件時，首次 apt-get update 前移走舊來源" {
    export FAKE_INSTALLED=
    export LEGACY=/etc/apt/sources.list.d/zz-test-docker.list
    echo 'deb https://download.docker.com/linux/ubuntu noble stable' > "$LEGACY"
    stub apt-get 'if [ "$1" = update ] && [ -e "$LEGACY" ]; then exit 100; fi'
    run bash "$S" here
    [ "$status" -eq 0 ]
    [ "$(calls | grep -c '^apt-get update')" -eq 2 ]
    [ ! -e "$LEGACY" ]
    ! compgen -G '/var/backups/docker-apt-*' || false
}

@test "docker-engine：新舊來源並存時，check 列出所有舊檔，執行 here 後通過" {
    official_installed
    run bash "$S" here
    [ "$status" -eq 0 ]
    legacy=/etc/apt/sources.list.d/zz-test-docker.list
    sed -n 's/^URIs: /deb /p' "$SRC" > "$legacy"
    cp "$legacy" "${legacy%.list}-extra.list"
    for state in valid broken; do
        if [ "$state" = broken ]; then : > "$SRC"; fi
        run bash "$S" check
        [ "$status" -eq 1 ]
        [[ "$output" == *"NG   舊格式 $legacy，執行 sudo bash onboard/docker-engine.sh here"* ]]
        [[ "$output" == *"NG   舊格式 ${legacy%.list}-extra.list"* ]]
        [[ "$output" != *"OK   apt 來源"* ]]
    done
    run bash "$S" here
    [ "$status" -eq 0 ]
    run bash "$S" check
    [ "$status" -eq 0 ]
}

@test "docker-engine：移走舊來源後更新失敗，提示重跑 here 並可恢復" {
    official_installed
    run bash "$S" here
    [ "$status" -eq 0 ]
    mv "$SRC" /etc/apt/sources.list.d/zz-test-docker.list
    stub apt-get 'exit 100'
    run bash "$S" here
    [ "$status" -ne 0 ]
    [[ "$output" == *"重跑 sudo bash onboard/docker-engine.sh here"* ]]
    [ ! -e "$SRC" ]
    stub apt-get
    run bash "$S" here
    [ "$status" -eq 0 ]
    run bash "$S" check
    [ "$status" -eq 0 ]
}

@test "docker-engine:restore 沒有備份時失敗並說明原因" {
    run bash "$S" restore
    [ "$status" -ne 0 ]
    [[ "$output" =~ (沒有|找不到|尚無|無可用|未找到).*(備份|記錄|紀錄)|(備份|記錄|紀錄).*不存在 ]]
}

@test "docker-engine:here 建立 restore 備份，重跑後還原最初的來源、金鑰與 pin，保留既有套件" {
    official_installed
    mkdir -p /etc/apt/keyrings /etc/apt/preferences.d
    legacy=/etc/apt/sources.list.d/zz-test-docker.list
    echo 'deb https://download.docker.com/linux/ubuntu noble stable' > "$legacy"
    cp "$legacy" "$T/legacy"
    echo old-source > "$SRC"
    echo old-key > "$KEY"
    echo old-pin > "$PIN"
    bash "$S" here
    [ "$(stat -c %a "$STATE")" = 700 ]
    [ -n "$(find "$STATE" -type f -print -quit)" ]
    bash "$S" here
    : > "$T/log/calls"
    run bash "$S" restore
    [ "$status" -eq 0 ]
    cmp "$T/legacy" "$legacy"
    [ "$(cat "$SRC")" = old-source ]
    [ "$(cat "$KEY")" = old-key ]
    [ "$(cat "$PIN")" = old-pin ]
    ! calls | grep -Eq '^apt-get (.* )?(remove|purge) ' || false
}

@test "docker-engine:原本是 docker.io 時 restore 只還原 apt 設定，不動套件與服務" {
    export FAKE_INSTALLED=docker.io,containerd,runc
    bash "$S" here
    official_installed
    : > "$T/log/calls"
    run bash "$S" restore
    [ "$status" -eq 0 ]
    ! calls | grep -Eq '^apt-get ' || false
    ! calls | grep -Eq '^systemctl ' || false
}

@test "docker-engine:restore 不接受多餘參數，不移除套件" {
    export FAKE_INSTALLED=
    bash "$S" here
    official_installed
    : > "$T/log/calls"
    run bash "$S" restore --dry-run
    [ "$status" -ne 0 ]
    ! calls | grep -Eq '^apt-get ' || false
    [ -e "$SRC" ]
}

@test "docker-engine:pin 是符號連結時 restore 還原連結與內容" {
    official_installed
    mkdir -p /etc/apt/preferences.d
    echo old-pin > "$T/real-pin"
    ln -sfn "$T/real-pin" "$PIN"
    bash "$S" here
    run bash "$S" restore
    [ "$status" -eq 0 ]
    [ -L "$PIN" ]
    [ "$(readlink "$PIN")" = "$T/real-pin" ]
    [ "$(cat "$T/real-pin")" = old-pin ]
}

@test "docker-engine:restore 移除新增的設定，不移除套件、不動服務" {
    export FAKE_INSTALLED=
    bash "$S" here
    official_installed
    : > "$T/log/calls"
    run bash "$S" restore
    [ "$status" -eq 0 ]
    [ ! -e "$SRC" ]
    [ ! -e "$KEY" ]
    [ ! -e "$PIN" ]
    ! calls | grep -Eq '^apt-get ' || false
    ! calls | grep -Eq '^systemctl ' || false
}

@test "docker-engine:金鑰與舊版來源是符號連結時 restore 還原連結與內容" {
    official_installed
    mkdir -p /etc/apt/keyrings
    echo old-key > "$T/real-key"
    chmod 640 "$T/real-key"
    cp "$T/real-key" "$T/before"
    ln -sfn "$T/real-key" "$KEY"
    legacy=/etc/apt/sources.list.d/zz-test-docker.list
    echo 'deb https://download.docker.com/linux/ubuntu noble stable' > "$T/real-list"
    ln -sfn "$T/real-list" "$legacy"
    bash "$S" here
    run bash "$S" restore
    [ "$status" -eq 0 ]
    [ -L "$KEY" ]
    [ "$(readlink "$KEY")" = "$T/real-key" ]
    cmp "$T/before" "$KEY"
    [ "$(stat -Lc %a "$KEY")" = 640 ]
    [ -L "$legacy" ]
    [ "$(readlink "$legacy")" = "$T/real-list" ]
    [ ! -e "$STATE" ]
}

@test "docker-engine:金鑰與來源內容正確時 here 仍修正權限，restore 還原原有權限" {
    official_installed
    bash "$S" here
    rm -rf "$STATE"
    chmod 0600 "$KEY"
    chmod 0664 "$SRC"
    bash "$S" here
    [ "$(stat -c %a "$KEY")" = 644 ]
    [ "$(stat -c %a "$SRC")" = 644 ]
    bash "$S" restore
    [ "$(stat -c %a "$KEY")" = 600 ]
    [ "$(stat -c %a "$SRC")" = 664 ]
}

@test "docker-engine:已是目標狀態時不重寫金鑰、來源與 pin，也沒有可還原的記錄" {
    official_installed
    export FAKE_INSTALLED="$FAKE_INSTALLED,ca-certificates,curl,gpg"
    bash "$S" here
    rm -rf "$STATE"
    touch -t 200001010000 "$KEY" "$SRC" "$PIN"
    before="$(stat -c '%i %y' "$KEY" "$SRC" "$PIN")"
    bash "$S" here
    [ "$(stat -c '%i %y' "$KEY" "$SRC" "$PIN")" = "$before" ]
    [ ! -e "$STATE" ]
    run bash "$S" restore
    [ "$status" -ne 0 ]
}
