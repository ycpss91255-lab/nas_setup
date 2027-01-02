#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
source tools/test/fake-nas.sh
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

for script in dns/deploy.sh tools/nas-deploy.sh; do
    check "有 $script" yes "$([ -f "$script" ] && echo yes || echo no)"
done
[ "$FAILED" = 0 ] || exit 1

work="$(mktemp -d)"
dir=/share/Container/dns
lock=/share/Container/.dns.deploy-lock
read -r image digest image_id < dns/images.lock
cleanup() {
    if [ -n "${FAKE_NAS:-}" ]; then
        docker rm -fv "$FAKE_NAS-client" "$FAKE_NAS-upstream" "$FAKE_NAS-second" >/dev/null 2>&1 || true
    fi
    fake_nas_stop
    rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP
trap 'echo "not ok  部署測試在第 $LINENO 行中止" >&2' ERR
fake_nas_start "$work" 198.51.100
docker image inspect "$image" >/dev/null 2>&1 || {
    docker pull -q "${image%:*}@$digest" >/dev/null
    docker tag "${image%:*}@$digest" "$image"
}
nas_load "$image"
check "假 NAS 使用 Bash 3.2" 3.2 "$(nas bash -c 'echo "${BASH_VERSION:0:3}"')"
check "一般帳號只能透過 getcfg 找到 docker" 1000:100 "$(nas bash -c '! command -v docker && echo "$(id -u):$(id -g)"')"

cat > "$work/Corefile" <<'UPSTREAM'
. {
    hosts {
        192.0.2.80 example.com
        192.0.2.81 app.office.example.com
        192.0.2.82 www.example.com
    }
}
UPSTREAM
chmod 644 "$work/Corefile"
docker create --name "$FAKE_NAS-upstream" --network "$FAKE_NET" --ip 198.51.100.53 "$image" -conf /Corefile >/dev/null
copy_in "$work/Corefile" "$FAKE_NAS-upstream" /Corefile
docker create --name "$FAKE_NAS-second" --network "$FAKE_NET" --ip 198.51.100.55 "$image" -conf /Corefile >/dev/null
copy_in "$work/Corefile" "$FAKE_NAS-second" /Corefile
docker start "$FAKE_NAS-upstream" "$FAKE_NAS-second" >/dev/null
docker run -d --name "$FAKE_NAS-client" --network "$FAKE_NET" --entrypoint /bin/sh "$FAKE_IMAGE" -c "exec sleep 86400" >/dev/null

cat > "$work/basic" <<EOF2
NAS_IP=$FAKE_IP
DOMAIN=lab.example.com
SUBNET=198.51.100.0/24
UPSTREAM=198.51.100.53
EOF2
sed 's/^UPSTREAM=.*/UPSTREAM=198.51.100.53 198.51.100.55/' "$work/basic" > "$work/full"
cat >> "$work/full" <<'EOF2'
NAS_NAME=store
CORP_DOMAIN=office.example.com
CORP_DNS=198.51.100.53
HOSTS_FILE=/home/nas/hosts
EXTERNAL_NAME=www.example.com
EOF2
printf '%s\n' '198.51.100.21 node.lab.example.com ip.site_lab.node' "$FAKE_IP store.lab.example.com" > "$work/hosts"
sed 's|/24|/16|' "$work/basic" > "$work/subnet"
sed "s/UPSTREAM=.*/UPSTREAM=$FAKE_IP/" "$work/basic" > "$work/loop"
sed 's/NAS_IP=.*/NAS_IP=198.51.100.99/' "$work/basic" > "$work/absent"
sed '/CORP_DNS=/d' "$work/full" > "$work/pair"
printf 'DOMAIN=lab.example.com\n' > "$work/missing"
cp "$work/basic" "$work/unknown"
echo 'BAD=$(touch /tmp/executed)' >> "$work/unknown"
tar cf - dns/deploy.sh dns/*.example dns/compose.yaml dns/images.lock tools/*.sh \
    -C "$work" basic full hosts subnet loop absent pair missing unknown |
    docker exec -i -u nas -w /home/nas "$FAKE_NAS" tar xf -

deploy() { nas /bin/bash dns/deploy.sh "$@"; }
run_case() {
    local title="$1" expected="$2" rc=0 start=$SECONDS
    shift 2
    "$@" </dev/null > "$work/output" 2>&1 || rc=$?
    if [ "$2" = here ]; then echo "here 耗時 $((SECONDS-start)) 秒"; fi
    check "$title" "$expected" "$rc"
    check "$title 的輸出每行不超過 2 KB" 0 "$(LC_ALL=C awk 'length>2048 {n++} END {print n+0}' "$work/output")"
}
mentions() {
    check "輸出提到 $1" yes "$(grep -Ei "$1" "$work/output" >/dev/null && echo yes || echo no)"
}
snapshot() {
    nas bash -ec '
        find /share /data -exec stat -c "%N %i %a %u %g %y %z" {} + | sort
        find /share /data -type f -exec sha256sum {} + | sort
    '
    nas_docker ps -a --no-trunc --format '{{.ID}} {{.Names}} {{.State}}'
    nas_docker image ls --no-trunc -q
}
unchanged() {
    local before
    before="$(snapshot)"
    run_case "$@"
    check "$1 前後檔案與容器相同" yes "$([ "$before" = "$(snapshot)" ] && echo yes || echo no)"
}
dns_id() { nas_docker inspect -f '{{.Id}}' dns; }
query() { docker exec "$FAKE_NAS-client" dig +time=3 +tries=1 +short "@$FAKE_IP" "$@"; }
answers() {
    check "從其他容器正查" 198.51.100.21 "$(query node.lab.example.com)"
    check "從其他容器反查" node.lab.example.com. "$(query -x 198.51.100.21)"
    check "從其他容器查外部名稱" 192.0.2.80 "$(query example.com)"
    check "不存在的名稱回 NXDOMAIN" NXDOMAIN "$(docker exec "$FAKE_NAS-client" dig +time=3 +tries=1 "@$FAKE_IP" nope.lab.example.com | sed -n 's/.*status: \([A-Z]*\),.*/\1/p')"
}

unchanged "首次預覽" 0 deploy plan --conf basic
mentions '建立|新增'
for bad in missing unknown subnet pair loop; do
    unchanged "拒絕錯誤設定 $bad" 2 deploy here --conf "$bad" -y
    if [ "$bad" = missing ]; then
        for key in NAS_IP SUBNET UPSTREAM; do mentions "$key"; done
    fi
done
nas test ! -e /tmp/executed
unchanged "介面上沒有指定位址" 1 deploy here --conf absent -y
nas_root unlink /share/Container
unchanged "共用資料夾不存在" 1 deploy here --conf basic -y
mentions Container
nas_root install -d -o nas /share/Container
unchanged "共用資料夾落在 tmpfs" 1 deploy here --conf basic -y
nas_root rmdir /share/Container
nas_root ln -s /data/Container /share/Container

copy_in "$work/Corefile" "$FAKE_NAS" /opt/occupied
nas_docker run -d --name dns -v /opt/occupied:/Corefile:ro --label com.docker.compose.project.config_files=/data/application/dns/docker-compose.yml \
    "$image" -conf /Corefile >/dev/null
sleep 1
check "網頁管理的同名容器正在執行" true "$(nas_docker inspect -f '{{.State.Running}}' dns)"
managed="$(dns_id)"
unchanged "網頁管理的容器仍可預覽" 0 deploy plan --conf basic
unchanged "網頁管理的容器仍可檢查" 1 deploy check
mentions NG
for action in here remove; do
    unchanged "拒絕對網頁管理的容器執行 $action" 1 deploy "$action" --conf basic -y
    mentions 'Container Station'
    check "網頁管理的容器 ID 不變" "$managed" "$(dns_id)"
done
nas_docker rm -f dns >/dev/null
managed="$(nas_docker create --name dns-dns-1 --label com.docker.compose.project=dns \
    --label com.docker.compose.project.config_files=/data/application/dns/docker-compose.yml "$image")"
for action in here remove; do
    unchanged "拒絕對網頁管理的同專案停止容器執行 $action" 1 deploy "$action" --conf basic -y
    mentions 'Container Station'
    check "同專案容器 ID 不變" "$managed" "$(nas_docker inspect -f '{{.Id}}' dns-dns-1)"
done
nas_docker rm dns-dns-1 >/dev/null

nas_docker run -d --name occupied --network host -v /opt/occupied:/Corefile:ro "$image" -conf /Corefile >/dev/null
sleep 1
nas netstat -lnut | grep -E ':53[[:space:]]' >/dev/null
unchanged "首次部署前檢查 53 埠" 1 deploy here --conf basic -y
mentions 53
nas_docker rm -f occupied >/dev/null

unchanged "設定來源不可並用" 2 deploy here --conf basic --from /home/nas -y
run_case "首次部署，省略公司網域與主機清單" 0 deploy here --conf basic -y
check "預設只有 nas 一筆" "$FAKE_IP nas.lab.example.com" "$(nas awk 'NF {print $1,$2}' "$dir/lab.hosts")"
check "沒有公司網域時只有兩段 bind" 2 "$(nas grep -c 'bind ' "$dir/Corefile")"
check "預設名稱可解析" "$FAKE_IP" "$(query nas.lab.example.com)"
run_case "套用完整設定" 0 deploy here --conf full --replace -y
check "使用固定映像檔" "$image_id" "$(nas_docker inspect -f '{{.Image}}' dns)"
check "使用 dns 專案" dns "$(nas_docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' dns)"
check "資料夾與站點檔權限" "755 644 644 644" "$(nas stat -c %a "$dir" "$dir"/{Corefile,lab.hosts,reverse.db} | paste -sd ' ')"
check "正式 compose.yaml 與 repo 逐位元相同" yes "$(nas cmp -s dns/compose.yaml "$dir/compose.yaml" && echo yes || echo no)"
nas cmp hosts "$dir/lab.hosts"
check "三段 bind 都指向 NAS" "$FAKE_IP $FAKE_IP $FAKE_IP" "$(nas awk '$1=="bind"{print $2}' "$dir/Corefile" | paste -sd ' ')"
nas grep -F 'forward . 198.51.100.53 198.51.100.55' "$dir/Corefile" >/dev/null
check "反查區域兩處一致" 2 "$(nas grep -cF 100.51.198.in-addr.arpa "$dir/Corefile")"
nas grep -F '100.51.198.in-addr.arpa.' "$dir/reverse.db" >/dev/null
nas grep -F 'store.lab.example.com.' "$dir/reverse.db" >/dev/null
check "不殘留範例值" 0 "$(nas grep -Eh '192\.0\.2\.|lab\.internal|corp\.example|2\.0\.192\.in-addr' "$dir"/{Corefile,lab.hosts,reverse.db} | wc -l)"
answers
run_case "含底線別名的主機清單可以預覽" 0 deploy plan --conf full --replace
check "公司名稱" 192.0.2.81 "$(query app.office.example.com)"
unchanged "執行中預覽" 0 deploy plan --conf full
unchanged "執行中檢查" 0 deploy check
mentions ok
unchanged "只給實例名稱" 2 deploy plan --conf basic --instance test-1
unchanged "只給埠號" 2 deploy remove --port 1053 -y
for name in Test a_b a.b -test 123456789012345678901; do
    unchanged "拒絕實例名稱 $name" 2 deploy check --instance "$name" --port 1053
done
for port in 1023 65536 1053x; do
    unchanged "拒絕實例埠 $port" 2 deploy here --conf basic --instance test-1 --port "$port"
done

production_state() { nas_docker inspect -f '{{.Id}} {{.State.StartedAt}}' dns; }
production_files() { nas find "$dir" -type f -exec sha256sum {} + | sort; }
production_unchanged() {
    check "$1 後正式容器 ID 與 StartedAt 不變" "$production" "$(production_state)"
    check "$1 後正式資料夾內容不變" yes "$([ "$files" = "$(production_files)" ] && echo yes || echo no)"
}
instance_port=1053
instance() { bash dns/deploy.sh "$1" --nas nas@127.0.0.1 --instance test-1 --port "$instance_port" "${@:2}"; }
production="$(production_state)"
files="$(production_files)"
unchanged "實例仍須綁定 NAS 介面" 1 instance plan --conf "$work/absent"
unchanged "遠端預覽實例" 0 instance plan --conf "$work/basic"
run_case "遠端部署實例" 0 instance here --conf "$work/basic"
production_unchanged 部署
check "實例專案名稱" dns-test-1 "$(nas_docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' dns-test-1)"
check "實例限制半顆 CPU 與 128 MiB 記憶體" "500000000 134217728" "$(nas_docker inspect -f '{{.HostConfig.NanoCpus}} {{.HostConfig.Memory}}' dns-test-1)"
check "實例獨立回答查詢" "$FAKE_IP" "$(query -p 1053 nas.lab.example.com)"
unchanged "遠端檢查實例" 0 instance check
unchanged "拒絕其他實例占用同一埠" 1 deploy here --instance other --port 1053 --conf basic
mentions 1053
instance_id="$(nas_docker inspect -f '{{.Id}}' dns-test-1)"
run_case "重跑實例" 0 deploy here --instance test-1 --port 1053 --conf basic
check "重跑實例不重建" "$instance_id" "$(nas_docker inspect -f '{{.Id}}' dns-test-1)"
production_unchanged 重跑
run_case "更新實例" 0 deploy here --instance test-1 --port 1053 --conf full --replace
check "實例更新後可用 TCP 查詢" 198.51.100.21 "$(query +tcp -p 1053 node.lab.example.com)"
production_unchanged 更新
instance_port=1054
run_case "只更換實例埠" 0 deploy here --instance test-1 --port "$instance_port" --conf full
check "實例在新埠回答" 198.51.100.21 "$(query -p 1054 node.lab.example.com)"
unchanged "遠端檢查換埠後的實例" 0 instance check
production_unchanged 換埠
run_case "遠端移除實例" 0 instance remove -y
check "移除實例不提醒 DHCP" 0 "$(grep -c DHCP "$work/output" || true)"
check "實例容器已移除" "" "$(nas_docker ps -aq --filter name=^/dns-test-1$)"
check "保留實例資料" yes "$(nas cmp -s hosts "$dir-test-1/lab.hosts" && echo yes || echo no)"
production_unchanged 移除
answers

nas mkdir "$lock"
nas bash -c "echo 1 > $lock/pid"
for action in here remove; do
    unchanged "已有程序持鎖時拒絕 $action" 1 deploy "$action" --conf full -y
done
unchanged "持鎖時仍可預覽" 0 deploy plan --conf full
unchanged "持鎖時仍可檢查" 0 deploy check
nas rm -r "$lock"
id="$(dns_id)"
run_case "重跑部署" 0 deploy here --conf full -y
check "重跑不重建" "$id" "$(dns_id)"

nas bash -c "echo '198.51.100.22 extra.lab.example.com' >> $dir/lab.hosts && cp $dir/lab.hosts edited"
run_case "保留人工修改" 0 deploy here --conf full -y
mentions '保留|不同'
nas cmp edited "$dir/lab.hosts"
run_case "明確要求替換" 0 deploy here --conf full --replace -y
nas cmp hosts "$dir/lab.hosts"
check "同目錄有人工修改版的 600 備份" 600 "$(nas bash -c 'for f in /share/Container/dns/lab.hosts.bak-*; do if cmp -s edited "$f"; then stat -c %a "$f"; fi; done')"
check "部署備份的檔名不會被 set-upstream.sh restore 選到" 0 "$(nas bash -c 'ls /share/Container/dns | grep -c "\.bak-[0-9]" || true')"

nas cp dns/images.lock original.lock
nas sed -i "s/$image_id/sha256:$(printf '%064d' 0)/" dns/images.lock
unchanged "檢查發現映像檔 ID 不符" 1 deploy check
mentions NG
nas mv original.lock dns/images.lock
nas_docker stop dns >/dev/null
unchanged "檢查發現容器停止" 1 deploy check
mentions NG
run_case "重跑啟動已停止的容器" 0 deploy here --conf full -y
nas chmod 600 "$dir/lab.hosts"
unchanged "檢查發現站點檔不可讀" 1 deploy check
mentions NG
nas chmod 644 "$dir/lab.hosts"
nas setfacl -m u:65532:rw "$dir/compose.yaml"
run_case "修正程式檔權限及 ACL" 0 deploy here --conf full -y
check "額外 ACL 已移除" "" "$(nas getfacl -sp "$dir/compose.yaml")"
nas mkdir good
nas cp "$dir"/{Corefile,lab.hosts,reverse.db} good/
for external in lab.example.com node.LAB.example.com office.example.com app.office.example.com; do
    unchanged "拒絕以 $external 驗證上游" 2 deploy here --from good --external-name "$external" -y
    mentions EXTERNAL_NAME
done
nas bash -c "sed 's/^EXTERNAL_NAME=.*/EXTERNAL_NAME=store.lab.example.com/' full > internal"
unchanged "拒絕設定檔中的內部驗證名稱" 2 deploy plan --conf internal
nas cp -r good bad
nas bash -c "echo '999.0.0.1 wrong.lab.example.com' >> bad/lab.hosts"
unchanged "拒絕錯誤主機紀錄" 2 deploy here --from bad --replace -y
mentions '第 *3 *行|lab.hosts:3|行號 *3'
nas cp good/lab.hosts bad/
nas sed -i '1s/100.51.198/101.51.198/' bad/reverse.db
unchanged "拒絕不一致的反查區域" 2 deploy here --from bad --replace -y
nas cp good/reverse.db bad/
nas sed -i '2s/198.51.100.2/198.51.100.99/' bad/Corefile
unchanged "拒絕不一致的 bind" 2 deploy here --from bad --replace -y
nas cp good/Corefile bad/
nas sed -i 's/forward \. 198.51.100.53/forward . 198.51.100.2/' bad/Corefile
unchanged "備份的上游不能指向自己" 2 deploy here --from bad --replace -y
nas sh -c "rm -rf bad; cp -r good bad"
nas sed -i 's/^\. {/. example.net:53 {/' bad/Corefile
unchanged "測試實例的區塊不可自帶埠號" 2 deploy here --instance test-2 --port 1055 --from bad -y
mentions 測試實例
nas sh -c "rm -rf bad; cp -r good bad"
nas sed -i 's/^\. {/. {\n    health :8080/' bad/Corefile
unchanged "測試實例不可啟用會監聽的外掛" 2 deploy here --instance test-2 --port 1055 --from bad -y
mentions 測試實例
id="$(dns_id)"
nas cp good/Corefile bad/
nas sed -i '2a\    unknown_directive' bad/Corefile
run_case "試跑拒絕 CoreDNS 不認得的指令" 2 deploy here --from bad --replace -y
check "指令錯誤不重建" "$id" "$(dns_id)"
nas cp good/Corefile bad/
nas sed -i '/hosts .*lab.hosts/a\        no_reverse' bad/Corefile
run_case "試跑反查失敗" 1 deploy here --from bad --replace -y
check "反查失敗不重建" "$id" "$(dns_id)"
for file in Corefile lab.hosts reverse.db; do nas cmp "good/$file" "$dir/$file"; done
answers
nas cp good/Corefile bad/
nas sed -i 's/198\.51\.100\.5[35]/198.51.100.54/g' bad/Corefile
run_case "試跑時新上游無法回答" 1 deploy here --from bad --replace -y
check "上游失敗不重建" "$id" "$(dns_id)"
mentions 上游
nas cmp good/Corefile "$dir/Corefile"
answers

for kind in link directory; do
    nas mv "$dir/reverse.db" saved
    if [ "$kind" = link ]; then
        nas ln -s /home/nas/saved "$dir/reverse.db"
    else
        nas mkdir "$dir/reverse.db"
    fi
    unchanged "拒絕不安全的目的地 $kind" 1 deploy here --from good --replace -y
    nas cmp saved good/reverse.db
    nas rm -rf "$dir/reverse.db"
    nas mv saved "$dir/reverse.db"
done

nas cp -r good changed
nas bash -c "echo '198.51.100.23 new.lab.example.com' >> changed/lab.hosts"
install_wrapper() {
    nas_root unlink "$FAKE_DOCKER"
    docker exec -i "$FAKE_NAS" sh -c 'cat > /opt/container-station/bin/docker && chmod 755 /opt/container-station/bin/docker' <<'WRAPPER'
#!/bin/sh
case " $* " in
    *" container inspect -f {{.Image}} dns "*)
        if [ -f /share/Container/dns/.deploy-pending ] && [ "$(cat /home/nas/fault)" = verify ] &&
            cmp -s /home/nas/good/lab.hosts /share/Container/dns/lab.hosts; then
            exit 1
        fi ;;
    *" compose "*" up "*)
        if [ "$(cat /home/nas/fault)" = manual ] && grep -q manual /share/Container/dns/lab.hosts; then exit 1; fi
        if cmp -s /home/nas/changed/lab.hosts /share/Container/dns/lab.hosts; then
            case "$(cat /home/nas/fault)" in
                kill) kill -KILL "$(cat /home/nas/deploy.pid)" ;;
                ssh)
                    /opt/docker rm -f dns || exit 1
                    touch /share/Container/rebuilding
                    sleep 5 ;;
            esac
            exit 1
        fi ;;
esac
exec /opt/docker "$@"
WRAPPER
}
interrupt_up() {
    local id rc=0 start=$SECONDS
    id="$(dns_id)"
    nas bash -c 'echo kill > fault; echo $$ > deploy.pid; exec bash dns/deploy.sh here --from changed --replace -y' >"$work/interrupt" 2>&1 || rc=$?
    echo "here 耗時 $((SECONDS-start)) 秒"
    check "在上傳後、啟動前中斷" 137 "$rc"
    nas cmp changed/lab.hosts "$dir/lab.hosts"
    nas test -f "$dir/.deploy-pending"
    check "中斷時仍是舊容器" "$id" "$(dns_id)"
    check "快照權限" 700 "$(nas stat -c %a "$dir/.deploy-old")"
    check "快照內容權限" 600 "$(nas find "$dir/.deploy-old" -type f -exec stat -c %a {} + | sort -u)"
    nas cmp good/lab.hosts "$dir/.deploy-old/lab.hosts"
}
finished() {
    for path in "$dir/.deploy-pending" "$dir/.deploy-old" "$lock"; do
        check "已清除 $path" yes "$(nas test ! -e "$path" && echo yes || echo no)"
    done
}
install_wrapper
nas rm "$dir/compose.yaml"
nas chmod 604 "$dir/lab.hosts"
interrupt_up
nas bash -c 'echo fail > fault'
run_case "中斷後重跑啟動失敗還原最初版本" 1 deploy here --from changed --replace -y
for file in Corefile lab.hosts reverse.db; do nas cmp "good/$file" "$dir/$file"; done
nas cmp dns/compose.yaml "$dir/compose.yaml"
check "還原原始權限" 604 "$(nas stat -c %a "$dir/lab.hosts")"
answers
finished
nas chmod 644 "$dir/lab.hosts"
interrupt_up
nas bash -c "echo manual > fault; echo '198.51.100.24 manual.lab.example.com' >> '$dir/lab.hosts'"
run_case "中斷後有人改過主機清單，重跑失敗時先備份" 1 deploy here --from changed -y
nas cmp good/lab.hosts "$dir/lab.hosts"
backup="$(nas bash -c "grep -l manual '$dir'/lab.hosts.bak-*")"
check "人工修改的備份權限" 600 "$(nas stat -c %a "$backup")"
mentions "$backup"
answers
finished
nas bash -c 'echo verify > fault'
run_case "還原後無法驗證映像檔時保留快照" 1 deploy here --from changed --replace -y
mentions 還原失敗
nas test -f "$dir/.deploy-pending"
nas cmp good/lab.hosts "$dir/.deploy-old/lab.hosts"
nas bash -c 'echo fail > fault'
run_case "還原驗證失敗後可重跑原版" 0 deploy here --from good -y
finished
answers
id="$(dns_id)"
interrupt_up
nas_root ln -sf /opt/docker "$FAKE_DOCKER"
run_case "重跑完成中斷的部署" 0 deploy here --from changed -y
check "有標記就重建容器" yes "$([ "$id" != "$(dns_id)" ] && echo yes || echo no)"
finished
check "新紀錄生效" 198.51.100.23 "$(query new.lab.example.com)"

unchanged "非互動移除需要 -y" 1 deploy remove
mentions DHCP
nas mkdir "$dir/.deploy-old"
nas touch "$dir/.deploy-pending" "$dir/.deploy-old/saved"
for round in 1 2; do
    run_case "第 $round 次移除" 0 deploy remove -y
    mentions DHCP
    mentions "$dir"
    finished
    check "容器已移除" "" "$(nas_docker ps -aq --filter name=^/dns$)"
    check "專案網路已移除" "" "$(nas_docker network ls -q --filter label=com.docker.compose.project=dns)"
    for file in Corefile lab.hosts reverse.db; do nas cmp "changed/$file" "$dir/$file"; done
    nas cmp dns/compose.yaml "$dir/compose.yaml"
done

nas mv "$dir" previous
run_case "第一次部署上游失敗" 1 deploy here --from bad -y
check "初次失敗沒有執行中的容器" "" "$(nas_docker ps -q --filter name=^/dns$)"
nas cmp bad/Corefile "$dir/Corefile"
nas mv "$dir" failed

mkdir "$work/restore"
for file in Corefile lab.hosts reverse.db; do nas cat "good/$file" > "$work/restore/$file"; done
openssl rand -hex 24 > "$work/secret"
chmod 600 "$work/restore/Corefile" "$work/secret"
printf '\n# %s\n' "$(cat "$work/secret")" >> "$work/restore/Corefile"
temporaries() { nas_root find /tmp /var/tmp /home/nas -mindepth 1 | sort; }
remote_deploy() {
    local pid rc=0
    bash dns/deploy.sh here --nas nas@127.0.0.1 --from "$work/restore" --replace -y &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        if { ps -eww -o args=; nas_root ps -eww -o args=; } | grep -Ff "$work/secret" >/dev/null; then
            touch "$work/leak"
        fi
        sleep 0.1
    done
    wait "$pid" || rc=$?
    return "$rc"
}
before="$(temporaries)"
run_case "經 sshd 從備份部署" 0 remote_deploy here
check "程序參數沒有測試密碼" no "$([ -e "$work/leak" ] && echo yes || echo no)"
check "輸出沒有測試密碼" 0 "$(grep -Fc -f "$work/secret" "$work/output" || true)"
check "密碼所在的備份確實傳到 NAS" yes "$(nas cat "$dir/Corefile" | cmp -s - "$work/restore/Corefile" && echo yes || echo no)"
check "SSH 成功後已清除暫存" yes "$([ "$before" = "$(temporaries)" ] && echo yes || echo no)"
answers
install_wrapper
nas bash -c 'echo ssh > fault'
nas cat changed/lab.hosts > "$work/restore/lab.hosts"
cat > "$work/ssh" <<'SSH_WRAPPER'
#!/bin/sh
echo $$ > "$0.pid"
exec ssh "$@"
SSH_WRAPPER
chmod 700 "$work/ssh"
disconnect() {
    local pid rc=0 deadline=$((SECONDS+60))
    SSH="$work/ssh ${SSH#ssh }" bash dns/deploy.sh here --nas nas@127.0.0.1 --from "$work/restore" --replace -y &
    pid=$!
    while ! nas test -e /share/Container/rebuilding; do
        if [ "$SECONDS" -ge "$deadline" ] || ! kill -0 "$pid" 2>/dev/null; then
            wait "$pid" || true
            return 2
        fi
        sleep 0.2
    done
    kill -KILL "$(cat "$work/ssh.pid")" || return 2
    wait "$pid" || rc=$?
    return "$rc"
}
before="$(temporaries)"
run_case "重建途中中斷管理端 SSH" 1 disconnect here
deadline=$((SECONDS+60))
while nas test -d "$lock" || [ "$before" != "$(temporaries)" ]; do
    [ "$SECONDS" -lt "$deadline" ] || break
    sleep 1
done
nas_root ln -sf /opt/docker "$FAKE_DOCKER"
finished
check "SSH 斷線後已清除暫存" yes "$([ "$before" = "$(temporaries)" ] && echo yes || echo no)"
nas cat "$dir/Corefile" | cmp -s - "$work/restore/Corefile"
for file in lab.hosts reverse.db; do nas cmp "good/$file" "$dir/$file"; done
answers
nas cat good/lab.hosts > "$work/restore/lab.hosts"
sed -i 's/198\.51\.100\.5[35]/198.51.100.54/g' "$work/restore/Corefile"
run_case "SSH 部署失敗" 1 remote_deploy here
check "部署失敗時程序參數沒有測試密碼" no "$([ -e "$work/leak" ] && echo yes || echo no)"
mentions 上游
check "SSH 失敗後已清除暫存" yes "$([ "$before" = "$(temporaries)" ] && echo yes || echo no)"
check "失敗時也不洩漏密碼" 0 "$(grep -Fc -f "$work/secret" "$work/output" || true)"
answers
exit "$FAILED"
