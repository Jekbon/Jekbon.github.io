---
title: "01 · 架构与容量规划"
date: 2026-12-02T10:00:00+08:00
draft: false
description: "集群/节点/分片模型、节点角色、集群发现选举与仲裁、分片分配恢复重定位、韧性拓扑设计（按集群规模）、容量规划、读写路径要点。"
tags: ["Elasticsearch", "架构", "容量规划"]
series: "Elasticsearch 9.5.7 运维"
---

> 整理自 Elastic 官方文档 elastic/docs-content + elastic/elasticsearch 仓库原文（220+ 篇），整理日期 2026-12-02，版本基线 Elasticsearch 9.5.7（2026-11-23）。
>
> **本系列（Elasticsearch 9.5.7 运维）**：[01 架构与容量规划](/posts/es-01-arch-capacity/) · [02 系统准备与安装部署](/posts/es-02-install/) · [03 配置与安全加固](/posts/es-03-config-security/) · [04 集群日常运维](/posts/es-04-daily-ops/) · [05 数据生命周期与备份恢复](/posts/es-05-lifecycle-backup/) · [06 升级与监控](/posts/es-06-upgrade-monitor/) · [07 性能调优与故障排查](/posts/es-07-perf-troubleshoot/) · [08 命令与 API 速查](/posts/es-08-cli-api/)


> 来源:`deploy-manage/distributed-architecture/*`、`deploy-manage/production-guidance/availability-and-resilience/*`、`deploy-manage/production-guidance/optimize-performance/size-shards.md`

---

## 1. 集群 / 节点 / 分片模型

- **集群(cluster)**:由 `cluster.name` 标识,一组互相发现并协作的节点。节点只有 `cluster.name` 完全一致才能加入同一集群。
- **节点(node)**:集群中的单个 Elasticsearch 实例。每个节点承担一个或多个**角色(role)**。
- **分片(shard)**:索引的水平切分单元,本质是一个独立的 Lucene 索引。分主分片(primary)与副本分片(replica)。
- **关键约束**:主分片数在索引创建后**不可变**(只能 split / shrink / reindex 重建);副本数可随时动态调整。

数据分布的三层视角:

```
索引 (index)
 └── 主分片 0..N-1  ← 文档按 hash(routing) % N 路由
      └── 副本分片(每个主分片 0..R 份,不与主分片同节点)
```

---

## 2. 节点角色(node.roles)

`node.roles` 是 9.x 的推荐写法(旧的 `node.master` / `node.data` / `node.ingest` 布尔写法已废弃)。默认情况下**每个节点拥有全部角色**。

### 2.1 角色清单

| 角色 | 说明 | 运维要点 |
|---|---|---|
| `master` | 可被选为 master 节点,负责集群状态管理 | 生产建议 3 个专职 master,不承接客户端请求 |
| `voting_only` | 与 `master` 组合使用:参与选举但永不成为 master(纯 tiebreaker) | 资源要求低,可作为轻量第三票 |
| `data` | 通用数据节点(不属于任何分层) | 与 `data_*` 分层角色互斥使用 |
| `data_content` | 内容层:非时序数据(商品目录、文章库) | **必需层**;系统索引与非数据流索引默认落此层 |
| `data_hot` | 热层:时序数据的最新、高频访问部分 | 承担写入负载,优先 SSD/NVMe |
| `data_warm` | 温层:较少访问、很少更新的时序数据 | 可用较慢磁盘,通常配可搜索快照 |
| `data_cold` | 冷层:很少访问但需可搜索 | 可用 fully mounted 可搜索快照,**无需副本**(靠快照恢复),存储可省一半 |
| `data_frozen` | 冻结层:极少访问、永不更新 | 仅存 partially mounted 可搜索快照,相比温层可扩展存储容量 **最多 20 倍** |
| `ingest` | 写入前执行 ingest pipeline 做转换与富化 | 写入压力大时应独立部署,不要与 `master`/`data` 混用 |
| `remote_cluster_client` | 可作为跨集群客户端(CCS / CCR) | CCS 与 CCR 必需;transform 跨集群时也必需 |
| `ml` | 运行机器学习任务 | 用 ML 功能时集群至少要有一个 ml 节点 |
| `transform` | 执行 transform 任务 | 用 transform 时至少要有一个;强烈建议同时给 `remote_cluster_client` |
| `[]`(空列表) | **协调-only 节点**:只接收请求并协调执行,不存数据 | 显式写 `node.roles: [ ]` 才会生效 |

### 2.2 角色组合示例

```yaml
# 协调-only 节点(客户端流量入口)
node.roles: [ ]

# 专职 master
node.roles: [ master ]

# 纯 tiebreaker(轻量第三票,资源可小)
node.roles: [ master, voting_only ]

# 热层数据节点
node.roles: [ data_hot, data_content, ingest ]

# 冻结层(依赖可搜索快照)
node.roles: [ data_frozen ]

# ML 节点
node.roles: [ ml, remote_cluster_client ]
```

### 2.3 功能对角色的隐性依赖

| 功能 | 需要的角色 |
|---|---|
| 跨集群搜索 CCS / 跨集群复制 CCR | `remote_cluster_client` |
| Ingest pipeline | `ingest` |
| Fleet / 连接器 / transform | `transform`(跨集群场景还需 `remote_cluster_client`) |
| 机器学习(异常检测等) | `ml` |
| 系统索引、非数据流索引 | `data_content`(内容层必须存在) |

### 2.4 变更已有节点的角色(高危)

节点角色变更不是无损操作,官方明确的处置顺序:

- **想去掉某节点的 `data` 角色** → 先用 allocation filter 把该节点上的分片全部迁走,再改角色。
- **想让节点既非 `data` 也非 `master`** → 最省事的做法是**用空 data path 启一个全新节点**,配好目标角色;若需保数据,同样先用 allocation filter 迁移。

> 原因:数据节点本地持有分片数据 + 对应索引元数据 + 集群级元数据;master-eligible 节点持有全量索引元数据与集群元数据。角色直接摘除会导致这些状态无处安放。

---

## 3. 集群发现、选举与仲裁

### 3.1 发现机制(seed hosts)

- 无任何网络配置时,ES 绑定回环地址并扫描本机 `9300`–`9305` 端口自动组网(仅适合开发)。
- 跨主机组集群必须配置静态设置 `discovery.seed_hosts`,列出所有 **master-eligible 且大概率存活可达**的节点地址。

```yaml
discovery.seed_hosts:
  - 192.168.1.10:9300        # 端口可省,默认 9300
  - 192.168.1.11             # 域名解析出多个 IP 时会逐个尝试
  - seeds.mydomain.com
  - [0:0:0:0:0:ffff:c0a8:10c]:9301   # IPv6 必须用方括号包裹
```

首次引导集群还需 `cluster.initial_master_nodes`(用 `node.name` 精确匹配,FQDN 与裸主机名不可混用):

```yaml
cluster.initial_master_nodes:
  - master-node-a
  - master-node-b
  - master-node-c
```

> ⚠️ **集群形成后必须删除或注释掉 `cluster.initial_master_nodes`**。多节点集群中,首节点被引导为单节点集群时不会自动写入 `discovery.seed_hosts`,需手工补齐,否则重启会触发 discovery configuration bootstrap check 失败。

### 3.2 投票配置(voting configuration)与仲裁

- **投票配置** = 参与决策(选 master、提交集群状态)的 master-eligible 节点集合。决策需要**超过半数**节点响应才算成功。
- 通常投票配置 == 当前在集群中的全部 master-eligible 节点,但增删节点期间会短暂不一致。
- **偶数个 master-eligible 节点**:ES 会主动把一个排除在投票配置外以保证奇数规模。这**不会降低**容错能力,反而略微提升 —— 网络对半分区时,含多数票的那一半仍能工作。
  - 例:4 个 master 节点若全在投票配置,任何决策需 ≥3 票,只能容忍 1 个故障,且对半分区时两边都无多数 → 集群停摆。若投票配置只含 3 个,决策需 2 票,对半分区时有一侧仍可用。
- **铁律**:**不得同时停掉投票配置中一半或以上的节点**。
  - 3 或 4 个 master-eligible 节点 → 容忍 1 个不可用
  - ≤2 个 master-eligible 节点 → 必须全部存活

查看当前投票配置:

```console
GET /_cluster/state?filter_path=metadata.cluster_coordination.last_committed_config
```

### 3.3 高可用的最低要求

> HA 集群需要**至少 3 个 master-eligible 节点,且其中至少 2 个不是 voting-only 节点**。

若 3 个节点里有 2 个是 voting-only,则 master 只能是第三个节点 → 该节点成为单点故障。

### 3.4 选举行为

- 任何 master-eligible 节点都能发起选举;为降低撞车概率,各节点的选举时机是**随机调度**的。
- 选举失败会退避重试,直到选出 master(概率上必然成功)。
- 选举相关超时由 `cluster.election.*` 系列设置控制。

### 3.5 故障检测(fault detection)

两个方向的周期性健康检查:

| 检查 | 方向 | 说明 |
|---|---|---|
| **follower check** | master → 各节点 | master 周期性确认节点仍连接且健康 |
| **leader check** | 各节点 → master | 节点周期性确认 master 健康 |

关键行为:

- 允许**偶发**失败或超时;只有连续多次失败才判定节点故障。阈值由 `cluster.fault_detection.*` 控制。
- 但如果检测到**连接断开(disconnected)**,视为立即失败,**绕过超时与重试设置**:master 立刻尝试移除该节点;节点发现 master 断开则立刻重启发现流程去选新 master。
- **数据路径健康检查**:每个节点周期性向磁盘写入一个小文件再删除。若发现数据路径不健康,该节点会被移出集群直到路径恢复。由 `monitor.fs.health.*` 控制。
- **集群状态发布超时**:若节点无法在合理时间内应用新的集群状态,master 会将其移出集群。默认超时 **2 分钟**(从集群状态更新开始计时)。

> 运维提示:节点频繁进出集群(日志中反复出现 node left / node rejoined)通常指向 GC 长暂停、磁盘 IO 卡顿、网络抖动或数据路径故障,而不是 ES 本身的问题。排查入口见 [07-性能调优与故障排查](07-性能调优与故障排查.md)。

---

## 4. 分片分配、恢复与重定位

### 4.1 三个概念的区分

| 概念 | 触发时机 | 主要调节手段 |
|---|---|---|
| **分配 allocation** | 新索引创建、副本补齐、节点加入后的均衡 | 集群级 + 索引级 allocation 设置 |
| **恢复 recovery** | 首次建索引、节点重启后用本地数据补齐主分片、从主分片建副本、分片重定位、快照还原、clone/shrink/split | `indices.recovery.*` |
| **重定位 relocation** | 集群均衡、维护排空节点 | `cluster.routing.rebalance.*` |

### 4.2 两层配置

- **集群级分片分配设置**(`cluster.routing.allocation.*`):控制全集群的分片副本如何分配与均衡。典型用途:按可用区分布、维护时禁止使用某些节点。
- **索引级分片分配设置**(`index.routing.allocation.*`):控制某个索引的分片落在哪里。典型用途:把索引限定到某数据分层、限定到带特定属性的节点。

### 4.3 延迟分配(避免节点重启引发雪崩)

节点离开集群后,默认行为会引发一连串昂贵操作:

1. 该节点上的主分片 → 副本提升为主
2. 补齐缺失副本 → **每个新副本都要跨网络全量拷贝主分片**
3. 重新均衡 → 更多分片跨节点搬迁

节点几分钟后回来,又要再均衡一次。这会造成大量无谓网络流量。

解决方案 —— 延迟分配:

```console
PUT _all/_settings
{
  "settings": {
    "index.unassigned.node_left.delayed_timeout": "5m"
  }
}
```

延迟期间的行为:

- master 仍会提升副本为主(保证可写可查)
- master 记录日志说明分配被延迟及时长
- 集群保持 **yellow**(有未分配副本)
- 节点在 timeout 内返回 → 缺失副本重新分配到该节点,**已 sync-flush 的分片几乎立即恢复**

监控延迟中的未分配分片:`GET _cluster/health` 返回 `delayed_unassigned_shards` 字段。

**节点确认永久不回来** → 把 timeout 设为 `0`,立即触发分配:

```console
PUT _all/_settings
{ "settings": { "index.unassigned.node_left.delayed_timeout": "0s" } }
```

### 4.4 分片分配感知(机架 / 可用区)

避免同一分片的主副本落在同一机架或同一可用区:

```yaml
# 1) 每个节点声明自定义属性(elasticsearch.yml 或 -E 启动参数)
node.attr.rack_id: rack_one
```

```console
// 2) 告诉 ES 分配时考虑该属性(集群更新设置 API,多个属性用逗号分隔)
PUT _cluster/settings
{
  "persistent": {
    "cluster.routing.allocation.awareness.attributes": "rack_id"
  }
}
```

**强制感知(forced awareness)**:当某个 zone 整体挂掉时,防止 ES 把全部副本堆到剩余 zone:

```yaml
cluster.routing.allocation.awareness.attributes: zone
cluster.routing.allocation.awareness.force.zone.values: zone1,zone2   # 列出所有可能的 zone 值
```

> ECK 3.4+ 可直接用 NodeSet 的 `zoneAwareness` 字段自动配置,这是 K8s 环境的推荐做法。

### 4.5 分配监控 API

| 目的 | API |
|---|---|
| 解释某分片为何未分配(排障首选) | `GET _cluster/allocation/explain` |
| 各节点分片数与磁盘占用 | `GET _cat/allocation?v` |
| 集群整体健康 | `GET _cluster/health` |
| 进行中的恢复 | `GET _cat/recovery?v` |
| 单个恢复详情 | `GET <index>/_recovery` |

---

## 5. 韧性拓扑设计(按集群规模)

### 5.1 单节点集群

一个节点承担所有角色(ES 默认给单节点分配全部角色)。**无任何容错能力**,仅用于开发测试。

### 5.2 两节点集群 ❌ 不推荐生产

- 建议两个都是数据节点,`index.number_of_replicas: 1`(默认),保证每个分片在两节点上都有冗余。
- **只把其中一个设为 master-eligible**,这样能确定谁是 master,集群可容忍另一个节点故障。
- 若两个都 master-eligible → 选举需要 2 票,**任一节点不可用集群就挂**。
- 理论上不可能配置出"容忍任意一个节点故障"的两节点集群:无法区分"对端故障"与"网络中断",若两边都能独立选举就会脑裂并丢数据。ES 的做法是**宁可不选 master** 也不冒脑裂风险。

### 5.3 两节点 + tiebreaker ✅ 最小可生产拓扑

- 加第三个节点,三个都 master-eligible → 选举只需 2 票,**可容忍任意单节点故障**。
- 第三节点可设为 **voting-only 专职 tiebreaker**(`node.roles: [ master, voting_only ]`),资源要求低:不执行搜索、不协调客户端请求、永不当选 master。
- 原本两个节点**不能**设为 voting-only(否则 master 只能是第三个 → 单点)。
- 客户端请求应均衡发到两个非 tiebreaker 节点,**不要发给 tiebreaker**;也不要只发给其中一个。
- 配置客户端时给出多个节点地址,或使用有韧性的负载均衡器。

### 5.4 三节点集群 ✅

- 三个都是数据节点,非可搜索快照索引至少 1 副本(部分索引可配 2 副本,使每节点都持有一份)。
- 三个都 master-eligible → 任意两个即可完成选举。可容忍任一单节点故障。
- 客户端请求应均衡分布到三个节点。

### 5.5 超过三节点:开始角色专职化

- 按职责拆分:数据节点、ingest 节点、ML 节点等,各自独立扩容。
- **master-eligible 节点数建议限制在 3 个**:master 不像其他角色那样可横向扩展(永远只选一个当 master),数量过多会拖长选举时间。
- 大集群中配置**专职 master 节点**,并且**不要向它们发送任何客户端请求** —— master 被无关负载压垮会导致整个集群不稳定。
- 可选:把其中一个 master-eligible 节点设为 voting-only。例如 2 个专职 master + 1 个"数据节点兼 voting-only master",第三个节点在选举中当 tiebreaker 但永不当选。

### 5.6 健康集群验收清单

- [ ] `GET _cluster/health` 状态为 **green**
- [ ] 至少 2 个数据节点
- [ ] 每个非可搜索快照索引的每个分片,除主分片外**至少 1 个副本**
- [ ] 至少 3 个 master-eligible 节点,且其中至少 2 个不是 voting-only
- [ ] 客户端配置了多个节点地址,或前置了有韧性的负载均衡器

---

## 6. 容量规划

### 6.1 分片大小与数量

| 指标 | 推荐值 | 说明 |
|---|---|---|
| 单分片大小 | **10 GB – 50 GB** | 无硬性上限,但经验值 |
| 单分片文档数 | **< 2 亿** | 理论上限约 20 亿+,但性能急剧下降 |
| 每 GB master 堆承载索引数 | **≤ 3000 个索引** | 例:专职 master 4GB 堆 → 集群索引数应 < 12000 |
| 每节点非冻结分片数 | **≤ 1000**(集群分片限制强制) | 冻结节点上限 3000 |

为什么不能无限拆分片:**搜索是每分片单线程执行**。搜 1000 个 50MB 的分片远比搜 1 个 50GB 分片昂贵。同时每个索引/分片/段/字段都有固定开销(集群状态、堆内存)。

反向问题(oversharding)与超大分片同样有害:分片过大会拖慢搜索并延长故障后的恢复时间。

**ILM 场景的落地配置**:把 rollover 动作的 `max_primary_shard_size` 设为 `50gb`(避免超过 50GB)、`min_primary_shard_size` 设为 `10gb`(避免小于 10GB)。

**已超标索引的修复**:分片不可变,大小一旦确定就无法原地调整,必须复制数据:

- `POST <index>/_split` —— 增加主分片数
- 建目标索引 + `_reindex` —— 重新设定分片数
- 两者都需要先确保有足够磁盘容纳副本数据

### 6.2 堆内存规划

数据节点堆内存需求 ≈ 三部分之和:

| 组成 | 来源 | 查询方式 |
|---|---|---|
| 集群状态中的 mapping 元数据 | `total_deduplicated_mapping_size_in_bytes` | `GET _cluster/state/metadata` 相关统计 |
| 数据节点每个已映射字段的额外堆开销 | `total_estimated_overhead_in_bytes` | `GET _nodes/stats` |
| 基线 + 业务负载(写入/搜索/聚合) | 经验值 **0.5 GB** 起 | 轻负载可更少,重负载需更多 |

官方示例:上述三项分别为 1GB + 1GB + 0.5GB = 2.5GB,则该节点 4GB 堆是够用的。

字段开销与**段数量 × 字段数量 × 字段名长度**相关(每段每字段都要在堆上存一份字段名,ISO-8859-1 或 UTF-16 编码)。段多、字段多、字段名长的场景必须计入这部分。

### 6.3 减少分片总数的手段

1. **建覆盖更长时间跨度的索引**(配合 ILM rollover 阈值调大)
2. **删除空索引或无用索引**:`GET _cat/count/<index>?v=true` 确认后 `DELETE`
3. **低峰期 force merge**:`POST <index>/_forcemerge`(减少段数,降堆开销)
4. **shrink 索引**:减少主分片数(索引需先只读)
5. **删索引而不是删文档**:按索引粒度淘汰数据,不要逐文档 delete
6. **时序数据用数据流 + ILM/DLM** 管理
   - 想减少新索引的分片数 → 改索引模板里的 `index.number_of_shards`
   - 想要更大分片/更少 backing index → 调大 rollover 阈值
   - 想要更短跨度的索引 → 降低 delete 阶段的 `min_age`,更早删除旧索引

### 6.4 硬件与部署原则

- **生产建议 ES 独占主机**(或作为主机上的主要服务)。自动 JVM 堆 sizing 等功能假定 ES 是主机/容器上唯一的资源密集应用。可以共存轻量 agent(如采集集群统计),但**重量级 Logstash 必须独立主机**。
- 堆只占一半内存,另一半留给**文件系统缓存**(Lucene 严重依赖 OS page cache)。堆设太大 → ES 性能下降且可能被 OS 杀掉。
- 同主机跑多个 ES 节点时,**所有节点堆总和不超过可用内存的 50%**。
- 50% 是安全上界,不是最优值。更小的堆可能性能更好(留出更多文件系统缓存)。

---

## 7. 读写路径要点(运维相关)

- **写入**:文档先路由到主分片所在节点,主分片写入成功后**并行**转发给所有副本;所有 in-sync 副本确认后返回成功。
- **搜索**:分 query 与 fetch 两阶段,协调节点向每个相关分片发起 query,汇总排序后再向命中的分片 fetch 文档内容。
- **副本对吞吐的影响并非总是正向**:副本能分担搜索,但每次写入都要同步到副本,写入密集场景加副本反而降低吞吐。

> 详细的失败处理语义(分片失败、`_shards.failed`、写一致性)见 `_sources/deploy-manage/distributed-architecture/reading-and-writing-documents.md`。
