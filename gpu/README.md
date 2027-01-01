# NVIDIA GPU 上線設定

[上線流程](../onboard/README.md)會替 `GPU=yes` 的類別執行以下模組。單獨操作時，在專案根目錄執行。驅動與 toolkit 遇到 Jetson、DGX 廠商映像或沒有 NVIDIA 顯示卡時會略過。

## 目錄

- [NVIDIA 驅動](#nvidia-驅動)
- [NVIDIA Container Toolkit](#nvidia-container-toolkit)
- [Jetson 監控](#jetson-監控)
- [Rootless Docker 的 GPU](#rootless-docker-的-gpu)
- [here 做的事](#here-做的事)
- [為什麼這樣做](#為什麼這樣做)
- [實測結果](#實測結果)
- [限制](#限制)

## NVIDIA 驅動

```bash
sudo gpu/install-nvidia-driver.sh here --branch 595
sudo gpu/install-nvidia-driver.sh check
sudo gpu/install-nvidia-driver.sh remove
```

`here` 保留既有驅動，檢查下次開機核心有 NVIDIA 模組。上線時加上 `--require-gpu`，一般主機沒有 NVIDIA 顯示卡會停止，請確認機器類別。

新裝限 x86_64 Ubuntu。依已安裝的核心 meta 套件優先選最新 HWE，其次選 generic。模擬安裝若會移除套件或安裝 DKMS 就停止。安裝完成後檢查預編模組，並一起 hold 核心、模組和同分支 NVIDIA 套件，避免核心先升級而缺模組。未載入驅動時會標記需要重開機。若中斷，可用相同分支重跑。

重開後用 `check` 比對下次核心的模組、目前核心與已載入的版本、`nvidia-smi -L` 和核心與模組 meta 的 hold 狀態。`remove` 依 `/var/lib/onboard/nvidia-driver/` 紀錄解除新增的 hold，只移除自裝的驅動與模組 meta 套件，保留核心。

## NVIDIA Container Toolkit

```bash
sudo gpu/install-container-toolkit.sh here
sudo gpu/install-container-toolkit.sh check
sudo gpu/install-container-toolkit.sh remove
```

缺少 toolkit 時驗證 NVIDIA 來源的主金鑰指紋，再安裝套件。保留 Docker 設定，不重啟 Docker，也不 hold。`check` 確認有 `nvidia-ctk`。`remove` 只移除 `/var/lib/onboard/nvidia-container-toolkit/packages` 記錄的套件，保留來源與金鑰。

## Jetson 監控

```bash
sudo gpu/jetson-stats.sh here
sudo gpu/jetson-stats.sh check
sudo gpu/jetson-stats.sh remove
```

主機 jtop 已執行時，沿用主機服務，由後續 `gpu-exporter` 安裝 exporter。否則建置 `local/jetson-stats:7.3.0`，以特權容器 `nas-jetson-stats` 共用主機 PID 和網路，同時執行 jtop 與 exporter。任一程序結束時容器會退出，由 Docker 重新啟動。

`here --src <目錄>` 使用管理端已核對的 `jetson_exporter.py`。未指定目錄時，沿用 [GPU exporter 腳本](../monitor/client/install-gpu-exporter.sh) 下載並核對 SHA256。`check` 要求主機 jtop 或容器執行中，且 9101 提供 `jetson_gpu_usage_percent`。`remove` 只移除容器和映像。

## Rootless Docker 的 GPU

`install-rootless-gpu.sh` 讓一般使用者的 rootless docker 能用 GPU。`--gpus all` 需要 Docker 29.2 或更新版本，舊版請用 `--device nvidia.com/gpu=all`。

`check --user <帳號>` 會在乾淨的環境中執行 Docker，使用者的 rootless dockerd 必須已啟動，且 `/run/user/<uid>/docker.sock` 必須是 socket。

作法是 CDI。不改 `/etc/nvidia-container-runtime/config.toml`、`/etc/docker/daemon.json` 這兩個全域設定，也不設 `no-cgroups`,所以 rootful docker 和 k3s 的 GPU 不受影響。也不重啟 docker、containerd、k3s。

```bash
sudo gpu/install-rootless-gpu.sh here
sudo gpu/install-rootless-gpu.sh check
sudo gpu/install-rootless-gpu.sh check --user <帳號>
sudo gpu/install-rootless-gpu.sh remove
```

- `check` 檢查 CDI、tmpfiles 和 Jetson udev 規則。動態 spec 有 refresh 單元時，還會檢查 path 和 service 是否永久啟用。
- `check --user <帳號>` 需要該帳號的 rootless dockerd 已在執行。Jetson 上除了 `nvidia-smi -L`,還會在容器裡讀寫開啟 host1x 的 render node,因為只看 `nvidia-smi` 會漏掉 CUDA 用不了的情況。
- `remove`:只還原 `here` 做過的事，做過什麼記在 `/var/lib/rootless-gpu/state`。原本就有的 CDI spec、原本就永久啟用(`systemctl is-enabled` 是 `enabled`)的 `nvidia-cdi-refresh` 都不關。`enabled-runtime` 這類暫時啟用的狀態會被改成永久啟用並記錄,remove 時關掉。Jetson 的節點權限是刪掉規則後重新套用系統原本的 udev 規則，手動改過的權限不會還原。render node 的預設權限只在 udev 的 add 事件套用，所以 remove 對它送 add 事件。

## here 做的事

| 項目 | x86 GPU 機器 | Jetson |
|---|---|---|
| 寫 `/etc/tmpfiles.d/nas-rootless-gpu.conf`,開機就建立 `/run/cdi` | 會 | 會 |
| 確保有 CDI spec(規則見下方) | 會 | 會(Tegra 上自動用 csv 模式) |
| 寫 `/etc/udev/rules.d/99-zz-nas-gpu-all-users.rules`,讓所有人都能用 GPU 裝置節點 | 不需要，`/dev/nvidia*` 本來就是 0666 | 會 |

CDI spec 的規則:

1. 已經有 `nvidia.com/gpu=all` 就不動。
2. 沒有的話，啟用 `nvidia-cdi-refresh` 的 `.path` 與 `.service`（`/var/run/cdi` 位於 tmpfs，開機要靠 `.service` 重新產生），spec 產生在 `/var/run/cdi`。跑完還是沒有 spec 就報錯。若原本只有 `.service` 永久啟用，`remove` 會停用這次啟用的 `.path`，保留 `/var/run/cdi/nvidia.yaml`。
3. toolkit 沒有這個服務的話，用 `nvidia-ctk cdi generate` 產生到 `/etc/cdi`。

Jetson 的 udev 規則只開放 CUDA 會用到的節點:

| 節點 | 權限 |
|---|---|
| `nvmap` | 0444 |
| `nvhost-as-gpu`、`nvhost-ctrl-gpu`、`nvhost-gpu`、`nvhost-tsg-gpu`、`nvhost-nvsched-gpu` | 0666 |
| `nvgpu/igpu0/` 裡的 as、channel、ctrl、tsg、nvsched | 0666 |
| host1x 的 render node(`/dev/dri/renderD*` 裡屬於 host1x 的那個) | 0666 |

- debug、prof、ctxsw、sched、power、DLA、PVA 這些節點不動，原本的 `99-tegra-devices.rules` 也不改。
- render node 用 `SUBSYSTEMS=="host1x"` 比對，不寫死編號。規則不放寬 display 的 render node 和 `card*`。`check` 找節點的方式是看 `/sys/class/drm/renderD*/device/subsystem` 是不是 host1x。
- host1x 的 render node 是 tegra-drm 的入口，開放它等於所有本機帳號也能用 host1x 上的多媒體引擎(VIC、NVJPG、NVDEC、NVENC、OFA)。這是「能登入就能用 GPU」的必要代價。
- render node 另外有 logind 給本機座位使用者的 ACL。被檢查的帳號如果正好在本機座位登入,`check` 可能在規則沒套用時也回 OK。
- 原本預設是 `render` 群組 0660。JetPack 7 的 CUDA 初始化要讀寫 host1x 的 render node,打不開時 `cudaGetDeviceCount` 回 `operation not supported`,但 `nvidia-smi` 照樣正常。

## 為什麼這樣做

- docker 29.2 起,`--gpus all` 會先走 CDI(moby#50228)。rootless dockerd 會從這幾個目錄找 spec:`/etc/cdi`、`/var/run/cdi`、`~/.config/cdi`、`$XDG_RUNTIME_DIR/cdi`(moby#48541、#51624)。
- 走 CDI 就不會呼叫 `nvidia-container-cli`,所以不需要 `no-cgroups`。在 user namespace 裡,runc 會略過裝置 cgroup 的錯誤，裝置節點用 bind mount 掛進容器。
- 沒有 CDI spec 時,`--gpus` 會退回 legacy hook。rootless 下會失敗，錯誤是 `bpf_prog_query(BPF_CGROUP_DEVICE) failed: operation not permitted`(NVIDIA/nvidia-container-toolkit#1487)。
- rootlesskit 啟動時，用 copy-up 的方式把主機的 `/run` 掛進來。啟動當下不存在的 `/run/cdi`，之後才建立也看不到。`here` 會保留既有 CDI 目錄的權限。為相容於 Ubuntu 22.04，開機時由 tmpfiles.d 套用 `d /run/cdi 0755 root root -`，即使目錄已存在，也會設定其權限與擁有者。
- Jetson 的 GPU 節點原本分別限 `video`、`render` 群組使用，但 runc 在 rootless 下會洗掉使用者原本的群組。依照決定，能登入的人都能用 GPU,所以直接放寬節點權限，不另外管群組。

## 實測結果

2026-12-23 在兩台 x86 上測試：用暫時的本機測試帳號，手動起 rootless dockerd。

- 第一台:Ubuntu 26.04、docker 29.8.1、toolkit 1.20.0
- 第二台:Ubuntu 22.04、docker 29.9.3、toolkit 1.18.0

| 測試 | 結果 |
|---|---|
| rootless `--device nvidia.com/gpu=all nvidia-smi -L` | 兩台都 OK |
| rootless `--gpus all nvidia-smi -L` | 兩台都 OK |
| rootless `--gpus all --memory 1g` 跑 CUDA vectorAdd | 兩台都 PASSED |
| rootless `--memory 256m` 有生效(`memory.max` = 268435456) | 兩台都 OK |
| rootful 的 `--gpus all`、`--runtime=nvidia --gpus all`、`--device nvidia.com/gpu=all`、CUDA vectorAdd | 兩台都 OK |
| 測試前後 `config.toml`、`daemon.json` 的 sha256 | 完全相同 |
| 沒有 spec 的機器：先起 rootless dockerd,才啟用 `nvidia-cdi-refresh` | rootless 失敗(錯誤見下方) |
| 同一台機器:dockerd 啟動前 spec 就已經存在 | 全部 OK |

先起 dockerd、後啟用 refresh 的失敗情形:

- `--device nvidia.com/gpu=all`:`unresolvable CDI devices`
- `--gpus all`:退回 legacy hook,遇到上面的 BPF 錯誤

### Jetson

2026-12-29 在一台 Jetson AGX Orin 上測試:JetPack 7.2.2(L4T R39.2)、docker 29.10.2、toolkit 1.19.1,用 LDAP 帳號原本的 rootless docker。測試程式是在主機用 nvcc 編譯、靜態連結 cudart 的 vectorAdd,放進 `ubuntu:24.04` 容器執行，沒有用 L4T image。

| 測試 | 結果 |
|---|---|
| rootless `--device nvidia.com/gpu=all nvidia-smi -L` | OK |
| 只有 render node 沒開放時，主機上與 rootless 容器裡跑 vectorAdd | 都失敗，`operation not supported` |
| render node 開放後,rootless `--device nvidia.com/gpu=all` 跑 vectorAdd | PASSED |
| render node 開放後,rootless `--gpus all` 跑 vectorAdd | PASSED |
| `nvmap` 維持 0444 | CUDA 正常 |
| 該帳號用 rootful socket | permission denied |

這只涵蓋 JetPack 7.2 / L4T R39。

## 限制

- `--gpus all` 需要 Docker 29.2 或更新版本，舊版請用 `--device nvidia.com/gpu=all`。
- `check` 需要使用者的 rootless dockerd 正在執行，且 `/run/user/<uid>/docker.sock` 必須是 socket。檢查時使用乾淨的環境和暫存的 Docker 設定目錄。
- toolkit 沒有 `nvidia-cdi-refresh` 時，`here` 在 `/etc/cdi` 產生的 CDI spec 是靜態檔案。升級驅動程式後，請先執行 `remove`，再執行 `here` 重新產生。若 `/etc/cdi/nvidia.yaml` 已存在，`here` 會在覆寫前備份，`remove` 會還原原檔。若備份遺失，`remove` 會警告、保留現有檔案並繼續清理。
- Jetson 分支只在使用 `nvgpu` 的 Jetson Orin（JetPack 7／L4T R39）上驗證過，Jetson Thor（OpenRM）尚未驗證。
- rootless 容器沒有裝置 cgroup 隔離，看得到主機上的全部 GPU,只靠檔案權限控管。
- 已經在跑的 rootless dockerd,如果啟動時還沒有 `/run/cdi`,要請使用者執行 `systemctl --user restart docker`。
- Jetson 的 `nvmap` 維持 0444(和 NVIDIA 預設給 `video` 群組的唯讀一樣),JetPack 7.2 實測 CUDA 可以用。其他 JetPack 版本沒測過。
