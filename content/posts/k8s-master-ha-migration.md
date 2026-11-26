---
title: "单 master 集群迁移三 master 高可用：方案、演练与事故复盘"
date: 2026-11-26T09:00:00+08:00
draft: false
description: "一次真实迁移的结构化示例：无 controlPlaneEndpoint 的单 master 集群如何引入 VIP、逐台加入新 master、滚动改指向并移除旧机器。含两轮演练抓到的 8 个坑、三次控制面中断事故的根因与处置、以及回流进流程的检查点与中止判据。"
tags: ["Kubernetes", "kubeadm", "高可用", "etcd", "迁移"]
---

文中 IP、域名、主机名均为示例值：公网 `203.0.113.10`（旧 master）、`203.0.113.66`（worker 公网）、
`203.0.113.22`（lab 节点）；内网 `10.0.0.0/16`，旧 master 私网 `10.0.0.6`，worker `10.0.0.61~63`、`10.0.0.29`，
VIP `10.0.0.100`，新 master `10.0.0.101~103`（master01~03）；域名 `example.com`。

相关：[v1.27 → v1.36 跨九版本升级指南](/posts/k8s-1-27-to-1-36-upgrade-guide/)讲版本跨越，
[证书续期 operator 设计篇](/posts/kubeadm-cert-renewal-operator-design/)讲证书自动化，
本文讲控制面拓扑变更——三篇覆盖 kubeadm 集群生命周期里最容易出事的三类操作。

## 一、迁移前现状

| 项目 | 现状 |
|---|---|
| 版本 | kubeadm v1.27.6，containerd 1.7.x，Ubuntu 22.04 |
| 拓扑 | 单 master（128C/1T 物理机）+ 4 worker |
| master 网络 | 双网卡：公网 `203.0.113.10/29`（bond0.2086）+ 私网 `10.0.0.6/16`（bond0.2144，与 worker 同网段） |
| etcd | stacked 静态 pod，数据 705MB，advertise 地址 = 公网 IP |
| controlPlaneEndpoint | 未配置。cluster-info、kube-proxy、所有节点 kubelet.conf 直连 `https://203.0.113.10:6443` |
| apiserver 证书 SAN | 仅公网 IP + 10.96.0.1 + 默认 DNS 名，无 VIP 无域名 |
| 规模 | 423 pod，Calico（podSubnet 10.244.0.0/16） |
| 控制面负载 | apiserver 684m/2.2Gi，etcd 114m/184Mi，controller-manager 37m/393Mi，scheduler 6m/136Mi |
| master 残留负载 | 已 cordon，仍跑 ingress-nginx-controller、coredns×2、calico-kube-controllers、cnpg-controller、kube-state-metrics、rancher agent、Longhorn 控制组件 |
| Longhorn | master 上 0 个数据副本，无存储搬迁问题 |
| 公网入口 | 公网 IP 同时对外：8 个 NodePort（Grafana :30300、ingress :32672/:32673 等）+ SSH |

## 二、难点

1. 集群没有 controlPlaneEndpoint。kubeadm 单 master 初始化时没配，所有组件硬编码物理机 IP。
   加新 master 之前必须先引入一个可漂移的接入点（VIP）并重签 apiserver 证书。
2. 物理机是公网入口。移除它不只是 k8s 操作，Grafana、ingress NodePort、SSH 都要提前迁走或网关化。
3. etcd 1→2 成员的过渡窗口。2 成员时任一节点宕机即丢 quorum，是全程最脆弱的时刻，要快速通过。

## 三、新 master 虚机配置

每台 4 vCPU / 8 GiB / 100 GiB SSD，三台同规格。

| 维度 | 配置 | 依据 |
|---|---|---|
| CPU | 4 vCPU | 控制面实测总消耗 <1.5 核（apiserver 0.7 核为大头），留 list 风暴、选主、升级尖峰余量 |
| 内存 | 8 GiB | 控制面常驻 ~3.5Gi，撑到 ~15 节点/1000+ pod；规划更大就直接 8C16G |
| 磁盘 | 100 GiB SSD，wal fsync p99 < 10ms | etcd 数据才 705MB，容量不是问题，延迟才是。虚机共享存储性能差是虚机 master 最常见的翻车点，交付后先 fio 验证（Phase 0） |
| 网络 | 10.0.0.0/16 静态 IP，与 worker 互通，延迟 <1ms | etcd 心跳默认 100ms，同网段无压力 |
| OS | Ubuntu 22.04 LTS | 与现集群一致 |
| 宿主机分布 | 三台落在不同物理宿主机，理想再分机架/交换机 | 同宿主机的三台虚机是假 HA，宿主机一挂 quorum 全丢 |

另预留 1 个空闲私网 IP 作 VIP（本文用 10.0.0.100，实施前确认未占用），
并确认虚拟化平台允许 VRRP/免费 ARP 和 IP 漂移，有 IP/MAC 防欺骗开关的要放行。

## 四、迁移步骤

全程业务不停机，控制面有数次秒级抖动，见第五节。

两条贯穿全程的规则：

1. **每个 Phase 开始前重做 etcd 快照并拷出集群外**。Phase 0 的快照到 Phase 5 时已经过期
   （中间写过数据），回滚点必须是「上一个 Phase 结束时的状态」而不是「迁移开始时的状态」。
   快照命名带 phase 编号（`etcd-snap-phase3-$(date +%F-%H%M).db`）。
2. **变更窗口开始前静音相关告警**：apiserver/etcd 的 Down 与高延迟告警、节点 NotReady 告警、
   VIP 相关 probe。Phase 1 的 ~30 秒 apiserver 中断和 Phase 5 的秒级 VIP 漂移必然触发告警风暴，
   值班响应会和迁移操作互相干扰。静音设到期自动恢复（如 4 小时），不要靠人记得解除。

### Phase 0：准备（无风险，随时可做）

1. 三台虚机装机：Ubuntu 22.04、静态 IP（10.0.0.101~103，主机名 master01~03）、关 swap、
   时间同步（chrony）、内核模块（overlay/br_netfilter）与 sysctl。
2. 装与现集群完全一致的版本：containerd 1.7.x + kubeadm/kubelet/kubectl v1.27.6
   （pkgs.k8s.io 的 v1.27 仓库仍可用），装完 `apt-mark hold`。镜像仓库沿用现有 mirror。
3. fio 验证 etcd 盘：

```bash
fio --rw=write --ioengine=sync --fdatasync=1 --directory=/var/lib --size=100m --bs=2300 --name=etcd-check
# 看 fsync 的 99th percentile，须 < 10ms
```

4. 网络放通：master01~03 ↔ 物理机之间 6443、2379-2380、10250；三台之间 VRRP（协议 112）。
5. 全量备份，拷出集群外：

```bash
# 物理机上
sudo ETCDCTL_API=3 etcdctl snapshot save /root/etcd-snap-$(date +%F).db \
  --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key
sudo tar czf /root/k8s-pki-$(date +%F).tgz /etc/kubernetes
```

6. 检查 etcd peer/server 证书 SAN 是否覆盖实际互联要走的所有 IP（多网卡集群必做，
   根因见第九节事故一/二）：

```bash
# 旧 master 上看 SAN
sudo openssl x509 -in /etc/kubernetes/pki/etcd/peer.crt -noout -text | grep -A2 "Subject Alternative"
sudo openssl x509 -in /etc/kubernetes/pki/etcd/server.crt -noout -text | grep -A2 "Subject Alternative"
# 确认 etcd 互联实际走哪个源 IP（多网卡时公网路径可能被 SNAT）
ip route get 10.0.0.101
```

   SAN 缺哪个 IP 就补哪个：在 kubeadm-cc.yaml 的 `etcd.local` 下加
   `peerCertSANs` / `serverCertSANs`，重签并重启 etcd：

```bash
sudo kubeadm init phase certs etcd-server --config /root/kubeadm-cc.yaml
sudo kubeadm init phase certs etcd-peer --config /root/kubeadm-cc.yaml
sudo mv /etc/kubernetes/manifests/etcd.yaml /tmp/ && sleep 5 && sudo mv /tmp/etcd.yaml /etc/kubernetes/manifests/
```

   再用一次性 etcd 容器从新 master 侧做只读探测，验证 peer 端口真实可达且证书互信
   （curl 探 peer 端口不可信，必返回 000）：

```bash
docker run --rm --net=host -v /etc/kubernetes/pki/etcd:/etcd-certs:ro \
  registry.k8s.io/etcd:3.5.15-0 etcdctl \
  --endpoints=https://10.0.0.6:2380 \
  --cacert=/etcd-certs/ca.crt --cert=/etcd-certs/peer.crt --key=/etcd-certs/peer.key \
  member list
```

### Phase 1：引入 controlPlaneEndpoint（apiserver 重启 ~10-30 秒）

1. 导出 ClusterConfiguration：

```bash
kubectl -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' > /root/kubeadm-cc.yaml
```

2. 加两处：

```yaml
controlPlaneEndpoint: "10.0.0.100:6443"
apiServer:
  certSANs:
  - "203.0.113.10"
  - "10.0.0.6"
  - "10.0.0.100"      # VIP
  - "10.0.0.101"
  - "10.0.0.102"
  - "10.0.0.103"
  - "k8s-api.example.com"   # 留一个域名 SAN，将来换 IP 不用再重签
```

3. 物理机上重签 apiserver 证书并重启 apiserver：

```bash
sudo mv /etc/kubernetes/pki/apiserver.crt{,.bak}
sudo mv /etc/kubernetes/pki/apiserver.key{,.bak}
sudo kubeadm init phase certs apiserver --config /root/kubeadm-cc.yaml
# 重启 apiserver：挪走再挪回 manifest
sudo mv /etc/kubernetes/manifests/kube-apiserver.yaml /tmp/ && sleep 5 && sudo mv /tmp/kube-apiserver.yaml /etc/kubernetes/manifests/
# 验证新 SAN
sudo openssl x509 -in /etc/kubernetes/pki/apiserver.crt -notext -text | grep -A3 "Subject Alternative"
```

4. 修改后的 ClusterConfiguration 写回 configmap：

```bash
kubectl -n kube-system edit cm kubeadm-config   # 加入 controlPlaneEndpoint 和 certSANs
```

5. 物理机上部署 kube-vip 静态 pod（ARP 模式，接口 bond0.2144，VIP 10.0.0.100），
   让 VIP 先在物理机上生效，验证 `curl -k https://10.0.0.100:6443/healthz` 返回 ok。
   kube-vip manifest 里的 interface 每台机器不同（物理机 bond0.2144，虚机一般 eth0/ens3），
   用 `--auto-detect-interface` 或按节点分别写。

6. 更新两个指向旧 IP 的 configmap（影响后续 join 和 kube-proxy，暂不重启 kube-proxy）：

```bash
kubectl -n kube-public edit cm cluster-info    # server: https://10.0.0.100:6443
kubectl -n kube-system edit cm kube-proxy      # server: https://10.0.0.100:6443
```

### Phase 2：逐台加入 3 台新 master（关键窗口，动作连贯完成）

1. 物理机上生成 join 凭证：

```bash
sudo kubeadm init phase upload-certs --upload-certs   # 输出 certificate-key，2 小时有效
sudo kubeadm token create --print-join-command
```

2. master01 上执行（先备好 kube-vip manifest，join 完再放）：

```bash
sudo kubeadm join 10.0.0.100:6443 --token <t> --discovery-token-ca-cert-hash sha256:<h> \
  --control-plane --certificate-key <key>
```

3. 每加一台都验证再继续：

```bash
kubectl get nodes
sudo ETCDCTL_API=3 etcdctl --endpoints=https://127.0.0.1:2379 \
  --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt \
  --key=/etc/kubernetes/pki/etcd/server.key endpoint health --cluster
```

4. ⚠️ etcd 1→2 成员期间任一节点宕机即丢 quorum。master01 join 后尽快接 master02、master03，
   不要在 2 成员状态过夜。

5. 三台全部加入后是 4 etcd 成员、4 个 apiserver。确认新 master 都带
   `node-role.kubernetes.io/control-plane:NoSchedule` 污点（join --control-plane 默认加），
   保持 master 专用不跑业务。

**中止判据（进 Phase 2 前写进变更单）：**

- 决策人：谁有权在窗口内决定回退，写姓名和联系方式，窗口内电话可达
- 决策时限：master01 join 后 etcd 不健康且 15 分钟内未定位原因，即回退，不继续加 master02
- 回退动作：master01 上 `kubeadm reset -f`，旧 master 上 `etcdctl member remove <master01-id>`，
  回到 1 成员。control-plane 不跑业务，1 成员状态下集群完全可用，回退无数据风险
- `--force-new-cluster` 恢复脚本提前放旧 master 与 master01 各一份（/root/etcd-force-recover.sh），
  仅用于 quorum 已丢、etcd 起不来的最坏情况；执行前确认最新快照已在集群外
- 2 成员窗口内的任何异常，先回退到 1 成员再排查，不要在 2 成员状态里调试

### Phase 3：全部节点改指向 VIP（逐台滚动，业务无感）

1. 4 台 worker + 物理机逐台执行，kubelet 重启不影响已运行容器：

```bash
sudo sed -i 's#https://203.0.113.10:6443#https://10.0.0.100:6443#' /etc/kubernetes/kubelet.conf
sudo systemctl restart kubelet
```

2. 重启 kube-proxy 读新 server 地址：

```bash
kubectl -n kube-system rollout restart ds kube-proxy
```

3. 更新所有外部 kubeconfig 和硬编码引用，逐项排查 `203.0.113.10:6443`：
   本地 ~/.kube/config 与 Lens、CI 部署用的 kubeconfig、各项目 deploy 脚本和应用配置。
   不能只扫 k8s 资源，要扫 application-*.yml 这类应用配置，这次就漏过一处。

4. 全组件地址核对，逐个确认 server 已指向 VIP：

```bash
grep -H server /etc/kubernetes/kubelet.conf
sudo grep -H server /etc/kubernetes/controller-manager.conf /etc/kubernetes/scheduler.conf   # 仅 control-plane 节点
kubectl -n kube-system get cm kube-proxy -o jsonpath='{.data.config\.conf}' | grep server
kubectl -n kube-public get cm cluster-info -o yaml | grep server
# 期望全部为 https://10.0.0.100:6443；任何一处残留旧 IP 都要改并重启对应组件
```

   注意 controller-manager.conf / scheduler.conf 在上述方案里不会被动到。本文拓扑旧 master
   最终退出集群（Phase 5），它的控制面静态 pod 随之消失，所以不受影响；**若你的方案要把旧 master
   保留为 worker**，这两个 conf 仍指旧 IP，Phase 5 移除旧 IP 的 6443 监听后 controller-manager
   与 scheduler 会断连——要么一并改指 VIP，要么在保留前把这两个组件迁到新 master。

### Phase 4：迁走物理机上的残留负载与公网入口

1. 还在物理机上的控制类 pod 赶到 worker（节点已 cordon，delete 即重新调度）：

```bash
kubectl -n ingress-nginx delete pod ingress-nginx-controller-xxx
kubectl -n kube-system delete pod coredns-xxx coredns-yyy calico-kube-controllers-xxx
# 同理：cnpg-controller、kube-state-metrics、rancher agent、longhorn csi-*/ui/driver-deployer
```

   coredns 两副本注意分散到不同 worker。

2. 公网入口有两条路：切到 worker 的公网 IP（NodePort 在任意节点可达）或申请新 EIP/负载均衡；
   或者物理机不退役、只退集群，主机 nginx 继续承载全部公网入口，上游改指向 worker 的 NodePort 池。
   后者免掉 DNS 切换和对外地址变更，本次采用后者。

3. 监控调整：物理机上主机级 node-exporter（systemd 部署）对应的 Prometheus target 与告警规则下线。

### Phase 5：移除物理机（VIP 秒级漂移）

1. 确认物理机上只剩 DaemonSet pod，drain：

```bash
kubectl get pods -A -o wide --field-selector spec.nodeName=prod
kubectl drain prod --ignore-daemonsets --delete-emptydir-data
```

2. 物理机上 reset，stacked etcd 下会自动把本成员从 etcd 集群摘除：

```bash
sudo kubeadm reset -f
```

3. reset 没摘干净就在新 master 上手工处理：

```bash
etcdctl member list
etcdctl member remove <old-member-id>
```

4. 新 master 上删节点并验证：

```bash
kubectl delete node prod
etcdctl endpoint health --cluster    # 3 成员全 healthy
```

5. HA 演练：关掉一台新 master，验证 VIP 漂移、kubectl 可用、另两台 etcd 正常，再开回来。

6. 物理机保留观察 3~7 天再退役。etcd 快照 + pki 备份在手，最坏情况可在物理机上单 master 重建回滚。

### Phase 6：收尾

- 新 master 上部署 etcd 定期快照 cron（每日快照 + 拷出集群外）。这个集群之前多个组件都是零备份，这次补上。
- 更新运维文档里的集群 SSH 入口与 Grafana 地址。
- 版本升级另行规划，本次迁移严格保持 1.27.6 不动。

## 五、是否需要停机

业务不需要停机。数据面（业务 pod、Service 流量、Longhorn 卷）全程不受影响。控制面抖动点：

| 时点 | 影响 | 时长 |
|---|---|---|
| Phase 1 apiserver 重签证书重启 | kubectl 短暂不可用，新 pod 调度暂停 | ~10-30 秒，实测 32 秒 |
| Phase 2 etcd 1→2 成员窗口 | 无感知，但属脆弱期 | 控制在 1 小时内 |
| Phase 3 kubelet 逐台重启 | 无，不重启容器 | - |
| Phase 5 移除物理机 | VIP VRRP 漂移 | 秒级，实测 1~4 秒 |
| Phase 4 公网入口切换 | 外部访问地址变更，DNS/配置切好则无感 | 取决于切换方式 |

## 六、风险与回滚

| 风险 | 缓解 |
|---|---|
| 证书重签失败 apiserver 起不来 | 备份的 .bak 证书原样放回 + manifest 挪回即恢复，业务 pod 不受影响 |
| etcd 2 成员期一节点挂，丢 quorum | 快速通过窗口；最坏用 Phase 0 快照 `etcdctl snapshot restore` 单节点重建 |
| 虚机磁盘 fsync 慢导致 etcd 选主抖动 | Phase 0 fio 预检不达标就换存储，不要带病上线 |
| VIP 在虚拟化平台不生效（ARP 被过滤） | Phase 1 在物理机上先验证 VIP 可用性，失败则换 LB/haproxy+keepalived，此时集群尚未动 |
| 漏改某处旧 IP 引用 | Phase 3 清单逐项核对 + 物理机退役前保留观察期，期间旧 IP 仍可达可发现漏网 |

## 七、实施顺序

Phase 0/1 可提前单独做，低风险。Phase 2+3 安排在同一个低峰时段连续完成，半天足够。
Phase 4 公网入口切换单独排期对外通知。Phase 5 最后执行。正式实施前按第八节完成两轮演练。

## 八、演练（利用三台新虚机，两轮）

lab 集群与 prod 结构几乎一致：同 kubeadm v1.27.6、同样没有 controlPlaneEndpoint、同 Calico、
同镜像仓库，且 lab 节点也有私网腿 10.0.0.33/16，与三台新虚机同网段直通。
把新机器临时加入 lab 演练在网络上完全可行。

### 第一轮：仿真集群全流程（零风险，可随便玩坏）

三台虚机到位后先不碰任何真实集群，用它们自己搭一个复刻 prod 特征的一次性集群：

1. VM1 上 `kubeadm init`，故意不配 controlPlaneEndpoint，v1.27.6、同镜像仓库、装 Calico；
   VM2 以 worker 身份 join，跑几个 nginx 测试负载。这就是一个迷你版 prod。
2. 完整走一遍 Phase 1→5：加 VIP（就用申请到的 10.0.0.100，此时 prod 尚未使用）+ 重签证书 →
   VM2/VM3 以 control-plane join → kubelet 改指 VIP → 最后把 VM1 这个旧 master drain + reset 移除。
3. 补只有仿真环境敢做的破坏性演练：关一台 master 验证 VIP 漂移和 quorum、
   用 Phase 0 的快照练一次 `etcdctl snapshot restore`。
4. 完成后三台彻底清理：`kubeadm reset -f`、清 /etc/kubernetes、/var/lib/etcd、/var/lib/kubelet、
   /etc/cni/net.d、残留 iptables 和 calico 接口，重启一次最干净。

这一轮验证所有命令序列和 kube-vip 在该虚拟化平台上的可用性。验证不了"真实业务无感"，由第二轮补。

### 第二轮：lab 集群带真实负载彩排（Phase 1~3 + 反向摘除）

1. VIP 只有一个（资源紧张只申请到 10.0.0.100），按时间错开复用：第一轮仿真用 → 清理 →
   第二轮 lab 用 → lab 还原释放 → prod 正式启用。每次交接前 `arping -c3 10.0.0.100`
   确认无人应答再启用，严禁两处同时持有。代价是 lab 演练后不保留 HA 改造成果，收尾必须完全还原。
2. 备份 lab 的 etcd 快照 + /etc/kubernetes 后，照 Phase 1 给 lab 加 controlPlaneEndpoint、重签证书
   （SAN 加入 10.0.0.99、10.0.0.33、三台 VM IP，保留 203.0.113.22），lab 节点上部署 kube-vip。
3. 三台依次以 control-plane join。自带 NoSchedule 污点，lab 业务不会调度上去；
   Longhorn DaemonSet 默认不容忍该污点，不会把临时节点注册进存储池，join 后到 Longhorn UI 确认一下。
4. 照 Phase 3 把 lab 两节点的 kubelet.conf 改指 VIP，重启 kubelet，观察业务全程无感。
5. 不做"移除 lab 旧 master"（演练结束机器要撤走，lab 还靠它活）。反向摘除三台临时 master：
   逐台 `kubeadm reset -f`（自动摘 etcd 成员）→ `kubectl delete node` →
   每摘一台确认 `etcdctl member list` 成员数递减且健康。这个摘除操作本身就是 Phase 5 的核心动作。
6. 收尾完全还原 lab。VIP 只有一个、要还给 prod，不能保留。还原清单逐项核对，残留半套配置比不做更危险：
   - 两节点 kubelet.conf 的 server 改回 `https://10.0.0.33:6443`（lab 原地址），重启 kubelet
   - `kube-public/cluster-info` 的 server 改回原地址。最大的坑在这里：残留指向 VIP 的话，
     等 prod 启用该 VIP 后，lab 将来 join 新节点会被引到 prod 的 apiserver，
     CA 校验会失败报错，但错误信息极具迷惑性
   - `kube-system/kube-proxy` configmap 的 server 改回原地址，rollout restart kube-proxy
   - `kube-system/kubeadm-config` 里删掉演练加的 controlPlaneEndpoint，残留会污染 lab 未来的 join/upgrade 渲染
   - 撤掉 lab 节点上的 kube-vip 静态 pod
   - 验证 VIP 已释放：任意机器 `arping -c3 10.0.0.100` 无应答、ping 不通
   - 证书 SAN 里多出的 VIP/域名条目无害，不用回滚
7. 三台机器再次彻底清理后，VIP 正式交给 prod 使用。

### 演练抓到的问题（prod 实施必改项）

1. **swap 双重陷阱**。三台虚机 fstab 有 swap 分区，重启后 swap 复活导致 kubelet 拒绝启动；
   注释 fstab 后仍会复活——systemd 的 gpt-auto-generator 会按 GPT 分区类型自动激活 swap 分区。
   完整修复 = 注释 fstab + `systemctl mask dev-sda3.swap`，并金丝雀重启验证。
   这批机器模板都有该问题，prod 加新节点/换机器时注意。
2. **kube-vip 必须带 hostAliases**。v0.8.9 通过 `kubernetes` 主机名访问本地 apiserver，
   manifest 必须含 `hostAliases: kubernetes→127.0.0.1`，宿主 /etc/hosts 也加一条双保险。
3. **kube-vip 镜像离线导入**。ghcr.io 和 daocloud 镜像源都不可达，用
   `docker save --platform linux/amd64`（Docker Desktop 多架构 save 需带 --platform）导出 tar 后
   `ctr -n k8s.io image import`。三台已导入，prod 物理机实施前也要导入。
4. **calico IP 自探测**。lab 配的 `interface=eth1` 在只有 eth0 的新机器上直接 CrashLoop。
   prod 实施前必须先查 prod calico 的 IP_AUTODETECTION_METHOD（prod 节点网卡命名混杂：
   物理机 bond0.2144、虚机 eth0），推荐同样改 `cidr=10.0.0.0/16`——但 prod master 当前 calico IP
   是公网 IP，改 cidr 会让它切到 10.0.0.6，需确认路由可达性后再改。
5. **containerd 私有仓库配置**。新机器缺内部 registry 的 HTTP mirror 配置导致 DaemonSet 镜像拉取失败
   （走 443 被拒）。已在三台配好（registry.mirrors + http endpoint），照抄存量节点。
6. **拆除后 VIP 残留在网卡上**。kubeadm reset 杀 kube-vip 不会摘除网卡上的 VIP 地址
   （本次两台都有残留导致 VIP 仍响应）。拆除旧 master 后必须逐台 `ip addr show | grep 10.0.0.100`
   检查并 `ip addr del`，最后 ping/arping 确认。
7. **`kubeadm token create --print-join-command` 输出的是 advertise 地址而非 VIP**，
   join 前手工把命令里的地址换成 VIP。
8. 中断实测数据：证书重签重启 apiserver ≈32s；VIP 漂移 ≈1~4s；kubelet 重启/切地址对业务 0 影响；
   全程 lab 业务 pod 无一异常。

## 九、prod 实施记录与事故复盘

最终状态：8/8 节点 Ready（物理机 + 3 新 master + 4 worker）、etcd 4/4 健康、kube-vip 4/4、
全节点 kubelet/kube-proxy/cluster-info 均指向 VIP、0 异常 pod。业务数据面全程无损。

### 事故复盘：两次控制面中断，共约 37 分钟，业务 pod 无影响

根因是 dev 演练无法暴露的 prod 特有问题：物理机 etcd 的 peer 证书是 4 个月前 hostname 还是
localhost 时签的，SAN 仅 [localhost, 203.0.113.10, 127.0.0.1]。etcd 开启 peer 客户端证书校验时
会核对连接来源 IP 必须在对端证书 SAN 内，由此产生两个断点：

1. 新 master 走默认公网路径拨 203.0.113.10:2380 时源地址被 SNAT，物理机校验失败直接掐线（EOF），
   master01 的 etcd 无法引导。第一次事故：1→2 成员窗口 quorum 丢失，apiserver 宕 26 分钟。
2. 修复路径后，物理机从私网口 10.0.0.6 反向拨新 master 时，10.0.0.6 不在它自己证书 SAN 里，
   被新 master 拒绝。第二次事故：raft 单向连通撑不住，宕 11 分钟。

处置：第一次用 `--force-new-cluster` 以现有数据目录把 etcd 重置回单成员
（恢复脚本留存 master01:/tmp/etcd-force-recover.sh，零数据丢失，约 3 分钟恢复）；
第二次直接修根因——ClusterConfiguration 加 `etcd.local.peerCertSANs/serverCertSANs:
[10.0.0.6, 203.0.113.10]`，重签 etcd peer/server 证书并重启 etcd，raft 双向即通，9 秒恢复。

经验教训：

- 老单 master 集群的 etcd peer 证书和 peer 服务从未被真实使用过，加成员前必须先验证：
  证书 SAN 是否含实际互联走的源 IP（多网卡机器尤其注意），并用一次性 etcd 容器做只读 /members 探测
  （curl 探测 peer 端口不可信，必 000）
- 多网卡 master：etcd 互联走哪个网口，那个口的 IP 就必须在证书 SAN 里
- 三台新 master 已在 netplan 持久化主机路由 `203.0.113.10/32 via 10.0.0.6`（防公网 SNAT 路径），
  物理机移除后此路由可删
- kubeadm 1→2 成员窗口是真实的 quorum 悬崖，出问题时恢复手段 = force-new-cluster，恢复脚本要提前备好

上述根因检查已回流为 Phase 0 第 6 步，窗口的中止判据已写入 Phase 2——复盘的价值在于流程里
再也绕不过它，而不是留在事故记录里等下一个人读。

### Phase 4 公网入口迁移

物理机公网入口的完整拓扑先摸清：主机级 nginx 前置代理（80/443 TLS 终结 + 39889），
承载业务域名与内部静态站、harbor 代理（上游早已 502 坏死）、内部应用 :39889，另有 8 个 NodePort 直连。

先在 worker 公网节点复制部署了一套备用入口（4 个 conf + TLS 证书 + 静态文件，上游改本机 NodePort，
顺手修好坏掉的 harbor 代理），内网与公网验证全过。

随后方向修订：物理机不退役，保留为纯网关机——只退出 k8s 集群，主机 nginx 继续承载全部公网入口。
备用入口降级为备用，DNS 切换、防火墙申请、Host 改写、应用 URL 改造全部不再需要。

网关化改造：

- nginx 上游从本机 NodePort 改为 4 台 worker 私网池（10.0.0.61/62/63/29:32672，自带故障转移），业务验证通过
- ingress svc `externalTrafficPolicy` Local → Cluster。必要前提：Local 时只有跑 ingress pod 的节点应答 NodePort。
  ⚠️ 此处发生第三次事故：切上游前未预测 203.0.113.10→worker:32672 的可达性，Local 策略导致业务入口中断
  约 4~5 分钟后回滚；策略改 Cluster 后重切成功。任何上游切换前必须先实测目标可达。
- ingress-nginx 扩为 2 副本迁至两台 worker，顺带升级为高可用
- 物理机上全部单例撤离：coredns×2（落新 master，kubeadm 默认容忍）、calico-kube-controllers、cnpg、
  KSM、rancher agent/webhook、longhorn csi-*/ui/driver-deployer。物理机只剩 DaemonSet + 控制面静态 pod
- 撤离伴随的 8 个镜像外部仓库全部不可达，从物理机导出分发到全部 7 节点
- NodePort 转发预备配置就位：`/etc/nginx/nodeport-stream.conf.standby`（9 端口 TCP 透传 → worker 池，
  stream 模块已确认可用），Phase 5 物理机退出集群、kube-proxy 释放端口后启用
- 三台新 master 配好运维同学的 kubectl 入口（~/.kube/config → VIP），管理路径提前迁移

### Phase 5 完成记录

流程：预检（新 etcd 快照、Longhorn prod 节点 0 副本 0 engine 复核、VIP 恰已在 master03 无需漂移）
→ drain → `kubeadm reset -f`（etcd 平滑 4→3）→ delete node → 物理机清理
（VIP 无残留；iptables 清零时注意 calico 残留进程会重新补规则，需先停 containerd 再二次清空；
kubelet/containerd 已 disable）→ 启用 nginx stream 9 端口转发 → 公网全项验证通过。

终态：7 节点（3 master + 4 worker）、etcd 3/3、0 异常、全部对外地址零变化。

网关机现状：公网 IP 仅运行主机 nginx（80/443/39889 + 9 个 NodePort stream 转发 → 4 worker 池）
+ node-exporter（继续被监控）+ ssh。内部静态站仍在本机，CI 部署目标无需变更。

### 收尾

- [x] 外部 kubeconfig 换地址：CI 凭据已更新为 VIP 并经 prod 部署验证通过
- [x] etcd 每日快照 cron 已部署：三台 master /usr/local/bin/etcd-snapshot.sh + /etc/cron.d/etcd-snapshot，
      错峰 01:00/01:20/01:40，快照到 /var/backups/etcd/，保留 7 天，带大小校验；三台试跑均产出 338M 快照
- [x] HA 实弹演练完成：重启当时 VIP 持有者 master03，VIP 不可用仅约 5 秒（漂至 master02），业务全程 200；
      master03 约 110 秒回归 Ready、etcd 恢复 3/3、swap 保持关闭（mask 修复实战验证）、kubelet 自启、pod 自愈归零
- [ ] 择机重启网关机验证开机自启（nginx enabled、无 k8s 服务复活）
- [ ] 可选：网关 nginx 日志采集；三台 master netplan 的 203.0.113.10/32 路由已非必需（无害可留）

备份位置：master01:/root/（迁移前快照 338M + prephase5 快照 + pki 备份），物理机 /root/ 各一份；
应急脚本 203.0.113.10:/tmp/etcd-force-recover.sh 留档。
