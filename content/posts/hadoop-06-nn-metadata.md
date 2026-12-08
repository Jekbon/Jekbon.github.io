---
title: "Hadoop 3.5.0（06）：NameNode 内存、元数据与小文件治理"
date: 2026-12-08T12:35:00+08:00
draft: false
description: "NN 内存构成与 heap 估算、GC 选择与观测、小文件量化四板斧、写入侧合并要点、fsimage/editlog checkpoint 运维、oiv/oev 离线工具、检查点失败排查、元数据备份演练。"
tags: ["Hadoop", "NameNode", "小文件", "容量规划"]
series: "Hadoop 3.5.0 运维"
---

> 整理自官网 docs/r3.5.0（NameNode Memory/HDFS Federation 相关页、hdfs-default.xml、HDFS Commands Guide 的 Offline Image Viewer/Offline Edits Viewer 章节），整理日期 2026-12-08，版本基线 Hadoop 3.5.0。NN 每对象内存常量随版本与实现细节波动，**本篇只给估算框架与实测方法，不背具体数字**——数字用 §1.3 的实测流程在你的集群上标定。
>
> **本系列**：[01 部署、HA 与运维](/posts/hadoop-01-deploy-ops/) · [02 网络端口与防火墙矩阵](/posts/hadoop-02-network-firewall/) · [03 上 Kubernetes](/posts/hadoop-03-kubernetes/) · [04 HDFS 故障排查](/posts/hadoop-04-hdfs-troubleshooting/) · [05 YARN 深度运维](/posts/hadoop-05-yarn-deep-ops/) · **06 NN 内存、元数据与小文件治理（本篇）**

---

## 1. NN 内存构成与 Heap 估算

### 1.1 内存都花在哪

NameNode 常驻内存三大块：

| 块 | 内容 | 特征 |
|---|---|---|
| 元数据对象 | 目录树（INode）、块映射（blocksMap）、副本位置（blocksMap→DatanodeDescriptor 的引用） | 与 文件数/块数 线性相关，是 heap 的绝对大头 |
| 网络与并发 | RPC 队列、DN 心跳/块报告缓冲、客户端连接 | 与集群规模相关，相对稳定 |
| GC 开销与缓存 | 堆内缓存、cache directive（中央缓存管理开启时） | 可配置 |

关键认知：**块数而不是容量是 NN 的天敌**。1 亿个 128MB 块和 10 亿个 12.8MB 块，后者内存开销约 10 倍。这就是小文件问题在 NN 侧的真实代价。

### 1.2 Heap 估算框架

生产可用的估算流程（不背常量，用自己的集群标定）：

```bash
# 1. 当前元数据规模
hdfs dfs -count -h /                        # 文件数/目录数（全树递归，大集群用分区间加总）
hdfs dfsadmin -report | grep "Total blocks" # 块数

# 2. 观测实际 heap 占用（JMX 或 jstat）
jstat -gcold <nn_pid> 1000 3                # 老年代占用 ≈ 元数据常驻
# 或 RM/NN JMX：NamenodeStatus → JvmMetrics（见 01 篇 §10 的 JMX 端口）

# 3. 线性外推：heap_used / (文件数+块数) = 每对象字节 → 乘目标规模 + 40% 余量
```

经验区间（供 sanity check，**以你集群实测为准**）：每文件+块组合的元数据成本通常在百字节级，1 亿块 + 2 亿文件的集群，元数据部分吃掉十几到几十 GB heap 属正常。heap 超过 ~100GB 时 GC 停顿开始变得难看——那是"该治小文件/该联邦"的信号，不是"该继续加内存"。

### 1.3 GC 选择与观测

| 组件 | 选择 | 要点 |
|---|---|---|
| NN heap ≤ 60GB | G1（`-XX:+UseG1GC`） | 停顿可控，运维简单 |
| NN heap 更大 | G1 + 调 `MaxGCPauseMillis`；或按官方 Wiki 的 GC 指引评估 | 大堆 NN 的 GC 是独立课题，变更前压测 |
| 观测 | `jstat -gcutil <pid> 5000` 持续看 FGC 频率与时长 | FGC 每小时 > 1 次且秒级停顿 = 该行动了 |

`hadoop-env.sh` 的 heap 设置（01 篇 §3.2 已给，这里只强调）：**NN heap 一次给足**，它不是"按需增长"的组件——满堆的直接表现是 RPC 排队、集群假死。

## 2. 小文件问题：量化先行

治小文件的第一戒律：**先量化，再动手**。盲改合并参数是新手最大的坑（可能破坏下游分区结构）。

### 2.1 量化四板斧

```bash
# ① 全树/分区文件数与平均大小（-h 人性化；大目录别全树跑，按分区扫）
hdfs dfs -count -h /user/hive/warehouse/dw.db/click_table

# ② fsck 的 avg block size：全集群平均块大小，低于 100MB 就该警惕
hdfs fsck / | grep "avg. block size"

# ③ 找出小文件重灾区（oiv 导出全量清单后离线分析，比 fsck 全树快得多，见 §4）
hdfs oiv -i fsimage_0000000000000123456 -o /tmp/fsimage.xml -p XML
# 离线分析：按目录聚合 file count/size（一条 awk/python 的事）

# ④ 单目录块统计（hadoop-archive/归档决策的输入）
hdfs fsck /user/hive/warehouse/dw.db/logs/dt=20261201 -files -blocks | grep -c blk_
```

判读基准（自记录用，非官方标准）：

| 平均文件/块大小 | 状态 | 动作 |
|---|---|---|
| > 256MB | 健康 | 无 |
| 64~256MB | 可接受 | 写入侧留意 |
| < 64MB | 问题区 | 治理（§3） |
| < 1MB | 重灾区 | 优先治理（NN、DN 双输） |

### 2.2 小文件的真实代价（跟老板汇报用）

- **NN heap**：每文件+块的元数据常驻（§1.1）
- **RPC 与块报告**：DN 块报告条目线性膨胀，NN 处理耗时上升
- **MapReduce/Spark 作业**：每文件至少一个 split（小文件多 → task 多 → 调度开销吃掉计算）
- **seek 开销**：HDFS 随机读场景每文件一次寻址

## 3. 小文件治理：写入侧是唯一解

**HDFS 上的小文件只能靠"别再生成"和"归档/合并"两种方式处理**（NN 没有合并原语，合并=读出重写）。

### 3.1 写入侧参数要点（点名衔接，不展开）

- Hive：`hive.merge.mapfiles`/`hive.merge.tezfiles`、目标文件大小 `hive.exec.orc.default.stripe.size` 族——细节见 Hive 系列
- Spark：`spark.sql.shuffle.partitions` 与写出的 `maxRecordsPerFile`——细节见 Spark 系列
- Flume/Kafka 落盘类：roll 间隔与大小参数平衡（roll 太频繁=小文件工厂）

> 治理顺序：**先止血（写入侧合并参数），再清库存（存量归档）**。只清库存不止血，两个月后回来还是原样。

### 3.2 存量处理三板斧

| 手段 | 命令 | 适用 |
|---|---|---|
| HAR 归档 | `hadoop archive -archiveName logs.har -p /src /dest` | 冷数据、几乎不再读；HAR 内不可追加，读走 har:// 协议 |
| 重写合并 | Spark/Hive `INSERT OVERWRITE ... SELECT`（新表分区重新打包） | 活数据，顺带改文件格式（ORC/Parquet） |
| 快照 + 删除旧分区 | 见 §5 快照 | 先留后路再动存量 |

## 4. oiv / oev：离线元数据工具

### 4.1 oiv（Offline Image Viewer）：读 fsimage 不用起 NN

```bash
# XML：全量结构，脚本分析首选（输出大，几亿对象=几十 GB 级）
hdfs oiv -i fsimage_0000000000000123456 -o /tmp/fsimage.xml -p XML

# Web：静态 HTML 目录树浏览器（人肉翻看）
hdfs oiv -i fsimage_0000000000000123456 -o /tmp/fsimage-web -p Web

# ReverseXML：XML → fsimage 反向重建（元数据重建演练用）
hdfs oiv -i /tmp/fsimage.xml -o /tmp/fsimage_rebuilt -p ReverseXML
```

生产用法集中在两件事：

1. **元数据审计**：谁在哪个目录堆了 800 万个文件——XML 里按 path 前缀聚合即得（比在线 fsck 快一个量级，且**不占生产 NN 资源**）
2. **灾备演练**：ReverseXML 重建 fsimage 的流程走通一遍，真出事才不慌

### 4.2 oev（Offline Edits Viewer）：读 editlog

```bash
hdfs oev -i edits_0000000000000123456-0000000000000123999 -o /tmp/edits.xml -p XML
# -p stats：只出统计（每种事务多少条），快速判断 editlog 里在发生什么
hdfs oev -i edits_xxx -o /tmp/edits.stats -p stats
```

排查 checkpoint 落后时的用法：看 edits 里 `OP_ADD`/`OP_CLOSE` 的比例——写入风暴期 editlog 滚得快是正常现象。

## 5. fsimage / editlog checkpoint 运维

### 5.1 checkpoint 机制速览（参数族）

SecondaryNamenode/StandbyNN 周期性把 editlog 合入 fsimage（01 篇 §5.8 讲过 HA 下的 tail-edits，这里补运维视角）：

| 参数 | 语义 |
|---|---|
| `dfs.namenode.checkpoint.period` | 时间间隔触发（默认值需查证 3.5） |
| `dfs.namenode.checkpoint.txns` | 事务数间隔触发 |
| `dfs.namenode.checkpoint.check.period` | 检查"该不该 checkpoint"的频率 |

两个阈值为**或**关系（任一满足即触发）。写入风暴期事务数条件先到——**checkpoint 频率是写入量的函数**，容量规划时按事务数算。

### 5.2 计划内 checkpoint

```bash
# 停 NN 前主动合入（避免下次启动重放海量 edits）
hdfs dfsadmin -saveNamespace -beforeShutdown
```

- 只在 safemode 或 HA 的 Active NN 上执行（非 safemode 需 force 参数——**force 意味着接受滚动写入的不一致**，尽量别用）
- 大集群 saveNamespace 期间 RPC 排队，选低峰窗口

### 5.3 检查点失败与 standby 滞后排查

standby 落后是 HA 集群最值得盯的告警（`JournalNode` 断链/磁盘慢是常见根因）：

```bash
# 1. 事务差距
hdfs haadmin -getAllServiceState                # active/standby 状态
# WebUI：standby NN 的 "Journal Transaction IDs" 对比 active

# 2. NN 日志找 tailer/ journalsync 报错
grep -iE "journal|tailer|catching up" /var/log/hadoop/hdfs/*standby*namenode*.log | tail

# 3. JournalNode 侧：dfs.journalnode.edits.dir 所在盘的 IO
iostat -x 2 5    # JN 盘 %util 长期 90+ = 换盘或隔离
```

## 6. 元数据备份与恢复演练

### 6.1 备份三件套（04 篇 §8.2 的展开）

| 层 | 机制 | RPO |
|---|---|---|
| 热备 | HA Standby（QJM） | ≈0 |
| 温备 | backup NN / 定期 `saveNamespace` + fsimage 异地拷贝 | 小时级 |
| 冷备 | fsimage + edits 归档到对象存储/异地 | 天级 |

fsimage 拷贝的标准动作：

```bash
hdfs dfsadmin -saveNamespace                        # 低峰执行
ls /data/nn/current/fsimage_*                       # 拿到最新 fsimage 文件名
# 异地传输（fsimage + md5 成对拷）：
rsync -a /data/nn/current/fsimage_0000000000000123456* backup-host:/nn-backup/$(date +%F)/
```

### 6.2 恢复演练 checklist（每季度跑一次）

```
1. 找最近 fsimage + 对应 edits，在新环境指向它们启动 NN（单机测试集群即可）
2. hdfs oiv 读入确认元数据规模与生产一致（文件数/块数对照 §1.2 记录）
3. 校验 fsimage md5（拷贝完整性）
4. 全流程时长记录——真实事故时的恢复时间预估就是它
```

**没跑过恢复演练的备份不叫备份，叫心理安慰。**

## 7. 官方文档索引（r3.5.0）

| 主题 | 位置 |
|---|---|
| oiv/oev 全参数 | HDFS Commands Guide → Offline Image Viewer / Offline Edits Viewer |
| checkpoint 参数 | hdfs-default.xml：`dfs.namenode.checkpoint.*` |
| NN 内存 | HDFS 官方 Wiki / NameNode Memory 相关页（含 GC 指引） |
| HAR | Hadoop Archives 指南 |
| 快照 | HDFS Snapshot 文档（`hdfs dfsadmin -allowSnapshot` 族） |

> 本系列后续：07 存储进阶（EC/数据再平衡/存储策略）。监控落地篇（JMX 指标+告警阈值）在下一批选题队列。
