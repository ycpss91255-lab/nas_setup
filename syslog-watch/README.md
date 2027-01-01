# 節點紀錄中斷通知

## 目錄

- [運作方式](#運作方式)
- [節點清單](#節點清單)
- [安裝與檢查](#安裝與檢查)
- [移除](#移除)

## 運作方式

容器每 60 秒讀取 NAS 的 `messages` 新增紀錄，並行檢查各節點的 TCP 連線，逾時為 2 秒。節點可連線，但 NAS 滿 120 分鐘未收到該節點的紀錄時，以 UDP 514 送出一筆標籤為 `syslog-watch` 的 Err，由 [NAS Syslog](../syslog/README.md) 寄信。再次收到紀錄時寄一封恢復信。同一輪的中斷與恢復分別合併，超過 5 台只列前 5 台及其餘台數。

名稱解析失敗或 TCP 連不上時不寄信，下線由 Zabbix 通知。每次程式啟動或節點重新連線，都重新給予完整的等待時間。已寄過的中斷通知不會因重啟或重新連線而重寄。斷線期間收到紀錄時，等連線成功再寄恢復信。

首次啟動從檔尾開始，以當下時間為基準。重啟後第一輪補讀時採用紀錄內的時間，最晚取目前時間。之後以讀取時間為準。只處理以換行結尾的完整紀錄。輪替時先依檔案編號找到原檔，按檔名順序補讀 `messages_*`，再讀新檔。原檔縮短到已讀位置之前時從頭讀取。

每輪將檔案編號、讀取位置、節點與通知狀態寫到暫存檔，以 `fsync` 同步後取代 `state/watch.json`，再送通知。存檔失敗時不寄信，下一輪重試。狀態檔損毀時改名為 `watch.json.bad`，從目前檔尾重新開始。UDP 不確認送達，存檔後若程式中斷或封包遺失，通知可能漏寄。

## 節點清單

每輪重讀 Zabbix 的 [nodes.yml](../monitor/zabbix/nodes.yml.example)，只解析下列固定格式。以 `targets` 的位址與連接埠檢查連線，以 `host` 完整比對紀錄的主機名稱，不分大小寫。清單無法讀取或解析不到任何節點時，沿用上次清單並在標準錯誤輸出提示。從有效清單移除的節點會直接清除狀態。

```yaml
- targets: ['192.0.2.21:9100']
  labels: {host: node-1, gpu: nvidia}
```

清單更新、主機改名或移除都會自動生效，不用重啟容器。改名後的主機視為新節點，重新給予完整的等待時間；舊名稱直接移除，不寄信。改名時請在等待時間（預設 120 分鐘）內更新清單，否則舊名稱若仍可連線，會寄一封中斷通知。

為了讀得到以新檔取代的清單，唯讀掛載清單所在的目錄，不掛單檔。同目錄的 `secrets` 以空的 tmpfs 遮住，容器以沒有特權的帳號執行，讀不到只限擁有者的備份檔。

## 安裝與檢查

NAS 需有 Container Station、Docker Compose、可操作 Docker 的 SSH 權限，並啟用 Syslog 的 UDP 514 和 Err 通知。在本目錄執行下列指令。四個參數依序為 SSH 目的地、NAS 的 Syslog 網路位址、NAS 上存放 `messages` 的目錄與節點清單檔案。後兩者都使用絕對路徑並唯讀掛載。請勿使用本機回送位址。

```sh
bash syslog-watch.sh install --nas "$NAS" --syslog-host "$SYSLOG_HOST" \
  --syslog-dir "$SYSLOG_DIR" --nodes-file "$NODES_FILE"

bash syslog-watch.sh check --nas "$NAS" --syslog-host "$SYSLOG_HOST" \
  --syslog-dir "$SYSLOG_DIR" --nodes-file "$NODES_FILE"
```

可在安裝指令前加上 `SILENCE_MINUTES=60` 調整等待分鐘數，限正整數，預設為 120。安裝會上傳到 `/share/Container/syslog-watch`，建置映像並重建容器，保留狀態。`check` 確認容器能讀取紀錄、解析節點清單、至少連得到一台節點，且最近 5 分鐘內更新過狀態檔。`check` 會在標準輸出以一行列出解析到的主機數與名稱，若主機數少於未註解的 `targets:` 筆數，檢查會失敗並說明原因。

## 移除

```sh
bash syslog-watch.sh remove --nas "$NAS" --syslog-host "$SYSLOG_HOST" \
  --syslog-dir "$SYSLOG_DIR" --nodes-file "$NODES_FILE"
```

移除容器、本機建置的映像與部署檔，保留已寫入的狀態。
