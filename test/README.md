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
