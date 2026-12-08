---
title: "PostgreSQL 19（01）：部署与核心配置"
date: 2026-12-03T13:00:00+08:00
draft: false
description: "版本与支持策略、安装（PGDG/Docker/源码编译 loong64）、文件布局与 initdb 关键决策、服务管理与多版本共存、OS 与文件系统基线（sysctl/大页/NUMA）、核心配置手册（内存/WAL/checkpoint/连接/PgBouncer/优化器/autovacuum/日志/AIO）。"
tags: ["PostgreSQL", "部署", "配置调优"]
series: "PostgreSQL 19 运维"
---

> PostgreSQL 19.0 于 2026-11-19 发布，14 已 EOL、15~19 在支持期内。本手册以 **PG 19 为基准**，覆盖裸机/Docker/K8s 三种部署形态。依据 postgresql.org 官方文档与 Release Notes、PostGIS 官方手册、CloudNativePG 官方文档（核实日期 2026-12-03；版本基准 PG 19.0 / PostGIS 3.7.0 / CNPG v1.30.2），所有版本变化处均标注起始版本。
>
> **本系列**：[01 部署与核心配置](/posts/postgres-01-deploy/) · [02 安全、备份与高可用](/posts/postgres-02-ops/) · [03 GIS、容器化与升级故障](/posts/postgres-03-scale/) · [04 故障排查实战](/posts/postgres-04-troubleshoot/)

## 1. 版本与支持策略

### 1.1 当前受支持版本（2026-12-03）

| 大版本 | 最新小版本 | 首次发布 | EOL |
|--------|-----------|----------|-----|
| 19 | 19.0 | 2026-11-19 | 2031-11-19 |
| 18 | 18.7 | 2025-09-25 | 2030-11-14 |
| 17 | 17.12 | 2024-09-26 | 2029-11-08 |
| 16 | 16.16 | 2023-09-14 | 2028-11-09 |
| 15 | 15.20 | 2022-10-13 | 2027-11-11 |

- **14 已 EOL**（最终版本 14.25，2026-11-12），生产环境必须先升 15+。
- 每个大版本支持 **5 年**；新大版本 **每年一次**；小版本 **至少每季度一次**（严重安全漏洞随时加急）。
- **小版本升级** = 停库 + 换二进制 + 启动，**无 dump/restore**；官方要求始终运行所在大版本的最新小版本。

### 1.2 版本号规则

- 10 起：第一位是大版本（19 → 20）；小版本是最后一位（19.0 → 19.1）。
- 判断当前版本：`psql --version` / `SELECT version();` / `SHOW server_version;`

### 1.3 对运维的版本节奏要求

- 新大版本发布后 **不建议立即上生产**：等 1~2 个小版本（即 .1/.2）再评估。
- 季度小版本含安全修复，应纳入常规变更窗口；小版本升级前看 release notes 是否涉及本环境用的扩展。
- 复制环境下升级小版本：**先备后主**（备机新二进制可读旧版本 WAL 流，反之不行）。

---

## 2. 部署

### 2.1 安装方式选型

| 方式 | 适用 | 优点 | 缺点 |
|------|------|------|------|
| PGDG apt/yum 仓库 | 生产 Linux 首选 | 跟随官方小版本、systemd 集成、多版本共存 | 需加第三方源 |
| 官方 Docker 镜像 | 容器化/K8s | 干净、版本固定 | 持久卷、参数注入方式要懂 |
| 二进制 tarball（EDB 提供） | 无 root、快速验证 | 免编译 | 无 systemd 单元 |
| 源码编译 | 特殊平台（如 loong64）、要 io_uring | 完全可控 | 自维护升级 |
| 发行版自带的 postgresql | 不推荐 | 免配置 | 版本旧、滞后 |

### 2.2 Debian/Ubuntu（PGDG）完整流程

```bash
# 1. 安装 PGDG 仓库（官方脚本自动配源 + 签名）
sudo apt update
sudo apt install -y curl ca-certificates gnupg postgresql-common
sudo /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh

# 2. 安装指定大版本
sudo apt install -y postgresql-19 postgresql-client-19

# 3. 常用配套包（按需）
sudo apt install -y postgresql-contrib-19     # contrib 扩展
sudo apt install -y postgresql-19-postgis-3 postgresql-19-postgis-3-scripts  # GIS，见系列 03 第 1 章
sudo apt install -y pgloader pgbackrest       # 工具

# 4. 服务
sudo systemctl enable --now postgresql@19-main
pg_lsclusters                                  # 查看集群状态
pg_ctlcluster 19 main start|stop|restart|reload|status
```

Debian 概念：一个"集群"= 一个 PGDATA 实例，命名 `<版本>-<名称>`（默认 19-main）。

### 2.3 RHEL/Rocky/Alma（PGDG）

```bash
# 1. 装 PGDG repo（EL9 x86_64 示例；aarch64 换 EL-9-aarch64）
sudo dnf install -y \
  https://download.postgresql.org/pub/repos/yum/reporpms/EL-9-x86_64/pgdg-redhat-repo-latest.noarch.rpm

# 2. 关闭发行版自带 postgresql 模块（EL8/EL9 需要）
sudo dnf -qy module disable postgresql

# 3. 安装并初始化
sudo dnf install -y postgresql19-server postgresql19-contrib
sudo dnf install -y postgis37_19   # GIS（命名规则 postgis<3.x minor>_<PG major>，见系列 03 第 1 章）
sudo /usr/pgsql-19/bin/postgresql-19-setup initdb
sudo systemctl enable --now postgresql-19
```

### 2.4 Docker

```bash
docker run -d --name pg19 \
  -e POSTGRES_PASSWORD=changeme \
  -e POSTGRES_DB=app \
  -v pg19data:/var/lib/postgresql \
  -p 5432:5432 \
  postgres:19
```

- **18 起镜像布局变更**：PGDATA 改为 `/var/lib/postgresql/<major>/docker`、卷挂 `/var/lib/postgresql`（好处：跨大版本升级可沿用卷跑 `pg_upgrade --link`）；**17 及以前镜像必须挂 `/var/lib/postgresql/data`**，挂错位置数据不持久。
- 配置注入：`-c shared_buffers=2GB` 追加在镜像名后；`POSTGRES_INITDB_ARGS` 传 initdb 参数。
- 生产建议：固定 `postgres:19.x` 小版本 tag，而不是 `19` 浮动 tag。
- 单机 Docker 的完整生产实践（compose 模板、备份、升级流程）见系列 03 第 2 章。

### 2.5 源码编译（loong64 等无官方包平台）

```bash
# 依赖：gcc (C11)、make、meson (>=0.57.2)、readline/bzip2/zlib/icu 开发包
# 19 起要求 C11；AIO 的 io_uring 后端需 liburing
./configure --prefix=/usr/local/pgsql-19 \
  --with-icu --with-openssl --with-liburing
make -j$(nproc) && sudo make install
# 或 Meson（现在的主流构建系统）
meson setup build -Dprefix=/usr/local/pgsql-19
ninja -C build && sudo ninja -C build install
```

- loong64 注意：无 PGDG 包，走源码；龙芯生态可用 lcr.loongnix.cn 容器底座；纯解释型低性能问题不存在于 PostgreSQL 本身（原生编译），但建议 `make -j` 后跑 `make check` 验证。
- 编译后手动 initdb + 自写 systemd unit，升级小版本需重编重装。

### 2.6 文件布局速查

| 内容 | Debian/PGDG | RHEL/PGDG |
|------|-------------|-----------|
| 二进制 | /usr/lib/postgresql/19/bin | /usr/pgsql-19/bin |
| 配置 | /etc/postgresql/19/main/ | PGDATA 内 |
| 数据 | /var/lib/postgresql/19/main | /var/lib/pgsql/19/data |
| 日志 | /var/log/postgresql/ | PGDATA/log |

PGDATA 内部（运维必须认识）：

```
PGDATA/
├── postgresql.conf        主配置
├── postgresql.auto.conf   ALTER SYSTEM 写入（勿手改，优先级高于 .conf）
├── pg_hba.conf            客户端认证（改后 reload 即生效）
├── pg_ident.conf          证书/系统用户映射
├── pg_hosts.conf          （19 起）服务端 SNI 主机名/密钥对
├── PG_VERSION             大版本号，防止跨版本误启
├── base/                  各数据库文件（OID 命名）
├── pg_wal/                WAL 段（16MB/段）——磁盘满高危区
├── pg_wal/archive_status/ 归档状态标记
├── pg_replslot/           复制槽
├── pg_tblspc/             表空间符号链接
├── log/                   logging_collector 日志
├── postmaster.pid         运行中的锁文件（删它=自杀）
└── global/                集群级元数据（pg_control 在 base 外的 global/）
```

诊断工具：`pg_controldata $PGDATA`（看 checkpoint、XID 状态、checksum 状态、19 起含 effective_wal_level）。

### 2.7 initdb 关键决策（建库时定，改起来最痛）

```bash
sudo -u postgres /usr/lib/postgresql/19/bin/initdb \
  -D /data/pg19/main \
  --encoding=UTF8 \
  --locale-provider=icu --icu-locale=zh-Hans-x-icu \
  -A scram-sha-256 --pwfile=/tmp/pgpw \
  --waldir=/data/pg19/wal
```

逐项说明：

1. **Encoding**：统一 UTF8，避免历史编码坑（19 已删除 MULE_INTERNAL）。
2. **Locale provider 三选一**（影响排序/大小写规则，事后难换）：
   - `libc`：默认，跟随 OS；**glibc 大版本升级可能导致索引损坏**（2.28 事件），OS 升级后需 `REINDEX` 受影响索引；
   - `icu`：**推荐新库使用**，排序规则独立于 OS 升级；注意 18/19 的 FTS/pg_trgm 索引依赖集群默认 collation provider，非 libc 集群大版本升级后要 reindex（见系列 03 第 3.4 节）；
   - `builtin`（17+）：内置 C 规则，最快、无本地化，纯 ASCII 场景可用。
3. **Data checksums**：**18 起 initdb 默认开启**（老版本需 `--data-checksums`）。开启代价约 1~2% 写入开销，换来页面级损坏检测，**建议保持开启**。17 前的库若没开，可离线用 `pg_checksums --enable` 补开（见系列 03 第 3.4 节）。
4. **--waldir**：WAL 放独立盘/分区，与数据盘 IO 隔离（事后可用符号链接迁移）。
5. **-A scram-sha-256**：initdb 阶段就拒绝 trust/md5，免得后续补。

### 2.8 服务管理命令

| 操作 | 命令 |
|------|------|
| 启停 | `systemctl start/stop/restart postgresql@19-main` |
| 只重载配置 | `systemctl reload ...` 或 `pg_ctlcluster 19 main reload`（不断连接） |
| 优雅停止 | `pg_ctl stop -m fast`（回滚断开活动事务，等长事务会卡） |
| 智能停止 | `-m smart`（等所有连接主动退出，几乎不用于生产） |
| 立即停止 | `-m immediate`（下次启动走崩溃恢复，仅最后手段） |
| 提升备库 | `pg_ctl promote` / `SELECT pg_promote();` |
| 在线 | `pg_isready -h 127.0.0.1 -p 5432` |

停库顺序排障：`fast` 卡住 = 有长事务/活动复制，先查 `pg_stat_activity`。

### 2.9 多版本共存

- Debian：直接装两个大版本包，`pg_lsclusters` 管理；端口错开（5432/5433）。
- 同机多实例：systemd 模板单元 `postgresql@19-main`、`postgresql@19-report`，各自 PGDATA/conf。
- 卸载旧版本前确认 `pg_lsclusters` 里旧集群已 drop（`pg_dropcluster 18 main`）。

---

## 3. 操作系统与文件系统

### 3.1 sysctl 基线（专用数据库机）

```bash
# /etc/sysctl.d/99-postgres.conf
vm.overcommit_memory = 2          # 禁止内存过量提交，防 OOM 杀 postmaster
vm.overcommit_ratio = 90          # 专用机经验值（含 PG + OS 的 RSS 估算）
vm.swappiness = 1                 # 尽量不换出
vm.dirty_background_bytes = 268435456   # 256MB，平滑刷盘
vm.dirty_bytes = 1073741824             # 1GB
vm.min_free_kbytes = 262144       # 256MB，留内核水线
kernel.sched_autogroup_enabled = 0
net.core.somaxconn = 4096
```

`sysctl --system` 生效。PG 12+ 主共享内存用 mmap/匿名内存，不再依赖 SYSV shmmax 配置。

### 3.2 大页（Huge Pages）

```bash
# 计算需要的 2MB 大页数：shared_buffers / 2MB，加 10% 余量
# 例：shared_buffers=64GB → 约 35000 页
sysctl -w vm.nr_hugepages=35000
```

`postgresql.conf`：`huge_pages = try`（自动检测，分配不足则回退）。收益：减少 TLB miss、避免大 shared_buffers 碎片化。建议 shared_buffers ≥ 8GB 的机器启用，写入 `/etc/default/grub` 或 systemd 挂载固化。

### 3.3 文件系统与磁盘布局

| 项 | 建议 |
|----|------|
| 文件系统 | **XFS**（支持 reflink，可配合 `pg_upgrade --clone` 秒级克隆） |
| WAL 独立盘 | pg_wal 单独 NVMe/分区，避免 checkpoint 刷盘与 WAL 写竞争 |
| 表空间 | 大表可拆表空间到不同盘（注意 pg_basebackup 跨盘映射 -T） |
| RAID | RAID10 > RAID5/6（写放大）；WAL 可 RAID1 |
| NFS | 官方不支持作为 PGDATA（除非严格满足 fsync 语义），避免 |
| 回写 barrier | 保持默认开启（数据安全优先） |
| IO 调度 | NVMe 用 `none`/`mq-deadline` |

### 3.4 NUMA / THP / systemd

- 多路服务器：`numactl --interleave=all` 启动 postmaster，或 BIOS 设 NUMA interleave，避免单节点内存耗尽。
- **透明大页（THP）设 `madvise` 或 `disable`**：PG 自管大页，THP 引入不可预测延迟。
- systemd 覆盖（可选）：`systemctl edit postgresql@19-main` 设 `LimitNOFILE=65536`、`OOMScoreAdjust=-1000`（配合 vm.overcommit_memory=2 后通常不需要）。

---

## 4. 核心配置手册（GUC 逐域）

### 4.0 配置体系与生效方式

| 层级 | 优先级 | 说明 |
|------|--------|------|
| 会话 `SET` | 最高 | 连接内有效 |
| `ALTER ROLE/DATABASE ... SET` | 次之 | 登录/连接时生效 |
| postgresql.auto.conf（ALTER SYSTEM） | 再次 | `ALTER SYSTEM SET x='y'; SELECT pg_reload_conf();` |
| postgresql.conf | 最低 | 手工管理 |

- 查生效值与来源：`SELECT name, setting, source, pending_restart FROM pg_settings WHERE name LIKE ...;`
- `pending_restart=true` = 改了但需重启才生效（只对 postmaster 级参数）。
- `context = postmaster` → 需重启；`sighup` → reload 生效；`superuser/backend` → 会话级即可。

### 4.1 内存（公式驱动）

| 参数 | 默认 | 建议与公式 |
|------|------|-----------|
| shared_buffers | 128MB | 物理内存 25%；≤ 8GB 收益递减，专用大内存机 16~64GB |
| effective_cache_size | 4GB | shared_buffers + OS page cache 估算 ≈ 总内存 50~75%，只影响优化器 |
| work_mem | 4MB | 单排序/哈希节点上限。**总占用 ≈ work_mem × 每查询节点数 × 并发**。OLTP 建议 8~32MB，个别分析会话 `SET LOCAL work_mem='1GB'` |
| hash_mem_multiplier | 2.0 | 哈希节点可用 work_mem × 此值（13 引入默认 1.0，15 起默认 2.0） |
| maintenance_work_mem | 64MB | VACUUM/CREATE INDEX 用；给 512MB~2GB。`autovacuum_work_mem=-1` 表示沿用（可单独压低防 worker 吃满内存） |
| temp_buffers | 8MB | 临时表缓存，一般不动 |
| huge_pages | try | 见本篇 3.2 节 |

内存排障公式：`max_connections × (work_mem × 3 + temp_buffers) + maintenance_work_mem × autovacuum_max_workers + shared_buffers < RAM`（粗算）。

### 4.2 WAL 与 checkpoint

| 参数 | 默认 | 说明 |
|------|------|------|
| wal_level | replica | logical（逻辑复制/17 前）或 replica；19 起逻辑复制可在 replica 下动态启用，实际级别看 `SHOW effective_wal_level;`（19） |
| wal_buffers | -1(≈16MB) | 自动 = shared_buffers/32，上限一个 WAL 段 |
| max_wal_size | 1GB | **软上限**，写入重的库直接 8~32GB；太小会导致频繁 checkpoint |
| min_wal_size | 80MB | 回收下限 |
| checkpoint_timeout | 5min | 建议 15min（ reducing full-page-write 频率） |
| checkpoint_completion_target | 0.9 | checkpoint 在超时周期的 90% 内匀速刷完（14+ 默认 0.9） |
| full_page_writes | on | **必须保持 on**（防断电页撕裂） |
| wal_compression | off | 建议 `lz4`/`zstd`（15+ 可选算法）；19 起 `on` 自动选最优 |
| wal_log_hints | off | 备库配合 pg_rewind 需要（或开 checksums 即可 rewind） |
| archive_mode / archive_command | off | PITR 基础，命令失败会重试堆积——**必须监控 pg_stat_archiver** |

checkpoint 数学：`max_wal_size` 是**软上限**（预计达到就触发 checkpoint，超时按 `checkpoint_timeout` 强制）；FPW（全页写）意味着 checkpoint 后每块首次修改都记整页 → checkpoint 越频繁 WAL 产出越多。日志出现 `checkpoints are occurring too frequently` = max_wal_size 偏小或写入突增。

### 4.3 连接与并发（含 PgBouncer）

| 参数 | 默认 | 说明 |
|------|------|------|
| max_connections | 100 | 每个 backend 进程 ≈ 数 MB 起步；**300+ 建议上连接池而不是加大** |
| superuser_reserved_connections | 3 | 留给管理 |
| reserved_connections | 0 | 16+：预定义角色 pg_use_reserved_connections 的槽 |
| max_worker_processes | 8 | 集群总后台进程上限 |
| max_parallel_workers | 8 | 并行 worker 总数（≤ max_worker_processes） |
| max_parallel_workers_per_gather | 2 | 单查询并行度，OLTP 建议 0~2 |
| max_parallel_maintenance_workers | 2 | CREATE INDEX 并行 |
| max_wal_senders | 10 | 流复制发送端 |
| max_replication_slots | 10 | 物理+逻辑槽总数（19 另有 max_repack_replication_slots） |
| autovacuum_max_workers | 3 | 18 起运行时可改（配合 autovacuum_worker_slots） |
| idle_in_transaction_session_timeout | 0 | **建议 15min~1h**：杀掉悬挂事务（防 vacuum 阻塞/膨胀） |
| idle_session_timeout | 0 | 14+，按需 |
| statement_timeout / lock_timeout | 0 | 建议在 ROLE/DB 级给应用设（如 30s/5s），全局别一刀切 |
| transaction_timeout | 0 | 17+ |

### PgBouncer 最小生产配置（/etc/pgbouncer/pgbouncer.ini）

```ini
[databases]
app = host=127.0.0.1 port=5432 dbname=app

[pgbouncer]
listen_addr = 0.0.0.0
listen_port = 6432
auth_type = scram-sha-256
auth_file = /etc/pgbouncer/userlist.txt   ; "user" "SCRAM-SHA-256$..."
; 或 auth_query = SELECT usename, passwd FROM pg_shadow WHERE usename=$1（用专用低权用户）
pool_mode = transaction
max_client_conn = 2000
default_pool_size = 25                    ; 每库每用户到 PG 的真实连接数
reserve_pool_size = 5
max_prepared_statements = 200             ; 1.21+，transaction 模式下支持预备语句
server_reset_query = DISCARD ALL
log_connections = 1
stats_period = 60
```

- `transaction` 模式注意：SET/临时表/游标跨事务失效；用 `max_prepared_statements`（1.21+）解决 JDBC/驱动预备语句。
- 三个 pool mode：session（最兼容）、transaction（吞吐最好）、statement（激进，少用）。
- 观测：连 pgbouncer 库执行 `SHOW POOLS; SHOW STATS;`。

### 4.4 优化器成本参数

| 参数 | 默认 | 建议 |
|------|------|------|
| random_page_cost | 4.0 | SSD/NVMe 设 1.1；机械盘保持 4 |
| seq_page_cost | 1.0 | 基准，不动 |
| effective_io_concurrency | 16（18 起，此前 1） | 预读并发；机械盘 1~2 |
| maintenance_io_concurrency | 16（18 起） | 维护操作预读 |
| default_statistics_target | 100 | 复杂查询列设 200~500（列级 `ALTER TABLE ... ALTER COLUMN ... SET STATISTICS`） |
| jit | **off（19 起默认关闭）** | 分析型大查询集群手动 `jit=on`（配合 jit_above_cost）；OLTP 不开 |
| enable_self_join_elimination | on（18 新增） | 优化器自动消掉多余自连接 |
| enable_distinct_reordering | on（18 新增） | DISTINCT 排序优化 |

### 4.5 autovacuum 深度（最重要的后台机制）

**触发公式**（每表）：
```
dead tuples > autovacuum_vacuum_threshold(50)
            + autovacuum_vacuum_scale_factor(0.2) × reltuples
insert 触发（索引膨胀防护，13+）:
  inserts > autovacuum_vacuum_insert_threshold(1000)
          + autovacuum_vacuum_insert_scale_factor(0.2) × reltuples
analyze 触发:
  变更 > autovacuum_analyze_threshold(50) + autovacuum_analyze_scale_factor(0.1) × reltuples
```
- 大表 0.2 比例太钝（1 亿行表要 2000 万死元组才触发）→ **对核心大表按表覆盖**：
  ```sql
  ALTER TABLE big_t SET (autovacuum_vacuum_scale_factor=0.01, autovacuum_analyze_scale_factor=0.005);
  ```
- 18 新增 `autovacuum_vacuum_max_threshold`：给触发条件加**绝对上限**，防止巨型表久不清理；`autovacuum_worker_slots` 使 `autovacuum_max_workers` **运行时可调**（免重启）。
- 19 新增 **评分系统**：autovacuum 按得分排序处理表（freeze/死元组/analyze 加权），新视图 `pg_stat_autovacuum_scores` 可解释"为什么先 vacuum 那张表"；权重参数 `autovacuum_freeze_score_weight` 等。
- 19 新增 **索引并行清理**：`autovacuum_max_parallel_workers`（全局）+ 表存储参数 `autovacuum_parallel_workers`，大表索引 vacuum 显著提速。注意 19 起 leader/worker 共享 cost-delay 配额，开了 cost_delay 的并行 vacuum 可能变慢。
- 限速参数：`autovacuum_vacuum_cost_delay`（默认 2ms）+ `autovacuum_vacuum_cost_limit`（默认 -1 → vacuum_cost_limit=200）。CPU/IO 富余时：`cost_delay=0` + `cost_limit=2000`，让 autovacuum 全速跑。
- 防_WRAPAROUND_（见系列 02 第 4.1 节）：`autovacuum_freeze_max_age`（默认 2 亿）触发强制 anti-wraparound vacuum，**不可完全关闭**。
- 资源：每 worker 一个 `autovacuum_work_mem`；worker 数建议 `min(物理核数/4, 8)`，不与业务抢 IO 时可更多。
- 监控：`log_autovacuum_min_duration=0` 记录每次（19 起该参数只管 vacuum，analyze 另用 `log_autoanalyze_min_duration`（19 新增））；进度 `pg_stat_progress_vacuum`（19 加 started_by/mode 列）。

### 4.6 日志配置（生产模板）

```ini
logging_collector = on
log_destination = 'jsonlog'        # 15+ 支持 jsonlog，结构化日志好采集
log_directory = 'log'
log_filename = 'postgresql-%a.log'  # 周留转 + log_truncate 覆盖写
log_truncate_on_rotation = on
log_rotation_age = 1d

log_line_prefix = '%m [%p] qid=%x %u@%d %r app=%a '   # 18 起 %L 可加本机 IP
log_min_duration_statement = 1000     # 慢 SQL 阈值 1s（按业务定）
log_lock_waits = on                   # 19 起默认已 on
log_temp_files = 0                    # 记录所有落盘临时文件（内存不足信号）
log_checkpoints = on                  # 15+ 默认 on
log_autovacuum_min_duration = 10s     # 19 起仅覆盖 vacuum
log_autoanalyze_min_duration = 10s    # 19 新增，覆盖 analyze
log_connections = on                  # 18 起支持细分阶段耗时
log_min_messages = warning            # 19 支持 'autovacuum:debug' 式 type:level 细分
```

- 日志分析：**pgBadger** 直接吃 csvlog/jsonlog 出报表；`log_min_duration_statement` 是它的主数据源。
- 采样调低噪音：`log_statement` 保持 `none`（全记 SQL 量太大且泄敏感数据）。

### 4.7 AIO（18 引入 / 19 完善）

```ini
io_method = worker          # 18+ 默认；Linux 新内核+liburing 编译时可用 io_uring（开销更低）
io_combine_limit = 128kB    # 单次合并 IO 大小
effective_io_concurrency = 16
maintenance_io_concurrency = 16
# 19：io_workers 拆为 4 个参数（升级后旧配置必须替换，否则启动报错）
io_min_workers = 3
io_max_workers = 10
io_worker_idle_timeout = 60s
io_worker_launch_interval = 250ms
```

- 观测：视图 `pg_aios`（看当前 AIO 队列）；`EXPLAIN (ANALYZE, IO)`（19 新增）显示查询的异步 IO 活动。
- `io_workers`（18 的旧参数）在 19 **已删除**：`SHOW io_workers` 报错。

### 4.8 常用观测开关

| 参数 | 建议值 | 作用 |
|------|--------|------|
| shared_preload_libraries | 'pg_stat_statements' | 预加载（重启生效） |
| track_io_timing | on | IO 计时（EXPLAIN BUFFERS / pg_stat_io 更准） |
| track_functions | pl | 函数级统计 |
| track_activity_query_size | 2048 | pg_stat_activity 里 query 显示更长 |

---
