#!/usr/bin/env bash
# 容器入口：只在首次启动（或 init 配置变化）时执行 dshsactl init，然后前台运行。
set -euo pipefail

export DSH_SUPERAGENT_HOME="${DSH_SUPERAGENT_HOME:-/data}"
export DSH_SUPERAGENT_PROFILE="${DSH_SUPERAGENT_PROFILE:-superagent}"
export DSH_SUPERAGENT_SOURCES="${DSH_SUPERAGENT_SOURCES:-github}"
export SA_PORT="${SA_PORT:-${DSH_SUPERAGENT_PORT:-3082}}"
export SA_HOST="${SA_HOST:-${DSH_SUPERAGENT_HOST:-127.0.0.1}}"
export SA_PNPM_STORE_DIR="${SA_PNPM_STORE_DIR:-${DSH_SUPERAGENT_PNPM_STORE_DIR:-/data/.pnpm-store}}"
export SA_DOCUMENTS_DIR="${SA_DOCUMENTS_DIR:-${DSH_SUPERAGENT_DOCUMENTS_DIR:-/data/workspaces}}"
export DSH_SUPERAGENT_NPM_REGISTRY="${DSH_SUPERAGENT_NPM_REGISTRY:-https://registry.npmmirror.com/}"

access_password="${DSH_SUPERAGENT_ACCESS_PASSWORD:-}"
if [ -n "${DSH_SUPERAGENT_ACCESS_PASSWORD_FILE:-}" ]; then
  [ -r "${DSH_SUPERAGENT_ACCESS_PASSWORD_FILE}" ] || {
    echo "[x] 读不到 DSH_SUPERAGENT_ACCESS_PASSWORD_FILE：${DSH_SUPERAGENT_ACCESS_PASSWORD_FILE}" >&2
    exit 1
  }
  access_password="$(cat "${DSH_SUPERAGENT_ACCESS_PASSWORD_FILE}")"
fi
auto_login="${DSH_SUPERAGENT_AUTO_LOGIN:-0}"
export SA_RUN_LOG="${SA_RUN_LOG:-${DSH_SUPERAGENT_HOME}/artifacts/dsh-superagent-run.log}"

# docker run <image> <command> 时直接执行命令，方便排障
if [ "$#" -gt 0 ]; then
  exec "$@"
fi

force="${DSH_SUPERAGENT_FORCE_INIT:-0}"
auto="${DSH_SUPERAGENT_AUTO_INIT:-1}"

if [ "$force" = "1" ] || ! dshsactl initialized; then
  if [ "$auto" != "1" ]; then
    echo "[x] ${DSH_SUPERAGENT_HOME} 尚未初始化，且 DSH_SUPERAGENT_AUTO_INIT=${auto}" >&2
    exit 1
  fi
  echo "==> 未初始化或 init 配置已变化，执行 dshsactl init"
  init_args=()
  if [ -n "${DSH_SUPERAGENT_RELEASE:-}" ]; then
    init_args+=(--release "${DSH_SUPERAGENT_RELEASE}")
  fi
  dshsactl init "${init_args[@]}"
else
  echo "==> 已初始化，跳过 init（${DSH_SUPERAGENT_HOME}）"
fi

# 只刷新 host/port，不动已安装的版本和用户配置。
dshsactl prepare

# docker rm -f / 强制杀进程可能留下 proper-lockfile 锁；容器启动时本 profile
# 一定没有 dsh 进程，可以安全清掉，避免下次启动报 "Lock file is already being held"。
state_root="${SA_DSH_HOME:-${DSH_SUPERAGENT_HOME}/dsh-home}"
stale_lock="${state_root}/state/${DSH_SUPERAGENT_PROFILE}.lock"
if [ -d "$stale_lock" ]; then
  echo "==> 清理上次强制退出留下的锁：${stale_lock}"
  rm -rf "$stale_lock"
fi

# dsh-superagent 的 orchestrator 要求 Web 服务只监听 loopback，所以容器里
# dsh 绑 127.0.0.1；访问代理监听容器 eth0:SA_PORT，负责密码登录和自动注入 token。
proxy_host="${SA_PROXY_HOST:-auto}"
if [ "$proxy_host" = "auto" ] || [ -z "$proxy_host" ]; then
  proxy_host="$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+(\.[0-9]+){3}$' | grep -v '^127\.' | head -1 || true)"
fi
if [ -z "$proxy_host" ]; then
  echo "[x] 找不到容器非 loopback 地址；可用 SA_PROXY_HOST=<容器IP> 指定" >&2
  exit 1
fi

mkdir -p "$(dirname "$SA_RUN_LOG")"
: > "$SA_RUN_LOG"
export DSH_PROXY_HOST="$proxy_host"
export DSH_PROXY_PORT="$SA_PORT"
export DSH_PROXY_TARGET_PORT="$SA_PORT"
export DSH_PROXY_TOKEN_FILE="$SA_RUN_LOG"
export DSH_PROXY_PASSWORD="$access_password"
export DSH_PROXY_AUTO_LOGIN="$auto_login"

node /usr/local/bin/dsh-proxy.cjs &
proxy_pid=$!
sleep 0.5
if ! kill -0 "$proxy_pid" 2>/dev/null; then
  echo "[x] 访问代理启动失败，查看上面的 node 错误" >&2
  exit 1
fi

if [ -n "$access_password" ]; then
  echo "==> 访问：http://<服务器地址>:${SA_PORT}/（输入访问密码，登录一次可用 30 天）"
elif [ "$auto_login" = "1" ]; then
  echo "==> 访问：http://<服务器地址>:${SA_PORT}/（免密码自动登录，仅限可信网络）"
else
  echo "==> 访问：http://<服务器地址>:${SA_PORT}/（需要 token：make docker-token）"
fi

echo "==> 启动 dsh-superagent（面板端口 ${SA_PORT}）"
exec dshsactl run
