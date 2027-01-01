# 多台執行

需要 Bash 5.1 以上，適用於 Ubuntu 22.04、24.04、26.04。`run` 把 Bash 腳本和指定的檔案送到遠端執行，`each` 在本機為每台主機各跑一次指令。

## 目錄

- [用法](#用法)
- [選項](#選項)
- [結果與結束碼](#結果與結束碼)
- [中斷行為](#中斷行為)
- [從其他腳本呼叫](#從其他腳本呼叫)
- [送到目標機器執行的腳本](#送到目標機器執行的腳本)

## 用法

```text
bash multi-host/multi-host.sh run [選項] [--] 腳本 [參數...]
bash multi-host/multi-host.sh each [選項] -- 指令 [參數...]
```

先預演，再執行。路徑以目前工作目錄為準。腳本與附帶檔案都要在根目錄內，傳到遠端後保留相對於根目錄的路徑。

```bash
bash multi-host/multi-host.sh run --hosts host-a,host-b --dry-run --with config scripts/setup.sh '{host}'
bash multi-host/multi-host.sh run --hosts host-a,host-b --sudo --with config scripts/setup.sh '{host}'
bash multi-host/multi-host.sh each --hosts-file hosts -- bash scripts/check.sh --host '{target}'
```

主機清單每行寫一個名稱，可用空白隔開 SSH 目標。省略目標時使用名稱。空行和 `#` 後面的文字會略過。

```text
host-a user@host-a
host-b
```

名稱不可重複。名稱與目標只接受英文字母、數字和 `. _ - @ :`，開頭不可用 `-`。直接指定 `--hosts user@host-a` 時，整個項目同時是名稱和目標。SSH 連接埠可寫在本機 SSH 設定。

`run` 和 `each` 都會將參數中的 `{host}` 換成名稱。`each` 也會把 `{target}` 換成 SSH 目標。本模組的選項都要寫在腳本前面，腳本後面的都當成腳本的參數。

## 選項

| 選項 | 說明 |
|---|---|
| `--hosts 名稱,...` | 依序加入主機，可重複 |
| `--hosts-file 檔案` | 加入檔案中的主機，可重複 |
| `--only 名稱,...` | 只選清單內的名稱，保留原順序 |
| `--jobs N` | 同時執行的上限，預設 5，範圍 1 到 50 |
| `--first-alone` | 先跑一台，連不上就換下一台，成功才開始並行。首台有其他失敗就停派 |
| `--disruptive` | 包含 `--first-alone`，最多同時跑總數的一半，無條件捨去，至少一台。除了一開始就連不上，任何失敗都停派，執行到一半斷線也算失敗 |
| `--ok-codes 清單` | 以逗號分隔成功碼，預設 `0`，例如 `0,3` |
| `--progress 正規表示式` | 定期顯示最後一行符合的輸出，移除控制字元，最多 80 字，內容改變才印 |
| `--yes` | 略過確認。沒有終端機時必須指定 |
| `--dry-run` | 列出主機、執行內容和同時數量，不問密碼、不連線、不執行 |
| `-h` | 顯示用法 |
| `--root 目錄` | 僅限 `run`，指定根目錄，預設為儲存庫根目錄 |
| `--with 路徑` | 僅限 `run`，一起傳送檔案或目錄，可重複 |
| `--user 帳號` | 僅限 `run`，指定 SSH 登入帳號 |
| `--sudo` | 僅限 `run`，使用 sudo，所有主機共用一次輸入的密碼。省略時以登入身分執行 |
| `--password-file 檔案` | 搭配 `--sudo`，只讀權限 600 或 400 的一般檔案第一行。請放在傳送範圍外 |

開始前會列出執行計畫。需要密碼時先讀密碼，再確認一次，預設取消。`--yes` 只略過確認。請勿把密碼放在指令參數中，畫面和重跑指令會列出參數。

`run` 先逐台檢查 SSH 與所需的 sudo 權限。要用 sudo 時一台一台檢查，直到有一台確實用密碼通過，其餘才並行檢查。免密碼的主機無法證明密碼正確，所以會接著檢查下一台。連不上就跳過。SSH 只用金鑰，開啟批次模式，連線逾時 10 秒，不配置終端機。sudo 從標準輸入讀密碼。密碼錯誤時不重試，停止派工，整批取消第二輪。第二輪只在檢查通過的主機執行，這時才套用指定的首台限制與成功碼。

## 結果與結束碼

每台的標準輸出與錯誤寫入 `$MH_LOG_DIR/<名稱>.log`。目錄權限 0700，檔案權限 0600。未指定目錄時自動建立 `${XDG_STATE_HOME:-$HOME/.local/state}/nas_setup/${MH_NAME:-multi-host}-<時間>-<亂數>`。沿用同一目錄時，記錄會接在原檔後面。

標準錯誤顯示執行進度。結尾列出每台結果、秒數、失敗記錄檔和統計。若有失敗或未執行的主機，可複製「只重跑這些主機」下方的指令，在原工作目錄執行。保留 `--yes` 的重跑指令也會略過確認。

| 結束碼 | 意義 |
|---|---|
| 0 | 全部成功 |
| 1 | 有失敗、未執行或取消執行 |
| 2 | 參數錯誤 |
| 130、143、129 | 分別收到 INT、TERM、HUP |

| `MH_STATE` | 意義 |
|---|---|
| `ok` | 成功 |
| `fail` | 執行失敗 |
| `auth` | 密碼錯誤或沒有 sudo 權限，結束碼 77，停止派工，等已開始的工作完成 |
| `unreachable` | 連不上，結束碼 69 |
| `input` | 工作因存取終端機而暫停，已結束整個程序群組 |
| `stopped` | 中斷時正在執行 |
| `skipped` | 未執行 |

遠端包裝程式另行回報腳本結束碼。腳本回傳 69、77 或 255 時保留原碼，除非列在 `--ok-codes`，都記為 `fail`。若 SSH 回傳 255 且未收到腳本結束碼，會記為 `unreachable`，記錄檔會說明結果不明。請先確認遠端是否已完成操作，再決定是否重跑。

## 中斷行為

收到 INT、TERM 或 HUP 後，停止派工，只對本次仍在執行的程序群組送 TERM，預設等 30 秒才送 KILL。再次中斷仍會等清理完成，以首次訊號決定回傳值。

遠端建立只有自己能讀的暫存目錄，在目錄內執行腳本，腳本的標準輸入是 `/dev/null`。SSH 的標準輸入保持開啟。中斷或斷線時，遠端讀到 EOF 會對腳本的程序群組送 TERM，最多等 30 秒再送 KILL，最後刪除暫存目錄。腳本正常結束時也一樣，會停掉它留在背景的程序並清除目錄。要留下常駐程式時請用 systemd。腳本自己用 `setsid` 開的背景程序不在清理範圍，而且要把輸出重導到檔案，否則本機會一直等。

## 從其他腳本呼叫

只在遠端模式載入模組。會被複製到目標機單獨執行的腳本，請先處理本機模式並返回。目標機上沒有這個模組，不能在腳本開頭直接載入。

以下範例假設呼叫腳本位於儲存庫根目錄，並已定義 `update_shared` 和 `deploy_one`。後者可從子 shell 讀取 `password`，需要傳送密碼時用內建 `printf` 經標準輸入傳遞。不要匯出密碼變數，也不要開啟指令追蹤。

```bash
remote_mode() {
    local password rc=0
    source "$(dirname -- "${BASH_SOURCE[0]}")/multi-host/multi-host.sh"
    mh_hosts_file "$1" || return $?
    mh_ask_password password 'sudo 密碼：' || return $?
    mh_shared update_shared "${MH_HOSTS[@]}" || return $?
    mh_run --disruptive -- deploy_one "${MH_HOSTS[@]}" || rc=$?
    mh_summary
    return "$rc"
}
```

- `mh_hosts_file 檔案`、`mh_hosts_list host-a,host-b` 依序加入 `MH_HOSTS`。工作函式收到的第一個參數是名稱，可用 `${MH_TARGET[$1]}` 取目標。
- 在開頭用 `mh_ask_password 變數名 提示` 從終端機問一次。輸入不顯示，空行重問。也可用 `mh_read_password_file 變數名 檔案`。
- DHCP、DNS、NFS 名單、監控、LDAP 等共用設定，一律整批用 `mh_shared 指令...` 做一次，不要放進每台的工作裡。會重開機或中斷服務的工作使用 `--disruptive`。不要用 `run` 送一支直接重開自己那台的腳本，斷線會被當成失敗而停止派工。逐台重開機請在本機執行會等主機回來的腳本，用 `each` 或 `mh_run` 呼叫。
- `mh_shared` 在前景保留標準輸入與終端機，以 `/tmp/nas_setup-shared-<uid>.lock` 加鎖。只擋同一個人在同一台電腦上的工作。不同電腦或不同人操作時，要靠設備端自己的鎖。預設最多等 600 秒，可設 `MH_LOCK_WAIT`，逾時回傳 75。開始寫入時會說明寫完才會停，寫入期間收到中斷會等指令完成，再回傳訊號對應的結束碼。原指令的結束碼在 `MH_SHARED_RC`。交給它的如果是函式，函式裡的 `set -e` 不會生效，要自己用 `|| return` 處理失敗。
- `mh_run [選項] -- 函式 主機...` 接受 `--jobs`、`--first-alone`、`--disruptive`、`--ok-codes`、`--progress`，另可用 `--grace 秒` 調整本機中斷寬限時間。工作函式在背景子 shell 執行，沿用呼叫者的 `set -e` 行為，可自行設定 EXIT trap。標準輸入是 `/dev/null`。
- 子 shell 的變數不會帶回主行程。工作可寫入 `"$MH_OUT"`，主行程用 `mh_out host-a` 取得路徑。下次執行同一台會清空這個資料檔。
- 用 `${MH_RC[host-a]}`、`${MH_SEC[host-a]}`、`${MH_STATE[host-a]}` 讀取最近一輪的結束碼、秒數與狀態。先判斷狀態，未執行的主機沒有實際結束碼。`mh_summary` 印出摘要，`mh_failed` 按原順序每行印出一台非 `ok` 的主機。
- `mh_run` 返回時會恢復原本的工作控制設定和訊號處理。開啟 `set -e` 時，像範例一樣用 `|| rc=$?` 接住回傳值，由呼叫者決定是否退出。

## 送到目標機器執行的腳本

下表的腳本只能在目標機器上執行，用 `run` 送過去，不必先複製整個儲存庫。在儲存庫根目錄執行，每行前面加上 `bash multi-host/multi-host.sh`。`hosts` 是主機清單，其他名稱換成實際值。先加 `--dry-run` 預演。腳本有 `check` 時，把 `here` 或 `install` 換成 `check` 可檢查，此時拿掉 `--disruptive` 和 `check` 不接受的參數。

除了表中列出的 `--with`，不需要附帶其他檔案。

| 腳本 | 指令 | 注意 |
|---|---|---|
| `onboard/verify.sh` | `run --hosts-file hosts --sudo --with onboard/hostname.sh --with onboard/admin-account.sh --with onboard/remove-tailscale.sh --with onboard/time-sync.sh --with onboard/apt-hold.sh --with onboard/docker-gc.sh --with onboard/host-audit.sh --with onboard/language.sh --with onboard/server-mode.sh --with ldap/install-ldap-ca.sh --with ldap/install-rootless-docker.sh onboard/verify.sh here --name '{host}' --nas NAS --admin admin-user --subnet 192.0.2.0/24` | 唯讀，會送一筆 syslog 測試訊息。有問題的主機列為失敗，內容看紀錄檔。各類機器的選項不同時分批執行 |
| `onboard/host-audit.sh` | `run --hosts-file hosts --sudo --disruptive onboard/host-audit.sh here` | 會重啟 auditd 和 rsyslog |
| `onboard/docker-engine.sh` | `run --hosts-file hosts --sudo --disruptive onboard/docker-engine.sh here` | 換套件時會重啟 Docker，容器會中斷。升級時把 `here` 換成 `upgrade` |
| `onboard/hostname.sh` | `run --hosts-file hosts --sudo onboard/hostname.sh here --name '{host}'` | 清單第一欄寫新名稱，第二欄寫目前能連的 SSH 目標 |
| `onboard/admin-account.sh` | `run --hosts-file hosts --sudo --disruptive --with admin.pub onboard/admin-account.sh here --user admin-user --pubkey admin.pub --subnet 192.0.2.0/24` | 公鑰檔要先放在儲存庫根目錄，用完移走。會重新載入 sshd。沒有終端機，不會設定密碼，做完再用 `onboard/admin-password.sh` 或 `sudo passwd` 設定 |
| `onboard/admin-rename.sh` | `run --hosts-file hosts --sudo --disruptive --user other-admin onboard/admin-rename.sh here --from old-admin --to admin-user --subnet 192.0.2.0/24` | 要用另一個管理帳號登入。會停掉舊帳號的程序並重新載入 sshd |
| `onboard/apt-hold.sh` | `run --hosts-file hosts --sudo onboard/apt-hold.sh here` |  |
| `onboard/host-noise.sh` | `run --hosts-file hosts --sudo --disruptive onboard/host-noise.sh here` | 會停用沒在使用的 networkd |
| `onboard/mdns.sh` | `run --hosts-file hosts --sudo --disruptive onboard/mdns.sh here` | 會重啟 avahi-daemon |
| `onboard/remove-tailscale.sh` | `run --hosts-file hosts --sudo --disruptive onboard/remove-tailscale.sh here` | 不可還原。SSH 不能走 tailscale 連線，否則會斷線 |
| `onboard/time-sync.sh` | `run --hosts-file hosts --sudo --disruptive onboard/time-sync.sh here --server NAS` | 會重啟校時服務 |
| `onboard/docker-gc.sh` | `run --hosts-file hosts --sudo onboard/docker-gc.sh here` | 不重啟 Docker，會安裝定期清理並開始排程 |
| `onboard/sshd-log.sh` | `run --hosts-file hosts --sudo --disruptive onboard/sshd-log.sh here` | 會重新載入 sshd，重啟 rsyslog |
| `onboard/cleanup-orphans.sh` | `run --hosts-file hosts --sudo --first-alone onboard/cleanup-orphans.sh here` | 會改 sudoers，先用 `here --dry-run` 看每台的紀錄檔 |
| `ldap/install-ldap-ca.sh` | `run --hosts-file hosts --sudo --disruptive --with ca.pem ldap/install-ldap-ca.sh install --ca ca.pem` | CA 憑證要先放在儲存庫根目錄，用完移走。會重啟 sssd |
| `ldap/install-home-perms.sh` | `run --hosts-file hosts --sudo --disruptive ldap/install-home-perms.sh install --admin-group grp-admin` | 會改登入用的 PAM 設定 |
| `gpu/install-rootless-gpu.sh` | `run --hosts-file hosts --sudo gpu/install-rootless-gpu.sh here` | 不重啟 Docker |

不能這樣用的腳本

- `onboard/migrate-local-account.sh` 的帳號對應每台不同，`--delete` 還要在終端機輸入帳號名稱確認。請逐台登入執行。
- `onboard/release-upgrade.sh` 要依序備份、升級、自行重開機再收尾，`start` 也只是啟動背景升級，成功不代表升級完成。請逐台處理。只有唯讀的步驟可以一次多台，例如 `run --hosts-file hosts --sudo onboard/release-upgrade.sh check`。
