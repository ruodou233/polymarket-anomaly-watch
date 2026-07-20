#!/bin/bash
# AgentOps polymarket-watch — 受控 Gamma API 抓取脚本
# 用途：Polymarket 定时任务的确定性数据主路径（替代 WebFetch，不依赖 harness 权限流）。
# 设计约束（2026-07-04 Codex 跨公司审查必改项）：
#   固定 host、参数白名单、超时、重试、HTTP 状态检查、JSON 校验、字段裁剪、输出体积上限。
#
# 用法：
#   fetch.sh markets [tag_id] [offset]   # 抓市场列表，按 volume24hr 降序，limit 固定 100
#                                        # （API 对更大 limit 静默截断为 100，2026-07-08 实测）
#   fetch.sh search <query>              # 关键词搜索 events/markets
set -euo pipefail

HOST="https://gamma-api.polymarket.com"
CURL=(curl -sS --fail --max-time 30 --retry 2 --retry-delay 3)
MAX_BYTES=400000   # 裁剪后输出上限，防撑爆调用方上下文

die() { echo "fetch.sh error: $*" >&2; exit 1; }

mode="${1:-}"
case "$mode" in
  markets)
    tag_id="${2:-}"
    offset="${3:-0}"
    [[ "$offset" =~ ^[0-9]{1,4}$ ]] || die "offset 必须是 0-9999 的数字，收到: $offset"
    url="$HOST/markets?closed=false&order=volume24hr&ascending=false&limit=100&offset=$offset"
    if [[ -n "$tag_id" ]]; then
      [[ "$tag_id" =~ ^[0-9]{1,5}$ ]] || die "tag_id 必须是数字，收到: $tag_id"
      url="$url&tag_id=$tag_id"
    fi
    # jq 同时完成 JSON 校验（解析失败即退出非零）和字段裁剪
    out="$("${CURL[@]}" "$url" | jq -c '[.[] | {question, outcomePrices, oneDayPriceChange, volume24hr, liquidity, slug}]')" \
      || die "抓取或解析失败: $url"
    ;;
  search)
    query="${2:-}"
    [[ -n "$query" ]] || die "search 模式需要 query 参数"
    [[ "$query" =~ ^[A-Za-z0-9\ ._-]{1,60}$ ]] || die "query 只允许字母数字空格._-（≤60字符），收到: $query"
    # jq -rn @uri 做 URL 编码，避免手拼
    q="$(jq -rn --arg q "$query" '$q|@uri')"
    url="$HOST/public-search?q=$q&limit_per_type=20"
    # market 附父 event 上下文（eventSlug/eventTitle，供链接构造与领域命中）。
    # public-search 当前仅返回 events+pagination（2026-07-07 实测 q=OpenAI/Anthropic），
    # 顶层 markets 解析为防 schema 漂移的兼容位。
    out="$("${CURL[@]}" "$url" | jq -c '{
      events: [.events[]? | . as $e | {title, slug,
        markets: [.markets[]? | {question, outcomePrices, oneDayPriceChange, volume24hr, liquidity, slug,
                                 eventSlug: $e.slug, eventTitle: $e.title}]}],
      markets: [.markets[]? | {question, outcomePrices, oneDayPriceChange, volume24hr, liquidity, slug,
                               eventSlug: null, eventTitle: null}]}')" \
      || die "搜索或解析失败: $url"
    ;;
  *)
    die "用法: fetch.sh markets [tag_id] [offset] | fetch.sh search <query>"
    ;;
esac

size=${#out}
(( size <= MAX_BYTES )) || die "输出 ${size} 字节超过上限 ${MAX_BYTES}，请缩小请求范围（加 tag_id 或减少翻页）"
printf '%s\n' "$out"
