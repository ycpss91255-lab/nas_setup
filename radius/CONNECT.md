# 用自己的帳號連 Wi-Fi

> **狀態**:還沒啟用。管理員通知後才能照這份說明連線。
> 步驟依各系統的官方文件整理，**手機和電腦都還沒有實機測過**。畫面文字可能因版本不同而有差異。

## 目錄

- [先看這裡：一定要驗證憑證](#先看這裡一定要驗證憑證)
- [要準備的東西](#要準備的東西)
- [Android](#android)
- [iPhone / iPad](#iphone--ipad)
- [Windows](#windows)
- [macOS](#macos)
- [Linux](#linux)
  - [圖形介面](#圖形介面)
  - [指令(nmcli)](#指令nmcli)
- [連不上時](#連不上時)
- [驗證到什麼程度](#驗證到什麼程度)
- [給管理員:Apple 描述檔的內容](#給管理員apple-描述檔的內容)
- [資料來源](#資料來源)

## 先看這裡：一定要驗證憑證

Wi-Fi 和登入機器用的是**同一組密碼**。

別人可以架一個同名的假 Wi-Fi。裝置不驗證憑證，就會把密碼交給它。

所以每台裝置都要做兩件事:

1. 安裝 CA 憑證 `ca.pem`。
2. 指定伺服器名稱 `radius.wifi.lan`。

| 看到這個 | 怎麼做 |
|---|---|
| 「不驗證憑證」、「不需要 CA 憑證」 | **不要選** |
| 「首次使用時信任」(Trust on First Use) | **不要選** |
| 跳出視窗問要不要信任某張憑證 | **按取消**,找管理員 |

## 要準備的東西

向管理員拿:

| 項目 | 內容 |
|---|---|
| Wi-Fi 名稱(SSID) | 管理員告訴你 |
| CA 憑證 | `ca.pem`。Apple 裝置改拿描述檔(`.mobileconfig`) |
| 伺服器名稱 | `radius.wifi.lan`(管理員有改名的話，以管理員說的為準) |

檔案要直接向管理員拿，不要用來路不明的連結下載。

所有系統的設定都一樣:

| 項目 | 值 |
|---|---|
| 安全性 | WPA2-Enterprise(或 WPA2/WPA3-Enterprise) |
| EAP 方法 | TTLS |
| 內部(第二階段)驗證 | PAP |
| 帳號 | 自己的 LDAP 帳號，**大小寫要一樣，前後不能有空格** |
| 匿名身分 | `anonymous`。不填的話，附近的人收得到你的帳號 |

## Android

**未實測。**

1. 把 `ca.pem` 存到手機。
2. 安裝憑證：設定 → 安全性和隱私權 → 其他安全性設定 → 加密和憑證 → 安裝憑證 → **Wi-Fi 憑證**,選 `ca.pem`,取個名字。
   - 不要選「CA 憑證」那一項，那是給網頁和 App 用的。
   - 手機沒有螢幕鎖的話，會要求先設定。
   - 選不到檔案時，把檔名改成 `ca.crt` 再試。
3. 設定 → 網路和網際網路 → 網際網路 → 新增網路(或直接點那個 Wi-Fi)。
4. 填這些欄位:

   | 欄位 | 值 |
   |---|---|
   | EAP 方法 | TTLS |
   | 階段 2 驗證 | PAP |
   | CA 憑證 | 選剛才安裝的那張 |
   | 網域 | `radius.wifi.lan` |
   | 身分 | 自己的帳號 |
   | 匿名身分 | `anonymous` |
   | 密碼 | 自己的密碼 |

5. 儲存，連線。

各廠牌的選單位置不同，可以在設定裡搜尋「憑證」。

## iPhone / iPad

**未實測。需要描述檔。**

不要在 Wi-Fi 畫面直接輸入帳號密碼。依 Apple 的文件,TTLS 要用描述檔設定，預設的內部驗證是 MSCHAPv2,我們的伺服器會拒絕。描述檔裡才能改成 PAP。

1. 向管理員拿描述檔(`.mobileconfig`)。
2. 在 iPhone 打開它，照畫面到「設定」裡安裝。
   - 安裝前看一下內容：應該只有 Wi-Fi 和一張憑證。
   - 已安裝的描述檔在：設定 → 一般 → VPN 與裝置管理。
3. 連線，輸入自己的帳號和密碼。

不想用了：在同一個畫面刪除描述檔，Wi-Fi 設定會一起刪掉。

## Windows

**未實測。** Windows 10 / 11。下面用英文版的名稱，中文版找對應的項目。欄位名稱依 Microsoft 的 EAP-TTLS 選項說明，Settings 畫面上的字可能略有不同。

1. 安裝 CA 憑證。在 `ca.pem` 所在的資料夾打開 PowerShell,執行下面這行。跳出確認視窗時選「是」。
   ```powershell
   certutil -user -addstore Root ca.pem
   ```
2. 不要直接點那個 Wi-Fi。先到 Settings → Network & internet → Wi-Fi → Manage known networks → **Add network**。
3. 填這些欄位:

   | 欄位 | 值 |
   |---|---|
   | Network name | Wi-Fi 名稱 |
   | Security type | WPA2-Enterprise(或管理員說的類型) |
   | EAP method | EAP-TTLS |
   | Authentication method | Unencrypted password (PAP) |
   | Enable identity privacy | 有這個選項就勾選，填 `anonymous` |
   | Connect to these servers | `radius.wifi.lan` |
   | Trusted Root Certification Authorities | 勾 `Wi-Fi RADIUS CA` |
   | Don't prompt user if unable to authorize server | 有這個選項就勾選 |

4. 儲存，連線，輸入自己的帳號和密碼。

- 第 1 步會讓目前的 Windows 使用者信任這張 CA。不再用這個 Wi-Fi 時移除:`certutil -user -delstore Root "Wi-Fi RADIUS CA"`。
- 「Unencrypted password」是指通道裡面的格式。整段連線在 TLS 加密通道裡，前提是有驗證憑證。
- 加入之後不能在 Settings 裡改這些設定。填錯就「忘記」這個網路，再加一次。

## macOS

**未實測。需要描述檔**,原因和 iPhone 一樣。

1. 向管理員拿描述檔(`.mobileconfig`),點兩下打開。
2. 系統設定 → 一般 → 裝置管理 → 點兩下剛下載的描述檔 → 看過內容後安裝。
3. 從 Wi-Fi 選單連線，輸入自己的帳號和密碼。

## Linux

**沒有實機測過 Wi-Fi 連線。** 同樣的設定已在容器裡用 `wpa_supplicant`(NetworkManager 底層用的程式)測過，可以登入。

先把 CA 憑證放到固定位置:

```sh
sudo install -m 644 ca.pem /etc/ssl/wifi-radius-ca.pem
```

### 圖形介面

適用 NetworkManager(Ubuntu、Fedora 等的桌面)。設定 → Wi-Fi → 點那個網路，填這些欄位:

| 欄位 | 值 |
|---|---|
| 安全性 | WPA & WPA2 企業版(WPA & WPA2 Enterprise) |
| 驗證 | 穿隧式 TLS(Tunneled TLS) |
| 匿名識別 | `anonymous` |
| Domain(網域) | `radius.wifi.lan` |
| CA 憑證 | `/etc/ssl/wifi-radius-ca.pem` |
| 不需要 CA 憑證 | **不要勾** |
| 內部驗證 | PAP |
| 使用者名稱、密碼 | 自己的帳號、密碼 |

### 指令(nmcli)

把 `YOUR_SSID` 和 `YOUR_ACCOUNT` 換成自己的:

```sh
nmcli connection add type wifi con-name lab-wifi ssid YOUR_SSID \
  wifi-sec.key-mgmt wpa-eap \
  802-1x.eap ttls \
  802-1x.phase2-auth pap \
  802-1x.identity YOUR_ACCOUNT \
  802-1x.anonymous-identity anonymous \
  802-1x.ca-cert /etc/ssl/wifi-radius-ca.pem \
  802-1x.domain-suffix-match radius.wifi.lan \
  802-1x.password-flags 1

nmcli --ask connection up lab-wifi
```

第二行會問密碼。密碼不要寫在指令裡，會留在指令歷史。

刪除設定:`nmcli connection delete lab-wifi`。

## 連不上時

| 狀況 | 檢查 |
|---|---|
| 一直要求重新輸入密碼 | 帳號大小寫、前後空格;密碼是不是和登入機器的一樣 |
| 帳密確定正確還是被拒絕 | 請管理員確認你在 `lab-wifi` 群組 |
| 出現憑證錯誤 | CA 憑證是不是最新的那張、伺服器名稱有沒有打錯。**不要改成不驗證** |
| 所有人都連不上 | 找管理員(NAS 停機，或伺服器憑證過期) |

懷疑把密碼輸入到假的 Wi-Fi:立刻改 LDAP 密碼，並通知管理員。

## 驗證到什麼程度

| 系統 | 狀態 |
|---|---|
| Android | 未實測 |
| iPhone / iPad | 未實測 |
| Windows | 未實測 |
| macOS | 未實測 |
| Linux 圖形介面 | 未實測 |
| Linux nmcli | 只確認指令可以產生正確的設定檔(NetworkManager 1.52.1),沒有實際連線 |
| Linux wpa_supplicant 2.10 | 在容器用 `eapol_test` 測過登入、錯誤 CA、錯誤伺服器名稱;沒有經過無線網卡 |

## 給管理員:Apple 描述檔的內容

用 Mac 的 Apple Configurator 建立，內含兩個項目：憑證(`ca.pem`)和 Wi-Fi。

Wi-Fi 項目裡的 `EAPClientConfiguration`:

| 鍵 | 值 | 作用 |
|---|---|---|
| `AcceptEAPTypes` | `21` | 只用 TTLS |
| `TTLSInnerAuthentication` | `PAP` | 預設是 `MSCHAPv2`,一定要改 |
| `TLSTrustedServerNames` | `radius.wifi.lan` | 只信任這個名稱 |
| `PayloadCertificateAnchorUUID` | 同一份描述檔裡 CA 憑證項目的 UUID | 只信任這張 CA |
| `OuterIdentity` | `anonymous` | 帳號不會以明文出現在無線訊號裡 |
| `UserName`、`UserPassword` | 不要填 | 連線時由使用者自己輸入 |

- 設了 `TLSTrustedServerNames` 後，憑證不符會直接失敗，不會問使用者要不要信任。
- 不要加 `TLSAllowTrustExceptions`。
- 同一份描述檔可以給所有人用。裡面沒有帳號密碼，但有 SSID,不要放進公開的 repo。

## 資料來源

- Android:[安裝憑證、「不驗證」選項已移除](https://support.google.com/pixelphone/answer/2844832?hl=en)、[首次使用時信任](https://source.android.com/docs/core/connect/wifi-tofu)
- Apple:[EAPClientConfiguration](https://developer.apple.com/documentation/devicemanagement/wifi/eapclientconfiguration-data.dictionary)(TTLS 要用描述檔、預設 MSCHAPv2)、[iPhone 安裝描述檔](https://support.apple.com/guide/iphone/iph6c493b19/ios)、[Mac 安裝描述檔](https://support.apple.com/guide/mac-help/mh35561/mac)
- Windows:[用 Settings 新增 802.1X 網路](https://learn.microsoft.com/en-us/windows-server/networking/technologies/extensible-authentication-protocol/configure-eap-profiles)、[EAP-TTLS 各選項說明](https://learn.microsoft.com/en-us/windows-server/networking/technologies/extensible-authentication-protocol/network-access)
- Linux:[NetworkManager 802-1x 設定](https://networkmanager.dev/docs/api/latest/settings-802-1x.html)
