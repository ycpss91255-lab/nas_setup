import json
import socket
import socketserver
import sys
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

root = Path(sys.argv[1])
state = root / "state"
secret = (root / "password").read_text().strip()


def user(uid, name, directory, role, groups):
    return dict(userid=uid, username=name, userdirectoryid=directory, roleid=role, groups=groups)


def initial():
    groups = [
        dict(usrgrpid=str(i), name=name, users_status=str(int(i == 4)), gui_access={0: "1", 5: "3"}.get(i, "0"))
        for i, name in enumerate(["Local", "LDAP lab", "LDAP team", "LDAP admins", "Disabled", "API service", "Guests"])
    ]
    users = [
        user("1", "Admin", "0", "19", ["0"]),
        user("2", "guest", "0", "1", ["0"]),
        user("3", "zbx-provision", "0", "20", ["5"]),
        user("4", "cat", "8", "1", ["1", "2"]),
        user("5", " CAT", "8", "1", ["1", "2"]),
        user("6", "Cat ", "8", "1", ["1", "2"]),
        user("7", "example", "8", "1", ["1"]),
    ]
    tokens = [
        dict(tokenid=str(i), name=name, userid=owner, creator_userid=creator, status="0")
        for i, (name, owner, creator) in enumerate([
            ("mine", "4", "1"), ("spaced", "5", "5"), ("trailing", "6", "1"),
            ("delegated", "7", "5"), ("protected", "3", "4"), ("unrelated", "7", "1")
        ], 11)
    ]
    return dict(user=users, token=tokens, usergroup=groups, authentication=dict(authentication_type="1",
                ldap_userdirectoryid="8", saml_auth_enabled="1", saml_jit_status="1", http_auth_enabled="1"),
                script=[dict(name="Script1")], action=[dict(name="Action1")],
                report=[dict(name="Report1")], connector=[dict(name="Connector1")],
                role=[dict(roleid=i, type=i, name="User role" if i == "1" else "Role " + i) for i in "123"] +
                     [dict(roleid="19", type="3", name="Example admin"),
                      dict(roleid="20", type="3", name="Provisioner"), dict(roleid="21", type="1", name="Guest role")],
                userdirectory=[dict(userdirectoryid="8", name="LDAP", idp_type="1", search_filter=""),
                               dict(userdirectoryid="9", name="Other", idp_type="1", search_filter="custom")],
                dashboard=[dict(dashboardid="21", name="ExampleBoard", userid="5")],
                map=[dict(sysmapid="22", name="ExampleMap", userid="6")],
                calls=[], fail={}, after={}, races=0, operator="Admin", sessions=[])


def many(value):
    return value if isinstance(value, list) else [value]


def project(row, fields):
    return row.copy() if fields == "extend" else {k: row[k] for k in fields if k in row}


def get_rows(d, table, p):
    filters = dict(p.get("filter") or {})
    for key in ("userid", "roleid", "userdirectoryid", "usrgrpid", "tokenid", "dashboardid", "sysmapid"):
        if key + "s" in p:
            filters[key] = p[key + "s"]
    result = []
    for row in d[table]:
        if any(str(row.get(k)) not in list(map(str, many(v))) for k, v in filters.items()):
            continue
        item = project(row, p.get("output", "extend"))
        item.pop("groups", None)
        if table == "user":
            if "selectUsrgrps" in p:
                item["usrgrps"] = [project(g, p["selectUsrgrps"]) for g in d["usergroup"]
                                   if g["usrgrpid"] in row["groups"]]
            if "selectRole" in p:
                role = next((r for r in d["role"] if r["roleid"] == row["roleid"]), {})
                item["role"] = project(role, p["selectRole"])
        if table == "usergroup":
            members = [u for u in d["user"] if row["usrgrpid"] in u["groups"]]
            for option, key in (("selectUsers", "users"), ("selectHostGroupRights", "hostgroup_rights"),
                                ("selectTemplateGroupRights", "templategroup_rights"), ("selectTagFilters", "tag_filters")):
                item.pop(key, None)
                if option in p:
                    rows = members if key == "users" else row.get(key, [])
                    fields = p[option]
                    item[key] = str(len(rows)) if fields == "count" else [project(r, fields) for r in rows]
        result.append(item)
    return result


def dispatch(d, method, p, auth):
    safe = dict(p, password="hidden") if method == "user.login" else p
    if method == "user.update":
        safe = {k: "hidden" if "passwd" in k else v for k, v in p.items()}
    d["calls"].append([method, safe])
    count = sum(m == method for m, _ in d["calls"])
    if d["fail"].get(method) == count or d.get("fail_next") == method:
        if d.get("fail_next") == method:
            del d["fail_next"]
        reason = "injected " + method
        if method == "user.login":
            reason += " " + secret
        raise ValueError(d.get("reason", reason))
    if method == "userdirectory.get" and d.get("change_after_preflight"):
        d["locked_reads"] = d.get("locked_reads", 0) + 1
        if d["locked_reads"] == 2:
            d["userdirectory"][0]["search_filter"] = d["change_after_preflight"]
    if method == "apiinfo.version":
        return "8.0.0"
    if method == "user.login":
        if p["username"] != d["operator"] or p["password"] != secret:
            raise ValueError("invalid credentials")
        session = "example-session"
        d["sessions"].append(session)
        if p.get("userData"):
            return dict(next(u for u in d["user"] if u["username"] == d["operator"]), sessionid=session)
        return session
    if auth not in d["sessions"]:
        raise ValueError("Not authorized.")
    if method == "user.logout":
        d["sessions"].remove(auth)
        return True
    table, action = method.split(".")
    if method == "authentication.get":
        return project(d["authentication"], p.get("output", "extend"))
    if method == "authentication.update":
        d["authentication"].update(p)
        return list(p)
    if method == "user.update":
        u = next(u for u in d["user"] if u["userid"] == p["userid"])
        if "passwd" in p:
            if u["username"] == d["operator"]:
                if p["passwd"] != secret or p.get("current_passwd") != secret:
                    raise ValueError("current_passwd")
                d["sessions"].clear()
            elif len(p["passwd"]) < 16 or p["passwd"] == secret:
                raise ValueError("passwd")
        else:
            u.update(roleid=p["roleid"], groups=[g["usrgrpid"] for g in p["usrgrps"]])
        return {"userids": [u["userid"]]}
    if method == "usergroup.update":
        next(g for g in d["usergroup"] if g["usrgrpid"] == p["usrgrpid"]).update(p)
        return {"usrgrpids": [p["usrgrpid"]]}
    if method == "userdirectory.delete":
        if any(r.get("userdirectoryid") in p for r in d["usergroup"] + d["user"]):
            raise ValueError("directory in use")
        d["userdirectory"] = [r for r in d["userdirectory"] if r["userdirectoryid"] not in p]
        return {"userdirectoryids": p}
    if method == "usergroup.create":
        group, = many(p)
        if any(g["name"] == group["name"] for g in d["usergroup"]):
            raise ValueError("duplicate group")
        uid = str(d.get("next_group", 80))
        d["next_group"] = int(uid) + 1
        d["usergroup"].append(dict(usrgrpid=uid, name=group["name"], users_status=group.get("users_status", "0"), gui_access="0"))
        d.update(d.pop("on_lock", {}))
        return {"usrgrpids": [uid]}
    if method == "usergroup.delete":
        uid, = map(str, p)
        group = next(g for g in d["usergroup"] if g["usrgrpid"] == uid)
        d["usergroup"].remove(group)
        return {"usrgrpids": [uid]}
    if action == "get":
        return get_rows(d, table, p)
    if action == "update" and table in ("userdirectory", "dashboard", "map"):
        key = "sysmapid" if table == "map" else table + "id"
        ids = []
        for change in many(p):
            row = next(r for r in d[table] if r[key] == str(change[key]))
            if table == "userdirectory":
                if len(change.get("search_filter", "")) > 255 or "bind_password" in change:
                    raise ValueError("invalid directory update")
            if table != "userdirectory" or not d.get("ignore_filter"):
                row.update(change)
            ids.append(row[key])
        return {key + "s": ids}
    ids = list(map(str, p))
    if method == "token.delete":
        d["token"] = [t for t in d["token"] if t["tokenid"] not in ids]
        return {"tokenids": ids}
    if method == "user.provision":
        for u in d["user"]:
            if u["userid"] in ids:
                directory = d["userdirectory"][0]
                blocked = (u["userdirectoryid"] == directory["userdirectoryid"]
                           and directory.get("user_ref_attr") == "uid"
                           and directory.get("group_filter") == "(&(memberUid=%{user})(memberUid=%{ref}))"
                           and "(uid=" + u["username"].strip().casefold() + ")" in directory["search_filter"])
                u["groups"] = d["after"].get(u["userid"], ["4"] if blocked else u["groups"])
                if u["groups"] == ["4"]:
                    u["roleid"] = "0"
        d.update(d.pop("on_provision", {}))
        return {"userids": ids}
    if method == "user.delete":
        if any(r["userid"] in ids for t in ("map", "dashboard") for r in d[t]):
            raise ValueError("object owner")
        d["user"] = [u for u in d["user"] if u["userid"] not in ids]
        d["token"] = [t for t in d["token"] if t["userid"] not in ids]
        for token in d["token"]:
            if token["creator_userid"] in ids:
                token["creator_userid"] = "0"
        if d["races"] and not any(u["username"].strip().casefold() == "cat" for u in d["user"]):
            uid = str(100 + d["races"])
            d["races"] -= 1
            d["user"].append(user(uid, " cAt ", "8", "1", ["1"]))
            d["token"].append(dict(tokenid=uid, name="late", userid=uid, creator_userid=uid, status="0"))
            d["map"].append(dict(sysmapid=uid, name="late", userid=uid))
        return {"userids": ids}
    raise ValueError(method)


class API(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        d = json.loads(state.read_text())
        reply = dict(jsonrpc="2.0", id=req["id"])
        method = req["method"]
        try:
            reply["result"] = dispatch(d, method, req["params"], self.headers.get("Authorization", "").removeprefix("Bearer "))
        except (ValueError, KeyError, StopIteration, TypeError) as exc:
            reply["error"] = dict(code=-32602, message="Invalid params.", data=str(exc))
        state.write_text(json.dumps(d))
        if d.get("disconnect") == method:
            return
        body = json.dumps(reply).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class Receiver(socketserver.StreamRequestHandler):
    def handle(self):
        for line in self.rfile:
            with (root / "messages").open("ab") as log:
                log.write(line)


state.write_text(json.dumps(initial()))
(root / "messages").touch()
address = ("127.0.0.1", 0)
with HTTPServer(address, API) as api, socketserver.ThreadingTCPServer(address, Receiver) as logs, socket.socket() as closed:
    closed.bind(address)
    threading.Thread(target=logs.serve_forever, daemon=True).start()
    (root / "ports.tmp").write_text(f"{api.server_port} {logs.server_address[1]} {closed.getsockname()[1]}\n")
    (root / "ports.tmp").rename(root / "ports")
    api.serve_forever()
