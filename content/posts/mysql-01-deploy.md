---
title: "MySQL 9.7（01）：版本、安装与基础部署"
date: 2026-12-04T08:00:00+08:00
draft: false
description: "LTS + Innovation 双轨发布模型、9.7/8.4/8.0 关键特性演进与升级检查清单、安装方式选型（yum/apt/Generic Binary/Docker）、目录与磁盘规划、my.cnf 生产模板（16C/64G）、systemd 单元与开机自启验证、初始化与安全加固 SOP。"
tags: ["MySQL", "部署", "安装", "my.cnf"]
series: "MySQL 9.7 运维"
---

> 篇内小节编号 1.x（第 1 章）、2.1~2.5（第 2 章前半）；第 2 章后半（2.6~2.12）在 [02 篇](/posts/mysql-02-ops/)。

## 一、版本全景与选型

### 1.1 发布模型：LTS + Innovation 双轨

MySQL 自 8.4 起采用类似 Ubuntu 的双轨模型；2026 年起 Innovation 创新版改用「年度命名」（`26.x` = 2026 年发布），LTS 保持 9.x 序列。

| 版本 | 类型 | 发布 | Premier 至 | Extended 至 | 定位 |
|------|------|------|-----------|-------------|------|
| **9.7** | **LTS（当前推荐）** | 2026-04-21 | 2031-04 | **2034-04** | 生产首选，5+3 年 |
| **8.4** | LTS | 2024-04-30 | 2029-04 | 2032-04 | 存量生产主力 |
| 8.0 | GA | 2018-04 | 已结束 | **2026-04-30 EOL** | ⚠️ 已停止支持 |
| 9.0~9.6 | Innovation | 2024-07 起约每季 | 约 6 个月被取代 | — | 新特性预研 |
| 26.7 / 26.10 | Innovation（年度命名） | 2026 | 短期 | — | 新特性预研 |

**选型结论：**
- 新建生产 → **9.7 LTS**；存量 8.4 → 不必急动，2032 前规划升级即可。
- **8.0 已 EOL（2026-04-30）→ 必须排迁移**：先升到 8.0 最新小版本，再 in-place 到 9.7。
- Innovation 只进 CI/预研环境，验证通过等它进入下一个 LTS 才上生产。

### 1.2 各版本关键特性演进

**8.4 LTS 相对 8.0 的核心变化（升级前必读）：**

- **移除（配置里还写着会导致启动失败）**：
  - 复制语句全套改名：`CHANGE MASTER TO` → `CHANGE REPLICATION SOURCE TO`、`START/STOP SLAVE` → `START/STOP REPLICA`、`SHOW SLAVE STATUS` → `SHOW REPLICA STATUS`、`MASTER_HOST` 等 → `SOURCE_*`。
  - 变量移除：`expire_logs_days`（改 `binlog_expire_logs_seconds`）、`default_authentication_plugin`、`binlog_transaction_dependency_tracking`、`--ssl`/`have_ssl`、`--skip-host-cache` 等。
  - 工具移除：**`mysqlpump`**（用 `mysqldump` 或 MySQL Shell `util.dumpInstance()` 替代）、`mysql_upgrade`（升级改为服务器启动时自动执行）、`mysql_ssl_rsa_setup`。
- **认证默认值变化**：`mysql_native_password` 插件**默认禁用**——老应用/老驱动连不上时，要么升级驱动到支持 `caching_sha2_password`，要么临时 `--mysql-native-password=ON`。
- **InnoDB 默认值大改**（见[系列 03 第 5.7 节](/posts/mysql-03-tuning/)完整表），其中 `innodb_io_capacity` 从 200 直接跳到 10000。
- 新特性：Tagged GTID（`UUID:TAG:NUMBER`）、直方图自动更新（`AUTO UPDATE`）、`EXPLAIN FORMAT=JSON` v2、新权限（`FLUSH_PRIVILEGES` 等）、WebAuthn（企业版）。

**9.x 系列累积新特性（8.4 → 9.7 升级收益）：**

- **9.0（2024-07）：`VECTOR` 向量类型**——原生向量存储，最高 16383 维，面向 AI/ embeddings 场景：

```sql
CREATE TABLE docs (id INT PRIMARY KEY, embedding VECTOR(768));
INSERT INTO docs VALUES (1, STRING_TO_VECTOR('[0.12,0.83,...]'));
SELECT VECTOR_TO_STRING(embedding) FROM docs;
```

- **9.1（2024-10）：JavaScript 存储程序**（MLE 组件 `component_mle`）——用 JS 写存储函数/过程：

```sql
CREATE FUNCTION add_one(a INT) RETURNS INT LANGUAGE JAVASCRIPT AS $$
  return a + 1;
$$;
```

- **9.7（2026-04）：四段式精确版本** `MAJOR.MINOR.PATCH.UPDATE`——`SELECT VERSION_WITH_UPDATE()` 获取；`VERSION()` 仍返回三段式兼容。弃用 SCRAM-SHA-1（LDAP SASL），移除 `replica_parallel_type`、`group_replication_allow_local_lower_version_join`。

### 1.3 升级检查清单（9.7 落地前）

1. **配置清理**：my.cnf / `SET PERSIST` 中移除 8.4 已删除变量（`expire_logs_days`、`default_authentication_plugin` 等）与 9.7 新删除变量（`replica_parallel_type`）。
2. **强制修复**：8.0 升级线上，`FLOAT`/`DOUBLE` 列上的 `AUTO_INCREMENT` 必须先改掉，否则升级失败。
3. **权限自动迁移**：升级时 `RELOAD` → 自动加 `FLUSH_PRIVILEGES`；`BINLOG_ADMIN` → 加 `TRANSACTION_GTID_TAG`。
4. **升级历史**：`mysql_upgrade_history`（JSON）替代旧 `mysql_upgrade_info`。
5. 升级前备份 + `mysqlcheck --all-databases --check --check-upgrade`。

---

## 二、部署运维全链路

### 2.1 安装方式与选型

| 方式 | 适用 | 优劣 |
|------|------|------|
| **yum/dnf 官方仓库** | RHEL/OEL/ Rocky 等 | 版本新、升级方便；需先装 mysql-repo RPM |
| **APT 官方仓库** | Ubuntu/Debian | 同上 |
| **Generic Binary (tar.xz)** | 定路径、多实例、无 root 仓库权限 | 解压即用，运维脚本友好 |
| **Docker / K8s Operator** | 容器化 | 官方镜像 + MySQL Operator for K8s |
| 源码编译 | 特殊架构（如龙芯 loong64） | 无官方二进制时才走，耗时 |

**yum 安装（RHEL 系）：**

```bash
# 1. 装 repo（选 LTS 9.7 系）
dnf install https://dev.mysql.com/get/mysql97-community-release-el9-1.noarch.rpm
dnf config-manager --disable mysql-8.0-community
dnf config-manager --enable mysql-9.7-lts-community

# 2. 装服务端（最小集，避免无用组件）
dnf install mysql-community-server mysql-community-client

# 3. 初始化数据目录 + 启动
systemctl enable --now mysqld
```

**Generic Binary 安装：**

```bash
useradd -r -s /sbin/nologin mysql
mkdir -p /data/mysql/{data,binlog,redo,tmp,logs}
# 下载 mysql-9.7.x-linux-glibc2.28-x86_64.tar.xz 后：
tar -xf mysql-9.7.*-linux-glibc2.28-x86_64.tar.xz -C /usr/local/
ln -s /usr/local/mysql-9.7.* /usr/local/mysql

# 初始化（推荐 --initialize-insecure，密码后置设置，便于脚本化）
/usr/local/mysql/bin/mysqld --initialize-insecure \
  --basedir=/usr/local/mysql --datadir=/data/mysql/data --user=mysql
chown -R mysql:mysql /data/mysql
```

### 2.2 目录与磁盘规划（生产规范）

```
/data/mysql/
├── data/        # 数据目录：ibd、undo —— 放最大最稳的盘
├── binlog/      # binlog —— 与数据分盘最好（写放大，IO 密集）
├── redo/        # redo log（innodb_redo_log_dir，8.0.30+ 可独立）
├── tmp/         # tmpdir —— 大排序/临时表落盘处，空间要够
└── logs/        # error log、slow log
```

原则：**data 与 binlog 分盘**（恢复时可独立保留 binlog）；tmpdir 不要跟系统盘共用防打满根分区；全部目录属主 `mysql:mysql`，权限 750。

### 2.3 my.cnf 生产模板（9.7，专用服务器 16C/64G 为例）

```ini
[mysqld]
# ---- 基础 ----
user = mysql
basedir = /usr/local/mysql
datadir = /data/mysql/data
tmpdir  = /data/mysql/tmp
port = 3306
socket = /data/mysql/mysql.sock
pid-file = /data/mysql/mysqld.pid
log-error = /data/mysql/logs/error.log

# ---- 内存（最重要的一组）----
innodb_buffer_pool_size = 48G        # 专用机 70%~75%；共享机 40%~50%
# 8.4+ buffer_pool_instances 自动计算，一般不再手动设
innodb_log_buffer_size = 64M

# ---- 事务与落盘 ----
innodb_flush_log_at_trx_commit = 1   # 强一致=1；可容忍=2
sync_binlog = 1                      # 强一致=1；批量写场景=100 或 0
innodb_redo_log_capacity = 4G        # 覆盖 1 小时高峰写入量
innodb_flush_method = O_DIRECT       # 8.4 Linux 默认即 O_DIRECT
innodb_io_capacity = 4000            # 按盘给：SSD 2000-10000，NVMe 可上万
innodb_io_capacity_max = 8000

# ---- binlog / GTID ----
server_id = 101                      # 全网唯一
log_bin = /data/mysql/binlog/mysql-bin
binlog_format = ROW                  # 8.0+ 实际仅支持 ROW（STATEMENT 已弃用）
binlog_row_image = FULL              # MINIMAL 可减 binlog 量，但有恢复/复制风险
binlog_expire_logs_seconds = 604800  # 7 天（8.4 已无 expire_logs_days）
gtid_mode = ON
enforce_gtid_consistency = ON
log_replica_updates = ON

# ---- 连接 ----
max_connections = 1000               # 别盲目调大，每连接有内存开销
thread_cache_size = 64
max_allowed_packet = 64M
wait_timeout = 600                   # 配合应用连接池回收空闲连接
interactive_timeout = 600

# ---- 慢日志 ----
slow_query_log = ON
slow_query_log_file = /data/mysql/logs/slow.log
long_query_time = 1
log_queries_not_using_indexes = OFF  # 打开易刷爆日志，仅排障期临时开

# ---- 字符集与时区 ----
character-set-server = utf8mb4
collation-server = utf8mb4_0900_ai_ci
default-time-zone = '+08:00'

# ---- 安全 ----
local_infile = OFF
# 8.4 默认禁用 mysql_native_password；老驱动兼容问题优先升级驱动
```

### 2.4 systemd 单元（Generic Binary 场景）

```ini
# /etc/systemd/system/mysqld.service
[Unit]
Description=MySQL 9.7 Server
After=network.target

[Service]
Type=notify
User=mysql
Group=mysql
ExecStart=/usr/local/mysql/bin/mysqld --defaults-file=/etc/my.cnf
LimitNOFILE=65535
Restart=on-failure
# NUMA 亲和（多 NUMA 节点大内存机器建议）
# NUMAPolicy=interleave

[Install]
WantedBy=multi-user.target
```

#### 2.4.1 开机自启配置（全场景）

**裸机/VM（systemd）——三种安装方式的自启：**

```bash
# ① yum/apt 官方仓库安装：RPM 自带 mysqld.service，一条命令
systemctl enable --now mysqld          # enable=开机自启 + now=立即启动
systemctl is-enabled mysqld            # 验证：enabled 即自启已注册

# ② Generic Binary（2.4 的自定义单元）：
systemctl daemon-reload                # 新建/修改单元后必须先 reload
systemctl enable mysqld                # 注册自启（创建 /etc/systemd/system/multi-user.target.wants/ 软链）
systemctl start mysqld                 # 启动
systemctl is-enabled mysqld && systemctl is-active mysqld   # 两项都验

# ③ Docker 跑在宿主机（8.1 节）：自启由两层共同保证
#    --restart unless-stopped 守护容器崩溃/重启后的拉起
#    但 Docker 服务本身也要开机自启：
systemctl enable docker
#    unless-stopped vs always 的区别：
#    - unless-stopped：手动 docker stop 的容器，Docker 重启后【不会】被拉起（推荐）
#    - always：即使手动 stop，Docker daemon 重启后也会拉起（维护期会"诈尸"，易误踩）
#    compose 场景：
cat > compose.yaml <<'EOF'
services:
  mysql:
    image: mysql:9.7.1
    restart: unless-stopped            # 即开机自启（daemon 启动时拉起）
EOF
```

**验证自启（配置完必须重启机器验一遍，纸面 enabled 不等于真自启）：**

```bash
# 1. 注册状态
systemctl is-enabled mysqld            # enabled
systemctl list-unit-files | grep -E 'mysqld|docker'   # 查看自启单元清单

# 2. 真实重启验证（测试环境先做）
reboot
# 3. 起机后检查顺序：网络 → docker → mysqld → 端口
systemctl status mysqld --no-pager
ss -lntp | grep 3306                   # 端口已监听
mysql -uroot -p -e "SELECT 1"          # 可登录
# 4. 查看起机日志定位"没起来"的原因
journalctl -u mysqld -b --no-pager     # -b 本次启动以来的单元日志
```

**自启失效的常见原因（真机验证时排查）：**

| 现象 | 原因 | 处置 |
|------|------|------|
| is-enabled 显示 disabled | enable 时未 daemon-reload / 单元文件语法错 | `systemd-analyze verify /etc/systemd/system/mysqld.service` |
| enable 成功但起机未拉起 | 单元被 mask 或依赖单元失败 | `systemctl is-enabled`（masked）→ `unmask`；看 `journalctl -u network` |
| mysqld 起动后立即退出 | 数据目录权限/SELinux/AppArmor | `journalctl -u mysqld -b`；`restorecon -R /data/mysql`（SELinux） |
| 启动顺序竞态（NFS/网络存储挂载前启动） | After=network.target 不够 | 改 `After=remote-fs.target network-online.target` + `Wants=network-online.target` |
| Docker 容器没随开机起 | daemon 未 enable / restart=none | `systemctl is-enabled docker`；run 时补 `--restart unless-stopped`（存量用 `docker update --restart unless-stopped 容器名`） |
| 起机后端口通但服务假死 | 起机早期 cgroup 内存限制/OOM | journalctl 看是否 OOMKill；核对 8.1 内存对齐 |

**K8s 场景：没有"开机自启"概念**——Pod 自愈由控制器保证（StatefulSet/Deployment 拉起），节点重启后 Pod 回来由 kubelet 恢复；要保证的是 **PV 挂载可用**（StorageClass 的 WaitForFirstConsumer、节点上存储服务自身 enable）和 Operator 自身的 Deployment 副本。

**云厂商差异提醒：** 云主机重装/换盘后 systemd 单元还在但数据盘挂载点会变——把**数据盘挂载写进 /etc/fstab**（nofail 选项防起机卡住）再依赖 mysqld 自启，否则典型事故是「机器起来了、MySQL 起不来、数据盘没挂」：

```bash
# /etc/fstab 示例（nofail：盘不在也能起机，不会把系统卡在救援模式）
UUID=xxxx-xxxx  /data  xfs  defaults,nofail  0  2
```

### 2.5 初始化与安全加固 SOP

```bash
# 1. 初始化（空 root 密码，便于脚本接管）
mysqld --initialize-insecure --datadir=/data/mysql/data --user=mysql

# 2. 启动
systemctl start mysqld

# 3. 等价于 mysql_secure_installation 的脚本化加固
mysql -uroot <<'EOF'
ALTER USER 'root'@'localhost' IDENTIFIED WITH caching_sha2_password BY '强密码';
DELETE FROM mysql.user WHERE User='';
DROP DATABASE IF EXISTS test;
-- 按需：INSTALL COMPONENT 'file://component_validate_password';
EOF
```

**业务账号最小权限模板：**

```sql
-- 角色 + 最小权限，禁 % 通配（8.4 起授权中 %/_ 通配符已弃用）
CREATE ROLE 'app_rw', 'app_ro';
GRANT SELECT, INSERT, UPDATE, DELETE ON appdb.* TO 'app_rw';
GRANT SELECT ON appdb.* TO 'app_ro';
CREATE USER 'app'@'10.0.%.%' IDENTIFIED BY '强密码' REQUIRE SSL;
GRANT 'app_rw' TO 'app'@'10.0.%.%';
SET DEFAULT ROLE 'app_rw' TO 'app'@'10.0.%.%';
```
