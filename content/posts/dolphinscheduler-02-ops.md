---
title: "DolphinScheduler 3.4.3（02）：Docker/K8s、配置与运维"
date: 2026-12-02T12:00:00+08:00
draft: false
description: "Docker 部署、Kubernetes 部署、配置文件体系与关键参数（目录结构/JVM/Master/Worker）、端口清单、日常启停运维、监控体系（Prometheus/Grafana）、日志管理（含远程日志）、扩容与缩容（kubectl scale/KEDA）。"
tags: ["DolphinScheduler", "Kubernetes", "监控", "运维"]
series: "DolphinScheduler 3.4.3 运维"
---

> 整理自 GitHub apache/dolphinscheduler（3.4.3 tag 官方文档），整理时间 2026-12-02。
>
> **本系列**：[01 版本、架构与集群部署](/posts/dolphinscheduler-01-deploy/) · [02 Docker/K8s、配置与运维](/posts/dolphinscheduler-02-ops/) · [03 升级、场景与规模化](/posts/dolphinscheduler-03-scale/) · [04 故障排查实战](/posts/dolphinscheduler-04-troubleshooting/)

## 1. Docker 部署

前置：Docker 1.13.1+、Docker Compose 1.28.0+。

### 1.1 三种方式

1. **standalone-server 镜像**（最快体验，**禁止生产使用**：单进程 + H2 内存库，停止即丢数据，且不含 Spark/Flink/部分告警组件）：
   ```shell
   docker run --name dolphinscheduler-standalone-server \
     -p 12345:12345 -p 25333:25333 -d \
     apache/dolphinscheduler-standalone-server:<version>
   ```
2. **docker-compose**（各服务独立容器，重启保留元数据，推荐 4GB+ 空闲内存）：
   ```shell
   tar -zxf apache-dolphinscheduler-<version>-src.tar.gz
   cd apache-dolphinscheduler-<version>-src/deploy/docker
   docker-compose --profile schema up -d   # 初始化/升级数据库结构
   docker-compose --profile all up -d      # 启动全部服务（含 PG + ZK 依赖）
   ```
3. **沿用已有 PostgreSQL/ZooKeeper**：先用 `apache/dolphinscheduler-tools` 镜像跑 `tools/bin/upgrade-schema.sh` 初始化库，再分别 `docker run` master/worker/api/alert-server 镜像，通过环境变量注入 `DATABASE`、`SPRING_DATASOURCE_*`、`REGISTRY_ZOOKEEPER_CONNECT_STRING`、`SPRING_JACKSON_TIME_ZONE`（`--net host`）。多机部署时访问地址用 API 容器的 hostname/IP。

### 1.2 镜像定制要点（K8s 同样适用）

- **MySQL 元数据库**：基于 `apache/dolphinscheduler-<service>:<version>` 构建，`COPY mysql-connector-java-8.0.16.jar /opt/dolphinscheduler/libs`（tools 镜像放 `/opt/dolphinscheduler/tools/libs`），**所有服务镜像都要换**；
- **数据源中心加 MySQL/Oracle 驱动**：只需重构建 worker 和 api 两个镜像；
- **Python3/pip**：只需重构建 worker 镜像（apt 安装 python3/python3-pip，改 `PYTHON_LAUNCHER=/usr/bin/python3`）；
- **Hadoop/Spark/Flink/Hive/DataX**：开启 `common.sharedStoragePersistence.enabled`（挂 `/opt/soft`，storageClass 必须支持 ReadWriteMany），`kubectl cp` 二进制包进容器解压并配好 `SPARK_HOME`/`HADOOP_HOME`/`HADOOP_CONF_DIR`。

---

## 2. Kubernetes 部署

前置：Helm 3.1.0+、Kubernetes 1.12+、PV 供应。另有 [DolphinScheduler K8S Operator](https://github.com/apache/dolphinscheduler-operator)（alpha 阶段）。

### 2.1 安装/卸载

```bash
# 安装（默认配置会一并启动 PostgreSQL root/root/dolphinscheduler 和 ZooKeeper）
helm upgrade --install dolphinscheduler --create-namespace --namespace dolphinscheduler \
  oci://registry-1.docker.io/apache/dolphinscheduler-helm --version <version>

helm list                # 查看 release
helm uninstall dolphinscheduler   # 卸载（PVC 保留）
kubectl delete pvc -l app.kubernetes.io/instance=dolphinscheduler  # 删 PVC = 删数据，谨慎！
```

### 2.2 访问方式

- `ingress.enabled=true`：`http://${ingress.host}/dolphinscheduler`；
- `api.service.type=ClusterIP`：`kubectl port-forward --address 0.0.0.0 svc/dolphinscheduler-api 12345:12345`（报 socat not found 先装 socat）；
- `api.service.type=NodePort`：取节点 IP + nodePort 访问。

### 2.3 扩缩容

```bash
kubectl scale --replicas=3 deploy dolphinscheduler-api    # api 是 deployment
kubectl scale --replicas=2 sts dolphinscheduler-master    # master 是 statefulset
kubectl scale --replicas=6 sts dolphinscheduler-worker    # worker 是 statefulset
```

**KEDA worker 自动扩缩容（实验性，不建议生产）**：装 KEDA（kedacore chart v2.0.0，独立 namespace）→ `worker.keda.enabled=true`；worker 数在 min/maxReplicaCount 间按任务状态弹性伸缩，无任务时可缩到 0。仅支持 chart 自带或外部 MySQL/PostgreSQL；改 `WORKER_EXEC_THREADS` 要直接改 values.yaml 的 `worker.env`，不要走 configmap。

### 2.4 组件化部署（CPU/GPU worker 分池示例）

通过 `--set master.enabled=false --set api.enabled=false ...` 拆分 release：一个 release 装 master/api/alert + 外部注册中心，另建 release 只装 worker，用不同镜像 tag + `nodeSelector`（如 cpu=x86 / gpu=a100）+ `externalRegistry`（zookeeper 连接串）接入同一集群。

### 2.5 任务支持矩阵（K8s 部署时）

- 原生支持：Shell、Python2、HTTP、SQL-PostgreSQL；
- 间接支持（需定制镜像/共享存储，见 FAQ）：Python3、Hadoop2、Spark-Local/YARN、Flink-YARN(yarn-cluster)、MapReduce、Kerberos、DataX、Sqoop、SQL-MySQL/Hive/Spark/ClickHouse/Oracle/SQLServer/DB2；
- 尚不支持：Spark-Standalone/K8s、Flink-Local/Standalone/K8s 及各 session/application 模式（Generic CLI 未支持）。

---

## 3. 配置文件体系与关键参数

### 3.1 目录结构

```
apache-dolphinscheduler-*-bin/
├── bin/
│   ├── dolphinscheduler-daemon.sh      # 启停脚本（start-all/stop-all 底层也是它）
│   └── env/
│       ├── dolphinscheduler_env.sh     # 全局环境变量（会覆盖各服务配置）
│       └── install_env.sh              # 一键安装：ips/masters/workers 分布
├── alert-server/{bin,conf,libs}        # conf: application.yaml, common.properties,
├── api-server/{bin,conf,libs,ui}       #      dolphinscheduler_env.sh, logback-spring.xml
├── master-server/{bin,conf,libs}
├── worker-server/{bin,conf,libs}
├── standalone-server/{bin,conf,libs,ui}
├── tools/{bin,conf,libs,sql}           # upgrade-schema.sh 元数据初始化/升级
└── ui/
```
每个服务 `bin/` 下有 `start.sh` 和 `jvm_args_env.sh`（JVM 参数）。

### 3.2 JVM 参数

默认：`-server -Xmx16g -Xms1g -Xss512k -XX:+UseConcMarkSweepGC ...`（按机器资源调整，改各服务 `bin/jvm_args_env.sh`）。
- **不要设置 `-XX:DisableExplicitGC`**：DS 用 Netty 通信，禁用显式 GC 可能导致内存泄漏；
- IPv4/IPv6：`-Djava.net.preferIPv4Addresses=true` 可强制 IPv4（多网卡环境注册 IP 错乱时可用）。

### 3.3 Master 关键配置（master-server/conf/application.yaml）

| 参数 | 默认 | 说明 |
|---|---|---|
| master.listen-port | 5678 | master 监听端口 |
| master.pre-exec-threads | 10 | 准备执行任务数（限制并行 command） |
| master.exec-threads | 100 | 工作线程数 = **并行工作流实例上限** |
| master.dispatch-task-number | 3 | 每批次派发任务数 |
| master.worker-load-balancer-configuration-properties.type | DYNAMIC_WEIGHTED_ROUND_ROBIN | 负载均衡算法 |
| master.max-heartbeat-interval | 10s | 心跳间隔 |
| master.task-commit-retry-times | 5 | 任务提交重试次数 |
| master.task-commit-interval | 1000ms | 任务提交间隔 |
| master.state-wheel-interval | 5s | 状态轮询间隔 |
| master.server-load-protection.enabled | true | 过载保护开关 |
| master.server-load-protection.max-system-cpu/jvm-cpu/memory/disk-usage-percentage-thresholds | 0.7 | 超过阈值 master 标记繁忙、不再调度 |
| master.server-load-protection.max-concurrent-workflow-instances | 2147483647 | 达到即标记繁忙 |
| master.failover-interval | 10min | 容错检查间隔 |
| master.kill-application-when-task-failover | true | 任务容错时是否 kill YARN/K8s application |
| master.worker-group-refresh-interval | 10s | worker 组从 DB 同步到内存间隔 |
| master.command-fetch-strategy | ID_SLOT_BASED, fetch-size=10 | command 拉取策略 |
| master.task-dispatch-policy.dispatch-timeout-enabled | false | 派发超时检测（默认 1h） |

### 3.4 Worker 关键配置（worker-server/conf/application.yaml）

| 参数 | 默认 | 说明 |
|---|---|---|
| worker.listen-port | 1234 | worker 监听端口 |
| worker.max-heartbeat-interval | 10s | 心跳间隔 |
| worker.host-weight | 100 | 固定权重（FIXED_WEIGHTED_ROUND_ROBIN 用） |
| worker.physical-task-config.task-executor-thread-size | 100 | **worker 任务最大并发**（3.3.0 前叫 exec-threads） |
| worker.server-load-protection.* | 0.8 | CPU/JVM/内存/磁盘阈值，超过则不接任务 |
| worker.tenant-config.auto-create-tenant-enabled | true | 租户 Linux 用户不存在时自动创建 |
| worker.tenant-config.default-tenant-enabled | false | true 时用 worker 启动用户作为 default 租户 |
| worker.alert-listen-host / port | localhost / 50052 | alert 监听 |

### 3.5 API Server 关键配置

| 参数 | 默认 | 说明 |
|---|---|---|
| server.port | 12345 | API 端口 |
| server.servlet.session.timeout | 120m | 会话超时 |
| server.servlet.context-path | /dolphinscheduler/ | **改了会导致前端资源 404** |
| spring.servlet.multipart.max-file-size / max-request-size | 1024MB | 上传限制 |
| spring.jackson.time-zone | UTC | 时区（daemon 脚本启动默认 UTC，可 env 覆盖为 Asia/Shanghai） |
| security.authentication.type | PASSWORD | 支持 PASSWORD / LDAP / Casdoor |
| api.traffic.control.global.switch | false | 流控总开关 |
| api.traffic.control.max-global-qps-rate | 300 | 全局 QPS 上限 |
| api.traffic.control.tenant-switch / default-tenant-qps-rate | false / 10 | 租户级流控 |
| python-gateway.enabled | - | Python 网关开关（3.0.0 起集成在 api-server） |

LDAP 关键项：`security.authentication.ldap.urls / base.dn / username / password / user.identity-attribute(uid) / user.email-attribute(mail) / user.not-exist-action(CREATE|DENY) / ssl.*`。

### 3.6 common.properties 重点项（四服务 conf 下都有）

| 参数 | 默认 | 说明 |
|---|---|---|
| data.basedir.path | /tmp/dolphinscheduler | 本地临时工作目录 |
| resource.storage.type | NONE | HDFS/S3/OSS/GCS/ABS/NONE（LOCAL=HDFS+file:///） |
| resource.upload.path | /dolphinscheduler | 资源存储路径 |
| fs.defaultFS | hdfs://mycluster:8020 | S3 时形如 s3a://dolphinscheduler |
| hadoop.security.authentication.startup.state | false | Kerberos 开关（krb5.conf 路径、keytab、expire.time 配套） |
| yarn.resourcemanager.ha.rm.ids | - | RM HA 地址；单 RM 留空 |
| yarn.application.status.address | http://ds1:8088/ws/v1/cluster/apps/%s | 单 RM 需改成实际 hostname |
| development.state | false | 开发模式 |
| dolphin.scheduler.network.priority.strategy | default | IP 获取策略：default(内网优先)/inner/outer |
| dolphin.scheduler.network.interface.preferred | NONE | 指定网卡（如 eth1），**注册 IP 不对时首先检查这里** |
| datasource.encryption.enable / salt | false / !@#$%^&* | 数据源密码加密 |
| sudo.enable | true | 是否开启 sudo |
| appId.collect | log | applicationId 收集方式（log/aop；aop 不支持远程提交如 Beeline） |
| support.hive.oneSession | false | Hive SQL 是否同 session 执行 |

### 3.7 Quartz（master 与 api 的 application.yaml）

- 集群模式 `isClustered=true`，JobStore 存 DB（`LocalDataSourceJobStore`，表前缀 `QRTZ_`），`misfireThreshold=60000`，`clusterCheckinInterval=5000`；
- Master 线程池 `threadCount=25`；Api 只用 `QuartzZeroSizeThreadPool`（不启动调度线程，仅作客户端）。

### 3.8 时区（易错点）

- 服务时区：daemon 脚本启动默认 **UTC**，通过 `SPRING_JACKSON_TIME_ZONE=Asia/Shanghai` 或 application.yaml 修改；IDEA 启动默认本机时区（可加 `-Duser.timezone=UTC`）；
- 用户时区：UI 顶栏时区按钮切换；
- **数据库连接串避免 `CST` 等模糊时区**，明确写 `serverTimezone=Asia/Shanghai`，否则调度时间可能错乱。

---

## 4. 端口清单

| 端口 | 服务/用途 |
|---|---|
| 12345 | api-server HTTP（UI 入口，metrics 同端口 `/dolphinscheduler/actuator/prometheus`） |
| 25333 | Python Gateway（pydolphinscheduler） |
| 5678 | master 监听（Netty RPC） |
| 5679 | master metrics exporter（`server.port`） |
| 1234 | worker 监听（Netty RPC） |
| 1235 | worker metrics exporter |
| 50052 | alert 监听（worker → alert） |
| 50053 | alert-server metrics exporter |

> metrics 抓取地址统一为 `http://ip:port/actuator/prometheus`。

---

## 5. 日常启停运维

```shell
# 单服务
bash ./bin/dolphinscheduler-daemon.sh start|stop|status master-server
bash ./bin/dolphinscheduler-daemon.sh start|stop|status worker-server
bash ./bin/dolphinscheduler-daemon.sh start|stop|status api-server
bash ./bin/dolphinscheduler-daemon.sh start|stop|status alert-server
bash ./bin/dolphinscheduler-daemon.sh start|stop|status standalone-server

# 整集群（依赖 install_env.sh 中机器清单 + SSH 免密，否则会提示输密码）
bin/start-all.sh
bin/stop-all.sh
```

- 进程验证：`jps` → MasterServer / WorkerServer / ApiApplicationServer / AlertServer；
- 服务日志：`logs/dolphinscheduler-{master,worker,api,alert}-server.log`；任务日志默认在 `/tmp/dolphinscheduler`（`data.basedir.path`）下按 taskAppId 分文件；
- Swagger UI（3.1.0+）：`http://apiServerIp:12345/dolphinscheduler/swagger-ui/index.html`；
- 健康检查：api-server 提供 healthcheck 接口（见 `guide/api/healthcheck`）；
- UI 监控中心：Master/Worker/Alert Server/Database 健康状态、命令统计（`t_ds_command`）、失败命令（`t_ds_error_command`）、审计日志。

---

## 6. 监控体系

### 6.1 Prometheus + Grafana

- 框架：Micrometer，仅支持 Prometheus Exporter；
- 各服务指标端点见端口清单；官方提供开箱 Grafana 面板：源码 `dolphinscheduler-meter/resources/grafana`（demo：`cd dolphinscheduler-meter/src/main/resources/grafana-demo && docker compose up`，访问 `http://localhost:3001`）；
- **生产强烈建议开启 actuator 端点认证**（HTTP Basic）：
  ```yaml
  management:
    security:
      enabled: true
      username: username
      password: password
      exclude: [health,metrics]
  ```
  或 env：`MANAGEMENT_SECURITY_ENABLED/USERNAME/PASSWORD/EXCLUDE`；
  抓取：`curl -u user:pass http://localhost:12345/dolphinscheduler/actuator/prometheus`。

### 6.2 核心业务指标（告警建议关注）

**任务**：
- `ds.task.instance.count`（counter，按 state 切分：timeout/finish/success/fail/stop/retry/submit/failover）
- `ds.task.dispatch.count` / `ds.task.dispatch.failure.count` / `ds.task.dispatch.error.count`
- `ds.task.execution.count.by.type`（按 task_type）
- `ds.task.prepared`（gauge，待提交任务数）
- `ds.task.execution.duration`（histogram）

**工作流**：
- `ds.workflow.instance.running`（gauge，运行中实例数）
- `ds.workflow.instance.count`（按 process.definition.code + state 切分）
- `ds.workflow.create.command.count`

**Master**：`ds.master.overload.count`（过载次数）、`ds.master.consume.command.count`、`ds.master.scheduler.failover.check.count/time`、`ds.master.quartz.job.executed/execution.time`。

**Worker**：`ds.worker.overload.count`、`ds.worker.task`（任务总数）、`ds.worker.execute.queue.size`（等待提交）、`ds.worker.active.execute.thread`（执行中）、`ds.worker.memory.available`(GB)、`ds.worker.cpu.usage`、`ds.worker.memory.usage`、`ds.worker.full.submit.queue.count`（队列打满次数）、`ds.worker.resource.download.count/duration/size`。

**API**：`ds.api.request.count`、`ds.api.response.count`（按 code）、`ds.api.response.time`（按 user_id）、资源上传/下载大小分布。

**Alert**：`ds.alert.send.count`（按 status）、`ds.alert.pending`（待发送）。

**RPC**：`ds.rpc.client.sync.request.exception.count`、`ds.rpc.client.sync.request.duration.time`。

**系统默认**：HikariCP 连接池（active/idle/pending/timeout）、JVM（memory/gc/threads）、Jetty 线程、`system.cpu.usage`、`system.load.average.1m`、`process.files.open`、`logback.events`。

命名规则：点→下划线；数字开头加 `m_`；COUNTER 自动补 `_total` 等。

### 6.3 过载保护（内置自我保护，监控之外的重要机制）

- Master：CPU/JVM/内存/磁盘使用率超 0.7 或并发工作流实例达上限 → 标记繁忙，停止调度；
- Worker：同类阈值 0.8 → 停止接收任务；
- 对应指标 `ds.master.overload.count` / `ds.worker.overload.count` 突增即说明容量不足，需扩容或调阈值。

---

## 7. 日志管理

### 7.1 本地日志

- 服务日志：各 `xxx-server/logs/`；
- 任务日志：logback SiftingAppender 按 `taskAppId` 分文件，基于 `${log.base}`（默认 `/tmp/dolphinscheduler`）；UI 查看日志走 gRPC 从 worker 远程拉取（Web 与 Worker 可不同机）。

### 7.2 远程日志存储（Remote Logging）

任务结束后异步上传日志到远端；查看/下载时本地没有则自动从远端拉回。配置在 api/master/worker 三处 `common.properties`（standalone 一处）：

```properties
remote.logging.enable=true
remote.logging.target=OSS        # 支持 OSS / S3 / GCS / ABS
remote.logging.base.dir=logs
remote.logging.thread.pool.size=10
```

各 target 的 AK/SK/bucket/endpoint 配置项见 `guide/remote-logging`（OSS：`remote.logging.oss.*`；S3：`remote.logging.s3.*` 含 region；GCS：credential 文件路径 + bucket；ABS：account name/key/container）。

---

## 8. 扩容与缩容

### 8.1 扩容（新增 master/worker 节点）

> 原则：一台物理机上不能存在多个 master 进程或多个 worker 进程。若新机器已装过 DS 服务，直接改 `bin/env/install_env.sh` 后重启集群即可。

1. 新机器装 JDK（1.8+，配好 `/etc/profile` 的 JAVA_HOME/PATH）；worker 节点按需装 Hadoop/Hive/Spark 客户端；
2. 获取**与现有集群同版本**安装包（可直接从现有节点复制），解压到统一路径（如 `/opt/dolphinscheduler`）；MySQL 场景把驱动放 `libs`；
3. 创建部署用户 + sudo 免密（所有新机器）；资源上传场景需在 HDFS/MinIO 给部署用户读写权限；
4. **从现有节点拷贝 conf 目录覆盖新节点**，重点核对：数据源连接、ZK 连接、common.properties 资源存储（HDFS 场景确认 core-site.xml/hdfs-site.xml 存在）、dolphinscheduler_env.sh；
5. 软链 JDK：`sudo ln -s /opt/soft/java/bin/java /usr/bin/java`；
6. 修改**所有节点**的 `bin/env/install_env.sh`：
   ```shell
   ips="ds1,ds2,ds3,ds4"
   sshPort="22"
   masters="master01,master02,ds1,ds2"
   workers="worker01:default,worker02:default,ds3:default,ds4:default"  # 格式 host:worker组
   ```
7. 新节点目录授权：`sudo chown -R dolphinscheduler:dolphinscheduler dolphinscheduler`；
8. 重启集群（`bin/stop-all.sh` → `bin/start-all.sh`），`jps` 验证，UI 监控中心确认新节点在线。

### 8.2 缩容

1. 在目标物理机上停止对应 master/worker 服务（`dolphinscheduler-daemon.sh stop ...`），`jps` 确认进程已消失；
2. 修改**所有节点**的 `install_env.sh`，从 ips/masters/workers 中移除该节点。

### 8.3 K8s 扩缩容

见第 10.3 节（kubectl scale / KEDA）。

---
