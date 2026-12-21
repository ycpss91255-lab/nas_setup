# monitor/zabbix:依 LDAP 群組限制可見主機的監控(Zabbix 8.0 LTS)

每個人用自己的 LDAP 帳號登入，只看得到自己有權登入的機器。網頁和 API 都依 host group 過濾，拿其他機器的 ID 硬查也查不到(評估與實測見 issue #30)。

> **狀態**:部署在 NAS 的 Container Station(應用程式 `zabbix`)。各機器的 node-exporter 安裝見 [`../README.md`](../README.md)。

## 目錄

- [架構](#架構)
- [誰能看](#誰能看)
- [部署](#部署)
- [HTTPS(NAS 反向代理)](#httpsnas-反向代理)
- [登入](#登入)
- [加減機器、改權限](#加減機器改權限)
- [權限多久更新(provision)](#權限多久更新provision)
- [內建 Admin 帳號](#內建-admin-帳號)
- [畫面](#畫面)
- [GPU 範本](#gpu-範本)
- [資料放哪裡、保留多久](#資料放哪裡保留多久)
- [限制](#限制)
- [移除](#移除)
- [檔案說明](#檔案說明)

## 架構

```
[NAS] Container Station 應用程式 zabbix
      zabbix-web(網頁、API)── zabbix-server ── 每分鐘 HTTP 抓 ──> 每台機器的 node-exporter(:9100/metrics)
                     │                     │
                     └──── zabbix-db(PostgreSQL)
      zabbix-setup(一次性):依私有檔建立主機、群組、角色、LDAP 設定、總覽儀表板
      zabbix-provision(常駐):每小時依 LDAP 群組重新整理每個 LDAP 使用者的權限
```

- 資料來源是官方範本「Linux by Prom」,用 HTTP agent 抓每台既有的 node-exporter。節點不用裝 Zabbix agent。
- 有 GPU 的機器另外用自訂範本抓 GPU exporter(見[GPU 範本](#gpu-範本))。
- 機器清單是 NAS 上的私有檔 `Container/monitor/zabbix/nodes.yml`(見[部署](#部署)第 4 步)。
- 網頁由 NAS 內建的反向代理用 HTTPS(8444)對外，見 [HTTPS](#httpsnas-反向代理)。容器只開 `127.0.0.1:8081` 給反向代理用(NAS 上 QTS 已用 8080 / 443)。zabbix-server 的 10051 不對外開(沒有 agent 要連進來)。

## 誰能看

權限全部由 LDAP 群組決定，看得到哪些機器跟能登入哪些機器一致。對應寫在 NAS 上的私有檔 `access`,一行一種存取:

```
<名稱> <LDAP 群組,可多個用逗號分隔> <主機正規式 | super>
```

範例見 [`access.example`](access.example)。

| `access` 的一行 | Zabbix 裡會建立 | LDAP 群組成員登入後 |
|---|---|---|
| `<名稱> <群組> super` | user group `LDAP <名稱>` | 角色 Super admin,看得到全部 |
| `<名稱> <群組> <正規式>` | host group `Nodes/<名稱>`(正規式完整比對主機名稱)、user group `LDAP <名稱>`(對該 host group 唯讀) | 角色 `Read-only user`,只看得到該 host group 的機器 |

- 至少要有一行 `super`。
- 同時在多個群組的人，會同時加入多個 user group,看得到的是聯集;在 `super` 群組的人一律是 Super admin。
- 一台機器可以符合多行，同時屬於多個 host group。
- 不符合任何正規式的機器放進 `Nodes/unassigned`,只有 Super admin 看得到。
- 不在任何對應群組的 LDAP 帳號：第一次登入被拒;已經建立過的帳號會被移到 `Disabled` 群組，不能登入。
- `Read-only user` 角色:
  - 只能看「監測」底下的儀表板、問題、主機、最新資料。
  - API 關閉(所有 API 呼叫都回 `No permissions to call`)。
  - 不能建立 / 管理 API token、不能執行 script、不能「立即執行」、不能改地圖、不能確認 / 關閉 / 抑制問題或改嚴重性。
  - 可以建立、編輯自己的儀表板(例如複製「Nodes overview」後自訂排序或欄位)。共用的「Nodes overview」是公開唯讀(擁有者是 Admin、不分享編輯權給任何人),一般使用者不能改。自己的儀表板裡看到的資料一樣只限自己 host group 的機器。

## 部署

1. **資料夾**:在 NAS 建立(File Station 或 SSH):
   - 共用資料夾 `monitor-data`(還沒有的話):控制台 → 權限 → 共用資料夾 → 建立(做法同 syslog 的共用資料夾)。
     - 儲存池選 HDD 鏡像的池,精簡配置,設配額上限(例如 20 GB)。
     - 選精簡配置時會跳出「不支援快照保證空間」的確認框,選「是」。
     - 權限只給管理員(建立精靈的預設就是只有管理員,不用改);不開資源回收筒;隱藏網路磁碟。
   - `monitor-data/zabbix`(資料庫)。
   - `Container/monitor/zabbix`(設定)、裡面的 `secrets/`、`secrets/provision/`。
2. **上傳**:把這個資料夾的 `ldap.conf`、`zabbix-setup.py`、`zabbix-provision.py` 放進 `Container/monitor/zabbix/`。
3. **私有檔**(只放在 NAS,不進 repo):
   - `Container/monitor/zabbix/access`:照[誰能看](#誰能看)寫。
   - `Container/monitor/zabbix/secrets/db_password`:資料庫密碼(隨機字串)。
   - `Container/monitor/zabbix/secrets/admin_password`:內建 Admin 帳號的新密碼，至少 16 個字元(見[內建 Admin 帳號](#內建-admin-帳號))。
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
   - `labels` 的 `gpu`(有 GPU 才加):`nvidia` 或 `jetson`;exporter 不在預設埠時再加 `gpu_port`。見 [`../README.md`](../README.md) 的「GPU」。
   - 格式沿用 Prometheus 的 file_sd;`zabbix-setup.py` 只讀每筆的 `targets` 第一個值和 `labels` 的 `host`、`gpu`、`gpu_port`,`#` 之後當註解略過。
5. **建立應用程式**:Container Station → 應用程式 → 建立，名稱 `zabbix`,貼上 [`compose.yaml`](compose.yaml),改 `setup` 的:
   - `LDAP_HOST`:NAS 的 IP。
   - `LDAP_BASE_DN`:LDAP 的 base DN。
   - `LDAP_BIND_USER`:查詢帳號(DN 是 `uid=<這個值>,ou=people,<base DN>`)。
   - 先按「驗證」,看到綠勾再按「建立」。第一次會下載映像檔。
6. **確認**:`zabbix-setup` 容器跑完會停止(正常),log 最後一行是 `setup done: <台數> hosts (<有 GPU 的台數> with gpu), ...`。`zabbix-provision` 的 log 每小時一行 `provisioned ...`。
   - 因為 `zabbix-setup` 是停止狀態，應用程式清單的狀態會顯示「其他」,不是錯誤。
7. **HTTPS**:在 NAS 加反向代理規則(見 [HTTPS](#httpsnas-反向代理)),沒做之前網頁打不開。

`zabbix-setup` 第一次執行時:

- 用預設密碼登入 Admin,改成 `admin_password` 的值。之後都用 `admin_password` 登入。
- 預設認證方式改成 LDAP,開啟 JIT provisioning。
- 建立服務帳號 `zbx-provision`(Super admin 類型的自訂角色 `Provisioner`,API 只允許 `user.get`、`user.provision`,網頁動作權限全部關閉;所在的 user group 不能登入網頁)和它的 API token,token 寫到 `secrets/provision/token`(只有 root 能讀)。
- 內建的「Global view」儀表板改成「Nodes overview」(見[畫面](#畫面))。

`zabbix-setup` 可以重跑，結果一樣(已存在的就更新)。

## HTTPS(NAS 反向代理)

登入用的是 LDAP 密碼，所以網頁只能走 HTTPS:

```
瀏覽器 ── HTTPS :8444 ──> NAS 內建反向代理 ── HTTP localhost:8081 ──> zabbix-web
```

- **為什麼用 NAS 的反向代理**:NAS 有內建就用內建。[官方文件](https://docs.qnap.com/operating-system/quts-hero/5.2.x/en-us/configuring-reverse-proxy-rule-settings-0CE50167.html)(h5.2)的規則可以收 HTTPS、轉到指定主機名稱與埠的 HTTP。容器不用自己放憑證和私鑰。Zabbix 網頁沒有用 WebSocket,目的選 HTTP 就好。
- **擋掉舊網址**:8081 只聽 NAS 自己的 `127.0.0.1`,其他機器連 `http://<NAS>:8081` 會連線失敗。沒有做自動導向:要另外留一個 HTTP 埠，而且舊的登入頁還開著時，按登入會先把密碼用 HTTP 送出去。書籤要改成新網址。
- `compose.yaml` 裡 `web` 為此加的設定:

  | 設定 | 用途 |
  |---|---|
  | `HTTPS: "on"` | 反向代理用 HTTP 轉過來,Zabbix 不知道外面是 HTTPS,登入 cookie 不會有 `Secure`。這個值讓它固定加上。**有它就不能再用 HTTP 登入**(瀏覽器不會存 cookie) |
  | `WEB_REAL_IP_HEADER`、`WEB_REAL_IP_FROM` | 從反向代理加的 `X-Forwarded-For` 取使用者的 IP,稽核紀錄才不會全部是 docker 閘道的 IP。只取最後一個值(反向代理加的),使用者自己偽造的沒有用。`0.0.0.0/0` 是因為 docker 網段不固定;只有 NAS 本機和同一個應用程式的容器連得到這個埠 |

- `zabbix-setup`、`zabbix-provision` 走容器網路的 `http://web:8080`,不經過反向代理。

### 設定步驟

已經在用舊的 HTTP 版本時照順序做，先確認 HTTPS 能用再關 HTTP:

1. **備份**:Container Station → 應用程式 `zabbix` → 編輯，把現在的 YAML 整份存起來(退回時用)。
2. **新增規則**:控制台 → 網路與檔案服務 → 網路存取 → 反向代理 → 新增:

   | 欄位 | 值 |
   |---|---|
   | 規則名稱 | `zabbix` |
   | 來源:通訊協定 | HTTPS |
   | 來源:HSTS | **不要勾**(見下面) |
   | 來源:網域名稱 | 瀏覽器要用的 NAS 名稱(`<NAS_NAME>`) |
   | 來源:埠 | `8444`(被占用就換一個，網址跟著改) |
   | 存取控制 | 允許所有連線，或只允許實驗室網段的設定檔 |
   | 目的地:通訊協定 | HTTP |
   | 目的地:主機名稱 | `localhost`(連不到就改 `127.0.0.1`) |
   | 目的地:埠 | `8081` |

   - 進階設定不用改。
   - HSTS 會讓瀏覽器對這個 NAS 名稱的**所有埠**都強制 HTTPS,同名稱的其他 HTTP 網頁會打不開。
3. **確認 HTTPS**:瀏覽器開 `https://<NAS_NAME>:8444`,用 LDAP 帳號登入。不行就停在這裡，舊網址還能用。
4. **關掉 HTTP**:應用程式 `zabbix` → 編輯，把 `web` 的 `ports` 和 `environment` 改成跟 [`compose.yaml`](compose.yaml) 一樣(`setup` 的 `LDAP_*` 不要蓋掉)→ 更新。第一次部署就直接用整份 `compose.yaml`。
5. **再確認一次**:
   - `https://<NAS_NAME>:8444` 能登入。
   - 從**另一台機器**執行 `curl -m 5 http://<NAS_IP>:8081/`,要連線失敗。
   - Zabbix「報表 → 稽核記錄」最新的登入，IP 是自己電腦的，不是 `172.x.x.1` 之類的 docker 位址。
   - 通知大家關掉舊的分頁，書籤改成新網址。

### 憑證

- 用的是 NAS 的伺服器憑證(控制台 → 系統 → 安全設定 → SSL 憑證與私密金鑰)。規則裡沒有選憑證的欄位。
- **自簽憑證**:瀏覽器會警告。連線一樣有加密，但瀏覽器沒辦法確認對方真的是 NAS。第一次看到警告時，先核對憑證的指紋跟 NAS 上的一樣，再選擇繼續;之後又突然出現警告，先問管理員，不要直接輸入密碼。
- **名稱**:憑證認的是名稱。用 IP 開、或名稱跟憑證上的不同，就算憑證受信任也會警告。NAS 之後換網段、改用實驗室名稱時，把規則的網域名稱和憑證的名稱一起換成新名稱;網址用名稱，IP 再換也不用改。
- 之後有實驗室共用的 CA 時，在同一頁匯入 CA 簽的憑證就好,`compose.yaml` 不用改。

### 退回

- **第 3 步失敗**:刪掉反向代理規則就好，其他都沒動。
- **第 4 步之後失敗**:
  1. 應用程式 `zabbix` → 編輯，貼回第 1 步存的 YAML → 更新。資料在 `monitor-data`,不受影響。
  2. 舊網址 `http://<NAS_IP>:8081` 恢復。登入後又跳回登入頁時，清掉這個網站的 cookie 或開無痕視窗(瀏覽器不讓 HTTP 覆蓋 HTTPS 留下的 `Secure` cookie)。
  3. 退回期間密碼又是沒加密的，修好後重做。
- 只改回 `ports`、留著 `HTTPS: "on"` 會登入不了，要整份貼回去。

## 登入

- 網址:`https://<NAS_NAME>:8444`(憑證警告見[憑證](#憑證))
- 用 LDAP 帳號和密碼登入。第一次登入自動建立帳號，角色和 user group 依 LDAP 群組決定。
- 語言:右上角使用者 → Profile → Language(只影響自己)。

## 加減機器、改權限

- 改了 `nodes.yml` 或 `access`:Container Station → 容器 → `zabbix-setup` 的齒輪 → 啟動(跑完會自己停)。重新啟動整個應用程式也會重跑。
  - 新機器:建立 host、連結範本、放進符合的 host group。
  - 正規式改了：機器換 host group。
  - **從 `nodes.yml` 拿掉的機器不會自動刪除**(log 會有 `warning: host ... is not in nodes.yml`)。要刪就在網頁「資料收集 → 主機」刪除，歷史資料一起刪。
  - `access` 拿掉一行：對應的 host group / user group 不會自動刪，LDAP 對應會拿掉。要刪就在網頁刪除。
- 由 `zabbix-setup` 管理的設定(主機群組、`Read-only user` 角色、`LDAP *` user group、LDAP 設定、認證設定、`Nodes overview` 儀表板)在網頁改了，下次重跑會被蓋回去。要長期改就改 repo 或私有檔。
- 改 compose(版本、埠、LDAP 參數):Container Station → 應用程式 `zabbix` → 編輯 → 更新。資料在 `monitor-data`,重建不會遺失。

## 權限多久更新(provision)

Zabbix 的 LDAP 使用者在這些時候依 LDAP 群組更新角色與 user group(官方文件 LDAP 頁的 User provisioning):

- 登入時。
- 開著網頁時，前端每隔 provisioning period(這裡設 1h)更新一次。
- 有人呼叫 `user.provision`。

前端的定期更新要有人開著網頁才會做。所以加了 `zabbix-provision`:每小時(`PROVISION_INTERVAL`)對所有 LDAP 使用者呼叫一次 `user.provision`,讓退出 LDAP 群組、但一直沒登入或一直開著網頁的人也會失去權限。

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
  - 上方「Nodes」:Top hosts widget,一台一列,依主機名稱 A→Z 排序：主機、CPU %、Memory %、Swap %、Root FS %、GPU %、Load 1m、Uptime。百分比用長條,70 / 90 變黃 / 紅。沒有 GPU 的主機 GPU % 是空的;沒有 swap 的主機 Swap % 是 0。
  - 下方「Problems」:目前的問題(包含 node-exporter 抓不到)。
  - 兩個 widget 的 host group 選的是 `access` 裡每一個 `Nodes/<名稱>`,**不能選 `Nodes/unassigned` 或 All 之類一般使用者沒有權限的群組**,否則一般使用者看到的是空表(試做時實測)。
  - 所以 `Nodes/unassigned` 的機器不會出現在這裡(Super admin 也一樣)。機器不在表上時，代表 `access` 的正規式沒涵蓋它的主機名稱:`zabbix-setup` 跑完會印出 `warning: N host(s) in Nodes/unassigned ...` 並列出主機名稱，補上正規式後重跑。
  - 一般使用者只會看到自己 host group 的機器。
- **單台**:點主機名稱 → 「儀表板」→「Linux Dashboard」(範本內建:CPU、記憶體、磁碟、網路圖)。
- 「監測 → 主機」也是一台一列。
- HTTP agent 的主機沒有 interface,「可用性」欄是空的;抓不到 node-exporter 時看 Problems。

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

## 資料放哪裡、保留多久

| 資料 | 位置(NAS) | 保留 |
|---|---|---|
| 監控數據、帳號、設定(PostgreSQL) | `monitor-data/zabbix/postgres` | 原始值 7 天、每小時統計 365 天(`ZBX_HISTORY`、`ZBX_TRENDS`) |
| 程式、對應、密碼、token | `Container/monitor/zabbix` | 一直保留 |

- 估算(8 台、範本預設，試做量測約每小時 5.8 MB):原始值 7 天約 1 GB、每小時統計 365 天約 0.8 GB,加上 schema 約 0.1 GB,合計約 2 GB。
- `monitor-data` 的配額(例如 20 GB)是最後的上限，配額滿了資料庫會寫不進去。加機器或拉長保留前先確認配額夠用。
- 備份:NAS 快照或 Hybrid Backup Sync 把 `monitor-data/zabbix` 和 `Container/monitor/zabbix` 加進去。

## 限制

- **只在 Zabbix 的網頁和 API 隔離**。各節點的 node-exporter `:9100` 沒有登入保護，在區網直接抓還是看得到(見 monitor/README.md 的[安全](../README.md#安全9100-沒有登入保護))。
- 一般使用者用 `user.get` 看得到「跟自己在同一個 user group」的其他帳號名稱(網頁沒有這個畫面;API 對 `Read-only user` 關閉)。
- 退出 LDAP 群組後，最慢要等下一次 `zabbix-provision`(1 小時)或他自己重新登入才生效;已經開著的網頁在那之前還看得到。
- LDAP 連不上時，只有內建 Admin 能登入。
- 自簽憑證：`ldap.conf` 設 `TLS_REQCERT allow`,不驗證 LDAP 伺服器憑證(跟節點 sssd 一樣)。

## 移除

1. Container Station → 應用程式 `zabbix` → 停止 → 刪除。反向代理的 `zabbix` 規則也刪掉。
2. File Station 刪除 `Container/monitor/zabbix`(含 `secrets`)。
3. 不要資料的話刪除 `monitor-data/zabbix`。資料庫檔案的擁有者是容器裡的 postgres(uid 70),File Station 刪不掉時用 SSH `sudo rm -rf`。
4. 映像檔:Container Station → 映像檔，刪除 `zabbix/zabbix-*`、`postgres`、`python`(沒有其他應用程式在用時)。

## 檔案說明

| 檔案 | 用途 |
|---|---|
| `compose.yaml` | Container Station 用:db、server、web、setup、provision |
| `ldap.conf` | 掛進 zabbix-web:LDAP 自簽憑證不驗證 |
| `zabbix-setup.py` | 一次性：依 `access`、`nodes.yml` 用 API 建立 host group、host、GPU 範本、角色、user group、LDAP 與認證設定、服務帳號與 token、總覽儀表板 |
| `zabbix-provision.py` | 常駐：每隔 `PROVISION_INTERVAL` 秒對所有 LDAP 使用者呼叫 `user.provision` |
| `access.example` | `access` 的範例(實際的 `access` 只放在 NAS) |
| `nodes.yml.example` | `nodes.yml` 的範例(實際的 `nodes.yml` 只放在 NAS) |
