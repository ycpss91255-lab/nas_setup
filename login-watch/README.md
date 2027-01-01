# SSH、sudo 登入失敗通知

## 目錄

- [運作方式](#運作方式)
- [來源裝置](#來源裝置)
- [安裝與檢查](#安裝與檢查)
- [移除](#移除)

## 運作方式

容器唯讀追蹤 NAS 的 `messages`，依來源 IP、目標主機、帳號與登入類型分組。每組在 10 分鐘內連續失敗 3 次時，直接以 UDP 514 送出一筆標籤為 `login-watch` 的 Err，由 [NAS Syslog](../syslog/README.md) 寄信。發生時間取這 3 次中最早的一次。後續失敗只更新最後失敗時間。成功登入會歸零，已通知的群組另寄一封恢復信。最後一次失敗後滿 30 分鐘沒有新失敗或成功，就靜默重設。清理與過期以容器目前時間為準。紀錄時間比容器快超過 5 分鐘時，改用容器目前時間。補讀超過 30 分鐘前的紀錄時只更新狀態，不寄發生信或恢復信。

同一來源（SSH 依來源 IP，sudo 依主機）在任意 10 分鐘內預設最多寄 3 封發生信。第 4 封改寄一次抑制通知，從該刻起 10 分鐘內暫停該來源的發生信與恢復信。未寄發生信的群組也不寄恢復信。

SSH 同時接受 `sshd` 和 `sshd-session`。來源取自紀錄尾端最後一組 IP 與連接埠，無法解析 IP 時略過整行。登入成功的 `Accepted` 紀錄允許在 `ssh2` 後接 `: 金鑰類型 指紋`，`Failed password` 紀錄仍須以 `ssh2` 結尾。依密碼失敗次數計算，包含合併紀錄的重複次數。

要記錄 SSH 公鑰被拒的事件，請依[主機納管說明](../onboard/README.md)將主機的 sshd 設為 `LogLevel VERBOSE`。未設定的主機只計算密碼錯誤。用公鑰登入不存在的帳號時，sshd 只記錄 `Invalid user`，不計入失敗。`Failed none`或單純斷線也不計。若 SSH 用戶端先自動送出一把被拒的公鑰，之後使用者在密碼提示時取消，仍算 1 次公鑰失敗。只有未曾送出被拒公鑰的取消才不計。

以目標主機、來源 IP 和來源埠識別同一條 SSH 連線，前後紀錄的 PID 可以不同。

- 收到 `Failed publickey` 時，先記下帳號與最早被拒的時間。同一條連線即使有多把公鑰被拒，或紀錄合併為 `message repeated N times`，也只保留一筆待定紀錄。待定紀錄最多 1,000 筆，超過時先丟棄最舊的紀錄。
- 同一條連線若出現 `Accepted`，就清除該連線的待定紀錄，以及同主機、同來源 IP、同帳號在登入成功前的其他待定紀錄，並照常處理登入成功。若出現 `Failed password`，就清除待定紀錄，逐次計算密碼錯誤。這條連線後續被拒的公鑰也不再計次。
- 收到含 `authenticating user` 或 `invalid user` 的 `Connection closed by`、`Connection reset by`、`Disconnected from` 或 `Disconnecting` 時，有待定紀錄才計一次公鑰失敗。若未收到結束紀錄，待定滿 180 秒也計一次。收到結束紀錄時，以該行的時間為失敗時間；逾時則以首次被拒的時間加上 180 秒為失敗時間。處理每行 sshd 或 sudo 紀錄前，會先依時間順序確認截至該行時間已逾時的待定紀錄。每輪輪詢都依容器時間檢查，即使沒有新紀錄也會處理，並沿用上述時差修正與補讀規則。

同一來源 IP、目標主機和帳號的公鑰與密碼失敗合併計算，共用上述 3 次門檻、通知上限、恢復與靜默重設規則。信件類型只看達到門檻時仍在 10 分鐘內的失敗紀錄，分為 `(ssh password)`、`(ssh key)` 和 `(ssh key and password)`。恢復信沿用發生信的類型。sudo 仍顯示 `(sudo)`。

sudo 來源顯示為 `local`。每行 `pam_sss(sudo:auth): authentication failure` 計一次，帳號取行尾的 `user=`。同主機若前一筆 sudo 紀錄為 `pam_unix(sudo:auth): auth could not identify password`，略過緊接的這次失敗。忽略 `incorrect password attempts` 彙總與 `pam_unix` 失敗，避免重複計數或誤報 LDAP 登入。若主機只有 `pam_unix` 失敗紀錄，未使用 `pam_sss`，此工具無法偵測該主機的 sudo 失敗。成功紀錄需含 PWD、USER 與 COMMAND，可省略 TTY，排除含 `incorrect password` 或 `(command continued)` 的紀錄。

首次啟動從檔尾開始。檔案編號、讀取位置與群組狀態保存在 `state/watch.json`。寫入暫存檔並以 `fsync` 同步後才取代原檔。若狀態檔為空、JSON 損毀、缺少必要欄位或型別錯誤，會先備份至 `state/watch.json.bad`，從目前檔尾重新開始，並送出一筆 Err。重啟或輪替後會先讀完原檔，再按檔名順序接續後面的 `messages_日期` 和新檔。請保留尚未讀完的舊檔。若檔案編號不變，但檔案大小小於已讀位置，則從檔頭重新讀取。每次通知前會先儲存處理結果與讀取位置。存檔失敗時不寄信，下一輪從磁碟上的舊狀態重試。若存檔後、送出前中斷，可能漏寄一封信。UDP 不確認送達，送出失敗也不重送。

## 來源裝置

解析時先隔離雙引號內的字串（含跳脫引號），避免裝置自填內容改變區塊範圍。先查 `dhcpd*.conf` 的 `host` 區塊，以 `fixed-address` 比對 IP，優先使用 `#dev_name` 的名稱。沒有名稱時，將觸發告警的時間換算為 UTC，查詢 `*.leases` 中當時有效的租約。可用租約或固定配置的 MAC 查詢裝置清單。只找到 `client-hostname` 時會標示 `self-reported`，查不到則顯示 `unknown device`，兩者都保留 IP。恢復信沿用發生時的裝置。帳號和裝置名稱會移除控制字元，最多顯示 64 個字元。

裝置清單每行先寫 MAC，再寫名稱。MAC 不分大小寫，可含冒號、連字號或句點，與名稱之間可用空白、逗號或等號分隔。

## 安裝與檢查

NAS 需有 Container Station、Docker Compose、可操作 Docker 的 SSH 權限，並啟用 Syslog 的 UDP 514 和 Err 通知。在本目錄執行下列指令。將變數設為 SSH 目的地、NAS 的 Syslog 位址，以及 NAS 上的絕對路徑。三個來源目錄都必填且唯讀掛載。沒有裝置清單時，省略最後一個參數及其值。

```sh
bash login-watch.sh install --nas "$NAS" --syslog-host "$SYSLOG_HOST" \
  --syslog-dir "$SYSLOG_DIR" --dhcp-conf-dir "$DHCP_CONF_DIR" \
  --dhcp-leases-dir "$DHCP_LEASES_DIR" --devices-file "$DEVICES_FILE"

bash login-watch.sh check --nas "$NAS"
```

NAS 會丟棄本機送來的紀錄，請使用 NAS 的網路位址。`--syslog-host` 拒絕 `127.0.0.0/8`、`localhost` 和 `::1`。可在安裝指令前加上 `ALERT_MAX=5`，將每個來源的發生信上限改為 5 封。

安裝會上傳到 `/share/Container/login-watch`，建置映像並啟動容器。重新安裝會保留狀態。`check` 確認容器可執行命令、紀錄與狀態檔可讀、狀態目錄可寫入。

## 移除

```sh
bash login-watch.sh remove --nas "$NAS"
```

移除容器、本機建置的映像與部署檔，保留已寫入的狀態。
