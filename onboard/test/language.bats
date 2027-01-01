#!/usr/bin/env bats

load helper

STATE=/var/lib/onboard/language

setup() {
    common_setup
    rm -rf "$STATE" /etc/default/locale /etc/locale.conf
    cp -a /etc/environment "$T/environment" 2>/dev/null || : > "$T/environment"
    : > /etc/environment
    echo "en_US.utf8" > "$T/locales"
    : > "$T/sessions"
    stub locale 'printf "C\nPOSIX\n"; cat "$T/locales"'
    stub locale-gen 'echo en_US.utf8 >> "$T/locales"'
    echo LANG=en_US.UTF-8 > "$T/manager"
    : > "$T/boot"
    stub systemctl 'case "$1" in
        show-environment) cat "$T/manager"; while IFS= read -r l; do grep -q "^${l%%=*}=" "$T/manager" || echo "$l"; done < "$T/boot" ;;
        unset-environment) shift; for n; do sed -i "/^$n=/d" "$T/manager"; done ;;
        set-environment) shift; for v; do sed -i "/^${v%%=*}=/d" "$T/manager"; echo "$v" >> "$T/manager"; done ;;
    esac'
    stub loginctl 'case "$1" in
        list-sessions) awk "{print \$1}" "$T/sessions" ;;
        show-session) awk -v id="$2" "\$1==id{print \"Name=\"\$2; print \"Class=\"\$3; print \"State=\"\$4}" "$T/sessions" ;;
    esac'
    mkdir -p /run/systemd/system
    useradd -m -s /bin/bash langa
    H=/home/langa
    setup_done
}

teardown() {
    setup_ok || return 0
    [ ! -f "$T/pid" ] || kill "$(cat "$T/pid")" 2>/dev/null || true
    rm -rf "$STATE" /etc/default/locale /etc/locale.conf /etc/systemd/system/lang-test.service /var/spool/cron/crontabs/langa /run/systemd/system
    cat "$T/environment" > /etc/environment
    userdel -rf langa 2>/dev/null || true
    rm -rf /home/langa
    common_teardown
}

l() { bash /repo/onboard/language.sh "$@"; }
linked() { printf '%s\n' "$1" > /etc/locale.conf; ln -s ../locale.conf /etc/default/locale; }
zh_dirs() {
    mkdir -p "$H/.config"
    printf '# keep\nXDG_DESKTOP_DIR="$HOME/桌面"\nXDG_TEMPLATES_DIR="$HOME/模本"\nXDG_DOCUMENTS_DIR="$HOME/文件"\n' > "$H/.config/user-dirs.dirs"
    printf zh_TW > "$H/.config/user-dirs.locale"
    mkdir "$H/桌面" "$H/模本" "$H/文件"
    chown -R langa:langa "$H"
}
untouched() { [ -d "$H/桌面" ] && [ -d "$H/文件" ] && [ ! -e "$H/Desktop" ] && grep -q '桌面' "$H/.config/user-dirs.dirs"; }

@test "language:中文改成英文，連結保留，remove 還原" {
    linked 'LANG=zh_TW.UTF-8'
    echo LANG=zh_TW.UTF-8 > "$T/manager"
    run l check
    [ "$status" -eq 1 ]
    run l here
    [ "$status" -eq 0 ]
    [ -L /etc/default/locale ]
    [ "$(cat /etc/locale.conf)" = LANG=en_US.UTF-8 ]
    [ "$(stat -c '%a %U' /etc/locale.conf)" = "644 root" ]
    [ "$(cat "$T/manager")" = LANG=en_US.UTF-8 ]
    run l check
    [ "$status" -eq 0 ]
    run l remove
    [ "$status" -eq 0 ]
    [ "$(cat /etc/locale.conf)" = LANG=zh_TW.UTF-8 ]
    [ -L /etc/default/locale ]
    [ "$(cat "$T/manager")" = LANG=zh_TW.UTF-8 ]
    [ ! -e "$STATE" ]
}

@test "language:清掉 LANGUAGE、LC_* 與重複的 LANG" {
    linked $'LANG=C.UTF-8\nLANG="en_US.UTF-8"\nLANGUAGE="en"\nLC_TIME="zh_TW.UTF-8"'
    run l check
    [ "$status" -eq 1 ]
    l here
    [ "$(cat /etc/locale.conf)" = LANG=en_US.UTF-8 ]
    l remove
    grep -qx 'LC_TIME="zh_TW.UTF-8"' /etc/locale.conf
}

@test "language:重跑不改檔案，也不蓋掉原本的備份" {
    linked 'LANG=zh_TW.UTF-8'
    l here
    before="$(stat -c '%i %Y' /etc/locale.conf)"
    l here
    [ "$(stat -c '%i %Y' /etc/locale.conf)" = "$before" ]
    l remove
    [ "$(cat /etc/locale.conf)" = LANG=zh_TW.UTF-8 ]
}

@test "language:只有 /etc/default/locale 的舊版系統" {
    printf 'LANG=zh_TW.UTF-8\n' > /etc/default/locale
    l here
    [ "$(cat /etc/default/locale)" = LANG=en_US.UTF-8 ]
    [ ! -e /etc/locale.conf ]
    l check
    l remove
    [ "$(cat /etc/default/locale)" = LANG=zh_TW.UTF-8 ]
}

@test "language:兩個設定檔都不存在時建立，remove 後刪除" {
    l here
    [ "$(cat /etc/default/locale)" = LANG=en_US.UTF-8 ]
    l remove
    [ ! -e /etc/default/locale ]
}

@test "language:缺英文語言檔時先產生，產生失敗就不改設定" {
    linked 'LANG=zh_TW.UTF-8'
    : > "$T/locales"
    run l check
    [ "$status" -eq 1 ]
    [[ "$output" == *"en_US.UTF-8"* ]]
    stub locale-gen 'exit 1'
    run l here
    [ "$status" -ne 0 ]
    [ "$(cat /etc/locale.conf)" = LANG=zh_TW.UTF-8 ]
    stub locale-gen 'echo en_US.utf8 >> "$T/locales"'
    l here
    calls | grep -qx 'locale-gen en_US.UTF-8'
    [ "$(cat /etc/locale.conf)" = LANG=en_US.UTF-8 ]
}

@test "language:/etc/environment 的語言設定停用，remove 改回" {
    linked 'LANG=en_US.UTF-8'
    printf 'PATH="/bin"\nLC_ALL="zh_TW.UTF-8"\nexport LANGUAGE=zh_TW\n' > /etc/environment
    cp /etc/environment "$T/before"
    run l check
    [ "$status" -eq 1 ]
    [[ "$output" == *"/etc/environment"* ]]
    l here
    [ "$(grep -v '^#' /etc/environment)" = 'PATH="/bin"' ]
    l remove
    cmp /etc/environment "$T/before"
}

@test "language:設定檔已是英文，但 systemd 還留著其他語言時也會改" {
    linked 'LANG=en_US.UTF-8'
    printf 'LANG=en_US.UTF-8\nLANGUAGE=zh_TW\nLC_TIME=zh_TW.UTF-8\n' > "$T/boot"
    run l check
    [ "$status" -eq 1 ]
    l here
    run systemctl show-environment
    ! grep -Eq '^(LANGUAGE|LC_TIME)=.' <<< "$output" || false
    grep -qx LANG=en_US.UTF-8 <<< "$output"
    l check
}

@test "language:空的中文系統目錄改成英文並更新 user-dirs，remove 改回" {
    linked 'LANG=zh_TW.UTF-8'; zh_dirs
    run l here
    [ "$status" -eq 0 ]
    for d in Desktop Templates Documents; do [ "$(stat -c %U "$H/$d")" = langa ]; done
    [ ! -e "$H/桌面" ]; [ ! -e "$H/模本" ]; [ ! -e "$H/文件" ]
    [ "$(cat "$H/.config/user-dirs.dirs")" = $'# keep\nXDG_DESKTOP_DIR="$HOME/Desktop"\nXDG_TEMPLATES_DIR="$HOME/Templates"\nXDG_DOCUMENTS_DIR="$HOME/Documents"' ]
    [ "$(stat -c %U "$H/.config/user-dirs.dirs")" = langa ]
    [ "$(cat "$H/.config/user-dirs.locale")" = zh_TW ]
    l check
    run l remove
    [ "$status" -eq 0 ]
    untouched
    [ ! -e "$STATE" ]
}

@test "language:有檔案的目錄改名後內容、擁有者、權限不變" {
    linked 'LANG=en_US.UTF-8'; zh_dirs
    mkdir "$H/文件/sub"; echo data > "$H/文件/sub/a b"; chown -R langa:langa "$H/文件"; chown root:root "$H/文件/sub/a b"; chmod 640 "$H/文件/sub/a b"; chmod 700 "$H/文件"
    before="$(cd "$H/文件" && find . -printf '%p %i %U:%G %m %T@\n' | sort)"
    l here
    [ "$(cd "$H/Documents" && find . -printf '%p %i %U:%G %m %T@\n' | sort)" = "$before" ]
    [ "$(cat "$H/Documents/sub/a b")" = data ]
}

@test "language:英文目錄已存在時整個使用者都不改，並列出原因" {
    linked 'LANG=zh_TW.UTF-8'; zh_dirs
    mkdir "$H/Documents"; echo en > "$H/Documents/same"; echo zh > "$H/文件/same"; echo z > "$H/文件/Zed"; chown -R langa:langa "$H"
    run l here
    [ "$status" -eq 0 ]
    [[ "$output" == *"langa"*"Documents 已存在"* ]]
    untouched
    [ "$(cat "$H/Documents/same" "$H/文件/same" "$H/文件/Zed")" = $'en\nzh\nz' ]
    [ "$(cat /etc/locale.conf)" = LANG=en_US.UTF-8 ]
    run l check
    [ "$status" -eq 0 ]
    [[ "${lines[-1]}" == *"1 位使用者"* ]]
}

@test "language:使用者自己取的中文資料夾和自訂位置不動" {
    linked 'LANG=en_US.UTF-8'
    mkdir -p "$H/.config" "$H/桌面" "$H/我的文件"
    printf 'XDG_DOCUMENTS_DIR="$HOME/我的文件"\nXDG_DESKTOP_DIR="$HOME/Desktop"\n' > "$H/.config/user-dirs.dirs"
    chown -R langa:langa "$H"
    l here
    [ -d "$H/桌面" ]; [ -d "$H/我的文件" ]; [ ! -e "$H/Documents" ]
}

@test "language:使用者登入中不改，只有背景管理程序或已結束的登入照改" {
    linked 'LANG=en_US.UTF-8'; zh_dirs
    printf '1 langa manager active\n2 langa user active\n' > "$T/sessions"
    run l here
    [[ "$output" == *"登入中"* ]]
    untouched
    printf '1 langa manager active\n2 langa user closing\n' > "$T/sessions"
    l here
    [ -d "$H/Desktop" ]
}

@test "language:讀不到登入狀態時不改目錄，包含只有其中一筆讀不到" {
    linked 'LANG=en_US.UTF-8'; zh_dirs
    stub loginctl 'exit 1'
    run l here
    [[ "$output" == *"登入狀態"* ]]
    untouched
    stub loginctl 'case "$1" in list-sessions) echo 5 ;; *) exit 1 ;; esac'
    run l here
    [[ "$output" == *"登入狀態"* ]]
    untouched
}

@test "language:有程式正在使用目錄時不改" {
    linked 'LANG=en_US.UTF-8'; zh_dirs
    (cd "$H/文件" && exec sleep 60 3>&- >/dev/null 2>&1) &
    echo $! > "$T/pid"
    sleep 0.5
    run l here
    [[ "$output" == *"使用中"* ]]
    untouched
}

@test "language:設定寫死舊路徑時不改：書籤、服務、容器" {
    linked 'LANG=en_US.UTF-8'; zh_dirs
    mkdir -p "$H/.config/gtk-3.0"
    echo "file://$H/%E6%96%87%E4%BB%B6" > "$H/.config/gtk-3.0/bookmarks"
    run l here
    [[ "$output" == *"bookmarks"* ]]
    untouched
    echo "file:///home/other/%E6%96%87%E4%BB%B6" > "$H/.config/gtk-3.0/bookmarks"
    printf '[Service]\nExecStart=%s/桌面/run\n' "$H" > /etc/systemd/system/lang-test.service
    run l here
    [[ "$output" == *"lang-test.service"* ]]
    untouched
    rm /etc/systemd/system/lang-test.service
    mkdir -p "$H/.local/share/docker/containers/x"
    echo "{\"Binds\":[\"$H/文件:/data\"]}" > "$H/.local/share/docker/containers/x/hostconfig.json"
    run l here
    [[ "$output" == *"hostconfig.json"* ]]
    untouched
    rm -r "$H/.local/share/docker"
    ln -s "$H/桌面/x.service" /etc/systemd/system/lang-test.service
    run l here
    [[ "$output" == *"lang-test.service"* ]]
    untouched
    rm /etc/systemd/system/lang-test.service
    mkdir -p "$H/.config/systemd/user" "$H/.local/bin"
    ln -s "$H/桌面/x.service" "$H/.config/systemd/user/x.service"
    run l here
    [[ "$output" == *"x.service"* ]]
    untouched
    rm "$H/.config/systemd/user/x.service"
    ln -s ../../桌面/x "$H/.local/bin/x"
    run l here
    [[ "$output" == *".local/bin/x"* ]]
    untouched
    rm "$H/.local/bin/x"
    printf 'services:\n  a:\n    volumes: ["%s/文件:/d"]\n' "$H" > "$H/compose.yaml"
    run l here
    [[ "$output" == *"compose.yaml"* ]]
    untouched
    rm "$H/compose.yaml"
    mkdir -p /var/spool/cron/crontabs
    echo '0 * * * * ~/桌面/run.sh' > /var/spool/cron/crontabs/langa
    run l here
    [[ "$output" == *"crontabs/langa"* ]]
    untouched
    rm /var/spool/cron/crontabs/langa
    l here
    [ -d "$H/Desktop" ]
}

@test "language:中文目錄或英文目錄是連結時不改" {
    linked 'LANG=en_US.UTF-8'; zh_dirs
    mkdir "$T/other"; ln -s "$T/other" "$H/Desktop"
    run l here
    [ "$status" -eq 0 ]
    [[ "$output" == *"Desktop 已存在,請先自行整理"* ]]
    [ -L "$H/Desktop" ]; [ -d "$H/桌面" ]; grep -q 桌面 "$H/.config/user-dirs.dirs"
    rm "$H/Desktop"; rmdir "$H/桌面"; ln -s "$T/other" "$H/桌面"
    run l here
    [[ "$output" == *"桌面 不是一般目錄"* ]]
    [ -L "$H/桌面" ]; [ ! -e "$H/Desktop" ]
}

@test "language:設定的中文目錄不存在時不改，也不動原有的英文目錄" {
    linked 'LANG=en_US.UTF-8'; zh_dirs; rmdir "$H/桌面"
    mkdir "$H/Desktop"; echo own > "$H/Desktop/own"; chown -R langa:langa "$H"
    run l here
    [ "$status" -eq 0 ]
    [[ "$output" == *"桌面 不是一般目錄或不存在"* ]]
    l remove
    [ "$(cat "$H/Desktop/own")" = own ]
    [ ! -e "$H/桌面" ]
}

@test "language:check 只算實際存在的中文目錄，不改使用者設定檔" {
    linked 'LANG=en_US.UTF-8'; zh_dirs
    cp "$H/.config/user-dirs.dirs" "$T/conf"
    rmdir "$H/桌面" "$H/模本"
    run l check
    [ "$status" -eq 0 ]
    [[ "${lines[-1]}" == *"還有 1 位使用者"* ]]
    rmdir "$H/文件"
    run l check
    [ "$status" -eq 0 ]
    [[ "${lines[-1]}" == *"沒有中文系統目錄" ]]
    cmp "$H/.config/user-dirs.dirs" "$T/conf"
}

@test "language:user-dirs.dirs 是連結或同一項有多行時不改" {
    linked 'LANG=en_US.UTF-8'; zh_dirs
    echo 'XDG_DESKTOP_DIR="$HOME/other"' >> "$H/.config/user-dirs.dirs"
    run l here
    [[ "$output" == *"不是單純的一行"* ]]
    untouched
    sed -i '$d' "$H/.config/user-dirs.dirs"
    mv "$H/.config/user-dirs.dirs" "$H/real"; ln -s ../real "$H/.config/user-dirs.dirs"
    run l here
    [[ "$output" == *"不是一般檔案"* ]]
    [ -L "$H/.config/user-dirs.dirs" ]; [ -d "$H/桌面" ]; grep -q 桌面 "$H/real"
}

@test "language:使用者的檔案內容不會進到 root 的還原紀錄" {
    linked 'LANG=en_US.UTF-8'; zh_dirs
    printf 'x\n/tmp\tDESKTOP\ta\tb\trename\tz' > "$H/.config/user-dirs.locale"
    l here
    [ "$(wc -l < "$STATE/dirs")" -eq 3 ]
    [ "$(cut -f1 "$STATE/dirs" | sort -u)" = "$H" ]
}

@test "language:還原紀錄的路徑、帳號或名稱不符時不執行" {
    linked 'LANG=en_US.UTF-8'; zh_dirs
    l here
    mkdir -p "$T/fake/.config" "$T/fake/Desktop"; cp "$H/.config/user-dirs.dirs" "$T/fake/.config/"
    good="$(cat "$STATE/dirs")"
    { printf '%s\t0\t%s\tDESKTOP\t桌面\tDesktop\n' "$T/fake" "$(stat -c %i:%W "$T/fake/Desktop")"
      awk -F'\t' -v OFS='\t' 'NR==1{$4="DESKTOP|e touch /tmp/lang-pwned|"; print}' <<< "$good"
      awk -F'\t' -v OFS='\t' 'NR==1{$2=$2+1; print}' <<< "$good"; } > "$STATE/dirs"
    run l remove
    [ "$status" -eq 1 ]
    [ -d "$T/fake/Desktop" ]; [ -d "$H/Desktop" ]; [ ! -e /tmp/lang-pwned ]
}

@test "language:改名後、更新設定前中斷，重跑會接完，remove 可以改回" {
    linked 'LANG=en_US.UTF-8'; zh_dirs
    mkdir -p "$STATE"
    printf '%s\t%s\t%s\tDESKTOP\t桌面\tDesktop\n' "$H" "$(id -u langa)" "$(stat -c %i:%W "$H/桌面")" > "$STATE/dirs"
    mv "$H/桌面" "$H/Desktop"
    run l here
    [ "$status" -eq 0 ]
    grep -qx 'XDG_DESKTOP_DIR="$HOME/Desktop"' "$H/.config/user-dirs.dirs"
    [ -d "$H/Documents" ]
    [ "$(wc -l < "$STATE/dirs")" -eq 3 ]
    l remove
    untouched
}

@test "language:remove 時目錄已換成別的，不動它並回報失敗" {
    linked 'LANG=zh_TW.UTF-8'; zh_dirs
    l here
    mv "$H/Desktop" "$H/moved"; mkdir "$H/Desktop"; echo new > "$H/Desktop/new"; chown -R langa:langa "$H"
    run l remove
    [ "$status" -eq 1 ]
    [ "$(cat "$H/Desktop/new")" = new ]; [ ! -e "$H/桌面" ]; [ -d "$H/文件" ]
    [ "$(wc -l < "$STATE/dirs")" -eq 1 ]
    [ "$(cat /etc/locale.conf)" = LANG=zh_TW.UTF-8 ]
}

@test "language:搬移失敗時回報失敗，檔案還在" {
    linked 'LANG=en_US.UTF-8'; zh_dirs
    echo keep > "$H/桌面/keep"; chmod 555 "$H"
    run l here
    chmod 755 "$H"
    [ "$status" -eq 1 ]
    [[ "$output" == *"沒有改完"* ]]
    [ "$(cat "$H/桌面/keep")" = keep ]
}

@test "language:不認得的子命令與參數失敗" {
    run l
    [ "$status" -ne 0 ]
    run l here --nope
    [ "$status" -ne 0 ]
}

@test "language:使用者的設定檔讀不到時只列出，不算失敗" {
    linked 'LANG=en_US.UTF-8'; zh_dirs
    chown root:root "$H/.config/user-dirs.dirs"; chmod 600 "$H/.config/user-dirs.dirs"
    run l here
    [ "$status" -eq 0 ]
    [[ "$output" == *"讀不到 $H/.config/user-dirs.dirs"* ]]
    untouched
    run l check
    [ "$status" -eq 0 ]
    [[ "${lines[-1]}" == *"有使用者的目錄沒有檢查" ]]
}

@test "language:同一個 inode 但建立時間不同，不當成原本的目錄" {
    linked 'LANG=en_US.UTF-8'; zh_dirs
    l here
    sed -i -E 's/:[0-9]+\t/:1\t/' "$STATE/dirs"
    run l remove
    [ "$status" -eq 1 ]
    [ -d "$H/Desktop" ]; [ ! -e "$H/桌面" ]
}

@test "language:systemd 查不到語言環境變數時列為問題" {
    linked 'LANG=en_US.UTF-8'
    l check
    stub systemctl 'exit 1'
    run l check
    [ "$status" -eq 1 ]
    [[ "$output" == *"systemd"* ]]
}

@test "language:還原 systemd 失敗時保留備份，之後可以重試" {
    linked 'LANG=zh_TW.UTF-8'
    l here
    cp "$T/bin/systemctl" "$T/systemctl.ok"
    stub systemctl 'exit 1'
    run l remove
    [ "$status" -eq 1 ]
    cp "$T/systemctl.ok" "$T/bin/systemctl"
    l remove
    [ "$(cat "$T/manager")" = LANG=zh_TW.UTF-8 ]
    [ "$(cat /etc/locale.conf)" = LANG=zh_TW.UTF-8 ]
    [ ! -e "$STATE" ]
}

@test "language:還原時寫入失敗，設定檔和備份都保留" {
    linked 'LANG=zh_TW.UTF-8'; zh_dirs
    l here
    mkdir "$T/full"; printf '#!/bin/bash\necho half\nexit 1\n' > "$T/full/cat"; chmod +x "$T/full/cat"
    cp "$STATE/dirs" "$T/dirs"; mkdir "$H/桌面"
    PATH="$T/full:$PATH" run l remove
    [ "$status" -eq 1 ]
    [ "$(cat /etc/locale.conf)" = LANG=en_US.UTF-8 ]
    [ "$(cat "$STATE/_etc_locale.conf")" = LANG=zh_TW.UTF-8 ]
    cmp "$STATE/dirs" "$T/dirs"
    [ -z "$(ls -A "$STATE" /etc | grep '^\.language')" ]
    rmdir "$H/桌面"
    l remove
    [ "$(cat /etc/locale.conf)" = LANG=zh_TW.UTF-8 ]
    untouched
}

@test "language:還原時只有查詢 systemd 失敗，也保留備份" {
    linked 'LANG=zh_TW.UTF-8'
    l here
    stub systemctl '[ "$1" != show-environment ]'
    run l remove
    [ "$status" -eq 1 ]
    [ -e "$STATE/_etc_locale.conf" ]
}

@test "language:檔案系統沒有建立時間時不自動還原" {
    linked 'LANG=en_US.UTF-8'; zh_dirs
    l here
    sed -i -E 's/:[0-9]+\t/:0\t/' "$STATE/dirs"
    run l remove
    [ "$status" -eq 1 ]
    [[ "$output" == *"手動改回"* ]]
    [ -d "$H/Desktop" ]
}

@test "language:家目錄的群組是別的群組時，設定檔仍是使用者自己的群組" {
    linked 'LANG=en_US.UTF-8'; zh_dirs
    chgrp daemon "$H"
    l here
    [ "$(stat -c %G "$H/.config/user-dirs.dirs")" = langa ]
}

@test "language:有程式的使用狀態讀不到時不改" {
    linked 'LANG=en_US.UTF-8'; zh_dirs
    mkdir "$T/deny"; printf '#!/bin/bash\nif [ "$1" = /proc ]; then echo "find: \x27/proc/9/$LANG_DENY\x27: Permission denied" >&2; echo /x; exit 1; fi\nexec /usr/bin/find "$@"\n' > "$T/deny/find"; chmod +x "$T/deny/find"
    for deny in fd fd/7; do
        LANG_DENY=$deny PATH="$T/deny:$PATH" run l here
        [[ "$output" == *"使用中"* ]]
        untouched
    done
    LANG_DENY=map_files PATH="$T/deny:$PATH" l here
    [ -d "$H/Desktop" ]
}

@test "language:另一個 here 或 remove 還在執行時停下，不改設定" {
    linked 'LANG=zh_TW.UTF-8'; zh_dirs
    exec 8>/run/onboard-language.lock; flock 8
    for c in here remove; do
        run l "$c" 8>&-
        [ "$status" -eq 1 ]
        [[ "$output" == *"正在修改"* ]]
    done
    untouched
    [ "$(cat /etc/locale.conf)" = LANG=zh_TW.UTF-8 ]
    exec 8>&-
    rm /run/onboard-language.lock
    l here
    [ -d "$H/Desktop" ]
    [ "$(stat -c '%a %U' /run/onboard-language.lock)" = "600 root" ]
}
