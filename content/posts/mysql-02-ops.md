---
title: "MySQL 9.7（02）：高可用、备份与监控"
date: 2026-12-04T09:00:00+08:00
draft: false
description: "高可用架构对比（MGR/主从/Cluster）、主备/主从/主主模式与复制中断处理、读写分离三方案与一致性处理、分库分表中间件选型、备份恢复与 PITR 完整流程（xtrabackup/binlog 闪回/制度化）、监控告警（exporter/阈值/告警规则）、升级 SOP、资源容量估算、九类使用场景资源对照。"
tags: ["MySQL", "高可用", "备份恢复", "监控"]
series: "MySQL 9.7 运维"
---

> 本篇承接 [01 篇](/posts/mysql-01-deploy/)第 2 章后半（2.6~2.12），另含第 3 章（资源估算）、第 4 章（场景对照）。

### 2.6 高可用架构（详细对比）

| 方案 | 一致性 | 故障切换 | 跨地域 | 适用 | 成本/复杂度 |
|------|--------|---------|--------|------|------------|
| 异步复制 + Orchestrator/MHA | 最终一致 | 外部工具秒级~分钟 | 可级联 | 读扩展+容灾，老牌 | 中 |
| 半同步复制 | 准同步 | 同上 | 可级联 | 不容忍丢事务 | 中（性能有损耗） |
| **InnoDB ReplicaSet** | 异步 | Shell 自动切换 | 不支持 | 1主N从轻量 HA | 低 |
| **InnoDB Cluster (MGR)** | 多数派强一致 | 自动（10s 级） | 不支持 | 核心库强一致 | 中高（≥3 节点） |
| **InnoDB ClusterSet** | 主 Cluster 强一致 + 异步 | 自动 | 支持 | 异地容灾 | 高 |
| 分片中间件（Vitess/ShardingSphere） | 各分片独立 | 各自 HA | 可 | 数据量超单机 | 高 |

**半同步复制配置示例：**

```sql
-- 主库
INSTALL PLUGIN rpl_semi_sync_master SONAME 'semisync_master.so';  -- 8.0.26+ 也可用组件
SET GLOBAL rpl_semi_sync_master_enabled = ON;
SET GLOBAL rpl_semi_sync_master_timeout = 3000;   -- 3s 退化为异步，防主库被拖死

-- 从库
INSTALL PLUGIN rpl_semi_sync_slave SONAME 'semisync_slave.so';
SET GLOBAL rpl_semi_sync_slave_enabled = ON;
```

**异步复制搭建（GTID 模式，8.4 新语法）：**

```sql
-- 从库执行
CHANGE REPLICATION SOURCE TO
  SOURCE_HOST='10.0.0.11', SOURCE_PORT=3306,
  SOURCE_USER='repl', SOURCE_PASSWORD='repl密码',
  SOURCE_AUTO_POSITION=1, SOURCE_RETRY_COUNT=10, SOURCE_CONNECT_RETRY=60
  /* 8.4+ 可加 GTID 标签: ASSIGN_GTIDS_TO_ANONYMOUS_TRANSACTIONS='UUID:tag' */;
START REPLICA;
SHOW REPLICA STATUS\G   -- 看 Replica_IO_Running / Replica_SQL_Running / Seconds_Behind_Source
```

**运维铁律：**
- MGR/InnoDB Cluster 至少 3 节点（多数派）；Router 部署在应用侧就近。
- 复制延迟监控不能只看 `Seconds_Behind_Source`（IO 正常 SQL 堵时可能失真），配合 `performance_schema.replication_applier_status_by_worker`。
- 主从切换后务必 `STOP REPLICA; RESET REPLICA ALL;` 清理旧拓扑再指向新主。

### 2.7 主备 / 主从 / 主主架构模式

**概念区分（常被混用，先分清再选型）：**

| 模式 | 拓扑 | 从/备库用途 | 适用 |
|------|------|------------|------|
| **主备**（热备） | 1 主 + 1 备，备库**不承载业务流量** | 仅做故障接管 + 备份源 | 中小规模、写多读少，要高可用不要读扩展 |
| **主从**（读写分离的基础） | 1 主 + N 从 | 承载读流量 + 备份 + 统计 | 读多写少（互联网典型读写 8:2） |
| **主主**（双主） | 2 主互为主从 | 一写一待命（VIP 漂移），少数双活 | 常配 Keepalived；**双活写入冲突风险大，慎用** |
| 级联复制 | 主 → 中继从 → 叶子从 | 中继从分担主库复制压力 | 一主带不动几十个从时 |

**配置差异关键点：**

```sql
-- 备库/从库一律强制只读（防误写导致数据分叉；切换时再关）
SET GLOBAL read_only = ON;
SET GLOBAL super_read_only = ON;   -- 连 SUPER/root 权限也拦住

-- 双主模式必须错开自增 ID，防主键冲突
# my.cnf 两台分别配：
auto_increment_increment = 2
auto_increment_offset    = 1      # A 库产生 1,3,5...
auto_increment_offset    = 2      # B 库产生 2,4,6...
```

- 主备/主从都开 `log_replica_updates = ON`（级联与 PITR 都依赖）。
- **双主不建议双活写**：同一行两边同时改 = 写冲突，GTID 模式下直接断复制；「一写一备 + VIP 漂移」才是稳妥用法。
- 主备接管判定：Keepalived 探测 MySQL 端口 + `SELECT 1`；或交给 Orchestrator 自动拓扑切换。
- 主备 ≠ 备份：备库的 DROP TABLE 一样会同步执行——**备份仍要独立做**（见 2.10）。

#### 2.7.1 主从数据不一致：发现 → 定位 → 修复 → 预防

> 原则：**先止血（防扩大）再修复；修复永远从「数据最全的节点」单向覆盖，绝不双向同步。**

**第 0 步：先止血（发现不一致的第一动作）**

```sql
-- 1. 立即确认从库没被误写（最常见的分叉根源）
SHOW VARIABLES LIKE 'read_only';          -- 两项都应 ON
SHOW VARIABLES LIKE 'super_read_only';
-- 2. 若从库可写：立刻置只读，防止不一致面继续扩大
SET GLOBAL super_read_only = ON;
-- 3. 双主场景：确认错开的自增配置；双活双写是多数不一致的根，先停一侧写
-- 4. 记录当前 GTID 差异快照（后续修复的依据）
SHOW MASTER STATUS;                       -- 主库 Executed_Gtid_Set
SHOW REPLICA STATUS\G                     -- 从库 Executed_Gtid_Set / Retrieved_Gtid_Set
```

**第 1 步：定位差异（从轻到重三级工具）**

| 级别 | 工具 | 粒度 | 耗时 | 适用 |
|------|------|------|------|------|
| ① GTID 对账 | `SHOW REPLICA STATUS` 对比 GTID 集 | 事务级 | 秒 | 复制报错/断流时快速判断缺口 |
| ② pt-table-checksum | 主库跑，校验和随复制流到从库比对 | 行块级 | 分钟~小时（不停服） | 常态化巡检，定位到**哪张表** |
| ③ pt-table-sync / COUNT 对拍 | 疑似表逐行/抽样核对 | 行级 | 慢 | 定位**哪些行** |

```bash
# pt-table-checksum：主库执行，注意 --replicate 库要排除在业务 binlog 过滤外
pt-table-checksum \
  --host=主库 --databases=appdb \
  --replicate=percona.checksums \
  --chunk-size=1000 --max-lag=5 --max-load='Threads_running=50'
# 输出 TS ERRORS DIFFS ROWS CHUNKS SKIPPED TABLE
# DIFFS>0 的表即不一致；ERRORS 列有值先看连接/权限问题

# 行级定位：对 DIFFS>0 的表跑
pt-table-sync --print --replicate=percona.checksums \
  h=主库,D=appdb,t=orders h=从库     # --print 先看将执行的 SQL，不直接写
```

**第 2 步：判断类别（决定修复路线）**

```
不一致原因归类
├─ A. 复制中断/跳事务（从库缺一批 GTID）
│     现象：SHOW REPLICA STATUS 的 Last_SQL_Error；Executed_Gtid_Set 有缺口
│     → 路线1：补齐缺口重放（首选，见下）
├─ B. 从库被写入（数据分叉，从库多了主库没有的变更）
│     现象：read_only 未开 + 从库有主库无的 GTID
│     → 路线2：回滚从库私改 + 重搭（见下）
├─ C. 结构性差异（表结构/索引/字符集不一致导致回放报错）
│     现象：Last_SQL_Error 报 unknown column / duplicate entry 等
│     → 路线3：先修结构，再让复制追上
└─ D. 无法解释的静默不一致（历史 bug/手工运维遗留）
      → 路线4：以主为准整体重建或按表重灌
```

**路线1：GTID 缺口补齐（复制中断但两边数据同源）**

```bash
# 定位缺失事务（对比主从 Executed_Gtid_Set）
# 临时实例法（安全，不影响生产复制流）：
#   用 2.10.1 的方法把缺失区间 binlog 在从库重放
mysqlbinlog --include-gtids='uuid:N-M' mysql-bin.00012* | mysql -h 从库 --init-command="SET sql_log_bin=0"
# 或官方跳过错误法（仅当缺失事务可丢弃时用；ROW 格式下比老式跳错安全）
STOP REPLICA;
SET GTID_NEXT='uuid:N'; BEGIN; COMMIT; SET GTID_NEXT=AUTOMATIC;   # 造空事务补位
START REPLICA;
```
> 空事务跳过是「掩盖」，必须先读懂被跳过的是什么事务；跳之前导出该事务内容确认可弃（`mysqlbinlog --include-gtids` 审查，同 2.10.1 第 3 步）。

**路线2：从库私改回滚 + 重新对齐**

```bash
# 1. 找出从库独有的 GTID（主库 Executed 没有的部分）→ 审查内容
# 2. 数据量小：闪回私改事务（binlog2sql/MyFlash，2.10.1 工具），回到与主一致
# 3. 数据量大/不可信：整库重建（路线4），不要手工对拍修补——修补引入的新差异更难查
```

**路线3：结构差异修复**

```sql
-- 修正从库表结构后，若该错误事务已被跳过，同样造空事务补位追平
-- 结构同步基线：主库 SHOW CREATE TABLE 为准，从库对齐（用 pt-online-schema-change 在从库改，避免锁）
```

**路线4：整体重建（终极手段，也最干净）**

```bash
# 三种重建方式按停写窗口选：
# ① Clone Plugin（9.x 推荐）：主库在线把数据克隆给新从库，GTID 自动对齐
INSTALL PLUGIN clone SONAME 'mysql_clone.so';            -- 主从都装
SET GLOBAL clone_valid_donor_list = '主库IP:3306';        -- 从库执行
CLONE INSTANCE FROM 'donor'@'主库IP':3306 IDENTIFIED BY '密码';
# ② XtraBackup 全备 + 恢复 + CHANGE REPLICATION SOURCE（2.10 工具链）
# ③ mysqldump --single-transaction --master-data=2（小库）
```

**第 3 步：修复后验证**

```bash
pt-table-checksum 全量复跑            # DIFFS 必须为 0
SHOW REPLICA STATUS\G                # IO/SQL 双 Yes、延迟 0
# 修复操作全部通过 binlog 可追溯：修复过程记录到变更单，事后审计
```

**第 4 步：预防（让不一致不再发生）**

| 措施 | 落地 |
|------|------|
| 从库只读 | `super_read_only=ON` 写进配置文件（重启不丢）；授权体系里不发给业务账号 SUPER |
| 常态校验 | pt-table-checksum 每周低峰跑一次，DIFFS>0 告警（2.11 监控表已列） |
| 复制过滤谨慎 | `replicate-do-db`/`binlog-ignore-db` 的跨库语句陷阱（STATEMENT 格式下尤其）；能不用就不用 |
| 半同步/组复制 | 对一致性要求高的库直接上半同步（2.6）或 MGR（InnoDB Cluster），从机制上减少异步窗口 |
| 禁手工运维 | 从库禁止直连 DML（连查询账号都单独发）；双主双写业务侧禁止 |
| 升级/切换走 SOP | 2.8 switchover 五步流程 + 2.12 升级先从后主，避免带伤切换 |

**一页速记：**

```
发现（read_only？GTID 对比）→ 止血（置只读/停双写）→ 定位（checksum 到表，--print 到行）
→ 定类（中断/私改/结构/静默）→ 修复（补GTID > 闪回 > 重建，单向覆盖）
→ 验证（checksum 归零）→ 预防（只读固化 + 每周校验 + 半同步/MGR）
```

### 2.8 读写分离实施（三种方案 + 一致性处理）

**方案对比：**

| 方案 | 原理 | 优点 | 缺点 |
|------|------|------|------|
| **MySQL Router**（官方） | bootstrap 拉取拓扑，自动感知主从切换 | 与 ReplicaSet/Cluster 原生集成，零配置感知 | 负载均衡策略较简单 |
| **ProxySQL**（社区主流） | SQL 解析按规则路由 | 细粒度规则、连接复用、在线改配置 | 需自维护配置与监控 |
| **应用层**（ShardingSphere-JDBC / Spring 多数据源） | 驱动内路由 | 无中间件层、延迟最低、部署简单 | 侵入应用、语言绑定 |

**MySQL Router（配合 ReplicaSet/Cluster 一键托管，推荐起步方案）：**

```bash
mysqlrouter --bootstrap root@primary-host:3306 \
  --directory /opt/mysqlrouter --user=mysqlrouter
# 生成的配置核心：
#   端口 6446 = R/W（自动指向 PRIMARY）
#   端口 6447 = R/O（自动均摊到各 SECONDARY/REPLICA）
# 应用只管连这两个端口，主从切换 Router 自动跟随
```

**ProxySQL 路由配置（写组=HG10，读组=HG20）：**

```sql
-- 定义节点
INSERT INTO mysql_servers(hostgroup_id, hostname, port) VALUES
 (10, '10.0.0.11', 3306),   -- 写组：当前主库
 (20, '10.0.0.12', 3306),   -- 读组：从库们
 (20, '10.0.0.13', 3306);

-- 主从自动识别：主库挂了自动把 writer 移到数据最新的从库
INSERT INTO mysql_replication_hostgroups(writer_hostgroup, reader_hostgroup, check_type)
VALUES (10, 20, 'read_only');

-- 路由规则：默认读走从库；写、FOR UPDATE 强制走主库
INSERT INTO mysql_query_rules(rule_id, active, match_digest, destination_hostgroup, apply)
VALUES
 (10, 1, '^SELECT.*FOR UPDATE', 10, 1),
 (20, 1, '^SELECT',             20, 1),
 (30, 1, '.',                   10, 1);   -- 其余全部走写组

LOAD MYSQL SERVERS TO RUNTIME; SAVE MYSQL SERVERS TO DISK;
LOAD MYSQL QUERY RULES TO RUNTIME; SAVE MYSQL QUERY RULES TO DISK;
```

**应用层**：Spring 多数据源 + `AbstractRoutingDataSource`/动态数据源注解，或 ShardingSphere-JDBC 的 `readwrite-splitting` 配置；写方法走 master，读方法切 slave，配合自动感知可跟随切换。

**一致性（读到旧数据）—— 读写分离最大的坑：**

```sql
-- 写后读（read-your-writes）标准做法：GTID 等待
-- 1) 应用写主库后，取当前已执行的 GTID 集：
SELECT @@GLOBAL.gtid_executed;
-- 2) 读从库前先等该 GTID 回放完成（返回 0=已追平；超时则降级读主库）：
SELECT WAIT_FOR_EXECUTED_GTID_SET('3E11FA47-71CA-11E1-9E33-C80AA9429562:1-5', 1);
```

- 关键链路（下单后查订单、支付后查状态）**强制读主**；非关键（列表、搜索、统计）读从。
- 事务内所有语句必须走主库（三种方案都要保证）。
- 会话级特性**不能路由到从库**：临时表、用户变量、`LAST_INSERT_ID()`、`GET_LOCK()`——要么禁用要么标记走主。
- 根子上治理复制延迟：并行回放（`replica_parallel_workers=4~8`）+ 大事务拆小，而不是全靠路由规避。

**计划内主备切换（switchover）标准流程：**

```bash
# 1. 老主库置只读（挡住新写入）
mysql -h 老主 -e "SET GLOBAL super_read_only=ON;"
# 2. 等从库完全追平
mysql -h 从库 -e "SHOW REPLICA STATUS\G"   # Seconds_Behind_Source=0 且 GTID 与主一致
# 3. 从库升主：断开复制
mysql -h 新主 -e "STOP REPLICA; RESET REPLICA ALL; SET GLOBAL super_read_only=OFF;"
# 4. 老主反转为新主的从库
mysql -h 老主 -e "CHANGE REPLICATION SOURCE TO SOURCE_HOST='新主',SOURCE_AUTO_POSITION=1; START REPLICA;"
# 5. 切流量：VIP 漂移 / Router 自动跟随 / ProxySQL writer 组自动更新
```

> 用 InnoDB ReplicaSet 时，`replicaset.setPrimaryInstance()` 一条命令完成上述全部动作——优先用官方工具，别手撸。

**非计划故障切换（failover）要点：**
- 选 **GTID 集最全**的从库提升（对比 `SHOW REPLICA STATUS` 的 `Executed_Gtid_Set` / `Retrieved_Gtid_Set`）。
- 旧主回归前**必须隔离**：置只读、不自动回拓扑，确认数据后要么以从库身份 `RESET REPLICA ALL` 重新加入，要么 clone 重建——直接回拓扑会 GTID 冲突（脑裂写入丢失）。
- Orchestrator / MHA / InnoDB Cluster 的自动选主已内置这些逻辑；手动操作时严格按上述顺序。

### 2.9 分库分表中间件选型（含 MyCat 现状评估）

**先说结论：MyCat 不建议新项目采用。**

GitHub 现状（2026-12 核实）：

- **Mycat-Server（1.x）**：9.5k star 看着热闹，但 README 推荐版本仍停留在 1.6.7.6，GitHub Releases 页为空，最后一个有实质意义的提交停留在 2020 年初（合并一个分片算法 PR），934 个 open issue 无人处理——**项目实质已停止维护**。
- **Mycat2**：最后一个 release 是 v1.22（2022-06-25），**仅支持 Java 8 运行**，此后只有 2023-08 的一次许可证变更，140 个 issue / 22 个 PR 积压无人处理——**停滞**。

对新版 MySQL 的实际风险：Mycat 1.x 是 MySQL 5.x 时代产物，对接 8.0+ 的 `caching_sha2_password` 认证、8.4 的新复制语法（`REPLICATION SOURCE` 术语等）兼容性差，且不会再有官方修复——**生产环境用停止维护的代理层，出问题等于裸奔**。

**中间件横向对比：**

| 中间件 | 形态 | 维护状态（2026） | 分片 | 读写分离 | 适用 |
|--------|------|----------------|------|---------|------|
| MyCat 1.x / Mycat2 | 独立 Proxy（Java） | ⚠️ 停滞：1.x≈2020 / 2.x=2022-06（仅 Java 8） | ✔ | ✔ | 不建议新项目；存量应规划迁移 |
| **ShardingSphere 5.x**（Apache 顶级项目） | **JDBC 驱动** + Proxy 双形态 | ✅ 活跃 | ✔（含加密、影子库、弹性伸缩等治理套件） | ✔ | **国内首选**；Java 应用用 JDBC 形态，无中间件层零额外部署 |
| **Vitess**（CNCF 毕业项目） | Proxy + K8s 原生 | ✅ 活跃（YouTube/Slack 生产验证） | ✔（水平分片 + 在线 reshard） | ✔ | 超大规模 / K8s 环境首选，运维复杂度最高 |
| ProxySQL | 独立 Proxy | ✅ 活跃 | ✖（不做分片） | ✔ 强（规则细 + 连接复用） | 读写分离 + 连接池网关 |
| MySQL Router | 官方 Proxy | ✅ 活跃 | ✖ | ✔（自动跟随拓扑） | 官方 HA 套件配套，无分片能力 |

**选型路径：**

1. **先问要不要分**：单表 < 5000 万行 / 单库 < 100GB，且索引优化、冷热归档、分区表（见[系列 03 第 5.12 节](/posts/mysql-03-tuning/)）都做过 → **不分**，读写分离足够（见 2.8）。分片引入分布式事务、跨片 JOIN、扩容 rehash 三座大山，能用前面手段解决就不上。
2. 确定要分 → Java 项目优先 **ShardingSphere-JDBC**（驱动内路由，少一跳网络）；异构语言或需要 DBA 统一管控入口用 **ShardingSphere-Proxy**；K8s + 超大规模用 **Vitess**。
3. **存量 MyCat 环境** → 计划迁移到 ShardingSphere：配置模型相近（分片键/算法/广播表概念对应），迁移窗口用双写或灰度切流，切忌直接停写。

---

### 2.10 备份与恢复（含 PITR 完整流程）

| 工具 | 类型 | 速度 | 适用 |
|------|------|------|------|
| `mysqldump` | 逻辑 | 慢（单线程） | 小库(<20GB)、跨版本迁移 |
| `mysqlsh util.dumpInstance()` | 逻辑（并行+压缩） | 快 | 中大库逻辑备份首选（8.0.21+） |
| **Percona XtraBackup** | 物理热备 | 最快 | 大库(>50GB)首选，支持增量 |
| Clone Plugin | 物理克隆 | 快 | 快速搭建从库/新实例 |

**XtraBackup 全备 + 增量 + 恢复：**

```bash
# 全备
xtrabackup --backup --target-dir=/backup/full-$(date +%F) \
  --datadir=/data/mysql/data --user=bkp --password=xxx

# 增量（基于上次备份）
xtrabackup --backup --target-dir=/backup/inc1 \
  --incremental-basedir=/backup/full-2026-12-01 ...

# 恢复：prepare（全备+逐个 apply 增量）→ 拷回数据目录
xtrabackup --prepare --apply-log-only --target-dir=/backup/full-2026-12-01
xtrabackup --prepare --apply-log-only --target-dir=/backup/full-2026-12-01 \
  --incremental-dir=/backup/inc1
xtrabackup --prepare --target-dir=/backup/full-2026-12-01
# 停库 → 清空/挪走 datadir → xtrabackup --copy-back → chown mysql → 起库
```

**PITR 完整流程（误操作 / 故障后恢复到任意时间点）：**

```
目标时间点 T（误操作发生前一刻）
恢复 = 最近全备 + (如有)增量备份 + 重放 [备份完成时刻, T] 区间的 binlog
```

```bash
# 0. 前提：binlog 必须开着（ROW 格式 + 全量备份期间禁止 FLUSH LOGS 之外的破坏性操作）
# 1. 恢复最近物理备份到【临时实例】（不要直接在原库上操作！）
xtrabackup --prepare --target-dir=/backup/full-2026-12-01
xtrabackup --copy-back ...
# 2. 找到备份的「一致性位点」（xtrabackup 会输出 binlog 文件名与 position）
grep binlog_pos /backup/full-2026-12-01/xtrabackup_binlog_info
# 3. 从该位点重放 binlog 到误操作前一刻
mysqlbinlog --start-position=157 --stop-datetime="2026-12-03 09:59:55" \
  /data/mysql/binlog/mysql-bin.000123 | mysql -h 临时实例 -uroot -p
# 4. 校验数据 → 应用确认 → 择期把误删表/数据导回生产
```

#### 2.10.1 实战：binlog 太大，只恢复某个时间段的数据

场景：binlog 每个文件几 GB、共几百个，业务反馈 12-03 10:00~10:15 之间的误 UPDATE 把订单状态改错了，要把这 15 分钟的数据找回来/恢复。

**第 1 步：粗定位时间窗落在哪些 binlog 文件**

```bash
# 按 mtime 粗筛（文件最后修改时间 ≈ 该文件尾事件时间）
ls -lh --time-style=long-iso /data/mysql/binlog/ | grep -v index
# 或让 MySQL 自己报（更可靠，含 START 事件时间）
mysql -e "SHOW BINARY LOGS;"    # 对照每个文件的生成时间
```

**第 2 步：导出时间窗内的事件为 SQL（先存盘审查，不要直接管道进库）**

```bash
# 窗口可能横跨多个文件——必须按文件顺序串起来（GTID 模式下乱序会报错）
mysqlbinlog --start-datetime="2026-12-03 10:00:00" \
            --stop-datetime="2026-12-03 10:15:00" \
            mysql-bin.000120 mysql-bin.000121 > window.sql

# 大文件提速技巧：先单文件试跑确认边界（不指定 stop 会输出到文件尾，看第一个事件时间对不对）
mysqlbinlog --start-datetime="2026-12-03 10:00:00" mysql-bin.000120 | head -50
```

**第 3 步：审查导出的 SQL（ROW 格式必须解码，否则看到的是 base64 乱码）**

```bash
# -vv 解码 ROW 事件的每行前后镜像；DECODE-ROWS 去掉 base64 原文
mysqlbinlog --base64-output=DECODE-ROWS -vv \
  --start-datetime="2026-12-03 10:00:00" --stop-datetime="2026-12-03 10:15:00" \
  mysql-bin.000120 > window-readable.sql

# 只看某张表的操作（ROW 格式下 --database 过滤不可靠，用 grep 辅助定位）
grep -n "UPDATE `orders`" window-readable.sql | head
```

**第 4 步：重放到临时实例（关键安全项一个不能少）**

```bash
# a) 重放连接必须关掉 binlog，否则临时实例生成的 binlog 又是一轮污染源
mysqlbinlog --start-datetime="..." --stop-datetime="..." mysql-bin.00012* \
  | mysql -h 临时实例 --init-command="SET sql_log_bin=0" -uroot -p

# b) GTID 模式的精确重放：只放指定区间，或排除误操作那个事务
mysqlbinlog --include-gtids='uuid:1-100'            mysql-bin.00012* | mysql ...
mysqlbinlog --exclude-gtids='uuid:95'               mysql-bin.00012* | mysql ...  # 跳过误操作事务

# c) 恢复到另一个库名（影子库对比验证）
mysqlbinlog ... --rewrite-db='orders_db->orders_db_recover' | mysql ...
```

**第 5 步：核对并回迁**

```sql
-- 临时实例上抽查误操作的数据是否正确
SELECT ... FROM orders WHERE updated_at BETWEEN '2026-12-03 10:00:00' AND '10:15:00';
-- 确认后导出受影响表/行，回生产（INSERT ... ON DUPLICATE KEY UPDATE 或 REPLACE 语义按业务定）
mysqldump --where="updated_at >= '2026-12-03 10:00:00'" orders_db orders > fix.sql
```

**五个必踩的坑：**

| 坑 | 现象 | 对策 |
|----|------|------|
| **时区错位** | `--start-datetime` 传 10:00 却捞到 02:00 的事件 | 8.0 默认 `log_timestamps=UTC`，事件时间是 UTC。恢复前 `SET GLOBAL log_timestamps=SYSTEM`；或手动换算 +8h。**先跑一小段核对事件时间再全量导** |
| ROW 格式不解码 | 导出的全是 `BINLOG '...'` base64 | 必须 `--base64-output=DECODE-ROWS -vv` |
| 窗口跨文件 | 只导了前一个文件，后半段数据缺失 | `SHOW BINARY LOGS` + mtime 把窗口内**所有文件按顺序**列全 |
| `--database` 过滤失效 | ROW 格式下过滤不生效、或漏掉跨库事务 | 不依赖它过滤，恢复到临时实例再筛选 |
| 直接重放进生产 | 重放实例的 binlog 反向同步、或与现有 GTID 冲突 | 临时实例 `SET sql_log_bin=0` / `--skip-log-bin`；GTID 冲突用 `--exclude-gtids` |

**误操作恢复的两条路线（按「能不能拿到全备+完整 binlog」选）：**

| 路线 | 原理 | 适用 | 工具 |
|------|------|------|------|
| **前向恢复**（上面流程） | 全备 → 重放 binlog 至误操作前 | 有全备 + 备份后 binlog 完整 | mysqlbinlog |
| **反向补偿（闪回）** | 解析误操作事务本身，生成反向 SQL（UPDATE 回写旧镜像） | 只有误操作段、来不及重放全链路；影响范围小 | binlog2sql、MyFlash（均要求 ROW 格式 + `binlog_row_image=FULL`） |

**binlog 体量治理（治本）：**

```sql
-- 单文件大小（重放粒度更细）
SET GLOBAL max_binlog_size = 536870912;          -- 512M/个，方便按窗口截取
-- 保留期（与全备周期对齐：全备间隔 + 1 天）
SET GLOBAL binlog_expire_logs_seconds = 604800;  -- 7 天
-- 手动清理（不要 rm！rm 会毁掉 binlog.index 索引，主从直接崩）
PURGE BINARY LOGS BEFORE '2026-11-25 00:00:00';
-- 归档：低峰期压缩转储到备份盘/对象存储
```


#### 2.10.2 备份策略详细设计（从 RPO/RTO 定级到落地排程）

> 工具选型只是备份体系的 1/3；**策略（节奏与组合）、验证（演练）、存放（隔离）** 才决定灾难时数据真的回得来。

**第 1 步：按业务定级 RPO/RTO（策略的原点）**

| 等级 | 典型业务 | RPO（可丢多少） | RTO（多久恢复） | 策略档位 |
|------|---------|----------------|----------------|---------|
| P0 核心 | 支付/订单/账务 | ≈0（秒级） | ≤30min | 全备+增量+binlog 实时归档 + 从库级联 |
| P1 重要 | 用户/交易关联 | ≤5min | ≤2h | 全备+增量+binlog 高频归档 |
| P2 一般 | 内容/日志/统计 | ≤1h~1d | ≤24h | 每日全备（或全备+周增量） |
| P3 可弃 | 缓存表/临时数据 | 可重建 | 不限 | 只备份 schema，数据可重跑生成 |

- 先给**每个库**定级再谈工具——一个公司往往 P0~P3 并存，策略分开设计；把 P3 库照 P0 抄是成本浪费，把 P0 库照 P2 糊是事故。
- RPO 的物理含义：**RPO ≈ binlog 归档间隔**。要 RPO=0 必须实时流式归档 binlog（见第 3 步）。

**第 2 步：选备份组合（按数据量分档）**

| 数据量 | 推荐组合 | 全备时长预估（参考） |
|--------|---------|--------------------|
| < 20GB | mysqldump 每日全备（--single-transaction） | 分钟级 |
| 20~200GB | XtraBackup 全备 + 增量；或 mysqlsh dumpInstance | 10min~1h |
| 200GB~1TB | XtraBackup 全备(周) + 增量(日) + binlog 实时 | 1~4h |
| > 1TB | 从库上做 XtraBackup（卸载主库 IO）+ 增量 + binlog 实时 | 半天，必须低峰+限速 |

**第 3 步：三层节奏组合（P0/P1 标准模板）**

```
时间轴：    周日    周一   周二   周三   周四   周五   周六   （每周循环）
全备：      ██                                            ██
增量：              █      █      █      █      █
binlog：    ───────────────  实时流式归档（5min 一批落对象存储）───────────────
演练：      ──── 每月 1 次全流程恢复演练（隔离环境） ────
```

| 层 | 内容 | 作用 |
|----|------|------|
| 全备 | XtraBackup 物理全量（每周） | 恢复基线；增量链的锚点 |
| 增量 | XtraBackup 增量（每日，基于上一份增量链） | 缩短每日恢复起点，控制 binlog 重放时长 |
| binlog 归档 | 实时/准实时流式备份 | **RPO 的真正保障**；PITR 的原料 |

**增量链管理：**
- 链长 ≤ 6（周全备 + 日增量×6 → 下周重新全备）。链越长，单点损坏的波及面越大、prepare 越久。
- 增量基于上一份**增量**（`--incremental-basedir` 指上一份 inc），不是每周的 full——否则增量冗余。
- 每份备份完成立即 `--prepare --apply-log-only`（全备）做好「滚动 prepare」，灾难时省最后合并时间。

**第 4 步：binlog 实时归档（RPO≈0 的关键件）**

```bash
# 方案A：独立备份机拉取（推荐，生产主库零侵入）
mysqlbinlog --read-from-remote-server --host=主库 --user=repl_bak --password=... \
  --raw --stop-never --result-file=/archive/binlog/ mysql-bin.000123
# --stop-never：跟随新文件持续拉取（类似 tail -f），断线需 supervisor/systemd 拉起

# 方案B：从库侧归档（主库压力大时）——在延迟受控的从库上跑方案A

# systemd 保活模板（关键：这是 P0 的命脉，必须守护）
[Service]
ExecStart=/usr/bin/mysqlbinlog --read-from-remote-server --raw --stop-never ...
Restart=always
RestartSec=5
```
- 归档落地**对象存储/异地**（MinIO/S3），本地盘只做中转缓冲。
- 校验归档完整性：比对 `SHOW BINARY LOGS` 的文件列表与归档目录，缺失即告警（监控表加一行）。

**第 5 步：存放策略（3-2-1 原则落地）**

| 原则 | 落地 |
|------|------|
| 3 份数据 | 生产库 + 本地备份盘 + 异地（对象存储/灾备机房） |
| 2 种介质 | 磁盘 + 对象存储（磁带按企业条件） |
| 1 份异地 | 异地必须与生产**不同可用区/机房/供电** |
| 隔离 | 备份账号仅 BACKUP/SELECT 权限；备份存储桶开启**防删除**（对象锁/版本化）——防勒索/防误删/防内部作恶 |
| 加密 | 落存储前加密（xtrabackup --encrypt 或对象存储端 SSE），密钥与备份分离存放 |
| 保留期 | 例：日增量 7 天 + 周全备 8 周 + 月全备 12 个月（按合规调整）；P0 库另留年档 |

**第 6 步：验证——没恢复过的备份等于没备份**

| 验证层 | 频率 | 内容 |
|--------|------|------|
| 备份可用性 | 每次 | 备份完成后 checksum + 文件大小环比（骤降=疑似失败） |
| 恢复演练 | **每月 1 次** | 隔离环境全流程：取最近全备+增量+binlog → 恢复 → 起库 → 数据抽样核对 → 记录 RTO 实测值 |
| PITR 演练 | 每季 1 次 | 模拟误操作场景，按 2.10 节流程恢复到指定时间点 |
| 跨机恢复 | 每半年 | 目标机**不是**备份源机，验证文档/脚本完备性（人不在场也能恢复） |

- 演练要**排班+记录**：RTO 实测值、踩到的坑、文档更新——演练产物是「恢复手册」本身。
- 自动化程度目标：一条脚本从备份清单拉起全部恢复流程（`restore.sh <目标时间>`），演练即测试该脚本。

**第 7 步：排程落地（crontab 模板，P0 库示例）**

```bash
# /etc/cron.d/mysql-backup  —— 全部用 flock 防并发重叠
# 周日 02:00 全备（限速 50MB/s 防打满 IO）
0 2 * * 0 mysql flock -n /var/lock/xbk-full /usr/local/bin/xbk_backup.sh full
# 周一~六 02:00 增量
0 2 * * 1-6 mysql flock -n /var/lock/xbk-inc /usr/local/bin/xbk_backup.sh incr
# binlog 流式归档（systemd 常驻，见第4步；此处 5min 校验一次归档完整性）
*/5 * * * * root /usr/local/bin/binlog_archive_check.sh
# 每月1日 03:00 恢复演练（独立环境触发）
0 3 1 * * root /usr/local/bin/restore_drill.sh
```

**第 8 步：恢复决策树（灾难发生时按此走，先冷静选路线）**

```
出事了 → 需要恢复什么？
├─ 整库丢失/损坏（盘坏、数据目录毁）
│    └─ 最近全备 + 增量链 prepare → copy-back → binlog 补齐至故障前 → 校验切流
│        RTO ≈ 全备时长 + prepare + binlog 重放（P0 必须演练实测，见第6步）
├─ 误操作（误删表/误 UPDATE，库还活着）
│    ├─ 影响范围小 → binlog 闪回（binlog2sql/MyFlash）反向补偿
│    └─ 影响范围大/闪回不可行 → PITR 到误操作前（2.10 流程）→ 导回受影响数据
├─ 单表/部分数据丢失 → 恢复到影子实例（--rewrite-db）→ 只导回目标表
└─ 机房级灾难 → 异地备份重建 + 从归档 binlog 补齐（这就是异地副本存在的意义）
```

**一页速记（贴墙上）：**

```
定级 RPO/RTO → 定组合（数据量分档） → 三层节奏（周全备+日增量+binlog实时）
→ 异地加密存放（3-2-1+防删） → 每月演练记 RTO → 恢复决策树张贴
```


### 2.11 监控与告警（指标 + 阈值）

| 类别 | 指标 | 告警阈值建议 |
|------|------|-------------|
| 可用性 | 端口探活 / `SELECT 1` | 失败即告 |
| 连接 | `Threads_connected` | > 80% × max_connections |
| 负载 | `Threads_running` | 持续 > CPU核数×2 |
| 复制 | `Seconds_Behind_Source` | > 60s |
| 内存 | buffer pool 命中率 | < 99% 持续 |
| IO | `Innodb_data_pending_reads/writes`、磁盘 util | util > 80% |
| 锁 | `sys.innodb_lock_waits` 行数 | > 0 持续 5min |
| 慢查询 | `Slow_queries` 增速 | 突增告警 |
| 空间 | datadir 剩余空间 | < 20% |
| 死锁 | `SHOW ENGINE INNODB STATUS` 中 LATEST DETECTED DEADLOCK | 出现即记 |
| 临时表 | `Created_tmp_disk_tables / Created_tmp_tables` | 磁盘临时表占比 > 20% |
| 主备一致 | `pt-table-checksum`（定期跑） | 出现不一致即告 |
| 复制断连 | `SHOW REPLICA STATUS` 的 `Replica_SQL_Running` / IO 线程状态 | 非 Yes 即告 |
| 复制错误 | `performance_schema.replication_applier_status_by_worker` 的 LAST_ERROR | 出现即告 |
| binlog 归档 | 归档文件列表 vs `SHOW BINARY LOGS`（2.10.2 归档校验脚本） | 缺失/滞后 > 5min 即告 |
| 备份成功 | 备份任务退出码 + 备份文件大小环比 | 失败或骤降 30%+ 即告 |

采集方案：Prometheus `mysqld_exporter`（Grafana 官方 dashboard 7362）+ `pt-kill` 防护长事务，或云厂商监控。

#### 2.11.1 监控接入实现（mysqld_exporter + Prometheus + Grafana + Alertmanager 全链路）

> 架构：`MySQL ←(9104 端口) mysqld_exporter ←(pull 15s) Prometheus ←(规则计算) Alertmanager → 钉钉/企微/Slack`；Grafana 查询展示。

**第 1 步：MySQL 侧建监控账号（最小权限）**

```sql
CREATE USER 'exporter'@'10.0.1.%' IDENTIFIED BY '强密码' WITH MAX_USER_CONNECTIONS 3;
GRANT PROCESS, REPLICATION CLIENT, SELECT ON *.* TO 'exporter'@'10.0.1.%';
-- MAX_USER_CONNECTIONS 3：防 exporter 在 Prometheus 重试风暴时压垮 MySQL
-- 主从架构：主从都建（从库指标如 Seconds_Behind_Source 只在从库有）
```

**第 2 步：部署 mysqld_exporter**

```bash
# 方式A：直接部署（每台 MySQL 同机部署，走 127.0.0.1）
cat > /opt/mysqld_exporter/.my.cnf <<'EOF'
[client]
user=exporter
password=强密码
host=127.0.0.1
port=3306
EOF
chmod 600 /opt/mysqld_exporter/.my.cnf    # ★ 密码文件必须收紧

# systemd
cat > /etc/systemd/system/mysqld_exporter.service <<'EOF'
[Unit]
Description=Prometheus MySQL Exporter
After=network.target mysqld.service

[Service]
User=prometheus
ExecStart=/opt/mysqld_exporter/mysqld_exporter \
  --config.my-cnf=/opt/mysqld_exporter/.my.cnf \
  --collector.info_schema.processlist \
  --collector.slave_status \
  --collector.slave_hosts \
  --collector.file_instances \
  --web.listen-address=0.0.0.0:9104
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload && systemctl enable --now mysqld_exporter
curl -s localhost:9104/metrics | grep mysql_up    # =1 即通
```

```bash
# 方式B：Docker
docker run -d --name mysqld-exporter --network host --restart unless-stopped \
  -v /opt/mysqld_exporter/.my.cnf:/.my.cnf prom/mysqld-exporter:latest
```

```
# 方式C：multi-target 模式（exporter 不上 MySQL 主机，中心化部署一台拉全部实例）
# exporter 启动后用 /probe?target=xxx:3306 抓取；凭据在 .my.cnf 多 section 管理：
[client]           # 默认凭据
user=exporter
password=xxx
[client.replica_pool]
user=exporter
password=xxx
# Prometheus 抓取配置见第 3 步 job2；注意 exporter.max_open_connections 与账号 MAX_USER_CONNECTIONS 匹配
```

**关键 collector 开关说明**（0.15+ 默认只开少量）：
- `info_schema.processlist`：出每连接耗时/状态（慢连接定位必开）
- `slave_status`：复制指标（`mysql_slave_status_seconds_behind_source` 等）必开
- `perf_schema.events_statements`：语句摘要聚合指标（TOP SQL 数据源）开销稍高，按需开

**第 3 步：Prometheus 抓取配置**

```yaml
# /etc/prometheus/prometheus.yml
scrape_configs:
  - job_name: mysql            # 方式A/B：每实例一个 exporter
    scrape_interval: 15s
    static_configs:
      - targets: ['10.0.1.11:9104', '10.0.1.12:9104']
        labels: { role: 'mysql', env: 'prod' }

  - job_name: mysql-probe      # 方式C：multi-target
    metrics_path: /probe
    params: { auth_module: [client] }
    static_configs:
      - targets: ['10.0.1.13:3306', '10.0.1.14:3306']
    relabel_configs:
      - source_labels: [__address__]
        target_label: __param_target
      - source_labels: [__param_target]
        target_label: instance
      - target_label: __address__
        replacement: 10.0.1.100:9104   # 中心 exporter 地址
```

**第 4 步：Grafana 看板**

- 导入官方 Dashboard **7362**（MySQL Overview）+ **7361**（MySQL Exporter Quickstart）。
- 核心面板核对：QPS/TPS、连接数（Threads_connected/max）、`Seconds_Behind_Source`、buffer pool 命中率、慢查询速率、磁盘/PV 余量。
- 变量模板 `instance` 多实例切换；生产/测试分 folder + data source 隔离。

**第 5 步：告警规则（把 2.11 表落成 Prometheus 规则）**

```yaml
# /etc/prometheus/rules/mysql.rules.yml
groups:
  - name: mysql.rules
    rules:
      - alert: MySQLDown
        expr: mysql_up == 0
        for: 1m
        labels: { severity: critical }
        annotations: { summary: "MySQL 宕机 {{ $labels.instance }}" }

      - alert: MySQLReplicaLag
        expr: mysql_slave_status_seconds_behind_source > 60
        for: 5m
        labels: { severity: warning }
        annotations: { summary: "复制延迟 {{ $value }}s {{ $labels.instance }}" }

      - alert: MySQLReplicaStopped
        expr: mysql_slave_status_slave_sql_running == 0
        for: 2m
        labels: { severity: critical }
        annotations: { summary: "SQL 线程停止 {{ $labels.instance }}" }

      - alert: MySQLTooManyConnections
        expr: max_over_time(mysql_global_status_threads_connected[5m])
              / mysql_global_variables_max_connections > 0.8
        for: 5m
        labels: { severity: warning }

      - alert: MySQLSlowQueriesSpike
        expr: rate(mysql_global_status_slow_queries[5m]) > 0.5
        for: 10m
        labels: { severity: warning }
        annotations: { summary: "慢查询速率 {{ $value }}/s 突增" }

      - alert: MySQLInnoDBLockWaits      # 需开 processlist collector
        expr: mysql_info_schema_innodb_lock_waits > 0
        for: 5m
        labels: { severity: warning }

      - alert: MySQLTableLockWaitsHigh
        expr: rate(mysql_global_status_table_locks_waited[5m]) > 0.1
        for: 10m
        labels: { severity: warning }

      - alert: MySQLDiskSpaceLow         # node_exporter 侧
        expr: (node_filesystem_avail_bytes{mountpoint="/data"} /
               node_filesystem_size_bytes{mountpoint="/data"}) < 0.2
        for: 30m
        labels: { severity: critical }
        annotations: { summary: "数据盘剩余 <20% {{ $labels.instance }}" }
```

**第 6 步：Alertmanager 通知路由（钉钉/企微/Slack）**

```yaml
# /etc/alertmanager/alertmanager.yml
route:
  receiver: dingtalk
  group_by: [alertname, instance]
  group_wait: 30s        # 等 30s 聚合同类告警，防刷屏
  group_interval: 5m
  repeat_interval: 4h    # 未恢复告警 4h 重发一次
  routes:
    - match_re: { severity: critical }
      receiver: dingtalk        # critical 单独通道/加值班电话
receivers:
  - name: dingtalk
    webhook_configs:
      - url: http://dingtalk-webhook:8060/dingtalk/ops/send   # prometheus-webhook-dingtalk 组件
        # 企微同理（wechat webhook）；Slack 用 slack_configs 原生配置
inhibit_rules:            # ★ 大故障抑制小告警，防告警风暴
  - source_match: { alertname: MySQLDown }
    target_match_re: { alertname: MySQL.* }   # MySQL 宕机时抑制其余 MySQL 告警
    equal: [instance]
```

**第 7 步：K8s 场景差异（配合第八章）**

- Prometheus Operator（kube-prometheus-stack）下：不用手写 prometheus.yml，改 `PodMonitor`/`ServiceMonitor` CR 抓取；告警规则用 `PrometheusRule` CR（内容同上 expr）。
- Operator 部署的 InnoDBCluster 自带 metrics sidecar（`--enable-metrics`），直接 ServiceMonitor 接入。
- K8s 层告警叠加：Pod 重启次数（`kube_pod_container_status_restarts_total`）、OOMKilled 事件、PV 余量（`kubelet_volume_stats_available_bytes`）。

**接入验收清单（照单打勾）：**

```
□ curl 9104/metrics 有数据，mysql_up=1
□ Prometheus Targets 页全部 UP，15s 抓取无超时
□ Grafana 7362 出图，QPS/连接/延迟面板正常
□ 手动 STOP REPLICA → 2min 内收到告警（复制链路验证）
□ 手动 kill mysqld → 1min 内收到 MySQLDown（存活链路验证）
□ 恢复后收到 resolved 通知（恢复链路验证）
□ 大故障抑制生效（MySQLDown 触发时其余告警被静默）
```

### 2.12 升级 SOP（in-place，8.4 → 9.7 为例）

```bash
# 0. 前置：按 1.3 节清单清理配置；全备；核对驱动兼容（caching_sha2_password）
# 1. 从库先升（滚动）：逐台 STOP REPLICA → 升级二进制 → 启动（自动执行升级）→ START REPLICA
#    确认 SHOW REPLICA STATUS 正常、延迟归零
# 2. 主库：计划窗口 → 停写 → 等从库追平 → 停主库 → 换二进制 → 启动（自动升级数据字典）
# 3. 验证：SELECT VERSION_WITH_UPDATE(); 应用连接回归测试
# 4. 回滚预案：保留旧版本二进制目录与全备；in-place 升级不可在线回滚，只能用备份重建旧版
```

主从滚动升级顺序永远是**先从后主**；InnoDB Cluster 升级遵循官方「先 secondary 后 primary、逐台移出组」流程。

---

## 三、资源要求与容量估算

### 3.1 官方基线

| 资源 | 最低（能跑） | 生产建议 | 说明 |
|------|-------------|---------|------|
| CPU | 1 核 | 4 核起，高并发 16+ | 无硬性下限 |
| 内存 | 512MB~2GB | 8GB 起 | buffer pool 是大头（官方建议物理内存 50%~80%） |
| 磁盘（安装） | 2~3GB | — | 二进制+组件 |
| 磁盘（数据） | — | 按估算公式 | 生产必须 SSD |
| 架构 | 64-bit | x86_64 / ARM64 | 32 位不支持 |

### 3.2 内存构成（估算公式）

```
总需求 ≈ innodb_buffer_pool_size
       + per-connection 开销 × max_connections   # 每连接 1~10MB（读/排序/join buffer 按需）
       + performance_schema（几百 MB~1GB）
       + 临时表上限（temptable_max_ram）
       + redo buffer + binlog cache
       + OS 页缓存预留（10%~20%）
```

例：64G 内存机器 → buffer pool 44~48G，`max_connections=1000` 时每连接均值按 4MB 预留 4G，其余留给 OS/临时表。**绝不能让 buffer pool + 连接开销 > 物理内存，否则 swap 一上性能雪崩。**

### 3.3 磁盘空间估算

```
数据盘 = 数据量 × 1.5（索引+页空洞膨胀）        # InnoDB 行存比逻辑导出大约 30%~60%
       + binlog：写入 QPS × 行宽 × 保留天数      # 高写入库 binlog 往往超过数据增速
       + undo（可回收但需峰值余量）
       + 每周全备暂存（若同机）
临时盘 = 最大表 × 2（大 DDL / 大排序 / buffer pool dump）
```

经验：**预留 3 倍于当前数据量**；binlog 保留期按「全备间隔 + 1 天」设置，保证 PITR 链完整。

### 3.4 IOPS / 吞吐

- OLTP：事务落盘要求高 IOPS + 低延迟（SSD，建议 3000+ IOPS，NVMe 更佳）。
- OLAP：更要**顺序吞吐**（MB/s），盘大缓冲足。
- RAID 卡开 WriteBack + BBU；云盘注意突发额度（如 AWS gp3 基线 IOPS）。

---

## 四、使用场景 → 资源/参数对照

| 场景 | 负载特征 | 资源建议 | 参数要点 |
|------|---------|---------|---------|
| **开发 / CI 测试** | 低频小数据 | 1~2C / 2G / 20G | buffer pool 256~512M，关慢日志；Docker 起 |
| **小型 Web（日活<10万）** | 数百 QPS | 2~4C / 4~8G / SSD 100G | buffer pool 3~6G，异步主从起步 |
| **标准 OLTP 业务** | 数千 QPS，库<100G | 4~8C / 16G / SSD 200G+ | buffer pool 10~12G，GTID+半同步，读写分离 |
| **高并发 OLTP（互联网核心）** | 万级 QPS | 16~32C / 64~128G / NVMe | buffer pool 80%，连接池必须（ProxySQL/应用池），MGR 或分片 |
| **OLAP / 报表 / BI** | 大表扫描聚合 | 8~16C / 32~64G / 高吞吐 SSD | 大 buffer pool、调大 `temptable_max_ram`、并行读；重度分析考虑 HeatWave/列存/ClickHouse 外置 |
| **日志 / 时序 / 事件** | 疯狂写入低读取 | 4~8C / 16G / 高写吞吐盘 | `trx_commit=2`+`sync_binlog=100` 换吞吐；分区表+定期 DROP 归档 |
| **AI / 向量检索（9.x）** | VECTOR 列 + embedding 写入 | 8C+ / 32G+，内存吃紧 | `VECTOR(768)` 类列注意行宽；检索现阶段靠应用侧算相似度或 HeatWave |
| **多租户 SaaS** | 库多实例多 | 中等规格 × N 实例 | 统一自动化（Operator/脚本），schema-per-tenant 或 db-per-tenant |
| **边缘 / 嵌入式** | 极低频 | 1C / 512M~1G | buffer pool 128M，`max_connections=50`，禁 performance_schema 省内存 |

**连接池铁律**：任何 >100 QPS 的业务必须在应用侧用连接池（HikariCP/Druid 等），池大小 ≈ `CPU核数×2 + 磁盘数`，而不是几百上千——MySQL 每连接是线程模型，连接过多反而 context switch 拖垮。

---
