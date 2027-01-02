# 使用說明(一般使用者)

給實驗室的一般使用者：怎麼連 Wi-Fi、登入節點、資料放哪裡、怎麼用 docker 和 GPU、看監控網頁、改密碼。管理員的設定流程看 [README.md](README.md)。

文件裡的 `<節點 IP>`、`<NAS IP>`、`<帳號>` 是佔位，實際的節點清單、IP 與網址由管理員另外提供。

## 目錄

- [帳號](#帳號)
- [Wi-Fi](#wi-fi)
- [連線](#連線)
  - [設定 SSH 公鑰](#設定-ssh-公鑰)
  - [NAS 連不上時(30 天期限)](#nas-連不上時30-天期限)
- [從外部(公司)連入](#從外部公司連入)
- [資料夾](#資料夾)
- [docker](#docker)
  - [清理 docker 空間](#清理-docker-空間)
- [看自己服務的紀錄](#看自己服務的紀錄)
- [GPU](#gpu)
- [監控網頁](#監控網頁)
- [改密碼](#改密碼)
- [找管理員](#找管理員)

## 帳號

- 帳號是 NAS 上的 LDAP 帳號，由管理員建立。**所有節點用同一組帳號密碼**。
- 能登入哪些節點、能不能 sudo,看你在哪些群組:

| 群組 | 權限 |
|---|---|
| 一般使用者群組 | 登入一般節點，不能 sudo |
| 管理員群組 | 登入節點 + sudo |
| GPU 使用者群組 | 登入 GPU 節點、Jetson |
| Jetson 使用者群組 | 登入 Jetson 與管理員指定的伺服器 |

- 實際的群組名稱、每台節點允許哪些群組登入、哪些群組能 sudo,是管理員部署時決定的，**以管理員公告為準**。
- 群組改了(例如給 sudo),下次登入節點就生效。
- 節點上的 `id` 看得到自己的群組。

## Wi-Fi

照 [radius/guide/README.md](radius/guide/README.md) 設定。還沒連上實驗室網路時，向管理員借隨身碟，裡面有一份 Wi-Fi 說明和一鍵設定檔;在實驗室有線網路裡，也可以用 NAS 網頁的 File Station 到管理員公告的資料夾下載。

- 用自己的 LDAP 帳號和密碼登入，要先由管理員開通 Wi-Fi 權限。
- **裝置要先登記**:每台裝置的 MAC 要由管理員加進白名單才連得上。查 MAC 的方法見 Wi-Fi 說明的「登記裝置」，關掉隨機 MAC 的方法在各系統的說明裡。

## 連線

```sh
ssh <帳號>@<節點 IP>
```

- 密碼就是 LDAP 帳號的密碼。
- 節點清單與 IP 由管理員另外提供。
- 第一次連到某台節點時會問 `Are you sure you want to continue connecting (yes/no/[fingerprint])?`。上面那行的 `SHA256:…` 是主機指紋：先向管理員拿這台的指紋，核對相同才輸入 `yes`,不同就輸入 `no` 並找管理員。
- 已經連過的節點出現 `WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!` 時不要繼續，也不要輸入密碼，找管理員(節點重灌過也會這樣，由管理員確認)。
- 登入後 `id` 看得到自己的群組;`ls -ld ~/nas-home` 顯示 `~/nas-home -> /mnt/nas/…` 的連結，就是 NAS 上的個人資料夾(見[資料夾](#資料夾))。

### 設定 SSH 公鑰

用公鑰就不用每次打密碼。NAS 的 LDAP 不存公鑰，所以公鑰要放到**每一台**要用的節點。在自己的電腦(Linux、macOS、Windows 的 PowerShell 都可以)做:

1. 先看自己的電腦有沒有金鑰：家目錄的 `.ssh` 資料夾裡有 `id_ed25519` 和 `id_ed25519.pub` 兩個檔就跳到第 2 步。只有 `id_ed25519`、沒有 `.pub` 時，用 `ssh-keygen -y -f ~/.ssh/id_ed25519 > ~/.ssh/id_ed25519.pub` 補回公鑰(Windows PowerShell 用 `ssh-keygen -y -f $env:USERPROFILE\.ssh\id_ed25519 | Out-File -Encoding ascii $env:USERPROFILE\.ssh\id_ed25519.pub`),**不要**重新產生(會蓋掉舊的私鑰)。只有 `.pub`、沒有私鑰時，公鑰補不回私鑰：先找回原本的私鑰，找不到就照下面產生新的，並重新放到每台節點。兩個都沒有才產生:
   ```sh
   ssh-keygen -t ed25519
   ```
   問存檔位置時直接按 Enter(用預設位置);問 passphrase 時輸入一組保護金鑰的密碼(和 LDAP 密碼不同)再確認一次。
2. 把公鑰放到節點，會問一次 LDAP 密碼。每台要用的節點各做一次:
   ```sh
   ssh-copy-id -i ~/.ssh/id_ed25519.pub <帳號>@<節點 IP>
   ```
   Windows 沒有 `ssh-copy-id`,在 PowerShell 改用這行(一樣會問一次密碼):
   ```powershell
   type $env:USERPROFILE\.ssh\id_ed25519.pub | ssh <帳號>@<節點 IP> "mkdir -p ~/.ssh && chmod 700 ~/.ssh && cat >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
   ```
3. 再 `ssh <帳號>@<節點 IP>` 一次，不用打 LDAP 密碼就是設好了(有設金鑰密碼的話，問的是金鑰密碼)。

- 私鑰(沒有 `.pub` 的那個檔)只留在自己的電腦，不要放到節點或 NAS。
- 金鑰檔不是預設名稱時:`ssh` 加 `-i 私鑰路徑`;`ssh-copy-id -i` 和 Windows 那行開頭的 `type` 改成自己的 `.pub` 路徑。

### NAS 連不上時(30 天期限)

NAS 正常時，密碼和公鑰都照常用。NAS 連不上時(停機、網路斷線)才有下面的限制，每台節點分開算:

- **SSH 公鑰**:最近 30 天內、NAS 連得到時，曾在**這台**用公鑰或密碼登入過，才登得進去。平常用公鑰登入就會自動重新起算，不用另外打密碼。
- **密碼**:最近 30 天內、NAS 連得到時，曾在這台**用密碼**登入過才行。只用公鑰的人，斷線時改用密碼會被拒絕，請照常用公鑰。
- **sudo** 要打密碼，所以照密碼的期限。希望 NAS 斷線時也能 sudo 的人，每 3～4 週在那台、NAS 正常時用密碼登入一次。設了公鑰的人要指定用密碼，否則還是會用公鑰:`ssh -o PubkeyAuthentication=no <帳號>@<節點 IP>`。
- NAS 斷線期間的登入不會延長期限;登入時會多等幾秒。
- 從沒在那台、NAS 連得到時登入過的人，斷線時登不進去，要等 NAS 恢復。
- NAS 剛恢復的約 1 小時內，密碼可能還照斷線時的規則：剛改的新密碼可能還不能用，舊密碼可能還能用。
- 被管理員移出可登入的群組後，NAS 正常時馬上不能登入。

## 從外部(公司)連入

不開放。公司網路連不進實驗室，要用節點請在實驗室網路裡連線。

## 資料夾

| 路徑 | 內容 | 誰能用 | 在哪裡 |
|---|---|---|---|
| `~/nas-home` | 個人資料夾 | 自己(見下方注意) | NAS 上，**每台節點看到的是同一份**;等於 NAS 網頁上的 `home` |
| `~/nas-lab-share` | 內部共用資料夾 | 部分伺服器使用者群組(不是每個能登入節點的帳號;管理員設定了群組限制時,不在其中的沒有這個連結) | NAS 上，每台節點同一份 |
| `~/nas-public-share` | 對外共用資料夾 | 所有 LDAP 帳號 | NAS 上，每台節點同一份;不放內部資料 |
| 家目錄其他位置 | — | 自己;管理員看得到 | **只存在這一台**,節點重灌會消失 |

- 要留的資料放 `~/nas-home`、`~/nas-lab-share` 或 `~/nas-public-share`。
- 從自己的電腦傳檔：用 `scp`、`sftp` 連到節點放進 `~/nas-home`,或用 NAS 網頁的 File Station。用 Windows 網路芳鄰、macOS 的 `smb://` 連 NAS 不能用 LDAP 帳號登入，不要一直重試(失敗太多次可能會被暫時封鎖)。
- 節點上的家目錄只有自己和管理員進得去，其他使用者進不去。不要自己 `chmod 700 ~`(管理員會進不去，協助排除問題時看不到)。
- **不要放敏感資料**(密碼、私鑰、個資)。節點和 NAS 的管理員讀得到 `~/nas-home` 和節點上的家目錄。
- `~/nas-home`、`~/nas-lab-share`、`~/nas-public-share` 是連到 NAS 的連結(NFS 即時存取，不是同步),第一次登入節點時自動建立。
- `~/nas-home` 不存在時，**不要自己建同名資料夾**(那只是這台的本機資料夾，不在 NAS 上)。新帳號在 NAS 建好個人資料夾之前，登入節點不會有 `~/nas-home`。一般由管理員處理;也可以自己登入 NAS 網頁一次，下次登入節點就會出現。還是沒有就找管理員。
- NAS 重開機或斷線時，正在讀寫 `~/nas-home` 與共用資料夾的程式會停住，通常 NAS 回來後會自動繼續;重要的資料仍要自己另外備份。這段期間能不能登入節點，照[30 天期限](#nas-連不上時30-天期限)。

## docker

節點上的 docker 是**每個人自己的**(rootless docker):直接打 `docker`,**不用 sudo**,也不用加群組。不是每台都有 docker,哪幾台沒有以管理員公告為準。

第一次使用，確認能用:

```sh
docker run --rm hello-world
```

看到 `Hello from Docker!` 就可以用了。第一次在某台執行時，會先自動啟動你自己的 docker,多等幾秒。

用 NAS 上的資料(容器裡的 `/data` 就是 `~/nas-home`;只讀不寫時在 `dst=/data` 後面加 `,readonly`):

```sh
docker run --rm --mount type=bind,src="$HOME/nas-home/",dst=/data ubuntu:24.04 ls /data
```

- 每個人、每台節點的 image 和容器各自分開：其他使用者不能用自己的 docker 操作你的容器(節點管理員仍然可以);你也要在每台自己 `docker pull`。
- image 存在節點的本機硬碟，不在家目錄、也不在 NAS。
- 不要加 `-u $(id -u):$(id -g)`(帳號編號超出容器能用的範圍，會失敗)。映像檔預設不是 root、又要讀寫掛進去的 NAS 資料夾時，加 `--user 0:0`。
- 容器裡的 root 對應到你自己的帳號，存取掛進去的檔案時大致等於你本人;容器裡用其他使用者(非 root)時，對應到的是另一組編號，可能沒有權限讀寫掛進去的檔案。容器裡也沒有你在節點上的其他群組，需要群組權限的共用資料夾(例如 `~/nas-lab-share`)在容器裡可能讀不到。
- 長時間的工作用 `docker run -d …` 在背景跑,`docker ps` 看狀態、`docker logs 容器名稱` 看輸出、`docker stop 容器名稱` 停止。預設登出後容器會繼續跑(管理員可能對個別帳號關掉)。
- 不用的容器用 `docker rm 容器名稱` 刪除，不用的 image 用 `docker image rm image名稱` 刪除。
- 限制:
  - 主機這邊的 port 要 1024 以上(例如 `-p 80:80` 不行，改用 `-p 8080:80`;容器裡的 port 不受限制)。
  - 目前節點的 docker 版本,`--network host` 看不到節點真正的網卡;ROS 2 跨機器的自動探索(multicast)不通。
  - 不要自己跑 `dockerd-rootless-setuptool.sh`(會用自己的設定蓋掉節點的，image 改存到家目錄;已經跑過就刪掉 `~/.config/systemd/user/docker.service` 再執行 `systemctl --user daemon-reload && systemctl --user restart docker`(會停掉自己正在跑的容器),或找管理員),也不要在 `~/.config/docker/daemon.json` 設 `data-root`(docker 會起不來)。
- 直接連 docker socket 的工具(VS Code 等 IDE、程式庫)要自己設 `DOCKER_HOST`;在終端機打 `docker` 指令(包括 fish)不用設。先在節點執行一次 `docker info`(會啟動你的 docker),再設:
  - bash / zsh:`export DOCKER_HOST=unix:///run/user/$(id -u)/docker.sock`
  - fish(給從 fish 啟動的工具用):`set -gx DOCKER_HOST unix:///run/user/(id -u)/docker.sock`
  - IDE 的設定欄位：把 `$(id -u)` 換成 `id -u` 印出的數字。
  - `docker` 指令本身不用設。
- `id` 看不到 `docker` 群組是正常的。
- 系統的 docker(`/run/docker.sock`)只給管理帳號與系統服務，一般帳號連不上。
- 要用自己的 docker 跑 GitLab CI，見[一般使用者自建 GitLab Runner](doc/gitlab-runner.md)。

### 清理 docker 空間

自己的 docker 不會自動清理，用久了建置快取和舊映像會占滿節點的硬碟，要自己定期清。在要清理的節點執行，不用 `sudo`:

```sh
docker-clean
```

- 會先列出目前用量和會刪的項目，輸入 `y` 才刪，直接按 Enter 就取消。
- **會刪**：建置快取、沒有名稱也沒有容器使用的映像。刪了之後，下次建置會比較慢。
- **不會動**：容器、volume、有名稱的映像。這些不用時請自己刪。
- 只清這一台、你自己的 docker，每台節點要各自執行。
- 找不到 `docker-clean` 時，可以用 [docker-clean.sh](ldap/docker-clean.sh) 裝在自己的目錄，只有自己能用，不用 `sudo`，裝完重新登入:

  ```sh
  bash docker-clean.sh install
  ```

- 看裝了哪個版本、會用到哪一份：`docker-clean status`。兩份都有時，通常會用自己目錄那份。兩份版本不同時，會顯示更新自己那份的指令。
- 移除自己那份：`docker-clean remove`。
- 連到實驗室主機時預設顯示英文。想看中文，加 `--lang zh`，或自己設定語言（例如 `export LC_MESSAGES=zh_TW.UTF-8`）。

## 看自己服務的紀錄

你自己的程式(例如 `systemctl --user` 啟動的服務)寫進系統的紀錄，用 `lab-journal` 看。不用 `sudo`,只看得到自己的:

```sh
lab-journal
```

只看某個服務(名稱換成你的服務):

```sh
lab-journal -u myapp
```

指定行數與時間(沒給行數時最多 200 行):

```sh
lab-journal -n 1000 --since "1 hour ago"
```

- 節點上的 `journalctl --user` 對實驗室帳號沒有權限，要用上面的指令。
- 容器的輸出用 `docker logs 容器名稱` 看。
- 不能持續追蹤(沒有 `-f`),要看新的就再執行一次。
- 只看得到這一台的。有些節點的紀錄只放在記憶體，重開機就清掉。

## GPU

在有 NVIDIA GPU 的 x86 節點，用 docker 跑:

```sh
docker run --rm --device nvidia.com/gpu=all ubuntu:24.04 nvidia-smi -L
```

列出 `GPU 0: …` 就可以用了。自己的映像檔一樣加 `--device nvidia.com/gpu=all`;只用其中一張時改成 `--device nvidia.com/gpu=0`(編號看 `nvidia-smi -L`)。

- **用 `--device nvidia.com/gpu=…`,不要用 `--gpus all`**:docker 版本早於 29.2(例如 29.1,目前部分節點是這樣)時`--gpus all` 會失敗，錯誤訊息有 `bpf_prog_query(BPF_CGROUP_DEVICE) failed: operation not permitted`。`docker version` 可看版本。
- 出現 `unresolvable CDI devices`:先確認自己沒有正在跑、不能中斷的容器，執行 `systemctl --user restart docker` 再試;還是不行就找管理員。
- 指定 `gpu=0` 也不是獨占，別人一樣能用同一張。用之前先 `nvidia-smi` 看哪張比較空。
- Jetson 的 GPU 用法還沒確認，要用時先問管理員。Jetson 上 `nvidia-smi` 看不到使用狀況，改用 `tegrastats`。
- 哪幾台有 GPU、要在哪個群組才能登入 GPU 節點，以管理員公告為準。

## 監控網頁

瀏覽器開 `https://<監控網頁名稱>`(Zabbix),用 LDAP 帳號密碼登入，可以看到每台機器的 CPU、記憶體、磁碟、網路。

- 只能在實驗室網路裡連線。
- 瀏覽器顯示憑證警告時，先匯入實驗室的 CA 再連，見 [ldap/README.md](ldap/README.md) 的 `trust-lab-ca-browser.sh`。

- 看得到哪些機器、能做什麼，依管理員設定的群組:

| 身分 | 能做什麼 |
|---|---|
| 管理員群組 | 看全部機器、管理設定 |
| 一般群組 | 只能看，只看得到自己能登入的機器。看不到問題清單，也不能新增儀表板 |
| 不在設定的群組 | 不能登入 |

- 群組變更後，下次登入或最慢約 1 小時內生效。
- 介面語言：右上角使用者 → Profile → Language。
- 監控網頁已提供;網址與哪個群組對應哪個角色，以管理員公告為準。

## 改密碼

**在 NAS 網頁改，節點上不能改**(節點上的 `passwd` 不能改 LDAP 密碼)。

1. 瀏覽器登入 NAS 網頁(網址問管理員)。第一次登入會先出現 QNAP 使用條款，同意後才能進入。
2. 右上角帳號 → **登入與安全性** → **密碼**。
3. 改完後，節點正常連得到 NAS 時就用新密碼。節點連不到 NAS、或 NAS 剛恢復時，照上面[30 天期限](#nas-連不上時30-天期限)的規則，可能還是要用舊密碼。
4. Wi-Fi 和監控網頁也用同一組密碼：手機、電腦存的 Wi-Fi 密碼要一起改，否則一直用舊密碼重試，會被當成登入失敗。改不了的話，照 [radius/guide/README.md](radius/guide/README.md) 重跑一鍵設定、重裝描述檔或手動新增網路，並再關一次這個網路的隨機 MAC;不要直接在 Wi-Fi 清單點這個網路輸入密碼。

忘記密碼：找管理員重設。

## 找管理員

- 開帳號、刪帳號
- 改群組(要 sudo、要用 GPU 節點、看監控網頁、要用 Wi-Fi)
- 登記 Wi-Fi 裝置的 MAC、換新裝置
- 忘記密碼
- 登入後沒有 `~/nas-home`、`~/nas-home` 打不開
- 節點清單、IP、NAS 網頁網址
