---
title: "Kubernetes v1.27 → v1.36 跨九版本升级完全指南"
date: 2026-11-26T09:00:00+08:00
draft: false
description: "跨 9 个小版本的升级路线图：逐版本破坏性变更与应对、P0/P1/P2 迁移项、kubeadm 单版本升级模板、etcd 快照回滚、升级后五类验证清单。cgroup v1 移除与 in-tree 云提供商删除是两道必过的坎。"
tags: ["Kubernetes", "kubeadm", "升级", "运维"]
---

| 项 | 值 |
|---|---|
| 当前版本 | v1.27.6 |
| 目标版本 | v1.36（2026 年 4 月发布） |
| 跨越版本 | 9 个小版本（1.28 → 1.36） |
| 预计工期 | 2-4 周（含测试验证） |
| 风险等级 | 高（跨大版本升级） |
| 适用对象 | kubeadm 自建的裸金属/虚拟机集群；托管集群见文末建议 |

> **截至 2026-12 版本状态**：1.37 已于 2026-08-26 发布（当前主线），1.38 预计 12 月 GA。
> 本文"逐版本升级"方法论对 1.37/1.38 同样适用，但两版的 API 变更与弃用清单需对照
> 官方 release notes 核对后补充。1.36 支持窗口到 2027-02-28（1.35 于 2026-12-28 进
> maintenance），升级窗口仍充裕，不必为赶新版本仓促操作。

cgroup v1 移除与 1.34 EOL 的时间线背景见
[2026 年底的 Kubernetes 盘点](/posts/gpu-ops-13-k8s-2026-year-end/)；
文中所有 `kubeadm certs renew` 相关操作的自动化版本见
[证书续期 operator 设计篇](/posts/kubeadm-cert-renewal-operator-design/)。

## 一、升级总览与核心原则

### 1.1 升级路径（铁律）

**必须逐版本升级，严禁跳版本：**

```text
v1.27 → v1.28 → v1.29 → v1.30 → v1.31 → v1.32 → v1.33 → v1.34 → v1.35 → v1.36
```

❌ 不允许 v1.27 → v1.30 这样的跳跃
✅ 每个版本升级完成后，验证集群稳定，再升下一个

逐版本不是保守，是回滚能力的代价：kubeadm 不支持官方降级，回滚靠 etcd 快照，
而快照只能回到**上一个版本**的状态。跳三个版本意味着中间没有可用的回滚点。

### 1.2 版本升级的三大铁律

| 铁律 | 说明 |
|---|---|
| **先 master 后 worker** | 控制平面永远先升级，API Server 可以比 kubelet 高 2 个小版本 |
| **版本偏差 ≤ 2** | kubelet 版本不能比 API Server 低超过 2 个版本，kube-proxy 同理 |
| **组件对齐** | kubeadm、kubectl、kubelet、kube-proxy 版本必须最终对齐 |

### 1.3 风险评估矩阵

| 风险项 | 影响等级 | 出现版本 |
|---|---|---|
| 内部云提供商代码移除 | 🔴 致命 | v1.29 禁用，v1.31 彻底删除 |
| CephFS/Ceph RBD in-tree 驱动移除 | 🔴 致命 | v1.28 移除 CephFS，v1.31 移除 Ceph RBD |
| cgroup v1 支持移除 | 🔴 致命 | v1.35 |
| Service externalIPs 废弃 | 🟡 中等 | v1.36 废弃（v1.43 移除） |
| gitRepo volume 移除 | 🟡 中等 | v1.36 |
| Endpoints API 废弃 | 🟡 中等 | v1.33 废弃（未移除） |
| 旧 API 版本持续移除 | 🟡 中等 | 每个版本都有 |
| Feature Gate 持续清理 | 🟢 低 | 每个版本都有 |

三个 🔴 的共同点是**它们不让集群慢慢变坏，而是让组件直接起不来或存储直接不可用**，
且都无法靠升级参数绕过——必须在升到对应版本**之前**完成迁移。

## 二、升级前准备清单

### 2.1 环境与信息采集

```bash
# ========== 1. 集群基本信息 ==========
kubectl version
kubectl get nodes -o wide
kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.nodeInfo.kubeletVersion}{"\t"}{.status.nodeInfo.containerRuntimeVersion}{"\n"}{end}'

# ========== 2. etcd 版本 ==========
kubectl -n kube-system exec -it etcd-$(hostname) -- etcdctl version

# ========== 3. 容器运行时 ==========
kubectl get nodes -o wide   # 确认 containerd 版本
crictl version

# ========== 4. cgroup 驱动（关键！v1.35 移除 v1 支持） ==========
# 在每个节点上执行
stat -fc %T /sys/fs/cgroup/
# 输出 "cgroup2fs" → cgroup v2 ✅
# 输出 "tmpfs" → cgroup v1 ❌ 必须迁移

# 检查 kubelet 配置
cat /var/lib/kubelet/config.yaml | grep cgroupDriver

# ========== 5. 操作系统版本 ==========
cat /etc/os-release
uname -r

# ========== 6. CNI 插件版本 ==========
kubectl get ds -n kube-system | grep -i -E "calico|cilium|flannel|weave"
kubectl get pods -n kube-system -o wide

# ========== 7. CSI 驱动 ==========
kubectl get csidrivers
kubectl get csinodes

# ========== 8. 存储类 ==========
kubectl get sc
kubectl get pv
kubectl get pvc -A

# ========== 9. 检查是否使用了 in-tree 云提供商 ==========
# 查看 kube-apiserver 启动参数
ps aux | grep kube-apiserver | grep cloud-provider
# 查看 kube-controller-manager 启动参数
ps aux | grep kube-controller-manager | grep cloud-provider
# 查看 kubelet 启动参数
ps aux | grep kubelet | grep cloud-provider

# ========== 10. 检查 Ceph 相关存储 ==========
kubectl get pv -o json | jq -r '.items[] | select(.spec.cephfs != null or .spec.rbd != null) | .metadata.name'
kubectl get sc -o json | jq -r '.items[] | select(.provisioner | test("ceph")) | .metadata.name + "\t" + .provisioner'
```

这份采集的输出要**存档**，它是升级后对比的基线（节点数、Pod 数、PV/PVC 数、
API 资源数），也是出问题时判断「升级前就这样还是升级后才这样」的唯一依据。

### 2.2 废弃 API 扫描（必做！）

```bash
# ========== 方法1：使用 kubent（推荐） ==========
# 安装
curl -sSL https://git.io/get-kubent | bash
# 运行扫描
kubent

# ========== 方法2：使用 pluto ==========
# 安装
brew install FairwindsOps/tap/pluto
# 扫描集群
pluto detect-all-in-cluster

# ========== 方法3：手动检查 ==========
# 检查是否使用了已废弃的 API 版本
kubectl get deploy,sts,ds -A -o jsonpath='{range .items[*]}{.apiVersion}{"\t"}{.metadata.namespace}{"\t"}{.metadata.name}{"\n"}{end}' | grep -v "apps/v1"

# 检查 Ingress 版本
kubectl get ingress -A -o jsonpath='{range .items[*]}{.apiVersion}{"\t"}{.metadata.namespace}{"\t"}{.metadata.name}{"\n"}{end}' | grep -v "networking.k8s.io/v1"

# 检查 flowcontrol 版本
kubectl get flowschemas,prioritylevelconfigurations -o jsonpath='{range .items[*]}{.apiVersion}{"\t"}{.metadata.name}{"\n"}{end}'

# 检查是否使用了 gitRepo volume
kubectl get pods -A -o json | jq -r '
  .items[] | select(.spec.volumes[]?.gitRepo != null) |
  "\(.metadata.namespace)/\(.metadata.name)"
'

# 检查是否使用了 service.spec.externalIPs
kubectl get svc -A -o json | jq -r '
  .items[] | select(.spec.externalIPs != null) |
  "\(.metadata.namespace)/\(.metadata.name): \(.spec.externalIPs)"
'
```

kubent 与 pluto 的输出格式随工具版本变化，扫描结果以「命中即处理」为原则，
不要依赖某个特定输出列；两者都扫不到自定义 controller 里硬编码的 API 版本，
那一类只能靠代码审查。

### 2.3 关键依赖版本兼容性检查

| 组件 | v1.27 最低要求 | v1.36 最低要求 | 需要升级？ |
|---|---|---|---|
| **etcd** | 3.5.x | 3.5.x（推荐 3.5.12+） | 检查补丁版本 |
| **containerd** | 1.6.x / 1.7.x | 1.7.x（推荐 2.x） | 1.6 已 EOL，必须升级 |
| **cgroup** | v1 或 v2 | **仅 v2** | ⚠️ v1 必须迁移 |
| **Linux 内核** | 3.10+ | 推荐 5.4+ | 检查 |
| **CoreDNS** | 1.10.x | 1.11.x+ | 随 kubeadm 升级 |
| **kube-proxy** | 与 kubelet 对齐 | 与 kubelet 对齐 | 随集群升级 |

### 2.4 etcd 备份（每次升级前必做）

```bash
# 备份 etcd
ETCDCTL_API=3 etcdctl snapshot save /backup/etcd-pre-upgrade-$(date +%Y%m%d-%H%M).db \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key

# 验证备份
ETCDCTL_API=3 etcdctl snapshot status /backup/etcd-pre-upgrade-*.db --write-out=table

# 备份所有 YAML 资源
kubectl get all -A -o yaml > /backup/all-resources-pre-upgrade.yaml
kubectl get pv,pvc -A -o yaml > /backup/storage-pre-upgrade.yaml
kubectl get secrets -A -o yaml > /backup/secrets-pre-upgrade.yaml
```

**备份不验证等于没备份。** `snapshot status` 必须跑且读输出（revision、total key 数合理），
否则恢复时才发现快照是坏的，就没有退路了。

> ⚠️ `secrets-pre-upgrade.yaml` 是**全集群私钥与凭据的明文导出**，密级等同 etcd 快照本身：
> 放在 0700 目录、纳入加密备份通道、恢复演练完成或升级稳定后按保留策略删除，
> 不要让它躺在共享网盘或镜像仓库里。

### 2.5 证书检查与续期

```bash
# 检查所有证书过期时间
kubeadm certs check-expiration

# 如果有证书即将过期（< 30天），先续期
kubeadm certs renew all
systemctl restart kubelet
```

**证书过期与升级叠加是最糟的组合**：升级过程要重启控制面组件，
如果某张证书恰好在升级窗口内过期，故障现象会指向升级而不是证书。
升级前先续期，把两个变量拆开。证书续期的自动化见
[operator 设计篇](/posts/kubeadm-cert-renewal-operator-design/)与
[使用维护篇](/posts/kubeadm-cert-renewal-operator-ops/)。

## 三、逐版本变更与破坏性变更详析

### v1.27 → v1.28（Planternetes）

**破坏性变更：**

| 变更 | 影响 | 应对措施 |
|---|---|---|
| CephFS in-tree 存储插件移除 | 使用 in-tree CephFS 的 PV 将无法工作 | 迁移到 CephFS CSI 驱动 |
| `kubectl version --short` 移除 | 脚本中使用 `--short` 会报错 | 移除 `--short` 参数 |
| EventedPLEG 回退到 Alpha | 如果启用了此 Feature Gate，需要移除 | 从 `--feature-gates` 中删除 |

**关键新特性：**

- Sidecar Containers（Alpha）
- Recovery from Non-Graceful Node Shutdown（GA）
- ValidatingAdmissionPolicy（Beta）

`--short` 的移除看似小事，实际会打断 CI 里所有解析 `kubectl version --short`
输出的脚本——这类「工具输出格式变更」是升级后最容易漏的回归点。

### v1.28 → v1.29（Mandala）

**破坏性变更：**

| 变更 | 影响 | 应对措施 |
|---|---|---|
| In-tree 云提供商代码禁用 | 使用 AWS/Azure/GCP/OpenStack in-tree 驱动将**失效** | ⚠️ 必须迁移到 out-of-tree cloud-controller-manager |
| `flowcontrol.apiserver.k8s.io/v1beta2` 移除 | 使用此 API 的客户端会报错 | 迁移到 `flowcontrol.apiserver.k8s.io/v1beta3` 或 `v1` |
| `RetroactiveDefaultStorageClass` Feature Gate 移除 | 已 GA，不需要此 Gate | 从配置中删除 |

**云提供商迁移检查（关键！）：**

```bash
# 检查当前是否使用 in-tree 云提供商
# 查看 kube-apiserver
grep "cloud-provider" /etc/kubernetes/manifests/kube-apiserver.yaml
# 查看 kube-controller-manager
grep "cloud-provider" /etc/kubernetes/manifests/kube-controller-manager.yaml

# 如果输出包含 --cloud-provider=aws/azure/gce/openstack
# 必须迁移到 out-of-tree 方案！
```

**云提供商迁移路径：**

| 云厂商 | In-tree（旧） | Out-of-tree（新） |
|---|---|---|
| AWS | `--cloud-provider=aws` | [cloud-provider-aws](https://github.com/kubernetes/cloud-provider-aws) + AWS EBS CSI Driver |
| Azure | `--cloud-provider=azure` | [cloud-provider-azure](https://github.com/kubernetes-sigs/cloud-provider-azure) + Azure Disk CSI Driver |
| GCP | `--cloud-provider=gce` | [cloud-provider-gcp](https://github.com/kubernetes/cloud-provider-gcp) + GCE PD CSI Driver |
| OpenStack | `--cloud-provider=openstack` | [cloud-provider-openstack](https://github.com/kubernetes/cloud-provider-openstack) |
| VMware vSphere | `--cloud-provider=vsphere` | [cloud-provider-vsphere](https://github.com/kubernetes/cloud-provider-vsphere) + vSphere CSI Driver |
| 无云/裸金属 | `--cloud-provider=""` | 无需迁移 ✅ |

> ⚠️ **如果你是裸金属/自建集群**，且 `--cloud-provider` 为空或未设置，则不受影响。

**关键新特性：**

- KMSv2（默认启用）
- Sidecar Containers（Beta）
- InPlacePodVerticalScaling（Beta）

### v1.29 → v1.30（Uwubernetes）

**破坏性变更：**

| 变更 | 影响 | 应对措施 |
|---|---|---|
| `IPTablesOwnershipCleanup` Feature Gate 移除 | 已 GA | 从配置中删除 |
| `flowcontrol.apiserver.k8s.io/v1beta3` 废弃 | 继续使用会有 Warning | 迁移到 `flowcontrol.apiserver.k8s.io/v1` |

**关键新特性：**

- Dynamic Resource Allocation 结构化参数（Alpha）
- Node Memory Swap（Beta）
- AppArmor fields（Beta，取代注解方式）
- CEL 在 ValidatingAdmissionPolicy 中的增强
- Contextual Logging（Beta）

**注意**：v1.30 是一个相对平稳的版本，破坏性变更较少——适合放在批量升级的中间做缓冲。

### v1.30 → v1.31（Elli）⚠️ 重大变更版本

**破坏性变更（高危！）：**

| 变更 | 影响 | 应对措施 |
|---|---|---|
| **In-tree 云提供商代码彻底删除** | 任何遗留的 in-tree 云提供商代码不再存在 | 必须在 v1.31 之前完成迁移 |
| **Ceph RBD in-tree 存储插件移除** | 使用 in-tree RBD 的 PV 将无法工作 | 迁移到 RBD CSI 驱动 |
| **CephFS in-tree 残留清理** | v1.28 已移除，此处彻底清理 | 确保已迁移 |
| `--keep-terminated-pod-volumes` 参数移除 | kubelet 不再接受此参数 | 从 kubelet 配置中删除 |
| RunOnce 模式移除 | kubelet 不再支持 RunOnce | 使用其他替代方案 |
| `kubectl exec` 必须使用 `--` 分隔符 | `kubectl exec pod cmd` 报错 | 改为 `kubectl exec pod -- cmd` |

**迁移 Ceph RBD（如果你的集群用了 Ceph）：**

```bash
# 1. 检查是否使用了 in-tree RBD
kubectl get pv -o json | jq -r '
  .items[] | select(.spec.rbd != null) |
  .metadata.name + "\t" + (.spec.rbd.monitors | join(","))
'

# 2. 如果有输出，需要迁移到 CSI 驱动
# 安装 RBD CSI 驱动
# https://github.com/ceph/ceph-csi

# 3. 创建新的 StorageClass 使用 CSI provisioner
# provisioner: rbd.csi.ceph.com

# 4. 逐步迁移 PV（需要数据迁移或快照恢复）
```

in-tree 到 CSI 的存储迁移是**数据面迁移**，不是改配置：旧 PV 的数据要靠快照或复制
搬到新 StorageClass 之下，业务侧要改 PVC 引用。这一步的工期常常被低估，
评估时按「存储容量 / 拷贝带宽 + 业务切换窗口」算，不要按「改几行 yaml」算。

**关键新特性：**

- AppArmor（GA）
- cgroup v1 进入维护模式（建议开始迁移到 v2）
- MutableAdmissionPolicy（GA）
- PersistentVolume 回收策略改进

### v1.31 → v1.32（Penelope）

**破坏性变更：**

| 变更 | 影响 | 应对措施 |
|---|---|---|
| 无重大破坏性变更 | - | - |
| `DisableNodeKubeProxyVersion` 特性回退 | 如果有相关配置，检查是否需要调整 | 确认 kubelet 配置 |

**关键新特性：**

- Custom Resource Field Selectors（GA）
- StatefulSet auto-remove PVC（GA）
- Dynamic Resource Allocation 持续增强
- ValidatingAdmissionPolicy 增强

**注意**：v1.32 是一个相对平稳的升级节点，适合在此版本做阶段性验证。

### v1.32 → v1.33（Octarine）

**破坏性变更：**

| 变更 | 影响 | 应对措施 |
|---|---|---|
| **Endpoints API 正式废弃** | 直接读写 `v1.Endpoints` 的代码会收到 Warning | 迁移到 EndpointSlice API |
| `JobPodFailurePolicy` Feature Gate 移除 | 已 GA | 从配置中删除 |
| `WatchFromStorageWithoutResourceVersion` 废弃 | 不能启用此 Flag | 从配置中删除 |
| `scheduler_scheduler_cache_size` 指标废弃 | 监控中如使用此指标需更新 | 改为 `scheduler_cache_size` |
| DRA ResourceClaim 上限从 32 → 256 | 向下回滚时需注意 | 记录，如需回滚需评估 |

**Endpoints → EndpointSlices 迁移：**

```bash
# 检查是否有代码/脚本直接操作 Endpoints
kubectl get endpoints -A | head -20

# EndpointSlices 是自动管理的，但如果有自定义 Controller 直接写 Endpoints
# 需要改为使用 EndpointSlice API
kubectl get endpointslices -A | head -20
```

指标改名（`scheduler_scheduler_cache_size` → `scheduler_cache_size`）是典型的
**监控静默失效**：大盘不会报错，只会变成 no data。升级后要把核心大盘逐个过一遍，
这类变更扫不出来，只能靠人看。

**关键新特性：**

- In-Place Pod Resize（Beta，含 InPlaceOrRecreate 模式）
- DRA API 增强
- Container Lifecycle Sleep Action 改进
- Namespace 删除流程改进

### v1.33 → v1.34（Of Wind & Will）

**破坏性变更：**

| 变更 | 影响 | 应对措施 |
|---|---|---|
| DRA kubelet gRPC API v1beta1 废弃 | 使用 DRA 的驱动需要更新 | 迁移到 v1 API |
| 无其他重大破坏性变更 | - | - |

**关键新特性：**

- **Swap 支持 GA**（LimitedSwap 模式）
- **DRA（动态资源分配）GA**
- PSI Metrics（Beta）
- ExternalJWTSigner gRPC API（Beta，默认启用）

DRA 在 1.34 GA 之后，GPU 之类设备调度的新集群可以直接按 DRA 设计，
存量 device plugin 集群不必抢迁移——两条路径在当前版本都受支持。

### v1.34 → v1.35（Timbernetes）⚠️ 重大变更版本

**破坏性变更（高危！）：**

| 变更 | 影响 | 应对措施 |
|---|---|---|
| **cgroup v1 支持彻底移除** | 使用 cgroup v1 的节点 kubelet 将**无法启动** | ⚠️ 所有节点必须切换到 cgroup v2 |
| IPVS kube-proxy 模式正式废弃 | 继续使用会有 Warning | 规划迁移到 iptables 或 nftables 模式 |
| containerd 1.x EOL | 旧版 containerd 不再支持 | 升级到 containerd 1.7+ 或 2.x |

**cgroup v1 → v2 迁移（必须在 v1.35 前完成）：**

```bash
# ========== 检查当前 cgroup 版本 ==========
stat -fc %T /sys/fs/cgroup/
# "cgroup2fs" = v2 ✅
# "tmpfs" = v1 ❌

# ========== 迁移到 cgroup v2（以 Ubuntu 22.04 / CentOS 8+ 为例） ==========

# Ubuntu/Debian
# 编辑 /etc/default/grub
GRUB_CMDLINE_LINUX_DEFAULT="systemd.unified_cgroup_hierarchy=1 cgroup_enable=memory swapaccount=1"
update-grub
reboot

# CentOS/RHEL 8+
# cgroup v2 默认已启用，确认：
cat /proc/cmdline | grep -o "systemd.unified_cgroup_hierarchy=[01]"
# 如果输出 =0，需要修改为 =1

# 验证迁移成功
stat -fc %T /sys/fs/cgroup/
# 应该输出 cgroup2fs

# ========== 确保 kubelet 使用 systemd 驱动 ==========
cat /var/lib/kubelet/config.yaml | grep cgroupDriver
# 应该输出: cgroupDriver: systemd

# ========== 确保 containerd 使用 systemd ==========
cat /etc/containerd/config.toml | grep SystemdCgroup
# 应该输出: SystemdCgroup = true
```

cgroup v2 迁移要**逐节点滚动**并观察：部分依赖 cgroup v1 路径的监控 agent、
老的 systemd 版本、以及某些 JDK 的容器感知行为在 v2 下表现不同。
迁移完一个节点观察一天，比一次全迁安全得多。

**关键新特性：**

- **In-Place Pod Resize（GA）**
- Node Declared Features
- Job Managed By（GA）
- 原生 Workload Identity

### v1.35 → v1.36（Haru）

**破坏性变更：**

| 变更 | 影响 | 应对措施 |
|---|---|---|
| **gitRepo volume 驱动移除** | 使用 `gitRepo` 类型 volume 的 Pod 将**无法创建** | 替换为 init container + emptyDir |
| **Service .spec.externalIPs 废弃** | 继续使用会收到 Warning（v1.43 移除） | 迁移到 LoadBalancer 或 Ingress |

**gitRepo volume 迁移：**

```yaml
# ❌ 旧方式（v1.36 移除）
volumes:
  - name: git-data
    gitRepo:
      repository: "https://github.com/example/repo"
      revision: "main"

# ✅ 新方式（init container + emptyDir）
initContainers:
  - name: git-clone
    image: alpine/git
    command: ["git", "clone", "https://github.com/example/repo", "/data"]
    volumeMounts:
      - name: git-data
        mountPath: /data
volumes:
  - name: git-data
    emptyDir: {}
```

gitRepo 除了被移除，本身也是安全反模式（kubelet 直接执行 git clone，
供应链无校验），替换成 init container 时可以顺带加上 commit  pinned 与镜像签名校验。

**Service externalIPs 迁移：**

```bash
# 检查哪些 Service 使用了 externalIPs
kubectl get svc -A -o json | jq -r '
  .items[] | select(.spec.externalIPs != null) |
  "\(.metadata.namespace)/\(.metadata.name): \(.spec.externalIPs)"
'
```

```yaml
# ❌ 旧方式（v1.36 废弃，v1.43 移除）
apiVersion: v1
kind: Service
spec:
  externalIPs:
    - 203.0.113.50

# ✅ 替代方案1：LoadBalancer 类型
apiVersion: v1
kind: Service
spec:
  type: LoadBalancer
  loadBalancerIP: 203.0.113.50  # 如果云厂商支持

# ✅ 替代方案2：Ingress + ExternalDNS
apiVersion: networking.k8s.io/v1
kind: Ingress
spec:
  rules:
    - host: app.example.com
    http:
      paths:
        - backend:
            service:
              name: my-svc
              port:
                number: 80
```

**关键新特性：**

- **User Namespaces（GA）** — 多租户安全里程碑
- SELinux Volume Labels（GA）
- HPA Scale-to-Zero（GA）
- Mutating Admission Policies
- Volume Group Snapshot

## 四、必须处理的迁移项（按优先级排序）

### 🔴 P0 — 不处理会导致集群崩溃

#### 4.1 cgroup v1 → v2 迁移

**影响版本**：v1.35+
**检查方法**：

```bash
stat -fc %T /sys/fs/cgroup/    # 每个节点都要检查
```

**迁移方法**：见上方 v1.35 章节
**验证**：kubelet 重启后正常运行

#### 4.2 In-tree 云提供商 → Out-of-tree 迁移

**影响版本**：v1.29 禁用，v1.31 彻底移除
**检查方法**：

```bash
grep "cloud-provider" /etc/kubernetes/manifests/kube-apiserver.yaml
grep "cloud-provider" /etc/kubernetes/manifests/kube-controller-manager.yaml
```

**迁移方法**：部署对应的 cloud-controller-manager DaemonSet，并在控制平面组件中设置 `--cloud-provider=external`
**裸金属集群**：如果未设置 cloud-provider，无需操作 ✅

#### 4.3 In-tree 存储插件 → CSI 迁移

**影响版本**：

- CephFS：v1.28 移除
- Ceph RBD：v1.31 移除
- 其他存储（AWS EBS/Azure Disk/GCE PD 等）：已在更早版本迁移到 CSI

**检查方法**：

```bash
# 检查 in-tree Ceph 使用
kubectl get pv -o json | jq '.items[] | select(.spec.cephfs != null or .spec.rbd != null) | .metadata.name'

# 检查所有 CSI 驱动状态
kubectl get csidrivers
```

### 🟡 P1 — 不处理会收到警告或未来版本会崩溃

#### 4.4 废弃 API 版本迁移

**每个版本都要检查，以下是完整的 API 迁移映射表：**

| 废弃 API | 替代 API | 移除版本 |
|---|---|---|
| `extensions/v1beta1` Deployment | `apps/v1` Deployment | v1.16 已移除 |
| `apps/v1beta1` / `apps/v1beta2` | `apps/v1` | v1.16 已移除 |
| `networking.k8s.io/v1beta1` Ingress | `networking.k8s.io/v1` Ingress | v1.22 已移除 |
| `flowcontrol.apiserver.k8s.io/v1beta1` | `v1beta3` 或 `v1` | v1.26 已移除 |
| `flowcontrol.apiserver.k8s.io/v1beta2` | `v1beta3` 或 `v1` | v1.29 移除 |
| `flowcontrol.apiserver.k8s.io/v1beta3` | `v1` | v1.32 移除 |
| `autoscaling/v2beta2` HPA | `autoscaling/v2` HPA | v1.26 移除 |
| `storage.k8s.io/v1beta1` CSIStorageCapacity | `storage.k8s.io/v1` | v1.27 移除 |
| `v1.Endpoints`（直接操作） | `EndpointSlice` | v1.33 废弃（未移除） |
| Service `.spec.externalIPs` | LoadBalancer / Ingress | v1.36 废弃（v1.43 移除） |

#### 4.5 gitRepo Volume 迁移

**影响版本**：v1.36
**检查方法**：

```bash
kubectl get pods -A -o json | jq '.items[] | select(.spec.volumes[]?.gitRepo != null) | "\(.metadata.namespace)/\(.metadata.name)"'
```

#### 4.6 Feature Gate 清理

**每次升级后，清理已经 GA 或移除的 Feature Gate：**

```bash
# 检查当前启用的 Feature Gates
grep "feature-gates" /etc/kubernetes/manifests/kube-apiserver.yaml
grep "feature-gates" /etc/kubernetes/manifests/kube-controller-manager.yaml
grep "feature-gates" /etc/kubernetes/manifests/kube-scheduler.yaml
cat /var/lib/kubelet/config.yaml | grep -A 20 featureGates
```

**需要从配置中移除的已 GA/已移除 Feature Gate（按版本）：**

| Feature Gate | 状态 | 移除版本 |
|---|---|---|
| `CSIStorageCapacity` | GA，移除 | v1.27+ |
| `DaemonSetUpdateSurge` | GA，移除 | v1.27+ |
| `EphemeralContainers` | GA，移除 | v1.27+ |
| `RetroactiveDefaultStorageClass` | GA，移除 | v1.29+ |
| `IPTablesOwnershipCleanup` | GA，移除 | v1.30+ |
| `JobPodFailurePolicy` | GA，移除 | v1.33+ |
| `WatchFromStorageWithoutResourceVersion` | 废弃 | v1.33+ |

留着已移除的 Feature Gate 不只是噪音：**kubelet 与控制面组件会对未知 gate 直接拒绝启动**，
这是升级后组件起不来的常见原因之一，排查时先 grep feature-gates。

### 🟢 P2 — 建议处理，提升安全性和可维护性

#### 4.7 containerd 版本升级

```bash
# 检查 containerd 版本
containerd --version

# v1.35+ 推荐 containerd 1.7.x 或 2.x
# containerd 1.6 已 EOL
```

#### 4.8 容器镜像仓库迁移确认

```bash
# 确认所有镜像不再使用 k8s.gcr.io
kubectl get pods -A -o jsonpath='{range .items[*]}{range .spec.containers[*]}{.image}{"\n"}{end}{end}' | grep "k8s.gcr.io"
# 如果有任何输出，替换为 registry.k8s.io
```

#### 4.9 kube-proxy 模式评估

```bash
# 检查当前 kube-proxy 模式
kubectl get cm kube-proxy -n kube-system -o yaml | grep mode

# 如果使用了 ipvs 模式，v1.35 开始正式废弃
# 建议规划迁移到 iptables 或 nftables
# 注意：更换模式需要重建 kube-proxy DaemonSet
```

## 五、etcd 与证书注意事项

### 5.1 etcd 版本兼容性

| K8s 版本 | etcd 最低版本 | etcd 推荐版本 |
|---|---|---|
| v1.27 | 3.5.7 | 3.5.9+ |
| v1.28-v1.30 | 3.5.9 | 3.5.12+ |
| v1.31-v1.33 | 3.5.12 | 3.5.15+ |
| v1.34-v1.36 | 3.5.15 | 3.5.17+ |

```bash
# 检查当前 etcd 版本
ETCDCTL_API=3 etcdctl --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  endpoint status --write-out=table
```

> kubeadm 升级时通常会自动升级 etcd 镜像，但需要确认 etcd 数据版本兼容。

### 5.2 证书续期策略

```bash
# 每次升级前检查证书
kubeadm certs check-expiration

# 如果有证书将在升级期间过期，提前续期
kubeadm certs renew all
systemctl restart kubelet
```

### 5.3 etcd 数据大小检查

```bash
# 检查 etcd 数据库大小
ETCDCTL_API=3 etcdctl --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  endpoint status --write-out=table | grep "DB SIZE"

# 如果 DB 超过 4GB，建议先压缩和碎片整理
ETCDCTL_API=3 etcdctl --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key \
  defrag
```

`defrag` 会**短暂阻塞该 etcd 成员**，多成员集群要逐个执行并确认 leader 稳定，
不要三个成员同时 defrag。

## 六、升级操作步骤（kubeadm 集群）

### 6.1 单版本升级模板（对每个版本重复执行）

以下以 v1.27.6 → v1.28.x 为例，后续版本重复此流程（Debian/Ubuntu 系；
Rocky/RHEL 系把 `apt-get install -y --allow-change-held-packages` 换成
`dnf install -y --disableexcludes=kubernetes`，其余步骤相同）：

```bash
# ==========================================
# 阶段一：升级第一个 Master 节点
# ==========================================

# 1. 升级 kubeadm
apt-get update
apt-get install -y --allow-change-held-packages kubeadm=1.28.x-*

# 2. 检查升级计划
kubeadm upgrade plan

# 3. 执行升级（只升级控制平面）
kubeadm upgrade apply v1.28.x

# 4. 驱逐 Master 节点上的 Pod
kubectl drain <master-node> --ignore-daemonsets --delete-emptydir-data

# 5. 升级 kubelet 和 kubectl
apt-get install -y --allow-change-held-packages kubelet=1.28.x-* kubectl=1.28.x-*
systemctl daemon-reload
systemctl restart kubelet

# 6. 恢复调度
kubectl uncordon <master-node>

# ==========================================
# 阶段二：升级其他 Master 节点
# ==========================================

# 1. 升级 kubeadm
apt-get install -y --allow-change-held-packages kubeadm=1.28.x-*

# 2. 升级节点（注意：不是 upgrade apply）
kubeadm upgrade node

# 3. drain → 升级 kubelet → uncordon
kubectl drain <other-master> --ignore-daemonsets --delete-emptydir-data
apt-get install -y --allow-change-held-packages kubelet=1.28.x-* kubectl=1.28.x-*
systemctl daemon-reload && systemctl restart kubelet
kubectl uncordon <other-master>

# ==========================================
# 阶段三：升级 Worker 节点
# ==========================================

# 在 Master 上驱逐 Worker
kubectl drain <worker-node> --ignore-daemonsets --delete-emptydir-data --force

# 在 Worker 节点上执行
apt-get install -y --allow-change-held-packages kubeadm=1.28.x-*
kubeadm upgrade node
apt-get install -y --allow-change-held-packages kubelet=1.28.x-*
systemctl daemon-reload && systemctl restart kubelet

# 在 Master 上恢复 Worker 调度
kubectl uncordon <worker-node>

# ==========================================
# 阶段四：验证
# ==========================================

kubectl get nodes
kubectl get pods -A | grep -v Running | grep -v Completed
kubectl get cs  # 或 kubectl get componentstatus（注意某些版本已废弃此命令）
```

drain 之前确认该节点上的业务有 PDB 且可调度余量足够；`--delete-emptydir-data`
会清空 emptyDir，跑着临时缓存的任务要确认能重建。

### 6.2 特殊版本升级检查点

在以下版本升级完成后，需要执行额外的验证和迁移操作：

| 升级到 | 额外操作 |
|---|---|
| **v1.29** | 确认云提供商已迁移到 out-of-tree；清理 flowcontrol v1beta2 |
| **v1.31** | 确认 Ceph RBD 已迁移到 CSI；确认 in-tree 云提供商已彻底清除 |
| **v1.32** | 阶段性全面验证；检查清理遗留 Feature Gates |
| **v1.33** | 检查 Endpoints 直接操作代码；更新监控指标名 |
| **v1.35** | **确认所有节点已切换到 cgroup v2**；确认 containerd 版本 |
| **v1.36** | 清理 gitRepo volume；评估 externalIPs 使用 |

### 6.3 推荐的分阶段升级策略

```text
阶段1（1-2天）：v1.27 → v1.28 → v1.29 → v1.30
    ↓ 全面验证（1天）
阶段2（1-2天）：v1.30 → v1.31 → v1.32
    ↓ 全面验证（1天），特别关注云提供商和存储迁移
阶段3（1-2天）：v1.32 → v1.33 → v1.34
    ↓ 全面验证（1天）
阶段4（1天）：v1.34 → v1.35（cgroup v2 确认！）
    ↓ 全面验证（1天）
阶段5（1天）：v1.35 → v1.36
    ↓ 最终验证
```

分批的原则是**把两个高危版本（v1.31、v1.35）各自放在独立批次的末尾**，
这样出问题时的回滚点恰好在高危变更之前，而不是夹在中间。

## 七、回滚方案

### 7.1 回滚原则

- **kubeadm 不支持官方降级**，回滚的唯一可靠方式是 **etcd 快照恢复**
- 因此：**每个版本升级前必须备份 etcd**
- Worker 节点可以在一定范围内版本偏差（kubelet 最多比 API Server 低 2 个版本）

### 7.2 etcd 恢复流程

```bash
# 1. 停止控制平面（移动 manifest 文件）
mv /etc/kubernetes/manifests/kube-apiserver.yaml /tmp/
mv /etc/kubernetes/manifests/kube-controller-manager.yaml /tmp/
mv /etc/kubernetes/manifests/kube-scheduler.yaml /tmp/
mv /etc/kubernetes/manifests/etcd.yaml /tmp/

# 2. 等待容器停止
sleep 30
# 确认
crictl ps | grep -E "kube-apiserver|etcd|controller|scheduler"

# 3. 删除当前 etcd 数据
rm -rf /var/lib/etcd

# 4. 恢复快照
ETCDCTL_API=3 etcdctl snapshot restore /backup/etcd-pre-upgrade.db \
  --data-dir=/var/lib/etcd

# 5. 降级 kubeadm/kubelet/kubectl 到目标版本
apt-get install -y --allow-change-held-packages \
  kubeadm=<target-version> kubelet=<target-version> kubectl=<target-version>

# 6. 恢复 manifest 文件
mv /tmp/kube-apiserver.yaml /etc/kubernetes/manifests/
mv /tmp/kube-controller-manager.yaml /etc/kubernetes/manifests/
mv /tmp/kube-scheduler.yaml /etc/kubernetes/manifests/
mv /tmp/etcd.yaml /etc/kubernetes/manifests/

# 7. 等待控制平面恢复
kubectl get nodes
kubectl get pods -A
```

> ⚠️ 第 3 步 `rm -rf /var/lib/etcd` 是不可逆的。执行前必须确认第 4 步要用的快照
> 已经通过 `snapshot status` 验证、且文件完整（大小非零、拷贝校验和一致）。
> 多成员集群要**所有成员**都执行恢复，单独恢复一个成员会造成集群分裂。

### 7.3 回滚时间窗口

| 阶段 | 可回滚性 | 方式 |
|---|---|---|
| 只升级了 kubeadm，未 upgrade apply | ✅ 简单 | 降级 kubeadm |
| 执行了 upgrade apply，未升级 kubelet | ✅ 可行 | etcd 恢复 + 降级组件 |
| 升级了 kubelet 并运行了一段时间 | ⚠️ 复杂 | etcd 恢复 + 所有节点降级 |
| 数据层面发生了不兼容变更 | 🔴 困难 | 可能丢失升级期间的数据变更 |

这张表是升级节奏的真正依据：**在每个阶段停留的时间越长，回滚成本越高**。
所以验证窗口要设上限（比如 24 小时），通过了就继续，不通过就立刻回滚，
最怕的是「先跑一周看看」——一周后的回滚等于丢一周数据。

## 八、升级后验证清单

### 8.1 基础验证

```bash
# ========== 节点状态 ==========
kubectl get nodes -o wide
# 所有节点 Ready，版本正确

# ========== 系统 Pod ==========
kubectl get pods -n kube-system
# 所有 Pod Running 或 Completed

# ========== 集群组件健康 ==========
kubectl get --raw /healthz
kubectl get --raw /healthz/etcd
kubectl get --raw /healthz/ping

# ========== API 资源 ==========
kubectl api-resources | wc -l
kubectl api-versions

# ========== CoreDNS ==========
kubectl run dns-test --image=busybox:1.36 --rm -it --restart=Never -- nslookup kubernetes.default
```

### 8.2 网络验证

```bash
# ========== Service 连通性 ==========
kubectl run net-test --image=busybox:1.36 --rm -it --restart=Never -- wget -qO- http://<svc-name>:<port>/health

# ========== NetworkPolicy ==========
kubectl get networkpolicies -A

# ========== Ingress ==========
kubectl get ingress -A
# 测试 Ingress 路由是否正常
```

### 8.3 存储验证

```bash
# ========== PV/PVC 状态 ==========
kubectl get pv
kubectl get pvc -A
# 所有 PV/PVC 状态为 Bound

# ========== 动态供给测试 ==========
kubectl apply -f - <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: upgrade-test-pvc
spec:
  accessModes: [ReadWriteOnce]
  storageClassName: <your-default-sc>
  resources:
    requests:
      storage: 1Gi
EOF
kubectl get pvc upgrade-test-pvc
kubectl delete pvc upgrade-test-pvc
```

### 8.4 工作负载验证

```bash
# ========== Deployment 滚动更新测试 ==========
kubectl create deployment upgrade-test --image=nginx:1.25 --replicas=3
kubectl rollout status deployment/upgrade-test
kubectl set image deployment/upgrade-test nginx=nginx:1.26
kubectl rollout status deployment/upgrade-test
kubectl delete deployment upgrade-test

# ========== HPA ==========
kubectl get hpa -A

# ========== CronJob ==========
kubectl get cronjobs -A
```

### 8.5 安全验证

```bash
# ========== RBAC ==========
kubectl auth can-i --list --as=system:serviceaccount:kube-system:default

# ========== PSA ==========
kubectl get ns -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.metadata.labels.pod-security\.kubernetes\.io/enforce}{"\n"}{end}'

# ========== 证书有效期 ==========
kubeadm certs check-expiration
```

验证清单要和 2.1 采集的基线逐项对比：节点数、Pod 数、PV/PVC 数、
`api-resources` 行数。数字对不上比某个功能报错更早暴露问题。

## 附录：各版本关键特性速查表

| 版本 | 代号 | 发布时间 | 重大移除/变更 | 关键 GA 特性 |
|---|---|---|---|---|
| **v1.28** | Planternetes | 2023.08 | CephFS in-tree 移除 | Non-Graceful Node Shutdown Recovery |
| **v1.29** | Mandala | 2023.12 | ⚠️ In-tree 云提供商禁用；flowcontrol v1beta2 移除 | KMSv2 默认启用 |
| **v1.30** | Uwubernetes | 2024.04 | 相对平稳 | AppArmor fields（Beta） |
| **v1.31** | Elli | 2024.08 | ⚠️ In-tree 云提供商删除；Ceph RBD 移除 | AppArmor（GA） |
| **v1.32** | Penelope | 2024.12 | 相对平稳 | CRD Field Selectors（GA） |
| **v1.33** | Octarine | 2025.04 | Endpoints API 废弃 | In-Place Pod Resize（Beta） |
| **v1.34** | Of Wind & Will | 2025.08 | DRA gRPC v1beta1 废弃 | Swap（GA）；DRA（GA） |
| **v1.35** | Timbernetes | 2025.12 | ⚠️ **cgroup v1 移除** | In-Place Pod Resize（GA） |
| **v1.36** | Haru | 2026.04 | gitRepo 移除；externalIPs 废弃 | User Namespaces（GA）；HPA Scale-to-Zero（GA） |

## 附录：升级时间估算参考

| 阶段 | 预估时间 | 说明 |
|---|---|---|
| 升级前准备（信息采集 + API 扫描 + 备份） | 1-2 天 | 含编写迁移脚本 |
| 废弃 API 迁移 + 存储迁移 + cgroup 迁移 | 3-5 天 | 取决于集群复杂度 |
| 测试环境全链路升级演练 | 2-3 天 | 从 v1.27 一路升到 v1.36 |
| 生产环境升级执行 | 5-9 天 | 每 2-3 个版本一批，含验证 |
| 升级后观察与收尾 | 2-3 天 | 监控告警、性能基线对比 |
| **总计** | **2-4 周** | 不含业务侧改造 |

## 附录：推荐工具清单

| 工具 | 用途 | 安装 |
|---|---|---|
| **kubent** | 废弃 API 扫描 | `curl -sSL https://git.io/get-kubent \| bash` |
| **pluto** | 废弃 API 检测 | `brew install FairwindsOps/tap/pluto` |
| **kubectl-convert** | API 版本转换 | `curl -LO "https://dl.k8s.io/release/$(curl -L -s https://dl.k8s.io/release/stable.txt)/bin/linux/amd64/kubectl-convert"` |
| **kubeadm** | 集群升级 | apt/yum 安装 |
| **etcdctl** | etcd 管理 | 随 etcd 安装 |

## 最后建议

1. 一定要在**测试环境**先完整走一遍 v1.27 → v1.36 的升级流程
2. 每个版本升级后**验证充分**再继续下一个版本
3. **etcd 备份**是生命线，每次操作前都要做
4. 如果是**托管集群**（EKS/GKE/AKS），云厂商会处理控制平面升级，
   你只需关注 worker 节点和工作负载兼容性——本文的二、四、八章仍然适用，
   六、七章换成云厂商的升级窗口流程
5. 考虑使用 **KubeVela / ArgoCD / Flux** 等 GitOps 工具管理升级过程中的 YAML 变更
