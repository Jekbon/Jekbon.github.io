---
title: "Kong Gateway（02）：容量、数据库与 Hybrid 运维"
date: 2026-12-02T09:00:00+08:00
draft: false
description: "容量规划与性能调优、数据库运维（migrations/读写分离）、备份与恢复（kong config 导入导出）、升级策略与 Breaking Changes、Hybrid 模式专项运维（CP/DP 架构、证书、遥测）。"
tags: ["Kong", "Hybrid", "数据库", "容量规划"]
series: "Kong Gateway 运维"
---

> 整理自 Kong Gateway 官方文档，整理时间 2026-12-02。
>
> **本系列**：[01 版本、部署模式与安装配置](/posts/kong-01-deploy/) · [02 容量、数据库与 Hybrid 运维](/posts/kong-02-ops/) · [03 监控、安全与规模化](/posts/kong-03-scale/) · [04 故障排查实战](/posts/kong-04-troubleshoot/)

## 1. 容量规划与性能调优

### 1.1 两个性能维度

| 维度 | 瓶颈类型 | 影响因素 | 缓解手段 |
|---|---|---|---|
| **延迟**（μs/ms） | **内存密集** | Route 数量、插件数量增加会抬高每请求延迟 | 加大数据库缓存内存 |
| **吞吐**（RPS） | **CPU 密集** | 单位时间处理的请求数 | 垂直/水平扩容 |

**关键洞察**：降低单请求延迟会**直接提升最大吞吐**，因为每请求消耗的 CPU 时间变少了。

### 1.2 官方节点规格表（单节点估算）

| 层级 | 实体数 | 延迟目标 | 吞吐目标 | CPU | 内存 | 云实例参考 |
|---|---|---|---|---|---|---|
| **Development** | < 100 | < 100 ms | < 500 RPS | 1–2 核 | 2–4 GB | AWS t3.medium / GCP n1-standard-1 / Azure A1 v2 |
| **Small** | < 1,000 | < 20 ms | < 2,500 RPS | 1–2 核 | 2–4 GB | AWS t3.medium / GCP n1-standard-1 / Azure A1 v2 |
| **Medium** | < 10,000 | < 10 ms | < 10,000 RPS | 2–4 核 | 4–8 GB | AWS m5.large / GCP n1-standard-4 / Azure A1 v4 |
| **Large** | < 50,000+ | < 10 ms | < 10,000 RPS | 8–16 核 | 16–32 GB | AWS c5.xlarge / GCP n1-highcpu-16 / Azure F8s v2 |

> ⚠️ **官方强烈建议**：大型集群**不要用被 CPU 限流的实例类型**（如 AWS t2/t3），原文是 *"CPU throttling is detrimental to Kong Gateway's performance"*。生产选 c5/m5 这类固定性能实例。

### 1.3 内存缓存调优公式

- `mem_cache_size` **尽可能设大**，同时给 OS 留足资源。
- 经验法则：**每个 worker 进程约 500 MB**。
- 默认每 CPU 核一个 worker，所以 **4 核 / 8 GB 节点应分配 4–6 GB 给缓存**。

### 1.4 大规模配置优化

**Hybrid 模式 + 超过 1000 个实体（3.5+）**：开启 `dedicated_config_processing`，把 CPU 密集的重配置工作卸载到独立 worker，**降低代理延迟**，代价是内存占用略增。

**带内部队列的插件吃内存**：HTTP Log、OpenTelemetry、Datadog、StatsD、Zipkin。
- `queue.max_entries` 默认 **10,000**，一般够用。
- 更大规模时官方建议**在测试环境实测队列的内存需求**，不要拍脑袋。

### 1.5 数据库容量

官方**不给固定数字**，因为取决于：流量规模、节点数、启用的特性（如限流走 DB 还是 Redis）、实体数量与变更频率、进程重启频率、缓存大小。

**核心原理**：Kong **只在节点启动或实体变更时读数据库**，所以"数据库资源需求低于计算环境"。但要为**突发查询**预留足够容量（例如大规模滚动重启时的惊群）。

---

## 2. 数据库运维

### 2.1 PostgreSQL 迁移命令

```bash
kong migrations bootstrap   # 初始化数据库并执行全部迁移（首次部署）
kong migrations list        # 查看已执行的迁移
kong migrations up          # 执行新的待处理迁移（升级时）
kong migrations finish      # 完成 up 之后遗留的迁移（双阶段升级的第二步）
kong migrations status      # 以 JSON 输出迁移状态
kong migrations reset       # ⚠️ 清空所有 Kong 数据和 schema
```

通用 flag：`-y/--yes`、`-q/--quiet`、`-f/--force`、`--db-timeout`、`--lock-timeout`、`-c/--conf`、`-p/--prefix`

> ⚠️ **`kong migrations` 命令不可逆**。官方明确要求任何升级前先备份。

### 2.2 从开源版迁移到企业版

```bash
kong migrations migrate-community-to-enterprise
# -f/--force 可跳过 workspace 检查
```
把 CE 实体迁移到 EE 的默认 workspace。

其他相关子命令：
- `kong migrations upgrade-workspace-table` —— 输出 2.x workspace 升级的数据库脚本
- `kong migrations reinitialize-workspace-entity-counters` —— 从数据库实体重算实体计数器

### 2.3 读副本

配置 `pg_ro_*` 系列参数（`pg_ro_host`、`pg_ro_port`、`pg_ro_user`、`pg_ro_password`、`pg_ro_database`）把读流量分流到副本，减轻主库压力。

### 2.4 备份

```bash
pg_dump -U kong -d kong -F d -f kongdb_backup_20261202
```

---

## 3. 备份与恢复

### 3.1 两种备份方式（官方建议**两个都做**）

| 方式 | 优点 | 定位 |
|---|---|---|
| **数据库原生备份** | 健壮、**可即时恢复** | 数据库部署的**首选** |
| **声明式备份** | 数据库损坏时的兜底 | 第二道防线 |

### 3.2 数据库原生备份/恢复

**备份**：
```bash
pg_dump -U kong -d kong -F d -f kongdb_backup_20261202
```

**恢复**（三步，顺序不能错）：
```bash
# 1. 先在 kong.conf 设好 pg_user 和 pg_database
# 2. 初始化空库
kong migrations bootstrap
# 3. 恢复数据
pg_restore -U kong -C -d postgres --if-exists --clean kongdb_backup_20261202/
```

### 3.3 声明式备份 —— decK（Traditional / Hybrid）

```bash
# 备份（导出所有 workspace）
deck gateway dump --all-workspaces -o ./kong_backup.yaml

# 恢复：先验证
deck gateway validate ./kong_backup.yaml
# 再同步
deck gateway sync ./kong_backup.yaml --all-workspaces
```

**decK 特性与限制**：
- 需要 Gateway **在线**，通过 Admin API 工作。
- ⚠️ **不管理 Enterprise 专属实体**：RBAC 角色、凭据（credentials）、Keyring。这些要单独备份。
- `sync` 是**覆盖**语义而非打补丁 —— 保证结果与你提供的配置完全一致。
- 实体量大时用 `--parallelism` 提高并发（`deck gateway sync` / `deck gateway diff` 都支持）。

### 3.4 声明式备份 —— kong config CLI

```bash
kong config db_export ./kong_backup.yaml     # 导出
kong config parse ./kong_backup.yaml         # 恢复前先验证语法
kong config db_import ./kong_backup.yaml     # 导入
kong restart   # 或 kong reload
```

### 3.5 DB-less 模式

- **备份**：拷贝声明式配置文件（默认 `kong.yml`）。
- **恢复**：`kong config parse` 验证 → 重启并指向备份文件，或 `POST` 到 `:8001/config` 端点。

### 3.6 Konnect 控制面

只能用 decK：`deck gateway dump` 备份，`deck gateway diff` + `deck gateway sync` 恢复。
> ⚠️ **Dev Portal、Catalog、Observability 的数据不在覆盖范围内**，需手动备份。

### 3.7 配置之外必须单独备份的东西 ⚠️

官方原文：缺了这些"即使实体数据完好也**无法启动 Kong Gateway**"。

| 项目 | 说明 |
|---|---|
| **Keyring 密钥材料** | **丢失即永久无法访问加密的 Kong 配置数据**，不可逆 |
| **`kong.conf`** | 主配置文件 |
| **prefix 目录文件** | Keys、Certificates、`nginx-kong.conf`、任何自定义文件 |
| **集群证书** | `cluster_cert` / `cluster_cert_key` / `cluster_ca_cert` |
| 其他部署特定文件 | 你自己创建的脚本、模板等 |

---

## 4. 升级策略与 Breaking Changes

### 4.1 升级前准备清单

1. **备份 Kong Gateway 配置**（官方原文："Back up your Kong Gateway configuration before upgrading so you can restore it if something goes wrong"）
2. 审阅 **breaking changes**
3. 确认目标版本在**支持周期**内
4. 查看 **changelog**
5. 对照目标版本的**性能基准**

### 4.2 按部署类型选升级策略

| 部署类型 | 推荐策略 |
|---|---|
| **Traditional 模式** | **双集群升级**（资源允许时首选），资源受限则**就地升级** |
| **Hybrid 模式 CP** | 同上：双集群 / 就地 |
| **Hybrid 模式 DP** | **滚动升级** |
| **DB-less 模式** | **滚动升级** |
| **Konnect DP** | **滚动升级** |

**Hybrid 模式铁律**：**先升 CP，再升 DP**。

### 4.3 Konnect DP 的升级差异

- **没有数据库迁移**。
- 流程：按目标版本 provision 新节点 → 验证与 CP 的连通性 → 下线旧节点。
- **Dedicated Cloud Gateways**：补丁版本**自动升级**；major/minor 升级需通过 **Konnect API** 主动发起。

### 4.4 CP / DP 版本兼容性规则（自管）

| 规则 | 说明 |
|---|---|
| **major 必须相同** | CP 只接受同 major 的 DP |
| **DP minor 不能高于 CP** | DP 版本不能比 CP 新 |
| **patch 可以不同** | 容忍 patch 差异 |

**示例**：CP 为 `3.9.0.1` 时
- ✅ 接受：3.9.0.0、3.8.1.0、3.7.x、甚至 3.9.1.0（更新的 patch）
- ❌ 拒绝：2.8.x（major 不匹配）、3.10.x（minor 更新）

插件版本遵循同样规则。**校验失败时 CP 会停止向不兼容的 DP 推送新配置**（DP 保持旧配置继续跑，但配置会僵住 —— 这是隐蔽故障，要监控 DP 配置版本）。

### 4.5 LTS 升级路径

```
2.8 LTS ──→ 3.4 LTS ──→ 3.10 LTS ──→ 3.14 LTS ──→ (3.18 LTS, 2027-03)
```
**不能跳级**。每级有专门升级指南 + "Convert entity configuration" 资源（`deck file convert`）。

### 4.6 Breaking Changes 清单（3.10 → 3.16）

#### 3.16.0.0
- **CEL 引擎从 `cel-rust` 换成 `cel-cpp`**，两个行为变化：
  1. 引号转义序列现在会正确反转义：`"\'"` → `'`（原来保留为 `\'`）
  2. 访问 `kong.ctx.shared` 或 `principal.metadata` 中**不存在的 map key** 现在抛 `no such key` 错误（原来返回 `null`）
- **已知问题**：Entitlement Enforcement 插件接受 `config.credit_balance_required` 和 `NO_CREDIT_AVAILABLE` 但**完全无效**，避免使用。

#### 3.15.0.0
- ⚠️ **License 过期 → Admin API 变为只读**。仅 `/licenses` 和 keyring recovery 端点可写。**代理流量不受影响**。→ 必须建立 license 续期自动化与告警。
- **Workspace 名称限制**：不能匹配 Admin API 顶级路由段。冲突的 workspace 必须在启动/迁移前手动改名（否则阻塞 CP 启动）。
- **已知问题**：
  - 克隆的插件配置后拒绝优先级更新（绕过：删除后重新添加实例）
  - **distroless 镜像与 KIC 不兼容**（helper 容器缺 `rm`）
  - **distroless 镜像意外终止后无法重启**（残留 Unix socket）
  - workspace 名冲突阻塞控制面启动

#### 3.14.0.0（LTS）—— 变更最多的一版，从 3.10 升上来要重点审
- **Route 默认 protocols 从 `http,https` 改为 `https`**（新建 Route）
- **移除 SHA1**：Event hooks 改用 HMAC-SHA256 签名；Basic Auth 默认 SHA256；HMAC Auth 默认列表去掉 HMAC-SHA1；OAuth2 缓存键用 SHA256
- **`hide_credentials` 默认改为 `true`**，涉及 **10 个认证插件**（Key Auth、OAuth2、OpenID Connect 等）
- ⚠️ **`tls_certificate_verify` 默认改为 `on`** —— 影响面极广：PostgreSQL 连接、Gateway Services、**数十个带 `ssl_verify` 字段的插件**、HashiCorp Vault、自定义插件、Event Hooks。**升级前必须审计所有 `ssl_verify` 字段并导入受信任证书**，否则连接大面积失败。
- **OpenID Connect**：`config.consumer_claim` → `config.consumer_claims`（数组的数组）；header claim 字段 → `config.upstream_headers` / `config.downstream_headers`（支持嵌套 claim）
- **OpenTelemetry**：`config.access_logs_endpoint` → `config.access_logs.endpoint`
- ⚠️ **Lua 沙箱**：`untrusted_lua` 默认从 `sandbox` 改为 **`strict`**，**非受信 Lua 代码中的网络操作被阻断**。有自定义插件/脚本的要复查。
- 3.14.0.2：Service Protection 插件优先级 915 → 901
- 已知问题：OIDC 嵌套 claim 返回 403（3.14.0.1 修复）

#### 3.13.0.0
- Admin API 现在把**空的 record/map 字段序列化为对象 `{}`** 而不是数组 `[]` → 客户端解析代码要改
- AI Semantic Prompt Guard：`config.rules.max_request_body_size` → `config.max_request_body_size`
- 3.13.0.3：Service Protection 优先级 915 → 901
- 已知问题：OpenTelemetry 在请求计数指标中暴露 `kong.response.status_code` 而非 `http.response.status_code`

#### 3.12.0.0
- **Kafka Consume 插件不能再绑定到 Service 级别**
- 内部 `konnect-application-auth` 插件优先级 **950 → 960**（自定义插件优先级在这个区间的会受影响）
- AI Semantic Cache / AI Semantic Prompt Guard / AI Proxy Advanced 改变 namespace 存储 → **之前的缓存全部失效**
- 3.12.0.6：Service Protection 优先级 915 → 901
- 已知问题：Kong Manager 可能无法为 Kafka/Confluent 插件保存 `schema_registry` 认证模式 `none`

#### 3.11.0.0
- ⚠️ **WASM 模块支持完全移除**。Datakit 改为原生 Lua 插件运行，并**去掉 `handlebars` 节点类型**
- AI Proxy 的 route type `preserve` **弃用**
- **已知问题**：
  - 3.10 → 3.11.0.0 时 AI Gateway license 迁移失败（3.11.0.1 修复）
  - **stream 模式下增量配置同步损坏**（3.11.0.3 修复）
  - **ARM64 Docker 镜像缺 Brotli 模块**（未修复）
  - Datakit `jq` 节点的 header 查找区分大小写（未修复）

#### 3.10.0.0（LTS）
- **AI 指标日志键 `ai.ai-proxy` → `ai.proxy`** → 日志流水线配置要更新
- 弃用：`config.route_type` 的 `preserve` 模式（改用 `config.llm_format`）、`config.model.options.upstream_path`（改用 `upstream_url`）
- **AI Rate Limiting Advanced：`window_size` 和 `limit` 现在必须是数字数组**
- `kong.service.request.clear_query_arg` 把空格编码为 `%20` 而不是 `+`
- ⚠️ **free mode 弃用**：未来版本会把无 license 网关当作 license 过期处理
- 3.10.0.10：Service Protection 优先级 915 → 901
- 已知问题：stream 模式增量同步损坏（3.10.0.6 修复）、ARM64 镜像缺 Brotli（未修复）

#### 跨版本主题与应对动作

| 关注点 | 需要的动作 |
|---|---|
| **Service Protection 优先级 915→901** | 已 backport 到 3.10.0.10 / 3.11.0.10 / 3.12.0.6 / 3.13.0.3 / 3.14.0.2，注意与其他插件的执行顺序 |
| **TLS 校验默认 on（3.14）** | 审计所有 `ssl_verify` 字段，导入受信 CA 证书 |
| **CEL 引擎替换（3.16）** | 测试条件表达式的转义与缺失 key 行为 |
| **License 过期只读（3.15）** | 建立 license 续期自动化 + 到期告警 |
| **Lua 沙箱 strict（3.14）** | 复查自定义/非受信插件代码里的网络调用 |
| **LTS 配置转换** | 3.10→3.14 用 `deck file convert` |
| **健康检查状态码变更** | changelog 提到状态码有变化，**依赖旧状态码的 K8s readiness probe 必须在升级前更新** |

---

## 5. Hybrid 模式专项运维

### 5.1 mTLS 证书模式（`cluster_mtls`）

| 模式 | 机制 | 适用 |
|---|---|---|
| **`shared`**（默认） | CP 和 DP 用**同一对** `cluster_cert` / `cluster_cert_key`，由 `kong hybrid gen_cert` 生成 | 简单场景、单一信任域 |
| **`pki`** | 每个 DP 有**独立证书**，全部由 `cluster_ca_cert` 指定的公共 CA 签发。DP 用该 CA 验证 CP，CP 验证每个 DP 证书 | 大规模、需要单独吊销 |
| **`pki_check_cn`** | 同 `pki`，额外校验 DP 证书的 CN 是否在 `cluster_allowed_common_names` 中 | 最高安全要求 |

**证书 EKU 要求（pki 模式）**：
- **DP 证书**必须包含 `TLS Web Client Authentication` 扩展密钥用途
- **CP 证书**必须包含 `TLS Web Server Authentication`
- CP 侧必须上传**足够的证书链**才能验证 DP 证书

**`cluster_server_name`**：必须匹配 CP 证书的 CN 或 SAN（TLS SNI 握手用）。`shared` 模式下被忽略，默认为 `kong_clustering`。

**生成证书**：
```bash
kong hybrid gen_cert                    # 默认生成 ./cluster.crt 和 ./cluster.key
kong hybrid gen_cert /path/c.crt /path/c.key -d 1095   # -d/--days，默认 1095 天（3 年）
```
> ⚠️ **默认有效期 3 年**，一定要登记到证书到期台账并设告警。证书过期 = DP 全部失联。

### 5.2 CP 侧配置（纯管理节点）

```ini
role = control_plane
database = postgres
pg_host = <db-host>
cluster_listen = 0.0.0.0:8005
cluster_mtls = shared
cluster_cert = /etc/kong/cluster.crt
cluster_cert_key = /etc/kong/cluster.key
cluster_telemetry_listen = 0.0.0.0:8006
admin_listen = 0.0.0.0:8001     # 或限制在内网地址
proxy_listen = off              # ← 关闭代理
stream_listen = off             # ← 关闭四层
```
> 把 `proxy_listen` 和 `stream_listen` 都设为 `off`，CP 就成为**纯管理节点**，不代理任何流量。

### 5.3 DP 侧配置

```ini
role = data_plane
database = off
cluster_control_plane = cp.internal:8005
cluster_mtls = shared
cluster_cert = /etc/kong/cluster.crt
cluster_cert_key = /etc/kong/cluster.key
cluster_server_name = kong_clustering
cluster_telemetry_endpoint = cp.internal:8006
proxy_listen = 0.0.0.0:8000, 0.0.0.0:8443 ssl
declarative_config = /etc/kong/fallback.yml   # ← 缓存失效时的兜底配置
```

### 5.4 网络分区时的行为（容灾要点）

| 场景 | 行为 |
|---|---|
| **CP 宕机** | DP **正常代理流量**，使用缓存在 `dbless.lmdb` 目录中的配置 |
| **重连尝试** | DP "持续尝试重建通信" |
| **DP 重启（断连期间）** | ✅ **安全**，从本地缓存重新加载 |
| **CP 恢复** | DP 重连，CP **推送最新配置**（不是重放排队期间的更新） |
| **断连期间新增 DP** | 可以：从另一台 DP **拷贝 LMDB 目录**，或提供声明式配置文件 |
| **遥测数据** | 累积在缓冲区（默认 **100,000 条请求**），满了丢**旧的** |

**长期断连的两大风险**：
1. **DP 节点上的 license 过期** → 触发 3.15+ 的只读行为
2. **缓存文件丢失** → 节点会**"空启动"**（start up empty），即无任何路由配置，所有请求 404

**兜底方案**：设置 `declarative_config` 指向一份 fallback YAML，防止缓存失效后空跑。这是官方 FAQ 明确推荐的做法。

### 5.5 配置同步

- **全量同步**（默认）：每次变更推送完整配置集。
- **增量同步**（3.10+）：`incremental_sync = on`，只发变更部分。大规模集群强烈建议开启，但注意 **stream 模式下 3.10.0.6 / 3.11.0.3 之前的版本增量同步是坏的**。
- **payload 上限**：`cluster_max_payload = 16777216`（16 MB）。配置超大时会失败，需调高。
- **失联 DP 清理**：`cluster_data_plane_purge_delay = 1209600`（14 天）后 CP 清理该 DP 记录。

---
