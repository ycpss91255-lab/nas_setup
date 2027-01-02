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

## 不在 docker 裡跑的部分

- macOS、Windows 的 Wi-Fi 工具測試：要真的 macOS、Windows，直接在 GitHub 的 macOS、Windows runner 上跑。
- CI 的 `classic-store`:設定 runner 的 docker 本身。
- CI 的 `changes`、`ci-rollup`:只決定要跑哪些測試、彙整結果。

## CI 怎麼決定跑哪些測試

- `test/ci-changed.sh` 依改到的檔案決定要跑哪些測試。改到 `.github/` 或這支腳本時全部都跑。新增測試時在這裡加一行 `flag`，再到 `.github/workflows/ci.yml` 使用。
- `harness` 一定會跑，拆成多份同時跑，見下面的「harness 拆份」。`onboard`、`monitor`、`services` 直接開始，第一步自己判斷，不需要時馬上結束。
- `services` 依序跑執行時間短的測試，前一項失敗時後面的仍會跑。失敗時點進工作看是哪一步。
- 只有 macOS、Windows 的測試要等 `changes`。
- 合併只看 `ci-rollup`：除了 macOS、Windows 可以略過，其他工作沒有成功就失敗。

## harness 拆份

- `test/shards.py` 把 `test/run.sh --list` 列出的測試檔分成幾份，並檢查每個版本的每個測試檔剛好各跑一次。新的測試檔會自動分進去，不用登記。檔名只能用英數字和 `_ . / -`。
- 預設用實驗室的 CI 主機（`x86-cpu-1`），每個 Ubuntu 版本 6 份，另有 1 份在 GitHub 主機。
- `test/github-only.txt` 是只能在 GitHub 主機跑的測試檔。CI 主機的 Docker 只有 0～65535 的 uid，要把檔案改成 LDAP uid（100 萬以上）的測試會失敗，寫了這種測試要加進這個檔。
- `test/shard-seconds.txt` 是較慢的測試檔花的秒數，只用來把時間分平均。沒列的當成 2 秒，不準也不影響測試有沒有跑到。

### 改用 GitHub 主機

- 自動：`probe` 先在 CI 主機試跑一次。約 2 分鐘內沒有成功，就全部改用 GitHub 主機，每個版本 3 份。外部 PR 一律用 GitHub 主機。外部 PR 可以改掉這個判斷，所以核准它的 CI 前要先看有沒有改 `.github/` 和 `test/`。
- 手動：在 repo 設定變數 `HARNESS_RUNNER` 為 `github`，再重跑整個 CI。要改回來就刪掉這個變數。

```bash
gh variable set HARNESS_RUNNER --body github
gh variable delete HARNESS_RUNNER
```

- 限制：`probe` 通過後 CI 主機才離線或排滿時，已分配的工作會一直排隊，不會自動改派。這時用上面的手動方式，再取消並重跑整個 CI。
- 限制：CI 主機離線時 `probe` 會一直排隊。`ci-rollup` 仍會完成，但整個 CI 不會結束，要重跑失敗的工作得先取消整個 CI。

## 更新基底映像檔

`test/run.sh` 會沿用本機已有的 Ubuntu 映像檔和套件，不會自動更新。要更新時，在 repo 根目錄對每個版本各執行一次:

```bash
UBUNTU=26.04
docker build --pull --no-cache --build-arg "UBUNTU=${UBUNTU}" -t "nas-setup-test:${UBUNTU}" test
```
