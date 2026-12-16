# dhcp:實驗室網段的 DHCP 由 NAS 提供

NAS 上的 dnsmasq 容器提供 DHCP。`port=0` 關閉 DNS 服務，客戶端拿到的 DNS 維持原本設定。綁定沿用原本的 IP，不用改節點位址。

通用設定放在這個 git repo。真實資料放在**私有 repo(實驗室資源)**，不提交到公開 repo。本文只用文件範例網段 `192.0.2.0/24`:閘道與 DNS 為 `192.0.2.1`,NAS 為 `192.0.2.2`。

相關工作:[#72](../../issues/72)、[#70](../../issues/70)、[#71](../../issues/71)。

## 目錄

- [架構](#架構)
- [限制](#限制)
- [檔案說明](#檔案說明)
- [設定](#設定)
- [dhcp-authoritative](#dhcp-authoritative)
- [預先部署(不啟動)](#預先部署不啟動)
- [切換(cutover)](#切換cutover)
- [還原(rollback)](#還原rollback)
- [改綁定](#改綁定)
- [測試結果](#測試結果)
- [之後(第二台)](#之後第二台)

## 架構

```text
節點 ──DHCP(UDP 67)──> NAS:dnsmasq 容器(只發 IP)
節點 ──閘道、DNS──> 和現在一樣(由 site.conf 指定)
你的電腦 ──SSH / tar──> NAS:/share/Container/dhcp
私有 repo ──site.conf、hosts──> NAS:site/
```

## 限制

- NAS 停機時，新裝置與租約到期的裝置拿不到位址。24 小時租約可緩和短暫停機，不能取代備援。
- 沒有與第二台伺服器同步租約。
- Container Station 自己的 dhcpd 已在所有 IPv4 位址的 UDP 67 監聽，服務 docker0/lxcbr0/lxdbr0。dnsmasq 用 `bind-interfaces` 加 `interface=` 限定介面，可共存(已在 docker 實測，見[測試結果](#測試結果))。
- **NAS 本身必須使用固定 IP**。內建 DHCP Server 必須保持關閉。

## 檔案說明

| 檔案 | 是否提交 | 用途 |
|---|---|---|
| `Dockerfile` | 是 | Alpine 3.23.8、dnsmasq 2.91-r1 |
| `compose.yaml` | 是 | host 網路、NET_ADMIN、持久租約與紀錄輪替 |
| `dnsmasq.conf` | 是 | 通用設定，載入私人設定與綁定 |
| `site.conf.example`、`hosts.example` | 是 | 假資料，複製到私有 repo 後修改 |
| `dhcp-nas.sh` | 是 | 在你的電腦執行，透過 SSH 操作 NAS |
| `README.md` | 是 | 部署與切換流程 |
| `site/site.conf`、`site/hosts` | 否 | 私有 repo 的真實資料，由腳本複製到 NAS |
| `leases/dnsmasq.leases` | 否 | NAS 上的租約狀態，重新部署時保留 |

不要把真實資料複製進這個公開 repo。`site/` 和 `leases/` 是 NAS 部署目錄下的路徑。

## 設定

在私有 repo 的 DHCP 目錄準備 `site.conf` 與 `hosts`。從範例複製，換成現場資料。

`site.conf` 每行的意思:

| 設定 | 用途 |
|---|---|
| `interface=eth0` | 只服務實驗室網段所在介面，依 NAS 實際介面調整 |
| `dhcp-range=192.0.2.200,192.0.2.249,255.255.255.0,24h` | 動態配發範圍、子網路遮罩與 24 小時租約 |
| `dhcp-option=option:router,192.0.2.1` | 明確指定原本的閘道 |
| `dhcp-option=option:dns-server,192.0.2.1` | 明確指定原本的 DNS |
| `dhcp-authoritative` | 第一階段只有一台 DHCP 伺服器時保留，見[下節](#dhcp-authoritative) |

**閘道與 DNS 都要明確設定**。省略 router 時，dnsmasq 會把 NAS 本身公告成閘道；`port=0` 時若省略 dns-server，則完全不送 DNS 選項。

不開動態池，只讓預約 MAC 拿到位址:把 range 那行替換成:

```text
dhcp-range=192.0.2.0,static,255.255.255.0,24h
```

動態池不能包含任何預約位址。兩台 DHCP 伺服器同時執行時，動態池也不能互相重疊。

`hosts` 每台裝置一行，格式是 `MAC,IP,name`:

```text
02:00:00:00:00:21,192.0.2.21,node-01
02:00:00:00:00:22,192.0.2.22,node-02
```

名稱會透過 DHCP host-name 選項送給客戶端。只改 `hosts` 時，SIGHUP 就會重新讀取，不必重啟。SIGHUP 不會重新讀取 `site.conf`；修改它需要 `docker restart lab-dhcp`，腳本的 `reload` 會自動判斷。

通用 `dnsmasq.conf` 用 `port=0` 停用 DNS、`bind-interfaces` 綁定介面、`dhcp-leasefile` 儲存租約、`conf-file` 載入 `site.conf`、`dhcp-hostsfile` 載入 `hosts`，並用 `log-dhcp` 記錄 DHCP 事件。

## dhcp-authoritative

第一階段只有一台 DHCP 伺服器，**開啟** `dhcp-authoritative`。

沒有開的時候，dnsmasq 對「租約檔裡沒有紀錄」的續約(REQUEST)不回應。切換後，所有節點手上的租約都是路由器發的，NAS 的租約檔是空的，所以:

| 情況 | 開 authoritative | 不開 |
|---|---|---|
| 租約到 T2 改用廣播續約(rebinding) | NAS 直接 ACK,IP 不中斷 | NAS 不回應;等到租約到期，節點移除 IP 再重新要，拿回同一個 IP,中間約 0.2 秒沒有 IP |
| 節點重開機 / 網路重連(帶著舊 IP 要求) | 立刻 ACK(約 0.4 秒) | 不回應，節點逾時後重新要，約 2.4 秒 |

(實測，見[測試結果](#測試結果)。)

官方文件說只有確定是網段上唯一的 DHCP 伺服器時才開。開了以後，dnsmasq 會對它認為不對的要求回 NAK:

- 只有一台(第一階段):沒有其他伺服器的租約要保護，開。
- 兩台、**全部都是 MAC 綁定、綁定表相同**:兩台對同一台機器給的 IP 一樣，不會互相 NAK 掉對方的有效租約，開著影響不大。
- 兩台、**有動態池**:對方池裡發出的租約，這台會 NAK,用戶端被迫換 IP。這時要關掉，並接受上表「不開」那一欄的行為(只在切換或伺服器換手時發生一次)。

## 預先部署(不啟動)

在你的電腦進入本 repo 的 `dhcp/`。NAS 管理帳號屬於 `administrators`，該群組擁有 `/var/run/docker.sock`，不需要 sudo。

1. 複製通用設定與私人檔案、建置映像檔，再以一次性容器測試設定:
   ```sh
   bash dhcp-nas.sh stage --nas <NAS> --site <私有 repo 的 dhcp 目錄>
   ```
2. 檢查 NAS 狀態:
   ```sh
   bash dhcp-nas.sh check --nas <NAS>
   ```

`--nas` 可用 `user@host` 或 SSH config 名稱。NAS 目錄預設 `/share/Container/dhcp`，可用 `--dir <目錄>` 改；之後每次操作都要用相同目錄。腳本透過 `getcfg container-station Install_Path -f /etc/config/qpkg.conf` 找 Docker，不寫死磁碟區路徑。

`stage` 不建立或啟動服務容器。`check` 不改設定、不啟動服務；會執行一次性設定測試，逐項顯示 OK/WARN，結束狀態固定為 0。它檢查 NAS 的 DHCP 用戶端與內建伺服器、UDP 67、dhcpd/dnsmasq 程序、映像檔、容器狀態、設定與執行中的租約行數。UDP 67 的 WARN 要核對介面；Container Station 自己的 dhcpd 屬預期程序。預先部署時容器顯示 `not created` 也屬預期。

## 切換(cutover)

0. **前置完成**:在 NAS 網頁「控制台 → 網路與虛擬交換器 → 介面 → 編輯 → 固定 IP」設定原本的 NAS 位址。確認路由器介面能關閉實驗室網段(SDN)的 DHCP。`check` 應全數 OK(預期的程序、監聽與尚未建立容器的 WARN 已逐項確認)。`hosts` 要與路由器的預約清單一致。
1. **路由器先關閉實驗室網段的 DHCP**，或與步驟 2 同時切換。同時執行時，相同的預約綁定不影響位址；兩邊動態池不要同時啟用。若開著 NAS 動態池而路由器尚未停止，兩邊的池必須不重疊，也不能包含預約位址。
2. 啟動 NAS DHCP:
   ```sh
   bash dhcp-nas.sh start --nas <NAS>
   ```
   NAS 的 `[eth0] Use DHCP = TRUE` 時腳本會拒絕啟動。`--force` 可略過，但正常流程應先設好固定 IP。
3. 在 NAS 執行 `docker logs lab-dhcp`，確認有 DHCPDISCOVER/REQUEST 處理紀錄。NAS 的 Docker 不在 SSH PATH 時，先設定 `docker="$(getcfg container-station Install_Path -f /etc/config/qpkg.conf)/bin/docker"`，再用 `"$docker" logs lab-dhcp`。由一台節點的管理者執行 `sudo nmcli device reapply <iface>`，若未觸發續租則用 `sudo nmcli connection up <conn>` 強制重新連線。這會短暫重連，**不要同時操作所有 k3s server**。用 `nmcli -f DHCP4 dev show <iface>` 確認 `dhcp_server_identifier` 是 NAS IP、IP 與原本相同、閘道與 DNS 不變、租期為 86400 秒。
4. 沒有手動操作的節點會自己轉到 NAS,IP 不變:
   - 路由器發的租約是 24 小時。節點約 12 小時(T1)向路由器單播續約，路由器已關 DHCP 不會回應;約 20 小時(T2)改用廣播，NAS 回應(authoritative)。
   - 所以切換後約 8~20 小時內，所有節點會陸續轉到 NAS,期間 IP 一直有效。
   - 想立刻轉過去，就重連該節點的網路(第 3 步的方法)。

5. 觀察一天，確認 NAS 上 `/share/Container/dhcp/leases/dnsmasq.leases` 列出所有節點。

## 還原(rollback)

1. 停止 NAS 服務:
   ```sh
   bash dhcp-nas.sh stop --nas <NAS>
   ```
2. 重新開啟路由器實驗室網段的 DHCP。預約相同，客戶端保留原本 IP。
3. 確定不用後，再刪除 NAS 的 `/share/Container/dhcp` 與映像檔 `lab-dhcp:2.91-r1`。`stop` 只移除服務容器，不刪設定、租約或映像檔。

## 改綁定

1. 在私有 repo 編輯 `hosts`。
2. 更新並測試:
   ```sh
   bash dhcp-nas.sh reload --nas <NAS> --site <私有 repo 的 dhcp 目錄>
   ```

`reload` 只複製 `hosts` 與 `site.conf`。測試通過且容器正在執行時，只改 `hosts` 就送 SIGHUP；`site.conf` 內容改變則重啟容器。未執行時只更新設定，不啟動。測試失敗會停止操作，但 NAS 磁碟上的設定已更新；修正後再執行一次。既有租約的變更要等客戶端續租才生效。

## 測試結果

2026-12-16,在 docker 隔離網路(`--internal`,範例網段)實測。伺服器用本目錄的 `Dockerfile`(dnsmasq 2.91)與通用 `dnsmasq.conf`。用戶端:Ubuntu 26.04 容器裡的 NetworkManager(內建 DHCP 用戶端，和節點相同)、busybox udhcpc、ISC dhclient。

| 項目 | 結果 |
|---|---|
| `dnsmasq --test`(三種 site.conf:動態池、static、各自開關 authoritative) | 通過 |
| 綁定的 MAC | 拿到綁定的 IP;閘道、DNS 是 site.conf 指定的值;租期 86400;host-name 是 hosts 裡的名稱 |
| 未綁定的 MAC,有動態池 | 從池裡拿到 IP |
| 未綁定的 MAC,`static` | 拿不到 IP |
| 切換:用戶端先從 A 伺服器拿租約(120 秒),停掉 A、啟動這份設定 | 開 authoritative:T2 廣播續約時直接 ACK,IP 沒有被移除。不開：到期時 IP 被移除再拿回同一個，中間約 0.16 秒 |
| 切換後重連網路 | 開 authoritative 約 0.4 秒;不開約 2.4 秒;都是同一個 IP |
| 租約檔放在 bind mount 的 `leases/` | 正常寫入 |
| 在 hosts 加一台後送 SIGHUP | 不重啟就生效，新加的 MAC 拿到綁定的 IP |
| 和 ISC dhcpd 同一個網路命名空間(模擬 Container Station 在其他介面上的 dhcpd,兩者都在 `0.0.0.0:67`) | 兩邊都正常啟動，各自只回應自己的介面;單播續約由 dnsmasq 處理 |

## 之後(第二台)

同一套檔案可部署到第二台主機，見 [#71](../../issues/71)。兩台之間不同步租約，所以兩台都用 `static`(全部 MAC 綁定)、綁定表相同。要開動態池的話，兩台的池不能重疊，並關掉 `dhcp-authoritative`。取捨見 [dhcp-authoritative](#dhcp-authoritative)。
