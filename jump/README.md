# jump:跳板機(閘道)

跳板機同時接實驗室網路、公司網路與一條上行(例如手機熱點)。`split-routing.sh` 讓實驗室與跳板機自己的一般上網都走上行,只有公司網段與公司網域解析出的位址走公司側網卡;上行斷線、規則沒載入、網卡換名時,一般流量也不會經過公司(fail-closed)。

每個功能是一個模組(`egress.sh`、`guard.sh` 等),一鍵設定 `setup.sh` 依序呼叫各模組。`split-routing.sh` 保留原本的參數與行為,內部轉呼叫 `setup.sh` 與模組。

## 目錄

- [設計](#設計)
- [模組](#模組)
- [設定檔](#設定檔)
- [一鍵設定 setup.sh](#一鍵設定-setupsh)
- [使用](#使用)
- [公司端 SSH 切換](#公司端-ssh-切換)
  - [從公司連進實驗室](#從公司連進實驗室)
- [從手動安裝接手](#從手動安裝接手)
- [還原](#還原)
- [檢查](#檢查)
- [安裝的檔案](#安裝的檔案)
- [NAS 與節點](#nas-與節點)
- [mDNS](#mdns)
- [已知限制](#已知限制)
- [測試](#測試)

## 設計

三個 nft table,各自獨立:

| table | 載入時機 | 做什麼 |
|---|---|---|
| `inet lab_egress` | 開機,NetworkManager 之前 | 從 `UPLINK_IF`、`CORP_IF` 進來的轉送只放行已建立的連線;其他只看「要從 `CORP_IF` 出去」的封包:回應方向放行;舊網段拒絕;`corp_static`(`CORP_NETS`)與 `corp_dyn` 放行;其他 TCP 回 reset,其他回 admin-prohibited。`output` 另外放行 DHCP、廣播/多播、ICMPv6。只用 `CORP_IF` 這個名稱,不依賴其他網卡 |
| `inet lab_split` | `lab-split.service`、網卡換名時 | 只看從實驗室網卡進來的轉送:已建立的連線、實驗室內互轉放行;IPv6、舊網段拒絕;往 `CORP_IF` 只放行 `corp_static` 或有 `MARK` 的封包;往 `UPLINK_IF` 放行;其他拒絕 |
| `inet lab_guard` | 開機 | 入站防護:`CORP_IF` 與 `UPLINK_IF` 都只收已建立的連線與 DHCP 回覆，其他新連線(含 SSH)一律丟掉。例外見[公司端 SSH 切換](#公司端-ssh-切換);兩邊都只支援 IPv4,ICMPv6 鄰居探索與 DHCPv6 也會被丟掉;所有非 lo 介面的 udp 67 入站丟掉(跳板機不能在實驗室發 DHCP) |

- `lab-egress.service` 失敗時(例如規則檔壞掉)由 `OnFailure=` 啟動 `lab-egress-failsafe.service`:載入最小的 `inet lab_failsafe`,所有往 `CORP_IF` 的轉送與本機封包都丟掉(只放行 DHCP);連這個都載入失敗就把 `CORP_IF` 關掉。這時公司網段也連不到，修好後重跑 `here`:會停掉備援 unit、刪掉 `lab_failsafe`,之後 `lab_egress` 再失敗時備援仍會觸發。
- `lab_egress` 是底層保護:上行斷線時預設路由退回公司側,封包到 `CORP_IF` 就被拒絕。`lab_split` 是第二層:只有它、沒有 `lab_egress` 時,沒有 mark 的非公司封包照樣被拒絕。
- 實驗室網卡依 `LAB_MAC` 找出目前的名稱(USB 網卡會換名),網卡換名時由 NetworkManager dispatcher 重新載入 `lab_split`,同時重寫 `LAB_DHCP_CONF`(`no-dhcp-interface=` 目前名稱與舊名稱,讓 NM 的 shared 模式不在實驗室發 DHCP;內容相同時不改寫)。
- 公司網域(`CORP_DOMAIN`)由 NM 的 dnsmasq 轉給 `CORP_DNS`,回答的 A 紀錄寫進 `lab_egress` 的 `corp_dyn`;其他名稱有 `NAS_IP` 時轉給 NAS 的 DNS(不寫入 `corp_dyn`),沒有就回 REFUSED。`corp_dyn` 放在 `lab_egress`,`lab_split` 重載不會清空它。
- `corp_dyn` 的目的地在 prerouting(從 `CORP_IF`、`UPLINK_IF` 進來的不打)與 output 打上 `MARK`,policy routing(`fwmark MARK → table TABLE`,table 裡 `default via CORP_GW dev CORP_IF`)讓它走公司側;跳板機自己的這類封包在公司側做 masquerade。
- 路由:上行連線改成預設路由(`UPLINK_METRIC`,比公司側 DHCP 的小)、DNS 用 `UPLINK_DNS`、`dns-search ~.`;Wi-Fi 上行會關閉省電。公司側的靜態路由、table 與規則寫在 netplan(`CORP_IF` 由 netplan 產生 NM 設定),搜尋網域 `~CORP_DOMAIN` 讓 resolved 只把公司網域交給公司 DNS。
- DNS 優先順序:NM 會替有預設路由的連線自動加上 `~.`,公司側也有 DHCP 預設路由(metric 較大),所以兩邊都會變成預設 DNS。公司側用 netplan passthrough 設 `ipv4.dns-priority`(`CORP_DNS_PRIORITY`),上行設 `UPLINK_DNS_PRIORITY`,數字小的上行拿到 `~.`。不要用負數:負數會讓公司側的 `~CORP_DOMAIN` 被蓋掉。
- 公司側使用 DHCP 時，設 `CORP_ADDR=auto`。即使對方不在 `CORP_NETS`，本機以公司側位址回覆 ping 或 SSH 時也會經 `CORP_IF` 送出。一般未綁定來源的流量與實驗室轉送沿用原本的分流規則，無須擴大 `CORP_NETS`。
- 固定 IPv4 和 `auto` 都由 netplan 在 `SRC_TABLE` 加入 `default via CORP_GW`。固定 IPv4 的來源規則也由 netplan 管理。`auto` 則由 `here` 立即執行一次 dispatcher，之後每逢 `CORP_IF` 的 `up` 或 `dhcp4-change`，讀取第一個 scope global IPv4，以 `SRC_PRIORITY` 更新 `from <目前位址> lookup SRC_TABLE`。`down` 時刪除規則。`check` 會核對目前位址、優先順序和路由表，沒有位址也會報錯。
- `MARK` 在 nft 用十六進位,netplan 用十進位,都由同一個鍵算出。
- 不要 enable `nftables.service`:它的 `/etc/nftables.conf` 通常第一行是 `flush ruleset`。

## 模組

模組都在 `jump/`,共用的設定讀取、依 `LAB_MAC` 找網卡、備份與安裝檔案放在 `jump/lib/common.sh`(只被載入,不單獨執行)。每個模組可以單獨執行,也可以被 `setup.sh` 載入後呼叫;單獨執行時讀同一份設定檔(`--config`),沒有自動還原計時器,也不接受 `--dry-run`、`--takeover`、`--full`(要預覽用 `render` 或 `setup.sh here --dry-run`)。

| 模組 | here | check | remove |
|---|---|---|---|
| `egress.sh` | 安裝並載入 `lab_egress`、`lab_failsafe` 規則與服務 | `lab_egress` 已載入 | 停用並移除 `lab_egress`、`lab_failsafe`、服務與規則檔(`lab-split.service` 留著;整體 `remove --full` 才會一起刪) |
| `guard.sh` | 安裝並載入 `lab_guard` 與服務 | `lab_guard` 已載入 | 停用並移除 `lab_guard`(公司側與上行入站不再被擋) |
| `split.sh` | 安裝 `lab-split.service`、dispatcher 與整個模組目錄,載入 `lab_split`;另有 `load`(服務與 dispatcher 用) | 找得到實驗室網卡;`lab_split` 用到實驗室網卡與上行;實驗室轉送的一般流量經上行 | 停用 `lab-split.service`,移除 `lab_split` 與 dispatcher |
| `corp-route.sh` | 安裝公司側 netplan 與來源路由 dispatcher,套用 netplan | 公司網段、有 mark 的流量經公司側;來源規則、fwmark 規則存在 | 移除 netplan 檔與 dispatcher,改回備份的 netplan,清掉規則與路由表 |
| `uplink.sh` | 上行連線改成預設路由與預設 DNS;另有 `uplink-check` | 上行網段沒有重疊;一般流量經上行;上行是預設 DNS | 上行連線改回備份的原設定 |
| `corp-dns.sh` | 安裝公司網域的 dnsmasq 設定 | 公司側不是預設 DNS | 移除 dnsmasq 設定 |
| `admin-sshd.sh` | 安裝管理帳號 sshd drop-in,通過 `sshd -t` 才重新載入 | `sshd -T` 結果符合 drop-in | 移除 drop-in 並重新載入 sshd |
| `gateway.sh` | 切到 SIM 閘道(`jump-gateway.sh apply`) | `jump-gateway.sh check` | 切回手機熱點(`jump-gateway.sh rollback`) |
| `corp-ssh.sh`(既有) | `install` | `status` | 尚未提供 |
| `mdns-lab.sh` | `here` | `check` | `remove` |

- 有 `render` 的模組可以 `--out 目錄` 只產生自己的檔案;各模組 render 合起來和 `split-routing.sh render` 逐檔相同。
- 單獨的 `remove` 是給單一模組用的。整體還原請用 `setup.sh remove` 或 `split-routing.sh remove`:它和以前一樣不移除 `lab_guard` 與 sshd drop-in。
- 單獨執行 `uplink.sh remove` 會清掉 `/var/lib/lab-split/backup` 連結,要先跑 `corp-route.sh remove` 才還原得到備份的 netplan。
- 防火牆維持三個獨立的 table 與模組:`lab_egress`(公司側只出公司)、`lab_guard`(入站防護)、`lab_split`(實驗室轉送分流)。

## 設定檔

格式是每行 `KEY=值`,值不能有引號、`$`、`;`、反斜線。複製範例後填入實際的值,`jump/split-routing.conf` 不進 repo:

```bash
cp jump/split-routing.conf.example jump/split-routing.conf
```

| 鍵 | 用途 | 預設 |
|---|---|---|
| `CORP_IF`、`CORP_CON` | 公司側網卡、它的 NM 連線名稱 | `eth0`、必填 |
| `CORP_GW` | 公司側閘道(公司 DHCP 換閘道時要跟著改) | 必填 |
| `CORP_DHCP` | `yes` 時公司側 netplan 加上 `dhcp4: true` 與 `optional: true`,給公司側網卡沒有其他 netplan 設定 DHCP 的主機用 | `no` |
| `CORP_NETS` | 走公司側的網段,逗號分隔 | 必填 |
| `OLD_LAB_NETS` | 明確拒絕的網段(例如舊實驗室網段,可在 `CORP_NETS` 內) | `none` |
| `CORP_DOMAIN` | 公司網域,逗號分隔,含子網域 | 必填 |
| `CORP_DNS` | dnsmasq 問公司網域的上游(`IP` 或 `IP#埠`) | `127.0.0.53`(resolved) |
| `NAS_IP` | 非公司名稱轉給 NAS 的 DNS(`IP` 或 `IP#埠`);`none` = 回 REFUSED | `none` |
| `LAB_MAC`、`LAB_CON`、`LAB_NET` | 實驗室網卡的 MAC、NM 連線名稱、實驗室網段 | 必填 |
| `LAB_LEGACY_IF` | 實驗室網卡的舊名稱,也寫進 `LAB_DHCP_CONF` | `enx<MAC>`,`none` = 不寫 |
| `LAB_DHCP_CONF` | NM shared 模式的 dnsmasq 設定 | `/etc/NetworkManager/dnsmasq-shared.d/lab.conf` |
| `LAB_IF_WAIT` | 找實驗室網卡最多等幾秒 | `30` |
| `UPLINK_IF`、`UPLINK_CON` | 上行網卡、NM 連線名稱 | `wlan0`、必填 |
| `UPLINK_METRIC` | 上行預設路由的 metric | `50` |
| `UPLINK_DNS` | 上行使用的公開 DNS,逗號分隔 | 必填 |
| `UPLINK_AVOID_NETS` | 上行網段不能重疊的其他網段(例如公司側網卡所在網段);`CORP_NETS`、`LAB_NET` 一定會檢查 | `none` |
| `UPLINK_DNS_PRIORITY`、`CORP_DNS_PRIORITY` | 上行、公司側連線的 `ipv4.dns-priority`(數字小的拿到 `~.`,要正數) | `50`、`200` |
| `DNS_WAIT` | 套用後最多等幾秒讓 DNS 預設路由移到上行 | `15` |
| `MARK`、`TABLE` | policy routing 的 fwmark(小寫十六進位)與路由表編號(1–252) | `0x10000000`、`216` |
| `CORP_ADDR` | `none` 停用來源路由，`auto` 追蹤公司側 DHCP 位址，也可填固定 IPv4 | `none` |
| `SRC_TABLE`、`SRC_PRIORITY` | 上面那條來源規則用的路由表與優先順序，請保留給這條規則專用，兩者都不能和 `TABLE` 相同 | `217`、`215` |
| `ADMIN_USER` | 管理帳號;有值時安裝 sshd drop-in `50-<帳號>.conf`(見[使用](#使用)),`none` = 不安裝 | `none` |
| `ROLLBACK_MIN` | 自動還原的分鐘數 | `10` |
| `SETTLE_SEC` | 重新連線後等幾秒再檢查 | `3` |

分流設定檔中控制公司端登入的舊選項已經移除：設定檔裡還有 `CORP_SSH_SRC`、`CORP_LOGIN_GROUPS`、`CORP_LOGIN_HOSTS`、`GUARD_TCP_PORTS`、`GUARD_UDP_PORTS` 時會直接停止，刪掉這幾行再執行。以前開過公司端登入的跳板機，另外確認 `/etc/ssh/sshd_config.d/` 沒有其他檔案還留著公司來源的 `Match` 區塊(例如換過 `ADMIN_USER`,舊的 `50-<帳號>.conf` 不會被覆寫)。

## 一鍵設定 setup.sh

```bash
sudo bash jump/setup.sh here --config jump/split-routing.conf --dry-run
sudo bash jump/setup.sh here --config jump/split-routing.conf
sudo bash jump/setup.sh check --config jump/split-routing.conf
sudo bash jump/setup.sh confirm
```

- `here` 的核心步驟和 `split-routing.sh here` 完全相同(見[使用](#使用)):先排 `ROLLBACK_MIN` 分鐘後的自動還原,依序 egress → guard → corp-route → uplink → split → corp-dns → admin-sshd,任一檢查失敗立刻還原。
- 核心步驟完成後才做:
  - `corp-ssh.sh install`:`ADMIN_USER` 是 `none` 時跳過。公司來源用 `--corp-nets any` 或逗號分隔的網段;沒給時沿用 `/etc/lab-corp-ssh.conf` 的設定,兩者都沒有就跳過並提示;格式不對時在任何修改之前就停止。安裝不改變記錄的 `allow`/`deny`;但核心步驟會重載 `lab_guard` 與 sshd 設定,原本是 `allow` 時公司端連入會暫時關閉,完成後要再執行 `lab-corp-ssh allow`。`--dry-run` 時 sshd drop-in 還沒安裝,只列出會執行的指令。
  - `mdns-lab.sh here`:`jump/` 裡沒有 `mdns-lab.sh` 時跳過並提示。
  - 這兩步失敗時結束碼非零,但不還原網路設定;自動還原計時器也只還原核心步驟,不會動到 corp-ssh 與 mDNS。
- **已切到 SIM 閘道時拒絕執行。** `/var/lib/lab-split/jump-gw-state` 存在(`jump-gateway.sh apply` 之後,含已 `confirm`)時,`setup.sh here`、`split-routing.sh here` 與每個模組單獨的 `here` 都會停止(含 `--dry-run`)。先執行 `jump-gateway.sh rollback` 再重跑。這個連結已失效時 `rollback` 不會刪它,確認已不在 SIM 閘道後手動刪除。`check`、`load`、`confirm`、`remove` 不受影響。
- `check` 印出核心檢查,有 `mdns-lab.sh` 時接著跑它的 `check`。
- `remove` 先執行 `mdns-lab.sh remove`(有的話,失敗只警告、結束碼非零,仍繼續),再做和 `split-routing.sh remove` 相同的還原。corp-ssh 不會被移除。
- `split-routing.sh` 的 `here`、`check`、`remove` 只做核心步驟,不會帶出 corp-ssh 與 mDNS。
- `setup.sh` 要從 repo 的 `jump/` 執行:安裝到 `/usr/local/lib/lab-split/` 的副本沒有 `corp-ssh.sh`、`mdns-lab.sh`,只給服務、dispatcher 與自動還原用。

## 使用

先確認上行已連線,再在跳板機上:

```bash
sudo bash jump/split-routing.sh here --config jump/split-routing.conf --dry-run
sudo bash jump/split-routing.sh here --config jump/split-routing.conf
```

`here` 依序:

1. 檢查上行已連線(`nmcli` 狀態 100)、上行網段沒有和公司/實驗室網段重疊、依 MAC 找到實驗室網卡。
2. 產生所有檔案,nft 規則先過 `nft -c`。
3. 第一次執行時備份 nft 規則、`ip rule`、路由表、`/etc/netplan` 與上行連線的原設定到 `/var/lib/lab-split/backup-<時間>`(`/var/lib/lab-split/backup` 指向它)。重跑時保留第一次的備份,不覆蓋。
4. 安裝檔案。內容不同時，原檔備份到 `/var/lib/lab-split/bak/<原路徑>.bak-<日期>`(權限 600);不放在原目錄，因為 `dnsmasq-shared.d`、`dispatcher.d` 裡的檔案會被載入或執行。
5. 用 `systemd-run` 排 `ROLLBACK_MIN` 分鐘後自動執行 `remove`。
6. 載入 `lab_egress`、`lab_guard`,套用 netplan(`nmcli device reapply`),修改上行連線。
7. 檢查預設路由經上行、fwmark 規則與 table;最多等 `DNS_WAIT` 秒,`CORP_IF` 不是預設 DNS、`UPLINK_IF` 是,而且 `CORP_IF` 仍保有 `~CORP_DOMAIN`;再載入 `lab_split`、安裝公司網域的 dnsmasq 設定、重新啟用實驗室連線。

8. `ADMIN_USER` 有值時，安裝 `/etc/ssh/sshd_config.d/50-<帳號>.conf`,內容如下:
   - 管理帳號只能用 key,不接受密碼或鍵盤互動登入。
   - 預設所有帳號(含管理帳號)只接受 `LAB_NET` 來的連線，其他來源拒絕。公司端例外見[公司端 SSH 切換](#公司端-ssh-切換)。
   - 預設所有帳號(含管理帳號)都不能用 sshd 內建的轉送:`AllowTcpForwarding`、`AllowStreamLocalForwarding`、`AllowAgentForwarding`、`PermitTunnel`、`X11Forwarding` 都是 `no`,所以經跳板機的 `ssh -J`、`-W`、`-L`、`-D`、`-R`、`-A`、`-X` 都不能用。實驗室主機在實驗室網路裡直接連。
   - 這些設定寫在檔案最後的 `Match all`。sshd 對每個設定採用第一個符合的值，所以檔名排在前面的其他 drop-in 如果在 `Match` 區塊裡設了同一項，會蓋過這裡;用 `sudo sshd -T -C user=<帳號>,addr=<來源>,host=x,laddr=<跳板機位址>,lport=22` 確認實際結果(不加 `-C` 不會套用 `Match`)。
   - 真的要暫時開轉送時，有 sudo 的管理員在 `/etc/ssh/sshd_config.d/50-<帳號>.conf` 的 `Match all` 區塊把需要的那一項改成 `yes`,`sudo sshd -t` 通過後 `sudo systemctl reload ssh`。用完改回 `no` 再 reload;reload 不會切斷已經建立的連線(含 ControlMaster),要馬上收回就把那些連線也關掉。再跑一次 `here` 也會改回來。

   寫入後先跑 `sshd -t`,失敗就改回原本的檔案並還原整個套用;通過才 reload sshd。`remove` 不會移除這個檔案(避免管理帳號被鎖在外面)。onboard 的 `admin-account.sh` 與 `admin-rename.sh` 也寫同一個檔名，之後再跑 onboard 的 `admin` 步驟或改管理帳號名稱，會蓋掉它(連同拒絕非實驗室來源與關閉轉送的區塊)，要再跑一次 `here`。

任一步失敗就立刻執行 `remove` 還原。驗證沒問題後在還原期限內執行:

```bash
sudo bash jump/split-routing.sh check --config jump/split-routing.conf
sudo bash jump/split-routing.sh confirm
```

`confirm` 取消還原計時器,並 enable `lab-egress`、`lab-guard`、`lab-split` 三個服務。

建議另外確認(要在實驗室節點上做,腳本做不到):

- 節點連公開網站、`docker pull` 正常,對外位址是上行業者的,不是公司的。
- 節點查公司網域有結果,連得上;跳板機上 `nft list set inet lab_egress corp_dyn` 有這個位址。
- 上行斷線(`nmcli connection down <上行>`)時,節點的一般上網立刻失敗,公司網段仍然可以連;測完重新連上。
- 預設公司側無法連進實驗室與跳板機。

## 公司端 SSH 切換

- 先確認 `lab-guard.service` 已載入，安裝時預設讀取 `/etc/ssh/sshd_config.d/50-<ADMIN_USER>.conf`，可用 `--sshd-dropin` 指定同目錄下其他設定檔的完整路徑。檔案必須存在，且 `Match User <ADMIN_USER> Address *,!<LAB_NET>`、`Match User *,!<ADMIN_USER> Address *,!<LAB_NET>` 和 `Match all` 各須恰好一行。請換成現場的網卡、IPv4 網段和帳號。`--corp-nets` 以前可省略，現在必填，沿用省略此選項的舊指令重裝會直接報錯。可填 `any` 或逗號分隔的 IPv4 CIDR 清單。所有網段的前綴長度須至少為 8。
- 請把 `corp-ssh.sh` 和 `lab-corp-ssh.bash-completion` 放在同一目錄。先預覽，確認後移除 `--dry-run` 再執行。腳本會自行呼叫 `sudo`，安裝時寫入 `/etc/lab-corp-ssh.conf`。

```bash
jump/corp-ssh.sh install --dry-run --corp-if corp0 --corp-nets 198.51.100.0/25,203.0.113.0/28 --admin-user operator --lab-net 192.0.2.0/24
```

- **開放狀態會跨重開機保留。** `allow` 或 `deny` 成功後會將狀態寫入 `/var/lib/lab-corp-ssh/mode`。開機時 `lab-corp-ssh-restore.service` 在 `lab-guard.service` 之後、SSH 啟動前執行 `lab-corp-ssh restore`。只有讀到 `allow` 才開放，檔案不存在或內容無效時一律關閉。還原結果會以 `lab-corp-ssh` 標籤記入 syslog。
- 安裝不變更當下的登入或防火牆規則。升級時會移除舊的 `lab-corp-ssh-reset.service`。若尚無狀態檔，有原始設定備份時初始化為 `allow`，否則為 `deny`。從只允許管理者登入的舊版升級或變更設定前，請先從實驗室端執行 `deny`，安裝完成後再視需要執行 `allow`。舊版已開放 SSH 時，升級後可再執行一次 `allow` 補上 ping 規則，或等下次開機自動還原。
- 指令安裝於 `/usr/local/sbin/lab-corp-ssh`，並在管理者的 `~/bin` 建立連結。`/usr/local/sbin` 也在 `PATH` 中。`~/.profile` 只會在登入時將已存在的 `~/bin` 加入 `PATH`，舊的 shell 請重新登入，或先用完整路徑執行。
- 安裝程式將 Bash 補全檔寫入 `/usr/share/bash-completion/completions/lab-corp-ssh`。啟用 bash-completion 後，按 Tab 可補全子指令、安裝選項及語言。預設顯示英文，`--lang en` 或 `--lang zh` 可放在子指令前後，例如 `lab-corp-ssh status --lang zh` 顯示繁體中文。
- `allow` 期間，nft 放行從公司側網卡（`CORP_IF`）進入的 TCP 22 新連線和 IPv4 ICMP echo-request（ping）。指定公司網段時，`CORP_SSH_NETS` 只限制 SSH 來源，請避開 `LAB_NET`。設為 `any` 時，nft 的放行規則只看公司側網卡，不限來源位址，但 `corp-antispoof` 會先丟掉從該網卡進入且來源屬於 `LAB_NET` 的封包（含 ping）。此時 sshd 將來源不在 `LAB_NET` 的連線視為公司端連線。
- 管理帳號（`ADMIN_USER`）即使在 `allow` 期間也不能從公司端登入，只能從 `LAB_NET` 登入。一般帳號（含 LDAP 使用者）沿用跳板機的認證設定，可用密碼或 SSH 公鑰登入。
- 公司端只開放 SSH 的 `direct-tcpip` 到 `*:22`（`AllowTcpForwarding local` 和 `PermitOpen *:22`）。可用 `ssh -J` 連到跳板機可達的任一主機 TCP 22。實驗室來源仍禁止 TCP 轉送。遠端轉送、隧道、Agent、StreamLocal 與 X11 轉送都維持關閉。公司端不開放 IP 轉送，nft 的 `forward` 規則不變。

```bash
~/bin/lab-corp-ssh allow
```

- `allow` 期間不要重跑 `split-routing.sh here`、`setup.sh here`、`split-routing.sh confirm`、`admin-account.sh` 或 `admin-rename.sh`。請先執行 `deny`。
- `deny` 移除 SSH 與 ping 的放行規則及防偽造規則，從備份還原 sshd 設定，拒絕所有帳號從公司端新登入。既有 SSH 連線（含 ControlMaster）會保留。

```bash
~/bin/lab-corp-ssh deny
```

- `status` 分別顯示 SSH 防火牆規則（`nft`）、ping 規則（`icmp`）和登入設定（`sshd`）。三者不一致時會回傳非零結束碼，請執行 `deny`。連線清單依公司網卡的本機位址篩選，非對稱路由下可能無法準確判斷入站介面。

```bash
~/bin/lab-corp-ssh status
```

### 從公司連進實驗室

管理者執行 `lab-corp-ssh allow` 後，在公司端電腦執行下列指令。請替換帳號和尖括號內的值，並移除尖括號。跳板機和目標主機會分別驗證登入身分，兩邊可以使用不同帳號。

```bash
ssh -J 帳號@<跳板機公司 IP> 帳號@<實驗室主機>
```

常用的連線可以寫進公司端電腦的 `~/.ssh/config`。`lab-jump` 和 `lab-target` 是本機自訂的別名。

```sshconfig
Host lab-jump
    HostName <跳板機公司 IP>
    User <跳板機帳號>

Host lab-target
    HostName <實驗室主機>
    User <實驗室帳號>
    ProxyJump lab-jump
```

存檔後執行 `ssh lab-target`。使用公鑰時，私鑰留在公司端電腦即可。

## 從手動安裝接手

跳板機如果先前是手動安裝的舊版，檔名會不同，例如:

- `/etc/netplan/60-lab-eth0-company.yaml`
- `dnsmasq-shared.d/company-only.conf`
- `/usr/local/sbin/lab-split-rollback`

完整清單在腳本的 `LEGACY`。`here` 找到這些檔案時會列出來並停止，不改任何東西。有兩種做法:

- 先執行舊版自己的還原，再跑 `here`。
- 加 `--takeover` 接手:
  - 舊檔移到 `/var/lib/lab-split/legacy-<時間>/<原路徑>`,並去掉執行權限，然後照常套用。
  - 舊版留下的套用前狀態(`/var/lib/lab-split/backup/state.env`,值可能有單引號)會轉成這支腳本的格式另存一份。之後 `remove` 會還原到舊版套用前的狀態。
  - 舊版的公司側 netplan 如果是公司側網卡唯一設定 DHCP 的檔案，接手前要在設定檔加 `CORP_DHCP=yes`,否則公司側會拿不到位址。

```bash
sudo bash jump/split-routing.sh here --config jump/split-routing.conf --takeover --dry-run
sudo bash jump/split-routing.sh here --config jump/split-routing.conf --takeover
```

- 同名的 unit(`lab-egress`、`lab-guard`、`lab-split`)與 dispatcher 會直接換成新版，原檔備份到狀態目錄。
- `/etc/default/lab-split` 留在原位(上行監控也會讀它)。symlink 只搬走連結，不改它指向的檔案。
- 接手後如果套用失敗而還原，舊檔不會自動放回去;需要的話從 `legacy-<時間>` 手動搬回。

## 還原

```bash
sudo bash jump/split-routing.sh remove --config jump/split-routing.conf          # 保留 lab_egress
sudo bash jump/split-routing.sh remove --config jump/split-routing.conf --full   # 連 lab_egress 一起移除
```

- 移除 `lab_split`、netplan 檔、公司網域的 dnsmasq 設定、dispatcher,刪掉 fwmark 規則與 table。啟用來源路由時也刪除 `SRC_PRIORITY` 規則並清空 `SRC_TABLE`。
- 上行連線改回備份裡的 never-default、metric、DNS 設定;`/etc/netplan` 裡和備份不同的檔案換回備份。
- 預設保留 `lab_egress`(沒載入就重新載入),公司側仍然只出公司;`--full` 才移除它和它的服務。
- `lab_guard` 不會被移除。
- 上行連線改不回原設定，或沒能留住 `lab_egress`(沒有 `--full` 時)會用 `user.err` 送 log,結束碼非零。上行連線改回成功後，會清掉 `/var/lib/lab-split/backup` 這個連結(目錄保留),下次 `here` 重新記錄套用前的狀態。
- `here` 一開始會確認三個 NM 連線名稱都存在，打錯就停止，不會記下空的狀態。
- `--dry-run` 只顯示會做什麼。

## 檢查

`check` 是唯讀的,逐項印出 `OK`/`NG`,有 `NG` 時結束碼非零:`lab_egress`、`lab_guard` 已載入;找得到實驗室網卡,`lab_split` 用到它與 `UPLINK_IF`;上行網段沒有重疊;實驗室轉送的一般流量(`ip route get … iif <實驗室網卡>`)經上行;一般流量(`UPLINK_DNS` 第一個)經上行、`CORP_NETS` 第一段經公司側、有 mark 的流量經公司側;fwmark 規則存在;resolved 的預設 DNS 是上行。

上行重新連線換網段時不會自動檢查,換手機或熱點設定後要重跑 `check`。

## 安裝的檔案

| 檔案 | 用途 |
|---|---|
| `/usr/local/lib/lab-split/split-routing.sh` | 這支腳本(服務與自動還原用) |
| `/usr/local/lib/lab-split/setup.sh`、`lib/common.sh`、各模組 | `split-routing.sh` 載入的模組,`here` 整個目錄一起安裝 |
| `/etc/lab-split/split-routing.conf` | 設定檔(權限 600) |
| `/etc/nftables.d/lab-egress.nft`、`lab-guard.nft` | 底層規則、入站防護 |
| `/etc/nftables.d/lab-egress-failsafe.nft`、`/etc/systemd/system/lab-egress-failsafe.service` | `lab_egress` 載入失敗時的備援 |
| `/etc/systemd/system/lab-egress.service`、`lab-guard.service`、`lab-split.service` | 開機載入 |
| `/run/lab-split.nft` | 目前載入的 `lab_split`(依當下的實驗室網卡名稱產生) |
| `/etc/NetworkManager/dispatcher.d/90-lab-split` | 實驗室網卡換名時重載 |
| `/etc/NetworkManager/dispatcher.d/91-lab-corp-src` | 僅 `CORP_ADDR=auto` 安裝，追蹤公司側 IPv4 |
| `/etc/netplan/60-lab-split.yaml` | 公司側路由、table、fwmark 規則、搜尋網域 |
| `/etc/NetworkManager/dnsmasq-shared.d/corp-dns.conf` | 公司網域轉給 `CORP_DNS`,寫入 `corp_dyn` |

產生的內容可以先用 `render` 看:

```bash
bash jump/split-routing.sh render --config jump/split-routing.conf --out /tmp/lab-split --lab-if <實驗室網卡>
```

## NAS 與節點

- 節點不用改,預設路由仍指向跳板機。
- NAS 的 DNS(由 NAS 管理者在 NAS 上設定,不在這支腳本裡):
  - 公司網域轉給跳板機在實驗室的位址,快取短一點(例如 30 秒),跳板機的 dnsmasq 才看得到查詢並寫入 `corp_dyn`。
  - 其他名稱轉給公開 DNS(經跳板機與上行出去),不要再轉給跳板機:跳板機收到的非公司名稱會轉回 NAS(`NAS_IP`),沒設 `NAS_IP` 時直接回 REFUSED。
  - NAS 自己的系統 DNS 指向 NAS 的 DNS 服務。
- 順序:先套用跳板機,`check` 顯示實驗室轉送的一般流量經上行之後,立刻改 NAS 的 DNS(要在自動還原期限內)。反過來先改 NAS 的話,NAS 問公開 DNS 的查詢會經公司側出去,公司側不放行就會逾時,公開名稱全部查不到。中間公開名稱會短暫查不到。
- NAS 系統 DNS 的次要伺服器可以填公開 DNS:開機時 DNS 容器還沒起來也查得到外部名稱;代價是 DNS 容器停掉時,實驗室與公司名稱查不到。
- NAS 寄信如果經公司的 mail server,套用後會走公司側;建議改成公開服務。

## mDNS

`mdns-lab.sh` 是獨立的模組，在跳板機安裝 avahi,只在實驗室這側廣播 `<hostname>.local`,公司側不廣播。它讀分流設定檔的 `LAB_MAC`、`LAB_IF_WAIT`、`CORP_IF`,其他鍵不看;實驗室網卡的找法和 `split-routing.sh` 相同(依 `LAB_MAC`,最多等 `LAB_IF_WAIT` 秒,要剛好找到一張),另外不能是 `CORP_IF`。

```bash
sudo bash jump/mdns-lab.sh here --config jump/split-routing.conf
bash jump/mdns-lab.sh check --config jump/split-routing.conf
```

- `here`:先從實驗室網卡的 IPv4 位址送 mDNS 查詢(每個 IPv4 位址 3 秒內送 3 次，用網卡編號指定送出的網卡，不從公司網卡送，讀不到位址就停止；別台用單播回到查詢的臨時 port,主機防火牆擋掉這種回應時會查不到別台而照常繼續),確認 `<hostname>.local` 沒有別台回應(本機自己的位址不算),有就停止並列出回應的位址，不遮蔽、不安裝、不改設定。接著安裝 `avahi-daemon`、`libnss-mdns`(已裝就跳過),在 `/etc/avahi/avahi-daemon.conf` 的 `[server]` 設 `allow-interfaces=<實驗室網卡>`。要安裝套件時先停止並遮蔽 `avahi-daemon` 的 service 與 socket(`mask --now`),設定寫好才解除遮蔽並啟用，避免裝好的那一刻在公司側廣播。安裝或寫設定失敗時 avahi 保持停止與遮蔽(不會廣播),修正後重跑 `here` 即可。套件已經裝齊時不會遮蔽，寫設定失敗時 avahi 維持原本的狀態(原本就在執行的依原本的設定繼續廣播，原本沒限制就是所有網卡),錯誤訊息會說明。`here` 會解除這兩個 unit 的遮蔽(含 runtime 遮蔽),管理者原本自己設的遮蔽也一樣。設定有變才重啟 `avahi-daemon`;換設定檔之前先寫 `/var/lib/mdns-lab/restart-pending`,啟動或重啟成功才刪，中途失敗或中斷時重跑照樣重啟。重跑不改任何東西。設定檔用同目錄的暫存檔替換，保留原本的權限。找不到實驗室網卡或找到不只一張時停止，不安裝。
- `check`:唯讀，不送出名稱衝突查詢，逐項印出 `OK`/`NG`:找得到實驗室網卡(不等待)、`avahi-daemon` 執行中且開機啟動、`allow-interfaces` 是實驗室網卡、實驗室網卡有 mDNS 的 multicast MAC、`CORP_IF` 沒有(IPv4、IPv6;讀不到也算 NG)。avahi 的 socket 綁在所有位址的 UDP 5353,用 `ss` 看不出廣播在哪張網卡，所以改看 multicast MAC。實驗室網卡要能 multicast(實體網卡預設可以)。這是間接指標，跳板機有沒有從公司側送出 mDNS 封包，要用 `tcpdump -ni <CORP_IF> -Q out udp port 5353` 確認。
- `remove`:移除 `allow-interfaces`,有變才重啟 `avahi-daemon`;套件不移除，也不解除 `here` 失敗時留下的遮蔽(要放棄就 `sudo systemctl unmask avahi-daemon.service avahi-daemon.socket`)。之後 avahi 會在所有網卡(含公司側)廣播，不要公司側廣播就執行 `sudo systemctl disable --now avahi-daemon.service avahi-daemon.socket`。

```bash
sudo bash jump/mdns-lab.sh remove --config jump/split-routing.conf
```

## 已知限制

- 實驗室網卡換名(例如 USB 網卡)後,`allow-interfaces` 不會自動更新,mDNS 在實驗室側停止廣播，但公司側仍不廣播。要再執行一次 `mdns-lab.sh here`(或 `setup.sh here`)。
- 需要 Ubuntu 24.04 以上:22.04 的 dnsmasq 套件編譯時沒有開 `nftset`,公司網域的位址寫不進 `corp_dyn`。CI 只跑 24.04。
- 全實驗室的一般上網都經過跳板機與上行,任一個壞掉一般上網就斷;公司網段與實驗室內部不受影響。
- `corp_dyn` 沒有逾時,跳板機重開機或重載 `lab_egress` 時清空;在 DNS 快取到期前,不在 `CORP_NETS` 內的公司位址會暫時連不到。
- 跳板機自己經 resolved 查到的公司位址不會寫入 `corp_dyn`,所以跳板機自己只連得到 `CORP_NETS` 與實驗室查過的位址。
- 公司 DHCP 給的搜尋網域仍會帶入(netplan 的 NM 後端不支援 `use-domains: false`),跳板機上的短名稱會被加上公司網域拿去問公司。
- 開機到上行連上之前,一般上網不通,但不會經過公司。
- 上行網段比 `CORP_NETS` 更精確時(例如重疊),那一段公司位址會改走上行,所以 `here` 與 `check` 都會檢查重疊。
- `here`/`remove` 裡 nmcli、netplan、resolved 的實際效果沒有 docker 驗證(測試用替身),所以 `here` 有失敗立即還原與自動還原計時器。

## 測試

```bash
jump/test/run.sh                               # 全部
jump/test/run.sh jump/test/forward.bats        # 單一檔案
UBUNTU=26.04 jump/test/run.sh                  # 換 Ubuntu 版本
```

- 每次用唯一名稱的映像檔、`--internal` 自建網路與容器,結束時刪除,可以平行執行。
- 容器要 `NET_ADMIN`、`SYS_ADMIN`(建 netns)與 `apparmor=unconfined`,只接在自建的 internal 網路上;repo 以唯讀掛載。
- `split-routing.bats`:設定檢查、`render` 內容與 `nft -c`、依 MAC 找網卡與 `lab.conf`、重疊檢查、dnsmasq 公司網域寫入 `corp_dyn` 與其他名稱 REFUSED、`here`/`check`/`remove`/`confirm`(nmcli、netplan、systemctl、systemd-run、resolvectl 用替身)。
- `forward.bats`:容器內用 netns 模擬實驗室、上行、公司三側,公司側與上行都回應同一個「外部」位址,用公司側的計數器判斷有沒有漏出去。
- `mdns-lab.bats`:`mdns-lab.sh` 的安裝順序(先停止並遮蔽、設定好才啟用)、冪等、換掉舊的 `allow-interfaces`、安裝或重啟失敗後重跑、`restart-pending`、runtime 遮蔽、名稱已被別台使用時不做任何變更、`check` 的 NG 情況(含讀不到 multicast 群組)、`remove`(apt、dpkg-query、systemctl 用替身，網卡用 dummy)。
- `characterize.bats`:特徵測試。用固定設定跑 `render`、`here`、`check`、`confirm`、`remove`、dry-run、失敗還原、接手舊版、`load`,把輸出、結束碼、呼叫的指令順序與 `$SR_ROOT` 下的檔案和 `test/golden/` 逐字比對。golden 全部由拆模組前的 `split-routing.sh` 產生,沒有手動修改;另含套用途中指令失敗、預設路由不符、`lab_split` 載入失敗的還原。`/usr/local/lib/lab-split/` 底下的模組檔不和 golden 比對,改成逐檔和 repo 比對,並驗證安裝的副本能自己執行 `load` 與 `remove`。
- `modules.bats`:shellcheck、各模組 render 合起來和 `split-routing.sh render` 相同、各模組單獨的 `here`/`check`/`remove`。
- `setup.bats`:`setup.sh` 的 dry-run、呼叫 corp-ssh 與 mdns-lab 的時機、`remove` 順序。
- `sim-guard.bats`:已切到 SIM 閘道時 `here` 拒絕執行,`check`、`load`、`confirm`、`remove` 照常。
- `hygiene.bats`:用 `test/hygiene.sh` 檢查 `jump/` 沒有註解行、只用 RFC5737 位址(mDNS 群組位址 `224.0.0.251` 例外),再跑 shellcheck。`.gitignore` 裡的 `jump/` 路徑(站點設定檔)不掃，找到問題時只印檔名，不印位址。
- 測試設定故意用和預設不同的網卡名稱、mark、table,任何寫死的值都會被抓到。
- 測試把 `SR_ROOT` 設成暫存目錄,腳本安裝的檔案都放在 `$SR_ROOT` 底下(正式執行時不要設)。setup 完成才設旗標,teardown 沒有旗標就不做事,而且只刪 setup 建立的暫存目錄;nft table、網卡、netns 也只在旗標存在時清理。`guard.bats` 驗證 setup 走 skip 時 teardown 不會動到真實檔案。
- dnsmasq 的設定檔放在 `/etc/NetworkManager/dnsmasq-shared.d/`:容器不受 docker 的 AppArmor 限制時,主機的 dnsmasq AppArmor 設定檔會套用,只能讀這類路徑。

## jump-gateway.sh

SIM 切換由管理端統籌，先讀[部署與 owner 操作手冊](../gateway/README.md)。在跳板機以 root 執行，預設讀 `/etc/lab-split/jump-gateway.conf`，可用 `--config` 覆寫。範例見 [jump-gateway.conf.example](jump-gateway.conf.example)。需 Python 3、PyYAML、NetworkManager 與 systemd。

| 子命令 | 行為 |
| --- | --- |
| apply --dry-run | 只驗證設定並列出預定連線與公司檔案 |
| apply | 先排自動還原，首次保存快照，套用實驗室預設路由、DNS、公司來源規則調整、熱點停用、監控與 send_redirects。驗證失敗立即還原 |
| check | 唯讀驗證 GW、外網、公司路由、DNS，有快照且 `confirm` 尚未成功時，比對 nft、其他 netplan、sshd 及 `/etc/default/lab-split` 的雜湊 |
| strict、strict-off | 啟用或拆除獨立 lab_nohairpin 表和開機服務。開機依 MAC 找實驗室介面，找不到時記錄警告並正常結束。92-lab-nohairpin dispatcher 在相同 MAC 的介面 up 時重載服務，支援 USB 網卡改名。strict-off 和 rollback 都會移除 dispatcher |
| confirm | 取消自動還原計時器，管理端在 strict 成功後執行。舊版已確認且計時器已停止時，重跑會先執行 `check` 的路由與 DNS 驗證（不比對雜湊），通過才補寫 `confirmed` 標記。確認前若受保護設定改變，`check` 會失敗。重跑 `apply` 會重新比對原快照，直到再次確認成功 |
| rollback | 清除確認標記並離線還原本機設定。熱點無法上線時確認 SIM 已插回手機 |

`confirm` 成功後，`check` 不再比對三張 nft 表（`lab_egress`、`lab_split`、`lab_guard`）、其他 netplan 檔案、`sshd -T` 輸出及 `/etc/default/lab-split`的雜湊。可修改 sshd、更新分流規則或編輯 `/etc/default/lab-split`。切換後仍須保持手機熱點連線停用，固定 `CORP_ADDR` 時不得恢復舊公司來源規則，也不要直接重跑會切回熱點上行的 `split-routing.sh here`(`here` 會直接拒絕執行,見[一鍵設定 setup.sh](#一鍵設定-setupsh))。請勿改動 `CORP_NETPLAN` 的其他內容，否則還原時會拒絕覆寫公司 YAML。

`CORP_ADDR=auto`(公司側 DHCP)時,`apply` 與 `rollback` 都不改公司 YAML、來源路由表與 `91-lab-corp-src` dispatcher,公司端連入跳板機的回程在 SIM 模式下照常;`apply` 與 `check` 會確認來源規則與路由存在。

用 split-routing 接手的跳板機,用 `gateway.sh` 切換:它會先比對 `split-routing.conf` 與 `jump-gateway.conf` 的共同設定(`CORP_NETPLAN` 要指向 `/etc/netplan/60-lab-split.yaml`,`CORP_ADDR` 兩邊相同;`CORP_ADDR=none` 時 `CORP_NETPLAN` 要是 `none`),一致才呼叫已安裝的 `jump-gateway.sh`。`setup.sh here` 還沒 `confirm` 時 `here` 會拒絕。`strict` 要在 `confirm` 之前執行。管理端工具固定用 `/etc/lab-split/` 的 `jump-gateway.sh`,設定改成 `auto` 前要先把那裡的 `jump_gateway.py` 換成同一版。

```bash
sudo bash /usr/local/lib/lab-split/gateway.sh here   --config /etc/lab-split/split-routing.conf
sudo bash /usr/local/lib/lab-split/gateway.sh check  --config /etc/lab-split/split-routing.conf
sudo bash /usr/local/lib/lab-split/jump-gateway.sh strict
sudo bash /usr/local/lib/lab-split/gateway.sh confirm --config /etc/lab-split/split-routing.conf
sudo bash /usr/local/lib/lab-split/gateway.sh remove --config /etc/lab-split/split-routing.conf
```

跳板機的 `rollback` 還原實驗室連線欄位、熱點自動連線與啟用狀態、指定的公司 YAML、`/etc/default/lab-split`、監控與 sysctl，並移除切換時新增的全域 DNS 設定。它不會從快照還原 sshd、上述三張 nft 表或其他 netplan 檔案。

首次快照位於 `/var/lib/lab-split/jump-gw-時間/`，重跑沿用同一份，成功還原後保留歷史目錄。公司 YAML 須以 CORP_IF 作為 ethernets 鍵。只移除指定 table 的 default 及符合 CORP_ADDR、table、priority 的來源規則，重新產生 netplan、重新載入 NM 並 reapply，失敗才 connection up。套用與還原都檢查規則和路由表。切換期間不要同時重跑 split-routing 安裝或修改連線設定。

LAB_CON 保持 shared，透過 never-default=no、gateway 和 route-metric 設定預設路由，保留原 DNS。全域解析使用 `/etc/systemd/resolved.conf.d/90-jump-gateway.conf` 的 JUMP_DNS 和 `Domains=~.`。請勿填 NAS，以免公司查詢迴圈。公司網域須已有更精確的分流設定，CORP_NAME 查詢結果必須顯示 CORP_IF。兩條 NM 連線對應的 90-NM YAML 不計入雜湊，另讀回 LAB_CON 三個欄位和 UPLINK_CON 自動連線狀態。

apply 和 rollback 暫停 lab-uplink-probe.timer，穩定後恢復。apply 只在監控服務的 drop-in 設定 `Environment=UPLINK_IF=<實驗室介面>`，保留 `/etc/default/lab-split` 原樣，避免 lab-split.service 重啟時因上行與實驗室介面相同而失敗。管理端用 applied 確認切換完成且自動還原計時器仍在等候。

rollback 移除 drop-in、停用 corp-routes.timer 並停止同步服務。尚未安裝的計時器與同步服務會略過。下次 apply 重新啟用計時器。若 `/etc/default/lab-split` 的內容或存在狀態與快照不同，rollback 會還原該檔案的原始狀態，接著重啟 lab-split.service 並以 `nft list table inet lab_split` 確認表存在。

還原先處理本機，再連回原本啟用的熱點。重新連線後預設路由只比對 via、dev、metric，允許 DHCP 重新分配來源位址。若 SIM 留在路由器，監控可能寄出 DOWN 告警。熱點無法連線時回傳非零並保留快照，插回 SIM 並開啟熱點後重跑 rollback。測試映像內以 nmcli --offline 驗證 shared 拒絕設定 ipv4.dns，並確認 manual 接受同一指令。
