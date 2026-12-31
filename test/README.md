# 測試

腳本的自動測試，用 [bats](https://bats-core.readthedocs.io/) 寫，全部在 docker 容器裡執行，不會改到這台電腦，也不會連線到 NAS 或節點。

```bash
test/run.sh                         # 全部
test/run.sh ldap/test/foo.bats      # 單一檔案
UBUNTU=22.04 test/run.sh            # 換 Ubuntu 版本
```

測試檔的路徑以 repo 根目錄為準，不論在哪個資料夾執行，例如 `test/run.sh test/harness.bats`。參數是空的，或檔案裡沒有任何測試時，會當成失敗。

- 測試檔放在各功能的資料夾：`<功能>/test/<腳本名稱>.bats`。
- `onboard/`、`jump/`、`gateway/` 的測試各自使用獨立映像，請分別執行 `onboard/test/run.sh`、`jump/test/run.sh`、`gateway/test/run.sh`。`test/run.sh` 預設會略過這三個目錄。
- 容器沒有網路，repo 以唯讀掛載；`ssh`、`systemctl`、`ldapsearch` 這類指令在測試裡用假指令代替。
- 修 bug 時先寫會失敗的測試，再改腳本。

## 需要真的啟動容器的測試

`*.sh` 不會被 `test/run.sh` 執行，要另外跑。在這台電腦的 docker 起一套測試用的容器(獨立的專案名稱、測試用密碼),跑完會自己刪掉;需要 `docker compose` 和 `openssl`。

```bash
monitor/test/zabbix-https.sh        # Zabbix 網頁走 HTTPS,約 4 分鐘
```

- 用一個 Apache 容器模擬 NAS 的反向代理，直接用 repo 的 `compose.yaml`(只換路徑、容器名稱、埠和 `LDAP_HOST`)。
- 埠被占用時用 `HTTP_PORT`、`HTTPS_PORT` 換。暫存資料夾用 `WORK` 指定(要是空的，結束時會刪掉),沒指定就用 `mktemp -d`。

## 更新基底映像檔

`test/run.sh` 會沿用本機已有的 Ubuntu 映像檔和套件，不會自動更新。要更新時，在 repo 根目錄對每個版本各執行一次:

```bash
UBUNTU=24.04
docker build --pull --no-cache --build-arg "UBUNTU=${UBUNTU}" -t "nas-setup-test:${UBUNTU}" test
```
