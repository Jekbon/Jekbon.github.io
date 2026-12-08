---
title: "PostgreSQL 19（02）：安全、备份与高可用"
date: 2026-12-03T14:00:00+08:00
draft: false
description: "pg_hba.conf 与认证、MD5→SCRAM 迁移、TLS 配置、角色与权限、备份恢复（pg_dump/pg_basebackup 增量/PITR/pgBackRest）、流复制与同步复制、复制槽管理、故障切换、逻辑复制、监控巡检（告警阈值/巡检 SQL/wraparound）、日常维护（vacuum/膨胀/分区）。"
tags: ["PostgreSQL", "安全", "备份", "高可用"]
series: "PostgreSQL 19 运维"
---

> PostgreSQL 19.0 于 2026-11-19 发布，14 已 EOL、15~19 在支持期内。本手册以 **PG 19 为基准**，覆盖裸机/Docker/K8s 三种部署形态。依据 postgresql.org 官方文档与 Release Notes、PostGIS 官方手册、CloudNativePG 官方文档（核实日期 2026-12-03；版本基准 PG 19.0 / PostGIS 3.7.0 / CNPG v1.30.2），所有版本变化处均标注起始版本。
>
> **本系列**：[01 部署与核心配置](/posts/postgres-01-deploy/) · [02 安全、备份与高可用](/posts/postgres-02-ops/) · [03 GIS、容器化与升级故障](/posts/postgres-03-scale/) · [04 故障排查实战](/posts/postgres-04-troubleshoot/)

## 1. 安全

### 1.1 pg_hba.conf（规则自上而下，首条命中即生效）

生产模板：

```
# TYPE  DATABASE      USER          ADDRESS          METHOD
# 本地管理走 peer（OS 用户 postgres 映射）
local   all           postgres                       peer
# 本机应用走 SCRAM
local   all           all                            scram-sha-256
# 内网应用走 SSL + SCRAM
hostssl all           all           10.0.0.0/8       scram-sha-256
# 流复制专用账号
hostssl replication     replicator   10.1.1.0/24      scram-sha-256
# 兜底拒绝（防止误放行）
host    all           all           0.0.0.0/0        reject
```

- `hostssl` 强制 TLS；`host` 允许明文。
- 用户列支持列表和组角色（`+pg_ops`）；库列 `sameuser`/`replication`/`all`。
- 改完 `SELECT pg_reload_conf();` 即生效；**排障利器**：`pg_hba_file_rules` 视图直接看解析结果和错误行。
- 顺序错误 = 静默拒绝/放行，是 pg_hba 最常见事故（上面兜底 reject + pg_hba_file_rules 可自证）。

### 1.2 MD5 → SCRAM 迁移 runbook（18 弃用 / 19 使用后告警）

```sql
-- 1. 看谁还在 md5
SELECT rolname FROM pg_authid WHERE rolpassword LIKE 'md5%';

-- 2. postgresql.conf: password_encryption = scram-sha-256（14+ 已是默认）, reload

-- 3. 逐个重设密码（必须知道明文，无法原地转换）
SET password_encryption = 'scram-sha-256';
ALTER ROLE app WITH PASSWORD '<原密码>';

-- 4. 过渡期双轨：按角色组分流 pg_hba（先迁移的组走 scram）
-- hostssl all +pg_scram_users  10.0.0.0/8  scram-sha-256
-- hostssl all all              10.0.0.0/8  md5

-- 5. 全部迁完后移除 md5 行；19 中 md5 使用告警可用 md5_password_warnings=off 静默（仅过渡用）
```

### 1.3 TLS 配置 runbook

```bash
# 自签（内网最小可用；公网/跨信任域用企业 CA）
openssl req -new -x509 -days 3650 -nodes -text \
  -subj "/CN=pg19.internal" \
  -keyout /data/pg19/main/server.key -out /data/pg19/main/server.crt
chown postgres:postgres /data/pg19/main/server.{key,crt}
chmod 600 /data/pg19/main/server.key
```

```ini
ssl = on
ssl_cert_file = 'server.crt'
ssl_key_file = 'server.key'
ssl_min_protocol_version = 'TLSv1.2'    # 12 引入即默认 TLSv1.2
ssl_groups = 'X25519:secp384r1'          # 18 起取代 ssl_ecdh_curve，默认已含 X25519
ssl_tls13_ciphers = ...                  # 18 新增
```

客户端 sslmode 语义：`disable` → `allow` → `prefer`（默认）→ `require`（加密不验身份）→ `verify-ca`（验 CA）→ `verify-full`（验 CA + 主机名）。**对外服务一律 verify-full**。
客户端证书登录：`pg_hba` method 填 `cert`（配 `clientcert=verify-ca` 也可在密码方法上叠加证书校验），`pg_ident.conf` 做 CN→DB 用户映射。

### 1.4 角色与权限设计

- 预定义角色（直接 GRANT 给管理账号）：

| 角色 | 用途 |
|------|------|
| pg_read_all_data | 全库读（19 起含大对象 → 可支撑非超级用户 pg_dump） |
| pg_write_all_data | 全库写 |
| pg_read_all_stats | 读所有 pg_stat_* |
| pg_monitor | 监控聚合角色（含 read_all_stats） |
| pg_signal_backend / pg_signal_autovacuum_worker（18+） | 取消他人查询/autovacuum |
| pg_use_reserved_connections | 用保留连接槽（16+） |

- **15 起 public schema 的 CREATE 权限默认收回**（老库升级不变，需手动 `REVOKE CREATE ON SCHEMA public FROM PUBLIC;`）。
- 应用账号最小授权模板：
  ```sql
  CREATE ROLE app LOGIN PASSWORD '...';
  GRANT CONNECT ON DATABASE appdb TO app;
  GRANT USAGE ON SCHEMA app_schema TO app;
  GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA app_schema TO app;
  ALTER DEFAULT PRIVILEGES IN SCHEMA app_schema
    GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO app;   -- 未来新表自动授权
  ```
- 行级安全（RLS）：`ALTER TABLE t ENABLE ROW SECURITY;` + `CREATE POLICY ...`；注意旁路角色 `BYPASSRLS`。
- 审计扩展：**pgaudit**（shared_preload_libraries + pgaudit.log='read,write,ddl'），日志落 jsonlog 便于 SIEM。
- 加密：传输层 TLS（上）；静态加密 PG 核心**无 TDE**，用 LUKS/云盘加密或 Percona pg_tde 扩展；字段级用 pgcrypto。

### 1.5 19 的认证变化速记

- **RADIUS 移除**（改用 GSSAPI/LDAP/PAM/系统级方案）。
- **MD5 使用后告警**（`md5_password_warnings` 控制静默）。
- **OAuth**（18 引入）：`pg_hba` method `oauth` + `oauth_validator_libraries`，19 扩展了 validator 自定义选项与客户端 CA 配置（`oauth_ca_file`）。
- **服务端 SNI**：`pg_hosts.conf` 配主机名→证书对，多域名共用 5432 端口时可按 SNI 出不同证书。
- 密码到期提醒：`password_expiration_warning_threshold`（默认 7 天，向客户端发警告）。

---

## 2. 备份与恢复

### 2.1 策略决策表（RPO/RTO → 方案）

| 需求 | 方案 | RPO | RTO |
|------|------|-----|-----|
| 误删可回退到昨晚 | 每日 pg_dump + 慢查询留档 | ≤24h | 小时级 |
| 任意时间点恢复（PITR） | 基础备份 + WAL 归档 | 秒级 | 小时级 |
| 快速整机恢复 | pgBackRest/WAL-G（并行、增量、S3） | 秒级 | 分钟级 |
| 几乎不丢+秒切 | 流复制/同步复制 HA | 0~秒级 | 分钟级 |
| 跨大版本迁移 | 逻辑复制双跑（见系列 03 第 3.3 节） | 0 | 计划内分钟级 |

生产基准 = **物理备份 + WAL 归档（PITR）+ 每日逻辑备份兜底**，异地一份。

### 2.2 逻辑备份 pg_dump 全家桶

```bash
# 单库自定义格式（推荐：可并行恢复、可选择性恢复）
pg_dump -Fc -d appdb -f appdb.dump
# 目录格式并行导出（超大库）
pg_dump -Fd -j 4 -d appdb -f appdb_dir/
# 纯 SQL（跨版本迁移兜底）；常用过滤：-s/--schema-only -a/--data -t 表 -n schema

# 整实例（含角色/表空间，升级迁移第一步）
pg_dumpall --globals-only > globals.sql
```

18/19 新能力：
- 18：`--statistics`/`--no-statistics`/`--statistics-only`（统计信息独立导出）、`--sequence-data`、`--no-policies`。
- 19：pg_dump 可导出**可恢复的扩展统计**（`pg_restore_extended_stats()`）；`pg_read_all_data` 角色即可跑 dump（不必超级用户）。
- 恢复：`pg_restore -j 8 -d appdb appdb.dump`；提速技巧：恢复会话 `maintenance_work_mem=1GB`、`synchronous_commit=off`；先恢复 schema 建索引前导入数据（-Fc 默认已优化顺序）。

### 2.3 物理备份与增量（17+）

```bash
# 全量基础备份（流式收 WAL，目录格式 + zstd 压缩）
pg_basebackup -h primary -U replicator -D /backup/base-$(date +%F) \
  -Fp -Xs -P --checkpoint=fast -Z zstd

# 带 WAL 归档槽的备份（同时建槽防 WAL 流失）
pg_basebackup -D /backup/base -Xs -C -S backup_slot -R
#   -C 建槽 -S 命名 -R 自动写 standby.signal + primary_conninfo/primary_slot_name（产物可直接作备库启动）

# 增量备份（17+，基于上一次备份的 manifest）
pg_basebackup -D /backup/inc1 -Xs --incremental=/backup/base/backup_manifest

# 合并增量链 → 可恢复目录
pg_combinebackup /backup/base /backup/inc1 /backup/inc2 -o /backup/combined

# 校验（改后必须）
pg_verifybackup /backup/combined
```

- 18：pg_verifybackup 支持 tar 格式；pg_combinebackup `-k` 硬链接省空间。
- 19：pg_verifybackup 可校验 tar 内的 WAL（`--wal-path`）；`pg_stat_progress_basebackup` 显示 backup_type（full/incremental）。
- `pg_basebackup` 需要 REPLICATION 权限角色 + pg_hba replication 行。

### 2.4 PITR（时间点恢复）完整演练步骤

前提：`archive_mode=on`，`archive_command='test ! -f /archive/%f && cp %p /archive/%f'`（生产建议 pgBackRest/WAL-G 的 archive-push，含校验与并发）。

```bash
# 1. 停止目标实例（恢复到新目录则跳过）
pg_ctl stop -m fast
# 2. 清空/换走 PGDATA（保留 pg_wal/archive_status 可加速）——恢复基础备份
rm -rf /data/pg19/main && pg_basebackup -D /data/pg19/main ... # 或解包既有备份
# 3. 配置恢复（postgresql.auto.conf 或 conf）
#    restore_command = 'cp /archive/%f %p'
#    recovery_target_time = '2026-12-03 14:30:00+08'
#    recovery_target_action = 'promote'     # 到点自动提升（pause 需手工 pg_wal_replay_resume()）
# 4. 放置恢复标记（12+，替代旧 recovery.conf）
touch /data/pg19/main/recovery.signal
# 5. 启动，观察日志回放进度
pg_ctl start && tail -f log/postgresql.log
# 6. 确认
psql -c "SELECT pg_is_in_recovery();"    # promote 后为 false
```

- `recovery_target_xid` / `recovery_target_lsn` / `recovery_target_name`（restore point）可选；`recovery_target_inclusive` 默认 true（含目标时刻事务）。
- **恢复演练制度化**：每月在隔离机跑一次 PITR，记录 RTO 实测值；备份不演练 = 没有备份。

### 2.5 备份工具选型（pgBackRest / WAL-G / barman）

| 工具 | 特点 | 适合 |
|------|------|------|
| pgBackRest | 并行全/差/增量、异步归档、S3/Azure/GCS、TLS 自带、协议级备份 | **生产首选**（功能最全） |
| WAL-G | Go、S3 原生、增量、简单 | 容器化/云环境 |
| barman | Python、流/rsync 归档、管理界面 | 已有 barman 生态 |

pgBackRest 最小配置（以自建 S3 兼容存储为例，如 MinIO）：

```ini
# /etc/pgbackrest/pgbackrest.conf
[global]
repo1-type = s3
repo1-s3-endpoint = s3.example.internal     # 你的 S3 兼容端点
repo1-s3-bucket = pg-backups
repo1-s3-key = admin
repo1-s3-key-secret = <访问密钥>
repo1-path = /pg19
repo1-retention-full = 2          # 保留 2 个全量链
repo1-cipher-type = aes-256-cbc   # 备份加密
process-max = 4
start-fast = y

[main]
pg1-path = /data/pg19/main
```

```bash
pgbackrest --stanza=main stanza-create
# postgresql.conf: archive_command = 'pgbackrest --stanza=main archive-push %p'
# cron:
#   0 2 * * 0  pgbackrest --stanza=main --type=full backup
#   0 2 * * 1-6 pgbackrest --stanza=main --type=incr backup
# 校验/恢复：pgbackrest --stanza=main check ; pgbackrest --stanza=main restore
```

### 2.6 备份制度化清单

- [ ] 备份每日校验（pg_verifybackup / pgbackrest verify）
- [ ] 每月 PITR 恢复演练到独立机器，记录实际 RTO
- [ ] 归档目录容量告警（WAL 堆积 = archive_command 失败的信号）
- [ ] pg_stat_archiver failed_count 告警（见本篇 4.1 节）
- [ ] 备份异地/异可用区（S3 跨区复制）
- [ ] 恢复文档写明：版本、路径、参数、责任人、顺序

---

## 3. 高可用与复制

### 3.1 流复制搭建 runbook

主库（postgresql.conf）：

```ini
wal_level = replica              # 默认即此
max_wal_senders = 10
max_replication_slots = 10
synchronous_commit = on          # 同步复制才需要 remote_apply 级别
```

主库 pg_hba + 角色：

```sql
CREATE ROLE replicator LOGIN REPLICATION PASSWORD '...';
-- hostssl replication replicator 10.1.1.0/24 scram-sha-256
```

备库（一键法，直接从 pg_basebackup 生成的库启动）：

```bash
pg_basebackup -h primary -U replicator -D /data/pg19/standby \
  -Xs -C -S standby_1 -R -P
# -R 生成 standby.signal + postgresql.auto.conf 里的 primary_conninfo/primary_slot_name
systemctl start postgresql@19-standby  # 或 pg_ctl -D ... start
```

验证：

```sql
-- 主库
SELECT application_name, state, sync_state, replay_lsn,
       pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) AS lag_bytes
FROM pg_stat_replication;
-- 备库
SELECT pg_is_in_recovery(), pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn();
```

备库关键参数：

| 参数 | 默认 | 说明 |
|------|------|------|
| hot_standby | on | 备库可读 |
| hot_standby_feedback | off | 开了减少备库查询冲突，代价是主库膨胀（配合 vacuum 阈值调） |
| max_standby_streaming_delay | 30s | 备库查询与回放冲突时的最大延迟；报表备库可调大 |
| wal_receiver_status_interval | 10s | 汇报频率 |
| wal_keep_size | 0 | 主库保底 WAL；**用复制槽替代它更精确** |
| primary_conninfo / primary_slot_name | - | -R 已生成 |

### 3.2 同步复制

```ini
synchronous_standby_names = 'ANY 1 (standby_a, standby_b)'   # 法定 1/2，任一确认即可
synchronous_standby_names = 'FIRST 1 (standby_a, standby_b)' # 优先级：a 挂了才用 b
synchronous_commit = remote_apply    # 最高：备库回放完才返回（可读己之写）
```

- `sync_state` 在 pg_stat_replication 里显示 sync/quorum/async。
- **同步复制风险**：备库全挂时主库写入阻塞——用 `ANY 1 (a,b)` 双备法定数；或 `synchronous_commit=remote_write` 折中。
- **`WAIT` 命令**（18 新增）：`WAIT FOR LSN '0/5000000' TIMEOUT 5000;` 让会话等到指定 LSN 达到（`MODE` 可选 standby_replay/standby_write/standby_flush/primary_flush，TIMEOUT 为毫秒整数，超时报错可用 `NO_THROW`）→ 备库读己之写（读写分离应用的关键原语，替代轮询 pg_last_wal_replay_lsn）。

### 3.3 复制槽管理（WAL 无限增长的第一元凶）

```sql
SELECT slot_name, slot_type, active, restart_lsn,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS retained_wal
FROM pg_replication_slots;

-- 处理僵死槽：确认消费方已死 →
SELECT pg_drop_replication_slot('dead_slot');
```

- 物理槽：保底 WAL，消费方挂了 WAL 堆到磁盘满。
- **18 新增 `idle_replication_slot_timeout`**：自动失效闲置槽（兜底，别依赖它替代监控）。
- 逻辑槽：`pg_replication_slots` 19 新增 `mem_exceeded_count`/`slotsync_skip_reason` 等列。
- 17+：pg_upgrade 可迁移复制槽；19：`pg_sync_replication_slots()` 支持等待同步完成。
- 备份槽（-S backup_slot）用完即删；监控保留量阈值告警（见本篇 4.1 节）。

### 3.4 故障切换 runbook（无 Patroni 场景手工切）

```bash
# 1. 确认主库真挂（防止脑裂：确保旧主不可写）
pg_isready -h primary
# 2. 备库评估损失：回放位置与延迟
psql -c "SELECT pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn(), now() - pg_last_xact_replay_timestamp();"
# 3. 提升
pg_ctl promote -D /data/pg19/standby
psql -c "SELECT pg_is_in_recovery();"   # 应为 false
# 4. 应用切到新主（VIP/DNS/连接串）
# 5. 旧主恢复后回归备库（先 pg_rewind 对齐再启动）
pg_rewind --source-server="host=newprimary user=replicator" -D /data/pg19/main
#   前提：主库 wal_log_hints=on 或 checksums 开启（18+ 默认开，天然满足）
#   然后放 standby.signal，启动
```

- 脑裂防范：切换前务必 fence 旧主（断电/断网/stonith）；无自动化时宁可停机确认。
- **推荐直接上 Patroni**（etcd/consul 做 DCS）：自动 failover、pg_rewind 重入、参数集中管理；repmgr 是另一选择；手工切换只适合低要求场景。
- 17+ `pg_createsubscriber`：把物理备库**原地转逻辑订阅者**（大库搬迁利器），18 增强 `--all`/`--clean`/`--enable-two-phase`。

### 3.5 逻辑复制（发布/订阅）运维要点

```sql
-- 发布端
CREATE PUBLICATION pub_all FOR ALL TABLES;            -- 19: ... EXCEPT (TABLE t_x)
-- 19: CREATE PUBLICATION pub_seq FOR ALL SEQUENCES;  -- 序列值也可复制了
-- 15+: 行列过滤  CREATE PUBLICATION p1 FOR TABLE t WHERE (region='cn') (id, name);

-- 订阅端
CREATE SUBSCRIPTION sub CONNECTION 'host=pub port=5432 dbname=app user=sub_user'
  PUBLICATION pub_all
  WITH (copy_data=true, create_slot=true);
-- 18 起 streaming 默认 parallel（大事务流式并行 apply）
```

前提与限制（运维必背）：
- 订阅端 worker：`max_logical_replication_workers`(4) + `max_sync_workers_per_subscription`(2)，占 max_worker_processes。
- 发布端连接需要表 SELECT 权限；无主键表要 `REPLICA IDENTITY FULL` 才能同步 UPDATE/DELETE。
- **DDL 不复制**（加列要两端配合）；**大对象不复制**；TRUNCATE 可复制。
- 冲突处理：apply 冲突会**阻塞该订阅**，看日志 + `pg_stat_subscription_stats`（19 新增 update_deleted 等列；19 的 `retain_dead_tuples`/`max_retention_duration` 支撑冲突检测与保留上限）。
- 19：`wal_level=replica` 下**动态启用**逻辑复制（免重启降 wal_level 折腾）；实际级别 `SHOW effective_wal_level;`。
- 19：序列复制补齐（`REFRESH SEQUENCES` / `pg_get_sequence_data()`）→ 在线迁移时序列不再是手工 setval 收尾（见系列 03 第 3.3 节）。
- 18：`idle_replication_slot_timeout`、`max_active_replication_origins`（origin 活动数与槽解耦）。
- 16+：**可从备库建逻辑订阅**（发布库读压力分流）。

### 3.6 集群工具生态速览

| 工具 | 定位 | 备注 |
|------|------|------|
| Patroni | 自动 HA（DCS: etcd/consul） | 生产标准选择；watchdog 防脑裂 |
| repmgr | HA + 监控 | EDB 维护 |
| pgpool-II | 连接池 + 负载均衡 + HA | 功能多、坑多，慎用负载均衡 |
| PgBouncer | 纯连接池 | 与 Patroni 搭配标配 |
| pgBackRest | 备份/恢复 | 见本篇 2.5 节 |
| pg_createsubscriber | 物理备库转逻辑订阅 | 17+，迁移利器 |
| pg_failover_slots | 逻辑槽故障转移 | 第三方， Patroni 配套 |

---

## 4. 监控与巡检

### 4.1 核心告警指标与阈值表

| 指标 | 警告 | 严重 | SQL/来源 |
|------|------|------|----------|
| 连接使用率 | 80% | 95% | `SELECT count(*) FROM pg_stat_activity;` vs max_connections |
| 复制延迟（字节） | 100MB | 1GB | `pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)` |
| 复制延迟（时间） | 30s | 5min | 备库 `now() - pg_last_xact_replay_timestamp()` |
| 槽保留 WAL | 10GB | 50GB | pg_replication_slots restart_lsn 差值 |
| XID 年龄（wraparound） | 5亿 | 10亿 | `max(age(datfrozenxid)) FROM pg_database` |
| 归档失败 | >0 新增 | 持续 | `pg_stat_archiver.failed_count/last_failed_time` |
| 磁盘：pg_wal 分区 | 80% | 90% | OS 层 |
| 磁盘：数据分区 | 80% | 90% | OS 层 |
| 临时文件激增 | 日环比 ×2 | - | `pg_stat_database.temp_bytes` |
| 长事务 | >1h | >4h | pg_stat_activity.xact_start |
| idle in transaction | >15min | >1h | state='idle in transaction' |
| 死元组比例（核心表） | >20% | >50% | pg_stat_user_tables.n_dead_tup/reltuples |
| 缓存命中率趋势 | <97% | <90% | pg_statio 系（趋势指标，不是绝对） |
| 锁等待数量 | >10 持续 5min | - | pg_locks + pg_blocking_pids |
| 校验和错误 | 任意 | 任意 | 日志 `page ... checksum mismatch` → 立即处理 |

### 4.2 常用巡检 SQL 工具箱

```sql
-- 连接画像
SELECT state, count(*), max(now()-state_change) FROM pg_stat_activity
WHERE pid<>pg_backend_pid() GROUP BY state;

-- 长事务 / 悬挂事务
SELECT pid, usename, now()-xact_start AS xact_age, state, left(query,80)
FROM pg_stat_activity WHERE xact_start < now()-interval '1 hour'
ORDER BY xact_age DESC;

-- 阻塞链（谁卡谁）
SELECT pid, pg_blocking_pids(pid) AS blocked_by, wait_event_type, left(query,60)
FROM pg_stat_activity WHERE cardinality(pg_blocking_pids(pid)) > 0;

-- XID 年龄：库级
SELECT datname, age(datfrozenxid) FROM pg_database ORDER BY 2 DESC;
-- 表级 Top10
SELECT c.oid::regclass AS table, age(c.relfrozenxid) AS xid_age
FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE relkind IN ('r','m','t') AND n.nspname NOT IN ('pg_catalog','information_schema')
ORDER BY 2 DESC LIMIT 10;

-- 复制槽保留
SELECT slot_name, active,
       pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS retained
FROM pg_replication_slots WHERE restart_lsn IS NOT NULL;

-- 归档器健康
SELECT archived_count, failed_count, last_failed_wal, last_failed_time
FROM pg_stat_archiver;

-- 表膨胀抽样估算（contrib: pgstattuple）
CREATE EXTENSION IF NOT EXISTS pgstattuple;
SELECT c.oid::regclass AS table_name, a.approx_free_percent
FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE relkind='r' AND n.nspname NOT IN ('pg_catalog','information_schema')
CROSS JOIN LATERAL pgstattuple_approx(c.oid) a
ORDER BY a.approx_free_percent DESC LIMIT 10;

-- I/O 统计（16+，18 起列变更：read_bytes/write_bytes/extend_bytes）
SELECT object, context, reads, read_bytes, writes, write_bytes, extends
FROM pg_stat_io WHERE reads>0 OR writes>0 ORDER BY read_bytes DESC;

-- checkpoint 行为（17 拆分出 pg_stat_checkpointer；18 加 num_done/slru_written）
SELECT num_timed, num_requested, num_done, write_time, sync_time
FROM pg_stat_checkpointer;   -- num_requested 高 = 手动/全量备份在强推 checkpoint
```

### 4.3 pg_stat_statements 与 auto_explain

```ini
# postgresql.conf（shared_preload 需重启）
shared_preload_libraries = 'pg_stat_statements,auto_explain'
pg_stat_statements.track = all
pg_stat_statements.max = 10000
auto_explain.log_min_duration = '3s'
auto_explain.log_analyze = on
auto_explain.log_buffers = on
```

```sql
CREATE EXTENSION pg_stat_statements;
-- Top 10 耗时 SQL
SELECT calls, round(total_exec_time::numeric/1000,1) AS total_s,
       round(mean_exec_time::numeric,1) AS mean_ms, rows,
       left(query,100) AS query
FROM pg_stat_statements ORDER BY total_exec_time DESC LIMIT 10;
```

- 18：queryid 计算变化 → 升级后语句重新分组；18 起 `EXPLAIN ANALYZE` 默认带 BUFFERS。
- 19：pg_stat_statements 区分 generic/custom plan 计数；`pg_plan_advice`/`pg_stash_advice` 可锁定问题 SQL 的执行计划。
- 定期 `pg_stat_statements_reset()`（如每周），配合报表留档。

### 4.4 wraparound（XID 回卷）数学与监控

- XID 32 位，比较按 2^31 窗口回卷；`VACUUM FREEZE` 把旧行标记 FrozenXID 延长寿命。
- 阈值链：表级 `vacuum_freeze_table_age`(1.5亿) → 激进清理；库级 `autovacuum_freeze_max_age`(2亿) → 强制 anti-wraparound vacuum（即使关 autovacuum 也会跑）。
- 日志告警：剩余 XID 距回卷点 1 亿开始（19 从 4000 万提前，警告同时发客户端与日志）；剩 **300 万**时**拒绝分配新 XID，库变只读**——这是最严重等级的生产事故。
- 监控经验阈值：`age(datfrozenxid)` 警告 5 亿 / 严重 10 亿（远早于系统自警的 1 亿剩余，留出处理窗口）；单项长尾看 8.2 的表级 Top10。
- 19 的 autovacuum 评分系统会让 freeze 类清理优先级更合理；`pg_stat_autovacuum_scores` 可查。

### 4.5 巡检清单（固化成脚本/cron）

**每日（自动）**：连接数、复制延迟、槽保留、归档失败、磁盘水位、错误日志关键字（checksum/FATAL/PANIC）。
**每周（自动+人工复核）**：Top SQL 报表（pgBadger/pg_stat_statements）、死元组比例、长事务清单、备份校验结果。
**每月**：PITR 恢复演练、表膨胀 Top10、XID 年龄趋势、密码/证书有效期、小版本补丁评估。
**每季**：pg_upgrade/大版本策略评审、pg_hba/权限审计、DR 桌面推演。

---

## 5. 日常维护

### 5.1 VACUUM / FREEZE 原理速记

- MVCC：UPDATE/DELETE 留死元组；VACUUM 把死元组空间标记可复用（页内直接复用 + 登记进空闲空间映射 FSM）（**不归还 OS**，文件缩小只有 truncate 尾部空页一种情况）。
- 18 起 `vacuum_truncate` 控制是否截断尾页（默认 on；频繁截断抖动场景可关）。
- 18 起有 eager freezing（全可见页提前冻结）；19 起查询扫描也可标记 all-visible → 死元组更少、索引扫描更快。
- `VACUUM (VERBOSE, ANALYZE) t;` 看进度 `pg_stat_progress_vacuum`。
- 索引清理：默认 on；`INDEX_CLEANUP=off` 应急跳过。

### 5.2 表膨胀治理

```sql
-- 在线重建索引（不锁写）
REINDEX INDEX CONCURRENTLY idx_name;
REINDEX SCHEMA CONCURRENTLY app_schema;

-- 19 新增：REPACK 取代 VACUUM FULL/CLUSTER，在线、不阻塞读写
REPACK TABLE big_t;
REPACK TABLE big_t CONCURRENTLY;   -- 无阻塞版本
-- 进度：pg_stat_progress_repack（19 新增视图，覆盖 REPACK/CLUSTER/VACUUM FULL）
-- 老版本等价物：VACUUM FULL（锁全表）或 pg_repack 扩展（第三方）
```

- 判断该不该做：pgstattuple_approx 的 free_percent + 表业务量（见本篇 4.2 节）；别盲目定期 VACUUM FULL。
- 19 的 `max_repack_replication_slots`：REPACK 期间 WAL 产出的槽位保护。

### 5.3 统计信息例行

```bash
# 例行（低峰）：全库 ANALYZE 分阶段
vacuumdb --all --analyze-in-stages -j 4
# 找缺统计的表（18+，超级用户）
vacuumdb --all --missing-stats-only --analyze-in-stages
```

- 18 起 `VACUUM/ANALYZE` 默认含继承子表（旧行为用 `ONLY`）。
- pg_upgrade（18+）已保留统计信息；dump/restore 路径后必须跑 analyze-in-stages。

### 5.4 分区维护

- 声明式分区：`PARTITION BY RANGE/LIST/HASH`；分区裁剪需查询条件命中分区键。
- 例行：预建未来分区 + 分离过期分区（`DETACH PARTITION ... CONCURRENTLY`，14+）。
- 工具：pg_partman（自动建/删分区 + retention）。
- 大分区表维护注意：分区级 autovacuum 参数可按表设置；跨分区 UPDATE = DELETE+INSERT。
