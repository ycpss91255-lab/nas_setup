# 連實驗室 Wi-Fi

## 大綱

- [登記裝置](#登記裝置)
- [連線](#連線)
- [Windows](#windows)
- [macOS](#macos)
- [iPhone](#iphone)
- [Android](#android)
- [Linux](#linux)

## 登記裝置

先登記，管理員開通後才連得上。每台裝置都要做一次。

1. 照自己系統的「先把網卡位址交給管理者」查出網卡位址（MAC）：[Windows](#windows)、[macOS](#macos)、[iPhone / iPad](#iphone)、[Android](#android)、[Linux](#linux)。
2. 把網卡位址、實驗室帳號和裝置名稱交給管理員。
3. 等管理員通知開通，再做下面的「連線」。

有多張無線網卡時，只登記之後要用來連 Wi-Fi 的那張：

- 腳本會列出每張是內建或外接、有沒有連線，查得到時附型號，要登記的那張後面標「用這張(Use this one)」。
- 沒有標時，自己選一張，把那張的名稱一起告訴管理員。

## 連線

照自己系統的說明繼續設定。會用到：

| 欄位 | 填什麼 | 舉例 |
|---|---|---|
| Wi-Fi 名稱 | 固定 | `YOUR_SSID` |
| 帳號(user) | 你的實驗室帳號，和登入 NAS 同一組 | `xiaoming.wang` |
| 密碼(password) | 你的實驗室密碼，和登入 NAS 同一組 | `MyPass-2027` |

設定好之後，連線時又跳出憑證警告或有其他問題，選「否(No)」，找管理員。

## Windows

適用 Windows 11。檔案都在 `Windows` 資料夾。

### 先把網卡位址交給管理者

1. 點兩下 `wifi-windows.cmd`。
2. 輸入 `1`，也就是「查網卡位址(Show the network adapter address)」。
3. 畫面會顯示檔案 `mac-<hostname>.txt` 的位置，把這個檔案交給管理者。

[登記裝置](#登記裝置)完成後再連線。

### 一鍵設定

1. 點兩下 `wifi-windows.cmd`。
2. 輸入 `2`，也就是「設定 Wi-Fi(Set up Wi-Fi)」。
3. 跳出憑證警告時，指紋(sha1)是 `48C70EE90812DD1D78C63A028F5FA4D08ED3FE3C` 才選「是(Yes)」。
4. 輸入實驗室帳號和密碼。

### 圖形介面設定

一鍵設定失敗才用。

#### 安裝憑證

1. 點兩下 `wifi-ca.crt`。
2. 點「安裝憑證(Install Certificate)」。
3. 選「目前使用者(Current User)」。
4. 選「將所有憑證放入以下的存放區(Place all certificates in the following store)」。
5. 點「瀏覽(Browse)」。
6. 選「受信任的根憑證授權單位(Trusted Root Certification Authorities)」。
7. 點「完成(Finish)」。
8. 跳出憑證警告時，指紋(sha1)是 `48C70EE90812DD1D78C63A028F5FA4D08ED3FE3C` 才選「是(Yes)」。

#### 新增網路

1. 開啟「設定(Settings)」。
2. 點「網路和網際網路(Network & internet)」。
3. 點「Wi-Fi」。
4. 點「管理已知的網路(Manage known networks)」。
5. 點「新增網路(Add network)」。
6. 照下表填寫。
7. 勾選「即使此網路未廣播，還是進行連線(Connect even if this network is not broadcasting)」。
8. 點「儲存(Save)」。

| 欄位 | 填 |
|---|---|
| 網路名稱(Network name) | `YOUR_SSID` |
| 安全性類型(Security type) | WPA2-Enterprise AES |
| EAP 方法(EAP method) | EAP-TTLS |
| 驗證方法(Authentication method) | 未加密的密碼（PAP）(Unencrypted password (PAP)) |
| 私人識別碼(Identity privacy) | `anonymous` |
| 伺服器網域(Trusted servers) | `radius.wifi.lan` |
| 受信任的伺服器憑證指紋(Trusted certificate thumbprints) | `48C70EE90812DD1D78C63A028F5FA4D08ED3FE3C` |

#### 關閉隨機硬體位址

1. 照「新增網路」第 1 到 4 步，開啟「管理已知的網路(Manage known networks)」。
2. 點 `YOUR_SSID`。
3. 「隨機硬體位址(Random hardware addresses)」選「關閉(Off)」。

#### 開始連線

1. 從 Wi-Fi 清單點 `YOUR_SSID`。
2. 輸入實驗室帳號和密碼。

### 用指令設定

1. 在 `Windows` 資料夾空白處按右鍵。
2. 點「在終端機中開啟(Open in Terminal)」。
3. 執行下面的指令，取代圖形介面設定的「安裝憑證」。

```powershell
certutil -user -addstore Root wifi-ca.crt
```

### 連不上

- 確認裝置已登記、隨機硬體位址已關。
- 一直要密碼：在「管理已知的網路(Manage known networks)」按「忘記(Forget)」，重做一次。
- 還是不行：找實驗室管理員。

## macOS

需要 macOS 13 以上。檔案都在 `macOS與iPhone` 資料夾。

### 先把網卡位址交給管理者

1. 點兩下 `wifi-mac-macos.command`。
2. 畫面會顯示檔案 `mac-<hostname>.txt` 的位置。
3. 把這個檔案交給管理者。

點兩下被系統擋下時，在 `macOS與iPhone` 資料夾開啟終端機，執行下面指令。

```sh
bash wifi-mac-macos.command
```

[登記裝置](#登記裝置)完成後再連線。

### 一鍵設定

1. 打開 `YOUR_SSID.mobileconfig`。
2. 開啟「系統設定(System Settings)」。
3. 點「一般(General)」（macOS 13、14 改點「隱私權與安全性(Privacy & Security)」）。
4. 點「裝置管理(Device Management)」（macOS 13、14 改點「描述檔(Profiles)」）。
5. 點兩下描述檔。
6. 確認內容只有 Wi-Fi 和憑證 `Wi-Fi RADIUS CA`。
7. 點「安裝(Install)」。
8. 跳出提示時輸入實驗室帳號和密碼。

出現隱私警告是正常的。

安裝描述檔之後，連線時若又跳出視窗，要你信任或驗證憑證，選「取消(Cancel)」，找管理員。

### 連不上

- 確認裝置已登記。
- 確認 `YOUR_SSID` 的「專用 Wi-Fi 位址(Private Wi-Fi Address)」是「關閉(Off)」（macOS 15 以上）。
- 一直要密碼：刪掉描述檔再重新安裝。
  - macOS 13、14：系統設定(System Settings) → 隱私權與安全性(Privacy & Security) → 描述檔(Profiles)。
  - macOS 15 以上：系統設定(System Settings) → 一般(General) → 裝置管理(Device Management)。
- 還是不行：找實驗室管理員。

## iPhone

適用 iPhone 和 iPad，需要 iOS / iPadOS 16 以上。檔案在 `macOS與iPhone` 資料夾。

### 先把網卡位址交給管理者

1. 開啟「設定(Settings)」。
2. 點「一般(General)」。
3. 點「關於本機(About)」。
4. 抄下「Wi-Fi 位址(Wi-Fi Address)」。
5. 把位址交給管理者。

要交的是「關於本機(About)」裡的位址，不是 Wi-Fi 頁面裡各個網路的「專用 Wi-Fi 位址(Private Wi-Fi Address)」。

[登記裝置](#登記裝置)完成後再連線。

### 一鍵設定

1. 用 AirDrop 或「檔案(Files)」App 把 `YOUR_SSID.mobileconfig` 傳到手機。
2. 打開 `YOUR_SSID.mobileconfig`。
3. 開啟「設定(Settings)」。
4. 點「一般(General)」。
5. 點「VPN 與裝置管理(VPN & Device Management)」。
6. 點描述檔。
7. 確認內容只有 Wi-Fi 和憑證 `Wi-Fi RADIUS CA`。
8. 點「安裝(Install)」。
9. 跳出提示時輸入實驗室帳號和密碼。

出現隱私警告是正常的。

安裝描述檔之後，連線時若又跳出視窗，要你信任或驗證憑證，選「取消(Cancel)」，找管理員。

### 連不上

- 確認裝置已登記。
- 確認 `YOUR_SSID` 的「專用 Wi-Fi 位址(Private Wi-Fi Address)」是「關閉(Off)」。
- 一直要密碼：在「VPN 與裝置管理(VPN & Device Management)」刪掉描述檔，重做一次。
- 還是不行：找實驗室管理員。

## Android

檔案在 `Android` 資料夾。各廠牌的選單名稱可能不同。

### 先把網卡位址交給管理者

1. 打開設定(Settings) → 關於手機(About phone)。
2. 抄下「裝置的 Wi-Fi MAC 位址(Device Wi-Fi MAC address)」（舊版是「Wi-Fi MAC 位址(Wi-Fi MAC address)」）。
3. 把位址交給管理者。

要交的是裝置本身的位址，不是「隨機化 MAC 位址(Randomized MAC address)」。

[登記裝置](#登記裝置)完成後再連線。

### 圖形介面設定

1. 把 `wifi-ca.pem` 存到手機。
2. 安裝實驗室憑證。
   1. 打開設定(Settings)。
   2. 搜尋「憑證(certificate)」。
   3. 點「安裝憑證(Install a certificate)」。
   4. 選「Wi-Fi 憑證(Wi-Fi certificate)」。
   5. 選 `wifi-ca.pem`。
   6. 輸入憑證名稱，例如「實驗室 Wi-Fi」。
   7. 點「確定(OK)」。
   - 選不到檔案時，把檔名改成「wifi-ca.crt」。
3. 打開設定(Settings) → 網路與網際網路(Network & internet)。
4. 點「網際網路(Internet)」。
5. 點「新增網路(Add network)」。
6. 在「網路名稱(Network name)」填入 `YOUR_SSID`。
7. 照下表填寫「安全性(Security)」到「密碼(Password)」的欄位。
8. 展開「進階選項(Advanced options)」。
9. 「隱藏的網路(Hidden network)」選「是(Yes)」。
10. 「隱私(Privacy)」選「使用裝置 MAC(Use device MAC)」。
11. 點「儲存(Save)」。
12. 連線到 `YOUR_SSID`。

| 欄位 | 填 |
|---|---|
| 網路名稱(Network name) | `YOUR_SSID` |
| 安全性(Security) | WPA2-Enterprise（選有 WPA2 和 Enterprise 的那一項） |
| EAP 方法(EAP method) | TTLS |
| 階段 2 驗證(Phase 2 authentication) | PAP |
| CA 憑證(CA certificate) | 剛才安裝的那張 |
| 網域(Domain) | `radius.wifi.lan` |
| 身分(Identity) | 實驗室帳號 |
| 匿名身分(Anonymous identity) | `anonymous` |
| 密碼(Password) | 實驗室密碼 |
| 線上憑證狀態(Online Certificate Status) | 維持預設 |
| 隱藏的網路(Hidden network) | 是(Yes) |
| 隱私(Privacy) | 使用裝置 MAC(Use device MAC) |

裝好憑證之後，連線時若又跳出「這是受信任的網路嗎？(Is this network trusted?)」，選「否，不要連線(No, don't connect)」，找管理員。

### 連不上

- 確認裝置已登記、「隱私(Privacy)」是「使用裝置 MAC(Use device MAC)」。
- 一直要密碼：
  1. 長按這個網路。
  2. 點「清除(Forget)」。
  3. 從「圖形介面設定」第 5 步開始重做。
- 還是不行：找實驗室管理員。

## Linux

檔案都在 `Linux` 資料夾。

### 先把網卡位址交給管理者

1. 在 `Linux` 資料夾開啟終端機。
2. 執行下面的指令：

```sh
bash wifi-mac-linux.sh
```

3. 把畫面顯示的 `mac-<hostname>.txt` 交給管理者。

[登記裝置](#登記裝置)完成後再做下面的設定。

### 一鍵設定

1. 在 `Linux` 資料夾開啟終端機。
2. 不加 sudo 執行下面的指令：

```sh
bash wifi-setup-linux.sh
```

3. 有多張無線網卡時輸入永久 MAC 已登記那張的編號。
4. 輸入實驗室帳號。
5. 輸入實驗室密碼。
6. 看腳本結尾的訊息：
   - 「已用 … 連上 `YOUR_SSID`(Connected to `YOUR_SSID` on …)」：完成。
   - 其他訊息（還沒連上）：
     1. 修正畫面列出的原因。
     2. 重跑腳本。

### 圖形介面設定

一鍵設定無法使用時才用。

放 CA 憑證：

1. 打開檔案管理員。
2. 按 Ctrl+H 顯示隱藏資料夾。
3. 在家目錄建立 `.cert` 資料夾。
4. 把 `wifi-ca.pem` 複製到 `.cert`。

設定 Wi-Fi：

1. 打開設定(Settings) → Wi-Fi。
2. 點右上角 ⋮ 裡的「連線到隱藏的網路…(Connect to Hidden Network…)」。
3. 照下表填寫 CA 憑證(CA certificate) 以外的欄位。
4. 「CA 憑證(CA certificate)」選「從文件中選擇...(Select from file…)」。
5. 按 Ctrl+L。
6. 輸入 `~/.cert/wifi-ca.pem`。
7. 按「開啟(Open)」。
8. 按「連線(Connect)」。
9. 跳出密碼視窗或失敗訊息時按「取消(Cancel)」（不要刪掉網路）。
10. 點 `YOUR_SSID` 旁的齒輪。
11. 點「身分(Identity)」分頁。
12. 「複製的 MAC 位址(Cloned Address)」選「永久(Permanent)」。
13. 按「套用(Apply)」。
14. 連線到 `YOUR_SSID`。

顯示已連線就完成。

| 欄位 | 填 |
|---|---|
| 網路名稱(Network name) | `YOUR_SSID` |
| Wi-Fi 安全性(Wi-Fi security) | WPA & WPA2 企業版(WPA & WPA2 Enterprise) |
| 驗證(Authentication) | 穿隧式 TLS(Tunneled TLS) |
| 匿名識別(Anonymous identity) | `anonymous` |
| 網域(Domain) | `radius.wifi.lan` |
| CA 憑證(CA certificate) | `~/.cert/wifi-ca.pem` |
| 不需要 CA 憑證(No CA certificate is required) | 不要勾 |
| 內部驗證(Inner authentication) | PAP（預設是 MSCHAPv2，要改） |
| 使用者名稱(Username) | 實驗室帳號 |
| 密碼(Password) | 實驗室密碼 |

連線時如果跳出視窗，問要不要信任憑證或繼續連線：

1. 選「否(No)」。
2. 告訴實驗室管理員。

### 用指令設定

1. 核對 `wifi-ca.pem` 的指紋是 `27:E0:7A:E9:71:22:F1:00:45:C4:54:95:EF:E4:61:7A:7E:ED:F1:45:3C:41:8A:38:D2:F0:CD:B3:BB:E7:F9:22`：

```sh
openssl x509 -noout -fingerprint -sha256 -in wifi-ca.pem
```

2. 把憑證放到系統資料夾：

```sh
sudo install -m 644 wifi-ca.pem /etc/ssl/wifi-radius-ca.pem
```

3. 建立連線（`YOUR_ACCOUNT` 換成實驗室帳號）：

```sh
nmcli connection add type wifi con-name lab-wifi ssid 'YOUR_SSID' wifi-sec.key-mgmt wpa-eap wifi-sec.proto rsn wifi-sec.pairwise ccmp wifi-sec.group ccmp 802-1x.eap ttls 802-1x.phase2-auth pap 802-1x.identity 'YOUR_ACCOUNT' 802-1x.anonymous-identity anonymous 802-1x.ca-cert /etc/ssl/wifi-radius-ca.pem 802-1x.domain-match radius.wifi.lan 802-1x.password-flags 1 802-11-wireless.cloned-mac-address permanent 802-11-wireless.hidden yes
```

4. 連線（會問實驗室密碼）：

```sh
nmcli --ask connection up lab-wifi
```

這是 WPA2-Enterprise AES 設定，網路未廣播也會連。

連線時如果跳出視窗，問要不要信任憑證或繼續連線：

1. 選「否(No)」。
2. 告訴實驗室管理員。

### 連不上

以下都試過還是不行時請找實驗室管理員。

- 確認裝置已登記。
- 一直要密碼：
  1. 確認「複製的 MAC 位址(Cloned Address)」是「永久(Permanent)」。
  2. 重新連線。
- 手動設定填錯：
  1. 刪掉 `YOUR_SSID` 這個網路。
  2. 從「圖形介面設定」的「設定 Wi-Fi」重做。
