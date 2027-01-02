# nas_setup

NAS 相關的設定流程與腳本。以 QNAP(QuTS hero)為主，搭配 Debian / Ubuntu 節點。

- 腳本都在**你自己的電腦**上執行，透過 SSH 設定目標機器。
- 密碼依提示輸入。節點的 LDAP 查詢密碼保存在 `/etc/sssd/sssd.conf`。
- 除 gateway 的 DHCP 與閘道操作外，NAS 初始設定請依文件在網頁上完成。

**一般使用者**(登入節點、資料夾、docker、監控網頁、改密碼)看 [USAGE.md](USAGE.md)。

## 大綱

- [使用說明(一般使用者)](USAGE.md)
- [架構圖](#架構圖)
- [內容](#內容)
- [NAS 上的功能：內建或容器](#nas-上的功能內建或容器)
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
| [`gateway/`](gateway/) | 實驗室 SIM 閘道切換、NAS 雙 DNS 與寄信驗證、公司路由同步、主機續租與[還原手冊](gateway/README.md#還原) |
| [`onboard/`](onboard/) | 新機器一鍵上線：主機名稱、管理帳號、校時、LDAP、NAS 資料夾、docker、syslog、主機稽核(hostaudit)與監控,最後驗證;每一步也能單獨執行 |
| [`USAGE.md`](USAGE.md) | 一般使用者的使用說明：登入、資料夾、docker、監控網頁、改密碼 |
| [`ldap/`](ldap/) | NAS 內建 LDAP 給節點登入、節點家目錄裡的 NAS 資料夾(NFS) |
| [`devices/`](devices/) | 依 LDAP 群組管理外接 USB 設備的讀寫權限，提供固定名稱給 rootless Docker 使用 |
| [`syslog/`](syslog/) | 節點重要的系統紀錄(登入、sudo、警告以上)集中送到 NAS,並設定時區 |
| [`sim-watchdog/`](sim-watchdog/) | 每分鐘最多檢查對外連線 4 次，持續斷線滿 75 秒後存證並重開 SIM 路由器，確認恢復後寄一封通知 |
| [`dhcp/`](dhcp/) | 實驗室 DHCP 改用 NAS 內建 DHCP 伺服器的步驟(使用中) |
| [`desktop/`](desktop/) | 只給有桌面(gdm3)的 Ubuntu 節點：從來源根治桌面服務每次登入、登出產生的 warning / DENIED / Failed 紀錄 |
| [`security/`](security/) | NAS 安全設定：外部連線(Link)、登入保護、密碼原則、病毒防護；[檢查主機上有沒有 VPN](security/vpn-check.md)、[從區網探測](security/vpn-probe.md) |
| [`radius/`](radius/) | Wi-Fi 用自己的 LDAP 帳號登入(NAS 上的 FreeRADIUS 容器) |
| [`network/`](network/) | 新增或移除一台主機的固定 IP 與名稱(只給 MAC 和名稱的腳本);Wi-Fi 路由器(AP 模式)要設定什麼、備份與還原(手冊) |
| [`backup/`](backup/) | NAS 備份資料夾每天用 HBS3 加密備份到 USB、在一般電腦上還原的步驟 |
| [`doc/`](doc/) | 架構圖(draw.io)、[一般使用者自建 GitLab Runner](doc/gitlab-runner.md) |
| [`monitor/`](monitor/) | 所有機器的資源監控網頁(NAS 上的 Zabbix,LDAP 登入、依群組限制可見機器;節點只跑一個 node-exporter 容器) |
| [`network/`](network/) | 網路設備：Netgear Plus 交換器改管理密碼、忘記密碼時的 RESET |
| [`dns/`](dns/) | 實驗室的機器名稱解析(NAS 上的 CoreDNS 容器) |
| [`log-forwarder/`](log-forwarder/) | NAS 上 DNS、Zabbix 容器的紀錄送到 NAS 的 Syslog 伺服器(Fluent Bit 容器) |
| [`tools/`](tools/) | 管理電腦上的共用工具：固定版本的映像檔搬到 NAS(離線部署)、部署前檢查 NAS 上的映像檔版本 |
| [`multi-host/`](multi-host/) | 同一支腳本同時在多台主機執行的共用模組：先做一台、失敗不影響其他台、只重跑失敗的主機 |
| [`test/`](test/) | 腳本的自動測試(在 docker 容器裡執行) |

## NAS 上的功能：內建或容器

NAS 上的功能一律優先用 NAS 官方內建的功能(含 QNAP 自己的 App);官方確實不支援時才用 Container Station 自建容器，並寫明原因(評估見 #74)。節點上跑的東西(node-exporter、GPU exporter、rsyslog、sssd)不在這張表。

| 功能 | 做法 | NAS 上的位置 | 用容器的原因 | 目錄 |
|---|---|---|---|---|
| LDAP 帳號 | NAS 內建 | 控制台 → 應用服務 → LDAP 伺服器 | | [`ldap/`](ldap/) |
| 給節點的 NFS 資料夾(`homes`、`lab-share`、`public-share`) | NAS 內建 | 控制台 → 網路與檔案服務 → NFS 服務;控制台 → 權限 → 共用資料夾 | | [`ldap/`](ldap/) |
| 快照 | NAS 內建 | 儲存與快照總管 | | [`ldap/WORKFLOW.md`](ldap/WORKFLOW.md) |
| 備份(LDAP、系統設定) | NAS 內建 | LDAP 伺服器 → 備份/還原;控制台 → 系統 → 備份/還原 | | [`ldap/WORKFLOW.md`](ldap/WORKFLOW.md#備份) |
| 備份加密複製到 USB | NAS 內建(QNAP 的 App) | HBS 3 混合型備份與同步中心 → 備份工作 `nas-backup-to-usb`(QuDedup + 用戶端加密，每天 02:30) | | [`backup/`](backup/) |
| 節點紀錄集中(Syslog) | NAS 內建 | 控制台 → 應用服務 → Syslog 伺服器 | | [`syslog/`](syslog/) |
| SIM 路由器斷線監控 | NAS 內建排程 crontab | `/etc/config/crontab` | | [`sim-watchdog/`](sim-watchdog/) |
| 到期日提醒 | QNAP 無內建(通知中心只支援事件觸發),用腳本 + NAS 內建排程 crontab | `/etc/config/crontab` | | [`syslog/expiry-reminder.sh`](syslog/expiry-reminder.sh) |
| 外部連線(myQNAPcloud Link) | NAS 內建(QNAP 的 App) | App Center → myQNAPcloud Link | | [`security/`](security/) |
| 登入保護、密碼原則 | NAS 內建 | 控制台 → 系統 → 安全設定 | | [`security/`](security/) |
| 病毒防護、安全中心 | NAS 內建(QNAP 的 App) | App Center → ClamAV、Security Center;控制台 → 病毒防護 | | [`security/`](security/) |
| 照片、影片縮圖與播放 | NAS 內建(QNAP 的 App)、CAYIN 的 App | App Center → Multimedia Console、CAYIN Media Viewer | File Station 用 Multimedia Console 的工具產生縮圖;CAYIN Media Viewer 相依 Multimedia Console，提供額外格式的解碼。兩個都保留 | |
| DHCP | NAS 內建(使用中) | 網路與虛擬交換器 → DHCP 伺服器 | | [`dhcp/`](dhcp/README.md) |
| 機器名稱解析(DNS) | 自建容器(使用中) | Container Station 應用程式 `dns` | 內建唯一能新增紀錄的 DNS 附在網域控制站裡，和 LDAP 伺服器不能同時開(見 #77) | [`dns/`](dns/) |
| Wi-Fi 帳號登入(RADIUS) | 自建容器 | Container Station 應用程式 `wifi-radius` | 內建 RADIUS 伺服器只認 NAS 本機帳號和它自己的 RADIUS 帳號，不認 LDAP 帳號(實測拒絕，網頁上也沒有 LDAP 選項) | [`radius/`](radius/) |
| 資源監控(Zabbix) | 自建容器 | Container Station 應用程式 `zabbix` | 內建的資源監視器只看 NAS 本身,Q'center 只管 QNAP NAS;都不能監控其他 Linux 機器與 GPU,也不能依 LDAP 群組限制看得到哪些機器 | [`monitor/`](monitor/) |
| 容器紀錄送到 Syslog | 自建容器 | Container Station 應用程式 `log-forwarder` | NAS 沒有內建的容器紀錄轉送,Container Station 只有紀錄頁;改各容器的紀錄驅動會讓容器在 Syslog 沒開時起不來、stderr 一律變 Err 而大量寄信(見 #215) | [`log-forwarder/`](log-forwarder/) |

## NAS 第一次設定(整套只做一次，在 NAS 網頁)

| 項目 | 詳細步驟 |
|---|---|
| LDAP 伺服器、群組、查詢帳號、使用者家目錄、NFS、`homes`、`lab-share`、`public-share`、備份 | [ldap/WORKFLOW.md 1-A](ldap/WORKFLOW.md#1-a-nas-第一次設定整套只做一次除了查詢帳號都在-nas-網頁) |
| `syslog` 共用資料夾、Syslog 伺服器(只開 TCP)、寄信通知 | [syslog/README.md「NAS 端」](syslog/README.md#nas-端網頁只做一次) |

## 新增節點(完整流程)

新節點先完成[事前準備](onboard/README.md#事前準備)，再從管理用電腦用 [`onboard/new-host.sh` 一個指令上線](onboard/README.md#一個指令上線)。腳本會處理 DHCP 保留、DNS、NFS、管理帳號、LDAP、Docker、監控與驗證。最後照[逐步處理](onboard/README.md#逐步處理)確認紀錄、加入 Zabbix 並處理舊帳號。

既有主機若只需設定 LDAP、UID、NAS 資料夾、Syslog 和 node-exporter，並移除 LDAP 群組的 rootful Docker socket ACL，可用 [`ldap/install-all.sh`](ldap/install-all.sh)。它不處理網路保留、管理帳號、校時、Docker Engine 安裝或整機驗證。

## 其他操作

- LDAP 帳號的新增、刪除，節點移除：[ldap/WORKFLOW.md](ldap/WORKFLOW.md)
- LDAP 腳本細節：[ldap/README.md](ldap/README.md)
- [LDAP 帳號使用 rootless Docker](ldap/README.md#install-rootless-docker)
- LDAP 停了(Wi-Fi、新登入失敗)怎麼檢查與恢復、各主機重連 sssd:[ldap/WORKFLOW.md](ldap/WORKFLOW.md#ldap-停了怎麼檢查與恢復)
- syslog 細節、移除、看紀錄：[syslog/README.md](syslog/README.md)
- 桌面節點的紀錄雜訊修正(只有裝 gdm3 的機器需要):[desktop/README.md](desktop/README.md)
- 資源監控(NAS 部署、加機器、權限):[monitor/README.md](monitor/README.md)
- NAS 安全設定：[security/README.md](security/README.md)
- Wi-Fi 帳號登入：[radius/README.md](radius/README.md)
- 新增或修改機器名稱:[dns/README.md](dns/README.md#維護)
- NAS 上容器的紀錄送到 Syslog:[log-forwarder/README.md](log-forwarder/README.md)

## 授權

[Apache-2.0](LICENSE)
