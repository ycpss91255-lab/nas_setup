# Windows 11

## 大綱

- [先把網卡位址交給管理者](#先把網卡位址交給管理者)
- [一鍵設定](#一鍵設定)
- [圖形介面設定](#圖形介面設定)
- [用指令設定](#用指令設定)
- [連不上](#連不上)

## 先把網卡位址交給管理者

雙擊 `wifi-mac-windows.cmd`，或在這個資料夾開啟 PowerShell，執行以下任一指令（第一個英文，第二個繁中）。檔案 `mac-<hostname>.txt` 會存在腳本所在的資料夾（資料夾無法寫入時改存桌面，沒有桌面就存家目錄），畫面會顯示位置，把它交給管理者。

```powershell
.\wifi-mac-windows.cmd
```

```powershell
.\wifi-mac-windows.cmd --lang zh
```

[登記裝置](../連線說明.md#登記裝置)完成後再連線。

## 一鍵設定

1. 點兩下這個資料夾的 `wifi-setup-windows.cmd`。
2. 跳出憑證警告時，指紋（sha1）是 `48C70EE90812DD1D78C63A028F5FA4D08ED3FE3C` 才選「是」。
3. 輸入 LDAP 帳號和密碼。
4. 設定 → 網路和網際網路 → Wi-Fi → 管理已知的網路 → `YOUR_SSID` →「隨機硬體位址」選「關閉」。

## 圖形介面設定

一鍵設定失敗才用。畫面說明見 [Microsoft：在 Windows 中連線到 Wi-Fi 網路](https://support.microsoft.com/zh-tw/windows/experience/connectivity-networking/connect-to-a-wi-fi-network-in-windows)。

1. 安裝憑證：點兩下這個資料夾的 `wifi-ca.crt` → 安裝憑證 → 目前使用者 →「將所有憑證放入以下的存放區」→ 瀏覽 →「受信任的根憑證授權單位」→ 完成。跳出警告時，指紋（sha1）是 `48C70EE90812DD1D78C63A028F5FA4D08ED3FE3C` 才選「是」。
2. 設定 → 網路和網際網路 → Wi-Fi → 管理已知的網路 →「新增網路」，照下表填，儲存。
3. 在「管理已知的網路」點 `YOUR_SSID`，「隨機硬體位址」選「關閉」。
4. 從 Wi-Fi 清單連線 `YOUR_SSID`，輸入 LDAP 帳號和密碼。

| 欄位 | 填 |
|---|---|
| 網路名稱 | `YOUR_SSID` |
| 安全性類型 | WPA3-Enterprise AES（連不上改 WPA2-Enterprise AES） |
| EAP 方法 | EAP-TTLS |
| 驗證方法 | 未加密的密碼（PAP） |
| 私人識別碼 | `anonymous` |
| 受信任的伺服器憑證指紋 | `48C70EE90812DD1D78C63A028F5FA4D08ED3FE3C` |
| 伺服器網域 | `radius.wifi.lan` |

## 用指令設定

用指令安裝憑證，取代圖形介面設定的第 1 步。在這個資料夾空白處按右鍵 →「在終端機中開啟」，執行：

```powershell
certutil -user -addstore Root wifi-ca.crt
```

## 連不上

- 確認裝置已登記、隨機硬體位址已關。
- 一直要密碼：在「管理已知的網路」忘記這個網路，重做一次。
- 還是不行：找實驗室管理員。
