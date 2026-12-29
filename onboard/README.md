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
- [驗證](#驗證)
  - [多台主機一致性稽核](#多台主機一致性稽核)
- [依 CSV 對齊登入與 sudo 權限](#依-csv-對齊登入與-sudo-權限)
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
| `folders` | NAS 資料夾;遠端模式先在管理用電腦把目標 IP 加進 NAS 的 NFS 允許名單 | [`../ldap/nas-nfs-access.sh`](../ldap/nas-nfs-access.sh)、[`../ldap/install-nas-folders.sh`](../ldap/install-nas-folders.sh) |
| `docker` | LDAP 帳號能不能用 docker(依類別安裝或移除) | [`../ldap/install-docker-access.sh`](../ldap/install-docker-access.sh) |
| `syslog` | 紀錄送到 NAS、時區 | [`../syslog/install-syslog.sh`](../syslog/install-syslog.sh) |
| `monitor` | node-exporter(docker 容器，埠 9100) | [`../monitor/client/install-node-exporter.sh`](../monitor/client/install-node-exporter.sh) |
| `gpu-exporter` | GPU exporter(NVIDIA 9835、Jetson 9101),只有 `CLASS_<類別>_GPU=yes` 的類別 | [`../monitor/client/install-gpu-exporter.sh`](../monitor/client/install-gpu-exporter.sh) |
| `verify` | 檢查上面每一項，加上安全檢查 | [`verify.sh`](verify.sh) |

`timesync` 排在 `syslog` 前面，送到 NAS 的紀錄時間才會正確。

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
| `--merge-to-ldap <帳號>` | 和 LDAP 帳號同名的本機帳號併入 LDAP(交給 `uid`、`ldap` 兩步) |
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
## 依 CSV 對齊登入與 sudo 權限

`access-sync.sh` 以一份主機權限表(Notion 資料庫匯出的 CSV)為準，比對每台「誰可以登入、誰可以 sudo」,有偏差時改成和表一樣。表裡寫的是角色，角色對應到哪些 LDAP 群組寫在另一個對照檔。實際的表和對照檔含主機名稱與群組名稱，放私有 repo,不放這裡。

```bash
bash onboard/access-sync.sh desired --csv hosts.csv --roles roles.conf
bash onboard/access-sync.sh check   --csv hosts.csv --roles roles.conf --sudo-pw-file ~/.sudo-pw
bash onboard/access-sync.sh apply   --csv hosts.csv --roles roles.conf --sudo-pw-file ~/.sudo-pw --hosts host-a --dry-run
bash onboard/access-sync.sh apply   --csv hosts.csv --roles roles.conf --sudo-pw-file ~/.sudo-pw --hosts host-a
bash onboard/access-sync.sh import  --csv ~/Downloads/匯出.csv --roles roles.conf --into hosts.csv
```

- `desired`:不連線，印出表換算後每台的登入群組、sudo 群組、保留的本機帳號
- `check`:逐台用 ssh 登入，以 sudo 執行唯讀的收集腳本，印出偏差。結束碼 `0` 沒有偏差、`2` 有偏差、`3` 有主機連不上或收集失敗
  - 腳本從 stdin 送過去，不在主機留檔;sudo 紀錄只有一行短命令
  - 有密碼檔時 stdin 第一行是密碼(`sudo -S -k`,不用快取的認證),接著一行分隔記號，再來才是腳本;sudo 沒有讀走密碼(例如 NOPASSWD)時分隔記號對不上，目標不執行任何東西
  - ssh 用 `StrictHostKeyChecking=yes`,不接受沒見過的主機金鑰
- `apply`:一定要用 `--hosts` 指定主機。只改兩個地方，作法和 onboard 的 ldap 步驟相同:
  - sssd.conf 的 `simple_allow_groups`(只改這一行;沒有這一行時補在 `access_provider` 後面;檔案原本的擁有者、群組、權限不變),之後重新啟動 sssd
  - `/etc/sudoers.d/90-ldap-groups`(`%群組 ALL=(ALL:ALL) ALL`,先過 `visudo -c`,同目錄暫存檔再 `mv` 換上);表裡沒有 sudo 角色時移除這個檔
- `apply` 的安全措施:
  - 每次修改都備份到 `/var/lib/onboard-access/<時間>-<pid>/`,同時產生 `restore.sh`;同一台主機同時只能有一個 apply(`flock`)
  - 修改前用 `systemd-run` 排定逾時自動還原(預設 300 秒,`--rollback-after` 調整,0 = 不排定);驗證通過才取消。管理用電腦斷線或 sudo 被改壞時，主機自己會還原
  - `sssctl config-check`:修改前後都跑，只擋修改後新增的問題(onboard 寫的 `config_file_version` 在新版 sssd 本來就有警告);沒有產生驗證結果時不修改
  - 修改途中任何一步失敗，目標上的腳本立刻執行 `restore.sh`,回報「已還原」「沒有被修改」「還原也失敗」或「狀態不明」
  - 重新啟動 sssd 後確認 sssd 在執行、表裡每個群組都查得到(`getent group`)
  - 用一條保留的連線修改，改完另開新連線確認登入帳號仍可登入與 sudo,再收集一次確認和表一致;失敗就用保留的連線還原，保留的連線也不能用時由逾時自動還原處理
  - 每次修改與還原用 `logger`(tag `onboard-access`)記錄，經 syslog 送到 NAS
  - 重跑時沒有偏差就不修改、不備份、不重新啟動
  - 結束碼 `0` 完成、`2` 還有要手動處理的偏差、`3` 有主機連不上、`1` 修改失敗(看訊息是已還原或狀態不明)
- 連線選項:`--login`、`--identity`、`--ssh-opt`(不能改 Control*、RequestTTY、BatchMode)、`--sudo-pw-file`(600 或 400 的檔案;沒給就用 `sudo -n`)
- 管理用電腦需要 Linux、bash 4 以上、GNU coreutils、python3

### 只列出、不自動修正的偏差

以下由 onboard 其他步驟或人工決定，`apply` 不動，只列為「要手動處理」:

- 沒有 sssd 設定、sssd 有不只一個 `[domain/...]`、`/etc/sssd/conf.d/*.conf` 有登入相關設定或另外的 `[domain/...]`
- sssd 的 `access_provider` 不是 `simple`、有 `simple_allow_users` / `simple_deny_*`、同一個 domain 寫了不只一次 `access_provider` 或 `simple_*`(sssd 以最後一行為準，工具也照這個讀);有重複或 conf.d 覆寫時，登入群組和表不同也不自動修改
- `90-ldap-groups` 以外的 sudoers 規則(`/etc/sudoers` 內建的 `root`、`%sudo`、`%admin` 除外;檔名有 `.` 或結尾 `~` 的檔案 sudo 不會讀，不算;`#1001`、`%#1001` 這類數字 UID/GID 規則、跨行規則都算;註解行尾的 `\` 不會接到下一行)、`/etc/sudoers.d` 以外的 include、任何 `NOPASSWD` 或 `Defaults ... !authenticate`(在 `90-ldap-groups` 裡的由 `apply` 重寫清掉);`/etc/sudoers` 沒有 `@includedir /etc/sudoers.d`
- 本機 `sudo`/`admin`/`wheel`/`docker`/`lxd` 群組的成員(含主要群組是這些群組的帳號)不是管理帳號也沒標保留;LDAP 有和這些群組同名的群組
- 可登入的本機帳號(uid ≥ 1000,shell 不是 nologin/false)不是管理帳號也沒標保留;`apply` 不刪帳號
- 表裡標了保留，主機上卻沒有這個帳號或不能登入
- sshd 對一般帳號、從管理用電腦的位址實際生效(`sshd -T -C`,每個項目各一行也會合併)的 `AllowGroups`、`AllowUsers`、`DenyGroups`、`DenyUsers`(`root` 除外)擋掉或多放了表裡的群組;讀不到 sshd 有效設定也列出
- sshd 設定裡只套用在部分帳號或群組的 `Match` 區塊(關鍵字不分大小寫;只有 `Match User <管理帳號>` 本身除外，沒在角色對照檔宣告的都算):工具用一個不存在的探測帳號評估，看不到這些區塊的效果;`AllowGroups`/`DenyGroups` 有 `*`、`?` 萬用字元

### 限制

- 不檢查 PAM:account 堆疊裡 `pam_sss` 前面的 `sufficient` / `pam_permit`、`pam_access` 都可能改變誰能登入，要另外確認
- sshd 的有效設定只代表「從管理用電腦的位址」連線時的結果，其他位址才會套用的 `Match Address` 看不到
- `apply` 的驗證用登入帳號(本機管理帳號)另開連線，只保證管理帳號沒被鎖在外面;它不經過 sssd 與 `90-ldap-groups`。「允許的角色能登入、其他角色被拒」要另外用實際帳號測
- 逾時自動還原只在修改真的開始前才排定;`restore.sh` 和 apply 共用同一把鎖，先比對檔案是不是這次 apply 寫的，之後又被改過、或這次刪掉的檔案又被建立，就不還原;還有沒結束的逾時自動還原時，不開始新的 apply;確認(commit)也拿同一把鎖並留下標記，確認後才觸發的逾時還原不會改回，逾時還原已經執行過就不會回報確認
- `sssd.conf` 是符號連結時不修改(`check` 就列為手動)
- 目標沒有 `sssctl` 時無法驗證 sssd 設定，要改登入群組的 `apply` 會失敗並還原
- 只掃 `sshd_config` 與 `sshd_config.d/*.conf` 的 `Match`,另外 `Include` 的路徑看不到
- `SSHD_MATCH` 宣告要和主機上的寫法一致：只有開頭的 `Match`、空白多寡與行尾空白不影響，條件關鍵字(`User`、`Group`、`Address`)大小寫不同會被列為未宣告
- sudoers 行尾註解(規則後面的 `#`)裡的 `\` 仍會被當成接續下一行
- apply 寫入後、還沒確認前，若有別的程式重建被刪除或改過的檔案，逾時自動還原可能覆蓋它

### CSV 欄位(Notion 資料庫屬性)

| 欄位 | Notion 屬性類型 | 必要 | 說明 |
|---|---|---|---|
| `主機` | 標題(Title) | 是 | 主機名稱(可以是 FQDN),也是 ssh 連線名稱。沒有 `主機` 欄時用 `名稱`(Notion 資料庫的標題欄);兩個都有時用 `主機` |
| `允許登入` | 多選(Multi-select) | 是 | 可登入的角色，不能空白 |
| `sudo` | 多選(Multi-select) | 是(可空白) | 可 sudo 的角色，必須也在 `允許登入` 裡 |
| `保留本機帳號` | 文字或多選 | 否 | 要保留的本機帳號(例如廠商帳號),逗號分隔 |
| `納管` | 核取方塊(Checkbox) | 否 | `No` 的主機略過(例如還沒上線);有這欄時每列都要是 Yes 或 No |
| `備註` 等其他欄位 | 任意 | 否 | 不讀;但欄位名稱像密碼(`Password`、`密碼`、`passwd`、`secret`、`token` 等)時整份拒絕 |

解析方式(以 Python `csv` 讀，不依賴欄位順序):

- 檔頭可以有 UTF-8 BOM,換行可以是 CRLF;儲存格前後的空白(含不換行空白、全形空白)會去掉，中間連續空白當成一個
- 多選的值是同一格內以逗號分隔(`管理者, 一般使用者`),所以角色名稱不能含逗號
- 核取方塊接受 `Yes`/`No`(也接受 `true`/`false`、`1`/`0`)
- 欄位名稱比對不分大小寫;引號內的逗號與換行(例如備註)照 CSV 規則處理
- 整列空白的列略過;Notion 匯出的格式細節沒有對照官方文件確認，以上是寬鬆處理

以下情況直接報錯，不連任何主機:有密碼類欄位(整個資料庫匯出會帶到帳密，只能匯出權限用的檢視)、缺少必要欄位、檔頭欄位重複、資料列欄位數和檔頭不同、引號沒有成對、主機重複、`允許登入` 空白(sssd simple 規則清單空白等於所有人都能登入)、不認得的角色、sudo 角色不在 `允許登入`、角色對應到 Wi-Fi 群組或所有帳號都有的群組。

### 從 Notion 匯出後更新表(import)

`import` 先檢查匯出檔，通過才覆蓋 `--into` 的表(不連任何主機):

- 和 `desired` 相同的檢查都要通過，包含拒絕密碼類欄位
- `--into` 原本納管的主機，新檔裡要有而且仍是納管;少了就報錯、不覆蓋。確定要拿掉(例如退役)就用 `--allow-removed 主機[,主機]`。Notion 檢視若只列納管的主機，取消勾選 `納管` 的主機也會從匯出檔消失，同樣要用 `--allow-removed`
- 覆蓋是整份換掉(內容和匯出檔相同),之後用 `git diff` 看過再 commit

### 角色對照檔

格式見 [`access-roles.conf.example`](access-roles.conf.example):每行 `角色=LDAP 群組[,LDAP 群組]`,一個角色可以對應多個群組(例如群組改名的過渡期新舊並列)。角色名稱不能有逗號，同一個角色或設定不能寫兩次。`ADMIN_USER`(必要)、`WIFI_GROUP`、`EVERYONE_GROUP`(可以逗號分隔多個)是保留名稱，分別是每台共用的本機管理帳號(不算偏差)、Wi-Fi 專用群組與所有帳號都有的群組(不能放進登入或 sudo)。

刻意的 sshd `Match` 區塊(例如跳板主機讓某些群組只能轉送、不能開 shell)用 `SSHD_MATCH:<主機>=<Match 那一行>` 宣告，一台可以寫多行。`check` 把宣告過的區塊列為「已知」,不算偏差;宣告了但主機上找不到，算偏差。比對的是 `Match` 那一行本身(連續空白當成一個),區塊內容不比對。主機要在 CSV 裡。

## 還沒有腳本的步驟

- 網路改成 NAS 發的 IP、移除舊的固定 IP 與 Wi-Fi 連線設定：透過 SSH 改網路會斷線，而且有些設定來自 netplan 或 cloud-init,還要另外處理。目前仍手動做(先備份),腳本見 #219。
- 移除舊的本機帳號：要先確認資料搬移，並取得 owner 同意。

## 測試

```bash
onboard/test/run.sh                               # 全部
onboard/test/run.sh onboard/test/time-sync.bats   # 單一檔案
UBUNTU=22.04 onboard/test/run.sh                  # 換 Ubuntu 版本
onboard/test/fleet-run.sh                         # fleet.sh 的多台測試
```

測試在 docker 容器裡執行，容器沒有網路,repo 以唯讀掛載;`systemctl`、`chronyc`、`ssh` 等用假指令代替,`sshd -t`、`sshd -T` 用容器裡真的 sshd 檢查。`admin-key.bats`、`admin-password.bats` 在容器裡的 `127.0.0.1` 另外起一個真的 sshd,實際用 key 登入;`admin-password.bats` 執行期間持續記錄 `ps`,並包裝 `ssh`、`openssl`、`chpasswd` 記下參數與環境變數，確認裡面沒有明碼。

`fleet-run.sh` 起 3 台 sshd 容器當假主機(一台故意放偏差：多一個本機帳號、`NOPASSWD`、不存在的帳號、subuid 孤兒、不存在帳號的家目錄、`authorized_keys` 不同),再起一台 client 容器跑 `fleet.sh`。假主機用 `admin-account.sh` 建管理帳號,`systemctl`、`chronyc`、`ss`、`findmnt` 用假指令。網路、容器、volume、映像檔名稱都帶唯一後綴，結束時清掉，可以同時跑多份。`run.sh` 執行到 `onboard/test/fleet/hosts.bats` 時會跳過。
