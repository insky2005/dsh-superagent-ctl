'use strict';
// dsh-superagent 面向使用者的访问代理：
//   - 可选访问密码（DSH_SUPERAGENT_ACCESS_PASSWORD）：浏览器登录一次，cookie 30 天
//   - 自动把当前 dsh launch token 注入首次导航，用户不再需要从日志里抄 token
//   - 保留 dsh 的随机 token 与 loopback 安全模型；代理监听容器 eth0，dsh 仍只监听 127.0.0.1
const http = require('node:http');
const fs = require('node:fs');
const crypto = require('node:crypto');
const httpProxy = require('/opt/dsh-proxy/node_modules/http-proxy');

const PORT = Number(process.env.DSH_PROXY_PORT || 3082);
const HOST = process.env.DSH_PROXY_HOST || '127.0.0.1';
const TARGET_PORT = Number(process.env.DSH_PROXY_TARGET_PORT || PORT);
const TOKEN_FILE = process.env.DSH_PROXY_TOKEN_FILE || '';
const PASSWORD = process.env.DSH_PROXY_PASSWORD || '';
const AUTO_LOGIN = process.env.DSH_PROXY_AUTO_LOGIN === '1' || PASSWORD !== '';

const ACCESS_COOKIE = 'dshsa_access';
const BOOT_COOKIE = 'dshsa_autologin';
const ACCESS_MAX_AGE = 30 * 24 * 60 * 60;
const BOOT_MAX_AGE = 24 * 60 * 60;
const ACCESS_VALUE = PASSWORD
  ? crypto.createHmac('sha256', PASSWORD).update('dshsa-access-v1').digest('base64url')
  : '';

const proxy = httpProxy.createProxyServer({
  target: { host: '127.0.0.1', port: TARGET_PORT },
  ws: true,
  changeOrigin: false,
  xfwd: true,
  secure: false,
});

proxy.on('error', (error, req, res) => {
  console.error('[dsh-proxy]', error.message);
  if (res && typeof res.writeHead === 'function' && !res.headersSent) {
    res.writeHead(502, { 'content-type': 'text/plain; charset=utf-8', 'cache-control': 'no-store' });
    res.end('dsh-superagent 代理暂时不可用，请稍后刷新。');
  } else if (res && typeof res.destroy === 'function') {
    res.destroy();
  }
});

function parseCookies(req) {
  const out = Object.create(null);
  const raw = req.headers.cookie;
  if (!raw) return out;
  for (const part of raw.split(';')) {
    const at = part.indexOf('=');
    if (at < 0) continue;
    const key = part.slice(0, at).trim();
    if (!key) continue;
    try {
      out[key] = decodeURIComponent(part.slice(at + 1).trim());
    } catch {
      out[key] = part.slice(at + 1).trim();
    }
  }
  return out;
}

function safeEqual(a, b) {
  const left = Buffer.from(String(a));
  const right = Buffer.from(String(b));
  return left.length === right.length && crypto.timingSafeEqual(left, right);
}

function hasCookie(req, name) {
  return parseCookies(req)[name] !== undefined;
}

function hasDshCookie(req) {
  return Object.keys(parseCookies(req)).some((key) => key.startsWith('dsh-auth-'));
}

function accessAllowed(req) {
  if (!PASSWORD) return true;
  const value = parseCookies(req)[ACCESS_COOKIE];
  return value !== undefined && safeEqual(value, ACCESS_VALUE);
}

function readToken() {
  if (!TOKEN_FILE) return null;
  try {
    const text = fs.readFileSync(TOKEN_FILE, 'utf8');
    const matches = [...text.matchAll(/token=([A-Za-z0-9_-]{8,})/g)];
    return matches.length ? matches[matches.length - 1][1] : null;
  } catch {
    return null;
  }
}

function escapeHtml(value) {
  return String(value).replace(/[&<>"']/g, (char) => ({
    '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;',
  }[char]));
}

function loginPage(next, error = '') {
  return `<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>dsh-superagent 登录</title>
<style>
  :root { color-scheme: light dark; }
  body { margin: 0; min-height: 100vh; display: grid; place-items: center;
         font: 15px/1.5 -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
         background: #f5f6f8; color: #16181d; }
  main { width: min(360px, calc(100vw - 32px)); background: #fff; border-radius: 14px;
         padding: 28px; box-shadow: 0 12px 40px rgb(0 0 0 / 10%); }
  h1 { margin: 0 0 6px; font-size: 20px; }
  p { margin: 0 0 18px; color: #5b6472; }
  p.error { color: #b42318; background: #fef3f2; border-radius: 8px; padding: 8px 10px; }
  label { display: block; margin: 14px 0 6px; font-weight: 600; }
  input[type=password] { width: 100%; box-sizing: border-box; padding: 10px 12px;
         border: 1px solid #cfd5df; border-radius: 8px; font: inherit; }
  button { width: 100%; margin-top: 18px; padding: 10px 12px; border: 0; border-radius: 8px;
         background: #1f6feb; color: #fff; font: inherit; font-weight: 600; cursor: pointer; }
  @media (prefers-color-scheme: dark) {
    body { background: #101318; color: #e6e9ef; }
    main { background: #171b22; box-shadow: none; border: 1px solid #2a303a; }
    p { color: #9aa4b2; }
    input[type=password] { background: #101318; border-color: #38404d; color: inherit; }
  }
</style>
</head>
<body>
<main>
  <h1>dsh-superagent</h1>
  <p>请输入访问密码进入管理面板。</p>
  ${error ? `<p class="error">${escapeHtml(error)}</p>` : ''}
  <form method="post" action="/__dshsa_login">
    <input type="hidden" name="next" value="${escapeHtml(next)}">
    <label for="password">访问密码</label>
    <input id="password" name="password" type="password" autofocus autocomplete="current-password" required>
    <button type="submit">进入面板</button>
  </form>
</main>
</body>
</html>`;
}

function send(res, status, type, body, headers = {}) {
  res.writeHead(status, { 'content-type': type, 'cache-control': 'no-store', ...headers });
  res.end(body);
}

function redirect(res, location, headers = {}) {
  res.writeHead(303, { location, 'cache-control': 'no-store', ...headers });
  res.end();
}

function safeNext(value) {
  return typeof value === 'string' && value.startsWith('/') && !value.startsWith('//') ? value : '/';
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    let data = '';
    req.setEncoding('utf8');
    req.on('data', (chunk) => {
      data += chunk;
      if (data.length > 8192) {
        reject(new Error('body too large'));
        req.destroy();
      }
    });
    req.on('end', () => resolve(data));
    req.on('error', reject);
  });
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, `http://${req.headers.host || 'localhost'}`);
  const path = url.pathname;

  if (path === '/__dshsa_login') {
    if (!PASSWORD) {
      redirect(res, '/');
      return;
    }
    if (req.method === 'GET' || req.method === 'HEAD') {
      send(res, 200, 'text/html; charset=utf-8', loginPage(url.searchParams.get('next') || '/'));
      return;
    }
    if (req.method !== 'POST') {
      send(res, 405, 'text/plain; charset=utf-8', 'method not allowed');
      return;
    }
    let body;
    try {
      body = await readBody(req);
    } catch {
      send(res, 413, 'text/plain; charset=utf-8', 'request too large');
      return;
    }
    const form = new URLSearchParams(body);
    const next = safeNext(form.get('next'));
    if (safeEqual(form.get('password') || '', PASSWORD)) {
      const cookie = `${ACCESS_COOKIE}=${encodeURIComponent(ACCESS_VALUE)}; Path=/; Max-Age=${ACCESS_MAX_AGE}; HttpOnly; SameSite=Strict`;
      redirect(res, next, { 'set-cookie': cookie });
    } else {
      send(res, 401, 'text/html; charset=utf-8', loginPage(next, '密码错误'));
    }
    return;
  }

  if (!accessAllowed(req)) {
    if (req.method === 'GET' || req.method === 'HEAD') {
      const next = encodeURIComponent(req.url || '/');
      redirect(res, `/__dshsa_login?next=${next}`);
    } else {
      send(res, 401, 'text/plain; charset=utf-8', 'unauthorized');
    }
    return;
  }

  // 自动登录：首次导航时把当前进程 token 交给 dsh 换 cookie。
  // 用一个 1 天的 boot cookie 避免每次刷新都重定向；每天访问一次即可续期。
  if (AUTO_LOGIN && req.method === 'GET' && path === '/' &&
      !url.searchParams.has('token') && (!hasCookie(req, BOOT_COOKIE) || !hasDshCookie(req))) {
    const token = readToken();
    if (!token) {
      send(res, 503, 'text/html; charset=utf-8', '<p>dsh-superagent 正在启动，请稍后刷新。</p>');
      return;
    }
    const boot = `${BOOT_COOKIE}=1; Path=/; Max-Age=${BOOT_MAX_AGE}; HttpOnly; SameSite=Strict`;
    redirect(res, `/?token=${encodeURIComponent(token)}`, { 'set-cookie': boot });
    return;
  }

  // 已有 dsh cookie 时直接放行；如果 cookie 过期，用户会看到 401，刷新根路径时
  // 会在 boot cookie 过期后重新走 token 流程。
  proxy.web(req, res);
});

server.on('upgrade', (req, socket, head) => {
  if (!accessAllowed(req) || !hasDshCookie(req)) {
    socket.write('HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n');
    socket.destroy();
    return;
  }
  proxy.ws(req, socket, head);
});

server.listen(PORT, HOST, () => {
  console.log(`[dsh-proxy] listening on ${HOST}:${PORT} -> 127.0.0.1:${TARGET_PORT} (auto-login=${AUTO_LOGIN}, password=${PASSWORD ? 'on' : 'off'})`);
});
