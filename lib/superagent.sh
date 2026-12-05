#!/usr/bin/env bash
# dsh-superagent 公共库：被 bin/dsactl（运行时）和 bin/dsadev（开发）引用。
#   隔离 DSH_HOME + 独立端口，不碰 ~/.dsh（oh-my-dsh 应用）与 3080/3081。
#   运行时根默认 ~/.dsh-superagent；开发时由 dsadev 指到 <repo>/.sa。
# 注意：变量后面紧跟中文时必须写 ${VAR}，不能写 $VAR —— macOS 自带的 bash 3.2
# 在 UTF-8 locale 下会把中文首字节吞进变量名，报 "unbound variable"。
set -euo pipefail

SA_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
SA_CLI="${SA_CLI:-dsactl}"
SA_STATE="${SA_STATE:-${DSH_SUPERAGENT_HOME:-$HOME/.dsh-superagent}}"

# ---------- 可覆盖的配置（环境变量） ----------
SA_HOME="${SA_DSH_HOME:-$SA_STATE/dsh-home}"          # 隔离的 DSH_HOME
SA_SRC="${SA_SRC:-$SA_ROOT/.submodule/dsh-superagent-prototype}"       # 源码 checkout（submodule）
SA_ARTIFACTS="${SA_ARTIFACTS:-$SA_STATE/artifacts}"     # 启动日志 / 控制文件（不在源码里）
SA_TOOLCHAIN="${SA_TOOLCHAIN:-$SA_STATE/toolchain}"     # 所有本地工具都在这一个根下（不碰全局 npm）
SA_DSH_DIR="${SA_DSH_DIR:-$SA_TOOLCHAIN/dsh}"          # dsh CLI：独立 package.json，版本钉死
SA_DSH_SCOPE="$SA_DSH_DIR/node_modules/@deepseek-ai"     # 宿主包唯一来源（bundle / profile 都指这里）
SA_PROFILE="${SA_PROFILE:-superagent}"
SA_DSH_VERSION="${SA_DSH_VERSION:-0.2.1-rc.3}"
SA_REPO_URL="${SA_REPO_URL:-https://github.com/deepseek-ai/dsh-superagent-prototype.git}"
SA_TMUX_SOCKET="${SA_TMUX_SOCKET:-dsh-superagent}"    # 专用 tmux server，隔离于你的其他会话
SA_PORT_FILE="$SA_STATE/port"
SA_SECRETS="$SA_STATE/secrets.env"                     # 本实例的密钥/环境变量（600），启动时注入
SA_TOOLS="$SA_STATE/bin"                                # agent CLI 都装这里，和 dsh 一样不碰全局
SA_CNB_CLI_DIR="$SA_TOOLCHAIN/cnb-cli"                  # 官方 @cnbcool/cnb-cli：与 dsh 平级、互不影响
SA_GH_CONFIG="$SA_STATE/gh"                             # gh-agent 的 GH_CONFIG_DIR
SA_CNB_TOKEN_FILE="$SA_STATE/cnb.token"                 # 本实例的 CNB PAT 文件（600）
SA_RELEASES="$SA_STATE/releases"                        # dsadev release 产出的 tgz
SA_VERSIONS="$SA_STATE/versions"                        # 版本化安装目录
SA_CURRENT="$SA_STATE/current"                          # -> versions/<ver>
SA_PREVIOUS="$SA_STATE/previous-version"                # 回滚目标

log()  { printf '\033[32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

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
  die "需要 Node.js 22.19+ 或 24+（当前：$(node -v 2>/dev/null || echo 未安装)）"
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
  # 本实例的密钥/环境变量（如 QODERCN_PAT）从这里注入，不进 shell 历史
  if [ -f "$SA_SECRETS" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$SA_SECRETS"
    set +a
  fi
  mkdir -p "$SA_ARTIFACTS"
  export DSH_HOME="$SA_HOME"
  export DSH_SUPERAGENT_ARTIFACTS="$SA_ARTIFACTS"
  export DSH_SUPERAGENT_PROFILE="$SA_PROFILE"
  export DSH_SUPERAGENT_URL="http://127.0.0.1:$SA_PORT_RESOLVED"
  export PATH="$SA_DSH_DIR/node_modules/.bin:$SA_STATE/bin:$PATH"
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
  real="$(find_real_tmux)" || die "缺 tmux：brew install tmux"
  mkdir -p "$SA_STATE/bin"
  cat > "$SA_STATE/bin/tmux" <<EOF
#!/bin/sh
# 由 dsadev 生成：把 tmux 调用绑到专用 socket（真实 tmux: ${real}）
if [ "\${DSH_SA_TMUX_SHIM:-}" = "1" ]; then
  echo "sa: tmux shim 递归调用被拦截（真实 tmux: ${real}）" >&2
  exit 1
fi
# 把本实例的密钥变量推进 tmux 全局环境，保证新 pane 一定继承到
if [ -f "$SA_SECRETS" ]; then
  set -a; . "$SA_SECRETS"; set +a
  for kv in QODERCN_PAT QODER_PAT QODER_OPENAPI_BASE_URL QODER_API_BASE_URL; do
    eval "val=\\\$\$kv"
    if [ -n "\${val:-}" ]; then
      "$real" -L "$SA_TMUX_SOCKET" set-environment -g "\$kv" "\$val" >/dev/null 2>&1 || true
    fi
  done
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
  printf 'registry=https://registry.npmjs.org/\n' > "$SA_DSH_DIR/.npmrc"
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

ensure_repo() {
  # 源码是根仓库的 submodule：不自动 fetch/merge，避免覆盖本地分支。
  if [ -e "$SA_SRC/.git" ]; then
    log "源码已就位：${SA_SRC}（submodule，同步用 git）"
    return 0
  fi
  if [ -e "$SA_ROOT/.git" ]; then
    log "初始化源码 submodule：.submodule/dsh-superagent-prototype"
    git -C "$SA_ROOT" submodule update --init --recursive .submodule/dsh-superagent-prototype >/dev/null
  else
    log "未找到 submodule，克隆 bundle：$SA_REPO_URL"
    mkdir -p "$(dirname "$SA_SRC")"
    git clone --depth 1 "$SA_REPO_URL" "$SA_SRC" >/dev/null
  fi
  [ -e "$SA_SRC/.git" ] || die "源码未就位：$SA_SRC"
}

ensure_build() {
  log "构建 bundle（pnpm install && pnpm build）"
  # 内网 registry 缺公开包、pnpm store 在 ~ 下可能不可写：两者都固定到本实例内。
  ( cd "$SA_SRC"     && printf 'registry=https://registry.npmjs.org/\n' > .npmrc     && pnpm install --store-dir "$SA_STATE/.pnpm-store" --loglevel=error >/dev/null     && pnpm build >/dev/null )
  [ -f "$SA_SRC/lib/index.js" ] || die "构建产物缺失：$SA_SRC/lib/index.js"
  # 构建用 bundle 自己那份 @deepseek-ai（alpha.2），但运行时必须只用一份：否则 dsh-tools 的
  # TOOL_RUNTIME_SCHEDULER 是两个不同 Symbol，agent 派发工具时报 reading 'prepare'。
  bundle_share_runtime_peers
}

# 让 bundle 的 @deepseek-ai 指向运行时那份（同版本、单实例）；原副本备份保留
bundle_share_runtime_peers() {
  local dir="$SA_SRC/node_modules/@deepseek-ai"
  local target="$SA_DSH_SCOPE"
  [ -d "$target" ] || return 0
  if [ -L "$dir" ]; then return 0; fi
  if [ -d "$dir" ]; then mv "$dir" "$dir.alpha.bak"; fi
  ln -sfn "$target" "$dir"
  log "bundle 的 @deepseek-ai 已指向运行时（单实例，避免 Symbol 分裂）"
}

ensure_profile() {
  local dir="$SA_HOME/profiles/$SA_PROFILE"
  if [ -d "$dir" ]; then
    log "profile 已存在：${dir}（跳过重建）"
  else
    log "从内置 web 模板创建 profile：$SA_PROFILE"
    mkdir -p "$SA_HOME"
    "$(dsh_bin)" --profile "$SA_PROFILE" --from-default-profile web --dump-config >/dev/null
    [ -d "$dir" ] || die "profile 创建失败：$dir"
  fi
  # profile 里装发布件时也要用公开源（公司默认 nexus 缺公开包）
  printf 'registry=https://registry.npmjs.org/\n' > "$dir/.npmrc"
}

write_patch() {
  local dir="$SA_HOME/profiles/$SA_PROFILE"
  local file="$dir/cordis.patch.yml"
  local state_dir="${SA_STATE_DIR:-$SA_HOME/state/$SA_PROFILE}"
  mkdir -p "$SA_STATE" "$state_dir" "$dir"

  local web_block sa_block changed=0
  web_block=$'- id: webserver\n  config:\n    host: 127.0.0.1\n    port: '"$SA_PORT_RESOLVED"
  sa_block=$'- id: dsh-superagent\n  config:\n    stateDir: '"$state_dir"

  if [ ! -f "$file" ] || [ "${SA_FORCE_PATCH:-0}" = "1" ]; then
    printf '# 由 dsadev 生成：面板端口 + stateDir。改端口后 dsadev restart；重建用 SA_FORCE_PATCH=1\n%s\n%s\n' \
      "$web_block" "$sa_block" > "$file"
    changed=1
  else
    # 空模板（只剩注释和 []）直接覆盖，否则只补缺失的条目，保留你手改的内容
    local meaningful
    meaningful="$(grep -vE '^[[:space:]]*(#.*)?$' "$file" | tr -d '[:space:]')"
    if [ -z "$meaningful" ] || [ "$meaningful" = "[]" ]; then
      printf '# 由 dsadev 生成：面板端口 + stateDir。改端口后 dsadev restart；重建用 SA_FORCE_PATCH=1\n%s\n%s\n' \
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

  local p; p="$(sed -n 's/^ *port: *\([0-9][0-9]*\)$/\1/p' "$file" | head -1)"
  [ -n "$p" ] && SA_PORT_RESOLVED="$p"
  echo "$SA_PORT_RESOLVED" > "$SA_PORT_FILE"
  if [ "$changed" = 1 ]; then
    log "机器配置已写入：${file}（端口 ${SA_PORT_RESOLVED}，stateDir ${state_dir}）"
  else
    log "机器配置已完整，保持不动：${file}（端口 ${SA_PORT_RESOLVED}）"
  fi
}

ensure_plugin() {
  local dep; dep="$(bundle_dep)"
  if [ "$dep" = "link:$SA_SRC" ]; then
    log "bundle 已挂到 profile（开发模式）"
    return
  fi
  log "挂载 bundle：link:$SA_SRC"
  "$(dsh_bin)" plugin --profile "$SA_PROFILE" add "link:$SA_SRC" >/dev/null
}

verify_bundle() {
  local ver="$1" dir="$SA_HOME/profiles/$SA_PROFILE/node_modules/dsh-superagent" actual
  [ -f "$dir/lib/index.js" ] || die "安装后找不到 $dir/lib/index.js"
  actual="$(sed -n 's/^ *"version": *"\([^"]*\)".*/\1/p' "$dir/package.json" 2>/dev/null | head -1)"
  [ "$actual" = "$ver" ] || warn "profile 里的 dsh-superagent 是 ${actual:-?}，期望 $ver"
}

# 安装一个发布件：解包到 .sa/versions/<ver>，再用 file: 装进 profile
install_release_ref() {
  local ref="$1" tgz ver staging prev canonical
  [ -n "$ref" ] || die "用法：--release <tgz|版本号>"
  if [ -f "$ref" ]; then
    tgz="$(cd "$(dirname "$ref")" && pwd)/$(basename "$ref")"
  elif [ -f "$SA_RELEASES/dsh-superagent-$ref.tgz" ]; then
    tgz="$SA_RELEASES/dsh-superagent-$ref.tgz"
  elif [ -f "$ref.tgz" ]; then
    tgz="$(cd "$(dirname "$ref.tgz")" && pwd)/$(basename "$ref.tgz")"
  else
    die "找不到发布包：${ref}（先 dsadev release，或传 tgz 绝对路径）"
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
    log "已解包：$SA_VERSIONS/$ver"
  else
    log "版本已存在，复用：$SA_VERSIONS/$ver"
  fi

  # 统一存成规范文件名，rollback 才能按版本找回发布件
  canonical="$SA_RELEASES/dsh-superagent-$ver.tgz"
  [ "$tgz" = "$canonical" ] || cp -f "$tgz" "$canonical"
  tgz="$canonical"

  ensure_profile
  printf 'registry=https://registry.npmjs.org/\n' > "$SA_HOME/profiles/$SA_PROFILE/.npmrc"
  log "安装到 profile：${ver}（file: 方式，peer 依赖由 profile 提供）"
  "$(dsh_bin)" plugin --profile "$SA_PROFILE" add "file:$tgz" >/dev/null
  verify_bundle "$ver"

  # 只有装进 profile 成功后才切 current / 记回滚点
  prev="$(current_version)"
  [ -n "$prev" ] && [ "$prev" != "$ver" ] && printf '%s\n' "$prev" > "$SA_PREVIOUS"
  if [ -e "$SA_CURRENT" ] && [ ! -L "$SA_CURRENT" ]; then die "$SA_CURRENT 不是软链，拒绝覆盖"; fi
  ln -sfn "versions/$ver" "$SA_CURRENT"
  log "当前版本：$ver"
}

cmd_release() {
  local out tgz
  load_env
  ensure_node
  have pnpm || die "缺 pnpm：corepack enable"
  have git  || die "缺 git"
  ensure_repo
  ensure_build
  if [ "$(printenv SA_RELEASE_TEST)" != "0" ]; then
    log "运行测试（SA_RELEASE_TEST=0 可跳过）"
    ( cd "$SA_SRC" && pnpm test >/dev/null ) || die "测试失败，未打包"
  fi
  mkdir -p "$SA_RELEASES"
  log "打包到 $SA_RELEASES"
  out="$( cd "$SA_SRC" && npm pack --pack-destination "$SA_RELEASES" --cache "$SA_STATE/.npm-cache" 2>&1 | tail -1 )"
  tgz="$SA_RELEASES/$out"
  [ -f "$tgz" ] || die "打包失败：$out"
  log "发布件：$tgz"
  echo "    dsadev install --release $tgz"
  echo "    dsadev upgrade --release $tgz"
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
      -*) die "用法：dsadev upgrade --release <tgz|版本号>" ;;
      *) ref="$1"; shift ;;
    esac
  done
  [ -n "$ref" ] || die "用法：dsadev upgrade --release <tgz|版本号>"
  load_env
  [ -d "$SA_HOME/profiles/$SA_PROFILE" ] || die "还没安装：dsadev install"
  install_release_ref "$ref"
  log "重启以加载新版本"
  cmd_restart || warn "重启失败；手动 dsadev restart"
}

cmd_rollback() {
  local prev tgz
  load_env
  prev="$(cat "$SA_PREVIOUS" 2>/dev/null || true)"
  [ -n "$prev" ] || die "没有回滚目标（先 dsadev upgrade）"
  tgz="$SA_RELEASES/dsh-superagent-$prev.tgz"
  [ -f "$tgz" ] || die "找不到旧版本发布包：$tgz"
  log "回滚到 $prev"
  install_release_ref "$tgz"
  log "重启以加载旧版本"
  cmd_restart || warn "重启失败；手动 dsadev restart"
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

cmd_link() {
  load_env
  ensure_repo
  ensure_build
  ensure_plugin
  log "已切换到开发模式（profile → link:${SA_SRC}）"
  cmd_restart || warn "重启失败；手动 dsadev restart"
}

# ---------- 命令 ----------
cmd_doctor() {
  local rc=0
  printf '%-24s %-14s %s\n' "检查项" "当前" "结论"
  printf '%-24s %-14s %s\n' "------------------------" "--------------" "------"
  row() { printf '%-24s %-14s %s\n' "$1" "$2" "$3"; }

  if node_ok; then row "Node.js 22.19+/24+" "$(node -v)" "OK"; else row "Node.js 22.19+/24+" "$(node -v 2>/dev/null || echo -)" "FAIL"; rc=1; fi
  if have pnpm; then row "pnpm" "$(pnpm -v)" "OK"; else row "pnpm" "-" "FAIL corepack enable"; rc=1; fi
  if have git; then row "git 2.32+" "$(git --version | awk '{print $3}')" "OK"; else row "git" "-" "FAIL"; rc=1; fi
  if have python3; then row "python3 3.8+" "$(python3 -V 2>&1 | awk '{print $2}')" "OK"; else row "python3" "-" "FAIL"; rc=1; fi
  if have tmux; then row "tmux" "$(tmux -V | awk '{print $2}')" "OK"; else row "tmux" "-" "FAIL brew install tmux"; rc=1; fi
  if have gh; then row "GitHub CLI 2.48+" "$(gh --version | head -1 | awk '{print $3}')" "OK"; else row "gh" "-" "WARN 未装（GitHub Source 不可用）"; fi
  if dsh_bin >/dev/null 2>&1; then row "dsh CLI" "$("$(dsh_bin)" --version 2>/dev/null | tail -1)" "OK"; else row "dsh CLI" "-" "未装（dsadev install 会装）"; fi

  local p; p="$(resolve_port 2>/dev/null || echo -)"
  if [ "$p" != "-" ]; then
    if port_free "$p"; then row "面板端口" "$p" "可用"; else row "面板端口" "$p" "占用"; rc=1; fi
  fi
  row "隔离 DSH_HOME" "$SA_HOME" "$([ -d "$SA_HOME" ] && echo 已初始化 || echo 未初始化)"
  echo
  [ -d "$SA_HOME/profiles/$SA_PROFILE" ] || warn "还没装：dsadev install"
  exit "$rc"
}

cmd_install() {
  local release=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --release)
        shift
        [ $# -gt 0 ] || die "--release 需要 tgz 或版本号"
        release="$1"; shift ;;
      --release=*)
        release="$1"; release="$(printf '%s' "$release" | cut -d= -f2-)"; shift ;;
      --dev) release=""; shift ;;
      *) die "用法：dsadev install [--release <tgz|版本号>]（默认开发模式 link 源码）" ;;
    esac
  done

  if [ -z "$release" ] && [ "${SA_ALLOW_DEV:-0}" != "1" ]; then
    die "运行时安装：dsactl install --release <tgz|版本号>；开发安装用 dsadev install"
  fi

  log "状态目录：$SA_STATE"
  ensure_node
  have pnpm    || die "缺 pnpm：nvm use 22.23.2 && corepack enable"
  have git     || warn "缺 git：开发构建/源码同步需要；运行时装可忽略"
  have python3 || die "缺 python3"
  have tmux    || die "缺 tmux：brew install tmux"
  have gh      || warn "没装 gh：GitHub Source 不可用（需要时 brew install gh）"

  load_env
  log "面板端口 ${SA_PORT_RESOLVED}（与 3080/3081 分离）"
  ensure_toolchain
  ensure_profile
  if [ -n "$release" ]; then
    install_release_ref "$release"
  else
    ensure_repo
    ensure_build
    ensure_plugin
  fi
  write_patch
  ensure_tmux_shim
  log "模型凭据：不复制任何外部文件；启动后在面板 Models 页填，或 export DEEPSEEK_API_KEY"

  echo
  log "安装完成"
  if [ -n "$release" ]; then
    echo "    模式：发布（版本见 $SA_CLI versions；升级用 $SA_CLI upgrade --release）"
  else
    echo "    模式：开发（profile → link .submodule/dsh-superagent-prototype）"
  fi
  echo "    $SA_CLI start      启动（专用 tmux socket: ${SA_TMUX_SOCKET}）"
  echo "    $SA_CLI status     健康状态（0 正常 / 1 没跑 / 2 部件报错 / 3 等配置）"
  echo "    $SA_CLI open       面板 http://127.0.0.1:$SA_PORT_RESOLVED"
  echo
  echo "  首次启动后，在面板里补两件事："
  echo "    1) Settings：确认模型 provider 可用"
  echo "    2) Sources：GitHub 仓库 owner/name + agent CLI；Policy：允许的 GitHub 登录名"
}

cmd_start() {
  load_env
  dsh_bin >/dev/null 2>&1 || die "dsh 未安装，先 $SA_CLI install"
  [ -f "$SA_BUNDLE/scripts/dsh-superagent" ] || die "bundle 未安装，先 $SA_CLI install"
  ensure_tmux_shim
  log "启动中…（端口 ${SA_PORT_RESOLVED}，tmux socket ${SA_TMUX_SOCKET}）"
  local rc=0 out
  out="$(python3 "$SA_BUNDLE/scripts/dsh-superagent" start --profile "$SA_PROFILE" --url "$DSH_SUPERAGENT_URL" 2>&1)" || rc=$?
  if [ -n "$out" ]; then printf '%s\n' "$out"; fi

  case "$rc" in
    0|2|3)
      local tok url
      tok="$(extract_token)"
      if [ -n "$tok" ]; then url="$DSH_SUPERAGENT_URL/?token=$tok"; else url="$DSH_SUPERAGENT_URL"; fi
      log "服务在后台运行（tmux socket ${SA_TMUX_SOCKET}），刚才那条命令不是前台进程"
      log "面板地址：$url"
      echo "   $SA_CLI open 用浏览器打开   $SA_CLI status 看健康   $SA_CLI logs -f 跟日志"
      if [ "$rc" -eq 3 ]; then
        warn "它还在等配置（上面 setup 那条）——去面板补完会自动转 ready"
      fi
      ;;
    *)
      warn "启动失败（退出码 ${rc}），下面是最新日志尾部："
      show_last_log 20
      echo
      echo "   排查：$SA_CLI doctor | $SA_CLI tmux ls | lsof -nP -iTCP:$SA_PORT_RESOLVED -sTCP:LISTEN"
      ;;
  esac
  return "$rc"
}

cmd_stop()    { load_env; python3 "$SA_BUNDLE/scripts/dsh-superagent" stop    --profile "$SA_PROFILE" --url "$DSH_SUPERAGENT_URL"; }
cmd_restart() { load_env; python3 "$SA_BUNDLE/scripts/dsh-superagent" restart --profile "$SA_PROFILE" --url "$DSH_SUPERAGENT_URL"; }

cmd_status() {
  load_env
  local rc=0
  python3 "$SA_BUNDLE/scripts/dsh-superagent" status --profile "$SA_PROFILE" --url "$DSH_SUPERAGENT_URL" || rc=$?
  case "$rc" in
    0) ;;
    1) echo "   → 没在跑 / 重复 / 无响应：$SA_CLI start" ;;
    2) echo "   → 部件报错（见上面 errors），重启修不了" ;;
    3) echo "   → 等配置（见上面 setup）" ;;
  esac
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
  open "$url"
  log "打开 $url"
}

cmd_env() {
  load_env
  cat <<EOF
# source 这段进入隔离环境：dsadev env > /tmp/sa.env && . /tmp/sa.env
export DSH_HOME="$SA_HOME"
export PATH="$SA_DSH_DIR/node_modules/.bin:$SA_STATE/bin:\$PATH"
export DSH_SUPERAGENT_PROFILE="$SA_PROFILE"
export DSH_SUPERAGENT_URL="$DSH_SUPERAGENT_URL"
export SA_SRC="$SA_SRC"
export DSH_SUPERAGENT_BUNDLE="$SA_BUNDLE"
export DSH_SUPERAGENT_ARTIFACTS="$SA_ARTIFACTS"
EOF
  if [ -f "$SA_SECRETS" ]; then
    local pat; pat="$(sed -n "s/^export QODERCN_PAT='\(.*\)'$/\1/p" "$SA_SECRETS" 2>/dev/null | head -1)"
    if [ -n "$pat" ]; then
      local mask; mask="$(printf '%s' "$pat" | cut -c1-6)"
      echo "# 已注入 ${SA_SECRETS}（QODERCN_PAT = ${mask}…；需要手动跑 dsh 时：set -a; . \"$SA_SECRETS\"; set +a）"
    fi
  fi
}

cmd_creds() {
  load_env
  local dst="$SA_HOME/.credentials.yaml"
  echo "凭据文件：$dst"
  if [ -f "$dst" ]; then
    echo "  状态：已存在  $(stat -f '%Sp %z bytes' "$dst" 2>/dev/null || true)"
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
  echo "想让环境变量生效：rm -f \"$dst\" 后再 export 并 dsadev restart"
}

# ---------- Qoder CN（社区插件 @yeeeck/dsh-connect-qoder） ----------
qoder_install() {
  local prof="$SA_HOME/profiles/$SA_PROFILE"
  [ -d "$prof" ] || die "profile 不存在，先 dsadev install"
  local dsh; dsh="$(dsh_bin)" || die "dsh 未安装，先 dsadev install"
  if grep -q 'dsh-connect-qoder' "$prof/package.json" 2>/dev/null; then
    log "插件已安装：@yeeeck/dsh-connect-qoder"
  else
    log "安装 @yeeeck/dsh-connect-qoder → profile $SA_PROFILE"
    printf 'registry=https://registry.npmjs.org/\n' > "$prof/.npmrc"
    ( cd "$prof" && "$dsh" plugin --profile "$SA_PROFILE" add @yeeeck/dsh-connect-qoder >/dev/null ) \
      || die "安装失败；看 $prof/.plugin-manager/logs/ 下的 pnpm.log（多半是 npm 源或代理）"
  fi
  # 它声明的 peer 依赖不会被 pnpm 装上；必须指向宿主同一份物理文件，
  # 否则 import 报 ERR_MODULE_NOT_FOUND，而且运行日志里一个字都不报。
  local tc="$SA_DSH_DIR/node_modules" scope
  mkdir -p "$prof/node_modules"
  for scope in @deepseek-ai @earendil-works; do
    [ -d "$tc/$scope" ] || continue
    ln -sfn "$tc/$scope" "$prof/node_modules/$scope"
  done
  log "宿主包已链接：@deepseek-ai @earendil-works（保证单例）"
  if [ -f "$SA_SECRETS" ]; then
    log "PAT 已配置；生效要 dsadev restart"
  else
    warn "还没有 Qoder PAT：跑 dsadev qoder pat 写入，再 dsadev restart"
  fi
}

qoder_pat() {
  local pat="${SA_QODER_PAT:-}"
  if [ -z "$pat" ]; then
    printf 'Qoder CN PAT（pt- 开头，输入不回显）: ' >&2
    read -rs pat
    printf '\n' >&2
  fi
  [ -n "$pat" ] || die "PAT 为空，已取消"
  case "$pat" in
    pt-*) : ;;
    *) warn "这个值不以 pt- 开头；Qoder CN 的个人访问令牌通常是 pt-…，请确认" ;;
  esac
  case "$pat" in
    *"'"*) die "PAT 含单引号，无法安全写入；请在 Qoder 控制台重新生成" ;;
  esac
  umask 077
  cat > "$SA_SECRETS" <<EOF
# 由 dsadev qoder pat 写入；只给本实例用。600 权限，不要提交到任何仓库。
# 插件只读这几个变量名（源码 patEnvNames）：QODERCN_API_KEY / QODERCN_PERSONAL_ACCESS_TOKEN / QODERCN_PAT
export QODERCN_PAT='$pat'
export QODER_PAT='\$QODERCN_PAT'
EOF
  chmod 600 "$SA_SECRETS"
  log "已写入 ${SA_SECRETS}（权限 600）"
  log "让它生效：dsadev restart（tmux 里那个 dsh 进程要重新继承环境）"
}

qoder_status() {
  local prof="$SA_HOME/profiles/$SA_PROFILE"
  local dsh; dsh="$(dsh_bin 2>/dev/null || true)"
  echo "插件："
  if grep -q 'dsh-connect-qoder' "$prof/package.json" 2>/dev/null; then
    local ver
    ver="$(sed -n 's/^ *"version": *"\(.*\)".*/\1/p' "$prof/node_modules/@yeeeck/dsh-connect-qoder/package.json" 2>/dev/null | head -1)"
    echo "  已安装 @yeeeck/dsh-connect-qoder ${ver:-?}"
  else
    echo "  未安装（dsadev qoder install）"
  fi
  echo "宿主包链接："
  local scope
  for scope in @deepseek-ai @earendil-works; do
    if [ -L "$prof/node_modules/$scope" ]; then
      echo "  $scope -> ok"
    else
      echo "  $scope -> 缺失（dsadev qoder install 会补）"
    fi
  done
  echo "PAT："
  if [ -f "$SA_SECRETS" ]; then
    local pat
    pat="$(sed -n "s/^export QODERCN_PAT='\(.*\)'$/\1/p" "$SA_SECRETS" 2>/dev/null | head -1)"
    if [ -n "$pat" ]; then
      local mask; mask="$(printf '%s' "$pat" | cut -c1-6)"
      echo "  已配置 ${mask}…（长度 ${#pat}，文件 $(stat -f '%Sp' "$SA_SECRETS")）"
    else
      echo "  文件存在，但没有 QODERCN_PAT"
    fi
  else
    echo "  未配置（dsadev qoder pat）"
  fi
  echo "配置树："
  if [ -n "$dsh" ] && "$dsh" --profile "$SA_PROFILE" --dump-config 2>/dev/null | grep -q 'dsh-connect-qoder'; then
    echo "  已挂载（llm-qoder）"
  else
    echo "  未出现在配置树"
  fi
  echo "  （运行中的进程要 dsadev restart 才会重新加载）"
}

cmd_qoder() {
  load_env
  case "${1:-status}" in
    install) qoder_install ;;
    pat)     qoder_pat ;;
    status)  qoder_status ;;
    *)       die "用法：dsadev qoder [install|pat|status]" ;;
  esac
}

cmd_lint() {
  local file bad rc=0
  for file in "$SA_ROOT/lib/superagent.sh" "$SA_ROOT/bin/dsactl" "$SA_ROOT/bin/dsadev"; do
    [ -f "$file" ] || continue
    bad="$(perl -ne 'print "  $ARGV line $.: $_" if /\$[A-Za-z_][A-Za-z0-9_]*(?=[\x80-\xff])/' "$file" 2>/dev/null || true)"
    if [ -n "$bad" ]; then
      warn "下面这些变量紧跟中文，必须用花括号包起来："
      printf '%s\n' "$bad"
      rc=1
    fi
    if ! bash -n "$file" 2>/dev/null; then
      warn "语法错误：bash -n $file"
      rc=1
    fi
  done
  [ "$rc" = 0 ] && log "脚本检查通过：语法 OK，无 locale 隐患"
  return "$rc"
}

cmd_tmux() { load_env; ensure_tmux_shim; exec tmux "$@"; }

cmd_uninstall() {
  cat <<EOF
彻底卸载（不可恢复）：
  dsadev stop
  rm -rf "$SA_STATE"
不会动 ~/.dsh（oh-my-dsh 应用）或 3080/3081。
EOF
}


# ---------- agent CLI（cnb-api / gh-agent），与 dsh 一样只装在本实例内 ----------

# bundle 自带的 @deepseek-ai 副本必须与运行时同版本，否则同一个 Symbol 服务在两边不是同一份
tools_fix_bundle() {
  local dir="$SA_SRC/node_modules/@deepseek-ai"
  if [ -L "$dir" ]; then
    log "已经指向运行时：$dir"
    return 0
  fi
  if [ -d "$dir" ]; then
    mv "$dir" "$dir.alpha.bak"
    log "旧副本已备份：${dir}.alpha.bak"
  fi
  ln -sfn "$SA_DSH_SCOPE" "$dir"
  log "已把 bundle 的 @deepseek-ai 指向运行时（单实例，版本一致）"
  warn "需要重启才生效：dsadev restart"
}

cmd_tools() {
  case "${1:-check}" in
    install) tools_install ;;
    check)   tools_check ;;
    fix-bundle|fixbundle) tools_fix_bundle ;;
    *) die "用法：dsadev tools [install|check|fix-bundle]" ;;
  esac
}

tools_install() {
  log "安装 agent CLI 到 ${SA_TOOLS}"
  mkdir -p "$SA_TOOLS" "$SA_CNB_CLI_DIR" "$SA_GH_CONFIG"
  chmod 700 "$SA_STATE" "$SA_TOOLS" 2>/dev/null || true

  # ① 官方 CNB CLI：与 dsh 平级的独立目录（同一个 node_modules 会被 pnpm 连带升级 dsh）
  local cnb="$SA_CNB_CLI_DIR/node_modules/.bin/cnb"
  if [ -x "$cnb" ]; then
    log "CNB CLI 已存在：$("$cnb" --version 2>/dev/null | head -1)"
  else
    printf '{"private":true}\n' > "$SA_CNB_CLI_DIR/package.json"
    printf 'registry=https://registry.npmjs.org/\n' > "$SA_CNB_CLI_DIR/.npmrc"
    ( cd "$SA_CNB_CLI_DIR" && pnpm add @cnbcool/cnb-cli >/dev/null 2>&1 ) || die "安装 @cnbcool/cnb-cli 失败（检查网络或代理）"
    [ -x "$cnb" ] || die "安装后仍找不到 $cnb"
    log "CNB CLI 已安装：$("$cnb" --version 2>/dev/null | head -1)"
  fi

  # ② 适配脚本：把来源用的端点映射到官方 CLI 的工具
  install -m 755 "$SA_ROOT/tools/cnb-api" "$SA_TOOLS/cnb-api"
  log "cnb-api 就位：${SA_TOOLS}/cnb-api"

  # ④ PAT：从旧的全局位置搬进实例内（600），搬过一次就不再动
  if [ ! -s "$SA_CNB_TOKEN_FILE" ] && [ -s "$HOME/.config/cnb-agent/token" ]; then
    install -m 600 "$HOME/.config/cnb-agent/token" "$SA_CNB_TOKEN_FILE"
    log "已把 CNB PAT 迁到 ${SA_CNB_TOKEN_FILE}（原 ~/.config/cnb-agent/token 保留）"
  fi

  # ③ gh-agent：GH_CONFIG_DIR 指向实例内，不碰 ~/.config/gh 的登录态
  local real
  real="$(command -v gh || true)"
  if [ -z "$real" ]; then
    warn "没找到 gh，跳过 gh-agent（需要时 brew install gh）"
  else
    if [ ! -f "$SA_GH_CONFIG/hosts.yml" ] && [ -f "$HOME/.config/gh-agent/hosts.yml" ]; then
      cp -R "$HOME/.config/gh-agent/." "$SA_GH_CONFIG/" 2>/dev/null || true
      chmod -R go-rwx "$SA_GH_CONFIG" 2>/dev/null || true
      log "已从 ~/.config/gh-agent 复制 gh 登录态"
    fi
    printf '#!/bin/sh\nGH_CONFIG_DIR=%s exec %s "$@"\n' "$SA_GH_CONFIG" "$real" > "$SA_TOOLS/gh-agent"
    chmod 755 "$SA_TOOLS/gh-agent"
    log "gh-agent 就位：${SA_TOOLS}/gh-agent（GH_CONFIG_DIR=${SA_GH_CONFIG}）"
  fi
}

tools_check() {
  local rc=0 cnb="$SA_CNB_CLI_DIR/node_modules/.bin/cnb" value
  printf '%-22s' '官方 CNB CLI'
  if [ -x "$cnb" ]; then
    value="$("$cnb" --version 2>/dev/null | head -1)"; printf 'OK   %s\n' "$value"
  else
    printf 'FAIL 未安装（dsadev tools install）\n'; rc=1
  fi

  printf '%-22s' 'cnb-api'
  # pipefail 下不能用 cmd | grep：脚本无参数时按约定退出 2，先取输出再判断。
  value=""
  if [ -x "$SA_TOOLS/cnb-api" ]; then value="$("$SA_TOOLS/cnb-api" 2>&1 || true)"; fi
  case "$value" in
    usage:*) printf 'OK   可执行\n' ;;
    *)       printf 'FAIL 缺失或不可执行（dsadev tools install）\n'; rc=1 ;;
  esac

  printf '%-22s' 'gh-agent'
  if [ -x "$SA_TOOLS/gh-agent" ]; then
    if "$SA_TOOLS/gh-agent" auth status >/dev/null 2>&1; then
      value="$("$SA_TOOLS/gh-agent" api user --jq .login 2>/dev/null)"; printf 'OK   已登录（%s）\n' "$value"
    else
      printf 'WARN 可执行但未登录（%s auth login）\n' "$SA_TOOLS/gh-agent"
    fi
  else
    printf 'FAIL 未安装（dsadev tools install）\n'; rc=1
  fi

  printf '%-22s' 'CNB PAT 文件'
  if [ -s "$SA_CNB_TOKEN_FILE" ]; then
    value="$(wc -c < "$SA_CNB_TOKEN_FILE" | tr -d ' ')"; printf 'OK   %s（%s 字节）\n' "$SA_CNB_TOKEN_FILE" "$value"
  else
    printf 'FAIL 缺失（把 PAT 写进 %s，权限 600）\n' "$SA_CNB_TOKEN_FILE"; rc=1
  fi
  printf '%-22s' 'bundle 依赖副本'
  local bundle="$SA_SRC/node_modules/@deepseek-ai"
  if [ -L "$bundle" ]; then
    printf 'OK   指向运行时的同版本包\n'
  elif [ -d "$bundle" ]; then
    printf 'WARN 是独立副本（版本可能与运行时不一致）：dsadev tools fix-bundle\n'
  else
    printf 'OK   无独立副本（按运行时解析）\n'
  fi
  return "$rc"
}

# 把面板里的 CNB 来源指向实例内的 cnb-api 与 PAT 文件
cmd_cnb_config() {
  load_env
  local api="$DSH_SUPERAGENT_URL/orchestrator/api"
  [ -x "$SA_TOOLS/cnb-api" ] || die "先 dsadev tools install（没有 ${SA_TOOLS}/cnb-api）"
  python3 - "$api" "$SA_TOOLS/cnb-api" "$SA_CNB_TOKEN_FILE" <<'PY'
import json, sys, urllib.request
api, cli, token_file = sys.argv[1], sys.argv[2], sys.argv[3]

def call(method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(api + path, data=data, method=method,
        headers={'x-orchestrator-request': '1', 'content-type': 'application/json'})
    with urllib.request.urlopen(request, timeout=20) as answer:
        return json.loads(answer.read())

settings = call('GET', '/settings')
source = next((item for item in settings['sources'] if item['id'] == 'cnb'), None)
if source is None:
    raise SystemExit('面板里没有 cnb 来源：先 dsadev start 让插件注册')
value = dict(source['value'])
config = dict(value['config'])
config['cli'] = cli
config['tokenFile'] = token_file
value['config'] = config
result = call('PUT', '/settings/source:cnb', {'value': value, 'revision': source['revision']})
print('   cli       = ' + cli)
print('   tokenFile = ' + token_file)
print('   保存结果  = ' + json.dumps(result, ensure_ascii=False))
PY
}

# 一条命令：体检 → 安装 → 工具 → 启动 → 指向 → 状态
cmd_setup() {
  log "① 体检"
  cmd_doctor || die "doctor 未通过，先解决上面的 FAIL"

  if [ ! -d "$SA_HOME/profiles/$SA_PROFILE" ]; then
    log "② 首次安装 dsh-superagent"
    cmd_install
  else
    log "② 已安装，跳过 install"
  fi

  log "③ agent CLI"
  tools_install

  log "④ 启动"
  if cmd_status >/dev/null 2>&1; then
    cmd_restart
  else
    cmd_start
  fi

  log "⑤ 把 CNB 来源指向实例内的 cnb-api"
  if [ -f "$SA_CNB_TOKEN_FILE" ]; then
    cmd_cnb_config || warn "配置 CNB 来源失败（服务刚起来？稍后重跑 dsadev cnb-config）"
  else
    warn "还没有 ${SA_CNB_TOKEN_FILE}；把 PAT 写进去后跑 dsadev cnb-config"
  fi

  log "⑥ 状态"
  cmd_status || true
  cat <<EOF

下一步：
  1. 面板 → 设置 → 来源 → CNB：确认 cli 与 PAT 文件两栏
  2. 在 CNB issue 里 @ 智能体发一条需求
  3. 看状态 dsadev status；看日志 dsadev logs -f
EOF
}

usage() {
  cat <<EOF
dsh-superagent 开发命令（dsadev）—— 运行时命令也可以直接透传

  dsadev doctor      环境体检（只读，全绿再 install）
  dsadev install     安装（默认开发模式 link 源码；--release <tgz> 装发布件）
  dsadev release     测试 + 构建 + 打包到 .sa/releases/
  dsadev upgrade     升级到发布件（保留旧版，可回滚）
  dsadev rollback    回到上一个版本
  dsadev versions    列出已安装版本与当前模式
  dsadev link        切回开发模式（link 源码）
  dsadev start       后台启动
  dsadev stop        优雅停止
  dsadev restart     重启
  dsadev status      健康状态（退出码 0/1/2/3）
  dsadev logs [-f]   最新启动日志
  dsadev open        打开面板（自动带上 token）
  dsadev env         打印隔离环境变量，可 source
  dsadev creds       看模型凭据文件状态 / 怎么配
  dsadev qoder       Qoder CN 插件：install（装）| pat（写 PAT）| status（查）
  dsadev setup       一条命令：体检 + 安装 + agent CLI + 启动 + 指向 CNB 来源
  dsadev tools       agent CLI：install（装 cnb-api/gh-agent）| check（自检）
  dsadev cnb-config  把面板里的 CNB 来源指向本实例的 cnb-api 与 PAT 文件
  dsadev lint        自检脚本（语法 + 中文 locale 隐患）
  dsadev tmux [..]   连到专用 tmux server（socket: ${SA_TMUX_SOCKET}）
  dsadev uninstall   卸载说明
  dsadev help [命令] 看某个命令的细节（例：dsadev help status）

可覆盖的环境变量：
  SA_DSH_HOME SA_PORT SA_PROFILE SA_SRC SA_STATE SA_DSH_VERSION SA_FORCE_PATCH
  SA_ARTIFACTS SA_RELEASES SA_VERSIONS SA_RELEASE_TEST

当前状态：
  隔离 DSH_HOME   $SA_HOME
  面板端口        $(cat "$SA_PORT_FILE" 2>/dev/null || echo '未分配（install 时自动挑 3082+）')
  已安装          $([ -d "$SA_HOME/profiles/$SA_PROFILE" ] && echo 是 || echo '否（先 dsadev install）')
EOF
}

usage_cmd() {
  case "$1" in
    doctor) cat <<'EOF'
dsadev doctor
  只读体检，不安装、不改配置。检查 node / pnpm / git / python3 / tmux / gh / dsh、
  面板端口是否空闲、隔离 DSH_HOME 是否已初始化。
  全部 OK 时退出码 0；有 FAIL 时退出码 1。
EOF
    ;;
    install) cat <<'EOF'
install [--release <tgz|版本号>]
  幂等安装，可反复跑。

  运行时安装（dsactl）：
    install --release <tgz>   把 tgz 解包到 <运行时根>/versions/<ver>，
                              再以 file: 装进 profile；不需要源码或构建

  开发安装（dsadev）：
    install                   检查 submodule → pnpm install && build →
                              建 profile → 以 link: 挂载源码

  共同步骤：检查依赖、选端口（SA_PORT 优先）、装 dsh CLI 到
  <运行时根>/toolchain、写 cordis.patch.yml。
  凭据：一个字节都不复制，启动后在面板填或 export DEEPSEEK_API_KEY。
  重建配置：SA_FORCE_PATCH=1 install
EOF
    ;;
    release) cat <<'EOF'
dsadev release
  pnpm install && pnpm build → pnpm test → npm pack。
  产物在 .sa/releases/dsh-superagent-<version>.tgz，包含 lib、prompts、
  skills、locale 和 scripts/dsh-superagent。
  SA_RELEASE_TEST=0 跳过测试；版本号来自 .submodule/dsh-superagent-prototype/package.json。
EOF
    ;;
    upgrade) cat <<'EOF'
dsadev upgrade --release <tgz|版本号>
  装新版本到 .sa/versions/<ver>，切换 .sa/current，再把 profile 指过去，
  最后重启。旧版本保留在 .sa/versions 与 .sa/releases，可用 dsadev rollback 回退。
  数据库迁移不可逆，升级前备份 .sa/dsh-home/state/<profile>。
EOF
    ;;
    rollback) cat <<'EOF'
dsadev rollback
  回到 .sa/previous-version 记录的版本（dsadev upgrade 会写这个文件）。
  只换 bundle 与 .sa/current，.sa/dsh-home 的状态不动。
EOF
    ;;
    versions) cat <<'EOF'
dsadev versions
  打印当前模式（开发 link / 发布 file）与 .sa/versions 下的版本，
  标出 current 和 rollback 目标。
EOF
    ;;
    link) cat <<'EOF'
dsadev link
  从发布模式切回开发模式：构建源码，把 profile 依赖改成 link:.submodule/dsh-superagent-prototype，
  然后重启。.sa/versions 里的版本保留，随时可再 install --release。
EOF
    ;;
    start) cat <<'EOF'
dsadev start [--timeout 60]
  在专用 tmux server（socket dsh-superagent）里后台启动 dsh --profile superagent。
  会把 DSH_HOME、PATH、端口一并注入，所以不受你当前 nvm 版本切换影响。
  已运行则不会起第二份；等待运行时就绪，最多 60 秒（--timeout 可调）。
  退出码同 status。
EOF
    ;;
    stop) cat <<'EOF'
dsadev stop [--stop-timeout 300]
  优雅停止：先让正在跑的 Executor 收尾，最多等 5 分钟，不强杀。
  停止后写 manually-stopped 标记，自动恢复不再拉起，直到 dsadev start。
EOF
    ;;
    restart) cat <<'EOF'
dsadev restart
  先 stop 再 start。用于改完端口/配置后让服务重新加载。
EOF
    ;;
    status) cat <<'EOF'
dsadev status
  从编排器的 /orchestrator/api/state 读健康状态。退出码：
    0  正常运行
    1  没在跑 / 重复实例 / 无响应      → dsadev start
    2  有部件报错（errors 里有 detail） → 重启修不了，要人工处理
    3  在等配置（setup 里有 detail）    → 去面板补必填项
  首次启动返回 3 且报 repositoryUnset 属正常：它在等你填 GitHub 仓库。
EOF
    ;;
    logs) cat <<'EOF'
dsadev logs [-f]
  打开 .sa/artifacts/ 下最新的启动日志。
  -f 跟随。面板的登录 token 也在这里：dsadev logs | grep token=
EOF
    ;;
    open) cat <<'EOF'
dsadev open
  从最新日志里抓 ?token= 拼出完整 URL 再用浏览器打开。
  直接敲 http://127.0.0.1:3082 会 401，因为面板要带 token。
EOF
    ;;
    env) cat <<'EOF'
dsadev env
  打印隔离环境的 export 语句，便于手动操作：
    dsadev env > /tmp/sa.env && . /tmp/sa.env
    dsh --profile superagent --dump-config | less
EOF
    ;;
    creds) cat <<'EOF'
dsadev creds
  显示隔离环境的凭据文件 .sa/dsh-home/.credentials.yaml 是否存在、是否已有
  DEEPSEEK_API_KEY（会盖住同名环境变量），以及三种配置方式的优先级。
  本脚本从不复制任何外部凭据。
EOF
    ;;
    setup) cat <<'EOF'
dsadev setup
  一条命令走完：doctor → install（未装时）→ tools install → start/restart →
  cnb-config → status。适合新机器一次到位；已装好的实例可以只跑其中一段。
EOF
    ;;
    tools) cat <<'EOF'
dsadev tools [install|check]
  agent CLI 全部装在 .sa 下，和 dsh 一样不碰全局 npm：
    .sa/cnb-cli   @cnbcool/cnb-cli（官方 CLI，独立目录，绝不并进 toolchain）
    .sa/bin       cnb-api（适配脚本）、gh-agent（GH_CONFIG_DIR=.sa/gh）
    .sa/cnb.token 本实例的 CNB PAT（600）
  check 会顺带报告 gh 登录态与 PAT 是否存在。
EOF
    ;;
    cnb-config) cat <<'EOF'
dsadev cnb-config
  读面板设置，把来源 cnb 的 cli 指向 .sa/bin/cnb-api、tokenFile 指向 .sa/cnb.token，
  然后保存（立即生效，不需要重启）。服务没跑时先 dsadev start。
EOF
    ;;
    qoder) cat <<'EOF'
dsadev qoder [install|pat|status]
  把 Qoder CN 的模型接进本实例（社区插件 @yeeeck/dsh-connect-qoder）。

  install  装插件到本 profile，并把宿主包 @deepseek-ai / @earendil-works
           链接进 profile —— 这一步不做，插件会静默 import 失败，日志没有任何报错。
  pat      交互式写入 Qoder CN PAT（pt- 开头，不回显），存到 .sa/secrets.env（600）。
  status   看：插件装没装、宿主链接在不在、PAT 配没配、配置树里有没有挂上。

  环境变量会在 dsadev start/restart 时注入，并由 tmux shim 推进 pane 环境，
  所以你不需要改 ~/.zshrc。改完 PAT 必须 dsadev restart 才生效。
  PAT 获取：https://qoder.cn → 设置 → 个人访问令牌 → 创建（pt- 前缀）。
EOF
    ;;
    tmux) cat <<'EOF'
dsadev tmux [tmux 参数...]
  连到专用 tmux server。例：
    dsadev tmux ls
    dsadev tmux attach -t dsh-superagent
    dsadev tmux kill-session -t dsh-superagent
  它等价于 tmux -L dsh-superagent ...，不会列出或影响你自己的 tmux 会话。
EOF
    ;;
    uninstall) cat <<'EOF'
dsadev uninstall
  打印彻底卸载步骤：dsadev stop 然后 rm -rf .sa。
  .sa 里只有运行时、已安装版本和密钥；源码在 .submodule/dsh-superagent-prototype（submodule），
  删除 .sa 不会丢代码。不会动 ~/.dsh（oh-my-dsh 应用）或 3080/3081。
EOF
    ;;
    help|"") usage ;;
    *) usage; echo; echo "没有 \"$1\" 的详细帮助；上面是全部命令。" ;;
  esac
}


# ---------- 入口：运行时 / 开发 ----------
usage_runtime() {
  cat <<EOF
dsh-superagent 运行时 —— 隔离 DSH_HOME + 独立端口

  dsactl doctor                    环境体检
  dsactl install --release <tgz>   安装发布件（解包到 versions/<ver>，file: 装进 profile）
  dsactl start|stop|restart        启停（专用 tmux socket: ${SA_TMUX_SOCKET}）
  dsactl status                    健康状态（退出码 0/1/2/3）
  dsactl logs [-f]                 最新启动日志
  dsactl open                      打开面板（自动带 token）
  dsactl env                       打印隔离环境变量
  dsactl creds                     模型凭据文件说明
  dsactl versions                  已安装版本与当前模式
  dsactl upgrade --release <tgz>   升级并保留旧版本
  dsactl rollback                  回到上一个版本
  dsactl qoder [install|pat|status]  Qoder CN 模型接入
  dsactl tmux [..]                 连到专用 tmux server
  dsactl uninstall                 卸载说明
  dsactl help [命令]               单个命令的细节

运行时根：${SA_STATE}（DSH_SUPERAGENT_HOME 可覆盖）
开发命令请用 dsadev --help。
EOF
}

cmd_build() {
  load_env
  ensure_repo
  ensure_build
}

cmd_test() {
  load_env
  ensure_repo
  ( cd "$SA_SRC" && pnpm test )
}

cmd_sync() {
  local branch
  load_env
  ensure_repo
  branch="$(git -C "$SA_SRC" rev-parse --abbrev-ref HEAD)"
  log "同步上游：upstream/main → $branch"
  git -C "$SA_SRC" fetch upstream
  git -C "$SA_SRC" rebase upstream/main
}

run_runtime() {
  local action="${1:-}"
  [ "$#" -gt 0 ] && shift
  case "$action" in
    doctor)    cmd_doctor ;;
    install)
      case "${1:-}" in
        --release|--release=*) cmd_install "$@" ;;
        *) die "运行时安装：dsactl install --release <tgz|版本号>；开发安装用 dsadev install" ;;
      esac ;;
    start)     cmd_start ;;
    stop)      cmd_stop ;;
    restart)   cmd_restart ;;
    status)    cmd_status ;;
    logs)      cmd_logs "${1:-}" ;;
    open)      cmd_open ;;
    env)       cmd_env ;;
    creds)     cmd_creds ;;
    versions)  cmd_versions ;;
    upgrade)   cmd_upgrade "$@" ;;
    rollback)  cmd_rollback ;;
    qoder)     cmd_qoder "$@" ;;
    tmux)      cmd_tmux "$@" ;;
    uninstall) cmd_uninstall ;;
    help)      usage_cmd "${1:-}" ;;
    ""|-h|--help) usage_runtime ;;
    release|link|build|test|lint|sync|setup|tools|cnb-config)
      die "这是开发命令：dsadev $action" ;;
    *) usage_runtime; die "未知命令：$action" ;;
  esac
}

run_dev() {
  local action="${1:-}"
  [ "$#" -gt 0 ] && shift
  case "$action" in
    release)   cmd_release ;;
    link)      cmd_link ;;
    build)     cmd_build ;;
    test)      cmd_test ;;
    lint)      cmd_lint ;;
    sync)      cmd_sync ;;
    setup)     cmd_setup ;;
    tools)     cmd_tools "${1:-check}" ;;
    cnb-config) cmd_cnb_config ;;
    qoder)     cmd_qoder "$@" ;;
    install)   cmd_install "$@" ;;
    help)      usage_cmd "${1:-}" ;;
    ""|-h|--help) usage ;;
    *) run_runtime "$action" "$@" ;;
  esac
}

