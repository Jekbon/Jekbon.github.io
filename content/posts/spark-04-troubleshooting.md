---
title: "Spark 4.3.0（04）：故障排查实战"
date: 2026-12-08T15:50:00+08:00
draft: false
description: "从告警到定因的八类分流总纲、失败取证工具箱、Task/Executor 失败与失败风暴、OOM 四子类分流（含 K8s recovery mode）、Shuffle fetch 失败与数据损坏、数据倾斜与 NULL key 新场景、提交故障三栏对照、流作业 checkpoint 恢复失败、四个实战案例与速查卡。"
tags: ["Spark", "故障排查", "Shuffle", "OOM"]
series: "Spark 4.3.0 运维"
---

> 整理自 Apache Spark 官方文档（spark.apache.org/docs/4.3.0/，monitoring / tuning / configuration / web-ui / job-scheduling / running-on-yarn / running-on-kubernetes / spark-standalone / streaming 三页 / sql-performance-tuning / 三份 migration guide），整理日期 2026-12-08。02 篇给了参数表与故障排查 Checklist 行、03 篇给了规模维度速查——本篇按**故障场景**展开定因路径，把 02 篇 §8 的每条 Checklist 展开成完整诊断流。参数默认值均取自 4.3.0 对应页面正文，4.x 特有行为存疑处标"需查证"。
>
> **本系列**：[01 版本、架构与三大集群部署](/posts/spark-01-deploy/) · [02 资源调度、监控安全与排障](/posts/spark-02-ops/) · [03 场景选型与规模化](/posts/spark-03-scale/) · **04 故障排查实战（本篇）**

---

## 1. 排查总纲：从告警到定因

八类分流：

| # | 现象/告警 | 第一动作 | 本篇章节 |
|---|---|---|---|
| 1 | 作业 FAILED，日志 "task failed N times" | UI Stages 页看失败原因 + `spark.task.maxFailures` 计数 | §3 |
| 2 | Executor 反复丢失 / "executor lost" | **退出码判型**（52=JVM OOM、137=SIGKILL/OOM Kill、143=SIGTERM） | §4 §5 |
| 3 | Task 卡在 shuffle / FetchFailedException | Stages 页 Shuffle Fetch Wait Time + `remoteBytesReadToDisk` | §6 |
| 4 | 长尾：99% task 秒级、1 个 task 几十分钟 | Summary Metrics 分位数（min/median/max 悬殊） | §7 |
| 5 | 作业整体慢、GC time 占比高 | Executors 页 GC Time 列 + Thread Dump/Flame Graph | §8 |
| 6 | 提交即失败（资源未起就挂） | 提交端日志 + 三种集群管理器各自的 inspect 命令 | §9 |
| 7 | 流作业失败 / 重启报错 | checkpoint 目录三件套（offsets/commits/metadata）+ Exceptions | §10 |
| 8 | History Server 看不到应用 / UI 数据缺失 | 事件日志目录权限 + incomplete 状态 | §2 |

第一动作三件套（REST，02 篇 §3.3 端点表回链）：

```bash
# 1. 失败 Stage 的失败原因
curl -s http://driver:4040/api/v1/applications/<app-id>/stages?status=failed | jq '.[0].failureReason'
# 2. 全量 Executor（含死掉的，看 loss reason / 退出码）
curl -s http://driver:4040/api/v1/applications/<app-id>/allexecutors | jq '.[] | select(.isActive==false) | {id, lossReason}'
# 3. task 分位数（找长尾）
curl -s "http://driver:4040/api/v1/applications/<app-id>/stages/<stage-id>?quantiles=0,0.25,0.5,0.75,1" | jq '.taskMetrics'
```

## 2. 失败取证工具箱：UI / REST / 事件日志

（02 篇 §3 的故障视角展开）

**Web UI（4.3 实证）**：

- Stages 页 **Summary Metrics 表格可点表头排序**（官方原文："making it easy to identify slow tasks, data skew"）；指标含 Scheduler Delay / GC Time / Peak Execution Memory（仅 unsafe 算子与 ExternalSort）/ Shuffle Read Size、Fetch Wait Time、Remote Reads / Shuffle Spill (memory/disk)
- **Executors 页 4.3 起侧边栏直接提供 Thread Dump / Heap Histogram / Flame Graph**（不需跳转页面；3.x 需要 `spark.ui.flameGraph.enabled` 开关，4.3 是否默认常开**需查证**）
- SQL 页算子级指标：peak memory、spill size、data sent to/returned from Python workers
- Streaming 页：Operation Duration（addBatch/getBatch/latestOffset/walCommit/queryPlanning）+ Watermark Gap + state rows

**REST**：`/stages/[stage-id]` 返回**所有 attempt**；`?withSummaries=true&quantiles=0,0.5,1` 取分位数；`/executors/[id]/threads` 线程栈——**History Server 拿不到**（原文注明），死了的 driver 只能靠事件日志。

**指标**：Executor 峰值指标（心跳 10s）——`JVMHeapMemory`、`On/OffHeapExecutionMemory`、`DirectPoolMemory`、`ProcessTree{JVM,Python,Other}{VMemory,RSSMemory}`（需 `/proc` + `spark.executor.processTreeMetrics.enabled=true`，默认 false）；`spark.eventLog.logStageExecutorMetrics` 默认 false（写 per-stage 峰值进事件日志，HS 复盘用，建议打开）。

**History Server 4.3 变化**：`spark.history.fs.eventLog.maxLineLength` 新增（默认 **256m**，超长行跳过并 warning，防坏日志撑爆堆）；`onDemandLoadEnabled` 默认 **true**；incomplete 应用的坑（没调 `sc.stop()` 永远 incomplete，02 篇 §3.2 回链）。

## 3. Task/Stage 失败与重试

定因路径：Stage detail 页 → 失败 task 的 attempt 号与 error → 按 error 类型分流（用户异常 → 修代码；OOM → §5；FetchFailed → §6；killed → 抢占/超时）。

| 参数 | 默认 | 说明 |
|---|---|---|
| `spark.task.maxFailures` | **4** | 单个 task **连续**失败才放弃 Job；任一 attempt 成功即清零计数；允许重试次数 = 值-1 |
| `spark.stage.maxConsecutiveAttempts` | **4** | Stage 连续 attempt 上限，超了 abort |
| `spark.stage.ignoreDecommissionFetchFailure` | **true** | 优雅下线引起的 fetch failure 不计入 stage 重试计数（与 03 篇 §2.2-⑥ decommission 联动） |
| `spark.task.reaper.enabled` / `.killTimeout` | false / -1 | 被 kill 的 task 实际没停时打 thread dump |

## 4. Executor 丢失与失败风暴

**退出码判型**（第一动作）：

| 退出码 | 含义 | 转向 |
|---|---|---|
| 52 | JVM 内 OOM | §5.1 堆内 |
| 137 | SIGKILL（容器/cgroup OOM Kill） | §5.3 overhead |
| 143 | SIGTERM（被主动杀：抢占/驱逐/人工） | 节点层排查 |
| 其他 | 启动脚本自身退出码 | 提交环境排查（§9） |

失败计数参数（4.3.0 实证）：

| 参数 | 默认 | 说明 |
|---|---|---|
| `spark.executor.maxNumFailures` | `numExecutors × 2`，最小 3 | 累计失败判定应用失败；**仅 YARN/K8s** |
| `spark.executor.failuresValidityInterval` | 无 | 超间隔的失败视为独立事件不累加 |
| `spark.deploy.maxExecutorRetries` | **10** | Standalone：连续失败且无任何 executor 成功运行 → 移除应用 |
| `spark.worker.timeout` | **60** | Standalone master 判 worker 失联的心跳超时 |

**坏节点排除（excludeOnFailure 全家）**：`spark.excludeOnFailure.enabled` 默认 **false**（4.0 起拆成 `application.enabled` 与 `taskAndStage.enabled` 两个独立开关，都默认 false）——**不开就永远不排除坏 executor**；`timeout` 默认 1h 后无条件放回；`task.maxTaskAttemptsPerExecutor` 默认 1、`.perNode` 默认 2；`application.fetchFailure.enabled` 默认 false（开了 fetch failure 立即排除 executor，ESS 下排除整个节点）。YARN 侧 `spark.yarn.executor.launch.excludeOnFailure.enabled` 默认 false、`spark.yarn.exclude.nodes` 手工列表。

## 5. OOM 分流：堆 / 堆外 / overhead / Driver

判定靠 §2 的 peakMemoryMetrics（对标 flink-04 §8 的四子类）：

| 子类 | 信号 | 处置 |
|---|---|---|
| 堆内 | `JVMHeapMemory` 顶到 Xmx + Full GC 循环（02 篇 §6 判据回链） | 调 `spark.executor.memory` / `spark.memory.fraction`（默认 0.6，官方建议别动） |
| 堆外/direct | `DirectPoolMemory` 高 | `spark.memory.offHeap.size`（**开了不会减堆**，02 篇 §1.1 坑）；shuffle 场景 `spark.shuffle.io.preferDirectBufs=false` |
| 容器 OOM | YARN "Memory Overhead Exceeded"；K8s OOMKilled + 退出码 137 | `spark.executor.memoryOverhead` / `memoryOverheadFactor`（默认 **0.10，K8s 非 JVM 0.40**）；`spark.executor.pyspark.memory`（4.3 起按并发 task 切分，过小直接 fail Python task，01 篇 §1 回链） |
| Driver OOM | collect 超限（`spark.driver.maxResultSize` 默认 1g）、RPC 超限（`spark.rpc.message.maxSize` 默认 128MiB） | 03 篇 §2.2-① 回链 |

**K8s 专属（4.x 实证）**：`spark.kubernetes.allocation.recoveryMode.enabled`（4.1+，默认未设置=**自动触发**）——检测到 OOM 退出码 52/137 后，新 executor 只声明 `ceil(spark.task.cpus)` 核、单 task 独占整个 executor 内存跑完剩余 stage；`=false` 禁用。配套 4.2 新增 `ExecutorResizePlugin`（resizeInterval=1min、threshold=0.9、factor=0.1，**原地扩容器内存不重启**）与 `ExecutorPVCResizePlugin`（5min/0.5/1.0，需 allowVolumeExpansion）。

## 6. Shuffle 故障：fetch 失败与数据损坏

定因路径：FetchFailedException → ① 目标 host:port 是 ESS 还是 executor → ESS 挂（`spark.shuffle.registration.timeout`=5000ms / `maxAttempts`=3；**YARN 改 ESS 配置必须重启全部 NM**，01 篇 §6.6 回链）→ ② 节点磁盘满/坏（`spark.local.dir`、dmesg）→ ③ 网络/长 GC 抖动（调大重试）→ ④ 数据损坏（checksum 定位）。

| 参数 | 默认 | 说明 |
|---|---|---|
| `spark.shuffle.io.maxRetries` / `retryWait` | **3 / 5s** | 最大重试等待 = 乘积 15s；长 GC 停顿场景调大 |
| `spark.shuffle.io.numConnectionsPerPeer` | **1** | 多磁盘少主机调大 |
| `spark.shuffle.io.preferDirectBufs` | **true** | 堆外紧张时关掉转堆内 |
| `spark.shuffle.detectCorrupt` / `.useExtraMemory` | **true / false** | 损坏检测；useExtraMemory 开了先重试 task 一次再 FetchFailed |
| `spark.shuffle.checksum.enabled` / `.algorithm` | **true / ADLER32** | 损坏时用 checksum 文件定位是网络还是磁盘 |
| `spark.shuffle.accurateBlockThreshold` | **100MB** | 防 HighlyCompressedMapStatus 低估 block 大小导致 reduce OOM |
| `spark.shuffle.useOldFetchProtocol` | **false** | 新旧版本 ESS 混部时才开 |
| `spark.shuffle.readHostLocalDisk` | **true** | 同主机 block 直接读盘不走网络 |

Push-based Shuffle（仅 YARN+ESS，03 篇 §2.2-② 全参数回链）故障视角：push 失败会**回退普通 fetch，不致死**——`minCompletedPushRatio=1.0` 全量达成才走 push 路径。

## 7. 数据倾斜与长尾 Task

判定：UI Stages 页按 Shuffle Read Size / Duration 排序 → 单 task 悬殊；SQL 页找 SkewedJoin/Split 节点是否生效（AQE 处理过的 plan 会显示切分标记）。

| 参数 | 默认 | 说明 |
|---|---|---|
| `spark.sql.adaptive.skewJoin.enabled` | **true** | SMJ/ShuffledHashJoin 倾斜自动切分+复制 |
| `skewJoin.skewedPartitionFactor` | **5.0** | > 中位数×5 **且** > 绝对阈值才判倾斜（双条件） |
| `skewJoin.skewedPartitionThresholdInBytes` | **256MB** | 绝对阈值（应 > advisory 64MB） |
| `spark.sql.adaptive.forceOptimizeSkewedJoin` | **false** | 宁可加 shuffle 也优化 |
| `spark.sql.shuffle.spreadNullJoinKeys.enabled` | **false（4.3 新）** | NULL join key 倾斜打散（外连接/反连接）——**null key 倾斜是新场景点** |
| `spark.speculation`（interval 100ms / multiplier 3 / quantile 0.9） | **false** | 4.0 起放宽默认值——"升级后推测执行不灵了"的坑（03 篇 §2.2-⑦ 回链） |
| `spark.locality.wait` | **3s** | 长任务 + locality 差时调大 |

**AQE 判倾斜是"相对中位数 × factor 且绝对阈值"双条件**——小表全员倾斜时相对条件可能不触发（案例 3 的教训）。

## 8. 性能退化：GC / 慢节点 / locality

- **GC 退化信号**：Executors 页 GC Time 列占比高（>15% 起可疑，02 篇 §6 判据回链）→ Flame Graph 看 MajorGC 密集区 → 调 Eden/G1 参数。Executor 峰值指标 `MinorGC/MajorGC Count/Time` 接监控
- **慢节点**：同 stage 分位数悬殊 + 失败集中在同 host → excludeOnFailure 排除（§4）；4.0 放宽的 speculation 默认值按需调回
- **Shuffle Spill**：Spill (memory/disk) 列非零 → 内存不够排序聚合 → `spark.memory.fraction` 或 `spark.sql.shuffle.partitions`（03 篇 §2.2-③ AQE 合并回链）
- `spark.shuffle.accurateBlockSkewedFactor` 默认 -1.0（关）——超中位数×factor 的 block 精确记录；建议对齐 skewJoin 的 5.0

## 9. 提交与部署故障（YARN / K8s / Standalone 三栏）

| 维度 | YARN | K8s | Standalone |
|---|---|---|---|
| 第一命令 | `yarn logs -applicationId`（01 篇 §6.5） | `kubectl describe pod` + `kubectl logs`（4.3 Debugging 节） | Master/Worker Web UI + 日志 |
| 起不来 | RM 拒绝（队列 AM 资源占比、`spark.yarn.am.memory` 默认 512m） | pod pending → `allocation.executor.timeout` 默认 **600s** 超时删除、`maxPendingPods`/`batch.size`=20 | Master 单点（01 篇 §5.6 ZK 双主坑回链） |
| executor 连不上 driver | NM↔driver 网络 | **4.3 起 `useDriverPodIP=true` 直连 pod IP**，NetworkPolicy 拦截时回退 false 或排除 FeatureStep（01 篇 §7.10 回链） | worker↔driver 网络 |
| 环境排查 | `yarn.nodemanager.delete.debug-delay-sec` 保留 launch 环境 | 镜像 pullPolicy/pullSecrets；4.3 起 `allowPrivilegeEscalation=false` 可能影响提权 sidecar | **4.3 新坑见下** |

**4.3 Standalone 高频新坑**：cluster 模式 RPC 提交**只转发 `SPARK_*` 环境变量**（且排除 `SPARK_ENV_LOADED`/`SPARK_HOME`/`SPARK_CONF_DIR`/`SPARK_LOCAL_IP`/`SPARK_LOCAL_HOSTNAME`），`JAVA_HOME`/`HADOOP_CONF_DIR`/`YARN_CONF_DIR`/`LD_LIBRARY_PATH` **不再自动到 driver**——升级 4.3 后提交突然找不到 Hadoop 配置，回退 `spark.standalone.submit.filterEnvironment=false`，长期把 Hadoop 配置显式进 conf 分发。

**4.3 UI 自动化坑**：UI 操作改 CSRF+POST（`spark.ui.actionsViaGetEnabled=true` 恢复 GET 但 CSRF 仍在；`/workers/kill` 例外）；Master REST 请求体 >100m 返回 HTTP 413（`spark.master.rest.maxRequestBodySize`）。

## 10. 流作业故障：checkpoint / 状态 / Kafka

（对标 flink-04 的 checkpoint/恢复章）

**恢复失败分流**（重启报错看报错码）：

1. **`STREAMING_CHECKPOINT_MISSING_METADATA_FILE`**（4.2 新行为）：metadata 文件缺失但 offset/commit log 有数据 → 显式失败（防 exactly-once sink 重复写，SPARK-55058）→ 恢复文件或换 checkpoint 目录；确认不需要防护才回退 `spark.sql.streaming.checkpoint.verifyMetadataExists.enabled=false`
2. **State schema 不兼容**（`spark.sql.streaming.stateSchemaCheck` 默认 true）：变更规则——source 数量/类型不可变；增删 filter/限速允许；**File sink→Kafka 允许、Kafka→File 不允许**；output path 不可变；**有状态算子（agg/dedup/stream-stream join/mapGroupsWithState）schema 任何变更不允许**——逃生门是自定义 Avro 编码状态
3. **4.3 新**：file stream sink 启动时校验分区列（`INVALID_PARTITION_COLUMN_DATA_TYPE` 等）——**已有查询可能无法重启**，升级 4.3 的流迁移坑
4. **Continuous 模式**：**无自动 task 重试**，失败即停、手动从 checkpoint 重启；`epochBacklogQueueSize` 默认 10000 超了直接停流

**Kafka source 故障要点**：

| 参数 | 默认 | 坑点 |
|---|---|---|
| `failOnDataLoss` | **true** | offset 超出 retention 时 fail；关掉则静默丢数据 |
| `startingOffsets` | streaming=latest / batch=earliest | **恢复时永远从 checkpoint 继续**，startingOffsets 只在首次生效 |
| `groupIdPrefix` | `spark-kafka-source` | **查询自动生成 group.id，broker 侧 lag 要按前缀查**（Kafka 04 篇 lag 五分流回链） |
| `maxOffsetsPerTrigger` / `minOffsetsPerTrigger` | 无 / 默认 | 限流与 `maxTriggerDelay` 默认 15m |
| `kafkaConsumer.pollTimeoutMs` | 120000 | lag 大时调大 |

**RocksDB 状态后端故障信号**（03 篇 §1.3 参数表回链）：`Too many open files` → `rocksdb.maxOpenFiles`（默认 -1 全开，设正值 evict）；`boundedMemoryUsage` 默认 false——多实例节点防 OOM 必开（maxMemoryUsageMB=500 **软限制**）；changelog checkpointing 默认 false，可与传统机制双向切换（重启生效）。

## 11. 实战案例

### 案例 1：升级 4.3 后 Standalone cluster 提交全部失败

- **现象**：4.2→4.3 升级后，cluster 模式提交的作业在 driver 侧报找不到 Hadoop 配置，client 模式正常
- **定位**：driver 日志 `HADOOP_CONF_DIR` 为空 → 4.3 只转发 `SPARK_*` 环境变量（§9）
- **处置**：短期 `spark.standalone.submit.filterEnvironment=false` 回退；长期显式进 conf 分发
- **教训**：升级 4.3 前过一遍 01 篇 §1 变更表；环境依赖禁止隐式继承

### 案例 2：K8s executor 周期性 OOMKilled（退出码 137）

- **现象**：大表 join 作业运行数小时后 executor 成批消失，pod OOMKilled，作业最终因 `executor.maxNumFailures` 失败
- **定位**：`kubectl describe pod` 确认容器 OOM Kill 而非 JVM 内 OOM → peakMemoryMetrics：`JVMHeapMemory` 未顶满、`ProcessTreePython RSS` 超容器限额 → Python UDF 内存算在 overhead 里，overheadFactor 0.10 不够
- **处置**：`memoryOverhead` 显式调大或 `memoryOverheadFactor=0.40`；recovery mode（4.1+ 默认自动触发）让 OOM 后新 executor 单 task 独占内存；更彻底上 ExecutorResizePlugin（4.2+ 原地扩容）
- **教训**：退出码先分 52/137，两种 OOM 调的不是同一组参数；PySpark 容器内存公式 = memory + overhead + offHeap + pyspark.memory

### 案例 3：Stage 长尾——99% task 几秒，1 个 task 40 分钟

- **现象**：SQL ETL 最后一个 shuffle stage 拖死整体，Duration 分位数 min=2s / max=40min，长尾 task 的 Shuffle Read 远大于中位数
- **定位**：SQL 页无 skew 切分标记 → 分区大小未同时过 factor=5.0 与 256MB 两道门槛 → 长尾 key 全是 NULL（外连接 null key 倾斜，AQE skewJoin 治不了）
- **处置**：开 `spark.sql.shuffle.spreadNullJoinKeys.enabled=true`（4.3 新）；普通热点开 `forceOptimizeSkewedJoin` 或调低绝对阈值；仍不行按 03 篇 §2.2-④ 手动两阶段聚合
- **教训**：AQE 判倾斜是双条件，小表全员倾斜时相对条件可能不触发

### 案例 4：流作业重启报 STREAMING_CHECKPOINT_MISSING_METADATA_FILE

- **现象**：4.1→4.3 升级后重启流查询直接失败，报 checkpoint metadata 文件缺失；4.1 时代同场景静默生成新 query ID 继续跑
- **定位**：offsets/ 数量正常、metadata 文件被人工清理/对象存储生命周期规则删掉 → 4.2 起改为显式失败（防 exactly-once sink 重复写）
- **处置**：从备份恢复 `_metadata` 文件重启；拿不回就换新 checkpoint 目录（接受 sink 侧去重风险）；确认不需要防护再回退 verify 开关
- **教训**：checkpoint 目录必须纳入备份与对象存储生命周期豁免清单；metadata 文件名本身要写进监控

## 12. 排查速查卡

| 症状 | 第一动作 | 本篇章节 |
|---|---|---|
| task failed N times | Stage detail 看 error 分流 | §3 |
| executor lost | **退出码判型 52/137/143** | §4 §5 |
| FetchFailedException | ESS 状态 + checksum 定位 | §6 |
| 长尾 task | Summary Metrics 分位数 | §7 |
| 提交找不到 Hadoop 配置（4.3） | `filterEnvironment` / conf 分发 | §9 |
| 流重启失败 | checkpoint 三件套 + 报错码 | §10 |
| lag 查不到消费组 | `groupIdPrefix` 前缀查 | §10 |
| HS 看不到应用 | 事件日志权限 + incomplete | §2 |

**检查清单**（呼应 02 篇 §8 与 03 篇 §2.3 模板）：

```
□ excludeOnFailure.enabled 已开（默认 false 永不排除）
□ 退出码 52/137/143 分型写进告警规则
□ executor.processTreeMetrics.enabled=true + eventLog.logStageExecutorMetrics=true
□ shuffle.io.maxRetries×retryWait 与 GC 停顿匹配（默认 15s）
□ PySpark：overhead 因子按 Python 内存重估，pyspark.memory 显式设
□ K8s：recovery mode 确认未显式禁用；NetworkPolicy 放行 driver 端口
□ 流：checkpoint 目录纳入备份豁免清单
□ 流：failOnDataLoss 与 retention 窗口对齐
□ RocksDB：boundedMemoryUsage 多实例节点必开
□ 升级 4.3：Standalone 环境变量过滤 + 流分区校验两坑过一遍
```

## 附录：参考链接

| 主题 | URL（前缀 spark.apache.org/docs/4.3.0/） |
|---|---|
| Monitoring | monitoring.html |
| Web UI | web-ui.html |
| Configuration | configuration.html |
| SQL Performance Tuning（AQE/skewJoin） | sql-performance-tuning.html |
| Running on YARN | running-on-yarn.html |
| Running on Kubernetes | running-on-kubernetes.html |
| Standalone | spark-standalone.html |
| Structured Streaming | streaming/index.html |
| Kafka Integration | streaming/structured-streaming-kafka-integration.html |
| Migration Guides | core-migration-guide.html · sql-migration-guide.html · streaming/ss-migration-guide.html |

**需查证清单**：`spark.sql.adaptive.streaming.stateless.enabled`（4.1 SS 迁移指南提及但 4.3 configuration 页检索不到）；Flame Graph 4.3 是否默认常开；`spark.metrics.appStatusSource.enabled` 默认值两页口径冲突；Push-based Shuffle 是否仍仅 YARN；K8s recovery mode 在 `task.cpus<=0.5` 时的行为（文档表截断）；Connect `foreachBatch.useClonedSession` 报错文案；SQL 4.2.0 PartitionPredicate bug 的受影响面。

*所有参数默认值取自 4.3.0 对应页面正文；4.3 新增/变更项已与 migration guide 交叉核对。*
