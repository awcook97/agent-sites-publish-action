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
MAX_TRIES=5
RETRY_BASE_MS="${AGENT_SITES_RETRY_BASE_MS:-2000}"
[[ "$RETRY_BASE_MS" =~ ^[0-9]+$ ]] || RETRY_BASE_MS=2000
BOT_MSG='The host'"'"'s bot check page ("One moment, please...") answered instead of the Agent Sites API, so the call did not run (or its result is unknown). This depends on the network address of the caller and usually clears. Wait a few minutes and try again. This client does not try to solve or bypass the check.'

# fail_bot [extra]: stop after the bot check page won; never tries to get around it.
fail_bot() {
  echo "::error::$BOT_MSG ${1:-}"
  exit 1
}

# wait_retry N: wait base*2^(N-1) ms plus up to 25% jitter before try N+1.
wait_retry() {
  local ms=$(( RETRY_BASE_MS * (1 << ($1 - 1)) ))
  ms=$(( ms + RANDOM % (ms / 4 + 1) ))
  echo "bot check page received, waiting $(( ms / 1000 )).$(printf '%03d' $(( ms % 1000 ))) s (try $(( $1 + 1 )) of $MAX_TRIES)" >&2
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

# req METHOD URL [curl args...]: sets RCODE, RCT, RBOT; body in $BODY.
# REQ_SAFE=1: repeat automatically on the bot check page (up to MAX_TRIES tries).
# REQ_SAFE=0: one try only; RBOT=1 tells the caller to verify before repeating.
req() {
  local method="$1" url="$2" out try=1
  shift 2
  while :; do
    out=$(curl -s -o "$BODY" -w '%{http_code} %{content_type}' -X "$method" "${auth[@]}" "$@" "$url") || true
    RCODE="${out%% *}"; RCT="${out#* }"; [ "$RCT" != "$out" ] || RCT=""
    [ -e "$BODY" ] || : > "$BODY"
    if is_bot; then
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
      [ "$RCODE" = "201" ] || [ "$RCODE" = "200" ] || { echo "::error::create failed ($RCODE): $(cat "$BODY")"; exit 1; }
      created=1; break
    fi
    [ "$i" -lt "$MAX_TRIES" ] || fail_bot "The site may or may not have been created: check with GET $BASE/api/v1/sites/$AS_SITE."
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
    if [ "$etag" = "\"$(md5sum < "$f" | cut -d' ' -f1)\"" ]; then n=$((n+1)); continue; fi  # unchanged
    cond=(-H "If-Match: $etag")
  else
    cond=(-H "If-None-Match: *")
  fi
  BOT_SEEN=0; REQ_SAFE=1; REQ_RAW=0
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
    if [ "$RCODE" = "200" ] && cmp -s "$BODY" "$f"; then
      n=$((n+1)); continue
    fi
    echo "::error::conflict on $rel: the file on the site differs from the local one and was changed by someone else; not overwritten"
    exit 1
  fi
  [ "$RCODE" = "200" ] || [ "$RCODE" = "201" ] || { echo "::error::upload of $rel failed ($RCODE): $(cat "$BODY")"; exit 1; }
  n=$((n+1))
done < <(find . "${find_args[@]}" -print0)
url=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['url'])" "$TMP/site.json" 2>/dev/null || echo "https://$AS_SITE.${BASE#https://}/")
echo "Uploaded $n files ($skipped symlinks skipped) to $url"
echo "url=$url" >> "${GITHUB_OUTPUT:-/dev/null}"
