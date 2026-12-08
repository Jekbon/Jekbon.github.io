---
title: "MySQL 9.7（04）：故障排查实战"
date: 2026-12-08T13:20:00+08:00
draft: false
description: "报错到定因的分流总纲、主从延迟 SBM 三坑与诊断四件套、1062/1032/1236 复制中断决策树、errant transaction、MGR 驱逐与流控、锁等待链与 gap lock 死锁拆解、大事务 KILL 决策、崩溃恢复 force recovery 分级、too many connections 应急、恢复到从库 SOP、四个实战案例。"
tags: ["MySQL", "故障排查", "复制", "InnoDB"]
series: "MySQL 9.7 运维"
---

> 版本基线 MySQL 9.7（2026-12 整理）。本篇承接 01 部署、02 运维（高可用/备份/监控）、03 调优（SQL/容器化）——02 篇 2.7.1 已有主从不一致的完整流程、03 篇 5.8/5.9 已有锁与慢查询基础，本篇不重复流程，专攻"**报错进来怎么查怎么修**"：错误码分流决策树、STATUS 逐字段解读、崩溃恢复、连接风暴、恢复失败排查。凡 9.7 默认值未逐一比对官方文档的参数均标"需查证"。
>
> **本系列**：[01 部署](/posts/mysql-01-deploy/) · [02 高可用、备份与监控](/posts/mysql-02-ops/) · [03 调优、SQL 与容器化](/posts/mysql-03-tuning/) · **04 故障排查实战（本篇）**

---

## 十、排查总纲：从报错到定因

| 报错/告警特征 | 典型现象 | 定位动作 | 本篇章节 |
|---|---|---|---|
| 复制延迟/断连 | SBM 飙升、Replica_SQL_Running=No | SHOW REPLICA STATUS\G + applier_status_by_worker | 十一~十二 |
| MGR 组异常 | 节点 UNREACHABLE/ERROR、写 QPS 突降 | replication_group_members / member_stats | 十三 |
| 锁类 | 业务卡住、Deadlock found、DDL 挂起 | sys.innodb_lock_waits + SHOW ENGINE INNODB STATUS | 十四 |
| 大事务/空间 | 慢且越删越大、No space left、OOM | innodb_trx + df + history list | 十五 |
| 起不来 | 启动卡住/失败 | error log 崩溃恢复段 | 十六 |
| 连接类 | Too many connections、拿不到连接 | processlist + Threads_connected | 十七 |
| 数据丢了 | 误删/误改 | 按恢复决策树（02 篇 2.10.2） | 十八 |

**第一动作三条（30 秒全貌）**：

```sql
SHOW GLOBAL STATUS LIKE 'Threads_connected';
SHOW ENGINE INNODB STATUS\G     -- TRANSACTIONS 段 + SECTIONS 尾部 history list
-- error log 最后 100 行
```

## 十一、复制故障：主从延迟

### 11.1 Seconds_Behind_Source 的三个坑

- **坑 1：空闲即归零，IO 断了也显示 0**。SBM 衡量的是 SQL 回放侧落后 IO 侧的量；IO 线程断开且 relay log 已放完时 SBM 停在 0——"假追平"（03 篇提过一句，这里展开）
- **坑 2：大事务瞬间飙升**。binlog 事件 timestamp 记的是事务**开始**时刻，从库回放一个跑了 40 分钟的大事务时 SBM 从 0 直接跳到 40 分钟+，回放期间冻结在高位，无法观测中间进度
- **坑 3：基础设施盲区**。SBM = 从库时钟 − 事件主库时钟：NTP 漂移让基线整体偏移（负值显示 0）；DNS 反解失败导致 IO 线程反复 Connecting 时 SBM 全程看不见——**它只反映 SQL 线程**

### 11.2 可靠诊断四件套

```sql
SHOW REPLICA STATUS\G     -- IO/SQL 双 Yes？LastError？Retrieved vs Executed Gtid_Set 差值
SELECT * FROM performance_schema.replication_applier_status_by_worker\G
-- 每个 worker 的 LAST_APPLIED_TRANSACTION / END_APPLY_TIMESTAMP：并行回放的真实水位
SELECT * FROM performance_schema.replication_connection_status\G   -- IO 侧细节
SHOW GLOBAL STATUS LIKE 'Replica_heartbeat%';   -- 心跳仍在跳 = 链路活
```

真相判据：主库 `SELECT @@GLOBAL.gtid_executed` 与从库对比，**GTID 差值才是延迟的事实**，SBM 只是参考。

### 11.3 追平手段

- 突发型（大事务/批量 DML 后）：让回放跑完别瞎干预；极端时从库临时 `innodb_flush_log_at_trx_commit=2`、调大 `innodb_io_capacity` 换回放吞吐，追平后改回（**拿崩溃恢复保证换速度，明说**）
- 常态型：并行回放 `replica_parallel_workers=4~8`（03 篇）、大事务拆批（03 篇）、主库写限流
- switchover 前的"计划内追平"：02 篇 2.8 五步

## 十二、复制故障：复制中断

### 12.1 1062（Duplicate entry）决策树

```
├─ 第一步：确认根因（决定修复路线，不能直接跳）
│   ├─ read_only 未开 + 从库被写过 → 数据分叉 → 02 篇 2.7.1 路线 2（回滚私改或重建）
│   ├─ 双主自增未错开 → 停双写，核对 auto_increment_increment/offset（02 篇）
│   └─ 重建从库 GTID 起点错 → 补 gtid_purged 重来（§18）
├─ 第二步：抽查该主键值两边数据，定"谁对"
│   ├─ 主库为准 → 删从库多余行：SET sql_log_bin=0; DELETE ...; START REPLICA;
│   └─ 从库行是业务真写入 → 单向修复不可行 → 重建（clone，02 篇）
└─ 第三步：跳过（仅当该事务可弃，先 mysqlbinlog --include-gtids 审查内容）
    ├─ GTID：STOP REPLICA; SET GTID_NEXT='uuid:N'; BEGIN; COMMIT; SET GTID_NEXT=AUTOMATIC; START REPLICA;
    └─ 位点：STOP REPLICA; SET GLOBAL sql_replica_skip_counter=1; START REPLICA;
        （8.4 由 sql_slave_skip_counter 改名，9.7 名称需查证）
```

### 12.2 1032（Can't find record）决策树

- 根因：从库缺该行（误删/缺口）或结构分叉
- 定位：`mysqlbinlog --base64-output=DECODE-ROWS -vv` 解析出错事件，从前后镜像拿主键与整行（02 篇解码法）
- 主库为准 → 从库补插：`SET sql_log_bin=0; INSERT ...（前镜像构造）; START REPLICA;`
- 行数多/分叉面大 → 不修行，直接重建

### 12.3 1236（binlog 位点丢失）决策树

```
├─ 位点模式 'Could not find first log file name'
│   → 主库 PURGE/文件丢失，位点永久丢 → 只能从备份重搭
├─ GTID 模式 'the source has purged required transactions'
│   ├─ 新从库忘注入 gtid_purged → 补（§18 SOP 第 4 步）
│   ├─ 从库下线超 binlog 保留期 → 必须重建（clone/全备），无捷径
│   └─ 03 篇的坑：SOURCE_RETRY_COUNT 8.4 默认改 10 次（约 10 分钟后放弃）——
│      断连太久再重启复制可能已错过保留期
└─ 预防：binlog 保留期 ≥ 最长从库可容忍下线时间 + 1 天（02 篇公式）
```

### 12.4 errant transaction

```bash
# 从库有而主库没有的 GTID = errant
mysql -h 从库 -e "SELECT GTID_SUBTRACT(@@GLOBAL.gtid_executed, '主库集合') AS errant;"
mysqlbinlog --include-gtids='uuid:N' -vv --base64-output=DECODE-ROWS mysql-bin.000xxx   # 审查内容
# 处置：数据回滚（binlog2sql/MyFlash，02 篇）→ 重建该从库
# MGR 场景：error log 'Transaction ... is not in group' = errant 拦截，节点拒绝加入
```

`gtid_next` 手工注入边界（02 篇一行示例的展开）：一次会话一个 GTID、必须 BEGIN/COMMIT 成对、结束必须 `SET GTID_NEXT=AUTOMATIC`；注入的是"空事务占位"不是数据修复。

## 十三、MGR 故障

```sql
-- member_state：ONLINE/RECOVERING/OFFLINE/ERROR/UNREACHABLE
SELECT * FROM performance_schema.replication_group_members;
-- 单节点积压与流控证据
SELECT MEMBER_ID, COUNT_TRANSACTIONS_IN_QUEUE, COUNT_CONFLICTS_DETECTED
FROM performance_schema.replication_group_member_stats;
SHOW VARIABLES LIKE 'group_replication_flow_control%';
```

**流控触发特征**：主库写 QPS 突降（被限流）+ 某节点 IN_QUEUE 持续高位。处置是**找慢 applier 节点的根因**（磁盘 IO/锁等待/大事务），不是调阈值。

**节点驱逐与 rejoin 决策树**：

```
节点 UNREACHABLE
├─ 等 member_expel_timeout（需查证 9.7 默认）→ 多数派投票驱逐
├─ 网络闪断恢复 → autorejoin_tries 自动 START GROUP_REPLICATION
│   └─ 成功前提：落后事务量小于 clone_threshold（默认不自动 clone，需查证）
├─ 自动 rejoin 失败 → 手动 START GROUP_REPLICATION；仍落后 → clone 补齐或重搭
└─ 驱逐期间剩余节点 < 多数派 → 整组只读（super_read_only 自动开），应用报错是设计行为
```

主库切换：按 `member_weight` → `server_uuid` 选新主；`group_replication_consistency=BEFORE_ON_PRIMARY_FAILOVER`（03 篇已记录）保证新主先追平再放流量。旧主回归自动成 SECONDARY，但**被驱逐过的旧主回归前先查 errant**（§12.4）。

## 十四、InnoDB 锁类故障

### 14.1 锁等待链

```sql
-- 谁堵谁（sys.innodb_lock_waits 即其封装，03 篇基础）
SELECT * FROM performance_schema.data_lock_waits\G
-- 锁模式细节：X / GAP / X,GAP / INSERT_INTENTION；LOCK_DATA 给出锁的具体行或区间
SELECT ENGINE_TRANSACTION_ID, OBJECT_NAME, INDEX_NAME, LOCK_TYPE, LOCK_MODE, LOCK_DATA
FROM performance_schema.data_locks WHERE LOCK_STATUS='WAITING';
-- 止血（sys 视图现成列，拷贝执行）
SELECT sql_kill_blocking_connection FROM sys.innodb_lock_waits;
```

`SHOW ENGINE INNODB STATUS` TRANSACTIONS 段解读要点：

- `TRX HAS BEEN WAITING N SEC FOR THIS LOCK`：等多久、等什么
- `lock_mode X locks gap before rec insert intention waiting`：插入意向锁被 gap 锁阻塞的铁证
- `N lock struct(s), N row lock(s)`：锁扩散程度
- `History list length N`：purge 滞后度（§15.2）
- LATEST DETECTED DEADLOCK：InnoDB 回滚的是 **undo 量小（代价小）的一方**——被回滚的业务未必是"错"的一方，别用业务对错解读死锁结果

### 14.2 gap lock 死锁拆解（RR 级经典）

```sql
-- 表 t 有 name='a'(id=1)、'c'(id=3)，idx_name 二级索引，RR 隔离
-- T1: SELECT * FROM t WHERE name='b' FOR UPDATE;   -- 'b' 不存在 → 锁住 gap (a,c)
-- T2: 同上                                          -- gap 锁之间兼容！T2 也拿到
-- T1: INSERT INTO t VALUES (2,'b');                -- 插入意向锁被 T2 的 gap 阻塞 → 等
-- T2: INSERT INTO t VALUES (2,'b');                -- 被 T1 的 gap 阻塞 → 死锁
```

缓解三板斧：改 RC（减少 gap 锁，需评估 binlog 与业务语义，03 篇）；收窄扫描范围（精确索引=精确锁范围）；改"先 INSERT 占位再处理"的乐观模式。

## 十五、大事务与空间故障

### 15.1 大事务 KILL 决策

```sql
SELECT trx_id, trx_started, trx_mysql_thread_id, trx_rows_modified, trx_query
FROM information_schema.innodb_trx ORDER BY trx_started;
-- purge 滞后度：<1 万正常；>10 万 purge 滞后；>100 万危险（经验值，官方无硬值）
SELECT count AS history_list FROM information_schema.innodb_metrics
WHERE name='trx_rseg_history_len';
```

**KILL 的坑**：`trx_rows_modified` 百万级时 KILL 触发回滚，**回滚时间 ≥ 原执行时间**且期间 history list 继续堆积。决策：分钟级/千行 → KILL；跑了很久 → 能忍让它跑完；拖垮实例（undo 爆盘/复制堆积）→ KILL 接受回滚代价；绝境才 force recovery=3 跳过回滚（§16，实例进只读导出模式）。

### 15.2 空间类

- **undo 膨胀**：8.0+ 独立 undo 表空间，`innodb_undo_log_truncate=ON`（默认值需查证）下长事务一杀 purge 推进即自动收缩
- **ibdata1** 只会缓慢增长且**无法在线收缩**（根治=全备导出→重建 datadir→导入）
- **ibtmp** 重启自动重建；`SELECT * FROM information_schema.INNODB_SESSION_TEMP_TABLESPACES;` 看谁在吃临时空间（8.0.28+，需查证 9.7）；`innodb_temp_data_file_path` 可设上限
- **磁盘满应急顺序**：

```
1. df -h 定位（01 篇分盘结构逐个看）
2. 止血按可释放速度排序：
   ├─ binlog：确认从库已拉走+归档完整后 PURGE BINARY LOGS BEFORE ...（02 篇：绝不 rm）
   ├─ 慢日志/错误日志：先 mv 再 FLUSH LOGS 让句柄重开（顺序反了会丢）
   └─ general log 若误开：SET GLOBAL general_log=OFF + 清文件
3. 绝不能动：undo 文件、ibdata1、在写的 .ibd——直接删 = 库起不来
4. 事后：水位监控（02 篇 <20% 告警）+ binlog 保留期公式（02 篇）
```

## 十六、崩溃恢复与 force recovery

error log 的 redo 阶段识别：`Starting crash recovery` → redo scan/apply 批次行 → `Recovered N pages` → 正常监听。起不来时先看卡在哪阶段（redo 应用慢 = 大 redo + 慢盘，等它跑完 vs 盘坏）。

**innodb_force_recovery 分级边界**（写入时强调：**设了 >0 就当只读用，唯一目标是 mysqldump 抢数据；动之前先把 datadir cp 一份**）：

| 值 | 含义 | 边界 |
|---|---|---|
| 1 | 忽略轻微损坏页 | 首选试探 |
| 2 | 不起后台线程 | — |
| 3 | 不回滚未提交事务 | 超大事务回滚拖死启动时 |
| 4 | 不做 change buffer 合并 | **8.4 起 change buffer 已移除（03 篇），该级语义已变，9.7 行为需查证** |
| 5 | 忽略 undo/系统表空间异常 | 数据可能不一致，只读导出 |
| 6 | 不做 redo 前滚 | 绝对只读，恢复出来的数据可能陈旧 |

## 十七、连接与资源故障

### 17.1 too many connections 应急

```bash
# 第一通道：admin 接口（8.0+，业务连接满时仍可进；my.cnf 需预先配 admin_address）
mysql -h 127.0.0.1 -P 33062 -u root -p     # admin_port 默认值需查证
```

kill 优先级：① Sleep 且 Time 大（连接泄漏）→ `pt-kill --busy-time 600 --match-command Sleep --kill --victims all`；② 长跑慢查询 → `pt-kill --busy-time 60 --kill`；③ **绝不杀** Binlog Dump / Replica 线程 / event scheduler。`KILL QUERY` 只断语句不断连接（优先）。临时 `SET GLOBAL max_connections=2000` 前先按 02 篇内存公式算。治本：连接池大小复核（02 篇铁律：池 ≈ 核数×2+盘数）。

### 17.2 其他连接类

- **super_read_only 误开**：写报 1290。先 `SHOW VARIABLES LIKE '%read_only'` 确认角色，确认是主库后 `SET GLOBAL super_read_only=OFF; SET GLOBAL read_only=OFF;`。预防：切换 SOP 固化校验（02 篇）+ "主库角色与 read_only 不匹配"告警
- **wait_timeout 治理**：`Aborted_clients` 增长快 = 客户端被掐/泄漏；坑：interactive_timeout 只管交互式客户端，连接池走 wait_timeout
- **连接内存**：每连接 ≈ sort+join+read+binlog_cache 之和（02 篇 1~10MB）；8.0.28+ 可 `SET GLOBAL connection_memory_limit='4G'` 单连接限流（9.7 默认值与错误码需查证）
- **半死连接**（应用池超时但 MySQL 侧连接还在）：TCP 层 `ss -tnp | grep 3306` 看 Recv-Q/对端状态 → processlist 的 State 列 → `performance_schema.events_statements_current` 的 `MYSQL_ERRNO/MESSAGE_TEXT` 看该会话最后错误。高频根因：LB/防火墙静默回收空闲 TCP 而 `wait_timeout` > 设备 timeout——**对齐两边**

## 十八、恢复实战

### 18.1 恢复失败分流

| 报错 | 原因 | 修法 |
|---|---|---|
| `SET @@GLOBAL.GTID_PURGED can only be executed when GTID_EXECUTED is empty` | 目标实例已有 GTID 历史 | `RESET BINARY LOGS AND GTIDS`（8.4+ 新语法；旧 RESET MASTER 在 9.7 的存废需查证）后重灌；或 dump 时 `--set-gtid-purged=OFF` |
| Packet too large | 恢复端 max_allowed_packet 小 | 恢复端调大 |
| 1449 Definer 不存在 | dump 含 DEFINER 且目标无该用户 | 排除 DEFINER 或先建用户 |
| 1273 未知 collation | 目标版本旧于 dump 端 | **跨版本恢复永远低→高，反向必炸** |

xtrabackup：prepare 版本必须 ≥ 数据页版本（兼容矩阵需查证）；增量链看 `xtrabackup_checkpoints` 的 to_lsn 逐级衔接，断了从全备重做；**滚动 prepare 链只有最后一次裸 prepare，前面全部 `--apply-log-only`**（02 篇已记录）。

### 18.2 恢复到从库标准 SOP（本篇最有交付感的部分）

```bash
# 0. 停库，datadir 清空（旧的先挪走备份）
# 1. 恢复物理备份
xtrabackup --copy-back --target-dir=/backup/full-... --datadir=/data/mysql/data
chown -R mysql:mysql /data/mysql/data
# 2. 记录 GTID 基线（核心步骤，漏掉必 1236）
cat /backup/full-.../xtrabackup_binlog_info    # 输出: mysql-bin.000123  456  uuid:1-500
# 3. 起库（先不接复制）
# 4. 注入基线
mysql -e "RESET BINARY LOGS AND GTIDS; SET GLOBAL gtid_purged='uuid:1-500';"
# 5. 接入拓扑
mysql -e "CHANGE REPLICATION SOURCE TO SOURCE_HOST='主库',SOURCE_USER='repl',
  SOURCE_AUTO_POSITION=1; START REPLICA;"
# 6. 验证双 Yes + SBM 下降归零（GTID 差集为空才算，§11.2）
# 7. SET GLOBAL super_read_only=ON;（02 篇固化）
```

Clone Plugin 路线（自动对齐 GTID 免注入，02 篇已记录）是"能在线克隆时的首选"，本 SOP 是它的 fallback。

PITR 演练清单承接 02 篇 2.10.2 第 6 步的"每月演练"——失败点速查：binlog 归档缺失 / 时间窗跨文件漏接 / GTID 断档=归档不连续 / `log_timestamps=UTC` 错位（02 篇五坑表第一条）。

## 十九、实战案例

### 案例 1：批量订正后 SBM 从 0 飙到四万秒

- **现象**：跑批结束复制延迟报警 40000s+
- **定位**：innodb_trx 无长事务、applier_status_by_worker 各 worker 均在推进、GTID 差值持续收敛——是回放侧在消化大事务，不是断流
- **处置**：不干预，确认收敛速率后等待追平
- **教训**：大事务是复制延迟第一杀手，批量订正必须拆批（03 篇）；SBM 高位冻结不代表坏了（§11.1 坑 2）

### 案例 2：下单高峰 Deadlock found 风暴

- **现象**：某表高频报 1213
- **定位**：LATEST DETECTED DEADLOCK 显示两个事务 `lock_mode X locks gap before rec insert intention waiting`——双向 gap+插入意向锁互等（§14.2 模型）
- **处置**：补精确索引收窄锁范围 + 应用改乐观插入 + 评估 RC
- **教训**：RR 下对不存在行的 FOR UPDATE 会锁区间，两个"查无此行再插入"并发必死锁

### 案例 3：磁盘满拒写，errno 28

- **现象**：写入报 "OS errno 28 - No space left"，从库先停复制
- **定位**：binlog 分区满（保留期 7 天 × 高写入量超预算）+ ibtmp 数十 G
- **处置**：确认归档完整后 PURGE binlog、夜间窗口重启回收 ibtmp、`innodb_temp_data_file_path` 设上限
- **教训**：分盘规划（01 篇）+ 水位告警（02 篇）+ 临时表空间上限，三者缺一都会在高峰期爆

### 案例 4：重建从库 10 分钟后复制 1236

- **现象**：xtrabackup 恢复的新从库接复制，短暂正常后报 required transactions purged
- **定位**：恢复后未注入 gtid_purged，主库该区间 binlog 已过期
- **处置**：按 §18.2 SOP 第 4 步重做（RESET + SET gtid_purged）
- **教训**：恢复 SOP 里 GTID 注入是必检项；演练（02 篇 2.10.2）就是为了把这些步骤变成肌肉记忆

## 二十、排查命令速查卡

```sql
-- === 复制 ===
SHOW REPLICA STATUS\G
SELECT LAST_ERROR_NUMBER, LAST_ERROR_MESSAGE FROM performance_schema.replication_applier_status_by_worker;
SELECT GTID_SUBTRACT(@@GLOBAL.gtid_executed, '主库集合');   -- errant 排查
STOP REPLICA; SET GTID_NEXT='uuid:N'; BEGIN; COMMIT; SET GTID_NEXT=AUTOMATIC; START REPLICA;

-- === 锁与大事务 ===
SELECT * FROM sys.innodb_lock_waits\G
SELECT trx_id, trx_started, trx_rows_modified, trx_query FROM information_schema.innodb_trx ORDER BY trx_started;
SELECT count AS history_list FROM information_schema.innodb_metrics WHERE name='trx_rseg_history_len';
SHOW ENGINE INNODB STATUS\G

-- === 恢复 ===
-- xtrabackup --copy-back → cat xtrabackup_binlog_info → RESET + SET gtid_purged → CHANGE REPLICATION SOURCE
```

## 官方文档索引（9.7）

| 主题 | 位置 |
|---|---|
| 复制排障 | dev.mysql.com/doc → Replication → Troubleshooting |
| 锁与事务 | InnoDB → Locks / information_schema INNODB_* 表 |
| force recovery | InnoDB → Starting InnoDB from the Command Line |
| GTID | Replication → GTID Concepts / gtids |
| Clone Plugin | InnoDB → Clone Plugin |

*9.7 特有行为存疑处已标"需查证"；本篇为实战复盘整理，阈值与经验值均已注明口径。*
