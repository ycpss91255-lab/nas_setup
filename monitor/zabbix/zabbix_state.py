import json
import os
import tempfile

KEYS = {"hostgroup": "groupid", "usergroup": "usrgrpid", "usermacro": "hostmacroid"}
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
    "trigger": {"expandExpression": True, "selectDependencies": ["triggerid"]},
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


def original(obj, row, params):
    if obj == "host":
        row["groups"] = row["hostgroups"]
        row["templates"] = row["parentTemplates"]
        interface = ("interfaceid", "type", "main", "useip", "ip", "dns", "port")
        row["interfaces"] = [fields(i, interface + (("details",) if i["type"] == "2" else ()))
                             for i in row.get("interfaces", [])]
    if obj in ("template", "host"):
        row["macros"] = [fields(m, ("macro", "value", "description", "type")) for m in row["macros"]]
    if obj == "user":
        row["medias"] = [fields(m, ("mediatypeid", "sendto", "active", "severity", "period"))
                         for m in row["medias"]]
    if obj == "dashboard":
        params = dict(params, name=None)
    if obj == "action" and row["filter"]["evaltype"] != "3":
        row["filter"].pop("formula", None)
        for condition in row["filter"]["conditions"]:
            condition.pop("formulaid", None)
    return clean(fields(row, params.keys() - {"bind_password", "templates_clear", "passwd"}))


DASHBOARD_REFS = {
    "4": ("item", "itemid", "key_"),
    "5": ("itemprototype", "itemid", "name"),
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


def restore_dashboard(call, auth, params, refs, log):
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
        log(f"warning: dashboard {params['dashboardid']} removed field {field['name']}, {obj} {ident} unavailable")


class State:
    def __init__(self, path, call, log, legacy):
        self.path = path
        self.call = call
        self.log = log
        try:
            self.data = read(path)
            if self.data is None:
                if legacy():
                    log(f"warning: previous installation without {path}, cannot restore automatically")
                    self.path = None
                    return
                self.data = {"created": {}, "before": {}, "links": {}}
                self.save()
        except OSError as e:
            self.disable(e)

    def disable(self, error):
        self.log(f"warning: cannot save {self.path}: {error}, automatic restore unavailable")
        self.path = None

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
            self.disable(e)

    def write(self, method, params, auth):
        if not self.path:
            return self.call(method, params, auth)
        obj, verb = method.split(".")
        key = KEYS.get(obj, obj + "id")
        created = self.data["created"].setdefault(obj, [])
        before = self.data["before"]
        additions = {}
        if verb == "update":
            if obj in ("authentication", "housekeeping"):
                if obj not in before:
                    before[obj] = self.call(obj + ".get", {"output": list(params)}, auth)
                    self.save()
            elif params[key] not in created:
                ident = params[key]
                saved = before.setdefault(obj, {})
                missing = params.keys() - saved.get(ident, {}).keys() - {"templates_clear", "bind_password"}
                if missing or obj == "host":
                    row = self.call(obj + ".get", {key + "s": [ident], "output": "extend",
                                                   **SELECT.get(obj, {})}, auth)[0]
                    old = original(obj, row, params)
                    if obj == "dashboard" and "pages" in missing:
                        self.data.setdefault("dashboard_refs", {})[ident] = dashboard_refs(self.call, auth, old)
                    saved[ident] = {key: ident, **old, **saved.get(ident, {})}
                    if obj == "host":
                        for field in ("groups", "templates"):
                            if field in params:
                                additions[field] = [v for v in params[field] if v not in old[field]]
                    self.save()
        result = self.call(method, params, auth)
        if not self.path:
            return result
        if additions:
            added = self.data.setdefault("added", {}).setdefault(ident, {})
            for field, values in additions.items():
                known = added.setdefault(field, [])
                known.extend(v for v in values if v not in known)
        if verb == "create":
            created.extend(result[key + "s"])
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
        return result


def restore(call, auth, data, order, log=print):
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
        if not ids:
            continue
        key = KEYS.get(obj, obj + "id")
        query = {key + "s": ids, "output": [key]}
        if obj == "host":
            query["selectParentTemplates"] = ["templateid"]
            query["selectHostGroups"] = ["groupid"]
        rows = {r[key]: r for r in call(obj + ".get", query, auth)}
        for ident, params in saved.items():
            if ident in rows:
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
                    restore_dashboard(call, auth, params, data.get("dashboard_refs", {}).get(ident, {}), log)
                call(obj + ".update", params, auth)
        existing = [i for i in created if i in rows]
        if existing:
            if obj == "userdirectory":
                users = call("user.get", {"output": ["userid", "userdirectoryid"]}, auth)
                jit = [u["userid"] for u in users if u["userdirectoryid"] in existing]
                if jit:
                    call("user.delete", jit, auth)
            call(obj + ".delete", existing, auth)
