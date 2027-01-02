# install-sssd-ldap

> 新節點用 [`onboard/new-host.sh` 一個指令上線](../onboard/README.md#一個指令上線)。新增或刪除使用者、備份等操作見 [WORKFLOW.md](WORKFLOW.md)。

讓 Debian/Ubuntu 機器(CI runner 主機、叢集節點等)用 **NAS 內建 LDAP** 的帳號登入(sssd)。

## 大綱

- [install-sssd-ldap](#install-sssd-ldap)
  - [用法:在你自己的電腦上執行,不帶參數](#用法在你自己的電腦上執行不帶參數)
    - [密碼怎麼處理](#密碼怎麼處理)
  - [查詢帳號](#查詢帳號)
  - [執行前必須先做](#執行前必須先做)
  - [群組建議](#群組建議)
  - [帶參數(跳過對應的問題;單獨執行時密碼一律當下輸入)](#帶參數跳過對應的問題單獨執行時密碼一律當下輸入)
  - [同名的本機帳號](#同名的本機帳號)
  - [其他用法(在目標機器上直接執行)](#其他用法在目標機器上直接執行)
  - [移除](#移除)
  - [清除已刪除的 LDAP 使用者](#清除已刪除的-ldap-使用者)
  - [腳本在目標機器上做了什麼](#腳本在目標機器上做了什麼)
  - [已知限制](#已知限制)
    - [離線登入期限](#離線登入期限)
    - [場域主機:離線不過期](#場域主機離線不過期)
- [LDAP 憑證驗證(自建 CA)](#ldap-憑證驗證自建-ca)
  - [產生 CA 與 NAS 憑證](#產生-ca-與-nas-憑證)
  - [NAS 匯入](#nas-匯入)
  - [主機改成驗證](#主機改成驗證)
  - [換發與到期](#換發與到期)
  - [讓瀏覽器信任實驗室 CA](#讓瀏覽器信任實驗室-ca)
- [install-nas-folders](#install-nas-folders)
  - [三層資料夾](#三層資料夾)
  - [依群組建立連結](#依群組建立連結--shared-group)
  - [NAS 端要先做(網頁)](#nas-端要先做網頁)
  - [目標機器上做了什麼](#目標機器上做了什麼)
  - [移除](#移除-1)
- [install-home-perms](#install-home-perms)
- [fix-local-uid](#fix-local-uid)
  - [併入 LDAP(`--merge-to-ldap`)](#併入-ldap--merge-to-ldap)
  - [新節點的順序](#新節點的順序)
- [init-nas-home](#init-nas-home)
- [ldap-user](#ldap-user)
- [restore-ldap](#restore-ldap)
- [nas-nfs-access](#nas-nfs-access)
  - [根目錄 ACL](#根目錄-acl)
- [install-docker-access](#install-docker-access)
  - [做法](#做法)
  - [已知限制](#已知限制-1)
  - [移除](#移除-2)
- [install-rootless-docker](#install-rootless-docker)
  - [設計](#設計)
  - [套件來源](#套件來源)
  - [subuid/subgid 怎麼配](#subuidsubgid-怎麼配)
  - [daemon 什麼時候啟動、linger](#daemon-什麼時候啟動linger)
  - [限制](#限制)
  - [切換步驟](#切換步驟)
  - [移除](#移除-3)
  - [測試](#測試)
- [sssd-reconnect](#sssd-reconnect)

## 用法:在你自己的電腦上執行,不帶參數

```sh
bash install-sssd-ldap.sh
```

依序問你(**按 y 之前任何目標機器都不會被修改**):

1. **NAS** `[SCAN_USER@]IP`(SCAN_USER 可省略;IP 可用 ssh 設定名稱),再輸入 **LDAP 網域**(NAS「LDAP 伺服器」頁的「完整網域名稱」)。沒有預設值。
2. **查詢用的 LDAP 帳號**(不是登入目標機器的帳號)沒有預設值，未指定時會詢問帳號，再輸入密碼。登入失敗(帳號不存在或密碼錯)可以重輸,最多 3 次。
3. **勾選可登入的群組**(複選),再勾選其中哪些可以 sudo。
4. **目標機器** `[SSH_USER@]IP`(SSH_USER 可省略;IP 可用 ssh 設定名稱),再輸入密碼;可以接著加第二台、第三台(共用同一組群組選擇)。
5. 逐台檢查:密碼 SSH 能登入、sudo 可用、**目標機器自己連得到 NAS:636**。不通的列為 SKIP,不會被修改。
6. 顯示摘要,輸入 `y` 後全自動:複製腳本到目標機器的私人暫存目錄、用 sudo 安裝設定、刪除暫存目錄。

管理端需要 OpenSSH ≥ 8.4 和 `ldap-utils`。執行腳本不需要 root，目標機器不需要 SSH 金鑰。

```sh
sudo apt install ldap-utils
```

### 密碼怎麼處理

- 單獨執行時所有密碼都是當下輸入;經 `install-all.sh` 執行時由它傳入(可用 `--password-stdin` 從標準輸入給)。都不出現在命令列(`ps` 看不到)。只有查詢帳號的密碼會寫進目標機器的 `sssd.conf`(見[查詢帳號](#查詢帳號)),其他密碼不寫進設定。
- SSH 透過 askpass 輔助程式從 600 暫存檔讀密碼;每台目標機器只建立一條連線、只認證一次,後續動作都共用。
- sudo 密碼用 `sudo -S` 從 stdin 給。
- 你電腦上的暫存目錄在結束時刪除(含中途失敗、Ctrl-C)。查詢帳號密碼用檔案傳到目標機器的私人暫存目錄，安裝腳本一開始讀完就刪;部署中斷時你的電腦會再連過去刪整個目錄。只有檔案剛傳完、安裝還沒開始時網路斷線會留下，腳本會印出路徑請你手動刪。
- 按 Ctrl-C(或收到中斷訊號)會清理後停止整批，不會繼續做下一台;沒做完的機器用 `--host` 重跑。
- 第一次連某台目標機器會自動接受它的 host key 並印出指紋(`accept-new`)。

## 查詢帳號

每個服務的查詢帳號各自指定,建議各用自己的唯讀帳號。`ldap/` 的腳本沒有預設的查詢帳號;用 `onboard.sh` 上線時,`onboard.conf` 的 `SCAN_USER` 要填實際的帳號,不要留範例值。

| 服務 | 在哪裡指定 |
| --- | --- |
| 節點 sssd | `onboard.conf` 的 `SCAN_USER` 或 `--nas <查詢帳號>@<NAS>` |
| `ldap-user.sh` / `init-nas-home.sh` | `--bind-user` 或 `onboard.conf` 的 `SCAN_USER` |
| `install-all.sh` | `--scan-user`,沒給就問 |
| `cleanup-ldap-user.sh` | `--nas <查詢帳號>@<NAS>`,沒寫就問 |
| 歡迎信 | `welcome-mail.sh` 的 `--ldap-bind-user` |
| RADIUS、Zabbix | 各自 compose 的 `LDAP_BIND_USER` |

查群組的帳號**同時是 sssd 平常查使用者用的 bind 帳號**,密碼會存在每台目標機器的 `/etc/sssd/sssd.conf`(權限只給 root)。用專用的密碼，不要和其他帳號共用。NAS 的 LDAP 不允許匿名查詢,所以需要這個帳號。

因為密碼會放在每台機器上,腳本會**拒絕**:

- `admin`(不分大小寫)
- 任何屬於群組的帳號(含主要群組，所有帳號的主要群組除外);群組查詢失敗也會停止，不會當成沒有群組

這樣密碼就算外流，也只能查 LDAP 目錄，登不進任何節點。NAS 上不要給它共用資料夾或應用程式的權限。

密碼外流或要更換時，用 `bash ldap-user.sh --nas <NAS_IP> --domain <LDAP_DOMAIN> passwd --user <查詢帳號>` 改密碼，再更新對應服務的密碼:

1. 節點：對每台重跑 `install-sssd-ldap.sh`。改完到重跑之間，節點查不到 LDAP,只能用離線快取登入。
2. Wi-Fi(RADIUS):改 `Container/wifi-radius/secrets/ldap_bind_pw`,再重新啟動 `wifi-radius` 容器(見 [radius/README.md](../radius/README.md))。沒改之前 Wi-Fi 都登不進去。
3. Zabbix:改 `Container/monitor/zabbix/secrets/ldap_bind_password`,再重跑 `zabbix-setup`(見 [monitor/zabbix/README.md](../monitor/zabbix/README.md))。沒改之前 Zabbix 網頁的 LDAP 帳號登不進去。

## 執行前必須先做

1. **建立查詢帳號**，用 `bash ldap-user.sh --nas <NAS_IP> --domain <LDAP_DOMAIN> --bind-user <查詢帳號> add --user <查詢帳號>`(見 [ldap-user](#ldap-user)),它只會在所有帳號的主要群組。不要把它加進任何群組。
2. **目標機器自己要連得到 NAS:636**,而且之後每次有人登入都要連。
3. 目標機器的 sshd 要允許密碼登入(腳本不改 sshd)。腳本本身就是用密碼 SSH 登入目標機器,不允許的話檢查階段就會失敗並跳過。
4. 目標機器**不要有和 LDAP 使用者同名的本機帳號**。檢查階段發現就中止,不修改任何機器;處理方式見[同名的本機帳號](#同名的本機帳號)。

## 同名的本機帳號

節點的 nsswitch 是 `passwd: files systemd sss`,PAM 是 `pam_unix` 再 `pam_sss`,所以目標機器的 `/etc/passwd` 有和 LDAP 使用者同名的本機帳號時:

- 登入後一律是本機帳號(本機 uid、本機家目錄),不是 LDAP 帳號
- 本機密碼和 LDAP 密碼都能登入
- 要撤銷登入時，這個本機帳號也要另外處理
- NFS 用的是本機 uid,和 NAS 上的 LDAP uid 對不上

所以 `install-sssd-ldap.sh` 檢查階段會拿目標機器的 `/etc/passwd` 和**全部 LDAP 使用者**(`ou=people` 的 `posixAccount`,不只可登入群組的成員)比對,不分大小寫;有同名就中止,不修改任何機器。依情況擇一處理後重跑:

| 情況 | 處理 |
|---|---|
| 同一個人 | 加 `--merge-to-ldap <NAME>[,<NAME>]`:`ldap` 放行這些帳號，`uid` 用 `fix-local-uid.sh` 把本機帳號[併入 LDAP](#併入-ldap--merge-to-ldap) |
| 不同人 | 改名其中一邊(本機帳號用 `usermod -l`,或在 NAS 改 LDAP 帳號)|

名稱不同但是同一個人(資料搬到 LDAP 帳號)、或沒人用的本機帳號，見 [WORKFLOW.md 1-C](WORKFLOW.md#1-c-已經在用的節點本機帳號換成-ldap-帳號)。

上線時不能把管理帳號列入 `--merge-to-ldap`。

## 群組建議

| 機器類型 | 可登入 | sudo |
|---|---|---|
| runner 機器 | `<管理群組>` | `<管理群組>` |
| 一般叢集節點 | `<管理群組>`, `<使用者群組>` | `<管理群組>` |
| GPU 機器 | `<管理群組>`, `<GPU群組>` | `<管理群組>` |
| K3s master | `<管理群組>` | `<管理群組>` |

所有帳號的主要群組(所有人都在裡面)和名稱有空格的群組不會列出。

## 帶參數(跳過對應的問題;單獨執行時密碼一律當下輸入)

單獨執行時請在終端機輸入密碼。

```sh
bash install-sssd-ldap.sh --nas <查詢帳號>@<NAS_IP> --domain <LDAP_DOMAIN> \
     --host <SSH_USER>@<HOST_IP>,<SSH_HOST_ALIAS> \
     --allow-groups <管理群組> --sudo-groups <管理群組>
```

| 參數 | 說明 |
|---|---|
| `--nas [SCAN_USER@]IP` | NAS 位址與查詢用的 LDAP 帳號。IP 可用 `~/.ssh/config` 的名稱(只取 `HostName`,**不取 ssh 的 `User`**,因為那是 NAS 本機帳號,不是 LDAP 帳號)。沒有預設值，沒寫 SCAN_USER 會問 |
| `--domain DOMAIN` | LDAP 網域(NAS「LDAP 伺服器」頁的「完整網域名稱」),base DN 由此推出 |
| `--host [SSH_USER@]IP` | 目標機器,可重複或用逗號分隔。IP 可用 `~/.ssh/config` 的名稱;沒寫 SSH_USER 時用 ssh 設定的 `User`,再沒有就是你的使用者名稱 |
| `--allow-groups LIST` | 可登入群組,跳過選單 |
| `--sudo-groups LIST` | sudo 群組(`""` = 不給),跳過選單。每個群組都要同時列在 `--allow-groups`，否則在寫入設定前就停止 |
| `--merge-to-ldap LIST` | 這些同名本機帳號不中止(逗號分隔),之後要用 `fix-local-uid.sh --merge-to-ldap` 併入 LDAP;名稱不是 LDAP 使用者就中止 |

NAS 位址與網域**沒有寫死在腳本裡**,沒給參數就會詢問。

## 其他用法(在目標機器上直接執行)

```sh
bash install-sssd-ldap.sh install
bash install-sssd-ldap.sh check <使用者>
```

## 移除

```sh
bash remove-sssd-ldap.sh --host <SSH_USER>@<HOST_IP>
sudo bash remove-sssd-ldap.sh here
```

停用 sssd、拿掉安裝時在 nsswitch 加的 `sss`、恢復安裝時停用的 sssd socket、拿掉 sudo 設定、刪除 `sssd.conf`(含查詢帳號密碼，連同含密碼的備份)與 sssd 快取(含離線登入用的密碼雜湊)。套件與家目錄保留;PAM 裡的 `pam_sss` 屬於 `libpam-sss` 套件，一起保留，不影響本機帳號登入，`apt purge` 套件時會拿掉。

- 安裝前就有別的 `sssd.conf`:移除時還原它，原本有啟用 sssd 就重新啟用，原本 nsswitch 就有的 `sss` 不動。
- 沒有安裝紀錄，`sssd.conf` 也不是 `install-sssd-ldap.sh` 寫的:不動，直接結束。
- 安裝後管理員自己換掉 `sssd.conf`:只拿掉 sudo 設定、mkhomedir 等，`sssd.conf`、sssd 服務與 nsswitch 都保留。

## 清除已刪除的 LDAP 使用者

NAS 上刪掉使用者後,目標機器上還會留著他的家目錄等東西:

```sh
bash cleanup-ldap-user.sh --user <LDAP 使用者> --host <SSH_USER>@<HOST_IP>
```

會先用查詢帳號確認這個使用者在 NAS 上已經刪除(還在就停止),再逐台列出要清的內容,重新輸入名稱確認後才刪。會清除執行中的程式、`/home/<使用者>`、mail spool、cron / at 排程、systemd linger、sssd 快取、公鑰離線期限用的登入時間。也會停止 `user@<uid>.service`，刪除 rootless docker 的 `/var/lib/rootless-docker/<uid>`、`/etc/subuid` 與 `/etc/subgid` 中以 `<uid>:` 開頭的行，以及 `/etc/rootless-docker/auto-linger` 與 `/etc/rootless-docker/no-linger` 中的使用者名稱。其他地方屬於他的檔案不動。節點連不到 NAS 時 sssd 快取清不掉，那台會在動手前停止並列為失敗，連線恢復後再跑一次。sssd 沒在跑時無法確認 uid 現在屬於誰，也會停止，所以要先清使用者，再用 `remove-sssd-ldap.sh` 移除 sssd。

**他用 docker 建的容器不會清，也不會列出來**:docker 不記錄容器是誰建的，腳本無法可靠判斷。容器由 root 的 dockerd 執行，`restart: always` 的在刪帳號、重開機後照樣會跑,`unless-stopped` 的只要沒被手動停掉也一樣。清除**之前**先在每台節點看有沒有掛載他家目錄的容器(這只找得到有掛載的，其他的要問本人或看映像檔、名稱):

```sh
sudo docker ps -aq | xargs -r sudo docker inspect \
    -f '{{.Name}} restart={{.HostConfig.RestartPolicy.Name}} user={{.Config.User}}{{range .Mounts}} {{.Source}}{{end}}' \
    | grep -E '/(home|homes)/<帳號>( |/|$)'
```

確認容器不再需要後才刪除。

```sh
sudo docker rm -f <容器>
```

## 腳本在目標機器上做了什麼

- 安裝 `sssd sssd-ldap sssd-tools libnss-sss libpam-sss ldap-utils`
- 寫 `/etc/sssd/sssd.conf`:`ldaps://NAS:636`、`ldap_schema = rfc2307`、`ou=people`/`ou=group`、`access_provider = simple` + `simple_allow_groups`、`default_shell = /bin/bash`、`min_id = 1000000`、`chpass_provider = none`
- `nsswitch.conf` 的 passwd/group/shadow 加 `sss`(先備份)
- `pam-auth-update --enable mkhomedir`(第一次登入自動建 `/home/<user>`)
- `/etc/sudoers.d/90-ldap-groups`(`visudo` 檢查過才寫入);重跑時不給 sudo 群組就刪掉這個檔
- 停用(mask)`sssd-nss.socket`、`sssd-pam.socket`、`sssd-pam-priv.socket`(有的話):`sssd.conf` 已由 sssd 自己提供 nss、pam,這些 socket 會在每次 sssd 啟動時報錯(Err,會觸發 NAS 寄信)。`sssd-pam-priv.socket` 只有 sssd 2.6~2.9 有(Ubuntu 22.04 / 24.04、Debian 12),沒有的版本會略過
- 安裝前的狀態(哪些設定是安裝時加的、原檔備份在哪)記在 `/var/lib/install-sssd-ldap/state`,`remove-sssd-ldap.sh` 依此還原

## 已知限制

| 項目 | 說明 |
|---|---|
| 憑證驗證 | 上線前先用自建 CA 設定好憑證驗證，見[LDAP 憑證驗證](#ldap-憑證驗證自建-ca)。NAS 原廠憑證是自簽、沒有 SAN,不能用 `demand`。設定後用 `install-ldap-ca.sh check` 確認通過。`install-sssd-ldap.sh`、`install-all.sh`、`cleanup-ldap-user.sh` 都有 `--tls-reqcert` |
| host key | 第一次連線自動接受(`accept-new`),同網段可接受;之後 key 變了會拒絕 |
| 改密碼 | `chpass_provider = none`(節點上 `passwd` 不能改)。使用者自己到 NAS 網頁「登入與安全性 → 密碼」改，或管理員在 LDAP 伺服器頁改;連得到 NAS 的節點登入馬上用新密碼;連不到的節點，連回後才會更新 |
| SSH 公鑰 | NAS 的 LDAP schema 沒有 `ldapPublicKey`,公鑰放各機 `~/.ssh/authorized_keys` |
| sudo | NAS 的 LDAP schema 沒有 `sudoRole`,sudo 只能用各機 `sudoers.d` |
| SMB | NAS 的 SMB 是 `passdb backend = smbpasswd`,LDAP 帳號(含 QTS 建的)不能用 SMB 登入 NAS(2026-12-29 實測)。NAS 網頁、節點 SSH、NFS 掛載的資料夾不受影響 |
| 離線登入 | `cache_credentials = true`,節點連不到 NAS 時，30 天內在那台用密碼連線登入過的人仍可用密碼登入，見[離線登入期限](#離線登入期限)。不要離線登入就加 `--no-cache-credentials`,連不到 NAS 時密碼和 SSH 公鑰都登不進去。期限用 `--offline-days N` 改,`0` = 不過期(場域主機，見[場域主機:離線不過期](#場域主機離線不過期)) |

### 離線登入期限

`[pam]` 的 `offline_credentials_expiration = 30`,單位是天(`--offline-days N` 可改,`0` = 不過期)。節點連不到 NAS 時:

- 從**這個人上次在這台、連得到 NAS 時用密碼登入成功**起算 30 天，每人每台分開算，不是從斷線那天算。離線登入不會延長期限;連得到 NAS 時再用密碼登入一次就重新起算。
- 刪除帳號或改密碼後，節點要連回 NAS 才會更新。
- 超過期限，密碼登不進去，NAS 恢復連線後才行。NAS 停機或節點離線超過 30 天時，用節點的本機管理帳號登入。
- SSH 公鑰(`~/.ssh/authorized_keys`)用同一個期限:sshd 登入時連不到 NAS,從這個人上次在這台、連得到 NAS 時登入成功起算(密碼或公鑰都算，取比較新的那次),超過 `offline_credentials_expiration` 天就拒絕。密碼的時間讀 sssd 快取的 `lastOnlineAuth`;公鑰登入 sssd 不會記，由檢查程式在連得到 NAS、在 LDAP 查得到這個人時記在 `/var/lib/ldap-offline-key/<使用者>`(root 擁有，目錄 700、檔案 600;不是這樣的目錄或檔案不讀也不寫)。只有能登入這台的人才記：檢查程式照 sssd.conf 的 `access_provider = simple` 與 `simple_allow_*`、`simple_deny_*` 比對這個人和他的群組，不在可登入群組、在拒絕清單或查不到帳號的人不記(登入本來就會被 `pam_sss` 拒絕);`access_provider` 是 `simple`、`permit` 以外的種類時一律不記。規則和 sssd 一樣：拒絕清單優先於允許清單;群組只算 sssd 從 NAS 查到的群組(`getent -s sss`),這台本機 `/etc/group` 裡的同名群組不算;`case_sensitive` 是 `false` 或 `preserving` 時名稱不分大小寫，時間檔名用 NAS 上的帳號名稱(不是登入時打的大小寫),斷線時也用 sssd 快取查到的帳號名稱讀時間;清單裡寫成 `名稱@網域` 時，網域是 sssd.conf `domains` 的第一個才算。判斷不出來時一律不記(登入照樣由 `pam_sss` 決定):讀不到這些設定、檢查程式執行期間(含查詢 NAS 時)設定檔被換掉、sssd.conf 裡找不到這個網域的段落、拒絕清單裡有別的網域、有設 `simple_deny_groups` 但這個人的群組查不完整(有群組查不到名稱，或 sssd 沒回任何群組)。天數讀 sssd.conf 與 `/etc/sssd/conf.d/*.conf`(後者優先;和 sssd 一樣只讀 root 擁有、擁有者可讀、group 和其他人沒有權限的檔;片段有語法錯誤時 sssd 只用 sssd.conf,檢查程式不會跟著改);改了設定要重啟 sssd,兩邊才會一致。
  - 規則和 sssd 的密碼一樣：期限是 0 或沒設定時不過期，但仍要有線上登入紀錄;`cache_credentials` 不是 `true` 時，連不到 NAS 就拒絕;天數格式看不懂(含前導零，sssd 會當成八進位)、讀不到設定或快取時拒絕。
  - 只用公鑰的人不用另外打密碼：連得到 NAS 時用公鑰登入就會重新起算。從沒在這台連得到 NAS 時登入過(密碼、公鑰都沒有)的人，連不到 NAS 時登不進去。
  - 公鑰重新起算只影響公鑰;sssd 的密碼期限仍只從上次線上密碼登入算，所以只用公鑰的人斷線時改用密碼會被拒。
  - 公鑰離線登入不會延長期限(只在連得到 NAS 時記)。
  - 連得到 NAS 時公鑰不受期限限制。「連得到」是用 sssd.conf 的查詢帳號與 TLS 設定真的在 LDAP 查得到這個人;NAS 上已經沒有這個帳號就拒絕。連不上、逾時、查詢帳號密碼不對算連不到;LDAP 回報其他錯誤，或 sssd.conf 的查詢帳號、密碼、搜尋基底、`ldap_uri` 不完整時拒絕。NAS 開著但查詢帳號密碼不對也算連不到。NAS 剛恢復、sssd 還沒重新連上的那段時間(最長約 1 小時),公鑰已經算連得到，密碼還在用離線規則。
  - 只管 sshd(PAM 服務名稱是 `sshd`、`UsePAM yes`),SSH 的密碼登入也會經過同一個檢查，結果和 sssd 的密碼規則相同(LDAP 回報連線以外的錯誤時，密碼登入也會被拒);本機帳號、其他服務在 PAM 那層就跳過，檢查程式壞掉也不影響它們。cron 不受影響;sudo 要輸入密碼時，照密碼的期限。
  - 查詢帳號的密碼不是明文(`ldap_default_authtok_type = obfuscated_password`)、沒設，或搜尋基底用了 `?` 語法時，LDAP 帳號的 SSH 登入全部拒絕。安裝腳本寫的設定不受影響。
  - 天數超過 24855 時拒絕(sssd 計算會溢位)。
  - 只看 sssd.conf 的第一個網域;登入名稱只接受英數字與 `._-`(第一個字不能是 `.`、`-`),不支援 `帳號@網域` 的寫法;`case_sensitive = preserving` 時，登入名稱大小寫要和 LDAP 一樣。
  - 刪帳號後要對每台跑 [`cleanup-ldap-user.sh`](#清除已刪除的-ldap-使用者)。
  - 檢查程式是 `/usr/local/sbin/ldap-offline-key-check`,由 PAM(`/usr/share/pam-configs/ldap-offline-key`)呼叫;拒絕時寫進 auth log(`ldap-offline-key-check`)。`remove-sssd-ldap.sh` 會先停用 PAM 設定再刪掉它與 `/var/lib/ldap-offline-key`;`cleanup-ldap-user.sh` 會刪掉那個人的時間檔。
- 既有節點要重跑 `install-sssd-ldap.sh` 才會生效(公鑰的檢查也是);之前登入過的人，照原本的上次登入時間算。

### 場域主機:離線不過期

帶到場域、長時間連不到 NAS 的主機用 `--offline-days 0`(onboard 的 `field` 類別會自動帶，見 [機器類別](../onboard/README.md#機器類別))。其他主機維持 30 天。

- 連不到 NAS 時，之前在這台**連得到 NAS 時**登入過的 LDAP 使用者，離線多久都能登入(密碼與 SSH 公鑰)。沒登入過的人登不進去。
- 離線期間收不到 NAS 的帳號變更。要撤銷權限的人，帶出去前先處理好。
- 連回 NAS 後，刪除帳號與移出群組才生效。要撤銷權限就刪帳號或移出群組，不要只停用。刪帳號後再對這台跑 [`cleanup-ldap-user.sh`](#清除已刪除的-ldap-使用者)。只移出群組時，在這台連得到 NAS 時跑 `sudo sss_cache -u <帳號>` 和 `id <帳號>` 更新快取，確認後才能再帶出去。
- 本機管理帳號不受期限影響，但 SSH 只接受 `SUBNET` 連入(見 [onboard 設定檔](../onboard/README.md#設定檔))。場域網段不同時，只能接螢幕鍵盤登入。
- 重跑 `install-sssd-ldap.sh` 沒帶 `--offline-days 0` 會改回 30 天。`install-all.sh` 不帶這個參數，場域主機用 onboard 的 `field` 類別重跑。

**帶出去前的檢查清單**(在實驗室、連得到 NAS 時做):

1. 用 `field` 類別跑完 onboard,`verify` 通過。
2. `sssd.conf` 的 `[pam]` 是 `offline_credentials_expiration = 0`,`/etc/sssd/conf.d/` 沒有覆寫它的片段。
3. 每個要用的人用自己的帳號在這台登入一次。用公鑰的人先把公鑰放進這台的 `~/.ssh/authorized_keys`。離線時要用密碼或 `sudo` 的人，這次要用密碼登入(公鑰登入不會留下密碼快取)。
4. 拔掉網路(或擋掉 NAS)實測一次：上面的人登得進去。
5. 本機管理帳號接螢幕鍵盤用密碼登入、`sudo` 都可以。
6. 要用的 docker 映像檔、套件、NAS 資料夾裡的資料先放到本機。
7. syslog 離線時存在本機佇列(上限 200 MB),連回後自動補送。

---

# LDAP 憑證驗證(自建 CA)

主機連 NAS 的 LDAP 時要確認對方真的是 NAS,否則同網段有人假裝成 NAS 就能收到密碼。做法是實驗室自己建一個 LDAP 專用的 CA(和 Wi-Fi 的 CA 分開),簽一張寫有 NAS 名稱的憑證匯入 NAS,主機只相信這個 CA 簽的憑證。

使用者登入方式不變,還是同一組帳密;只有主機多做一個檢查。

## 產生 CA 與 NAS 憑證

在你的電腦執行(openssl 在 docker 裡跑;rootless docker 也可以，產生的檔案都屬於執行者):

```sh
bash ldap/make-ldap-ca.sh --out <資料夾> --dns <NAS 完整名稱>,<NAS 短名稱> --ip <NAS 的 IP>,<IPv4回送位址>
```

- `--dns`、`--ip` 要包含**所有用戶端連 NAS 時用的名稱與 IP**(主機 `sssd.conf` 的 `ldap_uri`、管理腳本用的名稱)。沒寫進去的名稱,驗證會失敗。
- IPv4 回送位址:RADIUS 容器用 `ldaps://<IPv4回送位址>` 連 NAS 自己。
- 產生 `ca.key`(CA 私鑰)、`ca.pem`(CA 憑證)、`server.key`、`server.pem`(NAS 用)。資料夾權限 700,私鑰 600。
- **`ca.key` 不能上傳到主機或 GitHub**。只留在管理者自己才讀得到的位置(資料夾 700、檔案 600)與加密備份,換發憑證要用它。用 [`monitor/zabbix-https`](../monitor/zabbix-https/README.md) 自動換發監控網頁憑證時,要放在 NAS 上只有管理者讀得到的資料夾。外流的話別人可以做出主機會相信的假 NAS,要整個重做並重新安裝到每台主機。
- 產生的資料夾要放在 repo 外面(onboard 複製腳本時會排除 `*.key`,但不要依賴這點)。

## NAS 匯入

- 在 QTS 的「SSL 憑證與私鑰」匯入 `server.pem`、`server.key`(選項位置依 QTS 版本不同)。
- 這張憑證同時用在 QTS 網頁(443)、LDAPS(636)、LDAP StartTLS(389):QNAP 的 LDAP 伺服器(slapd)讀的是同一個憑證檔。
- 匯入後 slapd 不一定馬上換新,要重新啟動 LDAP 伺服器。確認三個連接埠都換成新憑證:

```sh
openssl s_client -connect <NAS>:636 -CAfile ca.pem -verify_hostname <NAS 名稱> </dev/null
openssl s_client -connect <NAS>:389 -starttls ldap -CAfile ca.pem -verify_hostname <NAS 名稱> </dev/null
```

  看到 `Verify return code: 0 (ok)` 才算完成。
- 主機還是 `allow` 時換憑證不影響登入,所以先換 NAS,再改主機。

## 主機改成驗證

在主機上(有 repo 時):

```sh
sudo bash ldap/install-ldap-ca.sh install --ca ca.pem
```

從管理電腦改已經上線的主機,一次一台,改完確認過再做下一台:

1. 另開 SSH 連線到主機，保留 root shell 供還原。

```sh
sudo -i
```

2. 複製並安裝:

```sh
scp ldap/install-ldap-ca.sh <ca.pem 路徑> <主機>:/tmp/
ssh -t <主機> sudo bash /tmp/install-ldap-ca.sh install --ca /tmp/ca.pem
```

3. 確認:

```sh
ssh -t <主機> sudo bash /tmp/install-ldap-ca.sh check
ssh -o PubkeyAuthentication=no <LDAP 帳號>@<主機> id
```

`check` 通過且 LDAP 帳號能用密碼登入才算完成。失敗時在保留的 root shell 還原。

```sh
bash /tmp/install-ldap-ca.sh remove
```

4. 回到管理端刪除遠端暫存檔。

```sh
ssh <主機> rm -f /tmp/install-ldap-ca.sh /tmp/ca.pem
```

- 先用這張 CA 檢查 NAS 的憑證(openssl 與 ldapsearch,名稱要和 `ldap_uri` 相符),沒通過就停下,不修改任何東西。
- CA 放到 `/etc/ssl/nas-ldap-ca.pem`,**不加進系統的 CA 清單**(只給 LDAP 用;`ca.key` 外流時影響範圍只有 LDAP)。已有 `/etc/ldap/ldap.conf` 時 `TLS_CACERT` 指向這張 CA、`TLS_REQCERT demand`;沒有就不建立(避免和套件的設定檔衝突)。
- `sssd.conf` 只改 `ldap_tls_cacert`、`ldap_tls_reqcert`(預設 `hard`),其他設定不動。清快取、重新啟動 sssd,確認查得到帳號、`sssctl domain-status` 是 Online、`sssd_be` 連著 NAS(連續兩次);沒有、重新啟動失敗或被中斷,就自動改回原本的設定。備份在 `/var/lib/install-ldap-ca/`。
- 只處理一個 `[domain/...]` 的 `sssd.conf`;有多個,或 `/etc/sssd/conf.d/` 也設了 `ldap_uri`、`ldap_tls_*`,就停下不改。
- `check`:唯讀檢查(要 root;有設 CA、是 hard/demand、Online、NAS 憑證用 openssl 與 ldapsearch 驗證通過、30 天內不會到期)。onboard 的驗證會跑它。
- `remove`:改回 `allow`、拿掉 CA、`ldap.conf` 還原成第一次安裝前的內容,憑證出問題時的退路。
- 之後重跑 `install-sssd-ldap.sh install` 沒給 `--tls-reqcert` 時,會沿用 `hard` 與這張 CA,不會悄悄改回 `allow`。從管理電腦一次設定多台(deploy)不支援 `--tls-cacert`。
- onboard 設定檔加 `LDAP_CA=<ca.pem 路徑>`、`TLS_REQCERT=hard`,新機器上線時自動做,見 [onboard](../onboard/README.md)。
- 改之前每台主機要有能用的本機管理帳號,而且已經校時(時間不準時憑證檢查會失敗)。
- 只看 `id`、能不能登入不夠:sssd 有離線快取,NAS 連不上時也可能照樣登入。要看 `sssctl domain-status -o <網域>` 是 `Online`。

## 換發與到期

- CA 10 年。NAS 憑證最長 825 天，簽發和換發都取 825 天與 CA 剩餘完整天數中較短的期限。CA 剩不到 90 天就不能換發，要另建 CA，並更新所有主機、RADIUS 和 Zabbix 信任的 CA。到期後所有主機的 LDAP 都會連不上(只剩離線快取)。
- 換發 NAS 憑證(沿用 CA 與名稱,主機不用重裝):

```sh
bash ldap/make-ldap-ca.sh --out <資料夾> --renew
```

  再照[NAS 匯入](#nas-匯入)匯入。給 `--dns` 會取代全部名稱、給 `--ip` 會取代全部 IP,沒給的那一種沿用原本的(RADIUS 需要 IPv4 回送位址)。
- 設定 [Zabbix 憑證告警](../monitor/zabbix/README.md#告警與服務檢查zabbix-alert)後，預設每小時檢查 NAS 的 LDAPS(636)，剩不到 60 天、驗證失敗或 3 個間隔沒資料就經 NAS Syslog(Err)寄信。監看的是 NAS 實際送出的憑證。因為新簽的憑證不會晚於 CA 到期，這個提醒也涵蓋 CA。舊憑證若比 CA 晚到期，請先換發。收到提醒時也要看 CA 到期日。`install-ldap-ca.sh check` 在剩 30 天內會列為問題。

## 讓瀏覽器信任實驗室 CA

NAS 換成這張憑證後,QTS 網頁(443)在還沒信任 CA 的瀏覽器會出現「連線不是私人連線」。在自己的電腦做一次就不會再警告。只匯入產生 CA 時的 `ca.pem`(CA 憑證),**不要匯入、也不要複製 `ca.key`**。

**一鍵匯入(Linux)**:在自己的電腦、用自己的帳號執行(不要加 `sudo`)。會自動找 Chrome、Chromium、Edge 和 Firefox(含 snap 版),顯示 CA 的指紋讓你核對,再匯入。

```sh
bash ldap/trust-lab-ca-browser.sh --ca <資料夾>/ca.pem
```

看有沒有匯入:

```sh
bash ldap/trust-lab-ca-browser.sh --check
```

不再信任時移除:

```sh
bash ldap/trust-lab-ca-browser.sh --remove
```

- 執行前先關閉瀏覽器,完成後再開。Firefox 要先開過一次,才有設定檔可以匯入;有多個設定檔時每個都匯入。
- 換過 CA 時,要先移除舊的那張才能匯入新的;腳本會停下並列出是哪一張。Firefox 有設主密碼時,執行中會要你輸入。
- 缺 `libnss3-tools` 時會先問再安裝。含私鑰的檔案會拒絕。重跑不會重複匯入。
- 系統語言是中文時顯示中文,其他顯示英文。要指定時加 `--lang en` 或 `--lang zh`。
- `--check` 和 `--remove` 只看名稱是 `lab CA` 的憑證;用網頁手動匯入的名稱不同,要在瀏覽器裡刪。

要自己手動匯入,照下面做。

匯入前先確認指紋和產生 CA 時記下的一致:

```sh
openssl x509 -in <資料夾>/ca.pem -noout -subject -fingerprint -sha256
```

**Chrome、Chromium、Edge(Linux)**:三者共用 `~/.pki/nssdb`,做一次三個都生效。沒有這個資料夾而有 `~/.local/share/pki/nssdb` 時,下面指令的路徑換成後者。

- 網頁操作:設定 → 隱私權和安全性(Edge:隱私權、搜尋與服務)→ 安全性 → 管理憑證。
  - 新版介面:「本機憑證」→「自訂:由你安裝」→「受信任的憑證」→ 匯入,選 `<資料夾>/ca.pem`。
  - 舊版介面:「授權單位」分頁 → 匯入,選同一個檔案,勾「信任此憑證以識別網站」→ 確定。
  - 選檔視窗看不到隱藏資料夾時按 `Ctrl+H`。

指令操作:先關閉瀏覽器並安裝工具，再以自己的帳號匯入及確認。

```sh
sudo apt install libnss3-tools
```

```sh
certutil -d sql:$HOME/.pki/nssdb -A -t "C,," -n "lab CA" -i <資料夾>/ca.pem
certutil -d sql:$HOME/.pki/nssdb -L | grep "lab CA"
```

要取消信任時執行下列指令。

```sh
certutil -d sql:$HOME/.pki/nssdb -D -n "lab CA"
```

**Firefox**:有自己的憑證清單,要另外匯入。

- 設定 → 隱私權與安全性 → 憑證 → 檢視憑證 →「憑證機構」分頁 → 匯入,選 `ca.pem`,勾「信任由此憑證機構來識別網站」→ 確定。
- snap 版 Firefox 讀不到隱藏資料夾裡的檔案:暫時把 `ca.pem` 複製到 `~/Downloads` 匯入,匯入後刪掉這份。

**確認**:重新開啟瀏覽器,用憑證 SAN 裡有的名稱開 QTS(`https://<NAS 完整名稱>/`),網址列沒有警告、憑證檢視器顯示由這個 CA 簽發就完成。用 SAN 沒有的名稱或 IP 開還是會警告,這是正常的;SAN 清單用 `openssl x509 -in <資料夾>/server.pem -noout -ext subjectAltName` 查。

- 這只影響你自己的瀏覽器,不影響主機的 LDAP 驗證(見[主機改成驗證](#主機改成驗證))。
- 瀏覽器信任這個 CA 後,`ca.key` 外流時別人也能做出你的瀏覽器會相信的假網站,`ca.key` 的保管同上。

---

# install-nas-folders

LDAP 使用者登入後,家目錄裡直接有 NAS 上的資料夾(NFS 4.1 即時存取,不是同步)。先跑過 `install-sssd-ldap.sh`,每台機器跑一次。

```sh
bash install-nas-folders.sh --nas <NAS_IP> --personal homes:nas-home \
     --shared lab-share:nas-lab-share --shared public-share:nas-public-share \
     --host <SSH_USER>@<HOST_IP>
```

| 參數 | 使用者看到的 | NAS 上 |
|---|---|---|
| `--personal homes:nas-home` | `~/nas-home`(權限只給本人,等於 NAS 網頁上的 home) | `homes/<使用者>`,使用者第一次登入 NAS 網頁時由 NAS 建立 |
| `--shared lab-share:nas-lab-share` | `~/nas-lab-share`(NAS 權限列出的伺服器群組共用) | `lab-share` 本身,權限由 NAS 決定 |
| `--shared public-share:nas-public-share` | `~/nas-public-share`(所有人共用) | `public-share` 本身,權限由 NAS 決定 |

不帶 `--personal`/`--shared` 時預設就是上面三組(只給 `--remove-shared` 或 `--shared-group` 時不套用),掛在 `/mnt/nas/homes`、`/mnt/nas/lab-share`、`/mnt/nas/public-share`。

### 三層資料夾

| 資料夾 | 誰能用 | 說明 |
|---|---|---|
| 個人家目錄(`homes`) | 權限只給本人 | 一般使用者看不到別人的內容;不要放敏感資料(見下方說明) |
| `lab-share` | 只有 NAS 權限列出的伺服器群組與管理者,可讀寫;能登入主機不代表能用(例如專案角色沒有) | 內部資料(連線設定、安裝腳本等);一般使用者在 SMB 列表上看不到這個資料夾 |
| `public-share` | 所有 LDAP 使用者可讀寫 | 對外共用,不放內部資料 |

實際對應的群組只設定在 NAS 上,這裡不列。NFS 只看 uid/gid(`sec=sys`),所以伺服器上的權限靠 LDAP 群組編號與 NAS 的 ACL 一致。

**舊的 `share` 改名成 `lab-share`**:NAS 上原本的 `share`(內部資料)原地改名為 `lab-share`,另外新建空的 `public-share`。主機上重跑:

```sh
sudo bash install-nas-folders.sh install --nas <NAS_IP> --personal homes:nas-home \
     --shared lab-share:nas-lab-share --shared public-share:nas-public-share \
     --extra-link lab-share:nas-share --remove-shared share --yes
```

- 卸載 `/mnt/nas/share`、從 fstab 拿掉,改掛三個資料夾。
- `--extra-link lab-share:nas-share`:`~/nas-share` 暫時保留成相容連結,指到 `/mnt/nas/lab-share`(和 `~/nas-lab-share` 同一個地方,也就是原本 share 的內容),使用者下次登入時自動改指。不帶任何對應參數時預設就有這個連結。
- 之後要拿掉相容連結:重跑時不給 `--extra-link`(要給其他對應參數),或 `remove-nas-folders.sh` 整組移除。
- `--remove-shared <NAS 資料夾>` 一般用法:拿掉一個共用對應,卸載並從 fstab 拿掉,其他對應保留;使用者下次登入時刪除指向 `/mnt/nas/` 的舊連結。只給 `--remove-shared` 時不套用預設的對應。

兩種都可以重複指定,家目錄內路徑可以多層(例如 `work/nas`)。

> **不要放敏感資料**(密碼、私鑰、個資)。節點和 NAS 的管理員讀得到 `~/nas-home`。

`--personal <NAS 資料夾>:<家目錄內路徑>`:NAS 的 `homes` 掛在 `/mnt/nas/homes`(第一次存取時自動掛載)。LDAP 使用者(經由 sssd 取得、不在 `/etc/passwd` 的帳號,不看 UID 範圍)每次登入時:

- NAS 上沒有 `homes/<使用者>` 就試著用**該使用者的身分**建立(建立後設 700;root 在 NAS 端被 squash,不能代建)。NAS 的 `homes` 不讓一般使用者在最上層建立,所以實際上要先跑 [init-nas-home](#init-nas-home)
- 建立連結 `~/nas-home -> /mnt/nas/homes/<使用者>`;已有同名檔案或資料夾就不動
- 資料夾擁有者不是本人時不建連結(記錄在 `journalctl -t nas-folders`)
- 已經建好連結的人登入時不碰 NAS;NAS 連不上時跳過(2 秒),下次登入再建
- NAS 接受連線但 NFS 沒有反應時,還沒建好連結的人登入最多會多等 20 秒,之後照常登入

**用 NAS 的 `homes`(網頁上的 home 就等於 `~/nas-home`)**:`--personal homes:nas-home`。NAS 只在帳號第一次登入 NAS 時建立 `homes/<使用者>`(節點沒有權限代建),所以建好新帳號後要跑一次 [init-nas-home](#init-nas-home)(不用該帳號的密碼),節點的 `~/nas-home` 才會出現;在那之前登入節點,`journalctl -t nas-folders` 會有提示。

**撞號檢查**:NFS 只看編號。NAS 本機帳號用 uid 1000 起,群組 100 在 NAS 是 everyone、在 Ubuntu 是 users。安裝前若節點有 uid 1000–4999 的本機帳號,或群組 100 有成員,腳本會停止並提示:

先讓帳號登出，確認新 UID 未使用，再依衝突類型處理。

```sh
sudo usermod -u 5000 <帳號>
sudo gpasswd -d <帳號> users
```

**改對應**:再執行一次並給新的對應即可,同一個家目錄內路徑以新的為準;原本由腳本建立、指向 `/mnt/nas/` 下別處的連結,使用者下次登入時自動改指;不再使用的掛載會自動停用移除(使用中的保留並算失敗,處理方式同下面「換 NAS 位址」)。

`--shared` 只在登入時建立連結(例如 `~/nas-lab-share -> /mnt/nas/lab-share`),不用碰 NAS,NAS 斷線時也照樣建立。

再執行一次可以加新的資料夾(原本的保留)或換 NAS 位址;NAS 只改允許的 IP 時不用重跑。

**換 NAS 位址**(`--nas` 給新的位址,或主機名稱改指到別的 IP):`/etc/fstab` 改成新位址,連著舊位址的掛載會卸載再重掛。有程式正在使用的舊掛載**不會強制卸載**:列出「使用中」並算失敗,其他設定照樣完成。關閉那些程式後重跑,或重新開機(fstab 已是新位址)。查誰在用:`sudo fuser -vm /mnt/nas/homes`(舊 NAS 已經連不到時可能停住,直接重新開機)。

### 依群組建立連結(`--shared-group`)

```sh
bash install-nas-folders.sh --nas <NAS_IP> --shared lab-share:nas-lab-share \
     --shared-group lab-share:<群組A> --shared-group lab-share:<群組B> --host <SSH_USER>@<HOST_IP>
```

已經設定好資料夾的主機只更新群組時,只給 `--shared-group`,原本的掛載與對應(含自訂路徑)不變:

```sh
bash install-nas-folders.sh --nas <NAS_IP> --shared-group lab-share:<群組A> --host <SSH_USER>@<HOST_IP>
```

給了 `--shared`/`--personal` 就會以新的對應為準。`install-all.sh` 沒給這兩個參數時會帶它的預設對應,所以自訂過路徑的主機不要用它更新群組。`--nas` 要給和主機上 `/etc/nas-folders.conf` 相同的值,不同的值會改寫 fstab 並重新掛載。

- 登入時只有列出的群組(任一即可)的成員,家目錄裡才有該共用資料夾的連結;指向同一資料夾的相容連結套用同一條件。沒有列的資料夾和個人家目錄不受影響。
- **這不是權限控制**:掛載點仍看得到,手動建連結或直接走 `/mnt/nas/` 時,能不能打開由 NAS 權限決定。群組清單要和 NAS 上該資料夾的權限一致。
- 非成員下次登入時移除已有、指向 `/mnt/nas/` 的同名連結。查不到群組時維持原狀,安裝和 `check` 會警告。
- 改了帳號的群組後,要等 SSSD 快取更新(或在節點上 `sudo sss_cache -E`)再重新登入才生效;已開著的連線維持原本的群組。
- 對照檔是 `/etc/nas-folders-groups.conf`。重跑時沒給 `--shared-group` 就保留原本的;有給就取代該資料夾的群組;`--shared-group <資料夾>:none` 取消限制;`--remove-shared` 與 `remove-nas-folders.sh` 一併刪除。
- 群組名稱寫在站點設定檔(onboard.conf 的 `SHARED_GROUPS`),不寫進本 repo。

## NAS 端要先做(網頁)

1. 建共用資料夾(`--personal` 用 NAS 內建的 `homes`,要先在控制台啟用家目錄;`--shared` 例如 `lab-share`、`public-share`)
2. NFS 主機存取:開放這些機器,`sys`、讀寫、Squash 僅根使用者;用 [`nas-nfs-access.sh`](#nas-nfs-access) 加,不用開網頁
3. `homes` 的屬性勾「目前僅允許管理者群組存取資源回收筒」(套用時檔案服務會短暫重啟)
4. NAS 本機帳號的家目錄(例如 `homes/<管理員>`)拿掉群組 `everyone`(編號 100)那條
5. `--shared` 的資料夾:依上面三層設定(`lab-share` 只給伺服器層的群組、隱藏;`public-share` 給所有 LDAP 使用者),**刪掉預設的 Everyone**(獨立權限 → Windows 特殊權限;上方清單看不到它)

## 目標機器上做了什麼

- 安裝 `nfs-common`
- `/etc/fstab` 加一段 `# BEGIN nas-folders` … `# END nas-folders`(`nfs4 vers=4.1,hard,nosuid,nodev,_netdev,nofail,x-systemd.automount`)
- `/etc/nas-folders.conf`:對應設定
- `/etc/nas-folders-groups.conf`:依群組建立連結的對照(有給 `--shared-group` 才有)
- `/usr/local/sbin/nas-folders-login` + `/usr/share/pam-configs/nas-folders`(`pam_exec`,排在 mkhomedir 之後,只在登入時執行)。舊版安裝的機器連線結束時也會執行,移除時會記一筆 `pam_exec` 的 `exit code 127`;先用新版重跑一次 `install-nas-folders.sh`,等升級前的連線都結束、重新登入後再移除就不會

```sh
bash install-nas-folders.sh check <使用者>
```

## 移除

```sh
bash remove-nas-folders.sh --host <SSH_USER>@<HOST_IP>
sudo bash remove-nas-folders.sh here
```

停用 PAM 設定、卸載並移除 fstab 段落、刪除家目錄裡指向 `/mnt/nas/` 的連結。有程式正在使用時會停止並列出是哪個掛載,不強制卸載、不改設定,關閉程式後重跑。**NAS 上的資料不動**,`nfs-common` 保留。

讀不到 `/etc/fstab`,或檔案裡沒有 nas-folders 段落但 `/mnt/nas/` 底下仍有 NFS 掛載時,會停止移除且不改設定。若仍有掛載,請先手動 `umount` 列出的掛載點後重跑。

已知限制(#515):移除時會先檢查 `.mount` 是否已有 runtime 遮罩,再視需要暫時加上遮罩。若管理員剛好在這兩步之間(毫秒等級)手動加上同一個 runtime 遮罩,移除流程結束時會一併解除。`systemctl` 沒有能避免此情況的原子操作,需要時請重新執行 `systemctl mask --runtime <unit>`。

---

# install-home-perms

節點本機 `/home` 底下 LDAP 帳號的家目錄：擁有者是本人、群組是管理員群組、權限 `0750`。管理員群組的人進得去、列得出內容，其他使用者(包括同一個主要群組的人)進不去。只改家目錄那一層，裡面的檔案權限不動。不用 `0770`(讓管理員也能寫):家目錄群組可寫時，sshd(預設 `StrictModes yes`)會拒絕 `~/.ssh/authorized_keys`,SSH 公鑰登入會失敗。管理員要調整時用 sudo。NAS 上的家目錄(`~/nas-home`)不受影響。

依需求擇一執行。`install` 設定新舊家目錄，`apply` 只調整現有目錄，`remove` 移除 PAM 設定。

```sh
sudo bash install-home-perms.sh install --admin-group <管理員群組>
sudo bash install-home-perms.sh apply
sudo bash install-home-perms.sh remove
```

`onboard.sh` 的 `homes` 步驟會用類別的第一個 `SUDO` 群組執行 `install`;類別 `SUDO=none` 時不做。已經上線的機器跑一次 `install` 就好。`remove-sssd-ldap.sh` 移除 LDAP 時會一起拿掉這裡的 PAM 設定。

目標機器上做了什麼:

- `/etc/nas-home-perms.conf`:管理員群組名稱。
- `/usr/local/sbin/nas-home-perms`:登入時(PAM `open_session`)執行;`--all` 處理 `/home` 底下全部(`apply` 用這個)。
- `/usr/share/pam-configs/nas-home-perms`(優先順序 1,排在系統的 mkhomedir 前面):`pam_mkhomedir.so umask=0077` 建家目錄(`0700`),接著 `pam_exec` 執行上面的程式：有 ACL 時先整個拿掉(含 default),再 `0700`、把群組改成管理員群組、最後 `0750`(最後一步失敗時嘗試把群組改回，停在 `0700`)。從 `/etc/skel` 複製進新家目錄的檔案(`.bashrc` 等)也套用 `umask=0077`,是 `0600`,管理員列得出但讀不到。

只處理這樣的家目錄：帳號不在 `/etc/passwd`、`getent` 查得到;家目錄是 `/home/<一層>`、是資料夾不是連結、擁有者是本人、不在 NFS 上;群組還是帳號的主要群組(主要群組就是管理員群組的帳號不動)。登入時也會檢查，所以還沒改過的現有家目錄在下次登入時也會被改。改過一次之後就不再動，所以使用者之後自己 `chmod` 或換群組會保留(自己 `chmod 700 ~` 的話管理員也進不去)。管理員群組查不到(例如 NAS 斷線又沒有快取)時不改，下次登入再試，登入照常。

# fix-local-uid

NFS(sec=sys)只看編號。NAS 本機帳號用 uid 1000 起,群組 100 是 everyone;Ubuntu 第一個帳號也是 uid 1000,而且會加入群組 100(users)。所以兩邊的本機帳號不能用同一個編號。這支把撞號的本機帳號改號,`install-nas-folders.sh` 遇到撞號會停下來並提示用它。

```sh
bash fix-local-uid.sh --host <LDAP_USER>@<HOST_IP>
sudo bash fix-local-uid.sh here
bash fix-local-uid.sh check
```

- 對象:`/etc/passwd` 裡 uid 1000–4999 的帳號,改成 5000 起沒用過的編號(`--uid` 可改起點);群組 100 的成員移出該群組;主要群組(`id -g`)是 100 或 0 的帳號,改成自己的同名群組(沒有就建立,家目錄裡舊群組的檔案一起改)
- 每個帳號:強制登出、`usermod -u`(家目錄一起改)、本地可寫磁碟上屬於舊編號的檔案改擁有者、linger 保留;有檔案改不了就列出來並算失敗
- 中途失敗或斷線:重跑同一個指令,檢查通過後會先把沒做完的做完。動手前把帳號與新舊編號記在 `/var/lib/fix-local-uid/<帳號>`,全部做完才刪除;`check` 會列出沒做完的帳號。舊編號已經給了別的帳號時分不出檔案是誰的,會停止並提示手動處理
- 不動容器的檔案:掃描本地磁碟時不進入 `CFG_SKIP_DIRS` 列的目錄(預設 `/var/lib/docker`、`/var/lib/containerd`、`/var/lib/rancher`(K3s 與它的 local-path volume)、`/var/lib/kubelet`;在腳本最上面的預設值區塊,逗號分隔),以及從設定讀到的 docker `data-root`、k3s `data-dir`,掛在這些目錄底下的掛載點也略過。那裡是映像層與 volume,檔案屬於容器裡的使用者,不跟著主機帳號改號;併入 LDAP 時一樣略過
  - docker bind mount 的來源不會自動略過。改號或併入 LDAP 前會列出受影響的來源(含停止的容器)並另外確認,可先用 `sudo bash fix-local-uid.sh bind-mounts` 查看(可加 `--merge-to-ldap LIST`)
  - 非互動時要加 `--allow-bind-mounts` 才算同意,`--yes` 不算。只查系統的 docker,不含 rootless docker 和 K3s 的 hostPath,來源是 `/` 的不列。查詢失敗時,`here` 也要確認,從自己的電腦執行會跳過那台
  - 要略過的其他容器資料(例如改到別的路徑的 local-path)要自己加進 `CFG_SKIP_DIRS`;在家目錄裡的會被 `usermod -u` 一起改
- 不動容器的程序:容器裡 uid 1000 的程序在主機上也是 uid 1000。依 cgroup 判斷,docker、K3s 等系統容器的程序不結束;使用者自己跑的 rootless 容器仍算他的程式
- 之後新增的本機帳號也從 5000 起、不加入群組 100:`/etc/login.defs` 的 `UID_MIN`、`GID_MIN`(`useradd` 用),`/etc/adduser.conf` 的 `FIRST_UID`、`FIRST_GID`、`USERS_GID=-1`(`adduser` 用,兩個都要改)。原檔第一次修改前備份成 `<檔名>.bak-fix-local-uid`;已經設好或設得更大就不動
- **登入用的帳號不能是要改號的帳號**(例如不能用本機管理員改它自己),請用另一個有 sudo 的帳號,例如有 sudo 的 LDAP 帳號

## 併入 LDAP(`--merge-to-ldap`)

本機帳號和同名的 LDAP 帳號是同一個人時,把本機帳號併入 LDAP,之後登入就是 LDAP 帳號。這台要先裝好 LDAP(`install-sssd-ldap.sh`)。

```sh
bash fix-local-uid.sh --host <LDAP_USER>@<HOST_IP> --merge-to-ldap <NAME>[,<NAME>]
sudo bash fix-local-uid.sh here --merge-to-ldap <NAME>
```

新機器用 [`onboard/new-host.sh`](../onboard/README.md#一個指令上線) 加 `--merge-to-ldap <帳號>`，腳本會先設定 LDAP 再處理 UID。
每個列出的帳號:

- 檢查(都在修改之前):本機 `/etc/passwd` 有這個帳號(不分大小寫;這台沒有就跳過)、`getent -s sss passwd` 查得到 LDAP 帳號、不是登入用的帳號、本機家目錄和 LDAP 的 `homeDirectory` 不同時 LDAP 的路徑還不存在。不通過的機器跳過,不修改
- 結束它所有的登入與程式(先 TERM,再 KILL)
- `userdel`(**不加 `-r`**,家目錄、mail spool 保留);本機的同名主要群組沒有其他成員就刪除
- 本地可寫磁碟上屬於舊 uid 的檔案改成 LDAP 的 uid;舊主要群組是它自己的同名群組而且已刪除時,舊 gid 的檔案改成 LDAP 的主要群組。舊主要群組是 `users` 等共用群組時,檔案群組不動
- 家目錄路徑和 LDAP 的不同就搬過去
- linger 設定保留

併入在改號之前做,被併入的帳號不會先被改號。之後他用 LDAP 密碼登入,本機密碼失效;sudo 權限改由 LDAP 群組決定(本機的 `sudo` 等群組成員資格隨 `userdel` 消失)。

## 新節點的順序

依[新機器上線手冊](../onboard/README.md#一個指令上線)執行 `onboard/new-host.sh`。它會先處理 DHCP、DNS 和 NFS 允許名單，再依[步驟表](../onboard/README.md#步驟與腳本)設定並驗證節點。

既有主機若只需設定 LDAP、UID、NAS 資料夾、Syslog 和 node-exporter，並移除 LDAP 群組的 rootful Docker socket ACL，可用 [`install-all.sh`](install-all.sh)。它不處理網路保留、管理帳號、校時、Docker Engine 安裝或整機驗證。

---

# init-nas-home

NAS 不會在建立 LDAP 帳號時建家目錄,要等帳號第一次登入 NAS(網頁等)才建 `homes/<帳號>`(NAS 事件記錄可以看到「建立使用者」和「建立家目錄」是分開的兩筆,從沒登入過的帳號一直沒有家目錄)。這支在建好帳號後直接替它建好,不需要該帳號的密碼:

```sh
bash init-nas-home.sh --config <站點設定檔> --user <帳號>
bash init-nas-home.sh --nas <NAS 的 ssh 名稱> --bind-user <查詢帳號> --user <帳號>
```

- ssh 目標與查詢帳號從站點設定檔(和 `onboard.sh` 用的同一份,格式見 [onboard.conf.example](../onboard/onboard.conf.example))的 `NAS_SSH`、`SCAN_USER` 讀;沒給 `--config` 但 `onboard/onboard.conf` 存在就讀它。設定檔的 `NAS` 是給節點連 LDAP/NFS 的位址,不拿來 ssh。命令列的 `--nas`、`--bind-user` 優先。沒有 ssh 目標就停止，使用 `--user` 時也必須指定查詢帳號
- 透過 SSH 登入 NAS(要能執行 docker 的管理員帳號),用查詢帳號在 NAS 本機的 LDAP 查出 uid、gid;查詢帳號密碼執行時輸入,或 `--bind-pw-file <檔案>`,只經由 SSH 的標準輸入傳到 NAS 的 600 暫存檔,用完刪除
- 在 NAS 上跑一次性容器(`--rm --pull=never --network none`,只掛 `homes`,映像預設 `python:3.13-alpine`,NAS 上要已經有,不會自動下載),由 [`nas-mkhome.py`](nas-mkhome.py) 以 root 建立家目錄
- 家目錄:擁有者是該帳號、群組是它的主要群組、`770`,ACL 與 default ACL 都是 `user::rwx user:<uid>:rwx group::--- group:0:rwx mask::rwx other::---`,也就是 NAS 自己建的樣子再把 `group::` 收緊
- 已經存在(包含同名的檔案或連結)就不動,可以重複執行;擁有者不是該帳號時印警告。LDAP 查不到、不只一筆或大小寫不同的帳號列為失敗,其他照做
- 建立過程以 root 擁有、700 開始,先設好 ACL 才交給該帳號;中途失敗會把這次建的空目錄刪掉
- `--bind-pw-file` 的檔案不能讓其他人讀(`chmod 600`)
- 其他腳本已經知道 uid/gid 時(例如建帳號的腳本)用 `--entry <帳號>:<uid>:<gid>`,不查 LDAP、不問密碼

要恢復原狀，在腳本名稱後加 `remove`，其餘選項和建立時相同。

```sh
bash init-nas-home.sh remove --config <站點設定檔> --user <帳號>
bash init-nas-home.sh remove --nas <NAS 的 ssh 名稱> --entry <帳號>:<uid>:<gid>
```

只刪除空的家目錄，且擁有者、群組、權限、ACL 和 default ACL 都必須和建立時相同。目錄不存在也算成功。符號連結、設定不符或有資料（含隱藏檔）都會保留並列出原因，其他帳號照常處理，最後回傳非零結束碼。要刪除有資料的家目錄，請用 NAS 網頁處理。誤刪請用 NAS 快照還原。

只看目錄現在的樣子，不分是不是這支腳本建立的，所以只給要移除的帳號。帳號已經從 LDAP 刪除時查不到編號，改用 `--entry`。

帳號第一次登入 NAS 時,NAS 保留這個目錄與原有內容,補上 `.Qsync`、`Qsync` 連結與資源回收筒。這時 `getfacl` 會顯示 `group::rwx`,但這只是 POSIX 介面的顯示,實際生效的 RichACL 只有本人、`owner@`、`administrators`。同群組的網域使用者經 NFS 列不出目錄內容,也不能讀寫(2026-12-29 實測)。`homes` 最上層照 QTS 的設定。

「控制台 → 使用者 → 進階設定 → 使用者家目錄」仍要啟用,NAS 網頁上的 home 才會指到這個目錄。

---

# ldap-user

新增、刪除 LDAP 帳號，重設密碼，建立空群組與增減群組成員。在自己的電腦上執行(要有 `ldap-utils`、`python3`),用 LDAP 管理員帳號直接改 NAS 的 LDAP。NAS 網頁的「建立使用者」也可以新增帳號;需要腳本化或批次處理時用這支。

```sh
bash ldap-user.sh --nas <NAS_IP> --domain <網域> add       --user <帳號> --group <群組>,<群組>
bash ldap-user.sh --nas <NAS_IP> --domain <網域> passwd    --user <帳號>
bash ldap-user.sh --nas <NAS> --domain <網域> group-create --group <名稱> [--dry-run]
bash ldap-user.sh --nas <NAS_IP> --domain <網域> group-add --group <群組> --user <帳號>[,<帳號>...]
bash ldap-user.sh --nas <NAS_IP> --domain <網域> group-del --group <群組> --user <帳號>[,<帳號>...]
bash ldap-user.sh --nas <NAS_IP> --domain <網域> del       --user <帳號>
bash ldap-user.sh --nas <NAS_IP> --domain <網域> restore   --backup <del 匯出的 ldif 檔>
bash ldap-user.sh --nas <NAS_IP> --domain <網域> list      [--group <群組>]
```

- 管理員密碼與帳號密碼都在執行時輸入(不放在命令列),也可以用 `--admin-pw-file`、`--password-file`(權限 600)。`--dry-run` 只顯示會做什麼。
- 修改前列出要改的內容，輸入 `y` 才改;重跑不會重複做。修改前的 LDAP 查詢失敗就停止，不修改;`restore` 寫入後的確認失敗時，帳號可能已還原，請依訊息處理。
- `add`:屬性和 QTS 建立的帳號相同(objectClass、`sambaSID`、shadow 欄位，以及 QTS 也會寫的 `sambaNTPassword`、`sambaLMPassword`;對同一個密碼，兩個雜湊和 QTS 存的值相同)。帳號名稱比對不分大小寫，群組成員一律用 LDAP 裡的名稱。不能新增或刪除 `root`、`admin` 等保留名稱;由 `--bind-user` 或 `onboard/onboard.conf` 的 `SCAN_USER` 指定的查詢帳號(命令列優先，沒有預設值)只能用 `add` 第一次建立：只放主要群組、不建家目錄、不能加 `--group`,已經存在就不動，也不能 `del`。uid 與 RID 照 QTS 的計數(`cn=curid`、`sambaNextUserRid`)往後推，跳過已用的號碼;計數被別人同時改過就停止、不建立。建完呼叫 [init-nas-home](#init-nas-home) 建 NAS 家目錄：用 `--home-ssh` 的名稱 SSH 到 NAS,直接帶 `--entry <帳號>:<uid>:<gid>`,不用查詢帳號密碼(`--no-home` 不建)。失敗只警告，帳號照常建立。
- `del`:先匯出 ldif 備份(預設 `~/.local/share/nas_setup/ldap-backup/`,權限 600,含密碼雜湊;帳號 entry 與它所在群組的完整 entry),再移出所有群組、確認沒有殘留後刪除帳號。NAS 家目錄與節點上的資料不動，節點用 [cleanup-ldap-user](#清除已刪除的-ldap-使用者) 清。
- `restore`:用同一網域的 `del` 備份檔(權限 600 或 400)還原帳號、原本的 uid 與密碼雜湊。帳號名稱從備份讀，不給 `--user`。保留名稱、查詢帳號或已有同名帳號(不分大小寫)、相同 `uidNumber` 或 `sambaSID` 時會停止。備份以外的群組仍列有這個帳號時也會停止;寫入前會再查一次。
  - 主要群組(帳號的 `gidNumber`)列在備份的群組裡時，LDAP 上同編號的群組名稱要相同，不同就停止、不建立帳號;備份沒列到時，該編號要找得到群組，名稱顯示在確認訊息裡。
  - 群組要名稱和 `gidNumber` 都和備份相同才補回 `memberUid`;已在群組裡就跳過。群組被刪除、改名或重建成別的編號時會警告並跳過，不重建。帳號已還原但群組沒加完時，用 `group-add` 補加;中文或含特殊字元的群組到 NAS 網頁加。NAS 家目錄不動。
  - 還原後在各節點執行 `sudo sss_cache -E` 清除 sssd 快取。備份檔仍含密碼雜湊，腳本會保留，請自行保管或刪除。
- `passwd`:先用 `ldappasswd` 更新登入密碼(`userPassword`,NAS 存成 `{CRYPT}`),再更新 SMB 雜湊與修改時間;第二步失敗時登入密碼已經改了，用同一個密碼重跑。超過 14 字或非 ASCII 的密碼不存 LM 雜湊。
- `group-create` 一次建立一個空群組。名稱以英數字或底線開頭，其餘可用英數字、底線、點、連字號及空格，結尾不可有空格。
  - 加上 `--dry-run` 只預覽編號。GID 取自 `ou=idpoolconf` 下 `cn=curid` 的 `gidNumber`，須在 `cn=minid` 到 `cn=maxid` 之間（含兩端）。SID 由唯一一筆 `sambaDomain` 的 `sambaSID` 接上連字號與 `sambaNextUserRid` 組成。
  - 名稱與任何 `cn` 或 `uid` 重複，或 GID、SID 已被使用時，停止且不寫入。檢查 GID 時只略過上述三筆編號設定，以完整 DN 比對，不分大小寫。其他項目即使含有 `sambaUnixIdPool` 也會檢查。
  - 確認後依序更新 GID 與 RID，各自在同一筆修改中刪除舊值並加入遞增後的新值。舊值不符就停止，已更新的編號不會回退。
  - 建立後會重新查詢群組，確認 `objectClass` 包含 `top`、`posixGroup`、`sambaGroupMapping`、`sambaIdmapEntry` 和 `apple-group`，`cn` 與 `displayName` 都是指定名稱，`gidNumber` 與 `sambaSID` 符合預期，`sambaGroupType` 為 `2`，且沒有 `memberUid`。
- 不能把人移出所有帳號都在的主要群組(`--everyone-group`,預設為所有帳號的主要群組)。
- 雜湊由 `ldap-hash.py` 計算(只用 Python 標準函式庫)。
- 已知限制(2026-12-29 實測):這台 NAS 的 SMB 是 `passdb backend = smbpasswd`,LDAP 帳號(含 QTS 建的)都不能用 SMB 登入，所以 SMB 雜湊目前沒有用到;NAS 網頁登入、節點 SSH、LDAP 綁定都正常。
- NAS 換成實驗室 CA 簽的憑證後，用 `--tls-reqcert demand` 驗證 NAS 憑證。

查看完整參數。

```sh
bash ldap-user.sh --help
```

---

# restore-ldap

在 Linux 管理電腦的 repo 根目錄執行。正式 NAS 請看 [QTS 網頁還原步驟](WORKFLOW.md#從每週備份還原-ldap-資料庫)，尚未在 NAS 上實測。以下用新 OpenLDAP 容器演練。

準備 Docker，電腦要是 x86-64(ARM 主機無法建置讀取備份用的 BDB 4.8)。第一次建置 `backup/drill` 映像檔需要網路，轉檔容器不接網路。下列範例的 `ldap-test` 是已啟動的容器，要有 Bash、tar、ldap-utils，並讓 slapd 監聽容器內的 `ldapi:///`。搜尋基底要和備份相同。目標只能有搜尋基底和空的組織單位，演練期間停止其他寫入。目標最好先建好搜尋基底那一筆：完全空白的目標若匯入中途失敗，基底那筆退不掉，會回報回復失敗。

目標 OpenLDAP 的 `core`、`cosine`、`inetorgperson` 用標準版，`nis.schema` 要換成 NAS 的版本，另外依序載入 `samba.schema`、`apple_auxillary.schema`、`apple.schema`。NAS 的 `nis.schema` 讓 `gecos` 可以放中文，用標準版匯入時會停在含中文 `gecos` 的帳號。`apple.schema` 用到前一個檔的定義，少了或順序顛倒都無法啟動。用一般 SSH 帳號從新的 NAS 唯讀複製 `/etc/openldap/schema/` 裡的這四個檔到演練環境。這些檔案由 QuTS hero 內建，2027-01-02 已確認一般 SSH 帳號可讀，並在 OpenLDAP 容器載入成功。

```sh
bash ldap/restore-ldap.sh convert --backup LDAP_Backup.exp --out restored
bash ldap/restore-ldap.sh here --ldif restored/ldap.ldif --target ldap-test --root-pw-file root.pw
bash ldap/restore-ldap.sh check --backup LDAP_Backup.exp --target ldap-test \
    --root-pw-file root.pw --test-user @user.name --test-pw-file user.pw
bash ldap/restore-ldap.sh remove --target ldap-test
```

- `convert` 產生 `restored/ldap.ldif`（600），請指定新資料夾或權限 700 的資料夾，不覆寫既有檔案。LDIF 含密碼雜湊，用完請刪除。也可跳過這步，直接給 `here --backup LDAP_Backup.exp`。
- `here` 先讀取目標的 `cn=subschema`。若缺少 LDIF 用到的 `objectClass`，會列出缺少的類別名稱並停止，不寫入 LDAP。補齊後再執行一次。
- 匯入前會將目標資料匯出到私有暫存目錄，保留原有項目。匯入中斷、匯入失敗或核對失敗時，腳本會等匯入停止，依反序刪除本次確認新增成功、且 `entryUUID` 仍相同的項目，再與匯入前的匯出檔比對。其他程序新增的項目、送出新增但沒有拿到結果的項目都會保留，並回報回復失敗。回復失敗會留下目錄並顯示位置，裡面的 `done` 是已確認新增的項目，`attempted` 是結果不明的項目，請先保護檔案並人工核對。容器停掉、紀錄取不回來時不會有這兩個檔，請用同目錄的 `input`(預定新增清單)核對。
- DN 逐層比對搜尋基底，逸出的逗號不算分隔。
- `check` 唯讀比對 POSIX 帳號與群組數量、uid、uidNumber、gidNumber、成員與密碼雜湊，只印數量和 ok 或 NG。登入測試的兩個參數可一起省略。`user.name` 只放一個帳號，兩個密碼檔各放一行、權限 600。預設管理員為 `cn=admin,dc=example,dc=com`（dc 依備份決定），可用 `--root-dn` 指定。
- `--target` 只接受容器名稱或 `ldaps://ldap.example.com`，不接受 `ldapi://`、`ldap://` 或自訂埠。連線至 LDAPS 需在管理電腦安裝 ldap-utils 並加 `--ca ca.pem` 驗證憑證。
- `remove` 只清理帶有對應 `nas.restore-ldap.target` 標籤的暫時容器與 volume，保留目標服務和資料。

---

# nas-nfs-access

把主機的 IP 加進或移出 NAS 共用資料夾的 NFS 主機存取名單,一次可以給多個 IP,只登入一次。在管理用電腦上執行,經由 `--ssh` 連進 NAS,在 NAS 上用 NAS 管理員帳號呼叫網頁的 API(和網頁「共用資料夾 → NFS 主機存取」同一個設定),NAS 依這個設定重寫 `/etc/exports`。`onboard.sh` 做到 `folders` 時會自動呼叫(見 [onboard](../onboard/README.md))。

```sh
bash nas-nfs-access.sh add    --config <站點設定檔> --ip <HOST_IP> [--ip <HOST_IP> ...]
bash nas-nfs-access.sh remove --config <站點設定檔> --ip <HOST_IP> [--ip <HOST_IP> ...]
bash nas-nfs-access.sh list   --config <站點設定檔>
bash nas-nfs-access.sh add    --nas <NAS_IP> --user <NAS 管理員> --ip <HOST_IP>
```

執行時在終端機依序問:

```text
NAS 帳號 [<預設帳號>]:
NAS <帳號> 的密碼:
```

| 參數 | 說明 |
|---|---|
| `--ip <IP>` | 主機 IP,可重複或用逗號 `a,b`;重複的只算一次 |
| `--config <檔案>` | 站點設定檔(例如 `network/add-host.sh` 用的那份),讀 `NAS_SSH`(沒給 `--nas` 時,取 ssh 設定的 HostName)與 `NAS_USER`(預設帳號) |
| `--nas <位址>` | NAS 位址或 ssh 設定名稱,優先於設定檔;用在備份檔名與 DNS 反查 |
| `--user <帳號>` | 預設帳號,優先於設定檔的 `NAS_USER`;有終端機時仍會問,直接 Enter 就用預設值;沒有終端機時直接用它 |
| `--share a,b` | 資料夾,預設 `homes,lab-share,public-share` |
| `--password-file <檔案>` | 管理員密碼檔(權限 600);沒給就在終端機輸入(不顯示) |
| `--ssh <名稱>` | 連進 NAS 的 ssh 名稱(要能執行 docker 的管理員帳號),呼叫網頁 API 和改回根目錄 ACL 都用它,預設是設定檔的 `NAS_SSH`,再來是 `--nas` |
| `--image <映像>` | 改回根目錄 ACL 用的容器映像,預設 `python:3.13-alpine`(NAS 上要已經有,不會下載) |
| `--backup-dir <目錄>` | 改之前的設定存放處,預設 `~/.local/state/nas-nfs-access` |
| `--dry-run` | 只列出會改什麼 |
| `--yes` | 不再確認 |

`add` 與 `remove` 會先在 NAS 上建立鎖 `/tmp/nas-nfs-access.lock`,做完刪掉自己的那一個。同時有兩份在執行時(包含從不同電腦),後來的最多等 600 秒(可用環境變數 `NFS_LOCK_WAIT` 改秒數),不會互相蓋掉。執行中斷電或斷線時鎖可能留著,下次執行會停下並說明怎麼刪。

`list` 的輸出(名稱先用 NAS 的 DNS 反查，查不到用本機解析，都查不到只顯示 IP):

```text
三個資料夾的清單相同(homes、lab-share、public-share),共 3 台:
  <主機一> (<位址一>)
  <主機二> (<位址二>)
  <位址三>
```

清單不同時，每個資料夾分開列：

```text
homes(共 2 台):
  <主機一> (<位址一>)
  <主機二> (<位址二>)
lab-share(共 1 台):
  <主機一> (<位址一>)
```

- `add`:新的每一筆照名單第一筆的選項(讀寫、Squash 僅根使用者、匿名 65534、`sys`);已經在名單裡的 IP 不改,可以重複執行。多個 IP 時每個資料夾只寫一次。
- `remove`:只拿掉給的 IP,其他主機各自的選項不變;不在名單裡的不改;名單會變空時停止(空名單在 QTS 的意思不明,不冒險)。
- 先讀出每個資料夾的設定並檢查,任何一個沒開 NFS、讀不到、各欄位筆數和 IP 數不同,全部都不改。
- 改之前每個資料夾的設定存成 `<時間>-<NAS>-<程序編號>-<資料夾>.pre.xml`(600,不覆寫既有檔案);每改一個就讀回比對,不一致就停,後面的不改,印出已經改好的資料夾、狀態不明的那一個(可能已改了一部分),以及備份位置。改好的不會自動改回。
- `remove` 的 IP 落在名單裡某個網段(例如 `/24`)時停止:只拿掉單一筆,主機仍可經由網段存取。
- 讀回只比對 IP 名單和資料夾名稱,其他選項沒有逐一比對。

### 根目錄 ACL

QTS 存 NFS 設定時,會照網頁上的共用資料夾權限重寫資料夾本身(根目錄)的 ACL,蓋掉網頁上設不出來的權限。所以要改的資料夾,在存檔前先經由 `--ssh` 用一次性容器(`--rm --network none`,只掛這些資料夾)讀下根目錄的 POSIX ACL,存成 `<時間>-<NAS>-<程序編號>-<資料夾>.root-acl`(600);每個資料夾存檔後馬上寫回並讀回比對。

- 讀不到(ssh 連不上、沒有 docker、映像不在 NAS 上)時,全部都不改。
- 寫回或比對失敗時停止,後面的資料夾不改。這時 NFS 名單已經改了,根目錄要手動改回:`.root-acl` 的內容是 `<資料夾>=<access>:<default>`(base64 的 `system.posix_acl_access`、`system.posix_acl_default`),用一次性 root 容器寫回那兩個 xattr。
- 只處理這次有改到的資料夾;`--dry-run`、`list` 和不用改的情況都不會讀寫根目錄 ACL。
- 回應的資料夾名稱不對、缺少任何欄位、欄位有空值時,全部都不改。
- 新的一筆照名單第一筆的選項;第一筆如果是權限比較大的主機(例如 `no_root_squash`),新主機也會一樣,先在網頁上確認第一筆。
- 讀出和寫回之間如果有人在網頁上改了同一個資料夾,那次的修改會被蓋掉;不要同時從網頁和腳本改。
- `remove` 會拿掉同一個 IP 的每一筆;名單裡的網段只認 `a.b.c.d/nn`,`*` 或遮罩寫法認不出來。
- 帳號要是 NAS 管理員;腳本本身沒有預設帳號,預設值來自 `--user` 或設定檔的 `NAS_USER`,兩者都沒有又沒有終端機時停止。
- NAS 登入回應要求兩步驟驗證時,腳本說明原因後停止,不重試,不改任何設定。
- 登入、讀名單、寫名單都在同一條 ssh 連線裡。密碼(base64)和 session 編號經由這條連線的標準輸入送到 NAS 上的 curl,不出現在工作站或 NAS 的命令列,也不寫進檔案。
- 結束時不登出,session 等 NAS 自然過期。
- 任何一個資料夾寫回的內容超過 60000 字元(名單非常長)時,改之前就停止,全部都不改。
- ssh 連不上 NAS 時停止,不登入,全部都不改。寫入途中 NAS 上的 curl 失敗或沒有回應時,不再送出後面的要求,先關掉這條連線(最多等 40 秒讓 NAS 上還在跑的要求結束,之後強制結束),再改回這個資料夾的根目錄 ACL,然後停止。
- 還原:備份檔裡的 `allowIp` 等欄位就是改之前的值,用 `add`/`remove` 改回,或在網頁上照著填。

---

# install-docker-access

> **已停用(#64)。** 現在一般 LDAP 帳號改用 [rootless docker](#install-rootless-docker),rootful socket 只留給本機 `docker` 群組(管理帳號)與系統服務。這支只用 `remove` 拿掉舊的 ACL;`onboard` 的 `docker` 步驟、`install-all.sh` 第 6 步預設都改成 `remove`。

讓所有 LDAP 帳號在節點上直接用 docker(不用 sudo)。先跑過 `install-sssd-ldap.sh`,機器上要已經有 docker。

> **能連 docker socket 就等同 root 權限。** 設定後,所有能登入這台機器的 LDAP 帳號實質上都有這台的 root 權限(#9 的做法)。

```sh
bash install-docker-access.sh --host <SSH_USER>@<HOST_IP>
sudo bash install-docker-access.sh install
bash install-docker-access.sh check
```

登入用的帳號要有 sudo(本機管理員或有 sudo 的 LDAP 帳號)。`--group <名稱>` 換成別的 LDAP 群組,預設為所有帳號的主要群組。可以重複執行,結果相同,已設定的 drop-in 與 ACL 不再修改。有機器被跳過(例如沒有 docker)或失敗時結束碼是 1,`install-all.sh` 會停在第 6 步。

`install-all.sh` 第 6 步預設執行 `--remove`(`CFG_DOCKER_ACCESS=remove`);設成 1 才會用預設群組安裝。

## 做法

- `docker.socket` 加 drop-in `/etc/systemd/system/docker.socket.d/ldap-docker-access.conf`:socket 建立後(`ExecStartPost=`)用 `setfacl` 加一條 POSIX ACL,讓該群組可以讀寫 `/run/docker.sock`
- socket 原本的 `root:docker 0660` 不變,本機 `docker` 群組的成員照常可用
- 群組在安裝時換成數字 gid 寫進 drop-in(開機時 docker.socket 比 sssd 早起來,用名稱會查不到)
- 安裝時直接對現有的 socket 加 ACL,**不重啟 docker**,容器不受影響;已登入的人不用重新登入
- 缺 `acl` 套件就自動安裝
- `ExecStartPost=` 失敗不會讓 docker.socket 起不來(本機使用者照常可用),用 `check` 看 ACL 有沒有加上

不改 `SocketGroup=`(只能一個群組,本機 `docker` 群組成員會失去權限),也不用 `pam_group`(只對經過該 PAM auth stack 的登入有效,systemd --user 等拿不到)。

## 已知限制

| 項目 | 說明 |
|---|---|
| `id` 看不到 docker | 權限來自 socket 的 ACL,不是群組;`getfacl /run/docker.sock` 會看到 `group:<所有帳號的主要群組>:rw-`，例如 `group:Domain\040Users:rw-` |
| 預設給所有 LDAP 帳號(所有帳號的主要群組) | 用得到 docker 的前提是能登入這台主機，登入由 sssd 的 `simple_allow_groups` 決定。只在 Wi-Fi 群組的人登入不了，所以也用不到 docker。`onboard/verify.sh` 會檢查所有帳號的主要群組不在登入、sudo 的設定 |
| 只支援 systemd 的 docker.socket | dockerd 要用 `-H fd://`(Ubuntu 的 docker.io、docker-ce 預設如此);dockerd 自己建 socket 時不適用 |
| gid 改了要重跑 | LDAP 群組的 gid 寫死在 drop-in;群組 gid 變了重跑一次即可(舊 gid 的 ACL 會拿掉) |

## 移除

```sh
bash install-docker-access.sh --remove --host <SSH_USER>@<HOST_IP>
sudo bash install-docker-access.sh remove
```

- 先拿掉 socket 上**所有**額外的使用者、群組 ACL(rootful socket 只應該是 `root:docker 0660`),沒有 drop-in 也會檢查,再確認拿乾淨了才刪 drop-in
- ACL 拿不掉(`setfacl` 失敗或沒有)時停止、結束碼非零,drop-in 保留,修好後重跑 `remove`
- `remove`(和遠端的 `--remove`)不接受 `--group`,給了就停止(拿掉的是全部額外 ACL);`install` 不接受 `--remove`
- 讀不到 `docker.socket` 的路徑時檢查 `/run/docker.sock`;`getfacl` 失敗時停止,不刪 drop-in
- drop-in 已刪但 systemd 還載入著(上次 `daemon-reload` 失敗)時,重跑會再 reload;reload 失敗就停
- `daemon-reload` 之後重新讀 socket 路徑,再清一次 ACL(reload 前 `docker.socket` 被重建時,舊 drop-in 可能又加回 ACL),並確認 systemd 已不再載入 drop-in;讀不到載入的 drop-in 時當成還載入著,reload 後仍讀不到就停
- 最後確認 socket 是 `root:docker 660`,不是就停、結束碼非零(沒有 drop-in 也沒有 ACL 時一樣檢查)
- 移除後要完全撤權,另排維護時段:重啟 `docker.socket`/`docker`(斷掉既有連線,容器依 restart policy 重啟),並用管理帳號 `docker ps -a` 盤點 LDAP 帳號留下的容器
- 同樣不重啟 docker。`acl` 套件保留

---

# install-rootless-docker

讓一般 LDAP 帳號在節點上用**自己的** rootless docker daemon。rootful docker(`/run/docker.sock`,`root:docker 0660`)只留給本機 `docker` 群組的管理帳號與系統服務(nas-node-exporter)。決定見 #64,可行性實測見 #203,資源量測見 #65。

```sh
bash install-rootless-docker.sh remote --host <SSH_USER>@<HOST_IP>
sudo bash install-rootless-docker.sh here
sudo bash install-rootless-docker.sh check [--user <LDAP 帳號>]
sudo bash install-rootless-docker.sh subid --user <LDAP 帳號> [--restart]
sudo bash install-rootless-docker.sh linger --user <LDAP 帳號> [--off]
sudo bash install-rootless-docker.sh remove
```

`onboard` 的 `rootless` 步驟就是 `here`;`verify` 會跑 `check`(有 `LDAP_CHECK_USER` 時帶 `--user`)。

## 設計

| 項目 | 做法 | 依據 |
|---|---|---|
| 誰用 rootless | uid 在 LDAP 範圍(1000000 起,上限見下)、不在本機 `docker` 群組、已配 subuid/subgid 的帳號 | #64 決定 |
| rootful socket | 拿掉 #9 的 ACL(`install-docker-access.sh remove`),只剩 `root:docker 0660` | #64 決定 |
| user unit | 直接部署 `/etc/systemd/user/docker.service`,**不用** `dockerd-rootless-setuptool.sh` | #203:Ubuntu `docker.io` 的 setuptool 在 `$BIN/docker version` 中止(`/usr/share/docker.io/contrib/docker: not found`),後面的 `enable` 沒執行 |
| unit 內容 | 和 #65/#203 實測時 setuptool 產生的相同:`Type=notify`、`Delegate=yes`、`Restart=always`、`StartLimitBurst=3`;`DOCKERD_ROOTLESS_ROOTLESSKIT_NET=slirp4netns`、`PORT_DRIVER=builtin`(實測的 rootlesskit 參數);`ExecStart` 是套件裡的 `dockerd-rootless.sh`(`dpkg -L` 找) | #64、#65 實測 |
| 誰會啟動 | unit 有 `ExecCondition=/usr/local/sbin/lab-rootless-docker eligible`,管理帳號、系統帳號就算誤啟動也會略過 | |
| data-root | `/var/lib/rootless-docker/<uid>`(`--data-root`),上層 root `0711`、每人一層 `0700` 擁有者是本人 | 家目錄若是 NFS,不能放 overlay 儲存;放本機磁碟 |
| cgroup 委派 | `/etc/systemd/system/user@.service.d/rootless-docker-delegate.conf`:`Delegate=cpu cpuset io memory pids`,新的 user manager 才生效 | #64 決定 3、#203 沒有 cpuset/io |
| `DOCKER_HOST` | `/etc/profile.d/rootless-docker.sh` 對 rootless 帳號設成 `unix:///run/user/<uid>/docker.sock`;已經有 `DOCKER_HOST` 時不動 | |
| `docker` 指令 | `/usr/local/bin/docker` 連到 `/usr/local/sbin/lab-rootless-docker`:rootless 帳號沒設 `DOCKER_HOST`/`DOCKER_CONTEXT` 時指向自己的 socket,socket 不在就 `systemctl --user enable --now docker` 再等 socket;其他帳號(root、管理帳號)直接執行 `/usr/bin/docker` | |
| `docker-clean` 指令 | [`docker-clean.sh`](docker-clean.sh)：使用者清理自己的 rootless docker，用法見 [USAGE.md](../USAGE.md#清理-docker-空間)。不接受 root，不會自動執行，也不會連到系統 docker。預設裝系統一份 `/usr/local/bin/docker-clean`，由 `here` 一起裝；已部署的主機可以只執行 `sudo bash docker-clean.sh install`。移除用 `sudo docker-clean remove`。使用者也能自己裝在 `~/.local/bin`，兩種的程式相同 | #752 決定 |
| GPU | **不改** `/etc/nvidia-container-runtime/config.toml`(全域設定,改 `no-cgroups` 會影響 rootful 與 k3s 的 GPU);rootless 的 GPU 由 `gpu/install-rootless-gpu.sh`(CDI)設定;有 GPU 的機器 `here`/`check` 依有沒有設定好(`/etc/tmpfiles.d/nas-rootless-gpu.conf` 加上 `/etc/cdi` 或 `/var/run/cdi` 有 `nvidia.com/gpu` 的 spec)提示 `--device nvidia.com/gpu=all`,或提示管理員執行該腳本 | x86、Jetson 實機 OK |
| AppArmor | 不改。Ubuntu 26.04 的 `apparmor` 套件內建 `/etc/apparmor.d/rootlesskit`(路徑 `/usr/bin/rootlesskit`),`kernel.apparmor_restrict_unprivileged_userns=1` 時不用調整就能啟動;`check` 只回報狀態 | #64 實測 |

## 套件來源

- 先用 `dpkg -S "$(command -v dockerd)"` 判斷 docker 是哪個套件。節點統一用 Docker 官方的 docker-ce(#266,由 `onboard/docker-engine.sh` 安裝);Ubuntu `docker.io` 仍然支援。
- **Ubuntu `docker.io`**:從 Ubuntu archive 裝 `uidmap rootlesskit slirp4netns dbus-user-session acl`(已有的不再裝;`acl` 是 `check`/`verify` 讀 socket ACL 用的 `getfacl`)。`dockerd-rootless.sh` 在 `/usr/share/docker.io/contrib/`。實驗室機器經公司網路連得到 Ubuntu archive,不用準備。
- **docker-ce**:`docker-ce-rootless-extras` 只在 download.docker.com,`onboard/docker-engine.sh` 會一起裝。連不到 docker.com 的機器,在管理用電腦下載**和 docker-ce 同版本**的 `docker-ce-rootless-extras_*.deb`,用 `--stage DIR` 帶過去(onboard 是 `--stage` 的 `rootless/` 子資料夾)。`here` 用 `dpkg-deb -f` 讀每個 deb 的 `Package`、`Version`、`Architecture`,只用 `Version` 等於已裝 `docker-ce`(含 epoch)、架構等於 `dpkg --print-architecture`(或 `all`)的那個,不看檔名排序;沒有就停止,不改任何檔案。相對路徑會換成絕對路徑給 `apt-get`。`uidmap slirp4netns dbus-user-session acl` 一樣從 Ubuntu archive 裝;這些都已經裝好時不跑 `apt-get update`(機器上若還留著連不到的 docker.com 來源,`update` 會失敗)。
- 22.04 的 Ubuntu `rootlesskit` 是 0.14.6(26.04 是 2.0.2),搭配 docker 29 的 `dockerd-rootless.sh` 能不能動**未實測**,pilot 時要確認。

## subuid/subgid 怎麼配

- 公式:`start = 2000000000 + (uid − 1000000) × 65536`,長度 65536,subuid 和 subgid 相同,以 **uid** 當 key(例如 `1000005:2000327680:65536`)。
- 範圍在所有 LDAP uid、gid(1000000 起)與本機常見的 `100000:65536` 之上,不會重疊;每台機器算出來都一樣,不用協調。
- 上限:uid 最大 **1002247**(第 2248 個帳號,範圍結束在 2147324928)。範圍不碰 systemd `docs/UIDS-GIDS.md` 的 foreign UID 範圍(2147352576 起,v258)與 2^31 以上(有些程式把 uid 當有號數)。超過就拒絕,`check --user` 會列 NG。
- **在每個帳號的 user manager 啟動前配**,不是由管理員給清單:`/etc/systemd/system/user@.service.d/rootless-docker-prepare.conf` 加 `ExecStartPre=+-/bin/bash -p /usr/local/sbin/lab-rootless-docker prepare %i`。
  - 新的 LDAP 帳號第一次登入任何一台就能用,不用回頭在 11 台重跑腳本;ssh、桌面登入、linger 開機帶起的 user manager 都會經過 `user@.service`。
  - 公式固定,所以「登入時才配」和「事先配」結果一樣。
  - **不用 PAM(`pam_exec`)**:PAM 會把使用者能控制的環境(例如 gdm 的 `pam_env user_readenv=1` 讀 `~/.pam_environment`)交給以 root 執行的程式,`BASH_ENV`、`PATH`、`LD_PRELOAD` 都可能被利用(#242 審查 H3,已在容器重現)。`ExecStartPre=+` 由 systemd 以 root 執行,環境是 systemd 的,不含使用者的設定;另外用 `bash -p`(不讀 `BASH_ENV`/`ENV`),`prepare` 一開始就把 `PATH` 設成固定值。
  - `-` 前綴:失敗也不會讓 user manager 起不來。
  - subuid 與 subgid **一起判斷**:任一邊衝突就兩邊都不寫。同一個 uid 已經有**別的**範圍(例如之前手動測試留下的)或和別人重疊時不覆蓋,寫 syslog,`check --user` 列 NG。只有兩邊都是公式算出的那一行,才算 rootless 帳號。
  - 鎖檔放在 root 專用的 `/run/rootless-docker/`(0700),一般使用者不能先建檔卡住(#242 審查 H4)。
  - 讀 `/etc/subuid`、`/etc/subgid` 失敗(檔案不存在算空的)時兩邊都不寫;最後一行沒有換行時先補換行再加;寫完重新確認兩邊都有那一行。
  - 不用 shadow 的 `/etc/subuid.lock`:`usermod --add-subuids` 只管本機 passwd 的帳號,LDAP 帳號不會經過它;萬一和 `useradd` 同時改檔把這行蓋掉,下次啟動 user manager 時會重新配。
  - 同時建立 `/var/lib/rootless-docker/<uid>`(0700),並預設開 linger(見下節)。
- 想事先配(例如要開 linger 的帳號)用 `subid --user`。
- **安裝前就在跑的 user manager**(安裝時已登入或已開 linger 的帳號)不會經過 `ExecStartPre`。`here` 會列出正在跑的 `user@<uid>.service`(列不出來就停止),只處理 LDAP 範圍、不在 docker 群組、還沒有公式那一行或還沒有 data-root 的帳號:
  - 補配 subuid/subgid、建 data-root;範圍衝突或建不起來時只警告,不碰那個 user manager。
  - 對它 `daemon-reload`(讓它看到 docker 的 user unit),照預設開 linger。subuid 是 `newuidmap` 執行時才讀,所以不用重啟就能用 rootless docker。
  - **不自動重啟**:有沒有程式在跑,從 unit 的狀態判斷不可靠(oneshot 在 `activating`、tmux 的 scope 是 `abandoned`、判斷完到重啟之間使用者還能開新的程式),重啟會停掉它底下所有的服務、scope、D-Bus 和容器。所以只提示:cgroup 委派(`--memory`、`--cpus` 等)要等 user manager 重新啟動才生效;開著 linger 時登出不會停掉它,要等重新開機,或管理員確認那個帳號沒有程式在跑後執行 `subid --user <帳號> --restart`。
  - 已經配好的帳號(例如已經在用 rootless daemon 的人)不重啟,所以重跑 `here` 不會停掉別人的容器;只有 docker 的 user unit 內容有變(例如 `dockerd-rootless.sh` 換了位置)時對它 `daemon-reload`,讓它看到新的 unit。
  - 對使用者的 user manager 執行的 `systemctl --user -M` 都有 10 秒 timeout,使用者自己卡住的 manager 不會讓 `here` 停住。
  - 注意:`systemctl --user -M <帳號>@` 在對方的 user manager 沒在跑時會把它啟動(會經過 `prepare`、開 linger),不是唯讀的檢查。
- `subid --user` 對單一帳號:數字 uid 會換成帳號名稱;user manager 正在跑時只 `daemon-reload` 並提示,不開 linger(要開用 `linger`)。`--restart` 才重啟,docker 群組的帳號、還沒執行過 `here` 的機器拒絕重啟。
- `here` 每次都 `systemctl daemon-reload`(檔案沒變也做),上次 reload 失敗或中斷時重跑就能補上。`check` 對每個正在跑的 `user@<uid>.service` 確認 `DropInPaths` 有這兩個 drop-in、`NeedDaemonReload=no`,不符或列不出 user manager 時列 NG;沒有正在跑的 user manager 時只提示沒有確認。
- `check` 的「本機 docker 群組沒有 LDAP 帳號」:docker 群組明列的成員查不到(例如 LDAP 暫時連不到)時列 NG,不當成沒有;sssd 是 `enumerate = false`,`getent passwd` 列不出所有 LDAP 帳號,所以主要群組改成確認 docker 群組的 gid 小於 `/etc/sssd/sssd.conf` 每個 domain 的 `min_id`(sssd 不接受 uid 或主要 gid 在範圍外的帳號;沒寫 `min_id` 算 1),做不到時列 NG。沒有 `sssd.conf` 時不檢查這項。`onboard/verify.sh` 的 docker 檢查用同樣的規則。
- `check --user`:帳號還沒登入過這台(沒有 subuid 那一行、沒有 data-root、沒有 `/run/user/<uid>/bus`,也沒有衝突)時只提示,不列 NG;登入過但還沒用過 docker(沒有 `docker.sock`、`systemctl --user is-enabled docker.service` 明確回 `disabled`)時也只提示;enable 了卻沒有 socket,或查不到狀態(逾時、user manager 沒回應)時列 NG。
- `check` 要用 root 執行(`runuser` 檢查別的帳號需要 root)。另外會確認 `/etc/pam.d` 沒有舊版留下、呼叫這支腳本的行,`getfacl` 讀得到 socket 的 ACL(讀不到列 NG,不當成沒有 ACL),有 `dbus-user-session`,`user.max_user_namespaces`、`kernel.unprivileged_userns_clone` 不是 0。
- 舊版用 PAM 的機器重跑 `here`(或 `remove`)時,有 `/usr/share/pam-configs/rootless-docker` 就先 `pam-auth-update --remove rootless-docker`,再直接檢查 `/etc/pam.d/*` 的內容;不管 profile 在不在,只要還有呼叫 `lab-rootless-docker pam` 的行(例如 `pam-auth-update` 因本機修改沒有更新)就停止,不裝也不刪任何檔案,要手動刪掉那幾行再重跑(#242 再審 M-1)。
- `check --user` 以該帳號身分執行 `docker info` 時,用 root 建的空 `DOCKER_CONFIG`(不執行帳號自己的 `~/.docker/cli-plugins`)、`setsid`(沒有管理者的終端機)、stdin 是 `/dev/null`、15 秒 timeout(假的 `docker.sock` 不會讓 `check`/`verify` 卡住)(#242 再審 H-1)。
- `prepare` 配不到 subuid/subgid 時不建 data-root。
- `check` 會唯讀確認 sssd 沒開 `ldap_id_mapping`、`max_id` 沒碰到 subuid 範圍(#242 審查);uid 超過上限的帳號 `check --user` 列 NG,`prepare` 寫 syslog,不會默默略過。

## daemon 什麼時候啟動、linger

- 不全域 enable,第一次執行 `docker` 時才 `systemctl --user --no-block enable --now docker`,再等 socket 最多 20 秒(unit 是 `TimeoutSec=0`,不加 `--no-block` 會一直等)。沒用過 docker 的人沒有常駐行程。用過之後,每次登入都會帶起 daemon。`docker --version`、`-v`、`--help`、`help`、不帶參數不會啟動 daemon。`sudo -u` 之類沒有 `XDG_RUNTIME_DIR` 時,包裝程式在要替 rootless 帳號啟動 daemon 時補上 `/run/user/<uid>`;root 與管理帳號不補。
- Ubuntu 的 rootlesskit(2.0.2、0.14.6)早於 2.1.0,不支援 socket activation(#65),所以不用 `.socket`。
- **linger 預設開**(#64 決定 2,owner 2026-12-23 確認:使用者多半跑長時間的工作):
  - rootless 帳號的 user manager 啟動前,`prepare` 在背景執行 `loginctl enable-linger`,不等它完成,所以不會擋登入。已經開的不再呼叫,docker 群組、本機帳號不開。自動開的帳號記在 `/etc/rootless-docker/auto-linger`,`remove` 時關掉。
  - 登出後 daemon 和容器繼續跑;開機時,用過 docker(已 enable)的人會自動啟動,沒用過的人只有 user manager。
  - 成本:#65 實測每人常駐約 149 MiB(PSS,docker 相關約 125 MiB,user manager 等約 24 MiB),每個容器另加約 9 MiB。30Gi 的 NUC 上 20 人約 9.7%。
  - 個別關掉:`linger --user NAME --off`,帳號會記在 `/etc/rootless-docker/no-linger`,之後登入也不會再自動開;`linger --user NAME` 重新開並從清單拿掉。`--user` 給數字 uid 時,先換成帳號名稱再記錄;清單照字面比對整行。
  - `remove` 關掉自動開的 linger(`auto-linger`),管理員用 `linger --user` 手動開或關過的帳號會從 `auto-linger` 拿掉,`remove` 不動它。名單用 `/run/rootless-docker/linger.lock` 鎖住,登入時的 `prepare` 和管理指令不會互相蓋掉:`prepare` 拿到鎖後重新確認 `no-linger`,背景的 `enable-linger` 也在鎖裡再確認一次才執行;`linger --off` 在鎖裡關 linger,關成功(或 linger 已經不在)才從 `auto-linger` 拿掉,失敗就停止並保留,`remove` 之後還會再試。更新名單失敗就停止,不清空清單。
  - **開機時 sssd 或 NAS 還沒好**(#624，在 24.04 VM 用真的 sssd、LDAP 伺服器、rootless docker 重開機實測):

    | 開機時的狀況 | 不處理時 | 結果 |
    |---|---|---|
    | 正常，或 sssd 晚 40 秒才好 | 正常 | 使用者服務與 `--restart always` 的容器都會起來 |
    | 連不到 NAS，sssd 有快取 | 正常 | 同上 |
    | 連不到 NAS，也沒有快取 | systemd 查不到帳號就放棄，NAS 恢復後也不會再試 | 由下面的服務補啟動 |
    | sssd 沒起來 | `user@<uid>` 變成 failed，sssd 恢復後要等本人登入 | 由下面的服務補啟動 |

    `here` 會裝 `lab-rootless-linger.service`：開機後每 60 秒檢查開了 linger 的 rootless 帳號，沒在跑的就補啟動，全部在跑就結束，最多試一天。查得到帳號卻起不來的（例如 PAM 拒絕）試 5 次就放棄，sssd 沒在跑時不計次。本機帳號不處理。這段期間要停某個帳號的服務用 `linger --user NAME --off`，只用 `systemctl stop user@<uid>` 會再被拉起來。升級時重跑 `here` 只啟用、不立刻執行，下次開機才生效。
- 沒開 linger:最後一個 session 結束時 user manager 停止,`/run/user/<uid>` 刪除,容器跟著停(#65 實測)。

## 限制

| 項目 | 說明 |
|---|---|
| 1024 以下的 port | 開不了(#203 實測 80 不行、8080 可以) |
| `--network host` | 進的是 RootlessKit 的 network namespace,看不到主機網卡(#64 實測:容器裡只看得到 RootlessKit 的 `tap0`,位址是 slirp4netns 內建的私有網段);docker 29.5 以前都是這樣 |
| ROS 2 跨機器 | multicast discovery 不通;CycloneDDS `Peers` + `ExternalNetworkAddress` + 固定 `ParticipantIndex` + publish UDP port 才通(#64 實測) |
| GPU | 用 `--device nvidia.com/gpu=all`;docker 29.2 以前的機器 `--gpus all` 不走 CDI,rootless 會失敗 |
| 儲存 | 每人一份 image 與 overlay 儲存在 `/var/lib/rootless-docker/<uid>`,不和 rootful 或其他人共用(#65:`ros:jazzy` 每人約 1.24 GiB)。磁碟用量算在 `/var`,不在家目錄,用 `sudo du -sh /var/lib/rootless-docker/*` 看 |
| `daemon.json` | 不要在 `~/.config/docker/daemon.json` 設 `data-root`:和 unit 的 `--data-root` 衝突,dockerd 會起不來 |
| 自己跑過 setuptool | `~/.config/systemd/user/docker.service` 會蓋過系統的 unit(data-root 回到 `~/.local/share/docker`);刪掉那個檔案再 `systemctl --user daemon-reload` |
| `DOCKER_HOST` | 只有 login shell 會讀 `/etc/profile.d`(已設 `DOCKER_HOST` 或 `DOCKER_CONTEXT` 時不動);fish、非 login shell、IDE 直接連 socket 的工具要自己設 `DOCKER_HOST=unix:///run/user/$(id -u)/docker.sock`。`docker` 指令本身不受影響(包裝程式會設) |
| 限制資源 | `--memory`、`--cpus` 要 cgroup 委派;委派設定在使用者下次啟動 user manager(全部登出再登入)後生效 |
| 連續重啟 | 60 秒內 restart 超過 3 次會 `start-limit-hit`,先 `systemctl --user reset-failed docker`(#65) |
| 掛載檔案的擁有者 | 容器內 root 對應到使用者本人，在掛載目錄建立的檔案由本人擁有。其他 UID（例如 `--user 1000:1000`）對應到 subuid，寫入只有本人可寫的目錄會遇到 `permission denied`。需要時用容器內 root 或調整目錄權限。 |
| `--privileged` | 容器取得 user namespace 內的全部 capability，看得到主機的 `/dev` 裝置節點，也能修改容器自己的網路。存取主機檔案仍只有使用者本人的權限，讀不到 `/etc/shadow`、寫不進 `/etc`，不會變成主機 root。 |
| 已實測 | 上述兩項於 2026-12-30 在 NUC 上以 LDAP 帳號實測。Jetson 的 arm64 與 GPU 也已[實測](../gpu/README.md#jetson)。 |
| 未實測 | k3s 同機的互動、22.04、`user@.service` 的 `ExecStartPre` 裡背景執行 `loginctl` 在實機的行為 |

## 切換步驟

1. 先在一台 NUC pilot(獨立審查之後):`here`,用一個測試 LDAP 帳號登入 → `docker run --rm busybox true`、`docker compose`、`--memory`,`check --user` 全部 OK。
2. 確認 rootful 沒受影響:管理帳號 `docker ps`、nas-node-exporter 的 9100、k3s 的 pod。`monitor/client` 的 node-exporter 腳本固定用 `DOCKER_HOST=unix:///var/run/docker.sock`(rootful),不會被包裝程式導到執行帳號的 rootless daemon(#242 審查 B-H4)。
3. 公告使用者:image 要重新 pull、port 要 ≥ 1024、GPU 用 `--device nvidia.com/gpu=all`、舊容器在 rootful 上(由管理員協助搬)。另外說明轉換空窗:第 5 步拿掉 ACL 後,已登入的人由 `here` 補 subuid,可以直接用 rootless docker;`--memory`、`--cpus` 要等他們的 user manager 重新啟動(重新開機,或管理員確認後 `subid --user <帳號> --restart`)。
4. 每台執行 `here`(或 `onboard --from rootless --until docker`,onboard 先裝 rootless 再拿掉 ACL)。
5. 拿掉 rootful ACL:`install-docker-access.sh remove`(onboard 的 `docker` 步驟)。拿掉後,LDAP 帳號不能再建立新的 rootful 連線,不用重新登入;rootful 上的容器由管理帳號管理。要完全撤權,另排時段重啟 docker 並盤點容器(見 [install-docker-access 的移除](#install-docker-access))。
6. `verify`(或 `check --user`)確認 LDAP 帳號碰不到 rootful socket、自己的 daemon 有回應。

## 移除

`remove`:
- 先拿掉 profile.d、user unit、`user@.service` 的兩個 drop-in、`/usr/local/bin/docker` 並 `daemon-reload`(失敗就停),之後登入或執行 `docker` 不會再配 subuid、開 linger 或帶起 daemon。只刪這支腳本裝的檔案:`here` 記在 `/etc/rootless-docker/managed.sha256` 有紀錄的檔案,認雜湊相同,或內容和這一版用目前的 `dockerd-rootless.sh` 路徑產生的完全相同(`here` 寫完新檔、還沒更新雜湊就中斷時,重跑能接著做);沒有紀錄的(這個版本之前部署的)才比對內容是否和這支腳本產生的**完全相同**。管理員改過的保留並警告。
- 再停掉每個 LDAP 帳號還在跑的 rootless daemon(`systemctl --user -M <帳號>@ stop docker.service`,**容器會停**),每個最多等 90 秒。只停 `FragmentPath` 是 `/etc/systemd/user/docker.service` 的;帳號自己裝的 `~/.config/systemd/user/docker.service` 保留並提示。查不到來源或停不下來時,其他步驟照做,最後結束碼非零,重跑 `remove` 會再試。
- 關掉 `auto-linger` 記錄的 linger;關不掉(而且 `/var/lib/systemd/linger/<帳號>` 還在)的帳號留在 `auto-linger`,結束碼非零,重跑會再試。
- 全部成功才刪 `/usr/local/sbin/lab-rootless-docker`。
- `here` 也一樣:目標位置已經有別人的檔案(含斷掉的連結、內容和這支腳本產生的不同)時停止,不覆蓋(#242 審查 M8)。`/usr/local/sbin/lab-rootless-docker` 是這支腳本本身,舊版內容不同,只確認是這個專案的腳本就更新。
- 保留:`/etc/subuid`、`/etc/subgid` 的範圍(data-root 裡的檔案屬於這些 id)、`/var/lib/rootless-docker` 的資料、套件、`no-linger` 清單。要刪某個人的資料,由那個人執行 `rootlesskit rm -rf` 或管理員確認後手動刪。已刪除的 LDAP 帳號由 [`cleanup-ldap-user.sh`](#清除已刪除的-ldap-使用者) 清除。

## 測試

```sh
ldap/test/run.sh
ldap/test/run.sh ldap/test/install-rootless-docker.bats
```

`ldap/test/run.sh` 轉給根目錄的 `test/run.sh`(映像檔有 `python3`,部分 ldap 測試要用),在沒有網路的容器裡執行,repo 唯讀掛載。`apt-get`、`dpkg`、`systemctl`、`loginctl`、`rootlesskit` 等用假指令代替;帳號、`/etc/subuid`、socket 的 ACL、`runuser` 是真的。容器裡跑不了 rootless daemon,daemon 本身的行為以 #64、#65、#203 的實機結果為準。

# sssd-reconnect

NAS 的 LDAP 停過再恢復後,各主機的 sssd 可能一直停在 Offline(只靠快取,新登入、改過的密碼都不能用)。這支在你自己的電腦上一次檢查多台,只對 Offline 的主機清快取並重啟 sssd。完整的停擺處理流程看 [WORKFLOW.md 的「LDAP 停了怎麼檢查與恢復」](WORKFLOW.md#ldap-停了怎麼檢查與恢復)。

```sh
cd ldap
bash sssd-reconnect.sh --user <LDAP 帳號> --dry-run <主機1> <主機2> ...
bash sssd-reconnect.sh --user <LDAP 帳號> --inventory hosts.txt
```

- 主機可以用參數、`--hosts a,b`、或 `--inventory` 清單檔(一行一台,`#` 後面是註解),名稱照 `~/.ssh/config` 的寫法。
- ssh 固定用金鑰(BatchMode,不會停下來問 ssh 密碼)、不配終端機;`--login`、`--identity`、`--ssh-opt` 可以另外指定帳號、私鑰和其他選項。
- 執行前輸入登入帳號(`--login`,沒給就是 ssh 設定的帳號)的 sudo 密碼;只經由 ssh 的標準輸入交給 `sudo -S`,不會出現在命令列。第一台回報密碼錯誤就停止,避免帳號被鎖。沒有終端機時用 `--password-stdin`。
- `--user` 給一個應該查得到的 LDAP 帳號(不能是純數字),用 `getent -s sss passwd` 只查 sssd(本機帳號不算)。
- `--dry-run` 照樣連線、查狀態和帳號,但不清任何快取、不重啟。先跑一次看哪些主機要重連。因為不清快取,停擺期間沒人查詢過的主機可能還顯示 Online;實際執行時會先清掉 `--user` 的快取再查一次,所以判斷比較準。
- `--all`:Online 的主機也清快取並重啟。還原 LDAP 資料庫後用,讓各主機丟掉舊的帳號資料。

每台做的事:

| 情況 | 做什麼 |
|---|---|
| sssd 沒在執行、沒有 `sssctl` | 只列出,不動作(這不是 LDAP 停擺造成的,要另外查) |
| 每個網域都 Online | 不動作,只驗證帳號 |
| 有網域 Offline,或查不到狀態 | Offline:`sss_cache -E`(失敗也繼續)→ `systemctl restart sssd` → 最多等 `--wait` 秒(預設 30)回到 Online 而且查得到帳號。查不到狀態:不動作,列為失敗 |

最後每台印一列:`| 主機 | 之前 | 動作 | 之後 | 帳號 <--user> | 結果 |`。結果 `OK` = Online 而且查得到帳號;動作「已重啟」代表重啟了但在 `--wait` 內沒恢復。所有欄位值看 `--help`。

結束碼:0 全部 OK;3 有主機連不上、密碼錯誤或 sudo 失敗;2 其他不是 OK 的情況(含 `--dry-run` 發現要重連);1 參數錯誤。同時有 3 和 2 時回 3。

在 repo 根目錄測試，ssh、sudo、sssctl、systemctl 都用模擬指令，不連線到主機。

```sh
bash test/run.sh ldap/test/sssd-reconnect.bats
```
