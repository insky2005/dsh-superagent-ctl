#!/usr/bin/env bash
# 开发专用命令：构建、发布、链接源码、同步上游、开发工具。
# 只在仓库里可用（由 Makefile source），不会进入安装后的 dshsactl。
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
  ( cd "$SA_SRC"     && printf 'registry=%s\n' "$SA_NPM_REGISTRY" > .npmrc     && pnpm install --store-dir "$SA_STATE/.pnpm-store" --loglevel=error >/dev/null     && pnpm build >/dev/null )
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

ensure_plugin() {
  local dep; dep="$(bundle_dep)"
  if [ "$dep" = "link:$SA_SRC" ]; then
    log "bundle 已挂到 profile（开发模式）"
    return
  fi
  log "挂载 bundle：link:$SA_SRC"
  "$(dsh_bin)" plugin --profile "$SA_PROFILE" add "link:$SA_SRC" >/dev/null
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
  echo "    dshsactl init --release $tgz"
  echo "    dshsactl upgrade --release $tgz"
}

cmd_link() {
  load_env
  ensure_repo
  ensure_build
  ensure_plugin
  log "已切换到开发模式（profile → link:${SA_SRC}）"
  cmd_restart || warn "重启失败；手动 make restart"
}

# ---------- 命令 ----------
cmd_lint() {
  local file bad rc=0
  for file in "$SA_ROOT/lib/superagent.sh" "$SA_ROOT/lib/dev.sh" "$SA_ROOT/bin/dshsactl" "$SA_ROOT/scripts/build-cli.sh" "$SA_ROOT/install.sh" "$SA_ROOT/scripts/wsl-bootstrap.sh" "$SA_ROOT/docker/docker-entrypoint.sh" "$SA_ROOT/docker/healthcheck.sh"; do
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
  warn "需要重启才生效：dshsactl restart"
}

cmd_tools() {
  case "${1:-check}" in
    install) tools_install ;;
    check)   tools_check ;;
    fix-bundle|fixbundle) tools_fix_bundle ;;
    *) die "用法：make tools-install / make tools-check / make tools-fix-bundle" ;;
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
    printf 'registry=%s\n' "$SA_NPM_REGISTRY" > "$SA_CNB_CLI_DIR/.npmrc"
    ( cd "$SA_CNB_CLI_DIR" && with_pnpm_store pnpm add @cnbcool/cnb-cli >/dev/null 2>&1 ) || die "安装 @cnbcool/cnb-cli 失败（检查网络或代理）"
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
    printf 'FAIL 未安装（make tools-install）\n'; rc=1
  fi

  printf '%-22s' 'cnb-api'
  # pipefail 下不能用 cmd | grep：脚本无参数时按约定退出 2，先取输出再判断。
  value=""
  if [ -x "$SA_TOOLS/cnb-api" ]; then value="$("$SA_TOOLS/cnb-api" 2>&1 || true)"; fi
  case "$value" in
    usage:*) printf 'OK   可执行\n' ;;
    *)       printf 'FAIL 缺失或不可执行（make tools-install）\n'; rc=1 ;;
  esac

  printf '%-22s' 'gh-agent'
  if [ -x "$SA_TOOLS/gh-agent" ]; then
    if "$SA_TOOLS/gh-agent" auth status >/dev/null 2>&1; then
      value="$("$SA_TOOLS/gh-agent" api user --jq .login 2>/dev/null)"; printf 'OK   已登录（%s）\n' "$value"
    else
      printf 'WARN 可执行但未登录（%s auth login）\n' "$SA_TOOLS/gh-agent"
    fi
  else
    printf 'FAIL 未安装（make tools-install）\n'; rc=1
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
    printf 'WARN 是独立副本（版本可能与运行时不一致）：make tools-fix-bundle\n'
  else
    printf 'OK   无独立副本（按运行时解析）\n'
  fi
  return "$rc"
}

# 把面板里的 CNB 来源指向实例内的 cnb-api 与 PAT 文件
cmd_cnb_config() {
  load_env
  local api="$DSH_SUPERAGENT_URL/orchestrator/api"
  [ -x "$SA_TOOLS/cnb-api" ] || die "先 make tools-install（没有 ${SA_TOOLS}/cnb-api）"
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
    raise SystemExit('面板里没有 cnb 来源：先 make start 让插件注册')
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
    cmd_init_dev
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
    cmd_cnb_config || warn "配置 CNB 来源失败（服务刚起来？稍后重跑 make cnb-config）"
  else
    warn "还没有 ${SA_CNB_TOKEN_FILE}；把 PAT 写进去后跑 make cnb-config"
  fi

  log "⑥ 状态"
  cmd_status || true
  cat <<EOF

下一步：
  1. 面板 → 设置 → 来源 → CNB：确认 cli 与 PAT 文件两栏
  2. 在 CNB issue 里 @ 智能体发一条需求
  3. 看状态 make status；看日志 make logs ARGS="-f"
EOF
}

# ---------- 开发命令 ----------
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


cmd_init_dev() {
  install_checks
  choose_sources
  load_env
  log "面板端口 ${SA_PORT_RESOLVED}（开发实例）"
  ensure_toolchain
  ensure_profile
  install_source_tools
  ensure_repo
  ensure_build
  ensure_plugin
  write_patch
  ensure_tmux_shim
  log "模型凭据：不复制任何外部文件；启动后在面板 Models 页填，或 export DEEPSEEK_API_KEY"

  echo
  log "开发安装完成"
  echo "    模式：开发（profile → link ${SA_SRC}）"
  echo "    make start      启动（专用 tmux socket: ${SA_TMUX_SOCKET}）"
  echo "    make status     健康状态（0 正常 / 1 没跑 / 2 部件报错 / 3 等配置）"
  echo "    make open       面板 http://127.0.0.1:$SA_PORT_RESOLVED"
}
