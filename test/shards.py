import collections
import json
import pathlib
import re
import subprocess
import sys

TEST = pathlib.Path(__file__).resolve().parent
HOSTS = {
    "cluster": (6, "x86-cpu-1", "ghcr.io/actions/actions-runner:2.338.2"),
    "github": (3, "ubuntu-latest", ""),
}
DEFAULT_SECONDS = 2


def listed():
    out = subprocess.run(["bash", TEST / "run.sh", "--list"], check=True, capture_output=True, text=True)
    return out.stdout.splitlines()


def plan(host, versions):
    count, runner, image = HOSTS[host]
    weights = {}
    for line in (TEST / "shard-seconds.txt").read_text().splitlines():
        seconds, path = line.split()
        weights[path] = int(seconds)
    files = listed()
    github_only = (TEST / "github-only.txt").read_text().split() if host == "cluster" else []
    missing = sorted(set(github_only) - set(files))
    if missing:
        sys.exit(f"::error::github-only.txt 裡的測試檔不存在:{' '.join(missing)}")
    shards = [[0, []] for _ in range(count)]
    for path in sorted(set(files) - set(github_only), key=lambda p: (-weights.get(p, DEFAULT_SECONDS), p)):
        shard = min(shards, key=lambda s: s[0])
        shard[0] += weights.get(path, DEFAULT_SECONDS)
        shard[1].append(path)
    entries = [(str(number), runner, image, sorted(paths, key=files.index)) for number, (_, paths) in enumerate(shards, 1)]
    if github_only:
        entries.append(("github", HOSTS["github"][1], HOSTS["github"][2], github_only))
    return {"include": [
        {"ubuntu": version, "shard": shard, "runner": where, "image": img, "files": " ".join(paths)}
        for version in versions
        for shard, where, img, paths in entries
    ]}


def check(matrix, versions):
    files = listed()
    expected = collections.Counter((v, f) for v in versions for f in files)
    actual = collections.Counter((e["ubuntu"], f) for e in matrix["include"] for f in e["files"].split())
    problems = [f"沒有分到:{v} {f}" for v, f in expected - actual]
    problems += [f"重複或多出來:{v} {f}" for v, f in actual - expected]
    problems += [f"沒有測試檔的一份:{e['ubuntu']} {e['shard']}" for e in matrix["include"] if not e["files"].split()]
    problems += [f"檔名有 shell 特殊字元或空白:{f}" for f in files if not re.fullmatch(r"[A-Za-z0-9_./-]+", f)]
    if not expected:
        problems.append("沒有找到任何測試檔")
    for problem in problems:
        print(f"::error::{problem}")
    return not problems


if __name__ == "__main__":
    command, target, versions = sys.argv[1], sys.argv[2], json.loads(sys.argv[3])
    if command == "plan":
        print(json.dumps(plan(target, versions)))
    elif command == "check":
        sys.exit(not check(json.loads(pathlib.Path(target).read_text()), versions))
    else:
        sys.exit(f"不認得的指令:{command}")
