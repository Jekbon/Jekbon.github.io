---
title: "Flink 2.3（03）：2.3 变更、场景与规模化"
date: 2026-12-02T17:00:00+08:00
draft: false
description: "2.3 版本关键变更（新特性/行为变化/升级注意）、常用配置参数速查、三大应用场景与选型对照、集群规模分级（小/中/大/超大）典型问题解法、Adaptive Scheduler 与 Reactive Mode、细粒度资源管理、投机执行、容量规划检查清单。"
tags: ["Flink", "选型", "性能调优", "Adaptive Scheduler"]
series: "Flink 2.3 运维"
---

> 整理自 Apache Flink 官方文档（nightlies.apache.org/flink/flink-docs-release-2.3/，对应版本 **2.3.0**），整理日期 2026-12-02。
>
> **本系列**：[01 架构、内存与三大部署方式](/posts/flink-01-deploy/) · [02 状态管理、监控安全与升级](/posts/flink-02-ops/) · [03 2.3 变更、场景与规模化](/posts/flink-03-scale/) · [04 故障排查实战](/posts/flink-04-troubleshooting/)

## 1. 2.3 版本关键变更

### 1.1 新增功能

| 特性 | FLIP | 说明 |
|------|------|------|
| FROM_CHANGELOG / TO_CHANGELOG PTF | FLIP-564 | SQL 层 changelog 流与动态表双向转换 |
| 原生 S3 文件系统插件 | FLIP-555 | `flink-s3-fs-native`，基于 AWS SDK v2，移除 Hadoop/Presto 依赖 |
| 自适应分区选择 | FLIP-339 | 负载感知路由，约 3× 吞吐提升（默认关闭） |
| AdaptiveScheduler 缩放历史 | FLIP-495 | 记录 rescale 事件，4 个新 REST 端点 |
| Web UI Rescales 标签页 | FLIP-487 | 展示缩放计数、时间线、百分位统计 |
| 恢复期间 Checkpoint | FLIP-547 | unaligned checkpoint 恢复中可触发新 checkpoint |
| 应用管理框架 | FLIP-549 | cluster → application → job 三层模型 |
| OTel gRPC 指标增强 | FLIP-553 | gzip 压缩 + 批量分页导出 |
| MATERIALIZED TABLE DDL 对齐 | FLIP-550 | 支持显式列定义、ALTER 操作 |
| PTF 增强 | FLIP-565 | late data 处理、ORDER BY 确定性时序 |

### 1.2 行为变化

| 配置项 | 默认值 | 影响 |
|--------|--------|------|
| `taskmanager.network.adaptive-partitioner.enabled` | false | 自适应分区（需手动开启） |
| `web.adaptive-scheduler.rescale-history.size` | 0 | 缩放历史（默认禁用） |
| `pipeline.watermark-alignment.buffer-size` | 3 | Watermark 对齐重设计（设 0 恢复旧行为） |
| `execution.checkpointing.unaligned.during-recovery.enabled` | false | 恢复期 checkpoint |
| `execution.terminate-application-on-any-job-terminated-exceptionally` | true | 应用终止策略 |
| `metrics.reporter.otel.exporter.compression` | none | OTel 压缩 |

### 1.3 升级注意事项

1. **SinkUpsertMaterializer**：upsert key 与主键不一致时规划将失败，需显式添加 `ON CONFLICT` 策略
2. **Watermark 对齐**：默认行为变化可能轻微增加状态大小；如需旧行为设 `pipeline.watermark-alignment.buffer-size=0`
3. **S3 文件系统**：新原生插件使用独立 `s3.*` 配置命名空间，与旧版 Hadoop/Presto 插件配置不通用
4. **应用管理**：引入新的集群-应用-作业层级，涉及新配置项和 REST 端点
5. **文档结构重组**（FLIP-561）：Flink SQL 独立为顶级章节，旧 URL 通过重定向继续可用

### 1.4 Bug 修复

- **MiniBatchGroupAggFunction 丢数据**：`ONE_PHASE` 聚合策略下，若某 key 的 bundle 仅含 retraction 且无已有状态，旧版会丢弃 bundle 中所有剩余 key。2.3 已修正。

---

## 2. 常用配置参数速查

### 2.1 REST 端点

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `rest.address` | (none) | 客户端连接地址（仅非 HA） |
| `rest.bind-address` | (none) | 服务端绑定地址 |
| `rest.bind-port` | 8081 | 服务端绑定端口 |
| `rest.port` | 8081 | 客户端连接端口 |

### 2.2 并行度与 Slot

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `taskmanager.numberOfTaskSlots` | 1 | 每 TM 的 slot 数 |
| `parallelism.default` | 1 | 全局默认并行度 |

### 2.3 内存（TaskManager）

| 参数 | 默认值 |
|------|--------|
| `taskmanager.memory.process.size` | (none) |
| `taskmanager.memory.flink.size` | (none) |
| `taskmanager.memory.framework.heap.size` | 128 mb |
| `taskmanager.memory.framework.off-heap.size` | 128 mb |
| `taskmanager.memory.task.off-heap.size` | 0 bytes |
| `taskmanager.memory.managed.fraction` | 0.4 |
| `taskmanager.memory.jvm-metaspace.size` | 256 mb |
| `taskmanager.memory.jvm-overhead.fraction` | 0.1 |
| `taskmanager.memory.jvm-overhead.min` | 192 mb |
| `taskmanager.memory.jvm-overhead.max` | 1 gb |
| `taskmanager.memory.network.fraction` | 0.1 |
| `taskmanager.memory.network.min` | 64 mb |

### 2.4 内存（JobManager）

| 参数 | 默认值 |
|------|--------|
| `jobmanager.memory.process.size` | (none) |
| `jobmanager.memory.flink.size` | (none) |
| `jobmanager.memory.heap.size` | (none) |
| `jobmanager.memory.off-heap.size` | 128 mb |
| `jobmanager.memory.jvm-metaspace.size` | 256 mb |
| `jobmanager.memory.jvm-overhead.fraction` | 0.1 |
| `jobmanager.memory.jvm-overhead.min` | 192 mb |
| `jobmanager.memory.jvm-overhead.max` | 1 gb |

### 2.5 高可用

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `high-availability.type` | NONE | ZOOKEEPER / KUBERNETES |
| `high-availability.cluster-id` | /default | 集群标识 |
| `high-availability.storageDir` | (none) | HA 元数据路径 |
| `high-availability.zookeeper.quorum` | (none) | ZK 地址 |
| `high-availability.zookeeper.path.root` | /flink | ZK 根路径 |

### 2.6 状态与 Checkpoint

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `state.backend.type` | hashmap | hashmap / rocksdb / forst |
| `execution.checkpointing.dir` | (none) | checkpoint 目录 |
| `execution.checkpointing.savepoint-dir` | (none) | savepoint 默认目录 |
| `execution.checkpointing.interval` | (none) | 触发间隔 |
| `execution.checkpointing.timeout` | 10 min | 超时 |
| `execution.checkpointing.mode` | EXACTLY_ONCE | 语义 |
| `execution.checkpointing.incremental` | false | 增量 |
| `execution.checkpointing.num-retained` | 1 | 保留数 |
| `execution.checkpointing.tolerable-failed-checkpoints` | 0 | 容忍失败数 |

### 2.7 文件系统

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `fs.default-scheme` | (none) | 默认文件系统协议 |
| `io.tmp.dirs` | java.io.tmpdir | 临时文件目录 |

### 2.8 重启策略

| 参数 | 默认值 |
|------|--------|
| `restart-strategy.type` | checkpoint 关→disable；开→exponential-delay |
| `restart-strategy.exponential-delay.initial-backoff` | 1 s |
| `restart-strategy.exponential-delay.backoff-multiplier` | 1.5 |
| `restart-strategy.exponential-delay.max-backoff` | 1 min |
| `restart-strategy.fixed-delay.attempts` | 1 |
| `restart-strategy.fixed-delay.delay` | 1 s |

---

## 3. 应用场景

### 3.1 三大场景分类

#### 场景一：事件驱动应用（Event-driven Applications）

**定义**：有状态应用从一个或多个事件流摄取事件，通过触发计算、状态更新或外部动作来响应。核心思想是将**数据与计算共置**（co-located），实现本地内存/磁盘访问，而非依赖远程事务数据库。

**相比传统分层架构的优势**：
- 传统架构需查询远程数据库；事件驱动设计通过本地数据访问，在吞吐和延迟上表现更优
- Checkpoint 可异步、增量写入远程持久存储，对常规处理影响极小
- 每个应用独立管理自身数据，减少多应用共享数据库时的协调成本

**Flink 关键支撑**：
- 丰富状态原语，可管理 **数 TB 级**数据并保持 exactly-once 一致性
- 事件时间语义、可定制窗口逻辑、`ProcessFunction` 提供细粒度时间控制
- CEP（复杂事件处理）库用于流中模式检测
- **Savepoint 机制**：基于一致状态镜像进行应用升级、扩缩容或 A/B 测试

**典型案例**：
| 案例 | 行业 |
|------|------|
| 欺诈检测 | 金融安全 |
| 异常检测 | 运维/安全 |
| 基于规则的告警 | 监控 |
| 业务流程监控（复杂事件生成） | 电商（Zalando） |
| 社交网络 Web 应用 | 互联网 |

#### 场景二：数据分析应用（Data Analytics Applications）

**定义**：从原始数据中提取信息与洞察。传统方式对有界数据集执行批处理查询；**流式分析**摄取实时事件流，持续产出并更新结果。

**相比传统批处理的优势**：
- 大幅降低从事件到洞察的延迟，消除周期性导入与查询执行的开销
- 无需应对批处理中因周期导入造成的人为数据边界
- 架构更简洁：流式分析将数据摄取到结果计算整合在一个引擎中，依赖引擎自身故障恢复，避免批处理管道多组件串联的脆弱性

**Flink 关键支撑**：
- 符合 ANSI 标准的 SQL 接口，**批流语义统一**——同一查询在静态数据集或实时流上产出相同结果
- 支持 UDF 嵌入 SQL
- 更底层需求可用 DataStream API

**典型案例**：
| 案例 | 行业 |
|------|------|
| 电信网络质量监控 | 电信 |
| 移动应用产品更新分析与实验评估 | 移动互联网 |
| 实时数据即席分析（Uber Athenax 平台） | 消费科技/出行 |
| 大规模图分析 | 通用 |

#### 场景三：数据管道应用（Data Pipeline / ETL）

**定义**：与周期性触发的传统 ETL 不同，数据管道以**持续流模式**运行，从持续产出数据的源读取记录，以低延迟转换、富化后写入目标系统。

**相比传统周期 ETL 的优势**：
- 显著降低数据到达目的地的延迟
- 因可持续消费和输出数据，适用场景更广泛

**Flink 关键支撑**：
- SQL / Table API + UDF 覆盖常见转换与富化任务
- DataStream API 处理更复杂需求
- 丰富连接器：Kafka、Kinesis、Elasticsearch、JDBC 等
- 文件系统持续源（监控目录）与按时间分桶的文件 Sink

**典型案例**：
| 案例 | 行业 |
|------|------|
| 实时搜索索引构建 | 电商（阿里巴巴） |
| 持续 ETL | 电商（Zalando，曾对比 Flink 与 Spark） |

### 3.2 场景选型对照

| 需求特征 | 推荐场景 | 推荐 API | 部署模式 |
|---------|---------|---------|---------|
| 实时风控/告警，低延迟响应 | 事件驱动 | DataStream + CEP | Application Mode |
| 实时报表/大盘，持续更新 | 数据分析 | SQL / Table API | Application / Session |
| 数据同步/富化入仓 | 数据管道 | SQL + CDC Connector | Application Mode |
| 即席查询历史数据 | 数据分析（批） | SQL（批模式） | Session / Application |
| 机器学习特征工程 | 事件驱动 + 分析 | DataStream + Table | Application Mode |

### 3.3 Flink 整体竞争力

- 流批一体处理、精细状态管理、事件时间语义、exactly-once 保证
- 可部署于 YARN、Kubernetes 或裸金属独立集群
- 无单点故障的高可用配置
- **已验证可扩展至数千核心和 TB 级应用状态**，兼具高吞吐与低延迟

---

## 4. 集群规模问题与解决方案

### 4.1 规模分级参考

| 规模 | TaskManager 数 | 状态量 | 典型并行度 | 主要矛盾 |
|------|---------------|--------|-----------|---------|
| 小型 | 1 ~ 5 | < 10 GB | < 50 | 资源利用率、运维 simplicity |
| 中型 | 5 ~ 50 | 10 GB ~ 500 GB | 50 ~ 500 | Checkpoint 时长、反压 |
| 大型 | 50 ~ 500 | 500 GB ~ 10 TB | 500 ~ 5000 | 恢复时间、JM 压力、扩缩容 |
| 超大型 | 500+ | > 10 TB | 5000+ | 小文件、网络缓冲、资源碎片、故障域 |

### 4.2 小型集群（1 ~ 5 TM）

**典型问题**：

| 问题 | 表现 | 解决方案 |
|------|------|---------|
| 资源浪费 | Slot 空闲、TM 内存利用率低 | 使用 **Session Mode** 多作业共享；调低 `taskmanager.memory.process.size` |
| JM 单点 | JM 挂掉全部作业停 | 小规模可暂不上 HA，但必须配置 `execution.checkpointing.dir` 到持久存储 + `RETAIN_ON_CANCELLATION` |
| 状态后端选择 | HashMap 占用堆内存导致 GC | 状态 < 几 GB 用 `hashmap`（最快）；超过则切 `rocksdb` |
| 运维复杂 | 手动启停、无监控 | 用 Docker Compose / Standalone；接 Prometheus reporter |

**推荐配置**：
```yaml
state.backend.type: hashmap
taskmanager.memory.managed.fraction: 0.2      # hashmap 时调低，给堆更多空间
execution.checkpointing.interval: 60 s
execution.checkpointing.externalized-checkpoint-retention: RETAIN_ON_CANCELLATION
taskmanager.numberOfTaskSlots: 2               # 提高单 TM 利用率
```

### 4.3 中型集群（5 ~ 50 TM，状态 10 GB ~ 500 GB）

**典型问题**：

| 问题 | 表现 | 解决方案 |
|------|------|---------|
| **Checkpoint 时长增加** | checkpoint 耗时接近甚至超过 interval | ① 切 `rocksdb` + **增量 checkpoint**（`execution.checkpointing.incremental: true`）<br>② 设置 `min-pause` 防止连续占用资源<br>③ 不要开多并发 checkpoint（大状态会 tie up too many resources） |
| **反压导致 checkpoint 超时** | barrier 对齐时间过长 | ① 开启 **unaligned checkpoint**（`execution.checkpointing.unaligned.enabled: true`）<br>② 或用 `aligned-checkpoint-timeout` 混合模式（先对齐、超时后切非对齐）<br>③ 定位瓶颈算子（见系列 02 §3.1 backpressure 排查） |
| **RocksDB 内存不足** | 频繁 MemTable flush、写放大 | ① 增大 `taskmanager.memory.managed.fraction`（默认 0.4，大容器可提高）<br>② 调整 `state.backend.rocksdb.memory.write-buffer-ratio`（默认 0.5）<br>③ 用 `SPINNING_DISK_OPTIMIZED_HIGH_MEM` 等 predefined-options |
| **恢复慢** | 故障后从远程存储拉取全部状态 | ① 开启 **task-local recovery**（`execution.state-recovery.from-local: true`）<br>② 配置持久化 **working directory**（见系列 01 §6.2）<br>③ RocksDB 增量快照利用硬链接，几乎无额外磁盘开销（要求同一物理设备） |
| **JM 成为瓶颈** | 作业多、调度压力大 | ① 上 **HA**（ZooKeeper / K8s）<br>② 拆分 Session 集群，或改用 **Application Mode** 隔离 |
| **状态 TTL 膨胀** | 状态无限增长 | 配置 State TTL，清理过期状态 |

**关键监控指标**（大状态调优核心）：
- **首个 barrier 到达时间**：持续偏高 = 系统处于 constant backpressure
- **Alignment duration**：收到第一个与最后一个 barrier 之间的时长；对齐式 exactly-once 中已收到 barrier 的通道会被阻塞等待

> 两者都应尽量低。Unaligned checkpoint 可加速 barrier 传播，但**不解决背压本身**。

**推荐配置**：
```yaml
state.backend.type: rocksdb
execution.checkpointing.incremental: true
execution.checkpointing.interval: 120 s
execution.checkpointing.min-pause: 60 s
execution.checkpointing.timeout: 15 min
execution.checkpointing.unaligned.enabled: true
execution.checkpointing.aligned-checkpoint-timeout: 30 s
execution.state-recovery.from-local: true
process.working-dir: /data/flink/working
taskmanager.memory.managed.fraction: 0.5
state.backend.rocksdb.predefined-options: SPINNING_DISK_OPTIMIZED_HIGH_MEM
```

### 4.4 大型集群（50 ~ 500 TM，状态 500 GB ~ 10 TB）

**典型问题**：

| 问题 | 表现 | 解决方案 |
|------|------|---------|
| **扩缩容受 max parallelism 限制** | 无法扩到目标并行度 | ① **务必在作业首次上线时设置合理的 `maxParallelism`**（启动后无法在不丢弃 state 的情况下更改）<br>② Flink 以 max-parallelism 数量的 **key group** 粒度追踪并行状态，压缩也以 key-group 为粒度、可独立解压，这对 rescale 至关重要<br>③ 上限 2^15 = 32768 |
| **Rescale 触发全量重启** | 扩缩容时作业中断 | ① 使用 **Adaptive Scheduler**（`jobmanager.scheduler: adaptive`）自动利用最新 checkpoint 重启并调整并行度<br>② 配置 `cooldown-after-rescaling`（默认 30s）防止频繁抖动<br>③ 缩容时 TM 非正常关闭需等心跳超时（默认 50s） |
| **小文件爆炸** | HDFS/S3 NameNode 或元数据压力大 | ① 开启 **File Merging**（实验性）：`execution.checkpointing.file-merging.enabled: true`，`max-file-size: 32 mb`<br>② 增大 checkpoint interval 减少快照频率<br>③ 用 native savepoint 格式 |
| **Changelog 降低端到端延迟** | checkpoint 期间处理暂停明显 | 开启 **Changelog State Backend**：持续上传状态变更，checkpoint 只传增量（见本篇 1.3 节）。代价：更多 DFS 文件、IO、CPU |
| **JM 内存/调度压力** | JM OOM、调度延迟 | ① 增大 `jobmanager.memory.heap.size`<br>② **Application Mode** 一应用一集群，隔离故障域<br>③ 拆分超大作业为多个作业 |
| **资源异构需求** | source/sink 受外部分区限制、算子资源需求差异大 | 使用 **细粒度资源管理**（Slot Sharing Group + Resource Profile），为不同算子组指定 CPU/堆/堆外/managed/GPU（见本篇 2.6 节） |
| **批作业慢节点** | 个别节点硬件故障/IO 繁忙拖慢整体 | 开启 **投机执行**（`execution.batch.speculative.enabled: true`），自动检测慢任务并在健康节点重试（仅批作业 + Adaptive Batch Scheduler） |
| **容量规划不准** | 故障后无法追赶积压 | ① 基线测试**必须在开启 checkpoint 的条件下**进行<br>② 窗口等算子产生尖峰负载，下游并行度需考虑峰值<br>③ 预留额外追赶资源，正常运行不应处于持续背压 |
| **快照体积大** | 网络/存储带宽压力 | 开启快照压缩：`executionConfig.setUseSnapshotCompression(true)`（Snappy 算法；对增量快照无影响，RocksDB 内部已默认 snappy 压缩） |

**推荐配置**：
```yaml
jobmanager.scheduler: adaptive
state.backend.type: rocksdb
execution.checkpointing.incremental: true
execution.checkpointing.interval: 300 s
execution.checkpointing.min-pause: 120 s
execution.checkpointing.timeout: 30 min
execution.checkpointing.unaligned.enabled: true
execution.checkpointing.file-merging.enabled: true
execution.state-recovery.from-local: true
process.working-dir: /data/flink/working
state.changelog.enabled: true
state.changelog.storage: filesystem
state.changelog.dstl.dfs.base-path: s3://flink-changelog
high-availability.type: zookeeper            # 或 kubernetes
taskmanager.memory.managed.fraction: 0.6
pipeline.max-parallelism: 1024               # 首次上线即设定，后续不可改
web.adaptive-scheduler.rescale-history.size: 100
```

### 4.5 超大型 / 云原生集群（500+ TM，状态 > 10 TB）

**典型问题与方案**：

| 问题 | 解决方案 |
|------|---------|
| 状态超出本地磁盘容量 | 使用 **ForStStateBackend**（实验性）：SST 文件放远程文件系统（S3/HDFS），状态大小不受本地磁盘限制，checkpoint/恢复更轻量，唯一支持**异步状态访问**（State API V2） |
| 故障域过大，一挂全挂 | **Application Mode** + K8s Operator，一应用一集群；配合 HA 多 JM |
| 弹性伸缩需求 | **Reactive Mode**（`scheduler-mode: reactive`）：添加 TM 即扩容、移除即缩容，并行度由调度器自动决定。⚠️ 仅支持 Standalone Application 部署，**不支持 Native K8s / YARN / Session** |
| 外部自动扩缩容编排 | **Externalized Declarative Resource Management**（1.18+）：REST API `PUT /jobs/<job-id>/resource-requirements` 按顶点设置并行度上下界 |
| 多租户资源隔离 | K8s namespace + ResourceQuota；或 YARN queue；Application Mode 天然隔离 |
| 升级风险高 | **Shadow copy** 升级：新版本装在旧版本旁 → 从 savepoint 恢复 → 验证无误后关旧集群（可回滚） |
| 监控数据量爆炸 | OTel gRPC 导出开启 gzip 压缩 + 批量分页（2.3 新增）：`metrics.reporter.otel.exporter.compression: gzip`、`metrics.reporter.otel.batch.size: 100` |
| 自适应分区提升吞吐 | 开启 `taskmanager.network.adaptive-partitioner.enabled: true`（2.3 新增，FLIP-339），负载感知路由至最空闲下游 channel，基准测试约 **3× 吞吐提升** |

**Adaptive Scheduler 关键参数**：

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `jobmanager.scheduler` | default | 设为 `adaptive` 启用 |
| `scheduler-mode` | — | 设为 `reactive` 启用 Reactive Mode |
| `jobmanager.adaptive-scheduler.submission.resource-wait-timeout` | Reactive: -1（无限等待） | 等待资源超时 |
| `jobmanager.adaptive-scheduler.submission.resource-stabilization-timeout` | Reactive: 0 | 资源稳定等待 |
| `jobmanager.adaptive-scheduler.executing.resource-stabilization-timeout` | 60 s | 运行中资源变化后等待稳定 |
| `jobmanager.adaptive-scheduler.executing.cooldown-after-rescaling` | 30 s | 两次扩缩容最小间隔 |
| `heartbeat.timeout` | 50 s | 影响缩容速度 |
| `web.adaptive-scheduler.rescale-history.size` | 0（关闭） | Rescale 历史记录条数（2.3 新增） |

**Adaptive Scheduler 限制**：
- 仅支持流作业（批作业用 Adaptive Batch Scheduler）
- **不支持 partial failover**，失败时重启整个作业
- 扩缩容触发作业和任务重启，增加 Task attempt 计数
- 并行度上限受 `maxParallelism` 约束（最大 32768）
- 未配置 checkpoint 的有状态作业在 rescale 时会**丢失状态**

### 4.6 细粒度资源管理（跨规模适用）

**适用场景**：
- 各任务并行度差异显著（如 source/sink 受外部系统分区限制）
- 整条 pipeline 资源过大，无法装入单个 slot 或 TaskManager
- 批处理作业中不同阶段资源需求悬殊
- 涉及 GPU 等昂贵资源

**机制**：TaskManager 启动时不预定义 slot，而是根据请求**动态切割**。未指定资源的需求按 `taskmanager.numberOfTaskSlots` 均分 TM 总资源。

```java
SlotSharingGroup ssgA = SlotSharingGroup.newBuilder("a")
  .setCpuCores(1.0)
  .setTaskHeapMemoryMB(100)
  .setTaskOffHeapMemoryMB(50)
  .setManagedMemoryMB(200)
  .build();

someStream.filter(...).slotSharingGroup("a")
  .map(...).slotSharingGroup(ssgB);
```

**限制**：
- MVP 阶段，仅支持 DataStream API
- **不支持 Elastic Scaling**
- 批作业要求所有边为 BLOCKING
- 不建议混合使用（部分指定、部分不指定）资源需求
- 资源分配本质是多维装箱问题（NP-hard），默认策略可能产生碎片

### 4.7 投机执行（批作业专用）

**原理**：slow task detector 检测慢任务 → 标记问题节点并加入黑名单 → 在未受阻节点创建新执行尝试 → 第一个完成的尝试被采纳，其余取消。

```yaml
execution.batch.speculative.enabled: true
execution.batch.speculative.max-concurrent-executions: 2
execution.batch.speculative.block-slow-node-duration: 60 s
slow-task-detector.check-interval: 1 s
slow-task-detector.execution-time.baseline-multiplier: 1.5
slow-task-detector.execution-time.baseline-ratio: 0.3
```

**限制**：
- 仅批作业 + Adaptive Batch Scheduler
- Sink 须实现 `SupportsConcurrentExecutionAttempts` 接口
- Committer（含 PreCommit/PostCommit）**始终禁用**投机执行
- 使用自定义 SourceEvent 的 Source 须实现 `SupportsHandleExecutionAttemptSourceEvent`
- 节点为 Source 或使用 Hybrid Shuffle 时，数据量加权优化不适用

### 4.8 问题 → 方案速查矩阵

| 症状 | 小规模 | 中规模 | 大规模 | 超大规模 |
|------|--------|--------|--------|---------|
| Checkpoint 慢 | 增大 interval | 增量 ckpt + min-pause | + unaligned + changelog | + file merging + ForSt |
| 反压严重 | 加并行度 | 定位瓶颈算子 + 网络缓冲调优 | + adaptive partitioner | + 细粒度资源 |
| 恢复慢 | 减小状态 | local recovery + working dir | + 增量 ckpt | + ForSt 远程状态 |
| 扩缩容难 | 手动重启 | max parallelism 预设 | Adaptive Scheduler | Reactive Mode / REST 资源声明 |
| JM 瓶颈 | 单 JM 够用 | HA | Application Mode 拆分 | K8s Operator 多集群 |
| 小文件多 | 不明显 | 增大 interval | file merging | + native savepoint |
| 资源浪费 | Session 共享 | slot sharing group | 细粒度资源管理 | K8s 弹性 + 投机执行（批） |
| 慢节点拖累 | 罕见 | 排查硬件 | 投机执行（批） | + 节点黑名单 |
| 升级风险 | 直接重启 | savepoint + 验证 | shadow copy | + K8s Operator 蓝绿部署 |

### 4.9 容量规划检查清单

上线前必须确认：

- [ ] **maxParallelism 已设置**且足够大（启动后不可改，决定 rescale 上限）
- [ ] 所有 operator 已设 **uid**
- [ ] Checkpoint interval 经过**开启 checkpoint 条件下的基线测试**
- [ ] 预留了故障后**追赶积压**的额外资源（正常运行不应持续背压）
- [ ] 窗口等尖峰负载算子的**下游并行度**已按峰值评估
- [ ] `io.tmp.dirs` / `process.working-dir` 指向**不会被自动清理**的持久化目录
- [ ] RocksDB 目录与本地恢复目录在**同一物理设备**（local recovery 硬链接要求）
- [ ] Checkpoint/Savepoint 目录 JM 和 TM **都可访问**
- [ ] 文件系统（HDFS/S3）容量和 NameNode/元数据服务能承受快照频率
- [ ] 重启策略与 SLA 匹配（exponential-delay 默认 1s→1min，1h 无故障重置）

---

## 附录：参考链接

| 主题 | URL |
|------|-----|
| 官方文档（2.3） | https://nightlies.apache.org/flink/flink-docs-release-2.3/ |
| 下载页 | https://flink.apache.org/downloads/ |
| 部署概览 | .../docs/deployment/overview/ |
| 配置参考 | .../docs/deployment/config/ |
| 内存配置 | .../docs/deployment/memory/ |
| 生产就绪清单 | .../docs/ops/production_ready/ |
| 升级指南 | .../docs/ops/upgrading/ |
| State Backends | .../docs/ops/state/state_backends/ |
| Checkpoints | .../docs/ops/state/checkpoints/ |
| Savepoints | .../docs/ops/state/savepoints/ |
| CLI | .../docs/deployment/cli/ |
| REST API | .../docs/ops/rest_api/ |
| HA | .../docs/deployment/ha/overview/ |
| Security/SSL | .../docs/deployment/security/security-ssl/ |
| K8s Operator | https://nightlies.apache.org/flink/flink-kubernetes-operator-docs-release-1.16/ |
| Release Notes 2.3 | .../release-notes/flink-2.3/ |
