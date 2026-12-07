---
title: "Ansible（01）：架构、安装与配置"
date: 2026-11-18T09:00:00+08:00
draft: false
description: "架构模型、安装、ansible.cfg 全量关键配置、目录结构、CLI 全家桶、EE/AAP 与连通性 SOP。"
tags: ["Ansible", "架构", "配置"]
series: "Ansible 知识体系"
---

> **本系列（Ansible 知识体系）**：[00 版本基线与知识地图](/posts/ansible-00-version-baseline/) · [01 架构、安装与配置](/posts/ansible-01-arch-install-config/) · [02 清单 Inventory](/posts/ansible-02-inventory/) · [03 Ad-Hoc 与高频模块速查](/posts/ansible-03-adhoc-modules/) · [04 Playbook 语法与关键字](/posts/ansible-04-playbook/) · [05 变量、Facts 与模板引擎](/posts/ansible-05-vars-facts-templating/) · [06 流程控制与错误处理](/posts/ansible-06-control-flow/) · [07 Roles、Collections 与 Vault](/posts/ansible-07-roles-collections-vault/) · [08 连接、提权、Windows 与性能调试](/posts/ansible-08-connection-become-debug/) · [09 版本演进、考点与易错点](/posts/ansible-09-versions-pitfalls/) · [10 自定义模块与插件开发](/posts/ansible-10-module-plugin-dev/) · [11 自测题库](/posts/ansible-11-exam-question-bank/)


---

## 1. 架构模型

### 1.1 核心概念（面试必背）

| 概念 | 是什么 | 关键点 |
|---|---|---|
| **Control Node（控制节点）** | 装 ansible 的机器，发起操作 | 只需 SSH 客户端 + Python；**不能是 Windows**（Windows 只能被管，不能当控制端） |
| **Managed Node（被控节点）** | 被管理的目标机 | **不需要装 agent**，只需要 SSH/WinRM 可达 + Python（`raw`/`script`/`win_*` 例外） |
| **Inventory（清单）** | 目标机及其分组、变量 | 静态 INI/YAML、动态插件、`add_host` 运行时构造 |
| **Module（模块）** | 实际干活的代码单元 | 推到远端临时目录执行，执行完删除；返回 JSON |
| **Plugin（插件）** | 扩展 Ansible 引擎行为 | 17 种类型，运行在**控制节点**（模块运行在被控端） |
| **Collection（集合）** | 模块+插件+角色+文档的打包分发单位 | FQCN：`namespace.collection.module` |
| **Playbook（剧本）** | YAML 编排的任务清单 | 声明式、幂等 |
| **Role（角色）** | playbook 的模块化封装 | 固定目录约定，自动加载 |

### 1.2 执行流程（一次任务背后发生了什么）

```text
控制节点                                    被控节点
  │
  ├─1. 解析 ansible.cfg（4 级查找）
  ├─2. 加载 inventory → 得到 hosts + 变量
  ├─3. 解析 playbook（static import 在此展开）
  ├─4. 按 strategy（linear/free）+ forks 并发调度
  ├─5. 每个 task：
  │    ├─ 模板渲染（Jinja2，2.19+ native 模式）
  │    ├─ 收集 facts（首个 task 前，若 gather_facts: true）
  │    ├─ 把模块代码 + 参数打包成 zip
  │    ├─ SSH 推送到 remote_tmp（默认 ~/.ansible/tmp）
  ├──────────────────────────────────────►  ├─6. 用 ansible_python_interpreter 执行
  │                                          ├─7. 模块做「当前状态 vs 期望状态」比对
  │                                          └─8. 输出 JSON 到 stdout
  ◄─────────────────────────────────────────┘
  ├─9. 解析返回值 → changed/failed/skipped
  ├─10. register 存变量、notify 触发 handler、callback 打印
  └─11. 清理远端临时文件
```

**推论（重要）**：
1. 模块执行是「**推送-执行-回收**」，所以**幂等性由模块自己实现**，不是引擎保证的
2. `command`/`shell` 模块无法感知状态 → **天然不幂等**，必须靠 `creates`/`removes`/`changed_when` 兜
3. 每次任务都要建 SSH 连接 → **ControlPersist + pipelining 是性能第一优先级优化**
4. 远端要有可写的 `remote_tmp` → 磁盘满/`/tmp` 挂 `noexec` 会报奇怪的 MODULE FAILURE

### 1.3 Push vs Pull

| 模式 | 工具 | 场景 |
|---|---|---|
| **Push（默认）** | `ansible` / `ansible-playbook` | 绝大多数场景；中心控制、可审计 |
| **Pull** | `ansible-pull` | 被控端定时从 git 拉 playbook 自己跑；无法反向连通（NAT 后）、大规模无中心 |
| **事件驱动** | `ansible-rulebook`（EDA） | 收 webhook/告警自动触发 playbook |

`ansible-pull` 关键点：`ansible-pull -U <git_url> <playbook.yml>`，需要在目标机上装 ansible，**不适合做集中审计**，考试基本不考，生产中少用。

---

## 2. 安装

### 2.1 `ansible` vs `ansible-core`（最容易搞混）

| 包 | 内容 | 什么时候用 |
|---|---|---|
| **`ansible-core`** | 引擎 + `ansible.builtin` 集合（约 60 个核心模块）+ 基础插件 | 想要轻量、只用到核心模块；容器化 EE 基础镜像 |
| **`ansible`**（社区包） | = `ansible-core` **+ 约 100 个社区 collections** | 日常运维首选，开箱即用（docker/k8s/网络设备/云都有） |
| **collections** | 单独安装，如 `kubernetes.core`、`community.general` | 按需装；EE 里通过 requirements.yml 打包 |

**版本命名史**（详见 [09 分册](/posts/ansible-09-versions-pitfalls/)）：2.9 及以前只有一个 `ansible` 包；2.10 起拆分为 `ansible-base`（后改名 `ansible-core`）+ `ansible`（社区包，从 2.10 开始用整数版本号 2.10→3→4→...→14）。所以「Ansible 14」和「ansible-core 2.21」是**同一个东西的两种说法**。

```bash
# 查自己装的是哪个
pip show ansible ansible-core | grep -E 'Name|Version'
ansible --version    # 输出会同时显示 core 版本和社区包版本
```

### 2.2 安装方式（按推荐度）

```bash
# ① venv / pipx（最推荐，隔离系统 Python，避免 dnf/apt 依赖冲突）
python3.13 -m venv ~/.venvs/ans && source ~/.venvs/ans/bin/activate
pip install -U pip && pip install ansible-core ansible-lint
pipx install ansible-core        # 或 pipx

# ② pip 直接装（简单但可能污染系统）
pip3 install ansible             # 社区包
pip3 install ansible-core==2.22.0   # 钉版本

# ③ RHEL/Rocky/Alma 系
dnf install -y ansible-core                 # 系统仓库版本通常滞后
dnf install -y ansible                      # EPEL / AAP 仓库
# RHEL 上正规渠道是订阅 AAP 仓库：
subscription-manager repos --enable ansible-2.x-for-rhel-9-x86_64-rpms

# ④ Debian/Ubuntu
apt update && apt install -y ansible        # Ubuntu 仓库版本较旧
add-apt-repository --yes ppa:ansible/ansible && apt install ansible   # 新版

# ⑤ macOS
brew install ansible        # 或 brew install ansible-core
# 注意：brew 的 ansible 会带一堆依赖，控制节点管 Linux 完全够用
```

**踩坑记录**：
- **控制节点 Python 门槛**：core 2.20+ 要 3.12+，core 2.22 要 3.13+。RHEL8/Rocky8 系统 Python 是 3.6 → 必须 `dnf install python3.12` 再 `python3.12 -m venv`
- **不要用 `sudo pip install`**：会破坏系统包管理器
- **`ansible` 和 `ansible-core` 同时 pip 装没问题**，但版本要匹配（core 2.22 ↔ ansible 15）
- **离线环境**：`pip download ansible-core -d ./wheels`，或 `ansible-galaxy collection download`，再拷进去装

### 2.3 `ansible --version` 输出解读

```bash
ansible [core 2.22.0]
  config file = /home/devops/ops/ansible.cfg          # ← 实际生效的配置文件
  configured module search path = ['/home/devops/.ansible/plugins/modules', ...]
  ansible python module location = /home/devops/.venvs/ans/lib/python3.13/site-packages/ansible
  ansible collection location = /home/devops/.ansible/collections:/usr/share/ansible/collections
  executable location = /home/devops/.venvs/ans/bin/ansible
  python version = 3.13.1 (...)                       # ← 控制节点 Python
  jinja version = 3.1.6
  libyaml = True                                      # ← True 才有性能，False 会慢 5-10 倍
```

**`libyaml = False` 是隐形性能杀手**：说明 PyYAML 没装 C 扩展。`pip install "pyyaml>=5.4,<7"` 或系统装 `libyaml-devel` 后重装 PyYAML。

### 2.4 被控端要求

| 被控端 | 要求 |
|---|---|
| Linux | SSH 可达 + Python（core 2.20+ 要 **3.9+**；2.16 及以前支持 2.7）。无 Python 时只能用 `raw`/`script` 模块先装 Python |
| Windows | WinRM/PSRP 可达 + PowerShell 5.1+（core 2.21+ 支持 PS7 LTS）；**不需要 Python** |
| 网络设备 | SSH(network_cli)/NETCONF/HTTPAPI 可达；**不需要 Python** |
| 容器 | `community.docker.docker_container` / `docker_api` / `podman` 连接插件；需要 docker socket 或 API 可达 |
| K8s Pod | `community.okd.kubectl` / `oc` 连接插件 |

**引导无 Python 的老机器**：
```yaml
- hosts: legacy
  gather_facts: false
  tasks:
    - name: 用 raw 装 python3（raw 不需要远端 Python）
      ansible.builtin.raw: dnf install -y python3
      changed_when: false
    - name: 之后就能正常收集 facts 了
      ansible.builtin.setup:
```

---

## 3. `ansible.cfg` 配置

### 3.1 查找顺序（**先找到先用，不合并**）

```text
1. $ANSIBLE_CONFIG              （环境变量指定的路径）
2. ./ansible.cfg                （当前工作目录）
3. ~/.ansible.cfg               （用户家目录）
4. /etc/ansible/ansible.cfg     （全局）
```

**坑**：`ansible-playbook /path/to/site.yml` 时，第 2 级找的是**你执行命令时的 cwd**，不是 playbook 所在目录。所以从别处调用会静默用到 `~/.ansible.cfg`。

**排查配置到底来自哪**：
```bash
ansible --version | head -2                # 显示 config file = ...
ansible-config dump --only-changed         # 只显示非默认值 + 每项来源
ansible-config dump --only-changed -t all  # 含插件配置
ansible-config view                        # 打印合并后的完整配置
ansible-config list                        # 所有可配置项 + 当前值 + 来源
ansible-config init --disabled             # 生成一份带全量注释的模板（学习用神器）
```

### 3.2 生产推荐模板（可直接抄）

```ini
# ==================== [defaults] ====================
[defaults]
# --- 清单与连接 ---
inventory              = ./inventory/hosts.yml
remote_user            = devops                # SSH 登录用户（不写则用当前系统用户）
private_key_file       = ~/.ssh/id_ed25519
host_key_checking      = False                 # 生产建议 True + 预置 known_hosts
timeout                = 30                    # SSH 连接超时（秒），默认 10
forks                  = 20                    # 并发数，默认 5！大规模必须调
remote_port            = 22

# --- 提权 ---
become                 = False                 # 全局默认不提权，按需在 play/task 开
become_method          = sudo
become_user            = root
become_ask_pass        = False                 # True 则每次问 sudo 密码
# become_flags         = -H -S -n              # 默认值；-n 表示非交互，需要密码时会失败

# --- Facts ---
gathering              = smart                 # implicit(每次收集)/explicit(不收集)/smart(带缓存)
fact_caching             = jsonfile              # jsonfile/redis/memcached
fact_caching_connection  = /tmp/ansible_fact_cache
fact_caching_timeout     = 3600                  # 秒，默认 86400
# gather_subset          = all                   # 可在 play 级细调
# inject_facts_as_vars   = True                  # ⚠️ 2.24 起默认 False，代码里请用 ansible_facts['x']

# --- 行为 ---
retry_files_enabled    = False                 # 失败后不生成 .retry（True 可配合 --limit @site.retry）
hash_behavior          = replace               # replace(默认,整替)/merge(字典深合并,慎用)
interpreter_python     = auto_silent           # auto/auto_silent/auto_legacy/绝对路径
error_on_undefined_vars = True                 # 未定义变量直接报错（默认就是 True）
force_valid_group_names = always               # 组名非法直接报错，避免静默失效
task_includes_static   = False                 # True 会让所有 include_* 变成静态
deprecation_warnings   = True                  # 升级前必须开
command_warnings       = False                 # 老版本警告 command 用法
allow_world_readable_tmpfiles = False          # True 可绕开 noexec/tmp 权限问题（有安全风险）
display_skipped_hosts  = True                  # False 可让输出干净很多
display_ok_hosts       = True
stdout_callback        = ansible.builtin.default
callbacks_enabled      = profile_tasks, timer  # 2.10+ 的名字；旧名 callback_whitelist
bin_ansible_callbacks  = False
log_path               = /var/log/ansible.log  # 需目录可写；⚠️ 可能记录敏感信息
# log_filter             =                       # 正则过滤日志中的敏感串
# display_args_to_stdout = True                 # 输出里带上任务参数（配合 no_log 用）

# --- 角色与集合 ---
roles_path             = ./roles:/etc/ansible/roles
collections_path       = ./collections:~/.ansible/collections:/usr/share/ansible/collections
# 旧名 collections_paths 等价

# --- Vault ---
# vault_password_file  = ~/.ansible/vault_pass.sh
# vault_identity       = dev@~/.ansible/vault_dev, prod@~/.ansible/vault_prod
# vault_encrypt_identity = prod
# default_vault_id     = dev

# --- Galaxy ---
# galaxy_server_list   = my_galaxy, galaxy
# galaxy_ignore_certs  = False
# galaxy_token_path    = ~/.ansible/galaxy_token

# --- 输出 ---
nocolor                = 0
# display_traceback 见环境变量 ANSIBLE_DISPLAY_TRACEBACK

# ==================== [inventory] ====================
[inventory]
enable_plugins = host_list, script, auto, yaml, ini, toml, constructed
# unparsed_is_failed = True          # 清单解析失败直接报错（推荐生产开）
# cache              = True
# cache_plugin       = jsonfile
# cache_timeout      = 3600

# ==================== [privilege_escalation] ====================
[privilege_escalation]
become       = False
become_method = sudo
become_user  = root
become_ask_pass = False

# ==================== [ssh_connection] ====================
[ssh_connection]
pipelining       = True                     # ⚠️ 需要 sudoers 里关掉 requiretty
ssh_args         = -o ControlMaster=auto -o ControlPersist=600s -o ServerAliveInterval=30 -o StrictHostKeyChecking=no
control_path     = /tmp/ansible-ssh-%%h-%%p-%%r     # %% 是字面量转义
control_path_dir = ~/.ansible/cp
transfer_method  = smart                     # smart/scp/sftp/pscp/psftp
retries          = 3                         # SSH 传输失败重试
# scp_extra_args / sftp_extra_args / ssh_common_args

# ==================== [persistent_connection] （网络设备）====================
[persistent_connection]
connect_timeout   = 120      # 建立持久连接超时
command_timeout   = 30       # 单条命令超时
# control_path_dir = ~/.ansible/pc

# ==================== [winrm] / [selinux] / [colors] / [diff] ====================
[diff]
always  = False              # True = 等价于每次都加 --diff
context = 3

[colors]
verbose = blue
highlight = purple
ok = green
changed = yellow
fail = red
unreachable = bright red
```

### 3.3 高频配置项速查（按用途）

| 想干什么 | 配置项 | 默认值 | 备注 |
|---|---|---|---|
| 提高并发 | `forks` | 5 | 大集群调 20~100，受控制节点内存/CPU 限制 |
| 免每次收集 facts | `gathering = smart` + `fact_caching` | implicit | smart 必须配 cache 才有效果 |
| 关掉 host key 检查 | `host_key_checking` | True | 批量装机必关，或预置 known_hosts |
| 加速 SSH | `pipelining = True` | False | 需 sudoers `Defaults !requiretty` |
| 复用连接 | `ssh_args` 里的 `ControlMaster/ControlPersist` | auto/60s | 60s 太短，建议 600s |
| 默认登录用户 | `remote_user` | 当前用户 | |
| 默认提权 | `become` | False | |
| 默认清单 | `inventory` | /etc/ansible/hosts | 支持目录（多文件自动合并） |
| 角色搜索路径 | `roles_path` | ~/.ansible/roles:/usr/share/ansible/roles | 冒号分隔 |
| 失败后生成 retry | `retry_files_enabled` | True | 建议关 |
| 显示任务耗时 | `callbacks_enabled = profile_tasks` | 空 | 排性能必开 |
| 输出 YAML 化 | `stdout_callback = ansible.builtin.yaml` | default | 可读性好 |
| 写日志 | `log_path` | 无 | 注意敏感信息 |
| 未定义变量报错 | `error_on_undefined_vars` | True | |
| 字典合并策略 | `hash_behavior` | replace | merge 是全局的，影响面大，**官方不推荐** |
| Python 解释器 | `interpreter_python` | auto_silent | auto 会警告；老机器写绝对路径 |
| 弃用警告 | `deprecation_warnings` | True | 升级前必看 |

### 3.4 环境变量（优先级高于 cfg）

| 环境变量 | 等价配置 |
|---|---|
| `ANSIBLE_CONFIG` | 指定 cfg 路径 |
| `ANSIBLE_INVENTORY` | inventory |
| `ANSIBLE_REMOTE_USER` | remote_user |
| `ANSIBLE_PRIVATE_KEY_FILE` | private_key_file |
| `ANSIBLE_HOST_KEY_CHECKING` | host_key_checking |
| `ANSIBLE_FORKS` | forks |
| `ANSIBLE_BECOME` / `ANSIBLE_BECOME_USER` / `ANSIBLE_BECOME_METHOD` | become* |
| `ANSIBLE_VAULT_PASSWORD_FILE` / `ANSIBLE_VAULT_IDENTITY_LIST` | vault_* |
| `ANSIBLE_ROLES_PATH` / `ANSIBLE_COLLECTIONS_PATH` | roles_path / collections_path |
| `ANSIBLE_STDOUT_CALLBACK` | stdout_callback |
| `ANSIBLE_LOG_PATH` | log_path |
| `ANSIBLE_HASH_BEHAVIOG`❌ → `ANSIBLE_HASH_BEHAVIOR` | hash_behavior |
| `ANSIBLE_SSH_ARGS` / `ANSIBLE_SSH_PIPELINING` | ssh_connection 段 |
| `ANSIBLE_PYTHON_INTERPRETER` | interpreter_python |
| `ANSIBLE_GATHERING` | gathering |
| `ANSIBLE_FACT_CACHING` / `ANSIBLE_FACT_CACHE_TIMEOUT` | fact_caching* |
| `ANSIBLE_DISPLAY_TRACEBACK` | 2.19+：`always`/`never`/`error`/`warning`/`deprecated`（逗号可组合） |
| `ANSIBLE_ALLOW_BROKEN_CONDITIONALS` | 2.19+：把「非布尔条件」报错降级为警告（过渡用） |
| `_ANSIBLE_TEMPLAR_UNTRUSTED_TEMPLATE_BEHAVIOR` | 2.19+：`ignore`(默认)/`warning`/`error` |
| `ANSIBLE_DEBUG` | =1 打印大量引擎调试信息 |
| `ANSIBLE_LOCAL_TEMP` | local_tmp |

> **优先级**：命令行参数 > 环境变量 > playbook 关键字（部分）> ansible.cfg > 内置默认值。**变量级**的（如 `ansible_ssh_common_args`）优先级见 [05 分册的 22 级优先级表](/posts/ansible-05-vars-facts-templating/)。

---

## 4. 项目目录结构（生产推荐）

```text
ops/
├── ansible.cfg
├── requirements.yml              # collections + roles 依赖清单（版本钉死）
├── inventory/
│   ├── prod/
│   │   ├── hosts.yml
│   │   ├── group_vars/
│   │   │   ├── all.yml
│   │   │   ├── all/              # 目录形式：可拆多文件，支持 vault.yml
│   │   │   │   ├── ntp.yml
│   │   │   │   └── vault.yml     # ← 加密文件，与明文同名变量分离
│   │   │   └── web.yml
│   │   └── host_vars/
│   │       └── node1.yml
│   ├── stage/
│   └── dev/
├── playbooks/
│   ├── site.yml                  # 总入口，import_playbook 各子剧本
│   ├── bootstrap.yml             # 装机初始化
│   ├── nginx.yml
│   └── k8s-node.yml
├── roles/
│   └── nginx/
│       ├── defaults/main.yml
│       ├── vars/main.yml
│       ├── tasks/main.yml
│       ├── handlers/main.yml
│       ├── templates/nginx.conf.j2
│       ├── files/
│       └── meta/main.yml
├── collections/                  # galaxy install -p ./collections 的产物（可 gitignore）
├── group_vars/                   # ⚠️ 注意：playbook 同级也有一份，优先级高于 inventory 的
├── filter_plugins/               # 自定义 Jinja2 filter
├── library/                      # 自定义模块
├── module_utils/
├── lookup_plugins/
├── vars/
├── tests/                        # molecule / ansible-test
└── .ansible-lint
```

**两条关键规则（考试常考、生产常错）**：
1. **`group_vars`/`host_vars` 有两个位置**：inventory 目录下 和 playbook 同级目录下。**playbook 同级的优先级更高**（见 22 级优先级表第 4-10 级）
2. **目录形式**支持拆分和 `vault.yml`：`group_vars/all/` 目录下所有 `.yml`/`.yaml`/`.json` 都会被加载，且**按文件名字母序**，后加载的覆盖先加载的

---

## 5. CLI 全家桶

| 命令 | 用途 | 高频用法 |
|---|---|---|
| `ansible` | ad-hoc 单任务 | `ansible web -m ping -l node1` |
| `ansible-playbook` | 跑 playbook | `ansible-playbook site.yml -e env=prod --check --diff` |
| `ansible-galaxy` | 装/发布 role 和 collection | `ansible-galaxy collection install -r requirements.yml` |
| `ansible-vault` | 加密敏感数据 | `ansible-vault edit group_vars/all/vault.yml` |
| `ansible-config` | 查配置 | `ansible-config dump --only-changed` |
| `ansible-doc` | 离线文档 | `ansible-doc -s ansible.builtin.file` |
| `ansible-inventory` | 查清单解析结果 | `ansible-inventory --graph --vars` |
| `ansible-console` | 交互式 REPL | `ansible-console web -b`，然后 `copy src=x dest=/tmp` |
| `ansible-pull` | 拉模式 | `ansible-pull -U git@... site.yml` |
| `ansible-test` | collection 开发测试 | `ansible-test sanity/unit/integration` |
| `ansible-lint` | 静态检查（独立包） | `ansible-lint -v playbooks/` |
| `ansible-builder` | 构建执行环境镜像（独立包） | `ansible-builder build -f execution-environment.yml` |
| `ansible-navigator` | TUI 运行/浏览（独立包） | `ansible-navigator run site.yml --eei quay.io/ansible/creator-ee` |
| `ansible-rulebook` | EDA 事件驱动（独立包） | `ansible-rulebook -r rulebook.yml` |

**ansible-console 实用技巧**（交互式排障利器）：
```bash
ansible-console web -b --become-user root
# 进入后可用：
#   list                        列出目标
#   cd node1                    切换目标
#   forks 20                    改并发
#   become yes                  开提权
#   shell hostname              执行模块
#   verbosity 3                 改日志级别
#   exit
```

---

## 6. 执行环境 EE / AAP / AWX / EDA（现代工作流概览）

| 名称 | 是什么 | 关键文件/命令 |
|---|---|---|
| **EE（Execution Environment）** | 打包了 core + collections + Python 依赖的**容器镜像**，解决「我机器上能跑」问题 | `execution-environment.yml` → `ansible-builder build`；基础镜像 `quay.io/ansible/ansible-core-rhel9`、`quay.io/ansible/creator-ee` |
| **ansible-builder** | 构建 EE 镜像的工具 | `ansible-builder introspect`（扫描依赖）、`build`、`create` |
| **ansible-navigator** | 终端 TUI，可在 EE 里跑 playbook、浏览 inventory/文档/日志 | `ansible-navigator run/exec/inventory/doc/replay`；artifacts JSON 落盘 |
| **AWX** | Ansible Tower 的开源上游（社区版，滚动发布，**不保证稳定**） | K8s 部署（AWX Operator） |
| **AAP（Ansible Automation Platform）** | Red Hat 商业版 = Controller（原 Tower）+ Automation Hub（私有 Galaxy）+ EDA Controller + Execution Environments + Lightspeed | 订阅制 |
| **EDA（Event-Driven Ansible）** | 规则引擎：事件源 → 条件 → 动作（跑 playbook/发通知） | `ansible-rulebook`，规则文件用 YAML |
| **Automation Hub** | 私有 Galaxy 服务器，托管内部 collections | `galaxy_server_list` 配置 |

**execution-environment.yml 骨架**：
```yaml
version: 3
images:
  base_image:
    name: quay.io/ansible/ansible-core-rhel9:latest
dependencies:
  galaxy: requirements.yml          # collections
  python: requirements.txt          # pip 依赖
  system: bindep.txt                # RPM/DEB 依赖
options:
  package_manager_path: /usr/bin/microdnf
```

**EE 的实际价值**（面试可答）：
1. 环境一致性 —— 开发/CI/生产用同一镜像
2. 依赖隔离 —— 不同项目的 collection 版本冲突消失
3. 离线交付 —— 镜像可推私有 registry
4. 安全 —— 控制节点不需要装一堆 pip 包

---

## 7. 新项目连通性 SOP（照着走，一步不落）

```bash
# ① 确认控制节点自身
ansible --version                     # config file 指向对的文件吗？libyaml=True 吗？
python3 -V                            # 满足 core 版本要求吗？

# ② 裸 SSH 先通（Ansible 只是 SSH 包装，SSH 不通一定失败）
ssh -o StrictHostKeyChecking=no -i ~/.ssh/id_ed25519 devops@10.0.0.11 'echo ok && python3 -V'
# 失败 → 先修网络/密钥/防火墙/sshd 配置，别急着怀疑 Ansible

# ③ 清单解析对不对
ansible-inventory --graph --vars
ansible-inventory --host node1        # 看单台的全部变量

# ④ 无 Python 依赖的探活
ansible all -m raw -a 'hostname' -vv

# ⑤ 正式探活
ansible all -m ping -vv
# ping 模块返回 {"ping": "pong"}，它验证的是 SSH + Python 都可用，不是 ICMP

# ⑥ facts 能收到吗
ansible all -m setup -a 'gather_subset=!all,min' | head -40

# ⑦ 提权能用吗
ansible all -m command -a 'whoami' -b            # 应返回 root
ansible all -m command -a 'whoami' -b -K         # 需要密码时

# ⑧ playbook 语法与预演
ansible-playbook site.yml --syntax-check
ansible-playbook site.yml --list-hosts --list-tasks
ansible-playbook site.yml --check --diff -v
```

### 7.1 连通性故障对照表

| 报错 | 根因 | 解法 |
|---|---|---|
| `Failed to connect to the host via ssh: Connection timed out` | 网络/防火墙/sshd 端口 | `nc -vz host 22`；改 `ansible_port` |
| `Permission denied (publickey,password)` | 密钥/用户错 | 检查 `ansible_user`、`private_key_file`、`ssh-copy-id` |
| `Host key verification failed` | known_hosts 不匹配 | `host_key_checking=False` 或 `ssh-keygen -R host` |
| `NoHostMatching: please disable host key checking` | 同上变体 | 同上 |
| `/usr/bin/python: No such file or directory` | 被控端 Python 路径不对 | 设 `ansible_python_interpreter=/usr/bin/python3` |
| `module = ping ... "msg": "MODULE FAILURE"` | 被控端无 Python 或版本过低 | `raw` 装 Python；或降 core 版本 |
| `sudo: a password is required` | become 需要密码 | `-K` 或 `ansible_become_password`（存 vault） |
| `sudo: sorry, you must have a tty to run sudo` | sudoers 有 `requiretty` | `Defaults:user !requiretty`，或关 pipelining |
| `Timeout (12s) waiting for privilege escalation prompt` | become 交互超时 | 2.19+ 报 **UNREACHABLE**；配 NOPASSWD 或 `ignore_unreachable` |
| `ansible-connection: command not found` | 网络设备持久连接异常 | 删 `~/.ansible/pc/` 重试 |
| 任务随机失败、重跑就好 | ControlPersist socket 损坏 / 并发过高 | 降 `forks`、清 `~/.ansible/cp/`、调 `retries` |
| `Could not find or access 'x.yml'` | 相对路径基于 playbook 目录，不是 cwd | 用 `{{ playbook_dir }}` 或 `{{ role_path }}` |

---

## 8. 安全基线（生产必做）

```bash
# ① known_hosts 预置（比 host_key_checking=False 安全）
ansible all -m ansible.builtin.known_hosts \
  -a "path=/home/devops/.ssh/known_hosts name={{ ansible_host }} key='{{ lookup('pipe','ssh-keyscan -t ed25519 ' ~ ansible_host) }}'"

# ② SSH 用专用低权账号 + 密钥，密钥权限 600
chmod 600 ~/.ssh/id_ed25519

# ③ sudoers 最小化（只放开需要的命令）
# /etc/sudoers.d/ansible
devops ALL=(ALL) NOPASSWD: /usr/bin/systemctl, /usr/bin/dnf, /usr/sbin/firewall-cmd
Defaults:devops !requiretty

# ④ 敏感信息全走 vault，log_path 配 log_filter 防泄漏
# ⑤ 仓库里不提交真实清单 IP/密码；用 .gitignore 排除 inventory/prod/group_vars/*/vault.yml 的明文备份
# ⑥ 审计：CI 里跑 ansible-lint + --check，生产用 AAP/Controller 统一执行留痕
```

**2.22 新变化**：`no_log` 参数不再显示 `VALUE_SPECIFIED_IN_NO_LOG_PARAMETER` 占位符，真实值留在结果里但**在所有输出边界统一替换成 `$REDACTED$`**（详见 [07 分册](/posts/ansible-07-roles-collections-vault/)）。
