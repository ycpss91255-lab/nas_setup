# dhcp:實驗室網段的 DHCP 改由 NAS 內建 DHCP 伺服器提供

**現況(2026-12-29 確認)**:實驗室網段的 DHCP 由 NAS 內建 DHCP 伺服器提供，2026-12-22 換網段時啟用。NAS 上執行的是內建的 `dhcpd`,設定檔由網頁設定(`/etc/config/nm_dhcpd.conf`)產生;沒有 DHCP 容器。內建 DHCP 只能設定閘道、DNS、網域、租期、WINS、TFTP 等欄位，沒有自訂 option(例如 option 121 的無類別靜態路由);手動改產生出來的設定檔，下次在網頁套用時會被蓋掉。

依 owner 於 2026-12-16 的決定:NAS 有內建功能就優先使用，除非官方不支援。因此實驗室網段的 DHCP 從路由器移到 QNAP 網頁內建的 DHCP 伺服器，不用容器。

**這份只適用於同網段交接**:網段不變，只把 DHCP 從路由器換到 NAS。換網段時不能照填，尤其是「DNS 指向閘道」和「DNS 尾碼空白」，要改用新網段的值，見 [#70](https://github.com/ycpss91255-lab/nas_setup/issues/70)。

各節點的 IP、閘道、DNS 與 24 小時租約維持原樣。DNS 仍由路由器提供，這次不切換。真實保留清單放在私有的「實驗室資源 repo」，這裡只放公開範例:路由器 `192.0.2.1`、NAS `192.0.2.2`。

相關議題:[DHCP #72](https://github.com/ycpss91255-lab/nas_setup/issues/72)、[目標架構 #70](https://github.com/ycpss91255-lab/nas_setup/issues/70)、[NAS 停機時的韌性 #71](https://github.com/ycpss91255-lab/nas_setup/issues/71)。

## 目錄

- [限制](#限制)
- [事前準備(owner)](#事前準備owner)
- [一鍵設定](#一鍵設定)
- [切換](#切換)
- [還原](#還原)
- [改綁定](#改綁定)
- [實測(docker)](#實測docker)

## 限制

- NAS 關機或故障時，新裝置與租約到期的裝置拿不到位址。24 小時租約可緩解短暫停機的影響。
- 保留設定只存在 NAS 設定中，沒有版本控制。**已確認** `/etc/config/nm_dhcpd.conf` 存在，依介面保存 `option_routers`、`DNS_primary`、`DNS_secondary`、`max_lease_time`、`dhcp_ip_range_s/e`、`dhcp_mask`、`reserved_ip`。私有 repo 清單是準據;每次改完網頁設定，也要同步更新私有清單。
- 備份:
  - **已確認** NAS 排程每週自動備份設定(`/etc/init.d/backup_conf.sh`),範圍是 `/etc/config/*`,上述檔案在範圍內。依據是 NAS 上的腳本、排程和設定值，沒有解開備份檔確認。
  - 手動備份在控制台 → 系統 → 備份/還原 → 備份系統設定。是否包含上述檔案**尚未驗證**。
- 裝置離線後，沒有主動釋放的租約會在 NAS 上留到到期(最長 24 小時),之後變回可用，不用手動釋放。動態範圍有 100 個位址。
- **已確認** NAS 內建伺服器使用 ISC dhcpd 4.3.4。[ISC DHCP 已於 2022 年終止維護](https://www.isc.org/blogs/isc-dhcp-eol/)，更新只能隨 NAS 韌體提供。
- **推測**內建伺服器不送出 host-name 選項，依據是 ISC dhcpd 測試;路由器會送。節點已有自己的靜態主機名稱，不受影響:NetworkManager 只在沒有靜態主機名稱時使用 DHCP 名稱。
- 網頁是否允許保留 IP 放在動態範圍外，文件沒有說明。計畫先假設可以(ISC 支援);若網頁拒絕，依切換步驟 2 的備註停止切換。
- Container Station 已為 `docker0`、`lxcbr0`、`lxdbr0` 執行自己的 dhcpd，屬正常且無關。**NAS 內建 DHCP 只開在實驗室網卡**。
- 內建伺服器沒有 failover;日後加入第二台 DHCP 主機時，再依 [#71](https://github.com/ycpss91255-lab/nas_setup/issues/71) 重新評估。

## 事前準備(owner)

1. **把 NAS 改成固定 IP，位址和現在相同**:控制台 → 網路與檔案服務 → 網路與虛擬交換器 → 網路 → 介面 → 實驗室網段的網卡 → 編輯 → IPv4 → 使用固定 IP。

   | 欄位 | 值(公開範例) |
   |---|---|
   | IP | 目前 NAS 的 IP，例如 `192.0.2.2` |
   | 子網路遮罩 | `255.255.255.0` |
   | 預設閘道 | 路由器 `192.0.2.1` |
   | DNS | 手動，`192.0.2.1` |

   NAS 目前靠路由器 DHCP 取得自己的 IP，關掉後會失去續租來源。改成相同的固定 IP 不會改變位址，但可能短暫重新連線，請在空閒時操作。檢查:`getcfg eth0 "Use DHCP" -f /etc/config/uLinux.conf` 應輸出 `FALSE`;介面名稱可能不同。
2. **確認路由器能單獨關閉實驗室網段的 DHCP**(SDN/VLAN)。若不能，先停止並回報，依 [#70](https://github.com/ycpss91255-lab/nas_setup/issues/70) 評估方案。
3. 從私有 repo 準備保留表，包含名稱、MAC、IP。公開格式範例:

   | 名稱 | MAC | IP |
   |---|---|---|
   | node-01 | `02:00:00:00:00:01` | `192.0.2.10` |

4. 選定切換時段。節點有跑 k3s 時，避開 CI 工作。

## 一鍵設定

先完成[事前準備](#事前準備owner)。管理電腦要能以 SSH 金鑰非互動登入 NAS。複製 [deploy.conf.example](deploy.conf.example) 為私有的 `deploy.conf`，依現場填寫。與設定檔同目錄建立 `reserved.txt`，每行依序填名稱、MAC、IP，以空白分隔。

```text
node-01 02:00:00:00:00:01 192.0.2.10
node-02 02:00:00:00:00:02 192.0.2.11
```

`RESERVED_FILE` 的相對路徑以設定檔所在目錄為準。名稱、MAC、IP 各自不可重複，保留 IP 須在同網段且在動態範圍外。`LEASE_SEC` 單位為秒。`DNS2` 可省略，`DOMAIN` 必填，範例使用 `example.com`。若要維持舊站點的空白 DNS 尾碼，請沿用下方網頁流程。

1. 先執行唯讀預覽，核對網卡、網段與差異。

   ```bash
   bash dhcp/deploy.sh plan --nas nas.example.com --conf deploy.conf
   ```

   需要更新卻缺少 `--replace` 時，`plan` 會說明原因並回傳 0，`plan --strict` 則回傳 1。若未設定 `ALLOW_OTHER_DHCP=yes`，偵測到其他 DHCP 伺服器或無法判定時也適用相同規則，即使設定完全相符也一樣。自動重建使用 `plan --strict`。兩種預覽都不寫入。

2. 在切換時段關閉原路由器的 DHCP。腳本會自動確認指定介面是否有其他 DHCP 伺服器回應。NAS 以 [images.lock](../monitor/zabbix/images.lock) 指定的 Python 映像檔啟動一次性容器，送出 DHCPDISCOVER，兩秒後重送一次，總共等六秒，不送 DHCPREQUEST。2027-01-01 已在 NAS 上執行，約 7 秒。另在隔離網路用兩台、一台、沒有 DHCP 伺服器各測一次，結果都正確。

   探測只接受交易識別碼和用戶端 MAC 位址（`chaddr`）都與本次請求相符的 DHCPOFFER。每行依序列出封包來源 IP 和伺服器識別碼（Option 54），缺少 Option 54 時第二欄沿用來源 IP。只有兩欄都等於 NAS 的 IP 才算本機回應。任一欄不同時，腳本會顯示該筆回應的兩個位址，預設 `ALLOW_OTHER_DHCP=no` 會阻止寫入。

   探測完成且沒有收到其他伺服器回應時，預檢通過。NAS 收不到自己的回應，所以 DHCP 已啟用時沒有任何回應是正常的。只回應已登記裝置的伺服器不會被發現。

   探測前會確認介面的 `carrier` 為 `1`。每次送出前設定兩秒逾時，容器內的 Python 探測程式執行滿 15 秒會強制終止。兩輪都送出並等完後，程式才會在最後一行輸出 `DONE`。連線狀態無法讀取或值不為 `1`、程式以非零狀態結束，或末行缺少 `DONE` 時，探測結果都視為無法判定。

   NAS 缺少映像檔時，腳本不會自動下載，需先備妥映像檔再重跑，或人工確認。探測執行失敗時，也無法自動判定。此時 `check` 和沒有變更的 `here` 仍可通過。若要人工放行，請先核對網段狀況再設定 `ALLOW_OTHER_DHCP=yes`，這也會放行已偵測到其他伺服器的情況。
3. 套用後檢查，再照[切換](#切換)步驟 4 驗證一台用戶端。

   ```bash
   bash dhcp/deploy.sh here --nas nas.example.com --conf deploy.conf --user owner
   bash dhcp/deploy.sh check --nas nas.example.com --conf deploy.conf
   ```

   已啟用且設定相同時只驗證。設定不同時會列出差異，核對後在 `here` 加 `--replace` 才更新。停用中的相同設定會重新啟用。

   **保留清單會逐筆比對增刪**。相同的資料不重送，NAS 上有但清單中沒有的資料會刪除。若 `RESERVED_FILE` 是空檔，加 `--replace` 會逐筆刪除該介面的所有保留。沿用同一 MAC 或 IP 改綁時，腳本先送出全部刪除項目，成功並讀回確認後，才送出 DHCP 設定與新增項目。
4. 需要退回路由器時，先停用 NAS 的 DHCP，確認成功後再啟用原服務。重跑 `remove` 會保留停用狀態、介面設定和清單檔。

   ```bash
   bash dhcp/deploy.sh remove --nas nas.example.com --conf deploy.conf --user owner
   ```

在 NAS 直接跑時省略 `--nas`。寫入時提示輸入 NAS 網頁管理員帳密，要求兩步驟驗證就停止。非互動使用 `--user owner --password-file ./nas.pw -y`，密碼檔須為單行、權限 `600`。`-y` 只略過確認。結束碼 `0` 表示成功，`1` 表示失敗或檢查未過，`2` 表示參數或設定錯誤。

寫入前會在執行腳本的主機將原始 `nm_dhcpd.conf` 備份至 `~/.local/state/nas-dhcp/`，權限 `600`。寫入失敗或讀回不符時，腳本依當下讀回的保留清單與原清單計算反向差異，透過 API 還原原設定與啟用狀態，首次建立失敗則撤銷該次建立。`PUT` 會啟用介面，若原本停用，即使還原的 `PUT` 回報失敗，仍會送出停用請求。最後以讀回結果判定。若還原無法確認，請依印出的備份路徑在網頁核對，避免兩台同時發放位址。

寫入會重啟 DHCP，租約檔可能被清空。`here` 和 `remove` 寫入前會在設定備份旁保存同名加 `.leases` 的租約備份，權限 `600`。原本已啟用但讀不到租約檔時會停止。`remove` 只備份。`here` 驗證設定後若發現有效租約遺失（已改為保留的 MAC 除外），會列出筆數與備份位置，回傳 `1`，保留新設定以免再次重啟。位址改發給別台也算遺失。不在新動態範圍內的租約只列筆數，不算失敗。

**手動放回租約（需要系統管理員，尚未實測）**。在 NAS 網頁停用該介面的 DHCP → 將執行腳本主機上的 `.leases` 備份放回 NAS 的 `/var/state/dhcp/dhcpd_<介面>.leases`，維持原檔擁有者與權限 → 重新啟用 DHCP 並核對租約。若清空是啟用時造成的，放回的內容會再被清掉。

| 操作 | 支援範圍與依據 |
|---|---|
| 腳本建立、修改與停用 | 2027-01-01 唯讀查閱 netmgr 的 `api.conf` 確認欄位和動作。經 NAS 本機的 `authLogin.cgi` 登入，使用 `POST /netmgr/api.fcgi/api/dhcpd/combo`，依 `issue_no` 查詢 `asd`。`dhcpd.action=PUT` 沿用 [閘道切換工具](../gateway/cutover.py) 的寫法。逐筆 DELETE/POST 沿用 add-host 的格式；同一 MAC 改 IP 未在實機驗證。從零建立 `dhcpd.action=POST`、以 `enable_dhcpd.action=POST/DELETE` 啟用和停用，都**未在實機驗證**。 |
| 腳本唯讀檢查 | 比對 `/etc/config/nm.conf` 與介面位址、`/etc/config/nm_dhcpd.conf` 和 `/etc/dhcp/dhcpd_<介面>.conf` 的範圍、遮罩、閘道、DNS、網域、租期及保留資料。保留格式見 [NAS DHCP helper](../network/nas-dhcp-helper-root.sh)。由 `/var/lib/dhcpd/<介面>.pid` 核實程序使用的設定檔。2027-01-01 對運作中的 NAS 唯讀執行 `check` 和 `plan`，全部通過。 |
| 需在網頁操作 | 手動設定 NAS 固定 IP、虛擬交換器、WINS、TFTP 和開機檔，或使用需要兩步驟驗證的帳號。腳本僅管理範例檔列出的 DHCP 欄位，更新時沿用原有 WINS、TFTP 和開機檔。原路由器的 DHCP 需在路由器端切換。 |

## 切換

1. **路由器:關閉實驗室網段的 DHCP**，緊接著做步驟 2。保留路由器原有的保留清單，只關伺服器，供還原使用。兩邊同時執行時，相同保留設定本身無害，但兩個動態位址池會衝突。
2. **NAS:新增 DHCP 伺服器**。控制台 → 網路與檔案服務 → 網路與虛擬交換器 → 網路 → DHCP 伺服器 → 新增 → 選實驗室網卡 →「在目前的網路上啟用 DHCP 伺服器」。固定 IP 頁維持事前準備 1 的值，再填 DHCP 設定:

   | 欄位 | 值(公開範例，套用前換成實際網段) |
   |---|---|
   | 起始 IP | `192.0.2.200` |
   | 結束 IP | `192.0.2.249`;供未知裝置使用的小範圍，不得包含任何保留位址 |
   | 子網路遮罩 | `255.255.255.0` |
   | 租用時間 | 1 天(24 小時)，和路由器相同;確認網頁的單位 |
   | 預設閘道 | **手動** `192.0.2.1`;預設選項是「介面 IP 位址」，不要填成 NAS IP |
   | 主要 DNS | `192.0.2.1` |
   | 次要 DNS | 空白 |
   | WINS / DNS 尾碼 / TFTP | 空白 |

   → 用戶端與保留的 IP(Clients and Reserved IPs) → 新增，依私有清單逐台填裝置名稱、IP、MAC → 套用。

   標籤依官方英文文件整理，中文網頁的用詞可能不同。**套用會立即啟動伺服器，這就是切換時間點**。

   **若網頁拒絕範圍外的保留 IP，停止切換**，依[還原](#還原)恢復路由器的 DHCP，並回報到 [#72](https://github.com/ycpss91255-lab/nas_setup/issues/72)。

   **不要把範圍擴大到包含保留位址**。DHCP 伺服器不會從範圍裡扣掉保留的 IP:

   - 保留那台關機時，未知裝置會拿到它的 IP。NFS 是依 IP 決定誰能掛載，未知裝置就會有那台的權限。
   - 那台開機後仍會拿到同一個 IP，兩台互相衝突。
3. **在 NAS 檢查**(owner 透過 SSH，唯讀):

   | 指令 | 預期結果 |
   |---|---|
   | `ps w \| grep [d]hcpd` | 除了 `docker0`、`lxcbr0`、`lxdbr0`，多出實驗室介面的 dhcpd |
   | `cat /etc/dhcp/dhcpd_<介面>.conf` | `option routers 192.0.2.1`、`option domain-name-servers 192.0.2.1`、租期 `86400`，每筆保留各有一個 host 區塊 |
   | 在 `/etc/config/nm_dhcpd.conf` 找出 `ifname` 符合的 `[interfaceN]`，核對 `reserved_ip` | 與私有保留清單一致 |
4. **先驗證一台節點**(owner，需要 sudo)。用 `sudo nmcli connection up "<連線名稱>"` 重新連線以觸發續租;會短暫斷線，**不要同時操作所有 k3s server**。再執行 `nmcli -f DHCP4 dev show <介面>`:

   | 欄位 | 預期值 |
   |---|---|
   | `dhcp_server_identifier` | NAS IP，例如 `192.0.2.2` |
   | `ip_address` | 節點原本的 IP |
   | `routers`、`domain_name_servers` | 路由器 `192.0.2.1` |
   | `dhcp_lease_time` | `86400` |

   也用未知裝置(例如筆電)確認可拿到動態位址池內的 IP。
5. **其他節點不用操作**。路由器租約為 24 小時;T1(約 12 小時)向路由器單播續租無回應，T2(約 20 小時)廣播重新綁定，由 NAS ACK。**已確認(隔離 Docker 實測)**此流程不會中斷 IP。依切換時剩餘租期，約 8–20 小時內會轉到 NAS;要立即切換就依步驟 4 重新連線。
6. **隔天逐台確認**。執行 `nmcli -f DHCP4 dev show <介面> | grep server_identifier`，並查看 NAS 租約檔 `/var/state/dhcp/dhcpd_<介面>.leases`。

切換檢查表:

- [ ] NAS 已用原位址設定固定 IP，路由器已關閉實驗室 DHCP。
- [ ] NAS 只在實驗室介面啟用 DHCP，保留表與私有 repo 一致。
- [ ] 單台節點的 IP 不變，DHCP 來源為 NAS，閘道與 DNS 仍為路由器。
- [ ] 未知裝置可取得動態 IP;隔天已逐台確認。

## 還原

1. NAS:DHCP 伺服器 → 實驗室網段的伺服器 → 停用或刪除。
2. 路由器:重新啟用實驗室網段的 DHCP，保留清單維持原樣。
3. 節點保留原 IP:兩邊的保留設定相同，節點在 T2 重新綁定或重連網路時由路由器回應(**推測**,路由器的行為沒有實測)。NAS 的固定 IP 可以保留。

## 改綁定

1. 先更新私有 repo 的清單。
2. NAS 網頁 → DHCP 伺服器 → 編輯 → 用戶端與保留的 IP → 新增 / 取消保留 → 套用。確認網頁與私有清單一致。

## 實測(docker)

以下為 **2026-12-16 已確認的隔離 Docker 實測**，網段 `192.0.2.0/24`。以 Debian 的 ISC dhcpd 4.4.3 模擬內建伺服器(NAS 為 4.3.4)。設定比照 NAS 產生的形式:subnet 內有 range、routers、DNS，每筆保留用 `host { hardware ethernet; fixed-address; }`，沒有 `authoritative`。

用戶端為 Ubuntu 26.04 容器內的 NetworkManager internal DHCP client(與節點相同)，另測 busybox udhcpc。這些結果不等同於 NAS 網頁已完成切換驗證。

| 測試 | 結果 |
|---|---|
| 保留 MAC | OK:取得保留 IP、指定的路由器與 DNS，租期 `86400` |
| 未知 MAC | OK:取得動態位址池內的 IP |
| 切換伺服器 | OK:用戶端持有 A 的 120 秒租約，停掉 A、啟動不同 server identifier 的 ISC dhcpd;T2 廣播重新綁定獲 ACK，IP 相同。`ip monitor` 只看到有效期刷新，位址從未移除;fixed-address 保留不需要 `authoritative` |
| 切換後重新連線(INIT-REBOOT) | OK:約 0.3 秒內 ACK 相同 IP |

以下為 **2026-12-21 的補測**，同樣用 ISC dhcpd 4.4.3，確認範圍和保留 IP 重疊時的行為:

| 範圍 | 狀況 | 結果 |
|---|---|---|
| 包含保留 IP | 保留那台關機，未知裝置要求 IP | **未知裝置拿到保留 IP** |
| 包含保留 IP | 接著保留那台開機 | **拿到同一個 IP，兩台衝突** |
| 包含保留 IP | 未知裝置指定要保留 IP | 拿到 |
| 只包含保留 IP | 保留那台開著且會回應 ping | 不發給未知裝置。伺服器發放前會先 ping，但不回應 ping 的機器擋不住(**推測**) |
| 不含保留 IP | 未知裝置指定要保留 IP | 只拿到範圍內的 IP;保留那台照常拿到保留 IP |

- 上述路由器 T1/T2 時間依據 24 小時租約與節點目前租約檔推算;**已確認** NAS 自己的租約 renew/rebind 值約為 10.6 / 19.6 小時。
- 先前的 dnsmasq 容器方案也做過測試([已關閉 PR #73](https://github.com/ycpss91255-lab/nas_setup/pull/73))，依 owner 的內建功能優先規則，不採用。
