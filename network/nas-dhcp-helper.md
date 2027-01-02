# NAS 的 DHCP 小幫手(nas-dhcp-helper)

[add-host.sh](add-host.md) 新增或移除 NAS 內建 DHCP 保留，以及 [gateway 的 restore-lease](../gateway/README.md#用-ssh-還原租期) 還原租期時，不用登入 NAS 網頁、不用密碼和兩步驟驗證碼，add-host 本身也不需要 root。

## 目錄

- [運作方式](#運作方式)
- [安裝、檢查、移除](#安裝檢查移除)
- [為什麼這樣比較安全](#為什麼這樣比較安全)
- [請求格式與檢查](#請求格式與檢查)
- [NAS 上的檔案](#nas-上的檔案)
- [限制](#限制)
- [測試](#測試)

## 運作方式

```
管理電腦 add-host.sh ──ssh(一般管理帳號)──▶ requests/<id>.req   「add 名稱 MAC IP」一行
                                              │
                       root 排程每分鐘 ──▶ nas-dhcp-helper-root.sh
                                              │ 驗證通過才呼叫
                                              ▼
                    /var/cache/netmgr/<數字>_dhcp_set_reserved_ips_temp.json
                    qs_util -M dhcp -A set_reserved_ips -I <網卡> --file_path <上面的檔>
                              (NAS 網頁「保留的 IP」按套用時走的同一條路)
                                              │
add-host.sh 讀回 ◀── results/<id>.res   status=ok|error、qs_util 結束碼
```

1. add-host 和 restore-lease 共用 `nas-dhcp-client.sh`，用一般 ssh 把一行請求放進 `requests/`(先寫暫存名稱再改名，小幫手不會讀到寫一半的檔)。
2. root 排程每分鐘啟動小幫手，一次最多跑約 55 秒、每 2 秒看一次有沒有新請求，所以通常幾秒內處理。
3. 新增或刪除保留時，小幫手驗證請求，合法才照 NAS 網頁的做法寫一個只含這一筆的暫存檔(`{"POST"|"DELETE": [{名稱、IP、MAC、網卡}]}`),呼叫 NAS 自己的 `qs_util -A set_reserved_ips`,再讀回 `nm_dhcpd.conf`、產生出來的 dhcpd 設定，跑 `dhcpd -t`、確認 dhcpd 在跑，並把這兩個設定檔的權限恢復成呼叫前的樣子(只去掉群組與別人可寫;QTS 寫入後會變成 666;呼叫前檔案不存在就設成 644),讀回確認。寫入後被中斷(TERM、INT、HUP)時結束前也會修正。
4. 結果寫到 `results/<id>.res`,每筆請求送一筆 syslog(local0.notice,不會觸發寄信的錯誤等級)。
5. 還原租期時，小幫手改用 `qs_util -M dhcp -A edit`。管理電腦收到成功結果後會再次讀回驗證。
6. add-host 讀到結果後照原本的流程讀回驗證，再改 DNS、ssh。

## 安裝、檢查、移除

在管理電腦(repo 根目錄)執行，設定檔和 add-host 共用(`conf/add-host.conf`):

```bash
bash network/nas-dhcp-helper.sh install     # 安裝或更新，會在 NAS 上用 sudo,需要 NAS 管理帳號的密碼(只有這一步要)
bash network/nas-dhcp-helper.sh status      # 唯讀檢查，不用密碼
bash network/nas-dhcp-helper.sh uninstall   # 移除排程和資料夾(要 sudo 密碼)
```

- sudo 執行的是一段固定的啟動指令：它先把 NAS 暫存資料夾裡的安裝腳本讀進記憶體，和這台電腦算的 sha256 比對，相同才執行讀進來的內容(等密碼時暫存檔被換掉也不會執行);腳本與 `helper.conf` 在安裝時也各自比對 sha256。
- 沒給 `--sudo-password-file` 時，sudo 會在終端機問密碼(輸入時看不到)。密碼錯會失敗，不要一直重試，NAS 會記錄登入失敗。
- `install` 與 `uninstall` 先把 `/etc/config/crontab`、crond 的 spool(`install` 再加 `nm_dhcpd.conf`、dhcpd 設定)備份到 NAS 的 `/share/nas-backup/root-cron-backup/dhcp-helper-<時間>.<亂數>/`(只有 root 能讀)。`root-cron-backup` 是符號連結、不是 root 的、別人可寫或有寫入 ACL 時不安裝，也不改它的權限;還沒有時建成 root 700(上一層要先存在)。
- 同一份設定再跑一次 `install` 不改排程與腳本(每次仍會留一份備份);腳本有更新時只換腳本。排程行原地取代，其他排程的順序不變;`HELPER_DIR` 換了路徑時，舊路徑的那行也會拿掉，排程維持一行。
- `HELPER_DIR` 已經存在時，只有看起來就是小幫手的資料夾(root 擁有、裡面只有小幫手的檔案、`helper.conf` 的 `DIR` 是它自己、`work`/`results` 是 root 的、`requests` 是設定的帳號)才接手更新;其他情況停下，不改它的擁有者和權限。上次只建了一半的資料夾可以續裝。
- `uninstall` 先確認資料夾裡只有小幫手的檔案(包括執行中留下的請求、結果、鎖),有不認得的東西就整個停下，排程也不動;確認後才拿掉排程，等正在跑的小幫手結束，再逐一刪掉小幫手的檔案和空資料夾，不用 `rm -rf`。
- crontab 和 spool 用「同資料夾寫暫存檔再換名」更新，權限與擁有者不變;寫入失敗就停下、不會說安裝完成，spool 失敗時會把已改的 crontab 還原。
- NAS 回傳的暫存資料夾名稱格式不對時直接停下，不拿它去執行任何指令。
- `status` 檢查:資料夾與檔案的擁有者和權限、上層資料夾只有 root 可寫、沒有寫入 ACL、腳本與 repo 相同、`helper.conf` 與這台電腦的設定檔算出來的相同、crontab 裡(不算註解)排程剛好一行、小幫手 3 分鐘內執行過。
- `uninstall` 只處理檔名是英數字與 `._-` 的項目，遇到含換行、空白等特殊字元的檔名就停下，不刪任何東西。
- `EXCLUDE` 的每一項要是 1~254 的數字，前導零照十進位處理(`046` 是 46)。
- 排程和 [nas-root-cron](../backup/README.md) 一樣寫在 `/etc/config/crontab`(重開機後 QTS 會從這裡重建 crond 的 spool),同時更新 spool 並通知 crond 重新載入。

設定檔項目:

| 項目 | 說明 |
|---|---|
| `HELPER_DIR` | 小幫手在 NAS 上的資料夾。**上層每一層都要只有 root 可寫**(例如儲存池的根目錄),安裝時會檢查，不符合就不裝。直接上層不能是 `/tmp` 這類 sticky 的公用資料夾,更上層的 sticky 資料夾(例如 `/share`)可以 |
| `HELPER_NET` | 實驗室網段的前三段，例如 `192.0.2`。add-host 在 `helper` 模式也會用它和 `HELPER_RANGE` 先擋小幫手不會接受的 IP |
| `HELPER_RANGE` | 可以保留的最後一段號碼範圍，例如 `4-149`。DHCP 動態範圍、閘道、DNS 不管在不在範圍內都不能保留 |
| `EXCLUDE` | 和 add-host 同一個項目;這些號碼小幫手也拒絕 |
| `DHCP_IF`、`DHCP_CONF`、`DHCPD_CONF`、`DHCPD_BIN`、`DHCPD_PID` | 和 add-host 相同 |
| `SYSLOG_HOST`、`SYSLOG_PORT` | 小幫手用 TCP 直接送 syslog 的位置 |

## 為什麼這樣比較安全

管理帳號用 SSH 金鑰送件，請妥善保護金鑰。

- **限制輸入**。root 排程只接受下列兩種格式，每個欄位先用白名單檢查。請求內容不當成指令執行，租期請求也不能指定網卡、閘道或 DNS。
- **root 不寫使用者可寫的地方**:請求資料夾只有管理帳號能寫，小幫手先把請求檔搬進只有 root 能進的工作資料夾再讀;結果寫在只有 root 能寫的 `results/`。符號連結、硬連結、別人的檔案、過大的檔案都拒絕。
- **小幫手本身換不掉**:腳本、設定檔與上層資料夾都只有 root 可寫;安裝與每次執行都會檢查(擁有者、群組與別人可寫、寫入 ACL;每次執行先檢查腳本和設定檔才讀設定,`requests/` 也不能讓其他帳號寫),不符合就不執行。
- **改的是 NAS 自己的工具**:實際修改交給 QTS 的 `qs_util`,採用網頁後端對應的操作，不自己編輯設定檔。
- **每次只新增或刪除一筆保留**:暫存檔裡只有這一筆的新增或刪除;改完後其他保留、動態範圍、閘道、DNS 都要和改之前完全相同，否則回 error 並在 syslog 記錄，讓管理者對照備份處理(小幫手不會自動改回去)。

小幫手讓 add-host 這條日常路徑不需要密碼和 root。管理帳號的保護靠 SSH 金鑰與密碼。

## 請求格式與檢查

一個請求檔 `requests/<id>.req`,`<id>` 只能是英數字、`_`、`-`(最多 64 字),內容一行:

```
add node-05 02:00:00:00:00:05 192.0.2.47
del node-05 02:00:00:00:00:05 192.0.2.47
lease 86400
```

| 欄位 | 規則 |
|---|---|
| 動作 | `add` 或 `del` 後接名稱、MAC、IP，`lease` 後只接秒數 |
| 秒數 | 600 到 604800 的十進位整數，無前導零，與 `lease` 間只有一個空格 |
| 名稱 | 小寫英數字與 `-`,1~32 字，開頭結尾不能是 `-` |
| MAC | `aa:bb:cc:dd:ee:ff` 小寫、冒號分隔;不能是群播或全 0 |
| IP | `HELPER_NET` 網段、`HELPER_RANGE` 範圍內、不是動態範圍、閘道、DNS、`EXCLUDE` |

- `add`:名稱、MAC、IP 任一個已經保留給別的項目就拒絕;三個都一樣就回 ok、不呼叫 `qs_util`。
- `del`:三個都要和現有保留完全相同才刪;本來就沒有就回 ok。
- `lease` 從現有介面讀取設定。非空的 IP 欄位須為 IPv4，設定次要 DNS 前須先設定主要 DNS。網域只接受英數字、點和連字號，開機檔名另可含底線和斜線，兩者都不可用連字號開頭。通過檢查後用陣列逐項傳給 `qs_util -M dhcp -A edit`，對應 NAS 的 `PUT /api/dhcpd`。
- 寫入前在 `work/backup-<時間>-<隨機字串>/` 以 `nm_dhcpd.conf` 和 `dhcpd_<網卡>.conf` 備份兩份設定檔，目錄權限 700、檔案 600。寫入後恢復原設定檔權限，核對 `max_lease_time`、`default-lease-time`、`max-lease-time`，確認其他網路設定與所有保留不變，並比對 dhcpd 設定的動態範圍、閘道、DNS 與所有 `host` 區塊。租期已相同也會檢查 dhcpd 設定和程序，通過才回「沒有變更」。
- `qs_util` 回 0 之後仍要讀回確認，設定沒變、其他保留或 DHCP 設定被改到、`dhcpd -t` 沒過或 dhcpd 沒在跑都回 error。
- 「已經有」或「本來就沒有」而不呼叫 `qs_util` 時，也要 dhcpd 設定裡有(或沒有)對應的 host 區塊、`dhcpd -t` 通過、dhcpd 在跑才回 ok。
- 每次處理前自己讀 `nm_dhcpd.conf`:`ifname` 是 `DHCP_IF` 而且有動態範圍的區段要剛好一份、DHCP 要啟用、遮罩要是 /24、動態範圍兩端都要在 `HELPER_NET` 網段內，不符合就拒絕(網段換了要重新 `install`)。
- `reserved_ip` 用嚴格的 JSON 解析(欄位順序、空白不拘);看不懂的內容(跳脫字元、巢狀值、缺欄位、名稱有英數字與 `._-` 以外的字元)整筆拒絕，不會當成沒有保留。同時有完全相同與部分衝突的保留時也拒絕。
- dhcpd 是否在跑，先用 PID 檔與 `/proc/<pid>/cmdline` 的完整命令列確認，不行再用 `ps w`(避免 busybox 的 `ps` 截斷)。
- 同時只跑一個(鎖是 `work/lock/`);鎖裡沒有 PID 時當成別人剛建立，超過 2 分鐘才當成殘留清掉。

結果檔 `results/<id>.res`:

```
status=ok
rc=0
msg=add node-05 02:00:00:00:00:05 192.0.2.47 完成
restarted=yes
perm=checked
```

`rc` 是 `qs_util` 的結束碼(驗證就沒過時是 `-`);`restarted` 表示 dhcpd 的 PID 有沒有換;`perm` 是 `checked` 表示寫入後已把檔案權限恢復成呼叫前的樣子並讀回確認，`failed` 表示沒辦法恢復(這時 status 一定是 error)。結果檔保留 7 天。

## NAS 上的檔案

| 路徑 | 擁有者 / 權限 | 用途 |
|---|---|---|
| `<HELPER_DIR>/` | root 755 | 小幫手資料夾 |
| `<HELPER_DIR>/nas-dhcp-helper-root.sh` | root 755 | 小幫手 |
| `<HELPER_DIR>/helper.conf` | root 644 | 網段、範圍、保護號碼、允許的帳號 uid |
| `<HELPER_DIR>/requests/` | 管理帳號 700 | 請求 |
| `<HELPER_DIR>/work/` | root 700 | 處理中的請求、鎖 |
| `<HELPER_DIR>/results/` | root 755 | 結果與 `.last-run` |
| `/etc/config/crontab` | root 644 | `* * * * * /bin/bash <HELPER_DIR>/nas-dhcp-helper-root.sh run` |

## 限制

- 處理時間最長約 1 分鐘(排程每分鐘一次);restore-lease 等約 120 秒，add-host 預設等 150 秒，等不到就收回請求並報錯。
- 只處理一張網卡(`DHCP_IF`)與一個 /24 網段。
- NAS 套用 DHCP 設定(新增或刪除保留、改租期)都會重新啟動 DHCP,動態範圍的租約紀錄可能不見(2027-01-01 觀察到，原因未確定)。影響：
  - 個人裝置續租時可能換 IP。DHCP 發位址前會先 ping,開機中的裝置不會被重複分配，關機或不回 ping 的裝置擋不住。
  - 固定保留的主機不受影響。
  - 這是 NAS 內建的行為，小幫手不另外處理。多台主機同時新增時，把 DHCP 變更合併成一次寫入，減少重新啟動。
- 安裝、更新、移除要用 sudo 一次。
- `qs_util` 不是 QNAP 公開文件的指令(語法來自 NAS 的 netmgr API 定義檔與網頁後端程式),韌體更新後若行為改變，小幫手會在讀回確認時回 error,不會只看結束碼。
- QTS 的 `qs_util -A add_reserved_ip` 只接受 DHCP 動態範圍內的 IP,範圍外的會失敗但結束碼仍是 0,所以小幫手不用它，改走網頁的 `set_reserved_ips`(2026-12-29 在 QuTS hero 上確認)。

## 測試

```bash
test/run.sh network/test/nas-dhcp-helper.bats network/test/nas-dhcp-helper-install.bats
```

`qs_util`、dhcpd、ssh、sudo 都用假指令代替，不會連到 NAS。
