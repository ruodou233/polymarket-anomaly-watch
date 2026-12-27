# 科技情报与市场异动｜Tech Trends & Polymarket Monitoring

Monitor Polymarket anomalies, GitHub trends, and App Store rankings for a daily tech briefing.

想跟上科技圈的新动静，又不想每天花时间刷一圈榜单？接上调度，每天醒来就有一份科技情报：Polymarket 科技与社会市场异动、GitHub 每日热榜、App Store 中美双区付费榜和畅销榜变动，AI 替你盯着。脚本负责抓取、对比和筛选，Agent 查背景、写报告，你挑感兴趣的往下看。

## 一份报告可以怎么看

- **追科技与社会事件**：“过去一天，哪些市场的预期变动比较大？查查发生了什么。”从 Polymarket 异动候选出发，对照新闻和社区讨论找可能原因。
- **发现开源项目**：“今天 GitHub 热榜有什么项目值得点进去？”汇总当日热门仓库，给后续试用和技术调研找入口。
- **观察应用变化**：“中美 App Store 哪些应用新上榜、哪些排名升得快？”对照之前的成功快照，区分当前名次和排名变化。
- **做自己的每日情报入口**：“把这三块整理在一起，我每天先看摘要，再挑感兴趣的深挖。”沿用现有抓取与筛选，接到你习惯的报告和通知方式。

## 三个数据源怎么获取的

- **Polymarket（`fetch.sh` / `scan.sh`）**：用 Polymarket 官方免认证 Gamma API（`gamma-api.polymarket.com`），官方自己也开源过类似的调用方式，没有认证门槛，也没有 ToS 障碍。`scan.sh` 做的是固定覆盖范围的一键扫描（总榜前 600 + Politics/Technology 分类各前 200 + 若干固定关键词搜索），落盘后用 `filter.jq` 做机械候选筛选（硬指标：24 小时价格变动绝对值 ≥ 8 个百分点）。
- **GitHub Trending**：GitHub 没有官方 Trending API，只能解析 `https://github.com/trending` 页面（`robots.txt` 未禁止抓取，但**这是非官方途径，网页结构随时可能变化导致解析失效**，风险等级是"不稳定"而非"违规"）。本仓库不含具体抓取代码，抓取方式写在 `SKILL.md` 里（用 WebFetch 类工具直接读页面并提取字段）。
- **App Store（`appstore.sh`）**：付费榜用苹果官方 `rss.marketingtools.apple.com` 接口（`/api/v2/{区域}/apps/top-paid/...`），风险很低；**畅销榜用的是苹果的非官方遗留 RSS 接口（`itunes.apple.com/.../rss/topgrossingapplications/...`），这个接口没有官方支持承诺，可能随时下线**，脚本本身对此有降级处理（该榜抓取失败会单独标注，不影响其他榜）。

抓取频率是每天一次，脚本内没有刻意做速率限制之外的伪装或规避措施。

## 没有包含的部分：通知层

作者本机跑这套机制时，用一个私有脚本（原名 `check.py`）把结果通过飞书（Lark）私聊推送给自己，依赖作者本人的飞书 open_id、一套私有的通知队列脚本和本机 `lark-cli` 工具——这些都是绑定到作者账号和本机环境的私有基础设施，**没有包含在这个仓库里**。

你需要自己接入你想要的通知方式：打印到 stdout、写文件、发到你自己的 webhook、接你自己的 IM 机器人都可以。`SKILL.md` 里描述的"生成飞书文档 + 飞书私聊摘要通知"是用 Claude Code 的 `lark-doc`/`lark-im` 这类 skill 完成的，如果你的环境里没有这些 skill 或者不想用飞书，直接把那部分替换成你自己的报告输出/通知方式即可，不影响前面的数据抓取和筛选逻辑。

同样，`SKILL.md` 里提到的"每天两次心跳检查任务是否成功、失败就告警"这个监控脚本也依赖同一套私有通知基础设施，同样没有包含在本仓库里；如果需要，可以自己写一个读取 `automations/state/polymarket-watch.json` 状态文件的小脚本，配合 cron/launchd/systemd 等你熟悉的调度方式定时跑。

## 这是原始实现，不是教程化发布

这是作者本机可运行的原始实现，没有为通用发布做额外的教程化改写或架构简化。建议你的 Agent 直接阅读源码（`scan.sh`、`fetch.sh`、`appstore.sh`、`state.sh`、`filter.jq`、`merge.jq`、`SKILL.md`）理解整套机制的运行方式，再根据你自己的环境（是否有 Claude Code、是否用飞书、调度方式、部署路径等）判断哪些部分要保留、简化还是重写。

## 安装 / 怎么跑

代码本身是不依赖包管理器的 Bash + jq + Python3 脚本，`appstore.sh` 的 `commit` 模式额外用到系统自带的 `python3`。前置条件：`bash`、`jq`、`curl`、`python3`。

具体的运行步骤、参数约定、状态文件协议、报告结构和判定标准，完整写在 [`SKILL.md`](./SKILL.md) 里——这份文件本来就是设计给 AI Agent（如 Claude Code）按步骤执行的任务说明，人类维护者也可以直接读它理解整个流程，这里不重复抄一遍。

单元测试（`merge.jq`/`filter.jq`/`scan.sh`/`state.sh`/`appstore.sh` 的沙箱化用例）：

```bash
bash tests/run-tests.sh
```

## 文件说明

- `scan.sh` — Polymarket 一键固定覆盖扫描（抓取 → 落盘 → 机械候选筛选）的受控入口
- `fetch.sh` — Polymarket Gamma API 单次抓取（scan.sh 的底层调用，也可单独用于排障/补查）
- `appstore.sh` — App Store 中美四榜抓取、基线对比、快照提交（两阶段：scan 产出候选，commit 才落地正式快照）
- `state.sh` — 运行状态文件（`running`/`success`/`failed`/`abandoned`）与降级报告的唯一受控写入通道
- `filter.jq` / `merge.jq` — Polymarket 市场数据合并去重与候选筛选的 jq 逻辑
- `SKILL.md` — 给 Agent 执行的完整任务说明（判定标准、报告结构、模型路由、失败处理等）
- `tests/` — 上述脚本的自测用例（fixture 数据均为合成测试数据，不含真实市场/应用信息）

<!-- skill-support -->
<a id="skill-help"></a>

## 联系与反馈

> 我在用[错误乱码](https://github.com/ruodou233#找到我)免费分享的「[科技情报与市场异动](https://github.com/ruodou233/polymarket-anomaly-watch)」。有建议、需要帮助，或者想定制新功能，都可以让 AI 帮你[反馈](https://github.com/ruodou233/polymarket-anomaly-watch/issues/new)或提交 PR。

<details>
<summary>联系方式和更新设置</summary>

小红书「错误乱码」 · 微信公众号「能工智人错误乱码」 · B 站「若逗道人」

模型或外部服务可能另行收费。

[版本](https://github.com/ruodou233/polymarket-anomaly-watch/tags) · [更新说明](https://github.com/ruodou233/polymarket-anomaly-watch/releases)　发现新版时，助手会简述变化，问你要不要更新。平时不额外提示版本。想自动检查，可以告诉助手“以后用时帮我查新版”。说“不再提示和检查”即可关闭。支持 Python 3.9+ 的助手可在技能目录运行 `python3 -I scripts/skill_update.py --online`，读取 GitHub 公开版本清单，缓存 24 小时。GitHub 能看到请求来源。脚本不上传对话或本地文件，也不自动安装。

</details>
<!-- /skill-support -->

## License

MIT，见 [LICENSE](./LICENSE)。
