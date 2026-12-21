# dns:實驗室的機器名稱解析

用機器名稱取代 IP,例如 `ssh <帳號>@node-01`。在 NAS 上用 CoreDNS 容器提供，實驗室名稱由自己回答，其他名稱轉給閘道。

用容器的原因:QuTS hero 唯一能新增紀錄的 DNS 附在網域控制站裡，和 LDAP 伺服器不能同時開(見 #77)。[QNAP 的 FAQ](https://www.qnap.com/en/how-to/faq/con_show.php?cid=3506) 也是用 CoreDNS 容器。

## 目錄

- [檔案](#檔案)
- [限制](#限制)
- [部署(NAS 網頁)](#部署nas-網頁)
- [維護](#維護)
- [還原](#還原)
- [實測(docker)](#實測docker)

## 檔案

| repo | NAS 的 `Container/dns/` | 內容 | 何時改 |
|---|---|---|---|
| `lab.hosts.example` | `lab.hosts` | 機器名稱與 IP,一行一台 | 新增、移除機器或換 IP |
| `Corefile.example` | `Corefile` | DNS 規則 | 換網段或閘道 |
| `compose.yaml` | 不用放，建立應用程式時上傳 | 容器設定與版本 | 升級 |

`Corefile` 裡兩個不明顯的設定:

- `ttl 60`:用戶端最多記住 60 秒。預設是 3600 秒，換 IP 後用戶端可能用舊 IP 一小時。
- `rewrite … SERVFAIL NXDOMAIN`:查不存在的名稱時回「沒有這個名稱」。不加會回「伺服器故障」。

這裡只有範例(`192.0.2.x`)。真實的 `lab.hosts` 和 `Corefile` 放私有 repo,那份是正本。

## 限制

- **每台有名稱的機器都要在 DHCP 綁定 IP**。NAS 內建的 DHCP 不會更新 DNS,IP 變了，名稱就會指錯。
- NAS 停機時，名稱解析會一起停，包含外部網站(見 #71)。
- 用戶端的次要 DNS 要留空。填了不認得實驗室名稱的 DNS,結果會時好時壞。
- 能改 `lab.hosts` 的人，可以把名稱指到別的機器，所以資料夾只給管理員寫入。
- 只聽 `Corefile` 裡 `bind` 的位址。QuTS hero 自己的 dnsmasq 已經用了虛擬網路的 53 埠，不能聽全部位址。

## 部署(NAS 網頁)

先決條件:NAS 已經是固定 IP。

1. File Station:在 `Container` 建立 `dns` 資料夾，權限設成管理員可讀寫、其他人唯讀。容器用一般使用者執行，**兩個檔案都要讓其他人可讀**。`lab.hosts` 讀不到時沒有任何錯誤訊息：改了不生效，重新啟動後實驗室名稱全部查不到。
2. 放入 `Corefile` 和 `lab.hosts`。用範例的話要改:
   - `bind`:NAS 的 IP。兩段都要改。
   - `forward`:閘道的 IP。
   - `2.0.192.in-addr.arpa`:網段前三碼倒過來寫，例如 `192.0.2.x` 是 `2.0.192`。
3. Container Station → 應用程式 → 建立，名稱 `dns`,上傳 [`compose.yaml`](compose.yaml)。
4. 在別台機器確認，兩個都要有 IP:

   ```sh
   dig +short @<NAS_IP> nas.lab.internal
   dig +short @<NAS_IP> example.com
   ```

5. 通過後，才在 DHCP 伺服器把主要 DNS 設成 NAS 的 IP、DNS 尾碼設成 `lab.internal`。有尾碼才能只打 `node-01`。

容器一直重新啟動時，看它的紀錄。`cannot assign requested address` 表示 `bind` 的 IP 不是 NAS 的 IP,或 NAS 還沒拿到這個 IP。後者等 IP 出現，容器會自己恢復。

## 維護

**新增機器**

1. DHCP 伺服器：綁定 MAC 和 IP(見 [`dhcp/`](../dhcp/))。
2. File Station 用 Text Editor 開 `Container/dns/lab.hosts`,加一行 `IP 名稱.lab.internal`,存檔。約 10 秒後生效，不用重啟。
3. 把同一行補到私有 repo。

移除機器時，DHCP 綁定、NAS 的 `lab.hosts`、私有 repo 三處都要刪。改 IP 或移除後，用戶端最多再記住舊的 60 秒。

格式錯誤的那一行會被忽略，不影響其他行，紀錄裡也不會有警告，所以改完要用 `dig` 查一次。

**升級**:改 `compose.yaml` 的版本，在 Container Station 重建應用程式。版本固定，不會自動更新。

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
| 有名稱但沒有 IPv6(AAAA) | `NOERROR`,沒有答案 |
| 外部名稱(經閘道轉送) | 正常 |
| 用戶端有 DNS 尾碼，只打 `node-01` | 查得到 |
| `lab.hosts` 直接加一行、整個檔案換掉、CRLF 換行 | 都在 10 秒左右生效，不用重啟 |
| 改一台的 IP、刪掉一行 | 12 秒後查到新 IP、查不到刪掉的名稱 |
| 混入格式錯誤的行(IP 打錯、缺名稱) | 只有那幾行無效，其他行正常 |
| `lab.hosts` 權限改成 600 | 沿用舊內容，新的一行不生效;重新啟動後實驗室名稱全部查不到;改回 644 後恢復 |

還沒驗證:

- 在 NAS 上部署，包含 `network_mode: host` 和系統的 dnsmasq 同時使用 53 埠。
- Text Editor 存檔後的權限與是否生效。
- NAS 的 DHCP 發出 DNS 與 DNS 尾碼。
