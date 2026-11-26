---
title: "Longhorn 运维交付手册：内核依赖、七类故障、调优与灾备"
date: 2026-11-26T14:00:00+08:00
draft: false
description: "Longhorn 生产运维的完整清单：v1/v2 两种数据引擎各自的内核版本与内核模块依赖（含一键检查脚本）、七类常见故障的排查路径、性能调优参数、节点维护五步、备份与跨集群灾备。"
tags: ["Longhorn", "存储", "Kubernetes", "运维", "内核"]
---

| 项 | 值 |
|---|---|
| 本文基线 | Longhorn v1.6.x（environment_check 以 v1.6.3 tag 为准） |
| Kubernetes | ≥ v1.25 |
| 数据引擎 | v1（iSCSI，默认）与 v2（SPDK）分别说明 |
| 适用场景 | 生产交付与日常运维 |

内核依赖是 Longhorn 交付里最容易翻车的部分——装完 open-iscsi 不等于内核侧就绪，
精简内核和自编译内核缺模块的症状又都很隐晦。第一节把两条引擎路线的内核要求写全，
其余各节是故障、调优、维护与灾备的操作清单。

根分区被 Longhorn 吃满后的迁移操作见
[Longhorn 把根分区吃到 80%：用磁盘逐出把 PVC 迁到独立数据盘](/posts/longhorn-root-disk-eviction/)；
训练场景下 Longhorn 与 JuiceFS/Lustre 的选型对比见
[GPU 集群运维（04）：存储](/posts/gpu-ops-04-storage/)。

## 一、安装部署阶段注意事项

### 1.1 必须安装的依赖

| 组件 | 说明 | 检查方式 |
|---|---|---|
| **open-iscsi** | Longhorn 核心依赖，iSCSI 协议挂载卷 | `systemctl status iscsid` |
| **nfs-common / nfs-client** | NFSv4 客户端，备份和 RWX 卷必须 | `dpkg -l \| grep nfs-common` |
| **bash, curl, grep, awk, blkid, lsblk, findmnt** | 基础 Shell 工具 | 逐个检查 |
| **cryptsetup + device-mapper** | 加密卷功能所需 | `which cryptsetup` |
| **Mount Propagation** | 必须启用，否则基础镜像无法工作 | 参考官方文档 |

**Ubuntu/Debian 安装示例：**

```bash
sudo apt-get install -y open-iscsi nfs-common bash curl grep awk blkid lsblk
sudo systemctl enable --now iscsid
```

**RHEL/CentOS 安装示例：**

```bash
sudo yum install -y iscsi-initiator-utils nfs-utils
sudo systemctl enable --now iscsid
```

**一键检查脚本**（用固定 tag，不要用 master 分支——脚本行为会随主干变化）：

```bash
curl -sSfL https://raw.githubusercontent.com/longhorn/longhorn/v1.6.3/scripts/environment_check.sh | bash
```

### 1.2 不能安装 / 需要避免的情况

| 禁忌项 | 原因及影响 |
|---|---|
| **禁用 Mount Propagation** | 会导致 Longhorn 基础镜像永久失效 |
| **multipathd 服务** | 多路径服务与 Longhorn 冲突，导致 PVC 挂载失败 |
| **极简 Linux 发行版** | 缺少 device-mapper 的精简发行版不受支持 |
| **btrfs / zfs 文件系统** | 不能作为 Longhorn 数据目录的底层文件系统，仅支持 ext4/XFS |
| **Docker 单容器 Rancher** | 不支持直接安装 Longhorn，需先部署 k3s/RKE2 真实集群 |

multipathd 这一条在交付现场特别常见：服务器厂商的 OS 镜像经常默认启用 multipath，
而它与 Longhorn 的设备路径管理直接冲突，症状是 PVC 挂载随机失败。

### 1.3 系统与内核要求

基础要求：

| 项目 | 要求 |
|---|---|
| Kubernetes 版本 | ≥ v1.25 |
| 容器运行时 | Docker v1.13+ 或 containerd v1.3.7+ |
| CPU 架构 | AMD64（需 SSE4.2）或 ARM64 |
| 文件系统 | ext4 或 XFS |
| 权限 | 所有工作负载需要 root 特权 |

#### 内核版本基线

两种数据引擎对内核的要求完全不同，先确定用哪种再对表：

| OS | 默认内核 | v1 引擎（iSCSI） | v2 引擎（SPDK） |
|---|---|---|---|
| Ubuntu 22.04 LTS | 5.15 | ✅ | ✅（配好 hugepages） |
| Ubuntu 24.04 LTS | 6.8 | ✅ | ✅ |
| Debian 12 | 6.1 | ✅ | ⚠️ 低于 6.7 基线 |
| Rocky / RHEL 9.x | 5.14 | ✅ | ⚠️ 低于 6.7 基线 |
| Rocky / RHEL 8.x | 4.18 | ✅（注意发行版支持窗口） | ❌ |

v2 引擎的内核基线（本文写作时 ≥ 6.7）随 Longhorn 与 SPDK 版本变化，
**以官方文档当期矩阵为准**；v1 引擎对内核版本相当宽容，
真正卡住交付的不是版本号，而是下面这些内核模块在不在。

#### 内核模块清单（v1 引擎）

| 模块 | 用途 | 检查 | 缺失症状 |
|---|---|---|---|
| `iscsi_tcp` / `libiscsi` / `scsi_transport_iscsi` | iSCSI initiator 传输，卷附加的数据通路 | `lsmod \| grep iscsi` | 卷 attach 失败，manager 日志报 iSCSI 连接错误 |
| `dm_mod` | device-mapper，块设备层 | `grep device-mapper /proc/misc` | 卷设备无法创建 |
| `dm_crypt` | 加密卷 | `lsmod \| grep dm_crypt` | 加密 PVC 挂载失败 |
| `ext4` / `xfs` | 数据目录与卷文件系统 | `grep -E 'ext4\|xfs' /proc/filesystems` | 格式化或挂载失败 |
| `nfs` | NFS 备份目标客户端 | `lsmod \| grep -E '^nfs'` | NFS 备份目标不可达 |

发行版默认内核这些全部内置或可自动加载。**真正会缺的是两类内核**：
云厂商的精简/容器优化镜像（常裁掉 iSCSI 与 dm-crypt），以及自编译内核
（config 没开全）。交付前对每批节点跑一遍下面的检查脚本，比事后排查便宜得多。

#### v2 引擎（SPDK）的内核侧要求

- 内核基线更高（见上表），且依赖 io_uring 作为 bdev 后端，极老内核不可用
- **hugepages 必须预留**，默认 2GiB：

```bash
# 运行时分配（2MiB 页 × 1024 = 2GiB）
sysctl -w vm.nr_hugepages=1024
# 持久化
echo 'vm.nr_hugepages=1024' | sudo tee /etc/sysctl.d/99-longhorn-hugepages.conf
```

运行时分配大页会因内存碎片失败（尤其节点已跑满业务之后），
**生产环境用内核启动参数预留更可靠**：
`default_hugepagesz=2M hugepagesz=2M hugepages=1024` 写进 GRUB 后重启。

#### 自编译内核的 config 检查项

```text
CONFIG_SCSI_ISCSI_ATTRS / CONFIG_ISCSI_TCP   # v1 数据通路
CONFIG_MD / CONFIG_DM_CRYPT                  # device-mapper 与加密卷
CONFIG_NFS_FS                                # NFS 备份目标
CONFIG_EXT4_FS / CONFIG_XFS_FS               # 数据文件系统
CONFIG_IO_URING / CONFIG_HUGETLB_PAGE        # v2 引擎
```

#### 节点内核依赖一键检查

```bash
#!/usr/bin/env bash
# longhorn-kernel-check.sh —— 交付前对每批节点跑一遍
echo "== 内核与发行版 =="
uname -r; . /etc/os-release; echo "$PRETTY_NAME"
echo "== iSCSI initiator =="
systemctl is-active iscsid
lsmod | grep -E 'iscsi_tcp|libiscsi|scsi_transport_iscsi' \
  || ls /sys/module/scsi_transport_iscsi 2>/dev/null || echo "  ⚠ 未见 iSCSI 模块"
echo "== device-mapper / dm-crypt =="
grep -q device-mapper /proc/misc && echo "  dm_mod OK" || echo "  ⚠ 无 device-mapper"
lsmod | grep -q dm_crypt && echo "  dm_crypt OK（模块）" || grep -q crypt /proc/crypto && echo "  crypt 支持存在"
echo "== 文件系统 =="
grep -E 'nodev\s+(ext4|xfs)|\s(ext4|xfs)$' /proc/filesystems || grep -E 'ext4|xfs' /proc/filesystems
echo "== NFS 客户端 =="
lsmod | grep -E '^nfs\b' || grep -qw nfs /proc/filesystems || echo "  ⚠ 无 NFS 支持"
echo "== hugepages（v2 引擎需要）=="
grep -E 'HugePages_Total|Hugepagesize' /proc/meminfo
echo "== mount propagation =="
awk '$6 ~ /shared/ {print "  shared 挂载存在:", $5; exit}' /proc/self/mountinfo
```

## 二、常见故障及排查

### 2.1 Volume 挂载/附加失败

**现象：** Pod 一直处于 `ContainerCreating`，PVC 无法挂载。

**常见原因：**

- Replicas 所在的节点不可用
- iSCSI/NVMe initiator 未在新节点上安装（扩容节点最常踩）
- Volume 已被附加到其他节点（Multi-Attach Error）
- multipathd 服务冲突

**排查步骤：**

```bash
# 1. 查看 Longhorn Manager 日志
kubectl logs -n longhorn-system -l app=longhorn-manager --tail=100

# 2. 查看卷的详细状态
kubectl get volumes.longhorn.io -n longhorn-system
kubectl describe volume <volume-name> -n longhorn-system

# 3. 检查引擎状态
kubectl get engines.longhorn.io -n longhorn-system

# 4. 检查 CSI 插件
kubectl get pods -n longhorn-system -l app=longhorn-csi-plugin
```

**multipathd 冲突解决：**

```bash
# 将 Longhorn 设备路径加入 multipath blacklist
# 编辑 /etc/multipath.conf
blacklist {
    devnode "^sd[a-z]"
}
# 或者直接禁用 multipathd
sudo systemctl stop multipathd
sudo systemctl disable multipathd
```

### 2.2 Replica 无法创建或重建

**现象：** 卷的副本数不足，`Replica Count` 低于期望值。

**常见原因：**

- 可用磁盘空间不足
- 节点调度被禁用
- 磁盘标签不匹配
- Engine 异常终止

**解决方案：**

```bash
# 检查磁盘可用空间
kubectl get nodes.longhorn.io -n longhorn-system -o yaml

# 检查节点调度状态
kubectl get nodes.longhorn.io -n longhorn-system

# 手动触发副本重建（如有必要）
# 通过 Longhorn UI → Volume → Actions → Update Replicas Count
```

副本重建卡住时先看**目标节点的磁盘余量**：Longhorn 的 Minimal Available
Percentage 默认 25%，磁盘用到 75% 以上就不再接受新副本，
症状是「重建一直排队」而不是报错。

### 2.3 Longhorn Manager CrashLoopBackOff

**常见原因：**

- 跨节点 Pod 通信被防火墙阻断
- DNS 解析失败（CoreDNS 问题）
- Webhook 不可访问
- Backing Image 驱逐导致 Manager 崩溃

**排查步骤：**

```bash
# 1. 查看 Manager Pod 日志
kubectl logs -n longhorn-system -l app=longhorn-manager --tail=200

# 2. 检查网络连通性
kubectl exec -n longhorn-system <manager-pod> -- ping <other-manager-pod-ip>

# 3. 检查 DNS 解析
kubectl exec -n longhorn-system <manager-pod> -- nslookup longhorn-backend

# 4. 检查防火墙规则（看 DROP/REJECT 命中，而不是宽泛地 grep 网段）
iptables -L -n -v | grep -E 'DROP|REJECT' | head -20
```

Longhorn 的节点间通信端口较多（engine/replica 数据端口、manager API、
webhook），防火墙策略按「longhorn-system 命名空间 Pod 网段互通」放行，
比逐个端口枚举更不容易漏。

### 2.4 RWX 卷挂载超时

**现象：** ReadWriteMany 卷连接超时，挂载失败。

**解决方案：**

```bash
# 在所有节点上禁用 Flannel 的 TX checksum offloading
ethtool -K flannel.1 tx-checksumming off

# 永久生效（systemd-networkd）：写入 networkd-dispatcher
cat > /etc/networkd-dispatcher/routable.d/disable-tx-offload.sh << 'EOF'
#!/bin/bash
ethtool -K flannel.1 tx-checksumming off
EOF
chmod +x /etc/networkd-dispatcher/routable.d/disable-tx-offload.sh
```

持久化方式随网络管理器而变：systemd-networkd 用上面的 networkd-dispatcher，
NetworkManager 用 `/etc/NetworkManager/dispatcher.d/`，
都没有的话放 rc.local 或写成 systemd oneshot unit。
**只做 `ethtool -K` 不持久化，节点重启后故障会复现**，这是这类修复最典型的返工点。

### 2.5 Live Migration 期间出现双活跃引擎

**现象：** 卷在线迁移时出现两个 active engines，存在数据一致性风险。

**处理：** 这是已知 Bug，建议升级到最新版本修复。如无法立即升级，通过 Longhorn UI 手动停止旧引擎。

### 2.6 RWX 加密卷在线扩容失败

**现象：** RWX 加密卷执行 live expansion 时失败，share manager resize 检查不通过。

**处理：** 需要先卸载卷再扩容，或者升级到修复了此问题的 Longhorn 版本。

### 2.7 备份后出现 I/O 错误

**现象：** 部分 Pod 在备份操作后出现 Input/Output Error。

**常见原因：** 大型多 Pod 卷（数 TB）在快照/备份期间可能触发 I/O 暂停。

**建议：** 将备份安排在业务低峰期执行，并监控备份期间的 I/O 延迟。

### 2.8 内核版本不匹配导致整节点卷挂死：为什么用户态操作全都无效

**现象**（一次真实交付事故）：节点内核版本与基线不匹配后，该节点上所有 PV 挂载失败、
已挂载的卷掉线。依次尝试重启 iscsid、logout 后重新 login、detach/attach 重新绑定、
卸载并重载 iSCSI 内核模块——**全部无效**。最后重启服务器，节点回到匹配的内核，
一切恢复正常。

**为什么用户态操作全部无效。** iSCSI 的数据通路在内核态
（`iscsi_tcp` / `libiscsi` / scsi transport / block 与 dm 层），`iscsid` 只是控制面。
内核版本不匹配时，坏的是内核里这套栈本身——模块与运行内核错位，
或该内核的 iSCSI 实现与用户态工具的接口不兼容。于是每个动作都在错误的地基上重盖房子：

| 尝试的动作 | 为什么无效 |
|---|---|
| 重启 iscsid | 只重启控制面守护进程，内核态的 iscsi 栈原样错位 |
| logout / 重新 login、re-attach | session 重建仍走错位的内核 iscsi 栈，同样失败 |
| rmmod + modprobe 重载模块 | 加载的仍是 `/lib/modules/$(uname -r)` 下那套不匹配的模块树，错位原样保留 |
| 重启节点 | **有效**——节点运行到匹配的内核，模块树、iscsid、内核栈三者版本对齐 |

最后一行起作用的不是「清掉了内核态残留」，是**版本对齐**。
理解这一点就能省下前面三步的排查时间。

**判定方法**（怀疑内核错位时第一时间做）：

```bash
uname -r                                              # 运行中的内核
ls /lib/modules/                                      # 磁盘上的模块树，是否含 uname -r 对应目录
ls /lib/modules/$(uname -r)/kernel/drivers/scsi/ | grep -i iscsi   # 模块文件在不在
dmesg -T | grep -iE 'disagrees about version|Unknown symbol|iscsi'
```

`dmesg` 里出现 `disagrees about version of symbol` 或 `Unknown symbol` 是
**模块与运行内核 ABI 错位的直接证据**，看到它就不用再试任何用户态操作了。

**处置**：让节点回到基线内核（重启到正确的 GRUB 项，或装回匹配的内核包）并重启节点；
恢复后确认 `uname -r` 与基线一致、`iscsiadm -m session` 能正常建立，再 uncordon 放回调度。

**根治**：

- 内核版本进基线表，与 Longhorn 版本、Kubernetes 版本并列为三要素
- 内核变更（升级、换内核、带内核的安全补丁）后**必须重启节点**；
  未重启的节点视为「内核状态不可信」，不进调度
- 节点准入检查加两项：`uname -r` 等于基线值；`/lib/modules/$(uname -r)` 存在且含 iSCSI 模块
- 交付现场禁止「只装内核不重启」的补丁流程——它把错位状态留到下一次随机故障爆发

## 三、性能调优

### 3.1 Data Locality（数据本地性）

| 模式 | 说明 | 建议场景 |
|---|---|---|
| **disabled** | 副本可放置在任何节点 | 高可用优先场景 |
| **best-effort** | 尽量在 workload 所在节点保留一个副本 | **推荐默认值**，平衡性能与可用性 |
| **strict-local** | 强制卷与本地副本在同一节点 | 对 I/O 延迟敏感的应用 |

**推荐配置：**

```yaml
# StorageClass 示例
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: longhorn-optimized
provisioner: driver.longhorn.io
parameters:
  numberOfReplicas: "2"
  dataLocality: "best-effort"
```

`strict-local` 要慎用：它把副本数锁成 1（本地唯一副本），节点故障即卷不可用，
换来的是零网络跳转的延迟。只有明确接受这个交换的应用才用。

### 3.2 副本数量建议

| 副本数 | 优点 | 缺点 | 建议 |
|---|---|---|---|
| **2** | 空间效率高，写入性能好 | 单点故障时无法容忍第二故障 | **大多数生产场景推荐** |
| **3** | 更高容错性 | 空间开销大，写入延迟增加 | 关键业务数据库 |

### 3.3 磁盘压力管理

| 设置项 | 默认值 | 建议 |
|---|---|---|
| **Minimal Available Percentage** | 25% | 保持默认或适当增加 |
| **Overprovisioning Percentage** | 200% | 使用专用磁盘可保持，使用系统盘建议降至 100% |
| **Storage Minimal Available Percentage** | 25% | 保持默认，防止磁盘被填满 |

### 3.4 网络优化

- 节点间存储网络建议 **≥ 10 Gbps**
- 使用 **专用网络** 隔离存储流量与业务流量
- 开启 **Jumbo Frames**（MTU 9000）提升大块传输效率
- 避免跨可用区/跨机房部署副本，否则延迟显著增加

Jumbo Frames 要**全路径一致**：节点网卡、交换机端口、以及中间任何一层都要 9000，
只改一端会得到比 1500 更差的结果（分片与丢包）。改完用存储网络内的
大包 ping 验证：`ping -M do -s 8972 <对端存储网 IP>`。

## 四、节点维护与升级

### 4.1 节点维护标准流程

![节点维护五步：Cordon 禁止调度并让 Longhorn 禁用该节点调度，等待副本迁移完成，Drain 驱逐 Pod，执行维护，Uncordon 恢复调度并自动重新平衡](/images/longhorn-node-maintenance.svg)

**关键命令：**

```bash
# 1. Cordon 节点
kubectl cordon <node-name>

# 2. 确认副本迁移进度（Longhorn UI 或 CLI）
kubectl get replicas.longhorn.io -n longhorn-system

# 3. Drain 节点
kubectl drain <node-name> --ignore-daemonsets --delete-emptydir-data

# 4. 维护完成后恢复
kubectl uncordon <node-name>
```

第 2 步是最容易被跳过的一步：cordon 之后 Longhorn 开始搬副本，
搬完之前 drain 会把正在提供读写的副本 Pod 驱逐掉，卷降级运行。
等 `replicas.longhorn.io` 里该节点的副本状态清空或重建完成再 drain。

### 4.2 Longhorn 升级注意事项

| 注意事项 | 说明 |
|---|---|
| **升级前备份** | 对所有关键卷创建完整备份 |
| **测试环境先验证** | 先在非生产环境测试升级流程 |
| **检查兼容性** | 确认 K8s 版本与新 Longhorn 版本兼容 |
| **已知 Bug** | 升级后可能存在卷迁移死锁（issue #7833），需关注 Release Notes |
| **V1→V2 引擎切换** | 需要额外规划，V2 引擎要求更高的内核版本和硬件配置（见 1.3） |

## 五、备份与灾备

### 5.1 备份目标配置

| 备份目标 | 推荐度 | 说明 |
|---|---|---|
| **S3 兼容对象存储** | ★★★★★ | 官方推荐，可靠性最高（AWS S3、MinIO、阿里云 OSS） |
| **NFS** | ★★★☆☆ | 可用但不推荐作为生产备份目标 |
| **CIFS/SMB** | ★★☆☆☆ | 仅用于测试环境 |

**MinIO 备份目标配置示例：**

```yaml
# Longhorn UI → Settings → Backup Target
# 或通过 Helm values:
defaultSettings:
  backupTarget: "s3://my-longhorn-backups@us-east-1/"
  backupTargetCredentialSecret: "minio-secret"
```

凭据走 Secret 引用（`backupTargetCredentialSecret`），AccessKey/SecretKey
不进 values 文件明文。

### 5.2 定期备份策略

```yaml
# RecurringJob 示例 - 每天凌晨 2 点备份
apiVersion: longhorn.io/v1beta2
kind: RecurringJob
metadata:
  name: daily-backup
  namespace: longhorn-system
spec:
  cron: "0 2 * * ?"
  task: "backup"
  groups:
    - default
  retain: 7
  concurrency: 2
```

`concurrency: 2` 控制同时进行的备份任务数：大卷多的集群调高会打满存储网络带宽，
与业务 I/O 抢资源；调低则备份窗口拉长。按存储网络余量定。

### 5.3 跨集群灾备（DR Volume）

![跨集群灾备拓扑：主集群生产卷定期备份到 S3，灾备集群以 DR 卷 standby 持续同步，故障时提升为 Active 恢复业务](/images/longhorn-dr-topology.svg)

**配置步骤：**

1. 两个集群都安装 Longhorn
2. 配置相同的备份目标（S3）
3. 主集群创建定期备份
4. 灾备集群选择备份 → "Create Disaster Recovery Volume"
5. 故障时，将 DR 卷提升为 Active 卷

## 六、日常运维检查清单

### 6.1 每日检查

- [ ] Longhorn UI 仪表板是否有告警事件
- [ ] 所有卷的 `State` 是否为 `attached` / `healthy`
- [ ] 副本数是否满足期望值
- [ ] 磁盘使用率是否超过 75%
- [ ] 备份任务是否成功完成

### 6.2 每周检查

- [ ] 清理过期快照（Snapshot），防止磁盘空间无限增长
- [ ] 检查节点资源使用（CPU/内存/磁盘 I/O）
- [ ] 审查 overprovisioning 使用率
- [ ] 验证备份可恢复性（抽样恢复测试）

### 6.3 每月检查

- [ ] 执行完整的灾难恢复演练
- [ ] 审查 Longhorn 版本是否有安全更新
- [ ] 检查存储增长趋势，规划扩容
- [ ] 审查并优化 StorageClass 参数

每周的「抽样恢复测试」是清单里唯一能证明备份有效的动作。
备份成功的事件只证明写出去了，不证明读得回来。

## 七、常用运维命令速查

```bash
# ===================== 状态查看 =====================
# 查看所有 Longhorn 卷
kubectl get volumes.longhorn.io -n longhorn-system

# 查看所有引擎状态
kubectl get engines.longhorn.io -n longhorn-system

# 查看所有副本状态
kubectl get replicas.longhorn.io -n longhorn-system

# 查看节点状态
kubectl get nodes.longhorn.io -n longhorn-system

# ===================== 日志排查 =====================
# Longhorn Manager 日志
kubectl logs -n longhorn-system -l app=longhorn-manager --tail=200

# CSI 插件日志
kubectl logs -n longhorn-system -l app=longhorn-csi-plugin --tail=200

# 特定引擎日志
kubectl logs -n longhorn-system <engine-pod-name> --tail=200

# ===================== 维护操作 =====================
# Cordon/Uncordon 节点
kubectl cordon <node-name>
kubectl uncordon <node-name>

# Drain 节点
kubectl drain <node-name> --ignore-daemonsets --delete-emptydir-data

# ===================== 诊断工具 =====================
# 生成诊断包（Longhorn UI → 点击 "Generate Support Bundle"）
# 或通过 CLI：
kubectl exec -n longhorn-system <longhorn-manager-pod> -- \
    longhorn-cli system info

# 环境检查（固定 tag，与 1.1 保持一致）
curl -sSfL https://raw.githubusercontent.com/longhorn/longhorn/v1.6.3/scripts/environment_check.sh | bash
```

## 八、生产环境关键配置建议总结

| 配置项 | 推荐值 | 说明 |
|---|---|---|
| 副本数 | **2** | 平衡可用性与存储效率 |
| Data Locality | **best-effort** | 性能与可用性最佳平衡 |
| 数据盘 | **独立 SSD/NVMe** | 不要使用系统根磁盘 |
| 备份目标 | **S3 兼容存储** | 最可靠的备份方案 |
| 节点数 | **≥ 3** | 保证高可用 |
| 网络带宽 | **≥ 10 Gbps** | 存储流量专用网络 |
| Overprovisioning | **100%~200%** | 根据实际磁盘使用调整 |
| 快照清理 | **定期清理** | 防止磁盘空间无限增长 |
| 备份频率 | **每日** | 关键业务数据每日备份 |

「数据盘独立」这一条和根分区迁移那篇是同一件事的两面：
交付时没独立数据盘的集群，后期都要做一次磁盘逐出迁移，
成本远高于装机时多挂一块盘。

## 参考资源

- [Longhorn 官方文档](https://longhorn.io/docs/latest/)
- [Longhorn 最佳实践](https://longhorn.io/docs/latest/best-practices/)
- [Longhorn 故障排查](https://longhorn.io/docs/latest/troubleshoot/troubleshooting/)
- [Longhorn GitHub](https://github.com/longhorn/longhorn)
- [Longhorn GitHub Wiki - Troubleshooting](https://github.com/longhorn/longhorn/wiki/Troubleshooting)
- [SUSE Storage 文档](https://documentation.suse.com/cloudnative/storage/1.11/en/)
- [Node Maintenance Guide - SUSE](https://documentation.suse.com/cloudnative/storage/1.11/en/troubleshooting-maintenance/maintenance.html)
