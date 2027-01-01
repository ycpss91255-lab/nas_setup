#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")" || exit 1
. ./fakes.sh

stage() { SSH="$WORK/bin/fake-ssh" bash ../stage-image.sh "$@"; }

registry_add "$D1" "$I1"
registry_add "$D2" "$I2"

out="$(stage lock "$R1@$D1")"
check "lock 印出 name:tag、digest、image ID" "$R1 $D1 $I1" "$out"
check "lock 依 digest 拉，預設平台 linux/amd64" 1 "$(count "pull --platform linux/amd64 $R1@$D1" "$WORK/local.log")"
check "lock 不留暫存檔" 0 "$(ls -A "$WORK/tmp" | wc -l)"

out="$(stage lock --platform linux/arm64 "$R2@$D2")"
check "lock 可指定平台" 1 "$(count "pull --platform linux/arm64 $R2@$D2" "$WORK/local.log")"
check "lock 指定平台時輸出正確" "$R2 $D2 $I2" "$out"

check "lock 沒有 digest 時結束碼 2" 2 "$(stage lock "$R1" >/dev/null 2>&1; echo $?)"
check "lock 拉不到時失敗" 1 "$(stage lock "$R1@sha256:$(printf '9%.0s' $(seq 64))" >/dev/null 2>&1; echo $?)"

printf '%s %s %s\n%s %s %s\n' "$R1" "$D1" "$I1" "$R2" "$D2" "$I2" > "$WORK/locks/a.lock"
printf '%s %s %s\n' "$R1" "$D1" "$I1" > "$WORK/locks/one.lock"

check "沒給 --nas 時結束碼 2" 2 "$(stage "$WORK/locks/a.lock" >/dev/null 2>&1; echo $?)"
check "沒給 lock 檔時結束碼 2" 2 "$(stage --nas nas >/dev/null 2>&1; echo $?)"
check "lock 檔不存在時結束碼 2" 2 "$(stage --nas nas -y "$WORK/locks/none.lock" >/dev/null 2>&1; echo $?)"

printf '%s %s\n' "$R1" "$D1" > "$WORK/locks/bad.lock"
reset_nas
check "lock 檔格式錯誤時結束碼 2" 2 "$(stage --nas nas -y "$WORK/locks/bad.lock" >/dev/null 2>&1; echo $?)"
check "lock 檔格式錯誤時不拉映像檔" 0 "$(count pull "$WORK/local.log")"
printf '%s@%s %s %s\n' "$R1" "$D1" "$D1" "$I1" > "$WORK/locks/bad2.lock"
check "lock 的名稱帶 digest 時結束碼 2" 2 "$(stage --nas nas -y "$WORK/locks/bad2.lock" >/dev/null 2>&1; echo $?)"

reset_nas
out="$(stage --nas nas --dry-run "$WORK/locks/a.lock")"
check "dry-run 不拉映像檔" 0 "$(count pull "$WORK/local.log")"
check "dry-run 不 load" 0 "$(count load "$WORK/nas.log")"
check "dry-run 列出要搬的映像檔" yes "$(has "$R2" "$out")"

reset_nas
check "回答 n 時取消" 1 "$(echo n | stage --nas nas "$WORK/locks/a.lock" >/dev/null 2>&1; echo $?)"
check "取消時不 load" 0 "$(count load "$WORK/nas.log")"

reset_nas
stage --nas nas -y "$WORK/locks/a.lock" >/dev/null
check "搬完後 NAS 上 $R1 的 ID 正確" "$I1" "$(nas_id "$R1")"
check "搬完後 NAS 上 $R2 的 ID 正確" "$I2" "$(nas_id "$R2")"
check "依 digest 拉" 1 "$(count "pull --platform linux/amd64 $R1@$D1" "$WORK/local.log")"
check "拉完標成 name:tag 再 save" 1 "$(count "tag $R1@$D1 $R1" "$WORK/local.log")"
check "save 用 name:tag" 1 "$(count "save $R1" "$WORK/local.log")"
check "搬完不留暫存檔" 0 "$(ls -A "$WORK/tmp" | wc -l)"

rm -f "$WORK/local.log" "$WORK/nas.log"
out="$(stage --nas nas -y "$WORK/locks/a.lock")"
check "重跑且 NAS 上已正確：不拉" 0 "$(count pull "$WORK/local.log")"
check "重跑且 NAS 上已正確：不 load" 0 "$(count load "$WORK/nas.log")"
check "重跑且 NAS 上已正確：提示不需要變更" yes "$(has 不需要變更 "$out")"

echo "sha256:$(printf 'c%.0s' $(seq 64))" > "$WORK/nas/$(key "$R1")"
rm -f "$WORK/local.log" "$WORK/nas.log"
stage --nas nas -y "$WORK/locks/a.lock" >/dev/null
check "NAS 上 ID 不符時重新搬" "$I1" "$(nas_id "$R1")"
check "只重搬不符的那個" 1 "$(count load "$WORK/nas.log")"

reset_nas
registry_add "$D1" "sha256:$(printf 'd%.0s' $(seq 64))"
check "拉下來的 ID 和 lock 不同時失敗" 1 "$(stage --nas nas -y "$WORK/locks/one.lock" >/dev/null 2>&1; echo $?)"
check "ID 不同時不 load" 0 "$(count load "$WORK/nas.log")"
check "失敗時不留暫存檔" 0 "$(ls -A "$WORK/tmp" | wc -l)"
registry_add "$D1" "$I1"

reset_nas
touch "$WORK/nas-corrupt"
check "load 後 NAS 上的 ID 不符時失敗" 1 "$(stage --nas nas -y "$WORK/locks/one.lock" >/dev/null 2>&1; echo $?)"

reset_nas
SSH="$WORK/bin/fake-ssh -o X=Y" bash ../stage-image.sh --nas nas -y "$WORK/locks/one.lock" >/dev/null
check "SSH 可帶選項" "$I1" "$(nas_id "$R1")"

reset_nas
stage --nas nas -y --platform linux/arm64 "$WORK/locks/one.lock" >/dev/null
check "--platform 傳給 pull" 1 "$(count "pull --platform linux/arm64" "$WORK/local.log")"

reset_nas
touch "$WORK/no-cs"
check "NAS 上找不到 Container Station 時失敗" 1 "$(stage --nas nas -y "$WORK/locks/one.lock" >/dev/null 2>&1; echo $?)"
DOCKER="$WORK/qpkg/bin/docker" SSH="$WORK/bin/fake-ssh" bash ../stage-image.sh --nas nas -y "$WORK/locks/one.lock" >/dev/null
check "有 DOCKER 時不用找 Container Station" "$I1" "$(nas_id "$R1")"
rm -f "$WORK/no-cs"

bad_refs=("x:y';touch\${IFS}$WORK/PWNED;'" "x:y;touch\${IFS}$WORK/PWNED" "x:\$(touch\${IFS}$WORK/PWNED)" "x:y\`touch\${IFS}$WORK/PWNED\`" "notag" "x:" "x:-bad" "Upper/x:1")
for r in "${bad_refs[@]}"; do
    printf '%s %s %s\n' "$r" "$D1" "$I1" > "$WORK/locks/inject.lock"
    check "名稱不合規則時結束碼 2:$r" 2 "$(stage --nas nas -y "$WORK/locks/inject.lock" >/dev/null 2>&1; echo $?)"
done
check "名稱不合規則時不在 NAS 執行指令" no "$([ -e "$WORK/PWNED" ] && echo yes || echo no)"
printf '%s %s %s\n' "localhost:5000/team/app_x:v1.0-rc_1" "$D1" "$I1" > "$WORK/locks/port.lock"
check "registry 帶埠號的名稱可以用" 0 "$(stage --nas nas -y "$WORK/locks/port.lock" >/dev/null 2>&1; echo $?)"

check "DOCKER 不是絕對路徑時結束碼 2" 2 "$(DOCKER=bin/docker stage --nas nas -y "$WORK/locks/one.lock" >/dev/null 2>&1; echo $?)"
check "DOCKER 含引號時結束碼 2" 2 "$(DOCKER="/x/do'cker" stage --nas nas -y "$WORK/locks/one.lock" >/dev/null 2>&1; echo $?)"
check "--nas 的值以 - 開頭時結束碼 2" 2 "$(stage --nas -x "$WORK/locks/one.lock" >/dev/null 2>&1; echo $?)"

out="$(stage --nas other -y "$WORK/locks/one.lock" 2>&1)"; rc=$?
check "SSH 連不到時結束碼 3" 3 "$rc"
check "SSH 連不到時說明連不到 NAS" yes "$(has "連不到 NAS" "$out")"

printf '%s %s %s\n' "$R1" "$D2" "$I2" > "$WORK/locks/dup.lock"
check "同名但 digest 不同時結束碼 2" 2 "$(stage --nas nas -y "$WORK/locks/one.lock" "$WORK/locks/dup.lock" >/dev/null 2>&1; echo $?)"
printf '%s %s %s\n%s %s %s\n' "$R1" "$D1" "$I1" "$R1" "$D1" "$I2" > "$WORK/locks/dup2.lock"
check "同一檔同名但 ID 不同時結束碼 2" 2 "$(stage --nas nas -y "$WORK/locks/dup2.lock" >/dev/null 2>&1; echo $?)"

check "lock 模式不接受 --nas" 2 "$(stage lock --nas nas "$R1@$D1" >/dev/null 2>&1; echo $?)"
check "lock 模式不接受 -y" 2 "$(stage lock -y "$R1@$D1" >/dev/null 2>&1; echo $?)"
check "lock 模式不接受 --dry-run" 2 "$(stage lock --dry-run "$R1@$D1" >/dev/null 2>&1; echo $?)"
check "lock 模式名稱不合規則時結束碼 2" 2 "$(stage lock "x:y';true;'@$D1" >/dev/null 2>&1; echo $?)"

reset_nas
touch "$WORK/nas-load-fail"
out="$(stage --nas nas -y "$WORK/locks/one.lock" 2>&1)"; rc=$?
check "load 失敗時結束碼 1" 1 "$rc"
check "load 失敗時說明 load 失敗" yes "$(has "load 失敗" "$out")"
check "load 失敗時不留暫存檔" 0 "$(ls -A "$WORK/tmp" | wc -l)"

remove() { stage remove --nas nas "$@"; }
printf '%s %s %s\n' "$R2" "$D2" "$I2" > "$WORK/locks/two.lock"
reset_nas
echo "$I1" > "$WORK/nas/$(key "$R1")"
echo "$I2" > "$WORK/nas/$(key "$R2")"
out="$(remove --dry-run "$WORK/locks/a.lock" 2>&1)"; rc=$?
check "remove dry-run 列出要移除的映像檔" "0 yes yes" "$rc $(has "$R1" "$out") $(has "$R2" "$out")"
check "remove 回答 n 時取消" 1 "$(echo n | remove "$WORK/locks/a.lock" >/dev/null 2>&1; echo $?)"
check "預覽和取消時不刪映像檔" "0 $I1 $I2" "$(count 'rmi ' "$WORK/nas.log") $(nas_id "$R1") $(nas_id "$R2")"
check "remove 可一次處理多份 lock" 0 "$(remove -y "$WORK/locks/one.lock" "$WORK/locks/two.lock" >/dev/null 2>&1; echo $?)"
check "ID 相同時以 name:tag 執行 rmi，不加 -f" "rmi $R1
rmi $R2" "$(grep '^rmi ' "$WORK/nas.log")"
check "remove 移除兩個 tag" "none none" "$(nas_id "$R1") $(nas_id "$R2")"
out="$(remove -y "$WORK/locks/a.lock" 2>&1)"; rc=$?
check "重跑時提示跳過兩個 tag，不再執行 rmi" "0 yes yes 2" "$rc $(has "$R1" "$out") $(has "$R2" "$out") $(count 'rmi ' "$WORK/nas.log")"

reset_nas
echo "$I2" > "$WORK/nas/$(key "$R2")"
out="$(remove -y "$WORK/locks/a.lock" 2>&1)"; rc=$?
check "第一個 tag 不存在時提示並繼續移除下一個" "0 yes none" "$rc $(has "$R1" "$out") $(nas_id "$R2")"
check "不對不存在的 tag 執行 rmi" "rmi $R2" "$(grep '^rmi ' "$WORK/nas.log")"

reset_nas
echo "$I2" > "$WORK/nas/$(key "$R1")"
echo "$I2" > "$WORK/nas/$(key "$R2")"
out="$(remove -y "$WORK/locks/a.lock" 2>&1)"; rc=$?
check "ID 不同時提示並保留原 tag，繼續移除符合的 tag" "0 yes $I2 none" "$rc $(has "$R1" "$out") $(nas_id "$R1") $(nas_id "$R2")"
check "只執行符合 lock 的 rmi" "rmi $R2" "$(grep '^rmi ' "$WORK/nas.log")"

reset_nas
echo "$I1" > "$WORK/nas/$(key "$R1")"
echo "$I2" > "$WORK/nas/$(key "$R2")"
echo "$R1" > "$WORK/nas-in-use"
out="$(remove -y "$WORK/locks/a.lock" 2>&1)"; rc=$?
check "映像檔使用中時印出 Docker 的原因，最後回傳 1" "1 yes" "$rc $(has 'being used by container test-container' "$out")"
check "保留使用中的映像檔，繼續移除下一個" "$I1 none" "$(nas_id "$R1") $(nas_id "$R2")"

reset_nas
echo "$I1" > "$WORK/nas/$(key "$R1")"
echo "$I2" > "$WORK/nas/$(key "$R2")"
echo "$R1" > "$WORK/nas-inspect-fail"
check "remove 查詢失敗時停止" 1 "$(remove -y "$WORK/locks/a.lock" >/dev/null 2>&1; echo $?)"
check "查詢失敗時不執行 rmi，保留兩個映像檔" "0 $I1 $I2" "$(count 'rmi ' "$WORK/nas.log") $(nas_id "$R1") $(nas_id "$R2")"

reset_nas
echo "$I1" > "$WORK/nas/$(key "$R1")"
echo "$I2" > "$WORK/retag"
out="$(remove -y "$WORK/locks/one.lock" 2>&1)"; rc=$?
check "第一次比對後 ID 變了就不刪" "0 0 $I2" "$rc $(count 'rmi ' "$WORK/nas.log") $(nas_id "$R1")"

reset_nas
echo "$I1" > "$WORK/nas/$(key "$R1")"
echo "$I1" > "$WORK/nas/alias"
echo "$I2" > "$WORK/nas/$(key "$R2")"
touch "$WORK/ps-fail"
check "查詢容器失敗時立即停止" "1" "$(remove -y "$WORK/locks/a.lock" >/dev/null 2>&1; echo $?)"
check "查詢失敗不移除任何 tag" 0 "$(count 'rmi ' "$WORK/nas.log")"
rm "$WORK/ps-fail"
touch "$WORK/stopped"
out="$(remove -y "$WORK/locks/a.lock" 2>&1)"; rc=$?
check "已停止容器使用同 ID 的其他 tag 時回報並保留" "1 yes $I1" "$rc $(has stopped123 "$out") $(nas_id "$R1")"
check "只移除未使用的 tag" "rmi $R2" "$(grep '^rmi ' "$WORK/nas.log")"

exit "$FAILED"
