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


def cmd_dhcp_parse(conf, ifname):
    secs, _ = sections(read(conf))
    name = iface_section(secs, ifname)
    if name is None:
        fail("找不到介面 %s 的 DHCP 設定" % ifname)
    kv = secs[name]
    print("section\t%s" % name)
    print("range\t%s\t%s" % (kv.get("dhcp_ip_range_s", ""), kv.get("dhcp_ip_range_e", "")))
    print("mask\t%s" % kv.get("dhcp_mask", ""))
    for k in ("option_routers", "DNS_primary", "DNS_secondary"):
        v = kv.get(k, "")
        if re.match(r"^\d+\.\d+\.\d+\.\d+$", v) and v != "0.0.0.0":
            print("used\t%s" % v)
    for n, mac, ip in reservations(kv, ifname):
        print("res\t%s\t%s\t%s" % (n, mac, ip))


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
        if action == "add":
            expect = before | {entry}
            if entry not in after:
                problems.append("NAS 沒有寫入保留 %s %s %s" % entry)
        else:
            expect = {r for r in before if r[1] != mac}
            if any(r[1] == mac for r in after):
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


def entry_line(ip, fqdn):
    return ip + " " * max(15 - len(ip), 1) + fqdn


def cmd_dns_insert(path, ip, fqdn):
    text = read(path)
    lines = text.splitlines()
    for raw in lines:
        f = raw.split()
        if len(f) == 2 and f[0] == ip and f[1] == fqdn:
            sys.stdout.write(text)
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
    lines.insert(pos, entry_line(ip, fqdn))
    sys.stdout.write("\n".join(lines) + "\n")


def remove_name(path, name):
    text = read(path)
    keep, removed = [], False
    for raw in text.splitlines():
        f = raw.split("#", 1)[0].split()
        if len(f) >= 2 and is_ip(f[0]) and name in f[1:]:
            if f[1:] != [name]:
                fail("%s 那一行還有其他名稱，請手動處理:%s" % (name, raw.strip()), 3)
            removed = True
            continue
        keep.append(raw)
    if not removed:
        sys.stdout.write(text)
        return
    sys.stdout.write("\n".join(keep) + ("\n" if keep else ""))


def cmd_wsh_add(path, ip, name):
    text = read(path)
    for raw in text.splitlines():
        f = raw.split()
        if len(f) == 2 and f[0] == ip and f[1] == name:
            sys.stdout.write(text)
            return
    if text and not text.endswith("\n"):
        text += "\n"
    sys.stdout.write(text + "%s\t%s\n" % (ip, name))


def indented(line):
    return line[:1] in (" ", "\t")


def block_end(lines, i):
    j = i + 1
    while j < len(lines) and indented(lines[j]):
        j += 1
    return j


def group_lines(lines, sp):
    out = []
    for i, l in enumerate(lines):
        m = re.match(r"^Host\s+(.+?)\s*$", l)
        if not m:
            continue
        toks = m.group(1).split()
        if len(toks) < 2 or any(t.startswith(sp + ".") for t in toks):
            continue
        if any(re.match(r"^\s+User\s", b) for b in lines[i + 1:block_end(lines, i)]):
            out.append(i)
    return out


def bare_indexes(lines, sp):
    bare = re.compile(r"^Host %s\.[A-Za-z0-9._-]+\s*$" % re.escape(sp))
    return [i for i, l in enumerate(lines) if bare.match(l) and (i + 1 >= len(lines) or not indented(lines[i + 1]))]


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
        i = have[0]
        if [b.strip() for b in lines[i + 1:block_end(lines, i)]] != [want]:
            fail("ssh 設定已經有「%s」,內容和預期不同，請手動確認" % short)
    else:
        alias_re = re.compile(r"^(\s+)HostKeyAlias\s+%s\.(\S+)\s*$" % re.escape(hp))
        last = None
        for i, l in enumerate(lines):
            m = alias_re.match(l)
            if m and i > 0 and lines[i - 1].strip() == "Host %s" % m.group(2):
                last = (i, m.group(1))
        if last is None:
            fail("ssh 設定裡找不到「Host <名稱> / HostKeyAlias %s.<名稱>」的範例" % hp)
        lines[last[0] + 1:last[0] + 1] = [short, last[1] + want]
    groups = group_lines(lines, sp)
    if len(groups) != 1:
        fail("ssh 設定裡共用的短名稱 Host 行應該只有一行，找到 %d 行" % len(groups))
    g = groups[0]
    if not any(fnmatch.fnmatchcase(name, t) for t in lines[g].split()[1:]):
        lines[g] = lines[g].rstrip() + " " + name
    sys.stdout.write("\n".join(lines) + "\n")


def cmd_ssh_remove(path, sp, hp, name):
    lines = read(path).splitlines()
    named = "Host %s.%s" % (sp, name)
    drop = {i for i in bare_indexes(lines, sp) if lines[i].strip() == named}
    lines = [l for i, l in enumerate(lines) if i not in drop]
    short = "Host %s" % name
    want = "HostKeyAlias %s.%s" % (hp, name)
    i = 0
    while i < len(lines):
        if lines[i].strip() == short:
            j = block_end(lines, i)
            if [b.strip() for b in lines[i + 1:j]] != [want]:
                fail("ssh 設定的「%s」還有其他設定，請手動處理" % short)
            del lines[i:j]
            continue
        i += 1
    for g in group_lines(lines, sp):
        toks = lines[g].split()[1:]
        if name in toks:
            lines[g] = "Host " + " ".join(t for t in toks if t != name)
    sys.stdout.write("\n".join(lines) + "\n" if lines else "")


def cmd_combo_body(action, ifname, name, mac, ip):
    print(json.dumps({"interface_setting": {}, "vswitch_dhcpd": {}, "dhcpd": {}, "enable_dhcpd": {},
                      "reserved_ip": [{"action": action, "dhcp_interface": ifname, "device_name": name,
                                       "reserved_ip": ip, "reserved_mac": mac.lower()}],
                      "clear_client": {}}))


def cmd_issue_no():
    raw = sys.stdin.read().strip()
    try:
        v = json.loads(raw)
    except ValueError:
        v = raw
    if isinstance(v, dict):
        v = v.get("issue_no", v.get("data", ""))
    v = str(v).strip().strip('"')
    if not re.match(r"^\d+$", v):
        print(raw[:300])
        sys.exit(1)
    print(v)


def cmd_asd_result():
    raw = sys.stdin.read().strip()
    if raw in ("", "0", '"0"'):
        sys.exit(2)
    try:
        v = json.loads(raw)
    except ValueError:
        print(raw[:300])
        sys.exit(1)
    if isinstance(v, str):
        try:
            v = json.loads(v)
        except ValueError:
            print(v[:300])
            sys.exit(1)
    if isinstance(v, list) and v and all(str(d.get("err_code")) == "0" for d in v if isinstance(d, dict)):
        sys.exit(0)
    print(json.dumps(v, ensure_ascii=False)[:300])
    sys.exit(1)


CMDS = {
    "dhcp-parse": (cmd_dhcp_parse, 2),
    "dhcp-check": (cmd_dhcp_check, 7),
    "dhcpd-candidate": (cmd_dhcpd_candidate, 4),
    "dhcpd-has": (cmd_dhcpd_has, 5),
    "hosts-pairs": (cmd_hosts_pairs, 1),
    "dns-insert": (cmd_dns_insert, 3),
    "dns-remove": (remove_name, 2),
    "wsh-add": (cmd_wsh_add, 3),
    "wsh-remove": (remove_name, 2),
    "ssh-add": (cmd_ssh_add, 4),
    "ssh-remove": (cmd_ssh_remove, 4),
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
