# network

實驗室網路設備的設定腳本。

## 目錄

- [Netgear Plus 交換器的管理密碼](#netgear-plus-交換器的管理密碼)
  - [改密碼](#改密碼)
  - [檢查能不能登入、看各埠狀態](#檢查能不能登入看各埠狀態)
  - [忘記密碼(RESET 鈕)](#忘記密碼reset-鈕)
- [測試](#測試)

## Netgear Plus 交換器的管理密碼

[`netgear-plus-passwd.sh`](netgear-plus-passwd.sh) 改 Netgear Plus 交換器(GS30x 系列，例如 GS308EPP)網頁管理介面的密碼。交換器只有密碼，沒有帳號。

- 已確認的型號與韌體:GS308EPP V1.0.1.4。其他型號、韌體的網頁可能不同，要先確認。
- 需要 Linux(GNU coreutils 的 `md5sum`、`base64`、`stat`)與 `curl`。

- 在自己的電腦上執行，要連得到交換器。`HOST` 是交換器的 IP 或主機名稱。
- 只改密碼，不動其他設定(VLAN、IP、Access Control 都不碰)。改密碼不會中斷交換功能。
- 每次執行最多登入兩次(舊密碼一次、新密碼一次),失敗不重試，避免交換器鎖住登入。
- 實機(GS308EPP V1.0.1.4)登入成功時回的是轉到 `index.cgi` 的頁面，沒先讀 `index.cgi` 的話 `dashboard.cgi` 只會回轉址頁;腳本登入後會先讀 `index.cgi`。
- 管理介面是 HTTP,不是 HTTPS;密碼送出時只做可還原的編碼，只在實驗室網段內使用。
- 密碼不會出現在指令參數裡(`ps` 看不到)。curl 不讀 `~/.curlrc`、不走 proxy。

新密碼的規則(交換器網頁的規則，腳本送出前會先檢查):

- 8 到 20 個字元。
- 至少各一個大寫字母、小寫字母、數字。
- 只能用英數字和 `! @ # $ % ^ & * ( )`,不能用 `-`、空白或其他符號。

### 改密碼

```bash
bash network/netgear-plus-passwd.sh change --host HOST
```

依序輸入舊密碼、新密碼、再一次新密碼(輸入時不會顯示)。腳本會：

1. 用舊密碼登入。
2. 改成新密碼，交換器要回 `SUCCESS` 才算成功。
3. 用新密碼重新登入確認，列出各埠的連線速度。
4. 登出。

不想在終端機輸入時，可以用密碼檔(權限要是 600 或 400,結尾換行不算密碼):

```bash
bash network/netgear-plus-passwd.sh change --host HOST --old-pw-file OLD_FILE --new-pw-file NEW_FILE
```

結束碼:

| 結束碼 | 意思 |
|---|---|
| 0 | 成功 |
| 1 | 連線或交換器回應錯誤，或改完後新密碼登不進去 |
| 2 | 參數或密碼不合規則(完全沒有連線) |
| 3 | 用給的密碼登入失敗(舊密碼，或 `check` 的密碼) |
| 4 | 交換器暫時不讓登入(登入人數已滿或暫時鎖住),等幾分鐘再試 |

交換器的回應與腳本的處理:

- `INCORRECT`(舊密碼不對)、`CHECK HASH FAILED`、回到登入頁:**沒有改**,腳本直接停止。
- 其他回應、沒有回應，或回 `SUCCESS` 後新密碼登不進去：腳本說「密碼狀態不明」。這時：
  1. 不要重跑 `change`。
  2. 等幾分鐘，用下面的 `check` 試新密碼一次，成功就結束。
  3. 只有交換器明確回覆密碼不對時，才用 `check` 試舊密碼一次。
  4. 兩個都不行，才用下面的 RESET 鈕。

### 檢查能不能登入、看各埠狀態

```bash
bash network/netgear-plus-passwd.sh check --host HOST [--pw-file FILE]
```

用密碼登入、列出各埠連線速度(`1000M full`、`No Speed` 等)、登出，不改任何設定。密碼錯誤時結束碼 3,交換器暫時不讓登入時結束碼 4。

### 忘記密碼(RESET 鈕)

1. 用迴紋針按住交換器的 RESET 鈕超過 10 秒(或到所有埠的燈閃紅)再放開。
2. 交換器恢復原廠設定並重開機，約 1 分鐘。這段時間**所有埠(含 PoE 供電)都會斷線**。
3. 重開後密碼回到原廠預設(交換器底部標籤上的密碼),IP 改回 DHCP,VLAN 等其他設定也一起回到原廠。
4. 用原廠密碼再跑一次 `change` 改掉。

## 測試

```bash
test/run.sh network/test/netgear-plus-passwd.bats
```

測試在 docker 容器裡跑，用假的 `curl`([`test/fake-curl.py`](test/fake-curl.py))模擬交換器，不會連到真的交換器。
