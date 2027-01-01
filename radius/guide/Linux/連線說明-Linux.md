# Linux

## 大綱

- [先把網卡位址交給管理者](#先把網卡位址交給管理者)
- [一鍵設定](#一鍵設定)
- [圖形介面設定](#圖形介面設定)
- [用指令設定](#用指令設定)
- [連不上](#連不上)

## 先把網卡位址交給管理者
1. 在這個資料夾開啟終端機。
2. 執行下面其中一個指令（英文或繁中）：
```sh
bash wifi-mac-linux.sh
```
```sh
bash wifi-mac-linux.sh --lang zh
```
3. 把畫面顯示的 `mac-<hostname>.txt` 交給管理者。

[登記裝置](../連線說明.md#登記裝置)完成後再做下面的設定。
## 一鍵設定
1. 在這個資料夾開啟終端機。
2. 不加 sudo 執行下面其中一個指令（英文或繁中）：
```sh
bash wifi-setup-linux.sh
```
```sh
bash wifi-setup-linux.sh --lang zh
```
3. 有多張無線網卡時輸入永久 MAC 已登記那張的編號。
4. 輸入 LDAP 帳號。
5. 輸入 LDAP 密碼。
6. 看腳本結尾的訊息：
   - 「已用 … 連上 `YOUR_SSID`」或「Connected to `YOUR_SSID` on …」：完成。
   - 其他訊息（還沒連上）：
     1. 修正畫面列出的原因。
     2. 重跑腳本。
## 圖形介面設定
一鍵設定無法使用時才用。

放 CA 憑證：
- 其他電腦：
  1. 打開檔案管理員。
  2. 按 Ctrl+H 顯示隱藏資料夾。
  3. 在家目錄建立 `.cert` 資料夾。
  4. 把這個資料夾的 `wifi-ca.pem` 複製到 `.cert`。
- 共用電腦或家目錄在 NAS 上：
  1. 做[用指令設定](#用指令設定)第 1 步。
  2. 做[用指令設定](#用指令設定)第 2 步。

設定 Wi-Fi：
1. 打開設定 → Wi-Fi。
2. 「已儲存的網路」有 `YOUR_SSID` 時按它的垃圾桶。
3. 點右上角 ⋮ 裡的「連線到隱藏的網路…」。
4. 在跳出的驗證視窗照下表填寫 CA certificate 以外的欄位（Network name 是 `YOUR_SSID`）。
5. CA certificate 選「從文件中選擇...」。
6. 按 Ctrl+L。
7. 輸入下表 CA certificate 欄的路徑。
8. 按 Enter 或「開啟」回到驗證視窗。
9. 按「連線」存檔。
10. 跳出密碼視窗或失敗訊息時按「取消」（不要刪掉網路）。
11. 點 `YOUR_SSID` 旁的齒輪。
12. 點「身分」分頁。
13. 「複製的 MAC 位址」選「永久」。
14. 按「套用」。
15. 連線到 `YOUR_SSID`。

顯示已連線就完成。

| 欄位 | 填 |
|---|---|
| Wi-Fi security | WPA & WPA2 企業版 |
| Authentication | 穿隧式 TLS |
| Anonymous identity | `anonymous` |
| 網域 | `radius.wifi.lan` |
| CA certificate | `~/.cert/wifi-ca.pem`（共用電腦或家目錄在 NAS 上：`/etc/ssl/wifi-radius-ca.pem`） |
| 不需要 CA 憑證 | 不要勾 |
| Inner authentication | PAP（預設是 MSCHAPv2，要改） |
| 使用者名稱 / 密碼 | LDAP 帳號 / 密碼 |

`anonymous` 是一開始在空中送出的外部身分。真正的帳號和密碼只在加密通道裡傳，不會明文出現；大家都填 `anonymous` 沒有問題。
連線時如果跳出「是否信任這個憑證」或「繼續連線」，代表你連到的可能不是實驗室的 Wi-Fi（管理員會檢查附近有沒有假的 Wi-Fi）：
1. 選「否」。
2. 告訴實驗室管理員。
## 用指令設定
1. 核對 `wifi-ca.pem` 的指紋是 `27:E0:7A:E9:71:22:F1:00:45:C4:54:95:EF:E4:61:7A:7E:ED:F1:45:3C:41:8A:38:D2:F0:CD:B3:BB:E7:F9:22`：
```sh
openssl x509 -noout -fingerprint -sha256 -in wifi-ca.pem
```
2. 把憑證放到系統資料夾：
```sh
sudo install -m 644 wifi-ca.pem /etc/ssl/wifi-radius-ca.pem
```
3. 建立連線（`YOUR_ACCOUNT` 換成 LDAP 帳號）：
```sh
nmcli connection add type wifi con-name lab-wifi ssid 'YOUR_SSID' wifi-sec.key-mgmt wpa-eap wifi-sec.proto rsn wifi-sec.pairwise ccmp wifi-sec.group ccmp 802-1x.eap ttls 802-1x.phase2-auth pap 802-1x.identity 'YOUR_ACCOUNT' 802-1x.anonymous-identity anonymous 802-1x.ca-cert /etc/ssl/wifi-radius-ca.pem 802-1x.domain-match radius.wifi.lan 802-1x.password-flags 1 802-11-wireless.cloned-mac-address permanent 802-11-wireless.hidden yes
```
4. 連線（會問 LDAP 密碼）：
```sh
nmcli --ask connection up lab-wifi
```
這是 WPA2-Enterprise AES 設定，網路未廣播也會連。
連線時如果跳出「是否信任這個憑證」或「繼續連線」，代表你連到的可能不是實驗室的 Wi-Fi（管理員會檢查附近有沒有假的 Wi-Fi）：
1. 選「否」。
2. 告訴實驗室管理員。
## 連不上
以下都試過還是不行時請找實驗室管理員。
- 確認裝置已登記。
- 一直要密碼：
  1. 確認「複製的 MAC 位址」是「永久」。
  2. 重新連線。
- 手動設定填錯：
  1. 在「已儲存的網路」按 `YOUR_SSID` 的垃圾桶。
  2. 從[圖形介面設定](#圖形介面設定)「設定 Wi-Fi」第 3 步重做。
