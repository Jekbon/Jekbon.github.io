---
title: "Hive 4.x（02）：ACID、监控安全与升级"
date: 2026-12-02T17:00:00+08:00
draft: false
description: "ACID 前置要求与必配参数、Compactor 组成与调度、压缩类型与阈值（Minor/Major/Rebalance）、监控指标与可观测性、安全与授权、Replication 复制容灾、升级路线与检查清单（含 3.x→4.x ACID 硬约束）。"
tags: ["Hive", "ACID", "监控", "安全"]
series: "Hive 4.x 运维"
---

> 整理自 hive.apache.org 官网（下载页 + `/docs/latest/` 新版文档站），整理时间 2026-12-02。cwiki.apache.org 上的 Hive 运维文档已只读，现以新版文档站为准；文中未标注「官方未覆盖」的内容均来自官方页面原文。
>
> **本系列**：[01 版本、架构与部署](/posts/hive-01-deploy/) · [02 ACID、监控安全与升级](/posts/hive-02-ops/) · [03 选型、规模与生产参考](/posts/hive-03-scale/) · [04 故障排查实战](/posts/hive-04-troubleshooting/)

## 1. ACID 与 Compaction 运维（Hive 最容易踩的运维区）

### 1.1 前置要求
- 表必须是 **bucket 表**
- 仅支持 **ORC** 文件格式
- 表属性 `transactional=true`，且**一旦设为 ACID 表不可逆**
- 必须用 `DbTxnManager`
- **External 表不能设为 ACID**

### 1.2 必配参数

客户端 / HS2 侧：

| 参数 | 需要值 | 默认 |
|---|---|---|
| `hive.support.concurrency` | **true** | false |
| `hive.txn.manager` | `org.apache.hadoop.hive.ql.lockmgr.DbTxnManager` | `DummyTxnManager` |
| `hive.exec.dynamic.partition.mode` | **nonstrict** | strict |
| `hive.enforce.bucketing` | true（**Hive 2.0 起已不需要**） | — |
| `hive.txn.strict.locking.mode` | — | true |
| `hive.txn.timeout` | — | 300s（**已废弃**，改用 `metastore.txn.timeout`） |
| `hive.txn.max.open.batch` | — | 1000 |
| `hive.max.open.txns` | — | 100000 |

Metastore 侧（**默认全关，必须手动打开**）：

| 参数 | 需要值 | 默认 |
|---|---|---|
| `hive.compactor.initiator.on` | **true** | false |
| `hive.compactor.cleaner.on` | **true** | false |
| `hive.compactor.worker.threads` | **> 0** | 0 |

### 1.3 Compactor 组成与调度参数

- **Initiator**：发现待压缩的表/分区，1.3.0 起可多实例启用
- **Worker**：每个 Worker 处理一个 compaction 作业（跑成 MapReduce/Tez job）
- **Cleaner**：压缩完成后删除旧 delta 文件，`hive.compactor.cleaner.run.interval` 默认 5000ms
- **AcidHouseKeeperService**：中止超时无心跳的事务，`hive.timedout.txn.reaper.interval` 默认 180s

| 参数 | 默认值 |
|---|---|
| `hive.compactor.check.interval` | 300s |
| `hive.compactor.worker.timeout` | 86400s |
| `hive.compactor.worker.sleep.time` | 10800ms |
| `hive.compactor.worker.max.sleep.time` | 320000ms |
| `hive.compactor.job.queue` | ""（空=由 Hadoop 调度器决定） |

### 1.4 压缩类型与阈值

| 类型 | 行为 | 触发阈值 |
|---|---|---|
| Minor | 多个 delta 合并为每 bucket 一个 delta | `hive.compactor.delta.num.threshold` = **10** |
| Major | delta + base 合并成新 base（更贵更彻底） | `hive.compactor.delta.pct.threshold` = **0.1**（10%）；`hive.compactor.abortedtxn.threshold` = **1000**；`hive.compactor.aborted.txn.time.threshold` = **12h** |
| Rebalance | 解决隐式 bucket 文件数据倾斜（官方称差异可达 **100 倍以上**），使用**排他写锁**，会阻塞并发写入 | 见《Rebalance compaction》 |

单次作业最多处理 `hive.compactor.max.num.delta` = **500** 个 delta。

手动操作：
```sql
ALTER TABLE t COMPACT 'minor';
ALTER TABLE t COMPACT 'major';
ALTER TABLE t COMPACT 'major'
  WITH OVERWRITE TBLPROPERTIES ("compactor.mapreduce.map.memory.mb"="3072");
SHOW COMPACTIONS;
-- 表属性 NO_AUTO_COMPACTION 可禁用自动压缩
```
另有 **compaction pooling / 压缩请求优先级**（Language Manual 专页）用于排队治理。

---

## 2. 监控与可观测性

**指标输出渠道**（官方原文）：JMX（JSON 编码）、本地 JSON 文件、HDFS、Console。**默认只启用 JMX 和 JSON file reporter**。HS2 Web UI 的 "Metrics Dump" 标签可直接看。

⚠️ 官方 Metrics 页**未提及 Prometheus 集成**——如需 Prometheus，走社区方案（JMX exporter / jmx_prometheus_javaagent）属自行实施，不在官方文档保障范围内。

值得盯的指标（括号内为引入版本）：

| 类别 | 指标 |
|---|---|
| 连接 | `open_connections`(2.0.0)、`open_operations`(2.0.0) |
| 会话 | `hs2_open_sessions`(2.2.0)、`hs2_active_sessions`(2.2.0) |
| 查询 | `hs2_submitted_queries`(2.2.0)、`hs2_failed_queries`(2.2.0) |
| 编译 | `compile`(0.8.0)、`parse`(0.12.0)、`semanticAnalyze` |
| 任务 | `hive_tez_tasks`(2.2.0)、`hive_spark_tasks`(2.2.0，引擎已移除但指标名仍在) |
| 压缩/事务 | `compaction_num_working`(4.0.0)、`compaction_num_failed`(4.0.0)、`num_aborted_transactions`(4.0.0) |
| JVM | `GarbageCollectorMetricSet`(1.3.0)、`MemoryUsageGaugeSet`(1.3.0) |

其他可观测性：
- **HiveCounters**：任务级计数器（`RECORDS_IN`、`DESERIALIZE_ERRORS` 等）
- **血缘 Hook**：`hive.lineage.hook.info.enabled`（默认 **false**），开启后在 Hook 中捕获血缘信息
- **Query ReExecution**：Hive 3.0 引入的失败查询自动重跑机制（有专页）
- **日志**：见系列 01 第 4.4 节；Metastore 独立包用 `metastore.log4j.file`

---

## 3. 安全与授权

- **Storage Based Authorization in the Metastore Server**（0.10 起）：Metastore 服务端基于 HDFS 权限做授权，官方专页
- **旧的 authorization mode 已弃用**：官方页面标题即《Hive deprecated authorization mode / Legacy Mode》→ 新集群不要再配 SQL Standard/Storage-based 之外的老授权模式
- **Permission Inheritance in Hive**：HDFS 文件/目录权限与 ACL 自动继承，建表/写文件时权限模型要理清
- **Kerberos**：HS2 与 HMS 两侧参数见系列 01 第 4.2 / 4.4 节；注意客户端与服务端共享参数必须一致（`sasl.enabled`、`kerberos.principal`、`execute.setugi`、`thrift.framed.transport.enabled`）
- **LDAP 用户/组过滤**：限制哪些用户能连 HS2（专页，1.3.0+）
- **OAuth 2**（2025-09-30 专页）+ **SAML 2.0 / JWT**（4.0 起）：现代 IdP 接入路径，HMS 的 Thrift over HTTP 也支持 JWT 认证
- ⚠️ 官方文档中**没有 Ranger/Sentry 集成页**——细粒度授权（Ranger Hive Plugin 等）属外部项目，需单独查 Ranger 文档

---

## 4. 复制与容灾（Replication）

官方 Replication 框架：基于 **Metastore 事件 + ExIm（Export/Import）** 做集群间元数据与数据复制，**需要外部编排服务**驱动（不是开箱即用的自动同步）。
Hive 4.0 的改进：优化 bootstrap、外部表快照复制、**复制追踪指标**、**checkpointing**。

---

## 5. 升级路线与检查清单

### 5.1 版本升级（如 3.1.x → 4.2.1）

```
□ 1. 确认目标基线：JDK 21 + Hadoop 3.4.1 + Tez 0.10.5
□ 2. 备份 metastore 数据库（mysqldump / pg_dump）+ 备份 hive-site.xml 等配置
□ 3. schematool -dbType <db> -upgradeSchemaFrom <旧版本> -dryRun  → 审阅脚本序列
□ 4. 【ACID 关键】Hive 3 之前创建的事务表：升级前对**每个分区**执行 Major Compaction
□ 5. 执行 schematool -upgradeSchemaFrom <旧版本>
□ 6. 处理引擎迁移：Hive on Spark 已**移除**、Hive on MR 已**弃用** → 全部改 Tez
□ 7. 处理客户端迁移：Hive CLI 已弃用 → Beeline
□ 8. 检查配置参数改名：Metastore 侧 hive.metastore.* → metastore.*（保留旧名兼容，但新集群建议用新名）
□ 9. 校验：schematool -dbType <db> -info / -validate
□ 10. 灰度：先起 HMS 验证元数据读写，再起 HS2 跑回归 SQL
```

**官方原文的 ACID 升级硬约束**：
> "Any transactional tables created by a Hive version prior to Hive 3 require Major Compaction to be run on every partition before upgrading to 3.0."
> - 自上次 Major Compaction 后执行过 update/delete/merge 的分区，**必须先完成一次 Major Compaction**
> - 压缩开始后到升级完成前，该分区**不得再执行** update/delete/merge
> - 只有 insert 结果的表/分区完全兼容，无需压缩
> - 违反将导致**数据损坏/不一致**

下载页也重复了这条：升级到 3.0.0 时 "The on-disk layout of Acid tables has changed with this release."

### 5.2 日常巡检清单

```
□ HMS 进程存活 + 9083 可连（多实例逐个连）
□ HS2 进程存活 + 10000/10001 可连 + 10002 Web UI 可访问
□ SHOW COMPACTIONS; 无长期堆积/失败（对照 compaction_num_failed 指标）
□ hs2_failed_queries / hs2_submitted_queries 比例
□ num_aborted_transactions 是否增长（写入端心跳异常征兆）
□ hs2_open_sessions 是否只增不减（连接泄漏；对照 TCP 模式每连接一线程的隐患）
□ metastore DB 连接数、慢查询、表膨胀（TXNS/PARTITIONS 等大表）
□ /tmp/<user>/hive.log 中 ERROR/WARN；operation log 目录磁盘占用
□ HDFS /user/hive/warehouse 与 /tmp 权限（g+w）
□ scratch 目录残留 → hive --service cleardanglingscratchdir -r（dry-run 先看）
□ 证书/keytab 到期时间（Kerberos、SSL）
□ 元数据库定期备份任务是否成功
```

---
