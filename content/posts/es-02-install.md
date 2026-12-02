---
title: "02 · 系统准备与安装部署"
date: 2026-12-02T11:00:00+08:00
draft: false
description: "端口规划、服务用户要求、OS 级前置配置（九项必做）、Bootstrap Checks、安装方式选型、RPM/DEB 与归档/Docker/ECK 安装、离线安装、插件管理。"
tags: ["Elasticsearch", "部署", "安装"]
series: "Elasticsearch 9.5.7 运维"
---

> 整理自 Elastic 官方文档 elastic/docs-content + elastic/elasticsearch 仓库原文（220+ 篇），整理日期 2026-12-02，版本基线 Elasticsearch 9.5.7（2026-11-23）。
>
> **本系列（Elasticsearch 9.5.7 运维）**：[01 架构与容量规划](/posts/es-01-arch-capacity/) · [02 系统准备与安装部署](/posts/es-02-install/) · [03 配置与安全加固](/posts/es-03-config-security/) · [04 集群日常运维](/posts/es-04-daily-ops/) · [05 数据生命周期与备份恢复](/posts/es-05-lifecycle-backup/) · [06 升级与监控](/posts/es-06-upgrade-monitor/) · [07 性能调优与故障排查](/posts/es-07-perf-troubleshoot/) · [08 命令与 API 速查](/posts/es-08-cli-api/)


> 来源:`deploy-manage/deploy/self-managed/*`

---

## 1. 端口规划

| 端口 | 协议 | 用途 | 配置项 | 开放范围 |
|---|---|---|---|---|
| **9200** 起 | HTTP (REST) | REST API,主入口(Kibana / Logstash / 客户端) | `http.port` | 需对客户端开放 |
| **9300** 起 | TCP | Transport API,集群内节点间通信 + Java transport 客户端 | `transport.port` | 仅需节点间互通 |
| **5601** | HTTP | Kibana 默认端口 | `server.port` | 需对用户开放 |

> 默认行为:ES 尝试监听指定范围的第一个端口,被占用则顺延下一个。防火墙必须放通 **9300 段的节点间互通**,否则无法组集群。

---

## 2. 服务用户要求

| 要求 | 说明 |
|---|---|
| **不得用特权用户运行** | Linux/macOS 禁止 `root`,Windows 禁止 `Administrator`。必须建专用非特权用户(如 `elasticsearch`) |
| **跨节点 UID/GID 必须一致**(数字) | NFS 等共享文件系统按**数字 UID/GID** 而非用户名匹配账户。ID 不一致会导致共享文件系统快照仓库出现权限错误 |
| **内核资源限制按用户生效** | fd、线程数、memlock 等都是内核按"启动进程的用户"施加的,必须为 `elasticsearch` 用户配置 |
| **目录权限** | ES 用户需能**读** config 目录、**写** data 与 logs 目录 |

RPM/DEB 包会自动创建 `elasticsearch` 用户与组并设好权限;`.tar.gz`/`.zip` 需手工创建。

包安装下 `/etc/elasticsearch` 的属主为 `root:elasticsearch`,并对该目录设置 **setgid** 标志,保证所有子文件/子目录继承 `root:elasticsearch` 属主。从该目录执行命令(如 `elasticsearch-keystore`)需要 `root:elasticsearch` 权限。

---

## 3. OS 级前置配置(九项必做)

> 这些限制在生产模式下由 bootstrap check 强制校验,**不满足直接拒绝启动**(不是警告)。

| # | 项目 | 要求值 | 适用平台 | 配置位置 |
|---|---|---|---|---|
| 1 | 服务用户 | 非特权专用用户,跨节点 UID/GID 一致 | 全部 | `/etc/passwd` |
| 2 | 限制施加方式 | 按安装类型选对配置入口 | 全部 | 见 §3.1 |
| 3 | 禁用 swap | 彻底关闭 / `vm.swappiness=1` / `bootstrap.memory_lock` | 全部 | `/etc/fstab`、sysctl、`elasticsearch.yml` |
| 4 | `vm.max_map_count` | **≥ 1048576** | 仅 Linux | `/etc/sysctl.d/elasticsearch.conf` |
| 5 | 最大线程数 | **≥ 4096** | Linux | limits.conf / systemd |
| 6 | 文件描述符 | **≥ 65535** | Linux、macOS | limits.conf / systemd |
| 7 | JNA 临时目录可执行 | 不得挂载 `noexec` | 仅 Linux | `ES_TMPDIR` |
| 8 | `net.ipv4.tcp_retries2` | 降到 **5**(≈13 秒) | 仅 Linux | `/etc/sysctl.conf` |
| 9 | 系统时钟同步 | 无大幅跳变 | 全部 | NTP / chrony |

### 3.1 限制该配在哪里(最容易踩坑的一点)

| 安装/启动方式 | 正确的配置入口 |
|---|---|
| `.zip` / `.tar.gz`(手工从 shell 启动) | `ulimit` 临时设置,或 `/etc/security/limits.conf` 持久化 |
| `.deb` / `.rpm`(systemd 服务) | **必须**用 systemd 配置(`LimitNOFILE` 等)。写在 limits.conf 里**不生效** |

**ulimit(临时,当前会话)**:

```sh
sudo su                 # 1 切到 root
ulimit -n 65535         # 2 文件描述符
ulimit -u 4096          # 3 最大线程数
ulimit -l unlimited     # 4 允许内存锁定
su elasticsearch        # 5 切回运行用户后再启动 ES
```

**`/etc/security/limits.conf`(持久,下次新会话生效)**:

```
elasticsearch  -  nofile   65535
elasticsearch  -  nproc    4096
elasticsearch  -  memlock  unlimited
```

> **Ubuntu 坑**:某些 Ubuntu 版本从 shell 启动进程时 `limits.conf` 不生效。需确认 PAM 模块 `pam_limits.so` 已启用,且 `/etc/pam.d/su` 中下面这行存在且未被注释:
> ```
> session    required   pam_limits.so
> ```

**systemd(包安装的正确做法)**:

服务文件 `/usr/lib/systemd/system/elasticsearch.service` 含默认限制。覆盖方式:

```sh
sudo systemctl edit elasticsearch     # 自动打开 override.conf
```

```ini
# /etc/systemd/system/elasticsearch.service.d/override.conf
[Service]
Environment="MY_VAR=my-value"
LimitNOFILE=65535
LimitNPROC=4096
LimitMEMLOCK=infinity
NotifyAccess=all
```

```sh
sudo systemctl daemon-reload
```

**环境变量文件**(注意:**资源限制不能写在这里**,只能写环境变量与 JVM 选项):

| 包类型 | 路径 |
|---|---|
| RPM | `/etc/sysconfig/elasticsearch` |
| Debian | `/etc/default/elasticsearch` |

该文件支持的参数:

| 参数 | 说明 |
|---|---|
| `ES_JAVA_HOME` | 自定义 Java 路径 |
| `ES_PATH_CONF` | 配置目录(需含 `elasticsearch.yml`、`jvm.options`、`log4j2.properties`),默认 `/etc/elasticsearch` |
| `ES_JAVA_OPTS` | 追加的 JVM 系统属性 |
| `RESTART_ON_UPGRADE` | 包升级时是否自动重启,默认 `false`。**故意默认关闭** —— 避免集群升级过程中反复触发分片重分配,造成网络流量飙升与响应变慢 |

### 3.2 `vm.max_map_count`

ES 默认用 `mmapfs` 存储索引(依赖内存映射文件),该值太低会导致节点启动失败或 OOM。

**版本差异(重要)**:

| 安装方式 / 版本 | 包设置的值 |
|---|---|
| RPM/DEB + systemd,**9.6+** | `1048576` ✅ 无需改动 |
| RPM/DEB + systemd,**9.0–9.5** | `262144` ⚠️ 低于推荐值,需覆盖 |
| `.tar.gz` 归档(所有版本) | 不设置 ❌ 必须自己配 |
| Docker | 在**宿主机**上设置,不是容器内 |

包会安装 `/usr/lib/sysctl.d/elasticsearch.conf`,systemd 每次启动都应用它,且每次安装/升级包都会再应用一次。

**覆盖方法(RPM/DEB + systemd)** —— 用同名文件放到 `/etc/sysctl.d/` 抢占优先级:

```sh
echo "vm.max_map_count=1048576" | sudo tee /etc/sysctl.d/elasticsearch.conf
sudo systemctl restart systemd-sysctl          # 立即生效(与包用的是同一命令)
sysctl vm.max_map_count                        # 验证;重启或升级包后再验一次
```

> 若之前在 `/etc/sysctl.conf` 或其他 `sysctl.d` 文件里设过该值,**务必删除旧条目**避免冲突。查看实际应用顺序:`systemd-analyze cat-config sysctl.d`

**覆盖方法(归档 / 非 systemd)**:

```sh
echo "vm.max_map_count=1048576" | sudo tee /etc/sysctl.d/elasticsearch.conf
sudo sysctl --system        # 立即生效,无需重启
sysctl vm.max_map_count
```

> 注意:Debian 13 等发行版启动时**不再读取** `/etc/sysctl.conf`,必须放 `/etc/sysctl.d/`。

**临时修改(不持久,重启失效)**:`sysctl -w vm.max_map_count=1048576`

**查看当前用量**:`wc -l /proc/$PID/maps`(与 `sysctl vm.max_map_count` 对比)

### 3.3 禁用 swap

swap 对性能与节点稳定性极其有害:会让 GC 从毫秒级变成分钟级,导致节点响应缓慢甚至脱离集群。**在有韧性的分布式系统里,让 OS 直接杀掉节点比让它慢慢 swap 更有效。**

三种方案,**首选彻底关闭 swap**:

```sh
sudo swapoff -a                    # 临时关闭,无需重启 ES
# 永久:编辑 /etc/fstab,注释掉含 swap 的行
```

Windows:系统属性 → 高级 → 性能 → 高级 → 虚拟内存,完全禁用分页文件。

```sh
# 方案二:降低内核 swap 倾向
sysctl vm.swappiness=1             # 正常情况不 swap,紧急时仍允许
```

```yaml
# 方案三:锁定进程地址空间到内存
bootstrap.memory_lock: true
```

验证 memory_lock 是否真的生效:

```console
GET _nodes?filter_path=**.mlockall
```

若为 `false` 说明 mlockall 失败,日志中会有 `Unable to lock JVM Memory`。两个常见原因:

1. **运行 ES 的用户没有锁内存权限**
   - `.zip`/`.tar.gz`:启动前以 root 执行 `ulimit -l unlimited`,或在 limits.conf 中设 `memlock unlimited`
   - RPM/DEB:systemd override 中设 `LimitMEMLOCK=infinity`
2. **JNA 临时目录挂载了 `noexec`**(见 §3.5)

> ⚠️ 某些平台即使开了 memory lock 仍会 swap **堆外内存**。要彻底避免,请用方案一关掉所有 swap。
> ⚠️ `mlockall` 在尝试分配超过可用内存时,可能导致 JVM 或 shell 会话直接退出。

### 3.4 文件描述符与线程数

- **fd ≥ 65535**:耗尽文件描述符是灾难性的,极可能导致**数据丢失**。RPM/DEB 包已默认 65535,无需额外配置。macOS 还需传 JVM 选项 `-XX:-MaxFDLimit` 才能用上更高的限制。Windows 不受此限(JVM 用的 API 仅受可用资源限制)。
- **线程 ≥ 4096**:ES 用多个线程池处理不同操作,必须能随时创建新线程。包安装在 systemd 下运行时会自动配置,无需额外操作。

验证各节点实际生效值:

```console
GET _nodes/stats/process?filter_path=**.max_file_descriptors
```

### 3.5 JNA 临时目录必须可执行

ES 用 JNA 与 `libffi` 执行平台相关的原生代码,运行时会把原生代码**解压到临时目录并映射为可执行页**。若该文件系统挂载了 `noexec`,就会失败。

ES 默认在 `/tmp` 下建临时目录,而**很多加固过的 Linux 发行版默认把 `/tmp` 挂为 `noexec`**。

典型报错:

- 启动时 `java.nio.file.AccessDeniedException`,指向 `/etc/elasticsearch/tmp/` 内的文件
- 启动时 JNA 加载失败:`java.lang.UnsatisfiedLinkerError`、`failed to map segment from shared object`、`failed to allocate closure`
- 运行期某个依赖 JNA 的组件报 `because JNA is not available`

解决(优先级从高到低):

```sh
# 首选:设置 ES_TMPDIR(覆盖 JNA 与 libffi 两者)
export ES_TMPDIR=/usr/share/elasticsearch/tmp
```

```ini
# systemd 服务:写入 override.conf 的 [Service] 段
Environment=ES_TMPDIR=/usr/share/elasticsearch/tmp
```

RPM/DEB 安装则写到 §3.1 的系统配置文件里。或者干脆去掉 `/tmp` 的 `noexec` 挂载选项。

更细粒度控制:`-Djna.tmpdir=<path>`(仅 JNA)、`LIBFFI_TMPDIR`(仅 libffi)。**但官方建议优先用 `ES_TMPDIR`**,因为未来版本可能需要更多配置。

> ES **不会清理**自己的临时目录。应在 ES 未运行时清理残留(最好自动化,如每次重启时)。Linux 上可用 tmpfs 实现。

### 3.6 TCP 重传超时

Linux 默认重传 15 次,指数退避后**耗时超过 900 秒**才能感知网络分区或节点故障。Windows 默认 5 次(≈13 秒)。

对高质量内网来说 Linux 默认值**过度且有害**:集群需要尽快感知节点故障以便重新分配分片、重路由搜索、选举新 master。

```sh
sysctl -w net.ipv4.tcp_retries2=5      # ≈13 秒
# 永久:写入 /etc/sysctl.conf;重启后用 sysctl net.ipv4.tcp_retries2 验证
```

> ⚠️ 该设置影响**所有** TCP 连接,不只是 ES。若集群需通过低质量网络与外部系统通信,可能要选更大的值。**因此 ES 不会自动调整此设置。**
> ⚠️ **不要**调小 ES 应用层的健康检查超时 —— 那些超时必须容忍 GC 暂停等应用级效应。
> ⚠️ 网络设备**不得干扰节点间的长连接**,即使连接看起来空闲。按连接存活时长主动断连的设备是 ES 集群问题的常见根源。

### 3.7 时钟同步

ES 大量依赖节点系统时钟:写入时间戳、`now` 日期数学查询、定时任务、安全特性(API key / token 过期、JWT / SAML 时间校验、TLS 证书有效期)、日志时间戳、部分缓存失效事件。

- 每台主机都要跑 NTP 或 chrony
- 正常配置下节点间偏差应在**几毫秒**内
- **几秒**偏差会造成一些令人困惑的现象,但 ES 仍能正常工作
- 偏差或跳变**超过 10 秒**会导致异常或低效行为
- 必须避免时钟大幅前跳或后跳

> ES 的**安全性保证不依赖时钟同步**:已确认的写入操作,无论时钟如何偏差都保证持久。

---

## 4. Bootstrap Checks(启动自检)

节点启动时,ES 会针对自身设置、JVM 配置与宿主 OS 跑一系列检查。

### 4.1 开发模式 vs 生产模式

判定规则:**能否通过非回环地址与其他机器组成集群**。

| 条件 | 模式 | 检查失败的行为 |
|---|---|---|
| `network.host` / `transport.host` 为 localhost 地址 | **开发模式** | 仅写警告日志,节点照常启动 |
| `network.host` / `transport.host` 为非回环地址 | **生产模式** | 变成启动异常,**节点拒绝启动** |

> `http.host` 与 `transport.host` 可独立配置。可以用这个特性让节点通过 HTTP 对外可达用于测试,而**不触发生产模式**(transport 仍绑回环)。
>
> 设置 `network.host` 本身就意味着从开发切到生产 —— ES 会把一批启动检查从警告升级为异常。

**单节点发现**:需要把 transport 绑到外部网卡测试远程集群配置时,设 `discovery.type: single-node`。此时节点自选为 master,**不会与任何其他节点组集群**(也因此不触发生产模式的发现检查)。

### 4.2 检查项清单

| 检查 | 内容 | 处置 |
|---|---|---|
| **Heap size** | `Xms` 必须等于 `Xmx` | 不等会导致 resize 暂停,且无法锁定整个堆。报错:`initial heap size [X] not equal to maximum heap size [Y]` |
| **File descriptor** | fd 数达标 | 见 §3.4 |
| **Memory lock** | 若启用了 `bootstrap.memory_lock`,验证 JVM **真的**锁住了堆 | GC 会触碰堆的每一页;若有页被换出,就要换回,造成大量磁盘抖动。见 §3.3 |
| **Max number of threads** | 线程数达标 | 报错:`max number of threads [X] for user [Y] is too low, increase to at least [Z]` |
| **Max file size** | 进程可写无限大文件 | limits.conf 中把 `fsize` 设为 `unlimited`(**可能也要给 root 用户提高**) |
| **Max size virtual memory** | 进程地址空间无限(仅 Linux) | ES 与 Lucene 用 `mmap` 把索引映射进地址空间 |
| **Max map count** | `vm.max_map_count` 达标 | 报错:`max virtual memory areas vm.max_map_count [X] is too low, increase to at least [Y]`。见 §3.2 |
| **Client JVM** | 必须用 server VM 启动 | 现代系统默认就是 server VM |
| **Serial collector** | 不得使用串行 GC | 串行 GC 只适合单逻辑 CPU 或极小堆,对 ES 是**性能灾难** |
| **System call filter** | seccomp 系统调用过滤器安装成功 | 报错:`system call filters failed to install; check the logs and fix your configuration` |
| **OnError / OnOutOfMemoryError** | 不得使用这两个 JVM 选项 | 它们会让 JVM 在错误后继续以损坏状态运行 |
| **Early-access** | 必须用 JVM 的 release 构建 | 不得用 early-access 版本 |
| **All permission** | 安全策略不得授予 `java.security.AllPermission` | 授予等同于禁用安全管理器 |
| **Discovery configuration** | 生产模式必须显式配置发现 | 必须设置 `discovery.seed_hosts`、`discovery.seed_providers` 或 `cluster.initial_master_nodes` 之一。**默认的同主机自动发现行为在生产环境可能导致形成多个集群并丢数据** |
| **TLS** | 启用安全特性(非试用许可)时必须为节点间通信配 SSL/TLS | 单节点 + 回环接口例外 |
| **Token service** | 用 token 服务必须启用 HTTPS | 报错:`HTTPS is required in order to use the token service` |
| **PKI realm** | 启用 PKI realm 必须配 TLS 且至少一层网络通信启用客户端认证 | — |
| **Role mappings** | 用 `native`/`file` 以外的 realm 认证时必须建角色映射 | 文件方式默认读 `ES_PATH_CONF/role_mapping.yml`;文件必须存在、有效,其中的 DN 也必须有效 |
| **加密密钥** | 敏感数据加密要求密钥放在 secure setting store 中 | 报错:`Encryption of sensitive data requires the key to be placed in the secure setting store` |

---

## 5. 安装方式选型

| 方式 | 适用 | 运维成本 | 备注 |
|---|---|---|---|
| **Docker / Docker Compose** | 容器化环境、本地测试 | 低 | 官方推荐路径之一;生产需按 §7.3 加固 |
| **`.deb` / `.rpm`** | 传统虚机/物理机 | **最低** | 官方推荐;自动建用户、设权限、配 systemd、配 fd/线程限制 |
| **`.tar.gz` / `.zip`** | 需要完全掌控路径 | **高** | 安装、升级、日常维护都要手工;不含 systemd 模块 |
| **ECK(K8s Operator)** | Kubernetes | 低 | 见 §8 |

> 官方明确建议:**生产用专用主机**。归档安装(`tar.gz`/`zip`)在安装、升级和长期维护上需要更多人工投入。

### 5.1 版本与安装顺序

- **整个 Elastic Stack 必须用同一版本**(ES 9.5.7 → Kibana / Logstash / Beats / APM Server / Elasticsearch Hadoop 全部 9.5.7)
- **安装顺序**(保证依赖就位):
  1. Elasticsearch
  2. Kibana
  3. Logstash
  4. Elastic Agent 或 Beats
  5. APM
  6. Elasticsearch Hadoop
- 若生产环境要用**受信任 CA 签发的证书**,必须在部署 Fleet 和 Elastic Agent **之前**配好。证书变更后所有 Elastic Agent 都要重装。

### 5.2 JVM 版本

- ES 各发行版**内置 OpenJDK**,**强烈建议使用内置 JVM**。
- 内置 JVM 由 Elastic 负责更新与安全响应,遵循 Elastic 的支持策略与 EOL 计划,**独立于** JVM 原始供应商的策略。Elastic 不支持把内置 JVM 用于运行 ES 以外的用途。
- ES 只用 JVM 特性的一小部分,内置 JVM 中 ES 未使用功能出的 bug/安全问题**不影响 ES**。
- 若坚持用自己的 Java:优先选支持矩阵中列出的 **LTS 版本最新版**,通过 `ES_JAVA_HOME` 指定路径。内置 JVM 在 `$ES_HOME/jdk`,用自带 JVM 时可删除该目录。
  - 但遇到问题时 Elastic 可能无法协助(除非问题在内置 JVM 上也存在),需自行找 JVM 供应商
  - ES 与某些 OpenJDK 特有功能紧密耦合,**非 OpenJDK 的 JVM 可能无法正常工作**
  - ES 会**拒绝在已知有问题的 JVM 版本上启动**
- ⛔ **不要使用附加到 JVM 的第三方 Java agent**:可能损害稳定性与性能,导致节点冻结、崩溃、无法启动,甚至**丢失或损坏数据**。

支持的 OS 与 JVM 矩阵见 [Elastic Support Matrix](https://elastic.co/support/matrix)。

---

## 6. 包安装(RPM / DEB)

### 6.1 签名密钥

所有包都用 Elasticsearch 签名密钥签署(PGP key `D88E42B4`),指纹:

```
4609 5ACC 8548 582C 1A26 99A9 D27D 666C D88E 42B4
```

```sh
# RPM 系
rpm --import https://artifacts.elastic.co/GPG-KEY-elasticsearch

# Debian 系
wget -qO - https://artifacts.elastic.co/GPG-KEY-elasticsearch | sudo gpg --dearmor -o /usr/share/keyrings/elasticsearch-keyring.gpg
```

### 6.2 从仓库安装

```sh
# RPM:定义 /etc/yum.repos.d/elasticsearch.repo(或 openSUSE 的 /etc/zypp/repos.d/elasticsearch.repo)
# 内容要点:baseurl=https://artifacts.elastic.co/packages/9.x/yum,gpgcheck=1,enabled=0
sudo dnf install --enablerepo=elasticsearch elasticsearch

# openSUSE(装完即禁用仓库)
sudo zypper modifyrepo --enable elasticsearch && \
  sudo zypper install elasticsearch; \
  sudo zypper modifyrepo --disable elasticsearch
```

```sh
# Debian:仓库定义写到 /etc/apt/sources.list.d/elastic-9.x.list
# baseurl 对应 https://artifacts.elastic.co/packages/9.x/apt
sudo apt-get update && sudo apt-get install elasticsearch
```

> **为什么不用 `add-apt-repository`**(官方明确的三条理由):
> 1. 它写入系统级 `/etc/apt/sources.list`,而不是干净的 `/etc/apt/sources.list.d/` 单独文件
> 2. 很多发行版默认不装它,且依赖一堆非默认包
> 3. 早期版本总会加 `deb-src` 条目,而 Elastic **不提供源码包**,会一直报错:
>    `Duplicate sources.list entry https://artifacts.elastic.co/packages/9.x/apt/ ...`
>    → 若已添加,必须删掉 `deb-src` 行

### 6.3 手工下载安装(带校验)

```sh
# RPM
wget https://artifacts.elastic.co/downloads/elasticsearch/elasticsearch-<VER>-x86_64.rpm
wget https://artifacts.elastic.co/downloads/elasticsearch/elasticsearch-<VER>-x86_64.rpm.sha512
shasum -a 512 -c elasticsearch-<VER>-x86_64.rpm.sha512   # 应输出 ": OK"
sudo rpm --install elasticsearch-<VER>-x86_64.rpm

# DEB
wget https://artifacts.elastic.co/downloads/elasticsearch/elasticsearch-<VER>-amd64.deb
wget https://artifacts.elastic.co/downloads/elasticsearch/elasticsearch-<VER>-amd64.deb.sha512
shasum -a 512 -c elasticsearch-<VER>-amd64.deb.sha512
sudo dpkg -i elasticsearch-<VER>-amd64.deb
```

> 📌 **安装输出务必保存到本地文件** —— 其中含 `elastic` 超级用户的密码,以及启用服务所需的命令。

### 6.4 完整安装步骤(8 步)

1. 导入 PGP 密钥
2. 安装(仓库或手工)
3. **设置节点连通性** —— 首节点 or 加入已有集群(见 §6.6)
4. 启用系统索引自动创建(仅当之前改过 `action.auto_create_index` 时需要)
5. 用 systemd 运行
6. 重置 `elastic` 超级用户密码(包安装必需,见 §6.7)
7. 验证运行
8. **多节点集群:回头更新所有节点的配置文件**(见 §6.6)

### 6.5 systemd 管理

```sh
# 开机自启
sudo /bin/systemctl daemon-reload
sudo /bin/systemctl enable elasticsearch.service

# 启停
sudo systemctl start elasticsearch.service
sudo systemctl stop elasticsearch.service
```

> ⚠️ 这两条命令**不会反馈启动是否成功**。结果只写到 `/var/log/elasticsearch/` 下的日志文件里。

keystore 设了密码时,需通过本地文件 + systemd 环境变量提供密码:

```sh
echo "keystore_password" > /path/to/my_pwd_file.tmp
chmod 600 /path/to/my_pwd_file.tmp
sudo systemctl set-environment ES_KEYSTORE_PASSPHRASE_FILE=/path/to/my_pwd_file.tmp
sudo systemctl start elasticsearch.service
# 该文件存在期间要保护好,ES 起来后可安全删除
```

启用 journalctl 日志:默认 ES 服务**不写** systemd journal。需从 `elasticsearch.service` 的 `ExecStart` 命令行中**移除 `--quiet` 选项**,之后:

```sh
sudo journalctl -f                                              # 实时跟随
sudo journalctl --unit elasticsearch                            # 该服务全部条目
sudo journalctl --unit elasticsearch --since "2026-12-01 18:17:16"
```

### 6.6 节点连通性与组网

**首节点(多主机集群的第一个节点)** —— 编辑 `elasticsearch.yml`:

```yaml
cluster.name: elasticsearch-demo     # 取消注释,所有节点必须同名
network.host: 0.0.0.0                # 默认绑 localhost,必须改;生产建议用静态 IP 或指定网卡
transport.host: 0.0.0.0              # 取消注释,让其他节点能连进来
```

> 生产环境不建议直接用 `0.0.0.0`,应改为静态 IP 或主机网卡引用(见 `network.host` 的网络接口特殊值)。

**加入已有集群(enrollment token 方式)**:

```sh
# 1) 在集群中任一已有节点上生成 token(有效期仅 30 分钟)
./bin/elasticsearch-create-enrollment-token -s node

# 2) 新节点先改 cluster.name 与其他节点一致(否则会报):
#    handshake failed: remote cluster name [cluster-to-join] does not match local cluster name [current-cluster-name]

# 3) 新节点带 token 启动
./bin/elasticsearch --enrollment-token <enrollment-token>
# ES 自动在 config/certs 下生成证书与密钥
```

> ⚠️ **每加一个新节点都要重新生成 token**(30 分钟有效期)。加入前先 `curl` 验证新节点能访问首节点。

**⚠️ 首次启动的绑定行为**:安全自动配置会把 **HTTP 层绑到 `0.0.0.0`**,但 **transport 层只绑 `localhost`**。这是刻意设计,让单节点集群开箱即用。后果是:**只有同主机的节点能无额外配置加入集群**。要跨主机组集群,必须先显式绑定 transport 到非 localhost 并满足 bootstrap checks。也正因这段时间 token 可能过期,**enrollment token 不会自动生成**。

**多节点集群收尾(每个节点都要做)**:

1. 打开 `elasticsearch.yml`
2. **注释或删除 `cluster.initial_master_nodes`**(如果存在)
3. 更新 `discovery.seed_hosts`,填入集群中**每个 master-eligible 节点**的 IP 与端口。**首节点需要手工添加这个设置**(它被引导为单节点集群时不会自动写入)
4. 可选:重启 ES 服务验证配置

> 不做这些步骤 → 一个或多个节点重启时会**通不过 discovery configuration bootstrap check**。

### 6.7 重置超级用户密码

包安装下 ES 由 systemd 启动而非终端,**首次启动不会输出 `elastic` 密码**,必须用工具重置:

```sh
bin/elasticsearch-reset-password -u elastic
```

整个集群只需做一次,首节点启动后即可执行。

### 6.8 验证运行

```sh
curl --cacert /etc/elasticsearch/certs/http_ca.crt -u elastic:$ELASTIC_PASSWORD https://localhost:9200
```

- `--cacert`:HTTP 层生成的 `http_ca.crt` 路径
- **必须用 `https`**,否则请求失败
- 建议把密码存到 shell 环境变量:`export ELASTIC_PASSWORD="your_password"`

查看节点列表:

```sh
curl --cacert http_ca.crt -u elastic:$ELASTIC_PASSWORD https://localhost:9200/_cat/nodes
```

### 6.9 客户端信任建立

首次启动时 TLS 已自动配好 HTTP 层,CA 证书生成并保存在 `certs/http_ca.crt`,其十六进制 SHA-256 指纹也会输出到终端。

所有连接 ES 的客户端(Kibana、Logstash、独立 Elastic Agent、各语言客户端)都必须验证信任该证书。两种建立信任的方式:

1. **用 CA 证书指纹**(适合无法分发文件的场景)
2. **用 CA 证书本身**(把 `http_ca.crt` 拷到客户端机器)

> Kibana 与 Fleet 托管的 Elastic Agent 会自动配置信任。

### 6.10 目录布局

**RPM / DEB(两者布局一致)**:

| 类型 | 说明 | 默认路径 | 对应设置 |
|---|---|---|---|
| home | `$ES_HOME` | `/usr/share/elasticsearch` | — |
| bin | 启动脚本 `elasticsearch`、插件工具 `elasticsearch-plugin` | `/usr/share/elasticsearch/bin` | — |
| conf | 配置文件(含 `elasticsearch.yml`) | `/etc/elasticsearch` | `ES_PATH_CONF` |
| conf | 环境变量(堆大小、fd 等) | RPM:`/etc/sysconfig/elasticsearch`<br>DEB:`/etc/default/elasticsearch` | — |
| conf | 自动生成的 transport/http 层 TLS 密钥与证书 | `/etc/elasticsearch/certs` | — |
| data | 索引/分片数据文件 | `/var/lib/elasticsearch` | `path.data` |
| jdk | 内置 JDK | `/usr/share/elasticsearch/jdk` | `ES_JAVA_HOME` 可覆盖 |
| logs | 日志 | `/var/log/elasticsearch` | `path.logs` |
| plugins | 插件(每个插件一个子目录) | `/usr/share/elasticsearch/plugins` | — |
| repo | 共享文件系统快照仓库位置 | **未配置** | `path.repo` |

**归档安装(`.tar.gz` / `.zip`)**:完全自包含,所有文件默认都在 `$ES_HOME` 内(config/data/logs 都是其子目录)。

- 优点:无需建目录,卸载就是删 `$ES_HOME`
- ⚠️ **缺点:`$ES_HOME` 内的文件在升级时有被删除的风险** → 生产**强烈建议**把 `path.data` 和 `path.logs` 显式设到 `$ES_HOME` 之外
- Docker / DEB / RPM 安装默认就把数据和日志写在 `$ES_HOME` 之外
- ⚠️ `.tar.gz` **不含 systemd 模块**,要作为服务管理请改用 DEB 或 RPM

### 6.11 自动创建系统索引

仅当之前把 `action.auto_create_index` 从默认值改过时才需要。ES 默认允许自动创建索引。

```yaml
action.auto_create_index: .monitoring*,.watches,.triggered_watches,.watcher-history*,.ml*
```

用 Logstash 或 Beats 时通常需要追加更多索引名,具体取决于本地配置。不确定时可设为 `*` 允许全部自动创建。

---

## 7. 归档安装与 Docker

### 7.1 归档安装(`.tar.gz`)

```sh
# Linux
wget https://artifacts.elastic.co/downloads/elasticsearch/elasticsearch-<VER>-linux-x86_64.tar.gz
wget https://artifacts.elastic.co/downloads/elasticsearch/elasticsearch-<VER>-linux-x86_64.tar.gz.sha512
shasum -a 512 -c elasticsearch-<VER>-linux-x86_64.tar.gz.sha512    # 应输出 ": OK"
tar -xzf elasticsearch-<VER>-linux-x86_64.tar.gz
cd elasticsearch-<VER>/          # 这就是 $ES_HOME

# macOS 用 darwin-x86_64 / darwin-aarch64 包
```

启动:

```sh
./bin/elasticsearch                          # 前台运行,Ctrl-C 停止
./bin/elasticsearch -d -p pid                # 守护进程,记录 PID 到文件
pkill -F pid                                 # 停止守护进程
```

命令行传配置(`-E` 语法):

```sh
./bin/elasticsearch -Ecluster.name=my_cluster -Enode.name=node_1
```

含空格的值必须加引号:`-Epath.logs="C:\My Logs\logs"`。惯例:**集群级设置写 `elasticsearch.yml`,节点级设置(如 `node.name`)可走命令行**。

日志:默认同时输出到控制台(stdout)与 logs 目录下的 `<cluster name>.log`。ES 启动时会打日志,初始化完成后在前台静默运行,直到有值得记录的事情发生。

> ⚠️ ES 附带的所有脚本都要求 **Bash 支持数组**,并假定 Bash 位于 `/bin/bash`(直接存在或通过符号链接)。
> ⚠️ macOS 若提示未公证/未知开发者,需在"系统设置 → 隐私与安全性"中手动放行。

### 7.2 Docker 单节点

```sh
# 1) 建网络
docker network create elastic

# 2) 拉镜像
docker pull docker.elastic.co/elasticsearch/elasticsearch:<VER>

# 3) (推荐)用 Cosign 验证镜像签名
wget https://artifacts.elastic.co/cosign.pub
cosign verify --key cosign.pub docker.elastic.co/elasticsearch/elasticsearch:<VER>
# 期望输出三条:cosign claims were validated / transparency log verified offline / signatures verified

# 4) 启动单节点(-m 限制容器内存)
docker run --name es01 --net elastic -p 9200:9200 -it -m 1GB \
  docker.elastic.co/elasticsearch/elasticsearch:<VER>

# 跑 ML 时需要更多内存
docker run --name es01 --net elastic -p 9200:9200 -it -m 6GB \
  -e "xpack.ml.use_auto_machine_memory_percent=true" \
  docker.elastic.co/elasticsearch/elasticsearch:<VER>

# 5) 重置 elastic 密码 / 生成 Kibana enrollment token
docker exec -it es01 /usr/share/elasticsearch/bin/elasticsearch-reset-password -u elastic
docker exec -it es01 /usr/share/elasticsearch/bin/elasticsearch-create-enrollment-token -s kibana

# 6) 加第二个节点
docker run -e ENROLLMENT_TOKEN="<token>" --name es02 --net elastic -it -m 1GB \
  docker.elastic.co/elasticsearch/elasticsearch:<VER>

# 7) Kibana
docker run --name kib01 --net elastic -p 5601:5601 docker.elastic.co/kibana/kibana:<VER>

# 8) 验证
curl --cacert http_ca.crt -u elastic:$ELASTIC_PASSWORD https://localhost:9200/_cat/nodes
```

### 7.3 Docker 生产加固清单(10 项)

| # | 项目 | 做法 |
|---|---|---|
| 1 | **宿主机 `vm.max_map_count`** | 设在**宿主机**而非容器内。`grep vm.max_map_count /etc/sysctl.conf` 确认,值应为 `1048576`,永久生效需写 `/etc/sysctl.conf` |
| 2 | **配置文件对 `elasticsearch` 用户可读** | bind-mount 目录后:`mkdir esdatadir && chmod g+rwx esdatadir && chgrp 0 esdatadir`;`docker run` 时加 `--group-add 0`(让运行用户属于容器内 root/GID 0 组) |
| 3 | **提高 ulimit** | bind-mount `config`/`data`/`logs`(装插件且不构建自定义镜像时还要 mount `plugins`);`docker run --ulimit nofile=65535:65535 --ulimit nproc=4096` |
| 4 | **禁用 swap** | 见 §3.3 |
| 5 | **随机化发布端口** | 镜像 expose 了 9200/9300。生产集群建议用 `--publish-all` 随机化发布端口,**除非**是一主机一容器的固定部署 |
| 6 | **手工设堆大小** | 默认按节点角色 + 容器可用内存自动 sizing,**推荐保持默认**。确需覆盖:bind-mount 一个 JVM options 文件到 `/usr/share/elasticsearch/config/jvm.options.d`。测试可用 `-e ES_JAVA_OPTS="-Xms1g -Xmx1g"` |
| 7 | **钉住镜像版本** | 不要用 `latest`,固定到具体版本号 |
| 8 | **必须 bind data volume** | 三条理由:① 容器删除时数据不丢 ② ES 对 IO 敏感,Docker 存储驱动不适合高速 IO ③ 可用高级 Docker volume 插件 |
| 9 | **用 `overlay2` 存储驱动** | — |
| 10 | **集中日志** | 容器内日志走 Docker logging driver,用 `docker logs` 访问;生产应集中收集 |

**平台特例**:

- **macOS + Docker for Mac**:`vm.max_map_count` 必须设在 xhyve 虚拟机内。从命令行进入 VM 后执行 `sysctl -w vm.max_map_count=1048576`(`Ctrl a d` 退出 screen 会话)
- **Windows + Docker Desktop WSL2 后端**:必须在 `docker-desktop` WSL 实例内设置。Win10 22H2 之前、或用内置 WSL 的 22H2,这些版本**不正确处理 `/etc/sysctl.conf`**,要么每次重启 Docker 后手工设,要么在 `.wslconfig` 中全局设置:
  ```ini
  [wsl2]
  kernelCommandLine = "sysctl.vm.max_map_count=1048576"
  ```

### 7.4 Docker Compose 多节点

官方模板从 ES 仓库获取:

- [`docker-compose.yml`](https://github.com/elastic/elasticsearch/blob/main/docs/reference/setup/install/docker/docker-compose.yml)
- [`.env`](https://github.com/elastic/elasticsearch/blob/main/docs/reference/setup/install/docker/.env)

步骤:

1. 装 Docker Compose(Docker Desktop 自带)。**Docker Desktop 至少分配 4GB 内存**(Settings → Resources)
2. 建空项目目录,放入上面两个文件
3. `.env` 中设置 `ELASTIC_PASSWORD` 与 `KIBANA_PASSWORD`
   > ⚠️ 密码**至少 6 位、只能是字母数字、不能含特殊字符**(如 `!`、`@`)—— compose 文件里的 bash 脚本只处理字母数字
4. `.env` 中设 `STACK_VERSION` 为目标版本
5. **默认 compose 把 9200 暴露在所有网卡上**。要只让本机访问,设 `ES_PORT=127.0.0.1:9200`
6. `docker-compose up -d`
7. 浏览器打开 `http://localhost:5601`,用 `elastic` + `ELASTIC_PASSWORD` 登录

```sh
docker-compose down       # 停止;volume 中的数据保留,up 时会重新加载
docker-compose down -v    # 停止并删除网络、容器、volume
```

> 该指南用的是旧版 `docker-compose` 命令。若 Compose 装为 Docker CLI 插件,替换为 `docker compose`。
> ⚠️ **官方明确标注:此配置不适合生产环境**,仅用于测试。

compose 模板的关键设计(值得自建时参考):

- 用一个一次性的 `setup` 服务(user `0`)通过 `elasticsearch-certutil` 生成 CA 与三个节点的证书,写入共享 `certs` volume,并修好权限(`chmod 750` 目录 / `640` 文件)
- `setup` 服务用 healthcheck 等待 ES 可用,然后调 `_security/user/kibana_system/_password` 设置 kibana_system 密码
- 各 ES 节点通过 `depends_on: condition: service_healthy` 等待 setup 完成
- 节点环境变量:`node.name`、`cluster.name=${CLUSTER_NAME}`、`cluster.initial_master_nodes=es01,es02,es03`、`discovery.seed_hosts=es02,es03`、`ELASTIC_PASSWORD`

### 7.5 Docker 配置进阶

| 需求 | 做法 |
|---|---|
| 挂载配置文件 | bind-mount `elasticsearch.yml` / `jvm.options.d` 到容器内对应路径 |
| 加密 keystore | 在容器内创建 encrypted keystore |
| 预装插件 | **构建自定义镜像**(生产推荐),而非运行时 bind-mount plugins 目录 |

常见 Docker 报错:

- `elasticsearch.keystore is a directory` —— mount 方式错误,应挂文件而非目录
- `elasticsearch.keystore: Device or resource busy` —— 文件被占用

---

## 8. Kubernetes(ECK)

Elastic Cloud on Kubernetes(ECK)是官方 K8s Operator,通过 CRD(`Elasticsearch`、`Kibana`、`Logstash`、`ApmServer`、`Beat`、`ElasticAgent`、`EnterpriseSearch`)声明式管理。

运维差异要点:

- **节点角色**:不写 `elasticsearch.yml`,而是在 Elasticsearch CR 的每个 `nodeSet` 的 `config` 段中配置
- **安全设置**:用 Kubernetes secrets,而非 `elasticsearch-keystore`
- **可用区感知**:ECK 3.4+ 用 NodeSet 的 `zoneAwareness` 字段自动配置;更早版本需手工配置节点调度
- **监控指标**:需启用 metrics endpoint,并满足 Prometheus 采集要求
- **快照仓库**:在 Elasticsearch CR 中声明,凭据走 K8s secret
- **升级**:通过修改 CR 中的 `version` 字段触发滚动升级,由 Operator 编排

> 详细配置见 `_sources/deploy-manage/deploy/cloud-on-k8s.md` 及其子页面。

---

## 9. 离线(air-gapped)安装

无法访问公网时的要点:

- 需预先下载所有安装包/镜像并传入隔离环境
- **插件**必须离线安装(ES 插件安装默认走网络)
- 需要额外部署 **EPR(Elastic Package Registry)** 服务供 Elastic Agent 拉取集成包;官方给出的做法之一是用 podman 跑 EPR 容器,并通过 `podman generate systemd --new --files --name elastic-epr --restart-policy always` 生成 systemd 服务文件
- Kibana、Logstash、Elastic Agent、APM 各有对应的离线步骤

> 完整流程见 `_sources/deploy-manage/deploy/self-managed/air-gapped-install.md`(15KB)。

---

## 10. 插件管理

```sh
bin/elasticsearch-plugin install <plugin-name>       # 安装
bin/elasticsearch-plugin list                        # 列出已装
bin/elasticsearch-plugin remove <plugin-name>        # 卸载
```

- 插件装在 `plugins` 目录,每个插件一个子目录
- 安装插件后**需要重启节点**才能生效
- **集群所有节点必须安装相同的插件集**
- 包安装时若不想构建自定义 Docker 镜像,需额外 bind-mount `plugins` 目录
- 第三方插件的版本必须与 ES 版本严格匹配

---

## 11. 卸载

见 `_sources/deploy-manage/uninstall.md`。核心注意事项:

- 包安装:用系统包管理器卸载(`dnf remove` / `apt-get remove`),但**数据与配置目录默认保留**
- 归档安装:删除 `$ES_HOME` 即可 —— 这正是为什么生产要把 `path.data`/`path.logs` 放在外面,**否则升级/卸载会连带删掉数据**
- 卸载前确认已做好快照备份
