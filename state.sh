#!/bin/bash
# AgentOps polymarket-watch — 受控状态写入脚本
# 用途：定时任务的状态文件与降级报告的唯一本地写入通道（2026-07-04 OpenAI 跨公司审查必改项落地；
#       2026-07-11 run_id 状态机——修复「旧 run 补收尾被伪装成当天成功」，经 landing-batch 双 lens 审查）。
# 只写两个固定目标：
#   automations/state/polymarket-watch.json
#   automations/state/polymarket-report-<YYYY-MM-DD>.md
# 状态协议：
#   - start 生成并输出 run_id（stdout 行 `run_id=...`）；date 取启动时的本地日期，终态收尾一律沿用，
#     不重算——跨日补收尾不会伪装成当日成功。
#   - success/failed/abandon 必须携带与状态文件一致的 run_id，且仅允许关闭 status=running 的当前 run；
#     run_id 不匹配、已是终态、状态文件缺失均拒绝。
#   - start 遇既有 running 拒绝并提示（不静默覆盖）；人工处置用 abandon <run_id>（旧格式文件无 run_id
#     时用 abandon legacy）。
# 用法：
#   state.sh start
#   state.sh success <run_id> <report_url> <anomaly_count>
#   state.sh failed <run_id> <error一句话>
#   state.sh abandon <run_id|legacy>
#   state.sh assert-running <run_id> # 只读对账：核验当前 running run 并回传启动日（供 scan.sh 做运行对账；心跳 check.py 仍直读状态文件）
#   state.sh report <YYYY-MM-DD>     # 从 stdin 读 Markdown 全文写入降级报告（同日重跑覆盖：已知接受风险，见台账）
set -euo pipefail

# POLYMARKET_STATE_DIR 环境变量仅供测试沙箱覆盖，默认不变
STATE_DIR="${POLYMARKET_STATE_DIR:-$HOME/Library/Application Support/AgentOpsRuntime/repo/automations/state}"
STATE_FILE="$STATE_DIR/polymarket-watch.json"
mkdir -p "$STATE_DIR"

die() { echo "state.sh error: $*" >&2; exit 1; }

today_local() { date +%Y-%m-%d; }
now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# 状态互斥锁（mkdir 原子；macOS 无 flock(1)）：包住 start/终态的「读-判-写」全程，
# 防并发 start 互相覆盖、success/failed 同时通过 running 校验后互相覆盖（2026-07-11 实施后审查修复）
STATE_LOCK="$STATE_DIR/.state.lock"
release_state_lock() { rm -rf "$STATE_LOCK" 2>/dev/null || true; }
acquire_state_lock() {
  local i oldpid q lock_age
  for i in $(seq 1 50); do
    if mkdir "$STATE_LOCK" 2>/dev/null; then
      printf '%s\n' "$$" > "$STATE_LOCK/pid"
      trap release_state_lock EXIT
      return 0
    fi
    # 陈锁恢复（属主已死则原子接管；同 scan.sh 模式）。窄窗口兜底：mkdir 与 pid 写入之间
    # 被 SIGKILL 会留下无 pid 孤锁——超过 10s 宽限仍无 pid 即原子隔离接管。
    oldpid="$(cat "$STATE_LOCK/pid" 2>/dev/null || true)"
    if [[ -z "$oldpid" ]]; then
      lock_age=$(( $(date +%s) - $(stat -f %m "$STATE_LOCK" 2>/dev/null || date +%s) ))
      if (( lock_age > 10 )); then
        q="$STATE_LOCK.stale.$$"
        mv "$STATE_LOCK" "$q" 2>/dev/null && rm -rf "$q"
      fi
      sleep 0.1; continue
    fi
    if ! kill -0 "$oldpid" 2>/dev/null; then
      q="$STATE_LOCK.stale.$$"
      if mv "$STATE_LOCK" "$q" 2>/dev/null; then
        oldpid="$(cat "$q/pid" 2>/dev/null || true)"
        if [[ -n "$oldpid" ]] && kill -0 "$oldpid" 2>/dev/null; then
          mv "$q" "$STATE_LOCK" 2>/dev/null || rm -rf "$q"   # 极窄竞态：属主其实存活，归还
        else
          rm -rf "$q"
        fi
        continue
      fi
    fi
    sleep 0.1
  done
  die "状态锁 5s 未获得（$STATE_LOCK 被占用且属主存活），拒绝无锁写入"
}

# 状态文件 schema 校验：对象 + status 为非空字符串（{}、数组、裸字符串等合法 JSON 但坏 schema 一律拒收）
state_schema_ok() {
  jq -e 'type=="object" and (.status|type=="string") and (.status|length>0)' "$STATE_FILE" >/dev/null 2>&1
}

# 原子写 JSON：参数经 jq --arg 传入，天然转义，无注入面
write_json() { # $1=status $2=finished_at(空=null) $3=error $4=report_url $5=anomaly_count
  local tmp
  tmp="$(mktemp "$STATE_DIR/.pmw.XXXXXX")"
  jq -n --arg date "$RUN_DATE" --arg started "$STARTED_AT" --arg run_id "$RUN_ID" \
        --arg status "$1" --arg finished "$2" --arg error "$3" --arg url "$4" --arg count "$5" '
    {date: $date, run_id: $run_id, started_at: $started,
     finished_at: (if $finished == "" then null else $finished end),
     status: $status,
     error: (if $error == "" then null else $error end),
     report_url: (if $url == "" then null else $url end),
     anomaly_count: (if $count == "" then null else ($count|tonumber) end)}' > "$tmp"
  mv "$tmp" "$STATE_FILE"
}

# 终态收尾前置检查：读取现有状态，校验 run_id 与 running 态；沿用文件内 date/started_at
load_for_finalize() { # $1=调用方收到的 run_id
  local claimed="$1"
  [[ -f "$STATE_FILE" ]] || die "状态文件不存在，无 run 可收尾"
  RUN_ID="$(jq -r '.run_id // empty' "$STATE_FILE" 2>/dev/null || true)"
  RUN_DATE="$(jq -r '.date // empty' "$STATE_FILE" 2>/dev/null || true)"
  STARTED_AT="$(jq -r '.started_at // empty' "$STATE_FILE" 2>/dev/null || true)"
  local cur_status
  cur_status="$(jq -r '.status // empty' "$STATE_FILE" 2>/dev/null || true)"
  if [[ -z "$RUN_ID" ]]; then
    # 旧格式状态文件（无 run_id）：只允许 abandon legacy 归档
    [[ "$mode" == "abandon" && "$claimed" == "legacy" ]] \
      || die "状态文件无 run_id（旧格式），只能 state.sh abandon legacy 归档后重新 start"
    RUN_ID="legacy"
  else
    [[ "$claimed" == "$RUN_ID" ]] || die "run_id 不匹配（状态文件: ${RUN_ID}，收到: ${claimed}），拒绝跨 run 收尾"
  fi
  [[ "$cur_status" == "running" ]] || die "当前状态已是终态 ${cur_status}，拒绝重复收尾"
  [[ -n "$RUN_DATE" ]] || RUN_DATE="$(today_local)"
  [[ -n "$STARTED_AT" ]] || STARTED_AT="$(now_iso)"
}

mode="${1:-}"
case "$mode" in
  start|success|failed|abandon|report) acquire_state_lock ;;
esac
case "$mode" in
  start)
    if [[ -f "$STATE_FILE" ]]; then
      # 损坏防护：语法或 schema 不合格的状态文件不当成「非 running」静默覆盖（可能掩盖真实故障）
      state_schema_ok \
        || die "状态文件存在但 schema 不合格（非对象或缺 status，疑损坏），人工检查后再 start：$STATE_FILE"
      cur_status="$(jq -r '.status // empty' "$STATE_FILE" 2>/dev/null || true)"
      cur_id="$(jq -r '.run_id // "legacy"' "$STATE_FILE" 2>/dev/null || true)"
      if [[ "$cur_status" == "running" ]]; then
        # running 超过 3 小时视为陈旧运行，由新 start 自动接管。started_at 缺失、非字符串或
        # 无法按 UTC ISO-8601 解析时 fail-safe：不判陈旧，继续硬拒绝，避免误杀真正仍在运行的任务。
        cur_started="$(jq -r 'if (.started_at | type) == "string" then .started_at else empty end' \
          "$STATE_FILE" 2>/dev/null || true)"
        [[ -n "$cur_started" ]] \
          || die "已有 running 中的 run（run_id=${cur_id}），但 started_at 缺失或非字符串，无法安全判断是否陈旧，拒绝覆盖；人工确认后用 state.sh abandon ${cur_id} 显式废弃"
        if ! started_epoch="$(date -j -u -f "%Y-%m-%dT%H:%M:%SZ" "$cur_started" +%s 2>/dev/null)"; then
          die "已有 running 中的 run（run_id=${cur_id}），但 started_at=${cur_started} 无法解析，无法安全判断是否陈旧，拒绝覆盖；人工确认后用 state.sh abandon ${cur_id} 显式废弃"
        fi
        now_epoch="$(date -u +%s)"
        run_age=$(( now_epoch - started_epoch ))
        if (( run_age < 3 * 3600 )); then
          die "已有 running 中的 run（run_id=${cur_id}，已运行 ${run_age}s），未超过 3 小时陈旧阈值，拒绝覆盖"
        fi

        # 在同一状态锁内先把旧 run 明确记为因陈旧自动废弃，再创建新 run；原因与 stdout
        # 均使用 stale takeover 措辞，不伪装成人工 abandon。任务执行日志保留该接管审计信息。
        takeover_id="$(date +%Y%m%d-%H%M%S)-$$"
        RUN_ID="$cur_id"
        RUN_DATE="$(jq -r '.date // empty' "$STATE_FILE" 2>/dev/null || true)"
        STARTED_AT="$cur_started"
        [[ -n "$RUN_DATE" ]] || RUN_DATE="$(today_local)"
        write_json "abandoned" "$(now_iso)" \
          "automatically abandoned: stale running exceeded 3h; takeover=$takeover_id" "" ""
        echo "state: auto-abandoned stale run (run_id=$RUN_ID age=${run_age}s takeover=$takeover_id)"
        RUN_ID="$takeover_id"
      fi
    fi
    STARTED_AT="$(now_iso)"
    RUN_DATE="$(today_local)"
    RUN_ID="${RUN_ID:-$(date +%Y%m%d-%H%M%S)-$$}"
    write_json "running" "" "" "" ""
    echo "run_id=$RUN_ID"
    echo "state: running ($RUN_DATE)"
    ;;
  success)
    rid="${2:-}"; url="${3:-}"; count="${4:-}"
    [[ -n "$rid" ]] || die "success 需要 run_id 参数（start 输出的 run_id=... 值）"
    [[ "$count" =~ ^[0-9]{1,4}$ ]] || die "anomaly_count 必须是 0-9999 数字，收到: $count"
    # report_url 白名单：飞书文档 URL（允许任意层子域含裸域、可选非空 query/fragment）
    # 或本地降级报告固定路径
    feishu_re='^https://([a-z0-9-]+\.)*(feishu\.cn|larksuite\.com|mioffice\.cn)/(docx|wiki|docs)/[A-Za-z0-9_-]+(\?[^[:space:]]+)?(#[^[:space:]]+)?$'
    local_ok=false
    if [[ "$url" == "$STATE_DIR/"* ]]; then
      local_name="${url#"$STATE_DIR/"}"
      [[ "$local_name" =~ ^polymarket-report-[0-9]{4}-[0-9]{2}-[0-9]{2}\.md$ ]] && local_ok=true
    fi
    if [[ ! "$url" =~ $feishu_re && "$local_ok" != true ]]; then
      die "report_url 只允许飞书文档 URL 或本地降级报告路径，收到: $url"
    fi
    load_for_finalize "$rid"
    write_json "success" "$(now_iso)" "" "$url" "$count"
    echo "state: success (run_id=$RUN_ID anomalies=$count)"
    ;;
  failed)
    rid="${2:-}"; err="${3:-未知错误}"
    [[ -n "$rid" ]] || die "failed 需要 run_id 参数（start 输出的 run_id=... 值）"
    err="${err:0:300}"   # 长度上限，防止大段网页内容灌入状态文件
    load_for_finalize "$rid"
    write_json "failed" "$(now_iso)" "$err" "" ""
    echo "state: failed (run_id=$RUN_ID)"
    ;;
  abandon)
    rid="${2:-}"
    [[ -n "$rid" ]] || die "abandon 需要 run_id 参数（旧格式文件用 legacy）"
    load_for_finalize "$rid"
    write_json "abandoned" "$(now_iso)" "manually abandoned" "" ""
    echo "state: abandoned (run_id=$RUN_ID)"
    ;;
  assert-running)
    # 只读对账（scan.sh 的唯一运行对账入口；心跳 check.py 仍直读状态文件）：
    # 核验「当前确有本 run 且在 running」并回传启动日。schema 校验与字段提取合并为一次 jq 读取。
    rid="${2:-}"
    [[ -n "$rid" ]] || die "assert-running 需要 run_id 参数"
    [[ -f "$STATE_FILE" ]] || die "assert-running 失败：状态文件不存在"
    snap="$(jq -r 'if (type=="object" and (.status|type=="string") and ((.status|length)>0))
                   then [.status, .run_id // "-", .date // "-"] | @tsv
                   else error("schema") end' "$STATE_FILE" 2>/dev/null)" \
      || die "assert-running 失败：状态文件 schema 不合格"
    IFS=$'\t' read -r cur_status cur_id cur_date <<< "$snap"
    [[ "$cur_status" == "running" && "$cur_id" == "$rid" ]] \
      || die "assert-running 失败：status=${cur_status:-无} run_id=${cur_id:-无} ≠ $rid"
    echo "ok run_id=$rid"
    echo "date=$cur_date"
    ;;
  report)
    d="${2:-}"
    [[ "$d" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || die "report 需要 YYYY-MM-DD 日期参数，收到: $d"
    target="$STATE_DIR/polymarket-report-$d.md"
    tmp="$(mktemp "$STATE_DIR/.pmwr.XXXXXX")"
    cat > "$tmp"                      # 全文来自 stdin
    [[ -s "$tmp" ]] || { rm -f "$tmp"; die "report 内容为空"; }
    mv "$tmp" "$target"
    echo "$target"
    ;;
  *)
    die "用法: state.sh start | success <run_id> <report_url> <anomaly_count> | failed <run_id> <error> | abandon <run_id|legacy> | assert-running <run_id> | report <YYYY-MM-DD>"
    ;;
esac
