# Android

## 大綱

- [先把 MAC 交給管理者](#先把-mac-交給管理者)
- [圖形介面設定](#圖形介面設定)
- [連不上](#連不上)

## 先把 MAC 交給管理者

設定 → 網路和網際網路 → 網際網路 → `YOUR_SSID` → 隱私權 →「使用裝置 MAC」，關掉此網路的隨機 MAC。再到設定 → 關於手機，抄下「Wi-Fi MAC 位址」交給管理者。參考 [Google 官方說明](https://support.google.com/android/answer/9654714?hl=zh-Hant)。

[登記裝置](../連線說明.md#登記裝置)完成後再連線。

## 圖形介面設定

1. 把這個資料夾的 `wifi-ca.pem` 存到手機。
2. 設定 → 安全性 → 加密和憑證 → 安裝憑證 →「Wi-Fi 憑證」，選 `wifi-ca.pem`（選不到就把檔名改成「wifi-ca.crt」；找不到選單就在設定搜尋「憑證」）。畫面說明見 [Google：新增及移除憑證](https://support.google.com/pixelphone/answer/2844832?hl=zh-TW)。
3. 設定 → 網路和網際網路 → 網際網路 → 點 `YOUR_SSID`，照下表填，連線。畫面說明見 [Google：連上 Wi-Fi 網路](https://support.google.com/android/answer/9075847?hl=zh-TW)。

| 欄位 | 填 |
|---|---|
| 安全性 | WPA3-Enterprise（手機不支援才選 WPA2-Enterprise） |
| EAP 方法 | TTLS |
| 階段 2 驗證 | PAP |
| CA 憑證 | 剛才安裝的那張 |
| 網域 | `radius.wifi.lan` |
| 身分 | LDAP 帳號 |
| 匿名身分 | `anonymous` |
| 密碼 | LDAP 密碼 |
| 線上憑證狀態 | 維持預設 |
| 隱私權 / MAC 位址類型（進階選項） | 使用裝置 MAC |

## 連不上

- 確認裝置已登記、MAC 位址類型是「使用裝置 MAC」。
- 一直要密碼：長按這個網路 → 刪除，重做第 3 步。
- 還是不行：找實驗室管理員。
