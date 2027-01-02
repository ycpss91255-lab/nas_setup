# log-forwarder:NAS 上的容器紀錄送到 NAS 的 Syslog 伺服器

NAS 上 DNS、Zabbix 的容器紀錄，由一個 Fluent Bit 容器讀出來，用 TCP 送到 NAS 內建的 Syslog 伺服器。管理員在 Syslog 檢視器一個地方看所有紀錄。決定的經過見 #215。

容器和路由器的紀錄一律不寄信：下面判斷出的 Err 以上，送出時都降成 Warning(facility 不變),只保存。只有[寄信白名單](../syslog/README.md#寄信白名單)裡的告警來源會寄信，它們都不經過轉送容器(#433)。

## 目錄

- [為什麼用轉送容器](#為什麼用轉送容器)
- [怎麼運作](#怎麼運作)
- [等級怎麼決定](#等級怎麼決定)
- [不轉送的例行訊息](#不轉送的例行訊息)
- [部署](#部署)
  - [送到 NAS 的區網 IP](#送到-nas-的區網-ip)
- [路由器的紀錄](#路由器的紀錄)
- [時間與格式](#時間與格式)
- [部署後確認](#部署後確認)
- [移除與還原](#移除與還原)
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
- 選 Fluent Bit:CNCF 畢業專案、單一小程式、內建 syslog 輸出(TCP、RFC 3164、等級／主機名稱／程式名稱都能從紀錄取得)、可以把紀錄暫存在磁碟。
  - 讀 docker 的紀錄檔(唯讀),不掛 docker socket。docker socket 等同 NAS 的 root 權限。
  - Promtail 已停止維護;Vector 要讀容器名稱得掛 docker socket。

服務有沒有正常運作(DNS 查不查得到、容器有沒有停)由 Zabbix 監控並通知;這裡的紀錄是給管理員查原因，以及在紀錄出現明確錯誤時通知。

## 怎麼運作

| 項目 | 做法 |
|---|---|
| 讀哪裡 | `/var/lib/docker/containers/*/*-json.log`(唯讀)。Container Station 的 docker 資料目錄就是 `/var/lib/docker`(實際放在系統磁碟區的 `.qpkg/container-station/docker`) |
| 送哪些容器 | 只送 compose 專案在 `INCLUDE_PROJECTS` 名單裡的容器，預設 `dns zabbix zabbix-https`。Wi-Fi 驗證容器(`wifi-radius`)自己會送 Syslog,不在名單;轉送容器自己的紀錄也不送 |
| 容器名稱 | 從同一個目錄的 `config.v2.json` 讀容器名稱和 compose 專案，不用 docker socket |
| 資源限制 | 記憶體 128 MB、程序數 64、不保留任何 capability、禁止提權、根目錄唯讀;最多 16 個暫存區塊同時放在記憶體 |
| 送到哪 | `SYSLOG_HOST`(NAS 自己的區網 IP,部署時用 `--syslog-host` 給)的 514 埠,TCP,RFC 3164 格式，facility 是 daemon。格式選擇見[時間與格式](#時間與格式)。不能用 `127.0.0.1`,原因見[送到 NAS 的區網 IP](#送到-nas-的區網-ip) |
| 主機名稱欄位 | 容器名稱(例如 `zabbix-db`) |
| 程式名稱欄位 | 也是容器名稱(Syslog 檢視器不論顯示哪一欄都看得出來源容器)。NAS 的紀錄檔是 `<主機名稱> <容器名稱>: <訊息>`,和其他節點的 `kernel: ...` 一樣 |
| 時間 | NAS 的本機時間，和其他節點一樣是 `+08:00`;見[時間與格式](#時間與格式) |
| 連不上時 | 暫存在 `/share/Container/log-forwarder/state/buffer`,上限 500 MB(`BUFFER_LIMIT`);每隔最多 30 秒重試，恢復後補送(重試時不保證順序)。讀到哪裡記在 `state/tail.db`,轉送容器重啟後接著送;保證至少送一次，少數情況(例如送出後、確認前中斷)可能重複一筆 |
| 第一次部署 | 只送部署之後的新紀錄，不補送以前的紀錄(避免一次寄出大量舊的錯誤信)。部署之後才建立的容器，會從它的第一行開始送;但轉送容器停著時建立的容器，只送轉送容器啟動之後的紀錄 |

## 等級怎麼決定

不看 stdout / stderr,只看訊息**開頭**的等級標記。都沒有就是 Info。判斷前先去掉 ANSI 顏色碼，送出時仍只把控制字元換成空白。

1. nginx、Apache 的網頁存取紀錄(例如 `192.0.2.9 - user [23/Dec/2026:08:44:44 +0000] "GET ..."`)一律 Info。時間跟時區要符合這個格式，右方括號後面要有空白跟雙引號。網址、User-Agent 裡面的字不算標記。
2. 訊息最開頭是 syslog 格式(例如 `Dec  3 08:44:44 host app[42]: `)就去掉這段。月份用英文三字縮寫，PID 可省略。
3. 去掉開頭的時間、時區、PID(例如 `2026-12-23 08:44:44.000 UTC [27] `、`[2026-12-23 08:44:44]`、`[2026/12/23T08:44:44.123]`、`[23-Dec-2026 08:44:44]`、Zabbix 的 `123:20261223:084444.000 `、`time=...`、`ts=...`)。時區可寫成 `+08:00`、`+0800`、`+08`、`-05`。三、四個大寫字母的時區縮寫只在緊接時間時才去掉，`CRIT`、`WARN`、`INFO`、`ERR`、`LOG` 等等級字保留。
4. 依下表決定。訊息中間出現的 `[ERROR]`、`error`、`NO_ERROR:` 都不算。

| 等級 | 開頭的標記(大小寫要相符) | 例子 |
|---|---|---|
| Emerg、Alert | `[EMERG]`、`[emerg]`、`[ALERT]`、`[alert]` | nginx 設定錯誤的 `[emerg]` |
| Crit | `PANIC:`、`panic:`、`FATAL:`、`Fatal error:`、`PHP Fatal error:`、`[FATAL]`、`[fatal]`、`[crit]`、`[CRIT]`、`[CRITICAL]` | postgres 的 `FATAL:` |
| Err | `[ERROR]`、`[error]`、`ERROR:`、`ERROR` 後接空白、`error:`、`Traceback (most recent call last):`、`provision failed:` | CoreDNS 的 `[ERROR]`、nginx 的 `[error]`、postgres 的 `ERROR:`、Zabbix 設定腳本的 `error:`、`provision failed:`、Python 的錯誤堆疊 |
| Warning | `[WARNING]`、`[WARN]`、`[warn]`、`WARNING:`、`warning:` | |
| Notice | `[NOTICE]`、`[notice]`、`NOTICE:` | php-fpm 的 `NOTICE:` |
| Info | `[INFO]`、`[info]`、`LOG:`、`INFO:`,以及沒有標記的訊息 | postgres 的 `LOG:  checkpoint starting`(寫在 stderr,仍是 Info) |
| Debug | `[DEBUG]`、`[debug]`、`DEBUG:` | |

- klog 開頭是字母、月日、時間(含小數秒)跟空白，例如 `W1223 08:44:44.123456 `。`I`、`W`、`E`、`F` 分別是 Info、Warning、Err、Crit。
- 結構化的紀錄只看最外層的 `level` 欄位，值的大小寫不拘(例如 `warn`、`fatal`)。字串裡提到的等級不算，欄位沒讀完整也不算。
  - JSON 開頭是 `{`，只看字串值(例如 `"level" : "error"`)，巢狀物件跟陣列裡的 `level` 不算。
  - logfmt 從開頭依序看 `key=value`，值可以用雙引號包起來。例如 `msg="a level=error b" level=info` 是 Info。中間夾沒有 `=` 的字會略過，字裡夾著引號時不再往下看。
- **降為 Warning、不寄信的 Err**:
  - CoreDNS 的 `[ERROR] plugin/errors:`:每一筆轉送失敗的查詢都記一筆(例如上游 `i/o timeout`),上游斷一下就是幾百封信。DNS 能不能查由 Zabbix 監控並通知。CoreDNS 的其他 `[ERROR]`(例如設定載入失敗)仍是 Err。
  - nginx 的「檔案不存在」(`open() "..." failed (2: ...)`,即 404)、`access forbidden by rule`、`directory index of "..." is forbidden`:由外部的請求造成，任何人掃描網頁就會產生。
- Python 錯誤堆疊只有第一行(`Traceback ...`)是 Err,後面幾行(含最後的例外訊息)是 Info。
- 上面判斷出 Emerg、Alert、Crit、Err 的紀錄，送出時一律改成 Warning,不寄信。

## 不轉送的例行訊息

下面這些 Zabbix 的紀錄不送到 NAS(#762),容器本身的紀錄照樣保留。只認 compose 專案名稱以 `zabbix` 或 `zabbix-https` 結尾的容器，依 compose 服務名稱比對整行，多一個字或格式不同就照送。

| 服務 | 不送的紀錄 |
|---|---|
| `db` | `LOG:  checkpoint starting: time`(定時存檔)、`LOG:  checkpoint complete: ...` |
| `server` | `executing housekeeper`、`housekeeper [deleted ... idle for N hour(s)]` |
| `web`、`frontend` | 瀏覽器(User-Agent 是 `Mozilla/`)開著監控網頁時的輪詢，回應 200 的 `POST`:`notifications.get`、`dashboard.config.hash`、`widget.*.view`、`jsrpc.php?output=json-rpc` |
| `frontend` | `zabbix-https` 代理健康檢查轉來的 `GET /`(來源是容器本機、curl,回應 200) |

照送的包括：抓取失敗(`Cannot perform request`)、監控項目變成支援或不支援、資料庫的 `ERROR`／`FATAL`／`STATEMENT`、非 200 的回應、`/index.php` 和 `/api_jsonrpc.php`(登入失敗也回 200,從存取紀錄分不出來)。

限制：`checkpoint complete` 看不出觸發原因，所以停機等非定期存檔的完成行也不送(開始行照送)。登入階段過期後，瀏覽器的輪詢若仍回 200,也會一起濾掉。

## 部署

在**你自己的電腦**上執行(要能用 SSH 登入 NAS,且是能使用 Container Station docker 的 NAS 管理員帳號)。

1. 把映像檔搬到 NAS(NAS 沒有外網，不會自己拉;見 [tools/README.md「離線部署映像檔」](../tools/README.md#離線部署映像檔)):

   ```sh
   bash tools/stage-image.sh --nas <NAS 的 SSH 目標> log-forwarder/images.lock
   ```

2. 部署:

   ```sh
   bash log-forwarder/deploy.sh --nas <NAS 的 SSH 目標> --syslog-host <NAS 的區網 IP> --dry-run
   bash log-forwarder/deploy.sh --nas <NAS 的 SSH 目標> --syslog-host <NAS 的區網 IP>
   ```

   `--syslog-host` 一定要給（也可用環境變數 `SYSLOG_HOST`），見下一節。要一起轉送路由器的紀錄時加 `--router-ip <清單>`，見[路由器的紀錄](#路由器的紀錄)。

- 映像檔版本固定在 `images.lock`(`name:tag`、registry digest、Image ID)。`compose.yaml` 只寫 `name:tag` 加 `pull_policy: never`:`docker load` 搬過去的映像檔沒有 RepoDigests,寫 `@sha256:` 時 compose 會認為沒有而去拉，離線就失敗。
- `deploy.sh` 一開始(`--dry-run` 也是)用 `tools/check-images.sh` 確認 NAS 上 `name:tag` 的 Image ID 和 `images.lock` 相同。缺少或不同就列出來並失敗，不上傳、不動容器;照訊息用 `stage-image.sh` 搬過去再重跑。`images.lock` 不上傳。

- SSH 要帶選項時用 `SSH` 環境變數，例如 `SSH="ssh -o <選項>" bash log-forwarder/deploy.sh --nas <目標> --syslog-host <NAS 的區網 IP>`。
- 先列出要上傳的檔案和要不要重建容器，確認後才執行;`-y` 不詢問。
- 上傳 `compose.yaml`、`fluent-bit.yaml`、`docker-meta.lua` 到 NAS 的 `/share/Container/log-forwarder/`(`REMOTE_DIR` 可改，compose 會跟著用同一個目錄),並在同一個目錄寫 `.env`(`SYSLOG_HOST=<--syslog-host 的值>`,有給 `--router-ip` 時再加 `ROUTER_IP=<值>`),再用 Container Station 附的 `docker compose` 啟動(應用程式名稱 `log-forwarder`)。
- 暫存目錄 `state/` 由 docker 以 root 建立(容器不保留 capability,SSH 帳號建立的目錄它寫不進去)。
- 啟動後等 15 秒，再確認容器仍在執行、沒有重啟過;設定有錯會印出最後的紀錄並失敗。
- 重跑是安全的：檔案都一樣、權限正確、容器在執行就不做任何事;設定檔、`--syslog-host` 或 `--router-ip` 有改、權限或 ACL 和預期不同、檔案擁有者不對或是符號連結，或上次部署沒做完，才重建容器。
- 權限：每次部署都把 NAS 上的目錄設成 `755`(拿掉 setgid、sticky)、`compose.yaml`、`fluent-bit.yaml`、`docker-meta.lua` 設成 `644`、`.env` 設成 `600`,並拿掉額外的 ACL(含目錄的預設 ACL)。
  - 上傳前先拿掉目錄的預設 ACL,暫存檔先刪掉再以 `600` 新建(不跟隨事先放好的符號連結),所以上傳的檔案從一開始就只有自己能寫。改好權限後重新檢查權限、`state`,並比對每個檔的 sha256 和要部署的相同，才啟動容器;任何一項不對就失敗，不動容器。
  - 部署前先確認上層的 `Container` 共用資料夾只有管理員可寫。
  - 權限或 ACL 和預期不同時(放寬、收緊或少了檔案都算，內容沒變也一樣)，全部重新上傳成新檔並重建容器;`--dry-run` 會列出全部檔案、「容器：重新建立」和「權限：要修正」，不改 NAS。
  - NAS 上沒有 `getfacl` 或 `setfacl` 時直接失敗，不上傳、不動容器。
  - 設定檔或 `.env` 的擁有者不是 SSH 帳號(例如曾被其他帳號換掉)或是符號連結時，內容相同也重新上傳並重建容器，換成 SSH 帳號擁有的一般檔案，不會去改連結指向的檔或資料夾。不是一般檔案時不讀它的內容(例如 FIFO 不會卡住)。正式檔的位置是資料夾時失敗。
  - 要上傳時先在目錄建 `.redeploy-pending`,容器重建並確認穩定後才刪掉。中途失敗時標記留著，下次重跑即使檔案都一樣也會重建容器。
  - 第一次部署(目錄還不存在)不會印「權限：要修正」。
  - `state` 是符號連結、不是資料夾、擁有者不是 root、root 自己不能進入或寫入(要有 `7` 的擁有者權限)，或群組、其他帳號可寫時直接失敗(容器會把它當成可寫的目錄掛進去)，確認後手動刪掉再重跑。部署目錄本身是符號連結、不是資料夾或不是 SSH 帳號擁有時，連 `--dry-run` 也直接失敗。查不到檔案擁有者或部署標記時停止，不當成正常。目錄裡有其他不認得的檔案時只印「注意」，不處理。
  - `REMOTE_DIR` 要是絕對路徑，只能有英數字、`.`、`_`、`/`、`-`,結尾不能有 `/`。
- 不改其他容器的 compose,也不改 NAS 的 Syslog 設定。NAS 的 Syslog 伺服器要已開 TCP 514(見 [syslog/README.md「NAS 端」](../syslog/README.md#nas-端網頁只做一次))。

### 送到 NAS 的區網 IP

- NAS 的 Syslog 伺服器(`/etc/rsyslog.conf`)有 `if (($fromhost-ip == '127.0.0.1')) then ~`:從 `127.0.0.1` 送進來的紀錄**全部丟掉**,不寫進 Syslog 檢視器，也不寄信。轉送容器雖然用 host 網路，送 `127.0.0.1:514` 也收不到;要送 NAS 自己的區網 IP(在 `wifi-radius` 部署時實測，見 #222、#250)。
- 實際的 IP 部署時才給，不寫進 repo:`compose.yaml` 的 `SYSLOG_HOST` 是空的佔位值(`${SYSLOG_HOST:-}`),值來自 NAS 上的 `.env`(`deploy.sh` 寫入)。
- 忘了給或給錯時會停下:
  - `deploy.sh`:沒給 `--syslog-host` 時結束碼 2;本機位址或有英數字、點、冒號、減號以外的字元時結束碼 1。都在連 NAS 之前檢查，不上傳、不動容器。
  - 轉送容器:`SYSLOG_HOST` 是空的或本機位址時，`docker-meta.lua` 載入時就停下(Fluent Bit 結束碼 255),紀錄印出原因。直接在 NAS 上跑 `docker compose up` 而沒有 `.env` 時，容器會一直重啟、不送任何紀錄，不會靜默送到別的地方(`deploy.sh` 會因此判定失敗)。
- 擋下的本機位址:`127.*`、`localhost`(含 `localhost.*`、`localhost6`、`ip6-localhost`、`ip6-loopback`)、`0.0.0.0`、`::1` 與其他寫法(`0::1`、`0:0:0:0:0:0:0:1`)、`::`、`::ffff:127.*`、`::ffff:7f..:..`、整數寫法(`0`、`2130706433`、`0x7f000001`、`0177.0.0.1` 等)。大小寫不拘。
- 沒擋:解析成本機位址的其他主機名稱(例如 `/etc/hosts` 自訂的名稱)。Fluent Bit 映像檔沒有 shell,無法在啟動時解析檢查;請直接填 IP。

## 路由器的紀錄

ASUS 路由器把登入等例行訊息標成 `user.emerg`（`<8>`），直接送到 NAS 會觸發告警信。QTS 會重寫 Syslog 設定檔，內建篩選器也無法改等級，因此由轉送容器統一處理 ASUS 和 SIM 路由器的紀錄。

1. 部署時加 `--router-ip 192.0.2.3,192.0.2.5=sim-1`，也可設定環境變數 `ROUTER_IP`。只收一台時仍可用 `--router-ip 192.0.2.3`。腳本會把清單寫進 NAS 的 `.env`，重跑時若兩者都沒給，就會關閉路由器轉送。
2. ASUS 的遠端 syslog 設成 NAS 的區網 IP、UDP 埠 **5514**，設定位置見 [network/README.md](../network/README.md)。SIM 路由器的「遠端紀錄伺服器」填 **NAS 的區網 IP**，「連接埠」填 **5514**。
3. 在 NAS 的 Syslog 檢視器確認 ASUS 例行訊息是 Info，SIM 登出紀錄的主機是設定的名稱、程式是 `zHttpd`。

清單與轉送限制如下。

- 只收清單內的來源 IPv4。用半形逗號分隔，不加空白，不可重複 IP。每個 IP 可加 `=名稱`，名稱以英文字母或數字開頭，後面也可用點、底線和減號。指定名稱會覆蓋封包的主機名稱，兩者都沒有時用 `router`。
- ASUS 格式為 `<PRI>時間 主機 程式[PID]: 訊息`。數字 PRI 優先，`<8>` 一律改成 `user.info`，包括真正的緊急事件。路由器狀態由 Zabbix 監控。
- SIM 格式為 `時間 設施.等級 程式: 訊息`，例如 `Dec 31 09:42:10 kern.notice ZTR69: Attached to schema shared memory`。可帶 PRI。沒有 PRI 時依文字換算，設施或等級不明時用 `user.info`。若主機名稱恰好是可辨識的設施與等級組合，請在清單指定名稱。
- 兩種格式都將高於 Warning 的等級降至 Warning，移除程式的 PID，把多行訊息合成一行，控制字元換成空白。轉送容器用 TCP 送到 NAS，連不上時會暫存到磁碟。轉送容器停機時，送來的 UDP 封包會遺失。

## 時間與格式

- Fluent Bit 的 syslog 輸出不論 RFC 5424 或 RFC 3164,時間都用 UTC(在 docker 實測)。
  - RFC 5424 送 `2026-12-23T04:48:16.824495Z`,NAS 的 Syslog 伺服器照原樣寫入，其他節點是 `+08:00`。
  - RFC 5424 還會在訊息前加 UTF-8 BOM,NAS 的紀錄檔模板(`%syslogtag%`)會多出 `dns-` 這樣的前綴。
- 所以改用 RFC 3164:`<PRI>Dec 23 12:48:16 dns dns: 訊息`,沒有 BOM。RFC 3164 沒有時區,NAS 當成本機時間，寫入時加上 `+08:00`。
- 為了讓 RFC 3164 的時間是本機時間,`docker-meta.lua` 把每筆紀錄的時間加上本機時區的差距;時區來自唯讀掛進容器的 NAS `/etc/localtime`。
- 代價:
  - 時間只到秒，沒有年份(RFC 3164 的格式)。
  - NAS 改時區後要重啟轉送容器。
  - 測試(`run.sh`)比對的是執行測試那台主機的本機時間;那台主機若是 UTC,這項檢查分辨不出差異。

## 部署後確認

1. Container Station → 容器:`log-forwarder` 在執行。
2. NAS 網頁:Syslog 伺服器 → Syslog 檢視器，等 DNS 或 Zabbix 有新紀錄(Zabbix 幾分鐘內一定會有)。
   - 主機名稱和程式名稱欄位都是容器名稱(`dns`、`zabbix-server`、`zabbix-db` 等)。
   - 時間和節點送來的紀錄一致(`+08:00`;若差 8 小時，回報在 #215)。
   - 一般訊息是 Info;沒有 `wifi-radius`、`log-forwarder` 的紀錄從這裡重複送出。
3. 暫存補送(選做):Syslog 伺服器停用一分鐘再啟用，停用期間的紀錄啟用後會出現。
   - 每台節點都會因此記一筆「remote server closed connection」(Err)並寄信，屬正常(見 [syslog/README.md](../syslog/README.md#nas-端網頁只做一次))。

## 移除與還原

轉送容器只讀 docker 的紀錄檔，不改其他容器，也不改 NAS 的 Syslog 設定，移除不影響其他服務。在 NAS 上:

```sh
cd /share/Container/log-forwarder
"$(getcfg container-station Install_Path -f /etc/config/qpkg.conf)/bin/docker" compose -f compose.yaml down
```

- 只想暫停：用 `stop` 代替 `down`,之後 `start` 會從 `state/tail.db` 記住的位置接著送。
- 完全移除：`down` 之後刪除 `/share/Container/log-forwarder`(`state/` 是 docker 以 root 建立的，要用管理員權限刪)。之後重新部署會當成第一次部署，只送部署之後的新紀錄。
- 換回舊版：用舊版的 repo 重跑 `deploy.sh`,檔案不同就會重建容器。
  - 舊版不接受多台或帶名稱的路由器清單，也不收 SIM 格式。換回前先把 SIM 路由器的遠端紀錄改回直接送 NAS 的 514 埠，重跑時 `--router-ip` 只給 ASUS 的單一 IP。
- 映像檔不會被刪掉，不需要時用 `docker image rm cr.fluentbit.io/fluent/fluent-bit:<版本>`。

## 加減要轉送的容器

改 `compose.yaml` 的 `INCLUDE_PROJECTS`(compose 專案名稱，空白分隔),再跑一次 `deploy.sh`。

## 測試

`run.sh` 可以同時跑多份，每次用不同的專案名稱、容器名稱和網段。

在 docker 裡跑，不動 NAS:

```sh
bash log-forwarder/test/run.sh
bash log-forwarder/test/parallel-test.sh
bash log-forwarder/test/deploy-test.sh
```

- `run.sh`:假的 Syslog 接收端和假的來源容器。驗證 `SYSLOG_HOST` 沒填或是本機位址時轉送容器停下、等級、主機名稱、程式名稱、時間是本機時間、沒有 BOM、名單外的容器不送、接收端沒開時來源容器照常啟動、恢復後補送且只送一次、轉送容器重啟後不重送。會讀本機 docker 的紀錄目錄(唯讀),只送測試容器。
- `parallel-test.sh`:在同一台 docker 同時跑兩份 `run.sh`,兩份從同一個網段開始試，確認兩份都通過，跑完沒留下容器、網路或 volume。
- `deploy-test.sh`:用假的 ssh / docker 驗證部署腳本的 dry-run、取消、第一次部署、重跑不變動、設定檔變更才重建;部署後的權限、dry-run 不改權限、容器沒在跑或檔案也有變時的組合、額外 ACL 與上層預設 ACL(有 setfacl 時)、`state` 是符號連結時失敗、不認得的檔案只警告、`REMOTE_DIR` 字元限制、暫存檔名事先被放符號連結、收緊後內容被改時失敗、修完權限仍不對時失敗、沒有 ACL 工具時不部署、擁有者不對或正式檔是符號連結時重傳、上傳時目錄已沒有預設 ACL、權限放寬時換新檔重建、失敗後重跑補重建、正式檔或標記檔是符號連結(含指向資料夾)、擁有者與標記檔查詢失敗時停止、部署目錄是符號連結或擁有者不對、`state` 擁有者不是 root、自己不能寫或群組/其他帳號可寫時失敗、目錄有 setgid 時修掉、正式檔是 FIFO 或資料夾、換新檔時 inode 改變、暫存檔建立時就是 600、`state` 擁有者沒有進入權限、`REMOTE_DIR` 結尾斜線;`--syslog-host` 沒給、是本機位址或有不允許的字元時不連 NAS 就失敗，給了就寫進 `.env`,只換位址時也重建;`compose.yaml` 沒有寫死位址;NAS 上沒有映像檔或 Image ID 不同時失敗、不上傳、不動容器;`compose.yaml` 的映像檔和 `images.lock` 一致且是 `pull_policy: never`。

## 限制

- Zabbix server 自己的紀錄沒有等級標記(格式是 `PID:日期:時間 訊息`),一律是 Info,**不會寄信**,例如連不上資料庫。Zabbix 掛掉要靠別的方式發現，這裡只負責集中紀錄;postgres 的 `ERROR:`、`FATAL:`、網頁的 `[error]` 也只保存不寄信。
- 送出的格式是 RFC 3164,時間只到秒、沒有年份(見[時間與格式](#時間與格式))。
- 尚未在 NAS 上確認：紀錄檔是 `<容器 ID>/<容器 ID>-json.log`(docker 的標準位置，管理員帳號沒有權限列出該目錄);部署後檢視器看得到容器紀錄即確認。
- 一則紀錄連同標頭和換行最多 2048 bytes，超過的部分會被截掉，要看全文就到容器本身的紀錄。NAS 的 Syslog 伺服器一則只收 2048 bytes：送更長的會被切成沒有主機名稱的碎片，剩下只有換行時還會寄出內容空白的告警信。docker 把超過 16 KB 的一行拆開時會先合回來。
- 暫存滿 500 MB 後，最舊的暫存會被丟掉，**不會另外通知**。轉送容器本身是否在執行，應由 Zabbix 監控(容器停止的觸發條件)。
- 容器改名後，要等轉送容器重啟才會用新名稱(容器 ID 不變時名稱有快取)。
- 映像檔檢查假設 NAS 的 docker 不是用 containerd 映像檔儲存(那種模式下 Image ID 是 manifest 的 digest,和 `images.lock` 不同，檢查會失敗)。現在的 Container Station 已確認不是;詳見 [tools/README.md](../tools/README.md)。
