---
title: "Hadoop 3.5.0（01）：部署、HA 与运维"
date: 2026-12-02T09:00:00+08:00
draft: false
description: "版本与环境要求、节点角色与集群规划、配置文件体系、安装部署流程、HDFS QJM 高可用、YARN HA、滚动升级与回滚、DataNode 下线维护、运维命令速查、监控与安全要点、部署检查清单。"
tags: ["Hadoop", "HDFS", "YARN"]
series: "Hadoop 3.5.0 运维"
---

> 整理自官网文档（docs/r3.5.0 为主，Cluster Setup 页来自 docs/stable，部署流程与 3.5.0 一致），整理日期 2026-07-28。
>
> **本系列**：[01 部署、HA 与运维](/posts/hadoop-01-deploy-ops/) · [02 网络端口与防火墙矩阵](/posts/hadoop-02-network-firewall/) · [03 上 Kubernetes](/posts/hadoop-03-kubernetes/) · 配套脚本 [hadoop-port-probe.sh](/scripts/hadoop-port-probe.sh)

---

## 1. 版本与环境要求

### 1.1 版本现状

| 版本线 | 最新版本 | 发布日期 | 说明 |
|---|---|---|---|
| **3.5**（当前最新） | **3.5.0** | 2026-04-02 | 3.5 系列首个稳定版，相对 3.4 含 485 项修复/改进 |
| 3.4（维护线） | 3.4.3 | 2026-02-24 | 3.4.2 及更早版本用户应升级到此版本 |
| 3.3 | 3.3.6 | — | 长期维护 |
| 2.10 | 2.10.2 | — | 老版本线 |

- 官方下载提供 x86 与 **aarch64** 两种二进制 tar.gz，均带 SHA-512 校验和 `.asc` 签名（部署前应校验）。
- 3.4.1 起提供 "lean tar"（剔除约 500MB 的 AWS SDK），部署包更小。

### 1.2 Java 版本要求（官方 Wiki：Hadoop Java Versions）

| Hadoop 版本线 | 编译 | 运行 |
|---|---|---|
| **3.5+** | **JDK 17** | **服务端要求 JDK 17**；客户端支持 JDK 17 / 21 |
| 3.3 / 3.4 | Java 8（不支持 Java 11 编译，HADOOP-16795） | Java 8 与 Java 11（runtime only） |
| 3.0 – 3.2 | Java 8 | Java 8 |
| 2.7 – 2.10 | Java 7/8 | Java 7/8 |

- 官方以 OpenJDK 构建/测试/发布，OpenJDK 为正式支持的 JVM；其他发行版"应该也能用"，问题走 JIRA。
- **部署 3.5.0 的关键变化：服务端必须 JDK 17**（3.4 及以前 Java 8 即可），升级前先确认所有节点的 JDK。

### 1.3 其他前置条件

- **SSH 免密信任**：`sbin` 辅助脚本（start-dfs.sh / start-yarn.sh / workers 批量启停）依赖运行 Hadoop 的账号之间的 passphraseless SSH（或 Kerberos 等替代手段）。
- **生产集群应启用 Kerberos**：官方 Cluster Setup 明确写明该指南只覆盖非安全模式，所有生产集群都应使用 Kerberos。
- 从 Apache 镜像下载稳定版发行包，分发到所有节点相同的 `HADOOP_CONF_DIR`。

---

## 2. 集群规划与节点角色

### 2.1 角色布局（官方推荐）

| 角色 | 机器 | 建议运行用户 |
|---|---|---|
| NameNode（+ SecondaryNameNode） | 1 台专用 master | `hdfs` |
| ResourceManager | 1 台专用 master | `yarn` |
| WebAppProxy | 专用或与 RM 共享 | `yarn` |
| MapReduce JobHistory Server | 专用或共享 | `mapred` |
| DataNode + NodeManager | 其余全部 worker 节点 | `hdfs` / `yarn` |

- **HDFS 与 YARN 用不同用户运行**（典型为 `hdfs` 和 `yarn`）。
- 大型部署把各守护进程放在独立主机上。
- worker 节点同时跑 DataNode 和 NodeManager。

### 2.2 各子系统守护进程

| 子系统 | 守护进程 |
|---|---|
| HDFS | NameNode、SecondaryNameNode、DataNode |
| YARN | ResourceManager、NodeManager、WebAppProxy |
| MapReduce | JobHistory Server |

### 2.3 架构要点

- **NameNode**：管理文件系统元数据，以 fsimage + edits log 形式持久化命名空间。
- **DataNode**：存储实际数据，向 NameNode 上报块信息；客户端元数据走 NameNode，**实际读写 I/O 直连 DataNode**。
- **SecondaryNameNode**：周期性合并 fsimage + edits（`dfs.namenode.checkpoint.period` 默认 1 小时，`dfs.namenode.checkpoint.txns` 默认 100 万事务），控制 edits 日志体积。注意：**HA 集群中不需要也不允许再跑 SNN**（standby 自己做 checkpoint，再跑 SNN 是配置错误）。
- **Checkpoint Node**（`hdfs namenode -checkpoint`）/ **Backup Node**（`hdfs namenode -backup`）：下载/合并/上传镜像；Backup Node 通过 edits 流维持内存命名空间，只允许一个，启用后可让 NameNode 不落盘 edits（省略 `dfs.namenode.edits.dir`，用 `-importCheckpoint` 启动）。
- **YARN**：ResourceManager（全局资源仲裁）+ 每应用的 ApplicationMaster；NodeManager 为单机代理，负责容器生命周期与资源监控（CPU/内存/磁盘/网络）；容器是资源抽象单位。RM 内部拆为 **Scheduler**（纯调度，不监控状态、不保证重启失败任务；可插拔 CapacityScheduler / FairScheduler）与 **ApplicationsManager**（接收提交、为 AM 协商首个容器、AM 失败时重启 AM）。
- **ReservationSystem**：支持按时间轮廓预留资源（含准入控制）。
- **Federation**：超过数千节点时可透明拼接多个 YARN 子集群为一个大集群。

---

## 3. 配置文件体系

### 3.1 文件分层

| 层 | 文件 | 说明 |
|---|---|---|
| 只读默认值 | `core-default.xml`、`hdfs-default.xml`、`yarn-default.xml`、`mapred-default.xml` | 随发行包提供，勿改 |
| 站点定制 | `etc/hadoop/core-site.xml`、`hdfs-site.xml`、`yarn-site.xml`、`mapred-site.xml` | 覆盖默认值 |
| 环境脚本 | `etc/hadoop/hadoop-env.sh`（可选 `mapred-env.sh`、`yarn-env.sh`） | 环境变量、JVM 参数 |
| 日志 | `etc/hadoop/log4j.properties` | 守护进程日志（log4j via Commons Logging） |
| 节点清单 | `etc/hadoop/workers` | 一行一个 hostname/IP，**仅供辅助脚本使用**，非 Java 配置 |

### 3.2 hadoop-env.sh 要点

- 必须在**每个远程节点**上正确设置 `JAVA_HOME`。
- 按守护进程设置 `_OPTS` JVM 参数：`HDFS_NAMENODE_OPTS`、`HDFS_DATANODE_OPTS`、`HDFS_SECONDARYNAMENODE_OPTS`、`YARN_RESOURCEMANAGER_OPTS`、`YARN_NODEMANAGER_OPTS`、`YARN_PROXYSERVER_OPTS`、`MAPRED_HISTORYSERVER_OPTS`。
  - 例：`export HDFS_NAMENODE_OPTS="-XX:+UseParallelGC -Xmx4g"`
- 其他变量：`HADOOP_PID_DIR`、`HADOOP_LOG_DIR`（**应限制为守护进程用户可写，防符号链接攻击**）、`HADOOP_HEAPSIZE_MAX`（无单位=MB；`HADOOP_HEAPSIZE_MAX=1g` 与 `_OPTS` 里 5g 并存时，NameNode 堆取 5GB）。
- 可选通过 `/etc/profile.d` 全局导出 `HADOOP_HOME`。

### 3.3 core-site.xml

| 属性 | 示例值 |
|---|---|
| `fs.defaultFS` | NameNode URI，如 `hdfs://host:port/` |
| `io.file.buffer.size` | `131072` |

### 3.4 hdfs-site.xml

**NameNode 侧：**

| 属性 | 说明 |
|---|---|
| `dfs.namenode.name.dir` | 命名空间/事务日志的本地路径；**逗号分隔多路径 = 多副本冗余** |
| `dfs.hosts` / `dfs.hosts.exclude` | 允许/排除的 DataNode 清单（见第 8 节） |
| `dfs.blocksize` | `268435456`（256MB，适合大文件系统） |
| `dfs.namenode.handler.count` | `100`（DataNode 很多时的服务端线程数） |

**DataNode 侧：**

| 属性 | 说明 |
|---|---|
| `dfs.datanode.data.dir` | 逗号分隔的本地块存储路径，**尽量跨多块磁盘分散 I/O** |

### 3.5 yarn-site.xml

**通用（RM + NM）：**

| 属性 | 说明 |
|---|---|
| `yarn.acl.enable` | 默认 false |
| `yarn.admin.acl` | 格式 `users space groups`；`*`=所有人，单个空格=无人 |
| `yarn.log-aggregation-enable` | 默认 false |

**ResourceManager：**

| 属性 | 说明 |
|---|---|
| `yarn.resourcemanager.hostname` | 一个主机名设置全部 RM 地址 |
| `yarn.resourcemanager.address` / `.scheduler.address` / `.resource-tracker.address` / `.admin.address` / `.webapp.address` | 各服务 host:port，优先于 hostname |
| `yarn.resourcemanager.scheduler.class` | CapacityScheduler（推荐）/ FairScheduler（推荐）/ FifoScheduler（全限定类名） |
| `yarn.scheduler.minimum-allocation-mb` / `.maximum-allocation-mb` | 容器内存上下限 |
| `yarn.resourcemanager.nodes.include-path` / `.nodes.exclude-path` | 允许/排除的 NodeManager 清单 |

**NodeManager：**

| 属性 | 说明 |
|---|---|
| `yarn.nodemanager.resource.memory-mb` | 可供容器使用的物理内存 |
| `yarn.nodemanager.vmem-pmem-ratio` | 虚拟内存/物理内存比 |
| `yarn.nodemanager.local-dirs` / `.log-dirs` | 逗号分隔多路径，分散磁盘 I/O |
| `yarn.nodemanager.aux-services` | `mapreduce_shuffle` |
| `yarn.nodemanager.log.retain-seconds` | `10800`（仅在未开日志聚合时生效） |
| `yarn.nodemanager.remote-app-log-dir` | 聚合日志的 HDFS 目标目录，如 `/logs` |
| `yarn.nodemanager.remote-app-log-dir-suffix` | `logs` |
| `yarn.nodemanager.env-whitelist` | 在默认白名单外**追加 `HADOOP_MAPRED_HOME`** |
| `yarn.nodemanager.health-checker.script.path` / `.opts` / `.interval-ms` / `.script.timeout-ms` | 可选健康检查脚本：输出以 `ERROR` 开头的行即标记节点不健康，RM 拉黑，恢复后自动移除；磁盘故障另走 `yarn.nodemanager.disk-health-checker.min-healthy-disks` |

**日志聚合保留：**

| 属性 | 说明 |
|---|---|
| `yarn.log-aggregation.retain-seconds` | `-1` 禁用；设置过小会"刷爆 NameNode" |
| `yarn.log-aggregation.retain-check-interval-seconds` | `-1`；0/负数则取保留时间的 1/10 |

### 3.6 mapred-site.xml

**应用侧：**

| 属性 | 官方示例值 |
|---|---|
| `mapreduce.framework.name` | `yarn` |
| `mapreduce.map.memory.mb` / `.java.opts` | `1536` / `-Xmx1024M` |
| `mapreduce.reduce.memory.mb` / `.java.opts` | `3072` / `-Xmx2560M` |
| `mapreduce.task.io.sort.mb` / `.io.sort.factor` | `512` / `100` |
| `mapreduce.reduce.shuffle.parallelcopies` | `50` |

**JobHistory Server：**

| 属性 | 默认端口/值 |
|---|---|
| `mapreduce.jobhistory.address` | 10020 |
| `mapreduce.jobhistory.webapp.address` | 19888 |
| `mapreduce.jobhistory.intermediate-done-dir` | `/mr-history/tmp` |
| `mapreduce.jobhistory.done-dir` | `/mr-history/done` |

### 3.7 机架感知（Rack Awareness）

- **启动 HDFS 之前**配置好机架感知（管理员配置拓扑模块），官方标注 "highly recommended"。
- 副本放置策略跨机架分散（writer 所在机架放一个副本 + 跨机架放置）。
- 验证：`hdfs dfsadmin -printTopology` 打印机架/DataNode 树。

---

## 4. 安装部署流程

### 4.1 步骤总览

1. 各节点安装 JDK（3.5.0 服务端需 JDK 17）、创建 `hdfs`/`yarn`/`mapred` 服务账号、建立 SSH 免密。
2. 下载发行包，解压到统一路径；将 `etc/hadoop` 配置分发到所有节点的同一 `HADOOP_CONF_DIR`。
3. 按第 3 节编写各 site.xml、hadoop-env.sh、workers。
4. 配好机架感知后再启 HDFS。
5. **首次格式化（仅一次，hdfs 用户）**：

   ```bash
   $HADOOP_HOME/bin/hdfs namenode -format
   ```

6. 启动（整体脚本或按守护进程逐个）：

   ```bash
   # 整体
   $HADOOP_HOME/sbin/start-dfs.sh     # hdfs 用户
   $HADOOP_HOME/sbin/start-yarn.sh    # yarn 用户

   # 按进程（推荐，职责清晰）
   hdfs   --daemon start namenode     # hdfs 用户
   hdfs   --daemon start datanode     # hdfs 用户（worker 节点）
   yarn   --daemon start resourcemanager   # yarn 用户
   yarn   --daemon start nodemanager       # yarn 用户（worker 节点）
   yarn   --daemon start proxyserver
   mapred --daemon start historyserver     # mapred 用户
   ```

7. 停止：对应 `--daemon stop` 命令，或 `stop-dfs.sh` / `stop-yarn.sh`。

### 4.2 Web UI 与默认端口

| 守护进程 | URL | 默认端口 |
|---|---|---|
| NameNode | `http://nn_host:9870/` | 9870（DataNode 列表、集群统计、safemode 状态、浏览文件系统） |
| ResourceManager | `http://rm_host:8088/` | 8088 |
| MapReduce JobHistory | `http://jhs_host:19888/` | 19888 |
| JournalNode RPC | — | 8485 |
| NameNode RPC（HA 示例） | — | 8020 |
| JobHistory RPC | — | 10020 |

> **端口与防火墙**：本文只列出 Web UI 端口。完整的 RPC/数据面/shuffle/HA/JN/ZK/Kerberos 端口矩阵、主动(出站)与被动(入站)开启清单、服务间调用链、以及可直接提交的防火墙申请单，见配套文档 [网络端口与防火墙矩阵](/posts/hadoop-02-network-firewall/)。

### 4.3 单机/伪分布式

官方另有 `SingleCluster.html`（单节点/伪分布式）用于验证安装，生产部署仍以 Cluster Setup 为准。

---

## 5. HDFS 高可用（QJM 方案）

### 5.1 架构

- **Active/Standby NameNode**：3.0.0+ 支持多于 2 个 NN；同一时刻只有一个 Active 服务全部客户端操作，其余 Standby 保持状态同步以便快速 failover。
- **JournalNode（JN）法定数量**：Active NN 把每次命名空间修改持久化到**多数** JN；Standby 从 JN 读 edits 应用到自己的命名空间；failover 提升前 Standby 确保已读完 JN 上全部 edits。
- **防脑裂**：JN 同一时刻只允许一个 NN 写入；新 Active 接管写权即自动封锁旧 Active。
- **DataNode** 配置所有 NN 地址，向所有 NN 发心跳和块报告。
- **HA 集群无需 SNN/Checkpoint/Backup 节点**——standby 负责 checkpoint，再配置 SNN 是错误。

### 5.2 硬件与布局

| 组件 | 官方建议 |
|---|---|
| NameNode | Active 与 Standby 硬件对等，且与非 HA 部署同级 |
| JournalNode | 轻量守护进程，可与 NN、JobTracker 或 RM 同机；**最少 3 个，取奇数**（3/5/7…）；N 个 JN 可容忍 **(N-1)/2** 个故障 |
| ZooKeeper | 通常 3 或 5 个；可与 NN 或 RM 同机；**ZK 数据盘与 HDFS 元数据盘分开** |

### 5.3 hdfs-site.xml 关键配置

```xml
<property><name>dfs.nameservices</name><value>mycluster</value></property>
<property><name>dfs.ha.namenodes.mycluster</name><value>nn1,nn2,nn3</value></property>

<property><name>dfs.namenode.rpc-address.mycluster.nn1</name><value>machine1.example.com:8020</value></property>
<property><name>dfs.namenode.rpc-address.mycluster.nn2</name><value>machine2.example.com:8020</value></property>
<property><name>dfs.namenode.rpc-address.mycluster.nn3</name><value>machine3.example.com:8020</value></property>
<property><name>dfs.namenode.http-address.mycluster.nn1</name><value>machine1.example.com:9870</value></property>
<!-- nn2、nn3 同理；启用安全时还需 https-address -->

<property>
  <name>dfs.namenode.shared.edits.dir</name>
  <value>qjournal://node1.example.com:8485;node2.example.com:8485;node3.example.com:8485/mycluster</value>
</property>

<property>
  <name>dfs.client.failover.proxy.provider.mycluster</name>
  <value>org.apache.hadoop.hdfs.server.namenode.ha.ConfiguredFailoverProxyProvider</value>
</property>

<property><name>dfs.ha.fencing.methods</name><value>sshfence</value></property>
<property><name>dfs.ha.fencing.ssh.private-key-files</name><value>/home/exampleuser/.ssh/id_rsa</value></property>
<property><name>dfs.ha.fencing.ssh.connect-timeout</name><value>30000</value></property>

<property><name>dfs.journalnode.edits.dir</name><value>/path/to/journal/node/local/data</value></property>
```

要点：
- `qjournal://host1:port1;host2:port2;host3:port3/journalId` —— **只配一个 URI**；JN 默认端口 8485；journalId 建议复用 nameservice ID；`dfs.journalnode.edits.dir` 只能是单个本地路径（冗余靠多 JN 或本地 RAID）。
- 客户端 failover proxy：`ConfiguredFailoverProxyProvider` 或 `RequestHedgingProxyProvider`（首次调用并发探测所有 NN，之后直连 Active）。
- NN 数量：最少 2，推荐 3，**不要超过 5**（通信开销）。
- `dfs.namenode.edits.qjournals.resolution-enabled=true`：用 DNS 轮询解析替代硬编码 JN 主机。
- `dfs.ha.nn.not-become-active-in-safemode=true`：safemode 中的 NN 向 ZKFC 报 SERVICE_UNHEALTHY（自动 failover 开启时）或直接拒绝转换，同时阻止转 observer。

### 5.4 core-site.xml（HA 相关）

```xml
<property><name>fs.defaultFS</name><value>hdfs://mycluster</value></property>
<property><name>dfs.ha.automatic-failover.enabled</name><value>true</value></property>
<property><name>ha.zookeeper.quorum</name><value>zk1:2181,zk2:2181,zk3:2181</value></property>
```

- 可按 nameservice 加后缀变体：`dfs.ha.automatic-failover.enabled.my-nameservice-id`。

### 5.5 部署步骤

1. 在所有 JN 机器启动 JournalNode：`hdfs --daemon start journalnode`
2. 同步 NameNode 元数据（三选一）：
   - 全新集群：在一台 NN 上 `hdfs namenode -format`；
   - 已格式化/转 HA：在未格式化的 NN 上 `hdfs namenode -bootstrapStandby`（同时校验 JN 上事务是否足够）；
   - 非 HA 转 HA：`hdfs namenode -initializeSharedEdits` 用本地 edits 数据播种 JN。
3. 正常启动所有 NameNode（初始都是 standby，各自 Web UI 可查看状态）。
4. 自动 failover：`$HADOOP_HOME/bin/hdfs zkfc -formatZK` 初始化 ZK，然后 `start-dfs.sh`（自动带起 ZKFC）或手动 `hdfs --daemon start zkfc`。**手动 failover 切换为自动 failover 前必须先停集群。**
5. ZK 安全：`ha.zookeeper.auth=@/path/to/zk-auth.txt`、`ha.zookeeper.acl=@/path/to/zk-acl.txt`（`@` 表示文件引用；也支持 CredentialProvider）；auth 形如 `digest:hdfs-zkfcs:mypassword`，ACL 用 `org.apache.zookeeper.server.auth.DigestAuthenticationProvider` 生成，之后**重跑 `zkfc -formatZK`**。

### 5.6 管理命令 `hdfs haadmin`

```bash
hdfs haadmin
    [-transitionToActive <serviceId>]
    [-transitionToStandby <serviceId>]
    [-failover [--forcefence] [--forceactive] <serviceId> <serviceId>]
    [-getServiceState <serviceId>]
    [-getAllServiceState]
    [-checkHealth <serviceId>]
    [-help <command>]
```

- `transitionToActive/Standby`：不做 fencing，**官方说"should rarely be used"，优先用 `-failover`**。
- `-failover`：先优雅降级第一个 NN，失败则按顺序执行 fencing 方法直到一个成功，之后目标 NN 才转 Active。
- `checkHealth`：健康返回 0；**未完全实现**（除非 NN 宕机否则总成功）。
- 负载均衡健康探测：`http://NN_HOSTNAME/isActive` —— Active 返回 200，否则 405（适配 Azure/AWS LB）。

### 5.7 ZKFC 与 fencing

- ZooKeeper 提供**故障检测**（机器崩溃→会话过期）与**Active 选举**（独占临时 lock znode）。
- ZKFC 跑在**每台 NameNode 主机**上：① 周期性 ping 本地 NN 做健康监控；② 维持 ZK 会话，Active NN 持有临时 lock znode（会话过期自动删除）；③ 本机健康且锁空闲时抢锁并负责发起 failover（必要时先 fence 旧 Active）。
- 常见问答：ZKFC 与 NN 启动顺序无关；需监控 ZKFC 存活与 ZK quorum；ZK 挂掉时不触发 failover 但 HDFS 继续运行；无"首选" NN（先启动者成为 Active）；手动 `haadmin` 仍可用；failover 检测默认 5 秒（`ha.zookeeper.session-timeout.ms`）。
- **为什么还要 fencing**：QJM 已杜绝元数据脑裂（单写者），但旧 Active 故障后**仍可能继续服务读请求**（读到旧数据，直到它下次写 JN 时自我关闭），所以要配 fencing，且**最后一项必须是保证成功的方法**（如 `shell(/bin/true)`）以保可用性。
- fencing 方法（回车分隔列表，按序尝试）：
  - `sshfence([[username][:port]])`：SSH 到目标用 `fuser` 杀服务端口进程；需免密（`dfs.ha.fencing.ssh.private-key-files`），超时 `dfs.ha.fencing.ssh.connect-timeout`（ms）。
  - `shell(/path/to/script.sh arg1 arg2)`：任意 bash；括号内不能含右括号；退出码 0 = 成功；**无内置超时，需脚本自行实现**；环境变量含 Hadoop 配置（`.`→`_`）及 `$target_host/$target_port/$target_address/$target_nameserviceid/$target_namenodeid`。
  - `powershell(NameNode)`：Windows 专用，按命令行唯一串匹配 java.exe。
  - 自定义：实现 `org.apache.hadoop.ha.NodeFencer`。

### 5.8 Standby 低延迟（observer reads 相关）

- `dfs.ha.tail-edits.in-progress`：允许 tail 未 finalize 的 edits 段并利用 JN 内存 edit cache（默认关闭），把 standby 滞后降到毫秒级，主要配合 Standby/Observer Reads（HDFS-12943）。
- `dfs.journalnode.edit-cache-size.bytes`：**XML 中该值留空，1MB 是代码默认**（官方描述原文："transactions ... are around 200 bytes on average, so the default of 1MB can store around 5000 transactions"），且**仅当 `dfs.ha.tail-edits.in-progress=true` 时才启用**；监控 `RpcRequestCacheMissAmountNumMisses` / `RpcRequestCacheMissAmountAvgTxns`。
- `dfs.journalnode.edit-cache-size.fraction`：按 JVM 最大内存比例设置（与 bytes 二选一，bytes 优先），保持 < 0.9。

### 5.9 HA 集群的升级

- 停所有 NN → 装新版本 → **启动全部 JN（关键，缺任何一个 JN 都会导致操作失败）** → 一台 NN 带 `-upgrade` 启动（直接成为 Active，升级本地目录与共享 edit log）→ 另一台 NN 执行 `-bootstrapStandby`（**standby 带 `-upgrade` 启动是错误**）。
- 状态：`hdfs dfsadmin -upgrade query`（至少一个 NN 在跑）；finalize：`hdfs dfsadmin -finalizeUpgrade`（一个 NN 处于 Active）。finalize/rollback 前重启：正常启动、不带任何 flag。
- 回滚：停两个 NN，在**当初执行 upgrade 的那台**上跑 rollback（回滚本地目录与共享日志），另一台再 `-bootstrapStandby`。

---

## 6. YARN 高可用

### 6.1 架构

- Active/Standby RM 对；转 Active 由管理员 CLI 触发，或开启自动 failover 时由**内嵌** failover controller 触发。
- 与 HDFS 不同：**无需独立 ZKFC 守护进程**——RM 内嵌 ZooKeeper `ActiveStandbyElector` 同时充当故障探测器与 leader 选举器。
- 客户端/AM/NM 行为：client 与节点的 `yarn-site.xml` 必须列出**所有 RM**；三者轮询 RM 直到找到 Active；Active 死亡后继续轮询新 Active。
- 状态存储：`ZKRMStateStore`（**HA 推荐**，隐式单写者，无需额外 fencing 防脑裂）或 `FileSystemRMStateStore`；开启 RM Restart 后，新 Active 加载旧状态续跑，每个托管应用起新 attempt——**应用应周期性 checkpoint** 以减少丢失。
- 安全注意：使用 ZKRMStateStore 时，**不要在 ZooKeeper 集群上设置 `zookeeper.DigestAuthenticationProvider.superDigest`**，否则 ZK 管理员可读取 YARN 应用/用户凭据。

### 6.2 配置属性

| 属性 | 含义 |
|---|---|
| `yarn.resourcemanager.ha.enabled` | 启用 RM HA |
| `yarn.resourcemanager.ha.rm-ids` | RM 逻辑 ID，如 `rm1,rm2` |
| `yarn.resourcemanager.hostname.rm-id` | 每个 rm-id 的主机名（或逐项配地址） |
| `yarn.resourcemanager.address.rm-id` | 客户端提交作业的 host:port |
| `yarn.resourcemanager.scheduler.address.rm-id` | AM 申请资源的 host:port |
| `yarn.resourcemanager.resource-tracker.address.rm-id` | NM 上报的 host:port |
| `yarn.resourcemanager.admin.address.rm-id` | 管理命令 host:port |
| `yarn.resourcemanager.webapp.address.rm-id` | RM Web 地址（`yarn.http.policy=HTTPS_ONLY` 时不需要） |
| `yarn.resourcemanager.webapp.https.address.rm-id` | RM HTTPS Web 地址（HTTP_ONLY 时不需要） |
| `yarn.resourcemanager.ha.id` | 本机 RM 在 ensemble 中的 ID；可选，但设置后每个 RM 必须有各自 ID |
| `yarn.resourcemanager.ha.automatic-failover.enabled` | 自动 failover；**HA 开启时默认启用** |
| `yarn.resourcemanager.ha.automatic-failover.embedded` | 使用内嵌选举器；HA 开启时默认启用 |
| `yarn.resourcemanager.cluster-id` | 集群标识；选举器用它防止 RM 成为**别的集群**的 Active |
| `yarn.resourcemanager.zk-address` | ZK quorum，状态存储与内嵌选举共用 |
| `yarn.client.failover-proxy-provider` | HA 模式客户端/AM/NM 的 failover 类（默认 `org.apache.hadoop.yarn.client.ConfiguredRMFailoverProxyProvider`） |
| `yarn.client.failover-no-ha-proxy-provider` | 非 HA 模式的对应配置 |
| `yarn.client.failover-max-attempts` / `-sleep-base-ms` / `-sleep-max-ms` / `-retries` / `-retries-on-socket-timeouts` | failover 重试与退避参数 |

**官方最小配置样例：**

```xml
<property><name>yarn.resourcemanager.ha.enabled</name><value>true</value></property>
<property><name>yarn.resourcemanager.cluster-id</name><value>cluster1</value></property>
<property><name>yarn.resourcemanager.ha.rm-ids</name><value>rm1,rm2</value></property>
<property><name>yarn.resourcemanager.hostname.rm1</name><value>master1</value></property>
<property><name>yarn.resourcemanager.hostname.rm2</name><value>master2</value></property>
<property><name>yarn.resourcemanager.webapp.address.rm1</name><value>master1:8088</value></property>
<property><name>yarn.resourcemanager.webapp.address.rm2</name><value>master2:8088</value></property>
<property><name>yarn.resourcemanager.zk-address</name><value>zk1:2181,zk2:2181,zk3:2181</value></property>
```

### 6.3 管理命令与 Web

```bash
yarn rmadmin -getServiceState rm1   # -> active
yarn rmadmin -getServiceState rm2   # -> standby
```

- 开启自动 failover 后**拒绝手动转换**（如 `yarn rmadmin -transitionToStandby rm1` 会被拒，理由是可能脑裂）；确需手动可加 `--forcemanual`，慎用。
- Standby RM 的 Web 请求（除 About 页）自动重定向到 Active；REST API 同样重定向。
- LB 健康探测：`http://RM_HOSTNAME/isActive` —— Active 返回 200，否则 405。

---

## 7. 滚动升级 / 降级 / 回滚

### 7.1 基本概念

- 滚动升级允许各守护进程**独立升级**：DN 与 NN 分开、NN 之间分开、NN 与 DN/JN 分开。依赖两个 Hadoop 2 能力：**HA NameNode** 与**线协议兼容（wire compatibility）**。仅支持 Hadoop 2.4.0+。
- 若新版本引入了与旧版不兼容的新特性：**先禁用该特性 → 升级 → 再启用**。
- HA 集群的官方流程只覆盖 NN 和 DN；**JournalNode 与 ZooKeeper 节点不在滚动范围内**（升级它们可能带来集群停机）。

### 7.2 升级四阶段（非联邦 HA 集群）

**阶段 1 — 准备：**

```bash
hdfs dfsadmin -rollingUpgrade prepare   # 生成用于回滚的 fsimage
hdfs dfsadmin -rollingUpgrade query     # 反复执行，直到出现 "Proceed with rolling upgrade"
```

**阶段 2 — 升级 Active 与 Standby NN（设 NN1 active、NN2 standby）：**

1. 关闭并升级 NN2；
2. 以 standby 身份带 flag 启动 NN2：`hdfs namenode -rollingUpgrade started`（允许启动时镜像目录存在不同 layout version）；
3. 从 NN1 failover 到 NN2（NN2 变 active，NN1 变 standby）；
4. 关闭并升级 NN1；
5. 以 standby 身份带 `-rollingUpgrade started` 启动 NN1。

**阶段 3 — 滚动升级 DN：**

1. 选一个小子集（如一个机架）：

   ```bash
   hdfs dfsadmin -shutdownDatanode <DATANODE_HOST:IPC_PORT> upgrade
   hdfs dfsadmin -getDatanodeInfo <DATANODE_HOST:IPC_PORT>   # 等待关闭完成（类似 ping）
   ```

   关闭后升级并重启该 DN；子集内可并行处理。
2. 重复直到所有 DN 升级完成。

**阶段 4 — 收尾：**

```bash
hdfs dfsadmin -rollingUpgrade finalize
```

**联邦集群**：同样流程，但 prepare/finalize 按**每个 namespace** 执行，阶段 2 按**每对 active/standby NN** 执行；DN 升级不变。

**非 HA 集群（带停机）**：NN 无法免停机，DN 仍可滚动。阶段 2 替换为：停 SNN → 停并升级 NN → 带 `-rollingUpgrade started` 启动 NN → 升级并重启 SNN。

### 7.3 降级（Downgrade）vs 回滚（Rollback）

| | 降级 Downgrade | 回滚 Rollback |
|---|---|---|
| 数据效果 | 软件回到升级前版本，**保留用户数据** | 软件与**用户数据**都回到升级前状态 |
| 升级开始后新建的文件 | 仍可用 | **不可用** |
| 升级开始后删除的文件 | 保持删除 | **被恢复** |
| 是否滚动 | 是 | 否，**需要集群停机** |
| 约束 | 仅当 NN 与 DN 的 **layout version 都未变**时才允许 | 总是支持 |

- 时机约束：两者都只能在**升级开始后、终止前**进行；finalize / downgrade / rollback 各自都会终止升级——**finalize 或降级后不能再回滚，finalize 后不能再降级**。

**降级流程（HA，滚动）：**

1. 先 DN（与升级相同的小子集循环，改为降级并重启）；
2. 再 NN：停 NN2 → 降级 → **正常启动为 standby（不带任何 flag）** → failover 到 NN2 → 停 NN1 → 降级 → 正常启动为 standby；
3. `hdfs dfsadmin -rollingUpgrade finalize`。

- **DN 必须先于 NN**：协议向后兼容但不向前兼容——旧 DN 能与新 NN 通信，反之不行。
- 文档警告：**NN 显式 downgrade flag 已废弃（obsolete）**，正常启动即可。

**回滚流程（需停机）：**

```bash
hdfs namenode -rollingUpgrade rollback
hdfs datanode -rollback        # DN 以 -rollback 选项启动
```

1. 停所有 NN 和 DN；所有机器恢复升级前版本；
2. NN1 以 `-rollingUpgrade rollback` 启动为 Active；
3. NN2 执行 `-bootstrapStandby`，正常启动；
4. DN 以 `-rollback` 启动。

### 7.4 相关命令语义

- `hdfs dfsadmin -rollingUpgrade <query|prepare|finalize>`：查询状态 / 发起升级 / 完成升级。
- `hdfs dfsadmin -shutdownDatanode <host:port> [upgrade]`：提交关闭请求；带 `upgrade` 时客户端被建议**等待其重启**并启用快速启动模式（若重启太慢，客户端超时后忽略该节点并禁用快速启动）；命令立即返回，用 `getDatanodeInfo` 确认关闭完成。
- `hdfs namenode -rollingUpgrade <rollback|started>`：回滚到升级前版本+数据 / 允许混合 layout version 启动。
- 老式（非滚动）升级：`sbin/start-dfs.sh -upgrade` → `-finalizeUpgrade`；回滚：`hdfs namenode -rollback` + `sbin/start-dfs.sh -rollback`；保留路径冲突用 `-upgrade -renameReserved [key=value]`（默认后缀 `.<LAYOUT-VERSION>.UPGRADE_RENAMED`）。

---

## 8. DataNode 运维（下线 / 维护 / 热插拔）

### 8.1 两类状态

NameNode 对每个 DataNode 维护 **liveness**（live / dead / stale）与 **admin state** 两类状态。admin state 共五种：

| 状态 | 含义 |
|---|---|
| `NORMAL` | 节点在服务中 |
| `DECOMMISSIONED` | 节点已下线 |
| `DECOMMISSION_INPROGRESS` | 正在转入下线状态 |
| `IN_MAINTENANCE` | 节点处于维护状态 |
| `ENTERING_MAINTENANCE` | 正在转入维护状态 |

四种管理操作：decommission（下线）、recommission（重新上线）、进入维护、退出维护。

### 8.2 下线（Decommission）

- 流程：节点进入 `DECOMMISSION_INPROGRESS`，当其所有块**按各自副本因子在其他节点完成全量复制**后转为 `DECOMMISSIONED`；之后可关机做数天/数周的长修，修完再 recommission。
- **两步操作**：
  1. 更新主机清单文件，两种格式：
     - **纯 hostname 格式（默认）**：每行一个 hostname/IP；只支持 decommission/recommission，**不支持维护状态**；用 `dfs.hosts`（include 清单）与 `dfs.hosts.exclude`（exclude 清单）。例：`dfs.hosts` 列 host1–host4，`dfs.hosts.exclude` 列 host3、host4 → 下线这两台。
     - **JSON 格式**：设 `dfs.namenode.hosts.provider.classname=org.apache.hadoop.hdfs.server.blockmanagement.CombinedHostFileManager`，`dfs.hosts` 指向 JSON 文件；字段：`hostName`（必填）、`upgradeDomain`（可选）、`adminState`（可选，默认 `NORMAL`，可设 `DECOMMISSIONED` / `IN_MAINTENANCE`）、`port`（可选）、`maintenanceExpireTimeInMS`（可选，epoch 毫秒过期时间，默认永久）。
  2. 重载：`hdfs dfsadmin -refreshNodes`（重读 hosts/exclude，更新允许/下线/重新上线的 DataNode；JSON 模式下两个清单都来自 `dfs.hosts` 指向的 JSON 文件）。
- **Recommission**：把节点移出 exclude 清单 / 将 `adminState` 改回 `NORMAL`（或删掉该字段），再 `refreshNodes`。
- **状态确认**：NameNode WebUI 与 JMX 暴露 admin state；集群级用 `hdfs dfsadmin -report`；路径级用 `hdfs fsck <path>`（只显示 decommission 状态），`hdfs fsck <path> -maintenance` 额外包含维护状态。完成标志 = 节点到达 `DECOMMISSIONED`（官方未提供专门的进度命令）。

### 8.3 维护状态（Maintenance）

- 面向**短时停机**（分钟/小时级），避免全量重复制的开销：节点进入 `ENTERING_MAINTENANCE`，其块在其他节点**达到最小复制（minimally replicated）**后立即转 `IN_MAINTENANCE`；之后由管理员手动退出维护。
- `maintenanceExpireTimeInMS` 到期后**自动退出维护，无需人工干预**。
- **维护状态必须用 JSON 格式配置**（官方明确 "This format is required to put datanodes to maintenance states"），例如 host4 配 `"upgradeDomain": "ud2"`、`"adminState": "IN_MAINTENANCE"`。
- 集群级参数（默认值即可，详见 hdfs-default.xml）：`dfs.namenode.maintenance.replication.min`、`dfs.namenode.decommission.interval`、`dfs.namenode.decommission.blocks.per.interval`、`dfs.namenode.decommission.max.concurrent.tracked.nodes`。

### 8.4 Backing-off Decommission Monitor（实验特性）

- 传统 decommission 监控会长时间持有 NameNode 写锁排队重复制，且多节点并发下线时逐节点推进。**HDFS-14854** 提供替代实现，默认关闭：
  - `dfs.namenode.decommission.monitor.class=org.apache.hadoop.hdfs.server.blockmanagement.DatanodeAdminBackoffMonitor`
  - 相关参数：`dfs.namenode.decommission.backoff.monitor.pending.limit`、`dfs.namenode.decommission.backoff.monitor.pending.blocks.per.lock`

### 8.5 优雅关闭与其他 DN 运维命令

- `hdfs dfsadmin -shutdownDatanode <host:ipc_port> [upgrade]`：提交关闭请求（滚动升级用，见 7.4）；`-getDatanodeInfo <host:ipc_port>` 确认已关闭。
- `hdfs dfsadmin -evictWriters <host:ipc_port>`：强制该 DN 驱逐所有正在写块的客户端——**decommission 因慢写客户端卡住时使用**。
- `hdfs dfsadmin -listOpenFiles [-blockingDecommission] [-path <path>]`：列出打开的文件（含客户端名/机器）；`-blockingDecommission` 过滤出**阻塞下线的文件**。
- `hdfs dfsadmin -reconfig datanode <host:ipc_port> start|status`：热重配置（hot-swap）；`livenodes` / `decomnodes` 变体批量作用于所有 live / 下线中的 DN；`properties` 列出可重配置属性。
- `hdfs dfsadmin -refreshNamenodes <datanode_host:port>`：DN 重载配置——停掉被移除的 block pool、启动新的。
- `hdfs dfsadmin -getVolumeReport <datanode_host:port>`：获取某 DN 的卷报告。
- `hdfs dfsadmin -deleteBlockPool <datanode_host:port> <blockpoolId> [force]`：删除 block pool 目录（`force` 连带内容，否则仅空目录可删）；仍在服务的 pool 删除会失败。
- `hdfs dfsadmin -triggerBlockReport [-incremental] <host:ipc_port> [-namenode <nn_host:ipc_port>]`：触发块报告（默认全量，`-incremental` 增量；可指定目标 NN）。
- **Block pinning**（2.7.0+）：`dfs.datanode.block-pinning.enabled`（默认关），只影响 `create()` 写入 favored nodes 的块，利于 HBase RegionServer 本地性。

---

## 9. 日常运维命令速查

### 9.1 hdfs dfsadmin

| 命令 | 用途 |
|---|---|
| `-report [-live] [-dead] [-decommissioning] [-enteringmaintenance] [-inmaintenance] [-slownodes]` | 文件系统基本统计；DFS 用量与 `du` 不同（计入副本、校验和、快照的原始空间）；`-slownodes` 找**比同伴延迟高的慢节点** |
| `-safemode enter\|leave\|get\|wait\|forceExit` | 安全模式（NN 只读，不复制/删除块）；启动时自动进入，达到最小复制条件自动退出；手动进入需手动退出；`forceExit` 用于元数据不一致（可能丢数据）或回滚触发的强制退出状态 |
| `-saveNamespace [-beforeShutdown]` | 保存命名空间并重置 edits（需 safemode）；`-beforeShutdown` 仅当距上次 checkpoint 超过可配置窗口才执行——**关机前使用，防 fsimage/editlog 损坏** |
| `-rollEdits` | 在 Active NN 上滚动 edit log |
| `-metasave <filename>` | 将 NN 主要结构写到 `hadoop.log.dir` 下的文件（同名覆盖），每行依次为：心跳中的 DN、等待复制的块、正在复制的块、等待删除的块 |
| `-refreshNodes` | 重读 hosts/exclude（见第 8 节） |
| `-setQuota <quota> <dir>...` / `-clrQuota` / `-setSpaceQuota <quota> [-storageType <type>] <dir>...` / `-clrSpaceQuota` | 配额管理（详见 HDFS Quotas Guide） |
| `-restoreFailedStorage true\|false\|check` | 开关故障存储副本的自动恢复 |
| `-finalizeUpgrade` | DN 删除上一版本工作目录，然后 NN 同样处理（**删除升级备份，之后不可回滚**） |
| `-upgrade query\|finalize` | 查询当前升级状态 / 等同 `-finalizeUpgrade`（没有 `-getUpgradeStatus` 这个选项） |
| `-rollingUpgrade <query\|prepare\|finalize>` | 滚动升级（见第 7 节） |
| `-refreshServiceAcl` / `-refreshUserToGroupsMappings` / `-refreshSuperUserGroupsConfiguration` / `-refreshCallQueue` / `-refresh <host:ipc_port> <key> [args]` | 运行时热刷新 ACL/用户组映射/超级用户组/调用队列/通用刷新 |
| `-reconfig <namenode\|datanode> <host:ipc_port\|livenodes\|decomnodes> <start\|status\|properties>` | 热重配置 |
| `-printTopology` | 从 NN 打印机架/节点树 |
| `-setBalancerBandwidth <bytes/sec>` | 每 DN 平衡限速，**覆盖 `dfs.datanode.balance.bandwidthPerSec`，且不持久化** |
| `-getBalancerBandwidth <host:ipc_port>` | 查询某 DN 平衡带宽 |
| `-fetchImage <local_dir>` | 下载最新 fsimage 到本地 |
| `-allowSnapshot <dir>` / `-disallowSnapshot <dir>` / `-provisionSnapshotTrash <dir> [-all]` | 快照启用/停用/快照回收站（停用前须先删除快照） |
| `-shutdownDatanode` / `-evictWriters` / `-getDatanodeInfo` / `-listOpenFiles` / `-triggerBlockReport` / `-getVolumeReport` / `-deleteBlockPool` / `-refreshNamenodes` | DN 级运维（见 8.5） |
| `-fs <child fs mount link URI> <options>` | ViewFsOverloadScheme 下对目标集群执行，如 `hdfs dfsadmin -fs hdfs://nn1 -safemode enter` |
| `-help [cmd]` | 帮助 |

### 9.2 hdfs balancer

```bash
hdfs balancer
  [-policy <datanode|blockpool>]
  [-threshold <percentage>]
  [-exclude [-f <hosts-file> | <host1,host2,...>]]
  [-include [-f <hosts-file> | <host1,host2,...>]]
  [-source  [-f <hosts-file> | <host1,host2,...>]]
  [-blockpools <blockpool-id-list>]
  [-idleiterations <n>]          # 默认 5
  [-runDuringUpgrade]
  [-asService]                   # hdfs --daemon start balancer -asService 或 sbin/start-balancer.sh -asService
  [-sortTopNodes]
  [-limitOverUtilizedNum <n>]
  [-hotBlockTimeInterval <interval>]
```

- `-policy`：`datanode`（默认，所有 DN 均衡即整体均衡）/ `blockpool`（每 DN 的每个 block pool 都均衡，**更严格**）。
- `-threshold`：磁盘容量百分比阈值，覆盖默认值。
- `-exclude` 排除节点；`-include` 限定只平衡这些节点；`-source` 指定只从这些节点搬出。
- `-idleiterations`：退出前最大空转轮数（默认 5）。
- `-runDuringUpgrade`：升级期间仍运行（通常不需要；不会改变过载机器的已用空间）。
- `-sortTopNodes`：优先调度高利用率 DN；`-limitOverUtilizedNum`：限制过载 DN 数量；`-hotBlockTimeInterval`：优先搬冷块（区间内未被访问/修改）。
- 交互式 Ctrl-C 停止；带宽用 `dfsadmin -setBalancerBandwidth` 控制（覆盖 `dfs.datanode.balance.bandwidthPerSec`，不持久）。
- **工具模式退出条件**：全部均衡；连续多轮（默认 5）无字节移动；无可移动块；升级进行中；出错。
- **服务模式**（守护进程）：轮次间隔 `dfs.balancer.service.interval`；异常重试 `dfs.balancer.service.retries.on.exception`。
- 用途：扩容 DN 后重新均衡块分布（HADOOP-1652）。

### 9.3 hdfs namenode / datanode / secondarynamenode / journalnode / zkfc

```bash
hdfs namenode [-backup] | [-checkpoint] |
  [-format [-clusterid cid] [-force] [-nonInteractive]] |
  [-upgrade [-clusterid cid] [-renameReserved<k-v pairs>]] |
  [-upgradeOnly [-clusterid cid] [-renameReserved<k-v pairs>]] |
  [-rollback] |
  [-rollingUpgrade <rollback|started>] |
  [-importCheckpoint] |
  [-initializeSharedEdits] |
  [-bootstrapStandby [-force] [-nonInteractive] [-skipSharedEditsCheck]] |
  [-recover [-force]] |
  [-metadataVersion]
```

- `-format`：格式化指定 NN（启动→格式化→关闭）；name 目录已存在且集群禁止重格式化时抛 NameNodeFormatException。
- `-upgrade` / `-upgradeOnly`：分发新版本后带此选项启动 / 只升级 NN 然后关闭。
- `-rollback`：回退到上一版本（停集群、分发旧版本后执行）。
- `-importCheckpoint`：从 `dfs.namenode.checkpoint.dir` 读镜像存入当前目录。
- `-initializeSharedEdits`：格式化新的共享 edits 目录并拷贝足够 edit log 段供 standby 启动。
- `-bootstrapStandby`：从 Active NN 拷贝最新命名空间快照初始化 standby 存储（HA 初建）；`-skipSharedEditsCheck` 跳过共享 edits 充分性检查。
- `-recover [-force]`：恢复损坏文件系统上丢失的元数据（Recovery Mode，**最后手段**，先备份 edits/fsimage）。
- `-metadataVersion`：校验配置目录存在，打印软件与镜像元数据版本。
- `hdfs datanode [-regular | -rollback | -rollingupgrade rollback]`：正常启动（默认）/ 回滚 DN / 回滚滚动升级。
- `hdfs secondarynamenode [-checkpoint [force]] | [-format] | [-geteditsize]`：EditLog ≥ `fs.checkpoint.size` 时 checkpoint（`force` 无条件）；`-geteditsize` 打印未 checkpoint 事务数。
- `hdfs journalnode`、`hdfs zkfc [-formatZK [-force] [-nonInteractive]]`。

### 9.4 fsck 与故障排查

- `bin/hdfs fsck <path>`：报告丢失/复制不足的块；**只报告不修复**；默认忽略打开的文件。
- Safemode：多数块上报后自动退出；通过 NN WebUI 或 `dfsadmin -safemode` 查看。
- Recovery Mode（`namenode -recover [-force]`）：仅存储损坏时的最后手段，先备份 edits/fsimage。
- 扩展性：**NameNode 堆是主要上限**；增大平均文件大小有帮助。
- 进一步参考：hdfs-default.xml、HDFS Commands Guide、Hadoop Wiki/FAQ、user@hadoop.apache.org。

---

## 10. 监控与可观测性

| 手段 | 说明 |
|---|---|
| NameNode WebUI（9870） | DataNode 列表、集群统计、safemode 状态、文件系统浏览；HA 下各 NN UI 显示自身状态 |
| ResourceManager WebUI（8088） | Standby RM 自动重定向到 Active（About 页除外） |
| JobHistory WebUI（19888） | MapReduce 作业历史 |
| JMX | 暴露 DN admin state 等（NN/DN/RM/NM 均有） |
| `hdfs dfsadmin -report` / `-metasave` | 集群统计 / NN 内部结构落盘 |
| `hdfs dfsadmin -report -slownodes` | 慢节点识别 |
| Balancer 退出条件 | 见 9.2 |
| YARN 相关文档 | NodeManager、Timeline Server / Timeline Service V.2、Node Labels/Attributes、Graceful Decommission、Opportunistic Containers、Shared Cache、GPU/FPGA、Placement Constraints、YARN UI2、RM/NM/Timeline REST API |
| Common 可观测 | Tracing、Metrics、Async Profiler Servlet、FairCallQueue |
| 日志 | `etc/hadoop/log4j.properties`（log4j via Commons Logging）；YARN 日志聚合见 3.5 |

---

## 11. 安全部署要点

- **Kerberos**：官方明确生产集群应全部使用 Kerberos（Cluster Setup 只覆盖非安全模式）；启用安全时 HA 需配 `dfs.namenode.https-address.*`、`yarn.resourcemanager.webapp.https.address.rm-id`。
- **YARN ACL**：`yarn.acl.enable`（默认 false）+ `yarn.admin.acl`（`users space groups`；`*`=所有人，**单个空格=无人**）。
- **ZK 认证（HA）**：`ha.zookeeper.auth=@/path`、`ha.zookeeper.acl=@/path`（`@`=文件引用，支持 CredentialProvider）；digest 凭据 + `DigestAuthenticationProvider` 生成 ACL；改完重跑 `zkfc -formatZK`。
- **YARN + ZKRMStateStore**：ZK 集群上**不要设** `zookeeper.DigestAuthenticationProvider.superDigest`。
- **目录权限**：`HADOOP_PID_DIR`、`HADOOP_LOG_DIR` 限制为守护进程用户可写（防符号链接攻击）。
- 相关文档：SecureMode、ServiceLevelAuth、HttpAuthentication、CredentialProviderAPI、Superusers（Proxy User）、HDFS Permissions Guide、Transparent Encryption、YarnApplicationSecurity。

---

## 12. 部署检查清单（Quick Checklist）

1. [ ] 所有节点 JDK 17（3.5.0 服务端硬性要求）、时区/时钟同步
2. [ ] `hdfs`/`yarn`/`mapred` 服务账号 + SSH 免密（sbin 脚本依赖）
3. [ ] 发行包 SHA-512/签名校验，分发到所有节点统一路径
4. [ ] `etc/hadoop` 配置一致分发（core/hdfs/yarn/mapred-site.xml、hadoop-env.sh、workers）
5. [ ] `JAVA_HOME` 在 hadoop-env.sh 中对所有远程节点正确
6. [ ] 机架感知配置完成后再启 HDFS
7. [ ] NN：`dfs.namenode.name.dir` 多路径冗余；DN：`dfs.datanode.data.dir` 跨盘
8. [ ] HA：JN ≥3 且奇数、ZK 3/5 且数据盘独立、fencing 最后一项保证成功
9. [ ] YARN HA：`cluster-id` 正确、ZKRMStateStore、ZK 无 superDigest
10. [ ] 首次 `hdfs namenode -format`（仅一次）→ 启动 → WebUI 验证（9870/8088/19888）
11. [ ] 日志聚合保留策略设置合理（过小刷爆 NN）
12. [ ] 升级前：`-saveNamespace`、`-rollingUpgrade prepare`、确认 "Proceed with rolling upgrade"
13. [ ] 网络放通：按配套矩阵文档提交防火墙申请单，固定全部随机端口（`yarn.nodemanager.address` 默认 `:0`），并用 [hadoop-port-probe.sh](/scripts/hadoop-port-probe.sh) 在目标网段验证全绿

---

## 13. 官方文档索引（r3.5.0）

- 部署：`SingleCluster.html`、`ClusterSetup.html`、`CommandsManual.html`、`UnixShellGuide.html`
- HDFS：`HdfsDesign.html`、`HdfsUserGuide.html`、`HDFSCommands.html`、`HDFSHighAvailabilityWithQJM.html`、`ObserverNameNode.html`、`Federation.html`、`HdfsRollingUpgrade.html`、`HdfsDataNodeAdminGuide.html`、`HdfsSnapshots.html`、`HDFSErasureCoding.html`、`HDFSDiskbalancer.html`、`HdfsUpgradeDomain.html`、`HdfsQuotaAdminGuide.html`、`HdfsPermissionsGuide.html`、`ArchivalStorage.html`、`SLGUserGuide.html`
- YARN：`YARN.html`、`YarnCommands.html`、`ResourceManagerHA.html`、`ResourceManagerRestart.html`、`NodeManager.html`、`GracefulDecommission.html`、`CapacityScheduler.html`、`FairScheduler.html`、`NodeLabel.html`、`TimelineServer.html`、`Federation.html`、`DockerContainers.html`、`NodeManagerCgroups.html`
- MapReduce：`MapReduceTutorial.html`、`MapredCommands.html`、`DistributedCacheDeploy.html`
- 安全/通用：`SecureMode.html`、`ServiceLevelAuth.html`、`HttpAuthentication.html`、`CredentialProviderAPI.html`、`Superusers.html`、`RackAwareness.html`、`NativeLibraries.html`、`FairCallQueue.html`、`Tracing.html`、`Metrics.html`
- 配置参考：`core-default.xml`、`hdfs-default.xml`、`yarn-default.xml`、`mapred-default.xml`、`DeprecatedProperties.html`
- 工具：`DistCp.html`、`HadoopArchives.html`、`HadoopArchiveLogs.html`、`HDFSFederationBalance.html`、`SchedulerLoadSimulator.html`、`Dynamometer.html`、`Benchmarking.html`
- 变更：`hadoop-project-dist/hadoop-common/release/`（Changelog）

> 注：3.5.0 发布页仅给出"相对 3.4 的 485 项变更"与下载/校验信息，"major changes overview" 页在官网当前不可达（404）；Java 要求变化（服务端 JDK 17）来自官方 Wiki 的 Hadoop Java Versions 页。

---

**本系列**：[01 部署、HA 与运维](/posts/hadoop-01-deploy-ops/) · [02 网络端口与防火墙矩阵](/posts/hadoop-02-network-firewall/) · [03 上 Kubernetes](/posts/hadoop-03-kubernetes/) · 配套脚本 [hadoop-port-probe.sh](/scripts/hadoop-port-probe.sh)
