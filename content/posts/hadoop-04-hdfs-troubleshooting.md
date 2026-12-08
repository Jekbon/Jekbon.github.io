---
title: "Hadoop 3.5.0（04）：HDFS 故障排查与数据修复实战"
date: 2026-12-08T09:00:00+08:00
draft: false
description: "告警到定因的排查决策树、fsck 深度使用与输出逐字段解读、missing/corrupt blocks 分流处理、副本不足修复、safemode 退不出三条件排查、lease 恢复、NN 元数据 recover、三个实战案例。"
tags: ["Hadoop", "HDFS", "故障排查", "fsck"]
series: "Hadoop 3.5.0 运维"
---

> 整理自官网 docs/r3.5.0（HDFS Commands Guide、HDFS Architecture、hdfs-default.xml）与 HDFS troubleshooting 相关页面，整理日期 2026-12-08，版本基线 Hadoop 3.5.0。凡 3.5.0 默认值未逐一比对官方 hdfs-default.xml 的参数，均标注"默认值需查证"。
>
> **本系列**：[01 部署、HA 与运维](/posts/hadoop-01-deploy-ops/) · [02 网络端口与防火墙矩阵](/posts/hadoop-02-network-firewall/) · [03 上 Kubernetes](/posts/hadoop-03-kubernetes/) · **04 故障排查与数据修复实战（本篇）**
>
> 01 篇解决"装起来、连得上"，02 篇解决"防火墙放行谁"，本篇解决"**数据坏了怎么办**"——生产里 HDFS 相关工单最高频的三类：missing/corrupt blocks、safemode 退不出、副本不足长期挂账。

---

## 1. 排查总纲：从告警到定因

HDFS 数据类故障的排查原则：**先分类，再动手**。90% 的"数据问题"最终落到下面四类之一，处理路径完全不同：

| 分类特征 | 典型告警 | 定位动作 | 本篇章节 |
|---|---|---|---|
| DN 掉线/复活 | Live/Dead Node 数变化、under-replicated 激增 | `dfsadmin -report`、NM/进程检查 | §6 |
| 块真丢失/损坏 | Missing blocks > 0、corrupt blocks > 0 | `fsck` 分流 | §3 §4 |
| 副本数不足（未丢） | Under-replicated 高位挂账 | `setrep` + 复制队列观测 | §4.3 |
| 元数据/锁异常 | 写入卡住、`RecoveredLease` 报错 | lease 恢复、NN 日志 | §7 |

**第一动作永远是这三条**，30 秒内拿到集群全貌：

```bash
hdfs dfsadmin -report | head -40          # Live/Dead DN、容量、块统计
hdfs dfsadmin -safemode get | cat         # 是否在 safemode（退不出见 §5）
hdfs fsck / -list-corruptfileblocks       # 有没有坏块（快，不扫全树详情）
```

决策树：

```
告警进来
├── safemode on？
│   ├── 是 → §5（三条件逐一对照，别急着 forceExit）
│   └── 否 ↓
├── Missing blocks > 0？
│   ├── 是 → §3（先分流"DN 掉线"还是"真丢"，处理动作完全相反）
│   └── 否 ↓
├── Under-replicated 高位不降？
│   ├── 是 → §4.3（复制队列观测 + setrep 补副本）
│   └── 否 ↓
└── 写入方报 lease/AlreadyBeingCreated？
    └── 是 → §7（lease 恢复，最后才是 NN 重启类动作）
```

> ⚠️ 反模式：看到 under-replicated 就重启 NameNode。复制队列是 NN 单线程驱动的，重启只会清空内存里的调度状态，恢复后继续排——问题没消失，还多了一次全集群 report 风暴。

## 2. fsck 深度使用

`hdfs fsck` 是 HDFS 的"只读体检"（默认**只报告不修复**），生产排查 90% 的问题用它足够。3.5.0 命令签名（`hdfs fsck -help` 可查全量）：

```bash
hdfs fsck <path> [-list-corruptfileblocks | \
  [-move | -delete | -openforwrite]] \
  [-files [-blocks [-locations | -racks]]] \
  [-includeSnapshots] [-showprogress] \
  [-blockId <blk_id>]
```

### 2.1 五个最常用的组合拳

```bash
# ① 快速体检：只看健康摘要（最常用，秒级返回）
hdfs fsck /

# ② 坏块清单：配合 -blockId 逐块深挖（§3 的起点）
hdfs fsck / -list-corruptfileblocks

# ③ 单文件深挖：块列表 + 每块副本分布
hdfs fsck /user/hive/warehouse/dw.db/big_table -files -blocks -locations

# ④ 谁还在写（客户端连接点）：排查"文件写一半进程死了"
hdfs fsck /tmp -openforwrite

# ⑤ 单块定点查询：从 fsck 或日志里拿到的 block id 直接查
hdfs fsck -blockId blk_1073741825
```

### 2.2 健康摘要逐字段解读

`hdfs fsck /` 尾部摘要（读懂这段，多数问题已定位）：

```
Status: HEALTHY
 Total size:    1234.56 GB
 Total dirs:    12345
 Total files:   678901
 Total symlinks:             0
 Total blocks (validated):   2345678 (avg. block size 556789 B)
 Minimally-replicated blocks: 2345678 (100.0 %)   ← 至少 1 副本在
 Over-replicated blocks:      1234 (0.05 %)       ← 副本多于设定值，通常自愈
 Under-replicated blocks:     5678 (0.24 %)       ← 副本不足，复制队列在处理
 Mis-replicated blocks:       0 (0.0 %)           ← 副本分布违反策略（机架感知坏了常见）
 Default replication factor:  3
 Average replication factor:  2.997
 Corrupt blocks:              0                    ← 真·损坏（校验和不匹配）
 Missing blocks:              0                    ← 所有副本都不可见（最严重）
 Missing blocks (with replica under construction): 0
 Erasure Coded Group Test:    ... (EC 相关，07 篇展开)
```

关键判读：

- **Under-replicated > 0 且持续增长**：复制能力跟不上（DN 掉太多/带宽饱和/复制线程卡死），见 §4.3
- **Missing > 0**：最高优先级，见 §3 分流
- **Corrupt > 0 且 Missing = 0**：数据没丢但读出来校验不过，通常是介质错误，见 §4
- **Mis-replicated 高**：先查机架感知配置是否变更过（01 篇 §3.7），不是数据问题
- **Minimally-replicated = 100%**：所有数据至少一份在——集群"能读"，别慌

### 2.3 `-files -blocks -locations` 输出解读

```
/user/hive/warehouse/dw.db/big_table/part-0000 123456789 bytes, 2 block(s):
 OK (the only replica) [blk_1073741825:(1073741824)[ip=10.0.0.11:9866,port=9866,file=...]]
 MISSING! [blk_1073741826:...]  ← 这一行的块在三台 DN 上都不可见
```

- `OK (the only replica)`：副本只剩 1 份——**这个文件此刻没有任何容错**，优先补副本
- `MISSING!`：进 §3 分流流程
- `locations` 里的 DN IP：拿去 `dfsadmin -report` 里对照这些节点是否活着——"locations 全在 dead 节点上"的 missing 是假丢（DN 活过来数据就回来）

## 3. Missing Blocks：先分流，再动手

### 3.1 分流：假丢 vs 真丢

**假丢（约占生产 missing 告警的多数）**：块的全部副本恰好分布在掉线的 DN 上。DN 恢复后数据自动回来，任何"修复动作"都是多余的。

```bash
# 拿 missing 块的 locations（fsck -files -blocks -locations）
# 对照 report 里的 Dead Datanodes
hdfs dfsadmin -report -dead
# 单块定点（确认哪些 DN 应持有它）
hdfs fsck -blockId blk_1073741826
```

判据：**locations 集合 ⊆ dead 节点集合 → 假丢**。动作只有两个：修 DN（进程/磁盘/网络，属 01 篇 §8 范畴）+ 等 DN 复活后 fsck 复核。**绝不在 DN down 的时候对 missing 块执行 `-delete`**。

**真丢**：locations 里的 DN 活着、磁盘正常、但块就是不在（误格式化、磁盘被换走、目录被误删）。进入修复决策。

### 3.2 真丢的处理决策线

```
真丢确认
├── 文件能否接受"恢复到最后写入状态"？
│   ├── 是 → 先试 lease 恢复（§7.1），writer 还可能把剩余数据补齐
│   └── 否 ↓
├── 有没有下游/上游可以重算？
│   ├── 是 → 删坏块所在文件，让上游重写（最干净的方案）
│   └── 否 ↓
└── 接受丢该文件？
    ├── 是 → hdfs fsck <path> -delete   （把 missing 块连同文件元数据清掉，集群恢复 HEALTHY）
    └── 否 → 停：升级为数据恢复事件（NN 元数据/backup NN/快照，见 §8），别在现场赌
```

`fsck -delete` 的真实语义：**删除含 missing 块的文件**（不只是块）。执行前把文件清单留档：

```bash
hdfs fsck / -list-corruptfileblocks > /var/log/hdfs-missing-$(date +%F).txt
```

### 3.3 `hdfs debug recoverLease`：半死文件的复活术

客户端写一半进程崩了，文件停留在"under construction"，所有读者报 `AlreadyBeingCreatedException`。3.5.0 的官方恢复入口：

```bash
hdfs debug recoverLease -path /user/etl/jobX/part-0000 -retries 3
```

- `-retries`：对最后一个块的 pipeline 恢复重试次数；返回 false 表示 NN 拒绝（writer 真还活着或块状态不允许）
- 恢复成功后文件转为 closed，副本按设定补齐
- **先确认原 writer 真死了**：writer 活着时强恢复，两方同时写同一文件——比数据丢更糟

> 生产提示：Spark/Hive 的 staging 目录大量这类半死文件。批处理平台加一个每日巡检：`hdfs fsck /tmp/hive /tmp/spark -openforwrite | head`，发现僵尸文件先查提交方进程再 recoverLease。

## 4. Corrupt 与副本不足

### 4.1 Corrupt block 的本质

块数据读出来校验和不过（`org.apache.hadoop.fs.ChecksumException`）。数据**没有丢**（NN 侧仍登记着），但那份副本**读不出来**。HDFS 的自愈逻辑：DN 上报 corrupt → NN 把它踢出"有效副本"集合 → 复制队列按 under-replicated 补一份好的 → 坏副本被删。

运维要做的只有两件事：

```bash
# 1. 确认还有多少好副本（corrupt 是"某一份坏了"，不是"块没了"）
hdfs fsck <file> -files -blocks -locations

# 2. 坏块在哪个 DN（日志/块报告里 grep corrupt）
grep -r "blk_1073741826" /var/log/hadoop/hdfs/*datanode*.log | grep -i corrupt
```

**不要手动删 DN 数据目录里的块文件**——NN 的块报告机制会自己处理；手动删只会让 missing 计数虚增。

### 4.2 补副本的提速参数

under-replicated 积压时（比如 DN 集群恢复后海啸式回补），两个值得知道的参数（默认值需查证 3.5.0 hdfs-default.xml）：

| 参数 | 作用 |
|---|---|
| `dfs.namenode.replication.work.multiplier.per.iteration` | 每轮复制工作量放大系数。积压恢复期调大（如 10），平时保持默认 |
| `dfs.namenode.replication.max-streams` / `hard-limit` | NN 面向单个 DN 的并发复制流上限。恢复期是瓶颈点 |

观测手段：

```bash
hdfs dfsadmin -metasave /tmp/meta-$(date +%H%M)   # NN 状态转储到 logs/ 目录：复制队列/待删块全在里面
grep -i "under replication" /var/log/hadoop/hdfs/*namenode*.log | tail
```

`-metasave` 是最被低估的命令：under-replicated / pendingDeletion / pendingReplication 三条队列的实际长度和队头样本全在里面，比反复 fsck 快得多。

### 4.3 setrep 强制补副本

对"副本只剩 1 份"的关键文件，可以主动把副本数提到更高加速复制（完事记得降回来）：

```bash
hdfs dfs -setrep -w 4 /user/hive/warehouse/dw.db/critical_table   # -w 等待完成
hdfs dfs -setrep 3 /user/hive/warehouse/dw.db/critical_table      # 恢复
```

> `-setrep` 对目录递归生效。误操作把根目录 setrep 1 是真实的生产事故来源（全集群副本数雪崩），`-w` 时盯住输出。

## 5. Safemode 退不出：三条件逐一对照

NN 启动后进入 safemode，退出要同时满足三个条件（hdfs-default.xml 默认值需查证 3.5.0，下表给参数名与语义）：

| 条件 | 参数 | 含义 |
|---|---|---|
| 阈值 | `dfs.namenode.safemode.threshold-pct` | "收到 DN 块报告的块比例"达到该值。0.999 = 99.9% 的块至少有一个 DN 报到 |
| 时长 | `dfs.namenode.safemode.extension` | 达标后再等待的毫秒数（给慢 DN 留时间） |
| 节点数 | `dfs.namenode.safemode.min.datanodes` | 至少多少个 DN 报到（默认通常 0） |

"退不出"的排查按这个顺序：

```bash
# 1. NN 日志找这句话——它会明说卡在哪个条件
grep -i "safemode" /var/log/hadoop/hdfs/*namenode*.log | tail -5
# "The reported blocks 123456 needs additional 456 blocks to reach the threshold 0.9990 of total blocks 123912"
# ↑ 一眼看出差多少、阈值多少

# 2. 差的那 456 个块是谁（fsck 对比 report）
hdfs fsck / -files -blocks -locations 2>/dev/null | grep -B2 MISSING
hdfs dfsadmin -report -dead

# 3. 常见根因：改过副本数/新加目录（总块数变了）、一批 DN 还没起来、
#    或 —— 升级后 block pool id 不匹配（DN 报的是旧 generation，NN 不认）
```

### 5.1 forceExit 的风险边界

```bash
hdfs dfsadmin -safemode forceExit
```

**只在两种场景合法**：(1) 你明确知道差的那部分块是可丢的（临时/staging 数据）；(2) 块报告差集是"已知误报"（如刚做过大规模迁移）。forceExit 之后 NN 立即放开写，missing 块对应的文件进入 §3 的真丢流程——**它不是"修复"，是把问题往后挪**。每次 forceExit 都要在值班记录里写明差集内容与理由。

> 正确姿势：大集群把 `threshold-pct` 降到 0.99（差 1% 也放行）比 forceExit 安全得多——写先恢复，缺失块由复制队列慢慢处理。这是一次性参数修改（`hdfs dfsadmin -safemode` 不接受动态改，改 hdfs-site.xml 后下次生效）。

## 6. DN 掉线后的自愈观察

DN 掉线不是"处理完就结束"，要观察到自愈完成才算闭环：

```bash
# 1. 掉线期间的复制堆积
hdfs dfsadmin -metasave /tmp/post-dn-down    # under-replicated 队列长度

# 2. 复活后的追赶速度：连续三次 fsck 看 under-replicated 衰减
for i in 1 2 3; do hdfs fsck / | grep "Under-replicated"; sleep 300; done

# 3. 慢节点定位（磁盘亚健康在 report 里看不出来）
hdfs dfsadmin -report -slownodes     # 3.1+ 支持，列出上报 slow 的 DN
```

衰减曲线的预期：指数下降（每轮复制量与剩余量成正比）。**线性不降或反升** → 复制线程卡死（看 NN 日志 `ReplicationMonitor` 报错）或带宽饱和（§4.2 参数）。

## 7. 读写路径故障

### 7.1 lease 体系速览

NN 对每个写文件的客户端发放 lease（租约），`dfs.namenode.lease-recovery-interval`（默认值需查证）周期检查死租约。租约没释放的典型报错：

```
org.apache.hadoop.hdfs.protocol.AlreadyBeingCreatedException:
Failed to TRUNCATE ... because DFSClient_NONUNIQUE ... is not the current lease holder
```

处理序：确认 writer 死亡 → `hdfs debug recoverLease -path <p> -retries 3` → 仍失败看 NN 日志 `LeaseManager` 行（哪个块卡在什么状态）→ 最后手段（`namenode -recover`，见 §8）。

### 7.2 pipeline 重试与慢盘

写入时 pipeline 里一台 DN 慢/挂，客户端按 `dfs.client.block.write.retries`（默认值需查证）重试。现象是写入偶发卡顿但最终成功——**别当网络问题报修**，`-report -slownodes` + DN 的 datanode 日志里 `Slow block receiver` 才是证据链。

## 8. NN 元数据类故障（高危区，谨慎操作）

### 8.1 `namenode -recover`：edits 损坏的最后手段

edits log 尾部损坏（NN 崩溃后起不来，日志报 `ChecksumException` on edits）：

```bash
# 0. 先停 NN；把 edits 完整备份（这一步不能省）
cp -a /data/nn/current /data/nn/backup-$(date +%F)

# 1. 交互式恢复（会逐条问损坏事务怎么处理：s=skip/c=corrupt/b=abort）
hdfs namenode -recover

# 2. 选 b=abort 会直接退出；生产通常在崩溃事务后选 c（标记损坏跳过）
# 3. 恢复完成后正常启动，fsck 全量复核
hdfs fsck / | tail -15
```

- recover 会**截断损坏点之后的所有事务**——之后写入的数据若没有在 backup NN/快照里，就是真丢
- HA 集群优先走 Standby/backup NN 的 fsimage+edits 接管（01 篇 §5），单机名节点才需要 `-recover`

### 8.2 元数据备份三件套（平时就该配好）

| 机制 | 命令/配置 | 用途 |
|---|---|---|
| `dfs.namenode.checkpoint.dir` 的 backup NN | 01 篇 §5.8 | 实时热备，RPO≈0 |
| fsimage 异地副本 | `hdfs dfsadmin -saveNamespace -beforeShutdown` 后拷贝 fsimage+md5 | 离线兜底 |
| HDFS 快照 | `hdfs dfsadmin -allowSnapshot /data && hdfs dfs -createSnapshot /data hourly-$(date +%H)` | 误删快速回滚（`-listSnapshots` / `-diff`） |

## 9. 实战案例

### 案例 1：升级后 2000 个 missing，实为 block pool 不匹配

现象：滚动升级（01 篇 §7）后某批 DN 上的块全部 missing，fsck 大面积 `MISSING!`。
定位：`hdfs fsck -blockId blk_107374xxx` 的 locations 全在那批 DN 上，DN 进程活着、磁盘有数据——但 NN 日志大量 `BLOCK* request: report from ... has invalid block pool ID`。
根因：那批 DN 的 `dfs.datanode.data.dir` 里残留旧 clusterID 的 block pool 目录，升级脚本没清。
处置：迁移走残留目录 → DN 重注册 → fsck 复核 missing 归零。**全程没有动任何一条数据**。
教训：missing ≠ 丢数据，先看 block pool ID 再谈修复。

### 案例 2：safemode 卡死在 99.86%，阈值之争

现象：NN 重启 2 小时，safemode 不退，日志 `needs additional 45000 blocks to reach the threshold 0.9990`。
定位：45000/0.001 ≈ 4500 万总块。fsck 显示差集全在 `/tmp/spark-checkpoint/` 一个目录——上周批量清理脚本删过它的 DN 本地缓存。
处置：确认该目录为可丢 staging → `threshold-pct` 临时降 0.99 → NN 正常退出 safemode → 删除目录后 fsck 收敛。没有用 forceExit，写恢复时间提前了 1.5 小时。
教训：**safemode 的差集目录比数字重要**，差的若全是 staging，降阈值比硬等体面。

### 案例 3：写入持续报 AlreadyBeingCreated，Staging 僵尸文件

现象：每日调度任务固定在 03:00 失败，重跑仍失败；`hdfs fsck /tmp/hive -openforwrite` 发现 11 个僵尸文件。
定位：前一日 22:00 的 ETL 容器 OOM 被杀，lease 未释放；调度框架重试时撞上死租约。
处置：确认容器已死 → 逐个 `hdfs debug recoverLease -retries 3` → 调度重跑成功。
固化：巡检脚本（cron 每日）对 staging 目录跑 `-openforwrite`，发现即告警 + 自动确认进程死亡后 recoverLease。

## 10. 排查命令速查卡

```bash
# === 全貌（30 秒） ===
hdfs dfsadmin -report [-dead] [-slownodes]
hdfs dfsadmin -safemode get
hdfs fsck / [-list-corruptfileblocks]

# === 定位 ===
hdfs fsck <path> -files -blocks -locations     # 单文件块分布
hdfs fsck -blockId <blk_id>                    # 单块定点
hdfs fsck <dir> -openforwrite                  # 谁在写（僵尸文件）
hdfs dfsadmin -metasave /tmp/m                 # 复制/删除队列转储（NN logs/ 下）

# === 处置 ===
hdfs debug recoverLease -path <p> -retries 3   # 死租约恢复（先确认 writer 已死）
hdfs dfs -setrep [-w] N <path>                 # 强制补副本（目录递归！）
hdfs dfsadmin -safemode forceExit              # 高危：差集必须是已知可丢
hdfs namenode -recover                         # 更高危：edits 损坏，先备份再跑

# === 闭环 ===
hdfs fsck / | tail -15                         # 处置后复核 HEALTHY
```

## 11. 官方文档索引（r3.5.0）

| 主题 | 位置 |
|---|---|
| fsck/debug 全参数 | HDFS Commands Guide → `hdfs fsck` / `hdfs debug` |
| safemode 参数 | hdfs-default.xml：`dfs.namenode.safemode.*` |
| 复制队列参数 | hdfs-default.xml：`dfs.namenode.replication.*` |
| lease 恢复 | HDFS Architecture → Lease Recovery 节 |
| NN recover | HDFS NameNode 恢复相关文档（`namenode -recover` 章节） |

> 本系列后续：05 YARN 深度运维（队列/Container/节点治理）、06 NN 内存与元数据治理、07 存储进阶（EC/再平衡/存储策略）。
