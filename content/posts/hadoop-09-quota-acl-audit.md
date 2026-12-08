---
title: "Hadoop 3.5.0（09）：配额、权限与审计——多租户下的 HDFS 治理"
date: 2026-12-08T12:50:00+08:00
draft: false
description: "四种配额与超限 SOP、误设 0 事故复盘、EC 口径、POSIX 权限与 default ACL 批量治理、proxy user、Kerberos 数据面、audit log 通路与量估算、Ranger 选型判断、trash 生产策略。"
tags: ["Hadoop", "HDFS", "权限", "审计", "配额"]
series: "Hadoop 3.5.0 运维"
---

> 整理自官网 docs/r3.5.0（HDFS Quotas Guide、HDFS Permissions Guide、Superusers Guide、Trash 指南、hdfs-default.xml / core-default.xml / log4j.properties），整理日期 2026-12-08，版本基线 Hadoop 3.5.0。凡默认值与 3.5.0 原文未逐一比对的参数均标"默认值需查证"，文末集中给出核对清单。
>
> **本系列**：[01 部署、HA 与运维](/posts/hadoop-01-deploy-ops/) · [02 网络端口与防火墙矩阵](/posts/hadoop-02-network-firewall/) · [03 上 Kubernetes](/posts/hadoop-03-kubernetes/) · [04 HDFS 故障排查](/posts/hadoop-04-hdfs-troubleshooting/) · [05 YARN 深度运维](/posts/hadoop-05-yarn-deep-ops/) · [06 NN 内存与元数据](/posts/hadoop-06-nn-metadata/) · [07 存储进阶](/posts/hadoop-07-storage-advanced/) · 08 监控落地 · **09 配额、权限与审计（本篇）**
>
> 07 篇 §8 的候选清单里埋了这篇的伏笔。多租户治理四件套：**quota 管能占多少、permission 管谁能碰、audit 管谁干了什么、trash 管删错了怎么办**——01 篇 §9.1 只留了一行命令签名，本篇展开成能落地的操作手册。

---

## 1. 配额体系：四种配额与命令

### 1.1 四种配额对照表

| 配额类型 | 命令 | 计数对象 | 超限报错 |
|---|---|---|---|
| Name quota | `hdfs dfsadmin -setQuota <N> <dir>...` / `-clrQuota` | 子树内文件+目录**个数**（目录本身是否计入需查证） | `The NameSpace quota (directories and files) of directory /X is exceeded: quota=... file count=...` |
| Space quota | `hdfs dfsadmin -setSpaceQuota <quota> <dir>...` / `-clrSpaceQuota` | 子树**物理占用**：3 副本文件按 长度×副本数 计（1GB×3 计 3GB） | `The DiskSpace quota of /X is exceeded: quota = ... diskspace consumed = ...` |
| Storage type quota | `hdfs dfsadmin -setSpaceQuota <quota> -storageType <SSD\|DISK\|ARCHIVE\|RAM_DISK> <dir>...` | 按存储类型分别计物理占用（07 篇 §6 分层的配套） | 同上，报错带类型 |
| space & name 双设 | 同一目录两条命令都设 | 两个阈值独立生效 | 先到先报 |

三个关键语义：

1. **quota 是 inode 上的 XAttr**，设置/清除是 NN 内存+一次 editlog 事务的瞬时操作，不需要重启任何东西
2. `<dir>...` 支持一次多目录批量设置
3. **可以设得比当前用量小**——存量数据不动，但新写入全部被拒。这是"配额追认"型事故的根源（§2.3）

### 1.2 查看命令

```bash
# 四列：name quota/剩余 + space quota/剩余（-h 人性化）
hdfs dfs -count -q -h /user/hive/warehouse
hdfs dfs -count -v -h /user/hive/warehouse       # -v 输出全表头

# 逻辑 vs 物理两列（3.x 的 -du 输出：CONTENT_SIZE + 物理占用，含副本/EC，列语义需查证）
hdfs dfs -du -s -h /user/hive/warehouse

# NN WebUI Browse 页目录列表也带 quota 列，人肉排查够用

# 单位写法核对（写作本文时踩过的点：不带单位 = 字节，见 §2.3 事故）
hdfs dfsadmin -help setSpaceQuota
```

### 1.3 配额与 EC 的口径（需查证 3.5.0，方向确定）

- EC 文件的 space quota **按实际落盘计**：RS-6-3 下 1GB 逻辑文件计约 1.5GB；cell 凑不满的 padding 计入内部块。早期版本按逻辑长度计是 bug（HDFS-13056 系），3.x 已修
- 这与 07 篇 §8 的容量报账口径（EC 区 = 物理 × k/(k+m)）**对齐**：quota 数字、`-du` 物理列、容量预算三处说同一件事
- EC 文件的 name quota 仍只计 1 个文件（block group 不加名）——07 篇决策矩阵"EC 救 NN 内存 ✅✅"在 quota 侧同样成立
- storage type quota 对 EC 文件的分类型计数需查证

## 2. 配额超限实战

### 2.1 报错长什么样

```console
DSQuotaExceededException: The DiskSpace quota of /user/hive/warehouse/x
is exceeded: quota = 1099511627776 diskspace consumed = 1099511628001
```

一个高频误判：**Hive 作业报这个错的位置通常不在写数据时**——INSERT 的 map/reduce 都跑完了，在最后 move/commit 临时文件到目标分区时才撞 quota。表象像"作业莫名失败"，实为空间问题（排查时先看异常类名再定方向）。

### 2.2 紧急处置 SOP

```bash
# 1. 定位是哪个目录满（顶层逐个看；大集群用 06 篇 §4 的 oiv XML 离线聚合，不占 NN）
for d in $(hdfs dfs -ls / | grep -v '^Found' | awk '{print $NF}'); do
  hdfs dfs -count -q -h "$d"
done

# 2. 分流：真满（用量≈quota）还是配额追认（quota < 存量，§2.3）

# 3. 处置优先级：
#    用户自清 → 清回收站（trash 也占配额！§6.3）→ 临时 clrQuota + 工单留痕 → 提额
hdfs dfsadmin -clrSpaceQuota /user/hive/warehouse/x    # 事后必须补设并记录
```

### 2.3 误设 0 事故复盘（本篇必写案例）

现象：某棵目录树下所有写入突然报 `DSQuotaExceededException: quota = 0`。

根因二选一（都真实发生过）：

- 想设 10TB，敲了 `hdfs dfsadmin -setSpaceQuota 10` ——**不带单位 = 10 字节**
- 想撤销，敲了 `-setSpaceQuota 0` ——space quota 的 0 合法，且合法地毁掉整棵树的写入（name quota 的 0 是否被拒需查证）

处置一行：`hdfs dfsadmin -clrSpaceQuota <dir>` 即刻恢复，无需重启。

预防三条：**一律带单位**（`500g`、`1t`，先 `-help` 核对 3.5.0 的单位解析）；配额变更走双人复核；高危命令不进 Ansible 变量拼接（`-setSpaceQuota {{ size }}` 是事故温床）。

### 2.4 rename 撞 quota

`mv` 大目录进配额目录时按**整棵树**检查——源树 10TB、目标配额 8TB，整个 mv 直接失败。且 FsShell 的 rename 失败可能发生在中途（目录树部分搬完）——**mv 前先 `du -s` 目标树**，别赌。

## 3. POSIX 权限模型

### 3.1 底座四件套

| 机制 | 参数/命令 | 要点 |
|---|---|---|
| 鉴权开关 | `dfs.permissions.enabled`（默认 true，需查证） | "默认开"指**鉴权**开。Simple 模式下身份本身不可信（客户端可自称 `HADOOP_USER_NAME`）——权限是"防呆不防贼"，认证闭合靠 §5 Kerberos |
| umask | `fs.permissions.umask-mode`（默认 022，需查证） | 解释了为什么 mkdir 出来 755、写文件 644 |
| 超级用户 | NN 进程启动账号 + `dfs.permissions.superusergroup`（默认 supergroup，需查证） | 运维账号入组即全权；**别拿超级用户跑业务** |
| sticky bit | `hdfs dfs -chmod 1777 <dir>` | 目录上限制删除/改名只准属主——`/tmp` 类共享目录的标准姿势 |

组解析走 `hadoop.security.group.mapping`（默认 ShellBasedUnixGroupsMapping，类名需查证），LDAP 化改完后 `hdfs dfsadmin -refreshUserToGroupsMappings` 热生效（01 篇 §9.1 refresh 家族的又一员）。

### 3.2 新手第一大坑：忘 chown

超级用户（hdfs）建好目录树，业务作业一跑就 `Permission denied`——目录属主是 hdfs 不是业务账号。标准动作：

```bash
hdfs dfs -mkdir -p /user/team-a/work
hdfs dfs -chown -R team-a:team-a /user/team-a
```

### 3.3 ACL：POSIX 不够用时的正解

场景：bi 团队要只读 dw 库，audit 账号要读全 warehouse——POSIX 的"一个组一个属主"装不下。

```bash
hdfs dfs -getfacl /user/hive/warehouse/dw.db

# 给审计账号只读
hdfs dfs -setfacl -m user:audit:r-x /user/hive/warehouse/dw.db

# default ACL：子目录/新文件自动继承——批量治理的正解
hdfs dfs -setfacl -m default:user:audit:r-x /user/hive/warehouse/dw.db

# -R 存量回填（坑见 §3.4）
hdfs dfs -setfacl -R -m group:bi:r-x /user/hive/warehouse/dw.db
```

ACL 开关 `dfs.namenode.acls.enabled`（默认值需查证，3.x 印象为 true）。**default ACL 是本节最有价值的一条**：它解决"新建分区继承权限"问题，比每次人肉 `-R` 干净一个数量级。

### 3.4 `-R` 批量治理的三个坑

1. **-R 是 NN 逐 inode 写 editlog**：百万级目录一次 `chmod -R` = editlog 风暴 + checkpoint 压力（06 篇 §5 的语境）。低峰、分批
2. **-R 中途出错不停**：FsShell 聚合报错在尾部，跑完必须复核退出码 + 抽样 `getfacl`
3. **正解是 default ACL**：新数据自动继承；-R 只做一次存量回填，之后不再需要
4. 附送事故体：`chmod 777` 图省事放开后忘收——写进 checklist

## 4. 目录树权限规划（warehouse 多租户矩阵）

```
路径                             属主        模式       访问角色
/user/hive/warehouse/dw.db/      hive:hive   775+ACL   表由 Hive 元数据管，HDFS 管目录级门禁
/user/<team>/                    teamN:teamN 770       各团队工作区（sticky 可选）
/tmp/hive  /tmp/spark            hive/spark  1777      staging（§6.4 trash 策略）
/dw/raw/ → /dw/ods/ → /dw/dw/    管线账号     逐层收窄   ETL 写 ods，分析只读 dw
```

定位判断：**HDFS 权限是目录树粒度的粗粒度门禁**——列级/行级治理是 Hive/Ranger 的事（§7 Ranger 选型的边界就在这）。规划先画"目录 × 属主 × 模式 × 访问角色"矩阵，再落 ACL，顺序别反。

## 5. Kerberos 数据面（01 篇 §11 只讲部署，这里讲语义）

权限模型机制在开 Kerberos 后**不变**，变的是身份可信度与攻击面：

- Simple 模式：身份可伪造，HDFS 权限仅防误操作
- Kerberos 后：POSIX + ACL 才是真正的安全边界；block access token（`dfs.block.access.token.enable`，默认值需查证）防 DN 被直连盗读
- 数据传输保护 `dfs.data.transfer.protection`（02 篇 §7 的 Kerberos 端口表回链：端口不变、载荷加密）
- proxy user 在 Kerberos 下的语义变化：`hadoop.proxyuser.hive.hosts` 匹配的是 **principal 所在主机**——hosts 填短主机名、principal 用 FQDN 的不匹配是经典排障点（03 篇 K8s 下 Kerberos 复杂度的脚注语境）

proxy user 配置族（core-site.xml，配在 NN 侧）：

```xml
<property><name>hadoop.proxyuser.hive.hosts</name><value>hs2-01.example.com</value></property>
<property><name>hadoop.proxyuser.hive.groups</name><value>etl</value></property>
```

生效：`hdfs dfsadmin -refreshSuperUserGroupsConfiguration`。通配 `*` = 开超级通道，生产禁止。

## 6. audit log（本篇核心增量）

### 6.1 通路与开启

audit 走 NN 内部的 log4j logger（02 篇已证 3.5.0 是 log4j1 via Commons Logging，别写成 log4j2）：

```properties
# log4j.properties —— 出厂默认 hdfs.audit.logger 是 INFO,NullAppender（不落盘，需查证原文）
hdfs.audit.logger=INFO,audit
hdfs.audit.log.maxfilesize=256MB
hdfs.audit.log.maxbackupindex=20
# 出厂自带 audit appender 写 ${hadoop.log.dir}/hdfs-audit.log（appender key 需查证）
```

改完滚动重启 NN 生效。**高 op/s 集群先小流量灰度**：sync appender 吃 NN 线程，必要时换 AsyncAppender。

### 6.2 行格式与量估算

```
2026-12-08 11:02:33,456 allowed=true ugi=hive (auth:KERBEROS) ip=/10.0.0.21 cmd=delete src=/user/hive/warehouse/x/dt=20261208 dst=null perm=null proto=rpc
```

量估算公式（容量规划用）：**每个 NN 客户端 RPC 一行**——包括读！`getBlockLocations` 也记。约 200~300B/行，用 NN JMX RpcActivity 的 NumOps 折算：平均 1000 op/s ≈ **20GB/天/NN**。出厂 256MB×20 的滚动是下限，生产上独立盘 + 集中日志投递（接 08 篇日志治理）。

### 6.3 分析玩法（audit 是流水，oiv 是画像）

- `grep -c 'allowed=false'` → 权限错误率（ACL 配错的雷达）
- `cmd=delete` 留痕 → 合规审计（谁在什么时候删了什么）
- 按 ugi 聚合 → top 写入者、异常账号
- "30 天无 getBlockLocations 的目录" → **EC 迁移候选清单**（07 篇决策矩阵的冷数据判定从"猜"变成"证据"）

与 06 篇 §4 的分工：oiv 管**静态**元数据画像（哪堆了 800 万文件），audit 管**操作级**流水（谁干的）。两个都有，治理决策才有完整证据链。

## 7. Ranger 选型判断（只讲判断，不部署）

定位一句话：Ranger 不替代 POSIX，是 NN 授权链路上叠加的中心化 policy provider（插件属性 `dfs.namenode.inode.attributes.provider.class=RangerHdfsAuthorizer`，属性名与 Ranger 对 3.5.0 的兼容矩阵**需查证其 release notes**）。

**什么时候需要**：

1. chmod 客服负担大，租户需要自助改权限（策略集中 + 审批流）
2. 要与 Hive 列/行级策略联动（HDFS 路径策略单独上 Ranger 不划算，联动才值得）
3. 合规要求集中审计报表与权限变更留痕
4. 多组件（HDFS/Hive/Kafka/HBase）统一策略面

**什么时候不需要**：单团队数仓；Kerberos 还没落地（认证未稳先上授权中间层是倒序）；POSIX + default ACL 已满足。

本系列定位：给判断标准，部署留待集群规模化之后。

## 8. trash 机制与生产策略

### 8.1 语义与命令族

- `fs.trash.interval`（core-site.xml，分钟级，默认 0=关闭，需查证）+ `fs.trash.checkpoint.interval`（默认继承前者，需查证）
- 删除 → `/user/<user>/.Trash/Current/...`；NN 侧 emptier 线程按 checkpoint 间隔把 Current 滚成时间戳目录并清过期

```bash
hdfs dfs -rm <p>                 # 进 trash
hdfs dfs -rm -skipTrash <p>      # 真删（高危，等价 rm）
hdfs dfs -expunge                # 立即对当前用户做 checkpoint
hdfs dfs -expunge -immediate     # 3.2+：清所有用户 trash，需 hdfs 超级用户（存在性与语义需查证 3.5.0）
```

> `hdfs --trash` 子命令族：印象中 3.5 的 trash 管理入口仍是 `-expunge`，**未核实到不写**——以 HDFSCommands.html 为准。

### 8.2 trash 与 quota 的占用关系（本节最重要的坑）

trash 文件物理存在于 `/user/<user>/.Trash` 树下 → **计入 /user 树的配额与集群总容量**。

衍生经典事故：quota 满了让用户"自己删点东西腾空间"→ 用户 `hdfs dfs -rm` → 文件进了 trash → **空间一点没省**。正确腾空间姿势：`-skipTrash` 或让管理员 `-expunge`。若 `.Trash` 与业务树不同子树，业务子树配额不受影响（按 rename 语义理解）。

### 8.3 生产策略（诚实版）

`fs.trash.interval` 是**全局**的——HDFS 没有按目录开关 trash 的原语。"哪些开哪些关"的真实落地是三件套：

1. **全局开**（如 1440 = 1 天）
2. **staging/tmp 类高频临时目录靠作业路径显式 skipTrash**——Hive/Spark 清 staging 本就 skipTrash（04 篇 §9 案例 3 的僵尸文件巡检语境：trash 开启后 staging 反而堆垃圾）
3. `fs.protected.directories`（core-site，递归删除保护名单，默认值需查证）兜底关键目录

快照与 trash 的分工：快照是目录级"整个时间点回滚"（01 篇 `-allowSnapshot` 回链），trash 是文件级"误删后悔药"。**两者都占容量**——容量盘点时快照占用也要算（du 对 `.snapshot` 的统计口径需查证）。

## 9. 决策 checklist

```
□ 配额：warehouse 各子树 space quota 已设、一律带单位、变更双人复核
□ 配额监控：-count -q 剩余量进巡检（接 08 篇告警阈值）
□ 权限：目录树矩阵表先画后落；default ACL 优先于 -R
□ -R 批量：低峰分批 + 跑完复核 getfacl 抽样
□ proxy user：hosts 用与 principal 一致的主机名、禁 *
□ audit：logger 开启 + 日志量估算过 + allowed=false 告警接上
□ trash：全局开 + staging skipTrash + protected.directories 兜底
□ 容量盘点：trash + 快照占用都算进去
□ Ranger：按 §7 清单判断，不为上而上
```

## 10. 官方文档索引（r3.5.0）

| 主题 | 位置 |
|---|---|
| 配额 | HDFS Quotas Guide（01 篇 §13 已索引，本篇展开） |
| 权限/ACL | HDFS Permissions Guide |
| proxy user | Superusers Guide |
| trash | HDFS Trash 指南（core-default.xml：fs.trash.*） |
| audit | log4j.properties 模板（hdfs.audit.logger） |
| Ranger | Ranger 官方 release notes（3.5.0 兼容矩阵需查证） |

## 11. 需查证清单汇总（对照官网 r3.5.0 一次性核实）

`dfs.permissions.enabled` / `fs.permissions.umask-mode` / `dfs.permissions.superusergroup` / `dfs.namenode.acls.enabled` 默认值；name quota 0 的合法性；space quota 是否计 checksum 开销；EC 的 storage type quota 计数口径；`-du` 双列语义；`fs.trash.interval` / `fs.trash.checkpoint.interval` / `fs.protected.directories` 默认值；`-expunge -immediate` 语义；`hdfs --trash` 命令族是否存在；`hdfs.audit.logger` 出厂 appender key 与滚动参数默认值；Ranger 对 3.5.0 支持矩阵。

> 系列下一篇：[10 distcp 跨集群数据迁移实战](/posts/hadoop-10-distcp-migration/)（已发）。
