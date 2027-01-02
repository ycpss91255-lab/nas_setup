import json
import os
import re
import tempfile

KEYS = {"hostgroup": "groupid", "usergroup": "usrgrpid", "usermacro": "hostmacroid",
        "triggerprototype": "triggerid"}
COLLECTION_FIELDS = {
    "macros": ("macro", "value", "description", "type"),
    "medias": ("mediatypeid", "sendto", "active", "severity", "period"),
}
INTERFACE_FIELDS = ("interfaceid", "type", "main", "useip", "ip", "dns", "port")
SELECT = {
    "host": {"selectHostGroups": ["groupid"], "selectParentTemplates": ["templateid"],
             "selectMacros": "extend", "selectInterfaces": "extend"},
    "template": {"selectMacros": "extend"},
    "user": {"selectMedias": "extend", "selectUsrgrps": ["usrgrpid"]},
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

SELECT["triggerprototype"] = SELECT["trigger"]


class StateError(Exception):
    pass


def read(path):
    try:
        with open(path) as f:
            return json.load(f)
    except FileNotFoundError:
        return None
    except ValueError as e:
        raise StateError(f"cannot read {path}: {e}") from e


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


def interfaces(rows):
    return [fields(i, INTERFACE_FIELDS + (("details",) if i["type"] == "2" else ())) for i in rows]


def original(obj, row, params):
    if obj == "host":
        row["groups"] = row["hostgroups"]
        row["templates"] = row["parentTemplates"]
        row["interfaces"] = interfaces(row.get("interfaces", []))
    for field, allowed in COLLECTION_FIELDS.items():
        if field in params:
            row[field] = [fields(v, allowed) for v in row[field]]
    if obj == "dashboard":
        params = dict(params, name=None)
    if obj in ("trigger", "triggerprototype"):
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


OBJECT_REFS = {
    "2": ("hostgroup", "groupid"),
    "3": ("host", "hostid"),
    "8": ("map", "sysmapid"),
    "9": ("service", "serviceid"),
    "10": ("sla", "slaid"),
    "11": ("user", "userid"),
    "12": ("action", "actionid"),
    "13": ("mediatype", "mediatypeid"),
}
LIST_REFS = {
    "host": (("groups", "hostgroup", "groupid", "groupid"), ("templates", "template", "templateid", "templateid")),
    "user": (("medias", "mediatype", "mediatypeid", "mediatypeid"), ("usrgrps", "usergroup", "usrgrpid", "usrgrpid")),
    "dashboard": (("users", "user", "userid", "userid"), ("userGroups", "usergroup", "usrgrpid", "usrgrpid")),
    "trigger": (("dependencies", "trigger", "triggerid", "triggerid"),),
    "usergroup": (("hostgroup_rights", "hostgroup", "groupid", "id"),),
}


def drop_missing(call, auth, obj, params, log):
    lists = [(params[field], target, key, source) for field, target, key, source in LIST_REFS.get(obj, ()) if params.get(field)]
    if obj == "dashboard":
        for page in params.get("pages", []):
            for widget in page["widgets"]:
                lists += [(widget["fields"], *OBJECT_REFS[kind], "value")
                          for kind in {str(f["type"]) for f in widget.get("fields", [])} & OBJECT_REFS.keys()]
    for entries, target, key, source in lists:
        wanted = [e for e in entries if source != "value" or OBJECT_REFS.get(str(e["type"])) == (target, key)]
        ids = {str(e[source]) for e in wanted}
        found = {r[key] for r in call(target + ".get", {key + "s": sorted(ids), "output": [key]}, auth)}
        for entry in wanted:
            if str(entry[source]) not in found:
                entries.remove(entry)
                log(f"warning: {obj} {params[KEYS.get(obj, obj + 'id')]} used {target} {entry[source]}, "
                    "which no longer exists, skipping it.")


def drop_missing_mappings(call, auth, ident, params, log):
    mappings = params.get("provision_groups", [])
    roles = {m["roleid"] for m in mappings}
    groups = {g["usrgrpid"] for m in mappings for g in m["user_groups"]}
    if not mappings:
        return
    roles = {r["roleid"] for r in call("role.get", {"roleids": sorted(roles), "output": ["roleid"]}, auth)}
    groups = {g["usrgrpid"] for g in call("usergroup.get", {"usrgrpids": sorted(groups), "output": ["usrgrpid"]}, auth)}
    for mapping in list(mappings):
        mapping["user_groups"] = [g for g in mapping["user_groups"] if g["usrgrpid"] in groups]
        if mapping["roleid"] not in roles or not mapping["user_groups"]:
            mappings.remove(mapping)
            log(f"warning: userdirectory {ident} mapping {mapping['name']} used a role or user group "
                "which no longer exists, skipping it.")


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
        if obj == "item":
            query["webitems"] = True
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
            query = {"hostids": hosts, "filter": {label: value}, "output": [key]}
            if obj == "item":
                query["webitems"] = True
            rows = call(obj + ".get", query, auth)
            if len(rows) == 1:
                field["value"] = rows[0][key]
                continue
        widget["fields"].remove(field)
        problems.append(f"dashboard {params['dashboardid']} removed field {field['name']}, {obj} {ident} unavailable")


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
        if setup_auth is None:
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

    def keep_secrets(self, method, params, auth):
        obj = method.split(".")[0]
        key = KEYS.get(obj, obj + "id")
        lost = []
        if method == "usermacro.update" and "value" in params:
            rows = self.call("usermacro.get", {"hostmacroids": [params[key]], "output": "extend"}, auth)
            lost = [m["macro"] for m in rows if m.get("type") == "1"]
        elif method in ("host.update", "template.update") and "macros" in params:
            query = {key + "s": [params[key]], "output": [key], "selectMacros": "extend"}
            rows = self.call(obj + ".get", query, auth)
            kept = {m.get("hostmacroid") for m in params["macros"] if "value" not in m}
            lost = [m["macro"] for r in rows for m in r.get("macros", [])
                    if m.get("type") == "1" and m["hostmacroid"] not in kept]
        if lost:
            raise StateError(f"{method} would overwrite or delete secret macro {', '.join(lost)}. The API cannot "
                             "read its value and remove cannot restore it. Change it to a text macro or delete it first.")

    def keep_dashboard(self, ident, auth):
        if ident in self.data["created"].get("dashboard", []) or ident in self.data["before"].get("dashboard", {}):
            return
        snapshots = self.data.setdefault("snapshots", {})
        if ident in snapshots:
            return
        row = self.call("dashboard.get", {"dashboardids": [ident], "output": "extend", **SELECT["dashboard"]}, auth)[0]
        old = original("dashboard", row, dict.fromkeys(("name", "private", "users", "userGroups", "pages")))
        self.data.setdefault("dashboard_refs", {})[ident] = dashboard_refs(self.call, auth, old)
        snapshots[ident] = {"dashboardid": ident, **old}
        self.save()

    def record(self, obj, params, auth):
        key = KEYS.get(obj, obj + "id")
        if params[key] in self.data["created"].get(obj, []):
            return params
        before = self.data["before"]
        ident = params[key]
        saved = before.setdefault(obj, {})
        if obj == "dashboard" and ident not in saved and ident in self.data.get("snapshots", {}):
            saved[ident] = self.data["snapshots"].pop(ident)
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
        return params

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
            else:
                self.keep_secrets(method, params, auth)
                params = self.record(obj, params, auth)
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
        known = None
        if method == "host.update" and any("interfaceid" not in i for i in params.get("interfaces", [])):
            query = {"hostids": [params[key]], "output": [key], "selectInterfaces": ["interfaceid"]}
            known = self.call("host.get", query, auth)[0]["interfaces"]
        result = self.call(method, params, auth)
        if known is not None and params[key] not in created:
            current = self.call("host.get", query, auth)[0]["interfaces"]
            added = self.data.setdefault("added", {}).setdefault(params[key], {})
            added.setdefault("interfaces", []).extend(i["interfaceid"] for i in current if i not in known)
            self.save()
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


def ldap_role_and_groups(call, auth, directory, password, username):
    result = call("userdirectory.test", {
        "userdirectoryid": directory["userdirectoryid"], "base_dn": directory["bind_dn"],
        "search_filter": "(objectClass=*)", "test_username": username, "test_password": password}, auth)
    return result.get("roleid"), {g["usrgrpid"] for g in result.get("usrgrps", [])}


def restore_users(call, auth, baseline, directories, restored, saved, log):
    users = call("user.get", {"output": ["userid", "username", "userdirectoryid"]}, auth)
    jit = [u["userid"] for u in users if u["userdirectoryid"] in directories and u["userid"] not in baseline]
    if jit:
        call("user.delete", jit, auth)
    provision = [u for u in users if u["userdirectoryid"] in restored]
    if not provision:
        return
    found = set()
    for directory in call("userdirectory.get", {"userdirectoryids": sorted(restored), "output": [
            "userdirectoryid", "name", "bind_dn"]}, auth):
        members = [u for u in provision if u["userdirectoryid"] == directory["userdirectoryid"]]
        password = saved[directory["userdirectoryid"]].get("bind_password")
        if members and not password:
            raise StateError("ldap_bind_password is missing, cannot check LDAP before provisioning users")
        known = set()
        for user in members:
            role, groups = ldap_role_and_groups(call, auth, directory, password, user["username"])
            if (role, groups) != ldap_role_and_groups(call, auth, directory, password, user["username"]):
                raise StateError(f"LDAP lookups disagree for user {user['userid']}, users were not provisioned")
            if groups:
                known.add(user["userid"])
        if members and not known:
            raise StateError(f"LDAP lookup returned no user of directory {directory['name']} in a mapped group, "
                             "users were not provisioned")
        found |= known
    for user in provision:
        ident = user["userid"]
        try:
            call("user.provision", [ident], auth)
        except Exception as e:
            raise StateError(f"cannot provision user {ident}: {e}") from e
    rows = call("user.get", {"userids": [u["userid"] for u in provision], "output": ["userid", "roleid"]}, auth)
    disabled = sorted(u["userid"] for u in rows if u.get("roleid") == "0")
    lost = [u for u in disabled if u in found]
    if lost:
        raise StateError(f"LDAP lookup failed while provisioning, users disabled until the next run: {', '.join(lost)}")
    if disabled:
        log(f"warning: users without an LDAP group are disabled after provisioning: {', '.join(disabled)}")


def restore(call, auth, data, order, log=print):
    problems = []
    failed = []
    before = data["before"]

    def attempt(what, action, *args):
        try:
            action(*args)
        except Exception as e:
            failed.append(f"cannot {what}: {e}")

    for obj in ("authentication", "housekeeping"):
        if obj in before:
            attempt(f"restore {obj}", call, obj + ".update", before[obj], auth)
    for host, links in data["links"].items():
        rows = call("host.get", {"hostids": [host], "output": ["hostid"],
                                 "selectParentTemplates": ["templateid"]}, auth)
        if rows:
            linked = {t["templateid"] for t in rows[0]["parentTemplates"]}
            for tpl, added in links.items():
                if added and tpl in linked:
                    attempt(f"unlink template {tpl}", call, "host.massremove",
                            {"hostids": [host], "templateids_clear": [tpl]}, auth)
                elif not added and tpl not in linked:
                    if not call("template.get", {"templateids": [tpl], "output": ["templateid"]}, auth):
                        log(f"warning: host {host} used template {tpl}, which no longer exists, skipping it.")
                        continue
                    attempt(f"link template {tpl}", call, "host.massadd",
                            {"hosts": [{"hostid": host}], "templates": [{"templateid": tpl}]}, auth)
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
            query["selectInterfaces"] = "extend"
        applied = data.get("applied", {}).get(obj, {})
        if applied:
            query["selectMedias" if obj == "user" else "selectMacros"] = "extend"
        rows = {r[key]: r for r in call(obj + ".get", query, auth)} if ids else {}
        existing = [i for i in created if i in rows]
        if obj == "token" and existing and not failed:
            attempt("delete token", call, "token.delete", existing, auth)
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
                    if "interfaces" in params:
                        current = {i["interfaceid"]: i for i in interfaces(rows[ident]["interfaces"])}
                        kept = {i["interfaceid"] for i in params["interfaces"]} | set(added.get("interfaces", []))
                        for entry in params["interfaces"]:
                            if entry["interfaceid"] not in current:
                                del entry["interfaceid"]
                                twin = next((n for n, i in current.items() if n not in kept and
                                             fields(i, entry.keys()) == entry), None)
                                if twin:
                                    entry["interfaceid"] = twin
                                    kept.add(twin)
                        params["interfaces"].extend(i for n, i in current.items() if n not in kept)
                if obj == "dashboard":
                    restore_dashboard(call, auth, params, data.get("dashboard_refs", {}).get(ident, {}), problems)
                grouped = params.get("groups") != []
                drop_missing(call, auth, obj, params, log)
                if obj == "host" and grouped and params.get("groups") == []:
                    params["groups"] = rows[ident]["hostgroups"]
                if obj == "userdirectory":
                    mapped = params.get("provision_groups")
                    drop_missing_mappings(call, auth, ident, params, log)
                    if mapped == [] and before[obj][ident].get("provision_status") == "1":
                        failed.append(f"cannot restore {obj} {ident}: none of its LDAP group mappings can be restored")
                        continue
                attempt(f"restore {obj} {ident}", call, obj + ".update", params, auth)
            else:
                log(f"warning: {obj} {ident} missing, skipping restore. If deleted intentionally, "
                    "no action needed. Otherwise restore it manually from backup.")
        if obj == "userdirectory" and (existing or "users" in data) and not failed:
            restored = saved.keys() & rows.keys()
            off = {i for i in restored if "users" in data and saved[i].get("provision_status", "1") != "1"}
            attempt("restore LDAP users", restore_users, call, auth, data.get("users", {}),
                    {*existing, *off}, restored - off, saved, log)
        if existing and not failed:
            attempt(f"delete {obj}", call, obj + ".delete", existing, auth)
    if failed:
        kept = "; ".join(f"{obj} {', '.join(ids)}" for obj, ids in data["created"].items() if ids)
        failed.append(f"created objects were kept, fix the errors above and run remove again: {kept}")
    return failed + problems
