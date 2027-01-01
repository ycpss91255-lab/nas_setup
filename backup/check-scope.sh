#!/usr/bin/env bash
set -euo pipefail

usage() {
    cat <<'EOF'
用法：bash check-scope.sh --nas <SSH 目標>

唯讀檢查 NAS 上每個容器用到的 Container 資料夾，是否都在 HBS3 備份來源裡。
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
    "$docker" inspect -f "{{\$n := .Name}}{{range .Mounts}}{{\$n}} {{.Source}}{{println}}{{end}}" $ids || exit 1
    echo "== jobs"
    "$hbs/bin/sqlite3" "file:$hbs/cc3_config.db?mode=ro" "select value from jobs"
' > "$WORK/nas" </dev/null || { echo "讀不到 NAS 的容器或備份工作" >&2; exit 1; }

python3 - "$WORK/nas" <<'PY'
import json
import re
import sys

mounts, _, jobs = open(sys.argv[1]).read().partition("== jobs\n")
decoder = json.JSONDecoder()
sources = set()
failed = False
jobs = jobs.strip()
while jobs:
    job, end = decoder.raw_decode(jobs)
    jobs = jobs[end:].lstrip()
    if job.get("job_type", "backup") != "backup":
        continue
    sources.update(job["backup.source"])
    if not job["encrypt.enable"]:
        print(f"備份工作 {job['name']} 沒有開啟加密")
        failed = True
if not sources:
    sys.exit("找不到備份工作")

containers = set()
for line in mounts.splitlines():
    name, _, path = line.partition(" ")
    match = re.fullmatch(r"/share/(?:ZFS\d+_DATA/|CACHEDEV\d+_DATA/)?(Container(?:/.*)?)", path)
    if not match:
        continue
    containers.add(name)
    folder = match[1]
    if not any(folder == s or folder.startswith(s + "/") for s in sources):
        print(f"沒有備份 {name.lstrip('/')}：{path}")
        failed = True
if not containers:
    sys.exit("找不到使用 Container 資料夾的容器")
if failed:
    sys.exit(1)
print(f"備份範圍完整，共 {len(containers)} 個容器")
PY
