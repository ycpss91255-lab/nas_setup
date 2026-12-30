# macOS

## 大綱

- [先把網卡位址交給管理者](#先把網卡位址交給管理者)
- [一鍵設定](#一鍵設定)
- [連不上](#連不上)

## 先把網卡位址交給管理者

雙擊 `wifi-mac-macos.command`，或在這個資料夾開啟終端機，執行以下任一指令（第一個英文，第二個繁中）。檔案 `mac-<hostname>.txt` 會存在腳本所在的資料夾（資料夾無法寫入時改存桌面，沒有桌面就存家目錄），畫面會顯示位置，把它交給管理者。

如果第一次雙擊時 macOS 擋下執行（顯示「無法驗證開發者」或「Apple 無法檢查是否包含惡意軟體」；若提示檔案已損壞或含有惡意軟體，不要打開，改找管理者），請先確認檔案來源可信，再到「系統設定 → 隱私權與安全性」往下捲，按「強制打開」（Open Anyway）並確認打開（見 [Apple 說明](https://support.apple.com/zh-tw/102445)），或改用下面的終端機指令執行。

```sh
bash wifi-mac-macos.command
```

```sh
bash wifi-mac-macos.command --lang zh
```

[登記裝置](../連線說明.md#登記裝置)完成後再連線。需要 macOS 13 以上。

## 一鍵設定

1. 打開這個資料夾的 `YOUR_SSID.mobileconfig`。
2. 系統設定 → 一般 → 裝置管理（macOS 13、14 是 隱私權與安全性 → 描述檔）→ 點描述檔 → 安裝。內容只有 Wi-Fi 和憑證 `Wi-Fi RADIUS CA`。畫面說明見 [Apple：在 Mac 上安裝描述檔](https://support.apple.com/zh-tw/guide/mac-help/mh35561/mac)。
3. 輸入 LDAP 帳號和密碼。
4. macOS 15 以後：系統設定 → Wi-Fi → `YOUR_SSID` 的「詳細資訊」→「私密 Wi-Fi 位址」選「關閉」。

## 連不上

- 確認裝置已登記、私密 Wi-Fi 位址已關。
- 一直要密碼：刪掉描述檔再重新安裝。
  - macOS 13、14：系統設定 → 隱私權與安全性 → 描述檔。
  - macOS 15 以上：系統設定 → 一般 → 裝置管理。
- 還是不行：找實驗室管理員。
