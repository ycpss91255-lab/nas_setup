import base64
import json
import os
import re
import sys

STORE = os.environ["FAKE_LDAP"]
LOG = os.environ.get("FAKE_LDAP_LOG", "/dev/null")


def load():
    with open(STORE) as f:
        return json.load(f)


def save(db):
    with open(STORE, "w") as f:
        json.dump(db, f, indent=1, sort_keys=True)


def log(*a):
    with open(LOG, "a") as f:
        f.write(" ".join(a) + "\n")


def parse_filter(s):
    pos = 0

    def node():
        nonlocal pos
        assert s[pos] == "("
        pos += 1
        if s[pos] in "&|!":
            op = s[pos]
            pos += 1
            kids = []
            while s[pos] == "(":
                kids.append(node())
            assert s[pos] == ")"
            pos += 1
            return (op, kids)
        end = s.index(")", pos)
        a, v = s[pos:end].split("=", 1)
        pos = end + 1
        return ("=", a, v)

    return node()


def match(f, entry):
    if f[0] == "&":
        return all(match(k, entry) for k in f[1])
    if f[0] == "|":
        return any(match(k, entry) for k in f[1])
    if f[0] == "!":
        return not match(f[1][0], entry)
    _, a, v = f
    vals = [x for k, xs in entry.items() if k.lower() == a.lower() for x in xs]
    if v == "*":
        return bool(vals)
    rx = "^" + ".*".join(re.escape(p) for p in v.split("*")) + "$"
    flags = 0 if a.lower() == "memberuid" else re.I
    return any(re.match(rx, x, flags) for x in vals)


def opts(argv):
    o = {"args": []}
    i = 0
    while i < len(argv):
        a = argv[i]
        if a in ("-b", "-s", "-D", "-H", "-y", "-T", "-o", "-f", "-w"):
            o[a] = argv[i + 1]
            i += 2
        elif a.startswith("-"):
            o[a] = True
            i += 1
        else:
            o["args"].append(a)
            i += 1
    return o


def auth(o):
    if "-w" in o:
        log("PASSWORD-ON-CMDLINE")
    pw = open(o["-y"]).read() if "-y" in o else ""
    if pw != os.environ.get("FAKE_ADMIN_PW", "admin-pw"):
        print("ldap_bind: Invalid credentials (49)", file=sys.stderr)
        sys.exit(49)


def in_scope(dn, base, scope):
    if scope == "base":
        return dn.lower() == base.lower()
    return dn.lower() == base.lower() or dn.lower().endswith("," + base.lower())


def out(k, v):
    if v.isascii() and not v.startswith((" ", ":", "<")):
        print(f"{k}: {v}")
    else:
        print(f"{k}:: " + base64.b64encode(v.encode()).decode())


def search(argv):
    o = opts(argv)
    auth(o)
    log("search", *argv)
    db = load()
    base = o.get("-b", "")
    scope = o.get("-s", "sub")
    args = o["args"]
    flt = args[0] if args and args[0].startswith("(") else "(objectClass=*)"
    attrs = args[1:] if args and args[0].startswith("(") else args
    f = parse_filter(flt)
    fail = os.environ.get("FAKE_FAIL_FILTER")
    fail_now = bool(fail) and fail in flt
    found = False
    for dn in sorted(db):
        if not in_scope(dn, base, scope) or not match(f, db[dn]):
            continue
        found = True
        out("dn", dn)
        for k, vs in db[dn].items():
            if attrs and k.lower() not in [x.lower() for x in attrs] and "*" not in attrs:
                continue
            for v in vs:
                out(k, v)
        print()
        if fail_now:
            sys.stdout.flush()
            print("ldap_result: Can't contact LDAP server (-1)", file=sys.stderr)
            sys.exit(4)
    if not found and scope == "base":
        sys.exit(32)


def read_ldif(text):
    recs = []
    cur = []
    for line in text.splitlines():
        if line.strip() == "":
            if cur:
                recs.append(cur)
                cur = []
            continue
        cur.append(line)
    if cur:
        recs.append(cur)
    return recs


def kv(line):
    k, v = line.split(":", 1)
    if v.startswith(":"):
        return k.strip(), base64.b64decode(v[1:].strip()).decode()
    return k.strip(), v.strip()


def apply(text, default_add=False):
    db = load()
    for rec in read_ldif(text):
        _, dn = kv(rec[0])
        rest = rec[1:]
        ct = "add" if default_add else "modify"
        if rest and rest[0].lower().startswith("changetype:"):
            ct = kv(rest[0])[1]
            rest = rest[1:]
        if ct == "add":
            if dn in db:
                print("ldap_add: Already exists (68)", file=sys.stderr)
                sys.exit(68)
            e = {}
            for line in rest:
                k, v = kv(line)
                e.setdefault(k, []).append(v)
            db[dn] = e
        elif ct == "delete":
            if dn not in db:
                sys.exit(32)
            del db[dn]
        elif ct == "modify":
            if dn not in db:
                print("ldap_modify: No such object (32)", file=sys.stderr)
                sys.exit(32)
            e = db[dn]
            groups = []
            g = []
            for line in rest:
                if line.strip() == "-":
                    groups.append(g)
                    g = []
                else:
                    g.append(line)
            if g:
                groups.append(g)
            for g in groups:
                op, attr = kv(g[0])
                vals = [kv(x)[1] for x in g[1:]]
                cur = e.get(attr, [])
                if op == "add":
                    for v in vals:
                        if v in cur:
                            print("ldap_modify: Type or value exists (20)", file=sys.stderr)
                            sys.exit(20)
                    e[attr] = cur + vals
                elif op == "delete":
                    if not vals:
                        e.pop(attr, None)
                        continue
                    for v in vals:
                        if v not in cur:
                            print("ldap_modify: No such attribute (16)", file=sys.stderr)
                            sys.exit(16)
                    e[attr] = [x for x in cur if x not in vals]
                    if not e[attr]:
                        del e[attr]
                elif op == "replace":
                    e[attr] = vals
    save(db)


def modify(argv, default_add=False):
    o = opts(argv)
    auth(o)
    text = open(o["-f"]).read() if "-f" in o else sys.stdin.read()
    log("ldapadd" if default_add else "ldapmodify", *argv)
    with open(LOG + ".ldif", "a") as f:
        f.write(text + "\n")
    rc = int(os.environ.get("FAKE_MODIFY_RC", "0"))
    if rc:
        sys.exit(rc)
    apply(text, default_add)


def delete(argv):
    o = opts(argv)
    auth(o)
    log("ldapdelete", *argv)
    db = load()
    for dn in o["args"]:
        if dn not in db:
            sys.exit(32)
        del db[dn]
    save(db)


def passwd(argv):
    o = opts(argv)
    auth(o)
    log("ldappasswd", *argv)
    if "-s" in o:
        log("PASSWORD-ON-CMDLINE")
    db = load()
    dn = o["args"][-1]
    if dn not in db:
        sys.exit(32)
    new = open(o["-T"]).read()
    db[dn]["userPassword"] = ["{CRYPT}fake:" + new]
    save(db)


cmd = sys.argv[1]
{"search": search, "add": lambda a: modify(a, True), "modify": modify,
 "delete": delete, "passwd": passwd}[cmd](sys.argv[2:])
