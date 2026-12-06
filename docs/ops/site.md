# 产品站（site/）与 GitHub Pages

产品站是 `site/` 下的纯静态站点，发布到 **https://dshsactl.mocampus.cn/**。
没有构建步骤、没有前端框架、没有外部 CDN 依赖：直接上传目录即可。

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

## 本地预览

```sh
python3 -m http.server 4173 --bind 127.0.0.1 --directory site
# 打开 http://127.0.0.1:4173/
```

验收清单：

- 桌面 1440 / 1024、平板 768、手机 390 / 360 无横向溢出
- 导航锚点均有目标；三个部署 Tab 可切换；FAQ 可展开
- 浏览器控制台无报错、无失败请求
- `CNAME`、`.nojekyll`、`robots.txt`、`sitemap.xml`、`og.png` 均可访问

## 发布

`.github/workflows/pages.yml` 在 `main` 分支的 `site/**` 变化时：

1. 校验 `site/` 的关键文件与 `CNAME` 内容；
2. 用 `actions/upload-pages-artifact` 打包 `site/`；
3. 用 `actions/deploy-pages` 发布。

首次发布前，仓库需要启用 Pages：

- **Settings → Pages → Build and deployment → Source** 选择 **GitHub Actions**；
- 自定义域名填 `dshsactl.mocampus.cn`（`site/CNAME` 也会带过去）；
- 域名 DNS 添加 `CNAME` 记录：`dshsactl` → `insky2005.github.io`；
- DNS 生效后在 Pages 页面勾选 **Enforce HTTPS**。

> 站点使用相对路径（`./assets/...`），自定义域名根路径和项目子路径都能正常加载。
