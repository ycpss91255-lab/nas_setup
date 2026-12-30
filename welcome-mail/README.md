# LDAP 新帳號歡迎信

服務透過 LDAPS 持續接收 LDAP 變更事件。第一次完整同步結束時，服務會把現有帳號的 UUID 寫入 `state/notified.json`，即使沒有信箱也會記錄，避免補寄給舊帳號。首次同步中斷會重新開始。

之後新增的帳號有 `mail` 就寄出[歡迎信](template.txt)，沒有信箱就等補上。信中包含帳號和 NAS 改密碼網址，不含密碼。寄送成功後才以新檔取代狀態檔。相同 UUID 改名或重播事件都不重寄，刪除再建立同名帳號會有新 UUID。若 SMTP 已收信但狀態尚未寫入就中斷，重連時可能重寄。

## 部署前

- NAS 需有 Container Station、支援多個 `--env-file` 的 Docker Compose，以及可執行 Docker 的 SSH 帳號。
- LDAP 伺服器需支援 RFC 4533 的 `refreshAndPersist`。確認 `uid=ldap-reader,ou=people,<LDAP_BASE>` 能同步 `ou=people` 下的 `posixAccount`，並讀取 `uid`、`cn`、`mail`。LDAPS 網址要符合憑證名稱。
- 在 NAS 準備 LDAP CA 憑證和查詢帳號密碼檔。下方兩個檔案參數都填 NAS 上的絕對路徑。
- 在 NAS 的 `/share/Container/mail.env` 寫一行 `MAIL_SENDER=sender@example.com`，換成實際的 Gmail 寄件帳號。在 `/share/Container/mail-app-pw` 只放該帳號的應用程式密碼。兩個密碼檔都設為權限 `600`。服務使用 `smtp.gmail.com` 的 SMTPS 465。
- 啟用 [NAS Syslog 的 UDP 514 和 Err 通知](../syslog/README.md)。`--syslog-host` 填 NAS 區網 IP。

## 安裝與檢查

在本目錄執行，確認預覽後移除 `--dry-run` 再執行一次。

```sh
bash welcome-mail.sh install --nas admin@nas --syslog-host 192.0.2.1 \
  --ldap-base dc=example,dc=com --ldap-uri ldaps://ldap.example.com \
  --nas-url https://nas.example.com --ldap-ca-file /vault/ca.pem \
  --ldap-password-file /vault/reader --dry-run

bash welcome-mail.sh check --nas admin@nas
```

安裝會上傳到 `/share/Container/welcome-mail`，建置映像並啟動容器。首次同步完成後再執行 `check`，確認容器可執行命令、狀態檔是 JSON 物件、沒有 LDAP 斷線標記且寄件密碼檔權限為 600。修改範本後重跑安裝，原有狀態會保留。

LDAP 連線失敗會等 1 秒、2 秒再試，連續三次失敗送一筆英文 Err，容器自動重啟。斷線標記跨重啟保留，完成同步後清除。寄送失敗時先檢查信箱與寄件設定，修正後在 NAS 執行 `docker restart welcome-mail`，重新同步會重試。狀態檔損壞時服務停止處理，請從備份還原後重新啟動。

## 移除

`bash welcome-mail.sh remove --nas admin@nas` 會停止容器並移除部署檔案，保留狀態目錄、寄件設定及密碼檔。可加 `--dry-run` 預覽。
