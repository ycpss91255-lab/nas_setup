#!/usr/bin/env bats

setup() {
    unset SCENARIO GPU_URL REAL_SETUP FAKE_HOSTGROUPS
    FAKE="$(mktemp -d)"
    export FAKE ADD_NODE_POLL=0
    export ADD_HOST_CONF="$FAKE/add-host.conf"
    export PATH="$FAKE/bin:$PATH"
    script="$BATS_TEST_DIRNAME/../zabbix/add-node.sh"
    nas="$FAKE/nas"
    nodes="$nas/nodes.yml"
    events="$FAKE/events"
    lock="$FAKE/remote-tmp/add-node.lock"
    mkdir -p "$FAKE/remote" "$FAKE/remote-tmp" "$FAKE/bin" "$FAKE/recycle" "$nas/secrets"
    install -m 755 "$BATS_TEST_DIRNAME/add-node-fake-nas.py" "$FAKE/bin/ssh"
    for tool in curl docker mkdir rmdir; do
        ln -s "$FAKE/bin/ssh" "$FAKE/remote/$tool"
    done
    install -m 755 "$BATS_TEST_DIRNAME/add-node-fake-curl.sh" "$FAKE/bin/curl"
    printf 'NAS_SSH=nas.lab.example\nNAS_USER=owner\nDOMAIN=lab.example\n' > "$ADD_HOST_CONF"
    echo 'sampleNas+Pass?' > "$FAKE/password"
    chmod 600 "$FAKE/password"
    echo 'sampleAdminPass' > "$nas/secrets/admin_password"
    printf 'team grp-a,grp-b -\nops grp-s super\n' > "$nas/access"
    printf "# 範例\n- targets: ['node-1.lab.example:9100']\n  labels: {host: node-1}\n" > "$nodes"
    cp "$nodes" "$FAKE/original"
    echo node-1 > "$FAKE/hosts"
    echo '{"node-1":["node-1.lab.example:9100",{"host":"node-1"}]}' > "$FAKE/settings.json"
    touch "$events" "$FAKE/argv"
}

teardown() {
    rm -rf "$FAKE"
}

node() {
    local action="$1"
    shift
    bash "$script" "$action" --password-file "$FAKE/password" "$@" </dev/null
}

add() { node add --host box-01 --wait 3 "$@"; }

count_event() { grep -Fxc "$1" "$events" || true; }

no_backup() {
    [ -z "$(find "$nas" "$FAKE/recycle" -name '*.bak-add-node-*' -print)" ]
}

read_only() {
    cmp "$FAKE/original" "$nodes"
    [ "$(grep -Ec '^(start|upload |delete |host\.delete$)' "$events" || true)" -eq 0 ]
    no_backup
}

reject() {
    run "$@"
    [ "$status" -ne 0 ]
    [ "$status" -lt 126 ]
    read_only
}

expected_add() {
    cp "$FAKE/original" "$FAKE/expected"
    printf -- "- targets: ['box-01.lab.example:9100']\n  labels: {host: box-01%s}\n" "$1" >> "$FAKE/expected"
    cmp "$FAKE/expected" "$nodes"
}

@test "中文說明與參數檢查" {
    run bash "$script" --help
    [ "$status" -eq 0 ]
    [[ "$output" == *主機* && "$output" != *--otp* ]]
    reject add --unknown
    reject node add
    reject add --access team --groups grp-a
    reject add --host box-02 --target 192.0.2.45:9100
    reject add --otp 123456
    [ ! -s "$events" ]
}

@test "新增只在檔尾補換行與兩行設定，執行一次 setup 並檢查及登出" {
    truncate -s -1 "$nodes"
    run add --gpu nvidia --access team
    [ "$status" -eq 0 ]
    expected_add ', gpu: nvidia, access: team'
    [ "$(count_event start)" -eq 1 ]
    [ "$(count_event 'upload nodes.yml')" -eq 1 ]
    locked_changes
    grep -q '^upload nodes.yml.bak-add-node-' "$events"
    grep -q '^delete nodes.yml.bak-add-node-' "$events"
    grep -qx uptime "$events"
    grep -qx trigger.get "$events"
    [[ "$output" == *OK* ]]
    grep -qx logout "$events"
    grep -qx user.logout "$events"
    no_backup
}

@test "相同主機只做 check，不上傳也不跑 setup" {
    run node add --host node-1 --wait 1
    [ "$status" -eq 0 ]
    [[ "$output" == *不需要修改* ]]
    locked_changes 1
    grep -qx uptime "$events"
    grep -qx trigger.get "$events"
    read_only
}

@test "主流程成功但 NAS 登出失敗時結束碼非零並關閉 ssh 連線" {
    touch "$FAKE/fail-logout"
    run node add --host node-1 --wait 1
    [ "$status" -ne 0 ]
    [[ "$output" == *不需要修改* ]]
    [[ "$output" == *"NAS 登出失敗"* ]]
    [ "$(count_event logout-failed)" -eq 1 ]
    grep -q -- '-O exit' "$FAKE/argv"
}

@test "Zabbix 登出回應異常時仍登出 NAS、關閉 ssh 連線且結束碼非零" {
    touch "$FAKE/fail-zbx-logout"
    run node add --host node-1 --wait 1
    [ "$status" -ne 0 ]
    [[ "$output" == *"Zabbix 登出失敗"* ]]
    [ "$(count_event zbx-logout-broken)" -eq 1 ]
    [ "$(count_event logout)" -eq 1 ]
    grep -q -- '-O exit' "$FAKE/argv"
}

@test "連續新增兩次不重複寫入" {
    run add
    [ "$status" -eq 0 ]
    expected_add ''
    cp "$nodes" "$FAKE/original"
    : > "$events"
    run add
    [ "$status" -eq 0 ]
    read_only
}

@test "同名不同內容時整批停止" {
    reject add --host node-1 --gpu jetson
    [[ "$output" == *node-1* && "$output" == *jetson* ]]
}

@test "只有 nodes.yml 有主機時只跑 setup，不備份也不上傳" {
    : > "$FAKE/hosts"
    run node add --host node-1 --wait 3
    [ "$status" -eq 0 ]
    locked_changes
    [ "$(count_event start)" -eq 1 ]
    grep -qx node-1 "$FAKE/hosts"
    [ "$(grep -c '^upload ' "$events" || true)" -eq 0 ]
    cmp "$FAKE/original" "$nodes"
    no_backup
}

@test "setup 結束碼非零、有錯誤行或缺少 setup done 時還原並永久刪除備份" {
    for scenario in nonzero error no-done; do
        export SCENARIO="$scenario"
        : > "$events"
        echo node-1 > "$FAKE/hosts"
        run add
        [ "$status" -ne 0 ]
        [ "$(count_event start)" -eq 1 ]
        locked_changes
        awk '/^start$/ {started=1} started && /^download nodes.yml$/ {seen=1}
             started && /^upload nodes.yml$/ {exit} END {exit !seen}' "$events"
        [ "$(count_event 'upload nodes.yml')" -eq 2 ]
        cmp "$FAKE/original" "$nodes"
        grep -q '^delete nodes.yml.bak-add-node-' "$events"
        grep -qx user.logout "$events"
        grep -qx logout "$events"
        no_backup
    done
}

@test "上傳讀回不符但重讀仍是本次內容時才還原，不啟動 setup" {
    export SCENARIO=bad-read
    run add
    [ "$status" -ne 0 ]
    locked_changes
    awk '/^upload nodes.yml$/ {writes++} writes == 1 && /^download nodes.yml$/ {reads++}
         END {exit !(writes == 2 && reads >= 2)}' "$events"
    [ "$(count_event start)" -eq 0 ]
    cmp "$FAKE/original" "$nodes"
    no_backup
}

@test "setup 執行中或有人同時修改時停止" {
    export SCENARIO=running
    reject add
    grep -qx inspect "$events"
    [ ! -e "$lock" ]
    : > "$events"
    export SCENARIO=changed
    reject add
    [ "$(count_event 'download nodes.yml')" -ge 2 ]
    locked_changes
}

@test "兩台共用一次 QTS 登入與一次 setup" {
    run add --host box-02
    [ "$status" -eq 0 ]
    [ "$(count_event login)" -eq 1 ]
    [ "$(count_event start)" -eq 1 ]
    grep -qx box-01 "$FAKE/hosts"
    grep -qx box-02 "$FAKE/hosts"
    no_backup
}

@test "兩行都有交集且正規式不符時依 access 檔順序標記 a+b" {
    printf 'a grp-a -\nb grp-b node-.*\nops grp-s super\n' > "$nas/access"
    export FAKE_HOSTGROUPS="Nodes/a Nodes/b"
    run add --groups grp-b,grp-a
    [ "$status" -eq 0 ]
    expected_add ', access: a+b'
    [[ "$output" == *"OK   box-01 Zabbix 範圍和登入群組一致"* ]]
}

@test "兩行都有交集且正規式符合時只標記短橫線那行" {
    export FAKE_HOSTGROUPS="Nodes/team Nodes/match"
    echo 'match grp-b box-.*' >> "$nas/access"
    run add --groups grp-c,grp-b
    [ "$status" -eq 0 ]
    expected_add ', access: team'
}

@test "群組逐項去掉前後空白並略過空項，仍能以第二個群組選出 access" {
    echo 'other grp-d, -' >> "$nas/access"
    run add --groups $'grp-c, \tgrp-b \t, ,,,'
    [ "$status" -eq 0 ]
    expected_add ', access: team'
}

@test "正規式完整符合主機時不加 access" {
    printf 'match grp-c box-.*\nother grp-d node-.*\n' >> "$nas/access"
    export FAKE_HOSTGROUPS=Nodes/match
    run add --groups grp-c
    [ "$status" -eq 0 ]
    expected_add ''
}

@test "正規式只符合前綴時改用群組交集指定 access" {
    echo 'other grp-d box' >> "$nas/access"
    export FAKE_HOSTGROUPS=Nodes/other
    run add --groups grp-d
    [ "$status" -eq 0 ]
    expected_add ', access: other'
}

@test "只有 super 群組符合時警告且不加 access" {
    export FAKE_HOSTGROUPS=Nodes/unassigned
    run add --groups grp-s
    [ "$status" -eq 0 ]
    [[ "$output" == *"這台只有 Super admin 看得到"* ]]
    expected_add ''
}

@test "短橫線與正規式各有多行交集時標記所有未涵蓋的行" {
    printf 'other grp-a -\na grp-c node-.*\nb grp-c node-.*\n' >> "$nas/access"
    export FAKE_HOSTGROUPS="Nodes/team Nodes/other Nodes/a Nodes/b"
    run add --groups grp-a,grp-c
    [ "$status" -eq 0 ]
    expected_add ', access: team+other+a+b'
}

@test "無交集的正規式符合主機時指出規則並停止，不改檔也不跑 setup" {
    echo 'other grp-c box-.*' >> "$nas/access"
    reject add --groups grp-a
    [[ "$output" == *other* && "$output" == *登入* && "$output" == *正規式* ]]
}

@test "正規式含 # 時和 zabbix-setup 一樣整段比對，不讓沒有交集的群組看到" {
    echo 'other grp-c node-9#|box-.*' >> "$nas/access"
    reject add --groups grp-a
    [[ "$output" == *other* && "$output" == *正規式* ]]
}

@test "已有多個 access 標籤時重跑 add 不修改，remove 刪除整筆" {
    echo 'other grp-c -' >> "$nas/access"
    export FAKE_HOSTGROUPS="Nodes/team Nodes/other"
    run add --groups grp-a,grp-c
    [ "$status" -eq 0 ]
    expected_add ', access: team+other'
    run add --groups grp-a,grp-c
    [ "$status" -eq 0 ]
    [[ "$output" == *不需要修改* ]]
    [ "$(count_event start)" -eq 1 ]
    run node remove --host box-01 --yes
    [ "$status" -eq 0 ]
    cmp "$FAKE/original" "$nodes"
}

@test "check --groups 範圍一致時回報 OK，忽略 super 和未列入 access 的群組" {
    export FAKE_HOSTGROUPS="Nodes/team Nodes/ops Nodes/extra"
    run node check --host node-1 --groups grp-a
    [ "$status" -eq 0 ]
    [[ "$output" == *"OK   node-1 Zabbix 範圍和登入群組一致"* ]]
    grep -qx 'download access' "$events"
    read_only
}

@test "check --groups 少一個群組時回報 NG 並列出少了的名稱" {
    echo 'other grp-c -' >> "$nas/access"
    reject node check --host node-1 --groups grp-a,grp-c
    [[ "$output" == *"NG   node-1 Zabbix 範圍和登入群組不一致"* ]]
    grep -E '少了.*other' <<< "$output"
}

@test "check --groups 沒有交集卻多一個群組時回報 NG 並列出多了的名稱" {
    reject node check --host node-1 --groups grp-c
    [[ "$output" == *"NG   node-1 Zabbix 範圍和登入群組不一致"* ]]
    grep -E '多了.*team' <<< "$output"
}

@test "拒絕不存在或 super 的 access" {
    reject add --access missing
    reject add --access ops
}

@test "GPU 自動探測在 9835 成功就選 nvidia" {
    export GPU_URL=http://box-01.lab.example:9835/metrics
    run add --gpu auto
    [ "$status" -eq 0 ]
    expected_add ', gpu: nvidia'
    [ "$(cat "$FAKE/probes")" = "$GPU_URL" ]
}

@test "GPU 自動探測依序試 9835 和 9101 後選 jetson" {
    export GPU_URL=http://box-01.lab.example:9101/metrics
    run add --gpu auto
    [ "$status" -eq 0 ]
    expected_add ', gpu: jetson'
    [ "$(head -1 "$FAKE/probes")" = "${GPU_URL/9101/9835}" ]
    [ "$(tail -1 "$FAKE/probes")" = "$GPU_URL" ]
}

@test "GPU 兩個埠都沒回應時不修改" {
    reject add --gpu auto --target 192.0.2.45:9100
    grep -qxF http://192.0.2.45:9835/metrics "$FAKE/probes"
    grep -qxF http://192.0.2.45:9101/metrics "$FAKE/probes"
}

@test "check 全部通過時列出目標與群組且只讀" {
    mkdir "$lock"
    run node check --host node-1
    [ "$status" -eq 0 ]
    [ -d "$lock" ]
    [ "$(grep -Ec '^(mkdir|rmdir) /tmp/add-node\.lock$' "$FAKE/argv" || true)" -eq 0 ]
    [[ "$output" == *OK* && "$output" != *NG* ]]
    [[ "$output" == *node-1.lab.example:9100* && "$output" == *Nodes/team* ]]
    grep -qx trigger.get "$events"
    grep -qx uptime "$events"
    read_only
}

check_ng() {
    run node check --host node-1
    [ "$status" -eq 1 ]
    [[ "$output" == *NG* ]]
    read_only
}

@test "check 在 Zabbix 缺少主機時回報 NG" {
    : > "$FAKE/hosts"
    check_ng
}

@test "check 在主機停用、資料過舊、缺少下線觸發器或觸發器停用時回報 NG" {
    for scenario in disabled stale no-trigger trigger-off; do
        export SCENARIO="$scenario"
        check_ng
    done
}

@test "check 在 GPU 只有 exporter 原始資料新鮮時回報 NG" {
    sed -i 's/node-1}/node-1, gpu: nvidia}/' "$nodes"
    cp "$nodes" "$FAKE/original"
    export SCENARIO=gpu-stale
    check_ng
}

@test "兩種兩步驟驗證要求都直接停止，不提供 --otp" {
    for scenario in need_2sv need_2_step_verification; do
        export SCENARIO="$scenario"
        : > "$events"
        reject add
        [[ "$output" == *兩步驟* && "$output" != *--otp* ]]
        [ "$(cat "$events")" = login ]
    done
}

@test "密碼錯誤或非管理員時停止" {
    export SCENARIO=bad-password
    reject add
    export SCENARIO=nonadmin
    reject add
    [ "$(count_event login)" -eq 2 ]
    [ "$(count_event 'download nodes.yml')" -eq 0 ]
}

@test "密碼與工作階段憑證不出現在 ssh 或 curl 命令列" {
    chmod 400 "$FAKE/password"
    export GPU_URL=http://box-01.lab.example:9835/metrics
    run add --gpu auto
    [ "$status" -eq 0 ]
    grep -q '^ssh ' "$FAKE/argv"
    grep -q '^curl .*metrics' "$FAKE/argv"
    grep -Eq '^curl (.* )?-K ' "$FAKE/argv"
    grep -qx 'docker start -a zabbix-setup' "$FAKE/argv"
    for secret in "$(cat "$FAKE/password")" "$(tr -d '\n' < "$FAKE/password" | base64 -w0)" \
                  "$(cat "$nas/secrets/admin_password")" sampleQtsSession sampleZabbixSession; do
        [[ "$(cat "$FAKE/argv")" != *"$secret"* ]]
    done
}

@test "密碼檔權限不符時禁止登入" {
    chmod 640 "$FAKE/password"
    reject add
    [ ! -s "$events" ]
}

@test "remove 只刪指定兩行與 Zabbix 主機，不跑 setup 也不留備份" {
    printf -- "- targets: ['box-01.lab.example:9100']\n  labels: {host: box-01}\n" >> "$nodes"
    echo '# 結尾' | tee -a "$nodes" >> "$FAKE/original"
    echo box-01 >> "$FAKE/hosts"
    run node remove --host box-01 --yes
    [ "$status" -eq 0 ]
    cmp "$FAKE/original" "$nodes"
    [ "$(cat "$FAKE/hosts")" = node-1 ]
    locked_changes
    [ "$(count_event host.delete)" -eq 1 ]
    [ "$(count_event start)" -eq 0 ]
    grep -q '^delete nodes.yml.bak-add-node-' "$events"
    no_backup
}

@test "remove 沒有終端機也沒給 --yes 時停止" {
    reject node remove --host node-1
    [ "$(cat "$FAKE/hosts")" = node-1 ]
}

@test "remove 兩邊都沒有主機時不用改" {
    run node remove --host box-01 --yes
    [ "$status" -eq 0 ]
    [[ "$output" == *不用改* ]]
    locked_changes 1
    read_only
}

@test "只有 Zabbix 有主機時 remove 持鎖到 host.delete 完成才解鎖" {
    echo box-01 >> "$FAKE/hosts"
    run node remove --host box-01 --yes
    [ "$status" -eq 0 ]
    [ "$(count_event host.delete)" -eq 1 ]
    [ "$(cat "$FAKE/hosts")" = node-1 ]
    cmp "$FAKE/original" "$nodes"
    locked_changes 1
}

@test "新增後前兩次資料過舊，重試到資料更新才成功" {
    export SCENARIO=retry
    run node add --host box-01 --wait 5
    [ "$status" -eq 0 ]
    [ "$(count_event uptime)" -ge 3 ]
    locked_changes
    [ "$(count_event start)" -eq 1 ]
    no_backup
}

@test "add 與 remove 遇到同名多行設定都停止" {
    printf -- "- targets:\n    - 'node-1.lab.example:9100'\n  labels:\n    host: node-1\n" > "$nodes"
    cp "$nodes" "$FAKE/original"
    reject node add --host node-1 --wait 1
    reject node remove --host node-1 --yes
}

@test "新增後等資料逾時回報 NG，保留新設定" {
    export SCENARIO=stale
    run node add --host box-01 --wait 1
    [ "$status" -ne 0 ]
    locked_changes
    [[ "$output" == *NG* ]]
    expected_add ''
    [ "$(count_event start)" -eq 1 ]
    no_backup
}

@test "get_list 分頁後仍有備份時重試刪除並確認" {
    touch "$nas"/entry-{001..501}
    export SCENARIO=retry-delete
    run add
    [ "$status" -eq 0 ]
    expected_add ''
    grep -Eq '^get_list 0 [1-9][0-9]* [1-9][0-9]*$' "$events"
    [ "$(grep -c '^delete nodes.yml.bak-add-node-' "$events")" -ge 2 ]
    no_backup
}

@test "下載 nodes.yml 時 sid 失效回 HTTP 200 錯誤 JSON，停止且不上傳" {
    export SCENARIO=expired
    reject add
    grep -qx 'download nodes.yml' "$events"
    [ "$(count_event user.login)" -eq 0 ]
}

@test "下載 nodes.yml 回 HTTP 302 時停止且不上傳" {
    export SCENARIO=redirect
    reject add
    grep -qx 'HTTP 302' "$events"
    [ "$(count_event user.login)" -eq 0 ]
}

@test "下載不存在的 nodes.yml 回 HTTP 404 時停止且不建立檔案" {
    rm "$nodes"
    run add
    [ "$status" -ne 0 ]
    grep -qx 'HTTP 404' "$events"
    [ ! -e "$nodes" ]
    [ "$(grep -Ec '^(upload |start$)' "$events" || true)" -eq 0 ]
    no_backup
}

@test "setup 建立主機後失敗，還原後重試即使沒有主機異動紀錄也成功" {
    export SCENARIO=nonzero
    run add
    [ "$status" -ne 0 ]
    grep -qx 'host created: box-01' "$events"
    grep -qx box-01 "$FAKE/hosts"
    cmp "$FAKE/original" "$nodes"
    no_backup
    unset SCENARIO
    : > "$events"
    run add
    [ "$status" -eq 0 ]
    [ "$(count_event start)" -eq 1 ]
    [ "$(grep -c '^host ' "$events" || true)" -eq 0 ]
    awk '/^start$/ {started=1} started && /^host\.get$/ {seen=1} /^delete / {exit} END {exit !seen}' "$events"
    expected_add ''
    no_backup
}

@test "setup 印出建立與完成紀錄但 host.get 少一台時還原整批" {
    export SCENARIO=missing-host
    run add --host box-02
    [ "$status" -ne 0 ]
    grep -qx 'host created: box-02' "$events"
    awk '/^start$/ {started=1} started && /^host\.get$/ {seen=1} END {exit !seen}' "$events"
    cmp "$FAKE/original" "$nodes"
    no_backup
}

@test "check 不把 target 裡的 gpu 當成 GPU 標籤" {
    sed -i 's/node-1.lab.example:9100/node-1.gpu.lab.example:9100/' "$nodes"
    cp "$nodes" "$FAKE/original"
    export SCENARIO=gpu-stale
    run node check --host node-1
    [ "$status" -eq 0 ]
    [[ "$output" != *"GPU 資料"* ]]
    grep -qx uptime "$events"
    read_only
}

@test "check 不把行尾註解裡的 gpu 當成 GPU 標籤" {
    sed -i 's/node-1}/node-1} # gpu: nvidia/' "$nodes"
    cp "$nodes" "$FAKE/original"
    export SCENARIO=gpu-stale
    run node check --host node-1
    [ "$status" -eq 0 ]
    [[ "$output" != *"GPU 資料"* ]]
    grep -qx uptime "$events"
    read_only
}

locked_changes() {
    [ ! -e "$lock" ]
    awk -v minimum="${1:-2}" '
        /^login$/ {logged_in=1}
        /^lock$/ {if (!logged_in) bad=1; held=1; locks++}
        /^unlock$/ {held=0; releases++}
        /^download nodes[.]yml$/ {reads++}
        /^(download |upload |delete |inspect$|start$|get_list |host[.](get|delete)$|item[.]get$|trigger[.]get$|uptime$)/ && !held {bad=1}
        END {exit (bad || reads < minimum || locks != 1 || releases != 1 || held)}
    ' "$events"
}

blocked_by_lock() {
    : > "$events"
    reject "$@"
    [ -d "$lock" ]
    [ "$(count_event login)" -eq 1 ]
    [ "$(count_event unlock)" -eq 0 ]
    [ "$(count_event 'download nodes.yml')" -eq 0 ]
    [ "$(count_event host.get)" -eq 0 ]
    [[ "$output" == *"/tmp/add-node.lock"* ]]
    grep -E '確認|確定' <<< "$output"
    grep -E '刪|移除|清除|rmdir' <<< "$output"
}

@test "add 與 remove 遇到既有鎖時提示路徑與清理方式，不改檔也不解鎖" {
    mkdir "$lock"
    blocked_by_lock add
    blocked_by_lock node remove --host node-1 --yes
}

@test "相同主機不需要修改時 add 遇到既有鎖仍停止，不進入 check" {
    mkdir "$lock"
    blocked_by_lock node add --host node-1
    [ "$(count_event uptime)" -eq 0 ]
}

@test "只有 Zabbix 有主機時 remove 遇到既有鎖就停止，不呼叫 host.delete" {
    echo box-01 >> "$FAKE/hosts"
    mkdir "$lock"
    blocked_by_lock node remove --host box-01 --yes
    grep -qx box-01 "$FAKE/hosts"
}

kept_backup() {
    local backups=("$nas"/nodes.yml.bak-add-node-*)
    [ "${#backups[@]}" -eq 1 ]
    cmp "$FAKE/original" "${backups[0]}"
    [[ "$output" == *"/Container/monitor/zabbix/${backups[0]##*/}"* ]]
    [ "$(count_event 'upload nodes.yml')" -eq 1 ]
}

@test "setup 失敗後重讀發現他人已改檔，不覆寫並提示保留的備份路徑" {
    export SCENARIO=concurrent
    printf -- "- targets: ['192.0.2.45:9100']\n  labels: {host: node-1}\n" > "$FAKE/other"
    run add
    [ "$status" -ne 0 ]
    cmp "$FAKE/other" "$nodes"
    awk '/^external-write$/ {changed=1} changed && /^download nodes.yml$/ {seen=1}
         END {exit !seen}' "$events"
    kept_backup
    locked_changes
}

@test "上傳後檔案持續不符時不覆寫、不啟動 setup 並保留備份" {
    export SCENARIO=corrupt
    run add
    [ "$status" -ne 0 ]
    [ "$(count_event start)" -eq 0 ]
    [ "$(count_event 'download nodes.yml')" -ge 4 ]
    kept_backup
    locked_changes
}

@test "無法安全還原且解鎖失敗時同時印出保留的備份路徑和解鎖錯誤" {
    export SCENARIO=corrupt
    touch "$FAKE/fail-rmdir"
    run add
    [ "$status" -ne 0 ]
    [ -d "$lock" ]
    [ "$(count_event unlock-failed)" -eq 1 ]
    kept_backup
    grep -E '解鎖|釋放.*鎖|移除.*鎖|/tmp/add-node[.]lock|rmdir|NAS 遠端指令或 HTTP 請求失敗' <<< "$output"
}

@test "無法安全還原、解鎖與登出都失敗時仍印出保留的備份路徑" {
    export SCENARIO=corrupt
    touch "$FAKE/fail-rmdir" "$FAKE/fail-logout"
    run add
    [ "$status" -ne 0 ]
    [ "$(count_event logout-failed)" -eq 1 ]
    kept_backup
    grep -q '登出' <<< "$output"
}

@test "add 拒絕 parse_nodes 把 box-host 的埠誤認為主機名" {
    reject add --target box-host:9100
}

@test "add 拒絕 parse_nodes 無法正確讀回位址與埠的 IPv6 target" {
    reject add --target '[2001:db8::1]:9100'
}

@test "add 拒絕 target 讓 parse_nodes 讀出非預期的 access 或 gpu" {
    reject add --target box-access:9100 --access team
    reject add --target box-gpu:9100 --gpu nvidia
}

@test "check 多行 labels 的 host 與 gpu 之間有空行仍要求 GPU 資料" {
    printf -- "- targets: ['node-1.lab.example:9100']\n  labels:\n    host: node-1\n\n    gpu: nvidia\n" > "$nodes"
    cp "$nodes" "$FAKE/original"
    export SCENARIO=gpu-stale
    check_ng
    grep -Ei 'NG.*gpu' <<< "$output"
    unset SCENARIO
    run node check --host node-1
    [ "$status" -eq 0 ]
    grep -Ei 'OK.*gpu' <<< "$output"
    read_only
}

@test "特殊字元密碼經遠端 curl 設定或 stdin 正確登入，不出現在 ssh、curl、docker 參數" {
    printf '%s\n' "sampleNasSecret\"\\\$ x'y" > "$FAKE/password"
    printf '%s\n' "sampleAdminSecret\"\\\$ x'y" > "$nas/secrets/admin_password"
    run add
    [ "$status" -eq 0 ]
    [ "$(count_event login)" -eq 1 ]
    [ "$(count_event user.login)" -eq 1 ]
    grep -q '^ssh ' "$FAKE/argv"
    grep -Eq '^curl (.* )?-K ' "$FAKE/argv"
    grep -q '^docker inspect ' "$FAKE/argv"
    grep -qx 'docker start -a zabbix-setup' "$FAKE/argv"
    grep -q 'authLogin.cgi' "$FAKE/curl-config"
    grep -q 'api_jsonrpc.php' "$FAKE/curl-config"
    encoded="$(tr -d '\n' < "$FAKE/password" | base64 -w0)"
    grep -Fq "${encoded:0:16}" "$FAKE/curl-config" "$FAKE/curl-stdin"
    grep -Fq sampleAdminSecret "$FAKE/curl-config" "$FAKE/curl-stdin"
    for secret in sampleNasSecret sampleAdminSecret "${encoded:0:16}" sampleQtsSession sampleZabbixSession; do
        [[ "$(cat "$FAKE/argv")" != *"$secret"* ]]
    done
    [ -z "$(ls -A "$FAKE/remote-tmp")" ]
}

trace_parser() {
    export REAL_SETUP="$BATS_TEST_DIRNAME/../zabbix/zabbix-setup.py"
    mkdir -p "$FAKE/monitor/zabbix"
    cp "$script" "$FAKE/monitor/zabbix/"
    script="$FAKE/monitor/zabbix/add-node.sh"
    cat > "$FAKE/monitor/zabbix/zabbix-setup.py" <<'PY'
import importlib.util
import os
from pathlib import Path

spec = importlib.util.spec_from_file_location("real_setup", os.environ["REAL_SETUP"])
real = importlib.util.module_from_spec(spec)
spec.loader.exec_module(real)
NODES = real.NODES

def parse_nodes():
    root = Path(os.environ["FAKE"])
    path = Path(NODES)
    data = path.read_bytes()
    with (root / "parsed-paths").open("a") as log:
        print(path, file=log)
    kind = "original" if data == (root / "original").read_bytes() else "candidate"
    with (root / "events").open("a") as log:
        print("parse", kind, file=log)
    (root / ("parsed-" + kind)).write_bytes(data)
    real.NODES = NODES
    rows = real.parse_nodes()
    if kind == "candidate" and os.getenv("SCENARIO") == "changed-parse":
        next(row for row in rows if row["host"] == "node-1")["port"] = "9200"
    return rows
PY
}

parsed_files_removed() {
    [ -s "$FAKE/parsed-paths" ]
    while IFS= read -r path; do
        [ ! -e "$path" ]
    done < "$FAKE/parsed-paths"
}

@test "add 上傳前用 parse_nodes 解析原檔與整批新檔，結束刪除暫存檔" {
    trace_parser
    run add --host box-02 --gpu nvidia --access team
    [ "$status" -eq 0 ]
    awk '/^upload / {exit} /^parse original$/ {old=1} /^parse candidate$/ {new=1}
         END {exit !(old && new)}' "$events"
    cmp "$nodes" "$FAKE/parsed-candidate"
    grep -Fq 'labels: {host: box-01, gpu: nvidia, access: team}' "$nodes"
    grep -Fq 'labels: {host: box-02, gpu: nvidia, access: team}' "$nodes"
    parsed_files_removed
}

@test "add 發現既有主機的 parse_nodes 結果改變時停止並清除暫存檔" {
    trace_parser
    export SCENARIO=changed-parse
    reject add
    grep -qx 'parse original' "$events"
    grep -qx 'parse candidate' "$events"
    parsed_files_removed
}

@test "check 用 parse_nodes 解析下載的原檔並清除暫存檔" {
    trace_parser
    run node check --host node-1
    [ "$status" -eq 0 ]
    cmp "$nodes" "$FAKE/parsed-original"
    parsed_files_removed
    read_only
}

@test "add-node:--no-user-prompt 有終端機也不問 NAS 帳號" {
    run script -qec "timeout 60 bash $script check --password-file $FAKE/password --host node-1 --no-user-prompt" /dev/null < /dev/null
    echo "$output"
    grep -Fxq login "$events"
    [[ "$output" != *"NAS 帳號"* ]]
}

@test "add-node:--no-user-prompt 但沒有帳號時停止,不登入" {
    sed -i '/^NAS_USER=/d' "$ADD_HOST_CONF"
    run node check --host node-1 --no-user-prompt
    echo "$output"
    [ "$status" -ne 0 ]
    [[ "$output" == *"--user"* ]]
    ! grep -Fxq login "$events" || false
}
