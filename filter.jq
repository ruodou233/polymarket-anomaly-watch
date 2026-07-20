# filter.jq — 候选筛选（jq -f filter.jq --slurpfile pol ... --slurpfile tech ... --arg domainRe ... all.json）
# 输出 {hard, near, unscored}：
#   hard：|oneDayPriceChange| >= 0.08（硬指标）
#   near：0.05 <= |Δ| < 0.08 且领域相关（官方标签，或 question/eventTitle/eventSlug 命中领域词）
#   unscored：oneDayPriceChange 缺失/不可数值化的市场（slug/question/eventTitle），
#             不参与数值筛选，供覆盖说明披露，防静默丢弃
# 规则：
#   数字容错——oneDayPriceChange 兼容数字字符串（API 类型漂移时不静默漏筛）；
#   文本字段 tostring 兜底——question/eventTitle/eventSlug 非字符串时不崩溃；
#   排除停盘钉死市场——volume24hr≈0 且价格钉在 0/1 附近；价格解析失败按"未钉死"保留。
($pol[0] | map(.slug)) as $polSlugs
| ($tech[0] | map(.slug)) as $techSlugs
| map(. + {oneDayPriceChange: ((.oneDayPriceChange | tonumber?) // null)})
| map(select(.oneDayPriceChange == null) | {slug, question, eventTitle}) as $unscored
| map(select(.oneDayPriceChange != null))
| map(. + {absChange: (.oneDayPriceChange | if . < 0 then -. else . end)})
| map(select(.absChange >= 0.05))
| map(select(
    (((.volume24hr | tonumber?) // 0) >= 1)
    or ((try ((.outcomePrices // "[]")
          | if type == "string" then fromjson else . end
          | map(tonumber) | max) catch 0) < 0.99)
  ))
| map(. + {tagPolitics: (.slug as $s | $polSlugs | index($s) != null),
           tagTech:     (.slug as $s | $techSlugs | index($s) != null)})
| map(. + {domainHit: (.tagPolitics or .tagTech
           or ((.question // "") | tostring | test($domainRe))
           or ((.eventTitle // "") | tostring | test($domainRe))
           or ((.eventSlug // "") | tostring | test($domainRe)))})
| sort_by(-.absChange)
| {hard: map(select(.absChange >= 0.08)),
   near: map(select(.absChange < 0.08 and .domainHit)),
   unscored: $unscored}
