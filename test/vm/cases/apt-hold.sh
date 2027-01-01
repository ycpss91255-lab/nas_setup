D=/etc/apt/apt.conf.d
F=$D/99zz-lab-auto-upgrades
apt_state() { find "$D" -printf '%p|%y|%m|%U:%G|%l\n' | sort; find "$D" -type f -exec sha256sum {} + | sort -k2; }
before() {
    printf 'APT::Periodic::Unattended-Upgrade "0";\n' > "$F"
    chmod 640 "$F"
    chown root:adm "$F"
    apt_state > "$STATE/apt"
    bash "$REPO/onboard/apt-hold.sh" here >/dev/null
    check "apt-hold here 結束碼" "$?" 0
}
after() {
    bash "$REPO/onboard/apt-hold.sh" check >/dev/null
    check "重開機後 apt-hold check 結束碼" "$?" 0
    check "真的 unattended-upgrade 讀到排除清單" "$(timeout 60 unattended-upgrade --dry-run --debug 2>&1 | grep -i blacklist | grep -c 'nvidia-' | sed 's/[1-9][0-9]*/1/')" 1
    bash "$REPO/onboard/apt-hold.sh" remove >/dev/null
    check "remove 結束碼" "$?" 0
    check "remove 後 apt.conf.d 和原本相同" "$(diff "$STATE/apt" <(apt_state) 2>&1)" ""
}
