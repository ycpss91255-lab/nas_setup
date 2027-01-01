# LDAP 新帳號歡迎信

## 目錄

- [運作方式](#運作方式)
- [部署前](#部署前)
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
- 為歡迎信建立專用的低權限 NAS 帳號（`--share-user`）。不要授予管理員權限，只給新人資料夾的唯讀權限，應用程式只允許 File Station。此帳號只能看見和撤銷自己建立的連結。請勿共用帳號，以免復原時撤銷其他用途的連結。登入不支援兩步驟驗證。
- `--share-path` 填 File Station 中以 `/` 開頭的資料夾路徑。`--share-password-file` 填 NAS 上的絕對路徑，第一行存放分享帳號密碼，檔案權限必須為 `600`。容器只將該檔唯讀掛載到 `/run/share-password`，不掛載整個機密目錄。
- 寄件地址從 NAS 保管庫的 `/share/ZFS23_DATA/nas-backup/vault/secrets/mail-sender` 讀取。檔案權限設為 `600`，內容只有一行，例如 `sender@example.com`。同一目錄下的 `mail-app-pw` 只存放該帳號的應用程式密碼。安裝時會確認這兩個檔案都存在且權限為 `600`，容器會以唯讀方式掛載這兩個檔案。服務透過 SMTPS 連線至 `smtp.gmail.com` 的 465 連接埠。
- 啟用 [NAS Syslog 的 UDP、TCP 514 和 Err 通知](../syslog/README.md)。`--syslog-host` 填 NAS 區網 IP。分享操作以 TCP 傳送紀錄，紀錄傳送失敗仍會寄信。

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

`state/fault-mail` 記錄自動建立或清理連結、寄信失敗（`mail`），`state/fault` 記錄其他故障中最近一次告警的種類（`ldap`、`state`、`crash`）。只有對應標記不存在或種類改變時，服務才會送出一筆故障 Err 並寫入新種類。標記檔的修改時間（mtime）代表故障開始時間，同一故障持續或種類改變時都保留原時間。服務會先在同一目錄寫入暫存檔，將 mtime 設為故障開始時間，再以 `os.replace` 原子替換標記檔。若寫入、設定時間或替換失敗，原檔內容與 mtime 維持不變，服務會清理暫存檔。

若標記寫入失敗，服務會在記憶體中保留故障種類和開始時間，等待 3600 秒後以原本的開始時間重試寫入一次。若是致命錯誤，服務會在重試後以狀態碼 1 結束。若兩次寫入都失敗且沒有舊標記，程序結束後故障紀錄就會遺失，之後服務恢復時不會寄出這次故障的恢復信。若狀態目錄持續無法寫入，且沒有同種類的舊標記，每次容器重啟都會再送一筆 Err，最多約每小時一筆。

首次同步完成時，服務會寫入基準。後續每次同步完成時，服務會先重新讀取並驗證狀態檔，再寫回狀態。同步並寫入成功後，服務會檢查 `state/fault`。每次 LDAP 連線會重新記錄自動寄信結果。寄信失敗的帳號要等自動重寄成功才移出失敗清單。只有本次連線已完成首次同步、至少成功寄信並寫入狀態一次，且失敗清單為空時，服務才會檢查 `state/fault-mail`。同步前的寄信結果會等到同步完成時一併判斷。

只有檔案或記憶體中有對應故障紀錄時，服務才會再送一筆恢復 Err，讓 NAS 寄出恢復信。訊息以英文列出恢復與故障開始時間，採本機時間（`YYYY-MM-DD HH:MM`）。送出成功後才清除對應紀錄，送出失敗則保留，等下次符合相同恢復條件時重試。手動補寄成功不會觸發恢復通知或清除紀錄。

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
