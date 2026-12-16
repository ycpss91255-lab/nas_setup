# nas_setup

NAS 相關的設定流程與腳本。以 QNAP(QuTS hero)為主，搭配 Debian / Ubuntu 節點。

- 腳本都在**你自己的電腦**上執行，透過 SSH 設定目標機器。
- 密碼在執行時輸入，不會存下來;`install-all.sh` 不用終端機時可加 `--password-stdin -y` 從標準輸入給。
- NAS 的設定只能在 NAS 網頁上手動做，所以寫成文件，不寫成腳本。

**一般使用者**(登入節點、從外部連入、資料夾、docker、監控網頁、改密碼)看 [USAGE.md](USAGE.md)。

## 目錄

- [使用說明(一般使用者)](USAGE.md)
- [架構圖](#架構圖)
- [內容](#內容)
- [NAS 第一次設定(整套只做一次，在 NAS 網頁)](#nas-第一次設定整套只做一次在-nas-網頁)
- [新增節點(完整流程)](#新增節點完整流程)
- [其他操作](#其他操作)
- [授權](#授權)

## 架構圖

整體:NAS 提供 LDAP、NFS、Syslog 與 Container Station 裡的服務,底下一排叢集節點。

![整體架構](doc/architecture.drawio.svg)

LDAP:各服務都向 NAS 的 LDAP 驗證帳號密碼,再依群組決定權限。

![LDAP](doc/ldap.drawio.svg)

兩張都是 draw.io 檔(`.drawio.svg`),用 draw.io 直接開就能編輯。

## 內容

| 目錄 | 用途 |
|---|---|
| [`USAGE.md`](USAGE.md) | 一般使用者的使用說明：登入、從外部連入、資料夾、docker、監控網頁、改密碼 |
| [`ldap/`](ldap/) | NAS 內建 LDAP 給節點登入、節點家目錄裡的 NAS 資料夾(NFS) |
| [`syslog/`](syslog/) | 節點重要的系統紀錄(登入、sudo、警告以上)集中送到 NAS,並設定時區 |
| [`desktop/`](desktop/) | 只給有桌面(gdm3)的 Ubuntu 節點：從來源根治桌面服務每次登入、登出產生的 warning / DENIED / Failed 紀錄 |
| [`security/`](security/) | NAS 安全設定：外部連線(Link)、登入保護、密碼原則、病毒防護 |
| [`radius/`](radius/) | Wi-Fi 用自己的 LDAP 帳號登入(NAS 上的 FreeRADIUS 容器) |
| [`doc/`](doc/) | 架構圖(draw.io) |
| [`monitor/`](monitor/) | 所有機器的資源監控網頁(NAS 上的 Zabbix,LDAP 登入、依群組限制可見機器;節點只跑一個 node-exporter 容器) |
| [`tailscale/`](tailscale/) | 從外面連回 NAS 與實驗室網段(NAS 上的 Tailscale 容器，當子網路由器) |
| [`dhcp/`](dhcp/) | 實驗室網段的 DHCP 由 NAS 提供(dnsmasq 容器，沿用原本的 IP 綁定) |

之後會加入 VPN 等其他設定。

## NAS 第一次設定(整套只做一次，在 NAS 網頁)

| 項目 | 詳細步驟 |
|---|---|
| LDAP 伺服器、群組、查詢帳號、使用者家目錄、NFS、`homes`、`share`、備份 | [ldap/WORKFLOW.md 1-A](ldap/WORKFLOW.md#1-a-nas-第一次設定整套只做一次全部在-nas-網頁) |
| `syslog` 共用資料夾、Syslog 伺服器(只開 TCP)、寄信通知 | [syslog/README.md「NAS 端」](syslog/README.md#nas-端網頁只做一次) |

## 新增節點(完整流程)

1. **NAS 網頁**:`homes`、`share` 的「編輯權限 → NFS 主機存取」加上新節點的 IP。
   - 設定:`sys`、讀寫、secure、Squash 僅根使用者。
   - 改成整個節點網段(例如 `192.168.1.0/24`)的話，這步只要做一次。
2. **節點本身**:Ubuntu / Debian,能用密碼 SSH 登入，有一個能 sudo 的本機帳號。
3. **你的電腦**:一條指令做完全部:
   ```sh
   bash ldap/install-all.sh --nas <NAS_IP> --domain <LDAP_DOMAIN> \
        --host <LOCAL_ADMIN>@<HOST_IP> --ldap-admin <LDAP_USER> \
        --allow-groups lab-admins,lab-users --sudo-groups lab-admins -y
   ```
   - 開頭一次問完密碼:`ldap-reader`、每台的本機帳號、`--ldap-admin` 的帳號。之後全部自動。
   - 多台機器:`--host a@IP1,a@IP2`。
   - 中途失敗，修好後加 `--from 2` ~ `--from 6` 接著跑。
   - 節點有和 LDAP 使用者同名的本機帳號時，第 1 步中止、不修改任何機器(本機帳號會蓋掉 LDAP 帳號)。同一個人 → 加 `--merge-to-ldap <NAME>`,第 2 步把本機帳號併入 LDAP(家目錄保留、檔案改成 LDAP 的 uid/gid);不同人 → 改名其中一邊。詳見 [ldap/README.md「同名的本機帳號」](ldap/README.md#同名的本機帳號)。
   - 不用終端機(自動化、批次):加 `--password-stdin -y`,密碼從標準輸入逐行給，順序同上(本機管理員空行 = 跟上一台一樣);這時 `--allow-groups`、`--sudo-groups` 也要用參數給。
4. **確認**:用 LDAP 帳號登入新節點，家目錄裡有 `nas-home`、`nas-share`,`docker ps` 不用 sudo;NAS 的 Syslog 檢視器看得到這台的紀錄;把這台加進 NAS 的 `Container/monitor/zabbix/nodes.yml`、重跑 `zabbix-setup` 容器後，監控網頁看得到它(見 [monitor/README.md「加減機器」](monitor/README.md#加減機器))。

`install-all.sh` 依序做六步:

| 步驟 | 腳本 | 做什麼 |
|---|---|---|
| 1 | `ldap/install-sssd-ldap.sh` | LDAP 登入、可登入群組、sudo 群組 |
| 2 | `ldap/fix-local-uid.sh` | `--merge-to-ldap` 列出的同名本機帳號併入 LDAP;本機帳號改號，之後新增的本機帳號從 5000 起 |
| 3 | `ldap/install-nas-folders.sh` | `~/nas-home`、`~/nas-share` |
| 4 | `syslog/install-syslog.sh` | 重要紀錄送到 NAS、時區設成 Asia/Taipei(`--no-syslog` 跳過,`--timezone` 改時區) |
| 5 | `monitor/client/install-node-exporter.sh` | 資源監控的 docker 容器(機器要已有 docker;`--no-monitor` 跳過) |
| 6 | `ldap/install-docker-access.sh` | 所有 LDAP 帳號直接用 docker,等同這台的 root 權限(機器要已有 docker;`--no-docker-access` 跳過) |

常用的值(NAS IP、網域、機器等)可以填在每支腳本最上面的「預設值」區塊，之後就不用每次輸入。

## 其他操作

- LDAP 帳號的新增、刪除，節點移除：[ldap/WORKFLOW.md](ldap/WORKFLOW.md)
- LDAP 腳本細節：[ldap/README.md](ldap/README.md)
- 讓 LDAP 帳號直接用 docker(不用 sudo):[ldap/README.md](ldap/README.md#install-docker-access)
- syslog 細節、移除、看紀錄：[syslog/README.md](syslog/README.md)
- 桌面節點的紀錄雜訊修正(只有裝 gdm3 的機器需要):[desktop/README.md](desktop/README.md)
- 資源監控(NAS 部署、加機器、權限):[monitor/README.md](monitor/README.md)
- NAS 安全設定：[security/README.md](security/README.md)
- Wi-Fi 帳號登入：[radius/README.md](radius/README.md)
- 從外面連回來(Tailscale):[tailscale/README.md](tailscale/README.md)

## 授權

[Apache-2.0](LICENSE)
