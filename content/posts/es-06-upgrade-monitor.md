---
title: "06 · 升级与监控"
date: 2026-12-02T15:00:00+08:00
draft: false
description: "升级路径与规划、滚动升级、归档设置、9.x 破坏性变更要点、监控体系、日志管理、告警建议。"
tags: ["Elasticsearch", "升级", "监控"]
series: "Elasticsearch 9.5.7 运维"
---

> 整理自 Elastic 官方文档 elastic/docs-content + elastic/elasticsearch 仓库原文（220+ 篇），整理日期 2026-12-02，版本基线 Elasticsearch 9.5.7（2026-11-23）。
>
> **本系列（Elasticsearch 9.5.7 运维）**：[01 架构与容量规划](/posts/es-01-arch-capacity/) · [02 系统准备与安装部署](/posts/es-02-install/) · [03 配置与安全加固](/posts/es-03-config-security/) · [04 集群日常运维](/posts/es-04-daily-ops/) · [05 数据生命周期与备份恢复](/posts/es-05-lifecycle-backup/) · [06 升级与监控](/posts/es-06-upgrade-monitor/) · [07 性能调优与故障排查](/posts/es-07-perf-troubleshoot/) · [08 命令与 API 速查](/posts/es-08-cli-api/)


> 来源:`deploy-manage/upgrade/*`、`deploy-manage/monitor/*`、`elastic/elasticsearch` 仓库 `docs/release-notes/breaking-changes.md`

---

## 1. 升级路径

### 1.1 核心规则

> **只能升级到发布日期晚于当前版本的版本。** 升级到发布日期早于当前版本的版本**不受支持**,即使版本号更高。

| 示例 | 是否允许 | 原因 |
|---|:-:|---|
| 9.0.4 → 9.1.0 | ✅ | 9.1.0 发布日期晚于 9.0.4 |
| 9.0.5 → 9.1.0 | ❌ | 9.1.0 发布日期**早于** 9.0.5 → 需等 9.1.1 发布 |
| 9.0.5 → 9.1.1 | ✅ | 9.1.1 晚于 9.0.5 |

这叫 **out-of-order releases**(乱序发布)问题:补丁版本可能在更低的 minor 线上继续发布,导致版本号高但发布时间早。

### 1.2 从 8.x 升级

| 目标版本 | 要求的起始版本 |
|---|---|
| **9.0.x** | **8.18.x** |
| **9.1.0 及以后** | **8.19.x**(8.x 系列的最后一个 minor) |

> 8.19 是 8.x 的最后一个 minor,但 **8.18 与 9.0 是同期发布的**,因此专门开通了 8.18.x ↔ 9.0.x 的支持升级路径。这个兼容性同样适用于其他特性与客户端。
>
> 若从更早的 8.x 升级到当前 9.x,**先升级到最新的 8.19**。

### 1.3 从 7.17 升级

需要**两次大版本升级**:

```
7.17  →  8.19  →  9.x
```

替代方案:**迁移数据到新集群**(而非原地升级)。

> ⚠️ 迁移方式优先转移**用户与应用数据**,会**留下** Kibana 数据、系统索引,以及其他通常属于升级过程一部分的 Elastic Stack 特性数据。

### 1.4 升级期间的可用性

| 组件 | 可用性 |
|---|---|
| **Elasticsearch** | ✅ 支持**滚动升级**,节点逐个升级。若集群遵循 HA 最佳实践(副本索引 + 跨多可用区分布节点),**整个升级过程应保持可用** |
| **Kibana** | ❌ **需要停机**。升级前必须关闭所有运行中的实例 |

### 1.5 组件升级顺序

```
1. Elasticsearch
2. Kibana(必须与 Elasticsearch 版本保持一致)
3. Beats 与 Elastic APM(如使用)
4. Ingest 工具(Elastic Agent、Logstash 等)与 Elasticsearch 客户端库
```

**Ingest 工具与客户端的兼容性**:

- **8.19 的 Elastic Agent、Beats、Logstash 与所有 9.x 版本的 Elasticsearch 兼容** —— 便于灵活安排升级时间
- **8.x 的 Elasticsearch 客户端默认与 9.x 兼容**,通过 **REST API compatibility** 模式维持兼容

### 1.6 完整升级计划示例(从 8.x 到 9.x)

1. 把 Elasticsearch 与 Kibana 升级到**最新的 8.19 版本**(大版本升级的前置要求)
2. 把所有 ingest 组件升级到**最新的 8.19 版本**(否则与 9.x 的 ES 不兼容)
3. 执行所有**准备步骤**,用 **Upgrade Assistant** 确认集群已就绪
4. 把 Elasticsearch 与 Kibana 升级到 9.x

---

## 2. 升级前规划

### 2.1 时间与人力

- 升级耗时取决于配置与集群规模:**可能几分钟,也可能几小时**;复杂环境可能**需要几周或更长**
- 考虑向 Elastic 开 **support case** 告知系统变更
- 在组织内安排**系统维护窗口**
- **尽可能在非生产环境测试**整个升级过程

### 2.2 组件清单(component inventory)

必须逐项盘点:

- Elasticsearch
- Elasticsearch Hadoop
- **Elasticsearch 插件**(版本必须与 ES 严格匹配)
- Elasticsearch 客户端(各语言)
- Logstash 及 **Logstash 插件**
- Beats 模块
- APM server
- Elastic Agent
- Fleet
- Security
- 浏览器
- 外部服务(Kafka 等)

### 2.3 非生产环境必测项

- Enrichment 信息
- 插件
- Mapping
- ILM
- SLM
- 索引模板
- ML 作业
- 入站样本数据
- 真实数据
- 性能
- 出站集成
- 仪表板
- 告警
- 认证

### 2.4 大版本升级必做

- 阅读目标版本的 **breaking changes** 与 **deprecations**
- 运行 **Upgrade Assistant**(Kibana 中,或 `_migration/deprecations` API)
- 处理所有 **critical** 级别的弃用项
- **拍一次完整快照**(升级失败时的唯一可靠回退手段)
- 备份所有节点配置文件

---

## 3. 滚动升级 Elasticsearch

> 支持两种方式:**滚动重启(推荐)** 与 **全量重启**。

### 3.1 节点升级顺序(必须遵守)

```
1. data 节点 —— 按分层从冷到热,逐层升级:
   1.1  data_frozen 层
   1.2  data_cold 层
   1.3  data_warm 层
   1.4  data_hot 层
   1.5  其他 data 节点(如 data_content 层,以及不属于任何分层的 data 节点)

2. 所有既非 master-eligible 也非 data 的节点(组内顺序不重要):
   - ml(机器学习)
   - ingest
   - 专职协调节点(coordinating-only)
   - transform
   - remote_cluster_client

3. master 与 voting_only master-eligible 节点 —— 最后升级
```

**为什么是这个顺序**:

- 升级过程中**所有节点都能加入集群**
- **已升级的节点可以加入运行旧版本 master 的集群**,但**旧版本节点不总能加入已升级 master 的集群**
- 内置插件(如 transform)在升级期间可以继续无错处理数据

确认某层节点是否全部升级完成:

```console
GET /_nodes/data_frozen:true/_none
```

### 3.2 单节点升级流程(对每个节点重复)

```console
// 1.(可选,推荐)禁用分片分配
//    关闭数据节点时,分配过程会等待 index.unassigned.node_left.delayed_timeout
//    (默认 1 分钟)才开始把该节点上的分片复制到其他节点,这会产生大量 I/O。
//    因为节点马上就要重启,这些 I/O 是不必要的。禁用副本分配可以避免和时钟赛跑。
PUT _cluster/settings
{
  "persistent": { "cluster.routing.allocation.enable": "primaries" }
}
```

```console
// 2.(可选)停止非必要写入并 flush
POST /_flush
```

```console
// 3.(可选)暂停 ML 与 transform
POST _ml/set_upgrade_mode?enabled=true
```

> 两种选择:
> - **upgrade mode**(推荐):禁用 upgrade mode 后,作业会用**自动保存的最后一个模型状态**恢复。这避免了升级期间管理活跃作业的开销,**比显式停止 transform 和关闭作业更快**。
> - **停止所有 transform 并关闭所有作业**:保存关闭时刻的模型状态,升级后重开作业用的是完全相同的模型。但**保存最新模型状态更慢**,作业多或模型状态大时尤其明显。

```sh
# 4. 关闭单个节点
sudo systemctl stop elasticsearch.service     # systemd
sudo -i service elasticsearch stop            # SysV init
```

```sh
# 5. 升级
# 包安装:用 rpm / dpkg 装新包。所有文件装到 OS 的合适位置,
#        Elasticsearch 配置文件不会被覆盖
sudo dnf install --enablerepo=elasticsearch elasticsearch
# 或 sudo dpkg -i elasticsearch-<NEW_VER>-amd64.deb
```

**归档安装的升级(四步,顺序关键)**:

1. 把 zip 或 tarball 解压到一个**新目录**。**如果你没有使用外部的 `config` 和 `data` 目录,这一步至关重要**
2. 设置 `ES_PATH_CONF` 环境变量,指定外部 `config` 目录与 `jvm.options` 文件的位置。**若未使用外部 config 目录,需把旧配置拷到新安装**
3. 在 `config/elasticsearch.yml` 中把 `path.data` 指向外部数据目录。**若未使用外部 data 目录,需把旧数据目录拷到新安装**
4. 在 `config/elasticsearch.yml` 中把 `path.logs` 指向想存日志的位置。**若不指定,日志会存在你解压归档的那个目录里**

**升级期间的四条配置纪律**:

- **滚动升级时 `elasticsearch.yml` 中保持 `cluster.initial_master_nodes` 未设置**。每个升级后的节点都是加入**已有集群**,不需要集群引导。但**每个节点都必须配置 `discovery.seed_hosts` 或 `discovery.seed_providers`**
- ES 在 `jvm.options` 中附带其**推荐的 JVM 设置**,这些设置**可能跨版本变化**。确保把你的覆盖项拷到新版本的 `jvm.options.d` 文件中,**避免漂移(drift)**
- ES 在 `log4j2.properties` 中附带**推荐的日志设置**,同样可能跨版本变化。确保把覆盖项拷到新版本的文件中,避免漂移
- **避免节点间 OS 级系统设置漂移**。最容易发生在新增或重建节点、且 OS 不是从前一台复制的场景

```sh
# 6. 启动节点
sudo systemctl start elasticsearch.service
```

```console
// 7. 对数据节点:节点加入集群后,移除分配限制以启用分片分配并开始使用该节点
PUT _cluster/settings
{
  "persistent": { "cluster.routing.allocation.enable": null }
}
```

```console
// 8. 等待集群恢复 green 再动下一个节点
GET _cluster/health
```

```console
// 9. 若停止了写入,recovery 完成后即可安全恢复写入

// 10. 全部节点完成后,恢复 ML 作业
POST _ml/set_upgrade_mode?enabled=false
```

验证所有节点的版本与启动时间:

```console
GET _cat/nodes?v=true&h=name,ip,role,master,version,uptime&s=uptime
```

### 3.3 升级后:配置集群状态加密(9.5+ 相关)

> **原本创建于 9.5 之前版本的集群**,需要在**每个节点上手工配置集群状态加密(cluster state encryption)密码**。

这是使用"在集群状态中存储敏感值"的功能所必需的,例如 **ES|QL data federation**(用此加密保护外部数据源的凭据)。升级后若还没配置,需要补上。

### 3.4 Docker 升级

准备:

- **升级前务必备份数据**,生产环境尤其如此
- 阅读新版本的 release notes,了解 breaking changes 与升级前后需要执行的动作
- 用自定义插件或配置时,确认与新版本兼容,必要时重新应用
- 集群场景需仔细规划升级过程以最小化停机并保证稳定性 —— 通常采用**滚动升级策略**
- 用 `docker-compose.yml` 时,**记得更新配置文件或环境变量中的目标版本**

执行:更新镜像 tag → 逐个容器 `docker-compose down` / `up -d`(或 `docker stop` / `docker run` 新版本),中间按 §3.2 禁用/恢复分片分配。

---

## 4. 归档设置(archived settings)

升级到新版本后,不再被识别的设置会被**归档**(前缀 `archived.`),而不是直接报错。

### 4.1 归档的集群设置

```console
// 检查是否存在归档的集群设置
GET _cluster/settings?flat_settings=true&filter_path=persistent.archived*
```

> ⚠️ ES **不会归档 transient 集群设置,也不会归档 `elasticsearch.yml` 中的设置**。若节点在 `elasticsearch.yml` 中含不支持的设置,**启动时会直接报错**。

### 4.2 归档的索引设置

- 归档的索引设置**不影响索引的配置或大多数索引操作**(如写入、搜索)
- ⚠️ 但在**配置该索引的其他设置之前必须先移除它们**,例如设置 `index.hidden`

```console
// 列出含归档设置的索引(返回空对象 { } 表示没有)
GET /*/_settings?flat_settings=true&filter_path=**.archived*

// 清除归档设置
PUT /my-index/_settings
{
  "archived.*": null
}
```

---

## 5. 9.x 破坏性变更要点(运维相关)

### 5.1 9.0.0

| 领域 | 变更 |
|---|---|
| **Allocation** | 提高分片均衡器的最小阈值;**移除 `cluster.routing.allocation.disk.watermark.enable_for_single_data_node` 设置**;`/_cluster/reroute` 响应中不再包含集群状态 |
| **Indices APIs** | **移除读取 frozen indices 的能力**;**移除 `_unfreeze` REST 端点**;bulk API 对 actions 采用更严格的解析;alias API 移除已废弃的 local 属性 |
| **认证** | LDAP / AD realm 中配置了 bind DN 但无对应 bind password → **阻止节点启动** |
| **集群协调** | 移除 `discovery.type` 的不受支持遗留值 |
| **Infra/Core** | **超时改为返回 429 而非 5xx**;`ByteSizeUnit` 限制为 2 位小数 |
| **聚合** | 移除 date histogram 的 boolean 支持 |
| **分析** | Snowball 词干提取器升级;`german2` 成为 `german` snowball 的别名;`persian` 分析器默认带词干提取;Nori 韩语词典更新 |
| **EQL** | `allow_partial_search_results` 默认改为 `true` |
| **Extract&Transform** | Connector API 限制为 `manage` / `monitor_connector` 权限 |
| **高亮** | 移除已废弃的 `force_source` 高亮参数 |
| **组件** | **Enterprise Search 自 9.0.0 起不再提供**(需按官方指南从 8.x 迁移) |

### 5.2 9.1.0

**`discovery-ec2` 插件迁移到 AWS SDK v2**(AWS 计划在 ES 8.19 支持期结束前弃用 SDK v1)。行为变化影响配置:

- AWS SDK v2 **不支持 EC2 IMDSv1 协议**
- **不支持** `aws.secretKey` 与 `com.amazonaws.sdk.ec2MetadataServiceEndpointOverride` 系统属性
- **不允许**在 HTTP 与 HTTPS 之间选择 → `discovery.ec2.protocol` 设置**不再生效**
- **不接受**只有 access key 而无 secret key(或反之)

处置:

- 用 IMDS 获取可用区或凭据 → 确保支持 **IMDSv2**
- 停用 `aws.secretKey` 与 `com.amazonaws.sdk.ec2MetadataServiceEndpointOverride`
- 要用不安全的 HTTP 访问 EC2 API → 把 `discovery.ec2.endpoint` 设为以 `http://` 开头的 URL
- `discovery.ec2.access_key` 与 `discovery.ec2.secret_key` **要么都配,要么都不配**

### 5.3 9.2.0

| 领域 | 变更 |
|---|---|
| **Ingest Node** | Simulate API 对无效 processor 返回 **400**(而非其他) |
| **Mapping** | index mode 为 **LogsDB 或 TSDB** 时,`text` 字段**不再启用 norms** |
| **向量搜索** | 新索引默认启用 **`exclude_source_vectors`** |

### 5.4 9.3.0

| 领域 | 变更 |
|---|---|
| **Mapping** | 为 normalized keyword 实现**原生 synthetic source** |
| **Search** | `_fleet/_fleet_msearch` 与 `_fleet/_fleet_search` **禁用跨集群功能** |

### 5.5 9.4.0

| 领域 | 变更 |
|---|---|
| **ILM** | downsample 动作**默认不再 force merge**(见 [05 章 §2.5](05-数据生命周期与备份恢复.md))。依赖此行为需更新策略:加 force merge 动作,或设 `force_merge_index: true` |
| **Mapping** | **OTLP 端点默认使用 exponential_histograms** |
| **TSDB** | **时序模式索引禁用 sequence numbers**(序列号在 metrics 应用中存储占比很高,OTLP 场景可达 30%)。不再需要复制时会被裁剪,提升存储效率并降低段合并开销。<br>⚠️ **副作用:乐观并发控制(OCC)不再适用于这些索引** —— 用 `if_seq_no` 的 index/update/delete 操作会**报错** |

### 5.6 9.5.0

| 领域 | 变更 |
|---|---|
| **CCS** | 正确处理远程集群排除项的**顺序**:排除项影响**它之前**列出的目标,对之后的目标无影响 |
| **ES\|QL** | FUSE 的 passthrough 列改用 `FIRST` 重新接线 |
| **TSDB** | 数据流 rollover 后,把 `index.look_ahead_time` 从 **30 分钟降到 9 分钟**,让多数写入流量更快路由到新 backing index。<br>⚠️ **副作用:`@timestamp` 超过未来 9 分钟的文档会被拒绝**(超出前视窗口)。<br>要回退:在数据流的 composable 或 component 模板中把 `index.look_ahead_time` 设为更大的值 |
| **快照** | 支持**更改默认快照仓库** |

> **标准数据流 vs TSDS 的 rollover 差异**:标准数据流 rollover 后写入流量直接路由到新 backing index(设置/mapping 变更立即生效,旧索引不再接收新数据)。TSDS 中所有 backing indices 都可能是写入索引(按 `@timestamp` 路由),因此 rollover 后存在最长 `index.look_ahead_time` 的延迟。

### 5.7 其他版本

9.5.7 与 9.4.10 等补丁版本标注为"含安全修复"。完整清单见 `_sources/_ref/breaking-changes.md` 或官方 [release notes](https://www.elastic.co/docs/release-notes/elasticsearch)。

---

## 6. 监控体系

### 6.1 三条路径

| 方案 | 说明 | 适用 |
|---|---|---|
| **AutoOps**(官方推荐) | Elastic 托管的智能运维:自动收集指标、事件、健康评估,提供集群/索引/节点/分片视图、模板优化器、通知 | 允许向 Elastic 发送数据的场景 |
| **Stack Monitoring** | 自建监控集群 + Kibana Stack Monitoring 页面 | 完全自主可控,数据不出内网 |
| **指标 + 日志外送** | 用 Elastic Agent / Metricbeat 采集,送到 Prometheus 或自有可观测性平台 | 已有监控体系 |

### 6.2 Stack Monitoring 采集方式

| 方式 | 状态 |
|---|---|
| **Elastic Agent**(推荐) | 现代方式 |
| **Metricbeat** | 现代方式 |
| **Filebeat**(采集日志数据) | 现代方式 |
| **Legacy collection methods**(internal collectors / HTTP exporter / local exporter) | 遗留,**不推荐新部署使用** |

**生产环境的正确架构**(`es-self-monitoring-prod.md`):

1. **建立独立的监控集群与 Kibana 实例** —— ⚠️ **不要监控集群自己监控自己**
2. 被监控集群把数据发送到监控集群
3. 配置 Kibana 从监控集群检索并展示监控数据

### 6.3 集群健康与性能指标

关键 API:

```console
GET _cluster/health?pretty
GET _cluster/stats
GET _nodes/stats
GET _cat/health?v
GET _cat/nodes?v
GET _cat/thread_pool?v&h=node_name,name,active,queue,rejected
GET _cat/pending_tasks?v
```

**查询活动**(`monitor/query-activity.md`):追踪正在执行的搜索、耗时任务、昂贵查询。

### 6.4 Kibana task manager 监控

Kibana 的后台任务(alerts、reporting、ML 等)由 task manager 调度,需要独立监控其健康度与队列积压。见 `monitor/kibana-task-manager-health-monitoring.md`。

---

## 7. 日志管理

### 7.1 ES 的两类日志

| 类型 | 内容 |
|---|---|
| **应用与组件日志** | ES 运行相关的消息(集群健康、操作) |
| **弃用日志(deprecation)** | 使用了已废弃功能时记录。**升级大版本前用它来更新你的应用** |

### 7.2 日志位置(自建)

| 组件 | Debian/RPM | 归档 | Docker |
|---|---|---|---|
| Elasticsearch | `/var/log/elasticsearch` | `$ES_HOME/logs` | 走 Docker logging driver,`docker logs` 访问 |
| Kibana | `/var/log/kibana` | `$KIBANA_HOME/logs` | 同上 |

其他组件的索引名模式:`apm*.log*`、`fleet-server-json.log-*`、`elastic-agent-json.log-*`。

### 7.3 日志级别与动态调整

级别:`FATAL` / `ERROR` / `WARN` / `INFO` / `DEBUG` / `TRACE`

三种调整方式:

```console
// 1) 运行时动态调整(推荐用于临时排障)
PUT /_cluster/settings
{
  "persistent": {
    "logger.org.elasticsearch.discovery": "DEBUG"
  }
}
```

```yaml
# 2) elasticsearch.yml(需重启)
logger.org.elasticsearch.discovery: DEBUG
```

```properties
# 3) log4j2.properties(仅自建集群;需重启)
logger.discovery.name = org.elasticsearch.discovery
logger.discovery.level = debug
```

> ⚠️ **DEBUG/TRACE 级别会产生海量日志**,排障完成后务必改回。用 `null` 清除动态设置:
> ```console
> PUT /_cluster/settings
> { "persistent": { "logger.org.elasticsearch.discovery": null } }
> ```

### 7.4 JSON 日志格式

自建集群可通过 `log4j2.properties` 切换到 JSON 格式,便于日志采集与结构化分析。见 `_sources/deploy-manage/monitor/logging-configuration/elasticsearch-log4j-configuration-self-managed.md`。

### 7.5 弃用日志

```console
// 完全关闭弃用日志
PUT /_cluster/settings
{
  "persistent": {
    "logger.org.elasticsearch.deprecation": "OFF"
  }
}
```

- **弃用日志有节流(throttling)**,避免同一问题刷屏
- 若请求带了 `X-Opaque-Id` HTTP 头,**弃用 JSON 日志中会包含该字段**,可用来定位是哪个客户端/应用触发了废弃功能 → **升级前排查的关键手段**

### 7.6 慢日志(slow logs)

**两类**:搜索慢日志(`index.search.slowlog.*`)与写入慢日志(`index.indexing.slowlog.*`)。

**阈值级别**:`WARN` / `INFO` / `DEBUG` / `TRACE`,每级可设 query 与 fetch(搜索)/ index(写入)的独立阈值。

**查找慢日志**:

| 途径 | 方式 |
|---|---|
| Stack Monitoring | 慢日志事件的 `logger` 值为 `index.search.slowlog` 或 `index.indexing.slowlog` |
| 本地日志目录 | 文件名后缀为 `_index_search_slowlog.json` 或 `_index_indexing_slowlog.json` |

**慢日志包含的信息**:操作类型(搜索/写入)、搜索的阶段(query 或 fetch)、耗时、命中数、受影响的分片或索引、可选元数据(如 `_source` 请求体或 `user.*` 字段)。

**开启**:

```console
// 查看当前所有索引的慢日志配置
GET _all/_settings?expand_wildcards=all&filter_path=*.settings.index.*.slowlog

// 对单个索引开启搜索慢日志
PUT /my-index-000001/_settings
{
  "index.search.slowlog.include.user": true,        // 附加 user.* 与 auth.type 字段
  "index.search.slowlog.threshold.fetch.warn": "30s",
  "index.search.slowlog.threshold.query.warn": "30s"
}
```

> 写入慢日志是**逐文档**发出的(每条索引文档一条),量比搜索慢日志大得多。
>
> `index.search.slowlog.include.user` / `index.indexing.slowlog.include.user` 可把触发请求的用户信息(`user.*`、`auth.type`)附加到日志条目中。

**官方使用纪律(三条)**:

1. **只在排障时启用慢日志**
2. **针对特定索引启用,不要全集群启用**
3. **设高阈值**以减少记录的事件数

> ⚠️ `index.search.slowlog.level` 之类设置若开启 `_source` 记录,**会显著增大日志体积且可能暴露敏感数据** —— 仅在主动排障时使用。

**慢日志的局限与配合手段**:

- 慢日志阈值命中**不保证**集群有性能问题。它能提供诊断上游流量模式或来源的有用数据(用 `X-Opaque-ID`、`_source` 请求体或 `user.*` 字段定位问题来源),类似排查"活跃的昂贵任务"
- 搜索性能问题应进一步用 **Profile API** 调查被标记的查询耗时,再用 **Query Profiler** 研究优化选项。**这类调查通常应在非生产环境做**
- ⚠️ **慢日志在事件完成后才对照阈值判断,因此无法报告触发了断路器错误的请求**。怀疑断路器错误时应启用**审计日志** —— 它在事件**执行前**记录

### 7.7 审计日志

见 [03 章 §9](03-配置与安全加固.md)。核心设置:`xpack.security.audit.enabled`、`xpack.security.audit.logfile.events.include`。

---

## 8. 告警建议

自建集群应至少配置以下告警(通过 Kibana Alerting 或外部监控系统):

| 告警 | 阈值建议 | 严重度 |
|---|---|---|
| 集群状态非 green | yellow 持续 > 15 分钟;red 立即 | high / critical |
| 未分配分片数 | > 0 持续 > 10 分钟 | high |
| JVM 堆使用率 | > 75% 持续 5 分钟(Elastic 的内存压力指示器在 75% 时变红) | warning |
| JVM 堆使用率 | > 85% | critical |
| Old GC 频率 | > 1 次/10 分钟,或单次 > 1s | warning |
| Young GC 频率 | 单次 > 50ms,或 > 1 次/10 秒 | warning |
| 磁盘使用率 | > 80%(提前于 85% low watermark) | warning |
| 磁盘使用率 | > 88%(提前于 90% high watermark) | high |
| 线程池 rejected | > 0 | warning |
| pending tasks | > 0 持续 > 5 分钟 | warning |
| 节点数变化 | 少于预期 | critical |
| SLM 策略执行失败 | 任一失败 | high |
| 快照仓库不可用 | 验证失败 | critical |
| 证书到期 | < 30 天 | warning;< 7 天 critical |
| Kibana 不可达 | 连续探测失败 | high |

> Stack Monitoring 内置 **JVM memory threshold alert**,可通过邮件通知。
