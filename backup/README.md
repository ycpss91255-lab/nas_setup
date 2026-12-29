# NAS 備份複製到 USB(加密)

`nas-backup-to-usb.sh` 每天把 NAS 的備份資料夾打包、用 AES-256 加密後，複製到 USB 硬碟，取代 HBS3 的 USB 備份工作。

## 目錄

- [行為](#行為)
- [第一次設定](#第一次設定)
- [排程](#排程)
- [還原](#還原)
- [測試](#測試)

## 行為

- 來源預設是 `/share/nas-backup`。`@Recycle`、縮圖資料夾和加密金鑰本身不打包(金鑰放進加密檔裡也解不開，沒有用處)。
- 備份檔輸出到 `<USB>/nas-backup/daily/nas-backup-YYYYMMDD.tar.gz.enc`,同一個資料夾裡另有一個 `.sha256` 檢查檔。
- 週日那份會另外複製到 `weekly/`。
- 預設保留 7 份每日、4 份每週備份，可以用 `--keep-daily`、`--keep-weekly` 調整。
- 先寫成暫存檔，完成後才改名。中途失敗不會留下不完整的備份檔。
- 以下情況直接失敗(exit 1),不建立任何檔案:
  - USB 目錄不存在(沒有掛載)
  - 金鑰檔不存在
  - 金鑰檔權限不是 600
- 執行結果寫到 syslog,tag 是 `nas-backup-usb`。

## 第一次設定

```sh
sh nas-backup-to-usb.sh --init-key /share/nas-backup/keys/usb-backup.key
```

- 金鑰已經存在時不會覆蓋。
- 金鑰存在 NAS 上，而且不會被打包進 USB 備份。如果 NAS 整台壞掉,USB 上的備份要有這把金鑰才能解開，所以要另外把金鑰抄一份存在離線的地方，例如密碼管理器。
- 離線那份要和備份 USB 分開放。金鑰和加密備份放在同一支 USB 上，撿到 USB 的人就能解開，等於沒加密。
- 目前備份 USB 上暫時放了一份金鑰，等管理者移到離線的地方後刪除。

## 排程

NAS 的 crontab(`/etc/config/crontab`)要 root 權限才能修改:

```sh
echo '30 2 * * * /bin/sh /share/nas-backup/scripts/nas-backup-to-usb.sh --dest <USB 共用資料夾路徑>/nas-backup' >> /etc/config/crontab
crontab /etc/config/crontab
```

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

跑完會刪掉測試用的映像檔。
