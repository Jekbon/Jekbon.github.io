---
title: "Nginx（01）：版本、架构与模块地图"
date: 2026-12-03T08:00:00+08:00
draft: false
description: "版本选型与变更风险（Stable/Mainline/CVE 高发区）、master/worker 运行模型、安装方式（编译参数表/包管理/Docker）、配置体系（上下文/继承/location 优先级）、模块地图（官方模块清单 + 9 个运维高频模块精讲）。"
tags: ["Nginx", "架构", "模块", "安装"]
series: "Nginx 运维"
---

> 整理自 nginx.org 官方文档与 CHANGES（默认值与关键语义均已逐条核实），整理时间 2026-12。当前版本：Stable 1.30.8 ｜ Mainline 1.31.10。
>
> **本系列**：[01 版本、架构与模块地图](/posts/nginx-01-deploy/) · [02 调优、容量推导与场景实战](/posts/nginx-02-ops/) · [03 系统调优、高可用与排障](/posts/nginx-03-scale/) · [04 故障排查与流量治理实战](/posts/nginx-04-troubleshoot/)

## 1. 版本选型与变更风险

### 1.1 分支与节奏

| 分支 | 当前 | 规律 | 定位 |
|------|------|------|------|
| Stable | **1.30.8** | 偶数（1.28/1.30…） | 功能冻结，只收 bug/安全修复，生产默认 |
| Mainline | **1.31.10** | 奇数（1.29/1.31…） | 新特性先行，每 4~6 周一个补丁版 |

- 源码：`https://nginx.org/download/nginx-1.30.8.tar.gz`
- 变更日志：`CHANGES-1.30`（stable）/ `CHANGES`（mainline）
- 节奏：约一年一次 mainline→stable 转正（1.29→1.30 已发生）。

### 1.2 近两年行为变化（升级前逐条对照）

| 版本 | 变化 | 影响 |
|------|------|------|
| **1.29.7**（2026-03-24） | `proxy_http_version` 默认 1.0→**1.1**；upstream `keepalive` **默认启用**（`keepalive 32 local`）；不再向上游发 `Connection` 头 | 后端连接复用激增：注意后端最大连接数与残留连接状态的中间件；只支持 1.0 的老后端显式降级 |
| 1.29.6 | 开源版新增 `sticky` 会话亲和 | 可替代 ip_hash |
| 1.29.4 | proxy 支持 HTTP/2 后端；ECH | 新能力 |
| 1.29.3 | `add_header_inherit`/`add_trailer_inherit` | 解决数组型指令子级覆盖父级的老坑 |
| 1.27.3（2024-11-26） | **TLSv1/TLSv1.1 默认禁用** | 老客户端（XP/旧 Android/工控终端）握手失败，需评估 |
| 1.27.3 | upstream `server` 支持 `resolve` | 容器/DNS 后端免重启感知 IP 变化 |

### 1.3 CVE 高发区（决定补丁优先级）

2026 年 CVE 密度显著升高，集中在：**HTTP/3（QUIC）**（连接迁移欺骗、UAF、堆溢出）、**rewrite/alias/try_files**（溢出与路径越界，部分可 RCE）、**HTTP/2 流控**、**resolver/TLS 票据**、**mail/stream**。启用哪块，哪块就是升级优先项。策略：生产跟随 Stable 每月滚动小版本。

---

## 2. 架构与运行模型

### 2.1 多进程模型

```mermaid
%%{init: {"flowchart": {"nodeSpacing": 20, "rankSpacing": 30, "padding": 6}, "themeVariables": {"fontSize": "13px"}}}%%
flowchart TB
    M["master<br/>读配置、绑端口、管 worker（root 运行以绑 80/443）"]
    W1["worker"]
    W2["worker"]
    W3["worker<br/>处理请求（user 指令的低权限账号）"]
    CM["cache manager / loader<br/>仅启用缓存时存在"]
    M --> W1
    M --> W2
    M --> W3
    W1 -.-> CM
```

- worker 数 = CPU 核数最佳（`worker_processes auto`）；worker 间无共享状态（除显式声明的共享内存 zone）。
- 一个 worker 内一次阻塞调用（慢盘读、同步 DNS、阻塞脚本）会冻住该 worker 的全部连接——阻塞逻辑必须下沉到后端。

### 2.2 事件驱动

- Linux epoll / BSD kqueue 自动选择，无需手写 `use`。
- 单 worker 支撑上万并发连接；IO 密集（反代/静态/API 网关）是主场。
- 并发上限 = `worker_processes × worker_connections`（反代场景实际减半，见系列 02 第 2 章公式④）。

### 2.3 目录与文件布局

| 场景 | 配置 | 站点根 | 日志 | 模块 |
|------|------|--------|------|------|
| 源码编译（默认 prefix `/usr/local/nginx`） | `conf/nginx.conf` | `html/` | `logs/` | `modules/` |
| Debian/Ubuntu | `/etc/nginx/nginx.conf` + `sites-available/`、`conf.d/` | `/var/www/html` | `/var/log/nginx/` | `/usr/lib/nginx/modules` |
| RHEL/CentOS | `/etc/nginx/nginx.conf` + `conf.d/` | `/usr/share/nginx/html` | `/var/log/nginx/` | `/usr/lib64/nginx/modules` |

关键文件：`nginx.conf`（主配置）、`mime.types`、`nginx.pid`、`access.log`/`error.log`。

---

## 3. 安装方式

### 3.1 源码编译

```bash
./configure \
  --prefix=/usr/local/nginx \
  --user=nginx --group=nginx \
  --with-http_ssl_module \
  --with-http_v2_module \
  --with-http_v3_module \
  --with-http_realip_module \
  --with-http_stub_status_module \
  --with-stream --with-stream_ssl_module \
  --with-http_gunzip_module --with-http_gzip_static_module
make -j$(nproc) && make install
```

**常用 configure 参数：**

| 参数 | 说明 |
|------|------|
| `--prefix=` / `--user/--group` | 安装根目录 / worker 账号 |
| `--with-http_ssl_module` | HTTPS 必需 |
| `--with-http_v2_module` / `--with-http_v3_module` | HTTP/2（1.25.1 起默认）/ HTTP/3 |
| `--with-stream`（`--with-stream_ssl_module`） | 四层 TCP/UDP 代理 |
| `--with-http_stub_status_module` | 状态监控 |
| `--with-http_realip_module` | 取真实客户端 IP（CDN/LB 后） |
| `--with-http_gzip_static_module` / `--with-http_gunzip_module` | 预压缩文件直发 / 解压 |
| `--add-module=` / `--add-dynamic-module=` + `--with-compat` | 第三方模块（静态/动态） |

### 3.2 包管理

```bash
apt install nginx          # Debian/Ubuntu
yum install nginx          # RHEL 系（EPEL 或官方源）
```

### 3.3 Docker

```bash
docker run -d -p 80:80 -p 443:443 \
  -v $PWD/nginx.conf:/etc/nginx/nginx.conf:ro \
  -v $PWD/site:/usr/share/nginx/html:ro \
  nginx:1.30
```

---

## 4. 配置体系

### 4.1 上下文层级

```
main（顶层）
├── events      # 连接处理
├── http        # 七层
│   ├── server → location
│   ├── upstream
│   └── map / geo / limit_req_zone ...
├── stream      # 四层（与 http 独立，互不继承）
└── mail
```

### 4.2 继承规则与 location 优先级

- 父层指令默认被子层继承；**数组型指令**（`add_header` 等）子级会**覆盖**父级（1.29.3 起可用 `add_header_inherit` 改为追加）。
- location 匹配优先级（高→低）：`= 精确` → `^~ 前缀(禁正则)` → `~ / ~* 正则(按书写顺序)` → `普通前缀(最长优先)`。

### 4.3 include 拆分

```nginx
http {
    include       mime.types;
    include       conf.d/*.conf;              # 站点
    include       upstreams/*.conf;           # 上游
    include       snippets/tls-common.conf;   # TLS 基线
}
```

---

## 5. 模块地图

### 5.1 覆盖状态总览

前文已详细覆盖的（在各章散落）：`http_core`（2/7/9 章）、`proxy`（6/9/10 章）、`upstream`（6/8/15 章）、`ssl`（6/7 章）、`http_v2`/`http_v3`（6/9 章）、`gzip`（6 章）、`limit_req`/`limit_conn`（6/9 章）、`stub_status`（12 章）、`stream`（9/15 章）、`log`（12 章）、`mp4`（提及）、`autoindex`（9 章）、`auth_basic`（13 章）、`rewrite`（CVE 警示）。

本章补齐其余运维高频模块。**先记两个元规则**：

- **非默认编译的模块必须在 configure 时显式开启**，否则配置写了对也不生效（报 unknown directive）。常用非默认编译项：`--with-http_ssl_module`（v2 默认含但 v3/真实 IP/状态页不含）看 3.1 参数表。
- **商业版专属**（开源没有）：`health_check`（主动健康检查）、`queue`（排队）、`slow_start`、`session_drain`、`ntlm`、`upstream_zone` 的部分能力、`proxy_next_upstream` 的 `denied` 条件（1.29.3 起）。**开源版里照抄商业文档的指令会直接 unknown directive**。

### 5.2 模块总清单（http / stream / mail / 核心）

**http 模块（按运维用途分组）：**

| 组 | 模块 | 默认编译 | 前文覆盖 | 本节 |
|----|------|----------|----------|------|
| 访问控制 | `auth_basic`、`access`（allow/deny）、`auth_request`、`auth_jwt`（商业）、`secure_link` | basic/access 有，auth_request/secure_link 无 | 13 章 | 5.3.1 / 5.3.5 |
| 客户端真实 IP | `realip` | 无 | — | 5.3.2 |
| 压缩与传输 | `gzip`、`gzip_static`、`gunzip`、`brotli`(第三方) | gzip 系默认有 | 5 章 | — |
| 内容处理 | `rewrite`、`sub`（响应体替换）、`addition`（尾部注入）、`charset`、`image_filter` | rewrite/sub 有，image_filter 无 | — | 5.3.7 |
| 缓存与加速 | `proxy`、`fastcgi`、`uwsgi`、`scgi`、`cache_purge`(第三方) | 全默认有 | 5/8 章 | — |
| 负载均衡 | `upstream`（hash/least_conn/sticky/keepalive） | 默认有 | 5/7 章 | — |
| 限流限速 | `limit_req`、`limit_conn`、`slice`、`mirror` | 前二者默认有 | 5 章 | 5.3.3 / 5.3.4 |
| 静态媒体 | `autoindex`、`mp4`、`flv`、`image_filter` | autoindex/mp4/flv 有 | — | 5.3.7 |
| 地理与分流 | `geo`、`map`、`split_clients`、`geoip` | geo/map 默认有 | 9 章 | 5.3.6 / 5.3.8 |
| 可观测 | `stub_status`、`log` | 无/有 | 12 章 | — |
| HTTP 特性 | `http_v2`、`http_v3`、`early_hints`（1.29.0+）、`json`（1.31.5+）、`tunnel`（1.31.0+） | v2 默认，v3/其他无 | 5/9 章 | — |

**stream 模块：**

| 模块 | 默认编译 | 用途 | 前文覆盖 |
|------|----------|------|----------|
| `stream core`（proxy_pass/proxy_timeout） | `--with-stream` | 四层 TCP/UDP 代理 | 9 章 |
| `stream_ssl` | 无 | 四层 TLS 终止 | 9 章 |
| `stream_ssl_preread` | 无 | **SNI/ALPN 分流**（单端口多后端的关键） | 5.3.9 |
| `stream_realip` | 无 | 四层取真实 IP（PROXY protocol） | 提及 |
| `stream_geoip` / `stream_map` / `stream_split_clients` | 无 | 四层分流/灰度 | — |

**mail 模块**（`--with-mail` + `--with-mail_ssl_module`）：邮件代理（SMTP/POP3/IMAP 认证转发，配合 `auth_http` 回调后端做认证）。运维场景少，用到再看官方文档。

### 5.3 运维高频模块精讲（9 个，示例均为官方文档原样）

#### 5.3.1 auth_request —— 子请求鉴权（微服务网关标配）

把"这个请求允许吗"交给一个内部子请求（通常打给认证服务），根据其状态码放行/拒绝：

```nginx
location /private/ {
    auth_request /auth;          # 默认 off
    ...
}

location = /auth {
    internal;                    # 外部不可直接访问
    proxy_pass              http://auth_backend/verify;
    proxy_pass_request_body off;           # 不传请求体
    proxy_set_header Content-Length  "";
    proxy_set_header X-Original-URI $request_uri;   # 告诉认证服务原始 URI
}
```

**裁决规则**：子请求 **2xx = 放行**；**401/403 = 拒绝**（401 会把子请求的 `WWW-Authenticate` 头透传给客户端）；**其他状态码 = 500 错误**（认证服务自身异常）。
**配套**：`auth_request_set $variable value;`（默认无）在子请求完成后设变量，典型用途把用户 ID 从认证服务响应头取出来传给后端：`auth_request_set $auth_user $upstream_http_x_user;` 然后后端 location 里 `proxy_set_header X-User $auth_user;`。
**取舍**：与 X-Accel-Redirect（8.10）是姊妹模式——auth_request 管"进得来吗"，X-Accel-Redirect 管"给你哪个文件"；可组合使用。认证服务要快（每个请求都多一跳），给它的 location 单独配短超时和 `proxy_cache`（把短 TTL 的鉴权结果缓存住可大幅降认证服务压力）。
**编译**：`--with-http_auth_request_module`。

#### 5.3.2 realip —— 取真实客户端 IP（LB/CDN 后必配）

`$remote_addr` 默认是"直接连你的那个 IP"——LB/CDN 后面全是 LB 的 IP，日志、限流（`$binary_remote_addr` 做键）、geo/geoip 全部失真：

```nginx
set_real_ip_from  10.0.0.0/8;        # 信任的代理段（必配，无默认）
set_real_ip_from  192.168.1.0/24;
real_ip_header    X-Forwarded-For;   # 默认 X-Real-IP
real_ip_recursive on;                # 默认 off
```

**recursive 的语义（官方定义）**：`off` 时取 XFF 的**最后一个地址**（往往是代理自身）；`on` 时从后往前跳过所有"受信代理"地址，取**最后一个非受信地址**。
例：信任 `192.168.1.0/24`，请求头 `X-Forwarded-For: 203.0.113.5, 192.168.1.10`——
`off` → 取 192.168.1.10（错了，是代理）；`on` → 取 203.0.113.5（真实客户端）。

**安全边界**：XFF 头客户端可伪造，所以**只有来自 `set_real_ip_from` 受信源的请求**才会改写 `$remote_addr`；非受信来源直接忽略该头。因此受信列表必须精确（CDN 的 IP 段从官方文档拿全），漏配 = 拿到 CDN IP，错配（信任过宽）= 被伪造 IP 骗过限流/审计。
**编译**：`--with-http_realip_module`。四层等价物：`--with-stream_realip_module`（PROXY protocol）。

#### 5.3.3 slice —— 大文件缓存切片（视频/大包缓存反代必配）

把大响应切成固定大小的片段分别缓存：客户端请求大文件中间一段，nginx 只回源取**那一片**——全量缓存（8.5 场景）对 4GB 视频是无解的，slice 解决它：

```nginx
location / {
    slice             1m;                              # 默认 0（禁用）
    proxy_cache       cache;
    proxy_cache_key   $uri$is_args$args$slice_range;   # ⚠️ 必须把 $slice_range 进 key
    proxy_set_header  Range $slice_range;              # ⚠️ 必须传给上游
    proxy_cache_valid 200 206 1h;                      # ⚠️ 必须允许缓存 206
    proxy_pass        http://origin;
}
```

**三个必须**（缺一不可，缺了就整文件回源或缓存错乱）：`$slice_range` 进 cache key、作为 Range 头传上游、`proxy_cache_valid 200 206`。前提：**上游支持 Range 并回 206**（nginx 自身/MinIO/视频服务器都支持）。
**收益**：① Range 请求只回源对应切片；② 切片级淘汰，热点小段常驻；③ 断点续传/拖动进度条场景命中率数量级提升。
**代价**：上游收到的全是 Range 请求（不支持 Range 的上游直接废掉此模块）；`slice` 太小 → 子请求数和缓存文件数暴涨（官方警告 excessive memory usage / large number of files），**1m~10m 常规取值**；与 `proxy_cache_background_update` 的子请求配合有已知问题（官方注明该场景不发 Range）。
**编译**：`--with-http_slice_module`。

#### 5.3.4 mirror —— 流量镜像（生产流量压测/灰度验证）

把生产请求复制一份发给测试环境，**镜像响应被丢弃、不影响主请求**：

```nginx
location / {
    mirror /mirror;
    proxy_pass http://backend;
}

location = /mirror {
    internal;
    proxy_pass http://test_backend$request_uri;
}
```

- 同一 level 可写多条 `mirror`（一比多复制，分别打不同测试集群）。
- `mirror_request_body` 默认 `on`：请求体也镜像；⚠️ 注意 on 时会**隐式关闭** `proxy_request_buffering off`（流式上传失效）——大上传接口做镜像要用 `mirror_request_body off` + `proxy_pass_request_body off`（官方文档第二个示例）。
- **运维要点**：镜像子请求**失败无声**（不告警不影响主请求），测试环境挂了没人知道，需独立监控 test_backend；镜像流量 = 主流量 1:1，**测试集群要按生产规模准备**；压测场景注意测试端服务与生产**配置同构**，否则压测结果无效。
- **编译**：默认构建（无需 configure 项），1.13.4+。

#### 5.3.5 secure_link —— 防盗链 URL 签名（下载站限权直链）

URL 带 MD5 签名 + 过期时间，签名不符 403、过期 410——比 Referer 防盗链（可伪造）可靠：

```nginx
location /s/ {
    secure_link $arg_md5,$arg_expires;
    secure_link_md5 "$secure_link_expires$uri$remote_addr secret";   # 表达式+密钥

    if ($secure_link = "") { return 403; }   # 签名不符
    if ($secure_link = "0") { return 410; }  # 已过期
    # $secure_link = "1" → 合法
}
```

**签名生成**（与 `secure_link_md5` 表达式严格对应，官方示例）：

```bash
echo -n '2147483647/s/link127.0.0.1 secret' | \
    openssl md5 -binary | openssl base64 | tr +/ -_ | tr -d =
```
即：`过期时间戳 + $uri + $remote_addr + 密钥`。注意表达式里绑了 `$remote_addr`——**链接只对生成时指定的 IP 有效**（不绑 IP 就去掉该项，表达式两端同步改）。密钥 `secret` 放配置里，泄露=全部直链裸奔，定期换。
**取舍**：与 8.10 X-Accel-Redirect 对比——secure_link 是"**无状态**"（链接自带签名，nginx 独立校验，后端零参与），X-Accel-Redirect 是"**有状态**"（每次请求都过后端鉴权）。下载量大、权限模型简单（时效+IP）用 secure_link；权限复杂（用户级别、配额）用 X-Accel-Redirect。
**编译**：`--with-http_secure_link_module`。

#### 5.3.6 split_clients —— 灰度发布/A-B 测试

按哈希值把流量切比例，同一个用户永远落同一个桶（哈希稳定性）：

```nginx
split_clients "${remote_addr}AAA" $variant {    # 仅 http 上下文
    0.5%    .one;
    2.0%    .two;
    *       "";            # 其余 97.5%
}
# 用法：index index${variant}.html  →  部分用户拿到 index.one.html（新版）
```

- 哈希源串用 MurmurHash2 均匀分布；比例相加 ≤100%，`*` 收尾兜底。
- 灰度逐步放量：改百分比 → reload（秒级生效）→ 观察错误率 → 加量。比"按 header/cookie 判断"的 map 方式简单，但**不能手动指定某人进灰度**（那用 `map $cookie_gray` 自己写）。
- 源串加固定盐（`AAA`）是为了和其他按 IP 哈希的场景错开分桶，避免同一批用户总当小白鼠。

#### 5.3.7 sub / image_filter / mp4 —— 内容处理三件套

**sub —— 响应体字符串替换**（默认编译）：

```nginx
sub_filter 'http://old.example.com' 'https://new.example.com';
sub_filter_once off;              # 默认 on（只替换第一处）
sub_filter_types text/html;       # 默认 text/html，JSON API 需加 application/json
```
迁移期域名替换/老数据修复用。⚠️ 与 `gzip` 冲突：nginx 会自动对 sub_filter 的响应禁用上游 gzip（拿到解压内容才能替换），CPU 略升；**替换后 Content-Length 失效变 chunked**，严格校验 Content-Length 的下游会炸。

**image_filter —— 动态缩图**（默认不编译，`--with-http_image_filter_module`，依赖 libgd）：

```nginx
location /img/ {
    image_filter resize 150 100;      # off/test/size/rotate 90|180|270/resize W H/crop W H
    image_filter_buffer 1M;           # 默认 1M；图超 buffer → 415（用 error_page 415 兜住）
    image_filter_jpeg_quality 75;     # 默认 75，>95 官方不建议
    error_page 415 = /empty;
}
```
原图大、缩略图规格多的场景省大量存储（存原图，出图实时生成）；热点图配 `proxy_cache` 缓存结果。CPU 比预压缩方案高，大流量站用预生成 + gzip_static 思路替代。

**mp4 —— 视频 seek 支持**（默认编译）：`.mp4` 请求带 `?start=秒` 参数从任意位置开始传，配合 `mp4_buffer_size`/`mp4_max_buffer_size`；视频站基础件，另需 `--with-http_mp4_module`。

#### 5.3.8 geoip —— 按地理/ASN 分流

```nginx
http {
    geoip_country  /etc/nginx/geo/GeoLite2-Country.mmdb;
    geoip_city     /etc/nginx/geo/GeoLite2-City.mmdb;
    geoip_org      /etc/nginx/geo/GeoLite2-ASN.mmdb;    # ASN/组织
    geoip_proxy    10.0.0.0/8;          # LB 后受信代理（语义同 realip）
    geoip_proxy_recursive on;
}
# 用法：按国家拒绝/分流
map $geoip_country_code $blocked {
    default 0;  XX 1;  YY 1;
}
if ($blocked) { return 403; }     # 更优雅的写法是 map + return 组合进 server
```

- 提供 `$geoip_country_code/city/latitude/longitude/...`、`$geoip_org`（ASN）等变量。
- **1.31.7 起（mainline）支持 MaxMind DB（.mmdb）格式**（需 libmaxminddb）；老 .dat 格式仍支持（需 GeoIP Legacy C 库）。MaxMind 免费库需注册下载，.mmdb 是当前主流。
- `geoip_proxy` + `geoip_proxy_recursive` 的语义与 5.3.2 realip 完全同构——LB 后面必须配，否则查到的是 LB IP。
- 典型运维用途：地区路由（就近机房）、合规拦截、异常来源分析（ASN=数据中心=疑似爬虫）。
- **编译**：`--with-http_geoip_module`。

#### 5.3.9 stream_ssl_preread —— 单端口 SNI/ALPN 分流（四层网关核心件）

只读 TLS ClientHello 不解密，按 SNI 域名/ALPN 协议把**一个端口**的流量分给不同后端——四层世界的 `server_name`：

```nginx
stream {
    map $ssl_preread_server_name $name {
        git.example.com      git_backend;
        db.example.com       db_backend;
        default              web_backend;
    }
    upstream git_backend { server 10.0.0.21:22; }
    upstream db_backend  { server 10.0.0.31:3306; }
    upstream web_backend { server 10.0.0.41:443; }

    server {
        listen 443;                 # 只占一个 443，背后 N 个服务
        proxy_pass $name;
        ssl_preread on;             # 默认 off，必配
    }
}
```

- 三个变量：`$ssl_preread_server_name`（SNI）、`$ssl_preread_alpn_protocols`（1.13.10+，如按 ALPN 分 h2 与非 h2 流量）、`$ssl_preread_protocol`（1.15.2+，客户端最高 TLS 版本）。
- **nginx 本身不解密不持证书**，TLS 由后端服务自己终止（证书在后端配）——它就是一台基于 SNI 的"TCP 路由器"。
- 运维痛点解法：一台公网机跑多个 TLS 服务（SSH over 443 / 数据库 / 多域名 web）而 IP 只有一个；配合 `hash $ssl_preread_server_name consistent` 做会话粘性。
- **编译**：`--with-stream_ssl_preread_module`（默认不编译）。

### 5.4 选择清单：按需求找模块

| 你要做什么 | 用什么 | 章节 |
|-----------|--------|------|
| LB/CDN 后拿真实 IP 做日志/限流 | realip | 5.3.2 |
| 每请求过认证服务 | auth_request | 5.3.1 |
| 大文件/视频缓存反代 | slice + proxy_cache | 5.3.3 + 8.5 |
| 生产流量复制到测试 | mirror | 5.3.4 |
| 下载直链防盗链 | secure_link | 5.3.5 |
| 灰度/A-B 放量 | split_clients / map | 5.3.6 |
| 地区/ASN 拦截分流 | geoip / geo / map | 5.3.8 |
| 一个 IP 跑多个 TLS 服务 | stream_ssl_preread | 5.3.9 |
| 响应体域名替换 | sub_filter | 5.3.7 |
| 动态缩略图 | image_filter | 5.3.7 |
| 视频 seek | mp4 | 5.3.7 |
| 鉴权后回本地文件 | X-Accel-Redirect | 8.10 |
| 四层 TCP/UDP 代理 | stream | 9 章 |

---
