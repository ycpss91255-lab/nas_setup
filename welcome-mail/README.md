# LDAP 新帳號歡迎信

服務透過 LDAPS 持續接收 LDAP 變更事件。第一次完整同步結束時，服務只將 `mail` 非空的現有帳號 UUID 寫入 `state/notified.json`，作為首次同步基準。沒有信箱的帳號日後補上信箱時也會收到歡迎信。首次同步中斷會重新開始。

之後新增的帳號有 `mail` 就寄出[歡迎信](template.txt)，沒有信箱就等補上。信中包含帳號和 NAS 改密碼網址，不含密碼。寄信前會先寫回一次狀態檔確認可寫入，寫入失敗就不寄信。寄送成功後才以新檔取代狀態檔。相同 UUID 改名或重播事件都不重寄，刪除再建立同名帳號會有新 UUID。若 SMTP 已收信但狀態尚未寫入就中斷，重連時可能重寄。

## 部署前

- NAS 需有 Container Station、Docker Compose，以及可執行 Docker 的 SSH 帳號。
- LDAP 伺服器需支援 RFC 4533 的 `refreshAndPersist`。確認 `uid=ldap-reader,ou=people,<LDAP_BASE>` 能同步 `ou=people` 下的 `posixAccount`，並讀取 `uid`、`cn`、`mail`。LDAPS 網址要符合憑證名稱。
- 在 NAS 準備 LDAP CA 憑證和查詢帳號密碼檔。下方兩個檔案參數都填 NAS 上的絕對路徑。
- 寄件地址從 NAS 保管庫的 `/share/ZFS23_DATA/nas-backup/vault/secrets/mail-sender` 讀取。檔案權限設為 `600`，內容只有一行，例如 `sender@example.com`。同一目錄下的 `mail-app-pw` 只存放該帳號的應用程式密碼。安裝時會確認這兩個檔案都存在且權限為 `600`，容器會以唯讀方式掛載這兩個檔案。服務透過 SMTPS 連線至 `smtp.gmail.com` 的 465 連接埠。
- 啟用 [NAS Syslog 的 UDP 514 和 Err 通知](../syslog/README.md)。`--syslog-host` 填 NAS 區網 IP。

## 安裝與檢查

在本目錄執行。

```sh
bash welcome-mail.sh install --nas admin@nas --syslog-host 192.0.2.1 \
  --ldap-base dc=example,dc=com --ldap-uri ldaps://ldap.example.com \
  --nas-url https://nas.example.com --ldap-ca-file /vault/ca.pem \
  --ldap-password-file /vault/reader

bash welcome-mail.sh check --nas admin@nas
```

安裝會上傳到 `/share/Container/welcome-mail`，建置映像並啟動容器。首次同步完成後再執行 `check`，確認容器可執行命令、狀態目錄可寫入、狀態檔是以小寫標準 UUID 為鍵、值皆為 `true` 的 JSON 物件，且沒有 `state/fault` 和 `state/fault-mail`。修改範本後重跑安裝，原有狀態會保留。

LDAP 連線失敗會等 1 秒、2 秒再試，連續三次未完成同步才回報錯誤並由容器自動重啟。每次完成同步都會重設重試計數。

`state/fault-mail` 記錄寄信失敗（`mail`），`state/fault` 記錄其他故障中最近一次告警的種類（`ldap`、`state`、`crash`）。只有對應標記不存在或種類改變時，服務才會送出一句英文的 Err 並寫入新種類。首次同步完成時，服務會寫入基準。後續每次同步完成時，服務會先重新讀取並驗證狀態檔，再寫回狀態。寫入成功後才會清除 `state/fault`。寄信成功並寫入狀態後只清除 `state/fault-mail`。若標記寫入失敗，服務會在記憶體中記住故障種類，並只等待一次（3600 秒）。若是致命錯誤，服務會在等待結束後以狀態碼 1 結束。若狀態目錄持續無法寫入，每次容器重啟都會再送一筆 Err，因每次重啟前會等待 3600 秒，最多約每小時一筆。

寄送失敗時先檢查信箱與寄件設定，修正後在 NAS 執行 `docker restart welcome-mail`，重新同步會重試。狀態檔損壞時服務停止處理，請從備份還原後重新啟動。

## 移除

`bash welcome-mail.sh remove --nas admin@nas` 會移除容器和本機建置的映像，接著只刪除 `welcome.py`、`template.txt`、`Dockerfile`、`compose.yaml` 和 `.env`。`state/` 內的所有檔案及其他自訂檔案都會保留，`state` 和部署目錄 `/share/Container/welcome-mail` 各自為空時才會移除。重新安裝後會沿用原有的同步基準。
