---
title: "DolphinScheduler 3.4.3（01）：版本、架构与集群部署"
date: 2026-12-02T11:00:00+08:00
draft: false
description: "版本与总体认识、系统架构（master/worker/api/alert 与注册中心、资源中心）、部署模式选型、前置条件（JDK/DB/用户/时钟同步）、集群与伪集群部署步骤、数据库配置、注册中心配置、资源中心配置。"
tags: ["DolphinScheduler", "部署", "架构", "ZooKeeper"]
series: "DolphinScheduler 3.4.3 运维"
---

> 整理自 GitHub apache/dolphinscheduler（3.4.3 tag 官方文档），整理时间 2026-12-02。
>
> **本系列**：[01 版本、架构与集群部署](/posts/dolphinscheduler-01-deploy/) · [02 Docker/K8s、配置与运维](/posts/dolphinscheduler-02-ops/) · [03 升级、场景与规模化](/posts/dolphinscheduler-03-scale/) · [04 故障排查实战](/posts/dolphinscheduler-04-troubleshooting/)

## 1. 版本与总体认识

- **最新稳定版：3.4.3**（2025-09-06）。版本节奏：3.4.0（2025-01）→ 3.4.1（2025-03）→ 3.4.2（2025-05）→ 3.4.3（2025-09）。
- 版本号规范 `x.y.z`：
  - `x` 变化 = 全新架构；
  - `y` 变化 = 存在不兼容变更，需升级脚本或人工处理；
  - `z` 变化 = bug 修复，完全兼容，可直接升级。
- **3.3.0 起的重大变化：二进制包不再内置插件依赖**（任务插件、数据源驱动等），需自行下载：
  ```shell
  bash ./bin/install-plugins.sh 3.3.0   # 版本号按实际填写
  ```
  可通过 `conf/plugins_config` 裁剪所需插件（如只保留 `dolphinscheduler-task-shell`）。
  启动报 `ClassNotFoundException` 时优先怀疑缺插件包（如 MySQL 数据源缺 `mysql-connector-java.jar`）。
- 3.3.x 及之后版本**只支持从 3.0.0 开始升级**，更低版本需先升到 3.0.0。
- 默认登录：`http://<api-host>:12345/dolphinscheduler/ui`，账号 **admin / dolphinscheduler123**（生产必改）。
- 硬件建议：服务较多，**单机部署建议 4 核 16G 以上**；生产建议至少 3 节点，Master/Worker/Api 分开部署。

### 3.4.3 值得关注的变更

- 新增定时**错过触发策略**（missed fire policy）：`t_ds_schedules` 表新增 `missed_fire_policy` 字段，存量定时默认 `FIRE_ALL_MISSED`（保持原 Quartz 行为）。
- 安全加固：worker 日志去除明文密码、审计日志对非管理员仅展示本人、数据源/集群/工作流权限对齐。
- 性能：新增索引 `idx_project_submit_time`、`idx_project_start_time`；工作流实例**列表接口移除大字段**（`commandParam`、`globalParams`、`historyCmd`、`varPool`、`stateHistory`、`dagData` 等），需要完整对象请调详情接口 `GET /projects/{projectCode}/workflow-instances/{id}`——**依赖列表接口取这些字段的二开代码会受影响**。
- 移除废弃接口：Dynamic Task 查询、`PUT .../task-definition/{code}/with-upstream`、`GET /cluster/query-by-code`。
- 修复：S3 存储资源只返回 1000 条、任务重试按 `endTime + retryInterval` 调度、rerun 未遵循指定 worker 组等。

---

## 2. 系统架构

### 2.1 服务组成（5 个服务 + UI）

| 服务 | 职责 | 关键点 |
|---|---|---|
| **MasterServer** | DAG 切分、任务提交监控、监听其它 Master/Worker 健康状态 | 分布式无中心；启动时向注册中心注册临时节点；基于 Netty 通信 |
| **WorkerServer** | 任务执行、提供日志服务 | 无中心；注册临时节点并维持心跳；以 `sudo -u {租户} -i` 切换 Linux 用户实现多租户 |
| **ApiServer** | RESTful API，处理 UI 请求 | Python Gateway 自 3.0.0 起集成于此（`python-gateway.enabled` 控制） |
| **AlertServer** | 告警服务 | 插件化告警（邮件/钉钉/企微/飞书/Slack/Telegram/HTTP/脚本等） |
| **UI** | 前端页面 | 1.3 起由 Jetty 直接解析前端代码，无需 nginx |

Master 内部核心线程/组件：
- `DistributedQuartz`：定时任务启停（Quartz 集群模式，存 DB）；
- `MasterSchedulerService`：轮询扫描 `t_ds_command` 表，按命令类型分发处理；
- `WorkflowExecuteRunnable`：DAG 切分、任务提交监控、事件处理；
- `StateWheelExecuteThread`：工作流/任务超时、重试、依赖轮询；
- `FailoverExecuteThread`：Master 容错和 Worker 容错。

Worker 内部核心线程：
- `WorkerManagerThread`：从任务队列取任务提交线程池；
- `TaskExecuteThread`：按任务类型实际执行；
- `RetryReportTaskStatusThread`：定时向 Master 汇报任务状态直到收到 ack，防状态丢失。

### 2.2 容错设计（运维重点）

- 依赖注册中心（ZooKeeper）Watcher 机制：节点宕机 → 临时节点消失 → 其它 Master 感知并容错。
- **Master 容错**：容错范围 = 自身 host + 注册中心上不存在的节点 host，过程加锁；容错工作流实例和任务实例；容错前比较实例开始时间与节点启动时间，节点启动之后的实例跳过。容错后由调度线程遍历 DAG，对"正在运行"任务监控状态、"提交成功"任务查重后重新提交。
- **Worker 容错**：每个 Master 只容错自己的工作流实例；收到 Worker remove 事件只容错任务实例；发现"需要容错"状态的任务由 Master 接管重新提交。
- **网络抖动防御**：节点与 ZK 连接超时后，直接停掉本机 Master/Worker 服务（自杀式保护，避免脑裂）。
- 任务失败重试（自动，任务级，业务节点可配重试次数）≠ 流程失败恢复（手动，从失败节点/当前节点继续）≠ 流程失败重跑（手动，从头开始）。逻辑节点（依赖、子流程等）不支持失败重试。

### 2.3 任务优先级与负载均衡

- 优先级顺序：**不同流程实例优先级 > 同一流程实例内任务优先级 > 任务提交顺序**。流程和任务各有 5 级：HIGHEST/HIGH/MEDIUM/LOW/LOWEST。
- Master → Worker 派发支持 4 种负载均衡算法（`master-server/conf/application.yaml`）：
  - `RANDOM` 随机
  - `ROUND_ROBIN` 轮询
  - `FIXED_WEIGHTED_ROUND_ROBIN` 平滑轮询（worker 端 `worker.host-weight` 配固定权重，默认 100）
  - `DYNAMIC_WEIGHTED_ROUND_ROBIN` **动态平滑轮询（默认）**：worker 定期上报负载，权重 = 100 −（CPU×30% + 内存×30% + 任务线程池×40%）/3，负载越低权重越高。

### 2.4 元数据核心表（排障常用）

- `t_ds_command`：待执行命令队列（Master 轮询消费）；`t_ds_error_command`：失败命令（**流程启动无实例时先查这张表的 message 字段**）。
- `t_ds_process_instance` / `t_ds_task_instance`：工作流/任务实例。
- `t_ds_process_task_relation`：工作流定义与任务定义关联（key = code + version）。
- `t_ds_relation_process_instance`：子流程父子实例关系。
- `t_ds_schedules`：定时配置（1.2+ 表名；旧版为 `t_scheduler_schedules`）。
- `t_ds_worker_group`：worker 分组。
- `t_ds_user` / `t_ds_tenant` / `t_ds_datasource`：用户、租户、数据源；用户队列优先级高于租户队列。
- Schema 文件位置：源码 `dolphinscheduler-dao/src/main/resources/sql`。

---

## 3. 部署模式与选型

| 模式 | 适用场景 | 特点 |
|---|---|---|
| **Standalone** | 快速体验（<20 个工作流） | 单进程全服务；默认 H2 内存库 + ZK Testing Server，**重启数据清空**；可切外部 MySQL/PG 实现元数据持久化 |
| **伪集群 Pseudo-Cluster** | 单机完整功能 / 中等任务量 | master、worker、api、alert 独立进程部署在同一台机器 |
| **集群 Cluster** | 生产 | 多机部署，脚本和配置与伪集群一致，区别在于配置分发到多台机器；**每台机器配置必须一致** |
| **Kubernetes** | 生产（云原生） | Helm Chart 部署，支持 KEDA 自动扩缩容（实验性） |

补充：
- 各服务无状态且相互独立，一台机器可部署多个服务，但注意端口冲突；**扩缩容文档特别提示：一台物理机上不要存在多个 master 进程或多个 worker 进程**。
- DS 本身不依赖 Hadoop/Hive/Spark，但任务需要时 worker 机器要有对应客户端环境。

---

## 4. 前置条件

| 组件 | 要求 |
|---|---|
| JDK | 1.8 或 11，配置 `JAVA_HOME` 并加入 `PATH` |
| 数据库 | PostgreSQL 8.2.15+ 或 MySQL 5.7+（MySQL 需 JDBC Driver 8.0.33；作为元数据库时驱动须 ≥8.0.16） |
| 注册中心 | ZooKeeper 3.8.0 / MySQL 8.0.33（JDBC 注册中心）/ ETCD |
| 进程树分析 | Linux 安装 `psmisc`（macOS 安装 `pstree`），kill 任务时用于杀进程树 |
| 部署用户 | 需 **sudo 免密**（多租户通过 `sudo -u {linux-user} -i` 实现） |

### 部署用户创建（标准脚本）

```shell
# root 登录执行
useradd dolphinscheduler
echo "dolphinscheduler" | passwd --stdin dolphinscheduler

# 配置 sudo 免密
sed -i '$adolphinscheduler  ALL=(ALL)  NOPASSWD: ALL' /etc/sudoers
sed -i 's/Defaults    requiretty/#Defaults    requiretty/g' /etc/sudoers

# 目录权限
chown -R dolphinscheduler:dolphinscheduler apache-dolphinscheduler-*-bin
chmod -R 755 apache-dolphinscheduler-*-bin
```

> 安全收敛做法：可限制 dolphinscheduler 账号只能 sudo 到指定租户用户：
> `dolphinscheduler ALL=(userA,userB,userC) NOPASSWD: NOPASSWD: ALL`
> 注意 `/etc/sudoers` 中如有 `Defaults requiretty` 必须注释。

---

## 5. 集群/伪集群部署步骤

### 5.1 标准流程（伪集群为例，集群 = 多台机器重复同样步骤 + 配置一致）

1. **下载安装包**：官网下载页获取 `apache-dolphinscheduler-*-bin.tar.gz`，解压（建议装到 `/opt/dolphinscheduler`，**勿放 /root、/home 等高权限目录**，也不能与一键安装脚本目录相同）。
2. **下载插件依赖**（3.3.0+ 必须）：`bash ./bin/install-plugins.sh <version>`，可用 `conf/plugins_config` 裁剪。
3. **创建部署用户 + sudo 免密**（见本篇第 4 章）。
4. **准备注册中心**：如用 ZooKeeper，先安装启动 ZK。
5. **修改配置**：
   - `bin/env/dolphinscheduler_env.sh`：数据库、注册中心、JAVA_HOME、任务依赖（HADOOP_HOME/SPARK_HOME/PYTHON_LAUNCHER/HIVE_HOME/FLINK_HOME/DATAX_LAUNCHER）；
   - 各服务 `conf/application.yaml`。
   - **注意：`dolphinscheduler_env.sh` 中的环境变量会覆盖 application.yaml 配置**（映射规则：`SPRING_DATASOURCE_URL` ↔ `spring.datasource.url`）。
   - 用 `bin/dolphinscheduler-daemon.sh start <service>` 启动时，会用 `bin/env/dolphinscheduler_env.sh` **覆盖**各服务 `conf/dolphinscheduler_env.sh`；如需各服务独立环境变量，直接改服务目录下 conf 并用 `<service>/bin/start.sh` 启动。
6. **初始化数据库**：建库建用户授权（见本篇第 6 章）后执行：
   ```shell
   bash tools/bin/upgrade-schema.sh
   ```
7. **启动服务**（日志在各 `xxx-server/logs/`）：
   ```shell
   bash ./bin/dolphinscheduler-daemon.sh start api-server
   bash ./bin/dolphinscheduler-daemon.sh start master-server
   bash ./bin/dolphinscheduler-daemon.sh start worker-server
   bash ./bin/dolphinscheduler-daemon.sh start alert-server
   ```
8. **验证**：`bash ./bin/dolphinscheduler-daemon.sh status xxx-server`；`jps` 应看到 MasterServer / WorkerServer / ApiApplicationServer / AlertServer；浏览器登录 UI。

### 5.2 集群部署额外注意

- 安装包分发到**每台**服务器，每台执行伪集群的全部准备步骤；
- **所有机器配置文件必须一致**，否则集群无法正常工作（建议 scp 统一分发）；
- 资源中心默认本地模式目录 `/tmp/dolphinscheduler`，集群下要改 `conf/common.properties` 的 resource 配置（LOCAL 模式不支持分布式读写，多机必须用 HDFS/S3/OSS 等或共享挂载）；
- 一键安装场景：`bin/env/install_env.sh` 定义 ips/masters/workers 分布，`install.sh` 分发部署（变量含特殊字符需 `\` 转义；installPath 不能与脚本所在目录相同）。

---

## 6. 数据库配置

### 6.1 建库授权

**MySQL 5.6/5.7：**
```sql
CREATE DATABASE dolphinscheduler DEFAULT CHARACTER SET utf8 DEFAULT COLLATE utf8_general_ci;
GRANT ALL PRIVILEGES ON dolphinscheduler.* TO '{user}'@'%' IDENTIFIED BY '{password}';
GRANT ALL PRIVILEGES ON dolphinscheduler.* TO '{user}'@'localhost' IDENTIFIED BY '{password}';
FLUSH PRIVILEGES;
```

**MySQL 8：**
```sql
CREATE DATABASE dolphinscheduler DEFAULT CHARACTER SET utf8 DEFAULT COLLATE utf8_general_ci;
CREATE USER '{user}'@'%' IDENTIFIED BY '{password}';
GRANT ALL PRIVILEGES ON dolphinscheduler.* TO '{user}'@'%';
CREATE USER '{user}'@'localhost' IDENTIFIED BY '{password}';
GRANT ALL PRIVILEGES ON dolphinscheduler.* TO '{user}'@'localhost';
FLUSH PRIVILEGES;
```

**PostgreSQL：**
```sql
CREATE DATABASE dolphinscheduler;
CREATE USER {user} PASSWORD '{password}';
ALTER DATABASE dolphinscheduler OWNER TO {user};
```
并在 `$PGDATA/pg_hba.conf` 追加 `host dolphinscheduler {user} {ip段} md5` 后 `pg_ctl reload`。

### 6.2 连接环境变量

```shell
# MySQL（时区别用 CST 等模糊标识，用 Asia/Shanghai）
export DATABASE=mysql
export SPRING_PROFILES_ACTIVE=${DATABASE}
export SPRING_DATASOURCE_URL="jdbc:mysql://127.0.0.1:3306/dolphinscheduler?useUnicode=true&characterEncoding=UTF-8&useSSL=false&serverTimezone=Asia/Shanghai"
export SPRING_DATASOURCE_USERNAME={user}
export SPRING_DATASOURCE_PASSWORD={password}

# PostgreSQL
export DATABASE=postgresql
export SPRING_PROFILES_ACTIVE=${DATABASE}
export SPRING_DATASOURCE_URL="jdbc:postgresql://127.0.0.1:5432/dolphinscheduler"
export SPRING_DATASOURCE_USERNAME={user}
export SPRING_DATASOURCE_PASSWORD={password}
```

### 6.3 MySQL 驱动（许可证限制，必须手动放置）

因 Apache LICENSE V2 不兼容，MySQL/Oracle/SQLServer 驱动不随包分发：
- **作为元数据库**：下载 `mysql-connector-java`（≥8.0.16，官方推荐 8.0.33），放入 **每个模块** 的 libs：`api-server/libs`、`alert-server/libs`、`master-server/libs`、`worker-server/libs`、`tools/libs`；
- **仅作为数据源中心的数据源**：驱动版本无要求，放入 `api-server/libs` 和 `worker-server/libs`，重启这两个服务即可；
- 容器部署同理：驱动挂载/打进镜像对应路径后重启。

### 6.4 连接池（HikariCP）默认值

| 参数 | 默认 |
|---|---|
| maximum-pool-size | 50 |
| minimum-idle | 5 |
| connection-timeout | 30000ms |
| idle-timeout | 600000ms |
| connection-test-query | select 1 |
| leak-detection-threshold | 0（关闭） |

### 6.5 Standalone 切换外部数据库

设置上述环境变量 + 驱动放入 `standalone-server/libs/`，重启后元数据持久化，重启不丢数据。

---

## 7. 注册中心配置

在 master/worker/api 的 `application.yaml` 中配置（或用 env 变量 `REGISTRY_TYPE`、`REGISTRY_ZOOKEEPER_CONNECT_STRING`）。

### 7.1 ZooKeeper（生产主流选择）

```yaml
registry:
  type: zookeeper
  zookeeper:
    namespace: dolphinscheduler
    connect-string: localhost:2181
    retry-policy:
      base-sleep-time: 60ms
      max-sleep: 300ms
      max-retries: 5
    session-timeout: 30s
    connection-timeout: 9s
    block-until-connected: 600ms
    digest: ~        # ZK 开启 ACL 时填 {用户名}:{密码}
```

> 运维教训（FAQ）：服务运行几天后自动停止，多为 ZK session 超时过短，调大 `session-timeout`/`connection-timeout`。

### 7.2 JDBC（复用元数据库，少维护一个组件）

```yaml
registry:
  type: jdbc
  heartbeat-refresh-interval: 3s   # 心跳刷新间隔
  session-timeout: 60s             # 超时判定下线
```
- 需先执行对应初始化 SQL（`mysql_registry_init.sql` / `postgresql_registry_init.sql`）；
- **Worker 默认不含数据源，需在 worker 的 application.yaml 中为注册中心单独配 `hikari-config`**（jdbc-url/username/password/maximum-pool-size: 5 等）；
- MySQL 作注册中心时驱动同样要手动加。

### 7.3 ETCD

```yaml
registry:
  type: etcd
  endpoints: "http://etcd0:2379,http://etcd1:2379,http://etcd2:2379"
  namespace: dolphinscheduler
  connection-timeout: 9s
  retry-delay: 60ms
  retry-max-delay: 300ms
  retry-max-duration: 1500ms
  # SSL: cert-file / key-cert-chain-file / key-file；认证: user/password/authority
```
> SSL 认证要求 JDK ≥ 8u252（ALPN 原生支持）或 JDK 11。

---

## 8. 资源中心配置

资源中心用于文件上传、任务资源管理。支持：**LOCAL（默认）、HDFS、S3、OSS、GCS、ABS、华为 OBS、腾讯 COS**，也可用 S3FS-FUSE/JINDO-FUSE 把对象存储挂载为本地。

### 8.1 关键认知

- 默认本地模式目录 `/tmp/dolphinscheduler`（`resource.storage.upload.base.path`），部署用户需有读写权限，路径不存在会自动创建；
- **LOCAL 模式不支持分布式读写**：多机集群上传的资源只在一台机器可用，除非共享挂载（NFS 等）；
- `resource.storage.type=LOCAL` 实际等价于 `type=HDFS` + `fs.defaultFS=file:///`；
- 配置生效范围：集群/伪集群要同时改 **`api-server/conf/common.properties` 和 `worker-server/conf/common.properties`**（只配 api 只能上传、任务执行时拉不到文件）；standalone 只改 `standalone-server/conf/common.properties`；
- HDFS NameNode HA 场景：把 `core-site.xml`、`hdfs-site.xml` 复制到 worker/api 的 conf 目录，并配 `hdfs.root.user`；
- 用资源上传时，部署用户需要在 HDFS/MinIO 上有读写权限；HDFS 启动前创建的租户不会注册租户目录，无法使用资源中心。

### 8.2 对象存储配置示例

**AWS S3 / MinIO**（`common.properties` + `aws.yaml`）：
```properties
resource.storage.type=S3
```
```yaml
aws:
  s3:
    credentials.provider.type: AWSStaticCredentialsProvider  # 或 InstanceProfileCredentialsProvider(IAM角色)
    access.key.id: <access.key.id>
    access.key.secret: <access.key.secret>
    region: <region>
    bucket.name: <bucket.name>
    endpoint: <endpoint>     # MinIO: http://minio:9000
```

**阿里云 OSS**（common.properties）：
```properties
resource.storage.type=OSS
resource.alibaba.cloud.access.key.id=<id>
resource.alibaba.cloud.access.key.secret=<secret>
resource.alibaba.cloud.region=cn-hangzhou
resource.alibaba.cloud.oss.bucket.name=dolphinscheduler
resource.alibaba.cloud.oss.endpoint=https://oss-cn-hangzhou.aliyuncs.com
```

**华为 OBS / 腾讯 COS** 类似（COS 配在 `resource-center.yaml`：region + bucket.name + AK/SK，并设 `resource.storage.type=COS`）。

> ABS 注意：Azure Blob 不支持空目录，资源目录下会出现空文件 `<no name>`，不影响使用。

---
