# 产品站（site/）与 GitHub Pages

产品站是 `site/` 下的纯静态站点，发布到 **https://dshsactl.mocampus.cn/**。
没有构建步骤、没有前端框架、没有外部 CDN 依赖。

内容按**产品使用者**来写：先讲能帮团队做什么、怎么开口、结果怎么回来，以及安全边界；
安装、CLI、容器等只保留管理员入口和文档链接。

## 目录

```
site/
├── index.html              # 单页产品站
├── 404.html                # 自定义 404
├── assets/
│   ├── css/styles.css      # 设计系统与响应式
│   ├── js/main.js          # 导航、滚动揭示、复制、Tabs、scrollspy
│   └── img/                # favicon.svg / og.png
├── CNAME                   # dshsactl.mocampus.cn
├── .nojekyll               # 关闭 Jekyll 处理
├── robots.txt
└── sitemap.xml
```

## 本地预览与验收

```sh
make site-serve
# 打开 http://127.0.0.1:4173/
```

验收清单：

- 桌面 1440 / 1024、平板 768、手机 390 / 360 无横向溢出
- 导航锚点均有目标；三个部署 Tab 可切换；FAQ 可展开
- 浏览器控制台无报错、无失败请求
- `CNAME`、`.nojekyll`、`robots.txt`、`sitemap.xml`、`og.png` 均可访问

`.github/workflows/site.yml` 在 `site/**` 变化时做同样的静态校验，但**不负责部署**。

## 发布（gh-pages 分支）

GitHub Pages 的发布源是 **`gh-pages` 分支的根目录**；
`main` 上的 `site/` 是唯一源文件。

```sh
make site-publish
```

`scripts/publish-site.sh` 会：

1. 校验 `site/CNAME` 必须是 `dshsactl.mocampus.cn`；
2. 把 `site/` 复制到临时目录，提交成一个新的 `gh-pages` 提交；
3. 用当前仓库的 `origin`（SSH）force push 到 `gh-pages`，触发 Pages 构建。

> 用普通推送（SSH/HTTPS）才会触发 Pages 构建。
> GitHub Actions 内置 `GITHUB_TOKEN` 推到 `gh-pages` 的提交不会触发 Pages 构建，
> 所以这里不在 CI 里做部署。

仓库设置（首次或换源时需要）：

- **Settings → Pages → Build and deployment → Source**：
  **Deploy from a branch**，分支 `gh-pages`，目录 `/`；
- 自定义域名 `dshsactl.mocampus.cn`；
- DNS 添加记录：`CNAME` `dshsactl` → `insky2005.github.io`；
- DNS 生效后，在 Pages 页面勾选 **Enforce HTTPS**。

> 站点使用相对路径（`./assets/...`），自定义域名根路径和项目子路径都能正常加载。
