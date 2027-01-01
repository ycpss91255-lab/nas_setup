# 一般使用者自建 GitLab Runner(rootless docker)

在節點上用自己的 rootless docker 跑 GitLab Runner，不用 sudo。以下用 bash，實測版本是 gitlab-runner v19.7.0、GitLab CE 19.7.0。

## 目錄

1. [前提](#前提)
2. [下載 runner 並驗證](#下載-runner-並驗證)
3. [在 GitLab 建立 runner 並註冊](#在-gitlab-建立-runner-並註冊)
4. [config.toml 設定(rootless docker)](#configtoml-設定rootless-docker)
5. [用 systemd --user 常駐](#用-systemd---user-常駐)
6. [.gitlab-ci.yml 範例](#gitlab-ciyml-範例)
7. [GPU job](#gpu-job)
8. [限制與注意事項](#限制與注意事項)
9. [移除](#移除)

## 前提

- 不是每台節點都有 docker，見 [USAGE.md 的 docker 說明](../USAGE.md#docker)。先在節點執行一次 `docker info`。如果 socket(`/run/user/$(id -u)/docker.sock`)還不存在，這個指令會啟動你自己的 docker。確認輸出的 Security Options 裡有 `rootless`。
- 節點預設已開 linger，管理員可能對個別帳號關掉。用 `loginctl show-user $USER -p Linger` 看，只有結果不是 `Linger=yes` 才需要找管理員。
- 在 GitLab 專案要有 Maintainer 以上的權限才能建立專案 runner。

## 下載 runner 並驗證

以下用 Linux amd64 版，執行檔和檢查碼都從 GitLab 官方下載。要用別的版本就改 `V`。

```bash
mkdir -p ~/gitlab-runner && cd ~/gitlab-runner
V=v19.7.0
B=https://gitlab-runner-downloads.s3.amazonaws.com/$V
curl -fsSL -o gitlab-runner-linux-amd64 $B/binaries/gitlab-runner-linux-amd64
curl -fsSL -o release.sha256 $B/release.sha256
awk '$2=="binaries/gitlab-runner-linux-amd64"{print $1"  gitlab-runner-linux-amd64"}' release.sha256 | sha256sum -c
```

確認 `sha256sum -c` 顯示 `OK` 再繼續。`release.sha256` 用 tab 分隔，裡面的檔名多了 `binaries/`，直接用 `grep ... | sha256sum -c` 會找不到檔案，所以上面用 `awk` 換成下載後的檔名。

```bash
mv gitlab-runner-linux-amd64 gitlab-runner && chmod +x gitlab-runner
./gitlab-runner --version
```

## 在 GitLab 建立 runner 並註冊

1. 到專案的 Settings → CI/CD → Runners → New project runner。
2. 填 tag(下面的範例用 `rootless`)，決定要不要勾 Run untagged jobs。建立後複製 `glrt-` 開頭的 token。
3. 把下面的 `<你的 GitLab>` 換成 GitLab 的網址(不含 `https://`)。執行到 `read -rs RUNNER_TOKEN` 時貼上 token，按 Enter(畫面上不會顯示，也不會寫進 shell history)，再執行其餘指令。

```bash
cd ~/gitlab-runner
read -rs RUNNER_TOKEN
./gitlab-runner register --non-interactive \
  --config ~/gitlab-runner/config.toml \
  --url "https://<你的 GitLab>" \
  --token "$RUNNER_TOKEN" \
  --name "$USER-$(hostname -s)" \
  --executor docker \
  --docker-image alpine:3.22 \
  --docker-host unix:///run/user/$(id -u)/docker.sock
chmod 600 config.toml
unset RUNNER_TOKEN
```

`config.toml` 裡有 runner 的認證 token，權限保持 600，不要放進 git。

## config.toml 設定(rootless docker)

打開 `~/gitlab-runner/config.toml`，保留註冊時寫入的網址和 token，對照下面的範例修改原有的設定。`<你的 uid>` 換成 `id -u` 顯示的數字。

**只有信任的專案才掛 socket。** 掛了以後，job 可以操作你自己的 docker，包括查看、刪除其他容器和 image。下面的範例不掛 socket，也不開 privileged，需要時再依後面的說明修改。

```toml
concurrent = 2

[[runners]]
  executor = "docker"
  [runners.docker]
    host = "unix:///run/user/<你的 uid>/docker.sock"
    image = "alpine:3.22"
    privileged = false
    volumes = ["/cache"]
```

- `host`:指向自己的 rootless socket。
- `privileged`:只有要跑 docker:dind 才改成 `true`。rootless 下的 privileged 只是容器內的 root，權限上限仍是你自己的帳號，不會變成主機 root。
- `volumes` 掛 socket:改成 `["/cache", "/run/user/<你的 uid>/docker.sock:/var/run/host-docker.sock"]`，讓 job 直接用你的 rootless docker build image(不用 dind)。**掛到 `/var/run/host-docker.sock`，不要掛到 `/var/run/docker.sock`**:這個 volume 也會掛進 services 容器，掛在 `/var/run/docker.sock` 會讓 dind 啟動失敗(`can't create unix socket /var/run/docker.sock: device or resource busy`)。
- 改 `config.toml` 後 runner 會自動重新載入，不用重啟。

## 用 systemd --user 常駐

先執行 `mkdir -p ~/.config/systemd/user`，再建立 `~/.config/systemd/user/gitlab-runner.service`，內容如下。

```ini
[Unit]
Description=GitLab Runner (user)
After=docker.service
Wants=docker.service

[Service]
ExecStart=%h/gitlab-runner/gitlab-runner run --config %h/gitlab-runner/config.toml --working-directory %h/gitlab-runner/work
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
```

```bash
mkdir -p ~/gitlab-runner/work
systemctl --user daemon-reload
systemctl --user enable --now gitlab-runner.service
systemctl --user status gitlab-runner
```

已實測開了 linger 後，登出時 runner 會繼續跑。重開機後的狀況未實測，請自己執行 `systemctl --user status gitlab-runner` 確認。

## .gitlab-ci.yml 範例

一般 job:

```yaml
hello:
  tags: [rootless]
  image: alpine:3.22
  script:
    - echo hello
    - uname -a
```

用主機的 rootless docker build image(需要上面的 socket volume):

```yaml
build-socket:
  tags: [rootless]
  image: docker:29.1-cli
  variables:
    DOCKER_HOST: unix:///var/run/host-docker.sock
  script:
    - docker build -t myimage:ci .
```

這樣 build 出來的 image 會留在你自己的 docker 裡，有名稱的 image 不用時要自己清，沒有名稱、沒有容器使用的超過 7 天會[自動清](../onboard/README.md#docker-空間清理)。`docker image prune` 會清掉你自己的 docker 裡沒有 tag 且沒有容器使用的 image，包括其他專案的。

用 docker:dind(需要 `privileged = true`):

```yaml
build-dind:
  tags: [rootless]
  image: docker:29.1-cli
  services:
    - name: docker:29.1-dind
      alias: docker
  variables:
    DOCKER_HOST: tcp://docker:2375
    DOCKER_TLS_CERTDIR: ""
  script:
    - for i in $(seq 1 20); do timeout 5 docker info >/dev/null 2>&1 && break; sleep 3; done
    - docker build -t myimage:ci .
```

`docker info` 要加 `timeout`，dind 沒起來時 docker info 會卡很久。

services(例如 redis、postgres):

```yaml
test-with-redis:
  tags: [rootless]
  image: redis:8.2-alpine
  services:
    - name: redis:8.2-alpine
      alias: cache
  script:
    - redis-cli -h cache ping
```

## GPU job

先照 [USAGE.md 的 GPU 說明](../USAGE.md#gpu)確認自己的 docker 能用 GPU。

在 runner 裡使用 GPU 的設定**尚未實測**，這裡先不提供寫法。`docker run` 的 `--device nvidia.com/gpu=all` 不能直接搬到 `config.toml` 的 `devices`。

建議另外註冊一個 runner，設 `gpu` tag，不勾 Run untagged jobs，讓需要 GPU 的 job 才用這個 tag。

## 限制與注意事項

| 項目 | 實測結果 |
|------|------|
| 一般 job(docker executor) | 可以。容器內是 root，實際對應到你自己的 uid |
| services | 可以 |
| 掛 rootless socket 做 docker build | 可以 |
| docker:dind，`privileged = false` | 不行，dind 啟動時 mount 權限不足 |
| docker:dind，`privileged = true` | 可以 |
| docker:dind-rootless | 不行，巢狀 user namespace 無法建立 uid 對應(newuidmap 失敗) |
| 對外開 port(`-p`) | 1024 以上可以，低於 1024 不行(rootless 不能綁特權 port) |
| `journalctl --user` 看 runner log | 一般使用者讀不到自己的 journal |

要看 runner 的 log 得另外寫檔。以下設定**未實測**，可以試著在上述 unit 的 `[Service]` 加這兩行，再執行 `systemctl --user daemon-reload` 和 `systemctl --user restart gitlab-runner`。

```ini
StandardOutput=append:%h/gitlab-runner/runner.log
StandardError=inherit
```

### 使用建議

- runner 吃的是你自己帳號的 CPU / 記憶體 / 磁碟，`concurrent` 不要開太大。
- job 用的 image、cache volume 都留在你自己的 docker。**`docker system prune` 也會刪掉你其他已停止的容器、沒有容器使用且沒有 tag 的 image、未使用的網路和 build cache**，執行前先確認。這個指令預設不清 volume。
- 不要把共用專案、不信任的 MR pipeline 接到掛了 socket 或 privileged 的 runner。

## 移除

先確認 `config.toml` 裡的 runner 都要取消註冊，且 `~/gitlab-runner` 裡沒有要保留的檔案。

```bash
cd ~/gitlab-runner
./gitlab-runner unregister --config ~/gitlab-runner/config.toml --all-runners
systemctl --user disable --now gitlab-runner.service
rm -f ~/.config/systemd/user/gitlab-runner.service
systemctl --user daemon-reload
rm -rf ~/gitlab-runner
```

`unregister` 不會刪掉在 GitLab 網頁上建立的 runner。最後到專案的 Settings → CI/CD → Runners 刪除這個 runner，token 才會失效。

要清 cache volume 時，先用 `docker volume ls` 確認。**下面這行會嘗試刪除自己 docker 裡所有名稱以 `runner-` 開頭的 volume**，可能連其他 runner 或其他容器之後還要用的資料也一起刪掉。不能確定全部都能刪就跳過。

```bash
docker volume ls -q | grep ^runner- | xargs -r docker volume rm
```
