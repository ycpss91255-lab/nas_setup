# 用自己的帳號連 Wi-Fi

用自己的實驗室 LDAP 帳號和密碼(和登入機器的同一組)連線。目前 Linux 和 Windows 11 實際連線測過，其他系統的畫面文字可能略有不同。

> **一定要設定憑證或指紋，否則密碼可能被假 Wi-Fi 騙走。** 看到「不驗證」、「首次使用時信任」或跳出視窗問要不要信任憑證，都不要選，找管理員。

## 選你的系統

- [Windows 11](#windows-11)
- [Windows 10](#windows-10)
- [macOS](#macos)
- [iPhone / iPad](#iphone--ipad)
- [Android](#android)
- [Linux 圖形介面(Ubuntu、Fedora 等)](#linux-圖形介面ubuntufedora-等)
- [Linux 指令(nmcli)](#linux-指令nmcli)

每一節都是完整步驟，只看自己的那一節就好。

## Windows 11

1. 向管理員拿 CA 憑證檔 `wifi-ca.pem`(憑證名稱 `Wi-Fi RADIUS CA`,2036 年到期)。不要用來路不明的連結下載。
2. 匯入憑證：打開 `wifi-ca.pem` 所在的資料夾，在空白處按右鍵 →「在終端機中開啟」(舊版右鍵選單是按住 Shift 再按右鍵 →「在這裡開啟 PowerShell 視窗」),執行下面這行，跳出確認視窗時選「是」:
   ```powershell
   certutil -user -addstore Root wifi-ca.pem
   ```
3. 設定 → 網路和網際網路 → Wi-Fi → 管理已知的網路 → **新增網路**(不要直接點那個 Wi-Fi)。
4. 填:

   | 欄位 | 值 |
   |---|---|
   | 網路名稱 | Wi-Fi 名稱(管理員告訴你) |
   | 安全性類型 | WPA3-Enterprise AES,不要選「192 位元」。連不上就改選 WPA2-Enterprise AES(這樣連不到 6G) |
   | EAP 方法 | EAP-TTLS |
   | 驗證方法 | 未加密的密碼(PAP) |
   | 私人識別碼 | `anonymous` |
   | 受信任的(伺服器)憑證指紋 | `48C70EE90812DD1D78C63A028F5FA4D08ED3FE3C`,直接貼上，不要有空格或冒號 |
   | 伺服器網域 | `radius.wifi.lan`(有這欄才填) |

   沒有指紋這一欄的話，改照 [Windows 10](#windows-10) 第 3 步以後的步驟。
5. 儲存，連線，輸入帳號和密碼。帳號是自己的實驗室 LDAP 帳號(例如 `name.surname`,中間的點也要打),**不是 Wi-Fi 名稱**。大小寫要一樣，前後不能有空格。
6. 確認：Wi-Fi 圖示下這個網路顯示「已連線」,能開網頁。

連不上時:

- 一直要你輸入帳號密碼：先查帳號(不是 Wi-Fi 名稱、點有沒有打)、大小寫、前後空格，密碼是不是和登入機器的一樣。都對還是一直要，就到「管理已知的網路」把這個網路**忘記**,再從第 3 步用「新增網路」重新加入。
- 出現憑證錯誤：檢查指紋、伺服器網域有沒有填錯。**不要改成不驗證。**
- 懷疑密碼輸入到假的 Wi-Fi:立刻改 LDAP 密碼，通知管理員。
- 其他原因連不上(帳密確定正確還是被拒絕、完全連不上、所有人都連不上):找管理員。

## Windows 10

1. 向管理員拿 CA 憑證檔 `wifi-ca.pem`(憑證名稱 `Wi-Fi RADIUS CA`,2036 年到期)。不要用來路不明的連結下載。
2. 匯入憑證：在 `wifi-ca.pem` 所在的資料夾空白處按住 Shift 再按右鍵 →「在這裡開啟 PowerShell 視窗」,執行下面這行，跳出確認視窗時選「是」:
   ```powershell
   certutil -user -addstore Root wifi-ca.pem
   ```
3. 控制台 → 網路和網際網路 → 網路和共用中心 → 設定新的連線或網路 → 手動連線到無線網路。
4. 網路名稱填 Wi-Fi 名稱(管理員告訴你),安全性類型選 **WPA2-Enterprise**(Windows 10 不支援 6G,選 WPA2-Enterprise 最穩),下一步 → **變更連線設定**。
5. 「安全性」分頁 → 網路驗證方法選 **Microsoft: EAP-TTLS** → 設定:

   | 欄位 | 值 |
   |---|---|
   | 啟用身分識別隱私 | 勾選，填 `anonymous` |
   | 連線到這些伺服器 | `radius.wifi.lan` |
   | 受信任的根憑證授權單位 | 勾 `Wi-Fi RADIUS CA` |
   | 如果無法授權伺服器，不要提示使用者 | 勾選 |
   | 用戶端驗證 | 選取非 EAP 方法 → 未加密的密碼(PAP) |

6. 確定 → 進階設定 → 指定驗證模式，選「使用者驗證」→ 確定。
7. 連線，輸入帳號和密碼。帳號是自己的實驗室 LDAP 帳號(例如 `name.surname`,中間的點也要打),**不是 Wi-Fi 名稱**。大小寫要一樣，前後不能有空格。
8. 確認：工作列 Wi-Fi 圖示下這個網路顯示「已連線」,能開網頁。

連不上時:

- 一直要你輸入帳號密碼：先查帳號(不是 Wi-Fi 名稱、點有沒有打)、大小寫、前後空格，密碼是不是和登入機器的一樣。都對還是一直要，就在 Wi-Fi 清單對這個網路按右鍵 →「忘記」,再從第 3 步重新加入。
- 出現憑證錯誤：檢查「連線到這些伺服器」和勾選的憑證有沒有錯。**不要改成不驗證。**
- 懷疑密碼輸入到假的 Wi-Fi:立刻改 LDAP 密碼，通知管理員。
- 其他原因連不上(帳密確定正確還是被拒絕、完全連不上、所有人都連不上):找管理員。

## macOS

1. 向管理員拿描述檔。不要用來路不明的連結下載，也不要在 Wi-Fi 畫面直接輸入帳號密碼。
2. 打開描述檔，到「系統設定 → 一般 → 裝置管理」照畫面安裝。安裝前看一下內容，應該只有 Wi-Fi 和一張憑證(`Wi-Fi RADIUS CA`)。
3. 選這個 Wi-Fi 連線，輸入帳號和密碼。帳號是自己的實驗室 LDAP 帳號(例如 `name.surname`,中間的點也要打),**不是 Wi-Fi 名稱**。大小寫要一樣，前後不能有空格。
4. 確認：選單列 Wi-Fi 圖示下這個網路顯示已連線，能開網頁。

不用了就在「裝置管理」刪除描述檔。

連不上時:

- 一直要你輸入帳號密碼：先查帳號(不是 Wi-Fi 名稱、點有沒有打)、大小寫、前後空格，密碼是不是和登入機器的一樣。都對還是一直要，就在「系統設定 → Wi-Fi」把這個網路**忘記**,再從第 3 步重新連線。
- 跳出視窗問要不要信任憑證：不要選，找管理員。
- 懷疑密碼輸入到假的 Wi-Fi:立刻改 LDAP 密碼，通知管理員。
- 其他原因連不上(帳密確定正確還是被拒絕、完全連不上、所有人都連不上):找管理員。

## iPhone / iPad

1. 向管理員拿描述檔。不要用來路不明的連結下載，也不要在 Wi-Fi 畫面直接輸入帳號密碼。
2. 打開描述檔，到「設定 → 一般 → VPN 與裝置管理」照畫面安裝。安裝前看一下內容，應該只有 Wi-Fi 和一張憑證(`Wi-Fi RADIUS CA`)。
3. 選這個 Wi-Fi 連線，輸入帳號和密碼。帳號是自己的實驗室 LDAP 帳號(例如 `name.surname`,中間的點也要打),**不是 Wi-Fi 名稱**。大小寫要一樣，前後不能有空格。
4. 確認：「設定 → Wi-Fi」裡這個網路前面打勾，能開網頁。

不用了就在「VPN 與裝置管理」刪除描述檔。

連不上時:

- 一直要你輸入帳號密碼：先查帳號(不是 Wi-Fi 名稱、點有沒有打)、大小寫、前後空格，密碼是不是和登入機器的一樣。都對還是一直要，就在「設定 → Wi-Fi」點這個網路旁的 ⓘ →「忘記此網路」,再從第 3 步重新連線。
- 跳出視窗問要不要信任憑證：不要選，找管理員。
- 懷疑密碼輸入到假的 Wi-Fi:立刻改 LDAP 密碼，通知管理員。
- 其他原因連不上(帳密確定正確還是被拒絕、完全連不上、所有人都連不上):找管理員。

## Android

1. 向管理員拿 CA 憑證檔 `wifi-ca.pem`(憑證名稱 `Wi-Fi RADIUS CA`,2036 年到期),存到手機。不要用來路不明的連結下載。
2. 安裝憑證：設定 → 安全性與隱私權 → 其他安全性設定 → 加密和憑證 → 安裝憑證 → **Wi-Fi 憑證**,選 `wifi-ca.pem`,取個名字。選不到檔案時，把檔名改成 `wifi-ca.crt` 再試。各廠牌選單位置不同，找不到時在設定裡搜尋「憑證」。
3. 設定 → 網路和網際網路 → 網際網路 → 點這個 Wi-Fi(Wi-Fi 名稱管理員告訴你),填:

   | 欄位 | 值 |
   |---|---|
   | 安全性 | 通常已自動選好。要自己選的話選 WPA3-Enterprise;有些手機叫「WPA/WPA2/WPA3-Enterprise」,舊版叫「802.1x EAP」。不要選有「192」的。手機不支援 WPA3 才選 WPA2-Enterprise(這樣連不到 6G) |
   | EAP 方法 | TTLS |
   | 階段 2 驗證 | PAP |
   | CA 憑證 | 剛才安裝的那張 |
   | 網域 | `radius.wifi.lan` |
   | 身分 | 自己的實驗室 LDAP 帳號(例如 `name.surname`,中間的點也要打),**不是 Wi-Fi 名稱**。大小寫要一樣，前後不能有空格 |
   | 匿名身分 | `anonymous` |
   | 密碼 | 自己的密碼 |

4. 連線。
5. 確認：Wi-Fi 清單裡這個網路顯示「已連線」,能開網頁。

連不上時:

- 一直要你輸入帳號密碼：先查身分(不是 Wi-Fi 名稱、點有沒有打)、大小寫、前後空格，密碼是不是和登入機器的一樣。都對還是一直要，就長按這個網路 →「刪除」(或「忘記」),再從第 3 步重新加入。
- 出現憑證錯誤：檢查 CA 憑證、網域有沒有填錯。**不要改成「不驗證」。**
- 懷疑密碼輸入到假的 Wi-Fi:立刻改 LDAP 密碼，通知管理員。
- 其他原因連不上(帳密確定正確還是被拒絕、完全連不上、所有人都連不上):找管理員。

## Linux 圖形介面(Ubuntu、Fedora 等)

1. 向管理員拿 CA 憑證檔 `wifi-ca.pem`(憑證名稱 `Wi-Fi RADIUS CA`,2036 年到期)。不要用來路不明的連結下載。可以用下面這行核對，結果應該是 `27:E0:7A:E9:71:22:F1:00:45:C4:54:95:EF:E4:61:7A:7E:ED:F1:45:3C:41:8A:38:D2:F0:CD:B3:BB:E7:F9:22`:
   ```sh
   openssl x509 -noout -fingerprint -sha256 -in wifi-ca.pem
   ```
2. 把憑證放到固定位置:
   ```sh
   sudo install -m 644 wifi-ca.pem /etc/ssl/wifi-radius-ca.pem
   ```
   自己的電腦、家目錄在本機硬碟，也可以不用 sudo,改放家目錄:
   ```sh
   mkdir -p ~/.cert && cp wifi-ca.pem ~/.cert/
   ```
   這樣下一步的 CA 憑證就選 `~/.cert/wifi-ca.pem`(要填文字時填完整路徑,`echo ~` 可看到家目錄的完整路徑)。共用的機器或家目錄在 NAS 上，請照上面放 `/etc`,系統可能讀不到家目錄裡的檔案。
3. 設定 → Wi-Fi → 點這個網路(Wi-Fi 名稱管理員告訴你),填:

   | 欄位 | 值 |
   |---|---|
   | 安全性 | WPA & WPA2 企業版(或「WPA 與 WPA2 企業版」,這個選項也會用 WPA3,不用另外選) |
   | 驗證 | 穿隧式 TLS(Tunneled TLS) |
   | 匿名識別 | `anonymous` |
   | 網域(Domain) | `radius.wifi.lan` |
   | CA 憑證 | `/etc/ssl/wifi-radius-ca.pem`(放家目錄的話選那個檔案) |
   | 不需要 CA 憑證 | **不要勾** |
   | 內部驗證 | PAP |
   | 使用者名稱 | 自己的實驗室 LDAP 帳號(例如 `name.surname`,中間的點也要打),**不是 Wi-Fi 名稱**。大小寫要一樣，前後不能有空格 |
   | 密碼 | 自己的密碼 |

4. 連線。
5. 確認：右上角 Wi-Fi 顯示已連線，能開網頁。

連不上時:

- 一直要你輸入帳號密碼：先查使用者名稱(不是 Wi-Fi 名稱、點有沒有打)、大小寫、前後空格，密碼是不是和登入機器的一樣。都對還是一直要，就在 Wi-Fi 設定把這個網路**忘記**,再從第 3 步重新加入。
- 出現憑證錯誤：檢查 CA 憑證路徑、網域有沒有填錯。**不要勾「不需要 CA 憑證」。**
- 懷疑密碼輸入到假的 Wi-Fi:立刻改 LDAP 密碼，通知管理員。
- 其他原因連不上(帳密確定正確還是被拒絕、完全連不上、所有人都連不上):找管理員。

## Linux 指令(nmcli)

1. 向管理員拿 CA 憑證檔 `wifi-ca.pem`(憑證名稱 `Wi-Fi RADIUS CA`,2036 年到期)。不要用來路不明的連結下載。可以用下面這行核對，結果應該是 `27:E0:7A:E9:71:22:F1:00:45:C4:54:95:EF:E4:61:7A:7E:ED:F1:45:3C:41:8A:38:D2:F0:CD:B3:BB:E7:F9:22`:
   ```sh
   openssl x509 -noout -fingerprint -sha256 -in wifi-ca.pem
   ```
2. 把憑證放到固定位置:
   ```sh
   sudo install -m 644 wifi-ca.pem /etc/ssl/wifi-radius-ca.pem
   ```
   自己的電腦、家目錄在本機硬碟，也可以不用 sudo,改放家目錄:
   ```sh
   mkdir -p ~/.cert && cp wifi-ca.pem ~/.cert/
   ```
   這樣下一步的 `802-1x.ca-cert` 改成這個檔案的完整路徑(`echo ~` 可看到家目錄的完整路徑)。共用的機器或家目錄在 NAS 上，請照上面放 `/etc`,系統可能讀不到家目錄裡的檔案。
3. 建立連線，把 `YOUR_SSID` 換成 Wi-Fi 名稱(管理員告訴你)、`YOUR_ACCOUNT` 換成自己的實驗室 LDAP 帳號(例如 `name.surname`,中間的點也要打，不是 Wi-Fi 名稱，大小寫要一樣):
   ```sh
   nmcli connection add type wifi con-name lab-wifi ssid YOUR_SSID \
     wifi-sec.key-mgmt wpa-eap \
     802-1x.eap ttls \
     802-1x.phase2-auth pap \
     802-1x.identity YOUR_ACCOUNT \
     802-1x.anonymous-identity anonymous \
     802-1x.ca-cert /etc/ssl/wifi-radius-ca.pem \
     802-1x.domain-match radius.wifi.lan \
     802-1x.password-flags 1
   ```
   比 NetworkManager 1.24 舊的版本沒有 `domain-match`,改用 `802-1x.domain-suffix-match radius.wifi.lan`。
4. 連線，這行會問密碼:
   ```sh
   nmcli --ask connection up lab-wifi
   ```
5. 確認：`nmcli -t -f NAME,DEVICE connection show --active` 列出 `lab-wifi`,能開網頁。

連不上時:

- 一直要你輸入密碼或被拒絕：先查 `nmcli -g 802-1x.identity connection show lab-wifi` 顯示的帳號(不是 Wi-Fi 名稱、點有沒有打、大小寫、前後空格),密碼是不是和登入機器的一樣。都對還是不行，就 `nmcli connection delete lab-wifi`,再從第 3 步重新建立。
- 出現憑證錯誤：檢查 `802-1x.ca-cert` 路徑、`domain-match` 有沒有填錯。**不要拿掉憑證設定。**
- 懷疑密碼輸入到假的 Wi-Fi:立刻改 LDAP 密碼，通知管理員。
- 其他原因連不上(帳密確定正確還是被拒絕、完全連不上、所有人都連不上):找管理員。
