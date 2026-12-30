# iPhone / iPad

## 大綱

- [先把 MAC 交給管理者](#先把-mac-交給管理者)
- [一鍵設定](#一鍵設定)
- [連不上](#連不上)

## 先把 MAC 交給管理者

設定 → Wi-Fi → `YOUR_SSID` 旁的 ⓘ → 關閉「專用 Wi-Fi 位址」（私密 Wi-Fi 位址）。再到設定 → 一般 → 關於本機，抄下「Wi-Fi 位址」交給管理者。參考 [Apple 官方說明](https://support.apple.com/zh-tw/102509)。

[登記裝置](../連線說明.md#登記裝置)完成後再連線。需要 iOS / iPadOS 16 以上。

## 一鍵設定

1. 把這個資料夾的 `YOUR_SSID.mobileconfig` 傳到手機（AirDrop 或「檔案」App）並打開。
2. 設定 → 一般 → VPN 與裝置管理 → 點描述檔 → 安裝。內容只有 Wi-Fi 和憑證 `Wi-Fi RADIUS CA`。畫面說明見 [Apple：在 iPhone 上安裝描述檔](https://support.apple.com/zh-tw/102400)。
3. 輸入 LDAP 帳號和密碼。

## 連不上

- 確認裝置已登記、私密 Wi-Fi 位址已關。
- 一直要密碼：在「VPN 與裝置管理」刪掉描述檔，重做一次。
- 還是不行：找實驗室管理員。
