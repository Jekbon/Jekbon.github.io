---
title: "Hadoop 3.5.0（05）：YARN 深度运维——队列、Container 与节点治理"
date: 2026-12-08T12:30:00+08:00
draft: false
description: "Capacity Scheduler 队列设计与热生效、提交资源语义与失败模式、Container 超限 diagnostics 解读、AM 重试、NM 生命周期与优雅下线、Preemption、Node Label、YARN 排障命令速查。"
tags: ["Hadoop", "YARN", "调度", "故障排查"]
series: "Hadoop 3.5.0 运维"
---

> 整理自官网 docs/r3.5.0（Hadoop Commands Guide、Capacity Scheduler、YARN Architecture、yarn-default.xml），整理日期 2026-12-08，版本基线 Hadoop 3.5.0。凡默认值未逐一比对 yarn-default.xml 的参数均标"默认值需查证"。
>
> **本系列**：[01 部署、HA 与运维](/posts/hadoop-01-deploy-ops/) · [02 网络端口与防火墙矩阵](/posts/hadoop-02-network-firewall/) · [03 上 Kubernetes](/posts/hadoop-03-kubernetes/) · [04 HDFS 故障排查与数据修复实战](/posts/hadoop-04-hdfs-troubleshooting/) · **05 YARN 深度运维（本篇）**
>
> 01 篇的 YARN 部分只有 HA——而日常 YARN 工单 90% 长在队列和 Container 上。本篇按"配队列 → 提作业 → 挂了查 → 节点治"的顺序展开。

---

## 1. Capacity Scheduler 全景

YARN 的资源调度器可插拔（`yarn.resourcemanager.scheduler.class`），生产默认选 Capacity Scheduler：分层队列树 + 弹性借用 + 严格配额。配置文件 `capacity-scheduler.xml`（ conf 目录独立文件，热加载见 §3）。

三层概念先对齐：

| 概念 | 语义 | 常见误解 |
|---|---|---|
| capacity | 队列保底容量（集群百分比） | 不是上限——空闲时可弹性借用到 max-capacity |
| max-capacity | 队列上限 | 借出去的还不回来是正常行为（弹性是双向的） |
| user-limit-factor | 单用户可用量 = capacity × 该系数 | 设 1 表示"一个用户最多吃到队列保底份额" |

队列树示例（root 下 prod/dev 两支，dev 再分 etl/adhoc）：

```xml
<property>
  <name>yarn.scheduler.capacity.root.queues</name>
  <value>prod,dev</value>
</property>
<property>
  <name>yarn.scheduler.capacity.root.prod.capacity</name>
  <value>60</value>
</property>
<property>
  <name>yarn.scheduler.capacity.root.dev.capacity</name>
  <value>40</value>
</property>
<property>
  <name>yarn.scheduler.capacity.root.dev.queues</name>
  <value>etl,adhoc</value>
</property>
<!-- etl/adhoc 是 dev 的 40% 内再切 60/40 -->
<property>
  <name>yarn.scheduler.capacity.root.dev.etl.capacity</name>
  <value>60</value>
</property>
<property>
  <name>yarn.scheduler.capacity.root.dev.adhoc.capacity</name>
  <value>40</value>
</property>
```

## 2. 队列设计实战

### 2.1 关键参数矩阵（每个队列都有自己的一套）

| 参数 | 语义 | 生产建议 |
|---|---|---|
| `capacity` | 保底百分比 | 全队列树之和恒为 100 |
| `maximum-capacity` | 上限百分比 | prod 100（可借满）；dev 50~70（防 adhoc 吃光） |
| `user-limit-factor` | 单用户放大系数 | 共享队列 1~2；可信团队队列可放宽 |
| `maximum-am-resource-percent` | 该队列可花在 AM 上的资源比例 | 过低 → 作业起不来（AM 分不到资源），过高 → AM 挤占 task。集群级默认（`yarn.scheduler.capacity.maximum-am-resource-percent`，默认值需查证 3.5）一般够用，高并发小作业队列调高 |
| `state` | RUNNING / STOPPED | 停队列收作业的标准手段（见 §2.3） |
| `acl_submit_applications` | 提交 ACL | 配合 `yarn.admin.acl` 使用；注意 ACL 是"白名单集合"，`*` 是所有人 |

### 2.2 队列怎么切：按负载形态，不按部门

踩过坑之后的经验：**按"作业形态"切，不按"组织架构"切**。

- 长跑大作业（数仓例行）→ 队列 A：capacity 高、AM 比例低、label 绑定高配节点
- 短平快查询（adhoc SQL）→ 队列 B：capacity 中、`user-limit-factor` 管住个人占用
- 容错实验（新人跑的脚本）→ 队列 C：max-capacity 卡死、state 可随时 STOPPED

按部门切的后果：三个部门各自 33%，但凌晨只有数仓在跑——66% 集群资源闲着，`maximum-capacity` 不给借就浪费，给了借白天又抢不回来。

### 2.3 停队列的正确姿势

运维需求"新作业别再进 adhoc，跑完的让它跑完"：

```bash
# 1. 改 capacity-scheduler.xml：root.dev.adhoc.state = STOPPED
# 2. 热加载（§3）
yarn rmadmin -refreshQueues
# 3. 效果：该队列不再接受新 AM；已运行作业不受影响、跑完自然退出
```

`STOPPED` 队列的子队列继承停止态。**要清场**（比如停机维护前）用 `yarn rmadmin` 没有"kill all"，标准做法是逐个 `yarn application -kill <id>`（先 `yarn application -list` 过滤该队列）。

## 3. 热生效 refresh 家族

RM 的多数配置不用重启，`yarn rmadmin -refresh*` 系列（3.5.0 全量见 `yarn rmadmin -help`）：

| 命令 | 生效范围 | 对运行作业的影响 |
|---|---|---|
| `yarn rmadmin -refreshQueues` | 队列/ACL/资源配置 | 无（存量 AM 不动） |
| `yarn rmadmin -refreshNodes` | NM 白名单/黑名单（`yarn.resourcemanager.nodes.include-path`） | 被 exclude 的节点开始排空 |
| `yarn rmadmin -refreshNodesResources` | 节点资源量（NM 动态改 vcores/memory 后） | 调度器视角的资源即时更新 |
| `yarn rmadmin -refreshSuperUserGroupsConfiguration` | proxy 用户/超级组 | 无 |
| `yarn rmadmin -refreshServiceAcl` | 服务级 ACL | 无 |

> `-refreshQueues` 对**队列删除是拒绝的**：配置里删掉的队列若还有运行中的作业，refresh 报错并整体不生效——这是保护行为。正确顺序：STOPPED → 等作业排空 → 再删配置再 refresh。

## 4. 提交资源语义与失败模式

### 4.1 一次提交在调度器眼里是什么

```
submitApplication(app)
  → 分配 AM container（受 maximum-allocation 与 AM 比例约束）
    → AM 起来后逐个请求 task container
      → 调度器按 队列 → 用户 → label → locality 逐级过滤
```

三个约束参数（集群级，yarn-site.xml）：

| 参数 | 语义 | 失败表现 |
|---|---|---|
| `yarn.scheduler.minimum-allocation-mb` | 单 container 最小（默认值需查证 3.5） | 申请低于它的按它给——"要 512MB 给了 1GB"不是 bug |
| `yarn.scheduler.maximum-allocation-mb` | 单 container 上限 | "Container ... is running beyond virtual memory limits"之外的另一种死法：申请直接被拒（AM 起不来，作业 init 失败） |
| `yarn.scheduler.maximum-allocation-vcores` | vcores 上限 | 同上 |

### 4.2 作业排队但永不启动：locality 延迟陷阱

现象：作业 ACCEPTED（拿到 AM）但 task container 迟迟不分。三个最常见根因：

1. **`yarn.scheduler.capacity.node-locality-delay`**（默认值需查证）：调度器为等待"数据本地节点"空出来而跳过的调度机会数。大集群 + 冷数据时，task 干等本地性。临时缓解：提交参数里放宽 locality（`-Dmapreduce.job.rack.locality.wait` 等作业级参数）
2. **label 不匹配**：作业请求 label X，但带 X 的节点忙满。`yarn node -list -all` 看 label 分布
3. **队列瞬时打满**：`yarn queue -status <q>` 看 usedCapacity vs maximumCapacity

## 5. Container 失败模式排查

### 5.1 三类超限的 diagnostics 解读

NM 杀 container 时，diagnostics 字段写明原因（`yarn logs -applicationId` 或 RM WebUI 的 App→Attempt→Containers 可见）：

```
Container [pid=12345,containerID=container_e12_xxx] is running beyond
virtual memory limits. Current usage: 2.1 GB of 2.1 GB virtual memory
used; 1.2 GB of 4 GB physical memory used. Killing container.
```

逐类处置：

| 类型 | diagnostics 关键词 | 根因方向 |
|---|---|---|
| vmem 超限 | `beyond virtual memory limits`，且 **physical 远低于 limit** | 进程占用的虚拟地址空间大（JVM reserved、native 库），不是真用那么多内存。标准处理：`yarn.nodemanager.vmem-pmem-ratio` 调大（默认值需查证），或作业侧确认 `-Xmx` 与 `mapreduce.map.memory.mb` 的关系（Xmx 应约为 container 内存的 0.8） |
| pmem 超限 | `beyond physical memory limits` | 真用了超量——作业内存参数低估，调 `mapreduce.map.memory.mb` / Spark executor memory，**不要调 NM 阈值** |
| disk 超限 | `good local dirs` 计数下降 / `Disk is full` | `yarn.nodemanager.disk-health-checker.*`；shuffle 临时目录打满，看 spill 相关配置或磁盘容量 |

> 最常见的误判链：vmem 报警 → 以为是内存不够 → 加内存参数 → 没用。**vmem 报警时先看 physical 用了多少**，physical 远低就是虚拟地址空间问题，调 ratio 而不是加内存。

### 5.2 `yarn logs`：聚合日志的正确打开方式

日志聚合开启（`yarn.log-aggregation-enable=true`，默认值需查证）后，container 日志归集到 HDFS：

```bash
# 1. 整个作业的日志清单
yarn logs -applicationId application_1700000000000_0001 | less

# 2. 只看某个 container（OOM 排查时直奔凶手）
yarn logs -applicationId application_1700000000000_0001 -containerId container_e12_xxx

# 3. 只看 AM（起不来的作业先看 AM 日志）
yarn logs -applicationId application_1700000000000_0001 -am 1

# 4. appLogAggregation-DoesNotExist 报错 = 作业还在跑或聚合未开
#    跑着的看 NM 本地：/data/yarn/nm/containerlogs/...
```

聚合保留由 `yarn.log-aggregation.retain-seconds` 控制（默认值需查证）。**排障时发现日志已被清**：把 retain 拉长是运维决策，不是临时操作。

### 5.3 AM 失败与重试

```
Application ... failed 2 times due to AM Container
Exit code: 143 ... Failing the application.
```

- `yarn.resourcemanager.am.max-attempts`（集群级，默认值需查证）× 作业级 `mapreduce.am.max-attempts` / Spark `spark.yarn.maxAppAttempts`（取两者小值）
- Exit code 速判：143=SIGTERM（被 kill 或抢占）、137=SIGKILL（OOM 类）、1=应用自身异常
- 排查 AM 之死：`yarn logs ... -am <n>` 逐次 attempt 看；AM 反复死在同一位置 → 资源参数问题；死在不同位置 → 集群环境问题（坏盘/坏节点）

## 6. NM 掉线与节点生命周期

### 6.1 掉线判定与恢复行为

```
RM 心跳超时判定：yarn.nodemanager.liveness-monitor.expiry-interval（默认值需查证）
```

- NM 掉线后，其上所有 container 标记 LOST，AM 收到重分配请求——**作业不挂，container 漂移**到别的节点
- NM 复活重连：以 `container_e*` epoch 递增继续服务，无需人工
- 掉线节点上"漏杀"的孤儿进程：NM 重启时按 `yarn.nodemanager.recovery.enabled` 决定是否清理（默认值需查证）；清理不了的靠 container 级 cgroup/进程树兜底

### 6.2 优雅下线（比 01 篇 §8 展开一层）

```bash
# 1. 加入 exclude 文件（yarn.resourcemanager.nodes.exclude-path 指向的文件）
echo "worker-07" >> /etc/hadoop/conf/yarn-exclude

# 2. 热加载
yarn rmadmin -refreshNodes

# 3. 状态确认：DECOMMISSIONED = 排空完成（container 全部迁走）
yarn node -list -all | grep worker-07     # 看 State 列：RUNNING→DECOMMISSIONING→DECOMMISSIONED

# 4. 排空可能极慢（长跑 AM 卡在上面）：DECOMMISSIONING 卡住时看该节点还有什么
#    yarn node -status worker-07
```

**AM 卡住的处理**：AM 不像 task container 可以无痛漂移（AM 漂移=作业重启）。对卡在 DECOMMISSIONING 的节点，要么等作业跑完，要么 kill 掉绑在该节点的作业。这也是"长跑作业错峰下线节点"这条排期铁律的由来。

## 7. Preemption：借出去的资源怎么收回来

弹性借用的代价：高优队列 capacity 被 dev 吃满时，prod 的新作业在排队。Preemption 是"抢回来"的机制（capacity-scheduler.xml）：

| 参数 | 语义 |
|---|---|
| `yarn.resourcemanager.scheduler.monitor.enable` | 总开关（默认值需查证 3.5） |
| `yarn.scheduler.capacity.preemption.disable_preemption.<q>` | 队列级豁免（关键长跑作业的队列建议豁免） |
| intra-queue preemption 相关 | 队列内部用户间抢占，3.x 引入；**默认值需查证**，开启前先在测试队列验证 |

生产建议：**总开关开 + 关键队列豁免**。抢占杀的是 container，作业靠重试恢复——对短作业无害，对长跑 Spark 作业是灾难（stage 重来），这就是豁免名单存在的原因。

## 8. Node Label：把异构节点切出池子

场景：高配机器（大内存/本地 SSD）专供特定作业，或 GPU 节点只跑推理。

```bash
# 1. 定义 label
yarn rmadmin -addToClusterNodeLabels "gpu(exclusive=true),bigmem(exclusive=false)"

# 2. 节点打标
yarn rmadmin -replaceLabelsOnNode "worker-gpu-01=gpu,worker-gpu-02=gpu"

# 3. 队列绑定 label（capacity-scheduler.xml）
#    root.prod.accessible-node-labels = bigmem
#    root.prod.capacity（label bigmem 上再设一套 capacity/max-capacity）

# 4. 验证
yarn node -list -all          # NODE LABEL 列
yarn node -status worker-gpu-01
```

`exclusive=true` 的 label：不打标的作业**完全**进不来；`exclusive=false`：空闲时共享。混部场景用后者。

## 9. YARN 排障命令速查

```bash
# === 集群/节点 ===
yarn node -list [-all]                    # 存活节点（-all 含 LOST/DECOMMISSIONED）
yarn node -status <nm>                    # 单节点资源/container 明细
yarn rmadmin -getGroups <user>            # 用户组解析（ACL 排查）
yarn rmadmin -refreshQueues|-refreshNodes|-refreshNodesResources

# === 作业 ===
yarn application -list [-appStates RUNNING,ACCEPTED]   # 状态过滤
yarn application -status <appId>          # 详情（queue/diagnostic/start time）
yarn application -kill <appId>
yarn applicationattempt -list <appId>     # attempt 层（AM 重试历史）
yarn container -list <attemptId>          # attempt 下的 container 全表

# === 日志（§5.2） ===
yarn logs -applicationId <appId> [-am N] [-containerId <cid>]

# === 队列 ===
yarn queue -status root.dev               # 单队列状态
# 队列树全貌 + 使用率：RM WebUI Scheduler 页（8088/cluster/scheduler）
```

## 10. 官方文档索引（r3.5.0）

| 主题 | 位置 |
|---|---|
| 队列全参数 | Capacity Scheduler 文档（capacity-scheduler.xml 全表） |
| rmadmin refresh 家族 | Hadoop Commands Guide → `rmadmin` |
| 日志聚合 | yarn-default.xml：`yarn.log-aggregation.*` |
| Preemption | Capacity Scheduler → Preemption 节 |
| Node Label | YARN Node Labels 文档 |

> 本系列后续：06 NN 内存与元数据治理、07 存储进阶（EC/再平衡/存储策略）。
