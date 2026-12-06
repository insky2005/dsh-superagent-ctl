#!/usr/bin/env bash
# dsh-superagent 远程安装器：只安装运行时 CLI，不需要 clone 仓库。
#
#   curl -fsSL --http1.1 --retry 5 --retry-delay 2 --retry-all-errors https://github.com/insky2005/dsh-superagent-ctl/releases/latest/download/install.sh | bash
#
# 可选：
#   ... | bash -s -- --release <tgz-url|tgz-path>   # 同时安装 bundle
#   ... | bash -s -- --prefix /opt/dshsa
#
# 这个脚本不碰 ~/.dsh，也不安装开发命令（release/link/build）。
#
# Windows 用户不要直接跑本脚本：先在 PowerShell 里跑 install.ps1，
# 它会准备好 WSL2 的依赖再在本脚本里安装（见 docs/ops/windows.md）。
set -euo pipefail

REPO="${DSH_SUPERAGENT_REPO:-https://github.com/insky2005/dsh-superagent-ctl}"
REF="${DSH_SUPERAGENT_REF:-main}"
PREFIX="${PREFIX:-$HOME/.local}"
RELEASE=""
SOURCE=""
ARCHIVE=""

usage() {
  cat <<'EOF'
用法：install.sh [选项]

  Windows 请用 install.ps1（在 WSL2 里调用本脚本），直接在这里跑也只在 WSL 内有效。

  --prefix <dir>        安装目录，默认 ~/.local（CLI 到 <dir>/bin）
  --release <url|file>  同时安装 bundle 发布件
  --ref <ref>           下载的 git ref，默认 main
  --repo <url>          仓库地址，默认 GitHub 上的 dsh-superagent
  --source <dir>        从本地源码目录安装（开发/离线用）
  --archive <file>      从本地 tar.gz 安装（测试用）
  -h, --help            显示帮助

环境变量：
  PREFIX  DSH_SUPERAGENT_REPO  DSH_SUPERAGENT_REF
  DSH_SUPERAGENT_DOWNLOAD_BASE  预构建 CLI 的根（默认 GitHub Releases）
  DSH_SUPERAGENT_HOME       运行时根，默认 ~/.dshsa
EOF
}

die() { echo "[x] $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --prefix)  shift; [ $# -gt 0 ] || die "--prefix 需要目录"; PREFIX="$1"; shift ;;
    --release) shift; [ $# -gt 0 ] || die "--release 需要 url 或文件"; RELEASE="$1"; shift ;;
    --ref)     shift; [ $# -gt 0 ] || die "--ref 需要值"; REF="$1"; shift ;;
    --repo)    shift; [ $# -gt 0 ] || die "--repo 需要 URL"; REPO="$1"; shift ;;
    --source)  shift; [ $# -gt 0 ] || die "--source 需要目录"; SOURCE="$1"; shift ;;
    --archive) shift; [ $# -gt 0 ] || die "--archive 需要文件"; ARCHIVE="$1"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "未知参数：$1（--help 看用法）" ;;
  esac
done

have() { command -v "$1" >/dev/null 2>&1; }
have bash || die "缺 bash"
have tar  || die "缺 tar"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

BASE="${DSH_SUPERAGENT_DOWNLOAD_BASE:-https://github.com/insky2005/dsh-superagent-ctl/releases/latest/download}"
out=""

if [ -z "$SOURCE" ] && [ -z "$ARCHIVE" ]; then
  have curl || die "缺 curl（远程安装需要它；离线可用 --source/--archive）"
  for url in "$BASE/dshsactl"; do
    echo "==> 下载 $url" >&2
    if curl -fsSL --http1.1 --retry 5 --retry-delay 2 --retry-all-errors "$url" -o "$tmp/dshsactl" 2>/dev/null \
       && head -1 "$tmp/dshsactl" | grep -q '^#!/usr/bin/env bash' \
       && bash -n "$tmp/dshsactl" 2>/dev/null; then
      out="$tmp/dshsactl"
      break
    fi
  done
fi

if [ -z "$out" ]; then
  if [ -n "$SOURCE" ]; then
    [ -d "$SOURCE" ] || die "源码目录不存在：$SOURCE"
    root="$(cd "$SOURCE" && pwd)"
  elif [ -n "$ARCHIVE" ]; then
    [ -f "$ARCHIVE" ] || die "压缩包不存在：$ARCHIVE"
    mkdir -p "$tmp/src"
    tar -xzf "$ARCHIVE" -C "$tmp/src" --strip-components=1
    root="$tmp/src"
  else
    REPO="${REPO%.git}"
    url="$REPO/archive/$REF.tar.gz"
    echo "==> 未取到预构建 CLI，回退源码 $url" >&2
    curl -fsSL --http1.1 --retry 5 --retry-delay 2 --retry-all-errors "$url" -o "$tmp/src.tar.gz"
    mkdir -p "$tmp/src"
    tar -xzf "$tmp/src.tar.gz" -C "$tmp/src" --strip-components=1
    root="$tmp/src"
  fi

  [ -f "$root/scripts/build-cli.sh" ] || die "源码里没有 scripts/build-cli.sh：$root"
  [ -f "$root/lib/superagent.sh" ] || die "源码里没有 lib/superagent.sh：$root"

  echo "==> 生成独立 dshsactl" >&2
  out="$tmp/dshsactl"
  bash "$root/scripts/build-cli.sh" "$out" >/dev/null
fi

install -d "$PREFIX/bin"
install -m 755 "$out" "$PREFIX/bin/dshsactl"
echo "==> 已安装：$PREFIX/bin/dshsactl" >&2

case ":$PATH:" in
  *":$PREFIX/bin:"*) ;;
  *)
    echo "[!] $PREFIX/bin 不在 PATH，先把它加进 PATH" >&2
    if [ -n "${WSL_DISTRO_NAME:-}" ]; then
      echo "    WSL 里新开一个终端即可（~/.profile 会把 ~/.local/bin 加进 PATH）" >&2
    fi
    ;;
esac

if [ -n "$RELEASE" ]; then
  case "$RELEASE" in
    http://*|https://*)
      have curl || die "缺 curl"
      echo "==> 下载发布件 $RELEASE" >&2
      curl -fsSL --http1.1 --retry 5 --retry-delay 2 --retry-all-errors "$RELEASE" -o "$tmp/release.tgz"
      release_file="$tmp/release.tgz"
      ;;
    *)
      [ -f "$RELEASE" ] || die "发布件不存在：$RELEASE"
      release_file="$(cd "$(dirname "$RELEASE")" && pwd)/$(basename "$RELEASE")"
      ;;
  esac
  echo "==> 安装 bundle" >&2
  "$PREFIX/bin/dshsactl" init --release "$release_file"
else
  cat <<EOF
dshsactl 已就绪。下一步：

  dshsactl init          # 拉取并安装最新发布件
  dshsactl start

运行时根默认 ~/.dshsa，可用 DSH_SUPERAGENT_HOME 覆盖。
当前 shell 想让命令名补全立即生效：rehash（zsh）或新开终端。
EOF
fi
