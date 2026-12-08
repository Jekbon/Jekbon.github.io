---
title: "DolphinScheduler 3.4.3（04）：故障排查实战"
date: 2026-12-08T17:35:00+08:00
draft: false
description: "从告警到定因的七类分流总纲、调度链路命令表定因流、任务实例状态机失败三分流、Master/Worker 进程故障（心跳失联/过载静默降级/自杀保护）、容错风暴、注册中心三坑、元数据库、资源中心与队列、定时补数、四个实战案例与速查卡。"
tags: ["DolphinScheduler", "故障排查", "调度", "容错"]
series: "DolphinScheduler 3.4.3 运维"
---

> 整理自 GitHub apache/dolphinscheduler（3.4.3-release tag 官方文档），整理日期 2026-12-08。03 篇 §2 FAQ 是一行式速查表——本篇按**故障场景**展开完整诊断流（与 flink-04 对 03 篇的关系相同）；03 篇 §4 讲"量大了怎么办"（规模维度），本篇讲"坏了怎么定因"。官网在线文档仅到 3.0.0，3.4.3 引用统一走 GitHub `3.4.3-release` tag raw 路径（与前 3 篇来源格式一致）。凡 3.4.3 特有行为未逐一核实的均标"需查证"。
>
> **本系列**：[01 版本、架构与集群部署](/posts/dolphinscheduler-01-deploy/) · [02 Docker/K8s、配置与运维](/posts/dolphinscheduler-02-ops/) · [03 升级、场景与规模化](/posts/dolphinscheduler-03-scale/) · **04 故障排查实战（本篇）**

---

## 1. 排查总纲：从告警到定因

七类分流：

| 现象/告警 | 第一动作 | 本篇章节 |
|---|---|---|
| 工作流启动/定时后无实例生成 | jps 查 MasterServer → 查 `t_ds_error_command` 新增记录的 **message 字段** | §2 |
| 任务一直"提交成功"（SUBMITTED_SUCCESS）不动 | jps 查 WorkerServer → worker 分组机器是否在线 → `ds.worker.execute.queue.size` | §3 |
| 任务实例失败（FAILURE） | 任务日志末尾第一个异常 → 重试/超时配置 → 状态机分流 | §3 |
| Master/Worker 进程消失或反复重启 | 服务日志尾部（ZK session expired / OOM）+ 退出码 | §4 |
| UI 看不到任务日志 / RPC 异常 | ZK 注册 IP 是否 127.0.0.1（`hostname -i`） | §6 |
| 资源文件拉取失败 / 任务组排队 | api+worker 双端 common.properties 对照 + 指标 | §8 |
| 定时没触发 / 触发风暴 / 大规模积压 | cron 秒位检查 + `missed_fire_policy` + `t_ds_command` 堆积 | §9 |

第一动作命令三件套：

```bash
# 1. 进程与端口（端口清单 02 篇 §4：master 5678 / worker 1234 / api 12345 / metrics 5679/1235）
jps | grep -E 'MasterServer|WorkerServer|ApiApplicationServer|AlertServer'
# 2. 失败命令（启动失败唯一落点，03 篇 FAQ 一行版的展开）
mysql -u ds -p -e "SELECT id, command_type, LEFT(message,200), start_time FROM dolphinscheduler.t_ds_error_command ORDER BY id DESC LIMIT 5;"
mysql -u ds -p -e "SELECT COUNT(*) AS pending FROM dolphinscheduler.t_ds_command;"
# 3. 指标（02 篇 §6.2 指标名，Prometheus 端点 actuator/prometheus）
curl -s http://master:5679/actuator/prometheus | grep -E 'ds_master_overload_total|ds_master_scheduler_failover|ds_task_dispatch'
curl -s http://worker:1235/actuator/prometheus | grep -E 'ds_worker_overload_total|ds_worker_full_submit_queue_total|ds_worker_execute_queue_size'
```

## 2. 调度链路故障：命令表 → 实例

**定因流**：Quartz 触发 / 手动运行 → 写 `t_ds_command` → MasterSchedulerService 轮询消费（`master.command-fetch-strategy` 默认 `ID_SLOT_BASED`、fetch-size=10）→ DAG 构建失败写 `t_ds_error_command`（**message 字段是根因所在**）→ 成功则建 `t_ds_process_instance`。

三态判定：

| 现象 | 结论 |
|---|---|
| 卡在 SUBMITTED_SUCCESS(0) | command 已建实例未跑通 → worker 侧（§3） |
| 无实例且 error_command 有记录 | 启动前失败 → 读 message 定因 |
| 两者皆无 | Master 没在消费（进程/过载/堆积，§4） |

常见 message 根因：**任务定义版本断链**（改版后旧引用失效）、DEPENDENT 依赖的定义被删、DAG 环、租户不存在。命令消费指标：`ds.master.consume.command.count`、`ds.workflow.create.command.count`、`ds.task.prepared`（待提交 gauge）。积压扩容处置回链 03 篇 §4.4A。

**正名一个老误导**：**3.x 的任务队列在 DB 不在 ZK**（1.x 的 `/dolphinscheduler/task_queue` 清空法已过时；3.4.0 新增 `t_ds_serial_command` 串行队列）——老博客的 ZK 清队列法在 3.x 无效。

## 3. 任务实例失败：状态机三分流

**状态枚举**（3.4.3 源码核实）：

| 任务状态 | 值 | 说明 |
|---|---|---|
| SUBMITTED_SUCCESS | 0 | 已提交待跑 |
| DISPATCH | 17 | 派发中 |
| RUNNING_EXECUTION | 1 | 运行中 |
| SUCCESS / FAILURE | 7 / 6 | 终态 |
| PAUSE / KILL | 3 / 9 | 暂停/终止 |
| NEED_FAULT_TOLERANCE | 8 | 等容错（§5） |
| DELAY_EXECUTION / FORCED_SUCCESS | 12 / 13 | 延时/强制成功 |

工作流状态另有中间态：READY_PAUSE(2) / READY_STOP(4) / STOP(5) / **SERIAL_WAIT(14)**（串行补数等待）/ **FAILOVER(18)**。

**失败三分流**：

1. **业务失败**：任务日志根因 + 自动重试（maxRetryTimes / retryInterval；3.4.3 修复重试按 `endTime + retryInterval` 调度，01 篇回链）
2. **超时失败**：任务级"超时告警/超时失败"开关 + 服务端 `max-task-instance-runtime`（默认 0m 不限制）
3. **资源 kill**：CPU 配额 / 最大内存超限被 kill（`task.resource.limit.state` 控制）——**OOM 被 Kill 不自动重试**（任务参数附录明文）

工作流级：失败策略"继续/结束"（运行参数）；停止操作先 kill 后 `kill -9`；**kill 子进程依赖 psmisc**（01 篇回链，缺 psmisc 时"停止"按钮停不掉 shell 子进程）。

## 4. Master/Worker 进程故障：心跳失联、过载静默降级、自杀保护

**心跳与注册**：服务启动注册 ZK 临时节点 + 心跳（`max-heartbeat-interval` 双端默认 10s）；**ZK 连接超时 → 节点自杀停服**（防脑裂，01 篇 §2.2 回链）。3.3.0 起 `registry-disconnect-strategy` 配置项已移除，自杀行为固化（**需查证**是否完全无开关）。

**过载保护（静默降级，日志几乎无报错）**：Master CPU/JVM/内存/磁盘 > 0.7 或并发实例达上限 → **停止调度**；Worker 同类阈值 0.8 → **停止接收**。指标：`ds.master/worker.overload.count`、`ds.worker.full.submit.queue.count`——**靠指标告警而非翻日志**。

进程消失三分流：ZK session expired（案例 2）/ OOM（JVM 默认 `-Xmx16g`，02 篇回链；K8s 场景看 OOMKilled 退出码 137）/ 被误杀（容器内 Ctrl+C 杀掉同进程组的后台服务——01 篇 L117 与龙芯服务器教训同构）。

## 5. 容错机制与容错风暴

**机制**（01 篇 §2.2 原理回链，本篇补操作语义）：Master 容错范围 = 自身 host + ZK 上不存在的 host，容错前比较实例开始时间与节点启动时间；Worker 容错只容错任务实例；`master.failover-interval` 默认 10min（检查间隔）；容错后"提交成功"任务查重后重新提交。**任务容错是否 kill YARN/K8s application：`master.kill-application-when-task-failover` 默认 true**（YARN 任务会被 kill 后重试）。

**风暴识别**：`ds.master.scheduler.failover.check.count` / `failover.check.time` 突增 + `ds.task.instance.count{state=failover}` 增长 + 工作流实例 FAILOVER(18) 出现。

**治理**：调大 `session-timeout`（默认 30s；zookeeper.md 写 connection-timeout 9s、configuration.md 写 30s，**两文档不一致需查证**）；时钟同步（03 篇硬性要求）；ZK 独立部署不与 DS 混部。

## 6. 注册中心与网络故障

经典三坑（03 篇 L68-74 一行版的展开）：

1. **注册 IP = 127.0.0.1** → UI 看不了任务日志（gRPC 从 worker 拉日志走注册 IP）→ 修 /etc/hosts（`hostname -i` 只留内网 IP）
2. **多网卡** → `dolphin.scheduler.network.interface.preferred=eth1` / `network.priority.strategy=default|inner|outer`
3. **端口未放通**：master↔worker 5678/1234、worker→alert 50052（03 篇已论证 3.x Netty 跨机通信必须放通）

**JDBC 注册中心替代**（少维护 ZK）：`heartbeat-refresh-interval 3s / session-timeout 60s`；**worker 需单独配 `hikari-config`**（max-pool 5, conn-timeout 9000ms）——worker 不含数据源，漏配 = worker 起不来。

## 7. 元数据库故障

定因路径：Hikari 指标（`hikaricp.connections.pending` >0、acquire 时间长）→ 连接池 50/服务 × 节点数打爆 DB `max_connections`（03 篇 §4.4 回链）；实例表膨胀（3.4.3 已加索引 + 列表接口去大字段，01 篇回链）；Quartz 集群写放大（`clusterCheckinInterval=5000ms`，多 Master 共享 QRTZ_ 表）；`leak-detection-threshold` 默认 0 关闭，临时开启查连接泄漏。慢查询处置回链 03 篇 §4.4D。

## 8. 资源中心与队列堵塞

**资源拉取失败五分流**：

1. **只配 api 没配 worker 的 common.properties**（官方明文：只配 api"仅能上传、任务执行拉不到文件"）
2. **LOCAL 模式多机**（资源只在单机，01 篇 §8 回链）
3. HDFS HA 缺 core-site.xml / hdfs-site.xml
4. 租户目录未注册（HDFS 启动前建的租户）
5. 部署用户无 HDFS/MinIO 写权限

指标：`ds.worker.resource.download.count{status}` / duration / size。

**队列三层**（排队"在哪一层卡住"的判定）：DS 队列（用户队列 > 租户队列，`t_ds_user.queue` vs `t_ds_tenant.queue_id`）→ 任务组（项目级并发控制，资源池满则等待唤醒；**master 执行的逻辑节点不受任务组控制**）→ YARN 队列（MR `mapreduce.job.queuename` / Spark `--queue`，与 hadoop-05 篇队列设计回链）。

## 9. 定时与补数故障

- **秒级 cron 不支持**：官方明确不支持秒级执行——定时没触发先看 `SELECT crontab FROM t_ds_schedules;` 第一位是否 `*`
- **3.4.3 新增 `missed_fire_policy`，默认 `FIRE_ALL_MISSED`**——停服恢复/重启后**瞬间补跑全部错过触发**（全部取值**需查证**）；升级后重启窗口要预估补跑量（03 篇已论断）
- 时区三处一致（02 篇 §3.8 回链）：服务/DB 串/UI——定时"差 8 小时"先查这三处

## 10. 实战案例

### 案例 1：定时工作流突然不再生成实例

- **现象**：定时运行数周正常，某工作流次日无实例；监控中心失败命令列表增长
- **定位**：`SELECT LEFT(message,300) FROM t_ds_error_command ORDER BY id DESC LIMIT 5;` → 任务定义版本断链（改版后旧引用失效）/ DEPENDENT 依赖的工作流定义被删 / 租户 Linux 用户被删
- **处置**：按 message 修复定义/恢复版本
- **教训**：error_command 是"启动前失败"唯一落点，失败命令数必须配告警（03 篇 §4.5 回链）

### 案例 2：Master/Worker 运行数天后自动停止（ZK session 超时 + 自杀保护）

- **现象**：服务数天后进程消失，`daemon.sh status` 显示停止，重启数天后复发，无 OOM
- **定位**：服务日志尾部 ZK session expired / KeeperException 连接丢失；`ds.master.scheduler.failover.check.count` 事先突增（抖动已被容错放大）——网络抖动 + 短 session = 容错风暴
- **处置**：`registry.zookeeper.session-timeout` 调至 60s+（默认 30s 偏短）；ZK 独立部署；全节点 Chrony 时钟同步
- **教训**：failover.check.count 是领先指标；ZK 抖动的代价不是失联而是自杀重启

### 案例 3：任务长时间卡"提交成功"不运行

- **现象**：任务实例 SUBMITTED_SUCCESS(0) 不动，任务日志为空
- **定位三步**：① `jps`/监控中心 WorkerServer 在线；② **任务指定的 worker 分组内机器是否全离线**（管理员配置租户不可见，FAQ 经典盲区）；③ worker 队列：`ds.worker.execute.queue.size` ≈ `task-executor-thread-size`（默认 100）即满 + `ds.worker.full.submit.queue.count` 增长 + master 侧 `ds.task.dispatch.failure.count`
- **处置**：分组无在线机器 → 扩 worker 或改分组；队列满 → 调大并发或扩容；派发失败 → 查 worker 1234 端口连通
- **教训**："提交成功"= master 已投递，卡住必在 worker 侧或分组配置——**先查分组再查负载**

### 案例 4：磁盘涨满 → worker 静默拒收任务

- **现象**：固定时段后任务变慢/卡提交成功，worker 进程存活但不接任务，**日志无报错**
- **定位**：`ds.worker.overload.count` 增长 + `df -h /tmp/dolphinscheduler` 使用率 >0.8（worker 拒收阈值 0.8；master 0.7）——任务日志默认堆在 `/tmp`（`data.basedir.path` 默认），系统盘易满
- **处置**：清日志；`data.basedir.path` 迁独立数据盘（官方系统盘/数据盘分离要求）；开远程日志（OSS/S3/GCS/ABS，02 篇 §7.2 回链）+ 本地定期清理；磁盘告警阈值设 0.6 留提前量
- **教训**：过载保护是**静默降级**，靠 overload.count 指标告警而非翻日志

## 11. 排查速查卡

| 症状 | 第一动作 | 本篇章节 |
|---|---|---|
| 无实例生成 | t_ds_error_command.message | §2 |
| 卡提交成功 | worker 分组在线 + execute.queue.size | §3 |
| 服务数天后消失 | ZK session expired + session-timeout | §4 |
| failover 风暴 | failover.check.count + ZK 抖动/时钟 | §5 |
| 日志看不了 | ZK 注册 IP / hosts / 1234 端口 | §6 |
| 资源拉不到 | api+worker 双端 common.properties | §8 |
| 定时没触发/风暴 | cron 秒位 + missed_fire_policy | §9 |

**检查清单**（呼应 03 篇部署清单，故障侧新增）：

```
□ t_ds_error_command 数量告警
□ overload / full-submit-queue / failover-check 三指标告警
□ 磁盘告警 0.6（低于 worker 拒收阈值 0.8）
□ ZK session-timeout ≥60s 且独立部署
□ Chrony 时钟同步
□ cron 首位非 *（不支持秒级）
□ 时区三处一致（服务/DB 串/UI）
□ 远程日志 + data.basedir.path 独立数据盘
□ worker 侧任务日志定期清理
□ 升级后 MySQL 驱动 5 处 libs 核对（升级排障高频根因，03 篇回链）
```

## 附录：参考链接

统一前缀 `https://github.com/apache/dolphinscheduler/blob/3.4.3-release/docs/docs/zh/`（官网在线文档仅到 3.0.0）：

| 主题 | 路径 |
|---|---|
| FAQ | faq.md |
| 架构设计 | contribute/architecture-design.md · architecture/design.md |
| 架构配置 | architecture/configuration.md |
| 元数据 | architecture/metadata.md |
| 监控中心 | guide/monitor.md |
| 指标 | guide/metrics/metrics.md |
| ZK 注册中心 | guide/installation/registry-plugins/zookeeper.md |
| JDBC 注册中心 | guide/installation/registry-plugins/jdbc.md |
| 资源中心 | guide/resource/configuration.md |
| 任务组 | guide/resource/task-group.md |
| 远程日志 | guide/remote-logging.md |
| 告警插件 | guide/alert/alert_plugin_user_guide.md |
| 工作流实例 | guide/project/workflow-instance.md |
| 任务参数附录 | guide/task/appendix.md |

**需查证清单**：ZK connection-timeout 默认值（两文档 9s/30s 不一致）；3.3.0 移除 registry-disconnect-strategy 后自杀行为是否完全固化；`missed_fire_policy` 全部取值；`max-task-instance-runtime` 等参数文档归属段疑似笔误（master. 前缀出现在 Worker 段）；SERIAL_WAIT 与 t_ds_serial_command 的排障路径；`t_ds_error_command.message` 长度截断。

*状态机枚举与默认值取自 3.4.3-release tag 文档与源码；03 篇 FAQ 行在本篇展开为完整诊断流。*
