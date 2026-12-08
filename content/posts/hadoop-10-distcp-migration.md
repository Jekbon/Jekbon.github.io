---
title: "Hadoop 3.5.0（10）：DistCp 跨集群数据迁移实战"
date: 2026-12-08T15:25:00+08:00
draft: false
description: "DistCp 执行模型（YARN 上的 MR 作业）、命令与参数速查、幂等增量语义、快照 diff 实操、跨版本兼容陷阱、网络路径与防火墙、带宽窗口治理、S3A 对象存储目标、三层校验与切换 SOP、三个实战案例。"
tags: ["Hadoop", "DistCp", "数据迁移", "HDFS"]
series: "Hadoop 3.5.0 运维"
---

> 整理自 Apache Hadoop 官方文档（hadoop.apache.org，r3.5.0 DistCp Guide / HdfsSnapshots / hadoop-aws / hdfs-default / mapred-default）与 rel/release-3.5.0 源码，整理日期 2026-12-08。02 篇给了单集群端口矩阵、07 篇把 distcp 列为"跨集群迁移候选"、09 篇给了配额与审计——本篇按**迁移全流程**展开：命令语义 → 增量 → 网络 → 带宽 → 校验切换。凡 3.5.0 特有行为未逐一核实的均标"需查证"。
>
> **本系列**：[01 部署与 HA](/posts/hadoop-01-deploy-ops/) · [02 网络与防火墙](/posts/hadoop-02-network-firewall/) · [03 上 Kubernetes](/posts/hadoop-03-kubernetes/) · [04 HDFS 故障排查](/posts/hadoop-04-hdfs-troubleshooting/) · [05 YARN 深度运维](/posts/hadoop-05-yarn-deep-ops/) · [06 NameNode 元数据](/posts/hadoop-06-nn-metadata/) · [07 存储进阶](/posts/hadoop-07-storage-advanced/) · [08 监控落地](/posts/hadoop-08-monitoring/) · [09 配额权限审计](/posts/hadoop-09-quota-acl-audit/) · **10 DistCp 迁移实战（本篇）**

---

## 0. 一句话结论

DistCp 是**跑在 YARN 上的 MapReduce 作业**（只含 map、0 reduce），它的坑全部来自这一点：带宽 = map 数 × 每 map 限速、网络 = 运行侧每个 NM 到两侧集群、增量 = `-update` 的幂等语义而非同步、跨版本 = checksum 算法差异让增量失灵。把这些想清楚，迁移就是"分批 → 增量 → 校验 → rename 切换"的节奏问题。

## 1. 执行模型：一个跑在 YARN 上的 MR 作业

**先澄清一个流传很广的说法**：网上常讲 3.x 有 internal/inline 实现、可用 `-usemapreduce` 切换——**3.5.0 源码与官方文档中均不存在**（`DistCpOptionSwitch` 全部 28 个 CLI 选项无此开关，`DistCp.java` 的 `createAndSubmitJob()` 无条件提交 MR 作业）。3.5.0 的 distcp 就是一个普通 MR 作业。

三个组件：

| 组件 | 职责 | 关键事实 |
|---|---|---|
| DistCp Driver | 解析参数、组装 Options、提交 MR 作业 | 走 YARN 队列，05 篇队列语义直接适用 |
| Copy-listing Generator | 递归源路径 → SequenceFile | 写到**目标集群** job FS 的 `_distcp` 目录，临时文件前缀 `._WIP_`；默认 SimpleCopyListing |
| CopyMapper / CopyCommitter | map 执行拷贝，committer 收尾 | map 数 = `-m` 或**默认 20**，与文件数无关（新实现不在 listing 阶段过滤可跳过文件） |

由此推论三个资源事实：

1. **map 跑在运行侧集群的 NM 上**，占运行侧 YARN 资源——大迁移先看队列余量（05 篇 §2）
2. **客户端只做提交**，不搬数据——但 listing 阶段路径数极大时客户端 OOM（§7.5）
3. **`-async` 提交即返回**，Job-id 落日志——长迁移脚本化必备

## 2. 命令速查与核心参数

```bash
# 基本形态：跨集群拷贝
hadoop distcp hdfs://nn1:8020/foo/bar hdfs://nn2:8020/bar/foo
# 源清单文件（每行一个 fully qualified URI）
hadoop distcp -f hdfs://nn1:8020/srclist hdfs://nn2:8020/bar/foo
# 生产形态：队列 + 堆 + 关闭推测执行 + 限速（参数见 §7）
hadoop distcp -Dmapreduce.job.queuename=etl -Dmapreduce.map.memory.mb=2048 \
  -Dmapreduce.map.java.opts=-Xmx1536m -Dmapreduce.map.speculative=false \
  -m 200 -bandwidth 30 hdfs://src/... hdfs://dst/...
```

核心参数速查（✅ 逐条对过 r3.5.0 文档与源码）：

| 参数 | 语义与默认 |
|---|---|
| `-m` | 最大 map 数，**默认 20**；文件是最小工作单元，map 数 > 文件数无收益 |
| `-bandwidth` | **每 map** 带宽上限 MB/s（源码默认 `DEFAULT_BANDWIDTH_MB=100`，文档未写）；限速不精确，趋于目标值 |
| `-update` | 只拷"目标不存在或与源不同"；差异判定 = size / blocksize / checksum 任一不同；**官方明言 "this is not a sync operation"**；与 `-overwrite` 互斥 |
| `-overwrite` | 覆盖目标；map 失败且无 `-i` 时，**该 split 内全部文件重拷** |
| `-append` | 同名文件源更长且**共同前缀 checksum 匹配**时只追加差异；仅与 `-update` 且不带 `-skipcrccheck` 合法 |
| `-p[rbugpcaxte]` | r副本 b块大小 u用户 g组 p权限 c校验类型 aACL xXAttr t时间戳 eEC策略；**无参数默认保留 r,b,u,g,p,c,t**；`-pr` 仅在两侧都非 EC 时合法 |
| `-delete` | 删目标多出的文件；**仅与 -update/-overwrite 合用**；经 FS Shell 执行 → 走 trash |
| `-diff <old> <new>` | 快照 diff 增量（§4）；必须带 `-update`；与 `-delete`、`-rdiff` 互斥 |
| `-strategy` | `uniformsize`（默认，按字节均分）\| `dynamic`（work-stealing，chunk≈map 数 2~3 倍）；文档评价 dynamic "provides superior performance under most conditions" |
| `-atomic` / `-tmp` | 先拷临时位再原子 rename；tmp 必须在**目标集群**；与 -update/-overwrite/-delete 互斥 |
| `-i` | 忽略失败继续：统计更准、保留失败日志、失败 map 不会杀全作业 |
| `-log <dir>` | 每文件拷贝日志写为 map 输出 |
| `-numListstatusThreads` | listing 线程数，**上限 40，默认 1**（源码）；对象存储大目录必调 |
| `-filters` | 每行一个 java.util.regex，命中路径排除 |
| `-blocksperchunk` | 超大文件切块并行传、目标端 concat 重组；**前提：源 getBlockLocations + 目标 concat**；注意 HADOOP-17611（3.5.1 才修）：与 `-pt` 组合会错乱 mtime |
| `-direct` | 直接写目标路径，跳过 `._WIP_` + rename——对象存储推荐 |
| `-useiterator` | 单线程构建 listing 省客户端内存 |

**组合互斥矩阵**（源码 validate 层核实）：`-update` ✕ `-overwrite`；`-diff` ✕ `-delete`；`-diff` ✕ `-rdiff`；`-atomic` ✕ `-update/-overwrite/-delete/-xtrack`；`-append` 仅与 `-update` 且无 `-skipcrccheck`。

**路径语义陷阱（最易踩）**：`-update`/`-overwrite` 存在时，拷的是**源目录的内容**而非目录本身——

```bash
hadoop distcp -update hdfs://nn1/source/first hdfs://nn2/target
# 文件落在 target/1 而非 target/first/1 ！
```

首拷不带、增量续跑带，目标路径含义就变了。官方原话 "so users should use this carefully"——**首拷和每一轮增量保持参数完全一致**，别中途加 `-update`。

## 3. 幂等与增量：-update / -overwrite / -append

CopyMapper 判定"拷不拷"的 5 条规则（✅ 文档 Architecture 节）：

1. 目标不存在同名文件 → 拷
2. 同名但 size 不同 → 拷
3. 同名、size 同、checksum 不同且未 `-skipcrccheck` → 拷
4. 同名且 `-overwrite` → 拷
5. 同名、blocksize 不同且需保留 blocksize → 拷

由 2/3/5 三条推出增量作业的两个高频坑：

- **checksum 算法或 block size 两侧不一致 → 每一轮都判"不同" → 全量重拷**（跨版本场景见 §5.2）
- **`-p` 与 `-update` 同用时，仅当 size 也不同才会同步属性更新**（✅ 文档原文）——**元数据-only 的变更（chmod/chown）不会被增量传播**，迁移后要单独做元数据校验（§9）

**失败与重试语义**（迁移中断处置的依据）：

- map 失败重试时，除非 `-overwrite`，之前已成功的文件标 "skipped"——**续跑用 `-update` 重跑整条命令即可**，已一致文件被 skip
- map 失败 `mapreduce.map.maxattempts` 次（**默认 4**）后，**剩余全部 map 被杀**（除非 `-i`）——大迁移必带 `-i` 或把日志目录盯住
- **`mapreduce.map.speculative` 默认 true，推测执行下拷贝结果 undefined**——生产 distcp **必须显式 `-Dmapreduce.map.speculative=false`**（参数表里这条最值得写进 SOP）
- `-append` + 中断在半路的文件：前缀 checksum 不匹配 → 自动退化为整文件重拷，安全但费带宽

## 4. 快照 diff 增量：-diff / -rdiff 实操

PB 级迁移的增量首选，但前置条件苛刻（✅ 逐条来自文档 + DistCpSync 源码）：

1. 两侧都是 DistributedFileSystem（DFS 或 WebHdfs）
2. **只允许一个源目录**，且本身是 snapshottable 目录
3. 源端存在 old/new 两个快照
4. **目标端有同名 old 快照，且自创建后无 create/rename/delete**
5. 必须带 `-update`，与 `-delete` 互斥

操作序列：

```bash
hdfs dfsadmin -allowSnapshot /src/data
hdfs dfsadmin -allowSnapshot /dst/data
hdfs dfs -createSnapshot /src/data s1
hadoop distcp -update -p /src/data /dst/data        # 全量首拷
hdfs dfs -createSnapshot /src/data s2
hadoop distcp -update -diff s1 s2 /src/data /dst/data   # 增量
# 注意：跑完不会自动在目标建 s2，下一轮前手工 createSnapshot
```

**失败语义：没有 fallback**。`sync()` 返回 false 直接抛 "DistCp sync failed"——典型触发：目标自 old 快照后多了文件（误写了目标目录）。官方文档实验 1 的处置：手工删掉目标多出的文件才能重跑。删除侧按快照 diff 列表删、**不校验内容**；删除不存在的文件不报错。

两个已知坑：

- **HDFS-18045（open）**：snapshot diff + trash checkpoint 场景抛 DuplicateFileException（`.Trash/Current` 被 rename 后 diff 重列表旧名）。开着 trash 的集群用 `-diff` 增量要留意
- **`-rdiff` 是回滚机制**：两个快照都在**目标**上，把目标回退到 old 快照状态——切换预案里留这一手（§9.3）

快照 diff 报告符号（04 篇 §8.2 三件套的展开）：`+` 创建 `-` 删除 `M` 修改 `R` rename；rename 出 snapshottable 目录按删除报、从外进来按新建报。

## 5. 跨版本与兼容陷阱

### 5.1 协议选择

官方原则：源和目标必须运行同版本协议或向后兼容协议。跨 major 版本（如 1.x↔2.x）官方给的路是 **WebHDFS**：

```bash
hadoop distcp webhdfs://nn1:9870/foo hdfs://nn2:8020/foo
# swebhdfs:// 走 SSL；HttpFS 14000 也可作跨版本网关（02 篇端口表）
```

webhdfs 支持读写，distcp 可跑在源或目标任一侧。2.x↔3.x 的 `hdfs://` 直连兼容矩阵官方未给明文——**需查证**，稳妥写法：跨版本优先 webhdfs/httpfs，`hdfs://` 直连先在测试环境验证 wire compatibility。

### 5.2 checksum：2→3 最大的隐性坑

3.5.0 默认 `dfs.checksum.type=CRC32C`、`dfs.checksum.combine.mode=MD5MD5CRC`（✅ hdfs-default.xml）。2.x 默认 CRC32（需查证核对具体版本）。后果链：

```
两侧 checksum 算法不同
→ -update 每轮判"不同" → 增量失效、全量重拷
→ 或 -skipcrccheck 退化为 size+blocksize 比较（弱校验）
```

且 MD5MD5CRC 模式下**不同 block layout 的文件 checksum 不可比**——即使同算法，block size 不同也误判。对策：

1. 目标集群先用 `-p` 之外的口径统一 blocksize（或两侧一致化）再首拷
2. 或接受弱校验 + §9 的内容抽样补强
3. 注意 `-pc` 会把 checksum type 连同 block size 一起保留（源码：`preserve = BLOCKSIZE || CHECKSUMTYPE`）——把 2.x 的 CRC32 + 128MB 原样带进 3.x 是否想要，要想清楚

### 5.3 EC 与属性保留矩阵

- **HDFS-17376（3.4.2/3.5.0 已修）**：修复前，源是 EC 文件且不带 `-p` 时，目标建出 factor=1 的文件。老版本踩过这个坑的都懂——EC 源不带 `-p` 时副本数回退目标默认值（3.5.0 行为）
- `-pe` 保留 EC policy：仅当两侧都是 HDFS 且都支持 EC；**目标目录已挂 EC 策略时文件按目标策略写、源副本数被忽略**——07 篇 §3 的"先 setPolicy 再迁"在这里闭环
- `-pr` 任一侧 EC 即非法；EC 文件 replication 恒为 1
- 官方 EC 文档："Converting a file to a different EC policy requires rewriting its data; do this by copying the file (e.g. via distcp) rather than renaming it"——07 篇 §3.3 的理论依据在本篇落地

### 5.4 Kerberos 与 Federation

- `-tokenCacheFile` 存放 delegation tokens；`mapreduce.job.complete.cancel.delegation.tokens` 默认 true（token 被下游作业复用的长跑场景需设 false，distcp 实坑程度需查证）
- Kerberos 跨域信任（krb5.conf capaths）distcp 文档未覆盖——多集群 KDC 规划按 Hadoop SecureMode 文档，此处不展开（需查证）
- Federation 多命名空间：直接写全限定 URI `hdfs://ns1/...`；客户端统一视图用 `viewfs://clusterX` mount table，让迁移脚本不感知物理 NN
- **FedBalance（3.5.0 自带）**：`fedbalance submit <src> <target>` 联邦间搬迁专用，但有 3 个 open issue（HDFS-17948/17949/17950）——**观察名单**，生产先不用
- 前瞻：HDFS-16757 fast copy（跨命名空间同 DN 硬链接）仍 In Progress，未来提速方向

## 6. 网络路径与防火墙

官方原文的关键事实：**"each NodeManager can reach and communicate with both the source and destination file systems"**。

数据路径与元数据路径分开画：

```
数据面：运行侧每个 NM/DN ──读──> 源集群 DN :9866
                          ──写──> 目标集群 DN :9866
元数据面：运行侧 NM ──> 源 NN :8020、目标 NN :8020
提交面：提交客户端 ──> 运行侧 RM（只需一个点）
```

推论（**02 篇 §9.2 表"跨集群 distcp 通过专用网关，不直连 DN"这行的细化与修正**）：网关只是**提交点**，map 仍跑在 YARN NM 上——除非用 HttpFS/webhdfs 代理数据面（吞吐受限，§5.1），否则**运行侧全部 worker 节点需要对端 DN 网段 9866 的出站放行**。02 篇 §4.5 CLIENT 网段出站表在跨集群场景加一行：

| 方向 | 端口 | 用途 |
|---|---|---|
| 运行侧 worker → 对端 NN | 8020 | 元数据 |
| 运行侧 worker → 对端 DN | 9866 | 数据传输 |
| 运行侧 worker → 对端 NN | 9870（webhdfs）/ 14000（httpfs） | 网关模式可选 |
| 运行侧 worker → KDC | 88 | Kerberos |

对端反向不需要（webhdfs 双向模式除外）。目标集群是 03 篇 K8s 形态时，§3.5"客户端必须直连每个 DN"痛点复现——解法只有 hostNetwork 或 webhdfs/httpfs 网关（吞吐受限）。

## 7. 带宽与窗口治理

### 7.1 -bandwidth 的正确理解

**每 map** 限速：集群总出口带宽 ≈ `-m × -bandwidth`。规划公式：总预算 ÷ map 数 = 每 map 值。限速"tends towards the specified value"，不是精确令牌桶；**两端 DN 都吃流量**。30MB/s × 200 map = 6GB/s——比多数万兆集群（1.25GB/s）上限高，反推：万兆集群内网满速跑 200 map 时每 map 只分到 ~6MB/s，`-bandwidth` 设 30 根本不起约束作用，**真正的限速器是集群物理出口**。

### 7.2 小文件陷阱

**HDFS-17216（3.5.0 已修）**：小文件（略小于带宽×1s）时 throttle 从 1 秒后才开始、以单文件为单位限流 → **短文件没被限住直接打满带宽**。3.5.0 已修，修复后语义需查证——结论：小文件海 + `-bandwidth` 必须压测，不能信参数面。

### 7.3 与其他复制流量共存（07 篇排班表的 distcp 行）

07 篇 §4 已给 balancer 分时段策略；distcp 与 balancer / mover / EC 修复共用 DN 9866 复制带宽——**四类流量排班**：

| 时段 | balancer/mover | EC 修复 | distcp |
|---|---|---|---|
| 业务低峰 | 停 | 正常 | **大带宽窗口** |
| 业务高峰 | 停 | 正常 | 低带宽或停 |
| 迁移冲刺期 | 停 | 降 threshold | 独占 |

### 7.4 分批策略

- **大文件为主**：map 数上限 = 文件数，加 `-m` 无效 → `-blocksperchunk` 切块并行（注意 concat 前提 + HADOOP-17611 与 `-pt` 的 mtime 坑，3.5.0 未修）
- **小文件海**：map 轻松打满 → 瓶颈变 listing 阶段 NN 元数据 RPC 与每文件 pipeline 开销 → 06 篇小文件治理先行，或 `-useiterator`
- 按库表切批：`-f` 清单分片 + `-filters` 正则排除；多源路径**有重叠前缀直接 abort**，清单生成时去重

### 7.5 客户端 OOM

路径数极大（文档举例 100 万）时 listing 阶段 OOM：

```bash
export HADOOP_CLIENT_OPTS="-Xms64m -Xmx1024m"
```

与 06 篇小文件海联动——**迁移前先治小文件，OOM 问题解决一半**。

## 8. 目标是对象存储时（s3a）

冷备/分层到 S3/MinIO 的差异全清单（✅ hadoop-aws r3.5.0 文档）：

| 维度 | HDFS 目标 | s3a 目标 |
|---|---|---|
| `-atomic` | 可用（rename 慢） | **Avoid**——对象存储无原子目录 rename，"doesn't actually deliver what is promised" |
| `-append` / `-diff` / `-rdiff` | 可用 | **不支持** |
| CRC 校验 | 全量 | **不做**（无论 -skipcrccheck） |
| `-p` 属性 | 全保留 | 一般被忽略 |
| `-update` 比较 | checksum | **退化为 mtime+size**（`distcp.update.modification.time` 默认 true）；时钟偏移 → 漏拷/多拷 |
| 临时文件 | `._WIP_` + rename | 用 `-direct` 跳过 |

推荐姿势（官方示例）：

```bash
hadoop distcp -update -skipcrccheck -numListstatusThreads 40 \
  /user/alice/datasets s3a://alice-backup/datasets
```

- 凭据走 credential provider：`hadoop.security.credential.provider.path=jceks://hdfs@nn1:9001/user/backup/s3.jceks`
- 大文件 + 窄带宽 OOM：`fs.s3a.fast.upload.buffer=disk`（默认即 disk）+ `fs.s3a.buffer.dir`
- etag 陷阱：`fs.s3a.etag.checksum.enabled` 默认 false；**打开后 HDFS↔S3A distcp 失败**，除非 `-skipcrccheck`
- **同 bucket 内互拷仍走集群中转**（每字节下到 worker 再回桶）——冷备别用 distcp 做同桶搬移
- 网络路径：map 所在 NM 要同时可达源 NN/DN **和** S3 endpoint（出站 443）——02 篇防火墙矩阵加一行

一句话：**对象存储目标把 distcp 当"上传器"而非"同步器"，幂等语义自己用清单管**。

## 9. 校验与切换

### 9.1 三层校验

| 层 | 命令 | 口径提醒 |
|---|---|---|
| 计数 | `hdfs dfs -count [-q] [-h] <path>` | 输出 DIR_COUNT, FILE_COUNT, CONTENT_SIZE, PATHNAME，源目标比对 |
| 字节 | `hdfs dfs -du -s` | 09 篇 §1.2 口径：EC 物理占用与逻辑大小差异 |
| 内容抽样 | `hadoop fs -checksum` 分层抽样比对 | 全量 checksum 太贵（EC 文件还有 `dfs.checksum.ec.socket-timeout` 默认 3000ms）；官方推荐"cross-checks a listing of the source and destination" |

元数据一致性：`-p` 保留后 `hdfs dfs -ls` 比对权限/属主/时间戳，ACL 用 `getfacl` 抽样——**§3 的坑：元数据-only 变更不被 `-update` 传播，这层校验必须单独做**。

### 9.2 快照 diff 末次同步

停写（业务侧或 09 篇配额封写）→ 末次 `-update -diff s_n s_{n+1}` → 三层校验。前置条件与失败处置见 §4。

### 9.3 切换窗口 SOP

```bash
# 1. 停写
# 2. 末次增量
hadoop distcp -update -diff s5 s6 /src/data /dst/data
# 3. 三层校验（§9.1）
# 4. rename 切换
hdfs dfs -mv /dw/logs /dw/logs_old
hdfs dfs -mv /dw/logs_new /dw/logs
# 5. 观察期保留旧目录 ≥1 周
# 回滚 = 反向 rename + -rdiff（§4）
```

`-atomic` 提供"要么全出现要么不出现"，但超大目录 commit 期 rename 显著变慢（✅ 原文）——按目录分批时通常不用。

## 10. 实战案例

> 以下为公开最佳实践整理，非本站一手案例。

### 案例 A：PB 级数仓跨集群迁移（3.x → 3.x）

- **现象**：500TB / 2 亿文件整体搬家，首跑 listing OOM；增量窗口 `-update` 每轮重拷几十 GB
- **定位**：路径数 200 万 + HADOOP_CLIENT_OPTS 默认堆 → listing OOM（§7.5）；两侧 blocksize 不一致 + MD5MD5CRC 不可比 → `-update` 全判"不同"（§5.2）
- **处置**：按库表切批 `-f` 清单 + `-useiterator`；统一 blocksize；`-m 200 -bandwidth` 按夜间窗口给；三层校验后按分区 rename 切换
- **教训**：先定 blocksize/checksum 口径再开跑；首拷与增量参数保持完全一致（§2 路径语义陷阱）

### 案例 B：机房搬迁 + 2.x → 3.x 跨版本升级

- **现象**：webhdfs 通道吞吐只有 hdfs 直连的 1/3；`-pt` 保留的 timestamp 在目标乱掉；个别 EC 目录策略没生效
- **定位**：webhdfs 走 NN HTTP 单点（§6 网关模式取舍）；`-blocksperchunk` + `-pt` 踩 HADOOP-17611（3.5.1 才修）；EC 目录没挂策略 + 源文件带 EC（HDFS-17376 修复前行为，§5.3）
- **处置**：分两阶段——先同版本中转集群升级再跨机房；大文件不切块（或升 3.5.1）；目标目录先 setPolicy 再 `-pe` 校验
- **教训**：跨版本迁移把 checksum/属性保留矩阵列成清单逐项过

### 案例 C：HDFS → S3 冷备

- **现象**：`-update` 每轮把海量小文件当"已变更"重传；个别大文件 map OOM；`-atomic` 的 commit 卡 40 分钟
- **定位**：对象存储 checksum 不兼容 → mtime fallback + 时钟偏移（§8）；S3A buffer + 窄带宽 OOM；`-atomic` rename 慢（Avoid 场景）
- **处置**：`-skipcrccheck` + 校准时钟（NTP，办公网对时走内网闭环那套）；`fs.s3a.fast.upload.buffer=disk` + `-direct`；放弃 `-atomic` 改按分区 + 校验后 rename；`-numListstatusThreads 40`
- **教训**：对象存储目标把 distcp 当上传器，幂等语义自己用清单管

## 11. 迁移速查卡

| 阶段 | 关键动作 | 本篇章节 |
|---|---|---|
| 评估 | blocksize/checksum 口径、EC 策略映射、端口放行 | §5 §6 |
| 首拷 | 参数固定成脚本、`speculative=false`、队列与带宽申报 | §2 §7 |
| 增量 | `-update` 续跑或快照 `-diff`；目标别误写 | §3 §4 |
| 校验 | 计数/字节/抽样三层 + 元数据单独校验 | §9.1 |
| 切换 | 停写 → 末次增量 → rename → 观察期；回滚留 `-rdiff` | §9.3 |

**迁移检查清单**：

```
□ 两侧 blocksize / checksum 类型已核对（§5.2）
□ -Dmapreduce.map.speculative=false（§3）
□ -i 或日志监控 + 失败告警（§3）
□ 运行侧 worker → 对端 NN 8020 + DN 9866 放行（§6）
□ -m × -bandwidth 与物理出口对齐 + 与 balancer 排班（§7）
□ 小文件治理先行或 -useiterator + HADOOP_CLIENT_OPTS（§7.5）
□ 目标目录 EC 策略先 setPolicy 再 -pe（§5.3）
□ s3a 目标：-direct + -skipcrccheck + 时钟校准（§8）
□ 首拷与增量参数完全一致（§2）
□ 三层校验脚本就绪 + 元数据单独过（§9.1）
□ 回滚预案：反向 rename + -rdiff（§4）
```

## 附录：参考链接与需查证清单

| 主题 | URL |
|---|---|
| DistCp Guide | hadoop.apache.org/docs/r3.5.0/hadoop-distcp/DistCp.html |
| HDFS Snapshots | .../docs/r3.5.0/hadoop-project-dist/hadoop-hdfs/HdfsSnapshots.html |
| EC | .../docs/r3.5.0/hadoop-project-dist/hadoop-hdfs/HDFSErasureCoding.html |
| hadoop-aws | .../docs/r3.5.0/hadoop-aws/tools/hadoop-aws/index.html |
| ViewFs | .../docs/r3.5.0/hadoop-project-dist/hadoop-hdfs/ViewFs.html |

**需查证清单**（写作时一次性核实，正文已按"需查证"标注）：

1. 2.x 的 `dfs.checksum.type` 默认值与 2.x↔3.x hdfs 协议直连兼容矩阵
2. HDFS-17216 修复后小文件限流的具体语义
3. Kerberos 跨域信任与 distcp 组合的官方指引
4. `dfs.data.transfer.protection` 不一致时 DN↔DN 直传兼容性
5. FedBalance 生产可用性（HDFS-17948/17949/17950 open）
6. `hadoop fs -checksum` 命令官方文档化程度

*DistCp 语义与默认值均已对过 r3.5.0 文档与源码；JIRA 编号（HDFS-17376/17216/18045、HADOOP-17611）按 fixVersions 核实。*
