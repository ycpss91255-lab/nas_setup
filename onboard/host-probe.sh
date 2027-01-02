set -eu
p() { printf '%s\t%s\n' "$1" "$2"; }
one() { "$@" 2>/dev/null || true; }
. /etc/os-release
p date "$(date +%F)"
p os "$PRETTY_NAME"
p arch "$(uname -m)"
if [ -r /proc/device-tree/model ]; then
    p model "$(tr -d '\0' < /proc/device-tree/model)"
else
    p model "$(cat /sys/class/dmi/id/sys_vendor /sys/class/dmi/id/product_name 2>/dev/null | paste -sd' ')"
fi
LC_ALL=C lscpu | sed -n 's/^Model name: *//p' | sort -u | while read -r v; do p cpu "$v"; done
p threads "$(nproc)"
awk '/^MemTotal:/ { printf "mem_gib\t%.0f\n", $2 / 1048576 }' /proc/meminfo
lsblk -bdno NAME,SIZE,ROTA,TRAN | awk '$1 !~ /^(loop|zram|ram|sr)|boot[0-9]$|rpmb$/ && $2 > 0 { printf "disk\t%s\t%s\t%s\t%s\n", $1, $2, $3, $4 }'
if ! gpu=$(timeout 20 nvidia-smi --query-gpu=name,memory.total --format=csv,noheader 2>/dev/null); then gpu=""; fi
if [ -n "$gpu" ]; then
    printf '%s\n' "$gpu" | while read -r v; do p nvidia "$v"; done
else
    one lspci | sed -n 's/^.* \(VGA compatible\|3D\|Display\) controller: //p' | while read -r v; do p gpu "$v"; done
fi
if [ -s /var/run/cdi/nvidia.yaml ] || [ -s /etc/cdi/nvidia.yaml ]; then p cdi yes; else p cdi no; fi
for f in /etc/sssd/sssd.conf /etc/sssd/conf.d/*.conf; do
    if [ -e "$f" ]; then cat "$f"; echo; fi
done | awk '
    /^[[:space:]]*simple_allow_groups[[:space:]]*=/ {
        sub(/^[^=]*=[[:space:]]*/, "")
        sub(/[[:space:]]+$/, "")
        gsub(/[[:space:]]*,[[:space:]]*/, ",")
        groups = $0
    }
    /^[[:space:]]*simple_deny_(users|groups)[[:space:]]*=[[:space:]]*[^[:space:]]/ { deny = 1 }
    END { if (length(groups) && !deny) printf "allow\t%s\n", groups }
'
p sudo "$(one sed -n 's/^%\([^[:space:]]*\)[[:space:]].*ALL.*/\1/p' /etc/sudoers.d/* | sort -u | paste -sd,)"
p user_mem "$(one systemctl show user.slice -p MemoryMax --value)"
p user_cpu "$(one systemctl show user.slice -p CPUQuotaPerSecUSec --value)"
p user_weight "$(one systemctl show user.slice -p CPUWeight --value)"
if systemctl is-active --quiet k3s; then p k3s server
elif systemctl is-active --quiet k3s-agent; then p k3s agent
else p k3s none; fi
ranges() { one nft list set inet lab_ports "$1" | grep -oE '[0-9]+-[0-9]+' || true; }
udp=$(ranges udp_ok)
range=$(ranges tcp_ok | while read -r v; do printf '%s\n' "$udp" | grep -qx -- "$v" && echo "$v" || true; done | paste -sd,)
if [ -n "$range" ]; then p ports "$range"
elif one nft list table inet lab_ports | grep -q .; then p ports lab_ports
elif one ufw status | grep -q '^Status: active'; then p ports ufw
else p ports open; fi
p udp_open "$(one nft list chain inet lab_ports pre | sed -n 's/^[[:space:]]*udp dport \([0-9][0-9]*-[0-9][0-9]*\) accept$/\1/p')"
p limit_auto "$(one systemctl is-enabled ci-user-limit.timer)"
p docker_system "$(one systemctl is-active docker)"
if [ -f /etc/profile.d/rootless-docker.sh ]; then p rootless yes; else p rootless no; fi
p auto_upgrade "$(one apt-config dump APT::Periodic::Unattended-Upgrade --format '%v')"
p docker_gc "$(one systemctl is-enabled lab-docker-gc.timer)"
p target "$(one systemctl get-default)"
if [ -f /etc/nas-folders.conf ]; then
    awk '$1 == "personal" || $1 == "shared" { printf "link\t%s\t%s\t%s\n", $1, $2, $3 }' /etc/nas-folders.conf
fi
if [ -f /etc/nas-folders-groups.conf ]; then
    awk '!/^#/ && NF >= 2 { folder = $1; sub(/^[^[:space:]]+[[:space:]]+/, ""); printf "linkgroup\t%s\t%s\n", folder, $0 }' /etc/nas-folders-groups.conf
fi
