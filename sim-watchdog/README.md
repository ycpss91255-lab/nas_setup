# SIM 路由器斷線監控

NAS 每分鐘檢查對外連線。連續斷線 10 分鐘時，先保存 Zyxel NR5103E 的狀態與紀錄，再透過 API 重開路由器，並由 NAS Syslog 寄送英文告警信。相關議題見 #490。

## 目錄

- [運作流程](#運作流程)
- [需求](#需求)
- [設定檔](#設定檔)
- [安裝、檢查與移除](#安裝檢查與移除)
- [告警信](#告警信)
- [存證](#存證)
- [限制](#限制)
- [測試](#測試)

## 運作流程

1. NAS 以 root 每分鐘執行一次。若距上次執行超過 180 秒，重新計算斷線時間並清除登入失敗時間。
2. 逐一 ping 目標。若全部失敗，再查詢 DNS 的 A 紀錄。任一 ping 成功或 DNS 查詢成功且回傳 IPv4 位址，就視為連線正常。
3. 首次斷線時記下時間。未滿 10 分鐘就恢復，只記錄恢復時間。
4. 連續斷線滿 10 分鐘後，檢查自動重開是否已停止、上次重開時間與登入重試間隔。
5. 登入路由器後保存七份資料。單項擷取失敗會留下紀錄，繼續擷取其他項目。
6. 先將重開時間寫入狀態檔，再送出重開請求並登出。即使請求逾時也進入驗證，不重送。
7. 每分鐘確認連線。重開後滿 5 分鐘仍斷線就告警並停止自動重開。連線恢復時清除本次斷線狀態，保留上次重開時間。

## 需求

- 工作站可透過 SSH 登入 NAS 管理員帳號，該帳號可使用 sudo。
- 安裝前先在 NAS 的 vault 建立路由器管理員密碼檔，檔案只放密碼，限制為 root 可讀。設定檔只填路徑。
- NAS 需有 Bash 3.2、ping、dig、curl、base64、sha256sum，並能連到路由器管理介面。
- [NAS Syslog](../syslog/) 需啟用 TCP 接收並設定錯誤等級的寄信通知。

## 設定檔

在 repo 根目錄複製範例，再依環境修改。NAS 會以 root 載入設定檔，請確認內容可信。

```bash
cp sim-watchdog/sim-watchdog.conf.example sim-watchdog/sim-watchdog.conf
```

| 欄位 | 說明 |
|---|---|
| `INSTALL_DIR` | NAS 專用安裝目錄，使用絕對路徑。狀態檔位於其下的 `state/state` |
| `ROUTER_URL` | 路由器管理介面網址，結尾不加斜線 |
| `ROUTER_USER` | 路由器管理員帳號 |
| `ROUTER_PASSWORD_FILE` | NAS 上 vault 內的路由器密碼檔絕對路徑 |
| `PING_TARGETS` | 以空格分隔的 ping 目標，整串加雙引號 |
| `DNS_SERVER` | 指定的 DNS 伺服器 |
| `DNS_NAME` | 用於查詢 A 紀錄的網域名稱 |
| `SYSLOG_HOST` | NAS 自己的區網 IP,不能填 127.0.0.1 等本機位址(NAS Syslog 伺服器會丟掉本機送來的紀錄);傳送失敗時改用本機 logger |
| `SYSLOG_PORT` | Syslog TCP 連接埠，預設 514 |
| `OUTAGE_DIR` | NAS 上保留存證的絕對路徑，放在安裝目錄外 |
| `DOWN_MINUTES` | 連續斷線門檻，預設 10 分鐘 |
| `VERIFY_MINUTES` | 重開後等待恢復的時間，預設 5 分鐘 |
| `REBOOT_INTERVAL_MINUTES` | 兩次重開的最短間隔，預設 60 分鐘 |
| `LOGIN_RETRY_MINUTES` | 登入失敗後的重試間隔，預設 10 分鐘 |

## 安裝、檢查與移除

將 `SSH名稱` 換成工作站設定的 SSH 名稱。三個動作都可用 `--conf FILE` 指定設定檔。安裝與移除會提示輸入 NAS 管理員密碼，也可加上 `--password-file FILE`，指定工作站上權限為 600 或 400 的密碼檔。

安裝或更新監控腳本與排程。

```bash
bash sim-watchdog/deploy.sh install --nas SSH名稱
```

等排程至少執行一次後檢查。此指令不使用 sudo，會比對排程、腳本與設定檔的 SHA-256，檢查最近 180 秒內是否執行過，並印出狀態。

```bash
bash sim-watchdog/deploy.sh check --nas SSH名稱
```

移除排程、腳本、設定檔與狀態目錄，保留斷線存證。

```bash
bash sim-watchdog/deploy.sh remove --nas SSH名稱
```

安裝與移除前的排程備份放在 `/share/nas-backup/sim-watchdog-動作-時間-隨機碼/`。

## 告警信

過程使用 `local0.notice`，下列結果使用 `local0.err`。N 是斷線的完整分鐘數，60 會隨重開間隔設定變動。

| 情況 | 英文訊息 |
|---|---|
| 重開後恢復 | Lab uplink was down for N min, SIM router was rebooted and the uplink has recovered. |
| 重開後仍斷線 | Lab uplink has been down for N min, SIM router was rebooted but the uplink has not recovered; automatic reboot stopped. |
| 距上次重開太近 | Lab uplink has been down for N min, SIM router was not rebooted because it was already rebooted within the last 60 min. |
| 登入失敗 | Lab uplink has been down for N min, SIM router login failed so it was not rebooted. |

若已告警且未重開就恢復，會再送出「Lab uplink was down for N min and has recovered without a router reboot.」

## 存證

預設每次重開前在 `/share/nas-backup/sim-outage/YYYYmmdd-HHMMSS/` 建立權限為 0700 的目錄，保存下列 JSON 檔案。

- 行動網路狀態、頻段、等待狀態與管理資料存於 `cellwan_status.json`、`cellwan_band.json`、`cellwan_wait_state.json`、`cellwan_mgmt.json`。
- 路由器狀態存於 `status.json`。
- 系統與安全紀錄存於 `system-log.json`、`security-log.json`。

## 限制

- 斷線時告警信可能寄不出去，連線恢復時會再送一封恢復通知。
- 重開後仍未恢復就停止自動重開，直到網路恢復。
- 預設每小時最多重開一次。
- 路由器連續登入失敗 3 次會鎖定帳號，因此預設登入失敗後至少隔 10 分鐘才重試。

## 測試

```bash
test/run.sh sim-watchdog/test/sim-watchdog.bats sim-watchdog/test/deploy.bats
```
