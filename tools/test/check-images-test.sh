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

bad_refs=("x:y';touch\${IFS}$WORK/PWNED;'" "x:y;touch\${IFS}$WORK/PWNED" "x:\$(touch\${IFS}$WORK/PWNED)" "x:y\`touch\${IFS}$WORK/PWNED\`" "notag" "x:" "x:-bad" "Upper/x:1" "-o.x/a:1" "a.-b/c:1" "a.b-/c:1" "a..b:1" "a___b:1")
for r in "${bad_refs[@]}"; do
    printf '%s %s %s\n' "$r" "$D1" "$I1" > "$WORK/locks/inject.lock"
    check "名稱不合規則時結束碼 2:$r" 2 "$(chk --nas nas "$WORK/locks/inject.lock" >/dev/null 2>&1; echo $?)"
done
check "名稱不合規則時不在 NAS 執行指令" no "$([ -e "$WORK/PWNED" ] && echo yes || echo no)"
good_refs=("localhost:5000/team/app_x:v1.0-rc_1" "cr.fluentbit.io/fluent/fluent-bit:5.2.2" "my-reg.example.com:5000/a/b:1" "a---b:1" "a__b:1")
for r in "${good_refs[@]}"; do
    printf '%s %s %s\n' "$r" "$D1" "$I1" > "$WORK/locks/good.lock"
    check "名稱合規則但 NAS 上沒有映像檔時結束碼 1:$r" 1 "$(chk --nas nas "$WORK/locks/good.lock" >/dev/null 2>&1; echo $?)"
done

check "DOCKER 不是絕對路徑時結束碼 2" 2 "$(DOCKER=bin/docker chk --nas nas "$WORK/locks/one.lock" >/dev/null 2>&1; echo $?)"
check "DOCKER 含引號時結束碼 2" 2 "$(DOCKER="/x/do'cker" chk --nas nas "$WORK/locks/one.lock" >/dev/null 2>&1; echo $?)"
check "--nas 的值以 - 開頭時結束碼 2" 2 "$(chk --nas -x "$WORK/locks/one.lock" >/dev/null 2>&1; echo $?)"

out="$(chk --nas other "$WORK/locks/one.lock" 2>&1)"; rc=$?
check "SSH 連不到時結束碼 3" 3 "$rc"
check "SSH 連不到時說明連不到 NAS" yes "$(has "連不到 NAS" "$out")"

printf '%s %s %s\n' "$R1" "$D2" "$I2" > "$WORK/locks/dup.lock"
check "同名但 digest 不同時結束碼 2" 2 "$(chk --nas nas "$WORK/locks/one.lock" "$WORK/locks/dup.lock" >/dev/null 2>&1; echo $?)"
printf '%s %s %s\n%s %s %s\n' "$R1" "$D1" "$I1" "$R1" "$D1" "$I2" > "$WORK/locks/dup2.lock"
check "同一檔同名但 ID 不同時結束碼 2" 2 "$(chk --nas nas "$WORK/locks/dup2.lock" >/dev/null 2>&1; echo $?)"

echo "$I1" > "$WORK/nas/$(key "$R1")"
printf '# 註記\n\n%s %s %s\r\n%s %s %s\n' "$R1" "$D1" "$I1" "$R1" "$D1" "$I1" > "$WORK/locks/crlf.lock"
check "# 開頭的行略過、CRLF 去掉、相同的重複行可以" 0 "$(chk --nas nas "$WORK/locks/crlf.lock" >/dev/null 2>&1; echo $?)"

exit "$FAILED"
