import contextlib
import io
import ipaddress
import os
import re
import sys

import hostcfg

DNS = "dns/lab.hosts"
TABLE = "network/README.md"
ACCESS = "access/hosts.csv"


def stop(msg):
    hostcfg.fail("%s，請手動處理" % msg, 3)


def load(root, name):
    with open(os.path.join(root, name), encoding="utf-8", newline="") as f:
        return f.read()


def save(root, name, text):
    with open(os.path.join(root, name), "w", encoding="utf-8", newline="") as f:
        f.write(text)


def cells(line):
    return [c.strip() for c in line.strip().strip("|").split("|")]


def names(cell):
    return [n.strip() for n in re.sub(r"[(（][^)）]*[)）]", "", cell).split("、")]


def row(name, mac, ip, date):
    return "| %s | 待補 | %s | %s | NAS 保留 | %s 加入 |" % (name, mac, ip, date)


def table(lines):
    for i, line in enumerate(lines):
        head = cells(line)
        if line.startswith("|") and "MAC" in head and "IP" in head and head[0].startswith("名稱"):
            end = i + 2
            while end < len(lines) and lines[end].startswith("|"):
                end += 1
            return i + 2, end, head.index("MAC"), head.index("IP")
    stop("%s 找不到有名稱、MAC、IP 欄位的設備表" % TABLE)


def dns_pairs(text):
    for raw in text.splitlines():
        f = raw.split("#", 1)[0].split()
        if len(f) > 1 and hostcfg.is_ip(f[0]):
            yield f[0], f[1:]


def rewrite_dns(root, fn, *args):
    out = io.StringIO()
    with contextlib.redirect_stdout(out):
        fn(os.path.join(root, DNS), *args)
    save(root, DNS, out.getvalue())


def add(root, name, mac, ip, date, fqdn, alias):
    for have, hosts in dns_pairs(load(root, DNS)):
        own = {fqdn, alias} & set(hosts)
        if own and have != ip:
            stop("正本的 %s 是 %s，和 %s 不同" % (name, have, ip))
        if have == ip and not own:
            stop("正本的 %s 已經給 %s" % (ip, hosts[0]))
    rewrite_dns(root, hostcfg.cmd_dns_insert, ip, fqdn, alias)
    lines = load(root, TABLE).split("\n")
    start, end, cm, ci = table(lines)
    pos = end
    for i in range(start, end):
        c = cells(lines[i])
        if name in names(c[0]):
            if c[ci] != ip or c[cm].lower() != mac:
                stop("正本設備表的 %s 是 %s %s，和 %s %s 不同" % (name, c[cm], c[ci], mac, ip))
            return
        if c[ci] == ip or c[cm].lower() == mac:
            stop("正本設備表的 %s %s 已經給 %s" % (mac, ip, c[0]))
        if pos == end and hostcfg.is_ip(c[ci]) and ipaddress.IPv4Address(c[ci]) > ipaddress.IPv4Address(ip):
            pos = i
    lines.insert(pos, row(name, mac, ip, date))
    save(root, TABLE, "\n".join(lines))


def rename(root, old, new, pairs):
    text = load(root, DNS)
    lines = load(root, TABLE).split("\n")
    start, end, _, _ = table(lines)
    access = load(root, ACCESS).split("\n")
    first = [a.split(",", 1)[0] for a in access]
    have = {h for _, hosts in dns_pairs(text) for h in hosts}
    listed = {n for x in lines[start:end] for n in names(cells(x)[0])} | set(first)
    if have & set(pairs.values()) or new in listed:
        if have & set(pairs) or old in listed:
            stop("正本同時有 %s 和 %s" % (old, new))
        return
    if not have & set(pairs) and old not in listed:
        stop("正本找不到 %s" % old)
    for a, b in pairs.items():
        text = re.sub(r"(?m)^([^#\n]*\s)%s(?!\S)" % re.escape(a), lambda m, b=b: m.group(1) + b, text)
    save(root, DNS, text)
    for i in range(start, end):
        head, sep, rest = lines[i][1:].partition("|")
        if old in names(head):
            head = re.sub(r"[(（][^)）]*[)）]|(?<![\w-])%s(?![\w-])" % re.escape(old),
                          lambda m: new if m.group() == old else m.group(), head)
            lines[i] = "|" + head + sep + rest
    save(root, TABLE, "\n".join(lines))
    save(root, ACCESS, "\n".join(new + a[len(old):] if f == old else a for a, f in zip(access, first)))


def remove(root, name, fqdn, alias):
    for _, hosts in dns_pairs(load(root, DNS)):
        if {fqdn, alias} & set(hosts) and not set(hosts) <= {fqdn, alias}:
            stop("正本 DNS 清單的 %s 那一行還有其他名稱" % name)
    lines = load(root, TABLE).split("\n")
    start, end, _, _ = table(lines)
    hit = [i for i in range(start, end) if name in names(cells(lines[i])[0])]
    if any(len(names(cells(lines[i])[0])) > 1 for i in hit):
        stop("正本設備表的 %s 那一列還有其他名稱" % name)
    rewrite_dns(root, hostcfg.remove_name, fqdn, alias)
    save(root, TABLE, "\n".join(x for i, x in enumerate(lines) if i not in hit))
    access = load(root, ACCESS).split("\n")
    save(root, ACCESS, "\n".join(a for a in access if a.split(",", 1)[0] != name))


def check(live, root):
    def norm(text):
        return {"%s %s" % (ip, " ".join(hosts)) for ip, hosts in dns_pairs(text)}
    with open(live, encoding="utf-8") as f:
        a = norm(f.read())
    b = norm(load(root, DNS))
    for x in sorted(a - b):
        print("只有 NAS 有:%s" % x)
    for x in sorted(b - a):
        print("只有正本有:%s" % x)
    sys.exit(1 if a != b else 0)


def main(cmd, root, domain, prefix, *args):
    def own(n):
        return "%s.%s" % (n, domain), "%s.%s" % (prefix, n)
    if cmd == "rename":
        rename(root, args[0], args[1], dict(zip(own(args[0]), own(args[1]))))
        return
    if cmd == "remove":
        remove(root, args[0], *own(args[0]))
        return
    date, hosts = args[0], args[1:]
    for i in range(0, len(hosts), 3):
        name, mac, ip = hosts[i:i + 3]
        if cmd == "add":
            add(root, name, mac, ip, date, *own(name))
        else:
            print("%s 加一行:%s" % (DNS, hostcfg.entry_line(ip, *own(name))))
            print("%s 加一列:%s" % (TABLE, row(name, mac, ip, date)))


if __name__ == "__main__":
    if sys.argv[1] == "check":
        check(*sys.argv[2:])
    main(*sys.argv[1:])
