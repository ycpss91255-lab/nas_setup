# 場域主機

帶到場域、長時間連不到 NAS 的主機怎麼設定，以及上面的三種帳號怎麼管理。

## 大綱

- [三種帳號](#三種帳號)
- [上線時一起設定](#上線時一起設定)
- [管理帳號](#管理帳號)
- [部署帳號](#部署帳號)
- [改帳號名稱](#改帳號名稱)
- [臨時測試用個人帳號](#臨時測試用個人帳號)
- [帶出去前的檢查](#帶出去前的檢查)

## 三種帳號

| 用途 | 帳號 | 權限 | SSH 登入 |
|---|---|---|---|
| 正式部署 | 本機帳號，場域主機共用同一個(設定檔的 `FIELD_DEPLOY_USER`) | 沒有 sudo、不在 docker 群組，用 rootless docker，開機自動啟動 | 只收 key |
| 臨時測試 | 自己的 LDAP 帳號 | 和這台主機原本的規定相同 | 和原本相同 |
| 管理 | 本機帳號，名稱在上線時指定 | sudo，群組和實驗室管理帳號相同 | 只收這個帳號的專用 key |

兩個本機帳號的 SSH 都不限來源網段。實驗室管理帳號不變，仍只接受實驗室網段。

## 上線時一起設定

主機照原本的類別上線，加上 `--field`:LDAP 可登入的群組不變，離線登入不過期，另外建立管理帳號與部署帳號。

先產生管理帳號的專用 key。私鑰存到 NAS 的管理者備份資料夾，不要放進 repo。

```bash
ssh-keygen -t ed25519 -f field-admin-key -C field-admin
```

新主機:

```bash
bash onboard/new-host.sh --class <類別> --field --field-admin <管理帳號> --field-pubkey field-admin-key.pub --field-deploy-pubkey <部署公鑰檔> <名稱> <MAC>
```

已經上線的主機:

```bash
bash onboard/onboard.sh --config ../conf/onboard.conf --host <SSH別名> --class <類別> --name <名稱> --field --field-admin <管理帳號> --field-pubkey field-admin-key.pub --field-deploy-pubkey <部署公鑰檔>
```

- 之後重跑上線也要帶 `--field`,沒帶會把離線期限改回 30 天。
- `--field-deploy-pubkey` 可以省略。部署帳號這時還不能用 SSH 登入，之後用下面的 `add` 補上公鑰。
- `--class field` 照舊可用，一樣建立兩個帳號。

## 管理帳號

[`field-account.sh`](field-account.sh) 加 `--role admin`。在管理用電腦執行，`--host` 可以給多次，多台同時跑。`--sudo-pw-file` 是登入帳號的 sudo 密碼檔(600),只有一台時可以不給。

建立或更新(可以重複執行，`authorized_keys` 換成指定的公鑰，舊的 key 不留)。密碼用來 sudo 和主控台登入:一台時會在終端機詢問，多台時用 `--password-file`。

- 建帳號時主機還沒裝 docker 的話，管理帳號不會在 docker 群組。裝好 docker 後要加，重跑一次 `add`。
- 帳號不存在、但家目錄已經存在時，`add` 會拒絕，不沿用裡面的檔案。先確認內容並搬走或刪除那個目錄，再重跑。

```bash
bash onboard/field-account.sh add --role admin --user <管理帳號> --pubkey field-admin-key.pub --password-file <密碼檔> --host <主機1> --host <主機2> --sudo-pw-file <sudo密碼檔>
```

檢查。

```bash
bash onboard/field-account.sh check --role admin --user <管理帳號> --host <主機1> --host <主機2> --sudo-pw-file <sudo密碼檔>
```

移除。會終止這個帳號的程式、刪除帳號與家目錄、拿掉 sshd 設定。

```bash
bash onboard/field-account.sh remove --role admin --user <管理帳號> --host <主機1> --host <主機2> --sudo-pw-file <sudo密碼檔>
```

## 部署帳號

同一支腳本加 `--role deploy`。主機要先裝好 rootless docker(上線步驟 `engine`、`rootless`)。

建立或更新。

```bash
bash onboard/field-account.sh add --role deploy --user <部署帳號> --pubkey <部署公鑰檔> --host <主機1> --host <主機2> --sudo-pw-file <sudo密碼檔>
```

要在主控台用密碼登入時，在主機上設定密碼。密碼只在終端機輸入，不寫進參數或檔案。SSH 不接受密碼。

```bash
sudo passwd <部署帳號>
```

檢查(含 rootless docker 有沒有在跑)。

```bash
bash onboard/field-account.sh check --role deploy --user <部署帳號> --host <主機1> --host <主機2> --sudo-pw-file <sudo密碼檔>
```

移除。容器、映像檔和家目錄一起刪掉，要留的資料先搬走。

```bash
bash onboard/field-account.sh remove --role deploy --user <部署帳號> --host <主機1> --host <主機2> --sudo-pw-file <sudo密碼檔>
```

服務用部署帳號登入後以 `docker compose up -d` 啟動，compose 檔設 `restart: unless-stopped`,重開機後不用登入就會自動啟動。

## 改帳號名稱

兩個本機帳號的名稱都可以自訂:小寫英文字母或底線開頭，只用小寫英文、數字、`_`、`-`,最多 32 個字。

另外要符合:

- 兩個帳號不同名，也不能和實驗室管理帳號同名。
- 不能是主機上已經存在的帳號或群組，也不能是 LDAP 帳號。
- 部署帳號不能叫 `admin` 或 `wheel`(同名群組可能有 sudo 權限)。

| 帳號 | 在哪裡指定 |
|---|---|
| 管理 | 上線時的 `--field-admin`,腳本的 `--user` |
| 部署 | 設定檔的 `FIELD_DEPLOY_USER`,腳本的 `--user` |

公鑰檔的檔名不受帳號名稱影響，用參數指定。

已經建好的帳號不能直接改名，要建新的、確認可以用、再移除舊的:

1. 用新名稱執行上面的 `add`,再執行 `check`。部署帳號同時改設定檔的 `FIELD_DEPLOY_USER`。
2. 部署帳號:舊帳號的容器、映像檔和資料不會搬到新帳號。先停掉舊容器，把要留的搬走，再用新帳號啟動。
3. 用舊名稱執行 `remove`。不能用要移除的那個帳號登入執行:用 `--login <帳號>` 指定別的帳號，在實驗室網段用實驗室管理帳號，在網段外用新的管理帳號(這時 `--sudo-pw-file` 給它的密碼)。

`FIELD_DEPLOY_USER` 是所有場域主機共用的，改了之後每台場域主機都要做上面三步。之後重跑上線要帶新的 `--field-admin`,帶舊名稱會把移除的帳號建回來。

## 臨時測試用個人帳號

不用另外設定:本來可以登入這台主機的人，用自己的 LDAP 帳號登入。場域主機離線不過期，但要在**連得到 NAS 時**先在這台登入過一次，斷線後才能登入。

## 帶出去前的檢查

1. 在實驗室網段，要用個人帳號的人各登入一次。
2. 兩個本機帳號跑 `check`。
3. 其他項目見[場域主機:離線不過期](../ldap/README.md#場域主機離線不過期)。
4. 有套用[對外 port 限制](../port-policy/README.md)的主機，另外依它的說明解除。
