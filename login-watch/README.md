# SSH、sudo 登入失敗通知

## 目錄

- [運作方式](#運作方式)
- [來源裝置](#來源裝置)
- [安裝與檢查](#安裝與檢查)
- [移除](#移除)

## 運作方式

容器唯讀追蹤 NAS 的 `messages`，依來源 IP、目標主機、帳號與登入類型分組。每組在 10 分鐘內連續失敗 3 次時，直接以 UDP 514 送出一筆標籤為 `login-watch` 的 Err，由 [NAS Syslog](../syslog/README.md) 寄信。發生時間取這 3 次中最早的一次。後續失敗只更新最後失敗時間。成功登入會歸零，已通知的群組另寄一封恢復信。最後一次失敗後滿 30 分鐘沒有新失敗或成功，就靜默重設。所有時間都以紀錄的時間戳為準。

SSH 依密碼失敗次數計算，包含合併紀錄的重複次數。同一主機、同一個 sshd PID 已有密碼失敗時，結尾的連線關閉不再計次。sudo 只計入明列密碼錯誤次數的紀錄，來源顯示為 `local`。

首次啟動從檔尾開始。檔案編號、讀取位置、連線與群組狀態保存在 `state/watch.json`。重啟或輪替後會先讀完原檔，再按檔名順序接續後面的 `messages_日期` 和新檔。請保留尚未讀完的舊檔。UDP 不確認送達，送出後若在寫入狀態前中斷，重啟時可能重送。

## 來源裝置

先查 `dhcpd*.conf` 的 `host` 區塊，以 `fixed-address` 比對 IP，優先使用 `#dev_name` 的名稱。沒有名稱時，將觸發告警的時間換算為 UTC，查詢 `*.leases` 中當時有效的租約。可用租約或固定配置的 MAC 查詢裝置清單。只找到 `client-hostname` 時會標示 `self-reported`，查不到則顯示 `unknown device`，兩者都保留 IP。恢復信沿用發生時的裝置。帳號和裝置名稱會移除控制字元，最多顯示 64 個字元。

裝置清單每行先寫 MAC，再寫名稱。MAC 不分大小寫，可含冒號、連字號或句點，與名稱之間可用空白、逗號或等號分隔。

## 安裝與檢查

NAS 需有 Container Station、Docker Compose、可操作 Docker 的 SSH 權限，並啟用 Syslog 的 UDP 514 和 Err 通知。在本目錄執行下列指令。將變數設為 SSH 目的地、NAS 的 Syslog 位址，以及 NAS 上的絕對路徑。三個來源目錄都必填且唯讀掛載。沒有裝置清單時，省略最後一個參數及其值。

```sh
bash login-watch.sh install --nas "$NAS" --syslog-host "$SYSLOG_HOST" \
  --syslog-dir "$SYSLOG_DIR" --dhcp-conf-dir "$DHCP_CONF_DIR" \
  --dhcp-leases-dir "$DHCP_LEASES_DIR" --devices-file "$DEVICES_FILE"

bash login-watch.sh check --nas "$NAS"
```

安裝會上傳到 `/share/Container/login-watch`，建置映像並啟動容器。重新安裝會保留狀態。`check` 確認容器可執行命令、紀錄與狀態檔可讀、狀態目錄可寫入。

## 移除

```sh
bash login-watch.sh remove --nas "$NAS"
```

移除容器、本機建置的映像與部署檔，保留已寫入的狀態。
