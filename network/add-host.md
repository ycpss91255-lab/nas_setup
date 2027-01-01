# 新增或移除主機的固定 IP 與名稱(add-host.sh)

實驗室的 IP 由 NAS 統一管理(DHCP 保留 + DNS),主機本身不設固定 IP。這個資料夾的腳本把「新增一台主機」要改的地方一次做完。相關議題:[#70](https://github.com/ycpss91255-lab/nas_setup/issues/70)、[#292](https://github.com/ycpss91255-lab/nas_setup/issues/292)。

DHCP 保留預設交給 NAS 上的 [DHCP 小幫手](nas-dhcp-helper.md)(先用 `nas-dhcp-helper.sh install` 裝一次),add-host 本身不用 NAS 密碼、兩步驟驗證碼，也不用 root。

## 目錄

- [新增主機(只要 MAC 和名稱)](#新增主機只要-mac-和名稱)
- [改名](#改名)
- [移除主機](#移除主機)
- [設定檔](#設定檔)
- [會改哪些地方](#會改哪些地方)
- [安全機制](#安全機制)
- [限制](#限制)
- [測試](#測試)

DHCP 小幫手(安裝、安全設計)另見 [nas-dhcp-helper.md](nas-dhcp-helper.md)。

## 新增主機(只要 MAC 和名稱)

在管理用電腦(接在實驗室網段)上執行:

```bash
bash network/add-host.sh add node-05 02:00:00:00:00:05
```

- 名稱用小寫英數字和 `-`,例如 `node-05`;MAC 用 `:` 或 `-` 分隔都可以。
- 腳本會先列出挑到的 IP 和要做的事，確認後才改。用 DHCP 小幫手(預設)時不問任何密碼;DHCP 保留交給小幫手後最多等 `HELPER_WAIT` 秒(小幫手每分鐘執行，通常幾秒內完成)。
- 設定檔改成 `DHCP_MODE=api` 時改走 NAS 網頁 API,過程中依序問 NAS 帳號、密碼、兩步驟驗證碼:
  - 帳號：會顯示設定檔 `NAS_USER` 的值，例如 `NAS 帳號 [admin1]: `,直接按 Enter 就用它，要換帳號就輸入別的。
  - 密碼：輸入時看不到(也可以在設定檔的 `NAS_PW_FILE` 指定權限 600 的密碼檔)。
  - 兩步驟驗證碼：帳號有開才會問，輸入時看得到;不在終端機執行時用 `--otp-stdin` 從標準輸入給(例如 `printf '%s\n' 123456 | bash network/add-host.sh ... --otp-stdin`)。驗證碼不接受放在命令列參數，因為會留在 `ps` 與 shell 歷史。
- 想先看會做什麼:加 `--dry-run`,不會改任何東西，也不用密碼。
- 一次加多台：`add 名稱1 MAC1 名稱2 MAC2 ...`,或和其他腳本一樣用逗號分隔的 `--hosts 名稱1=MAC1,名稱2=MAC2`。只確認一次(`api` 模式只登入 NAS 一次),IP 依序挑，每台各自驗證;有一台名稱或 MAC 不合規則就全部不做，中途某台失敗就停，後面的不做。不能和 `--ip` 一起用。
- 要指定 IP:加 `--ip 192.0.2.30`(一樣會檢查有沒有人用)。
- 做完後，主機重開機或重新連線就會拿到這個 IP。
- 同一個名稱和 MAC 再跑一次不會改任何東西;上次中途失敗時，再跑一次會補完缺的部分。

## 改名

完整改名請使用[已上線主機改名](../onboard/rename-host.md)。只處理網路與管理端設定時，先預演。

```bash
bash network/add-host.sh rename node-1 node-2 --dry-run
```

確認保留的 MAC、IP 後執行。

```bash
bash network/add-host.sh rename node-1 node-2 --yes
```

可加 `--config FILE`。新名被其他主機使用就停止。連線到 NAS 時嚴格驗證 SSH 主機金鑰，禁止自動更新。helper 和 api 都先嘗試沿用 MAC、IP 加入新名。只有在明確回報 MAC 重複且原設定未變時，才刪舊、加新，這段時間保留可能短暫中斷。若小幫手已取走刪除請求且兩輪 HELPER_WAIT 都逾時，或第一輪逾時後查詢狀態時斷線或收到空回覆，會繼續輪詢，直到收到結果或確認舊保留消失。若一直沒有回報且無法確認舊保留消失，等待沒有固定上限。刪除後讀回失敗、比對不符或舊保留已消失卻未收到結果時，會嘗試用原 MAC、IP 加回舊名、驗證並報錯停止。若新名可能已加入（例如再次新增後未收到結果），只在讀回確認僅少了舊名時才加回，避免重複保留。完成後讀回 DHCP，驗證 DNS 新名正反解與舊名消失。

修改 DHCP 前會向 DNS_SERVER 查詢新 FQDN 和新別名的 A 記錄。任一答案指向其他 IP 或查詢失敗就停止。改名會在 NAS 的 `lab.hosts` 同一行寫入原 IP、新 FQDN 和 `<HOSTS_PREFIX>.<新名>`。原本只有 FQDN 時會補上別名，分成兩行時會合併。寫入後會確認舊 FQDN 和舊別名已消失，新 FQDN 和新別名都只解析到原 IP。別名快取尚未更新時沿用下方 NAS DNS 的警告規則。HOSTS_LIST 只改既有項目，原本沒有這台就不新增。

保留 SSH 萬用字元。修改 DHCP 前先用 `ssh -G` 檢查新名是否已指向其他目的地，以及帳號、IdentityFile 或 HostKeyAlias 是否因萬用字元匹配範圍改變而不同。遇到明列的舊名時，會在暫存目錄依序重建使用者設定 `~/.ssh/config`、系統設定 `/etc/ssh/ssh_config` 和各自的多層 Include（測試時可用 `SSH_SYSTEM_CONFIG` 指定系統設定檔），代入站點檔的 Host 和 Match originalhost 改名結果。續跑時也會預檢並核對原設定摘要。對短名和前綴名逐一比對預設帳號與 Match 明列的帳號，包含引號內以逗號分隔的清單。改名後 HostName、帳號、金鑰路徑或 HostKeyAlias 與預期不符時，還原本次 SSH 修改並停止。

管理端在 `BACKUP_DIR/rename-host/<舊名>-<新名>.state` 記錄 MAC、IP、SSH 設定摘要和進度。新建目錄權限為 `700`，檔案為 `600`。中斷時用原參數重跑。若新舊兩筆 DHCP 保留並存且都符合紀錄的 MAC 和 IP，只有 `DHCP_MODE=api` 能自動刪舊名再驗證。`helper` 會因 MAC 和 IP 重複而拒絕刪除，須先在 NAS 核對兩筆資料，手動移除舊名、保留新名後再重跑。

單獨執行成功後保留備份與 `done` 紀錄，重跑會核對現況，符合時不再送出 DHCP 變更請求，也不重寫紀錄。

[rename-host](../onboard/rename-host.md#限制與續跑) 可接續單獨執行的進度。完整改名禁止使用 access 保留字 `super` 和 `-`，主機與 Zabbix 驗證成功後才更新兩份 known_hosts。整體成功後只清除該流程登記的備份與備份清單。若放棄改名，先還原已套用的修改，再刪除對應的狀態檔。

## 移除主機

```bash
bash network/add-host.sh remove node-05
```

拿掉 DHCP 保留、DNS 名稱、這台電腦的 ssh 設定。一樣可以加 `--dry-run`。

## 設定檔

站點的實際值(NAS 位址、網域、各類主機的 IP 範圍等)放在本機的設定檔，不放進 repo。從 [`add-host.conf.example`](add-host.conf.example) 複製到 **repo 上一層的 `conf/add-host.conf`** 再改;也可以用 `--config` 或環境變數 `ADD_HOST_CONF` 指定別的位置。

| 項目 | 說明 |
|---|---|
| `NAS_SSH` | 連 NAS 用的 ssh 名稱(讀設定、改 DNS、交請求給 DHCP 小幫手用，不需要 root) |
| `DHCP_MODE` | `helper`(預設，交給 DHCP 小幫手)或 `api`(NAS 網頁 API,要密碼與兩步驟驗證碼) |
| `HELPER_DIR`、`HELPER_WAIT` | DHCP 小幫手在 NAS 上的資料夾、等它回報的秒數(預設 150)。`HELPER_NET`、`HELPER_RANGE` 是安裝小幫手用的，見 [nas-dhcp-helper.md](nas-dhcp-helper.md) |
| `NAS_WEB`、`NAS_USER`、`NAS_PW_FILE` | 只有 `api` 模式用:NAS 網頁位址(空白就用 `NAS_SSH` 的 HostName)、登入時帳號提示的預設值(沒有終端機時直接用它)、密碼檔(空白就當場輸入) |
| `NAS_CACERT`、`NAS_PIN` | 只有 `api` 模式用。驗證 NAS 網頁憑證用的 CA 檔，或憑證公鑰指紋(`sha256//...`)。都沒填時用系統的 CA 正常驗證;NAS 是自簽憑證時要填其中一個，否則連不上。只填 `NAS_PIN` 時不看 CA,只認這個公鑰 |
| `DHCP_IF` | NAS 上發實驗室 IP 的網卡，例如 `eth0` |
| `DHCP_CONF`、`DHCPD_CONF`、`DHCPD_BIN`、`DHCPD_PID`、`NAS_ARP` | NAS 內建 DHCP 的設定檔、產生出來的 dhcpd 設定、dhcpd 程式、dhcpd 的 PID 檔、ARP 表;沒填就用 QNAP 的預設位置 |
| `DNS_HOSTS`、`DNS_SERVER`、`DOMAIN` | CoreDNS 的 hosts 檔、DNS 伺服器 IP、網域 |
| `POOLS` | 依名稱挑 IP 範圍(只寫最後一段數字),空白分隔，第一個符合的規則生效，`*` 當預設。例如 `node-*=20-29 *=45-139` |
| `EXCLUDE` | 已經決定給別的設備、還沒登記的 IP(最後一段數字，逗號分隔，每項 1~254,前導零照十進位處理，和 DHCP 小幫手相同),自動挑號時跳過 |
| `HOSTS_PREFIX` | 不帶網域的名稱前綴，例如 `ip.lab`。NAS DNS 那一行同時寫 `<前綴>.<名稱>`,這台電腦的 ssh 用它當 `HostKeyAlias`。舊設定檔的 `HOSTS_FILE` 已經不用(這台電腦不再放 hosts 檔),留著也不影響 |
| `SSH_CONF`、`SSH_PREFIX` | 這台電腦的 ssh 站點設定檔與名稱前綴，例如 `lab` |
| `HOSTS_LIST` | 選填。批次工具(續租、部署)用的主機清單，一行 `<名稱> <SSH 前綴>.<名稱>`。有設定時 add 加一行、remove 拿掉那一行;沒設定就不碰 |
| `BACKUP_DIR` | 改之前的備份位置 |
| `SYSLOG_HOST`、`SYSLOG_PORT` | NAS syslog(TCP)。NAS 的 rsyslog 會丟掉 127.0.0.1 來的紀錄，所以由管理用電腦直接送 |
| `WAIT_SECONDS` | 等 NAS 套用、DNS 重新載入的秒數，預設 30 |

## 會改哪些地方

| 地方 | 做法 | 驗證 |
|---|---|---|
| NAS DHCP 保留 | `helper`:把 `add\|del 名稱 MAC IP` 一行交給 NAS 的 DHCP 小幫手，小幫手驗證後呼叫 NAS 自己的 `qs_util -A set_reserved_ips`(和網頁「保留的 IP」同一條路)。`api`:NAS 網頁的「網路與虛擬交換器 → DHCP 伺服器 → 保留的 IP」用的同一個 API(`/netmgr/api.fcgi/api/dhcpd/combo`,只帶保留這一項),由 NAS 自己改設定並重啟 dhcpd | 送出前把新的 host 區塊加進現行 dhcpd 設定的暫存副本跑 `dhcpd -t`;送出後讀回 `DHCP_CONF`,除了這一筆以外都不能變;`DHCPD_CONF` 有這台的 host 區塊、`dhcpd -t` 通過、dhcpd 還在跑 |
| NAS DNS | `DNS_HOSTS` 依 IP 順序插入 `<IP> <名稱>.<網域>  <前綴>.<名稱>`(空格分隔，不用 Tab),保留原本的權限;只有其中一個名稱時補在同一行，分成兩行時合併。`Corefile` 的 `.` 區塊要用 `hosts` 讀這個檔(見 [Corefile.example](../dns/Corefile.example)),`<前綴>.<名稱>` 才查得到。`remove` 拿掉這兩個名稱所在的那一行，那一行還有其他名稱時停下。CoreDNS 每 10 秒自動重新載入 | 對 `DNS_SERVER` 查 `<名稱>.<網域>`、`<前綴>.<名稱>` 的正解與反解(只有 `<前綴>.<名稱>` 查不到、但 `DNS_HOSTS` 已經有這一筆時只警告;`remove` 後只有它還回舊 IP、但 `DNS_HOSTS` 已經沒有時也只警告);這台電腦 `getent hosts <前綴>.<名稱>`,查到別的 IP 算失敗，查不到只警告(NAS DNS 的 `.` 區塊有快取，最多 5 分鐘) |
| 這台電腦的 ssh | `SSH_CONF` 加三處，照現有格式:名稱清單加 `Host <SSH 前綴>.<名稱>`、加 `Host <名稱>` 與 `HostKeyAlias <hosts 前綴>.<名稱>`、共用短名稱的 `Host` 行加上名稱(已被萬用字元涵蓋就不加)。共用 `Host` 行沒有 `IdentityFile` 時，金鑰由 `Match originalhost <清單> user <帳號清單>` 規則給：把名稱加進「帳號清單含共用 `Host` 行的 `User`、而且有 `IdentityFile`」的那一條規則的清單(已被萬用字元涵蓋就不加);這種規則沒有或不只一條時，寫入前停下。`remove` 時從那條清單拿掉 | `ssh -G <名稱>`、`ssh -G <SSH 前綴>.<名稱>`:帳號不同時警告，金鑰不同時驗證沒過;`remove` 後確認那條 Match 清單已經沒有這個名稱 |
| 主機清單(有設 `HOSTS_LIST` 時) | 沒有這個名稱就在最後加一行 `<名稱> <SSH 前綴>.<名稱>`;已經有同名但 ssh 目標不同就停，什麼都不改 | 讀回清單，確認那一行在(或已拿掉) |

NAS 內建 DHCP 的設定只能透過 NAS 自己的工具(網頁、API、`qs_util`)改。直接改設定檔會和 NAS 自己的狀態不同步，所以腳本與小幫手都不直接改檔。

## 安全機制

- **IP 不重複**:自動挑號會跳過 DHCP 保留、DNS 裡已有的 IP、DHCP 的閘道與 DNS、動態範圍、`EXCLUDE`,再 ping 並看這台電腦與 NAS 的 ARP 表，有回應就跳過。這台電腦不在實驗室網段時會停下，不會當成沒人用。
- **衝突就停**:名稱已經保留給別的 MAC、MAC 已經給別的名稱、IP 已被別台使用、`--ip` 在動態範圍或不在網段，都會用中文說明原因後停止，不會覆蓋。
- **備份**:改之前把 NAS 的 DHCP 設定、dhcpd 設定、DNS hosts 檔，和這台電腦的 ssh 設定複製到 `BACKUP_DIR/<時間>-<動作>-<名稱>/`(權限 700/600)。
- **紀錄**:成功或失敗都送到 NAS syslog(tag `add-host`)。
- 同時只能跑一個(鎖檔在 `BACKUP_DIR`,讀設定之前就鎖)。確認之後、修改之前會再讀一次 NAS 和本機的檔案，確認期間有人改過就停下，請重跑。
- **重跑一定驗證**:就算每個地方都已經有了，也會重新檢查 dhcpd 設定、DNS、ssh,沒過就報錯，不會只因為檔案裡有就說成功。
- **不刪基礎設施**:`remove` 遇到 DHCP 的閘道、DNS 伺服器，或連 NAS 用的名稱(`NAS_SSH` 去掉 `帳號@`、`NAS_WEB` 去掉 `:連接埠` 後比對)時拒絕。
- NAS 網頁的 session 和密碼只經標準輸入交給 curl,不會出現在命令列或暫存檔(`api` 模式)。
- **小幫手逾時就收回**:`HELPER_WAIT` 秒內沒有結果，就把還沒被拿走的請求刪掉再報錯，不會在報錯之後才偷偷生效;已經被拿走但沒回報時，再等最多 `HELPER_WAIT` 秒拿最後結果，照結果繼續或停下;還是沒有結果就停下，請先看 NAS 上的結果檔與 syslog。等待中被中斷(Ctrl+C、TERM)也會先收回請求。連線中斷而確認不了請求狀態時直接停下並說明請求可能還在 NAS 上，不會繼續往下做。`helper` 模式不會自動改走 API。
- **helper 模式先擋小幫手不會接受的 IP**:`--ip` 在 `EXCLUDE`、不在 `HELPER_NET` 或超出 `HELPER_RANGE`(設定檔有填時)就在確認、備份之前停下，`--dry-run` 也一樣;自動挑號會跳過這些號碼。一次加多台時，所有名稱都先檢查 32 字上限。
- **本機設定檔是符號連結時**寫到連結指向的真正檔案，連結本身保留。
- **不外露機密**:多台模式的 NAS session 經檔案描述符交給子程序，不放環境變數;NAS API 的錯誤只顯示錯誤碼，不原樣轉出回應內容;送 syslog 的訊息走標準輸入，不出現在指令參數。

## 限制

- 只支援 /24 網段。`helper` 模式的名稱最多 32 字，IP 要在小幫手安裝時設定的範圍內。
- `api` 模式一定驗證 NAS 網頁的憑證;NAS 目前是自簽憑證，要填 `NAS_PIN`(或 `NAS_CACERT`)才連得上。curl 不讀 `~/.curlrc`、不走 proxy。
- 判斷 IP 有沒有人用是靠 ping 和 ARP;關機中、又沒有登記的固定 IP 設備偵測不到。這台電腦經 VPN 這類沒有 ARP 的介面連到實驗室時會停下。
- 這台電腦的鎖只擋同一台電腦;兩台管理電腦同時執行時:NAS DNS 在 NAS 上用 `<DNS_HOSTS>.add-host.lock` 鎖住，鎖內比對內容和一開始讀到的相同才寫入;本機 ssh 設定也在寫入前再比對一次。等 DHCP 小幫手期間有人改過就停下、不覆蓋，DHCP 已完成的部分重跑會補完。鎖資料夾因為斷電之類原因留下來時，30 秒後會報錯，確認沒有人在跑就刪掉它。
- NAS 內建 DHCP 的 API 不是 QNAP 公開文件的介面，是從 NAS 網頁的程式讀出來的;NAS 韌體更新後若失敗，腳本會在讀回比對時停下並報錯，不會只靠 API 的回應判斷成功。
- 實驗室資源 repo 的 IP 表要另外更新。

## 測試

```bash
test/run.sh network/test/add-host.bats network/test/nas-dhcp-helper.bats network/test/nas-dhcp-helper-install.bats
```

ssh、sudo、NAS 網頁 API、`qs_util`、dig、ping 都用假指令代替，不會連到 NAS。
