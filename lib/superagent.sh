#!/usr/bin/env bash
# dsh-superagent 公共库：被 bin/dshsactl（运行时）和 Makefile（开发）引用。
#   隔离 DSH_HOME + 独立端口，不碰 ~/.dsh（oh-my-dsh 应用）与 3080/3081。
#   运行时根默认 ~/.dshsa；开发时 Makefile 指到 <repo>/.sa。
# 注意：变量后面紧跟中文时必须写 ${VAR}，不能写 $VAR —— macOS 自带的 bash 3.2
# 在 UTF-8 locale 下会把中文首字节吞进变量名，报 "unbound variable"。
set -euo pipefail

SA_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
SA_CLI="${SA_CLI:-dshsactl}"
SA_STATE="${SA_STATE:-${DSH_SUPERAGENT_HOME:-$HOME/.dshsa}}"

# ---------- 可覆盖的配置（环境变量） ----------
SA_HOME="${SA_DSH_HOME:-$SA_STATE/dsh-home}"          # 隔离的 DSH_HOME
SA_SRC="${SA_SRC:-$SA_ROOT/.submodule/dsh-superagent-prototype}"       # 源码 checkout（submodule）
SA_ARTIFACTS="${SA_ARTIFACTS:-$SA_STATE/artifacts}"     # 启动日志 / 控制文件（不在源码里）
SA_TOOLCHAIN="${SA_TOOLCHAIN:-$SA_STATE/toolchain}"     # 所有本地工具都在这一个根下（不碰全局 npm）
SA_DSH_DIR="${SA_DSH_DIR:-$SA_TOOLCHAIN/dsh}"          # dsh CLI：独立 package.json，版本钉死
SA_DSH_SCOPE="$SA_DSH_DIR/node_modules/@deepseek-ai"     # 宿主包唯一来源（bundle / profile 都指这里）
SA_PROFILE="${SA_PROFILE:-${DSH_SUPERAGENT_PROFILE:-superagent}}"
SA_DSH_VERSION="${SA_DSH_VERSION:-0.2.1-rc.3}"
SA_NPM_REGISTRY="${DSH_SUPERAGENT_NPM_REGISTRY:-https://registry.npmmirror.com/}"
SA_CTL_VERSION="${DSH_SUPERAGENT_CTL_VERSION:-0.1.0}"
SA_HOST="${SA_HOST:-${DSH_SUPERAGENT_HOST:-127.0.0.1}}"   # 面板监听地址；容器里保持 loopback，由入口访问代理暴露
SA_SOURCES="${SA_SOURCES:-${DSH_SUPERAGENT_SOURCES:-github}}"
SA_PORT="${SA_PORT:-${DSH_SUPERAGENT_PORT:-}}"
SA_PNPM_STORE_DIR="${SA_PNPM_STORE_DIR:-${DSH_SUPERAGENT_PNPM_STORE_DIR:-}}"   # 容器/挂载卷里固定 store，避免与镜像层不一致
SA_DOCUMENTS_DIR="${SA_DOCUMENTS_DIR:-${DSH_SUPERAGENT_DOCUMENTS_DIR:-}}"   # 容器里没有 xdg-user-dir，显式指定默认工作区父目录
SA_REPO_URL="${SA_REPO_URL:-https://github.com/deepseek-ai/dsh-superagent-prototype.git}"
SA_TMUX_SOCKET="${SA_TMUX_SOCKET:-dsh-superagent}"    # 专用 tmux server，隔离于你的其他会话
SA_PORT_FILE="$SA_STATE/port"
SA_TOOLS="${SA_TOOLS:-$SA_STATE/bin}"                     # agent CLI 都装这里，和 dsh 一样不碰全局
SA_CNB_CLI_DIR="$SA_TOOLCHAIN/cnb-cli"                  # 官方 @cnbcool/cnb-cli：与 dsh 平级、互不影响
SA_GH_CONFIG="$SA_STATE/gh"                             # gh-agent 的 GH_CONFIG_DIR
SA_CNB_TOKEN_FILE="$SA_STATE/cnb.token"                 # 本实例的 CNB PAT 文件（600）
SA_RELEASES="$SA_STATE/releases"                        # make release 产出的 tgz
SA_RELEASES_BASE="${DSH_SUPERAGENT_RELEASES_BASE:-https://github.com/insky2005/dsh-superagent-ctl/releases/latest/download}"
SA_VERSIONS="$SA_STATE/versions"                        # 版本化安装目录
SA_CURRENT="$SA_STATE/current"                          # -> versions/<ver>
SA_PREVIOUS="$SA_STATE/previous-version"                # 回滚目标

log()  { printf '\033[32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
with_pnpm_store() {
  # SA_PNPM_STORE_DIR 为空时保持 pnpm 默认行为；容器里固定到数据卷内。
  if [ -n "${SA_PNPM_STORE_DIR:-}" ]; then
    pnpm_config_store_dir="$SA_PNPM_STORE_DIR" "$@"
  else
    "$@"
  fi
}

# ---------- 平台 ----------
sa_os() {
  # macos / linux / wsl / unknown；WSL 里要额外处理浏览器打开方式
  case "$(uname -s)" in
    Darwin) printf 'macos\n' ;;
    Linux)
      if [ -n "${WSL_DISTRO_NAME:-}" ] || grep -qi microsoft /proc/version 2>/dev/null; then
        printf 'wsl\n'
      else
        printf 'linux\n'
      fi ;;
    *) printf 'unknown\n' ;;
  esac
}

os_hint() {  # $1 = 命令名 → 当前系统上的安装提示
  local cmd="$1"
  if [ "$cmd" = pnpm ]; then
    printf 'corepack enable（或 npm install -g pnpm）\n'
    return 0
  fi
  case "$(sa_os)" in
    macos)
      case "$cmd" in
        ps) printf 'ps 应由系统自带（/bin/ps）\n' ;;
        *)  printf 'brew install %s\n' "$cmd" ;;
      esac ;;
    wsl|linux)
      case "$cmd" in
        gh)   printf 'sudo apt-get install -y gh\n' ;;
        node) printf 'sudo apt-get install -y nodejs（或用 nvm install 22）\n' ;;
        ps)   printf 'sudo apt-get install -y procps\n' ;;
        *)    printf 'sudo apt-get install -y %s\n' "$cmd" ;;
      esac ;;
    *) printf '请手动安装 %s\n' "$cmd" ;;
  esac
}

# Debian/Ubuntu 上自动补依赖：只在能免密 sudo 时尝试，失败交回给用户
apt_install_quiet() {
  [ "$(sa_os)" = macos ] && return 1
  have apt-get || return 1
  if [ "$(id -u)" = 0 ]; then
    apt-get update -qq >/dev/null 2>&1 || return 1
    apt-get install -y -qq "$@" >/dev/null 2>&1 || return 1
    return 0
  fi
  have sudo || return 1
  sudo -n true >/dev/null 2>&1 || return 1
  sudo apt-get update -qq >/dev/null 2>&1 || return 1
  sudo apt-get install -y -qq "$@" >/dev/null 2>&1 || return 1
}

system_deps_missing() {
  # 输出缺失的 apt 包名（命令名和包名不一致的在这里映射）
  local out=""
  have tmux    || out="$out tmux"
  have python3 || out="$out python3"
  have ps      || out="$out procps"
  printf '%s' "$out"
}

ensure_system_deps() {
  # WSL/Linux 上尽量补齐 init 需要的命令；macOS 保持 brew 手动安装
  [ "$(sa_os)" = macos ] && return 0
  local missing
  missing="$(system_deps_missing)"
  [ -n "$missing" ] || return 0
  warn "缺系统依赖：${missing}，尝试用 apt 安装"
  # shellcheck disable=SC2086
  if apt_install_quiet $missing; then
    if [ -n "$(system_deps_missing)" ]; then
      warn "自动安装后仍缺：$(system_deps_missing)"
    else
      log "系统依赖已安装：${missing}"
    fi
  else
    warn "自动安装失败；手动执行：sudo apt-get install -y${missing}"
  fi
}

ensure_pnpm() {
  have pnpm && return 0
  [ "$(sa_os)" = macos ] && return 1
  warn "没找到 pnpm，尝试 corepack / npm 安装"
  if have corepack; then corepack enable >/dev/null 2>&1 || true; fi
  have pnpm && return 0
  if have npm; then
    npm install -g pnpm --registry="$SA_NPM_REGISTRY" --no-audit --no-fund >/dev/null 2>&1 || true
  fi
  have pnpm
}

open_url() {  # $1 = url；成功返回 0
  local url="$1"
  case "$(sa_os)" in
    macos)
      have open && open "$url" ;;
    wsl)
      if have wslview; then wslview "$url"
      elif have explorer.exe; then
        # explorer.exe 成功打开也常返回 1，不能拿退出码判断
        explorer.exe "$url" >/dev/null 2>&1 || true
      elif have cmd.exe; then
        cmd.exe /c start "" "$url" >/dev/null 2>&1 || true
      else return 1; fi ;;
    linux)
      if have xdg-open; then xdg-open "$url" >/dev/null 2>&1
      else return 1; fi ;;
    *) return 1 ;;
  esac
}

file_stat() {  # $1 = file → "权限 大小"
  case "$(sa_os)" in
    macos) stat -f '%Sp %z bytes' "$1" 2>/dev/null ;;
    *)     stat -c '%A %s bytes' "$1" 2>/dev/null ;;
  esac
}

# ---------- 端口 ----------
port_free() {  # $1 = port
  ! (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
}

resolve_port() {
  if [ -n "${SA_PORT:-}" ]; then
    # 端口已写进本实例的 port 文件时，status/stop 仍可用；只有换新端口才检查占用
    if [ -f "$SA_PORT_FILE" ] && [ "$(cat "$SA_PORT_FILE" 2>/dev/null)" = "$SA_PORT" ]; then
      echo "$SA_PORT"; return
    fi
    port_free "$SA_PORT" || die "SA_PORT=$SA_PORT 已被占用，换一个"
    echo "$SA_PORT"; return
  fi
  if [ -f "$SA_PORT_FILE" ]; then cat "$SA_PORT_FILE"; return; fi
  local p
  for p in $(seq 3082 3099); do
    if port_free "$p"; then echo "$p"; return; fi
  done
  die "3082-3099 全被占用，请用 SA_PORT=<端口> 指定"
}

# ---------- node / dsh ----------
node_ok() {
  local v maj min
  v="$(node -v 2>/dev/null | sed 's/^v//')" || return 1
  [ -n "$v" ] || return 1
  maj="${v%%.*}"; min="$(echo "$v" | cut -d. -f2)"
  { [ "$maj" -eq 22 ] && [ "$min" -ge 19 ]; } || [ "$maj" -ge 24 ]
}

ensure_node() {
  node_ok && return 0
  local d v maj min
  for d in "$HOME"/.nvm/versions/node/v*/bin; do
    [ -x "$d/node" ] || continue
    v="$("$d/node" -v | sed 's/^v//')"; maj="${v%%.*}"; min="$(echo "$v" | cut -d. -f2)"
    if { [ "$maj" -eq 22 ] && [ "$min" -ge 19 ]; } || [ "$maj" -ge 24 ]; then
      warn "当前 node 是 $(node -v 2>/dev/null || echo none)，改用 ${v}（${d}）"
      export PATH="$d:$PATH"; return 0
    fi
  done
  die "需要 Node.js 22.19+ 或 24+（当前：$(node -v 2>/dev/null || echo 未安装)）；$(os_hint node)"
}

dsh_bin() {
  if [ -x "$SA_DSH_DIR/node_modules/.bin/dsh" ]; then
    echo "$SA_DSH_DIR/node_modules/.bin/dsh"
  elif have dsh; then command -v dsh
  else return 1; fi
}

# ---------- bundle 解析 ----------
bundle_dep() {
  local file="$SA_HOME/profiles/$SA_PROFILE/package.json"
  [ -f "$file" ] || return 0
  sed -n 's/^ *"dsh-superagent": *"\(.*\)".*/\1/p' "$file" | head -1
}

current_version() {
  [ -L "$SA_CURRENT" ] && basename "$(readlink "$SA_CURRENT")" || true
}

# 开发模式（link）用源码；发布模式（file:）用 .sa/current/package
resolve_bundle() {
  local dep; dep="$(bundle_dep)"
  case "$dep" in
    link:*) SA_BUNDLE="$SA_SRC" ;;
    file:*)
      if [ -d "$SA_CURRENT/package" ]; then SA_BUNDLE="$SA_CURRENT/package"; else SA_BUNDLE="$SA_SRC"; fi ;;
    *)
      if [ -d "$SA_CURRENT/package" ]; then SA_BUNDLE="$SA_CURRENT/package"; else SA_BUNDLE="$SA_SRC"; fi ;;
  esac
  [ -d "$SA_BUNDLE" ] || SA_BUNDLE="$SA_SRC"
  export DSH_SUPERAGENT_BUNDLE="$SA_BUNDLE"
}

# ---------- 运行环境 ----------
load_env() {
  ensure_node
  SA_PORT_RESOLVED="$(resolve_port)"
  resolve_bundle
  mkdir -p "$SA_ARTIFACTS"
  export DSH_HOME="$SA_HOME"
  export DSH_SUPERAGENT_ARTIFACTS="$SA_ARTIFACTS"
  export DSH_SUPERAGENT_PROFILE="$SA_PROFILE"
  export DSH_SUPERAGENT_URL="http://$SA_HOST:$SA_PORT_RESOLVED"
  export PATH="$SA_DSH_DIR/node_modules/.bin:$SA_TOOLS:$SA_STATE/bin:$PATH"
  if [ -s "$SA_CNB_TOKEN_FILE" ]; then export CNB_TOKEN_FILE="$SA_CNB_TOKEN_FILE"; fi
  if [ -x "$SA_CNB_CLI_DIR/node_modules/.bin/cnb" ]; then export CNB_CLI_BIN="$SA_CNB_CLI_DIR/node_modules/.bin/cnb"; fi
}

find_real_tmux() {
  # 必须排除 $SA_STATE/bin 里的 shim 自己，否则会解析成 shim 造成递归 exec
  local p oldifs
  for p in /opt/homebrew/bin/tmux /usr/local/bin/tmux /usr/bin/tmux; do
    if [ -x "$p" ] && [ "$p" != "$SA_STATE/bin/tmux" ]; then printf '%s\n' "$p"; return 0; fi
  done
  oldifs="$IFS"; IFS=:
  for p in $PATH; do
    case "$p" in
      "$SA_STATE/bin") continue ;;
    esac
    if [ -x "$p/tmux" ]; then IFS="$oldifs"; printf '%s\n' "$p/tmux"; return 0; fi
  done
  IFS="$oldifs"
  return 1
}

ensure_tmux_shim() {
  # 让仓库脚本里的 tmux 走专用 socket：环境变量一定传得进 pane，也不打扰你已有的 tmux 会话
  local real
  real="$(find_real_tmux)" || die "缺 tmux：$(os_hint tmux)"
  mkdir -p "$SA_STATE/bin"
  cat > "$SA_STATE/bin/tmux" <<EOF
#!/bin/sh
# 由 dshsactl 生成：把 tmux 调用绑到专用 socket（真实 tmux: ${real}）
if [ "\${DSH_SA_TMUX_SHIM:-}" = "1" ]; then
  echo "sa: tmux shim 递归调用被拦截（真实 tmux: ${real}）" >&2
  exit 1
fi
DSH_SA_TMUX_SHIM=1 exec "$real" -L "$SA_TMUX_SOCKET" "\$@"
EOF
  chmod +x "$SA_STATE/bin/tmux"
}

# ---------- 安装步骤（幂等） ----------
ensure_toolchain() {
  if dsh_bin >/dev/null 2>&1; then
    log "dsh CLI 已就绪：$(dsh_bin)"
    return
  fi
  log "安装 dsh CLI $SA_DSH_VERSION 到 ${SA_DSH_DIR}（不污染全局）"
  mkdir -p "$SA_DSH_DIR"
  printf '{"private":true,"dependencies":{"@deepseek-ai/dsh":"%s"}}\n' "$SA_DSH_VERSION" > "$SA_DSH_DIR/package.json"
  # 公司默认 registry 是内网 nexus，缺公开包；这里给本目录固定官方源（同 cnb-cli 的做法）。
  printf 'registry=%s\n' "$SA_NPM_REGISTRY" > "$SA_DSH_DIR/.npmrc"
  # npm 默认缓存在 ~/.npm，沙箱/属主异常时直接 EPERM；本实例用工作区内的缓存目录。
  if ! npm install --prefix "$SA_DSH_DIR" --cache "$SA_STATE/.npm-cache" --no-audit --no-fund --loglevel=error \
        "@deepseek-ai/dsh@$SA_DSH_VERSION" >/dev/null; then
    die "dsh CLI 安装失败，常见原因：
  - npm cache 属主错乱（EPERM）：sudo chown -R \$(id -u):\$(id -g) ~/.npm
  - 网络不通：export all_proxy=http://127.0.0.1:7890 后重试
  - 私有源缺包：npm config get registry"
  fi
  [ -x "$SA_DSH_DIR/node_modules/.bin/dsh" ] || die "dsh CLI 安装失败：$SA_DSH_DIR"
}

ensure_profile() {
  local dir="$SA_HOME/profiles/$SA_PROFILE"
  if [ -d "$dir" ]; then
    log "实例配置已存在，保留不动"
  else
    log "创建实例配置"
    mkdir -p "$SA_HOME"
    "$(dsh_bin)" --profile "$SA_PROFILE" --from-default-profile web --dump-config >/dev/null
    [ -d "$dir" ] || die "profile 创建失败：$dir"
  fi
  # profile 里装发布件时也要用公开源（公司默认 nexus 缺公开包）；
  # 容器里把 store-dir 固定在数据卷内，构建期（镜像层）与运行期一致。
  if [ -n "$SA_PNPM_STORE_DIR" ]; then
    printf 'registry=%s\nstore-dir=%s\n' "$SA_NPM_REGISTRY" "$SA_PNPM_STORE_DIR" > "$dir/.npmrc"
  else
    printf 'registry=%s\n' "$SA_NPM_REGISTRY" > "$dir/.npmrc"
  fi
}

source_enabled() {
  case ",$SA_SOURCES," in
    *",$1,"*) return 0 ;;
    *) return 1 ;;
  esac
}

choose_sources() {
  local default="$SA_SOURCES" answer sources="" n add
  if [ ! -t 0 ]; then
    return 0
  fi
  echo "选择要启用的来源："
  echo "  1) GitHub（必需，固定启用）"
  echo "  2) 钉钉"
  echo "  3) CNB"
  echo "  4) 飞书"
  printf "输入编号，空格或逗号分隔，直接回车用默认 [%s]：" "$default"
  read -r answer
  [ -n "$answer" ] || answer="$default"
  answer="$(printf '%s' "$answer" | tr ',' ' ')"
  for n in $answer; do
    case "$n" in
      1|github) add=github ;;
      2|dingtalk) add=dingtalk ;;
      3|cnb) add=cnb ;;
      4|feishu) add=feishu ;;
      *) warn "忽略无效选项 $n"; continue ;;
    esac
    case ",$sources," in
      *",$add,"*) ;;
      *) sources="$sources,$add" ;;
    esac
  done
  sources="$(printf '%s' "$sources" | sed 's/^,//')"
  case ",$sources," in
    *",github,"*) ;;
    *)
      warn "GitHub 目前是启动必需，已自动保留"
      if [ -z "$sources" ]; then sources=github; else sources="github,$sources"; fi
      ;;
  esac
  [ -n "$sources" ] || sources=github
  SA_SOURCES="$sources"
  echo "启用来源：$SA_SOURCES"
}

update_source_block() {
  local file="$1" id="$2" disabled="$3"
  python3 - "$file" "$id" "$disabled" <<'PY'
import sys
path, sid, disabled = sys.argv[1], sys.argv[2], sys.argv[3]
lines = open(path).read().splitlines()
out = []
i = 0
found = False
while i < len(lines):
    line = lines[i]
    if line.strip() == "- id: " + sid:
        found = True
        out.append(line)
        i += 1
        block = []
        while i < len(lines) and not lines[i].startswith("- id:"):
            block.append(lines[i])
            i += 1
        block = [b for b in block if not b.strip().startswith("disabled:")]
        block.insert(0, "  disabled: " + disabled)
        out.extend(block)
    else:
        out.append(line)
        i += 1
if not found:
    out.extend(["", "- id: " + sid, "  disabled: " + disabled])
open(path, "w").write(chr(10).join(out).rstrip() + chr(10))
PY
}

write_patch() {
  local dir="$SA_HOME/profiles/$SA_PROFILE"
  local file="$dir/cordis.patch.yml"
  local state_dir="${SA_STATE_DIR:-$SA_HOME/state/$SA_PROFILE}"
  mkdir -p "$SA_STATE" "$state_dir" "$dir"

  local web_block sa_block workspace_block="" changed=0 before="" host="$SA_HOST"
  if [ -f "$file" ]; then before="$(cksum "$file")"; fi
  web_block=$'- id: webserver\n  config:\n    host: '"$host"$'\n    port: '"$SA_PORT_RESOLVED"
  sa_block=$'- id: dsh-superagent\n  config:\n    stateDir: '"$state_dir"
  if [ -n "$SA_DOCUMENTS_DIR" ]; then
    workspace_block=$'- id: workspace-controller\n  config:\n    documentsDirectory: '"$SA_DOCUMENTS_DIR"
  fi

  if [ ! -f "$file" ] || [ "${SA_FORCE_PATCH:-0}" = "1" ]; then
    printf '# 由 dshsactl 生成：面板端口 + stateDir。改端口后 dshsactl restart；重建用 SA_FORCE_PATCH=1\n%s\n%s\n' \
      "$web_block" "$sa_block" > "$file"
    changed=1
  else
    # 空模板（只剩注释和 []）直接覆盖，否则只补缺失的条目，保留你手改的内容
    local meaningful
    meaningful="$(grep -vE '^[[:space:]]*(#.*)?$' "$file" | tr -d '[:space:]')"
    if [ -z "$meaningful" ] || [ "$meaningful" = "[]" ]; then
      printf '# 由 dshsactl 生成：面板端口 + stateDir。改端口后 dshsactl restart；重建用 SA_FORCE_PATCH=1\n%s\n%s\n' \
        "$web_block" "$sa_block" > "$file"
      changed=1
    else
      local add=''
      grep -qE '^[[:space:]]*- id: webserver' "$file" || add="$web_block"
      if ! grep -qE '^[[:space:]]*- id: dsh-superagent' "$file"; then
        if [ -n "$add" ]; then add="$add
$sa_block"; else add="$sa_block"; fi
      fi
      if [ -n "$add" ]; then printf '\n%s\n' "$add" >> "$file"; changed=1; fi
    fi
  fi

  if [ -n "$workspace_block" ] && ! grep -qE '^[[:space:]]*- id: workspace-controller' "$file"; then
    printf '\n%s\n' "$workspace_block" >> "$file"
  fi

  local src disabled
  for src in github dingtalk cnb feishu; do
    if source_enabled "$src"; then disabled=false; else disabled=true; fi
    update_source_block "$file" "dsh-superagent-$src" "$disabled"
  done
  # 已有配置只改 webserver 的 host/port，保留面板里写入的其他内容
  python3 - "$file" "$host" "$SA_PORT_RESOLVED" <<'PY'
import re, sys
path, host, port = sys.argv[1:4]
lines = open(path).read().splitlines()
out, i, found = [], 0, False
while i < len(lines):
    if lines[i].strip() == '- id: webserver':
        found = True
        out.append(lines[i])
        i += 1
        block = []
        while i < len(lines) and not lines[i].startswith('- id:'):
            block.append(lines[i]); i += 1
        for key, value in (('host', host), ('port', port)):
            pattern = re.compile(r'^(\s+' + key + r':\s*).*$')
            for index, line in enumerate(block):
                if pattern.match(line):
                    block[index] = pattern.sub(lambda m: m.group(1) + value, line)
                    break
            else:
                at = len(block)
                for index, line in enumerate(block):
                    if re.match(r'^\s+config:\s*$', line):
                        at = index + 1
                        break
                block.insert(at, '    ' + key + ': ' + value)
        out.extend(block)
    else:
        out.append(lines[i]); i += 1
if found:
    open(path, 'w').write(chr(10).join(out).rstrip() + chr(10))
PY

  if [ -n "$SA_DOCUMENTS_DIR" ]; then
    python3 - "$file" "$SA_DOCUMENTS_DIR" <<'PY'
import re, sys
path, documents = sys.argv[1:3]
lines = open(path).read().splitlines()
out, i, found = [], 0, False
while i < len(lines):
    if lines[i].strip() == '- id: workspace-controller':
        found = True
        out.append(lines[i])
        i += 1
        block = []
        while i < len(lines) and not lines[i].startswith('- id:'):
            block.append(lines[i]); i += 1
        pattern = re.compile(r'^(\s+documentsDirectory:\s*).*$')
        for index, line in enumerate(block):
            if pattern.match(line):
                block[index] = pattern.sub(lambda m: m.group(1) + documents, line)
                break
        else:
            at = len(block)
            for index, line in enumerate(block):
                if re.match(r'^\s+config:\s*$', line):
                    at = index + 1
                    break
            block.insert(at, '    documentsDirectory: ' + documents)
        out.extend(block)
    else:
        out.append(lines[i]); i += 1
if found:
    open(path, 'w').write(chr(10).join(out).rstrip() + chr(10))
PY
  fi

  if [ "$before" != "$(cksum "$file")" ]; then changed=1; fi

  local p; p="$(sed -n 's/^ *port: *\([0-9][0-9]*\)$/\1/p' "$file" | head -1)"
  [ -n "$p" ] && SA_PORT_RESOLVED="$p"
  echo "$SA_PORT_RESOLVED" > "$SA_PORT_FILE"
  if [ "$changed" = 1 ]; then
    log "实例配置已保存（端口 ${SA_PORT_RESOLVED}）"
  else
    log "实例配置未变化（端口 ${SA_PORT_RESOLVED}）"
  fi
}

verify_bundle() {
  local ver="$1" dir="$SA_HOME/profiles/$SA_PROFILE/node_modules/dsh-superagent" actual
  [ -f "$dir/lib/index.js" ] || die "安装后找不到 $dir/lib/index.js"
  actual="$(sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' "$dir/package.json" 2>/dev/null | head -1)"
  [ "$actual" = "$ver" ] || warn "profile 里的 dsh-superagent 是 ${actual:-?}，期望 $ver"
}

# 安装一个发布件：解包到 .sa/versions/<ver>，再用 file: 装进 profile
install_release_ref() {
  local ref="${1:-}" tgz="" ver staging prev canonical tmp=""
  if [ -z "$ref" ]; then
    ref="$SA_RELEASES_BASE/dsh-superagent-latest.tgz"
  fi

  case "$ref" in
    http://*|https://*|file://*)
      have curl || die "缺 curl，无法下载发布包"
      mkdir -p "$SA_RELEASES"
      tmp="$SA_RELEASES/.download-$$.tgz"
      log "下载发布包：$ref"
      curl -fsSL --http1.1 --retry 5 --retry-delay 2 --retry-all-errors "$ref" -o "$tmp" || { rm -f "$tmp"; die "下载失败：$ref"; }
      tgz="$tmp" ;;
  esac

  if [ -z "$tgz" ]; then
    if [ -f "$ref" ]; then
      tgz="$(cd "$(dirname "$ref")" && pwd)/$(basename "$ref")"
    elif [ -f "$SA_RELEASES/dsh-superagent-$ref.tgz" ]; then
      tgz="$SA_RELEASES/dsh-superagent-$ref.tgz"
    elif [ -f "$ref.tgz" ]; then
      tgz="$(cd "$(dirname "$ref.tgz")" && pwd)/$(basename "$ref.tgz")"
    else
      case "$ref" in
        [0-9]*)
          have curl || die "缺 curl，无法下载发布包"
          mkdir -p "$SA_RELEASES"
          tmp="$SA_RELEASES/.download-$$.tgz"
          log "下载发布包：$ref"
          curl -fsSL --http1.1 --retry 5 --retry-delay 2 --retry-all-errors "$SA_RELEASES_BASE/dsh-superagent-$ref.tgz" -o "$tmp" || { rm -f "$tmp"; die "下载失败：$ref"; }
          tgz="$tmp" ;;
        *) die "找不到发布包：${ref}（默认会用 $SA_RELEASES_BASE 的最新版）" ;;
      esac
    fi
  fi

  ver="$(tar -xOf "$tgz" package/package.json 2>/dev/null | sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' | head -1)"
  [ -n "$ver" ] || die "无法从发布包读取版本：$tgz"

  mkdir -p "$SA_VERSIONS" "$SA_RELEASES"
  if [ ! -d "$SA_VERSIONS/$ver/package" ]; then
    staging="$(mktemp -d "$SA_VERSIONS/.tmp.XXXXXX")"
    tar -xzf "$tgz" -C "$staging"
    [ -f "$staging/package/lib/index.js" ] || { rm -rf "$staging"; die "发布包缺 lib/index.js：$tgz"; }
    [ -f "$staging/package/scripts/dsh-superagent" ] || { rm -rf "$staging"; die "发布包缺 scripts/dsh-superagent（package.json 的 files 要包含 scripts）"; }
    mv "$staging" "$SA_VERSIONS/$ver"
    log "准备运行时 dsh-superagent ${ver}"
  else
    log "运行时 dsh-superagent ${ver} 已存在，复用"
  fi

  # 统一存成规范文件名，rollback 才能按版本找回发布件
  canonical="$SA_RELEASES/dsh-superagent-$ver.tgz"
  [ "$tgz" = "$canonical" ] || cp -f "$tgz" "$canonical"
  if [ -n "$tmp" ]; then rm -f "$tmp"; fi
  tgz="$canonical"

  if [ -n "$SA_PNPM_STORE_DIR" ]; then
    printf 'registry=%s\nstore-dir=%s\n' "$SA_NPM_REGISTRY" "$SA_PNPM_STORE_DIR" > "$SA_HOME/profiles/$SA_PROFILE/.npmrc"
  else
    printf 'registry=%s\n' "$SA_NPM_REGISTRY" > "$SA_HOME/profiles/$SA_PROFILE/.npmrc"
  fi
  log "安装运行时 dsh-superagent ${ver}"
  with_pnpm_store "$(dsh_bin)" plugin --profile "$SA_PROFILE" add "file:$tgz" >/dev/null
  verify_bundle "$ver"

  # 只有装进 profile 成功后才切 current / 记回滚点
  prev="$(current_version)"
  [ -n "$prev" ] && [ "$prev" != "$ver" ] && printf '%s\n' "$prev" > "$SA_PREVIOUS"
  if [ -e "$SA_CURRENT" ] && [ ! -L "$SA_CURRENT" ]; then die "$SA_CURRENT 不是软链，拒绝覆盖"; fi
  ln -sfn "versions/$ver" "$SA_CURRENT"
  log "当前运行时版本：$ver"
}

cmd_upgrade() {
  local ref=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --release)
        shift
        [ $# -gt 0 ] || die "--release 需要 tgz 或版本号"
        ref="$1"; shift ;;
      --release=*)
        ref="$1"; ref="$(printf '%s' "$ref" | cut -d= -f2-)"; shift ;;
      -*) die "用法：dshsactl upgrade [--release <url|tgz|版本>]" ;;
      *) ref="$1"; shift ;;
    esac
  done
  load_env
  [ -d "$SA_HOME/profiles/$SA_PROFILE" ] || die "还没安装：dshsactl init"
  install_release_ref "$ref"
  log "重启以加载新版本"
  cmd_restart || warn "重启失败；手动 $SA_CLI restart"
}

cmd_rollback() {
  local prev tgz
  load_env
  prev="$(cat "$SA_PREVIOUS" 2>/dev/null || true)"
  [ -n "$prev" ] || die "没有回滚目标（先 dshsactl upgrade）"
  tgz="$SA_RELEASES/dsh-superagent-$prev.tgz"
  [ -f "$tgz" ] || die "找不到旧版本发布包：$tgz"
  log "回滚到 $prev"
  install_release_ref "$tgz"
  log "重启以加载旧版本"
  cmd_restart || warn "重启失败；手动 $SA_CLI restart"
}

cmd_versions() {
  local cur prev dep d v mark active=0
  cur="$(current_version)"
  prev="$(cat "$SA_PREVIOUS" 2>/dev/null || true)"
  dep="$(bundle_dep)"
  case "$dep" in
    link:*) echo "模式：开发（link ${SA_SRC}）" ;;
    file:*) echo "模式：发布（当前 ${cur:-?}）"; active=1 ;;
    *)      echo "模式：未安装" ;;
  esac
  echo "已安装版本（${SA_VERSIONS}）："
  [ -d "$SA_VERSIONS" ] || { echo "  （无）"; return 0; }
  for d in "$SA_VERSIONS"/*/; do
    [ -d "$d/package" ] || continue
    v="$(basename "$d")"; mark=""
    if [ "$v" = "$cur" ]; then
      if [ "$active" = 1 ]; then mark="  ← current"; else mark="  (已安装)"; fi
    fi
    [ "$v" = "$prev" ] && mark="$mark  (rollback)"
    echo "  $v$mark"
  done
}

cmd_doctor() {
  local rc=0
  printf '%-24s %-14s %s\n' "检查项" "当前" "结论"
  printf '%-24s %-14s %s\n' "------------------------" "--------------" "------"
  row() { printf '%-24s %-14s %s\n' "$1" "$2" "$3"; }

  case "$(sa_os)" in
    macos)   row "运行环境" "macOS" "OK" ;;
    wsl)     row "运行环境" "WSL2" "OK 面板用 Windows 浏览器开 localhost" ;;
    linux)   row "运行环境" "Linux" "OK" ;;
    *)       row "运行环境" "$(uname -s)" "未知平台" ;;
  esac
  if node_ok; then row "Node.js 22.19+/24+" "$(node -v)" "OK"; else row "Node.js 22.19+/24+" "$(node -v 2>/dev/null || echo -)" "FAIL $(os_hint node)"; rc=1; fi
  if have pnpm; then row "pnpm" "$(pnpm -v)" "OK"; else row "pnpm" "-" "FAIL $(os_hint pnpm)"; rc=1; fi
  if have git; then row "git 2.32+" "$(git --version | awk '{print $3}')" "OK"; else row "git" "-" "FAIL $(os_hint git)"; rc=1; fi
  if have python3; then row "python3 3.8+" "$(python3 -V 2>&1 | awk '{print $2}')" "OK"; else row "python3" "-" "FAIL $(os_hint python3)"; rc=1; fi
  if have tmux; then row "tmux" "$(tmux -V | awk '{print $2}')" "OK"; else row "tmux" "-" "FAIL $(os_hint tmux)"; rc=1; fi
  if have ps; then row "ps（procps）" "$(command -v ps)" "OK"; else row "ps（procps）" "-" "FAIL $(os_hint ps)"; rc=1; fi
  if have gh; then row "GitHub CLI 2.48+" "$(gh --version | head -1 | awk '{print $3}')" "OK"; else row "gh" "-" "WARN 未装（GitHub Source 不可用）"; fi
  if dsh_bin >/dev/null 2>&1; then row "dsh CLI" "$("$(dsh_bin)" --version 2>/dev/null | tail -1)" "OK"; else row "dsh CLI" "-" "未装（dshsactl init 会装）"; fi

  local p; p="$(resolve_port 2>/dev/null || echo -)"
  if [ "$p" != "-" ]; then
    if port_free "$p"; then row "面板端口" "$p" "可用"; else row "面板端口" "$p" "占用"; rc=1; fi
  fi
  row "数据目录" "$SA_HOME" "$([ -d "$SA_HOME" ] && echo 已初始化 || echo 未初始化)"
  echo
  [ -d "$SA_HOME/profiles/$SA_PROFILE" ] || warn "还没初始化：dshsactl init"
  exit "$rc"
}


install_checks() {
  ensure_node
  ensure_system_deps
  ensure_pnpm  || die "缺 pnpm：$(os_hint pnpm)"
  have git     || warn "缺 git：开发构建/源码同步需要；运行时装可忽略（$(os_hint git)）"
  have python3 || die "缺 python3：$(os_hint python3)"
  have tmux    || die "缺 tmux：$(os_hint tmux)"
  have ps      || die "缺 ps（procps）：$(os_hint ps)"
  have gh      || warn "没装 gh：GitHub Source 不可用（$(os_hint gh)）"
}

install_gh_tool() {
  local os arch tag ver asset url dir binary
  case "$(uname -s)" in
    Darwin) os=macOS ;;
    Linux) os=linux ;;
    *) warn "无法自动安装 gh：不支持的系统 $(uname -s)"; return 1 ;;
  esac
  case "$(uname -m)" in
    arm64|aarch64) arch=arm64 ;;
    x86_64|amd64) arch=amd64 ;;
    *) warn "无法自动安装 gh：不支持的架构 $(uname -m)"; return 1 ;;
  esac
  tag="$(curl -fsSL --http1.1 --retry 5 --retry-delay 2 --retry-all-errors https://api.github.com/repos/cli/cli/releases/latest 2>/dev/null \
    | sed -n 's/.*"tag_name": *"v\([^"]*\)".*/\1/p' | head -1)"
  if [ -z "$tag" ]; then
    warn "无法查询 gh 最新版本；可手动安装：$(os_hint gh)"
    return 1
  fi
  ver="$tag"
  dir="$SA_STATE/.tmp-gh"
  rm -rf "$dir"
  mkdir -p "$dir" "$SA_TOOLS"
  if [ "$os" = macOS ]; then
    asset="gh_${ver}_macOS_${arch}.zip"
    url="https://github.com/cli/cli/releases/download/v${ver}/${asset}"
    if ! curl -fsSL --http1.1 --retry 5 --retry-delay 2 --retry-all-errors "$url" -o "$dir/gh.zip"; then
      warn "下载 gh 失败：$url"
      rm -rf "$dir"
      return 1
    fi
    unzip -q -o "$dir/gh.zip" -d "$dir"
    binary="$dir/gh_${ver}_macOS_${arch}/bin/gh"
  else
    asset="gh_${ver}_linux_${arch}.tar.gz"
    url="https://github.com/cli/cli/releases/download/v${ver}/${asset}"
    if ! curl -fsSL --http1.1 --retry 5 --retry-delay 2 --retry-all-errors "$url" | tar -xz -C "$dir"; then
      warn "下载 gh 失败：$url"
      rm -rf "$dir"
      return 1
    fi
    binary="$dir/gh_${ver}_linux_${arch}/bin/gh"
  fi
  if [ ! -x "$binary" ]; then
    warn "gh 压缩包里没有预期文件：$binary"
    rm -rf "$dir"
    return 1
  fi
  install -m 755 "$binary" "$SA_TOOLS/gh"
  rm -rf "$dir"
  log "GitHub CLI 已安装：$SA_TOOLS/gh"
}

ensure_github_tool() {
  local real
  mkdir -p "$SA_TOOLS" "$SA_GH_CONFIG"
  chmod 700 "$SA_TOOLS" "$SA_GH_CONFIG" 2>/dev/null || true
  real="$(command -v gh || true)"
  if [ -z "$real" ]; then
    if ! install_gh_tool; then
      warn "GitHub 来源需要 gh：$(os_hint gh)，装好后重跑 $SA_CLI init"
      return 0
    fi
    real="$SA_TOOLS/gh"
  fi
  if [ ! -f "$SA_GH_CONFIG/hosts.yml" ] && [ -f "$HOME/.config/gh-agent/hosts.yml" ]; then
    cp -R "$HOME/.config/gh-agent/." "$SA_GH_CONFIG/" 2>/dev/null || true
    chmod -R go-rwx "$SA_GH_CONFIG" 2>/dev/null || true
  fi
  printf '#!/bin/sh\nGH_CONFIG_DIR="%s" exec "%s" "$@"\n' "$SA_GH_CONFIG" "$real" > "$SA_TOOLS/gh-agent"
  chmod 755 "$SA_TOOLS/gh-agent"
  if "$SA_TOOLS/gh-agent" auth status >/dev/null 2>&1; then
    log "GitHub CLI 已登录（$SA_TOOLS/gh-agent）"
  else
    warn "GitHub CLI 还没登录：$SA_TOOLS/gh-agent auth login"
  fi
}

ensure_cnb_tools() {
  local cnb="$SA_CNB_CLI_DIR/node_modules/.bin/cnb" api="$SA_TOOLS/cnb-api"
  mkdir -p "$SA_TOOLS" "$SA_CNB_CLI_DIR"
  chmod 700 "$SA_TOOLS" 2>/dev/null || true
  if [ -x "$cnb" ]; then
    log "CNB CLI 已就绪"
  else
    printf '{"private":true}\n' > "$SA_CNB_CLI_DIR/package.json"
    if [ -n "$SA_PNPM_STORE_DIR" ]; then
      printf 'registry=%s\nstore-dir=%s\n' "$SA_NPM_REGISTRY" "$SA_PNPM_STORE_DIR" > "$SA_CNB_CLI_DIR/.npmrc"
    else
      printf 'registry=%s\n' "$SA_NPM_REGISTRY" > "$SA_CNB_CLI_DIR/.npmrc"
    fi
    if ( cd "$SA_CNB_CLI_DIR" && with_pnpm_store pnpm add @cnbcool/cnb-cli >/dev/null 2>&1 ); then
      log "CNB CLI 已安装"
    else
      warn "安装 @cnbcool/cnb-cli 失败；CNB 来源暂时不可用"
    fi
  fi
  if [ ! -x "$api" ]; then
    if [ -f "$SA_ROOT/tools/cnb-api" ]; then
      install -m 755 "$SA_ROOT/tools/cnb-api" "$api"
    else
      curl -fsSL --http1.1 --retry 5 --retry-delay 2 --retry-all-errors "$SA_RELEASES_BASE/cnb-api" -o "$api" 2>/dev/null || true
      [ -s "$api" ] && chmod 755 "$api"
    fi
  fi
  if [ -x "$api" ]; then
    log "cnb-api 已就绪（${api}）"
  else
    warn "cnb-api 未就绪；CNB 来源暂时不可用"
  fi
  local migrated=0
  if [ ! -s "$SA_CNB_TOKEN_FILE" ] && [ -s "$HOME/.config/cnb-agent/token" ]; then
    install -m 600 "$HOME/.config/cnb-agent/token" "$SA_CNB_TOKEN_FILE"
    migrated=1
  fi
  if [ -s "$SA_CNB_TOKEN_FILE" ]; then
    if [ "$migrated" = 1 ]; then
      log "已把 CNB 令牌从 ~/.config/cnb-agent/token 迁移到 ${SA_CNB_TOKEN_FILE}"
    else
      log "CNB 令牌文件已就绪：${SA_CNB_TOKEN_FILE}"
    fi
    log "CNB 还需要在面板填写仓库、CLI 和用户名"
  else
    warn "CNB 令牌还没配置：写入 $SA_CNB_TOKEN_FILE"
  fi
}

install_npm_tool() {
  local dir="$1" package="$2" bin="$3" label="$4"
  mkdir -p "$dir" "$SA_TOOLS"
  chmod 700 "$SA_TOOLS" 2>/dev/null || true
  if [ ! -x "$dir/node_modules/.bin/$bin" ]; then
    rm -rf "$dir/node_modules"
    printf '{"private":true}\n' > "$dir/package.json"
    printf 'registry=%s\n' "$SA_NPM_REGISTRY" > "$dir/.npmrc"
    log "安装 ${label}（${package}，首次可能需要几分钟）"
    # 钉钉 CLI 的 tarball 约 145MB；npm 对大包和慢链路比 pnpm 更稳。
    if ! ( cd "$dir" && npm install --no-audit --no-fund --loglevel=error --registry="$SA_NPM_REGISTRY" --cache "$SA_STATE/.npm-cache" --fetch-retries=5 --fetch-retry-mintimeout=10000 --fetch-retry-maxtimeout=60000 "$package" >/dev/null ); then
      if [ ! -x "$dir/node_modules/.bin/$bin" ]; then
        warn "${label} 安装失败（${package}）"
        return 1
      fi
    fi
  fi
  ln -sfn "$dir/node_modules/.bin/$bin" "$SA_TOOLS/$bin"
  log "${label} 已就绪（$SA_TOOLS/${bin}）"
}

ensure_dingtalk_tool() {
  if have dws; then
    log "钉钉 CLI 已就绪（dws）"
  elif ! install_npm_tool "$SA_TOOLCHAIN/dws" "dingtalk-workspace-cli" "dws" "钉钉 CLI"; then
    warn "钉钉来源不可用；装好 dws 后重跑 $SA_CLI init"
    return 0
  fi
  warn "钉钉还需要登录：dws auth login，或在面板扫码"
}

ensure_feishu_tool() {
  if have lark-cli; then
    log "飞书 CLI 已就绪（lark-cli）"
  elif ! install_npm_tool "$SA_TOOLCHAIN/lark-cli" "@larksuite/cli" "lark-cli" "飞书 CLI"; then
    warn "飞书来源不可用；装好 lark-cli 后重跑 $SA_CLI init"
    return 0
  fi
  warn "飞书还需要配置 bot 身份：参考部署文档的 lark-cli strict mode bot"
}

install_source_tools() {
  if source_enabled github; then ensure_github_tool; fi
  if source_enabled cnb; then ensure_cnb_tools; fi
  if source_enabled dingtalk; then ensure_dingtalk_tool; fi
  if source_enabled feishu; then ensure_feishu_tool; fi
}

cmd_init() {
  local release=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --release)
        shift
        [ $# -gt 0 ] || die "--release 需要 tgz 或版本号"
        release="$1"; shift ;;
      --release=*)
        release="$1"; release="$(printf '%s' "$release" | cut -d= -f2-)"; shift ;;
      *) die "用法：dshsactl init [--release <url|tgz|版本>]" ;;
    esac
  done
  install_checks
  choose_sources
  log "初始化 dshsactl（管理 dsh-superagent 运行时）"
  log "数据目录：${SA_STATE}"
  load_env
  log "面板端口：${SA_PORT_RESOLVED}"
  ensure_toolchain
  ensure_profile
  install_source_tools
  install_release_ref "$release"
  write_patch
  ensure_tmux_shim

  # 启动时只看这个标记，避免每次 docker start 都重跑 init
  mkdir -p "$SA_STATE"
  {
    echo "initialized=1"
    echo "version=$(current_version)"
    echo "profile=$SA_PROFILE"
    echo "sources=$SA_SOURCES"
    echo "host=$SA_HOST"
    echo "port=$SA_PORT_RESOLVED"
    echo "at=$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  } > "$SA_STATE/.init-done"

  log "首次在面板填写模型凭据即可；不会复制其他实例的凭据"

  local ver
  ver="$(current_version)"
  echo
  log "初始化完成"
  echo "  运行时 dsh-superagent ${ver:-?} 已安装"
  echo "  数据目录：${SA_STATE}"
  echo "  启用来源：${SA_SOURCES}"
  echo "  面板：http://127.0.0.1:${SA_PORT_RESOLVED}"
  echo
  echo "  下一步：$SA_CLI start"
  echo "  启动后打开面板，完成模型和 GitHub 仓库配置。"
}

cmd_initialized() {
  # 供容器入口判断：已初始化且 init 关键配置没变时返回 0，避免重复 init
  local marker="$SA_STATE/.init-done"
  [ -f "$marker" ] || return 1
  [ -d "$SA_HOME/profiles/$SA_PROFILE" ] || return 1
  [ -e "$SA_CURRENT" ] || return 1
  dsh_bin >/dev/null 2>&1 || return 1
  grep -qx "profile=$SA_PROFILE" "$marker" || return 1
  # 不比较 marker 里的 sources：镜像预装全部工具，运行时只切换启用状态。
  # 上次 init 即使某个来源工具安装失败也会写 marker；这里补校验，下次启动自动重试。
  if source_enabled github && [ ! -x "$SA_TOOLS/gh-agent" ]; then return 1; fi
  if source_enabled cnb && [ ! -x "$SA_TOOLS/cnb-api" ]; then return 1; fi
  if source_enabled dingtalk && [ ! -x "$SA_TOOLS/dws" ]; then return 1; fi
  if source_enabled feishu && [ ! -x "$SA_TOOLS/lark-cli" ]; then return 1; fi
  return 0
}

cmd_prepare() {
  # 只刷新 host/port 配置，不重新安装；容器每次启动都会走这里。
  [ -d "$SA_HOME/profiles/$SA_PROFILE" ] || die "还没初始化：$SA_CLI init"
  load_env
  write_patch
  if [ -n "$SA_DOCUMENTS_DIR" ]; then
    mkdir -p "$SA_DOCUMENTS_DIR"
  fi
  ensure_tmux_shim
}

cmd_run() {
  load_env
  dsh_bin >/dev/null 2>&1 || die "dsh 未安装，先 $SA_CLI init"
  [ -f "$SA_BUNDLE/scripts/dsh-superagent" ] || die "还没初始化，先 $SA_CLI init"
  # 容器入口通过 SA_RUN_LOG 让 tee 落一份日志，供反向代理读取当前 launch token；
  # 同时保留 stdout，docker logs 仍然可用。
  if [ -n "${SA_RUN_LOG:-}" ]; then
    mkdir -p "$(dirname "$SA_RUN_LOG")"
    exec > >(tee "$SA_RUN_LOG") 2>&1
  fi
  log "前台启动 dsh-superagent（容器/PID 1 模式）"
  exec "$(dsh_bin)" --profile "$SA_PROFILE" --no-open
}

cmd_version() {
  local bundle="未安装"
  if [ -d "$SA_CURRENT/package" ]; then
    bundle="$(sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' "$SA_CURRENT/package/package.json" | head -1)"
  fi
  echo "CLI      dshsactl ${SA_CTL_VERSION}"
  echo "运行时   dsh-superagent ${bundle}"
}

cmd_start() {
  load_env
  dsh_bin >/dev/null 2>&1 || die "dsh 未安装，先 $SA_CLI init"
  [ -f "$SA_BUNDLE/scripts/dsh-superagent" ] || die "还没初始化，先 $SA_CLI init"
  ensure_tmux_shim
  log "启动中…"
  local rc=0 out
  out="$(python3 "$SA_BUNDLE/scripts/dsh-superagent" start --profile "$SA_PROFILE" --url "$DSH_SUPERAGENT_URL" 2>&1)" || rc=$?
  local tok url
  tok="$(extract_token)"
  if [ -n "$tok" ]; then url="$DSH_SUPERAGENT_URL/?token=$tok"; else url="$DSH_SUPERAGENT_URL"; fi
  case "$rc" in
    0) log "dsh-superagent 已启动"; echo "  面板：$url"; echo "  状态：$SA_CLI status" ;;
    3) log "dsh-superagent 已启动，等待配置"; echo "  面板：$url"; echo "  打开面板完成模型和 GitHub 配置后会自动就绪" ;;
    2) log "dsh-superagent 已启动，但有组件报错"; echo "  详情：$SA_CLI status" ;;
    *)
      warn "启动失败（退出码 ${rc}）"
      if [ -n "$out" ]; then printf '%s\n' "$out" | tail -20; fi
      show_last_log 20
      echo "  排查：$SA_CLI doctor" ;;
  esac
  return "$rc"
}

cmd_stop() {
  load_env
  [ -f "$SA_BUNDLE/scripts/dsh-superagent" ] || die "还没初始化"
  local rc=0 out
  out="$(python3 "$SA_BUNDLE/scripts/dsh-superagent" stop --profile "$SA_PROFILE" --url "$DSH_SUPERAGENT_URL" 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ]; then log "已停止"; else warn "停止失败"; printf "%s\n" "$out"; fi
  return "$rc"
}

cmd_restart() {
  cmd_stop >/dev/null 2>&1 || true
  cmd_start
}

cmd_status() {
  load_env
  [ -f "$SA_BUNDLE/scripts/dsh-superagent" ] || die "还没初始化：$SA_CLI init"
  local rc=0 out detail
  out="$(python3 "$SA_BUNDLE/scripts/dsh-superagent" status --profile "$SA_PROFILE" --url "$DSH_SUPERAGENT_URL" 2>&1)" || rc=$?
  if [ "${1:-}" = "--json" ]; then
    printf "%s\n" "$out"
    return "$rc"
  fi
  detail="$(printf "%s" "$out" | python3 -c 'import json,sys
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(0)
parts = []
s = d.get("setup") or {}
e = d.get("errors") or {}
if s.get("detail"):
    parts.append(s["detail"])
parts += [f"{k}: {v}" for k, v in e.items()]
print("；".join(parts))' 2>/dev/null || true)"
  case "$rc" in
    0) log "dsh-superagent 正常运行" ;;
    1) log "dsh-superagent 未运行" ;;
    2) log "dsh-superagent 运行中，但有组件报错" ;;
    3) log "dsh-superagent 已启动，等待配置" ;;
    *) warn "无法读取状态（退出码 ${rc}）" ;;
  esac
  [ -n "$detail" ] && echo "  $detail"
  echo "  面板：$DSH_SUPERAGENT_URL"
  [ "$rc" -eq 1 ] && echo "  启动：$SA_CLI start"
  return "$rc"
}

newest_log() {
  local f
  f="$(ls -t "$SA_ARTIFACTS"/dsh-superagent-"$SA_PROFILE"-*.log 2>/dev/null | head -1 || true)"
  [ -n "$f" ] && printf '%s\n' "$f"
}

extract_token() {
  # 面板要带 ?token= 才能进，dsh 启动日志里会打印
  local f tok
  f="$(newest_log)" || return 0
  [ -n "$f" ] || return 0
  tok="$(grep -o 'token=[A-Za-z0-9_-]\{10,\}' "$f" 2>/dev/null | tail -1 | cut -d= -f2 || true)"
  [ -n "$tok" ] && printf '%s\n' "$tok"
}

show_last_log() {
  local f n="${1:-15}"
  f="$(newest_log || true)"
  if [ -n "$f" ]; then
    echo "--- 最新日志：${f}（尾部 $n 行）---"
    tail -n "$n" "$f"
  else
    echo "--- 还没有日志文件（$SA_ARTIFACTS/）---"
  fi
}

cmd_logs() {
  local follow=0; [ "${1:-}" = "-f" ] && follow=1
  local f; f="$(newest_log || true)"
  [ -n "$f" ] || die "没有日志：$SA_ARTIFACTS/（先 $SA_CLI start）"
  echo "==> $f"
  if [ "$follow" = 1 ]; then tail -n 40 -f "$f"; else tail -n 120 "$f"; fi
}

cmd_open() {
  load_env
  local tok url
  tok="$(extract_token)"
  if [ -n "$tok" ]; then
    url="$DSH_SUPERAGENT_URL/?token=$tok"
  else
    url="$DSH_SUPERAGENT_URL"
    warn "日志里没找到 token（服务没跑过？）；先 $SA_CLI start"
  fi
  if open_url "$url"; then
    log "打开 $url"
  else
    warn "没法自动打开浏览器，手动访问：$url"
  fi
}

cmd_env() {
  load_env
  cat <<EOF
# source 这段进入隔离环境：dshsactl env > /tmp/sa.env && . /tmp/sa.env
export DSH_HOME="$SA_HOME"
export PATH="$SA_DSH_DIR/node_modules/.bin:$SA_TOOLS:$SA_STATE/bin:\$PATH"
export DSH_SUPERAGENT_PROFILE="$SA_PROFILE"
export DSH_SUPERAGENT_URL="$DSH_SUPERAGENT_URL"
export SA_SRC="$SA_SRC"
export DSH_SUPERAGENT_BUNDLE="$SA_BUNDLE"
export DSH_SUPERAGENT_ARTIFACTS="$SA_ARTIFACTS"
EOF
}

cmd_creds() {
  load_env
  local dst="$SA_HOME/.credentials.yaml"
  echo "凭据文件：$dst"
  if [ -f "$dst" ]; then
    echo "  状态：已存在  $(file_stat "$dst" || true)"
    if grep -q '^  DEEPSEEK_API_KEY:' "$dst" 2>/dev/null; then
      echo "  注意：文件里已有 DEEPSEEK_API_KEY，它会盖住同名的环境变量"
    fi
  else
    echo "  状态：尚未生成 —— 在面板 Models 页填一次 API key 就会出现"
  fi
  echo "  本脚本从不复制任何外部凭据（不读 ~/.dsh，也不读别的 home）"
  echo
  echo "配置方式（优先级从高到低）："
  echo "  1) 面板 Models 页填 API key      → 写进上面这个文件，最高优先级"
  echo "  2) export DEEPSEEK_API_KEY=sk-…  → 文件里没有该条目时才生效"
  echo "  3) cordis.patch.yml 给 credentials 插件加 path: /path/to/creds.yaml"
  echo
  echo "想让环境变量生效：rm -f \"$dst\" 后再 export 并 dshsactl restart"
}

cmd_tmux() { load_env; ensure_tmux_shim; exec tmux "$@"; }

cmd_uninstall() {
  local yes=0 all=0 size="" entry
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes|-y) yes=1; shift ;;
      --all) all=1; shift ;;
      -h|--help) echo "用法：$SA_CLI uninstall [--yes] [--all]"; return 0 ;;
      *) die "用法：$SA_CLI uninstall [--yes] [--all]" ;;
    esac
  done

  [ -n "$SA_STATE" ] || die "运行时根为空，拒绝删除"
  case "$SA_STATE" in
    /|"$HOME"|"$HOME/") die "拒绝删除 ${SA_STATE}" ;;
  esac

  if [ -e "$SA_STATE" ]; then
    size="$(du -sh "$SA_STATE" 2>/dev/null | cut -f1 | tr -d "[:space:]" || true)"
  fi

  echo "将删除运行时根：${SA_STATE}${size:+（${size}）}"
  if [ -d "$SA_STATE" ]; then
    for entry in dsh-home toolchain versions releases artifacts bin gh; do
      [ -e "$SA_STATE/$entry" ] && echo "  - $entry/"
    done
    for entry in secrets.env cnb.token port; do
      [ -e "$SA_STATE/$entry" ] && echo "  - $entry"
    done
  else
    echo "  （目录不存在，没有运行数据）"
  fi

  if [ "$yes" != 1 ]; then
    if [ -t 0 ]; then
      printf "不可恢复。输入 yes 继续："
      read -r answer
      [ "$answer" = "yes" ] || { echo "已取消"; return 1; }
    else
      die "非交互模式请加 --yes"
    fi
  fi

  if [ -d "$SA_STATE" ]; then
    load_env
    if [ -f "$SA_BUNDLE/scripts/dsh-superagent" ]; then
      log "停止服务"
      if cmd_stop; then log "服务已停止"; else warn "服务未运行或停止失败，继续删除"; fi
    else
      warn "没有已安装的 bundle，跳过 stop"
    fi
    log "删除：${SA_STATE}"
    rm -rf "$SA_STATE" || die "删除失败：${SA_STATE}"
    [ ! -e "$SA_STATE" ] || die "删除后仍存在：${SA_STATE}"
    log "已删除运行时根：${SA_STATE}（${size:-?}）"
  else
    log "运行时根不存在，跳过删除"
  fi

  log "卸载完成"
  if [ "$all" = 1 ]; then
    if [ -f "$SA_ROOT/lib/dev.sh" ]; then
      warn "开发目录里的 dshsactl 不删除：${SA_ROOT}/bin/dshsactl"
    else
      local self
      self="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
      log "删除 CLI：${self}"
      if rm -f "$self"; then
        echo "CLI 已删除：${self}"
      else
        warn "删除 CLI 失败：${self}"
      fi
    fi
  else
    echo "CLI 保留：${SA_CLI}（加 --all 可一起删除）"
  fi
}


# ---------- agent CLI（cnb-api / gh-agent），与 dsh 一样只装在本实例内 ----------

# bundle 自带的 @deepseek-ai 副本必须与运行时同版本，否则同一个 Symbol 服务在两边不是同一份
usage_runtime() {
  cat <<EOF
dsh-superagent 运行时

  $SA_CLI init                 初始化或重装（可选择来源，自动下载最新版）
  $SA_CLI start                启动
  $SA_CLI stop                 停止
  $SA_CLI restart              重启
  $SA_CLI status               查看运行状态（--json 输出原始状态）
  $SA_CLI logs [-f]            查看日志
  $SA_CLI open                 打开管理面板
  $SA_CLI upgrade              升级到最新版
  $SA_CLI uninstall            卸载（--all 连 CLI 一起删）
  $SA_CLI doctor               检查环境
  $SA_CLI version              查看版本
  $SA_CLI run                  前台运行（容器/PID 1 用）
  $SA_CLI help                 显示本帮助

高级命令：env、creds、versions、rollback、tmux、prepare、initialized
数据目录：${SA_STATE}（DSH_SUPERAGENT_HOME 可覆盖）
EOF
}

run_runtime() {
  local action="${1:-}"
  [ "$#" -gt 0 ] && shift
  case "$action" in
    doctor)    cmd_doctor ;;
    init|setup) cmd_init "$@" ;;
    install)
      warn "install 已更名为 init（本次仍按 init 执行）"
      cmd_init "$@" ;;
    start)     cmd_start ;;
    stop)      cmd_stop ;;
    restart)   cmd_restart ;;
    status)    cmd_status "$@" ;;
    version)   cmd_version ;;
    run)       cmd_run ;;
    prepare)   cmd_prepare ;;
    initialized) cmd_initialized ;;
    logs)      cmd_logs "${1:-}" ;;
    open)      cmd_open ;;
    env)       cmd_env ;;
    creds)     cmd_creds ;;
    versions)  cmd_versions ;;
    upgrade)   cmd_upgrade "$@" ;;
    rollback)  cmd_rollback ;;
    tmux)      cmd_tmux "$@" ;;
    uninstall) cmd_uninstall "$@" ;;
    help)      usage_runtime ;;
    ""|-h|--help) usage_runtime ;;
    release|link|build|test|lint|sync|setup|tools|cnb-config)
      die "这是开发命令：make $action" ;;
    *) usage_runtime; die "未知命令：$action" ;;
  esac
}

