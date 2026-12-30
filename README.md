# aa4c.com

AA4C 官方网站静态工程（https://aa4c.com），基于 **Zola 0.23.6** 构建，纯静态 HTML / CSS / SVG 输出，零后端、零追踪、零 Node.js 依赖。

- 产品主仓库：[AA4C-ORG/AA4C](https://github.com/AA4C-ORG/AA4C)
- 静态与隐私约束：[ADR 0012](https://github.com/AA4C-ORG/AA4C/blob/main/docs/adr/0012-aa4c-com-static-only.md)
- 开源许可：Apache-2.0（见 [LICENSE](LICENSE)）

## 设计与安全原则

1. **双一等入口**：同一份静态产物同时服务人类读者（`/download/`、`/docs/`、`/security/`）与 AI Agent（`/agents/`、`/agents/index.json`、`/agents/<tag>/commands.json`、`/llms.txt`）。
2. **私密落地页绝对零脚本**：`/i/`（联系人邀请）与 `/s/`（一次性取件）不加载任何脚本，不解析 URL `#` 片段，响应头强制 `script-src 'none'`、`Referrer-Policy: no-referrer` 与 `Cache-Control: no-store`。
3. **同源发布真相**：所有下载链接、文件大小与 SHA-256 均从 `static/releases/<tag>.json` 渲染，不依赖页面运行时请求 GitHub API，不放虚假 `/.well-known/` 占位文件。
4. **预览保护**：当前为开发者预览期，全站保留 `noindex, nofollow` 与 `robots.txt` 禁止收录，待首个正式版与真机验收完成后再放开普通页面收录（`/i/`、`/s/` 与 `404.html` 永久不收录）。

## 本地开发与验收

依赖：**Zola 0.23.6** 与 **Python 3.10+**（仅使用标准库）。

```sh
# 完整构建与静态安全门禁（等同 CI 与 Cloudflare Pages 构建）
bash scripts/build-pages.sh

# 本地热重载预览
zola serve

# 核对本地发布清单与上游 AA4C-ORG/AA4C GitHub Releases（只读，无需跨仓 PAT）
python3 scripts/sync_releases.py --check-upstream
```

> 可选的本地离线副本生成（`scripts/offline.rs`）与 Chrome/Playwright 浏览器走查（`scripts/browser_qa.py`）仅用于本地人工复检，不随生产 `public/` 发布。

## Cloudflare Pages 部署配置（Git 集成，零 Node）

在 Cloudflare Dashboard → **Workers & Pages** → **Create** → **Pages** → **Connect to Git** 选择 `AA4C-ORG/aa4c.com`：

| 配置项 | 值 |
|---|---|
| Production branch | `main` |
| Build command | `bash scripts/build-pages.sh` |
| Build output directory | `public` |
| Environment variable | `ZOLA_VERSION` = `0.23.6` |

### 绑定 `aa4c.com` 裸域前的必须核对项

1. **保护邮件记录**：确认 Cloudflare DNS 区域内现有的 **3 条飞书 MX 记录**及相关 TXT/SPF/DKIM 记录保持不动，上线后立即实测 `support@aa4c.com` 与 `dev@aa4c.com` 收发正常。
2. **关闭边缘脚本注入**：检查并关闭可能向静态 HTML 注入脚本的 Cloudflare 功能：
   - Cloudflare Web Analytics（关闭）
   - Email Address Obfuscation（关闭，避免向页面注入解码脚本破坏严格 CSP）
   - Rocket Loader（关闭）
   - Zaraz（关闭）
   - Bot Fight Mode JS Detection（核实不向 `/i/`、`/s/` 注入脚本）
3. **线上实测验收**：绑定域名后使用浏览器与 `curl -I` 分别核查：
   - `https://aa4c.com/`、`https://aa4c.com/download/`、`https://aa4c.com/agents/index.json` 返回 `200` 与预期 `Content-Security-Policy`；
   - `https://aa4c.com/i/` 与 `https://aa4c.com/s/` 返回 `script-src 'none'`、`Cache-Control: no-store`，且最终 HTML 源码中没有任何 `<script>` 标签；
   - `https://aa4c.com/.well-known/assetlinks.json`（在真实移动签名包上线前）与任意不存在路径均真实返回 HTTP `404`（由 `public/404.html` 服务，而非首页 200）。

## 更新新版本发布清单

上游 `AA4C-ORG/AA4C` 发布新标签后（`check-releases` 每日自动巡检也会提示）：

1. 在主仓隔离环境导出新版本 `aa4c commands --json` 写入 `static/agents/<tag>/commands.json`，补齐 `data/labels.zh.json` 中文短标题并更新 `static/agents/<tag>/tasks.json`；
2. 核对三平台压缩包字节数、GitHub digest 与 `.sha256` 写入 `static/releases/<tag>.json`；
3. 更新 `static/agents/index.json` 的 `preview`（或 `stable`）指针；
4. 本地跑通 `bash scripts/build-pages.sh` 与 `python3 scripts/sync_releases.py --check-upstream`，经 PR 审阅合并到 `main` 自动触发部署。
