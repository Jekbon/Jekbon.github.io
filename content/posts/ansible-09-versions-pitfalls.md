---
title: "Ansible（09）：版本演进、考点与易错点"
date: 2026-11-26T09:00:00+08:00
draft: false
description: "版本命名史、2.19 到 2.22 变更总表、弃用移除时间线、升级 SOP、EX294 考点清单、易错点 60 条、实战片段库与面试 Q&A。"
tags: ["Ansible", "升级", "EX294"]
series: "Ansible 知识体系"
---

> **本系列（Ansible 知识体系）**：[00 版本基线与知识地图](/posts/ansible-00-version-baseline/) · [01 架构、安装与配置](/posts/ansible-01-arch-install-config/) · [02 清单 Inventory](/posts/ansible-02-inventory/) · [03 Ad-Hoc 与高频模块速查](/posts/ansible-03-adhoc-modules/) · [04 Playbook 语法与关键字](/posts/ansible-04-playbook/) · [05 变量、Facts 与模板引擎](/posts/ansible-05-vars-facts-templating/) · [06 流程控制与错误处理](/posts/ansible-06-control-flow/) · [07 Roles、Collections 与 Vault](/posts/ansible-07-roles-collections-vault/) · [08 连接、提权、Windows 与性能调试](/posts/ansible-08-connection-become-debug/) · [09 版本演进、考点与易错点](/posts/ansible-09-versions-pitfalls/) · [10 自定义模块与插件开发](/posts/ansible-10-module-plugin-dev/) · [11 自测题库](/posts/ansible-11-exam-question-bank/)


---

## 1. 版本命名史（**最容易搞混的地方**）

```text
2019-10  ansible 2.9          ← 最后一个「单体 ansible」版本
2020-08  ansible 2.10         ← 拆分！ansible-base（引擎）+ collections
2021     ansible-base 改名 ansible-core
         ansible 3.0 = core 2.10 + collections
2021-04  ansible 4    = core 2.11
2022-01  ansible 5    = core 2.12
2022-05  ansible 6    = core 2.13
2022-11  ansible 7    = core 2.14
2023-05  ansible 8    = core 2.15
2023-11  ansible 9    = core 2.16   ← 最后一个支持被控端 Python 2.7
2024-06  ansible 10   = core 2.17
2024-11  ansible 11   = core 2.18
2025-07  ansible 12   = core 2.19   ← ⭐ 模板引擎重写（Data Tagging + native Jinja2）
2025-11  ansible 13   = core 2.20   ← ⭐ 控制节点 Python 3.12+
2026-05  ansible 14   = core 2.21   ← 当前社区包
2026-11  ansible 15   = core 2.22   ← 开发中 / 刚发布；⭐ Secret Masking
```

**为什么这么改**：core 引擎和几千个模块捆绑发布导致「改一个小模块也要等半年」，拆分后 collection 可以**独立发版**，core 只管引擎和 `ansible.builtin`。

**换算口诀**：`Ansible N = ansible-core 2.(N+7)`（N≥4，如 ansible 13 = core 2.20）；N≥8 后规律略有偏移，**以官方矩阵为准**。

---

## 2. 2.19 → 2.22 变更总表（**升级必读**）

### 2.1 core 2.19 / Ansible 12（2025-07）——模板引擎重写

| 变更 | 影响 | 修法 |
|---|---|---|
| **Jinja2 native 模式强制启用**，`jinja2_native` 配置**弃用无效** | 模板结果保留原始类型，不再自动转字符串 | 见 05 分册 8.2 |
| **Data Tagging** | 变量携带来源标记；报错带文件路径+行号+列 | 好处，无需改代码 |
| **信任模型反转** | 只有「可信来源」的字符串才被模板化；不可信字符串原样透传 | 插件作者用 `trust_as_template` |
| **移除多趟模板化** | `that: "1 + {{ v }} == 2"` 不再工作 | 改成 `that: "1 + v == 2"` |
| **条件必须返回布尔** | 非布尔条件**直接报错** | 加 `| bool` 或改比较式；过渡用 `allow_broken_conditionals` |
| **omit 不再泄漏** | loop item 模板化时 omit 值被丢弃 | 任务侧用 `| default(omit)` |
| **`set_fact` 不自动转布尔** | `"yes"` 保持字符串 | 写 `true` 或 `| bool` |
| **`bool` filter 收紧** | 无法识别的输入给弃用警告 | **2.23 起变报错** |
| **`range()` 不能直接返回** | 报 "Type 'range' is unsupported" | `| list` |
| **`None` 不再变空串** | 输出字面 `None` | `| default('', true)` |
| **become 超时 → UNREACHABLE** | `ignore_errors` 不再兜住 | 改 `ignore_unreachable: true` |
| **Lazy templating** | 复杂嵌套模板**指数级提速** | 好消息 |
| 环境变量 | `_ANSIBLE_TEMPLAR_UNTRUSTED_TEMPLATE_BEHAVIOR`（ignore/warning/error）、`ANSIBLE_DISPLAY_TRACEBACK` | |

### 2.2 core 2.20 / Ansible 13（2025-11）

| 变更 | 说明 |
|---|---|
| **控制节点 Python 3.12+** | 3.11 不再支持 |
| **被控节点 Python 3.9+** | 3.8 不再支持 |
| **移除 `DEFAULT_TRANSPORT = smart`** | 必须显式写 `ssh` 或 `paramiko` |
| **移除 `vault`/`unvault` filter 的 `vaultid` 参数** | |
| **`ansible-galaxy` 移除 Galaxy v2 API** | collection 必须用 v3 |
| **`dnf`/`dnf5` 移除 `install_repoquery`** | |
| **`yum_repository` 移除 `keepcache`** | |
| **`paramiko` 移除 `PARAMIKO_HOST_KEY_AUTO_ADD`/`LOOK_FOR_KEYS`** | |
| **`encrypt` module_utils 移除 `passlib_or_crypt`** | |
| **vars plugin 不再回退 `get_host_vars`/`get_group_vars`** | 必须继承 `BaseVarsPlugin` |
| **`failed_when` 抑制的异常改名** | `exception` → `failed_when_suppressed_exception` |
| **`DataLoader.get_basedir` 返回绝对路径** | |
| **arg spec 校验**：`str` 类型把 `None` 当空串 | |
| **`include_vars`** 的 `extensions`/`ignore_files` **必须是 list** | 传字符串已弃用 |
| **`replace` 模块改为文本模式（unicode）** | 不再字节级 → 二进制文件不适用 |
| **新特性：Play argument specs（tech preview）** | play 级参数校验 |
| **新特性：第三方 fact 注入插件** | 可写自定义 fact 来源插件 |
| **新特性：Register Projections** | 只注册任务结果的部分字段 |
| **弃用：`INJECT_FACTS_AS_VARS`** | 当前默认 True，**2.24 起默认 False** → 现在就用 `ansible_facts['x']` |
| **弃用：`vars` 内部变量缓存** | 2.24 移除，改用 `vars`/`varnames` lookup |

### 2.3 core 2.21 / Ansible 14（2026-05）

| 变更 | 说明 |
|---|---|
| **加密后端换成 libcrypt/libxcrypt**（passlib 弃用） | `utils.encrypt` 依赖变化 |
| **`password_hash` filter 输出不再与 passlib 完全一致** | ⚠️ 同样的输入产出**不同的哈希字符串**（但哈希本身兼容、可验证通过）→ **不要拿哈希字符串做幂等比对** |
| **弃用：从非零 `rc` 推断失败** | 模块必须显式设 `failed: true`；2.22 开始给运行时警告，**2.24 移除** |
| 控制节点 Python 3.12–3.14 | |

> ⚠️ **`password_hash` 这条是隐形炸弹**：如果你的 playbook 里用 `password_hash` 生成哈希再和 `/etc/shadow` 里的比对来判断是否需要改密码，2.21 后会**永远判定为不一致** → 每次运行都改密码。改用 `update_password: on_create` 或让 `user` 模块自己判断。

### 2.4 core 2.22 / Ansible 15（2026-11）

| 变更 | 说明 |
|---|---|
| **⭐ Secret Masking（新机制）** | 注册已知密钥值，在所有输出边界统一替换为 `$REDACTED$` |
| 新增 Jinja filter | `register_secret`、`mask_secrets` |
| 新增 API | `ansible.module_utils.secrets`（Python）、`Ansible.Secrets`（C#/PS） |
| 插件配置项可声明 `secret: true` | 自动注册为密钥 |
| CLI 密码自动注册 | `--ask-pass`/`--ask-become-pass`/`--ask-vault-pass` 输入的值 |
| `vars_prompt` private 输入自动注册 | |
| **`no_log` 不再产生 `VALUE_SPECIFIED_IN_NO_LOG_PARAMETER`** | 真实值留在结果里，输出时遮蔽 |
| **`debug` 模块无法显示已注册密钥** | 任何 verbosity 都不行 |
| **Callback 收到已遮蔽的数据** | 数字密钥变字符串 `$REDACTED$` |
| 模块日志占位符统一为 `$REDACTED$` | 替代 `NOT_LOGGING_PARAMETER`/`NOT_LOGGING_PASSWORD` |
| `AnsibleModule.run_command()` 不再改写密码参数为 `********` | |
| `uri` 模块不再从响应键剥离 `no_log` 值 | |
| `heuristic_log_sanitize()` 启发式不再应用 | **2.25 移除** |
| ⚠️ **网络 `persistent_log_messages` 不受遮蔽保护** | `ansible-connection` 进程拿不到控制器密钥表 → **可能明文记录敏感数据** |
| 控制节点 Python 3.13–3.15 | |

### 2.5 弃用与移除时间线（**排雷清单**）

| 项目 | 状态 | 处置 |
|---|---|---|
| `INJECT_FACTS_AS_VARS` = True | 2.20 弃用 | **2.24 默认变 False** → 现在就改用 `ansible_facts['x']` |
| `vars` 内部变量缓存 | 2.20 弃用 | **2.24 移除** → 用 `vars`/`varnames` lookup |
| 从非零 `rc` 推断失败 | 2.21 弃用，2.22 警告 | **2.24 移除** → 模块显式设 `failed` |
| `bool` filter 无法识别的输入 | 2.19 弃用 | **2.23 变报错** |
| `heuristic_log_sanitize()` | 2.22 弃用 | **2.25 移除** |
| `remove_values()` / `sanitize_keys()` | 2.22 弃用 | **2.25 移除** |
| `run_cmd()` 的 `live` 参数 | 2.22 弃用 | **2.25 移除** |
| `include_vars` 的 `ignore_files` 传字符串 | 2.20 弃用 | 必须传 list |
| `jinja2_native` 配置项 | 2.19 弃用且无效 | 删掉 |
| `transport = smart` | **2.20 已移除** | 改 `ssh` |
| Galaxy v2 API | **2.20 已移除** | 用 v3 |
| `install_repoquery`（dnf） | **2.20 已移除** | |
| `keepcache`（yum_repository） | **2.20 已移除** | |
| `vaultid`（vault filter） | **2.20 已移除** | |
| `passlib_or_crypt` | **2.20 已移除** | |
| `PARAMIKO_HOST_KEY_AUTO_ADD`/`LOOK_FOR_KEYS` | **2.20 已移除** | |
| `include:`（老写法） | 2.16 已移除 | 用 `include_tasks`/`import_tasks` |
| 被控端 Python 2.7 | **2.17 起移除**（2.16 是最后支持的） | |

### 2.6 升级 SOP（照做，别跳步）

```bash
# ① 冻结当前版本，记录
ansible --version > /tmp/before.txt
pip freeze | grep -i ansible >> /tmp/before.txt
ansible-galaxy collection list > /tmp/collections-before.txt

# ② 在隔离环境装新版本（venv，别动生产）
python3.13 -m venv /tmp/ans-new && source /tmp/ans-new/bin/activate
pip install ansible-core==2.22.0
ansible-galaxy collection install -r requirements.yml -p ./collections

# ③ 打开全部警告与 traceback
export ANSIBLE_DISPLAY_TRACEBACK=deprecated,warning,error
export ANSIBLE_ALLOW_BROKEN_CONDITIONALS=True    # 过渡期：把非布尔条件降级为警告

# ④ 静态检查
ansible-playbook playbooks/site.yml --syntax-check
ansible-lint -v playbooks/ roles/

# ⑤ 在【测试环境】跑 check，收集所有 deprecation
ansible-playbook playbooks/site.yml -i inventory/test --check --diff -v 2>&1 \
  | tee /tmp/upgrade-check.log
grep -iE 'deprecat|warning|no longer|will be removed' /tmp/upgrade-check.log | sort -u

# ⑥ grep 危险模式（见 05 分册 8.4）
grep -rn 'when: *{{' playbooks/ roles/
grep -rn '{{ *range(' playbooks/ roles/
grep -rn 'ansible_os_family\|ansible_distribution\|ansible_default_ipv4' playbooks/ roles/   # 改用 ansible_facts[...]
grep -rn 'password_hash' roles/                                                             # 2.21 哈希串变化
grep -rn 'install_repoquery\|keepcache\|vaultid\|transport *= *smart' .

# ⑦ 真跑测试环境，逐条修
# ⑧ 幂等性回归：跑两次，第二次零 changed
# ⑨ 灰度到生产（--limit 到 1 台 → 一批 → 全量）
# ⑩ 更新 requirements.yml 钉版本，提交 git
```

**读 porting guide 的顺序**：`porting_guide_core_2.19` → `2.20` → `2.21` → `2.22`（**跨版本升级要读中间每一版**，不能只看目标版本）。

---

## 3. EX294 考点（**2026 现行考纲**）

> 来源：Red Hat 官方 EX294 页面（考试已改名为 **Red Hat Certified Advanced System Administrator in Ansible**）。以下为官方列出的考察领域。

### 3.1 考试形式

| 项 | 内容 |
|---|---|
| 类型 | **完全实操**（performance-based），无选择题 |
| 时长 | 官方页面未标注具体分钟数（业界普遍为 4 小时，**以报名页当期为准**） |
| 环境 | 真实多主机 RHEL 实验环境 |
| 网络 | **无外网**；但**产品自带文档可查**（`ansible-doc`、`ansible-navigator doc`、`/usr/share/doc/`） |
| 关键要求 | **所有配置必须在重启后依然生效，无需人工干预** ← 很多人栽在这里 |
| 前置 | RHCSA 水平（RH124/RH134 或 RH199）；建议先学 AU294 |

### 3.2 官方考察领域（逐条拆解）

| 领域 | 具体要会什么 | 对应本套文档 |
|---|---|---|
| **RHCSA 级任务** | 常用工具、运行中系统、本地存储、文件系统、部署、用户组、安全、shell 脚本分析 | 需 RHCSA 基础 |
| **Ansible 核心组件** | inventory、module、variable、fact、loop、conditional、play、**failure handling**、playbook、config file、role，以及**用自带文档查模块** | 01-06 全部 |
| **配置 Ansible** | 创建/修改 `ansible.cfg`、**编辑 `ansible-navigator.yml`**、构建静态 inventory 和主机组 | 01 §3、02 |
| **配置被控节点** | 分发 SSH 密钥、配置特权提升、部署文件 | 08 §2-3 |
| **运行 playbook** | 通过 **`ansible-navigator`** 和 `ansible-playbook` 两种方式；在 Content Collections 中发现模块；用 navigator 创建 inventory | 01 §6、08 §7 |
| **基础 Git 操作** | clone 仓库、添加文件 | ⭐ 新增，老题库没有 |
| **VS Code 使用** | 创建 playbook、推送到 Git、配置 ansible-navigator、**在 Ansible dev container 里运行 playbook** | ⭐ 新增，老题库没有 |
| **创建 play 与 playbook** | 常用模块、**register 命令结果到变量**、条件、**错误处理**、把系统配置到目标状态 | 04、06 |
| **Roles 与 Content Collections** | 创建 role、安装 role、**安装并在 playbook 中使用 Content Collections** | 07 §1-3 |
| **用模块自动化 RHCSA 任务** | 包/仓库、服务、防火墙、文件系统、存储、文件内容、归档、计划任务、安全、用户组 | 03 §4 |
| **内容管理** | **Jinja2 模板**做定制化配置文件、**Ansible Vault** 保护敏感数据 | 05 §6-7、07 §4 |

### 3.3 ⭐ 新版考试的三个「新东西」（老资料完全没有）

```bash
# ① ansible-navigator（TUI，考试要求会用）
dnf install -y ansible-navigator
ansible-navigator                              # 进 TUI
ansible-navigator run site.yml --pae false     # pae = playbook artifact enable
ansible-navigator exec site.yml                # 交互
ansible-navigator inventory -i hosts.yml       # 浏览清单
ansible-navigator doc ansible.builtin.copy --mode stdout
ansible-navigator collections                  # 浏览已装 collections
ansible-navigator replay artifact.json         # 回放
ansible-navigator builder                      # 构建 EE

# ansible-navigator.yml（考试要求会编辑）
---
ansible-navigator:
  ansible:
    config:
      path: ./ansible.cfg
    cmdline: "--limit web"
    inventory:
      entries: [./inventory/hosts.yml]
    playbook:
      path: ./playbooks/site.yml
  execution-environment:
    image: quay.io/ansible/creator-ee:latest
    enabled: true
    environmentVariables:
      set: {ANSIBLE_FORKS: "20"}
    volumeMounts:
      - {src: ./logs, dest: /logs}
  logging:
    level: warning
    file: ./navigator.log
  mode: stdout                                  # stdout(像 ansible-playbook) / interactive(TUI)
  playbook-artifact:
    enable: true
    save-as: "{playbook_dir}/{playbook_name}-artifact-{time_stamp}.json"
```

```bash
# ② Git 基本操作
git clone https://github.com/org/repo.git
cd repo
git config --global user.name "You"
git config --global user.email you@example.com
git status && git add . && git commit -m "add playbook"
git push origin main
git log --oneline -5
git branch -a && git checkout -b feature

# ③ Ansible dev container / VS Code
# VS Code 里装 "Ansible" 扩展（redhat.ansible），Dev Containers 扩展
# devcontainer.json 关键点：image 或 dockerFile、features、postCreateCommand
```
```json
// .devcontainer/devcontainer.json
{
  "name": "Ansible Dev",
  "image": "quay.io/ansible/creator-ee:latest",
  "customizations": {
    "vscode": {
      "extensions": ["redhat.ansible", "ms-python.python"],
      "settings": {"ansible.python.interpreterPath": "/usr/bin/python3"}
    }
  },
  "postCreateCommand": "ansible-galaxy collection install -r requirements.yml",
  "mounts": ["source=${localWorkspaceFolder},target=/workspace,type=bind"],
  "remoteUser": "runner"
}
```

### 3.4 考试必背命令清单

```bash
# 文档查询（无外网时的救命稻草）
ansible-doc -l                          # 列出所有模块
ansible-doc -l | grep -i firewall
ansible-doc -s ansible.builtin.user     # ⭐ 参数速查（考试最常用！）
ansible-doc ansible.builtin.firewalld   # 完整文档 + EXAMPLES
ansible-doc -t lookup ansible.builtin.file
ansible-navigator doc ansible.builtin.copy --mode stdout

# 清单与配置
ansible-inventory --graph
ansible-inventory --list
ansible-inventory --host node1
ansible-config dump --only-changed
ansible-config list | grep -i become

# 执行
ansible all -m ping
ansible web -m command -a 'uptime'
ansible-playbook site.yml --syntax-check
ansible-playbook site.yml --check --diff
ansible-playbook site.yml --list-tasks
ansible-playbook site.yml -e "var=value"
ansible-playbook site.yml --limit node1
ansible-playbook site.yml --ask-vault-pass
ansible-navigator run site.yml --pae false

# 角色与集合
ansible-galaxy init myrole
ansible-galaxy role list
ansible-galaxy collection list
ansible-galaxy collection install community.general
ansible-galaxy install -r requirements.yml -p ./roles

# Vault
ansible-vault create secret.yml
ansible-vault edit secret.yml
ansible-vault view secret.yml
ansible-vault encrypt_string 'P@ss' --name 'vault_pw'
ansible-vault rekey secret.yml
```

### 3.5 考试易失分点（**血泪清单**）

| 失分点 | 后果 | 正确做法 |
|---|---|---|
| 配置**重启后丢失** | 该题 0 分 | 用 `systemd: enabled: yes`、`firewalld: permanent: yes`、`sysctl: sysctl_set: yes` + 写文件、`mount: state: mounted`（写 fstab） |
| `firewalld` 只写 `permanent: yes` | 当前不生效 | **`permanent: yes` + `immediate: yes` 都要** |
| `user` 的 `groups` 没写 `append: yes` | 用户被踢出其他组 | 永远写 `append: yes` |
| `mode: 0644` 不加引号 | 权限错乱 | `mode: "0644"` |
| `cron` 没写 `name` | 重复条目 | 必写 `name` |
| `sysctl` 没写 `sysctl_set: yes` | 不立即生效 | 加上 |
| `systemd` 改了 unit 没 `daemon_reload` | 不生效 | `daemon_reload: yes` |
| handler 名和 notify 不一致 | **静默不触发** | 逐字对齐；用 `ansible-doc`/复制粘贴 |
| `when: "{{ x }}"` | 语法错误/警告 | `when: x` |
| playbook 没有 `name` | 可读性扣分（部分考官） | 每个 play/task 都写 name |
| 用 `shell` 干模块能干的事 | 不幂等，扣分 | 用专用模块 |
| 忘了 `become: true` | permission denied | play 级或 task 级加 |
| 只在一台机器验证 | 其他机器没配置 | `hosts:` 覆盖所有要求的主机 |
| 明文写密码不用 vault | 明确要求 vault 的题失分 | `ansible-vault encrypt_string` |
| role 结构不对（tasks/main.yml 缺失） | role 加载失败 | 严格遵循目录约定 |
| 不检查 `--syntax-check` 就提交 | 语法错误全题 0 分 | 每题写完先 syntax-check |
| 时间管理失控 | 后面题来不及 | **先做会做的，每题控制在 10-15 分钟** |

### 3.6 考试答题 SOP（每题都这么走）

```text
1. 读题，圈出：目标主机 / 期望状态 / 是否要求重启后生效 / 是否要求 vault / 是否要求 role
2. 先 --syntax-check 前先想清楚用哪些模块 → ansible-doc -s <module> 确认参数名
3. 写 playbook（每 play 有 name，每 task 有 name）
4. ansible-playbook x.yml --syntax-check
5. ansible-playbook x.yml --check --diff -v     ← 看预期变更
6. ansible-playbook x.yml                        ← 真跑
7. 验证：ssh 到目标机 / ansible -m command 确认状态
8. 验证持久性：ansible all -m reboot 后重新验证（时间够的话）
9. 再跑一次确认幂等（changed=0）
```

### 3.7 考试常考实验题清单（照着练）

```text
□ 创建 ansible.cfg + inventory（分组、变量）
□ 分发 SSH 公钥到所有被控节点（authorized_key / ssh-copy-id）
□ 配置 passwordless sudo（sudoers + lineinfile/copy）
□ 用 vault 加密一个变量文件，并在 playbook 中使用
□ 创建用户+组，指定 uid/gid/shell/附加组/sudo 权限
□ 安装软件包（配置 yum repo → 装包）
□ 用 template 下发定制化配置文件（含循环、条件）
□ 部署 httpd/nginx 并配置防火墙端口，开机自启
□ 用 handler 在配置变更后重启服务
□ 用 loop + when 批量处理（多用户、多包、多端口）
□ register 命令输出 + 条件判断
□ 配置 NFS 挂载（fstab 持久化）
□ 配置 LVM（lvg/lvol/filesystem/mount）
□ 配置 cron 定时任务
□ 配置 SELinux 布尔值 / 端口上下文
□ 用 block/rescue 做错误处理
□ 创建一个 role 并使用（tasks/defaults/handlers/templates）
□ 从 Galaxy 安装 role / collection 并使用
□ 归档解压（archive/unarchive）+ get_url 下载
□ 用 ansible-navigator 运行 playbook 并生成 artifact
□ git clone 仓库 → 修改 → commit → push
```

---

## 4. 易错点 60 条（**分组速记**）

### 4.1 YAML 语法（1-10）

1. **禁用 Tab**，只能空格
2. `version: 1.10` → 变 `1.1`，**必须加引号** `"1.10"`
3. `mode: 0644` → 变十进制 644，**必须加引号** `"0644"`
4. `state: no` → 变 `False`，要写 `"no"` 或用 `absent`
5. `yes/no/on/off/true/false` 都是 YAML 1.1 布尔 → 当字符串用时加引号
6. `{{ var }}` 开头的值**必须加引号**：`msg: "{{ x }}"`（否则 YAML 解析失败）
7. 多行字符串：`|` 保留换行，`>` 折叠成空格，`|-`/`>-` 去尾换行
8. 列表项 `-` 后必须有空格
9. 字典同一行写法 `{a: 1, b: 2}`，冒号后必须空格
10. 锚点/别名 `&x` / `*x` 可复用片段，但**不能跨文件**

### 4.2 变量与 facts（11-22）

11. `when: "{{ x }}"` ❌ → `when: x` ✅
12. `debug: msg="{{ x }}"` ✅，`debug: var="{{ x }}"` ❌ → `var: x`
13. **role vars（#15）> play vars（#12）** → 覆盖 role 变量要用 role 参数或 extra vars
14. **extra vars（#22）永远赢**，会让 `default()` 失效
15. playbook 目录的 `group_vars` > inventory 目录的 `group_vars`
16. `gather_facts: false` 后 `ansible_facts` 为空
17. `gathering: implicit` 时 **fact 缓存不生效**，必须 `smart`
18. `inject_facts_as_vars` **2.24 起默认 False** → 现在就用 `ansible_facts['os_family']`
19. `hostvars['x']` 取的是**别的主机**的变量，作用域仍是当前主机
20. `set_fact` 是**主机级**，不会广播到其他主机
21. 变量名不能含 `-`；含特殊字符的键用 `vars['a-b']`
22. `default(x)` 只处理 undefined，**不处理空串**；要处理空串用 `default(x, true)`

### 4.3 循环与条件（23-32）

23. `with_items` **扁平化一层**，`loop` 不扁平 → 统一用 `loop`
24. `loop: "{{ lookup(...) }}"` 返回字符串 → **必须用 `query`/`q`**
25. 嵌套循环变量冲突 → `loop_control: {loop_var: xxx}`
26. 不写 `loop_control.label` → 日志刷整个 dict
27. `until` 必须配 `register`
28. `until` + `loop` 是**整个循环一起重试**，不是单 item
29. **2.19+ 条件必须布尔** → `when: some_string` 会报错，加 `| bool`
30. `{% set %}` 在循环里不生效 → 用 `namespace`
31. 字符串拼接用 `~` 不是 `+`
32. `{% if "false" %}` 是**真**！字符串非空即真 → 用 `| bool`

### 4.4 Handler（33-38）

33. handler **只在 changed 时触发**
34. handler **默认 play 末尾执行**，不是立即 → `meta: flush_handlers`
35. **同名 handler 后者覆盖前者**（静默！）
36. notify 的名字拼错 → **静默不触发，不报错**
37. `force_handlers` **默认 False** → play 失败时 handler 不执行
38. `--tags` 会过滤 handler → 关键 handler 加 `tags: always`

### 4.5 include / import（39-44）

39. `import_tasks` **不能用 loop**
40. `include_tasks` 的文件名**可以用变量**，`import_tasks` 不行
41. `when` 对 `import_*` 下发到子任务，对 `include_*` 只管 include 本身
42. `tags` 对 `include_*` **不会继承到子任务** → 用 `apply: {tags: [...]}`
43. `--start-at-task` / `--tags` 精确定位子任务只对 `import_*` 有效
44. `include_role` 默认 `public: false`，`import_role`/`roles:` 默认 `public: true`

### 4.6 提权与连接（45-52）

45. `become_user` 单独写没用，必须同时 `become: true`（`partial-become` lint 规则）
46. pipelining 需要 sudoers `!requiretty`
47. `control_path` 路径超 104 字符 → socket 失败
48. **2.19+ become 超时是 UNREACHABLE**，`ignore_errors` 兜不住 → `ignore_unreachable`
49. `transport = smart` **在 2.20 已移除** → 写 `ssh`
50. `delegate_to` 后**变量作用域仍是当前主机**（用当前主机的 vars 渲染）
51. `delegate_to: localhost` + `gather_facts` 收的是**控制节点**的 facts
52. `run_once` 的 register 变量**只在执行的那台主机上有**

### 4.7 模块参数（53-60）

53. `command` **不支持** `|`、`>`、`&&`、`$VAR`、`*` → 用 `shell`（且 `executable: /bin/bash`）
54. `command`/`shell` **默认不幂等** → `creates:`/`removes:`/`changed_when: false`
55. `copy` 的 `src` 带 `/` 和不带 `/` **语义不同**（同 rsync）
56. `file: state: touch` **每次都 changed**
57. `lineinfile` 的 `regexp` 匹配多行会**全删只留一行** → 多行用 `blockinfile`
58. `state: latest` 是反模式 → 用 `present` + 钉版本
59. `unarchive` 的 `dest` 目录**必须已存在**
60. `synchronize` 需要理解 `delegate_to` 语义，`mode: pull` 方向反转

---

## 5. 实战片段库（**可直接抄改**）

### 5.1 装机初始化（bootstrap）

```yaml
---
- name: 新机器初始化
  hosts: all
  become: true
  gather_facts: true
  vars:
    base_packages: [vim, curl, wget, git, tmux, htop, net-tools, lsof, rsync, tree, jq, chrony]
    admin_users:
      - {name: devops, uid: 2001, groups: [wheel], key: files/keys/devops.pub}
  tasks:
    - name: 设置主机名
      ansible.builtin.hostname: {name: "{{ inventory_hostname_short }}"}

    - name: 配置时区
      ansible.builtin.timezone: {name: Asia/Shanghai}

    - name: 安装基础包
      ansible.builtin.package: {name: "{{ base_packages }}", state: present}

    - name: 启用 chrony
      ansible.builtin.systemd: {name: chronyd, state: started, enabled: true}

    - name: 配置 chrony 源
      ansible.builtin.template:
        src: chrony.conf.j2
        dest: /etc/chrony.conf
        mode: "0644"
        backup: true
      notify: restart chronyd

    - name: 内核参数调优
      ansible.posix.sysctl:
        name: "{{ item.key }}"
        value: "{{ item.value }}"
        sysctl_file: /etc/sysctl.d/99-ansible.conf
        sysctl_set: true
        reload: true
      loop:
        - {key: net.ipv4.ip_forward, value: "1"}
        - {key: vm.max_map_count, value: "262144"}
        - {key: net.core.somaxconn, value: "65535"}
        - {key: fs.file-max, value: "2097152"}
      loop_control: {label: "{{ item.key }}"}

    - name: 文件描述符限制
      ansible.builtin.blockinfile:
        path: /etc/security/limits.d/99-ansible.conf
        create: true
        mode: "0644"
        marker: "# {mark} ANSIBLE MANAGED"
        block: |
          * soft nofile 655360
          * hard nofile 655360
          * soft nproc  655360
          * hard nproc  655360

    - name: 创建管理账号
      ansible.builtin.user:
        name: "{{ item.name }}"
        uid: "{{ item.uid | default(omit) }}"
        groups: "{{ item.groups | default([]) }}"
        append: true                       # ⭐
        shell: /bin/bash
        create_home: true
        state: present
      loop: "{{ admin_users }}"
      loop_control: {label: "{{ item.name }}"}

    - name: 下发 SSH 公钥
      ansible.posix.authorized_key:
        user: "{{ item.0.name }}"
        key: "{{ lookup('file', item.1) }}"
        state: present
      loop: "{{ admin_users | subelements('key', skip_missing=true) }}"
      loop_control: {label: "{{ item.0.name }}"}

    - name: wheel 组免密 sudo
      ansible.builtin.lineinfile:
        path: /etc/sudoers.d/wheel-nopasswd
        line: '%wheel ALL=(ALL) NOPASSWD: ALL'
        create: true
        mode: "0440"
        validate: 'visudo -cf %s'

    - name: 关闭 SELinux（如需要）
      ansible.posix.selinux: {state: permissive}
      when: disable_selinux | default(false) | bool

  handlers:
    - name: restart chronyd
      ansible.builtin.systemd: {name: chronyd, state: restarted}
```

### 5.2 K8s 节点前置准备（你的日常场景）

```yaml
---
- name: K8s 节点前置配置
  hosts: k8s_nodes
  become: true
  vars:
    k8s_version: "1.30"                    # ⭐ 引号
    container_runtime: containerd
  tasks:
    - name: 关闭 swap
      ansible.builtin.command: swapoff -a
      changed_when: false

    - name: 永久关闭 swap（注释 fstab）
      ansible.builtin.replace:
        path: /etc/fstab
        regexp: '^([^#].*\sswap\s.*)$'
        replace: '#\1'
        backup: true

    - name: 内核模块
      community.general.modprobe: {name: "{{ item }}", state: present}
      loop: [overlay, br_netfilter]

    - name: 模块开机自动加载
      ansible.builtin.copy:
        dest: /etc/modules-load.d/k8s.conf
        mode: "0644"
        content: |
          overlay
          br_netfilter

    - name: 内核参数
      ansible.posix.sysctl:
        name: "{{ item.key }}"
        value: "{{ item.value }}"
        sysctl_file: /etc/sysctl.d/k8s.conf
        sysctl_set: true
        reload: true
      loop:
        - {key: net.bridge.bridge-nf-call-iptables, value: "1"}
        - {key: net.bridge.bridge-nf-call-ip6tables, value: "1"}
        - {key: net.ipv4.ip_forward, value: "1"}

    - name: 安装 containerd
      ansible.builtin.package: {name: containerd.io, state: present}

    - name: 生成 containerd 配置
      ansible.builtin.shell: containerd config default
      register: ctd_conf
      changed_when: false

    - name: 写入配置并调整
      ansible.builtin.copy:
        content: "{{ ctd_conf.stdout | replace('SystemdCgroup = false', 'SystemdCgroup = true') }}"
        dest: /etc/containerd/config.toml
        mode: "0644"
      notify: restart containerd

    - name: 启用 containerd
      ansible.builtin.systemd: {name: containerd, state: started, enabled: true, daemon_reload: true}

    - name: 配置 hosts 解析（所有节点互相能解析）
      ansible.builtin.blockinfile:
        path: /etc/hosts
        marker: "# {mark} K8S NODES"
        block: |
          {% for h in groups['k8s_nodes'] %}
          {{ hostvars[h]['ansible_host'] }} {{ h }} {{ h }}.{{ dns_domain | default('internal') }}
          {% endfor %}

    - name: 开放防火墙端口
      ansible.posix.firewalld:
        port: "{{ item }}"
        permanent: true
        immediate: true
        state: enabled
      loop:
        - 6443/tcp    # API
        - 2379-2380/tcp  # etcd
        - 10250-10259/tcp  # kubelet/controller/scheduler
        - 30000-32767/tcp  # NodePort
      when: ansible_facts['services']['firewalld.service'] is defined

  handlers:
    - name: restart containerd
      ansible.builtin.systemd: {name: containerd, state: restarted}
```

### 5.3 滚动发布（金丝雀 + 健康检查 + 回滚）

```yaml
---
- name: 滚动发布
  hosts: app
  become: true
  serial: ["1", "25%", "100%"]          # ⭐ 金丝雀
  max_fail_percentage: 0
  force_handlers: true
  vars:
    app_name: myapp
    release_base: /opt/myapp/releases
    keep_releases: 5
  tasks:
    - name: 记录当前版本用于回滚
      ansible.builtin.stat: {path: /opt/{{ app_name }}/current}
      register: cur
    - set_fact:
        rollback_path: "{{ cur.stat.lnk_target | default(release_base ~ '/previous') }}"

    - name: 部署
      block:
        - name: 下载
          ansible.builtin.get_url:
            url: "{{ artifact_url }}"
            dest: "/tmp/{{ app_version }}.tar.gz"
            checksum: "sha256:{{ artifact_sha256 }}"
            mode: "0644"

        - name: 解压
          ansible.builtin.unarchive:
            src: "/tmp/{{ app_version }}.tar.gz"
            dest: "{{ release_base }}/{{ app_version }}"
            remote_src: true
            owner: "{{ app_name }}"
            group: "{{ app_name }}"
            mode: "0755"
          # 需要预先建目录
        - name: 切软链
          ansible.builtin.file:
            src: "{{ release_base }}/{{ app_version }}"
            dest: /opt/{{ app_name }}/current
            state: link
            force: true
            owner: "{{ app_name }}"
            group: "{{ app_name }}"

        - name: 渲染配置
          ansible.builtin.template:
            src: app.conf.j2
            dest: /etc/{{ app_name }}/app.conf
            owner: "{{ app_name }}"
            group: "{{ app_name }}"
            mode: "0640"
            backup: true
            validate: "/opt/{{ app_name }}/current/bin/{{ app_name }} -t -c %s"
          notify: restart app

        - ansible.builtin.meta: flush_handlers

        - name: 健康检查
          ansible.builtin.uri:
            url: "http://127.0.0.1:{{ app_port | default(8080) }}/healthz"
            status_code: 200
            timeout: 5
          register: hc
          until: hc.status == 200
          retries: 12
          delay: 5
          delegate_to: localhost
          changed_when: false

      rescue:
        - name: 回滚
          ansible.builtin.file:
            src: "{{ rollback_path }}"
            dest: /opt/{{ app_name }}/current
            state: link
            force: true
        - ansible.builtin.systemd: {name: "{{ app_name }}", state: restarted}
        - ansible.builtin.fail:
            msg: "❌ {{ inventory_hostname }} 发布 {{ app_version }} 失败，已回滚到 {{ rollback_path }}"

      always:
        - name: 清理临时包
          ansible.builtin.file: {path: "/tmp/{{ app_version }}.tar.gz", state: absent}

    - name: 清理旧版本（保留最近 N 个）
      ansible.builtin.shell:
        cmd: "ls -1dt {{ release_base }}/* | tail -n +{{ keep_releases + 1 }} | xargs -r rm -rf"
        executable: /bin/bash
      changed_when: false

  handlers:
    - name: restart app
      ansible.builtin.systemd: {name: "{{ app_name }}", state: restarted, daemon_reload: true}
      tags: [always]                     # ⭐ 避免被 --tags 过滤掉
```

### 5.4 日志清理（定时 + 立即）

```yaml
- name: 清理 N 天前的日志
  hosts: all
  become: true
  vars:
    log_dirs: [/var/log/app, /var/log/nginx]
    keep_days: 30
    patterns: ['*.log', '*.gz', '*.log.*']
  tasks:
    - name: 查找旧日志
      ansible.builtin.find:
        paths: "{{ item.0 }}"
        patterns: "{{ patterns }}"
        age: "{{ keep_days }}d"
        age_stamp: mtime
        file_type: file
        recurse: true
      register: found
      loop: "{{ log_dirs }}"
      loop_control: {label: "{{ item }}"}

    - name: 删除
      ansible.builtin.file: {path: "{{ item.1.path }}", state: absent}
      loop: "{{ found.results | subelements('files') }}"
      loop_control: {label: "{{ item.1.path }}"}

    - name: 配置 logrotate
      ansible.builtin.copy:
        dest: /etc/logrotate.d/app
        mode: "0644"
        content: |
          /var/log/app/*.log {
              daily
              rotate 14
              compress
              delaycompress
              missingok
              notifempty
              create 0640 app app
              sharedscripts
              postrotate
                  systemctl reload app > /dev/null 2>&1 || true
              endscript
          }

    - name: 添加每周清理定时任务
      ansible.builtin.cron:
        name: "ansible-log-cleanup"
        cron_file: ansible-maintenance
        user: root
        hour: "3"
        minute: "0"
        weekday: "0"
        job: "find /var/log -name '*.gz' -mtime +{{ keep_days }} -delete"
```

### 5.5 备份配置文件

```yaml
- name: 备份关键配置
  hosts: all
  become: true
  vars:
    backup_paths:
      - /etc/nginx
      - /etc/ssh/sshd_config
      - /etc/fstab
      - /etc/sysctl.d
    backup_dest: "/backup/{{ inventory_hostname }}/{{ ansible_date_time.date }}"
  tasks:
    - name: 创建备份目录（在控制节点）
      ansible.builtin.file: {path: "{{ backup_dest }}", state: directory, mode: "0700"}
      delegate_to: localhost
      run_once: false

    - name: 打包
      ansible.builtin.archive:
        path: "{{ backup_paths }}"
        dest: "/tmp/backup-{{ ansible_date_time.epoch }}.tar.gz"
        format: gz
        exclude_path: [/etc/nginx/cache]

    - name: 拉回控制节点
      ansible.builtin.fetch:
        src: "/tmp/backup-{{ ansible_date_time.epoch }}.tar.gz"
        dest: "{{ backup_dest }}/"
        flat: true

    - name: 清理远端临时包
      ansible.builtin.file: {path: "/tmp/backup-{{ ansible_date_time.epoch }}.tar.gz", state: absent}
```

### 5.6 LVM 扩容

```yaml
- name: 创建并挂载 LVM
  hosts: storage
  become: true
  vars:
    disk: /dev/sdb
    vg_name: datavg
    lv_name: datalv
    lv_size: 100%FREE
    fs_type: xfs
    mount_point: /data
  tasks:
    - name: 确认磁盘存在且未被使用
      ansible.builtin.assert:
        that:
          - disk in ansible_facts['devices']
          - ansible_facts['devices'][disk | regex_replace('^/dev/','')]['partitions'] | length == 0
        fail_msg: "{{ disk }} 不存在或已有分区，拒绝操作"

    - name: 创建 VG
      community.general.lvg: {vg: "{{ vg_name }}", pvs: "{{ disk }}", state: present"}

    - name: 创建 LV
      community.general.lvol:
        vg: "{{ vg_name }}"
        lv: "{{ lv_name }}"
        size: "{{ lv_size }}"
        shrink: false                    # ⭐ 防止误缩容
        force: false

    - name: 创建文件系统
      community.general.filesystem:
        fstype: "{{ fs_type }}"
        dev: "/dev/{{ vg_name }}/{{ lv_name }}"
        force: false

    - name: 挂载（写入 fstab 持久化）
      ansible.posix.mount:
        path: "{{ mount_point }}"
        src: "/dev/{{ vg_name }}/{{ lv_name }}"
        fstype: "{{ fs_type }}"
        opts: defaults,noatime
        state: mounted
        dump: "0"
        passno: "0"
```

### 5.7 证书下发 + 条件 reload

```yaml
- name: 证书轮换
  hosts: web
  become: true
  vars:
    cert_dir: /etc/pki/tls
  tasks:
    - name: 检查新证书与已装证书是否一致
      ansible.builtin.stat:
        path: "{{ cert_dir }}/certs/server.crt"
        checksum_algorithm: sha256
        get_checksum: true
      register: old_cert

    - name: 下发证书
      ansible.builtin.copy:
        src: "files/certs/{{ inventory_hostname }}.crt"
        dest: "{{ cert_dir }}/certs/server.crt"
        owner: root
        group: root
        mode: "0644"
        backup: true
      register: cert_copy

    - name: 下发私钥
      ansible.builtin.copy:
        src: "files/certs/{{ inventory_hostname }}.key"
        dest: "{{ cert_dir }}/private/server.key"
        owner: root
        group: root
        mode: "0600"
      no_log: true                        # ⭐ 私钥必须 no_log
      register: key_copy

    - name: reload nginx（只在证书真变了时）
      ansible.builtin.systemd: {name: nginx, state: reloaded}
      when: cert_copy is changed or key_copy is changed
```

---

## 6. 面试高频问答（20 条）

**Q1: Ansible 和 Chef/Puppet/SaltStack 的区别？**
A: Ansible **无 agent**（被控端不需要装客户端），基于 SSH 推送，YAML 编写（其他用 Ruby DSL/XML），学习曲线平缓；执行模式默认 push（其他是 pull）；幂等性由模块实现。Salt 也是无 agent（可选），性能更高但复杂；Chef/Puppet 需要 agent，适合超大规模持续合规。

**Q2: 什么是幂等性？为什么重要？**
A: 同一 playbook 重复执行多次，结果一致且不产生额外变更。重要性：可安全重跑（失败恢复）、可作为持续合规检查、避免重复操作造成故障（如重复追加配置）。实现：用专用模块（自带状态检测），避免 `command`/`shell`，必须用时加 `creates`/`changed_when`。

**Q3: 变量优先级最高的三个是什么？**
A: extra vars（`-e`，最高，无法覆盖）> include/role 参数 > register/set_fact。最低的是 role defaults。

**Q4: role defaults 和 role vars 的区别？**
A: defaults 优先级最低（#2），设计为「可被外部覆盖的默认值」；vars 优先级高（#15），高于 play vars，设计为「role 内部固定值」。想从 play 覆盖 role 的值必须用 role 参数（#20）或 extra vars。

**Q5: include 和 import 的区别？**
A: import 是**静态**（playbook 加载时展开），支持 `--tags`/`--start-at-task` 精确定位子任务，不能用 loop；include 是**动态**（运行时加载），支持 loop 和变量文件名，但 tags 不继承到子任务（需 `apply`），`--tags` 只能过滤 include 本身。

**Q6: handler 什么时候执行？**
A: 默认在**当前 play 的所有任务执行完之后**（以及 pre_tasks/roles/post_tasks 每段之后 flush 一次）。需要立即执行用 `meta: flush_handlers`。只有任务 `changed=true` 才触发。

**Q7: play 失败后 handler 会执行吗？**
A: **默认不会**（`force_handlers` 默认 False）。这可能导致配置已下发但服务没重启的不一致状态。解决：`force_handlers: true`。

**Q8: `no_log` 有什么副作用？**
A: 会隐藏**错误信息**，排障变瞎。缓解：`register` 后单独 debug 非敏感字段。2.22 引入 secret masking 后，机制改为在所有输出边界统一替换成 `$REDACTED$`，真实值保留在结果里，且新增 `register_secret`/`mask_secrets` filter 做精细控制。

**Q9: 怎么提高 Ansible 性能？**
A: 分层——连接层（`forks` 调大、`pipelining=True`、`ControlPersist=600s+`）；facts 层（`gather_facts: false` 或 `gather_subset`，开 fact cache + `gathering=smart`）；执行层（`strategy: free`、`async/poll`、`throttle`）；代码层（减少任务数、用 `synchronize` 替代循环 copy、避免 shell、提前 set_fact 减少重复模板化）；输出层（关 `display_skipped_hosts`）。

**Q10: 为什么 `loop` 比 `with_items` 好？**
A: `with_items` 会**扁平化一层**嵌套列表，行为不直观；`loop` 不扁平化，语义清晰，是新标准。`with_*` 本质是 lookup 的语法糖。

**Q11: `command` 和 `shell` 的区别？**
A: `command` 不经过 shell，不支持 `|`/`>`/`&&`/`$VAR`/通配符，更安全；`shell` 经过 shell（默认 `/bin/sh`，需 `executable: /bin/bash` 才有 bash 特性）。两者都不幂等，都要配 `creates`/`changed_when`。

**Q12: `delegate_to` 和 `local_action` 的区别？**
A: 功能上 `local_action` ≈ `delegate_to: localhost`，但 `delegate_to` 更通用（可委托到任意主机）、语法更清晰、可配 `delegate_facts`。两者的变量作用域都是**当前主机**（用当前主机的变量渲染）。`local_action` 已不推荐。

**Q13: 怎么跨 play 传递变量？**
A: `set_fact`（主机级，同一次运行内通过 `hostvars[主机名]` 可读）；加 `cacheable: true` 可写入 fact 缓存供下次运行使用；或用 `add_host` 给新主机设变量；或用 `vars_files`/`include_vars` 读文件。

**Q14: Vault 怎么在多环境用不同密码？**
A: **Vault ID**：`ansible-vault encrypt --vault-id prod@~/.vault_prod x.yml`，运行时 `--vault-id prod@prompt` 或 `--vault-id prod@file`。可在 `ansible.cfg` 配 `vault_identity_list` 一次提供多个。注意 vault-id 只是标签，不提供额外访问控制。

**Q15: check mode 的局限？**
A: 不是事务、不回滚；`command`/`shell`/`raw` 默认跳过；很多模块不支持（会 skip）；依赖 register 结果的后续任务可能因变量未定义失败。用 `check_mode: no` 强制某些任务执行。

**Q16: `serial` 和 `forks` 的关系？**
A: `serial` 控制**批次**（多少台主机组成一批），`forks` 控制**并发**（同时有多少 worker）。`serial: 10` + `forks: 5` → 每批 10 台，但只有 5 台真正并行执行。

**Q17: `run_once` 有什么坑？**
A: ①register 的变量只在执行的那台主机上，其他主机访问会 undefined；②`serial` 下只在第一批第一台执行；③`--limit` 会改变「第一台」是谁。常配 `delegate_to: localhost`。

**Q18: core 2.19 的模板引擎改了什么？**
A: ①Jinja2 **native 模式强制**，模板结果保留原始类型（`None` 不再变空串，`range()` 要 `| list`）；②**Data Tagging**，变量带来源标记，报错带文件路径行号；③**信任模型反转**，只有可信来源的字符串才被模板化；④**移除多趟模板化**（模板套模板）；⑤**条件必须返回布尔**，否则报错；⑥`set_fact` 不再把 `"yes"` 转布尔；⑦lazy templating 带来性能提升。

**Q19: 怎么调试一个失败的任务？**
A: `-vvvv` 看完整执行过程（SSH 命令 + 模块 JSON）→ `--syntax-check`/`--check --diff` → `debug` 模块打变量（`var=` 不加 `{{}}`）→ `assert` 提前失败 → `debugger: on_failed` 交互式（`p task.args`、修改后 `redo`）→ callback `profile_tasks` 定位慢任务 → `ansible-config dump --only-changed` 查配置来源 → `ansible-inventory --host X` 查变量来源。

**Q20: 什么是 Collection？为什么要用它？**
A: Collection 是模块+插件+角色+playbook+文档的打包分发单位，有独立版本号，通过 Galaxy 分发。2.10 起 Ansible 把模块从 core 拆出来，目的是让模块能独立发版、避免核心膨胀、支持多版本共存。用 FQCN（`namespace.collection.module`）引用，用 `requirements.yml` 钉版本，在 EE 里打包交付。

---

## 7. 速记卡（考前 5 分钟扫一遍）

```text
【优先级】extra vars > include/role 参数 > register/set_fact > include_vars
          > task vars > block vars > role vars > vars_files > vars_prompt > play vars
          > facts > host_vars > group_vars > role defaults

【执行顺序】pre_tasks → handlers flush → roles → tasks → handlers flush
            → post_tasks → handlers flush

【handler】changed 才触发 / play 末尾执行 / 同名覆盖 / force_handlers 默认 False

【include vs import】import=静态(--tags 可用/不能 loop) / include=动态(可 loop/需 apply)

【facts】gathering=smart 才有缓存 / 2.24 起用 ansible_facts['x']

【SSH】forks↑ + pipelining=True + ControlPersist=600s（pipelining 需 !requiretty）

【幂等】用模块不用 shell / state:present 不用 latest / changed_when:false / creates:

【YAML】版本号加引号 / mode 加引号 / yes-no 是布尔 / 禁 Tab

【when】不加 {{ }} / 2.19+ 必须是布尔

【loop】用 loop 不用 with_items / 动态数据用 query 不用 lookup / 记得 loop_control.label

【vault】ansible-vault encrypt_string 'x' --name 'vault_x' / 明文变量间接引用 vault 变量

【firewalld】permanent: yes + immediate: yes 都要

【user】groups 必配 append: yes

【systemd】改 unit 必配 daemon_reload: yes

【sysctl】sysctl_set: yes + 写 sysctl_file 才持久

【mount】state: mounted 写 fstab + 立即挂载

【cron】必写 name

【版本】2.16=最后支持 Py2.7 / 2.19=模板重写 / 2.20=控制端 Py3.12+ / 2.22=secret masking

【救急四命令】
  ansible-config dump --only-changed
  ansible-inventory --host X --yaml
  ansible X -m debug -a "var=hostvars[inventory_hostname]"
  ansible-playbook x.yml --syntax-check && ansible-playbook x.yml -CD -v
```

---

## 8. 学习路径建议

| 阶段 | 目标 | 时间 |
|---|---|---|
| 1. 上手 | 装好、写通一个 playbook、管 3 台机器 | 1 天 |
| 2. 熟练 | 变量/facts/循环/条件/handler/template 全部会用 | 1 周 |
| 3. 模块化 | 会写 role、用 Galaxy、拆 include、用 vault | 2 周 |
| 4. 工程化 | ansible-lint、molecule、CI/CD、EE、目录规范、code review | 1 月 |
| 5. 深入 | 自定义模块/插件开发、性能调优、大规模（1000+ 台）架构、AAP | 3 月 |
| 6. 考试 | EX294 实操练习（navigator + VS Code + Git + dev container） | 2 周 |

**练习建议**：
1. 用 `docker`/`podman` 起 5 个 Rocky9 容器当实验环境（`ansible_connection: docker`，免 SSH）
2. 每学一个模块就写进 `site.yml`，跑两次验证幂等
3. 强制自己用 `ansible-lint`，把所有报错修完
4. 用 molecule 给每个 role 写测试
5. 考 EX294 的话：装 `ansible-navigator` + VS Code + Ansible 扩展，**用 navigator 而不是 ansible-playbook 练**（考试要求）

```bash
# 快速起实验环境
mkdir -p /tmp/anslab && cd /tmp/anslab
for i in 1 2 3; do
  podman run -d --name node$i --privileged \
    -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
    docker.io/library/rockylinux:9 /sbin/init
done

cat > hosts.yml <<'EOF'
all:
  vars: {ansible_connection: docker, ansible_python_interpreter: /usr/bin/python3}
  hosts: {node1: {}, node2: {}, node3: {}}
EOF

ansible all -i hosts.yml -m ping
# 容器内没 python3 时先：
ansible all -i hosts.yml -m raw -a 'dnf install -y python3'
```
