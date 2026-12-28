#!/usr/bin/env python3
"""Runs the same simulated failures against the four Agent Sites clients and prints one table.

Clients: python (examples/python), javascript (examples/javascript), cli (agent-sites-cli), action (agent-sites-publish-action).
Each performs the same job on a local fault server: publish one index.html to a new site.
Rules checked in every cell: no success reported while the file is missing, no site created twice,
a failure ends with a message that says what happened. Run:  python3 testing/reliability/matrix.py [--md]
Runs the clients it finds: the examples repository holds the Python and JavaScript clients; agent-sites-cli and
agent-sites-publish-action are found as the repository this file sits in or as sibling checkouts (env AS_CLI_DIR, AS_ACTION_DIR).
"""
import json, os, re, shutil, subprocess, sys, tempfile, urllib.request
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import fault_server

HERE = os.path.dirname(os.path.abspath(__file__))
EXAMPLES = os.path.abspath(os.path.join(HERE, "..", ".."))
ROOT = os.path.dirname(EXAMPLES)
def _find(env, marker, sibling):
    """The checkout holding `marker`: the env var, the repository this file sits in, or a sibling checkout."""
    for d in (os.environ.get(env), os.path.abspath(os.path.join(HERE, "..", "..")), os.path.abspath(os.path.join(HERE, "..", "..", "..", sibling)), os.path.join(ROOT, sibling)):
        if d and os.path.exists(os.path.join(d, marker)): return d
    return None


CLI = _find("AS_CLI_DIR", os.path.join("bin", "agent-sites.mjs"), "agent-sites-cli")
ACTION = _find("AS_ACTION_DIR", "publish.sh", "agent-sites-publish-action")
PYLIB = os.path.exists(os.path.join(HERE, "adapters", "py_adapter.py")) and os.path.exists(os.path.join(HERE, "..", "..", "python", "agent_sites.py"))
KEY = "as_" + "0" * 40
HTML = "<h1>hi</h1>"
CLIENTS = [c for c, ok in (("python", PYLIB), ("javascript", PYLIB), ("cli", CLI), ("action", ACTION)) if ok]

BOT_RE = r"bot check"
NET_RE = r"(?i)could not reach|unreachable|connection|network|timed out"
RATE_RE = r"(?i)rate.?limit|too many"
GW_RE = r"(?i)HTTP 50[234]|service (is )?unavailable|gateway"

# kind -> rules, expected: ok (must succeed), fail (must fail), plus counts of server requests and a message pattern
S = [
 ("bot page x3 on every call", [dict(match=".", kind="bot", times=3)], dict(ok=True)),
 ("bot page every time on file list", [dict(match=r"^GET /api/v1/sites/[a-z0-9-]+/files$", kind="bot")], dict(ok=False, msg=BOT_RE, n={r"^GET /api/v1/sites/[a-z0-9-]+/files$": 5})),
 ("bot page on create, create arrived", [dict(match=r"^POST /api/v1/sites$", kind="bot", times=1, apply=True)], dict(ok=True, n={r"^POST /api/v1/sites$": 1})),
 ("bot page on create, create did not arrive", [dict(match=r"^POST /api/v1/sites$", kind="bot", times=1)], dict(ok=True)),
 ("bot page on every create", [dict(match=r"^POST /api/v1/sites$", kind="bot")], dict(ok=False, msg=BOT_RE, n={r"^POST /api/v1/sites$": 5})),
 ("429 x2, Retry-After 0", [dict(match=".", kind="429", times=2, retry_after=0)], dict(ok=True)),
 ("429 with Retry-After 3600", [dict(match=r"^GET /api/v1/sites/[a-z0-9-]+/files$", kind="429", retry_after=3600)], dict(ok=False, msg=RATE_RE, n={r"^GET /api/v1/sites/[a-z0-9-]+/files$": 1})),
 ("503 gateway page x2", [dict(match=".", kind="503", times=2)], dict(ok=True)),
 ("503 on every upload", [dict(match=r"^PUT ", kind="503")], dict(ok=False, msg=GW_RE, n={r"^PUT ": 5})),
 ("dropped connection x2", [dict(match=".", kind="drop", times=2)], dict(ok=True)),
 ("dropped connection on create, create arrived", [dict(match=r"^POST /api/v1/sites$", kind="drop", times=1, apply=True)], dict(ok=True, n={r"^POST /api/v1/sites$": 1})),
 ("dropped connection on every create", [dict(match=r"^POST /api/v1/sites$", kind="drop")], dict(ok=False, msg=NET_RE, n={r"^POST /api/v1/sites$": 5})),
 ("no reply once (timeout)", [dict(match=r"^GET /api/v1/sites/[a-z0-9-]+/files$", kind="hang", times=1)], dict(ok=True)),
 ("no reply every time (timeout)", [dict(match=r"^GET /api/v1/sites/[a-z0-9-]+/files$", kind="hang")], dict(ok=False, msg=NET_RE, n={r"^GET /api/v1/sites/[a-z0-9-]+/files$": 5})),
 ("reply cut short once", [dict(match=r"^GET /api/v1/sites/[a-z0-9-]+/files$", kind="truncate", times=1)], dict(ok=True)),
 ("JSON 500 on upload", [dict(match=r"^PUT ", kind="500")], dict(ok=False, msg=r"500", n={r"^PUT ": 1})),
 ("upload arrived, reply dropped", [dict(match=r"^PUT ", kind="drop", times=1, apply=True)], dict(ok=True)),
 ("upload arrived, bot page", [dict(match=r"^PUT ", kind="bot", times=1, apply=True)], dict(ok=True)),
 ("upload arrived, bot page, then changed by someone else", [dict(match=r"^PUT ", kind="bot", times=1, apply=True, after="theirs")], dict(ok=False, keep="theirs", msg=r"(?i)changed|conflict|differs|412|precondition")),
 ("new account, bot page x2", [dict(match=r"^POST /api/v1/accounts$", kind="bot", times=2)], dict(ok=True, fresh=True, skip=["action"])),
 ("new account, dropped connection once (not handled)", [dict(match=r"^POST /api/v1/accounts$", kind="drop", times=1)], dict(ok=True, fresh=True, skip=["action"])),
 ("new account, reply dropped once (account arrived)", [dict(match=r"^POST /api/v1/accounts$", kind="drop", times=1, apply=True)], dict(ok=True, fresh=True, skip=["action"], acc=2)),
 ("new account, no reply every time", [dict(match=r"^POST /api/v1/accounts$", kind="hang")], dict(ok=False, fresh=True, skip=["action"], msg=r"(?i)unused account", acc=0, n={r"^POST /api/v1/accounts$": 2})),
 ("new account, dropped every time (accounts arrive)", [dict(match=r"^POST /api/v1/accounts$", kind="drop", apply=True)], dict(ok=False, fresh=True, skip=["action"], msg=r"(?i)unused account", acc=2, n={r"^POST /api/v1/accounts$": 2})),
 ("new account, 429 x2 then fine", [dict(match=r"^POST /api/v1/accounts$", kind="429", times=2, retry_after=0)], dict(ok=True, fresh=True, skip=["action"], acc=1)),
 ("nothing listening (connection refused)", [], dict(ok=False, closed=True, msg=NET_RE + r"|refused", tries5=True)),
]


def ctl(port, d):
    r = urllib.request.Request(f"http://127.0.0.1:{port}/__ctl", json.dumps(d).encode(), method="POST"); urllib.request.urlopen(r).read()


def state(port): return json.load(urllib.request.urlopen(f"http://127.0.0.1:{port}/__state"))


def command(client, name, tmp, port, fresh):
    env = dict(os.environ, AGENT_SITES_URL=f"http://127.0.0.1:{port}", AGENT_SITES_RETRY_BASE_MS="1", AGENT_SITES_TIMEOUT_MS="300", KEY=KEY, NO_COLOR="1")
    site = os.path.join(tmp, "site"); os.makedirs(site, exist_ok=True); open(os.path.join(site, "index.html"), "w").write(HTML)
    if fresh: env["FRESH"] = "1"
    if client == "python": return [sys.executable, "-I", os.path.join(HERE, "adapters", "py_adapter.py"), name], env
    if client == "javascript": return ["node", os.path.join(HERE, "adapters", "js_adapter.mjs"), name], env
    if client == "cli":
        env.update(AGENT_SITES_CONFIG_DIR=os.path.join(tmp, "conf"), HOME=tmp)
        if not fresh: env["AGENT_SITES_API_KEY"] = KEY
        return ["node", os.path.join(CLI, "bin", "agent-sites.mjs"), "publish", site, "--name", name], env
    env.update(AS_KEY=KEY, AS_BASE=f"http://127.0.0.1:{port}", AS_SITE=name, AS_DIR=site, GITHUB_WORKSPACE=tmp)
    return ["bash", os.path.join(ACTION, "publish.sh")], env


def run_cell(port, client, sc):
    title, rules, exp = sc
    if client in exp.get("skip", []): return "n/a", ""
    name = "mx-" + client[:3]
    ctl(port, {"reset": True, "rules": rules})
    real_port = port
    if exp.get("closed"):
        import socket; sk = socket.socket(); sk.bind(("127.0.0.1", 0)); port = sk.getsockname()[1]; sk.close()   # a port nobody listens on
    tmp = tempfile.mkdtemp()
    try:
        cmd, env = command(client, name, tmp, port, exp.get("fresh"))
        try: p = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=90, cwd=tmp); rc, out = p.returncode, p.stdout + p.stderr
        except subprocess.TimeoutExpired: rc, out = 124, "TIMEOUT: the client did not finish in 90 s"
        st = state(real_port); bad = []
        files = st["files"].get(name, {}); log = st["log"]
        if rc == 0 and files.get("index.html") != HTML and not exp.get("keep"): bad.append("false success")
        if st["creates"].get(name, 0) > 1: bad.append("site created twice")
        if rc == 124: bad.append("hangs")
        if exp["ok"] and rc != 0 and rc != 124: bad.append("failed, should succeed")
        if not exp["ok"] and rc == 0: bad.append("reported success")
        if exp.get("keep") and files.get("index.html") != exp["keep"]: bad.append("overwrote the other change")
        if not exp["ok"] and rc not in (0, 124) and not re.search(exp["msg"], out): bad.append("message does not say what happened")
        if "acc" in exp and st["accounts"] != exp["acc"]: bad.append(f"{st['accounts']} accounts made, expected {exp['acc']}")
        if exp.get("tries5") and "try 5 of 5" not in out: bad.append("did not make 5 tries")
        for pat, n in exp.get("n", {}).items():
            got = sum(1 for l in log if re.search(pat, l))
            if got != n: bad.append(f"{got} tries, expected {n}")
        if not exp["ok"] and "Traceback" in out or "at async" in out or "node:internal" in out: bad.append("raw stack trace")
        return ("ok" if not bad else "; ".join(bad)), out
    finally: shutil.rmtree(tmp, ignore_errors=True)


def main():
    md = "--md" in sys.argv; verbose = "-v" in sys.argv
    port = fault_server.serve().server_address[1]
    rows, failed = [], 0
    only = next((a.split("=", 1)[1] for a in sys.argv if a.startswith("--only=")), "")
    for sc in [x for x in S if only in x[0]]:
        cells = []
        for c in CLIENTS:
            res, out = run_cell(port, c, sc); cells.append(res)
            if res not in ("ok", "n/a"): failed += 1
            if verbose and res != "ok": print(f"--- {sc[0]} / {c}: {res}\n{out[-400:]}", file=sys.stderr)
        rows.append((sc[0], cells))
    w = max(len(r[0]) for r in rows)
    if md:
        print("| Failure | " + " | ".join(CLIENTS) + " |\n|---|" + "---|" * len(CLIENTS))
        for t, cells in rows: print(f"| {t} | " + " | ".join(cells) + " |")
    else:
        for t, cells in rows: print(f"{t:<{w}}  " + "  ".join(f"{c[:38]:<38}" for c in cells))
    print(f"\n{failed} cell(s) differ from the expected behaviour" if failed else "\nall clients behave the same on every failure")
    return 1 if failed else 0


if __name__ == "__main__": sys.exit(main())
