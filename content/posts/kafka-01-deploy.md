---
title: "Kafka 4.4（01）：版本、架构与 KRaft 部署"
date: 2026-12-02T14:00:00+08:00
draft: false
description: "版本现状与 4.x 大背景（KRaft、分层存储、队列等）、架构速览（运维视角）、部署规划（环境/硬件/OS）、安装与初始化（KRaft 动态 quorum/静态集群/单节点）、核心配置速查（含官方默认值）。"
tags: ["Kafka", "KRaft", "部署", "架构"]
series: "Kafka 4.4 运维"
---

> 整理自 Apache Kafka 官方 4.4 文档，整理时间 2026-12-02。非官方内容已标注：附录 A.4 的 systemd 单元为实践示例；§14.2 瓶颈矩阵中的「定位路径」与 §14.3 扩容决策顺序是按官方机制推导的运维实践（官方文档未给出每 broker 分区数等硬性上限）。
>
> **本系列**：[01 版本、架构与 KRaft 部署](/posts/kafka-01-deploy/) · [02 安全、监控与日常运维](/posts/kafka-02-ops/) · [03 升级、场景与规模化](/posts/kafka-03-scale/) · [04 故障排查实战](/posts/kafka-04-troubleshooting/)

## 1. 版本现状与 4.x 大背景

### 1.1 发布时间线

| 版本 | 发布日期 | 备注 |
|---|---|---|
| 4.0.0 | 2025-03-18 | 首个移除 ZooKeeper 的大版本 |
| 4.1.0 | 2025-09-02 | 动态控制器 quorum（KIP-853）生产可用 |
| 4.2.0 | 2026-02-17 | Share Groups（KIP-932）、Streams 新 rebalance 协议（KIP-1071）生产可用 |
| 4.3.0 | 2026-05-22 | 日志目录 cordon（KIP-1066）；动态 quorum 控制器支持动态配置 |
| **4.4.0** | **2026-10-22** | **当前最新**；控制器可注销（KIP-1312）、Share Group 死信队列（KIP-1191）等 |
| 4.3.2 | 2026-10-23 | 修复分层存储两个潜在丢数据问题（KAFKA-20732 / KAFKA-20979） |
| 4.2.2 | 2026-09-29 | 维护版本 |

### 1.2 4.x 与 3.x 的关键差异（部署运维必须知道）

- **ZooKeeper 彻底移除**：4.x 只支持 KRaft 模式。ZK 集群必须先通过**桥接版本 3.9**（最后一个桥接版）迁移到 KRaft，才能升级到 4.x。
- **Java 8 移除**（4.0 起）：Server/Connect 需要 **Java 17+**；Clients/Streams 最低 Java 11。
- **Scala 2.12 构建移除**：4.x 只发布 2.13 构建（`kafka_2.13-4.4.0.tgz`）。
- **旧协议移除**（KIP-896）：pre-0.10.x 协议客户端无法连接 4.x。
- **CLI 变化**：所有管理命令的 `--zookeeper` 参数已移除，一律用 `--bootstrap-server`（控制器用 `--bootstrap-controller`）。
- `inter.broker.protocol.version` 配置移除，由 **`metadata.version`** 特性版本统一控制（用 `kafka-features.sh` 管理）。
- KRaft 下 **`advertised.listeners` 不再支持动态修改**，改它需要重启进程。
- `CreateTopicPolicy` / `AlterConfigPolicy` 插件**运行在控制器上**（不再在 broker），JAR 与配置要部署到控制器节点。
- 自定义 `KafkaPrincipalBuilder` 必须同时实现 `KafkaPrincipalSerde`，否则 broker 无法向控制器转发请求。
- KRaft 模式下配置值大小上限为 `Short.MAX_VALUE`（不能再用 append 方式拼超长配置值）。

### 1.3 4.4.0 运维相关要点（官方 Upgrade Notes 精选）

- **`broker.id` 弃用**，5.0 将移除，统一用 **`node.id`**（KIP-1232）；分层存储插件也应改读 `node.id`。
- **`kafka-storage` 格式化的目录不再前向兼容**（KIP-1170）：broker 版本必须 **≥** 格式化其目录时所用的 `kafka-storage` 工具版本（与 `--release-version` 无关）。→ 用同版本工具格式化，别用新版工具格式化后跑旧版 broker。
- **控制器可注销**：新增 `kafka-cluster.sh unregister-controller` 与 `kafka-metadata-quorum.sh remove-controller --unregister`（KIP-1312，需要 metadata.version 4.4-IV2）。
- **OAUTHBEARER 启动即失败**：配置了 `sasl.oauthbearer.jwks.endpoint.url` 但没配 `expected.audience` / `expected.issuer` 的 broker，升级 4.4 后会**启动失败**（老版本能起）。要放行需显式设 `sasl.oauthbearer.allow.unverified.audience/issuer=true`（官方强烈不建议）。
- `kafka-cluster.sh api-versions` 取代 `kafka-broker-api-versions.sh`（后者下个大版本移除，KIP-1220）。
- 新增 Linux I/O 指标：`/proc/self/io` 全部 7 个字段暴露到 JMX（`linux-disk-rchar/wchar/syscr/syscw/cancelled-write-bytes` 等），可算 page cache 命中率、写放大（KIP-1291）。
- 分层存储新增 `remote.copy.lag.bytes` / `remote.copy.lag.ms`（KIP-1241，延迟上传以降低远端冗余成本）。
- Share Group 死信队列（DLQ）：`share.version` 升到 2 后可用（KIP-1191），详见系列 02 第 3.6 节。
- Connect 分布式模式新增 `internal.topics.automatic.creation.enable`（默认 true；设 false 则内部 topic 缺失时启动失败），并提供 `connect-internal-topics.sh` 手动建内部 topic（KIP-1209）。
- `group.consumer.assignors` 配出重名（如内置 assignor 同时按名字和类名列出）现在**启动即报 ConfigException**。
- 组协调器一批 Yammer 指标弃用（5.0 移除），改用 `kafka.server:type=group-coordinator-metrics,...`（KIP-1301）——监控看板要同步迁移。
- 客户端新增 `bootstrap.resolve.timeout.ms`（KIP-909，异步 DNS 解析；Streams/Connect 暂不支持，强制为 0）。
- 协议解码增加分配上限（>100 万元素的数组/集合、>1 万 tagged-field 直接拒绝），防御异常报文。

---

## 2. 架构速览（运维视角）

### 2.1 KRaft 元数据面

- 集群元数据保存在内部 topic **`__cluster_metadata`**（单分区），由**控制器 quorum** 用 Raft 协议复制；broker 作为 **observer** 拉取元数据。
- 控制器节点把元数据日志与快照写在 `metadata.log.dir`（未配置则用 `log.dirs` 的第一个目录）。
- 每个 Kafka 服务器由 **`process.roles`** 决定角色：
  - `broker`：只处理数据请求
  - `controller`：只参与元数据 quorum
  - `broker,controller`：**combined 模式**——官方明确：适合开发环境，**关键生产环境不推荐**（控制器无法独立滚动/扩缩，隔离性差）
- 控制器数量：**3 或 5**（容忍 N 个并发故障需要 **2N+1** 个控制器）。3 个容忍 1 故障，5 个容忍 2 故障；多数派存活才可用。
- 官方资源建议：典型集群控制器 **5GB 内存 + 元数据盘 5GB** 足够（控制器把全部元数据常驻内存）。

### 2.2 静态 quorum vs 动态 quorum（KIP-853）

| | 静态 quorum（旧） | 动态 quorum（4.1+，推荐） |
|---|---|---|
| 关键配置 | `controller.quorum.voters=id@host:port,...` | `controller.quorum.bootstrap.servers=host:port,...` |
| 特性版本 | `kraft.version=0`（或缺失） | `kraft.version≥1` |
| 控制器增删 | 改所有节点配置 + 滚动重启 | `kafka-metadata-quorum.sh add-controller / remove-controller` 在线完成 |
| 说明 | 所有 broker/controller 都要列全 voters | 类似客户端 `bootstrap.servers`，尽量多列但不必全 |

判断当前模式：

```bash
bin/kafka-features.sh --bootstrap-controller localhost:9093 describe
# kraft.version FinalizedVersionLevel: 0 → 静态；≥1 → 动态
```

静态 → 动态升级路径（4.1+）：先 `kafka-features.sh upgrade --feature kraft.version=1`（或 `--release-version 4.1`），确认成功后再把所有节点的 `controller.quorum.voters` 换成 `controller.quorum.bootstrap.servers`。

### 2.3 数据面要点

- Topic → Partition → Replica；每个分区一个 **leader**，其余为 follower；**ISR**（同步副本集合）+ **高水位（HW）** 决定可见性与持久性语义。
- `min.insync.replicas` + 生产者 `acks=all` 组合决定"至少多少副本确认才算写成功"。
- **ELR（Eligible Leader Replicas，KIP-966）**：4.0 引入，**4.1 起新集群默认启用**。在"严格 min ISR"规则下（ISR < minISR 时 HW 不前进），一些不在 ISR 中的副本其实是安全可选的，控制器把它们记为 ELR。选举顺序：
  1. ISR 非空 → 从 ISR 选
  2. ELR 非空 → 选一个未被 fenced 的
  3. 否则 → 选最后一个已知 leader（若未 fenced）
- 内部 topic 一览（**严禁手动改分区数**）：`__cluster_metadata`、`__consumer_offsets`、`__transaction_state`、`__share_group_state`（4.2+，share group 用）、`__remote_log_metadata`（分层存储用）。

---

## 3. 部署规划：环境、硬件与操作系统

### 3.1 Java 版本（官方 Operations → Java Version）

- **完全支持：Java 17 / 21 / 25**；Java 11 仅支持部分模块（clients、streams 及相关）。
- 官方建议跑**最新 LTS**（撰写时为 Java 25），并打最新补丁版（老版本通常有已披露漏洞）。
- 官方推荐 JVM 参数（OpenJDK 系）：

```
-Xmx6g -Xms6g -XX:MetaspaceSize=96m -XX:+UseG1GC
-XX:MaxGCPauseMillis=20 -XX:InitiatingHeapOccupancyPercent=35 -XX:G1HeapRegionSize=16M
-XX:MinMetaspaceFreeRatio=50 -XX:MaxMetaspaceFreeRatio=80 -XX:+ExplicitGCInvokesConcurrent
```

- 官方参考数据（LinkedIn 最繁忙集群之一，峰值）：60 brokers、5 万分区（RF=2）、80 万 msg/s 入、300MB/s 入 + 1GB/s+ 出；90 分位 GC 停顿约 21ms，young GC < 1 次/秒。

### 3.2 硬件与操作系统（官方 Operations → Hardware and OS）

- 官方参考机型：双路四核 Xeon + 24GB 内存 + 8×7200rpm SATA。**磁盘吞吐通常是瓶颈，盘越多越好**。
- 内存估算经验公式：`内存 ≈ 写入吞吐 × 30s`（为活跃读写留 30 秒缓冲），其余内存留给 page cache。
- **不建议跨多个高延迟机房拉通单集群**（复制延迟高、网络分区时无法各地保持可用）；正确姿势是每个机房本地集群 + MirrorMaker2 镜像（见系列 03 第 2 章）。

### 3.3 三项必调的 OS 参数

| 项目 | 官方建议 | 说明 |
|---|---|---|
| 文件描述符上限 | **≥ 100000**（起步值） | 日志段 + 连接都吃 fd；粗算 `分区数 × (分区大小/段大小)` 再加连接数 |
| `vm.max_map_count` | 关注并调大 | **每个日志段的 index/timeindex 各占 1 个 map area（每段 2 个）**；默认常为 65535，单 broker 建 5 万分区就要 10 万 map area → `OutOfMemoryError (Map failed)` 直接崩 |
| socket 缓冲区上限 | 跨 DC 场景调大 | 配合 `socket.send.buffer.bytes` / `socket.receive.buffer.bytes` 做高延迟链路高吞吐 |

### 3.4 磁盘与文件系统

- **多盘**：Kafka 数据盘不要与应用日志/系统盘混用。多 `log.dirs` 时分区按 **round-robin** 分配到目录，每个分区完整落在一个目录里；分区数据不均会造成盘间负载不均。
- **RAID 权衡**：RAID 在低层均衡负载可能更好，但写吞吐损失大、可用空间小；且重建阵列时 I/O 密集到"实际等于服务器不可用"，可用性收益有限——Kafka 自身副本已提供冗余。
- **文件系统选型：XFS 首选**。官方对比测试（以 `Request Local Time` 为主指标）：XFS ≈160ms，最好的 EXT4 配置 250ms+，且 XFS 波动更小、无需调参。
- 挂载选项：**`noatime`**（Kafka 完全不依赖 atime，消费者 bootstrap 时能省大量写）。
- EXT4 若必须用，可调 `data=writeback`、关 journaling、`commit=num_secs`、`nobh`、`delalloc`、`fast_commit`（Linux 5.10+）——但官方提醒：这些选项在多机同时掉电等场景下**更可能造成文件系统/数据损坏**，单 broker 故障无所谓（盘可擦掉从副本重建）。
- **刷盘策略：保持默认（完全禁用应用层 fsync）**，依赖 OS 后台刷写 + Kafka 后台 flush。官方观点：副本机制提供的保证强于本地 fsync；应用层 fsync 会打乱写合并、引入延迟。崩溃恢复时对未确认 fsync 的段做 CRC 校验并重建 offset 索引。

---

## 4. 安装与初始化（KRaft）

### 4.1 下载与校验

```bash
# 二进制（Scala 2.13 构建）
kafka_2.13-4.4.0.tgz        # 官网提供 asc + sha512 校验
# 源码
kafka-4.4.0-src.tgz
```

Docker 官方镜像：

```bash
docker pull apache/kafka:4.4.0          # JVM 版（3.7.0 起提供）
docker run -p 9092:9092 apache/kafka:4.4.0

docker pull apache/kafka-native:4.4.0   # GraalVM Native 版（3.8.0 起提供）
# 官方标注：实验性，仅供本地开发测试，不建议生产；4.4.0 起才支持 SASL
```

### 4.2 单机快速启动（官方 Quickstart）

```bash
tar -xzf kafka_2.13-4.4.0.tgz && cd kafka_2.13-4.4.0   # 需 Java 17+

KAFKA_CLUSTER_ID="$(bin/kafka-storage.sh random-uuid)"
bin/kafka-storage.sh format --standalone -t $KAFKA_CLUSTER_ID -c config/server.properties
bin/kafka-server-start.sh config/server.properties

bin/kafka-topics.sh --create --topic quickstart-events --bootstrap-server localhost:9092
bin/kafka-console-producer.sh --topic quickstart-events --bootstrap-server localhost:9092
bin/kafka-console-consumer.sh --topic quickstart-events --from-beginning --bootstrap-server localhost:9092
```

### 4.3 集群初始化（官方 Provisioning 流程）

**重要变化**：Kafka 不再自动格式化空目录、不再自动生成 cluster ID。原因：自动格式化会掩盖错误状态——如果多数控制器都带着空日志目录起来，可能选出缺失已提交数据的 leader。

```bash
# 0) 生成集群 ID（全集群唯一，格式化每个节点都要用）
CLUSTER_ID="$(bin/kafka-storage.sh random-uuid)"
```

**方式一（官方推荐）：先单控制器 bootstrap，再动态加其余控制器**

```bash
# 首个控制器：--standalone 会在 metadata.log.dir 生成 meta.properties（含随机 directory.id）
# 并写入初始快照（KRaftVersionRecord + VotersRecord，使自己成为唯一 voter）
bin/kafka-storage.sh format --cluster-id <CLUSTER_ID> --standalone --config config/controller.properties
bin/kafka-server-start.sh config/controller.properties
# 其余控制器按 §8.8 的 add-controller 流程逐个加入
```

**方式二：一次成型多控制器（`--initial-controllers`）**

```bash
CONTROLLER_0_UUID="$(bin/kafka-storage.sh random-uuid)"
CONTROLLER_1_UUID="$(bin/kafka-storage.sh random-uuid)"
CONTROLLER_2_UUID="$(bin/kafka-storage.sh random-uuid)"

# 在每台控制器上执行，且所有节点的该参数值必须完全一致
bin/kafka-storage.sh format --cluster-id ${CLUSTER_ID} \
  --initial-controllers "0@controller-0:1234:${CONTROLLER_0_UUID},1@controller-1:1234:${CONTROLLER_1_UUID},2@controller-2:1234:${CONTROLLER_2_UUID}" \
  --config config/controller.properties
# 格式：{replicaId}@{host}:{port}:{directoryId}
```

**新增节点（加入已有集群）**

```bash
# 新 broker：不带额外 flag
bin/kafka-storage.sh format --cluster-id <CLUSTER_ID> --config config/server.properties

# 新控制器：--no-initial-controllers
bin/kafka-storage.sh format --cluster-id <CLUSTER_ID> --config config/controller.properties --no-initial-controllers
```

> 静态/动态 quorum 在**格式化时**就定死：未设置 `controller.quorum.voters` 且使用了 `--standalone` / `--initial-controllers` / `--no-initial-controllers` 之一 → 动态 quorum。按官方流程走就是动态。

### 4.4 4.4 特别注意

- `kafka-storage` 格式化的目录**不再前向兼容**（KIP-1170）：**broker 版本必须 ≥ 格式化工具版本**。混版本部署/回滚时尤其注意。

---

## 5. 核心配置速查（含官方默认值）

### 5.1 官方"必备配置"五项

`node.id`、`log.dirs`、`process.roles`、`controller.quorum.bootstrap.servers`、`controller.listener.names`

### 5.2 身份与网络

| 参数 | 默认值 | 更新模式 | 说明 |
|---|---|---|---|
| `node.id` | （必填） | read-only | KRaft 下标识节点；4.4 起取代 `broker.id` |
| `broker.id` | -1 | read-only | **已弃用，5.0 移除**，改用 `node.id` |
| `process.roles` | （必填） | read-only | `broker` / `controller` / `broker,controller` |
| `listeners` | `PLAINTEXT://:9092` | per-broker | 格式 `{NAME}://{host}:{port}`，逗号分隔 |
| `advertised.listeners` | null | read-only | 对外通告地址；**KRaft 下改它要重启** |
| `listener.security.protocol.map` | `SASL_SSL:SASL_SSL,PLAINTEXT:PLAINTEXT,SSL:SSL,SASL_PLAINTEXT:SASL_PLAINTEXT` | per-broker | 监听器名 → 安全协议 |
| `inter.broker.listener.name` | null | read-only | broker 间通信监听器（主要用于副本复制） |
| `controller.listener.names` | （必填） | read-only | 控制器监听器；**不能与 inter-broker 相同**；broker 用它连 quorum（取列表第一个） |
| `controller.quorum.bootstrap.servers` | ""（动态 quorum 必填） | read-only | 控制器端点列表，`host:port` 逗号分隔 |
| `controller.quorum.voters` | ""（静态 quorum 用） | read-only | `id@host:port` 格式；动态 quorum 下**不得设置** |
| `broker.rack` | null | read-only | 机架/AZ 标识，用于副本跨机架分布 |

### 5.3 线程与连接

| 参数 | 默认值 | 更新模式 | 说明 |
|---|---|---|---|
| `num.network.threads` | 3 | cluster-wide | 网络收发线程；除控制器监听器外**每个 listener 各有自己的线程池** |
| `num.io.threads` | 8 | cluster-wide | 请求处理线程（可能含磁盘 I/O） |
| `background.threads` | 10 | cluster-wide | 后台任务线程 |
| `num.replica.fetchers` | 1 | cluster-wide | 每个源 broker 的复制拉取线程数（总 fetcher 数 = 该值 × broker 数） |
| `num.recovery.threads.per.data.dir` | 2 | cluster-wide | 启动恢复/关停刷盘时每数据目录线程数 |
| `queued.max.requests` | 500 | read-only | data-plane 请求队列上限，超过则网络线程停读 |
| `queued.max.request.bytes` | -1 | read-only | 队列字节上限（-1 不限） |
| `max.connections` | 2147483647 | cluster-wide | broker 总连接上限（可加 `listener.name.` 前缀按监听器设） |
| `max.connections.per.ip` | 2147483647 | cluster-wide | 每 IP 连接上限 |
| `max.connections.per.ip.overrides` | （空） | read-only | 按 IP/主机名覆盖，如 `hostName:100,127.0.0.1:200` |
| `max.connection.creation.rate` | 2147483647 | cluster-wide | 新建连接速率上限 |
| `socket.send.buffer.bytes` | 102400 | read-only | SO_SNDBUF；-1 用 OS 默认；跨 DC 高吞吐需调大 |
| `socket.receive.buffer.bytes` | 102400 | read-only | SO_RCVBUF |
| `socket.request.max.bytes` | 104857600 (100MB) | read-only | 单请求最大字节 |
| `connection.failed.authentication.delay.ms` | 100 | read-only | 认证失败后延迟关连接 |

### 5.4 存储与保留

| 参数 | 默认值 | 更新模式 | 说明 |
|---|---|---|---|
| `log.dirs` | null | read-only | 数据目录（逗号分隔）；未设则用 `log.dir` |
| `log.dir` | `/tmp/kafka-logs` | read-only | 旧参数，生产务必显式设 `log.dirs` |
| `log.segment.bytes` | 1073741824 (1GB) | cluster-wide | 单段大小 |
| `log.retention.hours` | 168（7 天） | read-only | 优先级低于 `log.retention.ms` |
| `log.retention.ms` | null | cluster-wide | -1 表示不限时间 |
| `log.retention.bytes` | -1 | cluster-wide | 单分区日志上限（-1 不限） |
| `log.retention.check.interval.ms` | 300000 (5min) | read-only | 清理检查周期 |
| `log.cleanup.policy` | `delete` | cluster-wide | `delete` / `compact` |
| `log.cleaner.threads` | 1 | cluster-wide | compact 清理线程 |
| `log.index.interval.bytes` | 4096 | cluster-wide | offset 索引条目间隔 |
| `log.flush.interval.messages` | Long.MAX | cluster-wide | 官方建议保持默认（不做应用层 fsync） |
| `log.flush.interval.ms` | null | cluster-wide | 同上 |
| `message.max.bytes` | 1048588 | cluster-wide | 单批最大字节（压缩后）；topic 级为 `max.message.bytes` |
| `compression.type` | `producer` | cluster-wide | gzip/snappy/lz4/zstd/uncompressed/producer |

### 5.5 副本与内部 topic

| 参数 | 默认值 | 更新模式 | 说明 |
|---|---|---|---|
| `default.replication.factor` | 1 | read-only | 自动建 topic / Streams 内部 topic / AdminClient RF=-1 时使用；**生产建议 3** |
| `min.insync.replicas` | 1 | cluster-wide | 配合 `acks=all`；**生产建议 2** |
| `unclean.leader.election.enable` | false | cluster-wide | 允许非 ISR 副本当 leader（可能丢数据），保持 false |
| `replica.lag.time.max.ms` | 30000 | read-only | follower 超过该时间未追上则踢出 ISR |
| `replica.fetch.max.bytes` | 1048576 | read-only | 每分区拉取字节上限（非绝对上限） |
| `replica.fetch.wait.max.ms` | 500 | read-only | 必须始终小于 `replica.lag.time.max.ms` |
| `replica.socket.timeout.ms` | 30000 | read-only | 至少 ≥ `replica.fetch.wait.max.ms` |
| `auto.leader.rebalance.enable` | true | read-only | 后台线程周期性把 leader 迁回 preferred replica |
| `leader.imbalance.check.interval.seconds` | 300 | read-only | 上述检查周期 |
| `controlled.shutdown.enable` | true | read-only | 优雅停机：先刷日志、再转移 leader（RF>1 且有存活副本才成功） |
| `offsets.topic.replication.factor` | 3 | read-only | `__consumer_offsets` RF；集群规模不够时内部 topic 创建会失败 |
| `offsets.retention.minutes` | 10080（7 天） | read-only | 组无成员后 offset 保留期 |
| `offsets.load.buffer.size` | 5242880 | read-only | 加载组元数据的批量读大小 |
| `transaction.state.log.replication.factor` | 3 | read-only | `__transaction_state` RF |
| `transaction.state.log.min.isr` | 2 | read-only | 事务 topic minISR |
| `group.initial.rebalance.delay.ms` | 3000 | read-only | 新组首次 rebalance 等待时间 |
| `group.coordinator.rebalance.protocols` | `classic,consumer,streams` | read-only | **已弃用（5.0 移除）**，未来全由 feature version 控制 |
| `share.coordinator.state.topic.replication.factor` | 3 | read-only | `__share_group_state` RF；**<3 broker 集群需显式设 1** |
| `share.coordinator.state.topic.min.isr` | 2 | read-only | 同上 |

### 5.6 Topic 级默认与其他

| 参数 | 默认值 | 更新模式 | 说明 |
|---|---|---|---|
| `num.partitions` | 1 | read-only | 自动建 topic 默认分区数 |
| `auto.create.topics.enable` | true | read-only | **生产建议 false**（多租户尤其） |
| `delete.topic.enable` | true | read-only | false 时删除请求被显式拒绝 |
| `remote.log.storage.system.enable` | false | read-only | 分层存储总开关（见 §10.4） |

### 5.7 KRaft 元数据与 quorum

| 参数 | 默认值 | 说明 |
|---|---|---|
| `metadata.log.dir` | null | 元数据日志目录；未设则用 `log.dirs` 第一个目录 |
| `metadata.log.segment.bytes` | 1073741824 (1GB) | 元数据段大小 |
| `metadata.log.segment.ms` | 604800000（7 天） | 元数据段滚动时间 |
| `metadata.log.max.record.bytes.between.snapshots` | 20971520 (20MB) | 快照与 HW 间字节数超过该值就生成新快照 |
| `metadata.log.max.snapshot.interval.ms` | 3600000（1 小时） | 有未入快照的已提交记录时，最长等待时间 |
| `controller.quorum.election.timeout.ms` | 1000 | 无法从 leader 拉取时触发选举的等待上限 |
| `controller.quorum.fetch.timeout.ms` | 2000 | voter 成为候选者的拉取超时；leader 未收到有效 fetch/fetchSnapshot 的上限 |
| `controller.quorum.append.linger.ms` | 25 | leader 攒写后刷盘的等待时间 |

### 5.8 动态配置说明

- **Update Mode** 三种：`read-only`（必须改文件 + 重启）、`per-broker`（可对单节点动态改）、`cluster-wide`（可全集群默认动态改）。
- 动态修改用 `kafka-configs.sh --entity-type brokers`；控制器日志级别用 `--entity-type broker-loggers` + `--bootstrap-controller`。
- **4.3 之前**，动态 quorum 的控制器不支持动态配置更新（只有 broker 和静态 quorum 控制器支持）；4.3 起补齐（KAFKA-18928）。
- 集群级默认动态配置会影响**所有 broker 和控制器**（例如 `--entity-default --add-config max.connections=10000`）。

---
