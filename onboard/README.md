# onboard:新機器上線

新機器加入實驗室時要做的每一步，都有一支可以單獨執行、可以重複執行的腳本。`onboard.sh` 從管理用電腦一個指令依序做完全部步驟，最後印出驗證結果。

## 目錄

- [步驟與腳本](#步驟與腳本)
- [一鍵上線](#一鍵上線)
- [設定檔](#設定檔)
- [機器類別](#機器類別)
- [轉換已經上線的機器](#轉換已經上線的機器)
- [單獨執行某一步](#單獨執行某一步)
- [驗證](#驗證)
- [還沒有腳本的步驟](#還沒有腳本的步驟)
- [測試](#測試)

## 步驟與腳本

`onboard.sh` 依照下表的順序執行。每一步失敗就停下，修好後用 `--from <步驟>` 接著做。

| 步驟 | 做什麼 | 腳本 |
|---|---|---|
| `hostname` | 主機名稱、`/etc/hosts` 的 `127.0.1.1`;有 cloud-init 時避免重開機被改回 | [`hostname.sh`](hostname.sh) |
| `admin` | 本機管理帳號：只能用 key、只接受實驗室網段，有 sudo | [`admin-account.sh`](admin-account.sh) |
| `tailscale` | 移除 tailscale(沒裝就跳過) | [`remove-tailscale.sh`](remove-tailscale.sh) |
| `timesync` | 只向 NAS 校時(chrony 或 systemd-timesyncd) | [`time-sync.sh`](time-sync.sh) |
| `uid` | 本機帳號改號、`UID_MIN`/`GID_MIN` 5000 | [`../ldap/fix-local-uid.sh`](../ldap/fix-local-uid.sh) |
| `ldap` | LDAP 登入(sssd)、可登入與可 sudo 的群組 | [`../ldap/install-sssd-ldap.sh`](../ldap/install-sssd-ldap.sh) |
| `folders` | NAS 資料夾 | [`../ldap/install-nas-folders.sh`](../ldap/install-nas-folders.sh) |
| `engine` | 用 Docker 官方 apt 來源(download.docker.com)安裝 docker-ce、docker-ce-cli、containerd.io、buildx、compose、docker-ce-rootless-extras;原本是 Ubuntu `docker.io` 時同一次 apt 交易換掉(不 purge,`/var/lib/docker` 保留,docker 重啟一次)。金鑰指紋不符就停 | [`docker-engine.sh`](docker-engine.sh) |
| `rootless` | LDAP 帳號用自己的 rootless docker(`CLASS_<類別>_ROOTLESS=no` 時移除設定) | [`../ldap/install-rootless-docker.sh`](../ldap/install-rootless-docker.sh) |
| `docker` | 拿掉 rootful docker socket 上 LDAP 群組的 ACL(只留本機 docker 群組);排在 `rootless` 後面,rootless 裝失敗時不會先把 docker 拿走 | [`../ldap/install-docker-access.sh`](../ldap/install-docker-access.sh) `remove` |
| `syslog` | 紀錄送到 NAS、時區 | [`../syslog/install-syslog.sh`](../syslog/install-syslog.sh) |
| `monitor` | node-exporter(docker 容器，埠 9100) | [`../monitor/client/install-node-exporter.sh`](../monitor/client/install-node-exporter.sh) |
| `gpu-exporter` | GPU exporter(NVIDIA 9835、Jetson 9101),只有 `CLASS_<類別>_GPU=yes` 的類別 | [`../monitor/client/install-gpu-exporter.sh`](../monitor/client/install-gpu-exporter.sh) |
| `verify` | 檢查上面每一項，加上安全檢查 | [`verify.sh`](verify.sh) |

`timesync` 排在 `syslog` 前面，送到 NAS 的紀錄時間才會正確。

實驗室沒有對外網路時，目標機器下載不到東西，所以 `monitor`、`gpu-exporter` 要的檔案在管理用電腦上準備，再跟腳本一起複製過去:

- `monitor`:電腦端依目標機器的架構 `docker pull --platform` 固定版本的 node-exporter 映像檔，存成 `node-exporter.tar`;目標機器先 `docker load`,確認載入的映像檔架構和這台相同，再執行 `install-node-exporter.sh here`(它用 tag 比對，載入的映像檔可以直接用)。電腦端要有 docker;pull 改到電腦上原本就有的同一個 tag 時,save 之後會把 tag 改回原本的映像檔。
- `rootless`:`engine` 步驟裝好官方的 `docker-ce-rootless-extras` 後不用準備。`engine` 跳過、又連不到 docker.com 的 docker-ce 機器,要把和 docker-ce 同版本的 `docker-ce-rootless-extras_*.deb` 放在 `--stage DIR` 的 `rootless/` 底下(here 模式;遠端模式也可以給 `--stage DIR`,只會把 `DIR/rootless` 帶到目標機器),見 [`../ldap/README.md`](../ldap/README.md#install-rootless-docker)。
- `gpu-exporter`:電腦端用 `install-gpu-exporter.sh` 裡固定的版本與 sha256 下載並比對檔案，目標機器用 `here --src` 安裝。目標機器沒有 NVIDIA GPU 時停止。

### 升級 Docker (`engine`)

`here` 不升級已裝的套件。`sudo bash onboard/docker-engine.sh upgrade` 依現有 apt 來源與優先順序，把已裝的 Docker 套件和 NVIDIA Container Toolkit 升到最新可用版本。升級期間 rootful Docker 可能會重啟一次。

待升級的套件若已用 `apt-mark hold` 鎖定，升級會停止，請先用 `apt-mark showhold` 檢查。

若 containerd.io 版本變更，列出的 rootless Docker 使用者請在工作可中斷時各自執行 `systemctl --user restart docker`。重啟前可能因 containerd shim 版本不相容而無法啟動新容器。重啟會停止該使用者正在執行的容器。

若廠商的 Docker 套件來源優先順序較高(如 NVIDIA DGX OS 為 600),依序做：先建立 `/etc/apt/preferences.d/docker-official`(只指定下面六個套件),再執行 `here`(寫入官方來源、補裝缺的套件),最後執行 `upgrade`:

```text
Package: docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras
Pin: origin download.docker.com
Pin-Priority: 700
```

Jetson 的 toolkit 要沿用 JetPack 來源，改用 NVIDIA 的 toolkit 來源會移除 `nvidia-jetpack`。

## 一鍵上線

先做:

1. NAS 網頁:DHCP 保留位址、DNS 名稱、`homes`/`share` 的 NFS 主機存取加上新機器。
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
- 密碼都不放在命令列:SSH 與 sudo 的密碼由它們自己問;LDAP 查詢帳號的密碼在 `ldap` 那一步當場輸入，或用 `--bind-pw-file <檔案>`(權限 600)。
- 腳本複製到目標機器的暫存目錄執行，結束時刪除。不會複製 `onboard.conf` 以外的私有檔(`*.pw`、備份檔);密碼檔只送到要做 `ldap` 的那一段，權限要是 600。
- 這次 SSH 連線如果是走 tailscale(`100.64.0.0/10`、`fd7a:115c:a1e0::/48` 或 `tailscale0` 網卡),而且要做 `tailscale` 這一步，直接停止：移除 tailscale 時會斷線。請從實驗室網段直接連，或加 `--skip tailscale`。不做這一步時只顯示警告。
- 先看會做什麼:加 `--dry-run`。

常用參數:

| 參數 | 用途 |
|---|---|
| `--skip a,b` | 跳過步驟(可以給多次，會合併) |
| `--from <步驟>` | 從這一步開始 |
| `--until <步驟>` | 做到這一步為止 |
| `--merge-to-ldap <帳號>` | 和 LDAP 帳號同名的本機帳號併入 LDAP(交給 `uid`、`ldap` 兩步) |

## 設定檔

格式是每行 `KEY=值`,值不能有引號、`$`、`;`。範例:[`onboard.conf.example`](onboard.conf.example)。

| 鍵 | 用途 |
|---|---|
| `NAS` | NAS 的名稱或 IP(LDAP、NFS、校時、syslog) |
| `LDAP_DOMAIN` | LDAP 網域 |
| `SCAN_USER` | LDAP 查詢帳號,預設 `ldap-reader` |
| `TLS_REQCERT` | 交給 `install-sssd-ldap.sh --tls-reqcert` |
| `SUBNET` | 實驗室網段，管理帳號只接受這個網段的 SSH |
| `ADMIN_USER`、`ADMIN_UID` | 本機管理帳號與 UID(5000 以上，沒給就用第一個沒被用的) |
| `ADMIN_PUBKEY` | 管理員的公鑰檔(管理用電腦上的路徑) |
| `SSH_IDENTITY` | 登入用的私鑰(可省略，用 ssh 設定) |
| `TIMEZONE` | 時區，預設 `Asia/Taipei` |
| `PERSONAL`、`SHARED` | NAS 資料夾,`none` = 不掛;兩個都是 `none` 時不安裝，原本有設定就移除 |
| `SKIP` | 所有機器都跳過的步驟 |
| `LDAP_CHECK_USER` | 驗證時用來查詢的 LDAP 帳號(可省略) |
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

範例設定檔有四個類別:

| 類別 | 用途 | 可登入 | docker | NAS 資料夾 | 監控 |
|---|---|---|---|---|---|
| `cluster` | 小主機、樹莓派等叢集節點 | 管理者與一般使用者 | LDAP 帳號用 rootless | 個人、共用 | node-exporter |
| `gpu` | GPU 伺服器 | 管理者與 GPU 使用者 | LDAP 帳號用 rootless(還不能用 `--gpus`) | 個人、共用 | node-exporter、GPU exporter |
| `jetson` | Jetson | 管理者與一般使用者 | LDAP 帳號用 rootless(還不能用 `--gpus`) | 個人、共用 | node-exporter、GPU exporter |
| `jump` | 跳板機 | 只有管理者 | LDAP 帳號不能用 docker(不裝 rootless) | 只有個人 | 不裝 |

`jump` 類別不動防火牆;腳本裡沒有任何一步會改防火牆。

## 轉換已經上線的機器

每一步都可以重複執行，已經正確的部分不會再改。所以改類別或改設定後，對同一台再跑一次就會套用:

```bash
bash onboard/onboard.sh --config onboard/onboard.conf --host <跳板機> --class jump --name <主機名稱>
```

- `ldap`:用新的群組重新設定 sssd,不在 `CLASS_jump_ALLOW` 的人之後不能登入。
- `docker`:一律執行 `install-docker-access.sh remove`,拿掉 socket 上所有額外的 ACL(沒有 drop-in 也檢查),已經乾淨就不做。
- `rootless`:`CLASS_jump_ROOTLESS=no` 而這台有 rootless 設定時執行 `install-rootless-docker.sh remove`;使用者的資料保留。
- `folders`:`install-nas-folders.sh` 重跑時會保留原本的資料夾，所以 `CLASS_jump_SHARED=none` 而這台原本有共用資料夾時，先執行 `remove-nas-folders.sh here` 拿掉全部 NAS 資料夾設定，再只裝個人資料夾。NAS 上的資料不受影響。
- 只想套用部分步驟時用 `--from`、`--until`、`--skip`,例如 `--from ldap --until docker`。

## 單獨執行某一步

每支腳本都可以在目標機器上單獨執行:`here` 設定這一台,`check` 唯讀檢查,`--dry-run` 只顯示會做什麼。

備份與還原的範圍:

- 改檔前留 `*.bak-<日期>`(同一天只留第一次的版本),要手動還原時用它。
- 只有 `admin-account.sh` 在 `sshd -t` 失敗時會自動還原，而且只還原 sshd drop-in,還原成這次執行前的內容。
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

`admin-account.sh`:

- sshd 設定寫在 `/etc/ssh/sshd_config.d/50-<帳號>.conf`,`sshd -t` 檢查失敗時還原，不重新載入 sshd。
- 寫入後用 `sshd -T` 確認：網段內只能用 key、網段外被拒絕、其他帳號的設定沒有改變。
- `sshd_config` 沒有 `Include /etc/ssh/sshd_config.d/*.conf` 時停止(drop-in 不會生效，帳號會變成能用密碼登入)。

`time-sync.sh`:

- chrony:`sources.d/nas.sources` 只有 NAS 一行，其他 `*.sources` 改名停用;`chrony.conf` 裡的 `pool`/`server`/`peer` 與 DHCP 來源目錄停用。`chrony.conf` 沒有讀 `sources.d` 時停止。
- chrony 也會檢查 `confdir` 裡的設定檔。
- systemd-timesyncd:寫入排序在最後的 `zz-nas.conf`。`NTP=` 會把各設定檔的來源累加起來，所以先寫空值清掉，再設成 NAS;`FallbackNTP=` 也一樣，而且設成 NAS(舊版 systemd 的空白值清不掉內建來源)。

## 驗證

`verify` 這一步(或單獨執行 `verify.sh here`)逐項印出 `OK`/`NG`,有 `NG` 時結束碼非零:

- 主機名稱、管理帳號(含 `AllowUsers`/`AllowGroups`/`DenyUsers`/`DenyGroups` 不會擋到它;比對和 sshd 一樣分大小寫,`帳號@位址` 會比對網段內的位址)、tailscale 已移除
- 校時來源只有 NAS(timesyncd 會檢查實際生效的來源、備用來源、DHCP 給的來源)
- sssd 執行中、LDAP 網域沒有離線、可登入群組和類別的設定完全相同、查得到第一個可登入群組
- NAS 資料夾都已掛載;類別不掛共用資料夾時，確認沒有共用資料夾的設定
- docker:rootful socket 沒有 LDAP 群組的 ACL;rootless 用 `install-rootless-docker.sh check` 檢查(有 `LDAP_CHECK_USER` 時也確認該帳號碰不到 rootful socket、自己的 daemon 有回應),`--rootless no` 的類別確認沒有 rootless 設定
- syslog 送出一筆 `onboard-verify` 的測試訊息(要到 NAS 確認收到)
- node-exporter 的 9100、GPU exporter 的 9835(Jetson 9101)有回應
- 安全檢查(`verify.sh audit`):
  - 有密碼、而且 SSH 接受密碼登入的本機帳號
  - 網段內或網段外的連線也算，只要接受密碼就列出
  - sudoers(`/etc/sudoers` 與它 include 的檔案，含有引號的路徑)裡不存在或不是管理用的帳號、群組;`User_Alias` 會展開，別名裡的 `!名稱` 是排除，不算授權
  - `NOPASSWD`、`Defaults !authenticate`

遠端執行時，最後再從管理用電腦確認管理帳號能用 key 登入、不接受密碼。

`onboard.sh` 的結束碼:`0` = 完成且驗證通過,`2` = 步驟都完成但驗證有問題,其他 = 某一步失敗。舊的本機帳號還沒移除的機器，安全檢查會列出它們，這是預期的結果，移除舊帳號後再用 `--from verify` 重新驗證。

## 還沒有腳本的步驟

- 網路改成 NAS 發的 IP、移除舊的固定 IP 與 Wi-Fi 連線設定：透過 SSH 改網路會斷線，而且有些設定來自 netplan 或 cloud-init,還要另外處理。目前仍手動做(先備份),腳本見 #219。
- 移除舊的本機帳號：要先確認資料搬移，並取得 owner 同意。

## 測試

```bash
onboard/test/run.sh                               # 全部
onboard/test/run.sh onboard/test/time-sync.bats   # 單一檔案
UBUNTU=22.04 onboard/test/run.sh                  # 換 Ubuntu 版本
```

測試在 docker 容器裡執行，容器沒有網路,repo 以唯讀掛載;`systemctl`、`chronyc`、`ssh` 等用假指令代替,`sshd -t`、`sshd -T` 用容器裡真的 sshd 檢查。
