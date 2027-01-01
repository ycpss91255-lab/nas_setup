import fnmatch
import ipaddress
import json
import re
import sys


def fail(msg, code=2):
    sys.stderr.write(msg + "\n")
    sys.exit(code)


def read(path):
    with open(path, encoding="utf-8") as f:
        return f.read()


def sections(text):
    out, order, cur = {}, [], None
    for raw in text.splitlines():
        m = re.match(r"^\[(.+)\]\s*$", raw)
        if m:
            cur = m.group(1)
            out[cur] = {}
            order.append(cur)
            continue
        if cur is None or not raw.strip():
            continue
        k, sep, v = raw.partition("=")
        if sep:
            out[cur][k.strip()] = v.strip()
    return out, order


def iface_section(secs, ifname):
    for name, kv in secs.items():
        if kv.get("ifname") == ifname and "dhcp_ip_range_s" in kv:
            return name
    return None


def reservations(kv, ifname):
    raw = kv.get("reserved_ip", "")
    if not raw:
        return []
    try:
        items = json.loads(raw)
    except ValueError:
        fail("reserved_ip 不是 JSON")
    out = []
    for r in items:
        if r.get("ifname", ifname) != ifname:
            continue
        out.append((r.get("Device_name", ""), r.get("MAC_address", "").lower(), r.get("IP_address", "")))
    return out


def cmd_dhcp_parse(conf, ifname, old=None, new=None):
    secs, _ = sections(read(conf))
    name = iface_section(secs, ifname)
    if name is None:
        fail("找不到介面 %s 的 DHCP 設定" % ifname)
    kv = secs[name]
    print("section|%s" % name)
    print("range|%s|%s" % (kv.get("dhcp_ip_range_s", ""), kv.get("dhcp_ip_range_e", "")))
    print("mask|%s" % kv.get("dhcp_mask", ""))
    print("status|%s" % kv.get("dhcp_status", ""))
    for k in ("option_routers", "DNS_primary", "DNS_secondary"):
        v = kv.get(k, "")
        if re.match(r"^\d+\.\d+\.\d+\.\d+$", v) and v != "0.0.0.0":
            print("used|%s" % v)
    res = reservations(kv, ifname)
    unique = [r for r in res if r[0] != new or (old, *r[1:]) not in res]
    for col, label in ((0, "名稱"), (1, "MAC"), (2, "IP")):
        vals = [r[col] for r in (unique if col else res)]
        dup = sorted({v for v in vals if vals.count(v) > 1})
        if dup:
            fail("NAS 的 DHCP 保留裡%s重複:%s,請先在 NAS 網頁整理" % (label, ", ".join(dup)))
    for n, mac, ip in res:
        if not re.match(r"^[A-Za-z0-9._-]+$", n) or not re.match(r"^[0-9a-f]{2}(:[0-9a-f]{2}){5}$", mac) or not is_ip(ip):
            fail("NAS 的 DHCP 保留格式看不懂:%s %s %s" % (n, mac, ip))
        print("res|%s|%s|%s" % (n, mac, ip))


def cmd_dhcp_check(old, new, ifname, action, name, mac, ip):
    mac = mac.lower()
    os_, oo = sections(read(old))
    ns, no = sections(read(new))
    problems = []
    for s in sorted(set(oo) | set(no)):
        if s not in os_ or s not in ns:
            problems.append("[%s] 區段%s" % (s, "不見了" if s in os_ else "多出來"))
            continue
        for k in sorted(set(os_[s]) | set(ns[s])):
            if k == "reserved_ip":
                continue
            a, b = os_[s].get(k), ns[s].get(k)
            if a != b:
                problems.append("[%s] %s: %s -> %s" % (s, k, a, b))
        if os_[s].get("ifname") != ifname:
            if os_[s].get("reserved_ip", "") != ns[s].get("reserved_ip", ""):
                problems.append("[%s] reserved_ip 被改了" % s)
            continue
        before = set(reservations(os_[s], ifname))
        after = set(reservations(ns[s], ifname))
        entry = (name, mac, ip)
        if action.startswith("rename:"):
            expect = (before - {(action.split(":")[1], mac, ip)}) | {entry}
            if entry not in after or len(after) != len(reservations(ns[s], ifname)):
                problems.append("DHCP 改名失敗或保留重複")
        elif action == "add":
            expect = before | {entry}
            if entry not in after:
                problems.append("NAS 沒有寫入保留 %s %s %s" % entry)
        else:
            expect = before - {entry}
            if entry in after:
                problems.append("NAS 沒有拿掉保留 %s %s %s" % entry)
        for r in sorted(after - expect):
            if r != entry:
                problems.append("保留多了 %s %s %s" % r)
        for r in sorted(expect - after):
            if r != entry:
                problems.append("保留少了 %s %s %s" % r)
    if problems:
        print("\n".join(problems))
        sys.exit(1)


def host_block(name, mac, ip):
    return ["host %s {" % ip, '#dev_name "%s";' % name, "hardware ethernet %s;" % mac.lower(),
            "fixed-address %s;" % ip, "}"]


def cmd_dhcpd_candidate(conf, name, mac, ip):
    lines = read(conf).splitlines()
    idx = None
    for i in range(len(lines) - 1, -1, -1):
        if lines[i].strip() == "}":
            idx = i
            break
    if idx is None:
        fail("dhcpd 設定檔格式不認得(找不到結尾的 })")
    lines[idx:idx] = host_block(name, mac, ip)
    sys.stdout.write("\n".join(lines) + "\n")


def cmd_dhcpd_has(conf, mode, name, mac, ip):
    lines = [l.strip() for l in read(conf).splitlines()]
    block = host_block(name, mac, ip)
    if mode == "exact":
        for i in range(len(lines) - len(block) + 1):
            if lines[i:i + len(block)] == block:
                sys.exit(0)
        sys.exit(1)
    pats = ['#dev_name "%s";' % name, "host %s {" % ip, "fixed-address %s;" % ip]
    if mac:
        pats.append("hardware ethernet %s;" % mac.lower())
    for l in lines:
        if l in pats:
            print(l)
            sys.exit(0)
    sys.exit(1)


def is_ip(s):
    if not re.match(r"^(0|[1-9][0-9]{0,2})(\.(0|[1-9][0-9]{0,2})){3}$", s):
        return False
    try:
        ipaddress.IPv4Address(s)
        return True
    except ValueError:
        return False


def cmd_hosts_pairs(path):
    for raw in read(path).splitlines():
        f = raw.split("#", 1)[0].split()
        if len(f) < 2 or not is_ip(f[0]):
            continue
        for n in f[1:]:
            print("%s\t%s\t%d" % (f[0], n, len(f) - 1))


def entry_line(ip, fqdn, alias):
    return ip + " " * max(15 - len(ip), 1) + fqdn + "  " + alias


def cmd_dns_insert(path, ip, fqdn, alias):
    text = read(path)
    lines = text.splitlines()
    own = {fqdn, alias}
    hits = []
    for i, raw in enumerate(lines):
        f = raw.split("#", 1)[0].split()
        if len(f) >= 2 and f[0] == ip and own & set(f[1:]):
            if own <= set(f[1:]):
                sys.stdout.write(text)
                return
            if not set(f[1:]) <= own:
                fail("%s 那一行還有其他名稱，請手動處理:%s" % (fqdn, raw.strip()), 3)
            hits.append(i)
    if hits:
        notes = [lines[i].partition("#")[2].strip() for i in hits]
        note = " ".join(n for n in notes if n)
        lines[hits[0]] = entry_line(ip, fqdn, alias) + (" # " + note if note else "")
        lines = [raw for i, raw in enumerate(lines) if i not in hits[1:]]
        sys.stdout.write("\n".join(lines) + "\n")
        return
    key = int(ipaddress.IPv4Address(ip))
    pos = len(lines)
    while pos > 0 and not lines[pos - 1].strip():
        pos -= 1
    for i, raw in enumerate(lines):
        f = raw.split()
        if f and is_ip(f[0]) and int(ipaddress.IPv4Address(f[0])) > key:
            pos = i
            break
    lines.insert(pos, entry_line(ip, fqdn, alias))
    sys.stdout.write("\n".join(lines) + "\n")


def remove_name(path, name, alias):
    text = read(path)
    keep, removed = [], False
    own = {name, alias}
    for raw in text.splitlines():
        f = raw.split("#", 1)[0].split()
        if len(f) >= 2 and is_ip(f[0]) and own & set(f[1:]):
            if not set(f[1:]) <= own:
                fail("%s 那一行還有其他名稱，請手動處理:%s" % (name, raw.strip()), 3)
            removed = True
            continue
        keep.append(raw)
    if not removed:
        sys.stdout.write(text)
        return
    sys.stdout.write("\n".join(keep) + ("\n" if keep else ""))


HOST_RE = re.compile(r"^\s*(host|match)\b", re.I)


def is_header(line):
    return bool(HOST_RE.match(line))


def is_option(line):
    t = line.strip()
    return bool(t) and not t.startswith("#")


def block_end(lines, i):
    j = i + 1
    while j < len(lines) and not is_header(lines[j]):
        j += 1
    return j


def options(lines, i):
    return [k for k in range(i + 1, block_end(lines, i)) if is_option(lines[k])]


def body(lines, i):
    return [lines[k].strip() for k in options(lines, i)]


def alias_hosts(lines, hp):
    out = []
    for i, l in enumerate(lines):
        m = re.match(r"^Host\s+(\S+)\s*$", l)
        if m and body(lines, i) == ["HostKeyAlias %s.%s" % (hp, m.group(1))]:
            out.append(m.group(1))
    return out


def group_lines(lines, sp, hp, extra=()):
    names = alias_hosts(lines, hp) + list(extra)
    out = []
    for i, l in enumerate(lines):
        m = re.match(r"^Host\s+(.+?)\s*$", l)
        if not m:
            continue
        toks = m.group(1).split()
        if any(t.startswith(sp + ".") or t.startswith("!") for t in toks):
            continue
        if not any(re.match(r"^User\s", b) for b in body(lines, i)):
            continue
        if any(fnmatch.fnmatchcase(n, t) for t in toks for n in names):
            out.append(i)
    return out


def bare_indexes(lines, sp):
    bare = re.compile(r"^Host %s\.[A-Za-z0-9._-]+\s*$" % re.escape(sp))
    return [i for i, l in enumerate(lines) if bare.match(l) and not options(lines, i)]


MATCH_RE = re.compile(r"^Match\s+originalhost\s+(\S+)\s+user\s+(\S+)\s*$")


def key_rule(lines, g):
    gb = body(lines, g)
    if any(re.match(r"^IdentityFile\s", b, re.I) for b in gb):
        return None
    user = [b.split(None, 1)[1] for b in gb if re.match(r"^User\s", b)][0]
    rules = []
    for i, l in enumerate(lines):
        m = MATCH_RE.match(l)
        if m and user in m.group(2).split(",") and any(re.match(r"^IdentityFile\s", b, re.I) for b in body(lines, i)):
            rules.append(i)
    if len(rules) != 1:
        fail("ssh 設定的共用 Host 行沒有 IdentityFile,給 %s 金鑰的「Match originalhost ... user ...」規則應該剛好一條，找到 %d 條，請手動處理" % (user, len(rules)))
    return rules[0]


def rule_hosts(line):
    return MATCH_RE.match(line).group(1).split(",")


def set_rule_hosts(lines, r, hosts):
    m = MATCH_RE.match(lines[r])
    lines[r] = "Match originalhost %s user %s" % (",".join(hosts), m.group(2))


def cmd_ssh_add(path, sp, hp, name):
    lines = read(path).splitlines()
    named = "Host %s.%s" % (sp, name)
    idx = bare_indexes(lines, sp)
    if not any(lines[i].strip() == named for i in idx):
        if not idx:
            fail("ssh 設定裡找不到「Host %s.<名稱>」的清單，不知道要加在哪裡" % sp)
        lines.insert(idx[-1] + 1, named)
    short = "Host %s" % name
    want = "HostKeyAlias %s.%s" % (hp, name)
    have = [i for i, l in enumerate(lines) if l.strip() == short]
    if have:
        if body(lines, have[0]) != [want]:
            fail("ssh 設定已經有「%s」,內容和預期不同，請手動確認" % short)
    else:
        last = None
        for i, l in enumerate(lines):
            m = re.match(r"^Host\s+(\S+)\s*$", l)
            if m and body(lines, i) == ["HostKeyAlias %s.%s" % (hp, m.group(1))]:
                k = options(lines, i)[0]
                last = (k, re.match(r"^(\s*)", lines[k]).group(1))
        if last is None:
            fail("ssh 設定裡找不到「Host <名稱> / HostKeyAlias %s.<名稱>」的範例" % hp)
        lines[last[0] + 1:last[0] + 1] = [short, last[1] + want]
    groups = group_lines(lines, sp, hp)
    if len(groups) != 1:
        fail("ssh 設定裡共用短名稱的 Host 行應該只有一行，找到 %d 行" % len(groups))
    g = groups[0]
    if not any(fnmatch.fnmatchcase(name, t) for t in lines[g].split()[1:]):
        lines[g] = lines[g].rstrip() + " " + name
    r = key_rule(lines, g)
    if r is not None:
        hosts = rule_hosts(lines[r])
        if "!" + name in hosts:
            fail("ssh 設定的 Match 規則排除了 %s,請手動處理:%s" % (name, lines[r].strip()))
        if not any(fnmatch.fnmatchcase(name, t) for t in hosts if not t.startswith("!")):
            set_rule_hosts(lines, r, hosts + [name])
    sys.stdout.write("\n".join(lines) + "\n")


def cmd_ssh_remove(path, sp, hp, name):
    lines = read(path).splitlines()
    named = "Host %s.%s" % (sp, name)
    drop = {i for i in bare_indexes(lines, sp) if lines[i].strip() == named}
    short = "Host %s" % name
    want = "HostKeyAlias %s.%s" % (hp, name)
    managed = False
    for i, l in enumerate(lines):
        if l.strip() == short:
            if body(lines, i) != [want]:
                fail("ssh 設定的「%s」還有其他設定，請手動處理" % short)
            managed = True
            drop.add(i)
            drop.update(options(lines, i))
    groups = []
    if managed:
        groups = [g for g in group_lines(lines, sp, hp) if name in lines[g].split()[1:]]
        if len(groups) > 1:
            fail("ssh 設定裡有 %d 行共用的 Host 行都有 %s,請手動處理" % (len(groups), name))
    if managed:
        allg = group_lines(lines, sp, hp, (name,))
        if len(allg) == 1:
            r = key_rule(lines, allg[0])
            if r is not None and name in rule_hosts(lines[r]):
                rest = [t for t in rule_hosts(lines[r]) if t != name]
                if not rest:
                    fail("拿掉 %s 之後 Match 規則的清單會變空，請手動處理:%s" % (name, lines[r].strip()))
                set_rule_hosts(lines, r, rest)
    for g in groups:
        toks = lines[g].split()[1:]
        if name in toks:
            rest = [t for t in toks if t != name]
            if not rest:
                fail("拿掉 %s 之後共用的 Host 行會變空，請手動處理:%s" % (name, lines[g].strip()))
            lines[g] = "Host " + " ".join(rest)
    out = [l for i, l in enumerate(lines) if i not in drop]
    sys.stdout.write("\n".join(out) + "\n" if out else "")


def cmd_ssh_listed(path, sp, hp, name):
    lines = read(path).splitlines()
    users = set()
    for g in group_lines(lines, sp, hp, (name,)):
        users.update(b.split(None, 1)[1] for b in body(lines, g) if re.match(r"^User\s", b))
    for i, l in enumerate(lines):
        m = MATCH_RE.match(l)
        if m and users & set(m.group(2).split(",")) and name in m.group(1).split(","):
            print(l.strip())
            sys.exit(0)
    sys.exit(1)


def cmd_combo_body(action, ifname, name, mac, ip):
    print(json.dumps({"interface_setting": {}, "vswitch_dhcpd": {}, "dhcpd": {}, "enable_dhcpd": {},
                      "reserved_ip": [{"action": action, "dhcp_interface": ifname, "device_name": name,
                                       "reserved_ip": ip, "reserved_mac": mac.lower()}],
                      "clear_client": {}}))


def err_codes(v):
    if isinstance(v, list) and len(v) == 1 and isinstance(v[0], dict):
        error = v[0]
        if str(error.get("err_code")) == "-2" and any(
                re.fullmatch(r"duplicate[ _-]+mac(?:[ _-]+address)?|mac(?:[ _-]+address)?[ _-]+(?:duplicate|already exists)",
                             str(error.get(key, "")).strip(), re.I) for key in ("desc", "message", "data")):
            return "duplicate MAC"
    codes = []
    if isinstance(v, dict):
        v = [v]
    if isinstance(v, list):
        for d in v:
            if isinstance(d, dict) and re.match(r"^-?\d+$", str(d.get("err_code", ""))):
                codes.append(str(d.get("err_code")))
    return "err_code " + (",".join(codes) if codes else "不明")


def cmd_issue_no():
    raw = sys.stdin.read().strip()
    try:
        v = json.loads(raw)
    except ValueError:
        v = raw
    if isinstance(v, dict):
        v = v.get("issue_no", v.get("data", ""))
    if isinstance(v, list):
        print(err_codes(v))
        sys.exit(3)
    v = str(v).strip().strip('"')
    if not re.match(r"^\d+$", v):
        sys.exit(1)
    print(v)


def cmd_asd_result():
    raw = sys.stdin.read().strip()
    if raw in ("", "0", '"0"'):
        sys.exit(2)
    if raw in ("timeout", '"timeout"'):
        sys.exit(4)
    try:
        v = json.loads(raw)
    except ValueError:
        print("回應不是 JSON")
        sys.exit(1)
    if isinstance(v, str):
        try:
            v = json.loads(v)
        except ValueError:
            print("回應不是 JSON")
            sys.exit(1)
    if isinstance(v, list) and v and all(isinstance(d, dict) and str(d.get("err_code")) == "0" for d in v):
        sys.exit(0)
    print(err_codes(v))
    sys.exit(1)


def rename_config(kind, path, old, new, ip, domain, prefix, ssh_prefix):
    names = {old: new, old + "." + domain: new + "." + domain,
             prefix + "." + old: prefix + "." + new, ssh_prefix + "." + old: ssh_prefix + "." + new}
    seen = set()

    def replace(m):
        key = m[0].lstrip("!")
        seen.add(key)
        return m[0][:len(m[0]) - len(key)] + names.get(key, key)

    def patterns(value):
        return re.sub(r"[^\s,\x22']+", replace, value)

    def match_field(m):
        field, value = m.groups()
        return field + patterns(value)

    out = []
    for line in read(path).splitlines(True):
        body, sep, comment = line.partition("#")
        parts = body.split()
        if parts and kind in ("dns", "hosts"):
            if set(parts[1:]).intersection(set(names) | set(names.values())):
                if parts[0] != ip:
                    fail(f"{path}: {old} 或 {new} 指向其他 IP {parts[0]}")
                body = patterns(body)
        elif parts and kind == "ssh":
            if parts[0].lower() in ("host", "hostkeyalias", "hostname"):
                head = re.match(r"\s*\S+\s*", body)[0]
                body = head + patterns(body[len(head):])
            elif parts[0].lower() == "match":
                body = re.sub(r"(?i)\b(originalhost\s+)(\S+)", match_field, body)
        elif parts and kind == "list":
            if parts[0] in (old, new) and parts[1:] != [ssh_prefix + "." + parts[0]]:
                fail(f"主機清單目標不符: {body}")
            body = patterns(body)
        out.append(body + sep + comment)
    if kind in ("ssh", "list") and seen.intersection(names) and seen.intersection(names.values()):
        fail(f"{path}: {new} 已被使用")
    if kind == "dns" and not {old + "." + domain, new + "." + domain} & seen:
        fail(f"DNS 找不到 {old} 或 {new}")
    sys.stdout.write("".join(out))


CMDS = {
    "rename": (rename_config, 8),
    "dhcp-rename-parse": (cmd_dhcp_parse, 4),
    "dhcp-parse": (cmd_dhcp_parse, 2),
    "dhcp-check": (cmd_dhcp_check, 7),
    "dhcpd-candidate": (cmd_dhcpd_candidate, 4),
    "dhcpd-has": (cmd_dhcpd_has, 5),
    "hosts-pairs": (cmd_hosts_pairs, 1),
    "dns-insert": (cmd_dns_insert, 4),
    "dns-remove": (remove_name, 3),
    "ssh-add": (cmd_ssh_add, 4),
    "ssh-remove": (cmd_ssh_remove, 4),
    "ssh-listed": (cmd_ssh_listed, 4),
    "combo-body": (cmd_combo_body, 5),
    "issue-no": (cmd_issue_no, 0),
    "asd-result": (cmd_asd_result, 0),
}

if __name__ == "__main__":
    if len(sys.argv) < 2 or sys.argv[1] not in CMDS:
        fail("用法:hostcfg.py <%s> ..." % "|".join(sorted(CMDS)))
    fn, n = CMDS[sys.argv[1]]
    args = sys.argv[2:]
    if len(args) != n:
        fail("%s 需要 %d 個參數" % (sys.argv[1], n))
    fn(*args)
