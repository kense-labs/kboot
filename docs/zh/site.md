# KBoot 文档站生成器

`docs/site/` 目录采用与 `klang` 完全一致的 **KUI 设计系统** 与 **Pandoc 静态站点构建管线**，将仓库中的中英双语 Markdown、矢量架构图、示例项目源码以及 TLA+ 规约构建为可离线浏览与部署至 GitHub Pages 的静态文档站。

## 本地构建与链接校验

```bash
python3 docs/site/build.py --out build/site --check
# 或使用 Makefile 快捷目标：
make site
```

运行环境要求：
- Python 3.9+
- Pandoc 2.11+（macOS 默认支持 `/opt/homebrew/bin/pandoc`）

`--check` 会扫描所有生成的 HTML 页面，逐一验证站内链接、静态资源路径与 `#锚点` 是否全部有效，若存在任何死链则构建立即失败。

## 核心文件说明

| 文件 | 职责 |
|---|---|
| `build.py` | 扫描中英双语 Markdown、生成 `.k`/`.kcl`/`.tla` 高亮源码页、自动生成原生深色模式 SVG、注入 KUI 导航与页脚并执行 `--check` |
| `landing.py` | 渲染 KUI 旗舰首页：3D 支柱滚轮、4 标签交互式架构推演台、纯 K 性能基准浏览器、7 张架构图谱与伴随向导 |
| `kui_shell.py` | 与 `klang` 统一的吸顶导航岛、产品/开发者 Mega-Menu、主题擦除切换、6 色主题色选择器与中英文切换器 |
| `template.html` | KUI 页面母版：移动端抽屉、左侧可折叠目录、右侧吸顶大纲、`⌘K` 搜索面板与图解灯箱 |
| `style.css` | 共享 KUI 设计系统样式（深浅色令牌、自定义 HSV 主题色、排版与响应式布局） |
| `site.js` | 冻结视口主题擦除动效、交互式推演台、基准浏览器、代码块一键复制与图解放大灯箱 |
| `search.js` / `generate_search.py` | 零依赖客户端中英文模糊检索（`⌘K` / `/`） |
| `links.lua` | Pandoc Lua 过滤器，自动重写 `.md`、`.k`、`.kcl`、`.tla` 与 `LICENSE` 相对链接 |
| `klang.xml` | Pandoc 专用的 K 语言语法高亮定义 |

## GitHub Pages 自动发布

`.github/workflows/pages.yml` 会在每次推送到 `main` 分支时自动执行构建与 `--check` 校验，并将 `build/site` 发布至 GitHub Pages。
