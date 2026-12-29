# install-sssd-ldap

> 日常操作流程(新增節點、新增/刪除使用者、備份等)看 [WORKFLOW.md](WORKFLOW.md)。

讓 Debian/Ubuntu 機器(CI runner 主機、叢集節點等)用 **NAS 內建 LDAP** 的帳號登入(sssd)。

## 目錄

- [install-sssd-ldap](#install-sssd-ldap)
  - [用法:在你自己的電腦上執行,不帶參數](#用法在你自己的電腦上執行不帶參數)
    - [密碼怎麼處理](#密碼怎麼處理)
  - [帳號:`ldap-reader`](#帳號ldap-reader)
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
- [LDAP 憑證驗證(自建 CA)](#ldap-憑證驗證自建-ca)
  - [產生 CA 與 NAS 憑證](#產生-ca-與-nas-憑證)
  - [NAS 匯入](#nas-匯入)
  - [主機改成驗證](#主機改成驗證)
  - [換發與到期](#換發與到期)
  - [讓瀏覽器信任實驗室 CA](#讓瀏覽器信任實驗室-ca)
- [install-nas-folders](#install-nas-folders)
  - [三層資料夾](#三層資料夾)
  - [NAS 端要先做(網頁)](#nas-端要先做網頁)
  - [目標機器上做了什麼](#目標機器上做了什麼)
  - [移除](#移除-1)
- [fix-local-uid](#fix-local-uid)
  - [併入 LDAP(`--merge-to-ldap`)](#併入-ldap--merge-to-ldap)
  - [新節點的順序](#新節點的順序)
- [init-nas-home](#init-nas-home)
- [ldap-user](#ldap-user)
- [fix-homes](#fix-homes)
- [nas-nfs-access](#nas-nfs-access)
  - [根目錄 ACL](#根目錄-acl)
- [nas-user-restrict](#nas-user-restrict)
- [install-docker-access](#install-docker-access)
  - [做法](#做法)
  - [已知限制](#已知限制-1)
  - [移除](#移除-2)
- [sssd-reconnect](#sssd-reconnect)

## 用法:在你自己的電腦上執行,不帶參數

```sh
bash install-sssd-ldap.sh
```

依序問你(**按 y 之前任何目標機器都不會被修改**):

1. **NAS** `[SCAN_USER@]IP`(SCAN_USER 可省略;IP 可用 ssh 設定名稱),再輸入 **LDAP 網域**(NAS「LDAP 伺服器」頁的「完整網域名稱」)。沒有預設值。
2. **查詢用的 LDAP 帳號**(不是登入目標機器的帳號):預設 `ldap-reader`,再輸入密碼。登入失敗(帳號不存在或密碼錯)可以重輸,最多 3 次。
3. **勾選可登入的群組**(複選),再勾選其中哪些可以 sudo。
4. **目標機器** `[SSH_USER@]IP`(SSH_USER 可省略;IP 可用 ssh 設定名稱),再輸入密碼;可以接著加第二台、第三台(共用同一組群組選擇)。
5. 逐台檢查:密碼 SSH 能登入、sudo 可用、**目標機器自己連得到 NAS:636**。不通的列為 SKIP,不會被修改。
6. 顯示摘要,輸入 `y` 後全自動:複製腳本到目標機器的私人暫存目錄、用 sudo 安裝設定、刪除暫存目錄。

你的電腦需要:`ldap-utils`(`sudo apt install ldap-utils`)、OpenSSH ≥ 8.4。不需要 root,**目標機器不需要 SSH 金鑰**。

### 密碼怎麼處理

- 單獨執行時所有密碼都是當下輸入;經 `install-all.sh` 執行時由它傳入(可用 `--password-stdin` 從標準輸入給)。都不出現在命令列(`ps` 看不到)。只有查詢帳號的密碼會寫進目標機器的 `sssd.conf`(見[帳號:`ldap-reader`](#帳號ldap-reader)),其他密碼不寫進設定。
- SSH 透過 askpass 輔助程式從 600 暫存檔讀密碼;每台目標機器只建立一條連線、只認證一次,後續動作都共用。
- sudo 密碼用 `sudo -S` 從 stdin 給。
- 你電腦上的暫存目錄在結束時刪除(含中途失敗、Ctrl-C)。查詢帳號密碼用檔案傳到目標機器的私人暫存目錄，安裝腳本一開始讀完就刪;部署中斷時你的電腦會再連過去刪整個目錄。只有檔案剛傳完、安裝還沒開始時網路斷線會留下，腳本會印出路徑請你手動刪。
- 按 Ctrl-C(或收到中斷訊號)會清理後停止整批，不會繼續做下一台;沒做完的機器用 `--host` 重跑。
- 第一次連某台目標機器會自動接受它的 host key 並印出指紋(`accept-new`)。

## 帳號:`ldap-reader`

查群組的帳號**同時是 sssd 平常查使用者用的 bind 帳號**,密碼會存在每台目標機器的 `/etc/sssd/sssd.conf`(只有 root 讀得到)。在開放 docker 的節點上，能用 docker 的人等同 root,**也讀得到**，所以要把這個密碼當成節點使用者都可能拿到，不要和其他帳號共用。NAS 的 LDAP 不允許匿名查詢,所以需要這個帳號。

因為密碼會放在每台機器上,腳本會**拒絕**:

- `admin`(不分大小寫)
- 任何屬於群組的帳號(含主要群組，`Domain Users` 除外);群組查詢失敗也會停止，不會當成沒有群組

這樣密碼就算外流，也只能查 LDAP 目錄，登不進任何節點。NAS 上不要給它共用資料夾或應用程式的權限。

密碼外流或要更換時，用 `ldap-user.sh passwd --user ldap-reader` 改密碼，再更新所有用到它的地方:

1. 節點：對每台重跑 `install-sssd-ldap.sh`。改完到重跑之間，節點查不到 LDAP,只能用離線快取登入。
2. Wi-Fi(RADIUS):改 `Container/wifi-radius/secrets/ldap_bind_pw`,再重新啟動 `wifi-radius` 容器(見 [radius/README.md](../radius/README.md))。沒改之前 Wi-Fi 都登不進去。
3. Zabbix:改 `Container/monitor/zabbix/secrets/ldap_bind_password`,再重跑 `zabbix-setup`(見 [monitor/zabbix/README.md](../monitor/zabbix/README.md))。沒改之前 Zabbix 網頁的 LDAP 帳號登不進去。

## 執行前必須先做

1. **建立 `ldap-reader`**:用 `ldap-user.sh add --user ldap-reader`(見 [ldap-user](#ldap-user)),它只會在所有帳號的主要群組。**不要用 NAS 網頁的「建立使用者」**(實測會讓 NAS 的 LDAP 伺服器被停用),也不要把它加進任何群組。
2. **目標機器自己要連得到 NAS:636**,而且之後每次有人登入都要連。
3. 目標機器的 sshd 要允許密碼登入(腳本不改 sshd)。腳本本身就是用密碼 SSH 登入目標機器,不允許的話檢查階段就會失敗並跳過。
4. 目標機器**不要有和 LDAP 使用者同名的本機帳號**。檢查階段發現就中止,不修改任何機器;處理方式見[同名的本機帳號](#同名的本機帳號)。

## 同名的本機帳號

節點的 nsswitch 是 `passwd: files systemd sss`,PAM 是 `pam_unix` 再 `pam_sss`,所以目標機器的 `/etc/passwd` 有和 LDAP 使用者同名的本機帳號時:

- 登入後一律是本機帳號(本機 uid、本機家目錄),不是 LDAP 帳號
- 本機密碼和 LDAP 密碼都能登入
- NAS 上停用這個 LDAP 帳號擋不住他登入節點
- NFS 用的是本機 uid,和 NAS 上的 LDAP uid 對不上

所以 `install-sssd-ldap.sh` 檢查階段會拿目標機器的 `/etc/passwd` 和**全部 LDAP 使用者**(`ou=people` 的 `posixAccount`,不只可登入群組的成員)比對,不分大小寫;有同名就中止,不修改任何機器。依情況擇一處理後重跑:

| 情況 | 處理 |
|---|---|
| 同一個人 | 加 `--merge-to-ldap <NAME>[,<NAME>]`:第 1 步放行這些帳號,第 2 步 `fix-local-uid.sh` 把本機帳號[併入 LDAP](#併入-ldap--merge-to-ldap) |
| 不同人 | 改名其中一邊(本機帳號用 `usermod -l`,或在 NAS 改 LDAP 帳號)|

名稱不同但是同一個人(資料搬到 LDAP 帳號)、或沒人用的本機帳號，見 [WORKFLOW.md 1-C](WORKFLOW.md#1-c-已經在用的節點本機帳號換成-ldap-帳號)。

`--merge-to-ldap` 不能包含 `install-all.sh` 的 `--ldap-admin`(第 2 步要用它登入,登入後會是本機帳號,不能併入自己);這種情況改用另一個有 sudo 的 LDAP 帳號當 `--ldap-admin`。

## 群組建議

| 機器類型 | 可登入 | sudo |
|---|---|---|
| runner 機器 | `lab-admins` | `lab-admins` |
| 一般叢集節點 | `lab-admins`, `lab-users` | `lab-admins` |
| GPU 機器 | `lab-admins`, `lab-gpu` | `lab-admins` |
| K3s master | `lab-admins` | `lab-admins` |

`Domain Users`(所有人都在裡面)和名稱有空格的群組不會列出。

## 帶參數(跳過對應的問題;單獨執行時密碼一律當下輸入)

單獨執行時沒有密碼參數，要在終端機當下輸入。不用終端機(自動化、批次)時改用 `install-all.sh --password-stdin -y`,密碼從標準輸入給(見[新節點的順序](#新節點的順序))。

```sh
bash install-sssd-ldap.sh --nas <SCAN_USER>@<NAS_IP> --domain <LDAP_DOMAIN> \
     --host <SSH_USER>@<HOST_IP>,<SSH_HOST_ALIAS> \
     --allow-groups lab-admins --sudo-groups lab-admins
```

| 參數 | 說明 |
|---|---|
| `--nas [SCAN_USER@]IP` | NAS 位址與查詢用的 LDAP 帳號。IP 可用 `~/.ssh/config` 的名稱(只取 `HostName`,**不取 ssh 的 `User`**,因為那是 NAS 本機帳號,不是 LDAP 帳號)。沒寫 SCAN_USER 會問,預設 `ldap-reader` |
| `--domain DOMAIN` | LDAP 網域(NAS「LDAP 伺服器」頁的「完整網域名稱」),base DN 由此推出 |
| `--host [SSH_USER@]IP` | 目標機器,可重複或用逗號分隔。IP 可用 `~/.ssh/config` 的名稱;沒寫 SSH_USER 時用 ssh 設定的 `User`,再沒有就是你的使用者名稱 |
| `--allow-groups LIST` | 可登入群組,跳過選單 |
| `--sudo-groups LIST` | sudo 群組(`""` = 不給),跳過選單 |
| `--merge-to-ldap LIST` | 這些同名本機帳號不中止(逗號分隔),之後要用 `fix-local-uid.sh --merge-to-ldap` 併入 LDAP;名稱不是 LDAP 使用者就中止 |

NAS 位址與網域**沒有寫死在腳本裡**,沒給參數就會詢問。

## 其他用法(在目標機器上直接執行)

```sh
bash install-sssd-ldap.sh install       # 同樣的問題,只裝這一台
bash install-sssd-ldap.sh check <使用者> # 唯讀檢查
```

## 移除

```sh
bash remove-sssd-ldap.sh --host <SSH_USER>@<HOST_IP>   # 在你的電腦執行,流程同安裝
sudo bash remove-sssd-ldap.sh here                      # 或在目標機器上直接執行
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

會先用查詢帳號確認這個使用者在 NAS 上已經刪除(還在就停止),再逐台列出要清的內容,重新輸入名稱確認後才刪。清除範圍同 `userdel -r`:執行中的程式、`/home/<使用者>`、mail spool、cron / at 排程、systemd linger、sssd 快取、公鑰離線期限用的登入時間;其他地方屬於他的檔案不動。節點連不到 NAS 時 sssd 快取清不掉(他仍可能用離線快取登入),那台會列為失敗，連線恢復後再跑一次。

**他用 docker 建的容器不會清，也不會列出來**:docker 不記錄容器是誰建的，腳本無法可靠判斷。容器由 root 的 dockerd 執行，`restart: always` 的在刪帳號、重開機後照樣會跑,`unless-stopped` 的只要沒被手動停掉也一樣。清除**之前**先在每台節點看有沒有掛載他家目錄的容器(這只找得到有掛載的，其他的要問本人或看映像檔、名稱):

```sh
sudo docker ps -aq | xargs -r sudo docker inspect \
    -f '{{.Name}} restart={{.HostConfig.RestartPolicy.Name}} user={{.Config.User}}{{range .Mounts}} {{.Source}}{{end}}' \
    | grep -E '/(home|homes)/<帳號>( |/|$)'
```

確認不要的用 `sudo docker rm -f <容器>` 刪掉。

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
| 憑證不驗證 | 預設 `allow`:**有加密,但不驗證對方身分**。NAS 原廠憑證是自簽、沒有 SAN,`demand` 會失敗;改用自建 CA,見[LDAP 憑證驗證](#ldap-憑證驗證自建-ca)。`install-sssd-ldap.sh`、`install-all.sh`、`cleanup-ldap-user.sh` 都有 `--tls-reqcert` |
| host key | 第一次連線自動接受(`accept-new`),同網段可接受;之後 key 變了會拒絕 |
| 改密碼 | `chpass_provider = none`(節點上 `passwd` 不能改)。使用者自己到 NAS 網頁「登入與安全性 → 密碼」改，或管理員在 LDAP 伺服器頁改;連得到 NAS 的節點登入馬上用新密碼;連不到時，離線快取仍認上次在那台登入成功的密碼 |
| SSH 公鑰 | NAS 的 LDAP schema 沒有 `ldapPublicKey`,公鑰放各機 `~/.ssh/authorized_keys` |
| sudo | NAS 的 LDAP schema 沒有 `sudoRole`,sudo 只能用各機 `sudoers.d` |
| SMB | NAS 的 SMB 是 `passdb backend = smbpasswd`,LDAP 帳號(含 QTS 建的)不能用 SMB 登入 NAS(2026-12-29 實測)。NAS 網頁、節點 SSH、NFS 掛載的資料夾不受影響 |
| 離線登入 | `cache_credentials = true`,節點連不到 NAS 時，30 天內在那台用密碼連線登入過的人仍可用密碼登入，見[離線登入期限](#離線登入期限)。不要離線登入就加 `--no-cache-credentials`,連不到 NAS 時密碼和 SSH 公鑰都登不進去 |

### 離線登入期限

`[pam]` 的 `offline_credentials_expiration = 30`,單位是天。節點連不到 NAS 時:

- 從**這個人上次在這台、連得到 NAS 時用密碼登入成功**起算 30 天，每人每台分開算，不是從斷線那天算。離線登入不會延長期限;連得到 NAS 時再用密碼登入一次就重新起算。
- 期限內，已刪除的帳號、已改掉的舊密碼仍然有效。
- 超過期限，密碼登不進去，NAS 恢復連線後才行。NAS 停機或節點離線超過 30 天時，用節點的本機管理帳號登入。
- SSH 公鑰(`~/.ssh/authorized_keys`)用同一個期限:sshd 登入時連不到 NAS,從這個人上次在這台、連得到 NAS 時登入成功起算(密碼或公鑰都算，取比較新的那次),超過 `offline_credentials_expiration` 天就拒絕。密碼的時間讀 sssd 快取的 `lastOnlineAuth`;公鑰登入 sssd 不會記，由檢查程式在連得到 NAS、在 LDAP 查得到這個人時記在 `/var/lib/ldap-offline-key/<使用者>`(root 擁有，目錄 700、檔案 600;不是這樣的目錄或檔案不讀也不寫)。不在可登入群組的人用公鑰嘗試時也會記，但登入仍被 `pam_sss` 拒絕，斷線時也一樣被群組檢查擋下。天數讀 sssd.conf 與 `/etc/sssd/conf.d/*.conf`(後者優先;和 sssd 一樣只讀 root 擁有、擁有者可讀、group 和其他人沒有權限的檔;片段有語法錯誤時 sssd 只用 sssd.conf,檢查程式不會跟著改);改了設定要重啟 sssd,兩邊才會一致。
  - 規則和 sssd 的密碼一樣：期限是 0 或沒設定時不過期，但仍要有線上登入紀錄;`cache_credentials` 不是 `true` 時，連不到 NAS 就拒絕;天數格式看不懂(含前導零，sssd 會當成八進位)、讀不到設定或快取時拒絕。
  - 只用公鑰的人不用另外打密碼：連得到 NAS 時用公鑰登入就會重新起算。從沒在這台連得到 NAS 時登入過(密碼、公鑰都沒有)的人，連不到 NAS 時登不進去。
  - 公鑰重新起算只影響公鑰;sssd 的密碼期限仍只從上次線上密碼登入算，所以只用公鑰的人斷線時改用密碼會被拒。
  - 公鑰離線登入不會延長期限(只在連得到 NAS 時記)。
  - 連得到 NAS 時公鑰不受期限限制。「連得到」是用 sssd.conf 的查詢帳號與 TLS 設定真的在 LDAP 查得到這個人;NAS 上已經沒有這個帳號就拒絕。連不上、逾時、查詢帳號密碼不對算連不到;LDAP 回報其他錯誤，或 sssd.conf 的查詢帳號、密碼、搜尋基底、`ldap_uri` 不完整時拒絕。NAS 開著但查詢帳號密碼不對也算連不到。NAS 剛恢復、sssd 還沒重新連上的那段時間(最長約 1 小時),公鑰已經算連得到，密碼還在用離線規則。
  - 只管 sshd(PAM 服務名稱是 `sshd`、`UsePAM yes`),SSH 的密碼登入也會經過同一個檢查，結果和 sssd 的密碼規則相同(LDAP 回報連線以外的錯誤時，密碼登入也會被拒);本機帳號、其他服務在 PAM 那層就跳過，檢查程式壞掉也不影響它們。cron 不受影響;sudo 要輸入密碼時，照密碼的期限。
  - 查詢帳號的密碼不是明文(`ldap_default_authtok_type = obfuscated_password`)、沒設，或搜尋基底用了 `?` 語法時，LDAP 帳號的 SSH 登入全部拒絕。安裝腳本寫的設定不受影響。
  - 天數超過 24855 時拒絕(sssd 計算會溢位)。
  - 只看 sssd.conf 的第一個網域;登入名稱只接受英數字與 `._-`(第一個字不能是 `.`、`-`),不支援 `帳號@網域` 的寫法;`case_sensitive = preserving` 時，登入名稱大小寫要和 LDAP 一樣。
  - 期限內已刪除的帳號仍可用公鑰登入，所以刪帳號後仍要對每台跑 [`cleanup-ldap-user.sh`](#清除已刪除的-ldap-使用者)。
  - 檢查程式是 `/usr/local/sbin/ldap-offline-key-check`,由 PAM(`/usr/share/pam-configs/ldap-offline-key`)呼叫;拒絕時寫進 auth log(`ldap-offline-key-check`)。`remove-sssd-ldap.sh` 會先停用 PAM 設定再刪掉它與 `/var/lib/ldap-offline-key`;`cleanup-ldap-user.sh` 會刪掉那個人的時間檔。
- 既有節點要重跑 `install-sssd-ldap.sh` 才會生效(公鑰的檢查也是);之前登入過的人，照原本的上次登入時間算。

---

# LDAP 憑證驗證(自建 CA)

主機連 NAS 的 LDAP 時要確認對方真的是 NAS,否則同網段有人假裝成 NAS 就能收到密碼。做法是實驗室自己建一個 LDAP 專用的 CA(和 Wi-Fi 的 CA 分開),簽一張寫有 NAS 名稱的憑證匯入 NAS,主機只相信這個 CA 簽的憑證。

使用者登入方式不變,還是同一組帳密;只有主機多做一個檢查。

## 產生 CA 與 NAS 憑證

在你的電腦執行(openssl 在 docker 裡跑):

```sh
bash ldap/make-ldap-ca.sh --out <資料夾> --dns <NAS 完整名稱>,<NAS 短名稱> --ip <NAS 的 IP>,127.0.0.1
```

- `--dns`、`--ip` 要包含**所有用戶端連 NAS 時用的名稱與 IP**(主機 `sssd.conf` 的 `ldap_uri`、管理腳本用的名稱)。沒寫進去的名稱,驗證會失敗。
- `127.0.0.1`:RADIUS 容器用 `ldaps://127.0.0.1` 連 NAS 自己。
- 產生 `ca.key`(CA 私鑰)、`ca.pem`(CA 憑證)、`server.key`、`server.pem`(NAS 用)。資料夾權限 700,私鑰 600。
- **`ca.key` 不能上傳到 NAS、主機或 GitHub**。只留在你的電腦與加密備份,換發 NAS 憑證要用它。外流的話別人可以做出主機會相信的假 NAS,要整個重做並重新安裝到每台主機。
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

1. 另外開一個 SSH 連線到主機並 `sudo -i` 留著,出問題時用它還原。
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
   `check` 通過、LDAP 帳號用密碼登入得了才算完成。不通過就在留著的連線執行 `bash /tmp/install-ldap-ca.sh remove` 改回。
4. 刪掉暫存檔:`ssh <主機> rm -f /tmp/install-ldap-ca.sh /tmp/ca.pem`。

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

- NAS 憑證 825 天、CA 10 年。到期後所有主機的 LDAP 都會連不上(只剩離線快取)。
- 換發 NAS 憑證(沿用 CA 與名稱,主機不用重裝):
  ```sh
  bash ldap/make-ldap-ca.sh --out <資料夾> --renew
  ```
  再照[NAS 匯入](#nas-匯入)匯入。給 `--dns` 會取代全部名稱、給 `--ip` 會取代全部 IP,沒給的那一種沿用原本的(RADIUS 需要 `127.0.0.1`)。
- 還沒有自動提醒。`install-ldap-ca.sh check` 在剩 30 天內會列為問題;產生時把到期日記下來,提早換。

## 讓瀏覽器信任實驗室 CA

NAS 換成這張憑證後,QTS 網頁(443)在還沒信任 CA 的瀏覽器會出現「連線不是私人連線」。在自己的電腦做一次就不會再警告。只匯入產生 CA 時的 `ca.pem`(CA 憑證),**不要匯入、也不要複製 `ca.key`**。

匯入前先確認指紋和產生 CA 時記下的一致:

```sh
openssl x509 -in <資料夾>/ca.pem -noout -subject -fingerprint -sha256
```

**Chrome、Chromium、Edge(Linux)**:三者共用 `~/.pki/nssdb`,做一次三個都生效。

- 網頁操作:設定 → 隱私權和安全性(Edge:隱私權、搜尋與服務)→ 安全性 → 管理憑證。
  - 新版介面:「本機憑證」→「自訂:由你安裝」→「受信任的憑證」→ 匯入,選 `<資料夾>/ca.pem`。
  - 舊版介面:「授權單位」分頁 → 匯入,選同一個檔案,勾「信任此憑證以識別網站」→ 確定。
  - 選檔視窗看不到隱藏資料夾時按 `Ctrl+H`。
- 指令(要先 `sudo apt install libnss3-tools`,瀏覽器先關掉):
  ```sh
  certutil -d sql:$HOME/.pki/nssdb -A -t "C,," -n "lab CA" -i <資料夾>/ca.pem
  certutil -d sql:$HOME/.pki/nssdb -L | grep "lab CA"
  ```
  取消信任:`certutil -d sql:$HOME/.pki/nssdb -D -n "lab CA"`。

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
| `--shared lab-share:nas-lab-share` | `~/nas-lab-share`(伺服器使用者共用) | `lab-share` 本身,權限由 NAS 決定 |
| `--shared public-share:nas-public-share` | `~/nas-public-share`(所有人共用) | `public-share` 本身,權限由 NAS 決定 |

不帶 `--personal`/`--shared` 時預設就是上面三組,掛在 `/mnt/nas/homes`、`/mnt/nas/lab-share`、`/mnt/nas/public-share`。

### 三層資料夾

| 資料夾 | 誰能用 | 說明 |
|---|---|---|
| 個人家目錄(`homes`) | 權限只給本人 | 一般使用者看不到內容;擋不住節點的 root 和能用 docker 的人(見下方說明) |
| `lab-share` | 只有伺服器層(能登入實驗室主機的群組)與管理者,可讀寫 | 內部資料(連線設定、安裝腳本等);一般使用者在 SMB 列表上看不到這個資料夾 |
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

> **「權限只給本人」擋不住節點的 root。** NFS 用 `sec=sys`,NAS 只看節點送來的 uid/gid,不驗證身分;Squash 只把 uid/gid 0(root)換成匿名身分。節點上的 root 可以切換成任何人的 uid,就讀寫得到他的 `~/nas-home`。[`install-docker-access.sh`](#install-docker-access) 讓所有 LDAP 帳號能用 docker,等同 root,所以每個能登入節點的人技術上都做得到。不要放敏感資料。

`--personal <NAS 資料夾>:<家目錄內路徑>`:NAS 的 `homes` 掛在 `/mnt/nas/homes`(第一次存取時自動掛載)。LDAP 使用者(經由 sssd 取得、不在 `/etc/passwd` 的帳號,不看 UID 範圍)每次登入時:

- NAS 上沒有 `homes/<使用者>` 就試著用**該使用者的身分**建立(建立後設 700;root 在 NAS 端被 squash,不能代建)。NAS 的 `homes` 不讓一般使用者在最上層建立,所以實際上要先跑 [init-nas-home](#init-nas-home)
- 建立連結 `~/nas-home -> /mnt/nas/homes/<使用者>`;已有同名檔案或資料夾就不動
- 資料夾擁有者不是本人時不建連結(記錄在 `journalctl -t nas-folders`)
- 已經建好連結的人登入時不碰 NAS;NAS 連不上時跳過(2 秒),下次登入再建
- NAS 接受連線但 NFS 沒有反應時,還沒建好連結的人登入最多會多等 20 秒,之後照常登入

**用 NAS 的 `homes`(網頁上的 home 就等於 `~/nas-home`)**:`--personal homes:nas-home`。NAS 只在帳號第一次登入 NAS 時建立 `homes/<使用者>`(節點沒有權限代建),所以建好新帳號後要跑一次 [init-nas-home](#init-nas-home)(不用該帳號的密碼),節點的 `~/nas-home` 才會出現;在那之前登入節點,`journalctl -t nas-folders` 會有提示。

**撞號檢查**:NFS 只看編號。NAS 本機帳號用 uid 1000 起,群組 100 在 NAS 是 everyone、在 Ubuntu 是 users。安裝前若節點有 uid 1000–4999 的本機帳號,或群組 100 有成員,腳本會停止並提示:

```sh
sudo usermod -u 5000 <帳號>     # 帳號先登出;家目錄檔案會一起改
sudo gpasswd -d <帳號> users
```

**改對應**:再執行一次並給新的對應即可,同一個家目錄內路徑以新的為準;原本由腳本建立、指向 `/mnt/nas/` 下別處的連結,使用者下次登入時自動改指;不再使用的掛載會自動停用移除。

`--shared` 只在登入時建立連結(例如 `~/nas-lab-share -> /mnt/nas/lab-share`),不用碰 NAS,NAS 斷線時也照樣建立。

再執行一次可以加新的資料夾(原本的保留)或換 NAS 位址;NAS 只改允許的 IP 時不用重跑。

## NAS 端要先做(網頁)

1. 建共用資料夾(`--personal` 用 NAS 內建的 `homes`,要先在控制台啟用家目錄;`--shared` 例如 `lab-share`、`public-share`)
2. NFS 主機存取:開放這些機器,`sys`、讀寫、Squash 僅根使用者;用 [`nas-nfs-access.sh`](#nas-nfs-access) 加,不用開網頁
3. `homes` 的屬性勾「目前僅允許管理者群組存取資源回收筒」(套用時檔案服務會短暫重啟),不然 `@Recycle` 經 NFS 所有人可讀寫
4. NAS 本機帳號的家目錄(例如 `homes/<管理員>`)拿掉群組 `everyone`(編號 100)那條;它可以穿過去進到 `.Qsync`,而 `.Qsync` 預設所有人可讀寫。`homes` 最上層的 ACL 網頁不能改,所以節點上 `ls /mnt/nas/homes` 會看到大家的名稱(進不去)
5. `--shared` 的資料夾:依上面三層設定(`lab-share` 只給伺服器層的群組、隱藏;`public-share` 給所有 LDAP 使用者),**刪掉預設的 Everyone**(獨立權限 → Windows 特殊權限;上方清單看不到它,預設是完整讀寫)

## 目標機器上做了什麼

- 安裝 `nfs-common`
- `/etc/fstab` 加一段 `# BEGIN nas-folders` … `# END nas-folders`(`nfs4 vers=4.1,hard,nosuid,nodev,_netdev,nofail,x-systemd.automount`)
- `/etc/nas-folders.conf`:對應設定
- `/usr/local/sbin/nas-folders-login` + `/usr/share/pam-configs/nas-folders`(`pam_exec`,排在 mkhomedir 之後)

```sh
bash install-nas-folders.sh check <使用者>   # 在目標機器上唯讀檢查
```

## 移除

```sh
bash remove-nas-folders.sh --host <SSH_USER>@<HOST_IP>
sudo bash remove-nas-folders.sh here
```

停用 PAM 設定、卸載並移除 fstab 段落、刪除家目錄裡指向 `/mnt/nas/` 的連結。**NAS 上的資料不動**,`nfs-common` 保留。

---

# fix-local-uid

NFS(sec=sys)只看編號。NAS 本機帳號用 uid 1000 起,群組 100 是 everyone;Ubuntu 第一個帳號也是 uid 1000,而且會加入群組 100(users)。不改的話,節點的本機帳號經 NFS 會被 NAS 當成 NAS 上的本機帳號(例如管理員)。這支把撞號的本機帳號改號,`install-nas-folders.sh` 遇到撞號會停下來並提示用它。

```sh
bash fix-local-uid.sh --host <LDAP_USER>@<HOST_IP>   # 在你的電腦執行
sudo bash fix-local-uid.sh here                        # 或在目標機器上直接執行
bash fix-local-uid.sh check                            # 唯讀,只列出撞號的帳號
```

- 對象:`/etc/passwd` 裡 uid 1000–4999 的帳號,改成 5000 起沒用過的編號(`--uid` 可改起點);群組 100 的成員移出該群組;主要群組(`id -g`)是 100 或 0 的帳號,改成自己的同名群組(沒有就建立,家目錄裡舊群組的檔案一起改)
- 每個帳號:強制登出、`usermod -u`(家目錄一起改)、本地可寫磁碟上屬於舊編號的檔案改擁有者、linger 保留;改不了的檔案只警告
- 不動容器的檔案:掃描本地磁碟時不進入 `CFG_SKIP_DIRS` 列的目錄(預設 `/var/lib/docker`、`/var/lib/containerd`、`/var/lib/rancher`(K3s 與它的 local-path volume)、`/var/lib/kubelet`;在腳本最上面的預設值區塊,逗號分隔),以及從設定讀到的 docker `data-root`、k3s `data-dir`,掛在這些目錄底下的掛載點也略過。那裡是映像層與 volume,檔案屬於容器裡的使用者,不跟著主機帳號改號;併入 LDAP 時一樣略過
  - 其他位置的容器資料(bind mount 的來源、local-path 改到別的路徑)偵測不到,要自己加進 `CFG_SKIP_DIRS`;在家目錄裡的會被 `usermod -u` 一起改
- 不動容器的程序:容器裡 uid 1000 的程序在主機上也是 uid 1000。依 cgroup 判斷,docker、K3s 等系統容器的程序不結束;使用者自己跑的 rootless 容器仍算他的程式
- 之後新增的本機帳號也從 5000 起、不加入群組 100:`/etc/login.defs` 的 `UID_MIN`、`GID_MIN`(`useradd` 用),`/etc/adduser.conf` 的 `FIRST_UID`、`FIRST_GID`、`USERS_GID=-1`(`adduser` 用,兩個都要改)。原檔第一次修改前備份成 `<檔名>.bak-fix-local-uid`;已經設好或設得更大就不動
- **登入用的帳號不能是要改號的帳號**(例如不能用本機管理員改它自己),請用另一個有 sudo 的帳號,例如有 sudo 的 LDAP 帳號

## 併入 LDAP(`--merge-to-ldap`)

本機帳號和同名的 LDAP 帳號是同一個人時,把本機帳號併入 LDAP,之後登入就是 LDAP 帳號。這台要先裝好 LDAP(`install-sssd-ldap.sh`)。

```sh
bash fix-local-uid.sh --host <LDAP_USER>@<HOST_IP> --merge-to-ldap <NAME>[,<NAME>]
sudo bash fix-local-uid.sh here --merge-to-ldap <NAME>       # 或在目標機器上直接執行
bash install-all.sh ... --merge-to-ldap <NAME>               # 或整套流程,第 1、2 步都會收到
```

每個列出的帳號:

- 檢查(都在修改之前):本機 `/etc/passwd` 有這個帳號(不分大小寫;這台沒有就跳過)、`getent -s sss passwd` 查得到 LDAP 帳號、不是登入用的帳號、本機家目錄和 LDAP 的 `homeDirectory` 不同時 LDAP 的路徑還不存在。不通過的機器跳過,不修改
- 結束它所有的登入與程式(先 TERM,再 KILL)
- `userdel`(**不加 `-r`**,家目錄、mail spool 保留);本機的同名主要群組沒有其他成員就刪除
- 本地可寫磁碟上屬於舊 uid 的檔案改成 LDAP 的 uid;舊主要群組是它自己的同名群組而且已刪除時,舊 gid 的檔案改成 LDAP 的主要群組。舊主要群組是 `users` 等共用群組時,檔案群組不動
- 家目錄路徑和 LDAP 的不同就搬過去
- linger 設定保留

併入在改號之前做,被併入的帳號不會先被改號。之後他用 LDAP 密碼登入,本機密碼失效;sudo 權限改由 LDAP 群組決定(本機的 `sudo` 等群組成員資格隨 `userdel` 消失)。

## 新節點的順序

先用 [`nas-nfs-access.sh add`](#nas-nfs-access) 把新節點的 IP 加進 `homes`、`lab-share`、`public-share` 的 NFS 主機存取,然後一次跑完:

```sh
bash install-all.sh --nas <NAS_IP> --domain <LDAP_DOMAIN> \
     --host <LOCAL_ADMIN>@<HOST_IP> --ldap-admin <LDAP_USER>
```

`install-all.sh` 依序執行下面六支(也可以分開跑;第 4 步是 `../syslog/install-syslog.sh`,`--no-syslog` 跳過;第 5 步是 `../monitor/client/install-node-exporter.sh`,`--no-monitor` 跳過;第 6 步是 `install-docker-access.sh`,`--no-docker-access` 跳過)。密碼在開頭一次問完(查詢帳號 `--scan-user`、每台的本機管理員、`--ldap-admin` 的 LDAP 帳號),放在 700 暫存資料夾給各支共用,結束時刪除;`-y` 讓所有確認自動回答 y;中途失敗修好後用 `--from N` 從第 N 步續跑:

1. `install-sssd-ldap.sh`:用本機管理員登入(這時還沒有 LDAP)
2. `fix-local-uid.sh`:用有 sudo 的 LDAP 帳號登入(不能用要改號的帳號改自己);有 `--merge-to-ldap` 時先把列出的同名本機帳號併入 LDAP
3. `install-nas-folders.sh`:用同一個 LDAP 帳號登入,預設 `--personal homes:nas-home --shared lab-share:nas-lab-share --shared public-share:nas-public-share`
4. `../syslog/install-syslog.sh`:用同一個 LDAP 帳號登入,重要紀錄送到 NAS、時區(預設 Asia/Taipei,`--timezone` 可改)
5. `../monitor/client/install-node-exporter.sh`:用同一個 LDAP 帳號登入,啟動資源監控的 docker 容器(機器要已有 docker)
6. [`install-docker-access.sh`](#install-docker-access):用同一個 LDAP 帳號登入,所有 LDAP 帳號(`Domain Users`)直接用 docker,等同這台的 root 權限(機器要已有 docker)

任何一步有機器失敗或被跳過就停止，不做後面的步驟，結束碼不是 0。修好後用 `--from N` 重跑那一步(做過的機器重跑結果相同);暫時不處理的機器就從 `--host` 拿掉。單獨執行 `install-sssd-ldap.sh`、`remove-sssd-ldap.sh`、`cleanup-ldap-user.sh` 時，有機器失敗或被跳過結束碼也是 1;本來就不用處理的機器(沒裝過、他沒留下東西)不算。

不用終端機時(自動化、批次)加 `--password-stdin -y`:密碼從標準輸入逐行讀，順序同上;`--from 2` 以後只讀 LDAP 帳號。

---

# init-nas-home

NAS 不會在建立 LDAP 帳號時建家目錄,要等帳號第一次登入 NAS(網頁等)才建 `homes/<帳號>`(NAS 事件記錄可以看到「建立使用者」和「建立家目錄」是分開的兩筆,從沒登入過的帳號一直沒有家目錄)。這支在建好帳號後直接替它建好,不需要該帳號的密碼:

```sh
bash init-nas-home.sh --config <站點設定檔> --user <帳號>     # 可重複或用逗號 a,b,c
bash init-nas-home.sh --nas <NAS 的 ssh 名稱> --user <帳號>    # 不用設定檔
```

- ssh 目標與查詢帳號從站點設定檔(和 `onboard.sh` 用的同一份,格式見 [onboard.conf.example](../onboard/onboard.conf.example))的 `NAS_SSH`、`SCAN_USER` 讀;沒給 `--config` 但 `onboard/onboard.conf` 存在就讀它。設定檔的 `NAS` 是給節點連 LDAP/NFS 的位址,不拿來 ssh。命令列的 `--nas`、`--bind-user` 優先;都沒有時查詢帳號是 `ldap-reader`,沒有 ssh 目標就停止
- 透過 SSH 登入 NAS(要能執行 docker 的管理員帳號),用查詢帳號在 NAS 本機的 LDAP 查出 uid、gid;查詢帳號密碼執行時輸入,或 `--bind-pw-file <檔案>`,只經由 SSH 的標準輸入傳到 NAS 的 600 暫存檔,用完刪除
- 在 NAS 上跑一次性容器(`--rm --pull=never --network none`,只掛 `homes`,映像預設 `python:3.13-alpine`,NAS 上要已經有,不會自動下載),由 [`nas-mkhome.py`](nas-mkhome.py) 以 root 建立家目錄
- 家目錄:擁有者是該帳號、群組是它的主要群組、`770`,ACL 與 default ACL 都是 `user::rwx user:<uid>:rwx group::--- group:0:rwx mask::rwx other::---`,也就是 NAS 自己建的樣子再把 `group::` 收緊
- 已經存在(包含同名的檔案或連結)就不動,可以重複執行;擁有者不是該帳號時印警告。LDAP 查不到、不只一筆或大小寫不同的帳號列為失敗,其他照做
- 建立過程以 root 擁有、700 開始,先設好 ACL 才交給該帳號;中途失敗會把這次建的空目錄刪掉
- `--bind-pw-file` 的檔案不能讓其他人讀(`chmod 600`)
- 其他腳本已經知道 uid/gid 時(例如建帳號的腳本)用 `--entry <帳號>:<uid>:<gid>`,不查 LDAP、不問密碼

帳號之後第一次登入 NAS 時(實測過):NAS 保留這個目錄(擁有者、權限、內容不變,不會另外建),補上 `.Qsync`、`Qsync` 連結與資源回收筒,但會把 `group::` 改回 `rwx`(default 不變),所以仍要靠 [fix-homes](#fix-homes) 定期收緊。

「控制台 → 使用者 → 進階設定 → 使用者家目錄」仍要啟用,NAS 網頁上的 home 才會指到這個目錄。

---

# ldap-user

新增、刪除 LDAP 帳號，重設密碼，增減群組成員。在自己的電腦上執行(要有 `ldap-utils`、`python3`),用 LDAP 管理員帳號直接改 NAS 的 LDAP。**新增帳號不要用 QTS 網頁的「建立使用者」**(會讓 LDAP 伺服器被停用，見 [WORKFLOW](WORKFLOW.md#2-add_user新增使用者))。

```sh
bash ldap-user.sh --nas <NAS_IP> --domain <網域> add       --user <帳號> --group <群組>,<群組>
bash ldap-user.sh --nas <NAS_IP> --domain <網域> passwd    --user <帳號>
bash ldap-user.sh --nas <NAS_IP> --domain <網域> group-add --group <群組> --user <帳號>[,<帳號>...]
bash ldap-user.sh --nas <NAS_IP> --domain <網域> group-del --group <群組> --user <帳號>[,<帳號>...]
bash ldap-user.sh --nas <NAS_IP> --domain <網域> del       --user <帳號>
bash ldap-user.sh --nas <NAS_IP> --domain <網域> list      [--group <群組>]
```

- 管理員密碼與帳號密碼都在執行時輸入(不放在命令列),也可以用 `--admin-pw-file`、`--password-file`(權限 600)。`--dry-run` 只顯示會做什麼。
- 修改前列出要改的內容，輸入 `y` 才改;重跑不會重複做。LDAP 查詢中途失敗就停止，不修改。
- `add`:屬性和 QTS 建立的帳號相同(objectClass、`sambaSID`、shadow 欄位，以及 QTS 也會寫的 `sambaNTPassword`、`sambaLMPassword`;對同一個密碼，兩個雜湊和 QTS 存的值相同)。帳號名稱比對不分大小寫，群組成員一律用 LDAP 裡的名稱。不能新增或刪除 `root`、`admin` 等保留名稱;`--bind-user` 的查詢帳號(預設 `ldap-reader`)只能用 `add` 第一次建立：只放主要群組、不建家目錄、不能加 `--group`,已經存在就不動，也不能 `del`。uid 與 RID 照 QTS 的計數(`cn=curid`、`sambaNextUserRid`)往後推，跳過已用的號碼;計數被別人同時改過就停止、不建立。建完呼叫 [init-nas-home](#init-nas-home) 建 NAS 家目錄：用 `--home-ssh` 的名稱 SSH 到 NAS,直接帶 `--entry <帳號>:<uid>:<gid>`,不用查詢帳號密碼(`--no-home` 不建)。失敗只警告，帳號照常建立。
- `del`:先匯出 ldif 備份(預設 `~/.local/share/nas_setup/ldap-backup/`,權限 600,含密碼雜湊;帳號 entry 與它所在群組的完整 entry),再移出所有群組、確認沒有殘留後刪除帳號。NAS 家目錄與節點上的資料不動，節點用 [cleanup-ldap-user](#清除已刪除的-ldap-使用者) 清。
  - 還原：用 `ldapadd` 加回備份裡的帳號 entry,再用 `group-add` 把帳號加回備份裡列出的群組(群組 entry 本身沒有被刪)。
- `passwd`:先用 `ldappasswd` 更新登入密碼(`userPassword`,NAS 存成 `{CRYPT}`),再更新 SMB 雜湊與修改時間;第二步失敗時登入密碼已經改了，用同一個密碼重跑。超過 14 字或非 ASCII 的密碼不存 LM 雜湊。
- 不能把人移出所有帳號都在的主要群組(`--everyone-group`,預設 `Domain Users`)。
- 雜湊由 `ldap-hash.py` 計算(只用 Python 標準函式庫)。
- 已知限制(2026-12-29 實測):這台 NAS 的 SMB 是 `passdb backend = smbpasswd`,LDAP 帳號(含 QTS 建的)都不能用 SMB 登入，所以 SMB 雜湊目前沒有用到;NAS 網頁登入、節點 SSH、LDAP 綁定都正常。
- TLS 預設 `allow`(連線加密但不驗證 NAS 憑證，和 install-sssd-ldap 相同),NAS 換成實驗室 CA 簽的憑證後可用 `--tls-reqcert demand`。
- 完整參數:`bash ldap-user.sh --help`。

---

# fix-homes

NAS 在使用者第一次登入時建立的 `homes/<帳號>`,ACL 的 `group::` 是 `rwx`,同一個主要群組的網域使用者可以互相讀寫家目錄。這支在 **NAS 上以 root 執行**,把第一層家目錄的 `group::` 與 `default:group::` 改成 `---`:

```sh
bash fix-homes.sh --gid <網域使用者主要群組的 gid> [--homes /share/homes] [--skip <帳號>]... [--syslog-host <NAS 區網 IP>]
```

- 只改第一層、群組是 `--gid` 的目錄,不遞迴;已經是 `---` 的不動,可以重複執行。
- 一律跳過 `admin`,另外要跳過的本機帳號用 `--skip`(可重複);`@`、`.` 開頭、符號連結、一般檔案都跳過。
- 只用 `setfacl` 改那兩條,`user:`、`group:0`、`mask`、`other` 都不變(不要用 `chmod`,`ls -l` 看到的 `rwx` 是 mask,不是 `group::`)。
- 有修改或失敗才寫 syslog(tag `fix-homes`,內容含修改前的值,可據以還原);沒有修改時只在 stdout 印 `0 changed`。
- QNAP 的 syslog 伺服器會丟掉來自 `127.0.0.1` 的紀錄(本機 `logger` 也算),所以在 NAS 上要用 `--syslog-host` 指定 NAS 的區網 IP,直接用 TCP 514 送。syslog 送不出去只在 stderr 警告,照樣修改。
- `--homes` 資料夾本身有 `group:<gid>` 而且不是 `--x` 時改回 `--x`(只能穿越,列不出別人的家目錄),記成 `user.notice`。QTS 存共用資料夾的 NFS 或權限設定時會把它改回網頁上的唯讀;沒有這一項時不動。
- 有家目錄修改失敗時結束碼 1,失敗記成 `user.err`(會觸發 syslog 的寄信通知)。

新帳號的家目錄隨時可能出現,所以放進 NAS 的 root crontab 定期執行(預設每 15 分鐘)。部署、檢查都用 `backup/nas-root-cron.sh`(見 [backup/README.md 的部署到 NAS](../backup/README.md#部署到-nas)),它會產生這樣一行:

```sh
*/15 * * * * /bin/bash /share/nas-backup/scripts/fix-homes.sh --homes /share/homes --gid <gid> --skip <本機管理帳號> --syslog-host <NAS 區網 IP> >/dev/null 2>&1
```

腳本所在的資料夾與檔案只能讓 root 寫入,否則 cron 會以 root 執行被替換過的腳本;`nas-root-cron.sh deploy` 會設好,`status` 會檢查。

---

# nas-nfs-access

把主機的 IP 加進或移出 NAS 共用資料夾的 NFS 主機存取名單,一次可以給多個 IP,只登入一次。在管理用電腦上執行,用 NAS 管理員帳號登入 NAS 網頁的 API(和網頁「共用資料夾 → NFS 主機存取」同一個設定),NAS 依這個設定重寫 `/etc/exports`。`onboard.sh` 做到 `folders` 時會自動呼叫(見 [onboard](../onboard/README.md))。

```sh
bash nas-nfs-access.sh add    --config <站點設定檔> --ip <HOST_IP> [--ip <HOST_IP> ...]
bash nas-nfs-access.sh remove --config <站點設定檔> --ip <HOST_IP> [--ip <HOST_IP> ...]
bash nas-nfs-access.sh list   --config <站點設定檔>
bash nas-nfs-access.sh add    --nas <NAS_IP> --user <NAS 管理員> --ip <HOST_IP>
```

執行時在終端機依序問(和 `network/add-host.sh` 一樣):

```text
NAS 帳號 [<預設帳號>]:
NAS <帳號> 的密碼:
請輸入兩步驟驗證碼: 123456
```

| 參數 | 說明 |
|---|---|
| `--ip <IP>` | 主機 IP,可重複或用逗號 `a,b`;重複的只算一次 |
| `--config <檔案>` | 站點設定檔(例如 `network/add-host.sh` 用的那份),讀 `NAS_SSH`(沒給 `--nas` 時,取 ssh 設定的 HostName)與 `NAS_USER`(預設帳號) |
| `--nas <位址>` | NAS 位址或 ssh 設定名稱,優先於設定檔 |
| `--user <帳號>` | 預設帳號,優先於設定檔的 `NAS_USER`;有終端機時仍會問,直接 Enter 就用預設值;沒有終端機時直接用它 |
| `--share a,b` | 資料夾,預設 `homes,lab-share,public-share` |
| `--password-file <檔案>` | 管理員密碼檔(權限 600);沒給就在終端機輸入(不顯示) |
| `--otp <驗證碼>` | 兩步驟驗證碼;沒給時在終端機問(輸入時會顯示) |
| `--ssh <名稱>` | 改回根目錄 ACL 用的 NAS ssh 名稱(要能執行 docker 的管理員帳號),預設是設定檔的 `NAS_SSH`,再來是 `--nas` |
| `--image <映像>` | 改回根目錄 ACL 用的容器映像,預設 `python:3.13-alpine`(NAS 上要已經有,不會下載) |
| `--backup-dir <目錄>` | 改之前的設定存放處,預設 `~/.local/state/nas-nfs-access` |
| `--dry-run` | 只列出會改什麼 |
| `--yes` | 不再確認 |

`list` 的輸出(名稱先用 NAS 的 DNS 反查，查不到用本機解析，都查不到只顯示 IP):

```text
三個資料夾的清單相同(homes、lab-share、public-share),共 3 台:
  node-01 (192.0.2.21)
  node-02 (192.0.2.22)
  192.0.2.23
```

清單不同時，每個資料夾分開列：

```text
homes(共 2 台):
  node-01 (192.0.2.21)
  node-02 (192.0.2.22)
lab-share(共 1 台):
  node-01 (192.0.2.21)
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
- 寫回或比對失敗時停止,後面的資料夾不改。這時 NFS 名單已經改了,根目錄要手動改回:`.root-acl` 的內容是 `<資料夾>=<access>:<default>`(base64 的 `system.posix_acl_access`、`system.posix_acl_default`),用一次性 root 容器寫回那兩個 xattr;`homes` 也可以等 [fix-homes](#fix-homes) 的排程修正。
- 只處理這次有改到的資料夾;`--dry-run`、`list` 和不用改的情況都不會連 ssh。
- 回應的資料夾名稱不對、缺少任何欄位、欄位有空值時,全部都不改。
- 新的一筆照名單第一筆的選項;第一筆如果是權限比較大的主機(例如 `no_root_squash`),新主機也會一樣,先在網頁上確認第一筆。
- 讀出和寫回之間如果有人在網頁上改了同一個資料夾,那次的修改會被蓋掉;不要同時從網頁和腳本改。
- `remove` 會拿掉同一個 IP 的每一筆;名單裡的網段只認 `a.b.c.d/nn`,`*` 或遮罩寫法認不出來。
- 帳號要是 NAS 管理員;腳本本身沒有預設帳號,預設值來自 `--user` 或設定檔的 `NAS_USER`,兩者都沒有又沒有終端機時停止。開了兩步驟驗證時,在終端機顯示「請輸入兩步驟驗證碼: 」,輸入驗證器 App 上的數字(輸入時會顯示，密碼不顯示);不用終端機時加 `--otp <驗證碼>`,這時驗證碼會出現在命令列與 shell 歷史。
- 密碼(base64)和驗證碼只寫進 700 暫存目錄裡的 600 檔案送出,送完就刪,不出現在 curl 的命令列;結束時用 `authLogout.cgi` 登出。
- 限制:NAS 是自簽憑證,連線有加密但不驗證憑證(curl `-k`),同網段被冒充時密碼會外洩;session 編號會出現在 curl 的命令列,同一台電腦的其他使用者看得到。只在自己用的管理電腦執行。
- 還原:備份檔裡的 `allowIp` 等欄位就是改之前的值,用 `add`/`remove` 改回,或在網頁上照著填。

---

# nas-user-restrict

把一個 NAS 使用者的應用程式權限全部關閉(只留 LDAP 帳號給其他服務用,例如只用來連 Wi-Fi 的帳號),可選擇刪除他在 NAS 上的家目錄。在管理用電腦上執行,用 ssh 連到 NAS,在 NAS 上登入一次後用 `qcli_users` 修改,和網頁「控制台 → 權限 → 使用者 → 應用程式權限」全部取消是同一個設定。

```sh
bash ldap/nas-user-restrict.sh --nas <NAS 的 ssh 名稱> <使用者>
bash ldap/nas-user-restrict.sh --nas <NAS 的 ssh 名稱> --remove-home <使用者>
```

| 參數 | 說明 |
|---|---|
| `--nas <名稱>` | NAS 的 ssh 設定名稱,必填 |
| `--remove-home` | 列出 `/share/homes/<使用者>` 的內容,回答 `y` 才刪除 |
| `-h`, `--help` | 顯示說明 |

執行後在終端機依序輸入:

```text
NAS 帳號 [ycpss91255]:   直接按 Enter 用預設帳號
NAS 密碼:                輸入時不顯示
兩步驟驗證碼:             輸入時會顯示;帳號沒開兩步驟驗證就直接按 Enter
```

- 關閉的權限:AFP、FTP、SAMBA、WEBDAV、Qsync、Music Station、Multimedia Station、Photo Station、Download Station、Video Station、File Station。
- 改完讀回來顯示,任何一項不是 0、讀不到或讀回是空的,都回傳失敗。可以重複執行。
- 登入只做一次:密碼和驗證碼經 ssh 的標準輸入送到 NAS,在 NAS 上用 HTTPS 送給本機(127.0.0.1)的登入服務,不出現在任何命令列;登入服務回應不是預期格式時停止,不改任何設定。`qcli -l` 不支援兩步驟驗證碼,而且密碼要放在命令列,所以不用它登入;登入後把 session 帶給 `qcli_users`,結束時用 `qcli_admin -o` 登出。
- `--remove-home`:要用和 ssh 相同的 NAS 帳號登入(`sudo` 只認 ssh 帳號的密碼),不同就在登入前停止。刪除用 `sudo -S`,密碼用剛輸入的那一組。家目錄不存在就說明後結束;家目錄是連結、或實際位置不在 `/share/homes` 底下時停止。
- 使用者名稱只能用英數字 `.` `_` `-`,不能 `-` 開頭,也不能是 `.`、`..`。
- 限制:session 編號會出現在 NAS 上 `qcli_users` 的命令列,NAS 上其他帳號在執行期間看得到。

---

# install-docker-access

讓所有 LDAP 帳號在節點上直接用 docker(不用 sudo)。先跑過 `install-sssd-ldap.sh`,機器上要已經有 docker。

> **能連 docker socket 就等同 root 權限。** 設定後,所有能登入這台機器的 LDAP 帳號實質上都有這台的 root 權限。這是刻意的決定(見 issue #9)。

```sh
bash install-docker-access.sh --host <SSH_USER>@<HOST_IP>   # 在你的電腦執行,可重複或用逗號 a,b,c
sudo bash install-docker-access.sh install                  # 或在目標機器上直接執行
bash install-docker-access.sh check                         # 在目標機器上唯讀檢查
```

登入用的帳號要有 sudo(本機管理員或有 sudo 的 LDAP 帳號)。`--group <名稱>` 換成別的 LDAP 群組,預設 `Domain Users`(所有 LDAP 帳號的主要群組)。可以重複執行,結果相同,已設定的 drop-in 與 ACL 不再修改。有機器被跳過(例如沒有 docker)或失敗時結束碼是 1,`install-all.sh` 會停在第 6 步。

`install-all.sh` 第 6 步會用預設群組執行這支;要換群組就單獨執行並加 `--group`。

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
| `id` 看不到 docker | 權限來自 socket 的 ACL,不是群組;`getfacl /run/docker.sock` 會看到 `group:Domain Users:rw-` |
| 預設給所有 LDAP 帳號(`Domain Users`) | 用得到 docker 的前提是能登入這台主機，登入由 sssd 的 `simple_allow_groups` 決定。只在 Wi-Fi 群組的人登入不了，所以也用不到 docker。`onboard/verify.sh` 會檢查 `Domain Users` 不在登入、sudo 的設定 |
| 只支援 systemd 的 docker.socket | dockerd 要用 `-H fd://`(Ubuntu 的 docker.io、docker-ce 預設如此);dockerd 自己建 socket 時不適用 |
| gid 改了要重跑 | LDAP 群組的 gid 寫死在 drop-in;群組 gid 變了重跑一次即可(舊 gid 的 ACL 會拿掉) |

## 移除

```sh
bash install-docker-access.sh --remove --host <SSH_USER>@<HOST_IP>
sudo bash install-docker-access.sh remove
```

刪除 drop-in、拿掉 socket 上的 ACL,同樣不重啟 docker。`acl` 套件保留。

# sssd-reconnect

NAS 的 LDAP 停過再恢復後,各主機的 sssd 可能一直停在 Offline(只靠快取,新登入、改過的密碼都不能用)。這支在你自己的電腦上一次檢查多台,只對 Offline 的主機清快取並重啟 sssd。完整的停擺處理流程看 [WORKFLOW.md 的「LDAP 停了怎麼檢查與恢復」](WORKFLOW.md#ldap-停了怎麼檢查與恢復)。

```sh
cd ldap
bash sssd-reconnect.sh --user <LDAP 帳號> --dry-run <主機1> <主機2> ...
bash sssd-reconnect.sh --user <LDAP 帳號> --inventory hosts.txt
```

- 主機可以用參數、`--hosts a,b`、或 `--inventory` 清單檔(一行一台,`#` 後面是註解),名稱照 `~/.ssh/config` 的寫法。
- ssh 固定用金鑰(BatchMode,不會停下來問 ssh 密碼)、不配終端機;`--login`、`--identity`、`--ssh-opt` 可以另外指定帳號、私鑰和其他選項。
- sudo 密碼開始前問一次,所有主機共用;只經由 ssh 的標準輸入交給 `sudo -S`,不會出現在命令列。第一台回報密碼錯誤就停止,避免帳號被鎖。沒有終端機時用 `--password-stdin`。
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

測試(在 repo 根目錄):`bash test/run.sh ldap/test/sssd-reconnect.bats`(ssh、sudo、sssctl、systemctl 都用假的指令,不連真的主機)。
