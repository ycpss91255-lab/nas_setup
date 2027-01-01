# zabbix-https:Zabbix 不帶 port 的 HTTPS 入口

在 NAS 上多開一組容器，用自己的實驗室 IP 提供 `https://<Zabbix 名稱>`。原本的 Zabbix 應用程式不用改。

## 目錄

- [為什麼要有自己的 IP](#為什麼要有自己的-ip)
- [組成](#組成)
- [安裝](#安裝)
- [移除](#移除)
- [憑證](#憑證)
- [紀錄與監控](#紀錄與監控)
- [關掉舊網址](#關掉舊網址)
- [升級](#升級)
- [限制](#限制)
- [測試](#測試)

## 為什麼要有自己的 IP

NAS 的管理網頁占用所有 IP 的 443。替 NAS 加第二個 IP、把容器的 443 開在上面，也會因為 port 已被占用而失敗(已在測試環境確認)。所以用 docker 的 macvlan 讓容器直接有一個實驗室 IP。

## 組成

三個容器都用原本 Zabbix 網頁的映像檔，不用另外下載。

| 容器 | 做什麼 | 網路 |
|---|---|---|
| `zabbix-https` | HTTPS 代理。`http` 自動轉到 `https` | 實驗室 IP、Zabbix 內部網路 |
| `zabbix-https-frontend` | 第二個 Zabbix 網頁，共用原本的資料庫 | Zabbix 內部網路 |
| `zabbix-https-cert` | 簽發與換發憑證 | 沒有網路 |

- 要有第二個 Zabbix 網頁，是因為原本的網頁沒有設定信任代理，登入紀錄會變成代理的 IP。改它要動原本的應用程式。
- `zabbix-setup`、`zabbix-alert`、`zabbix-provision` 照舊連原本的網頁。

## 安裝

在管理電腦執行。NAS 的 SSH 帳號要能用 docker、讀得到 CA。不用 sudo。

1. 選一個 DHCP 動態範圍以外、沒人用的 IP。
2. 複製 `site.conf.example` 成 `site.conf`，填入設定:

   | 設定 | 內容 |
   |---|---|
   | `NAS_SSH` | NAS 的 SSH 目標 |
   | `SITE_NAME` | 完整名稱，例如 `zabbix.example.test` |
   | `SITE_IP` | 選好的 IP |
   | `LAN_SUBNET`、`LAN_PARENT` | 實驗室網段、NAS 接實驗室的介面 |
   | `CA_DIR` | NAS 上放 `ca.key`、`ca.pem` 的資料夾(`ldap/make-ldap-ca.sh` 產生的那一組) |
   | `CA_FILE` | 管理電腦上的 `ca.pem`，用來檢查新網址 |

3. 先看會做什麼:

   ```bash
   bash monitor/zabbix-https/deploy.sh install --config monitor/zabbix-https/site.conf --dry-run
   ```

   會印出網卡號碼(MAC)，下一步要用。

4. 登記 IP 與名稱。這會在 NAS 的 DHCP 加一筆保留，並在 DNS 加上名稱。這不是一台主機，設定檔裡的 `HOSTS_LIST` 要留空:

   ```bash
   bash network/add-host.sh add <短名稱> <上一步的 MAC> --ip <IP> --config <設定檔>
   ```

5. `LDAP_HOST` 用實驗室名稱，而且 `zabbix` 的 `web` 有另外加 `dns` 時，這裡 `compose.yaml` 的 `frontend` 也要加一樣的 `dns`,不然 LDAP 帳號登不進去。

6. 安裝:

   ```bash
   bash monitor/zabbix-https/deploy.sh install --config monitor/zabbix-https/site.conf
   ```

- IP 有人用、映像檔不對、讀不到 CA、NAS 上已有同名資料夾但沒有容器時會停下，不改 NAS。
- 第一次安裝失敗會自動移除這次新增的東西。
- 重跑是安全的：設定沒變就不重建容器;上次更新到一半失敗時，重跑會重新套用。

檢查新網址，再用 LDAP 帳號登入一次(`check` 只檢查憑證和登入頁):

```bash
bash monitor/zabbix-https/deploy.sh check --config monitor/zabbix-https/site.conf
```

## 移除

```bash
bash monitor/zabbix-https/deploy.sh remove --config monitor/zabbix-https/site.conf
bash network/add-host.sh remove <短名稱> --config <設定檔>
```

原本的 Zabbix 不受影響，但是沒有這個入口就打不開網頁。要暫時開回 HTTP,見[關掉舊網址](#關掉舊網址)。

## 憑證

- 用現有的實驗室 CA 簽發，只含這個名稱，效期 397 天(CA 剩餘時間不夠時縮短，不會比 CA 晚到期)。
- 每 12 小時檢查一次，剩不到 90 天自動換發，代理在 1 分鐘內載入，不用手動處理。
- CA 私鑰留在原本的資料夾，只用唯讀方式掛進沒有網路的 `zabbix-https-cert`。
- 網站私鑰在 `certs/site.pem`，權限 600。
- CA 剩不到 100 天時不再簽發，紀錄會有 `ERROR`。CA 到期前 180 天 Zabbix 會先提醒。換 CA 後重跑 `install`，會自動改用新 CA 簽發。
- 電腦沒有匯入實驗室 CA 時，瀏覽器會顯示警告。用 `ldap/trust-lab-ca-browser.sh` 匯入一次就好，見 [ldap/README.md](../../ldap/README.md)。

## 紀錄與監控

- **紀錄**：容器的輸出由 [log-forwarder](../../log-forwarder/README.md) 送到 NAS Syslog,最高只到 Warning,不會寄信。轉送名單要有 `zabbix-https`,舊版的 log-forwarder 要重新部署一次。
- **監控**：在 `alert.env` 加 `CERT_SITES=<Zabbix 名稱>`(見 [zabbix/README.md](../zabbix/README.md#告警與服務檢查zabbix-alert)),檢查憑證到期、驗證結果，以及連續 3 小時連不上。

## 關掉舊網址

`monitor/zabbix/compose.yaml` 的網頁埠已經只聽 NAS 本機(`"127.0.0.1:8081:8080"`)。以前部署、還是 `"8081:8080"` 的應用程式，確認新網址能登入後，在 Container Station 編輯 `zabbix`,改成這個值再按更新。

- 更新會重建整個應用程式的容器，監控會中斷，實測 15 秒，歷史資料會保留。
- 要退回就改回 `"8081:8080"`,再按更新。

## 升級

Zabbix 升級時，這裡的映像檔要和原本的網頁同一版：先更新 `compose.yaml` 與 `images.lock`，原本的 Zabbix 升級完再跑一次 `install`。

## 限制

- NAS 本身連不到這個 IP,這是 macvlan 的限制。NAS 上接 Zabbix 內部網路的容器用名稱連得到。
- 因此 Zabbix 的檢查走內部網路，不會發現「只有實驗室 IP 不通」的情況。用 `deploy.sh check` 從電腦確認。
- `zabbix-https-frontend` 信任 Zabbix 內部網路送來的來源 IP。能從那個網路直接連它的只有 Zabbix 自己的容器，不要把其他服務接進去，否則登入紀錄的 IP 可以造假。
- 只確認過同一個網段的電腦連得到。沒有設定這個網路的閘道，其他網段不保證能連。
- NAS 重開機時，如果 `CA_DIR` 比容器晚出現，`zabbix-https-cert` 不會自己重試，網站照常但不會換發。重開機後用 `docker ps` 看三個容器都在，少了就重跑 `install`。憑證剩不到 60 天時 Zabbix 也會提醒。
- 依賴原本 Zabbix 的資料庫與網路。原本的應用程式停掉時，這裡也不能用。
- 移除原本的 Zabbix 應用程式之前，要先移除這裡，否則內部網路刪不掉。

## 測試

- `test/run.sh monitor/test/zabbix-https-site.bats`：憑證簽發、換發、失敗保留舊憑證，以及部署腳本的檢查與自動移除。CI 會跑。
- `bash monitor/test/zabbix-https-site.sh`：在容器裡模擬一台 NAS,跑真的 Zabbix,確認登入、來源 IP、換發、重啟與移除。要能執行 `--privileged` 容器，CI 不跑。
