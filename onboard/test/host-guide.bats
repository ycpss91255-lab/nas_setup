#!/usr/bin/env bats

setup() {
    [ -f /.dockerenv ] || skip "只在測試容器裡執行"
    T="$(mktemp -d)"
    export T
    export PATH="$T/bin:$PATH"
    script="$BATS_TEST_DIRNAME/../host-guide.sh"
    mkdir -p "$T/bin" "$T/facts" "$T/remote"
    printf 'lab=grp-lab\ngpu=grp-gpu\nadmin=grp-adm\n' > "$T/map"
    printf 'node-a dest-a\nnode-g dest-g\nnode-x dest-x\n' > "$T/hosts"
    facts node-a grp-adm,grp-lab 16106127360 none
    facts node-g grp-adm,grp-gpu 8589934592 agent 'NVIDIA Test GPU, 16380 MiB'
    printf 'node\tnode-g\tTrue\t5500m\t18114128Ki\ttrue\tnvidia.com/gpu\nrunner\tpool-cpu\t0\t3\n' > "$T/facts/_cluster"
}

teardown() { rm -rf "$T"; }

facts() {
    {
        printf 'date\t2027-01-02\nos\tTest OS 1\narch\tx86_64\nmodel\tTest Box\ncpu\tTest CPU\nthreads\t8\nmem_gib\t31\n'
        printf 'disk\tnvme0n1\t1000204886016\t0\tnvme\ndisk\tsda\t4000787030016\t1\tsata\n'
        [ -z "${5:-}" ] || printf 'nvidia\t%s\ncdi\tyes\n' "$5"
        printf 'allow\t%s\nsudo\tgrp-adm\nuser_mem\t%s\nuser_cpu\tinfinity\nk3s\t%s\nports\topen\n' "$2" "$3" "$4"
        printf 'docker_system\tactive\nrootless\tyes\nauto_upgrade\t0\ndocker_gc\tenabled\n'
        printf 'link\tpersonal\thomes\tnas-home\nlink\tshared\tshare-in\tnas-share-in\n'
    } > "$T/facts/$1"
}

build() { bash "$script" build --hosts "$T/hosts" --map "$T/map" --facts "$T/facts" --domain example.org --out "$T/out" "$@"; }

@test "build 每個代號只列出該群組能登入的主機" {
    build
    grep -q '^| node-a |' "$T/out/lab/README.md"
    grep -q '^| node-g |' "$T/out/gpu/README.md"
    grep -q '<主機名稱>\.example\.org' "$T/out/gpu/README.md"
    run grep -r 'node-g\|node-x' "$T/out/lab"
    [ "$status" -eq 1 ]
    run grep -r 'node-a\|node-x' "$T/out/gpu"
    [ "$status" -eq 1 ]
}

@test "build 使用者文件不含管理內容和群組名稱" {
    build
    run grep -rE '管理者操作|ldap-user\.sh|access-sync|grp-|cordon|紀錄與告警|緊急停權' "$T/out/lab" "$T/out/gpu"
    [ "$status" -eq 1 ]
}

@test "build 管理者文件列出全部主機、群組、CI 與操作" {
    build
    f="$T/out/admin/README.md"
    grep -q 'node-a' "$f"
    grep -q 'node-g' "$f"
    grep -q '| node-x |.*未確認' "$f"
    grep -q 'grp-gpu' "$f"
    grep -q 'pool-cpu' "$f"
    grep -q 'ldap-user.sh' "$f"
    grep -q '暫停接 CI' "$f"
}

@test "build 依實際設定寫出硬體與資源上限" {
    build
    grep -q '15 GiB' "$T/out/lab/README.md"
    grep -q 'SSD 1\.0 TB' "$T/out/lab/README.md"
    grep -q 'HDD 4\.0 TB' "$T/out/lab/README.md"
    grep -q '不接 CI' "$T/out/lab/README.md"
    grep -q 'NVIDIA Test GPU' "$T/out/gpu/README.md"
    grep -q '8 GiB' "$T/out/gpu/README.md"
    grep -q '目前沒有限制' "$T/out/gpu/README.md"
}

@test "build 有 port 限制的主機寫出開放範圍" {
    sed -i 's/^ports\topen$/ports\t20000-29999/' "$T/facts/node-g"
    build
    grep -q '| node-g | 使用者服務只開放 20000-29999 |' "$T/out/gpu/README.md"
    grep -q '| node-a | 目前沒有限制 |' "$T/out/lab/README.md"
}

@test "build 有限制時寫出連接埠限制一節和附註" {
    sed -i 's/^ports\topen$/ports\t20000-29999/' "$T/facts/node-g"
    build --port-note '套用於某日。'
    for f in "$T/out/gpu/README.md" "$T/out/admin/README.md"; do
        grep -q '套用於某日。' "$f"
    done
    grep -q '^### 連接埠限制$' "$T/out/gpu/README.md"
    grep -q '服務要用 20000-29999.*開在其他 TCP port.*從別台電腦連不到' "$T/out/gpu/README.md"
    run grep -q '服務要用' "$T/out/lab/README.md"
    [ "$status" -eq 1 ]
}

@test "build 限定群組的 NAS 連結不寫進其他群組的文件" {
    printf 'linkgroup\tshare-in\tgrp-gpu\n' >> "$T/facts/node-a"
    printf 'linkgroup\tshare-in\tgrp-gpu\n' >> "$T/facts/node-g"
    build
    grep -q 'share-in' "$T/out/gpu/README.md"
    run grep -q 'share-in' "$T/out/lab/README.md"
    [ "$status" -eq 1 ]
    grep -q 'share-in.*grp-gpu' "$T/out/admin/README.md"
}

@test "build 沒有 GPU 的群組不出現 GPU 用法" {
    build
    run grep -q 'nvidia.com/gpu' "$T/out/lab/README.md"
    [ "$status" -eq 1 ]
    grep -q -- '--device nvidia.com/gpu=all' "$T/out/gpu/README.md"
}

@test "build 大綱每個連結都對得到標題，指令都在獨立區塊" {
    build
    python3 - "$T/out" <<'PY'
import pathlib, re, sys
for f in pathlib.Path(sys.argv[1]).rglob('README.md'):
    text = f.read_text()
    body = re.sub(r'```.*?```', '', text, flags=re.S)
    anchors = {re.sub(r'[^\w\- ]', '', t.strip().lower()).replace(' ', '-') for t in re.findall(r'^#{2,3} (.+)$', body, re.M)}
    links = re.findall(r'\]\(#([^)]+)\)', body)
    assert '## 大綱' in body and links, f
    assert set(links) == anchors - {'大綱'}, (str(f), set(links) ^ (anchors - {'大綱'}))
    assert re.search(r'^  - \[', body, re.M), f
    assert not re.search(r'^[ \t]+\|', body, re.M), f
    assert not re.search(r'`[^`\n]*(docker|sudo|ssh|bash) [^`\n]*`', body), f
PY
}

@test "build 群組沒有可登入的主機時仍產生文件蓋掉舊內容" {
    printf 'none=grp-none\n' >> "$T/map"
    build
    grep -q '目前沒有可以登入的主機' "$T/out/none/README.md"
    run grep -q 'node-' "$T/out/none/README.md"
    [ "$status" -eq 1 ]
}

@test "build 代號格式不對時失敗，不寫到外面" {
    printf '../x=grp-lab\n' >> "$T/map"
    run build
    [ "$status" -ne 0 ]
    [ ! -e "$T/x" ]
}

@test "build Jetson 的 GPU 名稱沒有 NVIDIA 字樣也列出" {
    sed -i 's/^nvidia\t.*/nvidia\tOrin (nvgpu), [N\/A]/' "$T/facts/node-g"
    build
    grep -q 'NVIDIA Orin (nvgpu)（和主記憶體共用）' "$T/out/gpu/README.md"
}

@test "build 沒有 CDI 設定的主機不寫容器 GPU 指令" {
    sed -i '/^cdi\t/d' "$T/facts/node-g"
    build
    run grep -q 'nvidia.com/gpu' "$T/out/gpu/README.md"
    [ "$status" -eq 1 ]
}

@test "build 讀不到自動升級設定時寫未確認" {
    sed -i 's/^auto_upgrade\t0$/auto_upgrade\t/' "$T/facts/node-g"
    build
    grep -q '| node-g | 目前沒有限制 | active | yes | 未確認 |' "$T/out/admin/README.md"
}

@test "build --pdf-cmd 替每個代號產生 PDF，缺檔就失敗" {
    cat > "$T/bin/pdf" <<'SH'
#!/bin/bash
d=$(mktemp -d); tar -C "$d" -xf -
for f in "$d"/*/README.md; do : > "${f%.md}.pdf"; done
tar -C "$d" -cf - .
SH
    chmod +x "$T/bin/pdf"
    build --pdf-cmd "$T/bin/pdf"
    [ -f "$T/out/lab/README.pdf" ]
    [ -f "$T/out/admin/README.pdf" ]
    rm -rf "$T/out"
    run build --pdf-cmd 'cat >/dev/null; tar -cf - -T /dev/null'
    [ "$status" -ne 0 ]
}

@test "collect 讀到的內容存成每台一個檔，讀不到的不沿用舊檔並回傳 3" {
    cat > "$T/bin/ssh" <<'SH'
#!/bin/bash
while (($#)); do case "$1" in -o) shift 2 ;; --) shift; break ;; *) break ;; esac; done
case "$1" in
    dest-a) head -n1 > "$T/pw.got"; printf 'date\t2027-01-03\nallow\tgrp-adm\n' ;;
    dest-g) printf 'date\t2027-01-03\n' ;;
    *) exit 255 ;;
esac
SH
    chmod +x "$T/bin/ssh"
    printf 'secret\n' > "$T/pw"
    printf 'old\n' > "$T/facts/node-x"
    run bash "$script" collect --hosts "$T/hosts" --facts "$T/facts" --password-file "$T/pw"
    [ "$status" -eq 3 ]
    grep -q '2027-01-03' "$T/facts/node-a"
    [ "$(cat "$T/pw.got")" = secret ]
    [ ! -e "$T/facts/node-x" ]
    [ ! -e "$T/facts/node-g" ]
}

@test "collect 一台都沒讀到時回傳 4" {
    printf '#!/bin/sh\nexit 255\n' > "$T/bin/ssh"
    chmod +x "$T/bin/ssh"
    run bash "$script" collect --hosts "$T/hosts" --facts "$T/facts"
    [ "$status" -eq 4 ]
}

runcfg() {
    printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$T/ssh.log"\nexit 0\n' > "$T/bin/ssh"
    cat > "$T/bin/collect" <<'SH'
#!/bin/bash
[ -s "$2" ] || exit 9
case "$1" in
    dest-a) [ -z "${NONE:-}" ] || exit 1; printf 'date\t2027-01-03\nallow\tgrp-adm,grp-lab\n' ;;
    *) exit 1 ;;
esac
SH
    chmod +x "$T/bin/ssh" "$T/bin/collect"
    { echo 'HOSTS=hosts'; echo 'MAP=map'; echo 'FACTS=facts'; echo 'DOMAIN=example.org'; echo 'NAS=host-nas'
      echo 'DEST=/guides-preview'; echo 'GID_HOST=host-gid'; echo "COLLECT_CMD=$T/bin/collect"
      echo 'PDF_CMD=d=$(mktemp -d); tar -C "$d" -xf -; for f in "$d"/*/README.md; do : > "${f%.md}.pdf"; done; tar -C "$d" -cf - .'
      printf '%s\n' "$@"; } > "$T/config"
    bash "$script" run --config "$T/config"
}

@test "run 用 COLLECT_CMD 和 PDF_CMD，不需要直接連主機或本機 docker" {
    run runcfg
    [[ $output == *"略過 node-g"* ]]
    grep -q '2027-01-03' "$T/facts/node-a"
    run grep -q 'dest-a' "$T/ssh.log"
    [ "$status" -eq 1 ]
}

@test "run 一台都沒讀到就停止，不碰 NAS" {
    export NONE=1
    run runcfg
    [ "$status" -ne 0 ]
    [[ $output == *"一台都沒讀到"* ]]
    [ ! -e "$T/ssh.log" ]
}

@test "run PREVIEW=yes 拿掉預覽資料夾上非管理員的群組權限" {
    run runcfg PREVIEW=yes
    grep -q 'guides-preview.*setfacl' "$T/ssh.log"
    grep 'setfacl' "$T/ssh.log" | grep -q -- '-x'
}

@test "build --purpose 寫出用途，沒有紀錄的寫未確認" {
    printf 'node-a\t跳板\n' > "$T/purpose"
    build --purpose "$T/purpose"
    grep -q '^| node-a | 跳板 |' "$T/out/lab/README.md"
    grep -q '^| node-g | 未確認 |' "$T/out/gpu/README.md"
    grep -q '^| node-a | 跳板 |' "$T/out/admin/README.md"
}

@test "publish 交給 ssh-guide，只放 README.md 和 README.pdf" {
    build --pdf-cmd 'd=$(mktemp -d); tar -C "$d" -xf -; for f in "$d"/*/README.md; do : > "${f%.md}.pdf"; done; tar -C "$d" -cf - .'
    run bash "$script" publish --out "$T/out" --map "$T/map" --nas host-nas --gid-host host-gid --dest /guides --dry-run
    [ "$status" -eq 0 ]
    [[ $output == *"mv \"\$tmp/lab/README.md\" \"\$tmp/lab/README.pdf\" './lab/'"* ]]
    [[ $output != *known_hosts* ]]
}

probe() {
    local c
    for c in lscpu lsblk lspci systemctl ufw apt-config; do
        printf '#!/bin/sh\nexit 0\n' > "$T/bin/$c"
        chmod +x "$T/bin/$c"
    done
    printf '#!/bin/sh\n%s\n' "$1" > "$T/bin/nvidia-smi"
    printf '#!/bin/sh\ncase "$*" in *tcp_ok*) echo "elements = { 22, 2379-2380, 9100, 20000-29999 }" ;; *udp_ok*) echo "elements = { 5353, 8472, 20000-29999 }" ;; esac\n' > "$T/bin/nft"
    chmod +x "$T/bin/nvidia-smi" "$T/bin/nft"
    sh "$BATS_TEST_DIRNAME/../host-probe.sh"
}

@test "probe 只回報 TCP 和 UDP 都開的使用者 port 範圍" {
    run probe 'exit 0'
    [ "$status" -eq 0 ]
    [[ $output == *$'ports\t20000-29999'* ]]
    [[ $output != *2379* ]]
}

@test "probe 的 nvidia-smi 失敗時不把錯誤訊息當成 GPU" {
    run probe 'echo "NVIDIA-SMI has failed"; exit 9'
    [ "$status" -eq 0 ]
    [[ $output != *"has failed"* ]]
}

@test "build 使用者文件的總目錄連到既有說明" {
    build
    f="$T/out/lab/README.md"
    grep -q '^## 從這裡開始$' "$f"
    grep -q 'lab-info/新人資料/README\.md' "$f"
    grep -q 'lab-info/ssh/lab/' "$f"
    grep -q 'lab-info/zabbix/' "$f"
}

@test "build 使用者文件有帳號、查紀錄和自己能 sudo 的主機" {
    build
    f="$T/out/lab/README.md"
    grep -q '^### 帳號與密碼$' "$f"
    grep -q '^### 查紀錄$' "$f"
    grep -q 'docker logs' "$f"
    grep -q '能用 sudo 的主機：沒有' "$f"
    grep -q '能用 sudo 的主機：node-a' "$T/out/gpu/README.md" && return 1
    return 0
}

@test "build CI label 只列可用的 runner，多卡標明未啟用" {
    printf 'runner\tpool-off\t0\t0\n' >> "$T/facts/_cluster"
    build
    for f in "$T/out/lab/README.md" "$T/out/admin/README.md"; do
        grep -q 'x86-gpu-16-2' "$f"
        grep -q '未啟用' "$f"
        grep -q 'pool-cpu' "$f"
    done
    run grep -q 'pool-off' "$T/out/lab/README.md"
    [ "$status" -eq 1 ]
    grep -q 'pool-off' "$T/out/admin/README.md"
}

@test "build 管理者文件有紀錄、場域與緊急處理，未生效的有標明" {
    build
    f="$T/out/admin/README.md"
    for h in '紀錄與告警' '場域主機' '緊急處理' '備份' '新人開通' '網路'; do
        grep -q "^### $h" "$f"
    done
    sed -n '/^### 場域主機/,/^### /p' "$f" | grep -q '尚未生效'
}

@test "build 大綱的每個連結都對得到標題" {
    build
    python3 - "$T/out" <<'PY'
import pathlib, re, sys
for f in pathlib.Path(sys.argv[1]).glob("*/README.md"):
    t = f.read_text()
    heads = [re.sub(r"[^\w\- ]", "", h.strip().lower()).replace(" ", "-") for h in re.findall(r"^##+ (.+)$", t, re.M)]
    assert len(heads) == len(set(heads)), f
    assert not set(re.findall(r"\]\(#([^)]+)\)", t)) - set(heads), f
PY
}

@test "run PREVIEW 的權限指令在還有其他人讀得到時失敗" {
    run runcfg PREVIEW=yes
    sed -n '/setfacl/,$p' "$T/ssh.log" | sed '1s/.*-- host-nas //' | sed '/ssh-guide\|^-o /,$d' > "$T/cmd"
    for c in setfacl mkdir; do printf '#!/bin/sh\nexit 0\n' > "$T/bin/$c"; chmod +x "$T/bin/$c"; done
    printf '#!/bin/sh\necho "group::---"; echo "other::r-x"\n' > "$T/bin/getfacl"
    chmod +x "$T/bin/getfacl"
    run sh "$T/cmd"
    [ "$status" -ne 0 ]
    printf '#!/bin/sh\necho "group::---"; echo "other::---"\n' > "$T/bin/getfacl"
    run sh "$T/cmd"
    [ "$status" -eq 0 ]
    printf '#!/bin/sh\nexit 1\n' > "$T/bin/getfacl"
    run sh "$T/cmd"
    [ "$status" -ne 0 ]
}

@test "run NAS 權限設定失敗就不發佈" {
    run runcfg PREVIEW=yes
    printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$T/ssh.log"\ncase "$*" in *setfacl*) exit 1 ;; esac\n' > "$T/bin/ssh"
    : > "$T/ssh.log"
    run bash "$script" run --config "$T/config"
    [ "$status" -ne 0 ]
    [[ $output == *"沒有發佈"* ]]
}

@test "probe 相容模式回報擋不住的 UDP 範圍" {
    run probe 'exit 0'
    [[ $output != *$'udp_open\t3'* ]]
    sed -i "2i case \"\$*\" in *chain*) echo '  udp dport 32768-60999 accept'; exit 0 ;; esac" "$T/bin/nft"
    run sh "$BATS_TEST_DIRNAME/../host-probe.sh"
    [[ $output == *$'udp_open\t32768-60999'* ]]
}

@test "build 依主機有沒有自動解除排程寫使用者上限" {
    build
    grep -q '自動解除、上線時套回\*\*尚未生效' "$T/out/lab/README.md"
    printf 'limit_auto\tenabled\n' >> "$T/facts/node-a"
    build
    grep -q 'node-a：CI 下線後自動解除' "$T/out/lab/README.md"
    grep -q 'node-a：CI 下線後自動解除' "$T/out/admin/README.md"
}
