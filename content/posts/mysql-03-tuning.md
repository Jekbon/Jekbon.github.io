---
title: "MySQL 9.7（03）：调优、SQL 编程与容器化"
date: 2026-12-04T10:00:00+08:00
draft: false
description: "数据调优方法论（四层逐级）、InnoDB 与 SQL 执行引擎原理、索引优化与 SQL 改写、EXPLAIN 诊断、参数调优（8.4 默认值大改）、事务锁 MVCC、慢查询 SOP、sysbench 基准、OS 层调优、大表 DDL；自定义函数/存储过程/触发器；安全加固；Docker 与 K8s 容器化部署（Operator/InnoDB Cluster）；命令速查。"
tags: ["MySQL", "性能调优", "SQL", "容器化"]
series: "MySQL 9.7 运维"
---

> 本篇含第 5 章（数据调优）、第 6 章（SQL 编程）、第 7 章（安全）、第 8 章（容器化）、第 9 章（附录）。

## 五、数据调优

### 5.1 方法论：四层逐级往下查

```
架构层（读写分离/分片/缓存/归档）
   ↓ SQL & 索引层（80% 的慢问题在这层解决）
      ↓ 参数层（buffer pool / IO / 事务落盘）
         ↓ 硬件/OS 层（CPU/内存/盘/NUMA/文件系统）
```

**先确认慢在哪一层**：`top`/`iostat` 看资源是否打满 → 打满走下层；没打满 → 慢 SQL 走上层。绝大多数「数据库慢」是**缺索引 + 烂 SQL + 连接池缺失**，不是参数。

### 5.2 InnoDB 内部机制速览（调参前先懂原理）

- **Buffer Pool**：数据/索引页缓存，LRU 变体（midpoint insertion：新页进 5/8 处，防全表扫污染；`innodb_old_blocks_time=1000ms` 让短扫页不驻留）。命中率 `1 - Innodb_buffer_pool_reads/Innodb_buffer_pool_read_requests` 应 >99%。
- **Redo Log**：WAL 顺序写，保证崩溃恢复；`innodb_redo_log_capacity`（8.0.30+，替代旧 `innodb_log_file_size`）要覆盖高峰约 1 小时写入，太小→频繁 checkpoint 刷页，太大→恢复慢。
- **Undo**：MVCC 版本链；长事务会把 undo 拖成巨量 + 历史 list 阻塞 purge → 「表越删越大、越删越慢」的常见根因。
- **Doublewrite**：防 partial page write，生产勿关。
- **Change Buffer**：8.4 起默认 `none`（等于关闭）——二级索引写已是 SSD 时代，官方默认放弃它，不用再调。
- **Adaptive Hash Index**：8.4 默认 OFF。高并发点查在确认无争用后可试开，争用（`btr_search_enabled` 等待）反而拖垮，一般保持默认。

### 5.3 SQL 执行引擎原理（一条 SQL 的完整旅程）

> 定位：5.2 讲「数据怎么存」，本节讲「SQL 怎么跑」——懂这两节，5.6 的 EXPLAIN 输出才不是天书。

#### 5.3.1 整体分层：从 SQL 文本到数据页

```
SQL 文本
  │
  ▼
① 连接器        —— TCP 握手、认证（caching_sha2_password）、权限快照（连接建立时确定）
  │
  ▼
② 解析器        —— 词法/语法分析 → 解析树（AST）；语法错在这报（ERROR 1064）
  │
  ▼
③ 预处理器      —— 语义检查：表/列是否存在、* 展开为具体列、权限核对
  │
  ▼
④ 优化器        —— 产出执行计划（5.3.3 详解）；错误计划也在这产生
  │
  ▼
⑤ 执行器        —— 按计划调用存储引擎 API（handler 接口）：open/read_next/write_row...
  │
  ▼
⑥ InnoDB        —— buffer pool 定位页 → 行格式解析 → 加锁/MVCC 判断 → 返回行
```

要点：

- **MySQL 8.0 起 Server 层与 InnoDB 边界更薄**（公用数据字典，InnoDB 承担更多），但「优化器在 Server 层、行操作在引擎层」的分工不变。
- **查询缓存（Query Cache）已在 8.0 整体移除**：表一更新全部缓存失效、命中率极低，官方直接砍掉——8.0+ 已无 `query_cache_size` 参数，老资料里的相关「调优」全部作废。
- 权限快照在**连接建立时**取——连接存续期间 GRANT/REVOKE 不影响既有连接（要生效需重连或 `FLUSH PRIVILEGES` 触发新连接刷新）。
- ②③④ 的解析与优化结果受 **Prepared Statement 缓存** 复用：应用用真预处理（`PREPARE`/驱动端 `useServerPrepStmts`）可省重复解析；但计划缓存按 SQL 文本匹配，**拼字符串传参会让缓存形同虚设**（顺带还是注入风险）。

#### 5.3.2 优化器：它怎么选计划，为什么会选错

优化器基于**成本模型**枚举候选计划、选估算成本最低者。成本主要两块：**IO（页读取数）+ CPU（行比较/排序）**。

**关键输入 1：统计信息**

```sql
-- 采样估算（不扫全表）：innodb_stats_persistent_sample_pages 默认 20 页/表
SELECT * FROM mysql.innodb_table_stats WHERE table_name='orders';   -- 行数/页数估算
-- 重采样：
ANALYZE TABLE orders;
```
- 表越大，20 页采样误差越大 → 预估 rows 偏差 → 计划错误。大表可调 `innodb_stats_persistent_sample_pages`（代价：ANALYZE 变慢）。
- 数据倾斜（状态列 99% 是同一值）时，行数估算完全失真 → **直方图**（5.4 节）让优化器知道真实分布。

**关键输入 2：join 顺序与访问方式**

- N 表 JOIN 有 N! 种顺序，优化器贪心+剪枝搜索；`optimizer_search_depth`（默认 62 附近自动）控制穷举深度，超多表 JOIN 会被截断成贪心（可能次优）。
- 每张表在每种顺序下再选访问方式：全表扫（成本=页数）vs 索引 ref（成本=预估匹配行数×回表随机 IO）——**回表行数一估错，全表扫 vs 走索引的判断就反转**，这就是「明明有索引却走全表扫」的常见根源。

**两个常被误解的机制：**

- **`LIMIT` 影响成本估算**：`LIMIT 10` 让优化器按「只需取 10 行」算成本，倾向选索引规避排序；去掉 LIMIT 后同一 SQL 计划可能完全不同——这不是玄学，是成本模型如实反映了行数。
- **一致性读不加锁，当前读才加锁**（详见 5.8 MVCC）：普通 SELECT 走 MVCC 快照，计划可以随便选；`SELECT ... FOR UPDATE`/`UPDATE` 是当前读，加锁路径决定了锁范围——**同一 SQL 两种读法两个计划、两种性能**。

**干预手段（从软到硬）：**

```sql
-- 1. 影响统计（最优先）
ANALYZE TABLE t;                                    -- 重采样
ANALYZE TABLE t UPDATE HISTOGRAM ON col;            -- 直方图

-- 2. optimizer_switch 微调（会话级试，验证后全局化）
SELECT @@optimizer_switch\G
SET SESSION optimizer_switch='index_condition_pushdown=on,mrr=on,mrr_cost_based=off';

-- 3. Hint 精确控制（8.0 优化器 hint 优先于旧语法）
SELECT /*+ INDEX(t idx_orders_status) NO_ICP(t) */ ... FROM t ...;
SELECT /*+ JOIN_ORDER(t1, t2) MAX_EXECUTION_TIME(3000) */ ...;
-- STRAIGHT_JOIN：固定 join 顺序（老写法仍可用）
-- 4. 计划缓存与语句级兜底
SET SESSION optimizer_trace='enabled=on';           -- 看优化器怎么想的（成本明细）
SELECT ...; SELECT * FROM information_schema.OPTIMIZER_TRACE\G
```

> 原则：**Hint 是止痛药**——数据涨了、结构变了它就失效。先用统计信息/索引把计划「修对」，Hint 只留作兜底并写注释说明原因。

#### 5.3.3 执行器与引擎接口：一条 SELECT 到底发生了什么

```sql
SELECT id, name FROM users WHERE city='sh' AND age>30;
-- 假设联合索引 (city, age)，覆盖不了 name → 需回表
```

执行器驱动 InnoDB 的调用序列（handler 接口）：

```
1. ha_index_first / ha_index_read   —— 定位索引第一个 city='sh' 的位置（B+树根→叶下潜）
2. 循环 ha_index_next：              —— 沿叶子节点链表顺序扫描
     • 读出二级索引记录 (city, age, id)
     • age>30 不满足 → 跳过（若启用 ICP，这一步在引擎层内完成，不回 Server）
     • 满足 → 用 id 回聚簇索引取整行（1 次 B+树查找/行）
     • 满足行上判断 MVCC 可见性 / 加锁（当前读时）
3. 返回 Server 层 → 执行器做 LIMIT/排序/发送客户端
```

**从此流程可推出的性能结论（比背参数有用）：**

- **回表是随机 IO 的主要来源**：扫 10 万个二级索引条目 = 10 万次聚簇索引查找（buffer pool 命中还好，未命中=磁盘随机读）→ 覆盖索引（5.4）收益巨大。
- **B+ 树叶子层是有序链表**：范围扫描（`city BETWEEN`）、`ORDER BY` 走索引就是顺链表走，无需排序；反向扫（`ORDER BY id DESC`）InnoDB 支持链表反向遍历。
- **ICP（索引条件下推）**：把 WHERE 中能下推的条件下沉到引擎层在索引内先过滤，减少回表次数——8.0 默认开，EXPLAIN 里 `Using index condition`。
- **MRR（Multi-Range Read）**：把回表的主键先排序再批量回表，随机 IO → 顺序 IO；`optimizer_switch='mrr=on,mrr_cost_based=off'`，EXPLAIN 里 `Using MRR`。对范围大、回表多的查询收益明显。
- **Batched Key Access（BKA）**：JOIN 时把驱动表的键攒批再查被驱动表（配 MRR），替代逐行嵌套循环。

**写语句的执行差异：**

```
UPDATE/DELETE： 找行（同上）→ 当前读加锁 → 记 undo → 改数据页 → 写 redo buffer → 事务提交时组提交落盘
INSERT：        定位页（按主键）→ 保留空间检查（大行分页）→ 写 undo/redo → 更新二级索引
DDL（8.0+）：    多数走 INSTANT/INPLACE；执行器→引擎的 DDL 协调（含 MDL 元数据锁，见 5.11）
```

- **一个事务的落盘链路**（理解 5.7 参数的前提）：`数据页改动 → undo log（保回滚/MVCC）→ redo log buffer → [提交] redo 刷盘(innodb_flush_log_at_trx_commit) → binlog 写入并刷盘(sync_binlog) → 内部两阶段提交（redo prepare → binlog → redo commit）`。
- **两阶段提交的意义**：redo 与 binlog 之间保证崩溃后两日志一致——否则主从/恢复会分叉。`sync_binlog=1 + trx_commit=1` 最安全（双 1），代价是每事务两次 fsync（组提交可摊薄）。
- **组提交（group commit）**：并发事务的 fsync 合并成一次刷盘，高并发下「双 1」的实际损耗远小于直觉——这是「金融配置也敢开双 1」的底气。

#### 5.3.4 UPDATE 全流程与 redo/binlog 两阶段提交（面试与故障分析都绕不开）

```sql
UPDATE users SET age = 31 WHERE id = 1;
```

**执行链（按时间顺序）：**

```
Server 层
 ① 解析/优化：定位表，id 是主键 → 选聚簇索引单点查（const 级计划）
    （若 WHERE 走二级索引：先索引定位 → 逐行回表取主键，见 5.3.3）
InnoDB 层（引擎被 Server 调用后）
 ② 把 id=1 所在的数据页从磁盘读入 buffer pool（若不在）
 ③ 当前读定位该行并加排他行锁（X lock）；写undo log（存旧值 → 可回滚，供MVCC读旧版本）
 ④ 在 buffer pool 中修改数据页（此时该页成为「脏页」，改的是内存，未落盘）
 ⑤ 写 redo log buffer：「某页某处做了什么物理改动」（顺序写，小而快）
事务提交（COMMIT）
 ⑥ redo log buffer → 刷盘（组提交合并多次fsync）         ← innodb_flush_log_at_trx_commit 控制
 ⑦ Server 层写 binlog（该UPDATE的逻辑/行事件）→ 刷盘      ← sync_binlog 控制
 ⑧ 两阶段提交内部状态：redo=prepare → 写binlog → redo=commit
 ⑨ 返回客户端 OK（此时脏页还没落盘！由后台异步刷）
后台
 ⑩ 脏页随后台线程（page cleaner）按 innodb_io_capacity 节奏慢慢刷回磁盘
 ⑪ binlog/redo 的后台任务：purge 线程清理无用的undo、binlog 到期自动 purge
```

**两阶段提交为什么必须有（故障恢复的正确性根基）：**

- 崩溃恢复时 redo 与 binlog 必须一致，否则「主库有/从库无」或反之，主从分叉。
- 规则：
  - redo 处于 **prepare**、binlog **完整存在** → 提交该事务（binlog 已可能被从库拿走，主库必须认账）；
  - redo **prepare**、binlog **缺失** → 回滚。
- binlog 与 redo 各自用**逻辑/物理**两种格式记录同一事务，二者用内部 XA（两阶段提交）绑死。

**「双 1」与性能的取舍（对应 5.7 参数表）：**

| 配置 | 崩溃后果 | 适用 |
|------|---------|------|
| `trx_commit=1 + sync_binlog=1` | 最多丢一个事务（无） | 金融/订单 |
| `trx_commit=2 + sync_binlog=100` | OS 崩溃可能丢最近 1s/100个事务的事务 | 日志、可容忍业务 |

**组和组：组提交（group commit）**——并发下多个事务的 fsync 合并为一次刷盘，高并发场景「双1」的真实损耗远小于直觉；低并发场景反而每个事务都要独立 fsync（这也是为什么压测低并发「双1」吞吐低）。

#### 5.3.5 一条 SQL 在主从架构里的旅程（把 5.3.3/5.3.4 串到复制）

```
主库：UPDATE → 上面的 ①~⑧ → binlog 事件（ROW 格式记行镜像）
  ↓ dump 线程把 binlog 事件流式发给从库 IO 线程
从库：
  IO 线程    → 收事件写入 relay log（中继日志）
  SQL/worker → 读 relay log 解析事件 → 在从库重放同样的 ②~④（并行回放按库/事务分组）
  ↓
  从库数据页变化 → 从库自己再写一份 binlog（log_replica_updates=ON 时，用于级联/再备份）
```

- ROW 格式的 UPDATE 事件带**前后镜像**（整行旧值+新值）——这就是 2.10 节 binlog 闪回（binlog2sql/MyFlash）能生成反向 SQL 的物理基础。
- 从库回放是「再执行一遍」，也走优化器——**所以主从执行的计划可能不同**（统计信息不同），极少数场景下从库回放反而慢，这是排查复制延迟时容易漏掉的一层。
- `Seconds_Behind_Source` = SQL 线程落后 IO 线程的量（近似），只反映 SQL 回放侧，IO 断连时可能显示 0——复制监控要看 `replication_applier_status_by_worker`（2.11 节监控表，复制断连/错误两行）。

#### 5.3.6 常见执行异常的原理级解释

| 现象 | 引擎层真相 |
|------|-----------|
| `WHERE a=1 ORDER BY b` 用了 filesort | (a,b) 无联合索引，扫出的行在 Server 层重排；加 (a,b) 即顺链表 |
| 索引列加了函数/隐式转换后全表扫 | 转换发生在**行取回之后**（Server 层逐行算），无法用索引定位 B+树起点 |
| `SELECT COUNT(*)` 慢 | InnoDB 无全局行数（MVCC 下每个事务看到的行数不同），只能选一条最小的索引全扫 |
| 大 OFFSET 慢 | `LIMIT 100000,20` = 真读 100020 行再丢前 10 万（Server 层做偏移），非「跳过」 |
| `ORDER BY` 无索引但内存够还落盘 | 排序 buffer 不够装全部结果集 → 文件排序（外部归并），`max_length_for_sort_data` 相关 |
| 同一 SQL 忽快忽慢 | buffer pool 冷热（是否命中）+ 统计信息漂移 + 锁等待，三者居一 |

---

### 5.4 索引优化（收益最大，永远先做）

**原理一句话**：InnoDB 索引是 B+ 树；主键即聚簇索引（叶子=整行），二级索引叶子=索引列+主键，命中后要**回表**；只查索引列就是**覆盖索引**免回表。

**核心原则：**

1. WHERE / JOIN / ORDER BY / GROUP BY 的列要有索引；复合索引**区分度高的在前**。
2. **最左前缀**：`(a,b,c)` 只支持 `a` / `a,b` / `a,b,c`。
3. 索引列上不做函数/运算：`WHERE DATE(t)='2026-01-01'` 失效 → 改范围 `t >= ... AND t < ...`。
4. **隐式类型转换毁索引**：varchar 列 `WHERE phone=13800138000` 不走索引。
5. `LIKE '%x'` 前导通配失效；`LIKE 'x%'` 可走。
6. 大表主键用**递增值**（自增/雪花），别用 UUID——随机写导致页分裂 + buffer pool 命中率低。
7. 剩余列用覆盖索引消除回表；`SELECT *` 是覆盖索引杀手。
8. 低区分度列（性别/状态）单列索引无意义，但可作为复合索引**尾部**参与覆盖。

**8.4/9.x 索引新武器：**

```sql
-- 不可见索引：下线观察再删，零风险回滚
ALTER TABLE t ALTER INDEX idx_a INVISIBLE;   -- 观察一周无影响 → DROP INDEX
-- 函数索引（8.0.13+）
CREATE INDEX idx_email_l ON users ((LOWER(email)));
-- 直方图：帮优化器认识倾斜数据；8.4 支持自动更新
ANALYZE TABLE orders UPDATE HISTOGRAM ON status WITH 16 BUCKETS AUTO UPDATE;
```

**索引体检：**

```sql
SELECT * FROM sys.schema_unused_indexes;      -- 从未被用的索引 → INVISIBLE 观察后删
SELECT * FROM sys.schema_redundant_indexes;   -- 冗余索引
SELECT * FROM sys.statements_with_full_table_scans;  -- 全表扫描语句清单
```

#### 5.4.1 索引失效全场景速查（EXPLAIN type=ALL 的九大来源）

> 原理总纲：B+ 树按「索引列的**原始有序值**」组织。任何让优化器**拿不到有序起点/区间**的操作都会失效——记不住场景就记这一句。

**① 对索引列做函数或运算**

```sql
-- 失效：索引存的是 created_at 原值，DATE(created_at) 无法在树上定位
WHERE DATE(created_at) = '2026-01-01'
-- 有效：把函数挪到常量侧，变成范围
WHERE created_at >= '2026-01-01' AND created_at < '2026-01-02'

WHERE id + 1 = 100      -- 失效（等价于对每行算术） → WHERE id = 99
WHERE age - 5 > 20      -- 失效 → WHERE age > 25
```

**② 隐式类型转换（最隐蔽，线上最高频）**

```sql
-- phone 是 VARCHAR：传入数字，MySQL 把「每行的 phone 列」转成数字逐行比 → 全表扫
WHERE phone = 13812345678        -- 失效
WHERE phone = '13812345678'      -- 有效

-- 反向不失效：int 列传字符串会转常量侧，索引可用（但别依赖，规范是类型对齐）
WHERE user_id = '123'            -- user_id INT：有效（转换在常量上做）
```
规律：**转换发生在列上就失效，发生在常量上就有效**——字符串列传数字必失效，数字列传字符串没事。

**③ 前导模糊匹配**

```sql
WHERE name LIKE '%三'     -- 失效：不知道 B+ 树从哪个字开始
WHERE name LIKE '张%'     -- 有效：前缀确定，可定位起点（叶子链表顺序扫）
WHERE name LIKE '张_三'   -- 有效（%在尾部同理）
-- 必须任意位置搜索 → 全文索引（中文配 ngram）或外部搜索引擎（ES）
```

**④ 违反最左前缀（复合索引）**

```sql
-- 索引 (a, b, c)
WHERE b = 1 AND c = 2          -- 失效：跳过 a，树无从定位
WHERE a = 1 AND c = 2          -- 只用到 a（c 用不上，但不算全失效，key_len 可验证）
WHERE a = 1 AND b > 2 AND c = 3  -- a、b 走索引；c 失效——范围查询(b>)后的列断了
-- 范围列要放复合索引最后：先等值后范围
```

**⑤ OR 两侧未全覆盖**

```sql
-- 索引 (a)，无 b 的索引
WHERE a = 1 OR b = 2      -- 失效：b 那半必须全表扫，整体退化
-- 有效改法：各自走各的索引再合并
WHERE a = 1
UNION ALL
SELECT ... WHERE b = 2;
-- 补充：IN 是 OR 的集合形式，单列 IN 大列表仍走索引
```

**⑥ NOT / != / NOT IN / NOT LIKE**

```sql
WHERE status != 1         -- 通常失效：不等于无法定位单一区间（扫描范围≈全表时优化器自动放弃索引）
WHERE status NOT IN (1,2) -- 同上
-- 改正反向条件或穷举：WHERE status IN (3,4,5)；数据倾斜时优化器可能仍选索引，以 EXPLAIN 实测为准
```

**⑦ 优化器「主动放弃」——不是失效，是估算不划算**

```sql
-- 回表行数太多（预计扫描 > 总行数 ~20-30%）：随机回表 IO > 全表顺序扫
WHERE city = '上海'        -- 上海占 40% 用户 → 优化器选全表扫，EXPLAIN 显示 ALL 但这其实是「正确」的决定
-- 处置：覆盖索引（免回表后大范围扫描反而快）
CREATE INDEX idx_city_cover ON users(city, name, age);   -- 查询列全进索引

-- 表太小：全表扫几个页就完，走索引反而贵（开发库常见，别误判为索引失效）
-- 统计信息过期：ANALYZE TABLE；倾斜列上直方图
```

**⑧ JOIN 关联列字符集/类型/排序规则不一致**

```sql
-- 表A.user_id utf8mb4_general_ci，表B.user_id utf8mb4_0900_ai_ci
ON a.user_id = b.user_id   -- 隐式转换发生在被驱动表列上 → 该侧索引失效
-- 处置：建表规范统一 utf8mb4 + 同一 collation；排查用 SHOW CREATE TABLE 对比
-- varchar 列 join int 列同理（回到②）
```

**⑨ 排序/分组与索引方向不符**

```sql
-- 索引 (a, b)
ORDER BY a ASC, b DESC    -- 8.0 前无法用索引消除 filesort；8.0+ 建降序索引 (a, b DESC) 解决
WHERE a = 1 ORDER BY c    -- c 不在索引里 → Using filesort；把 c 并入索引尾部
GROUP BY 无索引列          -- 同走 Using temporary
```

**失效场景 × 处置对照表：**

| # | 场景 | 失效范围 | 处置 |
|---|------|---------|------|
| ① | 列上函数/运算 | 该列 | 函数移到常量侧 / 函数索引 `(LOWER(email))` |
| ② | 隐式类型转换 | 该列 | 类型对齐；字符串列必传字符串 |
| ③ | 前导 `%` | 该列 | 改前缀匹配 / 全文索引 / ES |
| ④ | 跳过最左列、范围后断列 | 后续列 | 调整索引列序（等值在前范围在后） |
| ⑤ | OR 混有未索引列 | 整条 SQL | UNION ALL 分路 / 补索引 |
| ⑥ | != / NOT IN | 通常整条 | 改写为 IN 正向枚举 |
| ⑦ | 回表占比过大、表太小 | 优化器主动弃用 | 覆盖索引；ANALYZE + 直方图 |
| ⑧ | JOIN 列字符集/collation 不一致 | 被驱动侧 | 建表规范统一；类型对齐 |
| ⑨ | ORDER BY 方向/缺列 | 消除 filesort 失败 | 降序索引 / 排序列入索引尾 |

**验证与排查动作（一次到位）：**

```sql
EXPLAIN SELECT ...;                       -- type=ALL/key=NULL/rows 巨大 即疑点
EXPLAIN ANALYZE SELECT ...;               -- 真实执行验证（5.6）
EXPLAIN FORMAT=TREE SELECT ...;           -- 8.0.18+ 树状看算子与索引使用
-- 复合索引用 key_len 判断「用到第几列」：逐列字节累加与定义对比
-- 排除⑦类「正确弃用」后，再按表逐条排查
```


### 5.5 SQL 改写对照表

| 反模式 | 改法 |
|--------|------|
| `SELECT *` | 按需列 + 覆盖索引 |
| 深分页 `LIMIT 1000000,20` | 游标分页 `WHERE id > 上页末id LIMIT 20`；或延迟关联 `SELECT t.* FROM t JOIN (SELECT id FROM t ORDER BY id LIMIT 100000, 20) AS page ON t.id = page.id`（注意 `IN` 子查询内不允许 `LIMIT`，必须用派生表 JOIN） |
| `NOT IN` / `<>` / 前导 `%` | 改 `LEFT JOIN...IS NULL`、范围、全文索引（中文配 ngram） |
| `OR` 跨列 | `UNION ALL` 各走索引 |
| 相关子查询 | 多数场景改 JOIN（8.0+ 优化器已大幅改进，复杂仍建议改写验证） |
| 逐条 INSERT | 批量 `VALUES(...),(...)`（单批 500~1000 行）；大批量 `LOAD DATA` |
| 大事务/大 DELETE | 拆批（每批 1000~5000 行 + 间隔），防 undo 膨胀 + 主从延迟 |
| `COUNT(*)` 频繁 | 估计值 `information_schema.TABLES.TABLE_ROWS` 或计数表/Redis |
| JOIN 无索引 | 驱动表小表在前，被驱动表 JOIN 列必建索引 |
| 排序无索引 | ORDER BY 列入索引尾部，消除 `Using filesort` |

### 5.6 EXPLAIN 与诊断工具链

```sql
EXPLAIN ANALYZE SELECT ...;   -- 8.0.18+：真实执行 + 各阶段耗时，比传统 EXPLAIN 强
EXPLAIN FORMAT=JSON SELECT ...;  -- 8.4 支持 v2 格式：SET explain_json_format_version=2;
```

EXPLAIN 关注列：

- `type`：`ALL`（全表扫）红灯 → 目标 `const`/`eq_ref`/`ref`/`range`；`index`（全索引扫）也偏慢。
- `key` / `key_len`：命中哪个索引、用了几列（复合索引是否被截断）。
- `rows`：预估扫描行数；`filtered`：过滤比例，二者乘积≈实际处理量。
- `Extra`：`Using filesort`（排序未走索引）、`Using temporary`（临时表）、`Using index`（覆盖，好）、`Using index condition`（ICP，好）、`Using join buffer`（JOIN 无索引）。

**工具链：**

| 工具 | 用途 |
|------|------|
| `pt-query-digest slow.log` | 慢日志聚合 TOP 榜 |
| `sys.statements_with_full_table_scans` / `sys.statements_with_sorting` | 问题语句自动清单 |
| `performance_schema.events_statements_summary_by_digest` | 按 digest 聚合的耗时/行数排行（最权威） |
| `sys.processlist`（8.0.14+） | 替代 SHOW PROCESSLIST，带耗时排序 |
| `sys.innodb_lock_waits` | 锁等待现场 |
| MySQL Shell `\show queries` | 实时活跃 SQL |

### 5.7 参数调优（8.4 默认值大改，务必核对）

**8.4 相对 8.0 的默认值变化（升级后性能行为不同的根源）：**

| 变量 | 8.0 默认 | 8.4 默认 | 含义 |
|------|---------|---------|------|
| `innodb_io_capacity` | 200 | **10000** | 后台刷脏节奏基准；按实际盘能力校准 |
| `innodb_flush_method`(Linux) | fsync | **O_DIRECT** | 避免双缓存，保持 |
| `innodb_adaptive_hash_index` | ON | **OFF** | 自适应哈希关闭 |
| `innodb_change_buffering` | all | **none** | change buffer 停用 |
| `innodb_log_buffer_size` | 16M | **64M** | — |
| `innodb_numa_interleave` | OFF | **ON** | 自动 NUMA 交错 |
| `temptable_max_ram` | 1G | **总内存 3%（1~4G）** | 内存临时表上限 |
| `temptable_use_mmap` / `temptable_max_mmap` | ON / 1G | **OFF / 0** | 临时表不再 mmap 落盘（超限直接 InnoDB 磁盘临时表） |
| `SOURCE_RETRY_COUNT` | 86400 | **10**（60s 间隔） | 复制断连约 10 分钟后放弃，需按网络稳定性复核 |
| `group_replication_consistency` | EVENTUAL | **BEFORE_ON_PRIMARY_FAILOVER** | 切主后新主先追平 |

**分场景参数表：**

| 瓶颈 | 参数 | 建议 |
|------|------|------|
| 内存/缓存 | `innodb_buffer_pool_size` | 专用机 50~80%；在线 `SET GLOBAL` 动态调 |
| 缓存污染（大扫表） | `innodb_old_blocks_time` | 保持 1000ms；防全表扫描驱逐热页 |
| 写入一致 vs 吞吐 | `innodb_flush_log_at_trx_commit` + `sync_binlog` | 金融 `1+1`；日志类 `2+100` |
| 刷脏跟不上写入 | `innodb_io_capacity` / `_max` | 按盘真实 IOPS 设（fio 实测），别抄 10000 |
| Checkpoint 抖动 | `innodb_redo_log_capacity` | 覆盖 1 小时高峰写入，至少 1G，高写入 4~8G |
| 大排序落盘 | `sort_buffer_size`（会话级）、`temptable_max_ram` | 先改 SQL；确需再调；看 `Created_tmp_disk_tables` |
| 连接风暴 | `max_connections`、`thread_cache_size` | 先上连接池；`thread_cache_size=64+` 减线程创建 |
| 复制延迟 | 并行复制 | 从库 `replica_parallel_workers=4~8`（`replica_parallel_type` 9.7 已移除，默认 LOGICAL_CLOCK）+ 主库 writeset（`binlog_transaction_dependency_tracking` 8.4 已移除，自动 writeset） |
| 读放大 | `binlog_row_image` | 写多读少库可 MINIMAL，但需评估恢复/审计影响 |

### 5.8 事务、锁与 MVCC 排障

```sql
-- 锁等待现场（8.0+ 直接查视图）
SELECT * FROM sys.innodb_lock_waits\G
-- 长事务（重点！undo 膨胀与 purge 阻塞的根因）
SELECT trx_id, trx_started, trx_mysql_thread_id, trx_query
FROM information_schema.innodb_trx
WHERE trx_started < NOW() - INTERVAL 60 SECOND;
-- 杀掉：KILL 线程id;
-- 死锁：SHOW ENGINE INNODB STATUS 的 LATEST DETECTED DEADLOCK 段
-- 元数据锁(MDL)等待：performance_schema.metadata_locks（需开 instrument）
```

- 隔离级别默认 `REPEATABLE READ`；读多写少+RC+ROW binlog 可减少间隙锁（需评估业务语义）。
- 死锁高频：检查事务内**加锁顺序不一致**、缺索引导致锁全表扫描行、外键级联锁放大。
- **长事务三大害**：undo 膨胀、purge 滞后、MGR/复制堆积——`innodb_trx` 必须常态化监控。

### 5.9 慢查询排查完整 SOP（从发现到闭环）

#### 第 1 步：确认慢日志在收集（两个必踩的坑）

```sql
SHOW VARIABLES LIKE 'slow_query_log%';
SHOW VARIABLES LIKE 'long_query_time';

-- 动态开启（无需重启）
SET GLOBAL slow_query_log = ON;
SET GLOBAL long_query_time = 1;            -- 排障期可降到 0.5
SET GLOBAL log_timestamps = SYSTEM;        -- ★坑1：8.0 默认 UTC，不设则慢日志时间差 8 小时，对不上业务时间
-- ★坑2：SET GLOBAL 只对新连接生效；连接池里的老连接仍用旧阈值——改完让连接池重建或滚动重启应用
```

#### 第 2 步：聚合分析，按「修复收益」排序

```bash
pt-query-digest /data/mysql/logs/slow.log --limit 20 > slow.report
```

报告解读（三个数字定优先级）：

```
# Rank Query ID    Response time   Calls   R/Call  V/M    Item
#    1 0x3F9A...   820.31 61.2%     4123   0.20    0.01   SELECT orders
```

| 字段 | 含义 | 决策 |
|------|------|------|
| Response time 占比 | 该 SQL 吃掉的总时间占比 | >30% 的优先修，修复收益最大 |
| Calls | 执行次数 | R/Call 小但 Calls 巨大的也要处理——高频累积伤害 |
| R/Call | 单次耗时 | 远超阈值 → 单条本身有问题；贴着阈值 → 高频累积问题 |
| V/M（方差/均值） | 耗时波动 | 大 → 时快时慢（锁等待/统计信息漂移）；小且值大 → 稳定慢（缺索引） |

#### 第 3 步：EXPLAIN ANALYZE 看真实执行

```sql
EXPLAIN ANALYZE SELECT ... \G   -- 真实执行并输出每步 actual time / rows
```

| 现象 | 诊断 | 处置 |
|------|------|------|
| `type=ALL`，rows 巨大 | 缺索引或索引失效 | 按 5.3 建索引；检查函数/隐式转换/前导 `%` |
| 预估 rows 与 `actual rows` 差百倍以上 | 统计信息过期 | `ANALYZE TABLE t;`；倾斜列加直方图（5.4） |
| `Using filesort` / `Using temporary` | 排序/分组没走索引 | 排序列并入索引尾部；或调 sort/临时表参数 |
| 每步 actual time 都小但总耗时长 | 时间花在等待 | 转 5.8：`sys.innodb_lock_waits`、`sys.schema_table_lock_waits`（MDL） |
| `Using index` | 覆盖索引生效 | 保持 |
| JOIN 顺序可疑 | 驱动表选错 | `STRAIGHT_JOIN` 或 `/*+ JOIN_ORDER(t1,t2) */` 固定 |

#### 第 4 步：决策树分流（整个实例慢 vs 单条慢）

```
慢
├─ 整个实例都慢（不是某条 SQL）
│   ├─ iostat 磁盘 util / top CPU 打满 → pt-query-digest 找最耗资源的 SQL → 索引/参数层
│   ├─ vmstat si/so > 0（在 swap）→ buffer pool 配大了或内存被别处吃掉 → 5.11/3.2
│   ├─ Threads_running 持续 > 核数×2 → 并发风暴或慢 SQL 堆积 → 先 KILL 大查询止血
│   └─ 资源都不忙但都慢 → 锁等待（5.8）/ 半同步超时退化 / 复制延迟时在读从库
└─ 只有某类 SQL 慢 → 第 3 步表格对症
```

**正在发生时的现场抓取（不等日志）：**

```sql
SELECT * FROM sys.processlist ORDER BY time DESC LIMIT 20;    -- 8.0.14+，带耗时
SELECT * FROM sys.innodb_lock_waits\G                         -- 行锁现场
SELECT * FROM sys.schema_table_lock_waits;                    -- MDL 现场（DDL 卡住后续全堵）
SELECT trx_mysql_thread_id, trx_started, trx_query
FROM information_schema.innodb_trx ORDER BY trx_started;      -- 长事务
-- 止血：KILL <thread_id>;    批量：pt-kill --busy-time 60 --kill
```

#### 第 5 步：实施修复（按收益顺序，一次只改一个）

1. 补/改索引（5.3）——大表在线加索引选低峰，注意 MDL 阻塞。
2. 改 SQL（5.5）——分页、隐式转换、`SELECT *`、拆大事务。
3. `ANALYZE TABLE` / 直方图——统计信息类问题，秒级见效。
4. 参数（5.7）——最后动，改一个测一轮。

#### 第 6 步：验证闭环

```sql
EXPLAIN ANALYZE <同一SQL>;                            -- 对比 actual time / rows
SELECT * FROM sys.statements_with_full_table_scans;   -- 是否从清单消失
SHOW GLOBAL STATUS LIKE 'Slow_queries';               -- 计数器增速是否归零
```
- 新索引对写入有代价——用 sysbench（5.10）或真实流量回归写场景，确认没按下葫芦浮起瓢。

#### 第 7 步：防复发

- 上线前 SQL 审核：EXPLAIN 必检 `type`/`rows`；大表禁裸 `UPDATE/DELETE`（必须带索引条件，先 SELECT 确认影响行数）。
- 慢日志常态开启（阈值 1s），pt-query-digest 定时报告推送值班群。
- `sys.schema_unused_indexes` 月度清理；`ANALYZE TABLE` 排入定期变更窗口。

### 5.10 基准测试（改参数前后必须压测对比）

```bash
# sysbench 标准三件套
sysbench oltp_read_only   --tables=16 --table-size=1000000 --threads=32 prepare
sysbench oltp_read_write  --tables=16 --table-size=1000000 --threads=32 --time=300 run
sysbench oltp_write_only  --tables=16 --table-size=1000000 --threads=32 --time=300 run
```

压测要点：数据量要超过 buffer pool 才真实；对比指标 TPS、P99 延迟（不只是均值）；改一个参数测一轮，别一次改一堆。

### 5.11 OS 层调优

```bash
# /etc/sysctl.conf
vm.swappiness = 1                  # 数据库机几乎禁 swap（有 NUMA 交错后风险已低）
vm.overcommit_memory = 1
net.core.somaxconn = 65535
net.ipv4.tcp_max_syn_backlog = 8192

# 文件句柄（mysqld 进程）
ulimit -n 65535                    # systemd 用 LimitNOFILE

# 大页：InnoDB 支持大页减少 TLB miss（可选）
# 透明大页 THP：建议关闭（madvise 或 never），防内存延迟抖动
cat /sys/kernel/mm/transparent_hugepage/enabled   # 应为 madvise/never

# IO 调度：NVMe 用 none/mq-deadline；SSD 用 mq-deadline
# 文件系统：xfs/ext4 均可，挂载 noatime
```

### 5.12 大表变更与 DDL

- 在线 DDL：多数 ADD INDEX/ADD COLUMN 走 INSTANT/INPLACE，仍锁元数据（MDL）——高峰期执行会阻塞全表。
- 大表（>千万行或 >10G）变更用 **gh-ost / pt-online-schema-change**：影子表+触发器/流式 copy，可控速可中止。
- 空间回收：`DELETE` 不还盘，碎片大时 `OPTIMIZE TABLE`（会锁表拷贝）或 gh-ost 重建。
- 分区表：时间序列表按 `RANGE COLUMNS(created_at)` 月分区，归档=`DROP PARTITION`（秒级，替代百万行 DELETE）。

---

## 六、SQL 编程：自定义函数、存储过程与触发器

> 运维视角定位：**业务逻辑能放应用层就放应用层**——函数/过程分散在数据库里会加剧版本迁移（如 8.0→9.7 升级时需逐个回归）与性能排查难度（慢在函数里 EXPLAIN 看不到）。但做**报表计算、数据订正、批量生成**等贴近数据的逻辑，SQL 编程仍是利器。MySQL 9.x 还新增了 **JavaScript 存储程序**（见[系列 01 第 1.2 节](/posts/mysql-01-deploy/)），复杂逻辑又多一个选项。

### 6.1 自定义函数（CREATE FUNCTION）

#### 6.1.1 基础语法与第一个函数

```sql
DELIMITER $$          -- 函数体内有分号，先换语句结束符

CREATE FUNCTION f_circle_area(radius DOUBLE)
RETURNS DOUBLE        -- ① 必须声明返回值类型（与 RETURNS 的 S 对应，BEGIN 前不能写 return）
DETERMINISTIC         -- ② 告诉优化器：同输入必同输出（影响 binlog/复制安全性判定）
READS SQL DATA        -- ③ 声明数据访问特征（见下表）
COMMENT '计算圆面积'   -- ④ 元数据注释
BEGIN
    RETURN PI() * radius * radius;
END$$

DELIMITER ;           -- 恢复结束符
```

```sql
SELECT f_circle_area(2.5);                    -- 调用
SHOW CREATE FUNCTION f_circle_area\G          -- 查看定义
DROP FUNCTION IF EXISTS f_circle_area;
```

#### 6.1.2 三大特征声明（复制安全与 binlog 的关键）

函数体在**主库执行**，但 binlog 里只记结果；如果函数含随机性（NOW/UUID/RAND），从库重放会不一致。所以必须声明特征：

| 子句 | 含义 | 何时用 |
|------|------|--------|
| `DETERMINISTIC` | 同输入恒同输出 | 纯计算类（上例） |
| `NOT DETERMINISTIC` | 可能不同（默认） | 用了 NOW()/RAND()/UUID 等 |
| `NO SQL` | 函数体内不执行 SQL | 纯计算 |
| `READS SQL DATA` | 只读数据（SELECT） | 查表做计算 |
| `MODIFIES SQL DATA` | 修改数据（INSERT/UPDATE） | 函数内做写操作（少见，通常该用存储过程） |

**binlog_format=STATEMENT 时**：非 DETERMINISTIC 函数会导致主从数据不一致，被直接拒绝执行（`log_bin_trust_function_creators` 相关报错）。**ROW 格式下没有这个限制**（复制的是行变更本身）——这就是 2.3 节强制 `binlog_format=ROW` 的又一个理由。仍建议如实声明：它帮优化器做更好的计划。

#### 6.1.3 语法要素速览

```sql
DELIMITER $$
CREATE FUNCTION f_order_level(p_amount DECIMAL(12,2))
RETURNS VARCHAR(10)
DETERMINISTIC
BEGIN
    -- 声明变量（必须全部在函数体最前部，DECLARE 之间不能夹语句）
    DECLARE level VARCHAR(10) DEFAULT 'normal';
    DECLARE bonus DECIMAL(10,2) DEFAULT 0.0;

    -- 条件
    IF p_amount >= 100000 THEN SET level = 'vip';
    ELSEIF p_amount >= 10000 THEN SET level = 'gold';
    ELSE SET level = 'normal';
    END IF;

    -- CASE（两种写法）
    CASE
        WHEN p_amount >= 100000 THEN SET bonus = p_amount * 0.05;
        WHEN p_amount >= 10000  THEN SET bonus = p_amount * 0.02;
        ELSE SET bonus = 0;
    END CASE;

    -- 循环（三种）
    SET @i = 1;
    loop_name: LOOP                      -- LOOP + LEAVE = while(true)+break
        IF @i > 3 THEN LEAVE loop_name; END IF;
        SET @i = @i + 1;
    END LOOP loop_name;

    WHILE @i > 0 DO                      -- 前置判断
        SET @i = @i - 1;
    END WHILE;

    REPEAT                               -- 后置判断（do-while）
        SET @i = @i + 1;
    UNTIL @i >= 3 END REPEAT;

    -- 异常处理：错误码 → 自定义消息
    DECLARE EXIT HANDLER FOR 1146        -- table doesn't exist
        BEGIN SET level = 'ERR_NO_TABLE'; END;
    DECLARE CONTINUE HANDLER FOR SQLSTATE '23000'  -- 主键冲突等约束错误：继续执行
        SET @dup = 1;

    -- 动态检查 + 显式抛错（SIGNAL）
    IF p_amount IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'amount 不能为空';
    END IF;

    RETURN CONCAT(level, '-', bonus);
END$$
DELIMITER ;
```

**要点与坑：**
- `DECLARE` 必须全部集中在 BEGIN 后最前面，且按 变量 → 游标 → HANDLER 顺序声明。
- `@var` 是**会话级用户变量**（跨函数/连接存活），`var` 是局部变量——混用是函数逻辑 Bug 高发区；多用户并发下用 `@var` 传递状态会互相踩。
- 函数内**不能返回结果集**（SELECT 出表直接报错）——需要结果集用存储过程或直接写查询。
- 函数内可以嵌套调用其他函数；递归由 `max_sp_recursion_depth`（默认 0=禁止）控制。

#### 6.1.4 游标：逐行处理的标准套路

```sql
DELIMITER $$
CREATE FUNCTION f_active_user_count(p_dept INT)
RETURNS INT
READS SQL DATA
BEGIN
    DECLARE done INT DEFAULT 0;
    DECLARE v_id INT;
    DECLARE v_cnt INT DEFAULT 0;
    -- ① 声明游标（在普通变量之后）
    DECLARE cur CURSOR FOR SELECT id FROM users WHERE dept_id = p_dept AND status='active';
    -- ② 声明结束标记（HANDLER 必须在游标之后）——NOT FOUND 时置 done=1
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET done = 1;

    OPEN cur;
    read_loop: LOOP
        FETCH cur INTO v_id;
        IF done = 1 THEN LEAVE read_loop; END IF;
        -- 逐行业务判断（此处简化为计数）
        SET v_cnt = v_cnt + 1;
    END LOOP;
    CLOSE cur;
    RETURN v_cnt;
END$$
DELIMITER ;
```

> 游标逐行 = 逐次引擎调用，性能远差于集合操作。**能用一条 SQL（JOIN/窗口函数/聚合）解决的，永远不要写游标**；只在逻辑必须逐行且数据量可控（千行级）时用。

#### 6.1.5 实用示例：三合一

```sql
-- ① 纯计算（DETERMINISTIC + NO SQL，性能最好）
CREATE FUNCTION f_order_no(p_seq BIGINT) RETURNS CHAR(20)
DETERMINISTIC NO SQL
BEGIN
    RETURN CONCAT('ORD', DATE_FORMAT(NOW(), '%Y%m%d'), LPAD(p_seq, 8, '0'));
END$$
-- 注：用了 NOW() 却声明 DETERMINISTIC 有复制风险，STATEMENT 格式下不可；ROW 格式可行但语义上不算严谨，
--     生产建议把日期作为参数传入：f_order_no(p_date DATE, p_seq BIGINT)

-- ② 查表计算（READS SQL DATA）
CREATE FUNCTION f_user_level(p_user_id INT) RETURNS VARCHAR(10)
READS SQL DATA
BEGIN
    DECLARE v_total DECIMAL(12,2);
    SELECT COALESCE(SUM(amount),0) INTO v_total FROM orders WHERE user_id = p_user_id AND status='paid';
    IF v_total >= 100000 THEN RETURN 'vip'; END IF;
    IF v_total >= 10000  THEN RETURN 'gold'; END IF;
    RETURN 'normal';
END$$

-- ③ 递归/分层（如组织架构名称拼接；需 SET max_sp_recursion_depth=10）
CREATE FUNCTION f_dept_path(p_dept_id INT) RETURNS VARCHAR(500)
READS SQL DATA
BEGIN
    DECLARE v_name VARCHAR(100); DECLARE v_pid INT;
    SELECT dept_name, parent_id INTO v_name, v_pid FROM dept WHERE dept_id = p_dept_id;
    IF v_pid IS NULL OR v_pid = 0 THEN
        RETURN v_name;
    ELSE
        RETURN CONCAT(f_dept_path(v_pid), '/', v_name);
    END IF;
END$$
DELIMITER ;
```

#### 6.1.6 MySQL 9.x：JavaScript 存储程序（新选择）

9.1+ 通过 MLE 组件可用 JS 写函数，正则/JSON/数学运算比 SQL 方言顺手得多：

```sql
INSTALL COMPONENT 'file://component_mle';

CREATE FUNCTION f_mask_phone(p VARCHAR(20)) RETURNS VARCHAR(20)
LANGUAGE JAVASCRIPT AS $$
  return p.replace(/(\d{3})\d{4}(\d{4})/, '$1****$2');
$$;

SELECT f_mask_phone('13812345678');   -- 138****5678
```

> 与 SQL 函数相比：MLE 组件有独立性能开销（进程间通信），适合逻辑复杂但调用不频繁的场景；高频路径仍用 SQL 函数。

### 6.2 存储过程（CREATE PROCEDURE）——与函数的差异

| 维度 | 函数 FUNCTION | 过程 PROCEDURE |
|------|--------------|----------------|
| 调用 | `SELECT f(...)`，可嵌入 SQL 表达式 | `CALL p(...)` 独立语句 |
| 返回 | 必须单值（RETURNS） | 无限制：OUT/INOUT 参数、多结果集 |
| 场景 | 计算列、约束性转换 | 批处理、多步事务、数据订正 |

```sql
DELIMITER $$
CREATE PROCEDURE sp_archive_orders(IN p_days INT, OUT p_archived INT)
MODIFIES SQL DATA
BEGIN
    DECLARE v_cnt INT DEFAULT 0;
    START TRANSACTION;
      INSERT INTO orders_archive SELECT * FROM orders
        WHERE created_at < NOW() - INTERVAL p_days DAY
        LIMIT 10000;                          -- 分批，防大事务（见 5.5）
      SET v_cnt = ROW_COUNT();
      DELETE FROM orders WHERE created_at < NOW() - INTERVAL p_days DAY
        LIMIT 10000;
    COMMIT;                                    -- 生产中两步应在同一事务并核对行数一致
    SET p_archived = v_cnt;
END$$
DELIMITER ;

CALL sp_archive_orders(365, @n); SELECT @n;
```

- OUT/INOUT：`SET p_archived = ...` 即回传；调用后 `SELECT @变量` 取值（见上）。
- 过程内结果集：`SELECT ... ` 直接输出（客户端会收到多结果集）。
- 运维注意：过程/函数体存于 `mysql.proc`（8.0 后在数据字典）——**升级大版本后用 `mysqlcheck --all-databases --check-upgrade` 验证**；`SHOW PROCEDURE STATUS WHERE Db='db名'` 清点存量。

### 6.3 触发器（TRIGGER）——最后一道防线，别滥用

```sql
CREATE TRIGGER trg_orders_before_update
BEFORE UPDATE ON orders
FOR EACH ROW
BEGIN
    -- NEW.col / OLD.col 引用新旧行
    IF OLD.status <> NEW.status AND NEW.status = 'paid' AND NEW.paid_at IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'paid 必须带 paid_at';
    END IF;
    SET NEW.updated_at = NOW(6);
END
```

- 时机：BEFORE/AFTER × INSERT/UPDATE/DELETE，共 6 种；同一表同事件可多个（按创建顺序执行，8.0 支持 `FOLLOWS/PRECEDES` 指定顺序）。
- **三大代价**：① 每行执行，批量 UPDATE 时放大耗时；② 对复制和 binlog 透明（ROW 下从库同样触发，逻辑重复执行）；③ 故障排查不透明（EXPLAIN 看不见它）。
- 适用边界：数据完整性兜底（强制约束）、审计字段维护。**能用 CHECK 约束（8.0.16+ 生效）/生成列/应用层解决的，不用触发器。**

### 6.4 运维管控清单（SQL 编程对象）

```sql
-- 清点与源码管理
SELECT ROUTINE_NAME, ROUTINE_TYPE, DETERMINISTIC, SQL_DATA_ACCESS
FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = 'appdb';
SHOW TRIGGERS FROM appdb;
-- 定义以文本形式导出入 Git（mysqldump --routines --triggers --no-data）
mysqldump -uroot -p --no-data --routines --triggers appdb > appdb_routines.sql

-- 权限：CREATE ROUTINE / ALTER ROUTINE / EXECUTE；默认创建者自动有 EXECUTE
-- 安全：definer 机制——函数/过程以创建者权限执行（SQL SECURITY DEFINER），
--       收紧：生产业务函数用 SQL SECURITY INVOKER 或专用低权限 definer 账号
-- 性能排查：函数内的 SQL 不进 performance_schema 的语句摘要的独立条目
--           （合并进调用语句），慢日志可见但 EXPLAIN 不可见——复杂函数性能问题需日志+压测定位
```

---

## 七、安全加固

| 项 | 措施 |
|----|------|
| 认证 | 全部 `caching_sha2_password`（8.4 默认禁 native）；禁匿名用户；root 仅 localhost |
| 传输加密 | 开 TLS（自签或 Let's Encrypt），业务账号 `REQUIRE SSL` |
| 权限 | 角色化最小权限；禁 `%` 通配（8.4 已弃用）；生产禁 DDL 账号直连 |
| 密码策略 | `component_validate_password`：长度+复杂度+轮换 |
| 网络 | 防火墙仅放应用网段；不暴露公网；绑定内网 IP |
| 审计 | 企业版 audit plugin 或社区版 general log 按需；binlog 本身是完整操作审计源 |
| 注入面 | 应用层预编译语句；DB 层 `local_infile=OFF`、`secure_file_priv` 限定目录 |
| 备份安全 | 备份文件加密存储（xtrabackup --encrypt 或落盘后加密），备份账号仅 BACKUP 权限 |

---

## 八、容器化部署：Docker 与 Kubernetes

> 定位：容器跑 MySQL 的**收益**是环境一致、编排自动化（调度/自愈/扩缩容）；**代价**是存储与 IO 受限于容器层、状态管理更复杂。**核心原则：数据（PV）必须独立于容器生命周期；配置与密码用 ConfigMap/Secret；有状态拓扑交给 Operator 而不是手搓 StatefulSet。**

### 8.1 Docker 单机部署（开发/测试/小规模自用）

#### 基础部署

```bash
docker run -d \
  --name mysql97 \
  --restart unless-stopped \
  -p 3306:3306 \
  -e MYSQL_ROOT_PASSWORD='强密码' \
  -e MYSQL_DATABASE=appdb \
  -e MYSQL_USER=app -e MYSQL_PASSWORD='app密码' \
  -v /data/mysql97/data:/var/lib/mysql \
  -v /data/mysql97/conf:/etc/mysql/conf.d \
  -v /data/mysql97/logs:/logs \
  mysql:9.7.1
```

- **数据目录挂载是铁律**：不挂 `-v /data/mysql97/data:/var/lib/mysql`，容器一删数据全无。宿主机路径属主需为 `999:999`（容器内 mysql 用户的 uid），否则初始化失败。
- 镜像标签**必须钉版本**（`mysql:9.7.1` 而非 `mysql:latest`）——升级 = 起新容器挂同一数据卷，回滚同理。
- 首次初始化慢（初始化数据目录），别在此时探活失败就重启容器，会把 init 中断搞脏。

#### 生产级容器配置（override 文件）

`/data/mysql97/conf/my.cnf`（挂进 `/etc/mysql/conf.d/`）：

```ini
[mysqld]
# 与裸机 2.3 节模板相同的内存/事务/binlog 配置全部适用，此处只列容器特有
innodb_buffer_pool_size = 2G        # ★ 按容器限额设，不是宿主机总内存！
innodb_redo_log_capacity = 1G
max_connections = 500

# 容器健康检查专用小号（防 SHOW 误判）
[client]
```

```bash
# 健康检查（docker 级）
docker run ... --health-cmd='mysqladmin ping -h127.0.0.1 -uroot -p"$MYSQL_ROOT_PASSWORD"'
# 注意 mysqladmin ping 在服务 shutdown 过程中也可能返回存活，精细探活用：
--health-cmd='mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "SELECT 1"'
```

**资源限制与内存对齐（容器最常见的坑）：**

```bash
docker run -m 4g --cpus=4 ...    # 容器限额 4G
```

- **`-m 4g` 不等于 mysqld 知道自己只有 4G**：早期版本 mysqld 读宿主机 cgroup 可能拿不准，buffer pool 必须按容器限额手动设（如上 2G ≈ 50%），否则 OOMKilled。
- OOMKill 排查：`docker inspect mysql97 | grep -i oom`；`docker logs` 看是否被 SIGKILL。
- cgroup v2 下建议同时核对 `docker exec mysql97 cat /sys/fs/cgroup/memory.max` 与实际限额一致。

### 8.2 Kubernetes 部署选型

| 方案 | 适用 | 复杂度 | 说明 |
|------|------|--------|------|
| **MySQL Operator for K8s**（官方） | 生产 HA | 低 | InnoDBCluster CR 一键拉起 3 节点组复制 + Router + 备份 + 自动升级 |
| 手搓 StatefulSet | 单实例/自研平台 | 高 | 自己处理主从配置、failover、脑裂——除非有平台团队，不推荐 |
| Helm chart（社区 bitnami 等） | 快速起步 | 中 | 主从复制型，灵活但 HA 语义要自己确认 |
| K8s 外部（VM）+ Operator 不适用时 | 特殊合规/性能要求 | — | DB 上不上容器永远是「一致性 vs 性能/管控」的权衡，别为容器化而容器化 |

**官方 Operator 现状（2026-12 核实）：**
- 已切换**单版本模型**：最新 `26.10.0.1-2.3.2`（2026-11-25）一个 Operator 可管理 8.4 / 9.7 / 26.7 的 InnoDBCluster（9.x 系列 Operator 已 discontinued，最后版 9.7.0-2.2.8）。
- 架构：Operator（Deployment）+ `InnoDBCluster` CR → 自动生成 **StatefulSet**（每 Pod 含 mysql + sidecar 双容器）+ **MySQL Router Deployment** + Services（`{name}` 经 Router 的主入口 / `{name}-instances` 直连各实例）。
- my.cnf 不改 Operator 生成的 ConfigMap（会被覆盖），改用 CR 的 `spec.tunedConf` 走 Manifest Changes。

#### Operator 快速部署

```bash
# 1. 安装 Operator（Helm）
helm install mysql-operator oci://registry-1.docker.io/mysql/mysql-operator \
  --namespace mysql-operator --create-namespace \
  --set operator.imagePullSecrets[0].name=my-registry-key   # 私有仓库按需

# 2. 声明一个 InnoDB Cluster（3 实例 + Router）
cat <<'EOF' | kubectl apply -f -
apiVersion: mysql.oracle.com/v2
kind: InnoDBCluster
metadata:
  name: mycluster
  namespace: app
spec:
  instances: 3                      # 组复制最少 3（多数派）
  router:
    instances: 2                    # Router 2 副本做入口
  version: 9.7.1                    # 钉版本
  image: container-registry.oracle.com/mysql/community-server:9.7.1
  # 核心调优从这里进（不要手改 ConfigMap）：
  tunedConf:
    innodb_buffer_pool_size: "6G"   # ★ 按 Pod resources.limits.memory 的 50-70% 折算
    innodb_redo_log_capacity: "2G"
    max_connections: "1000"
    binlog_expire_logs_seconds: "604800"
  datadirVolumeClaimTemplate:
    storageClassName: local-path    # 生产用 SSD 类 StorageClass
    accessModes: [ "ReadWriteOnce" ]
    resources:
      requests:
        storage: 200Gi
  backupProfiles: []                # 见下「备份」
EOF

# 3. 观察 & 连接
kubectl get innodbcluster mycluster -n app -w      # ONLINE 即就绪
kubectl get pods -n app -l app.kubernetes.io/instance=mycluster
# 应用连接入口（经 Router，读写自动路由）：
#   mycluster-app.app.svc.cluster.local:6446   ← 读写（Primary）
#   mycluster-app.app.svc.cluster.local:6447   ← 只读（多 Secondary 均摊）
kubectl port-forward svc/mycluster-instances 3306 -n app   # 运维直连某实例
```

#### Operator 模式的备份与升级

```yaml
# 备份：定义 profile + 按需触发（支持定时）
apiVersion: mysql.oracle.com/v2
kind: ClusterBackup          # 立即执行一次
metadata: { name: mybackup, namespace: app }
spec:
  clusterName: mycluster
  profile:
    dumpInstance:
      storage:
        ociObjectStorage: ...   # 或 s3/minio
```
- 备份走 MySQL Shell `dumpInstance`（逻辑并行导出），落地对象存储（MinIO/S3 兼容即可，本地 10.0.0.58 的 MinIO 可直接对接）。
- **升级 = 改 CR 的 `spec.version`**，Operator 自动滚动：先 Secondary 后 Primary，自动维护多数派，无需手工 SOP（对比 2.12 的裸机 SOP）。

### 8.3 K8s 环境特有调优清单

| 层面 | 事项 | 要点 |
|------|------|------|
| 存储 | StorageClass 必须是 **SSD/NVMe + 支持扩展** | networkfs/NFS 类存储跑 OLTP 会很痛；`allowVolumeExpansion: true` 备扩容 |
| 存储 | 每实例独立 PV（StatefulSet volumeClaimTemplates 自动） | 禁止多实例共享 PV；local PV 性能最好但绑定节点，需配 PDB + 反亲和 |
| 调度 | `podAntiAffinity`（跨节点/跨可用区分散 3 实例） | 3 副本挤在同一节点的 HA 是自欺 |
| 资源 | requests=limits（Guaranteed QoS） | Burstable 下节点压力大会被优先驱逐；buffer pool 按 **limits 的 50~70%** 折算 |
| 资源 | 监控 `container_memory_working_set_bytes` vs mysqld 实际 | OOMKilled 最常见根因：buffer pool 按宿主机内存设的 |
| 探活 | readiness（业务流量）/ liveness（重启判定）分开 | liveness 用 `SELECT 1` 轻查询；**禁止用重查询做 liveness**，慢一拍就重启循环 |
| 安全 | Secret 存 root/应用密码；`caching_sha2_password`；NetworkPolicy 限源 | 只允许应用 namespace 访问 3306/6446/6447 |
| 网络 | Router 走 headless/ClusterIP 按需；跨可用区延迟影响组复制 | 组复制对网络延迟敏感（事务认证），跨区部署优先选 Region 内低延迟区 |
| 运维 | PDB（PodDisruptionBudget）`maxUnavailable: 1` | 保证节点维护滚动时组复制不出多数派故障 |
| 监控 | mysqld-exporter sidecar 或独立部署 | 指标同 2.11；叠加 K8s 层（PV 剩余、Pod 重启次数、OOM 事件） |
| 日志 | error/slow log 输出 stdout 或挂 PV | stdout 走采集器（Loki/ELK）；slow.log 建议挂 PV 供 pt-query-digest |
| GTID | Operator 自动管理，禁止手动 `RESET MASTER` | 会破坏 Operator 的复制拓扑管理 |

### 8.4 容器化决策速查

```
要容器化吗？
├─ 开发/CI/演示           → Docker 单容器，怎么方便怎么来
├─ 小规模生产（单实例可接受）→ K8s StatefulSet 单副本 或 Operator instances=1（无 HA）
├─ 生产 HA                → Operator InnoDBCluster instances=3 + Router + PDB + 反亲和
└─ 超大库/极端性能/特殊合规 → 留在 VM/裸机，容器化不是必答题
    （理由：大 buffer pool 需求 × K8s 调度粒度、NUMA 控制、本地 NVMe 直通、内核参数定制空间）
```

---

## 九、附录：命令速查与参考

### 日常运维速查

```sql
-- 实时状态
SHOW GLOBAL STATUS LIKE 'Threads_%';
SHOW ENGINE INNODB STATUS\G
-- TOP 消耗 SQL（按总耗时）
SELECT DIGEST_TEXT, COUNT_STAR, SUM_TIMER_WAIT/1e12 AS total_s,
       AVG_TIMER_WAIT/1e9 AS avg_ms, SUM_ROWS_EXAMINED
FROM performance_schema.events_statements_summary_by_digest
ORDER BY SUM_TIMER_WAIT DESC LIMIT 10;
-- 未用索引 / 冗余索引 / 全表扫描清单
SELECT * FROM sys.schema_unused_indexes;
SELECT * FROM sys.schema_redundant_indexes;
SELECT * FROM sys.statements_with_full_table_scans;
-- 表大小排行
SELECT table_schema, table_name,
       ROUND((data_length+index_length)/1024/1024) AS size_mb, table_rows
FROM information_schema.tables
WHERE table_schema NOT IN ('mysql','sys','performance_schema','information_schema')
ORDER BY data_length+index_length DESC LIMIT 20;
```

### 复制运维速查

```sql
SHOW REPLICA STATUS\G
SELECT * FROM performance_schema.replication_applier_status_by_worker;  -- 并行回放细节
STOP REPLICA; START REPLICA;
CHANGE REPLICATION SOURCE TO SOURCE_HOST=..., SOURCE_AUTO_POSITION=1;
```

### 参考

- 下载页：https://dev.mysql.com/downloads/mysql/
- 8.4 Manual（What Is New）：https://dev.mysql.com/doc/refman/8.4/en/mysql-nutshell.html
- 9.7 Manual（What Is New）：https://dev.mysql.com/doc/refman/9.7/en/mysql-nutshell.html
- 支持平台：https://www.mysql.com/support/supportedplatforms/database.html
- 生命周期：https://endoflife.date/mysql
- Percona 工具包：https://www.percona.com/software/database-tools/percona-toolkit
- MySQL Operator for K8s 手册：https://dev.mysql.com/doc/mysql-operator/en/
- MySQL Operator Release Notes（单版本模型说明）：https://dev.mysql.com/doc/relnotes/mysql-operator/en/
- MySQL Docker 官方镜像：https://hub.docker.com/_/mysql
