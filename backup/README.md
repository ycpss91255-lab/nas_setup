# NAS 備份複製到 USB(加密)

NAS 的備份資料夾 `/share/nas-backup` 每天用 NAS 內建的 Hybrid Backup Sync 3(HBS3)加密備份到 USB 硬碟。備份可以在一般電腦上用 QNAP 官方的 QuDedup Extract Tool 還原，不需要 NAS。

原本的 `nas-backup-to-usb.sh`(自建腳本，由 NAS 的 root 排程執行)已停用。USB 上它留下的舊備份還在，腳本也保留，用來還原那些舊備份，見[舊的加密腳本](#舊的加密腳本已停用)。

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
- [部署到 NAS](#部署到-nas)
  - [準備](#準備)
  - [部署與檢查](#部署與檢查)
- [舊的加密腳本(已停用)](#舊的加密腳本已停用)
  - [行為](#行為)
  - [第一次設定](#第一次設定)
  - [還原](#還原)
  - [測試](#測試)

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
- 舊腳本的 `nas-root-cron.sh status` 會檢查 USB 備份是否太舊;改用 HBS3 後這項檢查不再適用(`USB_DEST` 留空)。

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

## 部署到 NAS

`nas-root-cron.sh` 用來部署、檢查 NAS 的 root 排程腳本，目前用在 `fix-homes.sh`。下面提到 `nas-backup-to-usb.sh`、`USB_DEST` 與 USB 備份檢查的部分只適用於[舊的加密腳本](#舊的加密腳本已停用)(`USB_DEST` 留空就不管)。

- 腳本、所在的資料夾(`/share/nas-backup/scripts/`)和它的上層(`/share/nas-backup` 本身，以及一路到 `/` 的每一層)都只能讓 root 寫入：擁有者 root、其他帳號沒有寫入權限，也沒有給其他帳號寫入的 ACL。上層可寫的話，別人可以把整個 `scripts/` 改名換掉，下次 cron 就以 root 執行。
- `/share/nas-backup` 本身預設**不改**:管理帳號仍可以在第一層寫入(目前的設定)。代價是能寫這一層的帳號可以把 `scripts/` 改名換掉，所以 `status` 會印「注意」提醒，但不算失敗。
- 要收緊時在設定檔加 `TIGHTEN_NAS_BACKUP=yes`:`deploy`、`fix-perms` 會把 `/share/nas-backup` 本身改成 root `755`、最小 ACL(子資料夾不動),`status` 也改成把它當成失敗。之後管理帳號不能直接在第一層建檔案。
- QNAP 的 ZFS 上 `chmod` 不會拿掉 ACL 給的權限，所以腳本直接寫最小 ACL。
- NAS 的管理帳號沒有 root 權限。`nas-root-cron.sh` 用 Container Station 的 docker 跑一次性容器(容器內是 root,`--rm --network none`,只掛需要的路徑),映像檔用 NAS 上已有的 `python:3.13-alpine`(設定檔的 `IMAGE` 可改),不需要下載。
- docker 路徑從 `getcfg container-station Install_Path` 找，找不到時用 `--docker` 或設定檔的 `DOCKER` 指定。

### 準備

1. 把 repo 複製到 NAS 管理帳號的家目錄(例如在自己的電腦 `scp -r nas_setup <管理帳號>@<NAS>:`),再 ssh 到 NAS。
2. 建設定檔(不進 git):

   ```sh
   cd nas_setup/backup
   cp nas-root-cron.env.example nas-root-cron.env
   chmod 600 nas-root-cron.env
   vi nas-root-cron.env
   ```

   | 設定 | 說明 |
   |---|---|
   | `SYSLOG_HOST` | NAS 的區網 IP(QNAP 會丟掉本機 `logger` 的紀錄，要用 TCP 送到區網 IP) |
   | `FIX_HOMES_GID` | 網域使用者主要群組的 gid(沒填就不管 fix-homes) |
   | `FIX_HOMES_SKIP` | 要跳過的本機帳號，空白分隔 |
   | `USB_DEST` | 目前改用 HBS3,**留空**。只有舊腳本用:USB 上的備份資料夾，例如 `/share/external/<USB 名稱>/nas-backup`(沒填就不管 USB 備份) |
   | 其他 | `USB_KEY`、`FIX_HOMES_SCHEDULE`(預設每 15 分鐘)、`USB_SCHEDULE`(預設 02:30)、`USB_MAX_AGE_DAYS`(預設 2)、`TIGHTEN_NAS_BACKUP`(預設 `no`,見上面)、`ACCEPT_WRITABLE`(預設 `/tmp`,其他帳號可寫但已評估接受的上層資料夾，空白分隔，`status` 只印「注意」)、`NAS_BACKUP`、`CRONTAB`、`SPOOL`,預設值見 `bash nas-root-cron.sh --help` 與腳本開頭 |

   - 設定檔會被當成 shell 檔載入，所以只能讓管理帳號自己讀寫(`600`),不要放別人能改的地方。
   - 載入後會檢查：會寫進 root crontab 的值只能有英數字與 `. _ / : -`;路徑要是絕對路徑、不能結尾 `/` 或有 `//`;`USB_MAX_AGE_DAYS` 要是數字;排程每欄要是合法的 cron 寫法(數值範圍不檢查)。不合格就結束碼 2,什麼都不改。

### 部署與檢查

```sh
bash nas-root-cron.sh status
bash nas-root-cron.sh deploy all
bash nas-root-cron.sh status
```

- `deploy`:先收緊權限，再把 repo 裡的腳本複製到 `scripts/`(root、`755`、最小 ACL),排程設成剛好一行(已有就原地取代，其他行原樣保留),同步到 crond 用的 spool 並通知重新載入。內容沒變就不改，可以重跑。也可以只部署一項:`deploy fix-homes`、`deploy usb-backup`。
- 認得的排程行：沒有被註解、而且含 `<NAS_BACKUP>/scripts/<腳本> `(設定的路徑或實際路徑)。註解掉的行和名稱相似的腳本(例如 `fix-homes.sh.old`)不動。
- `USB_KEY`、`NAS_BACKUP` 不是預設值時，排程會帶 `--key`、`--src`。
- 修改前的 crontab 與被取代的舊腳本存在 `/share/nas-backup/root-cron-backup/`(700 root)。
- `status`(唯讀，有問題結束碼 1,印 `NG`):
  - `/share/nas-backup` 本身與 `root-cron-backup/` 從它繼承的 ACL(預設只提醒，見上面)、它的上層(設定的路徑和實際路徑兩條都看，路徑上的符號連結要是 root 的)、spool 與 crontab 的上層都只有 root 可寫(sticky 的資料夾例如 `/share` 算可以)
  - crontab 是 `644` root,spool 是 `600` root,兩者內容相同。QNAP 開機時 `/tmp` 是新的 tmpfs,spool(`/tmp/cron/crontabs/admin`)會被建成連到 `/etc/config/crontab` 的符號連結，這種情況也算正常;`deploy` 只改 crontab,不寫 spool,照樣通知 crond 重新載入
  - 每支腳本的排程剛好一行，而且和設定檔算出來的一樣
  - 腳本和 repo 相同，只有 root 可寫(看擁有者、權限和 ACL)
  - crond 在跑
  - USB 最新的每日備份不超過 `USB_MAX_AGE_DAYS` 天、`600` root、sha256 相符(`.sha256` 只能有一行，而且檔名就是這份備份)
  - 設定檔不存在時直接失敗;設定檔沒填任何項目時也算失敗
- QNAP 安裝或移除套件時會改寫 crontab,之後跑一次 `status`。權限被改掉時跑 `fix-perms`,排程不見時重跑 `deploy all`。
- `fix-perms` 遇到 `scripts/` 裡的符號連結、子資料夾，或 `root-cron-backup` 是符號連結時不會處理，結束碼 1,要確認後手動處理。
- 上層是系統資料夾而 `status` 報 NG 時，這支腳本不會改它，要另外評估;評估後接受的加進 `ACCEPT_WRITABLE`。QNAP 的 `/tmp` 是 777,但一般帳號不能登入 NAS 的 shell,所以預設接受。
- 改 repo 裡的腳本後，重新複製 repo 到 NAS 再 `deploy`,`status` 才會通過。

## 舊的加密腳本(已停用)

`nas-backup-to-usb.sh` 原本每天把 NAS 的備份資料夾打包、用 AES-256 加密後，複製到 USB 的 `nas-backup/`。改用 HBS3 後:

- NAS 上它的 root 排程已經註解掉(行首加 `#HBS3 `),腳本和 USB 上的舊備份都保留。
- `nas-root-cron.env` 的 `USB_DEST` 要留空。留著的話，`deploy all` 會把舊排程加回來。
- 要還原舊備份時，另外複製一份設定檔(同樣 `600`,放在只有自己能改的地方)、只在那份填 `USB_DEST`,用 `--config` 指定它跑 `usb-verify`、`usb-restore`,用完刪掉。**不要用這份設定檔跑 `deploy`**;用它跑 `status` 會因為排程已註解、舊備份太舊而顯示 NG,這是正常的。
- `fix-homes.sh` 照樣由 `nas-root-cron.sh` 部署與檢查，見[部署到 NAS](#部署到-nas)。

### 行為

- 來源預設是 `/share/nas-backup`。`@Recycle`、縮圖資料夾和加密金鑰本身不打包(金鑰放進加密檔裡也解不開，沒有用處)。HBS3 沒有排除這把金鑰，它會跟著 `nas-backup` 一起進 HBS3 備份。
- 備份檔輸出到 `<USB>/nas-backup/daily/nas-backup-YYYYMMDD.tar.gz.enc`,同一個資料夾裡另有一個 `.sha256` 檢查檔。
- 週日那份會另外複製到 `weekly/`。
- 備份檔和 `.sha256` 一律是 `600`(腳本自己設 umask 077,不受 cron 環境影響)。
- 預設保留 7 份每日、4 份每週備份，可以用 `--keep-daily`、`--keep-weekly` 調整。
- 先寫成暫存檔，完成後才改名。中途失敗不會留下不完整的備份檔。
- 以下情況直接失敗(exit 1),不建立任何檔案:
  - USB 目錄不存在(沒有掛載)
  - 金鑰檔不存在
  - 金鑰檔權限不是 600
- 執行結果寫到 syslog,tag 是 `nas-backup-usb`;失敗記成 `user.err`(會觸發 syslog 的寄信通知)。
- QNAP 的 syslog 伺服器會丟掉來自 `127.0.0.1` 的紀錄(本機 `logger` 也算),所以在 NAS 上要用 `--syslog-host <NAS 區網 IP>`,直接用 TCP 送(預設埠 514,`--syslog-port` 可改)。沒給 `--syslog-host` 時用 `logger`。syslog 送不出去只在 stderr 警告，備份照常進行。

### 第一次設定

```sh
bash nas-backup-to-usb.sh --init-key /share/nas-backup/keys/usb-backup.key
```

- 金鑰已經存在時不會覆蓋。
- 金鑰存在 NAS 上，而且不會被打包進 USB 備份。如果 NAS 整台壞掉,USB 上的備份要有這把金鑰才能解開，所以要另外把金鑰抄一份存在離線的地方，例如密碼管理器。
- 離線那份要和備份 USB 分開放。金鑰和加密備份放在同一支 USB 上，撿到 USB 的人就能解開，等於沒加密。

### 還原

USB 上的備份檔是 `600` root,一般帳號讀不到。

#### NAS 還在

```sh
cp nas-root-cron.env nas-root-cron.restore.env
chmod 600 nas-root-cron.restore.env
vi nas-root-cron.restore.env
bash nas-root-cron.sh --config nas-root-cron.restore.env usb-verify
bash nas-root-cron.sh --config nas-root-cron.restore.env usb-verify --date YYYYMMDD
bash nas-root-cron.sh --config nas-root-cron.restore.env usb-restore --date YYYYMMDD --to /share/homes/<管理帳號>/restore-YYYYMMDD
bash nas-root-cron.sh usb-restore-clean --to /share/homes/<管理帳號>/restore-YYYYMMDD
```

- `nas-root-cron.restore.env` 只在這份填 `USB_DEST`(舊備份的 USB 資料夾),用完刪掉。
- `usb-verify`:用 root 容器檢查 sha256,讀出密文交給 NAS 本機的 `openssl` 解密(金鑰 `USB_KEY` 要是管理帳號讀得到的),列出筆數。不寫任何檔案。沒給日期用最新一份。
- `usb-restore`:先檢查 sha256,解密後在 root 容器裡解開到 `--to/data`(`--to` 新建、`700`,最小 ACL)。用 `--numeric-owner` 保留原本的數字擁有者。`--to` 不能已經存在、不能是符號連結、不能結尾 `/`,要放在使用者資料夾底下(不能直接在 `/`、`/share`、`/share/homes` 這類系統資料夾的第一層),也不能是 `/share/nas-backup`、它底下或它的上層(否則當晚會被打包進備份)。還原資料夾會改成 root 擁有。
- 還原出來的東西含私鑰等機密，看完要用 `usb-restore-clean` 刪掉(檔案屬於 root,管理帳號自己刪不掉)。`usb-restore-clean` 只刪 `usb-restore` 建的資料夾(裡面有標記檔 `.nas-root-cron-restore`),標記檔與資料夾都要是 root 的，其他資料夾一律拒絕。
- 要放回原位時，用一次性容器把需要的檔案複製回去，不要整包覆蓋。tar 沒有保存 ACL,放回後重跑 `deploy all` 或 `fix-perms`,其他資料夾的權限照原本的說明重設。

#### NAS 壞掉

在任何一台 Linux 上，用離線保存的金鑰與 root 權限:

```sh
cd <USB 掛載點>/nas-backup/daily
sha256sum -c nas-backup-YYYYMMDD.tar.gz.enc.sha256
sudo install -d -m 700 /root/restore-YYYYMMDD
openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass file:<金鑰檔> -in nas-backup-YYYYMMDD.tar.gz.enc | sudo tar xzf - --numeric-owner -C /root/restore-YYYYMMDD
```

- `sha256sum` 和 `openssl` 也要 root 才讀得到檔案時，前面加 `sudo`。
- 金鑰檔用完刪掉或放回離線處，還原出來的資料夾用完也要刪。

### 測試

```sh
bash backup/test/run.sh
```

需要 docker。測試在沒有網路的容器裡跑，會建立暫時的來源、USB 目錄和金鑰，檢查以下項目:
- 加密
- 還原
- 保留份數
- 失敗的情況
- `--init-key`
- syslog 用 TCP 送出、連不上時照常備份
- `nas-root-cron.sh`:部署、重跑不變、拒絕不安全的值、`status` 找出各種問題、`usb-verify`、`usb-restore`(用假的 docker 在容器裡模擬)

跑完會刪掉測試用的映像檔。
