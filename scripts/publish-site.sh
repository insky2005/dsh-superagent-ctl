#!/usr/bin/env bash
# Publish site/ to the gh-pages branch that GitHub Pages serves.
# Usage: make site-publish   (or ./scripts/publish-site.sh)
set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$repo_root"

test -f site/index.html || { echo "site/index.html not found" >&2; exit 1; }
test -f site/CNAME || { echo "site/CNAME not found" >&2; exit 1; }
cname=$(tr -d '[:space:]' < site/CNAME)
test "$cname" = "dshsactl.mocampus.cn" || { echo "unexpected CNAME: $cname" >&2; exit 1; }

remote_url="${SITE_PUBLISH_REMOTE_URL:-$(git remote get-url origin)}"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/dshsa-site.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

cp -R site/. "$tmp/"
cd "$tmp"
git init -q -b gh-pages
git config user.name "${GIT_AUTHOR_NAME:-dsh-superagent site}"
git config user.email "${GIT_AUTHOR_EMAIL:-ci@example.invalid}"
git add -A
git commit -q -m "site: publish $(date -u +%Y-%m-%dT%H:%M:%SZ)"
git push --force "$remote_url" HEAD:gh-pages

echo "published ${cname} (gh-pages -> $remote_url)"
