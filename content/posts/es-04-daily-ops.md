---
title: "04 · 集群日常运维"
date: 2026-12-02T13:00:00+08:00
draft: false
description: "启动停止、全量/滚动重启、添加移除节点、磁盘水位线、分片分配维护控制、集群健康状态、日常巡检清单。"
tags: ["Elasticsearch", "运维", "集群"]
series: "Elasticsearch 9.5.7 运维"
---

> 整理自 Elastic 官方文档 elastic/docs-content + elastic/elasticsearch 仓库原文（220+ 篇），整理日期 2026-12-02，版本基线 Elasticsearch 9.5.7（2026-11-23）。
>
> **本系列（Elasticsearch 9.5.7 运维）**：[01 架构与容量规划](/posts/es-01-arch-capacity/) · [02 系统准备与安装部署](/posts/es-02-install/) · [03 配置与安全加固](/posts/es-03-config-security/) · [04 集群日常运维](/posts/es-04-daily-ops/) · [05 数据生命周期与备份恢复](/posts/es-05-lifecycle-backup/) · [06 升级与监控](/posts/es-06-upgrade-monitor/) · [07 性能调优与故障排查](/posts/es-07-perf-troubleshoot/) · [08 命令与 API 速查](/posts/es-08-cli-api/)


> 来源:`deploy-manage/maintenance/*`、`deploy-manage/distributed-architecture/shard-allocation-relocation-recovery/*`、`reference/elasticsearch/configuration-reference/cluster-level-shard-allocation-routing-settings.md`

---

## 1. 启动与停止

### 1.1 各安装方式的启停

| 安装方式 | 启动 | 停止 |
|---|---|---|
| **`.tar.gz` 前台** | `./bin/elasticsearch` | `Ctrl-C` |
| **`.tar.gz` 守护进程** | `./bin/elasticsearch -d -p pid` | `pkill -F pid` |
| **`.zip`(Windows)** | `bin\elasticsearch.exe` | `Ctrl-C` |
| **DEB / RPM(systemd)** | `sudo systemctl start elasticsearch.service` | `sudo systemctl stop elasticsearch.service` |
| **Docker** | `docker run ...` / `docker-compose up -d` | `docker stop <container>` / `docker-compose down` |

> ⚠️ systemd 启停命令**不提供成功与否的反馈**,必须查 `/var/log/elasticsearch/` 下的日志确认。

查找进程:

```sh
jps | grep elasticsearch
# 14542 elasticsearch
```

或启动时用 `-p <path>` 指定 PID 文件位置。

### 1.2 致命错误退出码表

ES 遇到致命错误会退出并用状态码标明原因。**这是排障的第一手线索**:

| 退出码 | 含义 |
|---|---|
| 1 | 未知致命错误 |
| **78** | **Bootstrap check 失败**(最常见 —— 系统配置未达标) |
| 124 | 严重 I/O 错误 |
| 125 | 未知虚拟机错误 |
| 126 | 栈溢出错误 |
| **127** | **内存溢出错误(OOM)** |
| 128 | JVM 内部错误 |
| **134** | **段错误(segmentation fault)** |
| **137** | **被内核 oom-killer 杀死**(堆 + 堆外超过物理内存) |
| 143 | 用户或内核发送 SIGTERM |
| 158 | 被 jvmkiller agent 杀死 |

> 退出码 137 与 127 的区别:127 是 JVM 自己检测到堆 OOM;137 是**整个进程**被 Linux OOM killer 杀掉,通常意味着堆设太大(没给堆外和文件系统缓存留空间)或主机内存被其他进程挤占。

---

## 2. 全量集群重启(full-cluster restart)

适用场景:所有节点都要停机变更(内核升级、机房迁移、大批量配置变更)。

> 💡 默认情况下 ES **能自动从全量集群重启中恢复**(多个节点停掉再启起来会自动重组),不需要额外调用投票配置相关 API —— 因为 master 节点集合并没有永久性变化。

**九步流程**:

```console
// 1. 禁用副本分片分配(只允许主分片分配)
PUT _cluster/settings
{
  "persistent": {
    "cluster.routing.allocation.enable": "primaries"
  }
}
```

```console
// 2. 停止写入并执行 flush(减少恢复时的 translog 回放)
POST /_flush
```

```console
// 3.(可选)暂停 ML 作业与 transform 关联的任务
POST _ml/set_upgrade_mode?enabled=true
```

> 第 3 步的两种选择:
> - **upgrade mode**(推荐,快):暂停任务并阻止新作业打开。上面的 API。
> - **停止所有 transform 并关闭所有作业**:会保存关闭时刻的模型状态,重开作业后用的是完全相同的模型。但**保存模型状态比 upgrade mode 慢得多**,作业多或模型状态大时尤其明显。

```sh
# 4. 关闭所有节点
sudo systemctl stop elasticsearch.service        # systemd
# 或 SysV init / 守护进程方式(kill $(cat pid))
```

```sh
# 5. 执行需要的变更(升级、改配置、改内核参数等)

# 6. 重启所有节点
sudo systemctl start elasticsearch.service
```

```console
// 7. 等待所有节点加入集群并报告 yellow 状态
GET _cat/health
GET _cat/nodes
```

```console
// 8. 重新启用副本分片分配
PUT _cluster/settings
{
  "persistent": {
    "cluster.routing.allocation.enable": null
  }
}
```

> 重新启用副本分配后,集群开始把副本分片分配到数据节点。**此时恢复写入和搜索已经安全**,但如果能等到所有主副本分片都成功分配、所有节点状态变 `green`,集群整体会恢复得更快。

```console
// 监控恢复进度
GET _cat/health
GET _cat/recovery?v
```

```console
// 9.(可选)恢复 ML 作业
POST _ml/set_upgrade_mode?enabled=false
```

> 大集群重启时还可以考虑 **gateway 设置**(`gateway.recover_after_nodes` 等),减少节点通过发现加入时的初始压力。

---

## 3. 滚动重启(rolling restart)

适用场景:逐节点升级、逐个改配置。**遵循 HA 最佳实践的集群(副本索引 + 多可用区分布)在整个过程中应保持可用。**

**九步流程**:

```console
// 1. 禁用副本分片分配
PUT _cluster/settings
{
  "persistent": {
    "cluster.routing.allocation.enable": "primaries"
  }
}
```

```console
// 2.(可选)停止非必要的写入并 flush
POST /_flush
```

> 滚动重启期间**可以继续写入**,但临时停掉非必要写入并 flush 能让分片恢复更快。

```console
// 3.(可选)暂停 ML 与 transform
POST _ml/set_upgrade_mode?enabled=true
```

> 第 3 步的第三种选择(仅适用于滚动重启):**让 ML 作业继续运行**。关闭某个 ML 节点时,其作业会自动迁移到另一个节点并恢复模型状态。好处是作业不中断,代价是**集群负载增加**。

```sh
# 4. 关闭单个节点
sudo systemctl stop elasticsearch.service
# 守护进程方式:kill $(cat pid)
```

```sh
# 5. 执行需要的变更

# 6. 重启该节点
sudo systemctl start elasticsearch.service
```

```console
// 7. 对数据节点:节点加入集群后,移除分配限制以启用副本分片分配并开始使用该节点
PUT _cluster/settings
{
  "persistent": {
    "cluster.routing.allocation.enable": null
  }
}
```

```console
// 8. 等集群恢复 green 后,对下一个节点重复 1–7

// 9. 全部完成后恢复 ML
POST _ml/set_upgrade_mode?enabled=false
```

> ⚠️ **每轮只重启一个节点,并且必须等集群回到 green 再动下一个**。若连续重启多个,可能触及仲裁要求导致集群失去 master。

### 3.1 `cluster.routing.allocation.enable` 取值

| 值 | 含义 |
|---|---|
| `all` | (默认)允许所有分片分配 |
| `primaries` | 只允许主分片分配 —— **维护期间的标准取值** |
| `new_primaries` | 只允许新索引的主分片分配 |
| `none` | 完全禁止分配(不影响已有分片) |

置 `null` 即恢复默认 `all`。

---

## 4. 添加节点

### 4.1 加入已有集群(enrollment token)

```sh
# 1) 在集群中任一已有节点生成 token(有效期 30 分钟,每加一个节点都要重新生成)
./bin/elasticsearch-create-enrollment-token -s node

# 2) 新节点的 elasticsearch.yml 中 cluster.name 必须与集群一致,否则报:
#    handshake failed: remote cluster name [cluster-to-join] does not match local cluster name [current-cluster-name]

# 3) 新节点带 token 启动
./bin/elasticsearch --enrollment-token <enrollment-token>
```

> 加入前先用 `curl` 验证新节点**能访问到集群中的已有节点**,不通就先修网络。

### 4.2 添加 master-eligible 节点

直接启动新节点即可,ES 会自动把它加入投票配置。

> ⚠️ 加入/离开后,当选 master 可能发起一次集群状态更新来调整投票配置,**这需要一点时间完成**。**在移除更多节点之前必须等这个调整完成。**

### 4.3 添加后的收尾

多节点集群中,enrollment 过程会把所有已有节点写进新节点的 `discovery.seed_hosts`。但**首节点被引导为单节点集群时不会有这个设置**,需要回头手工补齐。

**每个节点都要做**:

1. 打开 `elasticsearch.yml`
2. 注释或删除 `cluster.initial_master_nodes`
3. 更新 `discovery.seed_hosts`,包含集群中每个 master-eligible 节点的 IP 与端口
4. 可选:重启 ES 验证

> 不做这些 → 节点重启时会**通不过 discovery configuration bootstrap check**。

---

## 5. 移除节点

### 5.1 通用流程(数据节点)

```console
// 1.(可选)停止写入并 flush
POST /_flush
```

```console
// 2. 取节点名
GET /_cat/nodes?v
```

```console
// 3. 把节点排除出分片分配 —— ES 会停止向该节点分配分片,并把已有分片重定位到其他节点
PUT /_cluster/settings
{
  "persistent": {
    "cluster.routing.allocation.exclude._name": "<node_name>"
  }
}
```

> **不持有数据的节点(专职 master、协调-only 节点)可以跳过第 3 步。**

```console
// 4. 确认分片已全部迁走
GET /_cat/shards?v
```

```sh
# 5. 停止该节点上的 ES 进程
sudo systemctl stop elasticsearch.service
# 进程停止后,节点与集群断开,不再出现在集群中
```

```console
// 6. 验证集群健康
GET /_cluster/health?pretty
```

```console
// 7. 清理排除设置(节点永久移除后)
PUT /_cluster/settings
{
  "persistent": {
    "cluster.routing.allocation.exclude._name": null
  }
}
```

### 5.2 移除 master-eligible 节点(必须处理投票配置)

直接停掉 master-eligible 节点会改变投票配置,**必须显式排除**,否则可能破坏仲裁:

```console
// 加入投票配置排除列表,并等待系统自动把该节点重配置出投票配置
// 默认超时 30 秒
POST /_cluster/voting_config_exclusions?node_names=node_name

// 等待最长 1 分钟
POST /_cluster/voting_config_exclusions?node_names=node_name&timeout=1m
```

**关键约束**:

- 该排除列表大小受 `cluster.max_voting_config_exclusions` 限制,**默认 10**
- 投票配置排除是**持久化**的且数量有限,**必须清理**
- 正常做法:维护时添加排除,**维护完成后清理**
- ✅ **正常运行状态下集群应该没有任何投票配置排除项**

清理:

```console
// 等待所有被排除的节点从集群中移除,然后移除全部排除项(允许任何节点将来重回投票配置)
DELETE /_cluster/voting_config_exclusions

// 立即移除全部排除项(用于误加或只是临时需要的场景)
DELETE /_cluster/voting_config_exclusions?wait_for_removal=false
```

> 若节点是**永久关闭**而被排除,其排除项可以在它关闭并从集群移除后再删除。

---

## 6. 磁盘水位线(disk watermark)

基于磁盘的分片分配器确保所有节点有足够磁盘空间,同时**尽量减少分片移动**。它依据一对阈值工作:**low watermark** 与 **high watermark**。

> 主要目标是确保没有节点超过 high watermark,或即使超过也只是暂时的。**节点偶尔短暂超过 high watermark 是正常的。**

### 6.1 三级水位线

| 设置 | 默认值 | max_headroom 默认 | 行为 |
|---|---|---|---|
| `cluster.routing.allocation.disk.watermark.low` | **85%** | 200GB | 磁盘使用超过 85% 的节点**不再被分配新分片**。对新建索引的主分片无效,但会阻止其副本分配到该节点 |
| `cluster.routing.allocation.disk.watermark.high` | **90%** | 150GB | 磁盘使用超过 90% 的节点,ES **尝试把分片重定位到其他节点**。影响所有分片(无论之前是否已分配) |
| `cluster.routing.allocation.disk.watermark.flood_stage` | **95%** | 100GB | **最后手段**:对该节点上有分片的每个索引强制加只读块 `index.blocks.read_only_allow_delete`,阻止写入,同时继续把分片移到其他节点。磁盘使用降回 high watermark 以下时**自动解除写阻塞** |

`cluster.routing.allocation.disk.threshold_enabled` 默认 `true`;设 `false` 会禁用磁盘分配决策器,并**移除已存在的 `index.blocks.read_only_allow_delete` 索引块**。

以上全部是 **Dynamic** 设置(可运行时改)。

### 6.2 取值形式

每个水位线都可以是:

- 百分比:`85%`
- 比例值:`0.85`
- **绝对字节值**:如 `500mb`(可用空间少于该值时触发)

> ⚠️ **三个水位线的取值形式不能混用**:要么全是百分比/比例,要么全是字节值。这是为了让 ES 能校验设置内部一致性(确保 low < high < flood_stage)。max_headroom 值也做类似的一致性比较。

### 6.3 max_headroom 的作用

当水位线用百分比/比例时,max_headroom **给所需的空闲磁盘量封顶**。对大容量磁盘很有用 —— 百分比换算出的空闲要求可能大得离谱。

示例(`flood_stage=95%`,`flood_stage.max_headroom=100GB`):

| 磁盘大小 | 触发点 |
|---|---|
| 100GB | 95% → 剩 5GB 时触发(5GB < 100GB 上限,取百分比) |
| 100TB | 剩 **100GB** 时触发(95% 单独算需剩 5TB,被 max_headroom 封顶到 100GB) |

> ⚠️ max_headroom 只有在**对应的水位线设置未被显式设置**时才有默认值。若你显式设了水位线,max_headroom 就没有默认值,需要时要显式设置。

> 📌 `cluster.routing.allocation.disk.watermark.enable_for_single_data_node` 在 7.14 起废弃,**8.0 已移除**单数据节点集群忽略水位线的行为。该设置现在唯一有效值是 `true`,并将在未来版本删除。9.0.0 已将其移除。

### 6.4 水位线报错的处置

```console
// 查看各节点分片数与磁盘占用
GET _cat/allocation?v=true&h=node,shards,disk.*
```

处置选项:

- 升级节点扩容磁盘
- 增加节点
- **删除无用索引**释放空间;用 ILM 的话可更新策略改用可搜索快照或加 delete 阶段;不再需要搜索的数据可归档到集群外快照
- 不再写入的索引 → `POST <index>/_forcemerge` 或 ILM 的 force merge 动作合并段
- 只读索引 → `POST <index>/_shrink` 或 ILM 的 shrink 动作减少主分片数
- **大容量磁盘节点**可提高水位线或改用显式字节值:

```console
PUT _cluster/settings
{
  "persistent": {
    "cluster.routing.allocation.disk.watermark.low": "90%",
    "cluster.routing.allocation.disk.watermark.high": "95%"
  }
}
```

> ⚠️ 若**所有节点都超过 low watermark**,则无法分配任何新分片,ES 也无法在节点间移动分片来把磁盘使用压到 high 以下。**必须确保集群总磁盘空间足够,且始终有一些节点低于 low watermark。**

---

## 7. 分片分配的维护控制

### 7.1 按节点排除/包含/要求

```console
// 排除(把分片从这些节点迁走)—— 可按 _name / _ip / _host / 自定义属性
PUT /_cluster/settings
{ "persistent": { "cluster.routing.allocation.exclude._name": "node-3,node-4" } }

// 仅允许分配到这些节点
PUT /_cluster/settings
{ "persistent": { "cluster.routing.allocation.require._tier_preference": "data_hot" } }

// 索引级过滤
PUT /my-index/_settings
{ "index.routing.allocation.require.rack_id": "rack_one" }
```

集群设置支持 `total` / `include` / `require` / `exclude` 四种过滤类型,索引级支持 `include` / `require` / `exclude`。

### 7.2 恢复分配

```console
// 检查当前是否被限制
GET /_cluster/settings?include_defaults=false&flat_settings=true

// 恢复(置 null)
PUT /_cluster/settings
{ "persistent": { "cluster.routing.allocation.enable": null } }
```

> 若分配未启用,响应会在 `persistent` 或 `transient` 层显示对默认值的覆盖。

### 7.3 索引恢复优先级

节点重启后索引的恢复顺序由 **set priority** 决定(ILM 的 `set_priority` 动作,或索引设置 `index.priority`)。数值大的先恢复。系统索引与关键业务索引应设更高优先级。

### 7.4 手工重路由(最后手段)

```console
POST _cluster/reroute
```

```console
// 分片级:强制分配一个空主分片(会丢数据)
POST _cluster/reroute
{
  "commands": [{
    "allocate_empty_primary": {
      "index": "my-index", "shard": 0, "node": "node-1",
      "accept_data_loss": true
    }
  }]
}
```

> ⚠️ **`accept_data_loss: true` 只在节点恢复已完全无望时使用**。这会分配一个空主分片;若原节点后来重新加入集群,ES 会用这个新的空分片**覆盖**它的主分片,造成数据丢失。

---

## 8. 集群健康状态

| 状态 | 含义 | 影响 |
|---|---|---|
| **green** | 所有主分片与副本分片都已分配 | 正常 |
| **yellow** | 无未分配主分片,但**有未分配副本分片** | 可读写;**数据丢失风险上升**,性能可能下降 |
| **red** | **有未分配主分片** | 部分操作(搜索、写入)**可能失败** |

额外影响:

- 某些 ILM 动作要求目标索引处于 **green** 才能执行
- **Kibana 要求其依赖的系统索引为 green 才能加载**,否则报 `Kibana server is not ready yet`

```console
GET _cluster/health?filter_path=status,*_shards
```

未分配分片在 `_cat/shards` 中 `state` 为 `UNASSIGNED`,`prirep` 为 `p`(主)或 `r`(副本)。

**排障第一入口** —— 解释某分片为何未分配:

```console
GET _cluster/allocation/explain
```

---

## 9. 日常巡检清单

```console
GET _cluster/health?pretty                    # 状态、节点数、分片数、未分配分片
GET _cat/nodes?v&h=name,ip,node.role,master,heap.percent,ram.percent,cpu,load_1m,disk.used_percent
GET _cat/allocation?v                         # 各节点分片数与磁盘
GET _cat/shards?v&s=state                     # 未分配分片排在前面
GET _cat/recovery?v&active_only=true          # 进行中的恢复
GET _cat/indices?v&s=store.size:desc          # 索引大小排序
GET _cat/thread_pool?v&h=node_name,name,active,queue,rejected&s=rejected:desc
GET _nodes/stats/process?filter_path=**.max_file_descriptors    # 验证 fd 限制生效
GET _nodes?filter_path=**.mlockall                              # 验证内存锁定生效
GET _cat/pending_tasks?v                       # 待处理的集群状态变更任务
GET _cluster/settings?include_defaults=true&flat_settings=true  # 当前生效的所有设置
```

**巡检关注点**:

| 指标 | 阈值/异常信号 |
|---|---|
| `status` | 非 green 需查明原因 |
| `unassigned_shards` | > 0 且持续不降 → 用 allocation explain 排查 |
| `number_of_pending_tasks` | 持续 > 0 → master 压力大或集群状态变更频繁 |
| `heap.percent` | 持续 > 75% → JVM 内存压力(见 [07 章](07-性能调优与故障排查.md)) |
| `disk.used_percent` | 接近 85% → 触发 low watermark,新分片不再分配 |
| `thread_pool rejected` | > 0 → 队列打满,需扩容或优化请求 |
| GC 频率 | Young GC < 50ms 约每 10 秒一次;Old GC < 1s 每 10 分钟不超过一次 |
| 节点反复 left/joined | 日志中反复出现 → GC 长暂停、磁盘 IO 卡顿、网络抖动或数据路径故障 |

---

## 10. 路由请求启停(ECE/ECH)

编排型部署(ECE/ECH)中,可以在 allocator 层面切换某实例的路由开关来做维护,而不影响集群本身。自建集群对应的手段是 §7 的分片分配控制与 §3 的滚动重启。

详见 `_sources/deploy-manage/maintenance/start-stop-routing-requests.md`。
