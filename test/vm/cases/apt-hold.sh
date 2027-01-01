D=/etc/apt/apt.conf.d
F=$D/99zz-lab-auto-upgrades
TIMER=apt-daily-upgrade.timer
apt_state() { find "$D" -printf '%p|%y|%m|%U:%G|%l\n' | sort; find "$D" -type f -exec sha256sum {} + | sort -k2; }
timer_state() { echo "$(systemctl is-enabled "$TIMER") $(systemctl is-active "$TIMER")"; }
periodic() { apt-config dump "APT::Periodic::$1"; }
snap_hold() { LC_ALL=C snap refresh --time --abs-time | awk '$1 == "hold:" {print $2}'; }
before() {
    timeout 300 snap wait system seed.loaded
    check "snap 準備完成" "$?" 0
    printf 'APT::Periodic::Unattended-Upgrade "1";\n' > "$F"
    chmod 640 "$F"
    chown root:adm "$F"
    apt_state > "$STATE/apt"
    check "套用前升級 timer" "$(timer_state)" "enabled active"
    snap_hold > "$STATE/snap"
    check "套用前 snap 不是無限期暫停" "$(grep -cx forever "$STATE/snap")" 0
    bash "$REPO/onboard/apt-hold.sh" here >/dev/null
    check "apt-hold here 結束碼" "$?" 0
}
after() {
    bash "$REPO/onboard/apt-hold.sh" check >/dev/null
    check "重開機後 apt-hold check 結束碼" "$?" 0
    check "重開機後 APT 不自動安裝" "$(periodic Unattended-Upgrade)" 'APT::Periodic::Unattended-Upgrade "0";'
    check "重開機後仍更新套件清單" "$(periodic Update-Package-Lists)" 'APT::Periodic::Update-Package-Lists "1";'
    check "重開機後升級 timer 停用" "$(timer_state)" "disabled inactive"
    check "重開機後 snap 無限期暫停" "$(snap_hold)" forever
    bash "$REPO/onboard/apt-hold.sh" remove >/dev/null
    check "remove 結束碼" "$?" 0
    check "remove 後 apt.conf.d 和原本相同" "$(diff "$STATE/apt" <(apt_state) 2>&1)" ""
    check "remove 後升級 timer 恢復" "$(timer_state)" "enabled active"
    check "remove 後 snap 暫停期限和原本相同" "$(snap_hold)" "$(cat "$STATE/snap")"
}
