# NAS 備份複製到 USB(加密)

`nas-backup-to-usb.sh` 每天把 NAS 的備份資料夾打包、用 AES-256 加密後，複製到 USB 硬碟，取代 HBS3 的 USB 備份工作。不用 NAS 內建的 Hybrid Backup Sync 3,是因為它要先同意其隱私條款，實驗室不接受。

## 目錄

- [行為](#行為)
- [第一次設定](#第一次設定)
- [部署到 NAS](#部署到-nas)
  - [準備](#準備)
  - [部署與檢查](#部署與檢查)
- [還原](#還原)
  - [NAS 還在](#nas-還在)
  - [NAS 壞掉](#nas-壞掉)
- [測試](#測試)

## 行為

- 來源預設是 `/share/nas-backup`。`@Recycle`、縮圖資料夾和加密金鑰本身不打包(金鑰放進加密檔裡也解不開，沒有用處)。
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

## 第一次設定

```sh
bash nas-backup-to-usb.sh --init-key /share/nas-backup/keys/usb-backup.key
```

- 金鑰已經存在時不會覆蓋。
- 金鑰存在 NAS 上，而且不會被打包進 USB 備份。如果 NAS 整台壞掉,USB 上的備份要有這把金鑰才能解開，所以要另外把金鑰抄一份存在離線的地方，例如密碼管理器。
- 離線那份要和備份 USB 分開放。金鑰和加密備份放在同一支 USB 上，撿到 USB 的人就能解開，等於沒加密。
- 目前備份 USB 上暫時放了一份金鑰，等管理者移到離線的地方後刪除。

## 部署到 NAS

`nas-backup-to-usb.sh` 由 NAS 的 root cron 執行，用 `nas-root-cron.sh` 部署、檢查。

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
   | `USB_DEST` | USB 上的備份資料夾，例如 `/share/external/<USB 名稱>/nas-backup`(必填:沒填時 `deploy all` 結束碼 2,`status` 失敗) |
   | 其他 | `USB_KEY`、`USB_SCHEDULE`(預設 02:30)、`USB_MAX_AGE_DAYS`(預設 2)、`TIGHTEN_NAS_BACKUP`(預設 `no`,見上面)、`ACCEPT_WRITABLE`(預設 `/tmp`,其他帳號可寫但已評估接受的上層資料夾，空白分隔，`status` 只印「注意」)、`NAS_BACKUP`、`CRONTAB`、`SPOOL`,預設值見 `bash nas-root-cron.sh --help` 與腳本開頭 |

   - 設定檔會被當成 shell 檔載入，所以只能讓管理帳號自己讀寫(`600`),不要放別人能改的地方。
   - 載入後會檢查：會寫進 root crontab 的值只能有英數字與 `. _ / : -`;路徑要是絕對路徑、不能結尾 `/` 或有 `//`;`USB_MAX_AGE_DAYS` 要是數字;排程每欄要是合法的 cron 寫法(數值範圍不檢查)。不合格就結束碼 2,什麼都不改。

### 部署與檢查

舊版部署過 `scripts/fix-homes.sh` 的 NAS,`deploy` 和 `status` 都不會處理那一行排程(實驗室的 NAS 已在 2026-12-29 清掉，見 #239)。其他 NAS 要用一次性 root 容器清:先備份 crontab,刪掉那一行，把 spool 寫成和 crontab 相同，通知 crond 重新載入，再把腳本移到 `root-cron-backup/`:

```sh
D=$(getcfg container-station Install_Path -f /etc/config/qpkg.conf)/bin/docker
"$D" run --rm --network none -v "$(readlink -f /etc/config/crontab)":/c -v "$(readlink -f /tmp/cron/crontabs)":/s -v "$(readlink -f /share/nas-backup)":/nb python:3.13-alpine sh -euc '
t=$(date +%Y%m%d-%H%M%S)
cp -p /c /nb/root-cron-backup/crontab.rmfixhomes-$t
chmod 600 /nb/root-cron-backup/crontab.rmfixhomes-$t
awk "substr(\$0,1,1) != \"#\" && index(\$0, \" /share/nas-backup/scripts/fix-homes.sh \") { next } { print }" /c > /tmp/n
[ "$(wc -l < /tmp/n)" -eq "$(( $(wc -l < /c) - 1 ))" ] || { echo "要刪的排程不是剛好一行,沒有改"; exit 1; }
cat /tmp/n > /c
[ -L /s/admin ] || { cat /c > /s/admin; chmod 600 /s/admin; }
echo admin >> /s/cron.update
mv /nb/scripts/fix-homes.sh /nb/root-cron-backup/fix-homes.sh.removed-$t'
bash nas-root-cron.sh status
```

- 只刪沒有被註解、而且含 ` /share/nas-backup/scripts/fix-homes.sh `(前後有空白,固定字串比對)的那一行;符合的不是剛好一行時什麼都不改。
- `cat` 寫回不改 crontab 的權限。spool 是連到 crontab 的符號連結(開機後的樣子)時不寫 spool,只通知 crond 重新載入。

```sh
bash nas-root-cron.sh status
bash nas-root-cron.sh deploy all
bash nas-root-cron.sh status
```

- `deploy`:先收緊權限，再把 repo 裡的腳本複製到 `scripts/`(root、`755`、最小 ACL),排程設成剛好一行(已有就原地取代，其他行原樣保留),同步到 crond 用的 spool 並通知重新載入。內容沒變就不改，可以重跑。也可以用 `deploy usb-backup`。
- 認得的排程行：沒有被註解、而且含 `<NAS_BACKUP>/scripts/<腳本> `(設定的路徑或實際路徑)。註解掉的行和名稱相似的腳本(例如 `nas-backup-to-usb.sh.old`)不動。
- `USB_KEY`、`NAS_BACKUP` 不是預設值時，排程會帶 `--key`、`--src`。
- 修改前的 crontab 與被取代的舊腳本存在 `/share/nas-backup/root-cron-backup/`(700 root)。
- `status`(唯讀，有問題結束碼 1,印 `NG`):
  - `/share/nas-backup` 本身與 `root-cron-backup/` 從它繼承的 ACL(預設只提醒，見上面)、它的上層(設定的路徑和實際路徑兩條都看，路徑上的符號連結要是 root 的)、spool 與 crontab 的上層都只有 root 可寫(sticky 的資料夾例如 `/share` 算可以)
  - crontab 是 `644` root,spool 是 `600` root,兩者內容相同。QNAP 開機時 `/tmp` 是新的 tmpfs,spool(`/tmp/cron/crontabs/admin`)會被建成連到 `/etc/config/crontab` 的符號連結，這種情況也算正常;`deploy` 只改 crontab,不寫 spool,照樣通知 crond 重新載入
  - USB 備份排程剛好一行，而且和設定檔算出來的一樣
  - 腳本和 repo 相同，只有 root 可寫(看擁有者、權限和 ACL)
  - crond 在跑
  - USB 最新的每日備份不超過 `USB_MAX_AGE_DAYS` 天、`600` root、sha256 相符(`.sha256` 只能有一行，而且檔名就是這份備份)
  - 設定檔不存在時直接失敗;設定檔沒填任何項目時也算失敗
- QNAP 安裝或移除套件時會改寫 crontab,之後跑一次 `status`。權限被改掉時跑 `fix-perms`,排程不見時重跑 `deploy all`。
- `fix-perms` 遇到 `scripts/` 裡的符號連結、子資料夾，或 `root-cron-backup` 是符號連結時不會處理，結束碼 1,要確認後手動處理。
- 上層是系統資料夾而 `status` 報 NG 時，這支腳本不會改它，要另外評估;評估後接受的加進 `ACCEPT_WRITABLE`。QNAP 的 `/tmp` 是 777,但一般帳號不能登入 NAS 的 shell,所以預設接受。
- 改 repo 裡的腳本後，重新複製 repo 到 NAS 再 `deploy`,`status` 才會通過。

## 還原

USB 上的備份檔是 `600` root,一般帳號讀不到。

### NAS 還在

```sh
bash nas-root-cron.sh usb-verify
bash nas-root-cron.sh usb-verify --date YYYYMMDD
bash nas-root-cron.sh usb-restore --date YYYYMMDD --to /share/homes/<管理帳號>/restore-YYYYMMDD
bash nas-root-cron.sh usb-restore-clean --to /share/homes/<管理帳號>/restore-YYYYMMDD
```

- `usb-verify`:用 root 容器檢查 sha256,讀出密文交給 NAS 本機的 `openssl` 解密(金鑰 `USB_KEY` 要是管理帳號讀得到的),列出筆數。不寫任何檔案。沒給日期用最新一份。
- `usb-restore`:先檢查 sha256,解密後在 root 容器裡解開到 `--to/data`(`--to` 新建、`700`,最小 ACL)。用 `--numeric-owner` 保留原本的數字擁有者。`--to` 不能已經存在、不能是符號連結、不能結尾 `/`,要放在使用者資料夾底下(不能直接在 `/`、`/share`、`/share/homes` 這類系統資料夾的第一層),也不能是 `/share/nas-backup`、它底下或它的上層(否則當晚會被打包進備份)。還原資料夾會改成 root 擁有。
- 還原出來的東西含私鑰等機密，看完要用 `usb-restore-clean` 刪掉(檔案屬於 root,管理帳號自己刪不掉)。`usb-restore-clean` 只刪 `usb-restore` 建的資料夾(裡面有標記檔 `.nas-root-cron-restore`),標記檔與資料夾都要是 root 的，其他資料夾一律拒絕。
- 要放回原位時，用一次性容器把需要的檔案複製回去，不要整包覆蓋。tar 沒有保存 ACL,放回後重跑 `deploy all` 或 `fix-perms`,其他資料夾的權限照原本的說明重設。

### NAS 壞掉

在任何一台 Linux 上，用離線保存的金鑰與 root 權限:

```sh
cd <USB 掛載點>/nas-backup/daily
sha256sum -c nas-backup-YYYYMMDD.tar.gz.enc.sha256
sudo install -d -m 700 /root/restore-YYYYMMDD
openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass file:<金鑰檔> -in nas-backup-YYYYMMDD.tar.gz.enc | sudo tar xzf - --numeric-owner -C /root/restore-YYYYMMDD
```

- `sha256sum` 和 `openssl` 也要 root 才讀得到檔案時，前面加 `sudo`。
- 金鑰檔用完刪掉或放回離線處，還原出來的資料夾用完也要刪。

## 測試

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
