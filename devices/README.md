# 外接 USB 設備

管理員在對應表指定設備和 LDAP 群組。主機把群組成員的 UID 寫入設備節點的存取控制清單（ACL）。使用者可在主機或 rootless Docker 容器中透過固定名稱使用設備。

## 目錄

- [第一次使用](#第一次使用)
- [使用設備](#使用設備)
- [日常管理](#日常管理)
- [對應表](#對應表)
- [同步與故障處理](#同步與故障處理)
- [檔案與測試](#檔案與測試)

## 第一次使用

1. 確認主機已透過 SSSD 連到 LDAP，並有 Python 3、systemd、udev、`setfacl`、`sssctl`、`sss_cache`、`getent` 和 `logger`。管理電腦需有 Bash、Python 3、GNU coreutils 和 SSH，登入後要能使用 sudo。
2. 在管理電腦從專案根目錄進入本目錄。以下假設私有資料放在專案內的 `private/`，請換成自己的私有儲存庫路徑，勿提交到公開專案。第一次建立空表時只複製標題列。

```bash
cd devices
mkdir -p ../private
head -n 1 devices.csv.example > ../private/devices.csv
printf '%s\n' 'host-a 192.0.2.10' > ../private/hosts
cp devices.conf.example ../private/devices.conf
```

3. 修改私有設定與主機清單。每行填主機名稱及 SSH 目標，以空白分開。相對路徑以執行指令的目錄為準。將使用者加入 LDAP 的 `example-group`，接上設備，在主機查廠商代碼、產品代碼和序號。

```bash
lsusb
lsusb -v -d abcd:0123
```

4. 回到管理電腦，按實際資料新增設備並檢查結果。沒有序號時，把 `--serial S-1` 換成實際孔位，例如 `--port 1-2.3`。

```bash
./deploy.sh add --conf ../private/devices.conf --host host-a --name cam --vendor abcd --product 0123 --serial S-1 --group example-group
./deploy.sh check --conf ../private/devices.conf --host host-a
```

- 各操作可用 `--login` 指定 SSH 登入者。預設從終端機隱藏輸入 sudo 密碼，也能用 `--password-file` 指定權限為 `0600` 或 `0400` 的私有檔案。
- 省略 `--conf` 時讀取腳本旁的 `devices.conf`。設定檔每行寫一組 `KEY=VALUE`，不展開變數。

## 使用設備

在主機上查看固定名稱、實際節點和自己的讀寫權限。沒有權限請找管理員。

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

拔插後固定名稱不變，實際節點可能改變。設備重新出現在清單後，要在 Compose 專案目錄重啟容器。

```bash
docker compose restart
```

## 日常管理

- 檢查表內所有主機時省略 `--host`。檢查會列出接線、節點、上次同步、應有 UID、權限差異和無權卻仍在使用的程序，也會核對規則並警告重複設備。

```bash
./deploy.sh check --conf ../private/devices.conf
```

- 移出 LDAP 群組後，主機每五分鐘同步一次。要立即生效可手動同步。預設只擋新開，已開啟的程式可繼續使用。

```bash
./deploy.sh sync --conf ../private/devices.conf --host host-a
```

- 需要中斷仍在使用的無權程序時加上 `--kill`。程式可能立刻結束並遺失資料。主機先撤權再送出 SIGTERM，五秒後仍開著才送出 SIGKILL。

```bash
./deploy.sh sync --conf ../private/devices.conf --host host-a --kill
```

- 手動修改對應表或設定後，重新派送受影響的主機。新增和移除會先驗證完整暫存表，只傳送指定主機的列，成功才取代原表。失敗時請核對原表及主機狀態，再重新派送。

```bash
./deploy.sh deploy --conf ../private/devices.conf --host host-a
```

- 移除設備可加上 `--kill`。移除最後一列時會執行 `remove-all`，撤回 ACL、停用計時器、移除規則、設定和狀態，重新觸發 udev。設備回到系統預設權限，可能仍可由其他帳號使用。主機端程式保留。

```bash
./deploy.sh remove --conf ../private/devices.conf --host host-a --name cam
```

## 對應表

| 欄位 | 填法 |
|---|---|
| `host` | 必須出現在 `HOSTS_LIST`。 |
| `name` | 同主機唯一，最多三十一字元。使用小寫英文字母、數字和連字號，不能以連字號開頭。 |
| `vendor`、`product` | 各四位小寫十六進位數。 |
| `serial` | 最多六十四字元，可用英文字母、數字及 `._:-`。 |
| `port` | USB 孔位，例如 `1-2.3`。與序號至少填一項，兩項都填就要同時符合。 |
| `group` | 單一 LDAP 群組，最多六十四字元。可用英文字母、數字和 `_.-`，不能以句點或連字號開頭。 |

- 完整範例見 [devices.csv.example](devices.csv.example) 和 [devices.conf.example](devices.conf.example)。同主機不能有可能指向同一設備的兩列。任何一列有誤都會拒絕整份表。
- 有些便宜設備共用相同序號，單靠序號無法分辨。可留空序號，改用不同孔位，之後必須插回指定孔位。
- 只採用 LDAP 群組清單中明列的成員。只把該群組設為主要群組的人可能不在清單內。UID 或 GID 小於一千不授權。
- 支援 USB、TTY、Video4Linux、hidraw 和 media。固定名稱以 `/dev/lab-設備名-` 開頭，後接 `usb` 或類型與介面號，影像節點另加索引。區塊設備、輸入設備和音效設備（`block`、`input`、`sound`）維持系統預設。

## 同步與故障處理

- 開機三十秒後開始同步，之後每五分鐘同步。登入時不觸發，因為修改 PAM 會動到受監控的登入設定，且 rootless Docker 的使用者服務常駐，無法保證每次登入都觸發。
- LDAP 離線或查不到群組時保留上次成功結果，從未成功就不授權。群組存在但成員為空時立即撤權。
- `MAX_STALE_HOURS=72` 涵蓋週末與假日前後的短暫故障，也避免無限期保留權限。距上次成功超過上限時，預設 `ON_STALE=revoke` 收回權限。`keep` 會一直保留舊權限，已被移出群組的人也可能繼續開啟設備。
- `ON_REVOKE=block` 只擋新開並記錄仍在使用的程序。`kill` 會自動中斷無權程序。因 LDAP 逾期撤權時一律只擋新開，只有管理員明確指定 `--kill` 才會中斷。
- 檢查與中斷只看程序目前開著的檔案。程序若已用 `mmap` 對應設備並關閉檔案，不會被列出。
- 授權、撤權、查詢失敗、逾期和恢復會透過 `authpriv.notice` 記錄。安裝後段失敗時可能暫停所有設備的授權，請修正後重新派送。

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
