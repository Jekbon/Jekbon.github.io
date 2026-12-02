---
title: "05 · 数据生命周期与备份恢复"
date: 2026-12-02T14:00:00+08:00
draft: false
description: "数据分层、ILM、DLM（9.x 推荐）、快照与恢复、可搜索快照、CCR 跨集群复制与容灾、备份策略设计建议。"
tags: ["Elasticsearch", "ILM", "快照", "备份"]
series: "Elasticsearch 9.5.7 运维"
---

> 整理自 Elastic 官方文档 elastic/docs-content + elastic/elasticsearch 仓库原文（220+ 篇），整理日期 2026-12-02，版本基线 Elasticsearch 9.5.7（2026-11-23）。
>
> **本系列（Elasticsearch 9.5.7 运维）**：[01 架构与容量规划](/posts/es-01-arch-capacity/) · [02 系统准备与安装部署](/posts/es-02-install/) · [03 配置与安全加固](/posts/es-03-config-security/) · [04 集群日常运维](/posts/es-04-daily-ops/) · [05 数据生命周期与备份恢复](/posts/es-05-lifecycle-backup/) · [06 升级与监控](/posts/es-06-upgrade-monitor/) · [07 性能调优与故障排查](/posts/es-07-perf-troubleshoot/) · [08 命令与 API 速查](/posts/es-08-cli-api/)


> 来源:`manage-data/lifecycle/*`、`deploy-manage/tools/snapshot-and-restore/*`、`deploy-manage/tools/cross-cluster-replication/*`、`reference/elasticsearch/configuration-reference/data-stream-lifecycle-settings.md`

---

## 1. 数据分层(data tiers)

分层让数据随"温度"下降迁移到成本更低的硬件上。通过 `node.roles` 中的 `data_*` 角色实现。

| 分层 | 角色 | 数据特征 | 硬件取向 | 特殊能力 |
|---|---|---|---|---|
| **Content** | `data_content` | 非时序数据(商品目录、文章库),价值不随时间衰减 | 优先算力而非 IO 吞吐,便于复杂搜索与聚合 | **必需层**;系统索引与非数据流索引自动落此层。通常与 hot 层部署在同一节点组 |
| **Hot** | `data_hot` | 时序数据最新、最高频访问部分,**承担写入负载** | NVMe/SSD,高 IO | — |
| **Warm** | `data_warm` | 较少访问、很少更新 | 可用较慢磁盘 | 常配可搜索快照 |
| **Cold** | `data_cold` | 很少访问但需可搜索 | 优先低存储成本 | 可存 **fully mounted** 可搜索快照 —— **无需副本**(故障时从底层快照恢复),**本地存储可省一半**。必须有快照仓库。fully mounted 索引是**只读**的 |
| **Frozen** | `data_frozen` | 极少访问、永不更新 | 最低成本 | **仅**存 **partially mounted** 可搜索快照,相比温层可扩展存储容量**最多 20 倍** |

**分层归属**:

- Content 数据整个生命周期都留在 content 层
- 时序数据按性能/韧性/保留要求在 hot → warm → cold → frozen 之间降级流动

**配置方式**:

- **自建 / ECK**:在每台主机的 `elasticsearch.yml`(或 ECK 的 NodeSet `config` 段)中分配 `data_*` 角色
- **ECH / ECE**:默认部署包含一个 hot+content 共享层(必需,不可移除);在 Cloud UI 中增删 warm/cold/frozen 容量(含安全移除与数据迁移)

**索引落到哪一层**由 `index.routing.allocation.include._tier_preference` 决定,可通过:

1. **索引模板**设置(推荐)
2. **create index** 请求体设置

```console
// 查看当前分层偏好
GET /my-index-000001/_settings?filter_path=*.settings.index.routing.allocation.include._tier_preference
```

分层迁移由 ILM 的 `migrate` 动作自动完成(更新上述设置)。也可禁用分层分配。

---

## 2. ILM(索引生命周期管理)

### 2.1 五个阶段

| 阶段 | 数据状态 |
|---|---|
| **Hot** | 正在被主动更新与查询 |
| **Warm** | 很少或不再更新,仍被查询 |
| **Cold** | 很少或不再更新,查询也很少;仍需可搜索,可接受较慢 |
| **Frozen** | 不再更新,极少查询;仍需可搜索,可接受极慢 |
| **Delete** | 不再需要,可安全删除 |

### 2.2 各阶段可用动作矩阵

| 动作 | Hot | Warm | Cold | Frozen | Delete |
|---|:-:|:-:|:-:|:-:|:-:|
| **Allocate**(改分配节点与副本数) | ❌ | ✅ | ✅ | ❌ | ❌ |
| **Delete**(永久删除索引) | ❌ | ❌ | ❌ | ❌ | ✅ |
| **Downsample**(TSDS 聚合预计算 min/max/sum/value_count/avg) | ✅ | ✅ | ✅ | ❌ | ❌ |
| **Force merge**(合并段) | ✅ | ✅ | ❌ | ❌ | ❌ |
| **Migrate**(迁移到对应阶段的数据分层) | ❌ | ✅ | ✅ | ❌ | ❌ |
| **Read-only**(禁止写入) | ✅ | ✅ | ✅ | ❌ | ❌ |
| **Rollover**(满足条件时滚动到新索引) | ✅ | ❌ | ❌ | ❌ | ❌ |
| **Searchable snapshot**(打快照并挂载) | ✅ | ❌ | ✅ | ✅ | ❌ |
| **Set priority**(设恢复优先级,决定节点重启后索引恢复顺序) | ✅ | ✅ | ✅ | ❌ | ❌ |
| **Shrink**(减少主分片数) | ✅ | ✅ | ❌ | ❌ | ❌ |
| **Unfollow**(把 CCR follower 索引转为普通索引,使 shrink/rollover/searchable snapshot 可安全执行) | ✅ | ✅ | ✅ | ✅ | ❌ |
| **Wait for snapshot**(删除前等待指定 SLM 策略执行,确保有快照) | ❌ | ❌ | ❌ | ❌ | ✅ |

### 2.3 策略示例

```console
PUT _ilm/policy/my_policy
{
  "policy": {
    "phases": {
      "hot": {
        "actions": {
          "rollover": {
            "max_primary_shard_size": "25GB"    // 1) 任一主分片达 25GB 时滚动
          }
        }
      },
      "delete": {
        "min_age": "30d",                        // 2) rollover 后 30 天
        "actions": {
          "delete": {}
        }
      }
    }
  }
}
```

> 📌 **rollover 有一个隐式内置限制**:当数据流或别名的任一写入索引的分片文档数达到 **2 亿**时会隐式滚动。通常分片会先到 50GB 再到 2 亿文档,但空间高效的数据集不一定。这个内置限制是为了避免单分片超过 2 亿文档导致搜索性能损失。

应用策略到索引模板:

```console
PUT _index_template/my_template
{
  "index_patterns": ["test-*"],
  "template": {
    "settings": {
      "number_of_shards": 1,
      "number_of_replicas": 1,
      "index.lifecycle.name": "my_policy",
      "index.lifecycle.rollover_alias": "test-alias"
    }
  }
}
```

### 2.4 rollover 的两个行为细节

- **空的写入索引会跳过 rollover**,即使配了本该触发的 `max_age`。要覆盖此行为:
  - 策略级:在 rollover 条件中设 `min_docs: 0`
  - 集群级:设 `indices.lifecycle.rollover.only_if_has_documents: false`
- **`min_age` 的计算基准不是索引的 `creation_date`**,而是**上一个写入索引的 rollover 时间**(别名或数据流滚动时会记录该时间)

### 2.5 ILM 运维操作

```console
GET _ilm/status                       # ILM 是否运行
POST _ilm/start                       # 启动
POST _ilm/stop                        # 停止(维护窗口内防止意外滚动/删除)
GET _ilm/policy                       # 列出所有策略
GET my-index-000001/_ilm/explain      # 查看索引当前处于哪个阶段、下一步动作
POST _ilm/retry/my-index-000001       # 重试失败的步骤
```

> **修改已有策略的注意事项**:策略更新**不会**追溯改变已进入某阶段的索引的行为(尤其是 delete 阶段的 `min_age`)。要让已有索引采用新策略,需用 `index.lifecycle.policy` 重新关联或等待新索引创建。详见 `_sources/manage-data/lifecycle/index-lifecycle-management/policy-updates.md`。

> ⚠️ **9.4.0 破坏性变更**:ILM 的 downsample 动作默认**不再** force merge 降采样后的索引(9.3.0 之前由 downsampling API 做,9.3.0 移到 ILM 动作并默认开启,9.4.0 改为默认关闭)。依赖此行为的需更新策略:在同一或后续阶段加 force merge 动作,或把 downsample 动作的 `force_merge_index` 参数设为 `true`。
>
> ⚠️ searchable snapshot 动作等其他默认会 force merge 的动作**不受影响**。

---

## 3. DLM(数据流生命周期,9.x 推荐)

DLM 是面向**数据流**的生命周期管理,比 ILM 更简洁:不定义多阶段策略,而是直接给数据流配 `data_retention`,由 ES 自动完成 rollover、tail merging、降级与删除。

### 3.1 关键默认值(`data_streams.lifecycle.*`)

| 设置 | 默认值 | 说明 |
|---|---|---|
| `poll_interval` | **5m** | ES 检查所有配置了内置生命周期的数据流的下一步动作的频率 |
| 最小生命周期开关 | **true** | 为 `true` 时,一个**最小数据流生命周期**会管理那些没有自己 DLM 配置的时序数据流。最小生命周期**只执行保持数据流健康所需的操作**(如 rollover 和 tail merging),**不会降采样或删除数据**,即使配置了集群级保留期。带 ILM 策略的 backing index 仍由 ILM 管理,除非 `index.lifecycle.prefer_ilm` 为 `false` |
| rollover 条件 | `max_age=auto,max_primary_shard_size=50gb,min_docs=1,max_primary_shard_docs=200000000` | 满足任一条件即滚动。⚠️ 官方标注这是**实现细节,可能变更** |
| tail merging merge factor(非时序) | **16** | 同时是"应合并在一起的段数"与"某层上预期能找到的最大段数";体现在目标索引的 `index.merge.policy.merge_factor` |
| tail merging merge factor(时序) | **8** | 同上 |
| tail merging floor segment(非时序) | **100MB** | 防止索引出现大量极小段的长尾 |
| tail merging floor segment(时序) | **512MB** | 同上 |
| 错误步骤重试次数 | **10** | 某索引在错误步骤上重试达到该次数后,DLM 认为它"没有进展"(如卡在错误步骤),当前以 `error` 级日志作为信号机制 |

以上全部是 **Dynamic** 设置。

### 3.2 从 ILM 迁移到 DLM

官方提供迁移指南:`manage-data/lifecycle/data-stream/tutorial-migrate-ilm-managed-data-stream-to-data-stream-lifecycle.md`。

---

## 4. 快照与恢复(snapshot & restore)

### 4.1 用途

- **零停机**定期备份集群
- 数据误删或硬件故障后恢复
- 集群间转移数据
- 通过**可搜索快照**在 cold/frozen 层降低存储成本

> ⚠️ **官方原文:拍摄快照是备份集群唯一可靠且受支持的方式。** 不能通过复制节点数据目录来备份 —— **没有任何受支持的方法能从文件系统级备份恢复数据**。尝试这样恢复可能报损坏/文件缺失/数据不一致,也可能看似成功实则已静默丢失部分数据。

### 4.2 快照包含什么

**包含**:

- 持久化(persistent)集群设置
- 索引模板
- 旧式(legacy)索引模板
- Ingest pipelines
- ILM 策略
- 存储的脚本(stored scripts)
- 7.12.0 之后拍的快照还包含 **feature states**

**不包含**:

- transient 集群设置
- 已注册的快照仓库配置
- **节点配置文件**(`elasticsearch.yml`、`jvm.options` 等)→ **必须单独备份**
- 安全配置文件

查看可备份的 feature states:

```console
GET /_features
```

> ⚠️ 恢复系统索引与数据流需要**临时的提升权限**来编辑受限索引(见 file-based access recovery)。缺少该权限直接恢复系统索引/数据流会报错。

### 4.3 快照工作机制要点

- **快照不阻塞写入或其他请求**,但快照**不包含**快照过程开始后的变更
- 可以**同时拍多个快照**,并发上限由集群设置 `snapshot.max_concurrent_operations` 控制
- **自动去重**:可以频繁拍快照而存储开销增加很少
- 每个快照在仓库内**名称必须唯一**,重名会失败
- 每个快照**逻辑独立**,删除一个不影响其他
- 拍快照可能**临时暂停分片分配**
- 只能从**有已选出 master 的运行中集群**拍快照
- 集群全局元数据必须可读;要包含某索引,该索引及其元数据也必须可读 —— 确保没有阻止读访问的 cluster block 或 index block
- 包含数据流时,快照也包含其 backing indices 与元数据
- 快照可以包含数据流但**排除特定 backing indices**;恢复这样的数据流时,它只含快照中的 backing indices。**若原写入索引不在快照中,快照中最近的 backing index 会成为该流的写入索引**

### 4.4 仓库类型(自建)

| 类型 | 说明 |
|---|---|
| **AWS S3** | 也支持 S3 兼容服务(MinIO 等) |
| **Azure** | Azure Blob Storage |
| **Google Cloud Storage** | GCS |
| **共享文件系统** | NFS 等;**需在所有节点配置 `path.repo`**,且各节点 UID/GID 一致 |
| **只读 URL** | 仅读,用于从 HTTP 位置挂载快照 |
| **Source-only** | 只存 `_source`,不含 Lucene 索引;体积小但恢复需重建索引 |
| **HDFS** | Hadoop 分布式文件系统 |

**仓库使用铁律**:

- 每个快照仓库**相互独立**,ES 不在仓库间共享数据
- **一个仓库桶只能被一个集群注册为可写**。多集群共用同一仓库时,**只有一个集群可有写权限,其他集群必须注册为 `readonly: true`**
  - 原因:防止多集群同时写入损坏仓库内容;同时防止 ES 缓存仓库内容(只读注册让其他集群的变更立即可见)
- **升级后可继续用原仓库**。但若仓库被多集群访问,它们**必须版本相同**。仓库一旦被某个 ES 版本修改,较旧版本访问可能不正确。
  - ✅ 好消息:即使升级期间或之后拍了更多快照,你仍可以用升级前拍的快照恢复到运行升级前版本的集群,从而**从失败的升级中回退**

### 4.5 仓库注册与管理

```console
// 注册 S3 仓库
PUT _snapshot/my_repository
{
  "type": "s3",
  "settings": {
    "bucket": "my-bucket",
    "region": "us-east-1",
    "base_path": "es-prod",
    "readonly": false
  }
}

// 注册共享文件系统仓库(需先在所有节点 elasticsearch.yml 配 path.repo)
PUT _snapshot/my_fs_repository
{
  "type": "fs",
  "settings": { "location": "/mnt/backups/es" }
}

// S3 凭据走 keystore(不能写 yml)
// bin/elasticsearch-keystore add s3.client.default.access_key
// bin/elasticsearch-keystore add s3.client.default.secret_key
// bin/elasticsearch-keystore add s3.client.default.session_token   # 可选
```

```console
// 列出仓库
GET _snapshot/_all

// 验证仓库功能(注册时会自动验证;也可手工触发)
POST _snapshot/my_repository/_verify

// 清理仓库中不再被引用的文件
POST _snapshot/my_repository/_cleanup
```

> 关于 `_cleanup`:返回的 bytes freed 与 blobs removed 数值,依仓库实现不同可能是近似值或精确值。**blobs removed 非零即表示找到并清理了未引用的 blob**。
>
> 💡 **删除任何快照时,大部分清理操作已自动执行**。若你定期删除快照,调用 `_cleanup` 通常**不会或只有很少的空间收益**,应相应降低调用频率。

> 📌 **9.5 新增**:支持**更改默认快照仓库**(default snapshot repository)。详见 `_sources/deploy-manage/tools/snapshot-and-restore/self-managed.md`。

### 4.6 SLM(快照生命周期管理)

**所需权限**(用 Kibana 的 Snapshot and Restore 功能):

- 集群权限:`monitor`、`manage_slm`、`cluster:admin/snapshot`、`cluster:admin/repository`
- 索引权限:`all` on `monitor` 索引

创建 SLM 管理员角色:

```console
POST _security/role/slm-admin
{
  "cluster": [ "manage_slm", "cluster:admin/snapshot/*" ],
  "indices": [
    { "names": [ ".slm-history-*" ], "privileges": [ "all" ] }
  ]
}
```

**每日全量备份策略**(集群状态 + 所有数据流 + 所有索引,UTC 01:30):

```console
PUT _slm/policy/nightly-snapshots
{
  "schedule": "0 30 1 * * ?",                        // 1) Cron 语法
  "name": "<nightly-snap-{now/d}>",                  // 2) 支持 date math;策略还会追加 UUID 防重名
  "repository": "my_repository",                     // 3) 已注册的仓库
  "config": {
    "indices": ["*"],                                // 4) 包含的数据流与索引
    "include_global_state": true                     // 5) true 则含集群状态(默认也含所有 feature states)
  },
  "retention": {
    "expire_after": "30d",                           // 6) 保留 30 天
    "min_count": 5,                                  //    至少保留 5 个
    "max_count": 50                                  //    最多保留 50 个(不论新旧)
  }
}
```

**每小时快照**:

```console
PUT _slm/policy/hourly-snapshots
{
  "name": "<hourly-snapshot-{now/d}>",
  "schedule": "0 0 * * * ?",
  "repository": "my_repository",
  "config": { "indices": "*", "include_global_state": true },
  "retention": { "expire_after": "1d", "min_count": 1, "max_count": 24 }
}
```

**专用集群状态快照**(把集群状态与数据分开备份):

```console
// 只备份集群状态,排除常规数据流与索引
PUT _slm/policy/cluster-state-only
{
  "schedule": "0 0 * * * ?",
  "name": "<state-{now/d}>",
  "repository": "my_repository",
  "config": {
    "indices": [],
    "include_global_state": true
  }
}
```

> ⚠️ 若拍专用的集群状态快照,**必须把它从其他快照中排除**(设 `include_global_state: false`),否则会重复。

**只备份特定 feature states**:

```console
PUT _slm/policy/nightly-snapshots
{
  "schedule": "0 30 2 * * ?",
  "name": "<nightly-snap-{now/d}>",
  "repository": "my_repository",
  "config": {
    "indices": "*",
    "include_global_state": true,
    "feature_states": [ "kibana", "security" ]
  },
  "retention": { "expire_after": "30d", "min_count": 5, "max_count": 50 }
}
```

**SLM 运维操作**:

```console
GET _slm/policy                                   // 列出所有策略
GET _slm/policy/nightly-snapshots                 // 含下次执行时间、上次成功启动时间、上次失败时间与错误
GET _slm/stats                                    // SLM 统计
POST _slm/policy/nightly-snapshots/_execute       // 立即手工执行
POST _slm/execute_retention                       // 立即执行保留清理任务
PUT _slm/policy/nightly-snapshots                 // 更新已有策略
DELETE _slm/policy/nightly-snapshots              // 删除策略
```

> ⚠️ **"上次成功启动"不等于"快照已完成"** —— 只表示快照过程成功启动了。要确认完成需查快照本身。

### 4.7 手工快照与监控

```console
// 手工拍快照(名称中的 date math 必须 URL 编码)
PUT _snapshot/my_repository/%3Cmy_snapshot_%7Bnow%2Fd%7D%3E
// 解码后即:PUT _snapshot/my_repository/<my_snapshot_{now/d}>

// 监控当前正在运行的快照
GET _snapshot/my_repository/_current

// 所有仓库中正在进行的快照操作状态
GET _snapshot/_status

// 查看快照详情
GET _snapshot/my_repository/my_snapshot_name

// 删除快照
DELETE _snapshot/my_repository/my_snapshot_2099.05.06

// 克隆快照(基于已有快照创建新快照,复用数据)
POST _snapshot/my_repository/source_snapshot/_clone/target_snapshot
```

### 4.8 恢复快照

```console
// 列出可用快照
GET _snapshot/my_repository/_all

// 恢复指定索引/数据流
POST _snapshot/my_repository/my_snapshot/_restore
{
  "indices": "my-index-000001",
  "include_global_state": false
}

// 重命名恢复
POST _snapshot/my_repository/my_snapshot/_restore
{
  "indices": "my-index-000001",
  "rename_pattern": "my-index-(.+)",
  "rename_replacement": "restored-my-index-$1"
}
```

**恢复的三种前置处理**:

| 场景 | 做法 |
|---|---|
| **删除后恢复** | 先 `DELETE my-index-000001`(数据流则先删数据流),再恢复。⚠️ 若目标索引存在且有数据,恢复会失败 |
| **重命名恢复(索引)** | 用 `rename_pattern` / `rename_replacement`;或恢复到原名后 reindex 到新名再删原索引 |
| **重命名恢复(数据流)** | 删除原数据流后 reindex 恢复的数据流 |
| **恢复 feature state** | 在 `_restore` 中指定 `feature_states` |

> ⚠️ 恢复前通常需**关闭**目标索引(打开的索引无法被恢复覆盖)。恢复系统索引/数据流需要临时提升权限。

### 4.9 备份配置文件

**快照不含节点配置文件**,必须单独备份:

- `elasticsearch.yml`
- `jvm.options` 与 `jvm.options.d/*.options`
- `log4j2.properties`
- `role_mapping.yml`(若用文件式角色映射)
- keystore 文件(`elasticsearch.keystore`)
- TLS 证书与密钥(`$ES_PATH_CONF/certs/`)
- RPM/DEB 的环境变量文件(`/etc/sysconfig/elasticsearch` 或 `/etc/default/elasticsearch`)
- systemd override 文件(`/etc/systemd/system/elasticsearch.service.d/override.conf`)
- OS 层配置(`/etc/sysctl.d/elasticsearch.conf`、`/etc/security/limits.conf`)

---

## 5. 索引与快照的版本兼容性

### 5.1 索引创建版本 → 可恢复到的目标版本

| 索引创建版本 | 9.x | 8.3–8.19 | 8.0–8.2 | 7.2–7.17 | 7.0–7.1 | 6.8 |
|---|:-:|:-:|:-:|:-:|:-:|:-:|
| 5.0–5.6 | ✅¹ | ✅¹ | ❌ | ❌ | ❌ | ✅ |
| 6.0–6.7 | ✅¹ | ✅¹ | ❌ | ✅ | ✅ | ✅ |
| 6.8 | ✅¹ | ✅¹ | ❌ | ✅ | ❌ | ✅ |
| 7.0–7.1 | ✅¹ʼ² | ✅ | ✅ | ✅ | ✅ | ❌ |
| 7.2–7.17 | ✅¹ʼ² | ✅ | ✅ | ✅ | ❌ | ❌ |
| 8.0–8.19 | ✅ | ✅ | ✅ | ❌ | ❌ | ❌ |
| 9.x | ✅ | ❌ | ❌ | ❌ | ❌ | ❌ |

> ¹ 通过**归档索引(archive)**功能以只读方式访问
> ² 有限支持

**核心规则**:

- ES 对**上一大版本(8.x)**创建的索引有**完整的查询与写入支持**
- 5.x / 6.x / 7.x 创建的索引通过**归档功能**导入到新版本
- **9.x 集群不能直接读 8.x 之前创建的读写索引** —— 升级前必须处理(见下)

### 5.2 归档索引(archive indices)

面向合规/监管留存、偶尔回溯调查、部分数据重新水化的场景。**访问预期是低频的**,因此性能与查询能力受限。

- ES 可访问**回溯到 5.x 版本**的旧快照仓库
- 旧索引可以从快照仓库中**恢复**,或**直接通过可搜索快照访问**(数据无需完整落到本地磁盘)
- **只读**:仅支持 `_search` 与 `_field_caps` API,**不支持 Get API 或任何写 API**

支持的字段类型:数值类型、`boolean`、`ip`、`geo_point`、`date`(`format` 设置需跨版本行为一致,否则可在旧索引上更新该字段)、`keyword`(`normalizer` 同上)、`text`(**评分能力受限,所有查询返回恒定分数 1.0**)、multi-fields、field aliases、`object`、部分基本元数据字段(如查询 ES 5 索引时的 `_type`)、runtime fields、`_source`。

> ES 5 索引若 mapping 中有**多个 mapping types**,导入前会**尽力合并**为一个。

**升级更老集群的正确路径**:

```
1. 升级到 8.19
2. 删除所有 8.0.0 之前创建的索引(或归档)
3. 再升级到 9.x
```

### 5.3 快照版本兼容性

见 `_sources/deploy-manage/tools/snapshot-and-restore.md` 的 "Snapshot version compatibility" 一节。

### 5.4 Kibana 兼容性(跨大版本恢复的坑)

从旧快照恢复 Kibana 数据时会遇到:

```
FATAL  Error: Kibana 8.1.0 deployment detected. Please upgrade to Kibana 8.18.0 or newer before upgrading to 9.x series.
```

**原因**:**ES 在快照恢复时不会运行 saved object 迁移**。跨大版本搬迁 Kibana 配置与 saved objects 的正确做法:

1. 把快照恢复到一个运行 **Kibana 8.19.x** 的集群(若目标是 9.0.x,则恢复到运行 **8.18.x** 的集群)
2. 在该中间集群上**启动 Kibana 并等待启动完成**。启动过程中 Kibana 检测到来自上一个兼容版本的数据,会运行 saved object 迁移 —— 类似 Kibana 升级时发生的过程。这会把 `.kibana` 系统索引从恢复时的版本(如 8.1.0)重写为 **8.19.x 格式**,完全兼容 9.x
3. 对迁移后的集群**拍新快照**,再把它恢复到 9.x 集群。启动 Kibana 并等待完成 —— 此时 Kibana 会像从 8.19.x 升到 9.x 那样运行 saved object 迁移

---

## 6. 可搜索快照(searchable snapshots)

### 6.1 两种挂载模式

| 模式 | 用于分层 | 本地存储 | 副本 | 说明 |
|---|---|---|---|---|
| **Fully mounted**(完全挂载) | cold | 完整缓存一份 | **不需要**(靠快照恢复) | 只读;**本地存储可省一半** |
| **Partially mounted**(部分挂载) | frozen | 只缓存索引元数据与少量数据 | 不需要 | 只读;相比温层**存储容量可扩展最多 20 倍** |

### 6.2 成本考量

- **副本成本**:可搜索快照索引不需要副本(数据可靠性由快照仓库保证)
- **数据传输成本**:查询时需从对象存储拉数据 → 云环境下会产生**跨区/出网流量费**。frozen 层查询频率应极低
- 必须有**快照仓库**;仓库的性能与可用性直接影响查询延迟

### 6.3 运维操作

```console
// 把可搜索快照恢复为普通索引(需要写回本地存储)
POST _snapshot/my_repository/my_snapshot/_restore
{
  "indices": "my-index",
  "index_settings": { "index.blocks.read_only": false }
}
```

---

## 7. CCR(跨集群复制)与容灾

### 7.1 适用场景

| 场景 | 说明 |
|---|---|
| **容灾与高可用** | 主集群故障时 follower 集群可提升为可用 |
| **数据本地性** | 把数据复制到靠近用户的集群,降低查询延迟 |
| **集中报表** | 把多个集群的数据汇聚到一个中心集群做统一分析 |

### 7.2 机制要点

- **复制 leader 需要启用 soft deletes**
- follower 索引是**只读**的
- 初始化 follower 时用 **remote recovery**
- 更新处理与索引删除都有特定语义(见原文 "Processing updates" / "Index deletions")
- **版本兼容性有约束**:leader 与 follower 集群版本需满足兼容矩阵

### 7.3 两种容灾架构

| 架构 | 说明 | 文档 |
|---|---|---|
| **单向容灾** | 一个 leader 集群 → 一个 follower 集群;leader 故障时切到 follower | `tools/cross-cluster-replication/uni-directional-disaster-recovery.md` |
| **双向容灾** | 两个集群互为主备,支持双向切换与 failback | `tools/cross-cluster-replication/bi-directional-disaster-recovery.md` |

关键 API:

```console
// 配置远程集群
PUT _cluster/settings
{
  "persistent": {
    "cluster": {
      "remote": {
        "leader_cluster": {
          "seeds": ["10.0.0.1:9300"],
          "mode": "sniff"
        }
      }
    }
  }
}

// 创建 follower 索引
PUT /follower-index/_ccr/follow
{
  "remote_cluster": "leader_cluster",
  "leader_index": "leader-index"
}

// 查看复制进度
GET /follower-index/_ccr/info
GET /follower-index/_ccr/stats

// 暂停 / 恢复复制
POST /follower-index/_ccr/pause_follow
POST /follower-index/_ccr/resume_follow

// 停止跟随(转为普通索引,可写)
POST /follower-index/_ccr/unfollow
```

**auto-follow pattern**(自动跟随):按索引名模式自动为新索引创建 follower。

```console
PUT _ccr/auto_follow/my_pattern
{
  "remote_cluster": "leader_cluster",
  "leader_index_patterns": ["logs-*"],
  "follow_index_pattern": "{{leader_index}}-follower"
}
```

> 需要商业许可。完整的 failover / failback 流程见 `_sources/deploy-manage/tools/cross-cluster-replication/`。

---

## 8. 备份策略设计建议

| 数据类别 | 备份手段 | 频率建议 |
|---|---|---|
| **索引数据 + 数据流** | 快照(SLM 自动化) | 按 RPO:小时级 / 每日 |
| **集群状态 + feature states** | 快照(`include_global_state: true`)或专用集群状态快照 | 每日 |
| **节点配置文件** | **配置管理工具**(Ansible/Git 等),快照不含 | 每次变更 |
| **TLS 证书与 keystore** | 安全存储(HSM / 密钥管理服务),注意过期时间 | 生成时 + 轮换时 |
| **OS 层调优配置** | sysctl / limits.conf / systemd override 纳入配置管理 | 每次变更 |

**验证要求**:

- [ ] 定期**实际执行恢复演练**(未验证的备份等于没有备份)
- [ ] 恢复演练包括:恢复索引、恢复集群状态、恢复 Kibana saved objects
- [ ] 跨集群恢复时验证版本兼容性(§5)
- [ ] 多集群共用仓库时确认**只有一个可写**,其余为 `readonly: true`
- [ ] SLM 策略的 retention 已配置且验证过清理生效
- [ ] 仓库容量与增长速率已评估(自动去重会降低增长,但仍需监控)
