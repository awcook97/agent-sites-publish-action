#!/usr/bin/env bash
# Offline tests for publish.sh against a local stub server (no network, no secrets).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(dirname "$HERE")"
T="$(mktemp -d)"
trap 'kill "${SPID:-0}" 2>/dev/null; rm -rf "$T"' EXIT
export NO_PROXY=127.0.0.1,localhost no_proxy=127.0.0.1,localhost
unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy ALL_PROXY all_proxy

python3 -I "$HERE/stub_server.py" "$T/port" &
SPID=$!
for _ in $(seq 100); do [ -s "$T/port" ] && break; sleep 0.1; done
PORT="$(cat "$T/port")"
STUB="http://127.0.0.1:$PORT"

WS="$T/ws"; mkdir -p "$WS/pub"
printf '<h1>hi</h1>' > "$WS/pub/index.html"
printf 'body{}' > "$WS/pub/style.css"
printf 'secret' > "$WS/pub/.env"

pass=0; fail=0
ok() { pass=$((pass+1)); echo "ok   - $1"; }
bad() { fail=$((fail+1)); echo "FAIL - $1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }
ctl() { curl -s -d "$1" "$STUB/__ctl" >/dev/null; }
count() { curl -s "$STUB/__log" | python3 -c 'import json,sys;print(sum(1 for e in json.load(sys.stdin) if e["m"]==sys.argv[1] and sys.argv[2] in e["p"]))' "$1" "$2"; }
run() { # run SITE [env...] ; output in $T/out, status in $RC
  local site="$1"; shift
  RC=0
  env GITHUB_WORKSPACE="$WS" AS_KEY=testkey AS_BASE="$STUB" AS_SITE="$site" AS_DIR="$WS/pub" \
      AGENT_SITES_RETRY_BASE_MS=1 GITHUB_OUTPUT="$T/gh_out" "$@" bash "$ROOT/publish.sh" > "$T/out" 2>&1 || RC=$?
}

echo "# happy path"
ctl '{}'; run test-site
check "exit 0" '[ $RC = 0 ]'
check "2 files uploaded, hidden skipped" 'grep -q "Uploaded 2 files" $T/out && [ "$(count PUT /files/)" = 2 ] && [ "$(count PUT .env)" = 0 ]'
check "new files sent with If-None-Match" 'curl -s $STUB/__log | grep -q "\"if_none_match\": \"\\*\""'
check "key masked" 'grep -q "::add-mask::testkey" $T/out'
check "no bot check in happy path" '! grep -q "bot check" $T/out'
printf '<h1>changed</h1>' > "$WS/pub/index.html"
run test-site
# The stub uses the live ETag format (sha256[:32]); an MD5 compare would re-upload the unchanged file and make the count below 4.
check "second run: changed file uses If-Match, unchanged skipped" '[ $RC = 0 ] && [ "$(count PUT /files/)" = 3 ] && curl -s $STUB/__log | grep -q "\"if_match\": \"\\\\\"" '

echo "# (a) bot check answers first N requests, then real JSON"
ctl '{"bot_n":3}'; run site-aaa
check "succeeds after retries" '[ $RC = 0 ] && grep -q "Uploaded 2 files" $T/out'
check "progress reported" 'grep -q "bot check page received, waiting" $T/out'

echo "# (b) bot check every time"
ctl '{"bot_always":true}'; run site-bbb
check "stops after exactly 5 tries, message, non-zero" '[ $RC != 0 ] && [ "$(count GET /api/v1/sites/site-bbb)" = 5 ] && grep -q "::error::The host.s bot check page" $T/out && grep -q "does not try to solve or bypass" $T/out'
ctl '{"bot_match":"^POST ","bot_always":true,"bot_apply":true}'; run site-bbc
check "POST arrived despite page: GET first, no second POST" '[ $RC = 0 ] && [ "$(count POST /api/v1/sites)" = 1 ] && grep -q "Uploaded 2 files" $T/out'
ctl '{"bot_match":"^POST ","bot_always":true}'; run site-bbd
check "POST never arrived: repeated, at most 5 POSTs, then error" '[ $RC != 0 ] && [ "$(count POST /api/v1/sites)" = 5 ] && grep -q "bot check page" $T/out'
ctl '{"bot_match":"^PUT ","bot_always":true}'; run site-bbe
check "PUT bot check every time: 5 tries, says outcome unknown" '[ $RC != 0 ] && [ "$(count PUT /files/)" = 5 ] && grep -q "may or may not have landed" $T/out'

echo "# (c) JSON errors are not retried"
ctl '{"fail_match":"^GET /api/v1/sites/site-ccc$","fail_code":500}'; run site-ccc
check "JSON 500 not retried" '[ $RC != 0 ] && [ "$(count GET /api/v1/sites/site-ccc)" = 1 ] && ! grep -q "bot check" $T/out'
ctl '{"fail_match":"^POST ","fail_code":404}'; run site-ccd
check "JSON 404 on create not retried" '[ $RC != 0 ] && [ "$(count POST /api/v1/sites)" = 1 ] && ! grep -q "bot check" $T/out'
ctl '{"fail_match":"^PUT ","fail_code":500}'; run site-cce
check "JSON 500 on upload not retried" '[ $RC != 0 ] && [ "$(count PUT /files/)" = 1 ]'

echo "# (d) conditional PUT repeated after a bot check gets 412"
ctl '{"bot_match":"^PUT /api/v1/sites/site-ddd/files/index.html$","bot_n":1,"bot_apply":true}'; run site-ddd
check "content matches: success" '[ $RC = 0 ] && grep -q "Uploaded 2 files" $T/out && [ "$(count GET /files/index.html)" = 1 ]'
ctl '{"bot_match":"^PUT /api/v1/sites/site-dde/files/index.html$","bot_n":1,"bot_apply":true,"apply_content":"someone elses page"}'; run site-dde
check "content differs: conflict, no overwrite" '[ $RC != 0 ] && grep -q "::error::conflict on index.html" $T/out && [ "$(count PUT /files/index.html)" = 2 ]'

echo "# page limit (HTTP 403 page_limit): service text shown, exit 4, never pays or calls a buy endpoint"
ctl '{"limit_match":"^PUT .*/files/style.css$"}'; run site-lim
check "upload refused by the page limit: exit 4" '[ $RC = 4 ]'
check "shows the service message, the options and what fits" 'grep -q "refused this because of the page limit" $T/out && grep -q "Make it one page" $T/out && grep -q "Never pay without their yes" $T/out && grep -q "fits if it carries only: index.html" $T/out'
check "says nothing was paid; no buy endpoint called" 'grep -q "Nothing was paid" $T/out && [ "$(count POST /buy/)" = 0 ]'
ctl '{"limit_match":"^POST /api/v1/sites$"}'; run site-lim2
check "create refused by the page limit: exit 4, nothing uploaded" '[ $RC = 4 ] && [ "$(count PUT /files/)" = 0 ]'
echo "# hostile file name: a newline in a name must not start a new workflow command"
BADN=$'a\n::error::INJECTED\n::add-mask::x.html'
printf 'x' > "$WS/pub/$BADN"
ctl '{"fail_match":"^PUT .*INJECTED","fail_code":500}'; run site-inj
rm -f "$WS/pub/$BADN"
check "failed upload names the file on ONE line, no injected command line" '[ $RC != 0 ] && ! grep -qE "^::(error|add-mask)::(INJECTED|x\.html)" $T/out && grep -q "INJECTED" $T/out'

echo; echo "passed: $pass, failed: $fail"
[ "$fail" = 0 ]
