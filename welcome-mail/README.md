# LDAP 新帳號歡迎信

## 目錄

- [運作方式](#運作方式)
- [部署前](#部署前)
- [安裝與檢查](#安裝與檢查)
- [手動寄信](#手動寄信)
- [移除](#移除)

## 運作方式

服務透過 LDAPS 持續接收 LDAP 變更事件。第一次完整同步結束時，服務會將所有現有帳號的 UUID 寫入 `state/notified.json`，作為首次同步基準，沒有信箱的帳號也包含在內。這些帳號一律視為已通知，日後補上信箱也不會自動寄信；需要時請用[手動寄信](#手動寄信)。首次同步中斷會重新開始。

首次同步之後新增的帳號有 `mail` 就寄出[歡迎信](template.txt)，沒有信箱就等補上。信中列出帳號，說明如何修改密碼、連上 Wi-Fi 和存取 NAS，並依設定提供 SSH 連線步驟與管理者聯絡方式。信中不含密碼與附件。寄信前會先寫回一次狀態檔確認可寫入，寫入失敗就不寄信。寄送成功後才以新檔取代狀態檔。相同 UUID 改名或重播事件都不重寄，刪除再建立同名帳號會有新 UUID。若 SMTP 已收信但狀態尚未寫入就中斷，重連時可能重寄。

## 部署前

- NAS 需有 Container Station、Docker Compose，以及可執行 Docker 的 SSH 帳號。
- LDAP 伺服器需支援 RFC 4533 的 `refreshAndPersist`。查詢用的唯讀帳號由參數 `--ldap-bind-user` 指定，確認 `uid=<帳號>,ou=people,<LDAP_BASE>` 能同步 `ou=people` 下的 `posixAccount`，並讀取 `uid`、`cn`、`mail`、`entryUUID`。LDAPS 網址要符合憑證名稱。
- 在 NAS 準備 LDAP CA 憑證和查詢帳號密碼檔。下方兩個檔案參數都填 NAS 上的絕對路徑。
- 寄件地址從 NAS 保管庫的 `/share/ZFS23_DATA/nas-backup/vault/secrets/mail-sender` 讀取。檔案權限設為 `600`，內容只有一行，例如 `sender@example.com`。同一目錄下的 `mail-app-pw` 只存放該帳號的應用程式密碼。安裝時會確認這兩個檔案都存在且權限為 `600`，容器會以唯讀方式掛載這兩個檔案。服務透過 SMTPS 連線至 `smtp.gmail.com` 的 465 連接埠。
- 啟用 [NAS Syslog 的 UDP 514 和 Err 通知](../syslog/README.md)。`--syslog-host` 填 NAS 區網 IP。

## 安裝與檢查

以下是 `install` 的選用設定。未設定時，信中會省略對應段落。

- `--smb-host` 提供各系統連線到 NAS 共用資料夾的 SMB 位址。
- `--resource-dir` 指定 File Station 的共用資源路徑，也是 SSH 設定資料夾的上層路徑。resource-dir 要指向一般使用者不能寫入的位置。
- `--wifi-ssid` 顯示 Wi-Fi 名稱。省略名稱時仍會保留連線說明。
- `--ssh-prefix` 指定 SSH 指令中的主機名稱前綴。只有同時設定這個參數和 `--resource-dir` 才會顯示 SSH 段落。
- `--admin-contact` 提供管理者聯絡方式。

每次執行 `install` 都會重寫 `.env`。重跑時請再次提供要保留的選用設定，漏給的設定會清空，對應段落也會從後續寄出的信中消失。

目前 LDAP 帳號不能用 SMB 登入 NAS，詳見 [LDAP 已知限制](../ldap/README.md#已知限制) 和 [#318](https://github.com/ycpss91255-lab/nas_setup/issues/318)。**開放前請勿設定 `--smb-host`**。開放後才可在下方的 `install` 指令加上 `--smb-host nas.example.com`。

在本目錄執行以下範例，請先換成部署環境的設定。

```sh
bash welcome-mail.sh install --nas admin@nas --syslog-host 192.0.2.1 \
  --ldap-base dc=example,dc=com --ldap-uri ldaps://ldap.example.com \
  --nas-url https://nas.example.com --ldap-ca-file /vault/ca.pem \
  --ldap-password-file /vault/reader --ldap-bind-user reader \
  --resource-dir lab-share/resources --wifi-ssid Example-WiFi \
  --ssh-prefix lab --admin-contact admin@example.com

bash welcome-mail.sh check --nas admin@nas
```

安裝會上傳到 `/share/Container/welcome-mail`，建置映像並啟動容器。首次同步完成後再執行 `check`，確認容器可執行命令、狀態目錄可寫入、狀態檔是以小寫標準 UUID 為鍵、值皆為 `true` 的 JSON 物件，且沒有 `state/fault` 和 `state/fault-mail`。修改範本後重跑安裝，原有狀態會保留。

LDAP 連線失敗會等 1 秒、2 秒再試，連續三次未完成同步才回報錯誤並由容器自動重啟。每次完成同步都會重設重試計數。

`state/fault-mail` 記錄寄信失敗（`mail`），`state/fault` 記錄其他故障中最近一次告警的種類（`ldap`、`state`、`crash`）。只有對應標記不存在或種類改變時，服務才會送出一句英文的 Err 並寫入新種類。首次同步完成時，服務會寫入基準。後續每次同步完成時，服務會先重新讀取並驗證狀態檔，再寫回狀態。寫入成功後才會清除 `state/fault`。寄信成功並寫入狀態後只清除 `state/fault-mail`。若標記寫入失敗，服務會在記憶體中記住故障種類，並只等待一次（3600 秒）。若是致命錯誤，服務會在等待結束後以狀態碼 1 結束。若狀態目錄持續無法寫入，每次容器重啟都會再送一筆 Err，因每次重啟前會等待 3600 秒，最多約每小時一筆。

寄送失敗時先檢查信箱與寄件設定，修正後在 NAS 執行 `docker restart welcome-mail`，重新同步會重試。狀態檔損壞時服務停止處理，請從備份還原後重新啟動。

## 手動寄信

對指定帳號寄一封歡迎信，內容和自動寄出的相同。已通知的帳號也會再寄一次，例如首次同步前就存在、後來才補上信箱的帳號。容器要在執行中，且首次同步已完成（`state/notified.json` 已存在），否則不會寄信。

先用 `--dry-run` 確認會寄給誰。這只會查詢 LDAP，印出帳號和信箱，不寄信也不讀寫狀態檔。

```sh
bash welcome-mail.sh send --nas admin@nas --user alice --user bob --dry-run
```

確認後拿掉 `--dry-run` 寄出。`--user` 可以重複指定多個帳號，查到同一個帳號只寄一次。信中的帳號名稱以 LDAP 上的為準。

```sh
bash welcome-mail.sh send --nas admin@nas --user alice --user bob
```

- 每個帳號寄送成功後才寫入已通知清單。`state/fault-mail` 不會因手動寄信而清除。
- 帳號不存在、沒有信箱、查詢失敗或寄信失敗時，會顯示錯誤並跳過，繼續處理其他帳號。
- 全部成功時結束碼為 0，只要有一個帳號失敗就是 1，參數錯誤（含不合法的帳號名稱）為 2。
- 手動寄信的失敗只顯示在終端機，不會送 Err 到 syslog。
- 與服務同時寫入狀態檔時會互相等待，不會蓋掉彼此的紀錄。

## 移除

`bash welcome-mail.sh remove --nas admin@nas` 會移除容器和本機建置的映像，接著只刪除 `welcome.py`、`template.txt`、`Dockerfile`、`compose.yaml` 和 `.env`。`state/` 內的所有檔案及其他自訂檔案都會保留，`state` 和部署目錄 `/share/Container/welcome-mail` 各自為空時才會移除。重新安裝後會沿用原有的同步基準。
