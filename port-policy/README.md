# 限制主機對外開放的 port

一般使用者開的服務，只有設定範圍內的 port 從別台電腦連得到，其他一律拒絕。還沒部署到任何主機，進度見 #740。

## 目錄

- [規則](#規則)
- [設定檔](#設定檔)
  - [k3s 節點](#k3s-節點)
- [套用](#套用)
- [查詢與檢查](#查詢與檢查)
- [移除](#移除)
- [限制](#限制)
- [測試](#測試)

## 規則

- 用一張獨立的 nftables 規則表 `lab_ports`，不改 Docker、k3s 或其他模組的規則。不要同時啟用 `ufw` 或 `nftables.service`。
- 在 Docker 轉址之前判斷，所以一般程式、個人 Docker、系統 Docker 都依對外的 port 受限。IPv4、IPv6 都套用。
- 只擋從別台電腦進來、目的地是這台主機的新連線。本機自己連、主動對外連線、轉發的流量不受影響，例外見[限制](#限制)。
- SCTP、DCCP、UDP-Lite 一律不開放。
- 被擋的連線會立刻拒絕。
- 除了 `INTERNAL_IFS` 列出的介面，所有網卡都受限，之後新接的網卡也一樣。

## 設定檔

複製 [port-policy.conf.example](port-policy.conf.example)，依主機的用途修改。

| 設定 | 內容 |
|---|---|
| `USER_PORTS` | 給使用者的範圍，TCP、UDP 都開放 |
| `SYSTEM_TCP`、`SYSTEM_UDP` | 系統服務的 port，用逗號分開，可以寫範圍。`SYSTEM_TCP` 一定要包含 SSH |
| `INTERNAL_IFS` | 不受限的內部介面，例如 Docker 的橋接介面，結尾可以用 `*` |
| `CONFIRM_MIN` | 幾分鐘內沒確認就自動退回 |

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
sudo bash port-policy/port-policy.sh add --config ../conf/port-policy.conf
```

套用之後再開一個**新的** SSH 連線，登入後確認；套用前就開著的連線不能確認。沒有確認會自動退回上一版，中途重開機也一樣。

```bash
sudo bash /run/lab-ports/lab-ports confirm
```

確認後開機會自動套用。改設定時重做這兩步。已經建立的連線不會中斷。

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

## 限制

- 用多播或廣播尋找設備時，對方回覆到暫用 port 會被擋，例如尋找網路相機、印表機。要用的主機先實測，再決定要不要開放。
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
