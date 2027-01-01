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

{
    ssh -o BatchMode=yes "$NAS" '
    docker="$(getcfg container-station Install_Path -f /etc/config/qpkg.conf)/bin/docker"
    hbs="$(getcfg HybridBackup Install_Path -f /etc/config/qpkg.conf)/CloudConnector3"
    ids="$("$docker" ps -aq)" || exit 1
    binds="$("$docker" inspect -f "{{\$n := .Name}}{{range .Mounts}}{{\$n}} {{.Type}} {{.Source}}{{println}}{{end}}" $ids)" || exit 1
    dirs="$("$docker" inspect -f "{{.Name}} {{index .Config.Labels \"com.docker.compose.project.working_dir\"}}" $ids)" || exit 1
    echo "== mounts"
    {
        printf "%s\n" "$binds"
        printf "%s\n" "$dirs" |
        while read -r name dir; do
            path=""
            if [ -d "$dir" ]; then path="$(readlink -f "$dir")"; fi
            printf "%s compose %s\n" "$name" "$path"
        done
    } | while read -r name kind path; do
        [ -n "$name" ] || continue
        printf "%s %s %s\n" "$name" "$kind" "$path"
        case "$kind:$path" in
            bind:/share/*|compose:/*) ;;
            *) continue ;;
        esac
        base=/share
        case "$path" in
            /share/ZFS[0-9]*_DATA/*|/share/CACHEDEV[0-9]*_DATA/*)
                rest=${path#/share/}
                base="/share/${rest%%/*}" ;;
        esac
        pg="$base/monitor-data/zabbix/postgres"
        logs="$base/syslog"
        case "$path" in "$pg"|"$pg"/*|"$logs"|"$logs"/*) continue ;; esac
        {
            find "$path" -maxdepth 4 \( -path "$pg" -o -path "$logs" \) -prune -o -type d -print 2>&1 ||
                printf "== failed\n"
        } | sed "s/^/scan /" || exit 1
    done || exit 1
    echo "== jobs"
    "$hbs/bin/sqlite3" "file:$hbs/cc3_config.db?mode=ro" "select ifnull(nullif(trim(value),\"\"),\"null\") from jobs" 2>/dev/null
    ' </dev/null && printf "\n== done\n"
} | python3 - 3<&0 <<'PY'
from fnmatch import fnmatch
import json
import re
import sys

with open(3, encoding="utf-8", errors="surrogateescape") as stream:
    mounts, _, jobs = stream.read().partition("== jobs\n")
if not jobs.endswith("\n== done\n"):
    sys.exit("讀不到 NAS 的容器或備份工作")
jobs = jobs[:-len("\n== done\n")].strip()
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


def partial_name(data):
    if not data.startswith("{"):
        return "名稱不明"
    data = data[1:].lstrip()
    try:
        while data:
            key, end = decoder.raw_decode(data)
            data = data[end:].lstrip()
            if not data.startswith(":"):
                break
            value, end = decoder.raw_decode(data[1:].lstrip())
            if key == "name" and isinstance(value, str):
                return value
            data = data[end:].lstrip()
            if not data.startswith(","):
                break
            data = data[1:].lstrip()
    except (ValueError, RecursionError):
        pass
    return "名稱不明"


def strings(value):
    return isinstance(value, list) and all(isinstance(item, str) for item in value)


while jobs:
    try:
        job, end = decoder.raw_decode(jobs)
    except (ValueError, RecursionError):
        sys.exit(f"備份工作 {partial_name(jobs)} 的 JSON 損壞")
    jobs = jobs[end:].lstrip()
    if not isinstance(job, dict):
        sys.exit("備份工作名稱不明，JSON 格式錯誤")
    if job.get("job_type") != "backup":
        continue
    name = job.get("name")
    if not isinstance(name, str):
        name = "名稱不明"
    hidden = job.get("filter.hidden")
    patterns = job.get("filter.name.exclude")
    invalid = []
    if not strings(job.get("backup.source")):
        invalid.append("backup.source")
    if "filter.hidden" not in job or (hidden is not None and not isinstance(hidden, bool)):
        invalid.append("filter.hidden")
    if "filter.name.exclude" not in job or (patterns is not None and not strings(patterns)):
        invalid.append("filter.name.exclude")
    if invalid:
        report(f"備份工作 {name} 缺少欄位或型別錯誤：{'、'.join(invalid)}")
        continue
    if "nas-backup" not in job["backup.source"]:
        continue
    schedule = job.get("schedule")
    if job.get("enable") is not True or not isinstance(schedule, list) or not any(
        isinstance(x, dict) and x.get("type") == "cron" for x in schedule
    ):
        report(f"備份工作 {name} 停用或沒有排程，不採計它的來源")
        continue
    if job.get("encrypt.enable") is not True:
        report(f"備份工作 {name} 沒有開啟加密")
    if hidden is True:
        report(f"備份工作 {name} 會略過隱藏檔")
    sources.append((job["backup.source"], patterns or []))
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


def relative(path):
    return re.sub(r"^/share/(?:(?:ZFS|CACHEDEV)\d+_DATA/)?", "", path)


skipped = set()
dated = set()


def check_filter(label, path, parts, filters, nested=False):
    if not any(filters):
        return
    folder = relative(path)
    if folder in skipped or inside(folder, excluded) or (nested and inside(folder, dated)):
        return
    if any(fnmatch(part, pattern) for patterns in filters for pattern in patterns for part in parts):
        message = f"{label} 的 {path} 會被篩選條件略過"
        if nested and re.match(r"backup-\d{8}(?!\d)", parts[-1]):
            dated.add(folder)
            warn(f"提醒 {message}")
            return
        skipped.add(folder)
        if inside(folder, rebuildable):
            warn(f"提醒 {message}")
        else:
            report(message)


containers = set()
composed = set()
missing = set()
uncovered = set()
unreadable = {}
for line in mounts.splitlines():
    if line.startswith("scan "):
        entry = line[5:]
        if entry == path:
            continue
        elif entry.startswith(path.rstrip("/") + "/"):
            check_filter(label, entry, [entry.rsplit("/", 1)[-1]], filters, True)
        elif entry == "== failed":
            if not scan_error:
                unreadable.setdefault(relative(path), (name, path, path))
        else:
            match = re.search(r"(/share/.*?)[’']?: ", entry)
            error = match.group(1) if match else path
            unreadable.setdefault(relative(error), (name, path, error))
            scan_error = True
        continue
    if not line.startswith("/"):
        continue
    name, kind, path = line.split(" ", 2)
    scan_error = False
    filters = []
    containers.add(name)
    label = name.lstrip("/")
    if kind == "compose":
        composed.add(name)
    if kind == "volume":
        warn(f"提醒 {label} 使用 Docker volume，不在備份範圍")
        continue
    if kind == "compose" and not path:
        missing.add(name)
        report(f"找不到 {label} 的 compose 資料夾")
        continue
    if not path.startswith("/share/"):
        if kind == "compose":
            report(f"沒有備份 {label}：{path}")
        continue
    folder = relative(path)
    filters = [patterns for roots, patterns in sources if inside(folder, roots)]
    if (not sources or len(filters) < len(sources)) and not inside(folder, excluded) and folder not in uncovered:
        uncovered.add(folder)
        report(f"沒有備份 {label}：{path}")
    check_filter(label, path, folder.split("/"), filters)
for name, root, error in unreadable.values():
    if inside(relative(error), skipped | dated):
        continue
    if error != root or name not in missing:
        report(f"提醒 讀不到資料夾：{error}")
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
