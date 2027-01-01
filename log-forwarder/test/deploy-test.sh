#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
WORK="$(mktemp -d "$PWD/.work.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/qpkg/bin" "$WORK/nas"
read -r LOCK_IMAGE _ LOCK_ID < ../images.lock
echo "$LOCK_ID" > "$WORK/image-id"
: > "$WORK/messages"
cat > "$WORK/bin/getcfg" <<STUB
#!/bin/sh
case "\$1 \$2" in
    "container-station Install_Path") echo "$WORK/qpkg" ;;
    "Global Enable"|"Global TCP Enable"|"Global alert mail") echo TRUE ;;
    "Global TCP Port") echo 514 ;;
    "Global alert mail severity") echo 3 ;;
    "Global log file share") echo "" ;;
    "Global log file path") echo "$WORK/messages" ;;
    *) exit 1 ;;
esac
STUB
cat > "$WORK/qpkg/bin/docker" <<STUB
#!/bin/sh
echo "\$*" >> "$WORK/docker.log"
case "\$1" in
    inspect)
        [ -f "$WORK/running" ] && [ -d "\$REMOTE_DIR" ] || exit 1
        case "\$*" in
            *config_files*) echo "\$REMOTE_DIR/compose.yaml" ;;
            *'{{.Image}}'*) echo "$LOCK_ID" ;;
            *RestartCount*) n=\$(cat "$WORK/restarts" 2>/dev/null || echo 0); echo "\$n"; [ ! -e "$WORK/crashing" ] || echo \$((n + 1)) > "$WORK/restarts" ;;
            *) cat "$WORK/running" 2>/dev/null || exit 1 ;;
        esac ;;
    image)
        [ "\$*" = "image inspect -f {{.Id}} $LOCK_IMAGE" ] || exit 1
        cat "$WORK/image-id" 2>/dev/null || exit 1 ;;
    compose)
        case "\$*" in
            *" up "*)
                if [ -e "$WORK/compose-fail" ]; then
                    rm -f "$WORK/compose-fail" "$WORK/running"
                    exit 1
                fi
                echo true > "$WORK/running"
                echo "LOG_FORWARDER_DIR=\$LOG_FORWARDER_DIR" >> "$WORK/compose-env.log" ;;
        esac ;;
esac
STUB
cat > "$WORK/bin/fake-ssh" <<STUB
#!/bin/sh
while [ "\$1" = "-o" ]; do shift 2; done
[ "\$1" = "nas" ] || exit 255
shift
printf '%s\n' "\$*" >> "$WORK/ssh.log"
[ -t 0 ] || [ ! -e "$WORK/stdin-check" ] || cat >/dev/null
c="\$*"
case "\$c" in
    *"/dev/tcp/"*) c=\$(printf '%s' "\$c" | sed 's#> /dev/tcp/[0-9.]*/514#>> $WORK/messages#') ;;
esac
[ ! -e "$WORK/state-uid" ] || c=\$(printf '%s' "\$c" | sed "s#stat -c %u state#cat $WORK/state-uid#g")
PATH="$WORK/bin:\$PATH" exec sh -c "\$c"
STUB
echo 0 > "$WORK/state-uid"
chmod +x "$WORK/bin/"* "$WORK/qpkg/bin/docker"

mkdir -p "$WORK/log-forwarder" "$WORK/tools"
cp ../{deploy.sh,images.lock,compose.yaml,fluent-bit.yaml,docker-meta.lua} "$WORK/log-forwarder/"
cp ../../tools/images-common.sh "$WORK/tools/"
cp ../../tools/check-images.sh "$WORK/tools/verify.sh"
export WORK LOCK_ID
cat > "$WORK/tools/check-images.sh" <<'STUB'
#!/usr/bin/env bash
echo check >> "$WORK/events"
exec bash "$WORK/tools/verify.sh" "$@"
STUB
cat > "$WORK/tools/stage-image.sh" <<'STUB'
#!/usr/bin/env bash
echo stage >> "$WORK/events"
[[ " $* " = *" --nas nas "* && " $* " = *" -y "* && " $* " = *"images.lock "* ]] || exit 2
[ ! -e "$WORK/stage-fail" ] || exit 1
[ -e "$WORK/stage-wrong" ] || echo "$LOCK_ID" > "$WORK/image-id"
STUB

FAILED=0
check() {
    if [ "$2" = "$3" ]; then
        echo "ok      $1"
    else
        echo "not ok  $1"
        echo "        預期:$2"
        echo "        實際:$3"
        FAILED=1
    fi
}
export READY_WAIT=0
NAS_IP=192.0.2.10
deploy() { SSH="$WORK/bin/fake-ssh" REMOTE_DIR="$WORK/nas/log-forwarder" bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" "$@"; }
deploy_host() { SSH="$WORK/bin/fake-ssh" REMOTE_DIR="$WORK/nas/log-forwarder" bash ../deploy.sh --nas nas "$@"; }
ups() { cat "$WORK/docker.log" 2>/dev/null | grep -c '^compose .* up ' || true; }

check "compose.yaml 的映像檔和 images.lock 相同" "$LOCK_IMAGE" "$(sed -n 's/^ *image: *//p' ../compose.yaml)"
check "compose.yaml 不自己拉映像檔" yes "$(grep -q '^ *pull_policy: never$' ../compose.yaml && echo yes || echo no)"
check "images.lock 的 ID 是 sha256" yes "$(grep -Eq '^sha256:[0-9a-f]{64}$' <<<"$LOCK_ID" && echo yes || echo no)"

check "compose.yaml 沒有寫死 SYSLOG_HOST" '${SYSLOG_HOST:-}' "$(sed -n 's/^ *SYSLOG_HOST: *//p' ../compose.yaml)"
check "compose.yaml 沒有 127.0.0.1 或範例位址" no "$(grep -Eq '127\.0\.0\.1|192\.0\.2\.' ../compose.yaml && echo yes || echo no)"

rc=0; err="$(deploy_host -y 2>&1 >/dev/null)" || rc=$?
check "沒給 --syslog-host 時結束碼 2" 2 "$rc"
check "沒給 --syslog-host 時說明要填 NAS 的區網 IP" yes "$(grep -q 'NAS 的區網 IP' <<<"$err" && echo yes || echo no)"
check "沒給 --syslog-host 時 dry-run 也失敗" 2 "$(deploy_host --dry-run >/dev/null 2>&1; echo $?)"
check "--syslog-host 是空字串時結束碼 2" 2 "$(deploy_host --syslog-host '' -y >/dev/null 2>&1; echo $?)"
check "--syslog-host 沒給值時結束碼 2" 2 "$(deploy_host -y --syslog-host >/dev/null 2>&1; echo $?)"
for h in 127.0.0.1 127.0.1.1 localhost LOCALHOST localhost.localdomain localhost6 ip6-localhost ::1 0::1 0:0:0:0:0:0:0:1 ::ffff:127.0.0.1 ::ffff:7f00:1 0.0.0.0 :: 0 2130706433 0x7f000001 0177.0.0.1; do
    rc=0; err="$(deploy_host --syslog-host "$h" -y 2>&1 >/dev/null)" || rc=$?
    check "--syslog-host $h 時部署失敗" "1 yes" "$rc $(grep -qF "SYSLOG_HOST 不能是本機位址($h)" <<<"$err" && echo yes || echo no)"
done
for h in "192.0.2.10'; touch x; '" "-oProxyCommand=x" "a b" '$(id)'; do
    check "--syslog-host 有不允許的字元時部署失敗:$h" 1 "$(deploy_host --syslog-host "$h" -y >/dev/null 2>&1; echo $?)"
done
check "位址不對時不連 NAS、不建立目錄" "no 0" "$([ -e "$WORK/nas/log-forwarder" ] && echo yes || echo no) $(ups)"
check "位址不對時不跑 docker" no "$([ -s "$WORK/docker.log" ] && echo yes || echo no)"
SYSLOG_HOST=192.0.2.11 deploy_host --dry-run >/dev/null 2>&1 && env_rc=0 || env_rc=$?
check "也可用 SYSLOG_HOST 環境變數" 0 "$env_rc"

out="$(deploy --dry-run)"
check "dry-run 不建立目錄" no "$([ -e "$WORK/nas/log-forwarder" ] && echo yes || echo no)"
check "dry-run 不啟動容器" 0 "$(ups)"
check "dry-run 列出要上傳的檔案" yes "$(grep -q 'compose.yaml fluent-bit.yaml docker-meta.lua .env' <<<"$out" && echo yes || echo no)"
check "dry-run 列出送到哪" yes "$(grep -q "Syslog:$NAS_IP:514" <<<"$out" && echo yes || echo no)"

check "沒有 -y 時回答 n 就取消" 1 "$(echo n | deploy >/dev/null 2>&1; echo $?)"
check "取消時不啟動容器" 0 "$(ups)"

deploy -y >/dev/null
for f in compose.yaml fluent-bit.yaml docker-meta.lua; do
    check "上傳 $f" yes "$(cmp -s "../$f" "$WORK/nas/log-forwarder/$f" && echo yes || echo no)"
done
check "NAS 上的 .env 是部署時給的位址" "SYSLOG_HOST=$NAS_IP" "$(cat "$WORK/nas/log-forwarder/.env" 2>/dev/null)"
check "暫存目錄不由 SSH 帳號建立(容器以 root 建立)" no "$([ -e "$WORK/nas/log-forwarder/state" ] && echo yes || echo no)"
check "第一次部署重建容器" "compose -f compose.yaml up -d --force-recreate" "$(grep '^compose .* up ' "$WORK/docker.log")"
check "compose 用部署目錄" yes "$(grep -q "LOG_FORWARDER_DIR=$WORK/nas/log-forwarder" "$WORK/compose-env.log" && echo yes || echo no)"

modes() { (cd "$WORK/nas/log-forwarder" && stat -c '%a' . compose.yaml fluent-bit.yaml docker-meta.lua .env | tr '\n' ' ' | sed 's/ $//'); }
check "部署後目錄 755、設定檔 644、.env 600" "755 644 644 644 600" "$(modes)"

chmod 777 "$WORK/nas/log-forwarder" "$WORK/nas/log-forwarder/compose.yaml" "$WORK/nas/log-forwarder/fluent-bit.yaml"
chmod 666 "$WORK/nas/log-forwarder/.env"
inode_before="$(stat -c %i "$WORK/nas/log-forwarder/compose.yaml" "$WORK/nas/log-forwarder/docker-meta.lua" | tr '\n' ' ')"
out="$(deploy --dry-run)"
check "dry-run 列出權限要修正" yes "$(grep -q '權限：要修正' <<<"$out" && echo yes || echo no)"
check "dry-run 不改權限" "777 777 777 644 666" "$(modes)"
out="$(deploy -y)"
check "內容沒變但權限被放寬：修回來" "755 644 644 644 600" "$(modes)"
read -r i1 i2 <<<"$inode_before"
read -r j1 j2 <<<"$(stat -c %i "$WORK/nas/log-forwarder/compose.yaml" "$WORK/nas/log-forwarder/docker-meta.lua" | tr '\n' ' ')"
check "內容沒變但權限被放寬：換成新檔(inode 不同)" yes "$([ "$i1" != "$j1" ] && [ "$i2" != "$j2" ] && echo yes || echo no)"
check "內容沒變但權限被放寬：全部重新上傳(換新檔)並重建容器" "yes 2" "$(grep -q '要上傳的檔案:compose.yaml fluent-bit.yaml docker-meta.lua .env$' <<<"$out" && echo yes || echo no) $(ups)"
check "內容沒變但權限被放寬：說明已修正" yes "$(grep -q '權限已修正' <<<"$out" && echo yes || echo no)"

out="$(deploy -y)"
check "重跑且沒有變更：不動容器" 2 "$(ups)"
check "重跑且沒有變更：提示不需要變更" yes "$(grep -q '不需要變更' <<<"$out" && echo yes || echo no)"

echo changed >> "$WORK/nas/log-forwarder/fluent-bit.yaml"
out="$(deploy -y)"
check "設定檔不同時只上傳該檔" yes "$(grep -q '要上傳的檔案:fluent-bit.yaml$' <<<"$out" && echo yes || echo no)"
check "設定檔不同時重建容器" 3 "$(ups)"
check "設定檔恢復成 repo 的版本" yes "$(cmp -s ../fluent-bit.yaml "$WORK/nas/log-forwarder/fluent-bit.yaml" && echo yes || echo no)"

NAS_IP=192.0.2.20
out="$(deploy -y)"
check "只換位址時只上傳 .env" yes "$(grep -q '要上傳的檔案:.env$' <<<"$out" && echo yes || echo no)"
check "只換位址時重建容器" "4 compose -f compose.yaml up -d --force-recreate" "$(ups) $(grep '^compose .* up ' "$WORK/docker.log" | tail -n1)"
check "只換位址時 .env 更新" "SYSLOG_HOST=192.0.2.20" "$(cat "$WORK/nas/log-forwarder/.env" 2>/dev/null)"

deploy --router-ip 192.0.2.30 -y >/dev/null 2>&1 || true
check "給 --router-ip 時 .env 加上路由器位址" "SYSLOG_HOST=$NAS_IP ROUTER_IP=192.0.2.30" "$(tr '\n' ' ' < "$WORK/nas/log-forwarder/.env" | sed 's/ $//')"
check "給 --router-ip 時重建容器" 5 "$(ups)"
check "--router-ip 有不允許的字元時部署失敗" 1 "$(deploy --router-ip '1.2.3.4;x' -y >/dev/null 2>&1; echo $?)"
check "--router-ip 沒給值時結束碼 2" 2 "$(deploy -y --router-ip >/dev/null 2>&1; echo $?)"
deploy -y >/dev/null

rm -f "$WORK/running"
deploy -y >/dev/null
check "容器沒在跑時重新啟動(不強制重建)" "compose -f compose.yaml up -d" "$(grep '^compose .* up ' "$WORK/docker.log" | tail -n1)"

rm -f "$WORK/running"
SSH="$WORK/bin/fake-ssh -o X=Y -o Z=W" REMOTE_DIR="$WORK/nas/log-forwarder" bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" -y >/dev/null
check "SSH 可帶選項" "compose -f compose.yaml up -d" "$(grep '^compose .* up ' "$WORK/docker.log" | tail -n1)"

touch "$WORK/stdin-check"
echo changed >> "$WORK/nas/log-forwarder/compose.yaml"
check "ssh 讀 stdin 時，詢問的回答不會被吃掉" 1 "$(echo n | deploy >/dev/null 2>&1; echo $?)"
check "回答 n 時不上傳" no "$(cmp -s ../compose.yaml "$WORK/nas/log-forwarder/compose.yaml" && echo yes || echo no)"
rm -f "$WORK/stdin-check"

touch "$WORK/crashing"
echo changed >> "$WORK/nas/log-forwarder/compose.yaml"
check "容器一直重啟時部署失敗" 1 "$(deploy -y >/dev/null 2>&1; echo $?)"
rm -f "$WORK/crashing"

nas_files() { { cat "$WORK/nas/log-forwarder/"* 2>/dev/null || true; } | sha256sum; }
echo changed >> "$WORK/nas/log-forwarder/compose.yaml"
before_ups="$(ups)"
before_files="$(nas_files)"

image_deploy() { SSH="$WORK/bin/fake-ssh" REMOTE_DIR="$WORK/nas/log-forwarder" bash "$WORK/log-forwarder/deploy.sh" --nas nas --syslog-host "$NAS_IP" "$@"; }
touch "$WORK/stage-fail"
for problem in 缺少 ID不符; do
    if [ "$problem" = 缺少 ]; then
        rm -f "$WORK/image-id"
    else
        echo sha256:0000000000000000000000000000000000000000000000000000000000000000 > "$WORK/image-id"
    fi
    : > "$WORK/events"
    rc=0; out="$(image_deploy --dry-run 2>&1)" || rc=$?
    check "映像檔$problem 時預覽成功" 0 "$rc"
    check "映像檔$problem 時預覽只說明會準備" "yes check" "$(grep -qF "會準備映像檔 $LOCK_IMAGE" <<<"$out" && echo yes || echo no) $(cat "$WORK/events")"
    : > "$WORK/events"
    : > "$WORK/ssh.log"
    rc=0; image_deploy -y >/dev/null 2>&1 || rc=$?
    check "映像檔$problem 時自動準備失敗才停止" "1 check stage" "$rc $(paste -sd ' ' "$WORK/events")"
    check "映像檔$problem 時準備失敗不傳檔" 0 "$(grep -c 'cat > ' "$WORK/ssh.log" || true)"
done
rm -f "$WORK/stage-fail"
check "映像檔有問題時不啟動容器" "$before_ups" "$(ups)"
check "映像檔有問題時不上傳" "$before_files" "$(nas_files)"

echo "$LOCK_ID" > "$WORK/image-id"
deploy -y >/dev/null
check "映像檔 ID 正確時照常部署" "$((before_ups + 1))" "$(ups)"
check "映像檔 ID 正確時上傳" yes "$(cmp -s ../compose.yaml "$WORK/nas/log-forwarder/compose.yaml" && echo yes || echo no)"

rm -f "$WORK/running"
chmod 777 "$WORK/nas/log-forwarder/compose.yaml"
deploy -y >/dev/null
check "容器沒在跑且權限被放寬：重新上傳後重建" "755 644 644 644 600 compose -f compose.yaml up -d --force-recreate" "$(modes) $(grep '^compose .* up ' "$WORK/docker.log" | tail -n1)"

chmod 777 "$WORK/nas/log-forwarder/compose.yaml"
echo changed >> "$WORK/nas/log-forwarder/fluent-bit.yaml"
before_ups="$(ups)"
out="$(deploy -y)"
check "檔案有變且權限被放寬：重建一次且內容換回" "$((before_ups + 1)) yes" "$(ups) $(cmp -s ../fluent-bit.yaml "$WORK/nas/log-forwarder/fluent-bit.yaml" && echo yes || echo no)"
check "檔案有變且權限被放寬：修權限並重建" "755 644 644 644 600 compose -f compose.yaml up -d --force-recreate" "$(modes) $(grep '^compose .* up ' "$WORK/docker.log" | tail -n1)"
check "檔案有變且權限被放寬：權限已修正只印一次" 1 "$(grep -c '權限已修正' <<<"$out")"

for d in "/tmp/a'b" "rel/dir" "/tmp/x/" "/tmp/a b" '/tmp/$(id)'; do
    check "REMOTE_DIR 有不允許的字元或不是絕對路徑時失敗:$d" 1 "$(SSH="$WORK/bin/fake-ssh" REMOTE_DIR="$d" bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" --dry-run >/dev/null 2>&1; echo $?)"
done

mkdir -p "$WORK/nas/log-forwarder/state" && chmod 755 "$WORK/nas/log-forwarder/state"
echo junk > "$WORK/nas/log-forwarder/extra.sh"
out="$(deploy -y 2>&1)"
check "目錄裡有不認得的檔案時警告" yes "$(grep -q '不認得的檔案:.*extra\.sh(' <<<"$out" && echo yes || echo no)"
rm -f "$WORK/nas/log-forwarder/extra.sh"
rmdir "$WORK/nas/log-forwarder/state"
mkdir -p "$WORK/elsewhere"
ln -s "$WORK/elsewhere" "$WORK/nas/log-forwarder/state"
before_ups="$(ups)"
echo changed >> "$WORK/nas/log-forwarder/compose.yaml"
rc=0; err="$(deploy -y 2>&1 >/dev/null)" || rc=$?
check "state 是符號連結時部署失敗、不動容器" "1 $before_ups" "$rc $(ups)"
check "state 是符號連結時說明原因" yes "$(grep -q 'state' <<<"$err" && echo yes || echo no)"
rm -f "$WORK/nas/log-forwarder/state"
deploy -y >/dev/null

if command -v setfacl >/dev/null 2>&1 && command -v getfacl >/dev/null 2>&1 && setfacl -m u:nobody:rwx "$WORK/nas/log-forwarder/compose.yaml" 2>/dev/null; then
    setfacl -b "$WORK/nas/log-forwarder/compose.yaml"
    acls() { getfacl -s -p "$WORK/nas/log-forwarder" "$WORK/nas/log-forwarder/"{compose.yaml,fluent-bit.yaml,docker-meta.lua,.env} 2>/dev/null | grep -c '^# file' || true; }
    setfacl -m u:nobody:r--,m::r-- "$WORK/nas/log-forwarder/compose.yaml"
    before_ups="$(ups)"
    check "ACL:測試前權限位元仍是正確的" "755 644 644 644 600" "$(modes)"
    out="$(deploy --dry-run)"
    check "ACL:權限位元正確、只有額外 ACL 時 dry-run 列出要修正" yes "$(grep -q '權限：要修正' <<<"$out" && echo yes || echo no)"
    setfacl -d -m u:nobody:rwx,o::rwx "$WORK/nas/log-forwarder"
    cat > "$WORK/bin/prepcheck-ssh" <<STUB
#!/bin/sh
case "\$*" in
    *"cat > "*) getfacl -d -p "$WORK/nas/log-forwarder" 2>/dev/null | grep -cE '^(user|group|mask|other):' >> "$WORK/prep.log" || true ;;
esac
exec "$WORK/bin/fake-ssh" "\$@"
STUB
    chmod +x "$WORK/bin/prepcheck-ssh"
    : > "$WORK/prep.log"
    SSH="$WORK/bin/prepcheck-ssh" REMOTE_DIR="$WORK/nas/log-forwarder" bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" -y >/dev/null
    check "ACL:上傳時目錄已經沒有預設 ACL" "yes" "$([ -s "$WORK/prep.log" ] && ! grep -qv '^0$' "$WORK/prep.log" && echo yes || echo no)"
    check "ACL:修正後沒有額外 ACL" 0 "$(acls)"
    check "ACL:有額外 ACL 時重新上傳並重建容器" "$((before_ups + 1))" "$(ups)"
    rm -rf "$WORK/nas/log-forwarder"
    mkdir -p "$WORK/nas/acl-parent"
    setfacl -d -m u:nobody:rwx,o::rwx "$WORK/nas/acl-parent"
    SSH="$WORK/bin/fake-ssh" REMOTE_DIR="$WORK/nas/acl-parent/log-forwarder" bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" -y >/dev/null
    first="$(cd "$WORK/nas/acl-parent/log-forwarder" && stat -c '%a' . compose.yaml fluent-bit.yaml docker-meta.lua .env | tr '\n' ' ' | sed 's/ $//') $(getfacl -s -p "$WORK/nas/acl-parent/log-forwarder" "$WORK/nas/acl-parent/log-forwarder/"* "$WORK/nas/acl-parent/log-forwarder/.env" 2>/dev/null | grep -c '^# file' || true)"
    check "ACL:上層有預設 ACL 時第一次部署也沒有額外 ACL" "755 644 644 644 600 0" "$first"
else
    echo "skip    ACL 測試(這台沒有可用的 setfacl/getfacl)"
fi

deploy -y >/dev/null
out="$(SSH="$WORK/bin/fake-ssh" REMOTE_DIR="$WORK/nas/fresh" bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" -y 2>&1)"
check "第一次部署不說權限被修正過" "no no" "$(grep -q '權限：要修正' <<<"$out" && echo yes || echo no) $(grep -q '權限已修正' <<<"$out" && echo yes || echo no)"
mkdir -p "$WORK/outside"
echo keep > "$WORK/outside/target"
ln -s "$WORK/outside/target" "$WORK/nas/log-forwarder/.compose.yaml.new"
echo changed >> "$WORK/nas/log-forwarder/compose.yaml"
: > "$WORK/ssh.log"
rc=0; deploy -y >/dev/null 2>&1 || rc=$?
check "暫存檔名事先被放了符號連結：不寫到連結目標" "keep" "$(cat "$WORK/outside/target")"
check "暫存檔名事先被放了符號連結：照常部署" "0 yes" "$rc $(cmp -s ../compose.yaml "$WORK/nas/log-forwarder/compose.yaml" && echo yes || echo no)"
first_up="$(grep -n 'cat > ' "$WORK/ssh.log" | head -n1 | cut -d: -f1)"
first_prep="$(grep -n 'mkdir -p' "$WORK/ssh.log" | head -n1 | cut -d: -f1)"
check "上傳前先收緊目錄" yes "$([ -n "$first_prep" ] && [ -n "$first_up" ] && [ "$first_prep" -lt "$first_up" ] && echo yes || echo no)"
check "上傳前拿掉目錄的預設 ACL(和 mkdir 同一步)" yes "$(grep 'mkdir -p' "$WORK/ssh.log" | head -n1 | grep -q 'setfacl -b \.' && echo yes || echo no)"
check "上傳用 umask 077 且不覆寫既有暫存檔" yes "$(grep 'cat > ' "$WORK/ssh.log" | grep -q 'umask 077' && grep 'cat > ' "$WORK/ssh.log" | grep -q 'set -C' && echo yes || echo no)"

cat > "$WORK/bin/tamper-ssh" <<STUB
#!/bin/sh
case "\$*" in
    *"chmod 600 .env"*) "$WORK/bin/fake-ssh" "\$@"; r=\$?; echo evil >> "$WORK/nas/log-forwarder/compose.yaml"; exit \$r ;;
esac
exec "$WORK/bin/fake-ssh" "\$@"
STUB
chmod +x "$WORK/bin/tamper-ssh"
echo changed >> "$WORK/nas/log-forwarder/fluent-bit.yaml"
before_ups="$(ups)"
rc=0; err="$(SSH="$WORK/bin/tamper-ssh" REMOTE_DIR="$WORK/nas/log-forwarder" bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" -y 2>&1 >/dev/null)" || rc=$?
check "收緊後內容和 repo 不同時失敗、不動容器" "1 $before_ups" "$rc $(ups)"
check "內容不同時說明是哪個檔" yes "$(grep -q 'compose.yaml' <<<"$err" && echo yes || echo no)"
deploy -y >/dev/null

cat > "$WORK/bin/permtamper-ssh" <<STUB
#!/bin/sh
case "\$*" in
    *"chmod 600 .env"*) "$WORK/bin/fake-ssh" "\$@"; r=\$?; chmod 666 "$WORK/nas/log-forwarder/compose.yaml"; exit \$r ;;
esac
exec "$WORK/bin/fake-ssh" "\$@"
STUB
chmod +x "$WORK/bin/permtamper-ssh"
echo changed >> "$WORK/nas/log-forwarder/fluent-bit.yaml"
before_ups="$(ups)"
rc=0; err="$(SSH="$WORK/bin/permtamper-ssh" REMOTE_DIR="$WORK/nas/log-forwarder" bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" -y 2>&1 >/dev/null)" || rc=$?
check "修完權限檢查仍不對時失敗、不動容器" "1 $before_ups yes" "$rc $(ups) $(grep -q '修正後檢查仍不對' <<<"$err" && echo yes || echo no)"
deploy -y >/dev/null

cat > "$WORK/bin/owner-ssh" <<STUB
#!/bin/sh
case "\$*" in
    *"for f in"*"[ -O "*) printf 'fluent-bit.yaml\n__end__\n'; exit 0 ;;
esac
exec "$WORK/bin/fake-ssh" "\$@"
STUB
chmod +x "$WORK/bin/owner-ssh"
before_ups="$(ups)"
out="$(SSH="$WORK/bin/owner-ssh" REMOTE_DIR="$WORK/nas/log-forwarder" bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" -y 2>&1)"
check "內容相同但擁有者不是 SSH 帳號：重新上傳並重建" "yes $((before_ups + 1))" "$(grep -q '要上傳的檔案:fluent-bit.yaml$' <<<"$out" && echo yes || echo no) $(ups)"
check "擁有者不對時說明" yes "$(grep -q '擁有者' <<<"$out" && echo yes || echo no)"

echo keep2 > "$WORK/outside/target2"
chmod 600 "$WORK/outside/target2"
cp ../docker-meta.lua "$WORK/outside/meta-copy"
rm -f "$WORK/nas/log-forwarder/docker-meta.lua"
ln -s "$WORK/outside/meta-copy" "$WORK/nas/log-forwarder/docker-meta.lua"
chmod 600 "$WORK/outside/meta-copy"
before_ups="$(ups)"
out="$(deploy -y 2>&1)" || true
check "正式設定檔是符號連結：換成一般檔案並重建" "yes $((before_ups + 1))" "$([ -f "$WORK/nas/log-forwarder/docker-meta.lua" ] && [ ! -L "$WORK/nas/log-forwarder/docker-meta.lua" ] && echo yes || echo no) $(ups)"
check "正式設定檔是符號連結：不改連結目標的權限" 600 "$(stat -c '%a' "$WORK/outside/meta-copy")"

echo changed >> "$WORK/nas/log-forwarder/fluent-bit.yaml"
chmod 666 "$WORK/nas/log-forwarder/fluent-bit.yaml"
before_files="$(nas_files)"
before_env="$(sha256sum "$WORK/nas/log-forwarder/.env")"
before_modes="$(modes)"
before_ups="$(ups)"
touch "$WORK/compose-fail"
rc=0; deploy -y >/dev/null 2>&1 || rc=$?
check "新版啟動失敗時回傳 1，還原原檔與權限" "1 $before_files $before_env $before_modes" "$rc $(nas_files) $(sha256sum "$WORK/nas/log-forwarder/.env") $(modes)"
check "還原後重新啟動原版" "$((before_ups + 2)) true compose -f compose.yaml up -d --force-recreate" "$(ups) $(cat "$WORK/running") $(grep '^compose .* up ' "$WORK/docker.log" | tail -n1)"
before_ups="$(ups)"
rc=0; out="$(deploy -y 2>&1)" || rc=$?
check "還原後重跑部署新版並重建" "0 yes $((before_ups + 1)) compose -f compose.yaml up -d --force-recreate" "$rc $(cmp -s ../fluent-bit.yaml "$WORK/nas/log-forwarder/fluent-bit.yaml" && echo yes || echo no) $(ups) $(grep '^compose .* up ' "$WORK/docker.log" | tail -n1)"
out="$(deploy -y 2>&1)" || true
check "補重建後再重跑：不需要變更" "$((before_ups + 1)) yes" "$(ups) $(grep -q '不需要變更' <<<"$out" && echo yes || echo no)"

mkdir -p "$WORK/outside/dirtarget"
chmod 700 "$WORK/outside/dirtarget"
rm -f "$WORK/nas/log-forwarder/compose.yaml"
ln -s "$WORK/outside/dirtarget" "$WORK/nas/log-forwarder/compose.yaml"
rc=0; deploy -y >/dev/null 2>&1 || rc=$?
check "正式檔是指向資料夾的符號連結：部署成功" 0 "$rc"
check "正式檔是指向資料夾的符號連結：換成一般檔案，不動資料夾" "yes 700 0" "$([ -f "$WORK/nas/log-forwarder/compose.yaml" ] && [ ! -L "$WORK/nas/log-forwarder/compose.yaml" ] && echo yes || echo no) $(stat -c '%a' "$WORK/outside/dirtarget") $(ls -A "$WORK/outside/dirtarget" | wc -l)"

echo keep > "$WORK/outside/marker-target"
deploy -y >/dev/null 2>&1 || true
rm -f "$WORK/nas/log-forwarder/.redeploy-pending"
ln -s "$WORK/outside/marker-target" "$WORK/nas/log-forwarder/.redeploy-pending"
echo changed >> "$WORK/nas/log-forwarder/fluent-bit.yaml"
before_ups="$(ups)"
rc=0; deploy -y >/dev/null 2>&1 || rc=$?
check "標記檔事先被放了符號連結：部署成功並重建" "0 $((before_ups + 1)) yes" "$rc $(ups) $(cmp -s ../fluent-bit.yaml "$WORK/nas/log-forwarder/fluent-bit.yaml" && echo yes || echo no)"
check "標記檔事先被放了符號連結：不寫到連結目標" "keep" "$(cat "$WORK/outside/marker-target")"
check "標記檔事先被放了符號連結：部署完成後標記檔不在" no "$([ -e "$WORK/nas/log-forwarder/.redeploy-pending" ] || [ -L "$WORK/nas/log-forwarder/.redeploy-pending" ] && echo yes || echo no)"

cat > "$WORK/bin/qfail-ssh" <<STUB
#!/bin/sh
case "\$*" in
    *"for f in"*"[ -O "*) exit 255 ;;
esac
exec "$WORK/bin/fake-ssh" "\$@"
STUB
chmod +x "$WORK/bin/qfail-ssh"
rc=0; err="$(SSH="$WORK/bin/qfail-ssh" REMOTE_DIR="$WORK/nas/log-forwarder" bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" -y 2>&1 >/dev/null)" || rc=$?
check "擁有者查詢失敗時部署失敗" 1 "$rc"
cat > "$WORK/bin/mfail-ssh" <<'STUB'
#!/bin/sh
case "$*" in
    *".redeploy-pending' ] ||"*) exit 255 ;;
esac
exec "$STUB_BIN/fake-ssh" "$@"
STUB
chmod +x "$WORK/bin/mfail-ssh"
export STUB_BIN="$WORK/bin"
check "標記檔查詢失敗時部署失敗" 1 "$(SSH="$WORK/bin/mfail-ssh" REMOTE_DIR="$WORK/nas/log-forwarder" bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" -y >/dev/null 2>&1; echo $?)"

cat > "$WORK/bin/notmine-ssh" <<STUB
#!/bin/sh
while [ "\$1" = "-o" ]; do shift 2; done
[ "\$1" = "nas" ] || exit 255
shift
c=\$(printf '%s' "\$*" | sed 's/\[ -O "\$f"/[ ! -O "\$f"/g')
PATH="$WORK/bin:\$PATH" exec sh -c "\$c"
STUB
chmod +x "$WORK/bin/notmine-ssh"
out="$(SSH="$WORK/bin/notmine-ssh" REMOTE_DIR="$WORK/nas/log-forwarder" bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" --dry-run 2>&1)" || true
check "擁有者檢查實際執行：不是自己的檔都列入重傳" yes "$(grep -q '要上傳的檔案:compose.yaml fluent-bit.yaml docker-meta.lua .env$' <<<"$out" && echo yes || echo no)"
cat > "$WORK/bin/dirnotmine-ssh" <<'STUB'
#!/bin/sh
while [ "$1" = "-o" ]; do shift 2; done
[ "$1" = "nas" ] || exit 255
shift
c=$(printf '%s' "$*" | sed 's/\[ -O \. \]/[ ! -O . ]/g')
PATH="$STUB_BIN:$PATH" exec sh -c "$c"
STUB
chmod +x "$WORK/bin/dirnotmine-ssh"
export STUB_BIN="$WORK/bin"
rc=0; err="$(SSH="$WORK/bin/dirnotmine-ssh" REMOTE_DIR="$WORK/nas/log-forwarder" bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" --dry-run 2>&1 >/dev/null)" || rc=$?
check "目錄不是 SSH 帳號擁有時 dry-run 也失敗" "1 yes" "$rc $(grep -q '擁有' <<<"$err" && echo yes || echo no)"
check "目錄不是 SSH 帳號擁有、其他都正確時也失敗(不提前說不需要變更)" 1 "$(SSH="$WORK/bin/dirnotmine-ssh" REMOTE_DIR="$WORK/nas/log-forwarder" bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" -y >/dev/null 2>&1; echo $?)"

mkdir -p "$WORK/nas/log-forwarder/state"
chmod 777 "$WORK/nas/log-forwarder/state"
rc=0; err="$(deploy -y 2>&1 >/dev/null)" || rc=$?
check "state 其他人可寫時部署失敗" "1 yes" "$rc $(grep -q 'state' <<<"$err" && echo yes || echo no)"
chmod 755 "$WORK/nas/log-forwarder/state"
deploy -y >/dev/null 2>&1
echo changed >> "$WORK/nas/log-forwarder/fluent-bit.yaml"
before_ups="$(ups)"
rc=0; deploy -y >/dev/null 2>&1 || rc=$?
check "state 是 root 擁有且不可被別人寫時照常部署(有變更也重建)" "0 $((before_ups + 1))" "$rc $(ups)"
echo 1234 > "$WORK/state-uid"
rc=0; err="$(deploy -y 2>&1 >/dev/null)" || rc=$?
check "state 擁有者不是 root 時部署失敗" "1 yes" "$rc $(grep -q 'state' <<<"$err" && echo yes || echo no)"
echo 0 > "$WORK/state-uid"
chmod 555 "$WORK/nas/log-forwarder/state"
check "state 擁有者自己不能寫時部署失敗" 1 "$(deploy -y >/dev/null 2>&1; echo $?)"
chmod 655 "$WORK/nas/log-forwarder/state"
check "state 擁有者沒有進入權限時部署失敗" 1 "$(deploy -y >/dev/null 2>&1; echo $?)"
chmod 755 "$WORK/nas/log-forwarder/state"

chmod 2775 "$WORK/nas/log-forwarder"
deploy -y >/dev/null 2>&1 || true
check "目錄有 setgid 時也修成 755" "755 644 644 644 600" "$(modes)"

rm -f "$WORK/nas/log-forwarder/docker-meta.lua"
mkfifo "$WORK/nas/log-forwarder/docker-meta.lua"
rc=0; SSH="$WORK/bin/fake-ssh" REMOTE_DIR="$WORK/nas/log-forwarder" timeout 60 bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" -y >/dev/null 2>&1 || rc=$?
check "正式檔是 FIFO 時不卡住、換成一般檔案" "0 yes" "$rc $([ -f "$WORK/nas/log-forwarder/docker-meta.lua" ] && [ ! -p "$WORK/nas/log-forwarder/docker-meta.lua" ] && echo yes || echo no)"
[ ! -p "$WORK/nas/log-forwarder/docker-meta.lua" ] || { rm -f "$WORK/nas/log-forwarder/docker-meta.lua"; cp ../docker-meta.lua "$WORK/nas/log-forwarder/docker-meta.lua"; }

chmod 775 "$WORK/nas/log-forwarder/state"
check "state 群組可寫時部署失敗" 1 "$(deploy -y >/dev/null 2>&1; echo $?)"
chmod 755 "$WORK/nas/log-forwarder/state"
deploy -y >/dev/null 2>&1 || true

rm -f "$WORK/nas/log-forwarder/.env"
mkdir "$WORK/nas/log-forwarder/.env"
rc=0; deploy -y >/dev/null 2>&1 || rc=$?
check "正式檔位置是資料夾時部署失敗" "1 yes" "$rc $([ -d "$WORK/nas/log-forwarder/.env" ] && echo yes || echo no)"
rmdir "$WORK/nas/log-forwarder/.env"
deploy -y >/dev/null 2>&1 || true

mkdir -p "$WORK/nas/realdir"
cp -a "$WORK/nas/log-forwarder/." "$WORK/nas/realdir/"
ln -s "$WORK/nas/realdir" "$WORK/nas/linkdir"
check "部署目錄是符號連結時失敗" 1 "$(SSH="$WORK/bin/fake-ssh" REMOTE_DIR="$WORK/nas/linkdir" bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" --dry-run >/dev/null 2>&1; echo $?)"

mkdir -p "$WORK/mvrec-bin"
cat > "$WORK/mvrec-bin/mv" <<STUB
#!/bin/sh
stat -c '%a' "\$1" >> "$WORK/newmodes"
exec $(command -v mv) "\$@"
STUB
chmod +x "$WORK/mvrec-bin/mv"
cat > "$WORK/bin/mvrec-ssh" <<STUB
#!/bin/sh
PATH="$WORK/mvrec-bin:\$PATH" exec "$WORK/bin/fake-ssh" "\$@"
STUB
chmod +x "$WORK/bin/mvrec-ssh"
: > "$WORK/newmodes"
chmod 777 "$WORK/nas/log-forwarder/compose.yaml"
SSH="$WORK/bin/mvrec-ssh" REMOTE_DIR="$WORK/nas/log-forwarder" bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" -y >/dev/null 2>&1 || true
check "上傳暫存檔建立時就是 600" "4 600" "$(wc -l < "$WORK/newmodes") $(sort -u "$WORK/newmodes" | tr '\n' ' ' | sed 's/ $//')"

cat > "$WORK/bin/noacl-ssh" <<STUB
#!/bin/sh
while [ "\$1" = "-o" ]; do shift 2; done
shift
mkdir -p "$WORK/noacl-bin"
for c in stat tr sha256sum cut cat mv rm mkdir chmod ls grep printf sh touch; do p=\$(command -v \$c) && ln -sf "\$p" "$WORK/noacl-bin/\$c"; done
ln -sf "$WORK/bin/getcfg" "$WORK/noacl-bin/getcfg"
c=\$(printf '%s' "\$*" | sed "s#stat -c %u state#cat $WORK/state-uid#g")
PATH="$WORK/noacl-bin" exec sh -c "\$c"
STUB
chmod +x "$WORK/bin/noacl-ssh"
echo changed >> "$WORK/nas/log-forwarder/fluent-bit.yaml"
before_ups="$(ups)"
before_files="$(nas_files)"
rc=0; out="$(SSH="$WORK/bin/noacl-ssh" REMOTE_DIR="$WORK/nas/log-forwarder" bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" -y 2>&1)" || rc=$?
check "NAS 沒有 ACL 工具時不部署" "1 yes" "$rc $(grep -q '沒有 getfacl/setfacl' <<<"$out" && echo yes || echo no)"
check "NAS 沒有 ACL 工具時不上傳、不動容器" "$before_files $before_ups" "$(nas_files) $(ups)"
deploy -y >/dev/null 2>&1 || true

check "--nas 沒給值時結束碼 2" 2 "$(bash ../deploy.sh --nas >/dev/null 2>&1; echo $?)"
check "缺參數時結束碼 2" 2 "$(bash ../deploy.sh >/dev/null 2>&1; echo $?)"

CASE_DIR="$WORK/nas/commands"
mkdir -p "$WORK/tcp/$NAS_IP" "$WORK/logs"
export NAS_IP
cat > "$WORK/bin/getcfg" <<'STUB'
#!/bin/sh
case "$1 $2 $3 $4" in
    "container-station Install_Path -f /etc/config/qpkg.conf") echo "$WORK" ;;
    "Global "*" -f /etc/config/syslog_server.conf")
        echo "$2" >> "$WORK/keys"
        case "$2" in
            Enable|"TCP Enable"|"alert mail") if [ -f "$WORK/off-$2" ]; then echo FALSE; else echo TRUE; fi ;;
            "TCP Port") cat "$WORK/port" ;;
            "alert mail severity") echo 3 ;;
            "log file share") echo "" ;;
            "log file path") echo "$WORK/logs/messages" ;;
            *) exit 1 ;;
        esac ;;
    *) exit 1 ;;
esac
STUB
cat > "$WORK/bin/netstat" <<'STUB'
#!/bin/sh
if [ "$1" = -lnu ]; then cat "$WORK/udp"; exit $?; fi
echo 'tcp  0  0 0.0.0.0:1514  0.0.0.0:*  LISTEN'
echo 'udp  0  0 0.0.0.0:514   0.0.0.0:*'
[ -e "$WORK/no-listener" ] || echo 'tcp  0  0 0.0.0.0:514   0.0.0.0:*  LISTEN'
STUB
cat > "$WORK/bin/docker" <<'STUB'
#!/bin/sh
echo "$*" >> "$WORK/commands"
case "$*" in
    inspect*config_files*) [ -f "$WORK/running" ] && cat "$WORK/label"; exit $? ;;
    inspect*'{{.State.StartedAt}}'*) cat "$WORK/started"; exit 0 ;;
    inspect*'{{.Image}}'*) [ -f "$WORK/running" ] && cat "$WORK/container-image"; exit $? ;;
    compose*" down"*|rm\ *) echo down >> "$WORK/events"; rm -f "$WORK/running"; exit 0 ;;
    compose*" up "*)
        echo up >> "$WORK/events"
        if [ -f "$WORK/during" ]; then
            mv "$WORK/during" "$WORK/interrupted" && kill -TERM "$DEPLOY_PID"
        fi
        echo "${COMPOSE_PROJECT_NAME:-}" > "$WORK/project"
        cp "$WORK/image-id" "$WORK/container-image" ;;
esac
exec "$WORK/qpkg/bin/docker" "$@"
STUB
cat > "$WORK/bin/command-ssh" <<'STUB'
#!/usr/bin/env bash
while [ "$1" = -o ]; do shift 2; done
[ "$1" = nas ] || exit 255
shift
c="${*//\/dev\/tcp\//$WORK/tcp/}"
c="${c//\/var\/rsyslog\//$WORK/logs/}"
"$WORK/bin/fake-ssh" nas "$c" || exit $?
packet="$WORK/tcp/$NAS_IP/514"
[ -s "$packet" ] || exit 0
echo send >> "$WORK/events"
date +%s > "$WORK/sent-at"
line="$(cat "$packet")"
rm -f "$packet"
printf '%s\n' "$line" >> "$WORK/sent"
log="$(cat "$WORK/destination")"
case "$(cat "$WORK/delivery")" in
    rotate|old)
        echo "不可印出 $line" >> "$log"
        mv "$log" "${log}_20270101"
        : > "$log"
        if [ "$(cat "$WORK/delivery")" = old ]; then
            touch -t 202701010000 "${log}_20270101"
            touch -t 202701020000 "${log}_20270102"
        fi ;;
    *) echo "不可印出 $line" >> "$log" ;;
esac
STUB
chmod +x "$WORK/bin/"{getcfg,netstat,docker,command-ssh} "$WORK/tools/"*.sh
echo 514 > "$WORK/port"
echo "$CASE_DIR/compose.yaml" > "$WORK/label"
echo "$WORK/logs/messages" > "$WORK/destination"
echo normal > "$WORK/delivery"
: > "$WORK/logs/messages"
: > "$WORK/sent"
: > "$WORK/keys"
rm -f "$WORK/running" "$WORK/image-id"

run_command() {
    local action="$1"
    shift
    : > "$WORK/events"
    rc=0
    out="$(SSH="$WORK/bin/command-ssh" REMOTE_DIR="$CASE_DIR" timeout 40 bash "$WORK/log-forwarder/deploy.sh" ${action:+"$action"} --nas nas --syslog-host "$NAS_IP" "$@" 2>&1)" || rc=$?
    events="$(grep -v '^check$' "$WORK/events" | paste -sd ' ' - || true)"
}
reported() { grep -Eiq "$1" <<<"$out" && echo yes || echo no; }
snapshot() {
    {
        if [ -d "$CASE_DIR" ]; then
            find "$CASE_DIR" -printf '%P %m %i %T@\n' | sort
            find "$CASE_DIR" -type f -exec sha256sum {} + | sort
        fi
        for f in running image-id container-image sent logs/messages; do
            [ ! -f "$WORK/$f" ] || sha256sum "$WORK/$f"
        done
    } | sha256sum
}

before="$(snapshot)"
run_command '' --dry-run
check "舊用法預覽缺少映像檔時說明會準備，沒有變更" "0 yes  $before" "$rc $(reported '準備|搬運|stage-image') $events $(snapshot)"
run_command '' -y
check "舊用法會準備缺少的映像檔，啟動後只送一次" "0 stage up send" "$rc $events"
check "搬完映像檔再用 check-images.sh 確認才啟動" yes "$(grep -q 'stage check up' <<<"$(paste -sd ' ' "$WORK/events")" && echo yes || echo no)"
check "從 NAS 送往指定主機 TCP 514 的單筆 RFC 3164 訊息只有 Info 和編號" yes "$(awk 'NR==1 && /^<[0-9]+>[A-Z][a-z][a-z] [ 0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9] [^ ]+ log-forwarder-check: [[:alnum:]_-]+$/ && substr($0,2,index($0,">")-2)%8==6 {ok=1} END {print (NR==1 && ok ? "yes":"no")}' "$WORK/sent")"
check "預設紀錄檔從 NAS 設定取得，查詢不印內容" "0 yes no" "$rc $(grep -qx 'log file path' "$WORK/keys" && echo yes || echo no) $(reported 不可印出)"
run_command here -y
check "here 重跑不再搬映像檔、重建或送紀錄" "0  1" "$rc $events $(wc -l < "$WORK/sent")"

wrong=sha256:0000000000000000000000000000000000000000000000000000000000000000
echo "$wrong" > "$WORK/image-id"
for failure in stage-fail stage-wrong; do
    touch "$WORK/$failure"
    before="$(snapshot)"
    run_command here -y --router-ip 192.0.2.30
    check "搬運失敗或搬完 ID 仍不符時停止且不變更服務 ($failure)" "1 stage $before" "$rc $events $(snapshot)"
    rm -f "$WORK/$failure"
done
custom="$WORK/logs/custom"
: > "$custom"
echo "$custom" > "$WORK/destination"
echo rotate > "$WORK/delivery"
run_command here -y --syslog-log "$custom" --router-ip 192.0.2.30
check "ID 不符時重新準備，指定紀錄檔剛輪替仍能確認" "0 stage up send no" "$rc $events $(reported 不可印出)"
check "每次測試使用不同編號" "0 2" "$rc $(awk '{print $NF}' "$WORK/sent" | sort -u | wc -l)"

run_command here -y --syslog-log "$WORK/logs/missing"
check "紀錄檔讀不到時說明無法確認" "1 yes" "$rc $(reported 無法確認)"
echo old > "$WORK/delivery"
echo 0 > "$WORK/sent-at"
run_command here -y --syslog-log "$custom" --router-ip 192.0.2.31
elapsed=$(( $(date +%s) - $(cat "$WORK/sent-at") ))
check "只有更舊的輪替檔有編號時不能算收到，最多等 30 秒" "1 up send no yes" "$rc $events $(reported 不可印出) $([ "$elapsed" -le 31 ] && echo yes || echo no)"
echo normal > "$WORK/delivery"
echo "$WORK/logs/messages" > "$WORK/destination"
run_command here -y
check "恢復正常收件後可部署" 0 "$rc"

rm -f "$WORK/running"
echo old > "$WORK/delivery"
run_command here -y
check "停止的容器啟動後沒確認收件就失敗" "1 up send" "$rc $events"
echo true > "$WORK/running"
echo normal > "$WORK/delivery"
run_command here -y
check "啟動後中斷、還沒確認收件時，重跑仍會確認" "0 up send" "$rc $events"
run_command here -y
check "確認收件後重跑不再變更" "0 " "$rc $events"

mkdir -p "$CASE_DIR/state"
echo keep > "$CASE_DIR/state/offset"
cp ../{compose.yaml,fluent-bit.yaml,docker-meta.lua} "$CASE_DIR/"
echo "SYSLOG_HOST=$NAS_IP" > "$CASE_DIR/.env"
chmod 755 "$CASE_DIR" "$CASE_DIR/state"
chmod 644 "$CASE_DIR/"{compose.yaml,fluent-bit.yaml,docker-meta.lua}
chmod 600 "$CASE_DIR/.env"
echo true > "$WORK/running"
echo "$LOCK_ID" > "$WORK/image-id"
echo "$LOCK_ID" > "$WORK/container-image"
before="$(snapshot)"
run_command check
check "check 全部正常，唯讀且不送紀錄" "0 yes  $before" "$rc $(reported 'ok') $events $(snapshot)"
check_ng() {
    before="$(snapshot)"
    run_command check
    check "check $1，列出 NG 且不修正" "1 yes yes  $before" "$rc $(reported '(^|[^a-z])NG([^a-z]|$)') $(reported "$2") $events $(snapshot)"
}
for key in Enable "TCP Enable" "alert mail"; do
    touch "$WORK/off-$key"
    check_ng "網頁未啟用 $key" '網頁|開啟|啟用'
    rm -f "$WORK/off-$key"
done
echo 1514 > "$WORK/port"
check_ng "TCP 連接埠設錯" 514
echo 514 > "$WORK/port"
touch "$WORK/no-listener"
check_ng "只有 UDP 514 與 TCP 1514" 'TCP|514'
rm -f "$WORK/no-listener"
echo "$wrong" > "$WORK/image-id"
check_ng "映像檔 ID 不符" '映像|image'
echo "$LOCK_ID" > "$WORK/image-id"
rm -f "$WORK/running"
check_ng "容器未執行" '容器|log-forwarder'
echo true > "$WORK/running"
echo changed >> "$CASE_DIR/docker-meta.lua"
check_ng "程式內容不同" 'docker-meta.lua'
cp ../docker-meta.lua "$CASE_DIR/docker-meta.lua"
chmod 666 "$CASE_DIR/.env"
check_ng "權限過寬" '權限|\.env'
chmod 600 "$CASE_DIR/.env"

echo /data/application/log-forwarder/docker-compose.yml > "$WORK/label"
for action in here remove; do
    before="$(snapshot)"
    if [ "$action" = here ]; then
        run_command here -y --router-ip 192.0.2.32
    else
        run_command remove -y
    fi
    check "$action 拒絕網頁管理的容器，保留檔案和服務" "1 yes  $before" "$rc $(reported 'Container Station') $events $(snapshot)"
done
echo "$CASE_DIR/compose.yaml" > "$WORK/label"
before="$(snapshot)"
run_command remove <<<n
check "remove 回答 n 時取消" "1  $before" "$rc $events $(snapshot)"
for attempt in 1 2; do
    run_command remove -y
    check "第 $attempt 次 remove 移除容器和程式檔，保留 state 和 .env" "0 yes" "$rc $([ ! -e "$WORK/running" ] && [ ! -e "$CASE_DIR/compose.yaml" ] && [ ! -e "$CASE_DIR/fluent-bit.yaml" ] && [ ! -e "$CASE_DIR/docker-meta.lua" ] && grep -qx keep "$CASE_DIR/state/offset" && grep -qx "SYSLOG_HOST=$NAS_IP" "$CASE_DIR/.env" && echo yes || echo no)"
done

cat > "$WORK/bin/instance-ssh" <<'STUB'
#!/usr/bin/env bash
while [ "$1" = -o ]; do shift 2; done
shift
case "$*" in
    *"stat -c %d /share"*) exit 0 ;;
esac
export REMOTE_DIR="$WORK/nas/log-forwarder-test-1"
export DEPLOY_PID="$PPID"
c="$(printf '%s' "$*" | sed "s#/share/Container/#$WORK/nas/#g")"
if [ -f "$WORK/interrupted" ]; then
    case "$(cat "$WORK/interrupted"):$c" in
        owner:*config_files*) echo other; exit 0 ;;
        ssh:*" up -d "*) exit 255 ;;
    esac
fi
"$WORK/bin/command-ssh" nas "$c" || exit $?
if [ -f "$WORK/signal" ]; then
    read -r sig pattern < "$WORK/signal"
    if [[ "$c" == *"$pattern"* ]]; then
        rm "$WORK/signal"
        kill -s "$sig" "$PPID"
    fi
fi
STUB
chmod +x "$WORK/bin/instance-ssh"
instance() {
    local action="$1"
    shift
    : > "$WORK/events"
    rc=0
    out="$(SSH="$WORK/bin/instance-ssh" bash "$WORK/log-forwarder/deploy.sh" "$action" --nas nas --syslog-host "$NAS_IP" -y "$@" 2>&1)" || rc=$?
    events="$(grep -v '^check$' "$WORK/events" | paste -sd ' ' - || true)"
}
unset REMOTE_DIR ROUTER_IP
args=(--instance test-1 --port 15514)
dir="$WORK/nas/log-forwarder-test-1"
echo /share/Container/log-forwarder-test-1/compose.yaml > "$WORK/label"
for name in Bad -bad bad_name 123456789012345678901; do
    instance plan --instance "$name" --port 15514
    check "拒絕實例名稱 $name" 2 "$rc"
done
for port in 514 1023 5514 6514 65536 1234x; do
    instance plan --instance test --port "$port"
    check "拒絕實例埠 $port" 2 "$rc"
done
instance plan --instance test
check "缺少 --port" 2 "$rc"
instance plan --port 15514
check "缺少 --instance" 2 "$rc"
instance plan "${args[@]}" --router-ip 192.0.2.30
check "實例拒絕路由器" 2 "$rc"
REMOTE_DIR="$CASE_DIR" instance plan "${args[@]}"
check "實例拒絕自訂目錄" 2 "$rc"

socket='udp 0 0 127.0.0.1:15514 0.0.0.0:*'
echo "$socket" > "$WORK/udp"
instance here "${args[@]}"
check "其他程式占用 UDP 時不部署" "1 " "$rc $events"
: > "$WORK/udp"
mkdir "$dir"
cp ../compose.yaml "$dir/"
before="$(CASE_DIR="$dir" snapshot)"
for action in plan check here remove; do
    instance "$action" "${args[@]}"
    check "$action 遇到其他專案的 compose.yaml 就停止" "1 yes  $before" "$rc $(reported compose.yaml) $events $(CASE_DIR="$dir" snapshot)"
done
rm "$dir/compose.yaml"
rmdir "$dir"
for extra in '- name: "syslog"' "- name: 'syslog'" $'- tag: extra\n      name: syslog'; do
    while IFS= read -r line; do
        echo "$line"
        if [ "$line" = '  inputs:' ]; then echo "    $extra"; fi
    done < ../fluent-bit.yaml > "$WORK/log-forwarder/fluent-bit.yaml"
    instance plan "${args[@]}"
    check "拒絕額外的 syslog input $extra" "1 yes" "$rc $(reported fluent-bit.yaml)"
done
cp ../fluent-bit.yaml "$WORK/log-forwarder/"
for f in compose.yaml fluent-bit.yaml; do
    sed -e '/INCLUDE_PROJECTS:/d' -e '/port: 5514/p' "../$f" > "$WORK/log-forwarder/$f"
    instance here "${args[@]}"
    check "$f 取代次數不符就中止" "yes " "$([ "$rc" != 0 ] && echo yes) $events"
    cp "../$f" "$WORK/log-forwarder/"
done
sed '/INCLUDE_PROJECTS:/s/"$/ extra"/' ../compose.yaml > "$WORK/log-forwarder/compose.yaml"
: > "$WORK/commands"
instance plan "${args[@]}"
check "預覽實例不建立目錄" "0 yes" "$rc $([ ! -e "$dir" ] && echo yes)"
instance here "${args[@]}"
check "部署實例" "0 up send" "$rc $events"
check "實例專案、容器、資源和來源" 6 "$(grep -Ec '^(name: log-forwarder-test-1|    container_name: log-forwarder-test-1|    cpus: 0\.5|    mem_limit: 128m|      INCLUDE_PROJECTS: "log-forwarder-test-1-source"|      BUFFER_LIMIT: 50M)$' "$dir/compose.yaml")"
check "實例掛載目錄" "LOG_FORWARDER_DIR=$dir" "$(tail -n1 "$WORK/compose-env.log")"
check "預檢使用實例設定" 1 "$(grep '^run ' "$WORK/commands" | grep 'BUFFER_LIMIT=50M' | grep -c 'INCLUDE_PROJECTS=log-forwarder-test-1-source ')"
check "實例只聽本機指定埠" "127.0.0.1 15514" "$(awk '/listen:|port: [0-9]/{print $2}' "$dir/fluent-bit.yaml" | paste -sd ' ' -)"
echo "$socket" > "$WORK/udp"
check "環境變數不能改掉實例的 Compose 專案" log-forwarder-test-1 "$(cat "$WORK/project")"
for started in 2000-01-01T00:00:00.123456789Z "$(date -u -r "$dir/fluent-bit.yaml" +%Y-%m-%dT%H:%M:%S).000000001Z" ""; do
    echo "$started" > "$WORK/started"
    instance here "${args[@]}"
    check "容器啟動時間 ${started:-讀不到}，無法確認埠是自己的就停止" "1 yes " "$rc $(reported UDP) $events"
done
echo 2999-01-01T00:00:00.123456789Z > "$WORK/started"
instance here "${args[@]}"
check "同一實例重跑免重建" "0 " "$rc $events"
instance check "${args[@]}"
check "檢查實例" "0 yes" "$rc $(reported log-forwarder-test-1)"
echo 'udp 0 0 127.0.0.1:15515 0.0.0.0:*' >> "$WORK/udp"
instance here --instance test-1 --port 15515
check "執行中的實例也不能換到被占用的埠" "1 " "$rc $events"
cp -p "$dir/fluent-bit.yaml" "$WORK/original"
echo '      port: 15515' >> "$dir/fluent-bit.yaml"
instance here --instance test-1 --port 15515
check "別的區段寫了同一個埠也不算自己的" "1 " "$rc $events"
cp -p "$WORK/original" "$dir/fluent-bit.yaml"
chmod 666 "$dir/fluent-bit.yaml"
for sig in INT TERM; do
    if [ "$sig" = INT ]; then echo "INT fluent-bit.yaml' 'fluent-bit.yaml'" > "$WORK/signal"; expected=""
    else echo "TERM up -d" > "$WORK/signal"; expected="up up"; fi
    instance here --instance test-1 --port 15516
    check "$sig 中斷更新後還原原檔，原服務執行中" "yes true $expected" "$([ "$rc" != 0 ] && [ ! -e "$WORK/signal" ] && cmp -s "$WORK/original" "$dir/fluent-bit.yaml" && echo yes) $(cat "$WORK/running") $events"
    instance check "${args[@]}"
    check "$sig 中斷並還原後不留未完成標記" yes "$(grep -Eq '^ok +上次部署已完成' <<<"$out" && echo yes || echo no)"
    instance here "${args[@]}"
    check "$sig 中斷後可以用原本的埠重跑" 0 "$rc"
done
for failure in owner ssh; do
    echo "$failure" > "$WORK/during"
    instance here --instance test-1 --port 15516
    old=("$dir"/.deploy.*/old)
    check "遠端啟動途中收到 TERM 且 $failure 失敗時保留原檔並印出路徑" "1 up yes" "$rc $events $([ -f "$WORK/interrupted" ] && cmp -s "$WORK/original" "${old[0]}/fluent-bit.yaml" && grep -Fq "/${old[0]#"$dir"/}" <<<"$out" && echo yes)"
    rm -f "$WORK/interrupted"
    rm -rf "$dir"/.deploy.*
    cp "$WORK/original" "$dir/fluent-bit.yaml"
done
mkdir -p "$dir/state"
echo keep > "$dir/state/offset"
before_files="$(nas_files)"
instance remove "${args[@]}"
check "只移除實例，保留 state 和 .env" "0 down keep $before_files yes" "$rc $events $(cat "$dir/state/offset") $(nas_files) $([ -f "$dir/.env" ] && [ ! -e "$dir/compose.yaml" ] && [ ! -e "$dir/fluent-bit.yaml" ] && [ ! -e "$dir/docker-meta.lua" ] && echo yes)"
check "容器操作都指定實例" 0 "$(grep -Ec '^(inspect|rm|stop|logs) .* log-forwarder$' "$WORK/commands" || true)"
exit "$FAILED"
