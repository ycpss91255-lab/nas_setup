import json
import sys
import uuid
from http.server import BaseHTTPRequestHandler, HTTPServer

state_path, log_path, port_path = sys.argv[1:4]


def load():
    with open(state_path, encoding="utf-8") as f:
        return json.load(f)


def save(state):
    with open(state_path, "w", encoding="utf-8") as f:
        json.dump(state, f, ensure_ascii=False, indent=1)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, code, body, headers=None):
        data = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def handle_any(self, method):
        n = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(n) or b"{}")
        state = load()
        with open(log_path, "a", encoding="utf-8") as f:
            f.write(json.dumps({"method": method, "path": self.path, "auth": self.headers.get("Authorization"), "version": self.headers.get("Notion-Version"), "body": body}, ensure_ascii=False) + "\n")
        if self.headers.get("Authorization") != "Bearer " + state["token"]:
            return self.reply(401, {"object": "error", "code": "unauthorized"})
        if state.get("rate_limit", 0) > 0:
            state["rate_limit"] -= 1
            save(state)
            return self.reply(429, {"object": "error", "code": "rate_limited"}, {"Retry-After": state.get("retry_after", "0")})
        ds = state["data_source"]
        if method == "GET" and self.path == f"/v1/data_sources/{ds}":
            return self.reply(200, {"object": "data_source", "id": ds, "properties": state["schema"]})
        if method == "POST" and self.path == f"/v1/data_sources/{ds}/query":
            live = [p for p in state["pages"] if not p.get("in_trash")]
            start = int(body.get("start_cursor") or 0)
            size = min(int(body.get("page_size") or 100), state.get("page_size", 100))
            chunk = live[start:start + size]
            more = start + size < len(live)
            return self.reply(200, {"object": "list", "results": chunk, "has_more": more, "next_cursor": str(start + size) if more else None})
        if method == "POST" and self.path == "/v1/pages":
            if body.get("parent") != {"type": "data_source_id", "data_source_id": ds}:
                return self.reply(400, {"object": "error", "code": "validation_error", "message": "parent"})
            page = {"object": "page", "id": str(uuid.uuid4()), "properties": {}}
            apply(page, body.get("properties", {}), state["schema"])
            state["pages"].append(page)
            save(state)
            return self.reply(200, page)
        if method == "PATCH" and self.path.startswith("/v1/pages/"):
            pid = self.path.rsplit("/", 1)[1]
            page = next((p for p in state["pages"] if p["id"] == pid), None)
            if page is None:
                return self.reply(404, {"object": "error", "code": "object_not_found"})
            apply(page, body.get("properties", {}), state["schema"])
            if "in_trash" in body:
                page["in_trash"] = body["in_trash"]
            save(state)
            return self.reply(200, page)
        return self.reply(404, {"object": "error", "code": "invalid_request_url"})

    def do_GET(self):
        self.handle_any("GET")

    def do_POST(self):
        self.handle_any("POST")

    def do_PATCH(self):
        self.handle_any("PATCH")


def apply(page, props, schema):
    for name, value in props.items():
        if name not in schema:
            raise SystemExit(f"unknown property {name}")
        kind = schema[name]["type"]
        if set(value) != {kind}:
            raise SystemExit(f"bad value for {name}: {value}")
        page["properties"][name] = {"type": kind, kind: value[kind]}


server = HTTPServer(("127.0.0.1", 0), Handler)
with open(port_path, "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
