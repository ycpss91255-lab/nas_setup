# desktop:桌面節點的系統紀錄雜訊修正

有桌面(gdm3)的 Ubuntu 節點，每次登入、登出、開機都會產生一批 warning、AppArmor DENIED、`Failed` 紀錄。這些訊息不影響使用，但會一直送到 NAS 的 Syslog(見 [syslog/](../syslog/)),有些還是 Err 等級，會觸發寄信。

這個目錄從根本處理這些訊息的來源，**不停用桌面**。[syslog/](../syslog/) 的過濾只是讓 NAS 收不到;這裡是讓節點本身不再產生。

- **只適用有桌面的 Ubuntu 機器**:裝了 gdm3,而且 display manager 是 gdm3。伺服器、Raspberry Pi、Jetson 等沒有 gdm3 的機器不需要，腳本會拒絕並說明原因。
  - Jetson 的 pipewire 問題是 Jetson 專屬的，不在這裡處理。
- 實測環境:Ubuntu 26.04(systemd 259、gdm3 50.3)的實體桌面機。
- 設定檔放在 [`files/`](files/),路徑和目標機器上的位置相同(`files/etc/...` → `/etc/...`)。

## 目錄

- [用法](#用法)
- [修正項目](#修正項目)
- [適用性判斷](#適用性判斷)
- [移除](#移除)
- [已知限制](#已知限制)

## 用法

在你自己的電腦上執行，可以一次多台:

```sh
bash desktop/install-desktop-fixes.sh --host <SSH_USER>@<HOST_IP>[,<SSH_USER>@<HOST_IP>...]
```

- 能用 SSH key 登入就直接用，不行才問密碼(sudo 也用同一個密碼)。
- 檢查每台:SSH、是不是桌面機、sudo、每一項的狀態。接著顯示摘要，輸入 `y` 後才開始修改。確認之前不會改任何機器。
- 多台時同時檢查、同時執行。`--hosts-file <檔案>` 讀取機器清單，`--jobs <數量>` 設定同時執行的上限(預設 10)。每台的輸出各自寫在紀錄檔，結尾列出只重跑沒完成的機器的指令。詳見[多台執行](../multi-host/README.md#安裝腳本的多台執行)。
- 不是桌面機的那台會列為「跳過」,並寫出原因。
- 冪等：已套用的項目不會重做;全部都套用過的機器不會有任何變動。

只看狀態(不需要 sudo,不修改任何東西):

```sh
bash desktop/install-desktop-fixes.sh --host <SSH_USER>@<HOST_IP> --check
```

在目標機器上直接執行(整個 `desktop/` 目錄要在機器上):

```sh
sudo bash desktop/install-desktop-fixes.sh here     # 套用這一台
bash desktop/install-desktop-fixes.sh check         # 只看狀態
sudo bash desktop/remove-desktop-fixes.sh here      # 移除這一台
```

`check` 每一項顯示一種狀態:

| 狀態 | 意思 |
|---|---|
| `已套用` | 機器上的檔案和 `files/` 完全相同，相關的帳號、PAM、mask 也都在。後面附上檔案 sha256 前 8 碼與比對結果(`=repo`) |
| `待套用` | 適用，但還沒套用或內容不同(會列出兩邊的 sha256) |
| `不適用` | 這台沒有對應的 unit、套件或 snap,不需要處理(括號內是原因) |

只有本次安裝套用了 systemd 使用者單元的 drop-in 或 mask，腳本才會在寫入設定後執行 `systemctl reload 'user@*.service'`，透過 system manager 讓執行中的 user manager（包括 `gdm-greeter`）重新載入使用者服務設定（`/etc/systemd/user/` 下的 drop-in 或 mask）。這個操作不經過 PAM，不會產生 `pam_sss` 紀錄。直接執行 `systemctl --user -M gdm-greeter@ ...` 會產生這類紀錄，因此腳本不採用這個方式。

## 修正項目

| 項目 | 檔案 / 動作 |
|---|---|
| `portal` | `/etc/systemd/user/xdg-document-portal.service.d/10-killmode.conf` |
| `snapdi` | `/etc/systemd/user/snap.snapd-desktop-integration.snapd-desktop-integration.service.d/10-exit-status.conf` |
| `insights` | `/etc/systemd/user/ubuntu-insights-collect.service.d/10-local.conf`、`ubuntu-insights-upload.service.d/10-local.conf` |
| `spice` | `systemctl --global mask spice-vdagent.service` |
| `fusermount` | `/etc/apparmor.d/local/fusermount3`,然後 `apparmor_parser -r /etc/apparmor.d/fusermount3` |
| `notifier` | `/etc/systemd/user/snap.firmware-updater.firmware-notifier.service.d/10-skip-greeter.conf`、`.timer.d/10-skip-greeter.conf` |
| `malcontent` | `/etc/sysusers.d/malcontent-{timerd,timer-extension-agent,webd}.conf`,然後 `systemd-sysusers`、`systemctl reload dbus` |
| `greeter` | `/usr/share/pam-configs/greeter-dynamic-users`,然後 `pam-auth-update --enable greeter-dynamic-users` |

### portal:xdg-document-portal 登出時砍不掉 fusermount3

- **問題**:登出時 `xdg-document-portal.service: Failed to kill control group ... Operation not permitted`。
- **原因**:portal 的 cgroup 裡有 setuid root 的 `fusermount3 ... auto_unmount`。user manager 是一般使用者權限，砍不掉 root 的程序。
- **做法**:`[Service] KillMode=process`,停止時只送訊號給主程序。portal 結束後，`fusermount3` 會自己卸載 `/run/user/<UID>/doc` 並結束(實測)。

### snapdi:snapd-desktop-integration 登出被記為 Failed

- **問題**:登出時 `snap.snapd-desktop-integration...service: Failed with result 'exit-code'`。
- **原因**:上游的 user-session-helper 收到 SIGTERM 一律 `exit(2)`,systemd 把它當成失敗。2 同時也是它要求重新啟動時用的代碼。
- **做法**:`SuccessExitStatus=2` 讓登出時的結束不算失敗;`RestartForceExitStatus=2` 保留原本「退出碼 2 就重啟」的行為(實測 kill 後 `NRestarts=1`)。
- 舊版 snap(rev 361)的限制見[已知限制](#已知限制)。

### insights:ubuntu-insights 的 IP 防火牆警告與 AppArmor DENIED

- **問題**:每次 user manager 啟動都有 IP 防火牆無法套用的警告。`ubuntu-insights-collect` 每次都跑一次，它沙箱用的 user namespace 被 AppArmor `unprivileged_userns` 擋下，kauditd 一直記 DENIED。
- **原因**:套件的 unit 設了 `IPAddressDeny=`,但 user manager 不能套用 BPF IP 防火牆。服務本身沒有判斷使用者是否同意，每次登入都執行。
- **做法**:兩個服務都加 `ConditionPathExistsGlob=%h/.config/ubuntu-insights/*-consent.toml`,沒有同意檔就不啟動。collect 另外用 `IPAddressDeny=`(空值)清掉防火牆設定。
  - 沒有同意檔時，程式本來就不收集也不上傳，所以行為不變。

### spice:spice-vdagent 的 StandardError 警告

- **問題**:每次登入都有 `spice-vdagent.service: Unknown key 'StandardError' in section [Install]`。
- **原因**:套件把 `StandardError=null` 寫在 `[Install]` 段，語法錯誤。這個服務只給 SPICE 虛擬機(QEMU/KVM 的剪貼簿、解析度同步)用。
- **做法**:實體機用 `systemctl --global mask spice-vdagent.service`(`/etc/systemd/user/spice-vdagent.service` → `/dev/null`)。虛擬機不 mask(判為不適用)。

### fusermount:fusermount3 的 AppArmor DENIED

- **問題**:kauditd 大量的 `apparmor="DENIED" ... profile="fusermount3"`(`capability dac_override`、`setuid`、`mount ... rprivate`)。這是 kauditd 紀錄的主要來源。
- **原因**:Ubuntu 刻意不給 fusermount3 這些權限(LP #2122161)。原本就會被拒絕，只是每次都記錄下來。
- **做法**:在 `/etc/apparmor.d/local/fusermount3` 把這三條寫成 `deny`。被拒絕的行為不變，只是不再記錄。改完用 `apparmor_parser -r` 重新載入。
  - 需要 profile `/etc/apparmor.d/fusermount3` 有 `include if exists <local/fusermount3>`。

### notifier:firmware-notifier 在登入畫面與純 SSH 失敗

- **問題**:
  - 登入畫面:`gdm-greeter` 的 user manager 每 3 小時跑一次 firmware-notifier,snap 拒絕執行(`home-outside-home`),連續 5 次失敗。
  - 純 SSH 登入的使用者:沒有桌面就沒有通知服務，連續 5 次 `org.freedesktop.Notifications was not provided` 後 `Failed to start`(Err,會寄信)。
- **原因**:greeter 的家目錄在 `/run/gdm3/home`,不在 `/home` 底下;純 SSH 的 user manager 沒有圖形工作階段。
- **做法**:
  - timer 與 service 都加 `ConditionUser=!gdm-greeter`。
  - service 另外加 `ConditionEnvironment=|WAYLAND_DISPLAY`、`ConditionEnvironment=|DISPLAY`(`|` 表示任一成立即可)。
  - 依據:systemd.unit(5),`ConditionEnvironment` 檢查的是 user manager 本身的環境。GNOME 登入時會把這兩個變數匯入 user manager;`org.gnome.Shell@.service` 結束時(`ExecStopPost=systemctl --user unset-environment ...`)會清掉。所以登出桌面後，還留著的 SSH 工作階段也會回到「跳過」。
  - 條件只放在 service,不放在 timer:timer 在 user manager 一啟動就判斷，當時 GNOME 還沒匯入變數。如果放在 timer,先 SSH 再登入桌面的人就永遠收不到提醒。
  - `ConditionUser` 不能拿掉：greeter 的 user manager 也有這兩個變數。
  - 跳過時只記一筆 info(`skipped, no trigger condition checks were met`),不會送到 NAS。韌體更新服務 fwupd 本身不受影響。

### malcontent:dbus 的 Unknown username "malcontent-*"

- **問題**:dbus 啟動或 reload 時出現 `dbus-daemon: Unknown username "malcontent-timerd"`(另有 `malcontent-webd`、`malcontent-timer-ext-agent`),是 warning。
- **原因**:dbus 設定(`/usr/share/dbus-1/system.d/org.freedesktop.Malcontent*.conf`)由 `libmalcontent-common` 提供，但建立這三個系統帳號的 `/usr/lib/sysusers.d/malcontent-*.conf` 在 `malcontent` 套件裡，而桌面版預設沒裝 `malcontent`。LP #2162116 只修了 `malcontent` 套件本身，沒處理「只裝 `libmalcontent-common`」的情況。
- **做法**:照上游內容放 `/etc/sysusers.d/malcontent-*.conf`(檔名同上游),`systemd-sysusers` 建立這三個系統帳號(nologin、家目錄 `/`),再 `systemctl reload dbus`。
  - 已經裝了 `malcontent` 套件(帳號由套件提供)的機器判為不適用。

### greeter:pam_sss 拒絕 gdm-greeter

- **問題**:greeter 啟動時有 `pam_sss(gdm-launch-environment:account): Access denied for user gdm-greeter: 10`、`pam_sss(systemd-user:account): ...`(authpriv,全部送 NAS)。
- **原因**:gdm 50 的 greeter 是 systemd userdb 的動態帳號(uid 60578 起，經 nss-systemd 解析，不在 `/etc/passwd`)。`common-account` 的 `pam_localuser sufficient` 不成立，落到 `pam_sss`。`pam_sss` 設了 `user_unknown=ignore`,不影響登入，但會記一筆紀錄。
- **做法**:新增 pam-auth-update profile `greeter-dynamic-users`(Additional,Priority 129,排在 sss 的 128 之前):`sufficient pam_succeed_if.so quiet uid >= 60578 uid <= 60705`。
  - `common-account` 只多這一行，其他 `common-*` 不變。腳本套用後會驗證，結果不如預期就還原。
  - uid 範圍依 systemd `docs/UIDS-GIDS.md` 的「60578…60705 dynamic greeter users」。這個範圍從 systemd v258 起才有(v257 以前標為 Unused),所以 systemd 258 以下判為不適用。LDAP 帳號(1000000 起)、本機帳號都不會落在這個範圍。
  - 不採用的做法:
    - `pam_sss quiet`:會吞掉所有未知使用者的紀錄，而且要改 `libpam-sss` 擁有的 profile。
    - 改各 service 的 PAM 檔(`gdm-launch-environment`、`systemd-user`、`login`):要改三個套件擁有的檔案。
    - Additional 段的 `success=end`:會被 pam-auth-update 換成「跳到段落最後一行」,那行仍是 pam_sss,所以改用 `sufficient`。
  - 套用前，原本的 `/etc/pam.d/common-*` 與 `/var/lib/pam/` 備份在 `/var/lib/nas-desktop-fixes/pam-backup/`。

## 適用性判斷

整台機器:

- `/etc/os-release` 是 Ubuntu。
- systemd 246 以上(`ConditionEnvironment` 需要)。
- 已安裝 gdm3,而且 display manager 是 gdm3:看 `/etc/systemd/system/display-manager.service`,沒有時看 `/etc/X11/default-display-manager`。

不符合時,`check` 結束碼是 2,`here` 直接拒絕，不修改任何東西。

每一項:

| 項目 | 適用條件 |
|---|---|
| `portal`、`snapdi`、`insights`、`notifier` | 對應的使用者 unit 存在(`/etc/systemd/user`、`/usr/lib/systemd/user` 等)。snap 的 unit 在 `/etc/systemd/user/snap.*`,沒裝該 snap 就不適用 |
| `spice` | `spice-vdagent.service` 存在，而且不是虛擬機(`systemd-detect-virt --vm` 為 none) |
| `fusermount` | 有 `/etc/apparmor.d/fusermount3` 並引用 `local/fusermount3`,有 `apparmor_parser` |
| `malcontent` | 有 malcontent 的 dbus 設定，而且 `/usr/lib/sysusers.d/` 沒有同名檔 |
| `greeter` | gdm3 50 以上、systemd 258 以上、有 `pam_succeed_if.so`、`common-account` 有 `pam_sss` |

## 移除

```sh
bash desktop/remove-desktop-fixes.sh --host <SSH_USER>@<HOST_IP>   # 從你的電腦,先顯示要移除的項目
sudo bash desktop/remove-desktop-fixes.sh here                     # 在目標機器上
```

多台時的 `--hosts-file`、`--jobs` 同安裝。

依套用的反向順序還原:

- `greeter`:`pam-auth-update --remove greeter-dynamic-users`,刪除 profile。
- `malcontent`:刪除 `/etc/sysusers.d/malcontent-*.conf`、`userdel` 這三個帳號(群組一起刪)、`systemctl reload dbus`。
  - 如果 `/usr/lib/sysusers.d/` 已經有同名檔(之後裝了 `malcontent` 套件),帳號由套件管理，不刪。
- `fusermount`:刪除 `/etc/apparmor.d/local/fusermount3`,`apparmor_parser -r` 重新載入。
- `spice`:`systemctl --global unmask spice-vdagent.service`。只還原這支腳本 mask 的(記在 `/var/lib/nas-desktop-fixes/spice-masked`);安裝前就已經 mask 的保留。
  - 舊版腳本沒有留記錄，移除時會保留 mask 並顯示恢復的指令。
- drop-in:刪除檔案，目錄空了就一併刪除。

另外:

- 內容和 `files/` 不同的檔案不刪，只顯示警告(可能是手動改過)。
- 套用時如果覆蓋了原本就存在的檔案，原檔備份在 `/var/lib/nas-desktop-fixes/backup/`,移除時放回去。

## 已知限制

- **snapd-desktop-integration 舊版(rev 361)的退出碼是 143**:
  - rev 361 的主程序是 shell 包裝的 `desktop-launch`,收到 SIGTERM 時以 143(128 + 15)結束，`SuccessExitStatus=2` 管不到，登出時仍記為 Failed。
  - rev 391 的主程序直接是 user-session-helper,結束碼是 2,drop-in 有效。
  - snap 更新後會是新版，所以 drop-in 維持只有 `2`,不加 143。
  - `check` 會列出 snapd-desktop-integration 的 revision。主機已[停止自動更新](../onboard/README.md#停止自動更新)，舊版機器要手動 `sudo snap refresh snapd-desktop-integration`。
- 安裝時若重新載入失敗，腳本只會顯示警告。移除時不重新載入。兩種情況下，設定要等新的 user manager 啟動才生效。啟用 linger 的使用者登出再登入也不會啟動新的 user manager，請手動執行 `sudo systemctl reload 'user@*.service'`。
- `greeter` 只在 gdm3 50 實測。gdm3 50 以前的 greeter 是否也是動態帳號未驗證，判為不適用。
- `fusermount`:機器沒有啟用 AppArmor 時只放檔案，不重新載入(會顯示警告)。
