'use strict';
// 镜像构建期缓存层：只安装 dsh CLI 和来源 CLI，不创建 profile / 不装 bundle。
// 与 lib/superagent.sh 解耦，改 dshsactl 不会让这一层失效。
const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const state = process.env.DSH_HOME || '/data';
// 工具放在镜像层 /opt，不放进 /data；这样挂载数据卷不会把预装工具盖掉。
const root = process.env.DSH_PREINSTALL_ROOT || '/opt/dshsa';
const toolchain = process.env.SA_TOOLCHAIN || path.join(root, 'toolchain');
const tools = process.env.SA_TOOLS || path.join(root, 'bin');
const cache = path.join(state, '.npm-cache');
const version = process.env.DSH_VERSION || '0.2.1-rc.3';
const registry = process.env.NPM_REGISTRY || 'https://registry.npmmirror.com/';
const sources = process.env.DSH_SOURCES || 'github';

const npmFlags = [
  '--no-audit',
  '--no-fund',
  '--loglevel=error',
  '--registry=' + registry,
  '--cache=' + cache,
  '--fetch-retries=5',
  '--fetch-retry-mintimeout=10000',
  '--fetch-retry-maxtimeout=60000',
];

function log(message) {
  process.stdout.write('==> ' + message + '\n');
}

function runNpm(args, cwd) {
  const result = spawnSync('npm', args, {
    cwd,
    env: process.env,
    stdio: ['ignore', 'ignore', 'inherit'],
  });
  if (result.error) throw result.error;
  if (result.status !== 0) process.exit(result.status || 1);
}

function hasBin(dir, bin) {
  return fs.existsSync(path.join(dir, 'node_modules', '.bin', bin));
}

function writeManifest(dir, manifest) {
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, 'package.json'), JSON.stringify(manifest) + '\n');
  fs.writeFileSync(path.join(dir, '.npmrc'), 'registry=' + registry + '\n');
}

function installDsh() {
  const dir = path.join(toolchain, 'dsh');
  if (hasBin(dir, 'dsh')) return;
  log('预装 dsh CLI ' + version);
  writeManifest(dir, { private: true, dependencies: { '@deepseek-ai/dsh': version } });
  runNpm(['install', '--prefix', dir].concat(npmFlags, ['@deepseek-ai/dsh@' + version]), state);
  if (!hasBin(dir, 'dsh')) throw new Error('dsh CLI 安装后仍不可执行');
}

function installTool(dir, packageName, bin, label) {
  if (!hasBin(dir, bin)) {
    log('预装 ' + label + '（' + packageName + '）');
    writeManifest(dir, { private: true });
    runNpm(['install'].concat(npmFlags, [packageName]), dir);
  }
  if (!hasBin(dir, bin)) throw new Error(label + ' 安装后仍不可执行');
  fs.mkdirSync(tools, { recursive: true });
  const link = path.join(tools, bin);
  try { fs.unlinkSync(link); } catch {}
  fs.symlinkSync(path.join(dir, 'node_modules', '.bin', bin), link);
}

function enabled(name) {
  return (',' + sources + ',').includes(',' + name + ',');
}

fs.mkdirSync(state, { recursive: true });
fs.mkdirSync(toolchain, { recursive: true });
fs.mkdirSync(tools, { recursive: true });

installDsh();
if (enabled('cnb')) installTool(path.join(toolchain, 'cnb-cli'), '@cnbcool/cnb-cli', 'cnb', 'CNB CLI');
if (enabled('dingtalk')) installTool(path.join(toolchain, 'dws'), 'dingtalk-workspace-cli', 'dws', '钉钉 CLI');
if (enabled('feishu')) installTool(path.join(toolchain, 'lark-cli'), '@larksuite/cli', 'lark-cli', '飞书 CLI');

try { fs.rmSync(cache, { recursive: true, force: true }); } catch {}
try { fs.rmSync('/root/.npm', { recursive: true, force: true }); } catch {}

log('依赖预装完成（sources=' + sources + '）');
