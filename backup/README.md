# NAS 備份複製到 USB(加密)

NAS 的系統設定與重要資料每天用 NAS 內建的 Hybrid Backup Sync 3(HBS3)加密備份到 USB 硬碟，目標是 NAS 壞掉時能重建整個系統。備份可以在一般電腦上用 QNAP 官方的 QuDedup Extract Tool 還原，不需要 NAS。

原本的自建加密腳本 `nas-backup-to-usb.sh` 與部署它的 root 排程工具已經移除。USB 上它留下的舊備份還在，還原方法見[舊的加密備份](#舊的加密備份已停用)。

## 目錄

- [HBS3 備份工作](#hbs3-備份工作)
  - [備份範圍](#備份範圍)
  - [工作設定](#工作設定)
  - [失敗通知](#失敗通知)
  - [加密密碼](#加密密碼)
  - [檢查備份](#檢查備份)
- [用 QuDedup Extract Tool 還原](#用-qudedup-extract-tool-還原)
  - [把備份複製到電腦](#把備份複製到電腦)
  - [安裝工具](#安裝工具)
  - [還原步驟](#還原步驟)
  - [已驗證的範圍](#已驗證的範圍)
- [還原 NAS 系統設定](#還原-nas-系統設定)
  - [設定檔包含什麼](#設定檔包含什麼)
  - [系統設定的還原步驟](#系統設定的還原步驟)
  - [整台 NAS 重建的順序](#整台-nas-重建的順序)
- [每季還原演練](#每季還原演練)
  - [演練步驟](#演練步驟)
  - [看結果](#看結果)
  - [演練紀錄](#演練紀錄)
- [舊的加密備份(已停用)](#舊的加密備份已停用)

## HBS3 備份工作

### 備份範圍

- **有備份**:`nas-backup`(NAS 系統設定、LDAP、憑證與密碼檔)，以及 `Container` 底下各服務的設定、密碼和憑證。
- **不備份**:使用者家目錄、共用資料夾裡的資料、Syslog 內容、Zabbix 資料庫(歷史監控資料)。
- 名為 `state` 的資料夾會被略過，新服務的重要資料不要放在這類資料夾。歡迎信的分享連結對應紀錄不會備份。重建後要自行檢查舊連結。第一次同步時，歡迎信服務會把現有帳號都當成已通知，不會重寄。
- `Container` 以外的程式由各自的部署腳本重新安裝。到期日提醒的清單要在安裝時指定放在 `nas-backup` 底下才會備份(見 [syslog 的到期日提醒](../syslog/README.md#到期日提醒));沒有指定時不備份，重建後要重填。

新增或搬移服務後，在管理電腦執行唯讀檢查，確認各容器的 compose 資料夾和掛載的共用資料夾都在備份範圍。停止中的容器也會檢查。只採計來源含 `nas-backup` 的備份工作。工作須啟用、有排程、開啟加密，且不能略過隱藏檔。

```sh
bash backup/check-scope.sh --nas <NAS 的 SSH 目標>
```

- 每個採計的工作都要涵蓋應備份的資料夾。只要有一個漏掉，就會顯示 `沒有備份 <容器>：<路徑>`。到 HBS3 → 備份與還原 → 工作 → 編輯，補齊各工作的來源。不要另開新工作。
- 顯示 `備份工作 <工作名稱> 會略過隱藏檔` 時，取消排除隱藏檔，才能備份 `.env`。
- 管理電腦透過管線讀取工作設定，不寫入暫存檔。工作設定的 JSON 損壞，或備份工作缺少 `backup.source`、`filter.hidden`、`filter.name.exclude` 任一欄位或型別錯誤時，檢查失敗。兩個篩選欄位的值為 `null` 表示未設定篩選。
- NAS 會列出掛載與 compose 資料夾下最多四層的子目錄，跳過 `monitor-data/zabbix/postgres` 和 `syslog`。管理電腦再比對各工作的排除樣式。讀不到子目錄時會提醒並列出路徑，檢查失敗。
- 每個被略過的路徑只列一次。可重建的 `Container/welcome-mail/state`、`Container/log-forwarder/state`、`Container/syslog-watch/state`、`Container/login-watch/state` 及其子路徑只提醒。掛載或 compose 資料夾底下名稱是 `backup-八位日期` 開頭的舊備份也只提醒，它本身被容器掛載時仍算失敗。其他路徑會顯示 `<容器> 的 <路徑> 會被篩選條件略過`，檢查失敗。
- Docker volume 只提醒一次，不算失敗。
- 通過時顯示 `備份範圍完整，共 N 個容器`，有提醒時加上 `，另有 M 個提醒`。

### 工作設定

在 NAS 網頁開「HBS 3 混合型備份與同步中心」→ 備份與還原 → 建立 → 新增備份工作。第一次開 HBS3 要先同意它的條款。

| 項目 | 設定 |
|---|---|
| 工作名稱 | `nas-backup-to-usb` |
| 來源 | 本機 NAS 的 `nas-backup`，以及 `Container` 底下的 `container-station-data/application`、`dns`、`log-forwarder`、`login-watch`、`monitor/zabbix`、`monitor/zabbix-https`、`syslog-watch`、`welcome-mail`、`wifi-radius` |
| 目的地 | 本機 NAS → USB 硬碟的共用資料夾 → 新建資料夾 `hbs3-backup`(實際存成 `hbs3-backup/nas-backup-to-usb.qdff/`) |
| 排程 | 每天 02:30 |
| 版本管理 | 智慧型版本控制：每小時 0、每日 7、每週 4、每月 0(「套用前保留版本數」用預設 10) |
| QuDedup | 開啟(還原時要用 QuDedup Extract Tool,見下面) |
| 用戶端加密 | 開啟，密碼見[加密密碼](#加密密碼) |
| 篩選條件 | 隱藏檔案(例如 `.env`)要能備份到 |
| 篩選排除的名稱 | `backup-2026*`、`*.bak-*`、`state` |
| 快照 | 目前關閉 |
| 規則 → 選項 → 通知觸發條件 | 勾「當工作失敗時」 |

- 建立時勾「立即備份」跑第一次，確認狀態是「成功」。
- 容器的密碼放在 `.env` 這類隱藏檔(名稱以 `.` 開頭),篩選條件不能排除隱藏檔。2026-12-31 還原當天的備份,確認 `.env` 有備份到。

### 失敗通知

工作失敗時要寄信給管理者。要設兩個地方:

1. HBS3 工作 → 編輯 → 規則 → 選項 → 通知觸發條件：勾「當工作失敗時」→ 儲存。
2. 通知中心 → 系統通知規則 → 事件通知：要有一條「Hybrid Backup Sync」的規則，而且是開啟的。
   - 可以在第 1 步按「儲存」之前，點同一頁下方提示「在傳送通知前，必須先設定…」後面的「設定「通知中心」」連結，會直接開新增規則的畫面;或直接開通知中心 → 系統通知規則 → 事件通知 → 建立規則。
   - 事件：混合型備份與同步中心全選(含「自訂任務事件」)。
   - 嚴重性層級：警告、錯誤。
   - 方式：電子郵件，收件者填管理者的信箱。
   - 最後問要不要套用到其他 App 時選「否」。

- 這個通知只在工作**執行而且失敗**時才會發。工作被停用、排程被刪掉或 HBS3 沒有啟動時，不會有失敗事件，也不會寄信。所以還是要定期照[檢查備份](#檢查備份)看「上次備份」的時間。

### 加密密碼

- 加密密碼存放於管理者的本機密碼檔（不在 repo 內），由管理者在建立工作時自己輸入。
- `nas-backup` 裡的金鑰也會一起備份，所以這組密碼保護的是全部內容。
- 還原一定要這個密碼。NAS 壞掉時它不能跟著不見，要另外存在 NAS 以外的地方(密碼管理器或紙本)，不要和備份 USB 放在一起。
- 加密密碼在**建立工作時**設定，之後不能修改;還原要用建立該工作時設定的那組，所以要一直保留，直到不再需要那些備份為止。

### 檢查備份

- HBS3 → 備份與還原 → 點工作：看「上次備份」的時間與狀態。
- 「檢查資料完整性」可以手動檢查 USB 上的備份是不是完整。
- 每隔一段時間用下面的步驟在電腦上實際還原一次，確認密碼和工具都能用。

## 用 QuDedup Extract Tool 還原

HBS3 開了 QuDedup,USB 上存的是 `nas-backup-to-usb.qdff` 資料夾，不能直接打開，要用 QNAP 的 QuDedup Extract Tool 還原。工具有 Windows、macOS、Ubuntu 版，只有圖形介面。還原不需要 NAS,也不需要網路。

NAS 還在時，也可以直接在 HBS3 的「還原」建立還原工作，不用下面的步驟。

### 把備份複製到電腦

- 備份 USB 是 ext4 格式。Ubuntu 插上就能讀(讀不到時用 `sudo cp -r` 複製出來，再 `sudo chown -R` 給自己);Windows、macOS 預設讀不到 ext4。
- Windows、macOS:先在一台 Ubuntu 電腦上把整個 `hbs3-backup/nas-backup-to-usb.qdff` 資料夾複製到 exFAT 格式的隨身碟(或用網路傳)，再拿到 Windows / macOS 上還原。手邊沒有 Ubuntu 電腦時，可以用 Ubuntu 的 Live USB 開機來複製(這個做法還沒實測)。
- 一定要複製**整個** `.qdff` 資料夾(裡面的 `dedup/`、`filedesc/`、`.db`、`.info` 都要)，不要只挑部分檔案。
- 建議先複製出來再還原，不要直接在備份 USB 上操作，避免誤刪 USB 上的備份。

### 安裝工具

到 QNAP 官網的工具下載頁(qnap.com → 支援 → 下載中心 → 工具程式，找「QuDedup Extract Tool」)，下載對應作業系統的版本。

- **Windows**:執行下載的安裝程式，照畫面完成安裝。
- **macOS**:打開下載的 `.dmg`,把 QuDedup Extract Tool 拖到「應用程式」。
- **Ubuntu**(x64):

  ```sh
  sudo apt install ./<下載的檔名>.deb
  ```

  安裝後從應用程式選單開「QuDedup Extract Tool」,或執行 `/usr/local/bin/QNAP/QuDedupExTool/QuDedupExTool.sh`。

### 還原步驟

1. 開 QuDedup Extract Tool。第一次開會出現設定畫面(Region、自動檢查更新照預設即可，沒有網路也能用):
   - 不要勾「Delete .qdff folder after extraction」(還原後刪掉 .qdff 資料夾)。
   - 按 Apply。
2. 按「Browse file」,選 `nas-backup-to-usb.qdff` 資料夾。
3. 跳出「Verify Password」時，輸入[加密密碼](#加密密碼),按 OK。
4. 左邊列出備份的版本(日期時間)。點要還原的版本，右邊會列出 `Container` 和 `nas-backup`。
5. 勾要還原的資料夾或檔案(全部還原就勾最上面的全選)，按「Extract」。
6. 提示還原後的大小時按 OK,再選一個空的資料夾當目的地(空間要夠)。目的地要是只有自己能進去的資料夾，例如 Ubuntu 先 `mkdir -m 700 ~/nas-restore`;不要還原到隨身碟或共用資料夾。
7. 問檔案衝突怎麼處理時，目的地是空的資料夾，選哪個都可以。
8. 右上角的「Background Tasks」清單狀態顯示「Completed」就完成，檔案在目的地的 `nas-backup/` 底下。

注意:

- 還原出來的檔案**沒有保留原本的權限與 ACL**,私鑰等機密檔案也變成一般權限(Ubuntu 上是 `644`)。只放在自己的電腦上，用完就刪掉;要放回 NAS 時，私鑰等檔案的權限要重設。
- 符號連結不會備份。
- 只要用到其中幾個檔案時，在第 5 步只勾那幾個，不用全部還原。

### 已驗證的範圍

- 2026-12-29 把 USB 上的 `.qdff` 複製出來，在 Ubuntu 24.04(沒有網路的容器)用 QuDedup Extract Tool 1.1.8 還原，輸入密碼後全部 218 個檔案都還原出來。和 NAS 上的原始檔逐一比對 sha256,兩邊都有的 217 個檔案全部相同(包含 LDAP 備份與最大的封存檔)。剩下的差異都是時間或篩選造成的:1 個是備份後才從 NAS 刪掉的檔案;NAS 上另有幾個備份後才新增的檔案，以及被篩選排除的系統資料夾檔案。
- 2026-12-31 USB 上有 4 個版本，選最新的版本還原成功，共 988 個檔案。還沒有測過還原較舊的版本。
- 還沒有在 Windows、macOS 上實際還原過，也還沒有直接從 USB 上還原過。

## 還原 NAS 系統設定

NAS 每週六 01:00 把系統設定匯出成 `.bin` 檔，放在 `nas-backup/nas-config/`。這一節是 NAS 重灌或換新機器時的還原方法。步驟整理自 QNAP 官方文件，**還沒有在 NAS 上實際還原過**。

### 設定檔包含什麼

| 有包含 | 沒有包含，要另外還原 |
|---|---|
| 一般系統設定 | 共用資料夾裡的資料 |
| 使用者與群組 | LDAP 資料庫(見 [ldap/WORKFLOW](../ldap/WORKFLOW.md)) |
| 共用資料夾的設定 | 各個 App 自己的設定，例如 HBS3 工作 |
| 部分網路設定 | 容器的設定與資料 |
| 已安裝 App 的清單 | 斷電後自動開機的設定 |

來源:QNAP 官方文件[備份系統設定](https://docs.qnap.com/operating-system/quts-hero/5.2.x/en-us/backing-up-system-settings-4CB1653B.html)。`.bin` 的內容不能在電腦上打開檢查。

### 系統設定的還原步驟

還原會重新啟動 NAS,全部服務都會中斷。**只在 NAS 重灌或換機器時做，不要在正常運作的 NAS 上試。**

還原前先確認:

- 作業系統同樣是 QuTS hero,版本和備份時相同或更新。
- 網路孔數量不能比原來少，否則不能還原網路設定。
- 儲存池和共用資料夾的路徑和原來相同。路徑不存在的共用資料夾，還原後會打不開。

步驟:

1. 照[用 QuDedup Extract Tool 還原](#用-qudedup-extract-tool-還原)取出最新的 `nas-config/*.bin`。
2. 控制台 → 系統 → 備份/還原 → 備份/還原設定，在「還原系統設定」按「還原」。
3. 上傳 `.bin` 檔，按「下一步」。
4. 一般系統設定：下一步。
5. 使用者與群組：勾「還原後保留目前的使用者帳號」並設定新密碼，避免還原後沒有帳號能登入。同名的使用者和群組會被設定檔的內容取代。跳過這步，共用資料夾也會一起跳過。
6. 共用資料夾：選要還原的資料夾。
7. 網路：按檢查 IP 衝突。舊 NAS 還開著時會衝突，要先關機。
8. App:**不在清單上的現有 App 會被移除**,不確定時按「略過」，之後再手動安裝。
9. 看過摘要後按「還原」，輸入目前帳號的密碼。NAS 會重新啟動。

來源:QNAP 官方文件[還原系統設定](https://docs.qnap.com/operating-system/quts-hero/5.2.x/en-us/restoring-system-settings-EAE921A4.html)。

### 整台 NAS 重建的順序

1. 還原系統設定。
2. 還原 LDAP 資料庫，步驟見 [ldap/WORKFLOW](../ldap/WORKFLOW.md)。帳號恢復後，其他服務才能登入。
3. 重新安裝 App。清單在還原出來的 `nas-backup/qpkg-list-*.txt`。
4. 把 `nas-backup` 放回 `/share/nas-backup`。將 `vault` 資料夾權限設成 700，裡面的檔案設成 600。
5. 把 `Container/` 底下各服務的設定放回 `/share/Container/`，私鑰和密碼檔的權限重設成 600。
6. 依各服務的 README 重建容器：`dns` → `wifi-radius` → `monitor` → `zabbix-https` → `log-forwarder` → `syslog-watch` → `login-watch` → `welcome-mail`。
7. 重新建立 HBS3 備份工作。
8. 確認 DNS 查得到名稱、Wi-Fi 能登入、節點能用 LDAP 帳號登入、監控收得到資料。

## 每季還原演練

每季做一次，確認備份真的能用。`restore-drill.sh` 在你的電腦上用完就刪的容器裡匯入 LDAP 備份，不會動到 NAS 和正式的 LDAP。輸出只有數量，沒有帳號名稱。

電腦要有 Docker 和 `ldap-utils`。第一次執行要能上網，會下載並編譯匯入工具;匯入時容器沒有網路。

演練由人執行，不會自動跑。用[到期日提醒](../syslog/README.md#到期日提醒)提醒：清單裡加一行 `quarterly restore drill|<下一次演練日期>`,日期前 30 天和 15 天各寄一封。每次做完，把日期改成下一次(約三個月後)。

### 演練步驟

1. 照[用 QuDedup Extract Tool 還原](#用-qudedup-extract-tool-還原),選最新的版本，全部還原到只有自己能進去的資料夾。
2. 執行演練:

   ```sh
   bash backup/restore-drill.sh --restored ~/nas-restore
   ```

3. 要和正式 LDAP 比對時，加上查詢帳號的密碼檔(權限 600)。只會讀取。查詢帳號不是 `ldap-reader` 時再加 `--bind-user <帳號>`:

   ```sh
   bash backup/restore-drill.sh --restored ~/nas-restore \
       --nas <NAS> --domain <LDAP 網域> \
       --ca <NAS 的 CA 憑證> --bind-pw-file <查詢帳號的密碼檔>
   ```

4. 結果寫進備份的 issue,只寫日期、數量和通過與否。
5. 刪掉還原出來的資料夾，裡面有私鑰和密碼:

   ```sh
   rm -rf ~/nas-restore
   ```

6. 把到期清單裡 `quarterly restore drill` 的日期改成下一次。

### 看結果

- `演練通過`:LDAP 能匯入，備份沒有過舊，NAS 系統設定檔和檢查清單上的容器設定都在。
- `缺少 <路徑>` 表示檔案不存在或為空。歡迎信需要 `nas-backup/vault/secrets/` 下的 `mail-app-pw` 和 `mail-sender`。請檢查 HBS3 工作的來源和篩選條件。
- `備份缺少 N`:有 N 個帳號或群組在備份之前就存在，備份裡卻沒有。不要用這份備份還原，先查原因。
- `備份後新增 N`:備份之後才建立的，屬於正常。
- `超過 8 天`:LDAP 或系統設定的每週備份停了，或還原時選到舊的版本。
- 系統設定檔只檢查檔案在不在和日期，不會檢查內容。
- 2027-01-01 15:57 以前的備份沒有 `welcome-mail`、`monitor/zabbix-https`、`syslog-watch`、`login-watch`，會列出缺少的項目並顯示`演練不通過`。

### 演練紀錄

| 日期 | 備份版本 | LDAP 匯入 | 和正式 LDAP 比對 | 缺少的設定 |
|---|---|---|---|---|
| 2026-12-31 | USB 備份 12-31 02:30，裡面的 LDAP 備份是 12-26 00:00 | 成功：32 筆項目、15 個帳號、8 個群組 | 備份缺少 0，備份後新增 2 | `tailscale`、`welcome-mail` |

## 舊的加密備份(已停用)

改用 HBS3 之前，自建腳本每天把 `/share/nas-backup` 打包、用 AES-256 加密後放到 USB 的 `nas-backup/`:

- 檔名是 `daily/nas-backup-YYYYMMDD.tar.gz.enc`(週日那份另外複製到 `weekly/`),旁邊有同名的 `.sha256` 檢查檔，兩者都是 `600` root。
- 加密用 `openssl enc -aes-256-cbc -salt -pbkdf2 -iter 200000`,密碼是一個金鑰檔。沒有金鑰檔就解不開。
- 腳本和它的 root 排程都已經移除，不會再產生新的舊格式備份。

還原時在一般的 Linux 電腦上，先用 `sudo -i bash` 切到 root 的 bash 再執行,做完 `exit`(USB 上的舊備份資料夾是 `700` root,一般帳號進不去)。NAS 的 `/root` 在很小的系統分割區，不要在 NAS 上照這段還原。

```bash
(
  set -o pipefail &&
  cd <USB 掛載點>/nas-backup/daily &&
  sha256sum -c nas-backup-YYYYMMDD.tar.gz.enc.sha256 &&
  install -d -m 700 /root/restore-YYYYMMDD &&
  openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass file:<金鑰檔> -in nas-backup-YYYYMMDD.tar.gz.enc | tar xzf - --numeric-owner -C /root/restore-YYYYMMDD &&
  echo 還原完成
)
```

- 還原到只有 root 能讀的資料夾，裡面有私鑰等機密，用完要刪。
- tar 沒有保存 ACL,要放回原位時只複製需要的檔案，權限照各服務的說明重設。
- 檢查碼不符或解密失敗時不會印「還原完成」,要先查原因再重試。
- 金鑰檔用完放回離線處，不要留在電腦上。
