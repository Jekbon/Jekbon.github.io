---
title: "Kong Gateway（01）：版本、部署模式与安装配置"
date: 2026-12-02T08:00:00+08:00
draft: false
description: "版本线与选型（OSS/Enterprise/Konnect）、三种部署模式（传统/DB-less/Hybrid）、端口与网络规划、安装方式（包安装/Docker/Konnect）、kong.conf 配置速查（含数据库读写分离）。"
tags: ["Kong", "网关", "部署", "配置"]
series: "Kong Gateway 运维"
---

> 整理自 Kong Gateway 官方文档，整理时间 2026-12-02。
>
> **本系列**：[01 版本、部署模式与安装配置](/posts/kong-01-deploy/) · [02 容量、数据库与 Hybrid 运维](/posts/kong-02-ops/) · [03 监控、安全与规模化](/posts/kong-03-scale/) · [04 故障排查实战](/posts/kong-04-troubleshoot/)

## 1. 版本线与选型

### 1.1 关键事实：OSS 与 Enterprise 已经分叉

这是 2026 年部署 Kong 最容易踩的坑：

| 版本线 | 最新版本 | 发布日期 | 说明 |
|---|---|---|---|
| **Kong Gateway Enterprise** | **3.16.0.4** | 2026-11-30 | 官网 changelog 只覆盖这条线 |
| **Kong Gateway OSS（开源）** | **3.9.5** | 2026-11-19 | 只出 3.9.x 补丁，主线停在 3.9 |

- 开源线**只维护 3.9.x 的补丁版本**（3.9.0 → 3.9.5），3.10 及以后的新功能不再进入开源版本。
- GitHub Releases 页面本身**没有**正式的 EOL 或分叉声明，但从发布节奏可明确看出：3.10/3.11/…/3.16 全部是 Enterprise 专属。
- 官网 `gateway/changelog` 页面自述为 *"Changelog for supported Kong Gateway **Enterprise** versions"*。

**运维含义**：
- 如果新项目要用 3.10+ 的能力（增量配置同步、OpenTelemetry 增强、MCP Tool ACL、PCI DSS 4.0、FIPS 140-3 等），必须有商业 license。
- 如果坚持纯开源，实际能拿到的最高版本是 **3.9.5**，且后续只有安全/bugfix 补丁。
- 从 3.10 起 **free mode 已被弃用**，官方明确"未来版本会把无 license 的网关当作 license 过期处理"。

### 1.2 版本号格式

```
{MAJOR}.{MINOR}.{PATCH}.{ENTERPRISE_PATCH}
   3    .  16   .   0   .       4
```

第四段是 Enterprise 专属补丁号。同一个 minor 版本下，Enterprise 补丁会持续累积（如 3.16.0.0 → 3.16.0.4）。

### 1.3 支持周期与 LTS

- **普通 minor 版本**：发布后支持 **1 年**，之后再给 **12 个月 sunset**（只提供升级协助，不出补丁）。
- **LTS 版本**：支持 **3 年**。从 2027 年起每年 3 月发布一个 LTS，相邻 LTS 有 2 年重叠。

**当前受支持版本（截至 2026-12）**：

| 版本 | 类型 | 发布日期 | 完整支持截止 |
|---|---|---|---|
| **3.14** | **LTS** | 2026-04-07 | **2029-04-07** |
| **3.10** | **LTS** | 2025-03-27 | **2028-03-31** |
| 3.16 | 常规 | 2026-09-15 | 2027-09-15 |
| 3.15 | 常规 | 2026-07-02 | 2027-07-02 |
| 3.13 | 常规 | 2025-12-18 | **2026-12-18（本月到期）** |
| 3.12 / 3.11 | sunset | — | 已过完整支持，sunset 至 2027 |

**未来 LTS 路线**：3.18（2027-03）、3.22（2028-03）。

**选型建议**：
- 生产环境求稳 → **3.14 LTS**（支持到 2029-04），这是当前性价比最高的选择。
- 需要最新特性（AI Gateway、MCP 治理、FIPS 140-3）→ **3.16**，但要接受 2027-09 就得再升。
- 还在 3.13 的**必须在本月（2026-12-18）前规划升级**。
- 官方 LTS 升级路径：`2.8 → 3.4 → 3.10 → 3.14`，**不能跳级**，每级都有专门的升级指南和 `deck file convert` 配置转换工具。

---

## 2. 三种部署模式

### 2.1 对比总表

| 维度 | Traditional | Hybrid | DB-less |
|---|---|---|---|
| **数据库** | 所有节点连 PostgreSQL | 只有 CP 连 PostgreSQL | 不需要 |
| **节点角色** | 每节点既是 CP 又是 DP | CP / DP 分离 | 只有 DP 角色 |
| **配置存储** | PostgreSQL | CP→DB，DP→LMDB 本地缓存 | 内存（从 YAML/JSON 加载） |
| **Admin API** | 可写 | 仅 CP 可写 | **只读** |
| **Kong Manager** | 支持 | 支持（CP 上） | 受限 |
| **需 DB 的插件** | ✅ 完整支持 | ✅ 完整支持（CP 侧） | ❌ 不完全可用 |
| **适用场景** | 自管 + 需 DB 插件 | 多区域/多云、大规模 | GitOps / CI-CD |
| **可用平台** | 仅自管 | 自管 + Konnect | 仅自管 |

**需要数据库的插件典型例子**：cluster 策略的限流（Rate Limiting Advanced cluster 模式）、OAuth2。

### 2.2 Traditional 模式

**架构**：每个 Kong 节点都同时承担控制面和数据面职责，共享一个 PostgreSQL 存储 Routes/Services/Plugins 等实体。

**优点**：
- 唯一完整支持数据库依赖型插件的拓扑。
- 架构最简单，运维心智负担低。

**缺点与风险（官方明确列出）**：
- **安全爆炸半径大**：任一节点被攻破，"整个运行中的网关配置都会泄露"。
- Enterprise 节点上跑 Kong Manager 会**降低请求吞吐**，因为渲染分析数据需要昂贵计算。

**运维建议**：Kong Manager 尽量独立部署或不与高流量代理节点混部。

### 2.3 Hybrid 模式（生产主流）

**架构**：
- **Control Plane (CP)**：管理配置、提供 Admin API / Kong Manager，**独占数据库连接**。
- **Data Plane (DP)**：只代理流量，不连数据库，配置以 LMDB 文件（`dbless.lmdb`）缓存在本地 prefix 目录，可选用 cluster 证书密钥加密。

**优点**：
- 数据库故障**不影响 DP**，DP 用"最后一次已知配置"继续跑。
- 数据库流量大幅减少（只有 CP 连）。
- **DP 节点被攻破不会波及集群其他部分**。
- 可以在不同数据中心/地理区域/可用区部署 DP 组，**不需要为每组 DP 建本地数据库集群**。
- **3.10+ 支持增量配置同步**（`incremental_sync = on`），只推送变更部分而非全量配置。

**配置下发机制**：DP 启动时连 CP 的 cluster 端口，CP 推送全量配置；此后 CP 上任何 Admin API / Kong Manager / Konnect UI 操作都会触发向 DP 的更新推送。

### 2.4 DB-less 模式

**架构**：完全无数据库，实体保存在节点内存中，从声明式 YAML/JSON 文件加载。

**优点**：
- 依赖最少，无需管理数据库。
- 配置**始终是已知的原子状态**，不存在中间态。
- 天然契合配置存放在 Git 仓库的 CI/CD 流水线。

**缺点**：
- **Admin API 变为只读**（只能通过 `POST :8001/config` 整体替换）。
- 需要持久化数据到数据库的插件（如 cluster 模式限流）**不能完全工作**。
- 全量配置必须能装进内存。

### 2.5 托管选项（Konnect 相关）

| 模式 | Control Plane | Data Plane | 数据库 | 说明 |
|---|---|---|---|---|
| **Dedicated Cloud Gateways** | Konnect | Kong 全托管（AWS/Azure） | N/A | 你控制规格和地域，Kong 负责升级；Autopilot 模式自动扩缩；支持公网/私网 |
| **Serverless Gateways** | Konnect | 自动 provision | N/A | 轻量，**<30 秒**可部署，定位测试/预生产 |
| **Self-Hosted** | 自管 | 自管 | 自管 | 兼容 Konnect hybrid、Gateway hybrid、traditional、DB-less |

---

## 3. 端口与网络规划

### 3.1 端口清单

| 端口 | 配置项 | 用途 | 默认监听 | 暴露建议 |
|---|---|---|---|---|
| **8000** | `proxy_listen` | 代理 HTTP 流量 | `0.0.0.0:8000` | 对业务开放 |
| **8443** | `proxy_listen` | 代理 HTTPS（http2 ssl） | `0.0.0.0:8443` | 对业务开放 |
| **8001** | `admin_listen` | Admin API HTTP | `127.0.0.1:8001` | ⚠️ **严格限制** |
| **8444** | `admin_listen` | Admin API HTTPS | `127.0.0.1:8444` | ⚠️ **严格限制** |
| **8002** | `admin_gui_listen` | Kong Manager HTTP | — | 内网 |
| **8445** | `admin_gui_listen` | Kong Manager HTTPS | — | 内网 |
| **8005** | `cluster_listen` | CP 接受 DP 连接（mTLS） | `0.0.0.0:8005` | 仅 DP 可达 |
| **8006** | `cluster_telemetry_listen` | CP 接受 DP 遥测 | `0.0.0.0:8006` | 仅 DP 可达 |
| **8007** | `status_listen` | 健康检查 / 指标 | `127.0.0.1:8007` | 仅监控系统 |
| — | `stream_listen` | TCP/UDP 四层代理 | **`off`** | 按需开启 |
| **443** | — | Konnect 托管 CP 的 cluster 端口 | — | 出方向到 Konnect |

> 官方文档对 `admin_listen` 的原文强调：访问权限 *"should be restricted to Kong administrators only"*。

### 3.2 CP ↔ DP 通信规则

- **连接方向**：**DP 主动发起**连接到 CP（DP → CP），这对防火墙策略很关键 —— DP 侧只需出方向规则。
- **传输**：全部走安全 TCP，配置与遥测共用同一连接。
- **加密**：强制 **mTLS 双向握手**。
- **心跳**：DP 每 **30 秒**向 CP 发一次心跳；无响应时延迟 **5-10 秒**重连。
- **Konnect 场景**：CP 监听 **443** 而非 8005。

### 3.3 防火墙后有正向代理时

```ini
cluster_use_proxy = on
proxy_server      = http://user:pass@proxy.internal:3128   # 编码后的代理 URL
# HTTPS 代理额外需要：
proxy_server_ssl_verify  = on
lua_ssl_trusted_certificate = /etc/ssl/certs/ca-bundle.crt
```

改完必须 `kong reload` 才生效。**注意**：如果 CP/DP 之间存在 TLS 感知的代理，`cluster_mtls` **必须用 pki 模式**，且 `cluster_server_name` 要匹配 CP 主机名。

---

## 4. 安装方式

### 4.1 Linux 包安装（以 3.16 为例）

**Debian**：
```bash
curl -1sLf "https://packages.konghq.com/public/gateway-316/gpg.062FEF769BE6B8D4.key" \
  | gpg --dearmor | sudo tee /usr/share/keyrings/kong-gateway-316-archive-keyring.gpg > /dev/null

curl -1sLf "https://packages.konghq.com/public/gateway-316/config.deb.txt?distro=debian&codename=$(lsb_release -sc)" \
  | sudo tee /etc/apt/sources.list.d/kong-gateway-316.list > /dev/null

sudo apt-get update && sudo apt install -y kong-enterprise-edition=3.16.0.4
```

**Ubuntu**：同上，`distro=ubuntu&codename=noble`。
- 官方支持 codename：**Jammy / Noble / Resolute**，务必用 `lsb_release -sc` 确认。
- 额外提供 **FIPS 140-2** 和 **FIPS 140-3** 的 AMD64 二进制。

**RHEL / CentOS / Rocky（EL）**：
```bash
curl -1sLf "https://packages.konghq.com/public/gateway-316/config.rpm.txt?distro=el&codename=$(rpm --eval '%{rhel}')" \
  | sudo tee /etc/yum.repos.d/kong-gateway-316.repo

sudo yum -q makecache -y --disablerepo='*' --enablerepo='kong-gateway-316'
sudo yum install -y kong-enterprise-edition-3.16.0.4
```
提供 AARCH64 / X86_64 的 el9 `.rpm`，含 FIPS 140-2 / 140-3 变体。

**Amazon Linux**：同 yum 流程，`distro=amzn&codename=$(rpm --eval '%{amzn}')`，目标是 Amazon Linux 2023。

> 仓库路径里的 `gateway-316` 对应 3.16 版本线，换版本时要改成 `gateway-314` 等。
> **Windows 无原生安装器**，官方 FAQ 明确让用 Docker。

### 4.2 快速启动脚本

```bash
# Konnect 托管
curl -Ls https://get.konghq.com/quickstart | bash -s -- -k $KONNECT_TOKEN

# 本地自管（带 license）
curl -Ls https://get.konghq.com/quickstart | bash -s -- -e $KONG_LICENSE_DATA
```

### 4.3 Docker

**镜像**：`kong/kong-gateway:3.16.0.4`

官方还提供 **distroless 镜像**：只含 Kong 运行时及依赖，**无 shell、无包管理器、无 OS 工具链**，支持 `linux/amd64` 和 `linux/arm64`。

> ⚠️ **distroless 已知问题（3.15 changelog 记录）**：
> 1. 与 Kong Ingress Controller **不兼容** —— helper 容器缺 `rm` 二进制。
> 2. 意外终止后**无法重启** —— 残留 Unix socket 未清理。
> 生产环境慎用，排障时也没有 shell 可进。

**Docker Compose（Traditional + PostgreSQL）** —— 官方三服务模型：

| 服务 | 作用 |
|---|---|
| `kong-ee-database` | `postgres:latest` + healthcheck，卷 `kong_db_data:/var/lib/postgresql` |
| `kong-bootstrap` | 一次性容器，执行 `kong migrations bootstrap` 初始化 schema |
| `kong-cp` | Kong 本体，暴露 8000 / 8443 / 8001 / 8444 / 8002 / 8445 |

```bash
docker compose up -d

# 验证
curl -X GET "http://localhost:8001/" --no-progress-meter --fail-with-body

# 清理
docker compose down
```

关键点：
- 自定义 bridge 网络 `kong-ee-net` 隔离流量。
- `kong-cp` 依赖 bootstrap **成功完成**：`condition: service_completed_successfully`。
- 所有配置通过 **`KONG_` 前缀 + 大写**的环境变量注入：`KONG_DATABASE`、`KONG_PG_HOST`、`KONG_PG_DATABASE`、`KONG_PG_USER`、`KONG_PG_PASSWORD`、`KONG_ADMIN_LISTEN`、`KONG_ADMIN_GUI_LISTEN`、`KONG_LICENSE_DATA`。

**DB-less 容器**：设 `KONG_DATABASE=off` 并挂载声明式配置文件，或参考官方 read-only 模式指南。
**自定义镜像**：官方有 how-to 指南，基于预构建的 `.deb` / `.rpm` 打包。

### 4.4 Kubernetes

三条路线（详见系列 03 第 4 章 Kubernetes 部署）：
- **Helm chart**（Kong Gateway + Konnect 集成）
- **Kong Operator**（Gateway API 安装，官方主推方向）
- **Kong Ingress Controller (KIC)**（Helm 或 Operator 安装）

### 4.5 安装后必做

官方安装页最后一步是 **"configure the datastore"**（配置数据存储）—— 装完包不等于能跑，必须完成数据库初始化或声明式配置。

---

## 5. kong.conf 配置速查

### 5.1 配置优先级

三层来源，优先级从高到低：**CLI 参数 > 环境变量 > kong.conf 文件**

环境变量命名规则：参数名**大写 + `KONG_` 前缀**。
```
pg_host              →  KONG_PG_HOST
nginx_http_ssl_protocols  →  KONG_NGINX_HTTP_SSL_PROTOCOLS
```
注入的 Nginx 指令同样遵循这个规则。

### 5.2 参数分类

| 分区 | 内容 |
|---|---|
| **GENERAL** | 日志、插件、vault、tracing、错误模板 |
| **HYBRID MODE** | role、mTLS、集群证书、增量同步 |
| **HYBRID MODE DP / CP** | DP 端点、CP 监听、遥测、OCSP |
| **NGINX** | 监听器、TLS、worker、缓存、请求头、keepalive |
| **NGINX 注入指令** | 动态 `nginx_<namespace>_<directive>` |
| **DATASTORE** | Postgres 连接、DB-less/声明式配置、LMDB |
| **DATASTORE CACHE** | 轮询频率、TTL、预热 |
| **DNS RESOLVER** | nameserver、TTL、解析顺序 |
| **VAULTS** | 密钥管理后端 |

### 5.3 生产关键参数（含默认值）

**监听与网络**
```ini
proxy_listen = 0.0.0.0:8000 reuseport backlog=16384, 0.0.0.0:8443 http2 ssl reuseport backlog=16384
admin_listen = 127.0.0.1:8001 reuseport backlog=16384, 127.0.0.1:8444 http2 ssl reuseport backlog=16384
status_listen = 127.0.0.1:8007 reuseport backlog=16384
stream_listen = off            # 需要四层代理时手动开
cluster_listen = 0.0.0.0:8005  # CP 侧
```
> `reuseport` 和 `backlog=16384` 是官方默认，高并发场景不要随意去掉。

**数据库**
```ini
database = postgres            # 或 off（DB-less）
pg_host = 127.0.0.1
pg_port = 5432
pg_user = kong
pg_database = kong
pg_ssl = off                   # ⚠️ 生产建议 on
pg_ssl_verify = on
pg_pool_size = <未设置>
pg_keepalive_timeout = <未设置>
pg_max_concurrent_queries = <未设置/不限>
# 读副本分流：pg_ro_host / pg_ro_port / pg_ro_user / ...
```

**内存与缓存**
```ini
mem_cache_size = 128m          # ⚠️ 作用于两个共享区，实际总量可能翻倍
lru_cache_size = 500000        # 每 worker 条目数
lmdb_map_size  = 2048m         # DB-less / Hybrid DP 的配置存储
db_cache_ttl   = 0             # 0 = 永不过期
db_update_frequency = 5        # 秒，轮询数据库变更频率
```

**Nginx Worker 调优**
```ini
nginx_worker_processes = auto
nginx_main_worker_rlimit_nofile = auto   # auto 时被限制在 1024–16384
nginx_events_worker_connections = auto   # 同样限制 1024–16384
nginx_http_client_max_body_size = 0      # 0 = 不限
upstream_keepalive_pool_size    = 512
upstream_keepalive_max_requests = 10000
upstream_keepalive_idle_timeout = 60     # 秒
```

**日志**
```ini
log_level = notice             # debug/info/notice/warn/error/crit
prefix = /usr/local/kong/      # 运行时工作目录
proxy_access_log = logs/access.log
proxy_error_log  = logs/error.log
admin_access_log = logs/admin_access.log
status_access_log = off
debug_access_log  = off
```

**Hybrid / 集群**
```ini
role = traditional             # traditional | control_plane | data_plane
cluster_mtls = shared          # shared | pki | pki_check_cn
cluster_cert     = <无默认，必填>
cluster_cert_key = <无默认，必填>
cluster_ca_cert  = <pki 模式必填>
cluster_control_plane = <DP 侧，host:port>
cluster_server_name   = <DP 侧，SNI 匹配 CP 证书 CN/SAN>
incremental_sync = off         # on = 只推变更部分（3.10+）
cluster_data_plane_purge_delay = 1209600   # 14 天，清理失联 DP 记录
cluster_max_payload = 16777216             # 16 MB
```

**TLS**
```ini
ssl_cipher_suite = intermediate
ssl_protocols    = TLSv1.2 TLSv1.3
ssl_cert     = <未设置则自动生成 RSA + ECC 密钥对>
ssl_cert_key = <同上>
```

**插件与追踪**
```ini
plugins = bundled
tracing_instrumentations = off
tracing_sampling_rate    = 0.01   # 1% 采样
```

> ⚠️ **启动关键参数警告**：`cluster_cert`、`cluster_cert_key`、`cluster_ca_cert` 是 **startup-critical**。如果通过 Vault 引用且 Vault 解析失败，**DP 直接起不来**，弹性机制救不了。生产环境这几个值建议直接落盘或用高可用 Vault。

---
