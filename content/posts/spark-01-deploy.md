---
title: "Spark 4.3.0（01）：版本、架构与三大集群部署"
date: 2026-12-02T12:00:00+08:00
draft: false
description: "Spark 4.3.0 版本基线与 4.x 升级变更、集群架构与核心概念、端口与网络拓扑速查、spark-submit 与依赖管理、Standalone 部署与 ZooKeeper HA、YARN 部署与外部 Shuffle 服务、Kubernetes 部署与卷配置。"
tags: ["Spark", "Standalone", "YARN", "Kubernetes"]
series: "Spark 4.3.0 运维"
---

> 整理自 Apache Spark 官方文档（spark.apache.org/docs/latest，对应版本 **4.3.0**），整理日期 2026-12-02。
>
> **本系列**：[01 版本、架构与三大集群部署](/posts/spark-01-deploy/) · [02 资源调度、监控安全与排障](/posts/spark-02-ops/) · [03 场景选型与规模化](/posts/spark-03-scale/)

## 1. 版本基线与升级注意事项

### 当前发布状态（2026-12-02）

| 版本线 | 最新版本 | 发布日期 | 说明 |
|---|---|---|---|
| **Spark 4.x（主线）** | **4.3.0** | 2026-10-30 | 当前推荐生产版本 |
| Spark 4.2 维护线 | 4.2.1 | 2026-10-27 | |
| Spark 4.1 维护线 | 4.1.4 | 2026-10-27 | |
| Spark 3.5 维护线 | 3.5.10 | 2026-11-22 | 并行维护，仍在使用中 |

- Spark 4 系列**仅用 Scala 2.13 预编译**，官方已正式放弃 Scala 2.12 支持。
- Spark 4.0.0 起**最低要求 Java 17**；Hadoop 需 3.5.0+（更低版本 Hadoop 需单独为 Spark 配置 JDK，见 YARN 章节）。
- **Apache Mesos 资源管理器支持已在 4.0 移除**，仍在使用 Mesos 的集群必须迁移到 Standalone / YARN / Kubernetes。

### 4.x 各小版本对运维影响较大的变更

**4.0（相对 3.5）：**
- Shuffle 服务存储后端默认由 LevelDB 改为 **RocksDB**（`spark.shuffle.service.db.backend=ROCKSDB`），升级外部 Shuffle 服务节点时需留意，不会自动迁移数据。
- 外部 Shuffle 服务现在默认会删除已释放 executor 的 shuffle 块（回退：`spark.shuffle.service.removeShuffle=false`）。
- **Event Log 默认开启滚动与压缩**（`spark.eventLog.rolling.enabled`、`spark.eventLog.compress`）——需要评估 History Server 存储容量变化。
- Worker 默认开启周期性清理停止应用的目录（`spark.worker.cleanup.enabled=true`）。
- 日志 MDC 字段名 `mdc.taskName` 改为 `task_name`，**会影响已有的日志解析/告警规则**（回退：`spark.log.legacyTaskNameMdc.enabled=true`）。
- Servlet API 由 `javax` 迁移到 `jakarta`，自定义 UI Filter / 扩展需要适配。
- 推测执行（Speculation）参数放宽：`spark.speculation.multiplier=3`、`spark.speculation.quantile=0.9`（旧值 1.5 / 0.75）。
- K8s：分配批次大小默认由 5 改为 10；PVC 访问模式默认 `ReadWriteOncePod`；executor pod 状态检查会覆盖所有容器（含 sidecar）。

**4.1（相对 4.0）：**
- **Standalone Master 默认开启 REST API**（提交端口 6066），不再需要手动开启；如需关闭用 `spark.master.rest.enabled=false`。
- RDD checkpoint 默认压缩（`spark.checkpoint.compress=true`）。
- S3 默认启用 Hadoop Magic Committer（`spark.hadoop.fs.s3a.committer.magic.enabled=true`）。
- 默认切换到原生 Netty IO 模式（回退：`spark.io.mode.default=NIO`）。
- 所有 `*.blacklist.*` 旧配置名**被直接忽略**，必须改用 Spark 3.1+ 的新命名。

**4.2（相对 4.1）：**
- Master REST API 在 Java 21+ 上使用**虚拟线程**（回退：`spark.master.rest.virtualThread.enabled=false`）。
- K8s executor 分配批次大小默认改为 20（回退：`spark.kubernetes.allocation.batch.size=10`）。
- **K8s 默认启用 NetworkPolicy**：executor pod 只接受来自 driver 和其他 executor 的入站流量。如果集群不支持 NetworkPolicy，或有外部系统需要抓取 executor 指标，需显式排除该 FeatureStep。

**4.3（相对 4.2）：**
- **Standalone 集群模式提交时环境变量过滤**：RPC 提交网关只转发 `SPARK_*` 环境变量（且排除 `SPARK_ENV_LOADED`/`SPARK_HOME`/`SPARK_CONF_DIR`/`SPARK_LOCAL_IP`/`SPARK_LOCAL_HOSTNAME`），`JAVA_HOME`、`HADOOP_CONF_DIR`、`YARN_CONF_DIR`、`LD_LIBRARY_PATH` **不再自动传递到 driver**（回退：`spark.standalone.submit.filterEnvironment=false`）。
- **UI 操作默认启用 CSRF Token + 预检过滤**：非 YARN 场景下必须用 POST；脚本化杀作业需要先获取页面里的 CSRF token 再 POST（可用 `spark.ui.actionsViaGetEnabled=true` 恢复 GET，但 CSRF 校验依然生效）。
- CSP 响应头默认开启（`spark.ui.contentSecurityPolicy.enabled=true`），`spark.ui.xXssProtection` 默认改为 `0`。
- Master REST API 拒绝超过 `spark.master.rest.maxRequestBodySize`（默认 `100m`）的请求体，返回 HTTP 413。
- K8s executor 默认改为**直连 driver pod IP**，不再经过 driver Service（回退：`spark.kubernetes.executor.useDriverPodIP=false`）。
- K8s driver/executor 容器默认 `allowPrivilegeEscalation=false`。
- `spark.rdd.compress` 默认改为 `true`。
- PySpark：`spark.executor.pyspark.memory` 改为按并发 task 数切分（不再是按物理核数），设置过小会导致 Python 任务失败；`spark.task.cpus` 支持小数。

---

## 2. 集群架构与核心概念

```
┌──────────────┐      ┌─────────────────┐
│ Driver       │─────▶│ Cluster Manager │   (Standalone / YARN / Kubernetes)
│ (SparkContext)│      └────────┬────────┘
└──────┬───────┘               │ 分配资源
       │ 下发 Task              ▼
       │              ┌──────────────────┐  ┌──────────────────┐
       └─────────────▶│ Executor (Worker) │  │ Executor (Worker) │ ...
                      └──────────────────┘  └──────────────────┘
```

**执行流程：**
1. Driver 中的 `SparkContext` 连接 **Cluster Manager**（负责跨应用分配资源）。
2. Cluster Manager 在集群节点上为该应用申请 **Executor** 进程（负责计算和缓存数据）。
3. Spark 把应用代码（JAR / Python 文件）分发到各 Executor。
4. `SparkContext` 向 Executor 下发 **Task**。

**关键特性：**
- 每个应用拥有**独立的 Executor 进程**，整个应用生命周期内常驻，Executor 内部用多线程跑 Task。不同应用的 Task 跑在不同 JVM 里，实现进程级隔离——代价是**跨应用（跨 SparkContext）无法直接共享内存数据**，必须借助外部存储。
- Driver 进程必须**在整个生命周期内监听并接受来自 Executor 的连接**，因此 Driver 所在节点必须能被 Worker 节点网络访问到。
- Driver 负责调度 Task，官方建议**Driver 尽量靠近 Worker 节点部署（同一局域网内）**；如果是远程访问，建议通过 RPC 让 Driver 就近提交，而不是把 Driver 跑在远端。

**术语表：**

| 术语 | 含义 |
|---|---|
| Application | 基于 Spark 的用户程序，由一个 Driver 和若干 Executor 组成 |
| Application jar | 用户代码打包的 jar，可以是包含依赖的 uber jar，但**绝不能打包 Hadoop / Spark 自身的库**（运行时由集群提供） |
| Driver | 运行 `main()` 并创建 `SparkContext` 的进程 |
| Cluster Manager | 负责申请资源的外部服务：Standalone / YARN / Kubernetes |
| Deploy Mode | Driver 运行位置：`cluster`（由集群框架在集群内启动 Driver）/ `client`（提交作业的客户端进程本身就是 Driver，默认模式） |
| Worker Node | 能运行应用代码的节点 |
| Executor | 为某个应用启动的进程，跑 Task 并在内存/磁盘上缓存数据 |
| Task | 发送给单个 Executor 执行的最小工作单元 |
| Job | 由一次 Action（如 `save`、`collect`）触发的一组并行 Task |
| Stage | Job 内部按依赖关系切分的 Task 集合（类似 MapReduce 的 map/reduce 阶段） |

---

## 3. 端口与网络拓扑速查

| 通信方向 | 端口 | 配置项 / 环境变量 |
|---|---|---|
| 浏览器 → Standalone Master UI | 8080 | `spark.master.ui.port` / `SPARK_MASTER_WEBUI_PORT` |
| 浏览器 → Standalone Worker UI | 8081 | `spark.worker.ui.port` / `SPARK_WORKER_WEBUI_PORT` |
| Driver/Worker → Master | 7077 | `SPARK_MASTER_PORT`（"0" 表示随机） |
| REST 提交 → Master | 6066 | `spark.master.rest.port` / `spark.master.rest.enabled` |
| Master → Worker | 随机 | `SPARK_WORKER_PORT` |
| 浏览器 → 应用 UI（Driver） | 4040 | `spark.ui.port` |
| 浏览器 → History Server | 18080 | `spark.history.ui.port` |
| Executor → Driver | 随机 | `spark.driver.port`（"0" 表示随机） |
| Executor/Driver Block Manager | 随机 | `spark.blockManager.port` |
| 外部 Shuffle 服务 | 7337 | `spark.shuffle.service.port` |

> **注意**：Spark 集群本质上是私有服务，默认**没有开启任何认证**，官方明确要求限制网络访问来源（详见系列 02《安全加固》篇）。Standalone 模式尤其**不支持细粒度访问控制**。

---

## 4. spark-submit 通用提交方式

`spark-submit` 用统一接口对接所有 Cluster Manager，应用代码无需针对不同集群做适配。

```bash
./bin/spark-submit \
  --class <main-class> \
  --master <master-url> \
  --deploy-mode <deploy-mode> \
  --conf <key>=<value> \
  ... # 其他选项
  <application-jar> \
  [application-arguments]
```

**常用参数：**

| 参数 | 说明 |
|---|---|
| `--class` | 应用入口类，如 `org.apache.spark.examples.SparkPi` |
| `--master` | 集群 Master URL，如 `spark://23.195.26.187:7077` |
| `--deploy-mode` | `cluster`（Driver 跑在 Worker 节点）或 `client`（Driver 跑在本地客户端进程，**默认值**） |
| `--conf` | 任意 Spark 配置项，格式 `key=value`；值含空格需加引号；多个配置分多次传 |
| `application-jar` | 打包好的 jar 路径，必须**集群内全局可见**（如 `hdfs://` 或所有节点都存在的 `file://` 路径） |
| `application-arguments` | 传给 `main()` 方法的参数 |

**Deploy Mode 选择建议：**
- `client`：Driver 就跑在 `spark-submit` 客户端进程里，I/O 直接连控制台。适合从与 Worker 同机房的网关机提交，或交互式使用（spark-shell）。
- `cluster`：适合客户端距离 Worker 节点较远（比如笔记本提交）的场景，减少 Driver–Executor 网络延迟。
- **Standalone 模式不支持 Python 应用使用 cluster 部署模式**。
- Standalone cluster 模式加 `--supervise` 可以让 Driver 异常退出（非零退出码）时自动重启。

**Master URL 一览：**

| Master URL | 含义 |
|---|---|
| `local` | 本地单线程运行，无并行度 |
| `local[K]` | 本地 K 个工作线程（建议等于 CPU 核数） |
| `local[K,F]` | K 个线程，F 为最大失败次数（`spark.task.maxFailures`） |
| `local[*]` | 线程数 = 逻辑核心数 |
| `local-cluster[N,C,M]` | **仅用于单元测试**，在单 JVM 内模拟 N 个 worker、每个 C 核、M MiB 内存的集群 |
| `spark://HOST:PORT` | Spark Standalone 集群 Master（默认端口 **7077**） |
| `spark://HOST1:PORT1,HOST2:PORT2` | Standalone + ZooKeeper HA 模式，需列出所有 Master 地址 |
| `yarn` | YARN 集群，`client`/`cluster` 由 `--deploy-mode` 决定；集群地址从 `HADOOP_CONF_DIR` / `YARN_CONF_DIR` 读取 |
| `k8s://HOST:PORT` | Kubernetes 集群，HOST:PORT 是 K8s API Server 地址；默认走 TLS，如需关闭用 `k8s://http://HOST:PORT` |

**依赖管理：**
- 打成 assembly（uber）jar：sbt 用 sbt-assembly，Maven 用 maven-shade-plugin。
- **Spark 和 Hadoop 依赖必须标记为 `provided`**，由集群运行时提供，不要打进包里。
- Python 依赖用 `--py-files` 分发 `.py`/`.zip`/`.egg` 文件；多文件场景优先用 `.zip`/`.egg`。
- `--jars`：逗号分隔的 jar 列表，自动分发到集群并加入 driver/executor 的 classpath；**不支持目录通配展开**。
- URL Scheme 选择：
  - `file:` —— 绝对路径或 `file:/` URI，由 Driver 的 HTTP 文件服务器提供，Executor 从这里拉取。
  - `hdfs:`/`http:`/`https:`/`ftp:` —— 按 URI 直接拉取。
  - `local:` —— 文件必须**已经存在于每个 Worker 节点**，无网络 IO，适合大 JAR 预先分发到各节点或通过 NFS/GlusterFS 共享的场景。
- `--packages`：Maven 坐标（自动解析传递依赖）；`--repositories`：额外的仓库地址（可在 URI 里嵌账号密码，需谨慎）。
- JAR/文件会被复制到 Executor 节点每个 SparkContext 的工作目录，**长期运行会累积占用磁盘**：YARN 下自动清理；Standalone 下需配置 `spark.worker.cleanup.appDataTtl`。

**配置文件优先级：**
- `--properties-file <file>` 指定配置文件；不指定时默认读取 `$SPARK_HOME/conf/spark-defaults.conf`。
- `--load-spark-defaults` 可在指定了 properties-file 的情况下，仍然强制加载 `spark-defaults.conf`（适合"系统级默认值 + 用户/集群级覆盖"的场景）。
- 优先级：代码里 `SparkConf` 显式设置 > `spark-submit` 命令行参数 > 配置文件。
- `--verbose` 可打印详细的配置来源调试信息。


---

## 5. Standalone 集群部署

Standalone 是 Spark 自带的集群管理器，部署最简单，适合快速搭建中小规模集群或测试环境；生产环境大规模场景通常选 YARN / Kubernetes。

### 5.1 安装

把编译好的 Spark（官方预编译包或自行源码构建）放到集群**每个节点**上。默认**不开启任何认证等安全特性**，如果集群暴露在不可信网络中，必须先做安全加固（见系列 02《安全加固》篇）。

### 5.2 手动启动集群

```bash
./sbin/start-master.sh                          # 启动后打印 spark://HOST:PORT 格式的 Master URL
./sbin/start-worker.sh <master-spark-URL>       # 把 worker 连接到 master
```

- Master 的 Web UI 默认在 `http://localhost:8080`，页面上能看到 Master URL。
- 新 worker 会显示在 Master UI 里，附带 CPU/内存信息（内存显示的是总内存减去为 OS 预留的 1 GiB）。

**Master/Worker 启动参数：**

| 参数 | 说明 |
|---|---|
| `-h HOST` / `--host HOST` | 监听的 hostname |
| `-p PORT` / `--port PORT` | 服务端口（Master 默认 **7077**，Worker 默认随机） |
| `--webui-port PORT` | Web UI 端口（Master 默认 **8080**，Worker 默认 **8081**） |
| `-c CORES` / `--cores CORES` | Spark 应用可用总核数（默认全部；**仅 Worker**） |
| `-m MEM` / `--memory MEM` | 可用内存，如 `1000M`/`2G`（默认总内存 − 1 GiB；**仅 Worker**） |
| `-d DIR` / `--work-dir DIR` | 临时空间 + 作业输出日志目录（默认 `SPARK_HOME/work`；**仅 Worker**） |
| `--properties-file FILE` | 自定义配置文件（默认 `conf/spark-defaults.conf`） |

### 5.3 集群启动脚本（批量管理）

在 `conf/workers` 里每行写一个 worker 主机名（没有该文件则默认 localhost）。Master 通过**免密 SSH** 并行连接所有 worker；如需串行手动输密码，设置 `SPARK_SSH_FOREGROUND`。

`$SPARK_HOME/sbin` 下的脚本：
- 启动：`start-master.sh`、`start-workers.sh`（启动 `conf/workers` 里的所有主机）、`start-worker.sh`、`start-connect-server.sh`、`start-all.sh`
- 停止：`stop-master.sh`、`stop-worker.sh`、`stop-workers.sh`、`stop-connect-server.sh`、`stop-all.sh`

> 注意：这些脚本要在**目标 Master 机器上**执行，而不是本地；**启动脚本不支持 Windows**，Windows 下需要手动逐个启动守护进程。

### 5.4 `conf/spark-env.sh` 关键环境变量

从 `conf/spark-env.sh.template` 复制创建，**需要同步分发到所有 Worker 机器**：

| 变量 | 说明 / 默认值 |
|---|---|
| `SPARK_MASTER_HOST` | Master 绑定的 hostname/IP |
| `SPARK_MASTER_PORT` | Master 端口（默认 7077） |
| `SPARK_MASTER_WEBUI_PORT` | Master UI 端口（默认 8080） |
| `SPARK_MASTER_OPTS` | 仅 Master 生效的 `-Dx=y` 属性 |
| `SPARK_LOCAL_DIRS` | 磁盘临时空间（map 输出/RDD），建议用本地快速磁盘，可逗号分隔多个路径 |
| `SPARK_LOG_DIR` | 日志目录（默认 `SPARK_HOME/logs`） |
| `SPARK_LOG_MAX_FILES` | 最大日志文件数（默认 5） |
| `SPARK_PID_DIR` | PID 文件目录（默认 `/tmp`） |
| `SPARK_WORKER_CORES` | Worker 可供 Spark 应用使用的核数（默认全部） |
| `SPARK_WORKER_MEMORY` | Worker 可供 Spark 应用使用的内存，如 `1000m`、`2g`（默认总内存 − 1 GiB）；单个应用内存用 `spark.executor.memory` 控制 |
| `SPARK_WORKER_PORT` | Worker 端口（默认随机） |
| `SPARK_WORKER_WEBUI_PORT` | Worker UI 端口（默认 8081） |
| `SPARK_WORKER_DIR` | 应用工作目录（含日志，默认 `SPARK_HOME/work`） |
| `SPARK_WORKER_OPTS` | 仅 Worker 生效的 `-Dx=y` 属性 |
| `SPARK_DAEMON_MEMORY` | Master/Worker 守护进程内存（默认 1g） |
| `SPARK_DAEMON_JAVA_OPTS` | 守护进程 JVM 参数（`-Dx=y`） |
| `SPARK_DAEMON_CLASSPATH` | 守护进程 classpath |
| `SPARK_PUBLIC_DNS` | Master/Worker 的公网 DNS 名称 |

**`SPARK_MASTER_OPTS` 里常用的属性（运维视角）：**

| 属性 | 默认值 | 说明 |
|---|---|---|
| `spark.master.ui.port` | 8080 | Master UI 端口 |
| `spark.master.ui.decommission.allow.mode` | LOCAL | `/workers/kill` 接口的权限：LOCAL/DENY/ALLOW |
| `spark.master.ui.historyServerUrl` | 无 | 关联的 History Server 地址 |
| `spark.master.rest.enabled` | true | 是否开启 Master REST API |
| `spark.master.rest.port` | 6066 | REST API 端口 |
| `spark.deploy.retainedApplications` / `retainedDrivers` | 200 | UI 中保留展示的已完成应用/Driver 数量 |
| `spark.deploy.spreadOutApps` / `spreadOutDrivers` | true | true = 尽量分散到不同节点（利于 HDFS 数据本地性）；false = 尽量集中（利于计算密集型任务减少跨节点通信） |
| `spark.deploy.defaultCores` | Int.MaxValue | 未设置 `spark.cores.max` 的应用默认可用的核数上限 |
| `spark.deploy.maxExecutorRetries` | 10 | 连续 executor 失败多少次后移除该应用（-1 表示不限制） |
| `spark.deploy.maxDrivers` | Int.MaxValue | 最大同时运行的 Driver 数 |
| `spark.worker.timeout` | 60 | 多少秒没收到心跳就认为 worker 失联 |
| `spark.dead.worker.persistence` | 15 | 失联 worker 在 UI 中保留展示的时长（(15+1)×timeout） |

**`SPARK_WORKER_OPTS` 里常用的属性：**

| 属性 | 默认值 | 说明 |
|---|---|---|
| `spark.worker.cleanup.enabled` | true | 周期性清理已停止应用的工作目录（配合 `spark.shuffle.service.db.enabled=true` 时需要显式开启） |
| `spark.worker.cleanup.interval` | 1800s | 清理周期 |
| `spark.worker.cleanup.appDataTtl` | 604800（7天） | 工作目录保留时长 |
| `spark.shuffle.service.db.enabled` | true | 持久化外部 Shuffle 服务状态（**仅 Standalone**） |
| `spark.shuffle.service.db.backend` | ROCKSDB | ROCKSDB 或 LEVELDB（已废弃） |
| `spark.storage.cleanupFilesAfterExecutorExit` | true | Executor 退出后清理非 shuffle 文件 |

### 5.5 资源调度特点

- Standalone 模式下应用间调度**只支持 FIFO**，默认一个应用会占用集群全部核心。需要用 `spark.cores.max` 限制单个应用核数，或者在 `conf/spark-env.sh` 里设置集群级默认值 `SPARK_MASTER_OPTS="-Dspark.deploy.defaultCores=<value>"`。
- 如果设置了 `spark.executor.cores`，同一个应用的多个 executor 可以共享一个 worker 节点；否则每个 executor 会占用该 worker 全部核心（每轮调度每个应用每个 worker 只分配一个 executor）。

### 5.6 高可用（HA）

Worker 故障可以容忍，但 **Master 是单点故障**——Master 挂掉后无法创建新应用（已有应用不受影响）。两种恢复方案：

**方案 A：ZooKeeper 多 Master（生产推荐）**
- 多个 Master 共享一个 ZooKeeper 实例做 Leader 选举和状态存储。故障切换耗时约 **1-2 分钟**，期间只影响**新应用**提交，已运行应用不受影响。
- 通过 `SPARK_DAEMON_JAVA_OPTS` 配置 `spark.deploy.recoveryMode=ZOOKEEPER` + `spark.deploy.zookeeper.url` + `spark.deploy.zookeeper.dir`。
- 启动多个 Master 进程时使用**相同的 ZooKeeper URL 和目录**；Master 可以随时增删。
- 应用/Worker 提交时传入 Master 列表：`spark://host1:port1,host2:port2`，初次注册到当前 Leader 后，故障切换自动处理（新 Leader 会主动联系已注册的应用/Worker）。
- **坑**：如果 ZooKeeper 配置不正确，多个 Master 会都认为自己是 Leader 并独立调度，导致集群状态混乱。

**方案 B：单机文件系统恢复（配合进程监控如 monit）**
- `spark.deploy.recoveryMode=FILESYSTEM`，把足够恢复已注册应用/Worker 的状态写入 `spark.deploy.recoveryDirectory`。
- 缺点：`stop-master.sh` **不会清理恢复状态文件**，下次启动会进入恢复模式，额外增加约 1 分钟启动时间（等待旧的 Worker/客户端超时）。

**恢复模式相关配置：**

| 属性 | 默认值 | 说明 |
|---|---|---|
| `spark.deploy.recoveryMode` | NONE | NONE / FILESYSTEM / ROCKSDB / ZOOKEEPER / CUSTOM |
| `spark.deploy.recoveryDirectory` | "" | 恢复状态目录（recoveryMode 或压缩算法变化后需手动清理） |
| `spark.deploy.recoveryCompressionCodec` | 无 | none/lz4/lzf/snappy/zstd，仅 FILESYSTEM 模式生效 |
| `spark.deploy.recoveryTimeout` | 无 | 默认取 `spark.worker.timeout` |
| `spark.deploy.zookeeper.url` | 无 | ZooKeeper 地址（ZOOKEEPER 模式必填） |
| `spark.deploy.zookeeper.dir` | 无 | ZooKeeper 中存储恢复状态的目录 |

### 5.7 REST 提交接口（4.1 起默认开启）

`spark.master.rest.enabled=true`（默认已开启），端口 6066，接口路径 `http://[host:port]/v1/submissions/[action]`：

| Action | 方法 | 说明 |
|---|---|---|
| `create` | POST | 提交作业 |
| `kill` | POST | 杀指定作业 |
| `killall` | POST | 杀所有作业 |
| `status` | GET | 查询状态 |
| `clear` | POST | 清理记录 |

示例（提交一个 Python 作业）：
```bash
curl -XPOST http://IP:PORT/v1/submissions/create \
--header "Content-Type:application/json;charset=UTF-8" \
--data '{
  "appResource": "",
  "sparkProperties": {
    "spark.master": "spark://master:7077",
    "spark.app.name": "Spark Pi",
    "spark.driver.memory": "1g",
    "spark.driver.cores": "1",
    "spark.jars": ""
  },
  "mainClass": "org.apache.spark.deploy.SparkSubmit",
  "action": "CreateSubmissionRequest",
  "appArgs": [ "/opt/spark/examples/src/main/python/pi.py", "10" ]
}'
```

杀掉被 `--supervise` 托管的故障应用：
```bash
./bin/spark-class org.apache.spark.deploy.Client kill <master url> <driver ID>
```
Driver ID 可在 `http://<master url>:8080` 页面找到。

### 5.8 监控与日志

- Master UI 端口 **8080**，Worker UI 端口 **8081**。
- 每个作业的日志在各 Worker 的工作目录下（默认 `SPARK_HOME/work`），有 `stdout` 和 `stderr` 两个文件。

---

## 6. YARN 集群部署

### 6.1 前置要求

- **Java**：Hadoop 3.5.0+ 才支持 Java 17；Spark 4.0+ 要求 Java 17+。如果 Hadoop 版本低于 3.5.0，需要单独为 Spark 配置不同的 JDK（见 6.9）。
- **`HADOOP_CONF_DIR` 或 `YARN_CONF_DIR`** 必须指向包含 Hadoop 客户端配置的目录，用于写 HDFS 和连接 YARN ResourceManager；这些配置会被分发到集群，保证所有容器读到一致的配置。
- 发行包分两种：
  - **with-hadoop**：自带 Hadoop 运行时，默认**不会**主动填充 YARN 的 classpath（避免 jar 冲突）；需要时设 `spark.yarn.populateHadoopClasspath=true`。
  - **no-hadoop**：体积更小，默认会填充 YARN classpath 以获取 Hadoop 运行时（`spark.yarn.populateHadoopClasspath=true` 默认生效）。
- **分发 Spark jars**：设置 `spark.yarn.archive` 或 `spark.yarn.jars`（如 `hdfs:///some/path`，支持通配符）。都不设置时，Spark 会把 `$SPARK_HOME/jars` 打包上传到分布式缓存。

### 6.2 提交作业

YARN 模式下 ResourceManager 地址来自 Hadoop 配置，`--master` 直接写 `yarn` 即可：

**Cluster 模式：**
```bash
./bin/spark-submit --class org.apache.spark.examples.SparkPi \
    --master yarn \
    --deploy-mode cluster \
    --driver-memory 4g \
    --executor-memory 2g \
    --executor-cores 1 \
    --queue thequeue \
    examples/jars/spark-examples*.jar \
    10
```

**Client 模式：**
```bash
./bin/spark-shell --master yarn --deploy-mode client
```

`--files localtest.txt#appSees.txt` 可以把本地文件上传后在集群内以 `appSees.txt` 这个名字引用（重命名语法）。

### 6.3 Client vs Cluster 模式差异（YARN 特有）

| | Cluster 模式 | Client 模式 |
|---|---|---|
| Driver 位置 | 在 Application Master 内部（由 YARN 管理），客户端提交后可以退出 | 在客户端进程里 |
| AM 角色 | 运行 Driver 本身 | 只负责向 YARN 申请资源 |
| AM 内存配置项 | `spark.driver.memory` | `spark.yarn.am.memory`（默认 `512m`） |
| AM 核数配置项 | `spark.driver.cores` | `spark.yarn.am.cores`（默认 `1`） |
| AM 额外 JVM 参数 | `spark.driver.extraJavaOptions` | `spark.yarn.am.extraJavaOptions`（不允许设置 `-Xmx`） |
| 本地目录 | Executor 和 Driver 都用 YARN 的 `yarn.nodemanager.local-dirs`，**`spark.local.dir` 被忽略** | Executor 用 YARN local-dirs；Driver 用 `spark.local.dir` |
| 环境变量控制 | `spark.yarn.appMasterEnv.*` 控制 Driver 的环境变量 | `spark.yarn.appMasterEnv.*` 只控制 Executor 启动器的环境变量 |

### 6.4 关键配置项

| 属性 | 默认值 | 说明 |
|---|---|---|
| `spark.yarn.am.memory` | 512m | Client 模式 AM 堆内存 |
| `spark.yarn.am.cores` | 1 | Client 模式 AM 核数 |
| `spark.yarn.am.waitTime` | 100s | Cluster 模式下 AM 等待 SparkContext 初始化的时间 |
| `spark.yarn.am.memoryOverhead` | AM内存 × 0.10，最小 384MB | 与 `spark.driver.memoryOverhead` 语义相同，但针对 Client 模式 AM |
| `spark.yarn.queue` | default | YARN 队列（也可用 `--queue` 参数） |
| `spark.executor.instances` | 2 | 静态分配的 executor 数量 |
| `spark.yarn.jars` / `spark.yarn.archive` | 无 | 分发 Spark jars 的方式 |
| `spark.yarn.stagingDir` | 用户主目录 | 临时文件上传目录 |
| `spark.yarn.dist.archives` / `dist.files` / `dist.jars` | 无 | 分发归档/文件/jar |
| `spark.yarn.scheduler.heartbeat.interval-ms` | 3000 | 心跳间隔（上限为 `yarn.am.liveness-monitor.expiry-interval-ms` 的一半） |
| `spark.yarn.historyServer.address` | 无 | History Server 地址（不带 scheme） |
| `spark.yarn.maxAppAttempts` | 取 `yarn.resourcemanager.am.max-attempts` | AM 最大重试次数 |
| `spark.yarn.submit.waitAppCompletion` | true | Cluster 模式下客户端是否等待应用结束 |
| `spark.yarn.executor.oomKill.enabled` | true | 给 executor JVM 加 `-XX:OnOutOfMemoryError='kill %p'` |
| `spark.yarn.tags` / `spark.yarn.priority` | 无 | 应用标签 / 优先级（优先级仅对 FIFO 调度生效） |
| `spark.yarn.populateHadoopClasspath` | with-hadoop 为 false / no-hadoop 为 true | 是否填充 Hadoop classpath |

**内存字符串单位**：必须用小写后缀 `k`/`m`/`g`/`t`/`p`（kibi/mebi/gibi/tebi/pebibytes）。

### 6.5 日志排查

**开启日志聚合**（`yarn.log-aggregation-enable`）：日志会被复制到 HDFS，用以下命令查看：
```bash
yarn logs -applicationId <app ID>
```
日志目录由 `yarn.nodemanager.remote-app-log-dir`（可加 `-suffix`）决定。想在 Spark Web UI 的 Executors 页看到日志，需要 Spark History Server + MapReduce History Server，并在 `yarn-site.xml` 里配置 `yarn.log.server.url`。

**未开启日志聚合**：日志保留在本地 `YARN_APP_LOGS_DIR`（通常是 `/tmp/logs` 或 `$HADOOP_HOME/logs/userlogs`），按 app ID / container ID 组织。

**调试容器启动环境变量**：调大 `yarn.nodemanager.delete.debug-delay-sec`（如 `36000`），然后检查 `yarn.nodemanager.local-dirs`（需要管理员权限并重启 NodeManager）。

**自定义 log4j2**，三种方式（优先级从低到高）：
1. 编辑 `$SPARK_CONF_DIR/log4j2.properties`（最低优先级）。
2. `-Dlog4j.configurationFile=<path>` 加到 `spark.driver.extraJavaOptions`/`spark.executor.extraJavaOptions`（要用显式的 `file:` 协议，且文件必须在所有节点上都存在）。
3. 通过 `--files` 上传 `log4j2.properties`（AM 和 Executor 共用一份配置，同节点场景可能产生日志文件冲突）。

### 6.6 外部 Shuffle 服务（每个 NodeManager 上部署）

1. 用 YARN profile 构建 Spark（预编译发行版可跳过）。
2. 找到 `spark-<version>-yarn-shuffle.jar`（源码构建在 `$SPARK_HOME/common/network-yarn/target/scala-<version>`，发行版在 `yarn` 目录下）。
3. 把该 jar 加到**每个 NodeManager** 的 classpath。
4. 在 `yarn-site.xml` 里配置：`yarn.nodemanager.aux-services` 加上 `spark_shuffle`，并设置 `yarn.nodemanager.aux-services.spark_shuffle.class` = `org.apache.spark.network.yarn.YarnShuffleService`。
5. 增大 NodeManager 堆内存：在 `etc/hadoop/yarn-env.sh` 里设置 `YARN_HEAPSIZE`（默认 1000）。
6. **重启所有 NodeManager**。

额外配置：
- `spark.yarn.shuffle.stopOnFailure`（默认 false）：shuffle 服务初始化失败时是否停掉 NM。
- `spark.shuffle.service.db.backend`（默认 ROCKSDB，LEVELDB 已废弃，**不会自动迁移数据**）。

### 6.7 GPU/FPGA 等异构资源

- YARN 3.1.0+ 支持资源调度；Spark 会自动把 `gpu`/`fpga` 请求翻译成 `yarn.io/gpu`/`yarn.io/fpga`（如 `spark.executor.resource.gpu.amount=2`）。
- 自定义资源需要同时设置 YARN 侧和 Spark 侧配置，如 `spark.yarn.executor.resource.acceleratorX.amount=2` 和 `spark.executor.resource.acceleratorX.amount=2`。
- YARN 不会上报资源地址，需要用户自己提供**发现脚本**（示例：`examples/src/main/scripts/getGpusResources.sh`），脚本要可执行、只有可信用户可写，并向 STDOUT 输出 JSON 格式的资源信息。

### 6.8 Kerberos 认证

- Spark 在 YARN 模式下会自动为 staging 目录所在文件系统获取委托令牌（delegation token）。
- 关键配置：`spark.kerberos.keytab`、`spark.kerberos.principal`（等价于 `--keytab`/`--principal`）；`spark.yarn.kerberos.relogin.period`（默认 `1m`，TGT 续期检查间隔）。
- 排障：`export HADOOP_JAAS_DEBUG=true`，加 JVM 参数 `-Dsun.security.krb5.debug=true -Dsun.security.spnego.debug=true`；对 `org.apache.spark.deploy.yarn.Client` 开 DEBUG 日志可以看到所有已获取 token 及过期时间。

### 6.9 不同 JDK 版本共存

如果提交进程和 YARN 容器需要不同的 JDK：
```bash
export JAVA_HOME=/opt/openjdk-17
./bin/spark-submit --class path.to.your.Class --master yarn \
    --conf spark.yarn.appMasterEnv.JAVA_HOME=/opt/openjdk-17 \
    --conf spark.executorEnv.JAVA_HOME=/opt/openjdk-17 \
    <app jar> [app options]
```
或者用 `--archives path/to/openjdk-21.tar.gz` 分发 JDK，配合 `JAVA_HOME=./openjdk-21.tar.gz/openjdk-21`。
> 注意：同一个应用内所有 JVM 进程最好用相同 JDK 版本，否则可能出现序列化问题。

---

## 7. Kubernetes 集群部署

### 7.1 前置要求

- Kubernetes 集群版本 **>= 1.34**（4.3.0 文档要求），需能通过 `kubectl` 访问；建议核对与所用 Spark 版本捆绑的 fabric8 kubernetes-client 的兼容性。
- 测试环境可用 minikube（需开启 DNS 插件），单个 executor 至少需要 **3 CPU / 4 GB 内存**。
- 需要有 `list`/`create`/`edit`/`delete` pods 的权限（`kubectl auth can-i <verb> pods` 验证）；**Driver 使用的 ServiceAccount 必须能创建 pods、services、configmaps**。
- Kubernetes DNS 必须已配置。
- 默认**不开启认证**；`hostPath` 卷有已知安全风险，集群管理员应使用 **Pod Security Admission Controller** 加以限制。镜像默认以 **UID 185** 运行，如需修改可用自定义镜像（`docker-image-tool.sh -u <uid>`）或 pod template 的 `runAsUser`。

### 7.2 工作原理

`spark-submit` 创建 Driver pod → Driver 创建/连接 Executor pods → 应用结束后 Executor 自动终止，Driver pod 保留为 "completed" 状态（不占用资源）。与 K8s API 通信基于 **fabric8** 客户端。另有独立项目 **Apache Spark Kubernetes Operator** 提供声明式的 `SparkApp`/`SparkCluster` 自定义资源。

### 7.3 镜像构建

- Dockerfile 位于 `kubernetes/dockerfiles/`，用以下命令构建并推送：
  ```bash
  ./bin/docker-image-tool.sh -r <repo> -t my-tag build
  ./bin/docker-image-tool.sh -r <repo> -t my-tag push
  ```
- 额外的语言绑定镜像（可选）：PySpark 用 `-p ./kubernetes/dockerfiles/spark/bindings/python/Dockerfile`，SparkR 用 `-R ./kubernetes/dockerfiles/spark/bindings/R/Dockerfile`。
- 也可以直接用官方发布镜像：**`apache/spark:<version>`**（Docker Hub）。

### 7.4 提交作业

**Cluster 模式：**
```bash
./bin/spark-submit \
    --master k8s://https://<k8s-apiserver-host>:<k8s-apiserver-port> \
    --deploy-mode cluster \
    --name spark-pi \
    --class org.apache.spark.examples.SparkPi \
    --conf spark.executor.instances=5 \
    --conf spark.kubernetes.container.image=<spark-image> \
    local:///path/to/examples.jar
```
- Master 必须是 `k8s://<host>:<port>` 格式，**端口必填**；不写 scheme 默认走 `https`（如需关闭 TLS 用 `k8s://http://...`）。可以用 `kubectl cluster-info` 或 `kubectl proxy`（配合 `k8s://http://127.0.0.1:8001`）获取地址。
- `spark.app.name`/`--name` 会用于命名 K8s 资源，必须是小写字母数字加 `-`/`.`，且首尾为字母数字。
- `local://` URI 表示 jar 已经在镜像内部。

**Client 模式**（2.4.0 起支持）：Driver 可以跑在 pod 里或宿主机上，Executor 必须能通过可路由的 host/port 访问到 Driver；建议用 headless service 配唯一标签，并显式设置 `spark.driver.host` 和 `spark.driver.port`。设置 `spark.kubernetes.driver.pod.name` 可以让 Executor 通过 OwnerReference 关联到 Driver pod，实现自动垃圾回收。

### 7.5 依赖管理

- 远程 URI（HDFS/HTTP）直接引用；`local://` 引用镜像内已有的依赖（配合 `SPARK_EXTRA_CLASSPATH` 环境变量）；客户端上传用 `file://`：
  ```bash
  --packages org.apache.hadoop:hadoop-aws:3.4.1
  --conf spark.kubernetes.file.upload.path=s3a://<s3-bucket>/path
  --conf spark.hadoop.fs.s3a.access.key=...
  file:///full/path/to/app.jar
  ```
  同样适用于 `spark.jars`、`spark.files`、`spark.archives`。**注意**：上传是扁平结构，文件名必须唯一。

### 7.6 命名空间、ServiceAccount、RBAC

```bash
kubectl create serviceaccount spark
kubectl create clusterrolebinding spark-role --clusterrole=edit --serviceaccount=default:spark --namespace=default
```
提交时用 `--conf spark.kubernetes.authenticate.driver.serviceAccountName=spark` 指定。默认 ServiceAccount 是 `default`。用 `Role`（而非 `ClusterRole`）就够了，因为 Executor 和 Driver 在同一命名空间。

> 注意：如果同时提交了 CA 证书/密钥/Token 文件用于挂载 Secret，`serviceAccountName` 设置会被忽略（Spark 会打警告日志），此时要改用 `spark.kubernetes.authenticate.driver.mounted.*` 系列配置。

### 7.7 卷（Volumes）

支持 `hostPath`、`emptyDir`、`nfs`、`persistentVolumeClaim`：
```
--conf spark.kubernetes.driver.volumes.[VolumeType].[VolumeName].mount.path=<path>
--conf spark.kubernetes.driver.volumes.[VolumeType].[VolumeName].mount.readOnly=<true|false>
--conf spark.kubernetes.driver.volumes.[VolumeType].[VolumeName].options.[OptionName]=<value>
```
（Executor 用 `spark.kubernetes.executor.` 前缀。）

动态分配场景下的按需 PVC：
```
spark.kubernetes.executor.volumes.persistentVolumeClaim.data.options.claimName=OnDemand
spark.kubernetes.executor.volumes.persistentVolumeClaim.data.options.storageClass=gp
spark.kubernetes.executor.volumes.persistentVolumeClaim.data.options.sizeLimit=500Gi
```

**本地存储/临时目录**：卷名必须以 `spark-local-dir-` 开头（如 `spark-local-dir-1`）；Shuffle 数据恢复插件：`spark.shuffle.sort.io.plugin.class=org.apache.spark.shuffle.KubernetesLocalDiskShuffleDataIO`；默认回退方案是按 `SPARK_LOCAL_DIRS` 用 `emptyDir`；如果想用内存盘：`spark.kubernetes.local.dirs.tmpfs=true`（会占用 pod 内存配额，需要相应调大 `spark.{driver,executor}.memoryOverheadFactor`）。

### 7.8 应用管理与调试

```bash
# 杀掉应用（submission ID 格式：namespace:driver-pod-name，支持通配符）
spark-submit --kill spark:spark-pi-1547948636094-driver --master k8s://...
# 查询状态
spark-submit --status spark:spark-pi-1547948636094-driver --master k8s://...
# 看 Driver 日志
kubectl -n=<namespace> logs -f <driver-pod-name>
# 端口转发访问 Driver UI
kubectl port-forward <driver-pod-name> 4040:4040   # 然后访问 http://localhost:4040
```
删除 Driver pod 会连带清理整个应用。

### 7.9 动态分配限制（重要）

**外部 Shuffle 服务在 Kubernetes 上尚未支持**（官方文档明确列在 "Future Work"），"作业队列与资源管理" 同样还在规划中。目前 K8s 上的动态分配依赖**按需 PVC 本地目录**实现，Executor 下线走优雅下线脚本（`/opt/decom.sh`）和 `spark.kubernetes.executor.decommissionLabel`；Executor PVC 配合 `spark.kubernetes.dynamicAllocation.deleteGracePeriod=5s`。

### 7.10 关键配置项（节选）

| 属性 | 默认值 | 说明 |
|---|---|---|
| `spark.kubernetes.container.image` | 无（**必填**） | 容器镜像 |
| `spark.kubernetes.container.image.pullPolicy` | IfNotPresent | 拉取策略 |
| `spark.kubernetes.namespace` | default | 命名空间 |
| `spark.kubernetes.context` | 当前 kubectl context | 集群上下文 |
| `spark.kubernetes.driver.pod.name` | 自动生成（app-name + 时间戳） | Driver pod 名 |
| `spark.kubernetes.executor.podNamePrefix` | 无 | Executor pod 名前缀（≤47字符，命名空间内必须唯一） |
| `spark.kubernetes.memoryOverheadFactor` | 0.1（JVM）/ 0.40（非 JVM） | 内存 overhead 系数 |
| `spark.kubernetes.allocation.batch.size` | 20 | 批量分配 executor 的批次大小 |
| `spark.kubernetes.allocation.pods.allocator` | direct | 分配器类型（还支持 statefulset、deployment） |
| `spark.kubernetes.submission.waitAppCompletion` | true | 提交后是否等待应用结束 |
| `spark.kubernetes.file.upload.path` | 无 | `file://` 依赖上传路径 |
| `spark.kubernetes.executor.deleteOnTermination` | true | Executor 终止后是否删除 pod |
| `spark.kubernetes.executor.checkAllContainers` | true | 检查 pod 状态时是否覆盖所有容器（含 sidecar） |
| `spark.kubernetes.executor.useDriverPodIP` | true（4.3起） | Executor 直连 Driver pod IP 而非 Service |
| `spark.kubernetes.securityContext.allowPrivilegeEscalation` | false（4.3起） | 是否允许容器提权 |
| `spark.kubernetes.{driver,executor,scheduler}.scheduler.name` | 无 | 自定义调度器（如 Volcano/YuniKorn） |
