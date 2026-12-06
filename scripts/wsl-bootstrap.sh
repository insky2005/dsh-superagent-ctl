#!/usr/bin/env bash
# Windows（WSL2）引导脚本：由 install.ps1 调用，不要在 macOS/Linux 上直接用。
#
#   deps   以 root 在发行版里跑：装系统依赖 + Node + pnpm
#   user   以普通用户跑：装 dshsactl，可选 init + start
#
# 环境变量：
#   DSH_SUPERAGENT_BASE          发布件根（默认 GitHub Releases latest）
#   DSH_SUPERAGENT_NPM_REGISTRY  npm 源（默认 npmmirror）
#   DSH_SUPERAGENT_NODE_VERSION  固定 Node 版本（默认取 22.x 最新）
#   DSH_SUPERAGENT_NODE_MIRROR   空格分隔的 Node 下载镜像，按顺序尝试
set -euo pipefail

BASE="${DSH_SUPERAGENT_BASE:-https://github.com/insky2005/dsh-superagent-ctl/releases/latest/download}"
NPM_REGISTRY="${DSH_SUPERAGENT_NPM_REGISTRY:-https://registry.npmmirror.com/}"
NODE_MIRRORS="${DSH_SUPERAGENT_NODE_MIRROR:-https://nodejs.org/dist https://npmmirror.com/mirrors/node}"

log()  { printf '\033[32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

is_wsl() {
  [ -n "${WSL_DISTRO_NAME:-}" ] && return 0
  grep -qi microsoft /proc/version 2>/dev/null
}

usage() {
  cat <<'EOF'
用法：wsl-bootstrap.sh <deps|user> [选项]

  deps                    以 root 装系统依赖（curl/git/tmux/python3/Node/pnpm）
  user [--prefix <dir>]   以普通用户装 dshsactl
       [--start]          装完立刻 init + start
EOF
}

node_version_ok() {
  local v maj min
  v="$(node -v 2>/dev/null | sed 's/^v//')" || return 1
  [ -n "$v" ] || return 1
  maj="${v%%.*}"
  min="$(printf '%s' "$v" | cut -d. -f2)"
  [ -n "$maj" ] || return 1
  if [ "$maj" -eq 22 ] && [ "$min" -ge 19 ]; then return 0; fi
  [ "$maj" -ge 24 ]
}

latest_node_version() {
  local want url json v
  want="${DSH_SUPERAGENT_NODE_VERSION:-}"
  if [ -n "$want" ]; then
    case "$want" in v*) printf '%s\n' "$want" ;; *) printf 'v%s\n' "$want" ;; esac
    return 0
  fi
  for url in $NODE_MIRRORS; do
    json="$(curl -fsSL --http1.1 --retry 3 --retry-delay 2 "$url/index.json" 2>/dev/null || true)"
    [ -n "$json" ] || continue
    v="$(printf '%s' "$json" | grep -o '"version":"v22\.[0-9]*\.[0-9]*"' | head -1 | cut -d'"' -f4)"
    [ -n "$v" ] || v="$(printf '%s' "$json" | grep -o '"version":"v24\.[0-9]*\.[0-9]*"' | head -1 | cut -d'"' -f4)"
    [ -n "$v" ] || continue
    printf '%s\n' "$v"
    return 0
  done
  return 1
}

node_arch() {
  case "$(uname -m)" in
    x86_64|amd64)   printf 'x64\n' ;;
    aarch64|arm64)  printf 'arm64\n' ;;
    *) return 1 ;;
  esac
}

install_node() {
  local ver arch base url dest stage
  ver="$(latest_node_version)" || die "无法确定 Node 版本：检查网络，或用 DSH_SUPERAGENT_NODE_VERSION 指定"
  arch="$(node_arch)" || die "不支持的 CPU 架构：$(uname -m)"
  dest="/usr/local/lib/nodejs/$ver"
  if [ -x "$dest/bin/node" ]; then
    link_node_bins "$dest"
    return 0
  fi
  mkdir -p /usr/local/lib/nodejs
  for base in $NODE_MIRRORS; do
    url="$base/$ver/node-$ver-linux-$arch.tar.xz"
    log "下载 Node ${ver}（${url}）"
    if ! curl -fsSL --http1.1 --retry 5 --retry-delay 2 --retry-all-errors "$url" -o /tmp/dshsa-node.tar.xz; then
      warn "下载失败：$url"
      continue
    fi
    stage="$(mktemp -d /usr/local/lib/nodejs/.stage.XXXXXX)"
    if ! tar -xJf /tmp/dshsa-node.tar.xz -C "$stage" 2>/dev/null; then
      warn "解包失败：${url}（缺 xz-utils？）"
      rm -rf "$stage"; continue
    fi
    rm -f /tmp/dshsa-node.tar.xz
    rm -rf "$dest"
    mv "$stage/node-$ver-linux-$arch" "$dest"
    rm -rf "$stage"
    link_node_bins "$dest"
    return 0
  done
  return 1
}

link_node_bins() {
  local dest="$1" b
  for b in node npm npx corepack; do
    [ -e "$dest/bin/$b" ] || continue
    ln -sfn "$dest/bin/$b" "/usr/local/bin/$b"
  done
  # npm 用 node 的真实路径推导全局前缀：tarball 装在 /usr/local/lib/nodejs 下时，
  # npm -g 会把 pnpm 装进那个目录（不在 PATH 上）。显式把全局前缀钉到 /usr/local。
  mkdir -p "$dest/etc" /usr/local/lib/node_modules
  printf 'prefix=/usr/local\n' > "$dest/etc/npmrc"
  hash -r 2>/dev/null || true
}

ensure_pnpm() {
  have pnpm && return 0
  local prefix
  log "安装 pnpm（npm -g，源：${NPM_REGISTRY}）"
  npm install -g pnpm --registry="$NPM_REGISTRY" --no-audit --no-fund >/dev/null 2>&1 || true
  have pnpm && return 0
  # npm 全局前缀不在 PATH 上时，把装好的 pnpm 软链到 /usr/local/bin
  prefix="$(npm config get prefix 2>/dev/null || true)"
  if [ -n "$prefix" ] && [ -x "$prefix/bin/pnpm" ]; then
    ln -sfn "$prefix/bin/pnpm" /usr/local/bin/pnpm 2>/dev/null || true
    have pnpm && return 0
  fi
  if have corepack; then
    warn "npm -g 装完仍找不到 pnpm，改用 corepack"
    corepack enable >/dev/null 2>&1 || true
    corepack prepare pnpm@latest --activate >/dev/null 2>&1 || true
    have pnpm && return 0
  fi
  return 1
}

cmd_deps() {
  [ "$(id -u)" = 0 ] || die "deps 需要 root：用 wsl -u root 调用"
  is_wsl || warn "当前不是 WSL 环境，仍按 Debian/Ubuntu 继续"
  export DEBIAN_FRONTEND=noninteractive

  log "更新 apt 索引（WSL 网络不通时先检查 Windows 代理）"
  if ! apt-get update -qq; then
    warn "apt-get update 失败，重试一次"
    apt-get update -qq || die "apt-get update 失败：换源或检查网络后重试"
  fi

  local missing="" pkg
  for pkg in curl ca-certificates git tmux procps python3 xz-utils; do
    dpkg -s "$pkg" >/dev/null 2>&1 || missing="$missing $pkg"
  done
  if [ -n "$missing" ]; then
    log "安装系统依赖：$missing"
    # shellcheck disable=SC2086
    apt-get install -y -qq $missing >/dev/null || die "apt-get install 失败：$missing"
  else
    log "系统依赖已就绪（curl / git / tmux / procps / python3 / xz-utils）"
  fi

  if node_version_ok; then
    log "Node 已就绪：$(node -v)"
  else
    log "安装 Node.js（需要 22.19+ 或 24+）"
    install_node || die "Node 安装失败：可用 DSH_SUPERAGENT_NODE_MIRROR 换镜像后重试"
    node_version_ok || die "Node 安装后仍不满足版本要求：$(node -v 2>/dev/null || echo 未安装)"
    log "Node 已就绪：$(node -v)"
  fi

  ensure_pnpm || die "pnpm 安装失败：进入 WSL 执行 npm install -g pnpm 后重试"
  log "pnpm 已就绪：$(pnpm -v)"
}

cmd_user() {
  local prefix="" start=0 tmp=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --prefix)
        shift
        [ $# -gt 0 ] || die "--prefix 需要目录"
        prefix="$1"; shift ;;
      --start) start=1; shift ;;
      -h|--help) usage; return 0 ;;
      *) die "未知参数：$1" ;;
    esac
  done

  [ -n "${HOME:-}" ] || die "HOME 为空，无法确定安装位置"
  [ "$(id -u)" != 0 ] || die "user 子命令不要用 root 跑（会把 CLI 装到 /root）"
  is_wsl && log "WSL 发行版：${WSL_DISTRO_NAME:-unknown}"
  have curl || die "缺 curl：先让 install.ps1 跑 deps，或 sudo apt-get install -y curl"

  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT

  log "下载安装器：$BASE/install.sh"
  curl -fsSL --http1.1 --retry 5 --retry-delay 2 --retry-all-errors "$BASE/install.sh" -o "$tmp/install.sh" \
    || die "下载失败：$BASE/install.sh（可用 DSH_SUPERAGENT_BASE 指到镜像）"

  if [ -n "$prefix" ]; then
    bash "$tmp/install.sh" --prefix "$prefix"
  else
    bash "$tmp/install.sh"
  fi

  local cli="${HOME}/.local/bin/dshsactl"
  if [ -n "$prefix" ]; then cli="$prefix/bin/dshsactl"; fi
  [ -x "$cli" ] || die "安装后找不到 CLI：$cli"
  log "CLI 已安装：$cli"

  case ":$PATH:" in
    *":$(dirname "$cli"):"*) ;;
    *) warn "$(dirname "$cli") 不在当前 PATH；在 WSL 里新开终端（或 source ~/.profile）再敲命令" ;;
  esac

  if [ "$start" = 1 ]; then
    log "初始化（会问启用哪些来源，直接回车用默认 github）"
    "$cli" init
    log "启动"
    "$cli" start || warn "start 返回非 0：用 $cli status 查看"
    "$cli" open || true
  else
    cat <<EOF

下一步（在 WSL 终端里）：

  cd ~
  dshsactl init     # 非交互时默认只启用 github 来源；交互可多选
  dshsactl start
  dshsactl open     # 用 Windows 浏览器打开面板
EOF
  fi
}

case "${1:-}" in
  deps) shift; cmd_deps ;;
  user) shift; cmd_user "$@" ;;
  -h|--help|"") usage ;;
  *) usage; die "未知子命令：$1" ;;
esac
