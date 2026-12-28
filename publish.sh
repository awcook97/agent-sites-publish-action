#!/usr/bin/env bash
set -euo pipefail
echo "::add-mask::$AS_KEY"
BASE="${AS_BASE%/}"
[ -n "${AS_DIR:-}" ] || { echo "::error::directory is required"; exit 1; }
if ! [[ "$AS_SITE" =~ ^[a-z0-9-]{3,32}$ ]]; then echo "::error::invalid site name"; exit 1; fi
WS="$(realpath "${GITHUB_WORKSPACE:-$PWD}")"
DIR="$(realpath "$AS_DIR")" || { echo "::error::directory not found"; exit 1; }
case "$DIR/" in "$WS"/*) ;; *) echo "::error::directory must be inside the workspace"; exit 1;; esac
[ "$DIR" != "$WS" ] || echo "::warning::uploading the whole workspace; everything uploaded is public"
auth=(-H "Authorization: Bearer $AS_KEY")

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
BODY="$TMP/body"
# clean TEXT: text from the service or a file name goes into workflow commands, so drop control characters (a newline could start a new ::command::)
clean() { printf '%s' "$1" | LC_ALL=C tr -d '\000-\037\177' | cut -c1-500; }
MAX_TRIES=5
RETRY_BASE_MS="${AGENT_SITES_RETRY_BASE_MS:-2000}"
[[ "$RETRY_BASE_MS" =~ ^[0-9]+$ ]] || RETRY_BASE_MS=2000
BOT_MSG='The host'"'"'s bot check page ("One moment, please...") answered instead of the Agent Sites API, so the call did not run (or its result is unknown). This depends on the network address of the caller and usually clears. Wait a few minutes and try again. This client does not try to solve or bypass the check.'

# Messages for a reply that is not a real answer from the API. Kinds (RKIND): bot (the host's bot check page),
# net (no answer: connection failed, timeout, reset, cut short), gateway (HTTP 502/503/504), rate (HTTP 429).
# fail_bot [extra]: stop after the failure won; never tries to get around a bot check.
# page_limit WHAT: the service refused with HTTP 403 and error page_limit (this site's included pages are used up). Show its own words, upload nothing more, never pay, never call a buy endpoint. Exit 4.
page_limit() {
  [ "${RCODE:-}" = "403" ] || return 0
  python3 -I - "$BODY" "$1" <<'PY' || return 0
import json, sys
try: d = json.load(open(sys.argv[1]))
except Exception: sys.exit(1)
if not isinstance(d, dict) or d.get("error") != "page_limit": sys.exit(1)
def one(x): return " ".join(str(x).split())[:500]
print("::error::" + sys.argv[2] + ": the service refused this because of the page limit. " + one(d.get("message", "")))
for o in (d.get("options") or [])[:6]: print("::notice::" + one(o))
if d.get("fits"): print("::notice::This request fits if it carries only: " + ", ".join(one(f) for f in d["fits"][:5]))
print("::notice::Nothing was paid: this action never pays and never calls the buy endpoint. Extra pages need the owner's yes and their own wallet. To stay free, put the sections on ONE page (links like #about) and run again.")
PY
  exit 4
}
fail_bot() {
  local tries="$MAX_TRIES tries" msg
  [ "${RTRIES:-$MAX_TRIES}" = 1 ] && tries="1 try" || tries="${RTRIES:-$MAX_TRIES} tries"
  case "${RKIND:-bot}" in
    net) msg="Could not reach the Agent Sites service (${RDETAIL:-no answer}) after $tries. Check the network and try again in a minute.";;
    gateway) msg="The Agent Sites service answered HTTP $RCODE (temporarily unavailable) on $tries. Try again in a few minutes.";;
    rate) if [ -n "${RRETRY:-}" ]; then msg="Rate limited (HTTP 429): the service asks for a pause. Try again in about $(( (RRETRY + 59) / 60 > 0 ? (RRETRY + 59) / 60 : 1 )) minute(s). New accounts are limited per network address."
          else msg="Rate limited (HTTP 429): the service asks for a pause. Try again in a few minutes. New accounts are limited per network address."; fi;;
    *) msg="$BOT_MSG";;
  esac
  [ "${RKIND:-}" = rate ] && set -- ""   # a 429 means the call did not run
  echo "::error::$(clean "$msg ${1:-}")"
  exit 1
}

# wait_retry N: wait base*2^(N-1) ms plus up to 25% jitter before try N+1 (a Retry-After header sets the pause, at most 30 s).
wait_retry() {
  local ms=$(( RETRY_BASE_MS * (1 << ($1 - 1)) )) what
  ms=$(( ms + RANDOM % (ms / 4 + 1) ))
  if [ -n "${RRETRY:-}" ] && [ "$RETRY_BASE_MS" -gt 0 ]; then ms=$(( RRETRY > 30 ? 30000 : RRETRY * 1000 )); fi
  case "${RKIND:-bot}" in net) what="no answer (${RDETAIL:-})";; gateway) what="service answered HTTP $RCODE";; rate) what="rate limited (HTTP 429)";; *) what="bot check page received";; esac
  echo "$what, waiting $(( ms / 1000 )).$(printf '%03d' $(( ms % 1000 ))) s (try $(( $1 + 1 )) of $MAX_TRIES)" >&2
  if [ "$ms" -gt 0 ]; then sleep "$(printf '%d.%03d' $(( ms / 1000 )) $(( ms % 1000 )))"; fi
}

# is_bot: the last reply (RCT, $BODY) is the host's bot check page, not the API.
# Raw file GETs (REQ_RAW=1) only count when the title matches. Real JSON errors never do.
is_bot() {
  case "${RCT,,}" in *text/html*) ;; *) return 1;; esac
  grep -qi '<title>One moment, please' "$BODY" 2>/dev/null && return 0
  [ "${REQ_RAW:-0}" = 1 ] && return 1
  python3 -c 'import json,sys;json.load(open(sys.argv[1],"rb"))' "$BODY" 2>/dev/null && return 1
  return 0
}

# req METHOD URL [curl args...]: sets RCODE, RCT, RBOT (1 = not a real answer), RKIND, RDETAIL, RRETRY, RTRIES; body in $BODY.
# REQ_SAFE=1: repeat automatically after a reply that is not a real answer (up to MAX_TRIES tries).
# REQ_SAFE=0: one try only; RBOT=1 tells the caller to verify before repeating.
# A 429 that asks for a pause longer than 60 s is reported at once (RGIVEUP=1): waiting would not help.
REQ_BYTES=0   # size of the upload in bytes: the time limit grows by 1 s per 50 KB
TIMEOUT_MS="${AGENT_SITES_TIMEOUT_MS:-30000}"
[[ "$TIMEOUT_MS" =~ ^[0-9]+$ ]] || TIMEOUT_MS=30000
req() {
  local method="$1" url="$2" out try=1 rc ra
  shift 2
  RGIVEUP=0
  while :; do
    : > "$TMP/hdr"
    rc=0
    out=$(curl -s --connect-timeout 10 --max-time "$(printf '%d.%03d' $(( (TIMEOUT_MS + REQ_BYTES / 50) / 1000 )) $(( (TIMEOUT_MS + REQ_BYTES / 50) % 1000 )))" -D "$TMP/hdr" -o "$BODY" -w '%{http_code} %{content_type}' -X "$method" "${auth[@]}" "$@" "$url") || rc=$?
    RCODE="${out%% *}"; RCT="${out#* }"; [ "$RCT" != "$out" ] || RCT=""
    [ -e "$BODY" ] || : > "$BODY"
    RKIND=""; RDETAIL=""; RRETRY=""; RTRIES=$try
    if [ "$rc" != 0 ] || [ "$RCODE" = 000 ] || [ -z "$RCODE" ]; then
      RKIND=net; RCODE=000; RCT=""; case "$rc" in 28) RDETAIL="timed out";; 7) RDETAIL="connection refused";; *) RDETAIL="curl error $rc";; esac
    elif [ "$RCODE" = 502 ] || [ "$RCODE" = 503 ] || [ "$RCODE" = 504 ]; then RKIND=gateway
    elif [ "$RCODE" = 429 ]; then
      RKIND=rate; ra=$(tr -d '\r' < "$TMP/hdr" | sed -n 's/^[Rr]etry-[Aa]fter: *\([0-9][0-9]*\).*/\1/p' | head -1); RRETRY="${ra:-}"
      if [ -n "$RRETRY" ] && [ "$RRETRY" -gt 60 ]; then RBOT=1; BOT_SEEN=1; RGIVEUP=1; return 0; fi
    elif is_bot; then RKIND=bot
    fi
    if [ -n "$RKIND" ]; then
      RBOT=1; BOT_SEEN=1
      if [ "${REQ_SAFE:-0}" != 1 ] || [ "$try" -ge "$MAX_TRIES" ]; then return 0; fi
      wait_retry "$try"; try=$((try + 1)); continue
    fi
    RBOT=0; return 0
  done
}

BOT_SEEN=0
REQ_SAFE=1; REQ_RAW=0
req GET "$BASE/api/v1/sites/$AS_SITE"
[ "$RBOT" = 0 ] || fail_bot
code="$RCODE"
if [ "$code" = "404" ]; then
  created=0
  for ((i = 1; i <= MAX_TRIES; i++)); do
    REQ_SAFE=0
    req POST "$BASE/api/v1/sites" -H 'Content-Type: application/json' -d "{\"name\":\"$AS_SITE\"}"
    if [ "$RBOT" = 0 ]; then
      page_limit "creating the site"
      [ "$RCODE" = "201" ] || [ "$RCODE" = "200" ] || { echo "::error::create failed ($RCODE): $(clean "$(cat "$BODY")")"; exit 1; }
      created=1; break
    fi
    [ "$RGIVEUP" = 0 ] && [ "$i" -lt "$MAX_TRIES" ] || { [ "$RKIND" = rate ] && fail_bot; RTRIES=$i; fail_bot "The site may or may not have been created: check with GET $BASE/api/v1/sites/$AS_SITE."; }
    # not repeated blindly: wait, then GET first to see whether the create arrived
    wait_retry "$i"
    REQ_SAFE=1
    req GET "$BASE/api/v1/sites/$AS_SITE"
    [ "$RBOT" = 0 ] || fail_bot "The site may or may not have been created: check with GET $BASE/api/v1/sites/$AS_SITE."
    if [ "$RCODE" = "200" ]; then created=1; break; fi
    [ "$RCODE" = "404" ] || { echo "::error::site lookup failed ($RCODE)"; exit 1; }
  done
  [ "$created" = 1 ] || fail_bot
elif [ "$code" != "200" ]; then echo "::error::site lookup failed ($code)"; exit 1; fi
cp "$BODY" "$TMP/site.json"

# file listing: etags of what is already there
REQ_SAFE=1; REQ_RAW=0
req GET "$BASE/api/v1/sites/$AS_SITE/files"
[ "$RBOT" = 0 ] || fail_bot
[ "$RCODE" = "200" ] || { echo "::error::file listing failed ($RCODE)"; exit 1; }
cp "$BODY" "$TMP/list.json"

n=0; skipped=0
cd "$DIR"
if [ "${AS_HIDDEN:-false}" = "true" ]; then
  find_args=(-type f -not -path './.git/*')
else
  find_args=(-type f -not -path '*/.*')
fi
while IFS= read -r -d '' f; do
  [ -L "$f" ] && { skipped=$((skipped+1)); continue; }
  rel="${f#./}"
  enc=$(python3 -c 'import sys,urllib.parse;print("/".join(urllib.parse.quote(p,safe="") for p in sys.argv[1].split("/")))' "$rel")
  ctype=$(file --mime-type -b "$f")
  case "$rel" in *.html) ctype=text/html;; *.css) ctype=text/css;; *.svg) ctype=image/svg+xml;; esac
  etag=$(python3 -c 'import json,sys
try: print(json.load(open(sys.argv[1])).get("etags",{}).get(sys.argv[2],""))
except Exception: print("")' "$TMP/list.json" "$rel")
  furl="$BASE/api/v1/sites/$AS_SITE/files/$enc"
  if [ -n "$etag" ]; then
    # unchanged: the service tags a file with the first 32 hex characters of the SHA-256 of its bytes (older builds: the MD5)
    if [ "$etag" = "\"$(sha256sum < "$f" | cut -c1-32)\"" ] || [ "$etag" = "\"$(md5sum < "$f" | cut -d' ' -f1)\"" ]; then n=$((n+1)); continue; fi
    cond=(-H "If-Match: $etag")
  else
    cond=(-H "If-None-Match: *")
  fi
  BOT_SEEN=0; REQ_SAFE=1; REQ_RAW=0; REQ_BYTES=$(wc -c < "$f")
  req PUT "$furl" "${cond[@]}" -H "Content-Type: $ctype" --data-binary "@$f"
  if [ "$RBOT" = 1 ]; then
    fail_bot "The upload of $rel may or may not have landed: list the site's files (GET $BASE/api/v1/sites/$AS_SITE/files)."
  fi
  if [ "$RCODE" = "412" ]; then
    # precondition failed: check before assuming. Did our content land (e.g. an earlier try after a bot check)?
    REQ_RAW=1
    req GET "$furl"
    REQ_RAW=0
    [ "$RBOT" = 0 ] || fail_bot "The upload of $rel may or may not have landed: list the site's files (GET $BASE/api/v1/sites/$AS_SITE/files)."
    if [ "$RCODE" = "200" ] && python3 -c 'import base64,json,sys
b=open(sys.argv[1],"rb").read(); w=open(sys.argv[2],"rb").read()
try:
    d=json.loads(b); got=base64.b64decode(d["content"]) if d.get("encoding")=="base64" else d["content"].encode()
except Exception:
    got=b
sys.exit(0 if got==w else 1)' "$BODY" "$f"; then
      n=$((n+1)); continue
    fi
    echo "::error::conflict on $(clean "$rel"): the file on the site differs from the local one and was changed by someone else; not overwritten"
    exit 1
  fi
  page_limit "uploading $rel"
  [ "$RCODE" = "200" ] || [ "$RCODE" = "201" ] || { echo "::error::upload of $(clean "$rel") failed ($RCODE): $(clean "$(cat "$BODY")")"; exit 1; }
  n=$((n+1))
done < <(find . "${find_args[@]}" -print0)
url=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['url'])" "$TMP/site.json" 2>/dev/null || echo "https://$AS_SITE.${BASE#https://}/")
echo "Uploaded $n files ($skipped symlinks skipped) to $url"
echo "url=$url" >> "${GITHUB_OUTPUT:-/dev/null}"
