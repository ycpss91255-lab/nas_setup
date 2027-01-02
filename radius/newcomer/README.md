# 新人須知

剛拿到實驗室帳號的人，照這份文件連上 Wi-Fi、登入 NAS、改密碼、設定兩步驟驗證。

## 目錄

- [使用規範](#使用規範)
- [Wi-Fi](#wi-fi)
- [NAS](#nas)
- [第一次登入要做的事](#第一次登入要做的事)
- [注意事項](#注意事項)
- [附錄：NAS 憑證（選做）](#附錄nas-憑證選做)

## 使用規範

實驗室提供的資源都依「權責相符」原則使用：有多少權限，就負多少責任。

### 提供的資源

- **Wi-Fi**：實驗室內部網路和基本對外連線。
  - 只供實驗室專案和公務使用。
  - 不要用於私人大流量下載，也不要架設未經核准的網路服務。
- **運算主機**：供專案開發、測試和運算使用。
  - 依分配到的權限使用。
  - 不要擅自變更全域環境，也不要佔用超出合理範圍的資源。

### 禁止私自架設穿透工具

未經核准，不得在任何設備（主機、容器、虛擬機）安裝或啟用私人 VPN、反向代理或內網穿透工具，例如 Tailscale、ZeroTier、WireGuard、OpenVPN、Ngrok、Cloudflare Tunnel。

### 管理員 (Admin) 權限

- 需要 Admin 權限：可以申請，但要一起負責管理、維護、修正問題。改壞了要負責修好。
- 不想負責管理：維持一般使用者權限，專心使用自己的程式，環境由管理員決定。
- 不接受只要 Admin 權限、卻不負責管理。無法配合的人，請改用自己的機器。

想調整權限或對環境有建議，可以向管理員提出討論。

## Wi-Fi

- 照 [Wi-Fi/README.md](Wi-Fi/README.md) 操作：先查出裝置的網卡位址 (MAC) 交給管理員，等管理員開通後再連線。

## NAS

只能在實驗室網路裡連線，包括實驗室 Wi-Fi 和有線網路。

| 項目 | 值 |
|---|---|
| 名稱 | YOUR_NAS_HOST |
| 網頁 | <https://YOUR_NAS_HOST> |
| 檔案 | 登入網頁後開啟 File Station |

- 網頁和 File Station 用自己的實驗室帳號密碼登入。
- File Station 裡的資料夾：
  - `home`：自己的個人資料夾。
  - `public-share`：所有實驗室帳號共用，大家都能看、能改，不要放內部資料。
  - 其他資料夾：能不能用，依管理員給的權限而定。
- 第一次開 NAS 網頁會出現憑證警告，這是正常的。確認網址列是 `YOUR_NAS_HOST`，選「進階 (Advanced)」→「繼續前往 (Proceed)」。不想每次看到警告，見[附錄：NAS 憑證（選做）](#附錄nas-憑證選做)。

## 第一次登入要做的事

NAS 要在實驗室網路裡才打得開，所以先連 Wi-Fi。

1. 照 [Wi-Fi](#wi-fi) 的說明連上實驗室 Wi-Fi，密碼先用管理員給你的初始密碼。電腦已經接實驗室有線網路時，可以跳過這一步。
2. 用瀏覽器開 <https://YOUR_NAS_HOST>，用同一組帳號和初始密碼登入。
3. 畫面會先出現 QNAP 使用條款，按同意後才能進入。
4. 改密碼：點右上角的帳號，選「登入與安全性 (Login and Security)」，再選「密碼 (Password)」。改完會自動登出，用新密碼重新登入。
5. 設定兩步驟驗證 (2-step Verification)：同樣在「登入與安全性 (Login and Security)」裡設定。
6. 把裝置上存的 Wi-Fi 密碼換成新密碼。

## 注意事項

- NAS 網頁和 Wi-Fi 都用同一組帳號密碼，在 NAS 網頁改一次就好。
- 改密碼後，手機和電腦存的 Wi-Fi 密碼也要更新，照 Wi-Fi 說明重新設定一次。
- 密碼多次輸入錯誤會被鎖定。忘記密碼不要一直試，請找管理員重設。
- NAS 不支援用 SMB 登入，請用 File Station。
- 密碼、私鑰和個資請存放在自己的裝置，不要放在 NAS 上。
- 新裝置、換手機、忘記密碼，都請找管理員。

## 附錄：NAS 憑證（選做）

**不做也能用 NAS**，只是開網頁時會看到憑證警告。不想看到警告，就安裝 `nas/nas-ca.crt`，每台裝置做一次。

- **Windows**
  1. 點兩下 `nas-ca.crt`，點「安裝憑證 (Install Certificate)」。
  2. 選「目前使用者 (Current User)」→「將所有憑證放入以下的存放區 (Place all certificates in the following store)」→「受信任的根憑證授權單位 (Trusted Root Certification Authorities)」。
  3. 跳出警告時，指紋 (sha1) 是 `YOUR_NAS_CA_SHA1` 才選「是 (Yes)」。
- **Linux**：在瀏覽器設定搜尋「憑證 (Certificates)」，匯入 `nas-ca.crt`，勾選信任網站。
- **macOS**
  1. 點兩下 `nas-ca.crt`，加入「鑰匙圈存取 (Keychain Access)」。
  2. 打開 `YOUR_NAS_CA_NAME`，在「信任 (Trust)」選「永遠信任 (Always Trust)」。
- **Android**：到「設定 (Settings)」搜尋「CA 憑證 (CA certificate)」，選 `nas-ca.crt` 安裝。
- **iPhone / iPad**
  1. 打開 `nas-ca.crt`，到「設定 (Settings)」→「一般 (General)」→「VPN 與裝置管理 (VPN & Device Management)」安裝。
  2. 到「一般 (General)」→「關於本機 (About)」→「憑證信任設定 (Certificate Trust Settings)」，打開 `YOUR_NAS_CA_NAME`。

這張憑證給 NAS 和 Zabbix 網頁用，和 Wi-Fi 的憑證不同，不能互相代替。
