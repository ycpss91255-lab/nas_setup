#!/usr/bin/env bash
set -uo pipefail
cd "$(dirname "$0")" || exit 1
. ./fakes.sh

chk() { SSH="$WORK/bin/fake-ssh" bash ../check-images.sh "$@"; }

printf '%s %s %s\n' "$R1" "$D1" "$I1" > "$WORK/locks/one.lock"
printf '%s %s %s\n' "$R2" "$D2" "$I2" > "$WORK/locks/two.lock"

check "沒給 --nas 時結束碼 2" 2 "$(chk "$WORK/locks/one.lock" >/dev/null 2>&1; echo $?)"
check "沒給 lock 檔時結束碼 2" 2 "$(chk --nas nas >/dev/null 2>&1; echo $?)"
printf '%s\n' "$R1" > "$WORK/locks/bad.lock"
check "lock 檔格式錯誤時結束碼 2" 2 "$(chk --nas nas "$WORK/locks/bad.lock" >/dev/null 2>&1; echo $?)"

out="$(chk --nas nas "$WORK/locks/one.lock" 2>&1)"; rc=$?
check "NAS 上沒有映像檔時失敗" 1 "$rc"
check "沒有映像檔時列出名稱" yes "$(has "$R1" "$out")"
check "失敗時提示用 stage-image.sh" yes "$(has stage-image.sh "$out")"

echo "$I1" > "$WORK/nas/$(key "$R1")"
echo "$I2" > "$WORK/nas/$(key "$R2")"
check "ID 都正確時成功" 0 "$(chk --nas nas "$WORK/locks/one.lock" "$WORK/locks/two.lock" >/dev/null 2>&1; echo $?)"

echo "sha256:$(printf 'e%.0s' $(seq 64))" > "$WORK/nas/$(key "$R2")"
out="$(chk --nas nas "$WORK/locks/one.lock" "$WORK/locks/two.lock" 2>&1)"; rc=$?
check "其中一個 ID 不符時失敗" 1 "$rc"
check "ID 不符時列出名稱" yes "$(has "$R2" "$out")"
check "只檢查，不 load" 0 "$(count load "$WORK/nas.log")"

touch "$WORK/no-cs"
check "找不到 Container Station 時失敗" 1 "$(chk --nas nas "$WORK/locks/one.lock" >/dev/null 2>&1; echo $?)"
check "有 DOCKER 時不用找 Container Station" 0 "$(DOCKER="$WORK/qpkg/bin/docker" chk --nas nas "$WORK/locks/one.lock" >/dev/null 2>&1; echo $?)"
rm -f "$WORK/no-cs"

check "SSH 可帶選項" 0 "$(SSH="$WORK/bin/fake-ssh -o X=Y" bash ../check-images.sh --nas nas "$WORK/locks/one.lock" >/dev/null 2>&1; echo $?)"

exit "$FAILED"
