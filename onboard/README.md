# 新機器上線

## 大綱

- [一個指令上線](#一個指令上線)
- [事前準備](#事前準備)
  - [密碼](#密碼)
- [逐步處理](#逐步處理)
  - [網路與 NFS](#網路與-nfs)
  - [主機設定與續跑](#主機設定與續跑)
  - [重開機](#重開機)
  - [停止自動更新](#停止自動更新)
  - [主機語言](#主機語言)
  - [mDNS](#mdns)
  - [Docker](#docker)
  - [Syslog 與 Zabbix](#syslog-與-zabbix)
  - [驗證](#驗證)
  - [移除舊的本機帳號](#移除舊的本機帳號)
  - [上線紀錄](#上線紀錄)
- [使用者設定 SSH key](#使用者設定-ssh-key)
- [參考](#參考)
  - [步驟與腳本](#步驟與腳本)
  - [參數](#參數)
  - [設定檔](#設定檔)
  - [機器類別](#機器類別)
- [維護](#維護)
  - [伺服器改成純 server 模式](#伺服器改成純-server-模式)
  - [升級 Docker](#升級-docker-engine)
  - [升級 Ubuntu 版本](#升級-ubuntu-版本)
  - [管理帳號的維護](#管理帳號的維護)
  - [舊的本機帳號與孤兒設定](#舊的本機帳號與孤兒設定)
  - [多台主機一致性稽核](#多台主機一致性稽核)
  - [依 CSV 對齊登入與 sudo 權限](#依-csv-對齊登入與-sudo-權限)
  - [分組製作 SSH 連線說明](#分組製作-ssh-連線說明)
  - [一次更新兩份使用說明](#一次更新兩份使用說明)
  - [測試](#測試)
- [主機降噪](#主機降噪)
- [記錄被拒絕的 SSH 公鑰](#記錄被拒絕的-ssh-公鑰)
- [Docker 空間清理](#docker-空間清理)

## 一個指令上線

完成[事前準備](#事前準備)後，在管理用電腦的 repo 根目錄執行 [new-host.sh](new-host.sh)。把角括號換成實際值。同一[類別](#機器類別)可在末尾追加多組名稱與 MAC。已能用設定的金鑰登入時可省略 `--login` 及其值。

```bash
bash onboard/new-host.sh --class <類別> --login <安裝時的帳號> <名稱> <MAC>
```

重新上線時，將 `--login` 設為 onboard 設定檔中 `ADMIN_USER` 的值。先用 `ssh-add <備援私鑰路徑>` 把它的金鑰載入 ssh-agent。沒設定 `SESSION_USER` 時，也可以用 `SSH_IDENTITY` 指定的金鑰；有設定時那是個人金鑰，不能登入這個帳號。這個帳號只用金鑰登入，`--login-pw-file` 或開始前輸入的登入密碼只給 sudo。已有帳號仍會執行 `admin`，`cleanup` 會保留帳號和家目錄，不要求 `LDAP_CHECK_USER`。設定了 `SESSION_USER` 時，從 `reboot` 起照常改用個人帳號。

單台主機可把類別填成 `auto`，必須提供 `--login`。請先把 `AUTO_CLASS_NVIDIA` 和 `AUTO_CLASS_OTHER` 設成已有的類別。`--dry-run` 不登入主機，請直接指定類別。

`--class auto` 在「開始嗎」之前依序從 `--current-ip`、NAS 租約、保留 IP 找位址，核對 MAC，掃描金鑰並比對指定、已知或現場確認的指紋。通過後用暫存的 known_hosts 登入一次，一般安裝帳號只試一次密碼，`ADMIN_USER` 用金鑰。偵測只讀 PCI 裝置的 `vendor` 和 `class`，不用 sudo。只有同一裝置的廠商為 `0x10de` 且類別以 `0x03` 開頭才選 NVIDIA 類別。登入、讀取或輸出格式有誤就停止。後續沿用密碼和指紋，續跑指令會填入偵測出的類別。

執行前會依步驟範圍與跳過清單問完缺少的資料，核對清單後在「開始嗎」輸入 `y`。要全程無人操作，加 `--yes`、`--reboot manual` 或 `--reboot auto`，並依需要提供 `--nas-user`、`--login-pw-file`、`--admin-pw-file`、`--session-pw-file`、`--bind-pw-file`、`--nas-pw-file` 與每台的 `--hostkey-fp`（見[參數](#參數)）。沒有終端機時會一次列出所有缺少的參數並停止。只缺 `--reboot` 時採用 `manual`。

單台照原有順序執行。多台會先檢查登入，再整批更新網路設定，接著並行設定主機。要預覽就加 `--dry-run`，只查網路與名單，不登入 NAS 網頁或目標主機。預覽回傳 `0` 表示可見項目已完成，`1` 表示仍有待辦或檢查失敗。

**一次多台**時，預設最多同時處理 10 台。用 `--jobs N` 調整，範圍是 1 到 50。所有問題都在開始前問完。未設定 `SESSION_USER` 且要執行 `reboot` 時，請提供 `--admin-pw-file` 或在開始前輸入管理密碼，第二段的 sudo 需要它。

1. 有主機端步驟時，先核對目前位址、MAC 與主機金鑰，再用第一步的帳號檢查 SSH 和 sudo。先試一台，通過後才並行。每台只試一次。密碼錯誤會停止派工，尚未修改設定，修正後照指令整批重跑。連不上、主機金鑰不符或不接受登入金鑰的主機會跳過。
2. 通過檢查的主機整批做一次 `add-host`，查不到保留 IP 的主機會跳過，其餘整批做一次 `nfs`，接著並行做到 `monitor`。跳過 `reboot` 時直接做到最後。單台與多台寫入共用設定時都會排隊，鎖只涵蓋同一台管理電腦上的同一使用者。
3. 第一段成功的主機從 `reboot` 接著做。先跑一台，通過後才並行。自動重開時同時最多處理這一批的一半，無條件捨去，至少一台，仍受 `--jobs` 限制。自動重開途中失敗或仍在等重開機就停止派工，已開始的工作會做完。從 `reboot` 之後續跑時只跑一段，也先試一台。
4. 最後整批做一次 `zabbix`，只包含完成和驗證有 NG 的主機。失敗、未執行、等 Docker 或等重開機的主機各自依結果表下方的指令續跑。

| 正式執行結束碼 | 下一步 |
|---|---|
| `0` | 確認沒有跳過驗證，再核對 [Syslog 與 Zabbix](#syslog-與-zabbix)、測試 LDAP 登入並留下[紀錄](#上線紀錄) |
| `2` | 步驟已完成，逐項處理[驗證](#驗證)的 NG。安裝帳號仍可用密碼登入時，見[移除舊的本機帳號](#移除舊的本機帳號) |
| `3` | [補裝 Docker](#docker)，照提示從 `rootless` 或 `monitor` 續跑 |
| `4` | 等[重開機](#重開機)的主機重開後，照提示從 `reboot` 續跑。若另有主機等 Docker，結束碼為 `3`，兩組指令分開列出 |
| `1` | 有主機失敗、連不上或未執行時優先回傳。若只有 Zabbix 失敗，從 `zabbix` 續跑 |
| `130`、`143`、`129` | 分別收到 INT、TERM、HUP，等主機端工作停止後再續跑 |
| 其他 | 修正錯誤後照最後印出的指令[續跑](#主機設定與續跑) |

若要讓 rootless Docker 使用 GPU，上線後另做 [Docker 的 GPU 設定](#docker)。

## 事前準備

管理用電腦和新主機接同一個實驗室網段，直接連線，避免經過 Tailscale。管理端要能用金鑰 SSH 到 NAS。需要監控時，管理端還要有 Docker。目標機要能連到 Ubuntu 的 apt 來源，供 `ldap`、`folders`、`syslog`、`hostaudit`、`rootless` 安裝 sssd、nfs-common、rsyslog、auditd、uidmap 等套件。`engine` 安裝 `docker-ce` 還需要連得到 Docker 官方的 apt 來源。

若要用個人帳號上線，將 `SESSION_USER` 設為有權登入該類別且屬於其 sudo 群組的 LDAP 帳號。`SSH_IDENTITY` 指向個人私鑰，旁邊要有同名加上 `.pub` 的公鑰檔。遠端模式開始時會檢查公鑰檔。`ADMIN_USER` 是本機備援帳號，一般安裝只需備妥它的 `ADMIN_PUBKEY`，用它重新上線才需要備援私鑰。未設定 `SESSION_USER` 時沿用本機管理帳號與原本的金鑰設定。

管理端先更新 repo 的 main 分支，把登入用的私鑰載入 ssh-agent 並確認。設定 `SSH_IDENTITY` 時，除了用 `ADMIN_USER` 重新上線的連線，腳本用 `IdentitiesOnly=yes` 限定 SSH 使用設定的金鑰。

```bash
git switch main
git pull --ff-only
ssh-add <私鑰路徑>
ssh-add -l
```

首次使用從範例建立私有設定檔，已有設定就直接核對，避免覆寫。預設位置在 repo 上一層。

```bash
mkdir -p ../conf
cp -n onboard/onboard.conf.example ../conf/onboard.conf
cp -n network/add-host.conf.example ../conf/add-host.conf
```

- [onboard.conf](#設定檔) 填 NAS、LDAP、管理帳號、公私鑰與類別。核對掛載和跳過的步驟，跳板機先看[類別限制](#機器類別)。
- [add-host.conf](../network/add-host.md) 填 NAS SSH、DHCP 介面、位址池、DNS、SSH 與私有清單路徑。使用 `DHCP_MODE=helper`，先確認 [DHCP 小幫手](../network/nas-dhcp-helper.md) 已安裝。

```bash
bash network/nas-dhcp-helper.sh status
```

不要沿用其他主機的特例設定。核對 `PERSONAL=none`、`SHARED=none` 和額外跳過的步驟，否則 `folders` 可能移除既有掛載設定，`verify` 也可能少檢查。

在新主機主控台確認實驗室網卡由 NetworkManager 或 systemd-networkd 管理，使用 DHCP 和 NAS 的 DNS，SSH 已開啟。記下網卡 MAC，用 `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` 查指紋，開始前比對。固定網路設定或多餘的共用連線先備份再調整。

使用 NetworkManager 時先列出連線。

```bash
nmcli con show
```

```bash
ip link
ip -4 addr
getent hosts <NAS名稱>
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
```

已有使用者的主機先[盤點帳號與備份](../ldap/WORKFLOW.md#1-c-已經在用的節點本機帳號換成-ldap-帳號)。改 UID 會結束相關登入與程式。與 LDAP 同名時，同一人用 `--merge-to-ldap`，不同人先改名。

啟用 `CLASS_<類別>_GPU=yes` 時，Jetson 先安裝 `jetson-stats` 並確認 `jtop` 服務執行中。`gpu`、`dgx` 先裝好 NVIDIA 驅動，再用下列指令確認。

```bash
nvidia-smi
```

尚未就緒時，在這台專用的設定檔中將 `gpu-exporter` 加入 `CLASS_<類別>_SKIP`。準備好後移除該項，在管理端補跑。

```bash
bash onboard/onboard.sh --config ../conf/onboard.conf --host <SSH別名> --class <類別> --name <名稱> --from gpu-exporter --until gpu-exporter
```

### 密碼

同一批主機共用以下資料。密碼經 `/dev/tty` 輸入，不會顯示。`--yes` 只略過最後確認，`--dry-run` 不問密碼也不掃描主機金鑰。

| 執行範圍 | 開始前準備 |
|---|---|
| 有 `--login` 且從 `sessionkey` 或更早開始（未設 `SESSION_USER` 時以 `admin` 為界） | 安裝帳號的 SSH 與 sudo 密碼（`ADMIN_USER` 只需 sudo 密碼） |
| 執行 `admin`，或未設 `SESSION_USER` 且有主機設定步驟 | 本機管理帳號密碼。與安裝帳號密碼一起使用時輸入兩次核對，僅供 sudo 時輸入一次 |
| 已設 `SESSION_USER` 且有主機設定步驟 | 個人管理帳號的 sudo 密碼，只問一次 |
| 執行 `ldap` | `SCAN_USER` 的查詢密碼 |
| 執行有共用資料夾的 `nfs` 或加入 Zabbix | NAS 管理員帳號和密碼，兩步共用。按 Enter 採用 add-host 設定檔的 `NAS_USER`，沒有預設值時必須填寫 |

要從 NAS 設定本機管理帳號的初始密碼，可在 onboard 設定檔填入 `ADMIN_PW_NAS=/private/admin.pw`，並設定能免互動登入 NAS 的 `NAS_SSH`。密碼檔只放一行，限制讀取權限。提供 `--admin-pw-file` 時優先用本機檔。

執行 `admin` 且有安裝帳號密碼檔（含現場輸入產生的暫存檔）時，若使用 NAS 密碼，`new-host.sh` 會在修改前確認檔案可讀，不再詢問管理密碼。`onboard.sh` 在送出前才請 NAS 用 `openssl passwd -6 -stdin` 計算雜湊。明文留在 NAS，雜湊經 SSH 標準輸入交給 `admin-account.sh here --password-hash-stdin`，只在帳號還沒有密碼時用 `chpasswd -e` 設定。雜湊不能供後續 sudo 使用。未設定 `SESSION_USER` 時，單台後續用管理帳號執行 sudo 仍可能需要輸入密碼。多台要做 `reboot` 時，開始前就要備妥本機管理密碼，不能只用 `ADMIN_PW_NAS`。

自行提供的密碼檔放在 repo 外，權限設為 600。當場輸入的密碼只寫入私人暫存目錄（優先使用 `$XDG_RUNTIME_DIR`，目錄 700、檔案 600）。完成、失敗或中斷時都會刪除。續跑指令只保留自行提供的密碼檔路徑，其他密碼續跑時再問。

## 逐步處理

### 網路與 NFS

`add-host` 交給 [add-host.sh](../network/add-host.sh) 更新 DHCP、DNS 和管理端 SSH 設定。`nfs` 透過 NAS SSH 查 `/etc/exports`，只為類別要掛載的資料夾批次加入缺少的保留位址，最多登入一次 NAS 網頁 API。不要放行整個網段。

修改前的名單預設備份在管理端 `~/.local/state/nas-nfs-access/`，設定 `XDG_STATE_HOME` 時改用其下的 `nas-nfs-access/`。

名單更新失敗時從 `nfs` 續跑。掛載失敗時可先在管理端查各資料夾是否已列出保留位址。

```bash
bash ldap/nas-nfs-access.sh list --config ../conf/add-host.conf
```

### 主機設定與續跑

[new-host.sh](new-host.sh) 呼叫 [onboard.sh](onboard.sh) 的 `--one-session` 模式執行 `reboot` 前的步驟。主機尚未換位址時，先查 NAS 租約並核對 MAC，再用目前位址連入。`hostname`、`admin` 直接在連線內執行，後續交給 systemd 暫時服務，在 `sessionkey` 之後、`folders` 之前重新取得位址。換位址或改 UID 造成斷線時，管理端用 `SESSION_USER`（未設定時用 `ADMIN_USER`）的金鑰重連，接著顯示 `/var/log/onboard/` 的紀錄。查不到暫時服務的狀態時會保留目標機器的 `/tmp/onboard.*` 並印出路徑，確認服務結束後請手動刪除。

多台時，管理端每台一份記錄，預設在 `${XDG_STATE_HOME:-$HOME/.local/state}/nas_setup/new-host-<時間>-<亂數>/<名稱>.log`。可用 `MH_LOG_DIR` 指定目錄，同名記錄會接著寫。失敗時結果表會列出路徑。

中斷時，正在寫的共用設定會先寫完。主機端停止派工，略過尚未開始的 Zabbix。管理端會請仍在執行的暫時服務做完目前步驟再停。設定 `SESSION_USER` 時，越過 `uid` 後會先做完 `sessionkey`，保留遠端登入能力。請先確認主機端記錄，等上一次服務結束，再照分組指令續跑。若服務仍在執行，新工作最多等 15 秒，仍未結束或查不到服務狀態就停止。

- 查不到租約時從主控台核對位址與網卡，再用 `--current-ip` 指定。換址失敗可能讓主機失去 IPv4，從主控台檢查 DHCP 和服務紀錄。
- 單台可從失敗的步驟接續。多台依最後印出的分組指令續跑。同一步驟的主機用同一條指令。預檢失敗從原本起點重跑，主機端失敗從本段記錄最後顯示的步驟接續。沒有步驟記錄或尚未執行時，從該段起點接續。未設 `SESSION_USER` 時，從 `admin` 之後開始一律用本機管理帳號。
- 設定 `SESSION_USER` 且保留 `--login` 時，從 `timesync`、`sessionkey` 等較早步驟續跑，第一段全程用安裝帳號。從 `folders` 起續跑或省略 `--login` 時，用個人帳號。直接執行 `onboard.sh` 且使用 `--login` 做 `admin` 時，請加 `--one-session` 或使用 `new-host.sh`。
- `sessionkey` 會建立缺少的家目錄，以本人身分安裝公鑰。查無帳號、UID 小於 1000、本機帳號或 SSH 目錄與公鑰清單是符號連結時會停止。要在主機上檢查，可執行 `sudo bash onboard/session-key.sh check --user <個人帳號> --pubkey <個人公鑰檔>`。將 `check` 換成 `remove` 可只撤下該把公鑰，撤下前先確認有其他登入方式。
- 網路與 NFS 已完成，要單獨套用某一步時，在管理端指定起訖。單獨跑 `onboard.sh` 不會自動處理 DHCP 保留。

```bash
bash onboard/onboard.sh --config ../conf/onboard.conf --host <SSH別名> --class <類別> --name <名稱> --from <步驟> --until <步驟>
```

### 重開機

`monitor` 後，管理端先確認 `SESSION_USER`（未設定時用 `ADMIN_USER`）能用金鑰登入，再用這個帳號從 `reboot` 做到指定的 `--until` 或 `verify`，包含需要的 `cleanup`。從頭跑完第一段後，第二段用主機名稱連線。直接從 `reboot`、`gpu-exporter`、`cleanup` 或 `verify` 續跑時，若主機還沒拿到保留 IP，會沿用目前 IP 和主機金鑰別名，重開後也一樣，不會續租。直接執行 `onboard.sh` 預設採用 `manual`，沒提供該帳號的 sudo 密碼檔時，這一段會再問 sudo 密碼。

在目標機器執行 `bash onboard/reboot.sh check` 可以查看原因及套件。沒有 `/run/reboot-required` 時回傳 `0`，需要重開時回傳 `1`。`verify` 不檢查這個標記。已安裝 NVIDIA 驅動但下次開機的核心缺少 NVIDIA 模組時，兩種模式都會停止，請先修復驅動程式。

- `manual` 會提醒手動重開。GPU 類別的非 Jetson 主機有 NVIDIA 顯示卡但尚未載入驅動時，該台停下等重開，其他主機繼續（`auto` 時不再開始新的主機）。手動重開後照提示加 `--from reboot` 續跑。
- `auto` 會排定 5 秒後重開一次，計時器精度為 100 毫秒。只檢查登入類別以 `user` 開頭的工作階段，略過 root、本機與個人管理帳號、安裝帳號與待移除帳號。即使加了 `--skip cleanup`，從 `reboot` 續跑時仍會略過 `--login` 指定的安裝帳號。若還有其他人登入，會列出帳號並改用手動處理。

管理端每 5 秒讀取 `boot_id`，預設最多等 600 秒。確認變更後，會用剩餘時間等 systemd 回報 `running` 或 `degraded`，最多等 120 秒。這段等待逾時只提醒一次，仍會重新執行第二段。若 `boot_id` 直到逾時仍未變更，或重開後仍需重開，請查看主控台，修好後加 `--from reboot` 續跑。

### 停止自動更新

所有類別都在 `timesync` 後執行 `apthold`。主機改成每季手動更新一次，先更新一台，沒問題再更新其他台。APT 停用 `apt-daily-upgrade.timer`，保留 `apt-daily.timer`，每天更新套件清單，不自動安裝更新。有裝 snap 時無限期暫停自動更新，仍可手動執行 `snap refresh`，見 [snap 官方文件](https://snapcraft.io/docs/how-to-guides/manage-snaps/manage-updates/)。

在目標機器上用一般帳號檢查 APT 設定檔、生效值、升級 timer 和 snap 暫停狀態。

```bash
bash onboard/apt-hold.sh check
```

還原 APT 設定檔，只重新啟用這一步停用的升級 timer、解除這一步設的 snap 暫停。

```bash
sudo bash onboard/apt-hold.sh remove
```

在管理端單獨重跑這一步

```bash
bash onboard/onboard.sh --config ../conf/onboard.conf --host <SSH別名> --class <類別> --name <名稱> --from apthold --until apthold
```

### 主機語言

所有類別都在 `homes` 後執行 `language`，把系統語言設成 `en_US.UTF-8`。已登入的人下次登入才生效，不重開機、不重啟服務。

- 缺英文語言檔時先產生，產生失敗就不改設定。
- 系統設定只留 `LANG`，清掉會蓋過它的 `LANGUAGE` 和 `LC_*`。`/etc/environment` 裡的語言設定改成註解，還原時恢復。
- 中文語言檔、字型、輸入法、時區都不動。
- 使用者自己的語言設定不改。使用者的電腦用 SSH 帶過來的 `LC_*` 會蓋過主機設定。

桌面環境建立的中文目錄（桌面、下載、文件等）也改成英文名稱，並更新 `~/.config/user-dirs.dirs`。只處理這個檔案指定的目錄，使用者自己取的中文資料夾不動。

遇到下列情況，那位使用者的目錄全部不改，只列出原因。排除後重跑即可。

- 使用者登入中，或有程式、容器正在使用目錄
- 書籤、捷徑、排程、服務或容器設定寫了舊路徑
- 英文目錄已存在，或設定指定的中文目錄不存在

在目標機器檢查，不修改任何設定

```bash
sudo bash onboard/language.sh check
```

會查的舊路徑：家目錄裡的書籤、捷徑、自動啟動、服務、shell 設定、符號連結（三層內）與 compose 檔（三層內），系統與該使用者的排程、服務、`/etc/fstab`，以及 Docker 容器的掛載設定。其他位置要自己確認。

還原語言設定與目錄名稱。目錄在改名後被換掉或又被使用時不會還原，會列出來並回傳失敗。檔案系統沒有建立時間時也不會自動還原，手動改回後刪掉 `/var/lib/onboard/language/dirs` 裡那一行。產生的英文語言檔會保留。

```bash
sudo bash onboard/language.sh remove
```

在管理端單獨重跑這一步

```bash
bash onboard/onboard.sh --config ../conf/onboard.conf --host <SSH別名> --class <類別> --name <名稱> --from language --until language
```

### mDNS

`mdns` 安裝 `avahi-daemon` 和 `libnss-mdns`，並啟用 `avahi-daemon` 服務。主機用 `<hostname>.local` 互相找到對方，只在同一個網段（L2）有效。mDNS 名稱就是主機的短 hostname，不設別名。Avahi 只在實體網卡廣播：在 `/etc/avahi/avahi-daemon.conf` 的 `[server]` 設 `allow-interfaces=<實體網卡>`（有 `/sys/class/net/<網卡>/device` 的網卡，依名稱排序、用逗號分隔），`docker0`、`br-*`、`veth*`、VPN 這類虛擬網卡不加入。原本已設的 `allow-interfaces` 全是實體網卡、且包含所有預設路由的網卡時保留不動。找不到實體網卡，或任何一條 IPv4、IPv6 預設路由在虛擬網卡上（例如 IP 設在 bridge 或 bond），就停止，不做任何變更。原本的限制若在 `[server]` 有多筆 `allow-interfaces`（含重複的 `[server]` 區段），視為不合規，改成只在第一個 `[server]` 寫一筆。設定有變才重啟 `avahi-daemon`；換設定檔前先寫 `/var/lib/onboard-mdns/restart-pending`，中途失敗時重跑照樣重啟。要安裝套件時先停止並遮蔽 `avahi-daemon` 的 service 與 socket，設定寫好才解除遮蔽並啟用，避免裝好的那一刻在虛擬網卡廣播；安裝失敗時 avahi 保持遮蔽，修正後重跑 `here` 即可。`here` 會解除這兩個 unit 的遮蔽（含 runtime 遮蔽），管理者原本自己設的遮蔽也一樣。

`here` 在安裝、改設定或重啟之前，先從上述每張有 IPv4 的網卡送 mDNS 查詢（每個 IPv4 位址 3 秒內送 3 次；沒有 IPv4 的網卡不查，讀不到網卡位址就停止），確認 `<hostname>.local` 沒有別台回應（本機自己的位址不算），有就停止並列出回應的位址，不做任何變更。查詢從臨時 port 送出，別台用單播回到這個 port，只等 3 秒；主機的防火牆若擋掉這種回應（只放行 UDP 5353 也會擋），會查不到別台而照常繼續。

這一步可重複執行，已就緒時會跳過。Avahi 廣播的名稱和短 hostname 不同時會重啟一次 `avahi-daemon`，重啟後仍不同（例如 `avahi-daemon.conf` 指定了別的 `host-name`，或名稱衝突變成 `<hostname>-2`）就回報錯誤，要手動排除。比對前會等 Avahi 完成名稱註冊（最多 30 秒）。`check` 只回報，不重啟，也檢查 `allow-interfaces` 是否限制在實體網卡、有沒有留下還沒重啟的 `restart-pending`，但不送出名稱衝突查詢。`jump` 類別跳過這一步，跳板機的 mDNS 由 [`jump/mdns-lab.sh`](../jump/README.md#mdns) 設定，只在實驗室網卡廣播。

既有主機只補這一步，可在目標機器執行

```bash
sudo bash onboard/mdns.sh here
```

在目標機器檢查

```bash
bash onboard/mdns.sh check
```

也可以從管理端只套用這一步

```bash
bash onboard/onboard.sh --config ../conf/onboard.conf --host <SSH別名> --class <類別> --name <名稱> --from mdns --until mdns
```

### Docker

正常順序為 `engine`、`rootless`、`docker`：

1. `engine` 在所有主機寫入 apt pin（`/etc/apt/preferences.d/docker-official`），並從 Docker 官方 apt 來源安裝 `docker-ce`。
2. `rootless` 預設讓 LDAP 帳號各自使用 rootless Docker（`CLASS_<類別>_ROOTLESS=yes`）。設為 `no` 時，只有在 `/usr/local/sbin/lab-rootless-docker` 存在時才移除系統設定，保留使用者資料。移除時會停止受管的 rootless daemon 和容器。
3. `docker` 預設為 `CLASS_<類別>_DOCKER=remove`。無論是否啟用 rootless Docker、是否有 drop-in，都會執行 `ldap/install-docker-access.sh remove --yes`。設為 `skip` 時略過清理。

若 `rootless` 失敗，流程會在 `docker` 前停下，保留原有的 socket 權限。`remove --yes` 會刪除既有的 `ldap-docker-access.conf`，清除 rootful socket 上所有額外的具名使用者與群組 ACL，並檢查 socket 權限是否為 `root:docker 660`。本機 `docker` 群組成員仍可連線。要完全撤權見 [install-docker-access 的移除](../ldap/README.md#install-docker-access)。

沿用舊設定檔時，從 `CLASS_<類別>_SKIP` 移除 `docker`。若 `CLASS_<類別>_DOCKER` 設為 `install` 或 `skip`，刪掉這行或改成預設值 `remove`。`install` 會讓腳本停止，`skip` 會略過移除權限的操作。

跳過 `engine` 而收到結束碼 `3` 時，先從設定檔的跳過清單移除 `engine`，在管理端補裝，再依提示續跑。

```bash
bash onboard/onboard.sh --config ../conf/onboard.conf --host <SSH別名> --class <類別> --name <名稱> --from engine --until engine
```

若新主機已有 repo，也可在該機的 repo 根目錄手動依序執行。任一步失敗就先停下，修好後從該步重跑。

```bash
sudo bash onboard/docker-engine.sh here
```

`CLASS_<類別>_ROOTLESS=yes`（預設）時執行下列指令。設為 `no` 且 `/usr/local/sbin/lab-rootless-docker` 存在時，改用 `remove`；不存在時略過。

```bash
sudo bash ldap/install-rootless-docker.sh here
```

`CLASS_<類別>_DOCKER=remove`（預設）時清理 rootful socket 的額外 ACL，設為 `skip` 時略過。

```bash
sudo bash ldap/install-docker-access.sh remove --yes
```

最後檢查。rootless 的檢查只在啟用 rootless Docker 時執行，而且要在上面的清理之後；若略過清理且 rootful socket 仍有額外 ACL，這項檢查會失敗，請先確認是否應保留這些權限。

```bash
sudo bash onboard/docker-engine.sh check
sudo bash ldap/install-rootless-docker.sh check
```

原先從廠商套件庫安裝 `docker-ce` 或已裝舊版 `docker-ce` 的主機，接著執行 `sudo bash onboard/docker-engine.sh upgrade`，見[升級 Docker](#升級-docker-engine)。

`CLASS_<類別>_ROOTLESS=no` 時略過手動使用者檢查，`verify` 仍確認 rootless 設定已移除。

上線流程不會設定 rootless Docker 的 GPU 存取。需要時依 [GPU 設定](../gpu/README.md)備妥腳本，在目標機執行。

```bash
sudo bash gpu/install-rootless-gpu.sh here
```

管理帳號建立時若還沒有本機 docker 群組，裝好後用上方單步指令重跑 `admin`，再重新登入確認群組。跳板機先看[SSH 轉送限制](#機器類別)。

```bash
id <管理帳號>
```

### Syslog 與 Zabbix

在 NAS 的 Syslog 檢視器用主機名稱篩選，確認收到 `verify` 送出的 `onboard-verify`。轉送規則見 [syslog](../syslog/README.md)。

`hostaudit` 會啟用 auditd，把檔案異動事件以 `authpriv.info` 轉送到 NAS。在節點執行 `sudo bash onboard/host-audit.sh check` 可確認本機設定。

`new-host.sh` 最後的 `zabbix` 步驟會把已裝好 `monitor` 的主機整批加入 Zabbix，確認主機已啟用、最近十分鐘有資料，並檢查下線告警是否啟用。下線告警檢查依賴 Zabbix 告警部署在範本中建立、帶有 `lab-mail=host-down` 標籤的觸發器，缺少時 `check` 會回報 NG。GPU 主機也會檢查 GPU 資料。跳過 `monitor` 的類別和還在等 Docker 或重開機的主機不會加入。新增後預設最多等五分鐘，逾時會保留設定，可用 `--from zabbix` 續跑。

也可以在管理用電腦的 repo 根目錄單獨執行。新增或檢查時把 `<群組清單>` 換成類別的 `ALLOW` 值，多個群組用逗號分隔。已裝 GPU exporter 的主機加上 `--gpu auto`。

```bash
bash monitor/zabbix/add-node.sh add --host box-01 --groups '<群組清單>'
```

新增時會依 `access` 檔順序，將群組欄與登入群組有交集、且正規式尚未涵蓋這台主機的規則名稱寫進標籤，例如 `access: team+other`。若正規式讓不能登入的群組也看得到主機，新增會停止，請先修正該規則。

以下指令會檢查資料與告警，並核對 Zabbix 可見範圍是否與登入群組一致，不修改設定。

```bash
bash monitor/zabbix/add-node.sh check --host box-01 --groups '<群組清單>'
```

移除前會要求確認。刪除 Zabbix 主機也會刪除歷史資料。

```bash
bash monitor/zabbix/add-node.sh remove --host box-01
```

腳本只讀取 `access`，略過 `super` 規則。沒有群組有交集的規則時不加標籤，並警告只有 Super admin 看得到。

即使從 NAS 本機的 `127.0.0.1` 登入，Container Station API 仍要求兩步驟驗證，因此腳本透過 SSH 在 NAS 上用 Docker 啟動 `zabbix-setup`。檔案由 File Station API 讀寫，NAS 與 Zabbix 的登入請求都在 NAS 本機送出。

### 驗證

`verify` 逐項印出 `OK` 或 `NG`，有 `NG` 時結束碼非零。

- 主機名稱、管理帳號(含 `AllowUsers`/`AllowGroups`/`DenyUsers`/`DenyGroups` 不會擋到它;比對和 sshd 一樣分大小寫,`帳號@位址` 會比對網段內的位址)、tailscale 已移除
- 校時來源只有 NAS(timesyncd 會檢查實際生效的來源、備用來源、DHCP 給的來源)
- `apthold` 確認 APT 和 snap 已[停止自動更新](#停止自動更新)，可用 `--skip apthold` 跳過
- `language` 確認[主機語言](#主機語言)是英文，可用 `--skip language` 跳過
- `dockergc` 確認 [Docker 空間清理](#docker-空間清理)已啟用，可用 `--skip dockergc` 跳過
- sssd 執行中、LDAP 網域沒有離線、可登入群組和類別的設定完全相同、查得到第一個可登入群組
- NAS 資料夾都已掛載，類別設定應該掛的資料夾沒有缺少，來源是設定的 NAS，實際掛載和 `/etc/fstab` 一致;類別不掛共用資料夾時，確認沒有共用資料夾的設定
- docker:rootful socket 沒有 LDAP 群組的 ACL;rootless 用 `install-rootless-docker.sh check` 檢查(有 `LDAP_CHECK_USER` 時也確認該帳號碰不到 rootful socket、自己的 daemon 有回應),`--rootless no` 的類別確認沒有 rootless 設定
- syslog 送出一筆 `onboard-verify` 的測試訊息(用 `auth.notice`,在轉送到 NAS 的範圍內;要到 NAS 確認收到)
- node-exporter 的 9100、GPU exporter 的 9835(Jetson 9101)有回應
- 安全檢查(`verify.sh audit`):
  - 有密碼、而且 SSH 接受密碼登入的本機帳號
  - 網段內或網段外的連線也算，只要接受密碼就列出
    - 例外:`CLASS_<類別>_PASSWORD_LOGIN_OK` 列出的帳號(owner 同意保留密碼登入)只列出、不算問題
  - sudoers(`/etc/sudoers` 與它 include 的檔案，含有引號的路徑)裡不存在或不是管理用的帳號、群組;`User_Alias` 會展開，別名裡的 `!名稱` 是排除，不算授權
  - `NOPASSWD`、`Defaults !authenticate`
  - sssd 每個網域都要用 `access_provider = simple`，且 `simple_allow_groups` 或 `simple_allow_users` 至少一份非空
  - Wi-Fi 群組或已設定的設備群組(名稱或 gid)出現在 sssd `simple_allow_groups`、sshd `AllowGroups`、sudoers、docker socket 的 ACL
  - 所有 LDAP 帳號都有的群組出現在 sssd `simple_allow_groups`、sshd `AllowGroups`、sudoers。docker socket 的 ACL 不算：沒有登入權限就用不到 docker
  - 不用 `DenyGroups` 擋 Wi-Fi 群組或設備群組。同時在可登入群組的人照常能登入

遠端執行時，最後確認 `SESSION_USER`（未設定時用 `ADMIN_USER`）能用金鑰登入，並確認 `ADMIN_USER` 拒絕密碼登入。設定 `SESSION_USER` 時，`verify.sh here --admin-pubkey` 會把 `ADMIN_PUBKEY` 交給 `admin-account.sh check --pubkey`，逐把比對備援帳號的公鑰指紋，缺少的指紋會列為 NG。

實際用 LDAP 帳號登入，確認 NAS 連結與個人資料夾讀寫。啟用 rootless Docker 時，首次登入分配 subuid/subgid 後，由管理帳號在目標主機檢查。

```bash
sudo /usr/local/sbin/lab-rootless-docker check --user <LDAP帳號>
```

### 移除舊的本機帳號

`new-host.sh` 用 `--login` 指定一般安裝帳號時，上線最後的 `cleanup`（在 `verify` 前）會自動刪掉這個安裝帳號，連同家目錄（2026-12-31 owner 決定：所有帳號都對齊 LDAP 與管理帳號）。順序是：其他步驟做完後，先從管理端確認 `SESSION_USER`（未設定時用 `ADMIN_USER`）能用金鑰登入，再用同一帳號登入，在主機上用 [remove-account.sh](remove-account.sh) 確認管理帳號的 SSH 設定、`LDAP_CHECK_USER` 用 `getent` 查得到，結束這個帳號的程序，再 `userdel -r`；最後驗證。`LDAP_CHECK_USER` 必須是 LDAP 帳號，在 `/etc/passwd` 裡有同名本機帳號時不算通過。`userdel -r` 失敗或家目錄還在時算失敗。有給 `--login` 時，`--remove-account` 只能是同一個帳號；`cleanup` 只能從管理端用遠端模式執行，直接在主機上用 `here` 跑會停下。任何一項沒過就停下，不刪，修好後加 `--from cleanup` 接著做。不想刪時加 `--skip cleanup`。

`dgx` 類別也一樣：用 `--login dgx` 上線時，廠商本機帳號 `dgx` 會在 `cleanup` 連同家目錄刪掉。下面是手動處理的做法（`--skip cleanup` 或要保留資料時）。

先確認管理帳號能用金鑰登入和 sudo、LDAP 帳號能登入，再取得本人同意。備份帳號檔及家目錄。同名同一人走[併入 LDAP](../ldap/README.md#併入-ldap--merge-to-ldap)，不同名用 [migrate-local-account.sh](#舊的本機帳號與孤兒設定) 搬移、比對並鎖定舊帳號。尚不能刪除的帳號先停用。

只有確認安裝帳號已無資料要保留，才在目標主機連同家目錄刪除。

```bash
sudo userdel -r <安裝帳號>
```

接著更新稽核規則，否則 `verify` 會回報規則檔過期。

```bash
sudo bash onboard/host-audit.sh here
```

檢查 sudoers、`/etc/subuid`、`/etc/subgid` 是否殘留舊帳號，有殘留再清理。

```bash
sudo bash onboard/cleanup-orphans.sh check
sudo bash onboard/cleanup-orphans.sh here
```

回到管理端，將上線指令加上 `--from verify`，確認零 NG，再做[一致性稽核](#多台主機一致性稽核)。

### 上線紀錄

公開 issue 只記類別、完成項目、驗證摘要與待辦。私有清單核對 DHCP、DNS，記下設定例外、備份位置、帳號搬移與刪除同意、驗證和稽核結果。敏感細節留在管理端。

## 使用者設定 SSH key

從 NAS 下載整個 `lab-info/ssh/<代號>/` 資料夾，在自己的 Linux 或 macOS 電腦上進入該資料夾執行一行指令。

```bash
bash user-ssh-key.sh
```

預設執行 `setup`，讀取腳本旁 `README.md` 的「完整名稱」欄。確認主機、帳號和公鑰路徑後，腳本會逐台試用金鑰登入，只為需要的主機安裝公鑰。完成後可用 `ssh <短名稱>` 連線。

- `~/.ssh/config.d/lab-hosts.conf` 只有一個登入帳號時會沿用，否則會詢問。直接按 Enter 採用本機帳號。
- 優先沿用這份說明中主機共用的唯一金鑰，須有對應的 `.pub`。沒有重疊主機時，`setup` 會查看整份設定。若無法沿用，會從 `~/.ssh` 選取成對的金鑰。只有一組就直接用，多組時列出選單，沒有時建立 `~/.ssh/id_ed25519`，不覆寫既有檔案。
- 腳本會用說明旁的 `known_hosts` 驗證主機，設定成功後將缺少的行加入本機 `~/.ssh/known_hosts`。兩處都沒有紀錄時，請先向管理員核對指紋再接受。主機金鑰不符時請找管理員。
- OpenSSH 8.4 起可輸入一次共用登入密碼。直接按 Enter、讀不到密碼或版本較舊時，由 SSH 逐台詢問。共用密碼在首次密碼登入成功前遭拒時，腳本會立即停止，不更新連線設定，結束碼為 1。其他主機失敗時會繼續，結束碼為 3，可排除問題後重跑。

從專案根目錄執行時可明確指定帳號、說明與私鑰路徑。只會傳送對應的 `.pub`。要另建金鑰，將 `--key` 換成 `--new`。加上 `--yes` 略過操作確認時，須指定帳號與金鑰。

```bash
bash onboard/user-ssh-key.sh setup --user user-a --guide lab-info/ssh/site-a/README.md --key ~/.ssh/key-a
```

在下載的資料夾執行以下指令可移除遠端完全相同的公鑰行和這份說明的本機主機設定。若無法從對應主機確定唯一金鑰，須加上 `--key ~/.ssh/key-a`。`remove` 直接使用密碼登入，保留本機金鑰、`Include` 和既有主機金鑰。即使部分主機失敗，也會移除本機主機設定，重跑時須加上 `--key`。

```bash
bash user-ssh-key.sh remove
```

## 參考

### 步驟與腳本

查類別的步驟與掛載清單時不必連線。

```bash
bash onboard/onboard.sh info --config ../conf/onboard.conf --class <類別>
```

`new-host.sh` 多台時先檢查登入，再做 `add-host` 和 `nfs`，接著分段並行執行到 `verify`，最後整批執行 `zabbix`。所有類別都在 `noise` 後執行 `sshdlog`，接著才是適用的 `mdns` 步驟。指定 `--merge-to-ldap` 時順序改為 `ldapca`、`ldap`、`uid`，重跑也要帶相同名單。

| 步驟 | 做什麼 | 腳本 |
|---|---|---|
| `hostname` | 主機名稱、`/etc/hosts` 的本機對應;有 cloud-init 時避免重開機被改回 | [`hostname.sh`](hostname.sh) |
| `admin` | 本機管理帳號：只能用 key、只接受實驗室網段，有 sudo | [`admin-account.sh`](admin-account.sh) |
| `tailscale` | 移除 tailscale(沒裝時只處理套件來源) | [`remove-tailscale.sh`](remove-tailscale.sh) |
| `timesync` | 只向 NAS 校時(chrony 或 systemd-timesyncd) | [`time-sync.sh`](time-sync.sh) |
| `apthold` | [停止自動更新](#停止自動更新)，保留 APT 套件清單更新 | [`apt-hold.sh`](apt-hold.sh) |
| `uid` | 本機帳號改號、`UID_MIN`/`GID_MIN` 5000 | [`../ldap/fix-local-uid.sh`](../ldap/fix-local-uid.sh) |
| `ldapca` | 設有 `LDAP_CA` 時安裝 CA 並啟用憑證驗證 | [install-ldap-ca.sh](../ldap/install-ldap-ca.sh) |
| `ldap` | LDAP 登入(sssd)、可登入與可 sudo 的群組 | [`../ldap/install-sssd-ldap.sh`](../ldap/install-sssd-ldap.sh) |
| `desktop` | server 類別跳過，其他類別在目標機器執行 `check`，回傳 0 才套用桌面修正，回傳 2 會列出原因並跳過 | [`../desktop/install-desktop-fixes.sh`](../desktop/install-desktop-fixes.sh) |
| `homes` | 節點本機的 LDAP 家目錄改成群組是類別第一個 `SUDO` 群組、`0750`(管理員進得去，其他人進不去);`SUDO=none` 時不做 | [`../ldap/install-home-perms.sh`](../ldap/install-home-perms.sh) |
| `sessionkey` | 安裝個人管理帳號的公鑰，未設 `SESSION_USER` 時不用做 | [`session-key.sh`](session-key.sh) |
| `language` | [主機語言](#主機語言)設成英文，中文系統目錄改成英文名稱 | [`language.sh`](language.sh) |
| `folders` | 掛載類別指定的 NAS 資料夾 | [`../ldap/nas-nfs-access.sh`](../ldap/nas-nfs-access.sh)、[`../ldap/install-nas-folders.sh`](../ldap/install-nas-folders.sh) |
| `engine` | 用 Docker 官方 apt 來源(download.docker.com)安裝 docker-ce、docker-ce-cli、containerd.io、buildx、compose、docker-ce-rootless-extras;原本是 Ubuntu `docker.io` 時同一次 apt 交易換掉(不 purge,`/var/lib/docker` 保留,docker 重啟一次)。金鑰指紋不符就停 | [`docker-engine.sh`](docker-engine.sh) |
| `rootless` | LDAP 帳號用自己的 rootless docker(`CLASS_<類別>_ROOTLESS=no` 時，已安裝過才移除設定) | [`../ldap/install-rootless-docker.sh`](../ldap/install-rootless-docker.sh) |
| `docker` | 拿掉 rootful docker socket 上 LDAP 群組的 ACL(只留本機 docker 群組);排在 `rootless` 後面,rootless 裝失敗時不會先把 docker 拿走 | [`../ldap/install-docker-access.sh`](../ldap/install-docker-access.sh) `remove` |
| `dockergc` | 限制系統 Docker 的[建置快取與清理舊映像](#docker-空間清理)，不重啟 Docker | [`docker-gc.sh`](docker-gc.sh) |
| `syslog` | 紀錄送到 NAS、時區 | [`../syslog/install-syslog.sh`](../syslog/install-syslog.sh) |
| `hostaudit` | Bash 歷史紀錄時間、auditd 檔案異動稽核與轉送 | [`host-audit.sh`](host-audit.sh) |
| `servermode` | 只有 `CLASS_<類別>_SERVER=yes` 的類別移除桌面套件，改用文字模式開機 | [`server-mode.sh`](server-mode.sh) |
| `noise` | [主機降噪](#主機降噪)，逐項判斷是否適用 | [`host-noise.sh`](host-noise.sh) |
| `sshdlog` | [記錄被拒絕的 SSH 公鑰](#記錄被拒絕的-ssh-公鑰) | [`sshd-log.sh`](sshd-log.sh) |
| `mdns` | 啟用 [mDNS](#mdns)，廣播 `<hostname>.local` | [`mdns.sh`](mdns.sh) |
| `monitor` | node-exporter(docker 容器，埠 9100) | [`../monitor/client/install-node-exporter.sh`](../monitor/client/install-node-exporter.sh) |
| `reboot` | [重開機](#重開機)與 NVIDIA 核心模組檢查 | [`reboot.sh`](reboot.sh) |
| `gpu-exporter` | GPU exporter(NVIDIA 9835、Jetson 9101),只有 `CLASS_<類別>_GPU=yes` 的類別 | [`../monitor/client/install-gpu-exporter.sh`](../monitor/client/install-gpu-exporter.sh) |
| `cleanup` | 移除指定的安裝帳號 | [`remove-account.sh`](remove-account.sh) |
| `verify` | 驗證主機設定與安全性，不檢查待重開標記 | [`verify.sh`](verify.sh) |
| `zabbix` | 加入 Zabbix，確認最新資料與下線告警（由 `new-host.sh` 執行） | [`../monitor/zabbix/add-node.sh`](../monitor/zabbix/add-node.sh) |

實驗室沒有對外網路時，目標機器下載不到東西，所以 `monitor`、`gpu-exporter` 要的檔案在管理用電腦上準備，再跟腳本一起複製過去:

- `monitor` 依目標架構讀取 `monitor/client/images-<amd64|arm64>.lock`。管理電腦用 Docker 按 digest 拉取 node-exporter，掛上安裝腳本指定的 tag，存成 `node-exporter.tar` 後還原原有的 tag。管理電腦先比對 lock 的 Image ID，目標機器在 `docker load` 後確認架構並再次比對 Image ID，通過才安裝。兩端都從 `docker save` 的 `manifest.json` 讀取設定檔的 SHA-256，因為使用 containerd 儲存映像檔時，`docker inspect` 的 `.Id` 可能是 manifest digest。lock 只保證載入的映像檔；主機上已有同 tag、同參數的容器在執行時，安裝腳本不會重建容器。
- `rootless`:`engine` 步驟裝好官方的 `docker-ce-rootless-extras` 後不用準備。`engine` 跳過、又連不到 docker.com 的 docker-ce 機器,要把和 docker-ce 同版本的 `docker-ce-rootless-extras_*.deb` 放在 `--stage DIR` 的 `rootless/` 底下(here 模式;遠端模式也可以給 `--stage DIR`,只會把 `DIR/rootless` 帶到目標機器),見 [`../ldap/README.md`](../ldap/README.md#install-rootless-docker)。
- `gpu-exporter`:電腦端用 `install-gpu-exporter.sh` 裡固定的版本與 sha256 下載並比對檔案，目標機器用 `here --src` 安裝。目標機器沒有 NVIDIA GPU 時停止。

失敗時不會自動回復前面完成的步驟。修改前留存的 `*.bak-<日期>` 可供手動還原。移除 Tailscale 會直接刪除節點金鑰，不留備份。

### 參數

| new-host.sh 參數 | 用途 |
|---|---|
| `--jobs N` | 同時處理的主機數上限，預設 10，可設 1 到 50 |
| `--class`、`--login` | 必填類別，選填首次登入帳號。選 `auto` 時限一台且必須給 `--login` |
| `--config`、`--add-host-config` | 分別指定兩份設定檔。後者未給時先查 `ADD_HOST_CONF`，再用預設位置 |
| `--bind-pw-file`、`--nas-pw-file` | LDAP 查詢、NAS 管理員密碼檔 |
| `--from <步驟>` | 從指定步驟開始，也可指定 `add-host`、`nfs` 或 `zabbix` |
| `--merge-to-ldap <清單>` | 逗號分隔同名帳號，不能包含管理帳號 |
| `--current-ip <名稱>=<位址>` | 指定目前位址，可重複 |
| `--nas-user <帳號>` | `nfs` 和 `zabbix` 用這個 NAS 帳號，不再問「NAS 帳號」（交給 `nas-nfs-access.sh`、`add-node.sh` 的 `--no-user-prompt`） |
| `--login-pw-file <檔案>` | `--login` 帳號的密碼檔（600，不能放在 repo 裡）。`ADMIN_USER` 只用於 sudo。一般安裝帳號的 ssh 用 `SSH_ASKPASS` 從檔案帶密碼、只試一次；那一段的 sudo 也用它 |
| `--admin-pw-file <檔案>` | 管理帳號的密碼檔（600，不能放在 repo 裡）。`admin` 那一步帳號還沒有密碼時用它設定；未設 `SESSION_USER` 時也供本機管理帳號執行 sudo |
| `--session-pw-file <檔案>` | 個人管理帳號的 sudo 密碼檔（600，放在 repo 外）。個人帳號的 SSH 一律只用金鑰 |
| `--hostkey-fp <名稱>=<指紋>` | 主機金鑰指紋（在主機主控台用 `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` 看到的 `SHA256:…`），可重複，只有一台時可省略 `<名稱>=`。第一次連線前掃描比對，不符就停下，不登入也不寫 known_hosts；相符時用 ssh 設定的別名寫進 known_hosts。known_hosts 已有這台但沒有這把金鑰時也停下，不會自動刪除。之後這次上線的每個 ssh 連線（包括重新連線與刪帳號前的檢查）都只信任這把金鑰。未提供指紋且 known_hosts 有這台的多把金鑰時，掃描主機並固定使用其中一把相符的金鑰，都不符就停止。未提供且 known_hosts 沒有這台時，開始前依序從 `--current-ip`、租約、保留 IP 找位址，掃描 Ed25519 指紋並請你核對。只做 `zabbix` 時不用提供 |
| `--skip <步驟,步驟>` | 跳過這些步驟，其他照做，可用的步驟同 `--from`。`add-host`、`nfs`、`zabbix` 由 `new-host.sh` 自己跳過，其餘交給 `onboard.sh --skip`。例如不想刪安裝帳號時用 `--skip cleanup`，不用另外寫設定檔。停下時印出的續跑指令會帶著它 |
| `--reboot auto\|manual`、`--reboot-wait <秒數>` | [重開機](#重開機)方式及等待上限，預設等 600 秒 |
| `--renew-wait <秒數>` | 等待換址，預設 180 秒 |
| `--dry-run`、`--yes` | 預覽，或正式執行時略過開始確認 |

下表供直接執行 `onboard.sh`（例如[單步補跑](#主機設定與續跑)）使用。`new-host.sh` 只接受上表參數，不轉傳其他選項。

遠端階段含 `folders` 時，管理端會先用 `NAS_NFS_ADMIN` 更新 NFS 名單，未設定時只提示手動處理。更新失敗要從該階段開頭續跑。

用 `--login` 指定一般安裝帳號連線時，腳本對那一段的 ssh 加 `-o PasswordAuthentication=yes`，蓋過管理端 ssh 設定裡對一般帳號關掉密碼登入的 `Match` 規則，第一次可以用密碼登入；管理帳號那一段和之後的驗證仍只用 key。

未設定 `SESSION_USER`，首次用非管理帳號遠端執行全程且未加 `--one-session` 時，先做到 `admin`，再換管理帳號從 `tailscale` 開始。若第二段停在更新名單，`tailscale` 到 `homes` 都還沒做。修好後移除 `--login`，用 `--from tailscale` 續跑，勿照錯誤訊息用 `--from folders`。

| onboard.sh 參數 | 用途 |
|---|---|
| `--config`、`--class`、`--name` | 遠端與 `here` 必填設定檔、類別、主機名稱 |
| `--host`、`--login` | 遠端必填目標位址或 SSH 別名，登入帳號預設為 `SESSION_USER`，未設定時用 `ADMIN_USER` |
| `--bind-pw-file`、`--nas-pw-file` | LDAP 查詢、NAS 管理員密碼檔 |
| `--merge-to-ldap` | 要併入 LDAP 的同名本機帳號清單 |
| `--dry-run` | 只列出預定步驟 |
| `--pubkey`、`--ldap-ca` | `here` 選填，覆寫 `ADMIN_PUBKEY`、`LDAP_CA` 的檔案路徑 |
| `--session-pubkey FILE` | 直接執行 `here` 的 `sessionkey` 時指定個人公鑰。遠端模式自動複製並帶入 |
| `--stage DIR` | 遠端可帶入 `rootless/` 離線套件，`here` 也可用監控套件 |
| `--skip a,b` | 跳過步驟，多次指定會合併 |
| `--login-pw-file`、`--admin-pw-file`、`--session-pw-file` | 遠端模式的密碼檔，規則同 `new-host.sh`。密碼不放到目標機器上：sudo 密碼、管理帳號密碼和 LDAP 查詢帳號密碼都經 ssh 的標準輸入交給 `sudo -S` 和目標機器上的 `onboard.sh`，只在執行期間放在 root 才能讀的 `/run`（tmpfs），LDAP 安裝步驟的暫存檔（`TMPDIR`）也在那裡，結束就刪。目標機器收不到分隔行時停下，不做任何步驟。這時沒有終端機可以輸入，所以那一段要做 `ldap` 時也要給 `--bind-pw-file`；未使用 `ADMIN_PW_NAS` 且有 `--login` 又要做 `admin` 時，`--login-pw-file` 和 `--admin-pw-file` 要一起給。sudo 密碼只交給 `sudo -S -v` 一次（錯了只算一次失敗，後面的密碼不會被當成 sudo 密碼），通過後才執行 `sudo bash …`。沒給 sudo 的密碼檔時照原本的方式在終端機輸入；這時 `--bind-pw-file` 仍先上傳到 `/tmp/onboard.*`，目標機器讀進 `/run` 後馬上刪掉。每一段開始前，會先刪掉同一個帳號在目標機器 `/tmp/onboard.*` 留下、超過 10 分鐘的密碼檔；`cleanup` 刪安裝帳號時，也一併刪掉它的 `/tmp/onboard.*`，正在執行的上線（systemd 的 `onboard-*`）用到的目錄除外，查不到 systemd 的狀態時全部不刪 |
| `--remove-account <帳號>` | 在 `cleanup` 刪掉這個安裝帳號，流程見[移除舊的本機帳號](#移除舊的本機帳號)；`new-host.sh` 有 `--login` 時會自動帶 |
| `--hostkey-fp SHA256:…` | 遠端模式第一次連線前比對主機金鑰指紋，規則同 `new-host.sh` |
| `--from <步驟>`、`--until <步驟>` | 指定起訖步驟 |
| `--no-nfs-allow` | `folders` 之前不改 NAS 的 NFS 允許名單(`new-host.sh` 已經一次處理好時用) |
| `--reboot auto\|manual`、`--reboot-wait <秒數>` | 預設手動重開。自動重開時預設等 600 秒 |
| `--one-session` | `reboot` 之前使用[單一 SSH 連線模式](#主機設定與續跑) |
| `--connect-ip`、`--host-key-alias` | `--one-session` 時從主機現在的 IP 連線，主機金鑰用保留 IP 那個名稱的別名 |
| `--renew-to`、`--renew-mac`、`--renew-wait` | `--one-session` 時，在 `folders` 之前讓這個 MAC 的網卡重新取得 IP、等它換到保留的 IP(NetworkManager 用 `nmcli connection up`,systemd-networkd 用 `networkctl reconfigure`:`renew` 只續原本的租約,NAS 的 DHCP 不會回應，換不到保留的 IP),換好後重新啟動執行中的 sssd;網卡不是 DHCP、連線的 IP 不在那張網卡上或 systemd 沒有 `networkctl reconfigure`(例如 Ubuntu 18.04)時，一開始就停下 |
| `--stop-without-docker` | `--one-session` 時,在第一個需要 docker 的步驟前檢查。預設在 `rootless` 前檢查,若跳過 `rootless` 或設為 `CLASS_<類別>_ROOTLESS=no`,則在執行 `monitor` 前檢查。主機沒有 docker 就停下,結束碼 3,並提示從該步驟續跑。 |

### 設定檔

格式是每行 `KEY=值`,值不能有引號、`$`、`;`。範例:[`onboard.conf.example`](onboard.conf.example)。

| 鍵 | 用途 |
|---|---|
| `NAS` | NAS 的名稱或 IP(LDAP、NFS、校時、syslog) |
| `NAS_SSH` | 登入 NAS 的 SSH 名稱，供 `ldap/init-nas-home.sh` 使用（需能執行 docker）。設定 `ADMIN_PW_NAS` 時必填，須能讀密碼檔並執行 openssl |
| `ADMIN_PW_NAS` | 選填，NAS 上密碼檔的絕對路徑，限英數字、點、底線、斜線和連字號。留空停用 |
| `AUTO_CLASS_NVIDIA`、`AUTO_CLASS_OTHER` | `--class auto` 偵測到 NVIDIA 顯示卡和未偵測到時分別使用的類別 |
| `LDAP_DOMAIN` | LDAP 網域 |
| `SCAN_USER` | LDAP 查詢帳號,預設 `ldap-reader` |
| `TLS_REQCERT` | 交給 `install-sssd-ldap.sh --tls-reqcert`;有 `LDAP_CA` 時要是 `hard` 或 `demand` |
| `LDAP_CA` | LDAP CA 憑證(管理用電腦上的路徑)。有設時 `ldapca` 步驟把 CA 裝到目標機器並改成驗證 NAS 憑證,`ldap`、`verify` 也會帶入。見 [LDAP 憑證驗證](../ldap/README.md#ldap-憑證驗證自建-ca) |
| `SUBNET` | 實驗室網段，管理帳號只接受這個網段的 SSH |
| `ADMIN_USER`、`ADMIN_UID` | 本機管理帳號與 UID(5000 以上，沒給就用第一個沒被用的) |
| `ADMIN_PUBKEY` | 本機管理帳號的公鑰檔，可放多把，每行一把（管理用電腦上的路徑） |
| `SESSION_USER` | 選填，個人 LDAP 管理帳號。格式同 `ADMIN_USER`，兩者不能相同 |
| `SSH_IDENTITY` | 設定 `SESSION_USER` 時必填個人私鑰路徑，公鑰為 `<SSH_IDENTITY>.pub`。未設定時可省略，沿用 SSH 設定 |
| `TIMEZONE` | 時區，預設 `Asia/Taipei` |
| `PERSONAL`、`SHARED` | NAS 資料夾,`none` = 不掛;兩個都是 `none` 時不安裝，原本有設定就移除 |
| `SKIP` | 所有機器都跳過的步驟 |
| `LDAP_CHECK_USER` | 驗證時用來查詢的 LDAP 帳號。`new-host.sh` 有給 `--login`、最後要刪安裝帳號時必填；安裝帳號和它同名時要加 `--merge-to-ldap` |
| `NAS_NFS_ADMIN` | NAS 管理員帳號,`folders` 用來把目標 IP 加進 NFS 允許名單(可省略,省略時只印出手動指令) |
| `WIFI_GROUP` | Wi-Fi 用的 LDAP 群組，與 RADIUS 設定一致。只給無線登入，類別的 `ALLOW`、`SUDO` 含它時 `onboard.sh` 會停下 |
| `DEVICE_GROUP` | 設備用的 LDAP 群組，可省略或留空，預設不檢查。使用時須與 `devices.conf` 的 `GROUP` 一致。設備群組不授予登入、sudo 或系統 Docker 權限，類別的 `ALLOW`、`SUDO` 含它時 `onboard.sh` 會停下 |
| `EVERYONE_GROUP` | 所有 LDAP 帳號都有的群組(NAS 新帳號自動加入)。只在 Wi-Fi 群組的人也有它，所以類別的 `ALLOW`、`SUDO` 含它時 `onboard.sh` 會停下 |
| `CLASS_<類別>_*` | 見下一節 |

### 機器類別

每台機器屬於一個類別，類別決定誰可以登入、誰可以 sudo、能不能用 docker。群組名稱只寫在自己的設定檔。

| 鍵 | 用途 |
|---|---|
| `CLASS_<類別>_ALLOW` | 可登入的 LDAP 群組(必填) |
| `CLASS_<類別>_SUDO` | 可 sudo 的 LDAP 群組(必填,`none` = 不給) |
| `CLASS_<類別>_DOCKER` | `remove`(預設,拿掉 LDAP 群組的 socket ACL)、`skip`;`install` 已不提供(#64) |
| `CLASS_<類別>_ROOTLESS` | `yes`(預設)= 裝 rootless docker,`no` = 不裝,有設定就移除 |
| `CLASS_<類別>_PERSONAL`、`CLASS_<類別>_SHARED` | 覆蓋全域的資料夾設定 |
| `CLASS_<類別>_SKIP` | 這個類別跳過的步驟 |
| `CLASS_<類別>_GPU` | `yes` = 裝 GPU exporter |
| `CLASS_<類別>_SERVER` | `yes` = 改成純 server 模式，不套用桌面修正，預設 `no` |
| `CLASS_<類別>_OFFLINE_DAYS` | 連不到 NAS 時 LDAP 帳號離線登入的期限天數(交給 `install-sssd-ldap.sh --offline-days`)。沒設 = 30 天,`0` = 不過期(場域主機) |
| `CLASS_<類別>_PASSWORD_LOGIN_OK` | owner 同意保留密碼 SSH 登入的本機帳號，逗號分隔。驗證時列出，不算問題 |

範例設定檔有六個類別:

| 類別 | 用途 | 可登入 | docker | NAS 資料夾 | 監控 |
|---|---|---|---|---|---|
| `cluster` | 小主機、樹莓派等叢集節點 | 管理者與一般使用者 | LDAP 帳號用 rootless | 個人、共用 | node-exporter |
| `gpu` | GPU 伺服器 | 管理者與 GPU 使用者 | LDAP 帳號用 rootless（見 [GPU 設定](../gpu/README.md)） | 個人、共用 | node-exporter、GPU exporter |
| `jetson` | Jetson | 管理者、GPU 使用者與 Jetson 使用者 | LDAP 帳號用 rootless（見 [GPU 設定](../gpu/README.md)） | 個人、共用 | node-exporter、GPU exporter |
| `field` | 帶到場域、長時間離線的 Jetson | 同 `jetson` | LDAP 帳號用 rootless（見 [GPU 設定](../gpu/README.md)） | 個人、共用 | node-exporter、GPU exporter |
| `jump` | 跳板機 | 管理者與一般使用者(SSH 轉送要另外關，見下方) | LDAP 帳號用自己的 rootless docker(不能用 rootful) | 個人、共用 | 不裝 |
| `dgx` | NVIDIA DGX 等廠商預裝系統的 GPU 主機 | 管理者與 GPU 使用者 | LDAP 帳號用 rootless（見 [GPU 設定](../gpu/README.md)） | 個人、共用 | node-exporter、GPU exporter |

`field` 類別 = `jetson` 加 `OFFLINE_DAYS=0`(離線不過期)。風險與帶出去前的檢查清單見 [場域主機:離線不過期](../ldap/README.md#場域主機離線不過期)。

跳板機的 SSH 轉送由[分流腳本](../jump/README.md)關閉。先限制 `CLASS_jump_ALLOW` 只准管理者，兩份設定檔的 `ADMIN_USER` 要一致。直接在跳板機操作，於還原計時器到期前確認。

```bash
sudo bash jump/split-routing.sh here --config jump/split-routing.conf --dry-run
sudo bash jump/split-routing.sh here --config jump/split-routing.conf
sudo bash jump/split-routing.sh check --config jump/split-routing.conf
sudo bash jump/split-routing.sh confirm
```

確認一般使用者的 TCP、Unix socket、隧道、X11 和 agent 轉送都已停用，再開放一般使用者並單獨重跑 `ldap`。

```bash
sudo sshd -T -C user=<一般使用者>,addr=<來源位址>,host=<來源名稱>,laddr=<跳板機位址>,lport=22
```

已分流的跳板機重跑 `onboard.sh` 要加 `--skip admin`。重做 `admin` 可能重新開放轉送後才停止。此時立即重套上方分流設定並確認，關閉空窗期間建立的 SSH 連線（含 ControlMaster）。管理帳號改名也要更新分流設定並重套。改為只掛個人資料夾時，先用 [remove-nas-folders.sh](../ldap/remove-nas-folders.sh) 移除舊掛載設定再做 `folders`。

## 維護

### 伺服器改成純 server 模式

只有 `CLASS_<類別>_SERVER=yes` 的類別會執行並驗證 `servermode`，這些類別會跳過 [desktop/](../desktop/) 的桌面修正。將 `servermode` 加入 `CLASS_<類別>_SKIP` 時，驗證也會跳過這項檢查。

要保留桌面的主機，所屬類別設 `CLASS_<類別>_SERVER=no`（範例的 `cluster`）。直接在主機執行 `here` 不會讀類別設定，執行前先確認該主機不需要桌面。

`here` 移除桌面套件並改用 `multi-user.target` 開機，`check` 依相同規則檢查所有伺服器。

- [`server-mode.csv`](server-mode.csv) 的 `remove-apt`、`remove-snap` 可用 `*` 比對已安裝套件。萬用字元與自動偵測都略過 `keep`，完整名稱的 `remove-apt` 優先於 `keep`。
- 自動偵測擁有 X 或 Wayland 工作階段、可見應用程式 `.desktop` 的套件，以及有桌面捷徑的 snap。應用程式的 `[Desktop Entry]` 有 `NoDisplay=true`、`Terminal=true` 或 `Hidden=true` 就略過。
- 也偵測 Section 為 `games` 或 `*/games`，或 Provides 含 `x-display-manager`、`x-window-manager`、`x-session-manager`、`x-terminal-emulator`、`notification-daemon`、`polkit-1-auth-agent` 的套件。
- 保留網路設定（含 Wi-Fi）、CA 憑證、NFS、ACL、OpenSSH、SSSD/LDAP、Docker（含 rootless）、NVIDIA 驅動與 CUDA（含 Jetson 的 `nvidia-l4t-*`、TensorRT、DeepStream、VPI）、rsyslog、auditd、校時與自動更新。
- 保留 kdump 和記憶體測試，避免改寫 GRUB。保留 `dgxstation-grub`，因為移除會重寫 GRUB，重裝會改 EFI 開機項目。
- 若要移除的套件被 hold，`here` 會中止，請先執行 `apt-mark unhold <套件>`。
- 移除前先模擬一次。若會新裝 `block-apt` 列出的桌面套件、移除其他保留套件、升降級已安裝套件，或有指定移除的套件未列入移除清單，就中止，不做任何修改。
- 模擬通過後、移除套件前，若 `/usr/lib/netplan/00-network-manager-all.yaml` 存在且 `/etc/netplan/` 沒有同名檔，`here` 會以權限 `600` 複製到該目錄，讓 NetworkManager 在移除 `ubuntu-settings` 並重開機後仍管理有線網卡，`remove` 裝回 `restore-default` 後只在兩檔內容相同時刪除 `/etc` 的副本。
- 模擬與正式 `purge` 都以 `-o` 傳入全部 `keep` 樣式，不改手動安裝標記，也不升級套件，但寫入 `/etc/apt/apt.conf.d/90-server-mode-keep` 的 `APT::NeverAutoRemove` 設定會排除以 `linux-` 開頭的樣式，避免舊核心累積。
- 若 `snap list` 失敗，`here` 會中止，`check` 會回報問題。
- `remove` 會刪除上述設定檔、更新 apt 套件索引，一律裝回 `restore-default`，另裝回 `restore-available` 中有候選版本的套件，並設回 `graphical.target`，不還原遊戲、LibreOffice 與 snap。

在目標機器上執行(整個 `onboard/` 目錄要在機器上):

```sh
sudo bash onboard/server-mode.sh here
```

```sh
bash onboard/server-mode.sh check
```

恢復桌面:

```sh
sudo bash onboard/server-mode.sh remove
```

### 主機稽核 (`hostaudit`)

`syslog` 設定完成後，`hostaudit` 用 auditd 監看 sudoers、SSH 設定、帳號檔案、systemd、cron 和其他 `/etc` 內容的寫入與屬性變更。一般路徑只監看安裝時已存在的項目。重要路徑只要父目錄存在就會加入規則，之後新建也會被監看。稽核事件透過 `audisp-syslog` 以 `authpriv.info` 送到本機 rsyslog。rsyslog 只將檔案異動相關紀錄（有鍵名的 `SYSCALL`、`PATH`、`CWD`、`PROCTITLE`）及稽核設定與服務事件（`CONFIG_CHANGE`、`DAEMON_*`）轉送到 NAS。核心會排除 `BPF` 紀錄，本機與 NAS 都不保留。其餘完整稽核紀錄保存在本機 `/var/log/audit/audit.log`。

上線的 `cleanup` 刪除安裝帳號後會自動更新稽核規則。自行新增、刪除或鎖定本機帳號後，請執行 `sudo bash onboard/host-audit.sh refresh`，更新各帳號的 `~/.ssh/authorized_keys` 監看規則。若規則檔過期或不存在，`sudo bash onboard/host-audit.sh check` 會提示重跑 `here`。

規則檔含 `-i`，載入時遇到不存在的路徑會略過並繼續，`audit-rules.service` 也會顯示成功。要知道有沒有少載入，請執行 `check`。

`here` 遇到核心參數 `audit=0` 或 `audit=off` 會顯示該參數並停止。若 `auditctl -s` 的 `enabled` 不是 1 或 2，會嘗試啟動 auditd 再查一次。讀不到狀態或重查仍未啟用時會停止，不寫入設定（auditd 會留在開機啟動），也不會自行重新開機。

未安裝 rsyslogd 時仍會寫入過濾檔，讀不到 NAS 目的地時只寫入過濾規則，略過驗證與重啟。裝好後請重跑 `host-audit.sh here`。

`hostaudit` 會在 `/etc/systemd/system/auditd.service.d/nas-killmode.conf` 設定 `KillMode=mixed`，讓 auditd 在重啟時自行關閉 `audisp-syslog`，避免誤報外掛意外終止。

新開的互動式 Bash 會顯示歷史紀錄時間，每次顯示提示符號前把新指令追加到使用者的歷史檔，並保留追加前的結束碼。Bash 5.1 以上若使用 `PROMPT_COMMAND` 陣列，會在末尾新增一個元素，其餘情況則追加到字串。已有 `history -a` 時不重複追加。這項設定只適用於 Bash，zsh 和 fish 不受影響。使用者的 `~/.bashrc` 若稍後重新指定 `PROMPT_COMMAND`，會覆蓋自動追加的設定。Bash 歷史紀錄留在本機。

在目標機器上執行 `sudo bash onboard/host-audit.sh here --no-forward` 可先量測本機紀錄量。此時 `check` 會回報轉送未啟用。執行 `sudo bash onboard/host-audit.sh here` 開啟轉送，再用 `sudo bash onboard/host-audit.sh check` 檢查。`sudo bash onboard/host-audit.sh remove` 會移除本步驟的規則、上述 systemd 設定檔與 Bash 設定、停用稽核轉送，保留套件與原始外掛設定備份 `/etc/audit/syslog.conf.bak-nas`。

#### 不送 NAS 的重複紀錄

下列事件只留在主機的 journal 和 `/var/log/audit`，不送 NAS。`crit-` 類不受影響，紀錄和寄信都照舊。

| 不送的事件 | 判斷條件 |
| --- | --- |
| 套件安裝或移除時的逐檔異動 | 執行檔是 `/usr/bin/dpkg`，AppArmor 標記是 `unconfined`，規則是 `etc-change`，而且修改成功，或失敗原因是目標不存在、不是目錄、目錄不空 |
| rootless Docker 修改自己的網路規則 | 執行檔是 `iptables`、`nft` 或 `dockerd`，AppArmor 標記是 `rootlesskit` 或 `runc`，且執行者不是 root |
| `sshd` 沒有規則名稱的事件 | 執行檔是 `sshd` 或 `sshd-session`，內容與登入紀錄重複 |

systemd、cron、SSH 設定的異動由 `dpkg` 造成時仍照送。同一秒內若有其他應保留的事件，上列事件的附屬行（`CWD`、`PATH`、`PROCTITLE`）也會照送，寧可多送也不漏。

套件異動改送摘要，等級是 `authpriv.info`，不會寄信：

- `dpkg`：`/var/log/dpkg.log` 的安裝、升級、移除與清除，一個套件一行。
- `apt`：`/var/log/apt/history.log` 的執行指令（`Commandline`）與執行者（`Requested-By`）。

限制：

- 套件安裝腳本呼叫的 `deb-systemd-helper`、`tar`、`rm` 等程式，紀錄照送。稽核紀錄只有父程序編號，無法證明它們由 `dpkg` 啟動。
- 直接執行 `dpkg` 時沒有 apt 的執行者紀錄，請對照同一時間的 `sudo` 紀錄。摘要只讀系統預設的紀錄檔，其餘請查主機本機的稽核紀錄。
- 附屬行依事件時間判斷。主機短時間積壓數萬筆紀錄時，少數附屬行可能漏送，`SYSCALL` 不受影響。
- `/var/log/audit` 約保留 40 MB，異動多時不到一天就輪替。需要較早的逐檔紀錄時，用 `journalctl -t audispd` 查看（程式名稱依版本可能是 `audisp-syslog`）。

#### 會寄信的重要異動

NAS 只為嚴重度 ≤ 3 的訊息寄信。開啟轉送後，rsyslog 收到符合下表的 `SYSCALL`（`success=yes` 且鍵名以 `crit-` 開頭）時，會另送一筆 `nas-crit-change`（`authpriv.err`）。原本的 `authpriv.info` 紀錄照常轉送。

| 類別 | 路徑 | 寄信條件 | 合併規則 |
| --- | --- | --- | --- |
| sudo 權限 | `/etc/sudoers`、`/etc/sudoers.d` | 寫入或變更屬性成功 | 同主機跨類別 5 分鐘只寄第一筆 |
| 本機帳號與群組 | `/etc/passwd`、`/etc/shadow`、`/etc/group`、`/etc/gshadow` | 寫入或變更屬性成功 | 同上 |
| SSH 服務 | `/etc/ssh/sshd_config`、`/etc/ssh/sshd_config.d` | 寫入或變更屬性成功 | 同上 |
| SSH 登入金鑰 | `<home>/.ssh/authorized_keys` | 寫入或變更屬性成功 | 同上 |
| 身分驗證與名稱解析 | `/etc/pam.d`、`/etc/sssd`、`/etc/nsswitch.conf` | 寫入或變更屬性成功 | 同上 |
| 防火牆 | `/etc/nftables.conf`、`/etc/nftables.d` | 寫入或變更屬性成功 | 同上 |
| 稽核 | `/etc/audit` | 寫入或變更屬性成功 | 同上 |

SSH 登入金鑰涵蓋 root，以及 `/etc/passwd` 中 UID ≥ 1000 且登入 shell 不是 `nologin` 或 `false` 的帳號。設定時若尚無 `.ssh` 目錄，建立後需重跑 `hostaudit`。

信中以一行英文列出主機、路徑、帳號和指令，例如：

`host-01: critical file changed: /etc/passwd by lab-admin (useradd); further changes on this host within 5 min are logged only`

`by` 後的帳號是登入帳號（`auid`）。`auid` 缺少或為 `unset` 時，改用程序的 `uid`。帳號只有數字，或已刪除而顯示為 `unknown(N)` 時，都寫成 `uid N`。沒有任何帳號欄位時寫成 `unknown user`。

若信中顯示受監看的目錄路徑，表示該目錄內有異動。實際檔名請查 NAS 上同一時間、同一主機的 `PATH` 紀錄。auditd 將 `SYSCALL` 和 `PATH` 分成兩筆 syslog 訊息傳送，rsyslog 範本一次只能讀取一筆訊息，而 interpreted 格式沒有事件序號可供配對，因此信中無法列出實際檔名。

Ubuntu 26.04 的 sssd 每次啟動都會由 systemd 對 `/etc/sssd` 執行 `chown` 和 `chmod`。這類事件只記錄不寄信，也不佔用下述的 5 分鐘限流。判斷條件是 `ppid=1`、沒有登入帳號（`auid`），且程式是系統內建的 `chown` 或 `chmod`。紀錄中沒有服務名稱，因此其他 systemd 服務直接以這兩個程式修改 `/etc/sssd` 時，也只記錄不寄信。`/etc/sssd` 的其他異動仍會寄信。

第一筆通知後 5 分鐘內，同一主機的其他重要異動只記錄不寄信。rsyslog 重啟後計時歸零。apt 升級或 onboard 修改上述檔案時也會觸發通知。

`check` 會比對完整的過濾設定。腳本更新告警訊息後，請在每台已開啟轉送的主機重跑 `sudo bash onboard/host-audit.sh here`。

### 升級 Docker (`engine`)

只要還有舊格式的 Docker `.list`，即使已有 `docker.sources`，`check` 也會逐一列出舊檔並回報 NG。請在專案根目錄執行 `sudo bash onboard/docker-engine.sh here`。腳本會在首次更新套件清單前將舊檔移到 `/var/backups/docker-apt-*`，再建立 `docker.sources`。若中途失敗，Docker 來源可能暫時無法使用。排除錯誤後，重跑同一指令即可重建來源。

`here` 不升級已裝的套件。升級時依現有 apt 來源與優先順序，把已裝的 Docker 套件和 NVIDIA Container Toolkit 升到最新可用版本。升級期間 rootful Docker 可能會重啟一次。

先檢查鎖定清單。待升級套件若已鎖定，升級會停止。

```bash
apt-mark showhold
sudo bash onboard/docker-engine.sh upgrade
```

若 containerd.io 版本變更，列出的 rootless Docker 使用者請在工作可中斷時各自重啟服務。重啟前可能因 containerd shim 版本不相容而無法啟動新容器。重啟會停止該使用者正在執行的容器。

```bash
systemctl --user restart docker
```

所有主機執行 `here` 時都會設定 `/etc/apt/preferences.d/docker-official`。當廠商或 Ubuntu 的套件庫也提供同名套件時，apt 會優先從 `download.docker.com` 取得下列六個 Docker 套件。例如，Jetson 上 NVIDIA 對 *.nvidia.com 來源設的優先權為 600，低於此 pin 的 700。`here` 不會修改其他 apt preferences 檔案，包括 Jetson 上的 NVIDIA 設定。若缺少此 pin 檔或內容不符，`check` 會顯示 NG。

只有原先從廠商套件庫安裝 `docker-ce` 或已裝舊版 `docker-ce` 的主機，才需要接著執行 `upgrade` 升級到官方版本。

```text
Package: docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras
Pin: origin download.docker.com
Pin-Priority: 700
```

Jetson 的 toolkit 要沿用 JetPack 來源，改用 NVIDIA 的 toolkit 來源會移除 `nvidia-jetpack`。

### 升級 Ubuntu 版本

[release-upgrade.sh](release-upgrade.sh) 把主機升到下一個 Ubuntu LTS。腳本不會自己重開機，要重開時由管理者執行。整個流程在目標主機的 repo 根目錄用管理帳號操作。

- 升級會中斷服務，先確認沒有人登入，也沒有使用者的容器在跑。
- 主機下線超過 3 分鐘，監控會寄一封 `Host down`，恢復時再寄一封 `Host up`。
- 更新到新核心後，Ubuntu 的升級工具要求先重開一次。升級完再重開一次。

1. 備份並更新目前的版本。備份在 `/var/lib/onboard/release-upgrade/`，含密碼與主機金鑰，要複製到 NAS 的私密備份區。備份超過 24 小時要重新備份。下次再升級前先執行 `sudo bash onboard/release-upgrade.sh backup --force` 更新基準。

   ```bash
   sudo bash onboard/release-upgrade.sh backup
   sudo bash onboard/release-upgrade.sh update
   ```

2. 顯示需要重開機時，先檢查再重開。有任何 `NG` 就不要重開。

   ```bash
   sudo bash onboard/release-upgrade.sh precheck --stage update && sudo reboot
   ```

3. 檢查並開始升級。升級在 systemd 服務裡執行，SSH 斷線不受影響。

   ```bash
   sudo bash onboard/release-upgrade.sh check
   sudo bash onboard/release-upgrade.sh start
   ```

4. 升級中途 `sudo` 會暫時不能用，SSH 也可能有幾分鐘連不上，都會自己恢復。用管理帳號查進度，等服務不再是 `active` 後再執行 `status`。

   ```bash
   systemctl is-active onboard-release-upgrade
   ```

   ```bash
   sudo bash onboard/release-upgrade.sh status
   ```

   `status` 回傳 `3` 表示仍在執行。回傳 `1` 時不要重開機，也不要執行 `finish`，先查看 `/var/lib/onboard/release-upgrade/upgrade.log` 和 `/var/log/dist-upgrade/`。

5. 只有 `status` 回傳 `0` 才執行 `finish`。升級工具會停用第三方來源，`finish` 只恢復 Docker 來源，其他來源要自行恢復。先在等號後填入 LDAP 帳號，檢查通過才重開機。

   ```bash
   LDAP_ACCOUNT=
   sudo bash onboard/release-upgrade.sh finish &&
   sudo bash onboard/release-upgrade.sh precheck --ldap-user "$LDAP_ACCOUNT" && sudo reboot
   ```

6. 重開後驗證，通過才清掉舊套件。最後再跑一次[驗證](#驗證)。

   ```bash
   sudo bash onboard/release-upgrade.sh postcheck
   sudo bash onboard/release-upgrade.sh cleanup
   ```

改過的設定檔一律保留，新版的預設檔存成 `*.dpkg-dist` 或 `*.ucf-dist`，`finish` 會列出來。升級工具不會移除過時套件，避免 Docker 這類第三方套件被刪，清理由 `cleanup` 負責。

重開後連不回來時，到現場接螢幕和鍵盤。依情況處理

- 系統開不起來：GRUB 選單預設隱藏，開機失敗後再開一次，選單會停 30 秒。從 `Advanced options` 選舊核心，再查 `journalctl -b -1`。
- 系統開得起來但沒有網路：用管理帳號在主控台登入，先查 `ip -br link` 和 `nmcli device`。這時 GRUB 不會顯示選單，要換舊核心得先在 `/etc/default/grub` 調高 `GRUB_TIMEOUT`、把 `GRUB_TIMEOUT_STYLE` 改成 `menu`，執行 `sudo update-grub` 再重開。

升級失敗又決定不再升級時，`finish` 不會執行，要手動還原暫時設定。

```bash
sudo rm -f /etc/update-manager/release-upgrades.d/99-onboard.cfg /etc/apt/apt.conf.d/99zzz-onboard-release-upgrade
sudo systemctl unmask --runtime apt-daily.timer apt-daily-upgrade.timer
sudo systemctl start apt-daily.timer apt-daily-upgrade.timer
```

### 管理帳號的維護

管理帳號建立之後的維護動作，各有一支腳本。登入、保管密碼、新增與撤銷 key 等日常操作見 [LAB-ADMIN.md](LAB-ADMIN.md)。

改名(在目標機器上用 root 執行，不要用要改名的帳號本人 sudo,會停掉自己的連線):

```bash
sudo bash onboard/admin-rename.sh here  --from <舊帳號> --to <管理帳號> --subnet <實驗室網段> --dry-run
sudo bash onboard/admin-rename.sh here  --from <舊帳號> --to <管理帳號> --subnet <實驗室網段>
sudo bash onboard/admin-rename.sh check --from <舊帳號> --to <管理帳號> --subnet <實驗室網段>
```

- 用 `usermod -l`、`groupmod -n`、`usermod -d -m` 原地改名:UID/GID、家目錄內容、密碼、authorized_keys、群組成員都不變。
- 先寫入依 `--subnet` 產生的 `50-<管理帳號>.conf`(`sshd -t` 失敗時還原，帳號不動),帳號改名成功後才移除 `50-<舊帳號>.conf`;改名途中失敗時舊帳號的限制還在。
- sudoers(`/etc/sudoers`、`/etc/sudoers.d/*`)只換使用者欄位、Runas 清單、`Defaults:使用者`、`User_Alias`/`Runas_Alias` 的成員;`%群組` 只在主要群組這次被改名時才換，指令路徑不動。新內容先用 `visudo -c -f` 驗證，失敗時什麼都不改。
- `/etc/subuid`、`/etc/subgid`、crontab 的舊名稱換成新名稱。
- 舊帳號還有程序時先停止，停不掉就中止。root 與 UID 小於 1000 的系統帳號直接拒絕。
- 改名前先確認:`sshd_config` 有 `Include /etc/ssh/sshd_config.d/*.conf`、改名後的名稱不會被 `AllowUsers`/`AllowGroups`/`DenyUsers`/`DenyGroups` 擋掉、新名稱的群組與 crontab 還不存在;有一項不符就停止，什麼都不改。`check` 也會確認網段內允許新名稱登入。
- 寫入新的 drop-in 後立刻重新載入 sshd,全部做完、移除舊 drop-in 後再重新載入一次;重跑時也一律重新載入。
- passwd/group/shadow/gshadow/subuid/subgid 與改到的 sudoers、drop-in 都先留 `*.bak-<日期>`。
- 中斷後重跑會補做還沒完成的部分;兩個名稱都存在時停止，不猜要保留哪一個。

換 key(在管理用電腦執行，新舊私鑰旁邊都要有 `.pub`;有密碼保護的 key 先 `ssh-add`):

```bash
bash onboard/admin-key.sh rotate --host <主機一> --user <管理帳號> --old-key ~/.ssh/old_key --new-key ~/.ssh/new_key --dry-run
bash onboard/admin-key.sh rotate --host <主機一> --user <管理帳號> --old-key ~/.ssh/old_key --new-key ~/.ssh/new_key
bash onboard/admin-key.sh check  --host <主機一> --user <管理帳號> --key ~/.ssh/new_key --expect ~/.ssh/new_key.pub
```

- 順序：用舊 key 加入新 key(先備份 `authorized_keys.bak-<日期>`)→ 用新 key 實際登入 → 成功才移除舊 key → 確認舊 key 已經登入不了。
- 新 key 登入不了時不刪任何 key,結束碼非零，舊 key 還能用。
- 登入用 `BatchMode=yes`、`IdentitiesOnly=yes`,不共用 `ControlMaster` 連線;`~/.ssh/config` 的主機設定(`HostName`、`Port`、`ProxyJump` 等)照用。每次連線都從 `ssh -v` 確認最後認證成功的是指定那把 key 的指紋，用到設定檔裡其他 key 時視為失敗。
- 新 key 登入不了時，這次加進去的新公鑰會拿掉;`authorized_keys` 最後一行沒有換行時先補上;移除舊 key 時寫到暫存檔再整個取代。
- 其他 key(例如備用 key)保留。`check` 列出 `authorized_keys` 的指紋，有 `--expect` 時確認剛好只有這些 key。
- 舊 key 已經登入不了、新 key 可以時視為已經換好，重跑結果相同。

設 sudo 密碼:

```bash
bash onboard/admin-password.sh remote --host <主機一> --user <管理帳號> --key ~/.ssh/new_key
sudo bash onboard/admin-password.sh here --user <管理帳號>
sudo bash onboard/admin-password.sh here --user <管理帳號> --hash-file ./admin.hash
bash onboard/admin-password.sh check --host <主機一> --user <管理帳號> --key ~/.ssh/new_key
```

- 在終端機上詢問新密碼兩次(`remote` 再問一次目前的 sudo 密碼);stdin 不是終端機時一行一個：新密碼(有 `--hash-file` 時不讀),`remote` 接著是目前的 sudo 密碼(有 `--no-sudo-password` 時不讀)。
- 明碼只在記憶體裡：用 `openssl passwd -6 -stdin` 產生 hash,經 stdin 交給 `chpasswd -e`;`remote` 把 sudo 密碼與 hash 從 ssh 的 stdin 送過去，遠端是固定的指令：從 stdin 讀進變數，用 `sudo -S -v` 驗證後執行 `sudo -n chpasswd -e`;遠端 sudo 是 NOPASSWD 時不用 sudo 密碼。明碼和 hash 都不會出現在檔案、命令列參數、環境變數或遠端指令字串。
- `--hash-file` 用現成的 hash(`openssl passwd -6` 或 `mkpasswd` 產生,格式要完整),檔案權限要是 600 或 400,擁有者是執行者;用 sudo 執行時可以是執行 sudo 的人自己的檔案。
- 設定後確認 `passwd -S` 是 `P`;輸入明碼時再確認 hash 對得上(`remote` 實際用新密碼 sudo 一次)。
- 目前的 sudo 密碼輸入錯誤時 sudo 失敗、密碼不變;機器有 `pam_faillock` 時連續錯誤會暫時鎖住帳號。

多台一起輪換 sudo 密碼(在管理用電腦執行,用 ssh-agent 或 `~/.ssh/config` 的 key 登入):

```bash
bash onboard/lab-admin-passwd.sh --user <管理帳號> --dry-run <主機一> <主機二>
bash onboard/lab-admin-passwd.sh --user <管理帳號> <主機一> <主機二>
bash onboard/lab-admin-passwd.sh --user <管理帳號> --hosts-file ./hosts.txt
```

- 在終端機(`/dev/tty`)上詢問目前的密碼一次、新密碼兩次,都不顯示;`--dry-run` 只問目前的密碼。
- 一次一台:先開一條 ssh 連線,看到 sudo 真的在要密碼才送出目前的密碼,起一個 root shell 保留著(記下目前的 hash,確認是 `/etc/passwd`、`/etc/shadow` 裡唯一的本機帳號),在裡面用 `chpasswd` 從 stdin 設新密碼;再開新的 ssh 連線(不共用 `ControlMaster`)確認新密碼可以 sudo,通過後才試一次目前的密碼,要被明確拒絕;兩項都通過才關掉保留的連線。
- 驗證沒過時,保留的 root shell 把原來的 hash 寫回去並確認;保留的連線中斷、或 180 秒內沒收到確認時,遠端也會自己寫回。連線中斷時腳本會另開新連線檢查新密碼還能不能用,印出判斷結果。還原後 `/etc/shadow` 的「最後修改日」會是當天。
- 第一台失敗就停下,印出已完成、失敗、未處理的主機;修好後只對失敗與未處理的主機重跑(已完成的主機目前的密碼已經是新的)。Ctrl-C 也會先還原當下那台再印出同樣的摘要。
- 不用 `sudo -n` 探測;sudo 不需要密碼(`NOPASSWD`、`!authenticate`)時無法確認舊密碼失效,不改並停下。確認舊密碼失效那一次會在主機留下一筆 sudo 密碼錯誤紀錄,有 `pam_faillock` 時算一次失敗;新密碼驗證沒過時不會再試舊密碼。
- 密碼只經過 ssh 的 stdin,不會出現在命令列參數、環境變數、遠端指令字串或檔案;遠端登入 shell 要是 bash。主機若開了 sudo 的 `log_input`,root shell 收到的新密碼會被記錄,這種主機不要用這支腳本。
- `--dry-run` 檢查每台能用 key 登入、目前的密碼能 sudo、是本機帳號、不是 `NOPASSWD`,不改任何東西。

#### 管理類帳號的密碼輪換

下列管理類帳號各自的改密碼方式;改完都要用新密碼登入確認、確認舊密碼失效,再更新管理用電腦上的本機密碼檔(不放 GitHub):

- 各主機的本機管理帳號(sudo 密碼):`onboard/admin-password.sh`(單台)或 `onboard/lab-admin-passwd.sh`(多台)
- NAS 的 LDAP 伺服器管理者(Root DN)密碼:QTS「控制台 → LDAP 伺服器」,只改密碼欄位後套用(不要按初始化);改完確認 Root DN 綁定、LDAPS 憑證、各主機 sssd 仍然在線
- 實驗室交換器的網頁管理密碼:交換器網頁的「變更密碼」,或 `network/` 的交換器密碼腳本
- 路由器的網頁管理密碼:路由器網頁「系統管理 → 系統設定」,改之前先匯出設定檔備份
  - **SIM 路由器同一帳號連續登入失敗 3 次會鎖定，兩邊排程的失敗也算。** 整次輪換人工 `login-test` 合計失敗 1 次就停，先查原因。不要用舊密碼試登入。期間不要執行 `gateway/corp-nets.sh`、`gateway/cutover.sh` 或 `sim-watchdog/deploy.sh install`。
    1. **先停跳板機排程。** 執行 `sudo systemctl stop corp-routes.timer`。不要停正在跑的 `corp-routes.service`，中途停止可能少掉公司路由。等它自己跑完，用 `systemctl is-active corp-routes.timer corp-routes.service` 確認第一行是 `inactive`，第二行是 `inactive` 或 `failed`。
    2. **先備妥兩邊的新密碼。** NAS 的 `deploy.sh` 沒有暫停功能。`remove` 也會刪掉腳本、設定和狀態，不能當作暫停。兩邊各開一個具系統管理權限（UID 0）的 Bash，關閉指令追蹤。各自將 `file` 設為下列欄位指定的正式密碼檔絕對路徑，保留原終端機。
       - NAS 用 `INSTALL_DIR` 下的 `sim-watchdog.conf` 裡的 `ROUTER_PASSWORD_FILE`。
       - 跳板機用 `/etc/lab-split/corp-routes.conf` 裡的 `ROUTER_PW_FILE`。

       兩邊各執行一次。只在提示時輸入同一組新密碼，不放進指令列，也不印出檔案。兩邊都顯示「相同」且寫檔成功才繼續。中止時或重做第 2 步前，兩邊先執行 `rm -f "$tmp"`。

       ```bash
       umask 077
       tmp=$(mktemp "${file:?}.XXXXXX") && (
           trap 'rm -f "$tmp"' EXIT
           IFS= read -rs -p '新密碼：' first </dev/tty || exit 1
           IFS= read -rs -p '再輸入一次：' second </dev/tty || exit 1
           if [[ -z $first || $first != "$second" ]]; then
               printf '\n不同或空白\n'
               exit 1
           fi
           printf '%s\n' "$first" > "$tmp" && chmod 600 "$tmp" || exit 1
           trap - EXIT
           printf '\n相同\n'
       )
       ```

    3. **等 NAS 這輪剛跑完再改。** 先複製 NAS 的 `sim-watchdog.conf`，只把副本的 `ROUTER_PASSWORD_FILE` 改成 `$tmp` 的實際路徑。預先備好下一步指令。NAS 每分鐘啟動一次，從程序清單確認 `sim-watchdog.sh run` 已結束，兩邊都沒有人或程式正在登入，才改網頁密碼並登出。立即驗證、換檔，盡量縮短新舊密碼不同的時間。
    4. **先驗 NAS。** 在 NAS 執行 `bash 安裝目錄/sim-watchdog.sh login-test 設定檔副本`。把「安裝目錄」換成 `INSTALL_DIR` 的值，「設定檔副本」換成副本完整路徑。只有結束碼為 0 才立即執行 `mv -f "$tmp" "$file"`，成功後刪除副本。
    5. **再驗跳板機。** 在跳板機執行 `mv -f "$tmp" "$file"`，成功後執行 `sudo /usr/bin/python3 /etc/lab-split/corp_routes.py router-status`。看到 SIM 和介面狀態表示登入成功。SIM 未就緒時仍可能回傳非零。

    | 情況 | 處理方式 |
    |---|---|
    | 網頁已改，`login-test` 失敗 | 停止人工登入，不換正式檔。NAS 排程仍可能用舊密碼登入。先查排程失敗紀錄、鎖定狀態、網頁是否登出及副本路徑。 |
    | `login-test` 成功但 `mv` 失敗 | 保留暫存檔，修好權限或空間後只重做 `mv -f "$tmp" "$file"`，不要再登入驗證。 |
    | NAS 已換檔，跳板機沒顯示狀態 | 保留 NAS 新檔，計時器維持停止。查跳板機設定路徑、檔案擁有者、權限及憑證，不連續重試。 |
    | 要退回舊密碼 | 依第 1、2 步停跳板機排程、備妥兩邊舊密碼檔。人工失敗額度用完時，先等鎖定解除或登入網頁一次確認目前密碼，沿用該次登入。不確定就停。等 NAS 跑完且無其他登入 → 網頁改回並登出 → 立即在兩邊執行 `mv -f "$tmp" "$file"` → NAS 用正式設定檔跑一次 `login-test` → 跳板機跑一次 `router-status`。兩邊都成功才啟動 `corp-routes.timer`。若 NAS 的狀態檔（設定檔 `STATE_DIR` 下的 `state`，沒設定時是安裝目錄的 `state/state`）仍有 `login_rejected_hash` 值，在正式 `sim-watchdog.conf` 末尾另加一行 `# 密碼已退回`，改變雜湊以免排程跳過登入。工作站的設定檔也加同一行，否則下方檢查的設定檔會不符。等排程登入後確認 `login_rejected_hash` 和 `login_rejected_at` 都已清空。 |
    | 兩邊驗證成功，確認排程恢復 | 跳板機執行 `sudo systemctl start corp-routes.timer`，用 `systemctl is-active corp-routes.timer` 確認為 `active`。NAS 排程未停，等下一輪後做下方檢查。 |

    在工作站專案根目錄執行 `bash sim-watchdog/deploy.sh check --nas SSH別名`，代入實際別名。預設用 `sim-watchdog/sim-watchdog.conf`，可加 `--conf 設定檔路徑`。確認四項皆為 `ok` 且 `last_tick` 已更新。`check` 不驗證密碼。

服務用的唯讀綁定帳號(RADIUS、監控、sssd 使用)另外管理,不在這份清單裡。

### 舊的本機帳號與孤兒設定

機器在裝 LDAP 之前已經有人用本機帳號時,照 [LDAP 搬移流程](../ldap/WORKFLOW.md#1-c-已經在用的節點本機帳號換成-ldap-帳號)處理。名稱和 LDAP 帳號不同的本機帳號(1-C 第 2~4 步)用 [`migrate-local-account.sh`](migrate-local-account.sh);刪掉帳號後留下的設定用 [`cleanup-orphans.sh`](cleanup-orphans.sh)。

```bash
sudo bash onboard/migrate-local-account.sh check --local old-admin --ldap alice
sudo bash onboard/migrate-local-account.sh here  --local old-admin --ldap alice [--dry-run]
sudo bash onboard/migrate-local-account.sh here  --local old-admin --ldap alice --delete
sudo bash onboard/cleanup-orphans.sh check
sudo bash onboard/cleanup-orphans.sh here [--dry-run]
```

`migrate-local-account.sh`:

- 先檢查,有下列任何一項就停下,什麼都不改:舊帳號 uid < 1000(系統帳號)、LDAP 帳號查不到、舊帳號有執行中的程序、crontab、linger、`~/.config/systemd/user` 底下有 unit、目的地 `~<LDAP 帳號>/from-<舊帳號>/` 已存在、舊家目錄不在 `/home/<帳號>` 這一層、和其他帳號共用、本身是掛載點或底下有掛載點、和目的地不在同一個檔案系統(`mv` 會變成複製再刪除,中途失敗兩邊各剩一半;這種情況請手動複製)。程序、排程、linger、使用者服務要先和本人確認處理,搬走後它們會壞掉而且沒有錯誤訊息。
- 動手前把 `passwd`、`shadow`、`group`、`gshadow`、`subuid`、`subgid` 備份到 `/root/backup-<日期>/`(同一天第一次的版本叫原檔名,每次另外留 `*.before-<舊帳號>`)。
- LDAP 帳號在這台還沒有家目錄就先建立(0750,內容來自 `/etc/skel`)。
- 整個家目錄(含點檔)用 `mv` 搬過去,搬前搬後各做一份清單:每個檔案的 sha256、每個 symlink 的目標、檔案數、目錄數、symlink 數、位元組。清單放在備份目錄。
- 兩份清單不一致就停下,**不刪帳號**,資料留在目的地,用清單比對哪裡不同後手動處理。
- 一致才 `chown -R -h` 成 LDAP 帳號,並鎖定本機帳號(鎖密碼、帳號設為到期、shell 改 `/usr/sbin/nologin`;到期讓 PAM 拒絕 key 登入與連接埠轉送),在 LDAP 帳號家目錄留 `HANDOVER-from-<舊帳號>.md`。**預設不刪帳號**:刪除舊帳號要 owner 明確同意。
- 刪除要另外加 `--delete`:腳本先顯示帳號(`/etc/passwd` 那行、群組)和搬移結果(資料位置、搬移前後的清單摘要),要在終端機上親自輸入舊帳號名稱(不接受管線或檔案輸入)才 `userdel`(不加 `-r`)、刪同名群組、刪 `subuid`/`subgid` 的行(以 uid 數字寫的行,只在這個數字沒有其他帳號用時才刪)。輸入不對或沒有輸入就只鎖定,結束碼非零。可以先只鎖定,取得同意後再用 `--delete` 重跑;這時 LDAP 帳號如果已經改過 `from-<舊帳號>/`,會先列出和搬移時清單的差異(這時不再 `chown`,保留後來新增檔案的擁有者),再問確認。
- 家目錄以外屬於舊帳號的檔案、容器不處理,照 1-C 第 2 步先查。
- `--ldap` 只用 sss 查(`getent -s sss`),`/etc/passwd` 有同名帳號或 uid 小於 1000 時停下。舊家目錄的擁有者不是舊帳號、LDAP 帳號的家目錄不在 `/home/<帳號>` 或是 symlink 時也停下。
- 交接說明的位置已經有檔案或 symlink 時,只有內容開頭和備份目錄裡這支腳本寫的版本相同才附加刪除紀錄,其他情況不寫也不附加,內容留在備份目錄。
- 確認只檢查 stdin 是終端機,擋得住管線和檔案輸入,擋不住刻意用偽終端機自動輸入。
- 中途失敗時重跑會接著做:家目錄已經搬走、帳號還在(或只鎖定)時,先確認目的地和上次的清單一致才繼續;帳號已經刪了時,加 `--delete` 才補做剩下的群組、subuid/subgid、交接說明(沒有加只提示)。
- 做完再跑一次會顯示已經處理過。

`cleanup-orphans.sh`:

- `/etc/sudoers` 和 `/etc/sudoers.d/*` 裡第一個欄位是不存在的帳號或 `%群組` 的規則行(例如 `admin` 群組不存在時,Ubuntu 預設的 `%admin`)。名稱照 sudoers 的規則解析反斜線跳脫和雙引號(例如含空白的群組名)。多個名稱的清單只拿掉不存在的名稱,全部不存在才刪整行。無法解析的行、含 `!` 的清單、`Defaults`、別名、`#include` 不動;註解不算續行。
- 改完跑 `visudo -c`,失敗就印出它的訊息並全部還原。sudoers.d 檔只剩註解時整檔移到備份目錄(`#include`、`#includedir` 不算註解)。檔案先寫到同一個目錄的暫存檔再換上,寫入失敗時原檔不變。symlink 的檔案不檢查也不動,另外列出。
- `/etc/subuid`、`/etc/subgid` 裡不存在帳號的行。
- 檔名含 `.` 或結尾是 `~` 的 sudoers.d 檔 sudo 不會載入,分開列出,不動、不影響結束碼。
- 原檔備份在 `/root/backup-<日期>/`(同一天已經有的話加上時間)。這兩支腳本的備份都不是 `*.bak-<日期>`:sudoers.d 裡的備份檔會被當成「不會載入的檔案」。
- 這台用 sss 查帳號時,要 sssd 在跑而且 `sssctl domain-status -o` 每個網域都是 Online 才刪;不能確認(sssd 沒在跑、網域離線、沒有 `sssctl`)就只列出、不刪,結束碼非零。LDAP 離線時帳號、群組查不到,會被誤判成孤兒。
- `check` 有發現時結束碼非零。

### 多台主機一致性稽核

[`fleet.sh`](fleet.sh) 從管理用電腦一次檢查多台已上線的機器，比對它們是不是設定一致。只讀，不修改目標，也不在目標留下檔案(不會像 `verify.sh` 送 syslog 測試訊息)。

```bash
bash onboard/fleet.sh --hosts <主機一>,<主機二>,<主機三> --admin <管理帳號> --subnet <實驗室網段> \
    --nas <NAS> --allow-groups <可登入群組> --login <管理帳號> --identity ~/.ssh/key/<私鑰>
bash onboard/fleet.sh --config ../conf/onboard.conf --hosts <主機一>:cluster,<主機二>:gpu --login <管理帳號>
bash onboard/fleet.sh --hosts <主機一>,<主機二> --admin <管理帳號> --subnet <實驗室網段> --dry-run
sudo bash onboard/fleet.sh here --admin <管理帳號> --subnet <實驗室網段>
```

- 收集腳本用 ssh 送過去執行，要 root 權限:
  - 登入帳號是 root:收集腳本從 stdin 送過去(`bash -s`)
  - 不是 root:由目標的 `sudo` 詢問密碼。sudo 要用終端機問密碼，stdin 不能拿來送腳本，所以改成把腳本放在命令參數裡(base64);命令列不帶密碼。沒有終端機時(例如排程),sudo 要密碼就會失敗，這台列為「收集失敗」
- `--config` 讀 `ADMIN_USER`、`SUBNET`、`NAS`、`SSH_IDENTITY`;`主機:類別` 會用 `CLASS_<類別>_ALLOW` 比對可登入群組，沒有類別的主機用 `--allow-groups`;兩個都沒給時不比對可登入群組，只看各台是否相同
- 輸出 Markdown,分三段:
  - 總表：每台一列。OS、uid≥1000 的本機帳號、管理帳號 uid/群組、`sshd -T` 對管理帳號在網段內/外的實際結果、sudo、sssd 與可登入群組、NAS 掛載、rsyslog 轉送、校時來源、exporter 埠、failed units、殘留
  - 每台都相同的項目：所有收集成功的主機值都一樣的項目，含 sshd drop-in 與管理帳號 `authorized_keys` 的 sha256
  - 偏差清單
- 列為偏差的項目:
  - 管理帳號以外、uid≥1000 的本機帳號(`--ignore-users` 可以排除廠商帳號)
  - 沒有管理帳號;網段內不是只接受 key;網段外沒有拒絕管理帳號。`AllowUsers`/`DenyUsers`/`AllowGroups`/`DenyGroups` 照 sshd 的規則比對(`*`、`?` 是萬用字元，其他字元是字面值;`帳號@位址` 比對位址),和 `admin-account.sh` 相同
  - sudoers 有 `NOPASSWD`、`Defaults !authenticate`,或指向不存在的帳號、群組(含空白的群組名照 sudoers 的 `\ `、雙引號寫法解析;`admin` 群組不存在時，Ubuntu 預設的 `%admin` 也算)
  - sssd 不是 active;可登入群組和預期不同
  - 沒有掛載 NAS 資料夾，或 `/etc/fstab` 的 NAS 資料夾區塊有、但沒有掛載的資料夾(NAS 資料夾是 automount,先 `ls` 觸發再用 `findmnt -T` 檢查);rsyslog 不是 active 或沒有轉送;沒有校時來源;給了 `--nas`(或設定檔的 `NAS`)時，轉送目標要包含 NAS、校時來源只能是 NAS;`NAS` 是名稱時，在管理用電腦上解析成 IPv4 位址，名稱和位址都算。chrony 只算已選用或可合併的來源(`^*`、`^+`),連不上(`^?`)或判定錯誤(`^x`)的不算
  - node-exporter 的 9100 沒有在聽
  - 有 failed units(確認原因、處理後才算對齊)
  - subuid/subgid 裡不存在的帳號、`/home` 裡不存在帳號的家目錄
  - 沒有 drop-in 或 `authorized_keys`;sha256 和多數主機不同(兩邊一樣多時都列出)
- 結束碼:`0` = 沒有偏差,`2` = 有偏差,`3` = 有主機連不上或收集失敗(優先於 `2`)
- 目前的限制:
  - 不讀類別的 `CLASS_<類別>_SKIP`、`SHARED=none`、`GPU`:跳過 monitor 的類別也會列出 9100 沒有在聽;GPU exporter 的埠只列在總表，不判斷
  - systemd-timesyncd 用 `timedatectl show-timesync` 的 `ServerName`,還沒連上伺服器時是空的(列為沒有校時來源),也看不到備用來源;要細查用 `verify.sh` 或 `time-sync.sh check`

### 依 CSV 對齊登入與 sudo 權限

`access-sync.sh` 以一份主機權限表(Notion 資料庫匯出的 CSV)為準，比對每台「誰可以登入、誰可以 sudo」,有偏差時改成和表一樣。表裡寫的是角色，角色對應到哪些 LDAP 群組寫在另一個對照檔。實際的表和對照檔含主機名稱與群組名稱，放私有 repo,不放這裡。

```bash
bash onboard/access-sync.sh desired --csv hosts.csv --roles roles.conf
bash onboard/access-sync.sh check   --csv hosts.csv --roles roles.conf --sudo-pw-file ~/.sudo-pw
bash onboard/access-sync.sh apply   --csv hosts.csv --roles roles.conf --sudo-pw-file ~/.sudo-pw --hosts host-a --dry-run
bash onboard/access-sync.sh apply   --csv hosts.csv --roles roles.conf --sudo-pw-file ~/.sudo-pw --hosts host-a
bash onboard/access-sync.sh import  --csv ~/Downloads/匯出.csv --roles roles.conf --into hosts.csv
```

- `desired`:不連線，印出表換算後每台的登入群組、sudo 群組、保留的本機帳號
- `check`:逐台用 ssh 登入，以 sudo 執行唯讀的收集腳本，印出偏差。結束碼 `0` 沒有偏差、`2` 有偏差、`3` 有主機連不上或收集失敗
  - 腳本從 stdin 送過去，不在主機留檔;sudo 紀錄只有一行短命令
  - 有密碼檔時 stdin 第一行是密碼(`sudo -S -k`,不用快取的認證),接著一行分隔記號，再來才是腳本;sudo 沒有讀走密碼(例如 NOPASSWD)時分隔記號對不上，目標不執行任何東西
  - ssh 用 `StrictHostKeyChecking=yes`,不接受沒見過的主機金鑰
- `apply`:一定要用 `--hosts` 指定主機。只改兩個地方，作法和 onboard 的 ldap 步驟相同:
  - sssd.conf 的 `simple_allow_groups`(只改這一行;沒有這一行時補在 `access_provider` 後面;檔案原本的擁有者、群組、權限不變),之後重新啟動 sssd
  - `/etc/sudoers.d/90-ldap-groups`(`%群組 ALL=(ALL:ALL) ALL`,先過 `visudo -c`,同目錄暫存檔再 `mv` 換上);表裡沒有 sudo 角色時移除這個檔
- `apply` 的安全措施:
  - 每次修改都備份到 `/var/lib/onboard-access/<時間>-<pid>/`,同時產生 `restore.sh`;同一台主機同時只能有一個 apply(`flock`)
  - 修改前用 `systemd-run` 排定逾時自動還原(預設 300 秒,`--rollback-after` 調整,0 = 不排定);驗證通過才取消。管理用電腦斷線或 sudo 被改壞時，主機自己會還原
  - `sssctl config-check`:修改前後都跑，只擋修改後新增的問題(onboard 寫的 `config_file_version` 在新版 sssd 本來就有警告);沒有產生驗證結果時不修改
  - 修改途中任何一步失敗，目標上的腳本立刻執行 `restore.sh`,回報「已還原」「沒有被修改」「還原也失敗」或「狀態不明」
  - 重新啟動 sssd 後確認 sssd 在執行、表裡每個群組都查得到(`getent group`)
  - 用一條保留的連線修改，改完另開新連線確認登入帳號仍可登入與 sudo,再收集一次確認和表一致;失敗就用保留的連線還原，保留的連線也不能用時由逾時自動還原處理
  - 每次修改與還原用 `logger`(tag `onboard-access`)記錄，經 syslog 送到 NAS
  - 重跑時沒有偏差就不修改、不備份、不重新啟動
  - 結束碼 `0` 完成、`2` 還有要手動處理的偏差、`3` 有主機連不上、`1` 修改失敗(看訊息是已還原或狀態不明)
- 連線選項:`--login`、`--identity`、`--ssh-opt`(不能改 Control*、RequestTTY、BatchMode)、`--sudo-pw-file`(600 或 400 的檔案;沒給就用 `sudo -n`)
- 管理用電腦需要 Linux、bash 4 以上、GNU coreutils、python3

#### 只列出、不自動修正的偏差

以下由 onboard 其他步驟或人工決定，`apply` 不動，只列為「要手動處理」:

- 沒有 sssd 設定、sssd 有不只一個 `[domain/...]`、`/etc/sssd/conf.d/*.conf` 有登入相關設定或另外的 `[domain/...]`
- sssd 的 `access_provider` 不是 `simple`、有 `simple_allow_users` / `simple_deny_*`、同一個 domain 寫了不只一次 `access_provider` 或 `simple_*`(sssd 以最後一行為準，工具也照這個讀);有重複或 conf.d 覆寫時，登入群組和表不同也不自動修改
- `90-ldap-groups` 以外的 sudoers 規則(`/etc/sudoers` 內建的 `root`、`%sudo`、`%admin` 除外;檔名有 `.` 或結尾 `~` 的檔案 sudo 不會讀，不算;`#1001`、`%#1001` 這類數字 UID/GID 規則、跨行規則都算;註解行尾的 `\` 不會接到下一行)、`/etc/sudoers.d` 以外的 include、任何 `NOPASSWD` 或 `Defaults ... !authenticate`(在 `90-ldap-groups` 裡的由 `apply` 重寫清掉);`/etc/sudoers` 沒有 `@includedir /etc/sudoers.d`
- 本機 `sudo`/`admin`/`wheel`/`docker`/`lxd` 群組的成員(含主要群組是這些群組的帳號)不是管理帳號也沒標保留;LDAP 有和這些群組同名的群組
- 可登入的本機帳號(uid ≥ 1000,shell 不是 nologin/false)不是管理帳號也沒標保留;`apply` 不刪帳號
- 表裡標了保留，主機上卻沒有這個帳號或不能登入
- sshd 對一般帳號、從管理用電腦的位址實際生效(`sshd -T -C`,每個項目各一行也會合併)的 `AllowGroups`、`AllowUsers`、`DenyGroups`、`DenyUsers`(`root` 除外)擋掉或多放了表裡的群組;讀不到 sshd 有效設定也列出
- sshd 設定裡只套用在部分帳號或群組的 `Match` 區塊(關鍵字不分大小寫;只有 `Match User <管理帳號>` 本身除外，沒在角色對照檔宣告的都算):工具用一個不存在的探測帳號評估，看不到這些區塊的效果;`AllowGroups`/`DenyGroups` 有 `*`、`?` 萬用字元

#### 限制

- 不檢查 PAM:account 堆疊裡 `pam_sss` 前面的 `sufficient` / `pam_permit`、`pam_access` 都可能改變誰能登入，要另外確認
- sshd 的有效設定只代表「從管理用電腦的位址」連線時的結果，其他位址才會套用的 `Match Address` 看不到
- `apply` 的驗證用登入帳號(本機管理帳號)另開連線，只保證管理帳號沒被鎖在外面;它不經過 sssd 與 `90-ldap-groups`。「允許的角色能登入、其他角色被拒」要另外用實際帳號測
- 逾時自動還原只在修改真的開始前才排定;`restore.sh` 和 apply 共用同一把鎖，先比對檔案是不是這次 apply 寫的，之後又被改過、或這次刪掉的檔案又被建立，就不還原;還有沒結束的逾時自動還原時，不開始新的 apply;確認(commit)也拿同一把鎖並留下標記，確認後才觸發的逾時還原不會改回，逾時還原已經執行過就不會回報確認
- `sssd.conf` 是符號連結時不修改(`check` 就列為手動)
- 目標沒有 `sssctl` 時無法驗證 sssd 設定，要改登入群組的 `apply` 會失敗並還原
- 只掃 `sshd_config` 與 `sshd_config.d/*.conf` 的 `Match`,另外 `Include` 的路徑看不到
- `SSHD_MATCH` 宣告要和主機上的寫法一致：只有開頭的 `Match`、空白多寡與行尾空白不影響，條件關鍵字(`User`、`Group`、`Address`)大小寫不同會被列為未宣告
- sudoers 行尾註解(規則後面的 `#`)裡的 `\` 仍會被當成接續下一行
- apply 寫入後、還沒確認前，若有別的程式重建被刪除或改過的檔案，逾時自動還原可能覆蓋它

#### CSV 欄位(Notion 資料庫屬性)

| 欄位 | Notion 屬性類型 | 必要 | 說明 |
|---|---|---|---|
| `主機` | 標題(Title) | 是 | 主機名稱(可以是 FQDN),也是 ssh 連線名稱。沒有 `主機` 欄時用 `名稱`(Notion 資料庫的標題欄);兩個都有時用 `主機` |
| `允許登入` | 多選(Multi-select) | 是 | 可登入的角色，不能空白 |
| `sudo` | 多選(Multi-select) | 是(可空白) | 可 sudo 的角色，必須也在 `允許登入` 裡 |
| `保留本機帳號` | 文字或多選 | 否 | 要保留的本機帳號(例如廠商帳號),逗號分隔 |
| `納管` | 核取方塊(Checkbox) | 否 | `No` 的主機略過(例如還沒上線);有這欄時每列都要是 Yes 或 No |
| `備註` 等其他欄位 | 任意 | 否 | 不讀;但欄位名稱像密碼(`Password`、`密碼`、`passwd`、`secret`、`token` 等)時整份拒絕 |

解析方式(以 Python `csv` 讀，不依賴欄位順序):

- 檔頭可以有 UTF-8 BOM,換行可以是 CRLF;儲存格前後的空白(含不換行空白、全形空白)會去掉，中間連續空白當成一個
- 多選的值是同一格內以逗號分隔(`管理者, 一般使用者`),所以角色名稱不能含逗號
- 核取方塊接受 `Yes`/`No`(也接受 `true`/`false`、`1`/`0`)
- 欄位名稱比對不分大小寫;引號內的逗號與換行(例如備註)照 CSV 規則處理
- 整列空白的列略過;Notion 匯出的格式細節沒有對照官方文件確認，以上是寬鬆處理

以下情況直接報錯，不連任何主機:有密碼類欄位(整個資料庫匯出會帶到帳密，只能匯出權限用的檢視)、缺少必要欄位、檔頭欄位重複、資料列欄位數和檔頭不同、引號沒有成對、主機重複、`允許登入` 空白(sssd simple 規則清單空白等於所有人都能登入)、不認得的角色、sudo 角色不在 `允許登入`、角色對應到 Wi-Fi 群組或所有帳號都有的群組。

#### 從 Notion 匯出後更新表(import)

`import` 先檢查匯出檔，通過才覆蓋 `--into` 的表(不連任何主機):

- 和 `desired` 相同的檢查都要通過，包含拒絕密碼類欄位
- `--into` 原本納管的主機，新檔裡要有而且仍是納管;少了就報錯、不覆蓋。確定要拿掉(例如退役)就用 `--allow-removed 主機[,主機]`。Notion 檢視若只列納管的主機，取消勾選 `納管` 的主機也會從匯出檔消失，同樣要用 `--allow-removed`
- 覆蓋是整份換掉(內容和匯出檔相同),之後用 `git diff` 看過再 commit

#### 角色對照檔

格式見 [`access-roles.conf.example`](access-roles.conf.example):每行 `角色=LDAP 群組[,LDAP 群組]`,一個角色可以對應多個群組(例如群組改名的過渡期新舊並列)。角色名稱不能有逗號，同一個角色或設定不能寫兩次。`ADMIN_USER`(必要)、`WIFI_GROUP`、`EVERYONE_GROUP`(可以逗號分隔多個)是保留名稱，分別是每台共用的本機管理帳號(不算偏差)、Wi-Fi 專用群組與所有帳號都有的群組(不能放進登入或 sudo)。

刻意的 sshd `Match` 區塊(例如跳板主機讓某些群組只能轉送、不能開 shell)用 `SSHD_MATCH:<主機>=<Match 那一行>` 宣告，一台可以寫多行。`check` 把宣告過的區塊列為「已知」,不算偏差;宣告了但主機上找不到，算偏差。比對的是 `Match` 那一行本身(連續空白當成一個),區塊內容不比對。主機要在 CSV 裡。

### 分組製作 SSH 連線說明

用 [`ssh-guide.sh`](ssh-guide.sh) 依各台主機的 `simple_allow_groups` 製作指南。

- `hosts` 每行填主機名稱和 SSH 目的地，例如 `host-a admin-host-a`。空行和以 `#` 開頭的行會略過。
- `map` 每行填一組對照，例如 `team-1=grp-a`。代號只能用小寫英文字母、數字和連字號，不能重複。
- `template.md` 只放一個 Markdown 表格，第一欄填主機名稱，「完整名稱」欄用反引號包住完整網域名稱，例如 `host-a.example.org`。資料行須以 `|` 開頭，表格與後續文字之間須留空行。指南沿用範本順序，表格外的文字會保留給所有群組。

先核對每個 SSH 目的地的主機金鑰並存入管理端的 `known_hosts`。`hostkeys` 只透過已驗證的連線讀取主機公鑰，請將 `example.org` 換成實際網域。`collect` 以標準輸入傳送 sudo 密碼。能直接讀取設定時省略 `--password-file`。主機必須能讀取 `sssd.conf` 和 `conf.d` 下所有 `*.conf`，後者可以沒有檔案。結束碼為 `3` 時，先檢查略過的主機，輸出只包含成功的資料。

```bash
bash onboard/ssh-guide.sh collect --hosts hosts --password-file password > access.tsv
bash onboard/ssh-guide.sh hostkeys --hosts hosts --domain example.org > known_hosts
```

`build` 必須指定 `--known-hosts`，不接受雜湊、標記或逗號分隔的主機清單。每組的 `known_hosts` 只保留該組「完整名稱」欄列出的主機，缺少公鑰時會警告。每個代號會重建 `out/<代號>/README.md`，並將 `ssh-guide.sh` 旁的 `user-ssh-key.sh` 複製到同一個輸出資料夾。將 `convert-guide` 換成自己的轉檔指令。標準輸入的 tar 只包含對照檔中各代號的 `<代號>/README.md`，標準輸出須回傳含對應 `<代號>/README.pdf` 的 tar。省略 `--pdf-cmd` 時只產生 Markdown、腳本和 `known_hosts`，並移除該代號舊的 `README.pdf`。其他檔案會保留。

```bash
bash onboard/ssh-guide.sh build --template template.md --map map --access access.tsv --known-hosts known_hosts --out out --pdf-cmd convert-guide
```

發布需要 PDF，請先用 `--pdf-cmd` 產生。NAS 目的地須已存在。發布只傳送對照檔中各代號的 `README.md`、`README.pdf`、`known_hosts` 和 `user-ssh-key.sh`。更新時先關閉該代號子資料夾的群組存取權，四份檔案的 ACL 都設定成功後才重新開放。

發布和預覽都須用 `--gid-host` 指定與 NAS 使用相同 GID 的 SSSD 主機。工作站會透過 SSH 一次查詢所有群組，缺少群組或 GID 非純數字時會在連線 NAS 前停止。先用 `--dry-run` 預覽查詢指令與使用 `<gid:代號>` 佔位的 NAS 指令，確認後移除 `--dry-run` 才會連線。

```bash
bash onboard/ssh-guide.sh publish --out out --map map --nas host-nas --gid-host host-gid --dest /guides --admin-group grp-admin --dry-run
```

### 一次更新兩份使用說明

將 [publish-guides.conf.example](publish-guides.conf.example) 複製到 repo 外，每行填一個 `KEY=值`。空行和以 `#` 開頭的行會略過。相對路徑從設定檔所在資料夾算起，`~/` 代表家目錄。

- `WIFI_CONFIG` 指向 Wi-Fi 的 [kit.conf](../radius/client/kit.conf.example)，須設定 `GUIDE`、`OUT` 和至少一個發佈目的地。
- `SSH_HOSTS`、`SSH_TEMPLATE`、`SSH_MAP` 分別指向上一節的主機清單、範本和群組對照檔。
- `SSH_KNOWN_HOSTS` 必填，指向管理端保管、已核對過的主機公鑰檔，由 `ssh-guide.sh hostkeys` 產生。主機重灌後，請先核對指紋再更新這個檔案。`publish-guides.sh` 不會自動更新它。
- `SSH_NAS` 填 NAS 的 SSH 目的地，`SSH_DEST` 填 NAS 上既有資料夾的絕對路徑，`SSH_GID_HOST` 填查詢群組 GID 的主機。
- 需要 sudo 時才填 `SSH_PASSWORD_FILE`。管理群組 `SSH_ADMIN_GROUP` 預設為 `administrators`。不用的選填欄位請整行刪除。

先預演，再正式執行。兩次都會連線收集資料並用 Docker 建置 PDF。預演只在暫存資料夾建置，唯讀比對各目的地，列出差異，不改正式 `OUT`。預演不列出 Wi-Fi 發佈時會清掉的舊版檔案。

```bash
bash onboard/publish-guides.sh --config ~/publish-guides.conf --dry-run
bash onboard/publish-guides.sh --config ~/publish-guides.conf
```

範本與主機清單不一致時，會列出只出現在其中一方的主機名稱並停止。有主機略過（結束碼 `3`）、任一份建置失敗或 SSH 發佈前檢查失敗，兩邊都不發佈。檢查通過後依序發佈 Wi-Fi、SSH 並核對內容。SSH 另核對各代號資料夾與四份檔案的擁有者、權限及資料夾的預設 ACL，全部相符就略過。發佈或核對失敗會立即停止，已更新的檔案不會回復。

#### 已簽章的 Windows 腳本

目的地的 Windows 腳本內容沒變時會保留簽章。若已簽章的腳本有更新，正式執行會列出需重新簽章的檔案並停止，所有 Wi-Fi 目的地和 SSH 都不會變動。若只跑過預演，請先正式執行一次產生成品。將 Wi-Fi 設定檔 `OUT` 裡對應的腳本簽章後，複製到各目的地的相同位置，再正式執行一次。比對時會確認內容相同，保留簽章，其他檔案照常更新。

### 測試

```bash
onboard/test/run.sh
onboard/test/run.sh onboard/test/time-sync.bats
UBUNTU=22.04 onboard/test/run.sh
onboard/test/fleet-run.sh
```

測試使用隔離的 Docker 容器。`fleet-run.sh` 另建多台測試主機比對偏差。

## 主機降噪

在目標機器用 `bash onboard/host-noise.sh check` 查看各單元的啟用與執行狀態及兩項判斷結果。用 root 執行 `bash onboard/host-noise.sh here --dry-run` 預演，拿掉 `--dry-run` 套用。不符合條件的項目會列出原因並跳過。

- **networkd** 需要 NetworkManager 正在執行。`/etc/systemd/network` 與 `/run/systemd/network` 都不能有 `*.network` 或 `*.netdev`。若 networkd 在執行，必須能用 `networkctl` 確認每個介面的 SETUP 都是 unmanaged。
- 腳本用 Python 3 和 PyYAML 讀取 `/lib/netplan`、`/usr/lib/netplan`、`/etc/netplan`、`/run/netplan` 下所有 `*.yaml`。至少一處要指定 NetworkManager，任何一處指定 networkd 都會跳過。`ethernets`、`wifis`、`bridges`、`bonds`、`vlans` 每個介面都要在本檔的 `network.renderer` 或介面本身指定 NetworkManager。缺少工具或解析失敗會跳過。
- 腳本查詢 `systemd-networkd.service` 和 `systemd-networkd.socket` 的 `RequiredBy`、`BoundBy`，排除本次要遮罩的單元。其餘單元都必須有 `ConditionPathExists=!X` 且 X 已存在，否則整項跳過。全部通過後，先停用已完成的相依單元，再對 networkd 相關單元執行 `systemctl disable --now` 和 `systemctl mask systemd-networkd.service` 等指令，避免再次被啟動。
- **cloudinit-logrotate** 只有在 dpkg 將 `/etc/logrotate.d/cloud-init` 標為 obsolete，而且它和同目錄的 `cloud-init-base` 內容相同時，才會把舊檔移到 `/var/backups/nas-setup/logrotate.d-cloud-init.bak-<日期>`。若 `logrotate --debug /etc/logrotate.conf` 失敗，腳本會還原並報錯。

還原 networkd 時先解除遮罩，再依執行前的 check 結果，只啟用原本有啟用的單元。若下列三個原本都已啟用且要立即啟動，可用 root 執行下列指令。另依腳本輸出對原先啟用的一次性服務執行 `systemctl enable`。

```bash
systemctl unmask systemd-networkd.socket systemd-networkd.service systemd-networkd-wait-online.service
systemctl enable --now systemd-networkd.socket systemd-networkd.service systemd-networkd-wait-online.service
```

若 `check` 列出 `systemd-networkd-varlink.socket` 或 `systemd-networkd-resolve-hook.socket`，`noise` 也會停止、停用並遮罩它們。還原時將本次新增遮罩的 socket 名稱加到 `systemctl unmask`，只將原本已啟用的加到 `systemctl enable`。原本未執行的單元請分開啟用並省略 `--now`。

要還原輪替設定，將腳本列出的備份檔用 `mv` 放回 `/etc/logrotate.d/cloud-init`。若新版設定仍在，可能再次出現重複規則，請重跑上述 logrotate 檢查。

## 記錄被拒絕的 SSH 公鑰

`sshdlog` 在 `/etc/ssh/sshd_config.d/10-sshd-log.conf` 設定 `LogLevel VERBOSE`，讓管理者能從 `Failed publickey` 的指紋查出哪把公鑰被拒絕。sshd 先讀到的設定優先，若有其他檔案先設定記錄等級，腳本會指出位置並還原本次修改。設定通過檢查後只重新載入 sshd，現有 SSH 連線不會中斷。已啟用 `host-audit` 時，`sshd_config.d` 的異動會觸發一封重要設定變更信。

在目標主機上用 `here` 套用、`check` 唯讀檢查、`remove` 移除兩個設定檔。若 `sshd -T` 需要 root 權限，請在檢查指令前加上 `sudo`。

```bash
sudo bash onboard/sshd-log.sh here
bash onboard/sshd-log.sh check
sudo bash onboard/sshd-log.sh remove
```

每次 SSH 連線會在 journal 多出數行連線、驗證與工作階段紀錄，增加量取決於連線次數、嘗試的金鑰數和開啟的工作階段數。若有 rsyslog，腳本會先安裝過濾規則並在規則變更時重啟 rsyslog。例行的 info 和 debug 訊息經過濾後不寫入本機日誌檔，也不送往 NAS。登入成功、失敗與斷線紀錄仍保留，每次被拒絕的公鑰嘗試也會增加紀錄。沒有 rsyslog 時只調整 sshd。

## Docker 空間清理

`docker-gc.sh` 每 6 小時清理一次系統 Docker。使用者的 rootless Docker 不清，由使用者自己管理。

- **會刪**
  - 超過上限的建置快取，先刪最久沒用的。
  - 沒有名稱、沒有容器使用、建立超過 7 天的映像。
- **不刪**：有名稱的映像、volume、容器（含停止的）。
- **上限依磁碟大小計算**

| 項目 | 算法 |
| --- | --- |
| 建置快取上限 | 磁碟的 10%，最少 5 GB、最多 50 GB |
| 磁碟最低可用空間 | 磁碟的 20%，最多 100 GB |
| 空間不足時仍保留的快取 | 約 2 GB |

```bash
sudo bash onboard/docker-gc.sh here
sudo bash onboard/docker-gc.sh check
sudo bash onboard/docker-gc.sh run
sudo bash onboard/docker-gc.sh remove
```

多台一起執行，用管理用電腦上的多台執行模組。`here` 不重啟 Docker，不用加 `--disruptive`。

```bash
bash multi-host/multi-host.sh run --hosts <主機1>,<主機2> --sudo onboard/docker-gc.sh here
bash multi-host/multi-host.sh run --hosts <主機1>,<主機2> --sudo onboard/docker-gc.sh check
```

`here` 也把上限寫進系統 Docker 的 `/etc/docker/daemon.json`，只改 `builder.gc`，保留其他內容。寫入前先驗證，最後再檢查一次，不通過就還原這個檔，修好後重跑 `here`，或執行 `remove` 清掉已裝的計時器；成功後不留備份檔。`remove` 只移除和本腳本寫入值相同的上限，別人寫的、改過的或無法確認時保留。腳本不重啟 Docker，因為重啟會停掉執行中的容器，所以這份設定要等下次 Docker 啟動才生效。定期清理不用等重啟。

**限制**

- 「建立超過 7 天」看映像裡記錄的建立時間。重建時全部用到快取，或建置時固定了時間，今天做出來的也可能算舊的。要留的映像請加名稱。
- 刪除前會再確認一次沒有名稱。若剛好在刪除的同一瞬間才加上名稱，仍可能被刪。
- 用 `docker-container` 這類 builder 建置時，快取放在 volume 裡，不會清。

清理紀錄用 `journalctl -u lab-docker-gc` 看。
