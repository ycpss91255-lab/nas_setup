# Linux

## 大綱

- [一鍵設定](#一鍵設定)
- [圖形介面設定](#圖形介面設定)
- [用指令設定](#用指令設定)
- [連不上](#連不上)

先完成[登記裝置](../連線說明.md#登記裝置)。

## 一鍵設定

1. 在這個資料夾按右鍵 →「在終端機中開啟」。用 `wifi-setup-linux.sh` 建立連線（不要加 sudo；會問 LDAP 帳號和密碼）：

```sh
bash wifi-setup-linux.sh
```

2. 改用裝置本身的 MAC，再重新連線：

```sh
nmcli connection modify 'YOUR_SSID' 802-11-wireless.cloned-mac-address permanent
nmcli --ask connection up 'YOUR_SSID'
```

## 圖形介面設定

1. 一鍵設定失敗時，打開檔案管理員，按 Ctrl+H 顯示隱藏資料夾，在家目錄建立 `.cert` 資料夾，把這個資料夾的 `wifi-ca.pem` 複製進去。共用電腦或家目錄在 NAS 上時，改用[用指令設定](#用指令設定)第 2 步的指令。
2. 設定 → Wi-Fi → 點 `YOUR_SSID`，照下表填，按「連線」。

![在 Wi-Fi 清單選取網路](images/00-wifi-list.png)

![填寫企業版 Wi-Fi 安全性設定](images/01-security.png)

3. 設定 → Wi-Fi →「已儲存的網路」→ 點 `YOUR_SSID` →「身分」分頁 →「複製的 MAC 位址」選「永久」→ 套用，再連一次。

![在身分分頁選擇永久 MAC 位址](images/02-identity.png)

| 欄位 | 填 |
|---|---|
| 安全性 | WPA 與 WPA2 企業版 |
| Authentication | 穿隧式 TLS |
| Anonymous identity | `anonymous` |
| 網域 | `radius.wifi.lan` |
| CA certificate | 選家目錄 `.cert` 裡的 `wifi-ca.pem`（放系統資料夾的選 `/etc/ssl/wifi-radius-ca.pem`） |
| 不需要 CA 憑證 | 不要勾 |
| Inner authentication | PAP |
| 使用者名稱 / 密碼 | LDAP 帳號 / 密碼 |

## 用指令設定

1. 核對這個資料夾的 `wifi-ca.pem`，結果要是 `27:E0:7A:E9:71:22:F1:00:45:C4:54:95:EF:E4:61:7A:7E:ED:F1:45:3C:41:8A:38:D2:F0:CD:B3:BB:E7:F9:22`：

```sh
openssl x509 -noout -fingerprint -sha256 -in wifi-ca.pem
```

2. 把憑證放到系統資料夾：

```sh
sudo install -m 644 wifi-ca.pem /etc/ssl/wifi-radius-ca.pem
```

3. 建立連線（`YOUR_ACCOUNT` 換成 LDAP 帳號）：

```sh
nmcli connection add type wifi con-name lab-wifi ssid 'YOUR_SSID' wifi-sec.key-mgmt wpa-eap 802-1x.eap ttls 802-1x.phase2-auth pap 802-1x.identity 'YOUR_ACCOUNT' 802-1x.anonymous-identity anonymous 802-1x.ca-cert /etc/ssl/wifi-radius-ca.pem 802-1x.domain-match radius.wifi.lan 802-1x.password-flags 1 802-11-wireless.cloned-mac-address permanent
```

4. 連線（會問密碼）：

```sh
nmcli --ask connection up lab-wifi
```

## 連不上

- 確認裝置已登記、「複製的 MAC 位址」是「永久」。
- 一直要密碼：在 Wi-Fi 設定忘記這個網路，重做一次。還是不行就找實驗室管理員。
