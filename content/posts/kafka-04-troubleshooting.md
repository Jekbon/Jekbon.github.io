---
title: "Kafka 4.4（04）：故障排查实战"
date: 2026-12-08T13:10:00+08:00
draft: false
description: "消费组 rebalance 风暴根因分类与治理、lag 逐列解读与五分流、offset 语义事故、acks/minISR/retries 组合矩阵、无序重复异常分流、ISR 收缩与 leader 均衡、KRaft 控制器故障、磁盘满应急、性能退化四层分流、四个实战案例。"
tags: ["Kafka", "故障排查", "KRaft", "消费组"]
series: "Kafka 4.4 运维"
---

> 整理自 Apache Kafka 官方文档（kafka.apache.org/documentation，4.4 版）与 02/03 篇已核实的指标/坑清单，整理日期 2026-12-08，版本基线 Kafka 4.4（KRaft）。CLI 全部用 4.4 统一风格（KIP-1147：`--command-config` / `--command-property`）。凡未逐一比对 4.4 官方文档的行为细节均标"需查证"。
>
> **本系列**：[01 版本、架构与 KRaft 部署](/posts/kafka-01-deploy/) · [02 安全、监控与日常运维](/posts/kafka-02-ops/) · [03 升级、场景与规模化](/posts/kafka-03-scale/) · **04 故障排查实战（本篇）**
>
> 03 篇 §6.2 的瓶颈矩阵回答"症状像什么"，本篇回答"确认是它之后怎么处置"。04 的定位与 Hadoop 系列 04 篇一致：生产报错进来，30 秒拿到全貌，30 分钟拿到根因。

---

## 1. 排查总纲：从告警到定因

五类故障的分流入口（第一动作 30 秒）：

| 告警/现象 | 第一动作 | 本篇章节 |
|---|---|---|
| 消费组停顿/rebalance | `kafka-consumer-groups --describe --group <g> --state` | §2 |
| lag 突增 | `--describe` 看 LAG 分布形态 | §3 |
| 上下游数据对不上 | 先确认是丢/重/乱序哪一种 | §4 §5 §6 |
| under-replicated / ISR 告警 | `kafka-topics --describe --under-replicated-partitions` | §7 |
| 建 topic/改配置失败 | `kafka-metadata-quorum describe --status` | §8 |
| 磁盘满 / LogDirOffline | `df` + `Log,name=Size` 逐分区 | §9 |
| 吞吐突然下降 | 四层分流（请求队列→线程→盘→NIC） | §10 |

```bash
# 排障起步三连（02 篇 §3.4 命令的排障语境）
bin/kafka-topics.sh --bootstrap-server localhost:9092 --describe --under-replicated-partitions
bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 --describe --all-groups --state
bin/kafka-metadata-quorum.sh --bootstrap-server localhost:9092 describe --status
```

## 2. 消费组 rebalance 风暴

### 2.1 根因分类（classic 协议）

| 根因 | 触发条件 | 日志特征 | 区分点 |
|---|---|---|---|
| session 超时 | `session.timeout.ms`（默认 45s，需查证）内无心跳 | broker 端 `Member ... has left group` / session expired | 心跳在独立线程，超时多是**网络/GC**，不是处理慢 |
| max.poll.interval 超时 | 两次 poll 间隔超 `max.poll.interval.ms`（默认 300s） | 客户端主动 `Leave group` + `consumer poll timeout has expired`——**自己踢自己** | 周期性：处理慢的成员固定退出又回来 |
| 成员变更 | K8s 滚动发布/HPA 扩缩 | `Adding new member` / `Member sending LeaveGroup` | 与发布窗口强相关 |
| 首次加入等待 | `group.initial.rebalance.delay.ms`（broker 端 3000ms） | 组创建初期一次性延迟 | 仅新组 |

**风暴放大机制**：classic 协议是 eager 式——任何成员变动先撤销全组全部分区再重分配。成员越多一轮 rebalance 越长；rebalance 期间有成员在 `max.poll.interval.ms` 内没等到分配结果再超时，**风暴自我维持**。

### 2.2 治理三件套

1. **消除处理超时**：`max.poll.interval.ms` 覆盖最长单批处理时间 + 余量；或调小 `max.poll.records`（默认 500）降单批耗时
2. **static membership（KIP-345）**：`group.instance.id` 每实例唯一（K8s 用 StatefulSet 序号），滚动重启时实例在 session 超时内回来复用原 assignment，**不触发 rebalance**。副作用：实例被替换（非重启）时旧成员要等 session 超时释放。⚠️ KIP-848 新协议下普通消费组是否支持 static membership 需查证（03 篇只记录了 Streams 组 4.4 起支持）
3. **cooperative-sticky（增量 rebalance）**：`partition.assignment.strategy=...CooperativeStickyAssignor`——只撤销真正要搬动的分区。从 range/roundrobin 切换需**两次滚动**（第一轮新旧并存有中间态）

根治：切 KIP-848 新协议（`group.protocol=consumer`，03 篇 §6.2-C 已记录启用方式与 4.4 限制：不支持自定义 assignor KAFKA-18327）。

## 3. 消费滞后（lag）排查

```bash
bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 --describe --group my-group
bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 --describe --group my-group --members --verbose
```

`--describe` 逐列判读：

| 列形态 | 判读 |
|---|---|
| `CURRENT-OFFSET` 为空 | 无已提交 offset（新组/过期被清）→ 行为由 `auto.offset.reset` 决定（§4） |
| `LOG-END-OFFSET` 不动而 LAG 涨 | 生产停了 lag 还涨 → offset 在回退（有人 reset/重复消费） |
| `LAG` 单分区恒高其余 0 | 分区倾斜（热点 key）或毒丸消息卡死——`--members --verbose` 看分区落在谁头上 |
| `LAG` 全分区同步涨 | 消费能力整体不足 → §3.1 五分流 |
| `CONSUMER-ID` 为 `-` | 分区无人认领（成员不够或 rebalance 中） |

### 3.1 lag 突增五分流

1. **生产激增**：对照 broker `BytesInPerSec` 突增时间点——对齐 = 容量问题（加成员/加分区，03 篇 §6.3）
2. **毒丸消息**：单分区 lag 只增不减 + 消费日志反复反序列化异常。处置：修复逻辑后 `--reset-offsets --shift-by +1` 跳过（**先停该组实例**，02 篇已记录）；Share Group 场景可用 DLQ（4.4）
3. **分区倾斜**：key 哈希不均。短期无解（不支持减分区、已有数据不重分布），根治靠改 key 设计
4. **成员减少**：`--members` 计数 vs 正常水位；K8s 查 HPA 缩容事件
5. **组反复 rebalance**：`--state` 停在 `PreparingRebalance` 不稳 → 回 §2

监控口径（02 篇已记录）：`records-lag-max` 是客户端上报指标，broker 看不到；**lag 告警以 `--describe` 的 LAG（broker 视角）为准**。

## 4. offset 语义事故

### 4.1 auto.offset.reset 误设

三个值：`earliest`（回最老）/ `latest`（跳末尾，默认）/ `none`（无 offset 直接抛异常）。

- **事故路径 1：offset 过期**——`offsets.retention.minutes` 默认 7 天（01 篇已记录），组无成员超期后 offset 被清；再上线时 `latest` 配置 = **静默跳过 7 天数据**
- **事故路径 2：扩分区窗口**（03 篇坑 19）——`latest` 会跳过新分区在消费者发现前的消息；官方建议 `by_duration`（客户端与 broker 时钟必须同步，02 篇已记录原因）

排查：`--describe` 看 CURRENT-OFFSET 是否为空 + `--reset-offsets --dry-run` 先看再 `--execute`。

### 4.2 手动 commit 的丢失/重复语义

| 配置 | 行为 | 事故 |
|---|---|---|
| `enable.auto.commit=true`（默认，5s 周期） | poll 时异步提交**上一次** poll 的位移 | 处理中崩溃 → 已提交未处理完 → **重复**（at-least-once） |
| 手动 commit 在处理后 | at-least-once | 处理完未提交前崩溃 → 重复 |
| 手动 commit 在处理前 | at-most-once | commit 后处理前崩溃 → **丢失** |
| rebalance 监听器没 commit | — | 新 owner 从旧提交位继续 → **整批重复** |

治理：业务幂等兜底 + `onPartitionsRevoked` 同步 commit + 分区粒度 `commitSync(Map)`。

### 4.3 isolation.level 与事务

- `read_committed` 只读 LSO 之前已提交消息。事故表现：**消息"消失"**——生产者事务挂起不结束 → LSO 卡住 → 消费者什么都读不到
- 分流：查 `__transaction_state` 与 transaction coordinator；broker 指标 `VerificationFailureRate`（稳态 0，02 篇已记录）
- 方向相反的事故：下游误设 `read_uncommitted` 读到中止事务消息 = 脏数据入库

## 5. 生产端消息丢失：组合矩阵

前提事实（03 篇已记录官方语义）：**`acks=all` 只等当前 ISR，不是全部副本**。RF=2 挂 1 台时 ISR 收缩到 leader 自身，`acks=all` 退化成 `acks=1`——`min.insync.replicas` 才是把可用性换成持久性的开关。

| # | acks | minISR（RF=3） | 什么场景会丢 |
|---|---|---|---|
| 1 | `0` | 任意 | **网络瞬断全丢**——fire-and-forget，连写入内存都不保证 |
| 2 | `1` | 任意 | leader 落盘前宕机（page cache 随进程消失）；leader 切换后新 leader 没有该消息 |
| 3 | `all` | `1` | **与 #2 同丢法**：ISR 收缩到 1 时 acks=all 等同 acks=1。典型事故：RF=2 + minISR=1 滚动重启窗口 |
| 4 | `all` | `2` | 已提交数据基本不丢；**ISR<2 时直接 `NotEnoughReplicasException` 拒写**（宁可不可用） |
| 5 | 任意 | 任意 | retries=0 时叠加：broker 临时错误无重试即失败，应用没处理异步回调 = 静默消失 |

配套口径：

- 丢数据的判定基准是"**已提交（committed）**"——未 commit 的消息本来就不在持久化契约内
- `retries` 不再是丢不丢的第一开关：`delivery.timeout.ms`（默认 120s）内没送达才是终判
- `unclean.leader.election.enable=false`（默认）与本矩阵正交——开了它 #4 也会丢
- 监控必须告警 `UnderMinIsrPartitionCount`（02 篇指标表）——它=「此刻写入已不受持久性保护」

## 6. 无序、重复与异常分流

### 6.1 乱序/重复

| 场景 | 条件 | 结果 |
|---|---|---|
| 乱序 | `enable.idempotence=false` + `max.in.flight>1` + `retries>0` | batch1 重试期间 batch2/3 已送达 → 重试追加到后面，分区内乱序 |
| 保序 | `enable.idempotence=true`（4.x 默认） | broker 用 PID+序列号去重；`max.in.flight≤5` 保序（>5 的行为需查证） |
| 幂等边界 | — | 单分区、单会话；跨分区/跨会话原子性要**事务**（`transactional.id`） |
| 重复 | 幂等开启 | broker 不重复；**应用侧重复仍会发生**（ack 丢失→客户端重试）→ 消费端幂等不可省 |

落点：乱序/重复几乎全是**客户端配置事故**，broker 无法观测根因，只能从下游数据特征反推；排查清单 = 抓 `enable.idempotence` / `max.in.flight` / `retries` / `transactional.id` 四配置。

### 6.2 生产端异常分流表

| 异常 | 含义 | 处置 |
|---|---|---|
| `TimeoutException`（produce） | batch 在 `delivery.timeout.ms` 内未确认 | 先走 §10 四层分流，再调 delivery.timeout/linger.ms/batch.size |
| `NotLeaderForPartitionException` | leader 切换中——**瞬时正常**（客户端自动重试） | 持续出现查 `--describe` 看 Leader 列是否 -1 |
| `NotEnoughReplicasException` | ISR < minISR，acks=all 拒写 | **设计行为不是故障**：看 UnderMinIsrPartitionCount 确认范围，恢复副本自动恢复写入 |
| `RecordTooLargeException` | 批超限 | `message.max.bytes`（cluster-wide 动态）+ `replica.fetch.max.bytes`（read-only 要重启，01 篇已记录）+ 消费端 fetch 同步加大 |

## 7. 副本故障：ISR 收缩与 leader 均衡

### 7.1 under-replicated 定位决策树

```bash
bin/kafka-topics.sh --bootstrap-server localhost:9092 --describe --under-replicated-partitions
bin/kafka-metadata-quorum.sh --bootstrap-server localhost:9092 describe --replication   # 排除元数据面
# JMX: UnderReplicatedPartitions / UnderMinIsrPartitionCount / IsrShrinksPerSec / IsrExpandsPerSec（02 篇）
```

```
UnderReplicatedPartitions > 0
├── 副本集中落在 1 台 broker？
│   ├── 是 → 该 broker 本地问题：慢盘（iostat await / 4.4 linux-disk-* 指标）、
│   │        NIC 打满、RequestHandlerAvgIdlePercent<0.3、replica fetcher 卡住
│   └── 否 → 集群级：throttle 忘清（03 篇坑 20，kafka-configs --describe + --verify 清除）、
│            复制带宽被迁移挤占、写入激增追不上、MM2 链路异常
├── IsrShrinksPerSec 突增且 broker 刚重启 → 正常恢复路径：等 IsrExpandsPerSec 补回，别动配置
└── under-replicated + UnderMinIsr 同涨 → 写入已被拒，优先恢复副本存活
```

**自愈观察**（对齐 Hadoop 04 篇的思路）：IsrExpandsPerSec 上升、UnderReplicated 单调下降 = 自愈中，**此刻不要做重分配/重启**，避免叠加扰动。

### 7.2 leader 均衡失衡

- 默认 `auto.leader.rebalance.enable=true`（01 篇），周期 `leader.imbalance.check.interval.seconds=300`
- **KRaft 指标坑**：ZK 时代的 `PreferredReplicaImbalanceCount` 已随 KRaft 移除（02 篇移除清单）→ 判断失衡只能靠各 broker `LeaderCount` 对照
- 手工触发（自动关掉或失灵时）：

```bash
bin/kafka-leader-election.sh --bootstrap-server localhost:9092 --election-type preferred --all-topic-partitions
# 单 topic 精准：--topic foo --partition 0；大集群分批跑（一把跑瞬时复制抖动）
```

## 8. KRaft 控制器与元数据故障

**单控制器掉线的表现（3 台容忍 1）**：**数据面完全正常**——生产消费不受影响，只有元数据操作（建 topic、改配置、leader 选举）失败或变慢。这是与 ZK 时代最大的运维认知差，**值班最容易误判为集群级故障**。

```bash
bin/kafka-metadata-quorum.sh --bootstrap-server localhost:9092 describe --status
# LeaderId/LeaderEpoch、CurrentVoters 是否含掉线节点、MaxFollowerLag
bin/kafka-metadata-quorum.sh --bootstrap-server localhost:9092 describe --replication
# 掉线节点：LastFetchTimestamp/LastCaughtUpTimestamp 停更、Lag 持续增大
```

- **多数派丢失（3 台挂 2）**：元数据冻结——建/删/改全失败；**已提交数据不丢**（`__cluster_metadata` 是 Raft 多数派复制），恢复第 3 台自动追平
- **换盘顺序敏感**（02 篇 §3.8 流程）：先 `describe --replication` 确认多数派拥有全部已提交数据，再 format——顺序错误会丢元数据
- **metadata log 膨胀**：快照触发 = 20MB（`metadata.log.max.record.bytes.between.snapshots`）或 1h；膨胀根因 = 高频元数据操作（意外 auto-create、CI 反复建删 topic）。定位：`kafka-dump-log.sh --cluster-metadata-decoder` 看记录构成；治理：`controller_mutation_rate` 配额（KIP-599）+ `auto.create.topics.enable=false`

## 9. 磁盘满应急

症状链：盘 100% → log dir 写失败 → `LogDirectoryOffline=1` → 该 dir 分区 leader 切走 → 严重时 broker 崩。

**应急四步（顺序敏感）**：

1. **先止血**——调小最大 topic 的保留（topic 级动态，立即生效）：

```bash
bin/kafka-configs.sh --bootstrap-server localhost:9092 --entity-type topics --entity-name big-topic \
  --alter --add-config retention.ms=3600000,retention.bytes=107374182400
```

   注意 `log.retention.check.interval.ms` 默认 **5 分钟**——改完等一轮清理才删，不是立即释放；止血量大时用 `--entity-default` 调集群默认，事后回滚
2. **判定倾斜**：`kafka.log:type=Log,name=Size,topic=,partition=` JMX 逐分区对照 `df`——`log.dirs` round-robin + 分区大小不均 = 盘间不均（01 篇机制）；compact topic 另查 log cleaner
3. **再平衡**：单盘超载走 `kafka-reassign-partitions --replica-alter-log-dirs-throttle` 目录间迁移，完事 `--verify` 清 throttle（03 篇坑 20）
4. **复盘**：容量告警按**盘**建，不按 broker 总和（实践推导，非官方口径）

## 10. 性能退化四层分流

从外到内（02 篇 §2.2 指标表的处置版）：

| 层 | 指标 | 过线判据 | 常见根因 |
|---|---|---|---|
| ① 请求排队 | RequestQueueSize / RequestQueueTimeMs | 队列持续 >0 且涨 | 请求洪峰、`queued.max.requests`（500）打满 |
| ② 线程池 | RequestHandlerAvgIdlePercent / NetworkProcessorAvgIdlePercent | **<0.3**（02 篇口径） | `num.io.threads`（8）/`num.network.threads`（3）不够；SSL/消息格式转换抢 CPU |
| ③ 磁盘 IO | LogFlushRateAndTimeMs、linux-disk-*（4.4）、iostat | await/util 飙升、page cache 命中率骤降 | 写入突增、消费者追尾读、冷读回放 |
| ④ NIC | BytesIn/Out vs ReplicationBytesIn/Out | 网卡 util 打满 | 复制放大（RF 高+迁移）、MM2 |

跨层特征锚点：`RemoteTimeMs` 高 = acks=all 等 follower（03 篇）；`ResponseSendTimeMs` 高 = 出口 NIC/客户端慢；`MessageConversionsTimeMs≠0` = 客户端版本不匹配在转格式。

**分区数过多的元数据压力**（03 篇 §6.2-A 的传播视角补充）：元数据全量常驻 + 每次变更向所有 broker 传播；`vm.max_map_count`（01 篇：5 万分区 ≈ 10 万 map area → `Map failed`）与 fd 上限；生产者 `metadata.max.age.ms` 刷新窗口内新分区不可见。

## 11. 实战案例

### 案例 1：K8s 滚动发布引发 rebalance 风暴

- **现象**：每次滚动发布后全组停顿 3-5 分钟，`--state` 反复 `PreparingRebalance`；偶发非发布窗口也停
- **定位**：`--members` 发现固定成员退出（max.poll.interval 超时的是同一批）；客户端日志 `consumer poll timeout has expired`；对照确认风暴自我维持链
- **处置**：`max.poll.interval.ms` 600s + `max.poll.records` 降 200 + `group.instance.id`（StatefulSet 序号）；下阶段切 `group.protocol=consumer`
- **教训**：rebalance 风暴多数不是"成员太多"，是"**最慢成员**拖全组"；static membership 治"重启抖动"，治不了"处理超时"

### 案例 2：RF=2 + minISR=1，滚动窗口丢消息

- **现象**：broker 滚动升级当晚，下游核对发现少量消息丢失；生产端全程无报错
- **定位**：`IsrShrinksPerSec` 时间线与丢失窗口对齐——滚动期间 ISR 收缩到 1，acks=all 退化成 acks=1；另一台恰在该窗口故障
- **处置**：RF=3 + minISR=2 + 接受 ISR<2 拒写（可用性下降窗口压到分钟级）；滚动避开业务高峰
- **教训**：acks=all 的真实语义是"等**当前 ISR**"；监控必须告警 UnderMinIsrPartitionCount

### 案例 3：单盘 100%，误删数据未遂

- **现象**：某 broker 单盘 100%，`LogDirectoryOffline=1`
- **定位**：`Log,name=Size` 逐分区对照 df——大 topic 的大分区 round-robin 落同一盘，盘间倾斜不是总量不够
- **处置**：topic 级 retention 调小止血 → 等 5 分钟清理周期释放 → 目录间迁移再平衡 → --verify 清 throttle。**没删任何 topic**
- **教训**：容量告警按盘建；"retention 调小→立即释放"是错觉（清理周期 5 分钟）

### 案例 4：1 台控制器掉线被误判为集群故障

- **现象**：值班收到"建新 topic 失败"告警，误判为集群级故障准备停写排查
- **定位**：`describe --replication` 发现 1 台控制器 Lag 无限增大、LastFetchTimestamp 停更；生产消费指标完全正常——数据面无损
- **处置**：该控制器 OOM 重启 → 自动回归 quorum 追平 → 元数据操作恢复。数据面零操作
- **教训**：KRaft 把"元数据面故障"和"数据面故障"分成两类事件，**告警和 runbook 必须分开**；`describe --status` 是第一判据

## 附录 A：排查命令速查卡

```bash
# === 消费端 ===
bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 --describe --group <g>          # lag 逐列
bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 --describe --group <g> --state   # 组状态
bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 --describe --group <g> --members --verbose
bin/kafka-consumer-groups.sh --bootstrap-server localhost:9092 --group <g> --reset-offsets --to-datetime <t> --dry-run   # 先 dry-run 再 --execute

# === 集群 ===
bin/kafka-topics.sh --bootstrap-server localhost:9092 --describe --under-replicated-partitions
bin/kafka-leader-election.sh --bootstrap-server localhost:9092 --election-type preferred --all-topic-partitions
bin/kafka-metadata-quorum.sh --bootstrap-server localhost:9092 describe --status
bin/kafka-metadata-quorum.sh --bootstrap-server localhost:9092 describe --replication
bin/kafka-configs.sh --bootstrap-server localhost:9092 --entity-type topics --entity-name <t> --alter --add-config retention.ms=3600000   # 止血

# === 定位 ===
bin/kafka-dump-log.sh --cluster-metadata-decoder --files <metadata_log_dir>/__cluster_metadata-0/*.log
bin/kafka-configs.sh --bootstrap-server localhost:9092 --entity-type brokers --entity-name 1 --describe   # throttle 残留检查
```

## 附录 B：官方文档索引（4.4）

| 主题 | 位置 |
|---|---|
| 消费组/rebalance | kafka.apache.org/documentation → Consumer Groups（含 KIP-848 新协议） |
| 生产语义 | documentation → Producer configs（acks/delivery.timeout/idempotence） |
| 事务 | documentation → Transaction Semantics |
| KRaft 元数据 | documentation → KRaft Design / metadata quorum |
| 磁盘与日志 | documentation → Broker configs（log.retention.* / log.dirs） |

*本篇为运维实践整理，非官方推导内容（案例复盘、阈值口径）已在正文标注；4.4 特有行为存疑处均已标"需查证"。*
