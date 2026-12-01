# monitor:所有機器的資源監控(Prometheus + Grafana)

一個網址就能看到每台機器的 CPU、記憶體、磁碟、網路、溫度，和 k3s etcd 的延遲。每個人用自己的 LDAP 帳號登入。

> **狀態**:server 與 client 已在一台 PC + Raspberry Pi 上用 docker 測過(含 LDAP 登入，用測試 LDAP);NAS 上尚未部署。

```
[server] NAS 的 Container Station
         Grafana(網頁,:3000)── 查詢 ──> Prometheus(收集、保存 30 天)
                                              │ 每 15 秒主動去抓
[client] 每台機器                              ▼
         nas-node-exporter 容器(:9100)       k3s server 的 etcd(:2381)
```

- **全部用 docker**:client 只有一個容器和它的映像檔，不裝套件、不改系統設定。
- **Prometheus 主動去抓**:NAS 要連得到每台機器的 9100。在 NAT 後面、NAS 連不進去的機器抓不到(跟 k3s 的網段限制一樣)。
- Prometheus 沒有對外開埠(它沒有登入保護),只有 Grafana 能查。

## 誰能看

| LDAP 群組(可在 compose 改) | Grafana 角色 |
|---|---|
| `cluster-admins` | Admin(管理、改 dashboard) |
| `cluster-users` | Viewer(只能看) |
| 都不在 | 不能登入 |

- 第一次登入自動建立帳號;角色每次登入時依群組更新。
- 帳號從 LDAP 刪掉或移出群組，下次登入就被擋(已登入的工作階段到期前仍可用)。
- 內建的 `admin` 只留給管理用。

## 1. server(NAS 網頁)

1. **上傳設定**:File Station → `Container` → 建立資料夾 `monitor`,把 [`server/conf/`](server/conf/) **裡面的東西**上傳進去(`prometheus/`、`grafana/`)。
2. **列出要監控的機器**:在 `monitor/prometheus/targets/` 裡:
   - 把 `nodes.yml.example` 複製成 `nodes.yml`,每台填一筆 IP 和名稱。
   - 有 k3s 的話，把 `etcd.yml.example` 複製成 `etcd.yml`,填 k3s server 的 IP(k3s 要設 `etcd-expose-metrics: true`)。
   - 之後加減機器只要改這兩個檔，不用重新啟動。
3. **建立容器**:Container Station → 應用程式 → 建立，名稱 `monitor`,貼上 [`server/compose.yaml`](server/compose.yaml),改這些值:
   - `LDAP_HOST`:NAS 的 IP。
   - `LDAP_BASE_DN`:LDAP 的 base DN。
   - `LDAP_BIND_PW`:`scan_group` 的密碼。
   - 要用別的群組時改 `ADMIN_GROUP`、`VIEWER_GROUP`。
4. **第一次登入**:瀏覽器開 `http://<NAS_IP>:3000`,用 `admin` / `admin` 登入，Grafana 會要求立刻改密碼。
5. **語言**(選用):Administration → General → Default preferences → Language 選「中文(繁體)」。只影響 Grafana 介面，dashboard 內容不會翻譯。

## 2. client(你的電腦)

新節點用 `ldap/install-all.sh` 的話，第 5 步就會裝好，不用另外跑。已經設定好的機器單獨裝:

```sh
bash client/install-node-exporter.sh --host <SSH_USER>@<IP>[,<SSH_USER>@<IP>...]
```

- 能用 SSH key 登入就直接用，不行才問密碼;sudo 用同一個密碼。
- 目標機器要有 docker;登入帳號要能用 docker(docker 群組,或能 sudo)。
- 確認之前不會改任何機器(加 `-y` 跳過確認)。
- 重跑不會重複安裝;換版本後重跑會換掉舊容器。
- 9100 會開在這台的所有網卡上(內容只有效能數字，沒有登入保護),只在內網使用。
- 裝完到 NAS 的 `targets/nodes.yml` 加上這台。

在機器上直接執行:`bash install-node-exporter.sh here`;只看狀態:`bash install-node-exporter.sh check`。

## 給兩個(以上)server 看

client 不用改。Prometheus 是主動去抓的，同一台的 `:9100` 可以同時被很多個 Prometheus 抓:另一個 server 照第 1 節再架一份，在它的 `targets/nodes.yml` 也列上這些機器就好。條件是每個 server 都連得到這些機器的 9100。

## 畫面

- **所有主機總覽**:每台一列(狀態、CPU、記憶體、磁碟、負載、溫度、開機時間)+ 各台疊在一起的曲線 + etcd fsync / commit p99。
- 單台的詳細資料：在 Grafana 匯入社群 dashboard **1860**(Node Exporter Full):Dashboards → New → Import → 輸入 `1860` → 選 Prometheus。

## 移除

- client:`bash client/remove-node-exporter.sh --host <SSH_USER>@<IP>`(刪容器和映像檔),再從 `targets/nodes.yml` 拿掉。
- server:Container Station 停止並刪除 `monitor` 應用程式(連同資料卷),File Station 刪除 `Container/monitor`。

## 還沒做

- NAS 本身的資源(QNAP 不適合跑 node_exporter,要用 SNMP,未查證)。
- GPU 主機:NVIDIA DCGM exporter(需要主機已有 NVIDIA container toolkit)。
- NAT 後面的機器：改成主動推送(Grafana Alloy / Prometheus agent 的 `remote_write`)。
- 警報(寄信)。

## 檔案說明

| 檔案 | 用途 |
|---|---|
| `server/compose.yaml` | Container Station 用：Prometheus + Grafana |
| `server/conf/prometheus/prometheus.yml` | 抓哪些東西、多久抓一次 |
| `server/conf/prometheus/targets/*.yml.example` | 機器清單範本(實際的 `nodes.yml`、`etcd.yml` 只放在 NAS) |
| `server/conf/grafana/ldap/ldap.toml` | LDAP 登入與群組對應角色 |
| `server/conf/grafana/provisioning/` | 自動設定資料來源與 dashboard |
| `server/conf/grafana/dashboards/overview.json` | 「所有主機總覽」 |
| `client/install-node-exporter.sh`、`remove-node-exporter.sh` | 在每台機器啟動 / 移除 node_exporter 容器 |
