---
title: "Nginx（04）：故障排查与流量治理实战"
date: 2026-12-08T13:30:00+08:00
draft: false
description: "error_log 分级关键词与逐行解读、502/504/499 分流排查、limit_req 实战与误伤排查（503/429 选型）、upstream 被动摘除的连锁反应与重试放大、keepalive 连接池隐形故障、证书轮换事故与 TLS 握手日志指纹、reload 假生效排查、四个生产案例。"
tags: ["Nginx", "故障排查", "限流", "TLS"]
series: "Nginx 运维"
---

> 整理自 nginx.org 官方文档（ngx_http_proxy_module、limit_req、ssl 模块等页面），Stable 1.30.8 / Mainline 1.31.10，整理日期 2026-12-08。02 篇已给参数表与公式（①~⑩ 系列内部编号）、03 篇第 6 章给了故障速查表——本篇是那张速查表的**逐行展开**：报错进来的分流路径、日志指纹、连锁反应。凡未逐一核实的版本行为均标"需查证"。
>
> **本系列**：[01 版本、架构与模块](/posts/nginx-01-deploy/) · [02 日常运维与参数](/posts/nginx-02-ops/) · [03 调优、容量与高可用](/posts/nginx-03-scale/) · **04 故障排查与流量治理实战（本篇）**

---

## 1. 排查地基：error_log 解剖与分级关键词

一行 error log 的解剖（逐字段标注）：

```
2026/12/08 10:23:45 [error] 12345#12345: *67890 connect() failed (111: Connection refused)
                       ^^^^^^ ^^^^^^^^^ ^^^^^^
                       级别    pid#tid   连接序号——同一次故障会成串出现
while connecting to upstream, client: 1.2.3.4, server: api.example.com,
^^^^^^^^^^^^^^^^^^^^^^^^^^^^
while … 短语是分流钥匙
request: "GET /v1/x HTTP/1.1", upstream: "http://10.0.0.11:8080/v1/x", host: "..."
                               ^^^^^^^^^^^^^^^^^^^^^^^^^ 定位到具体上游节点
```

分级关键词清单（emerg → notice）：

| 级别 | 关键词 | 含义 |
|---|---|---|
| emerg | `unknown directive` | 模块没编译/没 load_module |
| emerg | `bind() failed (98: Address already in use)` | 端口冲突（reload 不会遇到它，start 才会） |
| emerg | `module ... is not binary compatible` | 动态模块 ABI 不匹配（01 篇升级语境） |
| alert | `signal 11 (SIGSEGV) ... core` | worker 崩溃；master 会拉起，崩因多为第三方模块 |
| crit | `accept() failed (24: Too many open files)` | EMFILE，fd 预算崩塌（02 篇公式④） |
| error | `worker_connections are not enough` / `connect() failed` / `upstream prematurely closed` / `upstream timed out` / `no live upstreams` / `SSL_do_handshake() failed` | §2~§9 逐个展开 |
| warn | `limiting requests, excess: ...` | 限流拒绝记录（§5） |
| notice | `signal process started` / `reconfiguring` / worker start/exit | 生命周期行（§10 reload 验证靠它） |

方法论：**先按 `while ...` 短语聚类再按计数排序**，比按时间读快一个量级：

```bash
grep -oE 'while [a-z ]+' /var/log/nginx/error.log | sort | uniq -c | sort -rn | head
```

## 2. 502 分流：六种根因与日志指纹

| error_log 指纹 | 根因 | 处置 |
|---|---|---|
| `connect() failed (111: Connection refused)` | 端口没监听/进程挂/安全组 REJECT | 上游机 `ss -tlnp` 验端口与进程 |
| `connect() failed (113: No route to host)` | 网络/防火墙链路断 | 中间层排查 |
| `upstream prematurely closed connection while reading response header` | 后端 OOM 被 kill / 崩溃 / keepalive 竞态 | `dmesg` 查 OOM；复用连接上的偶发见 §8 |
| `upstream sent too big header` | 响应头超 proxy_buffer_size | 02 篇参数（proxy_buffer_size 16k） |
| `no live upstreams while connecting to upstream` | **全节点被 max_fails 摘除** | §6——这是"上游全灭"的唯一指纹 |
| 随机 502 + TIME_WAIT 数万 + 无 upstream 行 | 上游临时端口耗尽 | 02 篇公式⑦ |

关键语义澄清（易错点）：**连接被拒 → 502；连接超时 → 504**。`connect() failed (110: Connection timed out)` 对应 504 不是 502——§3 与本章互为镜像。重试耗尽后返回给客户端的状态由最后一次尝试的错误决定。

## 3. 504：超时链条与长请求治理

超时链条（error_log 的 `while ...` 短语一一对应）：

```
client_header_timeout → proxy_connect_timeout    (while connecting to upstream)
                      → proxy_send_timeout       (while sending request to upstream)
                      → proxy_read_timeout       (while reading response header / upstream response)
```

`proxy_read_timeout` 是"**两次成功读之间**"不是总时长——用它解释"为什么 300s 的大任务也会 504"：上游 60s 没吐一个字节就挂了，不是任务超时。

长请求治理三选一：单独 location 调大（治标）；异步化 202+轮询/回调（治本）；流式 SSE 关 buffering 后 read_timeout 变"包间隔"语义（02 篇 3.2/4.3 语境）。

504 与摘除的互动：慢请求若计入 `proxy_next_upstream timeout` 会同时计入 max_fails → **慢被误判为挂 → 雪崩**（§6 铺垫、§7 修法）。

## 4. 499：客户端断开的语义与连带影响

语义：`client closed request`——nginx 等上游时客户端先走了。**499 不会发给客户端**（人已走），只存在于 access.log——别当成"后端返回了 499"去查后端。499 占比 ≈ 用户流失率。

rt 分布二分法：

- `rt 大的 499`：上游慢、客户端等不及（真性能问题）
- `rt 小的 499`：客户端秒断（App 超时配置过短/移动网络切换/前置 CDN 网关超时/健康检查误指向业务接口）

**连带影响（本章最有价值的点）**：`proxy_ignore_client_abort off`（默认）时 nginx 关闭上游连接 → 后端事务被打断；叠加客户端超时自动重试 = **重复提交类事故**（重复下单/重复扣款）。`on` 则 nginx 继续等完再丢弃响应——保护了后端，但慢请求占住 worker（02 篇公式④连接槽账）。取舍：**读接口 on、写接口保持 off + 后端幂等键**。

误判排除小节（"客户端断开/后端拿不到数据"的假故障链）：`underscores_in_headers off`（默认）→ `X_Api_Key` 这类带下划线头被**静默丢弃** → 后端鉴权失败，表象像客户端问题实为头被掐；`ignore_invalid_headers` 默认 on 丢非法字符头行。排查顺序：先确认 nginx 收没收到头（临时日志变量）再查后端。

## 5. limit 实战：突发行为、误伤排查与 503/429 选型

### 5.1 burst 三态行为（02 篇只给参数行，这里给行为矩阵）

| 配置 | 行为 | 适用 |
|---|---|---|
| `burst=0` | 超 1 个全拒 | 对页面类负载必误伤 |
| `burst=N nodelay` | 突发立即放行 + 平均速率兜底 | API/浏览器默认选这个 |
| `burst=N`（无 nodelay） | 排队平滑处理，最大排队延迟 ≈ N/rate | 内部服务可用，用户侧感知慢 |
| `delay=M`（1.15.7+） | 前 M 立即其余排队 | 折中 |

记账口径：limit_req 按请求**到达时刻**记账，与处理完成无关。页面加载瞬时 30 请求（HTML+静态+XHR）配 `rate=5r/s` 无 burst = 秒拒，表象"页面偶发加载不全"——**这是误伤投诉的头号来源**。

### 5.2 key 选择

- 直连：`$binary_remote_addr`
- CDN/LB 后：必须 realip（01 篇 §5.3.2 信任链）
- **绝不能直接拿 X-Forwarded-For 当 key**：可伪造（绕过限流 + 垃圾 key 撑爆 zone LRU）
- 登录态 key（`$http_authorization`）需叠 IP 兜底（02 篇 4.6 空值陷阱）

### 5.3 误伤排查六步

`$limit_req_status` 进日志（PASSED/DELAYED/REJECTED）→ dry_run 灰度（02 篇）→ remote_addr 是否 CDN 节点 IP → zone LRU 溢出（02 公式⑨；现象=随机误伤）→ NAT 大出口（公司/校园共享 IP）→ burst 是否覆盖页面瞬时并发。

### 5.4 HTTP/2 与 503/429 选型

- limit_conn 按**连接**计数，h2 单连接多路复用后一个连接跑满 → limit_conn 失效化；h2 限流只能靠 limit_req（按请求记账）
- **503 → 429 的语义修正**：默认 `limit_req_status 503` 会被客户端 SDK/LB 当**故障**做重试/熔断/健康检查计数——限流被重试风暴放大成雪崩；429（RFC 6585）才是限流标准语义，SDK 对其退避：

```nginx
limit_req_status 429;
error_page 429 = @rl;
location @rl {
    add_header Retry-After 5 always;   # add_header 继承坑见 01 篇
    return 429 '{"error":"rate_limited"}';
}
```

## 6. upstream 故障动力学：被动摘除的连锁反应

03 篇 5.4 给了配置表，本篇讲**流量动力学**：

```
N 节点挂 K → 剩余每台流量 ×N/(N−K) → RT 上升 → 超 proxy_read_timeout 的请求计入 fail
→ 连锁摘除 → no live upstreams 全灭 502
```

**被动健康检查的本质缺陷：摘除机制分不清"挂"和"过载慢"。**

fail_timeout 双重语义（官方口径）：既是失败计数窗口又是摘除时长；到期放一条试探流量，试探失败重新计数。max_fails=0 = 永不摘除。403/404 永不计入 fail（业务语义错误 ≠ 节点故障）。

无 zone 的隐藏行为：per-worker 独立记账 → "摘除"不彻底（部分 worker 仍往坏节点发）且恢复试探流量 ×worker 数（02 篇 zone 建议的故障视角）。

处置三招：max_fails 提高拉长 fail_timeout（容忍抖动）；把 `timeout` 从该 location 的 proxy_next_upstream 摘掉（慢不计 fail）；max_conns 保护 + 后端过载自保护。主动健康检查的开源替代 03 篇已列，不重复。

## 7. 重试语义：proxy_next_upstream 的幂等与放大

全量值与语义：`error`（连接失败/读写错/响应头前断开）、`timeout`、`invalid_header`、`http_500/502/503/504`、`http_403/404`（分片存储正当用途：节点缺文件换台）、`http_429`（**加入版本需查证**）、`non_idempotent`、`off`。

POST 重试的准确机制（纠正口语误传）：默认非幂等方法（POST/LOCK/PATCH）**即使配了 http_502 也不重试**，除非显式加 `non_idempotent`；且任何重试的前提是请求可重发——`proxy_request_buffering off`（流式上传）时 body 已发出即不可重试。

延迟放大算术：默认 tries 不设限 × `proxy_connect_timeout` 60s → 单请求可在 nginx 内挂 3 分钟，客户端早 499 走人。必须：

```nginx
proxy_next_upstream_tries 2;      # 封顶
proxy_next_upstream_timeout 10s;  # 总重试预算
```

重试对后端的放大：故障瞬间每个请求被重试 N 次 → 后端收 N 倍流量 → 雪崩加速。`$upstream_addr` 逗号/冒号多值是重试痕迹（03 篇 2.1），统计：

```bash
grep -oE 'ua=[0-9.]+[:,]' /var/log/nginx/access.log | sort | uniq -c | sort -rn | head
```

backup 语义细化：仅在全部非 backup 节点不可用（含被摘除）时启用；主节点恢复自动回切，进行中请求不迁移；多个 backup 之间轮询。

## 8. keepalive 连接池的隐形故障

释放机制：请求结束连接归还池（非关闭）；池满则新连接用完即弃；`keepalive_requests` 到量关闭重建；`keepalive_time`（默认 1h）总寿命轮换。Connection 头是逐跳头（02 篇 4.1 配置的原理）。

**三种"撞死链"场景**（本章核心）：

1. 后端 `keepalive_timeout` 短于 nginx 池空闲 → 复用撞 FIN → `prematurely closed`（§2 呼应）——大量出现但客户端无 502 报障 = nginx 静默换连接重试了（确切版本行为需查证）
2. **中间设备静默 RST**：云 LB/安全组/NAT 对空闲 TCP 的超时（ALB 60s、NAT 网关 350s 量级，以厂商文档为准）< nginx 池空闲 → **每隔固定周期一批 502**（案例 4 的根因）
3. 后端滚动发布 → 池内连接全死 → 发布窗口 502 小尖峰（预期行为，发布节奏错开）

修法组合：`keepalive_timeout`/`keepalive_time` 压到低于链路上最短空闲超时、`proxy_socket_keepalive on`（02 篇）、`keepalive_requests` 主动轮换。

验证：

```bash
ss -tn state established '( dport = :8080 )' | wc -l   # ≈ 池大小且 TIME_WAIT 不随 QPS 涨 = 生效
```

## 9. 证书与 TLS 故障

### 9.1 轮换事故四型

1. **半更新**：文件换了但 reload 失败/漏 reload → 进程内存里还是旧证书；`nginx -t` 查不出（cert 路径没变只查可读性）。**生效验证命令固化进部署钩子**：

```bash
echo | openssl s_client -connect host:443 -servername host 2>/dev/null \
  | openssl x509 -noout -dates
```

2. **证书链不完整**：cert.pem vs fullchain.pem 用错 → 浏览器（有 AIA 缓存）正常、curl/Java/安卓报 unable to get local issuer certificate → `openssl s_client` 看链深度
3. **SNI 错配**：新域名证书放错 server 块 → 匹配到默认 server 的证书；排查 `openssl s_client -servername`；默认 server 用 `ssl_reject_handshake on`（02 篇）
4. **cert/key 不匹配**：reload 加载时即报错回滚老配置，`nginx -t` 可提前挡

### 9.2 OCSP 与客户端兼容

- `ssl_stapling on` 必须配 `resolver`（nginx 启动时不知道 OCSP responder IP）+ `ssl_stapling_verify on`——不配则 error_log 反复报 while requesting certificate status 且 stapling 静默失效
- 时代背景：Let's Encrypt 已宣布废止 OCSP 改用 CRL（2025 年宣布，时间线需查证）→ 新签证书无 OCSP URL，stapling 配置无效但无害，老配置可清理
- 握手失败日志指纹：

| 指纹 | 含义 |
|---|---|
| `no shared cipher` | cipher 不匹配（老客户端 vs 现代 ssl_ciphers；OpenSSL 3 报错文本前缀需查证） |
| `wrong version number` | 客户端拿 http 打 https 端口 |
| `peer closed connection in SSL handshake` | 中间设备 RST/SNI 阻断 |

- 1.27.3+ TLSv1/1.1 默认禁用（01 篇版本表）→ 老终端（工控/老 Android）握手全挂；处置：独立 listen/server 放行（安全评估前提）或推动升级
- 涨知识：access.log 里的 **495/496/497 是 nginx 内部码**（mTLS 证书错误/无证书/http 打 https 端口），不会发给客户端，见即定位

## 10. reload 陷阱与"已生效"假象

reload 时间线：HUP → master 校验配置（与 -t 同逻辑）→ **复用既有监听 fd**（不重新 bind，故 reload 不会遇到 Address already in use）→ 起新 worker → 老 worker 处理完存量退出。accept 不中断是设计保证；积压是洪峰问题不是 reload 问题。

失败/假生效模式清单：

1. **语法错**：master 拒载、老配置继续（安全）——error_log 出现 `configuration file test failed`；改完必 `-t`
2. **"已生效"假象**：conf.d/*.conf 字典序 include、同名 listen+server_name 先到先得 → 后 include 的块整个不生效；sites-enabled 断链；改错文件。排查 `nginx -T | grep -n` 看合并结果与块序
3. 证书由 master（root）读取——权限问题在 reload 时暴露；worker 侧文件（日志目录/静态目录）在 -t 时暴露不了
4. 动态模块：reload 不重载模块二进制，版本升级必须走 USR2（03 篇 4.3；ABI 一致性 01 篇）
5. 容器内 `nginx -s reload` 信号要投给 master PID（docker exec 进容器发的姿势）
6. 老 worker 上的 WS 长连接：`worker_shutdown_timeout` 到点强杀 → **WS 断连**（02 篇参数的后果补充）——WS 业务 reload 必感知

reload 风暴（配置系统自动高频 reload）→ keepalive 反复断 → 客户端重连+TLS 握手风暴 → 02 篇公式⑧的复用率假设崩塌。纪律：reload 频率监控 + 配置 hash 前置判断（没变不 reload）。

reload 成功验证三件套：error_log notice 行（新 worker start/老 worker exit）+ `ps --ppid $(cat /run/nginx.pid)` 看 worker pid 全换 + 业务探活。

## 11. 实战案例四则

### 案例 1：证书轮换"半更新"

- **现象**：浏览器正常、部分 API 客户端报证书过期、双机表现不一致
- **定位**：s_client 看实际证书 → 对比文件 mtime → error_log 找 reload 失败行；根因：deploy hook 只在单机执行 + reload 失败无告警
- **教训**：证书部署的"**生效验证**"比"部署成功"重要（§9.1）

### 案例 2：504 雪崩与重试放大

- **现象**：某慢接口偶发 504 → 整站 504 → `no live upstreams`
- **定位**：ua 多值统计 + error_log `upstream timed out` 分布 + 分接口 rt；根因：next_upstream 含 timeout + tries 3 × 60s connect + 慢计入 max_fails 连锁摘除
- **处置**：tries/timeout 封顶、慢接口独立 location 且摘掉 timeout 计 fail
- **教训**：重试是放大器，封顶是底线（§6/§7）

### 案例 3：限流误伤大客户

- **现象**：上线 limit_req 后投诉"页面偶发白屏/图片缺"
- **定位**：$limit_req_status REJECTED 分布 → remote_addr 全为 CDN 节点 → realip 后仍误伤 → burst 缺失
- **处置**：realip 信任链 + burst nodelay + dry_run 灰度
- **教训**：限流上线必经 dry_run，**key 决定一切**（§5）

### 案例 4：云上每小时规律 502

- **现象**：prematurely closed 且时间分布规律（每小时一批）
- **定位**：error_log 时间分布 → 链路中存在云 LB → 空闲超时 < nginx 池空闲
- **处置**：keepalive_timeout/keepalive_time 压低 + socket_keepalive
- **教训**：**keepalive 链路上最短空闲超时决定一切**（§8）

## 排查速查卡

```bash
# === 日志分流 ===
grep -oE 'while [a-z ]+' error.log | sort | uniq -c | sort -rn    # 按短语聚类
grep -c 'no live upstreams' error.log                             # 上游全灭指纹
grep -oE 'ua=[0-9.]+[:,]' access.log | uniq -c                    # 重试痕迹

# === 上游健康 ===
ss -tlnp | grep <port>                                            # 上游进程在吗
dmesg | grep -i oom                                               # OOM kill
curl -s -o /dev/null -w '%{http_code} %{time_total}\n' http://up:port/health

# === 证书 ===
echo | openssl s_client -connect h:443 -servername h 2>/dev/null | openssl x509 -noout -dates
openssl s_client -connect h:443 -servername h 2>/dev/null | grep -E 'Verify|depth'

# === reload 验证 ===
nginx -t && nginx -s reload && tail -f error.log | grep -E 'signal|start|exit'
```

## 官方文档索引

| 主题 | 位置 |
|---|---|
| proxy 模块全参数 | nginx.org/docs/http/ngx_http_proxy_module.html |
| 限流 | ngx_http_limit_req_module / limit_conn_module |
| upstream | ngx_http_upstream_module（max_fails/keepalive/next_upstream） |
| TLS | ngx_http_ssl_module + ssl_stapling 章节 |
| 日志 | error_log 级别说明（Core module） |

*版本行为存疑处已标"需查证"；云厂商空闲超时以厂商文档为准；本篇为实战复盘整理。*
