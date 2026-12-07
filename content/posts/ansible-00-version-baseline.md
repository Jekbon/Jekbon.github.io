---
title: "Ansible 知识体系：版本基线与知识地图"
date: 2026-11-17T09:00:00+08:00
draft: false
description: "版本基线快照、记忆锚点（2.16/2.19/2.20/2.22 四个分水岭）、十个分册的知识地图与建议阅读顺序，外加一个讲执行流程的五幕交互动画。"
tags: ["Ansible", "版本管理"]
series: "Ansible 知识体系"
---

> **本系列（Ansible 知识体系）**：[00 版本基线与知识地图](/posts/ansible-00-version-baseline/) · [01 架构、安装与配置](/posts/ansible-01-arch-install-config/) · [02 清单 Inventory](/posts/ansible-02-inventory/) · [03 Ad-Hoc 与高频模块速查](/posts/ansible-03-adhoc-modules/) · [04 Playbook 语法与关键字](/posts/ansible-04-playbook/) · [05 变量、Facts 与模板引擎](/posts/ansible-05-vars-facts-templating/) · [06 流程控制与错误处理](/posts/ansible-06-control-flow/) · [07 Roles、Collections 与 Vault](/posts/ansible-07-roles-collections-vault/) · [08 连接、提权、Windows 与性能调试](/posts/ansible-08-connection-become-debug/) · [09 版本演进、考点与易错点](/posts/ansible-09-versions-pitfalls/) · [10 自定义模块与插件开发](/posts/ansible-10-module-plugin-dev/) · [11 自测题库](/posts/ansible-11-exam-question-bank/)

> **版本基线快照：2026-11-27**（此后新版本请对照官方 release notes，差异处文中会标「版本敏感」）
> **文档定位**：系统性复习 + 工作中随时 Ctrl+F 的备忘录
> **核心原则**：**抛开版本谈命令都是耍流氓**。Ansible 在 2.19 做了模板引擎级别的重写，2020 年之前的教程/笔记有一半结论已失效，本套文档所有易受版本影响的结论都标注了版本。

---

## 0. 一句话版本基线（先记住这张表）

| 项目 | 当前值（2026-11） | 说明 |
|---|---|---|
| **ansible-core 最新稳定** | **2.22** | 2026-11 GA；关键修复至 2027-05，安全修复至 2027-11，EOL 2028-05 |
| ansible-core 2.21 | 2026-05 GA | EOL 2027-11 |
| ansible-core 2.20 | 2025-11-03 GA | 安全修复已于 2026-11-02 结束，实际已到 EOL 边缘 |
| **Ansible 社区包（`ansible`）** | **14.x** | 内含 core 2.21；13.x 已于 2026-06 EOL；15.0 开发中（含 core 2.22） |
| 控制节点 Python（core 2.22） | **3.13 – 3.15** | 2.20/2.21 是 3.12 – 3.14 |
| 被控节点 Python（core 2.22） | **3.9 – 3.15** / PowerShell 5.1 – 7 | 2.20 起已不支持被控端 Python 3.8 |
| 维护策略 | 同时维护最新 + 往前 2 个版本 | **无 LTS 版本线** |
| 小版本节奏 | 每 4 周一个 minor/patch | |

> ⚠️ **最容易踩的现实坑**：core 2.20 把控制节点 Python 门槛提到 **3.12+**。很多老跳板机/RHEL8（自带 3.6/3.9）直接装不上新版 ansible-core，只能用 `dnf module` 装 python3.12 或用 venv/pipx，或者退回 core 2.18/2.19。装机前先 `python3 -V`。

**版本矩阵速查**（来源：官方 [Releases and maintenance](https://docs.ansible.com/projects/ansible/latest/reference_appendices/release_and_maintenance.html)）

| core | GA | 控制节点 Python | 被控节点 Python | 状态 |
|---|---|---|---|---|
| 2.22 | 2026-11 | 3.13–3.15 | 3.9–3.15 / PS 5.1–7 | 当前最新 |
| 2.21 | 2026-05 | 3.12–3.14 | 3.9–3.14 / PS 5.1–7 | 维护中 |
| 2.20 | 2025-11 | 3.12–3.14 | 3.9–3.14 / PS 5.1 | 维护末期 |
| 2.19 | 2025-07 | 3.11–3.13 | 3.8–3.13 | EOL 2026-11 |
| 2.18 | 2024-11 | 3.11–3.13 | 3.8–3.13 | EOL 2026-05 |
| 2.17 | 2024-05 | 3.10–3.12 | 3.7–3.12 | **已 EOL** |
| 2.16 | 2023-11 | 3.10–3.12 | **2.7**, 3.6–3.12 | **已 EOL**（最后一个支持被控端 Py2.7 的版本） |

**记忆锚点**：
- **2.16 是最后一个能管 Python 2.7 老机器的版本**（CentOS 7 / RHEL7 时代）→ 管老机器别升 core
- **2.19 是模板引擎分水岭** → 2.18 及以前写的 playbook 升 2.19+ 必须过一遍移植检查
- **2.20 是 Python 门槛分水岭** → 控制节点必须 3.12+
- **2.22 是密钥脱敏分水岭** → `no_log` 机制被 secret masking 取代

---

交互动画版执行流程见 [Ansible 五幕动画](/ansible-five-acts.html)（自包含单文件，新标签打开）。

## 1. 分册目录

| 分册 | 内容 | 什么时候翻 |
|---|---|---|
| [01-架构-安装-配置](/posts/ansible-01-arch-install-config/) | 架构模型、安装、`ansible.cfg` 全量关键配置、目录结构、CLI 全家桶、EE/AAP、连通性 SOP | 新项目起步、配置不生效、命令忘了 |
| [02-清单Inventory](/posts/ansible-02-inventory/) | 静态 INI/YAML、组与嵌套、变量文件规则、主机 pattern、magic 变量、动态清单插件、`add_host`/`group_by` | 选目标机器、清单变量不生效 |
| [03-AdHoc与模块速查](/posts/ansible-03-adhoc-modules/) | ad-hoc 语法与全量参数、任务通用关键字、**高频模块手册（参数+坑）**、幂等写法对照 | 日常操作、查模块参数 |
| [04-Playbook语法与关键字](/posts/ansible-04-playbook/) | play/block/task 结构、关键字全表、执行顺序、handlers、include vs import、tags、check/diff、strategy/serial、delegate、async | 写 playbook、执行顺序不对、tags 不生效 |
| [05-变量-Facts-模板引擎](/posts/ansible-05-vars-facts-templating/) | **22 级变量优先级**、facts 全套与缓存、register、Jinja2 filter/lookup/test 大全、**2.19+ 模板引擎重大变更**、转义 | 变量覆盖问题、模板报错、升级排雷 |
| [06-流程控制与错误处理](/posts/ansible-06-control-flow/) | when/loop、block-rescue-always、失败控制、until 重试、assert、meta 全表、幂等性、**报错信息对照表** | 条件循环、异常兜底、看报错 |
| [07-Roles-Collections-Vault](/posts/ansible-07-roles-collections-vault/) | role 目录与变量作用域、dependencies、collections 结构与 FQCN、galaxy 命令、requirements.yml、**Vault 全套**、no_log 与 2.22 secret masking | 复用代码、加密密码 |
| [08-连接-提权-Windows-网络-性能调试](/posts/ansible-08-connection-become-debug/) | connection 插件、SSH 调优、become 提权、Windows/winrm、网络设备、**性能优化**、**调试体系**、CI/CD | 连不上、慢、要排错 |
| [09-版本演进-考点-易错点](/posts/ansible-09-versions-pitfalls/) | 版本命名史、2.19→2.22 变更总表、**弃用移除时间线**、升级 SOP、**EX294 考点清单**、**易错点 60 条**、**实战片段库**、面试 Q&A | 考前突击、升级前自查、抄片段 |
| [10-自定义模块与插件开发](/posts/ansible-10-module-plugin-dev/) | 何时该自己写、**19 种插件类型**、Python 模块完整开发（argument_spec 全 validator / check mode / diff / atomic_move）、filter/lookup/inventory/callback/action/vars 插件、module_utils、**Collection 打包发布**、**ansible-test 测试体系 + sanity 报错对照表**、模块调试技巧、Python API / ansible-runner | 写自定义模块、发布 collection、模块调试 |

**建议阅读顺序**：
- 零基础复习：01 → 02 → 03 → 04 → 05 → 06 → 07 → 08 → 09（→ 10 进阶）
- 考前突击：09（考点+易错点）→ 05（变量优先级）→ 04（include/import、tags、handlers）→ 07（vault、role）
- 生产排障：08（连接/调试）→ 06（报错对照表）→ 05（模板变更）
- 二次开发：10（模块/插件/发布）→ 07（collection 结构）→ 05（2.19+ API 变更）

---

## 2. 最小可用知识闭环（30 分钟上手）

```bash
# 1. 装（控制节点，推荐 venv 隔离，别污染系统 Python）
python3.13 -m venv ~/.venvs/ansible && source ~/.venvs/ansible/bin/activate
pip install ansible-core            # 只要引擎 + builtin 模块
pip install ansible                 # 或：社区包，附带 ~100 个 collections
pip install ansible-lint            # 强烈建议一起装

# 2. 建目录
mkdir -p ~/ops/{inventory,group_vars,roles,playbooks} && cd ~/ops

# 3. 写清单
cat > inventory/hosts.yml <<'EOF'
all:
  children:
    web:
      hosts:
        node1: {ansible_host: 10.0.0.11}
        node2: {ansible_host: 10.0.0.12}
      vars:
        ansible_user: root
    k8s:
      hosts:
        node3: {ansible_host: 10.0.0.21, ansible_user: devops}
EOF

# 4. 配置
cat > ansible.cfg <<'EOF'
[defaults]
inventory = ./inventory/hosts.yml
remote_user = root
host_key_checking = False
forks = 20
gathering = smart
fact_caching = jsonfile
fact_caching_connection = /tmp/ansible_facts_cache
fact_caching_timeout = 3600
retry_files_enabled = False
stdout_callback = ansible.builtin.default
callbacks_enabled = profile_tasks
interpreter_python = auto_silent
deprecation_warnings = True

[ssh_connection]
pipelining = True
ssh_args = -o ControlMaster=auto -o ControlPersist=600s -o StrictHostKeyChecking=no
EOF

# 5. 验证连通
ansible all -m ping                 # 需要被控端有 Python
ansible all -m raw -a 'hostname'    # 不需要 Python，救急用
ansible all -m setup -a 'gather_subset=!all,min'

# 6. 查文档（离线，最权威）
ansible-doc -l | wc -l              # 可用模块总数
ansible-doc ansible.builtin.copy    # 单个模块完整文档
ansible-doc -s ansible.builtin.copy # 只看参数片段（可直接粘进 playbook）
ansible-config dump --only-changed  # 看当前生效的非默认配置
ansible-inventory --graph           # 看清单解析结果
```

**四个救急命令**（记不住别的就记这四条）：

```bash
ansible-config dump --only-changed     # 配置为什么是这个值
ansible-inventory --list --yaml        # 变量到底解析成什么
ansible all -m debug -a "var=hostvars[inventory_hostname]"   # 某台机器的全部变量
ansible-playbook site.yml --syntax-check && ansible-playbook site.yml --check --diff -v
```

---

## 3. 权威资料索引（都验证过可访问）

| 用途 | 链接 |
|---|---|
| 版本与支持矩阵 | https://docs.ansible.com/projects/ansible/latest/reference_appendices/release_and_maintenance.html |
| 配置项全量 | https://docs.ansible.com/projects/ansible/latest/reference_appendices/config.html |
| 变量与优先级 | https://docs.ansible.com/projects/ansible/latest/playbook_guide/playbooks_variables.html |
| 错误处理 | https://docs.ansible.com/projects/ansible/latest/playbook_guide/playbooks_error_handling.html |
| tags | https://docs.ansible.com/projects/ansible/latest/playbook_guide/playbooks_tags.html |
| 高级语法（!unsafe 等） | https://docs.ansible.com/projects/ansible/latest/playbook_guide/playbooks_advanced_syntax.html |
| **core 2.19/Ansible 12 移植指南（模板重写）** | https://docs.ansible.com/projects/ansible/latest/porting_guides/porting_guide_core_2.19.html |
| core 2.20 移植指南 | https://docs.ansible.com/projects/ansible/latest/porting_guides/porting_guide_core_2.20.html |
| core 2.21 移植指南 | https://docs.ansible.com/projects/ansible/latest/porting_guides/porting_guide_core_2.21.html |
| core 2.22 移植指南 | https://docs.ansible.com/projects/ansible/latest/porting_guides/porting_guide_core_2.22.html |
| 模块索引 | https://docs.ansible.com/projects/ansible/latest/collections/index.html |
| 模块开发指南 | https://docs.ansible.com/projects/ansible/latest/dev_guide/developing_modules_general.html |
| 插件总览（19 类） | https://docs.ansible.com/projects/ansible/latest/plugins/plugins.html |
| Collection 开发 | https://docs.ansible.com/projects/ansible/latest/dev_guide/developing_collections.html |
| module_utils 参考 | https://docs.ansible.com/projects/ansible/latest/reference_appendices/module_utils.html |
| changelog 原文 | https://github.com/ansible/ansible/blob/devel/changelogs/CHANGELOG-v2.22.rst |
| 社区论坛（提问首选） | https://forum.ansible.com |

> **文档站小坑**：`docs.ansible.com/projects/ansible/latest/` 跟随最新开发版；要看某个固定版本文档用 `docs.ansible.com/projects/ansible-core/2.20/...` 或 `stable-2.22`。collections 的文档在 `projects/ansible/latest/collections/<ns>/<col>/<plugin>_module.html`。
