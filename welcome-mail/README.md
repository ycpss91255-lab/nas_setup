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

- 工作站需有 Bash、Docker、GNU coreutils，並能用 SSH 登入 NAS。首次建置或映像內容改變時，工作站需能取得 Debian 基底映像與套件。NAS 不需連外下載映像或套件。
- NAS 需有 Container Station、Docker Compose 和 `/usr/local/Python3/bin/python3`。SSH 帳號須能操作 Docker、寫入保管庫及調整資料夾權限。先建好新人資料夾、分享密碼檔的上層目錄，並放好 LDAP CA 憑證。
- LDAP 伺服器需支援 RFC 4533 的 `refreshAndPersist`。查詢用的唯讀帳號由參數 `--ldap-bind-user` 指定，確認 `uid=<帳號>,ou=people,<LDAP_BASE>` 能同步 `ou=people` 下的 `posixAccount`，並讀取 `uid`、`gecos`、`mail`、`entryUUID`。LDAPS 網址要符合憑證名稱。
- 憑證與密碼檔填 NAS 絕對路徑。分享密碼檔的實際路徑須在共用資料夾外。`SHARE_PATH` 填 File Station 的路徑，例如 `/shared/新人資料`。分享帳號須能進入沿途每層目錄。
- 準備 LDAP 查詢密碼、Gmail 應用程式密碼與寄件地址。服務透過 SMTPS 連線至 `smtp.gmail.com:465`。
- 啟用 [NAS Syslog 的 UDP、TCP 514 和 Err 通知](../syslog/README.md)。`--syslog-host` 填 NAS 區網 IP。分享操作以 TCP 傳送紀錄，紀錄傳送失敗仍會寄信。

## 專用帳號

**`install` 和 `remove` 會變更 NAS。**

歡迎信安裝程序會呼叫 `share-account.sh install` 建立並檢查低權限分享帳號。請勿與其他用途共用。NAS 管理員與分享帳號都不支援兩步驟驗證，登入失敗不重試。只有帳號腳本會詢問管理員密碼，也可用 `--admin-password-file /home/ops/nas-password` 讀取工作站上權限為 `600` 的檔案第一行。管理員帳密不會寫進服務設定或容器。

若要單獨檢查帳號，在本目錄執行以下指令。帳號腳本可用 `--nas-python` 指定 NAS 上的 Python 3 路徑。

```sh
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

在工作站的本目錄執行一個指令，即可從建立分享帳號到啟動並檢查服務。

```sh
./welcome-mail.sh install
```

1. 依序詢問缺少的 NAS SSH 目標、Syslog 主機、LDAP 基底、LDAPS 網址、CA 路徑、查詢密碼檔路徑、查詢帳號、分享帳號、分享密碼檔路徑、分享資料夾與 NAS 管理員帳號。不合格式會重問。全部答完才將回答補進工作站的 `welcome-mail.conf`，權限設為 `600`。
2. 唯讀檢查 NAS。缺 CA，或 `mail-app-pw`、`mail-sender` 權限不是 `600` 會停止。LDAP 查詢密碼檔、保管庫 `/share/ZFS23_DATA/nas-backup/vault/secrets/` 下的 `mail-app-pw`（應用程式密碼）與 `mail-sender`（寄件地址）缺哪個才問哪個。隱藏輸入後透過 SSH 建立權限為 `600` 的檔案，已有的檔案不覆寫。密碼輸錯時，刪除 NAS 上對應的檔案再重跑，會重新詢問並重建容器。容器只唯讀掛載所需檔案。
3. 帳號腳本詢問管理員密碼，建立或沿用分享帳號。檢查通過才繼續，之後無需輸入。
4. 工作站以 Dockerfile 和映像內三個檔案內容的 SHA-256 前 12 碼作為標籤。NAS 若已有 `welcome-mail:<標籤>` 就直接使用。否則工作站建置 `linux/amd64` 映像，經 SSH 載入 NAS，比對 Image ID 後才上傳 `compose.yaml` 與 `.env` 到 `/share/Container/welcome-mail`，啟動服務。容器使用主機網路與 `CST-8` 時區。
5. 每 2 秒執行一次服務檢查，最多等待 120 秒。這次啟動後同步完成、狀態檔有效、狀態目錄可寫且沒有故障標記才成功。逾時請在 NAS 查看 `docker logs welcome-mail`。

可用 `--config FILE` 指定其他設定檔，格式見 [welcome-mail.conf.example](welcome-mail.conf.example)。每行 `KEY=值`，空格直接寫，不加引號。只有選填的 `DENY_SHARE` 可重複。指令參數優先，例如 `--admin-user operator` 覆蓋 `ADMIN_USER`，一或多個 `--deny-share` 取代整份禁止清單。參數給齊時不寫設定檔。請勿在設定檔填入密碼或寄件地址。

重跑會沿用設定、帳號、密碼檔與 `state/`，已通知的帳號不重寄。設定與映像相同時 Compose 不重建容器。沒有終端機時，缺設定會列出缺項並以 2 結束，不連 NAS。無人安裝須先備妥三個機密檔，並指定管理員密碼檔。

```sh
./welcome-mail.sh install --config welcome-mail.conf --admin-password-file /home/ops/nas-password
./welcome-mail.sh check --nas admin@nas
```

`check`、`send` 和 `remove` 仍須指定 `--nas`。安裝設定的參數（例如 `--ldap-uri`、`--share-path`）只能用在 `install`，同名環境變數也不會採用。

LDAP 連線失敗會等 1 秒、2 秒再試，連續三次未完成同步才回報錯誤並由容器自動重啟。每次完成同步都會重設重試計數。

`state/fault-mail` 記錄自動建立或清理連結、寄信失敗（`mail`），`state/fault` 記錄其他故障中最近一次告警的種類（`ldap`、`state`、`crash`）。只有對應標記不存在或種類改變時，服務才會送出一筆故障 Err 並寫入新種類。標記檔的修改時間（mtime）代表故障開始時間，同一故障持續或種類改變時都保留原時間。服務會先在同一目錄寫入暫存檔，將 mtime 設為故障開始時間，再以 `os.replace` 原子替換標記檔。若寫入、設定時間或替換失敗，原檔內容與 mtime 維持不變，服務會清理暫存檔。

若標記寫入失敗，服務會在記憶體中保留故障種類和開始時間，等待 3600 秒後以原本的開始時間重試寫入一次。若是致命錯誤，服務會在重試後以狀態碼 1 結束。若兩次寫入都失敗且沒有舊標記，程序結束後故障紀錄就會遺失，之後服務恢復時不會寄出這次故障的恢復信。若狀態目錄持續無法寫入，且沒有同種類的舊標記，每次容器重啟都會再送一筆 Err，最多約每小時一筆。

首次同步完成時，服務會寫入基準。後續每次同步完成時，服務會先重新讀取並驗證狀態檔，再寫回狀態。同步並寫入成功後，服務會檢查 `state/fault`。

每次 LDAP 重新連線都會同步所有帳號，重新建立待處理清單。只有本次連線已完成同步且清單為空時，服務才會檢查 `state/fault-mail`，即使本次同步沒有寄信也一樣。寄信失敗、分享帳號登入遭拒或仍需試登入而未寄出的帳號都會留在清單中。自動重寄成功並寫入狀態、信箱被移除或帳號被刪除時，服務會將該帳號移出清單，並再次檢查恢復條件。

只有檔案或記憶體中有對應故障紀錄時，服務才會再送一筆恢復 Err，讓 NAS 寄出恢復信。訊息以英文列出恢復與故障開始時間，採本機時間（`YYYY-MM-DD HH:MM`）。送出成功後才清除對應紀錄，送出失敗則保留，等下次符合相同恢復條件時重試。手動補寄本身不會送出恢復通知或清除紀錄。下次同步完成且沒有待處理的失敗帳號時，服務才會送出恢復通知。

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

`./welcome-mail.sh remove --nas admin@nas` 會移除容器、NAS 上的 `welcome-mail` 映像與舊版 Compose 本機建置的映像，刪除部署目錄的 `compose.yaml`、`.env` 及舊版留下的 `welcome.py`、`share_link.py`、`template.txt`、`Dockerfile`。`state/` 內的檔案與自訂檔案會保留，`state` 和部署目錄各自為空時才移除。機密檔與分享帳號也會保留，重新安裝會沿用同步基準。如需刪除帳號，請依[專用帳號](#專用帳號)的步驟操作。
