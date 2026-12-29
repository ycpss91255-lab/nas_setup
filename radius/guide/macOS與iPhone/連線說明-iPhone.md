# iPhone / iPad

## 大綱

- [一鍵設定](#一鍵設定)
- [連不上](#連不上)

先完成[登記裝置](../連線說明.md)。需要 iOS / iPadOS 16 以上。

## 一鍵設定

用這個資料夾的描述檔設定。

1. 把這個資料夾的 `YOUR_SSID.mobileconfig` 傳到手機（AirDrop 或「檔案」App）並打開。
2. 設定 → 一般 → VPN 與裝置管理 → 點描述檔 → 安裝。內容只有 Wi-Fi 和憑證 `Wi-Fi RADIUS CA`。畫面說明見 [Apple：在 iPhone 上安裝描述檔](https://support.apple.com/zh-tw/102400)。
3. 輸入 LDAP 帳號和密碼。
4. 設定 → Wi-Fi → `YOUR_SSID` 旁的 ⓘ →「私密 Wi-Fi 位址」選「關閉」。

## 連不上

- 確認裝置已登記、私密 Wi-Fi 位址已關。
- 一直要密碼：在「VPN 與裝置管理」刪掉描述檔，重做一次。
- 還是不行：找實驗室管理員。
