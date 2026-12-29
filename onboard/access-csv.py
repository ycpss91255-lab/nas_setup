import csv
import re
import sys

COL_HOST = "主機"
COL_HOST_ALIAS = "名稱"
SECRET_RE = re.compile(r"password|passwd|passphrase|pwd|secret|token|密碼|密码|口令|帳密", re.I)
COL_ALLOW = "允許登入"
COL_SUDO = "sudo"
COL_KEEP = "保留本機帳號"
COL_MANAGED = "納管"
SETTINGS = ("ADMIN_USER", "WIFI_GROUP", "EVERYONE_GROUP")
NAME_RE = re.compile(r"^[A-Za-z0-9._-]+$")
HOST_RE = re.compile(r"^(?=.{1,253}$)[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$")
SEP = "\x1f"
YES = {"yes", "true", "1", "y", "✓", "✔", "checked", "是"}
NO = {"no", "false", "0", "n", "unchecked", "否"}


def fail(msg):
    print(f"錯誤:{msg}", file=sys.stderr)
    sys.exit(1)


def norm(s):
    return " ".join((s or "").replace("\ufeff", "").replace("\u00a0", " ").split())


def split_multi(s):
    out = []
    for part in norm(s).split(","):
        part = norm(part)
        if part and part not in out:
            out.append(part)
    return out


def load_roles(path):
    roles, settings, matches = {}, {}, []
    with open(path, encoding="utf-8-sig") as f:
        for n, line in enumerate(f, 1):
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            if "=" not in line:
                fail(f"角色對照檔第 {n} 行格式不對(角色=群組[,群組]):{line}")
            key, val = (norm(x) for x in line.split("=", 1))
            if key.startswith("SSHD_MATCH:"):
                mhost = key.split(":", 1)[1]
                if not HOST_RE.match(mhost) or not val.lower().startswith("match "):
                    fail(f"角色對照檔第 {n} 行格式不對(SSHD_MATCH:主機=Match ...):{line}")
                matches.append((n, mhost, "Match " + val.split(" ", 1)[1] if " " in val else val))
                continue
            if key in settings or key in roles:
                fail(f"角色對照檔第 {n} 行的 {key} 重複")
            if "," in key:
                fail(f"角色對照檔第 {n} 行的角色名稱不能有逗號:{key}")
            if key in SETTINGS:
                if not val:
                    fail(f"角色對照檔第 {n} 行的 {key} 是空的")
                settings[key] = val
                continue
            groups = split_multi(val)
            if not key or not groups:
                fail(f"角色對照檔第 {n} 行缺少角色或群組:{line}")
            for g in groups:
                if not NAME_RE.match(g):
                    fail(f"角色 {key} 的群組名稱不合規則(不能有空白):{g}")
            roles[key] = groups
    if not roles:
        fail(f"角色對照檔沒有任何角色:{path}")
    if "ADMIN_USER" not in settings or not NAME_RE.match(settings["ADMIN_USER"]):
        fail("角色對照檔要有 ADMIN_USER(本機管理帳號名稱)")
    bad = {g.lower() for k, d in (("WIFI_GROUP", "lab-wifi"), ("EVERYONE_GROUP", "Domain Users")) for g in split_multi(settings.get(k, d))}
    for role, groups in roles.items():
        for g in groups:
            if g.lower() in bad:
                fail(f"角色 {role} 對應到 {g}。Wi-Fi 群組和所有 LDAP 帳號都有的群組不能放進主機登入或 sudo")
    return roles, settings, matches


def find_col(header, name):
    hits = [i for i, h in enumerate(header) if norm(h).lower() == name.lower()]
    if len(hits) > 1:
        fail(f"CSV 檔頭的「{name}」重複")
    return hits[0] if hits else None


def groups_for(roles, names, host, col):
    out = []
    for r in names:
        if r not in roles:
            fail(f"{host} 的「{col}」有不認得的角色:{r}(角色對照檔可用:{', '.join(roles)})")
        for g in roles[r]:
            if g not in out:
                out.append(g)
    return out


def read_rows(path):
    try:
        with open(path, encoding="utf-8-sig", newline="") as f:
            rows = list(csv.reader(f, strict=True))
    except (csv.Error, UnicodeDecodeError) as e:
        fail(f"CSV 格式錯誤:{path}:{e}")
    if not rows:
        fail(f"CSV 是空的:{path}")
    return rows


def parse_hosts(path, roles):
    rows = read_rows(path)
    header = rows[0]
    for h in header:
        if SECRET_RE.search(norm(h)):
            fail(f"CSV 有密碼類欄位「{norm(h)}」,不處理:{path}。請只匯出 Notion 的「主機權限」檢視，整個資料庫匯出會帶到帳密，不能放進 repo")
    idx = {}
    host_col = find_col(header, COL_HOST)
    if host_col is None:
        host_col = find_col(header, COL_HOST_ALIAS)
    if host_col is None:
        fail(f"CSV 缺少欄位「{COL_HOST}」(或 Notion 標題欄「{COL_HOST_ALIAS}」)(第一列是:{', '.join(norm(h) for h in header)})")
    idx[COL_HOST] = host_col
    for col in (COL_ALLOW, COL_SUDO):
        i = find_col(header, col)
        if i is None:
            fail(f"CSV 缺少欄位「{col}」(第一列是:{', '.join(norm(h) for h in header)})")
        idx[col] = i
    for col in (COL_KEEP, COL_MANAGED):
        idx[col] = find_col(header, col)
    out = []
    seen = set()
    for n, row in enumerate(rows[1:], 2):
        cell = lambda c: row[idx[c]] if idx[c] is not None and idx[c] < len(row) else ""
        if not any(norm(x) for x in row):
            continue
        if len(row) != len(header):
            fail(f"CSV 第 {n} 列的欄位數是 {len(row)},檔頭是 {len(header)}")
        host = norm(cell(COL_HOST))
        if not host:
            fail(f"CSV 第 {n} 列沒有主機名稱")
        if not HOST_RE.match(host):
            fail(f"CSV 第 {n} 列的主機名稱不合規則:{host}")
        if host.lower() in seen:
            fail(f"CSV 的主機重複:{host}")
        seen.add(host.lower())
        if idx[COL_MANAGED] is not None:
            m = norm(cell(COL_MANAGED)).lower()
            if m in NO:
                continue
            if m not in YES:
                fail(f"{host} 的「{COL_MANAGED}」看不懂:{cell(COL_MANAGED) or '<空白>'}(要是 Yes 或 No)")
        allow_roles = split_multi(cell(COL_ALLOW))
        if not allow_roles:
            fail(f"{host} 的「{COL_ALLOW}」是空的。sssd 的 simple 規則清單空白等於所有人都能登入，至少要有一個角色")
        sudo_roles = split_multi(cell(COL_SUDO))
        for r in sudo_roles:
            if r not in allow_roles:
                fail(f"{host} 的 sudo 角色 {r} 不在「{COL_ALLOW}」裡(不能登入就不能 sudo)")
        allow = groups_for(roles, allow_roles, host, COL_ALLOW)
        sudo = groups_for(roles, sudo_roles, host, COL_SUDO)
        keep = split_multi(cell(COL_KEEP))
        for k in keep:
            if not NAME_RE.match(k):
                fail(f"{host} 的「{COL_KEEP}」帳號名稱不合規則:{k}")
        out.append((host, allow, sudo, keep))
    return out, seen


def main():
    if len(sys.argv) not in (3, 5):
        fail("用法:access-csv.py CSV ROLES [舊的 CSV 允許拿掉的主機]")
    roles, settings, matches = load_roles(sys.argv[2])
    hosts, seen = parse_hosts(sys.argv[1], roles)
    if len(sys.argv) == 5:
        old, _ = parse_hosts(sys.argv[3], roles)
        allowed = {x.lower() for x in split_multi(sys.argv[4])}
        managed = {h.lower() for h, _, _, _ in hosts}
        missing = [h for h, _, _, _ in old if h.lower() not in managed and h.lower() not in allowed]
        if missing:
            fail(f"新的 CSV 少了原本納管的主機:{', '.join(missing)}。確定要拿掉就加 --allow-removed {','.join(missing)};否則檢查 Notion 是否漏了這幾列或沒勾「{COL_MANAGED}」")
    print(SEP.join(["#ADMIN_USER", settings["ADMIN_USER"]]))
    for host, allow, sudo, keep in hosts:
        print(SEP.join([host, ",".join(allow), ",".join(sudo), ",".join(keep)]))
    for n, mhost, val in matches:
        if mhost.lower() not in seen:
            fail(f"角色對照檔第 {n} 行的 SSHD_MATCH 指到 CSV 裡沒有的主機:{mhost}")
        print(SEP.join(["#SSHD_MATCH", mhost, val]))


main()
