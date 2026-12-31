# tailscale:從外面連回 NAS 與實驗室網段

NAS 加入你的 Tailscale 網路(tailnet),當**子網路由器**:在外面的電腦連上 Tailscale 後，可以直接連 NAS 和它公告的區網(伺服器、Wi-Fi 網段)。

```
外面的電腦 ──Tailscale──> NAS(Tailscale 容器)──> 區網裡的 NAS、伺服器、其他裝置
```

- 不用在路由器開任何埠，也適用 NAS 在多層 NAT 後面的情況。
- 用官方映像檔 `tailscale/tailscale`,版本固定在 [`compose.yaml`](compose.yaml)(不用 `stable`,重建時才不會不知不覺換版)。App Center 的 Tailscale 套件更新很慢(停在 1.40),不用。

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
- 公告整個區網等於把它開放給 tailnet 裡所有裝置(預設政策是全部允許)。先用 ACL 限制再核准路由，見[第 2 節](#2-tailscale-後台)。
- 在公司網路裡打通對外連線，可能涉及公司資安規定，請先自行確認。

## 1. NAS 端(網頁)

1. Container Station → 應用程式 → 建立，名稱 `tailscale`。
2. 「上傳」選 [`compose.yaml`](compose.yaml),設定 `TS_ROUTES`:
   - 填要從外面連到的網段(CIDR),多個用逗號分隔，例如 `<伺服器網段>/24,<Wi-Fi 網段>/24`。
   - 只要連 NAS 本身，就維持空字串 `""`。
3. 建立後，看容器的紀錄，裡面有一行 `To authenticate, visit: https://login.tailscale.com/...`。用瀏覽器打開，登入你的 Tailscale 帳號核准。

`/share/Container/tailscale` 會自動建立，存登入狀態。刪掉它就要重新登入。

- 裡面有這個節點的金鑰，拿到的人可以冒充 NAS 連進 tailnet。控制台 → 共用資料夾 → `Container` 的權限只給管理員，不要複製這個資料夾到別處。

## 2. Tailscale 後台

**先設 ACL,再核准路由。** 順序反過來的話，核准的當下 tailnet 裡每台裝置都連得到區網的所有機器和埠。

1. **ACL**:在 <https://login.tailscale.com/admin/acls> 拿掉預設的「全部允許」(來源、目的都是 `*`),改成只允許需要的人連需要的位址和埠。例如:

   ```json
   "grants": [
     { "src": ["<你的 Tailscale 帳號>"], "dst": ["<伺服器網段>/24"], "ip": ["tcp:22", "tcp:443"] }
   ]
   ```

   - 要連 NAS 的 Tailscale IP,另外加一條 `dst` 是該 IP 的規則。
   - 存檔前用同一頁的預覽或測試確認結果。
2. **核准路由**:在 <https://login.tailscale.com/admin/machines> 找到 NAS →「⋯ → Edit route settings」,勾選公告的網段。沒核准前，外面連不到區網，只連得到 NAS。
3. **關閉金鑰到期**(建議):「⋯ → Disable key expiry」。不關的話，預設 180 天後要重新登入，NAS 會突然連不上。關掉後金鑰不會自己失效，不用時要手動撤銷(見下)。

**撤銷**:裝置遺失或人員離開時，在 machines 頁把那台「⋯ → Remove」;不再對外開放某個網段時，在「Edit route settings」取消勾選，並從 `TS_ROUTES` 拿掉。

## 3. 確認

在外面(例如手機熱點)的電腦連上 Tailscale:

- `ping <NAS 的 Tailscale IP>`,以及 SSH 到 NAS。
- Linux 要加 `--accept-routes` 才會用別人公告的路由:`sudo tailscale up --accept-routes`。Windows、macOS、手機預設就會用。
- 連一台區網裡的機器，例如 `ssh <伺服器的區網 IP>`。

連得到 NAS、連不到區網其他機器時，依序檢查:路由有沒有核准、ACL 有沒有允許、NAS 有沒有開 IP 轉送(在 NAS 上 `cat /proc/sys/net/ipv4/ip_forward` 要是 `1`)。

人在區網裡時，有些系統可能還是把區網流量送進 Tailscale(依系統與版本而定，未實測)。連線異常時先暫時關掉 Tailscale 比對。

## 更新

1. 看[變更記錄](https://tailscale.com/changelog)和 [Docker Hub 的版本](https://hub.docker.com/r/tailscale/tailscale/tags)。映像檔的版本會比 GitHub release 晚出，`v1.x` 的 x 是雙數才是穩定版。
2. Container Station → 應用程式 → `tailscale` → 編輯，把 `image` 改成新版本 → 更新。repo 的 `compose.yaml` 也一起改。
3. 登入狀態在 `/share/Container/tailscale`,不用重新登入。更新時從外面的連線會斷一下，在區網內操作比較保險。

版本不會自動更新，請定期查看有沒有安全性更新。

## 還原(不用了)

1. Container Station → 應用程式 → `tailscale` → 刪除。
2. File Station → `Container` → 刪除 `tailscale` 資料夾。
3. Tailscale 後台把 NAS 移除。
