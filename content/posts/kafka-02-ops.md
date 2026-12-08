---
title: "Kafka 4.4（02）：安全、监控与日常运维"
date: 2026-12-02T15:00:00+08:00
draft: false
description: "安全（SASL/SSL/ACL 前缀模式）、监控与告警（KRaft 指标、quorum 状态）、日常运维操作（topic/consumer group/分区重分配/控制器增删/迁移）。"
tags: ["Kafka", "安全", "监控", "运维"]
series: "Kafka 4.4 运维"
---

> 整理自 Apache Kafka 官方 4.4 文档，整理时间 2026-12-02。非官方内容已标注：附录 A.4 的 systemd 单元为实践示例；§14.2 瓶颈矩阵中的「定位路径」与 §14.3 扩容决策顺序是按官方机制推导的运维实践（官方文档未给出每 broker 分区数等硬性上限）。
>
> **本系列**：[01 版本、架构与 KRaft 部署](/posts/kafka-01-deploy/) · [02 安全、监控与日常运维](/posts/kafka-02-ops/) · [03 升级、场景与规模化](/posts/kafka-03-scale/) · [04 故障排查实战](/posts/kafka-04-troubleshooting/)

## 1. 安全

### 1.1 官方支持的四类安全措施

1. **认证**：SSL 或 SASL。SASL 机制：GSSAPI/Kerberos（0.9+）、PLAIN（0.10.0+）、SCRAM-SHA-256/512（0.10.2+）、OAUTHBEARER（2.0+）。
2. **加密**：SSL（broker↔client、broker↔broker、broker↔工具）。官方提示：启用 SSL 有性能损耗，幅度取决于 CPU 与 JVM 实现。
3. **授权**：读写操作 ACL，可插拔，支持对接外部授权服务。
4. 安全是可选的：允许非安全集群，也允许认证/非认证、加密/非加密客户端混用。

### 1.2 Listener 模型（KRaft 下尤其重要）

- 每个 listener 格式 `{LISTENER_NAME}://{hostname}:{port}`，协议由 `listener.security.protocol.map` 映射（可选 `PLAINTEXT` / `SSL` / `SASL_PLAINTEXT` / `SASL_SSL`）。
- 官方建议**给 listener 起显式语义名**（如 `CLIENT`、`BROKER`、`CONTROLLER`）而不是直接用协议名。
- `inter.broker.listener.name` 专用于 broker 间（副本复制）；**`controller.listener.names` 必须与它不同**。
- **纯 broker 节点也必须配置控制器监听器的安全属性**（它要连 quorum），只是不把 CONTROLLER 放进自己的 `listeners`：

```properties
process.roles=broker
listeners=BROKER://localhost:9092
inter.broker.listener.name=BROKER
controller.quorum.bootstrap.servers=localhost:9093
controller.listener.names=CONTROLLER
listener.security.protocol.map=BROKER:SASL_SSL,CONTROLLER:SASL_SSL
```

- combined 节点则要把 CONTROLLER 也写进 `listeners`。
- `controller.quorum.bootstrap.servers` 里的 host:port **必须能路由到已暴露的控制器监听器**。
- 控制器可配多个 listener（`controller.listener.names` 列表），**出站请求用第一个**；这给了"两次滚动切换控制器端口/协议"的迁移路径。

### 1.3 SSL/TLS

- 密钥库：官方流程用 `keytool` 生成，**统一显式指定 PKCS12**（`jks` 已弃用；PKCS12 是 Java 9+ 默认）。4.4 起 PEM 证书用的内存 keystore 类型改为 `KeyStore.getDefaultType()`（原先硬编码 PKCS12）。
- 证书要带 **SAN**（`-ext SAN=DNS:{FQDN},IP:{IP}`）；CN 方式自 2000 年起已弃用。SAN 还能让 CN 留作授权用途的有意义名字。
- **主机名校验自 2.0 起默认开启**（`ssl.endpoint.identification.algorithm` 默认 `https`）。官方原话：除了"先跑起来回头再修"没有正当理由关掉它，而事后补救难得多——**一开始就做对**。
- 关键默认值：`ssl.protocol=TLSv1.3`、`ssl.client.auth=none`（双向认证要设 `required`/`requested`）、`ssl.keystore.type=JKS`、`ssl.principal.mapping.rules=DEFAULT`（X.500 DN → 短名映射，支持 `/L`、`/U` 大小写）。
- 自建 CA 时注意：OpenSSL `x509` 模块不会把 CSR 的扩展字段（SAN）拷进最终证书，官方流程改用 `ca` 模块 + `copy_extensions = copy`。

### 1.4 SASL

- `sasl.enabled.mechanisms` 默认 **GSSAPI**；控制器通信机制由 `sasl.mechanism.controller.protocol` 控制（默认 GSSAPI，read-only）。
- JAAS 三种配置方式，**优先级从高到低**：
  1. broker 配置 `listener.name.{listenerName}.{saslMechanism}.sasl.jaas.config`（推荐，可按监听器+机制分别配）
  2. 静态 JAAS 文件的 `{listenerName}.KafkaServer` 段
  3. 静态 JAAS 文件的 `KafkaServer` 段
- SCRAM 示例：

```properties
listener.name.sasl_ssl.scram-sha-256.sasl.jaas.config=org.apache.kafka.common.security.scram.ScramLoginModule required \
    username="admin" \
    password="admin-secret";
```

- **OAUTHBEARER 生产要求**：默认实现产生/校验的是 **Unsecured JWT，仅适合非生产**；生产必须配 TLS + 校验器：

```properties
sasl.enabled.mechanisms=OAUTHBEARER
listener.name.<listener>.oauthbearer.sasl.server.callback.handler.class=org.apache.kafka.common.security.oauthbearer.OAuthBearerValidatorCallbackHandler
listener.name.<listener>.oauthbearer.sasl.oauthbearer.jwks.endpoint.url=https://example.com/oauth2/v1/keys
listener.name.<listener>.oauthbearer.sasl.oauthbearer.expected.audience=my-kafka-cluster
listener.name.<listener>.oauthbearer.sasl.oauthbearer.expected.issuer=https://example.com
```

  **4.4 起**：设了 `jwks.endpoint.url` 却没设 `expected.audience`/`expected.issuer` → broker 启动失败。`sasl.oauthbearer.allow.unverified.audience/issuer=true` 可绕过但不安全、强烈不建议。内置 JWT retriever：`ClientCredentialsJwtRetriever`（client_credentials）、`JwtBearerJwtRetriever`（jwt-bearer）。

### 1.5 授权（ACL）

- KRaft 集群在**所有节点**（broker、controller、combined）配置：

```properties
authorizer.class.name=org.apache.kafka.metadata.authorizer.StandardAuthorizer
```

  官方默认实现把 ACL 存在**集群元数据（KRaft 元数据日志）**里。
- **默认行为：资源没有任何匹配 ACL 时拒绝访问，只有 super user 能访问**。
  - 开发/灰度可设 `allow.everyone.if.no.acl.found=true`（无 ACL 时全放行；有 ACL 时照常执行 ACL）。官方提醒生产保持默认 false。
  - super user：`super.users=User:Bob;User:Alice`（**分号分隔**，因为 SSL 用户名可能含逗号；`User` 大小写敏感）。
- **KRaft principal 转发**：CreateTopics 等管理请求先到 broker，broker 用 **Envelope 请求**（打包原始请求 + 客户端 principal）经 `controller.listener.names` 的第一个监听器转发给 active controller；控制器先用 broker principal 授权 Envelope，再用被转发的 principal 授权内部请求。→ 自定义 principal 必须实现 `KafkaPrincipalSerde`。
- `early.start.listeners`：允许指定监听器在 authorizer 初始化完成前先启动（例如授权器自身依赖的监听器）。
- 常用 ACL 命令：

```bash
# 加：允许 Bob/Alice 从指定 IP 读写 topic
bin/kafka-acls.sh --bootstrap-server localhost:9092 --add \
  --allow-principal User:Bob --allow-principal User:Alice \
  --allow-host 198.51.100.0 --allow-host 198.51.100.1 \
  --operation Read --operation Write --topic Test-topic

# 前缀模式（多租户核心手段）：Jane 可向所有 Test- 开头的 topic 生产
bin/kafka-acls.sh --bootstrap-server localhost:9092 --add \
  --allow-principal User:Jane --producer --topic Test- --resource-pattern-type prefixed

# 便捷写法：--producer / --consumer（consumer 必须同时指定 --group）
bin/kafka-acls.sh --bootstrap-server localhost:9092 --add --allow-principal User:Bob --producer --topic Test-topic
bin/kafka-acls.sh --bootstrap-server localhost:9092 --add --allow-principal User:Bob --consumer --topic Test-topic --group Group-1

# 删：--add 换 --remove，其余参数一致
# 注意：--allow-host/--deny-host 只支持 IP，不支持主机名；--resource-pattern-type 默认 literal
```

### 1.6 JMX 安全

- **远程 JMX 默认关闭**。开启方式：CLI 启动的进程设环境变量 `JMX_PORT`，或用 Java 系统属性编程开启。
- **JMX 认证默认关闭**：生产开启远程 JMX 必须同时配安全（通过 `KAFKA_JMX_OPTS` 覆盖），否则任何人都能监控/控制 broker 乃至所在主机。

### 1.7 运行中集群引入安全

官方有专门章节（Incorporating Security Features in a Running Cluster）：**分两次滚动**——先滚动加上安全监听器（新旧并存），再滚动把 `inter.broker.listener.name` / 客户端切到新监听器，最后移除旧监听器。避免一次性切换导致集群中断。

---

## 2. 监控与告警

### 2.1 基础

- 服务端用 **Yammer Metrics**，Java 客户端用 **Kafka Metrics**，都通过 **JMX** 暴露，可插拔 stats reporter 对接监控系统。
- 所有 rate 类指标都有 `-total` 后缀的累计版本（如 `records-consumed-rate` ↔ `records-consumed-total`）。
- 最快查看方式：`jconsole` 连上进程浏览 MBean。
- 4.4 弃用/迁移：`kafka.coordinator.group:type=GroupMetadataManager,name=NumGroups/NumOffsets` → `kafka.server:type=group-coordinator-metrics,name=group-count/offset-count`（5.0 移除旧指标）。
- 4.4 新增：`linux-disk-rchar/wchar/syscr/syscw/cancelled-write-bytes`（配合原有 read/write-bytes 共 7 项），可算 page cache 命中率、写放大、低效 syscall、compaction I/O。

### 2.2 官方"我们画图并告警"的核心指标

**副本与分区健康（最高优先级）**

| 指标（MBean） | 正常值 |
|---|---|
| `kafka.server:type=ReplicaManager,name=UnderReplicatedPartitions` | **0**（\|ISR\| < \|所有副本\| 的分区数） |
| `kafka.server:type=ReplicaManager,name=UnderMinIsrPartitionCount` | **0**（\|ISR\| < min.insync.replicas） |
| `kafka.server:type=ReplicaManager,name=AtMinIsrPartitionCount` | **0**（\|ISR\| = min.insync.replicas） |
| `kafka.server:type=ReplicaManager,name=OfflineReplicaCount` | **0** |
| `kafka.server:type=ReplicaManager,name=IsrShrinksPerSec` / `IsrExpandsPerSec` | 稳态 **0**（broker 宕机会先 shrink，恢复追平后 expand） |
| `kafka.server:type=ReplicaManager,name=FailedIsrUpdatesPerSec` | **0** |
| `kafka.server:type=ReplicaManager,name=PartitionCount` / `LeaderCount` | 各 broker 间**大致均衡** |
| `kafka.server:type=ReplicaManager,name=ReassigningPartitions` | 迁移中的 leader 分区数 |
| `kafka.log:type=LogManager,name=OfflineLogDirectoryCount` | **0** |
| `kafka.log:type=LogManager,name=LogDirectoryOffline` | 0=在线，1=离线 |

**控制器**

| 指标 | 正常值 |
|---|---|
| `kafka.controller:type=KafkaController,name=ActiveControllerCount` | **全集群恰好一个 broker 为 1** |
| `kafka.controller:type=ControllerStats,name=UncleanLeaderElectionsPerSec` | **0** |
| `kafka.controller:type=ControllerStats,name=ElectionFromEligibleLeaderReplicasPerSec` | **0**（ELR 兜底选举频率） |
| `kafka.controller:type=ControllerStats,name=LeaderElectionRateAndTimeMs` | 有 broker 故障时非零 |
| `kafka.controller:type=ControllerChannelManager,name=RequestRateAndQueueTimeMs,brokerId=(\d+)` | 控制器→该 broker 的请求速率与排队时间 |

**吞吐与请求**

| 指标 | 说明 |
|---|---|
| `BrokerTopicMetrics,name=MessagesInPerSec[,topic=]` | 消息入速率（省略 topic 为全局） |
| `BrokerTopicMetrics,name=BytesInPerSec` / `BytesOutPerSec` | 客户端方向进/出字节率 |
| `BrokerTopicMetrics,name=ReplicationBytesInPerSec` / `ReplicationBytesOutPerSec` | broker 间复制流量 |
| `BrokerTopicMetrics,name=ReassignmentBytesInPerSec` / `ReassignmentBytesOutPerSec` | 0；分区迁移进行时非零（看迁移进度） |
| `BrokerTopicMetrics,name=BytesRejectedPerSec` | 批大小超过 `max.message.bytes` 被拒 |
| `BrokerTopicMetrics,name=Failed{Produce,Fetch}RequestsPerSec` | 失败请求率 |
| `kafka.network:type=RequestMetrics,name=ErrorsPerSec,request=,error=` | 按请求类型+错误码统计（`error=NONE` 是成功） |
| `kafka.network:type=RequestChannel,name=RequestQueueSize` | 请求队列长度 |
| `RequestMetrics,name=TotalTimeMs,request={Produce\|FetchConsumer\|FetchFollower}` | 总耗时，可拆 Queue/Local/Remote/ResponseSend |
| `RequestMetrics,name=RequestQueueTimeMs` / `LocalTimeMs` / `RemoteTimeMs` / `ResponseQueueTimeMs` / `ResponseSendTimeMs` | 分段耗时；`RemoteTimeMs` 在 acks=-1 的 produce 上非零 |
| `RequestMetrics,name=MessageConversionsTimeMs` / `TemporaryMemoryBytes` | 消息格式转换耗时/临时内存（版本不匹配才有） |

**资源余量（容量告警）**

| 指标 | 正常值 |
|---|---|
| `kafka.network:type=SocketServer,name=NetworkProcessorAvgIdlePercent` | 0~1，**理想 > 0.3** |
| `kafka.server:type=KafkaRequestHandlerPool,name=RequestHandlerAvgIdlePercent` | 0~1，**理想 > 0.3** |
| `kafka.log:type=LogFlushStats,name=LogFlushRateAndTimeMs` | 刷盘速率与耗时 |
| `kafka.server:type=DelayedOperationPurgatory,name=PurgatorySize,delayedOperation=Produce` | 用 acks=-1 时非零 |
| `...delayedOperation=Fetch` | 取决于消费者 `fetch.wait.max.ms` |

**延迟（Lag）**

| 指标 | 说明 |
|---|---|
| `kafka.server:type=ReplicaFetcherManager,name=MaxLag,clientId=Replica` | follower 与 leader 的最大消息差；应与 produce 最大批大小成比例 |
| `kafka.server:type=FetcherLagMetrics,name=ConsumerLag,clientId=,topic=,partition=` | 每 follower 副本的 lag；**迁移限速时用它判断复制是否在推进** |
| `kafka.consumer:type=consumer-fetch-manager-metrics,client-id=` 的 `records-lag-max` | 消费延迟（**客户端上报，不是 broker**） |

**配额**

| 指标 | 说明 |
|---|---|
| `kafka.server:type={Produce\|Fetch},user=,client-id=` | `throttle-time`（理想 0）、`byte-rate` |
| `kafka.server:type=Request,user=,client-id=` | `throttle-time`（理想 0）、`request-time`（占网络+I/O 线程时间百分比） |
| `kafka.server:type=Request` 的 `exempt-throttle-time` | 豁免限流的请求占比 |

**日志/容量**

| 指标 | 说明 |
|---|---|
| `kafka.log:type=Log,name=Size,topic=,partition=` | 分区磁盘占用（多租户计量用） |
| `kafka.log:type=Log,name=RetentionSizeInPercent,topic=,partition=` | 占 `retention.bytes` 百分比（分层存储 topic 返回 0，可能 >100%） |
| `kafka.log:type=Log,name=NumLogSegments` / `LogStartOffset` / `LogEndOffset` | 段数、首末 offset |
| `kafka.log:type=LogManager,name=remainingLogsToRecover` / `remainingSegmentsToRecover` | 启动恢复进度 |
| `kafka.server:type=ReplicaManager,name=ProducerIdCount` | 事务/幂等生产者 ID 数 |

**协调器**

- `kafka.server:type=group-coordinator-metrics,name=partition-load-time-{max,avg}`：近 30 秒加载 offset/组元数据耗时。
- `kafka.server:type=transaction-coordinator-metrics,name=partition-load-time-{max,avg}`：事务元数据加载耗时。
- `kafka.server:type=AddPartitionsToTxnManager,name=VerificationFailureRate`（稳态 0，滚动/迁移事务分区时会有瞬时错误）、`VerificationTimeMs`。
- 认证相关：`kafka.network:type=SocketServer,name=ExpiredConnectionsKilledCount`（开启 re-authentication 时理想 0，非 0 说明还有 pre-2.2 客户端）。

### 2.3 KRaft 元数据面监控（新增运维面）

```bash
# quorum 概况：LeaderId/LeaderEpoch/HighWatermark/MaxFollowerLag/CurrentVoters/CurrentObservers
bin/kafka-metadata-quorum.sh --bootstrap-server localhost:9092 describe --status

# 每个控制器/observer 的复制状态：LogEndOffset、Lag、LastFetchTimestamp、LastCaughtUpTimestamp
bin/kafka-metadata-quorum.sh --bootstrap-server localhost:9092 describe --replication
```

关注点：多数派 `Lag` 要小、`LastFetchTimestamp` 与 `LastCaughtUpTimestamp` 要接近；控制器盘更换/新增控制器时必须先看这个（见本篇 3.8 节）。

### 2.4 从 ZK 迁移后失效的指标（看板要改）

KRaft 下已移除的指标包括（节选）：`ControlPlaneNetworkProcessorAvgIdlePercent`、`ControlPlaneExpiredConnectionsKilledCount`、`kafka.controller:type=ControllerStats` 下的一大批（`LeaderElectionRateAndTimeMs` 等保留，`AutoLeaderBalanceRateAndTimeMs`、`ControlledShutdownRateAndTimeMs`、`IsrChangeRateAndTimeMs`、`TopicDeletionRateAndTimeMs` 等移除）、`kafka.controller:type=KafkaController,name={ActiveBrokerCount,ActiveControllerCount,ControllerState,FencedBrokerCount,GlobalPartitionCount,GlobalTopicCount,OfflinePartitionsCount,PreferredReplicaImbalanceCount,ZkMigrationState,...}`、所有 `kafka.server:type=ZooKeeper*` / `SessionExpireListener` 指标。
替代：网络处理器与过期连接改用 `NetworkProcessorAvgIdlePercent`、`ExpiredConnectionsKilledCount`。

---

## 3. 日常运维操作

### 3.1 工具地图（bin/ 下，无参运行即打印用法）

| 工具 | 用途 |
|---|---|
| `kafka-topics.sh` | topic 增删改查、分区调整 |
| `kafka-configs.sh` | 动态配置（broker/topic/user/client/group）、日志级别、配额、cordon |
| `kafka-consumer-groups.sh` / `kafka-share-groups.sh` / `kafka-streams-groups.sh` / `kafka-groups.sh` | 各类消费组管理（`kafka-groups.sh --list` 列全部类型） |
| `kafka-reassign-partitions.sh` | 分区重分配（generate/execute/verify）+ 限速 |
| `kafka-leader-election.sh` | 手动 preferred/unclean leader 选举 |
| `kafka-metadata-quorum.sh` | KRaft quorum 状态、控制器增删 |
| `kafka-features.sh` | 特性版本查看/升级（`metadata.version`、`kraft.version`、`share.version` 等） |
| `kafka-cluster.sh` | 集群级操作：`unregister`（broker）、`unregister-controller`（4.4）、`api-versions`（4.4） |
| `kafka-storage.sh` | `random-uuid` / `format`（`--standalone`、`--initial-controllers`、`--no-initial-controllers`、`--ignore-formatted`） |
| `kafka-dump-log.sh` | 解码日志段与元数据快照（`--cluster-metadata-decoder`） |
| `kafka-metadata-shell.sh` | 交互式查看元数据快照（`ls /`、`cat /topics/foo/0/data`） |
| `kafka-acls.sh` | ACL 管理 |
| `kafka-console-producer.sh` / `-consumer.sh` / `kafka-share-consumer.sh` | 命令行收发 |
| `kafka-producer-perf-test.sh` / `kafka-consumer-perf-test.sh` | 压测（4.4 新增 `--record-key-range`、`--key-distribution range\|random`、`--random-seed`） |
| `kafka-server-start.sh` / `-stop.sh` | 启停 |

> 4.2 起 CLI 参数统一化（KIP-1147，旧参数 5.0 移除）：配置文件一律 `--command-config`（原 `--consumer.config`、`--producer.config`、`--config`、`--admin.config`、`--config-file` 等），命令行属性一律 `--command-property`（原 `--consumer-property`、`--producer-property`、`--property`），压测消息数 `--num-records`（原 `--messages`）。

### 3.2 Topic 管理

```bash
# 创建（官方建议 RF=2 或 3，可透明重启机器而不中断消费）
bin/kafka-topics.sh --bootstrap-server localhost:9092 --create --topic my_topic \
  --partitions 20 --replication-factor 3 --config x=y

# 查看
bin/kafka-topics.sh --bootstrap-server localhost:9092 --describe --topic my_topic

# 加分区 / 改配置 / 删 topic
bin/kafka-topics.sh --bootstrap-server localhost:9092 --alter --topic my_topic --partitions 40
bin/kafka-configs.sh --bootstrap-server localhost:9092 --entity-type topics --entity-name my_topic --alter --add-config x=y
bin/kafka-configs.sh --bootstrap-server localhost:9092 --entity-type topics --entity-name my_topic --alter --delete-config x
bin/kafka-topics.sh --bootstrap-server localhost:9092 --delete --topic my_topic
```

规划要点（官方）：

- **RF=3 → 最多坏 2 台仍可读写**；分区数决定单 topic 最多被多少台 broker 承载，也决定**消费者最大并行度**。
- 每个分区必须完整落在一台 broker 上；分区目录名 = `topic名-分区号`，因此 **topic 名 ≤ 249 字符**（官方假设分区数不超过 10 万，留 5 位数字 + 连字符）。
- **不支持减少分区数**。

**扩分区的四个副作用（官方专门警告）**：

1. **key 分布变化**：`hash(key) % 分区数` 变了，同 key 消息可能落到不同分区 → 影响该 key 的顺序性；Kafka **不会**自动重分布已有数据。
2. **`auto.offset.reset=latest` 可能丢数据**：新分区在消费者发现之前写入的消息会被跳过。官方建议改用 **`auto.offset.reset=by_duration:<duration>`**：
   - KIP-848 consumer 协议：`PT5S`（略大于服务端 `group.consumer.heartbeat.interval.ms`，默认 5000ms）
   - classic 协议：`PT6M`（略大于客户端 `metadata.max.age.ms`，默认 300000ms）
   - 代价：无已提交 offset 时会回放 `<duration>` 时长的数据，所以 duration 取"够覆盖发现延迟"的最小值。
   - **前提：客户端与 broker 时钟要同步**（by_duration 用客户端墙钟算目标时间戳，与 broker 端消息时间戳比较；客户端快了会跳过记录，慢了会多回放）。
3. **元数据传播延迟**：新分区不会立刻对生产者/消费者可见（受 `metadata.max.age.ms` 影响），期间消息分布不均、出现 lag。
4. **内部 topic 严禁手动扩分区**：`__consumer_offsets`、`__transaction_state`、`__share_group_state`、`__cluster_metadata` —— 会破坏协调器映射逻辑、造成状态不一致甚至数据损坏。

### 3.3 优雅停机与 leader 均衡

- **优雅停机**（`controlled.shutdown.enable=true`，默认开）做两件事：① 刷日志到盘，重启免去日志恢复（校验尾部消息 CRC）；② 关停前把 leader 迁到其他副本，使每分区不可用时间缩到几毫秒。
  - 成功前提：该 broker 上所有分区都有副本（RF>1）且至少一个副本存活。硬 kill 不会触发。
- **preferred replica / leader 均衡**：副本列表 `[1,5,9]` 中 1 是 preferred leader。默认 `auto.leader.rebalance.enable=true` 自动恢复；关掉后可手动：

```bash
bin/kafka-leader-election.sh --bootstrap-server localhost:9092 --election-type preferred --all-topic-partitions
```

- **机架感知**：`broker.rack=my-rack-id`（可表示机架或 EC2 AZ）。建 topic/改分区/重分配时会尽量让副本跨 `min(#racks, RF)` 个机架，且保证每 broker leader 数恒定。**各机架 broker 数量要相等**，否则 broker 少的机架会承担更多副本（存储与复制开销更大）。

### 3.4 消费组运维

```bash
# 位置与 lag
bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 --describe --group my-group
# 成员 / 成员+分配明细 / 组状态
bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 --describe --group my-group --members [--verbose]
bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 --describe --group my-group --state
# 删除（仅无活跃成员时可删；也可等 offset 过期自动删）
bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 --delete --group my-group --group my-other-group
```

- 注意：consumer 协议（KIP-848）的组，AdminClient 需要对组订阅的**所有 topic 有 DESCRIBE 权限**；classic 协议不需要。
- **重置 offset**（一次只能一个组；必须先停掉消费实例；需指定 `--all-topics` 或 `--topic`，`--from-file` 场景除外）：
  - 执行模式：`--dry-run`（默认）/ `--execute` / `--export`（导出 CSV）
  - 目标场景：`--to-datetime <YYYY-MM-DDThh:mm:ss.sss>`、`--to-earliest`、`--to-latest`、`--shift-by <±n>`、`--from-file`、`--to-current`、`--by-duration <PnDTnHnMnS>`、`--to-offset`
  - 越界 offset 会被夹到可用范围末端。

### 3.5 扩容与数据迁移

新 broker 起来后**不会自动分到数据**，必须主动迁移：

```bash
# 1) 列出要迁走的 topic
cat > topics-to-move.json <<'JSON'
{"topics":[{"topic":"foo1"},{"topic":"foo2"}],"version":1}
JSON

# 2) 生成候选方案（--generate 只打印，不执行；务必保存"Current"输出用于回滚）
bin/kafka-reassign-partitions.sh --bootstrap-server localhost:9092 \
  --topics-to-move-json-file topics-to-move.json --broker-list "5,6" --generate

# 3) 执行（把 Proposed 部分存成 json）
bin/kafka-reassign-partitions.sh --bootstrap-server localhost:9092 \
  --reassignment-json-file expand-cluster-reassignment.json --execute

# 4) 校验（同一个 json 文件）
bin/kafka-reassign-partitions.sh --bootstrap-server localhost:9092 \
  --reassignment-json-file expand-cluster-reassignment.json --verify
```

- 三种互斥模式：`--generate`（给 topic 列表 + broker 列表生成方案）、`--execute`（按方案执行，可手写 json 跳过 generate）、`--verify`（查进度：completed / in progress / failed）。
- 工具**不会**自动分析数据分布做全局均衡，方案要人来定。
- 也可以只搬某些分区（手写 custom json），或**提高 RF**（json 里直接写更多副本）：

```bash
cat > increase-replication-factor.json <<'JSON'
{"version":1,"partitions":[{"topic":"foo","partition":0,"replicas":[5,6,7]}]}
JSON
bin/kafka-reassign-partitions.sh --bootstrap-server localhost:9092 \
  --reassignment-json-file increase-replication-factor.json --execute
```

**迁移限速（throttle）**

```bash
# 跨 broker 限 50MB/s，同 broker 跨磁盘限 100MB/s
bin/kafka-reassign-partitions.sh --bootstrap-server localhost:9092 --execute \
  --reassignment-json-file bigger-cluster.json --throttle 50000000 --replica-alter-log-dirs-throttle 100000000

# 迁移中途提速：加 --additional 重跑 execute
bin/kafka-reassign-partitions.sh --bootstrap-server localhost:9092 --additional --execute \
  --reassignment-json-file bigger-cluster.json --throttle 700000000

# 完成后必须跑 --verify：它会顺带清除 throttle
bin/kafka-reassign-partitions.sh --bootstrap-server localhost:9092 --verify \
  --reassignment-json-file bigger-cluster.json
```

- 工具会自动设置 5 个配置：broker 级 `leader.replication.throttled.rate`、`follower.replication.throttled.rate`、`replica.alter.log.dirs.io.max.bytes.per.second`；topic 级 `leader.replication.throttled.replicas`、`follower.replication.throttled.replicas`。
- 默认把 leader 侧限速加在迁移前已存在的所有副本上，follower 侧限速只加在迁移目标上。
- **官方两条安全提示**：
  1. **及时清除 throttle**（迁移完就跑 `--verify`），否则正常复制流量会被限速。
  2. **确保有进展**：若 `max(BytesInPerSec) > throttle`，复制可能完全不推进。用 `kafka.server:type=FetcherLagMetrics,name=ConsumerLag,...` 观察 lag 是否持续下降，不降就提速。

### 3.6 Share Groups（4.2+ 队列语义）与 DLQ（4.4）

```bash
bin/kafka-share-groups.sh --bootstrap-server localhost:9092 --list
bin/kafka-share-groups.sh --bootstrap-server localhost:9092 --describe --group my-share-group [--members|--state]
bin/kafka-share-groups.sh --bootstrap-server localhost:9092 --reset-offsets --group my-share-group --topic topic1 --to-latest --execute
bin/kafka-share-groups.sh --bootstrap-server localhost:9092 --delete-offsets --group my-share-group --topic topic1
# 从 consumer group 的已提交 offset 初始化 share group（4.4，KIP-1323）
bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 --reset-offsets --group my-group --all-topics --to-current --dry-run --export > FILE.CSV
bin/kafka-share-groups.sh --bootstrap-server localhost:9092 --reset-offsets --group my-share-group --from-file FILE.CSV --execute
```

- share group 的 `--describe` 显示 `START-OFFSET`（在投递评估中的最早 offset）与 `LAG`；多个成员可**共享同一分区**。
- 内部 topic `__share_group_state` 首次使用 share group 时自动创建，**默认 RF=3 / minISR=2**；broker 少于 3 台时须先把 `share.coordinator.state.topic.replication.factor` 与 `share.coordinator.state.topic.min.isr` 设为 1。
- **DLQ（4.4，需 `share.version` ≥ 2）**：超过最大投递次数被 release 或被 reject 的记录进 DLQ。

```bash
bin/kafka-features.sh --bootstrap-server localhost:9092 describe | grep share.version   # 确认 FinalizedVersionLevel ≥ 2
# 给 share group 指定 DLQ topic
bin/kafka-configs.sh --bootstrap-server localhost:9092 --alter --add-config "errors.deadletterqueue.topic.name=dlq.gs1dlqtopic" --entity-type groups --entity-name my-share-group
# 允许自动创建 DLQ topic（默认关）
bin/kafka-configs.sh --bootstrap-server localhost:9092 --alter --add-config "errors.deadletterqueue.auto.create.topics.enable=true" --entity-type brokers --entity-default
# 用自己的 topic 当 DLQ：建好后必须打这个标记
bin/kafka-configs.sh --bootstrap-server localhost:9092 --alter --add-config "errors.deadletterqueue.group.enable=true" --entity-type topics --entity-name dlq.gs1dlqtopic
# 改前缀（默认 dlq.）
bin/kafka-configs.sh --bootstrap-server localhost:9092 --alter --add-config "errors.deadletterqueue.topic.name.prefix=com.mycompany.dlq." --entity-type brokers --entity-default
# 默认 DLQ 只带源记录元数据（group/topic/partition/offset/delivery count）；要连 key/value 一起拷：
bin/kafka-configs.sh --bootstrap-server localhost:9092 --alter --add-config "errors.deadletterqueue.copy.record.enable=true" --entity-type groups --entity-name my-share-group
```

### 3.7 缩容：下线 broker / 下线日志目录（4.3+ cordon 机制）

**下线 broker**

```bash
# 1) 标记 cordon（"*" 表示该 broker 全部日志目录）
bin/kafka-configs.sh --bootstrap-server localhost:9092 --alter \
  --add-config cordoned.log.dirs="*" --entity-type brokers --entity-name 1

# 2) 自制重分配方案，把该 broker 上所有分区副本迁走（工具暂不能自动生成下线方案），执行并 --verify

# 3) 停机后注销
bin/kafka-cluster.sh unregister --bootstrap-server localhost:9092 --id 1
```

**下线单个日志目录**

```bash
bin/kafka-configs.sh --bootstrap-server localhost:9092 --alter \
  --add-config cordoned.log.dirs=/data/dir1 --entity-type brokers --entity-name 1
# 迁移该目录上的分区 → 停 broker → 因为 broker 已离线，用 --bootstrap-controller 解除 cordon：
bin/kafka-configs.sh --bootstrap-controller localhost:9093 --alter \
  --delete-config cordoned.log.dirs --entity-type brokers --entity-name 1
# 改配置 log.dirs=/data/dir1,/data/dir2 → /data/dir2，然后重启 broker
```

### 3.8 KRaft 控制器运维

**新增控制器（动态 quorum）**

```bash
# 1) 用 --no-initial-controllers 格式化并启动新控制器
# 2) 观察复制追平
bin/kafka-metadata-quorum.sh --bootstrap-server localhost:9092 describe --replication
# 3) 追平后加入 quorum（--command-config 指向"待加入控制器"的配置文件，
#    其中 controller.quorum.bootstrap.servers 至少要含一个现有 quorum 成员；
#    Admin Client 需要的认证配置也写在这个文件里）
bin/kafka-metadata-quorum.sh --command-config config/controller.properties --bootstrap-server localhost:9092 add-controller
# 或直连控制器：--bootstrap-controller localhost:9093
```

**移除控制器**（先移出 quorum 再停机）

```bash
bin/kafka-metadata-quorum.sh --bootstrap-server localhost:9092 remove-controller \
  --controller-id <id> --controller-directory-id <directory-id>
# 移出 voter set 后还要从集群元数据注销（运行中的控制器会自己重新注册，所以必须先移除并停机）
bin/kafka-metadata-quorum.sh --bootstrap-server localhost:9092 remove-controller \
  --controller-id <id> --controller-directory-id <directory-id> --unregister     # 4.4
bin/kafka-cluster.sh unregister-controller --bootstrap-server localhost:9092 --id <id>   # 4.4，KIP-1312
```

**控制器磁盘损坏/换盘流程（官方明确步骤，顺序错了会丢已提交元数据）**

```bash
# 1) 先确认"多数派控制器已拥有全部已提交数据"，再格式化新盘/新节点
bin/kafka-metadata-quorum.sh --bootstrap-server localhost:9092 describe --replication
#    判据：多数派 Lag 足够小（leader end offset 不再增长时等多数派 Lag=0；
#          否则取最新 leader end offset，等所有副本追上）；
#          多数派的 LastFetchTimestamp 与 LastCaughtUpTimestamp 要接近
# 2) 格式化元数据日志目录
bin/kafka-storage.sh format --cluster-id uuid --config config/server.properties
#    若报 "Log directory ... is already formatted"（combined 模式下只丢了元数据目录）：
#    仅此情况可加 --ignore-formatted
# 3) 启动控制器
bin/kafka-server-start.sh config/server.properties
```

**调试工具**

```bash
bin/kafka-metadata-quorum.sh --bootstrap-server localhost:9092 describe --status
bin/kafka-dump-log.sh --cluster-metadata-decoder --files metadata_log_dir/__cluster_metadata-0/00000000000000000000.log
bin/kafka-dump-log.sh --cluster-metadata-decoder --files metadata_log_dir/__cluster_metadata-0/00000000000000000100-0000000001.checkpoint
bin/kafka-metadata-shell.sh --snapshot metadata_log_dir/__cluster_metadata-0/00000000000000007228-0000000001.checkpoint
#  shell 内：ls /  → brokers local metadataQuorum topicIds topics；cat /topics/foo/0/data 看分区状态
#  注意：00000000000000000000-0000000000.checkpoint 不含集群元数据，要用有效快照文件
```

### 3.9 配额（Quota）

```bash
# (user, client-id) 组合
bin/kafka-configs.sh --bootstrap-server localhost:9092 --alter \
  --add-config 'producer_byte_rate=1024,consumer_byte_rate=2048,request_percentage=200' \
  --entity-type users --entity-name user1 --entity-type clients --entity-name clientA
# 仅 user / 仅 client-id：只写一组 --entity-type/--entity-name
# 默认配额：用 --entity-default 替换 --entity-name
# 查看
bin/kafka-configs.sh --bootstrap-server localhost:9092 --describe --entity-type users --entity-name user1 --entity-type clients --entity-name clientA
```

- 默认客户端配额无限。三类客户端配额：`producer_byte_rate`、`consumer_byte_rate`、`request_percentage`（限制 broker 在该用户请求处理路径上花的时间占比，超限即限流）；另有 topic 操作类配额 `controller_mutation_rate`（KIP-599，防建/删/改 topic 打爆控制器）。
- 官方经验：多租户环境下 **request rate 配额往往比带宽配额更有效**，因为过量 CPU 消耗会直接压低 broker 可用带宽。
- 服务端配额：`max.connections`、`max.connections.per.ip`、`max.connection.creation.rate`（均可加 `listener.name.` 前缀按监听器细分）。

### 3.10 动态配置与日志级别

```bash
# 改单 broker 的 IO 线程数
bin/kafka-configs.sh --bootstrap-server localhost:9092 --entity-type brokers --entity-name 1 \
  --alter --add-config num.io.threads=5
# 集群级默认（对所有 broker 和控制器生效）
bin/kafka-configs.sh --bootstrap-server localhost:9092 --entity-type brokers --entity-default \
  --alter --add-config max.connections=10000
# 动态日志级别（broker）
bin/kafka-configs.sh --bootstrap-server localhost:9092 --entity-type broker-loggers --entity-name 1 \
  --alter --add-config org.apache.kafka.raft.KafkaNetworkChannel=TRACE
# 动态日志级别（控制器：必须用 --bootstrap-controller，entity-type 仍写 broker-loggers）
bin/kafka-configs.sh --bootstrap-controller localhost:9093 --entity-type broker-loggers --entity-name 1 \
  --alter --add-config org.apache.kafka.raft.KafkaNetworkChannel=TRACE
```

- combined 节点只有一套日志级别（broker/controller 不分），用 `--bootstrap-server` 或 `--bootstrap-controller` 都行。
- 4.3 起 `kafka-configs.sh --alter --delete-config` 对不存在的 key 不再报错（变成 no-op），因此可以管理**离线 broker** 的配置。

---
