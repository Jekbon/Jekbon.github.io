---
title: "Flink 2.3（02）：状态管理、监控安全与升级"
date: 2026-12-02T16:00:00+08:00
draft: false
description: "State Backend 选型与 RocksDB 调优、Checkpoint/Savepoint 配置与 Claim Mode、CLI 作业生命周期、Web UI 反压排查与 Metrics、REST API、内部 mTLS/REST SSL/Kerberos、savepoint 升级流程与状态兼容规则、故障排查与生产就绪检查清单。"
tags: ["Flink", "Checkpoint", "监控", "安全"]
series: "Flink 2.3 运维"
---

> 整理自 Apache Flink 官方文档（nightlies.apache.org/flink/flink-docs-release-2.3/，对应版本 **2.3.0**），整理日期 2026-12-02。
>
> **本系列**：[01 架构、内存与三大部署方式](/posts/flink-01-deploy/) · [02 状态管理、监控安全与升级](/posts/flink-02-ops/) · [03 2.3 变更、场景与规模化](/posts/flink-03-scale/) · [04 故障排查实战](/posts/flink-04-troubleshooting/)

## 1. 状态管理

### 1.1 State Backend 选择

| 维度 | HashMapStateBackend | EmbeddedRocksDBStateBackend | ForStStateBackend（实验性） |
|------|--------------------|-----------------------------|---------------------------|
| 存储位置 | JVM 堆（hash table） | 本地磁盘（序列化 byte[]） | 远程文件系统（SST 文件） |
| 性能 | **最快**（直接操作堆对象） | 慢一个数量级（序列化/反序列化） | 异步状态访问 |
| 状态大小限制 | 受堆内存限制 | 仅受磁盘限制 | 不受本地磁盘限制 |
| 增量 Checkpoint | ❌ 不支持 | ✅ **唯一支持** | ✅ |
| 对象复用 | 不安全 | 安全 | — |
| 适用场景 | 小状态、低延迟 | **大状态、生产推荐** | 超大状态、云原生 rescale |

**配置**：
```yaml
state.backend.type: rocksdb              # hashmap / rocksdb / forst
execution.checkpointing.dir: hdfs:///flink/checkpoints
execution.checkpointing.incremental: true  # RocksDB 增量 checkpoint
```

**从 1.13 起所有后端产出统一 savepoint 二进制格式，可跨后端恢复。**

### 1.2 RocksDB 专项调优

**Managed Memory 集成**（默认开启）：
```yaml
state.backend.rocksdb.memory.managed: true                    # 绑定到 TM managed memory
state.backend.rocksdb.memory.write-buffer-ratio: 0.5          # MemTable 占比
state.backend.rocksdb.memory.high-prio-pool-ratio: 0.1        # index/filter 高优池
```
> 开启 managed 模式时会**覆盖** PredefinedOptions 和 RocksDBOptionsFactory 中的 cache/write buffer 设置。

**预定义选项**：
```yaml
state.backend.rocksdb.predefined-options: SPINNING_DISK_OPTIMIZED_HIGH_MEM
# 可选：DEFAULT / SPINNING_DISK_OPTIMIZED / SPINNING_DISK_OPTIMIZED_HIGH_MEM / FLASH_SSD_OPTIMIZED
```

**Timer 存储**：
```yaml
state.backend.rocksdb.timer-service.factory: heap   # 默认 ROCKSDB；timer 少时 heap 更快
```
> ⚠️ RocksDB + heap timers 不支持 timer 状态的异步快照。

**专家模式**（手动调优）：
```yaml
state.backend.rocksdb.memory.managed: false
state.backend.rocksdb.options-factory: com.example.MyOptionsFactory
# 或固定内存
state.backend.rocksdb.memory.fixed-per-slot: 256mb
state.backend.rocksdb.memory.fixed-per-tm: 1gb
```

### 1.3 Changelog State Backend

持续上传状态变更形成 changelog，checkpoint 时只传增量，降低端到端延迟。

```yaml
state.changelog.enabled: true
state.changelog.storage: filesystem
state.changelog.dstl.dfs.base-path: s3://<bucket>
execution.checkpointing.max-concurrent-checkpoints: 1   # 必须为 1
```

**收益**：更稳定更低的端到端延迟、failover 后更少重放
**代价**：更多 DFS 文件、IO 带宽、CPU、TM 缓冲内存
**限制**：不支持 NO_CLAIM 模式

### 1.4 Checkpoint 配置

**核心参数**：

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `execution.checkpointing.interval` | (none) | 触发间隔，>0 才启用 |
| `execution.checkpointing.timeout` | 10 min | 单次 checkpoint 超时 |
| `execution.checkpointing.min-pause` | 0 ms | 两次 checkpoint 最小暂停 |
| `execution.checkpointing.max-concurrent-checkpoints` | 1 | 最大并发 checkpoint 数 |
| `execution.checkpointing.mode` | EXACTLY_ONCE | 语义保证 |
| `execution.checkpointing.tolerable-failed-checkpoints` | 0 | 容忍连续失败次数（0=首次失败即 failover） |
| `execution.checkpointing.num-retained` | 1 | 保留的已完成 checkpoint 数 |
| `execution.checkpointing.incremental` | false | 增量 checkpoint（仅 RocksDB） |
| `execution.checkpointing.storage` | (none) | `jobmanager`（内存）/ `filesystem`（持久化） |
| `execution.checkpointing.dir` | (none) | checkpoint 存储目录 |
| `execution.checkpointing.savepoint-dir` | (none) | savepoint 默认目录 |
| `execution.checkpointing.externalized-checkpoint-retention` | NO_EXTERNALIZED_CHECKPOINTS | 取消时保留策略 |
| `execution.checkpointing.local-backup.enabled` | false | 本地磁盘备份（仅 keyed state） |
| `execution.checkpointing.checkpoints-after-tasks-finish` | true | 部分 task 完成后继续 checkpoint |

**Unaligned Checkpoint**（降低反压下 checkpoint 耗时）：

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `execution.checkpointing.unaligned.enabled` | false | 启用非对齐 checkpoint |
| `execution.checkpointing.unaligned.forced` | false | 强制非对齐（允许迭代作业） |
| `execution.checkpointing.aligned-checkpoint-timeout` | 0 ms | 0=始终非对齐；正值=先对齐、超时后切换 |
| `execution.checkpointing.unaligned.interruptible-timers.enabled` | false | 允许跳过正在触发的 timer |
| `execution.checkpointing.unaligned.during-recovery.enabled` | false | 恢复期间允许触发新 checkpoint（2.3 新增） |

> Unaligned checkpoint 要求 EXACTLY_ONCE 且 `max-concurrent-checkpoints=1`。

**File Merging（实验性，减少小文件）**：

| 参数 | 默认值 |
|------|--------|
| `execution.checkpointing.file-merging.enabled` | false |
| `execution.checkpointing.file-merging.max-file-size` | 32 mb |
| `execution.checkpointing.file-merging.max-space-amplification` | 2.0 |

**Checkpoint Storage 选择**：
- `JobManagerCheckpointStorage`：状态存 JM 堆内存，单 state 默认上限 5MB，**仅用于本地调试**
- `FileSystemCheckpointStorage`：状态写文件系统，JM 只保留元数据，**所有 HA 部署必须用此方式**

**Checkpoint 目录结构**：
```
/checkpoint-dir/
└── {job-id}/
    ├── shared/       # 可能属于多个 checkpoint 的状态
    ├── taskowned/    # JM 绝不能丢弃的状态
    └── chk-N/        # 仅属于单个 checkpoint
```

### 1.5 Savepoint

**与 Checkpoint 的区别**：

| 维度 | Savepoint | Checkpoint |
|------|-----------|------------|
| 用途 | 计划内停止/升级/迁移 | 故障自动恢复 |
| 可移动性 | 自包含、可重定位 | 可能含绝对路径引用 |
| 触发方式 | 手动 | 自动周期触发 |
| 生命周期 | 用户管理 | Flink 自动管理 |
| 格式 | canonical（默认）/ native | 与 state backend 相关 |

**Savepoint 格式**：
- **canonical**（默认）：跨所有 state backend 统一，兼容性最好，但写入/恢复较慢
- **native**：state backend 特有格式（如 RocksDB SST），更快，支持增量

**触发命令**：
```bash
# 触发 savepoint
bin/flink savepoint :jobId [:targetDirectory]
bin/flink savepoint --type native :jobId [:targetDirectory]

# 大状态时用 detached 模式（避免客户端超时）
bin/flink savepoint :jobId [:targetDirectory] -detached

# 停止作业并触发 savepoint
bin/flink stop --savepointPath [:targetDirectory] :jobId
bin/flink stop --type native --savepointPath :targetDirectory :jobId

# 销毁 savepoint
bin/flink savepoint --dispose :savepointPath :jobId
# 自定义 state backend 需加 --jarfile
bin/flink savepoint --dispose :savepointPath :jobId --jarfile :jarFile

# 从 savepoint 恢复
bin/flink run -s :savepointPath [:runArgs]
bin/flink run -s :savepointPath -n [:runArgs]   # -n = --allowNonRestoredState
```

**Claim Mode（文件所有权）**：

| 模式 | 行为 |
|------|------|
| **NO_CLAIM**（默认） | Flink 不接管文件、永不删除；可从同一快照启动多个作业；首个 checkpoint 强制全量 |
| **CLAIM** | Flink 接管所有权，像 checkpoint 一样管理生命周期并可能删除 |
| **LEGACY**（已弃用） | 1.15 之前的行为，将在 2.0 移除 |

**目录结构**：
```
/savepoints/savepoint-:shortjobid-:savepointid/
└── _metadata    # 元数据文件（指向所有状态文件的相对路径）
```

> 目标目录必须 JobManager 和 TaskManager 都可访问。

### 1.6 Checkpoint Interval 选择考量

1. **服务 SLA**：interval = 故障后最大重处理数据量（如 5min 间隔 → 最多重处理 5min 数据）
2. **结果交付频率**：exactly-once sink 仅在 checkpoint 完成时使结果可见
3. **TaskManager 负载**：异步 checkpoint 不暂停处理，但消耗 CPU 和网络；增量 checkpoint 可显著降低成本

> **实际测试和度量是最可靠的手段。**

---

## 2. 作业生命周期管理 (CLI)

### 2.1 CLI Actions 一览

| Action | 用途 |
|--------|------|
| `run` | 提交并执行作业 |
| `info` | 打印作业的优化执行图 |
| `list` | 列出所有运行中/已调度的作业 |
| `savepoint` | 创建或销毁 savepoint |
| `checkpoint` | 创建 checkpoint |
| `cancel` | 取消运行中的作业 |
| `stop` | 停止作业 + 创建 savepoint |

### 2.2 常用命令

```bash
# 提交作业（detached 模式，提交后立即返回 JobID）
./bin/flink run --detached ./my-job.jar

# 带配置覆盖提交
./bin/flink run -Dpipeline.max-parallelism=120 -Dtaskmanager.numberOfTaskSlots=4 ./my-job.jar

# 列出作业
./bin/flink list

# 取消作业
./bin/flink cancel :jobId

# 优雅停止（生成 savepoint）
./bin/flink stop --savepointPath /tmp/savepoints :jobId
# --drain：发出 MAX_WATERMARK，触发所有 event-time timer（仅用于永久终止）
./bin/flink stop --drain --savepointPath /tmp/savepoints :jobId

# 从 savepoint 恢复
./bin/flink run --detached --fromSavepoint /tmp/savepoints/savepoint-xxx ./my-job.jar

# 手动触发 checkpoint
./bin/flink checkpoint :jobId
./bin/flink checkpoint :jobId --full    # 增量 checkpoint 时触发全量

# 销毁 savepoint
./bin/flink savepoint --dispose /tmp/savepoints/savepoint-xxx :jobId
```

### 2.3 部署目标（`--target`）

| Target | 说明 |
|--------|------|
| `local` | MiniCluster（本地） |
| `remote` | 已有 Standalone 集群 |
| `yarn-session` | 已有 YARN Session |
| `yarn-application` | YARN Application Mode |
| `kubernetes-session` | 已有 K8s Session |
| `kubernetes-application` | K8s Application Mode |

`--target` 覆盖配置文件中的 `execution.target`。

### 2.4 PyFlink 提交

```bash
# 基本提交
./bin/flink run --python my_job.py

# 带依赖
./bin/flink run --python my_job.py \
  --pyFiles file:///deps.zip \
  --pyRequirements requirements.txt

# K8s Application Mode
./bin/flink run --target kubernetes-application \
  -Dkubernetes.cluster-id=<id> \
  -Dtaskmanager.memory.process.size=4096m \
  --pyModule my_module \
  --pyFiles /opt/flink/examples/python/my_job.py
```

**Python 选项**：

| 选项 | 说明 |
|------|------|
| `-py, --python` | 入口脚本 |
| `-pym, --pyModule` | 入口模块（须配合 `--pyFiles`） |
| `-pyfs, --pyFiles` | 附加资源（.py/.egg/.zip/.whl） |
| `-pyarch, --pyArchives` | 解压到 worker 工作目录（`#` 指定目标名） |
| `-pyexec, --pyExecutable` | UDF worker 用的 Python 解释器 |
| `-pyreq, --pyRequirements` | requirements.txt |

> 要求：Python 3.9+、Apache Beam 2.54.0–2.61.0、Pip ≥ 20.3

---

## 3. 监控与可观测性

### 3.1 Web UI

默认地址：`http://<jobmanager>:8081`

**Backpressure 监控**：
- JobGraph 视图中颜色编码：蓝色=空闲、黑色=完全反压、红色=完全忙碌
- Back Pressure 标签页查看每个 subtask 详细数据

**三个核心指标**（每个 subtask）：

| 指标 | 含义 |
|------|------|
| `backPressuredTimeMsPerSecond` | 处于反压状态的时间 |
| `idleTimeMsPerSecond` | 等待数据可处理的时间 |
| `busyTimeMsPerSecond` | 实际执行计算的时间 |

> 三者之和 ≈ 1000ms，为最近几秒的滑动平均值。

**反压状态分级**：

| 状态 | 反压比例 |
|------|---------|
| OK | 0% ~ 10% |
| LOW | 10% ~ 50% |
| HIGH | 50% ~ 100% |

**排查思路**：
1. 沿数据流方向找到第一个状态为 OK 的下游任务
2. 其上游紧邻任务通常就是瓶颈
3. `busyTimeMsPerSecond` 接近 1000 → 自身计算瓶颈
4. `idleTimeMsPerSecond` 很高 → 上游产出不足或数据分布不均

### 3.2 Metrics 系统

**Reporter 类型**：Prometheus、JMX、OTel（gRPC/HTTP）、Slf4j 等

**2.3 新增 OTel 增强**：
```yaml
metrics.reporter.otel.exporter.compression: gzip   # 压缩选项（默认 none）
metrics.reporter.otel.batch.size: 100              # 分批导出（默认 0=不分批）
```

**关键指标**：
- `numRecordsIn` / `numRecordsOut`：输入/输出记录数
- `checkpointDuration`：checkpoint 耗时
- `busyTimeMsPerSecond`：忙碌时间
- `lastCheckpointSize`：最近 checkpoint 大小
- `numFailedCheckpoints`：失败 checkpoint 数

### 3.3 AdaptiveScheduler 缩放历史（2.3 新增）

```yaml
web.adaptive-scheduler.rescale-history.size: 100   # 默认 0（禁用）
```
记录 rescale 事件（并行度、slot 分配、状态转换），提供 4 个新 REST 端点，Web UI 增加 Rescales 标签页。

### 3.4 日志

**Standalone**：
- 日志位于 `logs/` 目录，每个服务一个 `.log` 文件
- 默认 INFO 级别，改 `conf/log4j.properties` 中 `rootLogger.level = DEBUG` 开 DEBUG
- 每次启动轮转

**Kubernetes**：
- `conf/log4j-console.properties` 和 `conf/logback-console.xml` 作为 ConfigMap 暴露
- 支持 `kubectl edit cm` 动态调整

---

## 4. REST API

### 4.1 概述

- 由 JobManager 内嵌 Web 服务器承载，默认端口 `8081`（`rest.port`）
- 路径前缀版本化：`/v1/foo/bar`
- 异步操作返回 `triggerid`，需轮询状态
- HA 场景下每个 JM 各自运行独立 API 实例

### 4.2 常用端点

**集群与应用**：

| 方法 | 路径 | 说明 |
|------|------|------|
| GET | `/config` | WebUI 配置（版本、时区、功能开关） |
| DELETE | `/cluster` | 关闭整个集群 |
| GET | `/applications/overview` | 所有应用概览（2.3 新增） |
| GET | `/applications/:appid` | 单个应用详情 |
| POST | `/applications/:appid/cancel` | 终止应用 |
| GET | `/applications/:appid/exceptions` | 应用异常历史（2.3 新增） |

**Job 管理**：

| 方法 | 路径 | 说明 |
|------|------|------|
| GET | `/jobs` | 所有 job 及状态 |
| GET | `/jobs/overview` | job 概览（类型、调度器、任务计数） |
| GET | `/jobs/:jobid` | 单个 job 详情 |
| PATCH | `/jobs/:jobid?mode=cancel` | 终止 job |
| GET | `/jobs/:jobid/exceptions` | job 异常信息 |
| GET | `/jobs/metrics` | 聚合 job 指标（min/max/sum/avg/skew） |

**Checkpoint**：

| 方法 | 路径 | 说明 |
|------|------|------|
| GET | `/jobs/:jobid/checkpoints` | checkpoint 统计 |
| POST | `/jobs/:jobid/checkpoints` | 触发 checkpoint（FULL/CONFIGURED） |
| GET | `/jobs/:jobid/checkpoints/config` | checkpoint 配置 |
| GET | `/jobs/:jobid/checkpoints/details/:chkid` | 单个 checkpoint 详情 |

**JAR 管理**：

| 方法 | 路径 | 说明 |
|------|------|------|
| GET | `/jars` | 列出已上传 jar |
| POST | `/jars/upload` | 上传 jar（multipart） |
| DELETE | `/jars/:jarid` | 删除 jar |
| POST | `/jars/:jarid/run` | 运行 jar 提交 job |
| POST | `/jars/:jarid/run-application` | Application 模式运行 |

**JobManager 运维**：

| 方法 | 路径 | 说明 |
|------|------|------|
| GET | `/jobmanager/config` | 集群配置 |
| GET | `/jobmanager/environment` | JVM 信息 |
| GET | `/jobmanager/logs` | 日志文件列表 |
| GET | `/jobmanager/metrics` | JM 指标 |
| GET | `/jobmanager/thread-dump` | 线程转储 |

### 4.3 Job 状态枚举

`INITIALIZING` → `CREATED` → `RUNNING` → `FAILING` → `FAILED` / `CANCELLING` → `CANCELED` / `FINISHED` / `RESTARTING` / `SUSPENDED` / `RECONCILING`

---

## 5. 安全

### 5.1 安全原则

> Flink "is intentionally designed to support remote code execution"，必须防范恶意代码执行。**不要将集群直接暴露在公网。**

### 5.2 内部通信 SSL（mTLS）

JobManager/TaskManager/Dispatcher/ResourceManager 之间的 RPC、数据平面、Blob 服务均采用**双向认证**。

```yaml
security.ssl.internal.enabled: true
security.ssl.internal.keystore: /path/to/keystore.jks
security.ssl.internal.keystore-password: <password>
security.ssl.internal.key-password: <password>
security.ssl.internal.truststore: /path/to/truststore.jks
security.ssl.internal.truststore-password: <password>
# 企业内部 CA 签发时必须配置证书固定
security.ssl.internal.cert.fingerprint: <fingerprint>
```

可单独关闭子组件：
```yaml
taskmanager.data.ssl.enabled: false
blob.service.ssl.enabled: false
pekko.ssl.enabled: false
```

### 5.3 REST / 外部通信 SSL

```yaml
security.ssl.rest.enabled: true
security.ssl.rest.keystore: /path/to/rest-keystore.jks
security.ssl.rest.keystore-password: <password>
security.ssl.rest.truststore: /path/to/rest-truststore.jks
security.ssl.rest.truststore-password: <password>
security.ssl.rest.authentication-enabled: false   # 客户端认证
security.ssl.rest.verify-hostname: false          # 主机名验证
security.ssl.rest.cert.fingerprint: <fingerprint> # 证书固定
```

> 建议将 REST 端点绑定到回环接口，通过 side car proxy（Envoy/NGINX）处理认证。

### 5.4 通用 SSL 参数

```yaml
security.ssl.algorithms: TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256,TLS_ECDHE_RSA_WITH_AES_256_GCM_SHA384
security.ssl.protocol: TLSv1.2
security.ssl.provider: JDK    # 或 OPENSSL
```

### 5.5 Kerberos

```yaml
security.kerberos.login.principal: flink/_HOST@EXAMPLE.COM
security.kerberos.login.keytab: /etc/security/keytabs/flink.keytab
security.kerberos.login.contexts: Client,KafkaClient
security.kerberos.krb5-conf.path: /etc/krb5.conf
security.kerberos.relogin.period: 1 min    # 自动重新登录
security.delegation.tokens.enabled: true   # 委托令牌
```

### 5.6 证书生成（keytool）

**内部通信（自签名）**：
```bash
# 生成 PKCS12 密钥库
keytool -genkeypair -alias flink.internal \
  -keyalg RSA -keysize 2048 \
  -storetype PKCS12 -keystore internal.keystore \
  -dname "CN=Flink Internal" -validity 3650
# 同一文件同时作为 keystore 和 truststore
cp internal.keystore internal.truststore
```

**REST 自签名**：
```bash
keytool -genkeypair -alias flink.rest -keyalg RSA -keysize 2048 \
  -storetype PKCS12 -keystore rest.keystore -validity 3650
keytool -exportcert -alias flink.rest -keystore rest.keystore -file rest.crt
keytool -importcert -alias flink.rest -file rest.crt -keystore rest.truststore
```

---

## 6. 升级与版本迁移

### 6.1 API 兼容性保证

| 注解 | 保留策略 | 移除时机 |
|------|---------|---------|
| `@Public` | 保留 2 个 minor 版本 | 最早下一个 major |
| `@PublicEvolving` | 保留 1 个 minor 版本 | 最早下一个 minor |
| `@Experimental` | 保留 1 个 patch 版本 | 最早下一个 patch |
| 无注解 | 内部实现 | 无保证 |

### 6.2 升级流程（核心两步）

```
旧版本打 savepoint → 新版本从 savepoint 恢复
```

**In-place（原地升级）**：
```bash
# 1. 停止所有作业
bin/flink stop --savepointPath :savepointDir :jobId
# 2. 关闭旧集群
./bin/stop-cluster.sh
# 3. 替换 Flink 安装
# 4. 以新版本重启
./bin/start-cluster.sh
# 5. 从 savepoint 恢复
bin/flink run -s :savepointPath :jobId
```

**Shadow copy（影子副本）**：
- 新版本装在旧版本旁 → 从 savepoint 恢复 → 验证无误后关闭旧集群
- **推荐生产使用**，可回滚

### 6.3 升级前置条件

**软条件**：
- 所有 operator 已设显式 `uid`（未设时恢复"应该"仍可用）
- 补救手段：`setUidHash(String hash)`（32 位十六进制哈希）

**硬条件**：
1. 不支持 RocksDB `semi-asynchronous` 模式的 checkpoint 迁移 → 先切到 `fully-asynchronous` 再打点
2. Savepoint 数据（含引用的额外文件）在新安装下必须能通过**相同的绝对路径**访问

### 6.4 DataStream API 状态兼容规则

**Operator ID 匹配**：
- 恢复时按 operator ID 匹配状态
- **强烈建议为所有 operator 设 uid**：`.map(new MyFunc()).uid("mapper-1")`
- 可用 `ExecutionConfig#disableAutoGeneratedUIDs` 强制校验
- 无法匹配的状态默认导致失败，可通过 `--allowNonRestoredState` 显式同意丢弃

**状态数据类型不可变**：
- 升级时可随意改逻辑，但**不能改 operator 状态的数据类型**
- 内部状态算子的类型由输入/输出类型决定（如 `ReduceFunction[IOT]` → IOT[, KEY]）

**拓扑变更**：
- 增删无状态算子：✅ 没问题
- 新增有状态算子：✅ 以默认状态初始化
- 移除有状态算子：⚠️ 状态丢失，需显式同意丢弃
- 修改链结构：✅ 从 1.3.x 起的 savepoint 支持

### 6.5 Table API & SQL 升级

**推荐使用 Compiled Plan**：
```sql
-- 首次部署：编译并执行计划
COMPILE AND EXECUTE PLAN 's3://my-bucket/plans/my-job.json'
FOR INSERT INTO sink SELECT ...;

-- 升级前停止
SET 'execution.checkpointing.savepoint-dir' = 's3://my-bucket/savepoints';
STOP JOB '<job_id>' WITH SAVEPOINT;

-- 新版本恢复
SET 'execution.state-recovery.path' = 's3://.../savepoint-...';
-- 执行同一条语句
RESET 'execution.state-recovery.path';
```

> ⚠️ 计划文件要一直保留，**不要删除、不要重新编译**。Flink 只保证计划跨 1 个 minor 版本可运行。

**无 compiled plan 的存量作业**：
1. 直接升级：先在测试环境用 savepoint 副本验证
2. 迁移到 compiled plan：需 `--allowNonRestoredState`，在旧版本上先做

**并行度**：savepoint 前后可改并行度，但**最大并行度须保持不变**。

### 6.6 Savepoint 跨版本兼容

- 1.8.x ~ 1.20.x 创建的 savepoint 均可被 1.17.x ~ 1.20.x 恢复
- ⚠️ 不要以 unaligned checkpoint 方式从 1.12.x 升到 1.13.x，请改用 savepoint
- ⚠️ 1.15.0/1.15.1 的 Table API 生成了非确定性 UID（FLINK-28861），可用 `table.exec.uid.generation` 处理

---

## 7. 故障排查

### 7.1 重启策略

| 参数 | 默认值 | 说明 |
|------|--------|------|
| `restart-strategy.type` | checkpoint 关→`disable`；开→`exponential-delay` | 策略类型 |
| `restart-strategy.exponential-delay.initial-backoff` | 1 s | 起始退避 |
| `restart-strategy.exponential-delay.backoff-multiplier` | 1.5 | 退避倍数 |
| `restart-strategy.exponential-delay.max-backoff` | 1 min | 退避上限 |
| `restart-strategy.exponential-delay.jitter-factor` | 0.1 | 随机抖动 |
| `restart-strategy.exponential-delay.reset-backoff-threshold` | 1 h | 无故障多久后重置 |
| `restart-strategy.fixed-delay.attempts` | 1 | 固定延迟最大重试次数 |
| `restart-strategy.fixed-delay.delay` | 1 s | 固定延迟间隔 |

可选策略：`fixed-delay`、`failure-rate`、`exponential-delay`、`disable`

### 7.2 常见问题排查

| 问题 | 排查方向 |
|------|---------|
| 作业提交失败 | 检查 JAR 路径、JobManager 地址、slot 是否足够 |
| 作业反复重启 | 查看 `logs/` 日志、Web UI Exceptions 标签、重启策略配置 |
| Checkpoint 失败 | 检查 `tolerable-failed-checkpoints`、超时设置、反压情况、文件系统可用性 |
| OOM: Direct buffer | 增大 `off-heap.size` |
| OOM: Java heap | 增大 `task.heap.size`，减小 `managed.fraction` |
| OOM: Metaspace | 增大 `jvm-metaspace.size` |
| 容器被 OOM Kill | 增大 `jvm-overhead.max` 或总进程内存 |
| 反压严重 | Web UI Backpressure 标签定位瓶颈算子，调整并行度或网络缓冲 |
| RocksDB 性能差 | 检查 managed memory 配置、predefined-options、增量 checkpoint |
| Savepoint 恢复失败 | 检查 operator uid、状态类型兼容性、`--allowNonRestoredState` |

### 7.3 日志位置

| 部署方式 | 日志位置 |
|---------|---------|
| Standalone | `$FLINK_HOME/logs/` |
| Kubernetes | `kubectl logs <pod>` / ConfigMap 中的 log4j 配置 |
| YARN | `yarn logs -applicationId <appId>` |

### 7.4 临时目录

```yaml
io.tmp.dirs: /data/flink/tmp    # 含 RocksDB 文件、批处理溢写、缓存 jar
```
> ⚠️ 应指向"不会被自动定期清理"的目录，否则删除后会触发重量级恢复。

---

## 8. 生产就绪检查清单

### ✅ 1. 显式设置 Max Parallelism

```java
stream.keyBy(...).setMaxParallelism(256)
```
- 决定有状态算子可扩展到的最大并行度
- **作业启动后无法在不丢弃 state 的情况下更改**
- 约束：`0 < parallelism <= max parallelism <= 2^15`
- 未设置时默认逻辑：
  - 并行度 ≤ 128 → `128`
  - 并行度 > 128 → `MIN(nextPowerOfTwo(parallelism + parallelism/2), 2^15)`

### ✅ 2. 为所有算子设置 UID

```java
.map(new MyFunc()).uid("mapper-1")
.keyBy(...).process(new MyProc()).uid("processor-1")
```
- Savepoint 恢复时算子状态映射的基础
- 默认行为（遍历 JobGraph 哈希生成）"very fragile"
- 可用 `ExecutionConfig#disableAutoGeneratedUIDs` 强制校验

### ✅ 3. 选择合适的 State Backend

- 小状态 + 低延迟 → `hashmap`
- 大状态 + 生产 → `rocksdb`（开启增量 checkpoint）
- 超大状态 + 云原生 → `forst`（实验性）

### ✅ 4. 选择合适的 Checkpoint Interval

- 权衡 SLA、交付频率、TM 负载
- 生产建议：1~5 分钟，配合增量 checkpoint
- **实际测试和度量是最可靠的手段**

### ✅ 5. 配置 JobManager 高可用

- ZooKeeper 或 Kubernetes HA
- JobManager 是单点故障，崩溃后无法提交新任务

### ✅ 6. 保障集群访问安全

- 不要将集群直接暴露在公网
- 通过内网限制访问，或使用 TLS + 认证 + RBAC
- 启用内部通信 SSL（mTLS）和 REST SSL

### ✅ 7. 配置持久化 Checkpoint 存储

```yaml
execution.checkpointing.dir: hdfs:///flink/checkpoints   # 或 s3://
execution.checkpointing.storage: filesystem
```
- **所有 HA 部署必须用 FileSystemCheckpointStorage**

### ✅ 8. 配置 Working Directory

```yaml
process.working-dir: /data/flink/working
execution.state-recovery.from-local: true
taskmanager.resource-id: <deterministic-id>
```

### ✅ 9. 配置外部化 Checkpoint 保留

```yaml
execution.checkpointing.externalized-checkpoint-retention: RETAIN_ON_CANCELLATION
```
- 取消作业时保留 checkpoint，便于恢复

### ✅ 10. 配置监控告警

- Prometheus / OTel metric reporter
- 监控 checkpoint 成功率、反压、TM 内存
- 配置 Web UI 访问控制

---
