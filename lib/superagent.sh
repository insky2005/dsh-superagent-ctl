#!/usr/bin/env bash
# dsh-superagent 公共库：被 bin/dshsactl（运行时）和 Makefile（开发）引用。
#   隔离 DSH_HOME + 独立端口，不碰 ~/.dsh（oh-my-dsh 应用）与 3080/3081。
#   运行时根默认 ~/.local/share/dsh-superagent；开发时 Makefile 指到 <repo>/.sa。
# 注意：变量后面紧跟中文时必须写 ${VAR}，不能写 $VAR —— macOS 自带的 bash 3.2
# 在 UTF-8 locale 下会把中文首字节吞进变量名，报 "unbound variable"。
set -euo pipefail

SA_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")/.." && pwd)"
SA_CLI="${SA_CLI:-dshsactl}"
SA_STATE="${SA_STATE:-${DSH_SUPERAGENT_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/dsh-superagent}}"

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
SA_RELEASES="$SA_STATE/releases"                        # make release 产出的 tgz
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
# 由 dshsactl 生成：把 tmux 调用绑到专用 socket（真实 tmux: ${real}）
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

  local p; p="$(sed -n 's/^ *port: *\([0-9][0-9]*\)$/\1/p' "$file" | head -1)"
  [ -n "$p" ] && SA_PORT_RESOLVED="$p"
  echo "$SA_PORT_RESOLVED" > "$SA_PORT_FILE"
  if [ "$changed" = 1 ]; then
    log "机器配置已写入：${file}（端口 ${SA_PORT_RESOLVED}，stateDir ${state_dir}）"
  else
    log "机器配置已完整，保持不动：${file}（端口 ${SA_PORT_RESOLVED}）"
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
  local ref="$1" tgz ver staging prev canonical
  [ -n "$ref" ] || die "用法：--release <tgz|版本号>"
  if [ -f "$ref" ]; then
    tgz="$(cd "$(dirname "$ref")" && pwd)/$(basename "$ref")"
  elif [ -f "$SA_RELEASES/dsh-superagent-$ref.tgz" ]; then
    tgz="$SA_RELEASES/dsh-superagent-$ref.tgz"
  elif [ -f "$ref.tgz" ]; then
    tgz="$(cd "$(dirname "$ref.tgz")" && pwd)/$(basename "$ref.tgz")"
  else
    die "找不到发布包：${ref}（先 make release，或传 tgz 绝对路径）"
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
      -*) die "用法：dshsactl upgrade --release <tgz|版本号>" ;;
      *) ref="$1"; shift ;;
    esac
  done
  [ -n "$ref" ] || die "用法：dshsactl upgrade --release <tgz|版本号>"
  load_env
  [ -d "$SA_HOME/profiles/$SA_PROFILE" ] || die "还没安装：dshsactl install"
  install_release_ref "$ref"
  log "重启以加载新版本"
  cmd_restart || warn "重启失败；手动 make restart"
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
  cmd_restart || warn "重启失败；手动 make restart"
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

  if node_ok; then row "Node.js 22.19+/24+" "$(node -v)" "OK"; else row "Node.js 22.19+/24+" "$(node -v 2>/dev/null || echo -)" "FAIL"; rc=1; fi
  if have pnpm; then row "pnpm" "$(pnpm -v)" "OK"; else row "pnpm" "-" "FAIL corepack enable"; rc=1; fi
  if have git; then row "git 2.32+" "$(git --version | awk '{print $3}')" "OK"; else row "git" "-" "FAIL"; rc=1; fi
  if have python3; then row "python3 3.8+" "$(python3 -V 2>&1 | awk '{print $2}')" "OK"; else row "python3" "-" "FAIL"; rc=1; fi
  if have tmux; then row "tmux" "$(tmux -V | awk '{print $2}')" "OK"; else row "tmux" "-" "FAIL brew install tmux"; rc=1; fi
  if have gh; then row "GitHub CLI 2.48+" "$(gh --version | head -1 | awk '{print $3}')" "OK"; else row "gh" "-" "WARN 未装（GitHub Source 不可用）"; fi
  if dsh_bin >/dev/null 2>&1; then row "dsh CLI" "$("$(dsh_bin)" --version 2>/dev/null | tail -1)" "OK"; else row "dsh CLI" "-" "未装（dshsactl install 会装）"; fi

  local p; p="$(resolve_port 2>/dev/null || echo -)"
  if [ "$p" != "-" ]; then
    if port_free "$p"; then row "面板端口" "$p" "可用"; else row "面板端口" "$p" "占用"; rc=1; fi
  fi
  row "隔离 DSH_HOME" "$SA_HOME" "$([ -d "$SA_HOME" ] && echo 已初始化 || echo 未初始化)"
  echo
  [ -d "$SA_HOME/profiles/$SA_PROFILE" ] || warn "还没装：dshsactl install --release"
  exit "$rc"
}


install_checks() {
  ensure_node
  have pnpm    || die "缺 pnpm：nvm use 22.23.2 && corepack enable"
  have git     || warn "缺 git：开发构建/源码同步需要；运行时装可忽略"
  have python3 || die "缺 python3"
  have tmux    || die "缺 tmux：brew install tmux"
  have gh      || warn "没装 gh：GitHub Source 不可用（需要时 brew install gh）"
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
      *) die "用法：dshsactl install --release <tgz|版本号>" ;;
    esac
  done
  [ -n "$release" ] || die "用法：dshsactl install --release <tgz|版本号>"

  install_checks
  log "状态目录：$SA_STATE"
  load_env
  log "面板端口 ${SA_PORT_RESOLVED}（与 3080/3081 分离）"
  ensure_toolchain
  ensure_profile
  install_release_ref "$release"
  write_patch
  ensure_tmux_shim
  log "模型凭据：不复制任何外部文件；启动后在面板 Models 页填，或 export DEEPSEEK_API_KEY"

  echo
  log "安装完成"
  echo "    模式：发布（版本见 $SA_CLI versions；升级用 $SA_CLI upgrade --release）"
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
# source 这段进入隔离环境：dshsactl env > /tmp/sa.env && . /tmp/sa.env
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
  echo "想让环境变量生效：rm -f \"$dst\" 后再 export 并 dshsactl restart"
}

# ---------- Qoder CN（社区插件 @yeeeck/dsh-connect-qoder） ----------
qoder_install() {
  local prof="$SA_HOME/profiles/$SA_PROFILE"
  [ -d "$prof" ] || die "profile 不存在，先 dshsactl install"
  local dsh; dsh="$(dsh_bin)" || die "dsh 未安装，先 dshsactl install"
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
    log "PAT 已配置；生效要 dshsactl restart"
  else
    warn "还没有 Qoder PAT：跑 dshsactl qoder pat 写入，再 dshsactl restart"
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
# 由 dshsactl qoder pat 写入；只给本实例用。600 权限，不要提交到任何仓库。
# 插件只读这几个变量名（源码 patEnvNames）：QODERCN_API_KEY / QODERCN_PERSONAL_ACCESS_TOKEN / QODERCN_PAT
export QODERCN_PAT='$pat'
export QODER_PAT='\$QODERCN_PAT'
EOF
  chmod 600 "$SA_SECRETS"
  log "已写入 ${SA_SECRETS}（权限 600）"
  log "让它生效：dshsactl restart（tmux 里那个 dsh 进程要重新继承环境）"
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
    echo "  未安装（dshsactl qoder install）"
  fi
  echo "宿主包链接："
  local scope
  for scope in @deepseek-ai @earendil-works; do
    if [ -L "$prof/node_modules/$scope" ]; then
      echo "  $scope -> ok"
    else
      echo "  $scope -> 缺失（dshsactl qoder install 会补）"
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
    echo "  未配置（dshsactl qoder pat）"
  fi
  echo "配置树："
  if [ -n "$dsh" ] && "$dsh" --profile "$SA_PROFILE" --dump-config 2>/dev/null | grep -q 'dsh-connect-qoder'; then
    echo "  已挂载（llm-qoder）"
  else
    echo "  未出现在配置树"
  fi
  echo "  （运行中的进程要 dshsactl restart 才会重新加载）"
}

cmd_qoder() {
  load_env
  case "${1:-status}" in
    install) qoder_install ;;
    pat)     qoder_pat ;;
    status)  qoder_status ;;
    *)       die "用法：dshsactl qoder [install|pat|status]" ;;
  esac
}

cmd_tmux() { load_env; ensure_tmux_shim; exec tmux "$@"; }

cmd_uninstall() {
  cat <<EOF
彻底卸载（不可恢复）：
  dshsactl stop
  rm -rf "$SA_STATE"
不会动 ~/.dsh（oh-my-dsh 应用）或 3080/3081。
EOF
}


# ---------- agent CLI（cnb-api / gh-agent），与 dsh 一样只装在本实例内 ----------

# bundle 自带的 @deepseek-ai 副本必须与运行时同版本，否则同一个 Symbol 服务在两边不是同一份
usage_runtime() {
  cat <<EOF
dsh-superagent 运行时 —— 隔离 DSH_HOME + 独立端口

  dshsactl doctor                    环境体检
  dshsactl install --release <tgz>   安装发布件（解包到 versions/<ver>，file: 装进 profile）
  dshsactl start|stop|restart        启停（专用 tmux socket: ${SA_TMUX_SOCKET}）
  dshsactl status                    健康状态（退出码 0/1/2/3）
  dshsactl logs [-f]                 最新启动日志
  dshsactl open                      打开面板（自动带 token）
  dshsactl env                       打印隔离环境变量
  dshsactl creds                     模型凭据文件说明
  dshsactl versions                  已安装版本与当前模式
  dshsactl upgrade --release <tgz>   升级并保留旧版本
  dshsactl rollback                  回到上一个版本
  dshsactl qoder [install|pat|status]  Qoder CN 模型接入
  dshsactl tmux [..]                 连到专用 tmux server
  dshsactl uninstall                 卸载说明
  dshsactl help [命令]               单个命令的细节

运行时根：${SA_STATE}（DSH_SUPERAGENT_HOME 可覆盖）
开发命令请用 make help。
EOF
}

run_runtime() {
  local action="${1:-}"
  [ "$#" -gt 0 ] && shift
  case "$action" in
    doctor)    cmd_doctor ;;
    install)
      case "${1:-}" in
        --release|--release=*) cmd_install "$@" ;;
        *) die "运行时安装：dshsactl install --release <tgz|版本号>；开发安装用 make install" ;;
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
    help)      usage_runtime ;;
    ""|-h|--help) usage_runtime ;;
    release|link|build|test|lint|sync|setup|tools|cnb-config)
      die "这是开发命令：make $action" ;;
    *) usage_runtime; die "未知命令：$action" ;;
  esac
}

