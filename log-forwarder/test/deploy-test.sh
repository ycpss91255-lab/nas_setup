#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
WORK="$(mktemp -d "$PWD/.work.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/qpkg/bin" "$WORK/nas"
read -r LOCK_IMAGE _ LOCK_ID < ../images.lock
echo "$LOCK_ID" > "$WORK/image-id"
cat > "$WORK/bin/getcfg" <<STUB
#!/bin/sh
echo "$WORK/qpkg"
STUB
cat > "$WORK/qpkg/bin/docker" <<STUB
#!/bin/sh
echo "\$*" >> "$WORK/docker.log"
case "\$1" in
    inspect)
        case "\$*" in
            *RestartCount*) n=\$(cat "$WORK/restarts" 2>/dev/null || echo 0); echo "\$n"; [ ! -e "$WORK/crashing" ] || echo \$((n + 1)) > "$WORK/restarts" ;;
            *) cat "$WORK/running" 2>/dev/null || exit 1 ;;
        esac ;;
    image)
        [ "\$*" = "image inspect -f {{.Id}} $LOCK_IMAGE" ] || exit 1
        cat "$WORK/image-id" 2>/dev/null || exit 1 ;;
    compose)
        [ ! -e "$WORK/compose-fail" ] || exit 1
        echo "LOG_FORWARDER_DIR=\$LOG_FORWARDER_DIR" >> "$WORK/compose-env.log"
        cat compose.yaml >> "$WORK/compose-files" || exit 1
        case "\$4" in down) rm -f "$WORK/running" ;; up) echo true > "$WORK/running" ;; esac ;;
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
[ ! -e "$WORK/state-uid" ] || c=\$(printf '%s' "\$c" | sed "s#stat -c %u state#cat $WORK/state-uid#g")
PATH="$WORK/bin:\$PATH" exec sh -c "\$c"
STUB
echo 0 > "$WORK/state-uid"
chmod +x "$WORK/bin/"* "$WORK/qpkg/bin/docker"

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
ups() { cat "$WORK/docker.log" 2>/dev/null | grep -c '^compose' || true; }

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
check "第一次部署重建容器" "compose -f compose.yaml up -d --force-recreate" "$(grep '^compose' "$WORK/docker.log")"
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
check "只換位址時重建容器" "4 compose -f compose.yaml up -d --force-recreate" "$(ups) $(grep '^compose' "$WORK/docker.log" | tail -n1)"
check "只換位址時 .env 更新" "SYSLOG_HOST=192.0.2.20" "$(cat "$WORK/nas/log-forwarder/.env" 2>/dev/null)"

deploy --router-ip 192.0.2.30 -y >/dev/null 2>&1 || true
check "給 --router-ip 時 .env 加上路由器位址" "SYSLOG_HOST=$NAS_IP ROUTER_IP=192.0.2.30" "$(tr '\n' ' ' < "$WORK/nas/log-forwarder/.env" | sed 's/ $//')"
check "給 --router-ip 時重建容器" 5 "$(ups)"
check "--router-ip 有不允許的字元時部署失敗" 1 "$(deploy --router-ip '1.2.3.4;x' -y >/dev/null 2>&1; echo $?)"
check "--router-ip 沒給值時結束碼 2" 2 "$(deploy -y --router-ip >/dev/null 2>&1; echo $?)"
deploy -y >/dev/null

rm -f "$WORK/running"
deploy -y >/dev/null
check "容器沒在跑時重新啟動(不強制重建)" "compose -f compose.yaml up -d" "$(grep '^compose' "$WORK/docker.log" | tail -n1)"

rm -f "$WORK/running"
SSH="$WORK/bin/fake-ssh -o X=Y -o Z=W" REMOTE_DIR="$WORK/nas/log-forwarder" bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" -y >/dev/null
check "SSH 可帶選項" "compose -f compose.yaml up -d" "$(grep '^compose' "$WORK/docker.log" | tail -n1)"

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

rm -f "$WORK/image-id"
rc=0; err="$(deploy -y 2>&1 >/dev/null)" || rc=$?
check "NAS 上沒有映像檔時部署失敗" 1 "$rc"
check "沒有映像檔時說明缺少" yes "$(grep -q "缺少:$LOCK_IMAGE" <<<"$err" && echo yes || echo no)"
check "沒有映像檔時說明用 stage-image.sh 搬" yes "$(grep -q 'tools/stage-image.sh --nas nas images.lock' <<<"$err" && echo yes || echo no)"
check "沒有映像檔時 dry-run 也失敗" 1 "$(deploy --dry-run >/dev/null 2>&1; echo $?)"

echo sha256:0000000000000000000000000000000000000000000000000000000000000000 > "$WORK/image-id"
rc=0; err="$(deploy -y 2>&1 >/dev/null)" || rc=$?
check "映像檔 ID 不符時部署失敗" 1 "$rc"
check "ID 不符時列出實際和預期的 ID" yes "$(grep -q "不符:$LOCK_IMAGE" <<<"$err" && grep -q 'sha256:0000' <<<"$err" && grep -q "$LOCK_ID" <<<"$err" && echo yes || echo no)"
check "映像檔有問題時不啟動容器" "$before_ups" "$(ups)"
check "映像檔有問題時不上傳" "$before_files" "$(nas_files)"

echo "$LOCK_ID" > "$WORK/image-id"
deploy -y >/dev/null
check "映像檔 ID 正確時照常部署" "$((before_ups + 1))" "$(ups)"
check "映像檔 ID 正確時上傳" yes "$(cmp -s ../compose.yaml "$WORK/nas/log-forwarder/compose.yaml" && echo yes || echo no)"

rm -f "$WORK/running"
chmod 777 "$WORK/nas/log-forwarder/compose.yaml"
deploy -y >/dev/null
check "容器沒在跑且權限被放寬：重新上傳後重建" "755 644 644 644 600 compose -f compose.yaml up -d --force-recreate" "$(modes) $(grep '^compose' "$WORK/docker.log" | tail -n1)"

chmod 777 "$WORK/nas/log-forwarder/compose.yaml"
echo changed >> "$WORK/nas/log-forwarder/fluent-bit.yaml"
before_ups="$(ups)"
out="$(deploy -y)"
check "檔案有變且權限被放寬：重建一次且內容換回" "$((before_ups + 1)) yes" "$(ups) $(cmp -s ../fluent-bit.yaml "$WORK/nas/log-forwarder/fluent-bit.yaml" && echo yes || echo no)"
check "檔案有變且權限被放寬：修權限並重建" "755 644 644 644 600 compose -f compose.yaml up -d --force-recreate" "$(modes) $(grep '^compose' "$WORK/docker.log" | tail -n1)"
check "檔案有變且權限被放寬：權限已修正只印一次" 1 "$(grep -c '權限已修正' <<<"$out")"

for d in "/tmp/a'b" "rel/dir" "/tmp/x/" "/tmp/a b" '/tmp/$(id)'; do
    check "REMOTE_DIR 有不允許的字元或不是絕對路徑時失敗:$d" 1 "$(SSH="$WORK/bin/fake-ssh" REMOTE_DIR="$d" bash ../deploy.sh --nas nas --syslog-host "$NAS_IP" --dry-run >/dev/null 2>&1; echo $?)"
done

mkdir -p "$WORK/nas/log-forwarder/state" && chmod 755 "$WORK/nas/log-forwarder/state"
echo junk > "$WORK/nas/log-forwarder/extra.sh"
out="$(deploy -y 2>&1)"
check "目錄裡有不認得的檔案時警告" yes "$(grep -q '不認得的檔案:extra.sh(' <<<"$out" && echo yes || echo no)"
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
touch "$WORK/compose-fail"
deploy -y >/dev/null 2>&1 || true
rm -f "$WORK/compose-fail"
check "compose 失敗後檔案內容與權限都已正確" "755 644 644 644 600 yes" "$(modes) $(cmp -s ../fluent-bit.yaml "$WORK/nas/log-forwarder/fluent-bit.yaml" && echo yes || echo no)"
before_ups="$(ups)"
out="$(deploy -y 2>&1)" || true
check "上次上傳後失敗沒重建：重跑時補重建" "$((before_ups + 1)) compose -f compose.yaml up -d --force-recreate" "$(ups) $(grep '^compose' "$WORK/docker.log" | tail -n1)"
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

dir="$WORK/nas/fresh"
remove() { SSH="$WORK/bin/fake-ssh" REMOTE_DIR="$dir" bash ../deploy.sh remove --nas nas "$@"; }
mkdir "$dir/state"
touch "$dir/.redeploy-pending" "$dir/.compose.yaml.new" "$dir/..env.new"
: > "$WORK/docker.log"
rc=0; out="$(remove --dry-run 2>&1)" || rc=$?
check "remove dry-run 列出要停止的服務" "0 yes" "$rc $(grep -Eq 'down|停止|停掉' <<<"$out" && echo yes || echo no)"
check "remove 回答 n 時取消" 1 "$(echo n | remove >/dev/null 2>&1; echo $?)"
check "remove dry-run 和取消時不動容器和檔案" "0 8" "$(ups) $(ls -A "$dir" | wc -l)"
check "remove 不需要 --syslog-host" 0 "$(remove -y >/dev/null 2>&1; echo $?)"
check "remove 備份標示原本沒有部署時只執行 down" "compose -f compose.yaml down" "$(grep '^compose' "$WORK/docker.log")"
check "remove 清掉已知檔案、暫存檔和空目錄" no "$([ -e "$dir" ] && echo yes || echo no)"

dir="$WORK/nas/fresh2"
fresh() { SSH="$WORK/bin/fake-ssh" REMOTE_DIR="$dir" bash ../deploy.sh --nas nas --syslog-host "$1" -y; }
fresh "$NAS_IP" >/dev/null 2>&1
fresh 192.0.2.12 >/dev/null 2>&1
: > "$WORK/docker.log"
rc=0; remove -y >/dev/null 2>&1 || rc=$?
check "全新環境部署兩次後 remove 完全移除、不啟動舊設定" "0 no no compose -f compose.yaml down" "$rc $([ -e "$dir" ] && echo yes || echo no) $([ -e "$dir.before-deploy" ] && echo yes || echo no) $(grep '^compose' "$WORK/docker.log" | xargs)"

dir="$WORK/nas/partial"
mkdir -p "$dir/state"
echo keep > "$dir/state/data"
echo keep > "$dir/extra"
mkdir "$dir.before-deploy"
touch "$dir.before-deploy/.absent" "$dir/.env" "$dir/.redeploy-pending"
for f in compose.yaml fluent-bit.yaml docker-meta.lua .env; do
    touch "$dir/.$f.new"
done
echo keep > "$dir/.other.new"
: > "$WORK/docker.log"
rc=0; out="$(remove -y 2>&1)" || rc=$?
check "remove 沒有 compose.yaml 時不跑 compose，仍清掉已知檔案" "0 0 .other.new extra state" "$rc $(ups) $(LC_ALL=C ls -A "$dir" | xargs)"
check "remove 保留使用者的 .other.new" keep "$(cat "$dir/.other.new" 2>/dev/null)"
for f in state extra; do
    check "remove 提示保留 $f" yes "$(grep -q "$f" <<<"$out" && echo yes || echo no)"
done
check "remove 保留非空的 state 和不認得的檔案" "keep keep" "$(cat "$dir/state/data" 2>/dev/null) $(cat "$dir/extra" 2>/dev/null)"

dir="$WORK/nas/log-forwarder"
bak="$dir.before-deploy"
rm -rf "$dir" "$bak"
mkdir "$dir" "$WORK/original"
for f in compose.yaml fluent-bit.yaml docker-meta.lua .env; do
    echo "old $f" > "$WORK/original/$f"
done
cp -a "$WORK/original/." "$dir/"
touch "$dir/extra" "$dir/.redeploy-pending"
deploy --dry-run >/dev/null 2>&1
echo n | deploy >/dev/null 2>&1 || true
check "部署 dry-run 和取消時不建立備份" no "$([ -e "$bak" ] && echo yes || echo no)"
deploy -y >/dev/null 2>&1
check "部署前只備份四個已知設定檔" yes "$(diff -qr "$WORK/original" "$bak" >/dev/null 2>&1 && echo yes || echo no)"
rm -f "$dir/extra"
NAS_IP=192.0.2.11 deploy -y >/dev/null
check "再次部署不蓋掉最初的備份" yes "$(diff -qr "$WORK/original" "$bak" >/dev/null 2>&1 && echo yes || echo no)"
: > "$WORK/docker.log"
: > "$WORK/compose-env.log"
: > "$WORK/compose-files"
check "remove 有備份時成功" 0 "$(remove -y >/dev/null 2>&1; echo $?)"
check "remove 先 down 再啟動舊設定" $'compose -f compose.yaml down\ncompose -f compose.yaml up -d' "$(grep '^compose' "$WORK/docker.log")"
check "down 和 up 都帶部署目錄" 2 "$(grep -cxF "LOG_FORWARDER_DIR=$dir" "$WORK/compose-env.log")"
check "down 時用目前設定，up 時用舊設定" yes "$(cat ../compose.yaml "$WORK/original/compose.yaml" | cmp -s - "$WORK/compose-files" && echo yes || echo no)"
check "remove 搬回原設定並刪除備份目錄" yes "$([ ! -e "$bak" ] && diff -qr "$WORK/original" "$dir" >/dev/null && echo yes || echo no)"

: > "$WORK/docker.log"
rc=0; remove -y >/dev/null 2>&1 || rc=$?
check "再次 remove 沒有備份時失敗" 1 "$rc"
check "再次 remove 沒有備份時不動容器" 0 "$(ups)"
check "再次 remove 沒有備份時保留還原的設定檔" yes "$(diff -qr "$WORK/original" "$dir" >/dev/null 2>&1 && echo yes || echo no)"

rm -rf "$dir" "$bak"
mkdir "$dir"
cp -a "$WORK/original/." "$dir/"
deploy -y >/dev/null 2>&1
acl=no
setfacl -d -m o::rwx "$WORK/nas" 2>/dev/null && acl=yes
rc=0; (umask 000; remove -y >/dev/null 2>&1) || rc=$?
extra=""
[ "$acl" = no ] || extra="$(getfacl -s -p "$dir" 2>/dev/null | grep -c '^# file' || true)"
[ "$acl" = no ] || setfacl -k "$WORK/nas"
check "remove 還原後目錄是 755 且沒有額外 ACL" "0 755 $([ "$acl" = no ] || echo 0)" "$rc $(stat -c %a "$dir") $extra"

deploy -y >/dev/null 2>&1
for cmd in cp mv; do
    cat > "$WORK/bin/$cmd" <<STUB
#!/bin/sh
for arg do
    if [ "\$arg" = "$bak/fluent-bit.yaml" ]; then
        touch "$WORK/restore-failed"
        exit 1
    fi
done
exec "$(command -v "$cmd")" "\$@"
STUB
    chmod +x "$WORK/bin/$cmd"
done
rc=0; remove -y >/dev/null 2>&1 || rc=$?
check "remove 還原 fluent-bit.yaml 時失敗" yes "$([ -e "$WORK/restore-failed" ] && [ "$rc" -ne 0 ] && echo yes || echo no)"
check "remove 還原中途失敗時完整保留備份目錄與所有檔案" yes "$(diff -qr "$WORK/original" "$bak" >/dev/null 2>&1 && echo yes || echo no)"

rm -f "$WORK/bin/cp" "$WORK/bin/mv"
rm -rf "$dir" "$bak"
mkdir "$dir"
cp -a "$WORK/original/." "$dir/"
deploy -y >/dev/null 2>&1
cat > "$WORK/bin/rm" <<STUB
#!/bin/sh
for arg do
    case "\$arg" in
        "$bak/fluent-bit.yaml"|"$bak".*) exit 1 ;;
    esac
done
exec "$(command -v rm)" "\$@"
STUB
chmod +x "$WORK/bin/rm"
: > "$WORK/docker.log"
rc1=0; remove -y >/dev/null 2>&1 || rc1=$?
rm -f "$WORK/bin/rm"
rc2=0; remove -y >/dev/null 2>&1 || rc2=$?
check "remove 清理備份時中斷，重跑成功、保留已還原的設定並清掉備份" "fail 0 yes no" "$([ "$rc1" -ne 0 ] && echo fail || echo ok) $rc2 $(diff -qr "$WORK/original" "$dir" >/dev/null 2>&1 && echo yes || echo no) $(ls -d "$bak"* 2>/dev/null | grep -q . && echo yes || echo no)"
check "remove 清理備份前已用舊設定啟動服務" yes "$(grep -q '^compose -f compose.yaml up -d$' "$WORK/docker.log" && echo yes || echo no)"

rm -rf "$dir" "$bak" "$bak.removing"
mkdir "$dir"
cp -a "$WORK/original/." "$dir/"
deploy -y >/dev/null 2>&1
echo keep > "$bak.removing"
rc=0; remove -y >/dev/null 2>&1 || rc=$?
check "remove 不刪除既有的非目錄同名待刪路徑" keep "$(cat "$bak.removing" 2>/dev/null)"
rm -f "$bak.removing"

rm -rf "$dir" "$bak" "$bak.removing"
mkdir "$dir"
cp -a "$WORK/original/." "$dir/"
mkdir "$bak.removing"
echo keep > "$bak.removing/user"
: > "$WORK/docker.log"
rc=0; remove -y >/dev/null 2>&1 || rc=$?
check "沒有備份且有外來的待刪目錄時 remove 失敗" 1 "$rc"
check "remove 保留外來待刪目錄的檔案" keep "$(cat "$bak.removing/user" 2>/dev/null)"
check "有外來待刪目錄時不跑 compose" 0 "$(ups)"
check "有外來待刪目錄時保留原設定" yes "$(diff -qr "$WORK/original" "$dir" >/dev/null 2>&1 && echo yes || echo no)"

rm -rf "$dir" "$bak" "$bak.removing"
mkdir "$dir"
cp -a "$WORK/original/." "$dir/"
mkdir "$bak.removing"
: > "$WORK/docker.log"
rc=0; remove -y >/dev/null 2>&1 || rc=$?
check "待刪目錄為空且沒有備份標記時 remove 失敗" yes "$([ "$rc" -ne 0 ] && echo yes || echo no)"
check "remove 保留沒有備份標記的空待刪目錄" yes "$([ -d "$bak.removing" ] && echo yes || echo no)"
check "待刪目錄為空且沒有備份標記時不跑 compose" 0 "$(ups)"
rm -rf "$bak.removing"

rm -rf "$dir" "$bak" "$bak.removing"
mkdir "$dir"
cp -a "$WORK/original/." "$dir/"
deploy -y >/dev/null 2>&1
cat > "$WORK/bin/rm" <<STUB
#!/bin/sh
for arg do
    case "\$arg" in
        "$bak/fluent-bit.yaml"|"$bak".*) exit 1 ;;
    esac
done
exec "$(command -v rm)" "\$@"
STUB
chmod +x "$WORK/bin/rm"
remove -y >/dev/null 2>&1 || true
rm -f "$WORK/bin/rm"
deploy -y >/dev/null 2>&1
rc=0; remove -y >/dev/null 2>&1 || rc=$?
check "清理中斷後重新部署，再次 remove 成功" 0 "$rc"
check "清理中斷後重新部署，remove 還原原設定" yes "$(diff -qr "$WORK/original" "$dir" >/dev/null 2>&1 && echo yes || echo no)"
check "清理中斷後重新部署，remove 清掉所有備份" no "$(ls -d "$bak"* 2>/dev/null | grep -q . && echo yes || echo no)"

rm -rf "$dir" "$bak" "$bak.removing"
mkdir "$dir"
cp -a "$WORK/original/." "$dir/"
deploy -y >/dev/null 2>&1
echo keep > "$bak/note"
: > "$WORK/docker.log"
rc=0; remove -y >/dev/null 2>&1 || rc=$?
check "備份含使用者檔案時 remove 失敗" yes "$([ "$rc" -ne 0 ] && echo yes || echo no)"
check "備份含使用者檔案時 remove 仍還原原設定" yes "$(diff -qr "$WORK/original" "$dir" >/dev/null 2>&1 && echo yes || echo no)"
check "remove 在待刪目錄中保留使用者檔案" keep "$(cat "$bak.removing/note" 2>/dev/null)"
rm -rf "$bak" "$bak.removing"

exit "$FAILED"
