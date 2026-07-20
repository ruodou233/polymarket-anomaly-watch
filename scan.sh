#!/bin/bash
# AgentOps polymarket-watch — 受控一键扫描：固定覆盖扫描 → 落盘 → 机械候选筛选
# 目的：把翻页/分类/关键词抓取与 jq 筛选收敛为单一受控入口，消除无人值守运行中
#       模型自由拼 Bash 触发权限弹窗的根因；数据落盘固定目录，供只读子代理读取。
# 覆盖范围（固定，非全量）：总榜前 600（volume24hr 降序，100/页×6，API 单页上限 100）
#       + Politics/Technology 各前 200（100/页×2）+ 13 个固定关键词搜索
#       （limit_per_type=20，宽词可能截断）。
# 用法：scan.sh [--run-id <id>]（关键词集固定在脚本内。--run-id 用于与 state.sh 的 run 绑定：
#       定时任务传入 state.sh start 输出的 run_id，数据目录/manifest 与状态文件同 ID 可互相对账；
#       省略时自造独立 ID（standalone，人工排障场景））
# 输出：stdout 最后一行为本次运行数据目录路径（按日期+run_id 隔离，同日重跑互不覆盖）；
#       目录内含各批次原始 JSON、all.json、candidates.json、near-candidates.json、
#       unscored.json（缺 oneDayPriceChange 未参与数值筛选的市场）、scan-meta.json（source manifest）
# 维护者参考：设计理由与历次审查记录见 cross-review/done/，任务运行时无需读取。
set -euo pipefail
shopt -s nullglob

# 经 symlink 入口（~/.local/bin/agentops-polymarket-*）调用时须先解析实体路径，否则 $0 的目录
# 是 symlink 所在目录，找不到同目录辅助文件；解析失败显式终止，不静默回退到当前工作目录
SCRIPT_PATH="$(readlink -f "$0")" || { echo "scan.sh error: 无法解析脚本实体路径：$0" >&2; exit 1; }
DIR="$(dirname "$SCRIPT_PATH")"
# POLYMARKET_STATE_ROOT 环境变量仅供测试沙箱覆盖，默认不变
STATE_ROOT="${POLYMARKET_STATE_ROOT:-$HOME/Library/Application Support/AgentOpsRuntime/repo/automations/state}"
STATE_DIR="$STATE_ROOT/polymarket-watch-data"
DATE="$(date +%F)"
RUN_ID=""
if [[ $# -gt 0 ]]; then
  # 严格参数：仅接受 --run-id <id>（防拼错参数静默落入 standalone 模式）
  [[ $# -eq 2 && "$1" == "--run-id" ]] || { echo "scan.sh error: 仅接受 --run-id <id> 或无参调用，收到: $*" >&2; exit 1; }
  RUN_ID="$2"
  [[ "$RUN_ID" =~ ^[A-Za-z0-9_-]{4,64}$ ]] || { echo "scan.sh error: --run-id 只允许 4-64 位字母数字_-，收到: $RUN_ID" >&2; exit 1; }
  # run 对账（2026-07-11 实施后审查修复）：走 state.sh assert-running 唯一读取入口（单次读+schema
  # 校验），核验 --run-id 为当前 running 的 run；数据目录日期取状态启动日（防跨午夜分叉）
  if ! ST_OUT="$(POLYMARKET_STATE_DIR="$STATE_ROOT" "$DIR/state.sh" assert-running "$RUN_ID" 2>&1)"; then
    echo "scan.sh error: run 对账失败——${ST_OUT}" >&2; exit 1
  fi
  sdate="$(sed -n 's/^date=//p' <<< "$ST_OUT")"
  [[ -n "$sdate" && "$sdate" != "-" ]] && DATE="$sdate"
else
  echo "scan.sh warning: standalone 模式（未传 --run-id，不与状态文件对账）——仅限人工排障" >&2
  RUN_ID="$(date +%H%M%S)-$$"
fi
OUT="$STATE_DIR/$DATE/run-$RUN_ID"
mkdir -p "$OUT"

# --- 并发锁（互斥靠 mkdir/mv 原子操作；pid/run_id 为属主元数据）---
LOCK="$STATE_ROOT/.scan.lock"
acquire_lock() {
  mkdir "$LOCK" 2>/dev/null || return 1
  printf '%s\n' "$$" > "$LOCK/pid"
  printf '%s\n' "$RUN_ID" > "$LOCK/run_id"
}
release_lock() {
  [[ -d "$LOCK" ]] || return 0
  [[ "$(cat "$LOCK/pid" 2>/dev/null || true)" == "$$" ]] || return 0
  [[ "$(cat "$LOCK/run_id" 2>/dev/null || true)" == "$RUN_ID" ]] || return 0
  rm -rf "$LOCK"
}
if ! acquire_lock; then
  oldpid="$(cat "$LOCK/pid" 2>/dev/null || true)"
  if [[ -n "$oldpid" ]] && kill -0 "$oldpid" 2>/dev/null; then
    echo "scan.sh error: 另一实例正在运行（pid $oldpid），退出" >&2
    exit 1
  fi
  # 陈锁：原子 mv 隔离（多个竞争者只有一个 mv 成功），复核属主已死后再删
  Q="$LOCK.stale.$RUN_ID"
  if mv "$LOCK" "$Q" 2>/dev/null; then
    qpid="$(cat "$Q/pid" 2>/dev/null || true)"
    if [[ -n "$qpid" ]] && kill -0 "$qpid" 2>/dev/null; then
      # 极窄竞态：属主其实存活，归还锁并退出
      mv "$Q" "$LOCK" 2>/dev/null || rm -rf "$Q"
      echo "scan.sh error: 锁属主仍存活（pid $qpid），退出" >&2
      exit 1
    fi
    rm -rf "$Q"
  fi
  acquire_lock || { echo "scan.sh error: 清陈锁后仍无法获取锁（另一竞争者已接管）" >&2; exit 1; }
fi
trap release_lock EXIT

# 关键词集固定（覆盖 AI 大厂/芯片/监管/政治，search API 只允许字母数字空格._-）
KEYWORDS=(OpenAI Anthropic Nvidia AI Google Meta Microsoft semiconductor chip
          "export controls" regulation tariff election)

COVERAGE="固定覆盖扫描：总榜前600（volume24hr 降序，100/页×6）+ Politics/Technology 各前200（100/页×2）+ 13 固定关键词搜索（limit_per_type=20，宽词可能截断）"
FAILED_SEARCHES=()
SOURCES_JSONL="$OUT/.sources.jsonl"
: > "$SOURCES_JSONL"

# 拍平后的 market 数（manifest 的 count 统一口径）
market_count() {
  jq '[ if type == "object" then ([.events[]?.markets[]?] + [.markets[]?]) else . end ]
      | flatten | map(select(type == "object")) | length' "$1"
}

record_source() { # $1=name $2=ok(true/false) $3=count $4=error(空=null)
  jq -cn --arg name "$1" --argjson ok "$2" --argjson count "$3" --arg error "$4" \
    '{name: $name, ok: $ok, count: $count, error: (if $error == "" then null else $error end)}' \
    >> "$SOURCES_JSONL"
}

# fetch_to <源名> <输出文件> <fetch.sh 参数...>：临时文件原子写，失败不留半截文件
fetch_to() {
  local name="$1" dest="$2"; shift 2
  local tmp="$dest.part"
  if "$DIR/fetch.sh" "$@" > "$tmp"; then
    mv "$tmp" "$dest"
    record_source "$name" true "$(market_count "$dest")" ""
    return 0
  else
    rm -f "$tmp"
    record_source "$name" false 0 "fetch 失败"
    return 1
  fi
}

# 总榜前 600：100/页×6（API 单页上限 100）——失败即整体失败
fetch_to markets-000 "$OUT/markets-000.json" markets "" 0
fetch_to markets-100 "$OUT/markets-100.json" markets "" 100
fetch_to markets-200 "$OUT/markets-200.json" markets "" 200
fetch_to markets-300 "$OUT/markets-300.json" markets "" 300
fetch_to markets-400 "$OUT/markets-400.json" markets "" 400
fetch_to markets-500 "$OUT/markets-500.json" markets "" 500
# 分类榜各前 200（Politics=2，Technology=22；tag_slug 会被 API 静默忽略）——失败即整体失败
fetch_to tag-politics-000   "$OUT/tag-politics-000.json"   markets 2 0
fetch_to tag-politics-100   "$OUT/tag-politics-100.json"   markets 2 100
fetch_to tag-technology-000 "$OUT/tag-technology-000.json" markets 22 0
fetch_to tag-technology-100 "$OUT/tag-technology-100.json" markets 22 100

# 关键词搜索：单个失败不中断，记入 manifest 供下游标注召回缺口
for kw in "${KEYWORDS[@]}"; do
  safe="$(printf '%s' "$kw" | tr -c 'A-Za-z0-9._-\n' '_')"
  fetch_to "search-$safe" "$OUT/search-$safe.json" search "$kw" \
    || { FAILED_SEARCHES+=("$kw"); echo "scan.sh warn: search '$kw' 失败，已跳过" >&2; }
done

# 合并去重。输入顺序 markets → tag → search：merge.jq 按"先出现的非空字段优先"，
# 榜单批次价格字段不被 search 覆盖，search 的 event 上下文仍可补入。
# nullglob 已开：全部 search 失败时数组仍含 10 个必需批次文件，不落入裸 glob。
inputs=("$OUT"/markets-*.json "$OUT"/tag-*.json "$OUT"/search-*.json)
jq -cs -f "$DIR/merge.jq" "${inputs[@]}" > "$OUT/all.json"

# 分类标签 slug 表（两页合并，隐藏文件名避开上面的 tag-*.json glob）
jq -cs 'add' "$OUT"/tag-politics-*.json   > "$OUT/.tag-politics-all.json"
jq -cs 'add' "$OUT"/tag-technology-*.json > "$OUT/.tag-technology-all.json"

# 领域词（英文题面匹配，含大厂/芯片/监管/政治，供近阈值候选筛选用）
DOMAIN_RE='(?i)\b(AI\b|artificial intelligence|GPT|LLM|OpenAI|Anthropic|Claude|Gemini|DeepMind|Nvidia|Google|Alphabet|Meta|Microsoft|Apple|Amazon|chip|semiconductor|TSMC|export control|regulat|antitrust|election|president|congress|senate|tariff|sanction|geopolit|bill|act\b)'

jq -c -f "$DIR/filter.jq" \
      --slurpfile pol "$OUT/.tag-politics-all.json" --slurpfile tech "$OUT/.tag-technology-all.json" \
      --arg domainRe "$DOMAIN_RE" \
      "$OUT/all.json" > "$OUT/.split.tmp"
jq -c '.hard'     "$OUT/.split.tmp" > "$OUT/candidates.json"
jq -c '.near'     "$OUT/.split.tmp" > "$OUT/near-candidates.json"
jq -c '.unscored' "$OUT/.split.tmp" > "$OUT/unscored.json"
rm -f "$OUT/.split.tmp" "$OUT/.tag-politics-all.json" "$OUT/.tag-technology-all.json"

# scan-meta.json：source manifest + 覆盖描述 + 数量（供报告覆盖说明直接引用）
jq -cn --arg date "$DATE" --arg runId "$RUN_ID" --arg coverage "$COVERAGE" \
      --slurpfile sources_raw "$SOURCES_JSONL" \
      --argjson total "$(jq length "$OUT/all.json")" \
      --argjson hard  "$(jq length "$OUT/candidates.json")" \
      --argjson near  "$(jq length "$OUT/near-candidates.json")" \
      --argjson unscored "$(jq length "$OUT/unscored.json")" \
      --argjson unscoredEv "$(jq '[.[] | select(.eventTitle != null)] | length' "$OUT/unscored.json")" \
      --arg keywords "$(printf '%s\n' "${KEYWORDS[@]}")" \
      --arg failed   "$(printf '%s\n' "${FAILED_SEARCHES[@]:-}")" '
  {date: $date, runId: $runId, coverage: $coverage, sources: $sources_raw,
   totalMarkets: $total, scorableMarkets: ($total - $unscored),
   unscoredMarkets: $unscored, unscoredWithEventTitle: $unscoredEv,
   hardCandidates: $hard, nearCandidates: $near,
   keywords: ($keywords | split("\n") | map(select(length > 0))),
   failedSearches: ($failed | split("\n") | map(select(length > 0)))}
' > "$OUT/scan-meta.json"
rm -f "$SOURCES_JSONL"

echo "scan.sh: 固定覆盖扫描完成——市场 $(jq length "$OUT/all.json")（未参与数值筛选 $(jq length "$OUT/unscored.json")），硬候选 $(jq length "$OUT/candidates.json")，近阈值领域候选 $(jq length "$OUT/near-candidates.json")，搜索失败 ${#FAILED_SEARCHES[@]} 个" >&2
echo "$OUT"
