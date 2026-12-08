---
title: "Spark 4.3.0（02）：资源调度、监控安全与排障"
date: 2026-12-02T13:00:00+08:00
draft: false
description: "内存模型与资源配置、动态资源分配与应用内调度（FIFO/FAIR）、监控体系（Web UI/History Server/REST API/Metrics）、安全加固（RPC 认证/SSL/AES/ACL/Kerberos）、硬件规划、JVM 与 GC 调优、运维命令速查、故障排查 Checklist。"
tags: ["Spark", "监控", "安全", "性能调优"]
series: "Spark 4.3.0 运维"
---

> 整理自 Apache Spark 官方文档（spark.apache.org/docs/latest，对应版本 **4.3.0**），整理日期 2026-12-02。
>
> **本系列**：[01 版本、架构与三大集群部署](/posts/spark-01-deploy/) · [02 资源调度、监控安全与排障](/posts/spark-02-ops/) · [03 场景选型与规模化](/posts/spark-03-scale/) · [04 故障排查实战](/posts/spark-04-troubleshooting/)

## 1. 资源配置与内存模型

### 1.1 内存相关核心配置

| 属性 | 默认值 | 说明 |
|---|---|---|
| `spark.driver.memory` | 1g | **Client 模式下无法通过 `SparkConf` 代码设置**（Driver JVM 已经启动），必须用 `--driver-memory` 参数或配置文件 |
| `spark.driver.memoryOverhead` | driverMemory × overheadFactor（最小 384m） | 非堆内存，YARN/K8s 有效 |
| `spark.driver.memoryOverheadFactor` | 0.10 | K8s 非 JVM 作业建议调到 0.40，避免 "Memory Overhead Exceeded" 失败 |
| `spark.executor.memory` | 1g | 最小值 450m |
| `spark.executor.memoryOverhead` | executorMemory × overheadFactor（最小 384m） | 覆盖 VM 开销、驻留字符串、PySpark 进程等 |
| `spark.executor.memoryOverheadFactor` | 0.10 | K8s 非 JVM 作业建议 0.40 |
| `spark.executor.pyspark.memory` | 未设置 | 不设置时 Python 内存不受管控，会占用 overhead 额度 |
| `spark.memory.offHeap.enabled` | false | 开启后必须设置正数的 `spark.memory.offHeap.size` |
| `spark.memory.offHeap.size` | 0 | **不会减少堆内存占用**，总内存有上限时需要手动调小 JVM 堆 |
| `spark.memory.fraction` | 0.6 | 执行内存 + 存储内存占（堆 − 300MB）的比例 |
| `spark.memory.storageFraction` | 0.5 | 存储内存中不可被驱逐的部分占比 |
| `spark.driver.maxResultSize` | 1g | 收集结果超过该值会终止作业 |

**Executor 容器总内存计算公式（YARN/K8s）：**
```
容器大小 = spark.executor.memory
         + spark.executor.memoryOverhead
         + spark.memory.offHeap.size
         + spark.executor.pyspark.memory
```

### 1.2 网络与端口

| 属性 | 默认值 |
|---|---|
| `spark.driver.port` | 随机 |
| `spark.blockManager.port` | 随机 |
| `spark.port.maxRetries` | 16（每次重试端口号 +1） |
| `spark.ui.port` | 4040 |
| `spark.shuffle.service.port` | 7337 |
| `spark.network.timeout` | 120s（大多数其他超时项的兜底值） |
| `spark.executor.heartbeatInterval` | 10s（必须**显著小于** `spark.network.timeout`） |
| `spark.rpc.message.maxSize` | 128 MiB（task 数量非常多的作业需要调大） |
| `spark.driver.bindAddress` | 默认取 `spark.driver.host`，会覆盖 `SPARK_LOCAL_IP`（容器桥接网络场景有用） |

### 1.3 压缩与序列化

| 属性 | 默认值 | 说明 |
|---|---|---|
| `spark.io.compression.codec` | lz4 | 可选 lzf/snappy/zstd |
| `spark.shuffle.compress` | true | |
| `spark.rdd.compress` | true（4.3起，此前为 false） | |
| `spark.eventLog.compress` | true | 压缩算法 `spark.eventLog.compression.codec` 默认 zstd |
| `spark.serializer` | JavaSerializer | **官方推荐改用 KryoSerializer**，速度和体积都更优 |
| `spark.kryoserializer.buffer` | 64k | 每个 worker 每个核一份 buffer |
| `spark.kryoserializer.buffer.max` | 64m | 必须小于 2048m，遇到 "buffer limit exceeded" 需要调大 |

### 1.4 Shuffle 相关

| 属性 | 默认值 | 说明 |
|---|---|---|
| `spark.shuffle.file.buffer` | 32k | 每个 shuffle 输出流的缓冲 |
| `spark.reducer.maxSizeInFlight` | 48m | 每个 reduce task 固定的内存开销 |
| `spark.shuffle.io.maxRetries` | 3 | Netty 拉取重试次数 |
| `spark.shuffle.io.retryWait` | 5s | 最大重试等待 = maxRetries × retryWait（默认 15s） |
| `spark.shuffle.service.enabled` | false | **动态分配的前提条件**，需要在所有运行 executor 的地方部署外部 shuffle 服务 |
| `spark.shuffle.checksum.enabled` | true | 算法 ADLER32，用于诊断数据损坏 |

### 1.5 Executor 环境变量与本地目录

| 属性 | 默认值 | 说明 |
|---|---|---|
| `spark.executorEnv.[NAME]` | 无 | 设置任意环境变量，如 `spark.executorEnv.PYTHONHASHSEED=0` |
| `spark.executor.extraJavaOptions` | 无 | Executor JVM 参数，**禁止设置 `-Xmx`**，应改用 `spark.executor.memory` |
| `spark.driver.extraJavaOptions` | 无 | 同上；client 模式下用 `--driver-java-options` |
| `spark.local.dir` | /tmp | 临时空间；会被 `SPARK_LOCAL_DIRS`（standalone）或 `LOCAL_DIRS`（YARN）覆盖 |
| `spark.executor.cores` | YARN 下默认 1 / Standalone 下默认全部核心 | |

### 1.6 运维注意事项

- **配置优先级**：`SparkConf` 代码设置 > `--conf` 参数/`--properties-file` > `conf/spark-defaults.conf`。
- **部分配置在运行时设置无效**：如 `spark.driver.memory`、`spark.executor.instances`，通过代码里的 `SparkConf` 设置可能不生效，应该用配置文件或 `spark-submit` 参数设置。
- **单位写法**：时间用 `25ms`/`5s`/`10m`/`3h`；大小用 `1k`/`1kb` = 1024 字节（KiB），一直到 `p`/`pb`。
- **验证方式**：访问 `http://<driver>:4040` 的 **Environment** 标签页，只有显式设置过的属性才会显示，没显示的都用默认值。

---

## 2. 动态资源分配与作业调度

### 2.1 跨应用调度

每个应用有独立的 Executor JVM，最简单的方式是**静态划分**（每个应用在整个生命周期内持有其最大资源），按集群管理器配置：
- **Standalone**：应用间默认 FIFO；用 `spark.cores.max` 限制单应用核数（或集群级默认值 `spark.deploy.defaultCores`），内存用 `spark.executor.memory`。
- **YARN**：`--num-executors`（`spark.executor.instances`）、`--executor-memory`、`--executor-cores`。
- **K8s**：同 YARN，另外可以用优先级更高的 `spark.kubernetes.executor.limit.cores` 和 `spark.kubernetes.executor.request.cores`。

所有模式都**不支持跨应用内存共享**——如需共享数据，应该跑一个单独的服务端应用查询同一份 RDD。

### 2.2 动态资源分配（Dynamic Allocation）

默认关闭，Standalone/YARN/K8s 都支持。空闲 Executor 会被释放，需要时再重新申请。

**开启条件**——设置 `spark.dynamicAllocation.enabled=true`，**并且**满足以下之一：
- `spark.shuffle.service.enabled=true`（需要提前在每个 Worker 节点部署好外部 Shuffle 服务），或
- `spark.dynamicAllocation.shuffleTracking.enabled=true`，或
- `spark.decommission.enabled` 和 `spark.storage.decommission.shuffleBlocks.enabled=true` 同时开启，或
- `spark.shuffle.sort.io.plugin.class` 指向支持可靠存储的自定义 `ShuffleDataIO`。

外部 Shuffle 服务/Shuffle 跟踪的作用是让 Executor 被移除时**不丢失其 shuffle 文件**。部署方式：Standalone 启动 worker 时设 `spark.shuffle.service.enabled=true`；YARN 见系列 01 第 6.6 节；**Kubernetes 完全不支持外部 Shuffle 服务**。

**申请策略**：当有 task 等待超过 `schedulerBacklogTimeout` 秒时触发申请，之后每隔 `sustainedSchedulerBacklogTimeout` 秒重复一次；每轮申请量**指数增长**（1、2、4、8…），类似 TCP 慢启动。

**释放策略**：Executor 空闲超过 `executorIdleTimeout` 秒后被移除（与申请条件互斥）。

**优雅下线**：持有缓存数据的 Executor **默认不会被移除**（可通过 `cachedExecutorIdleTimeout` 调整）；如果开启 `spark.shuffle.service.fetch.rdd.enabled=true`，只有磁盘持久化块的 Executor 在空闲 `executorIdleTimeout` 后也会被释放。

> **坑**：Standalone 模式下如果没有显式设置 `spark.executor.cores`，每个 executor 会占用 worker 全部核心，动态分配可能申请到远超预期的 executor 数量（SPARK-30299）。

### 2.3 应用内调度（FIFO / FAIR）

同一个 SparkContext 上的多个 Job（由 `save`、`collect` 等 Action 触发）可以并发运行，调度器是线程安全的。
- **默认 FIFO**：Job 按提交顺序切分 Stage，第一个 Job 优先占用全部资源（如果队首 Job 不需要整个集群，后续 Job 也能启动）。
- **FAIR 模式**（0.8 起支持，默认关闭）：轮询共享资源，短作业能立即拿到资源，适合多用户场景：
  ```scala
  conf.set("spark.scheduler.mode", "FAIR")
  ```

**Pool（资源池）**：Job 默认进入 default pool，可以通过线程本地属性指定：
```scala
sc.setLocalProperty("spark.scheduler.pool", "pool1")
```
Pool 属性（默认值）：`schedulingMode`（FIFO）、`weight`（1，权重2表示2倍资源）、`minShare`（0，重分配前的保底 CPU 核数）。

配置文件可以是 classpath 下的 `fairscheduler.xml`，或者用 `spark.scheduler.allocation.file` 指定（支持本地或 HDFS 路径）：
```xml
<?xml version="1.0"?>
<allocations>
  <pool name="production">
    <schedulingMode>FAIR</schedulingMode>
    <weight>1</weight>
    <minShare>2</minShare>
  </pool>
</allocations>
```

---

## 3. 监控体系

### 3.1 Web UI

- **实时 UI**：每个 `SparkContext` 都会在 **4040 端口**启动一个 Web UI（`http://<driver-node>:4040`），多个 Context 依次占用 4041、4042…。展示：调度 Stage/Task、RDD 大小和内存占用、环境信息、运行中的 Executor。
- **持久化**：默认 UI 数据只在应用运行期间存在，需要开启事件日志：
  ```
  spark.eventLog.enabled true
  spark.eventLog.dir hdfs://namenode/shared/spark-logs
  ```

### 3.2 History Server

```bash
./sbin/start-history-server.sh   # 默认服务在 http://<server-url>:18080
```
要求 `spark.history.fs.logDirectory`（默认 `file:/tmp/spark-events`）目录下每个应用有一个子目录存放事件日志，支持逗号分隔的多目录列表（如 `hdfs:///logs/prod,s3a://bucket/logs/staging`），目录之间不能重叠。

**关键配置：**

| 属性 | 默认值 | 说明 |
|---|---|---|
| `spark.history.fs.logDirectory` | file:/tmp/spark-events | 事件日志目录 |
| `spark.history.fs.update.interval` | 10s | 扫描更新间隔 |
| `spark.history.retainedApplications` | 50 | 内存中保留的应用数 |
| `spark.history.ui.port` | 18080 | UI 端口 |
| `spark.history.fs.cleaner.enabled` | false | 是否开启日志清理 |
| `spark.history.fs.cleaner.interval` | 1d | 清理周期 |
| `spark.history.fs.cleaner.maxAge` | 7d | 日志最大保留时长 |
| `spark.history.store.maxDiskUsage` | 10g | 本地缓存磁盘上限 |
| `spark.history.store.hybridStore.enabled` | false | 混合存储（内存+磁盘） |

> History Server 会同时展示已完成和未完成的应用；未完成应用只按 `update.interval` 刷新；崩溃退出（没有正常注册完成事件）的应用会一直显示为"未完成"——需要调用 `sc.stop()`（或用 `with SparkContext() as sc:`）来正常标记完成。

**滚动日志压缩**（3.0 起，需谨慎使用）：`spark.eventLog.rolling.enabled` + `spark.eventLog.rolling.maxFileSize` 开启滚动；History Server 侧用 `spark.history.fs.eventLog.rolling.maxFilesToRetain` 做压缩，**该操作是有损的**：会丢弃已完成 Job（含 Stage/Task）、已终止 Executor、已完成 SQL 执行的事件。

### 3.3 REST API

运行中应用：`http://localhost:4040/api/v1`；History Server：`http://<server-url>:18080/api/v1`。
YARN cluster 模式下 `[app-id]` 格式为 `[base-app-id]/[attempt-id]`。

主要端点：`/applications`（支持 `?status=`、`?minDate/maxDate`、`?limit=`）、`/jobs`、`/stages`（支持 `?details=true`、`?withSummaries=true`、`?quantiles=`）、`/executors`、`/allexecutors`、`/storage/rdd[/id]`、`/logs`（zip 下载）、`/sql[/execution-id]`、`/environment`、`/version`。

Job/Stage 保留数量由 `spark.ui.retainedJobs` 和 `spark.ui.retainedStages` 控制。

**版本兼容策略**：端点/字段不会被删除，只允许新增；新版本（如 `api/v2`）不保证向后兼容；旧版本至少要和新版本共存一个小版本周期后才会下线。

### 3.4 Metrics 系统（Dropwizard）

配置文件 `$SPARK_HOME/conf/metrics.properties`（有模板），或通过 `spark.metrics.conf` / 前缀 `spark.metrics.conf.[instance|*].sink.[name].[param]` 配置。

- **命名空间**：默认根命名空间是 `spark.app.id`，可用 `spark.metrics.namespace` 覆盖（如 `${spark.app.name}`）。
- **实例（instance）**：`master`、`applications`、`worker`、`executor`、`driver`、`shuffleService`、`applicationMaster`。
- **Sink 类型**：`ConsoleSink`、`CSVSink`、`JmxSink`、`MetricsServlet`、`PrometheusServlet`（实验性）、`GraphiteSink`、`Slf4jSink`、`StatsdSink`；`GangliaSink` 需要自定义 LGPL 构建。

默认 Servlet 配置：
```
"*.sink.servlet.class" = "org.apache.spark.metrics.sink.MetricsServlet"
"*.sink.servlet.path"  = "/metrics/json"
"master.sink.servlet.path" = "/metrics/master/json"
"applications.sink.servlet.path" = "/metrics/applications/json"
```

**Prometheus/JSON 端点：**
- Master（8080）：`/metrics/master/{json|prometheus}/`、`/metrics/applications/...`
- Worker（8081）：`/metrics/{json|prometheus}/`
- Driver（4040）：`/metrics/{json|prometheus}/`，Executor 级别：`/metrics/executors/prometheus/`

**常用指标命名空间：**
- Driver：`BlockManager`、`DAGScheduler`、`LiveListenerBus`（队列大小、丢弃事件数）、`appStatus`、`ExecutorAllocationManager`（仅动态分配开启时）等。
- Executor：`executor` 命名空间（文件系统读写、shuffle 相关指标）、`ExecutorMetrics`（心跳周期 `spark.executor.heartbeatInterval` 默认 10s）、`NettyBlockTransfer`、`JVMCPU`。
- YARN applicationMaster：`numContainersPendingAllocate`、`numExecutorsFailed`、`numExecutorsRunning`、`numLocalityAwareTasks`、`numReleasedContainers`。
- Standalone master：`workers`、`aliveWorkers`、`apps`、`waitingApps`；worker：`executors`、`coresUsed`、`memUsed_MB`、`coresFree`、`memFree_MB`。
- shuffleService：`blockTransferRate`、`openBlockRequestLatencyMillis`、`registeredExecutorsSize` 等。

### 3.5 其他工具

- **外部工具**：Ganglia（集群级磁盘/网络/CPU）、dstat/iostat/iotop（单节点 OS 层）、jstack/jmap/jstat/jconsole（JVM 内部）。
- **插件机制**：`spark.plugins` 和 `spark.plugins.defaultList`，实现 `org.apache.spark.api.plugin.SparkPlugin` 接口的类；插件指标展示在 `plugin.<Plugin Class Name>` 命名空间下。

---

## 4. 安全加固

> **重要前提**：认证、加密等安全特性**默认全部关闭**，任何部署模式都不是默认安全的；官方文档之外的行为不做任何保证。

### 4.1 RPC 认证（共享密钥）

| 属性 | 默认值 | 说明 |
|---|---|---|
| `spark.authenticate` | false | 开启内部连接认证 |
| `spark.authenticate.secret` | None | 共享密钥；**所有应用/守护进程共用一个密钥**，多租户集群下安全性较弱 |

- **YARN**：密钥按应用自动生成，安全分发依赖 YARN RPC 加密已开启。
- **Kubernetes**：每个应用有唯一密钥，通过环境变量传给 executor pod——**任何能在该命名空间 list pods 的人都能读到密钥**，必须配合 RBAC；也可以改用文件挂载：`spark.authenticate.secret.file`、`spark.authenticate.secret.driver.file`、`spark.authenticate.secret.executor.file`。
- **REST 提交服务 JWT**：`spark.master.rest.filters=org.apache.spark.ui.JWSFilter` + `spark.org.apache.spark.ui.JWSFilter.param.secretKey=BASE64URL-ENCODED-KEY`，客户端请求带 `Authorization` 头。

### 4.2 网络加密（SSL vs AES，二选一）

两者同时开启时**SSL 优先**（AES 被禁用并打警告）。

**SSL（推荐）**：基于 Netty，UI 用 Jetty。**不会因为 `spark.ssl.enabled` 自动开启 RPC 加密**，必须显式设置 `spark.ssl.rpc.enabled`。

**AES（遗留方案）**：依赖 RPC 认证，基于 Apache Commons Crypto：

| 属性 | 默认值 | 说明 |
|---|---|---|
| `spark.network.crypto.enabled` | false | 开启 AES 加密 |
| `spark.network.crypto.cipher` | AES/CTR/NoPadding | 默认**不带认证**，**推荐改用 AES/GCM/NoPadding** |
| `spark.network.crypto.authEngineVersion` | 1 | **推荐改为 2**（对密钥交换结果额外做 KDF） |

### 4.3 本地存储加密

覆盖 shuffle 文件、spill 数据、磁盘缓存的 RDD/广播块。**不覆盖** `saveAsHadoopFile`/`saveAsTable` 的输出，也不覆盖用户自己创建的临时文件。

| 属性 | 默认值 | 说明 |
|---|---|---|
| `spark.io.encryption.enabled` | false | 强烈建议同时开启 RPC 加密 |
| `spark.io.encryption.keySizeBits` | 128 | 可选 128/192/256 |

### 4.4 Web UI 认证与 ACL

认证基于 **jakarta servlet filter**——Spark **不自带认证 filter**（只提供 JWT 用的 `JWSFilter`，通过 `spark.ui.filters` 挂载）。没有认证 filter 的情况下 ACL 没有意义。

| 属性 | 默认值 | 说明 |
|---|---|---|
| `spark.ui.filters` | None | Servlet filter 类名 |
| `spark.acls.enable` | false | 开启查看/修改权限检查 |
| `spark.admin.acls` / `.groups` | None | 管理员（可查看+修改） |
| `spark.modify.acls` / `.groups` | None | 可修改（如杀作业） |
| `spark.ui.view.acls` / `.groups` | None | 可查看 |
| `spark.user.groups.mapping` | ShellBasedGroupsMappingProvider | 仅支持 Unix/Linux，**不支持 Windows** |

History Server ACL：`spark.history.ui.acls.enable`（默认 false）、`spark.history.ui.admin.acls`。

HTTP 安全头：`spark.ui.xXssProtection`（默认 `0`，即关闭 XSS Auditor，官方推荐）、`spark.ui.xContentTypeOptions.enabled`（默认 true，nosniff）、`spark.ui.strictTransportSecurity`（HSTS，仅配合 SSL/TLS 使用）、`spark.ui.contentSecurityPolicy.enabled`（默认 true）。

### 4.5 SSL 配置层级

命名空间：`spark.ssl`（全局默认）→ `spark.ssl.ui`、`spark.ssl.standalone`、`spark.ssl.historyServer`、`spark.ssl.rpc`。除 `spark.ssl.rpc.enabled` 必须显式设置外，其余均继承。

关键属性：`${ns}.enabled`、`${ns}.protocol`（必填）、`${ns}.keyStore`/`keyStorePassword`/`keyPassword`、`${ns}.trustStore`/`trustStorePassword`、`${ns}.needClientAuth`（仅 ui/standalone/historyServer）。

密码可以通过 Hadoop Credential Provider 管理：
```bash
hadoop credential create spark.ssl.keyPassword -value password \
    -provider jceks://hdfs@nn1.example.com:9001/user/backup/ssl.jceks
```

### 4.6 Kerberos 与 Token 管理

- 使用当前用户的凭据（`kinit`），自动为 HDFS/Hadoop FS、HBase（`hbase.security.authentication=kerberos`）、Hive（`hive.metastore.uris` 非空）获取委托令牌。**Token 支持仅限 Local、YARN、Kubernetes**。
- `spark.kerberos.access.hadoopFileSystems`：显式指定额外的安全文件系统 URI。
- `spark.security.credentials.${service}.enabled`（默认 true）：按服务开关凭据获取。
- **长时间运行的应用**（仅 YARN/K8s）：用 `--principal` + `--keytab` 可以无限续期 token（keytab 会被复制到 Driver 所在主机，YARN 下经 HDFS staging——**必须保证 YARN 和 HDFS 至少开启加密**）；或者用 `spark.kerberos.renewal.credentials=ccache` 走 ticket cache 续期（受 renewable lifetime 限制，过期后需要用户重新 `kinit`）。
- **代理用户（Proxy User）**：`--proxy-user`，超级用户需要有有效的 Kerberos ticket，被代理用户不需要。**部署模式差异**：cluster 模式下 Driver JVM 以代理用户身份运行；client 模式下以超级用户身份运行——多租户服务器（如 Kyuubi）应该用 cluster 模式。

### 4.7 事件日志与 Driver 日志访问控制

`spark.eventLog.dir` 必须**手动创建**，权限设为 **`drwxrwxrwxt`**（sticky bit），owner/group 是运行 History Server 的超级用户。用户可以写入但不能读取/重命名/删除其他人的文件；日志文件本身创建时只有 user+group 可读写。客户端模式 Driver 日志（`spark.driver.log.persistToDfs.enabled` → `spark.driver.log.dfsDir`）同理。

---

## 5. 硬件规划建议

- **内存**：单机 8 GiB 到数百 GiB 都可以；**最多分配 75% 内存给 Spark**，其余留给操作系统和页缓存。评估应用内存需求可以把部分数据加载成 RDD，看 Spark UI 的 Storage 标签页。
- **JVM 堆大小上限**："Java VM 在超过 200 GiB 内存时表现不佳"——如果单机内存超过这个值，应该**每个节点启动多个 Executor**（Standalone 模式下 Worker 会根据可用内存和核数自动拉起多个 Executor 进程，每个独立 JVM）。
- **CPU**：单机至少 **8-16 核**；由于线程共享很少，Spark 可以很好地扩展到单机数十核。数据进入内存后，大部分负载会变成 CPU 或网络瓶颈。
- **本地磁盘（shuffle/中间数据）**：每节点 **4-8 块磁盘**，**不要做 RAID**（各自独立挂载点），挂载时加 `noatime` 选项减少无谓写入：
  ```
  spark.local.dir   /mnt/disk1,/mnt/disk2,/mnt/disk3,/mnt/disk4
  ```
  可以和 HDFS 共用同一批磁盘。
- **网络**：很多内存型应用（尤其 shuffle 密集，如 group-by、reduce-by、SQL join）是**网络瓶颈**，建议 **10 GbE 或更高**；可以通过应用监控 UI 查看 shuffle 数据量。
- **与 HDFS 共存**：尽量把 Spark 跑在 HDFS 相同节点上（Standalone 集群同机部署，或用 YARN 统一调度），需要注意调整内存/CPU 避免相互干扰。如果做不到同机部署，至少要在同一局域网内的不同节点。对于 HBase 这类低延迟存储，建议把计算节点和存储节点**分开部署**，避免相互干扰。

---

## 6. JVM / GC 调优要点

### 6.1 什么时候需要关注 GC

GC 问题主要出现在**缓存 RDD 有大量"搅动"（churn）**的场景，而不是"一次读取、反复操作"的场景。GC 开销和 **Java 对象数量**成正比，优先尝试：用更少更大的对象（如 `Int` 数组代替 `LinkedList`），或者用序列化缓存（每个 partition 一个字节数组）。

### 6.2 需要关注的指标

开启 GC 日志：
```
-verbose:gc -XX:+PrintGCDetails -XX:+PrintGCTimeStamps
```
GC 日志出现在 **Worker 的日志**（工作目录下的 `stdout`），不是 Driver。判断依据：
- **一个 Task 完成前出现多次 Full GC** → 执行内存不够。
- **Minor GC 很多但 Major GC 很少** → Eden 区太小，需要增大。
- **OldGen 接近打满** → 减少缓存内存（调低 `spark.memory.fraction`）或缩小 Young 代。缓存更少对象比拖慢 Task 执行更划算。

### 6.3 推荐调优步骤

1. **设置 Eden 大小**：`-Xmn=4/3*E`，E 是单个 Task 内存需求的高估值（4/3 是为 survivor 区留的余量）。举例：HDFS 场景下解压后的 block 通常是原始大小的 2-3 倍，如果要留 3-4 个 Task 的工作空间、block 是 128 MiB，Eden ≈ `4*3*128MiB`。
2. **调整 Young/Old 比例**：如果 OldGen 打满，调小 `-Xmn`，或调整 `NewRatio`（JVM 默认 2，即 Old 占堆的 2/3）。Old 代占比应该大于 `spark.memory.fraction`。
3. **每次调整后都要观察 GC 频率/耗时变化**。

### 6.4 G1GC

**Spark 4.0.0 起默认使用 JDK 17，G1GC 成为默认垃圾收集器**。如果 Executor 堆很大，可能需要增大 G1 Region 大小：
```
-XX:G1HeapRegionSize=<size>
```
GC 调优的目标：让长期存活的 RDD 留在 Old 代，让 Young 代足够大以容纳短生命周期的 Task 对象，避免为临时对象触发 Full GC。

传参方式：`spark.executor.defaultJavaOptions` 或 `spark.executor.extraJavaOptions`。

### 6.5 序列化建议

- **推荐 Kryo**（比 Java 序列化快最多 10 倍、更紧凑）：
  ```scala
  conf.set("spark.serializer", "org.apache.spark.serializer.KryoSerializer")
  ```
- Spark 2.0.0 起，简单类型、简单类型数组、字符串的 shuffle 内部已经用 Kryo；核心 Scala 类通过 Twitter Chill 的 AllScalaRegistrar 预注册。
- **注册自定义类**能获得最佳性能：
  ```scala
  conf.registerKryoClasses(Array(classOf[MyClass1], classOf[MyClass2]))
  ```
  未注册的类也能工作，但每个对象都要存完整类名，比较浪费。
- 对象较大时需要增大 `spark.kryoserializer.buffer`，它必须能容纳**最大的那个对象**。
- 缓存的 RDD 如果原始形态太大，用 `MEMORY_ONLY_SER` 等序列化存储级别（配合 Kryo），牺牲一点访问速度换取小得多的内存占用。

---

## 7. 常用运维命令速查

```bash
# ── Standalone ──────────────────────────────────────
sbin/start-master.sh                              # 启动 Master
sbin/start-worker.sh spark://<master-host>:7077   # 启动单个 Worker
sbin/start-workers.sh                             # 批量启动 conf/workers 里所有 Worker
sbin/start-all.sh / sbin/stop-all.sh              # 一键启停 Master + 所有 Worker
sbin/stop-master.sh / sbin/stop-worker.sh

# 提交作业（Standalone，client 模式）
bin/spark-submit --class org.apache.spark.examples.SparkPi \
  --master spark://<master-host>:7077 \
  --executor-memory 20G --total-executor-cores 100 \
  /path/to/examples.jar 1000

# 提交作业（Standalone，cluster 模式 + 自动重启）
bin/spark-submit --class ... --master spark://<host>:7077 \
  --deploy-mode cluster --supervise ... /path/to/app.jar

# 杀掉被 supervise 托管的故障 Driver
bin/spark-class org.apache.spark.deploy.Client kill <master-url> <driver-ID>

# ── YARN ─────────────────────────────────────────────
export HADOOP_CONF_DIR=/etc/hadoop/conf
bin/spark-submit --class ... --master yarn --deploy-mode cluster \
  --driver-memory 4g --executor-memory 2g --executor-cores 1 \
  --queue thequeue examples/jars/spark-examples*.jar 10
yarn logs -applicationId <app ID>                 # 查看聚合日志

# ── Kubernetes ───────────────────────────────────────
bin/docker-image-tool.sh -r <repo> -t <tag> build  # 构建镜像
bin/docker-image-tool.sh -r <repo> -t <tag> push   # 推送镜像
bin/spark-submit --master k8s://https://<apiserver>:<port> \
  --deploy-mode cluster --name spark-pi \
  --class org.apache.spark.examples.SparkPi \
  --conf spark.executor.instances=5 \
  --conf spark.kubernetes.container.image=<spark-image> \
  local:///path/to/examples.jar
bin/spark-submit --kill spark:<driver-pod-name> --master k8s://...
bin/spark-submit --status spark:<driver-pod-name> --master k8s://...
kubectl -n=<namespace> logs -f <driver-pod-name>
kubectl port-forward <driver-pod-name> 4040:4040   # 本地访问 Driver UI

# ── History Server ───────────────────────────────────
sbin/start-history-server.sh                       # 默认 http://<host>:18080
```

**关键端口：** Master 7077 / Master UI 8080 / Master REST 6066 / Worker UI 8081 / Driver UI 4040 / History Server 18080 / 外部 Shuffle 服务 7337。

---

## 8. 故障排查 Checklist

**Executor 频繁失败 / OOM：**
- 检查 `spark.executor.memoryOverhead` 是否足够（尤其 PySpark 场景，Python 进程内存算在 overhead 里）。
- YARN 下检查 `spark.yarn.executor.oomKill.enabled`（默认 true，OOM 直接杀进程）。
- 检查 GC 日志（Worker 的 stdout）判断是 Eden 太小还是 OldGen 打满。

**Task 卡在 shuffle 阶段 / fetch 超时：**
- 检查 `spark.shuffle.io.maxRetries`（默认3）和 `spark.shuffle.io.retryWait`（默认5s），必要时调大。
- 检查外部 Shuffle 服务是否正常运行（YARN 需要重启所有 NodeManager 才能生效配置变更）。
- 检查网络带宽是否成为瓶颈（shuffle 密集型作业）。

**Standalone Worker 掉线：**
- 检查 `spark.worker.timeout`（默认60s）内是否有心跳；`spark.dead.worker.persistence` 控制失联 Worker 在 UI 里保留多久。
- 检查 `spark.worker.cleanup.enabled`/`interval`/`appDataTtl` 是否导致工作目录被误清理。

**History Server 看不到某个应用：**
- 确认 `spark.eventLog.enabled=true` 且 `spark.eventLog.dir` 配置正确、目录权限为 `drwxrwxrwxt`。
- 应用如果是崩溃退出（没有正常调用 `sc.stop()`），会一直显示为"未完成"状态。
- 检查 `spark.history.fs.logDirectory` 是否指向了正确的目录，`spark.history.fs.update.interval` 是否过长。

**升级后行为异常：**
- 对照系列 01 第 1 节"4.x 各小版本对运维影响较大的变更"，检查是否有依赖旧默认值的配置（如 `*.blacklist.*` 已被忽略、日志 MDC 字段名变更、Standalone 环境变量过滤、K8s NetworkPolicy 默认开启等）。
- 用 `spark-submit --verbose` 打印配置来源，或访问 `http://<driver>:4040` 的 Environment 标签页核对实际生效的配置。

**K8s 上 Executor 无法连接 Driver：**
- 4.3 起默认走 Driver Pod IP 直连（`spark.kubernetes.executor.useDriverPodIP=true`），如果网络策略限制 pod 间直连，需要改回 Service 方式。
- 检查 4.2 起默认开启的 NetworkPolicy 是否阻断了预期的入站流量。
- Client 模式下确认 `spark.driver.host`/`spark.driver.port` 是 Executor 可路由到的地址。
