---
title: "Hive 4.x（01）：版本、架构与部署"
date: 2026-12-02T16:00:00+08:00
draft: false
description: "4.2.1 版本基线与依赖矩阵（JDK 21 / Hadoop 3.4.1 / Tez 0.10.5）、架构组件与端口清单、三条部署路径（Docker/Tarball/源码构建）、Iceberg REST Catalog 集成、配置文件体系、schematool 与 MetaTool。"
tags: ["Hive", "Metastore", "HiveServer2", "部署"]
series: "Hive 4.x 运维"
---

> 整理自 hive.apache.org 官网（下载页 + `/docs/latest/` 新版文档站），整理时间 2026-12-02。cwiki.apache.org 上的 Hive 运维文档已只读，现以新版文档站为准；文中未标注「官方未覆盖」的内容均来自官方页面原文。
>
> **本系列**：[01 版本、架构与部署](/posts/hive-01-deploy/) · [02 ACID、监控安全与升级](/posts/hive-02-ops/) · [03 选型、规模与生产参考](/posts/hive-03-scale/) · [04 故障排查实战](/posts/hive-04-troubleshooting/)

# Apache Hive 最新版本部署运维知识梳理

> 整理时间：2026-12-02
> 资料来源：hive.apache.org 官网（下载页 + `/docs/latest/` 新版文档站，即原 cwiki AdminManual/User Manual 迁移后的版本）
> 说明：cwiki.apache.org/confluence/display/Hive 已**只读**，所有运维文档现以 `https://hive.apache.org/docs/latest/` 为准。文中未标注"官方未覆盖"的内容均来自官方页面原文。

---

## 1. 版本基线与依赖矩阵（部署前先定这个）

| 项目 | 值 | 备注 |
|---|---|---|
| 当前最新稳定版 | **4.2.1** | 发布于 **2026-08-24**，bugfix 版本 |
| 4.2.1 修复内容 | 3 个安全漏洞 | ① Metastore direct-SQL 分区路径 ② HiveServer2 SAML bearer-token 认证 ③ Avro SerDe schema URL 处理 |
| Hadoop | **3.4.1** | 4.2.0 / 4.2.1 |
| Tez | **0.10.5** | 4.2.0 / 4.2.1 |
| Java | **JDK 21（最低要求）** | 4.2.x 引入 JDK 21 支持并把它设为最低版本 |
| 旧版本参考 | 4.1.0 → JDK 17 / Hadoop 3.4.1 / Tez 0.10.5；4.0.1 → Hadoop 3.3.6 / Tez 0.10.4 | 升级路径判断用 |

**EOL 现状（重要）**：1.x（2024-04-11）、2.x（2024-05-20）、3.x（2024-10-08）**全部已停止支持**，官方敦促尽快升级到最新版。仍在跑 3.x 的集群属于无补丁状态。

**下载地址**
- 受支持版本镜像：`http://www.apache.org/dyn/closer.cgi/hive/`
- 历史归档：`https://archive.apache.org/dist/hive/`

**官方文档的一个坑（务必注意）**：`/docs/latest/admin/adminmanual-installation/` 页面仍写着 "Java 1.7 (preferred)"、"Hadoop 2.x (preferred)"，这是从旧 wiki 迁移过来、最后更新于 2024-12-12 的**过期内容**；`admin/manual-installation/` 写的是 Java 8 + Maven 3.6.3 + Protobuf 2.5 + Hadoop 3.3.6。**以下载页的版本声明为准（JDK 21 / Hadoop 3.4.1 / Tez 0.10.5）**，不要照抄 admin 安装页的依赖版本。

---

## 2. 架构组件与端口清单

Hive 4.x 部署上是**两个可独立部署的服务 + 一个执行引擎**：

```mermaid
%%{init: {"flowchart": {"nodeSpacing": 20, "rankSpacing": 30, "padding": 6}, "themeVariables": {"fontSize": "13px"}}}%%
flowchart TB
    B["beeline / JDBC（CLI 已弃用）"]
    H["HiveServer2 (HS2)<br/>Thrift 10000 / HTTP 10001 / WebUI 10002"]
    M["Metastore (HMS)<br/>可独立部署、无状态、可多实例<br/>4.2 起提供 Iceberg REST Catalog API"]
    D["MySQL/PG/Oracle/MSSQL<br/>（Derby 仅测试用）"]
    B -->|"Thrift"| H
    H -->|"Thrift 9083"| M
    M -->|"JDBC"| D
```

执行引擎：Tez on YARN（MR 已弃用、Spark 已在 4.0 移除）

| 端口 | 服务 | 关键参数 |
|---|---|---|
| 9083 | Metastore Thrift | `metastore.thrift.port`（Hive 2 时代名 `hive.metastore.uris` 指向它） |
| 10000 | HS2 Thrift(binary) | `hive.server2.thrift.port` |
| 10001 | HS2 HTTP | `hive.server2.thrift.http.port`（path 默认 `cliservice`） |
| 10002 | HS2 Web UI | 默认绑定 **127.0.0.1**，`hive.server2.webui.host` / `.port` / `.max.threads` |

**Hive 4.0 的重大变化（直接影响运维）**
- **弃用 Hive on MapReduce，移除 Hive on Spark** → 引擎只有 Tez（Spark 引擎用户必须迁移）
- **弃用 Hive CLI** → 统一用 Beeline
- HS2 新增：SAML 2.0 / JWT 认证、Kerberos 与 LDAP **并行**支持、**优雅关闭**、Web UI 可直接看 operation log
- HMS 新增：API 性能优化、**动态 leader 选举**、外部数据源支持、**Thrift over HTTP** + JWT 认证、metadata summary、**ZooKeeper 服务发现**
- ACID 新增：TXN_ID 用序列生成、只读事务优化、**zero-wait readers**、乐观+悲观并发控制、**lockless reads**
- 支持 **aarch64 (ARM)** 架构

---

## 3. 部署路径（三条，按需选）

### 3.1 Docker（最快，测试/POC 首选）

官方镜像 `apache/hive`，通过 `SERVICE_NAME` 环境变量决定角色：

```bash
docker pull apache/hive:4.0.0        # 文档示例标签；生产建议用 4.2.1
export HIVE_VERSION=4.0.0

# HS2 + 嵌入式 Metastore（最轻量）
docker run -d -p 10000:10000 -p 10002:10002 \
  --env SERVICE_NAME=hiveserver2 --name hive4 apache/hive:${HIVE_VERSION}

# 独立 Metastore（Derby 后端，9083）
docker run -d -p 9083:9083 --env SERVICE_NAME=metastore \
  --name metastore-standalone apache/hive:4.0.0

# HS2 指向远程 Metastore + 持久化 warehouse
docker run -d -p 10000:10000 -p 10002:10002 \
  --env SERVICE_NAME=hiveserver2 \
  --env SERVICE_OPTS="-Dhive.metastore.uris=thrift://metastore:9083" \
  --mount source=warehouse,target=/opt/hive/data/warehouse \
  --env IS_RESUME="true" --name hiveserver2 apache/hive:4.0.0

# Postgres 后端的 Metastore（需挂驱动 jar）
docker run -d -p 9083:9083 --env SERVICE_NAME=metastore --env DB_DRIVER=postgres \
  --env SERVICE_OPTS="-Djavax.jdo.option.ConnectionDriverName=org.postgresql.Driver ..." \
  --mount source=warehouse,target=/opt/hive/data/warehouse \
  --mount type=bind,source=<postgres-jar-path>,target=/opt/hive/lib/postgres.jar \
  --name metastore-standalone apache/hive:4.0.0

# 验证
docker exec -it hiveserver2 beeline -u 'jdbc:hive2://hiveserver2:10000/'
```

要点：
- 后端选择：默认 Derby（轻量、单客户端）；`DB_DRIVER=postgres` 切 Postgres 并用 `SERVICE_OPTS` 传 JDBC 四件套。官方 Docker 页**未提 MySQL 示例**（但 Metastore 支持 MySQL，见本篇 4.2 节）。
- 自定义 `hdfs-site.xml` / `yarn-site.xml` 通过 `HIVE_CUSTOM_CONF_DIR` 挂载。
- docker-compose 方式会起 HS2 + Metastore + Postgres 三服务，用 `hive_db` 和 `warehouse` 两个 volume 持久化。

### 3.2 Tarball 手工部署（生产主流）

```bash
# 1) 解压安装
tar -xzvf apache-hive-4.2.1-bin.tar.gz
cd apache-hive-4.2.1-bin
export HIVE_HOME=$(pwd)
export PATH=$HIVE_HOME/bin:$PATH
# 生产建议再加：export HIVE_CONF_DIR=$HIVE_HOME/conf

# 2) HDFS 目录准备（前提：hadoop 在 PATH 中或已设 HADOOP_HOME）
$HADOOP_HOME/bin/hadoop fs -mkdir     /tmp
$HADOOP_HOME/bin/hadoop fs -mkdir     /user/hive/warehouse
$HADOOP_HOME/bin/hadoop fs -chmod g+w /tmp
$HADOOP_HOME/bin/hadoop fs -chmod g+w /user/hive/warehouse

# 3) 准备 Metastore 后端库（MySQL/PostgreSQL 等），放 JDBC 驱动到 $HIVE_HOME/lib

# 4) 初始化 schema（Hive 2.1 起必须显式执行）
$HIVE_HOME/bin/schematool -dbType mysql -initSchema

# 5) 启动
$HIVE_HOME/bin/hive --service metastore     # 或独立 metastore 包的 start-metastore
$HIVE_HOME/bin/hiveserver2                  # 等价：bin/hive --service hiveserver2

# 6) 验证
$HIVE_HOME/bin/beeline -u jdbc:hive2://localhost:10000
```

HCatalog / WebHCat（如需）：
```bash
$HIVE_HOME/hcatalog/sbin/hcat_server.sh
$HIVE_HOME/hcatalog/sbin/webhcat_server.sh
```

### 3.3 源码构建

```bash
git clone https://git-wip-us.apache.org/repos/asf/hive.git
cd hive
mvn clean package -Pdist -DskipTests -Dmaven.javadoc.skip=true
# 产物：packaging/target/apache-hive-<version>-bin/apache-hive-<version>-bin
```
（`admin/manual-installation/` 页记录的历史构建依赖：Java 8、Maven 3.6.3、Protobuf 2.5、Hadoop 3.3.6、Tez —— 同样属于过期基线，4.2.x 需按 JDK 21 重新确认。）

### 3.4 Iceberg REST Catalog 集成（4.2 新能力，2025-10-31 文档）

Hive 4.2 可作为 **Iceberg REST Catalog 的客户端**接入外部 Catalog 服务，两套官方 quickstart：

| 方案 | Catalog 端 | 认证 | 端口 |
|---|---|---|---|
| Hive + Gravitino + Keycloak | Gravitino Iceberg REST Server（不自带 OAuth2） | 外部 Keycloak 提供 OAuth2，realm `hive`，client `iceberg-client`，audience `hive-iceberg`；Gravitino 侧 `gravitino.authenticators = oauth` + `JwksTokenValidator` | Gravitino 9001（`/iceberg`）、Keycloak 8080 |
| Hive + Polaris | Polaris 同时提供 REST API 与 OAuth2 | Polaris 自身即 OAuth2 provider，bootstrap 凭证 `POLARIS,iceberg-client,iceberg-client-secret` | Polaris 8181（`/api/catalog`） |

`hive-site.xml` 关键配置（两套通用骨架）：
```xml
metastore.catalog.default            = ice01
metastore.client.impl                = org.apache.iceberg.hive.client.HiveRESTCatalogClient
iceberg.catalog.ice01.uri            = http://gravitino:9001/iceberg   <!-- 或 http://polaris:8181/api/catalog -->
iceberg.catalog.ice01.type           = rest
iceberg.catalog.ice01.rest.auth.type = oauth2
iceberg.catalog.ice01.oauth2-server-uri = <token endpoint>
iceberg.catalog.ice01.credential     = iceberg-client:iceberg-client-secret
iceberg.catalog.ice01.scope          = PRINCIPAL_ROLE:ALL              <!-- 仅 Polaris -->
hive.metastore.warehouse.dir         = file:///warehouse               <!-- 仅 Polaris -->
```
运行方式：
```bash
export HIVE_VERSION=4.2.0
docker-compose up -d
"${HIVE_HOME}/bin/beeline" -u "jdbc:hive2://localhost:10001/default" -n hive -p hive
docker-compose down -v
```
运维注意：所有容器在自定义桥接网络 `hive-net` 内按容器名互访；compose 里 HS2 容器内 10000 **映射到宿主机 10001**（与单机 HS2 HTTP 端口撞号，排查连接问题时别搞混）；Polaris 方案的 `polaris-init` 容器需**持续同步 `/warehouse` 权限**，因为 Polaris 与 Hive 以不同用户运行。
另外 HMS 自身也能**对外提供** Iceberg REST Catalog API（2025-11-14 文档，含端口配置与四种认证方式），即 HMS 既是客户端也可是服务端。

---

## 4. 配置文件体系

### 4.1 文件与优先级

| 文件 | 作用 |
|---|---|
| `hive-site.xml` | 全局配置（放 `$HIVE_CONF_DIR` 或安装目录 `conf/`） |
| `hivemetastore-site.xml` | 仅 Metastore 生效 |
| `hiveserver2-site.xml` | 仅 HS2 生效 |
| `metastore-site.xml` | **独立 Metastore 发行包**用（`$METASTORE_HOME/conf`）；向后兼容时它也会读 `hive-site.xml` |
| `hive-default.xml.template` | **Hive 根本不会读取**（自 0.9.0 起），真实默认值只存在于 `HiveConf.java`；0.14 起该模板由 `HiveConf.java` 生成，可作为查参数的可靠参考 |

官方明确的加载顺序（后者覆盖前者）：
```
hive-site.xml → hivemetastore-site.xml → hiveserver2-site.xml → --hiveconf 命令行参数
```
加载行为：HMS 读 `hive-site.xml` + `hivemetastore-site.xml`；HS2 读 `hive-site.xml` + `hiveserver2-site.xml`（若 HS2 内嵌 metastore，`hivemetastore-site.xml` 也会被读）。

设置方式优先级（官方 "order of preference"）：
1. `set hive.exec.scratchdir=/tmp/mydir;` — 会话级，对后续语句生效
2. `bin/hive --hiveconf hive.exec.scratchdir=/tmp/mydir` — 整个会话
3. `hive-site.xml` — 全局
4. 服务专用文件

其他：`HIVE_OPTS` 环境变量传参；变量替换由 `hive.variable.substitute`（默认 true）控制，最大替换深度 `hive.variable.substitute.depth`（默认 40）。

### 4.2 Metastore 后端数据库支持矩阵

| RDBMS | 最低版本 | 驱动类 |
|---|---|---|
| MySQL | 5.6.17 | `com.mysql.jdbc.Driver` |
| MariaDB | 5.5 | `org.mariadb.jdbc.Driver` |
| PostgreSQL | 9.1.13 | `org.postgresql.Driver` |
| Oracle | 11g | `oracle.jdbc.OracleDriver` |
| MS SQL Server | 2008 R2 | `com.microsoft.sqlserver.jdbc.SQLServerDriver` |
| Apache Derby | 内嵌默认 | **仅供简单测试，只支持单客户端** |
| TiDB | — | 官方有专页《Using TiDB as the Hive Metastore database》 |

**JDBC 连接四件套**（放 `hive-site.xml` 或 `metastore-site.xml`）：
```
javax.jdo.option.ConnectionURL        = jdbc:mysql://<HOST>:<PORT>/<SCHEMA>
javax.jdo.option.ConnectionDriverName = com.mysql.jdbc.Driver
javax.jdo.option.ConnectionUserName
javax.jdo.option.ConnectionPassword   # 支持 Hadoop CredentialProvider，见下
```

**两个后端专属坑（官方专页）**：
- **MariaDB**：使用 `mysql-connector-java` 8.0.12 及以后的默认驱动会导致 **Metastore 无法启动**（`KEYWORDS` 表差异），需按《Setting up Metastore backed by MariaDB》处理。
- **PostgreSQL**：需设 `metastore.try.direct.sql.ddl = false`。

**密码不明文落盘**（Hive 0.14+，官方推荐）：用 Hadoop CredentialProvider
```
hadoop.security.credential.provider.path = jceks://hdfs/user/hive/credstore.jceks
# 把 javax.jdo.option.ConnectionPassword 写进 JCEKS 后，从配置文件中删除明文
```

**客户端/服务端必须一致的共享参数**（官方建议放 `hive-site.xml` 保持两侧一致）：
```
hive.metastore.sasl.enabled
hive.metastore.kerberos.principal
hive.metastore.execute.setugi
hive.metastore.thrift.framed.transport.enabled
```

### 4.3 Metastore 关键运维参数

| 参数（Hive 3+ 名） | Hive 2 旧名 | 默认值 | 说明 |
|---|---|---|---|
| `metastore.thrift.port` | — | 9083 | Thrift 端口 |
| `metastore.thrift.uris` | `hive.metastore.uris` | 未设=嵌入式 | 客户端连接串 `thrift://<HOST>:<PORT>[,...]` |
| `metastore.warehouse.dir` | `hive.metastore.warehouse.dir` | — | 默认表位置 |
| `metastore.schema.verification` | `hive.metastore.schema.verification` | **true** | 严格校验 schema 版本，不允许隐式改 schema |
| `datanucleus.schema.autoCreateAll` | 同名 | **false** | 生产**不要**开自动建 schema |
| `metastore.hmshandler.retry.attempts` | `hive.hmshandler.retry.attempts` | 10 | DB 连接错误重试次数 |
| `metastore.hmshandler.retry.interval` | 同名 | 2 sec | 重试间隔 |
| `metastore.rawstore.impl` | — | `ObjectStore` | 设 `...cache.CachedStore` 启用内存缓存 |
| `metastore.stats.autogather` | `hive.stats.autogather` | true | insert 时自动收集统计信息 |
| `metastore.log4j.file` | `hive.log4j.file` | 无 | Log4j 配置路径 |
| `metastore.thrift.uri.selection` | — | — | 多实例时 `RANDOM` / `SEQUENTIAL` 选择策略 |
| `metastore.task.threads.always` | — | — | 独立部署必配，见下 |
| `metastore.expression.proxy` | — | — | 独立部署必配，见下 |
| `metastore.try.direct.sql.ddl` | — | — | PostgreSQL 设 false |

**独立 Metastore（standalone，3.0 起可脱离 Hive 单独发行）必须显式设置：**
```
metastore.task.threads.always = ...EventCleanerTask,...MaterializationsCacheCleanerTask
metastore.expression.proxy    = ...DefaultPartitionExpressionProxy
```
启动用 `start-metastore` 工具；**官方明确：没有 stop-metastore 脚本**，停服只能找 pid 后 kill。
HA：**Metastore 服务是无状态的**，官方支持起多实例做高可用，客户端配多个 `thrift://` URI + `metastore.thrift.uri.selection=RANDOM|SEQUENTIAL` 实现故障转移。4.0 还加了 **ZooKeeper 服务发现**和**动态 leader 选举**。

### 4.4 HiveServer2 关键运维参数

**传输模式（二选一）**

| 参数 | TCP(binary) | HTTP |
|---|---|---|
| `hive.server2.transport.mode` | `binary`（默认） | `http` |
| 端口 | `hive.server2.thrift.port` = 10000 | `hive.server2.thrift.http.port` = 10001 |
| 绑定 | `hive.server2.thrift.bind.host`（可用环境变量 `HIVE_SERVER2_THRIFT_BIND_HOST` / `_PORT` 覆盖） | 同左 |
| 线程 | min 5 / max 500 (`hive.server2.thrift.min|max.worker.threads`) | min 5 / max 500 (`...http.min|max.worker.threads`) |
| 路径 | — | `hive.server2.thrift.http.path` = `cliservice` |

线程模型注意（官方原文）：TCP 模式用 `TThreadPoolServer`，**每个 TCP 连接分配一个 worker 线程，连接空闲线程也不释放**，高并发场景有性能隐患；HTTP 模式走 Jetty。官方提到未来可能切换到 `TThreadedSelectorServer`。→ 长连接客户端多的环境优先考虑 HTTP 模式或控制连接数。

**认证矩阵**（`hive.server2.authentication`，默认 **NONE**）

| 模式 | 关键参数 | 备注 |
|---|---|---|
| NONE | — | plain SASL |
| NOSASL | — | 明文，仅内网测试 |
| KERBEROS | `hive.server2.authentication.kerberos.principal` / `.keytab` | 生产标配 |
| LDAP | `hive.server2.authentication.ldap.url`（如 `ldap://hostname.com:389`）、`.baseDN`（AD 可选）、`.Domain`（0.12+） | 另有专页支持**用户/组过滤**限制可连接用户（1.3.0+，自定义 LDAP 查询） |
| PAM | `hive.server2.authentication.pam.services`（逗号分隔，`/etc/pam.d` 下需有同名文件），需 `libjpam.so` 进 `LD_LIBRARY_PATH` | ⚠️ 官方警告：**密码过期可能触发 segfault 使 HS2 崩溃**，建议改用 LDAP/KERBEROS |
| CUSTOM | `hive.server2.custom.authentication.class`，需实现 `org.apache.hive.service.auth.PasswdAuthenticationProvider` | |
| SAML 2.0 / JWT | 4.0 新增（见设计文档 `support-saml-2-0-authentication-mode`） | 4.0 起 Kerberos 与 LDAP 可**并行**；4.2.1 修了 SAML bearer-token 漏洞 |
| OAuth 2 | 官方专页《Setting Up OAuth 2》（2025-09-30）：保护资源 + 提取认证用户名，支持 Iceberg REST Catalog API，附 Keycloak 集成示例 | |

**其他安全参数**
- SASL QOP：`hive.server2.thrift.sasl.qop` ∈ `auth` / `auth-int` / `auth-conf`（0.12+，**仅 Kerberos 下有效**）
- HTTP Cookie 认证：`hive.server2.thrift.http.cookie.*` 系列
- SSL：`hive.server2.use.SSL` + `hive.server2.keystore.path` / `.password`；黑名单 `hive.ssl.protocol.blacklist`
  - ⚠️ binary + KERBEROS 下 SSL 在 Hive 2.0 前不生效，需设 `qop=auth-conf`（HIVE-14019）
  - ⚠️ 官方特别提到 **`hiveserver2-site.xml` 不被 `hive-site.xml` 覆盖**这类配置读取问题，改 SSL 协议黑名单时注意
  - Beeline SSL URL：`jdbc:hive2://<host>:<port>/<db>;ssl=true;sslTrustStore=<path>;trustStorePassword=<pwd>`
- Impersonation：`hive.server2.enable.doAs`（默认 **true**，以提交用户身份执行；设 false 则全部以 HS2 进程用户运行）
- 非安全模式防内存泄漏（HIVE-4501）：`fs.hdfs.impl.disable.cache` / `fs.file.impl.disable.cache`，默认 false，**官方建议设 true**
- 作业凭据：`hive.server2.job.credential.provider.path`（如 `jceks://hdfs/user/hive/secret/jobcreds.jceks`），环境变量 `HIVE_JOB_CREDSTORE_PASSWORD`，未设时回退 `HADOOP_CREDSTORE_PASSWORD`

**Web UI**：默认 `127.0.0.1:10002`（Hive 2.0+），提供配置、日志、指标、活跃会话；"Metrics Dump" 页看指标，"Local logs" 页看日志；4.0 起可直接看 operation log。**默认只绑本地，远程访问必须改 `hive.server2.webui.host`（改完记得配访问控制，Web UI 本身无认证）**。

**日志与临时目录**
- 操作日志：`hive.server2.logging.operation.enabled`、`.log.location`、`.level`（1.2+；0.14–1.1 叫 `.verbose`）
- 全局初始化脚本：`hive.server2.global.init.file.location`（可指文件或含 `.hiverc` 的目录）
- Scratch 目录：`hive.exec.scratchdir`、`hive.scratch.dir.permission`、`hive.scratchdir.lock`、`hive.start.cleanup.scratchdir`
- 清理工具：`hive --service cleardanglingscratchdir [-r dry-run] [-v] [-s scratchdir]`，靠 HDFS 上的 `$scratchdir/inuse.lck` 判断是否在用；NameNode 回收死进程锁的租约**最长约 10 分钟**
- 服务端日志默认 `/tmp/<user.name>/hive.log`；0.13.0 起默认 INFO；2.1.0 起默认 **Log4j2 异步 logger**，`hive.async.log.enabled=false` 可关

**客户端连接**
```bash
bin/beeline -u jdbc:hive2://$HS2_HOST:$HS2_PORT      # 默认 localhost:10000
bin/beeline -u jdbc:hive2://                          # HS2 同进程内测试
```
Python 可用 `pyhs2`，Ruby 可用 `rbhive`（官方文档所列）。**HS2 没有官方 ODBC 驱动**（HiveServer1 才有，需自行编译）。

**会话/操作模型（排障时有用）**：HS2 是"单进程复合服务"（Thrift + Jetty）。客户端连接 → `OpenSession` 拿 `SessionHandle` → `ExecuteStatement` 传句柄与 SQL → 服务端**异步编译执行**并立即返回 `OperationHandle` → 客户端轮询状态。服务端由 `SessionManager` / `OperationManager` 管理，会话实例类 `HiveSessionImpl`，认证统一走 `HiveAuthFactory`（HTTP 与 TCP 共用）。

---

## 5. Schema 管理：schematool（升级/初始化的核心工具）

用途（官方原文）："Schema tool helps to initialise and upgrade metastore database and hive sys schema."，离线执行，读 Hive 配置里的 JDBC 信息，找出对应 SQL 脚本在后端库上执行。

| 命令 | 作用 |
|---|---|
| `-initSchema` | 初始化 schema（当前会初始化到 4.2.0） |
| `-initSchemaTo <ver>` | 初始化到指定版本 |
| `-initOrUpgradeSchema` | 初始化或升级到最新 |
| `-upgradeSchema` | 升级 schema |
| `-upgradeSchemaFrom <ver>` | 从指定版本升级（按序跑中间脚本） |
| `-info` | 显示 Hive 版本与 metastore schema 版本 |
| `-validate` | 校验数据库 |
| `-dryRun` | **只列出将执行的 SQL 脚本，不执行**（升级前必做） |
| `-verbose` | 只打印 SQL 语句 |
| 连接参数 | `-dbType`（必填）、`-metaDbType`、`-url`、`-driver`、`-userName`、`-passWord`、`-dbOpts` |
| Catalog/对象操作 | `-createCatalog`、`-alterCatalog`、`-mergeCatalog`、`-moveDatabase`、`-moveTable`、`-dropAllDatabases`（配 `-yes`）、`-createUser`、`-createLogsTable` |

`-dbType` 取值：**`derby | mysql | postgres | oracle | mssql | hive`**（`hive` 仅用于 hive sys schema，此时必须同时给 `-metaDbType`）。

典型用法：
```bash
schematool -dbType derby -initSchema                       # 初始化到 4.2.0
schematool -dbType derby -info                             # 查版本
schematool -dbType mysql -upgradeSchemaFrom 3.1.0 -dryRun  # 先看会跑哪些脚本
schematool -dbType mysql -upgradeSchemaFrom 3.1.0          # 真正升级
# 脚本按序执行：upgrade-3.1.0-to-3.2.0 → upgrade-3.2.0-to-4.0.0-alpha-1 → … → upgrade-4.1.0-to-4.2.0
schematool -dbType hive -initSchema -metaDbType derby      # hive sys schema
schematool -moveDatabase db1 -fromCatalog hive -toCatalog spark
```

**版本校验机制**：Hive 把 schema 版本记录在 metastore 库里，`metastore.schema.verification` 默认 **true** → 严格模式下不会隐式改 schema；用旧 schema 跑查询会直接失败，日志报 `Version information not found in metastore.`。设为 false 后 metastore 会隐式写入匹配版本号（生产不建议）。

**两条硬规则**：
1. 必须**先初始化 metastore schema，再初始化 hive sys schema**；顺序颠倒会因库中已存在对象而失败。
2. 升级前先 `-dryRun` 看清脚本序列，并**备份元数据库**（官方页面未强调备份，这是通用运维实践）。

配套工具 **Hive MetaTool**：批量更新 Metastore 里的 location 字段（典型场景：**HDFS NameNode HA 切换后批量改路径**）、执行 JDOQL 调试。

---
