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
code=$(curl -s -o /tmp/as_site.json -w '%{http_code}' "${auth[@]}" "$BASE/api/v1/sites/$AS_SITE")
if [ "$code" = "404" ]; then
  code=$(curl -s -o /tmp/as_site.json -w '%{http_code}' "${auth[@]}" -H 'Content-Type: application/json' \
    -d "{\"name\":\"$AS_SITE\"}" "$BASE/api/v1/sites")
  [ "$code" = "201" ] || [ "$code" = "200" ] || { echo "::error::create failed ($code): $(cat /tmp/as_site.json)"; exit 1; }
elif [ "$code" != "200" ]; then echo "::error::site lookup failed ($code)"; exit 1; fi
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
  code=$(curl -s -o /tmp/as_put.json -w '%{http_code}' -X PUT "${auth[@]}" -H "Content-Type: $ctype" \
    --data-binary "@$f" "$BASE/api/v1/sites/$AS_SITE/files/$enc")
  [ "$code" = "200" ] || [ "$code" = "201" ] || { echo "::error::upload of $rel failed ($code): $(cat /tmp/as_put.json)"; exit 1; }
  n=$((n+1))
done < <(find . "${find_args[@]}" -print0)
url=$(python3 -c "import json;print(json.load(open('/tmp/as_site.json'))['url'])" 2>/dev/null || echo "https://$AS_SITE.${BASE#https://}/")
echo "Uploaded $n files ($skipped symlinks skipped) to $url"
echo "url=$url" >> "${GITHUB_OUTPUT:-/dev/null}"
