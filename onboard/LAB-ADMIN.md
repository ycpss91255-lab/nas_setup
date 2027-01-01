每台機器都有同名的本機管理帳號，LDAP 故障時仍可登入，並用 sudo 維護主機。

## 大綱

- [登入管理帳號](#登入管理帳號)
- [保管與更換 sudo 密碼](#保管與更換-sudo-密碼)
- [新增、輪換與撤銷 SSH key](#新增輪換與撤銷-ssh-key)
- [場域主機](#場域主機)
- [跳板機的公司端 SSH 切換](#跳板機的公司端-ssh-切換)

## 登入管理帳號

管理帳號只接受來自實驗室網段的 SSH key 登入。其他網段的連線一律拒絕，即使有正確的私鑰也一樣(唯一例外是跳板機執行 `allow` 期間，見最後一節)。

- 私鑰放在管理用電腦的 `~/.ssh/key/`，不要上傳到 GitHub。各台授權的公鑰以 `onboard.conf` 的 `ADMIN_PUBKEY` 指向的檔案為正本。
- 有多位管理者時，`ADMIN_PUBKEY` 另存成獨立的多行檔案(例如 `~/.ssh/key/admin-keys.pub`);每把私鑰旁的同名 `.pub` 只放自己那一把，`admin-key.sh` 只讀 `.pub` 第一行。
- 在 `~/.ssh/config` 設定主機別名和 `IdentityFile`。詳見[管理用電腦的準備工作](README.md#事前準備)與[主機別名的寫法](../network/add-host.md)。

從實驗室網段直接連線，將範例中的 `admin-user` 和 `host-a` 換成管理帳號與主機別名。

```bash
ssh admin-user@host-a
```

## 保管與更換 sudo 密碼

密碼用於 sudo 和主控台登入。正式副本存放在 NAS 的管理者專用備份資料夾，只有擁有者可讀。工作站只留執行時需要讀取的密碼檔。

單台用 `admin-password.sh`，多台共用相同舊密碼時用 `lab-admin-passwd.sh`。操作與失敗處理見[管理帳號的維護](README.md#管理帳號的維護)。改完依各台結果更新 NAS 備份及工作站需要的密碼檔。

## 新增、輪換與撤銷 SSH key

逐台操作，確認保留的 key 能另開連線後再登出。

### 新增

將新管理者的公鑰加入 `ADMIN_PUBKEY` 正本(每行一把)。一般主機從管理用電腦重跑 `admin` 步驟，腳本只補上缺少的 key，保留原有的 key。

```bash
bash onboard/onboard.sh --config onboard/onboard.conf --host host-a --class <類別> --name <主機名稱> --from admin --until admin
```

**跳板機:** 不要重跑 `admin` 步驟(會覆寫跳板機的 sshd 設定)。先用管理帳號登入跳板機，備份公鑰清單。

```bash
cp -p ~/.ssh/authorized_keys ~/.ssh/authorized_keys.bak-$(date +%Y%m%d-%H%M%S)
```

在管理用電腦上，把公鑰檔送到跳板機的家目錄。執行前將 `<跳板機別名>` 換成實際別名。

```bash
scp ~/.ssh/key/admin-new.pub admin-user@<跳板機別名>:~/admin-new.pub
```

回到跳板機，若 `~/.ssh/authorized_keys` 最後一行沒有換行，先補上，否則新舊 key 會黏成一行，新 key 無法登入，舊 key 也可能失效。

```bash
[ -z "$(tail -c1 ~/.ssh/authorized_keys)" ] || echo >> ~/.ssh/authorized_keys
```

在跳板機上追加新公鑰，成功後刪除暫存的公鑰檔。

```bash
cat ~/admin-new.pub >> ~/.ssh/authorized_keys
```

```bash
rm ~/admin-new.pub
```

回到管理用電腦，用下面[撤銷](#撤銷)一節保留多把 key 的 `admin-key.sh check` 範例確認，`--host` 換成跳板機別名，每把現有的 key 各給一個 `--expect`。`check` 只用 `--key` 那把登入，其他 key 只比對指紋；要確認新 key 真的能登入，請持有新私鑰的人把 `--key` 換成新 key 再執行一次。

跳板機的管理帳號不要用 `admin-rename.sh` 改名(會覆寫跳板機的 sshd 設定，切換 SIM 閘道後也無法重跑 `split-routing.sh here` 復原)。正式流程在 [issue #440](https://github.com/ycpss91255-lab/nas_setup/issues/440) 處理。

### 輪換

在持有新舊私鑰的管理用電腦上，依[管理帳號的維護](README.md#管理帳號的維護)執行 `admin-key.sh rotate`。腳本確認新 key 能登入才移除指定的舊 key。換完同步更新公鑰正本及指向舊私鑰的 `SSH_IDENTITY`、`IdentityFile`。

### 撤銷

先從公鑰正本移除要撤銷的 key，避免下次上線時加回。用要保留的 key 登入每台目標主機，先備份，再比對公鑰內容，只刪除要撤銷的那一行。

```bash
cp -p ~/.ssh/authorized_keys ~/.ssh/authorized_keys.bak-$(date +%Y%m%d-%H%M%S)
```

```bash
vi ~/.ssh/authorized_keys
```

回到管理用電腦，用保留的私鑰驗證。下例只保留一把，私鑰旁須有同名的 `.pub`。

```bash
bash onboard/admin-key.sh check --host host-a --user admin-user --key ~/.ssh/key/admin --expect ~/.ssh/key/admin.pub
```

若保留多把，每把各用一個 `--expect` 指定單把公鑰檔，腳本會比對完整的指紋清單。下例保留兩把。

```bash
bash onboard/admin-key.sh check --host host-a --user admin-user --key ~/.ssh/key/admin --expect ~/.ssh/key/admin.pub --expect ~/.ssh/key/admin-new.pub
```

## 場域主機

場域類別（`field`）主機預計另設專用的本機管理帳號，SSH 只能用 key 登入（issue #371，尚未實作）。實驗室管理帳號仍只接受實驗室網段的連線。

## 跳板機的公司端 SSH 切換

`jump/corp-ssh.sh` 安裝在 `/usr/local/sbin/lab-corp-ssh`,管理帳號的 `~/bin/lab-corp-ssh` 是指向它的連結。用管理帳號登入跳板機後執行下列指令，執行時會詢問管理帳號的 sudo 密碼。

執行 `allow` 後，公司網卡接受 ping，符合 `--corp-nets` 的公司端來源可登入跳板機。管理帳號不能從公司端登入，只能從實驗室端登入。一般帳號（含 LDAP 使用者）可依跳板機設定使用密碼或 SSH 公鑰。

公司端可用 [`ssh -J` 連進實驗室](../jump/README.md#從公司連進實驗室)。只開放 `direct-tcpip` 到 `*:22`，實驗室來源仍禁止 TCP 轉送。隧道、Agent、StreamLocal 和 X11 轉送維持關閉。公司端不開放 IP 轉送，nft 的 `forward` 規則不變。

```bash
~/bin/lab-corp-ssh allow
```

查看目前狀態。

```bash
~/bin/lab-corp-ssh status
```

用完立即執行 `deny`，還原備份並禁止所有帳號從公司端新登入。既有連線會保留。

```bash
~/bin/lab-corp-ssh deny
```

重開機後會依照上次的 `allow` 或 `deny` 自動還原，還原結果也會寫入 syslog。開啟、關閉和還原都會記錄到本機 syslog(authpriv,已設定轉送的主機會送到 NAS)。輸出預設為英文，加上 `--lang zh` 改為中文。

輸入 `lab-corp-ssh ` 後按 Tab 可補全 `allow`、`deny`、`status`。`~/bin` 是登入時由 `~/.profile` 加入 PATH,建立 `~/bin` 之前就登入的終端機要重新登入才找得到指令與補全。

詳見[公司端 SSH 切換](../jump/README.md#公司端-ssh-切換)。
