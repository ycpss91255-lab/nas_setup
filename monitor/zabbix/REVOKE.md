# Zabbix 緊急撤權

## 目錄

- [什麼時候用](#什麼時候用)
- [一鍵停權](#一鍵停權)
- [確認](#確認)
- [同時要做的事](#同時要做的事)
- [部分移除](#部分移除)
- [重新授權](#重新授權)
- [失敗怎麼辦](#失敗怎麼辦)
- [限制](#限制)

## 什麼時候用

帳號外洩或有人離職，需要立即中斷 Zabbix 存取時，用 `suspend`。即使對方從未登入，也能先擋住登入。只收回部分主機的權限時，先調整 LDAP，再用 [`remove`](#部分移除)。

**只改對方的 LDAP 密碼不會讓 Zabbix 既有工作階段失效。** 要把人移出授權群組，並處理其他系統的連線。只把 Zabbix 帳號移到 Disabled，恢復後舊工作階段和 token 仍可能有效。

本工具先在 Zabbix 的 LDAP 搜尋條件排除對象，再撤銷本人 token、把儀表板與地圖轉給操作者、刪除所有同名 Zabbix 帳號。Zabbix 8.0.0 實測，刪除帳號後 **0.1 秒內**舊 API 工作階段、網頁 cookie 和 token 都已失效。這段時間不含預查、人工確認與網路等待。

## 一鍵停權

在任何有 Python 3、能連到 NAS 的電腦上，下載 [zabbix-revoke.py](zabbix-revoke.py)，進入檔案所在目錄。把尖括號和其中的文字一起替換。下列 HTTP 連線沒有加密，請只在可信任的管理網路使用。

```sh
SYSLOG_HOST=<NAS_IP> python3 zabbix-revoke.py --url http://<NAS_IP>:8081/api_jsonrpc.php suspend <帳號>
```

輸入管理者密碼，核對預覽中的所有帳號變體、token、要轉移的物件和剩餘管理者人數。**先記下代建 token 的名稱和擁有者**，刪帳號後會失去建立者資訊。輸入畫面指定的帳號確認，輸入其他內容會取消。

以下範例共用這兩個環境變數，請換成實際位址。單獨執行 `preview` 可先看計畫。

```sh
export ZBX_URL=http://192.0.2.10:8081/api_jsonrpc.php
export SYSLOG_HOST=192.0.2.10
python3 zabbix-revoke.py preview suspend example
```

- `--url` 和 `--admin` 優先於 `ZBX_URL` 和 `ZBX_ADMIN`，預設為 `http://web:8080/api_jsonrpc.php` 和 `Admin`。請用有完整 API 權限的 Super admin。
- 密碼由終端機隱藏輸入，或用 `--password-file`、`ZBX_PASSWORD_FILE` 指向只有管理者可讀的密碼檔。不要把密碼寫在命令列。每次執行只試一次登入。
- 全域選項放在子命令前。`--yes` 跳過確認，非互動執行變更時必須指定。工具仍會印出預覽。
- 操作開始、每一步及結束都用 TCP 傳送 RFC 3164 紀錄到 `SYSLOG_HOST`，`SYSLOG_PORT` 預設為 514。`auth.notice`（`<37>`）不會觸發告警寄信。明確指定 `--no-syslog` 才略過紀錄。`preview` 和 `check` 只讀，不送紀錄。

## 確認

```sh
python3 zabbix-revoke.py check example
python3 zabbix-revoke.py check
```

第一行應顯示排除中、Zabbix 帳號不存在、token 數為 0，回傳 0。第二行列出排除清單。**清單裡有名字仍可能有殘留帳號**，請用第一行逐人確認。若停權時有人同時登入，工具最多清理三輪，之後仍有帳號會報錯。已完成的 `suspend` 可重跑。

## 同時要做的事

1. **LDAP**。依 [LDAP 帳號管理](../../ldap/README.md#ldap-user) 用 `group-del` 移出相關群組，或用 `del` 刪除帳號。檢查 [access 對應](README.md#誰能看)，同一權限可能來自多個群組。Zabbix 工具不會改 LDAP。
2. **主機連線**。逐台結束已開的 SSH、桌面及其他連線。只移出群組時，確認主機連得到 NAS，再跑 `sudo sss_cache -u example` 和 `id example` 核對群組。已刪 LDAP 帳號時，先確認資料保留需求，再依[清除已刪除的 LDAP 使用者](../../ldap/README.md#清除已刪除的-ldap-使用者)處理，該腳本會刪除家目錄等資料。
3. **離線主機**。列出尚未確認的主機，恢復連線後逐台確認 SSSD 已上線並更新快取。一般主機的[離線登入期限](../../ldap/README.md#離線登入期限)維持 30 天，密碼登入從上次連得到 NAS 且密碼登入成功時起算。另有[場域主機離線不過期](../../ldap/README.md#場域主機離線不過期)的例外，帶回連線確認後才能再帶出去。
4. **Wi-Fi**。移出 Wi-Fi 群組或刪除 LDAP 帳號。已連線的裝置要等重新連線才會被擋，見 [RADIUS 日常管理](../../radius/README.md#日常管理)。
5. **API 與其他服務**。核對代建 token，撤銷其他系統的工作階段、API 金鑰和 SSH 公鑰，輪替共用密碼。若對方知道內建 Admin 密碼，請一起在網頁更換並更新 `secrets/admin_password`，見[內建 Admin 帳號](README.md#內建-admin-帳號)。

### 目前沒有腳本

- 只移出群組時，一次結束所有主機的既有連線並追蹤離線主機至確認完成。
- 立即踢除所有已連線的 Wi-Fi 裝置。
- 跨服務盤點並撤銷所有金鑰、工作階段與共用憑證。

## 部分移除

先在 LDAP 移出相關群組。`--groups` 填 `access` 第一欄的名稱，多個用逗號分隔。例如 `example-team` 對應 Zabbix 使用者群組 `LDAP example-team`。

```sh
python3 zabbix-revoke.py preview remove example --groups example-team
python3 zabbix-revoke.py remove example --groups example-team
```

工具會同步並重讀所有變體的群組。只要任一變體仍在指定群組，就停止，保留帳號與 token。請檢查其他 LDAP 群組是否也授予同一權限，急需全面停權時改用 `suspend`。

通過檢查後會撤銷本人全部 token、轉移物件並刪除帳號以清掉工作階段，不加入排除清單。下次登入只取得 LDAP 當下授予的權限。若只剩 Disabled 或沒有群組，可能已移出全部群組，也可能 LDAP 連不上，工具會警告並繼續刪除。請在 LDAP 恢復後再核對權限。

## 重新授權

先確認 LDAP 群組正確。若只是要釋出排除清單空間，應先確認 LDAP 帳號已刪除或已移出所有授權群組。

```sh
python3 zabbix-revoke.py preview restore example
python3 zabbix-revoke.py restore example
```

工具會先清除殘留帳號，確認清乾淨才解除排除並重讀驗證。本人下次登入依當時的 LDAP 群組重建權限。個人設定、舊工作階段、cookie 和 token 都不會回來，已轉移的物件仍歸操作者。

## 失敗怎麼辦

| 回傳碼 | 意義與處理 |
|---|---|
| 0 | 執行完成。停權後再用 `check example` 確認。 |
| 1 | 拒絕操作、API 或網路失敗。依畫面上的步驟和已完成項目排查。登入失敗先核對密碼，避免連續失敗鎖帳號。 |
| 2 | 用法或確認條件不符。檢查帳號、`--groups`、`SYSLOG_HOST`，以及非互動執行的 `--yes`。 |
| 3 | `check 帳號` 顯示未完全停權。若要全面停權，執行或重跑 `suspend`。 |
| 4 | 變更已完成，但有 syslog 未送達。保存畫面列出的紀錄，檢查 TCP 埠和接收端，另行補登。 |

前置檢查失敗不會修改設定。執行中斷時，已完成的變更會保留。先用 `check` 確認實際狀態，尤其是網路中斷時。若 `user.delete` 被拒絕，檢查動作的收件人、排程報表和物件擁有者，手動移除引用或轉交後重跑原指令。**已排除但尚未刪除帳號時，舊工作階段可能仍有效**。若 `remove` 已刪完帳號或 `restore` 已解除排除，重跑會因前提不符而拒絕。

## 限制

- 只接受 1 到 64 個 ASCII 英數字、點、底線和連字號，開頭須為英數字。比對 Zabbix 帳號時會去掉兩端空白並忽略大小寫。操作者、guest、佈建帳號和同名本機帳號都受保護。至少須保留一名啟用且能登入網頁的超級管理者。
- 只處理名為 `LDAP` 的 LDAP 目錄。搜尋條件限空白字串、預設值或本工具的排除格式，最多 255 字元，約可容納 15 人，依帳號長度而定。請逐人操作，避免同時更新同一份清單。重跑 setup 或例行同步不會解除排除。
- 刪除 Zabbix 帳號會遺失個人設定（例如語言偏好）和本人 token。對方替別人建立的 token 仍可使用，預設只列出並警告。經確認要一併撤銷時，在**第一次停權時**執行 `python3 zabbix-revoke.py suspend example --revoke-created-tokens`。永遠保留 `zbx-provision` 的 token，若懷疑外洩須另行輪替。
