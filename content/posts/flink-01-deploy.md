---
title: "Flink 2.3（01）：架构、内存与三大部署方式"
date: 2026-12-02T15:00:00+08:00
draft: false
description: "版本与生态概览、集群架构（JobManager/TaskManager）、Application vs Session 模式与部署决策、config.yaml 配置体系、TaskManager/JobManager 内存模型与调优、Standalone/Native K8s/Operator/YARN 部署实操、ZooKeeper/K8s 高可用。"
tags: ["Flink", "Standalone", "Kubernetes", "YARN"]
series: "Flink 2.3 运维"
---

> 整理自 Apache Flink 官方文档（nightlies.apache.org/flink/flink-docs-release-2.3/，对应版本 **2.3.0**），整理日期 2026-12-02。
>
> **本系列**：[01 架构、内存与三大部署方式](/posts/flink-01-deploy/) · [02 状态管理、监控安全与升级](/posts/flink-02-ops/) · [03 2.3 变更、场景与规模化](/posts/flink-03-scale/) · [04 故障排查实战](/posts/flink-04-troubleshooting/)

## 1. 版本与生态概览

| 组件 | 最新版本 | 发布日期 | 备注 |
|------|---------|---------|------|
| Apache Flink | **2.3.0** | 2026-06-25 | 当前稳定版 |
| Apache Flink LTS | 1.20.5 | 2026-06-03 | 长期支持线 |
| Flink CDC | 3.7.0 | — | 兼容 1.20.x 和 2.2.x |
| Flink Kubernetes Operator | 1.16.1 | 2026-09 | 兼容 Flink 2.x |
| Flink ML | 2.3.0 | — | |
| Flink Stateful Functions | 3.3.0 | — | |
| Flink Agents | 0.4.0 | — | 兼容 1.20.x ~ 2.3.x |

**重要变更**：自 Flink 2.0 起，配置文件从 `flink-conf.yaml` 迁移为 `config.yaml`（YAML 1.2 格式），可用 `bin/migrate-config-file.sh` 迁移。

---

## 2. 集群架构

### 2.1 核心组件

```mermaid
%%{init: {"flowchart": {"nodeSpacing": 20, "rankSpacing": 30, "padding": 6}, "themeVariables": {"fontSize": "13px"}}}%%
flowchart TB
    C["Flink Client<br/>(CLI / REST / SQL Client / Python REPL)"]
    J["JobManager (JM)<br/>ResourceMgr · Dispatcher · JobMaster"]
    T["TaskManager (TM) × N<br/>Slot 1 · Slot 2 · ... · Slot N"]
    Z["ZooKeeper / K8s HA"]
    F["文件系统 (checkpoint)"]
    E["外部系统 (Kafka/S3/ES)"]
    C -->|"编译 JobGraph → 提交"| J
    J -->|"调度 Task"| T
    T -.-> Z
    T -.-> F
    T -.-> E
```

### 2.2 外部依赖组件

| 组件 | 用途 | 是否必需 |
|------|------|---------|
| ZooKeeper / K8s HA | Leader 选举、元数据持久化 | HA 部署必需 |
| 分布式文件系统 | Checkpoint/Savepoint 存储 | 生产必需 |
| 资源框架 (YARN/K8s) | 动态资源分配 | 按部署方式 |
| 指标存储 (Prometheus 等) | 监控告警 | 推荐 |

---

## 3. 部署模式与方式选择

### 3.1 两种部署模式

| 维度 | Application Mode | Session Mode |
|------|-----------------|--------------|
| 集群生命周期 | 随应用启停，一应用一集群 | 独立于应用，集群常驻 |
| `main()` 执行位置 | JobManager（集群端） | 客户端或集群端 |
| 资源隔离 | 应用级隔离 | 共享，相互竞争 |
| 客户端负载 | 低 | 可能较高 |
| 故障影响范围 | 仅本应用 | 同集群所有作业 |
| JAR 位置 | 需打包在 `usrlib/` 或通过 artifact 上传 | 提交时指定 |
| 适用场景 | **生产推荐** | 开发调试、多小作业共享 |

**Application Mode 注意事项**：
- HA 仅支持单 streaming 作业或多 batch 作业
- 多作业应用：阻塞式 `execute()` 顺序执行，`executeAsync()` 并行启动
- 任一作业异常终止时默认关闭整个应用，可通过 `execution.terminate-application-on-any-job-terminated-exceptionally` 控制

### 3.2 三种资源部署方式

| 方式 | 特点 | 适用场景 |
|------|------|---------|
| **Standalone** | 仅需 JVM，最基础 | 本地开发、小规模生产、Docker |
| **Native Kubernetes** | Flink 直接管理 Pod 生命周期 | 云原生弹性伸缩 |
| **YARN** | 运行在 Hadoop YARN 上 | 已有 Hadoop 生态 |

### 3.3 部署决策指引

```mermaid
%%{init: {"flowchart": {"nodeSpacing": 24, "rankSpacing": 34, "padding": 7}, "themeVariables": {"fontSize": "14px"}}}%%
flowchart LR
    Q1{"强隔离 / 多租户？"}
    Q1 -->|是| APP["Application Mode（推荐）"]
    Q1 -->|否| SES["Session Mode（共享）"]
    APP --> Q2{"部署环境？"}
    Q2 -->|"K8s"| NK["Native K8s / Operator"]
    Q2 -->|"Hadoop"| Y["YARN Application"]
    Q2 -->|"裸机"| SA["Standalone + Docker"]
```

---

## 4. 配置文件

### 4.1 格式变更（2.0+）

- **旧格式**：`flink-conf.yaml`（已不支持）
- **新格式**：`config.yaml`（YAML 1.2）
- **迁移工具**：`bin/migrate-config-file.sh`

### 4.2 配置文件位置

```
$FLINK_HOME/conf/config.yaml    # 主配置
$FLINK_HOME/conf/masters        # JobManager 主机列表
$FLINK_HOME/conf/workers        # TaskManager 主机列表
$FLINK_HOME/conf/log4j.properties   # 日志配置
$FLINK_HOME/conf/log4j-console.properties  # K8s 控制台日志
```

### 4.3 动态配置覆盖

命令行 `-D` 参数可覆盖配置文件中的任何配置项：

```bash
./bin/flink run -Dpipeline.max-parallelism=120 -Dtaskmanager.memory.process.size=4096m ...
```

---

## 5. 内存模型与配置

### 5.1 TaskManager 内存模型

```mermaid
%%{init: {"flowchart": {"nodeSpacing": 20, "rankSpacing": 30, "padding": 5}, "themeVariables": {"fontSize": "13px"}}}%%
flowchart TB
    TPM["Total Process Memory"]
    TFM["Total Flink Memory"]
    HEAP["JVM Heap<br/>Framework(128mb) + Task"]
    OH["Off-Heap<br/>Framework/Task/Network"]
    MM["Managed Memory (0.4)<br/>RocksDB/排序/Python"]
    META["Metaspace (256mb)"]
    OVH["JVM Overhead<br/>0.1, 192mb~1gb"]
    TPM --> TFM
    TPM --> META
    TPM --> OVH
    TFM --> HEAP
    TFM --> OH
    TFM --> MM
```

**两种配置方式**（二选一，不要混用）：
1. 配置总内存（`taskmanager.memory.process.size` 或 `flink.size`），其余自动推导
2. 显式配置 `task.heap.size` + `managed.size`，其余自动推导

**Managed Memory 消费者权重**：
```yaml
taskmanager.memory.managed.consumer-weights: OPERATOR:70,STATE_BACKEND:70,PYTHON:30
```
- `OPERATOR`：内置算法（排序、哈希）
- `STATE_BACKEND`：RocksDB
- `PYTHON`：Python UDF 进程

**Network Memory**（带上下限的比例组件）：
```yaml
taskmanager.memory.network.fraction: 0.1    # 占 Total Flink Memory 比例
taskmanager.memory.network.min: 64 mb
taskmanager.memory.network.max: infinite    # 实际为 Long.MAX_VALUE
```

### 5.2 JobManager 内存模型

```mermaid
%%{init: {"flowchart": {"nodeSpacing": 20, "rankSpacing": 30, "padding": 5}, "themeVariables": {"fontSize": "13px"}}}%%
flowchart TB
    TPM["Total Process Memory"]
    HEAP["JVM Heap<br/>heap.size"]
    OH["Off-Heap (128mb)<br/>Pekko/框架/用户代码"]
    META["Metaspace (256mb)"]
    OVH["JVM Overhead<br/>0.1, 192mb~1gb"]
    TPM --> HEAP
    TPM --> OH
    TPM --> META
    TPM --> OVH
```

**JVM Overhead 计算**：`总进程内存 × fraction`，结果被 `min`/`max` 截断。

**Direct Memory 限制**：
```yaml
jobmanager.memory.enable-jvm-direct-memory-limit: true  # 通过 -XX:MaxDirectMemorySize 限制
```

### 5.3 内存调优要点

| 问题 | 调整方向 |
|------|---------|
| `OutOfMemoryError: Direct buffer memory` | 增大 `off-heap.size` |
| RocksDB OOM / 性能差 | 增大 `managed.size` 或 `managed.fraction` |
| GC 频繁 / 堆不足 | 增大 `task.heap.size`，减小 `managed.fraction` |
| 网络缓冲不足 | 增大 `network.fraction` 或 `network.min` |
| Metaspace OOM | 增大 `jvm-metaspace.size` |
| 容器被 OOM Kill | 增大 `jvm-overhead.max` 或总进程内存 |

> **注意**：Framework Heap/Off-Heap 无充分理由不要修改，Flink 不对框架与任务内存做隔离。

---

## 6. 部署实操

### 6.1 Standalone 部署

**前提**：Java 11+（2.x 不再支持 Java 8），UNIX-like 环境

**Session Mode 启动**：
```bash
# 1. 解压
tar -xzf flink-2.3.0-bin-scala_2.12.tgz
cd flink-2.3.0

# 2. 启动集群（JobManager + TaskManager）
./bin/start-cluster.sh

# 3. Web UI
# http://localhost:8081

# 4. 提交作业
./bin/flink run ./examples/streaming/TopSpeedWindowing.jar

# 5. 停止集群
./bin/stop-cluster.sh
```

**Application Mode 启动**：
```bash
# 将 JAR 放入 usrlib/
cp ./examples/streaming/TopSpeedWindowing.jar usrlib/

# 启动 JobManager（内嵌应用）
./bin/standalone-job.sh start \
  --job-classname org.apache.flink.streaming.examples.windowing.TopSpeedWindowing

# 启动 TaskManager（必须，否则应用无法运行）
./bin/taskmanager.sh start

# 停止
./bin/standalone-job.sh stop      # 或 stop-all
```

**多节点部署**：
```bash
# conf/masters — JobManager 主机
master1:8081

# conf/workers — TaskManager 主机（每行一个）
worker1
worker2
worker3

# config.yaml 必须设置
jobmanager.rpc.address: master1
```
要求：免密 SSH + 各节点目录结构一致。

**管理脚本一览**：

| 脚本 | 用途 |
|------|------|
| `start-cluster.sh` / `stop-cluster.sh` | 依据 masters/workers 启停集群 |
| `jobmanager.sh start\|stop\|start-foreground` | 管理 JobManager |
| `taskmanager.sh start\|stop\|start-foreground` | 管理 TaskManager |
| `standalone-job.sh start\|stop` | Application Mode JobManager |
| `historyserver.sh` | 历史服务器 |
| `start-zookeeper-quorum.sh` | HA 场景启停 ZK |

所有脚本均支持 `-D` 动态属性覆盖。

**添加 TaskManager**：
- 本地：多次执行 `./bin/taskmanager.sh start`
- 分布式：向 `conf/workers` 添加条目后重启

### 6.2 Working Directory（工作目录）

Flink 2.x 引入工作目录（FLIP-198），用于存储进程重启后可恢复的信息。

**目录结构**：
```
<WORKING_DIR_BASE>/
├── jm_<JM_RESOURCE_ID>/    # JobManager 工作目录
│   └── blob/               # BlobServer/BlobCache
└── tm_<TM_RESOURCE_ID>/    # TaskManager 工作目录
    ├── blob/
    └── localState/         # 本地状态恢复（需开启）
```

**配置参数**：
```yaml
process.working-dir: /path/to/working/dir/base     # 基路径（必须本地目录）
process.jobmanager.working-dir: /path/to/jm        # JM 专属
process.taskmanager.working-dir: /path/to/tm       # TM 专属
taskmanager.resource-id: TaskManager_1              # 确定性资源 ID（本地恢复必需）
execution.state-recovery.from-local: true           # 启用本地状态恢复
```

**必须持久化的内容**：
1. BlobServer/BlobCache 存储的 Blob
2. 启用本地恢复时的 local state
3. RocksDB 工作目录

> ⚠️ 默认 `io.tmp.dirs` 下的临时目录不可靠（随机选取），生产环境应显式配置 `process.working-dir` 到持久化卷。

**本地恢复条件**（FLIP-201）：
1. 启用 `execution.state-recovery.from-local`
2. TaskManager 有确定性资源 ID（`taskmanager.resource-id`）
3. 失败的 TM 以相同工作目录重启

### 6.3 Native Kubernetes 部署

**前提条件**：
- Kubernetes ≥ 1.9
- KubeConfig（`~/.kube/config`），具备 Pod 的 list/create/delete 权限
- 启用 Kubernetes DNS
- `default` service account 具备创建/删除 Pod 的 RBAC 权限

**Application Mode（生产推荐）**：
```bash
./bin/flink run --target kubernetes-application \
  -Dkubernetes.cluster-id=<cluster-id> \
  -Dkubernetes.container.image.ref=<image> \
  -Dkubernetes.namespace=<namespace> \
  -Dtaskmanager.memory.process.size=4096m \
  -Dkubernetes.taskmanager.cpu.amount=2 \
  -Dtaskmanager.numberOfTaskSlots=4 \
  --parallelism 8 \
  local:///opt/flink/usrlib/my-job.jar
```

**Session Mode（开发调试）**：
```bash
./bin/kubernetes-session.sh \
  -Dkubernetes.cluster-id=<cluster-id> \
  -Dkubernetes.container.image.ref=<image> \
  -Dtaskmanager.memory.process.size=4096m

# 停止
kubectl delete deployment/<cluster-id>
```

**关键配置参数**：

| 参数 | 作用 |
|------|------|
| `kubernetes.cluster-id` | 集群标识，必须唯一 |
| `kubernetes.container.image.ref` | Pod 使用的 Docker 镜像 |
| `kubernetes.namespace` | 部署命名空间 |
| `kubernetes.service-account` | JM 使用的服务账户 |
| `kubernetes.rest-service.exposed.type` | Web UI 暴露方式（ClusterIP/NodePort/LoadBalancer） |
| `kubernetes.jobmanager.replicas` | >1 可启动备用 JM 实现 HA |
| `kubernetes.pod-template-file.default` | 自定义 Pod 模板 |
| `kubernetes.persistent-volume-claims` | 挂载 PVC（格式 `pvc-name:/mount/path`） |
| `kubernetes.secrets` | 以文件形式挂载 Secret |
| `kubernetes.env.secretKeyRef` | 以环境变量暴露 Secret |

**日志**：Flink 将 `conf/log4j-console.properties` 作为 ConfigMap 暴露给 Pod，支持 `kubectl edit cm` 动态调整日志级别。

**资源清理**：依赖 K8s OwnerReference 机制，删除 deployment 后所有关联 ConfigMap/Service/Pod 自动回收。

### 6.4 Flink Kubernetes Operator

Operator 是 Native K8s 之上的更高层抽象，**推荐生产使用**。

**核心组件**：
- **Admission Webhook**：拦截资源创建/更新，Mutate（打标签）+ Validate（校验版本/配置/spec）
- **Reconciliation Loop**（基于 JOSDK）：
  1. **Observe**：通过 Flink REST API + K8s API 查询运行状态
  2. **Validate**：校验 spec，无效则搁置并使用上次有效版本
  3. **Reconcile**：diff 期望与当前 spec → 无变化跳过 / 仅并行度变化则扩缩容 / 作业变更则完整升级 / 未稳定则回滚

**CRD**：
- `FlinkDeployment`：定义完整的 Flink 集群 + 作业
- `FlinkSessionJob`：定义 Session 集群中的单个作业

**Operator vs Native K8s**：

| 维度 | Native K8s | K8s Operator |
|------|-----------|-------------|
| 部署方式 | CLI 命令 | 声明式 YAML (CRD) |
| 生命周期管理 | 手动 | 自动调和 |
| 升级 | 手动 savepoint + 重启 | 自动滚动升级 / 蓝绿部署 |
| 扩缩容 | 手动 | 自动（基于指标） |
| 回滚 | 手动 | 自动 |
| 适用场景 | 简单/临时 | **生产推荐** |

**1.16.x 新特性**：文档全面重组、K8s 原生 Conditions、Logback 支持、内置 metric reporter、蓝绿部署。

### 6.5 YARN 部署

```bash
# Session Mode
./bin/yarn-session.sh -n 4 -tm 4096 -s 2

# Application Mode
./bin/flink run --target yarn-application \
  -Djobmanager.memory.process.size=1024m \
  -Dtaskmanager.memory.process.size=4096m \
  -Dyarn.application.name=<name> \
  ./my-job.jar

# 提交到已有 YARN Session
./bin/flink run --target yarn-session -Dyarn.application.id=<appId> ./my-job.jar
```

---

## 7. 高可用 (HA)

### 7.1 HA 机制

JobManager 是单点故障。HA 通过 **Leader Election** 消除单点：
- 任意时刻只有一个 leading JobManager，其余为 standby
- Leader 故障时，standby 通过选举接管
- HA 服务封装三项能力：
  1. **Leader Election**：从 n 个候选者中选出唯一 leader
  2. **Service Discovery**：获取当前 leader 地址
  3. **State Persistence**：持久化 JobGraph、用户 JAR、已完成 checkpoint

### 7.2 支持的 HA 类型

| 类型 | 适用场景 | 前提 |
|------|---------|------|
| **ZooKeeper** | 所有部署方式 | 运行中的 ZK quorum |
| **Kubernetes** | 仅 K8s 环境 | 集群跑在 K8s 上 |

### 7.3 ZooKeeper HA 配置

```yaml
high-availability.type: zookeeper
high-availability.zookeeper.quorum: zk1:2181,zk2:2181,zk3:2181
high-availability.zookeeper.path.root: /flink
high-availability.cluster-id: /my-cluster        # 每集群唯一
high-availability.storageDir: hdfs:///flink/ha   # HA 元数据持久化路径
high-availability.jobmanager.port: 50000-50025   # 支持单端口/区间/组合
```

**Standalone HA 启动**：
```bash
# conf/masters 写两个 JM
localhost:8081
localhost:8082

# conf/zoo.cfg
server.0=localhost:2888:3888

# 启动
./bin/start-zookeeper-quorum.sh
./bin/start-cluster.sh
```

### 7.4 Kubernetes HA 配置

```yaml
high-availability.type: kubernetes
high-availability.storageDir: s3:///flink/ha
kubernetes.cluster-id: <cluster-id>
kubernetes.jobmanager.replicas: 2    # 启动备用 JM
```

### 7.5 HA 数据生命周期

- HA 元数据保留到应用达到终态（finished/cancelled/failed），随后全部删除
- **ApplicationResultStore**（`application-result-store.storage-path`）：归档应用级终态结果
- **JobResultStore**（`job-result-store.storage-path`）：归档作业级终态结果
- 残留产物会被标记为 dirty 并触发清理

### 7.6 作业匹配建议

恢复时按名称匹配作业，同名再按提交顺序匹配。**建议通过 `execute(jobName)` 为每个作业指定唯一名称**，避免非确定性提交顺序导致错配。
