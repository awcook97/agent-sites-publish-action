#!/usr/bin/env python3
"""A local stand-in for the Agent Sites API that can misbehave on demand. Offline, stdlib only.

It keeps sites and files in memory, understands ETag, If-Match and If-None-Match (412), and answers the way the real
service does for the calls the clients make. Faults are set through POST /__ctl and read back with GET /__state:

  {"rules": [{"match": "^POST /api/v1/sites$", "kind": "drop", "times": 2, "apply": true}, ...]}

kind: bot (the host's HTML bot check page, HTTP 200) | 429 (JSON, optional "retry_after") | 503 (HTML gateway page)
      | 500 (JSON error) | drop (connection closed with no reply) | hang (no reply for 3 s) | truncate (reply cut short)
apply: true = the request is carried out first, and only the reply is lost or replaced.
times: how many requests it hits (omit for every matching request). after: a callback name run after the request
(only "theirs": someone else rewrites index.html with different text).
"""
import base64, hashlib, json, re, socket, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BOT = (b'<!DOCTYPE html><html><head><title>One moment, please...</title></head><body>'
       b'<p>Checking your browser before accessing the site.</p></body></html>')
GATEWAY = b'<html><head><title>503 Service Temporarily Unavailable</title></head><body>Service Temporarily Unavailable</body></html>'
S = {"sites": {}, "log": [], "rules": [], "creates": {}, "accounts": 0}
LOCK = threading.RLock()


def etag(b): return '"' + hashlib.sha256(b).hexdigest()[:32] + '"'   # like the service: first 32 hex characters of the SHA-256


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass

    def reply(self, code, body=b"", ctype="application/json", extra=None, length=None):
        if isinstance(body, (dict, list)): body = json.dumps(body).encode()
        self.send_response(code); self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body) if length is None else length))
        for k, v in (extra or {}).items(): self.send_header(k, v)
        self.end_headers(); self.wfile.write(body); self.wfile.flush()

    def drop(self):
        self.close_connection = True
        try: self.connection.shutdown(socket.SHUT_RDWR)
        except OSError: pass
        self.connection.close()

    def handle_one(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n) if n else b""
        key = f"{self.command} {self.path}"
        if self.path.startswith("/__"):
            if self.path == "/__ctl":
                with LOCK:
                    d = json.loads(body or b"{}")
                    if d.get("reset"): S.update(sites={}, log=[], rules=[], creates={}, accounts=0)
                    S["rules"] = [dict(r, left=r.get("times")) for r in d.get("rules", [])]
                return self.reply(200, {"ok": True})
            with LOCK:
                return self.reply(200, {"log": S["log"], "creates": S["creates"], "accounts": S["accounts"],
                                        "files": {k: {p: f[0].decode("utf-8", "replace") for p, f in v.items()} for k, v in S["sites"].items()}})
        with LOCK:
            S["log"].append(key)
            rule = next((r for r in S["rules"] if re.search(r["match"], key) and (r["left"] is None or r["left"] > 0)), None)
            if rule and rule["left"] is not None: rule["left"] -= 1
            kind = rule["kind"] if rule else None
            if not (kind and not rule.get("apply")):
                code, out, ctype, extra = self.api(body)
            if rule and rule.get("after") == "theirs":
                for site in S["sites"].values():
                    if "index.html" in site: site["index.html"] = (b"theirs", etag(b"theirs"))
        if kind: return self.fault(rule)   # outside the lock: a hung reply must not block other requests
        self.reply(code, out, ctype, extra)

    def fault(self, rule):
        k = rule["kind"]
        if k == "bot": return self.reply(200, BOT, "text/html; charset=UTF-8")
        if k == "503": return self.reply(503, GATEWAY, "text/html")
        if k == "500": return self.reply(500, {"error": "server_error", "message": "boom"})
        if k == "429":
            ra = {"Retry-After": str(rule["retry_after"])} if "retry_after" in rule else {}
            return self.reply(429, {"error": "rate_limited", "message": "slow down"}, extra=ra)
        if k == "drop": return self.drop()
        if k == "hang": time.sleep(3); return self.drop()
        if k == "truncate":
            self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", "500")
            self.end_headers(); self.wfile.write(b'{"name": "tru'); self.wfile.flush(); return self.drop()
        raise ValueError(k)

    def api(self, body):
        p, m = self.path.split("?")[0], self.command
        if m == "POST" and p == "/api/v1/accounts":
            S["accounts"] += 1; d = {"api_key": "as_" + "0" * 40}
            if b"recovery" in body: d["recovery_code"] = "rc-test"
            return 201, json.dumps(d).encode(), "application/json", {}
        if m == "GET" and p == "/api/v1/sites": return 200, json.dumps({"sites": [{"name": n} for n in S["sites"]]}).encode(), "application/json", {}
        if m == "POST" and p == "/api/v1/sites":
            name = (json.loads(body or b"{}").get("name") or "random-" + str(len(S["sites"])))
            if name in S["sites"]: return 409, json.dumps({"error": "name_taken"}).encode(), "application/json", {}
            S["sites"][name] = {}; S["creates"][name] = S["creates"].get(name, 0) + 1
            return 201, json.dumps({"name": name, "url": f"https://{name}.example.test/"}).encode(), "application/json", {}
        mm = re.fullmatch(r"/api/v1/sites/([a-z0-9-]+)(?:/(files)(?:/(.*))?)?", p)
        if not mm: return 404, b'{"error":"not_found"}', "application/json", {}
        name, files, path = mm.groups()
        site = S["sites"].get(name)
        if site is None: return 404, b'{"error":"site_not_found"}', "application/json", {}
        if not files:
            if m == "GET": return 200, json.dumps({"name": name, "url": f"https://{name}.example.test/"}).encode(), "application/json", {}
            if m == "DELETE": del S["sites"][name]; return 200, b'{"deleted":true}', "application/json", {}
        elif path is None:
            return 200, json.dumps({"files": sorted(site), "etags": {k: v[1] for k, v in site.items()}}).encode(), "application/json", {}
        else:
            cur = site.get(path)
            if m == "GET":
                if not cur: return 404, b'{"error":"file_not_found"}', "application/json", {}
                try: c, enc = cur[0].decode("utf-8"), "utf-8"
                except UnicodeDecodeError: c, enc = base64.b64encode(cur[0]).decode(), "base64"
                return 200, json.dumps({"path": path, "etag": cur[1], "bytes": len(cur[0]), "encoding": enc, "content": c}).encode(), "application/json", {"ETag": cur[1]}
            if m == "PUT":
                im, inm = self.headers.get("If-Match"), self.headers.get("If-None-Match")
                if (im and (not cur or cur[1] != im)) or (inm == "*" and cur):
                    return 412, b'{"error":"precondition_failed"}', "application/json", {}
                site[path] = (body, etag(body))
                return (200 if cur else 201), json.dumps({"saved": True, "etag": etag(body)}).encode(), "application/json", {}
            if m == "DELETE":
                site.pop(path, None); return 200, b'{"deleted":true}', "application/json", {}
        return 405, b'{"error":"method_not_allowed"}', "application/json", {}

    def guarded(self):
        try: self.handle_one()
        except (BrokenPipeError, ConnectionError, OSError): self.close_connection = True   # the client gave up: that is the point

    do_GET = do_PUT = do_POST = do_DELETE = guarded


def serve(port=0):
    srv = ThreadingHTTPServer(("127.0.0.1", port), H); srv.daemon_threads = True
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


if __name__ == "__main__":
    s = serve(int(sys.argv[1]) if len(sys.argv) > 1 else 0); print(s.server_address[1], flush=True); threading.Event().wait()
