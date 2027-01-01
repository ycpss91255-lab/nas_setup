# 已上線主機改名

## 目錄

- [一鍵改名](#一鍵改名)
- [設定](#設定)
- [預演與檢查](#預演與檢查)
- [修改範圍](#修改範圍)
- [保留項目](#保留項目)
- [限制與續跑](#限制與續跑)
- [測試](#測試)

## 一鍵改名

在管理用電腦的 repo 根目錄執行。以下範例把 `node-1` 改為 `node-2`，並同步更新一份 Git 工作目錄。事先備妥[設定](#設定)和已驗證的 SSH 主機金鑰。

```bash
bash onboard/rename-host.sh here node-1 node-2 --repo ../lab-docs --yes
```

每個工作目錄各給一次 `--repo DIR`。省略時只處理設定檔指定的本機文件。第一次執行就要給齊 `--repo`，改名完成後重跑只做檢查，不會再修改文件，check 會列出殘留檔案並提醒手動修改。拿掉 `--yes` 會先詢問是否執行。目標主機只開一次互動式 SSH，由 sudo 自行詢問密碼。連目標主機的帳號預設照 SSH 設定，要用管理帳號時加 `--user 帳號`，例如 `--user ops`；只用在目標主機，不影響 NAS 連線。

## 設定

複製[範本](rename-host.conf.example)到 repo 上一層。填入實際路徑，私有設定留在 repo 外。

```bash
mkdir -p ../conf
cp -n onboard/rename-host.conf.example ../conf/rename-host.conf
```

每行寫 `KEY=value`，值不加引號。可用 `--config FILE` 指向其他檔案。

| 設定 | 用途 |
|---|---|
| `ADD_HOST`、`ADD_HOST_CONF` | 管理端 [add-host.sh 與設定檔](../network/add-host.md)的絕對路徑。ADD_HOST 內容須與本 repo 的 network/add-host.sh 一致 |
| `NAS_SSH`、`DOMAIN`、`HOSTS_PREFIX`、`SSH_PREFIX` | 與 add-host 共用，可省略。兩邊都有填時須一致 |
| `ZBX_DIR`、`NODES_FILE`、`ACCESS_FILE`、`SECRETS_DIR` | NAS 上可放暫存程式的目錄、兩份掛載檔與含 admin_password 的目錄 |
| `DOCKER`、`ZBX_WAIT` | NAS 上的指令絕對路徑和等待 setup 結束的秒數。留空路徑時先找 PATH，再找 Container Station |
| `DNS_WAIT` | check 等 NAS DNS 快取更新的最長秒數，預設 310。NAS DNS 對外網域的快取最多 5 分鐘，改名後立刻檢查時會每 10 秒重查一次 |
| `REPO_EXCLUDE` | 以空白分隔的 glob，比對相對於工作目錄根的路徑。把歷史、稽核與記載實際備份位置的檔案列在這裡 |
| `LOCAL_FILES` | 空白分隔的額外本機文字檔絕對路徑，沒有時留空 |

## 預演與檢查

預演會連線確認 Zabbix、DHCP 與 mDNS 等現況，不套用改名。先列出 add-host 需要修改的項目，再分行列出 hostname 與 /etc/hosts、mDNS、k3s 標籤、SSH .pub 註解、rsyslog 和 /etc 掃描。主機步驟列的是預定動作，實際執行時才判斷檔案是否存在和服務狀態。Zabbix 會列出目前名稱、新名和 hostid，nodes.yml 與 access 以 `-`、`+` 顯示改前、改後的行。最後列出 setup 條件、known_hosts 更新、文件更新與 git mv。

```bash
bash onboard/rename-host.sh here node-1 node-2 --repo ../lab-docs --dry-run
```

改名後用相同的舊名、新名和工作目錄檢查。

```bash
bash onboard/rename-host.sh check node-1 node-2 --repo ../lab-docs
```

逐項看 `OK`、`舊名仍在:` 和 `無法檢查:`。後兩者使結束碼非零。檢查不使用 sudo，掃描 /etc 時會說明哪些檔案無權讀取。要完整掃描須由改名流程的 root 步驟執行。兩種模式查詢 Zabbix 時都會在 NAS 暫存程式，容器與程式用完即清除。

檢查需要 `SSH_CONF` 和 `DNS_SERVER`。無論改名前有無別名，NAS 的 `lab.hosts` 和 DNS 查詢結果都必須將新 FQDN 與 `<HOSTS_PREFIX>.<新名>` 指向同一個 DHCP 保留 IP。`HOSTS_LIST` 只更新既有項目。PTR 須包含新名 FQDN，不得保留舊名 FQDN 或 `HOSTS_PREFIX.舊名`，其他反解可並存。查詢回覆 SERVFAIL、REFUSED 或缺少狀態碼都算無法檢查。NAS 上的 hosts 檔正確但 DNS 查詢結果還是舊的時，會等到 `DNS_WAIT` 秒內快取更新再判定；DNS 真的設錯時也要等滿 `DNS_WAIT` 才回報。目標機沒裝 mDNS 時略過 mDNS 檢查。

沒有狀態檔時，check 只能核對現況，無法比對原 hostid、SSH 設定摘要、金鑰或 access 命中行號與權限欄位。有無狀態檔都要求 access 至少有一條有效的 `super` 規則，即使原本沒有規則命中目標也一樣。SSH 的 Host 可用萬用字元涵蓋新名，有狀態檔時仍須核對 ssh -G 的設定摘要。沒有狀態檔時，兩份 known_hosts 的明文主機欄都不能列出四種舊名，現行 known_hosts 至少要有一種新名的金鑰。此時以各新名的明文列為基準，雜湊列等多出的金鑰仍須與目標機公鑰核對。

## 修改範圍

1. 先記錄 Zabbix hostid，核對 DHCP 保留、主機名稱與 mDNS 衝突。修改前向 NAS DNS 查詢新 FQDN 和新別名，任一 A 記錄指向其他 IP 就停止。以 mdns.sh check --name 探測新名，只允許無回應或本機 IP 回應。探測失敗就停止，探測本身不安裝套件或啟停服務。預算 access 第三欄正規式完整吻合的行號集合，改名前後須一致。nodes.yml 必須只有一筆目標，target 須對應主機名稱或保留 IP，其他主機命中的 access 規則也不能改變。若有指定 `labels.access`，須對應唯一的非 super 規則。續跑與 check 會比對標籤值和該規則的所有欄位，即使正規式未命中也一樣。正式執行與預演都會先確認其他主機已存在於 Zabbix，並核對 setup 容器的 nodes.yml、access 掛載來源路徑與 NODES_FILE、ACCESS_FILE 一致。
2. Zabbix 主機仍是舊名且有 hostid 時，先等 zabbix-setup 停止，避免它把巨集改回舊名。等待超過 `ZBX_WAIT` 秒或查詢狀態失敗時就停止，不寫入保留 IP，也不修改網路設定。確認停止後才把該主機的 `{$NODE_EXPORTER_HOST}` 改成 DHCP 保留 IP，避免舊名失去解析後誤報 Host down。續跑時若已是該 IP 就略過寫入，預演只列出這一步。再委由 [add-host rename](../network/add-host.md#改名) 更新 NAS DHCP、DNS、管理端 SSH 和主機清單，沿用原 MAC、IP。新 FQDN 和別名寫在 NAS 的同一行，例如 `192.0.2.21 node-2.lab.example ip.lab.node-2`。
3. 複製 hostname.sh、mdns.sh 和包裝程式到目標機暫存目錄。更新 hostname、/etc/hosts、mDNS、k3s 設定中的 `ci-cluster/host` 和 SSH 公鑰註解。目標機沒裝 mDNS（avahi-daemon）時不安裝，只做前面的名稱衝突探測。執行 hostname.sh 前先將 127.0.1.1 的名稱存進狀態檔。若改名後中斷，重跑時即使 hostname 已是新名也會補回別名。包裝程式會合併 127.0.1.1 各列的別名，更新舊短名與對應 FQDN，保留其他別名。rsyslog 有執行才重啟，讓新訊息使用新名。最後掃描 /etc 的完整舊名。
4. 先等 zabbix-setup 停止，超過 ZBX_WAIT 秒或 nodes.yml、access 任一檔案無法寫入就停止。用現有 setup 容器的映像、網路及唯讀 secrets 執行一次性程式。先用 host.get 核對 nodes.yml 的其他主機，缺少任一主機就列出名稱並停止。以相同 hostid 更新 host 和 name，保留歷史。原地覆寫 nodes.yml 的 target 與 host 標籤、access 的主機正規式，讓單檔掛載繼續使用同一 inode。啟動 setup 前再次確認兩份檔案的掛載來源與內容，再檢查結束碼、完成訊息、錯誤和意外新增主機的紀錄。任何 `host created:` 都算失敗，即使是其他主機。zabbix-setup 依 nodes.yml 的 target 將 `{$NODE_EXPORTER_HOST}` 設為新 FQDN（原本用短名或固定 IP 的設定則沿用該形式）。核對 hostid 和巨集值都正確後才將 setup 標為完成。
5. Zabbix 驗證成功後才更新 known_hosts 和 known_hosts.old 的主機欄，涵蓋短名、完整網域名稱、NAS DNS 別名與 SSH 前綴名稱。也會改寫與檢查未雜湊的 `[名稱]:port`，保留埠號、金鑰與註解。各名稱、埠號和檔案分開核對，歷史金鑰不能用來信任現行連線。金鑰基準只取會移轉的舊名明文列。雜湊列原樣保留，舊名只有雜湊列也能完成改名。改寫後與有狀態檔的 check 都要求新名能查到全部基準金鑰，缺少任何一把都會停下。新名多出的列（含雜湊列）若帶有任何標記，例如 `@revoked` 或 `@cert-authority`，就會停下。

   只有新名多出未標記的金鑰時，才會將該檔案、名稱與埠號的基準金鑰寫入暫存的 known_hosts，以固定別名 `rename-host-baseline` 另開非互動 SSH 連線到 DHCP 保留 IP。探測沿用目標機帳號，只信任暫存檔中的基準金鑰。驗證成功後，才會透過這條連線讀取 `/etc/ssh/ssh_host_*_key.pub`，不需 sudo。每把額外金鑰的類型與公鑰都必須相符，註解不列入比對。沒有基準金鑰、探測失敗或任一把不符都會停下。
6. 預檢會先檢查所有 `--repo` 的 git mv 目的地，任一目的地已存在、同批目的地重複或其中一個目的地是另一個的上層路徑就停止。通過後才會依序更新 Git 追蹤的文字檔與 LOCAL_FILES。檔名或目錄名等於舊名、或檔名為「舊名.副檔名」時，用 git mv 移動追蹤檔，例如 `node-1.md` 改為 `node-2.md`、`node-1.conf` 改為 `node-2.conf`。只換開頭的舊名、保留副檔名，文件裡的引用也會指向新檔名。副檔名本身含舊名（例如 `node-1.node-1`）時無法判斷，預檢會停下，請先手動改名。改名會進入 Git 暫存區，腳本不 commit 或 push。

## 保留項目

- 不換 IP，所以不動 NAS 共用資料夾、NFS 名單和分享連結。告警信保持啟用。
- 不啟動或重啟 k3s、k3s-agent，以免影響工作負載。未另行指定 `node-name` 時，下次加入叢集會用新主機名作為節點名稱。
- 不重產金鑰、不改私鑰，也不自動新增信任的金鑰。雜湊的主機欄無法直接替換，只回報。
- GPU 類別、群組名和萬用字元代表類別或權限規則，保留原值。較長名稱如 node-10 不會被當成 node-1。
- 排除命中列為「歷史(不改)」。若 --repo 本身、其上層或追蹤檔案的來源或目的目錄路徑含符號連結，會報錯停止。未追蹤檔、符號連結、子模組與二進位內容不做文字替換。
- /etc 掃描排除 `*.bak*`，避免把歷史備份當成現行設定。hostname.sh 會備份 hosts，主機步驟成功只清除當次新建的日期備份，不刪原有檔案。

## 限制與續跑

管理端需要 Bash、Python 3.9 以上、Git、OpenSSH 和 add-host 所需工具。SSH 須能免密碼登入 NAS 和目標機，目標機須有 sudo 權限。NAS 要能操作現有 zabbix-setup 容器，nodes.yml 使用 setup 支援的單一 target 格式。DHCP 小幫手限 32 字以內的小寫英數字和連字號，首尾不可為連字號。舊名和新名都不能使用 access 保留字 `super` 或 `-`。

管理端將進度寫在 add-host 設定的 `BACKUP_DIR/rename-host/<舊名>-<新名>.state`。新建的 rename-host 目錄權限為 `700`，狀態檔為 `600`。紀錄包含 MAC、IP、SSH 設定摘要、主機公鑰、Zabbix hostid、127.0.1.1 別名、access 命中行號、權限名稱、LDAP 群組、dashboard 欄位、`labels.access` 對應規則的完整欄位與待辦步驟。舊狀態檔只能比對當時已記錄的欄位。

若新舊兩筆 DHCP 保留並存，只有 `DHCP_MODE=api` 能在兩筆 MAC、IP 都符合狀態檔時自動刪舊名。`helper` 無法自動刪除，須先在 NAS 核對兩筆資料，手動移除舊名、保留新名後再重跑。

各系統分步寫入。中斷後保留狀態檔與備份，排除錯誤後用原參數重跑。若先單獨執行 add-host rename，只要身分一致且 Zabbix 仍是舊名，這裡會補齊紀錄再接續。zabbix-setup 成功前會一直留在待辦清單，此時 check 會失敗。

整體成功後會清除這次流程登記的 add-host 備份和備份清單，保留標記為 `done` 的狀態檔。單獨執行 add-host 的備份仍保留。以同一組參數重跑只執行檢查，資料一致就成功，不重寫完成紀錄。身分或設定不符時會報錯。

改名後又改回舊名，再改成同一個新名時（例如 node-1 改 node-2、node-2 改回 node-1、再改 node-2），只要改回的完成紀錄比較新，且兩份紀錄和目前 DHCP、Zabbix 的 hostid、MAC 都相同，就會在預檢與確認通過後，用新的進度取代舊的完成紀錄並重新改名。預檢失敗或取消時保留舊紀錄；預演不動紀錄。

要放棄改名，先停止流程，核對各系統並還原已套用的修改。Zabbix 的 `{$NODE_EXPORTER_HOST}` 這時可能是保留 IP，還原後再執行一次 zabbix-setup 就會改回舊名。再將下方的 `BACKUP_DIR` 設成設定檔裡的實際目錄，僅刪除這一組名稱的狀態檔。刪檔本身不會回復任何設定，也會失去續跑與完成驗證所需的身分資料。

```bash
rm -- "${BACKUP_DIR:?}/rename-host/node-1-node-2.state"
```

## 測試

三組測試各自在對應的測試容器執行，使用假 SSH、NAS、主機、容器指令和 Zabbix API。涵蓋 DHCP 回復、DNS 與 SSH 規則、執行順序、權限集合、setup 逾時、hostid、歷史排除、重跑和檢查失敗。

```bash
bats /repo/network/test/add-host.bats
```

```bash
bats /repo/onboard/test/rename-host.bats
```

```bash
bats /repo/monitor/test/zabbix-rename-host.bats
```
