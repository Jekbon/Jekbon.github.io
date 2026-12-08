---
title: "Kong Gateway（03）：监控、安全与规模化"
date: 2026-12-02T10:00:00+08:00
draft: false
description: "监控与可观测性（Prometheus/日志/追踪）、安全加固、CLI 命令速查、Kubernetes 部署、日常运维 SOP 与排障（含扩容决策树）、应用场景、集群规模问题与解决方案、参考链接、一页速查卡。"
tags: ["Kong", "监控", "安全", "Kubernetes"]
series: "Kong Gateway 运维"
---

> 整理自 Kong Gateway 官方文档，整理时间 2026-12-02。
>
> **本系列**：[01 版本、部署模式与安装配置](/posts/kong-01-deploy/) · [02 容量、数据库与 Hybrid 运维](/posts/kong-02-ops/) · [03 监控、安全与规模化](/posts/kong-03-scale/) · [04 故障排查实战](/posts/kong-04-troubleshoot/)

## 1. 监控与可观测性

### 1.1 指标端点

| 端点 | 提供者 | 默认状态 | 说明 |
|---|---|---|---|
| `/metrics` | **Admin API** | on-prem **默认启用** | 便于快速接入，但和 Admin API 同端口有安全顾虑 |
| `/metrics` | **Status API** | **默认禁用**，需开 `status_listen` | **Konnect 用户必须用这个**；推荐生产用法 |

**默认只上报系统级性能指标**。启用监控插件并有流量经过代理后，才能采集 **Service / Route / Upstream 三个维度**的额外指标。

### 1.2 健康检查端点

| 端点 | 返回 | 用途 |
|---|---|---|
| `/status` | **200 OK**（Kong 运行中） | LB 存活探测 |
| `/status/ready` | 就绪 **200 OK** / 未就绪 **503** | K8s readiness probe、LB 摘流 |

**`kong drain` 命令**：让 `/status/ready` 返回 **503**，用于**优雅摘除节点**（滚动升级、下线维护的标准动作）。

> ⚠️ changelog 提到**状态码有变更**，依赖旧状态码的健康检查和 K8s readiness probe **必须在升级前更新**。

### 1.3 Prometheus

- **Prometheus 插件**以 Prometheus exposition 格式暴露 Kong 与上游指标，供抓取。
- ⚠️ **指标是节点级记录的** → Prometheus 服务端必须**通过服务发现发现所有 Kong 节点**，只抓一个节点会漏数据。
- 官方指南：直接抓取、Datadog Agent + Prometheus 插件（`kong.*` 指标）、KIC + Grafana。
- 每 Consumer 指标：`kong_http_requests_total`、`kong_bandwidth_bytes`。

### 1.4 OpenTelemetry

- Kong Gateway **原生具备 OpenTelemetry tracing 能力**，通过插件采集 trace。
- **OpenTelemetry 插件是统一方案**：可以输出 **metrics、traces、logs** 三种信号，兼容任何 OTel 后端。
- 配置：`tracing_instrumentations`（默认 `off`）、`tracing_sampling_rate`（默认 `0.01` = 1%）。
- ⚠️ 3.14 起 `config.access_logs_endpoint` 改名为 `config.access_logs.endpoint`。

### 1.5 日志

| 参数 | 默认值 |
|---|---|
| `log_level` | `notice` |
| `proxy_access_log` | `logs/access.log` |
| `proxy_error_log` | `logs/error.log` |
| `admin_access_log` | `logs/admin_access.log` |
| `status_access_log` | `off` |
| `debug_access_log` | `off` |

容器环境把日志指向 stdout/stderr：`KONG_PROXY_ACCESS_LOG=/dev/stdout`、`KONG_PROXY_ERROR_LOG=/dev/stderr`。
另有 **Admin API 审计日志**和 **Konnect 平台审计日志**。支持日志定制以**保护隐私数据（GDPR）**。

### 1.6 官方监控最佳实践

1. **启用 `status_listen`**
2. 在负载均衡器上**配置 readiness probe**
3. **对健康检查响应设置告警**
4. ⚠️ **监控集群中的每一个节点**，不要只采样一个

### 1.7 上游健康检查

Kong 提供两类：
- **Active（主动）**：Kong 定期探测 Target 上的 HTTP/HTTPS 端点，按响应判定健康
- **Passive（被动 / 熔断器 circuit breaker）**：根据实际请求的成败判定

另有 TCP 主动健康检查。跨区域故障切换测试（cross-regional failover）由健康检查器状态驱动。

---

## 2. 安全加固

### 2.1 Admin API 保护（最高优先级）

Admin API 拥有对 Kong Gateway 的**完全控制权**，官方有专门指南讲如何"保护这个 API 免受非预期访问"。

实操要点：
- `admin_listen` **默认就是 `127.0.0.1`**，不要图方便改成 `0.0.0.0`。
- 必须远程访问时：走 VPN / 内网跳板，或前置 mTLS + IP 白名单。
- 容器化部署时不要随便 `-p 8001:8001` 暴露到公网。
- 用防火墙规则单独限制 8001/8444。

### 2.2 RBAC

- 通过定义角色**管理 Kong Gateway 用户权限**。
- Konnect 环境：teams 和 roles 强制**最小权限模型**，支持与 IdP 的 **SSO 集成**。
- ⚠️ decK **不管理 RBAC 角色和凭据**，这部分要单独备份/管理。

### 2.3 网络安全

官方有 "recommended network and firewall settings for Kong Gateway" 的专门参考文档。核心原则：
- 8000/8443 对业务开放
- 8001/8444（Admin API）、8002/8445（Manager）仅内网/管理网
- 8005/8006（cluster）仅 DP 节点可达
- 8007（status）仅监控系统可达
- Hybrid 模式下 DP → CP 只需**出方向**规则

### 2.4 密钥管理

- 公钥/私钥、API key、证书可作为 **secret** 存放在**环境变量**或 **Vault** 中，**支持密钥轮转**。
- **Keys / Key Sets / Keyring** 构造：在写入数据库**之前**加密敏感字段。
- ⚠️ **Keyring 密钥材料丢失 = 永久无法访问加密的配置数据**。必须离线备份 + 多人保管。
- ⚠️ 但 `cluster_cert` / `cluster_cert_key` / `cluster_ca_cert` 是 **startup-critical**，**不适合放在可能解析失败的 Vault 里**（Vault 挂了 DP 就起不来）。这是一个需要在安全性和可用性之间权衡的点。

### 2.5 TLS 配置

```ini
ssl_protocols    = TLSv1.2 TLSv1.3     # 默认，已排除老协议
ssl_cipher_suite = intermediate        # 默认；可选 modern / custom
```
- 未设置 `ssl_cert` 时 Kong **自动生成 RSA + ECC 密钥对**（仅限测试，生产必须用自己的证书）。
- ⚠️ **3.14 起 `tls_certificate_verify` 默认为 `on`**，影响 PostgreSQL 连接、上游 Service、数十个插件的 `ssl_verify`、Vault、Event Hooks。升级前务必审计。

### 2.6 FIPS 合规

- 官方为 **Ubuntu / RHEL 提供 FIPS 140-2 和 FIPS 140-3 的 AMD64 二进制**。
- **3.16.0.4（2026-11-30）新增了 FIPS-compliant 选项**。

### 2.7 漏洞与补丁

- 有专门的漏洞上报通道和漏洞策略页。
- 3.16.0.4 的内容就是典型例子：应用上游 nginx 安全补丁（CVE-2026-123640）、修复 CVE-2026-125092、新增 FIPS 选项。
- **运维动作**：订阅 changelog，Enterprise 补丁版本（第四段号）通常就是安全修复，应及时跟进。

### 2.8 模式层面的安全考量

| 模式 | 安全特性 |
|---|---|
| Traditional | ⚠️ **单节点被攻破 = 整个网关配置泄露** |
| Hybrid | ✅ **DP 被攻破不影响集群其他部分**；CP/DP 间强制 mTLS |
| DB-less | ✅ 无数据库攻击面；Admin API 只读 |

**安全优先的生产环境应选 Hybrid 或 DB-less**，这也是官方架构建议的隐含方向。

---

## 3. CLI 命令速查

### 3.1 全局 flag

`--help` | `--v`（verbose） | `--vv`（debug 模式） | `-c/--conf`（配置路径） | `-p/--prefix`（运行时目录）

### 3.2 生命周期

| 命令 | 作用 | 关键 flag |
|---|---|---|
| `kong start` | 在 prefix 目录启动 Kong（Nginx 及其他配置的服务） | `--nginx-conf`、`--run-migrations`、`--db-timeout`、`--lock-timeout`、`--nginx-conf-flags` |
| `kong stop` | 发 **SIGTERM** 关闭运行中的节点 | `-p` |
| `kong reload` | 发 **HUP**，用新配置派生新 worker（**不中断服务**） | `--nginx-conf`、`--nginx-conf-flags` |
| `kong restart` | 等价于 stop + start | `--run-migrations` |
| `kong quit` | **SIGQUIT 优雅关闭**，"所有请求处理完才退出" | `-t/--timeout`（默认 **10**）、`-w/--wait` |
| `kong drain` | 让 `/status/ready` 返回 **503**，用于优雅摘流 | `-c`、`-p` |

> **滚动升级标准动作**：`kong drain` → 等 LB 摘流 → `kong quit -t 30` → 升级 → `kong start` → 健康检查通过后恢复流量。

### 3.3 校验与诊断

| 命令 | 作用 |
|---|---|
| `kong check <conf>` | **校验配置文件**（默认 `/etc/kong/kong.conf`），改完配置必跑 |
| `kong health` | 验证节点上必需的服务是否在运行 |
| `kong prepare` | 准备 prefix 目录，之后可以**直接启动 nginx**（调试/自定义启动流程用） |
| `kong version` | 打印版本；`-a/--all` 显示**所有依赖版本** |
| `kong runner file.lua` | 在 Kong 节点内执行 Lua 文件，**可访问 DAO/PDK**（高级排障） |
| `kong roar` | 彩蛋命令 |

### 3.4 迁移（`kong migrations`）

| 子命令 | 作用 |
|---|---|
| `bootstrap` | 初始化数据库并执行所有迁移 |
| `up` | 执行新的待处理迁移 |
| `finish` | 完成 `up` 之后遗留的迁移 |
| `list` | 显示已执行的迁移 |
| `status` | 以 JSON 输出迁移状态 |
| `reset` | ⚠️ **清空所有 Kong 数据和 schema** |
| `migrate-community-to-enterprise` | CE 实体迁到 EE 默认 workspace（`-f` 跳过 workspace 检查） |
| `upgrade-workspace-table` | 输出 2.x workspace 升级的 DB 脚本 |
| `reinitialize-workspace-entity-counters` | 从 DB 实体重算计数器 |

通用 flag：`-y/--yes`、`-q/--quiet`、`-f/--force`、`--db-timeout`、`--lock-timeout`

### 3.5 声明式配置（`kong config`）

| 子命令 | 作用 |
|---|---|
| `init [<file>]` | 生成示例声明式配置（默认 `./kong.yml`） |
| `parse <file>` | **只做语法检查，不加载** |
| `db_import <file>` | 导入声明式文件到数据库 |
| `db_export [<file>]` | 导出数据库为声明式文件（默认 `./kong.yml`） |

### 3.6 其他

```bash
kong hybrid gen_cert [<cert> <key>]   # -d/--days 默认 1095
kong vault get <reference>            # 例：kong vault get env/test
kong workspace rename OLD NEW         # 重命名并更新 RBAC 引用
kong workspace detect-admin-endpoint-conflicts   # 找出与 Admin API URL 前缀冲突的 workspace
kong docker_start                     # 容器上下文启动，接受同一套顶层命令
```

### 3.7 性能剖析（`kong debug`）—— 排障利器

| 子命令 | 作用 | 关键 flag |
|---|---|---|
| `kong debug profiling cpu <start\|stop\|status>` | 采集 **Lua CPU 火焰图**数据 | `--mode`、`--interval`、`--step`、`--timeout`、`--pid`、`-f` |
| `kong debug profiling memory <start\|stop\|status>` | 追踪 **Lua GC 堆内存** | `--stack_depth`、`--timeout`、`--pid`、`-f` |
| `kong debug profiling gc-snapshot` | 生成 Lua GC 堆快照 | `--timeout` |
| `kong debug profiling memory-analyzer <start\|status>` | 生成内存剖析数据 | `--timeout`、`--pid` |
| `kong debug log_level set/get` | **运行时**调整节点日志级别 | `--level`、`--timeout` |
| `kong debug status` | 报告 Kong 节点状态 | — |

> `kong debug log_level set --level debug` 可以**不重启**临时提高日志级别排障，事后记得改回来。

---

## 4. Kubernetes 部署

### 4.1 两条路线的选择

| | **Kong Operator**（KO/KGO） | **Kong Ingress Controller**（KIC） |
|---|---|---|
| 定位 | "Kubernetes 原生的与 Kong 交互方式" | 传统方案 |
| 官方态度 | ⭐ **新功能都在这里发布** | "会继续支持"现有用户，但**建议考虑迁移到 Operator** |
| 配置模型 | Gateway API + Kong 专属 CRD | Ingress + Kong CRD |
| DP 部署模式 | **总是 DB-less** | 三种拓扑可选 |
| Kong Manager | ❌ **不可用**（需要数据库） | DB-backed 拓扑下可用 |
| License 管理 | `KongLicense` CRD | — |

> ⚠️ **Kong Operator 的重要限制**：它"总是以 DB-less 模式部署 Kong Gateway 数据面"，因此**需要 Kong Manager 的场景必须把 Gateway 跑在 Operator 之外，或通过 Konnect 管理**。同理，依赖数据库的插件（cluster 限流、OAuth2）在 Operator 下不可用。

### 4.2 Kong Operator 能力

- 用**标准 Kubernetes Gateway API 资源**部署 Kong Gateway 并路由流量
- 声明式 provision 和管理 Kong Gateway 部署
- 除 KIC 提供的资源外，额外支持 `GatewayClass`、`Gateway`、`GRPCRoute`
- Konnect CRD：control planes、gateway config、Event Gateway、Dev Portal、AI Gateway
- Konnect 特性 Analytics、Application Registration、Debugger **同时支持 Gateway API 和 Kong 实体两种方式**
- **规划中（Planned）**：Kong Mesh、Catalog、Analytics、Team Management、Organization Configuration 的 CRD
- **部分支持（Partially）**：Dedicated Cloud Gateways

### 4.3 KIC 详解

**工作原理**：把 `Ingress`、`HTTPRoute` 等资源**转换成有效的 Kong Gateway 配置**。支持全部 Kong Gateway 实体，可以在一个集群中**部署多个实例**做流量分割。

**三种部署拓扑**：

| 拓扑 | 说明 | 状态 |
|---|---|---|
| **Gateway Discovery** | 一个 KIC 实例配置多个 Kong Gateway 实例 | ⭐ **官方推荐** |
| **DB-Backed** | KIC 配置一个连 PostgreSQL 的 Kong Gateway CP | 可用 |
| **Sidecar（Traditional）** | KIC 和 Gateway 共享同一个 Pod | ⚠️ **已弃用** |

**Gateway API 合规性**：
- Kong 是**第一个提交 conformance report** 的实现，核心测试完全合规。
- **KIC 3.5 起兼容 Gateway API v1.3**。
- Gateway API 资源是**一等公民**，直接转换成 Kong 配置。

**支持的资源**：
- 独立 KIC：`Ingress`、`HTTPRoute`、`TCPRoute`、`UDPRoute`
- 可配置实体：Services、Routes、Consumers、Consumer Groups、Plugins、Certificates、CA Certificates、Vaults

**Feature Gates**（通过 `CONTROLLER_FEATURE_GATES` 环境变量开关）：
- `FillIDs`
- `RewriteURIs`
- `CombinedServicesFromDifferentHTTPRoutes`

**安装**：官方 getting started 指南在 `/kubernetes-ingress-controller/install/`，宣称**10 分钟内可完成**。

### 4.4 K8s 侧监控

- KIC Prometheus 指标参考：`/kubernetes-ingress-controller/observability/prometheus/`
- Prometheus + Grafana 搭建：`/kubernetes-ingress-controller/observability/prometheus-grafana/`
- Kong Operator 指标：`/operator/dataplanes/reference/metrics/operator/`
- Operator 直接抓取监控：`/operator/how-to/observability/prometheus-direct-scraping/`
- Service 健康检查（短路到问题 Pod）：`/kubernetes-ingress-controller/service-health-checks/`

---

## 5. 日常运维 SOP 与排障

### 5.1 首次部署（Traditional）

```bash
# 1. 安装（以 EL 3.16 为例）
curl -1sLf "https://packages.konghq.com/public/gateway-316/config.rpm.txt?distro=el&codename=$(rpm --eval '%{rhel}')" \
  | sudo tee /etc/yum.repos.d/kong-gateway-316.repo
sudo yum -q makecache -y --disablerepo='*' --enablerepo='kong-gateway-316'
sudo yum install -y kong-enterprise-edition-3.16.0.4

# 2. 准备数据库
sudo -u postgres psql -c "CREATE USER kong WITH PASSWORD 'xxx';"
sudo -u postgres psql -c "CREATE DATABASE kong OWNER kong;"

# 3. 配置
sudo cp /etc/kong/kong.conf.default /etc/kong/kong.conf
sudo vim /etc/kong/kong.conf      # 设 pg_*、license_data、admin_listen 等

# 4. 校验配置
kong check /etc/kong/kong.conf

# 5. 初始化数据库 schema（不可逆！）
kong migrations bootstrap

# 6. 启动
kong start

# 7. 验证
kong health
curl -s http://127.0.0.1:8001/ | jq .version
curl -s http://127.0.0.1:8007/status
```

### 5.2 配置变更（不中断服务）

```bash
kong check /etc/kong/kong.conf   # 必须先校验
kong reload                       # HUP 信号，平滑生效
kong health
```

### 5.3 优雅下线节点

```bash
kong drain                 # /status/ready 返回 503，LB 自动摘流
sleep 30                   # 等 LB 探测周期 + 排空
kong quit -t 30            # SIGQUIT，等请求处理完
```

### 5.4 Hybrid 集群滚动升级 DP

```bash
# 前置：确认 CP 已升级完成（先 CP 后 DP），且 DP 目标版本 minor ≤ CP
for node in dp-01 dp-02 dp-03; do
  ssh $node "kong drain && sleep 30 && kong quit -t 30"
  # 升级软件包
  ssh $node "sudo yum install -y kong-enterprise-edition-3.16.0.4"
  ssh $node "kong check && kong start --run-migrations=false"
  # 验证配置已从 CP 同步下来再进下一个
  ssh $node "curl -s http://127.0.0.1:8007/status | jq ."
done
```

### 5.5 排障工具箱

| 症状 | 排查手段 |
|---|---|
| 配置改了不生效 | `kong check` 看是否语法错；确认执行了 `kong reload`；Hybrid 下检查 DP 是否失联 |
| DP 拿不到新配置 | 检查 CP/DP 版本兼容性（同 major、DP minor ≤ CP）；证书是否过期；`cluster_server_name` 是否匹配 |
| DP 重启后 404 全挂 | LMDB 缓存丢失导致**空启动** → 配置 `declarative_config` 兜底 |
| CPU 飙高 | `kong debug profiling cpu start` 采火焰图 |
| 内存泄漏 | `kong debug profiling memory start` / `gc-snapshot` / `memory-analyzer` |
| 需要详细日志 | `kong debug log_level set --level debug`（**运行时生效，无需重启**），排查完改回 |
| 启动失败 | `kong prepare` + 直接跑 nginx 看原始错误；`kong start --vv` 看 debug 输出 |
| 迁移卡住 | `kong migrations status` 看 JSON 状态；检查 `--db-timeout` / `--lock-timeout` |
| 上游频繁 5xx | 检查 active/passive 健康检查配置和熔断器阈值 |
| 指标缺失 | Prometheus 是**节点级**指标，确认服务发现了**所有**节点 |

### 5.6 需要建立的告警

| 告警项 | 原因 |
|---|---|
| **License 到期** | 3.15+ 过期后 Admin API 只读，无法改配置 |
| **集群证书到期** | 默认 1095 天（3 年），过期 = DP 全失联 |
| **TLS 证书到期** | `ssl_cert` 及上游证书 |
| `/status` 非 200 | 节点故障 |
| `/status/ready` 非 200 | 节点未就绪/已 drain |
| **CP↔DP 心跳丢失** | 网络分区或证书问题 |
| **DP 配置版本落后** | CP 停止向不兼容 DP 推送（隐蔽故障） |
| PostgreSQL 连接失败 | Traditional/Hybrid CP 无法启动或同步 |
| worker 内存使用 | `mem_cache_size` 设置不当会 OOM |
| LMDB 目录大小 | 接近 `lmdb_map_size`（默认 2048m）会写入失败 |

### 5.7 运维红线（务必记住）

1. ⚠️ **`kong migrations` 不可逆** —— 执行前必备份。
2. ⚠️ **`kong migrations reset` 清空所有数据** —— 生产环境绝对不要碰。
3. ⚠️ **Keyring 密钥丢失 = 加密配置永久无法恢复**。
4. ⚠️ **`admin_listen` 不要暴露公网**，默认 `127.0.0.1` 是有意为之。
5. ⚠️ **Hybrid 升级必须先 CP 后 DP**，且 DP 版本不能比 CP 新。
6. ⚠️ **大型集群不要用 t2/t3 这类 CPU 限流实例**。
7. ⚠️ **distroless 镜像不能配 KIC，且崩溃后无法重启**。
8. ⚠️ **LTS 升级不能跳级**：2.8→3.4→3.10→3.14。
9. ⚠️ **3.14 的 `tls_certificate_verify=on` 默认值**会让未准备证书的环境大面积连接失败。
10. ⚠️ **只备份数据库不够** —— `kong.conf`、prefix 目录、集群证书、Keyring 材料都要单独备。

---

## 6. 应用场景

### 6.1 场景全景

| 场景 | Kong 承担的角色 | 推荐部署模式 | 关键能力/插件 |
|---|---|---|---|
| **南北向 API 网关** | 微服务统一入口，路由/鉴权/限流 | Hybrid 或 Traditional | Key Auth、JWT、OIDC、Rate Limiting |
| **Kubernetes Ingress / Gateway API** | 集群入口控制器 | Kong Operator 或 KIC | HTTPRoute、Ingress、TCPRoute/UDPRoute |
| **AI Gateway（LLM 治理）** | LLM/MCP/A2A 流量的连接与治理层 | Konnect 托管 / Docker Compose / K8s Operator | AI Model 实体、语义缓存、Prompt Guard、AI 限流 |
| **多云 / 多区域统一入口** | 一个控制面管理分布各地的数据面 | **Hybrid（核心场景）** | CP/DP 分离、LMDB 本地缓存 |
| **API 平台化 / 开发者门户** | 对外发布 API 产品、开发者自助接入 | Traditional（需 DB）+ Konnect | Dev Portal、Application Registration |
| **API 网关整合降本** | 替换多套异构网关，统一平台 | Hybrid | decK 声明式配置、Terraform |
| **合规受管行业** | 满足 FIPS / PCI DSS 等要求 | 自管 Hybrid | FIPS 140-2 / 140-3 构建、审计日志、RBAC |
| **服务网格** | 东西向 mTLS 与流量治理 | Kong Mesh（独立产品） | 多区域 multi-zone 部署 |
| **事件驱动架构** | 事件流入口治理 | Konnect Event Gateway | Kafka 相关插件 |

### 6.2 AI Gateway（2026 年的重点场景）

Kong 把 AI Gateway 定位为 *"connectivity and governance layer for modern AI-native applications"*，统一管理 **LLM、MCP（Model Context Protocol）、A2A（Agent2Agent）** 三类流量。

**六类具体用例**：

| 用例 | 解决的问题 |
|---|---|
| **集中式 AI 访问治理** | 团队共享托管的 provider 凭据和受限的模型访问权限，**无需各自与厂商签约** |
| **AI 能力产品化计费** | 按 token 配额创建定价档位，**基于用量自动出账** |
| **规模化降本** | 缓存重复 prompt + 上游前压缩，**削减高流量场景的开销** |
| **MCP 工具暴露** | 把已有 API 变成 AI agent 可发现的工具，用 **OAuth2 scope 治理** |
| **Prompt 治理** | 护栏拦截不安全话题、检测越狱、脱敏 PII、过滤不合规响应 |
| **故障切换韧性** | 某 provider 变慢或不可用时**自动切到备用 provider** |

**关键能力**：
- **AI Model 实体**（V2）替代旧的 AI Proxy 插件，定义上游 provider、模型名、路由行为，支持负载均衡和流式响应
- **AI Semantic Cache**：为重复或近似重复的 prompt 提供缓存
- **AI Prompt Guard**（关键词）+ **AI Semantic Prompt Guard**（自然语言语义理解）双层过滤
- **AI Rate Limiting Advanced**：按 consumer group 或身份层级实施**开销上限和 token 预算**
- **AI MCP Server 实体**：暴露、聚合、治理 MCP 工具服务器

**支持的 LLM Provider**：OpenAI、Anthropic、Azure AI、Amazon Bedrock、Gemini、Vercel 等，通过一致 API 接入，**切换或组合 provider 无需重写集成代码**。

**部署方式**：
- **Konnect 托管（SaaS）**：`cloud.konghq.com` 注册，quickstart 脚本自动 provision 控制面 + 本地 Docker 数据面
- **全托管**：Dedicated Cloud Gateways，Kong 负责扩缩、升级、高可用
- **本地部署**：Docker Compose 或 Kubernetes + Kong Operator（⚠️ **Tech Preview** 状态）
- 管理入口：Konnect UI / AI Gateway API / **kongctl CLI**
- ⚠️ **V1 → V2 架构迁移**：AI Gateway 2.x 用**实体化 V2 架构**取代**插件为中心的 V1 模型**，官方有专门迁移指南做概念映射
- 支持 **FIPS 140-3**，有数据面版本兼容性矩阵（受管环境需要）

### 6.3 什么场景**不该**选 Kong

结合官方文档的限制，以下情况要慎重：

| 情况 | 原因 |
|---|---|
| **需要纯开源 + 新功能** | OSS 停在 3.9.5，3.10+ 的能力（增量同步、MCP ACL、PCI DSS 4.0、FIPS 140-3）全在企业版 |
| **强依赖 cluster 策略限流，又要用 Hybrid/Konnect** | `cluster` 策略在 hybrid 和 Konnect 部署中**明确不支持**，只能改用 Redis |
| **需要 Kong Manager 但想用 Kong Operator** | Operator **总是以 DB-less 部署 DP**，Kong Manager 需要数据库，**不可用** |
| **Windows 原生部署** | 无原生安装器，官方只让用 Docker |
| **需要 WASM 扩展** | **3.11 起 WASM 支持已完全移除** |
| **配置量超出单机内存** | DB-less 要求全量配置装进内存（受 `lmdb_map_size` 约束） |
| **需要 distroless 镜像 + KIC** | 已知不兼容（helper 容器缺 `rm`） |

---

## 7. 集群规模：问题与解决方案

> 本章把官方的容量规格、性能基准、限流策略、Hybrid 机制串成一条规模演进主线：**每个规模段位会遇到什么瓶颈、官方给的解法是什么**。

### 7.1 规模分段总览

| 段位 | 实体数 | 吞吐 | 节点数 | 典型架构 | 主要矛盾 |
|---|---|---|---|---|---|
| **S：小型** | < 1,000 | < 2,500 RPS | 1–3 | Traditional 单库 | 高可用 |
| **M：中型** | < 10,000 | < 10,000 RPS | 3–10 | Traditional 或 Hybrid | 延迟 + 限流准确性 |
| **L：大型** | < 50,000 | > 10,000 RPS | 10–50 | **Hybrid 必需** | 配置同步开销 + DB 压力 |
| **XL：超大型** | > 50,000 | 数十万 RPS | 50+ / 多区域 | Hybrid + 多 CP + Control Plane Groups | 扇出压力 + 多租户隔离 |

### 7.2 官方性能基准（3.16，单节点 c5.4xlarge / 16 vCPU）

这是判断"要不要扩容"的标尺。测试环境：AWS Kubernetes，Gateway 独占一台 c5.4xlarge（16 vCPU），压测和可观测性跑在独立 c5.metal 上，worker 数设为 16 匹配核数，**未做额外调优**。

**吞吐（RPS）**：

| 场景 | 1 route | 100 routes |
|---|---|---|
| 裸代理（无插件） | ~144,274 | ~139,641 |
| 仅限流 | ~120,012 | ~116,350 |
| 限流 + Key Auth | ~102,089 | ~97,290 |
| 限流 + Basic Auth | ~99,229 | ~94,543 |

**延迟**：

| 场景 | P99 | P95 |
|---|---|---|
| 无插件 | ~4.5 ms | ~2.89 ms |
| 限流 + Basic Auth（100 routes/consumers） | ~9.26 ms | ~4.82 ms |

> 3.6 → 3.16 各版本中，即使最重场景 **P99 也基本保持在 10ms 以内**。

**四条可直接用于容量估算的规律**：

1. **路由表开销极小**：1 route → 100 routes，吞吐只掉 **3–5%**。→ 不用为了"路由太多"而扩容。
2. **限流插件代价 ~15–17%** 吞吐（相对裸代理）。
3. **再叠加认证（Key/Basic Auth）再掉 ~15%**。
4. **延迟从 4.5ms → 9.26ms，约翻倍**（无插件 → 全插件）。

⚠️ **基准测试本身的坑**：官方特别提醒**压测工具会成为瓶颈** —— K6 在高流量下"非常消耗资源"，压测节点规格不足会**人为压低**测出来的 Gateway 性能。他们把工具链隔离到 metal 实例才消除这个因素。**自己做压测时务必注意这点。**

> 注意：以上均为**单节点**数据，官方**未提供多节点集群的基准数据**。集群容量需自行按节点数近似线性估算并实测验证。

### 7.3 规模问题逐项拆解

#### 问题 1：限流准确性 vs 性能（最核心的规模化矛盾）

节点数一多，"全局限流准确"和"性能"就无法兼得。Rate Limiting Advanced 的三种 `config.strategy`：

| 策略 | 计数存储 | 性能影响 | 准确性 | 可用性限制 |
|---|---|---|---|---|
| **`local`** | 每节点内存 | **最小** | ⚠️ **较差** —— 节点数增加时计数**发散** | 全模式可用 |
| **`cluster`** | Kong 数据库 | ⚠️ **最大** —— 每请求**一读一写**数据库 | 高（需 `sync_rate=0`） | ❌ **hybrid 模式和 Konnect 不支持** |
| **`redis`** | 外部 Redis | 中等 —— **小于 cluster，大于 local** | 高（需 `sync_rate=0`） | 全模式可用，**hybrid/DB-less 的推荐方案** |

**`sync_rate` 与超发量**：
- `cluster` 和 `redis` 只有在 **`sync_rate = 0`（完全同步）** 时才真正准确。
- `sync_rate` 数值越小同步越频繁（如 `0.1` = 每秒 10 次同步）。
- ⚠️ 官方警告：**"cluster 模式下非常高的同步频率不可扩展，不推荐"**。

**官方给的超发计算示例**：窗口 5 秒、限额 1000、`sync_rate = 0.5`、**10 个节点** → 全集群可能超发 **10%**，即该窗口内最多放行 **1100** 个请求。
→ **节点数越多、同步越慢，超发越严重**。这是规模化的直接代价，必须和业务方确认可接受的超发比例。

**Redis 断连的降级行为**（生产重要）：
- 节点丢失 Redis 连接后，插件**自动降级为 local 限流**。
- 本地计数器继续执行**单节点上限**，连接恢复后 Kong **再与 Redis 同步**。
- 期间用户**可能超过全局限额，但仍受单节点上限约束** —— 不会完全失控。

**Redis 部署能力**：
- 支持 **Redis Sentinel、Redis Cluster、Redis SSL**（`cluster_nodes` 配置节点列表）
- **3.13+ 支持云托管 Redis 认证**：AWS ElastiCache、Azure Managed Redis、Google Cloud Memorystore，以及通用 OAuth 2.0 token 端点 → **免静态密码**

**官方实操建议**：
- **"每一笔都算数"的场景**（计费、配额）：从 `cluster` 起步，性能不行再迁到 `redis`。**避免 cluster 模式的高同步频率**。
- **后端保护场景**（精度要求低）：`local` + 按节点数调整单节点限额即可，**最好上游放一致性哈希 LB**（这样同一客户端总打到同一节点，local 计数就准了）。
- ⚠️ **切换策略时已有用量数据无法在 Kong 数据库和 Redis 之间迁移** —— 长周期窗口（如按月配额）的切换要提前规划。

**按规模的限流方案选择**：

| 规模 | 推荐策略 | 理由 |
|---|---|---|
| S（1–3 节点） | `local` | 节点少，发散可忽略；或直接用 `cluster` 也不心疼性能 |
| M（3–10 节点） | `cluster`（需 Traditional）或 `redis` | 开始有明显发散 |
| L / Hybrid | **`redis`（必选）** | `cluster` 在 hybrid 下**不可用** |
| XL | **`redis` Cluster/Sentinel + 合理 `sync_rate`** | 单点 Redis 会成新瓶颈 |

#### 问题 2：配置规模膨胀导致延迟上升

**症状**：Route/插件数量增长，每请求延迟抬高（延迟是**内存密集**型瓶颈）。

**解法**：

| 措施 | 配置 | 适用 |
|---|---|---|
| **加大内存缓存** | `mem_cache_size`，经验值 **~500MB × worker 数**（4核8G 节点分 4–6GB） | 全模式 |
| **专用配置处理进程** | `dedicated_config_processing = on` | **Hybrid + >1000 实体（3.5+）** —— 把 CPU 密集的重配置工作卸载到独立 worker，**降低代理延迟**，代价是内存略增 |
| **增量配置同步** | `incremental_sync = on` | **3.10+，Hybrid** —— 只推变更部分而非全量 |
| **提高 payload 上限** | `cluster_max_payload`（默认 **16MB**） | 超大配置推送失败时 |
| **加大 LMDB** | `lmdb_map_size`（默认 **2048m**） | DB-less / Hybrid DP 配置存储 |
| **调 LRU 缓存** | `lru_cache_size`（默认 **500,000** 条目/worker） | 实体多时提高命中率 |

> ⚠️ **增量同步的坑**：stream 模式下 3.10.0.6 / 3.11.0.3 之前的版本**增量同步是坏的**。启用前先确认补丁版本。

#### 问题 3：数据库成为瓶颈（Traditional 模式）

**原理**：Kong **只在节点启动或实体变更时读数据库**，所以正常情况下 DB 压力很低（官方原文："database resource requirements are lower than those of compute environments"）。

**真正会打爆数据库的三种情况**：

| 情况 | 后果 | 解法 |
|---|---|---|
| **大规模滚动重启** | 所有节点同时启动读库 → **惊群** | 分批重启；为突发查询预留容量 |
| **`cluster` 策略限流** | 每请求一读一写 | 换 `redis` 策略 |
| **实体变更频繁** | 触发大量缓存失效与重载 | 降低 `db_update_frequency` 敏感度；批量变更 |

**其他手段**：
- **读副本分流**：配 `pg_ro_host` / `pg_ro_port` / `pg_ro_user` / `pg_ro_password` / `pg_ro_database`
- **连接池**：`pg_pool_size`、`pg_keepalive_timeout`、`pg_max_concurrent_queries`（默认都不限，大规模建议显式设置）
- **缓存 TTL**：`db_cache_ttl = 0`（永不过期）+ `db_update_frequency = 5`（秒）
- **终极解法：切 Hybrid 模式** —— 把数据库连接**收敛到 CP 节点**，DP 完全不连库，DB 流量大幅减少

#### 问题 4：插件队列吃内存

带内部队列的插件：**HTTP Log、OpenTelemetry、Datadog、StatsD、Zipkin**。

- `queue.max_entries` 默认 **10,000**，官方认为一般够用。
- ⚠️ 更大规模时官方明确建议**在测试环境实测队列的内存需求**，不要按默认值拍脑袋。
- **节点数 × 插件数 × 队列条目**是乘法关系，大规模下这块内存不可忽视。

#### 问题 5：节点数量增长带来的管理压力

| 问题 | 机制 | 解法 |
|---|---|---|
| **指标采集不全** | Prometheus 指标是**节点级**记录的 | 必须**通过服务发现发现所有节点**，只抓一个会漏数据；官方最佳实践明确要求"监控集群中的每一个节点" |
| **失联 DP 记录堆积** | DP 停止上报后 CP 仍保留记录 | `cluster_data_plane_purge_delay`（默认 **1209600 秒 = 14 天**）后清理，按需调整 |
| **CP 推送扇出** | 每次配置变更要推给所有 DP | 开 `incremental_sync`；**按区域拆分多个 CP** |
| **版本漂移** | DP minor 高于 CP 时**CP 静默停止推送** | 监控每个 DP 的配置版本；升级严格**先 CP 后 DP** |
| **证书集中到期** | `kong hybrid gen_cert` 默认 **1095 天（3 年）**，shared 模式下全集群同一张 | 登记台账 + 提前告警；大规模建议用 **`pki` 模式**（每 DP 独立证书，可单独吊销） |

#### 问题 6：多区域 / 多云部署

**为什么 Hybrid 是多区域的核心解法**（官方原文）：可以"在不同数据中心、地理区域或可用区部署 DP 组，**无需为每组 DP 建本地集群数据库**"。

**区域级容灾机制**：

| 机制 | 行为 |
|---|---|
| **CP 不可达** | 各区域 DP 用本地 LMDB 缓存**继续正常代理** |
| **DP 断连期间重启** | ✅ 安全，从本地缓存重载 |
| **断连期间新增 DP** | 从同区域另一台 DP **拷贝 LMDB 目录**，或提供声明式配置文件 |
| **CP 恢复** | DP 重连，CP **推送最新配置**（不重放排队期间的更新） |
| **遥测积压** | 缓冲区默认 **100,000 条请求**，满了丢**旧的** |
| **跨区域故障切换** | 由健康检查器状态驱动，官方有专门的 failover 测试指南 |

**长期断连的两大风险**：DP 上 **license 过期**、**LMDB 缓存丢失 → 节点空启动**（全 404）。
→ **兜底**：配 `declarative_config` 指向 fallback YAML。

**网络约束**：DP **主动发起**连接到 CP，所以各区域只需**出方向**规则到 CP 的 8005/8006（Konnect 是 443）。跨防火墙有正向代理时用 `cluster_use_proxy = on` + `proxy_server`，且**必须用 pki 模式**。

#### 问题 7：多租户隔离（团队/业务线规模增长）

Kong 提供**两个不同层级**的隔离机制，官方明确区分：

| 机制 | 作用域 | 说明 |
|---|---|---|
| **Workspaces** | **单个控制面内部**隔离团队 | 官方原文：*"Workspaces isolate teams within a single control plane instead."* |
| **Control Plane Groups** | **跨多个标准控制面**合并配置 | 官方原文：*"A control plane group combines configuration from multiple standard control planes."* |

**Workspaces 要点**：
- 配合 **RBAC** 使用，管理员可以"在控制面内有效创建租户"，workspace 管理员权限**相互隔离**
- **Enterprise 特性**（开源版无）
- **Konnect 支持情况**：✅ hybrid 控制面、✅ Dedicated Cloud 控制面；❌ **serverless 控制面不支持**、❌ **KIC 控制面不支持**
- **未弃用** —— 从自管迁移到 Konnect 时可以**保留现有 workspace 结构**
- ⚠️ **3.15 起名称限制**：workspace 名不能匹配 Admin API 顶级路由段，冲突会**阻塞 CP 启动**。用 `kong workspace detect-admin-endpoint-conflicts` 提前检查，`kong workspace rename OLD NEW` 修改（会同步更新 RBAC 引用）
- ⚠️ **decK 不管 workspace 之外的 EE 实体**：RBAC 角色、凭据、Keyring 需单独备份

**规模化的租户方案选择**：

| 规模/场景 | 方案 |
|---|---|
| 小团队、单集群 | **Workspaces + RBAC** |
| 多业务线、需要独立配置生命周期 | **多个独立控制面** |
| 多控制面但想统一视图/共享配置 | **Control Plane Groups**（Konnect） |
| 强隔离要求（金融/政务） | **独立集群 + 独立 CP + 独立 DB**，物理隔离 |

### 7.4 按规模的完整配置建议

#### S 段：< 1,000 实体 / < 2,500 RPS / 1–3 节点

```ini
# 规格：1–2 核，2–4 GB（AWS t3.medium 级别可以，因为规模小）
database = postgres
mem_cache_size = 512m          # 1–2 worker × 500MB
nginx_worker_processes = auto
log_level = notice
status_listen = 127.0.0.1:8007  # 打开健康检查
```
- **限流**：`local` 或 `cluster` 都行
- **架构**：Traditional 最简单；要 HA 就 2–3 节点 + 共享 PG
- **主要风险**：单点故障、备份缺失

#### M 段：< 10,000 实体 / < 10,000 RPS / 3–10 节点

```ini
# 规格：2–4 核，4–8 GB（AWS m5.large）；⚠️ 开始避免 t2/t3 限流实例
mem_cache_size = 1g–2g         # 按 worker 数 × 500MB
pg_pool_size = <显式设置>
db_update_frequency = 5
```
- **限流**：`cluster`（Traditional）或迁 `redis`
- **架构**：Traditional 多节点，或**开始考虑 Hybrid**
- **主要风险**：延迟上升、限流计数发散、DB 惊群

#### L 段：< 50,000 实体 / > 10,000 RPS / 10–50 节点

```ini
# 规格：8–16 核，16–32 GB（AWS c5.xlarge / GCP n1-highcpu-16）
# ⚠️ 官方强烈建议：禁用 CPU 限流实例类型（t2/t3）
role = control_plane / data_plane   # ← 切 Hybrid
mem_cache_size = 4g–6g              # 8 worker × 500MB+
dedicated_config_processing = on    # ← >1000 实体必开
incremental_sync = on               # ← 3.10+
lmdb_map_size = 2048m               # 按配置量调
cluster_max_payload = 16777216      # 配置超大时调高
pg_ro_host = <读副本>                # 读写分离
```
- **限流**：**`redis` 必选**（`cluster` 在 hybrid 下不可用）
- **架构**：**Hybrid 必需** —— CP 独占 DB 连接，DP 无状态可任意水平扩展
- **主要风险**：配置同步开销、CP 推送扇出、插件队列内存

#### XL 段：> 50,000 实体 / 数十万 RPS / 50+ 节点 / 多区域

在 L 段基础上追加：
```ini
cluster_mtls = pki                  # ← 每 DP 独立证书，可单独吊销
cluster_server_name = <CP 主机名>    # pki 模式必填
cluster_data_plane_purge_delay = <按运维节奏调>
declarative_config = /etc/kong/fallback.yml   # ← 缓存失效兜底，必配
tracing_sampling_rate = 0.001       # ← 大流量下降采样，否则追踪系统被打爆
queue.max_entries = <实测后调整>     # ← 官方建议测试环境实测
```
- **架构**：
  - **多 CP 按区域/业务拆分**（Konnect 下用 **Control Plane Groups** 统一视图）
  - **Workspaces + RBAC** 做多租户隔离
  - DP 按区域就近部署，**每区域无需本地数据库**
  - Redis 上 **Cluster / Sentinel** 拓扑，避免单点
  - 云托管 Redis 用 **3.13+ 的云认证**（ElastiCache / Azure Managed Redis / Memorystore）免静态密码
- **监控**：Prometheus 必须**服务发现所有节点**（指标是节点级的）
- **主要风险**：CP 单点、证书集中到期、跨区域配置漂移、遥测缓冲溢出（默认 10 万条，满了丢旧的）

### 7.5 扩容决策树

```
延迟 P99 超标？
├─ 是 → 内存瓶颈（延迟是内存密集型）
│       ├─ mem_cache_size 是否已达 ~500MB × worker 数？ → 加内存/调大
│       ├─ 实体数 > 1000 且是 Hybrid？ → 开 dedicated_config_processing
│       └─ 插件太多？ → 精简插件链，或拆分到独立网关集群
└─ 否 → 吞吐不够？
        ├─ 是 → CPU 瓶颈
        │       ├─ worker 数 = CPU 核数？（nginx_worker_processes = auto）
        │       ├─ 是否在用 t2/t3 限流实例？ → 换 c5/m5 固定性能实例
        │       └─ 加节点（DP 无状态，Hybrid 下可任意水平扩展）
        └─ 否 → 数据库报错/慢？
                ├─ cluster 限流策略？ → 换 redis
                ├─ 大量节点同时重启？ → 分批，避免惊群
                └─ 配 pg_ro_* 读副本分流
```

### 7.6 规模化的十条硬约束（速记）

1. **`cluster` 限流策略在 hybrid 和 Konnect 下不可用** —— 上 Hybrid 就必须换 Redis。
2. **限流超发随节点数线性放大** —— 10 节点 + `sync_rate=0.5` 可超发 10%。
3. **`sync_rate=0` 才准确，但 cluster 模式高频同步不可扩展**。
4. **路由数量几乎不影响性能**（100 routes 只掉 3–5%），**插件才是主要开销**（限流 -17%，认证再 -15%）。
5. **大型集群禁用 t2/t3 等 CPU 限流实例** —— 官方原文说这对性能"有害"。
6. **`mem_cache_size` ≈ 500MB × worker 数**，这是官方给的经验值。
7. **>1000 实体的 Hybrid 集群开 `dedicated_config_processing`**。
8. **Prometheus 指标是节点级的**，服务发现必须覆盖全部节点。
9. **DP 可以无限水平扩展，但 CP 是收敛点** —— 超大规模要按区域拆多个 CP。
10. **压测时压测机会先成为瓶颈** —— K6 很吃资源，规格不足会测出假的性能上限。

---

## 8. 参考链接

**版本与变更**
- Changelog（仅 Enterprise）: https://developer.konghq.com/gateway/changelog/
- 版本支持策略: https://developer.konghq.com/gateway/version-support-policy/
- Breaking changes / 弃用 / 已知问题: https://developer.konghq.com/gateway/breaking-changes/
- 漏洞策略: https://developer.konghq.com/gateway/vulnerabilities/
- 第三方依赖支持: https://developer.konghq.com/gateway/third-party-support/
- OSS Releases: https://github.com/Kong/kong/releases

**架构与部署**
- 部署拓扑: https://developer.konghq.com/gateway/deployment-topologies/
- Hybrid 模式: https://developer.konghq.com/gateway/hybrid-mode/
- CP↔DP 通信: https://developer.konghq.com/gateway/cp-dp-communication/
- 托管选项: https://developer.konghq.com/gateway/topology-hosting-options/
- 容量规划: https://developer.konghq.com/gateway/resource-sizing-guidelines/
- 性能基准: https://developer.konghq.com/gateway/performance/benchmarks/
- 跨区域故障切换测试: https://developer.konghq.com/gateway/cross-regional-failover-testing/

**安装**
- 安装总览: https://developer.konghq.com/gateway/install/
- Docker: https://developer.konghq.com/gateway/install/docker/
- Docker 只读模式: https://developer.konghq.com/gateway/install/docker-read-only/
- 自定义镜像: https://developer.konghq.com/how-to/build-custom-docker-image/
- 快速启动: https://get.konghq.com/quickstart

**配置与 CLI**
- 配置参考: https://developer.konghq.com/gateway/configuration/
- CLI 参考: https://developer.konghq.com/gateway/cli/reference/
- 实体（Services/Routes/Consumers）: https://developer.konghq.com/gateway/entities/
- 插件中心: https://developer.konghq.com/plugins/

**升级与备份**
- 升级总览: https://developer.konghq.com/gateway/upgrade/
- 升级参考: https://developer.konghq.com/gateway/upgrade/reference/
- 滚动升级: https://developer.konghq.com/gateway/upgrade/rolling/
- 备份与恢复: https://developer.konghq.com/gateway/upgrade/backup-and-restore/
- LTS 升级 3.10→3.14: https://developer.konghq.com/gateway/upgrade/lts-upgrade-310-314/
- LTS 升级 3.4→3.10: https://developer.konghq.com/gateway/upgrade/lts-upgrade-34-310/
- LTS 升级 2.8→3.4: https://developer.konghq.com/gateway/upgrade/lts-upgrade-28-34/
- decK: https://developer.konghq.com/deck/
- DB-less 与 decK 格式差异: https://developer.konghq.com/deck/dbless-vs-deck/

**监控与安全**
- 指标与监控: https://developer.konghq.com/gateway/monitoring/
- 健康检查探针: https://developer.konghq.com/gateway/traffic-control/health-check-probes/
- 健康检查与熔断: https://developer.konghq.com/gateway/traffic-control/health-checks-circuit-breakers/
- Prometheus 插件: https://developer.konghq.com/plugins/prometheus/
- Prometheus 配置参考: https://developer.konghq.com/plugins/prometheus/reference/
- 安全: https://developer.konghq.com/gateway/security/

**场景与规模化**
- 性能基准: https://developer.konghq.com/gateway/performance/benchmarks/
- Rate Limiting Advanced 插件: https://developer.konghq.com/plugins/rate-limiting-advanced/
- Rate Limiting 插件: https://developer.konghq.com/plugins/rate-limiting/
- 限流总览: https://developer.konghq.com/gateway/rate-limiting/
- Workspaces: https://developer.konghq.com/gateway/entities/workspace/
- Control Plane Groups: https://developer.konghq.com/gateway/control-plane-groups/
- RBAC: https://developer.konghq.com/gateway/entities/rbac/
- 在 Konnect 中管理 Workspaces: https://developer.konghq.com/how-to/manage-konnect-workspaces/
- 多租户架构指南（官方博客）: https://konghq.com/blog/enterprise/multi-tenancy
- AI Gateway: https://developer.konghq.com/ai-gateway/
- 监控 AI/LLM 指标: https://developer.konghq.com/ai-gateway/monitor-ai-llm-metrics/
- 自管迁移到 Konnect: https://developer.konghq.com/gateway/self-managed-migration/
- 负载均衡: https://developer.konghq.com/gateway/load-balancing/
- 认证: https://developer.konghq.com/gateway/authentication/

**Kubernetes**
- Kong Operator: https://developer.konghq.com/operator/
- Operator Changelog: https://developer.konghq.com/operator/changelog/
- KIC: https://developer.konghq.com/kubernetes-ingress-controller/
- KIC 安装: https://developer.konghq.com/kubernetes-ingress-controller/install/
- KIC Prometheus: https://developer.konghq.com/kubernetes-ingress-controller/observability/prometheus/

**管理接口**
- Admin API（on-prem）: https://developer.konghq.com/api/gateway/admin-ee/
- Konnect Control Plane Config API: https://developer.konghq.com/api/konnect/control-planes-config/
- Kong Manager: https://developer.konghq.com/gateway/kong-manager/
- Terraform: https://developer.konghq.com/terraform/
- Konnect: https://developer.konghq.com/konnect/
- AI Gateway: https://developer.konghq.com/ai-gateway/

---

## 附：一页速查卡

```
【最新版本】Enterprise 3.16.0.4 (2026-11-30) | OSS 停在 3.9.5 | LTS: 3.14 (→2029-04) / 3.10 (→2028-03)

【端口】8000/8443 代理 | 8001/8444 Admin API | 8002/8445 Manager | 8005 cluster | 8006 telemetry | 8007 status | 443 Konnect

【模式选型】
  需 DB 插件(集群限流/OAuth2) → Traditional
  多区域/大规模/安全优先     → Hybrid（推荐）
  GitOps/CI-CD/无状态        → DB-less

【升级铁律】先备份 → 先 CP 后 DP → LTS 不跳级(2.8→3.4→3.10→3.14) → DP minor ≤ CP minor

【规格速查】
  <1k 实体 / 2.5k RPS  → 1-2 核 / 2-4 GB
  <10k 实体 / 10k RPS  → 2-4 核 / 4-8 GB
  <50k 实体 / 10k RPS  → 8-16 核 / 16-32 GB
  mem_cache_size ≈ 500MB × worker 数；禁用 t2/t3 限流实例

【常用命令】
  kong check → kong reload → kong health          # 改配置
  kong drain → kong quit -t 30                    # 优雅下线
  kong migrations bootstrap/up/finish/status      # 迁移（不可逆）
  kong config db_export/db_import/parse           # 声明式配置
  kong hybrid gen_cert -d 1095                    # 集群证书（3年）
  kong debug log_level set --level debug          # 运行时改日志级别
  kong debug profiling cpu|memory start/stop      # 性能剖析
  pg_dump -U kong -d kong -F d -f backup_dir      # 数据库备份
  deck gateway dump --all-workspaces -o k.yaml    # 全量声明式备份

【必备份】数据库 + kong.conf + prefix目录 + 集群证书 + Keyring材料（丢了不可恢复）

【必告警】License到期 / 集群证书到期 / status非200 / CP-DP心跳丢失 / DP配置版本落后

【性能基准】单节点 c5.4xlarge(16vCPU) 3.16：裸代理 ~144k RPS / P99 4.5ms
  +限流 → ~120k(-17%)   +认证 → ~99k(再-15%)   全插件 P99 ~9.26ms
  1→100 routes 只掉 3-5%（路由不是瓶颈，插件才是）
  ⚠️ 自己压测时 K6 会先成瓶颈，压测机规格要够

【规模选型】
  <1k实体 / 2.5k RPS / 1-3节点   → Traditional，限流用 local
  <10k实体 / 10k RPS / 3-10节点  → Traditional 或转 Hybrid，限流 cluster→redis
  <50k实体 / >10k RPS / 10-50节点 → Hybrid 必需，开 dedicated_config_processing + incremental_sync
  >50k / 多区域 / 50+节点        → 多CP按区域拆 + Workspaces/CP Groups + Redis Cluster

【限流策略】（规模化最核心的矛盾）
  local   = 节点内存，性能最好，节点多则计数发散（配一致性哈希LB可缓解）
  cluster = 存数据库，准确但每请求一读一写；❌ hybrid/Konnect 不支持
  redis   = 外部Redis，准确且性能优于cluster；✅ hybrid/DB-less 唯一准确方案
  sync_rate=0 才真准确；10节点+sync_rate=0.5 → 全集群可超发10%
  Redis断连自动降级local，恢复后再同步（不会完全失控）

【隔离机制】Workspaces = 单CP内隔离团队(+RBAC，EE特性，未弃用)
           Control Plane Groups = 跨多个CP合并配置(Konnect)
           ⚠️ 3.15起 workspace 名不能撞 Admin API 顶级路由，否则CP起不来
              检查：kong workspace detect-admin-endpoint-conflicts

【AI Gateway】治理 LLM/MCP/A2A 流量；AI Model实体(V2)取代AI Proxy插件(V1)
  语义缓存降本 / Prompt Guard护栏 / token配额计费 / provider自动故障切换
  支持 OpenAI·Anthropic·Azure AI·Bedrock·Gemini·Vercel
  ⚠️ K8s Operator 部署仍是 Tech Preview
```
