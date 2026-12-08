---
title: "Hadoop 3.5.0（08）：监控落地——JMX 指标清单、告警阈值与日志治理"
date: 2026-12-08T12:45:00+08:00
draft: false
description: "JMX 采集入口与两条路线、NN/DN 指标全字段清单（含告警建议与误报列）、HA 与 JournalNode 滞后监控、YARN 队列水位、P0/P1/P2 告警阈值总表、日志轮转与关键正则表、归档保留期口径。"
tags: ["Hadoop", "监控", "JMX", "告警", "日志"]
series: "Hadoop 3.5.0 运维"
---

> 整理自官网 docs/r3.5.0（Metrics、HDFS Monitoring、YARN REST API 相关页、hdfs-default.xml、yarn-default.xml、log4j.properties 模板）+ 实际 JMX 输出标定，整理日期 2026-12-08，版本基线 Hadoop 3.5.0。JMX bean 字段名随版本微调，凡未在 3.5.0 实测确认的字段均标"需查证"——**未验证项一律不要写成肯定值**。
>
> **本系列**：[01 部署、HA 与运维](/posts/hadoop-01-deploy-ops/) · [02 网络端口与防火墙矩阵](/posts/hadoop-02-network-firewall/) · [03 上 Kubernetes](/posts/hadoop-03-kubernetes/) · [04 HDFS 故障排查](/posts/hadoop-04-hdfs-troubleshooting/) · [05 YARN 深度运维](/posts/hadoop-05-yarn-deep-ops/) · [06 NN 内存与元数据](/posts/hadoop-06-nn-metadata/) · [07 存储进阶](/posts/hadoop-07-storage-advanced/) · **08 监控落地（本篇）**
>
> 01 篇解决"装起来、连得上"，02 篇解决"放行谁"，04 篇解决"坏了怎么办"——本篇解决"**坏了你多久知道**"。01 篇 §10 是手段清单，本篇展开为指标清单 + 告警阈值 + 日志治理。
>
> 声明：下文所有阈值是**生产口径的自记录**，不是官方标准。首月按自己集群的基线校准后再收紧。

---

## 1. 监控采集：JMX 入口与两条路线

JMX HTTP 入口 = 每个守护进程的 Web UI 端口 + `/jmx`（02 篇端口表：NN 9870、DN 9864、JN 8480、RM 8088、NM 8042；`dfs.http.policy=HTTPS_ONLY` 时换成 9871 等映射端口）。`qry` 参数支持正则通配。

```bash
# 探索：这个进程到底暴露了什么 bean（发现指标的第一步）
curl -s "http://nn1:9870/jmx" | jq -r '.beans[].name'

# 定点取值（正则 + jq 抽字段）
curl -s "http://nn1:9870/jmx?qry=Hadoop:service=NameNode,name=FSNamesystem" \
  | jq '.beans[0] | {MissingBlocks, UnderReplicatedBlocks, CapacityRemaining, NumDeadDataNodes}'
```

两条采集路线（02 篇已预留 jmx_exporter 端口段 7001-7010）：

| 路线 | 做法 | 适合 |
|---|---|---|
| 轻量（先跑起来） | cron 每分钟 `curl + jq` 抽 20 个核心字段 → 推送网关/群机器人 | 单集群、已有 Zabbix/IM 告警链 |
| 标准 | prometheus jmx_exporter 挂 java agent：`HDFS_NAMENODE_OPTS="-javaagent:jmx_exporter.jar=7010:/etc/hadoop/conf/nn_jmx.yaml"`，各 daemon 独立端口占 7001~7010 | 要曲线、要 Grafana 面板 |
| K8s 形态 | 直接用 03 篇 §3 表：Service 暴露 + sidecar + ServiceMonitor，日志走 Loki 不走 HDFS 聚合 | 容器化集群 |

轻量路线的 NN 核心巡检脚本骨架（P0/P1 判定全在这 8 项里）：

```bash
#!/usr/bin/env bash
# nn-watch.sh —— NN 核心 8 项
NN=nn1.internal:9870
curl -s "http://$NN/jmx?qry=Hadoop:service=NameNode,name=NameNodeStatus" | jq -r '.beans[0].State'
curl -s "http://$NN/jmx?qry=Hadoop:service=NameNode,name=FSNamesystem" \
  | jq -r '.beans[0] | [ .MissingBlocks, .UnderReplicatedBlocks, .CorruptBlocks,
      (.CapacityRemaining/.CapacityTotal*100), .NumDeadDataNodes, .LastCheckpointTime,
      .TransactionCount, .VolumeFailuresTotal ] | @tsv'
```

## 2. NameNode 指标清单

三个主力 bean：`NameNodeStatus`（HA 状态）、`FSNamesystem`（数据健康全家桶）、`NameNodeInfo`（heap/节点明细）；`JvmMetrics` 给 GC，`NameNodeActivity` 给 RPC。

### 2.1 NameNodeStatus（HA 状态根）

| 字段 | 含义 | 告警 |
|---|---|---|
| State | ACTIVE / STANDBY | **两台同 ACTIVE=脑裂候选，都非 ACTIVE=全瘫——P0**；计划内 failover 的 30s 窗口配变更日历豁免 |
| StartTime | 启动时间 | 巡检发现"谁悄悄重启过" |

### 2.2 FSNamesystem（数据健康全家桶）

字段名以 3.5.0 实测为准，下表为 3.x 主流实测名（个别标需查证）：

| 字段 | 告警建议 | 误报提示 |
|---|---|---|
| MissingBlocks | **>0 连续 2 次 → P0**（先分流再升级，§4 表） | 假丢大户：locations 全在 dead 节点（04 篇 §3.1） |
| MissingReplOneBlocks | >0 升级 P0（唯一副本没了） | — |
| CorruptBlocks | >0 → P1 | corrupt ≠ 丢块，是"某一份读不出"（04 篇 §4.1） |
| UnderReplicatedBlocks | >BlocksTotal×1% 持续 30min → P1 | DN 复活回补海啸是正常指数衰减——判**衰减曲线**不判单点值（04 篇 §6） |
| PendingDeletionBlocks | 长期高位 → P2 巡检 | 大表 drop 的删除风暴期瞬时高是正常 |
| PendingReplicationBlocks / ScheduledReplicationBlocks | 与 UR 对看，判复制线程是否卡死 | — |
| CapacityTotal / Used / NonDFSUsed / Remaining | Remaining 占比 <10% P1、<5% P0 | NonDFSUsed 高 ≠ HDFS 问题（OS 其他占用） |
| FilesTotal / BlocksTotal / BlockCapacity | BlocksTotal 逼近 BlockCapacity 80% → P1 | 直接回链 06 篇 §1.2 heap 估算 |
| NumLiveDataNodes / NumDeadDataNodes / NumStaleDataNodes | Dead ≥1 P1；Dead ≥ 1/3 或跨机架 P0 | Stale>0 持续 = DN 亚健康（慢盘/半断网），不死但拖复制 |
| NumDecommissioning/Live/DeadDataNodes | 下线窗口期盯 | 下线卡住的观测点——01 篇 §8 说官方无进度命令，**JMX 这就是进度** |
| TransactionCount | 采集器做 rate；只对 Active 告警（standby 语义不同，需查证） | 写入风暴期速看 |
| LastCheckpointTime | 落后 >2× `dfs.namenode.checkpoint.period` → P1 | 手动 saveNamespace 也刷新，"变新"≠机制健康 |
| VolumeFailuresTotal | 增速变陡 → P1 | 单 DN 换盘也 +1，按 DN 维度拆 |
| ExpiredHeartbeats | 持续>0 P2 | 大 shuffle 打满网络时瞬时非零 |
| SnapshottableDirectories / Snapshots | P2 | 忘删快照会"吃容量"（持有旧块引用） |
| HighestPriorityLowRedundancyBlocks 族（3.2+，字段名需查证） | Priority0（仅 1 副本）>0 → P0/P1 | "哪块最急"的官方排序，比裸 UR 数准 |

### 2.3 NameNodeInfo / JvmMetrics / NameNodeActivity

| bean | 关键字段 | 用途 |
|---|---|---|
| NameNodeInfo | HeapUsed/HeapMax（名需查证）；NameDirStatuses | heap 告警源；**本地名目录 status 含 failed → P0（元数据变单副本）** |
| NameNodeInfo | LiveNodes/DeadNodes（JSON 串） | 采集器解析后做每 DN 容量明细 |
| NameNodeInfo | ClusterId / BlockPoolID / SoftwareVersion | 巡检指纹（升级核对用） |
| JvmMetrics | MemHeapUsedM / MemHeapMaxM / GcCount* / ThreadsBlocked | NN heap >90% 持续 15min → P0（06 篇 §1.3 GC 表） |
| NameNodeActivity | RpcQueueTimeNumOps/AvgTime、OpenConnections、SyncsNumOps、BlockReportNumOps（名需查证） | NN 卡顿定因：RpcQueueTime 飙升+连接高=客户端风暴；Syncs 慢=JN/edits 盘慢（06 篇 §5.3 iostat） |

## 3. DataNode 指标清单

```bash
# bean 名后缀含 IPC 端口，qry 必须带通配（格式需查证）
curl -s "http://dn1:9864/jmx?qry=Hadoop:service=DataNode,name=*" | jq -r '.beans[].name'
```

| bean | 关键字段 | 告警 |
|---|---|---|
| FSDatasetState | Capacity / DfsUsed / Remaining | 单 DN Remaining <5% → P1（写失败拖 pipeline） |
| FSDatasetState | FailedVolumes（名需查证） | >0 → P1：带减员磁盘运行，工单闭环；换盘窗口内非零正常 |
| DataNodeActivity* | BytesRead/BytesWritten（做 rate） | 读写流量 |
| DataNodeActivity* | ReadBlockOp/WriteBlockOp 的 AvgTime | **avgTime 异常高于同伴 DN = 盘亚健康** |
| DataNodeActivity* | BlocksReplicated | 复制回补期看速率 |
| FsVolumeMetrics（需查证） | 按卷的字节读写 | 单卷热点发现 → 07 篇 §5 diskbalancer |
| SlowPeerMetrics / SlowDiskMetrics（2.9+，需查证） | 慢对端/慢盘 | 与 `dfsadmin -report -slownodes`（04 篇 §7.2）互证 |

## 4. HA 与 JournalNode：滞后才是 HA 的真健康

standby 滞后大 = failover 窗口内的事务追赶时长。QJM 保证不丢已提交事务，但 **failover 时长与 lag 成正比**——lag 长期 >1000 说明 tailer 跟不动（JN 盘慢/网络），HA 的"秒级切换"承诺实际是"分钟级"。

| 观测点 | 取法 | 告警 |
|---|---|---|
| 两台 NN 事务差 | 各取 `LastWrittenTxId` 类字段相减（字段名需查证） | ΔTxn >1000 持续 10min → P1 |
| JN 写入状态 | `curl http://jn1:8480/jmx?qry=Hadoop:service=JournalNode,name=*`（bean 含 journal id，需查证） | 三台 JN 的 TxId 不一致 = 多数派在边缘 |
| NN→JN 连通性 | **不依赖 JMX**，直接 `nc -z jnX 8485`（02 篇 §8 的"逐个探测所有 JN 8485"） | 任一 JN 不通 → P1；挂 2 台 = Active 写失败 = **P0** |
| JN edit cache（01 篇 §5.8 已埋点） | `RpcRequestCacheMissAmountNumMisses / AvgTxns`（需 `dfs.ha.tail-edits.in-progress=true`） | miss 持续非零 → cache 设小了，调 `dfs.journalnode.edit-cache-size.bytes` |

```bash
# 事务差直接算
a=$(curl -s "http://nn1:9870/jmx?qry=Hadoop:service=NameNode,name=*" | jq -r '[.beans[].LastWrittenTxId // empty] | max')
b=$(curl -s "http://nn2:9870/jmx?qry=Hadoop:service=NameNode,name=*" | jq -r '[.beans[].LastWrittenTxId // empty] | max')
echo "lag = $((a - b))"
```

## 5. YARN 指标：队列水位与节点健康

| bean / 接口 | 关键字段 | 告警 |
|---|---|---|
| RM ClusterMetrics | NumActiveNMs / NumLostNMs / NumUnhealthyNMs | Active 跌破基线 90% P1；Lost/Unhealthy >0 P1（05 篇 §6：container 漂移但作业不挂，别当 P0 狂呼） |
| RM RMInfo | State（ACTIVE/STANDBY） | RM HA 根 |
| RM QueueMetrics,q0=root,q1=<q>（嵌套格式需查证） | AllocatedMB/AvailableMB/PendingMB、AppsPending/Running、AppsFailedAttempts | Available 长期≈0 → 队列扩容（05 篇 §2）；Pending 持续 30min → P2（05 篇 §4.1 三根因） |
| NM REST `GET /ws/v1/node/info` | nodeHealthy + healthReport | **NM 健康用 REST 比 JMX 香**：healthReport 文本直接进告警（"disk unhealthy"） |
| NM NodeManagerMetrics | ContainersFailed/Running（需查证） | Failed 突增 → 对 05 篇 §5.1 diagnostics 表（vmem/pmem/disk 哪类） |

> **坑：JMX QueueMetrics 是相对值，容易误读**。队列利用率口径建议走 REST 更准：
>
> ```bash
> curl -s http://rm1:8088/ws/v1/cluster/scheduler | jq '.scheduler.schedulerInfo.queues'
> # absoluteCapacity / absoluteUsedCapacity 是绝对百分比
> ```

## 6. 告警阈值总表：P0 / P1 / P2

三条通用设计原则（写进告警平台，不是写进文章的客套话）：

1. **连续 2 个采样点才触发**（单点抖动免打扰）
2. **DN 类指标加"变化方向"判断**——04 篇 §6 衰减曲线思想的延伸
3. **配变更日历豁免**——计划内 failover/维护窗口不告警

### P0（立刻打电话）

| 指标 | 条件 | 为什么 | 误报场景 | 首响 |
|---|---|---|---|---|
| NN HA 状态 | 双 ACTIVE 或双非 ACTIVE | 前者=脑裂候选（查 fencing 链），后者=全瘫 | 计划内 failover 30s 窗口 | 01 篇 §5、02 篇 2181/8020/8485 探测 |
| MissingBlocks > 0 | 连续 2 次 | 真丢=不可逆损失 | **先跑分流**：locations ⊆ dead = 假丢（本表最重要的一条误报处理） | 04 篇 §3.1 决策树 |
| CapacityRemaining/Total < 5% | 连续 2 次 | 0 剩余=全集群写失败 | balancer 迁移瞬时占用 | 07 篇 §4 |
| NN heap >90% 持续 15min | MemHeapUsedM/MemHeapMaxM | OOM=全瘫，重启要重放 edits | 先按 06 篇 §1.2 标定基线 | 06 篇 §1 |
| DN dead ≥ 1/3 或单机架全灭 | NumDeadDataNodes | 复制风暴+剩余带宽挤爆 | 批量维护窗口 | 04 篇 §6、§4.2 提速 |
| Active NN 不可达且 ZKFC 未接管 | curl 9870 超时 + `hdfs haadmin` | fencing 失败后的静默态 | — | 01 篇 §5.7 |

### P1（工作时间处理）

| 指标 | 条件 | 为什么 | 误报 | 首响 |
|---|---|---|---|---|
| Standby lag | ΔTxn >1000 持续 10min | failover 窗口拉长 | 刚 failover 的追赶期 | §4、06 篇 §5.3 |
| LastCheckpointTime | 落后 >2× period | checkpoint 坏了没人发现，重启重放小时级 | 手动 saveNamespace 后重算 | 06 篇 §5 |
| CorruptBlocks > 0 | 连续 2 次 | 自愈已启动但要人闭环 | 批量校验失败可能=内存/网络 | 04 篇 §4 |
| UnderReplicated | >1% 持续 30min 且衰减不降 | 复制队列卡死信号 | DN 复活回补期 | 04 篇 §4.2 metasave |
| NumDeadDataNodes ≥1 | 单 DN | 冗余下降 | 维护窗口 | 04 篇 §6 |
| DN FailedVolumes >0 | 单 DN | 带伤运行 | 换盘窗口 | 04 篇 §6、07 篇 §5 |
| NumUnhealthyNMs / NumLostNMs >0 | 连续 2 次 | 容量缺口+漂移 | health script 误报 | 05 篇 §6 |
| RM AvailableMB <5% 持续 1h | 集群级 | 提交全卡 ACCEPTED | 大作业瞬占 | 05 篇 §2 |
| NameDirStatuses 含 failed | 本地名目录 | 元数据变单副本 | — | 04 篇 §8 |
| VolumeFailuresTotal 增速异常 | rate > 基线 | 磁盘批量亚健康 | 单 DN 换盘 | 07 篇 §5 |

### P2（巡检观察）

| 指标 | 条件 | 动作 |
|---|---|---|
| NumStaleDataNodes >0 持续 24h | 慢 DN 群 | `-report -slownodes`（04 篇 §7.2） |
| PendingDeletionBlocks 高位持续 | 删除管道堵 | metasave 看队头（04 篇） |
| BlocksTotal 逼近 BlockCapacity 80% | 元数据扩容前兆 | 06 篇 §1.2 重估 heap |
| 单 DN 盘间使用率 skew >15% | 盘不均 | diskbalancer（07 篇 §5） |
| fsck avg block size <100MB | 小文件苗头 | 06 篇 §2 判读基准 |
| JN edit cache miss 持续非零 | tailer 效率 | 01 篇 §5.8 |
| Snapshots 异常增长 | 忘删快照 | `hdfs lsSnapshottableDir` + 容量盘点 |
| LogWarn/Error 增速异常 | 日志风暴前兆 | §8 正则表 |

## 7. 日志体系：路径、轮转与运行时调级

### 7.1 路径表

| 组件 | 文件 | 关键内容 |
|---|---|---|
| NN | `hadoop-hdfs-namenode-<host>.log` | safemode/lease/复制调度/HA 迁移 |
| NN | `hadoop-hdfs-namenode-<host>.audit.log` | 审计（独立 appender；09 篇 §6 展开通路） |
| DN | `hadoop-hdfs-datanode-<host>.log` | 读写/坏盘/慢盘 |
| JN | `hadoop-hdfs-journalnode-<host>.log` | edits 写入/quorum |
| ZKFC | `hadoop-hdfs-zkfc-<host>.log` | 选举/fencing |
| RM / NM | `hadoop-yarn-{resourcemanager,nodemanager}-<host>.log` | 调度/container 生命周期/盘健康 |
| container | NM 本地 → HDFS 聚合 | 归 05 篇 §5.2 管 |

`HADOOP_LOG_DIR` 默认 `${HADOOP_HOME}/logs`（需查证），生产惯例改 `/var/log/hadoop/<user>`——权限只给守护进程用户（01 篇 §11）。

### 7.2 轮转参数族（log4j.properties）

Hadoop 3.4 起底座从 log4j 1.x 换成 reload4j（API 兼容、properties 写法不变；3.5.0 延续与否需查证，与 01 篇"log4j via Commons Logging"口径一致）：

```properties
hadoop.log.maxfilesize=256MB            # 原生默认需查证（印象 256MB）
hadoop.log.maxbackupindex=20
log4j.appender.RFA.MaxFileSize=${hadoop.log.maxfilesize}
log4j.appender.RFA.MaxBackupIndex=${hadoop.log.maxbackupindex}
```

生产口径：主日志 256MB×20（单文件别超 512MB，大了 tail/grep 都痛）；audit 日志独立 appender + additivity false（量大，09 篇 §6 的量估算公式）；DN 日常 INFO，排障期临时 DEBUG。

**运行时调级（不重启，排障利器）**：

```bash
hadoop daemonlog -getlevel nn1:9870 org.apache.hadoop.hdfs.server.namenode.FSNamesystem
hadoop daemonlog -setlevel nn1:9870 org.apache.hadoop.hdfs.StateChange DEBUG   # 临时追问题
# 用完必须改回——写进值班 checklist
```

## 8. 关键日志正则表（日志侧告警的武器库）

| 组件 | 正则 | 对应处置 |
|---|---|---|
| NN | `Safemode is ON|needs additional .* blocks to reach the threshold` | 04 篇 §5 三条件 |
| NN | `AlreadyBeingCreatedException|recoverLease|LeaseManager` | 04 篇 §7.1 lease |
| NN | `ReplicationMonitor|under replication` | 04 篇 §6 复制线程 |
| NN | `invalid block pool ID` | 04 篇 §9 案例 1 |
| NN | `Transitioning to active|fencing` | failover 事件与 fencing 结果 |
| DN | `Slow block receiver|Slow peer` | 04 篇 §7.2 慢盘证据链 |
| DN | `corrupt|ChecksumException` | 04 篇 §4 |
| DN | `All specified directories are failed|FailedVolumes`（措辞需查证） | 卷故障 |
| DN | `DataXceiver error` | 读写异常粗筛 |
| RM | `failed \d+ times due to AM Container|Exit code: (143|137)` | 05 篇 §5.3 AM 之死 |
| RM | `reported unhealthy|Unhealthy Node` | 05 篇 §6 NM 拉黑 |
| RM | `preempting container`（措辞需查证） | 05 篇 §7 抢占 |
| NM | `running beyond (virtual|physical) memory limits` | 05 篇 §5.1 超限（正则直接对上 diagnostics 表） |
| JN | `quorum|Cannot start log at|fencing` | JN 写入异常 |

巡检脚本骨架（环比计数，异常推群）：

```bash
for f in /var/log/hadoop/hdfs/*.log; do
  today=$(grep -c "$(date +%F)" "$f" 2>/dev/null)
  yesterday=$(grep -c "$(date -d yesterday +%F)" "$f" 2>/dev/null)
  [ "${today:-0}" -gt $(( ${yesterday:-0} * 3 + 100 )) ] && \
    echo "日志量突增: $f ($yesterday -> $today)"
done
```

## 9. 日志归档与保留期（自记录口径）

- **YARN 聚合日志**：保留由 `yarn.log-aggregation.retain-seconds`（默认值需查证；-1=禁用删除）控制。口径建议：**排障需求 30 天起**——聚合目录在 HDFS，保留期本质是 NN 元数据 + 存储成本；设过小会"刷爆 NN"（01 篇 §12 checklist 第 11 条已埋）
- **守护进程日志**：nightly tar 归档，两条路：
  - HDFS：`hdfs dfs -put /var/log/hadoop/hdfs/$(date +%F).tar.gz /ops/logs/nn/`
  - 对象存储：`mc cp` 到 MinIO 按日期前缀，配生命周期
- **"NN 日志不进 HDFS"的鸡生蛋问题**：NN 挂的时候它自己的日志最需要看，而 HDFS 此时不可用——**NN/ZKFC 日志优先走对象存储**，DN/RM/NM 日志进 HDFS 没问题
- 保留期建议（明说非标准）：本地 7 天 → 对象存储热 30 天 → 冷 180 天；audit 视合规单独定
- K8s 形态：03 篇 §3 的 stdout + Loki，不做 HDFS 聚合

### 监控部署 checklist

```
□ JMX 采集覆盖：NN×2 / DN×N / JN×3 / RM×2 / NM×N，HTTPS 模式端口已换
□ P0 六条全部接入 IM/电话通道，且做过一次真实演练（拔一台 DN 看告警）
□ 连续 2 采样点 + 变更日历豁免已配置
□ Standby lag / checkpoint 落后 / JN 8485 探测三条 HA 告警在位
□ 日志正则巡检脚本进 cron，环比阈值已调
□ NN/ZKFC 日志归档走对象存储（鸡生蛋规避）
□ 首月复盘误报率，按自己基线收紧阈值
```

## 10. 官方文档索引（r3.5.0）

| 主题 | 位置 |
|---|---|
| Metrics 框架 | Hadoop Metrics 文档 |
| JMX JSON 输出 | 各 Web UI `/jmx`（hdfs-default.xml：`dfs.http.policy`） |
| YARN REST API | ResourceManager REST APIs / NodeManager REST APIs |
| 日志配置 | `etc/hadoop/log4j.properties` 模板 + `hadoop daemonlog` |
| 日志聚合 | yarn-default.xml：`yarn.log-aggregation.*` |

> 本系列后续：09 配额/权限/trash/审计篇、10 distcp 跨集群迁移实战均已发 → [10 DistCp 迁移实战](/posts/hadoop-10-distcp-migration/)；RBF 联邦篇候补——07 篇 §8 埋的选题清单，正在逐篇兑现。
