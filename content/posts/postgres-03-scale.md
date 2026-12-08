---
title: "PostgreSQL 19（03）：GIS、容器化与升级故障"
date: 2026-12-03T15:00:00+08:00
draft: false
description: "PostGIS 运维（安装/调优/软硬升级/备份）、容器化部署（Docker compose/K8s CNPG：Cluster CR/Pooler/Barman Cloud 备份/镜像目录/禁坑）、升级（小版本/pg_upgrade/逻辑复制在线迁移/升 18 与 19 checklist）、故障处理 Playbook（磁盘满/wraparound/锁堆积/OOM 等）、参考链接、一页速查卡。"
tags: ["PostgreSQL", "PostGIS", "CNPG", "升级"]
series: "PostgreSQL 19 运维"
---

> PostgreSQL 19.0 于 2026-11-19 发布，14 已 EOL、15~19 在支持期内。本手册以 **PG 19 为基准**，覆盖裸机/Docker/K8s 三种部署形态。依据 postgresql.org 官方文档与 Release Notes、PostGIS 官方手册、CloudNativePG 官方文档（核实日期 2026-12-03；版本基准 PG 19.0 / PostGIS 3.7.0 / CNPG v1.30.2），所有版本变化处均标注起始版本。
>
> **本系列**：[01 部署与核心配置](/posts/postgres-01-deploy/) · [02 安全、备份与高可用](/posts/postgres-02-ops/) · [03 GIS、容器化与升级故障](/posts/postgres-03-scale/) · [04 故障排查实战](/posts/postgres-04-troubleshoot/)

## 1. GIS（PostGIS）运维

> 版本基准：**PostGIS 3.7.0**（2026-10 发布），支持 PostgreSQL 14~19。
> 依赖链：PROJ ≥ 6.1（坐标系）、GEOS ≥ 3.10（几何计算，3.15+ 才能吃到全部新函数）、GDAL ≥ 2.4（栅格，3+ 优先）、libxml2、JSON-C（GeoJSON，默认开）、protobuf-c ≥ 1.1（ST_AsMVT 矢量瓦片）、SFCGAL ≥ 1.3.1（三维，可选）、libgmp（拓扑精度，必装）。
> 本质认知：**PostGIS 是 C 库级扩展，库文件版本与 SQL 目录版本要分开看**——这决定了它和普通 contrib 扩展完全不同的升级方式（软升级 vs 硬升级）。

### 1.1 安装

### Debian/Ubuntu（PGDG，首选）

```bash
# 主包 + 命令行工具包（shp2pgsql/raster2pgsql/postgis_restore 在 scripts 包里）
sudo apt install -y postgresql-19-postgis-3 postgresql-19-postgis-3-scripts
# 可选：Java/三维扩展
sudo apt install -y postgresql-19-postgis-java   # JDBC 驱动相关，服务端一般不需要
```

### RHEL/Rocky（PGDG，包名带版本后缀）

```bash
sudo dnf install -y postgis37_19 postgis37_19-client
# 依赖（GEOS/PROJ/GDAL 等）由 EPEL/PGDG 自动带出；EPEL 未启用先装：
sudo dnf install -y epel-release
```

### 源码编译（loong64 等无包平台）

```bash
wget https://download.osgeo.org/postgis/source/postgis-3.7.0.tar.gz
tar xzf postgis-3.7.0.tar.gz && cd postgis-3.7.0
./configure --with-pgconfig=/usr/local/pgsql-19/bin/pg_config
make -j$(nproc) && sudo make install
# loong64 注意：PROJ/GEOS/GDAL 先补齐（龙芯发行版通常版本够；不够时 PROJ 6.1+ 是硬门槛）
```

### 数据库内启用（每个库都要执行）

```sql
CREATE EXTENSION postgis;            -- 核心矢量（含 spatial_ref_sys）
CREATE EXTENSION postgis_topology;   -- 拓扑（可选，建 topology/layer 表）
CREATE EXTENSION postgis_raster;     -- 栅格（可选，3.0 起从核心拆出）
CREATE EXTENSION postgis_sfcgal;     -- 三维算法（可选，需 SFCGAL 库）

-- 验证（版本一条看全）
SELECT postgis_full_version();
--   postgis_extensions_upgrade() 若输出提示 "need upgrade run" 就是要执行 10.3 的软升级
```

- 3.0 起库文件统一命名 `postgis-3`（不带 minor）——**同机同时只能装一个 PostGIS 3 大版本**，这是为 pg_upgrade 方便做的取舍（旧命名需编译期 `--with-library-minor-version`）。
- 升级到 3.x 后不再需要 raster 的可 `DROP EXTENSION postgis_raster;`。

### 1.2 配置调优（PostGIS 官方手册 3.1/3.2 章原文要点）

地理数据大（几何行几百 KB 起步、栅格更大），**内存类参数对 PostGIS 比一般负载更敏感**：

```ini
# 启动级（重启生效）
constraint_exclusion = partition       # 按分区切查询时的老参数，声明式分区表基本可不管
shared_buffers = 25%~40% RAM           # 官方对 PostGIS 的建议比通用场景激进
max_worker_processes = 16              # 给并行留槽位

# 运行级（reload 即可，对新连接生效）
work_mem = '256MB'                     # 官方示例值！空间排序/ST_Buffer/聚合很吃它
maintenance_work_mem = '1GB'           # 官方示例值！GIST 索引构建直接受益
max_parallel_workers_per_gather = 4    # 官方：ST_Intersects 等关系函数并行可提速 2 倍+
                                       # 需 max_worker_processes ≥ 此值
```

- 并行化是 PostGIS 3 起的免费午餐：`ST_Intersects`/`ST_Distance` 等 R-tree 关系函数支持并行 Gather，多核机器把 `max_parallel_workers_per_gather` 提到核数级别收益明显。
- 按会话临时调大（大批量空间 ETL 场景）：`SET LOCAL work_mem='1GB';`
- 栅格开关（**默认全部禁用**，防 GDAL 驱动滥用）：

```bash
# Debian/PGDG 布局：写 /etc/postgresql/19/main/environment（环境变量方式）
POSTGIS_ENABLE_OUTDB_RASTERS=1
POSTGIS_GDAL_ENABLED_DRIVERS="GTiff PNG JPEG"   # 白名单驱动；ENABLE_ALL 打开全部
# 重启生效。等价 GUC（postgresql.auto.conf）：
#   postgis.enable_outdb_rasters = true
#   postgis.gdal_enabled_drivers = 'GTiff PNG JPEG'
```

- out-of-db 栅格（rast 外部文件引用）默认禁用，不栅格化大图就不用开。
- 索引：空间列必建 GIST：`CREATE INDEX ON t USING GIST (geom);`（19 的 `REINDEX ... CONCURRENTLY` 和 `REPACK` 对空间表同样适用；GIST 索引膨胀可用 `pageinspect` 的 gist 页函数看）。

### 1.3 升级：软升级 vs 硬升级（PostGIS 特有，官方 3.4 章流程）

**判断口径**：先看 `SELECT postgis_full_version();`——`lib` 开头的是库版本（换二进制包就走一步），`XXXX` 是 SQL 目录版本（决定能不能软升级）。小版本/bugfix 走**软升级**；对象内部存储格式变化（跨大版本如 3.3→3.7 有存储格式变化时）或软升级路径不存在时走**硬升级**。升级前永远先 `pg_dump -Fc` 一份。

### 软升级（扩展方式，在线执行，分钟级）

```sql
-- 装好新库文件包后，每个 PostGIS 库执行：
SELECT postgis_extensions_upgrade();
-- 它会自动处理 postgis / topology / raster / sfcgal 及打散的跨扩展对象

-- 2.5 遗留库两步走（先 ALTER 再 upgrade，把 legacy raster 对象折回主扩展）：
ALTER EXTENSION postgis UPDATE;
SELECT postgis_extensions_upgrade();

-- 多版本并存、不想升到最新时指定版本：
ALTER EXTENSION postgis UPDATE TO "3.7.0";
ALTER EXTENSION postgis_topology UPDATE TO "3.7.0";
```

- 报 `No migration path defined for …` → 该版本没有软升级路径，**必须走硬升级**。
- 报 `Version "x" of extension "postgis" is already installed` → 已是最新，忽略。

### 硬升级（dump/reload，官方确切流程）

```
1. pg_dump -h localhost -U postgres -Fc -b -v -f olddb.backup olddb   # -b 含大对象
2. 新库 CREATE DATABASE newdb;  CREATE EXTENSION postgis;（新版本扩展）
3. postgis_restore olddb.backup | psql -h localhost -U postgres newdb 2> errors.txt
   # postgis_restore 会从 dump 里剥离所有旧 PostGIS 对象定义，防重复/防带入废弃对象
4. 检查 errors.txt：视图/函数引用已废弃函数 → 临时 legacy.sql 补齐，改完代码卸载
```

- `spatial_ref_sys` 特殊语义：dump 里的自定义 SRID 行会恢复，但**不会覆盖官方条目**（保证官方修正能传播）；要彻底自定义就新建库时不灌官方 `spatial_ref_sys.sql`。
- SRID 合法域 1~998999：**999000~999999 是内部保留区**，>999999 不能用。非法 SRID 会被 postgis_restore 挪进保留区并告警（`WARNING: SRID 310642222 converted to 999175`），此时该表会丢失 srid 检查约束/主键——正确做法是把自定义 SRID 迁到 910000~910999 区间、`UpdateGeometrySRID` 换列 SRID、删非法行、重建约束：

```sql
ALTER TABLE spatial_ref_sys ADD CONSTRAINT spatial_ref_sys_srid_check CHECK (srid > 0 AND srid < 999000);
ALTER TABLE spatial_ref_sys ADD PRIMARY KEY (srid);
```

### pg_upgrade（PG 大版本升级）与 PostGIS

- **先在新集群装好同版本（或更新）的 PostGIS 二进制包**，再跑 pg_upgrade——pg_upgrade 只搬数据文件，不装扩展库。
- 3.0 起库文件名固定 `postgis-3`，跨 PostGIS 大版本 pg_upgrade 时二进制名不冲突（这是该命名的目的）。
- pg_upgrade 后每个 PostGIS 库跑一次 `SELECT postgis_extensions_upgrade();` 对齐 SQL 目录。
- 自定义 SRID 的库优先考虑 11.3 的逻辑复制双跑而不是 pg_upgrade（spatial_ref_sys 处理更可控）。

### 1.4 备份与日常运维

- 逻辑备份照常 `pg_dump -Fc`；**扩展属表**（`spatial_ref_sys`/`topology`/`layer`）只随所属扩展的整库备份走，单表 `pg_dump -t spatial_ref_sys` 不保自定义行——自定义 SRID 另存 SQL 存档。
- `postgis_topology` 库备份：连同 topology 表一起整库 dump。
- 栅格库注意 dump 体积（out-of-db 引用不备份数据本身，只备份路径引用 → 外部 GeoTIFF 要走文件级备份）。
- 数据加载：

```bash
# Shapefile → 表（-D 用 COPY 更快，-I 建空间索引，-s 指定 SRID）
shp2pgsql -s 4326 -D -I -W UTF8 data.shp gis.roads | psql -d gisdb
# GeoTIFF → 栅格表
raster2pgsql -s 4326 -I -C -M data.tif gis.dems | psql -d gisdb
# GeoJSON/CSV 直连：ogr2ogr -f PostgreSQL PG:"dbname=gisdb" layer.geojson -nln roads
```

- 常用性能点：ST_DWithin(a,b,R) 走 GIST 索引，ST_Distance 走过滤后再算——**先空间过滤再算距离**是空间 SQL 的基本法；MVT 出瓦片用 `ST_AsMVT` + `ST_AsMVTGeom`（protobuf-c）。
- 坐标系运维：库内尽量统一 SRID（经纬度数据用 4326；需要测距/算面积的业务用匹配区域的投影系如 UTM，Web 瓦片底图才用 3857），跨系查询用 `ST_Transform`；`postgis_full_version()` 里的 PROJ/GEOS 版本决定可用函数面。

---

## 2. 容器化部署（Docker / Kubernetes / CNPG）

> 核实基准：CloudNativePG（CNPG）**v1.30.2**（2026-11-17 发布），官方 operand 镜像含 **PG 19.0**，默认镜像 18.7；**PG 14 已不再支持**（跟随社区 EOL）。
> 定位结论：K8s 上跑 PG 的**事实标准是 CNPG operator**（v1.0 起 CNCF 项目，红帽认证版供 OpenShift），不建议手搓 StatefulSet——故障切换、复制管理、备份编排这些 CNPG 全部接管了。

### 2.1 Docker 单机生产实践

### compose 模板（生产可用骨架）

```yaml
# docker-compose.yml
services:
  pg:
    image: postgres:19.0            # 固定小版本 tag（有 19.1+ 后同步替换）
    hostname: pg
    restart: unless-stopped
    shm_size: 1gb                   # 并行查询/大事务需要；PG 13+ 部分用 mmap 但仍建议设
    environment:
      POSTGRES_PASSWORD_FILE: /run/secrets/pg_pw
      POSTGRES_INITDB_ARGS: "--data-checksums -A scram-sha-256 --locale-provider=icu --icu-locale=zh-Hans-x-icu"
      # 18+ 镜像 checksums 默认开；显式写上保证幂等
    secrets: [pg_pw]
    volumes:
      - /data/pg19:/var/lib/postgresql          # 18+ 布局：挂 /var/lib/postgresql（不是 .../data）
      - ./conf.d:/etc/postgresql/conf.d:ro      # 19 起支持 include_dir 的自定义挂点
    ports: ["5432:5432"]
    deploy:
      resources:
        limits: { memory: 8g }
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U postgres -d postgres"]
      interval: 10s
      timeout: 5s
      retries: 5
secrets:
  pg_pw: { file: ./pg_pw.txt }
```

要点：
- **内存上限**：容器 memory limit 要 ≥ shared_buffers × 4 起（按 11.3 的 shared_buffers ≈ 内存 25% 反推，Docker 同理），否则 cgroup OOM 杀 postmaster。
- **shm_size**：默认 64MB，并行查询/`CREATE INDEX` 报 `No space left on device` 时调大。
- **数据卷路径**：18 起镜像 PGDATA 变为 `/var/lib/postgresql/<major>/docker`、VOLUME 改为 `/var/lib/postgresql`（迁移到 18+ 后挂这个路径，好处是跨大版本可直接用 `pg_upgrade --link`）；**17 及以前必须挂 `/var/lib/postgresql/data`**——挂错路径数据会写进匿名卷，容器重建即"丢数据"。
- 密码用 `_FILE` secret 注入，不进环境变量（`docker inspect` 可见）。

### Docker 下备份与升级

- 备份：`docker exec pg pg_dump -Fc appdb > ...` 或另一容器跑 pgBackRest 挂同一数据卷；**宿主机文件级快照（LVM/云盘）+ WAL 归档到宿主目录**是最省事的 PITR 组合（`archive_command='cp %p /data/wal-archive/%f'`）。
- 小版本升级：`docker pull postgres:19.x` + `docker compose up -d`（重建容器，数据卷保留）；停机 = 容器重启时间。
- 大版本升级：容器化下 pg_upgrade 要**旧镜像+新镜像各起一个临时容器**操作卷，或直接 dump/restore 到新卷——比裸机更推荐 dump/restore 或逻辑复制双跑（起两套 compose）。

### 2.2 Kubernetes：为什么用 CNPG 而不是手搓 StatefulSet

| 需求 | 手搓 StatefulSet | CNPG Cluster CR |
|------|-----------------|-----------------|
| 主从切换 | 自己写脚本/外部工具 | 自动 failover（实例间选举 + fencing） |
| 复制配置 | 手管 primary_conninfo、槽 | 全自动（槽、端口、-rw/-r 服务） |
| 小版本滚动升级 | 手动逐 pod | 原生 rolling update（先副本后主，可自动 switchover） |
| 备份/PITR | 自己拼 pgBackRest | Backup/ScheduledBackup CR + Barman Cloud Plugin（S3/Azure/GCS） |
| 监控 | 自己装 exporter | 内置 postgres_exporter（9187/metrics） |
| 连接池 | 自己部署 | 内置 Pooler CR（托管 PgBouncer） |

CNPG 架构速记：每个 `Cluster` CR = N 个实例 pod（1 主 N 备，**每实例独立 PVC**，StatefulSet 风格但不直接用）；自动创建三个 service：`<name>-rw`（连主）、`<name>-r`（任意副本）、`<name>-ro`（全部实例，读分流）；instance manager 进程负责本地健康检查与参数注入。

### 2.3 CNPG 安装与最小生产集群

```bash
# 1. 安装 operator（manifest 方式；生产锁版本用具体 tag 的 releases/cnpg-1.30.2.yaml）
kubectl apply --server-side -f \
  https://raw.githubusercontent.com/cloudnative-pg/cloudnative-pg/main/releases/cnpg-1.30.2.yaml
kubectl rollout status deployment -n cnpg-system cnpg-controller-manager
# 备选：Helm（github.com/cloudnative-pg/charts）/ OLM OperatorHub

# 2. kubectl cnpg 插件（运维必备：status/psql/promotion/backup 等子命令）
curl -sSfL https://github.com/cloudnative-pg/cloudnative-pg/raw/main/hack/install-cnpg-plugin.sh | sudo sh -s -- -b /usr/local/bin
```

最小集群（对齐官方 resource-management 章节示例）：

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: app-pg
spec:
  instances: 3
  imageName: ghcr.io/cloudnative-pg/postgresql:19.0-system-trixie   # 显式锁版本
  postgresql:
    parameters:
      shared_buffers: "2GB"
      work_mem: "64MB"
      maintenance_work_mem: "1GB"
      max_connections: "200"
    synchronous:            # 同步复制（法定 1）：可选
      method: any
      number: 1
  resources:                # **Guaranteed QoS**：requests=limits，防 OOM 杀 postmaster
    requests: { memory: "8Gi", cpu: "4" }
    limits:   { memory: "8Gi", cpu: "4" }
  storage:
    size: 100Gi
    storageClass: fast-ssd  # 数据盘；加 walStorage 可把 WAL 拆独立盘
  # walStorage:
  #   size: 20Gi
  monitoring:
    enablePodMonitor: true   # 配合 Prometheus Operator 的 PodMonitor（11.5）
```

内存配比（CNPG 官方建议）：`shared_buffers ≈ pod memory 的 25%`（8Gi pod → 2GB shared_buffers）；CNPG 特有机制：**postmaster OOM 评分调低，OOM 时先杀子进程保 postmaster**，配合 Guaranteed QoS 尽量不触发 cgroup OOM。

### 2.4 CNPG 高可用与日常运维命令

```bash
kubectl cnpg status app-pg            # 集群全景：主备拓扑、延迟、状态
kubectl cnpg status app-pg --verbose  # 含复制细节
kubectl cnpg psql app-pg              # 进主库 psql
kubectl cnpg promote app-pg app-pg-2  # 手动把指定实例提升为主（受控切换）
kubectl cnpg hibernate on app-pg      # 声明式冬眠：删 pod 保 PVC（批处理场景省资源），off 恢复
kubectl get pods -l cnpg.io/cluster=app-pg
```

- 自动 failover：主 pod 失联 → 实例间选举提升新主 → fencing 旧主（防脑裂）→ service -rw 指向新主。应用**只连 -rw service**，永远不直连 pod。
- 节点维护：pod 驱逐后自动在新节点重挂 PVC 重新拉起；副本重建 = pg_basebackup 重克隆（大库耗时，计划内维护时先 `kubectl cnpg status` 看副本健康）。
- 反亲和（生产必配）：`affinity.enablePodAntiAffinity: true` 把 3 实例铺开到不同节点。

### 2.5 CNPG 备份与 PITR（Barman Cloud Plugin → S3）

> 现状（2026-12 核实）：内置 `barmanObjectStore` **已废弃**（1.26 起弃用，**1.32 起删除**），官方方向是 CNPG-I 插件体系的 **Barman Cloud Plugin**（ObjectStore CR）。新部署直接用插件。

```bash
# 前置：安装 barman-cloud 插件（见 https://cloudnative-pg.io/plugin-barman-cloud/docs/installation/）
```

```yaml
# ObjectStore CR：指向 S3 兼容对象存储（如 MinIO）
apiVersion: barmancloud.cnpg.io/v1
kind: ObjectStore
metadata:
  name: app-pg-backup
spec:
  configuration:
    destinationPath: s3://pg-backups/app-pg
    s3Credentials:
      accessKeyId:      { name: s3-creds, key: ACCESS_KEY_ID }
      secretAccessKey:  { name: s3-creds, key: ACCESS_SECRET }
    endpointURL: https://s3.example.internal   # 自建 S3 兼容存储（MinIO 等）必须显式指定端点
    wal: { maxParallel: 8 }
---
# 集群侧挂上插件（Cluster spec.plugins）后，WAL 自动持续归档
---
# 每日定时备份
apiVersion: postgresql.cnpg.io/v1
kind: ScheduledBackup
metadata:
  name: app-pg-daily
spec:
  schedule: "0 0 0 * * *"        # 注意：CNPG cron 带 6 位（秒在首）
  backupOwnerReference: self
  cluster: { name: app-pg }
  method: plugin
```

- 备份方法三选一：`plugin`（推荐，对象存储）、`volumeSnapshot`（依赖 CSI 快照，恢复快但 PITR 能力弱）、`barmanObjectStore`（仅存量，勿新增）。
- **可从副本做备份**（Backup/`ScheduledBackup` 的 `spec.target: prefer-standby`），主库零压力。

### PITR 恢复（新 Cluster 从备份 bootstrap）

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: app-pg-restore
spec:
  instances: 3
  bootstrap:
    recovery:
      source: origin
      recoveryTarget:
        targetTime: "2026-12-03 14:30:00.00000+08"   # 或 targetLSN / targetName
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: app-pg-backup
          serverName: app-pg          # 对应备份时的 server 目录
```

- 不需要指定 base backup ID，operator 自动选 closest backup；`backupID` 可显式指定。
- 演练制度化不变：每月拉一次 PITR Cluster 验证（CR 起个新名字跑起来即可）。

### 2.6 CNPG 下的连接池（Pooler CR）

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Pooler
metadata:
  name: app-pg-pooler-rw
spec:
  cluster: { name: app-pg }     # 创建后不可改指向
  instances: 2                  # PgBouncer deployment 副本数
  type: rw                      # rw=连主；r/ro=连副本，读流量单独起一个 Pooler
  pgbouncer:
    poolMode: transaction       # 生产默认建议 transaction（注意 4.3 的事务模式注意事项）
    parameters:
      max_client_conn: "2000"
      default_pool_size: "25"
```

- CNPG 自动生成证书与 `cnpg_pooler_pgbouncer` 认证专用账号（PoLA 最小权限），应用连 Pooler 的 service 即可；认证细节 secret 同名自动管理。
- 读写分离拓扑：应用 → Pooler-rw（写）+ Pooler-ro（读）→ CNPG 的 -rw/-ro service。

### 2.7 CNPG 下的监控

- 每个实例 pod 内置 **postgres_exporter**，端口 9187（容器名 metrics）；`enablePodMonitor: true` + Prometheus Operator 的 PodMonitor 即接入：

```yaml
apiVersion: monitoring.coreos.com/v1
kind: PodMonitor
metadata:
  name: app-pg
spec:
  selector:
    matchLabels:
      cnpg.io/cluster: app-pg
  podMetricsEndpoints:
    - port: metrics
```

- 指标含 CNPG 自定义项：实例角色、复制延迟（字节/时间）、备份状态、槽状态——**8.1 的告警阈值表在 CNPG 下同样适用**，把 SQL 换成对应 Prometheus 指标即可。
- 官方 Grafana dashboard 可直接导入（grafana.com 搜 CloudNativePG）；operator 自身指标在 cnpg-system 的 deployment 上。

### 2.8 CNPG 下的升级（结合本篇第 3 章的通用 runbook）

**小版本升级（滚动，近零影响）**：改 `imageName` 或引用 `ImageCatalog`/`ClusterImageCatalog`（官方镜像目录 CR，按 major 键控版本）→ operator 先滚动升级全部副本、最后对主库执行 switchover 或原位重启（`primaryUpdateMethod: restart|switchover`，默认 switchover 走受控切换）。

```yaml
# 集中版本管理（组织级统一标准）：
apiVersion: postgresql.cnpg.io/v1
kind: ClusterImageCatalog
metadata:
  name: standard
spec:
  images:
    - major: 19
      image: ghcr.io/cloudnative-pg/postgresql:19.0-system-trixie
    - major: 18
      image: ghcr.io/cloudnative-pg/postgresql:18.7-system-trixie
# Cluster 侧引用（imageName 由 catalog 决定）：
# spec:
#   imageCatalogRef:
#     apiGroup: postgresql.cnpg.io
#     kind: ClusterImageCatalog
#     name: standard
#     major: 19
```

**大版本升级三条路（官方分类）**：

| 方式 | 停机 | 机制 | 适用 |
|------|------|------|------|
| dump/restore | 小时级 | database_import bootstrap（蓝绿） | 小库/跨多版本 |
| 逻辑复制 | 秒级 | native logical replication（在线蓝绿，见本篇 3.3 同思路） | 大库、可双跑 |
| pg_upgrade 原地 | 分钟~小时 | **改 imageName 触发**：全 pod 停机 → upgrade Job 跑 `pg_upgrade --link` → 副本 PVC 删除重克隆 | 最常用 |

pg_upgrade 原地要点（CNPG 官方文档核实）：
- **OS 底座镜像必须一致**（bullseye 系列不能直接升 bookworm 系列镜像）。
- PG 17.0~17.5 有 `max_slot_wal_keep_size` bug，升级前临时设 `-1`。
- 升级前**必须做全量备份**；**PITR 跨大版本无效**（pg_upgrade 换 System ID + timeline 重置为 1）→ 升级完成后**立即做新 base backup**，Barman 插件要同步改 `serverName` 分档案（如 `app-pg-pg18` → `app-pg-pg19`），保留旧档案用于升级前恢复。
- 失败回滚：把 imageName 改回旧版本，operator 自动清理失败 Job 原地恢复（数据未被修改）。
- 升级后：跑 `ANALYZE`（CNPG 走的 pg_upgrade 路径不迁移统计）；若 pg_upgrade 生成 `update_extensions.sql`（扩展 default_version 落后时），执行：

```bash
PRIMARY=$(kubectl get cluster app-pg -o jsonpath='{.status.currentPrimary}')
kubectl exec -i "$PRIMARY" -- psql -f /var/lib/postgresql/data/pgdata/update_extensions.sql
```

- 扩展镜像（imagevolume extensions，1.30+）：升级 Job 会同时挂载源版本/目标版本扩展镜像，跨 PG 大版本的 PostGIS 等扩展依赖由 operator 编排——PostGIS 场景优先确认所用扩展镜像对目标 PG 大版本的构建可用（结合第 10 章 PostGIS 升级规则）。

### 2.9 禁坑清单（容器化 PG 特有）

- **数据卷路径**：18+ 镜像挂 `/var/lib/postgresql`，旧教程的 `.../data` 挂法升级即"丢数据"（数据在容器层）。
- **Memory limit ≠ shared_buffers**：cgroup OOM 杀进程比裸机 OOM 更脆；Guaranteed QoS + shared_buffers ≤ 25%。
- **StatefulSet 手搓**：failover/槽/PITR 全要自研，除非有 CNPG 不能满足的硬约束（如需 Windows 节点），否则直接 CNPG。
- **PVC 用本地盘**：节点故障即副本重建（pg_basebackup 全量拉，大库以小时计）；生产用网络盘 storageClass。
- **镜像浮动 tag**：`postgres:19` 会静默跨小版本，配合 immutable tag / ImageCatalog 锁版本。
- **单副本"高可用"**：instances=1 没有 HA，只是容器编排；最小生产 2（1 主 1 备），推荐 3。
- **operator 升级**：两步（controller manifest + instance manager 滚动到各 pod），默认自动滚动每集群一个实例一个实例换；**先看 release notes**（如 1.30 需给 RBAC 加 leases delete 权限）。

---

## 3. 升级

### 3.1 小版本升级 runbook（19.0 → 19.x）

```bash
# 1. 读 release notes（尤其安全修复与扩展兼容）
# 2. 备份当前配置与当前库（快照/逻辑兜底）
# 3. 维护窗口：先备库后主库
sudo systemctl stop postgresql@19-main
sudo apt update && sudo apt install --only-upgrade postgresql-19
sudo systemctl start postgresql@19-main
# 4. 验证
psql -c "SHOW server_version;"
# 5. 若 release notes 要求（个别安全修复含 reindex 指引），按说明执行
```

- 复制环境顺序：**全部备库 → 主库**（新二进制读旧版本流没问题，反了不行）。
- 逻辑复制两端小版本独立升级，先订阅端。

### 3.2 pg_upgrade 大版本升级 runbook（停机分钟级）

**方式对比**：

| 方式 | 停机 | 磁盘 | 回滚 | 备注 |
|------|------|------|------|------|
| dump/restore | 小时级 | 新一套 | 旧库原样保留 | 最兼容，跨版本/跨架构兜底 |
| pg_upgrade --link | 分钟级 | 硬链接省空间 | **旧库不可再启动** | 最常用 |
| pg_upgrade --clone | 分钟级 | reflink 快照（需 XFS） | 同上 | 15+ |
| pg_upgrade --swap | 最短 | 目录互换，零拷贝 | **无**（旧目录即新数据） | 18+ |
| 逻辑复制双跑 | 秒级切换 | 新一套 | 应用切回即可 | 近零停机，工程量最大 |

```bash
# 前提：19 二进制已装；两个集群都已停止
# 1. 新库 initdb（locale/encoding/checksum 必须与旧一致！18+ pg_upgrade 校验 checksum 一致性）
sudo -u postgres initdb -D /data/pg19/main ...（参数对齐 2.7）
# 2. 恢复自定义配置（conf 不自动搬：pg_hba.conf、postgresql.conf 定制项）
# 3. 演练检查（不写数据）
sudo -u postgres pg_upgrade \
  -b /usr/lib/postgresql/18/bin -B /usr/lib/postgresql/19/bin \
  -d /data/pg18/main -D /data/pg19/main \
  -j 4 --link --check
# 4. 正式执行（去掉 --check）
sudo -u postgres pg_upgrade ... -j 4 --link
# 5. 收尾
vacuumdb --all --analyze-in-stages   # pg_upgrade 18 起保留统计；老版本/查漏均需
./delete_old_cluster.sh              # 确认业务正常数日后执行
```

要点与坑：
- **扩展必须先装 19 版本二进制包**（postgis/pg_stat_statements 等），部分需 `ALTER EXTENSION ... UPDATE;`。
- pg_upgrade 自动处理角色/表空间/统计（18+）/复制槽（17+）。
- 19 的 pg_upgrade 拒绝：库名/角色名/表空间名含回车换行、`btree_gist` 的 inet/cidr 索引（先 DROP 再重建）。
- 18 起支持 `--swap`、`--jobs` 并行覆盖检查阶段。
- `--link` 后旧库**不能启动**（文件被硬链接共享）；要保回滚能力用 clone/swap 前先快照，或选 dump 路径。
- 回滚预案：升级前对 PGDATA 做文件级快照（LVM/云盘快照）最稳。

### 3.3 逻辑复制在线升级 runbook（近零停机，跨大版本）

```bash
# 0. 新版本机器 initdb + 调参
# 1. 全局对象
pg_dumpall --globals-only -h old | psql -h new
# 2. Schema（不含数据）
pg_dump --schema-only -h old appdb | psql -h new appdb
# 3. 旧库发布（19 加上序列）
psql -h old -c "CREATE PUBLICATION mig FOR ALL TABLES;"
# 19: psql -h old -c "CREATE PUBLICATION mig_seq FOR ALL SEQUENCES;"
# 4. 新库订阅（初始全量同步自动开始）
psql -h new -c "CREATE SUBSCRIPTION mig CONNECTION 'host=old dbname=app user=sub' PUBLICATION mig WITH (copy_data=true, create_slot=true);"
# 5. 监控初始同步完成
psql -h new -c "SELECT * FROM pg_stat_subscription; SELECT * FROM pg_stat_subscription_stats;"
# 6. 割接窗口（分钟级）：停写 → 等 replay 追平（pg_stat_replication 的 replay_lsn = current_lsn）
#    → 新库 ALTER SUBSCRIPTION mig DISABLE; DROP SUBSCRIPTION mig;
#    → 应用切 DSN 到新库
```

- 注意：DDL 变更窗口冻结；无主键表先补 REPLICA IDENTITY；大对象另行迁移。
- 19 起序列可直接复制，割接前 `REFRESH SEQUENCES`；18 及以前需手工对齐：`SELECT setval('seq', (SELECT last_value FROM old.seq));` 脚本化。
- 双跑期间可用 `pg_createsubscriber`（17+）替代部分流程（物理备库转订阅者，数据量大时更快）。

### 3.4 升级到 18 / 19 专项 checklist

**→ 18**
1. checksums：initdb 默认开；pg_upgrade 要求**新旧一致**。旧库没开 → 升级前离线 `pg_checksums --enable`（停库执行，大库耗时长）或新库 `--no-data-checksums` 对齐（不推荐）。
2. MD5 弃用：按 5.2 迁 SCRAM。
3. AFTER 触发器执行角色变化（事件入队时角色）→ 审计依赖 COMMIT 时角色的触发器。
4. 非 libc collation 集群（ICU/builtin）：升级后 **reindex 所有 FTS/pg_trgm 索引**。
5. 老 psql 客户端 + 服务端 18：`\copy` CSV 的 `\.` EOF 行为变化，先测。
6. `COPY FREEZE` 外表禁用；unlogged 分区表禁用。
7. 虚拟生成列成为默认（要旧行为用 `STORED`）。
8. 评估 AIO：`io_method`、`io_combine_limit`，NVMe 收益明显。
9. `pg_stat_io`/`pg_stat_wal`/`pg_stat_bgwriter` 列变化 → 更新监控看板（18 删 op_bytes、pg_stat_wal 的 wal_write/wal_sync 列）。

**→ 19**
1. `standard_conforming_strings` 强制 on：旧转义字符串写法的 dump 导不进 19，先修正数据源。
2. `MULE_INTERNAL` 编码库先转码。
3. `max_locks_per_transaction` 默认 64→128 且分配方式变化：**旧配置数值翻倍**才保持原容量。
4. 删除配置里的 `io_workers`，换成 `io_min_workers/io_max_workers/io_worker_idle_timeout/io_worker_launch_interval`。
5. JIT 默认关闭：分析型库手动 `jit=on`。
6. 非 libc collation 集群：升级后 reindex FTS/pg_trgm 索引，并重算存储的 tsvector。
7. `fuzzystrmatch` 非 ASCII 行为变化 → reindex 受影响索引。
8. TOAST 默认压缩 pglz→lz4（仅新数据；存量不变）。
9. `wal_compression=on` 语义变为"自动选最优"。
10. RADIUS 认证移除；MD5 使用告警（`md5_password_warnings`）。
11. 并行 vacuum 的 cost-delay 共享配额 → 开了限速的库观察 vacuum 变慢。
12. 迁移 `VACUUM FULL`/`CLUSTER` 惯例到 `REPACK (CONCURRENTLY)`。
13. FTS/pg_trgm 之外：19 的监控看板更新（新增 pg_stat_lock/pg_stat_recovery/pg_stat_progress_repack/pg_stat_autovacuum_scores）。

---

## 4. 故障处理 Playbook

### 4.1 磁盘满 / WAL 堆积

```bash
df -h /data/pg19/wal /data/pg19/main
# WAL 查凶：槽保留 > 归档积压 > wal_keep_size
psql -c "SELECT slot_name, active, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) FROM pg_replication_slots;"
psql -c "SELECT failed_count, last_failed_time FROM pg_stat_archiver;"
```
处置顺序：删僵死槽（`pg_drop_replication_slot`）→ 修 archive_command/目标容量 → 紧急可 `pg_ctl stop -m fast` 后清 pg_wal 中已归档段（**只删 archive_status 里标记 .done 的**，或直接调 `pg_archivecleanup`）→ 根因多半是"备库/订阅端停了没人管"。
预防：槽保留告警 + `idle_replication_slot_timeout`（18+）+ 归档分区独立。

### 4.2 XID wraparound 紧急（库已拒绝写入/即将）

```sql
-- 1. 定位最老表
SELECT c.oid::regclass, age(c.relfrozenxid) FROM pg_class c ORDER BY 2 DESC LIMIT 20;
-- 2. 手动精准冻结（避免全库扫描）
VACUUM (FREEZE, VERBOSE) the_oldest_table;
-- 3. 有 datfrozenxid 极老但 datallowconn=false 的库（模板库常见）：
--    SELECT datname FROM pg_database WHERE NOT datallowconn; → 用单用户模式处理或临时允许连接
```
- 期间：停写入/批处理作业，避免与 anti-wraparound vacuum 抢 IO；日志会持续输出 freeze 进度。
- 恢复写入后补：为什么 autovacuum 没跑到位（被 long transaction 挡住？被 cost_delay 限速？worker 太少？）→ 回到 4.5 调参。

### 4.3 锁堆积

```sql
-- 阻塞链 + 根源
SELECT pid, usename, state, wait_event_type, pg_blocking_pids(pid), left(query,60)
FROM pg_stat_activity WHERE cardinality(pg_blocking_pids(pid))>0 OR wait_event_type='Lock';
-- 解除：从根上杀
SELECT pg_terminate_backend(<root_pid>);
```
- 常见根：DDL 等待长事务（ACCESS EXCLUSIVE 排队）→ DDL 前先设 `SET lock_timeout='3s';`，拿不到就退避。
- 19 起 `log_lock_waits` 默认开，配合 `deadlock_timeout` 看日志定位。

### 4.4 复制延迟

排查顺序：网络（ping/带宽）→ 主库 WAL 生成速率（pg_stat_wal）→ 备库回放瓶颈（单进程回放：hot standby 上大事务/单线程 replay）→ 备库读查询冲突（max_standby_streaming_delay）。
缓解：升备库硬件/参数（recovery 用 shared_buffers 小值反而快）、`synchronous_commit=off` 降主库提交路径、关键读走 19 的 `WAIT FOR LSN ... TIMEOUT ...` 保一致。

### 4.5 OOM（进程被杀）

特征：日志 `server process was terminated by signal 9` + dmesg OOM。
处置：确认 OOMkiller 记录 → `vm.overcommit_memory=2` + ratio → 压 work_mem/hash_mem_multiplier → 查失控查询（ORDER BY 大结果集/递归 CTE）→ pgbouncer 限流并发。
恢复：postmaster 存活时自动拉起被杀的 backend；postmaster 本身被杀则整实例重启，客户端重连风暴 → pgbouncer 挡。

### 4.6 连接耗尽

```sql
SELECT count(*), state FROM pg_stat_activity GROUP BY state;
-- 找空闲连接大户
SELECT usename, application_name, client_addr, count(*) FROM pg_stat_activity
GROUP BY 1,2,3 ORDER BY 4 DESC;
SELECT pg_terminate_backend(pid) FROM pg_stat_activity
WHERE state='idle' AND state_change < now()-interval '2 hours';
```
根治：pgbouncer transaction 模式；`idle_in_transaction_session_timeout` + `idle_session_timeout`；max_connections 不该靠调大解决。

### 4.7 升级后变慢

1. 统计缺失：`vacuumdb --all --analyze-in-stages -j 4`（pg_upgrade 18+ 已带统计，dump/restore 路径必须）。
2. 计划回归：pg_stat_statements 对比 mean_exec_time；18 queryid 变化导致重分组；19 JIT 默认关（分析库补开）；用 19 `pg_plan_advice` 固定好计划。
3. 新默认值影响：18 checksums 开销、AIO 并发变化、19 TOAST lz4/autovacuum 评分 → 对照 12.4 checklist 逐项回看。

### 4.8 疑似数据损坏

```bash
# 页面校验和报错（18+ 默认开 checksums 才有）
grep -i "checksum mismatch" /var/lib/postgresql/19/main/log/*.log  # 或集中日志目录
# 全库离线/在线校验
pg_amcheck --database=app --heapallindexed --parent-check
# 离线全集群
pg_checksums --check -D /data/pg19/main   # 停库执行
```
处置：损坏页定位 → 从备份 PITR 重建受影响表（`zero_damaged_pages` 只是应急保服务，会丢该页数据，慎用且事后必须重建）。

---

## 5. 官方参考链接（本手册对应章节）

| 主题 | URL |
|------|-----|
| 版本策略/EOL | https://www.postgresql.org/support/versioning/ |
| 19 发布说明 | https://www.postgresql.org/docs/19/release-19.html |
| 18 发布说明 | https://www.postgresql.org/docs/18/release-18.html |
| 服务器配置（GUC 全集） | https://www.postgresql.org/docs/19/runtime-config.html |
| 高可用/复制 | https://www.postgresql.org/docs/19/high-availability.html |
| 备份与 PITR | https://www.postgresql.org/docs/19/backup.html |
| 例行维护（vacuum） | https://www.postgresql.org/docs/19/maintenance.html |
| 监控统计视图 | https://www.postgresql.org/docs/19/monitoring-stats.html |
| pg_upgrade | https://www.postgresql.org/docs/19/pgupgrade.html |
| 客户端认证 pg_hba | https://www.postgresql.org/docs/19/auth-pg-hba-conf.html |
| 下载/安装 | https://www.postgresql.org/download/ |
| PostGIS 安装（依赖库版本表） | https://postgis.net/docs/postgis_installation.html |
| PostGIS 管理手册（调优/升级 SRID 流程） | https://postgis.net/docs/postgis_administration.html |
| PostGIS 发布与版本 | https://postgis.net/ |
| CloudNativePG 文档 | https://cloudnative-pg.io/docs/current/ |
| CNPG PostgreSQL 升级 | https://cloudnative-pg.io/docs/current/postgres_upgrades/ |
| CNPG 备份与恢复 | https://cloudnative-pg.io/docs/current/backup/ 、/recovery/ |
| CNPG 文档源（GitHub markdown） | https://github.com/cloudnative-pg/cloudnative-pg/tree/main/docs/src |

---

# 附：一页速查卡

- **版本**：最新 19.0（2026-11-19）；支持 15~19；14 已 EOL；小版本升级=停库换二进制；大版本必须 pg_upgrade/dump。
- **建库五件事**：UTF8 + ICU locale + checksums(18+ 默认开) + WAL 独立盘 + scram 认证。
- **配置三板斧**：max_wal_size 8G+ / checkpoint_timeout 15min / autovacuum 按表覆盖 scale_factor。
- **连接**：>300 并发上 PgBouncer（transaction 模式 + 1.21+ 预备语句支持）。
- **备份**：pg_basebackup 全量+增量（17+）→ pg_combinebackup → pg_verifybackup；PITR 靠 WAL 归档；每月演练。
- **HA**：流复制 + 复制槽 + Patroni；同步复制 ANY 1 双备；19 用 `WAIT FOR LSN ... TIMEOUT ...` 在备库实现读己之写。
- **膨胀**：pgstattuple_approx 测 → REINDEX CONCURRENTLY / 19 REPACK CONCURRENTLY。
- **监控红线**：槽保留 WAL、XID 年龄（5亿/10亿）、归档失败、checksum mismatch。
- **升 19 必改**：删 io_workers、max_locks_per_transaction 翻倍、JIT 手动开（如需）、FTS/pg_trgm reindex（非 libc）。
- **升 18 必做**：checksums 对齐、MD5→SCRAM、监控视图列更新。
- **PostGIS**：3.7.0（支持 PG 14~19）；小版本 `SELECT postgis_extensions_upgrade();`，大版本硬升级 postgis_restore；pg_upgrade 前先装好新集群扩展库；空间列必建 GIST；work_mem/maintenance_work_mem 给大值（官方示例 256MB/1GB）。
- **容器化**：K8s 上用 CNPG（v1.30.x，PG14 已不支持）：Cluster CR + Pooler(pgbouncer) + Barman Cloud Plugin 备份到 S3；小版本升级改 imageName 滚动更新；大版本三选一（dump/restore 蓝绿、逻辑复制在线、pg_upgrade 原地）；**PITR 跨大版本无效，升级后立即做新 base backup**。
