---
title: "Kong Gateway（04）：故障排查实战"
date: 2026-12-08T16:55:00+08:00
draft: false
description: "从告警到定因的八类分流总纲、排查地基（日志指纹与动态调参）、404 no Route matched 八种定因、插件静默失效与 license no-op、上游健康检查阈值与重试语义、Hybrid CP↔DP 失联与配置僵住、DB 故障与宕机韧性、DB-less 与 LMDB、升级迁移指纹、进程与 worker 故障、四个实战案例与速查卡。"
tags: ["Kong", "故障排查", "Hybrid", "路由"]
series: "Kong Gateway 运维"
---

> 整理自 Kong 官方文档（developer.konghq.com，Gateway 文档 + 30 余篇 support/KB 文章原文），整理日期 2026-12-08。03 篇 §5.5 给了十行排障工具箱——本篇把每一行**展开成完整诊断流**；02 篇给了 Hybrid 行为表与升级规则——本篇给这些行为的**定因路径与命令**。[Nginx 04 排障篇](/posts/nginx-04-troubleshoot/) 已覆盖代理层通用故障（502/504/499/证书轮换）——本篇只讲 Kong 自身层，上游连接类两篇互为镜像。系列基线 Enterprise 3.16.0.4（01 篇 §1），生产锚点 3.14 LTS；OSS（3.9.5）差异点单独标注。凡版本行为存疑处标"需查证"。
>
> **本系列**：[01 版本、部署模式与安装配置](/posts/kong-01-deploy/) · [02 容量、数据库与 Hybrid 运维](/posts/kong-02-ops/) · [03 监控、安全与规模化](/posts/kong-03-scale/) · **04 故障排查实战（本篇）**

---

## 1. 排查总纲：从告警到定因

八类分流（第一问永远是"你是什么模式"——Traditional / Hybrid / DB-less 的故障面完全不同，01 篇 §2 模式对比回链）：

| # | 告警/现象 | 第一动作 | 本篇章节 |
|---|---|---|---|
| 1 | 客户端 404 `{"message":"no Route matched with those values"}` | 请求带 `Kong-Debug: 1` 看 Kong-Route-Id | §3 |
| 2 | 插件"没生效"（限流没限住/鉴权放行） | error.log debug 级找 `nop'ing '<plugin>:...'` | §4 |
| 3 | 上游 5xx、503 burst、部分 target 不收流量 | `GET /upstreams/<name>/targets/all` 看健康计数 | §5 |
| 4 | Traditional：Admin API 报错/启动失败/偶发 500 | error.log 找 `[PostgreSQL error]` 前缀 | §7 |
| 5 | Hybrid：DP 不收新配置/证书告警/失联 | `GET /clustering/data-planes` 看 last_seen（**sync_status 不可信**） | §6 |
| 6 | DB-less：启动失败/`POST /config` 413/全 404 | `kong config parse` 验文件 | §8 |
| 7 | 升级后起不来/迁移报错 | `kong migrations status` 对照 binary 版本 | §9 |
| 8 | worker 重启风暴/CPU 或内存异常/延迟长尾 | `kong debug profiling` + `/status` 共享区占用 | §10 |

第一动作三件套：

```bash
# 1. 节点状态：共享内存区占用（kong_core_db_cache / prometheus_metrics 等）
curl -s http://127.0.0.1:8007/status | jq '.memory.lua_shared_dicts'
# 2. 就绪门禁（Helm 默认 readiness 探针；503 时 body 带 message）
curl -i http://127.0.0.1:8100/status/ready   # 裸装默认 status_listen 8007
# 3. Hybrid 集群视图（Traditional 下无此端点）
curl -s http://127.0.0.1:8001/clustering/data-planes \
  | jq '.data[] | {hostname,version,last_seen,config_hash,sync_status}'
```

## 2. 排查地基：日志指纹与动态调参

**日志家族指纹**（error.log 前缀聚类法，`prefix/logs/error.log`；Docker 下默认 symlink 到 stdout，改路径才能落盘）：

| 前缀 | 指向 |
|---|---|
| `[PostgreSQL error]` | DB 连接家族（§7） |
| `[clustering]` / `data_plane.lua` | CP↔DP 同步（§6） |
| `nop'ing '<plugin>:...'` | EE 插件静默跳过（§4） |
| `[request-debug]` | 请求级调试（§2.2） |
| `[kong] config.lua ... not enough space` | LMDB 容量（§8） |

**运行时调参四件套**（不重启）：

```bash
# 1. 动态日志级（DB-less 不可用；不持久化，重启还原）
kong debug log_level set --level debug        # --timeout 60 自动还原
curl -X POST http://localhost:8001/debug/node/log-level/debug   # Admin API（EE）
# 2. 性能剖析（03 篇 §5.5 一行式的展开）
kong debug profiling cpu start                # 火焰图
kong debug profiling memory start             # GC 堆
# 3. 请求级调试（request_debug 默认 on，token 随机）
TOKEN=$(cat /usr/local/kong/.request_debug_token)
curl -s -D- -o /dev/null http://localhost:8000/api \
  -H "X-Kong-Request-Debug: *" -H "X-Kong-Request-Debug-Token: $TOKEN"
# 输出 X-Kong-Request-Debug-Response-Head... JSON：rewrite/access/balancer/plugins/dns/upstream 各段耗时
# 4. 路由调试头（默认 off，kong.conf 里 allow_debug_header = on）
curl -s -o /dev/null -D- -H 'Kong-Debug: 1' http://localhost:8000/path
```

**三组延迟头粗定位**：`X-Kong-Proxy-Latency`（Kong 内部+插件）vs `X-Kong-Upstream-Latency`（首字节）——**proxy 高 upstream 低 = Kong/插件问题；两边都高 = 上游问题**（与 Nginx 04 的 rt 分布二分法同思路）。**X-Kong-Request-Id 是把 access.log、error.log、debug 头串起来的钥匙**。审计查"谁改了 Route"：`GET /audit/requests`。

## 3. 路由不匹配：404 "no Route matched" 八种定因

1. **匹配字段全命中**：hosts/methods/headers/snis/paths 是 AND 关系，每字段至少一个值命中
2. **优先级踩踏**：traditional 模式优先级 = 字段数 → 无通配 host 优先 → 非 Host header 数 → regex（regex_priority 大者先）→ path 长度 → **created_at 早者先**；`traditional_compat` 用 match weight **不用 created_at**；低优先级路由抢流量时 `route_match_calculation = strict`（默认 `original`）
3. **Host 值大小写敏感**（RFC：header 名不敏感、**值敏感**）：`Example.com` ≠ `example.com` → 404。三解：客户端规范化 / Route hosts 列全部变体 / global pre-function 转小写
4. **CORS 预检 404**：Route 用 headers 匹配时，OPTIONS 预检不带自定义头 → 404；解法加一条只收 OPTIONS 的同路径 Route
5. **protocols 不匹配**：3.14+ 新建 Route 默认 `protocols=[https]`，HTTP 打 HTTPS-only Route 返回 **426** `Please use HTTPS protocol`；`https_redirect_status_code`（301/302/307/308）改跳转
6. **regex 语法**：只有 `~` 前缀才是 regex；不带 `~` 是普通前缀
7. **工作区隔离**：未匹配请求不属于任何非默认 workspace——非默认工作区的 global log 插件抓不到 404，要在 default workspace 挂 global log 插件
8. **K8s 扩容窗口 404**：新 pod 就绪探针是进程级时，路由器未构建完成就接流量 → 瞬时 404；readiness 应指向 `/status/ready`（配置就绪前 503）

**安全警报（CVE-2026-92440，High 7.0）**：`router_flavor=traditional_compatible` + `route_match_calculation=original` 组合下多 Route 同请求时优先级算错 → **route 级安全插件被跳过**；修复：改 `strict` 或升 3.16.0.4 / 3.14.0.20。

## 4. 插件故障：从"没生效"到日志证据

定因路径（按概率排序）：

1. **EE 插件静默 no-op（license）**：DP 无有效 license 时 EE 插件直接跳过执行——**不报错，只在 debug 日志留痕**：

```
nop'ing 'mtls-auth:access, ee_plugins[READ]=false
```

正确姿势：Hybrid 下 `POST /licenses` 到 CP Admin API 让其下发；用 `license_data`/`license_path` 配在 DP 的**不会**下发。license 日志四档：到期前 90 天 warn / 30 天 error / 过期后 30 天宽限 crit / 宽限过 crit；`GET /` 的 `.license` 字段可做告警（02 篇 L233 "3.15+ 过期 Admin API 只读"是同一生命线的另一断面）

2. **作用域与优先级**：单实例每请求只跑一次；优先级 Consumer+Route+Service > … > 单实体 > global；Consumer Group 之间按名字母序 tie-break
3. **schema 拒绝（创建时而非运行时）**：如 rate-limiting-advanced `strategy=cluster` 在 Hybrid/DB-less 直接报 `strategy 'cluster' is not supported...use 'redis'...or set 'sync_rate' to -1`
4. **DB-less 只读**：实体端点 POST/PATCH/DELETE 返回 **405**（`/config` 与 target 健康态 POST 例外）
5. **配置没下发**：转 §6

默认值注意：rate-limiting `policy=local`、`fault_tolerant=true`（**Redis 挂了照常代理 = 临时停限流**）、`error_code=429`；`plugins=bundled` 是加载不是启用。

## 5. 上游与负载均衡：阈值、熔断与重试

（与 Nginx 04 §6 分工：那里讲被动摘除动力学，这里讲 healthchecks 实体与阈值语义）

**健康检查默认值全表（默认全关！）**：

| 维度 | 默认 | 坑点 |
|---|---|---|
| `active.healthy.interval` / `active.unhealthy.interval` | **0 / 0** | 主动检查默认不开 |
| `passive.unhealthy.http_failures` / `tcp_failures` / `timeouts` | **0 / 0 / 0** | **被动熔断默认不开** |
| `passive.unhealthy.http_statuses` | 429, 500, 503 | **502/504 不在被动列表**（与 active 不同） |
| `active.unhealthy.http_statuses` | 429,404,500,501,502,503,504,505 | 启用后生效 |
| `healthchecks.threshold` | 0 | Upstream 级容量熔断默认关——可用容量低于阈值时**整个 Upstream 返回 503**（Kong 特有"集体熔断"） |

- **被动摘除不会自愈**：需配主动检查自动恢复；传统模式手动恢复 `PUT /upstreams/{u}/targets/{t}/healthy`——**Hybrid/Konnect 没有此端点**
- **DNS 权重陷阱**：Target 是域名时，每个解析出的 IP 都成为**独立 target 且继承同权重** → 流量分配与预期不符；Kong 权重必须整数
- **重试语义（官方口径）**：错误仅在**传输层**触发重试（连接失败/读写头错误）；上游返回 5xx/429 **不重试**；响应已开始流式后不重试；POST/PATCH 仅当"TCP 连接失败发生在上游收到请求前"才重试；改行为注入 nginx `proxy_next_upstream`
- **延迟放大**：`retries` 是 Service 属性；每次重试时间累计进 `X-Kong-Proxy-Latency`——**60s 超时 × retries=5 = 5 分钟才 504**
- Service 超时 `connect/write/read_timeout` 全默认 **60000ms**（两次读写之间，非总时长——与 Nginx 04 §3 read_timeout 语义对齐）

## 6. Hybrid 集群：CP↔DP 失联与配置僵住

（02 篇 L353-368 行为表的定因展开）

**6.1 确认"是否真的失联"——三个陷阱字段**：

- **`sync_status` 不可信**：是 DP 最后一次成功上报时写的，之后不重估——**DP 关机后照样显示 "normal"**
- 判断活跃看 **`last_seen`**（unix 时间戳）：`select(.last_seen > (now|floor)-3600)`
- `config_hash` 变化 = 配置已同步到位；端点**默认只回 100 条**，DP 多时 `?size=N` 分页

**6.2 连接失败与证书三类错**（DP 启动顺序：本地缓存 `dbless.lmdb` → `declarative_config` → 都没有则**空启动全 404** → 无论如何尝试连 CP）：

```
shared 模式：
  tls handshake failed: certificate host mismatch
    → 集群证书 CN 必须是 kong_clustering！openssl 自签最易错
    → 修复：kong hybrid gen_cert（CN 自动正确，默认 1095 天）或 -subj "/CN=kong_clustering"
  unable to verify the first certificate
    → CA 文件只放了中间证书，要给全链（root+intermediate）
pki 模式：
  cluster_server_name 必须匹配 CP 证书 CN
  telemetry 端口 8006 还要单独配 cluster_telemetry_server_name
    → 否则 telemetry, tls handshake failed
```

**6.3 版本兼容静默故障**（02 篇 §3 升级规则的故障化）：

- DP minor > CP → 连接被拒，状态 `kong_version_incompatible`，DP **收不到任何配置**
- CP > DP → CP 不广播 `kong.sync.v2` 能力 → **静默回退全量 sync.v1，无任何报错**——增量同步只在 CP/DP 版本**完全一致**时生效
- 增量同步自动触发全量的条件：断连积压 **>512 条变更**、时钟漂移/数据损坏
- **绕过 Admin API 直接写 CP 数据库** → DP 自认为最新跳过拉取 → 新 Route 全 404；修复：删 `dbless.lmdb` 重启强刷

**6.4 DP 同步失败但不是网络**：

- `data_plane.lua:365: [clustering] unable to update running config: no memory` → 不是系统内存，是 **`kong_core_db_cache` 共享区满了**（`/status` 看 `allocated_slabs == capacity`）→ 加 `mem_cache_size`
- 配置推送 413：`Configuration does not fit in LMDB database` → `lmdb_map_size`（**现行默认 2048m，旧文档/旧版本 128m 已过时**）
- 心跳与清理：心跳 30s、5-10s 重连；遥测缓冲满丢旧；`cluster_data_plane_purge_delay` 默认 14 天
- 深度调试：CP/DP WebSocket 是 mTLS 的——KB 给了 stunnel MITM + tcpdump 抓明文流程（DP 落盘 `config.cache.json.gz` 可 gunzip 解出声明式配置）

## 7. Traditional 数据库：连接失败家族与宕机韧性

**连接失败日志家族**（`[PostgreSQL error]` 前缀）：

| 日志 | 根因 | 处置 |
|---|---|---|
| `no pg_hba.conf entry ... SSL off` | Kong 未启用 SSL 但 PG 强制 | `pg_ssl=on` |
| `server does not support SSL connections` | 反向：PG 端没开 ssl | PG 端开或 Kong 关 |
| `password authentication failed` | **kong.conf 密码含 `#` 被当注释截断** | 转义 `\#` 或用 `KONG_PG_PASSWORD` |
| `failed to retrieve PostgreSQL server_version_num` | 兜底前缀，`pg_timeout`（默认 5000ms）内连不上 | 网络与凭据 |

**DB 宕机时代理韧性**（02 篇没写 `db_resurrect_ttl`，本篇补）：`db_cache_ttl=0`（实体永不过期）+ `db_resurrect_ttl`（默认 **30s**，宕机时持续复活旧值）+ `db_update_frequency=5` + `db_cache_warmup_entities`（默认只预热 `services`；routes 不需要——在内存路由器里）。**多节点最终一致**：A 节点删实体后 B 节点最多等 5s 才失效缓存；`/cache/{key}` 查/清、`DELETE /cache` 清全节点（高流量节点慎用——击穿）。`pg_max_concurrent_queries`（默认 0 不限，设置后 per-worker）超限报 500。

## 8. DB-less：声明式配置的加载与容量

- **启动前校验**：`kong config parse <file>`（只查不加载，报具体 schema 违规位置）；无节点验证：`docker run --rm -v $PWD:/config -e KONG_DATABASE=off kong/kong-gateway:3.14.0.0 kong config parse /config/kong.yaml`
- **容量 413**：`POST /config` 报 `Configuration does not fit in LMDB database` → `lmdb_map_size`（默认 2048m；文件按需增长，MVCC 需 headroom）
- **405 只读**：只有 `/config` 和 target 健康态可写；`/config` 只影响本节点
- **K8s ConfigMap 陷阱**：外挂 ConfigMap 不进 deployment 注解 hash → 改完必须 `kubectl rollout restart deploy`
- **`tls_certificate_verify=on`（3.14+ 默认）联动**：声明式配置里有 `tls_verify=false` 的 Service/插件 → **DB-less 直接起不来**；Traditional 能跑但更新报错；Hybrid DP 收不到配置——**同一默认值在三种模式下表现不同**，"升级后突然坏"的高频源

## 9. 升级与迁移故障：schema 不一致的一组指纹

| 日志指纹 | 根因 | 处置 |
|---|---|---|
| `<plugin> plugin is in use but not enabled` | DB 有该插件配置但本节点 plugins 未含/文件未装 | plugins 补名或装文件；升级前清配置 |
| `MDB_DBS_FULL: Environment maxdbs limit reached` | 3.10.0.2+ 要求 `lmdb_max_databases 3`（增量同步双库，硬编码不可改）；或自定义 nginx 模板丢了 `include 'nginx-inject.conf';` | 模板补 include；**不要手加已废弃的 `lmdb_encryption_key`**（会 `unknown directive` 起不来） |
| `no unique or exclusion constraint matching the ON CONFLICT specification` | **binary 新于已应用迁移**（3.12.0.0 改过 license 表唯一索引） | `kong migrations up` + 全节点升完后 `kong migrations finish` |
| `nginx configuration is invalid` | 自定义模板基于别的 Kong 版本 | 模板与版本同步 |
| `socket() [::]:8000 failed (97)` | Helm 默认 IPv6 监听但集群禁 IPv6 | chart 关 `[::]` |
| `Cannot mkdir: Read-only file system` | `readOnlyRootFilesystem: true` 无 /tmp、prefix 卷 | 挂 emptyDir |
| startup-critical：cluster_cert 三件套走 Vault 解析失败 | **DP 完全起不来，弹性机制不生效**（cp-outage 页官方警告，01 篇 L389 回链） | 落盘或高可用 Vault |

迁移纪律：`kong migrations status`（JSON）对照 `kong version -a`；bootstrap 不可逆；`--lock-timeout`（默认 60s）处理并发迁移锁。

## 10. 进程与 worker：OOM、定时器与指标失真

1. **worker `exited on signal 9`**（OOM Kill）：`nginx_worker_processes=auto`（=核数）在大流量下单 worker OOM；官方建议**先降 worker 数（2~4）+ 水平扩**
2. **定时器耗尽**：`4096 lua_max_running_timers are not enough`——大流量+内存压力+DNS 失败+上游慢共同挤爆；`lua_max_running_timers` 默认 4096，需自定义 nginx 模板加，每次 ≤4096 步进
3. **版本已知回退**：3.10.0.0/0.1 keepalive 连接池对 >32 字符 hostname 匹配错误 → 吞吐下降，升 3.10.0.2+
4. **指标缺失/失真**：Prometheus 插件 3.14+ 起 `status_code_metrics`、`latency_metrics` **默认 off**；`prometheus_metrics` 共享 dict 默认 5MB，满则驱逐旧指标——`/status` 里 `allocated_slabs==capacity` 即满，`nginx_http_lua_shared_dict = "prometheus_metrics 100m"` 扩容
5. **TLS 上游握手错**（与 Nginx 04 §9 分工：那里讲入站证书轮换，这里讲 Kong 出站）：`unsafe legacy renegotiation disabled`（3.4+ OpenSSL 3.1.1 对老后端）→ 升级后端或 `nginx_proxy_proxy_ssl_conf_command = Options +UnsafeLegacyRenegotiation`（下策）；`upstream sent too big header` → `KONG_NGINX_PROXY_PROXY_BUFFER_SIZE` 与 `PROXY_BUFFERS` **必须成对**设（默认 4k / `8 4k`），只设一个 Kong 起不来
6. **DNS 层**：`dns_stale_ttl` 默认 3600（解析器挂掉后旧记录续命）、`dns_error_ttl=1`、`dns_not_found_ttl=30`

## 11. 实战案例

### 案例 1：K8s 扩容窗口的瞬时 404 风暴

- **现象**：HPA 扩出新 Kong pod 后几秒内零星 404，稳定后恢复；DP 空缓存重启时全量 404
- **定位**：body `no Route matched with those values`；新 pod 就绪探针是 TCP/进程级，路由器还没从首次同步构建完成就接流量；对照 DP 启动顺序三步与 `/status/ready` 语义
- **处置**：readiness 指向 `/status/ready`（现行 Helm chart 默认已是）；混合模式给 DP 配 `declarative_config` 兜底
- **教训**：`/status`（liveness）与 `/status/ready`（readiness）语义不同——探针指向哪个端点决定"空启动窗口"是否存在

### 案例 2：DP 集体不收新配置（no memory）

- **现象**：配置量增长后 CP 改配置部分 DP 不生效；DP 日志 `unable to update running config: no memory`，但系统内存明明充足
- **定位**：此"no memory"指 `kong_core_db_cache` 共享区（`mem_cache_size` 默认 128m）；`/status` 看到 `allocated_slabs == capacity`（128/128 MiB）即满
- **处置**：调大 `mem_cache_size`；按 03 篇经验值（≈500MB×worker）重估；建立共享区占用告警
- **教训**：Kong 的"内存"告警要看**共享区占用**而不是系统内存；配置增长是慢变量，要进容量清单

### 案例 3：openssl 自签集群证书导致 DP 全部失联

- **现象**：新搭 Hybrid，DP 起得来但配置永远同步不过来，反复 `tls handshake failed: certificate host mismatch`
- **定位**：shared 模式要求集群证书 CN 固定为 `kong_clustering`；手工 openssl 生成时 CN 写成了主机名。区分三型错：CN 错（host mismatch）→ 全链缺（first certificate）→ telemetry SNI 错（8006 需单独 `cluster_telemetry_server_name`）
- **处置**：改用 `kong hybrid gen_cert` 或 `-subj "/CN=kong_clustering"` 重签；pki 模式核对 EKU 与全链
- **教训**：集群证书是 startup-critical + 全 DP 命脉——生成工具用官方的、到期台账告警

### 案例 4：EE 插件"静默失效"（限流没限住）

- **现象**：上线 rate-limiting-advanced 后客户端远超限额也没 429；mtls-auth 路由不带客户端证书也能通
- **定位**：临时 `kong debug log_level set --level debug`（不重启），每请求出现 `nop'ing 'rate-limiting-advanced:access, ee_plugins[READ]=false`——DP 没有 license 时 EE 插件全部跳过；根因是 license 配在 DP 而不是走 CP 下发
- **处置**：`POST /licenses` 到 CP Admin API 由 CP 分发；接入 license 四档日志告警 + `GET /` 的 `.license` 字段
- **教训**：EE 插件失效**不报错**，只在 debug 日志留痕——"插件没生效"第一查 license

## 12. 排查速查卡

| 症状/日志指纹 | 第一动作 | 本篇章节 |
|---|---|---|
| 404 no Route matched | `Kong-Debug: 1` 看路由 ID + 八定因过一遍 | §3 |
| 插件没生效（无报错） | debug 级找 `nop'ing` → license | §4 |
| target 不收流量 | `targets/all` 健康计数 + 阈值默认值 | §5 |
| DP 不收配置 | `last_seen`（**不信 sync_status**）+ 版本对照 | §6 |
| `certificate host mismatch` | CN=kong_clustering + telemetry SNI | §6.2 |
| `no memory`（系统内存充足） | `/status` 共享区 allocated==capacity | §6.4 |
| `ON CONFLICT` 报错 | migrations status 对照 binary | §9 |
| worker signal 9 | 降 worker 数 + 水平扩 | §10 |
| proxy 延迟高 upstream 低 | 插件 flame graph | §2.2 |

**故障排查检查清单**（呼应 03 篇 §5.6 告警清单）：

```
□ /status/ready 作为 readiness 探针（非进程级）
□ sync_status 不进监控，last_seen 时效告警
□ DP 与 CP 版本完全一致才能用增量同步——升级窗口说明
□ license 走 CP 下发 + 四档日志告警 + .license 字段采集
□ 健康检查阈值显式配置（默认全关）+ hybrid 无手动恢复端点的预案
□ mem_cache_size / prometheus_metrics dict 占用进监控
□ 集群证书 CN=kong_clustering + 到期台账
□ CVE-2026-92440：route_match_calculation=strict 或已升级
□ KONG_NGINX_PROXY_PROXY_BUFFER_SIZE/BUFFERS 成对设置
□ 大流量节点 worker 数 2~4 而非 auto
```

## 附录：默认值速查与参考链接

关键默认值（官方文档核实）：`allow_debug_header=off`；`request_debug=on`；`router_flavor=traditional_compatible`；`worker_consistency=eventual`；`pg_timeout=5000ms`；`db_update_frequency=5s`；`db_resurrect_ttl=30s`；`dns_stale_ttl=3600`；`incremental_sync=off`（3.10+，版本一致才生效）；`cluster_max_payload=16MB`；`lmdb_map_size=2048m`（旧文档 128m 过时）；Service 超时三值 60000ms；健康检查默认全关。

| 主题 | URL（developer.konghq.com/gateway/） |
|---|---|
| Traditional 路由优先级 | routing/traditional/ |
| Route 实体 | entities/route/ |
| 插件优先级 | plugins/plugin-ordering/ |
| 健康检查与熔断 | traffic-control/health-checks-circuit-breakers/ |
| 代理与重试 | traffic-control/proxying/ |
| CP↔DP 通信 | cp-dp-communication/ |
| 增量同步 | incremental-config-sync/ |
| DP 版本兼容 | data-plane-version-compatibility/ |
| DB-less | db-less-mode/ |
| 请求调试 | debug-requests/ |
| 日志（动态级别） | logs/ |
| Traditional 模式缓存 | traditional-mode/ |

*默认值与错误串均来自本轮直接抓取的官方页面与 KB 原文；需查证项：Service retries 默认值（社区常识 5，未在文档直接核实）、status 端口 Helm 8100 与裸装 8007 的口径差异已按双口径表述、OSS 3.9.5 与 3.16 的功能差（动态日志/优先级排序/request-debug）逐项未标注处默认 EE 行为。*
