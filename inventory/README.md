# inventory:機器清單

每台機器的名稱、IP、MAC 只寫在一份清單，DNS、DHCP 保留、監控、SSH、NFS 的設定都由它產生。腳本只讀寫檔案，不連線到機器，也不改 NAS。

只需要 `python3`(3.10 以上)，不用裝套件。

## 目錄

- [開始使用](#開始使用)
- [清單格式](#清單格式)
- [指令](#指令)
- [產生的檔案](#產生的檔案)
- [限制](#限制)

## 開始使用

真實的清單和產生的檔案放私有 repo,不要放進這個公開 repo。這裡只有範例 [`machines.example`](machines.example)。

```sh
cp inventory/machines.example <私有 repo>/machines
export INVENTORY=<私有 repo>/machines
inventory/inventory.py check
inventory/inventory.py gen all --out <私有 repo>/generated
```

不想設環境變數，就在指令前面加 `-f <清單檔>`,例如 `inventory.py -f machines check`。

## 清單格式

一行一台，欄位用空白隔開，不用對齊。`#` 之後是說明。

```
domain  = lab.internal
subnet  = 192.0.2.0/24
pool    = 192.0.2.200-192.0.2.249
gateway = gw
dns     = nas
lease   = 1d

# 名稱      IP               MAC                類型     來源    選項
gw          192.0.2.1        02:00:00:00:00:01  gateway  static
nas         192.0.2.2        02:00:00:00:00:02  nas      static  alias=storage
node-01     192.0.2.21       02:00:00:00:00:21  node     dhcp
node-02     192.0.2.22       02:00:00:00:00:22  node     dhcp    gpu=nvidia
```

整體設定，除了 `lease` 都要有:

| 設定 | 內容 |
|---|---|
| `domain` | 網域，機器的完整名稱是 `<名稱>.<domain>` |
| `subnet` | 網段 |
| `pool` | DHCP 動態範圍，給沒有登記的裝置用。清單裡的 IP 都不能在這個範圍 |
| `gateway` | 預設閘道，寫清單裡的名稱(不是 IP),類型要是 `gateway` |
| `dns` | 用戶端的主要 DNS,寫清單裡的名稱。DNS 還沒移到 NAS 前寫閘道的名稱 |
| `lease` | DHCP 租期，天數 `30d` 或小時 `24h`。沒寫時，DHCP 表會提醒 |

每台機器:

| 欄位 | 內容 |
|---|---|
| 名稱 | 英文字母、數字、`-`,不含網域，不分大小寫，不能全是數字 |
| IP | 要在網段內 |
| MAC | 用 `:` 隔開，也接受 `-`,產生時一律轉成 `:`。固定 IP 的機器不知道 MAC 時可以寫 `-` |
| 類型 | `nas`、`gateway`(閘道)、`router`(其他路由器、AP)、`node`、`other` |
| 來源 | `static`:機器自己設固定 IP,例如 NAS、閘道。`dhcp`:由 DHCP 保留。NAS 自己發 IP,所以 `nas` 只能用 `static` |

選項寫在最後，格式 `選項=值`,可以不寫:

| 選項 | 內容 | 沒寫時 |
|---|---|---|
| `alias` | 別名，多個用逗號隔開 | 沒有別名 |
| `monitor` | `yes`、`no`,或 node-exporter 的埠號 | `node` 是 `yes`(9100),其他是 `no` |
| `gpu` | `nvidia` 或 `jetson` | 沒有 GPU |
| `gpu_port` | GPU exporter 的埠號，不是預設埠才寫 | 監控用預設埠 |
| `nfs` | `yes` 或 `no`,要不要掛載 NAS 資料夾。`nas`、`router` 不能用 `yes` | `node` 是 `yes`,其他是 `no` |

閘道同時是節點(例如自己的 Linux 主機，要掛 NFS、要監控)時，類型仍寫 `gateway`,再把要的選項寫出來，因為預設都是 `no`:

```
gw  192.0.2.1  02:00:00:00:00:01  gateway  static  nfs=yes monitor=yes
```

`node` 以外的類型要寫 `gpu` 時，要同時寫 `monitor=yes`。

## 指令

| 指令 | 做什麼 |
|---|---|
| `check` | 檢查清單，一次列出所有錯誤和行號 |
| `show [名稱]` | 列出全部，或一台的詳細資料 |
| `gen <種類>` | 產生一種設定，輸出到畫面 |
| `gen <種類或 all> --out <資料夾>` | 寫進資料夾 |
| `gen <種類> --check <檔案>`、`gen all --check <資料夾>` | 比對既有檔案是不是最新，不寫入 |
| `add <名稱> --mac <MAC> [--ip <IP>] [--type <類型>] [--static] [--set 選項=值]` | 新增機器，類型預設 `node`。`--set` 可以重複 |
| `replace <名稱> --mac <新的 MAC>` | 換機器:名稱、IP、選項不變 |
| `remove <名稱>` | 移除機器 |

`add`、`replace`、`remove`:

- 先顯示差異，回答 `y` 才寫入。`-y` 不詢問，給自動執行用。`--dry-run` 只顯示差異。
- 變更後的清單不合格就不寫入。
- 兩個人(或兩個程式)同時編輯時，後寫入的那個會失敗並請你重新執行，不會蓋掉別人的變更。寫入時會短暫出現 `.<清單檔名>.lock`,結束後自動刪除。文字編輯器不看這個鎖，執行指令前先存檔。
- 只收正式名稱，不收別名，避免刪錯機器。`show` 兩種都可以。
- `add` 沒給 `--ip` 時，建議同類型最後一台之後的下一個空位。這只代表清單裡沒有用到，不代表網路上沒有裝置在用。加了 `-y` 時不會自動採用，要把 IP 寫出來。
- 其他欄位(例如改 IP、改選項)用文字編輯器改，改完跑 `check`。

結束碼:`0` 成功;`1` 清單有錯、不是最新、沒有寫入;`2` 指令打錯;`130` 按 Ctrl-C 中斷。

## 產生的檔案

產生前會先檢查清單，有錯就不輸出。`--out` 會先寫好所有暫存檔再換掉舊檔，寫入失敗時舊檔不變。

| 種類 | 檔名 | 內容 | 用在哪裡 |
|---|---|---|---|
| `dns` | `lab.hosts` | 所有機器和別名 | NAS 的 `Container/dns/lab.hosts` |
| `dhcp` | `dhcp.md` | DHCP 要填的值(範圍、租期、閘道、DNS、尾碼)、保留清單(只有 `dhcp` 的機器) | 照著填 NAS 的 DHCP 伺服器網頁，見 [`dhcp/`](../dhcp/) |
| `zabbix` | `nodes.yml` | 要監控的機器 | NAS 的 `Container/monitor/zabbix/nodes.yml`,見 [`monitor/`](../monitor/) |
| `ssh` | `ssh_config` | `node`、`nas`、`gateway` 的名稱、別名，一律小寫 | 自己電腦的 `~/.ssh/config`,見下面 |
| `nfs` | `nfs-hosts.txt` | 要掛載 NAS 資料夾的 IP,一行一個 | 照著填 `homes`、`share` 的 NFS 主機存取 |

產生後要自己放到使用的地方，NAS 網頁也要自己填。

- **DHCP 的預設閘道**:NAS 網頁要選手動，填表上的 IP。預設選項是 NAS 自己的 IP,用了會讓所有機器連不到外面。
- **SSH**:在 `~/.ssh/config` 的**最上面**加一行，放在任何 `Host` 之前。放在某個 `Host` 後面，就只有連那台時才會讀，其他名稱都不生效。

  ```
  Include <私有 repo>/generated/ssh_config
  ```

  帳號和金鑰不在清單裡，自己寫在後面的 `Host`。連線用網域名稱，要先部署 DNS。
- **Zabbix 用 IP,不用名稱**:監控才不會因為 DNS 停掉而一起失效。IP 只寫在清單裡，改了重新產生就好。
- **沒有要監控的機器**時不產生 `nodes.yml`,因為空的檔案會讓 `zabbix-setup` 停止。`gen all` 會照樣產生其他檔案;資料夾裡還有舊的 `nodes.yml` 時會停下來，請你先刪除。
- 用 root 執行時，既有檔案的擁有者不變，新檔案屬於 root。不是 root 時，改別人的檔案會讓檔案變成自己的。

## 限制

- 只支援一個 IPv4 網段。
- `--check` 只比對檔案，不檢查 NAS 網頁上實際的設定。
- `--out` 換檔案時若剛好斷電，可能有些是新的、有些是舊的，但每個檔案都是完整的。重跑一次就好。
