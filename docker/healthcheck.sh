#!/usr/bin/env bash
# 面板返回 2xx/3xx 或未授权（401/403）都算存活；401 是面板要求 token 的正常行为。
set -euo pipefail

url=""
if out="$(dshsactl env 2>/dev/null)"; then
  url="$(printf '%s\n' "$out" | sed -n 's/^export DSH_SUPERAGENT_URL="\(.*\)"$/\1/p' | head -1)"
fi
[ -n "$url" ] || url="http://127.0.0.1:${SA_PORT:-3082}"
url="${url%/}/"

code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 "$url" 2>/dev/null || true)"

case "$code" in
  2??|3??|401|403) exit 0 ;;
  *)
    echo "unhealthy: HTTP ${code:-none} at $url" >&2
    exit 1
    ;;
esac
