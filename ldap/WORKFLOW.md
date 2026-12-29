# 節點 LDAP 與 NAS 資料夾:操作流程

## 大綱

1. [init:建立環境、新增節點](#1-init建立環境新增節點)
   - [1-A. NAS 第一次設定](#1-a-nas-第一次設定整套只做一次全部在-nas-網頁)
   - [1-B. 新增節點](#1-b-新增節點每台做一次)
   - [1-C. 已經在用的節點：本機帳號換成 LDAP 帳號](#1-c-已經在用的節點本機帳號換成-ldap-帳號)
2. [add_user:新增使用者](#2-add_user新增使用者)
3. [del_user:刪除使用者](#3-del_user刪除使用者)
4. [remove:移除節點(或重裝)](#4-remove移除節點或重裝)
5. [補充：單獨調整本機帳號 uid](#補充單獨調整本機帳號-uid)
6. [附錄](#附錄)
   - [架構](#架構)
   - [改名](#改名)
   - [備份](#備份)
   - [NAS 重開機或斷線](#nas-重開機或斷線)
   - [LDAP 停了怎麼檢查與恢復](#ldap-停了怎麼檢查與恢復)
   - [疑難排解](#疑難排解在節點上執行)

每支腳本的細節看 `README.md`,或用 `--help`。

- 腳本都在**你自己的電腦**上執行，透過 SSH 設定目標機器。
- 登入用的密碼在執行時輸入，不會存下來;`install-all.sh` 不用終端機時可加 `--password-stdin -y` 從標準輸入給。例外是查詢帳號 `ldap-reader`:它的密碼會存在每台節點的 `/etc/sssd/sssd.conf`。
- 常用的值(NAS IP、網域、機器等)可以填在每支腳本最上面的「預設值」區塊。優先順序：命令列參數 → 預設值 → 都沒有才問。

---

## 1. init:建立環境、新增節點

### 1-A. NAS 第一次設定(整套只做一次;除了查詢帳號，都在 NAS 網頁)

1. **LDAP 伺服器**:控制台 → 應用服務 → LDAP 伺服器
   - 勾「啟動」,填「完整網域名稱」(例如 `example.com`)和 admin 密碼，然後套用。
   - 網域名稱會寫進所有帳號，之後要改只能重建。
   - **不要按「初始化 LDAP 資料庫」**,會刪掉所有帳號。
2. **群組**:LDAP 伺服器 → 群組，建立:
   - `lab-admins`:可登入節點，可 sudo
   - `lab-users`:可登入節點，不能 sudo
3. **查詢帳號**:在自己的電腦上用 [`ldap-user.sh`](README.md#ldap-user) 建立 `ldap-reader`(會問 LDAP 管理員密碼和它的新密碼):

   ```sh
   bash ldap/ldap-user.sh --nas <NAS_IP> --domain <LDAP_DOMAIN> add --user ldap-reader
   ```

   - **不要用 NAS 網頁「LDAP 伺服器 → 使用者 → 建立使用者」**:實測會讓 NAS 的 LDAP 伺服器被停用。
   - 腳本只把它放進所有帳號的主要群組，不加其他群組、不建家目錄(它的密碼會存在每台節點上)。
4. **讓 LDAP 帳號能用 NAS 網頁**:控制台 → 權限 → 網域安全認證 → LDAP 驗證 → 本機 NAS 上的 LDAP 伺服器。
   - LDAP 驗證選項選「僅限本機使用者」(SMB 只給本機帳號)。
5. **使用者家目錄**:控制台 → 權限 → 使用者 → 進階設定 → 使用者家目錄，啟用。
6. **NFS**:控制台 → 網路與檔案服務 → NFS 服務，啟用 v4、v4.1。
7. **`homes`**:控制台 → 權限 → 共用資料夾 → `homes`
   - 屬性:勾「目前僅允許管理者群組存取資源回收筒」。需要重啟檔案服務。
   - NAS 管理員自己的家目錄：拿掉群組 `everyone` 那一條。
8. **`lab-share`、`public-share`**:建立這兩個共用資料夾，放在 HDD 鏡像的儲存池，開快照;`lab-share` 只給伺服器層、隱藏,`public-share` 給所有 LDAP 使用者(見 [README 三層資料夾](README.md#三層資料夾))。
   - 通訊協定權限:administrators 讀寫、Domain Users 讀寫、guest 禁止。
   - 獨立權限 → Windows 特殊權限：刪掉預設的 Everyone。它在畫面上方清單看不到，但權限是完整讀寫。
9. **隱藏快照資料夾**:儲存與快照總管 → 快照 → 全域設定，關閉「各共用資料夾中的快照資料夾」。
10. **備份**(排程見[附錄](#備份)):
    - LDAP 伺服器 → 備份/還原
    - 系統 → 備份/還原
    - HBS 3 → USB 加密備份工作與失敗通知(見 [backup/README](../backup/README.md#hbs3-備份工作))

### 1-B. 新增節點(每台做一次)

1. **NAS 網頁**:`homes`、`lab-share`、`public-share` 各自的「編輯權限 → NFS 主機存取」加上新節點的 IP。
   - 設定:`sys`、讀寫、secure、Squash 僅根使用者。
   - 一台一台列節點的 IP。不要改成開放整個網段:同網段的其他裝置，以及經 NAT 進來、來源變成路由器 IP 的裝置(例如 Wi-Fi)會一起放行，而 NFS(`sec=sys`)只看節點送來的 uid/gid,不驗證身分。
2. **節點本身**:Ubuntu / Debian,能用密碼 SSH 登入，有一個能 sudo 的本機管理員。
3. **你的電腦**:
   ```sh
   bash install-all.sh --nas <NAS_IP> --domain <LDAP_DOMAIN> \
        --host <LOCAL_ADMIN>@<HOST_IP> --ldap-admin <LDAP_USER> \
        --allow-groups lab-admins,lab-users --sudo-groups lab-admins -y
   ```
   - 開頭一次問完密碼，依序是 `ldap-reader`、每台的本機管理員、`--ldap-admin` 的帳號。之後全部自動。
   - `--ldap-admin`:在節點上能 sudo 的 LDAP 帳號，不一定要是 NAS 管理員。
   - 不加 `-y` 的話，每一步會先顯示摘要再問。
   - 多台機器:`--host a@IP1,a@IP2`。
   - 中途失敗，修好後加 `--from 2` ~ `--from 6` 接著跑。
   - 第 5 步需要機器已經有 docker(見 [monitor/README.md](../monitor/README.md));不需要就加 `--no-monitor`。
   - 第 6 步需要機器已經有 docker,讓所有 LDAP 帳號直接用 docker(等同 root 權限，見 [README.md](README.md#install-docker-access));不需要就加 `--no-docker-access`。
   - 第 4 步需要 NAS 的 Syslog 伺服器已啟用(見 [syslog/README.md](../syslog/README.md));不需要就加 `--no-syslog`。

`install-all.sh` 依序做六步:

| 步驟 | 腳本 | 登入帳號 | 做什麼 |
|---|---|---|---|
| 1 | `install-sssd-ldap.sh` | 本機管理員 | LDAP 登入、可登入群組、sudo 群組 |
| 2 | `fix-local-uid.sh` | 能 sudo 的 LDAP 帳號 | 本機帳號改號，之後新增的本機帳號從 5000 起(見[補充](#補充單獨調整本機帳號-uid)) |
| 3 | `install-nas-folders.sh` | 同上 | `~/nas-home`、`~/nas-lab-share`、`~/nas-public-share` |
| 4 | `../syslog/install-syslog.sh` | 同上 | 重要紀錄送到 NAS、時區 Asia/Taipei |
| 5 | `../monitor/client/install-node-exporter.sh` | 同上 | 資源監控的 docker 容器 `nas-node-exporter` |
| 6 | `install-docker-access.sh` | 同上 | 所有 LDAP 帳號(`Domain Users`)直接用 docker |

`install-all.sh` 不改家目錄權限。做完後在節點上執行 `sudo bash install-home-perms.sh install --admin-group <sudo 群組>`(見 [README.md](README.md#install-home-perms);`onboard.sh` 的 `homes` 步驟會自動做)。

### 1-C. 已經在用的節點：本機帳號換成 LDAP 帳號

節點在裝 LDAP 之前已經有人用本機帳號在用，就先把本機帳號處理掉，再照 [1-B](#1-b-新增節點每台做一次) 安裝。原因:

- `install-sssd-ldap.sh` 遇到和 LDAP 帳號同名的本機帳號會中止。
- `install-nas-folders.sh` 遇到 uid 1000–4999 的本機帳號會中止。
- `fix-local-uid.sh` 會把**所有** uid 1000–4999 的本機帳號改號，並結束它們的程式。還要保留原樣的帳號，在處理完之前不要跑它(也不要跑 `install-all.sh`)。

以下都在節點上用本機管理員(uid 5000 以上、不是要處理的帳號)執行。

**1. 每個本機帳號決定怎麼處理**

| 情況 | 處理 |
|---|---|
| 同一個人，名稱和 LDAP 帳號相同 | 併入 LDAP:家目錄原地保留，見 [README.md](README.md#併入-ldap--merge-to-ldap) 的 `--merge-to-ldap` |
| 同一個人，名稱不同 | 資料搬到 LDAP 帳號的家目錄 `~/from-<舊帳號>/`,再刪本機帳號(下面第 3、4 步) |
| 沒人用(測試帳號等) | 先列出家目錄內容確認，再刪 |

uid 1000 以下的系統帳號(例如服務用的帳號)不在範圍內，不要刪。

**2. 動手前檢查(每個帳號)**

```sh
ps -u <舊帳號> -o pid,etime,cmd             # 有程式在跑就先問本人
ls /var/lib/systemd/linger                  # 開了 linger 的帳號，登出後程式也會繼續跑
sudo ls /var/spool/cron/crontabs            # 排程;內容可能寫死 /home/<舊帳號>/ 的路徑
sudo ls /home/<舊帳號>/.config/systemd/user  # 使用者自己的 systemd 服務
sudo docker ps -a                           # 容器;掛載家目錄的容器搬完會找不到路徑
sudo find / -xdev \( -path /var/lib/docker -o -path /var/lib/containerd -o -path /proc \) -prune \
     -o \( -uid <舊 uid> -o -gid <舊 gid> \) -print | grep -v '^/home/<舊帳號>'   # 家目錄以外的檔案
df -h /home
```

- 有在跑的程式、linger、排程、自己的 systemd 服務：先和本人確認。搬走後這些都會壞掉，不會有錯誤訊息。
- 家目錄以外的檔案：看是什麼再決定。解壓縮的工具(例如 `/opt` 底下)改成 `root:root`,資料改成 LDAP 帳號。
- 家目錄和 LDAP 帳號的家目錄在同一個磁碟時用 `mv`,不佔空間也不用等;不同磁碟才複製，先確認空間夠。

**3. 搬資料(名稱不同的帳號)**

LDAP 帳號的 uid、gid 和家目錄路徑:

```sh
getent passwd <LDAP 帳號>   # 這台還沒裝 LDAP 的話，到已經裝好的節點查
```

```sh
sudo find /home/<舊帳號> | wc -l; sudo du -sb /home/<舊帳號>    # 搬之前，記下兩個數字

# LDAP 帳號在這台還沒有家目錄就先建
sudo install -d -o <LDAP uid> -g <LDAP gid> -m 0700 /home/<LDAP 帳號>
sudo cp -a /etc/skel/. /home/<LDAP 帳號>/
sudo chown -R <LDAP uid>:<LDAP gid> /home/<LDAP 帳號>
sudo chmod 0700 /home/<LDAP 帳號>          # cp -a 會把權限改成和 /etc/skel 一樣
sudo /usr/local/sbin/nas-home-perms --all   # 已經裝了 install-home-perms 的機器：改成管理員群組、0770(還沒裝的，之後 install 時會改)

sudo mv /home/<舊帳號> /home/<LDAP 帳號>/from-<舊帳號>
sudo chown -R <LDAP uid>:<LDAP gid> /home/<LDAP 帳號>/from-<舊帳號>

sudo find /home/<LDAP 帳號>/from-<舊帳號> | wc -l; sudo du -sb /home/<LDAP 帳號>/from-<舊帳號>   # 要和搬之前一樣
```

- 整個目錄一起搬，點檔(`.bashrc`、`.ssh` 等)也在 `from-<舊帳號>/` 裡，本人再自己挑要用的。
- 還沒裝 LDAP 時用數字 uid、gid,`ls` 會顯示數字，裝好後就會顯示名稱。
- 同一個 LDAP 帳號接收多個舊帳號時，每個舊帳號各一個 `from-<舊帳號>/`。

**4. 刪本機帳號(數字一致之後)**

```sh
sudo loginctl disable-linger <舊帳號>        # 有開 linger 才需要
sudo crontab -r -u <舊帳號>                  # 有排程才需要
sudo userdel <舊帳號>                        # 不加 -r:家目錄已經搬走
getent group <舊帳號> && sudo groupdel <舊帳號>
sudo sed -i '/^<舊帳號>:/d' /etc/subuid /etc/subgid
sudo rm -rf /home/<舊帳號>                   # 只有沒人用、內容確認過的帳號
```

`userdel` 會一起把帳號移出 `docker`、`sudo` 等群組。

**5. 確認後安裝**

```sh
awk -F: '$3>=1000 && $3<5000' /etc/passwd   # 應該是空的
```

空的話照 [1-B](#1-b-新增節點每台做一次) 安裝。這台已經裝過 LDAP、只差 NAS 資料夾的話，單獨跑 `fix-local-uid.sh`(設定之後新增的本機帳號從 5000 起)和 `install-nas-folders.sh`。

搬過去的資料，本人用 LDAP 帳號登入後在 `~/from-<舊帳號>/` 底下。

---

## 2. add_user:新增使用者

> **不要用 QTS 網頁的「建立使用者」。** 2026-12-29 在 NAS 網頁建立使用者後,NAS 的 LDAP 伺服器被停用，所有節點與 Wi-Fi 登入都中斷到重新啟用為止。帳號一律用 `ldap-user.sh`。

1. **你的電腦**(要有 `ldap-utils`、`python3`):
   ```sh
   bash ldap-user.sh --nas <NAS_IP> --domain <LDAP_DOMAIN> --home-ssh <NAS 的 ssh 名稱> \
        add --user <帳號> --group <群組>,<群組>
   ```
   - 先問 LDAP 管理員密碼，再問新帳號的初始密碼兩次(輸入時不顯示)。
   - 群組：一般使用者給一般使用者群組，要 sudo 的再加管理員群組，要用 Wi-Fi 的加 Wi-Fi 群組。
   - 建出來的帳號屬性和 QTS 建的一樣(NAS 網頁、節點、Wi-Fi 用同一組密碼)。
   - 接著自動建立 NAS 家目錄(`init-nas-home.sh`);失敗時帳號仍會建好，照畫面上的指令重跑那一步。
   - 帳號已經存在時不重建，只補群組;可以重跑。
2. **告訴使用者**:
   - 用 LDAP 帳號和密碼 SSH 登入任何節點。
   - 改密碼：登入 NAS 網頁 → 右上角帳號 → 登入與安全性 → 密碼。改完連得到 NAS 的節點馬上生效;連不到 NAS 時，離線快取仍認舊密碼。節點上的 `passwd` 不能改。
   - 第一次登入 NAS 網頁會先出現 QNAP 使用條款，同意後才能進入。
   - SSH 公鑰每人自己放到各節點的 `~/.ssh/authorized_keys`。

改群組(例如給 sudo)、忘記密碼:

```sh
bash ldap-user.sh --nas <NAS_IP> --domain <LDAP_DOMAIN> group-add --group <群組> --user <帳號>
bash ldap-user.sh --nas <NAS_IP> --domain <LDAP_DOMAIN> group-del --group <群組> --user <帳號>
bash ldap-user.sh --nas <NAS_IP> --domain <LDAP_DOMAIN> passwd --user <帳號>
bash ldap-user.sh --nas <NAS_IP> --domain <LDAP_DOMAIN> list
```

群組改了，節點要等 sssd 快取過期才會看到;要立即生效就在節點上執行 `sudo sss_cache -E`。

---

## 3. del_user:刪除使用者

1. **你的電腦**:
   ```sh
   bash ldap-user.sh --nas <NAS_IP> --domain <LDAP_DOMAIN> del --user <帳號>
   ```
   - 先把帳號和它所在的群組匯出成 ldif(預設 `~/.local/share/nas_setup/ldap-backup/`,權限 600,含密碼雜湊),再移出所有群組、刪除帳號。帳號不存在就跳過。
   - 連得到 NAS 的節點與 Wi-Fi,從這一刻起不讓他重新登入。還會留下:
     - **連不到 NAS 的節點**(NAS 或網路斷線):他之前登入過的話，仍可用離線快取裡的舊密碼登入，到他上次在那台、連得到 NAS 時用密碼登入後 30 天為止;SSH 公鑰也是 30 天，但從他上次在那台連得到 NAS 時用密碼或公鑰登入起算。見 [離線登入期限](README.md#離線登入期限)。
     - **已經登入的連線、正在跑的程式**:不會因為刪帳號而中斷。
     - 所以第 4 步要對**每一台**節點做;當時關機或連不上的先記下來，恢復後補做。
2. **各節點**:先找出他用 docker 建的容器(腳本不會清,`restart: always` 與沒被手動停掉的 `unless-stopped` 會一直跑)。照 [README.md「清除已刪除的 LDAP 使用者」](README.md#清除已刪除的-ldap-使用者)找出來，自己決定要不要刪，再做下一步。
3. **NAS 網頁 File Station**(用 NAS 管理員):刪掉 `homes/<帳號>` 和 `homes/@Recycle/<帳號>`。
   - 刪帳號不會自動刪這兩個。要保留資料就先搬走。
4. **你的電腦**:清掉節點上留下的家目錄、程式、cron、快取:
   ```sh
   bash cleanup-ldap-user.sh --user <帳號> --nas <NAS_IP> --domain <LDAP_DOMAIN> \
        --host <SSH_USER>@<HOST_IP>,...
   ```
   - 帳號在 NAS 上還沒刪的話，腳本會停止。
   - 「沒有找到 <帳號> 留下的東西」= 他沒登入過那台，或已經清過。
   - 用過 rootless docker 的節點，`/etc/subuid`、`/etc/subgid` 裡那個 uid 的一行與 `/var/lib/rootless-docker/<uid>` 目前要手動刪(`del` 結束時會印出 uid)。

---

## 4. remove:移除節點(或重裝)

全部在你的電腦執行，用節點的**本機管理員**登入(移除 LDAP 後 LDAP 帳號就登不進去)。沒裝過的略過:

```sh
bash install-docker-access.sh --remove --host <LOCAL_ADMIN>@<HOST_IP>               # LDAP 帳號的 docker 權限
bash ../monitor/client/remove-gpu-exporter.sh --host <LOCAL_ADMIN>@<HOST_IP>        # GPU exporter(有裝才要)
bash ../monitor/client/remove-node-exporter.sh --host <LOCAL_ADMIN>@<HOST_IP>       # node_exporter 容器
bash ../syslog/remove-syslog.sh --host <LOCAL_ADMIN>@<HOST_IP>                      # 停止送紀錄到 NAS
bash ../desktop/remove-desktop-fixes.sh --host <LOCAL_ADMIN>@<HOST_IP>              # 桌面紀錄雜訊修正(有裝才要)
bash remove-nas-folders.sh --host <LOCAL_ADMIN>@<HOST_IP>                           # ~/nas-home、~/nas-lab-share、~/nas-public-share
bash remove-sssd-ldap.sh --host <LOCAL_ADMIN>@<HOST_IP>                             # LDAP 登入(連同家目錄權限的 PAM 設定),最後做
```

不再使用這台的話，再到其他地方拿掉它:

- **NAS 的 NFS 主機存取**:`homes`、`lab-share`、`public-share` 拿掉這台的 IP。IP 之後給別的機器用時，不拿掉就等於放行那台。
- **監控**:從 `nodes.yml` 刪掉這台，再到 Zabbix 網頁刪除主機(見 [monitor/README.md「加減機器」](../monitor/README.md#加減機器))。
- **DHCP 保留**:刪掉這台的保留 IP(見 [dhcp/README.md](../dhcp/README.md))。
- **DNS 紀錄**:有替這台建名稱的話一併刪掉。

腳本不會還原的:

| 項目 | 現況 | 要還原的話 |
|---|---|---|
| NAS 上的資料、節點 `/home` 底下的家目錄 | 保留 | 自己刪 |
| 本機帳號的 uid(改到 5000 起)、`/etc/login.defs`、`/etc/adduser.conf` | 保留 | 兩個設定檔有備份 `<檔名>.bak-fix-local-uid`;uid 要自己用 `usermod -u` 改 |
| 併入 LDAP 的本機帳號 | 已刪除，家目錄的檔案屬於 LDAP 的 uid | 自己重建本機帳號、`chown` 家目錄 |
| 時區 | 保留 `install-syslog.sh` 設的 | `timedatectl set-timezone` |
| 套件(sssd、`nfs-common`、`acl`、rsyslog 等) | 保留 | `apt purge` |

- 要重裝：移除後照 [1-B](#1-b-新增節點每台做一次) 再跑一次。

---

## 補充：單獨調整本機帳號 uid

`install-all.sh` 第 2 步已經做過，之後新增的本機帳號也會自動從 5000 起。新增帳號時自己指定了 1000–4999 的編號，才需要單獨跑。

原因:NFS 只看編號。NAS 本機帳號從 uid 1000 起、群組 100 是 everyone,和 Ubuntu 本機帳號重疊，不改就會被 NAS 當成別人。

在你的電腦執行:
```sh
bash fix-local-uid.sh --host <LDAP_USER>@<HOST_IP>
```

- 登入帳號要能 sudo,而且不能是要改號的那個帳號。
- uid 1000–4999 改到 5000 起，並移出群組 100。帳號名稱、密碼、sudo 不變。
- 同時設定之後新增的本機帳號(`adduser`、`useradd`)從 5000 起、不加入群組 100。
- 被改號的帳號會被強制登出，改完重新登入即可。

---

## 附錄

### 架構

| 東西 | 在哪裡 | 說明 |
|---|---|---|
| 帳號、群組 | NAS「LDAP 伺服器」 | 所有節點共用同一套帳號 |
| `~/nas-home` | NAS `homes/<帳號>` | 每人一個，權限只給本人，但擋不住節點的 root 和能用 docker 的人(見 [README.md](README.md#install-nas-folders));等於 NAS 網頁上的 `home` |
| `~/nas-lab-share` | NAS `lab-share` | 伺服器使用者共用 |
| `~/nas-public-share` | NAS `public-share` | 所有 LDAP 帳號共用 |
| 節點上的設定 | sssd、`/etc/fstab`、PAM | 由腳本安裝，NFS 4.1 自動掛載到 `/mnt/nas/` |

| 帳號 | 節點登入 | `~/nas-home` | `~/nas-lab-share` | `~/nas-public-share` | NAS 網頁 |
|---|---|---|---|---|---|
| LDAP 帳號(可登入群組) | ✓ | 自己的 | ✓ | ✓ | `home`、`lab-share`、`public-share` |
| 節點本機帳號、root | ✓(只限該台) | — | ✗ | ✗ | — |
| NAS 管理員 | — | — | — | — | 全部 |

### 改名

- **節點上的路徑**:再跑一次 `install-nas-folders.sh`,給新的對應(例如 `--personal homes:<新名稱>`)。舊連結在使用者下次登入時自動處理。
- **NAS 上的共用資料夾**:改名會**清掉 NFS 主機存取**,要重設一次，再對每台節點跑 `install-nas-folders.sh`。

### 備份

| 備份 | 排程 | 位置 |
|---|---|---|
| LDAP 資料庫 | 每星期六 00:00,覆寫 `LDAP_Backup.exp` | NAS 本機的 `nas-backup/ldap/`,每天 02:30 再由 HBS3 加密備份到 USB(見 [backup/README](../backup/README.md)) |
| NAS 系統設定 | 每星期六 01:00,檔名帶日期 | NAS 本機的 `nas-backup/nas-config/`,同樣由 HBS3 加密備份到 USB |

- 設定位置:LDAP 伺服器 → 備份/還原;控制台 → 系統 → 備份/還原。
- USB 要一直插著，拔掉的那幾天 HBS3 沒辦法備份(已設定工作失敗時寄通知;拔掉 USB 的情況還沒實測),NAS 本機那份照常。
- 改 LDAP 備份設定時，**「目標資料夾」要從下拉選單重新點選一次**。只改頻率或時間就按套用的話，路徑可能被存成錯的,之後每次備份都會失敗。套用後到通知中心確認下一次備份是「Finished」。
- NAS 壞掉時，在一般電腦上用 QuDedup Extract Tool 和另外保存的加密密碼還原 USB 上的備份(步驟見 [backup/README 的「用 QuDedup Extract Tool 還原」](../backup/README.md#用-qudedup-extract-tool-還原))。

### NAS 重開機或斷線

- 節點上讀寫 `~/nas-home` 與共用資料夾的程式會停住，NAS 回來後自動繼續，資料不會壞。
- 本機帳號照常登入;LDAP 帳號多等幾秒，用離線快取登入，密碼和 SSH 公鑰都一樣(密碼：最近 30 天內曾在那台、連得到 NAS 時用密碼登入過;公鑰：最近 30 天內曾在那台、連得到 NAS 時用密碼或公鑰登入過)。過了期限就用節點的本機管理帳號，見 [離線登入期限](README.md#離線登入期限)。
- NAS 回來後如果還是有主機登不進新帳號,照下一節的第 4 步重連 sssd。

### LDAP 停了怎麼檢查與恢復

以下指令從 repo 根目錄執行。`<NAS>` 填 NAS 憑證上的名稱(和節點 `sssd.conf` 的 `ldap_uri` 相同),名稱不符時 TLS 會失敗,看起來和連不上一樣。`<查詢帳號 DN>`、`<基底 DN>` 可以在節點上查(不會印出密碼):
```sh
sudo grep -E '^(ldap_uri|ldap_search_base|ldap_default_bind_dn)' /etc/sssd/sssd.conf
```

**症狀**

- Wi-Fi 登入失敗,RADIUS 紀錄出現 `Can't contact LDAP server`。
- 節點上沒登入過的 LDAP 帳號登不進去、改過的密碼不能用;登入過的人還能用舊密碼(離線快取)。

**1. 檢查(都是唯讀)**

在 NAS 上(SSH 登入管理帳號):
```sh
pidof slapd
getcfg "LDAP Server" Enable -f /etc/config/uLinux.conf
netstat -ltn | grep -E ':(389|636) '
```
- 正常:`pidof` 印出數字、`Enable` 是 `TRUE`、389 和 636 都在 LISTEN。
- `Enable` 是 `FALSE` 而且沒有 slapd:LDAP 伺服器被停用了,做第 2 步。

在節點上確認連得到、認證正常:
```sh
nc -z -w3 <NAS> 636 && echo 636 open
ldapsearch -x -H ldaps://<NAS> -D '<查詢帳號 DN>' -W -b '<基底 DN>' '(uid=<帳號>)' uid
```
- 不帶 `-D`、`-W` 時回 `Inappropriate authentication (48)` 也代表伺服器有在回應;`Can't contact LDAP server (-1)` 代表連不上。
- 密碼一律用 `-W` 當場輸入,不要用 `-w` 寫在命令列。

**2. 重新啟用(NAS 網頁)**

控制台 → 應用服務 → LDAP 伺服器:
1. 勾選「啟用 LDAP 伺服器」。
2. 兩個密碼欄都填**目前的** LDAP 管理員(Root DN)密碼。這兩格會直接設定 Root DN 密碼,填錯就等於把密碼改掉。
3. 按「套用」。

**絕對不要按「初始化 LDAP 資料庫」**:會清掉所有 LDAP 帳號和群組。

套用後回到第 1 步確認 slapd 在跑、`Enable` 是 `TRUE`。

**3. 確認 Wi-Fi 恢復**

用一個帳號連 Wi-Fi,看 RADIUS 紀錄有沒有 `Login OK`(看法見 [radius/README 的「看登入紀錄」](../radius/README.md#看登入紀錄))。

**4. 各主機重連 sssd**

在你自己的電腦上,先只檢查,再實際重連:
```sh
bash ldap/sssd-reconnect.sh --user <LDAP 帳號> --dry-run --inventory <主機清單>
bash ldap/sssd-reconnect.sh --user <LDAP 帳號> --inventory <主機清單>
```
- 每台都是 `OK` 代表 sssd 回到 Online、查得到帳號。最後找一個最近改過密碼或沒在那台登入過的帳號,實際 ssh 登入一次確認。
- 「查不到狀態」或「sssd 沒在執行」:到那台看 `sudo journalctl -u sssd -n 50`,需要時手動 `sudo systemctl restart sssd`。
- 細節看 [README 的 sssd-reconnect](README.md#sssd-reconnect)。

**已知的觸發原因**

- 在 QTS「LDAP 伺服器 → 使用者 → 建立使用者」建立帳號時,QTS 曾把 LDAP 伺服器自動停用(`Enable` 被改成 `FALSE`、slapd 停止)。用網頁建帳號後,馬上做一次第 1 步的檢查。
- 原因還沒查明,不是每次都會發生。

**改 LDAP 管理員密碼時**

- 先確認哪些服務用 Root DN 綁定(RADIUS、監控、各主機 sssd、本 repo 的腳本預設都用查詢帳號,不是 Root DN)。
- 在第 2 步的頁面改,改完確認新密碼綁得上,再做第 3、4 步:
  ```sh
  ldapwhoami -x -H ldaps://<NAS> -D '<Root DN>' -W
  ```

**從每週備份還原 LDAP 資料庫(未演練)**

只在帳號資料真的壞掉或被清掉時才做。備份檔是 `LDAP_Backup.exp`(位置見[備份](#備份))。
1. **先把要用的備份檔複製到別的資料夾**(File Station 或 SSH),確認複製成功。QTS 的 LDAP 備份檔名固定,備份到原本的資料夾會覆寫掉它。
2. 在「LDAP 伺服器 → 備份/還原」把**現在的資料庫**備份到**另一個資料夾**,萬一還原後更糟可以回來。
3. 同一頁的「還原」選第 1 步複製出來的 `LDAP_Backup.exp`,執行還原。
4. 還原後所有帳號回到備份當時的狀態:之後刪掉的帳號會回來、移出的群組會回來、改過的密碼會變回舊的。先在 LDAP 伺服器的使用者、群組頁核對,把該刪的帳號、該移出的群組處理掉,再讓大家使用。
5. Root DN 密碼可能也變回備份當時的值:用 `ldapwhoami -x -H ldaps://<NAS> -D '<Root DN>' -W` 確認;不對就照第 2 步重設。
6. 做第 1、3 步。第 4 步加 `--all`,讓 Online 的主機也清掉舊快取:
   ```sh
   bash ldap/sssd-reconnect.sh --user <LDAP 帳號> --all --inventory <主機清單>
   ```

### 疑難排解(在節點上執行)

**登入後沒有 `~/nas-home`**:看記錄。多半是 NAS 上還沒有家目錄，跑 `init-nas-home.sh`。
```sh
sudo journalctl -t nas-folders -n 20
```

**`~/nas-home` 打不開**:先確認 NAS 的 NFS 主機存取有這台的 IP,再看掛載:
```sh
findmnt /mnt/nas/homes
```

**LDAP 帳號登不進節點**:先確認帳號在可登入群組，再看:
```sh
sudo bash install-sssd-ldap.sh check <帳號>
```

**節點整體狀態**:
```sh
sudo bash install-nas-folders.sh check <帳號>
```
