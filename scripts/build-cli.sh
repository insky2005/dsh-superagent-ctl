#!/usr/bin/env bash
# 生成独立运行时 CLI：把 lib/superagent.sh 与入口拼成一个文件，
# 安装后不依赖仓库目录，也不包含任何开发命令（release/link/build/test...）。
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
OUT="${1:-$ROOT/dist/dshsactl}"
mkdir -p "$(dirname "$OUT")"

{
  printf '#!/usr/bin/env bash\n'
  tail -n +2 "$ROOT/lib/superagent.sh"
  printf '\nrun_runtime "$@"\n'
} > "$OUT"
chmod 755 "$OUT"
printf '%s\n' "$OUT"
