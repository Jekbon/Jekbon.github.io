---
title: "PostgreSQL 19（04）：故障排查实战"
date: 2026-12-08T16:30:00+08:00
draft: false
description: "从告警到定因的七类分流总纲、连接耗尽与预留槽救生索、锁等待阻塞链与 ACCESS EXCLUSIVE 排队、vacuum 与 XID 回卷三级预警、WAL 堆积四查与 REPACK 膨胀回收、复制延迟 LSN 阶差与中断决策树、慢查询 wait_event 三分类、崩溃恢复与数据损坏、19 排障雷达、四个实战案例。"
tags: ["PostgreSQL", "故障排查", "WAL", "vacuum"]
series: "PostgreSQL 19 运维"
---

> 整理自 PostgreSQL 官方文档（postgresql.org/docs/19/，runtime-config 各节 + routine-vacuuming + explicit-locking + wal-configuration + warm-standby + hot-standby + progress-reporting + 各 pg_* 工具页），核实日期 2026-12-08。03 篇 §4 是一页式 Playbook（每场景 5~10 行处置），本篇按**定因路径**纵深展开——总纲表里每类的"深挖方向"就是 03 没讲的部分。与 [MySQL 04 排障篇](/posts/mysql-04-troubleshooting/) 形成机制对照：PG 没有"跳过事务"，WAL 断了只有 pg_rewind/重做 basebackup 两条路；PG 的"大事务"不卡复制回放而卡 vacuum（xmin horizon）；PG 空间第一杀手是复制槽而非 binlog。默认值均为 19 官方文档核实值，19 特有行为存疑处标"需查证"。
>
> **本系列**：[01 部署与核心配置](/posts/postgres-01-deploy/) · [02 安全、备份与高可用](/posts/postgres-02-ops/) · [03 GIS、容器化与升级故障](/posts/postgres-03-scale/) · **04 故障排查实战（本篇）**

---

## 1. 排查总纲：从告警到定因

七类分流：

| 告警/现象 | 第一动作（30 秒） | 深挖方向 | 本篇章节 |
|---|---|---|---|
| 连接耗尽（FATAL 53300） | psql 超级用户走预留槽 → pg_stat_activity 分组画像 | 连接泄漏 vs 池太小 vs 内存公式 | §2 |
| 锁等待/死锁（40P01 / 业务卡住 / DDL 挂起） | pg_blocking_pids 找根源 + wait_event_type='Lock' 分类 | ACCESS EXCLUSIVE 排队 / 行锁死锁 / advisory 泄漏 | §3 |
| vacuum 跟不上 / XID 回卷（库拒绝写入） | `max(age(datfrozenxid))` + pg_stat_progress_vacuum 的 started_by | 长事务 / prepared xact / 复制槽 xmin / autovacuum 评分 | §4 |
| WAL 堆积 / 磁盘满（53100、errno 28） | df -h + pg_replication_slots 的 wal_status | 槽 lost > 归档失败 > wal_keep_size | §5 |
| 复制延迟 / 复制中断（standby 报 WAL removed） | pg_stat_replication 四级 LSN 阶差 + wal_receiver.status | 网络段 / 主库生成段 / 备库回放段 / 冲突取消段 | §6 |
| 慢查询 / 计划回归 | pg_stat_statements top + wait_event | IO 等待 vs 锁等待 vs CPU；19 计划工具 | §7 |
| 起不来 / 崩溃 / 疑似损坏（PANIC、checksum mismatch） | 日志最后 100 行定位恢复阶段 | crash recovery / data_sync_retry / pg_amcheck | §8 |

第一动作三件套：

```sql
-- 1. 连接画像（02 篇 §4.2 巡检工具箱回链）
SELECT count(*), state FROM pg_stat_activity WHERE pid<>pg_backend_pid() GROUP BY state;
-- 2. 阻塞链
SELECT pid, wait_event_type, wait_event, pg_blocking_pids(pid), left(query,80)
FROM pg_stat_activity WHERE cardinality(pg_blocking_pids(pid))>0 OR wait_event_type='Lock';
-- 3. error log 最后 100 行
```

## 2. 连接耗尽：预留槽救生索

定因路径：

1. 报错签名：`FATAL: sorry, too many clients already`（SQLSTATE **53300**）
2. **超级用户仍能进**：普通槽用满后还剩 `superuser_reserved_connections`=3（默认）+ `reserved_connections`=0（16+，pg_use_reserved_connections 角色槽）两层预留——**3 个预留槽是最后的救生索**，02 篇阈值表连接 95% 告警就是为了保住它
3. pg_stat_activity 画像：`idle` 大户 = 连接池泄漏；`idle in transaction` 大户 = 应用拿连接不提交（转 §4 vacuum 阻塞）
4. 判断"真满"还是"没池"：>300 并发没上 PgBouncer 本身就是根因（01 篇 §4.3 回链）
5. 应急清理（**绝不杀** walsender、autovacuum worker）：

```sql
SELECT pg_terminate_backend(pid) FROM pg_stat_activity
WHERE state='idle' AND state_change<now()-interval '2 hours';
```

| 参数 | 默认 | 说明 |
|---|---|---|
| max_connections | 100 | 调大直接放大每槽内存，别用调大救火 |
| idle_in_transaction_session_timeout | 0（关） | 建议 ROLE 级 15min~1h |
| idle_session_timeout | 0（关，14+） | |
| statement_timeout / lock_timeout / transaction_timeout | 0 / 0 / 0 | transaction_timeout 17+ |
| authentication_timeout | 1min | 挂起认证连接回收 |

对照 MySQL 04 §17：MySQL 有 admin_port 专用应急接口；PG 靠预留槽。

## 3. 锁等待与死锁：阻塞链与 ACCESS EXCLUSIVE 排队

定因路径：

1. 错误签名：`deadlock detected`（**40P01**）；等锁超时报 **55P03**；语句被杀报 **57014**
2. 阻塞链：`pg_blocking_pids(pid)`（02 篇 §4.2 回链）→ 找返回非空的行，往 roots 迭代；kill 根源：
   `SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE pid IN (SELECT unnest(pg_blocking_pids(<blocked_pid>)));`
3. wait_event 细分定位锁对象：`transactionid`（行锁）/ `tuple`（等行）/ `relation`（表锁）/ `virtualxid`（长事务独占）/ `extend`（扩表）/ `advisory`（应用锁）
4. **DDL 排队根因（最高频）**：DROP TABLE / TRUNCATE / REINDEX / VACUUM FULL / 无 CONCURRENTLY 的 REPACK/REFRESH / 多数 ALTER TABLE 拿 **ACCESS EXCLUSIVE**；与 ACCESS SHARE（普通 SELECT）冲突 → **一条 ALTER 排在长事务后面，之后所有 SELECT 全排队**——锁队列"插队堵死"是 PG 特有现象
5. 死锁 victim：**PG 与 MySQL 不同，InnoDB 回滚 undo 小的一方，PG 的 victim 选择不可预测**（官方 explicit-locking 原文："difficult to predict and should not be relied upon"）
6. 19 新视图 **pg_stat_lock**：按锁类型统计 `waits`/`wait_time`（只计等超 deadlock_timeout 后成功拿到的）+ `fastpath_exceeded`（调大 max_locks_per_transaction 可降）

| 参数 | 默认 | 说明 |
|---|---|---|
| deadlock_timeout | 1s | 死锁检测等待期；log_lock_waits 的触发阈值 |
| max_locks_per_transaction | **128（19 起默认，原 64）** | 升 19 后旧值翻倍才等效（03 篇 §3.4 已记） |
| log_lock_waits | **on（19 起默认，原 off）** | 等超 deadlock_timeout 自动打日志 |

缓解三板斧：DDL 前锁窗（`SET lock_timeout='3s'` + 失败退避重试）；统一多对象加锁顺序（官方防死锁首则）；应用侧对 40P01 安全重试。对照 MySQL 04 §14 的 gap lock 死锁模型：**PG 默认 READ COMMITTED 下不存在 gap 语义**——这是两篇最本质的机制分叉。

## 4. vacuum 与 XID 回卷：三级预警与"谁挡住了 vacuum"

**三级预警链**（19 文档核实）：

| 剩余 XID | 现象 |
|---|---|
| **1 亿** | 日志+客户端 WARNING `must be vacuumed within ... transactions` + `Approximately N% of transaction ID space remains`（**19 起**从 4000 万提前） |
| **300 万** | 拒绝分配新 XID，库只读（已运行事务可继续，VACUUM 仍可跑）；`database is not accepting commands to avoid wraparound data loss` |
| vacuum 绝境 | relfrozenxid 年龄超 `vacuum_failsafe_age`（默认 **16 亿**）→ failsafe 模式：停 cost_delay、跳过索引清理、全速跑（progress 的 mode 列变 `failsafe`） |

**反查"谁卡住了 vacuum"四查**（官方 24.1.5 原文）：

```sql
-- 1. 两阶段提交事务（PG 特有，MySQL 无此物）
SELECT gid, age(transactionid) FROM pg_prepared_xacts ORDER BY 2 DESC LIMIT 5;
-- 2. 长事务（idle in transaction 最常见）
SELECT pid, age(backend_xid), age(backend_xmin), state, left(query,60)
FROM pg_stat_activity WHERE backend_xmin IS NOT NULL ORDER BY 2 DESC;
-- 3. 复制槽 xmin/catalog_xmin（备库离线 + hot_standby_feedback）
SELECT slot_name, active, age(xmin), age(catalog_xmin) FROM pg_replication_slots;
-- 4. 与 autovacuum 抢 SHARE UPDATE EXCLUSIVE 的命令（ANALYZE 等）
```

**19 观测新招**：`pg_stat_progress_vacuum.started_by` 取值 `manual` / `autovacuum` / **`autovacuum_wraparound`**（防回卷清理**不会被锁冲突中断**）；`mode` 列含 `aggressive`/`failsafe`；`delay_time` 列显示 cost delay 累计睡眠（需 track_cost_delay_timing）。19 评分系统 `pg_stat_autovacuum_scores`（XID/MXID/vacuum/insert/analyze 五分量取最大）解释"为什么先 vacuum 那张表"。

**恢复动作的官方禁止项**：**不要 VACUUM FULL**（消耗 XID 且普通用户跑不了）、**不要 VACUUM FREEZE**（超量工作）、不进单用户模式（官方明说旧建议过时且单用户关掉 wraparound 保护）。正确姿势 = 超级用户跑普通 VACUUM，或精准处理：

```bash
vacuumdb --all --min-xid-age=100000000 -j 4    # --min-xid-age 是 18+ 参数
```

autovacuum 关键默认值（19 核实）：`autovacuum_max_workers`=3（18+ 运行时可改）、`vacuum_threshold/scale_factor`=50/0.2、`vacuum_max_threshold`=100M（18+ 绝对上限）、`autovacuum_freeze_max_age`=2 亿（关不掉，autovacuum=off 也强制跑）、`vacuum_failsafe_age`=16 亿、`cost_delay`=2ms / `cost_limit`=200（多 worker 按比例分摊总预算——**19 并行 vacuum 的 leader/worker 共享预算，开了 cost_delay 的库 19 并行 vacuum 变慢**）。

对照 MySQL 04 §15："大事务 KILL 决策"的 PG 对应物不是 KILL，而是"找出挡 xmin 的最老事务 + 精准 FREEZE"；history list length 的对应物是 `age(datfrozenxid)`。

## 5. 空间类：WAL 堆积四查与 REPACK 膨胀回收

定因路径：写入报 `No space left on device`（**53100** / OS errno 28）→ pg_wal 分区满四查（优先级递减，03 篇 §4.1 顺序的判定细节展开）：

1. **复制槽**（第一元凶，02 篇 §3.3 回链）——`pg_replication_slots.wal_status` 四态判定：

| wal_status | 含义 | 动作 |
|---|---|---|
| `reserved` | max_wal_size 内 | 正常 |
| `extended` | 超了但还在保 | 观察备库 |
| `unreserved` | `max_slot_wal_keep_size` 触顶，下次 checkpoint 开始删 | 抢救备库 |
| `lost` | **所需 WAL 已删，槽不可用** | 只能重做备库 + 删槽收尸 |

`safe_wal_size` 列 = 还能写多少字节槽不丢；`invalidation_reason` 直接给答案（`wal_removed` / `rows_removed` / `wal_level_insufficient` / `idle_timeout`——18+ idle_replication_slot_timeout 触发）

2. **归档失败**：pg_stat_archiver failed_count / last_failed_wal（02 篇 §4.1 回链）——archive_command 失败会无限重试堆积（01 篇 §4.2 回链）
3. **wal_keep_size**：静态保底
4. WAL summarization 开启时旧段保留（19）

紧急止血：已归档段用 `pg_archivecleanup`（可独立运行或作 archive_cleanup_command）——**绝不 rm**。预防三参数：`max_slot_wal_keep_size`（默认 **-1 无限**，设硬上限）+ `idle_replication_slot_timeout`（默认 **0 关**，18+，checkpoint 时才检查）+ 归档分区独立。

**表膨胀回收（19 REPACK）**：取代 VACUUM FULL——默认拿 ACCESS EXCLUSIVE；`REPACK ... CONCURRENTLY` 仅交换文件瞬间持锁；进度看 pg_stat_progress_repack（19 新视图）；**REPACK 期间需约等于表大小的额外磁盘空间**。临时文件失控：pg_stat_database.temp_files/temp_bytes + `temp_file_limit`（默认 -1 无限，按 role 设）。

WAL/checkpoint 基线（01 篇 §4.2 回链，本篇只列排障用的）：`max_wal_size`=1GB（**软上限**）、`checkpoint_timeout`=5min、`checkpoint_warning`=30s（间隔短于它 → 日志建议调大 max_wal_size）、`wal_compression`=off（on 自动选 zstd→lz4→pglz）。

## 6. 复制延迟与中断：LSN 阶差与决策树

**延迟定位**（pg_stat_replication 四级 LSN 阶差，02 篇 §3.1 回链）：

```
sent_lsn → write_lsn   网络段
write_lsn → flush_lsn  备库 IO 段
flush_lsn → replay_lsn 备库回放段（单线程回放大事务是长尾）
```

**lag 三列的语义坑（官方 Note 核实）**：`write_lag/flush_lag/replay_lag` **追平且无 WAL 活动时显示的是最近一次测量值，短暂后变 NULL——不是 0**；监控端要决定把 NULL 当丢失数据 / 0 / 延续旧值。对照 MySQL 04 §11 的 SBM 三坑：这是 PG 侧的结构性坑。

备库侧：pg_stat_wal_receiver.status 六态（`starting/connecting/streaming/waiting/restarting/stopping`，`connecting` 为 **19 新增**）——卡在 connecting = pg_hba/网络/密码问题。

**备库查询被取消（高频）**：报错 `canceling statement due to conflict with recovery` → 按 pg_stat_database_conflicts 分桶（confl_snapshot 最常见）→ 解法：`hot_standby_feedback=on`（默认 off，代价主库膨胀）或调大 `max_standby_streaming_delay`（默认 30s，-1 无限）；19 新参数 **log_recovery_conflict_waits**（默认 off）是定因利器。

**复制中断决策树**（对照 MySQL 的 1236，PG 语义完全不同——**没有"跳过事务"**）：

```
备库报 "requested WAL segment has already been removed"
├─ 槽 wal_status=lost / invalidation_reason=wal_removed → WAL 已删不可回放
│   ├─ 该备库还值得要 → pg_rewind（若分叉）或直接 pg_basebackup 重做
│   └─ 临时/废弃备库 → 删槽收尸
├─ 主库 wal_keep_size 不足 → 补 wal_keep_size 或重建槽
└─ 归档可用 → 备库 restore_command 从归档追（streaming + 归档双源）
```

pg_rewind 前提：`wal_log_hints=on` 或 checksums（02 篇 §3.4 runbook 回链）；**中途失败数据目录可能不可恢复，官方建议直接新备份**。19 新参数 `wal_sender_shutdown_timeout`（默认 -1 无限）——主库关闭时等所有 WAL 复制完。同步复制卡写：法定备库全失联 → 主库 commit 挂起，`ANY n` 法定数缓解（02 篇 §3.2 回链）。

| 参数 | 默认 |
|---|---|
| max_wal_senders / max_replication_slots | 10 / 10 |
| wal_sender_timeout / wal_receiver_timeout | 60s / 60s |
| wal_receiver_status_interval | 10s |
| max_standby_streaming_delay | 30s |
| hot_standby_feedback | off |
| wal_sender_shutdown_timeout（19 新） | -1 |

## 7. 慢查询与计划回归：wait_event 三分类

定因路径：

1. pg_stat_statements 定位 top（02 篇 §4.3 回链）；**19 新**：generic/custom plan 计数列——**计划抖动的直接定位**
2. wait_event 把"慢"分三类：
   - `IO`：真 IO 瓶颈 → pg_stat_io 按对象/上下文下钻（track_io_timing 默认 off 要开）
   - `LWLock`：WALInsert / WALWrite / WalSync——**复制与提交吞吐问题的特征**
   - `Buffer`（**19 改名**：BufferPin→BufferCleanup、BufferContent 拆成 BufferShared/BufferShareExclusive/BufferExclusive——**长游标持 pin 导致的 checkpoint 等待从这看**；老监控看板要更新）
3. EXPLAIN 深挖：18+ ANALYZE 默认带 BUFFERS；19 新 `EXPLAIN (ANALYZE, IO)` 显示异步 IO 活动（配合 AIO，01 篇 §4.7 回链）；auto_explain 抓偶发
4. 计划回归三件套（升级后场景，03 篇 §4.7 回链）：统计缺失 → `vacuumdb --analyze-in-stages`；19 JIT 默认关 → 分析库手动开；**19 pg_plan_advice/pg_stash_advice 固定好计划**（query_id 维度）
5. 临时文件激增 = work_mem 不够：temp_bytes + log_temp_files=0（01 篇回链）；hash 上限 = work_mem × hash_mem_multiplier(2.0)

## 8. 崩溃、恢复与数据损坏

定因路径：

1. **后端崩溃自动重启**：`restart_after_crash`=on（默认）——单 backend 崩溃整实例重启，客户端报 `server closed the connection unexpectedly`（08006）+ `terminating connection because of crash of another server process`
2. **fsync 失败直接 PANIC**：`data_sync_retry`=off（默认），刷盘失败即崩溃——**"磁盘满后 PG 拒写甚至崩溃"的机制根源**（MySQL 对应 innodb 拒写不崩，对照 MySQL 04 §16）
3. pg_ctl stop 三模式：fast（默认，回滚断连）/ smart（等客户端）/ **immediate（等同崩溃，下次启动 crash recovery）**——"起不来"先问是不是有人 immediate 或 OOM（03 篇 §4.5 signal 9 回链）
4. crash recovery 卡住判定：日志 `Starting crash recovery` → redo 阶段；**checkpoint 越多恢复越慢**（checkpoint_timeout/max_wal_size 取舍）；recovery_prefetch=try（默认）加速回放
5. **checksum 类**：`page ... checksum mismatch`（**XX001** / **XX002**）→ `pg_amcheck --heapallindexed --parent-check` 在线查 → `pg_checksums --check` 离线全库（**必须干净关闭**）；`zero_damaged_pages` 只应急（03 篇 §4.8 回链）
6. 备份链故障：pg_basebackup 默认 `--checkpoint=spread`（开头看起来 idle 是正常，`-c fast` 换速）；pg_verifybackup 四阶段校验；增量链合并 pg_combinebackup（旧→新顺序）

## 9. 19 排障雷达：升级后监控体系要改的 10 处

（03 篇 §3.4 升级 checklist 的监控视角补充，均已核实）

1. wraparound 警告阈值 4000 万 → **1 亿**（客户端+日志双通道）
2. `max_locks_per_transaction` 默认 64 → **128**（旧配置数值等效性减半）
3. JIT 默认**关**
4. `io_workers` 删除 → io_min_workers/io_max_workers 等（**旧配置残留 = 启动报错**）
5. 并行 vacuum 共享 cost-delay 预算 → 开了 cost_delay 的库 19 并行 vacuum 变慢
6. `log_lock_waits` 默认 on；analyze 日志用新 `log_autoanalyze_min_duration`
7. 新视图：pg_stat_lock / pg_stat_recovery / pg_stat_progress_repack / pg_stat_autovacuum_scores
8. pg_stat_progress_vacuum 新列 started_by + mode(failsafe) + delay_time
9. wait event 改名：BUFFERPIN→BUFFER、BufferContent 三拆（**老看板更新**）
10. 老版本 pg_dump 含转义 dump **导不进 19**（standard_conforming_strings 强制 on）——恢复类故障新坑；pg_stat_wal 新增 wal_fpi_bytes（FPI 量，checkpoint 频率的直接证据）

## 10. 实战案例

### 案例 1：备库离线一个周末，周一主库 pg_wal 满

- **现象**：主库写入报 `No space left on device`，pg_wal 分区 100%
- **定位**：pg_replication_slots 中该备库槽 `wal_status=lost`、`invalidation_reason=wal_removed`、restart_lsn 落后 300GB；已归档段占了大头
- **处置**：确认备库不可救 → `pg_drop_replication_slot` 收尸 → 备库 pg_basebackup 重做（带 `-C -S` 槽）；事后 `max_slot_wal_keep_size` 设硬上限 + `idle_replication_slot_timeout=12h` + 槽保留告警（02 篇阈值表回链）
- **教训**：槽是 PG 的"隐性 binlog 保留"，**离线备库的 WAL 债务记在主库头上**——对照 MySQL：从库离线只欠 relay，主库 binlog 过期即断流，两者债务方向相反

### 案例 2：上线新功能后每天固定时段全站 SELECT 卡死

- **现象**：某表上普通查询集体挂起，`SELECT` 也被阻塞
- **定位**：pg_blocking_pids 追到根源是一条长事务后跟的 `ALTER TABLE ... ADD COLUMN`（ACCESS EXCLUSIVE）——锁队列把后续所有 ACCESS SHARE 全堵住；log_lock_waits（19 默认 on）每秒一条 `still waiting for AccessExclusiveLock`
- **处置**：pg_terminate_backend 根源 ALTER → 队列瞬间放行；应用侧 DDL 全部套 `SET lock_timeout='3s'` + 失败退避
- **教训**：PG 锁队列是"插队堵死"模型，一个 ALTER 能堵住整张表的读

### 案例 3：XID 年龄告警 5 亿，autovacuum "在跑"但年龄继续涨

- **现象**：02 篇阈值表 XID 严重告警；pg_stat_activity 看到 autovacuum 在跑但 age(datfrozenxid) 不降
- **定位**：`pg_stat_progress_vacuum.started_by=autovacuum` 但被反复锁冲突中断（高峰期 ANALYZE 抢 SHARE UPDATE EXCLUSIVE）；另一库有 `age(backend_xmin)=9 天` 的 idle in transaction 长事务挡 xmin horizon；还有两个遗留两阶段事务
- **处置**：先杀长事务 / 补 commit prepared → `pg_stat_autovacuum_scores` 确认优先级 → 低峰 `vacuumdb --all --min-xid-age=300000000 -j 4` 精准冻结
- **教训**：autovacuum "在跑"≠"跑得完"；19 的 started_by/mode/delay_time 三列让"vacuum 为什么没用"第一次可观测

### 案例 4：升级 19 后实例起不来：unrecognized configuration parameter "io_workers"

- **现象**：pg_upgrade 后启动失败，报 `unrecognized configuration parameter "io_workers"`
- **定位**：18 的 io_workers 参数在 19 已删除，旧 postgresql.conf 残留
- **处置**：删除该行，替换为 19 的 io_min_workers/io_max_workers/io_worker_idle_timeout/io_worker_launch_interval（01 篇 §4.7 回链）→ `EXPLAIN (ANALYZE, IO)` 验证 AIO 生效
- **教训**：把"升级后起不来"的前三错（io_workers 残留 / max_locks 等效性减半 / 老 dump 导不进）固化为升级前 grep 检查

## 11. 排查速查卡

| 症状 | 第一动作 | 本篇章节 |
|---|---|---|
| FATAL 53300 | 预留槽进 + pg_stat_activity 画像 | §2 |
| SELECT 也被阻塞 | pg_blocking_pids 阻塞链 | §3 |
| 库拒绝写入 / XID 告警 | 四查挡 vacuum 的元凶 | §4 |
| pg_wal 分区满 | 槽 wal_status 四态判定 | §5 |
| 备库延迟 | LSN 阶差四段定位 | §6 |
| 备库报 WAL removed | 中断决策树 | §6 |
| 慢查询 | wait_event 三分类 | §7 |
| 实例起不来 | 日志恢复阶段 + stop 模式追问 | §8 |
| checksum mismatch | pg_amcheck 在线 / pg_checksums 离线 | §8 |

告警阈值数值全在 02 篇 §4.1 阈值表（连接 80%/95%、延迟 100MB/1GB、XID 5 亿/10 亿、槽保留 10GB/50GB），本篇只放跳转不重抄。

**巡检清单**（呼应 02 篇 §4.2 工具箱）：

```
□ 预留槽畅通验证（应急演练每月一次）
□ DDL 均带 lock_timeout 且走迁移窗口
□ idle_in_transaction_session_timeout 按 ROLE 设
□ max_slot_wal_keep_size 硬上限 + idle_replication_slot_timeout
□ 槽 wal_status / safe_wal_size 进监控
□ track_io_timing + pg_stat_io 采集
□ log_lock_waits（19 默认 on）日志采集
□ age(datfrozenxid) 告警（02 篇阈值）+ vacuumdb --min-xid-age 例行
□ 升级 19 前 grep：io_workers / max_locks / md5 认证 / 老 dump
□ pg_amcheck 纳入例行巡检
```

## 附录：参考链接

| 主题 | URL（前缀 postgresql.org/docs/19/） |
|---|---|
| 锁与死锁 | explicit-locking.html · runtime-config-locks.html |
| vacuum 与回卷 | routine-vacuuming.html（§24.1.5 四查）· runtime-config-vacuum.html |
| WAL 配置 | wal-configuration.html · runtime-config-wal.html |
| 复制槽视图 | view-pg-replication-slots.html |
| 流复制监控 | warm-standby.html（§26.2.5.2）· hot-standby.html（§26.4.2） |
| 进度视图 | progress-reporting.html |
| 等待事件 | monitoring-stats.html |
| 工具 | app-pgctl.html · app-pgamcheck.html · app-pgchecksums.html · app-pgrewind.html · app-pgbasebackup.html · app-pgverifybackup.html · app-pgcombinebackup.html · app-vacuumdb.html · pgarchivecleanup.html |
| 错误码 | errcodes-appendix.html |

**需查证清单**：`autovacuum_vacuum_insert_scale_factor` 默认 0.2 与 `vacuum_freeze_table_age` 默认 1.5 亿（与 01 篇及长期文档一致，19 单页未复核）；`autovacuum_max_parallel_workers` 与 `track_cost_delay_timing` 默认值；`checkpoints are occurring too frequently` 精确措辞；备库取消查询两条报错原文（机制已核实）。

*所有默认值均为 19 官方文档核实值；与 MySQL 04 的机制对照处均已标注来源章节。*
