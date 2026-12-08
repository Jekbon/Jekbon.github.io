---
title: "Hadoop 3.5.0（07）：存储进阶——EC、数据再平衡与存储策略"
date: 2026-12-08T12:40:00+08:00
draft: false
description: "纠删码原理与 3 副本决策矩阵、EC 实操与修复流量、balancer 生产策略、节点内 diskbalancer、storagepolicies 分层、mover 迁移、EC 与副本混部、决策 checklist。"
tags: ["Hadoop", "HDFS", "Erasure Coding", "存储"]
series: "Hadoop 3.5.0 运维"
---

> 整理自官网 docs/r3.5.0（HDFS Erasure Coding、HDFS Archival Storage/Age-based Storage、HDFS Disk Balancer、HDFS Commands Guide 的 ec/diskbalancer/storagepolicies/mover 章节、hdfs-default.xml），整理日期 2026-12-08，版本基线 Hadoop 3.5.0。EC 相关参数与限制凡未逐一比对均标"默认值需查证"。
>
> **本系列**：[01 部署、HA 与运维](/posts/hadoop-01-deploy-ops/) · [02 网络端口与防火墙矩阵](/posts/hadoop-02-network-firewall/) · [03 上 Kubernetes](/posts/hadoop-03-kubernetes/) · [04 HDFS 故障排查](/posts/hadoop-04-hdfs-troubleshooting/) · [05 YARN 深度运维](/posts/hadoop-05-yarn-deep-ops/) · [06 NN 内存与小文件](/posts/hadoop-06-nn-metadata/) · **07 存储进阶（本篇）**
>
> 01 篇 §9.2 已给 balancer 的命令参数面，本篇不重复参数，讲**策略**：什么时候用 EC、怎么排均衡窗口、分层存储怎么落地。

---

## 1. 纠删码（EC）原理速览

### 1.1 与 3 副本的本质区别

| | 3 副本 | EC（如 RS-6-3） |
|---|---|---|
| 冗余开销 | 200% | 50%（6 数据 + 3 校验） |
| 读路径 | 任一副本直读 | 正常读单 striping cell；退化读需读多块算回来 |
| 写路径 | 三处落盘 | 需凑满 striping cell 才编码（小文件/追加不友好） |
| 修复 | 复制一份完整块 | 读 k 个块重建 1 个（网络放大 = k，见 §3.2） |
| NN 内存 | 每块一条 | 按 block group 记录，**NN 内存显著降低** |

### 1.2 3.5.0 默认策略

- 默认开启的 EC 策略：**RS-6-3-1024k**（6 数据 + 3 校验，cell 1024KB，Reed-Solomon）
- 还有 XOR-2-1-1024k（校验 1 份，修复带宽最小）、RS-10-4-1024k（12+ 台 DN 的大集群）等，`hdfs ec -listPolicies` 看全量
- **连续布局（CONTIGUOUS）为默认**，条带布局（STRIPED）需显式指定——绝大多数场景用默认

## 2. EC vs 3 副本：决策矩阵

按数据画像逐项过（任何一项打 ❌ 就老实用副本）：

| 数据特征 | EC 适配 | 说明 |
|---|---|---|
| 大文件（≥ 数百 MB） | ✅ | 凑得满 cell，编码开销摊得平 |
| 冷温数据、读多写少 | ✅ | 退化读少 |
| 小文件 / 海量小文件 | ❌ | cell 凑不满，空间效率反而差，见 06 篇小文件治理 |
| 高频随机读 | ⚠️ | cell 内对齐读有放大 |
| 追加写（append/hflush 频繁） | ⚠️ | EC 对 append/hflush 的支持有限制（**具体限制清单需查证 3.5.0**），流式写入场景先验证 |
| 高频修复的存储介质 | ❌ | 修复网络放大 = k（RS-6-3 修一个块要读 6 个），坏盘率高时修复流量可观 |
| NN 内存紧张 | ✅✅ | block group 粒度的元数据，10 亿小文件的集群别指望 EC 救——先治小文件 |

**典型落地画像**：数仓的冷历史分区（几百 GB~TB 级、ORC/Parquet 大文件、几乎只读）→ EC；每日增量与热数据 → 3 副本。

## 3. EC 实操

### 3.1 策略管理

```bash
# 1. 看集群可用策略（ENABLED 才能挂）
hdfs ec -listPolicies

# 2. 目录级挂策略（目录下新文件生效；已有文件不变，存量迁移见 §3.3）
hdfs ec -setPolicy -path /dw/archive/logs -policy RS-6-3-1024k

# 3. 查询/解除
hdfs ec -getPolicy -path /dw/archive/logs
hdfs ec -unsetPolicy -path /dw/archive/logs

# 4. 自定义策略（如 RS-10-4 不在默认清单时）
hdfs ec -addPolicies -policyFile <ec-policy.xml>   # 模板见 conf/ec-policies.xml.example
```

前提检查：**EC 需要 DN 数 ≥ 数据+校验数**（RS-6-3 至少 9 台在线 DN），且建议跨机架分布（机架数 ≥ 冗余单元）。

### 3.2 EC 修复流量：运维必须预知的行为

- 丢 1 个块（DN 掉线）→ NN 驱动重建：**读 k 个存活块 → 重算 → 写 1 个**。RS-6-3 场景修复 1TB 逻辑数据 ≈ 6TB 读 + 1TB 写（本地机架命中可省部分读）
- 大规模 DN 下线（挪机房/换盘潮）时 EC 修复流量是 3 副本方案的 3~6 倍读放大——**提前压测集群内部带宽**
- 相关参数族 `dfs.namenode.ec.reconstruction.*`（线程数/超时，默认值需查证 3.5）

### 3.3 存量副本数据转 EC

没有原位转换命令——语义上就是"读旧写新"：

```bash
# 标准做法：新目录挂 EC 策略 + distcp 拷贝 + 校验后切换
hdfs ec -setPolicy -path /dw/archive/logs_ec -policy RS-6-3-1024k
hadoop distcp -m 64 /dw/archive/logs/2025 /dw/archive/logs_ec/2025
# 校验（文件数+字节数+抽样内容）后 rename 切换；旧目录走 §6 的空间回收
```

## 4. Balancer 生产策略（策略面，参数见 01 篇 §9.2）

### 4.1 带宽规划与窗口

- `dfs.datanode.balance.bandwidthPerSec`（或 balancer 命令 `-threshold` 外的带宽参数，默认值需查证）给**每 DN** 的复制带宽上限
- 经验：均衡窗口选业务低峰，单 DN 带宽给到"盘聚合带宽的 20~30%"（再高会拖正常读写）
- 大规模扩容后的追赶：白天低带宽慢跑，夜间拉高——用 cron 分时段改参数重启 balancer（`-asService` 常驻模式 + 调整 threshold 的组合）

### 4.2 退出条件与互斥

- balancer 是"迭代逼近"不是"精确归零"：threshold 设 10 意味着节点间使用率差 10% 以内即收工
- 与作业互斥：**先 balancer 后 distcp**（同时跑会互相抢复制带宽，两者都变慢）
- intra-node 磁盘不均（新换大盘）不归 balancer 管——那是 §5 diskbalancer 的事

## 5. 节点内均衡：diskbalancer

场景：DN 换了新盘 / 单盘故障后重刷数据，**节点内**各磁盘使用率不均。balancer 解决节点间，diskbalancer 解决节点内。

```bash
# 1. 生成计划（在目标 DN 上执行；volume 倾斜超一定百分比才会生成有效计划）
hdfs diskbalancer -plan worker-07

# 2. 执行（计划文件在 /var/log/hadoop/hdfs/ 或 -out 指定路径）
hdfs diskbalancer -execute /system/diskbalancer/2026-Dec-08-worker-07.plan.json

# 3. 进度与取消
hdfs diskbalancer -query worker-07
hdfs diskbalancer -cancel /system/diskbalancer/2026-Dec-08-worker-07.plan.json
```

- 带宽由 `dfs.disk.balancer.bandwidth.mbps`（默认值需查证）控制，同样低峰跑
- 前提：`dfs.disk.balancer.enabled=true`（默认值需查证，部分发行版默认关）
- 验证效果：DN WebUI 的 Volume 页看各盘使用率收敛

## 6. 存储策略与分层（storagepolicies）

### 6.1 策略清单与语义

```bash
hdfs storagepolicies -listPolicies
```

| 策略 | 副本布局 | 用途 |
|---|---|---|
| HOT（默认） | 3 副本全在普通盘 | 默认，不折腾 |
| WARM | 1 盘内 + 2 归档盘 | 温数据 |
| COLD | 3 副本全在归档盘 | 冷数据 |
| ALLSSD | 全 SSD | 低延迟热点（代价=SSD 容量） |
| ONE_SSD | 1 SSD + 2 普通盘 | 折中：写热点读普通 |
| LAZY_PERSIST | 内存/低延迟盘，单副本 | 写后尽快读、允许丢（Kafka 类场景的 HDFS 端不适合，慎用） |

前置条件：`dfs.datanode.data.dir` 要配置存储类型后缀（`[SSD]`/`[ARCHIVE]`/`[RAM_DISK]`），DN 才知道哪些盘是哪类。

### 6.2 mover：把存量数据搬到策略指定的层

```bash
# 1. 目录挂策略（同 EC 的 setPolicy 语义：新文件生效，存量不动）
hdfs storagepolicies -setStorageType -path /dw/hot-index -policy ALLSSD

# 2. 存量迁移：mover 扫描策略与实际布局不符的块并搬移
hdfs mover -p /dw/hot-index

# 3. mover 有独立端口/心跳（02 篇端口表里的 dfs.mover.address 陷阱：Mover 必须跑在有该端口放行的节点）
```

- mover 与 balancer 互斥（同一时间只跑一个），都是复制流量
- 单盘热点的根治是 §5 diskbalancer，mover 只管"层"不管"盘间"

## 7. EC 与副本混部

同一集群并存是常态，治理要点：

```bash
# 全集群 EC 覆盖率盘点（块组 vs 副本块）
hdfs fsck / -files -blocks 2>/dev/null | grep -cE 'EC|erasure'   # EC 块组样本
hdfs dfs -setrep 3 /dw/hot/...        # 副本区照常 setrep
```

- **NN 视角**：EC block group 和副本块在同一块报告体系里，无特殊处理
- **修复资源隔离**：EC 修复走 `dfs.datanode.ec.reconstruction.*` 线程池，副本修复走 replication 线程池——两边同时在跑时观察 DN 磁盘 IO，别让修复流量互相挤爆
- 容量评估口径：EC 区可用容量 = 物理容量 × k/(k+m)，预算表按这个算，别按 1/3 冗余估

## 8. 决策与操作 checklist

```
□ EC 前置：DN 数 ≥ k+m？机架分布 ≥ m+1？写入侧无 append 依赖？
□ EC 落地：目录级 setPolicy（非集群级）→ 灰度一个分区 → 读回归 → 放量
□ EC 修复演练：手动 kill 一台 DN，观察 reconstruction 流量与完成时间
□ balancer：threshold 明确、窗口排期、与 distcp 互斥已写入排班
□ diskbalancer：换盘/新盘节点后必跑，带宽限额已设
□ 分层：DN 盘类型后缀已配 → 策略挂目录 → mover 低峰迁移
□ 容量口径：EC 区按 k/(k+m) 报账
```

## 9. 官方文档索引（r3.5.0）

| 主题 | 位置 |
|---|---|
| EC 全量 | HDFS Erasure Coding 文档（策略/参数/限制清单） |
| diskbalancer | HDFS Disk Balancer 文档 |
| 分层存储 | HDFS Archival Storage, Age-based Storage / SSD/RAM Disk 指南 |
| mover | HDFS Commands Guide → `mover` |
| 策略参数 | hdfs-default.xml：`dfs.storage.policy.*` / `dfs.namenode.ec.*` / `dfs.disk.balancer.*` |

> 系列下一批候选：监控落地篇、配额/权限/trash/审计篇（均已发）；distcp 跨集群迁移篇已发 → [10 DistCp 迁移实战](/posts/hadoop-10-distcp-migration/)；RBF 联邦篇（集群规模化后再写）。
