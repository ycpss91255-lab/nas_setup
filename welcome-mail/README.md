# LDAP 新帳號歡迎信

## 目錄

- [運作方式](#運作方式)
- [部署前](#部署前)
- [專用帳號](#專用帳號)
- [安裝與檢查](#安裝與檢查)
- [手動寄信](#手動寄信)
- [移除](#移除)

## 運作方式

服務透過 LDAPS 持續接收 LDAP 變更事件。第一次完整同步結束時，服務會將所有現有帳號的 UUID 寫入 `state/notified.json`，作為首次同步基準，沒有信箱的帳號也包含在內。這些帳號一律視為已通知，日後補上信箱也不會自動寄信；需要時請用[手動寄信](#手動寄信)。首次同步中斷會重新開始。

首次同步之後新增的帳號有 `mail` 就寄出[歡迎信](template.txt)，沒有信箱就等補上。稱呼取自 NAS 網頁顯示的 `gecos`，缺少或空白時用 `uid`。信中包含帳號、新人資料連結、連結密碼和本地到期日，不含帳號密碼。寄信前會先寫回一次狀態檔確認可寫入，寫入失敗就不寄信。寄送成功後才以新檔取代狀態檔。相同 UUID 改名或重播事件都不重寄，刪除再建立同名帳號會有新 UUID。若 SMTP 已收信但狀態尚未寫入就中斷，重連時可能重寄。

自動和手動寄信都會在鎖住狀態目錄後，先把分享帳號、資料夾路徑和現有分享連結的 ssid 存到 `state/pending-link.json`，再以 `uid` 為名建立有效 7 天的個人連結。每次產生 16 碼隨機英數密碼。`state/share-links.tsv` 記錄連結與帳號的對應，不存密碼。建立連結失敗就不寄信，暫存清單會保留到下次嘗試。寄送成功後先刪除暫存清單，再記錄已通知的 UUID。

寄信失敗會撤銷新連結，確認刪除後才移除暫存清單。若撤銷失敗或服務中斷，下次寄信前會先撤銷清單所記錄的資料夾內不在暫存清單上的所有連結。清單損壞或清理失敗時，服務會保留清單，暫停建立連結與寄信。若 SMTP 已收信後連線才出錯，服務會撤銷第一封信的連結，重試時再寄一封新信。

若更換 `--share-user` 後仍有暫存清單，服務會暫停寄信。請先在 NAS 網頁撤銷舊帳號遺留的連結，再刪除 `state/pending-link.json`。

## 部署前

- NAS 需有 Container Station、Docker Compose，以及可執行 Docker 的 SSH 帳號。
- LDAP 伺服器需支援 RFC 4533 的 `refreshAndPersist`。查詢用的唯讀帳號由參數 `--ldap-bind-user` 指定，確認 `uid=<帳號>,ou=people,<LDAP_BASE>` 能同步 `ou=people` 下的 `posixAccount`，並讀取 `uid`、`gecos`、`mail`、`entryUUID`。LDAPS 網址要符合憑證名稱。
- 在 NAS 準備 LDAP CA 憑證和查詢帳號密碼檔。下方兩個檔案參數都填 NAS 上的絕對路徑。
- 依照[專用帳號](#專用帳號)建立並檢查歡迎信用的低權限 NAS 帳號，請勿與其他用途共用。
- `--share-path` 填 File Station 中以 `/` 開頭的資料夾路徑。`--share-password-file` 填 NAS 上的絕對路徑，第一行存放分享帳號密碼，檔案權限必須為 `600`。容器只將該檔唯讀掛載到 `/run/share-password`，不掛載整個機密目錄。
- 寄件地址從 NAS 保管庫的 `/share/ZFS23_DATA/nas-backup/vault/secrets/mail-sender` 讀取。檔案權限設為 `600`，內容只有一行，例如 `sender@example.com`。同一目錄下的 `mail-app-pw` 只存放該帳號的應用程式密碼。安裝時會確認這兩個檔案都存在且權限為 `600`，容器會以唯讀方式掛載這兩個檔案。服務透過 SMTPS 連線至 `smtp.gmail.com` 的 465 連接埠。
- 啟用 [NAS Syslog 的 UDP、TCP 514 和 Err 通知](../syslog/README.md)。`--syslog-host` 填 NAS 區網 IP。分享操作以 TCP 傳送紀錄，紀錄傳送失敗仍會寄信。

## 專用帳號

**`install` 和 `remove` 會變更 NAS。**

在管理員工作站的本目錄執行。可用 `--nas-python` 指定 NAS 上 Python 3 的絕對路徑。先在 NAS 建好新人資料夾和密碼檔的上層目錄。密碼檔的實際路徑須在共用資料夾外。分享帳號須能進入共用根目錄與新人資料夾之間的每一層目錄。以下範例使用 SSH 帳號 `admin`、NAS 管理員 `operator` 和分享帳號 `share-user`。每次執行會在終端機詢問一次管理員密碼，也可加上 `--admin-password-file /home/ops/nas-password`，讀取工作站上權限為 `600` 的檔案第一行。兩個帳號都不支援兩步驟驗證，登入失敗不重試。

```sh
bash share-account.sh install --nas admin@nas --admin-user operator \
  --share-user share-user --share-password-file /vault/share \
  --share-path "/shared/新人資料" --deny-share Home --deny-share Other

bash share-account.sh check --nas admin@nas --admin-user operator \
  --share-user share-user --share-password-file /vault/share \
  --share-path "/shared/新人資料"
```

`install` 建立本機帳號，在 NAS 產生 32 碼隨機英數密碼並存入權限為 `600` 的密碼檔。若上次中斷時已留下密碼檔，會沿用原檔。若留下的是空檔，請先手動刪除再重跑 `install`。建立時可重複指定 `--deny-share`，禁止存取列出的共用資料夾。既有帳號必須能用密碼檔登入，絕不重建或更換密碼。安裝會依需要設定應用程式權限與新人資料夾的 ACL，最後執行檢查。

`check` 只讀取設定，逐項顯示「正常」或「異常」。檢查本機帳號、管理員群組、密碼檔權限、兩個帳號的登入與管理員身分，確認分享帳號只允許使用 File Station、能列出新人資料夾、只列在指定共用資料夾的讀取清單，且不在任何寫入清單。清單只檢查直接列出該帳號的項目，不檢查群組。共用根目錄須可讀取和進入，且沒有此帳號的預設 ACL。新人資料夾及每層子目錄的存取和預設 ACL 都須為 `r-x`，檔案須為 `r--` 或 `r-x`。以上以有效權限為準，原始項目也不得含寫入權限。若檔案的 ACL 遮罩擋住必要權限，`install` 會回報「異常」，不調整遮罩。任一項異常時結束碼為 1。

歡迎信服務仍使用此帳號或帳號仍有分享連結時，`remove` 會拒絕移除。停用時先移除歡迎信服務或更換分享帳號，再撤銷舊帳號的所有分享連結，最後執行下列命令。

```sh
bash share-account.sh remove --nas admin@nas --admin-user operator \
  --share-user share-user --share-password-file /vault/share \
  --share-path "/shared/新人資料"
```

`remove` 會驗證帳號，清除新人資料夾樹中屬於此帳號的 ACL，刪除帳號與家目錄，共用根目錄的 ACL 由 NAS 刪除帳號時清掉，確認帳號消失後才刪除密碼檔。帳號已不存在時不刪除任何項目，結束碼為 0。若密碼檔仍在，會顯示路徑，確認不再需要後請手動刪除。

`install` 和 `remove` 只能調整登入 NAS 的 SSH 帳號所擁有的檔案。新人資料夾內若有其他人放的檔案需要調整，會停止並回報錯誤，請先在 NAS 網頁調整擁有者再重跑。

## 安裝與檢查

在本目錄執行。

```sh
bash welcome-mail.sh install --nas admin@nas --syslog-host 192.0.2.1 \
  --ldap-base dc=example,dc=com --ldap-uri ldaps://ldap.example.com \
  --ldap-ca-file /vault/ca.pem \
  --ldap-password-file /vault/reader --ldap-bind-user reader \
  --share-user share-user --share-password-file /vault/share \
  --share-path "/shared/新人資料"

bash welcome-mail.sh check --nas admin@nas
```

安裝會上傳到 `/share/Container/welcome-mail`，一併上傳 [共用模組](../radius/share_link.py)，建置映像並啟動容器。容器使用主機網路，透過本機 HTTPS 登入 NAS，時區為 `CST-8`（UTC+8）。升級時保留 `state/notified.json`，已通知的帳號不會自動重寄。首次同步完成後再執行 `check`，確認容器可執行命令、狀態目錄可寫入、狀態檔是以小寫標準 UUID 為鍵、值皆為 `true` 的 JSON 物件，且沒有 `state/fault`、`state/fault-mail` 和 `state/fault-login`。修改範本後重跑安裝，原有狀態會保留。

LDAP 連線失敗會等 1 秒、2 秒再試，連續三次未完成同步才回報錯誤並由容器自動重啟。每次完成同步都會重設重試計數。

`state/fault-mail` 記錄自動建立或清理連結、寄信失敗（`mail`），`state/fault` 記錄其他故障中最近一次告警的種類（`ldap`、`state`、`crash`）。只有對應標記不存在或種類改變時，服務才會送出一句英文的 Err 並寫入新種類。首次同步完成時，服務會寫入基準。後續每次同步完成時，服務會先重新讀取並驗證狀態檔，再寫回狀態。寫入成功後才會清除 `state/fault`。寄信成功並寫入狀態後只清除 `state/fault-mail`。若標記寫入失敗，服務會在記憶體中記住故障種類，並只等待一次（3600 秒）。若是致命錯誤，服務會在等待結束後以狀態碼 1 結束。若狀態目錄持續無法寫入，每次容器重啟都會再送一筆 Err，因每次重啟前會等待 3600 秒，最多約每小時一筆。

自動寄信時，只有 NAS 回覆 `authPassed=0` 或要求兩步驟驗證才算拒絕登入。服務會先將故障開始時間（Unix 時間戳記，單位為秒）寫入 `state/fault-login`，再送出一筆 Err 到 syslog。若寫入失敗，服務只回報狀態錯誤（`state`）。登入遭拒後，本輪不再嘗試寄信，待寄帳號留待下次處理。服務每次啟動算一輪，LDAP 重連仍算同一輪。

修正分享帳號的登入設定後，必須在 NAS 執行 `docker restart welcome-mail`。啟動時若有 `state/fault-login`，服務會在第一次寄信前或同步完成時（以先到者為準）試登入。成功時先刪除標記，再送出一筆 Err 到 syslog，由告警系統寄出一封列有故障和恢復時間的通知信。即使沒有待寄帳號，也會通知恢復。

試登入失敗時，服務會將原因印到標準錯誤並保留標記。若再次遭拒，本輪停止嘗試，不重複告警。若遇到連線失敗、HTML 錯誤頁、空白回應等其他錯誤，服務會在下次寄信前或同步完成時再試。寄信前遇到這類錯誤時，服務會透過 `state/fault-mail` 回報一次寄信失敗，帳號仍列為待寄。同步完成時遇到這類錯誤則只印出原因，服務繼續執行。

自動寄信時若分享連結操作失敗，可用 `docker logs welcome-mail` 查看原因。寄送失敗時先檢查分享帳號權限、暫存清單、信箱與寄件設定，修正後在 NAS 執行 `docker restart welcome-mail`，重新同步會重試。狀態檔損壞時服務停止處理，請從備份還原後重新啟動。

## 手動寄信

對指定帳號寄一封歡迎信，內容和自動寄出的相同。已通知的帳號也會再寄一次，例如首次同步前就存在、後來才補上信箱的帳號。容器要在執行中，且首次同步已完成（`state/notified.json` 已存在），否則不會寄信。

先用 `--dry-run` 確認會寄給誰。這只會查詢 LDAP，印出帳號和信箱，不登入 NAS 分享帳號、不建立連結、不寄信，也不讀寫狀態檔。

```sh
bash welcome-mail.sh send --nas admin@nas --user alice --user bob --dry-run
```

確認後拿掉 `--dry-run` 寄出。`--user` 可以重複指定多個帳號，查到同一個帳號只寄一次。信中的帳號名稱以 LDAP 上的為準。

```sh
bash welcome-mail.sh send --nas admin@nas --user alice --user bob
```

- 每個帳號寄送成功後才寫入已通知清單。`state/fault-mail` 不會因手動寄信而清除。
- NAS 第一次拒絕分享帳號登入時就停止，不再處理其餘帳號。手動寄信不讀寫 `state/fault-login`。
- 帳號不存在、沒有信箱、查詢、其他連結操作或寄信失敗時，會顯示錯誤並跳過，繼續處理其他帳號。
- 全部成功時結束碼為 0，只要有一個帳號失敗就是 1，參數錯誤（含不合法的帳號名稱）為 2。
- 手動寄信的失敗只顯示在終端機，不會送 Err 到 syslog。
- 與服務同時寫入狀態檔時會互相等待，不會蓋掉彼此的紀錄。

## 移除

`bash welcome-mail.sh remove --nas admin@nas` 會移除容器和本機建置的映像，接著只刪除 `welcome.py`、`share_link.py`、`template.txt`、`Dockerfile`、`compose.yaml` 和 `.env`。`state/` 內的所有檔案及其他自訂檔案都會保留，`state` 和部署目錄 `/share/Container/welcome-mail` 各自為空時才會移除。重新安裝後會沿用原有的同步基準。
