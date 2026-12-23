# 用自己的帳號連 Wi-Fi

用自己的 LDAP 帳號和密碼(和登入機器的同一組)連線。目前只有 Linux 實際連線測過，其他系統的畫面文字可能略有不同。

> **一定要設定憑證或指紋，否則密碼可能被假 Wi-Fi 騙走。** 看到「不驗證」、「首次使用時信任」或跳出視窗問要不要信任憑證，都不要選，找管理員。

## 目錄

- [連線前](#連線前)
- [共同設定](#共同設定)
- [Android](#android)
- [iPhone / iPad / Mac](#iphone--ipad--mac)
- [Windows 11](#windows-11)
- [Windows 10](#windows-10)
- [Linux](#linux)
- [連不上時](#連不上時)

## 連線前

1. 把裝置的 Wi-Fi MAC 位址給管理員，加進允許名單。
2. 在這個 Wi-Fi 的設定裡關閉隨機 MAC(各系統叫「隨機 MAC」、「私人 Wi-Fi 位址」或「隨機硬體位址」),改用裝置本身的 MAC。不關的話，MAC 會變，連不上。
3. 向管理員拿 CA 憑證檔 `wifi-ca.pem`。不要用來路不明的連結下載。

## 共同設定

| 項目 | 值 |
|---|---|
| Wi-Fi 名稱 | 管理員告訴你 |
| 安全性 | WPA2/WPA3-Enterprise(只有 WPA2-Enterprise 也可以) |
| EAP 方法 | TTLS |
| 內部(第二階段)驗證 | PAP |
| 匿名身分 | `anonymous` |
| 伺服器名稱(網域) | `radius.wifi.lan` |
| 帳號、密碼 | 自己的 LDAP 帳號和密碼。帳號大小寫要一樣，前後不能有空格 |
| CA 憑證 | `Wi-Fi RADIUS CA`(檔案 `wifi-ca.pem`),2036 年到期 |
| 憑證指紋 SHA-1 | `48C70EE90812DD1D78C63A028F5FA4D08ED3FE3C` |
| 憑證指紋 SHA-256 | `27E07AE97122F10045C45495EFE4617A7EEDF1453C418A38D2F0CDB3BBE7F922` |

## Android

1. 把 `wifi-ca.pem` 存到手機。
2. 設定 → 安全性和隱私權 → 其他安全性設定 → 加密和憑證 → 安裝憑證 → **Wi-Fi 憑證**,選 `wifi-ca.pem`,取個名字。選不到檔案時，把檔名改成 `wifi-ca.crt` 再試。
3. 設定 → 網路和網際網路 → 網際網路 → 點這個 Wi-Fi,填:

   | 欄位 | 值 |
   |---|---|
   | EAP 方法 | TTLS |
   | 階段 2 驗證 | PAP |
   | CA 憑證 | 剛才安裝的那張 |
   | 網域 | `radius.wifi.lan` |
   | 身分 | 自己的帳號 |
   | 匿名身分 | `anonymous` |
   | 密碼 | 自己的密碼 |

4. 進階選項 → 隱私 → 選「使用裝置 MAC」。
5. 連線。

各廠牌選單位置不同，找不到時在設定裡搜尋「憑證」。

## iPhone / iPad / Mac

要先裝描述檔，向管理員索取。不要在 Wi-Fi 畫面直接輸入帳號密碼。

1. 打開描述檔，照畫面到「設定」(Mac 是「系統設定」)安裝。
2. 點這個 Wi-Fi,關閉「私人 Wi-Fi 位址」。
3. 連線，輸入自己的帳號和密碼。

## Windows 11

不用匯入憑證，用指紋就好。

1. 設定 → 網路和網際網路 → Wi-Fi → 管理已知的網路 → **新增網路**(不要直接點那個 Wi-Fi)。
2. 填:

   | 欄位 | 值 |
   |---|---|
   | 網路名稱 | Wi-Fi 名稱 |
   | 安全性類型 | WPA2-Enterprise AES(或 WPA3-Enterprise) |
   | EAP 方法 | EAP-TTLS |
   | 驗證方法 | 未加密的密碼(PAP) |
   | 隱私權身分識別 | `anonymous`(有這欄才填) |
   | 受信任的伺服器憑證指紋 | `48C70EE90812DD1D78C63A028F5FA4D08ED3FE3C` |
   | 伺服器網域 | `radius.wifi.lan`(有這欄才填) |

3. 儲存，連線，輸入自己的帳號和密碼。
4. 連上後點這個 Wi-Fi 的內容，「隨機硬體位址」選「關閉」。

填錯的話「忘記」這個網路，重新新增。

## Windows 10

1. 在 `wifi-ca.pem` 所在的資料夾打開 PowerShell,執行下面這行，跳出確認視窗時選「是」:
   ```powershell
   certutil -user -addstore Root wifi-ca.pem
   ```
2. 控制台 → 網路和網際網路 → 網路和共用中心 → 設定新的連線或網路 → 手動連線到無線網路。
3. 填網路名稱，安全性類型選 **WPA2-Enterprise**,下一步 → **變更連線設定**。
4. 「安全性」分頁 → 網路驗證方法選 **Microsoft: EAP-TTLS** → 設定:

   | 欄位 | 值 |
   |---|---|
   | 啟用身分識別隱私 | 勾選，填 `anonymous` |
   | 連線到這些伺服器 | `radius.wifi.lan` |
   | 受信任的根憑證授權單位 | 勾 `Wi-Fi RADIUS CA` |
   | 如果無法授權伺服器，不要提示使用者 | 勾選 |
   | 用戶端驗證 | 選取非 EAP 方法 → 未加密的密碼(PAP) |

5. 確定 → 進階設定 → 指定驗證模式，選「使用者驗證」→ 確定。
6. 連線，輸入自己的帳號和密碼。
7. 設定 → 網路和網際網路 → Wi-Fi → 隨機硬體位址：關閉。

## Linux

先把憑證放到固定位置:

```sh
sudo install -m 644 wifi-ca.pem /etc/ssl/wifi-radius-ca.pem
```

圖形介面(Ubuntu、Fedora 等):設定 → Wi-Fi → 點這個網路，填:

| 欄位 | 值 |
|---|---|
| 安全性 | WPA & WPA2 企業版 |
| 驗證 | 穿隧式 TLS(Tunneled TLS) |
| 匿名識別 | `anonymous` |
| 網域 | `radius.wifi.lan` |
| CA 憑證 | `/etc/ssl/wifi-radius-ca.pem` |
| 不需要 CA 憑證 | **不要勾** |
| 內部驗證 | PAP |
| 使用者名稱、密碼 | 自己的帳號、密碼 |

或用指令，把 `YOUR_SSID`、`YOUR_ACCOUNT` 換成自己的:

```sh
nmcli connection add type wifi con-name lab-wifi ssid YOUR_SSID \
  wifi-sec.key-mgmt wpa-eap \
  802-1x.eap ttls \
  802-1x.phase2-auth pap \
  802-1x.identity YOUR_ACCOUNT \
  802-1x.anonymous-identity anonymous \
  802-1x.ca-cert /etc/ssl/wifi-radius-ca.pem \
  802-1x.domain-suffix-match radius.wifi.lan \
  802-1x.password-flags 1 \
  802-11-wireless.cloned-mac-address permanent

nmcli --ask connection up lab-wifi
```

第二行會問密碼。

## 連不上時

| 狀況 | 檢查 |
|---|---|
| 完全連不上、沒有要求輸入密碼 | MAC 給管理員了沒;隨機 MAC 關了沒 |
| 一直要求重新輸入密碼 | 帳號大小寫、前後空格;密碼是不是和登入機器的一樣 |
| 帳密確定正確還是被拒絕 | 請管理員確認你在 Wi-Fi 使用者群組 |
| 出現憑證錯誤 | 憑證或指紋、伺服器名稱有沒有填錯。**不要改成不驗證** |
| 懷疑密碼輸入到假的 Wi-Fi | 立刻改 LDAP 密碼，通知管理員 |
