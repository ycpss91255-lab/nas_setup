# log-forwarder:NAS 上的容器紀錄送到 NAS 的 Syslog 伺服器

NAS 上 DNS、Zabbix 的容器紀錄，由一個 Fluent Bit 容器讀出來，用 TCP 送到 NAS 內建的 Syslog 伺服器。管理員在 Syslog 檢視器一個地方看所有紀錄，真正的錯誤(Err 以上)才會寄信。決定的經過見 #215。

## 目錄

- [為什麼用轉送容器](#為什麼用轉送容器)
- [怎麼運作](#怎麼運作)
- [等級怎麼決定](#等級怎麼決定)
- [部署](#部署)
- [部署後確認](#部署後確認)
- [加減要轉送的容器](#加減要轉送的容器)
- [測試](#測試)
- [限制](#限制)

## 為什麼用轉送容器

- QNAP 沒有內建的「容器紀錄轉送」。Container Station 只有紀錄頁，不會送到 Syslog。
- 把各容器的紀錄驅動改成 syslog 不可行(#215 實測):
  - 用 TCP 時，Syslog 伺服器沒開，容器就**無法啟動**,加 `mode=non-blocking` 也一樣。DNS 起不來會影響整個實驗室。
  - stderr 一律變成 Err。資料庫、網頁伺服器把一般訊息寫在 stderr,每筆都會寄信。
- 轉送容器的做法:
  - 其他容器維持 json-file,compose 不用改,`docker logs` 和 Container Station 紀錄頁照常。
  - 服務啟動不依賴 Syslog,轉送容器停掉也不影響其他容器。
  - Syslog 連不上時，紀錄暫存在磁碟，恢復後補送。
- 選 Fluent Bit:CNCF 畢業專案、單一小程式、內建 syslog 輸出(TCP、RFC 5424、等級／主機名稱／程式名稱都能從紀錄取得)、可以把紀錄暫存在磁碟。
  - 讀 docker 的紀錄檔(唯讀),不掛 docker socket。docker socket 等同 NAS 的 root 權限。
  - Promtail 已停止維護;Vector 要讀容器名稱得掛 docker socket。

服務有沒有正常運作(DNS 查不查得到、容器有沒有停)由 Zabbix 監控並通知;這裡的紀錄是給管理員查原因，以及在紀錄出現明確錯誤時通知。

## 怎麼運作

| 項目 | 做法 |
|---|---|
| 讀哪裡 | `/var/lib/docker/containers/*/*-json.log`(唯讀)。Container Station 的 docker 資料目錄就是 `/var/lib/docker`(實際放在系統磁碟區的 `.qpkg/container-station/docker`) |
| 送哪些容器 | 只送 compose 專案在 `INCLUDE_PROJECTS` 名單裡的容器，預設 `dns zabbix`。Wi-Fi 驗證容器(`wifi-radius`)自己會送 Syslog,不在名單;轉送容器自己的紀錄也不送 |
| 容器名稱 | 從同一個目錄的 `config.v2.json` 讀容器名稱和 compose 專案，不用 docker socket |
| 資源限制 | 記憶體 128 MB、程序數 64、不保留任何 capability、禁止提權、根目錄唯讀;最多 16 個暫存區塊同時放在記憶體 |
| 送到哪 | `127.0.0.1:514`,TCP,RFC 5424 格式，facility 是 daemon。轉送容器用 host 網路，所以 127.0.0.1 就是 NAS 自己 |
| 主機名稱欄位 | 容器名稱(例如 `zabbix-db`) |
| 程式名稱欄位 | 也是容器名稱(Syslog 檢視器不論顯示哪一欄都看得出來源容器) |
| 連不上時 | 暫存在 `/share/Container/log-forwarder/state/buffer`,上限 500 MB(`BUFFER_LIMIT`);每隔最多 30 秒重試，恢復後補送(重試時不保證順序)。讀到哪裡記在 `state/tail.db`,轉送容器重啟後接著送;保證至少送一次，少數情況(例如送出後、確認前中斷)可能重複一筆 |
| 第一次部署 | 只送部署之後的新紀錄，不補送以前的紀錄(避免一次寄出大量舊的錯誤信)。部署之後才建立的容器，會從它的第一行開始送;但轉送容器停著時建立的容器，只送轉送容器啟動之後的紀錄 |

## 等級怎麼決定

不看 stdout / stderr,只看訊息**開頭**的等級標記。都沒有就是 Info。

1. 網頁存取紀錄(`IP - 使用者 [時間] "GET ..."` 這種格式)一律 Info。網址、User-Agent 由外部決定，裡面的字不算標記。
2. 去掉開頭的時間、時區、PID(例如 `2026-12-23 08:44:44.000 UTC [27] `、`[23-Dec-2026 08:44:44] `、Zabbix 的 `123:20261223:084444.000 `、`time=...`),接下來的第一個字才看。
3. 依下表決定。訊息中間出現的 `[ERROR]`、`error`、`NO_ERROR:` 都不算。

| 等級 | 開頭的標記(大小寫要相符) | 例子 |
|---|---|---|
| Emerg、Alert | `[EMERG]`、`[emerg]`、`[ALERT]`、`[alert]` | nginx 設定錯誤的 `[emerg]` |
| Crit | `PANIC:`、`FATAL:`、`[FATAL]`、`[fatal]`、`[crit]`、`[CRIT]`、`[CRITICAL]` | postgres 的 `FATAL:` |
| Err | `[ERROR]`、`[error]`、`ERROR:`、`error:`、`Traceback (most recent call last):`、`<一個字> failed:` | CoreDNS 的 `[ERROR]`、nginx 的 `[error]`、postgres 的 `ERROR:`、Zabbix 設定腳本的 `error:`、`provision failed:`、Python 的錯誤堆疊 |
| Warning | `[WARNING]`、`[WARN]`、`[warn]`、`WARNING:`、`warning:` | |
| Notice | `[NOTICE]`、`[notice]`、`NOTICE:` | php-fpm 的 `NOTICE:` |
| Info | `[INFO]`、`[info]`、`LOG:`、`INFO:`,以及沒有標記的訊息 | postgres 的 `LOG:  checkpoint starting`(寫在 stderr,仍是 Info) |
| Debug | `[DEBUG]`、`[debug]`、`DEBUG:` | |

- 結構化的紀錄:開頭是 `{` 的 JSON 看 `"level":"..."`;開頭是 `key=value` 的看 `level=...`(大小寫不拘,`warn`、`fatal` 等同上表)。
- **降為 Warning、不寄信的 Err**:
  - CoreDNS 的 `[ERROR] plugin/errors:`:每一筆轉送失敗的查詢都記一筆(例如上游 `i/o timeout`),上游斷一下就是幾百封信。DNS 能不能查由 Zabbix 監控並通知。CoreDNS 的其他 `[ERROR]`(例如設定載入失敗)仍是 Err。
  - nginx 的「檔案不存在」(`open() "..." failed (2: ...)`,即 404)、`access forbidden by rule`、`directory index of "..." is forbidden`:由外部的請求造成，任何人掃描網頁就會產生。
- Python 錯誤堆疊只有第一行(`Traceback ...`)是 Err,後面幾行(含最後的例外訊息)是 Info。

## 部署

在**你自己的電腦**上執行(要能用 SSH 登入 NAS,且是能使用 Container Station docker 的 NAS 管理員帳號)。

1. 把映像檔搬到 NAS(NAS 沒有外網，不會自己拉;見 [tools/README.md「離線部署映像檔」](../tools/README.md#離線部署映像檔)):

   ```sh
   bash tools/stage-image.sh --nas <NAS 的 SSH 目標> log-forwarder/images.lock
   ```

2. 部署:

   ```sh
   bash log-forwarder/deploy.sh --nas <NAS 的 SSH 目標> --dry-run
   bash log-forwarder/deploy.sh --nas <NAS 的 SSH 目標>
   ```

- 映像檔版本固定在 `images.lock`(`name:tag`、registry digest、Image ID)。`compose.yaml` 只寫 `name:tag` 加 `pull_policy: never`:`docker load` 搬過去的映像檔沒有 RepoDigests,寫 `@sha256:` 時 compose 會認為沒有而去拉，離線就失敗。
- `deploy.sh` 一開始(`--dry-run` 也是)用 `tools/check-images.sh` 確認 NAS 上 `name:tag` 的 Image ID 和 `images.lock` 相同。缺少或不同就列出來並失敗，不上傳、不動容器;照訊息用 `stage-image.sh` 搬過去再重跑。`images.lock` 不上傳。

- SSH 要帶選項時用 `SSH` 環境變數，例如 `SSH="ssh -o <選項>" bash log-forwarder/deploy.sh --nas <目標>`。
- 先列出要上傳的檔案和要不要重建容器，確認後才執行;`-y` 不詢問。
- 上傳 `compose.yaml`、`fluent-bit.yaml`、`docker-meta.lua` 到 NAS 的 `/share/Container/log-forwarder/`(`REMOTE_DIR` 可改，compose 會跟著用同一個目錄),再用 Container Station 附的 `docker compose` 啟動(應用程式名稱 `log-forwarder`)。
- 暫存目錄 `state/` 由 docker 以 root 建立(容器不保留 capability,SSH 帳號建立的目錄它寫不進去)。
- 啟動後等 15 秒，再確認容器仍在執行、沒有重啟過;設定有錯會印出最後的紀錄並失敗。
- 重跑是安全的：檔案都一樣、容器在執行就不做任何事;設定檔有改才重建容器。
- 不改其他容器的 compose,也不改 NAS 的 Syslog 設定。NAS 的 Syslog 伺服器要已開 TCP 514(見 [syslog/README.md「NAS 端」](../syslog/README.md#nas-端網頁只做一次))。

## 部署後確認

1. Container Station → 容器:`log-forwarder` 在執行。
2. NAS 網頁:Syslog 伺服器 → Syslog 檢視器，等 DNS 或 Zabbix 有新紀錄(Zabbix 幾分鐘內一定會有)。
   - 主機名稱和程式名稱欄位都是容器名稱(`dns`、`zabbix-server`、`zabbix-db` 等)。
   - 時間和節點送來的紀錄一致(RFC 5424 帶時區;若差 8 小時，回報在 #215)。
   - 一般訊息是 Info;沒有 `wifi-radius`、`log-forwarder` 的紀錄從這裡重複送出。
3. 暫存補送(選做):Syslog 伺服器停用一分鐘再啟用，停用期間的紀錄啟用後會出現。
   - 每台節點都會因此記一筆「remote server closed connection」(Err)並寄信，屬正常(見 [syslog/README.md](../syslog/README.md#nas-端網頁只做一次))。

## 加減要轉送的容器

改 `compose.yaml` 的 `INCLUDE_PROJECTS`(compose 專案名稱，空白分隔),再跑一次 `deploy.sh`。

## 測試

在 docker 裡跑，不動 NAS:

```sh
bash log-forwarder/test/run.sh
bash log-forwarder/test/deploy-test.sh
bash log-forwarder/test/parallel-test.sh
```

- `run.sh`:假的 Syslog 接收端和假的來源容器。驗證等級、主機名稱、程式名稱、名單外的容器不送、接收端沒開時來源容器照常啟動、恢復後補送且只送一次、轉送容器重啟後不重送。會讀本機 docker 的紀錄目錄(唯讀),只送測試容器。
- `deploy-test.sh`:用假的 ssh / docker 驗證部署腳本的 dry-run、取消、第一次部署、重跑不變動、設定檔變更才重建;NAS 上沒有映像檔或 Image ID 不同時失敗、不上傳、不動容器;`compose.yaml` 的映像檔和 `images.lock` 一致且是 `pull_policy: never`。
- `parallel-test.sh`:確認兩份測試能同時跑。先用 `docker compose config` 檢查名稱(專案名跟著 `LF_TEST_PROJECT`、轉送容器名稱由 compose 自動命名、測試網路不寫死網段和 IP),沒過就停止、不建任何容器;過了才同時跑兩份 `run.sh` 和兩份 `deploy-test.sh`,都要通過，跑完不留容器、網路、volume。

### 並行執行

- `run.sh` 的 compose 專案名、來源容器名稱前綴都是 `LF_TEST_PROJECT`,沒指定時用 `lftest-<PID>-<亂數>`,所以直接同時跑兩份就不會撞名。要自己指定時每份給不同的值，例如:

  ```sh
  LF_TEST_PROJECT=lftest-a bash log-forwarder/test/run.sh &
  LF_TEST_PROJECT=lftest-b bash log-forwarder/test/run.sh &
  wait
  ```

- 轉送容器名稱由 compose 依專案名產生(`<專案名>-forwarder-1`);測試網路的網段由 docker 配置，轉送容器用服務名稱 `receiver` 連接收端。
- 結束時(含中斷)只刪自己專案的容器、網路、volume 和自己建的來源容器，不會動到另一份測試。
- `deploy-test.sh` 只用自己的暫存目錄和假的 ssh／docker,不建 docker 資源，本來就能並行。

## 限制

- Zabbix server 自己的紀錄沒有等級標記(格式是 `PID:日期:時間 訊息`),一律是 Info,**不會寄信**,例如連不上資料庫。Zabbix 掛掉要靠別的方式發現，這裡只負責集中紀錄;postgres 的 `ERROR:`、`FATAL:`、網頁的 `[error]` 仍會寄信。
- 送出的格式是 RFC 5424。NAS Syslog 檢視器對主機名稱、程式名稱、時間的解析，部署後確認(見上)。
- 尚未在 NAS 上確認：紀錄檔是 `<容器 ID>/<容器 ID>-json.log`(docker 的標準位置，管理員帳號沒有權限列出該目錄);部署後檢視器看得到容器紀錄即確認。
- 一行超過 8 KB 會被截斷;docker 把超過 16 KB 的一行拆開時會先合回來。
- 暫存滿 500 MB 後，最舊的暫存會被丟掉，**不會另外通知**。轉送容器本身是否在執行，應由 Zabbix 監控(容器停止的觸發條件)。
- 容器改名後，要等轉送容器重啟才會用新名稱(容器 ID 不變時名稱有快取)。
- 映像檔檢查假設 NAS 的 docker 不是用 containerd 映像檔儲存(那種模式下 Image ID 是 manifest 的 digest,和 `images.lock` 不同，檢查會失敗)。現在的 Container Station 已確認不是;詳見 [tools/README.md](../tools/README.md)。
