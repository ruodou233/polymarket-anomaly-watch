# merge.jq — 合并各批次抓取文件为去重市场数组（jq -s -f merge.jq <files...>）
# 输入元素两种形态：市场数组（markets/tag 批次）；对象（search 批次，
#   events[].markets[] 已带 eventSlug/eventTitle，顶层 markets[] 为 schema 漂移兼容位）。
# 同 slug 多来源时字段取并集：先出现的非空字段优先，后续来源只补缺失字段
# （输入顺序为 markets → tag → search，保证榜单批次的价格字段不被 search 漂移值覆盖，
#   同时 search 独有的 eventSlug/eventTitle 仍能补入）。
[ .[]
  | if type == "object"
      then ([.events[]?.markets[]?] + [.markets[]?])
      else . end ]
| flatten
| map(select(type == "object" and .slug != null))
| group_by(.slug)
| map(reduce .[] as $m ({}; ($m | with_entries(select(.value != null))) * .))
