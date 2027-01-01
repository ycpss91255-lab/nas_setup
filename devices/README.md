# 外接 USB 設備

管理員只要執行一行 `./deploy.sh add` 就能登錄設備。腳本會自動產生並派送 udev 規則，不用自己寫規則。

使用已登錄的設備必須同時符合兩個條件，缺一不可。

1. 有權登入設備所在的主機。
2. 是設備群組的成員。

設備群組本身不授予登入任何主機、使用 sudo 或使用系統 Docker 的權限。

所有已登錄的設備共用一個設備群組，由管理員在 NAS 的 LDAP 管理。移出群組後約五分鐘就無法再開啟設備，已開啟的程式預設可繼續使用。

未登錄的設備維持系統預設權限。

## 目錄

- [第一次使用](#第一次使用)
- [使用設備](#使用設備)
- [日常管理](#日常管理)
  - [一次多台](#一次多台)
- [對應表](#對應表)
- [同步與故障處理](#同步與故障處理)
- [檔案與測試](#檔案與測試)

## 第一次使用

1. 確認主機已透過 SSSD 連到 LDAP，並有 Python 3、支援 `statx` 的 libc、systemd、udev、`setfacl`、`sssctl`、`sss_cache`、`getent` 和 `logger`。`sssctl` 透過 InfoPipe 查詢，缺少 `sssd-dbus` 時一律視為查詢失敗，不會開放新權限。管理電腦需有 Bash、Python 3、`flock`、GNU coreutils 和 SSH，登入後要能使用 sudo。
2. 在管理電腦從專案根目錄進入本目錄。以下假設私有資料放在專案內的 `private/`，請換成自己的私有儲存庫路徑，勿提交到公開專案。第一次建立空表時只複製標題列。

```bash
cd devices
mkdir -p ../private
head -n 1 devices.csv.example > ../private/devices.csv
printf '%s\n' 'host-a ssh-alias-a' > ../private/hosts
cp devices.conf.example ../private/devices.conf
```

3. 修改私有設定與主機清單。每行填主機名稱及 SSH 目標，以空白分開。相對路徑以執行指令的目錄為準。在 `devices.conf` 設定 `GROUP`，並在 NAS 的 LDAP 將使用者加入該群組，接上設備，在主機查廠商代碼、產品代碼和序號。

```bash
lsusb
lsusb -v -d abcd:0123
```

4. 回到管理電腦，按實際資料新增設備並檢查結果。沒有序號時，把 `--serial S-1` 換成實際孔位，例如 `--port 1-2.3`。

```bash
./deploy.sh add --conf ../private/devices.conf --host host-a --name cam --vendor abcd --product 0123 --serial S-1
./deploy.sh check --conf ../private/devices.conf --host host-a
```

- 各操作可用 `--login` 指定 SSH 登入者。預設從終端機隱藏輸入 sudo 密碼，也能用 `--password-file` 指定權限為 `0600` 或 `0400` 的私有檔案。
- 省略 `--conf` 時讀取腳本旁的 `devices.conf`。設定檔每行寫一組 `KEY=VALUE`，不展開變數。
- `GROUP=example-group` 必填，沒有預設值。群組名稱最多 64 個字元，首字元限英文字母、數字或底線，後續也可用句點和連字號。修改 `GROUP` 後，請對所有主機執行 `deploy`，只執行 `sync` 仍會使用主機上的舊設定。

## 使用設備

主機會把群組成員的 UID 寫入設備節點的存取控制清單（ACL）。在主機上查看固定名稱、實際節點和自己的讀寫權限。沒有權限請找管理員。

```bash
lab-device list
```

在現有 Compose 服務加入以下設定，使用清單中可讀寫的路徑。容器內要用 root，rootless Docker 才會對應到啟動容器的主機帳號。使用 `--device` 或 Compose 的 `devices` 時，冒號左右路徑要相同，不能改名。

```yaml
services:
  app:
    user: "0"
    devices:
      - /dev/lab-cam-usb:/dev/lab-cam-usb
```

使用 libusb 的程式需要掛載整個 `/dev/bus/usb`，能開啟哪些設備仍由節點權限決定。可在服務中加入以下設定。

```yaml
    volumes:
      - /dev/bus/usb:/dev/bus/usb
```

拔插後實際節點可能改變，IIO 固定名稱末尾的節點編號也可能改變。設備重新出現在清單後，請確認掛載路徑並在 Compose 專案目錄重建容器。只用 `restart` 不會套用修改過的路徑。

```bash
docker compose up -d --force-recreate <服務名稱>
```

## 日常管理

- `check` 省略 `--host` 時會檢查 `HOSTS_LIST` 內的所有主機，包括未登錄設備的主機。即使有主機檢查失敗或無法連線，也會查完其餘主機，最後列出檢查總數與失敗主機。只要有一台失敗就回傳非零。
- 檢查會列出接線、節點、上次同步、應有 UID、權限差異和無權卻仍在使用的程序，也會核對規則，警告重複設備、實體不符或缺少 `LAB_DEVICE` 標記。
- `check` 核對主機上的對應表、群組設定與實際狀態。設備群組從未同步成功時也會失敗，常見原因是群組名稱打錯。對應表沒有設備的主機不查群組。它不會比對管理電腦上的程式版本、表或設定。手動改表後要對受影響的主機執行 `deploy`。

```bash
./deploy.sh check --conf ../private/devices.conf
```

- 移出 LDAP 群組後，主機每五分鐘同步一次。要立即生效可手動同步。預設只擋新開，已開啟的程式可繼續使用。

```bash
./deploy.sh sync --conf ../private/devices.conf --host host-a
```

- 需要中斷仍在使用的無權程序時加上 `--kill`。程式可能立刻結束並遺失資料。主機先撤權再送出 SIGTERM，五秒後仍開著才送出 SIGKILL。送出 SIGKILL 後，合計最多等五秒讓程序結束，再重新掃描，只對新出現的無權程序再中斷一次。最後仍有殘留時列出 PID 並回傳 1。

```bash
./deploy.sh sync --conf ../private/devices.conf --host host-a --kill
```

- 手動修改對應表或設定後，重新派送受影響的主機。新增、移除和派送從讀表到操作完成都持有 `<表>.lock` 排他鎖。腳本先驗證完整暫存表，只傳送指定主機的列，新增和移除成功後保留原檔模式並換表。若只有遠端暫存目錄清理失敗，仍會換表並提示路徑。失敗時請核對原表及主機狀態，再重新派送。

```bash
./deploy.sh deploy --conf ../private/devices.conf --host host-a
```

- 移除設備可加上 `--kill`。派送時只對符合新表的設備觸發 udev `change`，最後對移除的設備觸發 `add`。若新表已生效但最後的 `add` 失敗，`install` 會印出警告並回傳 0，保留新表。移除最後一列時，`--kill` 仍會傳給 `install`。

```bash
./deploy.sh remove --conf ../private/devices.conf --host host-a --name cam
```

- `add`、`remove` 和 `deploy` 都會派送程式、對應表和相同的設定，再執行 `install`。主機未登錄設備或剛移除最後一台設備時，對應表只有標題列，模組和同步計時器仍保持啟用。
- 要移除整個模組，請在該主機以 root 執行 `lab-device remove-all`。此指令會撤回 ACL、停用計時器、移除規則和狀態，等 udev 處理完成才刪除設定和對應表，並清理已空的設定和狀態目錄。失敗時可重跑。設備回到系統預設權限，可能仍可由其他帳號使用。主機端程式保留。

### 一次多台

`--host` 可重複或用逗號分隔，也可用 `--hosts-file` 給清單，每行第一欄是 `HOSTS_LIST` 內的主機名稱，其他欄不使用。要處理全部主機時，直接給 `HOSTS_LIST` 那個檔案。單台的用法與輸出不變。

```bash
./deploy.sh deploy --conf ../private/devices.conf --hosts-file ../private/hosts --jobs 10
./deploy.sh remove --conf ../private/devices.conf --host host-a,host-b --name cam
```

- 每台都要能用 SSH 金鑰登入。sudo 密碼只問一次，所有主機共用。先拿一台試，錯了就停，不試其他主機，也不修改。送出密碼後斷線或逾時，也當成密碼錯誤。
- 清單裡有不同名稱寫同一個連線位址時，除了 `check` 都會在連線前停下，避免後一份設定蓋掉前一份。用 SSH 別名指向同一台時查不出來，請自行避免。
- `--jobs` 是同時處理的台數，1 到 50，預設 5。一台失敗或連不上，其他主機照做。
- `add` 和 `remove` 對每台各加、各刪一列。全部派送完才換表一次，只寫入成功的主機，失敗的主機保留原來的列。中斷時也會寫入已完成的主機。
- 加上 `--kill` 時要在終端機逐台確認，沒有答應的主機不執行。先做一台，成功後其他台才同時做，同時最多總數的一半。有一台失敗就不再開始下一台。`sync` 一律這樣做，因為主機上的設定可能會自動結束程式。設定是 `ON_REVOKE=kill` 時，`add`、`remove` 和 `deploy` 也這樣做。
- 每台的紀錄存在 `~/.local/state/nas_setup/` 底下。最後列出結果、總數，以及只重跑失敗主機的指令，有失敗就回傳非零。
- 中斷後，遠端正在做的那一步可能會做完，請先用 `check` 確認。

## 對應表

標題必須是 `host,name,vendor,product,serial,port`。舊版七欄表會被拒絕。

| 欄位 | 填法 |
|---|---|
| `host` | 必須出現在 `HOSTS_LIST`。 |
| `name` | 同主機唯一，最多三十一字元。使用小寫英文字母、數字和連字號，不能以連字號開頭。 |
| `vendor`、`product` | 各四位小寫十六進位數。 |
| `serial` | 最多六十四字元，可用英文字母、數字及 `._:-`。 |
| `port` | USB 孔位，例如 `1-2.3`。與序號至少填一項，兩項都填就要同時符合。 |

- 完整範例見 [devices.csv.example](devices.csv.example) 和 [devices.conf.example](devices.conf.example)。同主機不能有可能指向同一設備的兩列。任何一列有誤都會拒絕整份表。
- 有些便宜設備共用相同序號，單靠序號無法分辨。可留空序號，改用不同孔位，之後必須插回指定孔位。
- 只採用 LDAP 群組清單中明列的成員。只把該群組設為主要群組的人可能不在清單內。UID 或 GID 小於一千不授權。
- 支援 USB、TTY、Video4Linux、hidraw、media 和 IIO。固定名稱以 `/dev/lab-設備名-` 開頭，後接 `usb` 或類型與介面號，影像節點另加索引。除 USB 本身外，缺少介面號就不建立固定名稱。同一介面有多個 tty 的轉接器會共用一個固定名稱，因此不支援。區塊設備、輸入設備和音效設備（`block`、`input`、`sound`）維持系統預設。
- 深度相機的 IMU 使用 `/dev/iio:device*` 節點。固定名稱為 `/dev/lab-<名稱>-iio<介面>-<編號>`，介面為 USB 介面號，編號取自 `device` 後的數字。同步時只授權已登記設備的群組成員讀寫，`check` 會檢查節點權限，`remove` 移除登記後會恢復系統預設權限。未登記的設備與 `/sys` 下的檔案維持原樣。

## 同步與故障處理

- 開機三十秒後開始同步，之後每五分鐘同步，單次服務逾時上限為四分鐘。登入時不觸發，因為修改 PAM 會動到受監控的登入設定，且 rootless Docker 的使用者服務常駐，無法保證每次登入都觸發。
- 每台主機每輪只查一次群組。LDAP 離線或查不到群組時，只有群組和設備資料都沒變的設備能沿用上次成功的名單。從未成功就不授權。群組存在但成員為空時立即撤權。插入設備時會核對實體設備與上次成功同步時間，並確認主機對應表的同名列和設定檔的 `GROUP` 都與狀態紀錄完全一致。設定或對應表讀取失敗、缺少同名列或核對不符時，節點維持關閉。
- `MAX_STALE_HOURS=72` 涵蓋週末與假日前後的短暫故障，也避免無限期保留權限。距上次成功超過上限時，預設 `ON_STALE=revoke` 收回權限。`keep` 會一直保留舊權限，已被移出群組的人也可能繼續開啟設備。
- `ON_REVOKE=block` 只擋新開並記錄仍在使用的程序。`kill` 會在本輪群組查詢成功或設備從表中移除時自動中斷無權程序。群組查詢失敗時，本輪所有仍在表內的設備都會停用自動中斷，包括逾期撤權。手動 `--kill` 仍然有效。
- 檢查與中斷只辨識仍開著主機上同一節點的程序。使用獨立 `/dev` 自建節點的程式（例如一般 root Docker 容器），以及用 `mmap` 對應設備後已關閉檔案的程序，都不會出現在「仍在使用」清單中。只用 `O_PATH` 開啟的描述符及無法解析 subuid 擁有者的程序也會略過。
- 授權、撤權、查詢失敗、逾期和恢復會透過 `authpriv.notice` 記錄。若 `logger` 失敗或超過五秒，本次執行的這筆及後續訊息都改送標準錯誤。狀態損壞時，同步、安裝和移除會先記錄並關閉受管節點。新表生效前若安裝失敗或收到 SIGTERM、SIGHUP，會嘗試還原檔案並關閉受管節點，請修正後重新派送。

## 檔案與測試

| 路徑 | 用途 |
|---|---|
| `deploy.sh` | 管理電腦上的派送腳本。 |
| `lab-device` | 安裝到主機的 `/usr/local/bin/lab-device`。 |
| `/etc/lab-device/` | 主機自己的 `devices.csv` 和 `config`。 |
| `/var/lib/lab-device/state.json` | 上次同步狀態和 UID 清單。 |
| `/etc/udev/rules.d/71-lab-device.rules` | 設備比對、固定名稱和插入時套用權限的規則。 |
| `/etc/systemd/system/lab-device-sync.*` | 同步服務和計時器。 |
| `test/` | Bats 測試與模擬指令。 |

從專案根目錄執行測試。

```bash
bash test/run.sh devices/test/lab-device.bats devices/test/deploy.bats
```
