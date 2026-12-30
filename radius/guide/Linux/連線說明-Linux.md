# Linux

## 大綱

- [先把網卡位址交給管理者](#先把網卡位址交給管理者)
- [一鍵設定](#一鍵設定)
- [圖形介面設定](#圖形介面設定)
- [用指令設定](#用指令設定)
- [連不上](#連不上)

## 先把網卡位址交給管理者
1. 在這個資料夾開啟終端機。
2. 執行以下任一指令（第一個英文，第二個繁中）：
```sh
bash wifi-mac-linux.sh
```
```sh
bash wifi-mac-linux.sh --lang zh
```
3. 把畫面顯示位置的 `mac-<hostname>.txt` 交給管理者，等[登記裝置](../連線說明.md#登記裝置)完成。

## 一鍵設定
1. 在這個資料夾按右鍵 →「在終端機中開啟」。
2. 執行以下任一指令（第一個英文，第二個繁中），不要加 sudo：
```sh
bash wifi-setup-linux.sh
```
```sh
bash wifi-setup-linux.sh --lang zh
```
3. 有多張無線網卡時，輸入永久 MAC 已登記的那張的編號。
4. 輸入 LDAP 帳號和密碼。
5. 看腳本最後的訊息：
   - 「已用 … 連上 `YOUR_SSID`」：完成。
   - 「找不到 `YOUR_SSID`。設定已寫入，進入訊號範圍後會自動連線。」：完成，到訊號範圍內會自動連上。
   - 「已寫入 `YOUR_SSID` 的設定，但還沒連上」：照畫面列出的原因修正，或移到訊號範圍內，再重跑腳本。
   - 其他錯誤訊息：沒有完成，照訊息處理後重跑腳本。

## 圖形介面設定
1. 一鍵設定無法使用時才用：打開檔案管理員，按 Ctrl+H 顯示隱藏資料夾。
2. 在家目錄建立 `.cert` 資料夾，把這個資料夾的 `wifi-ca.pem` 複製進去。共用電腦、家目錄在 NAS 上，或清單看不到 `YOUR_SSID` 時，改用[用指令設定](#用指令設定)。
3. `YOUR_SSID` 旁已有齒輪時，先到「已儲存的網路」按 `YOUR_SSID` 的垃圾桶刪掉。
4. 設定 → Wi-Fi → 點「可見的網路」中的 `YOUR_SSID`。
5. 在「Wi-Fi 網路連線需要驗證」視窗照下表填，按「連線」存檔。GNOME 要先存檔，齒輪才會出現。

| 欄位 | 填 |
|---|---|
| Wi-Fi security | WPA & WPA2 企業版 |
| Authentication | 穿隧式 TLS |
| Anonymous identity | `anonymous` |
| 網域 | `radius.wifi.lan` |
| CA certificate | 選「從文件中選擇...」，按 Ctrl+L 輸入 `~/.cert/wifi-ca.pem`（放系統資料夾的選 `/etc/ssl/wifi-radius-ca.pem`） |
| 不需要 CA 憑證 | 不要勾 |
| Inner authentication | PAP（預設是 MSCHAPv2，要改） |
| 使用者名稱 / 密碼 | LDAP 帳號 / 密碼 |

`anonymous` 是連線一開始在空中送出的外部身分。真正的帳號和密碼只在加密通道裡傳，不會明文出現；大家都填 `anonymous` 沒有問題。
![在首次連線的驗證視窗填寫設定](images/01a-connect.png)

6. 第一次連線失敗或又跳出密碼視窗時，按「取消」，不要刪掉網路。
7. 回到 Wi-Fi 頁面，點 `YOUR_SSID` 旁的齒輪，開「身分」分頁。
8. 「複製的 MAC 位址」選「永久」，按「套用」。
9. 再點 `YOUR_SSID` 連線。

![點選 Wi-Fi 網路旁的齒輪](images/00-wifi-list.png) ![在身分分頁選擇永久 MAC 位址](images/02-identity.png)

## 用指令設定
1. 核對這個資料夾的 `wifi-ca.pem`，結果要是 `27:E0:7A:E9:71:22:F1:00:45:C4:54:95:EF:E4:61:7A:7E:ED:F1:45:3C:41:8A:38:D2:F0:CD:B3:BB:E7:F9:22`：
```sh
openssl x509 -noout -fingerprint -sha256 -in wifi-ca.pem
```
2. 把憑證放到系統資料夾：
```sh
sudo install -m 644 wifi-ca.pem /etc/ssl/wifi-radius-ca.pem
```
3. 建立連線（`YOUR_ACCOUNT` 換成 LDAP 帳號；未廣播的網路也會連）：
```sh
nmcli connection add type wifi con-name lab-wifi ssid 'YOUR_SSID' wifi-sec.key-mgmt wpa-eap 802-1x.eap ttls 802-1x.phase2-auth pap 802-1x.identity 'YOUR_ACCOUNT' 802-1x.anonymous-identity anonymous 802-1x.ca-cert /etc/ssl/wifi-radius-ca.pem 802-1x.domain-match radius.wifi.lan 802-1x.password-flags 1 802-11-wireless.cloned-mac-address permanent 802-11-wireless.hidden yes
```
4. 連線（會問密碼）：
```sh
nmcli --ask connection up lab-wifi
```

## 連不上

- 確認裝置已登記。
- 一直要密碼：先確認「複製的 MAC 位址」是「永久」，再重新連線。
- 設定填錯：一鍵設定的直接重跑腳本；手動設定的到「已儲存的網路」按 `YOUR_SSID` 的垃圾桶刪掉重設。
- 還是不行：找實驗室管理員。
