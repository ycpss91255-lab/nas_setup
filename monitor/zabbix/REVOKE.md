# Zabbix 緊急撤權

## 目錄

- [什麼時候用](#什麼時候用)
- [一鍵停權](#一鍵停權)
- [對象是超級管理者](#對象是超級管理者)
- [確認](#確認)
- [同時要做的事](#同時要做的事)
- [部分移除](#部分移除)
- [重新授權](#重新授權)
- [失敗怎麼辦](#失敗怎麼辦)
- [限制](#限制)

## 什麼時候用

帳號外洩或有人離職，需要立即中斷 Zabbix 存取時，超級管理者請用[鎖定流程](#對象是超級管理者)，一般帳號用 `suspend`。即使對方從未登入，也能先擋住登入。只收回部分主機的權限時，先調整 LDAP，再用 [`remove`](#部分移除)。

**只停用 LDAP 帳號或改密碼，既有的 Zabbix 工作階段仍可使用。** 在 Zabbix 網頁刪除帳號會一併把它移出 Zabbix 使用者群組，但 LDAP 授權仍在時，對方可能再次登入。請同時處理 LDAP 群組及其他系統的連線。

`suspend` 會依序執行下列步驟。

1. 在名為 `LDAP` 的目錄加入搜尋排除條件，並設定 `user_ref_attr=uid` 和 `group_filter=(&(memberUid=%{user})(memberUid=%{ref}))`。即使尚未重跑 setup 也會套用。
2. 對該目錄的所有同名變體執行 `user.provision`，重讀確認每個帳號只剩 `Disabled`。Zabbix 8.0.0 在此狀態會立即拒絕網頁、API 工作階段和 token。同步可能等約 30 秒才逾時。同步或確認失敗時會警告並繼續清除。
3. **重新清點** token、儀表板與地圖，以此時的清單撤銷 token，將儀表板與地圖轉給操作者，再刪除帳號與工作階段。刪除帳號會失去語言偏好等個人設定。
4. 重讀排除條件與帳號。若發現新的同名 LDAP 帳號，最多清理三輪。切斷存取時的警告不影響最終清除成功的結果。

## 一鍵停權

用管理帳號 SSH 登入 NAS，確認 `/share/Container/monitor/zabbix` 有最新版的 `zabbix-revoke.py`、`zabbix-setup.py`、`zabbix-lockdown.sh` 和 `secrets/admin_password`，並在 `alert.env` 設定 `SYSLOG_HOST`。貼上下列函式，這次登入期間即可使用。它用 `zabbix-setup` 容器現用的映像開一次性容器，經內部網路呼叫 API。

```sh
revoke() {
  local docker dir image
  docker="$(getcfg container-station Install_Path -f /etc/config/qpkg.conf)/bin/docker"
  dir=/share/Container/monitor/zabbix
  image=$("$docker" inspect -f '{{.Image}}' zabbix-setup) || return 1
  "$docker" run --rm -it --network zabbix_default \
    -e SYSLOG_HOST="${SYSLOG_HOST:-$(sed -n 's/^SYSLOG_HOST=//p' "$dir/alert.env")}" \
    -v "$dir/zabbix-revoke.py:/revoke.py:ro" \
    -v "$dir/secrets/admin_password:/admin_password:ro" \
    "$image" python3 /revoke.py --password-file /admin_password "$@"
}
```

把 `example` 換成實際帳號。第一行只預覽，第二行會要求輸入帳號確認。

```sh
revoke preview suspend example
revoke suspend example
```

核對預覽中的帳號變體、token、轉移物件和剩餘管理者。**先記下代建 token 的名稱和擁有者**，刪帳號後會失去建立者資訊。任一目錄或本機的同名帳號有超級管理者角色時，兩個指令都會停止，請改用[超級管理者流程](#對象是超級管理者)。

- 全域選項放在子命令前。`--yes` 跳過確認，非互動執行變更時必須指定。工具仍會印出預覽。
- 預查確認無須變更時不寫紀錄，直接回傳 0。操作開始、每一步及結束都用 TCP 傳送 RFC 3164 紀錄到 `SYSLOG_HOST`，`SYSLOG_PORT` 預設為 514。`auth.notice`（`<37>`）不會觸發告警寄信。`remove` 記錄 `groups`，`suspend` 用 `created_tokens=keep` 或 `created_tokens=revoke` 記錄是否指定額外撤銷。指定 `--no-syslog` 會在畫面列出全部紀錄，變更成功時回傳 4。`preview` 和 `check` 只讀，不送紀錄。

### 代建 token

本人 token 全部撤銷。對象替別人建立的 token 依擁有者決定處理方式。

- 超級管理者（角色類型 3）的代建 token 預設撤銷。
- 其他人的代建 token 預設保留並警告。若也要撤銷，請在**第一次停權時**加上以下選項。
- `zbx-provision` 的 token 永遠保留，請另行輪替。

```sh
revoke preview suspend example --revoke-created-tokens
revoke suspend example --revoke-created-tokens
```

### 執行鎖

工具先只讀預查並顯示預覽，確認後才建立名稱唯一的使用者群組 `zabbix-revoke lock`。取得鎖後重新預查，以最新的管理者、帳號和排除清單為準。每次寫入搜尋條件前還會重讀比對。結束或失敗時都會嘗試刪除這次建立的鎖。`preview` 和 `check` 只提示現有的鎖。

建立鎖時回應遺失、釋放失敗或程式中斷都可能留下鎖。先用 `revoke check` 查看是否有鎖。若有鎖且**確認沒有人在執行**，可用 `revoke --break-lock suspend example` 刪舊鎖再建新鎖。若同名群組有成員、主機群組權限、範本群組權限或標籤過濾，工具會保留群組。此時或 API 拒絕刪除時，工具會警告並**不持鎖繼續執行**。

## 對象是超級管理者

使用前提：網頁和 API 只能經過 `zabbix-https`、`zabbix-https-frontend` 從外部連入，`8081` 只聽 NAS 本機。先用管理帳號 SSH 登入 NAS，將 `example` 換成實際帳號。

```sh
sh /share/Container/monitor/zabbix/zabbix-lockdown.sh example
```

輸入帳號確認後，**所有人的網頁入口會暫時關閉**。`--yes` 可略過確認。請保存畫面輸出，尤其是原本的群組、角色與搜尋條件。

1. 撤銷所有 API token，關閉 HTTP 和 SAML 驗證，確保 `Disabled` 已停用。執行 setup，重建佈建服務的 token。
2. 把對象加入 LDAP 排除清單。無法解析原搜尋條件時，會列印原值並只保留本次對象，請核對其他應停權的帳號。
3. 本機除 `Admin`、`zbx-provision` 外全部停用，改成 `User role` 並只加入 `Disabled`。`guest` 使用 `Guest role`，加入 `Guests` 與 `Disabled`。原本就停用且角色正確的帳號不會變動。要恢復必要的本機帳號，請在網頁「使用者 → 使用者」依輸出還原角色與群組，確認授權後移除 `Disabled`。
4. 將 LDAP 對象和其他目錄所有帳號的儀表板與地圖轉給 `Admin`，刪除這些帳號與其他目錄，重新同步 LDAP 權限。LDAP 對象因引用無法刪除但只剩 `Disabled` 時，會警告並繼續。請解除引用後重跑鎖定流程。日後需要恢復 LDAP 授權時，依[重新授權](#重新授權)處理。
5. 在入口關閉期間清除所有人的網頁與 API 工作階段，內建管理者密碼維持原值。**所有人都會被登出，流程完成後要重新登入一次。**
6. 再次執行 setup 並驗證設定。除了流程使用的內建管理者，確認沒有其他工作階段（包括找不到對應使用者的工作階段）後，才依反序啟動入口，等待健康檢查通過。

預查時若找不到資料庫容器，或它沒有在執行，腳本會在關閉入口前停止，不做任何改動。若清除或查詢工作階段失敗，或查詢結果為空或不等於 `0`，入口會保持關閉。請依畫面顯示的步驟排除問題，再重跑同一指令。

**失敗時**，若已開始關閉入口，腳本會嘗試保持關閉。先確認入口狀態，依畫面指出的步驟排除問題後重跑同一指令。若停在清除帳號，通常是動作或排程報表仍引用其他目錄的帳號。入口關閉時，可從 `http://127.0.0.1:8081` 用本機 `Admin` 處理：在自己的電腦執行 `ssh -L 8081:127.0.0.1:8081 <管理帳號>@<NAS_IP>` 後開啟該網址，移除引用再重跑。若 `Admin` 密碼已被更改而無法登入，入口會保持關閉，需從伺服器端恢復管理權限並同步密碼檔。只有確認無虞後才使用畫面提供的手動開啟指令。回傳 4 表示流程完成但部分 syslog 未送達，請保存紀錄並檢查接收端。

**完成後**，輪替 [Admin 密碼](README.md#內建-admin-帳號)並同步更新 `secrets/admin_password`。核對列出的 LDAP 超級管理者、全域腳本、動作、排程報表及 connector，檢查執行內容、收件人和目的地。其他服務所需的 token 要逐一確認後重新核發。也請完成下方的 LDAP 與其他系統處理。

## 確認

```sh
revoke check example
revoke check
```

一般帳號停權後，第一行應顯示排除中、Zabbix 帳號不存在、token 數為 0，回傳 0。第二行列出排除清單。**清單裡有名字仍可能有殘留帳號**，請用第一行逐人確認。**停權幾分鐘後再執行一次 `check example`**。停權前已送出、仍在等 LDAP 回應的登入可能稍後才完成。若出現殘留 LDAP 帳號，重跑 `suspend`。

## 同時要做的事

1. **LDAP**。依 [LDAP 帳號管理](../../ldap/README.md#ldap-user) 用 `group-del` 移出相關群組，或用 `del` 刪除帳號。檢查 [access 對應](README.md#誰能看)，同一權限可能來自多個群組。Zabbix 工具不會改 LDAP。
2. **主機連線**。逐台結束已開的 SSH、桌面及其他連線。只移出群組時，確認主機連得到 NAS，再跑 `sudo sss_cache -u example` 和 `id example` 核對群組。已刪 LDAP 帳號時，先確認資料保留需求，再依[清除已刪除的 LDAP 使用者](../../ldap/README.md#清除已刪除的-ldap-使用者)處理，該腳本會刪除家目錄等資料。
3. **離線主機**。列出尚未確認的主機，恢復連線後逐台確認 SSSD 已上線並更新快取。一般主機的[離線登入期限](../../ldap/README.md#離線登入期限)維持 30 天，密碼登入從上次連得到 NAS 且密碼登入成功時起算。另有[場域主機離線不過期](../../ldap/README.md#場域主機離線不過期)的例外，帶回連線確認後才能再帶出去。
4. **Wi-Fi**。移出 Wi-Fi 群組或刪除 LDAP 帳號。已連線的裝置要等重新連線才會被擋，見 [RADIUS 日常管理](../../radius/README.md#日常管理)。
5. **API 與其他服務**。核對代建 token，撤銷其他系統的工作階段、API 金鑰和 SSH 公鑰，輪替共用密碼。若對方知道 Admin 密碼也要更換。請在網頁改密碼並同步更新 `secrets/admin_password`，見[內建 Admin 帳號](README.md#內建-admin-帳號)。

### 目前沒有腳本

- 只移出群組時，一次結束所有主機的既有連線並追蹤離線主機至確認完成。
- 立即踢除所有已連線的 Wi-Fi 裝置。
- 跨服務盤點並撤銷所有金鑰、工作階段與共用憑證。

## 部分移除

先在 LDAP 移出相關群組。`--groups` 填 `access` 第一欄的名稱，多個用逗號分隔。例如 `example-team` 對應 Zabbix 使用者群組 `LDAP example-team`。

```sh
revoke preview remove example --groups example-team
revoke remove example --groups example-team
```

群組名稱只接受 ASCII 英數字、底線、點和連字號，逗號前後不可留空白。目標目錄沒有帳號時，沒有工作階段要清，工具直接回傳 0。若原本就不在指定群組，工具會提示並繼續同步。

工具同步並重讀所有變體。若任一變體仍在指定群組，請檢查是否有其他 LDAP 群組授予同一權限。若只剩 `Disabled` 或沒有群組，可能是 LDAP 連不上或已移出全部群組，請確認 LDAP 後重跑。以上情況均停止清除，保留帳號、token 和物件，回傳 1。同步本身可能已改變群組。要全面停權時，一般帳號用 `suspend`，超級管理者用[鎖定流程](#對象是超級管理者)。

通過檢查後，`remove` 會重新清點，撤銷本人及代建給超級管理者的 token（保留 `zbx-provision` 的 token），轉移物件並刪除帳號以清掉工作階段。排除清單維持原狀，下次登入依 LDAP 當下的授權重建。

## 重新授權

先確認 LDAP 群組正確。若只是要釋出排除清單空間，應先確認 LDAP 帳號已刪除或已移出所有授權群組。

```sh
revoke preview restore example
revoke restore example
```

本來就沒有停權時直接回傳 0。仍在排除清單時，工具會保留排除條件並重送群組比對設定，依停權流程切斷存取、重新清點並清除殘留帳號。**停權期間沒用過的舊工作階段，恢復授權後可能重新生效**，因此必須成功刪除殘留帳號並確認清乾淨，才會解除排除並重讀驗證。本人下次登入依當時的 LDAP 群組重建權限。個人設定、舊工作階段、cookie 和 token 都不會回來，已轉移的物件仍歸操作者。

## 失敗怎麼辦

以下適用於 `revoke`。鎖定流程失敗請依[對象是超級管理者](#對象是超級管理者)處理。

| 回傳碼 | 意義與處理 |
|---|---|
| 0 | 執行完成。停權後再用 `check example` 確認。 |
| 1 | 操作遭拒、鎖衝突、清除失敗或停權後有同名帳號待人工確認。依畫面上的步驟和已完成項目排查。登入失敗先核對密碼，避免連續失敗鎖帳號。 |
| 2 | 用法或確認條件不符。檢查帳號、`--groups`、`SYSLOG_HOST`，以及非互動執行的 `--yes`。 |
| 3 | `check 帳號` 顯示未完全停權。依帳號角色重跑停權或鎖定流程。 |
| 4 | 變更已完成，但有 syslog 未送達或指定了 `--no-syslog`。保存畫面列出的紀錄，檢查 TCP 埠和接收端，另行補登。 |

執行中斷時，已完成的變更會保留。先用 `check` 確認實際狀態。登出或釋放鎖失敗只會警告，原回傳碼不變。

- 刪除 token 失敗時回傳 1。若已確認所有變體只剩 `Disabled`，工具會保留帳號與代建關聯，排除問題後重跑同一指令。若未確認切斷存取，工具仍會嘗試轉移物件和刪除帳號。請依畫面列出的名稱與 ID 人工核對並刪除殘留的代建 token，刪帳號後重跑無法再依建立者追查。
- 轉移物件失敗時，工具仍會嘗試其他轉移與刪除帳號，最後回傳 1。
- 若 `user.delete` 被拒，查看 Zabbix 回報的原因及重讀群組後的存取狀態。無法確認切斷時，舊工作階段可能仍有效。移除動作或排程報表的收件人引用、轉交仍屬於對象的物件後，重跑同一指令。
- 若自訂 `search_filter` 遭拒，先記下原條件並確認移除後不會開放未授權的登入，再到 Zabbix 網頁的 LDAP 設定將該目錄的搜尋條件清空，儲存後重跑。

## 限制

- 部署前請確認 LDAP 的 `uid` 與群組中的 `memberUid` 大小寫一致。
- 帳號限 1 到 64 個 ASCII 英數字、點、底線和連字號，開頭須為英數字或底線。比對時去掉兩端空白並忽略大小寫。內建 Admin、guest、zbx-provision 和操作者一律拒絕處理。至少須保留一名啟用且能登入網頁的超級管理者。
- 一般撤權指令只處理名為 `LDAP` 的 LDAP 目錄。本機或其他目錄的同名帳號會保留，畫面列出名稱和是否為超級管理者。`suspend` 完成 LDAP 停權後回傳 1，請人工確認這些帳號。`remove` 與 `restore` 只警告。`check 帳號` 仍會列出所有同名帳號。
- 一般撤權指令的搜尋條件限空字串、預設值或本工具的排除格式，最多 255 字元。清單滿時先在 LDAP 處理完其他已停權者，再用 `restore` 釋出空間。重跑 setup 或例行同步不會解除排除。
