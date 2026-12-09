# monitor:所有機器的資源監控(Prometheus + Grafana)

一個網址就能看到每台機器的 CPU、記憶體、磁碟、溫度狀態,點進去看單台的趨勢(含網路),和 k3s etcd 的延遲。每個人用自己的 LDAP 帳號登入。

> **狀態**:server 已部署在 NAS(Container Station);多台節點的監控與 LDAP 登入(Admin / Viewer 角色)已驗證。

## 目錄

- [架構](#架構)
- [誰能看](#誰能看)
- [1. server(NAS 網頁)](#1-servernas-網頁)
- [2. client(你的電腦)](#2-client你的電腦)
- [資料放哪裡、保留多久](#資料放哪裡保留多久)
- [設定在哪裡](#設定在哪裡)
- [安全:9100 與 Prometheus 沒有登入保護](#安全9100-與-prometheus-沒有登入保護)
- [給兩個(以上)server 看](#給兩個以上server-看)
- [畫面](#畫面)
- [移除](#移除)
- [還沒做](#還沒做)
- [檔案說明](#檔案說明)

## 架構

```
[server] NAS 的 Container Station
         Grafana(前端:網頁、登入,:3000)── 查詢 ──> Prometheus(後端:收集、保存)
                                                          │ 每 15 秒主動去抓
[client] 每台機器                                          ▼
         nas-node-exporter 容器(:9100)                   k3s server 的 etcd(:2381)
```

| 元件 | 角色 | 在哪裡 |
|---|---|---|
| node_exporter | 回答「這台現在的狀態」,不存資料 | 每台機器,一個容器 |
| Prometheus | 定時去每台抓資料、存成時間序列、提供查詢 | NAS,不對外開埠 |
| Grafana | 畫圖的網頁、登入與權限;自己不存監控數據,都去問 Prometheus | NAS,開 3000 |

- **全部用 docker**:client 只有一個容器和它的映像檔,不裝套件、不改系統設定。
- **Prometheus 主動去抓**:NAS 要連得到每台機器的 9100。在 NAT 後面、NAS 連不進去的機器抓不到(跟 k3s 的網段限制一樣)。

## 誰能看

權限全部由 LDAP 群組決定。在 compose 的 `ADMIN_GROUP`、`VIEWER_GROUP` 各填一個 LDAP 群組:

| LDAP 群組 | Grafana 角色 |
|---|---|
| `ADMIN_GROUP` 的成員 | Admin(管理、改 dashboard)+ Server Admin(管理使用者、組織、全部設定) |
| `VIEWER_GROUP` 的成員 | Viewer(只能看) |
| 都不在 | 不能登入 |

- 第一次登入自動建立帳號;角色(含 Server Admin)每次登入時依群組更新,移出 `ADMIN_GROUP` 後下次登入就失去管理權限。
- 帳號從 LDAP 刪掉或移出群組,下次登入就被擋(已登入的工作階段到期前仍可用)。
- 沒有本機 `admin`:新安裝不建立(compose 的 `GF_SECURITY_DISABLE_INITIAL_ADMIN_CREATION`),既有部署照[停用本機 admin](#既有部署停用本機-admin) 停用。所以 `ADMIN_GROUP` 必填。
- 取捨:LDAP 連不上時沒有人能登入 Grafana。LDAP 與 Grafana 同在 NAS 上,NAS 有問題時兩者本來就一起不能用。

## 1. server(NAS 網頁)

1. **資料用的共用資料夾**:控制台 → 權限 → 共用資料夾 → 建立 `monitor-data`(做法同 syslog 的共用資料夾)。
   - 儲存池選 HDD 鏡像的池,精簡配置,設配額上限(例如 20 GB,要比 compose 的 `retention.size` 大)。
   - 選精簡配置時會跳出「不支援快照保證空間」的確認框,選「是」。
   - 權限只給管理員(建立精靈的預設就是只有管理員,不用改);不開資源回收筒;隱藏網路磁碟。
   - 在裡面建立兩個空資料夾:`prometheus`、`grafana`(File Station 或 SSH 建都可以)。
   - 不用處理資料夾的擁有者:compose 用 `user: "0:0"` 跑 Grafana 與 Prometheus,以 root 寫入。
2. **上傳設定**:File Station → `Container` → 建立資料夾 `monitor`,把 [`server/conf/`](server/conf/) **裡面的東西**上傳進去(`prometheus/`、`grafana/`)。
   - 上傳後確認 `grafana/provisioning/` 裡有 `plugins/`、`alerting/` 兩個空資料夾;沒有(例如上傳時略過了 `.gitkeep`)就手動建立,否則 Grafana 啟動時會多兩行找不到資料夾的 error(不影響運作)。
3. **列出要監控的機器**:在 `Container/monitor/prometheus/targets/` 裡:
   - 把 `nodes.yml.example` 複製成 `nodes.yml`,每台填一筆 IP 和名稱。
   - 有 k3s 的話,把 `etcd.yml.example` 複製成 `etcd.yml`,填 k3s server 的 IP(k3s 要設 `etcd-expose-metrics: true`)。`host` 要跟這台在 `nodes.yml` 的名稱一樣,單台詳細頁才對得到 etcd 資料。
   - 之後加減機器只要改這兩個檔,不用重新啟動。
4. **建立容器**:Container Station → 應用程式 → 建立,名稱 `monitor`,貼上 [`server/compose.yaml`](server/compose.yaml),改這些值:
   - `LDAP_HOST`:NAS 的 IP。
   - `LDAP_BASE_DN`:LDAP 的 base DN。
   - `LDAP_BIND_PW`:查詢帳號的密碼。
   - `ADMIN_GROUP`、`VIEWER_GROUP`:見[誰能看](#誰能看)。
   - YAML 用上傳或貼上都可以(上傳在某些瀏覽器自動化環境不能用,那時就貼上)。
   - 先按「驗證」,看到綠勾再按「建立」。第一次建立會先下載映像檔,要等一下。
5. **第一次登入**:瀏覽器開 `http://<NAS_IP>:3000`,用 `ADMIN_GROUP` 成員的 LDAP 帳號登入。確認左側選單有 Administration → Users and access → Users(Server Admin 才看得到);沒有本機 `admin` 可以用。
6. **語言**(選用):Administration → General → Default preferences → Language 選「中文(繁體)」。只影響 Grafana 介面,dashboard 內容不會翻譯。

### 既有部署:停用本機 admin

這個做法之前建立的部署,Grafana 資料裡還有本機 `admin`。`GF_SECURITY_DISABLE_INITIAL_ADMIN_CREATION` 只在 Grafana 資料是空的(第一次啟動)時有作用,對既有部署不會刪掉 `admin`,不用為了它重新建立應用程式。照下面做:

1. 把 repo 的 `server/conf/grafana/ldap/ldap.toml` 上傳到 NAS 的 `Container/monitor/grafana/ldap/`,覆蓋舊檔(新版的 `ADMIN_GROUP` mapping 有 `grafana_admin = true`)。
2. Container Station → 應用程式 `monitor` → 只重新啟動 `monitor-grafana` 容器。
3. 用 `ADMIN_GROUP` 成員的 LDAP 帳號登入,確認是 Server Admin:Administration → Users and access → Users 看得到,或 `curl -u <LDAP帳號> http://<NAS_IP>:3000/api/user` 的 `isGrafanaAdmin` 是 `true`。
4. **確認之後**才停用 `admin`:Administration → Users and access → Users → `admin` → Disable user。或用 API:
   ```sh
   curl -u <LDAP帳號> http://<NAS_IP>:3000/api/users/lookup?loginOrEmail=admin
   curl -u <LDAP帳號> -X POST http://<NAS_IP>:3000/api/admin/users/<id>/disable
   ```
   停用會一併登出 `admin` 的所有工作階段。之後用 `admin` 登入會失敗。

## 2. client(你的電腦)

新節點用 `ldap/install-all.sh` 的話,第 5 步就會裝好,不用另外跑。已經設定好的機器單獨裝:

```sh
bash client/install-node-exporter.sh --host <SSH_USER>@<IP>[,<SSH_USER>@<IP>...]
```

- 能用 SSH key 登入就直接用,不行才問密碼;sudo 用同一個密碼。
- 目標機器要有 docker;登入帳號要能用 docker(docker 群組、`ldap/install-docker-access.sh` 設定過,或能 sudo)。
- 確認之前不會改任何機器(加 `-y` 跳過確認)。
- 重跑不會重複安裝;換版本後重跑會換掉舊容器。
- 裝完到 NAS 的 `targets/nodes.yml` 加上這台。

在機器上直接執行:`bash install-node-exporter.sh here`;只看狀態:`bash install-node-exporter.sh check`。

## 資料放哪裡、保留多久

| 資料 | 位置(NAS) | 保留 |
|---|---|---|
| 監控數據(Prometheus) | `monitor-data/prometheus` | 90 天或 15 GB,先到的先刪最舊的 |
| 帳號、偏好、自己建的 dashboard(Grafana) | `monitor-data/grafana`(`grafana.db`) | 一直保留 |
| 設定檔 | `Container/monitor` | 一直保留 |

- 保留規則改 `compose.yaml` 的 `--storage.tsdb.retention.time`、`--storage.tsdb.retention.size`,重新建立容器生效。
- 跟 syslog 一樣用共用資料夾的**配額**當最後的上限;`retention.size` 要比配額小,Prometheus 才會自己先刪。
- NAS 的快照、備份(Hybrid Backup Sync)把 `monitor-data` 和 `Container/monitor` 一起加進去即可。
- 這些都不會跟 NAS 的其他設定(例如 Syslog 伺服器的保留設定)連動,要各自設。

## 設定在哪裡

| 想看 / 改什麼 | repo | NAS 上 |
|---|---|---|
| 監控哪些機器 | `server/conf/prometheus/targets/*.yml.example`(範本) | `Container/monitor/prometheus/targets/nodes.yml`、`etcd.yml` |
| 多久抓一次、抓哪幾類 | `server/conf/prometheus/prometheus.yml` | `Container/monitor/prometheus/prometheus.yml` |
| 保留多久、版本、埠、LDAP 參數 | `server/compose.yaml` | Container Station → 應用程式 `monitor` → 編輯 |
| LDAP 登入方式、群組對應 | `server/conf/grafana/ldap/ldap.toml` | `Container/monitor/grafana/ldap/ldap.toml` |
| 資料來源、預載的 dashboard | `server/conf/grafana/provisioning/`、`dashboards/` | `Container/monitor/grafana/` |
| client 的版本、埠 | `client/install-node-exporter.sh` 開頭 | 每台的 `docker inspect nas-node-exporter` |

- Grafana 實際生效的全部設定:Grafana 網頁 → Administration → General → **Settings**(Server Admin 才看得到)。
- 每台抓得到抓不到:Grafana → Explore → 查 `up`(1 = 抓得到,0 = 抓不到)。
- 改了 `prometheus.yml` 或 `ldap.toml` 要重新啟動對應的容器;`targets/*.yml` 不用。

## 安全:9100 與 Prometheus 沒有登入保護

- **9100 是什麼**:node_exporter 開的 HTTP 埠。Prometheus 每 15 秒來 `http://<這台>:9100/metrics` 拿一份文字格式的數據。
- **沒有登入保護**:官方預設就是這樣。Prometheus 這套的做法是靠網路限制(防火牆、內網),不是每個元件各自登入。
  - node_exporter 本身支援 TLS 與帳號密碼(`--web.config.file`),只是預設不開。
  - 內容:CPU、記憶體、磁碟、網路的數字,還有主機名稱、掛載點、網卡名稱、核心版本。沒有密碼或檔案內容,但對想攻擊的人有參考價值。
- **目前的做法**:只在內網使用;Prometheus 不對外開埠,只有 Grafana(有登入)能查。
- **要再收緊**(目前沒做):client 開 TLS + 帳號密碼,或只聽特定網卡;主機防火牆只讓 NAS 連 9100(這要改主機設定)。

## 給兩個(以上)server 看

client 不用改。Prometheus 是主動去抓的,同一台的 `:9100` 可以同時被很多個 Prometheus 抓:另一個 server 照第 1 節再架一份,在它的 `targets/nodes.yml` 也列上這些機器就好。條件是每個 server 都連得到這些機器的 9100。

## 畫面

兩個 dashboard,上方有互相切換的連結(保留時間範圍)。

**所有主機總覽**(`overview`):只看目前狀態。

- 主表一台一列:主機、狀態(UP / DOWN)、CPU、記憶體、根目錄、溫度(該台所有感測器的最高值)。DOWN 紅底、排在最上面,其他依主機名稱排序。
- 門檻(綠 / 黃 / 紅):CPU、記憶體、根目錄 70 / 90 %;溫度 70 / 85 °C。
- 點主機名稱打開單台詳細頁;點 CPU、記憶體、根目錄、溫度的格子打開單台詳細頁的那張圖(帶入主機與目前的時間範圍)。
- 下方 k3s etcd 小表:每台 etcd server 一列,WAL fsync p99 超過 10 ms、backend commit p99 超過 25 ms 變紅。沒有 k3s 時顯示「無資料」。
- 版面以 1920×1080 為準:主表最多放約 12 台不出現捲軸,主表加 etcd 表剛好一個畫面。表格列高是固定的(Grafana 只有 sm / md / lg 三種,不會隨面板拉長),台數少時主表下方會留白;超過 12 台要調高 `overview.json` 主表的 `gridPos.h`。

**單台主機詳細**(`host`):上方選主機。

- 一排數字:狀態、開機時間、CPU 核心、記憶體總量、負載(1m)。
- 趨勢圖:CPU %、記憶體 %、根目錄 %、溫度(最高)、網路收 / 送;門檻畫成虛線。
- k3s etcd 一列:這台是 etcd server 才有資料。etcd 用 `host` label 對應主機,所以 `etcd.yml` 裡同一台機器的 `host` 要跟 `nodes.yml` 一樣。

**全螢幕看板**:網址加 `?kiosk&autofitpanels`,例如 `http://<NAS_IP>:3000/d/overview?kiosk&autofitpanels`。

- `kiosk`:隱藏左側選單與上方導覽列;按 `Esc` 離開。
- `autofitpanels`:依視窗高度縮放面板,不用捲動(下方會留約 100 px)。
- 兩個參數在 Grafana 13.2.7 實測有效(1920×1080、1366×768)。`autofitpanels` 只縮放面板的高度,表格列高不變。

dashboard 檔由 provisioning 管理(`provisioning/dashboards/files.yaml`):

- 改 `Container/monitor/grafana/dashboards/*.json` 後幾秒內自動重新載入,不用重新啟動(沒設 `updateIntervalSeconds` 時 Grafana 監看資料夾的變動)。
- 沒設 `allowUiUpdates`(預設 false):在網頁上改的內容不能存回,要改 repo 的 JSON 再上傳;想自己改著玩就另存成新的 dashboard。

## 移除

- client:`bash client/remove-node-exporter.sh --host <SSH_USER>@<IP>`(刪容器和映像檔),再從 `targets/nodes.yml` 拿掉。
- server:Container Station 停止並刪除 `monitor` 應用程式;File Station 刪除 `Container/monitor`;不要資料的話再刪共用資料夾 `monitor-data`。

## 還沒做

- NAS 本身的資源(QNAP 不適合跑 node_exporter,要用 SNMP,未查證)。
- GPU 主機:NVIDIA DCGM exporter(需要主機已有 NVIDIA container toolkit)。
- NAT 後面的機器:改成主動推送(Grafana Alloy / Prometheus agent 的 `remote_write`)。
- 警報(寄信)。
- client 的 TLS + 帳號密碼(見[安全](#安全9100-與-prometheus-沒有登入保護))。

## 檔案說明

| 檔案 | 用途 |
|---|---|
| `server/compose.yaml` | Container Station 用:Prometheus + Grafana、資料位置、保留規則、LDAP 參數 |
| `server/conf/prometheus/prometheus.yml` | 抓哪些東西、多久抓一次 |
| `server/conf/prometheus/targets/*.yml.example` | 機器清單範本(實際的 `nodes.yml`、`etcd.yml` 只放在 NAS) |
| `server/conf/grafana/ldap/ldap.toml` | LDAP 登入與群組對應角色 |
| `server/conf/grafana/provisioning/` | 自動設定資料來源與 dashboard;`plugins/`、`alerting/` 是空資料夾(`.gitkeep`),避免 Grafana 啟動時報找不到資料夾 |
| `server/conf/grafana/dashboards/overview.json` | 「所有主機總覽」:一台一列的狀態表 + k3s etcd 小表 |
| `server/conf/grafana/dashboards/host.json` | 「單台主機詳細」:選一台看趨勢圖 |
| `client/install-node-exporter.sh`、`remove-node-exporter.sh` | 在每台機器啟動 / 移除 node_exporter 容器 |
