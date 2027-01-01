#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
用法：bash check-scope.sh --nas <SSH 目標>

唯讀檢查 NAS 上每個容器的 compose 資料夾和掛載的共用資料夾，是否都在 HBS3 備份來源裡。
EOF
}

NAS=""
case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    --nas) NAS="${2:-}" ;;
esac
if [ $# -ne 2 ] || [ -z "$NAS" ] || [[ "$NAS" == -* ]]; then usage >&2; exit 2; fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
ssh -o BatchMode=yes "$NAS" '
    docker="$(getcfg container-station Install_Path -f /etc/config/qpkg.conf)/bin/docker"
    hbs="$(getcfg HybridBackup Install_Path -f /etc/config/qpkg.conf)/CloudConnector3"
    ids="$("$docker" ps -aq)" || exit 1
    echo "== mounts"
    "$docker" inspect -f "{{\$n := .Name}}{{range .Mounts}}{{\$n}} {{.Type}} {{.Source}}{{println}}{{end}}" $ids || exit 1
    dirs="$("$docker" inspect -f "{{.Name}} {{index .Config.Labels \"com.docker.compose.project.working_dir\"}}" $ids)" || exit 1
    echo "$dirs" |
        while read -r name dir; do
            path=""
            if [ -d "$dir" ]; then path="$(readlink -f "$dir")"; fi
            echo "$name compose $path"
        done
    echo "== jobs"
    "$hbs/bin/sqlite3" "file:$hbs/cc3_config.db?mode=ro" "select value from jobs"
' > "$WORK/nas" </dev/null || { echo "讀不到 NAS 的容器或備份工作" >&2; exit 1; }

python3 - "$WORK/nas" <<'PY'
from fnmatch import fnmatch
import json
import re
import sys

mounts, _, jobs = open(sys.argv[1]).read().partition("== jobs\n")
decoder = json.JSONDecoder()
sources = []
warnings = set()
failed = False


def report(message):
    global failed
    failed = True
    print(message)


def warn(message):
    if message not in warnings:
        warnings.add(message)
        print(message)


jobs = jobs.strip()
while jobs:
    job, end = decoder.raw_decode(jobs)
    jobs = jobs[end:].lstrip()
    if job["job_type"] != "backup" or "nas-backup" not in (job.get("backup.source") or []):
        continue
    if job["enable"] is not True or not any(x.get("type") == "cron" for x in job["schedule"] or []):
        report(f"備份工作 {job['name']} 停用或沒有排程，不採計它的來源")
        continue
    if job["encrypt.enable"] is not True:
        report(f"備份工作 {job['name']} 沒有開啟加密")
    if job.get("filter.hidden") is True:
        report(f"備份工作 {job['name']} 會略過隱藏檔")
    sources.append((job["backup.source"], job.get("filter.name.exclude") or []))
if not sources:
    report("沒有備份 nas-backup")

excluded = ["monitor-data/zabbix/postgres", "syslog"]
rebuildable = [
    "Container/welcome-mail/state",
    "Container/log-forwarder/state",
    "Container/syslog-watch/state",
    "Container/login-watch/state",
]


def inside(folder, parents):
    return any(folder == p or folder.startswith(p + "/") for p in parents)


containers = set()
composed = set()
for line in mounts.splitlines():
    if not line.startswith("/"):
        continue
    name, kind, path = line.split(" ", 2)
    containers.add(name)
    label = name.lstrip("/")
    if kind == "compose":
        composed.add(name)
    if kind == "volume":
        warn(f"提醒 {label} 使用 Docker volume，不在備份範圍")
        continue
    if kind == "compose" and not path:
        report(f"找不到 {label} 的 compose 資料夾")
        continue
    if not path.startswith("/share/"):
        if kind == "compose":
            report(f"沒有備份 {label}：{path}")
        continue
    folder = re.sub(r"^/share/(?:(?:ZFS|CACHEDEV)\d+_DATA/)?", "", path)
    filters = [patterns for roots, patterns in sources if inside(folder, roots)]
    if (not sources or len(filters) < len(sources)) and not inside(folder, excluded):
        report(f"沒有備份 {label}：{path}")
    for patterns in filters:
        if any(fnmatch(part, pattern) for part in folder.split("/") for pattern in patterns):
            message = f"{label} 的 {path} 會被篩選條件略過"
            if inside(folder, rebuildable):
                warn(f"提醒 {message}")
            else:
                report(message)
            break
for name in sorted(containers - composed):
    report(f"查不到 {name.lstrip('/')} 的 compose 資料夾")
if not containers:
    sys.exit("找不到容器")
if failed:
    sys.exit(1)
summary = f"備份範圍完整，共 {len(containers)} 個容器"
if warnings:
    summary += f"，另有 {len(warnings)} 個提醒"
print(summary)
PY
