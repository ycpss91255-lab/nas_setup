# onboard:新機器上線

新機器加入實驗室時要做的每一步，都有一支可以單獨執行、可以重複執行的腳本。`onboard.sh` 從管理用電腦一個指令依序做完全部步驟，最後印出驗證結果。

從頭到尾的操作順序(IP 與名稱、NFS 允許名單、docker、Zabbix、舊帳號、紀錄)看 [新機器上線手冊](RUNBOOK.md)。

新主機從「接上網路、用 DHCP 拿到 IP」到上線完成，用 `new-host.sh` 一個指令做完(見手冊的[新主機上線(一個指令)](RUNBOOK.md#新主機上線一個指令)):它依序呼叫 `network/add-host.sh`(DHCP 保留、DNS)、`ldap/nas-nfs-access.sh`(所有主機的 IP 一次加，整個流程只登入 NAS 這一次;名單裡已經有就不登入)、`onboard.sh --one-session`(每台一個 SSH 連線、sudo 只問一次;主機還不在保留的 IP 時，在 `folders` 之前讓它換過去)。`--from <步驟>` 接著做,`--dry-run` 只檢查看得到的步驟，不登入主機。

## 目錄

- [新機器上線手冊](RUNBOOK.md)
- [步驟與腳本](#步驟與腳本)
  - [升級 Docker (`engine`)](#升級-docker-engine)
- [一鍵上線](#一鍵上線)
- [設定檔](#設定檔)
- [機器類別](#機器類別)
- [轉換已經上線的機器](#轉換已經上線的機器)
- [單獨執行某一步](#單獨執行某一步)
- [驗證](#驗證)
  - [多台主機一致性稽核](#多台主機一致性稽核)
- [還沒有腳本的步驟](#還沒有腳本的步驟)
- [測試](#測試)

## 步驟與腳本

`onboard.sh` 依照下表的順序執行(有 `--merge-to-ldap` 時 `ldap` 在 `uid` 前面)。每一步失敗就停下，修好後用 `--from <步驟>` 接著做。

| 步驟 | 做什麼 | 腳本 |
|---|---|---|
| `hostname` | 主機名稱、`/etc/hosts` 的 `127.0.1.1`;有 cloud-init 時避免重開機被改回 | [`hostname.sh`](hostname.sh) |
| `admin` | 本機管理帳號：只能用 key、只接受實驗室網段，有 sudo | [`admin-account.sh`](admin-account.sh) |
| `tailscale` | 移除 tailscale(沒裝就跳過) | [`remove-tailscale.sh`](remove-tailscale.sh) |
| `timesync` | 只向 NAS 校時(chrony 或 systemd-timesyncd) | [`time-sync.sh`](time-sync.sh) |
| `uid` | 本機帳號改號、`UID_MIN`/`GID_MIN` 5000 | [`../ldap/fix-local-uid.sh`](../ldap/fix-local-uid.sh) |
| `ldap` | LDAP 登入(sssd)、可登入與可 sudo 的群組 | [`../ldap/install-sssd-ldap.sh`](../ldap/install-sssd-ldap.sh) |
| `homes` | 節點本機的 LDAP 家目錄改成群組是類別第一個 `SUDO` 群組、`0750`(管理員進得去，其他人進不去);`SUDO=none` 時不做 | [`../ldap/install-home-perms.sh`](../ldap/install-home-perms.sh) |
| `folders` | NAS 資料夾;遠端模式先在管理用電腦把目標 IP 加進 NAS 的 NFS 允許名單 | [`../ldap/nas-nfs-access.sh`](../ldap/nas-nfs-access.sh)、[`../ldap/install-nas-folders.sh`](../ldap/install-nas-folders.sh) |
| `engine` | 用 Docker 官方 apt 來源(download.docker.com)安裝 docker-ce、docker-ce-cli、containerd.io、buildx、compose、docker-ce-rootless-extras;原本是 Ubuntu `docker.io` 時同一次 apt 交易換掉(不 purge,`/var/lib/docker` 保留,docker 重啟一次)。金鑰指紋不符就停 | [`docker-engine.sh`](docker-engine.sh) |
| `rootless` | LDAP 帳號用自己的 rootless docker(`CLASS_<類別>_ROOTLESS=no` 時移除設定) | [`../ldap/install-rootless-docker.sh`](../ldap/install-rootless-docker.sh) |
| `docker` | 拿掉 rootful docker socket 上 LDAP 群組的 ACL(只留本機 docker 群組);排在 `rootless` 後面,rootless 裝失敗時不會先把 docker 拿走 | [`../ldap/install-docker-access.sh`](../ldap/install-docker-access.sh) `remove` |
| `syslog` | 紀錄送到 NAS、時區 | [`../syslog/install-syslog.sh`](../syslog/install-syslog.sh) |
| `hostaudit` | Bash 歷史紀錄時間、auditd 檔案異動稽核與轉送 | [`host-audit.sh`](host-audit.sh) |
| `monitor` | node-exporter(docker 容器，埠 9100) | [`../monitor/client/install-node-exporter.sh`](../monitor/client/install-node-exporter.sh) |
| `gpu-exporter` | GPU exporter(NVIDIA 9835、Jetson 9101),只有 `CLASS_<類別>_GPU=yes` 的類別 | [`../monitor/client/install-gpu-exporter.sh`](../monitor/client/install-gpu-exporter.sh) |
| `verify` | 檢查上面每一項，加上安全檢查 | [`verify.sh`](verify.sh) |

`timesync` 排在 `syslog` 前面，送到 NAS 的紀錄時間才會正確。

有 `--merge-to-ldap` 時 `ldap` 改在 `uid` 前面做(見[常用參數](#一鍵上線))。

實驗室沒有對外網路時，目標機器下載不到東西，所以 `monitor`、`gpu-exporter` 要的檔案在管理用電腦上準備，再跟腳本一起複製過去:

- `monitor`:電腦端依目標機器的架構 `docker pull --platform` 固定版本的 node-exporter 映像檔，存成 `node-exporter.tar`;目標機器先 `docker load`,確認載入的映像檔架構和這台相同，再執行 `install-node-exporter.sh here`(它用 tag 比對，載入的映像檔可以直接用)。電腦端要有 docker;pull 改到電腦上原本就有的同一個 tag 時,save 之後會把 tag 改回原本的映像檔。
- `rootless`:`engine` 步驟裝好官方的 `docker-ce-rootless-extras` 後不用準備。`engine` 跳過、又連不到 docker.com 的 docker-ce 機器,要把和 docker-ce 同版本的 `docker-ce-rootless-extras_*.deb` 放在 `--stage DIR` 的 `rootless/` 底下(here 模式;遠端模式也可以給 `--stage DIR`,只會把 `DIR/rootless` 帶到目標機器),見 [`../ldap/README.md`](../ldap/README.md#install-rootless-docker)。
- `gpu-exporter`:電腦端用 `install-gpu-exporter.sh` 裡固定的版本與 sha256 下載並比對檔案，目標機器用 `here --src` 安裝。目標機器沒有 NVIDIA GPU 時停止。

### 主機稽核 (`hostaudit`)

`syslog` 設定完成後，`hostaudit` 用 auditd 監看 sudoers、SSH 設定、帳號檔案、systemd、cron 和其他 `/etc` 內容的寫入與屬性變更。一般路徑只監看安裝時已存在的項目。重要路徑只要父目錄存在就會加入規則，之後新建也會被監看。稽核事件透過 `audisp-syslog` 以 `authpriv.info` 送到本機 rsyslog。rsyslog 只將檔案異動相關紀錄（有鍵名的 `SYSCALL`、`PATH`、`CWD`、`PROCTITLE`）及稽核設定與服務事件（`CONFIG_CHANGE`、`DAEMON_*`）轉送到 NAS。核心會排除 `BPF` 紀錄，本機與 NAS 都不保留。其餘完整稽核紀錄保存在本機 `/var/log/audit/audit.log`。核心停用稽核時，這一步會停止，不會自行重新開機。

`hostaudit` 會在 `/etc/systemd/system/auditd.service.d/nas-killmode.conf` 設定 `KillMode=mixed`，讓 auditd 在重啟時自行關閉 `audisp-syslog`，避免誤報外掛意外終止。

新開的互動式 Bash 會顯示歷史紀錄時間，每次顯示提示符號前把新指令追加到使用者的歷史檔。這項設定只適用於 Bash，zsh 和 fish 不受影響。使用者的 `~/.bashrc` 若稍後重新指定 `PROMPT_COMMAND`，會覆蓋自動追加的設定。Bash 歷史紀錄留在本機。

在目標機器上執行 `sudo bash onboard/host-audit.sh here --no-forward` 可先量測本機紀錄量。此時 `check` 會回報轉送未啟用。執行 `sudo bash onboard/host-audit.sh here` 開啟轉送，再用 `sudo bash onboard/host-audit.sh check` 檢查。`sudo bash onboard/host-audit.sh remove` 會移除本步驟的規則、上述 systemd 設定檔與 Bash 設定、停用稽核轉送，保留套件與原始外掛設定備份 `/etc/audit/syslog.conf.bak-nas`。

#### 會寄信的重要異動

NAS 只為嚴重度 ≤ 3 的訊息寄信。開啟轉送後，rsyslog 收到符合下表的 `SYSCALL`（`success=yes` 且鍵名以 `crit-` 開頭）時，會另送一筆 `nas-crit-change`（`authpriv.err`）。原本的 `authpriv.info` 紀錄照常轉送。

| 類別 | 路徑 | 寄信條件 | 合併規則 |
| --- | --- | --- | --- |
| sudo 權限 | `/etc/sudoers`、`/etc/sudoers.d` | 寫入或變更屬性成功 | 同主機跨類別 5 分鐘只寄第一筆 |
| 本機帳號與群組 | `/etc/passwd`、`/etc/shadow`、`/etc/group`、`/etc/gshadow` | 寫入或變更屬性成功 | 同上 |
| SSH 服務 | `/etc/ssh/sshd_config`、`/etc/ssh/sshd_config.d` | 寫入或變更屬性成功 | 同上 |
| SSH 登入金鑰 | `<home>/.ssh/authorized_keys` | 寫入或變更屬性成功 | 同上 |
| 身分驗證與名稱解析 | `/etc/pam.d`、`/etc/sssd`、`/etc/nsswitch.conf` | 寫入或變更屬性成功 | 同上 |
| 防火牆 | `/etc/nftables.conf`、`/etc/nftables.d` | 寫入或變更屬性成功 | 同上 |
| 稽核 | `/etc/audit` | 寫入或變更屬性成功 | 同上 |

SSH 登入金鑰涵蓋 root，以及 `/etc/passwd` 中 UID ≥ 1000 且登入 shell 不是 `nologin` 或 `false` 的帳號。設定時若尚無 `.ssh` 目錄，建立後需重跑 `hostaudit`。

監看目錄時，信中只會顯示目錄路徑。要找出實際檔名，請查 NAS 的 `PATH` 紀錄。第一筆通知後 5 分鐘內，同一主機的其他重要異動只記錄不寄信。rsyslog 重啟後計時歸零。apt 升級或 onboard 修改上述檔案時也會觸發通知。

### 升級 Docker (`engine`)

`here` 不升級已裝的套件。`sudo bash onboard/docker-engine.sh upgrade` 依現有 apt 來源與優先順序，把已裝的 Docker 套件和 NVIDIA Container Toolkit 升到最新可用版本。升級期間 rootful Docker 可能會重啟一次。

待升級的套件若已用 `apt-mark hold` 鎖定，升級會停止，請先用 `apt-mark showhold` 檢查。

若 containerd.io 版本變更，列出的 rootless Docker 使用者請在工作可中斷時各自執行 `systemctl --user restart docker`。重啟前可能因 containerd shim 版本不相容而無法啟動新容器。重啟會停止該使用者正在執行的容器。

所有主機執行 `here` 時都會設定 `/etc/apt/preferences.d/docker-official`。當廠商或 Ubuntu 的套件庫也提供同名套件時，apt 會優先從 `download.docker.com` 取得下列六個 Docker 套件。例如，Jetson 上 NVIDIA 對 *.nvidia.com 來源設的優先權為 600，低於此 pin 的 700。`here` 不會修改其他 apt preferences 檔案，包括 Jetson 上的 NVIDIA 設定。若缺少此 pin 檔或內容不符，`check` 會顯示 NG。

`here` 不會升級已安裝的套件。只有原先從廠商套件庫安裝 `docker-ce` 或已裝舊版 `docker-ce` 的主機，才需要接著執行 `upgrade` 升級到官方版本。

```text
Package: docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras
Pin: origin download.docker.com
Pin-Priority: 700
```

Jetson 的 toolkit 要沿用 JetPack 來源，改用 NVIDIA 的 toolkit 來源會移除 `nvidia-jetpack`。

## 一鍵上線

先做:

1. NAS 網頁:DHCP 保留位址、DNS 名稱。NFS 主機存取不用手動加(見下面的 `folders`,一台一台列 IP,不開放整個網段)。
2. 新機器接上實驗室網路，拿到 NAS 發的 IP,能用 SSH 登入。
3. 複製設定檔，填入實際的值(這個檔案不進 repo):

```bash
cp onboard/onboard.conf.example onboard/onboard.conf
```

全新機器(還沒有管理帳號)用安裝系統時建立的帳號登入:

```bash
bash onboard/onboard.sh --config onboard/onboard.conf \
     --host <IP 或 ssh 設定名稱> --class cluster --name <主機名稱> --login <安裝時的帳號>
```

- 先用 `--login` 的帳號做到 `admin`,管理帳號建好後設定它的密碼(sudo 與主控台登入用),其餘步驟改用管理帳號的 key 登入。
- 已經有管理帳號的機器不用加 `--login`。
- 密碼都不放在命令列:SSH 與 sudo 的密碼由它們自己問;LDAP 查詢帳號的密碼在 `ldap` 那一步當場輸入，或用 `--bind-pw-file <檔案>`(權限 600)。NAS 管理員的密碼在 `folders` 之前當場輸入，或用 `--nas-pw-file <檔案>`(權限 600)。
- 腳本複製到目標機器的暫存目錄執行，結束時刪除。不會複製 `onboard.conf` 以外的私有檔(`*.pw`、備份檔);密碼檔只送到要做 `ldap` 的那一段，權限要是 600。
- 這次 SSH 連線如果是走 tailscale(`100.64.0.0/10`、`fd7a:115c:a1e0::/48` 或 `tailscale0` 網卡),而且要做 `tailscale` 這一步，直接停止：移除 tailscale 時會斷線。請從實驗室網段直接連，或加 `--skip tailscale`。不做這一步時只顯示警告。
- 先看會做什麼:加 `--dry-run`。

常用參數:

| 參數 | 用途 |
|---|---|
| `--skip a,b` | 跳過步驟(可以給多次，會合併) |
| `--from <步驟>` | 從這一步開始 |
| `--until <步驟>` | 做到這一步為止 |
| `--merge-to-ldap <帳號>` | 和 LDAP 帳號同名的本機帳號併入 LDAP(交給 `uid`、`ldap` 兩步)。併入要先能查到 LDAP 帳號，所以有這個參數時 `ldap` 改在 `uid` 前面做,`--from`、`--until` 也照這個順序(例如 `--from ldap --until uid`)。`--until ldap` 不再包含 `uid`,不會併入;`uid` 失敗後重跑也要帶同樣的 `--merge-to-ldap`。管理帳號不能放進名單。跳過 `ldap`(`--skip ldap`、`--from uid`)時，這台要已經裝好 LDAP,否則 `uid` 會停下 |
| `--nas-pw-file <檔案>` | NAS 管理員(`NAS_NFS_ADMIN`)的密碼檔,權限 600 |
| `--no-nfs-allow` | `folders` 之前不改 NAS 的 NFS 允許名單(`new-host.sh` 已經一次處理好時用) |
| `--one-session` | 整台一個 SSH 連線、sudo 只問一次:`hostname`、`admin` 在連線裡直接做，之後的步驟在目標機器的 systemd 暫時服務裡跑，記錄在 `/var/log/onboard/`;連線中斷時改用管理帳號的 key 重新連線看進度(`new-host.sh` 用) |
| `--connect-ip`、`--host-key-alias` | `--one-session` 時從主機現在的 IP 連線，主機金鑰用保留 IP 那個名稱的別名 |
| `--renew-to`、`--renew-mac`、`--renew-wait` | `--one-session` 時，在 `folders` 之前讓這個 MAC 的網卡重新取得 IP、等它換到保留的 IP(NetworkManager 用 `nmcli connection up`,systemd-networkd 用 `networkctl reconfigure`:`renew` 只續原本的租約,NAS 的 DHCP 不會回應，換不到保留的 IP),換好後重新啟動執行中的 sssd;網卡不是 DHCP 或連線的 IP 不在那張網卡上時，一開始就停下 |
| `--stop-without-docker` | `--one-session` 時,在第一個需要 docker 的步驟前檢查。預設在 `rootless` 前檢查,若跳過 `rootless` 或設為 `CLASS_<類別>_ROOTLESS=no`,則在執行 `monitor` 前檢查。主機沒有 docker 就停下,結束碼 3,並提示從該步驟續跑。 |

## 設定檔

格式是每行 `KEY=值`,值不能有引號、`$`、`;`。範例:[`onboard.conf.example`](onboard.conf.example)。

| 鍵 | 用途 |
|---|---|
| `NAS` | NAS 的名稱或 IP(LDAP、NFS、校時、syslog) |
| `NAS_SSH` | 登入 NAS 的 ssh 名稱(要能執行 docker 的管理員帳號);`onboard.sh` 不用,`ldap/init-nas-home.sh` 用 |
| `LDAP_DOMAIN` | LDAP 網域 |
| `SCAN_USER` | LDAP 查詢帳號,預設 `ldap-reader` |
| `TLS_REQCERT` | 交給 `install-sssd-ldap.sh --tls-reqcert`;有 `LDAP_CA` 時要是 `hard` 或 `demand` |
| `LDAP_CA` | LDAP CA 憑證(管理用電腦上的路徑)。有設時 `ldapca` 步驟把 CA 裝到目標機器並改成驗證 NAS 憑證,`ldap`、`verify` 也會帶入。見 [LDAP 憑證驗證](../ldap/README.md#ldap-憑證驗證自建-ca) |
| `SUBNET` | 實驗室網段，管理帳號只接受這個網段的 SSH |
| `ADMIN_USER`、`ADMIN_UID` | 本機管理帳號與 UID(5000 以上，沒給就用第一個沒被用的) |
| `ADMIN_PUBKEY` | 管理員的公鑰檔(管理用電腦上的路徑) |
| `SSH_IDENTITY` | 登入用的私鑰(可省略，用 ssh 設定) |
| `TIMEZONE` | 時區，預設 `Asia/Taipei` |
| `PERSONAL`、`SHARED` | NAS 資料夾,`none` = 不掛;兩個都是 `none` 時不安裝，原本有設定就移除 |
| `SKIP` | 所有機器都跳過的步驟 |
| `LDAP_CHECK_USER` | 驗證時用來查詢的 LDAP 帳號(可省略) |
| `NAS_NFS_ADMIN` | NAS 管理員帳號,`folders` 用來把目標 IP 加進 NFS 允許名單(可省略,省略時只印出手動指令) |
| `WIFI_GROUP` | Wi-Fi 用的 LDAP 群組，預設 `lab-wifi`(和 `radius/compose.yaml` 一樣)。只給無線登入，類別的 `ALLOW`、`SUDO` 含它時 `onboard.sh` 會停下 |
| `EVERYONE_GROUP` | 所有 LDAP 帳號都有的群組，預設 `Domain Users`(NAS 新帳號自動加入)。只在 Wi-Fi 群組的人也有它，所以類別的 `ALLOW`、`SUDO` 含它時 `onboard.sh` 會停下 |
| `CLASS_<類別>_*` | 見下一節 |

## 機器類別

每台機器屬於一個類別，類別決定誰可以登入、誰可以 sudo、能不能用 docker。群組名稱只寫在自己的設定檔。

| 鍵 | 用途 |
|---|---|
| `CLASS_<類別>_ALLOW` | 可登入的 LDAP 群組(必填) |
| `CLASS_<類別>_SUDO` | 可 sudo 的 LDAP 群組(必填,`none` = 不給) |
| `CLASS_<類別>_DOCKER` | `remove`(預設,拿掉 LDAP 群組的 socket ACL)、`skip`;`install` 已不提供(#64) |
| `CLASS_<類別>_ROOTLESS` | `yes`(預設)= 裝 rootless docker,`no` = 不裝,有設定就移除 |
| `CLASS_<類別>_PERSONAL`、`CLASS_<類別>_SHARED` | 覆蓋全域的資料夾設定 |
| `CLASS_<類別>_SKIP` | 這個類別跳過的步驟 |
| `CLASS_<類別>_GPU` | `yes` = 裝 GPU exporter |
| `CLASS_<類別>_PASSWORD_LOGIN_OK` | owner 同意保留密碼 SSH 登入的本機帳號，逗號分隔。驗證時列出，不算問題 |

範例設定檔有五個類別:

| 類別 | 用途 | 可登入 | docker | NAS 資料夾 | 監控 |
|---|---|---|---|---|---|
| `cluster` | 小主機、樹莓派等叢集節點 | 管理者與一般使用者 | LDAP 帳號用 rootless | 個人、共用 | node-exporter |
| `gpu` | GPU 伺服器 | 管理者與 GPU 使用者 | LDAP 帳號用 rootless(還不能用 `--gpus`) | 個人、共用 | node-exporter、GPU exporter |
| `jetson` | Jetson | 管理者、GPU 使用者與 Jetson 使用者 | LDAP 帳號用 rootless(還不能用 `--gpus`) | 個人、共用 | node-exporter、GPU exporter |
| `jump` | 跳板機 | 管理者與一般使用者(SSH 轉送要另外關，見下方) | LDAP 帳號用自己的 rootless docker(不能用 rootful) | 只有個人 | 不裝 |
| `dgx` | NVIDIA DGX 等廠商預裝系統的 GPU 主機 | 管理者與 GPU 使用者 | LDAP 帳號用 rootless,和其他類別一樣;廠商本機帳號 `dgx` 留在 docker 群組 | 個人、共用 | node-exporter、GPU exporter |

`jump` 類別讓一般使用者也能登入，所以「所有帳號都不能用 SSH 轉送」很重要，但 **`onboard.sh` 不會設定它**。這個限制由 `jump/split-routing.sh here` 寫入(見 [`../jump/README.md`](../jump/README.md)):

- `split-routing.conf` 的 `ADMIN_USER` 一定要填，而且要和 onboard 的 `ADMIN_USER` 相同。沒填(預設 `none`)時 `here` 照樣成功，但不會寫入關閉轉送的設定。
- `here` 每次執行都會重新排一個還原計時器(預設 10 分鐘),時間到沒跑 `sudo bash jump/split-routing.sh confirm` 就會自動拆掉分流。所以下面每次說「跑 `here`」,都要在時間內接著跑 `confirm`。
- 跑完 onboard 到跑 `here` 之前，一般使用者可以登入，也可以用 SSH 轉送。要避免這段空窗，先用只有管理者的 `CLASS_jump_ALLOW` 跑 onboard,跑完 `here` 和 `confirm` 再加回一般使用者，重跑 `--from ldap --until ldap`。
- 已經跑過 `here` 的跳板機，重跑 onboard 時加 `--skip admin`。`admin` 步驟會把 `here` 寫的 sshd 設定換回 onboard 的版本並重新載入 sshd,轉送馬上重新打開，接著因為「其他帳號的 sshd 設定改變了」停下，後面的步驟都不會做。真的要重跑 `admin`(例如裝好 docker 後補 docker 群組、補公鑰)時，它會做完帳號的變更後才因為上面的原因停下，這時立刻再跑一次 `here` 和 `confirm`,然後加 `--skip admin` 重跑 onboard 做完後面的步驟(不要照錯誤訊息用 `--from admin`)。
- 管理帳號改名不是用 `admin` 步驟，而是 `admin-rename.sh`(見下方「管理帳號的維護」)。它會換掉 sshd 設定檔，所以改名後要先把 `split-routing.conf` 的 `ADMIN_USER` 改成新名稱，再跑 `here` 和 `confirm`。
- 轉送曾被打開過(空窗期或上面重跑 `admin` 的情況),跑完 `here` 和 `confirm` 後還要關掉這段時間建立的 SSH 連線(含 ControlMaster):reload sshd 不會切斷已經建立的連線，下面的 `sshd -T` 也看不到它們。可以用 `who`、`sudo ss -tnp state established '( sport = :22 )'` 找出連線，用 `sudo loginctl terminate-user <帳號>` 或結束該連線的 `sshd` 行程。
- 確認方式：在跳板機執行 `sudo sshd -T -C user=<一般使用者>,addr=<實驗室 IP>,host=x,laddr=<跳板機位址>,lport=22`,`allowtcpforwarding`、`allowstreamlocalforwarding`、`permittunnel`、`x11forwarding`、`allowagentforwarding` 都要是 `no`。

`dgx` 類別不跳過 docker:`rootless` 步驟照樣執行，`docker` 步驟拿掉 LDAP 群組的 rootful 權限。廠商本機帳號 `dgx`(uid 小於 LDAP 範圍)不受影響，仍在本機 docker 群組;它的密碼登入例外照站點設定檔的 `CLASS_<類別>_PASSWORD_LOGIN_OK` 處理，不在這裡改。

`onboard.sh` 本身沒有任何一步會改防火牆。`jump` 類別的分流路由(實驗室一般上網走上行、只有公司網段走公司側、fail-closed)在一鍵上線完成後另外執行,見 [`../jump/README.md`](../jump/README.md):

```bash
sudo bash jump/split-routing.sh here --config jump/split-routing.conf --dry-run
sudo bash jump/split-routing.sh here --config jump/split-routing.conf
sudo bash jump/split-routing.sh check --config jump/split-routing.conf
sudo bash jump/split-routing.sh confirm
```

它會改路由與 DNS,有自動還原計時器,所以不放進 `onboard.sh` 的步驟;要在能直接操作跳板機(不經上行或公司側)的地方執行。

## 轉換已經上線的機器

每一步都可以重複執行，已經正確的部分不會再改。所以改類別或改設定後，對同一台再跑一次就會套用:

```bash
bash onboard/onboard.sh --config onboard/onboard.conf --host <跳板機> --class jump --name <主機名稱>
```

已經跑過 `jump/split-routing.sh here` 的跳板機要加 `--skip admin`,原因見上面「機器類別」。

- `ldap`:用新的群組重新設定 sssd,不在 `CLASS_jump_ALLOW` 的人之後不能登入。
- 跑完後用上面的 `sshd -T -C` 確認轉送仍是關閉的。沒加 `--skip admin` 時，onboard 會在 `admin` 步驟停下(轉送已經被打開),後面的步驟都還沒做：立刻跑 `jump/split-routing.sh here` 和 `confirm`,再加 `--skip admin` 重跑(不要照錯誤訊息用 `--from admin`)。
- `docker`:一律執行 `install-docker-access.sh remove`,拿掉 socket 上所有額外的 ACL(沒有 drop-in 也檢查),已經乾淨就不做。
- `rootless`:範例設定是 `CLASS_jump_ROOTLESS=yes`,執行 `install-rootless-docker.sh here`,也會替已經登入的 LDAP 帳號補 subuid/subgid(見 `ldap/README.md`);自己改成 `no` 而這台有 rootless 設定時才執行 `install-rootless-docker.sh remove`,使用者的資料保留。
- `folders`:遠端模式在執行目標機器的步驟之前,先在管理用電腦執行 `ldap/nas-nfs-access.sh add`,把這次 SSH 連到的目標 IP(`SSH_CONNECTION`)加進 NAS 的 NFS 允許名單,只加這個類別要掛的資料夾(`PERSONAL`、`SHARED` 冒號前的名稱),已經在名單裡就不改。IP 不在 `SUBNET` 時停止(例如走 tailscale 或 IPv6 連線),提示改用實驗室網段連線或手動執行。需要設定檔的 `NAS_NFS_ADMIN`(NAS 管理員帳號),密碼當場輸入或用 `--nas-pw-file <檔案>`(600);沒有 `NAS_NFS_ADMIN` 時不改 NAS,只印出要手動執行的指令。分兩段登入時只在含 `folders` 的那一段之前做一次;`here` 模式、跳過 `folders`、類別不掛 NAS 資料夾時都不做。NFS 允許名單改失敗就停止,`folders` 和之後的步驟都不做(分兩段登入時，第一段的 `hostname`、`admin` 已經做了),修好後加 `--from folders` 重跑。`--nas-pw-file` 不能放在 repo 裡(會被打包送到目標機器)。帳號開了兩步驟驗證時，會在終端機問驗證碼，每次重跑都會問。
- `folders`:`install-nas-folders.sh` 重跑時會保留原本的資料夾，所以 `CLASS_jump_SHARED=none` 而這台原本有共用資料夾時，先執行 `remove-nas-folders.sh here` 拿掉全部 NAS 資料夾設定，再只裝個人資料夾。NAS 上的資料不受影響。
- 只想套用部分步驟時用 `--from`、`--until`、`--skip`,例如 `--from ldap --until docker`。

## 單獨執行某一步

每支腳本都可以在目標機器上單獨執行:`here` 設定這一台,`check` 唯讀檢查,`--dry-run` 只顯示會做什麼。

備份與還原的範圍:

- 改檔前留 `*.bak-<日期>`(同一天只留第一次的版本),要手動還原時用它。
- `admin-account.sh` 在 `sshd -t` 失敗時自動還原 sshd drop-in(還原成這次執行前的內容);`admin-rename.sh` 在 `sshd -t` 失敗時還原 drop-in,sudoers 先驗證新內容再改帳號。
- 其他步驟失敗時不會自動還原，也不會回復前面已經做完的步驟。
- `remove-tailscale.sh` 會直接刪除 `/var/lib/tailscale`(節點金鑰),不留備份。

```bash
sudo bash onboard/hostname.sh here --name <主機名稱>
sudo bash onboard/admin-account.sh here --user <帳號> --pubkey <公鑰檔> --subnet 192.0.2.0/24
sudo bash onboard/remove-tailscale.sh here
sudo bash onboard/time-sync.sh here --server <NAS>
sudo bash onboard/verify.sh here --admin <帳號> --subnet 192.0.2.0/24 --nas <NAS> --name <主機名稱>
```

詳細參數看各腳本的 `--help`。

跳板機(`jump` 類別)另有 [`../jump/split-routing.sh`](../jump/split-routing.sh)(`here`/`check`/`remove`/`confirm`),說明在 [`../jump/README.md`](../jump/README.md)。

`admin-account.sh`:

- sshd 設定寫在 `/etc/ssh/sshd_config.d/50-<帳號>.conf`,`sshd -t` 檢查失敗時還原，不重新載入 sshd。
- 寫入後用 `sshd -T` 確認：網段內只能用 key、網段外被拒絕、其他帳號的設定沒有改變。
- `sshd_config` 沒有 `Include /etc/ssh/sshd_config.d/*.conf` 時停止(drop-in 不會生效，帳號會變成能用密碼登入)。

`time-sync.sh`:

- chrony:`sources.d/nas.sources` 只有 NAS 一行，其他 `*.sources` 改名停用;`chrony.conf` 裡的 `pool`/`server`/`peer` 與 DHCP 來源目錄停用。`chrony.conf` 沒有讀 `sources.d` 時停止。
- chrony 也會檢查 `confdir` 裡的設定檔。
- systemd-timesyncd:寫入排序在最後的 `zz-nas.conf`。`NTP=` 會把各設定檔的來源累加起來，所以先寫空值清掉，再設成 NAS;`FallbackNTP=` 也一樣，而且設成 NAS(舊版 systemd 的空白值清不掉內建來源)。

### 管理帳號的維護

管理帳號建立之後的維護動作，各有一支腳本。範例裡的 `old-admin`、`admin-user`、`host-a` 換成實際的值。

改名(在目標機器上用 root 執行，不要用要改名的帳號本人 sudo,會停掉自己的連線):

```bash
sudo bash onboard/admin-rename.sh here  --from old-admin --to admin-user --subnet 192.0.2.0/24 --dry-run
sudo bash onboard/admin-rename.sh here  --from old-admin --to admin-user --subnet 192.0.2.0/24
sudo bash onboard/admin-rename.sh check --from old-admin --to admin-user --subnet 192.0.2.0/24
```

- 用 `usermod -l`、`groupmod -n`、`usermod -d -m` 原地改名:UID/GID、家目錄內容、密碼、authorized_keys、群組成員都不變。
- 先寫入依 `--subnet` 產生的 `50-admin-user.conf`(`sshd -t` 失敗時還原，帳號不動),帳號改名成功後才移除 `50-old-admin.conf`;改名途中失敗時舊帳號的限制還在。
- sudoers(`/etc/sudoers`、`/etc/sudoers.d/*`)只換使用者欄位、Runas 清單、`Defaults:使用者`、`User_Alias`/`Runas_Alias` 的成員;`%群組` 只在主要群組這次被改名時才換，指令路徑不動。新內容先用 `visudo -c -f` 驗證，失敗時什麼都不改。
- `/etc/subuid`、`/etc/subgid`、crontab 的舊名稱換成新名稱。
- 舊帳號還有程序時先停止，停不掉就中止。root 與 UID 小於 1000 的系統帳號直接拒絕。
- 改名前先確認:`sshd_config` 有 `Include /etc/ssh/sshd_config.d/*.conf`、改名後的名稱不會被 `AllowUsers`/`AllowGroups`/`DenyUsers`/`DenyGroups` 擋掉、新名稱的群組與 crontab 還不存在;有一項不符就停止，什麼都不改。`check` 也會確認網段內允許新名稱登入。
- 寫入新的 drop-in 後立刻重新載入 sshd,全部做完、移除舊 drop-in 後再重新載入一次;重跑時也一律重新載入。
- passwd/group/shadow/gshadow/subuid/subgid 與改到的 sudoers、drop-in 都先留 `*.bak-<日期>`。
- 中斷後重跑會補做還沒完成的部分;兩個名稱都存在時停止，不猜要保留哪一個。

換 key(在管理用電腦執行，新舊私鑰旁邊都要有 `.pub`;有密碼保護的 key 先 `ssh-add`):

```bash
bash onboard/admin-key.sh rotate --host host-a --user admin-user --old-key ~/.ssh/old_key --new-key ~/.ssh/new_key --dry-run
bash onboard/admin-key.sh rotate --host host-a --user admin-user --old-key ~/.ssh/old_key --new-key ~/.ssh/new_key
bash onboard/admin-key.sh check  --host host-a --user admin-user --key ~/.ssh/new_key --expect ~/.ssh/new_key.pub
```

- 順序：用舊 key 加入新 key(先備份 `authorized_keys.bak-<日期>`)→ 用新 key 實際登入 → 成功才移除舊 key → 確認舊 key 已經登入不了。
- 新 key 登入不了時不刪任何 key,結束碼非零，舊 key 還能用。
- 登入用 `BatchMode=yes`、`IdentitiesOnly=yes`,不共用 `ControlMaster` 連線;`~/.ssh/config` 的主機設定(`HostName`、`Port`、`ProxyJump` 等)照用。每次連線都從 `ssh -v` 確認最後認證成功的是指定那把 key 的指紋，用到設定檔裡其他 key 時視為失敗。
- 新 key 登入不了時，這次加進去的新公鑰會拿掉;`authorized_keys` 最後一行沒有換行時先補上;移除舊 key 時寫到暫存檔再整個取代。
- 其他 key(例如備用 key)保留。`check` 列出 `authorized_keys` 的指紋，有 `--expect` 時確認剛好只有這些 key。
- 舊 key 已經登入不了、新 key 可以時視為已經換好，重跑結果相同。

設 sudo 密碼:

```bash
bash onboard/admin-password.sh remote --host host-a --user admin-user --key ~/.ssh/new_key
sudo bash onboard/admin-password.sh here --user admin-user
sudo bash onboard/admin-password.sh here --user admin-user --hash-file ./admin.hash
bash onboard/admin-password.sh check --host host-a --user admin-user --key ~/.ssh/new_key
```

- 在終端機上詢問新密碼兩次(`remote` 再問一次目前的 sudo 密碼);stdin 不是終端機時一行一個：新密碼(有 `--hash-file` 時不讀),`remote` 接著是目前的 sudo 密碼(有 `--no-sudo-password` 時不讀)。
- 明碼只在記憶體裡：用 `openssl passwd -6 -stdin` 產生 hash,經 stdin 交給 `chpasswd -e`;`remote` 把 sudo 密碼與 hash 從 ssh 的 stdin 送過去，遠端是固定的指令：從 stdin 讀進變數，用 `sudo -S -v` 驗證後執行 `sudo -n chpasswd -e`;遠端 sudo 是 NOPASSWD 時不用 sudo 密碼。明碼和 hash 都不會出現在檔案、命令列參數、環境變數或遠端指令字串。
- `--hash-file` 用現成的 hash(`openssl passwd -6` 或 `mkpasswd` 產生,格式要完整),檔案權限要是 600 或 400,擁有者是執行者;用 sudo 執行時可以是執行 sudo 的人自己的檔案。
- 設定後確認 `passwd -S` 是 `P`;輸入明碼時再確認 hash 對得上(`remote` 實際用新密碼 sudo 一次)。
- 目前的 sudo 密碼輸入錯誤時 sudo 失敗、密碼不變;機器有 `pam_faillock` 時連續錯誤會暫時鎖住帳號。

多台一起輪換 sudo 密碼(在管理用電腦執行,用 ssh-agent 或 `~/.ssh/config` 的 key 登入):

```bash
bash onboard/lab-admin-passwd.sh --dry-run host-a host-b
bash onboard/lab-admin-passwd.sh host-a host-b
bash onboard/lab-admin-passwd.sh --user admin-user --hosts-file ./hosts.txt
```

- 在終端機(`/dev/tty`)上詢問目前的密碼一次、新密碼兩次,都不顯示;`--dry-run` 只問目前的密碼。
- 一次一台:先開一條 ssh 連線,看到 sudo 真的在要密碼才送出目前的密碼,起一個 root shell 保留著(記下目前的 hash,確認是 `/etc/passwd`、`/etc/shadow` 裡唯一的本機帳號),在裡面用 `chpasswd` 從 stdin 設新密碼;再開新的 ssh 連線(不共用 `ControlMaster`)確認新密碼可以 sudo,通過後才試一次目前的密碼,要被明確拒絕;兩項都通過才關掉保留的連線。
- 驗證沒過時,保留的 root shell 把原來的 hash 寫回去並確認;保留的連線中斷、或 180 秒內沒收到確認時,遠端也會自己寫回。連線中斷時腳本會另開新連線檢查新密碼還能不能用,印出判斷結果。還原後 `/etc/shadow` 的「最後修改日」會是當天。
- 第一台失敗就停下,印出已完成、失敗、未處理的主機;修好後只對失敗與未處理的主機重跑(已完成的主機目前的密碼已經是新的)。Ctrl-C 也會先還原當下那台再印出同樣的摘要。
- 不用 `sudo -n` 探測;sudo 不需要密碼(`NOPASSWD`、`!authenticate`)時無法確認舊密碼失效,不改並停下。確認舊密碼失效那一次會在主機留下一筆 sudo 密碼錯誤紀錄,有 `pam_faillock` 時算一次失敗;新密碼驗證沒過時不會再試舊密碼。
- 密碼只經過 ssh 的 stdin,不會出現在命令列參數、環境變數、遠端指令字串或檔案;遠端登入 shell 要是 bash。主機若開了 sudo 的 `log_input`,root shell 收到的新密碼會被記錄,這種主機不要用這支腳本。
- `--dry-run` 檢查每台能用 key 登入、目前的密碼能 sudo、是本機帳號、不是 `NOPASSWD`,不改任何東西。

#### 管理類帳號的密碼輪換

下列管理類帳號各自的改密碼方式;改完都要用新密碼登入確認、確認舊密碼失效,再更新管理用電腦上的本機密碼檔(不放 GitHub):

- 各主機的本機管理帳號(sudo 密碼):`onboard/admin-password.sh`(單台)或 `onboard/lab-admin-passwd.sh`(多台)
- NAS 的 LDAP 伺服器管理者(Root DN)密碼:QTS「控制台 → LDAP 伺服器」,只改密碼欄位後套用(不要按初始化);改完確認 Root DN 綁定、LDAPS 憑證、各主機 sssd 仍然在線
- 實驗室交換器的網頁管理密碼:交換器網頁的「變更密碼」,或 `network/` 的交換器密碼腳本
- 路由器的網頁管理密碼:路由器網頁「系統管理 → 系統設定」,改之前先匯出設定檔備份

服務用的唯讀綁定帳號(RADIUS、監控、sssd 使用)另外管理,不在這份清單裡。

## 驗證

`verify` 這一步(或單獨執行 `verify.sh here`)逐項印出 `OK`/`NG`,有 `NG` 時結束碼非零:

- 主機名稱、管理帳號(含 `AllowUsers`/`AllowGroups`/`DenyUsers`/`DenyGroups` 不會擋到它;比對和 sshd 一樣分大小寫,`帳號@位址` 會比對網段內的位址)、tailscale 已移除
- 校時來源只有 NAS(timesyncd 會檢查實際生效的來源、備用來源、DHCP 給的來源)
- sssd 執行中、LDAP 網域沒有離線、可登入群組和類別的設定完全相同、查得到第一個可登入群組
- NAS 資料夾都已掛載;類別不掛共用資料夾時，確認沒有共用資料夾的設定
- docker:rootful socket 沒有 LDAP 群組的 ACL;rootless 用 `install-rootless-docker.sh check` 檢查(有 `LDAP_CHECK_USER` 時也確認該帳號碰不到 rootful socket、自己的 daemon 有回應),`--rootless no` 的類別確認沒有 rootless 設定
- syslog 送出一筆 `onboard-verify` 的測試訊息(用 `auth.notice`,在轉送到 NAS 的範圍內;要到 NAS 確認收到)
- `hostaudit` 檢查 auditd、`nas-killmode.conf` 是否存在、核心規則的鍵名、轉送外掛設定與程序、rsyslog 過濾設定檔、Bash 歷史紀錄設定。用 `--skip hostaudit` 可單獨跳過，`--skip audit` 只跳過下列安全檢查
- node-exporter 的 9100、GPU exporter 的 9835(Jetson 9101)有回應
- 安全檢查(`verify.sh audit`):
  - 有密碼、而且 SSH 接受密碼登入的本機帳號
  - 網段內或網段外的連線也算，只要接受密碼就列出
    - 例外:`CLASS_<類別>_PASSWORD_LOGIN_OK` 列出的帳號(owner 同意保留密碼登入)只列出、不算問題
  - sudoers(`/etc/sudoers` 與它 include 的檔案，含有引號的路徑)裡不存在或不是管理用的帳號、群組;`User_Alias` 會展開，別名裡的 `!名稱` 是排除，不算授權
  - `NOPASSWD`、`Defaults !authenticate`
  - Wi-Fi 群組(名稱或 gid)出現在 sssd `simple_allow_groups`、sshd `AllowGroups`、sudoers、docker socket 的 ACL
  - 所有 LDAP 帳號都有的群組出現在 sssd `simple_allow_groups`、sshd `AllowGroups`、sudoers。docker socket 的 ACL 不算：沒有登入權限就用不到 docker
  - 不用 `DenyGroups` 擋 Wi-Fi 群組：同時在可登入群組的人照常能登入，規則是「Wi-Fi 群組不給任何主機權限」

遠端執行時，最後再從管理用電腦確認管理帳號能用 key 登入、不接受密碼。

`onboard.sh` 的結束碼:`0` = 完成且驗證通過,`2` = 步驟都完成但驗證有問題,其他 = 某一步失敗。舊的本機帳號還沒移除的機器，安全檢查會列出它們，這是預期的結果，移除舊帳號後再用 `--from verify` 重新驗證。

### 多台主機一致性稽核

[`fleet.sh`](fleet.sh) 從管理用電腦一次檢查多台已上線的機器，比對它們是不是設定一致。只讀，不修改目標，也不在目標留下檔案(不會像 `verify.sh` 送 syslog 測試訊息)。

```bash
bash onboard/fleet.sh --hosts host-a,host-b,host-c --admin <管理帳號> --subnet 192.0.2.0/24 \
    --nas 192.0.2.10 --allow-groups <可登入群組> --login <管理帳號> --identity ~/.ssh/key/<私鑰>
bash onboard/fleet.sh --config onboard.conf --hosts host-a:cluster,host-b:gpu --login <管理帳號>
bash onboard/fleet.sh --hosts host-a,host-b --admin <管理帳號> --subnet 192.0.2.0/24 --dry-run
sudo bash onboard/fleet.sh here --admin <管理帳號> --subnet 192.0.2.0/24   # 在本機收集，印出原始結果
```

- 收集腳本用 ssh 送過去執行，要 root 權限:
  - 登入帳號是 root:收集腳本從 stdin 送過去(`bash -s`)
  - 不是 root:由目標的 `sudo` 詢問密碼。sudo 要用終端機問密碼，stdin 不能拿來送腳本，所以改成把腳本放在命令參數裡(base64);命令列不帶密碼。沒有終端機時(例如排程),sudo 要密碼就會失敗，這台列為「收集失敗」
- `--config` 讀 `ADMIN_USER`、`SUBNET`、`NAS`、`SSH_IDENTITY`;`主機:類別` 會用 `CLASS_<類別>_ALLOW` 比對可登入群組，沒有類別的主機用 `--allow-groups`;兩個都沒給時不比對可登入群組，只看各台是否相同
- 輸出 Markdown,分三段:
  - 總表：每台一列。OS、uid≥1000 的本機帳號、管理帳號 uid/群組、`sshd -T` 對管理帳號在網段內/外的實際結果、sudo、sssd 與可登入群組、NAS 掛載、rsyslog 轉送、校時來源、exporter 埠、failed units、殘留
  - 每台都相同的項目：所有收集成功的主機值都一樣的項目，含 sshd drop-in 與管理帳號 `authorized_keys` 的 sha256
  - 偏差清單
- 列為偏差的項目:
  - 管理帳號以外、uid≥1000 的本機帳號(`--ignore-users` 可以排除廠商帳號)
  - 沒有管理帳號;網段內不是只接受 key;網段外沒有拒絕管理帳號。`AllowUsers`/`DenyUsers`/`AllowGroups`/`DenyGroups` 照 sshd 的規則比對(`*`、`?` 是萬用字元，其他字元是字面值;`帳號@位址` 比對位址),和 `admin-account.sh` 相同
  - sudoers 有 `NOPASSWD`、`Defaults !authenticate`,或指向不存在的帳號、群組(含空白的群組名照 sudoers 的 `\ `、雙引號寫法解析;`admin` 群組不存在時，Ubuntu 預設的 `%admin` 也算，和 `cleanup-orphans.sh` 一致)
  - sssd 不是 active;可登入群組和預期不同
  - 沒有掛載 NAS 資料夾，或 `/etc/fstab` 的 NAS 資料夾區塊有、但沒有掛載的資料夾(NAS 資料夾是 automount,先 `ls` 觸發再用 `findmnt -T` 檢查，和 `verify.sh` 相同);rsyslog 不是 active 或沒有轉送;沒有校時來源;給了 `--nas`(或設定檔的 `NAS`)時，轉送目標要包含 NAS、校時來源只能是 NAS;`NAS` 是名稱時，在管理用電腦上解析成 IPv4 位址，名稱和位址都算。chrony 只算已選用或可合併的來源(`^*`、`^+`),連不上(`^?`)或判定錯誤(`^x`)的不算
  - node-exporter 的 9100 沒有在聽
  - 有 failed units(確認原因、處理後才算對齊)
  - subuid/subgid 裡不存在的帳號、`/home` 裡不存在帳號的家目錄
  - 沒有 drop-in 或 `authorized_keys`;sha256 和多數主機不同(兩邊一樣多時都列出)
- 結束碼:`0` = 沒有偏差,`2` = 有偏差,`3` = 有主機連不上或收集失敗(優先於 `2`)
- 目前的限制:
  - 不讀類別的 `CLASS_<類別>_SKIP`、`SHARED=none`、`GPU`:跳過 monitor 的類別也會列出 9100 沒有在聽;GPU exporter 的埠只列在總表，不判斷
  - systemd-timesyncd 用 `timedatectl show-timesync` 的 `ServerName`,還沒連上伺服器時是空的(列為沒有校時來源),也看不到備用來源;要細查用 `verify.sh` 或 `time-sync.sh check`

## 還沒有腳本的步驟

- 網路改成 NAS 發的 IP、移除舊的固定 IP 與 Wi-Fi 連線設定：透過 SSH 改網路會斷線，而且有些設定來自 netplan 或 cloud-init,還要另外處理。目前仍手動做(先備份),腳本見 #219。
- 移除舊的本機帳號：要先確認資料搬移，並取得 owner 同意。

## 測試

```bash
onboard/test/run.sh                               # 全部
onboard/test/run.sh onboard/test/time-sync.bats   # 單一檔案
UBUNTU=22.04 onboard/test/run.sh                  # 換 Ubuntu 版本
UBUNTU=26.04 SUDO_PKG=sudo-rs onboard/test/run.sh onboard/test/lab-admin-passwd.bats   # 用 sudo-rs
onboard/test/fleet-run.sh                         # fleet.sh 的多台測試
```

測試在 docker 容器裡執行，容器沒有網路,repo 以唯讀掛載;`systemctl`、`chronyc`、`ssh` 等用假指令代替,`sshd -t`、`sshd -T` 用容器裡真的 sshd 檢查。`admin-key.bats`、`admin-password.bats` 在容器裡的 `127.0.0.1` 另外起一個真的 sshd,實際用 key 登入;`admin-password.bats` 執行期間持續記錄 `ps`,並包裝 `ssh`、`openssl`、`chpasswd` 記下參數與環境變數，確認裡面沒有明碼。`lab-admin-passwd.bats` 用假的 `ssh`(在容器裡切換成各主機對應的本機帳號執行遠端指令,也能模擬連不上、驗證失敗、保留的連線中斷),實際跑 `sudo`、`chpasswd`,密碼用 `script` 經 pty 輸入;確認失敗就停、驗證沒過或連線中斷會還原、NOPASSWD 與 `!authenticate`(sudo-rs 沒有這個設定，跳過)不改、遠端指令沒有 `sudo -n`,也確認明碼沒有出現在參數、環境變數、`ps`(每 50 ms 取樣)、檔案與輸出。

`fleet-run.sh` 起 3 台 sshd 容器當假主機(一台故意放偏差：多一個本機帳號、`NOPASSWD`、不存在的帳號、subuid 孤兒、不存在帳號的家目錄、`authorized_keys` 不同),再起一台 client 容器跑 `fleet.sh`。假主機用 `admin-account.sh` 建管理帳號,`systemctl`、`chronyc`、`ss`、`findmnt` 用假指令。網路、容器、volume、映像檔名稱都帶唯一後綴，結束時清掉，可以同時跑多份。`run.sh` 執行到 `onboard/test/fleet/hosts.bats` 時會跳過。
