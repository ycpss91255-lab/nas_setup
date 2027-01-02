# monitor:所有機器的資源監控(Zabbix)

每台機器跑一個 node-exporter 容器,NAS 上的 Zabbix 定時去抓 CPU、記憶體、磁碟、網路等數據。每個人用自己的 LDAP 帳號登入網頁,只看得到自己有權登入的機器。

- **server(NAS 上的 Zabbix)**:部署、權限、畫面、資料保留都在 [`zabbix/README.md`](zabbix/README.md)。
- **client(每台機器)**:這份文件。

## 大綱

- [架構](#架構)
- [client:每台機器的 node-exporter](#client每台機器的-node-exporter)
- [GPU](#gpu)
- [加減機器](#加減機器)
- [安全:9100 只給內網使用](#安全9100-只給內網使用)
- [移除](#移除)
- [還沒做](#還沒做)
- [檔案說明](#檔案說明)

## 架構

```
[server] NAS 的 Container Station 應用程式 zabbix
         zabbix-web(網頁、LDAP 登入) ─────── zabbix-server ── 每分鐘 HTTP 抓 ──┐
                                                                                 ▼
[client] 每台機器                                              nas-node-exporter 容器(:9100/metrics)
```

| 元件 | 角色 | 在哪裡 |
|---|---|---|
| node_exporter | 回答「這台現在的狀態」,不存資料 | 每台機器,一個容器 |
| GPU exporter | 回答「這台 GPU 現在的狀態」,不存資料 | 有 NVIDIA GPU 的機器,一個 systemd 服務(見 [GPU](#gpu)) |
| Zabbix | 定時去每台抓資料、保存、網頁與權限 | NAS,應用程式 `zabbix`,網頁 8081 只聽 NAS 本機 |
| HTTPS 入口 | 用自己的 IP 提供不帶 port 的 HTTPS 網址 | NAS,容器 `zabbix-https*`,見 [`zabbix-https/README.md`](zabbix-https/README.md) |

- **node-exporter 用 docker**:client 只有一個容器和它的映像檔,不裝套件、不改系統設定。
- **GPU exporter 用 systemd**:容器要讀 GPU 得先裝 NVIDIA container toolkit(Jetson 還要掛 jtop 的 socket),所以改成固定版本的檔案加 systemd 服務,用非 root 的系統帳號跑。
- **Zabbix 主動去抓**:用官方範本「Linux by Prom」(HTTP agent)讀 node-exporter 的數據,節點不用裝 Zabbix agent。NAS 要連得到每台機器的 9100;在 NAT 後面、NAS 連不進去的機器抓不到。

## client:每台機器的 node-exporter

新節點使用 [`onboard/new-host.sh`](../onboard/README.md#一個指令上線) 時，`monitor` 步驟會安裝 node-exporter，跳過該步驟的類別除外。既有主機可單獨安裝。

```sh
bash client/install-node-exporter.sh --host <SSH_USER>@<IP>[,<SSH_USER>@<IP>...]
```

- 能用 SSH key 登入就直接用,不行才問密碼;sudo 用同一個密碼。
- 目標機器要有 docker;登入帳號要能用 rootful docker(本機 docker 群組或能 sudo)。腳本固定用 `DOCKER_HOST=unix:///var/run/docker.sock`,所以 LDAP 帳號登入時不會裝進自己的 rootless daemon。
- 確認之前不會改任何機器(加 `-y` 跳過確認)。
- 重跑不會重複安裝;換版本後重跑會換掉舊容器。
- 容器用主機的 UTS namespace(`--uts=host`),主機改名後 Zabbix 的「System name」直接跟著變。沒有 `--uts=host` 的舊容器(`docker inspect -f '{{.HostConfig.UTSMode}}' nas-node-exporter` 是空的)hostname 停在建立當時，重跑腳本會換掉。
- 不查詢 NFS 掛載(`/mnt/nas/*`):NAS 停機時查詢會卡住。NAS 的容量在 NAS 上看,不由節點回報。之前裝的節點重跑腳本就會換成新設定。
  - 腳本的 `FS_EXCLUDE` 是 v1.13.1 的預設值加上 `nfs`、`nfs4`,會取代預設值。換版本時用 `--help` 對照新的預設值一起更新。
- 要讀主機上的自訂指標檔(textfile collector,`*.prom`)時加 `--textfile-dir <主機上的絕對路徑>`(或環境變數 `NODE_EXPORTER_TEXTFILE_DIR`),容器以 `--collector.textfile.directory=/host<路徑>` 啟動。
  - 重跑沒給這個參數時，沿用現有容器的 textfile 目錄，不會被拿掉。
  - 要拿掉:`remove-node-exporter.sh` 後再裝一次。
- 版本、埠在 `client/install-node-exporter.sh` 開頭;實際跑的版本看每台的 `docker inspect nas-node-exporter`。
- 裝完照[加減機器](#加減機器)把這台加進 Zabbix。

在機器上直接執行:`bash install-node-exporter.sh here`;只看狀態:`bash install-node-exporter.sh check`。

直接用 `install-node-exporter.sh --host` 或 `ldap/install-all.sh` 時，目標機器仍依 tag 自行拉取映像檔。

### 升級 node-exporter

1. 用 `docker buildx imagetools inspect prom/node-exporter:<新版>` 查出 `linux/amd64` 和 `linux/arm64` 各自的 manifest digest。
2. 在儲存庫根目錄，將 `<架構>` 分別換成 `amd64`、`arm64`，填入對應的 digest，產生兩個 lock 檔。指令失敗時會留下空檔，用 `git checkout` 還原後重做。

   ```bash
   bash tools/stage-image.sh lock --platform linux/<架構> prom/node-exporter:<新版>@sha256:<摘要> > monitor/client/images-<架構>.lock
   ```

3. 將 `client/install-node-exporter.sh` 的 `IMAGE` 改成相同的 `prom/node-exporter:<新版>`。

## GPU

有 NVIDIA GPU 的機器另外裝一個 GPU exporter,Zabbix 用同樣的 HTTP agent 方式抓 GPU 使用率、記憶體、溫度、功耗。

| 種類(`gpu` 標籤) | 機器 | exporter | 埠 |
|---|---|---|---|
| `nvidia` | x86 / arm64 + NVIDIA 獨立顯卡(要有驅動) | [utkuozdemir/nvidia_gpu_exporter](https://github.com/utkuozdemir/nvidia_gpu_exporter) v2.2.0,單一執行檔,直接讀驅動的 NVML | 9835 |
| `jetson` | NVIDIA Jetson(L4T,JetPack 6) | [pgodlews/jetson-orin-exporter](https://github.com/pgodlews/jetson-orin-exporter)(固定 commit `e87c7c8`),讀 jetson-stats 的 jtop 服務,加上 `prometheus_client` 0.26.0 | 9101 |

### 安裝

```sh
bash client/install-gpu-exporter.sh --host <SSH_USER>@<IP>[,<SSH_USER>@<IP>...]
```

- 自動判斷種類:有 `/etc/nv_tegra_release` 是 `jetson`,否則有 NVIDIA 驅動是 `nvidia`;沒有 GPU 的機器會跳過。
- 在你的電腦下載檔案、比對腳本裡固定的 sha256,再傳到目標機器(目標機器不用連外網、不用 curl),目標機器上會再比對一次。
- 需要 sudo(建立系統服務);登入方式、確認、`-y` 同 node-exporter。
- 會建立:
  - 系統帳號 `nas-gpu-exporter`(uid/gid 在系統範圍 100–999,不能登入、沒有密碼,服務用這個帳號跑,不是 root。裝過 LDAP 的機器 `UID_MIN` 是 5000,不指定範圍時 `useradd --system` 會配到 4999,落在 `ldap/fix-local-uid.sh` 的撞號範圍，所以腳本固定範圍;舊版裝出 ≥ 1000 的帳號，重跑安裝會重建;Jetson 另外以 `SupplementaryGroups=jtop` 讀 jtop 的 socket,不改帳號的群組)。
  - `/usr/local/lib/nas-gpu-exporter/`(執行檔或 Python 檔)。
  - systemd 服務 `nas-gpu-exporter`(開機自動啟動,唯讀檔案系統等基本限制)。
- 不裝套件、不動驅動與 jetson-stats。Jetson 要已經裝好 jetson-stats 且 `jtop` 服務在跑。
- 重跑不會重複安裝(檔案和 unit 一樣就不重啟);換版本改腳本開頭的版本與 sha256 再重跑。
- 在機器上直接執行:`sudo bash install-gpu-exporter.sh here`(從網路下載,一樣比對 sha256);只看狀態:`bash install-gpu-exporter.sh check`。
- 驗證:`curl http://<IP>:9835/metrics`(nvidia)或 `:9101`(jetson)。

### 加進 Zabbix

在 NAS 的 `nodes.yml` 那台的 `labels` 加 `gpu`,再重跑 `zabbix-setup`:

```yaml
- targets: ['<IP>:9100']
  labels: {host: <主機名稱>, gpu: nvidia}
```

- `gpu`:`nvidia`、`nvidia-unified` 或 `jetson`。`nvidia-unified` 給 CPU 與 GPU 共用記憶體的 NVIDIA 機型(例如 DGX Spark),這類機型的 `nvidia-smi` 記憶體欄是 `Not Supported`([NVIDIA 說明](https://docs.nvidia.com/dgx/dgx-spark/known-issues.html))。沒有這個標籤就不監控 GPU;拿掉標籤重跑會解除範本並刪掉 GPU 的 item 與歷史資料。
- `gpu_port`:exporter 不在預設埠時才加,例如 `{host: <主機名稱>, gpu: nvidia, gpu_port: '9935'}`。
- 主機會多連結一個範本:`GPU NVIDIA by Prom`、`GPU NVIDIA unified memory by Prom` 或 `GPU Jetson by Prom`(由 `zabbix-setup` 建立,見 [`zabbix/README.md`](zabbix/README.md) 的「GPU 範本」)。
- 總覽儀表板多一欄 `GPU %`,沒有 GPU 的主機那一欄是空的。

### 為什麼選這兩個

- **x86**:nvidia_gpu_exporter 是單一執行檔、有在維護、release 附 checksums,2.x 起直接讀 NVML(不用 `nvidia-smi`),一般帳號就能讀(`/dev/nvidia*` 預設所有人可讀寫)。NVIDIA 官方的 DCGM exporter 要另外裝 DCGM 或 NVIDIA container toolkit,主要針對資料中心 GPU,對工作站顯卡太重。
- **Jetson**:Jetson 沒有完整的 NVML,`nvidia-smi` 的使用率、溫度、功耗都是 `N/A`,所以要用 jtop。比較過的 exporter:
  - pgodlews/jetson-orin-exporter:採用。單一 Python 檔、MIT、2026 年仍在更新、有功耗,只需要連 jtop 的 socket,不用 root。沒有 release,所以固定 commit 並比對檔案的 sha256。實測可配合 jetson-stats 7.2.1(上游測的是 4.3.2)。
  - laminair/jetson_stats_node_exporter:要求 jetson-stats 4.3.2、沒有功耗、預設埠 9100 和 node-exporter 撞、範例用 root 跑。
  - GDWR/jetson_exporter:解析 tegrastats,2025-04 之後沒有更新,release 沒有 checksum。
- 官方 Zabbix 範本只有 `Nvidia by Zabbix agent 2`,要在每台裝 Zabbix agent 2,跟這裡「只用 HTTP agent 抓 exporter」的做法不合,所以由 `zabbix-setup` 建自訂範本。

### 共享記憶體機型的數字怎麼看

Jetson 和 `nvidia-unified` 機型:

- **記憶體**:GPU 和 CPU 共用同一塊記憶體,沒有獨立顯存。`GPU memory used / total` 是整台的 RAM 用量與總量(含 CPU 程式),`GPU memory type` 顯示 `shared`(獨立顯卡是 `dedicated`)。
- DGX Spark 這類機型的 exporter 安裝方式和獨立顯卡相同(`nvidia`),只有 `nodes.yml` 的標籤要填 `nvidia-unified`。
- **使用率**:`GPU utilization` 是取樣期間 GPU 有在運算的時間比例,和記憶體用量無關,所以可能使用率 100% 而記憶體很空。

Jetson 另外:

- **溫度**:`gpu` 溫區在 GPU 閒置斷電(railgate)時會消失,所以取 `gpu` 與 `tj`(晶片最高溫)兩者的最大值。
- **功耗**:板子的總功耗(jtop 的 `tot`),不是單獨 GPU;GPU 自己沒有獨立的電源量測,各電源軌(例如 `VDD_GPU_SOC`)在 exporter 的 `jetson_power_rail_watts`。

### 移除

`bash client/remove-gpu-exporter.sh --host <SSH_USER>@<IP>`(會用 `ssh -t` 問 sudo 密碼):停止並刪除服務、`/usr/local/lib/nas-gpu-exporter/`、系統帳號。之後拿掉 `nodes.yml` 的 `gpu` 標籤並重跑 `zabbix-setup`。

## 加減機器

機器清單是 NAS 上的 `Container/monitor/zabbix/nodes.yml`,格式見 [`zabbix/README.md`](zabbix/README.md) 的部署第 4 步。

- 加機器:在 `nodes.yml` 加一筆,再重跑 `zabbix-setup` 容器(Container Station → 容器 → `zabbix-setup` 的齒輪 → 啟動)。改 `nodes.yml` 不會自動生效。
- 拿掉機器:從 `nodes.yml` 刪掉那筆後,Zabbix 裡的主機**不會自動刪除**,要在網頁刪(見 [`zabbix/README.md`](zabbix/README.md) 的「加減機器、改權限」)。
- 誰看得到新機器,依 NAS 上私有檔 `access` 的主機正規式決定(見 [`zabbix/README.md`](zabbix/README.md) 的「誰能看」)。

## 安全:9100 只給內網使用

- **9100 是什麼**:node_exporter 開的 HTTP 埠。Zabbix 每分鐘來 `http://<這台>:9100/metrics` 拿一份文字格式(Prometheus 格式)的數據。
- **只在內網使用,不要對外開放**。GPU exporter 的 9835 / 9101 也一樣。內容是 CPU、記憶體、磁碟、網路、GPU 等數據,沒有密碼或檔案內容。
- **要再收緊**:client 開 TLS + 帳號密碼(`--web.config.file`),或只聽特定網卡;主機防火牆只讓 NAS 連 9100(這要改主機設定)。

## 移除

- client:`bash client/remove-node-exporter.sh --host <SSH_USER>@<IP>`(刪容器和映像檔),再照[加減機器](#加減機器)從 Zabbix 拿掉。
- GPU exporter:見 [GPU](#gpu) 的「移除」。
- server:見 [`zabbix/README.md`](zabbix/README.md) 的「移除」。

## 還沒做

- NAS 本身的資源(QNAP 不適合跑 node_exporter,要用 SNMP,未查證)。
- NAT 後面、NAS 連不進去的機器。

## 檔案說明

| 檔案 | 用途 |
|---|---|
| `client/install-node-exporter.sh`、`remove-node-exporter.sh` | 在每台機器啟動 / 移除 node_exporter 容器 |
| `client/install-gpu-exporter.sh`、`remove-gpu-exporter.sh` | 在有 NVIDIA GPU 的機器安裝 / 移除 GPU exporter(systemd 服務) |
| `zabbix/` | NAS 上的 Zabbix:compose、設定腳本、範例檔,說明見 [`zabbix/README.md`](zabbix/README.md) |
| `zabbix-https/` | 不帶 port 的 HTTPS 入口:compose、部署腳本、憑證自動換發，說明見 [`zabbix-https/README.md`](zabbix-https/README.md) |
