# 限制主機對外開放的 port

一般使用者開的服務，只有設定範圍內的 port 從別台電腦連得到，其他一律拒絕。實驗室主機已套用，紀錄見 #740。新上線或重灌的主機要手動套用。

## 目錄

- [規則](#規則)
- [設定檔](#設定檔)
  - [k3s 節點](#k3s-節點)
- [套用](#套用)
- [場域機器：解除限制](#場域機器解除限制)
- [替一台主機開例外](#替一台主機開例外)
- [查詢與檢查](#查詢與檢查)
- [移除](#移除)
- [限制](#限制)
- [測試](#測試)

## 規則

- 用一張獨立的 nftables 規則表 `lab_ports`，不改 Docker、k3s 或其他模組的規則。不要同時啟用 `ufw` 或 `nftables.service`。
- 在 Docker 轉址之前判斷，所以一般程式、個人 Docker、系統 Docker 都依對外的 port 受限。IPv4、IPv6 都套用。
- 只擋從別台電腦進來、目的地是這台主機的新連線。本機自己連、主動對外連線、轉發的流量不受影響，例外見[限制](#限制)。
- SCTP、DCCP、UDP-Lite 一律不開放。
- 被擋的連線會立刻拒絕。相容模式的主機會逾時，見[限制](#限制)。
- 除了 `INTERNAL_IFS` 列出的介面，所有網卡都受限，之後新接的網卡也一樣。

## 設定檔

放在私有的 `../conf/port-policy/`，**不要放進這個 repo**。不能寫註解，用途和到期日記在 issue。

| 檔案 | 用途 |
|---|---|
| `default.conf` | 共用設定，必要。從 [port-policy.conf.example](port-policy.conf.example) 複製 |
| `class-<類別>.conf` | 這個類別和共用設定不同的項目 |
| `<主機>.conf` | 這台主機不同的項目，用 `CLASS=<類別>` 指定類別。檔名是那台執行 `hostname -s` 的結果。沒有這個檔就用共用設定 |

三個檔依序讀取，後面的覆蓋前面的。同一項是整行取代，例如主機檔寫了 `SYSTEM_TCP`，就要列出全部的 port。套用時會印出「設定來源」，要確認用到的是正確的檔案。

| 設定 | 內容 |
|---|---|
| `USER_PORTS` | 給使用者的範圍，TCP、UDP 都開放 |
| `SYSTEM_TCP`、`SYSTEM_UDP` | 系統服務的 port，用逗號分開，可以寫範圍。`SYSTEM_TCP` 一定要包含 SSH |
| `INTERNAL_IFS` | 不受限的內部介面，例如 Docker 的橋接介面，結尾可以用 `*` |
| `CONFIRM_MIN` | 幾分鐘內沒確認就自動退回，實際最多晚 1 分鐘 |
| `ENFORCE` | `no` 表示不套用，預設 `yes` |

### k3s 節點

`SYSTEM_TCP`、`SYSTEM_UDP` 要加上這些 port，`INTERNAL_IFS` 保留範例裡的 `cni0`、`flannel.*`：

| 節點 | TCP | UDP |
|---|---|---|
| server | `6443`、`2379`、`2380`、`10250` | `8472` |
| agent | `10250` | `8472` |

這裡只決定 port 開不開，來源限制由 k3s 部署時另外安裝的規則負責，只有叢集節點連得到。其他電腦要用 `kubectl` 時，在節點上執行，或先轉接再連 `https://127.0.0.1:6443`：

```bash
ssh -L 6443:127.0.0.1:6443 <帳號>@<server 節點>
```

## 套用

```bash
sudo bash port-policy/port-policy.sh add --config ../conf/port-policy
```

在遠端主機套用時，先在工作站複製程式和設定：

```bash
scp -r port-policy/port-policy.sh ../conf/port-policy <管理帳號>@<主機>:
```

`scp` 不會刪掉遠端的舊檔。在工作站刪過設定檔時，先刪掉遠端家目錄的 `port-policy` 資料夾再複製，不然舊設定會繼續套用。

再登入那台，在家目錄套用：

```bash
sudo bash port-policy.sh add --config port-policy
```

套用之後再開一個**新的** SSH 連線，登入後確認；套用前就開著的連線不能確認。沒有確認會自動退回上一版，中途重開機也一樣。

```bash
sudo bash /run/lab-ports/lab-ports confirm
```

確認後開機會自動套用。改設定時重做這兩步。已經建立的連線不會中斷。

## 場域機器：解除限制

兩種方式，依能不能連到主機選：

| 方式 | 用在 | 重跑上線腳本之後 |
|---|---|---|
| 設定檔 `ENFORCE=no` | 整個類別或一台長期不限制 | 不會套用，已經套用的會移除 |
| 在主機上執行 `lab-ports off` | 機器在現場、離線，要馬上解除 | 不會加回 |

場域類別預設不套用，`class-field.conf` 寫：

```text
ENFORCE=no
```

場域機器的 `<主機>.conf` 寫：

```text
CLASS=field
```

其中一台要限制時，在那台的檔案多加一行，再[套用](#套用)：

```text
ENFORCE=yes
```

在主機上馬上關閉，不需要網路，重開機也不會恢復：

```bash
sudo lab-ports off
```

重新打開，一樣要從新的 SSH 連線確認，沒確認會回到關閉：

```bash
sudo lab-ports on
```

`on` 用的是關閉前的設定。關閉期間改過設定檔，確認後要再[套用](#套用)一次。出現 `command not found` 時，先執行 `sudo bash port-policy.sh on`，再重新套用。

`off` 比設定檔優先。就算設定檔是 `ENFORCE=yes`，也要在那台執行 `on` 才會恢復。

## 替一台主機開例外

程式能換 port 時，先請使用者改到開放範圍或用 SSH 轉接，不用開例外。真的不能換才在那一台開。

開了例外，**所有連得到這台主機的電腦都能連那個 port**，不能只開給某個人。

1. 問清楚主機、port、TCP 或 UDP、用途、誰要連、用到什麼時候，記在私有 repo 的 issue。
2. 在那台的 `<主機>.conf` 寫 `SYSTEM_TCP` 或 `SYSTEM_UDP`，列出原本的 port 再加上新的。
3. 照[套用](#套用)的步驟套用並確認。
4. 從另一台電腦連連看。`lab-ports show` 會把例外的 port 顯示成「保留給系統使用」，這是正常的。
5. 到期後改回原本的內容，再套用一次。那一行是為了例外才加的，就整行刪掉。

常見的例外，只列要加的 port：

| 用途 | `SYSTEM_TCP` 加 | `SYSTEM_UDP` 加 | 不開例外的做法 |
|---|---|---|---|
| ROS 2 一定要用 domain 0 | | `7400-7649` | `ROS_DOMAIN_ID` 用 51–89 |
| 用多播或廣播搜尋相機、印表機 | | `32768-60999` | 直接填設備的 IP |
| 相機主動送影像到暫用 port（還沒用真的相機試過） | | `32768-60999` | 把接收的 port 設到開放範圍 |

- ROS 2 的其他 domain，從 `7400 + 250 × domain` 起開 250 個。相互通訊的每一台都要開。
- Isaac Sim 不用開例外，用 [omniverse_web_viewer](https://github.com/ycpss91255-lab/omniverse_web_viewer) 的 `SIGNALING_PORT`、`MEDIA_PORT`、`SERVE_PORT` 換到開放範圍，Isaac Sim 那一端用同樣的 port。
- 設備搜尋的例外會開放整段暫用的 UDP port，這台其他程式的暫用 UDP port 也會連得到。只在需要的主機開，用完就關。主機改過暫用範圍時，以這個指令的數字為準：

```bash
sysctl net.ipv4.ip_local_port_range
```

例如原本只有 `SYSTEM_UDP=5353` 的主機要搜尋相機，`<主機>.conf` 寫：

```text
SYSTEM_UDP=5353,32768-60999
```

## 查詢與檢查

一般帳號可以查某個 port 能不能用：

```bash
lab-ports show 8888
```

管理員檢查規則是否正確載入，並列出正在監聽但外面連不到的 port。UDP 68、546 是這台自己取得 IP 用的，列出來是正常的：

```bash
sudo lab-ports check
```

## 移除

```bash
sudo lab-ports remove
```

移除後再跑 `add` 會重新套用。要一直保持關閉，用 `lab-ports off`；關閉的記錄在移除後仍保留。

## 限制

- 用多播或廣播尋找設備時，對方回覆到暫用 port 會被擋，例如尋找網路相機、印表機。做法見[替一台主機開例外](#替一台主機開例外)。
- 能使用系統 Docker 的人等同管理者，可以移除規則，所以一般使用者只能用個人 Docker。
- 擋不住使用者主動對外建立的通道，例如反向的 SSH 通道。
- 範圍內的 port 先開先用，不分使用者，服務要自己設密碼。
- UDP 服務只在一段時間內記得對方。太久沒有流量，對方再主動送過來會被當成新連線。
- 核心功能不足的主機會用相容模式，`add` 與 `check` 會印出來。這時系統暫用範圍（預設 32768–60999）的 UDP 無法限制，被擋的連線會逾時，不是立刻拒絕。程式固定用清單外的來源 port 主動送 UDP 時，會收不到回應。相容模式的主機不能替別的電腦轉發流量，改了系統的暫用範圍後要重新套用。

## 測試

測試會載入真的規則並送出封包，只在容器裡執行。

```bash
UBUNTU=26.04 bash port-policy/test/run.sh
```
