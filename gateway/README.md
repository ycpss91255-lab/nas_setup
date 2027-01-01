# 實驗室 SIM 閘道切換

## 目錄

- [設計](#設計)
- [部署與設定](#部署與設定)
- [公司網段名單](#公司網段名單)
- [Owner 操作手冊](#owner-操作手冊)
- [工具與監控](#工具與監控)
- [限制與測試](#限制與測試)

## 設計

NAS 內建 DHCP 讓實驗室有線與 Wi-Fi 裝置直接使用 SIM 路由器 GW 上網。跳板機 JUMP 自己也用 GW 當預設閘道，只轉送公司流量。這樣實驗室上網不依賴跳板機或手機熱點。

| 目的地 | 去程 |
| --- | --- |
| 一般公網，含公司網域解析出的公網 IP | 主機 → GW → SIM |
| 公司固定網段與同步的私有位址 | 主機 → GW → JUMP → 公司 |
| 明訂只能從公司來源存取的例外 | 透過公司網段 CSV 指向 JUMP，另核對跳板機既有分流政策 |

QTS 內建 DHCP 沒有 option 121，無法直接發公司路由，所以在 Zyxel NR5103E 設靜態路由。公司回程從 JUMP 直接回主機。現場實測這種去回不同路的 TCP、UDP 都正常。GW 會送 ICMP redirect，主機已設 `accept_redirects=0`，忽略後不影響連線。JUMP 的 all 與實驗室介面設 `send_redirects=0`，避免叫主機繞路。

最後才啟用獨立的 `inet lab_nohairpin`。forward 鏈 priority 為 filter - 20，拒絕從實驗室介面進又從同介面出、目的地在實驗室網段以外的封包。這可防止 GW 的 /32 與 corp_dyn 不同步時形成迴圈，也阻止主機經 JUMP 上網。切換後尚未續租的裝置可能失去外網，需重新連線。

公司主動連入實驗室已取消。唯一主動編輯的 netplan 是指定的公司檔，移除 table 217 的 default 與指定公司來源、priority 215 的規則。`CORP_ADDR=auto` 時不改公司檔，保留這兩項給公司端連入的回程。保留 table 216、mark 及其他設定。有快照且 `confirm` 尚未成功時，跳板機比對其他 netplan、`sshd -T`、`/etc/default/lab-split` 和三張既有 nft 表的雜湊，忽略封包計數及 corp_dyn 元素。路由同步唯讀 corp_dyn。比對時排除 LAB_CON 和 UPLINK_CON 的 UUID 對應 90-NM 檔，另讀回 LAB_CON 的 never-default、gateway、route-metric 及 UPLINK_CON 的 autoconnect。

## 部署與設定

管理電腦須接實驗室網段，備妥 Bash、Python 3.9 以上、OpenSSH、dig。先在 SSH 設定確認各別名、主機金鑰及 BatchMode 金鑰登入。測試主機須有 systemd、ip、curl、bash、timeout。跳板機使用 NetworkManager、systemd-resolved、netplan、PyYAML、nftables、curl、logger 和 OpenSSH Server。確認 NAS 的 SSH 帳號可讀網路設定、PID 與 /proc 命令列，並能執行 getent hosts。CoreDNS hosts 檔須由 NAS_SSH 帳號擁有且可讀寫，所在目錄也須對該帳號可寫，以便在同一目錄建立備份。preflight 會以該帳號檢查權限，全程不使用 NAS sudo。備份、密碼、實際設定都放在 repo 外。

從管理電腦 repo 根目錄建立範本副本。已有設定請直接編輯。

```bash
mkdir -p ../conf
cp -n gateway/cutover.conf.example ../conf/cutover.conf
cp -n gateway/corp-routes.conf.example ../conf/corp-routes.conf
cp -n gateway/corp-nets.csv.example ../conf/corp-nets.csv
cp -n jump/jump-gateway.conf.example ../conf/jump-gateway.conf
```

三份 conf 每行一個 `KEY=值`，可留空行，禁止引號、反引號、美元符號、分號、反斜線與未知鍵。範例位址僅供文件使用，須換成站點值。三份檔案的 GW、JUMP、LAB_NET、公司網段名單及探測目標要對得上。管理端預設讀 repo 上一層的 `conf/cutover.conf`，各工具可用 `--config 路徑` 指定。

| cutover.conf 鍵 | 設定 |
| --- | --- |
| GW、JUMP、LAB_NET | SIM 路由器、跳板機實驗室 IPv4、實驗室 CIDR |
| NAS_IP、NAS_DNS、NAS_DNS2 | NAS 預期 IPv4 與主要 DNS 各自預設為 DNS_SERVER。CoreDNS 僅監聽 NAS 實驗室位址，請勿填回送位址。NAS_DNS2 可留空或填備援 DNS 的 IPv4 位址 |
| CORP_NAME、PROBE_NAME | 公司與公網完整名稱，與跳板機設定一致。受管主機須可用 getent ahostsv4 解析公司名稱 |
| MAIL_TEST_CMD | 由 NAS_SSH 帳號在 NAS 執行一次的測試寄信指令，成功須回傳 0。建議填已設好收件人的腳本路徑，勿放密碼。空白會提醒 owner 手動測試 |
| NAS_SSH、NAS_WEB、NAS_CACERT | SSH 別名、HTTPS 主機或網址與可驗證主機名稱的 CA 檔。restore-lease 不需要網頁網址或 CA。其他指令須提供 CA，回送位址的 HTTP 測試例外 |
| HELPER_DIR | restore-lease 使用的 NAS 小幫手絕對路徑，例如 `/share/DATA_POOL/nas-dhcp-helper`，須與 add-host 設定一致 |
| NAS_USER、NAS_PW_FILE | 使用網頁 API 時，帳號在終端機詢問，NAS_USER 為預設值（直接 Enter 採用）；兩步驟驗證碼輸入時會顯示，密碼不顯示。NAS_PW_FILE 留空時從終端機詢問，密碼檔須為 600。兩步驟驗證碼只從終端機輸入，失敗不重試 |
| DHCP_IF、LEASE_SEC、WAIT_SECONDS | NAS 介面、準備租期秒數（3600）、讀回重試秒數（30） |
| BACKUP_DIR | 管理電腦可寫的絕對路徑，目錄 700、備份 600 |
| DNS_HOSTS、DNS_SERVER、DOMAIN、GW_ALIAS | NAS 上 hosts 絕對路徑、DNS 位址、網域、精確名稱。兩個 IP 各須有一行，別名只出現一次。短名稱查詢時會加網域 |
| JUMP_SSH、TEST_HOST、SUDO_PW_FILE | 跳板機與測試機 SSH 別名、管理端單行 sudo 密碼檔。須為目前使用者擁有的 600 一般檔案，所有受管 sudo 帳號須適用同一份密碼 |
| PROBE_IP、CORP_PROBE | 公網 IPv4 須能直接以 IP 通過 HTTPS 憑證驗證。公司目標格式為 IPv4:TCP埠 |
| HOSTS_LIST | 每行一組名稱和 SSH 別名，以空白分隔，例如 `node node.example.net`。排除 NAS 與跳板機 |
| SYSLOG_HOST、SYSLOG_PORT | 保留給站點 syslog 設定，實際由跳板機既有 syslog 轉送 |
| ROUTER_USER、ROUTER_PW_FILE | 管理端相容鍵，可省略。實際只讀跳板機設定 |

| jump-gateway.conf 鍵 | 設定 |
| --- | --- |
| LAB_MAC、LAB_CON、LAB_NET | 實驗室網卡 MAC、NM 連線名稱、網段。每次按 MAC 找出介面 |
| GW、GW_METRIC、JUMP_DNS、CORP_NAME | 閘道、路由 metric（40，須低於 50）、resolved 全域 DNS 與公司測試名稱。全域路由網域 `~.`，請勿用 NAS 作為 JUMP_DNS，以免循環轉送。公司查詢須經 CORP_IF |
| UPLINK_CON、CORP_IF、CORP_NETS | 手機熱點連線、公司介面、逗號分隔的公司 CIDR |
| CORP_NETPLAN、CORP_ADDR | 公司 YAML 絕對路徑及來源 IPv4(公司側 DHCP 時填 `auto`)。檔案設為 `none` 略過公司規則 |
| CORP_SRC_RULE_PRIORITY、CORP_SRC_TABLE | 要移除的規則優先序（215）和路由表（217） |
| PROBE_IP、PROBE_NAME、PROBE_UNIT | HTTPS 位址、可解析名稱、現有監控 service 完整名稱 |
| ROLLBACK_MIN、SETTLE_SEC | 自動回復分鐘數與網卡等待秒數。回復時間須涵蓋NAS 寫入和全體續租 |

| corp-routes.conf 鍵 | 設定 |
| --- | --- |
| GW、JUMP、LAB_NET | 路由器、下一跳、實驗室網段，均排除於動態路由之外 |
| CORP_NETS_FILE | 固定路由 CSV 絕對路徑，預設 `/etc/lab-split/corp-nets.csv`。須為一般檔案，群組及其他人不可寫。使用工作站工具時保持預設路徑 |
| ROUTER_USER、ROUTER_PW_FILE、ROUTER_CACERT、ROUTER_FPR | 路由器帳號、跳板機上 root 擁有的 600 密碼檔、CA 路徑。CA 與伺服器憑證 SHA-256 指紋至少填一項，兩項都填則都驗證。指紋採 64 個十六進位字元，可每兩字元以冒號隔開 |
| ROUTE_PREFIX、MAX_ROUTES | 專用前綴（corp-）及受管上限（60）。勿與人工路由共用前綴 |
| GRACE_SEC、FULL_SEC、FAIL_ALERT | 動態寬限秒數（3600）、強制比對間隔秒數（3600）、連續失敗告警次數（5） |

將調整好的兩份跳板機設定、`corp-nets.csv`、`jump/jump-gateway.sh`、`jump/jump_gateway.py`、`gateway/corp-routes.sh`、`gateway/corp_routes.py` 安全複製到跳板機的 root 專用工作目錄。路由器密碼由 owner 直接在跳板機建立，管理電腦不需要持有。在該目錄以 root 執行下列命令。升級時也要更新設定並重跑 install 以更新 service。安裝 timer 後會開始同步，先確認前綴及固定路由。

```bash
install -d -m 700 /etc/lab-split
install -m 700 jump-gateway.sh corp-routes.sh /etc/lab-split/
install -o root -g root -m 600 corp-nets.csv /etc/lab-split/corp-nets.csv
install -m 600 jump_gateway.py jump-gateway.conf /etc/lab-split/
bash corp-routes.sh --config corp-routes.conf sync --dry-run
bash corp-routes.sh --config corp-routes.conf install
/etc/lab-split/corp-routes.sh sync
/etc/lab-split/corp-routes.sh status
/etc/lab-split/jump-gateway.sh apply --dry-run
```

## 公司網段名單

正本在 NAS 僅限管理者存取的 vault，預設為 `/share/nas-backup/vault/corp-routes/corp-nets.csv`。目錄權限 700，檔案 600。由 owner 在工作站用 `gateway/corp-nets.sh` 管理。**Notion 只是唯讀鏡像**，在 Notion 修改不會生效，下次同步會覆蓋。請只授予一般讀者檢視權限，讓整合帳號能讀寫專用資料來源。

CSV 只控制 SIM 路由器上指向跳板機的固定公司路由。動態 /32 仍從跳板機的 `corp_dyn` 取得。若新網段也要在跳板機分流，需另外更新下列兩份設定的 `CORP_NETS`，並依跳板機部署流程套用及檢查。

- `split-routing.conf` 讓 `split-routing.sh` 產生經公司閘道的 netplan 靜態路由及 nftables 的 `corp_static` 集合，供轉送與出口規則使用。
- `jump-gateway.conf` 讓 `jump_gateway.py` 驗證網段格式。檢查時只取第一個網段的第一個主機位址，確認路由走公司介面。這項檢查不會建立路由，也無法驗證後續每個網段。

### 工作站設定

準備 Bash、Python 3.9 以上、SSH 金鑰登入及 `cksum`。跳板機帳號須能用 sudo 備份、安裝、回復 CSV 及執行完整同步。設定檔依序使用 `CORP_NETS_CONF` 指定的檔案、`$XDG_CONFIG_HOME/nas_setup/corp-nets.conf` 或 `$HOME/.config/nas_setup/corp-nets.conf`。每行一個 `KEY=VALUE`，路徑請寫絕對路徑，不加引號。

| 鍵 | 用途 |
| --- | --- |
| NAS | NAS 的 SSH 別名 |
| DIR | NAS 正本目錄，預設 `/share/nas-backup/vault/corp-routes` |
| JUMP | 跳板機 SSH 別名 |
| SUDO_PW_FILE | 工作站上權限 600 的跳板機 sudo 密碼檔，單行，經 SSH 標準輸入傳遞 |
| NOTION_TOKEN_FILE | 工作站上權限 600 的單行整合 token 檔 |
| NOTION_DATA_SOURCE | Notion data source ID，請勿填入資料庫 ID |
| NOTION_API | 選填，預設使用 Notion 官方 API，測試時可指定假伺服器根網址 |

Notion 使用版本 `2025-09-03`。將「網段」設為 title，「用途」「申請人」「日期」「備註」都設為 rich_text。同步依網段新增或更新，正本沒有的列會封存。一次要封存超過三列或正本只剩表頭時，請先檢查正本，再視需要執行 `gateway/corp-nets.sh sync-to-notion --allow-removed`。這個選項只解除鏡像封存保護，無法把空名單套用到路由器。

### 首次匯入與日常操作

先把舊 `corp-routes.conf` 的 `CORP_NETS`、`EXTRA_ROUTES` 合併至 CSV，再移除這兩個鍵。使用 UTF-8，可含 BOM 或 CRLF。表頭必須是 `網段,用途,申請人,日期,備註`。每列保留五欄，只有網段必填。請填 IPv4 網路位址與前綴長度，單一位址視為 /32，不能重複。工作站按預設上限 60 筆檢查，跳板機會依實際 MAX_ROUTES 再驗證。完成上方安裝後，以同一份 CSV 首次匯入。重跑 import 會取代正本。

```bash
gateway/corp-nets.sh import --csv ../conf/corp-nets.csv
gateway/corp-nets.sh list
gateway/corp-nets.sh add --net 203.0.113.0/24 --purpose 範例 --applicant example --note 範例
gateway/corp-nets.sh remove --net 203.0.113.0/24
```

新增日期預設為今天，可用 `--date YYYY-MM-DD` 指定。修改會先核對讀取時的 cksum，舊檔備份為 `$DIR/backup/corp-nets.csv.YYYYmmdd-HHMMSS`，再以同目錄內的暫存檔原子替換。若正本已變動，請重新列出並核對後再操作。

寫回後，工具會備份跳板機舊檔為 `/etc/lab-split/corp-nets.csv.bak-時間`，安裝新檔並執行 `corp-routes.sh sync --full`。同步失敗會還原跳板機 CSV，NAS 保留新正本。請查明原因後執行 `gateway/corp-nets.sh apply` 重試，再執行 `gateway/corp-nets.sh sync-to-notion`。若只有 Notion 失敗，已套用的設定會保留，只需重跑後一個指令。

## Owner 操作手冊

### 現在先縮短租期

1. 暫停其他 DHCP 編輯。執行 `gateway/cutover.sh status`，記下原租期、閘道、host 數與兩張預設路由。完整設定也會查路由器與主機，切換前主機閘道仍是 JUMP 時會回傳非零。
2. 執行 `gateway/cutover.sh prepare --dry-run`，對照 DHCP 範圍、DNS、網域、WINS、TFTP、開機檔。只有租期應變動。
3. 執行 `gateway/cutover.sh prepare`，依提示登入。記下備份目錄，確認寫入前後 PID、租期與閘道。保留至少原租期長度的時間讓舊租約更新。
4. 若只要恢復原租期，執行 `gateway/cutover.sh restore-lease --seconds 86400`，將秒數換成備份的實際值。接受 600 到 604800 秒，請勿加前導零。

### 用 SSH 還原租期

先依 [DHCP 小幫手說明](../network/nas-dhcp-helper.md) 安裝或更新 NAS 上的 root 排程腳本。確認 `cutover.conf` 的 `NAS_SSH` 使用可寫入請求的帳號，並核對 `HELPER_DIR` 和 `DHCP_IF`。管理電腦須保留 repo 的 `network/nas-dhcp-client.sh`。

`restore-lease` 先在 `BACKUP_DIR` 保存快照，再以 SSH 金鑰送出 `lease N`，最多輪詢約 120 秒。收到 `status=ok` 後仍會讀回比對 DHCP 閘道、保留、其他介面欄位、兩個租期值、host 數與 dhcpd 程序。逾時或失敗時先核對備份、結果檔和 syslog，避免重複送件。

還原租期無須 NAS 網頁帳密或兩步驟驗證碼。`prepare` 縮短租期，以及 `cutover` 和 `rollback` 變更閘道，仍使用 NAS 網頁 API。

### SIM 移到路由器後

1. 保持管理電腦的實驗室連線，備妥本機主控台與驗證碼。確認跳板機已同步公司路由，CORP_PROBE 在其範圍內。單獨執行 preflight 不會同步，必要時先在跳板機執行 `/etc/lab-split/corp-routes.sh sync --full`。
2. 執行 `gateway/cutover.sh preflight`。確認 SIM 與介面 Up，測試機的 HTTPS 與公司 TCP 都 OK。兩條暫時 /32 逐一建立與移除，有 30 秒 systemd 計時器兜底。既有同目的地 /32 會阻止探測。
3. 執行 `gateway/cutover.sh cutover --dry-run` 核對順序。執行 `gateway/cutover.sh cutover` 並輸入 yes，`--yes` 可略過確認。工具先保存交易與 SSH 基準，執行 `sync --full`、重做 preflight、登入 NAS（含驗證碼），成功後才切換跳板機。接著用同一工作階段先改 DHCP，再一次寫入 NAS 自己的閘道、主要與備援 DNS（dns_type=1）。兩次寫入都保留目前租期。
4. 等候主機續租、DNS 搬移、再次驗證。每次 NAS 寫入和 strict、confirm 前確認跳板機已套用且計時器仍在等待。TEST_HOST 和原本 SSH 成功的每台主機都須通過。工具經 NAS_SSH 分別執行 `getent hosts` 查 CORP_NAME 和 PROBE_NAME，兩者都須成功，再執行 MAIL_TEST_CMD。解析或寄信指令失敗即停止。最後啟用 strict，再由管理端執行 confirm 停止跳板機計時器。任一步 NG 即停，保留輸出與備份。排除問題後，可用 `gateway/cutover.sh cutover --from 步驟` 續跑同一筆交易。起點必須是第一個未完成的步驟，之前的步驟都須有完成紀錄，起點及後續步驟都不能已完成。已有任何 rollback 紀錄或已完成 confirm 的交易無法續跑。若 strict 成功但 confirm 失敗，可用 `--from confirm`。續跑範圍包含 dhcp 或 nas 時會自動補登入 NAS。計時器只回復跳板機，不會回復 NAS。
5. 執行 `gateway/cutover.sh status` 和 `gateway/renew-leases.sh verify`。依下表驗收。`confirm` 前若受保護設定改變，跳板機檢查會失敗。`confirm` 成功後，`status` 不再比對三張 nft 表（`lab_egress`、`lab_split`、`lab_guard`）、其他 netplan 檔案、`sshd -T` 輸出及 `/etc/default/lab-split`的雜湊。重跑跳板機的 `apply` 後，會重新比對原快照，直到再次確認成功。

可修改 sshd、更新分流規則或編輯 `/etc/default/lab-split`。切換後仍須保持手機熱點連線停用，固定 `CORP_ADDR` 時不得恢復舊公司來源規則，也不要直接重跑會切回熱點上行的 `split-routing.sh here`。請勿改動 `CORP_NETPLAN` 的其他內容，否則還原時會拒絕覆寫公司 YAML。

跳板機的 `rollback` 還原實驗室連線欄位、熱點自動連線與啟用狀態、指定的公司 YAML、`/etc/default/lab-split`、監控與 sysctl，並移除切換時新增的全域 DNS 設定。它不會從快照還原 sshd、上述三張 nft 表或其他 netplan 檔案。

| 項目 | 通過條件 |
| --- | --- |
| NAS | DHCP 的 option routers、main、table 20002 都指向 GW，保留位址與 host 數未變 |
| DNS | 向 DNS_SERVER 查 GW_ALIAS 正解只有 GW，NAS 系統解析器能查到公司及公網名稱 |
| 寄信 | owner 確認收到測試信。未設定 MAIL_TEST_CMD 時由 owner 從 NAS 手動寄信驗收 |
| 跳板機 | `/etc/lab-split/jump-gateway.sh check` 成功，lab-nohairpin.service 和 corp-routes.timer 啟用。固定 `CORP_ADDR` 時沒有來源規則，`auto` 時來源規則符合公司側目前位址 |
| 用戶端 | 預設閘道 GW、HTTPS 正常、公司服務可達。Wi-Fi 裝置必要時重新連線，離線清單上線後重跑 verify |

### 還原

**要回到手機熱點，必須先把 SIM 插回手機。** 即使沒有外網，只要管理端仍能連實驗室 SSH、NAS 與 DNS，就能還原。

```bash
gateway/cutover.sh rollback --dry-run
gateway/cutover.sh rollback
```

依序關閉 strict、從交易快照還原 NAS 原 DNS 類型與兩個位址、將 NAS 閘道與 DHCP 閘道還原至 JUMP、搬回 DNS、回復跳板機快照、續租。使用交易原租期，保留路由器公司路由。跳板機移除防迴圈服務與 dispatcher，停用 corp-routes.timer 並停止同步服務，下次 apply 再啟用計時器。續租只驗證路由和來源，不依賴外網。失敗項目會彙總，修正後再跑。SIM 若仍在路由器，監控恢復後可能寄出 DOWN 告警。原本啟用的熱點無法連線時回傳非零，保留快照，待 SIM 插回手機並開啟熱點後重跑 rollback。

## 工具與監控

- 切換前在專用 BACKUP_DIR 的時間目錄保存兩份 nm 設定、dhcpd 執行設定、main、rule 和 table 20002。`current.json` 保存原始 nm_dhcpd.conf、nm.conf 目標介面鍵值、完整 dhcpd 執行設定、主機基準和步驟紀錄。成功還原才移除 current.json。缺少交易時會警告並使用現況，無法推知原 DNS。
- 兩次寫入都逐鍵比對 nm_dhcpd.conf 目標介面與各區段 reserved_ip，核對 runtime 的 routers、預設與最長租期、host 數、PID 對應設定檔，以及 main 和 table 20002 的預設下一跳。還原有交易時另比對完整 runtime 文字。nm.conf 只比對目標介面全部鍵值，預期變更限 default_gateway 和 domain_name_server4_type、domain_name_server4_1、domain_name_server4_2。網卡 speed 為 0 時送出 auto，讀回仍須為 0，其他合法速率維持原值。prepare 和 restore-lease 只比對 DHCP 介面、reserved_ip、上述 runtime 欄位與程序。API 輪詢回 timeout 仍須通過讀回。
- hosts 在管理端另存，NAS 同目錄保留 `.bak-時間-gateway`。寫入後比對全文並查 DNS，失敗自動恢復。rollback 使用交易記錄的完整副本，切換期間請勿另改 hosts。
- `gateway/renew-leases.sh renew` 最多並行四台。依 LAB_NET 唯一本機 IPv4 選介面，systemd-run 延後兩秒執行 NM connection up 或 networkd renew。20 秒後檢查介面預設閘道、外網路由的介面與來源、HTTPS 與公司名稱。切換時基準外主機列待驗證，TEST_HOST 必驗。完整 status 重新查主機、跳板機、路由器、NAS 及 DNS，列成功、失敗、待驗證數。驗證失敗或主機零成功時回傳非零。只設定 NAS 時 status 僅查 NAS。

- 跳板機 `/etc/lab-split/corp-routes.sh` 支援 install、sync、sync --full、sync --dry-run、status、router-status、uninstall。預覽只列固定路由和上限。每分鐘同步，期望未變且上次成功時只在 FULL_SEC 到期重新登入比對。--full 略過快取讀取全部靜態路由。只管理指定前綴，由大到小刪 Index，每次寫入更新工作階段金鑰。
- `/var/lib/lab-split/corp-routes.json` 保存首次、最近看見與首次確認缺席的時間。僅採用 RFC1918 且未被固定網段涵蓋的動態 IP，超量優先保留固定及最近看到的項目。corp_dyn 沒有 timeout。仍在集合的位址不因時間過期，首次確認缺席後滿 GRACE_SEC 才移除，再出現就取消倒數。全程不寫 nft。
- 日誌標籤為 corp-routes。路由增刪使用 daemon.info。超量捨棄 IP、路由器登出失敗與狀態檔重建使用 daemon.warning。狀態檔重建後動態路由會重新學習。檢查 `/var/lib/node-exporter-textfile/corp_routes.prom` 的 corp_routes_sync_ok、corp_routes_consecutive_failures、corp_routes_count、corp_routes_last_success_timestamp_seconds。每次同步失敗都記錄連續失敗次數。連續失敗達到 FAIL_ALERT 時記一次 daemon.err，觸發 NAS 寄一封發生信，其餘失敗記 daemon.info。若已寄發生信，首次同步成功時再記一次 daemon.err，觸發 NAS 寄一封恢復信。未達門檻就恢復時只以 daemon.info 記錄「路由同步已恢復」。狀態檔寫入成功後才送出，寫入失敗時先不寄，下次同步再試。恢復後將次數歸零，清除告警旗標與首次失敗時間。同步失敗的退出碼 75 由 systemd 視為成功，手動同步與切換仍會因非零退出碼停止。uninstall 先對存在的 timer 執行 systemctl disable --now，對存在的 service 執行 systemctl stop，再以 flock 取得獨佔鎖，登入路由器刪除名稱以 `ROUTE_PREFIX` 開頭的全部路由。成功後刪除狀態檔與 metric，保留設定，移除 timer 與 service，執行 systemctl daemon-reload，最後才移除已安裝的 `corp_routes.py`。`GW` 或 `ROUTE_PREFIX` 和上次同步時不同就停止、不做任何變更，要先改回原設定。若路由器操作失敗，timer 已停用，腳本與 unit 檔仍保留，修復連線後可重跑 `/etc/lab-split/corp-routes.sh uninstall`。
  - 發生信範例為 `Corp routes sync failing: 5 failures in a row since 2026-01-02 03:04.`
  - 恢復信範例為 `Corp routes sync recovered at 2026-01-02 03:15 (failing since 2026-01-02 03:04).`
  - 兩封信都使用本機時區。若升級時仍在連續失敗中，舊狀態檔缺少 `since`，就以升級後首次同步的時間補上。

## 限制與測試

QTS 寫入介面依網頁流程實作，尚未在真機驗證。若讀回失敗，先比對備份，再決定是否重跑。SIM 路由器實測至少能存 80 條，預設受管上限 60，仍需替人工路由保留空間。若某公網服務日後確認只接受公司來源，加入公司網段 CSV，並確認既有公司分流流程也涵蓋該目的地。

在有 Docker 的環境從 repo 根目錄執行 `bash gateway/test/run.sh` 與 `bash jump/test/run.sh`。前者用假 NAS、假路由器與 SSH 替身，後者沿用隔離網路的跳板機測試環境。
