#!/usr/bin/env python3
import base64
import hashlib
import os
import sys
import urllib.parse

ST = os.environ["FAKE_SW"]
FIX = os.environ.get("FAKE_FIX", os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures"))


def fixture(name):
    with open(os.path.join(FIX, name)) as f:
        return f.read()


def path_of(name):
    return os.path.join(ST, name)


def rd(name, default=""):
    p = path_of(name)
    if os.path.exists(p):
        with open(p) as f:
            return f.read()
    return default


def wr(name, value):
    with open(path_of(name), "w") as f:
        f.write(value)


def add(name, line):
    with open(path_of(name), "a") as f:
        f.write(line + "\n")


def flag(name):
    return os.path.exists(path_of(name))


def merge(a, b):
    out = []
    for i in range(max(len(a), len(b))):
        if i < len(a):
            out.append(a[i])
        if i < len(b):
            out.append(b[i])
    return "".join(out)


def login_page(err=""):
    return (
        "<!DOCTYPE html>\n<html>\n<body class=\"bodyBg\">\n"
        "<form name=\"login\" action=\"/login.cgi\" method=\"post\">\n"
        "<div class='pwdErrStyle'>" + err + "</div>\n"
        "<input type=hidden id='acptLang' value='en' disabled>"
        "<input type=hidden id='rand' value='" + rd("rand", "1667968378") + "' disabled>"
        "<div class=\"signin-button\"></div>\n</form>\n</body>\n</html>\n"
    )


def dashboard():
    ports = rd("ports", "1 No Speed\n2 1000M full\n3 100M full\n").splitlines()
    rows = []
    for line in ports:
        num, speed = line.split(" ", 1)
        rows.append(
            "<span class=\"port\" value=\"" + num + "\">\n<span>" + num + "</span></span></div>\n"
            "<div class=\"port_info\">\n<span>" + speed + "</span>\n"
            "<input type=\"hidden\" class=\"LinkedSpeed\" value=\"" + speed + "\">\n</div>\n"
        )
    return (
        "<!DOCTYPE html>\n<html class=\"home_html\">\n"
        "<input type=hidden name='hash' id='hash' value=\"" + rd("hash", "0123abcd4567ef89") + "\">\n"
        + "".join(rows) + "</html>\n"
    )


def cp_page():
    h = "" if flag("cp_nohash") else "<input type=hidden name='hash' id='hash' value=\"" + rd("cp_hash", rd("hash", "0123abcd4567ef89")) + "\">"
    return "<div class=\"clearfix\"><input id=\"oldPasswd\" type=\"password\"><input id=\"newPasswd\" type=\"password\"><input id=\"repeatPasswd\" type=\"password\">" + h + "</div>\n"


def main():
    args = sys.argv[1:]
    add("argv", " ".join(args))
    if flag("down") or (flag("down_after_change") and rd("changes")):
        sys.stderr.write("curl: (7) Failed to connect\n")
        return 7
    jar_in = jar_out = data = url = None
    i = 0
    while i < len(args):
        a = args[i]
        if a in ("-b", "--cookie"):
            jar_in = args[i + 1]
            i += 2
        elif a in ("-c", "--cookie-jar"):
            jar_out = args[i + 1]
            i += 2
        elif a in ("-m", "--max-time", "--noproxy"):
            i += 2
        elif a in ("--data-binary", "--data", "-d"):
            data = args[i + 1]
            i += 2
        elif a.startswith("-"):
            i += 1
        else:
            url = a
            i += 1
    body = None
    if data is not None:
        body = sys.stdin.read() if data == "@-" else data
    path = urllib.parse.urlparse(url).path
    add("requests", ("POST " if body is not None else "GET ") + path)
    if flag("fail_" + path.strip("/")):
        sys.stderr.write("curl: (22) The requested URL returned error: 500\n")
        return 22
    sid = rd("sid")
    cookie_ok = bool(sid) and jar_in and os.path.exists(jar_in) and ("SID\t" + sid) in open(jar_in).read()
    out = ""
    if path == "/login.cgi" and body is None:
        out = login_page()
        add("rands", rd("rand", "1667968378"))
    elif path == "/login.cgi":
        add("logins", body)
        rand = rd("rand", "1667968378")
        wr("rand", str(int(rand) + 7))
        if rd("rands").splitlines()[-1:] != [rand]:
            out = login_page("stale rand")
        sent = urllib.parse.parse_qs(body).get("password", [""])[0]
        if out:
            pass
        elif flag("locked"):
            out = login_page("Your account is temporarily locked. Try again in 5 minutes.")
        elif rd("login_err"):
            out = login_page(rd("login_err").strip())
        elif sent == hashlib.md5(merge(rd("pw"), rand).encode()).hexdigest():
            new_sid = "sid%d" % len(rd("logins").splitlines())
            wr("sid", new_sid)
            if jar_out:
                with open(jar_out, "w") as f:
                    f.write("# Netscape HTTP Cookie File\nswitch\tFALSE\t/\tFALSE\t0\tSID\t" + new_sid + "\n")
            wr("indexed", "")
            out = fixture("login-ok.html")
        else:
            out = login_page("Invalid Password")
    elif path == "/index.cgi":
        if cookie_ok:
            wr("indexed", sid)
            out = "<!DOCTYPE html>\n<html class=\"home_html\"><body></body></html>\n"
        else:
            out = login_page()
    elif path == "/dashboard.cgi":
        if not cookie_ok:
            out = login_page()
        elif rd("indexed") != sid:
            out = fixture("redirect-to-index.html")
        else:
            out = dashboard()
    elif path == "/changePassword.cgi":
        if not cookie_ok or flag("cp_login"):
            out = login_page()
        elif rd("indexed") != sid:
            out = fixture("redirect-to-index.html")
        else:
            out = cp_page()
    elif path == "/changeDefPwdCk.cgi":
        if cookie_ok and flag("default_pw"):
            wr("defck", sid)
            out = "<html><body><input type=\"hidden\" id=\"hashEle\" value=\"" + rd("def_hash", "fedcba9876543210") + "\"></body></html>\n"
        else:
            out = "<html><body></body></html>\n"
    elif path == "/change_password.cgi":
        add("changes", body)
        q = urllib.parse.parse_qs(body)
        if flag("default_pw") and (rd("defck") != sid or q.get("hash", [""])[0] != rd("def_hash", "fedcba9876543210")):
            sys.stderr.write("curl: (22) The requested URL returned error: 404\n")
            return 22
        if flag("default_pw"):
            q["hash"] = [rd("cp_hash", rd("hash", "0123abcd4567ef89"))]
        if not cookie_ok:
            out = "<html>" + login_page()
        elif q.get("hash", [""])[0] != rd("cp_hash", rd("hash", "0123abcd4567ef89")):
            out = "CHECK HASH FAILED"
        elif rd("change_resp"):
            out = rd("change_resp")
        elif base64.b64decode(q.get("oldPasswd", [""])[0]).decode() != rd("pw"):
            out = "INCORRECT"
        else:
            if not flag("keep_old"):
                wr("pw", base64.b64decode(q.get("newPasswd", [""])[0]).decode())
            if not flag("sticky_sid"):
                wr("sid", "")
            out = rd("success_text", "SUCCESS")
            if flag("reflect"):
                out = "<html>error " + body + "</html>"
    elif path == "/logout.cgi":
        if not flag("sticky_sid"):
            wr("sid", "")
        out = login_page()
    if path == "/change_password.cgi" and flag("lost_change"):
        sys.stderr.write("curl: (52) Empty reply from server\n")
        return 52
    sys.stdout.write(out)
    return 0


sys.exit(main())
