#!/bin/bash
# polymarket-watch 测试：bash -n 前置 + merge.jq/filter.jq fixture 单测 +
# scan.sh 集成测试（fake fetch.sh + 沙箱 STATE_ROOT）+ 锁/陈锁 + state.sh 降级闭环。
# 用法：run-tests.sh（无参数；退出码非零即有用例失败）
set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
WATCH="$(cd "$DIR/.." && pwd)"
FX="$DIR/fixtures"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
ok()   { PASS=$((PASS+1)); echo "  ok - $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL - $1" >&2; }
check() { # $1=描述 $2=实际值 $3=期望值
  if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1（期望 $3，实际 $2）"; fi
}

echo "# 语法前置检查"
for s in "$WATCH/scan.sh" "$WATCH/fetch.sh" "$WATCH/state.sh"; do
  if bash -n "$s" 2>/dev/null; then ok "bash -n $(basename "$s")"; else bad "bash -n $(basename "$s")"; fi
done

DOMAIN_RE='(?i)\b(AI\b|artificial intelligence|GPT|LLM|OpenAI|Anthropic|Claude|Gemini|DeepMind|Nvidia|Google|Alphabet|Meta|Microsoft|Apple|Amazon|chip|semiconductor|TSMC|export control|regulat|antitrust|election|president|congress|senate|tariff|sanction|geopolit|bill|act\b)'

echo "# merge.jq"
jq -cs -f "$WATCH/merge.jq" \
  "$FX/fx-markets.json" "$FX/fx-tag-politics.json" "$FX/fx-tag-technology.json" \
  "$FX/fx-search.json" > "$TMP/all.json"

check "T9 同 slug 双来源合并后补入 eventTitle" \
  "$(jq -r '.[] | select(.slug=="m1-nvidia-6t") | .eventTitle' "$TMP/all.json")" \
  "Nvidia market cap milestones"
check "T9b 非空冲突时先出现的榜单值优先（0.10 不被 search 的 0.01 覆盖）" \
  "$(jq -r '.[] | select(.slug=="m1-nvidia-6t") | .oneDayPriceChange' "$TMP/all.json")" \
  "0.10"
check "T10 顶层 .markets 兼容（m9 进入 all.json）" \
  "$(jq -r '[.[] | select(.slug=="m9-chip-tariff")] | length' "$TMP/all.json")" \
  "1"
jq -cs -f "$WATCH/merge.jq" "$FX/fx-markets.json" > "$TMP/all-nosearch.json"
check "T7 无 search 文件时合并正常（7 条）" \
  "$(jq 'length' "$TMP/all-nosearch.json")" \
  "7"

echo "# filter.jq"
jq -c -f "$WATCH/filter.jq" \
  --slurpfile pol "$FX/fx-tag-politics.json" --slurpfile tech "$FX/fx-tag-technology.json" \
  --arg domainRe "$DOMAIN_RE" "$TMP/all.json" > "$TMP/split.json"
hard() { jq -r --arg s "$1" '[.hard[] | select(.slug==$s)] | length' "$TMP/split.json"; }
near() { jq -r --arg s "$1" '[.near[] | select(.slug==$s)] | length' "$TMP/split.json"; }

check "T1 硬候选（|Δ|=0.10）" "$(hard m1-nvidia-6t)" "1"
check "T2 近阈值+题面领域词入 near" "$(near m2-openai-gpt6)" "1"
check "T3 近阈值无领域相关被排除" "$(( $(near m3-paris-rain) + $(hard m3-paris-rain) ))" "0"
check "T4 停盘钉死市场被排除" "$(( $(near m4-pinned-old) + $(hard m4-pinned-old) ))" "0"
check "T5 数字字符串归一化后入 hard" "$(hard m5-anthropic-500b)" "1"
check "T6 多 outcome 且未钉死保留" "$(hard m6-chip-race)" "1"
check "T8 题面泛化但 eventTitle 命中入 near" "$(near m7-deal-close)" "1"
check "T8b 官方标签命中入 near（题面无领域词）" "$(near m10-tagged-politics)" "1"
check "T12 缺 oneDayPriceChange 进入 unscored 而非静默丢弃" \
  "$(jq -r '[.unscored[] | select(.slug=="m11-no-change")] | length' "$TMP/split.json")" \
  "1"
check "T12b 非字符串 question 不崩溃" \
  "$(echo '[{"slug":"x","question":123,"oneDayPriceChange":0.06,"volume24hr":10}]' \
     | jq -c -f "$WATCH/filter.jq" --slurpfile pol "$FX/fx-tag-technology.json" \
        --slurpfile tech "$FX/fx-tag-technology.json" --arg domainRe "$DOMAIN_RE" \
     | jq -r '.near | length')" \
  "0"

echo "# scan.sh 集成（fake fetch.sh + 沙箱 STATE_ROOT）"
IT="$TMP/it"; mkdir -p "$IT"
cp "$WATCH/scan.sh" "$WATCH/state.sh" "$WATCH/merge.jq" "$WATCH/filter.jq" "$IT/"
cat > "$IT/fetch.sh" <<'FAKE'
#!/bin/bash
mode="$1"
case "$mode" in
  markets)
    tag="${2:-}"; off="${3:-0}"
    if [[ -z "$tag" ]]; then
      printf '[{"question":"Will AI regulation pass?","slug":"im-%s","outcomePrices":"[\\"0.5\\",\\"0.5\\"]","oneDayPriceChange":0.09,"volume24hr":100,"liquidity":10}]\n' "$off"
    else
      echo '[]'
    fi ;;
  search)
    [[ "$2" == "Nvidia" ]] && exit 1
    echo '{"events":[{"title":"E","slug":"e1","markets":[{"question":"Unscored one","slug":"un-1","outcomePrices":null,"oneDayPriceChange":null,"volume24hr":null,"liquidity":null,"eventSlug":"e1","eventTitle":"E"}]}],"markets":[]}' ;;
esac
FAKE
chmod +x "$IT/fetch.sh" "$IT/scan.sh"
export POLYMARKET_STATE_ROOT="$IT/state"
OUT1="$("$IT/scan.sh" 2>/dev/null | tail -1)"
check "T13 集成运行成功且产出目录存在" "$([[ -d "$OUT1" ]] && echo yes)" "yes"
check "T13b sources manifest 共 23 个源（10 榜单 + 13 搜索）" \
  "$(jq '.sources | length' "$OUT1/scan-meta.json")" "23"
check "T13c failedSearches 记录失败关键词" \
  "$(jq -c '.failedSearches' "$OUT1/scan-meta.json")" '["Nvidia"]'
check "T13d 硬候选 6 条（im-0..im-500）" \
  "$(jq 'length' "$OUT1/candidates.json")" "6"
check "T13e unscored 1 条且计数入 meta" \
  "$(jq -r '[.unscoredMarkets, .unscoredWithEventTitle] | join(",")' "$OUT1/scan-meta.json")" "1,1"
check "T13f meta 关键字段齐全" \
  "$(jq -r 'if (.coverage and .runId and .scorableMarkets != null and .sources) then "yes" else "no" end' "$OUT1/scan-meta.json")" "yes"
OUT2="$("$IT/scan.sh" 2>/dev/null | tail -1)"
check "T14 同日重跑独立 run 目录（不覆盖前一轮）" \
  "$([[ -d "$OUT1" && -d "$OUT2" && "$OUT1" != "$OUT2" ]] && echo yes)" "yes"
jq -n '{date:"2020-01-01", run_id:"rid-test-42", started_at:"2020-01-01T00:00:00Z", finished_at:null,
        status:"running", error:null, report_url:null, anomaly_count:null}' \
  > "$IT/state/polymarket-watch.json"
OUT2B="$("$IT/scan.sh" --run-id rid-test-42 2>/dev/null | tail -1)"
check "T14b --run-id 绑定数据目录名" "$(basename "$OUT2B")" "run-rid-test-42"
check "T14b2 数据目录日期取状态启动日（防跨午夜分叉）" \
  "$(basename "$(dirname "$OUT2B")")" "2020-01-01"
if "$IT/scan.sh" --run-id 'bad id!' > /dev/null 2>&1; then bad "T14c 非法 run_id 被拒绝"; else ok "T14c 非法 run_id 被拒绝"; fi
if "$IT/scan.sh" --run-id rid-other-99 > /dev/null 2>&1; then
  bad "T14d run 对账失败被拒绝（ID 与状态不符）"
else ok "T14d run 对账失败被拒绝（ID 与状态不符）"; fi
if "$IT/scan.sh" --run-id rid-test-42 extra > /dev/null 2>&1; then
  bad "T14e 多余参数被拒绝"
else ok "T14e 多余参数被拒绝"; fi
# T14f 经无空格 symlink 入口调用（回归：2026-07-16 $0 解析到 symlink 目录，state.sh 对账即断链）；
# 独立 run_id 防旧产物假阳性，断言产物非空
jq -n '{date:"2020-01-01", run_id:"rid-sym-77", started_at:"2020-01-01T00:00:00Z", finished_at:null,
        status:"running", error:null, report_url:null, anomaly_count:null}' \
  > "$IT/state/polymarket-watch.json"
mkdir -p "$IT/entry"
ln -sf "$IT/scan.sh" "$IT/entry/agentops-scan-t"
if OUTSYM="$("$IT/entry/agentops-scan-t" --run-id rid-sym-77 2>/dev/null | tail -1)"; then
  check "T14f symlink 入口调用成功（run 对账 + 产出目录）" "$(basename "$OUTSYM")" "run-rid-sym-77"
  check "T14f2 symlink 入口产出 all.json/scan-meta.json 非空" \
    "$([[ -s "$OUTSYM/all.json" && -s "$OUTSYM/scan-meta.json" ]] && echo yes)" "yes"
else
  bad "T14f symlink 入口调用成功（run 对账 + 产出目录）"
  bad "T14f2 symlink 入口产出 all.json/scan-meta.json 非空"
fi
rm -f "$IT/state/polymarket-watch.json"

echo "# 锁"
LOCK="$IT/state/.scan.lock"
mkdir -p "$LOCK"; printf '%s\n' "$$" > "$LOCK/pid"; printf 'alive\n' > "$LOCK/run_id"
if "$IT/scan.sh" > /dev/null 2>&1; then bad "T15 活锁存在时拒绝运行"; else ok "T15 活锁存在时拒绝运行"; fi
check "T15b 活锁未被误删" "$([[ -d "$LOCK" ]] && echo yes)" "yes"
printf '%s\n' "99999999" > "$LOCK/pid"
OUT3="$("$IT/scan.sh" 2>/dev/null | tail -1)"
check "T16 陈锁（属主已死）被接管后正常运行" "$([[ -d "$OUT3" ]] && echo yes)" "yes"
check "T16b 运行结束后锁已释放" "$([[ ! -d "$LOCK" ]] && echo yes)" "yes"
unset POLYMARKET_STATE_ROOT

echo "# state.sh（沙箱 POLYMARKET_STATE_DIR，run_id 状态机）"
export POLYMARKET_STATE_DIR="$TMP/state"
mkdir -p "$POLYMARKET_STATE_DIR"
RID="$("$WATCH/state.sh" start 2>/dev/null | sed -n 's/^run_id=//p')"
check "T11 start 输出 run_id" "$([[ -n "$RID" ]] && echo yes)" "yes"
if "$WATCH/state.sh" start > /dev/null 2>&1; then bad "T11d start 遇 running 被拒绝"; else ok "T11d start 遇 running 被拒绝"; fi
if "$WATCH/state.sh" success "wrong-id" "https://feishu.cn/docx/AbCd123" 1 > /dev/null 2>&1; then
  bad "T11e run_id 不匹配被拒绝"
else ok "T11e run_id 不匹配被拒绝"; fi
if "$WATCH/state.sh" success "$RID" "https://xxx.feishu.cn/docx/AbCd123?from=copylink" 3 > /dev/null 2>&1; then
  ok "T11a 带 query 的飞书 URL 通过（run_id 匹配）"
else bad "T11a 带 query 的飞书 URL 通过（run_id 匹配）"; fi
if "$WATCH/state.sh" success "$RID" "https://feishu.cn/docx/AbCd123" 2 > /dev/null 2>&1; then
  bad "T11f 已终态重复收尾被拒绝"
else ok "T11f 已终态重复收尾被拒绝"; fi
RID2="$("$WATCH/state.sh" start 2>/dev/null | sed -n 's/^run_id=//p')"
if "$WATCH/state.sh" success "$RID2" "https://evil.com/docx/AbCd123" 1 > /dev/null 2>&1; then
  bad "T11c 非法 host 被拒绝"
else ok "T11c 非法 host 被拒绝"; fi
if "$WATCH/state.sh" success "$RID2" "https://feishu.cn/docx/AbCd123" 2 > /dev/null 2>&1; then
  ok "T11b 裸域飞书 URL 通过"
else bad "T11b 裸域飞书 URL 通过"; fi
jq -n '{date:"2020-01-01", run_id:"old-123", started_at:"2020-01-01T00:00:00Z", finished_at:null,
        status:"running", error:null, report_url:null, anomaly_count:null}' \
  > "$POLYMARKET_STATE_DIR/polymarket-watch.json"
"$WATCH/state.sh" success "old-123" "https://feishu.cn/docx/AbCd123" 1 > /dev/null 2>&1
check "T11g 跨日补收尾保留启动日 date（不伪装当日成功）" \
  "$(jq -r '.date' "$POLYMARKET_STATE_DIR/polymarket-watch.json")" "2020-01-01"
RID3="$("$WATCH/state.sh" start 2>/dev/null | sed -n 's/^run_id=//p')"
"$WATCH/state.sh" abandon "$RID3" > /dev/null 2>&1
check "T11h abandon 置终态" "$(jq -r '.status' "$POLYMARKET_STATE_DIR/polymarket-watch.json")" "abandoned"
RPT="$(printf '# 报告\n正文' | "$WATCH/state.sh" report 2026-07-08 2>/dev/null)"
check "T17 report 降级写入成功" "$([[ -s "$RPT" ]] && echo yes)" "yes"
RID4="$("$WATCH/state.sh" start 2>/dev/null | sed -n 's/^run_id=//p')"
if "$WATCH/state.sh" success "$RID4" "$RPT" 0 > /dev/null 2>&1; then
  ok "T17b report→success 降级闭环（本地路径被 success 接受）"
else bad "T17b report→success 降级闭环（本地路径被 success 接受）"; fi
RID5="$("$WATCH/state.sh" start 2>/dev/null | sed -n 's/^run_id=//p')"
if "$WATCH/state.sh" assert-running "$RID5" > /dev/null 2>&1; then
  ok "T18 assert-running 命中当前 run"
else bad "T18 assert-running 命中当前 run"; fi
if "$WATCH/state.sh" assert-running "not-current" > /dev/null 2>&1; then
  bad "T18b assert-running 拒绝非当前 run"
else ok "T18b assert-running 拒绝非当前 run"; fi
"$WATCH/state.sh" failed "$RID5" "test cleanup" > /dev/null 2>&1
echo 'not-json{' > "$POLYMARKET_STATE_DIR/polymarket-watch.json"
if "$WATCH/state.sh" start > /dev/null 2>&1; then
  bad "T18c 损坏状态文件（非 JSON）拒绝覆盖"
else ok "T18c 损坏状态文件（非 JSON）拒绝覆盖"; fi
echo '{}' > "$POLYMARKET_STATE_DIR/polymarket-watch.json"
if "$WATCH/state.sh" start > /dev/null 2>&1; then
  bad "T18d 合法 JSON 但坏 schema（{}）拒绝覆盖"
else ok "T18d 合法 JSON 但坏 schema（{}）拒绝覆盖"; fi
rm -f "$POLYMARKET_STATE_DIR/polymarket-watch.json"
unset POLYMARKET_STATE_DIR

echo "# appstore.sh（沙箱 APPSTORE_* env）"
if bash -n "$WATCH/appstore.sh" 2>/dev/null; then ok "bash -n appstore.sh"; else bad "bash -n appstore.sh"; fi
PY3="/Library/Developer/CommandLineTools/usr/bin/python3"
[[ -x "$PY3" ]] || PY3="$(command -v python3)"
AS="$TMP/appstore"; mkdir -p "$AS/root/d1" "$AS/root/d2" "$AS/root/d3" "$AS/root/d4" "$AS/root/d5" "$AS/outside"
export APPSTORE_DATA_ROOT="$AS/root" APPSTORE_SNAPSHOT="$AS/snap.json" APPSTORE_SKIP_FETCH=1

# fixtures：day1 为 App1..12 顺位；day2 为 [12,1..10,99]（App12 升 11 位、App1 降 1 位、App11 跌出、App99 新进）
"$PY3" - "$AS" <<'PYFX'
import json, os, sys
base = sys.argv[1]
def v2(ids):
    return {"feed": {"results": [{"id": str(i), "name": f"App{i}", "artistName": f"Dev{i}"} for i in ids]}}
def legacy(ids):
    return {"feed": {"entry": [{"id": {"attributes": {"im:id": str(i)}}, "im:name": {"label": f"App{i}"},
                                "im:artist": {"label": f"Dev{i}"}} for i in ids]}}
day1, day2 = list(range(1, 13)), [12, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 99]
for d, ids in (("d1", day1), ("d2", day2), ("d3", day2)):
    for key in ("cn-paid", "us-paid"):
        json.dump(v2(ids), open(os.path.join(base, "root", d, f"raw-appstore-{key}.json"), "w"))
    for key in ("cn-grossing", "us-grossing"):
        json.dump(legacy(ids), open(os.path.join(base, "root", d, f"raw-appstore-{key}.json"), "w"))
# d4：cn-paid 残榜（5 条→判失败）、us-paid 缺文件（判失败）、两畅销榜正常
json.dump(v2(day2[:5]), open(os.path.join(base, "root", "d4", "raw-appstore-cn-paid.json"), "w"))
for key in ("cn-grossing", "us-grossing"):
    json.dump(legacy(day2), open(os.path.join(base, "root", "d4", f"raw-appstore-{key}.json"), "w"))
# d5：四榜全缺
PYFX

# T20 首日基线
"$WATCH/appstore.sh" scan "$AS/root/d1" > /dev/null 2>&1
check "T20 首日无快照 → baseline 模式" \
  "$(jq -r '[.baseline_date, .charts."cn-paid".baseline] | join(",")' "$AS/root/d1/appstore-changes.json")" ",true"
check "T20b scan 不触碰正式快照" "$([[ ! -e "$AS/snap.json" ]] && echo yes)" "yes"

# T21 两阶段提交 + 伪造跨日（把快照日期改成昨天，模拟次日运行）
"$WATCH/appstore.sh" commit "$AS/root/d1" > /dev/null 2>&1
check "T21 commit 后正式快照存在" "$([[ -s "$AS/snap.json" ]] && echo yes)" "yes"
YDAY="$("$PY3" -c 'import datetime;print((datetime.date.today()-datetime.timedelta(days=1)).isoformat())')"
"$PY3" -c "
import json
p = '$AS/snap.json'
s = json.load(open(p))
s['date'] = '$YDAY'
for c in s['charts'].values():
    if isinstance(c, dict):
        c['as_of'] = '$YDAY'
json.dump(s, open(p, 'w'))"

# T22 次日 diff：升/降/新进/跌出/大幅变动
"$WATCH/appstore.sh" scan "$AS/root/d2" > /dev/null 2>&1
CH="$AS/root/d2/appstore-changes.json"
check "T22 基线为昨日快照" "$(jq -r '.baseline_date' "$CH")" "$YDAY"
check "T22a App12 升 11 位（delta=11 up）" \
  "$(jq -r '.charts."cn-paid".top[0] | [.name, (.delta|tostring), .change] | join(",")' "$CH")" "App12,11,up"
check "T22b App1 降 1 位（change=down）" \
  "$(jq -r '.charts."cn-paid".top[1] | [.name, .change] | join(",")' "$CH")" "App1,down"
check "T22c App99 新进榜" \
  "$(jq -r '.charts."cn-paid".highlights.new_in_top.items[0].name' "$CH")" "App99"
check "T22d App11 跌出榜" \
  "$(jq -r '.charts."cn-paid".highlights.dropped.items[0].name' "$CH")" "App11"
check "T22e 变动≥10位入 moved" \
  "$(jq -r '.charts."cn-paid".highlights.moved.items[0].name' "$CH")" "App12"
check "T22f 按榜基线日期为昨日" \
  "$(jq -r '.charts."cn-paid".baseline_date' "$CH")" "$YDAY"

# T23 同日重跑基线锁定：commit d2 后再次 scan，基线仍为前一日期快照
"$WATCH/appstore.sh" commit "$AS/root/d2" > /dev/null 2>&1
check "T23 跨日 commit 后旧快照降级为 prev" "$(jq -r '.prev.date' "$AS/snap.json")" "$YDAY"
"$WATCH/appstore.sh" scan "$AS/root/d3" > /dev/null 2>&1
check "T23b 同日重跑仍用前一日期基线（不与当日快照对比）" \
  "$(jq -r '.baseline_date' "$AS/root/d3/appstore-changes.json")" "$YDAY"

# T24 单榜失败与空/残榜
"$WATCH/appstore.sh" scan "$AS/root/d4" > /dev/null 2>&1
RC24=$?
CH4="$AS/root/d4/appstore-changes.json"
check "T24 残榜（<10条）判失败" "$(jq -r '.sources."cn-paid" | startswith("failed")' "$CH4")" "true"
check "T24a 缺文件判失败" "$(jq -r '.sources."us-paid" | startswith("failed")' "$CH4")" "true"
check "T24b 其余榜正常（部分成功退出码 0）" "${RC24},$(jq -r '.sources."cn-grossing"' "$CH4")" "0,ok"
check "T24c 失败榜在候选快照中沿用旧数据（条数与快照一致）" \
  "$(jq -r '.charts."cn-paid".entries | length' "$AS/root/d4/snapshot-candidate.json")" \
  "$(jq -r '.charts."cn-paid".entries | length' "$AS/snap.json")"
check "T24d 失败榜候选保留旧 as_of（恢复日基线日期如实）" \
  "$(jq -r '.charts."cn-paid".as_of' "$AS/root/d4/snapshot-candidate.json")" \
  "$(jq -r '.charts."cn-paid".as_of' "$AS/snap.json")"

# T25 四榜全失败 → 退出码 2；T26 DATA_DIR 越界 → 退出码 1
"$WATCH/appstore.sh" scan "$AS/root/d5" > /dev/null 2>&1; check "T25 四榜全失败退出码 2" "$?" "2"
"$WATCH/appstore.sh" scan "$AS/outside" > /dev/null 2>&1; check "T26 DATA_DIR 越界被拒" "$?" "1"

# T27 run_date 继承日期目录名（跨午夜快照/状态/数据目录同日）；T27b commit 拒绝日期不一致
D27="$AS/root/2020-01-01/run-x1"; mkdir -p "$D27"
cp "$AS/root/d3/raw-appstore-"*.json "$D27/"
APPSTORE_SNAPSHOT="$AS/snap27.json" "$WATCH/appstore.sh" scan "$D27" > /dev/null 2>&1
check "T27 run_date 继承日期目录名" \
  "$(jq -r '.date' "$D27/snapshot-candidate.json")" "2020-01-01"
jq '.date="2019-12-31"' "$D27/snapshot-candidate.json" > "$D27/.t" && mv "$D27/.t" "$D27/snapshot-candidate.json"
if APPSTORE_SNAPSHOT="$AS/snap27.json" "$WATCH/appstore.sh" commit "$D27" > /dev/null 2>&1; then
  bad "T27b commit 拒绝候选日期与启动日不一致"
else ok "T27b commit 拒绝候选日期与启动日不一致"; fi

# T28 快照链不回退：候选日期早于正式快照 → 拒绝；T28b/c run 绑定（状态文件与快照同目录时启用）
jq '.date="2020-01-01"' "$D27/snapshot-candidate.json" > "$D27/.t" && mv "$D27/.t" "$D27/snapshot-candidate.json"
printf '{"date":"2021-06-06","charts":{}}' > "$AS/snap27.json"
SNAP27_SHA="$(shasum -a 256 "$AS/snap27.json" | cut -d' ' -f1)"
if APPSTORE_SNAPSHOT="$AS/snap27.json" "$WATCH/appstore.sh" commit "$D27" > /dev/null 2>&1; then
  bad "T28 旧 run 迟到提交被拒绝（日期不回退）"
else ok "T28 旧 run 迟到提交被拒绝（日期不回退）"; fi
check "T28a 拒绝后正式快照完整未变（sha256）" \
  "$(shasum -a 256 "$AS/snap27.json" | cut -d' ' -f1)" "$SNAP27_SHA"
rm -f "$AS/snap27.json"
jq -n '{status:"running", run_id:"x1", date:"2020-01-01"}' > "$AS/polymarket-watch.json"
if APPSTORE_SNAPSHOT="$AS/snap27.json" "$WATCH/appstore.sh" commit "$D27" > /dev/null 2>&1; then
  ok "T28b run 绑定：状态为本 run running 时提交通过"
else bad "T28b run 绑定：状态为本 run running 时提交通过"; fi
jq -n '{status:"running", run_id:"zz-other", date:"2020-01-01"}' > "$AS/polymarket-watch.json"
if APPSTORE_SNAPSHOT="$AS/snap27.json" "$WATCH/appstore.sh" commit "$D27" > /dev/null 2>&1; then
  bad "T28c run 绑定：状态被其他 run 接管后旧 run 提交被拒"
else ok "T28c run 绑定：状态被其他 run 接管后旧 run 提交被拒"; fi
rm -f "$AS/polymarket-watch.json"

unset APPSTORE_DATA_ROOT APPSTORE_SNAPSHOT APPSTORE_SKIP_FETCH

echo ""
echo "通过 ${PASS}，失败 ${FAIL}"
[[ "$FAIL" -eq 0 ]]
