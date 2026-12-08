---
title: "Kafka 4.4（03）：升级、场景与规模化"
date: 2026-12-02T16:00:00+08:00
draft: false
description: "升级与降级（含新协议最低降级版本）、高可用灾备与跨集群（ELR/分层存储/MM2）、多租户与容量治理、常见坑清单、应用场景与选型、集群规模瓶颈症状与解决方案、配置模板与命令速查。"
tags: ["Kafka", "升级", "选型", "容量规划"]
series: "Kafka 4.4 运维"
---

> 整理自 Apache Kafka 官方 4.4 文档，整理时间 2026-12-02。非官方内容已标注：附录 A.4 的 systemd 单元为实践示例；§14.2 瓶颈矩阵中的「定位路径」与 §14.3 扩容决策顺序是按官方机制推导的运维实践（官方文档未给出每 broker 分区数等硬性上限）。
>
> **本系列**：[01 版本、架构与 KRaft 部署](/posts/kafka-01-deploy/) · [02 安全、监控与日常运维](/posts/kafka-02-ops/) · [03 升级、场景与规模化](/posts/kafka-03-scale/) · [04 故障排查实战](/posts/kafka-04-troubleshooting/)

## 1. 升级与降级

### 1.1 升级前置条件（4.x 通用）

- **4.x 只支持 KRaft**：ZooKeeper 模式集群必须先迁移。官方路径：**用桥接版本 3.9**（最后一个桥接版）执行 ZK→KRaft 迁移，再升 4.x。
- 升级到 4.2/4.3/4.4 要求软件与 **metadata.version ≥ 3.3.x**（3.3 是 KRaft 被认定生产可用的首个版本）。KRaft 但版本 < 3.3.x 的集群：**先升 3.9.x**，再升 4.x。
- 4.4.0 官方支持"从 3.3.x ~ 4.3.0 任一版本"升级。
- 客户端兼容性（对 4.0 broker）：**3.x 客户端/Streams/Connect 全兼容**；2.1~2.8 部分/有限兼容；**≤2.0 不兼容**（pre-0.10 协议已删，KIP-896）。

### 1.2 滚动升级标准流程（官方 4.x 步骤）

```bash
# 1) 逐台 broker：停机 → 换代码 → 启动，全部换完后观察集群行为与性能
# 2) 确认无误后"定格"升级：
bin/kafka-features.sh --bootstrap-server localhost:9092 upgrade --release-version 4.4
#    （也可只升单个特性：--feature kraft.version=1）
```

- **定格前**可以回滚到旧版本；**定格后**能否降级取决于 metadata 变更。

### 1.3 降级规则（关键）

- 每个 `MetadataVersion` 带一个"是否有元数据变更"的布尔标记。**只有当前版本与目标版本之间所有版本都无元数据变更时才可降级**。
- 官方明示：**4.3 不支持元数据降级**（`IBP_4_3_IV0(30,"4.3","IV0",true)` 有变更）；**4.2 支持**（`IBP_4_2_IV1(29,"4.2","IV1",false)` 无变更）；**4.0 不支持**（`IBP_4_0_IV1(23,"4.0","IV1",true)`）。
- 另一个降级约束：**KIP-848 新消费者协议在 4.0 定格后自动启用**；一旦有消费组用了新协议，集群**只能降到 3.4.1 或更新**。
- 4.4 的 `unregister-controller`（KIP-1312）需要 metadata.version **4.4-IV2**。

### 1.4 静态 quorum → 动态 quorum（4.1+）

```bash
# 1) 查看当前 kraft.version（FinalizedVersionLevel 0 = 静态）
bin/kafka-features.sh --bootstrap-controller localhost:9093 describe
# 2) 升级特性版本
bin/kafka-features.sh --bootstrap-server localhost:9092 upgrade --release-version 4.1
#    或 bin/kafka-features.sh --bootstrap-server localhost:9092 upgrade --feature kraft.version=1
# 3) 确认升级成功后，改所有节点（控制器 + broker）配置：
#    删除 controller.quorum.voters，加入 controller.quorum.bootstrap.servers，滚动重启
```

> 历史坑：4.0 时代**不能**从静态 voter 直接升到动态 voter（KAFKA-16538，官方兼容性矩阵明确标注）；4.1 起才有上述受支持路径。

### 1.5 ZK → KRaft 迁移后的行为差异清单

- 被移除的配置：全部 `zookeeper.*`、`password.encoder.*`、`control.plane.listener.name`、`controlled.shutdown.max.retries`/`controlled.shutdown.retry.backoff.ms`、`reserved.broker.max.id`、`broker.id.generation.enable`、`inter.broker.protocol.version`、`leader.imbalance.per.broker.percentage`。
- KRaft 下敏感数据存在记录里且**不加密**（ZK 模式的 password encoder 机制没了）。
- 控制面功能并入 Kafka 自身：用 `controller.listener.names` + `listeners` + `listener.security.protocol.map` 配置。
- broker 关停由 quorum 控制器管理（自动 leader 转移 + 元数据更新），比 ZK 模式更可靠，无需重试参数。
- `node.id` 取代 broker id 自动生成机制。
- 策略类（`CreateTopicPolicy`/`AlterConfigPolicy`）**部署到控制器**并在那里配 `create.topic.policy.class.name`/`alter.config.policy.class.name`；从 ZK 迁移时记得把 JAR 从 broker 挪到控制器。
- 自定义 `KafkaPrincipalBuilder` 必须实现 `KafkaPrincipalSerde`。
- 监控看板需按系列 02 第 2.4 节替换已移除的 ZK/ControlPlane 指标。

---

## 2. 高可用、灾备与跨集群

### 2.1 副本与可用性基线

- RF=3 + `min.insync.replicas=2` + 生产者 `acks=all` 是常见生产组合：坏 1 台不影响读写，坏 2 台仍可读、写入受限。
- `unclean.leader.election.enable=false`（默认）：宁可分区不可用也不丢数据。
- **ELR（4.0 引入，4.1 起新集群默认启用）**在"严格 minISR"下扩大了安全可选 leader 的范围，减少不可用窗口。开关是特性版本 `eligible.leader.replicas.version`（1 开 / 0 关，降级安全）。
- **ELR 启用后的 `min.insync.replicas` 约束（官方明列）**：
  - 集群级 `min.insync.replicas` 若不存在会被自动补上（值取 active controller 的静态配置）；
  - **不允许删除**集群级 `min.insync.replicas`；
  - 集群级该值一旦被更新（即使值没变），**所有 ELR 状态会被清空**；
  - broker 级原先设的 `min.insync.replicas` 会被移除，需要的话请设到集群级；
  - **不允许修改 broker 级** `min.insync.replicas`；
  - topic 级 `min.insync.replicas` 被修改时，该 topic 的 ELR 状态会被清空。
- ELR 信息可通过 `DescribeTopicPartitions` API / admin client describe topic 查看。

### 2.2 多机房部署原则（官方 Datacenters）

- 推荐：**每个机房一套本地集群**，应用只连本地集群，机房间用镜像（MM2）同步；可另建"聚合集群"供需要全局视图的应用读取。
- 优点：各机房可独立运行，机房间链路断开时本地仍可用，镜像落后、链路恢复后自动追上。
- **不建议单集群跨高延迟链路多机房**：写入复制延迟极高，且链路断开时无法在所有地点保持可用。
- 确实要跨 WAN 读写时：Kafka 生产者/消费者天然批量，可在高延迟链路上跑高吞吐，但需调大 `socket.send.buffer.bytes` / `socket.receive.buffer.bytes`（broker 与客户端都要）。

### 2.3 MirrorMaker 2（跨集群复制）

- 基于 Kafka Connect 框架，用 connector 从源集群消费、往目标集群生产。能力：复制 topic 数据 + topic 配置 + **消费组及其 offset**（用于应用在集群间迁移）+ **ACL**；保留分区结构；自动发现新 topic/分区；提供端到端复制延迟等指标；容错且可水平扩展。
- 典型场景：异地多活/容灾、边缘集群汇聚到中心集群、生产/测试物理隔离、云迁移与混合云、合规要求。
- **复制流（replication flow）**语法 `{source}->{target}`，可组合出复杂拓扑：
  - 双活：`A->B`、`B->A`
  - 主备：`A->B`
- 关键配置：

```properties
# 每个集群别名必须有 bootstrap.servers（必填）
primary.bootstrap.servers = broker1-primary:9092,broker-11-primary:9092
secondary.bootstrap.servers = broker5-secondary:9092,broker6-secondary:9092
# 也可单独指定 admin 客户端地址
us-west.admin.bootstrap.servers = broker57-primary:9092

# 全局默认复制哪些 topic（正则，默认 .* 即全部）
topics = .*
# 按流覆盖
primary->secondary.topics = foobar-topic, quux-.*
us-west->us-east.topics = foo.*, bar.*
```

- 目标集群 topic 命名由 `replication.policy.class` 决定（默认 `DefaultReplicationPolicy`，通常给 topic 名加集群别名前缀），可自定义实现。
- 注意：多个 MirrorMaker 进程通过**目标集群**共享配置；若这些进程对同一目标集群的配置不一致会产生冲突（例如两个进程分别配 `A->B.topics=foo` 和 `A->B.topics=bar`）。

### 2.4 分层存储（Tiered Storage，KIP-405）

- 两层：本地层（broker 本地盘，服务 tail read，走 page cache）+ 远端层（HDFS/S3 等，存已完成的日志段，用于回填与故障恢复）。
- **默认关闭**：`remote.log.storage.system.enable=false`；设为 true 才启动相关服务。
- 需要外部插件实现 `RemoteStorageManager`（远端段与索引生命周期）与 `RemoteLogMetadataManager`：
  - `remote.log.storage.manager.class.name` / `remote.log.storage.manager.class.path`
  - `remote.log.metadata.manager.class.name` / `remote.log.metadata.manager.class.path.`（前缀）
- topic 级用 `remote.storage.enable=true` 开启，本地保留用 `local.retention.ms` / `local.retention.bytes`（必须 ≤ 总 `retention.ms`/`retention.bytes`）。
- 4.3 新增：`remote.log.metadata.topic.min.isr`（默认 2，可用 `kafka-configs.sh` 修正已存在的 `__remote_log_metadata`）、`remote.log.metadata.admin.` 前缀（独立配置元数据 topic 的 admin client）、`follower.fetch.last.tiered.offset.enable`（默认 false；开启后新加入的空 follower 直接跳到"最早待上传 offset"，大幅缩短大 topic 的副本引导时间；配套 ListOffsets v11 的 `EARLIEST_PENDING_UPLOAD_TIMESTAMP(-6)`）。
- 4.4 新增：`remote.copy.lag.bytes` / `remote.copy.lag.ms`（KIP-1241，延迟上传以降低远端冗余）；`local.retention.ms` 在段内最大记录时间戳"在未来"时改用段最后修改时间作为年龄锚点（此前这类段永不被时间保留策略删除，只能等 `local.retention.bytes` 触发，KAFKA-20609）。
- **版本选择警告（官方发布说明）**：4.3.0/4.3.1 存在严重分层存储 bug——`KAFKA-20732`（size-based retention 在 leader 选举后可能删除本地与远端**仍在保留期内**的数据）与 `KAFKA-20979`（时间索引截断），**均在 4.3.2 修复**。用分层存储务必 ≥ 4.3.2（或直接 4.4.0）。

---

## 3. 多租户与容量治理

官方 Multi-Tenancy 章节要点：

1. **命名空间靠 topic 命名层级**（topic 不能改名，只能建新 topic + 搬数据 + 删旧的）：
   - 按团队：`<organization>.<team>.<dataset>.<event-name>`，如 `acme.infosec.telemetry.logins`
   - 按项目/产品：`<project>.<product>.<event-name>`，如 `mobility.payments.suspicious`
   - **不要**把易变信息（消费者名）或别处已有的技术元数据（分区数、配置）放进 topic 名。
2. **强制命名规范的四种手段**：前缀 ACL（KIP-290，`--resource-pattern-type Prefixed`）；自定义 `CreateTopicPolicy`（KIP-108，`create.topic.policy.class.name`，KRaft 下部署在控制器）；用 ACL 禁止普通用户建 topic、由外部自动化代建；`auto.create.topics.enable=false`（官方提醒：不能只靠这一条）。
3. **按租户配保留策略**：`retention.bytes`（大小）、`retention.ms`（时间），兼顾容量与 GDPR 类合规。
4. **授权是多租户最高频工作**：优先用前缀 ACL 批量授权（如给 Alice 授 `acme.infosec.` 前缀的 producer 权限），在"开发便利（少而宽的 ACL）"与"安全严格（多而窄的 ACL）"之间取舍。

```bash
bin/kafka-acls.sh --bootstrap-server localhost:9092 --add --allow-principal User:Alice \
  --producer --resource-pattern-type prefixed --topic acme.infosec.
```

5. **隔离靠配额**：客户端配额（`producer_byte_rate`/`consumer_byte_rate`/`request_percentage`）、topic 操作配额（`controller_mutation_rate`）、服务端连接配额（`max.connections`、`max.connections.per.ip`、`max.connection.creation.rate`）。
6. **计量**：用 `kafka.log:type=Log,name=Size,<TOPIC>` 跟踪分区/topic 占用，对接近容量上限的租户告警。
7. **数据契约**：Kafka **不含** schema registry，需第三方实现；用于 schema 演进、历史与兼容性校验，防止脏数据写入。

---

## 4. 常见坑清单

**部署/初始化**

1. 生产用 combined 模式（`process.roles=broker,controller`）——官方明确不推荐，控制器无法独立滚动/扩缩。
2. 控制器数量用偶数或只有 1 个——必须 **2N+1**（3 或 5）。
3. 指望 Kafka 自动格式化空目录/自动生成 cluster ID——4.x 不会，必须先 `kafka-storage.sh format`；这是为了防止多数控制器带空日志选主导致丢已提交数据。
4. `--initial-controllers` 在各控制器上取值不一致。
5. 用**新版** `kafka-storage` 格式化后想跑**旧版** broker——4.4 起目录不前向兼容（KIP-1170），broker 版本必须 ≥ 工具版本。
6. `log.dirs` 留默认 `/tmp/kafka-logs`；控制器元数据盘与业务数据盘混用且不监控 quorum lag。

**操作系统**

7. `vm.max_map_count` 默认（约 65535）却规划几万分区 → 每段 2 个 map area，直接 `OutOfMemoryError (Map failed)` 崩溃。
8. fd 上限没调到 ≥10 万。
9. 数据盘与应用日志/系统盘共用；挂载没加 `noatime`。
10. 手工开启应用层 fsync（`log.flush.interval.*`）——官方建议保持默认，副本比本地 fsync 更可靠且性能更好。

**配置**

11. `advertised.listeners` 写错（客户端拿到不可达地址）；且 KRaft 下改它**必须重启**（不再支持动态修改）。
12. `controller.listener.names` 与 `inter.broker.listener.name` 配成同一个；纯 broker 节点漏配控制器监听器的安全属性。
13. `controller.quorum.bootstrap.servers` 的 host:port 没有真正路由到已暴露的控制器监听器。
14. 默认 `default.replication.factor=1` / `min.insync.replicas=1` / `auto.create.topics.enable=true` 直接上生产。
15. 仍在用 `broker.id`（4.4 弃用，5.0 移除）。
16. 少于 3 台 broker 却要用 share group，没把 `share.coordinator.state.topic.replication.factor/min.isr` 设为 1。

**Topic/分区**

17. 给内部 topic（`__consumer_offsets`、`__transaction_state`、`__share_group_state`、`__cluster_metadata`）手动扩分区 → 协调器映射错乱、状态不一致甚至损坏。
18. 扩分区后依赖 key 顺序的下游出问题（`hash(key)%N` 变了，且已有数据不会重分布）。
19. 消费者用 `auto.offset.reset=latest`，扩分区窗口期的新分区消息被跳过——官方建议 `by_duration`（consumer 协议 `PT5S`、classic `PT6M`），并注意客户端与 broker 时钟同步。

**迁移/限速**

20. 重分配完成后忘记跑 `--verify` 清除 throttle → 正常复制流量被长期限速。
21. throttle 设得比写入速率还低（`max(BytesInPerSec) > throttle`）→ 复制不推进；要盯 `FetcherLagMetrics,ConsumerLag` 是否持续下降。
22. 下线 broker 没先 cordon（`cordoned.log.dirs="*"`）就迁移/停机，或停机后忘记 `kafka-cluster.sh unregister --id`。
23. 机架感知下各 rack 的 broker 数量不等 → 小 rack 承担更多副本与复制开销。

**升级**

24. ZK 集群直接升 4.x——必须先用 **3.9 桥接版**迁移到 KRaft；KRaft 但 metadata < 3.3 的先升 3.9。
25. 以为随时能降级——定格 feature 版本后，只有区间内**无元数据变更**才可降（4.0、4.3 不可；4.2 可）；用过 KIP-848 新消费者协议后最低只能降到 3.4.1。
26. 4.0 时代试图从静态 voter 直接切动态 voter（KAFKA-16538 不支持）；4.1+ 才有 `kraft.version=1` 升级路径。
27. 升级 4.4 后 OAUTHBEARER broker 起不来——配了 `jwks.endpoint.url` 就必须同时配 `expected.audience` 与 `expected.issuer`（新 fail-fast 行为）。
28. ZK 迁移后策略类 JAR 还留在 broker 上（KRaft 下 `CreateTopicPolicy`/`AlterConfigPolicy` 跑在控制器）；自定义 `KafkaPrincipalBuilder` 没实现 `KafkaPrincipalSerde` 导致转发失败。
29. 监控看板仍用 ZK/ControlPlane 指标、`GroupMetadataManager` 旧指标（5.0 移除）。

**安全**

30. 关掉 SSL 主机名校验（`ssl.endpoint.identification.algorithm=`）图省事；证书没带 SAN。
31. 生产开远程 JMX 却不配认证（`JMX_PORT` + `KAFKA_JMX_OPTS`）。
32. 生产设 `allow.everyone.if.no.acl.found=true`（官方：主要适用于开发/测试/灰度）。
33. KRaft 集群只在 broker 配 `authorizer.class.name`——**所有节点**（含控制器）都要配 `StandardAuthorizer`。

**灾备/分层存储**

34. 单集群跨机房拉通（高延迟 + 网络分区时无法各地可用）。
35. 用 4.3.0/4.3.1 跑分层存储（KAFKA-20732 可能删掉仍在保留期内的数据，4.3.2 才修）。
36. MM2 多个进程对同一目标集群配置不一致导致冲突。

---

## 5. 应用场景与选型

### 5.1 官方列出的七类典型场景

| 场景 | 官方定位 | 流量特征（官方原文要点） | 运维侧重 |
|---|---|---|---|
| **Messaging**（消息传递） | 替代传统消息中间件，对标 ActiveMQ / RabbitMQ；用于解耦生产与处理、缓冲未处理消息；吞吐/分区/复制/容错优于多数消息系统 | "消息类用途通常吞吐相对不高，但可能需要低端到端延迟，且常依赖 Kafka 提供的强持久化保证" | RF=3 + `min.insync.replicas=2` + `acks=all`；`unclean.leader.election.enable=false`；盯 `TotalTimeMs` 分段延迟而非吞吐 |
| **Website Activity Tracking**（网站行为追踪） | Kafka 最初的场景：把用户行为（PV、搜索等）按活动类型分 topic 发布，供实时处理、实时监控，以及落 Hadoop/离线数仓 | "流量通常极高，每次页面浏览会产生多条活动消息" | 分区数按吞吐规划；开压缩；保留期可短；盯 `BytesInPerSec` 与容量 |
| **Metrics**（指标监控） | 聚合分布式应用的统计数据，形成集中式运营数据流 | 高频小消息、生产者众多 | 批量 + 压缩；按来源做配额隔离 |
| **Log Aggregation**（日志聚合） | 替代 Scribe / Flume 类方案；把日志抽象成消息流而非文件，更易支持多数据源与分布式消费 | 官方对比：性能同样好、**因副本而持久化更强**、端到端延迟低得多 | 大吞吐写入 → 磁盘吞吐是第一瓶颈（多盘、XFS）；`log.retention.*` 与容量治理 |
| **Stream Processing**（流处理） | 多阶段管道：原始 topic → 聚合/富化/清洗 → 新 topic 供后续处理；0.10.0.0 起提供 Kafka Streams（另有 Storm、Samza） | 派生 topic 成链、内部 topic 多 | Streams 内部 topic 的 RF；事务/幂等；Streams 组走新 rebalance 协议（4.4 起支持静态成员） |
| **Event Sourcing**（事件溯源） | 把状态变更按时序记录成日志；Kafka 支持超大日志存储，是这类应用的理想后端 | 数据量巨大、需长期保留 | 长保留 + **分层存储**（见本篇 2.4 节）；不能用 compaction（要完整时序） |
| **Commit Log**（提交日志） | 作为分布式系统的外部提交日志：节点间复制数据 + 故障节点重同步机制；用法类似 Apache BookKeeper | 关键状态数据 | **`log.cleanup.policy=compact`**；RF≥3；严格 minISR |

### 5.2 Log Compaction 适用的三类场景（官方 Design）

`log.cleanup.policy=compact` 保证**每个 key 至少保留最后一次的值**，使下游能仅凭该 topic 恢复完整状态快照，而不必保留全部变更历史。官方举的例子是用户邮箱变更流（`123 => bill@...` 多次更新，compaction 后仍能保证拿到最新那条）。三类用途：

1. **数据库变更订阅（CDC）**：同一份数据要同步到缓存、搜索集群、Hadoop。只处理实时更新时只需近期日志，但要**重建缓存或恢复故障搜索节点**时需要完整数据集 —— compaction 让同一个 topic 同时满足两种需求。
2. **事件溯源**：以变更日志作为应用的主存储，把查询处理与应用设计放在一起。
3. **高可用 journaling**：进程把本地状态变更写日志，故障后另一进程重放接管（如流式查询中的计数、聚合、group by 状态；官方点名 Samza 就是这么用的）。

### 5.3 官方设计动机：为什么 Kafka 更像"数据库日志"而不是 MQ

官方 Motivation 列出的需求直接决定了架构选择：

- 高吞吐，支撑实时日志聚合这类高流量事件流
- 优雅处理**大数据积压**，以支撑离线系统的周期性数据导入
- 低延迟投递，以支撑更传统的消息场景
- 支持分区化、分布式、实时的处理以产生**派生数据流** → 这就是分区模型与消费者模型的由来
- 数据要喂给其他服务系统，因此必须在机器故障时保证容错

官方结论：这些需求导致了一个"更像数据库日志而非传统消息系统"的设计。

### 5.4 设计机制 → 运维动作对照

| 官方机制 | 关键事实/数字 | 运维上意味着什么 |
|---|---|---|
| 顺序写 + pagecache | 6×7200rpm SATA RAID-5：顺序写约 **600MB/s**，随机写约 **100KB/s**（差 6000 倍以上） | 磁盘按顺序写吞吐选型；多盘比昂贵单盘划算（副本已提供冗余，RAID 的重建还会拖垮机器） |
| pagecache 而非进程内缓存 | 32GB 机器可得 **28~30GB** 有效缓存且无 GC 代价；进程重启后缓存仍热（进程内 10GB 缓存重建约需 10 分钟，冷启动性能极差） | **堆别开太大**（官方参考 6GB），内存留给 pagecache；别用 direct I/O；JVM 对象开销常使数据体积翻倍，这也是不用进程内缓存的原因 |
| O(1) 追加日志 vs BTree O(log N) | 磁盘寻道 10ms 一次且每盘一次只能一个，树结构在固定缓存下随数据增长呈**超线性**劣化 | 长保留期几乎不损性能 → event sourcing / 长时间回放可行；"一周保留"是官方举例的常规操作 |
| 消息集（message set）批量 | 网络请求成组、服务端整块追加、消费者整块线性拉取，把突发随机写变成线性写 | 生产者攒批参数（官方举例 64KB / 10ms 的延迟-吞吐权衡）；小消息高频场景务必开批量 |
| 零拷贝 sendfile | 传统路径 4 次拷贝 + 2 次系统调用 → sendfile 只剩拷到 NIC 那一次；消费者基本追平时**磁盘完全无读活动** | 多消费者共享同一份 pagecache，读侧扩展性好；**但开 SSL 后 sendfile 失效**（Kafka 不支持 in-kernel SSL_sendfile）→ TLS 会显著增加 CPU，可考虑仅边界加密、内网段 PLAINTEXT |
| 端到端批量压缩 | 支持 GZIP / Snappy / LZ4 / Zstd；**按批压缩远优于按条压缩**（冗余主要在消息之间，如 JSON 字段名、UA、公共字符串）；批在 broker 上解压校验后**仍以压缩形式落盘并原样传给消费者** | 瓶颈在网络（尤其跨 DC WAN）时优先上压缩；`compression.type=producer`（默认）保持生产者压缩格式，broker 不重压 |
| pull 模型 + long poll | 官方：推模型下消费者速率低于生产速率时会被打爆，"本质上等于 DoS"；拉模型下消费者只是落后、之后追上；long poll 避免空转轮询 | 消费者过载的表现是 **lag 上升而非崩溃** → 告警盯 `records-lag-max`；`fetch.wait.max.ms` / `fetch.min.bytes` 控制 long poll 行为 |
| 消费位点由消费者持有 | 官方：多数消息系统在 broker 上记录"已消费"，需要为每条消息维护多份状态（先锁定避免二次投递、再标记已消费以便删除）；Kafka 让消费者自己报 offset | 支持任意回放/重置（`--reset-offsets` 八种场景，§8.4）；broker 无每消息状态 → 可扩展；`offsets.retention.minutes`（默认 7 天）决定组空闲后 offset 保留多久 |
| ISR 模型（而非多数派） | 官方：**f+1 个副本可容忍 f 个故障**（多数派需 2f+1）；写入需**全部 ISR** 确认才算提交；ISR 变更持久化在集群元数据里 | RF=3 即可容忍 2 副本故障不丢已提交数据，比 Raft 式多数派省副本、省磁盘、吞吐更高；代价是慢副本会拖住提交（靠 `replica.lag.time.max.ms` 踢出 ISR） |
| `acks=all` 的真实语义 | 官方：`acks=all` 只等**当前 ISR**，不是全部指定副本。RF=2 且挂 1 台时 `acks=all` 仍会写成功，但此时再挂一台数据就丢 | **`acks=all` 必须配 `min.insync.replicas=2` 才有实际意义**（这是"要持久化还是要可用性"的显式选择） |
| 不要求 stable storage | 官方：磁盘错误是最常见故障且常不留完整数据；每次写 fsync 会慢 **2~3 个数量级**；副本重入 ISR 前必须完全重新同步 | 别开应用层 fsync（§3.4）；节点宕机丢掉未刷盘数据是可接受的，重入 ISR 会全量补齐 |
| 故障模型与 CAP | 官方：只处理 fail/recover 模型，**不处理拜占庭故障**；节点故障下经短暂 failover 仍可用，但**网络分区下可能不保持可用** | 不是 AP 系统：机房级网络分区时要接受部分分区不可写；跨机房用 MM2 而不是拉通单集群 |
| unclean leader election | 官方：全副本挂掉时两种选择——等 ISR 副本回来（一致性优先，0.11 起的默认）或让第一个回来的非 ISR 副本当 leader（可用性优先，`unclean.leader.election.enable=true`） | 默认宁可不可用也不丢数据；4.x 的 **ELR** 在不牺牲一致性的前提下扩大了可选 leader 范围（见本篇 2.1 节），减少了对 unclean 的需求 |
| 配额 | 官方 Design：客户端可能独占 broker 资源、造成网络饱和、**DoS 其他客户端甚至 broker 自身**；大型多租户集群里"一小撮行为不端的客户端就能拖垮守规矩的" | 见 §14.2-H 的配额体系与 8 级优先级 |

### 5.5 选型边界（官方明确的限制）

- **Windows 不是良好支持的平台**（官方：遇到过一些问题，目前支持不佳；Linux/Solaris 已测试）。
- **不内置 Schema Registry**，需第三方实现（数据契约、schema 演进场景必备，见 §11）。
- 分区数决定并行度上限；**不支持减少分区**；扩分区改变 key 分布且不重分布历史数据（见系列 02 第 3.2 节）。
- 单集群**不宜跨高延迟机房**（写复制延迟高，链路断则无法各地保持可用）。
- topic 名 ≤ **249 字符**（官方假设分区数不超过 10 万）。
- 多消费者场景读扩展性好，但**开 TLS 会失去零拷贝**，容量规划要计入这部分 CPU。

---

## 6. 集群规模：瓶颈、症状与解决方案

> **口径说明**：官方文档**没有给出"每 broker 最大分区数"这类硬性上限**，只给了换算关系（map area、fd）与一个参考实例（LinkedIn 集群）。下表中标注"官方"的均为文档原文事实，其余是按官方机制推导的定位路径。

### 6.1 规模分档与官方基准

| 档位 | 节点构成 | 主要约束 | 首要关注 |
|---|---|---|---|
| 开发/测试 | 1 台 combined（`format --standalone`） | 无冗余 | 别把这套搬上生产：内部 topic RF 需降到 1，且 combined 模式官方不推荐用于关键环境 |
| 小型生产 | 3 broker + 3 controller（分离部署） | RF=3 / minISR=2：坏 1 台读写不受影响，坏 2 台可读、写受限 | 内部 topic RF 默认 3（`offsets.topic.replication.factor`、`transaction.state.log.replication.factor`、`share.coordinator.state.topic.replication.factor`），**集群不足 3 台会创建失败** |
| 中型 | 3~10 broker，数千~上万分区 | fd、map area、启动恢复时间 | `vm.max_map_count`、`LimitNOFILE`、恢复进度指标 |
| 大型 | 10~50+ broker，数万分区 | 元数据规模、消费组 rebalance、迁移流量 | 控制器独立部署、KIP-848 新消费协议、throttle 管理 |
| 多集群/多地域 | 每 DC 一套 + MM2 | 跨域带宽、offset 翻译 | 复制流拓扑、`replication.policy.class`、压缩 |

**官方参考基准**（LinkedIn 最繁忙集群之一，峰值）：**60 brokers / 5 万分区（RF=2）/ 80 万 msg/s 入 / 300MB/s 入 + 1GB/s+ 出**；所有 broker 的 90 分位 GC 停顿约 21ms，young GC 少于 1 次/秒。这是官方给出的单集群量级锚点。

### 6.2 瓶颈矩阵：症状 → 定位指标 → 解决方案

#### A. 分区数量膨胀

| 项 | 内容 |
|---|---|
| 症状 | broker 崩溃并报 `OutOfMemoryError (Map failed)`；启动日志恢复极慢；fd 耗尽；元数据日志/快照膨胀 |
| 官方换算 | 每个日志段的 index + timeindex 各占 **1 个 map area（每段 2 个）**；每分区至少 2 个（单段时）；**5 万分区 → 10 万 map area**，而多数 Linux 默认 `vm.max_map_count` 约 65535 |
| 定位指标 | `kafka.log:type=LogManager,name=remainingLogsToRecover` / `remainingSegmentsToRecover`（恢复进度）、`ReplicaManager,name=PartitionCount`、`Log,name=NumLogSegments` |
| 方案 | ① 调大 `vm.max_map_count`；② fd ≥ 100000（官方起步值）；③ `num.recovery.threads.per.data.dir`（默认 2）按盘数调；④ **控制单 broker 分区数**（分区数 × 段数 = map area 消耗）；⑤ 控制器与 broker 分离部署，给控制器 5GB 内存 + 5GB 元数据盘；⑥ 用 `log.segment.bytes`（默认 1GB）避免小段过多 |

#### B. 单分区吞吐与并行度

| 项 | 内容 |
|---|---|
| 官方约束 | **每个分区必须完整落在一台 broker 上**；分区数决定 ① 单 topic 的数据与读写负载最多由多少台 broker 承载（20 分区 → 最多 20 台，不含副本）② 消费者的最大并行度 |
| 症状 | 加了 broker 但负载没变（新机器不干活）；消费者实例数超过分区数后不再提速；单分区成为热点 |
| 方案 | 新 broker 必须做 `kafka-reassign-partitions.sh` 迁移才有用（§8.5）；需要更高并行度就加分区，但要评估 key 分布变化，消费者改用 `auto.offset.reset=by_duration`（见系列 02 第 3.2 节）；热点分区靠 key 设计或增加分区解决，不能靠副本分担写（写只走 leader） |

#### C. 消费者组规模（rebalance 风暴）

| 项 | 内容 |
|---|---|
| 症状 | 大组成员变动引发全组停顿、重复消费；rebalance 耗时随成员数增长 |
| 官方方案 | **KIP-848 新消费者协议（4.0 GA）**，原文：提升了消费者组的**可扩展性**并简化了消费者；得益于**完全增量式**设计、不再依赖全局同步屏障，**rebalance 时间也缩短了** |
| 服务端化 | 心跳间隔与会话超时改由**服务端**控制：`group.consumer.heartbeat.interval.ms`（默认 5000）、`group.consumer.session.timeout.ms`；分配策略也在服务端：`group.consumer.assignors`（默认提供 `uniform` 与 `range`，默认用 `uniform`），客户端可用 `group.remote.assignor` 指定；4.3 起另有 `group.consumer.assignment.interval.ms`（默认 1s，此前等效为 0）；可自定义实现 `ConsumerGroupPartitionAssignor` |
| 客户端侧 | 需显式设 `group.protocol=consumer` 才启用；启用后 `heartbeat.interval.ms`、`session.timeout.ms`、`partition.assignment.strategy`、`enforceRebalance()` **不再可用**；正则订阅改为服务端 RE2J 求值 |
| 迁移 | 离线：停全组再以新协议启动；在线：滚动上线带 `group.protocol=consumer` 的消费者（首个新协议成员加入即完成 classic→consumer 转换，要求原 classic 组的 assignor 不含自定义元数据）；降级为反向过程（最后一个新协议成员离开时转回 classic） |
| 时间线（KIP-1274） | 3.7 Early Access → **4.0 GA** → 5.0 客户端默认新协议（仍支持 classic）→ 6.0 客户端只支持新协议（broker 仍向后兼容 classic） |
| 已知限制 | 不支持客户端自定义 assignor（反馈见 KAFKA-18327）；**rack-aware 分配尚未完全支持**（KAFKA-19387 进行中） |
| 附带影响 | 一旦有组用过新协议，集群**最低只能降级到 3.4.1**（见本篇 1.3 节） |
| 相关 | Streams 组的新 rebalance 协议（KIP-1071）4.2 起生产可用；4.4 起 Streams 支持静态成员（`group.instance.id`，需 broker ≥4.4，否则致命错误） |

#### D. 磁盘容量与保留期

| 项 | 内容 |
|---|---|
| 症状 | 容量告警；合规要求长保留但盘不够 |
| 定位指标 | `kafka.log:type=Log,name=Size,topic=,partition=`、`name=RetentionSizeInPercent`（占 `retention.bytes` 的百分比；分层存储 topic 返回 0，清理延迟时可能 >100%） |
| 方案 | ① `retention.ms`/`retention.bytes` + `log.retention.check.interval.ms`（默认 5 分钟）；② **分层存储**：`remote.log.storage.system.enable=true` + `local.retention.ms/bytes`，冷段落 S3/HDFS（见本篇 2.4 节）；③ keyed 数据改 **compaction** 只留最新值；④ 4.3 `follower.fetch.last.tiered.offset.enable` 让新副本直接跳到"最早待上传 offset"，大幅缩短大 topic 的副本引导时间；⑤ 4.4 `remote.copy.lag.bytes` / `remote.copy.lag.ms` 延迟上传以降低远端冗余成本 |
| 版本警告 | 分层存储务必 **≥4.3.2**（4.3.0/4.3.1 的 KAFKA-20732 会在 leader 选举后删掉本地与远端**仍在保留期内**的数据；KAFKA-20979 时间索引截断同样在 4.3.2 修复） |

#### E. 网络带宽与复制放大

| 项 | 内容 |
|---|---|
| 症状 | 网卡打满；`ReplicationBytesInPerSec/OutPerSec` 相对 `BytesInPerSec/BytesOutPerSec` 占比过高；跨机架流量大 |
| 方案 | ① **端到端批量压缩**——官方：跨 DC 的管道瓶颈常是网络带宽而非 CPU/磁盘，且按批压缩比按条压缩比高得多；② 用好 ISR 模型的副本效率（f+1 容忍 f，不必像多数派那样 2f+1，等于省一份副本的带宽与磁盘）；③ **机架感知** `broker.rack` 且各 rack broker 数相等（否则 broker 少的 rack 承担更多副本与复制开销）；④ `num.replica.fetchers`（默认 1，总 fetcher 数 = 该值 × broker 数）与 `replica.fetch.max.bytes`（默认 1MB）；⑤ 迁移必限速 `--throttle` / `--replica-alter-log-dirs-throttle`，并及时 `--verify` 清除；⑥ 跨地域改走 MM2，并按官方建议调大 `socket.send.buffer.bytes` / `socket.receive.buffer.bytes`（默认各 102400） |
| 注意 | 开 SSL 失去 sendfile 零拷贝 → 同等流量下 CPU 与延迟上升（§13.4）；`MessageConversionsTimeMs` 非 0 说明在做消息格式转换，也在吃 CPU 与带宽 |

#### F. CPU / 请求处理能力

| 项 | 内容 |
|---|---|
| 症状 | 请求排队、端到端延迟上升、生产者超时 |
| 定位指标 | `KafkaRequestHandlerPool,name=RequestHandlerAvgIdlePercent`（理想 **>0.3**）、`SocketServer,name=NetworkProcessorAvgIdlePercent`（理想 **>0.3**）、`RequestChannel,name=RequestQueueSize`、`RequestMetrics,name=RequestQueueTimeMs`（排队）/ `LocalTimeMs`（leader 处理）/ `RemoteTimeMs`（等 follower，acks=-1 时非零）/ `ResponseSendTimeMs` |
| 方案 | ① `num.io.threads`（默认 8）、`num.network.threads`（默认 3，**除控制器监听器外每个 listener 各有独立线程池**，多监听器场景要按此估算）；② `queued.max.requests`（默认 500）/ `queued.max.request.bytes` 防雪崩；③ **配额限流**：官方经验——多租户集群里用请求速率配额（`request_percentage`）隔离用户，**往往比带宽配额影响更大**，因为过量 CPU 消耗会直接压低 broker 能有效服务的带宽；④ 服务端连接配额 `max.connections` / `max.connections.per.ip` / `max.connection.creation.rate`（均可按 `listener.name.` 前缀细分）；⑤ 4.4 起可用新的 Linux I/O 指标（7 个 `/proc/self/io` 字段）分析 page cache 命中率与写放大 |

#### G. 元数据面 / 控制器压力

| 项 | 内容 |
|---|---|
| 症状 | 建 topic / 改配置 / 分区变更变慢；控制器复制 lag 增大；元数据盘写满；控制器频繁切换 |
| 定位 | `kafka-metadata-quorum.sh describe --status`（ClusterId、LeaderId、LeaderEpoch、HighWatermark、MaxFollowerLag、CurrentVoters/Observers）与 `describe --replication`（各节点 LogEndOffset、Lag、LastFetchTimestamp、LastCaughtUpTimestamp） |
| 方案 | ① 控制器 **3 或 5 台独立部署**（2N+1；combined 模式无法独立滚动/扩缩）；② 官方容量建议：**5GB 内存 + 5GB 元数据盘**（控制器把全部元数据常驻内存）；③ 快照与段参数：`metadata.log.max.record.bytes.between.snapshots`（默认 20MB）、`metadata.log.max.snapshot.interval.ms`（默认 1 小时）、`metadata.log.segment.bytes`（1GB）、`metadata.log.segment.ms`（7 天）；④ **`controller_mutation_rate` 配额**（KIP-599）限制建/删/改 topic 的速率，防高频 topic 操作打爆控制器；⑤ `auto.create.topics.enable=false` 减少意外 topic；⑥ 注意 `CreateTopicPolicy`/`AlterConfigPolicy` **跑在控制器上**，重策略会消耗控制器资源；⑦ quorum 参数：`controller.quorum.election.timeout.ms`（1000）、`fetch.timeout.ms`（2000）、`append.linger.ms`（25） |

#### H. 多租户规模（噪声邻居）

官方 Design → Quotas 的原始论述：客户端可能生产/消费极大量数据或以极高速率发请求，从而**独占 broker 资源、造成网络饱和、DoS 其他客户端乃至 broker 自身**；在大型多租户集群中"一小撮行为不端的客户端就能拖垮守规矩的客户端"，因此配额是必需品；把 Kafka 作为服务对外提供时，还能据此按合同约定执行 API 限额。

| 维度 | 官方机制 |
|---|---|
| 两类客户端配额 | **网络带宽配额**（byte-rate 阈值，0.9 起）、**请求速率配额**（占网络+I/O 线程时间的百分比，0.11 起）；另有 topic 变更速率配额 `controller_mutation_rate`（KIP-599） |
| 分组粒度 | `(user, client-id)`、`user`、`client-id`；**同一配额组的所有连接共享该配额**（例：user=test-user + client-id=test-client 配 10MB/s，则由该用户该 client-id 的所有生产者实例共享这 10MB/s） |
| 未认证客户端 | user principal 由 broker 通过可配置的 PrincipalBuilder 归组 |
| 优先级（官方 8 级，从具体到宽泛） | 匹配的 user+client-id → 匹配的 user + 默认 client-id → 匹配的 user → 默认 user + 匹配的 client-id → 默认 user + 默认 client-id → 默认 user → 匹配的 client-id → 默认 client-id |
| 生效方式 | user 与 (user, client-id) 级覆盖**写入元数据日志**，所有 broker 读取后**立即生效，无需滚动重启**；默认配额也可同机制动态更新 |
| 配套隔离 | 层级命名 + 前缀 ACL、`Log,name=Size` 按 topic 计量与告警、`auto.create.topics.enable=false`、`create.topic.policy.class.name` 约束建 topic（见本篇 3 章） |
| 观测 | `kafka.server:type={Produce\|Fetch},user=,client-id=` 的 `throttle-time`（理想 0）与 `byte-rate`；`type=Request` 的 `request-time` |

#### I. 跨地域规模

| 项 | 内容 |
|---|---|
| 官方结论 | **不建议**单集群跨高延迟链路多机房：写入复制延迟极高，且机房间网络不可用时无法在所有地点保持可用 |
| 方案 | 每机房一套本地集群 + **MM2** 镜像；应用只连本地集群；需要全局视图时另建**聚合集群**供只读；链路断开时镜像落后、恢复后自动追上 |
| 拓扑 | active/active（`A->B` + `B->A`）、active/passive（`A->B`）、边缘→中心聚合 |
| MM2 能力 | 复制 topic 数据 + topic 配置 + **消费组及 offset**（用于应用在集群间迁移）+ **ACL**；保留分区结构；自动发现新 topic/分区；提供端到端复制延迟等指标；容错且可水平扩展 |
| WAN 调优 | Kafka 生产/消费天然批量，可在高延迟链路跑高吞吐，但需调大 broker 与客户端的 `socket.send.buffer.bytes` / `socket.receive.buffer.bytes`；配合压缩 |
| 坑 | 多个 MM2 进程通过**目标集群**共享配置，对同一目标集群配置不一致会冲突（§10.3） |

#### J. 可用性与规模的权衡

- 控制器 **2N+1**：3 台容忍 1 故障、5 台容忍 2 故障；**多数派存活才可写**。
- ISR 模型：**RF = f+1 可容忍 f 个副本故障**而不丢已提交数据；`min.insync.replicas` 决定"还剩几个副本时仍允许写"。
- 官方明示：Kafka 在节点故障下经短暂 failover 后仍可用，但**在网络分区下可能不保持可用**。
- **ELR**（4.0 引入、4.1 起新集群默认启用）在严格 minISR 规则下扩大安全可选 leader 范围，减少不可用窗口；选举顺序 ISR → ELR → 最后已知 leader（见本篇 2.1 节）。
- 大集群变更必须分批：滚动升级/重启逐台做；下线走 cordon → 迁移 → 停机 → unregister（§8.7）；迁移限速并及时清 throttle（§8.5）。
- 优雅停机（`controlled.shutdown.enable=true`，默认开）把每分区不可用时间压到几毫秒——大规模滚动运维的前提。

### 6.3 扩容决策顺序（按官方机制推导的实操路径）

1. **CPU/IO 打满且分区已均衡** → 加 broker，然后**必须**执行分区重分配（否则新 broker 不承载任何数据分区，"不会做任何工作，直到有新 topic 创建"——官方原文）。
2. **单盘容量或 IO 打满** → 加盘，用 `--replica-alter-log-dirs-throttle` 做目录间迁移；下线旧盘走 cordon 流程。
3. **消费者并行度不够** → 加分区（先评估 key 顺序影响，消费者切 `by_duration`）。
4. **容量不够但数据访问冷** → 分层存储 / 缩短 retention / keyed 数据改 compaction。
5. **网络不够** → 开压缩、核对 RF 与机架分布、迁移限速；跨地域改 MM2 分流。
6. **元数据操作变慢** → 控制器独立部署 + `controller_mutation_rate` 配额 + 关自动建 topic。
7. **消费组 rebalance 拖累** → 切 KIP-848 新协议（服务端分配、增量式、无全局屏障）。
8. **多机房需求** → 每 DC 一集群 + MM2，不要拉通单集群。

### 6.4 规模相关官方数字速查

| 项目 | 官方数字 |
|---|---|
| 顺序写 vs 随机写 | 约 600MB/s vs 约 100KB/s（6×7200rpm SATA RAID-5，差 6000 倍以上） |
| pagecache 可用量 | 32GB 机器 → 28~30GB（无 GC 代价，重启后仍热） |
| 参考集群 | 60 brokers / 5 万分区（RF=2）/ 80 万 msg/s / 300MB/s 入 / 1GB/s+ 出 / GC P90 ≈21ms |
| 控制器资源 | 5GB 内存 + 5GB 元数据盘（典型集群足够） |
| 文件描述符 | ≥ 100000（官方起步值） |
| map area | 每段 2 个；每分区 ≥2 个；`vm.max_map_count` 默认约 65535；5 万分区需 10 万 |
| XFS vs EXT4 | Request Local Time 约 160ms vs 250ms+ |
| sendfile | 4 次拷贝 + 2 次系统调用 → 1 次拷贝；**SSL 下失效** |
| topic 名长度 | ≤249 字符（官方假设分区数不超过 10 万） |
| 关键超时 | `replica.lag.time.max.ms`=30000（踢出 ISR）、`group.consumer.heartbeat.interval.ms`=5000（服务端心跳）、`broker.session.timeout.ms`（KRaft 下判定 broker 存活的心跳超时）、`controller.quorum.election.timeout.ms`=1000 / `fetch.timeout.ms`=2000 |
| 快照 | 元数据快照触发：距上次快照 20MB 或 1 小时 |

---

## 附录 A：配置模板

> 以下按官方文档示例整理（`config/controller.properties`、`config/server.properties` 为 4.x 发行包内的 KRaft 配置）。生产请配合系列 02 第 1 章的安全配置。

**A.1 独立控制器节点（动态 quorum，推荐）**

```properties
process.roles=controller
node.id=1
listeners=CONTROLLER://controller1.example.com:9093
controller.quorum.bootstrap.servers=controller1.example.com:9093,controller2.example.com:9093,controller3.example.com:9093
controller.listener.names=CONTROLLER
# 元数据目录（不设则用 log.dirs 第一个目录）；官方建议控制器 5GB 内存 + 5GB 元数据盘
log.dirs=/data/kraft-metadata
metadata.log.dir=/data/kraft-metadata
```

**A.2 Broker 节点（官方 listener 示例形状）**

```properties
process.roles=broker
node.id=101
listeners=BROKER://broker1.example.com:9092
advertised.listeners=BROKER://broker1.example.com:9092
inter.broker.listener.name=BROKER
controller.quorum.bootstrap.servers=controller1.example.com:9093,controller2.example.com:9093,controller3.example.com:9093
controller.listener.names=CONTROLLER
listener.security.protocol.map=BROKER:PLAINTEXT,CONTROLLER:PLAINTEXT
log.dirs=/data/kafka-logs
broker.rack=rack-1

# 线程/连接（默认值，按机器规格调整）
num.network.threads=3
num.io.threads=8
num.replica.fetchers=1
socket.send.buffer.bytes=102400
socket.receive.buffer.bytes=102400

# 生产基线（覆盖默认值）
auto.create.topics.enable=false
default.replication.factor=3
min.insync.replicas=2
offsets.topic.replication.factor=3
transaction.state.log.replication.factor=3
transaction.state.log.min.isr=2
unclean.leader.election.enable=false
controlled.shutdown.enable=true
auto.leader.rebalance.enable=true

# 保留策略
log.retention.hours=168
log.segment.bytes=1073741824
log.retention.check.interval.ms=300000
```

**A.3 Combined 节点（仅开发/测试）**

```properties
process.roles=broker,controller
node.id=1
listeners=BROKER://:9092,CONTROLLER://:9093
inter.broker.listener.name=BROKER
controller.quorum.bootstrap.servers=localhost:9093
controller.listener.names=CONTROLLER
listener.security.protocol.map=BROKER:PLAINTEXT,CONTROLLER:PLAINTEXT
log.dirs=/tmp/kraft-combined-logs
offsets.topic.replication.factor=1
transaction.state.log.replication.factor=1
transaction.state.log.min.isr=1
```

**A.4 systemd 单元（示例，非官方文档内容）**

```ini
[Unit]
Description=Apache Kafka (KRaft)
After=network.target

[Service]
Type=simple
User=kafka
Environment="KAFKA_HEAP_OPTS=-Xmx6g -Xms6g"
Environment="KAFKA_JVM_PERFORMANCE_OPTS=-XX:MetaspaceSize=96m -XX:+UseG1GC -XX:MaxGCPauseMillis=20 -XX:InitiatingHeapOccupancyPercent=35 -XX:G1HeapRegionSize=16M -XX:MinMetaspaceFreeRatio=50 -XX:MaxMetaspaceFreeRatio=80 -XX:+ExplicitGCInvokesConcurrent"
# JMX 需要时再开，并务必配置认证/SSL
# Environment="JMX_PORT=9999"
ExecStart=/opt/kafka/bin/kafka-server-start.sh /opt/kafka/config/server.properties
ExecStop=/opt/kafka/bin/kafka-server-stop.sh
Restart=on-failure
LimitNOFILE=100000

[Install]
WantedBy=multi-user.target
```

---

## 附录 B：常用命令速查

```bash
# ===== 初始化 =====
KAFKA_CLUSTER_ID="$(bin/kafka-storage.sh random-uuid)"
bin/kafka-storage.sh format --cluster-id $KAFKA_CLUSTER_ID --standalone --config config/controller.properties   # 首控制器
bin/kafka-storage.sh format --cluster-id $KAFKA_CLUSTER_ID --config config/server.properties                    # broker
bin/kafka-storage.sh format --cluster-id $KAFKA_CLUSTER_ID --no-initial-controllers --config config/controller.properties  # 追加控制器
bin/kafka-server-start.sh config/server.properties     # 启动（-daemon 后台）
bin/kafka-server-stop.sh

# ===== 状态 =====
bin/kafka-metadata-quorum.sh --bootstrap-server localhost:9092 describe --status
bin/kafka-metadata-quorum.sh --bootstrap-server localhost:9092 describe --replication
bin/kafka-features.sh --bootstrap-server localhost:9092 describe
bin/kafka-cluster.sh api-versions --bootstrap-server localhost:9092      # 4.4，替代 kafka-broker-api-versions.sh
bin/kafka-broker-api-versions.sh --bootstrap-server localhost:9092       # 已弃用
bin/kafka-topics.sh --bootstrap-server localhost:9092 --list
bin/kafka-topics.sh --bootstrap-server localhost:9092 --describe --under-replicated-partitions
bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 --describe --group my-group --state

# ===== 特性版本 =====
bin/kafka-features.sh --bootstrap-server localhost:9092 upgrade --release-version 4.4
bin/kafka-features.sh --bootstrap-server localhost:9092 upgrade --feature kraft.version=1

# ===== 控制器增删（动态 quorum）=====
bin/kafka-metadata-quorum.sh --command-config config/controller.properties --bootstrap-server localhost:9092 add-controller
bin/kafka-metadata-quorum.sh --bootstrap-server localhost:9092 remove-controller --controller-id 2 --controller-directory-id <dirId> [--unregister]
bin/kafka-cluster.sh unregister-controller --bootstrap-server localhost:9092 --id 2

# ===== 分区迁移 =====
bin/kafka-reassign-partitions.sh --bootstrap-server localhost:9092 --topics-to-move-json-file t.json --broker-list "5,6" --generate
bin/kafka-reassign-partitions.sh --bootstrap-server localhost:9092 --reassignment-json-file plan.json --execute --throttle 50000000
bin/kafka-reassign-partitions.sh --bootstrap-server localhost:9092 --reassignment-json-file plan.json --additional --execute --throttle 700000000
bin/kafka-reassign-partitions.sh --bootstrap-server localhost:9092 --reassignment-json-file plan.json --verify   # 顺带清 throttle
bin/kafka-leader-election.sh --bootstrap-server localhost:9092 --election-type preferred --all-topic-partitions

# ===== 下线 =====
bin/kafka-configs.sh --bootstrap-server localhost:9092 --alter --add-config cordoned.log.dirs="*" --entity-type brokers --entity-name 1
bin/kafka-cluster.sh unregister --bootstrap-server localhost:9092 --id 1

# ===== 配额 =====
bin/kafka-configs.sh --bootstrap-server localhost:9092 --alter --add-config 'producer_byte_rate=1024,consumer_byte_rate=2048,request_percentage=200' --entity-type users --entity-name user1
bin/kafka-configs.sh --bootstrap-server localhost:9092 --describe --entity-type users --entity-name user1

# ===== ACL =====
bin/kafka-acls.sh --bootstrap-server localhost:9092 --add --allow-principal User:Bob --producer --topic Test-topic
bin/kafka-acls.sh --bootstrap-server localhost:9092 --list --topic Test-topic
bin/kafka-acls.sh --bootstrap-server localhost:9092 --remove --allow-principal User:Bob --producer --topic Test-topic

# ===== 调试 =====
bin/kafka-dump-log.sh --cluster-metadata-decoder --files <metadata_log_dir>/__cluster_metadata-0/00000000000000000000.log
bin/kafka-metadata-shell.sh --snapshot <metadata_log_dir>/__cluster_metadata-0/<offset>-<epoch>.checkpoint
bin/kafka-console-consumer.sh --bootstrap-server localhost:9092 --topic t --from-beginning
bin/kafka-producer-perf-test.sh --topic t --num-records 100000 --record-size 1024 --throughput -1 --producer-props bootstrap.servers=localhost:9092
```

---

## 附录 C：官方文档链接（4.4）

| 主题 | URL |
|---|---|
| 下载/版本 | https://kafka.apache.org/community/downloads/ |
| 文档首页（新版分站结构） | https://kafka.apache.org/documentation/ |
| Quick Start | https://kafka.apache.org/44/getting-started/quickstart/ |
| 升级说明（含各版本 Notable changes） | https://kafka.apache.org/44/getting-started/upgrade/ |
| KRaft vs ZooKeeper（差异清单） | https://kafka.apache.org/44/getting-started/zk2kraft/ |
| 兼容性矩阵 | https://kafka.apache.org/44/getting-started/compatibility/ |
| Docker | https://kafka.apache.org/44/getting-started/docker/ |
| Broker 配置全表 | https://kafka.apache.org/44/configuration/broker-configs/ |
| Topic 配置全表 | https://kafka.apache.org/44/configuration/topic-configs/ |
| KRaft 运维 | https://kafka.apache.org/44/operations/kraft/ |
| Java 版本 | https://kafka.apache.org/44/operations/java-version/ |
| 硬件与操作系统 | https://kafka.apache.org/44/operations/hardware-and-os/ |
| 监控 | https://kafka.apache.org/44/operations/monitoring/ |
| 基础运维操作 | https://kafka.apache.org/44/operations/basic-kafka-operations/ |
| 多机房 | https://kafka.apache.org/44/operations/datacenters/ |
| 多租户 | https://kafka.apache.org/44/operations/multi-tenancy/ |
| 分层存储 | https://kafka.apache.org/44/operations/tiered-storage/ |
| ELR | https://kafka.apache.org/44/operations/eligible-leader-replicas/ |
| 消费者 Rebalance 协议（KIP-848） | https://kafka.apache.org/44/operations/consumer-rebalance-protocol/ |
| 官方 Use Cases（七类场景） | https://kafka.apache.org/44/getting-started/uses/ |
| 设计文档（持久化/效率/零拷贝/复制/compaction/配额） | https://kafka.apache.org/44/design/design/ |
| Geo-Replication (MM2) | https://kafka.apache.org/44/operations/geo-replication-cross-cluster-data-mirroring/ |
| 安全总览 | https://kafka.apache.org/44/security/security-overview/ |
| Listener 配置 | https://kafka.apache.org/44/security/listener-configuration/ |
| SSL | https://kafka.apache.org/44/security/encryption-and-authentication-using-ssl/ |
| SASL | https://kafka.apache.org/44/security/authentication-using-sasl/ |
| 授权与 ACL | https://kafka.apache.org/44/security/authorization-and-acls/ |
| 运行中集群引入安全 | https://kafka.apache.org/44/security/incorporating-security-features-in-a-running-cluster/ |
| 4.4.0 Release Notes | https://www.apache.org/dyn/closer.lua/kafka/4.4.0/RELEASE_NOTES.html?action=download |

---

*本文档基于 Apache Kafka 官方 4.4 文档整理。非官方内容已标注：附录 A.4 的 systemd 单元为实践示例；§14.2 瓶颈矩阵中的"定位路径"与 §14.3 扩容决策顺序是按官方机制推导的运维实践（官方文档未给出每 broker 分区数等硬性上限）。其余结论均来自官方文档与官方发布说明。*
