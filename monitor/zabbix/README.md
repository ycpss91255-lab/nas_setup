# monitor/zabbix:依 LDAP 群組限制可見主機的監控(Zabbix 8.0 LTS)

每個人用自己的 LDAP 帳號登入，只看得到自己有權登入的機器。網頁和 API 都依 host group 過濾，拿其他機器的 ID 硬查也查不到(評估與實測見 issue #30)。

> **狀態**:部署在 NAS 的 Container Station(應用程式 `zabbix`)。各機器的 node-exporter 安裝見 [`../README.md`](../README.md)。

## 目錄

- [架構](#架構)
- [誰能看](#誰能看)
- [部署](#部署)
- [登入](#登入)
- [加減機器、改權限](#加減機器改權限)
- [權限多久更新(provision)](#權限多久更新provision)
- [內建 Admin 帳號](#內建-admin-帳號)
- [畫面](#畫面)
- [GPU 範本](#gpu-範本)
- [告警與服務檢查(zabbix-alert)](#告警與服務檢查zabbix-alert)
- [資料放哪裡、保留多久](#資料放哪裡保留多久)
- [限制](#限制)
- [移除](#移除)
- [檔案說明](#檔案說明)

## 架構

```
[NAS] Container Station 應用程式 zabbix
      zabbix-web(網頁、API,:8081)── zabbix-server ── 每分鐘 HTTP 抓 ──> 每台機器的 node-exporter(:9100/metrics)
                     │                     │
                     └──── zabbix-db(PostgreSQL)
      zabbix-setup(一次性):依私有檔建立主機、群組、角色、LDAP 設定、總覽儀表板
      zabbix-provision(常駐):每小時依 LDAP 群組重新整理每個 LDAP 使用者的權限
      zabbix-alert(一次性):依私有檔建立 DNS / NAS / 憑證檢查、自我監控、告警(送到 NAS Syslog)
      zabbix-agent(常駐):只給 server 查 DNS 和 TLS 憑證，不對外開埠
```

- 資料來源是官方範本「Linux by Prom」,用 HTTP agent 抓每台既有的 node-exporter。節點不用裝 Zabbix agent。
- 有 GPU 的機器另外用自訂範本抓 GPU exporter(見[GPU 範本](#gpu-範本))。
- 機器清單是 NAS 上的私有檔 `Container/monitor/zabbix/nodes.yml`(見[部署](#部署)第 4 步)。
- 網頁 8081 只聽 NAS 本機，其他電腦連不到，避免密碼沒加密就送出。使用者走另一組容器提供的 HTTPS 網址，要先裝好才能開網頁，見 [`../zabbix-https/README.md`](../zabbix-https/README.md)。zabbix-server 的 10051 不對外開(沒有 agent 要連進來)。

## 誰能看

權限全部由 LDAP 群組決定，看得到哪些機器跟能登入哪些機器一致。對應寫在 NAS 上的私有檔 `access`,一行一種存取:

```
<名稱> <LDAP 群組,可多個用逗號分隔> <主機正規式 | - | super> [dashboard]
```

範例見 [`access.example`](access.example)。

| `access` 的一行 | Zabbix 裡會建立 | LDAP 群組成員登入後 |
|---|---|---|
| `<名稱> <群組> super` | user group `LDAP <名稱>` | 角色 Super admin,看得到全部 |
| `<名稱> <群組> <正規式>` | host group `Nodes/<名稱>`(正規式完整比對主機名稱)、user group `LDAP <名稱>`(對該 host group 唯讀) | 角色 `Read-only user`,只看得到該 host group 的機器 |
| `<名稱> <群組> -` | 同上，但 host group 裡只有 `nodes.yml` 標了 `access: <名稱>` 的機器 | 同上 |
| 行尾加 `dashboard` | 另外建立該群組專屬的儀表板 `Nodes: <名稱>`(見[畫面](#畫面)) | 多一個只有自己群組看得到的儀表板 |

- 至少要有一行 `super`。
- 同時在多個群組的人，會同時加入多個 user group,看得到的是聯集;在 `super` 群組的人一律是 Super admin。
- 一台機器可以符合多行，同時屬於多個 host group。
- 機器名稱沒有共同規則、要個別指定給某一行時(例如某個團隊自己的伺服器),那一行的主機欄寫 `-`,在 `nodes.yml` 那台機器的 `labels` 加 `access: <名稱>`。之後加同一團隊的機器只要在 `nodes.yml` 加一筆帶同樣標籤的機器。
  - `access` 標籤可以用 `+` 連接多個名稱，例如 `access: team+other`，`+` 前後不要空白。每個名稱都必須是 `access` 裡非 `super` 的名稱，寫錯時 `zabbix-setup` 會停下，不改任何東西。
  - 有標籤的機器也照樣比對其他行的正規式。在 repo 根目錄執行 `bash monitor/zabbix/add-node.sh check --host box-01 --groups grp-a,grp-b`，可核對實際的 `Nodes/<名稱>` 是否與可登入群組對應的所有非 `super` 規則一致。
  - 一行寫多個 LDAP 群組時，這些群組看得到的主機完全相同。登入範圍不同的群組要分行寫，否則 `add-node.sh` 查不出「不能登入卻看得到」的群組。
- `dashboard` 只能加在非 `super` 的行。
- 沒有標籤指定且不符合任何正規式的機器放進 `Nodes/unassigned`,只有 Super admin 看得到。
- 不在任何對應群組的 LDAP 帳號：第一次登入被拒;已經建立過的帳號會被移到 `Disabled` 群組，不能登入。
- `Read-only user` 角色:
  - 只能看「監測」底下的儀表板、主機、最新資料。
  - 一般使用者沒有「監測 → 問題」(Monitoring → Problems)頁面。
  - 一般使用者不能建立或編輯儀表板(角色的 `edit_dashboards` 關閉),只能看 `zabbix-setup` 建立的共用儀表板，沒辦法自己加 widget。共用儀表板不含任何會顯示問題的 widget,管理員要看問題到「監測 → 問題」。
  - 角色停用 Problems、Top triggers 兩種區塊(widget 模組)，所以單台的「Linux Dashboard」裡這兩個區塊一般使用者看不到內容；Disk performance 等其他區塊照舊。管理員的角色不受影響。
  - 仍看得到問題數的地方:「監測 → 主機」的「問題」欄，和單台「Linux Dashboard」的 Disk performance 區塊(都只有自己看得到的機器)。
  - API 關閉(所有 API 呼叫都回 `No permissions to call`)。
  - 不能建立 / 管理 API token、不能執行 script、不能「立即執行」、不能改地圖、不能確認 / 關閉 / 抑制問題或改嚴重性。
  - 共用的「Nodes overview」是公開唯讀(擁有者是 Admin、不分享編輯權給任何人),一般使用者不能改。

## 部署

1. **資料夾**:在 NAS 建立(File Station 或 SSH):
   - 共用資料夾 `monitor-data`(還沒有的話):控制台 → 權限 → 共用資料夾 → 建立(做法同 syslog 的共用資料夾)。
     - 儲存池選 HDD 鏡像的池,精簡配置,設配額上限(例如 20 GB)。
     - 選精簡配置時會跳出「不支援快照保證空間」的確認框,選「是」。
     - 權限只給管理員(建立精靈的預設就是只有管理員,不用改);不開資源回收筒;隱藏網路磁碟。
   - `monitor-data/zabbix`(資料庫)。
   - `Container/monitor/zabbix`(設定)、裡面的 `secrets/`、`secrets/provision/`、`state/`(權限 `0700`,`setup` 和 `alert` 的狀態檔放這裡)。
2. **上傳**。先準備實驗室 LDAP CA(`ldap/make-ldap-ca.sh` 產生的 `ca.pem`,不是 Wi-Fi 的 CA),見 [LDAP 憑證驗證](../../ldap/README.md#ldap-憑證驗證自建-ca)。
   - **第一次安裝**把這個資料夾的 `ldap.conf`、`zabbix_state.py`、`zabbix-setup.py`、`zabbix-provision.py` 放進 `Container/monitor/zabbix/`,再把 CA 上傳成同一個資料夾裡的 `ldap-ca.pem`(權限 0644)。
   - **既有部署更新權限同步**。若網頁尚未驗證 LDAP 憑證，先完成下方的驗證步驟。

     1. 停止 `zabbix-provision`，建立 `Container/monitor/zabbix/state/`(權限 `0700`),更新 NAS 上的 `zabbix_state.py`、`zabbix-provision.py` 和 `zabbix-setup.py`，確認 `ldap-ca.pem` 可讀。
     2. 在 Container Station 依 [compose.yaml](compose.yaml) 在 `setup` 加上 `zabbix_state.py` 和 `state/` 掛載,並更新 `provision`，唯讀掛入 CA，填入與 `setup` 相同的 `LDAP_HOST`、`LDAP_PORT`，並依第 5 步設定 DNS。
     3. 重建並執行 `setup`，確認 log 出現 `setup done`，讓網頁的更新週期改為每天。重建並啟動 `provision`，確認 log 有 `provisioned ...`，且沒有 `LDAP_HOST` 警告或 LDAP 連線錯誤。

   - **已經在跑的 Zabbix 改成驗證**請照以下順序操作。

     1. 確認內建 Admin 能用本機密碼登入。
     2. 備份 NAS 上的 `ldap.conf` 和 Container Station 裡這個應用程式的 compose。
     3. 把 CA 上傳成 `Container/monitor/zabbix/ldap-ca.pem`,確認是一般檔案、權限 0644,`zabbix-web` 的執行帳號讀得到。先改 compose 的話,Docker 會把不存在的路徑建成資料夾。
     4. 在 Container Station 更新 compose,照 [compose.yaml](compose.yaml) 讓 `web` 唯讀掛入 `ldap-ca.pem`。這時仍用舊的 `ldap.conf`,驗證方式不變。
     5. 把 NAS 上的 `ldap.conf` 換成這個資料夾的版本。
     6. 強制重建 `zabbix-web`。例如在 Container Station 的應用程式資料夾執行 `<docker 路徑> compose -p zabbix -f docker-compose.yml -f docker-compose.resource.yml up -d --no-deps --force-recreate web`,`-p` 後面填 Container Station 實際使用的專案名稱。
     7. 用 LDAP 帳號登入網頁,再確認下一次 `zabbix-provision` 的 log 有 `provisioned ...` 且沒有錯誤。

     單一檔案用 bind mount 掛入時,直接覆寫內容會立即影響執行中的容器,用新檔改名取代則可能仍讀到舊檔。所以要先掛好 CA 才換設定,換完一定要重建 `web`。

     **回復舊設定**時還原備份的 `ldap.conf` 和 compose,再照第 6 步強制重建 `zabbix-web`。回到 `TLS_REQCERT allow` 會停用憑證驗證。
3. **私有檔**(只放在 NAS,不進 repo):
   - `Container/monitor/zabbix/access`:照[誰能看](#誰能看)寫。
   - `Container/monitor/zabbix/secrets/db_password`:資料庫密碼(隨機字串)。
   - `Container/monitor/zabbix/secrets/admin_password`:內建 Admin 帳號的新密碼，至少 16 個字元(見[內建 Admin 帳號](#內建-admin-帳號))。
     - 不能含 `admin` 或 `zabbix`(不分大小寫),Zabbix 會拒絕。被拒絕時 `zabbix-setup` 的 log 顯示 `error: user.update: ...`,Admin **仍是預設密碼**,換掉這個檔的內容後重跑 `zabbix-setup`。
   - `Container/monitor/zabbix/secrets/ldap_bind_password`:LDAP 查詢帳號的密碼。
   - 權限(SSH 到 NAS 以管理員身分執行):
     ```sh
     cd /share/Container/monitor/zabbix
     chgrp -R administrators access secrets
     chmod 640 access secrets/db_password secrets/admin_password secrets/ldap_bind_password
     chmod 750 secrets
     chmod 700 secrets/provision
     ```
     zabbix-server / zabbix-web 不是用 root 跑(uid 1997),compose 用 `group_add: ["0"]` 讓它們以 administrators 群組(gid 0)讀資料庫密碼。
   - compose 只把每個服務用得到的檔案掛進去:`db`、`server`、`web` 只有 `db_password`,`setup` 有 `admin_password`、`ldap_bind_password` 和 `provision/`,`provision` 只讀 `provision/`。所以三個密碼檔要在建立應用程式**之前**就存在。換過密碼檔後,重新啟動用到它的容器。
4. **機器清單**:把 [`nodes.yml.example`](nodes.yml.example) 複製成 NAS 上的 `Container/monitor/zabbix/nodes.yml`(私有檔,不進 repo),每台一筆:
   - `targets`:`<IP>:<node-exporter 的埠>`(預設 9100)。
   - `labels` 的 `host`:Zabbix 裡的主機名稱,`access` 的正規式比對的就是這個名稱。
   - `labels` 的 `access`(要個別指定給 `access` 某一行時才加):那一行的名稱，見[誰能看](#誰能看)。
   - `labels` 的 `gpu`(有 GPU 才加):`nvidia` 或 `jetson`;exporter 不在預設埠時再加 `gpu_port`。見 [`../README.md`](../README.md) 的「GPU」。
   - 格式沿用 Prometheus 的 file_sd;`zabbix-setup.py` 只讀每筆的 `targets` 第一個值和 `labels` 的 `host`、`access`、`gpu`、`gpu_port`,`#` 之後當註解略過。沒有 `host` 的那筆會略過並在 log 顯示 `warning`;沒有 `targets` 或 `host` 重複時會停止，不改 Zabbix。
5. **建立應用程式**:Container Station → 應用程式 → 建立，名稱 `zabbix`,貼上 [`compose.yaml`](compose.yaml),設定 `setup` 的下列參數，並在 `provision` 填入相同的 `LDAP_HOST`、`LDAP_PORT`。
   - `LDAP_HOST` 填 NAS 憑證 SAN 裡的名稱或 IP,用名稱時要能在 `web` 和 `provision` 容器裡解析到 NAS。
   - `LDAP_PORT` 填 NAS 的 LDAPS 埠(預設 636)。改用其他埠仍走 `ldaps://`,不開 StartTLS。
   - `LDAP_BASE_DN`:LDAP 的 base DN。
   - `LDAP_BIND_USER`:查詢帳號(DN 是 `uid=<這個值>,ou=people,<base DN>`)。
   - 先按「驗證」,看到綠勾再按「建立」。第一次會下載映像檔。
   - **`LDAP_HOST` 或 `nodes.yml` 用實驗室名稱(不是 IP)時**:NAS 自己的 DNS 是閘道，不認得實驗室名稱，容器預設也跟著查不到。在需要查名稱的 `server`(抓每台的 exporter)、`web`(連 LDAP 登入、更新權限)和 `provision`(檢查 LDAP 連線)各加兩行，指向 NAS 上的 DNS 服務:

     ```yaml
         dns:
           - <NAS_IP>
     ```

     `setup` 只把名稱寫進 Zabbix，不用加。容器之間的名稱(`db`、`server`、`web`)不受影響。全部用 IP 就不用加。
6. **確認**:`zabbix-setup` 容器跑完會停止(正常),log 最後一行是 `setup done: <台數> hosts (<有 GPU 的台數> with gpu), ...`。`zabbix-provision` 正常同步時每小時記錄一行 `provisioned ...`。
   - 因為 `zabbix-setup` 是停止狀態，應用程式清單的狀態會顯示「其他」,不是錯誤。
7. **安裝 HTTPS 入口**:照 [`../zabbix-https/README.md`](../zabbix-https/README.md#安裝) 做，再用 LDAP 帳號登入確認。沒裝之前，其他電腦打不開網頁。

`zabbix-setup` 第一次執行時:

- 用預設密碼登入 Admin,改成 `admin_password` 的值。之後都用 `admin_password` 登入。
- 預設認證方式改成 LDAP,開啟 JIT provisioning。
- 建立服務帳號 `zbx-provision`(Super admin 類型的自訂角色 `Provisioner`,API 只允許 `user.get`、`user.provision`,網頁動作權限全部關閉;所在的 user group 不能登入網頁)和它的 API token,token 寫到 `secrets/provision/token`(只有 root 能讀)。
- 內建的「Global view」儀表板改成「Nodes overview」(見[畫面](#畫面))。

`zabbix-setup` 可以重跑，結果一樣(已存在的就更新)。

## 登入

- 網址:`https://<Zabbix 名稱>`(由 [`../zabbix-https`](../zabbix-https/README.md) 提供)
- 用 LDAP 帳號和密碼登入。第一次登入自動建立帳號，角色和 user group 依 LDAP 群組決定。
- 語言:左側選單下方的 User settings → Profile → Language(只影響自己)。

## 加減機器、改權限

- 改了 `nodes.yml` 或 `access`:Container Station → 容器 → `zabbix-setup` 的齒輪 → 啟動(跑完會自己停)。重新啟動整個應用程式也會重跑。
  - 新機器:建立 host、連結範本、放進符合的 host group(正規式或 `access` 標籤)。
  - 正規式改了：機器換 host group。
  - **從 `nodes.yml` 拿掉的機器不會自動刪除**(log 會有 `warning: host ... is not in nodes.yml`)。要刪就在網頁「資料收集 → 主機」刪除，歷史資料一起刪。
  - `access` 拿掉一行：對應的 host group / user group 不會自動刪，LDAP 對應會拿掉。要刪就在網頁刪除。
  - 拿掉一行的 `dashboard`:已建立的 `Nodes: <名稱>` 儀表板不會自動刪，要刪就在網頁刪除。
- 由 `zabbix-setup` 管理的設定(主機群組、`Read-only user` 角色、`LDAP *` user group、LDAP 設定、認證設定、`Nodes overview` 與 `Nodes: <名稱>` 儀表板)在網頁改了，下次重跑會被蓋回去。要長期改就改 repo 或私有檔。
- 改 compose(版本、埠、LDAP 參數):Container Station → 應用程式 `zabbix` → 編輯 → 更新。資料在 `monitor-data`,重建不會遺失。

## 權限多久更新(provision)

Zabbix 的 LDAP 使用者在這些時候依 LDAP 群組更新角色與 user group(官方文件 LDAP 頁的 User provisioning):

- 登入時。
- `zabbix-provision` 預設每小時（`PROVISION_INTERVAL=3600`）逐一呼叫 `user.provision`，即使使用者沒有登入也會更新權限。
- 超過 1 天沒有成功同步的人，下次使用網頁或 API 時由 Zabbix 自行更新（`jit_provision_interval=1d`），作為同步服務停掉時的備援。

設定 `LDAP_HOST` 後，`zabbix-provision` 在每位使用者同步前都會連線到 LDAPS，驗證 CA 與主機名（逾時 10 秒）。`LDAP_CA_FILE` 預設為 `/run/zabbix/ldap-ca.pem`。連線或 TLS 交握失敗時，會記錄 `LDAP not reachable, provisioning skipped: <原因>`，跳過本輪剩下的使用者，已完成的同步不回復。預設每分鐘從頭重試（`PROVISION_RETRY=60`），成功後恢復每小時同步。這項檢查從 `provision` 容器連線，不代表 `web` 也連得到，所以 `setup` 和 `provision` 的 `LDAP_HOST`、`LDAP_PORT` 要相同，`web` 和 `provision` 的 CA、DNS 要一致，換 CA 時一起重建。

**若 `LDAP_HOST` 未設定或留空**，服務啟動時只警告一次，之後仍照常同步以維持撤權功能，LDAP 斷線時也不會跳過。

- 已經在 `Disabled` 群組的人也會被重新整理，重新加入群組後會自動恢復。
- LDAP 帳號被刪除的人，下一次 provision 會被移到 `Disabled`(實測)。Zabbix 裡的帳號不會自動刪，要刪就在網頁「使用者 → 使用者」刪除。
- 呼叫失敗的使用者會印出 `provision failed: <帳號>: <原因>`。
- token 失效時(例如被刪):重跑 `zabbix-setup` 會發一張新的。
- 不想等就在網頁「使用者 → 使用者」勾選 → 「Provision now」。

## 內建 Admin 帳號

- 第一次執行 `zabbix-setup` 時改成 `secrets/admin_password` 的值，預設密碼 `zabbix` 不能再登入。
- Admin 在 `Internal` 群組，用本機密碼登入，不受 LDAP 影響。保留它是為了 LDAP 連不上時還有人能進去，平常用 LDAP 帳號。
- 要換密碼：在網頁改，同時改 `admin_password`(`zabbix-setup` 用它登入)。

## 畫面

- **Nodes overview**(首頁的 Global view):
  - 「Nodes」:Top hosts widget,一台一列,依主機名稱 A→Z 排序：主機、CPU %、Memory %、Swap %、Root FS %、GPU %、Load 1m、Uptime。百分比用長條,70 / 90 變黃 / 紅。沒有 GPU 的主機 GPU % 是空的;沒有 swap 的主機 Swap % 是 0。
  - Top hosts widget 的 host group 選的是 `access` 裡每一個 `Nodes/<名稱>`,**不能選 `Nodes/unassigned` 或 All 之類一般使用者沒有權限的群組**,否則一般使用者看到的是空表(試做時實測)。
  - 所以 `Nodes/unassigned` 的機器不會出現在這裡(Super admin 也一樣)。機器不在表上時，代表 `access` 的正規式沒涵蓋它的主機名稱:`zabbix-setup` 跑完會印出 `warning: N host(s) in Nodes/unassigned ...` 並列出主機名稱，補上正規式後重跑。
  - 內建儀表板(`Nodes overview`、`Nodes: <名稱>`)不含 Problems widget,管理員要看問題用「監測 → 問題」。
  - 一般使用者只會看到自己 host group 的機器。
- **Nodes: <名稱>**(`access` 那行加了 `dashboard` 才有):
  - 只放該行的 host group `Nodes/<名稱>`:Top hosts 一台一列：主機、CPU %、Memory %、Root FS %、GPU %、GPU temp、GPU power、GPU memory、Load 1m、Uptime。
  - 私人儀表板(擁有者 Admin),只分享唯讀給 user group `LDAP <名稱>`。其他一般使用者看不到;Super admin 看得到全部儀表板。
  - 由 `zabbix-setup` 依名稱維護，網頁上改了下次重跑會蓋回去。
- **單台**:點主機名稱 → 「儀表板」→「Linux Dashboard」(範本內建:CPU、記憶體、磁碟、網路圖)。
- 「監測 → 主機」也是一台一列。
- HTTP agent 的主機沒有 interface,「可用性」欄是空的;抓不到 node-exporter 時,管理員看「監測 → 問題」。

## Node extras 範本

`Linux by Prom` 只有 swap 的剩餘量(`Free swap space in %` 在沒有 swap 的主機是 0,看起來像用滿)。`zabbix-setup` 建立 `Node extras by Prom` 並套到每台主機，裡面的 calculated item `Swap utilization`(`system.swap.pused`)= 已用 / 總量 × 100,總量是 0 時為 0。

## GPU 範本

官方範本只有 `Nvidia by Zabbix agent 2`(要在節點裝 Zabbix agent 2),不合這裡只用 HTTP agent 的做法,所以 `zabbix-setup` 在 `Templates` 群組建兩個自訂範本,每次執行都依 `zabbix-setup.py` 的內容更新(網頁上改了會被蓋回去):

| 範本 | 給 | 抓 |
|---|---|---|
| `GPU NVIDIA by Prom` | `gpu: nvidia` | `http://{$NODE_EXPORTER_HOST}:{$GPU_EXPORTER_PORT}/metrics`,預設埠 9835 |
| `GPU Jetson by Prom` | `gpu: jetson` | 同上,預設埠 9101 |

- 主 item `GPU exporter: Get metrics`(HTTP agent,每分鐘,不存歷史),其他是 dependent item,用「Prometheus pattern」前處理取值:

  | item | NVIDIA | Jetson |
  |---|---|---|
  | `GPU utilization`(%) | `nvidia_smi_utilization_gpu_ratio` 平均 ×100 | `jetson_gpu_usage_percent` |
  | `GPU memory used` / `GPU memory total`(B) | `nvidia_smi_memory_used_bytes` / `_total_bytes` 加總 | `jetson_gpu_memory_used_bytes` / `_total_bytes`(共用記憶體,等於整台 RAM) |
  | `GPU temperature`(°C) | `nvidia_smi_temperature_gpu` 最大值 | `jetson_temperature_celsius` 的 `gpu`、`tj` 最大值 |
  | `GPU power`(W) | `nvidia_smi_power_draw_watts` 加總 | `jetson_power_total_watts`(整板) |

  多張卡的機器:使用率取平均、記憶體與功耗加總、溫度取最高。要看單張卡就直接看 exporter 的 `/metrics`。
- trigger `GPU exporter: no data for 5m`(Warning):5 分鐘沒有 GPU 使用率(exporter 停了或連不到)。
- 主機依 `nodes.yml` 的 `gpu` 標籤連結範本;標籤改種類或拿掉時,舊的 GPU 範本會解除連結並清掉它的 item(歷史資料一起刪)。`gpu_port` 不是預設值時會設在主機的 `{$GPU_EXPORTER_PORT}` macro。
- 兩個範本的 item 名稱相同,總覽的 `GPU %` 一欄用的就是 `GPU utilization`。

## 告警與服務檢查(zabbix-alert)

`zabbix-alert.py` 用 API 建立服務檢查和告警設定，可以重跑(已存在的就更新)。每一項都能單獨執行：

| 子命令 | 建立 / 調整 |
|---|---|
| `dns` | 主機 `Lab DNS`(host group `Services`,agent 介面指向 compose 裡的 `agent` 容器):UDP、TCP 各一個 `net.dns`、一個 `net.dns.record`、internal item `zabbix[host,agent,available]`(固定每 10 秒);agent item 的 timeout 6 秒(`net.dns` 最多 2 次 x 2 秒);trigger「no answer」(UDP、TCP 合併，任一協定最近 3 次都沒回答，或 agent 連續可用滿 `LAB_DNS_NODATA` 仍沒資料)、「wrong answer」、「checker agent unavailable」(`last()=0`,都是 High;no answer 依賴 checker agent unavailable,`zabbix-agent` 停掉時只送那一則) |
| `nas` | 主機 `NAS`(host group `Services`):`icmpping` 與 `NAS_TCP_PORTS` 每個埠的 `net.tcp.service`;trigger「no ICMP reply」(High)、「TCP <埠> not answering」(Average,依賴 ICMP 那個，NAS 整台不通時只算一則) |
| `cert` | 主機 `Lab certificates`(host group `Services`,和 DNS 共用 agent)。每個埠用 `web.certificate.get` 取得伺服器憑證，兩個 dependent item 分別取到期時間與驗證結果。到期前 60 天和 14 天、驗證結果不是 `valid`、連續 3 個檢查間隔取不到到期時間都會告警。另在 LDAP CA 到期前 180 天提醒。嚴重性 High，若 `ALERT_MIN_SEVERITY=disaster` 則用 Disaster |
| `self` | 主機 `Zabbix server`:確認連結「Zabbix server health」;解除並清掉「Linux by Zabbix agent」(server 容器裡沒有 agent,留著會一直有 agent 不可用的 Average 問題) |
| `syslog` | media type `Lab syslog`(Script,`alertscripts/zabbix-syslog.sh`)、Admin 的 media、action `Lab syslog: DNS, agent, uplink, certificates`(只納入有 `managed-by=zabbix-alert` tag 的主機 `Lab DNS`、`Lab certificates`，或事件標籤 `lab-mail` 等於 `host-down` 或 `disk-full`、嚴重性 >= `ALERT_MIN_SEVERITY`、未被抑制;恢復時也送)。新舊名稱的 action 並存時會停用既有的舊 action。也會停用舊版的 `Lab mail` media type 與 action |
| `all` | 上面五項。設定檔缺某一項的值就略過那一項(log 寫 `skipped ...`);單獨跑某一項時缺值會報錯 |

- 伺服器憑證的 trigger 名稱以 `Lab certificates: nas.example.test:636` 這樣的主機名稱和埠號開頭。正常跨過兩個門檻時，每個門檻各寄一次。`CERT_WARN_DAYS` 的 trigger 依賴 `CERT_CRIT_DAYS` 的 trigger，後者和驗證失敗的 trigger 都依賴同一埠的沒資料告警。沒資料用 `nodata()` 檢查 `cert.not_after[636]`，連不上或 JSONPath 取不到值都能發現。
- `web.certificate.get` 只回傳伺服器憑證。`zabbix-alert` 跑 `cert` 時另外讀取公開 CA，把到期時間(Unix 秒數)寫入主機 macro `{$CA_NOT_AFTER}`，和 `{$CA_WARN_DAYS}` 一起用於 CA 告警。第一個埠至少要取得一次到期時間，CA trigger 才能判斷。換 CA 後要重跑 `cert` 才會更新。
- 官方範本「Website certificate by Zabbix agent 2」的到期提醒是 Warning，低於這裡預設的 Average。主機不能改繼承來的 trigger 嚴重性，範本也沒有沒資料告警，所以另外建立 item 和 trigger。
- 單獨跑 `syslog` 時，同名主機沒有管理 tag 會印出警告並排除。只有舊名稱的 action 時會直接改名，移除時還原原名。
- DNS 由 compose 裡的 `zabbix-agent`(Zabbix agent 2)去查，不用節點上的 agent，也不是 server 的 simple check:
  - Zabbix server 的 simple check 沒有 `net.dns`(8.0 實測回 `Unsupported item key.`),一定要經過 agent。
  - 節點沒有裝 Zabbix agent(只有 node-exporter);放在節點上還會跟著那台節點停機而誤報。
  - `zabbix-agent` 和 server、DNS 都在 NAS 上，只在 compose 的內部網路讓 server 被動查詢，不對外開埠、不收主動檢查(`ZBX_ACTIVE_ALLOW=false`)。
- 「wrong answer」比對 `net.dns.record` 的回答裡有沒有 `LAB_DNS_EXPECT`(整個位址比對,`.2` 不會誤配 `.21`)。
- `zabbix-agent` 停掉時，從最後一個 DNS 值算起，最慢是：下一次查詢(1 個 `LAB_DNS_INTERVAL`)失敗、約 52 秒後判定 agent 不可用、下一次查 `zabbix[host,agent,available]`(10 秒內),合計約間隔 + 70 秒觸發 checker agent unavailable。no answer 的 nodata 要在這之後才到期，相依才擋得住，所以 `LAB_DNS_NODATA` 至少要是間隔 + 120 秒(多留 50 秒),否則報錯。測試用預設值(間隔 1m、nodata 3m)在 agent 剛查完時停掉它：只收到 checker agent unavailable,agent 回來後也沒有 no answer 的信。agent 回來後要連續可用滿 `LAB_DNS_NODATA`,沒資料才算 no answer,避免把離線期間的空檔誤報成 DNS 沒回答。no answer 發生中時，UDP、TCP 都有新資料才算恢復。
- Zabbix 不掛 docker socket(等同 root)。容器有沒有活著，看它提供的服務(DNS、網頁埠)有沒有回應。
- `Services` host group 只有 Super admin 看得到。
- `Lab DNS`、`NAS`、`Lab certificates` 建立時加 tag `managed-by=zabbix-alert`。已經有同名主機但沒有這個 tag 時，`zabbix-alert` 停止並報錯，不會接管別人建的主機;確定要交給它管，就在那台主機加上這個 tag。
- `zabbix-alert` 開始前先檢查這次要管的主機(`dns` → `Lab DNS`、`nas` → `NAS`、`cert` → `Lab certificates`),有一台沒有 tag 就什麼都不做。
- 有 tag 的主機由 `zabbix-alert` 全權管理：主機上不是從範本繼承的 item / trigger 都會同步成 `zabbix-alert` 的設定，**套用前手動建立且不在設定中的 item / trigger 會被停用**。手動連結的範本和它們的 item / trigger、其他介面，以及不是 `zabbix-alert` 設定的 macro(含 secret macro)都保留。要加自己的檢查，放在範本裡再連結。

### 告警怎麼送(NAS Syslog)

- 不用 Gmail / SMTP,也不需要任何帳密。告警送到 NAS 內建的 Syslog 伺服器，由 NAS 既有的 Syslog 通知(Err 等級以上)寄信。
- `zabbix-server` 執行 `zabbix-syslog.sh`,用 TCP 送一行 RFC 3164(和 log-forwarder、wifi-radius 一樣):facility `daemon`、severity `err`(PROBLEM 與 RECOVERY 都是),主機名稱 `zabbix`,tag `zabbix-alert`,例如 `Lab DNS down: no answer since 08:00.`，恢復時為 `Lab DNS up: answering again since 08:03 (problem since 2024-01-01 08:00).`(恢復時間與發生時間)。
  - 不用 RFC 5424:NAS 的 Syslog 伺服器收到 5424 時會把訊息存成 `zabbix-alert- …`(多一個 `-`),收到 3164 時存成 `zabbix-alert: …`,和其他節點一致(實測)。
  - RFC 3164 的時間沒有時區,NAS 當成自己的當地時間。server 容器是 UTC,所以時間用 `SYSLOG_TZ` 換算成 NAS 的當地時間(固定差距，不處理夏令時間)。
- 一次性執行的 `zabbix-alert`(`docker compose run`)本身的輸出也會被 log-forwarder 送進 Syslog,tag 是容器名稱 `zabbix-alert-run-<亂碼>`,等級 info,不會寄信。
- 範圍：有 `managed-by=zabbix-alert` tag 的主機 `Lab DNS`(DNS 檢查、checker agent unavailable)、`Lab certificates`,以及機器下線和磁碟快滿,嚴重性 >= `ALERT_MIN_SEVERITY`、未被抑制。NAS 的 ICMP / TCP 檢查、節點的其他問題不送。
- 對外線路中斷不再經過 Zabbix 寄信，改由 lab-uplink 處理(lab_resource#74)。
- 避免洗信:
  - 每個問題發生時送一則(一個 escalation step),未恢復前不重送;恢復時送一則，帶發生時間。恢復後馬上再發生是新的問題，照樣送。
  - 已送出的 event id 記在 server 容器的 `/tmp`,RECOVERY 送出才刪除;沒送出 PROBLEM 的 event 也不送 RECOVERY。容器重建後紀錄會消失。
  - DNS 的 UDP、TCP 沒回答合併成一個 no answer trigger。
  - `zabbix-syslog.sh` 也接受舊版 media type 的六個參數(多一個 rate limit,會忽略)。換腳本後、重跑 `syslog` 更新 media type 前，告警不會失敗。
  - trigger 相依:NAS 的 TCP 埠依賴 ICMP、DNS 的 no answer 依賴 checker agent unavailable、主機下線依賴 DNS 近期查詢失敗。
  - symptom、維護期間被抑制的問題不送(`pause_symptoms`、`pause_suppressed`)。
- `SYSLOG_HOST` 要填 NAS 的區網 IP:NAS 的 Syslog 伺服器會丟掉來源是 127.0.0.1 的紀錄，填本機位址時 `zabbix-alert` 會停下。
- 送不出去時 Zabbix 重試 3 次(間隔 10 秒),結果在網頁「報表 → 動作紀錄」。

### 機器下線告警(可替換監控工具)

沿用 `zabbix-setup` 從 `nodes.yml` 匯入的主機清單。每 1 分鐘檢查一次 node-exporter 的 TCP 埠(預設 9100)，連續 3 次沒有回應就判定下線，再次連得上就判定恢復。兩種事件都由 NAS 寄信。

| 事件 | Syslog 訊息內容 |
|---|---|
| 下線 | `Host down: node-01 has not responded since about 08:00 (3 checks, 3 min).` |
| 恢復 | `Host up: node-01 responding again since 09:30 (problem since 2024-01-01 08:00).` |

下線時間是觸發時間往前推兩次檢查(2 分鐘)的估算值，檢查若曾延遲會有誤差。

所有告警使用 `since`，恢復使用 `recovered`，依 `SYSLOG_TZ` 換算為 `HH:MM`。收到非數字時間戳時改用目前時間。恢復時另外用 `since` 寫發生時間 `(problem since YYYY-MM-DD HH:MM)`(主機下線同樣往前推 2 分鐘);`since` 不是數字時不寫。

`Node extras by Prom` 範本的 `Host down: no response for 3 checks` trigger(High)使用 `Node exporter TCP` item，並帶有事件標籤 `lab-mail=host-down`。action 依這個標籤篩選事件，請先執行 `zabbix-setup` 加上標籤再執行 `zabbix-alert`。`Lab syslog` 呼叫 `alertscripts/zabbix-syslog.sh` 將名稱完全符合 `Host down: no response for 3 checks` 的事件轉成上述格式。換監控工具時，替換這些檢查和轉送邏輯，送相同格式的 `daemon.err` syslog 到 NAS 即可，寄信設定不用改。

限制是只看 TCP 埠是否回應，node-exporter 停掉也算下線。

`nodes.yml` 填主機名稱時，檢查要先查 DNS。為了避免 DNS 停掉時每台都寄下線信，DNS 壞掉期間不判斷主機下線，只寄 DNS 那一封：

- `zabbix-alert` 在 `Lab DNS` 建立不寄信的 `Lab DNS: recent query failure`，`Host down` 依賴它。DNS 有一次 UDP 查詢失敗就成立，最後一次失敗後約 `LAB_DNS_INTERVAL` + 3 分鐘解除，讓每台主機先用正常的 DNS 重新檢查。DNS 正常時，偵測時間不變。
- 這段期間真的下線的主機，解除後才寄下線信，信上的時間是依寄信時間往前推，會比實際晚；已恢復的主機也可能晚幾分鐘才寄恢復信。
- 單次查詢失敗也會讓下線信最多晚約 6 分鐘。DNS 如果一直時好時壞(每 4 分鐘至少失敗一次，但沒有連續 3 次)，下線信會一直被擋住，也不會有 DNS 的信。
- `LAB_DNS_INTERVAL` 不要超過 1 分鐘，否則主機可能比 DNS 先被判定下線。
- 沒有設定 DNS 檢查，或 `zabbix-agent` 停掉時，沒有這層保護。
- 第一次安裝時，`zabbix-alert` 若印出 `no host down trigger`，等 `zabbix-setup` 完成後再執行一次 `zabbix-alert`。

### 磁碟快滿告警

主機的磁碟使用量連續 5 分鐘超過 80% 就寄一封，恢復再寄一封。只看範本收集的本機檔案系統(ext4、xfs、btrfs、zfs 等)，不含 NFS 和開機分割區(vfat)。

| 事件 | Syslog 訊息內容 |
|---|---|
| 快滿 | `Disk almost full: node-01 /home is over 80% used since 08:00.` |
| 恢復 | `Disk space recovered: node-01 /home has enough free space since 09:00 (problem since 2024-01-01 08:00).` |

- **不反覆寄**：要連續 15 分鐘都低於 75% 才算恢復，所以在 80% 附近來回不會一直寄。降到 75～80% 之間不會寄恢復信。信裡的百分比是門檻，不是當下使用率。
- **門檻**：範本 macro `{$VFS.FS.PUSED.MAX.CRIT}`，`zabbix-setup` 每次都設成 80(範本原本是 90),在網頁改範本的值會被蓋回去;個別主機要不同門檻就設主機 macro。恢復門檻固定比它低 5%。
- **做法**：`zabbix-setup` 在範本 `Linux by Prom` 的磁碟 trigger 加上事件標籤 `lab-mail=disk-full` 和恢復條件。重新匯入範本會還原成預設，要再跑一次 `zabbix-setup`。
- **生效時間**：門檻是範本 macro，已經帶有寄信標籤的主機在 `zabbix-setup` 跑完後很快就用新門檻。第一次加標籤和恢復條件(或重新匯入範本後)最慢約 1 小時才套到各主機；這段期間超過門檻的磁碟不會寄信，要等它恢復後再次超過才寄。
- **網頁警告**：範本原本的 80% 警告(`Space is low`)依賴嚴重那一個,門檻相同後不會再單獨出現。
- **套用順序**：先換 `zabbix-syslog.sh`，再跑 `zabbix-setup`，最後跑 `zabbix-alert syslog`。
- **NAS 不經過這裡**：儲存池用 QNAP 內建的容量警示（預設 80%），由 NAS 的通知規則寄信。

### 設定檔 `alert.env`(私有檔，不進 repo)

放在 NAS 的 `Container/monitor/zabbix/alert.env`,格式 `KEY=VALUE`,範例見 [`alert.env.example`](alert.env.example)。沒有密碼，權限同其他設定檔。

| KEY | 用途 | 預設 |
|---|---|---|
| `LAB_DNS_SERVER` | 要查的 DNS 位址(NAS 的 IP) | 必填(`dns`) |
| `LAB_DNS_NAME` | 要查的實驗室名稱(完整網域名稱) | 必填(`dns`) |
| `LAB_DNS_EXPECT` | 預期的 A 記錄(IPv4) | 必填(`dns`) |
| `LAB_DNS_INTERVAL` / `LAB_DNS_NODATA` | 查詢間隔 / 多久沒資料算失敗(至少要是間隔 + 2 分鐘，否則報錯) | `1m` / `3m` |
| `DNS_AGENT` / `DNS_AGENT_PORT` | 查 DNS 與憑證的 agent(compose 的服務名稱) | `agent` / `10050` |
| `NAS_ADDRESS` | NAS 的 IP | 必填(`nas`) |
| `NAS_TCP_PORTS` | 要檢查的 TCP 埠，逗號分隔 | 不檢查 |
| `NAS_INTERVAL` | 檢查間隔 | `1m` |
| `CERT_HOST` | NAS 憑證上的 DNS 名稱或 IPv4 位址，例如 `nas.example.test`，用來驗證 TLS | 必填(`cert`) |
| `CERT_ADDRESS` | 實際連線位址，留空或填 NAS 的區網 IPv4，驗證仍用 `CERT_HOST` | 用 `CERT_HOST` 連線 |
| `CERT_PORTS` | 一連線就用 TLS 的埠，逗號分隔，例如 `636,443`。不適用 LDAP StartTLS(389) | `636` |
| `CERT_SITES` | 另外要檢查的 HTTPS 網站名稱，逗號分隔，都用 443 埠和同一個 CA，`CERT_PORTS` 含 443 時不能再填 `CERT_HOST`。例如 [zabbix-https](../zabbix-https/README.md) 的網址 | 不檢查 |
| `CERT_WARN_DAYS` | 伺服器憑證第一次提醒，正整數，須大於 `CERT_CRIT_DAYS` | `60` |
| `CERT_CRIT_DAYS` | 伺服器憑證第二次提醒，正整數，單位是天 | `14` |
| `CERT_CA_FILE` | alert 容器裡的 LDAP CA 公開憑證路徑，唯讀掛入，不可含私鑰 | `/run/zabbix/ldap-ca.pem` |
| `CA_WARN_DAYS` | LDAP CA 到期前幾天提醒，正整數 | `180` |
| `CERT_INTERVAL` | 檢查間隔，至少 10 秒(3 個間隔要滿 30 秒) | `1h` |
| `SYSLOG_HOST` | NAS 的區網 IP(不能是本機位址) | 必填(`syslog`) |
| `SYSLOG_PORT` | NAS Syslog 伺服器的 TCP 埠 | `514` |
| `SYSLOG_TZ` | NAS 的時區差距，例如 `+08:00`(RFC 3164 的時間用當地時間) | `+00:00` |
| `ALERT_MIN_SEVERITY` | `information`、`warning`、`average`、`high`、`disaster` | `average` |

- NAS 的 Syslog 伺服器要開 TCP(預設 514),通知要包含 Err 等級。

### 部署

**已經在跑的 Zabbix 加上憑證告警**

1. 把實驗室 LDAP CA 的 `ca.pem` 放到 `/share/Container/monitor/zabbix/ldap-ca.pem`(權限 0644)，確認 web、provision、agent、alert 都讀得到同一張公開憑證。不要上傳私鑰。
2. 確認 `state/` 可寫，更新 `zabbix_state.py`、`zabbix-alert.py`、`alertscripts/zabbix-syslog.sh`(權限 755)，在 `alert.env` 加上 `CERT_HOST` 等設定。在 Container Station 編輯應用程式，只更新 [compose.yaml](compose.yaml) 的 `agent`、`alert` 兩段，保留現場的 `setup` 設定。若整份替換，務必在套用前填回 `setup` 的 LDAP 設定和 `provision` 的 `LDAP_HOST`、`LDAP_PORT`，並先裝好 [HTTPS 入口](../zabbix-https/README.md#安裝)(8081 只聽 NAS 本機，沒裝就打不開網頁)。
3. 在 Container Station 啟動 `zabbix-alert` 容器，預設跑 `all`(含 `cert` 和 `syslog`)。原本的 `Lab syslog: DNS, agent, uplink` 會改名、加入憑證主機。只跑 `cert` 不會更新 action。到「監測 → 最新資料」看 `Lab certificates`，確認到期時間和 NAS 上的一樣、驗證結果是 `valid`。
4. 以後換 CA 時，更新 `ldap-ca.pem` 後強制重建 web、provision、agent，再用新容器跑 `cert`，確認 `zabbix-alert` 跑完並更新 `{$CA_NOT_AFTER}`。QNAP 的 docker 不在 PATH，SSH 到 NAS 後切到 Container Station 的應用程式資料夾，把 `<docker 路徑>` 換成 Container Station 的 docker 執行檔完整路徑，專案名稱以現場為準。執行 `<docker 路徑> compose -p zabbix -f docker-compose.yml -f docker-compose.resource.yml up -d --no-deps --force-recreate web provision agent`，等網頁可登入後執行 `<docker 路徑> compose -p zabbix -f docker-compose.yml -f docker-compose.resource.yml run --rm --no-deps alert python -u /opt/zabbix/zabbix-alert.py cert`。若要從介面重跑，先重建掛入新檔案的容器，再啟動 `zabbix-alert`。

**第一次部署告警**

1. **先**上傳 `ldap-ca.pem`、`zabbix_state.py`、`zabbix-alert.py`、`zabbix-setup.py`、`alertscripts/zabbix-syslog.sh`(權限 755)到 `Container/monitor/zabbix/`,照上表寫好 `alert.env`(要在更新 compose 之前放好：檔案不存在時 docker 會在那個路徑建一個資料夾,`zabbix-alert` 會警告 `is a directory` 並當成空設定;`secrets/admin_password` 變成資料夾時直接報錯),權限:
   ```sh
   cd /share/Container/monitor/zabbix
   mkdir -p state
   chmod 700 state
   chgrp administrators alert.env && chmod 640 alert.env
   ```
2. NAS 沒有外網，映像檔先從管理電腦搬過去，再檢查(見 [`../../tools/README.md`](../../tools/README.md)):
   ```sh
   tools/stage-image.sh --nas <SSH 目標> monitor/zabbix/images.lock
   tools/check-images.sh --nas <SSH 目標> monitor/zabbix/images.lock
   ```
   `alert`、`agent` 設了 `pull_policy: never`,NAS 上沒有映像檔時直接失敗，不會去拉。
3. Container Station → 應用程式 `zabbix` → 編輯，依 [`compose.yaml`](compose.yaml) 更新告警相關段落，更新 `zabbix-setup.py` 時也要在 `setup` 服務加上 `/share/Container/monitor/zabbix/zabbix_state.py:/opt/zabbix/zabbix_state.py:ro` 和 `/share/Container/monitor/zabbix/state:/run/zabbix/state` 掛載，保留 `setup` 的 LDAP 設定(多了 `alert`、`agent` 服務,`server` 多掛 `alertscripts`)→ 更新。`zabbix-alert` 跑完會停止，log 最後一行是 `alert done: dns, nas, cert, self, syslog`。
4. 確認:
   - DNS:Zabbix 網頁「監測 → 最新資料」主機 `Lab DNS`,`DNS UDP answer` / `DNS TCP answer` 是 1,`DNS A record` 有預期位址。是 0 就是 `zabbix-agent` 容器連不到 NAS 的 53 埠:SSH 到 NAS 執行 `<docker 路徑> exec zabbix-agent zabbix_agent2 -t 'net.dns[<NAS_IP>,<名稱>,A,2,2,tcp]'` 確認。
   - 告警：網頁「告警 → 媒體類型」→ `Lab syslog` → 測試(主旨填 `PROBLEM`,訊息填 `host=node-01`、`trigger=test`、`severity=High`、`event=1`、`trigger_id=1` 各一行),NAS 的 Syslog(`/share/syslog/messages`)要多一行 `zabbix-alert: Monitoring alert: node-01 has an unclassified problem (event 1), see the monitoring web page.`。
5. 之後改了 `alert.env`:啟動 `zabbix-alert` 容器(跑完會自己停)。只重做某一項時，SSH 到 NAS，切到 Container Station 的應用程式資料夾，用 docker 完整路徑執行 `<docker 路徑> compose -p zabbix -f docker-compose.yml -f docker-compose.resource.yml run --rm alert python -u /opt/zabbix/zabbix-alert.py <dns|nas|cert|self|syslog>`(專案名稱以 Container Station 為準)。

### 測試

`monitor/test/zabbix-alert.sh`(要 docker):起一套暫時的 Zabbix(含 `agent`)、CoreDNS、TCP Syslog 接收容器,跑 `zabbix-alert.py` 後確認 item / trigger / 相依 / media / action 都建好、item 真的有值、重跑結果不變(含相依、tag、macro)、答案錯誤與 DNS 停掉時 trigger 觸發、接收端收到一行 daemon.err(欄位正確)、未恢復前不重送、恢復時收到帶發生時間的 RECOVERY、恢復後再發生照送、UDP 與 TCP 合併只送一則，跑完刪除容器與資料。另外測：沒有 tag 的同名主機拒絕接管、別的範本與 macro 保留、Admin 被鎖住時 `zabbix-setup` 重試成功、密碼檔 / 設定檔是資料夾、非 IPv4 的 `LAB_DNS_EXPECT`、`SYSLOG_HOST` 是本機位址、程式與文件沒有 SMTP 帳密、CA 與伺服器憑證各自的到期門檻、SAN 不符、換成別的 CA 簽發、TLS 伺服器停掉時的告警、`agent` 拒絕 `agent.ping`。

```bash
PROJECT=<不重複的名稱> WORK=<空資料夾> bash monitor/test/zabbix-alert.sh
```

映像檔要先在本機(`pull_policy: never`),測試開頭會補拉缺少的。

## 資料放哪裡、保留多久

| 資料 | 位置(NAS) | 保留 |
|---|---|---|
| 監控數據、帳號、設定(PostgreSQL) | `monitor-data/zabbix/postgres` | 原始值 7 天、每小時統計 365 天(`ZBX_HISTORY`、`ZBX_TRENDS`) |
| 程式、對應、密碼、token | `Container/monitor/zabbix` | 一直保留 |

- 估算(8 台、範本預設，試做量測約每小時 5.8 MB):原始值 7 天約 1 GB、每小時統計 365 天約 0.8 GB,加上 schema 約 0.1 GB,合計約 2 GB。
- `monitor-data` 的配額(例如 20 GB)是最後的上限，配額滿了資料庫會寫不進去。加機器或拉長保留前先確認配額夠用。
- 備份:NAS 快照或 Hybrid Backup Sync 把 `monitor-data/zabbix` 和 `Container/monitor/zabbix` 加進去。

## 限制

- 若程式在 Zabbix 建立物件後、寫入狀態檔前中斷，狀態檔不會記錄該物件，`remove` 會留下它，請手動確認並清理。
- Zabbix 的網頁和 API 依 host group 隔離。各節點的 node-exporter 只給內網使用，見 monitor/README.md 的[安全](../README.md#安全9100-只給內網使用)。
- 退出 LDAP 群組後，權限在下次成功同步或重新登入時更新。LDAP 和同步服務正常時，通常一小時內生效。
- LDAP 連不上時，只有內建 Admin 能登入。Zabbix 自行更新時不會先做連線檢查。若斷線超過 1 天，持續使用網頁或 API 的人仍會被移到 `Disabled` 並中斷工作階段。若斷線時剛好到更新時間，也可能提早發生。
- 同步前只確認 LDAPS 連得上、憑證有效，不驗證查詢帳號。查詢帳號的密碼在 NAS 改了而 Zabbix 沒更新時，下一次同步仍會把 LDAP 使用者全部移到 `Disabled`，所以兩邊要一起改。
- LDAP 憑證:`ldap.conf` 用 `ldap-ca.pem` 驗證(`TLS_REQCERT demand`)。NAS 憑證到期、換了不是這張 CA 簽的憑證，或 `LDAP_HOST` 不在憑證名稱裡，LDAP 帳號都登不進去，只剩內建 Admin。
  - 沿用同一張 CA 只換發 NAS 伺服器憑證時,Zabbix 不用改。換新 CA 時要更新 `Container/monitor/zabbix/ldap-ca.pem` 並強制重建 `zabbix-web` 和 `zabbix-provision`。已啟用憑證告警時也要重建 `zabbix-agent` 並用新容器重跑 `zabbix-alert` 的 `cert` 更新 CA 到期時間，見[換發與到期](../../ldap/README.md#換發與到期)。
- `zabbix-agent` 沒有設 `read_only`:映像檔的 entrypoint 啟動時要改寫 `/etc/zabbix` 底下的設定檔，唯讀時會 `read-only file system` 退出;用 tmpfs 蓋掉 `/etc/zabbix` 又會蓋掉設定檔。其他加固(`cap_drop: [ALL]`、`no-new-privileges`、`/tmp` 用 tmpfs、只允許 `net.dns[*]` / `net.dns.record[*]` / `web.certificate.get[*]`)都有。`web.certificate.get` 沒有限制到特定埠:agent 2 8.0 的 AllowKey 用 `web.certificate.get[*,636,*]` 這種寫法時，實際的 key 會被當成不允許(端對端測試回 `Unsupported item key.`);只有 server 能對 agent 做被動檢查，風險低。
- `zabbix-alert` 在 `zabbix-setup` 改掉 Admin 預設密碼前登入會失敗。Zabbix 連續失敗 5 次會鎖帳號 30 秒，所以 `zabbix-alert` 每 40 秒才重試一次,`zabbix-setup` 輪流試 `admin_password` 和預設密碼，每次之間等 35 秒(各最多 10 次):Admin 已經失敗 5 次以上時，每次失敗都會再鎖 30 秒，連著試第二個密碼一定被拒。第一次部署會因此多等 35 秒。`LOGIN_RETRY_DELAY` 要大於 Zabbix 的鎖定時間(「使用者 → 驗證」的 login_block,預設 30 秒),改大鎖定時間時要一起改。沒有改用 `depends_on` 的 `service_completed_successfully`:Container Station 的 compose 版本是否支援沒有查證。
- `zabbix-alert` 的 `nas` 檢查：Zabbix 本身跑在 NAS 上，NAS 整台停機時 Zabbix 也停了，不會有告警;抓得到的是 NAS 上個別服務的埠沒有回應。

## 移除

### 保留資料庫，移除腳本建立的設定

**執行前先備份資料庫**，並確認內建 Admin 能登入。只有新版套用時才會記錄還原所需的物件 ID、首次修改前的值和範本連結異動。重跑會保留原值。請一併部署 `zabbix_state.py`、三支 `zabbix-*.py` 和新版 Compose，並保護好下列狀態檔（權限 `0600`），只搭配原本的資料庫使用。狀態檔會存修改前的一般巨集值與 SNMP 介面設定，內容可能含密碼。

- setup 預設寫到 `/run/zabbix/state/setup.json`（NAS 上的 `state/setup.json`），可用 `SETUP_STATE` 指定檔案。setup 和 alert 容器掛同一個 `state/` 資料夾。
- alert 預設寫到 `/run/zabbix/state/alert.json`，可用 `ALERT_STATE` 指定檔案。套用前先建立 NAS 上的 `/share/Container/monitor/zabbix/state`（權限 `0700`）。自訂路徑也要有可寫的持久掛載，移除時使用相同路徑。

狀態檔寫入失敗時，腳本會停止套用。若一開始就無法寫入，腳本不會變更 Zabbix 設定。若原有物件已不存在，`remove` 會警告並列出類型與 ID，略過該物件後繼續還原。若為誤刪，請從備份手動還原。原有物件引用的群組、範本、媒體類型、使用者或主機若已被刪除，也會警告並略過該引用。若有物件還原失敗，會繼續還原其他物件，之後不再刪除新建物件、也不同步帳號(失敗前已刪除的不會復原)，最後以非 0 結束並保留狀態檔，排除原因後重跑即可。若原因是原值引用的物件已刪除且無法重建，請依錯誤訊息手動調整設定、刪除新建物件，再刪除狀態檔。狀態檔內容損壞時不會變更任何設定。缺少狀態檔時，`remove` 會印出訊息、跳過所有 API 寫入並以 0 結束。

**舊版環境升級前請先停止 provision。** 若偵測到舊版已套用但沒有狀態檔，腳本會警告並以新版第一次套用前的狀態為還原點。若既有 `LDAP` 目錄的 `bind_dn` 與設定不同，setup 會拒絕套用，因為 API 讀不回原密碼。請先手動調整 `bind_dn` 或將目錄改名。若既有 `LDAP` 目錄未開啟自動佈建，只有在已有帳號時才會拒絕套用。若已開啟自動佈建，只要使用群組成員屬性，或群組過濾條件缺少 `%{user}` 或含有 `%{ref}`，即使目前沒有帳號，setup 也會拒絕套用，因為 remove 也會重新同步套用後才首次登入的帳號。上述檢查未通過時，setup 不會建立或覆寫狀態檔。套用會改寫或移除既有的 secret 巨集時,setup 和 alert 會在那一步停止,因為 API 讀不回原值;先把該巨集改成文字巨集或刪除再重跑。這個保護只在套用時生效:套用之後才改成 secret 的巨集,`remove` 仍會改回套用前的值或刪除,需要保留的先另外記下。還原既有目錄時，setup 會使用 `secrets/ldap_bind_password`，請確認該密碼仍適用。

套用時會停用並保留既有的過時監控項、觸發條件、舊郵件動作與媒體類型。需要替換的同名 token 也會停用並改名。`remove` 會恢復這些物件，並保留管理者在套用後新增的通知媒體、巨集與主機介面。套用前就有、之後才被修改的通知媒體與巨集會改回原值。觸發條件的相依也改回套用前的清單，套用後自行加的相依要再加一次。若修改過通知媒體的收件位址，新舊位址都會存在，請手動刪除不要的那一筆。

保持 web 和資料庫運作，在 NAS 的 Compose 專案目錄依序執行，專案名稱以 Container Station 為準。確認每一步成功後再繼續。各腳本只在還原成功後刪除自己的狀態檔，失敗時可排除原因後重試。

```sh
<docker 路徑> compose -p zabbix -f docker-compose.yml -f docker-compose.resource.yml stop provision
<docker 路徑> compose -p zabbix -f docker-compose.yml -f docker-compose.resource.yml run --rm --no-deps alert python -u /opt/zabbix/zabbix-alert.py remove
<docker 路徑> compose -p zabbix -f docker-compose.yml -f docker-compose.resource.yml run --rm --no-deps provision python -u /opt/zabbix/zabbix-provision.py remove
<docker 路徑> compose -p zabbix -f docker-compose.yml -f docker-compose.resource.yml run --rm --no-deps setup python -u /opt/zabbix/zabbix-setup.py remove
```

`<docker 路徑>` 是 Container Station 的 docker 執行檔完整路徑。移除後不要從 Container Station 重新啟動整個應用程式，否則 `setup` 和 `alert` 可能再執行一次而重新套用。要重新套用時先只啟動 `setup`,log 出現 `setup done` 後再啟動 `alert`:兩個同時跑時,`alert` 可能先解除伺服器範本,讓 `setup` 記到少了欄位的儀表板,之後 `remove` 還原不回來。

- alert 只撤銷實際新增或解除的伺服器範本連結，不讀目前的 `SELF_UNLINK`。alert 解除範本時會清除該範本的監控項與歷史資料，`remove` 重新連結範本後無法還原歷史資料，儀表板會改指向新建立的監控項。還原既有動作、媒體類型及 Admin 通知設定，依記錄的 ID 刪除新建物件。
- provision 使用唯讀掛載，服務角色只能呼叫 `user.get` 和 `user.provision`。其 `remove` 只印說明，不呼叫 API。
- setup 先還原驗證與資料保留設定，再還原儀表板頁面、元件、分享權限及其他既有物件。若儀表板引用找不到唯一對應，會暫時移除該欄位，完成其餘還原後回報失敗並保留狀態檔，供修正後重試。
- setup 會保留既有主機，只撤銷套用造成的群組與範本變更。還原 LDAP 目錄後，setup 會刪除新建目錄下套用後才出現的 JIT 帳號，只對還原的既有目錄重新同步所有佈建帳號的角色與群組（含套用後才首次登入的帳號），再刪除新建目錄。同步前會對每個帳號查詢兩次 LDAP。任一帳號兩次取得的角色或群組不一致時，會停止同步，不停用帳號，並保留狀態檔供重試。連不到、查詢密碼不對，或沒有任何帳號查得到對應群組時，會停止、不動帳號、回報失敗並保留狀態檔。同步途中斷線也會回報失敗，LDAP 恢復後重跑就會還原。其他人查得到、只有某些帳號已不在對應群組時，那些帳號會被停用並列出 ID。若該目錄的帳號真的都已離開對應群組，請先在 LDAP 加回一人再重跑。若既有目錄原本沒有開啟自動佈建，則刪除套用後才首次登入的帳號。要刪除的帳號若擁有儀表板或地圖，Zabbix 會拒絕刪除，請先移轉或刪除這些項目再重跑。其他新增物件依記錄的 ID 刪除，Admin 密碼維持不變。

### 刪除整個應用程式

1. 先[移除 HTTPS 入口](../zabbix-https/README.md#移除),否則內部網路刪不掉。
2. Container Station → 應用程式 `zabbix` → 停止 → 刪除。
3. File Station 刪除 `Container/monitor/zabbix`(含 `secrets`)。
4. 不要資料的話刪除 `monitor-data/zabbix`。資料庫檔案的擁有者是容器裡的 postgres(uid 70),File Station 刪不掉時用 SSH `sudo rm -rf`。
5. 映像檔:Container Station → 映像檔，刪除 `zabbix/zabbix-*`、`postgres`、`python`(沒有其他應用程式在用時)。

## 檔案說明

| 檔案 | 用途 |
|---|---|
| `compose.yaml` | Container Station 用:db、server、web、setup、provision、alert、agent |
| `ldap.conf` | 掛進 zabbix-web:用 `ldap-ca.pem` 驗證 NAS 的 LDAP 憑證 |
| `zabbix_state.py` | setup 與 alert 共用的狀態記錄與還原邏輯 |
| `zabbix-setup.py` | 一次性：依 `access`、`nodes.yml` 用 API 建立 host group、host、GPU 範本、角色、user group、LDAP 與認證設定、服務帳號與 token、總覽與群組儀表板 |
| `zabbix-provision.py` | 常駐：每隔 `PROVISION_INTERVAL` 秒對所有 LDAP 使用者呼叫 `user.provision` |
| `zabbix-alert.py` | 一次性：依 `alert.env` 建立 DNS、NAS 與憑證檢查、自我監控與 Syslog 告警(見[告警與服務檢查](#告警與服務檢查zabbix-alert)) |
| `alert.env.example` | `alert.env` 的範例(實際的 `alert.env` 只放在 NAS) |
| `access.example` | `access` 的範例(實際的 `access` 只放在 NAS) |
| `nodes.yml.example` | `nodes.yml` 的範例(實際的 `nodes.yml` 只放在 NAS) |
| `../test/zabbix-remove.bats` | 用假的 Zabbix API 測試重複套用、變更設定與移除還原 |
| `../test/zabbix-setup.bats`、`../test/zabbix-fake.py` | 用假的 Zabbix API 跑 `zabbix-setup.py`,檢查 host group、權限、儀表板的呼叫(`test/run.sh monitor/test/zabbix-setup.bats`) |
