---
title: "Hadoop 3.5.0（02）：网络端口与防火墙矩阵"
date: 2026-12-02T10:00:00+08:00
draft: false
description: "主动/被动方向定义、官网默认端口总表、随机端口治理、服务间调用链、按角色的防火墙策略、可直接提交的申请单模板与五元组 CSV、firewalld/iptables/云安全组落地、Kerberos 下的端口变化、连通性探测脚本与实战案例。"
tags: ["Hadoop", "防火墙", "网络"]
series: "Hadoop 3.5.0 运维"
---

> 端口默认值全部抓取自官网 r3.5.0 的 hdfs-default.xml / yarn-default.xml / mapred-default.xml，整理日期 2026-07-28；外部组件（ZooKeeper / Kerberos / 生态组件）端口已单独标注来源，落地前请核对各自文档。
>
> **本系列**：[01 部署、HA 与运维](/posts/hadoop-01-deploy-ops/) · [02 网络端口与防火墙矩阵](/posts/hadoop-02-network-firewall/) · [03 上 Kubernetes](/posts/hadoop-03-kubernetes/) · 配套脚本 [hadoop-port-probe.sh](/scripts/hadoop-port-probe.sh)

---

## 0. 先定义方向：主动 vs 被动

防火墙申请单里最容易扯皮的就是方向。本文统一术语：

| 术语 | 含义 | 在策略里的体现 |
|---|---|---|
| **被动开启（Ingress / 入站）** | 本机作为**服务端监听**，等别人来连 | 放行 `目的=本机:端口` 的入站规则；本机必须 `LISTEN` |
| **主动开启（Egress / 出站）** | 本机作为**客户端发起**连接 | 放行 `源=本机 → 目的:端口` 的出站规则；对端需有对应入站规则 |
| **回程（Established）** | 已建立连接的反向包 | 有状态防火墙自动放行（`state ESTABLISHED,RELATED`），**不需要单独申请** |

**关键认知**：Hadoop 的一条业务链路 = 一端的"主动" + 另一端的"被动"。申请单必须成对写，否则只批一半等于没批。

**网段分区建议（DevOps 落地前提）**：

| 分区 | 用途 | 典型成员 |
|---|---|---|
| `MGMT`（管理网） | SSH、监控采集、配置分发、堡垒机 | 所有节点的管理网卡 |
| `CLIENT`（业务网） | 作业提交、数据读写、Web UI 访问 | 网关机、调度平台、BI、数据科学家工位 |
| `DATA`（数据网） | DN 数据传输/复制、shuffle、balancer | 所有 worker 节点的数据网卡 |
| `HA`（仲裁网，可选） | ZK、JN、ZKFC | master 节点 |

多网卡时用 `*-bind-host` 系列属性把服务绑到指定网卡（见第 9 节），否则默认 `0.0.0.0` 全网卡监听。

---

## 1. 端口总表（官网默认值）

### 1.1 HDFS

| 端口 | 协议 | 属性 | 默认值 | 监听角色 | 谁来连（主动方） | 用途 | 必开 |
|---|---|---|---|---|---|---|---|
| **8020** | TCP/IPC | `dfs.namenode.rpc-address` | 空（描述默认 8020） | NameNode | 客户端、DN、AM、NM、SNN、所有 Hadoop 进程 | **客户端元数据 RPC**（最核心端口） | ✅ |
| **9870** | HTTP | `dfs.namenode.http-address` | `0.0.0.0:9870` | NameNode | 运维浏览器、监控、`fetchImage` | NN Web UI / JMX / REST | ✅ |
| 9871 | HTTPS | `dfs.namenode.https-address` | `0.0.0.0:9871` | NameNode | 同上（安全模式） | NN Web UI（HTTPS） | 安全模式✅ |
| 8022（自选示例）* | TCP/IPC | `dfs.namenode.servicerpc-address` | **官方无默认端口**；未配置时回退到 `dfs.namenode.rpc-address`(8020) | NameNode | DataNode、BackupNode、ZKFC | DN 心跳/块报告专用 RPC（与客户端流量隔离） | 建议✅ |
| * | TCP/IPC | `dfs.namenode.lifeline.rpc-address` | 空 | NameNode | ZKFC | 独立健康探测 RPC（主 RPC 卡死时避免误判 failover） | HA 建议✅ |
| **9866** | TCP | `dfs.datanode.address` | `0.0.0.0:9866` | DataNode | 客户端读写、其他 DN（复制/pipeline）、balancer/mover | **数据传输端口**（流量最大） | ✅ |
| **9867** | TCP/IPC | `dfs.datanode.ipc.address` | `0.0.0.0:9867` | DataNode | NameNode、客户端（短路读协商）、dfsadmin | DN IPC（块恢复、`shutdownDatanode`、`reconfig`、短路本地读） | ✅ |
| 9864 | HTTP | `dfs.datanode.http.address` | `0.0.0.0:9864` | DataNode | 浏览器（经 NN UI 跳转）、监控 | DN Web UI / JMX | ✅ |
| 9865 | HTTPS | `dfs.datanode.https.address` | `0.0.0.0:9865` | DataNode | 同上（安全模式） | DN Web UI（HTTPS） | 安全模式✅ |
| 50475 | HTTPS | `datanode.https.port` | `50475` | DataNode | — | 旧版 DN HTTPS 端口（遗留属性，一般不用） | ❌ |
| **8485** | TCP/IPC | `dfs.journalnode.rpc-address` | `0.0.0.0:8485` | JournalNode | Active NN（写 edits）、Standby NN（tail edits） | **QJM 编辑日志同步**（HA 命脉） | HA✅ |
| 8480 | HTTP | `dfs.journalnode.http-address` | `0.0.0.0:8480` | JournalNode | 浏览器、监控、`bootstrapStandby` | JN Web UI / JMX | HA✅ |
| 8481 | HTTPS | `dfs.journalnode.https-address` | `0.0.0.0:8481` | JournalNode | 同上（安全模式） | JN Web UI（HTTPS） | 安全模式✅ |
| **8019** | TCP/IPC | `dfs.ha.zkfc.port` | `8019` | ZKFC（每台 NN 主机） | `hdfs haadmin`、对端 ZKFC | ZKFC RPC（手动 failover / 状态查询） | HA✅ |
| 9868 | HTTP | `dfs.namenode.secondary.http-address` | `0.0.0.0:9868` | SecondaryNameNode | 浏览器、监控 | SNN Web UI（**HA 集群不部署 SNN**） | 非HA✅ |
| 9869 | HTTPS | `dfs.namenode.secondary.https-address` | `0.0.0.0:9869` | SecondaryNameNode | 同上 | SNN Web UI（HTTPS） | 非HA |
| 50100 | TCP/IPC | `dfs.namenode.backup.address` | `0.0.0.0:50100` | BackupNode | NN | BackupNode RPC（可选） | ❌ |
| 50105 | HTTP | `dfs.namenode.backup.http-address` | `0.0.0.0:50105` | BackupNode/CheckpointNode | 浏览器 | Backup/Checkpoint UI | ❌ |
| 8590 | HTTP | `dfs.balancer.http-address` | `0.0.0.0:8590` | Balancer（asService 模式） | 浏览器、监控 | Balancer Web UI | 服务模式✅ |
| 8591 | HTTPS | `dfs.balancer.https-address` | `0.0.0.0:8591` | Balancer | 同上 | Balancer Web UI（HTTPS） | 服务模式 |
| —（不监听） | — | `dfs.balancer.address` | `0.0.0.0:0` | Balancer | — | **仅用于 keytab Kerberos 登录的主机名**（配合 `dfs.balancer.keytab.enabled`），**不是监听端口，不需要防火墙规则** | ❌ |
| —（不监听） | — | `dfs.mover.address` | `0.0.0.0:0` | Mover | — | 同上（配合 `dfs.mover.keytab.enabled`） | ❌ |
| **随机** | HTTP | `dfs.datanode.http.internal-proxy.port` | `0` | DataNode | NameNode | NN UI 内嵌代理 DN 页面用，**运行时随机选端口** | ⚠️见§2 |
| 2049 | TCP | `nfs.server.port` | `2049` | NFS Gateway | NFS 客户端 | HDFS NFSv3 网关 | 用NFS才开 |
| 4242 | TCP | `nfs.mountd.port` | `4242` | NFS Gateway | NFS 客户端 | mount 守护进程 | 用NFS才开 |

\* **关于 servicerpc 端口的重要更正**：`hdfs-default.xml` 中 `dfs.namenode.servicerpc-address` 的值为**空**，官方描述明确 "If the value of this property is unset the value of `dfs.namenode.rpc-address` will be used as the default"——即**Hadoop 不为它提供任何默认端口**，源码 `DFSConfigKeys.java` 中也不存在对应端口常量。网络流传的 "9820" 在 Hadoop 官方源码与三份 default.xml 中**均不存在**（已全文检索确认），本文统一用 **8022** 作为自选示例端口。若要隔离 DN 心跳与客户端流量，端口由你自行选定并写入配置，防火墙按你实际配置的值申请。

\*\* 关于 `dfs.namenode.rpc-address` 的 8020：`hdfs-default.xml` 中该值同样为空，8020 来自源码常量 `HdfsClientConfigKeys.DFS_NAMENODE_RPC_PORT_DEFAULT = 8020`，且属性描述原文写明 "The NameNode's default RPC port is 8020"——**8020 是官方默认，可信**。

### 1.2 YARN

| 端口 | 协议 | 属性 | 默认值 | 监听角色 | 谁来连（主动方） | 用途 | 必开 |
|---|---|---|---|---|---|---|---|
| **8032** | TCP/IPC | `yarn.resourcemanager.address` | `${rm.hostname}:8032` | ResourceManager | **客户端**（yarn CLI、spark-submit、提交作业的网关） | 作业提交 / 应用管理 RPC | ✅ |
| **8030** | TCP/IPC | `yarn.resourcemanager.scheduler.address` | `${rm.hostname}:8030` | ResourceManager | **ApplicationMaster**（跑在各 NM 容器里） | AM 申请/释放资源 RPC | ✅ |
| **8031** | TCP/IPC | `yarn.resourcemanager.resource-tracker.address` | `${rm.hostname}:8031` | ResourceManager | **NodeManager** | NM 心跳上报资源与容器状态 | ✅ |
| 8033 | TCP/IPC | `yarn.resourcemanager.admin.address` | `${rm.hostname}:8033` | ResourceManager | `yarn rmadmin`（运维机） | RM 管理命令（HA 切换、刷新队列） | ✅ |
| **8088** | HTTP | `yarn.resourcemanager.webapp.address` | `${rm.hostname}:8088` | ResourceManager | 浏览器、监控、REST 调用方 | RM Web UI / REST API | ✅ |
| 8090 | HTTPS | `yarn.resourcemanager.webapp.https.address` | `${rm.hostname}:8090` | ResourceManager | 同上（安全模式） | RM Web UI（HTTPS） | 安全模式✅ |
| **随机** | TCP/IPC | `yarn.nodemanager.address` | `${nm.hostname}:0` | NodeManager | AM、RM | **容器管理 RPC（ContainerManager）——默认端口 0，OS 随机分配** | ⚠️必须固定，见§2 |
| 8040 | TCP/IPC | `yarn.nodemanager.localizer.address` | `${nm.hostname}:8040` | NodeManager | 容器（localizer 子进程） | 资源本地化（下载 jar/文件到 local-dirs） | ✅ |
| 8042 | HTTP | `yarn.nodemanager.webapp.address` | `${nm.hostname}:8042` | NodeManager | 浏览器（RM UI 跳转）、监控、`yarn logs` | NM Web UI / 容器日志页 / JMX | ✅ |
| 8044 | HTTPS | `yarn.nodemanager.webapp.https.address` | `0.0.0.0:8044` | NodeManager | 同上（安全模式） | NM Web UI（HTTPS） | 安全模式✅ |
| **13562** | HTTP | `mapreduce.shuffle.port` | `13562` | NodeManager（ShuffleHandler 辅助服务） | **其他节点的 Reduce/AM 容器** | **MapReduce shuffle：跨节点拉取 map 输出** | MR✅ |
| 8048 | TCP/IPC | `yarn.nodemanager.collector-service.address` | `${nm.hostname}:8048` | NodeManager | AM（ATS v2 写入方） | Timeline Collector 服务（ATS v2） | ATSv2✅ |
| 8049 | TCP/IPC | `yarn.nodemanager.amrmproxy.address` | `0.0.0.0:8049` | NodeManager | 本机 AM 容器 | AMRMProxy（Federation/AM 代理） | Federation✅ |
| 10200 | TCP/IPC | `yarn.timeline-service.address` | `${ts.hostname}:10200` | Timeline Server | AM / NM（写事件） | ATS v1 RPC | ATSv1✅ |
| 8188 | HTTP | `yarn.timeline-service.webapp.address` | `${ts.hostname}:8188` | Timeline Server | 浏览器、RM UI 跳转 | ATS Web UI / REST | ATSv1✅ |
| 8190 | HTTPS | `yarn.timeline-service.webapp.https.address` | `${ts.hostname}:8190` | Timeline Server | 同上 | ATS Web UI（HTTPS） | 安全模式 |
| 8188/8190 | HTTP(S) | `yarn.timeline-service.reader.webapp.address` | 继承 `webapp.address` | ATS v2 Reader | 浏览器、RM UI | ATS v2 Reader UI（默认与 v1 同端口） | ATSv2✅ |
| 8045 | TCP/IPC | `yarn.sharedcache.client-server.address` | `0.0.0.0:8045` | SharedCacheManager | 客户端 | SCM 客户端接口 | 用SCM才开 |
| 8046 | TCP/IPC | `yarn.sharedcache.uploader.server.address` | `0.0.0.0:8046` | SharedCacheManager | NodeManager | SCM 上传接口 | 用SCM才开 |
| 8047 | TCP/IPC | `yarn.sharedcache.admin.address` | `0.0.0.0:8047` | SharedCacheManager | 运维 CLI | SCM 管理接口 | 用SCM才开 |
| 8788 | HTTP | `yarn.sharedcache.webapp.address` | `0.0.0.0:8788` | SharedCacheManager | 浏览器 | SCM Web UI | 用SCM才开 |
| 8089 | HTTP | `yarn.router.webapp.address` | `0.0.0.0:8089` | YARN Router | 浏览器、客户端 | Federation Router UI | Federation✅ |
| 8091 | HTTPS | `yarn.router.webapp.https.address` | `0.0.0.0:8091` | YARN Router | 同上 | Router UI（HTTPS） | Federation |
| 8069 | HTTP | `yarn.federation.gpg.webapp.address` | `0.0.0.0:8069` | Global Policy Generator | 浏览器 | Federation GPG UI | Federation |
| 8070 | HTTPS | `yarn.federation.gpg.webapp.https.address` | `0.0.0.0:8070` | GPG | 同上 | GPG UI（HTTPS） | Federation |
| 3476 | HTTP | `...gpu.docker-plugin.nvidia-docker-v1.endpoint` | `http://localhost:3476/v1.0/docker/cli` | nvidia-docker-plugin（本机） | NodeManager | GPU 容器运行时（仅本机 loopback） | GPU节点 |

> 注：`yarn.resourcemanager.hostname` 与 `yarn.nodemanager.hostname` 默认均为 `0.0.0.0`（全网卡监听）；`yarn.resourcemanager.bind-host` / `yarn.nodemanager.bind-host` 默认空，设置后可把"通告地址"与"实际绑定网卡"分离——多网卡环境必用。
> `yarn.registry.dns.bind-address`（YARN Service 的内置 DNS，默认 53）与 `yarn.webapp.api-service.address` 未在本次抓取的可见片段中出现，启用 YARN Service / API Service 前请查 `yarn-default.xml` 原文确认。

### 1.3 MapReduce JobHistory

| 端口 | 协议 | 属性 | 默认值 | 监听角色 | 谁来连 | 用途 |
|---|---|---|---|---|---|---|
| 10020 | TCP/IPC | `mapreduce.jobhistory.address` | `0.0.0.0:10020` | JobHistory Server | MR 客户端、AM | JHS IPC（作业状态查询） |
| **19888** | HTTP | `mapreduce.jobhistory.webapp.address` | `0.0.0.0:19888` | JobHistory Server | 浏览器、RM UI 跳转 | JHS Web UI |
| 19890 | HTTPS | `mapreduce.jobhistory.webapp.https.address` | `0.0.0.0:19890` | JobHistory Server | 同上（安全模式） | JHS Web UI（HTTPS） |
| 10033 | TCP/IPC | `mapreduce.jobhistory.admin.address` | `0.0.0.0:10033` | JobHistory Server | 运维 CLI | JHS 管理接口 |
| **随机** | TCP | `yarn.app.mapreduce.am.job.client.port-range` | 空 | MR AM 容器 | **所有节点的 Map/Reduce task** + MR 客户端 | **一个属性管两个端口**：① task↔AM 的 `TaskUmbilicalProtocol`（心跳、领任务）② client→AM 查作业状态。空=OS 随机大端口 ⚠️见§2、§11 |
| **随机** | TCP | `yarn.app.mapreduce.am.webapp.port-range` | 空 | MR AM 容器 | 浏览器（AM 进度页） | AM Web UI 端口；空=OS 随机大端口 ⚠️见§2、§11 |

### 1.4 外部依赖组件（非 Hadoop 官网，标准默认值）

| 组件 | 端口 | 协议 | 方向 | 用途 | 来源 |
|---|---|---|---|---|---|
| **ZooKeeper** | 2181 | TCP | ZKFC / RM / 客户端 → ZK | 客户端连接（HA 选举、RM 状态存储） | ZooKeeper 官方默认 |
| ZooKeeper | 2888 | TCP | Follower → Leader | 集群内数据同步 | ZooKeeper 官方默认 |
| ZooKeeper | 3888 | TCP | ZK 节点互连 | Leader 选举 | ZooKeeper 官方默认 |
| ZooKeeper | 8080 | HTTP | 浏览器/监控 → ZK | AdminServer（ZK 3.5+，**注意与其他 8080 服务冲突**） | ZooKeeper 官方默认 |
| **Kerberos KDC** | 88 | TCP+UDP | 所有节点 → KDC | 票据获取（TGT/服务票） | MIT Kerberos 标准 |
| Kerberos kadmin | 749 | TCP | 运维机 → KDC | 管理员操作 | MIT Kerberos 标准 |
| Kerberos kpasswd | 464 | TCP+UDP | 所有节点 → KDC | 改密码 | MIT Kerberos 标准 |
| NTP/chrony | 123 | UDP | 所有节点 → 时间源 | 时钟同步（**Kerberos 强依赖，偏差>5min 直接认证失败**） | 标准 |
| DNS | 53 | TCP+UDP | 所有节点 → DNS | 正反向解析（**Hadoop 全链路依赖 FQDN**） | 标准 |
| HTTPFS | **14000** | HTTP | REST 客户端 → HTTPFS | HDFS REST 网关 | ✅已核实：`httpfs-default.html` 的 `httpfs.http.port=14000` |
| KMS | **9600** | HTTP | NN/客户端 → KMS | 透明加密密钥管理 | ✅已核实：`kms-default.html` 的 `hadoop.kms.http.port=9600` |

### 1.5 生态组件（Spark/Flink 已核官方文档；Hive/HBase/Kafka/监控为行业通用默认值，落地前逐个核对）

| 组件 | 端口 | 用途 |
|---|---|---|
| Hive Metastore | 9083 | Thrift 元数据服务（Spark/Flink/MR 都要连） |
| HiveServer2 | 10000 / 10002 | JDBC / Web UI |
| Spark Driver UI | `spark.ui.port`=**4040**（被占用时按 `spark.port.maxRetries`=**16** 递增重试） | 作业运行期 UI，在 driver 所在节点 |
| Spark History Server | `spark.history.ui.port`=**18080** | 历史作业 UI |
| Spark Driver RPC | `spark.driver.port`=**随机** | executor → driver 通信（**必须固定**） |
| Spark BlockManager | `spark.blockManager.port`=**随机**；`spark.driver.blockManager.port` 默认继承前者 | driver/executor 间 block 传输：shuffle 数据、缓存块、broadcast（**必须固定**） |
| Spark External Shuffle Service | `spark.shuffle.service.port`=**7337** | 外部 shuffle 服务（固定端口，与 MR 的 13562 相互独立） |
| Flink TaskManager | `taskmanager.data.port`=**0（随机）**、`taskmanager.rpc.port`=**"0"（随机）** | TM 间数据交换与 RPC（**必须固定或给区间**） |
| Flink Blob Server | `blob.server.port`=**"0"（随机）** | jar/制品分发 |
| HBase Master | 16000 / 16010 | RPC / Web UI |
| HBase RegionServer | 16020 / 16030 | RPC / Web UI |
| Kafka Broker | 9092 | 客户端接入 |
| Prometheus | 9090 | 采集与查询 |
| Grafana | 3000 | 看板 |
| node_exporter | 9100 | 主机指标 |
| JMX exporter | 自定义（如 7001-7010） | Hadoop 各守护进程 JMX 暴露 |

---

## 2. ⚠️ 随机端口治理（DevOps 第一道坎）

防火墙精确策略的天敌是 ephemeral 端口。官网默认值里**有 4 处真正需要治理的随机端口**，不治理就只能放通整个高位端口段（等于没防护）：

| 属性 | 默认 | 风险 | 治理方法 |
|---|---|---|---|
| `yarn.nodemanager.address` | `${nm.hostname}:0` | **每个 NM 重启后端口都变**；AM/RM 连不上容器管理器 | 显式设固定端口，如 `${nm.hostname}:45454`（全集群统一） |
| `yarn.app.mapreduce.am.job.client.port-range` | 空（全 ephemeral） | **跨节点的 Map/Reduce task 连不上 AM 的 umbilical 端口 → 部分 task 通信失败**；客户端也查不到作业状态 | 设范围，如 `50100-50200`（详见 §11 实战案例） |
| `yarn.app.mapreduce.am.webapp.port-range` | 空（全 ephemeral） | AM 进度页打不开 | 设范围，如 `50200-50300` |
| `dfs.datanode.http.internal-proxy.port` | `0`（运行时随机） | NN UI 代理 DN 页面走随机端口 | 设固定值，如 `9863` |

> **两个"看着像随机端口但不是"的陷阱**（已核对官方描述原文）：`dfs.balancer.address` 与 `dfs.mover.address` 默认值确实是 `0.0.0.0:0`，但官方描述为 "The hostname used for a keytab based Kerberos login"（分别配合 `dfs.balancer.keytab.enabled` / `dfs.mover.keytab.enabled`）——它们**只是 keytab 登录用的主机名，不是监听端口，不需要任何防火墙规则，也不需要"固定"**。真正对外提供 HTTP 的是 `dfs.balancer.http-address`(8590) / `dfs.balancer.https-address`(8591)。

**端口区间字符串的权威格式**（源码 `Configuration.IntegerRanges` javadoc 原文，已核实）：

> "It parses strings of the form: `2-3,5,7-` where ranges are separated by comma and the lower/upper bounds are separated by dash. Either the lower or upper bound may be omitted meaning all values up to or over."

即：**逗号分隔多段、短横线分隔上下界、任一边可省略**。`50100-50200` = 闭区间；`50100-50200,50300-50400` = 两段；`50100-` = 50100 及以上（**慎用，等于放开一大片**）。

**还有非 Hadoop 但同集群的随机端口**（均已核对各自官方文档）：Spark `spark.driver.port` / `spark.blockManager.port`（随机）、Flink `taskmanager.data.port` / `taskmanager.rpc.port` / `blob.server.port`（默认 0）、Tez AM↔task 端口、容器内应用自起的服务端口。这些要么固定，要么在防火墙里为 `DATA` 网段放通一个明确的高位区间（如 `30000-65535` 仅限集群内部互访，绝不对 CLIENT/MGMT 开放）。

**推荐做法（写进集群基线配置）**：

```xml
<!-- yarn-site.xml：固定 NM 容器管理端口 -->
<property>
  <name>yarn.nodemanager.address</name>
  <value>${yarn.nodemanager.hostname}:45454</value>
</property>

<!-- mapred-site.xml：固定 MR AM 端口范围 -->
<property>
  <name>yarn.app.mapreduce.am.job.client.port-range</name>
  <value>50100-50200</value>
</property>
<property>
  <name>yarn.app.mapreduce.am.webapp.port-range</name>
  <value>50200-50300</value>
</property>

<!-- hdfs-site.xml：固定 DN 内部代理端口 -->
<property>
  <name>dfs.datanode.http.internal-proxy.port</name>
  <value>9863</value>
</property>
```

> 治理完成后，用 §8 的探测脚本验证所有端口都是**确定值**，再提交防火墙申请单。否则申请单里写"随机"，网络组一定会打回。

---

## 3. 服务间流量运转（调用链）

### 3.1 场景 A：客户端提交一个 MapReduce / Spark 作业（最完整链路）

```text
① 提交          CLIENT ──TCP:8032──▶ RM            (yarn.resourcemanager.address，作业提交)
② 元数据        CLIENT ──TCP:8020──▶ NN(active)    (dfs.namenode.rpc-address，查输入分片/写输出)
③ 启动 AM       RM ──分配容器──▶ NM                  (RM 不主动连 NM；NM 通过 8031 心跳拉取指令)
                NM 心跳:  NM ──TCP:8031──▶ RM       (resource-tracker，上报资源+接收容器调度)
④ AM 要资源     AM容器 ──TCP:8030──▶ RM             (scheduler.address，allocate/release)
⑤ AM 读写 HDFS  AM容器 ──TCP:8020──▶ NN             (元数据)
                AM容器 ──TCP:9866──▶ DN             (实际数据 I/O，直连)
⑥ 容器本地化    容器 ──TCP:8040──▶ 本机 NM          (localizer，下载 jar/依赖)
⑦ 容器管理      AM/RM ──TCP:45454(固定后)──▶ NM     (yarn.nodemanager.address，ContainerManager)
⑧ Map 输出      Map容器 写本地 NM local-dirs（不出网）
⑨ Shuffle       Reduce容器(节点B) ──HTTP:13562──▶ NM(节点A)   (mapreduce.shuffle.port，跨节点拉 map 输出)
⑩ 数据落盘      Reduce容器 ──TCP:9866──▶ DN          (写结果到 HDFS)
⑪ 日志聚合      NM ──TCP:8020/9866──▶ NN/DN         (容器结束后把日志写到 yarn.nodemanager.remote-app-log-dir)
⑫ 历史查询      浏览器 ──HTTP:8088──▶ RM UI
                RM UI 跳转 ──HTTP:19888──▶ JHS       (作业详情)
                JHS ──TCP:8020/9866──▶ NN/DN         (读 /mr-history/done 下的历史文件)
                浏览器 ──HTTP:8188──▶ ATS            (应用事件时间线)
```

**防火墙含义**：
- `CLIENT → RM:8032`、`CLIENT → NN:8020`、`CLIENT → DN:9866` 三条是**业务网必须**（客户端直连 DN 读写，不是只连 NN！这是最常被漏批的一条）。
- `worker 节点之间 13562/9866/45454` 是**数据网内部全互通**（shuffle 和复制都是节点间网状流量）。
- `NM → RM:8031`、`AM → RM:8030` 是 worker → master 的**主动出站**。
- Web UI 是**浏览器直达每个守护进程**（RM UI 不做反向代理到 JHS/NM/ATS，只给超链接），所以运维网段要能直达 8088/19888/8042/8188/9870/9864。

### 3.2 场景 B：HDFS 读文件

```text
CLIENT ──8020──▶ NN(active)     getBlockLocations（拿块位置）
CLIENT ──9866──▶ DN1             读块数据（直连，NN 不经手数据）
       ──9866──▶ DN2             副本就近/失败切换（dfs.client.max.block.acquire.failures=3）
[短路读] 同机容器 ──Unix Socket──▶ 本机 DN  （dfs.client.read.shortcircuit=true 时走 9867 IPC 协商 + 域套接字，绕过 TCP）
```

### 3.3 场景 C：HDFS 写文件（pipeline 复制）

```text
CLIENT ──8020──▶ NN              create / addBlock（申请块与 DN 列表）
CLIENT ──9866──▶ DN1 ──9866──▶ DN2 ──9866──▶ DN3    pipeline 串行复制（DN 之间互连！）
DN1/2/3 ──8020 或 8022──▶ NN     块报告 / 心跳（servicerpc 隔离，8022 为自选示例）
失败重试: dfs.client.pipeline.recovery.max-retries=5, locateFollowingBlock.retries=5
```

**防火墙含义**：`DN → DN:9866` 是**数据网内部必须全互通**（副本复制、balancer 搬块、decommission 重复制全走这条）。只在 worker↔worker 之间放行，不要对 CLIENT 开放 DN→DN。

### 3.4 场景 D：HDFS HA failover（自动）

```text
常态:  ZKFC(每台NN主机) ──2181──▶ ZK quorum        持有会话 + 抢临时 lock znode
       Active NN ──8485──▶ JN多数派                  写 edits（只有 Active 能写）
       Standby NN ──8485──▶ JN                       tail edits 保持同步
       ZKFC ──8020/lifeline──▶ 本机 NN               周期健康 ping
       DN ──8020+8022──▶ 所有 NN                     心跳/块报告发给每一个 NN（8022 仅当显式配置 servicerpc）

故障:  Active NN 崩溃 → ZK 会话过期 → lock znode 删除
       Standby 侧 ZKFC 抢到锁 → 先执行 fencing（sshfence 走 SSH:22 到旧 Active 主机 fuser 杀进程）
       → 提升本机 NN 为 Active（提升前确保读完 JN 全部 edits）
       检测窗口: ha.zookeeper.session-timeout.ms 默认 5 秒

客户端: 按 dfs.client.failover.proxy.provider 轮询 NN 列表找到新 Active
        （ConfiguredFailoverProxyProvider 顺序试 / RequestHedgingProxyProvider 并发探测）
```

**防火墙含义**：
- `NN主机 → ZK:2181`、`NN → JN:8485` 是 HA 命脉，建议走独立 `HA` 网段。
- **fencing 用 sshfence 时需要 NN 主机之间 SSH:22 互通**（且免密）。这是安全团队最常质疑的一条——替代方案：改用 `shell(...)` 调 IPMI/Redfish 或云 API  fencing，就不需要节点间 SSH。
- `DN → 所有 NN`（不只是 Active），因为 DN 要向每个 NN 发心跳。

### 3.5 场景 E：YARN RM HA failover

```text
RM1/RM2 ──2181──▶ ZK            内嵌 ActiveStandbyElector（无需独立 ZKFC 进程）
RM ──2181──▶ ZK                  ZKRMStateStore 读写应用状态（单写者，天然防脑裂）
NM/AM/Client 轮询所有 RM 找 Active（yarn.client.failover-proxy-provider）
Standby RM 的 8088 请求自动 302 到 Active（About 页除外）；REST 同样重定向
LB 健康探测: http://RM/isActive → Active 返回 200，否则 405
```

**防火墙含义**：客户端/NM 必须能访问**所有 RM 的 8032/8030/8031/8088**（不能只配 Active），否则 failover 后连不上。LB 探测源（如 AWS/Azure 健康检查网段）要能访问 8088。

### 3.6 场景 F：滚动升级（DN 优雅下线）

```text
运维机 ──8020──▶ NN              dfsadmin -rollingUpgrade prepare / query / finalize
运维机 ──8020──▶ NN              dfsadmin -shutdownDatanode <DN>:9867 upgrade
                                 ↑ 注意：dfsadmin 连的是 NN，参数里的 <DN_HOST:IPC_PORT> 是 DN 的 9867
运维机 ──9867──▶ DN              dfsadmin -getDatanodeInfo <DN>:9867 确认已关闭（类似 ping）
客户端 ──9866──▶ 该DN            被建议等待重启（upgrade 模式启用快速启动）；超时则忽略该节点
```

### 3.7 场景 G：节点下线 / 维护（decommission）

```text
运维机 ──8020──▶ NN              dfsadmin -refreshNodes（重读 dfs.hosts/exclude 或 JSON）
NN 内部调度重复制:  其他DN ──9866──▶ 其他DN     块复制（数据网内部流量，可能打满带宽）
运维机 ──8020──▶ NN              dfsadmin -report / fsck -maintenance 查状态
卡住时:  运维机 ──8020──▶ NN     dfsadmin -evictWriters <DN>:9867   驱逐慢写客户端
         运维机 ──8020──▶ NN     dfsadmin -listOpenFiles -blockingDecommission  找阻塞文件
```

**防火墙含义**：decommission 会在数据网产生**大量 DN→DN:9866 东西向流量**，限流靠 `dfs.datanode.balance.bandwidthPerSec`（**官方默认 `100m`**，即 100MB/s，已核实）/ `dfsadmin -setBalancerBandwidth`（运行时覆盖且不持久），不是靠防火墙。

### 3.8 场景 H：监控采集（Prometheus 拉模型）

```text
Prometheus ──HTTP──▶ 各守护进程的 JMX/REST 端点：
  9870 (NN) / 9864 (DN) / 8480 (JN) / 8088 (RM) / 8042 (NM) / 19888 (JHS) / 8188 (ATS)
  或经 jmx_exporter 暴露的自定义端口（如 7001-7010）
告警通道: Alertmanager ──▶ 钉钉/企微/邮件（出站 443/25）
```

**防火墙含义**：监控网段（`MGMT`）需要能**主动访问所有节点的 HTTP 端口**。这是"被动开启"里最容易被忽略的一类——业务方只申请了 RPC 端口，忘了监控。

---

## 4. 按角色的防火墙策略清单

### 4.1 NameNode 节点（含 Standby / ZKFC / 可选 JN）

**被动开启（入站，本机监听）**

| 端口 | 允许源 | 用途 |
|---|---|---|
| 8020 | CLIENT 网段、所有 worker（DATA 网段）、master 网段 | 客户端 RPC + DN 心跳（未分离 servicerpc 时） |
| 8022（自选示例，仅当显式配置 servicerpc） | 仅 worker 节点（DATA 网段） | DN 心跳/块报告专用，与客户端隔离 |
| lifeline RPC 端口 | 仅本机 ZKFC / 同机 | 健康探测 |
| 9870 / 9871 | MGMT 网段、CLIENT 网段（按需） | Web UI / JMX / REST |
| 8019 | MGMT 网段（运维机）、对端 NN 主机 | ZKFC RPC（haadmin） |
| 8480 / 8481 / 8485 | 仅 NN 主机（HA 网段） | JN（若与 NN 同机部署） |
| 22 | 堡垒机 / MGMT | SSH（含 sshfence 来源） |

**主动开启（出站，本机发起）**

| 目的 | 端口 | 用途 |
|---|---|---|
| ZK quorum | 2181 | ZKFC 选举/会话 |
| JN 全体 | 8485 | 写/tail edits |
| 对端 NN 主机 | 22 | sshfence（若用 sshfence） |
| 所有 DN | 9867 | 块恢复、`reconfig`、`shutdownDatanode` 指令 |
| DNS / NTP / KDC | 53 / 123 / 88,464 | 基础依赖 |
| 其他 NN | 8020 | `bootstrapStandby`、failover 探测 |

### 4.2 DataNode / NodeManager 节点（worker）

**被动开启（入站）**

| 端口 | 允许源 | 用途 |
|---|---|---|
| 9866 | CLIENT 网段 + 所有 worker（DATA 网段） | 数据读写 + DN 间复制 + shuffle 数据源 |
| 9867 | NN 主机、MGMT 运维机 | DN IPC（块恢复、dfsadmin DN 级命令、短路读协商） |
| 9864 / 9865 | MGMT、CLIENT（按需） | DN Web UI / JMX |
| 9863（固定后） | 仅 NN 主机 | DN 内部 HTTP 代理 |
| 45454（固定后的 NM address） | 所有 worker（AM 跨节点） + master | ContainerManager RPC |
| 8040 | 仅本机容器（同节点） | localizer |
| 8042 / 8044 | MGMT、CLIENT（按需） | NM Web UI / 容器日志页 |
| 13562 | 所有 worker（DATA 网段） | MR shuffle（跨节点拉 map 输出） |
| 8048 | 所有 worker | ATS v2 collector（若启用） |
| 30000-65535（或固定范围） | **仅集群内部 worker 互访** | 容器/AM/Spark BlockManager 等 ephemeral |
| 22 | 堡垒机 / MGMT | SSH |

**主动开启（出站）**

| 目的 | 端口 | 用途 |
|---|---|---|
| 所有 NN | 8020 / 8022(自选) / lifeline | 心跳、块报告、注册 |
| RM 全体（HA 下所有 RM） | 8031 | NM 资源上报心跳 |
| RM 全体 | 8030 | 本机 AM 容器申请资源 |
| RM 全体 | 8032 | 本机提交的客户端（若有） |
| 所有 DN | 9866 | 复制、balancer 搬块、shuffle 拉取 |
| 所有 NM | 13562 | shuffle |
| NN + DN | 8020 / 9866 | 日志聚合写 HDFS |
| ATS | 10200 / 8048 | 事件上报 |
| ZK | 2181 | 若本机跑 ZK 客户端（一般不需要） |
| DNS / NTP / KDC | 53 / 123 / 88,464 | 基础依赖 |
| 镜像仓库 / 制品库 | 443 | 容器镜像、jar 依赖（若用 Docker container executor） |

### 4.3 ResourceManager 节点

**被动开启（入站）**

| 端口 | 允许源 | 用途 |
|---|---|---|
| 8032 | CLIENT 网段、所有 worker | 作业提交 |
| 8030 | 所有 worker（AM 容器所在节点） | AM 资源协商 |
| 8031 | 所有 worker（NM） | NM 心跳 |
| 8033 | MGMT 运维机 | `yarn rmadmin`（含 HA 切换） |
| 8088 / 8090 | MGMT、CLIENT（按需）、LB 健康检查源 | Web UI / REST |
| 22 | 堡垒机 / MGMT | SSH |

**主动开启（出站）**

| 目的 | 端口 | 用途 |
|---|---|---|
| ZK quorum | 2181 | HA 选举 + ZKRMStateStore |
| 对端 RM | 8033 / 8088 | HA 状态查询、Web 重定向 |
| NN + DN | 8020 / 9866 | RM 状态存储（若用 FileSystemRMStateStore）、日志聚合目录 |
| ATS | 10200 / 8188 | 事件发布与查询 |
| DNS / NTP / KDC | 53 / 123 / 88,464 | 基础依赖 |

> RM **不主动连 NM**：NM 通过 8031 心跳拉取容器调度指令（pull 模型）。这是 YARN 的重要设计——防火墙不需要 `RM → NM` 的出站规则（除 Web UI 跳转由浏览器完成）。

### 4.4 JobHistory / Timeline Server / WebAppProxy 节点

| 角色 | 被动（入站） | 主动（出站） |
|---|---|---|
| JobHistory Server | 10020（CLIENT/MGMT）、19888/19890（MGMT/CLIENT 浏览器）、10033（MGMT）、22 | NN 8020 + DN 9866（读 `/mr-history`）、DNS/NTP/KDC |
| Timeline Server | 10200（所有 worker：AM/NM 写事件）、8188/8190（浏览器）、22 | HBase（若 ATS v2：16020 RegionServer）、NN/DN、ZK 2181、DNS/NTP/KDC |
| WebAppProxy | 代理端口（自定，如 8088 之外的独立端口）（浏览器） | NM 8042、AM Web UI（ephemeral 范围） |

### 4.5 客户端 / 网关机（CLIENT 网段）

**只需主动出站，无被动监听**（除非跑 Spark Driver / 自起服务）：

| 目的 | 端口 | 用途 |
|---|---|---|
| 所有 NN | 8020（+9870 浏览器） | HDFS 元数据 |
| 所有 DN | 9866 | **数据读写（必须！最常被漏批）** |
| 所有 RM | 8032（+8088 浏览器） | 作业提交 |
| JHS / ATS | 19888 / 8188 | 作业历史查询 |
| NM | 8042 | 容器日志（`yarn logs` 默认走 HDFS，但 UI 跳转需要） |
| Hive Metastore / HiveServer2 | 9083 / 10000 | SQL 查询（生态） |
| DNS / NTP / KDC | 53 / 123 / 88,464 | 基础依赖 |

> 若网关上跑 Spark Driver / Flink Client，还需**被动开启** Driver UI（4040+）与 BlockManager 端口，且 executor 节点要能**主动回连**网关——这是双向的，申请单要写清。

### 4.6 监控 / 堡垒机（MGMT 网段）

| 方向 | 目的 | 端口 |
|---|---|---|
| 出站 | 所有节点 | 22（SSH） |
| 出站 | 所有 NN/DN/JN/RM/NM/JHS/ATS | 9870/9864/8480/8088/8042/19888/8188（HTTP 采集）或 jmx_exporter 自定义端口 |
| 出站 | 所有节点 | 9100（node_exporter）、自定义指标端口 |
| 出站 | RM | 8033（rmadmin 巡检脚本） |
| 出站 | NN | 8020（dfsadmin 巡检：`-report`、`fsck`） |
| 入站 | — | 一般无需（监控机不被集群主动连）；Grafana 3000 对办公网开放 |

---

## 5. 防火墙申请单模板（可直接提交）

### 5.1 申请单字段规范

网络组通常要求五元组 + 业务理由。推荐表头：

| 字段 | 说明 | 示例 |
|---|---|---|
| 申请编号 | 变更单号 | FW-2026-0728-001 |
| 源地址/网段 | 精确到 CIDR，禁止 `any` | `10.0.10.0/24`（CLIENT 网关段） |
| 目的地址/网段 | 精确到 CIDR 或 FQDN | `10.0.20.0/24`（HDFS worker 段） |
| 目的端口 | 单端口或连续区间，禁止 `1-65535` | `9866` |
| 协议 | TCP / UDP / ICMP | TCP |
| 方向 | Ingress（被动）/ Egress（主动） | Egress（从源视角） |
| 服务/进程 | 哪个守护进程监听 | HDFS DataNode（`dfs.datanode.address`） |
| 业务理由 | 一句话说明链路 | 客户端直连 DataNode 读写 HDFS 数据块（NN 不经手数据面） |
| 必要性 | 必须 / 建议 / 可选 | 必须（缺失则作业无法读写数据） |
| 流量预估 | 带宽 / 连接数 / 峰值时段 | 峰值 2Gbps，长连接为主，02:00-06:00 批处理高峰 |
| 生效时间 | 变更窗口 | 2026-08-01 00:00-04:00 |
| 回退方案 | 如何撤销 | 删除对应规则；业务侧无状态变更 |
| 验证方法 | 批完怎么测 | [hadoop-port-probe.sh](/scripts/hadoop-port-probe.sh) 全绿 + 跑一个 MR Pi 作业 |
| 申请人 / 审批人 | | |

### 5.2 填写示例（节选，按最小权限分批）

**批次 1：HDFS 核心（必须先批，否则集群起不来）**

| 源 | 目的 | 端口 | 协议 | 方向 | 服务 | 理由 | 必要性 |
|---|---|---|---|---|---|---|---|
| `10.0.30.0/24`(master) | `10.0.20.0/24`(worker) | 9867 | TCP | Egress | NN → DN IPC | 块恢复、DN 重配置指令 | 必须 |
| `10.0.20.0/24`(worker) | `10.0.30.11/32`(NN1) | 8020 | TCP | Egress | DN → NN | 心跳与块报告（未分离 servicerpc） | 必须 |
| `10.0.20.0/24`(worker) | `10.0.30.12/32`(NN2) | 8020 | TCP | Egress | DN → 所有 NN | HA 下 DN 向每个 NN 发心跳 | 必须 |
| `10.0.20.0/24`(worker) | `10.0.20.0/24`(worker) | 9866 | TCP | 双向 | DN ↔ DN | 副本 pipeline 复制、balancer、decommission 重复制 | 必须 |
| `10.0.10.0/24`(client) | `10.0.30.11-12/32`(NN) | 8020 | TCP | Egress | Client → NN | 元数据 RPC | 必须 |
| `10.0.10.0/24`(client) | `10.0.20.0/24`(worker) | 9866 | TCP | Egress | Client → DN | **数据面直连 DN 读写** | 必须 |
| `10.0.30.11/32`(NN1) | `10.0.30.12/32`(NN2) | 22 | TCP | Egress | ZKFC fencing | sshfence 隔离旧 Active（**若改用 shell/IPMI fencing 可删除本条**） | 必须（HA） |
| `10.0.30.0/24`(master) | `10.0.31.0/24`(ZK/JN) | 2181,8485 | TCP | Egress | ZKFC/JN | HA 选举与 edits 同步 | 必须（HA） |

**批次 2：YARN 核心**

| 源 | 目的 | 端口 | 协议 | 方向 | 服务 | 理由 | 必要性 |
|---|---|---|---|---|---|---|---|
| `10.0.10.0/24`(client) | `10.0.30.21-22/32`(RM) | 8032 | TCP | Egress | Client → RM | 作业提交（HA 需覆盖所有 RM） | 必须 |
| `10.0.20.0/24`(worker) | `10.0.30.21-22/32`(RM) | 8031 | TCP | Egress | NM → RM | 资源心跳上报 | 必须 |
| `10.0.20.0/24`(worker) | `10.0.30.21-22/32`(RM) | 8030 | TCP | Egress | AM → RM | 容器资源协商 | 必须 |
| `10.0.20.0/24`(worker) | `10.0.20.0/24`(worker) | 45454 | TCP | 双向 | NM ContainerManager | AM 跨节点管理容器（**固定后的 yarn.nodemanager.address**） | 必须 |
| `10.0.20.0/24`(worker) | `10.0.20.0/24`(worker) | 13562 | TCP | 双向 | ShuffleHandler | MR shuffle 跨节点拉 map 输出 | 必须（MR） |
| `10.0.20.0/24`(worker) | `10.0.20.0/24`(worker) | 50100-50200 | TCP | 双向 | MR AM umbilical | **跨节点 Map/Reduce task → AM 心跳与领任务**（`TaskUmbilicalProtocol`，端口随机必须固定区间） | 必须（MR） |
| `10.0.20.0/24`(worker) | `10.0.20.0/24`(worker) | 50200-50300 | TCP | 双向 | MR AM Web UI | AM 进度页（`yarn.app.mapreduce.am.webapp.port-range`） | 建议（MR） |
| `10.0.10.0/24`(client) | `10.0.20.0/24`(worker) | 50100-50200 | TCP | Egress | MR AM client RPC | 客户端查询作业状态（与 umbilical 共用同一区间） | 必须（MR） |
| `10.0.40.0/24`(mgmt) | `10.0.30.21-22/32`(RM) | 8033 | TCP | Egress | rmadmin | HA 切换与队列刷新 | 必须 |

**批次 3：Web UI 与监控（MGMT 网段）**

| 源 | 目的 | 端口 | 协议 | 方向 | 服务 | 理由 | 必要性 |
|---|---|---|---|---|---|---|---|
| `10.0.40.0/24`(mgmt) | 所有节点 | 9870,9864,8480,8088,8042,19888,8188 | TCP | Egress | 各 Web UI | 运维浏览 + Prometheus JMX 采集 | 必须 |
| `10.0.40.0/24`(mgmt) | 所有节点 | 22 | TCP | Egress | SSH | 运维登录与配置分发 | 必须 |
| `10.0.10.0/24`(client) | RM/JHS/ATS | 8088,19888,8188 | TCP | Egress | Web UI | 用户自助查作业 | 建议 |
| LB 健康检查源 | RM 全体 | 8088 | TCP | Egress | `/isActive` 探测 | HA 负载均衡健康检查（Active 返 200，否则 405） | 必须（有LB时） |

**批次 4：基础依赖（所有节点）**

| 源 | 目的 | 端口 | 协议 | 方向 | 理由 | 必要性 |
|---|---|---|---|---|---|---|
| 所有节点 | DNS 服务器 | 53 | TCP+UDP | Egress | FQDN 解析（Hadoop 全链路依赖） | 必须 |
| 所有节点 | NTP 源 | 123 | UDP | Egress | 时钟同步（Kerberos 偏差>5min 认证失败） | 必须 |
| 所有节点 | KDC | 88 | TCP+UDP | Egress | Kerberos 票据（安全模式） | 安全模式必须 |
| 所有节点 | KDC | 464 | TCP+UDP | Egress | kpasswd 改密 | 安全模式 |
| 运维机 | KDC | 749 | TCP | Egress | kadmin 管理 | 安全模式 |

**批次 5：生态组件（按需，单独走变更）**

Hive 9083/10000、Spark History 18080、HBase 16000/16010/16020/16030、Kafka 9092 等——**每个组件单独一张表**，注明监听角色与调用方，不要和 Hadoop 核心混在一个申请单里（审批粒度不同，回退风险也不同）。

### 5.3 申请单撰写要点（避免被打回）

1. **禁止 `any` 和 `1-65535`**：网络组看到就退。ephemeral 需求要写成明确区间（如 `50100-50300`、`30000-65535 仅限集群内部网段互访`）并说明原因。
2. **成对写**：每条 Egress 必须有对端 Ingress。用同一张表的两行表达，或注明"对端规则见 FW-xxx-002"。
3. **写清"为什么客户端要直连 DataNode"**：这是最常被质疑的一条。标准答复：HDFS 数据面不经过 NameNode，客户端从 NN 拿到块位置后**直连 DN 的 9866 端口**读写，NN 只处理元数据。不放通则所有作业 I/O 失败。
4. **写清"为什么 worker 之间要全互通"**：副本 pipeline 复制（DN→DN:9866）、MR shuffle（NM→NM:13562）、容器管理（NM→NM:45454）都是网状东西向流量，无法枚举节点对。
5. **fencing 的 SSH:22 要单独解释**：说明是 ZKFC 隔离故障 NameNode 的机制（`sshfence` 用 `fuser` 杀端口进程），并给出替代方案（shell + IPMI/Redfish/云 API）供安全团队选择。
6. **附验证方法**：批完后用 [hadoop-port-probe.sh](/scripts/hadoop-port-probe.sh) 跑全矩阵，附输出截图作为变更闭环证据。
7. **分批提交**：核心（HDFS/YARN RPC）→ Web/监控 → 生态组件。一批一个变更窗口，回退粒度小。
8. **标注有效期**：临时调试规则写到期时间，避免僵尸规则堆积。

---

## 6. 防火墙落地示例

### 6.1 firewalld（按角色分 zone，推荐）

```bash
# ===== worker 节点（DataNode + NodeManager）=====
# 数据网：集群内部东西向全互通（DN 复制、shuffle、容器管理）
firewall-cmd --permanent --zone=internal --add-source=10.0.20.0/24
firewall-cmd --permanent --zone=internal --add-port=9866/tcp     # DN 数据传输
firewall-cmd --permanent --zone=internal --add-port=13562/tcp    # MR shuffle
firewall-cmd --permanent --zone=internal --add-port=45454/tcp    # NM ContainerManager（已固定）
firewall-cmd --permanent --zone=internal --add-port=50100-50300/tcp  # MR AM port-range
firewall-cmd --permanent --zone=internal --add-port=30000-65535/tcp  # 容器 ephemeral（仅内部）

# 管理网：NN/RM/监控/SSH
firewall-cmd --permanent --zone=trusted --add-source=10.0.30.0/24   # master
firewall-cmd --permanent --zone=trusted --add-source=10.0.40.0/24   # mgmt
firewall-cmd --permanent --zone=trusted --add-port=9864/tcp           # DN Web UI
firewall-cmd --permanent --zone=trusted --add-port=9867/tcp           # DN IPC
firewall-cmd --permanent --zone=trusted --add-port=8042/tcp           # NM Web UI
firewall-cmd --permanent --zone=trusted --add-port=8040/tcp           # localizer
firewall-cmd --permanent --zone=trusted --add-service=ssh

# 业务网：客户端数据面
firewall-cmd --permanent --zone=public --add-source=10.0.10.0/24
firewall-cmd --permanent --zone=public --add-port=9866/tcp            # Client → DN 读写

firewall-cmd --reload
firewall-cmd --list-all-zones    # 验证
```

```bash
# ===== NameNode 节点 =====
firewall-cmd --permanent --zone=public --add-source=10.0.10.0/24    # client
firewall-cmd --permanent --zone=public --add-source=10.0.20.0/24    # worker
firewall-cmd --permanent --zone=public --add-port=8020/tcp            # NN RPC
firewall-cmd --permanent --zone=public --add-port=8022/tcp            # servicerpc（自选示例端口，需与实际配置一致）
firewall-cmd --permanent --zone=trusted --add-source=10.0.40.0/24   # mgmt
firewall-cmd --permanent --zone=trusted --add-port=9870/tcp           # NN Web UI
firewall-cmd --permanent --zone=trusted --add-port=8019/tcp           # ZKFC
firewall-cmd --permanent --zone=trusted --add-service=ssh
# HA 网段：JN + ZK
firewall-cmd --permanent --zone=trusted --add-source=10.0.31.0/24
firewall-cmd --permanent --zone=trusted --add-port=8485/tcp           # JN RPC
firewall-cmd --permanent --zone=trusted --add-port=8480/tcp           # JN HTTP
firewall-cmd --reload
```

### 6.2 iptables（有状态，脚本化下发）

```bash
#!/usr/sbin/iptables 示例片段（worker 节点）——实际用 ansible/salt 模板下发
*filter
:INPUT DROP [0:0]
:FORWARD DROP [0:0]
:OUTPUT ACCEPT [0:0]

# 已建立连接的回程包（无需为每条规则写反向）
-A INPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
-A INPUT -i lo -j ACCEPT

# 集群内部东西向（DATA 网段）
-A INPUT -s 10.0.20.0/24 -p tcp -m multiport --dports 9866,13562,45454 -j ACCEPT
-A INPUT -s 10.0.20.0/24 -p tcp --dport 30000:65535 -j ACCEPT
-A INPUT -s 10.0.20.0/24 -p tcp --dport 50100:50300 -j ACCEPT

# master 网段（NN/RM 管控）
-A INPUT -s 10.0.30.0/24 -p tcp -m multiport --dports 9866,9867,8040,8042 -j ACCEPT

# 管理网段（SSH + Web UI + 监控）
-A INPUT -s 10.0.40.0/24 -p tcp -m multiport --dports 22,9864,8042 -j ACCEPT

# 业务网段（客户端数据面）
-A INPUT -s 10.0.10.0/24 -p tcp --dport 9866 -j ACCEPT

# 基础依赖出站（DNS/NTP/KDC）——OUTPUT 默认 ACCEPT，如有收紧则显式放行
-A OUTPUT -p udp --dport 53 -j ACCEPT
-A OUTPUT -p tcp --dport 53 -j ACCEPT
-A OUTPUT -p udp --dport 123 -j ACCEPT
-A OUTPUT -p tcp -m multiport --dports 88,464 -j ACCEPT

# 运维日志（被丢弃的连接记一条，便于排错）
-A INPUT -j LOG --log-prefix "IPT-DROP-HADOOP-WORKER: " --log-level 4
COMMIT
```

### 6.3 云安全组（AWS/阿里云等价写法）

| 安全组 | 入站规则 | 源 |
|---|---|---|
| `sg-hadoop-worker` | TCP 9866,13562,45454,50100-50300,30000-65535 | `sg-hadoop-worker`（自引用，东西向） |
| `sg-hadoop-worker` | TCP 9866 | `sg-hadoop-client` |
| `sg-hadoop-worker` | TCP 9864,9867,8040,8042,22 | `sg-hadoop-master` + `sg-mgmt` |
| `sg-hadoop-master` | TCP 8020,8022 | `sg-hadoop-worker` + `sg-hadoop-client` |
| `sg-hadoop-master` | TCP 9870,8019,22 | `sg-mgmt` |
| `sg-hadoop-master` | TCP 8485,8480 | `sg-hadoop-master`（JN 互访） |
| `sg-hadoop-rm` | TCP 8030,8031,8032 | `sg-hadoop-worker` + `sg-hadoop-client` |
| `sg-hadoop-rm` | TCP 8033,8088,22 | `sg-mgmt` |
| `sg-hadoop-rm` | TCP 8088 | LB 健康检查源（`/isActive` 探测） |

> 云上用**安全组自引用**表达"集群内部互通"最干净，不用维护 IP 列表；扩缩容自动生效。

### 6.4 策略即代码（DevOps 落地）

- 用 Ansible/Salt 模板渲染上述规则，**端口清单来自同一份 YAML 事实源**（与 `hadoop-port-probe.sh` 共用），避免文档与规则漂移。
- 规则变更走 Git PR + CI 校验（`iptables-restore --test` / `firewall-cmd --permanent` dry-run）+ 灰度一台 worker 验证作业可跑再全量。
- 每次集群扩容/换版本后，跑探测脚本生成"实际监听端口 vs 申请单"差异报告，防止新端口偷偷冒出来（典型：升级后某组件改了默认端口）。

---

## 7. 安全模式（Kerberos / HTTPS）下的端口变化

| 变化 | 说明 |
|---|---|
| HTTP → HTTPS | `dfs.http.policy=HTTPS_ONLY` 后：NN 9870→**9871**、DN 9864→**9865**、JN 8480→**8481**、SNN 9868→**9869**、RM 8088→**8090**、NM 8042→**8044**、JHS 19888→**19890**、ATS 8188→**8190**。防火墙要按 `dfs.http.policy` / `yarn.http.policy` 的实际取值放行，**混合模式（HTTP_AND_HTTPS）两套都要开**。 |
| 数据面加密 | `dfs.data.transfer.protection`（默认空）设为 `authentication` / `integrity` / `privacy` 后，DN 9866 上的块传输走 SASL 封装——**端口不变**，但抓包排错时注意载荷加密。 |
| Kerberos 端口 | 所有节点 → KDC 88（TCP+UDP）、464（kpasswd）；运维机 → 749（kadmin）。**Kerberos 强依赖时钟同步**（NTP 123/UDP 必须先通）。 |
| HA 额外 | `dfs.namenode.https-address.mycluster.nn-id` 必须配（HA + 安全模式）；`yarn.resourcemanager.webapp.https.address.rm-id` 同理。 |
| shuffle 加密 | `mapreduce.shuffle.ssl.enabled=true` 后 13562 走 HTTPS（端口不变），需配 NM 的 keystore。 |
| ZK 认证 | `ha.zookeeper.auth=@/path`、`ha.zookeeper.acl=@/path`（digest），改完重跑 `hdfs zkfc -formatZK`；端口仍是 2181。 |

---

## 8. 验证与排错

### 8.1 连通性矩阵探测（配套脚本）

```bash
# 用法：在某一角色的节点上执行，探测它"应该能连到"的所有目的
./scripts/hadoop-port-probe.sh --role worker \
    --nn nn1.example.com,nn2.example.com \
    --rm rm1.example.com,rm2.example.com \
    --dn dn1.example.com,dn2.example.com,dn3.example.com \
    --zk zk1.example.com,zk2.example.com,zk3.example.com

# 输出：每行 OK/FAIL + 耗时，末尾汇总；FAIL 项直接对应申请单里缺失的规则
```

脚本见 [hadoop-port-probe.sh](/scripts/hadoop-port-probe.sh)，特性：

- **7 种角色矩阵**：`client` / `worker` / `nn` / `rm` / `jhs` / `ats` / `mgmt`，每个角色只探测它"按调用链应该能连到"的目的，不多不少。
- **探测后端自适应**：`nc -z -w` → `timeout` + `bash /dev/tcp` → 纯 bash `TMOUT`。macOS 默认无 `timeout`，脚本会自动选 `nc`；强制指定的后端不可用时**告警并回退**（否则 `command not found` 的 rc=127 会让所有端口误判为 FAIL，这种假阴性会让运维误以为规则没批）。
- **⚠ 金丝雀预检（假阳性防护）**：脚本启动时先探测一个**必然不存在**的主机（`hadoop-probe-canary-<rand>.invalid:9`）。若它"连通"，说明当前网络存在**通配 DNS / 透明代理 / 强制门户**，此时所有 `[ OK ]` 都不可信，脚本会打出醒目告警并要求用具体 IP 在目标网段内复测。
  > 这不是理论风险：在带透明代理的沙箱/跳板环境里实测，`dn1.invalid` 会被解析到 `198.18.2.187` 并"连接成功"，连 `192.0.2.1`（TEST-NET-1 保留地址）都返回成功——**整份探测报告会全绿但毫无意义**。同理，某些云上网关、企业代理、captive portal 也会造成同样后果。**务必在目标网段内的真实节点上跑，不要在跳板机/容器/沙箱里跑。**
- **`--emit-request-csv`**：不探测，直接输出 50 条防火墙申请单五元组行（源角色/目的角色/目的网段/端口/协议/方向/服务属性/理由/必要性），把 `${NN_CIDR}` 等占位符替换成实际网段即可提交。
- **`--csv FILE`**：探测结果留档（含时间戳、源主机、延迟），作为变更闭环证据附在工单里。
- **退出码**：`0`=全部连通，`1`=存在 FAIL（CI 里可直接当门禁），`2`=参数错误。

### 8.2 本机监听核对

```bash
# 看实际监听端口（与申请单比对，抓"偷偷冒出来的端口"）
ss -tlnp | grep -E 'java|8020|9866|9867|8032|8030|8031|8088|8042|13562'

# 确认 NM 端口已固定（不是随机）
grep -R "yarn.nodemanager.address" $HADOOP_CONF_DIR/yarn-site.xml
ss -tlnp | grep 45454

# 应用层校验（TCP 通 ≠ 服务对；金丝雀告警时尤其要用这个复核）
#   NN 返回含 "Hadoop" 的 JMX JSON 才算真的通
curl -s http://nn1.example.com:9870/jmx | grep -q '"Hadoop' && echo "NN 应用层 OK"

# 各守护进程 JMX 自检（HTTP 端口通不通 + 取指标）
curl -s http://nn1.example.com:9870/jmx/qry=Hadoop:service=NameNode,name=FSNamesystem | head -50
curl -s http://rm1.example.com:8088/ws/v1/cluster/info | head -20
curl -s http://dn1.example.com:9864/jmx/qry=Hadoop:service=DataNode,name=DataNodeInfo | head -20
```

### 8.3 症状 → 根因速查（防火墙相关）

| 症状 | 大概率根因 | 验证 |
|---|---|---|
| `hdfs dfs -ls /` 卡住后超时，但 NN Web UI 能开 | **CLIENT → DN:9866 未放通**（元数据走 NN 成功，数据面直连 DN 失败） | `nc -vz <dn> 9866` |
| 作业提交成功，AM 一直 ACCEPTED 不 RUNNING | NM → RM:8031 未通（NM 注册不上），或 RM → 无（RM 不主动连 NM） | worker 上 `nc -vz <rm> 8031`；RM UI 看 Nodes 数 |
| MR 作业 Map 100% 后 Reduce 卡 0% | **shuffle 13562 未通**（跨节点拉 map 输出失败） | reduce 节点 `nc -vz <map节点> 13562` |
| 作业能跑但 `yarn logs -applicationId` 报错 | NM → NN:8020 / DN:9866 未通（日志聚合写不进 HDFS） | worker 上探测 NN/DN |
| NN Web UI 里点 DataNode 链接打不开 | 浏览器 → DN:9864 未通（**UI 是超链接跳转，不是 NN 反向代理**）；或 `dfs.datanode.http.internal-proxy.port` 随机端口被拦 | 办公网 `nc -vz <dn> 9864` |
| HA 切换后客户端连不上新 Active | 客户端只配了旧 Active 地址；或客户端 → 新 NN:8020 未放通 | 检查 `fs.defaultFS` 是否用 nameservice；探测两个 NN |
| ZKFC 频繁误切换 / 不切换 | NN → ZK:2181 不通，或 lifeline RPC 端口被拦（主 RPC 卡死时无法探测） | NN 主机 `nc -vz <zk> 2181`；查 ZKFC 日志 |
| failover 卡住、旧 Active 没被隔离 | **NN 主机间 SSH:22 未通**（sshfence 失败） | NN1 → NN2 `ssh -v` 测试；查 ZKFC 日志 fencing 段 |
| Standby NN 一直追不上 edits | NN → JN:8485 部分不通（需多数派，3 个 JN 挂 1 个就写不进） | 逐个探测所有 JN 8485 |
| Kerberos 环境一切正常但突然全员认证失败 | **NTP 123/UDP 不通导致时钟漂移 >5min** | `chronyc tracking` / `kinit -V` 看错误 |
| 扩容新 DN 后一直 DEAD | 新节点 → NN:8020（及自选 servicerpc 端口）未放通，或 DN 9866/9867 入站未放通 | 新节点上跑探测脚本 |
| RM HA 切换后 NM 掉线 | NM 只配了一个 RM 地址（`yarn.resourcemanager.address.rm-id` 未配全） | 查 yarn-site.xml 是否列出所有 RM |
| 连接偶发失败、重试后成功 | ephemeral 端口耗尽或被防火墙间歇拦截（`dfs.client.retry.*` 在兜底） | 查 `dfs.client.retry.max.attempts`（默认 10）、`ipc.client.connect.max.retries` |
| 探测脚本全绿但作业仍失败 | **假阳性**：通配 DNS/透明代理让不存在的地址也"连通"；或探测点不在真实网段 | 看脚本是否打印金丝雀告警；改用具体 IP 在目标节点上复测；对 HTTP 端口做 `curl .../jmx` 应用层校验 |
| 探测报 FAIL 但业务正常 | 探测机不在放行网段内（策略按源网段授权），或强制了本机不存在的探测后端 | 在实际业务网段的节点上跑；检查脚本头部的"探测后端"与告警行 |

### 8.4 关键超时参数（排错时判断"多久会报错"）

| 属性 | 默认 | 含义 |
|---|---|---|
| `dfs.client.socket-timeout` | 60000 ms | 客户端所有 socket 默认超时——**防火墙 DROP（静默丢包）时要等满 60s 才报错；REJECT 会立刻失败**。排错时优先用 REJECT 便于快速定位 |
| `dfs.datanode.socket.write.timeout` | 480000 ms | 客户端写 DN 超时 |
| `dfs.datanode.socket.reuse.keepalive` | 4000 ms | DataXceiver 复用 socket 的保活窗口 |
| `dfs.datanode.bp-ready.timeout` | 20 s | DN 注册完成前等待上限 |
| `dfs.ha.zkfc.nn.http.timeout.ms` | 20000 | ZKFC 抓 NN 线程 dump 的 HTTP 超时（0=禁用） |
| `dfs.client.deadnode.detection.probe.connection.timeout.ms` | 20000 | 探测死节点的连接超时 |
| `dfs.webhdfs.socket.connect-timeout` / `read-timeout` | 60 s / 60 s | WebHDFS 客户端超时 |
| `dfs.client.retry.max.attempts` | 10 | DFSClient 对 NN 的最大重试 |
| `dfs.client.retry.window.base` | 3000 ms | 重试窗口基数（线性增长） |
| `dfs.client.pipeline.recovery.max-retries` | 5 | 写 pipeline 错误重试 |
| `dfs.client.max.block.acquire.failures` | 3 | 单个 DN 取块信息最大失败次数（超过则换 DN） |
| `dfs.client.block.write.locateFollowingBlock.retries` | 5 | 写时找下一个块的重试 |
| `dfs.http.client.failover.max.attempts` | 15 | WebHDFS failover 最大尝试 |
| `dfs.http.client.failover.sleep.base.millis` / `max.millis` | 500 / 15000 | WebHDFS failover 指数退避 |
| `dfs.mover.retry.max.attempts` | 10 | Mover 最大重试 |
| `dfs.balancer.service.retries.on.exception` | 5 | Balancer 服务模式异常重试上限 |
| `ha.zookeeper.session-timeout.ms` | 5000 | ZKFC failover 检测窗口 |

> **DevOps 提示**：防火墙策略尽量用 **REJECT（icmp-port-unreachable / tcp-reset）而非 DROP**。DROP 会让上述超时全部走满（60s、480s），故障表现为"莫名卡死"，排错成本极高；REJECT 立即失败，日志清晰。仅在对安全扫描有硬性要求时对特定网段用 DROP。

---

## 9. 多网卡绑定与最小暴露

### 9.1 bind-host 分离（通告地址 ≠ 监听网卡）

所有主要服务都支持"通告地址"与"实际绑定"分离，多网卡环境必配：

| 通告地址属性 | 绑定覆盖属性 |
|---|---|
| `dfs.namenode.rpc-address` | `dfs.namenode.rpc-bind-host` |
| `dfs.namenode.servicerpc-address` | `dfs.namenode.servicerpc-bind-host` |
| `dfs.namenode.lifeline.rpc-address` | `dfs.namenode.lifeline.rpc-bind-host` |
| `dfs.namenode.http-address` | `dfs.namenode.http-bind-host` |
| `dfs.namenode.https-address` | `dfs.namenode.https-bind-host` |
| `dfs.journalnode.rpc-address` | `dfs.journalnode.rpc-bind-host` |
| `dfs.journalnode.http-address` | `dfs.journalnode.http-bind-host` |
| `dfs.journalnode.https-address` | `dfs.journalnode.https-bind-host` |
| `yarn.resourcemanager.*.address` | `yarn.resourcemanager.bind-host` |
| `yarn.nodemanager.*.address` | `yarn.nodemanager.bind-host` |

**典型用法**：数据面（DN 9866）绑到 DATA 网卡，元数据/管控（NN 8020、Web UI）绑到 MGMT 网卡，避免业务流量挤占心跳通道。

```xml
<!-- 例：NN 的客户端 RPC 通告 FQDN，但只绑管理网卡 -->
<property><name>dfs.namenode.rpc-address.mycluster.nn1</name><value>nn1.example.com:8020</value></property>
<property><name>dfs.namenode.rpc-bind-host.mycluster.nn1</name><value>10.0.30.11</value></property>
```

### 9.2 最小暴露原则

| 做法 | 说明 |
|---|---|
| Web UI 只对 MGMT 开放 | 9870/8088/8042/9864/19888/8188 不对 CLIENT/公网开放；用户自助查询走统一门户反向代理（带认证） |
| 管理端口单独网段 | 8033（rmadmin）、8019（ZKFC）、10033（JHS admin）、9867（DN IPC）只允许 MGMT + master 网段 |
| JN/ZK 走独立 HA 网段 | 8485/8480/2181/2888/3888 仅 master + HA 网段可达，**绝不对 CLIENT 开放** |
| ephemeral 区间仅限内部 | 30000-65535 只在 worker↔worker 之间放行，不对 CLIENT/MGMT 开放 |
| 跨集群访问走网关 | 集群间 distcp / 联邦通过专用网关与白名单端口，不直连 DN |
| 默认拒绝 + 显式放行 | INPUT 策略 DROP，只放通申请单里的条目；丢弃包记 LOG 便于审计 |
| 公网零暴露 | 任何 Hadoop 端口都不应有公网入站；远程运维走堡垒机（22 仅对堡垒机开放） |

---

## 10. 端口速查卡（打印版）

```text
【HDFS — NameNode】     8020 RPC(客户端)★   8022 servicerpc(自选示例,官方无默认)   9870 HTTP   9871 HTTPS
【HDFS — DataNode】     9866 数据传输 ★    9867 IPC    9864 HTTP    9865 HTTPS    9863 内部代理(需固定)
【HDFS — JournalNode】  8485 RPC ★         8480 HTTP   8481 HTTPS
【HDFS — ZKFC】         8019 RPC
【HDFS — SNN(非HA)】    9868 HTTP          9869 HTTPS
【HDFS — Balancer】     8590 HTTP          8591 HTTPS
【HDFS — NFS GW】       2049 nfs           4242 mountd
【YARN — RM】           8032 提交 ★        8030 调度 ★   8031 NM心跳 ★   8033 admin   8088 HTTP   8090 HTTPS
【YARN — NM】           45454 容器管理(需固定) ★   8040 localizer   8042 HTTP   8044 HTTPS
                        13562 shuffle ★    8048 ATSv2 collector   8049 amrmproxy
【YARN — ATS】          10200 RPC          8188 HTTP   8190 HTTPS
【YARN — SharedCache】  8045 client  8046 uploader  8047 admin  8788 web
【YARN — Federation】   8089/8091 Router   8069/8070 GPG
【MR — JobHistory】     10020 IPC          19888 HTTP   19890 HTTPS   10033 admin
【MR — AM】             50100-50200 client(需固定)   50200-50300 webapp(需固定)
【ZooKeeper】           2181 client ★      2888 follower   3888 election   8080 AdminServer
【Kerberos】            88 KDC(TCP+UDP) ★  464 kpasswd     749 kadmin
【基础】                53 DNS(TCP+UDP) ★  123 NTP(UDP) ★  22 SSH ★
★ = 不通则集群无法正常工作
```

---

## 11. 实战案例：container 随机大端口导致部分 task 通信失败

> 典型故障：作业能提交、AM 能起来、部分 map/reduce task 却反复失败，报错是 `Connection refused` 或连接超时；**同一批 task 里，调度到 AM 所在节点的成功，调度到其他节点的失败**。

### 11.1 根因（源码级，Hadoop 3.5.0）

MR 的 ApplicationMaster 跑在某个 container 里，它会起**三个**服务端，端口默认全是 OS 随机分配的大端口（ephemeral，Linux 默认区间 `32768-60999`，见 `/proc/sys/net/ipv4/ip_local_port_range`）：

| AM 内的服务端 | 谁连它 | 绑定方式 | 控制属性 | 默认 |
|---|---|---|---|---|
| **`TaskAttemptListenerImpl`（TaskUmbilicalProtocol）** | **所有节点上的每个 Map/Reduce task**（心跳、领取任务、上报进度） | `new RPC.Builder(conf).setProtocol(TaskUmbilicalProtocol.class).setBindAddress("0.0.0.0").setPortRangeConfig(MRJobConfig.MR_AM_JOB_CLIENT_PORT_RANGE)` | `yarn.app.mapreduce.am.job.client.port-range` | **空 = 全部端口** |
| `MRClientService`（MRClientProtocol） | 提交作业的客户端（查作业/任务状态） | `InetSocketAddress address = new InetSocketAddress(0)` + 把 `MRJobConfig.MR_AM_JOB_CLIENT_PORT_RANGE` 传给 `rpc.getServer(...)` | 同上（**与 umbilical 共用一个区间**） | 空 = 全部端口 |
| AM Web UI（进度页） | 浏览器（RM UI 跳转过来） | `WebApps.Builder...withPortRange(conf, MRJobConfig.MR_AM_WEBAPP_PORT_RANGE)` | `yarn.app.mapreduce.am.webapp.port-range` | 空 = 全部端口 |

**关键点 1：task 连的是"AM 所在节点主机名 + 随机端口"**

`TaskAttemptListenerImpl` 起好后这样公布地址：

```java
this.address = NetUtils.createSocketAddrForHost(
    context.getNMHostname(),                       // AM 所在 NodeManager 的主机名
    server.getListenerAddress().getPort());        // 随机分配到的大端口
```

所以**每一个跑在其他节点上的 task，都必须能主动连到 AM 节点的那个随机大端口**。AM 落在哪台机器是 RM 调度决定的，每次作业都可能不同 → 防火墙无法预先枚举目的地址，只能按"worker 网段 ↔ worker 网段 + 端口区间"放行。

**关键点 2：`port-range` 属性默认是空的，官方 javadoc 原话是 "Leave blank if you want all possible ports"** —— 也就是默认行为恰恰是防火墙最不友好的那个。

**关键点 3（最容易误诊）：map→reduce 的数据传输其实不走随机端口**

Map 输出落在各节点 NM 的本地目录，Reduce 通过 HTTP 从对方节点的 **ShuffleHandler** 拉取，端口是**固定的 `mapreduce.shuffle.port=13562`**。所以"map 和 reduce 之间靠随机大端口通信"这个印象要精确区分：

| 通道 | 端口 | 性质 | 被防火墙挡住的表现 |
|---|---|---|---|
| task ↔ AM（心跳/领任务） | **随机大端口** | 每个 task 都要连，AM 位置随机 | **部分 task 失败**（AM 同节点的活，跨节点的死）；task 反复重试后 FAIL |
| client ↔ AM（查状态） | **随机大端口**（同区间） | 提交端要连 | `yarn application -status` 卡住/超时，作业状态刷不出来 |
| 浏览器 ↔ AM 进度页 | **随机大端口** | 人工查看 | 进度页打不开（不影响作业本身） |
| Reduce ↔ Map 所在节点（shuffle 数据） | **固定 13562** | 跨节点拉 map 输出 | Map 跑到 100% 后 **Reduce 卡 0%**，日志见 `Fetch failed` / shuffle error |
| 容器 ↔ 本机 NM（localizer） | 固定 8040 | 同节点 | 容器起不来（一般不会被拦，同机通信） |
| AM/容器 ↔ NM ContainerManager | **默认随机（`yarn.nodemanager.address` = `:0`）** | 跨节点管容器 | 容器状态异常、AM 管不了远端容器 |

> 实战中这两类常同时存在：只开了 13562 没开 AM 区间 → task 通信失败；只开了 AM 区间没开 13562 → shuffle 失败。**两条都要批。**

### 11.2 修复：固定端口区间（一次到位）

```xml
<!-- mapred-site.xml：一个属性同时固定 umbilical 与 client RPC 端口 -->
<property>
  <name>yarn.app.mapreduce.am.job.client.port-range</name>
  <value>50100-50200</value>
</property>
<!-- AM 进度页端口区间 -->
<property>
  <name>yarn.app.mapreduce.am.webapp.port-range</name>
  <value>50200-50300</value>
</property>
```

```xml
<!-- yarn-site.xml：固定 NM 容器管理端口（默认 :0 随机） -->
<property>
  <name>yarn.nodemanager.address</name>
  <value>${yarn.nodemanager.hostname}:45454</value>
</property>
```

**区间格式与分配语义（源码确认）**：值由 `Configuration.IntegerRanges` 解析，支持逗号分隔的多段（如 `50100-50200,50300-50400`）。`Server` 绑定逻辑是**顺序尝试、冲突跳过**（不是随机挑）：

```java
for (Integer port : range) {
  if (socket.isBound()) break;
  try { socket.bind(new InetSocketAddress(address.getAddress(), port), backlog); }
  catch (BindException e) { /*Ignored*/ }
}
...
throw new BindException("Could not find a free port in " + range);
```

**由此推出三条运维约束**：

1. **区间必须够大**：一个 MR AM 会从 `job.client.port-range` 里吃掉 **2 个端口**（umbilical + client RPC 共用同一区间）。区间容量 ≥ `并发 MR 应用数 × 2` 再留余量。上例 `50100-50200` = 101 个端口 ≈ 50 个并发 MR 作业。
2. **耗尽的特征日志**：`java.net.BindException: Could not find a free port in [range]` —— 看到这条就是区间开小了，不是防火墙问题。
3. **顺序分配**意味着端口从区间低端开始堆叠，监控时要盯低端端口的占用率，别等耗尽才发现。

**生效范围**：`port-range` 是 AM 启动时从作业配置读的，所以改完 `mapred-site.xml` 并分发后，**只对新提交的作业生效**；已在运行的 AM 仍用旧的随机端口。无需重启 NM，但要重跑作业验证。

### 11.3 防火墙申请单该怎么写这一条

```text
源:   10.0.20.0/24  (全部 worker 节点 = 潜在的 Map/Reduce task 所在节点)
目的: 10.0.20.0/24  (全部 worker 节点 = 潜在的 AM 落点，AM 位置由 RM 调度动态决定)
端口: 50100-50200/tcp  (yarn.app.mapreduce.am.job.client.port-range，已固定)
      50200-50300/tcp  (yarn.app.mapreduce.am.webapp.port-range，AM 进度页)
方向: 双向（东西向，集群内部）
用途: MapReduce ApplicationMaster 的 TaskUmbilicalProtocol 服务端——每个 Map/Reduce
      task 通过它向 AM 发心跳、领取任务、上报进度；同时供提交端查询作业状态。
理由: AM 运行在随机某台 worker 的 container 内，端口原为 OS 随机 ephemeral（默认
      port-range 为空），跨节点 task 无法通过防火墙到达，导致部分 task 通信失败。
      现已通过 port-range 固定到上述区间。
必要性: 必须（缺失则跨节点 task 全部失败，仅 AM 同节点的 task 能跑）
```

**三条容易被网络组质疑、要提前写清的点**：

- **为什么源和目的是同一个网段**：AM 落点由 RM 动态调度，无法预知；task 分布在所有 worker。这是网状东西向流量，只能网段级放行。
- **为什么要 200 多个端口而不是 1 个**：每个并发作业的 AM 各占 2 个端口，端口数 = 并发作业数 × 2，且必须避开已被占用的端口（`BindException` 会跳过继续找）。
- **为什么不能对 CLIENT/MGMT 开放这段**：这是容器级动态端口，暴露面大；客户端只需要"提交端 → AM 的 50100-50200"这一条（用于查作业状态），单独申请，不要放开整段。

### 11.4 定位手段（复现与确认）

```bash
# 1) 找到 AM 跑在哪台节点
yarn application -status <applicationId> | grep -i 'host\|tracking'
#    或 RM UI (8088) → Applications → 该作业 → AM 日志页，URL 里含 NM 主机名

# 2) 在 AM 所在节点看它实际监听的大端口
ss -tlnp | grep java | awk '$4 ~ /:5[0-9]{4}$|:3[2-9][0-9]{3}$|:[4-6][0-9]{4}$/'

# 3) 从任意一台 task 节点复现连通性（把 <AM_HOST>/<PORT> 换成上一步的值）
nc -vz -w 3 <AM_HOST> <PORT>

# 4) 批量验证：脚本已把区间纳入 worker 角色矩阵
./scripts/hadoop-port-probe.sh --role worker --nn nn1,nn2 --rm rm1,rm2 --dn dn1,dn2,dn3

# 5) 日志关键字对照
#    task 连不上 AM:  "Call From <task节点> to <AM节点>:<port> failed on connection exception"
#                     "java.net.ConnectException: Connection refused"
#    端口区间耗尽:    "java.net.BindException: Could not find a free port in"
#    shuffle 被拦:    "Fetch failed" / "ShuffleFailedException" / reduce 卡 0%
```

### 11.5 同根因的其他计算引擎（一起治理，别只修 MR）

| 引擎 | 随机端口属性 | 默认 | 固定方法 | 被拦表现 |
|---|---|---|---|---|
| **Spark on YARN** | `spark.driver.port` | **随机** | 设固定值，如 `46000` | executor 连不上 driver，作业卡在启动阶段 |
| Spark on YARN | `spark.blockManager.port` | **随机** | 设固定值或区间；配合 `spark.port.maxRetries` | executor 间 block/broadcast 传输失败、shuffle 读失败 |
| Spark（UI） | `spark.ui.port` | `4040`（递增） | 固定 + 放通一小段（如 4040-4050） | 进度页打不开（不影响作业） |
| **Tez / Hive on Tez** | AM↔task 通信端口（Tez 的 container manager 端口） | 随机 | 查 Tez 文档设 `tez.am.*` 端口属性 | 与 MR 同症状：部分 task 失败 |
| **Flink on YARN** | `taskmanager.data.port` | `0`（随机，已核 Flink 官方配置文档） | 设固定值或区间，如 `46010-46020` | TaskManager 间数据交换失败 |
| Flink on YARN | `taskmanager.rpc.port` | `"0"`（随机） | 同上，支持区间写法 | TM RPC 不可达 |
| Flink on YARN | `blob.server.port` | `"0"`（随机） | 同上 | jar/制品分发失败 |
| Spark（补充） | `spark.shuffle.service.port` | **7337**（固定，已核实） | 默认即可，但需放通 | external shuffle 失败 |
| 通用兜底 | 容器内应用自起的服务端口 | 随机 | 为 worker↔worker 放通一个明确高位区间（如 `30000-65535`），**仅限集群内部，绝不对 CLIENT/MGMT 开放** | 各类"莫名连接失败" |

> Spark 的端口默认值来自 Spark 官方文档《Configuring Ports for Network Security》：`spark.driver.port` 与 `spark.blockManager.port` 默认均为随机（文档原话 "Set to '0' to choose a port randomly"），`spark.ui.port` 默认 4040，`spark.history.ui.port` 默认 18080。官方同时强调 Spark 集群不应对公网暴露，端口访问应限制在"需要访问该服务的源主机"。

### 11.6 长期治理（避免再犯）

1. **基线化**：把所有 `port-range` / 固定端口写进集群配置模板（Git 管理），新集群开箱即固定，不靠事后补防火墙。
2. **申请单与配置同源**：[hadoop-port-probe.sh](/scripts/hadoop-port-probe.sh) --emit-request-csv` 生成的行与 `mapred-site.xml`/`yarn-site.xml` 里的区间必须一致，改配置就同步改申请单。
3. **验收必跑跨节点作业**：只跑单机 Pi 作业发现不了这类问题（AM 与 task 同机时走 localhost）。验收要强制提交一个 **task 分布在多节点**的作业（如 `teragen` + `terasort`，或把 `mapreduce.job.maps` 调大并限制 AM 落点）。
4. **监控端口区间水位**：采集 AM 节点上区间内端口占用数，接近容量时告警，防 `BindException: Could not find a free port`。
5. **升级后复查**：Hadoop 小版本升级可能调整默认端口或新增服务端，升级后跑一次探测脚本与 `ss -tlnp` 基线比对。

---

## 12. 落地 Checklist

- [ ] 完成网段分区规划（MGMT / CLIENT / DATA / HA），多网卡节点确定各服务绑哪块网卡
- [ ] **固定所有随机端口**（§2 四项 + Spark/Flink/Tez 等生态），写入集群基线配置并入 Git
- [ ] MR 专项：`yarn.app.mapreduce.am.job.client.port-range` 区间容量 ≥ 并发作业数×2（详见 §11）
- [ ] 验收作业必须让 task 跨节点分布（AM 与 task 同机时走 localhost，测不出端口问题）
- [ ] 按角色生成"被动开启（入站）"清单（§4），与 `ss -tlnp` 实际监听比对，无多余端口
- [ ] 按角色生成"主动开启（出站）"清单（§4），覆盖所有调用链（§3 八个场景）
- [ ] 防火墙申请单按批次填写（§5.2 五批），每条含五元组 + 理由 + 必要性 + 验证方法
- [ ] 策略优先 REJECT 而非 DROP（§8.4 提示），默认拒绝 + 显式放行 + 丢弃日志
- [ ] 规则以代码形式管理（Ansible/Salt 模板 + Git PR + CI dry-run），端口清单与探测脚本共用同一事实源
- [ ] 批完后跑 [hadoop-port-probe.sh](/scripts/hadoop-port-probe.sh) 全矩阵，附输出作为变更闭环证据
- [ ] **探测在目标网段的真实节点上执行**（不在跳板机/容器/沙箱），并确认脚本未打印金丝雀假阳性告警
- [ ] 用 `--emit-request-csv` 生成申请单行、替换 CIDR 占位符后提交，与最终批准规则逐条对账
- [ ] 跑端到端验证：`hdfs dfs -put/-get`（数据面）+ MR Pi 作业（shuffle）+ `yarn logs`（日志聚合）+ Web UI 全链接点击（NN→DN、RM→NM/JHS/ATS）
- [ ] HA 专项验证：`hdfs haadmin -getAllServiceState`、`yarn rmadmin -getServiceState`、拔线触发 failover、确认 fencing 通道（SSH:22 或 IPMI）可用
- [ ] 安全模式：确认 `dfs.http.policy` / `yarn.http.policy` 取值，按实际放行 HTTP 或 HTTPS 端口（混合模式两套都开）
- [ ] NTP 123/UDP 与 DNS 53 最先放通（Kerberos 与 FQDN 解析是全链路前提）
- [ ] 扩容 SOP 中加入"新节点跑探测脚本 + 比对申请单"步骤，防止新端口漂移
- [ ] 每次版本升级后重跑探测脚本，比对默认端口是否变化（3.x 各小版本曾调整过默认端口）

---

## 13. 复核记录（一手来源交叉验证）

> 复核日期：2026-07-28。方法：用 `curl` 把一手来源抓到本地，写解析器抽出全部 `<property>` 的 name/value/description 后**逐条 grep 原文比对**（不依赖摘要转述）。覆盖三份文档的全部端口号与关键属性断言。

### 13.1 一手来源清单

| 来源 | 用途 |
|---|---|
| `r3.5.0/hadoop-project-dist/hadoop-hdfs/hdfs-default.xml`（234KB，648 属性） | HDFS 全部端口与超时默认值 |
| `r3.5.0/hadoop-yarn/hadoop-yarn-common/yarn-default.xml`（218KB，651 属性） | YARN 全部端口默认值 |
| `r3.5.0/hadoop-mapreduce-client/.../mapred-default.xml`（223 属性） | MR/JHS/shuffle 端口 |
| `r3.5.0/hadoop-project-dist/hadoop-common/core-default.xml`（487 属性） | 通用属性、`hadoop.registry.zk.quorum` |
| `DFSConfigKeys.java` / `HdfsClientConfigKeys.java`（rel/release-3.5.0） | 端口**源码常量**（XML 值为空时的真实默认） |
| `Configuration.java` | `IntegerRanges` 区间格式 javadoc |
| `Server.java` | 端口绑定/重试/耗尽行为 |
| `TaskAttemptListenerImpl.java` / `MRClientService.java` / `MRJobConfig.java` | MR AM 随机端口链路 |
| `r3.5.0/ClusterSetup.html` | 日志框架、部署流程 |
| `httpfs-default.html` / `kms-default.html` | HTTPFS / KMS 端口 |
| Spark `configuration.html` / `security.html` / `running-on-kubernetes.html`（4.3.0） | Spark 端口与 K8s 支持起点 |
| Flink `deployment/config/`（release-1.20） | Flink 随机端口 |

### 13.2 核对结论

| # | 原断言 | 结论 | 依据 |
|---|---|---|---|
| 1 | NN RPC 默认 **8020** | ✅ 正确 | `HdfsClientConfigKeys.DFS_NAMENODE_RPC_PORT_DEFAULT = 8020`；属性描述原文 "The NameNode's default RPC port is 8020"（XML value 为空） |
| 2 | NN servicerpc 默认 **9820** | ❌ **已更正** | 官方**无默认端口**：`hdfs-default.xml` 值为空，描述明确"未配置则回退 `dfs.namenode.rpc-address`"；`DFSConfigKeys.java` 无对应端口常量；**全文检索 `9820` 在源码与三份 default.xml 中零命中**。文档统一改用自选示例 **8022** 并显式标注非官方值 |
| 3 | DN 9866 / 9867 / 9864 / 9865 | ✅ 正确 | `DFS_DATANODE_DEFAULT_PORT = 9866` 等常量 + XML 值一致 |
| 4 | JN 8485/8480/8481、ZKFC 8019、Balancer HTTP 8590/8591 | ✅ 正确 | `DFSConfigKeys` 常量逐个匹配 |
| 5 | NN HTTP 9870 / HTTPS 9871、SNN 9868/9869、Backup 50100/50105、`datanode.https.port` 50475、NFS 2049/4242 | ✅ 正确 | XML 值逐个匹配 |
| 6 | RM 8032/8030/8031/8033/8088/8090、NM 8040/8042/8044/8048/8049、ATS 10200/8188/8190、SharedCache 8045/8046/8047/8788、Router 8089/8091、GPG 8069/8070、JHS 10020/19888/19890/10033、shuffle 13562 | ✅ 正确 | XML 值逐个匹配（466 个含端口属性全量比对，无偏差） |
| 7 | `dfs.balancer.address` / `dfs.mover.address` 是"需固定的随机监听端口" | ❌ **已更正** | 官方描述原文："The hostname used for a keytab based Kerberos login"（配合 `dfs.*.keytab.enabled`）——**不是监听端口，不需要防火墙规则也无需固定**。§2 随机端口治理项由 **6 项减为 4 项** |
| 8 | port-range 支持逗号分隔多段 | ✅ 正确并补充 | `Configuration.IntegerRanges` javadoc 原文：`"2-3,5,7-"`，逗号分段、短横线分界、**任一边可省略**（`50100-` = 50100 及以上） |
| 9 | task↔AM umbilical 与 client RPC 共用 `yarn.app.mapreduce.am.job.client.port-range` | ✅ 正确 | `TaskAttemptListenerImpl.startRpcServer()` 的 `.setPortRangeConfig(MRJobConfig.MR_AM_JOB_CLIENT_PORT_RANGE)` + `MRClientService` 传同一常量 |
| 10 | Server 顺序绑定、冲突跳过、耗尽抛 `BindException` | ✅ 正确 | `Server.java` for 循环 + `throw new BindException("Could not find a free port in "+range)` |
| 11 | HTTPFS 14000 / KMS 9600（原标注"待核"） | ✅ **已核实** | `httpfs.http.port=14000`、`hadoop.kms.http.port=9600`，文中"待核"已改为已核实 |
| 12 | `yarn.timeline-service.reader.address`(RPC)、`yarn.registry.dns.*`、`yarn.webapp.api-service.address` | ⚠️ **定为不存在** | 三者均**不在 yarn-default.xml**（只有 `yarn.registry.class`、`yarn.webapp.api-service.enable=false`、`yarn.timeline-service.reader.webapp.address` 继承 8188）。原"待确认"改为定论；`hadoop.registry.zk.quorum=localhost:2181` 在 core-default.xml，佐证 ZK 2181 |
| 13 | `dfs.journalnode.edit-cache-size.bytes` 默认 1MB | ⚠️ **已精确化** | XML 值**留空**，1MB 是代码默认；官方描述确认 ≈5000 事务@200B；且**仅当 `dfs.ha.tail-edits.in-progress=true` 时启用** |
| 14 | `dfs.datanode.balance.bandwidthPerSec` 存在 | ✅ 正确并补默认值 | 默认 **`100m`**（100MB/s） |
| 15 | 日志配置是 `etc/hadoop/log4j.properties` | ✅ 正确 | r3.5.0 `ClusterSetup.html` 原文仍是 "Apache log4j via the Apache Commons Logging framework" + `log4j.properties`（**未迁移到 log4j2**） |
| 16 | Cluster Setup 页不含 Java 版本要求 | ✅ 正确 | r3.5.0 页面无 JDK/Java version 字样 → Java 要求只能取自官方 Wiki（3.5+ 服务端 JDK17） |
| 17 | Spark `driver.port`/`blockManager.port` 随机、`ui.port` 4040、`history.ui.port` 18080 | ✅ 正确并补充 | 官方配置文档：两者默认 `(random)`；`spark.driver.blockManager.port` 默认继承 `spark.blockManager.port`；`spark.port.maxRetries=16`；**补充 `spark.shuffle.service.port=7337`** |
| 18 | Flink `taskmanager.data.port` 默认 0 | ✅ 正确并补充 | 官方配置文档：`taskmanager.data.port=0`、`taskmanager.rpc.port="0"`、`blob.server.port="0"` 均为随机 |
| 19 | "Spark 从 2.3 起支持 K8s，3.x 后 first-class" | ⚠️ **表述已客观化** | 前半句有据：官方文档原文 "Spark (starting with version 2.3) ships with a Dockerfile"；"first-class" 属主观判断，已改为"K8s 已是与 Standalone/YARN 并列的部署模式" |
| 20 | 其余生态端口（Hive 9083/10000、HBase 16000/16010/16020/16030、Kafka 9092、Prometheus 9090、Grafana 3000、node_exporter 9100） | ⚠️ 保持标注 | 非 Hadoop/Spark/Flink 官方来源，文档中已明确标注"行业通用默认值，落地前逐个核对" |

### 13.3 脚本侧修正（本轮复核发现）

| 问题 | 影响 | 修正 |
|---|---|---|
| `NN_SERVICERPC` 默认写成 9820 | 探测一个集群根本没监听的端口 → 恒定 FAIL 假警报 | 默认改 8022（标注为自选示例），并**降级为 WARN**（不计入退出码） |
| `${NN_SERVICERPC:-8022}` 用 `:-` | 显式置空也无法跳过（空值同样套默认） | 改为 `${NN_SERVICERPC-8022}`（仅未设置时套默认） |
| macOS 无 `timeout` 命令 | 所有 TCP 探测 rc=127 → **全量假阴性** | 后端链改为 `nc → timeout → bash TMOUT` 自适应 |
| `curl telnet://` 作为探测后端 | 对**开放端口**返回 rc=28 → 假阴性 | 移除该后端（实测确认不可用） |
| 强制指定不存在的后端 | 静默全 FAIL，运维误判"规则没批" | 启动时校验并**告警回退** |
| BSD nc 的 `-z` 藏在参数簇里 | 正则识别不到，误选坏后端 | 改为功能性探测（跑一次看是否报 usage） |
| 通配 DNS / 透明代理导致假阳性 | 不存在的主机也"连通"，报告全绿但无意义 | 新增**金丝雀预检**，命中则显著告警并声明 OK 不可信 |
| 申请单 CSV 有 6 行 reason 含半角逗号 | 列错位，工单导入错行 | 改用全角逗号，并验证 50 行全部 9 列 |

### 13.4 仍未验证 / 无法在本环境验证

- **远端主机的 FAIL 判定**：本地沙箱存在通配 DNS + 透明代理（`dn1.invalid` 解析到 `198.18.2.187` 并"连接成功"，连 `192.0.2.1` TEST-NET-1 保留地址也返回成功），无法构造真实的远端不通场景。已验证的是**本地关闭端口 → 正确 FAIL、退出码 1**，以及金丝雀能识别出该假阳性环境。**首次在真实集群使用时，请先确认脚本未打印金丝雀告警。**
- Tez AM↔task 端口的具体属性名（文档中标注为"查 Tez 文档"，未做一手核实）。
- `yarn.registry.dns.*` 的实际属性名与默认端口（确认不在 yarn-default.xml，若启用 YARN Service 需查 ServiceDiscovery 文档）。

---

**本系列**：[01 部署、HA 与运维](/posts/hadoop-01-deploy-ops/) · [02 网络端口与防火墙矩阵](/posts/hadoop-02-network-firewall/) · [03 上 Kubernetes](/posts/hadoop-03-kubernetes/) · 配套脚本 [hadoop-port-probe.sh](/scripts/hadoop-port-probe.sh)
