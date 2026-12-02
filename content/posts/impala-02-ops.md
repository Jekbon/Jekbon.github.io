---
title: "Impala 4.5（02）：HA、准入控制与安全升级"
date: 2026-12-02T17:00:00+08:00
draft: false
description: "Statestore/CatalogD 高可用配置与故障转移、impalad 层负载均衡、准入控制（fair-scheduler/llama-site/资源池/user quotas）、超时与连接设置、日志级别轮转与磁盘空间管理、Ranger 授权与 Kerberos/OAuth/JWT 认证、升级流程与 3.0+ 行为变更。"
tags: ["Impala", "高可用", "安全", "准入控制"]
series: "Impala 4.5 运维"
---

> 整理自 impala.apache.org 官方文档（docs/build/html，4.5.x）+ GitHub apache/impala（README/Releases）+ ASF 发布记录，整理时间 2026-12-02。标记约定：【官方】= 官方文档/发布页明确写到；【实操】= 文档未明说但生产运维必需的补充判断；【缺口】= 想查但官方页面是索引页、未给出细节。
>
> **本系列**：[01 版本、架构与部署](/posts/impala-01-deploy/) · [02 HA、准入控制与安全升级](/posts/impala-02-ops/) · [03 监控、场景与规模化](/posts/impala-03-scale/)

## 1. 高可用（HA）

### 1.1 总体原则【官方】

- 启用 HA 需要**至少 2 个 catalogd + 2 个 statestored，分布在两个不同节点**（避免共享故障点）
- **CatalogD HA 与 Statestore HA 是两个独立特性**，可单开、可都开
- StateStore 挂掉的后果：coordinator 和 executor **继续跑查询**，但拿不到状态更新 → **准入控制与集群成员更新退化**
- **impalad 层才需要负载均衡/HA 处理**（前置 LB 代理）；statestored/catalogd 挂了**不丢数据**，可以停服务、把角色迁到另一台、重启

### 1.2 StateStore HA 配置【官方】

**第一步：两个 statestored 实例，都加这些 flag 后重启**
```
enable_statestored_ha: true
state_store_ha_port:       24020        # HA 服务 RPC 端口（默认值）
state_store_peer_host:     <对端主机名>
state_store_peer_ha_port:  24020        # 对端 HA RPC 端口（默认值）
```

**第二步：所有订阅者（catalogd + coordinator + executor）都加这些 flag 后重启**
```
state_store_host:      <第一个 StateStore 主机名>
state_store_port:      24000            # 第一个实例的注册端口（默认值）
enable_statestored_ha: true
state_store_2_host:    <第二个 StateStore 主机名>
state_store_2_port:    24000            # 第二个实例的注册端口（默认值）
```

**故障转移逻辑**【官方】
- primary 向 standby、catalogd、coordinator、executor 发心跳；standby 也向这些客户端发心跳
- 客户端**同时向两个实例注册**，记录：server IP+port、服务角色（primary/standby）、最后一次收到心跳的时间
- 常量 `MAX_MISSED_HEARTBEAT_REQUEST_NUM` 定义连续丢多少次心跳算通信中断
- standby 持续收集"客户端 ↔ primary"的连接状态
- **切换触发条件（两个都要满足）**：standby 从 primary 丢失达到阈值次数的心跳 **且** **多数客户端与 primary 断连**

**关闭 HA**：摘掉一个 statestored 实例，然后**剩余实例和所有订阅者都去掉 `enable_statestored_ha` 重启**

**架构背景**（ASF Jira IMPALA-12156）：两个 statestore 实例 Active-Passive，**不依赖 ZooKeeper 等外部组件**

### 1.3 Catalog HA 配置【官方】

**只需一个 flag**：`enable_catalogd_ha: true`，要在**两个 catalogd 实例 + StateStore** 上都设

**步骤**
1. 部署两个 catalogd，组成 Active-Passive 对
2. 两个 catalogd 都设 `enable_catalogd_ha=true`
3. StateStore 也设 `enable_catalogd_ha=true`

启用后由 **active StateStore 指派角色**：一个为 active catalogd，一个为 standby catalogd。

**故障转移**【官方】
- StateStore 持续向所有注册客户端（含 primary/standby catalogd）发心跳
- 判定 primary 不健康而 standby 健康 → **提升 standby 为 primary，并通知所有 coordinator**
- coordinator 随即切到新 primary
- ⚠️ **切换期间部分节点可能还没识别新的 active catalogd，导致正在运行的查询因拿不到元数据而失败 → 这些查询需要在 failover 完成后重跑**

**监控页面**：StateStore debug web server 上的 **`/catalog_ha_info`**，显示 Active Catalog Node、Standby Catalog Node、Notified Subscribers 表

**关闭 HA**：摘掉一个 catalogd → 剩余 catalogd 去掉 flag 重启 → StateStore 去掉 flag 重启

### 1.4 4.5.0 的 HA 修复【官方 changelog】

- statestore failover 后**正在运行的查询被取消** → 已修
- `SYNC_DDL` 开启时 **catalogd 转 standby 导致 DDL 挂起** → 已修
- statestore **HA RPC 的 socket 连接超时改为可调**（IMPALA-13427）

### 1.5 impalad 层负载均衡【官方章节存在，细节为索引页】

Administration 章节下有 "Load-Balancing Proxy for HA" 子主题【缺口：本次未抓到具体 HAProxy/Nginx 配置样例；生产上通常是 LB 把 21050（HS2）与 28000（HS2 HTTP）分发到多个 coordinator，需注意健康检查打 25000】

---

## 2. 资源配置与准入控制（Admission Control）

### 2.1 调度模型【官方】

- **去中心化**，内嵌在每个 Impala daemon 中，**通过 statestore 机制通信**
- 每个 coordinator **独立决定**跑还是排队 → 决策快，但**重负载下可能不精确**

### 2.2 配置文件与参数【官方】

| 配置项 | 位置 | 说明 |
|---|---|---|
| 池内存上限 | `fair-scheduler.xml` 的 `maxResources` 标签 | 例：`<maxResources>2500 mb</maxResources>` |
| 单查询内存下限 | `llama-site.xml`：`impala.admission-control.min-query-mem-limit.*` | 每主机内存下界 |
| 单查询内存上限 | `llama-site.xml`：`impala.admission-control.max-query-mem-limit.*` | 每主机内存上界 |

**池参数**

| 参数 | 默认值 | 说明 |
|---|---|---|
| Max Running Queries | **unlimited**（2.5+） | 每池并发查询上限 |
| Max Queued Queries | **200**（2.1+） | 排队上限 |
| Queue Timeout | **60,000 ms** | 排队等待超时后取消 |
| Max Memory | — | 池的集群级内存上限；**设非零值才启用基于内存的准入控制** |
| Min/Max Query Memory Limit | — | Impala 用来给每查询分配资源的每主机内存边界 |
| Clamp MEM_LIMIT Query Option | — | 为 true 时，用户设的 `MEM_LIMIT` 被限制在池的 min/max 之间 |

### 2.3 单查询覆盖【官方】

```sql
SET MEM_LIMIT=8g;          -- 会话级覆盖池默认
SET REQUEST_POOL='etl';    -- 客户端指定投递到哪个池
SET EXEC_TIME_LIMIT_S=3600;
```
- 管理员可在资源池上设默认 `EXEC_TIME_LIMIT_S`，超时自动终止长跑查询；用户可按查询/会话覆盖
- ⚠️ 官方警告：**别只依赖内存估算**，估算不准会导致查询跑不起来或被饿死

### 2.4 客户端行为【官方】

- 排队时 **API 调用会阻塞**直到出队
- 超过队列上限或超时的查询，会给 JDBC/ODBC 客户端返回描述性错误

### 2.5 4.5.0 的准入控制变化【官方】

- 新增 **user quotas**（用户配额）
- **启动时校验 admission control 配置**（配错了起不来，比运行时报错好）
- **系统表查询不再受 Admission Control 约束**

---

## 3. 超时与连接设置【官方】

| 配置 | 默认 | 说明与建议 |
|---|---|---|
| `-statestore_subscriber_timeout_seconds` | **10 s** | **schema 规模大的集群出现 "Connection with state-store lost" 就调大**；同时要调相关的更新频率设置 |
| `--idle_query_timeout` | — | impalad 上的空闲查询超时（秒）；**0 = 禁用查询超时**；可用 `QUERY_TIMEOUT_S` 按查询下调；**任何非零启动值都是该选项的上限** |
| `--idle_session_timeout` | **0（会话永不过期）** | impalad 上的空闲会话超时（秒）；2.12+ 可用 `IDLE_SESSION_TIMEOUT` 会话级覆盖 |
| `--backend_client_connection_num_retries` | **3** | 首次连接失败后的重试次数 |
| `--backend_client_rpc_timeout_ms` | **300000（5 min）** | 挂死连接的等待上限 |
| `--accepted_client_cnxn_timeout` | **5 min**（3.3+） | 达到线程上限时的连接行为 |
| `EXEC_TIME_LIMIT_S` | — | 可在资源池上设默认值，长跑查询自动终止 |

**取消查询的三个入口**：impalad Web UI（25000）的 `/queries` tab、impala-shell 里 Ctrl+C、Hue 里点 Cancel；**4.5.0 起可程序化 kill query 与 session**

**两个重要注意点**【官方】
1. **超时计时只在空闲时走**，查询/会话处于活跃计算中不计时
2. **实际取消可能滞后**：真实空闲时间可能比配置值**多最多 50%** 才触发取消

**调参方向**【官方】：操作本该成功却被过早取消 → **调大**超时；空闲/挂死的活儿在吃资源 → **调小**

---

## 4. 日志与磁盘管理

### 4.1 日志级别与轮转【官方】

Impala 用 GLOG，由环境变量 `GLOG_v` 控制：

| 级别 | 内容 | 建议 |
|---|---|---|
| `GLOG_v=1` | **默认**；连接、查询、runtime profile，**性能影响极小** | **生产用这个** |
| `GLOG_v=2` | 加上每个 RPC 的细节、查询执行进度（含文件读取细节） | 排障临时开 |
| `GLOG_v=3` | **打印读到的每一行** | 极端排障，输出量巨大 |

| flag | 说明 |
|---|---|
| `--logbuflevel` | 控制消息多快刷到磁盘 |
| `--logbufsecs` | 最大缓冲延迟，**默认 5 s**；**不要设 0**，会让 daemon 线程空转 |
| `--max_log_files` | 2.2+，每个级别保留的文件数，**默认 10**；**0 = 关闭自动清理（需手工轮转）**；1 = 只留最新一个。清理动作每 `--logbufsecs` 周期评估一次 |

**运行时动态改日志级别（不用重启）**【官方】：每个服务的 debug 页有 **`/log_level`** tab → 查当前 log4j 级别、改 `vlog`/`log4j` 设置、或点 **RESET** 恢复原值

### 4.2 审计与脱敏【官方】

| 项 | 说明 |
|---|---|
| 审计日志 | 1.1.1 起，独立日志文件；**2.9+ 用 `--max_audit_event_log_files` 限制每主机保留的审计文件数** |
| 相关 flag | `--audit_event_log_dir`、`--max_audit_event_log_file_size`、`--abort_on_failed_audit_event`、`--max_audit_event_log_files` |
| 日志脱敏（Redaction） | 用可配置正则遮蔽敏感数据（信用卡号、税号等），作用于**日志与 debug UI** |
| 与 Ranger 的分工 | **Ranger 阻止未授权的数据访问；redaction 限制管理员/支持人员在查询文本里能看到什么** —— 两者互补 |

### 4.3 Query Profile【官方】

详细执行分析**不再内嵌日志**，改为：
```
http://<impalad-node-hostname>:25000/queries
```
每条查询有 **Profile** 链接，含查询执行的详尽分析数据。
4.5.0 起 WebUI query timeline 分实例阶段展示，且有导入 profile 的独立 tab。

### 4.4 磁盘空间管理

**本地盘写什么**【官方】：主要是**大排序 / join / 聚合 / 分析函数产生的中间文件**，操作完成即删除。**默认落在 `/tmp/impala-scratch`**。

**`--scratch_dirs` 配置能力**【官方】

| 能力 | 语法 |
|---|---|
| 容量配额 | `/dir1:25G`（冒号分隔）；`-1` 或 `0` = 不限 |
| 优先级选择 | `dir-path:limit:priority` → **高性能卷（SSD）先被用满**，同优先级目录轮询（round-robin） |
| Spill 压缩 | `--disk_spill_compression_codec=LZ4`（或 ZSTD 带可选 level）+ `--disk_spill_punch_holes=true` → **"容量翻倍以上"**，减少 spill 量 |
| 远程 spill | 可指向 `s3a://` / `hdfs://` / `ofs://`；**只允许一个远程目录**；**必须同时配一个本地缓冲目录**；本地目录满后才用远程；**spill 到 HDFS/Ozone 时强烈建议设 `max_bytes`**（集群存储有限） |

**避免磁盘打满**【官方】
- 选紧凑二进制格式（尤其 **Parquet**）+ 压缩：`STORED AS` 或 `ALTER TABLE … SET FILEFORMAT`
- 内部表用 `DROP TABLE` 回收空间；外部表直接管 HDFS 文件后执行 `REFRESH table_name`
- **确认 HDFS trashcan 按计划清空**，否则删除的文件并没真正释放
- 删库前先把库里所有表删掉
- **失败的 `INSERT` 会残留 `.impala_insert_staging` 目录，需手工清理**
- scratch 空间 **剩余 <1 GB 时 Impala 只记 warning，但继续运行**【实操：这不会自动停查询，必须外部监控告警】
- 冷数据下沉 S3（2.2.0+）以缩小本地 HDFS 占用

---

## 5. 安全

### 5.1 授权【官方】

- 细粒度授权框架**基于 Apache Ranger**，自 **Impala 3.3.0** 引入
- ⚠️ **不启用授权时，Impala 以 `impala` OS 用户身份执行所有操作** → 官方明确**只适合开发/测试环境**
- 启用后，权限映射到运行 impala-shell 或其他客户端的**那个人的 OS user id**

### 5.2 认证【官方 + changelog】

| 机制 | 状态 |
|---|---|
| **Kerberos** | 文档主线："Impala 依赖 Kerberos 子系统进行认证"，先验证用户身份再授予权限 |
| **OAuth** | **4.5.0 起支持后端 OAuth AuthN** |
| **JWT** | 4.5.0 修了 shell 认证抖动、支持 JSON Web Keys 的 **x5c 参数**；会话用户比较改为**只用 short username**；**4.5.3 修 executor 接受无效签名 JWT（CVE-2026-97720）** |
| LDAP / 混合方式 / Delegation | 文档安全章节列有 Authentication 子主题（Kerberos、LDAP、mixed methods、Delegation）【缺口：索引页未展开具体 flag】 |
| **默认状态** | ⚠️ **不启用认证/授权时，任何用户都能连接** |

### 5.3 TLS/SSL 与 Web UI【官方章节存在】

- "Configuring TLS/SSL for Impala" 是独立子主题【缺口：概览页未列出具体 flag，如 `--ssl_server_certificate`；需查子页】
- "Securing the Impala Web User Interface" 是独立子主题；已知 flag：`--webserver_certificate_file`、`--webserver_password_file`、`--webserver_authentication_domain`（作用于 25000 端口）

### 5.4 审计与血缘【官方】

- **Auditing**（1.1.1+）：记录尝试的操作及结果，可被专注治理的集群管理组件消费、过滤、可视化
- **Lineage**：独立子主题，追踪数据血缘

### 5.5 前置能力要求【官方】

管理员需具备**安全 Linux 系统管理**能力：用户/组管理、HDFS 权限、集群级配置。安全目标覆盖三层：防意外破坏、防恶意访问、支持多租户。

---

## 6. 升级流程【官方】

### 1.1 标准步骤

```
1. 停掉集群所有 Impala daemon（impalad、state store、catalog service）
2. 构建或获取新的 Impala 二进制，替换到每台相关主机
3. 重启前：检查是否有新增的推荐/必需配置项（通常在 /etc/impala/conf）
4. 按顺序重启：state store → catalog → 各节点 impalad
   （先起 state store 可避免 impala-shell 报 "Not connected"）
5. 每个服务重启后验证：ps ax | grep <statestored|catalogd|impalad>
   进程"看起来起了但实际没在跑" → 查 /var/log/impala 里的错误
```

### 1.2 权限补授（3.0+ 必做）

原先持有 `SELECT` 或 `INSERT` 的角色，**必须额外授予新的 `REFRESH` 权限**，才能保住元数据刷新能力。

### 1.3 3.0+ 的行为变更（跨大版本升级要看）

- 保留字列表更新
- **DECIMAL V2 成为默认**
- `GROUP BY` / `HAVING` / `ORDER BY` 中**列别名行为改变**
- 新增细粒度权限（如 `REFRESH`）
- 多个废弃的 query option 被移除
- `--refresh_after_connect` shell flag 被移除
- `PARQUET_ARRAY_RESOLUTION` 默认值改为 **THREE_LEVEL**
- clustered insert hint **仅适用于 HDFS 和 Kudu 表**

### 1.4 【缺口 / 实操】

- **官方升级页未给出版本间升级矩阵**（例如 4.4 → 4.5 是否可直接滚升）
- **未说明 Hadoop / Hive / Kudu 的版本兼容矩阵**
- 【实操】RPM/DEB 包名里内嵌的 Hive 版本就是构建绑定，**按 HMS 版本选包**是最可靠的对齐方式
- 【实操】4.5.0 起 admission control 配置会在启动时校验，**升级前先 dry-run 校验配置文件**，否则可能起不来

---
