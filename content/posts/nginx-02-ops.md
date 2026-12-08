---
title: "Nginx（02）：调优、容量推导与场景实战"
date: 2026-12-03T09:00:00+08:00
draft: false
description: "参数调优字典（约 90 条：默认值→建议值→依据）、网络容量推导（访问量→请求数→带宽/并发/端口的定量公式）、三大核心机制原理（事件容量/代理缓冲/upstream 记账）、11 个场景实战配置、官网/下载站/API 网关三个演算案例。"
tags: ["Nginx", "性能调优", "容量规划", "配置"]
series: "Nginx 运维"
---

> 整理自 nginx.org 官方文档与 CHANGES（默认值与关键语义均已逐条核实），整理时间 2026-12。当前版本：Stable 1.30.8 ｜ Mainline 1.31.10。
>
> **本系列**：[01 版本、架构与模块地图](/posts/nginx-01-deploy/) · [02 调优、容量推导与场景实战](/posts/nginx-02-ops/) · [03 系统调优、高可用与排障](/posts/nginx-03-scale/) · [04 故障排查与流量治理实战](/posts/nginx-04-troubleshoot/)

## 1. 参数调优字典

格式：**默认值 → 建议值 → 依据**。⚠️ = 默认值有坑。

### 1.1 进程与连接（main / events）

| 指令 | 默认 | 建议 | 依据 |
|------|------|------|------|
| `worker_processes` | `1` | `auto` | ⚠️ 默认 1 worker=1 核，首个瓶颈；容器内注意 cgroup 误读宿主机核数 |
| `worker_connections` | `512` | `10000~65535` | ⚠️ 默认极低；**反代下每请求占 2 槽**（客户端+上游），见公式④ |
| `worker_rlimit_nofile` | 无 | ≥ 连接槽×2 + cache + 2万 | fd 预算 |
| `multi_accept` | `off` | 短连接洪峰 `on` | off 每轮 accept 一个 |
| `accept_mutex` | `off`（1.11.3+） | 保持 off | 用 listen `reuseport` 替代更优 |
| `worker_shutdown_timeout` | 无 | `30s` | ⚠️ reload 后老 worker 等 keepalive 自然断（≤75s），reload 慢的元凶 |

### 1.2 网络 IO 与 keepalive（http）

| 指令 | 默认 | 建议 | 依据 |
|------|------|------|------|
| `sendfile` | `off` | 静态/大文件 `on` | 零拷贝，降 CPU 才能喂满网卡 |
| `tcp_nopush` / `tcp_nodelay` | `off` / `on` | on / 保持 | 配 sendfile 攒大包 / keepalive 禁 Nagle |
| `keepalive_timeout` | `75s` | LB 后 `15~30s` | 空闲连接占槽；reload 老 worker 存活≈此值 |
| `keepalive_requests` | `1000` | `1000~10000` | 单连接复用上限，越大客户端新建连接越少 |
| `keepalive_time` | `1h` | 保持 | 连接总寿命 |
| `reset_timedout_connection` | `off` | 堆积场景 `on` | RST 立即释放内核内存 |
| `server_tokens` | `on` | `off` | 隐藏版本 |

### 1.3 请求体与头部（入站）

| 指令 | 默认 | 建议 | 依据 |
|------|------|------|------|
| `client_max_body_size` | `1m` | 按业务；网关 `0` | ⚠️ 上传 413 头号原因；放开前算清入站带宽 |
| `client_body_buffer_size` | `8k\|16k` | API `16k` | 超出落盘 |
| `client_header_buffer_size` | `1k` | 大 Cookie/JWT `4k` | ⚠️ 默认 1k 触发二次 large buffer 分配 |
| `large_client_header_buffers` | `4 8k` | 超长 URI `4 16k` | 414 来源 |
| `client_body/header_timeout` | `60s` | `10~15s` | 防 slowloris 占连接槽 |
| `max_ranges` | 无限 | 下载站 `5~10` | ⚠️ 默认无限 range，滥用放大 IO |

### 1.4 反向代理（proxy）

| 指令 | 默认 | 建议 | 依据 |
|------|------|------|------|
| `proxy_buffering` | `on` | 流式（SSE/WS）off | on=保护上游；上游可发 `X-Accel-Buffering: no` 单请求关闭 |
| `proxy_buffer_size` | `4k\|8k` | 大响应头 `16k` | 只存响应头，"too big header" 解药 |
| `proxy_buffers` | `8 4k\|8k` | 保持 | 响应体缓冲池；超出落临时文件（≤`proxy_max_temp_file_size` 1024m，设 0=背压上游） |
| `proxy_connect_timeout` | `60s` | **`3~5s`** | ⚠️ 默认 60s：后端挂了用户白等 1 分钟 |
| `proxy_read_timeout` | `60s` | 按 SLA | 两个读之间的超时，非总时长 |
| `proxy_request_buffering` | `on` | 大上传 `off` | off=流式不落盘；**body 开始发送后不可重试** |
| `proxy_next_upstream` | `error timeout` | 读接口 +`http_502 503 504` | POST 默认不重试（防重复提交）；403/404 永不计入 max_fails |
| `proxy_next_upstream_tries/timeout` | `0`/`0` | `2~3`/`10s` | 防故障传染 |
| `proxy_socket_keepalive` | `off` | `on` | TCP 探测死链 |
| `proxy_http_version` | `1.1`（1.29.7+） | 保持 | keepalive 前提 |

### 1.5 上游池（upstream）

| 指令 | 默认 | 建议 | 依据 |
|------|------|------|------|
| `keepalive` | `32 local`（1.29.7+ 默认启用） | 高 QPS `64~128` | **端口账本的解（公式⑦）**；需 1.1 + 清 Connection 头 |
| `keepalive_requests`（upstream） | `1000` | 保持 | 上游单连接复用次数 |
| `zone` | 无 | 多 worker 协同**必加** `64k` | ⚠️ 无 zone 时 max_fails/max_conns **每 worker 独立记账**（4 worker 下限流×4） |
| `max_fails`/`fail_timeout` | `1`/`10s` | `2~3`/`10~30s` | 默认 1 次失败摘 10s，抖动误杀 |
| `max_conns` | `0` | 回源保护时设 | 需 zone 跨 worker 生效 |
| `resolve`（server 参数，1.27.3+） | 无 | DNS/容器后端必加 | 免重启感知 IP 变化 |
| `slow_start` / `queue` | — | — | **仅商业版**，开源无 |

### 1.6 TLS

| 指令 | 默认 | 建议 | 依据 |
|------|------|------|------|
| `ssl_session_cache` | `none` | `shared:SSL:10m` | ⚠️ 默认 none=全量握手；**1m≈4000 会话**（官方口径） |
| `ssl_session_timeout` | `5m` | `1h~24h` | 复用窗口 |
| `ssl_session_tickets` | `on` | 保持；**集群共享 key** | 共享缓存自动轮换 key（1.23.2+）；跨机器需 `ssl_session_ticket_key` 同一文件（`openssl rand 80 >`） |
| `ssl_early_data` | `off` | 保持 off | 0-RTT 重放风险 |
| `ssl_buffer_size` | `16k` | API `4k` | 首字节延迟 vs 大吞吐 |
| `ssl_protocols` | 1.27.3+ 禁 v1/1.1 | `TLSv1.2 TLSv1.3` | 显式写出 |
| `ssl_reject_handshake` | `off` | 默认 server `on` | 裸 IP 扫描直接拒 |

### 1.7 限流限速

| 指令 | 默认 | 说明 |
|------|------|------|
| `limit_req_zone` | — | 64 位 **1m ≈ 8000 IP 状态**（128B/个）；溢出 LRU |
| `limit_conn_zone` | — | 64 位 **1m ≈ 16000 状态**（64B/个） |
| `limit_req/conn_status` | `503` | 建议 `429`（SDK 退避而非故障转移） |
| `burst` | `0` | 桶深，超出排队延迟处理 |
| `nodelay` / `delay=N` | — | burst 内立即放行 / 前 N 立即其余排队（1.15.7+） |
| `limit_req_dry_run` | `off` | ⚠️ 新规则先 on 观察，看 `$limit_req_status` |
| `limit_rate` | `0` | **按单连接生效**（官方文档：两个连接=两倍速率）；单客户端聚合 = limit_rate × limit_conn；可用变量（1.17.0+） |
| `limit_rate_after` | `0` | 前 N 字节全速；可用变量（1.17.0+） |

### 1.8 缓存 / 压缩 / 静态文件

| 指令 | 默认 | 建议 | 依据 |
|------|------|------|------|
| `proxy_cache_path keys_zone` | — | **1m ≈ 8000 key** | 元数据内存；实体在磁盘 max_size |
| `proxy_cache_lock` | `off` | 同 key 高并发**必开** | 防回源惊群 |
| `proxy_cache_use_stale` | `off` | `error timeout updating http_5xx` | 后端挂了用过期缓存顶 |
| `proxy_cache_background_update` / `proxy_cache_revalidate` | `off` | 配 stale 用 | stale-while-revalidate / 304 协商 |
| 缓存主动清除 | — | 商业版功能 | 开源替代：key 带版本号 / 低 TTL / 删缓存目录文件 |
| `gzip` | `off` | `on` | ⚠️ 带宽第一杠杆 |
| `gzip_comp_level` | `1` | `5` | 5 是 CPU/压缩率拐点 |
| `gzip_min_length` | `20` | `1k~2k` | 小响应不值得压 |
| `gzip_types` | `text/html` | +json/js/css/svg | ⚠️ 默认只压 html |
| `gzip_proxied` | `off` | `any` | ⚠️ 默认不压代理响应 |
| `gzip_vary` | `off` | `on` | CDN 正确缓存必要条件 |
| brotli | 官方无 | 第三方 `ngx_brotli` | 静态预压缩比 gzip 小 15~25% |
| `open_file_cache` | `off` | `max=10000 inactive=60s` | ⚠️ 默认每请求 open/stat/close |
| `open_file_cache_valid` / `min_uses` | `60s` / `1` | `30~60s` / `2` | |
| `aio` | `off` | 大文件/网络盘 `threads` | 慢盘读不阻塞 worker |
| `directio` | `off` | `directio 8m` | 大文件绕页缓存 |

---

## 2. 网络容量推导

本章回答：**我的访问量会把 nginx 推到什么数值？** 所有公式都用第 10 章案例演算过。

### 2.1 先分清两个量：PV ≠ 请求数

**1 PV ≈ 20~50 个 HTTP 请求**（HTML+CSS+JS+图片+XHR）。nginx 和网卡看到的是请求数，老板说的访问量是 PV。

```
峰值QPS = 日请求数 ÷ 86400 × 峰值系数(3~5)     # 或 日请求数×12%÷3600，两法互校取大
```

### 2.2 六个基础公式

**公式① 峰值 QPS**（上面）——一切推导的起点。

**公式② 带宽 = QPS × 大小 × 8**

```
出站Mbps = 峰值QPS × 平均响应大小(压缩后) × 8 ÷ 1e6
入站Mbps = 峰值QPS × 平均请求体大小 × 8 ÷ 1e6   # GET≈0，POST/上传才显著
```
静态资源上 CDN 通常砍掉源站 80~90% 出站带宽（计算时把静态请求剔除再算）。

**公式③ Little's Law：活跃并发 = QPS × 响应时长**

```
L = 峰值QPS × 平均响应时长W(秒)    # 全链路：nginx+上游+传输
```

**公式④ 连接槽 = 2×L(反代) + 空闲 keepalive + 下载并发**

- 为什么 ×2：反代一个请求，客户端 TCP + 到上游 TCP 同时挂在 worker 事件循环里；静态场景 ×1。
- 为什么 + 空闲：keepalive 空闲连接也占槽（浏览器开 6 条放着不用=6 槽），只能 stub_status 实测。
- 校验：`worker_processes × worker_connections ≥ 1.5 × 槽需求`。

**公式⑤ 下载账（反直觉，重点）**

```
平均下载时长 t = 文件大小 ÷ min(单连接限速, 客户端实际速率, 单连接吞吐上限)
下载并发 N = 到达速率(个/秒) × t        # 又是 Little's Law
瞬时带宽 = N × 单连接实际速率
```

> **总带宽 = 到达速率 × 文件大小，与限速无关。**
> `limit_rate` 只把同样的字节摊到更长时间（并发升高、单连接变慢），不减少总字节。真正减/排带宽的只有：限**并发**（`limit_conn` 让超出者排队）、CDN、减少下载量。

**公式⑥ 每客户端聚合带宽（limit_rate 的真实语义）**

官方文档原话：`limit_rate` 按请求生效——"if a client simultaneously opens two connections, the overall rate will be twice as much"。

```
单客户端实际带宽 = limit_rate × limit_conn      # 两者必须成对配置
```
例：`limit_conn 3` + `limit_rate 5m` → 单 IP 最高 15MB/s。只配 limit_rate，客户端开 20 条连接=20 倍。

### 2.3 TCP 层定量：端口与 TIME_WAIT

**公式⑦ 上游端口账本**

```
可用临时端口 ≈ ip_local_port_range 跨度 ≈ 64500
TIME_WAIT = 60s（内核固定）
无 keepalive 时对单上游上限 ≈ 64500 ÷ 60 ≈ 1075 连接/秒
```

超限报 `Cannot assign requested address`，表现为随机 502。开启 keepalive 后新建连接 = QPS ÷ `keepalive_requests`(1000)，端口压力消失。**1.29.7 之前高 QPS 网关配 keepalive 不是优化项，是生存项。**

客户端→nginx 侧的 TIME_WAIT 由客户端承担，对 nginx 无害。

**backlog（accept 队列）**：`listen backlog`（默认 511）受 `min(backlog, somaxconn)` 约束；洪峰短连接场景 `listen 443 ssl backlog=8192` + sysctl 同步。溢出判据：`netstat -s | grep -i listen` 的 overflow 计数增长。

### 2.4 TLS 层定量：握手成本与复用

**公式⑧ 握手速率 = QPS ÷ 每连接承载请求数**

客户端复用 50 请求/连接时，700 QPS 只需 14 次握手/秒（可忽略）；若客户端不复用（脚本/curl），每次都全握手。

| 项 | 单核吞吐量级 | 说明 |
|----|--------------|------|
| RSA-2048 签名 | ~1千次/秒 | TLS1.2 证书签名常见算法，最贵 |
| ECDSA P-256 | ~1~2万次/秒 | **推荐**，握手 CPU 降一个数量级 |
| 会话复用 | 比全握手便宜约 10 倍 | |

- `ssl_session_cache shared:SSL:10m` = 4 万会话；校验：峰值 × 复用窗口时长内新建连接数 ≤ 4 万。
- `ssl_session_tickets`（默认 on）：单机免配置（共享缓存自动轮换 key，1.23.2+）；**跨机器集群必须共享 `ssl_session_ticket_key`**，否则 LB 把同一客户端两次握手打到不同机器→复用失败→全握手——**容量估算里的"复用率"假设落空**。

### 2.5 单连接吞吐的物理上限（RTT 与窗口）

**公式⑩ 单连接吞吐 ≈ 拥塞窗口 ÷ RTT**（Linux 自动调窗）

```
跨洋 RTT 200ms、窗口 4MB → 单连接最高 ~20MB/s
同机房 RTT 0.5ms → 单连接数百 MB/s
```
用户抱怨"跨地域下载大文件慢"：不是 nginx 问题，是物理上限。解法：Range 分片多连接（`max_ranges` 放行+封顶）、CDN 边缘节点。

### 2.6 推导链总图

```
业务输入                       网络量                          nginx 参数
─────────                    ─────────                       ───────────
日PV ─×30─> 请求数 ─×峰值系数─> 峰值QPS ──┬─×响应大小×8──> 带宽 ──→ gzip/gzip_static/CDN/limit_rate
                                          ├─×响应时长─> 活跃并发L ─×2─> worker_connections ─> ulimit/内存
                                          ├─新建连接速率─┬─TLS握手CPU ──> session_cache/tickets/ECDSA
                                          │              └─上游端口/TIME_WAIT ─> keepalive/tcp_tw_reuse
                                          └─空闲keepalive(实测)──────> keepalive_timeout
下载文件大小 × 到达速率 ──> 下载并发 & 总带宽 ──────────────> limit_conn/limit_rate_after/aio
请求体大小(上传) × QPS ──> 入站带宽 & 磁盘写 ──────────────> client_max_body_size/request_buffering
zone 状态数(IP/key) ─────> 共享内存 ────────────────────────> zone 大小（公式⑨）
```

---

## 3. 三大核心机制原理

### 3.1 事件模型与连接容量

```
可承载并发(反代) ≈ workers × worker_connections ÷ 2
fd 预算 = 2×活跃 + Waiting + open_file_cache + 日志/缓存
        ≤ worker_rlimit_nofile ≤ systemd LimitNOFILE
```

### 3.2 代理缓冲水位

```
上游响应 → [响应头 proxy_buffer_size] → [响应体 proxy_buffers N×size]
            客户端快 → 内存直出
            客户端慢 → 落临时文件(≤max_temp_file) / 设0则背压上游
```
快客户端慢上游→on；流式→off（`proxy_read_timeout` 变"包间隔"超时）。

### 3.3 upstream 状态记账

```nginx
upstream app {
    zone app 64k;        # 无它：max_fails/max_conns per-worker 独立记账
    server 10.0.0.11:8080 max_fails=3 max_conns=100;
    keepalive 64;
}
```

---

## 4. 场景实战配置

### 4.1 SPA 前端 + API 反代

```nginx
upstream api_backend {
    zone api 64k;
    server 10.0.0.11:8080 max_fails=3 fail_timeout=15s;
    server 10.0.0.12:8080 max_fails=3 fail_timeout=15s;
    keepalive 64;
}

server {
    listen 443 ssl;
    http2 on;
    server_name app.example.com;
    ssl_certificate     /etc/nginx/tls/app.pem;
    ssl_certificate_key /etc/nginx/tls/app.key;
    ssl_session_cache   shared:SSL:10m;
    ssl_session_timeout 1h;
    ssl_protocols       TLSv1.2 TLSv1.3;
    root /var/www/app/dist;

    # 带哈希的静态资源：一年不可变
    location ~* \.(js|css|woff2?|png|jpe?g|webp|svg|ico)$ {
        expires 1y;
        add_header Cache-Control "public, immutable";
        access_log off;
    }
    # index.html 绝不缓存（发版不生效的经典事故=两者放反）
    location = /index.html { add_header Cache-Control "no-cache"; }

    location /api/ {
        proxy_pass http://api_backend;
        proxy_http_version 1.1;
        proxy_set_header Host              $host;
        proxy_set_header X-Real-IP         $remote_addr;
        proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Connection        "";      # 清掉才复用 keepalive
        proxy_connect_timeout 3s;
        proxy_read_timeout    60s;
        proxy_next_upstream   error timeout http_502 http_503 http_504;
        proxy_next_upstream_tries 2;
    }

    location / { try_files $uri $uri/ /index.html; }   # SPA history 路由兜底

    server_tokens off;
    add_header X-Content-Type-Options nosniff always;
    add_header X-Frame-Options SAMEORIGIN always;

    gzip on;
    gzip_types application/json application/javascript text/css image/svg+xml;
    gzip_min_length 1k;
    gzip_comp_level 5;
    gzip_proxied any;
    gzip_vary on;
}
```

**取舍**：`immutable`（文件名带内容哈希）vs `no-cache`（入口 html）分界不能放反；`Connection ""` 是 upstream keepalive 生效必要条件。

### 4.2 大文件下载站 / 软件镜像

```nginx
limit_conn_zone $binary_remote_addr zone=dl_conn:10m;   # 1m≈1.6万IP
limit_req_zone  $binary_remote_addr zone=dl_req:10m rate=5r/s;

server {
    listen 443 ssl;
    http2 on;
    server_name dl.example.com;

    sendfile on;
    tcp_nopush on;
    aio threads;              # 网络盘/慢盘必开：读盘不阻塞 worker
    directio 8m;              # 大文件绕页缓存
    output_buffers 1 128k;
    max_ranges 5;             # 断点续传够用，防滥用
    server_tokens off;

    location / {
        limit_conn  dl_conn 3;         # 单 IP 3 并发（×limit_rate=单IP聚合带宽，公式⑥）
        limit_req   zone=dl_req burst=10 nodelay;
        limit_rate_after 10m;          # 前10M全速（体验）
        limit_rate 5m;                 # 之后 5MB/s/连接
    }
    location /repo/ {                  # 镜像目录浏览
        autoindex on;
        autoindex_exact_size off;
    }
}
```

**取舍**：单 IP 聚合 = 3×5MB/s；**限速不减总带宽**（公式⑤），出口不够用 `limit_conn` 排队；SSD 必备（读盘 ≥ 发网）。

### 4.3 WebSocket

```nginx
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}

location /ws/ {
    proxy_pass http://ws_backend;
    proxy_http_version 1.1;
    proxy_set_header Upgrade    $http_upgrade;
    proxy_set_header Connection $connection_upgrade;
    proxy_read_timeout  3600s;    # ⚠️ 语义=两包间隔；正确解法是业务心跳<timeout，而非无限大
    proxy_buffering off;
}
```

### 4.4 gRPC

```nginx
server {
    listen 443 ssl;
    http2 on;                          # gRPC 必须在 h2 上
    location / {
        grpc_pass grpc://grpc_backend;      # TLS 后端用 grpcs://
        grpc_read_timeout 300s;        # 流式 RPC 默认 60s 掐空闲流
        grpc_connect_timeout 3s;
    }
}
```
注意：h2 多路复用后均衡是连接级的，`least_conn` 失真，敏感场景 `sticky`/`hash`。

### 4.5 高并发缓存反代（防回源惊群）

```nginx
proxy_cache_path /data/nginx/cache levels=1:2 keys_zone=page:64m
                 max_size=20g inactive=1h use_temp_path=off;

location / {
    proxy_pass http://origin;
    proxy_cache page;
    proxy_cache_key "$scheme$request_method$host$request_uri";
    proxy_cache_valid 200 301 10m;
    proxy_cache_valid 404 30s;
    proxy_cache_lock on;                  # 惊群防护核心：同 key 只放 1 个回源
    proxy_cache_lock_timeout 5s;
    proxy_cache_lock_age 5s;
    proxy_cache_revalidate on;
    proxy_cache_use_stale error timeout updating http_500 http_502 http_503 http_504;
    proxy_cache_background_update on;
    proxy_ignore_headers Set-Cookie Vary; # 确认无登录态的接口才能用
    add_header X-Cache-Status $upstream_cache_status always;
}
```

**回源带宽账**：命中率 90% 时源站带宽 = 出站带宽 × 10%；命中率每掉 10%，源站带宽翻倍。`proxy_cache_lock` 没开 + 热点 key 过期瞬间 = 缓存反代变 DDOS 放大器。

### 4.6 分层限流防刷

```nginx
limit_req_zone  $binary_remote_addr zone=ip_all:10m    rate=30r/s;
limit_req_zone  $binary_remote_addr zone=ip_login:10m  rate=1r/s;
limit_req_zone  $http_authorization zone=api_key:10m   rate=100r/s;  # 按API Key

server {
    limit_req zone=ip_all burst=50 nodelay;      # 全站兜底
    limit_conn ip_conn 20;
    limit_req_status 429;
    limit_req_log_level warn;

    location /auth/login { limit_req zone=ip_login burst=3 nodelay; proxy_pass ...; }
    location /api/       { limit_req zone=api_key burst=100 nodelay; proxy_pass ...; }
}
```
**取舍**：新规则 `limit_req_dry_run on` 跑一周看 `$limit_req_status` 分布再切；`$http_authorization` 做键时空值全落同一状态，必须叠 IP 兜底层；zone 容量按状态数反推（公式⑨：活跃 key 数 ÷ 8000 = zone MB）。

### 4.7 S3/MinIO 网关（大 body 流式，贴合内部 MinIO 场景）

```nginx
upstream minio_s3 {
    zone minio 64k;
    server 127.0.0.1:12888;
    keepalive 32;
}
server {
    listen 443 ssl;
    http2 on;
    server_name s3.example.com;
    ssl_certificate     /etc/nginx/tls/s3.pem;
    ssl_certificate_key /etc/nginx/tls/s3.key;

    client_max_body_size 0;          # S3 单体上传可达 5GB
    client_body_timeout 300s;

    location / {
        proxy_pass http://minio_s3;
        proxy_http_version 1.1;
        proxy_set_header Host $host;          # ⚠️ S3 v4 签名绑定 Host，动它=SignatureDoesNotMatch
        proxy_request_buffering off;          # 上传流式：不落盘、内存低
        proxy_buffering off;                  # 下载流式
        proxy_read_timeout 300s;
        proxy_send_timeout 300s;
        proxy_connect_timeout 3s;
        proxy_next_upstream error timeout;    # body 已发送后不可重试（透传固有限制）
    }
}
```
**网络账**：跨机部署时机器带宽 = 客户端↔nginx + nginx↔MinIO 双份流量；同机 127.0.0.1 回环不占物理网卡但 CPU 拷贝仍在。

### 4.8 HTTP/3 (QUIC)

```nginx
server {
    listen 443 quic reuseport;      # UDP 443；reuseport 全局只能一处
    listen 443 ssl;                 # TCP 并存回退
    http2 on;
    http3 on;
    add_header Alt-Svc 'h3=":443"; ma=86400' always;
    quic_retry on;
}
```
**取舍**：防火墙放行 **UDP 443**（h3 不生效第一步查 UDP）；QUIC 是 CVE 高发区，补丁节奏跟不上的团队只在灰度域名开；收益场景是弱网/高 RTT 移动端。

### 4.9 TCP/UDP 四层（stream）

```nginx
stream {
    log_format basic '$remote_addr [$time_local] $protocol $status '
                     '$bytes_sent $bytes_received $session_time';
    access_log /var/log/nginx/stream.log basic;

    upstream mysql_pool {
        zone mysql 64k;
        server 10.0.0.31:3306 max_fails=3 fail_timeout=15s;
        server 10.0.0.32:3306 backup;
    }
    server {
        listen 3306;
        proxy_pass mysql_pool;
        proxy_timeout 1h;            # 默认10m，DB/MQ 长连接必调
        proxy_socket_keepalive on;
    }
}
```
**取舍**：stream 与 http 两套独立配置树；四层无 URI，均衡按连接，`hash $remote_addr consistent` 做粘性；1.31.4 起支持 PROXY protocol v2。

### 4.10 鉴权后下载（X-Accel-Redirect）

```nginx
location /download/ {
    proxy_pass http://auth_backend/download_check/;
    proxy_set_header X-Original-URI $request_uri;
    # 后端回 X-Accel-Redirect: /protected/xxx.zip
}
location /protected/ {
    internal;                        # 外部直连 404
    alias /data/files/;
    sendfile on;
    aio threads;
    limit_rate_after 20m;
    limit_rate 8m;
}
```
**取舍**：后端只做鉴权（几十字节），传输全由 nginx 扛——"动态鉴权 + 大文件"标准解法；alias 末尾斜杠规则要精确核对。

### 4.11 HA 部署形态与 systemd

单机 systemd 与容器运行要点（双机高可用详见系列 03 第 5 章）：

```ini
[Service]
Type=forking
PIDFile=/run/nginx.pid
ExecStartPre=/usr/sbin/nginx -t            # 坏配置挡在启动外
ExecReload=/usr/sbin/nginx -s reload
ExecStop=/usr/sbin/nginx -s quit
Restart=on-failure
RestartSec=3
LimitNOFILE=100000           # 必须覆盖 worker_rlimit_nofile
KillMode=mixed
```
**取舍**：reload 非原子切换（语法错则拒载旧配置继续服务，`-t` 前置兜底）；容器内 `nginx -g 'daemon off;'` + `stop_grace_period`。

---

## 5. 演算案例

三个案例把第 7 章公式算到底：**输入 → 推导 → 结论配置**。

### 5.1 案例A：企业官网（PV 型负载）

**输入**：日 PV 50 万；每 PV 30 请求；页面合计 1.2MB（压缩前）；峰值系数 4；服务器 4C8G，出口 100Mbps。

```
日均请求 QPS = 500000×30 ÷ 86400 ≈ 174
峰值 QPS（①）= 174 × 4 ≈ 700

带宽（②）: 700 × 40KB(压缩后均值) × 8 ≈ 224 Mbps  ← 超出口!
并发（③）: 700 × 0.05s ≈ 35 个活跃请求
连接槽（④）: 2×35 + 空闲keepalive(约500) ≈ 600 槽
```

**推导**：
1. **224Mbps > 100Mbps，必须 CDN**。静态资源（85%+ 请求）上 CDN 后源站 ≈ 105 QPS × 40KB × 8 ≈ **34 Mbps**，达标。
2. **并发/连接不是瓶颈**（600 槽远小于默认容量）。真正要调的只有缓存头策略。
3. **握手 CPU**：105 QPS 全握手对 RSA2048 勉强；**换 ECDSA + session_cache 后无压力**。

**结论**：CDN 承担静态；源站 `gzip_comp_level 5`、session 复用三件套、ECDSA 证书，其余默认。
**教训：PV 型瓶颈几乎永远在带宽，不在并发。**

### 5.2 案例B：软件下载站（带宽型，贴合 MinIO software bucket 实况）

**输入**：bucket 实况 118.7GB / 2214 objects → **平均文件 55MB**；日下载 3 万次；峰值系数 10；4C8G，出口 1Gbps（125MB/s）。

```
到达速率: 30000/86400 ≈ 0.35 个/s；峰值 3.5 个/s
总带宽（⑤）= 3.5 × 55MB = 192MB/s ≈ 1.5 Gbps  ← 超出口!
（限速改变不了这个数，只有并发限制能排队）
```

**推导**：
1. **出口瓶颈**：1Gbps 最多 125÷55 ≈ **2.3 个文件/秒**，峰值 3.5 超出部分用 `limit_conn` 排队。
2. **单连接限速设计（⑥）**：`limit_rate 5m` + `limit_conn 3` → 单 IP 15MB/s；`limit_rate_after 10m` 前 10MB 全速，8 秒内下载正常启动。
3. **并发（⑤）**：t = 55÷5 = 11s → 峰值并发 = 3.5×11 ≈ **39 个**；槽 ≈ 100（静态×1），充裕。
4. **磁盘**：sendfile 下读盘 ≥ 发网——192MB/s 机械盘（~150MB/s）扛不住，**SSD 必备** + `aio threads`。
5. **跨地域慢（⑩）**：RTT 200ms 单连接 ~20MB/s 上限 → 多线程（`max_ranges 5`）或 CDN。

**结论**：SSD、`sendfile+tcp_nopush+aio+directio`、`limit_conn 3`、`limit_rate_after 10m + limit_rate 5m`、`max_ranges 5`。
**教训：带宽型先算"到达速率×文件大小 vs 出口"，再谈限速参数。**

### 5.3 案例C：API 网关（QPS 型负载）

**输入**：峰值 2000 QPS；请求体 1KB（POST 为主）；响应 4KB（gzip 后 1.5KB）；上游 RT 30ms；8C16G，8 worker；上游 3 台。

```
出站（②）: 2000 × 1.5KB × 8 ≈ 24 Mbps
入站（②）: 2000 × 1KB × 8 ≈ 16 Mbps
活跃并发（③）: L = 2000 × 0.035 ≈ 70
连接槽（④）: 2×70 + Waiting(实测~300) ≈ 500 槽（8×1024 充裕）
```

**推导**：
1. **上游端口账（⑦，本章最关键一算）**：
   - 无 keepalive：2000 conn/s > **1075/s 端口上限** → **TIME_WAIT 耗尽，随机 502**。
   - 有 keepalive（1.29.7+ 默认）：新建 = 2000÷1000 = 2 conn/s。
   - 池校验：活跃上游连接 70÷8≈9/worker < `keepalive 32`；后端总连接 ≈ 70+8×32=326，3 台各摊 ~109，**后端要能承受**。
2. **TLS**：SDK 复用 50/连接 → 40 握手/s 无压力；客户端不复用 → 2000 握手/s → RSA2048 需 2 核专职；配复用三件套 + ECDSA 兜底。
3. **zone 容量（⑨）**：按 API Key 限流、活跃 key 5 万 → `10m`（8000 keys）不够，**要 64m**。
4. **worker_connections**：500×1.5=750 最低，洪峰余量小 → 设 4096。
5. **CPU**：解析+gzip(0.1核)+TLS 全机 <1 核——**API 网关瓶颈永远在 upstream，不在 nginx**。

**结论**：`keepalive 64`（显式）、`zone api 64k`、`limit_req_zone api_key:64m`、`worker_connections 4096`、`proxy_connect_timeout 3s`。
**教训：QPS 型先算端口/TIME_WAIT 账和 zone 容量，连接数本身反而不是事。**

---
