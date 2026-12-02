---
title: "08 · 命令与 API 速查"
date: 2026-12-02T17:00:00+08:00
draft: false
description: "系统进程命令、集群健康、_cat API、节点统计、分片分配控制、master 增删、索引管理、快照 SLM、ILM/DLM、安全、慢日志、性能诊断、关键默认值速查表、日常巡检脚本。"
tags: ["Elasticsearch", "CLI", "API", "速查"]
series: "Elasticsearch 9.5.7 运维"
---

> 整理自 Elastic 官方文档 elastic/docs-content + elastic/elasticsearch 仓库原文（220+ 篇），整理日期 2026-12-02，版本基线 Elasticsearch 9.5.7（2026-11-23）。
>
> **本系列（Elasticsearch 9.5.7 运维）**：[01 架构与容量规划](/posts/es-01-arch-capacity/) · [02 系统准备与安装部署](/posts/es-02-install/) · [03 配置与安全加固](/posts/es-03-config-security/) · [04 集群日常运维](/posts/es-04-daily-ops/) · [05 数据生命周期与备份恢复](/posts/es-05-lifecycle-backup/) · [06 升级与监控](/posts/es-06-upgrade-monitor/) · [07 性能调优与故障排查](/posts/es-07-perf-troubleshoot/) · [08 命令与 API 速查](/posts/es-08-cli-api/)


> 所有 `curl` 示例假定:`export ES="https://localhost:9200"`、`export CACERT="--cacert /etc/elasticsearch/certs/http_ca.crt"`、`export AUTH="-u elastic:$ELASTIC_PASSWORD"`
> 组合用法:`curl -s $CACERT $AUTH "$ES/_cluster/health?pretty"`

---

## 1. 系统与进程命令

### 1.1 服务管理(systemd)

```sh
sudo systemctl start elasticsearch.service
sudo systemctl stop elasticsearch.service
sudo systemctl restart elasticsearch.service
sudo systemctl status elasticsearch.service
sudo systemctl enable elasticsearch.service          # 开机自启
sudo /bin/systemctl daemon-reload                     # 改完 override.conf 后必须执行
sudo systemctl edit elasticsearch                     # 编辑 override.conf
sudo systemctl restart systemd-sysctl                 # 应用 sysctl.d 配置
systemd-analyze cat-config sysctl.d                   # 查看 sysctl 配置应用顺序
```

### 1.2 日志查看

```sh
sudo journalctl -f                                    # 实时跟随(需先从 ExecStart 移除 --quiet)
sudo journalctl --unit elasticsearch                  # 该服务全部条目
sudo journalctl --unit elasticsearch --since "2026-12-01 18:17:16"
sudo tail -f /var/log/elasticsearch/<cluster_name>.log
sudo tail -f /var/log/elasticsearch/<cluster_name>_server.json
ls /var/log/elasticsearch/*_index_search_slowlog.json  # 慢日志文件
```

### 1.3 归档安装启停

```sh
./bin/elasticsearch                                   # 前台
./bin/elasticsearch -d -p pid                         # 守护进程 + PID 文件
pkill -F pid                                          # 停止守护进程
./bin/elasticsearch -Ecluster.name=my_cluster -Enode.name=node_1     # 命令行传配置
jps | grep elasticsearch                              # 找进程
```

### 1.4 CLI 工具(`$ES_HOME/bin/`)

```sh
elasticsearch-keystore create -p                      # 创建加密 keystore
elasticsearch-keystore list
elasticsearch-keystore add <setting.name>
elasticsearch-keystore remove <setting.name>
elasticsearch-keystore passwd
elasticsearch-keystore has-passwd

elasticsearch-reset-password -u elastic               # 重置内置用户密码
elasticsearch-reset-password -u elastic -i            # 交互式指定密码
elasticsearch-create-enrollment-token -s node         # 节点加入 token(30 分钟有效)
elasticsearch-create-enrollment-token -s kibana       # Kibana 连接 token
elasticsearch-reconfigure-node --enrollment-token <token>   # 重新配置节点加入集群

elasticsearch-certutil ca                             # 生成 CA
elasticsearch-certutil cert --ca elastic-stack-ca.p12 # 用 CA 签发节点证书
elasticsearch-certutil http                           # 生成 HTTP 层证书

elasticsearch-plugin install <name>
elasticsearch-plugin list
elasticsearch-plugin remove <name>

elasticsearch-shard                                   # 离线检查分片数据(节点必须停止)
elasticsearch-node                                    # 离线检查/修复节点元数据(节点必须停止)
elasticsearch-croneval                                # 校验 cron 表达式(SLM 用)
```

### 1.5 系统调优

```sh
# 虚拟内存映射数
echo "vm.max_map_count=1048576" | sudo tee /etc/sysctl.d/elasticsearch.conf
sudo sysctl --system                                  # 归档/非 systemd
sysctl vm.max_map_count                               # 验证
wc -l /proc/$PID/maps                                 # 查看 ES 当前用量

# TCP 重传
sudo sysctl -w net.ipv4.tcp_retries2=5
# 永久:写入 /etc/sysctl.conf

# swap
sudo swapoff -a                                       # 临时;永久改 /etc/fstab
sysctl vm.swappiness=1

# 资源限制(归档安装)
ulimit -n 65535      # fd
ulimit -u 4096       # 线程
ulimit -l unlimited  # memlock

# Docker
docker network create elastic
docker logs <container>
docker exec -it es01 /usr/share/elasticsearch/bin/elasticsearch-reset-password -u elastic
cosign verify --key cosign.pub docker.elastic.co/elasticsearch/elasticsearch:<VER>
```

---

## 2. 集群健康与状态

```console
GET _cluster/health                                   # 整体健康
GET _cluster/health?pretty
GET _cluster/health?filter_path=status,*_shards       # 精简
GET _cluster/health/my-index?level=shards             # 索引/分片级
GET _cluster/health?wait_for_status=green&timeout=30s # 阻塞等待(脚本用)

GET _cluster/state                                    # 完整集群状态(很大,慎用)
GET _cluster/state/metadata                           # 只看元数据
GET _cluster/state?filter_path=metadata.cluster_coordination.last_committed_config   # 投票配置
GET _cluster/stats                                    # 集群统计
GET _cluster/pending_tasks                            # 待处理的集群状态变更
GET _cluster/allocation/explain                       # ⭐ 未分配分片的原因(排障首选)
GET _cluster/settings?include_defaults=true&flat_settings=true    # 当前生效的所有设置
GET _cluster/settings?flat_settings=true&filter_path=persistent.archived*   # 归档的设置
```

### 2.1 修改集群设置

```console
PUT _cluster/settings
{
  "persistent": { "<setting>": "<value>" }     // 跨重启保持(推荐)
}

PUT _cluster/settings
{
  "transient": { "<setting>": "<value>" }      // 重启后失效(官方已不推荐)
}

PUT _cluster/settings
{
  "persistent": { "<setting>": null }          // 恢复默认
}
```

**优先级**:transient > persistent > `elasticsearch.yml` > 默认值

---

## 3. `_cat` API 速查

> 通用参数:`?v`(表头)、`?h=col1,col2`(选列)、`?s=col`(排序)、`?format=json`、`?bytes=gb`

```console
GET _cat/health?v
GET _cat/nodes?v&h=name,ip,node.role,master,heap.percent,ram.percent,cpu,load_1m,disk.used_percent
GET _cat/nodes?v=true&h=name,ip,role,master,version,uptime&s=uptime     # 升级时验证版本
GET _cat/master?v                                     # 当前 master
GET _cat/nodeattrs?v                                  # 节点自定义属性
GET _cat/plugins?v

GET _cat/indices?v&s=store.size:desc                  # 索引按大小排序
GET _cat/indices?v&health=red                         # 只看 red 索引
GET _cat/indices/my-index-*?v&h=index,health,status,pri,rep,docs.count,store.size
GET _cat/count/my-index-000001?v=true                 # 文档数(删索引前确认)

GET _cat/shards?v                                     # 所有分片
GET _cat/shards?v&s=state                             # UNASSIGNED 排前
GET _cat/shards/my-index?v&h=index,shard,prirep,state,docs,store,node

GET _cat/allocation?v                                 # 各节点分片数与磁盘
GET _cat/allocation?v=true&h=node,shards,disk.*

GET _cat/recovery?v&active_only=true                  # 进行中的恢复
GET _cat/recovery?v&h=index,shard,type,stage,source_node,target_node,files_percent,bytes_percent

GET _cat/thread_pool?v&h=node_name,name,active,queue,rejected&s=rejected:desc
GET _cat/pending_tasks?v
GET _cat/tasks?v                                      # 正在运行的任务
GET _cat/aliases?v
GET _cat/templates?v&s=order:desc
GET _cat/fielddata?v                                  # fielddata 缓存占用
GET _cat/segments/my-index?v
GET _cat/circuit_breaker/                             # ⭐ 9.3+ 新增
GET _cat/ml/trained_models?v
GET _cat/transforms?v
GET _cat/component_templates?v
GET _cat/repositories?v
GET _cat/snapshots/my_repository?v&s=start_epoch:desc
GET _cat/tasks?v&detailed=true
```

---

## 4. 节点统计与信息

```console
GET _nodes                                            # 所有节点信息
GET _nodes/stats                                      # 全部统计(很大)
GET _nodes/stats/jvm,os,process,fs                    # 选择性统计
GET _nodes/stats?filter_path=nodes.*.name,nodes.*.jvm.mem.pools.old      # JVM old gen
GET _nodes/stats/process?filter_path=**.max_file_descriptors            # 验证 fd 限制
GET _nodes/stats/breaker                              # 断路器
GET _nodes/stats/indexing_pressure                    # 写入压力(累计值)
GET _nodes/stats/indices/request_cache                # 请求缓存命中
GET _nodes/_all/jvm                                   # 压缩指针等 JVM 信息
GET _nodes?filter_path=**.mlockall                    # 验证内存锁定
GET _nodes/hot_threads                                # ⭐ CPU 高时抓热线程
GET _nodes/hot_threads?threads=5&interval=500ms
GET _nodes/data_frozen:true/_none                     # 升级时验证某层是否全部完成
```

---

## 5. 分片分配控制(维护用)

```console
// 暂停副本分配(滚动重启/升级前)
PUT _cluster/settings
{ "persistent": { "cluster.routing.allocation.enable": "primaries" } }

// 恢复
PUT _cluster/settings
{ "persistent": { "cluster.routing.allocation.enable": null } }

// 排空某节点(移除节点前)
PUT _cluster/settings
{ "persistent": { "cluster.routing.allocation.exclude._name": "node-3" } }

// 清理排除
PUT _cluster/settings
{ "persistent": { "cluster.routing.allocation.exclude._name": null } }

// 按自定义属性排除
PUT _cluster/settings
{ "persistent": { "cluster.routing.allocation.exclude.rack_id": "rack_one" } }

// 设置分配感知(机架/可用区)
PUT _cluster/settings
{ "persistent": { "cluster.routing.allocation.awareness.attributes": "rack_id" } }

// 磁盘水位线
PUT _cluster/settings
{
  "persistent": {
    "cluster.routing.allocation.disk.watermark.low": "85%",
    "cluster.routing.allocation.disk.watermark.high": "90%",
    "cluster.routing.allocation.disk.watermark.flood_stage": "95%"
  }
}

// 解除 flood_stage 造成的只读块(空间释放后通常自动解除)
PUT _all/_settings
{ "index.blocks.read_only_allow_delete": null }

// 手工重路由
POST _cluster/reroute
POST _cluster/reroute?retry_failed=true               // 重试失败的分片分配
POST _cluster/reroute?explain=true

// 延迟分配超时
PUT _all/_settings
{ "settings": { "index.unassigned.node_left.delayed_timeout": "5m" } }
PUT _all/_settings
{ "settings": { "index.unassigned.node_left.delayed_timeout": "0s" } }   // 节点永久移除
```

---

## 6. master 节点增删(投票配置)

```console
// 移除 master-eligible 节点前:排除出投票配置
POST /_cluster/voting_config_exclusions?node_names=node_name
POST /_cluster/voting_config_exclusions?node_names=node_name&timeout=1m

// 维护完成后清理(正常运行状态应无任何排除项)
DELETE /_cluster/voting_config_exclusions                            // 等所有被排除节点离开后再清
DELETE /_cluster/voting_config_exclusions?wait_for_removal=false     // 立即清

// 查看当前投票配置
GET /_cluster/state?filter_path=metadata.cluster_coordination.last_committed_config
```

> `cluster.max_voting_config_exclusions` 默认 **10**。

---

## 7. 索引管理

```console
// 创建
PUT /my-index
{
  "settings": { "number_of_shards": 3, "number_of_replicas": 1 },
  "mappings": { "properties": { "title": { "type": "text" } } }
}

// 查询设置/mapping
GET /my-index/_settings
GET /my-index/_settings?filter_path=*.settings.index.routing.allocation.include._tier_preference
GET /my-index/_mappings
GET /*/_settings?flat_settings=true&filter_path=**.archived*          // 归档的索引设置

// 修改设置(动态)
PUT /my-index/_settings
{ "index.number_of_replicas": 2, "index.refresh_interval": "30s" }

// 清除归档设置
PUT /my-index/_settings
{ "archived.*": null }

// 关闭/打开(节省资源;关闭后不可读写但保留磁盘数据)
POST /my-index/_close
POST /my-index/_open

// flush(维护前减少 translog 回放)
POST /_flush
POST /my-index/_flush

// force merge(只对只读索引、低峰期)
POST /my-index/_forcemerge?max_num_segments=1

// shrink(减少主分片数;需先只读,原分片数须为新分片数的整数倍)
PUT /my-index/_settings
{ "index.blocks.write": true }
POST /my-index/_shrink/my-index-shrunk
{ "settings": { "index.number_of_shards": 1 } }

// split(增加主分片数)
POST /my-index/_split/my-index-split
{ "settings": { "index.number_of_shards": 6 } }

// clone
POST /my-index/_clone/my-index-clone

// reindex
POST _reindex
{ "source": { "index": "old-index" }, "dest": { "index": "new-index" } }

// 删除
DELETE /my-index
```

### 7.1 mapping 爆炸防护

```console
PUT /my-index/_settings
{
  "index.mapping.total_fields.limit": 1000,
  "index.mapping.depth.limit": 20,
  "index.mapping.nested_fields.limit": 50,
  "index.mapping.nested_objects.limit": 10000,
  "index.mapping.field_name_length.limit": 256
}
```

---

## 8. 快照与 SLM

```console
// 仓库
PUT _snapshot/my_repository
{ "type": "s3", "settings": { "bucket": "b", "region": "r", "base_path": "es-prod" } }
PUT _snapshot/my_fs_repository
{ "type": "fs", "settings": { "location": "/mnt/backups/es" } }
GET _snapshot/_all
POST _snapshot/my_repository/_verify
POST _snapshot/my_repository/_cleanup
DELETE _snapshot/my_repository

// 快照
PUT _snapshot/my_repository/%3Cmy_snapshot_%7Bnow%2Fd%7D%3E      // <my_snapshot_{now/d}> URL 编码
GET _snapshot/my_repository/_all
GET _snapshot/my_repository/my_snapshot
GET _snapshot/my_repository/_current                            // 正在运行的
GET _snapshot/_status                                           // 所有仓库的进行中操作
DELETE _snapshot/my_repository/my_snapshot
POST _snapshot/my_repository/src/_clone/target

// 恢复
POST _snapshot/my_repository/my_snapshot/_restore
{ "indices": "my-index", "include_global_state": false }
POST _snapshot/my_repository/my_snapshot/_restore
{ "indices": "my-index", "rename_pattern": "my-index-(.+)", "rename_replacement": "restored-$1" }

// feature states
GET /_features

// SLM
GET _slm/policy
GET _slm/policy/nightly-snapshots        // 含下次执行、上次成功启动、上次失败
GET _slm/stats
PUT _slm/policy/nightly-snapshots        // 创建/更新
POST _slm/policy/nightly-snapshots/_execute
POST _slm/execute_retention
DELETE _slm/policy/nightly-snapshots
```

---

## 9. ILM 与 DLM

```console
// ILM
GET _ilm/status
POST _ilm/start
POST _ilm/stop
GET _ilm/policy
PUT _ilm/policy/my_policy
GET my-index-000001/_ilm/explain          // ⭐ 当前阶段、下一步动作、失败原因
POST _ilm/retry/my-index-000001
POST my-index-000001/_ilm/move            // 手工推进阶段(排障用)

// rollover
POST /my-alias/_rollover
POST /my-data-stream/_rollover

// DLM
GET _data_stream/my-data-stream           // 查看数据流与 lifecycle 配置
PUT _data_stream/my-data-stream/_lifecycle
{ "data_retention": "30d" }
GET _data_stream/my-data-stream/_lifecycle
DELETE _data_stream/my-data-stream/_lifecycle
GET _data_stream/my-data-stream/_stats
```

---

## 10. 安全

```console
// 用户与角色
GET _security/user
PUT _security/user/my_user
{ "password": "...", "roles": [ "my_role" ] }
POST _security/user/elastic/_password
{ "password": "new_password" }
GET _security/role
PUT _security/role/my_role
{
  "cluster": [ "monitor" ],
  "indices": [ { "names": [ "my-index-*" ], "privileges": [ "read", "write" ] } ]
}

// 角色映射(非 native/file realm 必需)
GET _security/role_mapping
PUT _security/role_mapping/my_mapping
{ "roles": [ "monitoring_user" ], "rules": { "field": { "groups": "cn=es-users,..." } } }

// API key
POST _security/api_key
{ "name": "my-key", "expiration": "30d", "role_descriptors": {} }
GET _security/api_key

// 免重启重载 secure settings
POST _nodes/reload_secure_settings

// IP 过滤(动态)
PUT _cluster/settings
{ "persistent": { "xpack.security.http.filter.allow": "10.0.0.0/8" } }
```

```yaml
# elasticsearch.yml —— TLS
xpack.security.enabled: true
xpack.security.transport.ssl:
  enabled: true
  verification_mode: certificate
  keystore.path: elastic-certificates.p12
  truststore.path: elastic-certificates.p12
xpack.security.http.ssl:
  enabled: true
  keystore.path: http.p12

# 审计
xpack.security.audit.enabled: true
```

---

## 11. 日志与慢日志

```console
// 动态调日志级别
PUT /_cluster/settings
{ "persistent": { "logger.org.elasticsearch.discovery": "DEBUG" } }
PUT /_cluster/settings
{ "persistent": { "logger.org.elasticsearch.discovery": null } }     // 恢复

// 关闭弃用日志
PUT /_cluster/settings
{ "persistent": { "logger.org.elasticsearch.deprecation": "OFF" } }

// 慢日志:查看当前配置
GET _all/_settings?expand_wildcards=all&filter_path=*.settings.index.*.slowlog

// 搜索慢日志
PUT /my-index-000001/_settings
{
  "index.search.slowlog.include.user": true,
  "index.search.slowlog.threshold.query.warn": "10s",
  "index.search.slowlog.threshold.query.info": "5s",
  "index.search.slowlog.threshold.fetch.warn": "1s",
  "index.search.slowlog.level": "info"
}

// 写入慢日志(逐文档发出,量大)
PUT /my-index-000001/_settings
{
  "index.indexing.slowlog.threshold.index.warn": "10s",
  "index.indexing.slowlog.threshold.index.info": "5s",
  "index.indexing.slowlog.source": "1000"      // 记录 _source 前 N 字符(仅排障时用,含敏感数据风险)
}

// 清理缓存
POST _cache/clear
POST _cache/clear?fielddata=true
POST _cache/clear?query=true
POST _cache/clear?request=true
```

---

## 12. 性能诊断

```console
GET _nodes/hot_threads                                // ⭐ CPU 高
GET _nodes/hot_threads?threads=5&type=cpu
GET _tasks?detailed=true&actions=*search*             // 正在运行的搜索
GET _tasks?detailed=true&actions=*bulk*
GET _tasks/<task_id>
POST _tasks/<task_id>/_cancel                         // 取消任务

GET /my-index/_search
{ "profile": true, "query": { ... } }                 // ⭐ Profile API 分析查询耗时

GET _nodes/stats/indices/search                       // 搜索统计
GET _nodes/stats/indices/indexing                     // 写入统计
GET _nodes/stats/indices/merges                       // 段合并
GET _cat/segments/my-index?v&s=size:desc              // 段分布
```

---

## 13. ML / Transform

```console
POST _ml/set_upgrade_mode?enabled=true                // ⭐ 升级/重启前暂停 ML 与 transform
POST _ml/set_upgrade_mode?enabled=false               // 恢复
GET _ml/info

GET _cat/ml/trained_models?v
GET _ml/trained_models/_stats
POST _ml/trained_models/<id>/deployment/_start
POST _ml/trained_models/<id>/deployment/_stop

GET _cat/transforms?v
GET _transform/_all/_stats
POST _transform/_all/_stop
POST _transform/_all/_start
```

---

## 14. 关键默认值速查表

### 14.1 系统要求

| 项目 | 值 | 说明 |
|---|---|---|
| `vm.max_map_count` | **≥ 1048576** | 9.0–9.5 的 RPM/DEB 包只设 262144,需覆盖;9.6+ 包设为 1048576 |
| 文件描述符 | **≥ 65535** | Linux/macOS |
| 最大线程数 | **≥ 4096** | Linux |
| `net.ipv4.tcp_retries2` | 建议 **5** | Linux 默认 15(≈900 秒);Windows 默认 5(≈13 秒) |
| `vm.swappiness` | 建议 **1** | 若不能彻底关 swap |
| 时钟偏差 | **< 10 秒** | 超过会出现异常行为;正常应在毫秒级 |
| DNS 正向缓存 | **60 秒** | `es.networkaddress.cache.ttl`(ES 覆盖了 JVM 的"无限期") |
| DNS 负向缓存 | **10 秒** | `es.networkaddress.cache.negative.ttl` |

### 14.2 端口

| 端口 | 用途 |
|---|---|
| 9200+ | HTTP REST |
| 9300+ | Transport(节点间) |
| 5601 | Kibana |

### 14.3 堆与内存

| 项目 | 值 |
|---|---|
| 堆占物理内存 | **≤ 50%** |
| 堆绝对上限 | **~26GB**(压缩指针阈值;部分系统可到 30GB) |
| `Xms` / `Xmx` | **必须相等** |
| 同主机多节点 | 所有节点堆总和 **≤ 可用内存 50%** |
| 索引缓冲区 | 每重写入分片最多 **512MB**(`indices.memory.index_buffer_size`) |
| `indexing_pressure.memory.coordinating.limit` | 默认**堆的 10%** |

### 14.4 分片与索引

| 项目 | 值 |
|---|---|
| 单分片目标大小 | **10–50 GB** |
| 单分片文档数 | **< 2 亿**(理论上限 20 亿+) |
| 每节点非冻结分片上限 | **1000**(`cluster.max_shards_per_node` 强制) |
| 每冻结节点分片上限 | **3000** |
| 每 GB master 堆承载索引数 | **≤ 3000** |
| `index.number_of_replicas` 默认 | **1** |
| `index.number_of_shards` 默认 | **1** |
| `index.refresh_interval` 默认 | **1s**(无搜索时自动不刷新) |
| `index.max_result_window` 默认 | **10000** |
| `index.mapping.total_fields.limit` 默认 | **1000** |
| `index.mapping.depth.limit` 默认 | **20** |
| `index.mapping.nested_fields.limit` 默认 | **50** |
| `index.mapping.nested_objects.limit` 默认 | **10000** |
| `index.allocation.max_retries` 默认 | **5** |
| `index.unassigned.node_left.delayed_timeout` 默认 | **1m** |
| `index.look_ahead_time`(TSDS) | 9.5 起默认 **9m**(原 30m) |
| `http.max_content_length` 默认 | **100MB** |

### 14.5 磁盘水位线

| 设置 | 默认 | max_headroom 默认 |
|---|---|---|
| `...disk.watermark.low` | **85%** | 200GB |
| `...disk.watermark.high` | **90%** | 150GB |
| `...disk.watermark.flood_stage` | **95%** | 100GB |
| `...disk.threshold_enabled` | **true** | — |

> max_headroom 只在对应水位线**未显式设置**时才有默认值。三个水位线的取值形式**不能混用**(全百分比或全字节值)。

### 14.6 集群协调

| 项目 | 值 |
|---|---|
| master-eligible 节点数 | **3**(HA 最低要求;其中至少 2 个非 voting_only) |
| `cluster.max_voting_config_exclusions` | **10** |
| voting_config_exclusions 默认超时 | **30 秒** |
| 集群状态应用超时 | **2 分钟** |
| enrollment token 有效期 | **30 分钟** |
| TLS 资源轮询间隔 | `resource.reload.interval.high` 默认 **5 秒** |

### 14.7 GC 健康基准

| GC 类型 | 单次耗时 | 频率 |
|---|---|---|
| Young GC | **< 50ms** | 约每 10 秒一次 |
| Old GC | **< 1s** | 每 10 分钟不超过一次 |

### 14.8 生命周期

| 项目 | 值 |
|---|---|
| GC 日志轮转 | 每 **64MB**,最多占 **2GB** 磁盘 |
| DLM `poll_interval` | **5m** |
| DLM rollover 条件默认 | `max_age=auto,max_primary_shard_size=50gb,min_docs=1,max_primary_shard_docs=200000000` |
| DLM tail merging merge factor | **16**(非时序)/ **8**(时序) |
| DLM tail merging floor segment | **100MB**(非时序)/ **512MB**(时序) |
| DLM 错误步骤重试 | **10** 次后记 error 日志 |
| ILM rollover 隐式文档上限 | **2 亿**/分片 |
| `snapshot.max_concurrent_operations` | 控制并发快照数 |
| Serverless `refresh_interval` | 必须 `-1` 或 **≥ 5s** |

### 14.9 致命错误退出码

| 码 | 含义 | | 码 | 含义 |
|---|---|---|---|---|
| 1 | 未知致命错误 | | 127 | 内存溢出(OOM) |
| **78** | **Bootstrap check 失败** | | 128 | JVM 内部错误 |
| 124 | 严重 I/O 错误 | | 134 | 段错误 |
| 125 | 未知虚拟机错误 | | **137** | **被内核 oom-killer 杀死** |
| 126 | 栈溢出错误 | | 143 | SIGTERM |
| | | | 158 | 被 jvmkiller agent 杀死 |

---

## 15. 日常巡检脚本(可直接用)

```sh
#!/usr/bin/env bash
# ES 集群巡检 —— 用法: ./es-healthcheck.sh https://es-host:9200 /path/to/ca.crt
set -uo pipefail
ES="${1:-https://localhost:9200}"
CACERT="${2:-/etc/elasticsearch/certs/http_ca.crt}"
AUTH="${AUTH:--u elastic:${ELASTIC_PASSWORD:?需要设置 ELASTIC_PASSWORD}}"
C=(curl -s --cacert "$CACERT" $AUTH)

echo "===== 1. 集群健康 ====="
"${C[@]}" "$ES/_cluster/health?pretty"

echo -e "\n===== 2. 节点概览 ====="
"${C[@]}" "$ES/_cat/nodes?v&h=name,ip,node.role,master,version,heap.percent,ram.percent,cpu,load_1m,disk.used_percent,uptime"

echo -e "\n===== 3. 分片分配 ====="
"${C[@]}" "$ES/_cat/allocation?v"

echo -e "\n===== 4. 未分配分片 ====="
UNASSIGNED=$("${C[@]}" "$ES/_cat/shards?h=index,shard,prirep,state,unassigned.reason&s=state" | grep -c UNASSIGNED || true)
echo "未分配分片数: $UNASSIGNED"
[ "$UNASSIGNED" -gt 0 ] && "${C[@]}" "$ES/_cat/shards?v&s=state" | grep UNASSIGNED | head -20
[ "$UNASSIGNED" -gt 0 ] && echo "--- allocation explain ---" && "${C[@]}" "$ES/_cluster/allocation/explain?pretty"

echo -e "\n===== 5. 待处理集群任务 ====="
"${C[@]}" "$ES/_cat/pending_tasks?v"

echo -e "\n===== 6. 线程池拒绝(非零即异常) ====="
"${C[@]}" "$ES/_cat/thread_pool?v&h=node_name,name,active,queue,rejected&s=rejected:desc" | awk 'NR==1 || $5>0'

echo -e "\n===== 7. 断路器 ====="
"${C[@]}" "$ES/_cat/circuit_breaker?v&h=node_id,breaker,limit_size,estimated_size,tripped&s=tripped:desc" 2>/dev/null \
  || "${C[@]}" "$ES/_nodes/stats/breaker?filter_path=nodes.*.name,nodes.*.breakers.*.tripped"

echo -e "\n===== 8. JVM old gen 使用率 ====="
"${C[@]}" "$ES/_nodes/stats?filter_path=nodes.*.name,nodes.*.jvm.mem.pools.old.used_percent&pretty"

echo -e "\n===== 9. 内存锁定与 fd 限制 ====="
"${C[@]}" "$ES/_nodes?filter_path=nodes.*.name,nodes.*.process.mlockall,nodes.*.process.max_file_descriptors&pretty"

echo -e "\n===== 10. 磁盘水位线设置 ====="
"${C[@]}" "$ES/_cluster/settings?include_defaults=true&flat_settings=true&filter_path=**.disk.watermark*"

echo -e "\n===== 11. 分片分配是否被限制 ====="
"${C[@]}" "$ES/_cluster/settings?flat_settings=true&filter_path=**.routing.allocation"

echo -e "\n===== 12. 投票配置排除项(正常应为空) ====="
"${C[@]}" "$ES/_cluster/state/metadata?filter_path=metadata.cluster_coordination.voting_config_exclusions&pretty"

echo -e "\n===== 13. 归档设置(升级后应为空) ====="
"${C[@]}" "$ES/_cluster/settings?flat_settings=true&filter_path=persistent.archived*&pretty"

echo -e "\n===== 14. 最大的 10 个索引 ====="
"${C[@]}" "$ES/_cat/indices?v&h=index,health,status,pri,rep,docs.count,store.size&s=store.size:desc" | head -11

echo -e "\n===== 15. SLM 策略状态 ====="
"${C[@]}" "$ES/_slm/stats?pretty"

echo -e "\n===== 16. ILM 状态 ====="
"${C[@]}" "$ES/_ilm/status?pretty"

echo -e "\n巡检完成。"
```

保存到 `/usr/local/bin/es-healthcheck.sh`,配 `chmod +x`,再加个 cron:

```sh
# 每 30 分钟巡检一次,输出到日志
*/30 * * * * ELASTIC_PASSWORD=xxx /usr/local/bin/es-healthcheck.sh > /var/log/es-healthcheck.log 2>&1
```

> ⚠️ 密码不要写进 crontab 明文。用 keystore 包装脚本、`EnvironmentFile` 或 Vault 注入。

---

## 16. 参考链接

| 主题 | URL |
|---|---|
| Elasticsearch 文档首页 | https://www.elastic.co/docs |
| 部署与管理 | https://www.elastic.co/docs/deploy-manage |
| Release notes | https://www.elastic.co/docs/release-notes/elasticsearch |
| Breaking changes | https://www.elastic.co/docs/release-notes/elasticsearch#_breaking_changes |
| 配置参考 | https://www.elastic.co/docs/reference/elasticsearch/configuration-reference |
| REST API 参考 | https://www.elastic.co/docs/api/doc/elasticsearch |
| 支持矩阵(OS/JVM) | https://elastic.co/support/matrix |
| EOL 时间表 | https://www.elastic.co/support/eol |
| 文档源仓库 | https://github.com/elastic/docs-content |
| ES 源仓库 | https://github.com/elastic/elasticsearch |
