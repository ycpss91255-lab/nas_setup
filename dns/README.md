# dns:實驗室的機器名稱解析

用機器名稱取代 IP,例如 `ssh <帳號>@node-01`。在 NAS 上用 CoreDNS 容器提供，實驗室名稱由自己回答，公司網域轉給公司側的 DNS,其他名稱轉給上游 DNS。

用容器的原因:QuTS hero 唯一能新增紀錄的 DNS 附在網域控制站裡，和 LDAP 伺服器不能同時開(見 #77)。[QNAP 的 FAQ](https://www.qnap.com/en/how-to/faq/con_show.php?cid=3506) 也是用 CoreDNS 容器。

## 目錄

- [檔案](#檔案)
- [限制](#限制)
- [一鍵部署](#一鍵部署)
- [在現行服務旁邊測試](#在現行服務旁邊測試)
- [部署(NAS 網頁)](#部署nas-網頁)
- [維護](#維護)
- [換上游 DNS](#換上游-dns)
- [恢復原狀](#恢復原狀)
- [還原](#還原)
- [實測(docker)](#實測docker)

## 檔案

| repo | NAS 的 `Container/dns/` | 內容 | 何時改 |
|---|---|---|---|
| `lab.hosts.example` | `lab.hosts` | 機器名稱與 IP,一行一台 | 新增、移除機器或換 IP |
| `Corefile.example` | `Corefile` | DNS 規則 | 換網段或閘道 |
| `reverse.db.example` | `reverse.db` | 反查區域的 SOA(沒有任何紀錄) | 換網段 |
| `deploy.sh` | 不用放 | 一鍵部署、預覽、檢查與移除 | 部署流程改變 |
| `deploy.conf.example` | 不用放 | 複製為私有的 `deploy.conf`，填入站點設定 | 網段、名稱或上游變動 |
| `compose.yaml` | 一鍵部署會放入，網頁部署時上傳 | 容器設定與版本 | 升級 |
| `images.lock` | 不用放 | 固定映像檔版本(名稱、registry digest、Image ID) | 升級 |
| `set-upstream.sh` | NAS 上任一管理員可讀的位置(不要放進 `Container/dns`) | 換上游 DNS 並重新啟動容器 | 上游 DNS 變了(例如換對外線路) |

`Corefile` 裡四個不明顯的設定:

- `ttl 60`:用戶端最多記住 60 秒。加上重讀檔案約 10 秒，改 IP 後最慢約 70 秒生效。預設是 3600 秒，換 IP 後用戶端可能用舊 IP 一小時。
- `rewrite … SERVFAIL NXDOMAIN`:查不存在的名稱時回「沒有這個名稱」。不加會回「伺服器故障」。
  - 代價:`lab.hosts` 讀不到時，也會回「沒有這個名稱」。所以**所有實驗室名稱都變成 `NXDOMAIN` 時，先檢查 `lab.hosts` 的權限**。
- `file /etc/coredns/reverse.db …`:反查 `lab.hosts` 沒有的 IP(例如 DHCP 動態範圍的機器)時，回帶 SOA 的「沒有這個名稱」。
  - `hosts` 反查不到時一定交給下一個外掛，沒有下一個就每次記一行 `[ERROR] … PTR: plugin/hosts: no next plugin found`。這些紀錄會經 log-forwarder 送到 Syslog,一台機器每分鐘就有好幾筆。
  - `reverse.db` 只有 SOA 和 NS,反查的名稱仍然只從 `lab.hosts` 來，加機器不用改它。
- `max_concurrent 1000`:閘道若把查詢轉回 NAS,一個查詢會在兩邊無限來回。這個上限讓它很快停下，實驗室名稱不受影響。

`Corefile` 有三段:實驗室名稱(`lab.internal` 與反查)、公司網域(範例是 `corp.example`,轉給公司側的 DNS)、其他名稱(`.`,轉給上游 DNS,可以多台)。上游 DNS 只出現在 `.` 那段的 `forward` 一行，換的時候用 [`set-upstream.sh`](#換上游-dns)。

這裡只有範例(`192.0.2.x`、`corp.example`)。真實的 `lab.hosts` 和 `Corefile`(公司網域名稱、公司 DNS、上游 DNS 的位址)放私有 repo,那份是正本。

## 限制

- **每台有名稱的機器都要用固定 IP,或在 DHCP 保留 IP**。NAS 內建的 DHCP 不會更新 DNS,IP 變了，名稱就會指錯。
- NAS 停機時，名稱解析會一起停，包含外部網站(見 #71)。這時要用 IP 連線，管理員手邊要有一份 NAS、閘道和節點的 IP。
- **閘道的上游 DNS 不能設成 NAS**,否則外部名稱全部查不到。
- NAS 自己和 NAS 上的容器不會自動用這個 DNS。要用實驗室名稱的容器(例如監控)，在它的 `compose.yaml` 指定 NAS 的 IP:

  ```yaml
  services:
    <服務>:
      dns:
        - <NAS_IP>
  ```

  `network_mode: host` 的容器也可以這樣設(電腦上的 docker 29 測過，NAS 上還沒測)。這個 DNS 停掉時，那個容器會連外部名稱都查不到。
- 反查只涵蓋一個 `/24` 網段。網段更大時，每個 `/24` 都要加一個 `….in-addr.arpa`。
- 用戶端的次要 DNS 要留空。填了不認得實驗室名稱的 DNS,結果會時好時壞。
- 能改 `lab.hosts` 的人，可以把名稱指到別的機器，所以資料夾只給管理員寫入。
- 只聽 `Corefile` 裡 `bind` 的位址。QuTS hero 自己的 dnsmasq 已經用了虛擬網路的 53 埠，不能聽全部位址。

## 一鍵部署

先固定 NAS 的 IPv4 位址，在 NAS 網頁建立 `Container` 共用資料夾，安裝 Container Station，確認部署帳號可寫入共用資料夾、執行 Docker 和 Compose v2。NAS 要有 `ip`、`netstat`、`dig`。從管理電腦部署還要有 Docker、可免互動登入的 SSH 金鑰，並先確認主機金鑰。腳本會檢查名為 `dns` 的容器和 `dns` 專案的所有容器，包含已停止的容器。若有容器由網頁管理，只能預覽與檢查。

在 repo 根目錄複製設定範例，編輯後再部署。

```bash
cp dns/deploy.conf.example dns/deploy.conf
```

每行寫 `KEY=VALUE`，不用引號。填入 `NAS_IP`、`DOMAIN`、`SUBNET`（例如 `192.0.2.0/24`）和 `UPSTREAM`（多台用空白隔開）。上游不能指回 NAS。公司網域需要同時填 `CORP_DOMAIN` 和 `CORP_DNS`，兩者留空會省略整段。可用 `HOSTS_FILE` 指定執行指令那台電腦上的主機清單，相對路徑從目前目錄算起。留空時只建立 `nas.<DOMAIN>`，可用 `NAS_NAME` 改名。`EXTERNAL_NAME` 預設為 `example.com`，請選預設上游能解析出 IPv4 位址的外部名稱。填入實驗室或公司網域本身或其子網域會回傳 2。

```bash
bash dns/deploy.sh plan --nas nas@192.0.2.2 --conf dns/deploy.conf
bash dns/deploy.sh here --nas nas@192.0.2.2 --conf dns/deploy.conf
bash dns/deploy.sh check --nas nas@192.0.2.2 --conf dns/deploy.conf
```

- `plan` 列出差異，不搬映像檔或修改服務。`here` 先預檢，再用 `tools/stage-image.sh` 搬固定版本的映像檔，透過 SSH 傳送腳本與產生的檔案。直接在 NAS 的 repo 執行時省略 `--nas`，缺映像檔會依 digest 拉取。
- 腳本在 `/share/Container/dns`（755）維護 `compose.yaml`，用專案名 `dns` 啟動。三個站點檔 `Corefile`、`lab.hosts`、`reverse.db` 權限為 644，讓 UID 65532 可讀。已有的內容預設保留。要套用新內容，在預覽和部署指令都加 `--replace`，替換前會在同目錄留下權限 600 的 `檔名.bak-deploy-時間-亂碼`。
- `check` 可單獨執行，從 NAS 現有檔案取出查詢目標。部署和檢查都會查第一筆正反解、隨機不存在的名稱與外部名稱。檢查有 `NG` 時回傳 1，參數或設定錯誤回傳 2。通過後先從其他機器查詢，再把 DHCP 的主要 DNS 和尾碼改成 NAS 位址與實驗室網域。

**還原與移除**

服務執行中需要更新時，先在 NAS 的本機回送位址用空閒高埠試跑 CoreDNS。正查、反查、NXDOMAIN 與外部查詢都通過才換檔。試跑失敗會保留原容器。首次部署直接啟動，失敗時移除本次容器並保留檔案供修正。

換檔後啟動或查詢失敗，腳本會還原舊檔、啟動舊版並重新驗證。若原本缺少 `compose.yaml`，會保留新放的版本。部署中斷時，先等 NAS 端結束，再重跑 `here`。有 `.deploy-pending` 時會沿用 `.deploy-old` 的原始快照並重建容器。部署或還原驗證通過後才清除兩者。還原驗證失敗時，請保留兩者並檢查服務和上游。

要從備份重建，將同一版的三個站點檔以原檔名放在同一目錄，用 `--from` 取代 `--conf`。若要指定外部查詢名稱，可加 `--external-name example.com`。

```bash
bash dns/deploy.sh here --nas nas@192.0.2.2 --from ./backup/dns --replace
```

要停用服務，**先將 DHCP 的 DNS 改回原位址，等用戶端更新後**再執行移除。移除會清除部署標記和快照，保留站點檔、`compose.yaml` 和替換前的備份。非互動執行移除要加 `-y`。

```bash
bash dns/deploy.sh remove --nas nas@192.0.2.2
```

2027-01-01 已在 NAS 上以[測試實例](#在現行服務旁邊測試)驗證部署、檢查、重跑、更新失敗、中斷還原和移除。還沒有用它接管現行的 DNS。用指令建立的專案能否在 Container Station 網頁編輯 YAML 也尚未確認。

## 在現行服務旁邊測試

四個動作都要一起指定 `--instance` 和 `--port`。名稱限 1 到 20 個小寫英文字母、數字或連字號，開頭不可用連字號。選擇 NAS 介面上 TCP 和 UDP 都未占用的埠（1024 到 65535），不用改 DHCP。

以下範例建立專案與容器 `dns-test-1`，限制為 0.5 顆 CPU 和 128 MiB 記憶體。假設設定檔中的 NAS 位址為 `192.0.2.2`，主機清單有 `nas.lab.example.com`。

```bash
bash dns/deploy.sh plan --nas nas@192.0.2.2 --instance test-1 --port 1053 --conf dns/deploy.conf
bash dns/deploy.sh here --nas nas@192.0.2.2 --instance test-1 --port 1053 --conf dns/deploy.conf
bash dns/deploy.sh check --nas nas@192.0.2.2 --instance test-1 --port 1053
dig +short @192.0.2.2 -p 1053 nas.lab.example.com
bash dns/deploy.sh remove --nas nas@192.0.2.2 --instance test-1 --port 1053
```

測試實例的 `Corefile` 不可自帶埠號，也不可啟用會另外監聽的外掛（`health`、`ready`、`prometheus`、`pprof`），部署時會拒絕。

移除後保留 `/share/Container/dns-test-1`。重用同名實例時，若要更新站點檔，在預覽與部署時加上 `--replace`。

## 部署(NAS 網頁)

先決條件:NAS 已經是固定 IP。

1. File Station:在 `Container` 建立 `dns` 資料夾，權限設成管理員可讀寫、其他人唯讀。容器用一般使用者(映像檔預設的 UID 65532)執行，**三個設定檔都要讓其他人可讀**。只改 `dns` 這個子資料夾，**不要放寬上層 `Container` 的權限**,裡面有其他服務的密碼和金鑰。`lab.hosts` 讀不到時沒有任何錯誤訊息：改了不生效，重新啟動後實驗室名稱全部查不到。
2. 放入 `Corefile`、`lab.hosts`、`reverse.db`(三個都要讓其他人可讀)。用範例的話要改:
   - `bind`:NAS 的 IP。三段都要改，漏一段容器會起不來。
   - `corp.example` 與它的 `forward`:公司網域和公司側 DNS 的 IP(沒有公司網域就整段刪掉)。
   - `.` 那段的 `forward`:上游 DNS 的 IP,可以多台(用空白隔開)。先確認上游的上游 DNS 不是 NAS。
   - `2.0.192.in-addr.arpa`:網段前三碼倒過來寫，例如 `192.0.2.x` 是 `2.0.192`。`Corefile` 兩處和 `reverse.db` 的 `$ORIGIN` 都要改。
   - `reverse.db` 的 `nas.lab.internal`:NAS 在 `lab.hosts` 的名稱。
3. **搬映像檔**:NAS 沒有外網也能部署。在管理電腦(repo 根目錄)執行:

   ```sh
   bash tools/stage-image.sh --nas <NAS 的 SSH 目標> dns/images.lock
   bash tools/check-images.sh --nas <NAS 的 SSH 目標> dns/images.lock
   ```

   - 第一行依 `images.lock` 的 digest 在管理電腦拉下映像檔，搬到 NAS,並確認 Image ID。NAS 上已經是正確版本就跳過。
   - 第二行只檢查，通過(結束代碼 0)才往下建立容器。
   - `compose.yaml` 只寫 `name:tag` 加 `pull_policy: never`,NAS 上沒有這個映像檔時不會去拉，直接失敗。版本由 `images.lock` 固定，做法見 [tools/](../tools/README.md#離線部署映像檔)。
4. Container Station → 應用程式 → 建立，名稱 `dns`,上傳 [`compose.yaml`](compose.yaml)。
5. 在別台機器確認，兩個都要有 IP。第一個換成 `lab.hosts` 裡一定存在的名稱:

   ```sh
   dig +short @<NAS_IP> nas.lab.internal
   dig +short @<NAS_IP> example.com
   ```

6. 通過後，才在 DHCP 伺服器把主要 DNS 設成 NAS 的 IP、DNS 尾碼設成 `lab.internal`。有尾碼才能只打 `node-01`。

實驗室名稱全部查不到、外部名稱正常:先看 `lab.hosts` 的權限，其他人要可讀。改好後約 10 秒恢復。

容器一直重新啟動時，看它的紀錄。`cannot assign requested address` 表示 `bind` 的 IP 不是 NAS 的 IP,或 NAS 還沒拿到這個 IP。後者等 IP 出現，容器會自己恢復。`permission denied` 或 `operation not permitted` 表示容器不能用 53 埠，確認 `compose.yaml` 的 `NET_BIND_SERVICE` 還在。

## 維護

**新增機器**

1. DHCP 伺服器：保留 IP(見 [`dhcp/`](../dhcp/))。機器自己設固定 IP 的話跳過。
2. File Station 用 Text Editor 開 `Container/dns/lab.hosts`,加一行 `IP 名稱.lab.internal`,存檔。約 10 秒後生效，不用重啟。
3. 把同一行補到私有 repo。

移除機器時，DHCP 保留、NAS 的 `lab.hosts`、私有 repo 三處都要刪。改 IP 或移除後，最慢約 70 秒後用戶端才會換(重讀檔案約 10 秒，加上用戶端記住的 60 秒)。

格式錯誤的那一行會被忽略，不影響其他行，紀錄裡也不會有警告，所以改完要用 `dig` 查一次。

**升級**:照 [tools/ 的升級映像檔](../tools/README.md#升級映像檔)產生新的 `images.lock`，`compose.yaml` 改成同一個版本，`test/compose.test.yaml` 的 `gateway`、`gateway2` 也要一起改。先跑 `bash test/in-docker.sh dns/test/run.sh`，通過後照部署第 3 步用 `tools/stage-image.sh` 搬映像檔、用 `tools/check-images.sh` 確認，再用新版 `compose.yaml` 在 Container Station 重建應用程式。

## 換上游 DNS

上游 DNS 只寫在 `Corefile` 的 `.` 區塊的 `forward` 一行。換對外線路等原因要換時，先把 [`set-upstream.sh`](set-upstream.sh) 放到 NAS(見[檔案](#檔案)),用 SSH 登入 NAS,在放腳本的資料夾執行(位址換成新的上游，多台用空白隔開):

```sh
sh set-upstream.sh --upstream "198.51.100.53 203.0.113.53" --dry-run
sh set-upstream.sh --upstream "198.51.100.53 203.0.113.53"
```

- 預設改 `/share/Container/dns/Corefile`、重新啟動 `dns` 容器(`--corefile`、`--container` 可以改)。實驗室名稱與公司網域的區塊不動。
- 改之前先把備份寫到暫存檔，寫完才改名為 `Corefile.bak-YYYYMMDD-HHMMSS-XXXXXX`（末六碼為英數字）。同一秒已有備份時會等到下一秒，讓檔名順序和建立順序一致。新檔整份寫好才換上去，權限不變。位址格式不對(含前導零)、`.` 區塊的 `forward` 不是剛好一行時停下，不改檔。上游已經是這個值時不改也不重啟。
- 重新啟動後確認容器在跑、沒有反覆重啟;不是的話會印出備份路徑並以錯誤結束。重新啟動期間(幾秒)所有名稱都查不到。
- 改完在別台機器 `dig +short @<NAS_IP> example.com` 確認，並把同樣的改動補到私有 repo 的 `Corefile`。

## 恢復原狀

在 NAS 上先看差異，再還原換上游前的整份 `Corefile`。

```sh
sh set-upstream.sh restore --dry-run
sh set-upstream.sh restore
```

每次只從符合上述命名格式的非空一般檔案中，取檔名排序最後一份，排除符號連結。手動備份請用其他檔名，例如 `Corefile.bak-manual`，避免被還原或刪除。還原時保留目前的檔案權限。重新啟動容器並確認成功後才刪除用掉的備份，可連續執行逐次退回。若重啟失敗，檔案已還原，備份仍保留，請排除問題後重跑 `restore`。沒有備份時結束碼為 1。換上游時有指定 `--corefile` 或 `--container` 就帶同樣的參數。加 `--no-restart` 會在寫回成功後刪除備份，需自行重新啟動容器。

## 還原

1. DHCP 伺服器：主要 DNS 改回閘道的 IP。用戶端要重新連線或等續租，才會換過去。
2. Container Station:停止或刪除應用程式 `dns`。

順序不能反，否則用戶端會查不到任何名稱。

## 實測(docker)

2026-12-21 在隔離的 docker 網路用 CoreDNS 1.15.0 模擬，**沒有在 NAS 上部署**。`compose.yaml` 的 `network_mode: host` 換成共用一個模擬 NAS 容器的網路，掛載路徑、容器名稱改成測試用的，其他設定不變。

| 項目 | 結果 |
|---|---|
| `bind` 的 IP 還沒出現 | 容器一直重新啟動，紀錄是 `cannot assign requested address`;IP 出現後約 3 秒自己恢復 |
| 正查、反查、TCP | 正確,TTL 60 |
| 不存在的名稱 | `NXDOMAIN` |
| 不存在的反查 | `NXDOMAIN`,帶 `reverse.db` 的 SOA,紀錄沒有錯誤(2026-12-23 加，之前每次記一行 `no next plugin found`) |
| 有名稱但沒有 IPv6(AAAA) | `NOERROR`,沒有答案 |
| 外部名稱(經閘道轉送) | 正常 |
| 用戶端有 DNS 尾碼，只打 `node-01` | 查得到 |
| `lab.hosts` 直接加一行、整個檔案換掉、CRLF 換行 | 都在 10 秒左右生效，不用重啟 |
| 改一台的 IP、刪掉一行 | 12 秒後查到新 IP、查不到刪掉的名稱 |
| 混入格式錯誤的行(IP 打錯、缺名稱) | 只有那幾行無效，其他行正常 |
| `lab.hosts` 權限改成 600 | 沿用舊內容，新的一行不生效;重新啟動後實驗室名稱全部查不到;改回 644 後恢復 |

不存在的名稱，比較過的寫法(都用 CoreDNS 1.15.0 實測):

| 寫法 | 正常時 | `lab.hosts` 在啟動時讀不到 |
|---|---|---|
| `rewrite`(採用) | 全部正確 | 實驗室名稱 `NXDOMAIN`,外部正常 |
| `hosts` 加 `fallthrough`,再用 `template` 回 `NXDOMAIN` | **存在的名稱也變成 `NXDOMAIN`**。`template` 固定比 `hosts` 先執行，和 `Corefile` 裡的順序無關 | 同左 |
| `hosts` 加 `fallthrough`,再用 `file` 接一個空的區域檔 | 正確，但多一個檔案要維護 | 實驗室名稱 `NXDOMAIN`,外部正常 |
| 用 `import` 把 `lab.hosts` 併入 `Corefile` | (和 `template` 一起測，沒有單獨測) | 紀錄有明確錯誤，但**容器起不來，外部名稱也全部查不到** |

轉送迴圈，閘道把查詢轉回 NAS 時查 3 個外部名稱:

| 設定 | 結果 |
|---|---|
| 沒有上限 | 逾時或 `SERVFAIL`,閘道收到數萬個查詢，CPU 約 100%、記憶體 460 MB |
| `max_concurrent 1000`(採用) | 立刻回 `REFUSED`,閘道收到 3000 個查詢，實驗室名稱正常 |
| `loop` 外掛 | 容器自己結束、一直重新啟動，實驗室名稱也查不到，所以不用 |

這些檢查可以重跑:`bash test/in-docker.sh dns/test/run.sh`(需要 docker,會建立 `192.0.2.0/24` 的測試網路，結束後自動刪除)。

還沒驗證:

- 在 NAS 上部署，包含 `network_mode: host` 和系統的 dnsmasq 同時使用 53 埠，以及一般使用者綁定 53 埠。docker 裡已用和主機相同的埠號限制(1024 以下要權限)測過可以綁定。
- Text Editor 存檔後的權限與是否生效。
- NAS 的 DHCP 發出 DNS 與 DNS 尾碼。
