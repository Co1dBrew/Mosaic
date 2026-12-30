# Mosaic 埋点方案与规范 v1.0

| 项目 | 内容 |
|---|---|
| 文档状态 | 待评审 |
| 适用版本 | App ≥ v1.0 |
| 上报方式 | 本地落盘（SQLite），**不出设备** |
| 作者 | Qingdong |

---

## 1. 设计原则

### 1.1 隐私边界（硬约束）

Mosaic 的产品承诺是「检索全程在本机完成、不上传笔记内容」。埋点**不得破坏这一承诺**，因此定为三条红线：

| 红线 | 说明 |
|---|---|
| **零内容** | 任何事件都不得记录笔记正文、标题、检索词原文、文件名、URL。只记录**结构化元数据**（长度、数量、类型、耗时、枚举值）。 |
| **零上传** | 事件写入本地 SQLite，与笔记库物理隔离；导出需用户在设置页手动触发。 |
| **可关闭** | 设置页提供开关，默认开启，关闭后立即停止写入并支持一键清除历史。 |

> 检索词不记原文，改记 `query_len`（字符数）与 `query_lang`（zh/en/mixed）。这样既能分析「短查询是否召回不足」，又不落任何用户内容。

### 1.2 事件粒度

只埋**能驱动决策**的事件。判断标准：这个事件能回答哪个具体问题？答不上来就不埋。

---

## 2. 命名规范

### 2.1 事件名

格式：`对象_动作`，全小写下划线，动词用过去式或原形保持一致（本项目统一用**原形**）。

```
✅ note_create      search_query      summary_generate
❌ createNote       SearchQuery       gen_summary_v2
```

- 对象名用产品术语表（见 PRD 第 2 章）：`folder` / `note` / `block` / `search` / `summary`
- 禁止在事件名里带版本号或 A/B 分支，版本靠 `schema_ver` 参数区分

### 2.2 参数名

- 全小写下划线；布尔以 `is_` / `has_` 开头；耗时统一以 `_ms` 结尾；数量以 `_count` 结尾
- 枚举值必须来自代码中已有的 `String` enum，禁止手写字面量

| 枚举参数 | 取值来源 | 取值 |
|---|---|---|
| `block_kind` | `BlockKind` | text / image / audio / file / link |
| `image_source` | `ImageSource` | camera / library |
| `retrieval_mode` | `RetrievalMode` | keyword / vector / hybrid |

### 2.3 版本管理

- 每条事件带 `schema_ver`（整数，从 1 开始）
- **只增不改**：参数含义变更必须新增参数名，旧参数保留一个版本后废弃
- 新增 / 废弃事件走第 6 章评审流程

---

## 3. 公共参数

所有事件自动附带，业务方无需手写：

| 参数 | 类型 | 说明 |
|---|---|---|
| `event_id` | UUID | 事件唯一 ID，去重用 |
| `event_name` | String | 见第 4 章 |
| `ts` | Int64 | 毫秒时间戳（UTC） |
| `session_id` | UUID | 一次前台会话；退到后台 ≥ 30 分钟视为新会话 |
| `install_id` | UUID | 安装标识，首次启动生成，卸载即失效（不可跨设备关联） |
| `app_ver` | String | 应用版本 |
| `os_ver` | String | iOS 版本 |
| `device_model` | String | 机型标识（如 iPhone14,2） |
| `schema_ver` | Int | 事件结构版本 |

---

## 4. 事件清单

### 4.1 生命周期

| 事件名 | 触发时机 | 专有参数 | 能回答什么 |
|---|---|---|---|
| `app_launch` | 应用进入前台 | `is_cold`(Bool), `launch_ms`(Int) | 冷启耗时分布；DAU |
| `app_background` | 应用退到后台 | `session_ms`(Int) | 单次使用时长 |

### 4.2 笔记与内容块 —— 核心创作漏斗

| 事件名 | 触发时机 | 专有参数 | 能回答什么 |
|---|---|---|---|
| `folder_create` | 新建文件夹成功 | `folder_count`(Int) | 用户如何组织内容 |
| `note_create` | 新建笔记成功落库 | `folder_note_count`(Int) | 创作频次 |
| `note_open` | 进入笔记编辑页 | `block_count`(Int), `age_days`(Int) | 新建为主还是回看为主 |
| `note_delete` | 删除笔记 | `block_count`(Int), `age_days`(Int) | 误建率 |
| `block_add` | `insertBlock` 成功 | `block_kind`, `image_source`?, `char_len`?(Int), `duration_ms`?(Int), `file_ext`?(String) | **多模态混排到底用不用** |
| `block_delete` | `deleteBlock` | `block_kind` | 哪类块最易被删 |
| `tag_add` | `addTopicAsTag` | `is_from_ai`(Bool) | AI 推荐标签是否被采纳 |

> `block_add` 是全套埋点里最重要的一个。产品的核心主张是「一条笔记混装 5 类媒体」，这个事件直接验证主张成不成立。

### 4.3 AI 摘要

| 事件名 | 触发时机 | 专有参数 | 能回答什么 |
|---|---|---|---|
| `summary_generate` | 发起摘要请求 | `kind`(base/update/regenerate), `provider`, `input_char_len`, `image_count` | 摘要用量与成本 |
| `summary_result` | 请求返回 | `is_success`, `latency_ms`, `error_code`?, `output_char_len`? | 成功率与时延分布 |
| `summary_view` | 展开摘要贴纸 | `kind`, `update_log_count` | **生成了有没有人看** |
| `summary_clear` | 清除摘要 | — | 摘要质量差的信号 |

> `summary_generate` 与 `summary_view` 的比值是这个功能的真实价值指标：只生成不看 = 功能自嗨。

### 4.4 检索 —— 对应离线评测的线上验证

| 事件名 | 触发时机 | 专有参数 | 能回答什么 |
|---|---|---|---|
| `search_open` | 进入检索页 | `entry`(home/note) | 入口分布 |
| `search_query` | 防抖后真正发起检索 | `query_len`, `query_lang`, `retrieval_mode`, `has_scope`(Bool) | 查询特征 |
| `search_result` | 结果返回 | `result_count`, `latency_ms`, `retrieval_mode`, `is_upgraded`(Bool) | **P95 时延（对齐离线 130ms 预算）** |
| `search_no_result` | `QueryPhase == .noResults` | `query_len`, `query_lang` | **零结果率；短查询是否召回不足** |
| `search_result_click` | 点击某条结果 | `rank`(Int, 从 1 起), `time_to_click_ms` | **线上 Recall@1 的代理指标** |
| `search_abandon` | 退出检索页且无点击 | `query_count`, `dwell_ms` | 检索失败的真实规模 |
| `search_retry_semantic` | `retrySemantic()` | — | 关键词路不满意的比例 |

> `search_result_click` 的 `rank` 分布是这套埋点的核心产出：离线评测测出 Recall@1 = 0.478，线上「首条点击占比」应当与之同向。**两者背离就说明评测集与真实查询分布不一致**，这正是评测体系需要迭代的信号。

### 4.5 设置与导出

| 事件名 | 触发时机 | 专有参数 |
|---|---|---|
| `provider_config` | 切换 / 配置 AI 服务商 | `provider`, `is_custom` |
| `note_export` | 导出笔记 | `format`, `block_count` |
| `tracking_opt_out` | 关闭埋点开关 | — |

---

## 5. 分析口径

所有口径以**自然日（设备本地时区）**为单位，跨零点归入起始日。

### 5.1 活跃

| 指标 | 定义 |
|---|---|
| DAU | 当日有 ≥1 条 `app_launch` 的 `install_id` 去重数 |
| 人均使用时长 | 当日 `app_background.session_ms` 之和 ÷ DAU |

### 5.2 留存（Cohort）

以 `install_id` 首次 `app_launch` 当日为 D0。

```
Dn 留存率 = (D0 群体中在第 n 天有 app_launch 的人数) / (D0 群体总人数)
```

统计 D1 / D7 / D30，与 Quick BI 那套手游看板口径保持一致，便于横向对照。

### 5.3 创作漏斗

```
app_launch → note_create → block_add(≥1 非 text) → summary_generate → summary_view
```

每一步转化率 = 本步去重用户数 / 上一步去重用户数。**重点看第 3 步**：如果大量用户只写纯文字，说明「多模态混排」这个核心卖点没有被使用。

### 5.4 检索质量

| 指标 | 定义 |
|---|---|
| 零结果率 | `search_no_result` / `search_query` |
| 首条命中率（线上） | `search_result_click(rank=1)` / `search_result` |
| 放弃率 | `search_abandon` / `search_open` |
| 检索 P95 时延 | `search_result.latency_ms` 的 P95，按 `retrieval_mode` 分组 |

---

## 6. 变更评审流程

新增或废弃事件需走以下四步，避免埋点腐化：

1. **提案** —— 在本文件提 PR，说明「要回答什么问题」「现有事件为何不够」
2. **评审** —— 检查：命名合规？是否触碰隐私红线？是否与既有事件重复？
3. **实现** —— 代码内枚举 + 单测覆盖新事件的参数完整性
4. **验收** —— 本地跑一次，用 `tools/` 下的导出脚本确认字段齐全、无内容泄漏

废弃事件保留一个版本，标注 `@deprecated` 与移除版本号。

---

## 7. 埋点自检清单

发版前逐条确认：

- [ ] 所有新增事件已登记在第 4 章
- [ ] 无事件记录笔记正文 / 标题 / 检索词原文 / 文件名 / URL
- [ ] 枚举参数取值均来自代码 enum，无手写字面量
- [ ] 耗时参数单位为毫秒且以 `_ms` 结尾
- [ ] 设置页开关可用，关闭后无写入
- [ ] 导出文件抽样人工检查，确认零内容泄漏
