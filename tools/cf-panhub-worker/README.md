# Plozz 免代理搜盘聚合 Worker（Cloudflare Workers）

让大陆无代理网络下也能聚合查询 `quark4k`、`squark` 与公开 Telegram 频道，接口兼容 `fish2018/pansou` 和 Plozz 内置的 `PanSou API`（`POST` / `GET /api/search`）。

## 1. 部署步骤

```bash
cd tools/cf-panhub-worker
npx wrangler login
npx wrangler deploy
```

（可选）开启访问鉴权，防止接口被公开蹭流量：

```bash
npx wrangler secret put API_TOKEN
```

## 2. 绑定自定义域名（大陆直连更稳）

`*.workers.dev` 在部分宽带下可能超时，建议在 Cloudflare 控制台：
**Workers & Pages -> `plozz-pan-proxy` -> Settings -> Domains & Routes -> Add -> Custom Domain**，绑定一个自己的域名（例如 `pan.example.com`）。

## 3. 在 Plozz 中接入

打开 Plozz -> **搜盘设置 -> 添加搜索源**：
- 类型：`PanSou API`
- 地址：`https://你的域名`（或 `https://plozz-pan-proxy.你的子域.workers.dev`，无需手动拼 `/api/search`）
- Token：若配置了 `API_TOKEN`，填入同一个值

Plozz 会自动将非 TG 源排在 **Tier 0** 最先并发请求。

## 4. 环境变量说明

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `MAX_TG_CHANNELS` | `24` | 单次聚合抓取的 TG 频道数（CF 免费版单请求上限 50 subrequests，加上 2 个 Web API 建议 `<= 40`） |
| `CACHE_TTL_SECONDS` | `300` | Cloudflare 边缘缓存秒数，命中缓存时 0 subrequest |
| `TG_CHANNELS` | 内置精选清单 | 逗号分隔覆盖默认 TG 频道列表 |
| `API_TOKEN`（Secret） | 空（不鉴权） | 可选接口密钥，使用 SHA-256 + `timingSafeEqual` 校验 |

## 5. 自测

```bash
curl https://你的域名/health
curl -X POST https://你的域名/api/search \
  -H "Content-Type: application/json" \
  -d '{"kw":"三体","res":"merge"}'
```
