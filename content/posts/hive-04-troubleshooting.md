---
title: "Hive 4.x（04）：故障排查实战"
date: 2026-12-08T15:40:00+08:00
draft: false
description: "从告警到定因的八类分流总纲、连接失败全链路、HS2 会话与线程耗尽、Metastore Schema 校验与后端库坑、Tez 查询执行故障、ACID compaction 停摆与锁等待、Scheduled Queries 状态机、升级后排障、四个实战案例与速查卡。"
tags: ["Hive", "故障排查", "Metastore", "ACID"]
series: "Hive 4.x 运维"
---

> 整理自 hive.apache.org 官网（`/docs/latest/` 新版文档站十页 + Configuration Properties），整理日期 2026-12-08。03 篇 §5.8 讲"慢"（性能瓶颈定位 SOP），本篇讲"坏"——连不上、起不来、卡住、失败、堆积。系列基线 **Hive 4.2.1**（01 篇 §1）；官方 `/docs/latest/` 各页更新时间停在 2024-12，内容实质停在 4.0 时代，4.1/4.2 特有行为一律标"需查证"；凡 03 篇缺口清单里"官方无文档"的主题（锁管理专页、连接池调优全表、Tez setup）不编造参数。HDFS/YARN 底层故障一句回链 [Hadoop 04 排障篇](/posts/hadoop-04-hdfs-troubleshooting/)，不展开。
>
> **本系列**：[01 版本、架构与部署](/posts/hive-01-deploy/) · [02 ACID、监控安全与升级](/posts/hive-02-ops/) · [03 选型、规模与生产参考](/posts/hive-03-scale/) · **04 故障排查实战（本篇）**

---

## 1. 排查总纲：从告警到定因

八类分流：

| # | 现象/告警 | 第一动作 | 本篇章节 |
|---|---|---|---|
| 1 | HMS/HS2 连不上（Connection refused / Beeline 挂起） | 端口连通性 + `schematool -info` + 两服务日志 | §2 |
| 2 | HS2 起得来但查询全排队/新连接挂死 | 10002 Web UI Metrics Dump 看 `open_connections` / `exec_async_queue_size` | §3 |
| 3 | 元数据操作失败/巨慢（起不来、建表失败、编译久） | `schematool -info`/`-validate` + 元数据库慢查询日志 | §4 |
| 4 | 查询失败或结果异常（OOM/倾斜/小文件/权限拒绝） | EXPLAIN FORMATTED + YARN AM 日志 + `hive.mapred.mode` | §5 |
| 5 | ACID 表读写报错、读取变慢、compaction 堆积 | `SHOW COMPACTIONS;` + `SHOW TRANSACTIONS;` | §6 |
| 6 | 锁等待/写阻塞写 | `SHOW LOCKS EXTENDED;` 看阻塞链与心跳时间 | §6.5 |
| 7 | 定时任务没跑（Scheduled Queries 全 FAILED/TIMED_OUT） | `information_schema.scheduled_executions` 查 error_message | §7 |
| 8 | 升级后行为突变（参数失效、引擎报错、认证失败） | 4.0 变化清单 + 参数改名核对（`metastore.*` 前缀） | §8 |

第一动作三件套：

```bash
# 1. schema 与版本（最高频根因入口，01 篇 §5 命令表回链）
schematool -dbType mysql -info
# 2. HS2 指标（Web UI 默认 10002）
curl -s http://hs2:10002/metrics | grep -E 'open_connections|async_queue'
# 3. 两服务日志 + compaction 作业名（§6 命名格式直接定位）
```

## 2. 连接失败：客户端到 Thrift 全链路

定因分流四层：

1. **进程没起来**：HMS/HS2 是两个可独立部署的服务；HMS 官方**没有 stop-metastore 脚本**（kill pid 停服）。ps 确认进程 + 确认 9083/10000 监听
2. **HMS 起不来**（最大子类是 schema 校验失败，转 §4）：HS2 内嵌或远程 metastore 全挂 → 查询报 metastore 连接错
3. **客户端 URL 配错**：

```
# 远程 Thrift（binary）默认
jdbc:hive2://<host>:10000
# HTTP 模式：端口 10001 + path cliservice（容易漏 path）
jdbc:hive2://<host>:10001/default;transportMode=http;httpPath=cliservice
# ZK 服务发现（前提 HS2 侧 hive.server2.support.dynamic.service.discovery=true，默认 false）
jdbc:hive2://<zk-quorum>/;serviceDiscoveryMode=zooKeeper;zooKeeperNamespace=hiveserver2
```

ZK 模式 2.0/1.3 起（HIVE-11581）认证/传输/SSL 参数自动从 ZK 条目取，URL 不用再写。01 篇记录的 compose 撞号坑（HS2 容器 10000 映射宿主 10001，与单机 HTTP 端口撞号）在这里重现就是"端口对但服务不对"。

4. **认证参数不一致**：客户端/服务端共享参数（`hive.metastore.sasl.enabled`、`kerberos.principal`、`execute.setugi`、`thrift.framed.transport.enabled`，01 篇 L253-259 回链）不一致时表现为 GSSException / sasl 握手失败——先比对两侧 hive-site 再查 Kerberos 本身。

关键参数（默认值官方原文）：

| 参数 | 默认 |
|---|---|
| `metastore.thrift.port` / `hive.server2.thrift.port` | 9083 / 10000 |
| `hive.server2.thrift.http.port` / `.http.path` | 10001 / cliservice |
| `hive.metastore.client.socket.timeout` | 600s（0.14+；0.7-0.13 为 20s，老集群迁移时注意） |
| `hive.metastore.connect.retries` / `client.connect.retry.delay` | 3 / 1s |
| `hive.metastore.server.tcp.keepalive` | true（防半开连接堆积） |
| `hive.server2.thrift.max.message.size` | 100MB（HIVE-8680） |

## 3. HS2 会话与并发：连接堆积与线程耗尽

现象特征：高并发后新连接挂起、`hs2_open_sessions` 只增不减、Web UI 会话列表爆满、"HS2 卡死"但已有查询正常。

定因路径三层：

1. **TCP 模式每连接一线程且空闲不释放**（官方 HS2 Overview 原文，"potential performance issue"）——`hive.server2.thrift.max.worker.threads` 默认 500 打满后新连接排队；HTTP 模式走 Jetty（`http.max.worker.threads` 默认 500、idle 1800s）
2. **异步执行线程池打满**：`hive.server2.async.exec.threads` 默认 100、`async.exec.wait.queue.size` 默认 100——**超过即拒绝新请求**（官方原文）
3. **会话泄漏**（默认参数下的回收速度是坑）：

| 参数 | 默认 | 坑点 |
|---|---|---|
| `hive.server2.idle.session.timeout` | **7d** | 泄漏会话 7 天才回收 |
| `hive.server2.session.check.interval` | **6h** | 检查太慢，上面的超时形同虚设 |
| `hive.server2.idle.operation.timeout` | **0ms（不回收）** | terminal 状态 operation 长期占 OperationManager |
| `hive.server2.close.session.on.disconnect` | true | 客户端连接池配 false 的场景要警惕 |

生产建议：`idle.session.timeout` 下调到小时级（如 1h）、`check.interval` 下调到 1~5m、`idle.operation.timeout` 设正值。监控指标（02 篇 §4 全表回链）：`open_connections` / `cumulative_connection_count` / `hs2_open_sessions` / `hs2_abandoned_sessions` / `exec_async_queue_size`。

## 4. Metastore 故障：Schema 校验与后端库

现象特征：HMS 启动即退、日志 `Version information not found in metastore.`（官方 Schema Tool 页原文）、`-validate` 失败、建表/加分区报错、`directsql_errors` 指标增长。

**Schema 版本不匹配（最高频）诊断流**：`metastore.schema.verification` 默认 **true** → 严格模式不隐式改 schema，旧 schema 起服务直接失败。

```bash
schematool -dbType mysql -info                      # 对照 Hive 版本与 schema 版本
schematool -dbType mysql -validate                  # 校验库内容与记录版本一致性
schematool -dbType mysql -upgradeSchemaFrom 3.1.0 -dryRun   # 审升级脚本序列再真升级
```

**严禁**用 `datanucleus.schema.autoCreateAll=true` + `verification=false` 绕过——官方明示 auto create "not recommended in production; run schematool instead"。

**后端库专属坑**（01 篇 §5 矩阵回链，本篇补"现象"）：

| 后端 | 现象 | 处置 |
|---|---|---|
| MariaDB + connector 8.0.12+ | Metastore 无法启动 | 换驱动版本（KEYWORDS 表差异） |
| PostgreSQL | 部分操作失败 | `metastore.try.direct.sql.ddl=false`（官方原文） |
| Oracle + BONECP | 间歇性 "No such lock.." / "No such transaction…" | 改 `datanucleus.connectionPoolingType=DBCP` |

**direct SQL 失败回退**：`metastore.try.direct.sql` 默认 true，direct SQL 拉分区/列统计比 ORM 快一个量级；出错时 `directsql_errors` 指标增长 → 查元数据库慢查询/锁。

**连接池耗尽**：`datanucleus.connectionPoolingType` 默认 HikariCP（3.0 起）、`connectionPool.maxPoolSize` 默认 10（官方只说该尺寸用于 2 个连接池，池名未写明）。**4.0.0-alpha-1 起透传前缀从 `dbcp.*` 改为 `hikaricp.*`**——升级后 dbcp.* 调优参数静默失效，典型"升级后突变"（§8）。

**消息超限**：单次 RPC 超 100MB 被拒——超大分区列表 get_partitions 时可能触发（03 篇 §6 get_partitions 风暴回链）。

## 5. 查询执行故障：Tez 上的失败与异常结果

与 03 篇 SOP 分工：03 讲"慢"，本节讲"失败/异常结果"。

### 5.1 OOM 分流（Tez 容器被 YARN 杀）

```
hive.tez.container.size   默认 -1 = 继承 mapper 容器尺寸
hive.tez.java.opts        默认空 = 继承 map 任务 Java opts
```

- MapJoin 内存：`hive.auto.convert.join.noconditionaltask.size` 默认 **10MB**——小表估计超限不转 mapjoin 或强行塞大表 OOM，按容器内存重估
- Reducer 内存：`hive.exec.reducers.bytes.per.reducer` 默认 256MB、`hive.exec.reducers.max` 默认 1009；倾斜 reducer 单点 OOM → 转倾斜治理
- 官方原文警告：`ngrams()`/`context_ngrams()` precision 调高 "could potentially crash the JVM with an OutOfMemory error"

### 5.2 倾斜与小文件

| 参数 | 默认 | 说明 |
|---|---|---|
| `hive.groupby.skewindata` / `hive.optimize.skewjoin` | false | 开启才走倾斜优化 |
| `hive.skewjoin.key` | 100000 | 同 key 行数超此值判倾斜 |
| `hive.tez.auto.reducer.parallelism` | false | 自动并行度（HIVE-7158） |
| `hive.merge.tezfiles` | **false** | Tez 上想合并必须显式开（map-only 走 mapfiles=true） |
| `hive.merge.smallfiles.avgsize` / `size.per.task` | 16MB / 256MB | 02 篇小文件治理回链 |
| `hive.exec.max.created.files` | 100000 | 防爆炸保护 |
| `hive.error.on.empty.partition` | false | 动态分区空结果不报错——静默产生"少分区"时想到它 |

### 5.3 保护性限制与 EXPLAIN 工具箱

- `hive.exec.max.dynamic.partitions` 默认 1000（总量）/ `.pernode` 默认 100
- `hive.mapred.mode` 2.x 起默认 **strict**（禁全表扫、ORDER BY 必须带 LIMIT）——升级后老脚本突然报 strict 错是高频"升级后突变"
- `EXPLAIN ANALYZE`（HIVE-14362）：plan 上标 `(estimated)/(actual)` 行数——**统计信息失真的直接证据**（如 `rows=500/13`）
- `EXPLAIN VECTORIZATION`：看为什么没走向量化；`EXPLAIN FORMATTED LOCKS <sql>`：JSON 输出锁

### 5.4 ReExecution：排障时的干扰项

失败自动重跑（HIVE-17626，`hive.query.reexecution.enabled` 默认 true，策略 `overlay,reoptimize`）——用运行时算子行数重出计划，官方场景：missing/incorrect statistics、many joins。**排障时注意"查询结果变了"可能是 reexecution 用了新计划**，不是数据问题。

## 6. ACID 故障：compaction 停摆、aborted 事务与锁等待

### 6.1 诊断命令四件套（字段解读）

- `SHOW COMPACTIONS`（可带库表/分区/状态过滤）：状态机六态——`initiated`（排队）/ `working` / `ready for cleaning` / `failed`（**the metastore log will have more detail**）/ `succeeded` / `attempted`（initiator 尝试调度失败）；输出含 HadoopJobId、Initiator host、Error message
- `SHOW TRANSACTIONS`：open/aborted 事务 + **last heartbeat 时间**（2.2.0+）——心跳停止即写入端挂了
- `SHOW LOCKS EXTENDED`：锁状态 acquired/waiting/aborted + **阻塞本锁的锁 Id** + 心跳时间 + agent info（SQL 客户端=query ID）
- compaction 作业在 YARN 上的作业名：`<hostname>-compactor-<db>.<table>.<partition>`（官方格式，按名找日志）

### 6.2 compaction 停摆六定因

1. **三开关没开**（initiator/worker/cleaner，02 篇 §1 默认全关）——"永远不压缩"
2. **连续失败自动熔断**：`metastore.compactor.initiator.failed.compacts.threshold` 默认 **2**——同分区连续失败 2 次后 Initiator 停止自动调度，`failed.retry.time` 默认 **7d** 后才重试。**自愈路径（官方原文）：手动 `ALTER TABLE ... COMPACT` 成功一次后自动调度恢复**
3. **worker 超时**：`hive.compactor.worker.timeout` 默认 86400s，超时判失败重新排队 → 死循环时查 YARN 队列资源
4. **initiator 周期告警**：`long.running.initiator.threshold.warning/error` 默认 6h/12h
5. **池化误配**（03 篇 §6 compaction pooling 回链）：请求指定不存在的池名 → 滞留；**default pool 全集群至少留 1 worker 线程，否则 "compaction requests may never be processed"**（官方原文）
6. **无数据属主权限**：compactor 以数据属主身份跑——需 `hadoop.proxyuser.hive.hosts/groups` 进 core-site.xml，failed 日志里找 permission 类报错

### 6.3 aborted 事务清理

- 自动触发阈值：`hive.compactor.abortedtxn.threshold` 默认 1000 个、`aborted.txn.time.threshold` 默认 **12h**（最老 aborted 事务年龄）
- 手动清理：`ABORT TRANSACTIONS <txnId> ...`（配 `SHOW TRANSACTIONS` 选候选）
- **`metastore.txn.timeout` 所有组件必须同值**（默认 300s，`hive.txn.timeout` 已废弃）——不一致时活动事务被误判超时 abort → 报 "No such transaction…"
- 4.0 专用指标（02 篇 §4 表回链）：`num_aborted_transactions`、`oldest_aborted_txn_id/_age_in_sec`、`compaction_num_failed`、`compaction_initiator_failure_counter`、`oldest_lock_age_in_sec`——**接告警，否则熔断是静默的**

### 6.5 锁等待：默认参数下最长阻塞 91 分钟

DbLockManager 重试行为（官方 Transactions 页原文）：`hive.lock.numretries` 默认 100、`hive.lock.sleep.between.retries` 默认 60s，首次 backoff 100ms 逐次翻倍、上限 60s——**默认参数下获取锁最长阻塞约 91 分 42 秒**（官方原文给的算式）。查询"卡住不动"先看是不是在等锁。

行为陷阱：`hive.txn.strict.locking.mode` 默认 **true**（非 ACID 表 INSERT 拿排他锁、阻塞其他 insert 和读）；`hive.txn.xlock.iow` 默认 true（INSERT OVERWRITE 拿排他锁）。

## 7. 定时任务故障：Scheduled Queries 状态机

现象：到点没执行、执行记录 TIMED_OUT、error_message 有值但任务"看起来正常"。

| 定因 | 机制（官方原文） |
|---|---|
| 全局开关关了 | `metastore.scheduled.queries.enabled` 默认 true；为 false 时 "forces all HMS scheduled query related endpoints to return with an error" |
| **长查询被误判 TIMED_OUT** | 执行超 `execution.timeout` **默认 2 分钟**未更新即超时——>2min 的维护查询天然被误判，需上调 |
| 历史记录"消失" | `execution.max.age` 默认 30 days 过期清理 |
| 跨 namespace 查不到 | `hive.scheduled.queries.namespace` 默认 `hive`，两套 namespace 互不可见 |
| 授权插件拒绝 | `hive.security.authorization.scheduled.queries.supported` 默认 **false**——未确认支持时调度调用被拒 |
| 禁用后在跑的执行 | 会跑完（官方原文），别当故障 |

诊断：`select * from information_schema.scheduled_executions order by scheduled_execution_id desc limit N;` 看 state/elapsed/error_message；`executor_query_id` 回 HS2 operation log。

## 8. 升级后排障：4.x 行为变化

官方 4.0 概览页明确的变化（故障视角，特性清单在 01 篇）：

1. **参数改名**：`hive.metastore.*` → `metastore.*`（保留旧名兼容）；compactor 侧 `hive.compactor.initiator.on/cleaner.on/worker.threads` 已 deprecated → `metastore.compactor.*`。⚠️ 官方没有完整改名清单（03 篇缺口清单已记录）
2. **连接池前缀**：`dbcp.*` → `hikaricp.*`（4.0.0-alpha-1 起）
3. **引擎**：Spark 已移除、MR 已弃用——`hive.execution.engine=tez` 报 mr/spark 相关错 = 配置残留
4. **锁行为变化**：zero-wait readers、lockless reads——`SHOW LOCKS` 输出与旧版本不同，**读相关锁等待现象在 4.x 可能整体消失**，先确认版本再按旧经验定因
5. **CLI 弃用**：脚本里 `hive` 命令行为差异 → Beeline
6. **Date/Timestamp fixes + Calcite 升级**：升级后同一查询结果可能不同——数据"变了"先查 release notes 再查数据

## 9. 实战案例

### 案例 1：HMS 升级后起不来——schema 版本校验失败

- **现象**：3.1 → 4.2.1 升级后 HMS 启动即退，日志 `Version information not found in metastore.`
- **定位**：`schematool -info` → schema 版本停在 3.1.0；`-validate` 确认库内容一致；`-upgradeSchemaFrom 3.1.0 -dryRun` 审出 3.1.0→3.2.0→…→4.2.0 脚本序列
- **处置**：备份元数据库 → 真升级 → `-info`/`-validate` 复验 → 灰度起 HS2 跑回归
- **教训**：严禁 autoCreateAll 绕过；`-dryRun` 先行是 01 篇 §5 两条硬规则之一

### 案例 2：HS2"卡死"——连接堆积而非死机

- **现象**：BI 高峰期新连接挂起、已有查询正常；`hs2_open_sessions` 两周持续走高
- **定位**：Metrics Dump → `open_connections` 逼近 500、`exec_async_queue_size` 满；jstack 数 thrift worker = 连接数（TCP 每连接一线程不释放）；大量 idle 超一周会话——默认 `idle.session.timeout=7d` + `check.interval=6h` 回收极慢
- **处置**：客户端池加 idle 回收；下调两个超时参数；高并发常驻连接切 HTTP 模式 + 多实例 ZK 服务发现
- **教训**：`idle.operation.timeout` 默认 0ms；"HS2 卡死"先分清线程耗尽 vs 死锁 vs DB 连接池（§4）

### 案例 3：ACID 表读取越来越慢——compaction 静默停摆

- **现象**：流写入的 ACID 表查询持续变慢；`SHOW COMPACTIONS` 中该表分区停在 `failed`，无新 initiated
- **定位**：metastore 日志按作业名 `<hostname>-compactor-<db>.<table>.<partition>` 找到 YARN 作业 → failed 原因为 compactor container OOM；`failed.compacts.threshold` 默认 2——连续 2 次失败后自动调度熔断，7 天后才重试
- **处置**：`ALTER TABLE t COMPACT 'major'` 手动压缩并放大内存（02 篇 §1 语法回链）→ 手动成功后自动调度恢复；`hive.compactor.job.queue` 指专用队列
- **教训**：`compaction_num_failed` 指标接告警，否则熔断是静默的；读慢/delta 堆积排查入口 = SHOW COMPACTIONS 状态机

### 案例 4："No such transaction…"——超时值不一致的连环报错

- **现象**：Streaming 写入间歇报 `No such transaction…` / `No such lock …`
- **定位**：`SHOW TRANSACTIONS` 看 last heartbeat；对照各组件 `metastore.txn.timeout`——官方明示必须所有组件一致，不一致时活动事务被误判 abort；叠加 Oracle+BONECP 已知间歇性问题
- **处置**：统一 `metastore.txn.timeout`；Oracle 后端改 DBCP；遗留 aborted 事务 `ABORT TRANSACTIONS` 清理
- **教训**：错误信息直接对应官方文档的高频组合坑（超时不一致 + 连接池实现）；`num_aborted_transactions` 指标前移发现

## 10. 排查速查卡

| 症状 | 第一动作 | 本篇章节 |
|---|---|---|
| Beeline 连不上 | URL 四形态核对 + 端口/进程 | §2 |
| 新连接挂起旧查询正常 | Metrics Dump 看连接数与队列 | §3 |
| HMS 起不来 | `schematool -info` | §4 |
| 查询 OOM | `hive.tez.container.size` 判定链 | §5.1 |
| ACID 表变慢 | `SHOW COMPACTIONS` 状态机 | §6 |
| 查询"卡住不动" | `SHOW LOCKS EXTENDED` 阻塞链 | §6.5 |
| 定时任务 TIMED_OUT | scheduled_executions 查 error_message | §7 |
| 升级后参数失效 | `metastore.*`/`hikaricp.*` 改名核对 | §8 |

**检查清单**（呼应 02 篇 §8 巡检清单）：

```
□ metastore.schema.verification=true 保持开启，升级走 -dryRun
□ idle.session.timeout / check.interval 已下调（默认 7d/6h 太慢）
□ idle.operation.timeout 已设正值
□ compaction_num_failed / initiator_failure_counter 接告警
□ default compaction pool 至少 1 worker
□ metastore.txn.timeout 全组件一致
□ compaction 专用 YARN 队列
□ scheduled queries 的 execution.timeout 按最长任务上调
□ 升级核对清单：metastore.* / hikaricp.* / engine=tez / strict mode
```

## 附录：参考链接

| 主题 | URL |
|---|---|
| HS2 Clients（JDBC URL 全集） | hive.apache.org/docs/latest/user/hiveserver2-clients/ |
| HS2 Overview | .../docs/latest/user/hiveserver2-overview/ |
| Hive Metrics | .../docs/latest/user/hive-metrics/ |
| Hive Transactions | .../docs/latest/user/hive-transactions/ |
| Schema Tool | .../docs/latest/admin/hive-schema-tool/ |
| Metastore 3.0 Administration | .../docs/latest/admin/adminmanual-metastore-3-0-administration/ |
| EXPLAIN | .../docs/latest/language/languagemanual-explain/ |
| Query ReExecution | .../docs/latest/user/query-reexecution/ |
| Compaction Pooling | .../docs/latest/language/compaction-pooling/ |
| Scheduled Queries | .../docs/latest/language/scheduled-queries/ |
| Configuration Properties | .../docs/latest/user/configuration-properties/ |

**需查证清单**：`hive.execution.engine` 4.x 默认值（confprops 页仍写 mr/deprecated）；`hive.server2.webui.host` 默认值官方两处口径矛盾（0.0.0.0 vs 127.0.0.1）；HMS 4.0 ZK 服务发现参数名；`datanucleus.connectionPool.maxPoolSize=10` 在 4.x 是否变化；4.1/4.2 特有排障行为（官方 changelog 停在 4.0.0）；ACID 升级硬约束对 4.x 的适用性。

*参数默认值均出自官方页面原文；官方无文档处（03 篇缺口清单）未补造。*
