import json
import os
import re
import tempfile

KEYS = {"hostgroup": "groupid", "usergroup": "usrgrpid", "usermacro": "hostmacroid"}
COLLECTION_FIELDS = {
    "macros": ("macro", "value", "description", "type"),
    "medias": ("mediatypeid", "sendto", "active", "severity", "period"),
}
SELECT = {
    "host": {"selectHostGroups": ["groupid"], "selectParentTemplates": ["templateid"],
             "selectMacros": "extend", "selectInterfaces": "extend"},
    "template": {"selectMacros": "extend"},
    "user": {"selectMedias": "extend"},
    "dashboard": {"selectPages": "extend", "selectUsers": "extend", "selectUserGroups": "extend"},
    "role": {"selectRules": "extend"},
    "usergroup": {"selectHostGroupRights": "extend"},
    "userdirectory": {"selectProvisionGroups": "extend"},
    "action": {"selectFilter": "extend", "selectOperations": "extend", "selectRecoveryOperations": "extend"},
    "mediatype": {"selectMessageTemplates": "extend"},
    "item": {"selectPreprocessing": "extend"},
    "trigger": {"selectFunctions": "extend", "selectItems": ["itemid", "hostid", "key_"],
                "selectHosts": ["hostid", "host"], "selectTags": ["tag", "value"], "selectDependencies": ["triggerid"]},
}


def read(path):
    try:
        with open(path) as f:
            return json.load(f)
    except FileNotFoundError:
        return None


def clean(value):
    if isinstance(value, list):
        return [clean(v) for v in value]
    if isinstance(value, dict):
        return {k: clean(v) for k, v in value.items() if k not in (
            "dashboardid", "dashboard_pageid", "pageid", "widgetid", "widget_fieldid",
            "dashboard_userid", "dashboard_usrgrpid", "operationid", "actionid", "conditionid",
            "eval_formula", "mediaid", "hostmacroid", "userdirectory_idpgroupid", "item_preprocid")}
    return value


def fields(row, keys):
    return {k: row[k] for k in keys if k in row}


def trigger_expression(row, expression):
    hosts = {h["hostid"]: h["host"] for h in row["hosts"]}
    items = {i["itemid"]: f"/{hosts[i['hostid']]}/{i['key_']}" for i in row["items"]}
    functions = {f["functionid"]: f"{f['function']}({f['parameter'].replace('$', items[f['itemid']], 1)})"
                 for f in row["functions"]}
    return re.sub(r"\{(\d+)\}", lambda m: functions.get(m[1], m[0]), expression)


def original(obj, row, params):
    if obj == "host":
        row["groups"] = row["hostgroups"]
        row["templates"] = row["parentTemplates"]
        interface = ("interfaceid", "type", "main", "useip", "ip", "dns", "port")
        row["interfaces"] = [fields(i, interface + (("details",) if i["type"] == "2" else ()))
                             for i in row.get("interfaces", [])]
    for field, allowed in COLLECTION_FIELDS.items():
        if field in params:
            row[field] = [fields(v, allowed) for v in row[field]]
    if obj == "dashboard":
        params = dict(params, name=None)
    if obj == "trigger":
        for field in ("expression", "recovery_expression"):
            if field in row:
                row[field] = trigger_expression(row, row[field])
    if obj == "action":
        for condition in row["filter"]["conditions"]:
            if condition["conditiontype"] != "26":
                condition.pop("value2", None)
            if condition["conditiontype"] == "16":
                condition.pop("value", None)
        for operation in row.get("operations", []) + row.get("recovery_operations", []):
            message = operation.get("opmessage", {})
            if message.get("default_msg") == "1":
                message.pop("subject", None)
                message.pop("message", None)
            if operation["operationtype"] == "11":
                message.pop("mediatypeid", None)
                operation.pop("opmessage_grp", None)
                operation.pop("opmessage_usr", None)
            for condition in operation.get("opconditions", []):
                condition.pop("opconditionid", None)
                condition.pop("operationid", None)
        for operation in row.get("recovery_operations", []):
            for field in ("evaltype", "esc_period", "esc_step_from", "esc_step_to", "opconditions"):
                operation.pop(field, None)
        if row["filter"]["evaltype"] != "3":
            row["filter"].pop("formula", None)
            for condition in row["filter"]["conditions"]:
                condition.pop("formulaid", None)
    return clean(fields(row, params.keys() - {"bind_password", "templates_clear", "passwd"}))


DASHBOARD_REFS = {
    "4": ("item", "itemid", "key_"),
    "5": ("itemprototype", "itemid", "key_"),
    "6": ("graph", "graphid", "name"),
    "7": ("graphprototype", "graphid", "name"),
}


def dashboard_fields(params):
    for page in params.get("pages", []):
        for widget in page["widgets"]:
            for field in widget.get("fields", []):
                target = DASHBOARD_REFS.get(str(field["type"]))
                if target:
                    yield target, widget, field


def dashboard_refs(call, auth, params):
    ids = {}
    for target, _, field in dashboard_fields(params):
        ids.setdefault(target, set()).add(str(field["value"]))
    refs = {}
    for (obj, key, label), values in ids.items():
        query = {key + "s": list(values), "output": [key, label]}
        if key == "graphid":
            query["selectHosts"] = ["hostid"]
        else:
            query["output"].append("hostid")
        refs[obj] = {}
        for row in call(obj + ".get", query, auth):
            hosts = row["hosts"] if key == "graphid" else [row]
            refs[obj][row[key]] = ([h["hostid"] for h in hosts], row[label])
    return refs


def restore_dashboard(call, auth, params, refs, problems):
    current = dashboard_refs(call, auth, params)
    for (obj, key, label), widget, field in list(dashboard_fields(params)):
        ident = str(field["value"])
        if ident in current[obj]:
            continue
        saved = refs.get(obj, {}).get(ident)
        if saved and saved[0]:
            hosts, value = saved
            rows = call(obj + ".get", {"hostids": hosts, "filter": {label: value}, "output": [key]}, auth)
            if len(rows) == 1:
                field["value"] = rows[0][key]
                continue
        widget["fields"].remove(field)
        problems.append(f"dashboard {params['dashboardid']} removed field {field['name']}, {obj} {ident} unavailable")


class StateError(Exception):
    pass


class State:
    def __init__(self, path, call, log, legacy, setup_auth=None):
        self.path = path
        self.call = call
        self.log = log
        try:
            self.data = read(path)
        except OSError as e:
            raise StateError(f"cannot read {path}: {e}") from e
        if self.data is None:
            self.data = {"created": {}, "before": {}, "links": {}}
            if setup_auth:
                users = call("user.get", {"output": ["userid", "userdirectoryid"]}, setup_auth)
                self.data["users"] = {u["userid"]: u["userdirectoryid"] for u in users}
            if legacy():
                log(f"warning: previous installation without {path}, remove will restore to the state before this run")
        self.save()

    def save(self):
        try:
            fd, tmp = tempfile.mkstemp(dir=os.path.dirname(self.path) or ".")
            try:
                with os.fdopen(fd, "w") as f:
                    json.dump(self.data, f)
                os.replace(tmp, self.path)
            except OSError:
                os.unlink(tmp)
                raise
        except OSError as e:
            raise StateError(f"cannot save {self.path}: {e}") from e

    def write(self, method, params, auth):
        obj, verb = method.split(".")
        key = KEYS.get(obj, obj + "id")
        created = self.data["created"].setdefault(obj, [])
        before = self.data["before"]
        if verb == "delete":
            remove = [i for i in params if i in created]
            if remove:
                self.call(method, remove, auth)
                created[:] = [i for i in created if i not in remove]
                self.save()
            for ident in params:
                if ident in remove:
                    continue
                update = {key: ident, "status": "1"}
                if obj == "token":
                    token = self.call("token.get", {"tokenids": [ident], "output": ["name"]}, auth)[0]
                    update["name"] = f"{token['name']}-disabled-{ident}"
                self.write(obj + ".update", update, auth)
            return {key + "s": params}
        if verb == "update":
            if obj in ("authentication", "housekeeping"):
                if obj not in before:
                    before[obj] = self.call(obj + ".get", {"output": list(params)}, auth)
                    self.save()
            elif params[key] not in created:
                ident = params[key]
                saved = before.setdefault(obj, {})
                baseline = saved.get(ident, {})
                if "status" in baseline and "status" not in params:
                    params = dict(params, status=baseline["status"])
                missing = params.keys() - baseline.keys() - {"templates_clear", "bind_password"}
                if missing or obj == "host" or params.keys() & COLLECTION_FIELDS.keys():
                    row = self.call(obj + ".get", {key + "s": [ident], "output": "extend",
                                                   **SELECT.get(obj, {})}, auth)[0]
                    old = original(obj, row, params)
                    if obj == "dashboard" and "pages" in missing:
                        self.data.setdefault("dashboard_refs", {})[ident] = dashboard_refs(self.call, auth, old)
                    saved[ident] = {key: ident, **old, **saved.get(ident, {})}
                    if obj == "host":
                        for field in ("groups", "templates"):
                            if field in params:
                                added = self.data.setdefault("added", {}).setdefault(ident, {})
                                known = added.setdefault(field, [])
                                known.extend(v for v in params[field] if v not in old[field] and v not in known)
                for field in COLLECTION_FIELDS:
                    if field in params:
                        applied = self.data.setdefault("applied", {}).setdefault(obj, {})
                        known = applied.setdefault(ident, {}).setdefault(field, [])
                        for value in params[field]:
                            if fields(value, COLLECTION_FIELDS[field]) not in old[field] and value not in known:
                                known.append(value)
                self.save()
        elif verb in ("massadd", "massremove"):
            add = verb == "massadd"
            host = params["hosts"][0]["hostid"] if add else params["hostids"][0]
            tpl = params["templates"][0]["templateid"] if add else params["templateids_clear"][0]
            links = self.data["links"].setdefault(host, {})
            if links.get(tpl) == (not add):
                del links[tpl]
            else:
                links[tpl] = add
            self.save()
        result = self.call(method, params, auth)
        if verb == "create":
            ids = result[key + "s"]
            created.extend(ids)
            try:
                self.save()
            except StateError:
                try:
                    self.call(obj + ".delete", ids, auth)
                except Exception as e:
                    self.log(f"warning: cannot delete {obj} {ids}: {e}")
                raise
        return result


def merge_collection(field, saved, applied, current):
    def key(entry):
        if field == "macros":
            return entry["macro"]
        sendto = entry["sendto"]
        return entry["mediatypeid"], sendto if isinstance(sendto, list) else [sendto]

    known = [key(v) for v in saved + applied]
    saved.extend(fields(v, COLLECTION_FIELDS[field]) for v in current if key(v) not in known)
    if field == "macros":
        ids = {m["macro"]: m["hostmacroid"] for m in current if "hostmacroid" in m}
        for macro in saved:
            if "value" not in macro and macro["macro"] in ids:
                macro["hostmacroid"] = ids[macro["macro"]]


def restore_users(call, auth, baseline, directories, restored):
    users = call("user.get", {"output": ["userid", "userdirectoryid"]}, auth)
    jit = [u["userid"] for u in users if u["userdirectoryid"] in directories and u["userid"] not in baseline]
    if jit:
        call("user.delete", jit, auth)
    for user in users:
        ident = user["userid"]
        if user["userdirectoryid"] in restored:
            try:
                call("user.provision", [ident], auth)
            except Exception as e:
                raise StateError(f"cannot provision user {ident}: {e}") from e


def restore(call, auth, data, order, log=print):
    problems = []
    before = data["before"]
    for obj in ("authentication", "housekeeping"):
        if obj in before:
            call(obj + ".update", before[obj], auth)
    for host, links in data["links"].items():
        rows = call("host.get", {"hostids": [host], "output": ["hostid"],
                                 "selectParentTemplates": ["templateid"]}, auth)
        if rows:
            linked = {t["templateid"] for t in rows[0]["parentTemplates"]}
            for tpl, added in links.items():
                if added and tpl in linked:
                    call("host.massremove", {"hostids": [host], "templateids_clear": [tpl]}, auth)
                elif not added and tpl not in linked:
                    call("host.massadd", {"hosts": [{"hostid": host}], "templates": [{"templateid": tpl}]}, auth)
    for obj in order:
        saved = before.get(obj, {})
        created = data["created"].get(obj, [])
        ids = list(saved) + created
        if not ids and obj != "userdirectory":
            continue
        key = KEYS.get(obj, obj + "id")
        query = {key + "s": ids, "output": [key]}
        if obj == "host":
            query["selectParentTemplates"] = ["templateid"]
            query["selectHostGroups"] = ["groupid"]
        applied = data.get("applied", {}).get(obj, {})
        if applied:
            query["selectMedias" if obj == "user" else "selectMacros"] = "extend"
        rows = {r[key]: r for r in call(obj + ".get", query, auth)} if ids else {}
        existing = [i for i in created if i in rows]
        if obj == "token" and existing:
            call("token.delete", existing, auth)
            existing = []
        for ident, params in saved.items():
            if ident in rows:
                for field, values in applied.get(ident, {}).items():
                    merge_collection(field, params[field], values, rows[ident][field])
                if obj == "host":
                    added = data.get("added", {}).get(ident, {})
                    for field, source in (("templates", "parentTemplates"), ("groups", "hostgroups")):
                        if field in params:
                            current = rows[ident][source]
                            extra = [v for v in current if v not in params[field]]
                            params[field].extend(v for v in extra if v not in added.get(field, []))
                            if field == "templates":
                                params["templates_clear"] = [t for t in extra if t in added.get(field, [])]
                if obj == "dashboard":
                    restore_dashboard(call, auth, params, data.get("dashboard_refs", {}).get(ident, {}), problems)
                call(obj + ".update", params, auth)
            else:
                log(f"warning: {obj} {ident} missing, skipping restore. If deleted intentionally, "
                    "no action needed. Otherwise restore it manually from backup.")
        if obj == "userdirectory" and (existing or "users" in data):
            restored = saved.keys() & rows.keys()
            off = {i for i in restored if "users" in data and saved[i].get("provision_status", "1") != "1"}
            if off:
                log(f"warning: provisioning was off in user directories {sorted(off)}, "
                    "check roles and groups of their existing users manually.")
            restore_users(call, auth, data.get("users", {}), {*existing, *off}, restored - off)
        if existing:
            call(obj + ".delete", existing, auth)
    return problems
