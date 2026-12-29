# 實驗室閘道切換

## 目錄

- [設計](#設計)
- [管理電腦設定](#管理電腦設定)
- [準備與檢查](#準備與檢查)
- [備份與還原](#備份與還原)
- [測試與限制](#測試與限制)

## 設計

第一階段只調整 NAS 內建 DHCP 的租期。先縮短租期，讓裝置在後續切換閘道時能更快取得新設定。原有租約會持續到用戶端續租，執行成功後仍應預留原租期的時間。此階段保留 DHCP 廣播的閘道與 NAS 自己的路由，不操作 SIM 路由器或跳板機。

## 管理電腦設定

使用 Bash、Python 3.9 以上與 OpenSSH。在 repo 根目錄執行下列指令，已有設定時直接編輯原檔。

```bash
mkdir -p ../conf
cp -n gateway/cutover.conf.example ../conf/cutover.conf
```

每行一個 `KEY=值`，可留空行。禁止引號、反引號、美元符號、分號、反斜線及未知鍵。用 `--config 路徑` 可另指定設定檔。

| 鍵 | 用途 |
| --- | --- |
| NAS_SSH | SSH 別名或帳號加主機，須能以 BatchMode 唯讀查詢 NAS，先確認主機金鑰 |
| NAS_WEB | HTTPS 網址或主機名，可附連接埠，測試另允許本機回送位址的 HTTP |
| NAS_USER | 管理員帳號，留空或省略時從終端機詢問 |
| NAS_PW_FILE | 單行密碼檔，權限須為 600，留空或省略時從終端機詢問 |
| NAS_CACERT | 信任的 CA 檔案，建議指定。留空會略過 TLS 憑證驗證 |
| DHCP_IF | NAS 上提供 DHCP 的介面，例如 `eth0` |
| LEASE_SEC | 租期秒數，省略時為 3600 |
| BACKUP_DIR | 管理電腦上可寫的備份目錄，使用絕對路徑，請放在 repo 外 |

## 準備與檢查

1. 執行 `gateway/cutover.sh status`，記下原租期、DHCP 閘道、host 數及 main 與 table 20002 的預設路由。確認 dhcpd 有 PID。
2. 執行 `gateway/cutover.sh prepare --dry-run`。核對 JSON 內的範圍、遮罩、閘道、DNS、網域、WINS、TFTP 與開機檔。只有租期應改變。預覽與現況只使用 SSH，不需 NAS 網頁密碼，也不建立備份。
3. 暫停其他 DHCP 編輯，執行 `gateway/cutover.sh prepare`。完成備份後依提示登入。若 NAS 要求兩步驟驗證，僅在終端機輸入驗證碼。登入失敗即停止，請先確認帳密再手動重跑。
4. 確認顯示讀回驗證通過，再執行一次 `gateway/cutover.sh status`，對照原閘道、host 數及路由。預設與最長租期都應等於目標秒數。

寫入使用 netmgr combo 的 DHCP PUT。收到 issue_no 時輪詢 asd，接著經 SSH 比對該介面除 max_lease_time 外的所有鍵、各區段的 reserved_ip、dhcpd 實際閘道、兩個租期、host 數與程序。離開時會嘗試登出。

## 備份與還原

每次正式準備會建立 `BACKUP_DIR/時間-prepare/`，目錄權限為 700，六個檔案權限為 600。包含 `nm_dhcpd.conf`、`nm.conf`、`dhcpd_介面.conf`、`route`、`rule` 與 `route-20002`。

寫入或讀回失敗時先停止後續操作。核對備份與現況，若只有租期需還原，可在原工作目錄用 Bash 執行錯誤訊息中的指令，重新登入並套用原租期。若其他欄位或保留位址已變動，先依備份在 QTS 核對並修復。租期還原指令只處理租期。

## 測試與限制

執行 `bash gateway/test/run.sh`。Docker 容器停用外部網路，使用本機假 NAS 與 SSH 替身。

QTS 寫入格式依網頁程式推定，尚未在真機驗證。雙 DNS 暫以逗號串接，租期使用整數秒。選填的 DHCP 欄位可以是空值，缺鍵時停止，避免用空字串覆蓋未知現值。程序檢查使用 `pidof dhcpd`，無法區分多個介面的程序。
