# radius:Wi-Fi 用自己的 LDAP 帳號登入

每個人連 Wi-Fi 時輸入自己的 LDAP 帳號密碼(WPA2/WPA3-Enterprise),不再共用一組 Wi-Fi 密碼。

- 帳號從 LDAP 刪掉、或移出 Wi-Fi 群組(`WIFI_GROUP` 設定的 LDAP 群組)，就連不上了。
- 驗證由 NAS 上的 FreeRADIUS 容器處理，它去問 NAS 的 LDAP。

> **狀態**:已上線(2026-12-23 起，見 [#79](https://github.com/ycpss91255-lab/nas_setup/issues/79))。
> - 已在 docker 測過:EAP-TTLS + PAP 完整流程、群組檢查、憑證驗證。見[實測結果](#實測結果)。
> - 已在 NAS 上用 `test-login.sh`(EAP-TTLS)測過 NAS 的 LDAP:在群組通過，密碼錯誤、不在群組、大小寫不同都拒絕。
> - 已用 Linux、Windows 11 實際連線;其他系統見[各系統實測狀態](#各系統實測狀態)。

給使用者的連線步驟:[guide/連線說明.md](guide/連線說明.md)(各系統一份，放在 `guide/<系統>/`)。

```
手機/電腦 ──Wi-Fi──> 路由器 ──RADIUS(UDP 1812)──> NAS:FreeRADIUS 容器 ──LDAPS──> NAS:LDAP
```

## 大綱

- [新成員連 Wi-Fi](#新成員連-wi-fi)
- [新人分享連結](#新人分享連結)
- [為什麼不用 NAS 內建的 RADIUS](#為什麼不用-nas-內建的-radius)
- [限制](#限制)
- [一鍵部署](#一鍵部署)
- [1. 準備(在你的電腦)](#1-準備在你的電腦)
  - [憑證](#憑證)
  - [LDAP 群組](#ldap-群組)
- [2. NAS 端(網頁)](#2-nas-端網頁)
- [3. 路由器(ASUS)](#3-路由器asus)
- [4. 手機/電腦連線](#4-手機電腦連線)
  - [Apple 描述檔](#apple-描述檔)
  - [各系統實測狀態](#各系統實測狀態)
- [5. MAC 白名單](#5-mac-白名單)
  - [第一次使用 wifi-allow.sh](#第一次使用-wifi-allowsh)
  - [管理白名單](#管理白名單)
  - [第一次從 Notion 匯入(只用一次)](#第一次從-notion-匯入只用一次)
  - [同步到 Notion](#同步到-notion)
- [日常管理](#日常管理)
  - [看登入紀錄](#看登入紀錄)
- [實測結果](#實測結果)
- [還原(不用了)](#還原不用了)
- [用戶端一鍵設定檔](#用戶端一鍵設定檔)
  - [產生和發佈(管理員)](#產生和發佈管理員)
- [檔案說明](#檔案說明)

## 新成員連 Wi-Fi

在管理用電腦的 repo 根目錄執行。第一次操作白名單先完成[初始設定](#第一次使用-wifi-allowsh)。

1. 用 [ldap-user.sh](../ldap/README.md#ldap-user) 建立帳號並加入 [Wi-Fi 群組](#ldap-群組)。只連 Wi-Fi 不需主機登入群組，若也不建 NAS 家目錄，以 `--no-home` 取代 `--home-ssh` 及其值。

```bash
bash ldap/ldap-user.sh --nas <NAS> --domain <網域> --home-ssh <NAS的SSH別名> add --user <帳號> --group "<Wi-Fi 群組>"
```

已有帳號只執行下列指令。

```bash
bash ldap/ldap-user.sh --nas <NAS> --domain <網域> group-add --group "<Wi-Fi 群組>" --user <帳號>
```

2. 取得每台裝置的 **Wi-Fi 硬體 MAC**：請使用者執行 USB 套件裡對應系統的 MAC 腳本（`wifi-mac-*`），並交回 `mac-<hostname>.txt`。腳本只有 Windows、macOS、Linux 版，iPhone、Android 一律查下表。

   備案：腳本無法執行時，依下表手動查。針對實驗室網路關閉隨機 MAC 或私人位址，避免連線時送出不同位址。選單依版本略有差異。

| 系統 | 查看硬體位址 | 這個網路的設定 |
|---|---|---|
| Windows | 用下方 PowerShell 指令看 Wi-Fi 的 `PermanentAddress` | Wi-Fi → 管理已知網路 → 選取網路 → 關閉隨機硬體位址 |
| macOS | 系統設定 → 網路 → Wi-Fi → 進階 → Wi-Fi MAC 位址 | Wi-Fi → 詳細資訊 → 關閉私密 Wi-Fi 位址 |
| iPhone | 設定 → 一般 → 關於本機 → Wi-Fi 位址 | 設定 → Wi-Fi → ⓘ → 關閉私密 Wi-Fi 位址 |
| Android | 設定 → 關於手機 → 裝置 Wi-Fi MAC 位址 | 網路和網際網路 → 網路旁的齒輪 → 隱私權 → 使用裝置 MAC |
| Linux | 用下方 Linux 指令查 `TYPE` 為 `wifi` 的介面 | NetworkManager 連線設定 → Wi-Fi → 複製的 MAC 位址選永久位址（permanent） |

Windows（PowerShell）

```powershell
Get-NetAdapter | Select-Object Name, PermanentAddress
```

Linux

```sh
nmcli device
ethtool -P <無線介面>
```

3. 每台裝置各加一次，確認[白名單](#管理白名單)已套用。使用者欄位只供紀錄。

```bash
bash radius/wifi-allow.sh add <MAC> "<裝置名稱>" <帳號>
```

4. 從 NAS 或隨身碟的[已發佈成品](#產生和發佈管理員)交付整個 `Windows`、`macOS與iPhone`、`Android` 或 `Linux` 資料夾。請成員依內附說明用自己的 LDAP 帳密連線，失敗時查[登入紀錄](#看登入紀錄)。也可以用 [新人分享連結](#新人分享連結) 給每個新人一條有密碼、會到期的下載連結。

## 新人分享連結

管理員可以為每位新人建立一條連結，只分享新人資料資料夾。下載需要密碼，不能上傳，預設 7 天後由 NAS 自動讓連結失效。發給誰的對應表存在 NAS 本機。建立和撤銷都會記到 NAS syslog，不寄信。

### 第一次設定

在工作站的 repo 根目錄執行，將 `YOUR_WORK_DIR` 換成自己的工作資料夾。

```bash
cp radius/share-link.conf.example YOUR_WORK_DIR/share-link.conf
```

```bash
chmod 600 YOUR_WORK_DIR/share-link.conf
```

在 NAS 上建立放對應表的資料夾(只有管理員能讀寫),`YOUR_NAS_SSH` 換成 NAS 的 SSH 別名、`YOUR_DIR` 換成 `LINK_DB` 所在的資料夾。

```bash
ssh YOUR_NAS_SSH 'mkdir -p YOUR_DIR && chmod 700 YOUR_DIR'
```

將管理員密碼存到獨立檔案的第一行，檔案權限必須是 600，否則腳本會在連線前停止。

```bash
chmod 600 YOUR_WORK_DIR/YOUR_PASSWORD_FILE
```

編輯 `share-link.conf`，每行填一個 `KEY=VALUE`，值不用加引號。

| 鍵 | 填寫內容 |
|---|---|
| `NAS_SSH` | 工作站可連到 NAS 的 SSH 別名 |
| `NAS_USER` | NAS 管理員帳號 |
| `NAS_PW_FILE` | 工作站上的密碼檔路徑 |
| `SHARE_PATH` | File Station 裡的新人資料資料夾的路徑，例如 `/YOUR_SHARE/新人資料` |
| `LINK_DB` | NAS 上對應表的絕對路徑。先建立只有管理員能讀寫的持久目錄，避開分享資料夾和 `/tmp` |
| `SYSLOG_HOST`、`SYSLOG_PORT` | syslog 伺服器位址與 TCP 連接埠，預設 514。紀錄由 NAS 送出，須能從 NAS 本機解析 `SYSLOG_HOST` 並連到指定連接埠 |
| `NAS_PYTHON` | NAS 上的 Python 3 執行檔路徑，刪除此行則使用 `/usr/local/Python3/bin/python3` |

也可將設定檔放在 `~/.config/nas_setup/share-link.conf`，後續指令就能省略 `--config YOUR_WORK_DIR/share-link.conf`。有設定 `XDG_CONFIG_HOME` 時，改放在該目錄下的 `nas_setup/share-link.conf`。

### 建立、列出與撤銷

建立時把 `YOUR_NAME` 換成新人名稱。可加 `--days 3` 改為 3 天，天數須為正整數。

```bash
bash radius/share-link.sh --config YOUR_WORK_DIR/share-link.conf create "YOUR_NAME"
```

把輸出的網址和密碼分開傳給新人。列出連結只顯示設定檔 `SHARE_PATH` 資料夾的連結，可查到期時間、收件人和 ssid;撤銷也只能撤銷這個資料夾的連結。對應表沒有的收件人會顯示「(未記錄)」。

```bash
bash radius/share-link.sh --config YOUR_WORK_DIR/share-link.conf list
```

要提前停止分享，可依名稱撤銷。

```bash
bash radius/share-link.sh --config YOUR_WORK_DIR/share-link.conf revoke "YOUR_NAME"
```

若有同名連結，核對到期時間後，指定要撤銷的 ssid。

```bash
bash radius/share-link.sh --config YOUR_WORK_DIR/share-link.conf revoke YOUR_SSID
```

每次執行只嘗試登入一次，失敗就停。腳本經由 ssh 在 NAS 上執行；NAS 回應要求兩步驟驗證時，腳本會停止。若看到 syslog 傳送警告，畫面上顯示的建立或撤銷已完成，請勿重複操作。腳本不呼叫登出，避免把已登入的 NAS 網頁工作階段一起登出。

## 為什麼不用 NAS 內建的 RADIUS

NAS 內建的 RADIUS 伺服器只認 NAS 本機帳號和它自己的 RADIUS 帳號，**不認 LDAP 帳號**(實測拒絕)。網頁上也沒有改成 LDAP 的選項。

內建的 RADIUS 伺服器**必須保持關閉**,不然會跟容器搶 1812 埠。

## 限制

- 登入方式只有 **EAP-TTLS + PAP**。
  - PEAP-MSCHAPv2(很多裝置的預設)需要 NT 密碼雜湊,NAS 的 LDAP 不提供，所以不能用。
  - 密碼在加密通道(TLS)裡傳送。
  - iPhone、iPad、Mac 要裝描述檔才能用 PAP,見 [Apple 描述檔](#apple-描述檔)。
- **帳號大小寫要和 LDAP 一樣**。大小寫不同的帳號會被拒絕(測試用的 OpenLDAP 和 NAS 的 LDAP 都實測過，容器紀錄是 `Invalid user`)。
- 只開 TLS 1.2。1.3 測過可以用，但 FreeRADIUS 官方設定檔仍建議上限設 1.2,因為多數裝置的 1.3 支援不完整。
- **不要用 3.2.11 之前的 FreeRADIUS**。舊版的 TTLS 有不用登入就能觸發的重大漏洞([官方公告 2026-11-25](https://www.freeradius.org/security/))。
- 路由器(ASUS)的**主要網路**和**訪客網路**都能用 Enterprise。
  - 實驗室的主要網路和第一組訪客網路都設成同一個 SSID,每個頻段都用 Enterprise(2.4G、5G-1、5G-2 是 WPA2/WPA3,6G 只有 WPA3)。
  - 訪客網路要開「存取區域網路」,裝置才連得到實驗室網段。
  - AiMesh 模式不能用。
- **密碼要夠長**。同一個帳號或裝置登入失敗次數過多時，會寄信通知管理員。
- 只接受 EAP 的請求。用 `radtest` 直接送帳號密碼會被拒絕，測試要用 `eapol_test`。
- NAS 關機或容器停掉時，新裝置連不上 Wi-Fi。目前沒有啟用中的一般密碼(Personal)備用網路;第二組訪客網路留著一組停用的 Personal 網路。

## 一鍵部署

先在 NAS 網頁建立 `Container` 共用資料夾、安裝 Container Station、關閉內建 RADIUS，並準備好 [LDAP 群組](#ldap-群組)、查詢帳號和 LDAP CA。管理電腦要有 Docker、OpenSSL 和可免互動登入 NAS 的 SSH 金鑰。SSH 帳號要能操作 Docker、寫入共用資料夾。

**已有網頁版服務時先備份。** 腳本可以預覽和檢查，但會拒絕接管或移除 Container Station 網頁建立的容器。要轉移時先保存整個 `wifi-radius` 資料夾和應用程式的環境值，安排停機，在網頁移除原應用程式，再用下方的還原方式部署。部署帳號須擁有目標資料夾及受管理的子資料夾。

從 repo 根目錄複製 [設定範例](deploy.conf.example)，編輯 `radius/deploy.conf`。每行寫 `KEY=VALUE`，不加引號，路徑相對於執行指令的目錄。

```sh
cp radius/deploy.conf.example radius/deploy.conf
```

- `CLIENT_IP` 填 NAS 看到的路由器來源 IPv4 位址。經過 NAT 時填轉換後的位址。`SYSLOG_HOST` 填區網位址，不能填回送位址。`SYSLOG_PORT`、`TZ` 和 LDAP 各欄見[第 2 節](#2-nas-端網頁)。
- `LDAP_HOST` 留空時連 NAS 自己。LDAP 伺服器憑證必須包含該名稱或 IP。`LDAP_CA_FILE` 指向 LDAP 的 CA 憑證，`LDAP_BIND_PW_FILE` 指向查詢帳號的單行密碼檔。密碼檔請設為 `600`，設定檔只填路徑。
- `CERT_DIR` 放 Wi-Fi 憑證。首次用 `here --nas` 部署且尚無憑證時，管理電腦會執行 [make-certs.sh](make-certs.sh)。已有 CA 就沿用，缺檔請找回原檔。只傳送 `ca.pem`、`server.pem`、`server.key`。**另行加密備份管理電腦上的 `ca.key`，不要上傳 NAS。** 要自訂伺服器名稱或換發，見[憑證](#憑證)。
- 首次可省略 `RADIUS_SECRET_FILE`，腳本會產生密碼，只提示檔案位置。省略 `MAC_CSV` 會建立只有表頭的名單。`MAC_MODE` 可填 `report` 或 `enforce`，預設 `enforce`。**空名單會拒絕所有裝置**，請先[加入測試裝置](#管理白名單)。

```sh
bash radius/deploy.sh plan --nas nas@192.0.2.2 --conf radius/deploy.conf
bash radius/deploy.sh here --nas nas@192.0.2.2 --conf radius/deploy.conf -y
bash radius/deploy.sh check --nas nas@192.0.2.2 --conf radius/deploy.conf
```

在 NAS 直接執行時省略 `--nas`，先備好上述三個 Wi-Fi 憑證檔案和其餘輸入檔。若 NAS 沒有外網，先按[第 2 節](#2-nas-端網頁)搬映像檔。

`plan` 只預覽。`here` 把環境值寫入 `compose.site.yaml`，更新程式前會隔離驗證。沒有變更時不重啟。部署中斷可重跑同一指令。新版啟動或驗證失敗會還原執行中的舊版。首次失敗保留檔案供重跑。`check` 會核對容器、環境、權限和 LDAPS 連線，憑證剩 30 天以內也會報 NG。結束碼 0 表示成功，1 表示部署或檢查失敗，2 表示參數或設定錯誤。

**路由器仍要在[第 3 節的網頁](#3-路由器asus)設定**，填授權方式、NAS 位址、UDP 埠 `1812`、連線密碼（與 `/share/Container/wifi-radius/secrets/radius_secret` 相同）。[網路手冊](../network/README.md#wi-fi-路由器的設定備份與還原)採手動設定，這個 repo 沒有控制路由器的工具。路由器是否提供受支援的設定 API 未查證。

部署後請用[真實裝置連一次](#4-手機電腦連線)，確認登入紀錄。`clients.conf` 只接受 `CLIENT_IP`，從 NAS 本機送出的請求會被拒絕。因此部署不接受測試帳密，完整 EAP-TTLS 登入由測試環境的假路由器執行。

**還原與移除**。預設保留 NAS 的名單、模式、憑證和密碼。`--from` 從備份讀取這些站點檔，仍需用 `--conf` 提供環境值。只有加 `--replace` 才會替換內容不同的站點檔，原檔會備份到同目錄的 `檔名.bak-時間-隨機碼`。部署資料夾權限為 `700`，受管理的檔案為 `600`。移除前先安排其他連線方式，`remove` 會保留 `/share/Container/wifi-radius`。

```sh
bash radius/deploy.sh here --nas nas@192.0.2.2 --conf radius/deploy.conf --from backup/wifi-radius --replace -y
bash radius/deploy.sh remove --nas nas@192.0.2.2 -y
```

### 在現行服務旁邊測試

另備一份 `radius/test.conf`，把 `CLIENT_IP` 設為測試路由器的來源位址。**測試實例的 `SYSLOG_HOST` 要指向確認收不到紀錄的位址**（例如未使用的 `192.0.2.254`），避免測試登入觸發告警信。

每次都要一起指定 `--instance` 和 `--port`。選用未占用的 UDP 埠（1024 到 65535），只把測試路由器指向該埠。以下範例會建立 `wifi-radius-test-1`，使用 0.5 CPU 和 256 MiB 記憶體，移除後仍保留 `/share/Container/wifi-radius-test-1` 內的資料。

```sh
bash radius/deploy.sh here --nas nas@192.0.2.2 --conf radius/test.conf --instance test-1 --port 11812 -y
bash radius/deploy.sh check --nas nas@192.0.2.2 --conf radius/test.conf --instance test-1 --port 11812
bash radius/deploy.sh remove --nas nas@192.0.2.2 --instance test-1 --port 11812 -y
```

## 1. 準備(在你的電腦)

### 憑證

```sh
bash make-certs.sh --out ~/wifi-radius-certs
```

- 產生自己的 CA 和伺服器憑證。手機會用 CA 確認連到的是真的伺服器。
- `ca.key` 只留在你的電腦，不要上傳。換發伺服器憑證要用它，請另外備份。
- 伺服器名稱預設是 `radius.wifi.lan`。要用別的名稱，第一次產生時加 `--name <名稱>`。
- `ca.key` 外流的話，別人可以做出裝置會相信的假 Wi-Fi。要全部重做憑證，每台裝置也要換 CA。
- **伺服器憑證 825 天後到期**(Apple 裝置接受的上限),到期後所有人都連不上。到期前換發:

```sh
bash make-certs.sh --out ~/wifi-radius-certs --renew
```

  再把新的 `server.pem`、`server.key` 上傳，然後重新啟動容器。CA 和伺服器名稱都沒換，手機和電腦不用重新設定。
  - 伺服器名稱會從現有的 `server.pem` 讀。`--name` 和它不同就會停下。
  - 換發失敗時，原本的憑證和私鑰不會變。
- CA 10 年後到期。快到期時要全部重做，每台裝置也要換 CA。
- 沒有自動提醒，產生後把畫面上的兩個到期日記到行事曆，提早一個月換。

### LDAP 群組

NAS 網頁 → LDAP 伺服器 → 群組 → 建立 Wi-Fi 群組,把要用 Wi-Fi 的人加進去。

群組名稱由 compose 環境變數 `WIFI_GROUP` 設定，建立的群組名稱要和它一樣。下面說的「Wi-Fi 群組」都是指這個群組。

**Wi-Fi 群組只給無線登入，不會開放任何主機登入。**

- 不要把它放進 onboard 設定檔的 `CLASS_*_ALLOW`、`CLASS_*_SUDO`,`onboard.sh` 會停下。
- `onboard/verify.sh` 會檢查主機的 sssd、sshd、sudoers、docker socket 都沒有這個群組，見 [onboard/README.md](../onboard/README.md#驗證)。
- 只在 Wi-Fi 群組的人不能登入任何主機。同時在可登入群組的人照常能登入(沒有用 `DenyGroups`)。

## 2. NAS 端(網頁)

1. **確認內建 RADIUS 關閉**:控制台 → 應用服務 → RADIUS 伺服器 →「啟用 RADIUS 伺服器」不勾。
2. **上傳設定**:File Station → `Container` → 建立資料夾 `wifi-radius`。
   - 把 [`conf/`](conf/) **裡面的東西**上傳進去(`start.sh`、`wifi-log.sh`、`clients.conf`、`mods/`、`sites/`、`policy/`),再放白名單檔 `wifi-macs.csv`(見 [MAC 白名單](#5-mac-白名單);沒有這個檔容器不會啟動)。第一次部署時先放只有表頭 `MAC,名稱,使用者,類別` 的 `wifi-macs.csv`,等第 4 步容器建立並正常啟動後，再依[初始設定](#第一次使用-wifi-allowsh)用 `wifi-allow.sh` 新增或匯入裝置(`wifi-allow.sh` 每次修改都要重新啟動容器並確認成功，容器還沒建立時會還原舊檔)。
   - 在 `wifi-radius` 裡建立 `certs`,上傳 `ca.pem`、`server.pem`、`server.key`,以及 LDAP 的 CA 憑證,檔名改成 `ldap-ca.pem`(`ldap/make-ldap-ca.sh` 產生的 `ca.pem`,不是 Wi-Fi 的 CA)。RADIUS 用它驗證 NAS 的 LDAP 憑證(`require_cert = 'demand'`),NAS 憑證要包含 IPv4 回送位址,見 [LDAP 憑證驗證](../ldap/README.md#ldap-憑證驗證自建-ca)。

**既有 RADIUS 改用 LDAP 憑證驗證**時，請依序操作，避免中斷 Wi-Fi 登入。

先在 NAS 匯入自建 CA 簽發的伺服器憑證（須含 IPv4 回送位址），重新啟動 LDAP。於 NAS 上存放 `ldap-ca.pem` 的目錄執行下列指令，確認出現 `Verify return code: 0 (ok)`。

```sh
openssl s_client -connect <IPv4回送位址>:636 -CAfile ldap-ca.pem -verify_ip <IPv4回送位址> </dev/null
```

備份原本的 `start.sh`、`mods/ldap`，先上傳 `certs/ldap-ca.pem` 再更新這兩個檔案。在 NAS 的 Container Station 應用程式 `wifi-radius` 目錄重建容器。

```sh
docker compose -p wifi-radius -f docker-compose.yml -f docker-compose.resource.yml up -d --force-recreate
```

用第 6 步的 `test-login.sh` 或裝置實際登入，容器 Ready 時還沒連 LDAP。登入失敗就換回備份的兩個檔案再重建。

**首次部署**在 `wifi-radius` 裡建立 `secrets`，放兩個純文字檔，每個檔案只有一行密碼。

| 檔案 | 內容 |
|---|---|
| `ldap_bind_pw` | `ldap-reader` 的密碼 |
| `radius_secret` | 自己產生的一組長的隨機字串，一定要夠長。路由器要填一樣的 |

可用下列指令產生隨機字串。

```sh
openssl rand -base64 24
```

   - **權限**:`wifi-radius` 資料夾只給管理員讀寫，其他人都不能存取，包含裡面的檔案和子資料夾。裡面有私鑰和密碼，`start.sh` 還會用 root 執行。容器用 root 讀檔，不需要開放給其他人。
     - 只設這個子資料夾，不要改上層 `Container`。別的服務(例如 `dns`)需要自己的資料夾可讀。
     - 用 File Station 或 `scp` 手動上傳 `start.sh` 這類檔案後，要在 NAS 上把檔案改成 `chmod 600`(資料夾 `700`),因為 NAS 的共用資料夾不套用 `umask`,新檔案預設其他人也能讀寫。
3. **搬映像檔**:NAS 沒有外網也能部署。在管理電腦(repo 根目錄)執行:

```sh
bash tools/stage-image.sh --nas <NAS 的 SSH 目標> radius/images.lock
bash tools/check-images.sh --nas <NAS 的 SSH 目標> radius/images.lock
```

   - 第一行依 `images.lock` 的 digest 在管理電腦拉下映像檔，搬到 NAS,並確認 Image ID。NAS 上已經是正確版本就跳過。
   - 第二行只檢查，通過(結束代碼 0)才往下建立容器。
   - `compose.yaml` 只寫 `name:tag` 加 `pull_policy: never`,NAS 上沒有這個映像檔時不會去拉，直接失敗。版本由 `images.lock` 固定，做法見 [tools/](../tools/README.md#離線部署映像檔)。
4. **建立容器**:Container Station → 應用程式 → 建立，名稱 `wifi-radius`,貼上 [`compose.yaml`](compose.yaml) 的內容，然後改這些值:
   - `LDAP_BASE_DN`:LDAP 的 base DN。
   - `SYSLOG_HOST`:**NAS 的區網 IP**(登入紀錄送到 NAS 內建的 Syslog 伺服器)。
     - 不能填 IPv4 回送位址或 `localhost` 這類本機位址:NAS 內建的 Syslog 伺服器會**丟掉來源是 IPv4 回送位址的紀錄**(實測),容器裡的 `logger` 仍回報成功，看不出來。
     - 沒填或填本機位址時，容器會停下並說明。
   - `CLIENT_IP`:**NAS 看到的**路由器 IP。
     - 路由器和 NAS 在同一段網路：填路由器的 IP。
     - 路由器在另一段網路、中間有 NAT:填 NAT 轉換後的來源 IP,不是路由器自己的內部 IP。
     - 不確定時，先填路由器的 IP,用手機連一次。IP 不對的話，容器紀錄會寫 `Ignoring request … from unknown client <IP>`,改填那個 IP。
   - 其他值通常不用改:

| 值 | 意思 |
|---|---|
| `LDAP_HOST` | LDAP 伺服器。預設 IPv4 回送位址 = NAS 自己 |
| `LDAP_BIND_USER` | 查詢 LDAP 用的帳號(和節點 sssd 用的同一個),密碼在 `secrets/ldap_bind_pw` |
| `WIFI_GROUP` | 只有這個 LDAP 群組的人能連 Wi-Fi |
| `SYSLOG_PORT` | Syslog 伺服器(TCP)的埠，預設 `514` = NAS 內建的 Syslog 伺服器，見[看登入紀錄](#看登入紀錄)。要是 1-65535,填錯容器會停下並說明。`SYSLOG_HOST` 只能填英數字、點、冒號、減號 |
| `TZ` | 紀錄用的時區。預設 `Asia/Taipei`,和節點、NAS 一致(容器映像檔本身是 UTC)。填不存在的時區容器會停下並說明 |
| `WIFI_FAIL_LIMIT`、`WIFI_FAIL_WINDOW` | 連續登入失敗超過幾次、在幾分鐘內，就送一筆 Err 通知。預設 `5`、`10`。要是 1-99999 的整數，填錯容器會停下並說明 |
| `WIFI_ALERT_MAX` | 每段時間(`WIFI_FAIL_WINDOW` 分鐘)最多送幾筆 Err。帳號和裝置各自計算，各有這麼多筆。預設 `3`。規則同上 |

   - `tmpfs`:連續失敗的次數放在容器裡的 `/run/wifi-radius`,大小 8 MB、最多 2048 個檔案(每個計數檔至少佔 4 KB,8 MB 剛好放得下 2048 個),只有 FreeRADIUS 能寫(群組 101 = 映像檔裡的 `freerad`)。裝置的計數檔超過 1500 個時先刪最舊的，帳號的計數和 Err 額度一定寫得進去。
     - Container Station 3.1.4(Docker 27.1.2、Compose 5.1.1)實測：這些 tmpfs 選項都有效(`/proc/mounts` 有 `size=8192k,nr_inodes=2048,mode=770,gid=101`,資料夾擁有者 0:101),`pull_policy: never` 也接受。
     - `gid=101` 對應目前映像檔裡的 `freerad` 群組。換映像檔時重新確認。

```sh
docker exec wifi-radius getent group freerad
```

   - 其他設定的原因:
     - `network_mode: host`:容器直接用 NAS 的網路，路由器送來的請求來源 IP 才不會被 docker 改掉，`CLIENT_IP` 的檢查才有效。所以上面 `LDAP_HOST` 的 IPv4 回送位址是 NAS 自己(LDAP 沒有 Syslog 那種限制)。
     - `/share/Container/wifi-radius` 掛成唯讀，就是上一步上傳的資料夾。
     - `cap_drop`、`no-new-privileges`:只留 `start.sh` 複製設定和切換成一般使用者需要的權限。
5. **確認啟動**:容器的紀錄最後一行是 `Ready to process requests`。
   - 少填值、少憑證或少密碼時，容器會停下，紀錄寫「缺少環境變數 …」、「缺少憑證 …」或「缺少密碼檔 …」。
6. **改路由器前先測**:用一台有線電腦假裝路由器，現在的 Wi-Fi 不受影響。
   - 暫時把 `CLIENT_IP` 改成這台電腦的 IP(NAS 看到的),重建容器。
   - 在這台電腦執行(需要 docker、這個 repo 和 `ca.pem`):

```sh
bash radius/test-login.sh --server <NAS 的 IP> --user <帳號> --ca ~/wifi-radius-certs/ca.pem
```

- 第一次會建立測試用的映像檔，之後只要 `test/Dockerfile` 沒變就直接用。這台電腦沒有外網的話，可以先在有外網的電腦用同一版 repo 跑一次，再用 `docker save`、`docker load` 把 `nas-setup-radius-tools:<標籤>` 搬過來。
- 會問 RADIUS 密碼(`secrets/radius_secret`)和帳號的密碼，輸入時不顯示。
- 最後一行 `SUCCESS` 是通過,`FAILURE` 是拒絕。伺服器名稱與預設值不同時加 `--name <名稱>`。
- 只在只有管理員能登入的電腦上執行。
- 要測的:在群組的帳號通過;密碼錯誤、不在群組、帳號大小寫不同都拒絕。
- 測完把 `CLIENT_IP` 改回路由器的 IP,重建容器。

## 3. 路由器(ASUS)

路由器要設定的完整清單、網頁位置和設定檔備份還原，見 [network/](../network/README.md)。這裡只列 Wi-Fi 帳號登入相關的欄位。

「網路」頁編輯現有的「主網路」,2.4G、5G-1、5G-2、6G 四個頻段都設成(目前開著 Smart Connect;畫面細節見 [network/](../network/README.md#2-目前的-asus-路由器)):

| 欄位 | 值 |
|---|---|
| 授權方式 | 2.4G、5G-1、5G-2 選 WPA2/WPA3-Enterprise;6G 只能選 WPA3-Enterprise |
| 伺服器 IP 位址 | NAS 的 IP |
| 伺服器通訊埠 | 1812 |
| 連線密碼 | 跟 `secrets/radius_secret` 一樣 |

- 第一組訪客網路也設成同一個 SSID 和同樣的值，並開「存取區域網路」(見[限制](#限制))。
- 改設定時，已經連著的裝置會斷線，要用帳號密碼重連。

## 4. 手機/電腦連線

各系統的步驟在 [guide/](guide/連線說明.md)。使用者拿到的是填好 Wi-Fi 名稱的副本，和[用戶端一鍵設定檔](#用戶端一鍵設定檔)一起放在 NAS 共用資料夾和隨身碟。

共同設定:

| 項目 | 值 |
|---|---|
| EAP 方法 | **TTLS** |
| 第二階段(內部)驗證 | **PAP** |
| 身分 | 自己的 LDAP 帳號 |
| 匿名身分 | `anonymous` |
| CA 憑證 | **一定要指定** `ca.pem` |
| 網域(伺服器名稱) | **一定要填** `radius.wifi.lan`(`make-certs.sh --name` 設的名稱) |

- **不可以選「不驗證憑證」或「首次使用時信任」**。不驗證就可能把密碼交給假的 Wi-Fi。
- **匿名身分填 `anonymous`**。這樣帳號不會以明文送出。
  - 代價是憑證出錯時，紀錄只看得到 `anonymous`。改用裝置的 MAC 找人:紀錄同一行的 `cli` 後面就是 MAC。
  - 帳密錯誤或不在群組時不受影響，`via TLS tunnel` 那行仍是真正的帳號。
  - 填 `名稱@網域` 的話，網域要有點(例如 `anonymous@example.com`),不然會被拒絕。
- 發給使用者的 CA 檔是 `ca.pem` 改名成 `wifi-ca.pem`(只有 CA,不含私鑰)。CA 是 `Wi-Fi RADIUS CA`,2036 年到期。指紋寫在 `guide/` 的說明裡，換 CA 時要一起改。
- Windows 11 手動設定時要先用 `certutil` 匯入 CA(一鍵設定檔會自己匯入):只填根 CA 指紋時，這張 CA 必須已在信任的根憑證存放區。再填 SHA-1 指紋(不含空格或冒號)和伺服器名稱。

需要移除 CA 時，在 PowerShell 執行下列指令。

```powershell
certutil -user -delstore Root "Wi-Fi RADIUS CA"
```

### Apple 描述檔

iPhone、iPad、Mac 在 Wi-Fi 畫面直接設定 TTLS 時，內部驗證預設是 MSCHAPv2,會被拒絕，只能用描述檔改成 PAP。

描述檔由 `client/build-kit.sh`(`client/make-mobileconfig.py`)產生，見[用戶端一鍵設定檔](#用戶端一鍵設定檔)。內含兩個項目：憑證(`ca.pem`)和 Wi-Fi。

Wi-Fi 項目裡的 `EAPClientConfiguration`:

| 鍵 | 值 | 作用 |
|---|---|---|
| `AcceptEAPTypes` | 陣列 `[21]` | 只用 TTLS |
| `TTLSInnerAuthentication` | `PAP` | 預設是 `MSCHAPv2`,一定要改 |
| `TLSTrustedServerNames` | 陣列 `[radius.wifi.lan]` | 只信任這個名稱 |
| `PayloadCertificateAnchorUUID` | 陣列，放同一份描述檔裡 CA 憑證項目的 UUID | 只信任這張 CA |
| `OuterIdentity` | `anonymous` | 帳號不會以明文出現在無線訊號裡 |
| `UserName`、`UserPassword` | 不要填 | 連線時由使用者自己輸入 |

- 設了 `TLSTrustedServerNames` 後，憑證不符會直接失敗，不會問使用者要不要信任。
- 不要加 `TLSAllowTrustExceptions`。
- 同一份描述檔可以給所有人用。裡面沒有帳號密碼，但有 SSID,不要放進公開的 repo。

參考:[EAPClientConfiguration](https://developer.apple.com/documentation/devicemanagement/wifi/eapclientconfiguration-data.dictionary)、[iPhone 安裝描述檔](https://support.apple.com/guide/iphone/iph6c493b19/ios)、[Mac 安裝描述檔](https://support.apple.com/guide/mac-help/mh35561/mac)。

### 各系統實測狀態

| 系統 | 狀態 |
|---|---|
| Linux | 2026-12-23 實際連線成功 |
| Linux wpa_supplicant 2.10 | 在容器用 `eapol_test` 測過登入、錯誤 CA、錯誤伺服器名稱 |
| Linux nmcli | 確認指令產生正確的設定檔(NetworkManager 1.52.1、1.54.3,`domain-match`);刪除設定:見[連線說明](guide/連線說明.md#登記裝置)中的 [Linux「連不上」](guide/Linux/連線說明-Linux.md#連不上) |
| Windows 11 | 2026-12-23 實際連線成功(匯入 CA + 指紋)。一直要求帳密、RADIUS 沒收到請求時，忘記網路後用「新增網路」重新加入才成功 |
| Android、iPhone / iPad、macOS | 未實測，步驟依官方文件整理 |

`guide/` 各系統步驟的參考:

- Android:[安裝憑證、「不驗證」選項已移除](https://support.google.com/pixelphone/answer/2844832?hl=en)、[首次使用時信任](https://source.android.com/docs/core/connect/wifi-tofu)
- Windows:[用 Settings 新增 802.1X 網路](https://learn.microsoft.com/en-us/windows-server/networking/technologies/extensible-authentication-protocol/configure-eap-profiles)、[EAP-TTLS 各選項說明](https://learn.microsoft.com/en-us/windows-server/networking/technologies/extensible-authentication-protocol/network-access)
- Linux:[NetworkManager 802-1x 設定](https://networkmanager.dev/docs/api/latest/settings-802-1x.html)

## 5. MAC 白名單

帳密正確**而且**裝置的 MAC 在白名單裡，才能連 Wi-Fi。只有帳密、或只有 MAC 都連不上：**密碼一定要輸入**,白名單不會取代帳密。

- 白名單決定「哪些裝置可以連」;「使用者」欄用來記錄這台是誰的。
- 主檔在 NAS 的 `wifi-radius/wifi-macs.csv`,用 [`wifi-allow.sh`](#管理白名單) 改。Notion 設備總表是唯讀的鏡像，每次改完自動同步過去，不要在 Notion 改。
- 檢查在 RADIUS 做，不在路由器。
- 不在白名單的裝置在第一個封包就被拒絕，不會去問 LDAP,也不算密碼錯誤次數。
- 拒絕的紀錄送到 NAS Syslog,等級是 notice,不會寄信:
  - 不在白名單:`Login rejected, device not in Wi-Fi allowlist: [anonymous] (client … cli MAC)`
  - 容器紀錄是 `Login incorrect (device not in Wi-Fi allowlist)`。
  - EAP 的拒絕不會把原因(`Reply-Message`)傳給裝置，裝置只會顯示連線失敗。
- 白名單有兩種模式，放在同目錄的 `wifi-mode.conf`。只接受一行 `WIFI_MAC_MODE=enforce` 或 `WIFI_MAC_MODE=report`。缺檔時採用 enforce，內容不合法就停止。
  - `enforce`(預設):不在名單就拒絕。
  - `report`:照樣放行，只記一筆 `… (report only, allowed)` 的 notice。改名單前可以先切到 report 看會擋到誰。
- 白名單是多一道關卡，不能取代帳密。

### 第一次使用 wifi-allow.sh

管理用電腦要能用 SSH 金鑰登入 NAS。先在 [Notion Developer portal](https://app.notion.com/developers/connections) 為工作區建立 internal connection，開啟 Read content、Update content、Insert content。在設備總表的「⋯ → Add connections」加入這個連線，取得資料來源 ID。把 token 單獨存到 repo 外的檔案，權限設為 600。

腳本優先讀 `WIFI_ALLOW_CONF` 指定的檔案，否則讀 `${XDG_CONFIG_HOME:-$HOME/.config}/nas_setup/wifi-allow.conf`。每行一個設定，值不加引號，token 檔填絕對路徑。

```text
NAS=<NAS的SSH別名>
DIR=/share/Container/wifi-radius
NOTION_TOKEN_FILE=<token檔的絕對路徑>
NOTION_DATA_SOURCE=<設備總表的資料來源ID>
```

`DIR` 預設如上，`NOTION_API` 預設為 `https://api.notion.com`。先列出 NAS 名單。若首次部署要沿用 Notion 的舊資料，先[匯入](#第一次從-notion-匯入只用一次)再[同步](#同步到-notion)。

```bash
bash radius/wifi-allow.sh list
```

### 管理白名單

請使用者執行 Wi-Fi 套件裡的 MAC 腳本並交回 `mac-<hostname>.txt`。

在自己的電腦安裝 Bash 及 Python 3，先完成[初始設定](#第一次使用-wifi-allowsh)。新增或修改見[新成員連 Wi-Fi](#新成員連-wi-fi)。使用者可省略，新裝置預設為個人裝置，可加 `--category 網路孔`。重複新增同一 MAC 會更新名稱，未指定的使用者與類別沿用舊值，使用者填 `-` 才會清空。

移除裝置或切換模式時，擇一執行。

```bash
bash radius/wifi-allow.sh remove <MAC>
bash radius/wifi-allow.sh mode <report或enforce>
```

**從舊版升級**。先完成舊版未套用的修改，確認沒有其他人正在編輯。把新版 `conf/start.sh` 上傳至 NAS 設定資料夾，先不要重啟。執行 `bash radius/wifi-allow.sh migrate`，將舊的 `wifi-macs.txt` 轉為同目錄的 `wifi-macs.csv` 和 `wifi-mode.conf`，並重啟確認。舊檔保留，舊格式的 `-` 轉成空欄。已有 CSV 就停止。若寫入 CSV 後斷線，可用 `list` 確認模式，再執行一次相同模式的 `mode` 完成套用。若啟動失敗已還原成只有舊名單，需修正問題後重新遷移，或換回舊版啟動腳本。

離線轉換可執行 `bash radius/wifi-allow.sh migrate --file ./wifi-macs.txt`，產物放在舊檔所在目錄。新版容器只讀 CSV，請將兩個新檔與新版啟動腳本一起部署。

- 每次修改：從 NAS 讀名單 → 修改 → 把名單和模式設定以相同時間戳備份到 `wifi-radius/backup/`(權限 600)→ 寫回 → 重新啟動容器，確認容器真的重新啟動、而且新的紀錄出現 `Ready to process requests`(沒有正常啟動就還原舊檔再啟動一次)→ 同步到 Notion。
- 連不上 NAS 或讀不到名單時停止，不會寫出不完整的名單。讀取之後名單被別人改過、或別人正在修改時也停止，重跑一次即可。
- 新名單傳到 NAS 後先核對內容，傳送中斷、內容不完整時不寫入。
- 寫入後、確認重新啟動前中斷(例如斷線)時,NAS 上會留下「還沒確認套用」的標記;重跑同一個指令會再重新啟動一次，確認後才同步 Notion。
- 同一時間只能有一個修改:NAS 上的 `wifi-radius/.wifi-macs.lock` 是修改中的鎖，結束時自動刪除。NAS 突然斷電等情況留下這個資料夾時，確定沒有人在改再手動刪除。
- 安全檢查:`wifi-radius`、`wifi-radius/backup`、`wifi-macs.csv`、`wifi-mode.conf` 要是 root 或自己擁有、不能是符號連結，其他帳號不能寫，群組可寫只接受 gid 0(QNAP 的 administrators);不符合就停止，不寫入(`sync-to-notion` 也檢查 `wifi-radius` 和這兩個檔案，不符合就不同步)。`docker` 從 PATH 或 Container Station 的套件設定找，不會到共用資料夾裡找;執行時用原本的路徑，檢查原本路徑所在的資料夾、實際的程式和它的資料夾，不符合也停止。
- 上層共用資料夾(例如 `Container`)的權限由 NAS 管理者設定，只給管理員寫入。
- 未套用標記(`wifi-radius/.wifi-macs.pending`)只記備份檔名;內容不對、指向的備份不存在、是符號連結或權限不對時停止，確認後刪除標記再重跑。
- 重新啟動約幾秒，期間新的連線會失敗，已經連著的裝置不受影響。內容沒變時不寫檔、不重新啟動。
- 容器從 `/opt/wifi/wifi-macs.csv` 讀取名單。第一列固定為 `MAC,名稱,使用者,類別`，沒有裝置時只留表頭。空欄留空。含逗號、雙引號或換行的欄位用雙引號包住，欄內的雙引號寫成兩個。讀取接受 UTF-8 有無 BOM、CRLF 或 LF，寫出使用 UTF-8 BOM 和 CRLF，方便用 Excel 開啟。
- `mode` 只改同目錄的 `wifi-mode.conf`。如果原本沒有模式檔，NAS 會用空的模式備份代表缺檔，還原時移除新建的模式檔。
- 只改本機的檔案、不連 NAS(測試用):加 `--file 檔案`。新建的檔案權限 600,已有的保留原本的權限。`sync-to-notion` 不能用 `--file`,一定從 NAS 的主檔同步。

### 第一次從 Notion 匯入(只用一次)

從 Notion 遷移時先完成[初始設定](#第一次使用-wifi-allowsh)。匯入會取代 NAS 名單。從設備總表的「Wi-Fi 白名單」檢視選「⋯ → 匯出 → Markdown & CSV」，勾「只匯出目前檢視」。

```bash
bash radius/wifi-allow.sh import-csv --csv <匯出的CSV>
```

- 只收有 MAC、Ethernet/Wi-Fi 是 Wi-Fi(或空白)的列;CSV 有「Wi-Fi 白名單」欄時只收勾選的列(不小心匯出整張設備總表時，不會把已移出白名單的裝置加回來);匯入結果是 0 台時停止;CSV 有密碼類欄位時停止；會移除超過 3 台時要加 `--allow-removed`。
- 舊的 `sync-from-csv` 已停用。匯出的 CSV 用完就刪，不要放進公開 repo。

### 同步到 Notion

Notion 設備總表的「Wi-Fi 白名單」檢視是 NAS 名單的鏡像(唯讀，檢視名稱標示「由 NAS 同步，請勿在此修改」)。檢視只顯示勾選了「Wi-Fi 白名單」欄的列。

- 每次 `add`、`remove`、`mode` 之後自動同步，也可以手動跑 `sync-to-notion`。
- 同一時間只有一個同步(NAS 上的 `wifi-radius/.wifi-notion.lock`,別人正在同步時最多等 2 分鐘);拿到同步鎖後，再等正在進行的修改完成(`.wifi-macs.lock`)才讀 NAS 的名單，有還沒確認套用的修改時不同步。所以不會用舊的、或之後被還原的名單蓋掉 Notion。
- 會取消超過 3 列的「Wi-Fi 白名單」勾選，或 NAS 名單是空的但 Notion 有勾選時，列出那些裝置並停止;確定要取消就加 `--allow-removed`。
- 要同步的名單筆數和 NAS 上的不一致(例如本機暫存空間不足)時停止，不寫 Notion。
- 只寫名稱、類別、MAC、使用者、Ethernet/Wi-Fi 和「Wi-Fi 白名單」勾選欄，**不會寫密碼**。
- 名單上的裝置：用 MAC 找到那一列就更新，找不到就新增一列(Wi-Fi、勾選)。名單上沒寫類別時不改 Notion 的類別。
- 不在名單的列只取消「Wi-Fi 白名單」勾選，不刪除(設備總表也記錄其他資訊)。
- Notion 裡同 MAC 有好幾列(不論有線或無線)、或同 MAC 的那一列是有線(Ethernet)網卡時，那台不同步，列出來並回傳失敗。
- Notion 同步失敗時,NAS 上的修改仍然有效;照提示修好後跑 `sync-to-notion`。

手動同步前確認已完成[初始設定](#第一次使用-wifi-allowsh)。

```bash
bash radius/wifi-allow.sh sync-to-notion
```

決定與進度見 [#79](https://github.com/ycpss91255-lab/nas_setup/issues/79)。

## 日常管理

- 新增成員見[新成員連 Wi-Fi](#新成員連-wi-fi)。
- **停用人**:移出 Wi-Fi 群組或刪除 LDAP 帳號。已經連著的裝置下次重新連線時才會被擋。
- **看登入紀錄**:見下面的[看登入紀錄](#看登入紀錄)。
- **換路由器**:新的路由器要支援 WPA2/WPA3-Enterprise(外部 RADIUS)。照[第 3 節](#3-路由器asus)填同樣的值;NAS 看到的來源 IP 變了，就改 `CLIENT_IP` 再重建容器。手機和電腦不用改。
- **改設定**:在 File Station 改 `wifi-radius` 裡的檔案，然後重新啟動容器。

### 看登入紀錄

每次登入成功、失敗會送一行到 NAS 的 Syslog 伺服器，和節點的紀錄放在同一個地方。

- **NAS 網頁**:Syslog 伺服器 → Syslog 檢視器，搜尋 `wifi-radius`。
  - 等級:

| 紀錄 | 等級 | 寄信 |
|---|---|---|
| `Login OK: [帳號] (client wifi_ap cli <裝置 MAC>)` | Info | 不寄 |
| `Login incorrect: [帳號] (client wifi_ap cli <裝置 MAC>)` | Notice | 不寄 |
| `Wi-Fi login failures: account user01 failed 6 times in 10 min (AP 192.0.2.1, device 02-00-00-00-00-01).` | **Err** | 寄 |
| `Wi-Fi login failures: device 02-00-00-00-00-01 failed 6 times in 10 min, last account user01 (AP 192.0.2.1).` | **Err** | 寄 |
| `Wi-Fi alerts paused: further account alerts suppressed until 08:10 (limit 3 per 10 min).` | **Err** | 寄 |
| `Wi-Fi alert summary: 2 account alerts suppressed in the last 10 min: [user04] [user05]` | **Err** | 寄 |
| `login failure counter skipped: [帳號] (…)` | Notice | 不寄 |
| `login failure counter storage full: [帳號] (…)` | Notice | 不寄 |

  - 成功:`wifi-radius: Login OK: [帳號] (client wifi_ap cli <裝置 MAC>)`,等級 Info。
  - 失敗:`wifi-radius: Login incorrect: [帳號] (client wifi_ap cli <裝置 MAC>)`,等級 Notice。密碼錯誤、帳號不存在、不在群組都是這行。
  - 帳號是 TLS 通道裡真正驗證過的帳號，一次登入一行。
  - 帳號是 `anonymous`(或裝置填的匿名身分)的失敗：沒有進到帳密檢查就被拒絕，通常是裝置不信任憑證(CA 或伺服器名稱不對)、或不是 EAP 的請求。用 `cli` 後面的 MAC 找裝置，再看容器紀錄的原因。
  - 帳號或 MAC 含空白、換行、控制字元，或英數符號以外的字元(例如中文)時記成 `<invalid>`,避免偽造出另一行紀錄。容器紀錄則照 FreeRADIUS 的做法，把控制字元顯示成 `\n` 這類跳脫字元。
  - Syslog 伺服器沒有回應時，每一行最多等 5 秒就放棄，不會累積大量等待中的程式。
  - 用 TCP 送出，設施是 authpriv,和節點的 SSH 登入紀錄同一類。
  - 一般的成功、失敗都低於 Err,不會觸發寄信。
  - **連續失敗通知(Err,會寄信)**:
    - 同一個帳號連續失敗超過 `WIFI_FAIL_LIMIT` 次(預設 5,也就是第 6 次),而且從第一次失敗算起在 `WIFI_FAIL_WINDOW` 分鐘內(預設 10),送一筆 `Wi-Fi login failures: account user01 …`。該帳號成功登入一次就重新計算。
    - 同一台裝置(MAC)不論試哪些帳號，失敗次數用同樣的規則計算，送一筆 `Wi-Fi login failures: device 02-00-00-00-00-01 …`，列出最後試的帳號和 AP。用來發現一台裝置輪流猜很多人的密碼。這個計數不會因為某個帳號成功而重新計算;MAC 是 `<invalid>` 時不算。
    - 同一段時間內，同一個帳號或裝置最多只送一筆;過了時間範圍再從頭算。
    - 時間範圍是固定的：從第一次失敗開始算 `WIFI_FAIL_WINDOW` 分鐘，不是滑動的。
    - LDAP 裡沒有的帳號(打錯、亂猜)和 `<invalid>` 不算帳號次數，只算裝置次數，避免亂填帳號就能一直觸發寄信。
    - 帳號和裝置的 Err 各有自己的額度，每段時間各最多 `WIFI_ALERT_MAX` 筆(預設 3)。裝置的雜訊(例如亂填帳號)用不到帳號的額度。
    - 超過額度時送一筆 「Wi-Fi alerts paused」，註明帳號類或裝置類通知暫停到幾點幾分。時間到後下一次有人登入時，送一筆「Wi-Fi alert summary」，列出沒寄出的筆數和前 5 個帳號或 MAC。
    - 只算 TLS 通道裡的帳密失敗。憑證不對、不是 EAP 這類外層的拒絕不算(多半是裝置設定錯誤，會一直自動重試)。
    - 次數存在記憶體(tmpfs `/run/wifi-radius`),容器停止、重新啟動或重建都會歸零;啟動時也會先清空。超過時間範圍的計數檔會自動刪掉。
    - 計數檔名是帳號、MAC 的 SHA-256,很長的帳號也能計算。
    - 收到通知後由管理員處理。
    - 計數記不下來時，登入和一般的成功、失敗紀錄照常，另外送一筆 Notice,這次不計次:
      - 資料夾不能寫、2 秒內鎖不到:`login failure counter skipped`。登入成功時也可能送這行，意思是這次沒有把該帳號的計數歸零。
      - 計數檔寫不進去(例如空間滿了):`login failure counter storage full`。
    - 同一個帳號的成功和失敗幾乎同時發生時，兩個請求各自非同步記錄，先後順序可能顛倒(例如先記到成功、再記到失敗),計數也照收到的順序算。
  - NAS 的 Syslog 伺服器沒開或連不上時，**Wi-Fi 登入照常**,只是那段時間的紀錄不會送到 NAS(不會暫存補送);容器紀錄裡仍有。
  - 要送到別台 Syslog 伺服器：改 `compose.yaml` 的 `SYSLOG_HOST`、`SYSLOG_PORT`,重建容器。
  - 只送登入結果。路由器 IP 或連線密碼不對(請求被忽略)、容器啟動錯誤只在容器紀錄。
  - NAS 上實測:`SYSLOG_HOST` 填 NAS 的區網 IP 時收得到，主機名稱欄位是 NAS 的名稱、程式名稱欄位是 `wifi-radius`。填 IPv4 回送位址時 NAS 的 Syslog 伺服器會丟掉，檢視器看不到。
  - 時間用 `TZ` 的時區(預設台北時間)送出，格式不含時區(和節點的 rsyslog 一樣)。待確認：檢視器顯示的時間和節點的紀錄一致，沒有差 8 小時。
- **容器紀錄**（細節、啟動錯誤）可從 Container Station → `wifi-radius` → 紀錄查看，或在 NAS 執行下列指令。

```sh
docker logs wifi-radius
```

  - 一次登入會有兩行。**看有 `via TLS tunnel` 的那行**,那才是真正驗證過的帳號;另一行是匿名身分，可以亂填。
  - 成功：`Login OK: [帳號]`。
  - 失敗:`Login incorrect` / `Invalid user`(不存在或不在群組)。
  - 裝置不信任憑證:`Alert read:fatal:unknown CA`(CA 不對)或 `Alert read:fatal:internal error`(伺服器名稱不對，Linux 實測)。
  - `Ignoring request … from unknown client`:`CLIENT_IP` 不對。
  - `Shared secret is incorrect`:路由器的連線密碼和 `secrets/radius_secret` 不一樣。
  - 完全沒有紀錄：請求沒送到 NAS。
  - 紀錄不含密碼。

## 實測結果

2026-12-21 在隔離的 docker 網路測試:FreeRADIUS 3.2.11、OpenLDAP(只開 LDAPS)、`eapol_test` 2.10(模擬路由器加手機)。帳號密碼都是假的。

| 測試 | 結果 |
|---|---|
| 帳密正確、在群組 | 通過，兩端的加密金鑰(MPPE)一致 |
| 密碼錯誤 | 拒絕 |
| 帳號不存在 | 拒絕 |
| 不在群組 / 移出群組後再連 | 拒絕 |
| 帳號大小寫不同、後面多空格 | 拒絕 |
| 空密碼(測試用的 LDAP 刻意設成允許沒有密碼的登入) | 拒絕。FreeRADIUS 的 LDAP 模組不會用空密碼登入 LDAP |
| 帳號含 `*`、`)(` 等 LDAP 查詢用的字元 | 拒絕。查詢前會跳脫這些字元 |
| LDAP 停機 | 拒絕 |
| `ldap-reader` 的密碼錯誤 | 拒絕 |
| 指定正確的 CA 和伺服器名稱 | 通過 |
| CA 不對、伺服器名稱不對 | 裝置自己中斷，**密碼沒有送出** |
| 假的伺服器(別的 CA 簽的)、裝置有驗證 | 裝置自己中斷，密碼沒有送出 |
| RADIUS 密碼錯誤 | 沒有回應，容器紀錄會寫原因 |
| 來源 IP 不是 `CLIENT_IP` | 沒有回應，容器紀錄會寫來源 IP |
| PEAP-MSCHAPv2 | 拒絕，沒有建立通道 |
| TTLS 但內部用 MSCHAPv2 / CHAP / GTC | 拒絕，沒有拿去問 LDAP |
| 匿名身分填 `anonymous`、`anonymous@example.com` | 通過 |
| 匿名身分填別人的帳號 | 沒有用，仍檢查通道內的帳號 |
| TLS 1.2 | 通過 |
| 裝置只用 TLS 1.3 | 目前的設定拒絕;測試時把上限改成 1.3 就通過 |
| `--renew` 換發伺服器憑證、裝置不改設定 | 通過 |
| 容器紀錄有沒有密碼 | 沒有(使用者密碼、`ldap-reader` 密碼、RADIUS 密碼都沒有) |
| 沒有 EAP 的 PAP 請求，帳密正確 | 拒絕 |
| 密碼(`ldap-reader`、RADIUS)含引號、反斜線、`$`、`%`、`#`、空白 | 通過 |
| `docker inspect` 看得到密碼嗎 | 看不到 |
| 登入成功、失敗送到 Syslog 伺服器(測試用的 TCP 接收端) | 收到。通道內的失敗只記一筆，帳號是真正的帳號 |
| 帳號夾帶換行，想偽造一行 `Login OK` | 記成 `<invalid>`,沒有多出偽造的行 |
| Syslog 接收端停止時登入 | 通過 |
| 帳號結尾多一個換行 | 記成 `<invalid>`,沒有斷成兩行 |
| 送出的時間 | 台北時間 |
| Syslog 伺服器一直沒回應 | 每行最多等 5 秒 |
| 同一帳號連續失敗第 6 次 | 送一筆 Err,之後同一段時間內不再送 |
| 失敗 5 次後成功，再失敗 1 次 | 不送 Err |
| 同一台裝置試 6 個不同帳號都失敗 | 送一筆 Err(裝置) |
| 同時 12 個失敗 | 次數正確，只送一筆 Err |
| 不存在的帳號失敗 7 次 | 不送帳號的 Err;同一台裝置試 6 個不存在的帳號，送一筆裝置的 Err |
| 5 個帳號都觸發 | 只送 3 筆 Err 加一筆暫停通知;時間結束後送一筆摘要(列出被壓下的帳號),再恢復 |
| 3 台裝置各試 6 個不存在的帳號，再有存在的帳號失敗 7 次 | 帳號的 Err 照常送出(裝置的額度另外算) |
| 計數資料夾被塞滿 2000 多個檔案 | 刪掉最舊的裝置計數檔，存在的帳號仍送 Err |
| 300 個字元的帳號 | 照常計次 |
| 鎖不到 | 送一筆 Notice,登入照常 |
| `SYSLOG_HOST`、`SYSLOG_PORT` 填錯 | 容器停下並說明是哪個值 |
| `SYSLOG_HOST` 沒填、填 IPv4 回送位址、本機名稱、IPv6 回送位址 | 容器停下，說明要填 NAS 的區網 IP |
| NAS 實測(2026-12-23):送到 NAS 的 Syslog 伺服器 | 從 IPv4 回送位址送的被丟掉;從 NAS 的區網 IP 送的收到，主機名稱、程式名稱欄位正確 |
| NAS 實測：帳號大小寫不同 | 拒絕(`Invalid user`) |
| NAS 實測:Container Station 的 tmpfs 選項、`pull_policy: never` | 都有效 |

主要的檢查可以重跑(需要 docker):

- `radius/test/run.sh`:啟動真的 FreeRADIUS、OpenLDAP 和接收 syslog 的測試容器,放在不能連外的測試網路(由 docker 自動分配網段)。每次用不同的專案名稱，可以同時跑多份，結束後自動刪除。rootless docker、containerd 映像檔儲存也能跑:映像檔用 `docker save` 取出的設定 digest 比對 `images.lock` 的 Image ID,並檢查產生的私鑰屬於執行者、權限 600。
- `test/run.sh radius/test/make-certs.bats`:憑證的產生與換發;rootless docker 時容器用 `0:0`(對應回執行者本人),一般 docker 用執行者的 uid:gid,連不到 docker 時停止。
- `test/run.sh radius/test/start.bats`:`start.sh` 讀密碼檔、檢查 syslog 和連續失敗的設定。
- `test/run.sh radius/test/files.bats`:設定檔、compose、腳本沒有註解;`make-certs.sh --help` 顯示用法。
- `test/run.sh radius/test/compose.bats`:FreeRADIUS 版本不低於 3.2.11 且 compose、`make-certs.sh` 一致;compose 的連續失敗次數和分鐘數和 `start.sh` 預設一致，並經 `start.sh`、`mods/wifi_syslog` 交給 `wifi-log.sh` 使用(也用和預設不同的值驗一次)。只在測試容器裡跑;`/opt/wifi`、`/etc/freeradius`、`/run/wifi-radius` 已經存在時跳過，測試用的檔案都放在暫存目錄，結束只刪暫存目錄和自己建的連結。
- `test/run.sh radius/test/wifi-log.bats`:連續失敗的計算(時間範圍、成功後重新計算、裝置、同時多個請求、記不下來時)。

沒測的:NAT 環境。真的路由器和裝置的連線狀態見[各系統實測狀態](#各系統實測狀態)。

## 還原(不用了)

1. 路由器：驗證方式改回 WPA2/WPA3-Personal,填回原本的 Wi-Fi 密碼。
   - 路由器的 MAC 白名單目前是關閉的，要不要重新打開一起決定。RADIUS 的白名單在容器停掉後就不再檢查；名單檔在 NAS 的 `wifi-radius` 資料夾，第 3 步刪資料夾時一起刪掉。
2. Container Station:停止並刪除 `wifi-radius` 應用程式。
3. File Station:刪除 `Container/wifi-radius`。
4. LDAP 的 Wi-Fi 群組可以留著，也可以刪掉。

## 用戶端一鍵設定檔

每個系統各有一個檔案，使用者不用自己填 EAP 欄位，執行或安裝後只要輸入自己的 LDAP 帳號密碼。

SSID 和 CA 不放進這個 repo。管理員用產生器把它們填進範本，產生的檔案只放 NAS 共用資料夾和隨身碟。

### 產生和發佈(管理員)

以下指令都在這個 repo 的資料夾裡執行。每次開始前先更新到最新版:

```sh
cd <repo 的資料夾>
git switch main && git pull
```

1. 第一次用：在自己放實驗室資料的工作資料夾裡建立設定檔(不要放在 repo 裡)。下面的 `<工作資料夾>` 換成那個資料夾:

```sh
cp radius/client/kit.conf.example "<工作資料夾>/kit.conf"
chmod 600 "<工作資料夾>/kit.conf"
```

   用文字編輯器打開 `<工作資料夾>/kit.conf`,把 `YOUR_…` 換成實際的值。刪掉用不到的 `PUBLISH` 和 `PUBLISH_NO_SUMS` 行。

| 欄位 | 填什麼 |
|---|---|
| `SSID` | Wi-Fi 名稱 |
| `CA` | CA 憑證檔(`wifi-ca.pem`)的位置 |
| `CA_SHA256` | CA 的 SHA-256 指紋，可貼下方指令輸出的整行或 `=` 後面的值 |
| `GUIDE` | 寫 `repo`,就用這個 repo 的 `radius/guide/`,產生填好 Wi-Fi 名稱的 `連線說明.md` 和各系統資料夾裡的說明 |
| `OUT` | 成品放哪個資料夾。不能放在 git repo 裡，腳本會擋 |
| `PUBLISH` | 發佈到哪裡，一行一個。本機資料夾(例如隨身碟)直接寫路徑;NAS 寫 `<ssh 設定裡的主機名稱>:<NAS 上的路徑>`,前面不要加 `ssh` |
| `PUBLISH_NO_SUMS` | 格式同 `PUBLISH`，可單用或混用。新人資料夾用這個設定，目的地核對通過後會刪除 `管理員用/SHA256SUMS`，若 `管理員用` 變空也會一併刪除。 |

查詢 CA 指紋。

```sh
openssl x509 -noout -fingerprint -sha256 -in wifi-ca.pem
```

   - `~/` 是家目錄，相對路徑從設定檔所在的資料夾算起(NAS 上的路徑不會換)。
   - 設定檔裡的值不要加引號(指令裡的路徑有空白時要加)。只有 `#` 開頭的整行算註解。
   - 設定檔裡沒有密碼。發佈到 NAS 時,ssh 會照平常的方式登入，會連兩次(先檢查、再複製);用密碼登入的話會問兩次。

2. 產生成品:

```sh
bash radius/client/build-kit.sh --config "<工作資料夾>/kit.conf"
```

   - 有給 `--guide` 時，每份說明會另外產生同名 PDF。轉檔在 Docker 容器裡執行(`radius/client/pdf/`)，所以這台電腦要能執行 `docker`。
   - 指紋不符、`guide/` 裡的指紋和 CA 不同，都會停止，不產生任何檔案。
   - 說明裡沒有 `YOUR_SSID`、還有「管理員告訴你」、大綱連結對不到標題、或連結指到說明裡沒有的檔案，也會停止。
   - `OUT` 裡有不屬於這次成品的檔案(例如舊的平放版、舊 SSID 的描述檔)時，什麼都不寫就停止，先把它們移走。

3. 插上隨身碟，確認 NAS 連得到，然後發佈:

```sh
bash radius/client/publish-kit.sh --config "<工作資料夾>/kit.conf"
```

   - 先核對成品的 `管理員用/SHA256SUMS`，再預檢所有目的地和現有的系統子資料夾。資料夾必須可寫入、可進入。全部通過才開始複製。
   - 每個目的地都會更新 `管理員用/SHA256SUMS` 列的檔案和 `管理員用/SHA256SUMS` 本身。
     - 內容相同的檔案不動。
     - 內容不同的檔案直接換新，不另做備份。
     - 最上層的舊版 `SHA256SUMS`、`.SHA256SUMS`、`CONNECT.md`、`*.mobileconfig`、`wifi-ca.pem`、`wifi-ca.crt`、`wifi-setup-linux.sh`、`wifi-setup-windows.cmd`、`wifi-setup-windows.ps1`，以及 `Windows/` 裡的舊腳本 `wifi-setup-windows.cmd`、`wifi-setup-windows.ps1`、`wifi-mac-windows.cmd`、`wifi-mac-windows.ps1`，若未列入新清單，會直接刪除。其他未列入清單的檔案保留。
     - 目的地沒有的系統資料夾會自動建立。系統資料夾是符號連結或一般檔案時，什麼都不改就停止。
   - 換完在目的地再核對一次，本機資料夾會 `sync`。`PUBLISH_NO_SUMS` 目的地核對通過後會刪除 `管理員用/SHA256SUMS`。每個目的地都看到「核對完成」才拔隨身碟。
   - 換了 SSID 的話，舊的 `macOS與iPhone/<舊 SSID>.mobileconfig` 會留在目的地，要自己刪掉或改名，免得有人裝錯。

- 換 CA、換 SSID、改了範本或 `guide/`,都要重新產生再發佈。
- 說明是從目前這份 repo 的 `guide/` 產生的。有人用還沒 merge 的新版說明發佈過時，用 main 發佈會把它蓋回舊版。發佈前先確認說明的修改都已經 merge。
- 舊版用 git 重新產生,NAS 上的舊版用快照還原。

不用設定檔時可直接指定參數。產生時若也給 `--config`，只從設定檔補上未指定的參數。

```bash
bash radius/client/build-kit.sh --ssid <SSID> --ca wifi-ca.pem --out <資料夾> --expect-sha256 <指紋> --guide repo
```

發佈時指定目的地就不讀設定檔，直接使用指定的成品和目的地。

```bash
bash radius/client/publish-kit.sh <成品資料夾> <目的地>...
```

產生的檔案依系統分資料夾。每個資料夾自己就是完整的一份(需要 CA 的資料夾各有一份 CA),使用者只要拿自己系統的那個資料夾:

| 檔案 | 給誰 | 做什麼 |
|---|---|---|
| `Windows/wifi-windows.cmd` | Windows 11 | 點兩下開啟選單 |
| `Windows/scripts/wifi-windows.ps1` | Windows 11 | 依選項執行查詢或設定腳本 |
| `Windows/scripts/wifi-mac-windows.ps1` | Windows 11 | 查 MAC，報告優先存到 `Windows/`，失敗再試桌面、家目錄 |
| `Windows/scripts/wifi-setup-windows.ps1` | Windows 11 | 匯入 CA 到目前使用者、加入 Wi-Fi 設定、嘗試連線 |
| `Windows/wifi-ca.crt` | Windows 11 | CA(DER),圖形介面設定時點兩下匯入 |
| `macOS與iPhone/<SSID>.mobileconfig` | iPhone、iPad、Mac | 描述檔(CA + Wi-Fi 設定),安裝時或第一次連線時輸入帳號密碼 |
| `Android/wifi-ca.pem` | Android | 手動安裝用 |
| `Linux/wifi-setup-linux.sh` | Linux(NetworkManager) | 把 CA 裝到 `~/.cert/`,建立連線、存密碼、連線 |
| `Linux/wifi-ca.pem` | Linux | 手動設定用 |
| `連線說明.md`、`<系統>/連線說明-<系統>.md` | 所有人 | `guide/` 填好 Wi-Fi 名稱的副本。最上層是登記裝置和選系統，各系統資料夾裡是那個系統的步驟(順序：一鍵設定、圖形介面設定、用指令設定) |
| `管理員用/SHA256SUMS` | 管理員 | 列出全部檔案(相對於成品最上層)。發佈時用來核對。自己複製的話在最上層執行 `sha256sum -c 管理員用/SHA256SUMS` 確認 |

每個檔案的設定都一樣:EAP-TTLS、內部用 PAP、匿名身分 `anonymous`、只信任這張 CA、伺服器名稱完全符合 `radius.wifi.lan`。檔案裡沒有帳號密碼。

**Linux**(在 `Linux` 資料夾裡執行)

```sh
bash wifi-setup-linux.sh
bash wifi-setup-linux.sh --lang zh
bash wifi-setup-linux.sh --ifname wlan0
bash wifi-setup-linux.sh --ask-every-time
bash wifi-setup-linux.sh --no-connect
bash wifi-setup-linux.sh --remove
```

- 用自己的帳號執行，不要用 root 或 sudo(用 root 會停止)。
- 預設顯示英文，指定 `--lang zh` 可切換成繁體中文。
- 腳本只列出由 NetworkManager 管理的無線網卡。有多張時會顯示網卡名稱、永久 MAC 和狀態。請輸入已登記網卡的編號，或用 `--ifname` 直接指定。只有一張時會自動選用。連線會綁定選好的網卡。
- 非互動執行時，腳本從 stdin 逐行讀取網卡編號（有多張可用網卡且未指定 `--ifname` 時）、帳號（未指定 `--user` 時）、密碼（未指定 `--ask-every-time` 時）。
- 若 `ethtool -P` 和 `ip link` 的 `permaddr` 都無法提供永久 MAC，只有在核心確認目前位址是永久位址時才會顯示該位址，否則顯示 `unknown`。
- 腳本把 `802-11-wireless.cloned-mac-address` 設成 `permanent`，讓網卡用永久 MAC 連線。
- 第一次連線成功後才開啟自動連線，避免 NetworkManager 在密碼存好前就嘗試連線。
- 連線失敗時，腳本會中止連線、保留設定並維持自動連線關閉。接著依序提示檢查網卡 MAC 是否已登記或用了隨機 MAC、LDAP 帳號密碼是否正確、帳號是否在 Wi-Fi 群組、是否在訊號範圍內。修正後請重跑腳本。
- 加密方式是 `wpa-eap`(WPA2 和 WPA3 Enterprise 都能用),PMF 設成 `optional`。
  - 2.4G 和 5G 用 WPA2 或 WPA3。
  - 6G 只有 WPA3,一定要 PMF,網卡支援才連得上。
- 伺服器名稱用 `802-1x.domain-match`(完全符合，伺服器憑證的 SAN 就是 `radius.wifi.lan`)。
  - NetworkManager 1.24 以前沒有這個欄位，腳本看 `nmcli --version`,舊版改用 `domain-suffix-match`。舊版也會接受 `radius.wifi.lan` 底下的子網域(例如 `x.radius.wifi.lan`),但這張 CA 只簽 `radius.wifi.lan`,實際上沒有差別。
- CA 放在 `~/.cert/lab-wifi-ca.pem`,和說明裡圖形介面設定放家目錄的位置(`~/.cert/`)一樣。
  - Fedora、RHEL 這類開著 SELinux 的系統,NetworkManager 只讀得到 `~/.cert` 裡的憑證。有 `restorecon` 時，腳本會重新標記這個資料夾。
  - 檔名和手動設定的 `wifi-ca.pem` 不同,`--remove` 只刪自己放的那個。
  - 家目錄在 NAS 或其他網路磁碟(NFS、SMB)時,NetworkManager 可能讀不到，腳本會停下來。請照說明的「用指令設定」,把 CA 放 `/etc/ssl/`。
- 密碼從鍵盤讀，不會出現在指令參數裡，存在登入金鑰圈。連線設成只有自己能用。
  - 密碼經 stdin 交給 `nmcli connection edit`。它會把輸入過的指令記在 `~/.cache/nmcli-history`,所以腳本讓它記到暫存資料夾，用完就刪掉。
  - 存完會從金鑰圈讀回來比對，不一樣就刪掉剛建的連線並停止。
  - 讀回用 `nmcli -s -t -f 802-1x.password`。`nmcli -g` 會在 `:` 和 `\` 前面加 `\`,含這些字元的密碼會比對不到。
  - 存密碼途中被中斷(Ctrl+C),剛建的連線和暫存資料夾都會刪掉。
  - 重跑時先刪舊連線再建新的。新的存不進密碼時，舊的也已經刪了，要重跑或改用 `--ask-every-time`。
  - nmcli 會去掉密碼前後的空白，所以前後有空白的密碼會被擋下，改用 `--ask-every-time`。
- 沒有桌面環境(沒有金鑰圈)的電腦，用 `--ask-every-time`。
- 建立的連線 UUID 記在 `~/.local/share/lab-wifi/<連線名稱>.uuid`。
  - 重跑或 `--remove` 時，只動這個腳本建立的連線。`--remove` 照紀錄的 UUID 刪，連線在桌面改過名稱也刪得到。
  - 已經有同名、但不是這個腳本建立的連線時(例如以前從右上角 Wi-Fi 清單點過),腳本會停下來，並提示用 `nmcli connection delete` 刪掉再重跑。
  - NetworkManager 沒有回應時，腳本什麼都不改就停止。
  - 建立之後的存密碼、讀回、連線都用 UUID 指定這條連線，不會動到同名的其他連線。
  - 自己建立的連線都移除後，才刪掉 CA。

**Windows**

- 點兩下 `Windows` 資料夾裡的 `wifi-windows.cmd`，輸入 `1` 查網卡位址。登記完成後再開一次，輸入 `2` 設定 Wi-Fi。請保留 `scripts` 子資料夾。只有執行這次選單時使用 `ExecutionPolicy Bypass`，不會改系統設定。
- 匯入 CA 時 Windows 會跳出安全性警告。先確認畫面上的指紋和腳本顯示的一樣，再按「是」。按「否」時腳本會停止，不加入 Wi-Fi 設定。
  - CA 匯入到目前使用者的「受信任的根憑證授權單位」。這表示這張 CA 簽的任何憑證，這個使用者的其他程式也會信任。
  - 這張 CA 只用來簽 RADIUS 伺服器憑證(`make-certs.sh`,pathlen 0),`ca.key` 要好好保管。
- 只支援 Windows 11,其他版本會停止。
- 使用 `WPA2`，只能連 2.4G 和 5G。
  - 原本已有同名的 Wi-Fi 設定時，先匯出備份。全部加入失敗就把原本的設定放回去。
- 設定寫入成功就回傳 0。若連線要求失敗，腳本會提示在訊號範圍內從右下角 Wi-Fi 清單手動連線。
- 移除時在 `Windows` 資料夾開啟 PowerShell，執行 `powershell -NoProfile -ExecutionPolicy Bypass -File .\scripts\wifi-setup-windows.ps1 -Remove`。
  - 會刪掉所有同名的 Wi-Fi 設定，包括不是這個腳本加的。
  - 也會從目前使用者刪掉這張 CA,包括照說明手動匯入的。
- 有兩張以上無線網卡時，連線可能失敗，請從 Wi-Fi 清單自己點選連線。

**iPhone、iPad、Mac**

- 用 AirDrop、郵件或網頁打開 `macOS與iPhone` 資料夾裡的 `.mobileconfig` → 設定 → 已下載描述檔 → 安裝。安裝時或第一次連線時，依提示輸入 LDAP 帳號密碼。
- 描述檔沒有簽章，安裝時顯示「未驗證」是正常的。
- 加密方式設 `WPA2`。照 Apple 的說明,iOS 16、macOS 13 以上這個值可以連 WPA2 或 WPA3 的網路。比 macOS 13 舊的 Mac 不保證能用。

**Android**:沒辦法用腳本或描述檔設定，照說明手動填。

測試只用測試用的 CA 和假的 SSID:

- `test/run.sh radius/client/test/*.bats`:測產生器、說明副本、設定檔、發佈(用假的 `ssh`)、Linux 腳本(用假的 `nmcli`)、描述檔內容。
- `radius/client/test/run-windows.sh`:在 PowerShell 容器裡用 Pester 檢查 Windows 設定檔的 XML、CA 指紋、只在 Windows 11 執行。rootless docker 也能跑。
- CI 的 `radius-windows` 要求略過數為 0。兩個 `netsh` 實機測試只在 GitHub Actions 跑，所以在自己的 Windows 電腦上會略過這 2 項，確認失敗數為 0 即可。
- Windows 一鍵設定檔和 Apple 描述檔還沒在真的裝置上測過(Windows 11 實測成功的是手動設定)。Linux 一鍵設定檔 2026-12-29 實際連線成功。

## 檔案說明

| 檔案 | 用途 |
|---|---|
| `guide/` | 給使用者的連線步驟(最上層一份、各系統一份) |
| `compose.yaml` | Container Station 用的容器設定。不含密碼 |
| `images.lock` | 固定的映像檔版本(名稱、registry digest、Image ID),給 `tools/stage-image.sh`、`tools/check-images.sh` 用，不用上傳 |
| `secrets/`(只在 NAS) | 兩組密碼，不放進 repo |
| `test/` | 自動測試 |
| `make-certs.sh` | 產生 / 換發憑證(openssl 在 docker 裡跑) |
| `test-login.sh` | 用帳號測試 Wi-Fi 驗證(`eapol_test` 在 docker 裡跑，模擬路由器和手機) |
| `share-link.sh` | 建立、列出與撤銷新人資料資料夾的下載連結 |
| `share_link.py` | 與歡迎信服務共用的 NAS 登入與分享連結操作。請和 `share-link.sh` 放在同一目錄，腳本會透過 SSH 傳送程式內容，NAS 不必另裝此檔 |
| `share-link.conf.example` | 新人分享連結的站點設定範例 |
| `conf/start.sh` | 容器啟動時讀取 `wifi-mode.conf`，檢查白名單 `wifi-macs.csv` 並轉成 FreeRADIUS 的格式(有不合法的行就停下，說明第幾行),把設定放進 FreeRADIUS,打開登入紀錄，再啟動。官方映像檔本身不修改，換版本或重建容器都會重新套用 |
| `conf/mods/ldap` | 連 LDAP:用查詢帳號找使用者和群組，再用使用者自己的密碼登入(bind)驗證，不讀取任何密碼雜湊。NAS 的 LDAP 群組是 posixGroup,成員記在 `memberUid`。用實驗室 CA 驗證 NAS 的 LDAP 憑證(`require_cert = 'demand'`) |
| `conf/mods/eap` | 只開 EAP-TTLS(裡面用 PAP 傳密碼)。PEAP-MSCHAPv2 需要 NT 密碼雜湊,NAS 的 LDAP 不提供，所以不開 |
| `conf/policy/wifi` | 檢查:MAC 在白名單、有密碼、帳號存在、在 `WIFI_GROUP` 設定的群組;組出送到 Syslog 的登入紀錄 |
| `conf/mods/wifi_syslog` | 每次登入結果呼叫 `wifi-log.sh`,不等結果，送不出去也不影響登入 |
| `conf/wifi-log.sh` | 用 `logger` 把登入紀錄用 TCP 送到 Syslog 伺服器，計算連續失敗次數，超過就多送一筆 Err |
| `conf/sites/default`、`inner-tunnel` | 接路由器的請求、TTLS 通道內的驗證 |
| `conf/mods/wifi_macs` | MAC 白名單：外層用 MAC 查名單 |
| `wifi-allow.sh` | 管理 MAC 白名單(主檔在 NAS):新增、移除、切換模式，寫回 NAS 並重新啟動容器，再同步到 Notion |
| `conf/clients.conf` | 只接受路由器(`CLIENT_IP`),其他來源一律不回應 |
| `client/build-kit.sh` | 產生用戶端一鍵設定檔(把 SSID 和 CA 填進範本) |
| `client/templates/` | Linux、Windows 腳本範本 |
| `client/make-mobileconfig.py` | 產生 Apple 描述檔 |
| `client/fill-guide.py` | 產生填好 Wi-Fi 名稱的連線說明副本 |
| `client/pdf/` | 把 Wi-Fi 連線說明轉成 PDF 的 Docker 映像檔定義、腳本和樣式 |
| `client/kit-conf.sh`、`client/kit.conf.example` | 讀設定檔、設定檔範例 |
| `client/publish-kit.sh` | 把成品發佈到 NAS 和隨身碟(直接換新、核對 SHA-256) |
| `client/test/` | 用戶端設定檔的測試(測試用 CA、假的 SSID) |

更換官方映像檔版本時，查出 `Digest`，同步更新 `compose.yaml` 的 `image` 和 `make-certs.sh` 的 `IMAGE`，包含 `@sha256:…`。

```sh
docker buildx imagetools inspect freeradius/freeradius-server:<版本>
```

改完後執行測試。

```sh
bash radius/test/run.sh
```
