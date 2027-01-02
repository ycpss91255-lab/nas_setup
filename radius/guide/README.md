# 連實驗室 Wi-Fi

## 大綱

- [登記裝置](#登記裝置)
- [連線](#連線)
- [Windows](#windows)
  - [一鍵設定](#windows一鍵設定)
  - [手動設定](#windows手動設定)
  - [疑難雜症](#windows疑難雜症)
- [Linux](#linux)
  - [一鍵設定](#linux一鍵設定)
  - [手動設定](#linux手動設定)
  - [疑難雜症](#linux疑難雜症)
- [macOS](#macos)
  - [一鍵設定](#macos一鍵設定)
  - [疑難雜症](#macos疑難雜症)
- [Android](#android)
  - [手動設定](#android手動設定)
  - [疑難雜症](#android疑難雜症)
- [iPhone](#iphone)
  - [手動設定](#iphone手動設定)
  - [疑難雜症](#iphone疑難雜症)

## 登記裝置

先登記，管理員開通後才連得上。每台裝置都要做一次。

需要的檔案和這份說明在同一個資料夾，從管理員寄的連結下載。

1. 照下面自己系統的步驟，查出網卡位址 (MAC)。
2. 把網卡位址、實驗室帳號和裝置名稱交給管理員。
3. 等管理員通知開通，再做[連線](#連線)。

### 查 Windows 的網卡位址

檔案在 `Windows` 資料夾。下載資料夾會拿到 ZIP 壓縮檔，先解壓縮整個資料夾，再打開解壓縮後的 `Windows` 資料夾；不要在壓縮檔裡直接點。

1. 點兩下 `wifi-windows.cmd`。
2. 輸入 `1`，也就是「查網卡位址 (Show the network adapter address)」。
3. 畫面會顯示檔案 `mac-<hostname>.txt` 的位置，把這個檔案交給管理員。

### 查 Linux 的網卡位址

檔案在 `Linux` 資料夾。

1. 在 `Linux` 資料夾開啟終端機。
2. 執行下面的指令：

```sh
bash wifi-mac-linux.sh
```

3. 把畫面顯示的 `mac-<hostname>.txt` 交給管理員。

### 查 macOS 的網卡位址

檔案在 `macOS與iPhone` 資料夾。

1. 點兩下 `wifi-mac-macos.command`。
2. 畫面會顯示檔案 `mac-<hostname>.txt` 的位置。
3. 把這個檔案交給管理員。

點兩下被系統擋下時，在 `macOS與iPhone` 資料夾開啟終端機，執行下面指令。

```sh
bash wifi-mac-macos.command
```

### 查 Android 的網卡位址

1. 打開設定 (Settings) → 關於手機 (About phone)。
2. 抄下「裝置的 Wi-Fi MAC 位址 (Device Wi-Fi MAC address)」（舊版是「Wi-Fi MAC 位址 (Wi-Fi MAC address)」）。
3. 把位址交給管理員。

要交的是裝置本身的位址，不是「隨機化 MAC 位址 (Randomized MAC address)」。

### 查 iPhone 的網卡位址

1. 開啟「設定 (Settings)」。
2. 點「一般 (General)」。
3. 點「關於本機 (About)」。
4. 抄下「Wi-Fi 位址 (Wi-Fi Address)」。
5. 把位址交給管理員。

要交的是「關於本機 (About)」裡的位址，不是 Wi-Fi 頁面裡各個網路的「專用 Wi-Fi 位址 (Private Wi-Fi Address)」。

## 連線

照自己系統的章節設定：[Windows](#windows)、[Linux](#linux)、[macOS](#macos)、[Android](#android)、[iPhone / iPad](#iphone)。會用到：

| 欄位 | 填什麼 | 舉例 |
|---|---|---|
| Wi-Fi 名稱 | 固定 | `YOUR_SSID` |
| 帳號 (user) | 你的實驗室帳號 | `xiaoming.wang` |
| 密碼 (password) | 你的實驗室密碼 | `MyPass-2027` |

設定好之後，連線時又跳出憑證警告，選「否 (No)」，找管理員。

## Windows

適用 Windows 11。檔案都在 `Windows` 資料夾。下載資料夾會拿到 ZIP 壓縮檔，先解壓縮整個資料夾，再打開解壓縮後的 `Windows` 資料夾；不要在壓縮檔裡直接點。

### Windows一鍵設定

1. 點兩下 `wifi-windows.cmd`。
2. 輸入 `2`，也就是「設定 Wi-Fi (Set up Wi-Fi)」。
3. 跳出憑證警告時，指紋 (sha1) 是 `48C70EE90812DD1D78C63A028F5FA4D08ED3FE3C` 才選「是 (Yes)」。
4. 輸入實驗室帳號和密碼。

### Windows手動設定

一鍵設定失敗才用。

#### 安裝憑證

1. 點兩下 `wifi-ca.crt`。
2. 點「安裝憑證 (Install Certificate)」。
3. 選「目前使用者 (Current User)」。
4. 點「下一步 (Next)」。
5. 選「將所有憑證放入以下的存放區 (Place all certificates in the following store)」。
6. 點「瀏覽 (Browse)」。
7. 選「受信任的根憑證授權單位 (Trusted Root Certification Authorities)」。
8. 點「確定 (OK)」。
9. 點「下一步 (Next)」。
10. 點「完成 (Finish)」。
11. 跳出憑證警告時，指紋 (sha1) 是 `48C70EE90812DD1D78C63A028F5FA4D08ED3FE3C` 才選「是 (Yes)」。

#### 新增網路

1. 開啟「設定 (Settings)」。
2. 點「網路和網際網路 (Network & internet)」。
3. 點「Wi-Fi」。
4. 點「管理已知的網路 (Manage known networks)」。
5. 點「新增網路 (Add network)」。
6. 照下表填寫。
7. 勾選「即使此網路未廣播，還是進行連線 (Connect even if this network is not broadcasting)」。
8. 點「儲存 (Save)」。

| 欄位 | 填 |
|---|---|
| 網路名稱 (Network name) | `YOUR_SSID` |
| 安全性類型 (Security type) | WPA2-Enterprise AES |
| EAP 方法 (EAP method) | EAP-TTLS |
| 驗證方法 (Authentication method) | 未加密的密碼 (PAP) (Unencrypted password (PAP)) |
| 私人識別碼 (Identity privacy) | `anonymous` |
| 伺服器網域 (Trusted servers) | `radius.wifi.lan` |
| 受信任的伺服器憑證指紋 (Trusted certificate thumbprints) | `48C70EE90812DD1D78C63A028F5FA4D08ED3FE3C` |

#### 開始連線

1. 從 Wi-Fi 清單點 `YOUR_SSID`。
2. 輸入實驗室帳號和密碼。

### Windows疑難雜症

- 確認裝置已登記。
- 確認「管理已知的網路 (Manage known networks)」裡 `YOUR_SSID` 的「隨機硬體位址 (Random hardware addresses)」是「關閉 (Off)」。
- 一直要密碼：在「管理已知的網路 (Manage known networks)」按「忘記 (Forget)」，重做一次。
- 還是不行：找實驗室管理員。

## Linux

檔案都在 `Linux` 資料夾。

### Linux一鍵設定

1. 在 `Linux` 資料夾開啟終端機。
2. 不加 sudo 執行下面的指令：

```sh
bash wifi-setup-linux.sh
```

3. 輸入實驗室帳號。
4. 輸入實驗室密碼。
5. 看腳本結尾的訊息：
   - 「已用 … 連上 `YOUR_SSID` (Connected to `YOUR_SSID` on …)」：完成。
   - 其他訊息（還沒連上）：
     1. 修正畫面列出的原因。
     2. 重跑腳本。

### Linux手動設定

一鍵設定無法使用時才用。

放 CA 憑證：

1. 打開檔案管理員。
2. 按 Ctrl+H 顯示隱藏資料夾。
3. 在家目錄建立 `.cert` 資料夾。
4. 把 `wifi-ca.pem` 複製到 `.cert`。

設定 Wi-Fi：

1. 打開設定 (Settings) → Wi-Fi。
2. 點右上角 ⋮ 裡的「連線到隱藏的網路… (Connect to Hidden Network…)」。
3. 照下表填寫 CA 憑證 (CA certificate) 以外的欄位。
4. 「CA 憑證 (CA certificate)」選「從文件中選擇... (Select from file…)」。
5. 按 Ctrl+L。
6. 輸入 `~/.cert/wifi-ca.pem`。
7. 按「開啟 (Open)」。
8. 按「連線 (Connect)」。

顯示已連線就完成。

| 欄位 | 填 |
|---|---|
| 網路名稱 (Network name) | `YOUR_SSID` |
| Wi-Fi 安全性 (Wi-Fi security) | WPA & WPA2 企業版 (WPA & WPA2 Enterprise) |
| 驗證 (Authentication) | 穿隧式 TLS (Tunneled TLS) |
| 匿名識別 (Anonymous identity) | `anonymous` |
| 網域 (Domain) | `radius.wifi.lan` |
| CA 憑證 (CA certificate) | `~/.cert/wifi-ca.pem` |
| 不需要 CA 憑證 (No CA certificate is required) | 不要勾 |
| 內部驗證 (Inner authentication) | PAP（預設是 MSCHAPv2，要改） |
| 使用者名稱 (Username) | 實驗室帳號 |
| 密碼 (Password) | 實驗室密碼 |

連線時如果跳出詢問憑證的視窗：

1. 選「否 (No)」。
2. 告訴實驗室管理員。

### Linux疑難雜症

以下都試過還是不行時請找實驗室管理員。

- 確認裝置已登記。
- 一直要密碼：
  1. 點 `YOUR_SSID` 旁的齒輪。
  2. 點「身分 (Identity)」分頁。
  3. 「複製的 MAC 位址 (Cloned Address)」選「永久 (Permanent)」。
  4. 按「套用 (Apply)」。
  5. 重新連線。
- 手動設定填錯：
  1. 刪掉 `YOUR_SSID` 這個網路。
  2. 從「手動設定」的「設定 Wi-Fi」重做。

## macOS

需要 macOS 13 以上。檔案都在 `macOS與iPhone` 資料夾。

### macOS一鍵設定

憑證和連線設定都在描述檔裡，所以沒有手動設定。

1. 下載 `YOUR_SSID.mobileconfig`。
2. 點兩下 `YOUR_SSID.mobileconfig`。
3. 打開「系統設定 (System Settings)」。
4. 點「一般 (General)」（macOS 13、14 改點「隱私權與安全性 (Privacy & Security)」）。
5. 點「裝置管理 (Device Management)」（macOS 13、14 改點「描述檔 (Profiles)」）。
6. 點兩下剛下載的描述檔。
7. 點「安裝 (Install)」。
8. 輸入實驗室帳號和密碼。

出現隱私警告是正常的。

安裝描述檔之後，連線時若又跳出視窗，要你信任或驗證憑證，選「取消 (Cancel)」，找管理員。

### macOS疑難雜症

- 確認裝置已登記。
- 確認 `YOUR_SSID` 的「專用 Wi-Fi 位址 (Private Wi-Fi Address)」是「關閉 (Off)」（macOS 15 以上）。
- 一直要密碼：刪掉描述檔再重新安裝。
  - macOS 13、14：系統設定 (System Settings) → 隱私權與安全性 (Privacy & Security) → 描述檔 (Profiles)。
  - macOS 15 以上：系統設定 (System Settings) → 一般 (General) → 裝置管理 (Device Management)。
- 還是不行：找實驗室管理員。

## Android

檔案在 `Android` 資料夾。各廠牌的選單名稱可能不同。

### Android手動設定

1. 下載 [Android/wifi-ca.crt](Android/wifi-ca.crt) 到手機。
2. 安裝實驗室憑證。
   1. 打開設定 (Settings)。
   2. 搜尋「憑證 (certificate)」。
   3. 點「安裝憑證 (Install a certificate)」。
   4. 選「Wi-Fi 憑證 (Wi-Fi certificate)」。
   5. 選 `wifi-ca.crt`。
   6. 輸入憑證名稱，例如「實驗室 Wi-Fi」。
   7. 點「確定 (OK)」。
3. 打開設定 (Settings) → 網路與網際網路 (Network & internet)。
4. 點「網際網路 (Internet)」。
5. 點「新增網路 (Add network)」。
6. 在「網路名稱 (Network name)」填入 `YOUR_SSID`。
7. 照下表填寫「安全性 (Security)」到「密碼 (Password)」的欄位。
8. 展開「進階選項 (Advanced options)」。
9. 「隱藏的網路 (Hidden network)」選「是 (Yes)」。
10. 「隱私 (Privacy)」選「使用裝置 MAC (Use device MAC)」。
11. 點「儲存 (Save)」。
12. 連線到 `YOUR_SSID`。

| 欄位 | 填 |
|---|---|
| 網路名稱 (Network name) | `YOUR_SSID` |
| 安全性 (Security) | WPA2-Enterprise |
| EAP 方法 (EAP method) | TTLS |
| 階段 2 驗證 (Phase 2 authentication) | PAP |
| CA 憑證 (CA certificate) | 剛才安裝的那張 |
| 網域 (Domain) | `radius.wifi.lan` |
| 身分 (Identity) | 實驗室帳號 |
| 匿名身分 (Anonymous identity) | `anonymous` |
| 密碼 (Password) | 實驗室密碼 |
| 線上憑證狀態 (Online Certificate Status) | 維持預設 |
| 隱藏的網路 (Hidden network) | 是 (Yes) |
| 隱私 (Privacy) | 使用裝置 MAC (Use device MAC) |

裝好憑證之後，連線時若又跳出「這是受信任的網路嗎？ (Is this network trusted?)」，選「否，不要連線 (No, don't connect)」，找管理員。

### Android疑難雜症

- 確認裝置已登記、「隱私 (Privacy)」是「使用裝置 MAC (Use device MAC)」。
- 一直要密碼：
  1. 長按這個網路。
  2. 點「清除 (Forget)」。
  3. 從「手動設定」第 5 步開始重做。
- 還是不行：找實驗室管理員。

## iPhone

適用 iPhone 和 iPad，需要 iOS / iPadOS 16 以上。檔案在 `macOS與iPhone` 資料夾。

### iPhone手動設定

1. 用 Safari 下載 `YOUR_SSID.mobileconfig`。
2. 跳出詢問時點「允許 (Allow)」。
3. 打開「設定 (Settings)」。
4. 點「已下載描述檔 (Profile Downloaded)」。
5. 點「安裝 (Install)」。
6. 輸入實驗室帳號和密碼。

- 沒有跳出詢問：到「檔案 (Files)」的「下載項目 (Downloads)」點 `YOUR_SSID.mobileconfig`。
- 要求輸入裝置密碼：輸入手機的解鎖密碼，不是實驗室密碼。
- 沒看到「已下載描述檔 (Profile Downloaded)」：下載超過 8 分鐘沒安裝會自動刪除，從第 1 步重做。

出現隱私警告是正常的。

安裝描述檔之後，連線時若又跳出視窗，要你信任或驗證憑證，選「取消 (Cancel)」，找管理員。

### iPhone疑難雜症

- 確認裝置已登記。
- 確認 `YOUR_SSID` 的「專用 Wi-Fi 位址 (Private Wi-Fi Address)」是「關閉 (Off)」。
- 一直要密碼：在「VPN 與裝置管理 (VPN & Device Management)」刪掉描述檔，重做一次。
- 還是不行：找實驗室管理員。
