import base64
import datetime
import fcntl
import json
import os
import re
import socket
import subprocess
import sys
import time
from functools import wraps
from urllib.parse import urlencode


ssid_pattern = re.compile("[0-9a-f]{32}")
base = "https://127.0.0.1/cgi-bin"


class ShareLinkError(Exception):
    pass


class ShareLoginError(ShareLinkError):
    pass


def xml_field(xml, name):
    match = re.search(r"<{0}>(?:<!\[CDATA\[)?(.*?)(?:\]\]>)?</{0}>".format(name), xml)
    return match[1] if match else ""


def operation(message):
    def decorate(method):
        @wraps(method)
        def call(*args, **kwargs):
            try:
                return method(*args, **kwargs)
            except ShareLinkError:
                raise
            except Exception as exc:
                raise ShareLinkError(message) from exc
        return call
    return decorate


class ShareLinks:
    def __init__(self, db, creator, syslog_host, syslog_port=514, *, directory_locked=False):
        self.db = str(db)
        self.creator = creator
        self.syslog_host = syslog_host
        self.syslog_port = syslog_port
        self.directory_locked = directory_locked

    def login(self, user, password):
        self.sid = None
        self.is_admin = None
        error = "登入 NAS 失敗({}),不重試".format(user)
        if not password:
            raise ShareLinkError(error)
        try:
            data = urlencode(dict(user=user, pwd=base64.b64encode(password), remme=0, serviceKey=1))
            xml = subprocess.check_output(
                ["curl", "-q", "-sk", "--max-time", "30", "--data", "@-", base + "/authLogin.cgi"],
                input=data.encode()).decode()
        except Exception as exc:
            raise ShareLinkError(error) from exc
        passed = xml_field(xml, "authPassed")
        if passed != "1":
            if xml_field(xml, "need_2sv") == "1" or xml_field(xml, "need_2_step_verification") == "1":
                raise ShareLoginError("帳號開了兩步驟驗證，這個腳本不支援")
            if passed == "0":
                raise ShareLoginError(error)
            raise ShareLinkError(error)
        sid = xml_field(xml, "authSid")
        if not re.fullmatch("[A-Za-z0-9]+", sid):
            raise ShareLinkError("登入 NAS 回傳的 SID 無效")
        self.sid = sid
        self.is_admin = xml_field(xml, "isAdmin")

    def _request(self, func, data):
        url = base + "/filemanager/utilRequest.cgi?func={}&sid={}".format(func, self.sid)
        return self._curl(url, data)

    def _curl(self, url, data):
        lines = []
        for option, value in [("url", url), *data]:
            if "\n" in value or "\r" in value:
                raise ShareLinkError("請求參數不可含換行")
            value = value.replace("\\", "\\\\").replace('"', '\\"')
            lines.append('{} = "{}"\n'.format(option, value))
        return subprocess.check_output(["curl", "-q", "-sk", "--max-time", "30", "-K", "-"],
                                       input="".join(lines).encode())

    def _current_links(self, urls=None):
        links = {}
        start = 0
        while True:
            body = "start={}&limit=100&sort=filename&dir=ASC".format(start)
            page = json.loads(self._request("get_share_list", [("data", body)]))
            total, rows = int(page["total"]), page.get("datas")
            if rows is None and total == 0:
                rows = []
            if total < 0 or not isinstance(rows, list) or page.get("status", 1) != 1:
                raise ShareLinkError("讀取分享清單失敗")
            for row in rows:
                key = row["ssid"]
                if not ssid_pattern.fullmatch(key):
                    raise ShareLinkError("分享清單含無效 ssid")
                if urls is not None:
                    urls[key] = row.get("download_link")
                expiry = row.get("expire_time")
                links[key] = (None if expiry in (None, "") else int(expiry), row.get("filename"))
            if len(links) == total:
                return links
            if not rows or start + 100 >= total:
                raise ShareLinkError("分享清單不完整")
            start += 100

    def _delete(self, key, allow_unconfirmed=False):
        try:
            self._request("delete_share", [("data", "file_total=1&ssids=" + key)])
        except subprocess.CalledProcessError:
            pass
        try:
            remaining = self._current_links()
        except Exception:
            if not allow_unconfirmed:
                raise
            return False
        if key in remaining:
            raise ShareLinkError("刪除後連結還在 " + key)
        return True

    def _read_rows(self):
        try:
            with open(self.db, encoding="utf-8") as source:
                return source.readlines()
        except FileNotFoundError:
            return []

    def _save(self, key, new_row=None):
        directory = os.open(os.path.dirname(self.db), os.O_RDONLY | os.O_DIRECTORY)
        try:
            if not self.directory_locked:
                fcntl.flock(directory, fcntl.LOCK_EX)
            rows = self._read_rows()
            tmp = subprocess.check_output(["mktemp", self.db + ".XXXXXX"]).decode().rstrip("\n")
            try:
                with open(tmp, "w", encoding="utf-8") as out:
                    for row in rows:
                        if new_row or not row.startswith(key + "\t"):
                            print(row.rstrip("\n"), file=out)
                    if new_row:
                        print(new_row, file=out)
                subprocess.check_call(["chmod", "600", tmp])
                subprocess.check_call(["mv", "-f", tmp, self.db])
                if subprocess.check_output(["stat", "-c", "%a", self.db]).strip() != b"600":
                    raise OSError()
            finally:
                if os.path.exists(tmp):
                    os.unlink(tmp)
        finally:
            os.close(directory)

    def _notify(self, action, name, key, expiry, unconfirmed=False, status=None):
        try:
            expires = "-"
            if type(expiry) is int:
                try:
                    expires = datetime.datetime.fromtimestamp(expiry).astimezone().strftime("%Y-%m-%dT%H:%M:%S%z")
                except (OverflowError, OSError, ValueError):
                    pass
            stamp = time.strftime("%b %e %H:%M:%S")
            host = socket.gethostname().split(".")[0]
            msg = "{} to={} ssid={} expire={}".format(action, name or "-", key, expires)
            if unconfirmed:
                status = "unconfirmed"
            if status:
                msg += " status=" + status
            line = "<13>{} {} share-link: {} by={}\n".format(stamp, host, msg, self.creator)
            with socket.create_connection((self.syslog_host, int(self.syslog_port)), timeout=5) as conn:
                conn.sendall(line.encode())
            return "ok"
        except Exception:
            return "fail"

    @operation("建立分享連結失敗")
    def create(self, target, days, path, code):
        days = str(days)
        fields = ["link_name=" + target, "option=1", "ssl=true", "access_enabled=true",
                  "access_code=" + code, "file_total=1", "c=1", "file_name=" + path,
                  "valid_duration=period_of_time", "day=" + days, "hour=0",
                  "host_type=https:/", "port=443", "ht=11"]
        before = self._current_links()
        result = json.loads(self._request("get_share_link", [("data-urlencode", field) for field in fields]))
        key = result.get("ssid")
        links = result.get("links")
        candidates = [key]
        if isinstance(links, list):
            candidates.extend(link.get("ssid") for link in links if isinstance(link, dict))
        valid = dict.fromkeys(s for s in candidates if isinstance(s, str) and ssid_pattern.fullmatch(s))
        new_ssids = [s for s in valid if s not in before]
        reason = "建立分享連結失敗"
        expiry = result.get("expire_time")
        try:
            if key not in new_ssids or not isinstance(links, list) or len(links) != 1:
                raise ValueError()
            link = links[0]
            url = result.get("host") or link["link_url"]
            if (link["ssid"] != key or link["filename"] != path or link["link_url"] != url or
                    not url.startswith("https://") or "/smartshare/" not in url or
                    not url.isprintable() or
                    result["status"] != 1 or str(result["option"]) != "1" or
                    type(expiry) is not int or abs(expiry - (time.time() + int(days) * 86400)) > 3600):
                raise ValueError()
            after_urls = {}
            self._current_links(after_urls)
            if after_urls.get(key) != url:
                raise ValueError()
            reason = "寫入對應表或檢查權限失敗"
            self._save(key, "{}\t{}\t{}\t{}\t{}".format(key, target, int(time.time()), expiry, self.creator))
        except Exception:
            if not new_ssids:
                if result.get("status") == 0 and not valid:
                    raise ShareLinkError(reason)
                self._notify("create", target, "-", expiry, unconfirmed=True)
                raise ShareLinkError("{}，找不到本次新建的連結，無法確認是否已撤回".format(reason))
            unconfirmed = []
            for ssid in new_ssids:
                try:
                    self._delete(ssid)
                except Exception:
                    unconfirmed.append(ssid)
            if not (isinstance(key, str) and ssid_pattern.fullmatch(key)):
                for ssid in new_ssids:
                    if ssid not in unconfirmed:
                        self._notify("create", target, ssid, expiry, status="rolledback")
            if unconfirmed:
                for ssid in unconfirmed:
                    self._notify("create", target, ssid, expiry, unconfirmed=True)
                raise ShareLinkError("{}，無法確認是否已撤回連結 {}".format(reason, ", ".join(unconfirmed)))
            raise ShareLinkError("{}，撤回連結 {}".format(reason, ", ".join(new_ssids)))
        self.logged = self._notify("create", target, key, expiry)
        return url, key, expiry

    @operation("讀取分享清單失敗")
    def ssids(self, path):
        links = self._current_links()
        if any(not isinstance(filename, str) or not filename for _, filename in links.values()):
            raise ShareLinkError("分享清單含無效檔名")
        return {key for key, (_, filename) in links.items() if filename == path}

    @operation("讀取清單或操作分享連結失敗")
    def revoke(self, key, name="", expiry=None):
        if not ssid_pattern.fullmatch(key):
            raise ShareLinkError("無效 ssid")
        _, status = self._revoke(key, name, expiry)
        if status != "ok":
            raise ShareLinkError("撤銷連結或更新對應表失敗")

    def _revoke(self, key, name, expiry):
        if self._delete(key, allow_unconfirmed=True):
            try:
                self._save(key)
                status = "ok"
            except Exception:
                status = "dbfail"
        else:
            status = "unconfirmed"
        logged = self._notify("revoke", name, key, expiry, status == "unconfirmed")
        return logged, status

    @operation("讀取清單或操作分享連結失敗")
    def list_or_revoke(self, action, target, path):
        links = {key: expiry for key, (expiry, filename) in self._current_links().items() if filename == path}
        names = {}
        for row in self._read_rows():
            key, name, _, _, _ = row.rstrip("\n").split("\t")
            names[key] = name
        if action == "list":
            for key, expiry in links.items():
                print(key, expiry, names.get(key, ""), sep="\t")
            return
        if ssid_pattern.fullmatch(target):
            key = target
            if key not in links:
                raise ShareLinkError("找不到這條連結")
        else:
            matches = [k for k in links if names.get(k) == target]
            if not matches:
                raise ShareLinkError("找不到 {} 的連結".format(target))
            if len(matches) > 1:
                for k in matches:
                    print(k, "到期", "無期限" if links[k] is None else datetime.datetime.fromtimestamp(links[k]), file=sys.stderr)
                raise ShareLinkError("有多條同名連結，請改用 ssid 撤銷")
            key = matches[0]
        name = names.get(key, "")
        logged, status = self._revoke(key, name, links[key])
        print(logged, key, links[key], name, status, sep="\t")


def main():
    user, action, target, days, path, db, creator, host, port = sys.argv[1:]
    client = ShareLinks(db, creator, host, port)
    client.login(user, sys.stdin.buffer.readline().rstrip(b"\n"))
    if action == "create":
        url, key, expiry = client.create(target, days, path, sys.stdin.buffer.read().decode())
        print(client.logged, key, expiry, url, sep="\t")
    else:
        client.list_or_revoke(action, target, path)


if __name__ == "__main__":
    try:
        main()
    except ShareLinkError as exc:
        sys.exit("錯誤:" + str(exc))
