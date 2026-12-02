---
title: "03 · 配置与安全加固"
date: 2026-12-02T12:00:00+08:00
draft: false
description: "配置文件体系、生产必配设置清单、Secure Settings 与 keystore、安全体系概览、TLS、IP 过滤、认证授权与 API Key、审计日志、FIPS 合规、上线前安全检查清单。"
tags: ["Elasticsearch", "安全", "配置"]
series: "Elasticsearch 9.5.7 运维"
---

> 整理自 Elastic 官方文档 elastic/docs-content + elastic/elasticsearch 仓库原文（220+ 篇），整理日期 2026-12-02，版本基线 Elasticsearch 9.5.7（2026-11-23）。
>
> **本系列（Elasticsearch 9.5.7 运维）**：[01 架构与容量规划](/posts/es-01-arch-capacity/) · [02 系统准备与安装部署](/posts/es-02-install/) · [03 配置与安全加固](/posts/es-03-config-security/) · [04 集群日常运维](/posts/es-04-daily-ops/) · [05 数据生命周期与备份恢复](/posts/es-05-lifecycle-backup/) · [06 升级与监控](/posts/es-06-upgrade-monitor/) · [07 性能调优与故障排查](/posts/es-07-perf-troubleshoot/) · [08 命令与 API 速查](/posts/es-08-cli-api/)


> 来源:`deploy-manage/deploy/self-managed/configure-elasticsearch.md`、`important-settings-configuration.md`、`deploy-manage/security/*`、`deploy-manage/monitor/stack-audit-logging/*`

---

## 1. 配置文件体系

ES 只有三个配置文件:

| 文件 | 用途 |
|---|---|
| `elasticsearch.yml` | ES 主配置 |
| `jvm.options` | JVM 设置(另有 `jvm.options.d/*.options` 追加) |
| `log4j2.properties` | 日志配置 |

**位置随安装方式而变**:

| 安装方式 | 配置目录 | 修改方式 |
|---|---|---|
| 归档(`.tar.gz`/`.zip`) | `$ES_HOME/config` | `ES_PATH_CONF=/path/to/my/config ./bin/elasticsearch`(可 export 或写进 shell profile) |
| 包(DEB/RPM) | `/etc/elasticsearch` | ⚠️ **在 shell 里 export `ES_PATH_CONF` 不够**,必须改包的环境变量文件中的 `ES_PATH_CONF=/etc/elasticsearch` 条目:<br>Debian → `/etc/default/elasticsearch`<br>RPM → `/etc/sysconfig/elasticsearch` |

### 1.1 什么该写进配置文件

配置文件应只包含:

- **节点专属**设置(如 `node.name`、各种 path)
- 节点**加入集群所必需**的设置(如 `cluster.name`、`network.host`)

> ES 出厂默认值已经很好用,需要的配置极少。**大多数设置可以在运行中的集群上用 Cluster update settings API 修改。**

### 1.2 YAML 格式

两种等价写法:

```yaml
# 嵌套
path:
    data: /var/lib/elasticsearch
    logs: /var/log/elasticsearch
```

```yaml
# 扁平
path.data: /var/lib/elasticsearch
path.logs: /var/log/elasticsearch
```

非标量值可以用序列或数组:

```yaml
discovery.seed_hosts:
   - 192.168.1.10:9300
   - 192.168.1.11
   - seeds.mydomain.com
```

```yaml
discovery.seed_hosts: ["192.168.1.10:9300", "192.168.1.11", "seeds.mydomain.com"]
```

### 1.3 环境变量替换

`${...}` 记法引用的环境变量会在加载时被替换:

```yaml
node.name:    ${HOSTNAME}
network.host: ${ES_NETWORK_HOST}
```

规则:

- 环境变量值必须是**简单字符串**。需要列表时用**逗号分隔的字符串**,ES 会自行拆分:`export HOSTNAME="host1,host2"`
- 默认情况下,配置中引用的环境变量在启动时**不存在就会导致校验失败**
- 用 `${MY_ENV_VAR:defaultValue}` 语法提供默认值可改变这一行为

### 1.4 动态设置 vs 静态设置

| 类型 | 能否运行时改 | 配置方式 |
|---|---|---|
| **动态(dynamic)** | ✅ | Cluster update settings API;也可在未启动/已关闭的节点上用 `elasticsearch.yml` |
| **静态(static)** | ❌ | 只能在未启动或已关闭的节点上用 `elasticsearch.yml`,且**必须在集群中每个相关节点上都设置** |

动态设置通过 API 更新时分两种作用域:

- **persistent**:跨集群重启保持
- **transient**:集群重启后重置

两者都可以通过 API 赋 `null` 来重置。

**优先级(高 → 低)**:

```
1. transient 设置
2. persistent 设置
3. elasticsearch.yml 设置
4. 默认值
```

> ⚠️ **官方已不再推荐使用 transient 集群设置,应改用 persistent**。原因:集群变得不稳定时 transient 设置可能被意外清除,导致集群配置变成非预期状态。
>
> ✅ **自建集群的正确姿势**:动态集群设置一律走 **Cluster update settings API**(不需要重启,且保证所有节点上的值一致);`elasticsearch.yml` **只用于静态集群设置和节点设置**。

---

## 2. 生产必配设置清单

### 2.1 路径设置

```yaml
path:
  data: /var/data/elasticsearch
  logs: /var/log/elasticsearch
```

Windows 用转义反斜杠的 DOS 路径。

- 归档安装的 data/logs 默认是 `$ES_HOME` 的子目录,而 **`$ES_HOME` 内的文件在升级时有被删除的风险** → 生产**强烈建议**显式设到 `$ES_HOME` 之外
- Docker / DEB / RPM 安装默认就写在 `$ES_HOME` 之外
- `path.repo` 用于注册共享文件系统快照仓库位置

**⛔ 数据目录三条禁令**(官方明确):

1. **不要修改数据目录内的任何东西,也不要运行可能干扰其内容的进程**。若 ES 之外的东西改了数据目录内容,ES 可能报错损坏/数据不一致,也可能"看起来正常"但已静默丢失部分数据。
2. **不要对数据目录做文件系统级备份** —— **没有任何受支持的恢复方式**。要备份只能用 snapshot and restore。
3. **不要在数据目录上跑病毒扫描**。杀毒软件会妨碍 ES 正常工作甚至修改数据目录内容。数据目录内**没有可执行文件**,扫描只会产生误报。

> 官方原文:**"拍摄快照是备份集群唯一可靠且受支持的方式。"** 通过复制节点数据目录来备份集群是行不通的:恢复时可能报损坏/文件缺失/数据不一致,也可能看似成功实则已静默丢数据。

### 2.2 `cluster.name`

节点**只有与其他所有节点 `cluster.name` 一致才能加入集群**。默认值是 `elasticsearch`,**必须改成能描述集群用途的名字**。

```yaml
cluster.name: prod-es
```

### 2.3 `node.name`

```yaml
node.name: prod-data-2
```

默认取主机名。建议命名含**角色 + 序号**,便于运维定位。

> ⚠️ `cluster.initial_master_nodes` 中引用的名字必须与 `node.name` **完全一致**:用 FQDN 就全用 FQDN,用裸主机名就全省略后缀。

### 2.4 `network.host`

```yaml
network.host: 172.16.10.11     # 或 0.0.0.0 / 网卡名 / 特殊值
```

> ⚠️ **给 `network.host` 赋值本身就意味着从开发模式切到生产模式** —— ES 会把一批系统启动检查从警告升级为异常,检查失败则节点拒绝启动。详见 [02-系统准备与安装部署 §4](02-系统准备与安装部署.md)。

### 2.5 发现与集群形成

```yaml
discovery.seed_hosts:
   - 192.168.1.10:9300     # 端口可省,默认 9300,可覆盖
   - 192.168.1.11          # 域名解析出多个 IP 时,会尝试所有解析地址
   - seeds.mydomain.com
   - [0:0:0:0:0:ffff:c0a8:10c]:9301    # IPv6 必须用方括号

cluster.initial_master_nodes:      # 仅首次引导;集群形成后必须移除
   - master-node-a
   - master-node-b
   - master-node-c
```

- `discovery.seed_hosts` 是**静态**设置,列出所有 master-eligible 且大概率存活可达的节点
- 开箱即用状态下(无任何网络配置),ES 绑定回环地址并扫描本机 `9300`–`9305` 端口寻找同主机节点 —— 这只适合开发
- 地址可以是 IP,也可以是**通过 DNS 解析出一个或多个 IP 的主机名**

### 2.6 堆大小

```yaml
# 默认:ES 根据节点角色 + 总内存自动设置堆大小
# 官方推荐:大多数生产环境保持默认
```

**需要覆盖时**的规则:

- `Xms` 与 `Xmx` **必须相等**(否则 bootstrap check 失败)
- **不超过每个节点可用内存的 50%**。ES 除堆外还需要内存:网络通信的堆外缓冲区、依赖 OS 文件系统缓存访问文件、JVM 自身开销。**ES 实际占用超过 `Xmx` 是正常的**
- 同主机/同容器跑多个 ES 节点时,**所有节点堆总和不超过可用内存的 50%**
- **不超过压缩指针(compressed oops)阈值**:大多数系统 **26GB 是安全值**,某些系统可到 30GB

验证是否在阈值内:

```txt
# ES 日志中查找
heap size [1.9gb], compressed ordinary object pointers [true]
```

```console
GET _nodes/_all/jvm     # 看 jvm.using_compressed_ordinary_object_pointers
```

**配置方式** —— 在 `jvm.options.d/` 下建扩展名为 `.options` 的自定义文件:

```txt
-Xms2g
-Xmx2g
```

测试环境也可用 `ES_JAVA_OPTS` 环境变量。Windows 服务方式运行则通过服务管理器修改。

> 权衡:堆越大 → ES 内部缓存可用内存越多,但留给 OS 文件系统缓存的越少,且 **GC 暂停更长**。50% 只是安全上界,**更小的堆往往性能更好**。

### 2.7 JVM heap dump 路径

默认:OOM 异常时 dump 堆到**默认数据目录**(RPM/DEB 为 `/var/lib/elasticsearch`;归档/Windows 为安装根目录下的 `data`)。

路径不合适时改 `jvm.options` 中的 `-XX:HeapDumpPath=...`:

- 指定**目录** → JVM 按运行实例的 PID 生成文件名
- 指定**固定文件名** → ⚠️ 该文件在需要 dump 时**必须不存在**,否则 dump 失败

### 2.8 GC 日志

默认**已启用**,配置在 `jvm.options` 中,输出到与 ES 日志相同的默认位置。默认**每 64MB 轮转,最多占用 2GB 磁盘**。

用 [JEP 158 统一 JVM 日志](https://openjdk.java.net/jeps/158)的命令行选项重配。

> ⚠️ 除非直接改默认的 `jvm.options` 文件,否则 ES 的默认配置会**叠加**在你自己的设置之上。要禁用默认配置,先提供 `-Xlog:disable`,再给出自己的选项。`-Xlog:disable` 会禁用**所有** JVM 日志,所以务必检查可用选项并启用你需要的一切。

示例 —— 把 GC 日志改到 `/opt/my-app/gc.log`,创建 `$ES_HOME/config/jvm.options.d/gc.options`:

```sh
# 关闭之前所有日志配置
-Xlog:disable

# JEP 158 的默认设置,但用 utctime 替代 uptime 以匹配下一行
-Xlog:all=warning:stderr:utctime,level,tags

# 启用 GC 日志到自定义位置,带多种选项
-Xlog:gc*,gc+age=trace,safepoint:file=/opt/my-app/gc.log:utctime,level,pid,tags:filecount=32,filesize=64m
```

Docker 容器把 GC debug 日志送到 stderr(交给容器编排器处理):

```sh
MY_OPTS="-Xlog:disable -Xlog:all=warning:stderr:utctime,level,tags -Xlog:gc=debug:stderr:utctime"
docker run -e ES_JAVA_OPTS="$MY_OPTS" # etc
```

### 2.9 临时目录

默认 ES 使用启动脚本在系统临时目录**正下方**创建的私有临时目录。

> ⚠️ 某些 Linux 发行版的系统工具会清理 `/tmp` 中长期未访问的文件/目录。若某个需要临时目录的功能长时间未使用,**私有临时目录可能在 ES 运行期间被删掉**,后续再用到该功能就会出问题。

- **`.deb`/`.rpm` + systemd**:ES 使用的私有临时目录**已被排除在周期清理之外**,无需处理
- **`.tar.gz` 长期运行(Linux/macOS)**:建议创建一个**不在清理路径下**的专用临时目录,权限设为**仅 ES 运行用户可访问**,然后启动前设 `$ES_TMPDIR` 指向它

另见 [02 §3.5](02-系统准备与安装部署.md) 的 `noexec` 问题。

### 2.10 JVM 致命错误日志

默认写到**默认日志目录**(RPM/DEB 为 `/var/log/elasticsearch`)。这是 JVM 遇到致命错误(如段错误)时产生的日志。路径不合适时改 `jvm.options` 中的 `-XX:ErrorFile=...`。

### 2.11 DNS 缓存

ES 在启用了安全管理器的情况下运行。JVM 在安全管理器下的默认行为是:**正向主机名解析无限期缓存,负向解析缓存 10 秒**。

ES **覆盖**了这个行为:

| 设置 | ES 默认值 |
|---|---|
| `es.networkaddress.cache.ttl`(正向) | **60 秒** |
| `es.networkaddress.cache.negative.ttl`(负向) | **10 秒** |

这套默认值适用于大多数环境,包括 DNS 解析随时间变化的环境。需要调整时编辑 JVM options 中的这两个值。

> ⚠️ Java 安全策略中的 `networkaddress.cache.ttl` 和 `networkaddress.cache.negative.ttl` 会被 ES **忽略**,除非你先移除 `es.` 前缀的那两个设置。

---

## 3. 安全设置(Secure Settings)与 keystore

### 3.1 各部署类型的 keystore 配置方式

| 部署类型 | ES keystore | Kibana keystore |
|---|---|---|
| Serverless | 不可用 | 不可用 |
| ECH | Cloud UI | 不可用 |
| ECE | Cloud UI 或 API | 不可用 |
| ECK | Kubernetes secrets | Kubernetes secrets |
| **Self-managed** | 手工用 `elasticsearch-keystore` | 手工用 `kibana-keystore` |

### 3.2 ES keystore 的四条硬性规则

1. **只接受特定设置** —— keystore 只接受配置参考中标记为 *secure* 的设置。往里加不支持的设置会导致 `reload_secure_settings` API 校验失败,**甚至可能阻止 ES 启动**。
2. **secure 设置是强制走 keystore 的** —— 标记为 secure 的设置**必须**加入 keystore,**不能**放在 `elasticsearch.yml` 里,也**不能**用环境变量设置。(Kibana keystore 不同,它支持所有设置)
3. **变更需要重启** —— 大多数 secure 设置只在重启节点后生效。但部分标记为 *reloadable* 的设置可通过 `reload_secure_settings` API 免重启更新。
4. **keystore 是按节点的** —— 集群中**每个节点有自己的 keystore 文件**。secure 设置必须在**每个节点上分别指定**,且除文档特别说明外(如集群状态加密密码可各节点不同),**跨集群保持相同值**。编排型部署(ECH/ECE/ECK)会自动分发。

值类型支持三种:单个字符串、多个字符串(键值对组,作为设置值的一部分)、JSON 块/文件(结构化对象,常用于服务账号凭据等复杂密钥)。

### 3.3 keystore 命令

```sh
bin/elasticsearch-keystore create -p                          # 创建(-p 表示加密码保护)
bin/elasticsearch-keystore list                               # 列出设置(有密码则提示输入)
bin/elasticsearch-keystore add <setting.name>                 # 添加敏感字符串设置
bin/elasticsearch-keystore remove <setting.name>              # 移除
bin/elasticsearch-keystore passwd                             # 修改 keystore 密码
bin/elasticsearch-keystore has-passwd                         # 退出码 0 = 有密码保护
```

Kibana 侧对应命令:

```sh
bin/kibana-keystore create
bin/kibana-keystore list
bin/kibana-keystore add elasticsearch.username    # 输入会被 JSON 解析以支持对象/数组;要强制字符串值请给输入加双引号
bin/kibana-keystore remove <setting.key>
bin/kibana-keystore show <setting.key>
bin/kibana-keystore has-passwd
```

### 3.4 免重启重载(reloadable)

```console
POST _nodes/reload_secure_settings
```

行为:解密并**重新读取整个 keystore**、在每个集群节点上校验所有设置,但**只有 reloadable 的 secure 设置会被应用**。其他设置的变更要到下次重启才生效。调用返回即表示重载完成,所有依赖这些设置的内部数据结构都已更新。

- reloadable secure 设置适用于:快照仓库插件、watcher、monitoring、某些认证 realm
- ✅ **最佳实践**:要改多个 reloadable secure 设置时,**先在每个节点上把它们全改完,再发一次 `reload_secure_settings`**,而不是每改一个就重载一次
- keystore 有密码保护时,该 API 需要传入密码

---

## 4. 安全体系概览

自建集群的安全能力分几层:

| 层面 | 内容 |
|---|---|
| **初始安全设置** | 首次启动的自动配置(见 §5) |
| **通信与网络安全** | transport 层 TLS、HTTP 层 TLS、IP 过滤 |
| **数据安全** | 静态加密、字段级/文档级安全 |
| **认证与授权** | 内置用户、realm(native/file/LDAP/AD/SAML/OIDC/PKI)、角色与权限、API key、服务账号 |
| **用户会话安全** | Kibana 会话管理 |
| **安全事件审计** | 审计日志(见 §9) |

安全级别有三档可选(自建):

| 档位 | 说明 | 文档 |
|---|---|---|
| **Minimal security** | 仅启用安全特性 + 设置内置用户密码,不配 TLS | `security/set-up-minimal-security.md` |
| **Basic security** | 加上 transport 层 TLS(节点间通信加密) | `security/set-up-basic-security.md` |
| **Basic security + HTTPS** | 再加上 HTTP 层 TLS(客户端通信加密) | `security/set-up-basic-security-plus-https.md` |

> ⚠️ 只启用 minimal security 时,节点间通信**未加密**,不满足生产要求。生产环境至少要 basic security + HTTPS。

---

## 5. 首次启动的自动安全配置

首次启动第一个 ES 节点时,自动完成:

- 为 **transport 层与 HTTP 层**生成 TLS 证书
- 把 TLS 配置设置写入 `elasticsearch.yml`
- 为 `elastic` 超级用户设置密码
- 创建用于安全连接 Kibana 的 **enrollment token**

然后启动 Kibana 并输入 enrollment token(**有效期 30 分钟**)。该 token 会:自动应用 ES 集群的安全设置 → 用内置 `kibana` 服务账号向 ES 认证 → 把安全配置写入 `kibana.yml`。

**自动配置会被跳过的情况**:节点启动过程检测到该节点已属于某个集群、或安全已被配置过、或安全被显式禁用。

> 注意包安装(RPM/DEB)与归档安装的差异:包安装下 ES 由 systemd 启动,**`elastic` 密码不会输出到终端**,必须用 `bin/elasticsearch-reset-password -u elastic` 重置。详见 [02 §6.7](02-系统准备与安装部署.md)。

---

## 6. TLS 配置

### 6.1 两个通信通道

| 通道 | 用途 | 设置前缀 |
|---|---|---|
| **Transport 层** | 集群内节点间通信 | `xpack.security.transport.ssl.*` |
| **HTTP 层** | 客户端(Kibana / Logstash / Agent / 应用)访问 REST API | `xpack.security.http.ssl.*` |

> ⚠️ **Transport 连接是安全关键路径**。能观察或干扰未加密节点间 transport 流量的攻击者可以读取或修改集群数据;能建立 transport 连接的攻击者**可能可以调用系统内部 API,包括读取或修改集群数据的 API**。

### 6.2 用 elasticsearch-certutil 生成自建 CA(推荐)

```sh
# 1) 在任意单个节点上生成集群 CA
./bin/elasticsearch-certutil ca
#    提示文件名时接受默认 elastic-stack-ca.p12
#    该文件含 CA 公钥证书 + 用于签发各节点证书的私钥
#    输入 CA 密码(非生产可留空)

# 2) 用该 CA 为集群节点生成证书与私钥
./bin/elasticsearch-certutil cert --ca elastic-stack-ca.p12
#    --ca 必须是用于签发证书的 CA 文件名(工具默认输出名即 elastic-stack-ca.p12)
#    输入 CA 密码(上一步留空则直接回车)
#    为证书设密码并接受默认文件名
#    输出 elastic-certificates.p12 —— 含节点证书、节点私钥、CA 证书
```

### 6.3 在节点上启用 transport TLS

**对集群中每个节点**执行(所有节点必须共享同一 `cluster.name`):

1. 把证书/keystore 文件(自建 CA 方式下是 `elastic-certificates.p12`)放到**每个节点**的 `$ES_PATH_CONF` 目录
2. 编辑 `$ES_PATH_CONF/elasticsearch.yml`:

```yaml
cluster.name: prod-es
node.name: node-1

xpack.security.enabled: true
xpack.security.transport.ssl:
  enabled: true
  verification_mode: certificate          # 要做主机名校验则设 full
  keystore.path: elastic-certificates.p12
  truststore.path: elastic-certificates.p12
```

> `verification_mode: full` 需要**为每个主机单独生成匹配其 DNS 或 IP 的证书**。
>
> ⚠️ 当同一个文件同时配置为 keystore 和 truststore 时,文件中的对等节点证书被**直接信任**。此时 ES **不会**拒绝来自持过期证书的节点的连接,**无论 `verification_mode` 如何设置**。节点间通信仍然加密,集群可正常运作(包括重启和使用相同证书材料添加新节点)。

3. 若创建节点证书时设了密码,存入 keystore:

```sh
./bin/elasticsearch-keystore add xpack.security.transport.ssl.keystore.secure_password
./bin/elasticsearch-keystore add xpack.security.transport.ssl.truststore.secure_password
```

4. 对**每个节点**重复以上步骤
5. 在**每个节点**上启动 ES

### 6.4 外部 CA

可以用外部 CA(任何非 `elasticsearch-certutil` 管理的 CA)签发 transport 证书。此时 `xpack.security.transport.ssl` 的设置项与自建 CA 方式**不同**,完整列表见配置参考的 Transport TLS/SSL settings。

### 6.5 证书热重载

**ES 会监控所有配置为 TLS 相关节点设置值的文件**(证书、密钥、keystore、truststore)。更新这些文件时(如主机名变更或证书即将过期),ES 会自动重载。

轮询频率由全局设置 `resource.reload.interval.high` 决定,**默认 5 秒**。

### 6.6 证书更新(轮换)的两种方式

| 方式 | 做法 | 评价 |
|---|---|---|
| **滚动重启**(推荐) | 更新每个节点的配置后执行集群滚动重启 | ✅ 更安全,官方推荐 |
| **原地更新** | 把新证书与密钥文件(或 keystore)拷进 ES 配置目录,**必须使用相同文件名**。ES 每 5 秒轮询一次 SSL 资源,自动检测变更并重载 | ⚠️ 避免了滚动重启的一些复杂性,但**存在风险** |

> ⚠️ 修改某些特定设置时**必须**走滚动重启(不能靠自动重载),具体清单见 `_sources/deploy-manage/security/updating-certificates.md`。

---

## 7. IP 过滤(ECK 与自建)

### 7.1 启用

```yaml
# transport 层
xpack.security.transport.filter.allow: "192.168.0.1"
xpack.security.transport.filter.deny:  "192.168.0.0/24"

# HTTP 层
xpack.security.http.filter.allow: ...
xpack.security.http.filter.deny:  ...

# 远程集群(API key 模型)
xpack.security.remote_cluster.filter.allow: ...
```

- 支持 IPv6 地址
- 支持主机名与通配符:

```yaml
xpack.security.transport.filter.allow: localhost
xpack.security.transport.filter.deny: '*.google.com'
```

### 7.2 动态更新与禁用

IP 过滤设置支持**动态更新**(通过 cluster update settings API 生效,无需重启),也可以动态禁用。详见 `_sources/deploy-manage/security/ip-filtering-basic.md`。

---

## 8. 认证、授权与 API Key

| 机制 | 说明 | 文档 |
|---|---|---|
| **内置用户** | `elastic`(超级用户)、`kibana_system`、`logstash_system`、`beats_system`、`apm_system`、`remote_monitoring_user` | `deploy-manage/users-roles/*` |
| **Realm** | `native`(索引中)、`file`(文件)、LDAP、Active Directory、SAML、OIDC、PKI、Kerberos | 同上 |
| **角色与权限** | 集群权限 + 索引权限;可配字段级/文档级安全 | 同上 |
| **API Key** | 面向程序化访问,支持过期与权限范围限制 | `deploy-manage/api-keys/elasticsearch-api-keys.md` |
| **服务账号** | 组件间认证(如 `kibana` 服务账号),无需管理用户密码 | `deploy-manage/users-roles/*` |
| **角色映射** | 用 `native`/`file` 以外的 realm 时**必须**建角色映射;文件方式默认 `ES_PATH_CONF/role_mapping.yml`(**每个节点都要有**),文件与其中的 DN 必须有效,否则 bootstrap check 失败 | — |

**⚠️ 9.0 破坏性变更**:在 LDAP 或 AD realm 中配置了 bind DN 但**没有对应的 bind password**,会**阻止节点启动**。

管理角色映射的 API 方式(比文件方式更易维护,无需在每个节点分发文件):

```console
PUT _security/role_mapping/my_mapping
{
  "roles": [ "monitoring_user" ],
  "rules": { "field": { "groups": "cn=es-users,ou=groups,dc=example,dc=com" } }
}
```

---

## 9. 审计日志

### 9.1 启用与配置

```yaml
xpack.security.audit.enabled: true
xpack.security.audit.logfile.events.include: [...]      # 控制记录哪些事件类型
```

审计日志输出到**日志文件**(logfile output),也可配置其他输出。

### 9.2 运维建议(官方 general recommendations)

- 审计日志量可能很大,**务必规划好磁盘与轮转**
- 通过 `events.include` / `events.exclude` 精细控制记录范围,不要全量记录
- 审计请求体(`auditing-http-request-bodies`)会显著增加日志量**且可能包含敏感数据**,仅在必要时开启
- Kibana 与 ES 的审计日志可以做关联分析(correlating)
- **忽略策略**(ignore policies)可用于过滤掉高频但无价值的事件

> ⚠️ **审计日志与慢日志的重要区别**:慢日志是在事件**完成后**才对照阈值判断,因此**无法报告触发了断路器(circuit breaker)错误的请求**。怀疑有断路器错误时应启用**审计日志** —— 它在事件**执行前**就记录。

> 需要商业许可(Elastic 订阅)。配置详见 `_sources/deploy-manage/monitor/stack-audit-logging/`。

---

## 10. FIPS 合规

需要 FIPS 140-2 合规时的关键点(`deploy-manage/security/fips-es.md`,17KB):

| 项目 | 要求 |
|---|---|
| Java 安全提供者 | 必须使用经批准的 provider(如 BouncyCastle FIPS) |
| Java 安全管理器 | 相应配置 |
| ES Keystore | 必须用 FIPS 兼容的加密方式;keystore 密码有长度/字符要求 |
| TLS | 只允许 FIPS 批准的密码套件与 TLS 版本 |
| TLS keystore 与密钥 | PKCS#12 在 FIPS 模式下有额外限制,通常需用 PEM + PKCS#11 |
| 存储的密码哈希 | 必须用 FIPS 批准的算法(如 PBKDF2),**不能用 bcrypt** |
| 缓存的密码哈希 | 同上 |

> ⚠️ **升级注意**:从非 FIPS 模式切到 FIPS 模式,**已有的密码哈希可能不兼容**,需要重置用户密码。限制清单见原文。

---

## 11. 数据安全

| 能力 | 说明 |
|---|---|
| **静态加密** | 自建集群依赖 OS/存储层加密;ECH/ECE 支持客户管理加密密钥(CMEK) |
| **字段级安全** | 限制用户可见的字段 |
| **文档级安全** | 限制用户可见的文档(基于查询) |
| **传输加密** | transport + HTTP 双层 TLS(§6) |

> ⚠️ 字段级/文档级安全有已知限制,见 `_sources/deploy-manage/security/limitations.md`。

---

## 12. 上线前安全检查清单

- [ ] `xpack.security.enabled: true`(9.x 默认已启用)
- [ ] transport 层 TLS 已启用,证书已分发到**每个**节点
- [ ] HTTP 层 TLS 已启用(HTTPS)
- [ ] `elastic` 超级用户密码已重置并**安全存储**(不要留在安装日志里)
- [ ] 为应用创建了**专用角色与用户**,不使用 `elastic` 超级用户跑业务
- [ ] 敏感凭据走 **keystore**,不在 `elasticsearch.yml` 中明文
- [ ] keystore 已加密码保护(`elasticsearch-keystore create -p`),systemd 配好 `ES_KEYSTORE_PASSPHRASE_FILE`
- [ ] IP 过滤已按需配置(transport + HTTP)
- [ ] 审计日志已启用并配好轮转与磁盘规划
- [ ] 证书有效期已登记,**轮换流程已演练**(优先滚动重启方式)
- [ ] 非 `native`/`file` realm 的角色映射已在**每个节点**就位且 DN 有效
- [ ] 9200 端口未暴露到非预期网络;9300 仅集群内互通
- [ ] 快照备份已配置并**验证过恢复**(见 [05 章](05-数据生命周期与备份恢复.md))
