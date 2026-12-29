# NAS 備份複製到 USB(加密)

`nas-backup-to-usb.sh` 每天把 NAS 的備份資料夾打包、用 AES-256 加密後，複製到 USB 硬碟，取代 HBS3 的 USB 備份工作。

## 目錄

- [行為](#行為)
- [第一次設定](#第一次設定)
- [部署到 NAS](#部署到-nas)
- [排程](#排程)
- [還原](#還原)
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

腳本由 root 的 cron 執行，所以腳本和所在的資料夾(`/share/nas-backup/scripts/`)都只能讓 root 寫入：擁有者 `root:administrators`,資料夾與腳本 `755`,不要有給其他帳號寫入權限的 ACL。否則能寫入的帳號替換腳本後，下次 cron 就以 root 執行。

NAS 的管理帳號沒有 root 權限，部署用 Container Station 的 docker(`/share/<系統磁碟區>/.qpkg/container-station/bin/docker`)跑一次性容器(容器內是 root),只掛需要的路徑。映像檔用 NAS 上已有的(下例 `python:3.13-alpine`),`--network none` 不需要下載:

```sh
cp nas-backup-to-usb.sh /share/homes/<管理帳號>/nas-backup-to-usb.sh.new
docker run --rm --network none \
  -v /share/<nas-backup 實際路徑>/scripts:/s \
  -v /share/homes/<管理帳號>/nas-backup-to-usb.sh.new:/new.sh:ro \
  python:3.13-alpine sh -euc 'b=/s/nas-backup-to-usb.sh.bak-$(date +%Y%m%d); cp -p /s/nas-backup-to-usb.sh "$b" && chmod 600 "$b" || true
    cp /new.sh /s/.new.tmp && chown 0:0 /s/.new.tmp && chmod 755 /s/.new.tmp && mv -f /s/.new.tmp /s/nas-backup-to-usb.sh
    chown 0:0 /s && chmod 755 /s && ls -ln /s'
rm /share/homes/<管理帳號>/nas-backup-to-usb.sh.new
```

- `/share/nas-backup` 是符號連結，掛載時用 `readlink -f` 取得實際路徑。
- 部署後在 NAS 上用 `getfacl` 確認資料夾和腳本沒有多出來的 `user:`、`group:` 寫入權限。

## 排程

NAS 的 crontab(`/etc/config/crontab`)要 root 權限才能修改(同樣用一次性容器掛 `/etc/config/crontab` 與 `/tmp/cron/crontabs`),權限保持 `644`、擁有者 root:

```sh
30 2 * * * /bin/bash /share/nas-backup/scripts/nas-backup-to-usb.sh --dest <USB 共用資料夾路徑>/nas-backup --syslog-host <NAS 區網 IP> >/dev/null 2>&1
```

改完把 `/etc/config/crontab` 複製到 `/tmp/cron/crontabs/admin`,再 `echo admin >> /tmp/cron/crontabs/cron.update` 讓 crond 重新載入(有 root shell 時用 `crontab /etc/config/crontab`)。

## 還原

```sh
cd <USB>/nas-backup/daily
sha256sum -c nas-backup-YYYYMMDD.tar.gz.enc.sha256
mkdir /tmp/restore
openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -pass file:<金鑰檔> -in nas-backup-YYYYMMDD.tar.gz.enc | tar xzf - -C /tmp/restore
```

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

跑完會刪掉測試用的映像檔。
