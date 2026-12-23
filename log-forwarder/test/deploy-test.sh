#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
WORK="$(mktemp -d "$PWD/.work.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/qpkg/bin" "$WORK/nas"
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
    compose) echo true > "$WORK/running"; echo "LOG_FORWARDER_DIR=\$LOG_FORWARDER_DIR" >> "$WORK/compose-env.log" ;;
esac
STUB
cat > "$WORK/bin/fake-ssh" <<STUB
#!/bin/sh
while [ "\$1" = "-o" ]; do shift 2; done
[ "\$1" = "nas" ] || exit 255
shift
[ -t 0 ] || [ ! -e "$WORK/stdin-check" ] || cat >/dev/null
PATH="$WORK/bin:\$PATH" exec sh -c "\$*"
STUB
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
deploy() { SSH="$WORK/bin/fake-ssh" REMOTE_DIR="$WORK/nas/log-forwarder" bash ../deploy.sh --nas nas "$@"; }
ups() { grep -c '^compose' "$WORK/docker.log" 2>/dev/null || true; }

out="$(deploy --dry-run)"
check "dry-run 不建立目錄" no "$([ -e "$WORK/nas/log-forwarder" ] && echo yes || echo no)"
check "dry-run 不啟動容器" 0 "$(ups)"
check "dry-run 列出要上傳的檔案" yes "$(grep -q 'compose.yaml fluent-bit.yaml docker-meta.lua' <<<"$out" && echo yes || echo no)"

check "沒有 -y 時回答 n 就取消" 1 "$(echo n | deploy >/dev/null 2>&1; echo $?)"
check "取消時不啟動容器" 0 "$(ups)"

deploy -y >/dev/null
for f in compose.yaml fluent-bit.yaml docker-meta.lua; do
    check "上傳 $f" yes "$(cmp -s "../$f" "$WORK/nas/log-forwarder/$f" && echo yes || echo no)"
done
check "暫存目錄不由 SSH 帳號建立(容器以 root 建立)" no "$([ -e "$WORK/nas/log-forwarder/state" ] && echo yes || echo no)"
check "第一次部署重建容器" "compose -f compose.yaml up -d --force-recreate" "$(grep '^compose' "$WORK/docker.log")"
check "compose 用部署目錄" yes "$(grep -q "LOG_FORWARDER_DIR=$WORK/nas/log-forwarder" "$WORK/compose-env.log" && echo yes || echo no)"

out="$(deploy -y)"
check "重跑且沒有變更：不動容器" 1 "$(ups)"
check "重跑且沒有變更：提示不需要變更" yes "$(grep -q '不需要變更' <<<"$out" && echo yes || echo no)"

echo changed >> "$WORK/nas/log-forwarder/fluent-bit.yaml"
out="$(deploy -y)"
check "設定檔不同時只上傳該檔" yes "$(grep -q '要上傳的檔案:fluent-bit.yaml$' <<<"$out" && echo yes || echo no)"
check "設定檔不同時重建容器" 2 "$(ups)"
check "設定檔恢復成 repo 的版本" yes "$(cmp -s ../fluent-bit.yaml "$WORK/nas/log-forwarder/fluent-bit.yaml" && echo yes || echo no)"

rm -f "$WORK/running"
deploy -y >/dev/null
check "容器沒在跑時重新啟動(不強制重建)" "compose -f compose.yaml up -d" "$(grep '^compose' "$WORK/docker.log" | tail -n1)"

rm -f "$WORK/running"
SSH="$WORK/bin/fake-ssh -o X=Y -o Z=W" REMOTE_DIR="$WORK/nas/log-forwarder" bash ../deploy.sh --nas nas -y >/dev/null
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

check "--nas 沒給值時結束碼 2" 2 "$(bash ../deploy.sh --nas >/dev/null 2>&1; echo $?)"
check "缺參數時結束碼 2" 2 "$(bash ../deploy.sh >/dev/null 2>&1; echo $?)"

exit "$FAILED"
