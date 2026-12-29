# 新機器上線手冊

一台新機器從接上實驗室網路到可以給使用者用。一般情況照[新主機上線(一個指令)](#新主機上線一個指令)做;要逐步處理時，照這份由上往下做。每一步寫了「要做什麼」「在哪裡做」「看到什麼算成功」。腳本的細節看 [README.md](README.md) 與各腳本的 `--help`。

- 指令裡的 `<...>` 換成實際的值。實際的 IP、名稱、群組只寫在私有的設定檔與私有 repo,不寫進這個 repo。
- 指令都在 repo 根目錄執行，一律用 `bash <腳本>`,在 fish、bash 都能直接貼上。
- 密碼不要打在命令列上：腳本會在需要時自己問。

## 目錄

- [新主機上線(一個指令)](#新主機上線一個指令)
- [還沒合併的 PR](#還沒合併的-pr)
- [1. 事前準備](#1-事前準備)
  - [管理用電腦](#管理用電腦)
  - [設定檔與類別](#設定檔與類別)
  - [手邊要有的密碼](#手邊要有的密碼)
- [2. IP 與名稱](#2-ip-與名稱)
- [3. 第一次連線與網路檢查](#3-第一次連線與網路檢查)
- [4. 執行 onboard.sh](#4-執行-onboardsh)
  - [PR 都合併後:一次做完](#pr-都合併後一次做完)
  - [現在(main):分段做](#現在main分段做)
- [5. NAS 的 NFS 允許名單](#5-nas-的-nfs-允許名單)
- [6. docker、syslog、Zabbix](#6-dockersyslogzabbix)
- [7. 驗證](#7-驗證)
- [8. 移除舊的本機帳號](#8-移除舊的本機帳號)
- [9. 要記錄什麼](#9-要記錄什麼)

## 新主機上線(一個指令)

一般情況照這一節做就好:新主機接上實驗室網路、用 DHCP 拿到 IP 之後,一個指令做完 DHCP 保留、換到保留的 IP、onboard 每一步、NAS 的 NFS 允許名單、NAS 資料夾掛載和驗證。後面第 1~9 節是每一步的細節,出問題時再看。

**事前準備(只做一次)**

- 管理用電腦接在實驗室網段(和新主機在同一個網段),repo `git pull` 到最新。
- 設定檔放在 repo 上一層的 `conf/`(不進 repo):`conf/onboard.conf`(格式見 `onboard/onboard.conf.example`)、`conf/add-host.conf`(見 `network/add-host.conf.example`)。`add-host.conf` 要是 `DHCP_MODE=helper`,`NAS_USER` 是 NAS 帳號的預設值。
- NAS 上的 DHCP 小幫手已經裝好(`bash network/nas-dhcp-helper.sh status`,見 [`../network/nas-dhcp-helper.md`](../network/nas-dhcp-helper.md))。
- 新主機的 MAC(機器標籤、BIOS,或在主控台 `ip link`)。
- 新主機的實驗室網卡要是 DHCP,由 NetworkManager 或 systemd-networkd 管理(固定 IP 時會在一開始就停下,不改任何東西)。

**執行**(在 repo 根目錄;一次可以給好幾台,同一個類別):

```bash
bash onboard/new-host.sh --class <類別> --login <安裝時的帳號> --dry-run <名稱> <MAC>
bash onboard/new-host.sh --class <類別> --login <安裝時的帳號> <名稱> <MAC> [<名稱> <MAC> ...]
```

管理帳號已經建好的主機不用加 `--login`。

先用 `--dry-run` 看保留 IP、主機是不是已經在保留的 IP、NFS 允許名單(不改任何東西,不登入 NAS 網頁,也不登入主機;結束碼 `0` = 看得到的都已完成,`1` = 還有要做的)。onboard 各步有沒有做好,用它最後印出的 `--from verify` 指令確認(會登入主機、sudo 問一次)。正式執行時,先列出要做的事,回答 `y` 後依序做:

| 步驟 | 做什麼 | 會問什麼 |
|---|---|---|
| `add-host` | NAS 的 DHCP 保留與 DNS、這台電腦的 hosts 與 ssh 設定(交給 NAS 的 DHCP 小幫手) | 不問 |
| `nfs` | 所有主機的保留 IP 一次加進 NAS 的 NFS 允許名單 | **整個流程唯一一次 NAS 登入**:`NAS 帳號 [預設]: ` 直接 Enter、密碼(不顯示)、兩步驟驗證碼(會顯示)。名單裡已經有就不問 |
| `hostname`~`verify` | 每台一個 SSH 連線做完 onboard 每一步。主機還不在保留的 IP 時,從 NAS 的租約找到它現在的 IP(先核對 MAC)連進去,在 `folders` 之前讓它重新取得 IP、換到保留的 IP | 第一次連線的主機金鑰(先在主控台 `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`,指紋一樣才回答 `yes`);ssh 密碼(安裝時帳號沒有 key 時);**sudo 每台只問一次**;LDAP 查詢帳號密碼(沒給 `--bind-pw-file` 時,sudo 之後馬上問);`admin` 步驟設管理帳號的新密碼 |

`hostname`、`admin` 在 SSH 連線裡直接做(`admin` 要設密碼);之後的步驟在主機的 systemd 暫時服務 `onboard-<編號>` 裡跑,記錄在主機的 `/var/log/onboard/<編號>.log`。換 IP 或安裝時的帳號在 `uid` 步驟被登出時,SSH 連線會中斷,這是預期的:管理用電腦會用管理帳號的 key 重新連線,接著顯示主機上的記錄(前面一段會重複)和結果。

成功的樣子:最後印「全部完成:… 上線並驗證 0 個 NG」,結束碼 `0`。

**停下來時**

- 每一步都可以重複執行。照最後印出的指令(`--from <步驟>`)接著做,前面的不會再做。只有一台時,onboard 自己的訊息說從哪一步接著做,那個步驟名稱也可以直接給 `--from`;好幾台一起做時照印出的指令,否則還沒做的主機會跳過前面的步驟。`--from` 在 `admin` 之後時不會再用 `--login` 的帳號登入。
- 結束碼 `2`:步驟都做完,但驗證有 NG。只有「可以用密碼 SSH 登入的本機帳號」(安裝時建立的帳號)時是預期的,照[第 8 步](#8-移除舊的本機帳號)處理後,用印出的 `--from verify` 指令再驗證。
- 結束碼 `3`:主機還沒有 docker(onboard 不裝 docker)。停在第一個需要 docker 的步驟前:預設是 `rootless`;跳過 `rootless` 或 `CLASS_<類別>_ROOTLESS=no` 時是 `monitor`。照[第 6 步](#6-dockersyslogzabbix)裝好 docker 後,照印出的 `--from` 指令接著做。
- 「NAS 的租約找不到 … 現在的 IP」或「… 上看不到 … 的 MAC」:主機沒開機、沒接網路,或網路設定是固定 IP(要先改成 DHCP,見第 3 步)。知道它現在的 IP 時加 `--current-ip <名稱>=<IP>`。
- 「沒有換到保留的 IP」:在主控台看 `ip -4 addr` 與 `/var/log/onboard/` 的記錄,修好後照印出的 `--from` 指令接著做。systemd-networkd 的網卡會先放掉原本的 IP 再重新要,DHCP 沒回應時主機可能沒有 IPv4,SSH 連不上,只能從主控台處理。

做完還要做:Zabbix 加這台([第 6 步「Zabbix」](#zabbix))、要記錄什麼([第 9 步](#9-要記錄什麼))。

## 還沒合併的 PR

下面幾步要用的腳本還在 PR 裡，不在 main。標了 PR 編號的步驟，合併前照「合併前怎麼做」處理。PR 合併後，這張表對應的那一列就可以刪掉。

| PR | 影響哪一步 | 合併前怎麼做 |
|---|---|---|
| #242 | 第 6 步。rootless docker(`install-rootless-docker.sh`、`onboard.sh` 的 `rootless` 步驟;含 `jump` 類別的 rootless 設定) | 設定檔的類別先跳過 `docker`,再把 PR 分支的腳本帶到新機器上執行(見第 6 步) |
| #267(疊在 #242 上) | 第 6 步。docker-ce 官方套件(`docker-engine.sh`、`engine` 步驟) | 同上 |
| #245 | 第 3、7、8 步。`migrate-local-account.sh`、`cleanup-orphans.sh` | 照 [`../ldap/WORKFLOW.md`](../ldap/WORKFLOW.md) 的 1-C 手動做 |
| #80 | 第 2 步的 DNS 說明(`dns/README.md`) | 照本手冊第 2 步 |

拿 PR 分支的腳本(在 repo 根目錄執行，`<N>` 換成 PR 編號):

```bash
git fetch origin pull/<N>/head:pr-<N>
git worktree add ../pr-<N> pr-<N>
```

之後到 `../pr-<N>` 裡執行那個 PR 的腳本。用完 `git worktree remove ../pr-<N>`。

- `onboard/onboard.conf` 不進 git,新的 worktree 裡沒有這個檔。在 worktree 裡執行時，`--config` 給原本那份設定檔的**絕對路徑**。
- 不同分支的設定檔格式可能不同(例如 #267 的 `CLASS_<類別>_DOCKER` 不接受 `install`),要用的時候對照那個分支的 `onboard.conf.example`,另外複製一份來改。

## 1. 事前準備

### 管理用電腦

- 管理帳號的公鑰正本就是設定檔 `ADMIN_PUBKEY` 指的那個檔，每台的 `authorized_keys` 都以它為準。
- 有管理帳號的私鑰，而且已經載入 ssh-agent(`ssh-add -l` 看得到)。公鑰檔的位置填在設定檔的 `ADMIN_PUBKEY`,私鑰檔的位置填在 `SSH_IDENTITY`。`SSH_IDENTITY` 有值時腳本只用那把私鑰(`IdentitiesOnly=yes`),路徑錯了換成管理帳號登入就會失敗;要改用 ssh 設定的 `IdentityFile`,就把它留空。
- 有這個 repo,`git pull` 到最新的 main。
- 在實驗室網段上，直接連得到新機器(不要經過 tailscale)。
- 要準備 node-exporter 映像檔，所以電腦要有 docker(見 [README.md「步驟與腳本」](README.md#步驟與腳本))。
- 新機器要連得到 Ubuntu 的 apt 來源(`ldap`、`folders`、`syslog` 會裝 sssd、nfs-common、rsyslog 等套件);第 6 步的 docker-ce 另外要連得到 Docker 官方的 apt 來源。

### 設定檔與類別

```bash
cp onboard/onboard.conf.example onboard/onboard.conf
```

`onboard/onboard.conf` 不進 repo。之前上線過其他機器的話，沿用那份標準的設定檔;不要沿用為了某一台特別改過的(例如 `PERSONAL=none`、`SHARED=none` 或多跳過步驟的),那些值會讓 `folders` 拿掉資料夾設定、`verify` 少檢查項目。各鍵的意思見 [README.md「設定檔」](README.md#設定檔)。

選這台的類別(`--class`):

| 類別 | 用在 |
|---|---|
| `cluster` | 小主機、樹莓派等叢集節點 |
| `gpu` | GPU 伺服器 |
| `jetson` | Jetson |
| `jump` | 跳板機 |

類別決定誰能登入、誰能 sudo、要不要掛 NAS 資料夾、要不要裝 GPU exporter(見 [README.md「機器類別」](README.md#機器類別))。

`CLASS_<類別>_GPU=yes` 的類別(範例裡是 `gpu`、`jetson`)會裝 GPU exporter,要先準備好:`gpu` 要先裝好 NVIDIA 驅動(`nvidia-smi` 能用);`jetson` 要先裝好 jetson-stats,`jtop` 服務在執行。還沒準備好就先加 `--skip gpu-exporter`,之後再補做(見 [`../monitor/README.md`「GPU」](../monitor/README.md#gpu))。

合併前要注意(#242):

- main 的 `CLASS_<類別>_DOCKER` 預設是 `install`,會讓所有可登入的 LDAP 帳號直接用 rootful docker,等於有這台的 root 權限。
- 現在的標準是 rootless,所以這個類別的 `CLASS_<類別>_SKIP` 要加上 `docker`(例如 `CLASS_cluster_SKIP=docker`),docker 在第 6 步另外裝。
- `CLASS_<類別>_SKIP` 原本有值時保留原本的值，用逗號加在後面，不要整個換掉。
- `jump` 類別在範例裡是 `CLASS_jump_DOCKER=remove`(拿掉 LDAP 帳號的 docker 權限),不用跳過 `docker`。

跳板機(`jump` 類別)要注意：一般使用者也能登入，關閉 SSH 轉送要另外跑 `jump/split-routing.sh here` 和 `confirm`(`split-routing.conf` 的 `ADMIN_USER` 要填，和 onboard 相同),onboard 不會做。跑過 `here` 之後重跑 onboard 要加 `--skip admin`,下面第 6 步「重跑一次 `admin`」在跳板機上也一樣要接著跑 `here` 和 `confirm`。順序和確認方式見 [README.md「機器類別」](README.md#機器類別)。

### 手邊要有的密碼

| 密碼 | 用途 | 誰會問、在哪裡輸入 |
|---|---|---|
| 新機器安裝系統時建立的帳號 | 第一次 SSH 登入與 sudo | `onboard.sh` 執行時,ssh 與 sudo 在終端機問 |
| 管理帳號的密碼(這次新設) | 只給 sudo 與主控台登入,SSH 不接受密碼 | `admin` 步驟用 `passwd` 在終端機問兩次,之後的 sudo 也是它 |
| LDAP 查詢帳號(`SCAN_USER`) | 新機器的 sssd 查 LDAP | `ldap` 步驟當場問;或用 `--bind-pw-file <檔案>`(權限 600) |
| NAS 管理員帳號與兩步驟驗證碼 | DHCP、DNS、Zabbix 檔案(NAS 網頁);NFS 允許名單 | NAS 網頁;`nas-nfs-access.sh` 在終端機先問密碼，帳號有開兩步驟驗證時再問「請輸入兩步驟驗證碼:」 |

- 密碼檔(`--bind-pw-file`、`--nas-pw-file`、`--password-file`)只放在自己的電腦,權限 600,不要放進 repo 或任何 repo 的工作目錄。統一的存放位置還沒定(#292)。
- 不用密碼檔也可以：每個腳本都會在終端機問。

## 2. IP 與名稱

實驗室的 IP 都由 NAS 的 DHCP 發，機器自己不設固定 IP。新機器要改四個地方，私有清單是正本，最先改:

1. **私有 repo 的 IP 清單**:加一筆 `<主機名稱>`、`<MAC>`、`<IP>`。
2. **NAS 網頁的 DHCP 保留**:保留的 IP 要在 DHCP 動態位址範圍之外，而且沒有別的機器在用(範圍內的保留 IP 可能被別台拿走，NFS 允許名單是依 IP 給權限的)。NAS 不接受這個位址時停下，不要把動態範圍擴大到包含它。DHCP 伺服器 → 實驗室網段的伺服器 → 編輯 → 用戶端與保留的 IP → 新增保留(`<MAC>` → `<IP>`)→ 套用。確認網頁上的保留和私有清單一致(見 [`../dhcp/README.md`「改綁定」](../dhcp/README.md#改綁定))。
3. **NAS 上的 DNS 名稱**:File Station 用 Text Editor 開 `Container/dns/lab.hosts`,加一行:

   ```text
   <IP> <主機名稱>.<實驗室網域>
   ```

   - 存檔後約 10 秒生效，不用重啟 dns 容器。
   - 格式錯的那一行會被忽略，而且沒有任何警告，所以一定要用下面的 `dig` 查。
   - 檔案權限要讓其他人可讀。權限被改掉時，新的一行不會生效，dns 容器重新啟動後所有實驗室名稱都會查不到。
   - 確認(正查、反查都要有結果):

     ```bash
     dig +short @<NAS_IP> <主機名稱>.<實驗室網域>
     dig +short @<NAS_IP> -x <IP>
     ```

4. **管理用電腦的 ssh 設定**:在 `~/.ssh/config`(或它 `Include` 的站點檔)加一段:

   ```text
   Host <主機名稱>
       HostName <主機名稱>.<實驗室網域>
       User <管理帳號>
       IdentityFile <管理帳號的私鑰>
   ```

   電腦另外用 hosts 檔解析實驗室名稱的話，那份也要加。

新機器接上網路，重新連線或重開機，讓它拿到保留的 IP。

## 3. 第一次連線與網路檢查

1. **先手動連一次，確認主機金鑰。** 在機器前面(主控台)執行:

   ```bash
   ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
   ```

   再從管理用電腦用**等一下要給 `--host` 的同一個名稱或 IP** 連線，比對顯示的指紋一樣才回答 `yes`:

   ```bash
   ssh <安裝時的帳號>@<IP 或 ssh 設定名稱>
   ```

   - 這一步不能省：`onboard.sh` 不會幫你確認主機金鑰。
   - known_hosts 是用名稱或 IP 記的。用 IP 連過，不代表用名稱連也不會問，反過來也一樣。

2. **在新機器上確認網路**(還是剛才那個連線):

   ```bash
   ip -4 addr                         # IP 是第 2 步保留的那個
   resolvectl status                  # DNS 伺服器是 NAS(沒有 resolvectl 時看 /etc/resolv.conf)
   getent hosts <NAS 的名稱>           # 查得到 NAS
   ```

   - IP 不對：機器可能還是舊的固定 IP 設定。改成 DHCP 目前要手動做(先備份網路設定),腳本見 #219。
   - IP 對、但 DNS 不是 NAS、查不到 NAS:網路連線設定忽略了 DHCP 給的 DNS,改成使用 DHCP 的 DNS。不修的話，後面的 `ldap`、`syslog`、`folders` 都會失敗。
   - `nmcli con show` 看還有哪些連線設定：會自己發 DHCP 的共用(shared)連線、不需要的 Wi-Fi 連線，先備份再停用自動連線。這部分目前也是手動(#219)。

3. **盤點本機帳號(在 `onboard.sh` 之前)**:

   ```bash
   awk -F: '$3>=1000 && $3<60000 {print $1, $3, $7}' /etc/passwd
   who
   ```

   - `uid` 步驟會把 uid 和 NAS 撞號的本機帳號改號：先結束那個帳號所有的登入與程式(TERM,再 KILL),再改檔案擁有者。機器已經有人在用時，先通知本人存檔、停掉工作，並照 [`../ldap/WORKFLOW.md`](../ldap/WORKFLOW.md) 的 1-C 檢查排程、linger、容器，備份後再執行。
   - 有和 LDAP 帳號同名的本機帳號時，`ldap` 步驟會停下(同名的本機帳號會蓋掉 LDAP 帳號)。
     - 同一個人，要併入 LDAP:第 4 步的 `onboard.sh` 加 `--merge-to-ldap <帳號>`(分段做時，加在含 `uid`、`ldap` 的第一段)。有這個參數時 `onboard.sh` 會先做 `ldap` 再做 `uid`,所以新機器第一次執行就能併入。管理帳號不能放進名單。做完用 `id <帳號>` 確認是 LDAP 的 uid。
     - 不同人：先改名其中一邊。
   - 名稱不同的舊帳號留到第 8 步處理。

## 4. 執行 onboard.sh

`onboard.sh` 在管理用電腦執行，透過 SSH 依序做這些步驟(各步驟做什麼見 [README.md「步驟與腳本」](README.md#步驟與腳本)):

```text
hostname admin tailscale timesync uid ldapca ldap homes folders rootless docker syslog monitor gpu-exporter verify
```

- `ldapca` 只在設定檔有 `LDAP_CA` 時做(見 [README.md「設定檔」](README.md#設定檔))。
- 有 `--merge-to-ldap` 時 `ldap` 在 `uid` 前面。
- #242、#267 合併後，`docker` 前面多 `engine`、`rootless` 兩步。

先看會做什麼:

```bash
bash onboard/onboard.sh --config onboard/onboard.conf \
     --host <IP 或 ssh 設定名稱> --class <類別> --name <主機名稱> \
     --login <安裝時的帳號> --dry-run
```

執行時，依序會遇到這些提示(`--dry-run` 不會出現):

1. ssh 問安裝時帳號的密碼(那個帳號沒有 key 時)。
2. sudo 問安裝時帳號的密碼。
3. `admin` 步驟：設定管理帳號的密碼，輸入兩次。
4. 換成管理帳號之後、在新機器上執行之前，管理用電腦先問 NAS 管理員的密碼，帳號有開兩步驟驗證時再問驗證碼(設定檔有 `NAS_NFS_ADMIN`、類別要掛 NAS 資料夾、這一段要做 `folders` 時才會問;用了 `--nas-pw-file` 就不問密碼，驗證碼照問)。
5. sudo 問剛才設的管理帳號密碼。
6. `ldap` 步驟:LDAP 查詢帳號的密碼(用了 `--bind-pw-file` 就不問)。

常用參數:

| 參數 | 用途 |
|---|---|
| `--login <帳號>` | 第一次登入用的帳號。管理帳號已經建好的機器不用給 |
| `--from <步驟>`、`--until <步驟>` | 從哪一步開始、做到哪一步 |
| `--skip a,b` | 這次跳過的步驟 |
| `--bind-pw-file <檔案>` | LDAP 查詢帳號的密碼檔(600) |
| `--merge-to-ldap <帳號>` | 和 LDAP 帳號同名的本機帳號，併入 LDAP。有這個參數時 `ldap` 先做、`uid` 後做 |
| `--nas-pw-file <檔案>` | NAS 管理員的密碼檔(600),不能放在 repo 裡 |
| `--dry-run` | 只列出會做什麼 |

某一步失敗時，看訊息修好，再用 `--from <那一步>` 接著做。每一步都可以重複執行，已經正確的部分不會再改。

### PR 都合併後:一次做完

#242、#267 合併後，類別不用再跳過 `docker`,設定檔填好 `NAS_NFS_ADMIN`,一個指令做完第 4~6 步的 NFS 允許名單、docker、syslog、監控:

```bash
bash onboard/onboard.sh --config onboard/onboard.conf \
     --host <IP 或 ssh 設定名稱> --class <類別> --name <主機名稱> --login <安裝時的帳號>
```

安裝時建立的帳號還沒刪，結束碼會是 `2`(見下一節第 3 點)。之後照第 6 步的 syslog、Zabbix(GPU 機器的 rootless 另見 #265),再做第 7~9 步。

### 現在(main):分段做

docker 的 PR 還沒合併，分兩次執行，中間做第 6 步的 docker。設定檔填好 `NAS_NFS_ADMIN`,類別要跳過 `docker`(見[設定檔與類別](#設定檔與類別))。

1. 第一次，做到 `folders`(NFS 允許名單會在 `folders` 之前自動加，見[第 5 步](#5-nas-的-nfs-允許名單)):

   ```bash
   bash onboard/onboard.sh --config onboard/onboard.conf \
        --host <IP 或 ssh 設定名稱> --class <類別> --name <主機名稱> \
        --login <安裝時的帳號> --until folders
   ```

   成功的樣子：最後沒有「錯誤:」;換成管理帳號後還能繼續做(代表管理帳號的 key 登入可以用)。同名的本機帳號要併入 LDAP 時，這一段加 `--merge-to-ldap <帳號>`(見[第 3 步](#3-第一次連線與網路檢查))。

2. 做[第 6 步](#6-dockersyslogzabbix)的 docker(docker-ce 與 rootless)。`monitor` 的 node-exporter 是 docker 容器，所以 docker 要在第二次之前裝好。
3. 第二次，從 `syslog` 做到最後(不用再給 `--login`):

   ```bash
   bash onboard/onboard.sh --config onboard/onboard.conf \
        --host <IP 或 ssh 設定名稱> --class <類別> --name <主機名稱> --from syslog
   ```

   這次做 `syslog`、`monitor`、`gpu-exporter`(只有 `CLASS_<類別>_GPU=yes` 的類別)、`verify`。

   安裝時建立的帳號還沒刪，`verify` 會把它列為 `NG`,最後印「步驟都完成了，但驗證有問題」,結束碼 `2`。只有這一項時是預期的，接著做第 6 步的 syslog、Zabbix,再做第 7~9 步。

## 5. NAS 的 NFS 允許名單

要掛 NAS 資料夾的類別，`folders` 之前要先把新機器的 IP 加進 NAS 共用資料夾的 NFS 允許名單，否則掛載會失敗。不掛 NAS 資料夾的類別跳過這一步。

**由 `onboard.sh` 自動做(建議)**:設定檔填 `NAS_NFS_ADMIN=<NAS 管理員>`。遠端模式做到 `folders` 之前，會在管理用電腦執行 `ldap/nas-nfs-access.sh add`,把這次 SSH 連到的目標 IP 加進這個類別要掛的資料夾;已經在名單裡就不改。

- 會問 NAS 管理員的密碼(或用 `--nas-pw-file <檔案>`,權限 600);帳號有開兩步驟驗證時再問「請輸入兩步驟驗證碼:」,輸入驗證器 App 上的數字。驗證碼會過期，問到時再看 App;每次重跑都會再問。
- SSH 連到的 IP 不在 `SUBNET` 時停止(例如走 tailscale 或 IPv6)。
- 這一步在換成管理帳號的那一段**一開始**就做，那時 `tailscale`~`ldap` 都還沒在新機器上執行。所以第一次執行停在這裡時，修好後用 `--from tailscale --until folders` 重跑(不用 `--login`);不要照錯誤訊息用 `--from folders`,那樣會漏做 `ldap` 等步驟。
- 沒有 `NAS_NFS_ADMIN` 時不改 NAS,只印出要手動執行的指令。
- `NAS_NFS_ADMIN` 要是一個啟用中的 NAS 管理員帳號。

**手動用腳本**,在管理用電腦執行:

```bash
bash ldap/nas-nfs-access.sh list --nas <NAS_IP> --user <NAS 管理員>
bash ldap/nas-nfs-access.sh add  --nas <NAS_IP> --ip <新機器的 IP> --user <NAS 管理員> --dry-run
bash ldap/nas-nfs-access.sh add  --nas <NAS_IP> --ip <新機器的 IP> --user <NAS 管理員>
```

- 密碼用 `--password-file <檔案>`(600)或當場輸入。
- 沒加 `--dry-run`、而且有要改的資料夾時，會列出變更並問「套用到 …?[y/N]」,確認後輸入 `y`。
- 預設處理 `homes`、`lab-share`、`public-share`,別的資料夾用 `--share a,b`。`jump` 這種只掛個人資料夾的類別用 `--share homes`。
- 每個指令都會重新登入;有開兩步驟驗證時各問一次驗證碼。同一組驗證碼可能不能重複用，被拒時等 App 換下一組再輸入。
- 新的一筆照名單第一筆的選項。改之前的設定備份在 `~/.local/state/nas-nfs-access/`。

**用 NAS 網頁(腳本不能用時)**:控制台 → 共用資料夾 → 每個資料夾的「編輯權限 → NFS 主機存取」,加新機器的 IP,選項和名單上其他主機相同(讀寫、`sys`、secure、Squash 僅根使用者)。

成功的樣子:`list` 的每個資料夾都有新機器的 IP;第 4 步的 `folders` 通過。

## 6. docker、syslog、Zabbix

### docker(#267、#242)

標準是 docker 用官方的 docker-ce,一般 LDAP 帳號用自己的 rootless docker,碰不到 rootful 的 docker socket。

- **合併後**:`onboard.sh` 的 `engine`、`rootless`、`docker` 三步會做。
- **合併前**:#267(包含 #242)的分支比 main 舊，它的 `onboard.sh` 遠端執行會停在「無法登入」,所以把它的腳本帶到新機器上直接執行。在 #267 的 worktree(見[還沒合併的 PR](#還沒合併的-pr))裡:

  ```bash
  tar -cf - onboard ldap | ssh <管理帳號>@<主機名稱> 'rm -rf ~/onboard-pr267 && mkdir ~/onboard-pr267 && tar -xf - -C ~/onboard-pr267'
  ssh -t <管理帳號>@<主機名稱> 'cd ~/onboard-pr267 && sudo bash onboard/docker-engine.sh here && sudo bash ldap/install-rootless-docker.sh here && sudo bash ldap/install-docker-access.sh remove --yes'
  ```

  - 三個指令就是 #267 的 `engine`、`rootless`、`docker` 三步。每一個都可以重複執行。
  - 新機器要連得到 Docker 官方的 apt 來源(`docker-engine.sh` 要下載金鑰與套件)。那個分支 `ldap/README.md` 裡用 `--stage` 準備檔案的做法，只補 rootless 要的套件，不能代替 docker-ce 本身的安裝。
  - `jump` 類別:是否裝 rootless 照 #242 分支 `onboard.conf.example` 的 `CLASS_jump_ROOTLESS`;不裝時跳過第二個指令。
  - GPU 機器的 rootless 要另外設定(#265)。

成功的樣子(同一個暫存目錄，確認完刪掉):

```bash
ssh -t <管理帳號>@<主機名稱> 'cd ~/onboard-pr267 && sudo bash onboard/docker-engine.sh check && sudo bash ldap/install-rootless-docker.sh check'
ssh <管理帳號>@<主機名稱> 'rm -rf ~/onboard-pr267'
```

- 兩個 `check` 都沒有 NG。
- 某個 LDAP 帳號能不能用自己的 rootless docker,要等那個帳號登入過一次才能檢查(登入時才配 subuid/subgid),放在第 7 步最後。
- 標準：管理帳號在本機 docker 群組(它本來就有 sudo,docker 群組沒有多給權限)。`admin` 步驟只在 docker 群組已經存在時才把管理帳號加進去，所以 docker 裝好後，用 `--from admin --until admin` 重跑一次 `admin`,再用 `id <管理帳號>` 確認有 docker 群組。已經跑過 `jump/split-routing.sh here` 的跳板機，這一步會打開 SSH 轉送後停下，要立刻再跑 `here` 和 `confirm`(見 [README.md「機器類別」](README.md#機器類別))。

### syslog

`onboard.sh` 的 `syslog` 步驟會設定轉送。節點只把 auth/authpriv 的全部紀錄，和其他類別 warning 以上的紀錄送到 NAS(見 [`../syslog/README.md`](../syslog/README.md))。

確認方式：到 NAS 網頁的 Syslog 伺服器 → Syslog 檢視器，用主機名稱篩選，看得到 `verify` 送出的 `onboard-verify` 那一筆才算完成。也可以看 `syslog` 步驟送出的 `install-syslog:`,或管理帳號 SSH 登入、sudo 的紀錄。


### Zabbix

不裝 `monitor` 的類別(範例裡的 `jump`)跳過這一節。`monitor`(與 `CLASS_<類別>_GPU=yes` 類別的 `gpu-exporter`)裝好 exporter 後，要把這台加進 Zabbix(見 [`../monitor/zabbix/README.md`](../monitor/zabbix/README.md)「加減機器、改權限」):

1. 先備份，再改 NAS 上的 `Container/monitor/zabbix/nodes.yml`,加一筆:`targets` 是 `<IP>:9100`,`labels` 的 `host` 是主機名稱;GPU 機器另加 `gpu`(`nvidia` 或 `jetson`)。
2. 看 NAS 上的 `access`:這台的主機名稱要符合應該看得到它的那一行的正規式，不符合就改正規式，或在 `nodes.yml` 加 `access` 標籤。都不符合時，只有 Super admin 看得到。
3. Container Station → 容器 → `zabbix-setup` 的齒輪 → 啟動。跑完會自己停。

成功的樣子:`zabbix-setup` 的 log 最後一行 `setup done: <台數> hosts ...`,台數多了一台;Zabbix 網頁上這台有最新資料。

## 7. 驗證

`onboard.sh` 的 `verify` 步驟在新機器上逐項印出 `OK`/`NG`,最後從管理用電腦確認管理帳號能用 key 登入、不接受密碼登入。只重跑驗證:

```bash
bash onboard/onboard.sh --config onboard/onboard.conf \
     --host <IP 或 ssh 設定名稱> --class <類別> --name <主機名稱> --from verify
```

- 結束碼:`0` = 全部通過;`2` = 步驟都做完，但有 `NG`;其他 = 某一步失敗。
- 結束碼是 `2` 時，逐項看每一個 `NG`。舊的本機帳號還能用密碼登入時，安全檢查會列出它們，這是預期的，做完第 8 步再驗證一次;其他的 `NG` 都要先處理。
- 類別跳過 `docker` 時，`verify` 不檢查 docker,docker 以第 6 步的 `check` 為準。
- 再從管理用電腦把這台和其他機器一起比對(只讀，不改機器;見 [README.md「多台主機一致性稽核」](README.md#多台主機一致性稽核)):

  ```bash
  bash onboard/fleet.sh --config onboard/onboard.conf --hosts <主機名稱>:<類別>,<另一台>:<類別> --login <管理帳號>
  ```

  - 每一台都會用 sudo 問管理帳號的密碼。
  - 在第 8 步之前跑，舊的本機帳號會列為「多出本機帳號」;`fleet.sh` 不讀類別的 `SKIP`,不裝 `monitor` 的類別會列「9100 沒有在聽」。這兩種是預期的。第 8 步做完再跑一次，結果留下來給第 9 步記錄。
  - 結束碼 `0` = 沒有偏差,`2` = 有偏差,`3` = 有主機連不上。
  - 常見的偏差:sudoers 裡 Ubuntu 預設、指向不存在群組的 `%admin`(用 #245 的 `cleanup-orphans.sh` 清);管理帳號的 `authorized_keys` 和其他台不同(正本是管理用電腦上設定檔 `ADMIN_PUBKEY` 指的那把公鑰，`admin` 步驟只會加 key、不會拿掉多的 key,所以多出來的 key 先備份 `authorized_keys` 再手動刪掉;`admin-key.sh rotate` 只換掉手上有私鑰的舊 key,清不掉多餘的公鑰);管理帳號不在 docker 群組(見第 6 步)。

- 最後用一個可以登入這台的 LDAP 帳號實際登入:家目錄有 NAS 資料夾的連結，可以讀寫個人資料夾;能用 docker 的類別，`docker run --rm hello-world` 不用 sudo(要有映像檔)。登入後再用 #267 的 `install-rootless-docker.sh check --user <LDAP 帳號>`(帶到新機器的方式同第 6 步)確認這個帳號碰不到 rootful socket、自己的 daemon 有回應。

## 8. 移除舊的本機帳號

新機器只留管理帳號。安裝時建立的帳號，和之前有人在用的本機帳號，照下面做。

先確認(都要成立才動帳號):

- 管理帳號能用 key 登入、能 sudo。
- LDAP 帳號能登入這台。
- 舊帳號的資料要搬到哪個 LDAP 帳號、要不要刪帳號，已經問過 owner。

處理方式:

| 情況 | 怎麼做 |
|---|---|
| 和 LDAP 帳號同名、是同一個人 | `onboard.sh --merge-to-ldap <帳號>`(`ldap`、`uid` 兩步處理,第 4 步就要加),見 [`../ldap/README.md`「同名的本機帳號」](../ldap/README.md#同名的本機帳號) |
| 和 LDAP 帳號不同名 | 用 #245 的 `onboard/migrate-local-account.sh`(見下面);合併前也可以照 [`../ldap/WORKFLOW.md`](../ldap/WORKFLOW.md) 的 1-C 手動做 |
| 安裝時建立、沒有資料的帳號 | 確認家目錄沒有要留的東西後，在新機器上 `sudo userdel -r <帳號>` |

`migrate-local-account.sh`、`cleanup-orphans.sh` 沒有遠端模式，要在新機器上執行。用第 6 步的方式把 #245 worktree 的 `onboard` 資料夾帶到新機器的暫存目錄，在那裡執行:

```bash
sudo bash onboard/migrate-local-account.sh check --local <舊帳號> --ldap <LDAP 帳號>
sudo bash onboard/migrate-local-account.sh here  --local <舊帳號> --ldap <LDAP 帳號> --dry-run
sudo bash onboard/migrate-local-account.sh here  --local <舊帳號> --ldap <LDAP 帳號>
sudo bash onboard/cleanup-orphans.sh check
```

`migrate-local-account.sh` 會先備份帳號檔、用 `mv` 搬家目錄並比對搬前搬後的 sha256 清單，一致才刪帳號。

- 手動做時，動手前備份 `/etc` 的 `passwd`、`shadow`、`group`、`gshadow`、`subuid`、`subgid`。家目錄要另外複製一份備份時，先確認磁碟空間夠。
- 搬資料後比對檔案數與 sha256,一致才刪帳號。
- 還不能刪的帳號先停用:鎖密碼、設帳號到期、shell 改成 nologin。
- 刪完帳號後，留下的 sudoers、subuid/subgid 設定用 #245 的 `onboard/cleanup-orphans.sh check` 找(`here --dry-run` 再 `here` 清掉)。手動做時，檢查 `/etc/sudoers.d/`、`/etc/subuid`、`/etc/subgid` 裡已經刪掉的帳號，sudoers 改完跑 `sudo visudo -c`。
- 最後用 `--from verify` 再驗證一次，結束碼要是 `0`;再跑一次 `fleet.sh`。

## 9. 要記錄什麼

每台上線都要留紀錄。公開的 issue 只寫摘要，細節放私有 repo。

- **公開 issue(nas_setup)**:這台的類別、做了哪些步驟、驗證結果、還沒做的事。不寫 IP、MAC、主機名稱、帳號、群組名稱、密碼。
- **私有 repo**:
  - IP 清單、DHCP 保留、`lab.hosts` 的那一行(三處要一致)。
  - 用的設定檔類別與例外(例如跳過的步驟)。
  - 改了什麼、備份在哪裡(NAS 的 NFS 設定備份、`nodes.yml` 的備份、主機上的備份目錄)。
  - 舊帳號的處理：搬到哪個 LDAP 帳號、owner 什麼時候同意刪除。
  - `verify`、`fleet.sh` 的結果。
- **只留在自己電腦**:可以被利用的弱點細節(例如上線時發現的設定漏洞)。issue 只寫「已處理」這類摘要。
