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
check "save 用 Image ID,不帶 tag" 1 "$(count "save $I1" "$WORK/local.log")"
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

reset_nas
echo "$I2" > "$WORK/nas/$(key "$R1")"
stage --nas nas --dry-run "$WORK/locks/a.lock" >/dev/null
check "dry-run 不建立備份 tag" none "$(nas_id "$R1-before-stage")"
stage --nas nas -y "$WORK/locks/a.lock" >/dev/null
check "搬之前用舊 ID 備份" 1 "$(count "tag $I2 $R1-before-stage" "$WORK/nas.log")"
check "備份 tag 指向舊映像檔" "$I2" "$(nas_id "$R1-before-stage")"
check "原本沒有映像檔時不備份" none "$(nas_id "$R2-before-stage")"
old="sha256:$(printf 'c%.0s' $(seq 64))"
echo "$old" > "$WORK/nas/$(key "$R1")"
stage --nas nas -y "$WORK/locks/a.lock" >/dev/null
check "重搬時不覆蓋原有備份" "$I2" "$(nas_id "$R1-before-stage")"
check "ID 相同時不備份" none "$(nas_id "$R2-before-stage")"

reset_nas
echo "$I1" > "$WORK/nas/$(key "$R1")"
stage --nas nas -y "$WORK/locks/a.lock" >/dev/null
check "stage 跳過原本 ID 相同的 tag，只標記實際 load 的 tag" "none $I2" "$(nas_id "$R1-staged") $(nas_id "$R2-staged")"
check "混合跳過和新搬的 tag 時 remove 成功" 0 "$(stage remove --nas nas -y "$WORK/locks/a.lock" >/dev/null 2>&1; echo $?)"
check "remove 保留 stage 跳過的 tag" "$I1" "$(nas_id "$R1")"
check "remove 清掉新搬的 tag 和標記" "none none" "$(nas_id "$R2") $(nas_id "$R2-staged")"

reset_nas
stage --nas nas -y "$WORK/locks/one.lock" >/dev/null
check "首次 stage 新 tag 並標記 A" "$I1 $I1" "$(nas_id "$R1") $(nas_id "$R1-staged")"
stage --nas nas -y "$WORK/locks/dup.lock" >/dev/null
check "換 lock 後 tag 和標記更新為 B" "$I2 $I2" "$(nas_id "$R1") $(nas_id "$R1-staged")"
check "原本沒有 tag 時不備份先前 stage 的 A" none "$(nas_id "$R1-before-stage")"
check "換 lock 後 remove 成功" 0 "$(stage remove --nas nas -y "$WORK/locks/dup.lock" >/dev/null 2>&1; echo $?)"
check "remove 刪除新 tag 和標記，不還原 A" "none none" "$(nas_id "$R1") $(nas_id "$R1-staged")"

reset_nas
echo "$I1" > "$WORK/nas/$(key "$R1")"
echo "$old" > "$WORK/nas/$(key "$R1-before-stage")"
echo "$I2" > "$WORK/nas/$(key "$R2")"
echo "$I2" > "$WORK/nas/$(key "$R2-staged")"
printf '%s %s %s\n' "$R2" "$D2" "$I2" > "$WORK/locks/two.lock"
out="$(stage remove --nas nas --dry-run "$WORK/locks/a.lock" 2>&1)"; rc=$?
check "remove dry-run 列出兩個映像檔" "0 yes yes" "$rc $(has "$R1" "$out") $(has "$R2" "$out")"
check "remove 回答 n 時取消" 1 "$(echo n | stage remove --nas nas "$WORK/locks/a.lock" >/dev/null 2>&1; echo $?)"
check "remove dry-run 和取消時不 tag 也不 rmi" "0 0" "$(count 'tag ' "$WORK/nas.log") $(count 'rmi ' "$WORK/nas.log")"
check "remove 可指定多份 lock" 0 "$(stage remove --nas nas -y "$WORK/locks/one.lock" "$WORK/locks/two.lock" >/dev/null 2>&1; echo $?)"
check "remove 有備份時還原舊 ID 並刪除備份 tag" "$old none" "$(nas_id "$R1") $(nas_id "$R1-before-stage")"
check "remove 只有標記時刪除原 tag 和標記" "none none" "$(nas_id "$R2") $(nas_id "$R2-staged")"
check "remove 不拉映像檔也不 load" "0 0" "$(count pull "$WORK/local.log") $(count load "$WORK/nas.log")"

reset_nas
echo "$old" > "$WORK/nas/$(key "$R1")"
echo "$I2" > "$WORK/nas/$(key "$R1-before-stage")"
echo "$I2" > "$WORK/nas/$(key "$R2")"
echo "$I2" > "$WORK/nas/$(key "$R2-staged")"
out="$(stage remove --nas nas -y "$WORK/locks/a.lock" 2>&1)"; rc=$?
check "remove ID 不符時提示跳過哪個映像檔" "0 yes yes" "$rc $(has "$R1" "$out") $(has 跳過 "$out")"
check "remove ID 不符時保留原 tag 和備份，繼續處理下一個" "$old $I2 none" "$(nas_id "$R1") $(nas_id "$R1-before-stage") $(nas_id "$R2")"

cat > "$WORK/bin/qfail-ssh" <<STUB
#!/bin/sh
case "\$*" in
    *"image inspect"*) exit 255 ;;
esac
exec "$WORK/bin/fake-ssh" "\$@"
STUB
cat > "$WORK/bin/qfail-docker" <<STUB
#!/bin/sh
if [ "\$1" = image ] && [ "\$2" = inspect ] && [ ! -e "$WORK/query-failed" ]; then
    touch "$WORK/query-failed"
    echo "Cannot connect to the Docker daemon" >&2
    exit 1
fi
exec "$WORK/qpkg/bin/docker" "\$@"
STUB
chmod +x "$WORK/bin/qfail-ssh" "$WORK/bin/qfail-docker"
for failure in ssh docker; do
    ssh_cmd="$WORK/bin/fake-ssh"
    docker_cmd="$WORK/qpkg/bin/docker"
    if [ "$failure" = ssh ]; then
        ssh_cmd="$WORK/bin/qfail-ssh"
    else
        docker_cmd="$WORK/bin/qfail-docker"
    fi
    reset_nas
    SSH="$ssh_cmd" DOCKER="$docker_cmd" bash ../stage-image.sh --nas nas -y "$WORK/locks/one.lock" >/dev/null 2>&1; rc=$?
    check "stage 查詢 ID 遇到 $failure 錯誤時失敗" yes "$([ "$rc" -ne 0 ] && echo yes || echo no)"
    check "stage 查詢 ID 遇到 $failure 錯誤時不拉也不 load" "0 0" "$(count pull "$WORK/local.log") $(count load "$WORK/nas.log")"

    reset_nas
    rm -f "$WORK/query-failed"
    echo "$I1" > "$WORK/nas/$(key "$R1")"
    echo "$I1" > "$WORK/nas/$(key "$R1-staged")"
    SSH="$ssh_cmd" DOCKER="$docker_cmd" bash ../stage-image.sh remove --nas nas -y "$WORK/locks/one.lock" >/dev/null 2>&1; rc=$?
    check "remove 查詢 ID 遇到 $failure 錯誤時失敗" yes "$([ "$rc" -ne 0 ] && echo yes || echo no)"
    check "remove 查詢 ID 遇到 $failure 錯誤時不 tag 也不 rmi" "0 0" "$(count 'tag ' "$WORK/nas.log") $(count 'rmi ' "$WORK/nas.log")"
done

cat > "$WORK/bin/stop-ssh" <<STUB
#!/bin/sh
case "\$*" in
    *"\$STOP_AT"*) exit 1 ;;
esac
exec "$WORK/bin/fake-ssh" "\$@"
STUB
chmod +x "$WORK/bin/stop-ssh"
printf '%s %s %s\n' "$R1" "$D2" "$I2" > "$WORK/locks/up.lock"

reset_nas
echo "$R1-staged" > "$WORK/nas-fail-tag"
rc=0; stage --nas nas -y "$WORK/locks/one.lock" >/dev/null 2>&1 || rc=$?
rm -f "$WORK/nas-fail-tag"
check "首次 stage 在寫入標記時中斷" "yes none" "$([ "$rc" -ne 0 ] && echo yes || echo no) $(nas_id "$R1-staged")"
stage --nas nas -y "$WORK/locks/up.lock" >/dev/null 2>&1
check "首次 stage 在打標記前中斷後升級，不把自己搬入的映像當原有映像備份" none "$(nas_id "$R1-before-stage")"

reset_nas
echo "$old" > "$WORK/nas/$(key "$R1")"
stage --nas nas -y "$WORK/locks/one.lock" >/dev/null
STOP_AT="rmi $(printf %q "$R1-before-stage")" SSH="$WORK/bin/stop-ssh" bash ../stage-image.sh remove --nas nas -y "$WORK/locks/one.lock" >/dev/null 2>&1
check "remove 刪備份前中斷時已清掉標記，原 tag 是舊映像" "none $old" "$(nas_id "$R1-staged") $(nas_id "$R1")"

reset_nas
stage --nas nas -y "$WORK/locks/one.lock" >/dev/null
check "stage 不在管理電腦上新增標記 tag" no "$(grep -q -- '-staged' "$WORK/local.log" && echo yes || echo no)"

D3="sha256:$(printf '3%.0s' $(seq 64))"
I3="sha256:$(printf 'e%.0s' $(seq 64))"
registry_add "$D3" "$I3"
printf '%s %s %s\n' "$R1" "$D3" "$I3" > "$WORK/locks/third.lock"

reset_nas
echo "$R1" > "$WORK/nas-fail-tag"
stage --nas nas -y "$WORK/locks/one.lock" >/dev/null 2>&1 || true
rm -f "$WORK/nas-fail-tag"
echo "$old" > "$WORK/nas/$(key "$R1")"
stage --nas nas -y "$WORK/locks/up.lock" >/dev/null
check "首次設定正式 tag 失敗後，升級前備份外部部署的映像" "$old" "$(nas_id "$R1-before-stage")"
stage remove --nas nas -y "$WORK/locks/up.lock" >/dev/null
check "remove 還原外部部署的映像" "$old" "$(nas_id "$R1")"
check "還原外部部署後清掉備份和標記" "none none none" "$(nas_id "$R1-before-stage") $(nas_id "$R1-staged") $(nas_id "$R1-staging")"

reset_nas
echo "$I1" > "$WORK/nas/$(key "$R1")"
echo "$I2" > "$WORK/nas/$(key "$R1-staged")"
stage remove --nas nas -y "$WORK/locks/one.lock" >/dev/null
check "沒有備份且標記 ID 不符時 remove 保留正式 tag" "$I1" "$(nas_id "$R1")"

reset_nas
stage --nas nas -y "$WORK/locks/one.lock" >/dev/null
echo "$R1" > "$WORK/nas-fail-tag"
stage --nas nas -y "$WORK/locks/up.lock" >/dev/null 2>&1 || true
rm -f "$WORK/nas-fail-tag"
stage --nas nas -y "$WORK/locks/up.lock" >/dev/null
check "設定正式 tag 失敗後重試升級，不備份舊版" none "$(nas_id "$R1-before-stage")"
check "重試升級後正式 tag 指向新版" "$I2" "$(nas_id "$R1")"

reset_nas
stage --nas nas -y "$WORK/locks/one.lock" >/dev/null
echo "$R1-staged" > "$WORK/nas-fail-tag"
stage --nas nas -y "$WORK/locks/up.lock" >/dev/null 2>&1 || true
echo "$R1" > "$WORK/nas-fail-tag"
stage --nas nas -y "$WORK/locks/third.lock" >/dev/null 2>&1 || true
rm -f "$WORK/nas-fail-tag"
stage --nas nas -y "$WORK/locks/third.lock" >/dev/null
check "標記和正式 tag 先後失敗，重試時不備份舊版" none "$(nas_id "$R1-before-stage")"
check "兩次中斷後重試，正式 tag 指向第三版" "$I3" "$(nas_id "$R1")"

reset_nas
echo "$old" > "$WORK/nas/$(key "$R1")"
echo "$old" > "$WORK/nas/$(key "$R1-before-stage")"
echo "$I1" > "$WORK/nas/$(key "$R1-staged")"
echo "$I1" > "$WORK/nas/$(key "$R1-staging")"
stage remove --nas nas -y "$WORK/locks/one.lock" >/dev/null
check "正式 tag 和備份 ID 相同但和 lock 不同時 remove 不動任何 tag" "$old $old $I1 $I1" "$(nas_id "$R1") $(nas_id "$R1-before-stage") $(nas_id "$R1-staged") $(nas_id "$R1-staging")"
check "正式 tag 和備份 ID 相同但和 lock 不同時 remove 不執行 tag" 0 "$(count 'tag ' "$WORK/nas.log")"
check "正式 tag 和備份 ID 相同但和 lock 不同時 remove 不執行 rmi" 0 "$(count 'rmi ' "$WORK/nas.log")"

reset_nas
echo "$old" > "$WORK/nas/$(key "$R1")"
echo "$old" > "$WORK/nas/$(key "$R1-staging")"
stage --nas nas -y "$WORK/locks/one.lock" >/dev/null
check "使用者的 -staging 和正式 tag 指向同一映像時 stage 保留 -staging" "$old" "$(nas_id "$R1-staging")"
check "使用者的 -staging 和正式 tag 指向同一映像時 stage 仍備份原映像" "$old" "$(nas_id "$R1-before-stage")"

reset_nas
echo "$old" > "$WORK/nas/$(key "$R1")"
echo "$I2" > "$WORK/nas/$(key "$R1-staging")"
stage --nas nas -y "$WORK/locks/one.lock" >/dev/null
check "使用者的 -staging 指向其他映像時 stage 保留 -staging" "$I2" "$(nas_id "$R1-staging")"

reset_nas
stage --nas nas -y "$WORK/locks/one.lock" >/dev/null
STOP_AT="rmi $(printf %q "$R1-staged")" SSH="$WORK/bin/stop-ssh" bash ../stage-image.sh remove --nas nas -y "$WORK/locks/one.lock" >/dev/null 2>&1 || true
stage remove --nas nas -y "$WORK/locks/one.lock" >/dev/null
check "沒有備份時 remove 刪除正式 tag 後中斷，重跑清掉殘留標記" none "$(nas_id "$R1-staged")"
echo "$I1" > "$WORK/nas/$(key "$R1")"
stage remove --nas nas -y "$WORK/locks/one.lock" >/dev/null
check "清掉殘留標記後再次 remove 保留外部部署的相同 ID 映像" "$I1" "$(nas_id "$R1")"

exit "$FAILED"
