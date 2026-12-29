# onboard:新機器上線

新機器加入實驗室時要做的每一步，都有一支可以單獨執行、可以重複執行的腳本。`onboard.sh` 從管理用電腦一個指令依序做完全部步驟，最後印出驗證結果。

從頭到尾的操作順序(IP 與名稱、NFS 允許名單、docker、Zabbix、舊帳號、紀錄)看 [新機器上線手冊](RUNBOOK.md)。

## 目錄

- [新機器上線手冊](RUNBOOK.md)
- [步驟與腳本](#步驟與腳本)
- [一鍵上線](#一鍵上線)
- [設定檔](#設定檔)
- [機器類別](#機器類別)
- [轉換已經上線的機器](#轉換已經上線的機器)
- [單獨執行某一步](#單獨執行某一步)
- [舊的本機帳號與孤兒設定](#舊的本機帳號與孤兒設定)
- [LDAP 帳號加入群組](#ldap-帳號加入群組)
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
| `folders` | NAS 資料夾;遠端模式先在管理用電腦把目標 IP 加進 NAS 的 NFS 允許名單 | [`../ldap/nas-nfs-access.sh`](../ldap/nas-nfs-access.sh)、[`../ldap/install-nas-folders.sh`](../ldap/install-nas-folders.sh) |
| `docker` | LDAP 帳號能不能用 docker(依類別安裝或移除) | [`../ldap/install-docker-access.sh`](../ldap/install-docker-access.sh) |
| `syslog` | 紀錄送到 NAS、時區 | [`../syslog/install-syslog.sh`](../syslog/install-syslog.sh) |
| `monitor` | node-exporter(docker 容器，埠 9100) | [`../monitor/client/install-node-exporter.sh`](../monitor/client/install-node-exporter.sh) |
| `gpu-exporter` | GPU exporter(NVIDIA 9835、Jetson 9101),只有 `CLASS_<類別>_GPU=yes` 的類別 | [`../monitor/client/install-gpu-exporter.sh`](../monitor/client/install-gpu-exporter.sh) |
| `verify` | 檢查上面每一項，加上安全檢查 | [`verify.sh`](verify.sh) |

`timesync` 排在 `syslog` 前面，送到 NAS 的紀錄時間才會正確。

有 `--merge-to-ldap` 時 `ldap` 改在 `uid` 前面做(見[常用參數](#一鍵上線))。

實驗室沒有對外網路時，目標機器下載不到東西，所以 `monitor`、`gpu-exporter` 要的檔案在管理用電腦上準備，再跟腳本一起複製過去:

- `monitor`:電腦端依目標機器的架構 `docker pull --platform` 固定版本的 node-exporter 映像檔，存成 `node-exporter.tar`;目標機器先 `docker load`,確認載入的映像檔架構和這台相同，再執行 `install-node-exporter.sh here`(它用 tag 比對，載入的映像檔可以直接用)。電腦端要有 docker;pull 改到電腦上原本就有的同一個 tag 時,save 之後會把 tag 改回原本的映像檔。
- `gpu-exporter`:電腦端用 `install-gpu-exporter.sh` 裡固定的版本與 sha256 下載並比對檔案，目標機器用 `here --src` 安裝。目標機器沒有 NVIDIA GPU 時停止。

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
| `CLASS_<類別>_DOCKER` | `install`(預設)、`remove`、`skip` |
| `CLASS_<類別>_PERSONAL`、`CLASS_<類別>_SHARED` | 覆蓋全域的資料夾設定 |
| `CLASS_<類別>_SKIP` | 這個類別跳過的步驟 |
| `CLASS_<類別>_GPU` | `yes` = 裝 GPU exporter |

範例設定檔有四個類別:

| 類別 | 用途 | 可登入 | docker | NAS 資料夾 | 監控 |
|---|---|---|---|---|---|
| `cluster` | 小主機、樹莓派等叢集節點 | 管理者與一般使用者 | LDAP 帳號可用 | 個人、共用 | node-exporter |
| `gpu` | GPU 伺服器 | 管理者與 GPU 使用者 | LDAP 帳號可用 | 個人、共用 | node-exporter、GPU exporter |
| `jetson` | Jetson | 管理者、GPU 使用者與 Jetson 使用者 | LDAP 帳號可用 | 個人、共用 | node-exporter、GPU exporter |
| `jump` | 跳板機 | 只有管理者 | 移除 LDAP 帳號的 docker 權限 | 只有個人 | 不裝 |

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

- `ldap`:用新的群組重新設定 sssd,不在 `CLASS_jump_ALLOW` 的人之後不能登入。
- `docker`:`CLASS_jump_DOCKER=remove` 時，有 docker 權限設定就移除，沒有就不做。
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

管理帳號建立之後的三個維護動作，各有一支腳本。範例裡的 `old-admin`、`admin-user`、`host-a` 換成實際的值。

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

## 舊的本機帳號與孤兒設定

機器在裝 LDAP 之前已經有人用本機帳號時,照 [`../ldap/WORKFLOW.md`](../ldap/WORKFLOW.md) 的「1-C」處理。名稱和 LDAP 帳號不同的本機帳號(1-C 第 2~4 步)用 [`migrate-local-account.sh`](migrate-local-account.sh);刪掉帳號後留下的設定用 [`cleanup-orphans.sh`](cleanup-orphans.sh)。

```bash
sudo bash onboard/migrate-local-account.sh check --local old-admin --ldap alice
sudo bash onboard/migrate-local-account.sh here  --local old-admin --ldap alice [--dry-run]
sudo bash onboard/migrate-local-account.sh here  --local old-admin --ldap alice --delete
sudo bash onboard/cleanup-orphans.sh check
sudo bash onboard/cleanup-orphans.sh here [--dry-run]
```

`migrate-local-account.sh`:

- 先檢查,有下列任何一項就停下,什麼都不改:舊帳號 uid < 1000(系統帳號)、LDAP 帳號查不到、舊帳號有執行中的程序、crontab、linger、`~/.config/systemd/user` 底下有 unit、目的地 `~<LDAP 帳號>/from-<舊帳號>/` 已存在、舊家目錄不在 `/home/<帳號>` 這一層、和其他帳號共用、本身是掛載點或底下有掛載點、和目的地不在同一個檔案系統(`mv` 會變成複製再刪除,中途失敗兩邊各剩一半;這種情況請手動複製)。程序、排程、linger、使用者服務要先和本人確認處理,搬走後它們會壞掉而且沒有錯誤訊息。
- 動手前把 `passwd`、`shadow`、`group`、`gshadow`、`subuid`、`subgid` 備份到 `/root/backup-<日期>/`(同一天第一次的版本叫原檔名,每次另外留 `*.before-<舊帳號>`)。
- LDAP 帳號在這台還沒有家目錄就先建立(0750,內容來自 `/etc/skel`)。
- 整個家目錄(含點檔)用 `mv` 搬過去,搬前搬後各做一份清單:每個檔案的 sha256、每個 symlink 的目標、檔案數、目錄數、symlink 數、位元組。清單放在備份目錄。
- 兩份清單不一致就停下,**不刪帳號**,資料留在目的地,用清單比對哪裡不同後手動處理。
- 一致才 `chown -R -h` 成 LDAP 帳號,並鎖定本機帳號(鎖密碼、帳號設為到期、shell 改 `/usr/sbin/nologin`;到期讓 PAM 拒絕 key 登入與連接埠轉送),在 LDAP 帳號家目錄留 `HANDOVER-from-<舊帳號>.md`。**預設不刪帳號**:刪除舊帳號要 owner 明確同意。
- 刪除要另外加 `--delete`:腳本先顯示帳號(`/etc/passwd` 那行、群組)和搬移結果(資料位置、搬移前後的清單摘要),要在終端機上親自輸入舊帳號名稱(不接受管線或檔案輸入)才 `userdel`(不加 `-r`)、刪同名群組、刪 `subuid`/`subgid` 的行(以 uid 數字寫的行,只在這個數字沒有其他帳號用時才刪)。輸入不對或沒有輸入就只鎖定,結束碼非零。可以先只鎖定,取得同意後再用 `--delete` 重跑;這時 LDAP 帳號如果已經改過 `from-<舊帳號>/`,會先列出和搬移時清單的差異(這時不再 `chown`,保留後來新增檔案的擁有者),再問確認。
- 家目錄以外屬於舊帳號的檔案、容器不處理,照 1-C 第 2 步先查。
- `--ldap` 只用 sss 查(`getent -s sss`),`/etc/passwd` 有同名帳號或 uid 小於 1000 時停下。舊家目錄的擁有者不是舊帳號、LDAP 帳號的家目錄不在 `/home/<帳號>` 或是 symlink 時也停下。
- 交接說明的位置已經有檔案或 symlink 時,只有內容開頭和備份目錄裡這支腳本寫的版本相同才附加刪除紀錄,其他情況不寫也不附加,內容留在備份目錄。
- 確認只檢查 stdin 是終端機,擋得住管線和檔案輸入,擋不住刻意用偽終端機自動輸入。
- 中途失敗時重跑會接著做:家目錄已經搬走、帳號還在(或只鎖定)時,先確認目的地和上次的清單一致才繼續;帳號已經刪了時,加 `--delete` 才補做剩下的群組、subuid/subgid、交接說明(沒有加只提示)。
- 做完再跑一次會顯示已經處理過。

`cleanup-orphans.sh`:

- `/etc/sudoers` 和 `/etc/sudoers.d/*` 裡第一個欄位是不存在的帳號或 `%群組` 的規則行(例如 `admin` 群組不存在時,Ubuntu 預設的 `%admin`)。名稱照 sudoers 的規則解析反斜線跳脫和雙引號(例如含空白的群組名)。多個名稱的清單只拿掉不存在的名稱,全部不存在才刪整行。無法解析的行、含 `!` 的清單、`Defaults`、別名、`#include` 不動;註解不算續行。
- 改完跑 `visudo -c`,失敗就印出它的訊息並全部還原。sudoers.d 檔只剩註解時整檔移到備份目錄(`#include`、`#includedir` 不算註解)。檔案先寫到同一個目錄的暫存檔再換上,寫入失敗時原檔不變。symlink 的檔案不檢查也不動,另外列出。
- `/etc/subuid`、`/etc/subgid` 裡不存在帳號的行。
- 檔名含 `.` 或結尾是 `~` 的 sudoers.d 檔 sudo 不會載入,分開列出,不動、不影響結束碼。
- 原檔備份在 `/root/backup-<日期>/`(同一天已經有的話加上時間)。這兩支腳本的備份都不是 `*.bak-<日期>`:sudoers.d 裡的備份檔會被當成「不會載入的檔案」。
- 這台用 sss 查帳號時,要 sssd 在跑而且 `sssctl domain-status -o` 每個網域都是 Online 才刪;不能確認(sssd 沒在跑、網域離線、沒有 `sssctl`)就只列出、不刪,結束碼非零。LDAP 離線時帳號、群組查不到,會被誤判成孤兒。
- `check` 有發現時結束碼非零。

## LDAP 帳號加入群組

LDAP 帳號的群組(可登入、可 sudo 等)只在 NAS 網頁改,由 NAS 管理者自己操作,腳本不改 NAS。

1. NAS 網頁:控制台 → 應用服務 → LDAP 伺服器 → 使用者(或群組),編輯該帳號所屬的群組,套用。
2. 在節點上確認(sssd 有快取,先清掉這個帳號的快取):
   ```bash
   sudo sss_cache -u <帳號>
   getent group <群組>    # 成員裡有這個帳號
   id <帳號>              # 群組清單裡有這個群組
   ```
3. 已經登入的 session 不會拿到新群組,本人要重新登入;sudo 權限也是下次登入生效。

為什麼不用 `ldapmodify` 從節點或管理用電腦改:

- repo 裡的腳本只用 `ldapsearch` 讀 LDAP,用的是查詢帳號。查詢帳號的密碼存在每台節點上,所以腳本拒絕用屬於任何群組的帳號當查詢帳號,它沒有、也不該有寫入權限。repo 裡沒有任何可以寫入 LDAP 的帳號或設定。
- NAS 的 LDAP 是否接受外部用 `ldapmodify` 寫入、要用哪個管理 DN:**未確認**(repo 沒有紀錄)。
- 在網頁以外改的資料,NAS 網頁是否顯示一致、會不會被 NAS 覆蓋:**未確認**。

要改用 `ldapmodify` 之前要先確認:

- NAS 的 LDAP 管理 DN 與它的權限,能不能另外建一個只能改群組成員的帳號。
- 從節點網段連 636 用管理 DN bind 後,能不能改群組(節點用 `ldap_schema = rfc2307`,成員是群組的 `memberUid`)。
- 用 `ldapmodify` 改完,NAS 網頁的使用者、群組畫面是否一致,NAS 的 LDAP 備份/還原是否包含這些修改。
- 管理 DN 的密碼放在哪裡、誰能用(不能放進 repo,也不能放在節點上)。

## 驗證

`verify` 這一步(或單獨執行 `verify.sh here`)逐項印出 `OK`/`NG`,有 `NG` 時結束碼非零:

- 主機名稱、管理帳號(含 `AllowUsers`/`AllowGroups`/`DenyUsers`/`DenyGroups` 不會擋到它;比對和 sshd 一樣分大小寫,`帳號@位址` 會比對網段內的位址)、tailscale 已移除
- 校時來源只有 NAS(timesyncd 會檢查實際生效的來源、備用來源、DHCP 給的來源)
- sssd 執行中、LDAP 網域沒有離線、可登入群組和類別的設定完全相同、查得到第一個可登入群組
- NAS 資料夾都已掛載;類別不掛共用資料夾時，確認沒有共用資料夾的設定
- docker 權限符合類別
- syslog 送出一筆 `onboard-verify` 的測試訊息(用 `auth.notice`,在轉送到 NAS 的範圍內;要到 NAS 確認收到)
- node-exporter 的 9100、GPU exporter 的 9835(Jetson 9101)有回應
- 安全檢查(`verify.sh audit`):
  - 有密碼、而且 SSH 接受密碼登入的本機帳號
  - 網段內或網段外的連線也算，只要接受密碼就列出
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
- 移除舊的本機帳號：要先確認資料搬移，並取得 owner 同意。檢查、搬移、刪除用 [`migrate-local-account.sh`](migrate-local-account.sh)(見[舊的本機帳號與孤兒設定](#舊的本機帳號與孤兒設定)),但要不要刪、搬到哪個 LDAP 帳號由人決定,所以不放進 `onboard.sh`。

## 測試

```bash
onboard/test/run.sh                               # 全部
onboard/test/run.sh onboard/test/time-sync.bats   # 單一檔案
UBUNTU=22.04 onboard/test/run.sh                  # 換 Ubuntu 版本
onboard/test/fleet-run.sh                         # fleet.sh 的多台測試
```

測試在 docker 容器裡執行，容器沒有網路,repo 以唯讀掛載;`systemctl`、`chronyc`、`ssh` 等用假指令代替,`sshd -t`、`sshd -T` 用容器裡真的 sshd 檢查。`admin-key.bats`、`admin-password.bats` 在容器裡的 `127.0.0.1` 另外起一個真的 sshd,實際用 key 登入;`admin-password.bats` 執行期間持續記錄 `ps`,並包裝 `ssh`、`openssl`、`chpasswd` 記下參數與環境變數，確認裡面沒有明碼。

`fleet-run.sh` 起 3 台 sshd 容器當假主機(一台故意放偏差：多一個本機帳號、`NOPASSWD`、不存在的帳號、subuid 孤兒、不存在帳號的家目錄、`authorized_keys` 不同),再起一台 client 容器跑 `fleet.sh`。假主機用 `admin-account.sh` 建管理帳號,`systemctl`、`chronyc`、`ss`、`findmnt` 用假指令。網路、容器、volume、映像檔名稱都帶唯一後綴，結束時清掉，可以同時跑多份。`run.sh` 執行到 `onboard/test/fleet/hosts.bats` 時會跳過。
