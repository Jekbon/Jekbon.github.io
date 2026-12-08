---
title: "DolphinScheduler 3.4.3（03）：升级、场景与规模化"
date: 2026-12-02T13:00:00+08:00
draft: false
description: "版本升级流程与不兼容变更（3.3.0 process→workflow 改名、3.4.3 接口字段移除）、常见故障排查 FAQ、应用场景、集群规模容量规划与问题解决方案、运维检查清单。"
tags: ["DolphinScheduler", "升级", "选型", "容量规划"]
series: "DolphinScheduler 3.4.3 运维"
---

> 整理自 GitHub apache/dolphinscheduler（3.4.3 tag 官方文档），整理时间 2026-12-02。
>
> **本系列**：[01 版本、架构与集群部署](/posts/dolphinscheduler-01-deploy/) · [02 Docker/K8s、配置与运维](/posts/dolphinscheduler-02-ops/) · [03 升级、场景与规模化](/posts/dolphinscheduler-03-scale/) · [04 故障排查实战](/posts/dolphinscheduler-04-troubleshooting/)

## 1. 版本升级

### 1.1 标准流程

1. **检查不兼容变更**（`guide/upgrade/incompatible.md`，见 17.3 摘要）；
2. **备份**：旧版本文件目录 + 数据库（按各自 DB 方案）；
3. 下载新版二进制包，放到**与现有服务不同的路径**，后续操作都在新目录进行；
4. **停止所有服务**；
5. **数据库升级**：设置 DATABASE/SPRING_DATASOURCE_* 环境变量（MySQL 需先把驱动放入 `./tools/libs`），执行：
   ```shell
   sh ./tools/bin/upgrade-schema.sh
   ```
6. **资源迁移**（3.2.0 资源中心重构，老资源不再受管理，按需执行一次）：
   ```shell
   sh ./tools/bin/migrate-resource.sh <目标租户>   # 资源迁到该租户 .migrate 目录，并更新 UDF 绑定
   ```
7. **血缘迁移**（按需）：`sh ./tools/bin/migrate-lineage.sh`（upsert 到 `t_ds_workflow_task_lineage`，不删旧数据）；
8. **迁移配置**：参照新版本的伪集群/集群部署文档修改配置（注意 env 变量改名等不兼容项）；
9. 启动新版本服务，验证。

### 1.2 升级限制与收尾

- 3.3.x+ 仅支持从 **3.0.0** 起升级；更早版本先逐级升到 3.0.0；
- 3.3.x+ 首次使用需自行下载安装插件依赖；
- 升级后清理历史告警脏数据：
  ```sql
  DELETE FROM t_ds_alertgroup WHERE group_name = 'global alert group' AND description = 'global alert group';
  ```

### 1.3 不兼容变更摘要（3.0.0 → 3.4.3）

| 版本 | 关键不兼容项 |
|---|---|
| 3.0.0 | 复制/导入工作流不再加 'copy' 后缀；SQL 默认分隔符改为分号 |
| 3.2.0 | `data-quality.jar.name`→`data-quality.jar.dir`；默认 Shell 执行器 sh→**bash**；Spark 任务移除版本参数；**`PYTHON_HOME`→`PYTHON_LAUNCHER`、`DATAX_HOME`→`DATAX_LAUNCHER`**；MySQL 驱动 8.0.16→8.0.33；/datasources/tables 接口新增必选 `database` 参数；资源接口删除 `description` 参数 |
| 3.3.0 | 移除资源中心 UDF 管理；移除 Pigeon/Dynamic 任务；**代码统一 process→workflow**；废弃 1.x→2.x 升级代码；**移除数据质量模块**；移除 `registry-disconnect-strategy`；**worker `exec-threads`→`physical-task-config`、master `master-async-task-executor-thread-pool-size`→`logic-task-config`**；`t_ds_worker_group` 删 `other_params_json` 字段 |
| 3.4.0 | SSH 数据源 `publicKey`→`privateKey`；新增表 `t_ds_serial_command`；移除 `python-gateway.auth-token` 默认值；重构 ShellCommandExecutor 系任务插件；**移除 Pytorch 任务**（升级前需手动删 `t_ds_task_definition`/`_log` 中 `task_type='PYTORCH'` 数据） |
| 3.4.1 | **移除工作流导入导出** |
| 3.4.3 | `t_ds_schedules` 新增 `missed_fire_policy`；移除 Dynamic Task 查询、task with-upstream 更新、cluster query-by-code 接口；**工作流实例列表接口移除大字段**（commandParam/globalParams/historyCmd/varPool/stateHistory/dagData/complementData 等，改用详情接口） |

---

## 2. 常见故障排查（FAQ 精选）

### 调度链路类

| 现象 | 排查路径 |
|---|---|
| 启动流程后**无实例生成** | ① `jps` 查 MasterServer 是否存在 / 监控中心看 ZK 中 master 节点；② 查 `t_ds_error_command` 新增记录的 **message 字段**定位原因 |
| 任务一直**"提交成功"**不动 | ① `jps` 查 WorkerServer；② 看 Master 日志及 ZK 任务队列是否阻塞；③ 检查指定的 worker 分组内机器是否在线 |
| 界面任务一直运行不结束、日志中实例为空 | 老版本 bug（1.2.1 已修）；应急：清空 ZK `/dolphinscheduler/task_queue`，把任务状态改失败（state=6），从失败恢复 |
| Master/Worker 运行几天后自动停止 | ZK session 超时太短，调大 session/connection timeout |
| 秒级定时把系统打挂 | **不支持秒级任务**；cron 第一位 `*` 即每秒执行，务必检查；定时起止时间相同 = 无效定时，结束时间早于当前时间可能被自动删除 |

### 网络/注册类

| 现象 | 处理 |
|---|---|
| ZK 注册 IP 是 127.0.0.1，看不了任务日志 | 修 `/etc/hosts`：把主机名从 127.0.0.1 行移除，只保留内网 IP 解析（`hostname -i` 验证返回内网 IP） |
| 多网卡注册 IP 错误 | `common.properties`：`dolphin.scheduler.network.priority.strategy=default|inner|outer`；`dolphin.scheduler.network.interface.preferred=eth1` 指定网卡；重启生效；仍异常用 `dolphinscheduler-netutils.jar` 诊断 |

### 部署/权限类

| 现象 | 处理 |
|---|---|
| 启动报 `ClassNotFoundException` | 3.3.0+ 缺插件依赖，跑 `install-plugins.sh` 或检查 `conf/plugins_config` |
| MySQL 连不上/驱动问题 | 驱动是否放入**所有相关模块** libs（元数据库：api/alert/master/worker/tools 五处；数据源：api+worker）；元数据库驱动须 ≥8.0.16 |
| 任务执行报 sudo/权限错误 | 部署用户 sudo 免密是否配好；`Defaults requiretty` 是否注释；租户 Linux 用户是否存在（或开 `tenant-auto-create`） |
| UI 登录异常 | ① nginx 部署查 `proxy_pass` 是否指向 api-server（1.3+ 无需 nginx）；② `curl http://localhost:12345/dolphinscheduler/users/get-user-info` 返回 session info is null 说明 api 正常；③ 检查 `server.servlet.context-path` 和端口是否被改（context-path 改动会导致前端资源 404） |
| 大文件上传卡住 | nginx `client_max_body_size 1024m`；升级 Chrome |
| 测试数据源连接时页面回退登录 | nginx proxy 超时太短：`proxy_connect/read/send_timeout 300s` |
| HDFS 启动前创建的租户用不了资源中心 | 租户目录未注册，需重建租户或手动建目录 |

### 任务环境类

- **Python 版本**：改 `bin/env/dolphinscheduler_env.sh` 的 `PYTHON_LAUNCHER`（**必须是 python 可执行文件绝对路径**，并加入 PATH）；
- **Shell 任务执行机制**：worker 以 `sudo -u 租户` 执行；指定机器 → 建 worker 分组固定 IP；脚本文件建议放资源中心引用（自动下载到执行目录，如 `/tmp/dolphinscheduler/exec/process`），不要直接指向 worker 本地路径；
- **队列**：用户队列优先级 > 租户队列；MR 用 `mapreduce.job.queuename`，Spark 用 `--queue`；
- **Yarn 多集群**：Worker 分别部署到各 YARN 集群节点，各自修改 `conf/common.properties` 的 `yarn.application.status.address` 为本集群 RM 信息；
- **Master/Worker 资源不足告警**：调低 reserved.memory 阈值或扩容（新版对应 server-load-protection 阈值）；
- **kill 任务**：1.0.4+ 会连同子进程一起 kill（依赖 psmisc/pstree）。

### 升级类

- PostgreSQL 2.0.1→2.0.5 升级失败：`UPDATE t_ds_version SET version='2.0.1';` 后重试；
- 2.0.0-alpha~2.0.4 `Duplicate key TaskDefinition`：按官方 PR #8408 的 SQL 清理 `t_ds_process_task_relation_log`/`t_ds_task_definition_log` 重复数据（**先备份**）；
- 找不到 python-gateway-server 目录：3.0.0-alpha 起已并入 api-server，随 api 启动；不需要则 `python-gateway.enabled: false`；
- 导入的工作流定时为下线状态：设计如此（防止导入即上线），需手动上线。

---

## 3. 应用场景

### 3.1 官方定位

> Apache DolphinScheduler 是一个**分布式易扩展的可视化 DAG 工作流任务调度系统**，适用于企业级场景。旨在解决复杂的大数据任务依赖关系，以及应用程序中数据和各种 OPS 编排的依赖问题；解决数据研发 ETL 依赖错综复杂、无法监控任务健康状态的问题。

核心能力（官方特性页）：
- **可视化 DAG**：拖拽定义工作流，运行时控制（定时、暂停、恢复、停止，全局/本地参数）；
- **多任务类型**：Shell、MR、Spark、SQL 等数十种，跨语言、易扩展（插件化）；
- **高可靠**：去中心化设计，原生 HA 任务队列，过载保护 + 容错；
- **高扩展**：多租户、在线资源管理，**官方宣称支持每天 10 万个数据任务的稳定运行**；
- **全生命周期操作**：重试、指定节点恢复失败、暂停、恢复、终止、补数、依赖调度。

### 3.2 典型应用场景（按官方任务插件矩阵归纳）

| 场景 | 对应任务类型/能力 | 说明 |
|---|---|---|
| **离线数仓 ETL 编排** | SQL、Hive-CLI、Spark、Flink、Shell + DEPENDENT 依赖节点 | 最主流场景：分层数仓（ODS→DWD→DWS→ADS）的周期调度与跨流程依赖 |
| **数据同步/集成** | DataX、SeaTunnel、ChunJun、Sqoop、DMS、DataSync、DataFactory | 库间批量同步作业的统一编排与失败重跑 |
| **机器学习管道** | MLflow、Kubeflow、Jupyter、SageMaker、DVC、EMR/EMR-Serverless、Aliyun Serverless Spark、OpenMLDB | 训练、特征工程、模型注册流水线（注意 Pytorch 任务已在 3.4.0 移除） |
| **大数据平台作业提交** | Spark（YARN/Standalone）、Flink、MapReduce、Zeppelin、Dinky、Linkis | DS 只负责编排提交，实际计算在 Hadoop/YARN/K8s 集群；worker 需装对应客户端 |
| **多 YARN 集群调度** | Worker 分组 + 各集群独立部署 worker | 官方 FAQ 方案：worker 部署到各 YARN 集群（如 AWS EMR），各自配置 `yarn.application.status.address` |
| **运维/OPS 作业编排** | Shell、Python、HTTP、gRPC、RemoteShell、Kubernetes 任务 | 定时巡检、批处理脚本、跨机远程执行（RemoteShell/SSH 数据源）、K8s Job/Pod 提交 |
| **云原生批处理** | Kubernetes 任务、Kubeflow、Helm 部署 + KEDA 弹性 worker | DS 自身可跑在 K8s 上，也可调度 K8s 原生任务 |
| **跨团队多租户平台** | 租户（映射 Linux 用户）+ Worker 分组 + 资源中心 + 队列 | `sudo -u 租户` 隔离执行；按租户/用户指定 YARN 队列（用户队列优先级 > 租户队列） |
| **混合云/对象存储生态** | 资源中心对接 S3/OSS/OBS/COS/GCS/ABS，远程日志同 | 无 HDFS 环境也可完整使用资源中心 |

### 3.3 不适合/受限场景（选型避坑）

- **秒级高频调度**：官方明确不支持秒级任务（FAQ：秒级定时曾导致系统挂掉）；cron 第一位为 `*` 即每秒执行，需严防误配。最小实际调度粒度为分钟级。
- **强实时/低延迟触发**：DS 是批式调度器（Quartz + DB 命令表轮询），命令消费有轮询间隔，不适合毫秒级实时链路。
- **超大规模单 Standalone**：Standalone 仅建议 20 个以下工作流（H2 内存库 + ZK Testing Server），生产必须集群化。
- **数据质量校验**：数据质量模块已在 **3.3.0 移除**，需外置方案（如 Great Expectations、自研 SQL 校验任务）。
- **UDF 管理**：资源中心 UDF 管理已在 3.3.0 移除。
- **Windows 生产部署**：理论上除 Worker 外可跑 Windows，官方建议全 Linux 部署（Worker 必须 Linux，依赖 sudo/进程树）。

---

## 4. 集群规模：容量规划、问题与解决方案

### 4.1 官方硬件与环境基线

**操作系统**（官方支持矩阵）：RHEL/CentOS/Oracle Linux 7.0+、Ubuntu LTS 16.04+；x86-64 物理机或 VMware/KVM/XEN 虚拟化。

**生产环境单机最低配置**（官方 hardware 页）：

| CPU | 内存 | 硬盘 | 网络 | 实例数 |
|---|---|---|---|---|
| 4核+ | 8GB+ | SAS，50GB+（系统盘/数据盘分开） | 千兆网卡 | 1+ |

叠加 FAQ 建议：**服务多（5 个），单机部署最好 4 核 16G 以上**；生产最佳实践 **3 节点起步，Master/Worker/Api 分开部署**（"需要多少节点取决于业务，DS 本身不需要很多资源，充分测试后找到最少节点的合适部署方式"）。

**时钟同步（官方硬性要求）**：所有节点必须与公共时钟源同步（Chrony/NTP）。时钟漂移会导致 ZK 会话异常、容错误判、调度时间错乱——**这是集群规模扩大后最容易被忽视的故障源**。

**端口开通（官方 hardware 页 + 实际组网修正）**：

| 组件 | 端口 | 官方说明 | 实际组网建议 |
|---|---|---|---|
| MasterServer | 5678 | "非通信端口，本机不冲突即可" | ⚠️ 3.x 架构中 Master/Worker 基于 Netty 跨机通信，**集群部署建议放通节点间 5678/1234** |
| WorkerServer | 1234 | 同上 | 同上；worker→alert 还需 50052 |
| ApiServer | 12345 | 提供后端通信端口 | 对 LB/用户侧开放 |

> 注：hardware 页"Master/Worker 无需网络间通信"的表述沿袭自旧版本，与 architecture/design 中"基于 Netty 提供监听服务、Master 派发任务到 Worker"的 3.x 实际架构不符，**按放开节点间端口规划更稳妥**（metrics 端口 5679/1235/50053 另计）。

### 4.2 规模分级与部署形态对照

| 规模档位 | 参考量级 | 推荐形态 | 关键动作 |
|---|---|---|---|
| 体验/POC | <20 工作流 | Standalone 单机 | 无需 DB/ZK；重启丢数据，勿存生产资产 |
| 小团队 | 数十工作流，日均千级任务 | 伪集群（1 台 4C16G）或 Docker Compose | 换外部 PG/MySQL 持久化元数据；注册中心可用 JDBC 省掉 ZK |
| 部门级生产 | 日均 1~5 万任务 | 3 节点集群：Master×1-2 / Worker×2+ / Api×1（+Alert 复用） | ZK 3 节点独立；DB 独立实例；worker 按业务分组 |
| 企业级 | **日均 10 万任务（官方宣称上限级）** | Master×3+ / Worker×N / Api×2+LB / 独立 ZK+DB | 多 Master 分摊 command；worker 池化；开远程日志；全链路 metrics 告警 |
| 云原生弹性 | 波峰波谷明显 | K8s Helm + KEDA | worker 0~N 自动伸缩（实验性，生产慎用）；CPU/GPU worker 分池部署 |

### 4.3 吞吐模型：官方默认值决定的容量上限（工程推算，基于官方默认配置）

- **单 Master 并发工作流实例上限 = `master.exec-threads`（默认 100）**；准备阶段并行 command 受 `master.pre-exec-threads`（默认 10）限制；
- **单 Worker 并发任务上限 = `worker.physical-task-config.task-executor-thread-size`（默认 100）**——注意这是线程数，实际并发还受机器 CPU/内存和任务类型制约（跑 Spark 客户端提交的任务远轻于本地执行的重任务）；
- Master 每批次派发任务数 `master.dispatch-task-number`（默认 3）；command 拉取 `fetch-size`（默认 10）；
- 集群总吞吐 ≈ Master 数 × 100 并发实例（Master 无中心、按 slot 分摊 command，可线性扩）；任务执行并发 ≈ Worker 数 × 100；
- **DB 连接池**：每服务 Hikari 默认 max 50；节点多时注意 DB 端 `max_connections` 总量 = 节点数 × 服务数 × 50，避免打爆数据库；
- Quartz：`misfireThreshold=60000ms`，3.4.3 起配合 `missed_fire_policy` 处理错过触发（默认 FIRE_ALL_MISSED 补跑全部，定时量大时警惕恢复瞬间的补跑风暴，可按需改为丢弃策略）。

### 4.4 规模扩大后的典型问题与解决方案

#### A. 调度积压（command 消费不过来 / 任务派发慢）

| 现象 | 定位 | 解决 |
|---|---|---|
| `t_ds_command` 持续堆积、监控中心 Command 列表增长 | `ds.master.consume.command.count` 低、`ds.master.overload.count` 增加 | ① 扩 Master 节点（无中心设计，直接加）；② 调大 `master.exec-threads`、`command-fetch-strategy.config.fetch-size`；③ 检查 Master 负载保护阈值（CPU/内存 0.7）是否频繁触发——是则扩机器而非只调参 |
| 任务长时间"提交成功"不执行 | Worker 全忙或 worker 组无在线机器 | ① 扩 Worker；② 调大 `task-executor-thread-size`；③ 检查 worker 分组配置（FAQ 经典问题：指定了分组但组内机器不在线） |

#### B. Worker 负载不均

- 默认 `DYNAMIC_WEIGHTED_ROUND_ROBIN` 已按 CPU/内存/线程池动态调节，一般无需干预；
- 异构机器（大小规格混部）：改用 `FIXED_WEIGHTED_ROUND_ROBIN` + 按机器规格设 `worker.host-weight`；
- 资源型任务隔离：用 **Worker 分组**（如 GPU 组、大内存组、外网组），任务/工作流级别指定分组；K8s 下用 nodeSelector 分池（官方给出 CPU/GPU worker 双 release 部署示例）；
- `ds.worker.full.submit.queue.count`（队列打满次数）持续增长 = 该 worker 过载信号。

#### C. 注册中心（ZK）成为稳定性瓶颈

| 问题 | 说明 | 解决 |
|---|---|---|
| 网络抖动引发连环容错 | DS 策略：节点与 ZK 会话超时即**自杀停服**（防脑裂），抖动会被放大为服务下线+容错风暴 | ① 调大 `session-timeout`（默认 30s）/`connection-timeout`；② ZK 独立 3/5 节点部署，勿与 DS 混部抢资源；③ 监控 `ds.master.scheduler.failover.check.count` 异常升高 |
| 大规模节点 ZK 压力 | 节点数、心跳频率随规模增长 | ① `max-heartbeat-interval`（默认 10s）可适当调大；② 评估换 **JDBC 注册中心**（复用元数据库，少维护一套 ZK；心跳刷新 3s/会话 60s 可调）或 ETCD |
| ZK 注册 IP 错误 | 多网卡/hosts 配置不当注册 127.0.0.1，任务日志无法查看 | `common.properties` 指定 `dolphin.scheduler.network.interface.preferred=eth1` 或 `network.priority.strategy=inner`；修 /etc/hosts |

#### D. 元数据库成为吞吐瓶颈（大规模最常见）

- **连接池**：Hikari max 50/服务，`hikaricp.connections.pending`>0 且 acquire 时间长 → 调大池或扩 DB 规格；`leak-detection-threshold` 可临时开启排查泄漏；
- **慢查询/大表**：实例表（`t_ds_process_instance`/`t_ds_task_instance`）随日均 10 万任务快速膨胀 → 定期归档清理历史数据（DS 不自动清理，需自建归档任务）；3.4.3 已补 `idx_project_submit_time`/`idx_project_start_time` 索引并从列表接口剔除大字段，**保持新版本即是优化**；
- **Quartz 集群写压力**：所有 Master 共享 QRTZ_ 表，`clusterCheckinInterval=5s`，Master 数量多时 DB 写放大明显；
- **读写分离注意**：DS 官方未提供读写分离配置，DB 高可用建议用主从+VIP/代理透明切换（对 DS 呈现单一连接串）。

#### E. 磁盘/日志压力

- worker 任务日志默认本地 `${data.basedir.path}`（/tmp/dolphinscheduler），大规模下磁盘增长快，且**磁盘使用率超 0.8 触发 worker 负载保护拒收任务、超 0.7 触发 master 保护停止调度**；
- 解决：① 开启**远程日志**（OSS/S3/GCS/ABS）+ 本地定期清理；② `data.basedir.path` 指到独立数据盘（官方要求系统盘/数据盘分离的原因）；③ 资源中心用对象存储而非本地 LOCAL（LOCAL 不支持多机共享）；④ 监控 `ds.worker.memory.available`、磁盘阈值告警设在 0.6 提前量。

#### F. API/UI 压力与租户治理

- Api 无状态，横向扩容 + 前端 LB（nginx `client_max_body_size 1024m`、proxy timeout 300s——FAQ 两个经典坑）；
- 开放平台场景开启 **API 流控**：`api.traffic.control.global.switch=true` + `max-global-qps-rate`（默认 300）+ 租户级 `default-tenant-qps-rate`（默认 10），防单租户脚本刷爆接口；
- 认证从 PASSWORD 切 LDAP/Casdoor 统一账号（`security.authentication.type`）。

#### G. 扩缩容的工程纪律（官方扩容文档要点）

- **一台物理机不能同时跑多个 Master 进程或多个 Worker 进程**（端口+容错语义冲突）；
- 扩容 = 新机器装环境 → **拷贝现有节点 conf**（核对 DB/ZK/资源存储/env 四处）→ 改**所有节点**的 `install_env.sh`（ips/masters/workers）→ 重启集群 → 监控中心确认新节点；
- 缩容 = 目标机停服务 → 改所有节点 `install_env.sh` 移除 → 生效；
- 新 worker 机器按需装 Hadoop/Spark/Hive 客户端（DS 只调用客户端）；部署用户 sudo 免密 + HDFS/MinIO 写权限；
- K8s 扩缩容：api 用 deployment（`kubectl scale deploy`）、master/worker 用 statefulset（`kubectl scale sts`）。

#### H. 版本/规模相关的升级注意

- 大规模集群升级务必**先读 incompatible.md**（见本篇 1.3），特别是 3.3.0（process→workflow 改名、worker 线程配置项变更）和 3.4.3（实例列表接口大字段移除）这类会影响二开/脚本的变更；
- 升级窗口选择：无运行实例时停机升级最稳；Master 滚动重启会触发容错接管，有短暂调度抖动；
- 3.2.0 升级到 3.x 新版需执行一次性 `migrate-resource.sh`（资源中心重构）和 `migrate-lineage.sh`（血缘表迁移）。

### 4.5 按规模的监控重点（结合第 14 章指标）

| 规模 | 必须盯的指标 |
|---|---|
| 小（≤3 节点） | 服务存活（jps/监控中心）、`ds.task.instance.count{state=fail}`、DB 连接 |
| 中（部门级） | + `t_ds_command` 堆积、`ds.master.overload.count`、`ds.worker.execute.queue.size`、hikaricp pending、磁盘使用率 vs 0.7/0.8 阈值 |
| 大（企业级） | + ZK 会话/failover.check 频率、实例表行数增长、`ds.task.execution.duration` 分布、API QPS vs 流控阈值、远程日志上传成功率（`ds.worker.resource.download.*` 侧面反映存储健康） |

---

## 附：运维检查清单（建议固化）

**部署前**
- [ ] 版本确认（生产用最新稳定 3.4.3；升级路径 ≥3.0.0）
- [ ] JDK 1.8/11 + JAVA_HOME；psmisc 已装
- [ ] DB（PG 8.2.15+/MySQL 5.7+）建库授权；MySQL 驱动放齐 5 个 libs
- [ ] 注册中心（ZK 3.8.0 推荐）就绪
- [ ] 部署用户 + sudo 免密 + requiretty 注释
- [ ] 插件依赖已下载（3.3.0+），plugins_config 已裁剪
- [ ] 所有节点配置一致；资源中心非 LOCAL（或共享挂载）
- [ ] **全节点时钟同步（Chrony/NTP，官方硬件文档硬性要求）**
- [ ] `upgrade-schema.sh` 初始化成功；admin 默认密码已改

**上线后**
- [ ] Prometheus 抓取 4 个端点 + actuator Basic Auth 已开启
- [ ] Grafana 官方面板导入；关键告警：overload.count、failover.check、dispatch.failure、task fail/timeout、Hikari pending/timeout、JVM GC
- [ ] 时区统一（服务/DB 连接串用 Asia/Shanghai，勿用 CST）
- [ ] 远程日志存储已配置（如需要）
- [ ] SSH 免密（start-all/stop-all 需要）
- [ ] 监控中心确认 master/worker/db 健康

**升级时**
- [ ] 读 incompatible.md 对应版本段落
- [ ] 备份旧目录 + 数据库
- [ ] 新路径解压 → 停服 → upgrade-schema.sh → 按需 migrate-resource/lineage → 迁配置 → 启动验证
- [ ] 清理 global alert group 脏数据

---

*来源页面（3.4.3 tag，GitHub apache/dolphinscheduler）：about/{introduction,features,hardware}、architecture/{design,metadata,load-balance,configuration}、guide/installation/{standalone,pseudo-cluster,cluster,kubernetes,datasource-setting,general-setting,registry-plugins/*}、guide/start/{docker,quick-start}、guide/upgrade/{upgrade,incompatible}、guide/{monitor,remote-logging,expansion-reduction}、guide/metrics/metrics、guide/resource/configuration、faq*
