---
title: "07 · 性能调优与故障排查"
date: 2026-12-02T16:00:00+08:00
draft: false
description: "写入/搜索/磁盘占用调优、通用生产建议、排障总入口、red/yellow、JVM 内存压力、请求被拒、断路器、未分配分片、故障应急优先级。"
tags: ["Elasticsearch", "性能调优", "故障排查"]
series: "Elasticsearch 9.5.7 运维"
---

> 整理自 Elastic 官方文档 elastic/docs-content + elastic/elasticsearch 仓库原文（220+ 篇），整理日期 2026-12-02，版本基线 Elasticsearch 9.5.7（2026-11-23）。
>
> **本系列（Elasticsearch 9.5.7 运维）**：[01 架构与容量规划](/posts/es-01-arch-capacity/) · [02 系统准备与安装部署](/posts/es-02-install/) · [03 配置与安全加固](/posts/es-03-config-security/) · [04 集群日常运维](/posts/es-04-daily-ops/) · [05 数据生命周期与备份恢复](/posts/es-05-lifecycle-backup/) · [06 升级与监控](/posts/es-06-upgrade-monitor/) · [07 性能调优与故障排查](/posts/es-07-perf-troubleshoot/) · [08 命令与 API 速查](/posts/es-08-cli-api/)


> 来源:`deploy-manage/production-guidance/optimize-performance/*`、`troubleshoot/elasticsearch/*`

---

# 第一部分:性能调优

## 1. 写入速度调优

### 1.1 用 bulk 请求

bulk 请求性能远优于单文档写入请求。**最优 bulk 大小必须实测**:

1. 在**单节点单分片**上做基准测试
2. 先试一次 100 个文档,然后 200、400……**每轮翻倍**
3. **写入速度开始进入平台期**时,就找到了最优大小
4. 打平时**宁可偏小不要偏大**

> ⚠️ 过大的 bulk 请求在并发发送时会给集群带来内存压力。**即使更大的请求看起来性能更好,也建议不要超过每个请求几十 MB。**
>
> 📌 Serverless 中单个 bulk 写入请求的最小响应时间是 **200ms**。

### 1.2 多 worker / 多线程发送

**单个线程发 bulk 请求不太可能打满集群的写入能力。** 应多线程/多进程发送,好处有二:

- 更充分利用集群资源
- **降低每次 fsync 的成本**(多个写入共享一次落盘)

最优 worker 数同样只能实测:**逐步增加 worker 数,直到集群的 I/O 或 CPU 饱和**。

### 1.3 refresh interval

```console
PUT /my-index/_settings
{ "index.refresh_interval": "30s" }
```

| 场景 | 建议 |
|---|---|
| 几乎没有搜索流量(如每 5 分钟不到一次搜索) | **不显式设置** refresh interval。ES 会自动优化:无搜索时不刷新 —— 这是默认的自动行为 |
| 有规律搜索流量,可接受写入到可见的延迟 | 增大到 `30s` 或更大 |
| 大批量导入期间 | 设为 `-1` **完全禁用刷新** |

```console
// 大批量导入前:禁用刷新
PUT /my-index/_settings
{ "index.refresh_interval": "-1" }

// 导入完成后:恢复
PUT /my-index/_settings
{ "index.refresh_interval": "5s" }
```

> ⚠️ 刷新禁用期间,**新写入的文档对搜索不可见**。只在批量导入完成且需要数据可搜索后再恢复。
>
> 📌 Serverless 中 `refresh_interval` 必须是 `-1`,或 **≥ 5s**。
>
> 💡 批量写入完成后考虑执行 **force merge** 优化搜索性能。**Serverless 不支持 force merge。**
>
> ⚠️ 要退出"无搜索时不刷新"的自动行为,必须**显式设置** refresh interval。

### 1.4 初始大批量导入时禁用副本

```console
PUT /my-index/_settings
{ "index.number_of_replicas": 0 }
// ... 大批量导入 ...
PUT /my-index/_settings
{ "index.number_of_replicas": 1 }     // 导入完成后恢复
```

> ⚠️ 无副本意味着**丢失单个节点就可能丢数据**,因此必须确保**数据在别处还有副本**,以便出问题时能重跑这次初始导入。
>
> 💡 若索引设置中配了 `index.refresh_interval`,初始导入期间**取消设置(unset)** 它、导入完再恢复,能进一步提升速度。

### 1.5 其他写入优化

| 措施 | 说明 |
|---|---|
| **禁用 swap** | 见 [02 §3.3](02-系统准备与安装部署.md) |
| **给文件系统缓存留内存** | 堆不超过 50%,其余留给 OS page cache |
| **用自动生成的 ID** | 自定义 ID 会让 ES 额外做一次去重查询(检查该 ID 是否已存在),自动生成 ID 可跳过 |
| **更快的硬件** | SSD/NVMe;本地盘 vs 远程存储需权衡(远程存储延迟高但便于扩展) |
| **索引缓冲区** | 纯写入负载的节点,确保 `indices.memory.index_buffer_size` 足够大,给每个做重写入的分片**最多 512MB** 索引缓冲(超过这个值写入性能通常不再提升)。该设置是堆的百分比或绝对字节值,作为**所有活跃分片共享**的缓冲区;非常活跃的分片自然会占用更多 |
| **用 CCR 隔离搜索与写入** | 用跨集群复制把数据复制到独立集群供搜索,**防止搜索抢占写入资源** |
| **避免热点(hot spotting)** | 见 §4.4 |

---

## 2. 搜索速度调优

### 2.1 集群与硬件层面

| 措施 | 说明 |
|---|---|
| **给文件系统缓存留内存** | Lucene 严重依赖 OS page cache。**堆只占一半内存** |
| **Linux 上用适度的 readahead 值** | 避免 page cache 抖动(thrashing)。过大的 readahead 会预读用不到的数据,挤掉有用缓存 |
| **更快的硬件** | 搜索是 CPU + IO 双重密集 |
| **预热文件系统缓存** | 对关键索引用 `index.store.preload` 预加载文件扩展名,或用 warmer 查询 |
| **副本可能提升吞吐,但不总是** | 副本能分担搜索请求,但每次写入都要同步到副本。**写入密集场景加副本反而降低整体吞吐** |

### 2.2 搜索请求层面

| 措施 | 说明 |
|---|---|
| **用 `preference` 优化缓存利用** | 默认情况下同一用户的重复查询可能落到不同副本,导致缓存失效。用 `preference` 参数(如 `_local`、自定义 session key)把同一用户/会话的请求路由到同一分片副本,**大幅提升 shard request cache 命中率** |
| **设置默认搜索超时** | 避免个别慢查询长期占用资源 |
| **避免大量打开的 search context** | 滚动查询(scroll)会持有 search context 不释放,累积会耗尽资源。**优先用 `search_after` + PIT(point in time)** |

### 2.3 索引设计与维护

| 措施 | 说明 |
|---|---|
| **文档建模** | 用扁平结构、避免深层嵌套对象;`nested` 类型代价高 |
| **尽量少搜索字段** | 多字段搜索(尤其跨 `text` + `keyword` + 多字段)代价高。`multi_match` 的字段越多越慢 |
| **预索引数据** | 把计算结果在写入时算好存下来,而不是查询时算 |
| **标识符映射为 `keyword`** | ID 类字段用 `keyword` 而非 `text`,避免分词开销 |
| **用 `constant_keyword` 加速过滤** | 整个索引中值都相同的字段用 `constant_keyword`,过滤时几乎零成本 |
| **用 index sorting 加速合取查询** | `index.sort.field` 让相似文档物理相邻,conjunction(AND)查询可提前终止 |
| **用 `index_phrases` 加速短语查询** | 为 `text` 字段启用 `index_phrases`,把常见二元组预索引,加速短语查询(代价是索引变大) |
| **对只读索引 force merge** | `POST <index>/_forcemerge?max_num_segments=1` 减少段数。**只对不再写入的索引做**,且在低峰期 |

### 2.4 Query DSL 优化

| 措施 | 说明 |
|---|---|
| **避免脚本(script)** | 脚本查询无法利用索引结构,是逐文档执行,极慢。能用普通查询表达就不要用脚本 |
| **搜索"取整后的日期"** | 对日期做范围查询时,把值取整到天/小时,能命中 shard request cache(缓存 key 含查询内容,精确到毫秒的时间戳几乎不可能命中缓存) |

### 2.5 shard request cache 要点

- 缓存**整个分片的搜索结果**(主要是聚合结果),**只缓存 size=0 的请求**(不缓存命中文档)
- **缓存失效**:分片发生 refresh 后,该分片的缓存**整体失效**
- 可按索引/按请求启用或禁用
- **缓存 key** 包含完整请求体 → 请求中任何变化(包括时间戳)都会导致 miss
- 监控:`GET _nodes/stats/indices/request_cache`

---

## 3. 磁盘占用调优

| 措施 | 说明 |
|---|---|
| **避免索引未使用的字段** | 每个字段都占磁盘与堆 |
| **禁用不需要的特性** | `index: false`(不可搜)、`doc_values: false`(不可聚合/排序)、`norms: false`(不算相关性) |
| **不要用默认的动态字符串映射** | 默认会把字符串同时映射为 `text` + `keyword` 两个字段,**占双份空间**。显式定义 mapping 只保留需要的那个 |
| **关注分片大小** | 见 [01 §6.1](01-架构与容量规划.md) |
| **减少 `_source` 存储开销** | 用 `synthetic` source 模式(Lucene 从 doc_values 重建 `_source`),或 `_source.enabled: false`(代价:无法 reindex、无法 update、无法高亮) |
| **用 `best_compression`** | `"index.codec": "best_compression"`(DEFLATE),压缩率更高但写入/读取稍慢。适合冷数据 |
| **Force merge** | 合并段减少元数据开销。**只对只读索引、低峰期执行** |
| **Shrink index** | 减少主分片数(需先只读,且原分片数必须是新分片数的整数倍) |
| **用够用的最小数值类型** | `byte` < `short` < `integer` < `long`;能用 `integer` 就别用 `long` |
| **用 index sorting让相似文档相邻** | 提升压缩率(相似值的 delta 编码更小) |
| **文档中字段顺序保持一致** | synthetic source 与某些压缩路径下,字段顺序一致能显著提升压缩率 |
| **定义数据生命周期** | 用 ILM/DLM 把老数据降级到低成本分层或删除 |

---

## 4. 通用生产建议

### 4.1 不要返回大结果集

- 默认 `index.max_result_window` 为 **10000**,超过会报错
- 深度分页(`from` 很大)代价随深度线性增长(每个分片都要排序 `from + size` 条)
- **用 `search_after` + PIT** 做深度分页
- **用 scroll 只用于导出场景**,且注意 search context 累积
- 需要全量导出用 **PIT + search_after** 或 **切片 scroll**

### 4.2 避免超大文档

- 单个文档过大会拖慢写入、增加堆压力、放大网络传输
- `http.max_content_length` 默认 **100MB**
- 大二进制内容应存对象存储,ES 中只存引用

### 4.3 避免 mapping 爆炸(mapping explosion)

字段数量失控会撑爆集群状态(集群状态存在 master 堆上,并广播到所有节点)。

```yaml
# 索引级限制
index.mapping.total_fields.limit: 1000        # 默认 1000
index.mapping.depth.limit: 20                 # 默认 20
index.mapping.nested_fields.limit: 50         # 默认 50
index.mapping.nested_objects.limit: 10000     # 默认 10000
index.mapping.field_name_length.limit: 256    # 无默认限制时建议设置
```

**根本对策**:

- **显式定义 mapping**,关闭不需要的动态映射:`"dynamic": "strict"`(未知字段直接报错)或 `"dynamic": false`(忽略)
- 用 **flattened** 字段类型存储任意键值对(整个对象算一个字段)
- 把动态键提取到索引名或文档字段值中,而不是当成新字段

### 4.4 避免节点热点(hot spotting)

**成因**:时间序列数据用**基于时间戳或递增序列的自定义 routing / 文档 ID**,导致所有新写入集中到同一个分片(通常是最后一个)。

**后果**:该分片所在节点 CPU/IO 打满,其他节点空闲;集群无法横向扩展写入能力。

**对策**:

- **用自动生成的文档 ID**(ES 会用 hash 均匀分布)
- 不要用时间戳做 routing
- 用 ILM rollover 让写入分散到多个 backing index
- 检查:`GET _cat/shards?v` 看各分片的 `docs` 与 `store` 是否严重不均

---

# 第二部分:故障排查

## 5. 排障总入口

```console
GET _cluster/health?pretty                    # 第一手:状态、未分配分片、pending tasks
GET _cluster/allocation/explain                 # 未分配分片的原因(排障首选)
GET _cat/nodes?v&h=name,node.role,master,heap.percent,ram.percent,cpu,load_1m,disk.used_percent
GET _cat/shards?v&s=state                       # UNASSIGNED 排前面
GET _cat/allocation?v                           # 分片与磁盘分布
GET _cat/thread_pool?v&h=node_name,name,active,queue,rejected&s=rejected:desc
GET _nodes/stats/breaker                        # 断路器统计
GET /_cat/circuit_breaker/                      # 9.3+ 新增:断路器专用 cat API
GET _cat/pending_tasks?v                        # 待处理集群状态变更
GET _cluster/settings?include_defaults=true&flat_settings=true
GET _nodes/hot_threads                          # CPU 高时抓热线程
GET _tasks?detailed=true&actions=*search*       # 正在运行的任务
```

**Elasticsearch Diagnostic 工具**:官方提供 `elasticsearch-diagnostics` 脚本,一次性收集集群状态、节点统计、日志、配置等,用于提交 support case。见 `troubleshoot/elasticsearch/diagnostic.md`。

---

## 6. 集群状态 red / yellow

### 6.1 含义

| 状态 | 含义 | 影响 |
|---|---|---|
| **red** | 有未分配的**主分片** | 搜索与写入**可能失败**;数据可能已丢失 |
| **yellow** | 无未分配主分片,但有未分配**副本分片** | 可读写;**数据丢失风险上升**,性能可能下降(所有查询压在单份分片上) |

**连带影响**:

- 某些 ILM 动作要求索引为 **green** 才能执行 → yellow 会卡住 ILM
- **Kibana 要求其依赖的系统索引为 green 才能加载**,否则报 `Kibana server is not ready yet`

### 6.2 诊断

```console
GET _cluster/health?filter_path=status,*_shards
GET _cat/shards?v&s=state          # state=UNASSIGNED,prirep=p(主)/r(副本)
GET _cluster/allocation/explain     # 给出具体原因与建议动作
```

### 6.3 处置矩阵

| 根因 | 判断依据 | 处置 |
|---|---|---|
| **单节点集群配了副本** | `_cat/nodes` 只有 1 个节点,`number_of_replicas >= 1` | 加节点,或把副本数降到 0(单节点无法容错) |
| **节点丢失** | `_cat/nodes` 少了节点;日志有 node left | 恢复节点。⚠️ 手工重启节点会造成**临时的不健康状态**直到节点恢复 |
| **节点过载/GC 长暂停** | 日志有 repeated messages about nodes leaving and rejoining;OOM 或密集搜索导致的高内存 | 见 §7 JVM 内存压力。可用 `POST _cluster/reroute` 手工干预 |
| **网络问题** | 日志反复出现节点离开与重新加入;分片失去同步 | 检查网络设备是否主动断开长连接;调 `net.ipv4.tcp_retries2` |
| **分配设置限制** | `_cluster/settings` 中有 `cluster.routing.allocation.*` 覆盖 | 见 §6.4 |
| **副本无处安放** | allocation explain 报副本不能与主分片同节点,且无其他数据节点 | 加同层数据节点,或降低 `index.number_of_replicas`(**建议至少保留 1 副本以保 HA**) |
| **磁盘空间不足** | `_cat/allocation` 显示 disk 使用率超水位线 | 见 §6.5 |
| **分配被禁用** | 设置中有 `cluster.routing.allocation.enable` 非默认值 | 见 §6.6 |
| **JVM 内存压力** | 断路器阻止了分配 | 见 §7 |
| **主分片数据丢失** | allocation explain 报 **`no_valid_shard_copy`** | 见 §6.7 |

### 6.4 检查与修复分配设置

三处可能限制分配:

- **索引级分片设置**(`index.routing.allocation.*`)
- **集群级分配过滤**(`cluster.routing.allocation.{include,require,exclude}.*`)
- **集群级分配感知**(`cluster.routing.allocation.awareness.*`)

用 update index settings API 与 cluster update settings API 修改。

```console
// 典型残留:维护后忘记清理排除项
PUT /_cluster/settings
{
  "persistent": {
    "cluster.routing.allocation.exclude._name": null
  }
}
```

### 6.5 释放或增加磁盘空间

```console
GET _cat/allocation?v=true&h=node,shards,disk.*
```

选项:

- 升级节点扩容磁盘
- 增加节点
- **删除无用索引**释放空间
- 用 ILM:更新策略改用**可搜索快照**,或加 **delete 阶段**
- 不再需要搜索的数据 → 用**快照**存到集群外
- 不再写入的索引 → **force merge**(或 ILM 的 force merge 动作)合并段
- 只读索引 → **shrink**(或 ILM 的 shrink 动作)减少主分片数
- **大容量磁盘节点** → 提高 low watermark 或改用显式字节值:

```console
PUT _cluster/settings
{
  "persistent": {
    "cluster.routing.allocation.disk.watermark.low": "90%",
    "cluster.routing.allocation.disk.watermark.high": "95%"
  }
}
```

### 6.6 重新启用分片分配

```console
// 检查是否被限制(会显示 persistent 或 transient 层对默认值的覆盖)
GET /_cluster/settings?flat_settings=true&filter_path=**.routing.allocation.enable

// 恢复
PUT /_cluster/settings
{
  "persistent": { "cluster.routing.allocation.enable": null }
}
```

### 6.7 主分片数据丢失的四种处置(按优先级)

allocation explain 报 `no_valid_shard_copy` 时:

1. **从快照恢复**缺失数据 ✅ 首选
2. **从原始数据源重新写入**缺失数据 ✅ 次选
3. **接受索引级数据丢失**:`DELETE <index>`
4. **接受分片级数据丢失**:执行 cluster reroute 的 `allocate_stale_primary` 或 `allocate_empty_primary`,带 `accept_data_loss: true`

```console
POST _cluster/reroute?explain=true
{
  "commands": [{
    "allocate_empty_primary": {
      "index": "my-index",
      "shard": 0,
      "node": "node-1",
      "accept_data_loss": true
    }
  }]
}
```

> ⚠️ **第 4 项只在节点恢复已完全无望时使用。** 这会分配一个**空主分片**;若原节点后来重新加入集群,ES 会用这个新的空分片**覆盖**它的主分片,造成数据丢失。
>
> `allocate_stale_primary` 用某个可能已过期的副本提升为主(数据可能不是最新);`allocate_empty_primary` 直接建空分片(数据全丢)。

---

## 7. JVM 内存压力过高

### 7.1 诊断

```console
// 查看各节点 old gen 使用率
GET _nodes/stats?filter_path=nodes.*.name,nodes.*.jvm.mem.pools.old
```

> ECH/ECE 在部署概览页为每个节点提供 **JVM 内存压力指示器**,达到 **75%** 时变红。

**GC 日志基准(健康值)**:

| GC 类型 | 单次完成时间 | 频率 |
|---|---|---|
| **Young GC** | **< 50ms** | 约每 10 秒一次 |
| **Old GC** | **< 1s** | 每 10 分钟不超过一次 |

超出即表示内存压力。GC 日志中的事件会说明 ES 花了多长时间做 GC —— 例如某条日志表示 ES 在过去 40 秒中有 21 秒(超过 50%)在做垃圾回收。

**抓堆 dump**:OOM 时自动 dump 到数据目录(路径由 `-XX:HeapDumpPath` 控制)。

> 提交堆 dump 给 Elastic 支持时的注意事项:
> - 授予 Elastic 在 support case 中审阅上传堆 dump 的写权限
> - **仅在获得必要的业务审批后**分享该文件 —— 它可能包含私密信息。文件按 Elastic 隐私声明处理
> - 通过安全的 Support Portal 分享;文件过大可在 support case 中申请安全 URL
> - **同时分享相同时间段的 GC 日志**

### 7.2 处置

**先查设置类问题**:

| 检查 | 做法 |
|---|---|
| **swap 是否关闭** | `GET _nodes?filter_path=**.mlockall`;`swapon --show` |
| **压缩指针(compressed OOPs)是否启用** | 日志中找 `compressed ordinary object pointers [true]`;或 `GET _nodes/_all/jvm` 看 `jvm.using_compressed_ordinary_object_pointers`。堆超过 ~26GB 会失去压缩指针,**实际可用内存反而下降** |
| **堆是否设得过大** | 超过物理内存 50% → 挤占文件系统缓存,GC 暂停变长 |
| **`Xms` 是否等于 `Xmx`** | 不等会导致堆 resize 暂停 |

**再查负载类问题**:

-  fielddata 缓存过大 → `GET _cat/fielddata?v`;必要时 `POST _cache/clear?fielddata=true`
-  分片数过多 → 每个分片都有固定堆开销。见 [01 §6.1](01-架构与容量规划.md)
-  字段数过多 → 每段每字段都有堆开销
-  聚合/排序占用 → 检查断路器统计
-  搜索并发过高 → 检查线程池 queue 与 rejected

**结构性解法**:

- 加数据节点横向扩展
- 增大堆(但不超过 50% 与 ~26GB)
- 减少分片数(force merge / shrink / ILM 调 rollover 阈值)
- 把冷数据迁到 warm/cold/frozen 层
- 用可搜索快照卸载本地存储与堆压力

### 7.3 监控建议

- **(推荐)启用 AutoOps**
- 启用 logs and metrics → Kibana 的 Stack Monitoring 页面可见;可启用 **JVM memory threshold alert** 通过邮件告警
- 部署菜单的 **Performance** 页面有内存压力排障图表

---

## 8. 请求被拒绝(rejected requests)

### 8.1 症状

- API 响应体返回 `es_rejected_execution_exception` 错误
- 错误日志中出现 `EsRejectedExecutionException`
- HTTP 状态码 **429**

### 8.2 诊断三步

```console
// 1) 检查线程池
GET /_cat/thread_pool?v=true&h=id,name,queue,active,rejected,completed
```

```console
// 2) 检查断路器
GET /_nodes/stats/breaker
```

```console
// 3) 分析写入压力(indexing pressure)
GET /_nodes/stats/indexing_pressure
```

> ⚠️ indexing pressure 统计是**从节点启动开始累计**的,判断趋势要看增量而非绝对值。

**写入压力拒绝的日志特征**:

```
Caused by: org.elasticsearch.common.util.concurrent.EsRejectedExecutionException:
rejected execution of primary operation
[coordinating_and_primary_bytes=XXXXX, replica_bytes=XXXXX, all_bytes=XXXXX,
 coordinating_operation_bytes=XXXXX, max_coordinating_and_primary_bytes=XXXXX]
```

### 8.3 常见根因

- **积压任务(backlogged tasks)过多**
- **Bulk index 的 size 设得太大**
- **搜索响应体过大**
- **使用 `semantic_text` 字段类型**(9.1+):批量索引大文档时,若批次可能导致 OOM,会触发拒绝

### 8.4 处置

**先解决高 CPU 与内存使用**(§7)。

**`semantic_text` 写入拒绝的专项处置**(日志中表现为 `InferenceException`):

1. **减小索引请求的文档批次大小**
2. 若减小批次仍无效 → **扩容机器资源**
3. **最后手段**:调整集群设置 `indexing_pressure.memory.coordinating.limit`(默认是**堆的 10%**)。提高该上限允许协调操作在触发拒绝前使用更多内存。
   > ⚠️ 只在穷尽其他选项后考虑。**设得太高会有集群 OOM 风险**。**该变更需要重启集群才能生效。**
   > 📌 Serverless 中不可用。

---

## 9. 断路器错误(circuit breaker)

### 9.1 症状

```js
{
  "error": {
    "type": "circuit_breaker_exception",
    "reason": "[parent] Data too large, data for [<http_request>] would be [123848638/118.1mb], which is larger than the limit of [123273216/117.5mb], real usage: [120182112/114.6mb], new bytes reserved: [3666526/3.4mb]",
    "bytes_wanted": 123848638,
    "bytes_limit": 123273216,
    "durability": "TRANSIENT"
  },
  "status": 429
}
```

> 断路器是**保护机制**:在真正 OOM 之前主动拒绝请求。看到断路器错误说明**内存确实不够**,不要简单调大限制。

### 9.2 断路器类型

| 名称 | 保护对象 |
|---|---|
| `parent` | 所有子断路器的总内存上限 |
| `request` | 单个请求级别的数据结构(如聚合) |
| `fielddata` | fielddata 缓存加载 |
| `in_flight_requests` | 传输层正在处理的请求 |
| `accounting` | Lucene 段的内存占用 |
| `eql_sequence` / `script` 等 | 特定功能 |

### 9.3 诊断

```console
GET /_nodes/stats/breaker
```

返回字段含义:

- **estimated_size** — 该操作估算使用的内存
- **limit_size** — 断路器的内存上限
- **tripped** — 自节点启动以来断路器被触发并**阻止 OOM** 的总次数
- **overhead** — 一个常数因子,所有估算值乘以它得到最终估算

**9.3+ 新增专用 API**:

```console
GET /_cat/circuit_breaker/
```

返回:断路器名称(如 `request`、`fielddata`、`in_flight_requests`)、所在节点 ID、当前估算使用内存、配置的上限、被触发总次数、应用到估算的 overhead 因子。

### 9.4 处置

- `tripped` 持续增长 → 内存确实不足,优先**扩容/加节点/减负载**
- `fielddata` 触发 → 检查是否在对 `text` 字段做聚合/排序(应该用 `keyword` 子字段);清理 `POST _cache/clear?fielddata=true`
- `request` 触发 → 检查是否有超大聚合(高基数 terms、深 buckets);加 `terminate_after` 或缩小时间范围
- `in_flight_requests` 触发 → 客户端并发过高或 bulk 请求过大
- `parent` 触发 → 整体堆压力,见 §7
- ⚠️ **不要轻易调大断路器限制** —— 那只是把 429 换成真正的 OOM 与节点崩溃

---

## 10. 未分配分片(unassigned shards)

```console
// 核心排障工具:给出具体原因
GET _cluster/allocation/explain
{
  "index": "my-index",
  "shard": 0,
  "primary": true
}
```

常见 `unassigned_info.reason`:

| reason | 含义 | 处置 |
|---|---|---|
| `INDEX_CREATED` | 索引刚创建,分片还没分配完 | 等待 |
| `CLUSTER_RECOVERED` | 集群恢复中 | 等待 |
| `INDEX_REOPENED` | 索引被重新打开 | 等待 |
| `DANGLING_INDEX_IMPORTED` | 导入了 dangling index | 检查 |
| `NEW_INDEX_RESTORED` | 从快照恢复的新索引 | 等待 |
| `EXISTING_INDEX_RESTORED` | 恢复已存在的索引 | 等待 |
| `REPLICA_ADDED` | 新增副本 | 等待 |
| **`ALLOCATION_FAILED`** | 分配尝试失败(超过 `index.allocation.max_retries`,默认 5) | 查日志找根因,修复后 `POST _cluster/reroute?retry_failed=true` |
| **`NODE_LEFT`** | 持有该分片的节点离开 | 等节点回来,或等 `delayed_timeout` 后重新分配 |
| `REROUTE_CANCELLED` | 重路由被取消 | 检查 |
| **`REINITIALIZED`** | 分片正在重新初始化 | 等待 |
| `REALLOCATED_REPLICA` | 副本被重新分配 | 等待 |
| `PRIMARY_FAILED` | 主分片失败 | 查日志 |

---

## 11. 其他常见故障速查

| 症状 | 入口文档 | 关键动作 |
|---|---|---|
| **磁盘水位线报错** | `fix-watermark-errors.md` | 见 [04 §6](04-集群日常运维.md) |
| **数据节点磁盘满** | `fix-data-node-out-of-disk.md` | 释放空间 / 扩容 / 调水位线 |
| **master 节点磁盘满** | `fix-master-node-out-of-disk.md` | ⚠️ master 磁盘满会导致集群状态无法持久化,**优先级最高** |
| **所有分片失败(all shards failed)** | `all-shards-failed.md` | 查 `_shards.failures` 中的具体原因 |
| **集群不稳定(节点反复进出)** | `troubleshooting-unstable-cluster.md`(22KB) | GC 暂停、磁盘 IO、网络抖动、数据路径健康检查失败 |
| **集群不均衡** | `troubleshooting-unbalanced-cluster.md` | 检查 allocation awareness、分片数、节点容量差异 |
| **发现/组网失败** | `discovery-troubleshooting.md` | `discovery.seed_hosts` 配置、9300 端口连通性、`cluster.name` 一致性 |
| **分片容量问题** | `troubleshooting-shards-capacity-issues.md` | 每节点分片限制(非冻结 1000 / 冻结 3000) |
| **提高集群分片限制** | `increase-cluster-shard-limit.md` | `cluster.max_shards_per_node` |
| **提高单索引分片限制** | `increase-shard-limit.md` | `index.max_shards_per_node` |
| **数据损坏** | `corruption-troubleshooting.md` | 从快照恢复;检查磁盘硬件 |
| **快照反复失败** | `repeated-snapshot-failures.md` | 仓库连通性、权限、并发限制 |
| **仓库损坏/无效/未知** | `diagnosing-corrupted-repositories.md`、`diagnosing-invalid-repositories.md`、`diagnosing-unknown-repositories.md` | 见 [05 §4.4](05-数据生命周期与备份恢复.md) 仓库使用铁律 |
| **从快照恢复失败** | `restore-from-snapshot.md` | 索引是否已关闭、版本兼容性、磁盘空间 |
| **ILM 错误** | `index-lifecycle-management-errors.md` | `GET <index>/_ilm/explain` 看 step 与 failure |
| **ILM 未启动** | `start-ilm.md` | `GET _ilm/status`;`POST _ilm/start` |
| **数据生命周期问题** | `data-lifecycle.md` | DLM 配置与 poll interval |
| **frozen 层转换失败** | `data-stream-frozen-transition.md` | 快照仓库可用性、可搜索快照配置 |
| **mapping 爆炸** | `mapping-explosion.md` | 见 §4.3 |
| **热点(hotspotting)** | `hotspotting.md` | 见 §4.4 |
| **任务队列积压** | `task-queue-backlog.md` | 线程池与并发控制 |
| **高 CPU** | `high-cpu-usage.md` | `GET _nodes/hot_threads`;`GET _tasks?detailed=true` |
| **搜索问题** | `troubleshooting-searches.md` | Profile API |
| **搜索相关性差** | `troubleshooting-search-relevance.md` | 分析器、mapping、评分 |
| **ingest pipeline 问题** | `troubleshoot-ingest-pipelines.md` | `POST _ingest/pipeline/<id>/_simulate` |
| **transform 问题** | `transform-troubleshooting.md` | 检查 transform 状态与 checkpoint |
| **watcher 问题** | `watcher-troubleshooting.md` | — |
| **监控自身的问题** | `monitoring-troubleshooting.md` | 采集链路 |
| **安全问题** | `security/*.md`(SAML、Kerberos、SSL handshake、证书路径、角色、内部服务器错误等 12 篇) | 见 [03 章](03-配置与安全加固.md) |
| **客户端问题** | `clients.md` | 连接池、超时、版本兼容 |
| **远程集群问题** | `remote-clusters.md` | 9300 连通性、API key/证书模式 |
| **无法解析响应体** | `unable-to-parse-response-body.md` | 版本不匹配 |
| **字段类型解析失败** | `failed-to-parse-field-of-type.md` | mapping 冲突 |
| **日期时间戳问题** | `fix-date-timestamps.md` | 格式与时区 |
| **无法获取节点 fs 统计** | `unable-to-retrieve-node-fs-stats.md` | 磁盘/挂载问题 |
| **基于文件的恢复** | `file-based-recovery.md` | 恢复源不可用时的回退 |

---

## 12. 故障应急优先级

遇到生产故障时按此顺序处置:

```
1. 保命:确认数据是否还在丢失
   └─ red 状态 + no_valid_shard_copy → 立即停止写入,评估从快照恢复

2. 止血:防止扩散
   └─ 磁盘接近 flood_stage → 立即释放空间(删旧索引最快)
   └─ master 节点磁盘满 → 最高优先级处理
   └─ 断路器频繁触发 → 降低客户端并发/请求大小

3. 定位:用工具而非猜测
   └─ GET _cluster/health
   └─ GET _cluster/allocation/explain
   └─ GET _nodes/hot_threads
   └─ 查 elasticsearch.log 与 GC 日志

4. 恢复:按根因处置
   └─ 见 §6–§11 的对应矩阵

5. 复盘:
   └─ 是否缺少告警?
   └─ 备份是否可用?(未演练的恢复流程等于没有)
   └─ 容量规划是否需要调整?
```

> ⚠️ **反模式**:一遇到问题就重启全部节点。这会触发大规模分片恢复,把可控问题变成雪崩。**先禁用分配(`cluster.routing.allocation.enable: primaries`),再动手。**
