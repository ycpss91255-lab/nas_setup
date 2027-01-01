# tools

管理電腦與 NAS 上跨功能共用的小工具。

## 目錄

- [離線部署映像檔](#離線部署映像檔)
  - [為什麼需要](#為什麼需要)
  - [images.lock 格式](#imageslock-格式)
  - [compose 的寫法](#compose-的寫法)
  - [產生 lock 的一行](#產生-lock-的一行)
  - [搬到 NAS](#搬到-nas)
  - [恢復原狀](#恢復原狀)
  - [部署前檢查](#部署前檢查)
  - [升級映像檔](#升級映像檔)
  - [限制與前提](#限制與前提)
- [NAS 部署共用函式](#nas-部署共用函式)
- [測試](#測試)

## 離線部署映像檔

`stage-image.sh` 把固定版本的映像檔從管理電腦搬到 NAS,`check-images.sh` 在部署前確認 NAS 上的映像檔就是固定的那一版。NAS 沒有外網時也能部署。

### 為什麼需要

- NAS 連不到外網時，只能在管理電腦 `docker pull`,再用 `docker save | ssh <NAS> docker load` 搬過去。
- `docker load` 不會記錄 RepoDigests,所以 NAS 上 `docker image inspect` 的 `RepoDigests` 是空的。
- compose 寫 `image: name:tag@sha256:...` 時,`docker compose up` 會依 digest 找本機映像檔，找不到就去拉，離線時失敗。即使映像檔已經 load 進去也一樣。
- `docker load` 會保留映像檔設定,Image ID 就是設定的 sha256,在管理電腦和 NAS 上相同。所以改用 Image ID 確認版本。

### images.lock 格式

每個用到映像檔的功能資料夾放一個 `images.lock`,和 `compose.yaml` 放在一起。一行一個映像檔，用空白分隔三欄:

```text
<name:tag> <sha256:registry digest> <sha256:image id>
```

| 欄位 | 用途 |
|---|---|
| `name:tag` | compose 裡 `image:` 寫的名稱，不帶 digest |
| registry digest | 在管理電腦依這個 digest 拉，registry 依內容位址保證拿到的就是這一版 |
| image id | 搬到 NAS 前後都用它比對 |

- 空行和 `#` 開頭的行會略過;Windows 換行(CRLF)的 `\r` 會自動去掉。
- 名稱只接受 `[registry[:埠]/]路徑:tag`:registry 主機名稱用 `.` 分段，每段以英數字開頭和結尾，中間可有 `-`。路徑用 `/` 分段，每段由一組或多組小寫英數字組成，組與組之間用一個 `.`、一或兩個 `_` 或一個以上的 `-` 分隔。tag 是英數字與 `_`、`.`、`-`(最多 128 字、不能以 `.` 或 `-` 開頭)。含引號、分號、`$`、空白等字元的一律拒絕，避免被當成 NAS 上的指令。
- 同一個 `name:tag` 在同一個或不同 lock 檔重複出現時，digest 和 image id 要完全相同，否則停止。
- lock 檔不用上傳到 NAS。

### compose 的寫法

```yaml
services:
  app:
    image: example/app:1.2.3
    pull_policy: never
```

- `image:` 只寫 `name:tag`,版本由 `images.lock` 固定。
- 用 `pull_policy: never`:NAS 上沒有就直接失敗，不會去拉。不用 `missing`:有網路時它會依 tag 拉，tag 被改過就會拿到不同的內容。
- 部署腳本(或手動部署的步驟)在 `docker compose up` 前先跑 `check-images.sh`。

### 產生 lock 的一行

```bash
tools/stage-image.sh lock example/app:1.2.3@sha256:<digest>
```

- 在管理電腦依 digest 拉下，標成 `name:tag`,用 `docker save` 的內容算出 Image ID,印出 lock 的一行。
- 預設平台 `linux/amd64`,和 NAS 不同時加 `--platform <平台>`。Image ID 依平台不同。
- 可以一次給多個映像檔。
- 只接受 `--platform`,不接受 `--nas`、`-y`、`--dry-run`。

### 搬到 NAS

```bash
tools/stage-image.sh --nas <SSH 目標> --dry-run <功能>/images.lock
tools/stage-image.sh --nas <SSH 目標> <功能>/images.lock
```

每個映像檔依序:

1. NAS 上 `name:tag` 的 Image ID 已經和 lock 相同的跳過，所以重複執行是安全的。
2. 在管理電腦依 digest 拉下，標成 `name:tag`,`docker save` 成暫存檔。
3. 暫存檔裡的 Image ID 和 lock 不同就停止，不搬。
4. `ssh <NAS> docker load` 載入。
5. 再查一次 NAS 上的 Image ID,和 lock 不同就失敗。

- 執行前會列出要搬的映像檔並詢問,`-y` 不詢問,`--dry-run` 只列出、不拉也不改 NAS。
- 可以一次給多個 lock 檔。
- NAS 上用 Container Station 的 docker(`getcfg container-station Install_Path`)。已知路徑時可用 `DOCKER=<路徑>` 跳過查詢。
- SSH 要帶選項時用 `SSH="ssh -o <選項>"`。開始前先用 SSH 執行 `true` 確認連得到。
- `DOCKER` 要是絕對路徑，只能有英數字與 `.`、`_`、`-`、`/`。
- 暫存檔放在 `mktemp -d` 的目錄，結束或失敗時刪除。
- 管理電腦上的 `name:tag` 會被改指向 lock 的那一版。中途失敗時，已經拉下、改過 tag 的映像檔會留在管理電腦，不會還原。
- 結束碼:0 成功,1 失敗(拉不到、ID 不符、load 失敗、找不到 Container Station),2 參數或 lock 檔錯誤,3 SSH 連不到 NAS。

### 恢復原狀

在管理電腦指定搬映像檔時用的 lock 檔，可以一次給多份。

```bash
tools/stage-image.sh remove --nas <SSH 目標> --dry-run <功能>/images.lock
tools/stage-image.sh remove --nas <SSH 目標> <功能>/images.lock
```

確認後（加 `-y` 略過詢問），`remove` 會再次比對 NAS 上 `name:tag` 的 Image ID 和 lock。找不到 tag 或 ID 不同時會提示並跳過。ID 相同時，先用 `docker ps -a -q --filter ancestor=<Image ID>` 查詢，連已停止的容器也算。只要有容器使用該 ID，即使有多個 tag，也會保留該 tag 並列出容器 ID。沒有容器使用時才執行 `docker rmi name:tag`，不加 `-f`。查詢失敗會立即停止。映像檔使用中或移除失敗時會繼續處理其他 tag，最後以結束碼 1 結束。

要回到舊版，切到舊的 Git 版本，用該版的 `images.lock` [再搬一次](#搬到-nas)，再重新部署服務。未納入 Git 的檔案可從 NAS 快照還原。

### 部署前檢查

```bash
tools/check-images.sh --nas <SSH 目標> <功能>/images.lock
```

- 只讀，不改 NAS。
- 每個映像檔顯示「正確」「缺少」或「不符」。有缺少或不符時回傳 1,並提示用 `stage-image.sh` 搬。
- lock 檔格式錯誤或缺參數時回傳 2,SSH 連不到 NAS 時回傳 3。
- 部署腳本已經查到 NAS 上 docker 的路徑時，用 `DOCKER="$DOCKER"` 傳進去，不用再查一次。

### 升級映像檔

1. 查新版的 digest(registry 網頁或 `docker buildx imagetools inspect <name:tag>`)。
2. `tools/stage-image.sh lock <name:新tag>@sha256:<digest>`,用輸出取代 `images.lock` 那一行。
3. compose 的 `image:` 改成新 tag。
4. `tools/stage-image.sh --nas <SSH 目標> <功能>/images.lock`,再部署。

### 限制與前提

- NAS 的 docker 不能用 containerd 映像檔儲存。那種模式下 `.Id` 是 manifest digest,不是設定的 sha256,比對會一直不符。目前的 Container Station(儲存驅動 zfs)已確認 `.Id` 和管理電腦上的一致。
- 管理電腦要能連到 registry,而且要有足夠空間暫存 `docker save` 的檔案。
- 在同一台管理電腦上依 digest 拉同一個 tag 的另一個平台時，pull 會失敗，出現 `cannot overwrite digest`，還會留下一個沒有 tag 的 dangling 映像檔。換平台前先用 `docker image rm <name:tag>` 刪掉上一個平台的映像檔。如果已經拉失敗，用 `docker image ls --filter dangling=true` 找出這次留下的映像檔，用 `docker image rm <ID>` 刪掉，`<name:tag>` 還在的話也一起刪掉，然後再拉另一個平台。也可以分在不同電腦上做。
- 同一個 `name:tag` 在 NAS 上只能指向一版。兩個功能要用同一個 tag 的不同版本時，要改用不同 tag。

## NAS 部署共用函式

各模組的 `deploy.sh` 載入 [nas-deploy.sh](nas-deploy.sh)，可參考 [DNS 一鍵部署](../dns/README.md#一鍵部署)。模組負責解析參數和設定、驗證服務、決定失敗時要還原哪些容器。共用函式支援 Bash 3.2。

1. 設定 `ACTION`、`PROJECT`、`DIR`、`REPLACE`，用 `umask 077` 和 `mktemp -d` 建立私有的 `WORK`。用 `nas_lock` 讀取映像檔清單。`nas_docker` 先查 Container Station 安裝位置，找不到再查 PATH。
2. `nas_share` 比對共用資料夾和 `/share` 的檔案系統，避免把資料寫進記憶體。`nas_owner` 檢查指定名稱和同專案的所有容器（含已停止者），依 Compose 設定檔標籤辨識管理來源。其他來源的容器只允許預覽與檢查。`here` 與 `remove` 用 `nas_acquire` 在專案目錄旁建立 `.<專案>.deploy-lock`，持鎖 PID 已消失時可接手。退出時呼叫 `nas_release`。
3. `nas_plan_dir` 接收目錄權限。`nas_plan_file` 依序接收 `program` 或 `site`、來源路徑、目的檔名和權限。先驗證 `$WORK/new` 內實際會使用的內容。程式檔跟隨 repo，站點檔預設保留現有內容，指定 `--replace` 才備份替換。`nas_images` 在預覽時列出差異，部署時只依 digest 拉取並核對 Image ID。
4. `nas_install` 先在 `.deploy-old`（700）保存原檔、權限、缺檔清單及容器的映像檔名稱、ID 和執行狀態，快照檔案權限為 600。寫完才建立 `.deploy-pending`，再移除新檔額外 ACL、設定權限並原子替換。重跑時沿用原快照。`nas_restore` 會還原檔案，原本不存在的程式檔保留新版。部署或還原驗證通過、移除完成時呼叫 `nas_finish` 清除標記和快照。
5. `nas_up` 依 `CHANGED` 決定是否強制重建，可用 `OVERRIDE` 指定第二份 Compose 檔。Compose 輸出先寫入 `WORK`，結束後每行最多顯示 300 字元。`nas_stable` 連續檢查執行狀態和重啟次數，失敗時用 `nas_logs` 查看最後 20 行。
6. 遠端部署時，模組將所需檔案整理在私有目錄，呼叫 `nas_remote`，依序傳入目錄、腳本相對路徑、管理電腦上的 lock 路徑和非機密參數。`here` 先在 NAS 預檢，通過後呼叫 `stage-image.sh`，再由 tar 經 SSH 標準輸入交給 NAS 的同一支腳本。密碼只放在權限 600 的檔案，不能傳入參數或環境變數。遠端暫存目錄結束時清除。

## 測試

```bash
tools/test/run.sh
```

- 在 `ubuntu:26.04` 容器裡執行，沒有網路,repo 唯讀掛載。
- `ssh`、管理電腦的 `docker`、NAS 上的 `docker` 與 `getcfg` 都用假指令代替，不會連線到 NAS,也不會拉映像檔。
- 換映像檔:`TEST_IMAGE=ubuntu:22.04 tools/test/run.sh`。
