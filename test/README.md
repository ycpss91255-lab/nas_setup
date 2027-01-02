# 測試

腳本的自動測試，用 [bats](https://bats-core.readthedocs.io/) 寫，全部在 docker 容器裡執行，不會改到這台電腦，也不會連線到 NAS 或節點。

```bash
test/run.sh                         # 全部(Ubuntu 26.04)
test/run.sh ldap/test/foo.bats      # 單一檔案
UBUNTU=22.04 test/run.sh            # 換 Ubuntu 版本
```

測試檔的路徑以 repo 根目錄為準，不論在哪個資料夾執行，例如 `test/run.sh test/harness.bats`。參數是空的，或檔案裡沒有任何測試時，會當成失敗。

- 測試檔放在各功能的資料夾：`<功能>/test/<腳本名稱>.bats`。
- `onboard/`、`jump/`、`gateway/`、`welcome-mail/`、`port-policy/` 的測試各自使用獨立映像，請分別執行 `onboard/test/run.sh`、`jump/test/run.sh`、`gateway/test/run.sh`、`welcome-mail/test/run.sh`、`port-policy/test/run.sh`。`test/run.sh` 預設會略過這五個目錄。
- 預設用 Ubuntu 26.04,和多數主機相同。26.04 的映像檔和主機一樣用 sudo-rs。
- CI 在 PR 只跑 26.04,合併前跑 26.04、24.04、22.04。`jump/` 不支援 22.04、`gateway/` 只裝在跳板機，所以這兩個合併前跑 26.04、24.04。`tools/` 只跑 26.04。
- 容器沒有網路，repo 以唯讀掛載；`ssh`、`systemctl`、`ldapsearch` 這類指令在測試裡用假指令代替。
- 修 bug 時先寫會失敗的測試，再改腳本。

## 要起服務容器的測試

`radius`、`dns`、`log-forwarder`、`monitor` 的整合測試會起真的服務容器。測試腳本本身用 `test/in-docker.sh` 放進乾淨的 Ubuntu 26.04 容器執行，不用電腦上裝的工具：

```bash
bash test/in-docker.sh radius/test/run.sh
bash test/in-docker.sh dns/test/run.sh
bash test/in-docker.sh log-forwarder/test/run.sh
bash test/in-docker.sh log-forwarder/test/parallel-test.sh
bash test/in-docker.sh log-forwarder/test/deploy-test.sh
bash test/in-docker.sh monitor/test/zabbix-alert.sh
```

這個容器連得到電腦的 docker(才能起服務容器),repo 以相同路徑可寫掛載，時區沿用電腦的設定。要把產物寫到 repo 外時，用 `IN_DOCKER_MOUNT=<資料夾>` 多掛一個資料夾。

## 虛擬機測試

容器測不到重開機、真的 systemd 與使用者服務，這些用虛擬機測。qemu 放在容器裡跑，這台電腦只需要 docker 和 `/dev/kvm`：

```bash
test/vm/run.sh                      # 全部(Ubuntu 26.04)
test/vm/run.sh apt-hold             # 單一案例
UBUNTU=24.04 test/vm/run.sh         # 換 Ubuntu 版本
```

- 每次用 Ubuntu 官方映像檔開一台新的虛擬機，依序跑每個案例的 `before`，重開機，再跑 `after`，最後確認系統狀態是 `running`。用完就刪。
- 案例放在 `test/vm/cases/`,所有案例共用同一台虛擬機，不要互相影響。
  - `apt-hold`:用真的 apt、systemd 與 snap 檢查自動更新已停用，重開機後仍有效，移除後還原。
  - `ldap-rootless`:起一台測試用 LDAP,檢查登入、拒絕、sudo,以及 rootless docker 的容器重開機後自動起來。
- 映像檔存在 `~/.cache/nas-setup-vm`(可用 `VM_CACHE` 換位置)。需要網路、約 4 GB 記憶體。
- CI 合併前跑 26.04、24.04、22.04;PR 只在相關檔案改動時跑 26.04。
- GitHub 的 runner 目前可以用 KVM,但[官方不保證](https://docs.github.com/en/actions/concepts/runners/github-hosted-runners)。runner 沒有 KVM 時只顯示警告、不擋合併，這時虛擬機測試等於沒跑。
- 虛擬機通過不等於實機測過。動到主機的改動，合併前仍要在實機測。

## 不在 docker 裡跑的部分

- macOS、Windows 的 Wi-Fi 工具測試：要真的 macOS、Windows，直接在 GitHub 的 macOS、Windows runner 上跑。
- CI 的 `classic-store`:設定 runner 的 docker 本身。
- CI 的 `changes`、`ci-rollup`:只決定要跑哪些測試、彙整結果。

## CI 怎麼決定跑哪些測試

- `test/ci-changed.sh` 依改到的檔案決定要跑哪些測試。改到 `.github/` 或這支腳本時全部都跑。新增測試時在這裡加一行 `flag`，再到 `.github/workflows/ci.yml` 使用。
- `harness` 一定會跑。`onboard`、`monitor`、`services` 直接開始，第一步自己判斷，不需要時馬上結束。
- `services` 依序跑執行時間短的測試，前一項失敗時後面的仍會跑。失敗時點進工作看是哪一步。
- 只有 macOS、Windows 的測試要等 `changes`。
- 合併只看 `ci-rollup`：除了 macOS、Windows 可以略過，其他工作沒有成功就失敗。

## 更新基底映像檔

`test/run.sh` 會沿用本機已有的 Ubuntu 映像檔和套件，不會自動更新。要更新時，在 repo 根目錄對每個版本各執行一次:

```bash
UBUNTU=26.04
docker build --pull --no-cache --build-arg "UBUNTU=${UBUNTU}" -t "nas-setup-test:${UBUNTU}" test
```
