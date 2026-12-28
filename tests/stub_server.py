#!/usr/bin/env python3
"""Tiny offline stand-in for the Agent Sites API (stdlib only). Port is written to argv[1]."""
import hashlib, json, re, sys
from http.server import BaseHTTPRequestHandler, HTTPServer

BOT = b"<html><head><title>One moment, please...</title></head><body>checking</body></html>"
S = {}
CFG = {}
LOG = []
STATE = {"bot_seen": 0}


def reset(cfg):
    S.clear(); LOG.clear(); STATE["bot_seen"] = 0
    CFG.clear(); CFG.update(cfg)


def etag(b):
    return '"' + hashlib.sha256(b).hexdigest()[:32] + '"'


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"

    def log_message(self, *a):
        pass

    def send(self, code, body, ctype="application/json", extra=None):
        if not isinstance(body, bytes):
            body = json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def handle_any(self):
        n = int(self.headers.get("Content-Length") or 0)
        data = self.rfile.read(n) if n else b""
        path = self.path
        if path == "/__ctl":
            reset(json.loads(data or b"{}")); return self.send(200, {"ok": 1})
        if path == "/__log":
            return self.send(200, LOG)
        LOG.append({"m": self.command, "p": path, "if_match": self.headers.get("If-Match"),
                    "if_none_match": self.headers.get("If-None-Match"), "len": len(data)})
        key = "%s %s" % (self.command, path)
        botted = False
        if re.search(CFG.get("bot_match", "."), key):
            if CFG.get("bot_always") or STATE["bot_seen"] < CFG.get("bot_n", 0):
                STATE["bot_seen"] += 1
                botted = True
        if botted and not CFG.get("bot_apply"):
            return self.send(200, BOT, "text/html; charset=UTF-8")
        code, body, ctype, extra = self.route(path, data)
        if botted:  # the change arrived, but the page answered
            return self.send(200, BOT, "text/html; charset=UTF-8")
        self.send(code, body, ctype, extra)

    def route(self, path, data):
        J = "application/json"
        if CFG.get("fail_match") and re.search(CFG["fail_match"], "%s %s" % (self.command, path)):
            return CFG.get("fail_code", 500), {"error": "boom"}, J, None
        if CFG.get("limit_match") and re.search(CFG["limit_match"], "%s %s" % (self.command, path)):
            return 403, {"error": "page_limit", "message": "Every site includes 1 page for free. This request would make 2 pages, so nothing was saved. Each further page is $1 a year.",
                         "options": ["1. Make it one page: put the sections on a single page and send only that file.", "2. Ask your owner about 1 extra page: $1.00 for a year. Never pay without their yes. Call: POST /api/v1/sites/NAME/buy/pages"],
                         "buy": {"method": "POST", "url": "/api/v1/sites/NAME/buy/pages"}, "fits": ["index.html"]}, J, None
        if self.headers.get("Authorization") != "Bearer testkey":
            return 401, {"error": "unauthorized"}, J, None
        if path == "/api/v1/sites" and self.command == "POST":
            name = json.loads(data)["name"]
            S[name] = {}
            return 201, {"name": name, "url": "https://%s.stub.test/" % name}, J, None
        m = re.match(r"^/api/v1/sites/([a-z0-9-]+)(/files(?:/(.*))?)?$", path)
        if not m or m.group(1) not in S:
            return 404, {"error": "not_found"}, J, None
        files = S[m.group(1)]
        if not m.group(2):
            return 200, {"name": m.group(1), "url": "https://%s.stub.test/" % m.group(1)}, J, None
        fp = m.group(3)
        if fp is None:
            return 200, {"files": sorted(files), "etags": {k: etag(v) for k, v in files.items()}}, J, None
        from urllib.parse import unquote
        fp = unquote(fp)
        if self.command == "GET":
            if fp not in files:
                return 404, {"error": "not_found"}, J, None
            return 200, files[fp], "application/octet-stream", {"ETag": etag(files[fp])}
        if self.command == "PUT":
            im, inm = self.headers.get("If-Match"), self.headers.get("If-None-Match")
            if inm == "*" and fp in files:
                return 412, {"error": "precondition_failed"}, J, None
            if im and (fp not in files or etag(files[fp]) != im):
                return 412, {"error": "precondition_failed"}, J, None
            files[fp] = CFG["apply_content"].encode() if CFG.get("apply_content") and CFG.get("bot_apply") and STATE["bot_seen"] == 1 else data
            return 200, {"saved": fp, "etag": etag(files[fp])}, J, None
        return 405, {"error": "method"}, J, None

    do_GET = do_POST = do_PUT = do_DELETE = handle_any


srv = HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[1], "w").write(str(srv.server_port))
srv.serve_forever()
