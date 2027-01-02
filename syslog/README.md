# syslog:節點紀錄集中到 NAS

節點把重要的系統紀錄即時送到 NAS 的 Syslog 伺服器，節點壞掉或被動過時，紀錄還在 NAS 上。

送出的紀錄:

| 類別 | 內容 | 等級 |
|---|---|---|
| auth、authpriv | SSH 登入、sudo、su | 全部 |
| kern | 系統核心 | warning 以上 |
| 其他程式 | — | warning 以上 |

- kern 只送 warning 以上：跑 k3s/Docker 的節點，容器每次啟動、結束都會產生好幾行網路介面訊息(`veth… entered promiscuous mode` 等),全送會灌爆 NAS。

- 用 TCP 傳送。
- NAS 連不上時，先暫存在節點的 `/var/spool/rsyslog`(每段最多 200 MB),連回來後自動補送。
  - 分兩段暫存：`nas_fwd` 收進紀錄並決定等級，`nas_fwd.out` 負責轉送和重試。`nas_fwd.out` 滿了之後，新的紀錄可能被丟掉。兩段每次都只處理 1 筆(`queue.dequeueBatchSize`)，因為停止時手上正在送的那一批可能被丟掉，不會補送。
  - 從舊設定升級時如果中途被中斷，會還原舊設定。腳本顯示還有紀錄暫存在 `nas_fwd.out` 時，重跑一次安裝就會補送。手動改回舊設定時不會提醒，也要重跑安裝。
  - 限制：停止或重啟 rsyslog 仍可能漏送，22.04、24.04、26.04 都會。漏的紀錄在節點本機還有，只是 NAS 沒有。
    - NAS 在 rsyslog 執行中斷線，之後停止或重啟：實測每次最多漏 1 筆。實測的是接收端關閉連線(例如 NAS 停掉 Syslog 服務)；NAS 斷電、拔網路線沒有測過，不能套用這個數字。
    - NAS 恢復後、正在補送大量紀錄時重啟：實測過磁碟慢的節點漏數十到數百筆。負載很高時測 90 輪(每輪 3000 筆、補送中重啟最多 5 次)有 20 輪漏，共 6862 筆，單輪最多 761 筆。大量漏送的原因還沒查明。補送完再重啟。
    - 磁碟慢的節點也看過補送中沒有重啟、等兩分多鐘仍沒送完(5000 筆只到 4381 筆)，原因沒有追查。
- 斷線期間每 60 秒重試一次。每次重試失敗的錯誤(`cannot connect to ...`)只記在節點本機，不送 NAS;NAS 只會收到「暫停送出(suspended,Warning)」和「恢復(resumed)」各一筆，看得出斷了多久，也不會在連回來時補送上千筆 Err、觸發寄信。
  - rsyslog 文件說重試間隔會越拉越長(`resumeIntervalMax`),但實測 v8.2512 搭配暫存佇列時間隔固定不變，所以改成不轉送這些錯誤。
- dhcpd 的「no free leases」(Err)只記在節點本機，不送 NAS;dhcpd 的其他錯誤照常送。
  - 已確認的情況:Jetson 開著 USB 裝置模式時，會在 USB 網路上跑 dhcpd,且只配一個位址。另一台機器用 USB 線接上後會看到兩張網卡(RNDIS、CDC NCM),RNDIS 拿走唯一的位址後，NetworkManager 會讓 NCM 那張每隔幾秒要一次位址，每次都記一筆 Err,轉送到 NAS 就是每筆一封信。
  - 根本處理在接 USB 的那台機器:讓 NetworkManager 不管理 NCM 那張網卡(`/etc/NetworkManager/conf.d/` 的 `[keyfile]` `unmanaged-devices=mac:<NCM 的 MAC>`)。
  - NAS 的寄信條件維持 Err,不因此放寬。
- 內建 Wi-Fi 驅動(brcmfmac)切換頻道失敗的錯誤(Err)只記在節點本機，不送 NAS:程式名稱是 `kernel`,且訊息同時含 `brcmf_set_channel: set chanspec` 和 `fail, reason -52`。kernel 的其他錯誤照常送。
  - 已確認的情況:Raspberry Pi 的 wlan0 沒有連線、在背景掃描時，掃到驅動不支援的頻道就記一筆，大約每 2 分鐘 7 筆(每小時約 210 筆)，轉送到 NAS 就是每筆一封信。這不影響網路功能，wlan0 的設定維持不動。
- BIOS 的 ACPI 錯誤 `AE_ALREADY_EXISTS`(Err)只記在節點本機，不送 NAS:程式名稱是 `kernel`,且訊息同時含 `ACPI` 和 `AE_ALREADY_EXISTS`。kernel 的其他錯誤(含其他 ACPI 錯誤)照常送。
  - `kernel` 內容是空白的紀錄也只留本機，包括 ACPI 錯誤前後的空行，其中部分以 Err 等級送出。空白紀錄沒有資訊，任何等級都不送 NAS。
  - 已確認的情況:某台 GPU 主機的 BIOS 在 ACPI 表中重複定義 `_DSM` 裡的物件，每次開機都記多筆 `ACPI BIOS Error (bug): Failure creating named object ... AE_ALREADY_EXISTS`、`ACPI Error: Aborting method ... (AE_ALREADY_EXISTS)`，轉送到 NAS 就是每筆一封信。這是 BIOS 的已知問題，不影響運作，要根治得更新 BIOS。
  - 限制:同樣含 `AE_ALREADY_EXISTS` 的 ACPI 錯誤若來自其他原因，也不會送到 NAS，只能在本機用 `journalctl -k` 查看。
  - NAS 的寄信條件維持 Err,不因此放寬。
- sshd 轉接時解析不到目標名稱的錯誤(Err)只記在節點本機，不送 NAS:程式名稱是 `sshd` 或 `sshd-session`,且訊息以 `error: connect_to` 開頭並含 `: unknown host`,例如 `error: connect_to : unknown host (No address associated with hostname)`。sshd 的其他錯誤照常送。
  - 已確認的情況:SSH 跳板節點替使用者轉接(`ssh -J`、`-W`)時，使用者打錯名稱、目標空白，或目標名稱在跳板上解析不到，每次都記一筆 Err,轉送到 NAS 就是每筆一封信，看起來像跳板壞了。問題在用戶端設定，但不是每個使用者都會更新，所以在節點端擋。
  - 只擋 unknown host;轉接時連不上目標(`connect_to … failed`、`Connection refused`)照常送。
  - NAS 的寄信條件維持 Err,不因此放寬。
- 桌面環境、音訊的 Warning 雜訊只記在節點本機，不送 NAS。比對「程式名稱 + 訊息片段」,而且只對 Warning 以下生效;同一支程式的其他訊息、同樣訊息但等級是 Err 以上的，照常送。

  | 程式名稱 | 訊息含 | 原因 |
  |---|---|---|
  | `systemd-xdg-autostart-generator` | `Assignment outside of section`、`is marked executable` | 系統附的 autostart 檔格式不標準，每次登入桌面都產生，數量最多 |
  | `pipewire`、`pipewire-media-session` | `mod.rt`、`RTKit` | 音訊服務拿不到即時優先權，不影響使用 |
  | `pulseaudio` | `cookie` | 沒有 pulse cookie 檔的帳號登入時產生 |
  | `systemd` | `xdg-document-portal.service: Failed to kill control group`、`snap.snapd-desktop-integration`、`spice-vdagent.service`、`Unknown key 'StandardError'`、`ubuntu-insights-collect.service`、`Unknown key name 'RestartMode'` | 使用者 session 的桌面服務、套件附的 unit 檔語法和 systemd 版本不合，每次登入或開機都產生 |
  | `kernel` | `kauditd_printk_skb` | audit 訊息過多被省略的提示 |

  - 依據：統計一天內 NAS 收到的 Warning,上面這些佔絕大多數(1959 筆中的 1946 筆),都是重複出現、不需要處理的訊息。
  - sshd、sudo、kernel 的其他訊息不擋;Err 以上一律照常送。
  - 有桌面(gdm3)的 Ubuntu 節點可以再用 [desktop/](../desktop/) 從來源修掉其中大部分，節點本機也不再產生。
- 同一次登入的重複紀錄只記在節點本機，不送 NAS。NAS 保留 `Accepted`（登入）和 `session closed`（結束）各一行，用相同的程序編號對照。

  | 程式名稱 | 不送的訊息 |
  |---|---|
  | `sshd`、`sshd-session` | `session opened`、`Disconnected from user …`、`Received disconnect … disconnected by user` |
  | `systemd-logind` | `New session …`、`Session … logged out. Waiting for processes to exit.`、`Removed session …` |

  - 只比對訊息開頭，而且只對 Notice 以下生效。登入失敗、含 `[preauth]` 的紀錄、sudo 和其他程式的登入紀錄照常送。
  - 限制:`sshd-session` 被強制中止時不會寫 `session closed`，結束時間只能在本機查看。
- kernel 的 `overlayfs: fs on … falling back to xino=off`(Warning)只記在節點本機，不送 NAS。容器每次啟動都會產生，不影響運作。overlayfs 的其他訊息照常送。
- 套件安裝與 rootless Docker 的稽核紀錄另有過濾，見 [onboard/](../onboard/README.md#不送-nas-的重複紀錄)。
- 同時把節點時區設成 `Asia/Taipei`(`--timezone` 可改,`none` = 不改),紀錄時間才會一致。

## 目錄

- [NAS 端(網頁，只做一次)](#nas-端網頁只做一次)
- [節點端](#節點端)
- [腳本做了什麼](#腳本做了什麼)
- [看紀錄](#看紀錄)
- [會寄信的事件](#會寄信的事件)
- [寄信白名單](#寄信白名單)
- [到期日提醒](#到期日提醒)
- [檔案權限檢查](#檔案權限檢查)
- [測試寄信](#測試寄信)

## NAS 端(網頁，只做一次)

1. **共用資料夾**:建立 `syslog`。
   - 放在 HDD 鏡像的儲存池，精簡配置，設配額上限(例如 100 GB)。
   - 權限只給管理員。
   - 屬性：不開資源回收筒、隱藏網路磁碟。
   - 獨立權限 → Windows 特殊權限：刪掉預設的 Everyone(畫面上方清單看不到它)。
2. **Syslog 伺服器**:控制台 → 應用服務 → Syslog 伺服器。
   - 啟用。
   - TCP 和 UDP 都開，埠都是 514。節點用 TCP;UDP 給只能送 UDP 的設備。2026-12-29 起開 UDP;Wi-Fi 路由器改送轉送容器的 UDP 5514(改紀錄等級，見 [network/](../network/README.md#syslog))。
   - 記錄檔放在 `syslog / messages`。

3. **寄信通知**(選用):同一頁「電子郵件通知」→ 啟用，嚴重性選 **Err**。收到 Err 以上的紀錄就寄信。
   - 節點只有[寄信白名單](#寄信白名單)裡的程式會以 Err 以上送到 NAS,其他 Err 以上的紀錄送出時降成 Warning,照常保存但不寄信。
   - NAS 不是收到就馬上寄，會定期批次寄出。
   - NAS 的 Syslog 伺服器重新啟動時，節點會記一筆「remote server closed connection」(Err),但只留在節點本機，不送 NAS,所以改 Syslog 設定不會因此收到信。用舊版腳本裝的節點還會送，重跑腳本就會更新。
   - 各通知規則可指定不同的寄件帳號。換帳號後，請對照[測試寄信](#測試寄信)輸出的寄件者與規則設定。

紀錄檔到 50 MB 會改名成 `messages_日期` 另存，**舊檔不會自動刪除**。資料夾的配額滿了就要手動清掉舊檔。

## 節點端

在你的電腦執行:

```sh
bash install-syslog.sh --nas <NAS_NAME> --host <SSH_USER>@<HOST_IP>
```

- `--nas` 建議填 NAS 的 DNS 名稱(例如 `nas.example`),不要填 IP。
  - 名稱原樣寫進節點的 rsyslog 設定，節點每次連線時才查 DNS;NAS 換 IP 或網段時只要改 DNS,節點不用重跑。
  - 節點要查得到這個名稱(`getent hosts <NAS_NAME>` 有結果)。查不到時紀錄先暫存在節點，查得到後自動補送。
  - 也可以填 IP,但 NAS 換 IP 後每台節點都要重跑。
  - 填的是你電腦 `~/.ssh/config` 裡的 Host 名稱時，會換成它的 `HostName`;那裡寫的是 IP,節點設定就會是 IP。
- 登入的帳號要能 sudo。
- 多台機器:`--host a@IP1,a@IP2`。
- 跑完會送出一則測試紀錄，可以到 NAS 的 Syslog 檢視器確認。

在節點上檢查狀態:

```sh
bash install-syslog.sh check
```

在節點上直接設定這一台:

```sh
sudo bash install-syslog.sh here --nas <NAS_NAME>
```

已經用 IP 設定過的節點，改用名稱重跑一次即可，只會改寫 `90-nas-syslog.conf` 的目的地;還在暫存佇列裡的紀錄會送到新的目的地。已開啟稽核轉送的節點，目的地或埠改變後也要重跑 `sudo bash onboard/host-audit.sh here`，告警才會送到新的目的地。

移除(停止送紀錄;rsyslog 和 NAS 上已收到的紀錄都保留)。安裝時改過的時區**不會還原**,要改回就執行 `sudo timedatectl set-timezone <原本的時區>`:

```sh
bash remove-syslog.sh --host <SSH_USER>@<HOST_IP>
```

## 腳本做了什麼

- 沒有 rsyslog 就先安裝。
- 寫入 `/etc/rsyslog.d/90-nas-syslog.conf` 和下方的 systemd drop-in。移除時會刪除這兩個檔案和暫存佇列。
- 寫入後先用 `rsyslogd -N1` 檢查。檢查沒過就還原，不會把節點本身的紀錄弄壞。
- 重跑時設定沒變就不會修改。
- 系統時間沒有和校時伺服器同步時顯示警告，不會改校時設定。用 `timedatectl` 查看原因。

## 看紀錄

- **NAS 網頁**:Syslog 伺服器 → Syslog 檢視器。
- **SSH 到 NAS**:`/share/<磁碟區>/syslog/messages`,用 `grep 主機名稱` 篩選某台節點。

## 開機順序與已知限制

安裝時會比對並更新 `/etc/systemd/system/rsyslog.service.d/10-nas-network-online.conf`，讓 rsyslog 要求並排在 `network-online.target` 之後啟動。`check` 會顯示內容，移除腳本會刪除它。有 systemd 時，寫入或刪除後都會重新載入設定。

只有啟用 wait-online 服務（例如 NetworkManager-wait-online）的主機才會真的等網路就緒。否則開機或 apt 升級時仍可能解析失敗。rsyslogd 的重試錯誤（含 `cannot resolve hostname` 和 8.2312 的 `seems to have closed connection`）只留本機，NAS 仍會收到 suspended 和 resumed。

NAS 端關閉 TCP 連線（例如重新啟動 Syslog 服務）後，節點送出的第一筆紀錄可能遺失，不會進入暫存佇列，也不會補送。之後的紀錄會正常傳送。目前不處理。若要避免遺失，須改用有確認機制的傳輸協定（RELP）。目前尚未查證 NAS 內建的 Syslog 伺服器是否支援 RELP。

rasdaemon 的 extlog 是 x86 功能，ARM 不支援。rasdaemon 沒有逐事件開關，因此只排除 `Can't get traces from ras:extlog_mem_event` 和 `Can't get ras:extlog_mem_event traces`，mc_event、aer_event 照常轉送。

## 會寄信的事件

NAS 的 Syslog 伺服器只對嚴重性 Err 以上(≤3)寄信，NAS 端沒有合併或限流設定，頻率由各來源自己控制。

| 類別 | 路徑 | 寄信條件 | 合併規則 |
|---|---|---|---|
| 節點系統紀錄 | 各節點 rsyslog([`install-syslog.sh`](install-syslog.sh)) | 只有[寄信白名單](#寄信白名單)裡的程式的 Err 以上紀錄;其他程式(含 kernel 的硬碟錯誤、服務啟動失敗)降成 Warning,只保存不寄信 | 斷線重試錯誤、已知雜訊只留在節點本機(見上方「節點端」) |
| 重要設定異動 | [`onboard/host-audit.sh`](../onboard/host-audit.sh) | sudo、帳號、SSH、authorized_keys、登入驗證、防火牆、稽核設定被寫入或改屬性(明細見 [onboard/README.md](../onboard/README.md#會寄信的重要異動))。 | 同主機 5 分鐘只寄第一筆，其餘只記錄 |
| 一般檔案異動 | [`onboard/host-audit.sh`](../onboard/host-audit.sh) | 不寄信(`authpriv.info`,只保存) | 不適用 |
| SSH、sudo 登入 | [`login-watch/`](../login-watch/) | 10 分鐘內連續失敗 3 次，或告警後登入成功 | 依來源 IP、目標主機、帳號與類型分組，發生與恢復各一封，最後一次失敗後 30 分鐘無活動就靜默重設 |
| 節點紀錄中斷 | [`syslog-watch/`](../syslog-watch/) | TCP 可連線但 NAS 預設滿 120 分鐘未收到紀錄，恢復收件時也通知 | 中斷與恢復各寄一次，同輪同類通知合併 |
| 容器與路由器紀錄 | [`log-forwarder/`](../log-forwarder/) | 不寄信：Err 以上一律降成 Warning,只保存 | 不適用 |
| Wi-Fi 登入失敗與恢復 | [`radius/`](../radius/) | 同帳號或同裝置在 `WIFI_FAIL_WINDOW`（預設 10 分鐘）內失敗超過 `WIFI_FAIL_LIMIT`（預設 5）次只寄 1 封，跨時段不重寄。連結的裝置登入成功（只連結帳號時為該帳號成功）寄 1 封恢復信。不再失敗也沒有成功登入，滿 24 小時靜默結束，不寄恢復信。 | 每段時間帳號與裝置各最多寄 `WIFI_ALERT_MAX`（預設 3）封新事件信。超額各寄一次暫停通知，被擋下的事件只記 Notice，不寄恢復信或摘要。 |
| 服務監控 | [`monitor/zabbix/`](../monitor/zabbix/) | DNS 沒回答或回答錯誤、監控代理離線等，嚴重性 ≥ `ALERT_MIN_SEVERITY`(預設 average)，恢復也寄。例如 `Lab DNS down: no answer since 08:00.`、`Lab DNS up: answering again since 08:30 (problem since 2024-01-01 08:00).`。啟用憑證監控後的範例為 `Certificate expiring: node-01:443 expires in less than 30 days (seen 08:00).` | 發生 1 則、未恢復前不重送、恢復 1 則帶發生時間 |
| 機器下線/恢復 | [機器下線告警](../monitor/zabbix/README.md#機器下線告警可替換監控工具) → NAS Syslog (`daemon.err`) | 每 1 分鐘檢查一次 node-exporter TCP 埠，連續 3 次無回應就寄信，恢復也寄。例如 `Host down: node-01 has not responded since about 08:00 (3 checks, 3 min).`、`Host up: node-01 responding again since 09:30 (problem since 2024-01-01 08:00).` | 發生 1 則、未恢復前不重送、恢復 1 則帶發生時間 |
| 跳板公司路由同步 | [`gateway/`](../gateway/) | 同步連續失敗達 `FAIL_ALERT`（預設 5 次）及告警後首次恢復時各記一筆 `daemon.err` | 每段連續失敗只寄一封發生信與一封恢復信，未達門檻就恢復則不寄信 |
| 跳板分流還原 | [`jump/split-routing.sh`](../jump/split-routing.sh) | 還原時改回原設定失敗，或還原後出口規則沒有載入。例如 `Jump restore failed: <uplink> could not be reverted to its original settings.`、`Jump restore done, but the egress firewall rules are not loaded.` | 每次發生一筆 |
| LDAP 新帳號歡迎信 | [`welcome-mail/`](../welcome-mail/) | LDAP 連線連續失敗三次、寄信失敗、NAS 拒絕分享帳號登入（含要求兩步驟驗證）及恢復、狀態或設定檔讀寫失敗、服務異常停止 | 登入遭拒時先寫入 `fault-login`，恢復時先刪除，各通知一次。試登入遇到其他錯誤時，寄信前算寄信失敗，同步完成時只印出原因。寄信失敗與其他故障分開記錄，同一故障種類只通知一次。寄信成功後清除寄信故障，其餘故障在同步完成後清除。狀態目錄無法寫入時每次重啟前等待 3600 秒，最多約每小時一筆 |
| 到期日提醒 | [`expiry-reminder.sh`](expiry-reminder.sh) | 到期項目剩 30 天(16 到 30 天)、剩 15 天(0 到 15 天)時各一筆 | 每個項目的每個時間點只寄一次;漏跑時下次執行補寄一筆 |
| 檔案權限檢查 | [`perm-check.sh`](perm-check.sh) | 不寄信:以 Warning 直接送 NAS,只保存 | 權限過寬、無法檢查或清單格式錯誤時，每天各記一筆 |

## 寄信白名單

原則：只有刻意設計的告警來源會寄信，其他 Err 以上的紀錄只保存。告警來源自己控制寄信次數(發生時 1 封、之後不重複，恢復時 1 封)。

- 名單在 [`alert-tags.conf`](alert-tags.conf),一行一個程式名稱(syslog tag,例如 `logger -t lab-uplink` 的 `lab-uplink`)。
- 節點的 rsyslog 轉送到 NAS 時:
  - 程式名稱在名單內的 Err 以上紀錄照原等級送出，NAS 寄信。
  - 其他 Err 以上的紀錄照樣全部送出，只把等級改成 Warning(facility 不變),NAS 保存但不寄信。
  - Warning 以下的紀錄不受影響。
- 名單檔不存在、是空的或有不合法的名稱(只能用英數字和 `._-`)時，安裝腳本中止，不修改節點。
- 轉送容器([`log-forwarder/`](../log-forwarder/))不讀這份名單：容器與路由器的紀錄一律不寄信。刻意設計的告警都不經過轉送容器。
- 限制：名單只管經過節點 rsyslog 和轉送容器的紀錄。直接以 Err 送到 NAS 514 埠的程式，以及還沒用新版腳本重跑的節點，仍會照原等級寄信。

為什麼在節點端做，不在 NAS 端做:

- NAS 的寄信規則只看嚴重性：設定檔 `/etc/config/syslog_server.conf` 只有 `alert mail severity`,QTS 的 `rsyslog_util` 產生的規則是 `if ($syslogpriority <= '<嚴重性>') then` 寄信，不能依程式名稱篩選(已確認)。
- `/etc/rsyslog.conf` 每次啟動或套用設定時由 QTS 重新產生，自己加的規則會被覆蓋;內建的篩選器只能把紀錄另存一個檔或丟掉，不能「保存但不寄信」(見 [log-forwarder/README.md](../log-forwarder/README.md))。
- 節點端的轉送設定本來就由腳本管理，改名單後重跑腳本即可，有測試涵蓋。

目前的告警來源:

| 程式名稱 | 來源 | 送到 NAS 的路徑 |
|---|---|---|
| `lab-uplink` | 跳板主機的外網監測 | 節點 rsyslog(經過白名單) |
| `corp-routes` | 跳板公司路由同步([`gateway/`](../gateway/)) | 節點 rsyslog(經過白名單) |
| `lab-split` | 跳板分流還原([`jump/split-routing.sh`](../jump/split-routing.sh)) | 節點 rsyslog(經過白名單) |
| `nas-crit-change` | 重要設定異動([`onboard/host-audit.sh`](../onboard/host-audit.sh)) | 自己的轉送設定，直接送 NAS |
| `zabbix-alert` | 服務監控([`monitor/zabbix/`](../monitor/zabbix/)) | 直接送 NAS |
| `wifi-radius` | Wi-Fi 登入失敗([`radius/`](../radius/)) | 直接送 NAS |
| `welcome-mail` | LDAP 新帳號歡迎信的故障([`welcome-mail/`](../welcome-mail/)) | 直接送 NAS |
| `login-watch` | SSH、sudo 登入失敗與恢復（[`login-watch/`](../login-watch/)） | 直接送 NAS |
| `syslog-watch` | 節點紀錄中斷與恢復([`syslog-watch/`](../syslog-watch/)) | 直接送 NAS |
| `sim-watchdog` | SIM 路由器自動恢復 | 直接送 NAS |
| `expiry-reminder` | 到期日提醒([`expiry-reminder.sh`](expiry-reminder.sh)) | 直接送 NAS |
| `etcd-backup` | 叢集設定備份超過 24 小時沒送到 NAS 與恢復（程式在叢集的 repo） | 節點 rsyslog(經過白名單) |

直接送 NAS 的來源不經過節點 rsyslog,本來就不受名單影響;列在名單裡是為了集中記錄，以及它們改走節點 rsyslog 時仍會寄信。

新增告警來源:

1. 告警程式自己做到「發生時送 1 筆 Err、之後不重複，恢復時再送 1 筆 Err」(NAS 只對 Err 以上寄信，恢復通知也要用 Err),用固定的程式名稱(例如 `logger -t <名稱> -p daemon.err`)。
2. 在 [`alert-tags.conf`](alert-tags.conf) 加一行 `<名稱>`,並在上表加一列。
3. 走節點 rsyslog 的來源，要在送出告警的節點重跑 `install-syslog.sh`(或 onboard 的 syslog 步驟),名單才會生效;直接送 NAS 的來源不用重跑。

硬碟錯誤:

- NAS 自己的硬碟錯誤不經過 Syslog 伺服器:NAS 的 `/etc/rsyslog.conf` 把 `127.0.0.1` 送進來的紀錄全部丟掉(kernel 的另寫到系統的 kmsg 檔),所以本來就不會由 Syslog 伺服器寄信，這份名單也濾不到。NAS 硬碟、儲存池的告警由 QTS 的通知中心處理(已確認不經過 Syslog;通知中心的規則內容需要管理員權限查看，待確認)。
- 節點的硬碟錯誤(kernel 的 I/O error 等)會保存在 NAS,但不再寄信。

部署或測試時可用 [`mail-pause.sh`](mail-pause.sh) 暫停 NAS 寄信，紀錄照常保存，到期自動恢復。

- 暫停(分鐘預設 30,上限 120):

```bash
bash syslog/mail-pause.sh pause 30 --nas <NAS ssh 名稱>
```

- 立即恢復並刪除暫停狀態檔

```bash
bash syslog/mail-pause.sh resume --nas <NAS ssh 名稱>
```

- 查目前狀態與自動恢復時間:

```bash
bash syslog/mail-pause.sh status --nas <NAS ssh 名稱>
```

暫停與恢復都會修改 NAS 的 `alert mail` 設定，需輸入 NAS 管理員密碼，或用 `--password-file` 指定權限為 600 或 400 的密碼檔。修改前的設定會備份到 `/share/nas-backup/syslog-mail-<動作>-<時間>-<隨機字串>/`。

暫停時，腳本會將恢復時間進位到下一個整分，以 Unix 時間戳記（秒）寫入單一狀態檔 `/etc/config/nas_setup-mail-pause.until`。重複暫停會覆寫到期時間。

暫停時會在 `/etc/config/crontab` 加入每分鐘檢查到期的排程，NAS 上若有舊版排程會換成目前版本；排程載入失敗時不會暫停寄信。到期且恢復寄信成功後才刪除狀態檔，失敗則下一分鐘重試；手動或自動恢復後都會保留這條排程。暫停、恢復與到期檢查不會同時執行(NAS 沒有 `flock` 指令，改用內建 Python3 的 `fcntl.flock` 鎖住 `/var/run/nas_setup-mail-pause.lock`)。不要手動編輯帶 `#nas_setup-mail-pause` 標記的排程。

## 到期日提醒

NAS 每天 09:00 檢查一次本機設定的到期項目，到期前 30 天、15 天各送一筆 Err 到 NAS syslog,觸發告警信。訊息是英文一句，例如 `example-item expires on 2030-01-31 (30 days left).`

- 每個項目的每個時間點只送一次，送過的紀錄在 `expiry-reminder.state`。
- NAS 關機漏跑時，下次執行若已在區間內(例如剩 29 天、30 天那筆還沒送)就補送一筆;第一次設定時已剩 15 天以內，只送 15 天那筆。
- 到期日改了會重新計算。
- 已過期或剩超過 30 天不送。格式錯誤的行會略過，不影響其他項目。
- 送不出去(NAS syslog 沒回應)時不記錄，隔天再送。
- 執行時間落在 [`mail-pause.sh`](mail-pause.sh) 暫停期間時，紀錄照常保存但不會寄信，也不會補寄。

### 安裝(只做一次，重跑不會產生重複排程)

1. 把 `syslog/expiry-reminder.sh`、`syslog/install-expiry-reminder.sh` 複製到 NAS。
2. 在 NAS 上執行，第一個參數是安裝目錄(要在 `/share/` 底下的磁碟區，重開機才不會消失),第二個是 NAS 的 Syslog 伺服器位址(NAS 的區網 IP,不能用 `127.0.0.1`,NAS 會丟掉本機送進來的紀錄):

```bash
sudo bash install-expiry-reminder.sh /share/<磁碟區>/expiry-reminder <NAS 區網 IP>
```

安裝會複製腳本、寫入 `expiry-reminder.conf`、在 `/etc/config/crontab` 加入帶 `#nas_setup-expiry-reminder` 標記的排程。已存在的到期項目與送出紀錄不會被覆蓋。

### 新增到期項目

到期項目只放在 NAS 本機，不進 repo。編輯安裝目錄裡的 `expiry-items.conf`,每行一筆 `名稱|到期日`,日期格式 `YYYY-MM-DD`,空行與 `#` 開頭的行會略過。格式參考 [`expiry-items.conf.example`](expiry-items.conf.example):

```text
example-item|2030-01-01
```

- 名稱用英文，會直接出現在告警信裡。
- 更新到期日時直接改日期，舊的送出紀錄會自動作廢。
- 不需要重新安裝，隔天 09:00 生效。

## 檔案權限檢查

NAS 每天 09:00 檢查本機清單裡的檔案權限。只記錄，不修改受檢的檔案，也不寄信：紀錄以 Warning 直接送 NAS syslog,程式名稱是 `perm-check`,不列入[寄信白名單](#寄信白名單)。

| 紀錄 | 意思 |
|---|---|
| `example-item mode 664 is wider than 640.` | 權限比清單允許的寬(多了任何一個權限位元) |
| `cannot check example-item.` | 檔案不存在或讀不到 |
| `invalid entry on line 2.` | 清單第 2 行格式錯誤 |

權限符合或更嚴時不記錄。紀錄只寫名稱，不寫路徑。

### 安裝(重跑不會產生重複排程)

1. 把 `syslog/perm-check.sh`、`syslog/install-perm-check.sh` 複製到 NAS 上只有管理員能寫的資料夾。排程以管理員身分執行安裝目錄裡的腳本。
2. 在 NAS 上執行，第一個參數是安裝目錄(要在 `/share/` 底下的磁碟區，和步驟 1 的資料夾不同；上層資料夾只有管理員能寫。目錄讓安裝腳本建立；已存在的目錄如果不是執行者擁有，或群組、其他人有任何權限，或裡面的腳本、設定、清單是符號連結或別人的檔案，安裝會直接失敗),第二個是 NAS 的 Syslog 伺服器位址(NAS 的區網 IP,不能用 `127.0.0.1`):

```bash
sudo bash install-perm-check.sh /share/<磁碟區>/perm-check <NAS 區網 IP>
```

3. 編輯安裝目錄裡的 `perm-items.conf`。清單只放在 NAS 本機，不進 repo。每行一筆 `名稱|允許的最寬權限|絕對路徑`,空行與 `#` 開頭的行會略過，格式參考 [`perm-items.conf.example`](perm-items.conf.example)。清單是空的時不檢查任何檔案。名稱用英文。

4. 立即檢查一次，到 NAS 的 Syslog 檢視器搜尋 `perm-check`:

```bash
sudo bash /share/<磁碟區>/perm-check/perm-check.sh
```

### 移除

在 NAS 上刪掉排程、重新載入，再刪安裝目錄:

```bash
sudo sed -i '/#nas_setup-perm-check$/d' /etc/config/crontab
sudo crontab /etc/config/crontab
sudo rm -r /share/<磁碟區>/perm-check
```

## 測試寄信

`nas-mail-test.sh` 讓 NAS 的通知中心寄一封測試信，效果和網頁上 通知中心 → 寄件者設定 → 電子郵件 →「傳送測試信」相同。不用登入網頁(不用兩步驟驗證),不改任何設定。

在你的電腦執行:

```bash
syslog/nas-mail-test.sh --nas <NAS 的 SSH 名稱> --dry-run   # 只檢查寄件者、收件者讀得到
syslog/nas-mail-test.sh --nas <NAS 的 SSH 名稱>             # 寄出測試信
syslog/nas-mail-test.sh --nas <NAS 的 SSH 名稱> --to <信箱>  # 寄給指定信箱
```

- SSH 帳號要在 NAS 的 administrators 群組，用 SSH 金鑰登入。
- 只測系統預設的寄件者，沒有才用第一個啟用中的寄件者。換帳號後，請確認輸出的寄件者與通知規則使用的帳號相同。
- 收件者：不給 `--to` 就用通知中心設定的第一個電子郵件收件者。
- 結果:`成功` = NAS 已寄出，請到收件匣確認;`失敗` 會顯示 NAS 回報的狀態碼，到 通知中心 → 寄件者設定 檢查。結束碼 0 成功、1 失敗、2 參數錯誤、3 SSH 連不到。
- 輸出只有寄件者、收件者和結果;NAS 回傳的其他欄位(含加密過的認證資料)不會印出。
- 測試信不會寫進通知中心的記錄(`/var/log/nc.log`、通知記錄)。
- 做法：腳本透過 SSH 在 NAS 上用內建的 Python 2.7,呼叫通知中心背景程式(ncd)的本機介面，和網頁按鈕走同一條路。`/usr/sbin/sendmail` 不使用通知中心的 Gmail OAuth 授權，用它測會失敗(`invalid_grant`),不代表通知中心寄不出去。
