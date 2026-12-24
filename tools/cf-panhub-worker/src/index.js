/**
 * Plozz no-proxy pan search aggregator for Cloudflare Workers.
 * Compatible with fish2018/pansou & Plozz PanResourceAggregator (/api/search).
 *
 * Security:
 * - Set optional API_TOKEN via `wrangler secret put API_TOKEN`.
 * - Clients send `Authorization: Bearer <token>` or `X-API-Key: <token>`.
 *
 * Free-tier budget:
 * - Cloudflare Workers free plan allows 50 subrequests per invocation.
 * - Default MAX_TG_CHANNELS=24 + 2 web APIs = 26 subrequests max (plus Cache API).
 */

const DEFAULT_TG_CHANNELS = [
  // Core high-hit Quark / Aliyun / Baidu / 115 / 123 / Xunlei / UC / 189 / 139
  "TG654TG",
  "tgbokee",
  "leoziyuan",
  "WPpindao",
  "kduanju",
  "kuyupan",
  "Aliyun_4K_Movies",
  "ucquark",
  "Netdisk_Movies",
  "vip115hot",
  "yydf_hzl",
  "phzvip",
  "yunpanx",
  "XiangxiuNBB",
  "bdwpzhpd",
  "wp123zy",
  "shareAliyun",
  "dianying4k",
  "Quark_Movies",
  "Lsp115",
  "Channel_Shares_115",
  "yp123pan",
  "yunpanxunlei",
  "Baidu_netdisk",
  // Extended pool (used when MAX_TG_CHANNELS is raised or filtered via cloud_types)
  "tianyifc",
  "yunpan189",
  "yunpan139",
  "ucwpzy",
  "yunpanuc",
  "yunpanquark",
  "quark_res",
  "yoyokuakeduanju",
  "kuakedongman",
  "QukanMovie",
  "douerpan",
  "baidyunpan",
  "baicaoZY",
  "PanjClub",
  "gotopan",
  "peccxinpd",
  "seedhub_pro",
  "SharePanFilms",
  "FLMdongtianfudi",
  "gimy115iso",
  "regeng115",
  "xx123pan",
  "jzmm_123pan",
  "regeng123",
  "pxyunpanxunlei",
  "XunLeiPinDao",
  "ucshare",
  "Q66Share",
  "QuarkFree",
  "wpan8",
  "gokuapan",
  "tgsearchers7",
  "Panzi88com",
  "youxigs",
];

const SHARE_URL_REGEX =
  /https?:\/\/(?:pan\.quark\.cn\/s\/[A-Za-z0-9]+|pan\.baidu\.com\/s\/[A-Za-z0-9_-]+|www\.alipan\.com\/s\/[A-Za-z0-9]+|www\.aliyundrive\.com\/s\/[A-Za-z0-9]+|115(?:cdn)?\.com\/s\/[A-Za-z0-9]+|anxia\.com\/s\/[A-Za-z0-9]+|(?:www\.)?123(?:pan|684|865|912)\.com\/s\/[A-Za-z0-9_-]+|cloud\.189\.cn\/(?:t\/[A-Za-z0-9]+|web\/share\?code=[A-Za-z0-9]+)|yun\.139\.com\/shareweb\/#\/w\/i\/[A-Za-z0-9]+|pan\.xunlei\.com\/s\/[A-Za-z0-9_-]+|drive\.uc\.cn\/s\/[A-Za-z0-9]+|mypikpak\.com\/s\/[A-Za-z0-9_-]+)(?:\?[^\s"'<>]*)?|magnet:\?xt=urn:btih:[A-Za-z0-9]{32,40}/gi;

const CODE_REGEX = /(?:提取码|访问码|密码|口令|pwd|code)\s*[:：=]?\s*([A-Za-z0-9]{4,8})/i;
const MAX_RESPONSE_BYTES = 1_500_000;
const REQUEST_TIMEOUT_MS = 4_500;
const CONCURRENCY = 10;

const UA =
  "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1";

function jsonResponse(body, status = 200, extraHeaders = {}) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Access-Control-Allow-Origin": "*",
      "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
      "Access-Control-Allow-Headers": "Content-Type, Authorization, X-API-Key",
      ...extraHeaders,
    },
  });
}

async function timingSafeTokenEqual(provided, expected) {
  const enc = new TextEncoder();
  const [a, b] = await Promise.all([
    crypto.subtle.digest("SHA-256", enc.encode(provided)),
    crypto.subtle.digest("SHA-256", enc.encode(expected)),
  ]);
  return crypto.subtle.timingSafeEqual(a, b);
}

async function verifyAuth(request, env) {
  const expected = (env.API_TOKEN || "").trim();
  if (!expected) return true;
  const authHeader = request.headers.get("Authorization") || "";
  const bearer = authHeader.toLowerCase().startsWith("bearer ")
    ? authHeader.slice(7).trim()
    : "";
  const apiKey = (request.headers.get("X-API-Key") || "").trim();
  const candidate = bearer || apiKey;
  if (!candidate) return false;
  return timingSafeTokenEqual(candidate, expected);
}

async function readBoundedText(response, maxBytes = MAX_RESPONSE_BYTES) {
  if (!response.body) return "";
  const reader = response.body.getReader();
  const chunks = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      total += value.byteLength;
      if (total > maxBytes) {
        chunks.push(value.subarray(0, Math.max(0, value.byteLength - (total - maxBytes))));
        await reader.cancel();
        break;
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  const merged = new Uint8Array(Math.min(total, maxBytes));
  let offset = 0;
  for (const chunk of chunks) {
    merged.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return new TextDecoder("utf-8", { fatal: false }).decode(merged);
}

function classifyCloudType(rawUrl) {
  const lower = rawUrl.toLowerCase();
  if (lower.includes("pan.quark.cn")) return "quark";
  if (lower.includes("pan.baidu.com")) return "baidu";
  if (lower.includes("alipan.com") || lower.includes("aliyundrive.com")) return "aliyun";
  if (lower.includes("115.com") || lower.includes("115cdn.com") || lower.includes("anxia.com")) return "115";
  if (/123(?:pan|684|865|912)\.com/.test(lower)) return "123";
  if (lower.includes("cloud.189.cn")) return "tianyi";
  if (lower.includes("yun.139.com")) return "mobile";
  if (lower.includes("pan.xunlei.com")) return "xunlei";
  if (lower.includes("drive.uc.cn")) return "uc";
  if (lower.includes("mypikpak.com")) return "pikpak";
  if (lower.startsWith("magnet:")) return "magnet";
  return "other";
}

function decodeHtmlEntities(input) {
  return input
    .replace(/&amp;/g, "&")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'")
    .replace(/&#x27;/gi, "'")
    .replace(/&nbsp;/g, " ");
}

function expandAnchorHrefs(html) {
  return html.replace(
    /<a\b[^>]*\bhref\s*=\s*["'](https?:\/\/[^"']+)["'][^>]*>([\s\S]*?)<\/a>/gi,
    (_, href, inner) => {
      const decodedHref = decodeHtmlEntities(href);
      const decodedInner = decodeHtmlEntities(inner);
      if (decodedInner.includes(decodedHref)) return inner;
      return `${inner} ${decodedHref} `;
    },
  );
}

function stripTags(html) {
  return decodeHtmlEntities(html.replace(/<br\s*\/?>/gi, " ").replace(/<[^>]+>/g, " "))
    .replace(/\s+/g, " ")
    .trim();
}

function extractPassword(text, rawUrl) {
  try {
    if (!rawUrl.startsWith("magnet:")) {
      const parsed = new URL(rawUrl);
      const qPwd = parsed.searchParams.get("pwd") || parsed.searchParams.get("password");
      if (qPwd && /^[A-Za-z0-9]{4,8}$/.test(qPwd)) return qPwd;
    }
  } catch {
    // ignore malformed URL query
  }
  const match = text.match(CODE_REGEX);
  return match ? match[1] : "";
}

function canonicalKey(rawUrl) {
  const lower = rawUrl.toLowerCase();
  if (lower.startsWith("magnet:")) {
    const m = lower.match(/btih:([a-z0-9]{32,40})/);
    return m ? `magnet:${m[1]}` : lower;
  }
  try {
    const u = new URL(rawUrl);
    const host = u.hostname.toLowerCase();
    const surl = u.searchParams.get("surl");
    if (surl) {
      return `${host}/s/${surl}`;
    }
    const cleanPath = u.pathname.replace(/\/+$/, "");
    const hash = host === "yun.139.com" ? u.hash : "";
    return `${host}${cleanPath}${hash}`;
  } catch {
    return lower;
  }
}

function extractLinksFromText(rawText, sourceName, fallbackTitle, datetime = "") {
  const text = decodeHtmlEntities(rawText);
  const matches = [...text.matchAll(new RegExp(SHARE_URL_REGEX.source, "gi"))];
  const globalCode = matches.length === 1 ? extractPassword(text, matches[0][0]) : "";
  const results = [];
  const seenLocal = new Set();
  for (let i = 0; i < matches.length; i += 1) {
    const m = matches[i];
    const raw = m[0];
    const url = raw.replace(/[),.;\]。，；】）]+$/, "");
    const key = canonicalKey(url);
    if (seenLocal.has(key)) continue;
    seenLocal.add(key);
    const type = classifyCloudType(url);
    if (type === "other") continue;
    const tailStart = (m.index ?? 0) + raw.length;
    const nextStart = i + 1 < matches.length ? (matches[i + 1].index ?? text.length) : text.length;
    const tailEnd = Math.min(nextStart, tailStart + 48);
    const localCode = extractPassword(text.slice(tailStart, tailEnd), url) || globalCode;
    const note = (fallbackTitle || text).slice(0, 160).trim();
    results.push({
      url,
      type,
      note,
      password: localCode,
      source: sourceName,
      datetime,
    });
  }
  return results;
}

async function fetchTelegramChannel(channel, query) {
  const url = `https://t.me/s/${encodeURIComponent(channel)}?q=${encodeURIComponent(query)}`;
  const resp = await fetch(url, {
    headers: { "User-Agent": UA, Accept: "text/html" },
    signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
  });
  if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
  const html = await readBoundedText(resp);
  const blocks = html.split('<div class="tgme_widget_message_wrap').slice(1);
  const items = [];
  for (const block of blocks) {
    const startIdx = block.indexOf("tgme_widget_message_text");
    if (startIdx === -1) continue;
    const tagEnd = block.indexOf(">", startIdx);
    if (tagEnd === -1) continue;
    const remainder = block.slice(tagEnd + 1);
    // Cut at message footer/info instead of first </div> so nested <div> tags never truncate links.
    const candidates = [
      remainder.indexOf("tgme_widget_message_footer"),
      remainder.indexOf("tgme_widget_message_reactions"),
      remainder.indexOf("tgme_widget_message_info"),
    ].filter((idx) => idx !== -1);
    const bodyHtml = candidates.length > 0 ? remainder.slice(0, Math.min(...candidates)) : remainder;
    const timeMatch = block.match(/datetime="([^"]+)"/i);
    const datetime = timeMatch ? timeMatch[1] : "";
    const plain = stripTags(expandAnchorHrefs(bodyHtml));
    const title = plain.slice(0, 100);
    items.push(...extractLinksFromText(plain, `tg:${channel}`, title, datetime));
  }
  return items;
}

async function fetchQuark4K(query) {
  const url = `https://quark4k.com/api/discussions?filter[q]=${encodeURIComponent(query)}&include=firstPost&page[limit]=20`;
  const resp = await fetch(url, {
    headers: { "User-Agent": UA, Accept: "application/json" },
    signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
  });
  if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
  const raw = await readBoundedText(resp);
  const json = JSON.parse(raw);
  const discussions = Array.isArray(json.data) ? json.data : [];
  const included = Array.isArray(json.included) ? json.included : [];
  const posts = new Map();
  for (const inc of included) {
    if (inc?.type === "posts" && inc.id) posts.set(String(inc.id), inc);
  }
  const items = [];
  for (const d of discussions) {
    const title = d?.attributes?.title || "";
    const createdAt = d?.attributes?.createdAt || "";
    const postId = d?.relationships?.firstPost?.data?.id;
    const contentHtml = postId ? posts.get(String(postId))?.attributes?.contentHtml || "" : "";
    const plain = stripTags(expandAnchorHrefs(contentHtml));
    const combined = `${title}\n${plain}`;
    items.push(...extractLinksFromText(combined, "web:quark4k", title, createdAt));
  }
  return items;
}

async function fetchSquark(query) {
  const url = `https://squark.cc.cd/api/search?kw=${encodeURIComponent(query)}`;
  const resp = await fetch(url, {
    headers: { "User-Agent": UA, Accept: "application/json" },
    signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
  });
  if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
  const raw = await readBoundedText(resp);
  const json = JSON.parse(raw);
  const list = Array.isArray(json?.data)
    ? json.data
    : Array.isArray(json?.results)
      ? json.results
      : Array.isArray(json?.list)
        ? json.list
        : [];
  const items = [];
  for (const entry of list) {
    const title = entry?.title || entry?.name || entry?.note || "";
    const datetime = entry?.datetime || entry?.date || "";
    const directUrl = entry?.url || entry?.link || entry?.share_url || "";
    if (directUrl) {
      const type = classifyCloudType(directUrl);
      if (type !== "other") {
        items.push({
          url: directUrl,
          type,
          note: String(title).slice(0, 160),
          password: String(entry?.password || entry?.pwd || extractPassword(String(title), directUrl) || ""),
          source: "web:squark",
          datetime: String(datetime),
        });
      }
    }
    if (entry?.content || Array.isArray(entry?.links)) {
      const extra = [entry.content || "", ...(entry.links || []).map((l) => (typeof l === "string" ? l : l?.url || ""))].join("\n");
      items.push(...extractLinksFromText(extra, "web:squark", String(title), String(datetime)));
    }
  }
  return items;
}

async function runWithConcurrency(tasks, limit) {
  const results = [];
  let index = 0;
  async function worker() {
    while (index < tasks.length) {
      const current = index;
      index += 1;
      try {
        const value = await tasks[current]();
        results.push({ ok: true, value });
      } catch (err) {
        results.push({ ok: false, error: err instanceof Error ? err.message : String(err) });
      }
    }
  }
  const workers = Array.from({ length: Math.min(limit, tasks.length) }, () => worker());
  await Promise.all(workers);
  return results;
}

function getChannelList(env) {
  const custom = (env.TG_CHANNELS || "").trim();
  const base = custom
    ? custom
        .split(",")
        .map((s) => s.trim())
        .filter(Boolean)
    : DEFAULT_TG_CHANNELS;
  const maxParsed = Number.parseInt(env.MAX_TG_CHANNELS || "24", 10);
  const maxCount = Number.isFinite(maxParsed) ? Math.max(0, Math.min(maxParsed, 45)) : 24;
  return base.slice(0, maxCount);
}

function normalizeCloudFilter(raw) {
  if (!raw) return new Set();
  const list = Array.isArray(raw) ? raw : String(raw).split(",");
  return new Set(list.map((s) => String(s).trim().toLowerCase()).filter(Boolean));
}

function mergeResults(rawItems, cloudFilter) {
  const byKey = new Map();
  for (const item of rawItems) {
    if (cloudFilter.size > 0 && !cloudFilter.has(item.type)) continue;
    const key = canonicalKey(item.url);
    const existing = byKey.get(key);
    if (!existing) {
      byKey.set(key, item);
      continue;
    }
    if (!existing.password && item.password) existing.password = item.password;
    if (!existing.datetime && item.datetime) existing.datetime = item.datetime;
    if (item.note.length > existing.note.length) existing.note = item.note;
  }
  const mergedByType = {};
  for (const item of byKey.values()) {
    if (!mergedByType[item.type]) mergedByType[item.type] = [];
    mergedByType[item.type].push({
      url: item.url,
      password: item.password || "",
      note: item.note,
      datetime: item.datetime || "",
      source: item.source,
    });
  }
  return { total: byKey.size, mergedByType };
}

async function parseSearchParams(request) {
  if (request.method === "POST") {
    const raw = await readBoundedText(request, 16_384);
    const body = raw ? JSON.parse(raw) : {};
    return {
      kw: String(body.kw || body.q || "").trim(),
      cloudFilter: normalizeCloudFilter(body.cloud_types),
    };
  }
  const url = new URL(request.url);
  return {
    kw: String(url.searchParams.get("kw") || url.searchParams.get("q") || "").trim(),
    cloudFilter: normalizeCloudFilter(url.searchParams.get("cloud_types")),
  };
}

export default {
  async fetch(request, env, ctx) {
    if (request.method === "OPTIONS") {
      return jsonResponse({}, 204);
    }

    const url = new URL(request.url);
    if (url.pathname === "/health" || url.pathname === "/") {
      const channels = getChannelList(env);
      return jsonResponse({
        status: "ok",
        service: "plozz-pan-proxy",
        channels: channels.length,
        webSources: 2,
      });
    }

    if (url.pathname !== "/api/search") {
      return jsonResponse({ code: 404, message: "not found" }, 404);
    }

    if (request.method !== "GET" && request.method !== "POST") {
      return jsonResponse({ code: 405, message: "method not allowed" }, 405);
    }

    const authorized = await verifyAuth(request, env);
    if (!authorized) {
      return jsonResponse({ code: 401, message: "unauthorized" }, 401);
    }

    let params;
    try {
      params = await parseSearchParams(request);
    } catch {
      return jsonResponse({ code: 400, message: "invalid request body" }, 400);
    }

    if (!params.kw || params.kw.length > 100) {
      return jsonResponse({ code: 400, message: "missing or invalid kw" }, 400);
    }

    const startedAt = Date.now();
    const filterKey = [...params.cloudFilter].sort().join(",");
    const parsedTTL = Number.parseInt(env.CACHE_TTL_SECONDS ?? "300", 10);
    const cacheTTL = Number.isFinite(parsedTTL) ? Math.max(0, parsedTTL) : 300;
    const cacheUrl = new URL("https://plozz-pan-cache.internal/search");
    cacheUrl.searchParams.set("kw", params.kw.toLowerCase());
    cacheUrl.searchParams.set("types", filterKey);
    const cacheKey = new Request(cacheUrl.toString(), { method: "GET" });

    if (cacheTTL > 0) {
      const cached = await caches.default.match(cacheKey);
      if (cached) {
        return new Response(cached.body, {
          status: 200,
          headers: {
            "Content-Type": "application/json; charset=utf-8",
            "Access-Control-Allow-Origin": "*",
            "X-Cache": "HIT",
          },
        });
      }
    }

    const channels = getChannelList(env);
    const tasks = [
      () => fetchQuark4K(params.kw),
      () => fetchSquark(params.kw),
      ...channels.map((ch) => () => fetchTelegramChannel(ch, params.kw)),
    ];

    const outcomes = await runWithConcurrency(tasks, CONCURRENCY);
    const allItems = [];
    let okCount = 0;
    let failCount = 0;
    for (const outcome of outcomes) {
      if (outcome.ok) {
        okCount += 1;
        allItems.push(...outcome.value);
      } else {
        failCount += 1;
      }
    }

    const { total, mergedByType } = mergeResults(allItems, params.cloudFilter);
    const elapsedMs = Date.now() - startedAt;
    console.log(
      JSON.stringify({
        event: "pan_search",
        kw_len: params.kw.length,
        ok_sources: okCount,
        failed_sources: failCount,
        total_results: total,
        elapsed_ms: elapsedMs,
      }),
    );

    const payload = {
      code: 0,
      message: "success",
      data: {
        total,
        merged_by_type: mergedByType,
      },
    };

    const response = jsonResponse(payload, 200, {
      "Cache-Control": total > 0 && cacheTTL > 0 ? `public, max-age=${cacheTTL}` : "no-store",
      "X-Cache": "MISS",
      "X-Sources-OK": String(okCount),
      "X-Sources-Failed": String(failCount),
      "X-Elapsed-Ms": String(elapsedMs),
    });

    if (total > 0 && cacheTTL > 0) {
      ctx.waitUntil(caches.default.put(cacheKey, response.clone()));
    }

    return response;
  },
};
