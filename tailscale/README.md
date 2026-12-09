# tailscale:從外面連回 NAS 與實驗室網段

NAS 加入你的 Tailscale 網路(tailnet),當**子網路由器**:在外面的電腦連上 Tailscale 後，可以直接連 NAS 和它公告的區網(伺服器、Wi-Fi 網段)。

```
外面的電腦 ──Tailscale──> NAS(Tailscale 容器)──> 區網裡的 NAS、伺服器、其他裝置
```

- 不用在路由器開任何埠，也適用 NAS 在多層 NAT 後面的情況。
- 用官方映像檔 `tailscale/tailscale:stable`。App Center 的 Tailscale 套件更新很慢(停在 1.40),不用。

## 目錄

- [限制](#限制)
- [1. NAS 端(網頁)](#1-nas-端網頁)
- [2. Tailscale 後台](#2-tailscale-後台)
- [3. 確認](#3-確認)
- [更新](#更新)
- [還原(不用了)](#還原不用了)

## 限制

- 用的是個人的 Tailscale 帳號，**和 LDAP 帳號無關**。Tailscale 不支援直接用 LDAP 登入。
- 免費方案有人數上限，且限非商業用途;多人使用前請先確認方案。
- 公告整個區網等於把它開放給 tailnet 裡所有裝置。可以在 Tailscale 後台用 ACL 限制誰能連哪裡。
- 在公司網路裡打通對外連線，可能涉及公司資安規定，請先自行確認。

## 1. NAS 端(網頁)

1. Container Station → 應用程式 → 建立，名稱 `tailscale`。
2. 「上傳」選 [`compose.yaml`](compose.yaml),改 `TS_ROUTES`:
   - 填要從外面連到的網段，多個用逗號分隔，例如 `192.168.10.0/24,192.168.20.0/24`。
   - 只要連 NAS 本身，就改成空字串 `""`。
3. 建立後，看容器的紀錄，裡面有一行 `To authenticate, visit: https://login.tailscale.com/...`。用瀏覽器打開，登入你的 Tailscale 帳號核准。

`/share/Container/tailscale` 會自動建立，存登入狀態。刪掉它就要重新登入。

## 2. Tailscale 後台

在 <https://login.tailscale.com/admin/machines> 找到 NAS:

1. **核准路由**:「⋯ → Edit route settings」,勾選公告的網段。沒核准前，外面連不到區網，只連得到 NAS。
2. **關閉金鑰到期**(建議):「⋯ → Disable key expiry」。不關的話，預設 180 天後要重新登入，NAS 會突然連不上。

## 3. 確認

在外面(例如手機熱點)的電腦連上 Tailscale:

- `ping <NAS 的 Tailscale IP>`,以及 SSH 到 NAS。
- Linux 要加 `--accept-routes` 才會用別人公告的路由:`sudo tailscale up --accept-routes`。Windows、macOS、手機預設就會用。
- 連一台區網裡的機器，例如 `ssh <伺服器的區網 IP>`。

人在區網裡時，有些系統可能還是把區網流量送進 Tailscale(依系統與版本而定，未實測)。連線異常時先暫時關掉 Tailscale 比對。

## 更新

Container Station → 應用程式 → `tailscale` → 重新拉取映像檔並重建。登入狀態在 `/share/Container/tailscale`,不用重新登入。

## 還原(不用了)

1. Container Station → 應用程式 → `tailscale` → 刪除。
2. File Station → `Container` → 刪除 `tailscale` 資料夾。
3. Tailscale 後台把 NAS 移除。
