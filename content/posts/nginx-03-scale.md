---
title: "Nginx（03）：系统调优、高可用与排障"
date: 2026-12-03T10:00:00+08:00
draft: false
description: "系统层调优（sysctl/backlog/核对命令）、日志监控与观测验证（日志格式/stub_status/用日志反推网络指标）、安全加固清单、运行期操作（信号/reload 成本/零停机升级）、高可用架构（keepalived/脑裂/双活/健康检查/配置同步）、故障排查速查、官方资源。"
tags: ["Nginx", "高可用", "监控", "故障排查"]
series: "Nginx 运维"
---

> 整理自 nginx.org 官方文档与 CHANGES（默认值与关键语义均已逐条核实），整理时间 2026-12。当前版本：Stable 1.30.8 ｜ Mainline 1.31.10。
>
> **本系列**：[01 版本、架构与模块地图](/posts/nginx-01-deploy/) · [02 调优、容量推导与场景实战](/posts/nginx-02-ops/) · [03 系统调优、高可用与排障](/posts/nginx-03-scale/) · [04 故障排查与流量治理实战](/posts/nginx-04-troubleshoot/)

## 1. 系统层调优

### 1.1 sysctl（/etc/sysctl.d/99-nginx.conf）

```ini
net.core.somaxconn = 65535              # accept 队列（配 listen backlog）
net.ipv4.tcp_max_syn_backlog = 65535
net.core.netdev_max_backlog = 65535
fs.file-max = 1000000
net.ipv4.ip_local_port_range = 1024 65535   # 公式⑦的端口池
net.ipv4.tcp_tw_reuse = 1                   # 出站 TIME_WAIT 复用（keepalive 的保险丝）
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_rmem = 4096 87380 33554432     # 长肥管道窗口上限（公式⑩）
net.ipv4.tcp_wmem = 4096 65536 33554432
net.netfilter.nf_conntrack_max = 1048576    # 有防火墙的机器
```

### 1.2 核对命令

```bash
cat /proc/sys/net/core/somaxconn
cat /proc/<worker_pid>/limits | grep open     # fd 生效值
ls /proc/<worker_pid>/fd | wc -l              # fd 实际用量
ss -s                                         # TCP 状态汇总（TIME_WAIT 量级一眼可见）
```

---

## 2. 日志、监控与观测验证

### 2.1 高性能日志格式

```nginx
log_format perf '$remote_addr [$time_local] "$request" $status '
                'b=$bytes_sent rt=$request_time urt=$upstream_response_time '
                'ua=$upstream_addr cs=$upstream_cache_status rid=$request_id';
access_log /var/log/nginx/access.log perf buffer=64k flush=5s;   # 缓冲聚合写
error_log  /var/log/nginx/error.log warn;
```

- 用 `$bytes_sent`（含头）而非 `$body_bytes_sent` 统计真实出站字节。
- **分层公式**：`$request_time` − `$upstream_response_time` = nginx/网络侧开销；差值大查缓冲/磁盘，两值都大查后端。
- `$upstream_addr` 出现逗号/冒号 = 发生了重试/切换，故障聚合关键字段。

### 2.2 轮转（logrotate）

```
/var/log/nginx/*.log {
    daily
    rotate 14
    compress
    delaycompress
    missingok
    notifempty
    sharedscripts
    postrotate
        nginx -s reopen 2>/dev/null || true
    endscript
}
```

### 2.3 stub_status 实时监控

```nginx
location = /nginx_status {
    stub_status;
    access_log off;
    allow 10.0.0.0/8; deny all;
}
```

```
Active connections: 5200     ← 对照公式④
Reading: 12 Writing: 340     ← Writing ≈ 活跃 L
Waiting: 4820                ← 空闲 keepalive 池（只能实测）
```
1.31.5 起 mainline 新增 **control API**，成熟后再评估替代 stub_status。

### 2.4 用日志反推网络指标（校验第 7 章推导）

```bash
# 峰值 QPS（校验①）：每秒请求数 Top5
awk '{split($3,t,"[:"); print t[2]":"t[3]":"t[4]}' access.log | sort | uniq -c | sort -rn | head -5

# 出站带宽（校验②）：总量与日均 Mbps
awk '{for(i=1;i<=NF;i++) if($i~/^b=/){split($i,a,"=");s+=a[2]}}
     END{printf "%.2f GB，%.1f Mbps(日均)\n", s/1073741824, s*8/86400/1000000}' access.log

# 平均时长与并发（校验③④）
awk '{for(i=1;i<=NF;i++) if($i~/^rt=/){split($i,a,"=");s+=a[2];n++}}
     END{printf "平均 rt=%.3fs，并发L≈峰值QPS×%.3f\n", s/n, s/n}' access.log

# P95/P99（告警阈值依据）
awk '{for(i=1;i<=NF;i++) if($i~/^rt=/){split($i,a,"=");print a[2]}}' access.log \
  | sort -n | awk '{a[NR]=$1} END{print "P95="a[int(NR*0.95)], "P99="a[int(NR*0.99)]}'

# 下载站专账（校验⑤）：到达速率与出站
awk '$7 ~ /download/ {n++; for(i=1;i<=NF;i++) if($i~/^b=/){split($i,a,"=");s+=a[2]}}
     END{printf "到达 %.2f 个/s，出站 %.1f Mbps\n", n/86400, s*8/86400/1000000}' access.log

# 上游重试与分上游平均耗时（校验⑦与故障聚合）
grep -cE 'ua=[0-9.]+[, :]' access.log    # 发生重试的请求数
awk '{for(i=1;i<=NF;i++) if($i~/^urt=/){split($i,a,"=");u[$NF]+=a[2];n[$NF]++}}
     END{for(k in u) printf "%s avg=%.3f n=%d\n", k, u[k]/n[k], n[k]}' access.log
```

---

## 3. 安全加固清单

| 类别 | 措施 |
|------|------|
| 信息隐藏 | `server_tokens off`；自定义错误页 |
| TLS 基线 | 仅 `TLSv1.2 TLSv1.3`；ECDSA 证书；session 复用；默认 server `ssl_reject_handshake on` |
| 请求限制 | `client_max_body_size`、`client_body/header_timeout 10s`（防 slowloris）、`limit_req/limit_conn` |
| 路径安全 | `try_files ... =404`，防 alias/root 拼接越界（CVE 高发区，保持最新版） |
| 目录浏览 | `autoindex off`（默认关），勿误开 |
| 头加固 | `X-Content-Type-Options`、`X-Frame-Options`、HSTS、Referrer-Policy |
| 权限 | `user nginx;` 低权限 worker；站点/证书目录最小权限 |
| 反代安全 | 正确透传 `Host`/`X-Forwarded-*`；上游白名单防 SSRF |
| 监控暴露面 | stub_status/监控端点 `allow/deny` 限制来源 |
| 补丁 | 跟随 Stable 月度滚动；HTTP/3 与 rewrite/alias 环境优先 |

---

## 4. 运行期操作

### 4.1 信号与命令

| 操作 | 命令/信号 | 语义 |
|------|-----------|------|
| 校验配置 | `nginx -t` / `-T` | 改动后必做 / 打印合并配置 |
| 平滑重载 | `nginx -s reload`（HUP） | 新 worker 起来，老 worker 处理完存量退出 |
| 优雅停止 | `nginx -s quit`（QUIT） | 处理完现有请求 |
| 立即停止 | `nginx -s stop`（TERM） | 强杀 |
| 重开日志 | `nginx -s reopen`（USR1） | logrotate 后必做 |
| 平滑升级 | USR2 → WINCH → QUIT | 见本篇 4.3 节 |

### 4.2 reload 的隐性成本

- 老 worker 生命周期 ≈ `keepalive_timeout`（≤75s）——大集群滚动 reload 叠加内存峰值；`worker_shutdown_timeout 30s` 封顶。
- reload 瞬间新旧 worker 并存：共享 zone 不变，无 zone 的 upstream 状态短暂双份。
- `nginx -t` 通过 ≠ reload 平滑：证书/目录权限问题只在加载时暴露。

### 4.3 零停机二进制升级

```bash
make upgrade
# 手动等价：
kill -USR2 $(cat /run/nginx.pid)             # 新 master 启动，旧 pid 改 .oldbin
kill -WINCH $(cat /run/nginx.pid.oldbin)     # 老 worker 优雅退出
kill -QUIT $(cat /run/nginx.pid.oldbin)      # 验证无误后老 master 退出
```
- 升级前 `nginx -T > /root/nginx-config-$(date +%F).conf` 留快照；`nginx -V` 对比编译参数（动态模块 ABI 必须一致）。
- **回滚窗口**：老 master QUIT 之前随时 `kill -HUP 老 master` 切回；退出后=停机重装。

### 4.4 后端滚动发布

```nginx
upstream app {
    zone app 64k;
    server 10.0.0.11:8080 max_fails=2 fail_timeout=15s;
    server 10.0.0.12:8080 backup;   # 蓝绿兜底
}
```
逐台摘流量（down/低 weight）→ 重启 → 观察 → 恢复。开源版健康检查是**被动**的（真实流量失败才摘），主动探测需第三方模块或商业版。

---

## 5. 高可用架构

### 5.1 先划定故障域：HA 解决什么

高可用设计的起点是**枚举故障域**，再逐层决定"用什么挡"：

| 层 | 故障 | 对策 |
|----|------|------|
| 进程 | worker crash、master 挂 | systemd `Restart=on-failure`；master 崩时 systemd 拉起，**存量连接丢失**（几秒空窗） |
| 配置 | 坏配置导致 reload 失败 | `nginx -t` 前置；reload 失败=老配置继续服务，本身不中断 |
| 主机 | 服务器宕机/重启/内核 panic | 双机 + VIP 漂移（keepalived）或云 LB |
| 机房 | 断电/网络中断 | 跨机房双活，DNS 权重或 anycast |
| 上游 | 后端集群部分节点挂 | nginx 自身的 failover（`max_fails` + `proxy_next_upstream`） |
| 网络入口 | VIP 所在交换机/运营商故障 | 双上联、多线 BGP，超出 nginx 范畴但要纳入设计 |

**nginx 自身高不高于可用，取决于单点在哪**：单机 nginx = 主机级单点；双机 VIP = nginx 进程可挂、主机可挂；两端同时挂 = 不可用。**nginx 进程本身极少是故障源**（崩溃多由坏配置/第三方模块引起），HA 的重心在主机与入口层。

### 5.2 keepalived 双机热备（经典形态）

```mermaid
%%{init: {"flowchart": {"nodeSpacing": 20, "rankSpacing": 30, "padding": 6}, "themeVariables": {"fontSize": "13px"}}}%%
flowchart LR
    DNS["DNS/LB"]
    subgraph HA["keepalived (VRRP)"]
        VIP["VIP 10.0.0.100"]
        A["nginx-A (MASTER)"]
        B["nginx-B (BACKUP)"]
    end
    UP["upstream 后端集群"]
    DNS --> VIP
    VIP --> A
    VIP --> B
    A --> UP
```

**工作方式**：A/B 各装 nginx + keepalived，VIP（如 10.0.0.100）通过 VRRP 协议漂移，DNS 只配 VIP。

```bash
# A 机 /etc/keepalived/keepalived.conf
vrrp_script chk_nginx {
    script "/usr/local/bin/check_nginx.sh"   # 必须探测 nginx 自身，不能只探本机存活
    interval 2
    weight -60                                # 探测失败扣权重，触发降级
    fall 2                                    # 连续2次失败才算挂
    rise 2
}
vrrp_instance VI_1 {
    state MASTER          # B 机写 BACKUP
    interface eth0
    virtual_router_id 51  # 同网段唯一，冲突会脑裂
    priority 150          # B 机 100
    advert_int 1
    virtual_ipaddress { 10.0.0.100/24 }
    track_script { chk_nginx }
}
```

```bash
# check_nginx.sh —— 探测要"端到端"，只 killall -0 nginx 不够
#!/bin/sh
curl -sf -m 2 -H "Host: health.example.com" http://127.0.0.1/health || exit 1
```

**关键细节（每条都是踩过坑的）：**

| 细节 | 原因 |
|------|------|
| 探测必须端到端（真实请求过 nginx） | nginx 进程在但 502/端口占死的情况，`killall -0` 探不出来 |
| `weight` 负值 + 两机 priority 差 < \|weight\| | 保证探测失败时 BACKUP 优先级反超；差太大则降不下来 |
| `virtual_router_id` 同网段唯一 | 与同网段其他 keepalived 集群撞 id = 抢 VIP |
| 抢占模式（默认）vs `nopreempt` | 默认 A 恢复后抢回 VIP（回切抖动一次）；`nopreempt` A 恢复不回切（更稳，但要求初始 priority 两机接近） |
| VIP 漂移后老连接全断 | keepalive 空闲连接跟着旧主机消失，客户端重连即可，但长连接业务（WS/DB 代理）会瞬断 |

**脑裂（split-brain）**：A 没死但 A↔B 之间 VRRP 心跳断了（交换机单链路故障）→ 两台都认为自己是 MASTER → **两台都挂 VIP** → ARP 表漂移、流量随机。防治：
- 心跳链路冗余（双网卡/双链路），`interface` 指向独立心跳口也可以
- 网络层探测仲裁：keepalived 3.x 的 `track_bfd`/外部仲裁脚本（ping 网关不通则主动降级）
- 检测脑裂：`ip addr | grep 10.0.0.100` 两台都有 = 正在脑裂，先 `systemctl stop keepalived` 其中一台

**云环境注意**：AWS/GCP/阿里云多数不支持直接加 VIP（VRRP 广播被网络层过滤），用云 LB 替代；KVM/私有云/物理机自建网络可用。

### 5.3 云 LB / 双活（现代形态）

```
DNS (加权) ──> 云 LB ──> nginx-A ──> 后端
              (四层/七层) ──> nginx-B ──> 后端
```

- 云 LB 自带健康检查（HTTP 探测 nginx 的 `/health`），单台摘除自动完成——**keepalived 的所有脑裂/漂移问题在这里不存在**。
- 两台 nginx 同时承载（双活），LB 层负责分发；nginx 侧无需任何特殊配置。
- 代价：LB 本身收费 + 引入 LB 这个新故障层；但云厂商 LB 的可用性 SLA 通常高于自维护 keepalived。

**选型对照：**

| 维度 | keepalived + VIP | 云 LB | DNS 轮询/加权 |
|------|------------------|-------|---------------|
| 故障切换速度 | 1~5s（心跳×fall） | 秒级（健康检查） | 慢（TTL+客户端缓存，分钟级） |
| 脑裂风险 | **有**（心跳断） | 无 | 无 |
| 长连接瞬断 | 漂移时断 | 基本不断 | — |
| 成本 | 免费 | 按 LCU 计费 | 免费 |
| 适用 | 物理机/私有云 | 云上首选 | 兜底/多机房分流 |

**实践建议**：云上用云 LB；私有环境 keepalived + `nopreempt`；DNS 轮询只做多机房兜底（TTL 设短、配合健康探测服务如 DNSPod）。

### 5.4 后端（upstream）高可用

nginx 到后端这一层的高可用机制，第 5/8 章已散落，这里汇总成体系：

| 机制 | 配置 | 语义 |
|------|------|------|
| 被动健康检查 | `max_fails=3 fail_timeout=15s` | 真实流量失败 N 次后摘除 fail_timeout；到期放一条试探流量 |
| 请求级 failover | `proxy_next_upstream error timeout http_502...` + `tries 2` | 单请求失败换下一台重试；**POST 默认不重试**（防重复提交） |
| 并发保护 | `max_conns=100`（需 `zone`） | 单后端过载保护，削峰 |
| 兜底节点 | `server ... backup;` | 全挂时才启用（维护页/降级服务） |
| 状态共享 | `zone name 64k` | **必须加**，否则 per-worker 独立记账（max_fails×worker数） |
| DNS 动态发现 | `server xxx resolve` + `resolver` | 容器/云后端 IP 变化免 reload |

**主动健康检查（开源版的坑）**：开源 nginx **没有**主动健康检查——后端挂了且无流量时不会被摘除，第一个真实用户请求会撞上 502（再被 failover 重试救回，代价是首请求延迟）。方案：

1. 商业版 `health_check` 指令（原生，interval/uri/fail 可配）
2. 第三方模块 `nginx_upstream_check_module`（淘宝，需编译进）
3. **njs/Lua 脚本**：定时 location 发探测请求、动态改 upstream 状态（OpenResty 生态常见做法）
4. 外部探测 + 动态配置 API（如 Consul template + reload，或 1.31.5+ control API）

**变相主动探测（纯开源、零模块）**：加一个 backup "探测型"上游，让 nginx 对它保持低频试探：

```nginx
upstream app {
    zone app 64k;
    server 10.0.0.11:8080 max_fails=3 fail_timeout=10s;
    server 10.0.0.12:8080 max_fails=3 fail_timeout=10s;
    keepalive 64;
}
# 配合 proxy_next_upstream http_502，502 的请求自动换台，用户无感（代价+一次重试延迟）
```

### 5.5 配置与证书同步（双机一致性问题）

双机 HA 最容易翻车的地方不是切换，是**两台配置漂移**：VIP 漂过去了，B 机 nginx 配置是三个月前的旧版——切换成功但业务是坏的，这比单机挂掉更隐蔽。

**原则：配置是代码，两机永远从同一个源头拉。**

```
Git 仓库 (nginx 配置 + 证书)
   │ CI 校验 nginx -t + 分环境渲染
   ▼
发布 → A/B 两机拉取 → 自动 reload
```

- 简单实现：Git + 定时 `rsync` + `nginx -t && nginx -s reload`；或者 Ansible 批量。
- **证书同步**：Let's Encrypt 续期只在 A 机做 → 证书目录 rsync 到 B → B reload；或 ACME 客户端（certbot/lego）两机都装但用 DNS-01 challenge 各自独立签——后者不依赖共享存储，更干净。
- 校验一致性：CI/巡检脚本里 `nginx -T | md5sum` 两机比对（渲染后配置哈希一致才算同版本）。
- **reload 顺序**：先 BACKUP 后 MASTER（BACKUP reload 出问题不影响线上；MASTER reload 失败会继续用旧配置，也安全——但先切流量再改主机是稳妥顺序）。

### 5.6 零中断滚动升级（多机编排）

第 14 章的单机零停机升级（USR2/WINCH/QUIT）在双机 HA 下变成标准发布流程：

```
1. VIP 在 A（A 服务中）
2. B: 升级二进制 → nginx -t → 启动新版本 → 验证 curl
3. B: keepalived priority 临时调高 → VIP 漂到 B（A 的存量连接继续服务直到排空）
4. A: 确认流量已切走 → 升级 → 验证
5. A: 恢复 priority → VIP 漂回 A（或保持 nopreempt 不回切）
```

每一步都可回滚：B 新版本验证不过 → priority 恢复原值，流量不切。云 LB 形态同理：摘节点 → 升级 → 回归 → 逐台。

### 5.7 HA 的验证方式（演练清单）

高可用不做演练 = 没有高可用。上线后定期（季度）逐项演练：

| 演练 | 操作 | 验收标准 |
|------|------|----------|
| nginx 进程挂 | A 机 `kill -9` master | keepalived 探测 → VIP 漂到 B，业务中断 < 5s |
| 主机挂 | A 机关机/拔网线 | 同上 |
| 网络分区（脑裂演练） | 断 A↔B 心跳链路 | 无双 VIP；仲裁脚本生效，一台降级 |
| 后端全挂 | 停后端集群 | 返回 502/维护页，nginx 本身不崩 |
| 后端部分挂 | 停一台 | 请求自动换台，无 5xx 泄漏（看 access.log） |
| 配置漂移 | 人为改 B 机配置 | 巡检 md5 比对报警 |
| 证书过期 | `openssl s_client` 检查双机证书 | 两机一致且在有效期内 |
| 切回 | 恢复 A | nopreempt 模式下不回切（符合预期）；preempt 模式回切无抖动 |

配套监控（缺一不可）：
- **VIP 位置监控**：`ip addr` 里 VIP 在哪台，变化即告警——很多人切了机都不知道
- **双机 502/延迟对账**：分机看 access.log 错误率，发现"备机其实早就坏了"
- keepalived 日志中的 state 转换（MASTER↔BACKUP）事件告警

---

## 6. 故障排查速查

| 现象 | 根因 | 处置 |
|------|------|------|
| 413 | `client_max_body_size` 默认 1m | 调大/0；**链路每层**都要改 |
| 414 | URI 超 `large_client_header_buffers` | `4 16k` |
| 502 | 上游拒绝/崩 | error.log `connect() failed`；`$upstream_addr` 定位 |
| **502 随机 + TIME_WAIT 数万** | **上游端口耗尽（公式⑦）** | upstream keepalive；`tcp_tw_reuse` |
| 504 | `proxy_read_timeout` 内无完整响应 | 慢接口单独 location 调大 |
| "upstream sent too big header" | 响应头超 `proxy_buffer_size` | `proxy_buffer_size 16k` |
| 499（日志） | 客户端等不及断开 | 上游慢+客户端超时短；监控 499 比例=用户流失率 |
| "worker_connections are not enough" | 槽满（公式④） | 加 conns+ulimit；压 keepalive_timeout |
| reload 卡很久 | 老 worker 等 keepalive ≤75s | `worker_shutdown_timeout 30s` |
| reload 后没生效 | include 顺序覆盖/改错文件 | `nginx -T` 看合并结果 |
| HTTPS 老客户端握手失败 | TLSv1/1.1 默认禁用（1.27.3+） | 评估升级客户端 |
| 升级 1.29.7 后后端连接暴涨 | keepalive 默认启用（预期） | 后端扛不住调小 keepalive 或显式 1.0 |
| 缓存命中率低 | Set-Cookie/key 含随机值 | `X-Cache-Status` 逐请求排查 |
| SSE/WS 卡顿 | `proxy_buffering` 默认 on | off 或 `X-Accel-Buffering: no` |
| stream 空闲断连 | `proxy_timeout` 默认 10m | 调大 + socket keepalive |
| 大文件下载卡死其他请求 | 慢盘读阻塞 worker | `aio threads` + `directio` |
| `Cannot assign requested address` | 临时端口耗尽 | 公式⑦ + `ip_local_port_range` + `tw_reuse` |
| 跨地域下载慢 | 单连接吞吐=窗口÷RTT（公式⑩） | 多线程 range / CDN |
| 限流误伤 | zone 太小被 LRU 清 / burst 太小 | 状态数÷8000/m 反推 zone；dry_run 灰度 |

**通用链路**：`nginx -t` → error.log → `$upstream_addr/urt/rt` 分层定位（客户端↔nginx↔上游）→ curl 绕层二分 → 日志反推（11.4）→ `ss -ti` 看重传/RTT。

---

## 附：官方资源

| 资源 | 地址 |
|------|------|
| 下载 / CHANGES | https://nginx.org/en/download.html · https://nginx.org/en/CHANGES |
| 指令文档（各模块页含默认值） | https://nginx.org/en/docs/ |
| 安全公告 | https://nginx.org/en/security_advisories.html |
| 官方镜像 | https://hub.docker.com/_/nginx |
