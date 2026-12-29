# NAS 備份複製到 USB(加密)

NAS 的備份資料夾 `/share/nas-backup` 每天用 NAS 內建的 Hybrid Backup Sync 3(HBS3)加密備份到 USB 硬碟。備份可以在一般電腦上用 QNAP 官方的 QuDedup Extract Tool 還原，不需要 NAS。

原本的自建加密腳本 `nas-backup-to-usb.sh` 與部署它的 root 排程工具已經移除。USB 上它留下的舊備份還在，還原方法見[舊的加密備份](#舊的加密備份已停用)。

## 目錄

- [HBS3 備份工作](#hbs3-備份工作)
  - [工作設定](#工作設定)
  - [失敗通知](#失敗通知)
  - [加密密碼](#加密密碼)
  - [檢查備份](#檢查備份)
- [用 QuDedup Extract Tool 還原](#用-qudedup-extract-tool-還原)
  - [把備份複製到電腦](#把備份複製到電腦)
  - [安裝工具](#安裝工具)
  - [還原步驟](#還原步驟)
  - [已驗證的範圍](#已驗證的範圍)
- [舊的加密備份(已停用)](#舊的加密備份已停用)

## HBS3 備份工作

### 工作設定

在 NAS 網頁開「HBS 3 混合型備份與同步中心」→ 備份與還原 → 建立 → 新增備份工作。第一次開 HBS3 要先同意它的條款。

| 項目 | 設定 |
|---|---|
| 工作名稱 | `nas-backup-to-usb` |
| 來源 | 本機 NAS 的 `nas-backup` 資料夾 |
| 目的地 | 本機 NAS → USB 硬碟的共用資料夾 → 新建資料夾 `hbs3-backup`(實際存成 `hbs3-backup/nas-backup-to-usb.qdff/`) |
| 排程 | 每天 02:30 |
| 版本管理 | 智慧型版本控制：每小時 0、每日 7、每週 4、每月 0(「套用前保留版本數」用預設 10) |
| QuDedup | 開啟(還原時要用 QuDedup Extract Tool,見下面) |
| 用戶端加密 | 開啟，密碼見[加密密碼](#加密密碼) |
| 篩選條件 | 預設(排除隱藏檔案及資料夾) |
| 快照 | 預設開啟(備份前先對來源拍快照，備份過程中檔案變動不影響這次備份) |
| 規則 → 選項 → 通知觸發條件 | 勾「當工作失敗時」 |

- 建立時勾「立即備份」跑第一次，確認狀態是「成功」。
- 預設篩選下，資源回收筒、縮圖資料夾這類系統資料夾和隱藏檔案(名稱以 `.` 開頭)不會備份。`nas-backup` 裡要放需要備份的隱藏檔時，要先改篩選條件。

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

- 加密密碼是與管理帳號相同的憑證，由管理者在建立工作時自己輸入。
- `nas-backup` 裡的金鑰也會一起備份，所以這組密碼保護的是全部內容。
- 還原一定要這個密碼。NAS 壞掉時它不能跟著不見，要另外存在 NAS 以外的地方(密碼管理器或紙本)，不要和備份 USB 放在一起。
- 備份用的是**建立工作當時**的密碼。之後管理帳號換密碼，HBS3 的加密密碼不會跟著改，已經存在 USB 上的備份還是要用舊密碼開。所以換管理帳號密碼時，舊的那組也要留著，直到不再需要那些舊備份為止。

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
4. 左邊列出備份的版本(日期時間)。點要還原的版本，右邊會列出 `nas-backup`。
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
- 當時 USB 上只有第一個版本，還沒有測過從多個版本中還原較舊的版本。
- 還沒有在 Windows、macOS 上實際還原過，也還沒有直接從 USB 上還原過。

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

- 還原到只有 root 能讀的資料夾，裡面有私鑰等機密，用完要刪。不要還原到 `/share/nas-backup` 底下，否則會被 HBS3 再備份一次。
- tar 沒有保存 ACL,要放回原位時只複製需要的檔案，權限照各服務的說明重設。
- 檢查碼不符或解密失敗時不會印「還原完成」,要先查原因再重試。
- 金鑰檔用完放回離線處，不要留在電腦上。
