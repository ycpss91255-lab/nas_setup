#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'TXT'
主機更新與同組比對

用法:
  bash host-update.sh preview [--all]   預覽更新，--all 列出其他套件
  sudo bash host-update.sh apply [--yes] 更新但不重開機，--yes 略過確認
  bash host-update.sh check             重開機後檢查
  bash host-update.sh collect           印出本機原始資料
  bash host-update.sh align --config FILE [--login USER] [--ssh-opt OPT]... [--group NAME] [--all]

align 結束碼 0 表示一致，2 表示有差異，3 表示收集失敗。--all 列出套件差異明細。
TXT
    exit "${1:-1}"
}

die() { echo "錯誤:$*" >&2; exit 1; }
log() { echo "==> $*"; }

init() {
    export LC_ALL=C.UTF-8
    root=${HU_ROOT:-}
    state=$root/var/lib/onboard/host-update
    pending=$state/pending-holds
    phased=APT::Get::Always-Include-Phased-Updates=true
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
}

simulate() {
    sed 's/^Status: hold ok /Status: install ok /' "$root/var/lib/dpkg/status" > "$tmp/status"
    LC_ALL=C apt-get -s -o Dir::State::status="$tmp/status" -o "$phased" dist-upgrade |
        awk '$1=="Inst" {
            old=($3 ~ /^\[/)
            print $2, (old ? substr($3,2,length($3)-2) : "新增"), substr($(3+old),2)
        }
        $1=="Remv" || $1=="Purg" {print $2, "移除"}' > "$tmp/plan" || die "APT 模擬失敗"
}

versions() {
    dpkg-query -W -f='${db:Status-Abbrev} ${binary:Package} ${Version}\n' |
        awk '/^[ih]i/ {print $2, $3}'
}

kernels() {
    local f
    for f in "$root"/boot/vmlinuz-[0-9]*; do
        [ ! -e "$f" ] || echo "${f##*/vmlinuz-}"
    done
}

module() { [ -n "$1" ] && modinfo -k "$1" -F version nvidia 2>/dev/null; }

driver_module() {
    local have want
    have=$(module "$latest") || return 1
    want=$(sed -nE 's/^nvidia-(driver|headless)-[0-9][^ ]* ([0-9]+:)?([0-9.]+).*/\3/p' "$tmp/versions" | sort -V | tail -1)
    [[ -z $want || $have = "$want" ]] || { echo "模組 $have，驅動 $want"; return 1; }
}

inspect() {
    versions > "$tmp/versions"
    latest=$(kernels | sort -V | tail -1)
    running=$(uname -r)
    pinned=$(sed -n 's/^GRUB_DEFAULT=.*>gnulinux-\(.*\)-advanced-.*/\1/p' "$root/etc/default/grub.d/zz-lab-kernel-pin.cfg" 2>/dev/null || true)
    boot=${pinned:-$latest}
    driver=$root/sys/module/nvidia/version
    gpu=no
    if [ -e "$root/etc/nv_tegra_release" ]; then
        gpu=jetson
    elif [ -e "$driver" ] || grep -Eq '^nvidia-(driver[-: ]|headless-)' "$tmp/versions"; then
        gpu=yes
    fi
}

gpu_preview() {
    local target=$1 rebuild=$2 branch p dkms=no headers=no ready=no
    case $gpu in
        no) echo "不適用"; return ;;
        jetson) echo "不適用（隨 L4T 更新）"; return ;;
    esac
    if [ -n "$boot" ] && ! module "$boot" >/dev/null; then
        echo "警告：核心 $boot 缺 NVIDIA 模組，更新前不可重開機"
    fi
    branch=$(awk -F '[-: ]' '
        /^nvidia-(driver|headless)-[0-9]+([-: ]|$)/ && $0 !~ / 移除$/ {
            if (FILENAME==ARGV[1]) {if ($3+0 > planned) planned=$3+0}
            else if ($3+0 > installed) installed=$3+0
        }
        END {print planned ? planned : installed, (planned && installed && planned != installed ? "yes" : "no")}' "$tmp/plan" "$tmp/versions")
    if [ "${branch#* }" = yes ]; then rebuild=yes; fi
    branch=${branch% *}
    if [[ -z $branch || ( -e $root/boot/vmlinuz-$target && $rebuild = no ) ]]; then
        if module "$target" >/dev/null; then ready=yes; fi
    else
        while read -r p; do
            case $p in
                linux-modules-nvidia-"$branch"-"$target"|linux-modules-nvidia-"$branch"-*-"$target") ready=yes ;;
                nvidia-dkms-"$branch"|nvidia-dkms-"$branch"-*) dkms=yes ;;
                linux-headers-"$target") headers=yes ;;
            esac
        done < "$tmp/packages"
    fi
    if [[ -n $target && ( $ready = yes || ( $dkms = yes && $headers = yes ) ) ]]; then
        echo "OK 核心 $target 有對應的 NVIDIA 模組"
    else
        echo "NG 核心 $target 沒有對應的 NVIDIA 模組，重開後 GPU 會不能用"
        rc=1
    fi
}

preview() {
    local stamp target name old new p kind snaps rebuild=no
    local -a reasons=()
    inspect
    simulate
    apt-mark showhold > "$tmp/holds"
    log "套件清單最後更新時間"
    stamp=$(find "$root/var/lib/apt/lists" -printf '%T@\n' -name partial -prune 2>/dev/null | sort -n | tail -1 || true)
    stamp=${stamp%%.*}
    if [ -n "$stamp" ]; then date -d "@$stamp"; else echo "查不到"; fi
    if (( $(date +%s) - ${stamp:-0} > 172800 )); then echo "請先執行 sudo apt-get update"; fi

    { awk '$1 !~ /^linux-image-/ {print $1}' "$tmp/versions"; kernels | sed 's/^/linux-image-/'; } |
        awk '{sub(/:.*/, "", $1); if ($2=="移除") delete a[$1]; else a[$1]=1}
             END {for (p in a) print p}' - "$tmp/plan" > "$tmp/packages"
    target=$(sed -n 's/^linux-image-\([0-9].*\)/\1/p' "$tmp/packages" | sort -V | tail -1)
    for kind in 核心 NVIDIA Docker 其他 移除; do : > "$tmp/$kind"; done
    while read -r name old new; do
        p=${name%%:*}
        if [ "$old" = 移除 ]; then
            echo "$name" >> "$tmp/移除"
            case $p in
                linux-modules-nvidia-*-"$target"|linux-headers-"$target") rebuild=yes ;;
                linux-image-*|linux-modules-*|linux-headers-*) ;;
                *) echo "NG 不允許移除 $name"; rc=1 ;;
            esac
            continue
        fi
        case $p in
            linux-modules-nvidia-*-"$target"|nvidia-dkms-*|nvidia-kernel-source-*|linux-headers-"$target") rebuild=yes ;;
        esac
        case $p in
            linux-image-*|linux-headers-*|linux-generic*|linux-firmware*|nvidia-l4t-*) kind=核心 ;;
            *nvidia*|*cuda*) kind=NVIDIA ;;
            linux-modules-*) kind=核心 ;;
            docker-*|containerd*) kind=Docker ;;
            *) kind=其他 ;;
        esac
        echo "$name $old -> $new" >> "$tmp/$kind"
        case $p in
            linux-image-*|nvidia-l4t-*|nvidia-driver-*|nvidia-dkms-*|nvidia-kernel-*|linux-modules-nvidia-*|libc6|dbus|linux-firmware*) reasons+=("$name") ;;
        esac
    done < "$tmp/plan"
    for kind in 核心 NVIDIA Docker 其他 移除; do
        log "$kind（$(wc -l < "$tmp/$kind") 個）"
        if [[ $kind != 其他 || $all = yes ]]; then cat "$tmp/$kind"; fi
    done
    log "hold 共 $(wc -l < "$tmp/holds") 個，更新時暫時解除，完成後加回"
    snap_pending=no
    if command -v snap >/dev/null; then
        log "snap 待更新"
        if snaps=$(LC_ALL=C snap refresh --list 2>&1); then
            echo "$snaps"
            if [[ -n $snaps && $snaps != *"up to date"* ]]; then snap_pending=yes; fi
        else
            echo "查不到"
        fi
    fi
    log "核心與 NVIDIA 檢查"
    gpu_preview "$target" "$rebuild"
    if [ -n "$pinned" ]; then echo "開機核心固定在 $pinned，更新後沒有 NG 再執行 sudo bash onboard/kernel-pin.sh remove，才會用新核心開機"; fi
    if [[ -n $target && $running != "$target" ]]; then reasons+=("核心 $running -> $target"); fi
    if [ -s "$root/run/reboot-required.pkgs" ]; then
        reasons+=("$(cat "$root/run/reboot-required.pkgs")")
    elif [ -e "$root/run/reboot-required" ]; then
        reasons+=("reboot-required")
    fi
    if (( ${#reasons[@]} )); then
        log "需要重開機"
        printf '  %s\n' "${reasons[@]}"
    else
        log "不用重開機"
    fi
    if [ -s "$tmp/Docker" ]; then echo "警告：Docker 會重啟，容器會中斷"; fi
}

restore_holds() {
    local -a keep
    dpkg-query -W -f='${db:Status-Abbrev} ${Package} ${Package}:${Architecture}\n' |
        awk 'NR==FNR {hold[$1]=1; next} /^.[^nc]/ {if ($3 in hold) print $3; else if ($2 in hold) print $2}' "$pending" - > "$tmp/keep" || return 1
    mapfile -t keep < "$tmp/keep" || return 1
    if (( ${#keep[@]} )); then apt-mark hold "${keep[@]}" || return 1; fi
    rm -f "$pending"
}

report() {
    local label=$1
    shift
    if "$@" >&"${output_fd:-1}"; then echo "OK $label"; else echo "NG $label"; rc=1; fi
}

audit() {
    local result
    result=$(dpkg --audit) || return 1
    [ -z "$result" ] || { echo "$result"; return 1; }
}

lock() {
    [ "$(id -u)" -eq 0 ] || die "要用 root 執行(sudo)"
    install -d -m 0755 "$state"
    exec 9>"$state/lock"
    flock -n 9 || die "已有更新正在執行"
}

apply() {
    local dir answer
    lock
    if [ -f "$pending" ]; then restore_holds || die "加回 hold 失敗，保留 $pending，不可重開機"; fi
    apt-get update -o APT::Update::Error-Mode=any
    preview > "$tmp/preview"
    cat "$tmp/preview"
    [ "$rc" = 0 ] || die "預覽未通過，停止更新，不可重開機"
    if [[ ! -s $tmp/plan && $snap_pending = no ]]; then log "沒有待更新的套件"; return; fi
    if [ "$yes" != yes ]; then
        read -rp '確定更新？[y/N] ' answer || answer=
        [[ $answer = [yY] ]] || { log "取消更新"; return; }
    fi
    dir=$state/$(date +%Y%m%d-%H%M%S)
    mkdir "$dir"
    cp "$tmp/versions" "$dir/before.versions"
    cp "$tmp/holds" "$tmp/preview" "$dir/"
    cp "$0" "$dir/host-update.sh"
    exec 9>&-
    log "更新紀錄 $dir/apt.log"
    log "SSH 中斷或 Ctrl-C 不會停止更新，重連後看 $dir/result"
    systemd-run --quiet --wait --collect --unit=onboard-host-update \
        -p StandardOutput=append:"$dir/apt.log" -p StandardError=append:"$dir/apt.log" \
        --setenv=DEBIAN_FRONTEND=noninteractive --setenv=NEEDRESTART_MODE=l \
        ${root:+--setenv=HU_ROOT="$root"} bash "$dir/host-update.sh" run "$dir" || rc=$?
    if [ -f "$dir/result" ]; then
        cat "$dir/result"
    else
        echo "更新未完成，不可重開機" >&2
        if (( rc == 0 )); then rc=1; fi
    fi
}

run() {
    local dir=$1 upgraded=no output_fd=2
    local -a holds
    lock
    mapfile -t holds < "$dir/holds"
    exec >"$dir/result.tmp"
    if (( ${#holds[@]} )); then
        ln "$dir/holds" "$pending"
        report "解除 hold" apt-mark unhold "${holds[@]}"
    fi
    if (( rc == 0 )); then
        if apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold -o "$phased" dist-upgrade >&2; then
            echo "OK APT 更新"
            upgraded=yes
        else
            echo "NG APT 更新失敗"
            rc=1
        fi
    fi
    if (( ${#holds[@]} )); then report "加回 hold" restore_holds; fi
    if [[ $upgraded = yes ]] && command -v snap >/dev/null; then report "snap 更新" snap refresh; fi
    report "dpkg --audit" audit
    inspect
    cp "$tmp/versions" "$dir/after.versions"
    if [ "$gpu" = yes ]; then report "核心 $latest NVIDIA 模組" driver_module; fi
    if (( rc )); then
        echo "不可重開機，先排除上面的問題"
    elif [ -n "$pinned" ]; then
        if [ "$gpu" = yes ] && ! module "$pinned" >/dev/null; then echo "警告：固定的核心 $pinned 缺 NVIDIA 模組"; fi
        echo "開機核心固定在 $pinned，先執行 sudo bash onboard/kernel-pin.sh remove，再重開機"
    elif [ -e "$root/run/reboot-required" ] || grep -Fxq '==> 需要重開機' "$dir/preview"; then
        echo "需要重開機，請手動重開"
    fi
    mv "$dir/result.tmp" "$dir/result"
}

check() {
    local failed version
    inspect
    report "dpkg --audit" audit
    report "沒有待重開機要求" test ! -e "$root/run/reboot-required"
    if [ -n "$boot" ]; then report "執行中核心 $running，開機核心 $boot" test "$running" = "$boot"; fi
    if [ "$gpu" = yes ]; then
        report nvidia-smi nvidia-smi
        version=$(module "$running") || version=
        report "NVIDIA 載入版本與模組一致" test "${version:-missing}" = "$(cat "$driver" 2>/dev/null || true)"
    fi
    if command -v docker >/dev/null; then report Docker systemctl is-active docker; fi
    if failed=$(systemctl --failed --no-legend --plain); then
        report "沒有失敗的服務 $failed" test -z "$failed"
    else
        echo "NG 無法查詢失敗的服務"; rc=1
    fi
    report "沒有 pending-holds" test ! -e "$pending"
}

csv() { sort -u | paste -sd, -; }
field() { printf 'HU:%s=%s\n' "$1" "$2"; }
optional() { if [ -r "$1" ]; then tr -d '\0' < "$1"; fi; }

collect() {
    local dmi=$root/sys/class/dmi/id model group members next="" reboot="" auto=on config holds arch
    inspect
    simulate
    arch=$(uname -m)
    model=$(optional "$dmi/product_name")
    [ -n "$model" ] || model=$(optional "$root/proc/device-tree/model")
    if [ "$gpu" = yes ]; then next=$(module "$boot") || next=missing; fi
    if group=$(getent group docker 2>/dev/null); then
        members=$(cut -d: -f4 <<< "$group" | tr , '\n' | csv)
        members=${members:-<空>}
    else
        members='<無>'
    fi
    if [ -e "$root/run/reboot-required" ]; then
        reboot=$(optional "$root/run/reboot-required.pkgs" | csv)
        reboot=${reboot:-reboot-required}
    fi
    config=$(apt-config dump APT::Periodic::Unattended-Upgrade)
    if [[ $config == *'APT::Periodic::Unattended-Upgrade "0";'* ]]; then auto=off; fi
    holds=$(apt-mark showhold | csv)
    field os "$(sed -n 's/^PRETTY_NAME="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' "$root/etc/os-release")"
    field arch "$arch"
    field model "$model"
    field bios "$(optional "$dmi/bios_version")"
    field kernel "$running"
    field kernel_next "$boot"
    field gpu_driver "$(optional "$driver")"
    field gpu_next "$next"
    field docker "$(awk '{sub(/:.*/, "", $1)} $1=="docker-ce" {print $2}' "$tmp/versions")"
    field containerd "$(awk '{sub(/:.*/, "", $1)} $1=="containerd.io" {print $2}' "$tmp/versions")"
    field toolkit "$(awk '{sub(/:.*/, "", $1)} $1=="nvidia-container-toolkit" {print $2}' "$tmp/versions")"
    field docker_group "$members"
    field holds "$holds"
    field pending "$(awk '$2!="移除" {n++} END {print n+0}' "$tmp/plan")"
    field reboot "$reboot"
    field autoupdate "$auto"
    sed 's/^/HU:pkg=/' "$tmp/versions"
    field end 1
}

compare() {
    awk -v hosts="$1" -v all="$all" '
    function cell(v) {
        gsub(/\|/, "\\&#124;", v)
        return v=="" ? "—" : v
    }
    BEGIN {
        n=split(hosts,h,",")
        m=split("os arch model bios kernel kernel_next gpu_driver gpu_next docker containerd toolkit docker_group holds pending reboot autoupdate",keys," ")
        printf "| 項目 |"
        for(i=1;i<=n;i++) printf " %s |",h[i]
        printf "\n| --- |"
        for(i=1;i<=n;i++) printf " --- |"
        print ""
    }
    FNR==1 {i=++file}
    /^HU:pkg=/ {p=substr($1,8); pkg[i,p]=$2; names[p]=1; next}
    /^HU:/ {pos=index($0,"="); v[i,substr($0,4,pos-4)]=substr($0,pos+1)}
    END {
        for(j=1;j<=m;j++) {
            k=keys[j]
            printf "| %s |",k
            for(i=1;i<=n;i++) {
                x=cell(v[i,k])
                if(!v[i,"end"]) x="收集失敗"
                else if(v[1,"end"] && v[i,k]!=v[1,k]) {
                    if(k!="pending" && k!="reboot")
                        diff=diff "- " h[i] "：" k " 是 " x "，基準是 " cell(v[1,k]) "\n"
                    x="**" x "**"
                }
                printf " %s |",x
            }
            print ""
        }
        for(i=1;i<=n;i++) {
            if(!v[i,"end"]) {failed=1; continue}
            if(v[i,"gpu_next"]=="missing") danger=danger " " h[i]
            if(v[i,"reboot"]) reboot=reboot " " h[i] "（" v[i,"reboot"] "）"
            if(i==1 || !v[1,"end"]) continue
            a=b=c=0
            detail=""
            for(p in names) {
                x=pkg[i,p]; y=pkg[1,p]
                if((":" x)==(":" y)) continue
                if(!x) b++; else if(!y) c++; else a++
                if(all=="yes") detail=detail "  - " p " 是 " cell(x) "，基準是 " cell(y) "\n"
            }
            if(a+b+c) diff=diff "- " h[i] "：版本不同 " a " 個、只在基準有 " b " 個、只在這台有 " c " 個\n" detail
        }
        print "\n### 差異\n"
        printf "%s", diff ? diff : (failed ? "資料不完整\n" : "無\n")
        if(reboot) print "\n待重開：" reboot
        if(danger) print "\n不可重開機：" danger
        print ""
        exit (failed ? 3 : (diff ? 2 : 0))
    }' "${@:2}"
}

align() {
    local config="" login="" group="" line n=0 entry host status
    local node='[A-Za-z0-9][A-Za-z0-9._-]*'
    local -a opts=() groups=() hosts files
    while (( $# )); do
        case $1 in
            --config) config=${2:?} ;;
            --login) login=${2:?}@ ;;
            --group) group=${2:?} ;;
            --ssh-opt) opts+=("${2:?}") ;;
            --all) all=yes; shift; continue ;;
            *) usage ;;
        esac
        shift 2
    done
    [ -f "$config" ] && [ -r "$config" ] || die "讀不到設定檔 $config"
    while IFS= read -r line || [ -n "$line" ]; do
        ((++n))
        [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
        [[ $line =~ ^GROUP_([A-Za-z0-9_-]+)=$node(,$node)+$ ]] || die "設定檔第 $n 行格式不對，每組至少兩台"
        if [[ -z $group || $group = "${BASH_REMATCH[1]}" ]]; then groups+=("${line#GROUP_}"); fi
    done < "$config"
    (( ${#groups[@]} )) || die "找不到群組 $group"
    {
        echo 'set -euo pipefail'
        declare -f init die inspect versions kernels module simulate collect optional field csv
        echo 'init; collect'
    } > "$tmp/payload"
    for entry in "${groups[@]}"; do
        echo "## ${entry%%=*}"
        echo
        IFS=, read -ra hosts <<< "${entry#*=}"
        files=()
        for host in "${hosts[@]}"; do
            files+=("$tmp/out.${#files[@]}")
            if ! ssh "${opts[@]}" -o BatchMode=yes -o ConnectTimeout=10 -- "$login$host" bash -s \
                < "$tmp/payload" > "${files[-1]}" || ! grep -qx HU:end=1 "${files[-1]}"; then
                echo "收集失敗" > "${files[-1]}"
            fi
        done
        status=0
        compare "${entry#*=}" "${files[@]}" || status=$?
        if (( status > rc )); then rc=$status; fi
    done
}

rc=0 all=no yes=no
init
case ${1:-} in
    preview) [[ $# = 1 || ( $# = 2 && $2 = --all ) ]] || usage
        if (( $# == 2 )); then all=yes; fi
        preview ;;
    apply) [[ $# = 1 || ( $# = 2 && $2 = --yes ) ]] || usage
        if (( $# == 2 )); then yes=yes; fi
        apply ;;
    run) [ $# = 2 ] || usage; run "$2" ;;
    check|collect) [ $# = 1 ] || usage; "$1" ;;
    align) shift; align "$@" ;;
    -h|--help|help) usage 0 ;;
    *) usage ;;
esac
exit "$rc"
