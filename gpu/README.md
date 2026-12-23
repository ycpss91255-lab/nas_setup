# rootless docker 的 GPU

這個腳本讓一般使用者的 rootless docker 能用 GPU(`--gpus all` 或 `--device nvidia.com/gpu=all`)。

作法是 CDI。不改 `/etc/nvidia-container-runtime/config.toml`、`/etc/docker/daemon.json` 這兩個全域設定，也不設 `no-cgroups`,所以 rootful docker 和 k3s 的 GPU 不受影響。也不重啟 docker、containerd、k3s。

## 目錄

- [用法](#用法)
- [here 做的事](#here-做的事)
- [為什麼這樣做](#為什麼這樣做)
- [實測結果](#實測結果)
- [限制](#限制)

## 用法

```bash
sudo gpu/install-rootless-gpu.sh here
sudo gpu/install-rootless-gpu.sh check --user <帳號>
sudo gpu/install-rootless-gpu.sh remove
```

- `check`:該帳號的 rootless dockerd 要已經在跑。
- `remove`:只還原 `here` 做過的事，做過什麼記在 `/var/lib/rootless-gpu/state`。原本就有的 CDI spec、原本就開著的 `nvidia-cdi-refresh` 都不動。

## here 做的事

| 項目 | x86 GPU 機器 | Jetson |
|---|---|---|
| 寫 `/etc/tmpfiles.d/nas-rootless-gpu.conf`,開機就建立 `/run/cdi` | 會 | 會 |
| 確保有 CDI spec(規則見下方) | 會 | 會(Tegra 上自動用 csv 模式) |
| 寫 `/etc/udev/rules.d/99-zz-nas-gpu-all-users.rules`,讓所有人都能用 GPU 裝置節點 | 不需要，`/dev/nvidia*` 本來就是 0666 | 會 |

CDI spec 的規則:

1. 已經有 `nvidia.com/gpu=all` 就不動。
2. 沒有的話，啟用 `nvidia-cdi-refresh`,spec 產生在 `/var/run/cdi`。
3. toolkit 沒有這個服務的話，用 `nvidia-ctk cdi generate` 產生到 `/etc/cdi`。

Jetson 的 udev 規則只開放 GPU 會用到的節點:

| 節點 | 權限 |
|---|---|
| `nvmap` | 0444 |
| `nvhost-*-gpu` | 0666 |
| `nvgpu/igpu0/` 裡的 as、channel、ctrl、tsg、power、nvsched | 0666 |

debug、prof、ctxsw、sched、DLA、PVA 這些節點不動，原本的 `99-tegra-devices.rules` 也不改。

## 為什麼這樣做

- docker 29.2 起,`--gpus all` 會先走 CDI(moby#50228)。rootless dockerd 會從這幾個目錄找 spec:`/etc/cdi`、`/var/run/cdi`、`~/.config/cdi`、`$XDG_RUNTIME_DIR/cdi`(moby#48541、#51624)。
- 走 CDI 就不會呼叫 `nvidia-container-cli`,所以不需要 `no-cgroups`。在 user namespace 裡,runc 會略過裝置 cgroup 的錯誤，裝置節點用 bind mount 掛進容器。
- 沒有 CDI spec 時,`--gpus` 會退回 legacy hook。rootless 下會失敗，錯誤是 `bpf_prog_query(BPF_CGROUP_DEVICE) failed: operation not permitted`(NVIDIA/nvidia-container-toolkit#1487)。
- rootlesskit 啟動時，用 copy-up 的方式把主機的 `/run` 掛進來。啟動當下不存在的 `/run/cdi`,之後才建立也看不到，所以用 tmpfiles.d 讓它開機就存在。
- Jetson 的 GPU 節點原本只有 `video` 群組能用，但 runc 在 rootless 下會洗掉使用者原本的群組。依照決定，能登入的人都能用 GPU,所以直接放寬節點權限，不另外管群組。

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

Jetson 還沒實測。

## 限制

- rootless 容器沒有裝置 cgroup 隔離，看得到主機上的全部 GPU,只靠檔案權限控管。
- 已經在跑的 rootless dockerd,如果啟動時還沒有 `/run/cdi`,要請使用者執行 `systemctl --user restart docker`。
- Jetson 的 `nvmap` 設 0444 是推測，理由是 NVIDIA 預設給 `video` 群組的權限也是唯讀。實測時要確認 CUDA 跑得起來，跑不起來再改成 0666。
