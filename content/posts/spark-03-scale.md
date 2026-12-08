---
title: "Spark 4.3.0（03）：场景选型与规模化"
date: 2026-12-02T14:00:00+08:00
draft: false
description: "应用场景全景与部署形态选型矩阵、流处理两种模式与 RocksDB 状态存储、Spark Connect 多租户架构、集群规模分档（L0–L4）15 个典型问题的解法、各档位配置模板与扩容路径。"
tags: ["Spark", "选型", "性能调优", "Spark Connect"]
series: "Spark 4.3.0 运维"
---

> 整理自 Apache Spark 官方文档（spark.apache.org/docs/latest，对应版本 **4.3.0**），整理日期 2026-12-02。
>
> **本系列**：[01 版本、架构与三大集群部署](/posts/spark-01-deploy/) · [02 资源调度、监控安全与排障](/posts/spark-02-ops/) · [03 场景选型与规模化](/posts/spark-03-scale/) · [04 故障排查实战](/posts/spark-04-troubleshooting/)

## 1. 应用场景全景与选型

Spark 是统一分析引擎，一套集群可以承载多种负载。理解场景差异是做好容量规划和部署选型的前提。

### 1.1 组件栈与对应场景

| 组件 | 典型场景 | 部署/运维关注点 |
|---|---|---|
| **Spark SQL / DataFrame** | 批处理 ETL、数据仓库、离线报表、数据湖查询（Iceberg/Delta/Hudi） | Shuffle 量、AQE 调优、小文件合并、表统计信息新鲜度 |
| **Structured Streaming** | 实时数仓、实时风控、CDC 增量同步、日志流处理、实时指标 | Checkpoint 存储、状态后端（HDFS/RocksDB）、状态膨胀、延迟 SLA |
| **MLlib** | 特征工程、模型训练、批量打分（推荐/风控/预测） | Driver 内存（`collect` 类操作）、迭代式作业的 shuffle 反复开销、Executor 核数与内存配比 |
| **GraphX** | 图计算、关系网络分析、PageRank、连通分量 | 迭代收敛慢、shuffle 密集、内存占用高 |
| **Spark Connect**（3.4+，4.x 重点） | 多租户 Notebook/IDE 接入、SaaS 化数据服务、客户端与服务端解耦 | 服务端常驻进程、gRPC 端口 15002、租户隔离、认证需外挂代理 |
| **Thrift Server（JDBC/ODBC）** | BI 工具接入（Tableau/Superset）、共享 SQL 服务 | 长驻服务的资源池划分、`spark.sql.thriftserver.scheduler.pool` |
| **交互式（spark-shell / notebook）** | 数据探索、Ad-hoc 查询、开发调试 | client 模式、Driver 在本地、资源需要限制避免打满集群 |

### 1.2 流处理两种模式的取舍（运维视角）

| | Micro-Batch（默认） | Continuous（实验性） |
|---|---|---|
| 端到端延迟 | 最低约 **100 ms** | 最低约 **1 ms** |
| 语义保证 | **Exactly-once** | At-least-once |
| 支持算子 | 全部（含聚合、join、窗口） | 仅 `select`/`map`/`flatMap`/`mapPartitions`/`where`/`filter`，**不支持聚合** |
| 支持 Source | 全部 | 仅 Kafka、Rate |
| 支持 Sink | 全部 | 仅 Kafka、Memory、Console |
| 集群要求 | 常规 | **集群核数必须 ≥ Source 分区数** |
| 容错 | 自动 task 重试 | **无自动 task 重试**，故障需从 checkpoint 手动重启 |
| 运维建议 | 生产默认选择 | 仅在延迟要求极端苛刻且逻辑简单时评估 |

启用 Continuous 只需改 trigger：`.trigger(continuous="1 second")`。

**异步进度跟踪**（降低 micro-batch 延迟）：`.option("asyncProgressTrackingEnabled", "true")`，间隔 `asyncProgressTrackingCheckpointIntervalMs`（默认 1000ms）。
> **限制**：仅支持**无状态查询 + Kafka Sink**，语义降为 at-least-once。**坑**：用过之后再关闭会抛 `IllegalStateException: batch x doesn't exist`；官方给的解法是重新开启并把 `asyncProgressTrackingCheckpointIntervalMs` 设为 `0`，跑至少 2 个 micro-batch，再安全关闭。

### 1.3 流处理状态存储选型（大状态作业的关键）

State Store 是**带版本的 KV 存储**，跨 batch 维护有状态算子的状态，每次更新事务性提交并递增版本号。

| | HDFS Provider（默认） | RocksDB Provider（3.2+） |
|---|---|---|
| 存储位置 | 先写 JVM 堆内 Map，再落 HDFS 兼容文件系统 | **原生内存 + 本地磁盘**（RocksDB） |
| GC 影响 | 维护**百万级 key 时 JVM GC 压力显著** | 避开 JVM 堆，无 GC 尖刺 |
| 适用场景 | 状态量小、key 数量少 | **大状态、百万级 key、出现 GC 导致延迟抖动** |
| 容错 | 直接写 checkpoint 目录 | 自动上传快照/changelog 到 checkpoint 目录 |

启用 RocksDB：
```
spark.sql.streaming.stateStore.providerClass=org.apache.spark.sql.execution.streaming.state.RocksDBStateStoreProvider
```

**RocksDB 关键调优项：**

| 配置 | 默认值 | 说明 |
|---|---|---|
| `...rocksdb.boundedMemoryUsage` | false | **多实例节点建议开启**，限制单节点 RocksDB 总内存防 OOM |
| `...rocksdb.maxMemoryUsageMB` | 500 | 单节点 RocksDB 总内存上限（**软限制**，可能短暂超出） |
| `...rocksdb.writeBufferSizeMB` | -1 | 单个 MemTable 大小（-1 = RocksDB 内部默认） |
| `...rocksdb.maxWriteBufferNumber` | -1 | MemTable 数量上限（活跃 + 不可变） |
| `...rocksdb.blockCacheSizeMB` | 8 | Block cache 容量 |
| `...rocksdb.blockSizeKB` | 4 | 每个 block 的近似用户数据大小 |
| `...rocksdb.maxOpenFiles` | -1 | 最大打开文件数（-1 = 全部保持打开） |
| `...rocksdb.changelogCheckpointing.enabled` | false | **开启后只上传增量 changelog**，快照后台定期持久化，显著降低流查询延迟 |
| `...rocksdb.compactOnCommit` | false | 提交时做 range compaction |
| `...rocksdb.compression` | lz4 | 压缩算法 |
| `...rocksdb.trackTotalNumberOfRows` | true | **不需要 `numTotalStateRows` 指标时关掉可提升写性能**（关闭后该指标报 0） |

**Checkpoint 位置要求**：必须是 **HDFS 兼容的容错文件系统**目录，存放 offset/元数据 + 状态数据。

**状态本地性与维护：**
- 有状态算子依赖 Spark 的 preferred location 机制，尽量让状态 provider 留在**同一个 Executor** 上，避免每个 batch 从 checkpoint 重载。
- preferred location **不是硬保证**，调度到别处就会触发状态重载。调大 `spark.locality.wait` 可以给 Spark 更多时间等待数据本地调度，减少重载开销。
- 有维护任务负责卸载 Executor 上不活跃的 state store provider。
- **HDFS provider 需监控**：`loadedMapCacheHitCount`（希望高）、`loadedMapCacheMissCount`（希望低）。
- Spark 4.0+ 提供实验性的**只读 State Data Source**，可以直接查询 checkpoint 里的状态存储内容用于排查。

### 1.4 Spark Connect：多租户与规模化服务的新形态

**架构**：客户端与服务端解耦，DataFrame 操作被翻译成 unresolved logical plan，用 **Protocol Buffers** 编码，经 **gRPC（HTTP/2）** 传输；服务端解析后走标准优化器/执行引擎，结果以 **Arrow 行批**流式返回。

```mermaid
%%{init: {"flowchart": {"nodeSpacing": 24, "rankSpacing": 30, "padding": 6}, "themeVariables": {"fontSize": "14px"}}}%%
flowchart LR
    C["Client (DataFrame API)"]
    S["Connect Server"]
    X["Spark 执行"]
    C -->|"gRPC (protobuf)"| S
    S --> X
    X -.->|"Arrow row batches"| C
```

**对比传统 SparkSession：**

| | 传统 Spark | Spark Connect |
|---|---|---|
| 客户端位置 | 与 Driver **同进程**（PySpark 走 Py4J 桥） | **独立进程**，无法访问 Driver（`df._jdf` 不可用） |
| API 范围 | 全部（含 RDD、`SparkContext`、静态配置） | 仅 DataFrame/逻辑计划 API，**不支持 RDD 和 SparkContext** |
| 升级耦合 | 客户端与服务端强耦合 | **可独立升级** |

**运维价值：**
- **稳定性**：每个客户端独立进程，单个内存失控的应用**不会拖垮 Driver 或其他租户**。
- **可升级性**：Driver 可以打补丁/升级而不影响客户端应用。
- **可观测性**：开发者在自己的 IDE 里调试，应用可以用自己的 metrics/logging 框架。
- **认证**：**没有内置认证**，gRPC 接口设计上应放在**认证代理**之后。

**部署：**
```bash
./sbin/start-connect-server.sh      # 默认 master 是 local[*]，监听端口 15002
./sbin/stop-connect-server.sh
```
客户端连接 URI：`sc://localhost`（默认端口 15002）、`sc://myhost.com:443/;token=ABCDEFG`。

四种接入方式：
```bash
export SPARK_REMOTE="sc://localhost" && ./bin/pyspark    # 1. 环境变量，零代码改动
./bin/pyspark --remote "sc://localhost"                  # 2. 命令行参数
./bin/spark-shell --remote "sc://localhost"              #    Scala shell 同理
```
```python
# 3. Python 代码
from pyspark.sql import SparkSession
spark = SparkSession.builder.remote("sc://localhost").getOrCreate()
```
独立应用依赖：Python 用轻量包 `pyspark-client==4.3.0`；Scala 用 `org.apache.spark %% spark-connect-client-jvm % 4.3.0`。

> **注意**：Session 级状态（临时视图、SQL conf）每次运行是全新的；**SparkContext 级状态（catalog、warehouse、缓存数据集）是共享的**。托管的本地 server 只在 Spark 版本匹配时才会重连，升级后要先停掉旧 server。

### 1.5 场景 → 部署形态选型矩阵

| 场景 | 推荐集群管理器 | 推荐 Deploy Mode | 关键配置方向 |
|---|---|---|---|
| 生产定时 ETL / 数仓跑批 | YARN 或 K8s | **cluster** | 动态分配 + AQE + Push-based Shuffle（YARN） |
| Ad-hoc 探索 / 开发调试 | Standalone 或 K8s | **client** | 限制 `spark.cores.max`，避免打满集群 |
| BI / JDBC 共享 SQL 服务 | YARN 或 K8s | cluster | Thrift Server + FAIR pool 资源池隔离 |
| 多租户 Notebook 平台 | K8s（或 YARN） | cluster | **Spark Connect Server** 常驻 + 命名空间/队列隔离 |
| 实时流处理（生产） | YARN 或 K8s | **cluster** | RocksDB 状态后端 + checkpoint 落 HDFS/S3 + 固定 executor 数 |
| ML 训练 / 批量打分 | YARN 或 K8s | cluster | 大 Executor 内存、调大 `driver.maxResultSize`、注意 `collect` |
| 小规模/边缘/测试 | Standalone | client | ZK HA 可选，`spark.deploy.defaultCores` 限流 |

---

## 2. 集群规模分级：问题与解决方案

不同规模下瓶颈完全不同——小集群拼资源利用率，大集群拼管控面稳定性和 shuffle 效率。下面按规模分档给出典型问题与官方支持的解法。

### 2.1 规模分档与核心矛盾

| 档位 | 节点数 | Executor 量级 | 核心矛盾 | 推荐集群管理器 |
|---|---|---|---|---|
| **L0 单机/开发** | 1 | `local[*]` | 内存不够、无法验证并行行为 | local |
| **L1 小型** | 2–10 | < 100 | 资源利用率、单点故障、运维人力 | Standalone（+ ZK HA） |
| **L2 中型** | 10–50 | 100–500 | 多作业争抢、shuffle 压力、监控覆盖 | Standalone HA / YARN / K8s |
| **L3 大型** | 50–200 | 500–2000 | **Driver 单点瓶颈**、task 数量爆炸、shuffle 风暴、多租户隔离 | YARN / K8s |
| **L4 超大型** | 200+ | 2000+ | 管控面扩展性、元数据压力、网络收敛、故障常态化 | YARN / K8s（+ Spark Connect 分层） |

> Standalone 的先天限制：跨应用**只有 FIFO 调度**、**不支持细粒度访问控制**、**不支持 Python 应用的 cluster 模式**、**不支持 Kerberos Token**。规模上去、租户变多后这些会成为硬约束，通常需要迁移到 YARN 或 Kubernetes。

### 2.2 规模相关的 15 个典型问题与解法

#### ① Driver 单点瓶颈 / Task 数量爆炸

**症状**：L3+ 集群上 Driver OOM、UI 卡死、task 调度延迟大。
**根因**：Driver 要维护每个 task 的状态和 map output 位置信息，task 数量随分区数 × stage 数增长。
**解法**：
- 调大 RPC 消息上限：`spark.rpc.message.maxSize`（默认 **128 MiB**），官方明确说明"map/reduce task 数量上千的作业需要调大"。
- 调大 Driver 内存：`spark.driver.memory`（**client 模式下必须用 `--driver-memory` 或配置文件，代码里设无效**）。
- 用 AQE 合并小分区减少 task 数（见 ③）。
- 控制 `spark.sql.shuffle.partitions`（默认 200），大集群建议先设大值让 AQE 向下合并。
- 限制单次 `collect` 数据量：`spark.driver.maxResultSize`（默认 1g，超限直接中止作业；调大有 Driver OOM 风险，设 0 为不限制）。
- 收敛 UI 保留量：`spark.ui.retainedJobs`、`spark.ui.retainedStages`。

#### ② 大规模 Shuffle 的随机小 IO

**症状**：Shuffle 阶段耗时占比高、磁盘 IOPS 打满、fetch 超时。
**根因**：Reduce task 要从大量远程节点拉取小 block，产生海量随机小读。
**解法：Push-based Shuffle（Magnet）**——把 map task 产出的 block **主动推送**到远端外部 Shuffle 服务，按 reduce 分区**合并成大文件**，把随机小读变成**大块顺序读**，同时改善数据本地性。
> **硬限制：目前只支持 YARN + 外部 Shuffle 服务**，Standalone 和 Kubernetes 都不支持。
> **适用性**：官方明确说明它优化的是**长时间运行、shuffle 磁盘 IO 大的作业**；对于跑得快、shuffle 数据量小的作业**并不适合**。

服务端（每个 NodeManager 的外部 Shuffle 服务）：
```
spark.shuffle.push.server.mergedShuffleFileManagerImpl=org.apache.spark.network.shuffle.RemoteBlockPushResolver
```
（默认是 `NoOpMergedShuffleFileManager`，即**服务端默认关闭**。）

| 服务端配置 | 默认值 | 说明 |
|---|---|---|
| `...server.minChunkSizeInMergedShuffleFile` | 2m | 合并文件切块大小；调大增加客户端和服务端内存压力，调小增加无谓 RPC |
| `...server.mergedIndexCacheSize` | 100m | 合并索引文件的内存缓存上限 |

客户端：
```
spark.shuffle.push.enabled=true
```

| 客户端配置 | 默认值 | 说明 |
|---|---|---|
| `spark.shuffle.push.finalize.timeout` | 10s | 所有 mapper 完成后 Driver 等待的额外合并时间；**设太长会导致性能回退** |
| `spark.shuffle.push.maxRetainedMergerLocations` | 500 | 缓存的 merger 位置数量上限 |
| `spark.shuffle.push.mergersMinThresholdRatio` | 0.05 | 按 reduce 分区数计算所需最少 merger 数量的比例（100 分区 → 至少 5 个） |
| `spark.shuffle.push.mergersMinStaticThreshold` | 5 | 静态下限；**与 ratio 取最大值**（1000 分区 + 阈值5 + 比例0.05 → 至少 50 个 merger） |
| `spark.shuffle.push.numPushThreads` | executor 核数 | 推送线程池大小 |
| `spark.shuffle.push.maxBlockSizeToPush` | 1m | 超过此大小的 block **不推送**，走原有拉取方式 |
| `spark.shuffle.push.maxBlockBatchSize` | 3m | 单次推送请求的 block 批次大小上限 |
| `spark.shuffle.push.merge.finalizeThreads` | 8 | Driver 侧并发 finalize 线程数（大 shuffle 需要多线程） |
| `spark.shuffle.push.minShuffleSizeToWait` | 500m | **只有总 shuffle 量超过此值 Driver 才等待合并完成**，否则立即 finalize |
| `spark.shuffle.push.minCompletedPushRatio` | 1.0 | 开始 finalize 前要求完成推送的 map 分区比例 |

**其他 shuffle 层调优**（各规模通用）：

| 配置 | 默认值 | 规模化用途 |
|---|---|---|
| `spark.reducer.maxSizeInFlight` | 48m | 单个 reduce task 同时拉取的 map 输出上限（每 task 固定内存开销） |
| `spark.reducer.maxReqsInFlight` | Int.MaxValue | **大集群建议设限**，防止并发拉取请求压垮 worker |
| `spark.reducer.maxBlocksInFlightPerAddress` | Int.MaxValue | **保护 NodeManager / 外部 Shuffle 服务**，限制单 reduce task 从一个 host:port 拉取的 block 数 |
| `spark.shuffle.maxChunksBeingTransferred` | Long.MAX_VALUE | Shuffle 服务同时传输的 chunk 上限，超限直接关闭新连接 |
| `spark.network.maxRemoteBlockSizeFetchToMem` | 200m | 超过此大小的 block 落盘而非进内存，**防止巨型请求耗尽内存** |
| `spark.shuffle.io.numConnectionsPerPeer` | 1 | **多磁盘少主机**的集群可以调大 |
| `spark.shuffle.io.maxRetries` / `retryWait` | 3 / 5s | 网络抖动或 GC 停顿多时调大（最大等待 = 两者相乘） |
| `spark.shuffle.accurateBlockThreshold` | ≈100MB | 超过此大小的 block 精确记录大小，**防止 `HighlyCompressedMapStatus` 低估导致 OOM** |

#### ③ 小 Task 过多 / 分区碎片化

**症状**：几万个几 KB 的 task，调度开销远大于计算开销。
**解法：AQE 分区合并**（3.2 起默认开启）：

| 配置 | 默认值 | 说明 |
|---|---|---|
| `spark.sql.adaptive.enabled` | **true** | AQE 总开关 |
| `...coalescePartitions.enabled` | true | 合并连续的 shuffle 分区到目标大小 |
| `...coalescePartitions.parallelismFirst` | **true** | **忙碌集群建议设为 `false`**，否则忽略目标大小、只按 `minPartitionSize` 最大化并行度，小 task 问题不会解决 |
| `...coalescePartitions.minPartitionSize` | 1 MB | parallelismFirst 生效时的分区下限 |
| `...coalescePartitions.maxReducerPartitionsPerTask` | Int.MaxValue | **4.3 新增**，限制单 task 的 reducer 分区扇入上限 |
| `...advisoryPartitionSizeInBytes` | **64 MB** | 合并/倾斜切分的目标分区大小，**按 executor 内存调整** |
| `...coalescePartitions.initialPartitionNum` | 无（回退到 `spark.sql.shuffle.partitions`=200） | 合并前的初始分区数 |

相关读取侧：`spark.sql.files.maxPartitionBytes`（默认 128 MB）控制 Parquet/ORC/JSON 的读切分大小。
输出侧可用 SQL Hint 精确控制：`/*+ COALESCE(3) */`、`/*+ REPARTITION(8, c) */`、`/*+ REBALANCE_BY_SIZE('128m', c) */`。

#### ④ 数据倾斜

**症状**：99% 的 task 几秒完成，1 个 task 跑几十分钟（长尾拖垮整个 stage）。
**解法：AQE 自动倾斜处理**（默认开启）：

| 配置 | 默认值 | 说明 |
|---|---|---|
| `...skewJoin.enabled` | true | Sort-Merge Join 的倾斜处理 |
| `...skewJoin.skewedPartitionFactor` | **5.0** | 分区大小 > 中位数 × 5 **且** > 下面的绝对阈值，判定为倾斜 |
| `...skewJoin.skewedPartitionThresholdInBytes` | **256 MB** | 绝对阈值（应大于 `advisoryPartitionSizeInBytes`） |
| `...forceOptimizeSkewedJoin` | false | 即使需要额外引入一次 shuffle 也强制优化倾斜 |
| `...optimizeSkewsInRebalancePartitions.enabled` | true | 切分倾斜的 RebalancePartitions |
| `...rebalancePartitionsSmallPartitionFactor` | 0.2 | 小于 `factor × advisorySize` 的分区在切分时会被合并回去 |

**Join 策略自动升级**：运行时发现某侧足够小，AQE 会把 Sort-Merge Join 换成 Broadcast Hash Join（免排序 + 本地读 shuffle 文件）：
- `...autoBroadcastJoinThreshold`（同 `spark.sql.autoBroadcastJoinThreshold`，默认 **10 MB**，设 -1 关闭）——**星型模型的大维表场景建议调大**。
- `...localShuffleReader.enabled`（默认 true）。
- 4.3 新增 SMJ → Shuffled Hash Join 转换：`...convertSortMergeJoinToShuffledHashJoin.enabled`（默认 true）、`...maxShuffledHashJoinLocalMapThreshold`（默认 0，即关闭）。
- 手动 Hint 优先级：`BROADCAST` > `MERGE` > `SHUFFLE_HASH` > `SHUFFLE_REPLICATE_NL`；超时 `spark.sql.broadcastTimeout`（默认 300s）。

**4.2+ 子计划合并**：扫描同一张表的多个标量子查询会合并成一次扫描，TPC-DS q9/q28 提速约 **3.5×**，q88 配合 join 传播提速约 **7×**（`...mergeSubplans.filterPropagation.enabled` 默认 true）。

**Storage Partition Join**（V2 数据源如 Iceberg）：两表分区方式一致时**完全消除 shuffle**，执行计划里 join 前没有 Exchange 节点：
```sql
SET 'spark.sql.sources.v2.bucketing.enabled' 'true';
SET 'spark.sql.sources.v2.bucketing.pushPartValues.enabled' 'true';
SET 'spark.sql.requireAllClusterKeysForCoPartition' 'false';
```

**统计信息**：定期 `ANALYZE TABLE` 保持 catalog 统计新鲜，用 `EXPLAIN COST` 或 `df.explain(mode="cost")` 检查计划；运行时统计在 SQL UI 里显示为 `Statistics(..., isRuntime=true)`。

#### ⑤ 资源利用率低（静态分配浪费）

**解法：动态资源分配**（默认关闭）。完整配置：

| 配置 | 默认值 | 说明 |
|---|---|---|
| `spark.dynamicAllocation.enabled` | **false** | 总开关，需配合 shuffle 保活方案之一 |
| `spark.dynamicAllocation.minExecutors` | 0 | 下限 |
| `spark.dynamicAllocation.maxExecutors` | infinity | **上限，生产必须设置** |
| `spark.dynamicAllocation.initialExecutors` | = minExecutors | 初始数量（若 `--num-executors` 更大则用它） |
| `spark.dynamicAllocation.executorIdleTimeout` | **60s** | 空闲多久后回收 |
| `spark.dynamicAllocation.cachedExecutorIdleTimeout` | **infinity** | 持有缓存数据的 executor 空闲超时（默认**永不回收**） |
| `spark.dynamicAllocation.schedulerBacklogTimeout` | **1s** | task 积压多久后开始申请 |
| `spark.dynamicAllocation.sustainedSchedulerBacklogTimeout` | = backlogTimeout | 后续轮次的申请间隔 |
| `spark.dynamicAllocation.executorAllocationRatio` | 1 | 相对满并行度的缩减比例（0.5 = 目标 executor 数减半） |
| `spark.dynamicAllocation.shuffleTracking.enabled` | true（文档标注） | **无外部 Shuffle 服务时的替代方案**，保活持有活跃作业 shuffle 数据的 executor |
| `spark.dynamicAllocation.shuffleTracking.timeout` | infinity | 持有 shuffle 数据的 executor 超时；默认靠 GC 释放 |

**四种 shuffle 保活方案（必须选一）与集群管理器支持矩阵：**

| 方案 | 配置 | Standalone | YARN | K8s |
|---|---|---|---|---|
| 外部 Shuffle 服务 | `spark.shuffle.service.enabled=true` | ✅（worker 启动时开启） | ✅（需部署到每个 NM） | ❌ **不支持** |
| Shuffle 跟踪 | `spark.dynamicAllocation.shuffleTracking.enabled=true` | ✅ | ✅ | ✅ |
| 优雅下线迁移 | `spark.decommission.enabled` + `spark.storage.decommission.shuffleBlocks.enabled` | ✅ | ✅ | ✅ |
| 自定义 ShuffleDataIO | `spark.shuffle.sort.io.plugin.class`（实验性） | ✅ | ✅ | ✅（如 `KubernetesLocalDiskShuffleDataIO`） |

> **坑**：Standalone 下若未显式设置 `spark.executor.cores`，每个 executor 会吃掉 worker 全部核心，动态分配可能申请到**远超预期**的 executor 数量（SPARK-30299）。

#### ⑥ 弹性缩容 / 节点下线丢数据

**解法：Graceful Decommission**（3.1+，默认关闭）——不是直接杀 executor，而是**先迁移 RDD 块和 shuffle 块**到远端 executor 或回退存储。

| 配置 | 默认值 | 说明 |
|---|---|---|
| `spark.decommission.enabled` | **false** | 开启优雅下线；配合动态分配时会**用下线替代直接 kill** |
| `spark.executor.decommission.killInterval` | 无 | 下线多久后由外部服务强杀 |
| `spark.executor.decommission.forceKillTimeout` | 无 | Spark 强制退出下线中 executor 的时长，**应设得足够大以让块迁移完成** |
| `spark.executor.decommission.signal` | PWR | 触发下线的信号 |
| `spark.storage.decommission.enabled` | false | 下线时是否处理 BlockManager |
| `spark.storage.decommission.shuffleBlocks.enabled` | true | 迁移 shuffle 块（需可迁移的 shuffle resolver） |
| `spark.storage.decommission.shuffleBlocks.maxThreads` | 8 | 迁移线程数 |
| `spark.storage.decommission.rddBlocks.enabled` | true | 迁移 RDD 块 |
| `spark.storage.decommission.fallbackStorage.path` | 无 | **回退存储路径**（如 `s3a://spark-storage/`）；无可用 executor 时块会写到这里。空 = 禁用。**由 TTL 管理，Spark 不会自己清理** |
| `spark.storage.decommission.fallbackStorage.cleanUp` | false | 关闭时是否清理回退存储数据 |
| `spark.storage.decommission.shuffleBlocks.maxDiskSize` | 无 | 迁移用的磁盘上限，超出则拒绝远端迁移；**无 executor 且无回退路径时块会丢失** |

K8s 侧配合：`spark.kubernetes.executor.decommissionLabel` / `.decommissionLabelValue`、`spark.kubernetes.decommission.script`（`/opt/decom.sh`）、`spark.kubernetes.dynamicAllocation.deleteGracePeriod`（5s）、`spark.kubernetes.executor.terminationGracePeriodSeconds`（30s）。

**4.2 K8s 新增的 OOM 恢复模式**：executor OOM（退出码 52/137）后，新 executor 只声明 `ceil(spark.task.cpus)` 个核并一次只接一个 task，避免连环 OOM。`spark.kubernetes.allocation.recoveryMode.enabled`（不设 = 自动触发，`false` = 禁用，`true` = 一开始就启用）。

#### ⑦ 慢节点 / 长尾 Task

**解法：推测执行（Speculation）**，默认关闭。

| 配置 | 默认值 | 说明 |
|---|---|---|
| `spark.speculation` | **false** | 总开关 |
| `spark.speculation.interval` | 100ms | 检查频率 |
| `spark.speculation.multiplier` | **3**（4.0 起，旧值 1.5） | 比中位数慢多少倍触发 |
| `spark.speculation.quantile` | **0.9**（4.0 起，旧值 0.75） | stage 中多少比例的 task 完成后才开始推测 |
| `spark.speculation.minTaskRuntime` | 100ms | task 最短运行时间才有资格被推测 |
| `spark.speculation.task.duration.threshold` | 无 | task 数很少的 stage 用绝对时长阈值 |
| `spark.speculation.efficiency.enabled` | true | 评估 task 效率，**只推测效率低的 task** |
| `spark.speculation.efficiency.processRateMultiplier` | 0.75 | 数据处理速率的评估乘数 |
| `spark.speculation.efficiency.longRunTaskFactor` | 2 | 超过 `factor × 阈值` 的 task 无论速率都推测 |

> 4.0 起 multiplier/quantile 默认值放宽（3 / 0.9），比旧版本更保守。升级后如果发现推测执行"不灵了"，是默认值变了，不是坏了。

#### ⑧ Executor 频繁失败导致应用整体失败

**解法**（3.5+，**仅 YARN 和 Kubernetes**）：

| 配置 | 默认值 | 说明 |
|---|---|---|
| `spark.executor.maxNumFailures` | `numExecutors × 2`（最小 3） | 累计失败多少次才判定应用失败 |
| `spark.executor.failuresValidityInterval` | 无 | 超过该间隔的失败视为独立事件，不累加 |

Standalone 侧对应 `spark.deploy.maxExecutorRetries`（默认 10，-1 为不限制）。
坏节点排除：`spark.yarn.executor.launch.excludeOnFailure.enabled`、`spark.yarn.exclude.nodes`。
YARN 下 `spark.yarn.executor.oomKill.enabled`（默认 true）会给 executor JVM 加 `-XX:OnOutOfMemoryError='kill %p'`。

#### ⑨ 管控面单点故障

| 集群管理器 | 单点 | 解法 |
|---|---|---|
| Standalone | **Master 是单点**（挂掉后无法提交新应用，已运行应用不受影响） | ZooKeeper 多 Master（`spark.deploy.recoveryMode=ZOOKEEPER`），故障切换 **1–2 分钟**；或 FILESYSTEM 模式 + monit 进程守护 |
| YARN | ResourceManager | 依赖 YARN 自身的 RM HA |
| K8s | API Server / etcd | 依赖 K8s 自身 HA |
| 所有 | **Driver 是应用级单点** | Standalone cluster 模式加 `--supervise` 自动重启；YARN 靠 `spark.yarn.maxAppAttempts`；K8s 靠 Operator 重建 |

Standalone ZK HA 的**坑**：多个 Master 若 ZooKeeper 配置不正确，会**都自认为是 Leader 并独立调度**，集群状态彻底混乱。

#### ⑩ History Server / 事件日志膨胀

大规模集群每天产生海量事件日志，History Server 容易成为瓶颈。

| 手段 | 配置 |
|---|---|
| 滚动切分（4.0 起默认开启） | `spark.eventLog.rolling.enabled=true` + `spark.eventLog.rolling.maxFileSize` |
| 压缩（4.0 起默认开启，zstd） | `spark.eventLog.compress=true` |
| 自动清理 | `spark.history.fs.cleaner.enabled=true` + `.interval`（1d）+ `.maxAge`（7d）+ `.maxNum` |
| 控制内存保留量 | `spark.history.retainedApplications`（默认 50） |
| 本地缓存磁盘上限 | `spark.history.store.maxDiskUsage`（默认 10g） |
| 混合存储 | `spark.history.store.hybridStore.enabled`（默认 false）+ `.maxMemoryUsage`（2g） |
| 加快解析 | `spark.history.store.serializer=PROTOBUF`（默认 JSON，PROTOBUF 更快） |
| 并行度 | `spark.history.fs.numReplayThreads` / `numCompactThreads`（默认各 25% 核数） |
| 守护进程内存 | `SPARK_DAEMON_MEMORY`（默认 1g） |

> **有损压缩警告**：`spark.history.fs.eventLog.rolling.maxFilesToRetain` 做的压缩**会丢弃**已完成 Job（含 Stage/Task）、已终止 Executor、已完成 SQL 执行的事件；如果读不全事件或有单行超过 `spark.history.fs.eventLog.maxLineLength`（默认 256m，4.3 新增）会跳过压缩。生产使用要评估审计需求。

#### ⑪ 多租户隔离与资源争抢

| 层次 | 手段 |
|---|---|
| 集群管理器层 | YARN 队列（`--queue` / `spark.yarn.queue`）+ Capacity/Fair Scheduler；K8s Namespace + ResourceQuota + 节点选择器 |
| 应用间 | Standalone **只有 FIFO**，需靠 `spark.cores.max` / `spark.deploy.defaultCores` 限流；YARN/K8s 靠集群管理器 |
| 应用内多作业 | `spark.scheduler.mode=FAIR` + 资源池（`spark.scheduler.allocation.file` 定义 pool，含 `schedulingMode`/`weight`/`minShare`） |
| Thrift Server 多租户 | `SET spark.sql.thriftserver.scheduler.pool=<pool>;` 按业务线分池 |
| 客户端隔离 | **Spark Connect**：每个客户端独立进程，单租户失控不影响 Driver 和其他租户 |
| 命名空间隔离 | `spark.metrics.namespace`（如设为 `${spark.app.name}`）避免指标互相覆盖 |

**注意**：所有模式都**不支持跨应用内存共享**。需要共享数据只能跑一个常驻服务应用（Thrift Server / Connect Server）查询同一份数据。

#### ⑫ 单机内存过大导致 JVM 失效

**官方明确**："Java VM 在超过 **200 GiB** 内存时表现不佳"。
**解法**：大内存机器上**每节点启动多个 Executor**（每个独立 JVM）。Standalone 模式下 Worker 会根据可用内存和核数自动拉起多个 Executor。
配套：单 Executor 内存不要盲目拉满，配合 `spark.memory.fraction`（默认 0.6）和 GC 调优（见系列 02 第 6 章）。
另外官方建议**最多把 75% 内存分配给 Spark**，其余留给 OS 和页缓存。

#### ⑬ 网络成为瓶颈

**官方建议**：内存型应用（尤其 group-by、reduce-by、SQL join 等 shuffle 密集负载）通常是**网络瓶颈**，建议 **10 GbE 或更高**。
排查：通过应用监控 UI 查看 shuffle 数据量；用 Ganglia 看集群级网络/磁盘/CPU。
缓解：
- 开启 Push-based Shuffle（②）减少网络 IO 并改善本地性。
- `spark.shuffle.readHostLocalDisk`（默认 true）同主机 block 直接读磁盘不走网络。
- AQE 的 `localShuffleReader`（③④）在 SMJ→BHJ 转换后本地读 shuffle 文件。
- 用 `spark.reducer.maxReqsInFlight` / `maxBlocksInFlightPerAddress` 限制并发拉取，防止压垮对端。
- `spark.shuffle.io.numConnectionsPerPeer` 在多磁盘少主机场景调大。
- 数据本地性：`spark.local.dir` 用本地快速磁盘（4–8 块，**不做 RAID**，挂载加 `noatime`），流作业用 `spark.locality.wait` 减少状态重载。

#### ⑭ 大状态流作业的 GC 抖动

**症状**：流作业延迟周期性尖刺，Executor GC 时间高。
**根因**：默认 HDFS 状态后端把状态放在 **JVM 堆内 Map**，百万级 key 时 GC 压力显著。
**解法**：切换 **RocksDB 状态后端**（状态放原生内存 + 本地磁盘，避开 JVM 堆），详见 1.3。配套：
- `boundedMemoryUsage=true` + `maxMemoryUsageMB` 防节点级 OOM（多实例场景必开）。
- `changelogCheckpointing.enabled=true` 只传增量，显著降低延迟。
- `trackTotalNumberOfRows=false` 提升写性能（牺牲 `numTotalStateRows` 指标）。
- Checkpoint 必须落在 **HDFS 兼容的容错文件系统**。
- 调大 `spark.locality.wait` 让状态尽量留在同一 Executor，避免每 batch 重载。

#### ⑮ 小文件与元数据压力

**症状**：HDFS/S3 上产生海量小文件，NameNode 或对象存储元数据压力大，后续读取慢。
**解法**：
- AQE 分区合并（③）从源头减少输出文件数。
- 输出前用 Hint 控制：`/*+ COALESCE(n) */` 或 `/*+ REBALANCE_BY_SIZE('128m', c) */`。
- 调大 `spark.sql.adaptive.advisoryPartitionSizeInBytes`（默认 64 MB）。
- 读取侧用 `spark.sql.files.maxPartitionBytes`（默认 128 MB）控制切分。
- Standalone 下工作目录会累积占用磁盘：`spark.worker.cleanup.enabled`（4.0 起默认 true）+ `.interval`（1800s）+ `.appDataTtl`（7天）。
- YARN 下 JAR/文件分发目录自动清理；`spark.yarn.preserve.staging.files` 默认 false。

### 2.3 分档配置模板

**L1 小型集群（Standalone，2–10 节点）**
```properties
# conf/spark-defaults.conf
spark.master                          spark://<master>:7077
spark.deploy.defaultCores             8            # 防止单应用吃满集群
spark.executor.memory                 8g
spark.executor.cores                  4            # 必须显式设置，避免动态分配失控
spark.driver.memory                   2g
spark.shuffle.service.enabled         true
spark.dynamicAllocation.enabled       true
spark.dynamicAllocation.maxExecutors  20
spark.eventLog.enabled                true
spark.eventLog.dir                    hdfs:///spark-logs
spark.serializer                      org.apache.spark.serializer.KryoSerializer
spark.local.dir                       /mnt/disk1,/mnt/disk2
```
Master 侧（`conf/spark-env.sh`）建议开 ZK HA：
```bash
SPARK_DAEMON_JAVA_OPTS="-Dspark.deploy.recoveryMode=ZOOKEEPER \
  -Dspark.deploy.zookeeper.url=zk1:2181,zk2:2181,zk3:2181 \
  -Dspark.deploy.zookeeper.dir=/spark-ha"
```

**L2–L3 中大型集群（YARN，生产 ETL）**
```properties
spark.master                          yarn
spark.deploy.mode                     cluster
spark.executor.memory                 16g
spark.executor.memoryOverhead         2g
spark.executor.cores                  4
spark.dynamicAllocation.enabled       true
spark.dynamicAllocation.maxExecutors  500
spark.dynamicAllocation.minExecutors  10
spark.dynamicAllocation.executorIdleTimeout  120s
spark.shuffle.service.enabled         true
# Push-based Shuffle（仅 YARN + ESS 可用，适合大 shuffle 长作业）
spark.shuffle.push.enabled            true
# AQE
spark.sql.adaptive.enabled            true
spark.sql.adaptive.coalescePartitions.parallelismFirst  false   # 忙碌集群关键项
spark.sql.adaptive.advisoryPartitionSizeInBytes         128m
spark.sql.autoBroadcastJoinThreshold  64m
spark.sql.shuffle.partitions          800
# 大规模稳定性
spark.rpc.message.maxSize             256
spark.driver.maxResultSize            4g
spark.reducer.maxReqsInFlight         1000
spark.reducer.maxBlocksInFlightPerAddress  1000
spark.speculation                     true
spark.executor.maxNumFailures         20
spark.executor.failuresValidityInterval  1h
# 弹性缩容
spark.decommission.enabled            true
spark.storage.decommission.fallbackStorage.path  s3a://<bucket>/spark-fallback/
# 事件日志
spark.eventLog.enabled                true
spark.eventLog.dir                    hdfs:///spark-logs
spark.eventLog.rolling.enabled        true
spark.eventLog.compress               true
```
> `spark.shuffle.push.server.mergedShuffleFileManagerImpl=org.apache.spark.network.shuffle.RemoteBlockPushResolver` 需配在 **NodeManager 侧**（`spark-shuffle-site.xml` 或 NM 的 Hadoop 配置），并重启所有 NM。

**L3–L4 大型集群（Kubernetes，多租户）**
```properties
spark.master                          k8s://https://<apiserver>:6443
spark.deploy.mode                     cluster
spark.kubernetes.namespace            spark-prod
spark.kubernetes.container.image      <registry>/spark:4.3.0
spark.kubernetes.authenticate.driver.serviceAccountName  spark
spark.executor.memory                 16g
spark.executor.cores                  4
spark.kubernetes.executor.request.cores   4
spark.kubernetes.executor.limit.cores     4
# K8s 不支持外部 Shuffle 服务 → 用 shuffleTracking 或按需 PVC
spark.dynamicAllocation.enabled       true
spark.dynamicAllocation.shuffleTracking.enabled  true
spark.dynamicAllocation.maxExecutors  2000
spark.kubernetes.executor.volumes.persistentVolumeClaim.data.options.claimName      OnDemand
spark.kubernetes.executor.volumes.persistentVolumeClaim.data.options.storageClass   <sc>
spark.kubernetes.executor.volumes.persistentVolumeClaim.data.options.sizeLimit      200Gi
spark.shuffle.sort.io.plugin.class    org.apache.spark.shuffle.KubernetesLocalDiskShuffleDataIO
# 分配速率控制（避免瞬间打爆 API Server）
spark.kubernetes.allocation.batch.size   20
spark.kubernetes.allocation.batch.delay  1s
spark.kubernetes.allocation.maxPendingPods  200
# 4.2 起默认开启 NetworkPolicy，如需外部抓取 executor 指标要排除
# spark.kubernetes.executor.excludedFeatureSteps  org.apache.spark.deploy.k8s.features.NetworkPolicyFeatureStep
spark.decommission.enabled            true
```

### 2.4 扩容路径建议

```mermaid
%%{init: {"flowchart": {"nodeSpacing": 20, "rankSpacing": 30, "padding": 6}, "themeVariables": {"fontSize": "13px"}}}%%
flowchart TD
    L0["L0 local[*]"]
    L1["L1 Standalone (+ZK HA)"]
    L2Y["L2 YARN"]
    L2K["L2 K8s"]
    L34["L3/L4 重点转向：Driver/RPC 上限、AQE、shuffle、动态分配、History Server、Spark Connect"]
    L0 -->|"多机 / 数据本地性"| L1
    L1 -->|"多租户 / 队列 / 权限 / Python cluster / Kerberos"| L2Y
    L1 --> L2K
    L2Y -->|"节点数上升"| L34
    L2K --> L34
```

**迁移到 YARN 的触发条件**：需要跨应用队列/公平调度、需要 Kerberos、需要 Push-based Shuffle、需要 `spark.executor.maxNumFailures` 容错、需要 Python 应用跑 cluster 模式。

**迁移到 K8s 的触发条件**：需要容器化交付与镜像版本管理、需要与其他云原生服务混部、需要 Namespace 级多租户与 ResourceQuota、需要按需 PVC 弹性存储。
**K8s 的代价**：不支持外部 Shuffle 服务（因此不支持 Push-based Shuffle），动态分配只能走 shuffleTracking / 按需 PVC 路线。

---

*本文档基于 Apache Spark 4.3.0 官方文档整理，如版本升级请以对应版本的官方文档为准：https://spark.apache.org/docs/latest/*

