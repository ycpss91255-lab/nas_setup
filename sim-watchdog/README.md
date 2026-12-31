# SIM 路由器斷線監控

NAS 監控對外連線。持續斷線滿 75 秒且能連到 Zyxel NR5103E 時，NAS 會保存路由器狀態與紀錄，再透過 API 要求重開。確認連線恢復後，NAS Syslog 才會寄出一封英文告警信。相關議題見 #490。

## 目錄

- [運作流程](#運作流程)
- [需求](#需求)
- [設定檔](#設定檔)
- [安裝、檢查與移除](#安裝檢查與移除)
- [告警信](#告警信)
- [事件檔](#事件檔)
- [存證](#存證)
- [限制](#限制)
- [測試](#測試)

## 運作流程

1. cron 每分鐘以 root 執行一次 `run`。預設每次最多檢查 4 次，兩次之間等 15 秒。如果加上等待時間就會達到 60 秒，這次執行便提前結束。
2. 每次檢查都更新時間並保存狀態。若距上次檢查超過 180 秒，尚未成立的斷線會重新計時並清除登入失敗時間，已成立的事件則保留。
3. 逐一 ping 對外目標。任一目標有回應就視為連線正常，全部失敗才視為斷線。
4. 首次斷線時記下時間。斷線期間每次都會 ping 路由器，若無回應就暫停處理，保留事件，並在首次無回應時記錄一次。事件成立前路由器重新可達時，從可達的時間重新計算斷線時間，避免重開剛開機的路由器。持續斷線滿 75 秒且路由器可達時，斷線事件成立。
5. 確認未達每小時上限後登入路由器。若路由器回應中沒有 `sessionkey`，視為拒絕登入，等 10 分鐘再試。若請求失敗或逾時，下次檢查就重試。
6. 登入成功後平行擷取七份資料，每項最多等 8 秒。單項失敗會留下紀錄。所有請求結束後，先保存重開時間與次數，再送出重開請求並登出。即使請求逾時，也會等滿 300 秒，若仍斷線才再次嘗試。
7. 事件成立後，連續兩次檢查正常才確認恢復。中途再斷線就重新累計正常次數。確認恢復後寄信並清除事件狀態，保留最近一小時的重開紀錄。事件成立前就恢復則只寫一般紀錄。

## 需求

- 工作站可透過 SSH 登入 NAS 管理員帳號，該帳號可使用 sudo。
- 安裝前先在 NAS 的 vault 建立路由器管理員密碼檔，檔案只放密碼，限制為 root 可讀。設定檔只填路徑。
- NAS 需有 Bash 3.2、ping、curl、base64、sha256sum，並能連到路由器管理介面。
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
| `SYSLOG_HOST` | NAS 自己的區網 IP，不能填 127.0.0.1 等本機位址（NAS Syslog 伺服器會丟掉本機送來的紀錄）。TCP 送出 2 秒逾時，一般紀錄傳送失敗時改用本機 logger |
| `SYSLOG_PORT` | Syslog TCP 連接埠，預設 514 |
| `OUTAGE_DIR` | NAS 上保留存證的絕對路徑，放在安裝目錄外 |
| `CHECK_INTERVAL` | 兩次檢查開始的間隔，扣掉檢查本身花的時間，預設 15 秒 |
| `CHECKS_PER_RUN` | 每次執行的檢查次數上限，預設 4 次 |
| `DOWN_SECONDS` | 連續斷線門檻，預設 75 秒 |
| `VERIFY_SECONDS` | 送出重開請求後的驗證時間，預設 300 秒 |
| `MAX_ATTEMPTS_PER_HOUR` | 最近一小時內的重開請求上限，預設 3 次，跨事件合計 |
| `RECOVER_CHECKS` | 確認恢復所需的連續正常次數，預設 2 次 |
| `LOGIN_RETRY_MINUTES` | 登入遭拒後的重試間隔，預設 10 分鐘 |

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

每個已成立的事件在確認恢復後，會送出 `local0.err`，由 NAS Syslog 寄出一封告警信。其他訊息都使用 `local0.notice`。

恢復信若送不到 NAS Syslog，會保存在狀態目錄的 `pending-mail`。寫入待寄檔後會先保存已清除的事件狀態再送出。之後每次檢查到外網正常時都會重送，送達後才刪除檔案。若未設定 `SYSLOG_HOST`，則以本機 logger 寫入成功視為送達。

> Lab uplink was down from 2026-12-01 08:00:00 to 2026-12-01 08:07:00, SIM router recovery attempts: 2.

起點是首次偵測到斷線的時間，終點是最後一段連續正常檢查中第一次正常的時間。次數只計算本次事件送出的重開請求，包含逾時的請求。

## 事件檔

腳本執行時會在 `$OUTAGE_DIR/events.log` 逐行追加紀錄，每行以 NAS 本機時間 `YYYY-MM-DD HH:MM:SS` 開頭，接著是事件訊息。紀錄包含路由器無回應、事件成立、登入遭拒、重開請求、驗證後仍斷線、達到上限，以及與告警信相同的恢復摘要。事件檔寫入失敗時仍會繼續處理。

## 存證

預設每次重開前在 `/share/nas-backup/sim-outage/YYYYmmdd-HHMMSS/` 建立權限為 0700 的目錄，保存下列 JSON 檔案。

- 行動網路狀態、頻段、等待狀態與管理資料存於 `cellwan_status.json`、`cellwan_band.json`、`cellwan_wait_state.json`、`cellwan_mgmt.json`。
- 路由器狀態存於 `status.json`。
- 系統與安全紀錄存於 `system-log.json`、`security-log.json`。

擷取失敗、回應為空或是 HTML 頁面（第一個字元是 `<`）時不留檔。七項擷取都結束後，一併記錄失敗項目。

## 限制

- 預設以 3 分鐘內偵測斷線並送出首次重開請求為目標。路由器無回應、登入失敗或已達重開上限時，處理可能延後。
- 最近一小時內預設最多嘗試重開 3 次，跨事件合計，以實際送出重開請求的時間計算。最早一次滿一小時後才會空出名額。
- 斷線期間不寄信，只有已成立的事件在確認恢復後才寄信。
- 路由器連續登入失敗 3 次會鎖定帳號，因此預設登入遭拒後至少隔 10 分鐘才重試。
- 輕量重撥（關閉再開啟行動網路、重新連線 APN）尚無實測可用的端點，目前直接重開路由器。

## 測試

```bash
test/run.sh sim-watchdog/test/sim-watchdog.bats sim-watchdog/test/deploy.bats
```
