# NAS 的 DHCP 小幫手(nas-dhcp-helper)

讓 [add-host.sh](add-host.md) 新增或移除 NAS 內建 DHCP 的保留時，不用登入 NAS 網頁、不用密碼和兩步驟驗證碼，add-host 本身也不需要 root。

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

1. add-host 用一般 ssh 把一行請求放進 `requests/`(先寫暫存名稱再改名，小幫手不會讀到寫一半的檔)。
2. root 排程每分鐘啟動小幫手，一次最多跑約 55 秒、每 2 秒看一次有沒有新請求，所以通常幾秒內處理。
3. 小幫手驗證請求，合法才照 NAS 網頁的做法寫一個只含這一筆的暫存檔(`{"POST"|"DELETE": [{名稱、IP、MAC、網卡}]}`),呼叫 NAS 自己的 `qs_util -A set_reserved_ips`,再讀回 `nm_dhcpd.conf`、產生出來的 dhcpd 設定，跑 `dhcpd -t`、確認 dhcpd 在跑，把這兩個設定檔權限改回 644(QTS 寫入後會變成任何人可寫)。
4. 結果寫到 `results/<id>.res`,每筆請求送一筆 syslog(local0.notice,不會觸發寄信的錯誤等級)。
5. add-host 讀到結果後照原本的流程讀回驗證，再改 DNS、hosts、ssh。

## 安裝、檢查、移除

在管理電腦(repo 根目錄)執行，設定檔和 add-host 共用(`conf/add-host.conf`):

```bash
bash network/nas-dhcp-helper.sh install     # 安裝或更新，會在 NAS 上用 sudo,需要 NAS 管理帳號的密碼(只有這一步要)
bash network/nas-dhcp-helper.sh status      # 唯讀檢查，不用密碼
bash network/nas-dhcp-helper.sh uninstall   # 移除排程和資料夾(要 sudo 密碼)
```

- 沒給 `--sudo-password-file` 時，sudo 會在終端機問密碼(輸入時看不到)。密碼錯會失敗，不要一直重試，NAS 會記錄登入失敗。
- `install` 先把 `/etc/config/crontab`、crond 的 spool、`nm_dhcpd.conf`、dhcpd 設定備份到 NAS 的 `/share/nas-backup/root-cron-backup/dhcp-helper-<時間>/`(只有 root 能讀)。
- 同一份設定再跑一次 `install` 不改任何東西;腳本有更新時只換腳本，排程維持一行。
- `status` 檢查:資料夾與檔案的擁有者和權限、腳本與 repo 相同、crontab 裡排程剛好一行、小幫手 3 分鐘內執行過。
- 排程和 [nas-root-cron](../backup/README.md) 一樣寫在 `/etc/config/crontab`(重開機後 QTS 會從這裡重建 crond 的 spool),同時更新 spool 並通知 crond 重新載入。

設定檔項目:

| 項目 | 說明 |
|---|---|
| `HELPER_DIR` | 小幫手在 NAS 上的資料夾。**上層每一層都要只有 root 可寫**(例如儲存池的根目錄),安裝時會檢查，不符合就不裝 |
| `HELPER_NET` | 實驗室網段的前三段，例如 `192.0.2` |
| `HELPER_RANGE` | 可以保留的最後一段號碼範圍，例如 `4-149`。DHCP 動態範圍、閘道、DNS 不管在不在範圍內都不能保留 |
| `EXCLUDE` | 和 add-host 同一個項目;這些號碼小幫手也拒絕 |
| `DHCP_IF`、`DHCP_CONF`、`DHCPD_CONF`、`DHCPD_BIN`、`DHCPD_PID` | 和 add-host 相同 |
| `SYSLOG_HOST`、`SYSLOG_PORT` | 小幫手用 TCP 直接送 syslog 的位置 |

## 為什麼這樣比較安全

小幫手是用 root 執行沒錯，差別在於 **root 只做一件事，而且輸入由它自己檢查**:

- **root 留在小幫手裡**:add-host 和管理帳號不用拿到 root,也不用存 NAS 密碼或兩步驟驗證碼。以前用網頁 API 要登入一個完整的管理 session,那個 session 能改 NAS 的任何設定;現在交出去的只有一行文字。
- **請求只能要求 DHCP 保留**:小幫手只認 `add|del 名稱 MAC IP` 這一種格式，每個欄位用白名單比對，不符合就拒絕，請求內容不會被當成指令執行，也不會原樣寫進結果或 syslog。最壞的情況是有人塞進或刪掉一筆範圍內的保留(刪除要名稱、MAC、IP 三個都對)。
- **root 不寫使用者可寫的地方**:請求資料夾只有管理帳號能寫，小幫手先把請求檔搬進只有 root 能進的工作資料夾再讀;結果寫在只有 root 能寫的 `results/`。符號連結、硬連結、別人的檔案、過大的檔案都拒絕。
- **小幫手本身換不掉**:腳本、設定檔與上層資料夾都只有 root 可寫;安裝與每次執行都會檢查，不符合就不執行。
- **改的是 NAS 自己的工具**:實際修改交給 QTS 的 `qs_util`,而且用的是網頁「保留的 IP」同一條路，不自己編輯設定檔。
- **只動一筆**:暫存檔裡只有這一筆的新增或刪除;改完後其他保留、動態範圍、閘道、DNS 都要和改之前完全相同，否則回 error 並在 syslog 記錄，讓管理者對照備份處理(小幫手不會自動改回去)。

要注意的是：管理帳號本來就能用 sudo(要密碼)取得 root。小幫手不是用來限制這個帳號，而是讓 add-host 這條日常路徑不需要密碼和 root;帳號本身的保護仍然靠 SSH 金鑰與密碼。

## 請求格式與檢查

一個請求檔 `requests/<id>.req`,`<id>` 只能是英數字、`_`、`-`(最多 64 字),內容一行:

```
add node-05 02:00:00:00:00:05 192.0.2.47
del node-05 02:00:00:00:00:05 192.0.2.47
```

| 欄位 | 規則 |
|---|---|
| 動作 | `add` 或 `del` |
| 名稱 | 小寫英數字與 `-`,1~32 字，開頭結尾不能是 `-` |
| MAC | `aa:bb:cc:dd:ee:ff` 小寫、冒號分隔;不能是群播或全 0 |
| IP | `HELPER_NET` 網段、`HELPER_RANGE` 範圍內、不是動態範圍、閘道、DNS、`EXCLUDE` |

- `add`:名稱、MAC、IP 任一個已經保留給別的項目就拒絕;三個都一樣就回 ok、不呼叫 `qs_util`。
- `del`:三個都要和現有保留完全相同才刪;本來就沒有就回 ok。
- `qs_util` 回 0 之後仍要讀回確認，設定沒變、其他保留或 DHCP 設定被改到、`dhcpd -t` 沒過或 dhcpd 沒在跑都回 error。

結果檔 `results/<id>.res`:

```
status=ok
rc=0
msg=add node-05 02:00:00:00:00:05 192.0.2.47 完成
restarted=yes
modefix=nm_dhcpd.conf:666 dhcpd_eth0.conf:666
```

`rc` 是 `qs_util` 的結束碼(驗證就沒過時是 `-`);`restarted` 表示 dhcpd 的 PID 有沒有換;`modefix` 列出被改回 644 的檔案與原本的權限。結果檔保留 7 天。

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

- 處理時間最長約 1 分鐘(排程每分鐘一次);add-host 預設等 150 秒，等不到就收回請求並報錯。
- 只處理一張網卡(`DHCP_IF`)與一個 /24 網段。
- 安裝、更新、移除要用 sudo 一次。
- `qs_util` 不是 QNAP 公開文件的指令(語法來自 NAS 的 netmgr API 定義檔與網頁後端程式),韌體更新後若行為改變，小幫手會在讀回確認時回 error,不會只看結束碼。
- QTS 的 `qs_util -A add_reserved_ip` 只接受 DHCP 動態範圍內的 IP,範圍外的會失敗但結束碼仍是 0,所以小幫手不用它，改走網頁的 `set_reserved_ips`(2026-12-29 在 QuTS hero 上確認)。

## 測試

```bash
test/run.sh network/test/nas-dhcp-helper.bats network/test/nas-dhcp-helper-install.bats
```

`qs_util`、dhcpd、ssh、sudo 都用假指令代替，不會連到 NAS。
