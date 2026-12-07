---
title: "Ansible（02）：清单 Inventory"
date: 2026-11-19T09:00:00+08:00
draft: false
description: "静态 INI/YAML、组与嵌套、变量文件规则、主机 pattern、magic 变量、动态清单插件与 add_host/group_by。"
tags: ["Ansible", "Inventory"]
series: "Ansible 知识体系"
---

> **本系列（Ansible 知识体系）**：[00 版本基线与知识地图](/posts/ansible-00-version-baseline/) · [01 架构、安装与配置](/posts/ansible-01-arch-install-config/) · [02 清单 Inventory](/posts/ansible-02-inventory/) · [03 Ad-Hoc 与高频模块速查](/posts/ansible-03-adhoc-modules/) · [04 Playbook 语法与关键字](/posts/ansible-04-playbook/) · [05 变量、Facts 与模板引擎](/posts/ansible-05-vars-facts-templating/) · [06 流程控制与错误处理](/posts/ansible-06-control-flow/) · [07 Roles、Collections 与 Vault](/posts/ansible-07-roles-collections-vault/) · [08 连接、提权、Windows 与性能调试](/posts/ansible-08-connection-become-debug/) · [09 版本演进、考点与易错点](/posts/ansible-09-versions-pitfalls/) · [10 自定义模块与插件开发](/posts/ansible-10-module-plugin-dev/) · [11 自测题库](/posts/ansible-11-exam-question-bank/)


---

## 1. 清单的三种来源

| 类型 | 形式 | 适用 |
|---|---|---|
| **静态清单** | INI / YAML / TOML 文件，或**目录**（目录下所有清单文件自动合并） | 机器固定、考试、小集群 |
| **动态清单** | inventory 插件（云 API / CMDB / K8s / VMware 实时拉取） | 弹性伸缩、机器频繁变化 |
| **运行时构造** | `add_host` / `group_by` 任务、`constructed` 插件 | playbook 内部临时分组 |

**多来源合并规则**：`inventory = ./inventory/prod`（目录）会把目录下所有清单合并；同一主机在多处出现，变量按优先级合并，**连接参数以最高优先级来源为准**。

```bash
ansible-playbook site.yml -i inv1.yml -i inv2.yml     # 多个 -i 也会合并
ansible-inventory --graph -i inventory/prod            # 验证合并结果
```

---

## 2. INI 格式（考试最常见）

```ini
# ===== 未分组主机（属于 all 和 ungrouped）=====
192.168.1.50
host1.example.com

# ===== 简单组 =====
[web]
node1
node2

# ===== 主机级连接变量（inline）=====
[db]
db1 ansible_host=10.0.1.11 ansible_port=2222 ansible_user=dba
db2 ansible_host=10.0.1.12 ansible_connection=local

# ===== 组级变量 =====
[web:vars]
ansible_user=devops
ansible_ssh_private_key_file=~/.ssh/id_ed25519
http_port=80
ntp_server=ntp.internal

# ===== 组嵌套（children）=====
[prod:children]
web
db

[stage:children]
web_stage

[web_stage]
stage-web1

# ===== 顶层 all 组变量 =====
[all:vars]
ansible_python_interpreter=/usr/bin/python3
env=unknown          # 会被子组的 env 覆盖

# ===== 范围写法（批量生成主机名）=====
[k8snode]
k8s-node[01:12]                # k8s-node01 .. k8s-node12
web-[a:f].example.com          # web-a .. web-f
10.0.[0:3].[1:254]             # IP 段也支持
```

**INI 坑**：
- `key=value` **不能加引号**（`ansible_user="devops"` 会把引号算进值里）
- 变量名**不能带 `-`**（用下划线）
- 组名必须合法（`force_valid_group_names = always` 可强制校验）
- `[group:vars]` 里的值是**字符串**，`http_port=80` 得到的是 `"80"`，不是整数 80

---

## 3. YAML 格式（生产推荐）

```yaml
all:
  vars:                              # 全局变量
    ansible_user: devops
    ansible_python_interpreter: /usr/bin/python3
    ntp_servers: [ntp1.internal, ntp2.internal]
  children:
    prod:
      vars:
        env: prod
      children:
        web:
          hosts:
            node1:
              ansible_host: 10.0.0.11
              http_port: 80
            node2:
              ansible_host: 10.0.0.12
              http_port: 8080
          vars:
            nginx_worker_processes: auto
        db:
          hosts:
            db1: {ansible_host: 10.0.1.11, ansible_port: 2222}
    stage:
      vars: {env: stage}
      children:
        web:
          hosts: {stage-web1: {ansible_host: 10.1.0.11}}
    ungrouped:
      hosts: {}
```

**YAML 格式三大坑（血泪）**：
1. **YAML 1.1 布尔陷阱**：`yes/no/on/off/true/false` 会被解析成布尔值。
   - `version: 1.10` → 变成浮点 `1.1`（**丢零！**）→ 必须写 `version: "1.10"`
   - `state: no` → 变成 `False` 而不是字符串
   - `country: NO`（挪威）→ `False`
2. **值是纯数字/版本号一律加引号**：`"8.04"`、`"1.20"`、`"0755"`（否则 0755 → 493）
3. **文件权限字符串必须加引号**：`mode: "0644"`（不加引号会变十进制 644，实际权限全错）

---

## 4. 组与变量文件体系

### 4.1 隐式组（永远存在）

| 组名 | 含义 |
|---|---|
| `all` | 所有主机 |
| `ungrouped` | 不属于任何自定义组的主机（**同时也在 all 里**） |

`ansible all -m ping` 会打所有机器，包括 ungrouped。

### 4.2 变量文件的四个位置与加载顺序

```text
inventory/
├── hosts.yml
├── group_vars/          ← 位置 A
│   ├── all.yml
│   ├── all/             ← 目录形式：目录下所有 yml/yaml/json 按文件名字母序加载
│   │   ├── 00-common.yml
│   │   └── vault.yml
│   ├── web.yml
│   └── web/
│       └── nginx.yml
└── host_vars/           ← 位置 B
    ├── node1.yml
    └── node1/
        └── disks.yml

playbooks/
├── site.yml
├── group_vars/          ← 位置 C（playbook 同级）
└── host_vars/           ← 位置 D（playbook 同级）
```

**加载优先级（低 → 高，摘自 22 级优先级表）**：
```text
inventory group_vars/all  (A)
  ↓ 被覆盖
playbook  group_vars/all  (C)
  ↓
inventory group_vars/<组>  (A)
  ↓
playbook  group_vars/<组>  (C)
  ↓
inventory host_vars/<主机> (B)
  ↓
playbook  host_vars/<主机> (D)
```

**要点**：
- **主机变量 > 组变量**
- **playbook 同级目录 > inventory 同级目录**（很多人不知道，导致改了半天不生效）
- 目录内**多文件按文件名字母序**加载，后者覆盖前者 → 用 `00-`/`10-`/`vault.yml` 之类前缀控制顺序
- 组变量的「组」按**组名**匹配，不是按路径；`group_vars/prod/` 只对 `prod` 组生效（`prod:children` 里的子组**不自动继承**，除非主机也在 prod 组内——实际上 children 关系会让子组主机成为 prod 组成员，所以会继承）
- **同级多组共享变量**：主机同属 web 和 prod 且两处都定义了同名变量 → **按加载顺序，最后加载的赢**，加载顺序不保证稳定 → **官方明确警告：不要在多个组里定义同名变量**

### 4.3 vault 文件与明文分离（生产标准做法）

```yaml
# group_vars/all/main.yml （明文，提交 git）
db_host: db1.internal
db_port: 5432

# group_vars/all/vault.yml （ansible-vault encrypt 加密，提交 git）
vault_db_password: "S3cr3t!"
vault_api_token: "ghp_xxx"

# group_vars/all/main.yml 里引用（明文变量指向 vault 变量）
db_password: "{{ vault_db_password }}"
```

**为什么这样分层**：任务里只写 `db_password`，不暴露「这是加密值」；重命名/换密钥时只改 vault 文件；`--diff` 时明文变量不会泄漏真实密码（因为 diff 显示的是 `{{ vault_db_password }}`）。

---

## 5. 连接变量（inventory 里最常用的变量）

| 变量 | 作用 | 示例 |
|---|---|---|
| `ansible_host` | 真实 IP/域名（清单名可以是别名） | `10.0.0.11` |
| `ansible_port` | 端口 | `2222` |
| `ansible_user` | SSH 用户 | `devops` |
| `ansible_password` | SSH 密码（**必须 vault**） | |
| `ansible_connection` | 连接插件 | `ssh`/`local`/`docker`/`winrm`/`network_cli`/`kubectl` |
| `ansible_ssh_private_key_file` | 私钥路径 | `~/.ssh/id_ed25519` |
| `ansible_ssh_common_args` | 附加 SSH 参数 | `-o ProxyJump=bastion` |
| `ansible_ssh_extra_args` | 仅 ssh 传输的额外参数 | |
| `ansible_sftp_extra_args` / `ansible_scp_extra_args` | | |
| `ansible_ssh_transfer_method` | 传输方式 | `sftp`/`scp`/`smart` |
| `ansible_pipelining` | 每主机开关 pipelining | `true` |
| `ansible_python_interpreter` | 远端 Python | `/usr/bin/python3`、`auto` |
| `ansible_shell_executable` | 远端 shell | `/bin/bash`（默认 `/bin/sh`） |
| `ansible_shell_type` | shell 类型 | `sh`/`csh`/`fish` |
| `ansible_become` / `_method` / `_user` / `_password` / `_flags` / `_exe` | 提权 | |
| `ansible_remote_tmp` | 远端临时目录 | `/var/tmp/.ansible` |
| `ansible_local_tmp` | 控制端临时目录 | |
| `ansible_facts` / `gather_facts` / `gather_subset` | facts 控制 | |
| `ansible_check_mode` / `ansible_diff_mode` | 模式 | |
| `ansible_verbosity` | 日志级别 | |
| `ansible_winrm_*` | Windows | `ansible_winrm_transport=ntlm`、`ansible_winrm_server_cert_validation=ignore` |
| `ansible_network_os` | 网络设备 | `cisco.ios.ios`、`arista.eos.eos` |
| `ansible_httpapi_*` / `ansible_netconf_*` | 网络设备 | |
| `ansible_docker_extra_args` | docker 连接 | |
| `ansible_module_compression` | 模块压缩 | |
| `ansible_timeout` | 连接超时 | |

**跳板机（ProxyJump）标准写法**：
```yaml
all:
  vars:
    ansible_user: devops
    ansible_ssh_common_args: >-
      -o ProxyCommand="ssh -W %h:%p -q bastion-user@203.0.113.10 -p 20080"
  children:
    internal:
      hosts:
        node1: {ansible_host: 172.16.100.11}
```
> `-o ProxyJump=user@bastion:20080` 更简洁（OpenSSH 7.3+），但 `%h:%p` 的 ProxyCommand 兼容性最好。

**localhost 的隐式行为**（考点）：
```yaml
- hosts: localhost          # 不需要 inventory 里定义
  # 自动 ansible_connection=local，不走 SSH，不需要 Python 推送
- hosts: all
  tasks:
    - delegate_to: localhost   # 等价于本地执行，比 local_action 更清晰
```
若清单里**显式**定义了 `localhost` 且没设 `ansible_connection: local`，它会尝试 SSH 到 localhost —— 常见意外。

---

## 6. 主机 Pattern（选中目标机器的语法）

### 6.1 语法全表

| Pattern | 含义 |
|---|---|
| `all` 或 `*` | 所有主机 |
| `web` | web 组所有主机 |
| `web,db` 或 `web:db` | 两组的并集 |
| `web:!stage` 或 `web:!stage-web1` | **差集**：web 中排除 stage（组或主机） |
| `web:&prod` | **交集**：同时在 web 和 prod |
| `web:!stage:&prod` | 组合运算，从左到右 |
| `~(web\|db).*` | **正则**匹配主机名（以 `~` 开头） |
| `web[0]` | 组内第 1 台（按清单顺序） |
| `web[0:2]` / `web[:2]` | 前 3 台 / 前 2 台 |
| `web[-1]` | 最后一台 |
| `web[1:]` | 除第 1 台外全部 |
| `*.example.com` | 通配符 |
| `10.0.0.*` | IP 通配 |

### 6.2 命令行限定

```bash
ansible 'web:!stage' -m ping            # ⚠️ 含 ! & * 等必须加引号，否则被 shell 吃掉
ansible-playbook site.yml --limit web   # -l，只跑这些主机
ansible-playbook site.yml -l 'web[0:2]' # 分批
ansible-playbook site.yml -l @site.retry # 只重跑上次失败的
ansible-playbook site.yml --list-hosts  # 先看会命中哪些，再真跑
```

**`--limit` 的坑**：
- `--limit` 会**过滤掉** play 里 `hosts:` 不匹配的主机，但 `hosts: all` + `--limit web` 结果就是 web
- **`run_once: true` 的任务在 `--limit` 后只会在 limit 集合的第一台上跑**
- `--limit` 对 `delegate_to: localhost` **无效**（localhost 不在清单里，不受 limit 影响）
- pattern 里带 `~` 正则时要 `--limit '~web\d+'`

---

## 7. Magic 变量（引擎注入的只读变量，**必背**）

### 7.1 与清单相关

| 变量 | 含义 | 示例值 |
|---|---|---|
| `inventory_hostname` | 清单里的主机名（**不是真实 hostname**） | `node1` |
| `inventory_hostname_short` | 第一个 `.` 之前的部分 | `node1` |
| `inventory_file` | 使用的清单文件路径 | `/home/devops/ops/inventory/prod/hosts.yml` |
| `inventory_dir` | 清单文件所在目录（inline 清单时为 None） | `/home/devops/ops/inventory/prod` |
| `groups` | 所有组字典：`{组名: [主机列表]}` | |
| `group_names` | 当前主机所属的所有组（列表） | `['web','prod','all']` |
| `hostvars` | 所有主机的变量字典，跨主机取值 | `hostvars['db1']['ansible_host']` |
| `ansible_play_hosts` | 本次 play 命中的所有主机（不受 batch 影响） | |
| `ansible_play_batch` | 当前 serial 批次里的主机 | |
| `ansible_play_name` | 当前 play 的 name | |
| `ansible_limit` | `--limit` 的值 | |
| `ansible_forks` | 并发数 | |
| `ansible_run_tags` / `ansible_skip_tags` | `--tags`/`--skip-tags` 的值 | |
| `ansible_check_mode` / `ansible_diff_mode` / `ansible_verbosity` | 运行模式 | |
| `ansible_version` | 版本字典 | `ansible_version.full`/`.major`/`.minor`/`.string`/`.rev` |
| `ansible_facts` | facts 字典 | `ansible_facts['distribution']` |
| `ansible_failed_task` / `ansible_failed_result` | **rescue 块里**失败的 task/result | |
| `ansible_role_name` / `ansible_role_path` / `role_name` / `role_path` | 当前角色信息 | |
| `ansible_parent_role_names` / `_paths` | 父角色链（角色调角色） | |
| `ansible_dependent_role_names` | 依赖的角色 | |
| `ansible_play_role_names` | 本 play 加载的角色 | |
| `ansible_loop` / `ansible_loop_var` / `ansible_index_var` | 循环上下文 | |
| `omit` | `default(omit)` 用的占位符 | |
| `environment` | 当前生效的环境变量字典 | |
| `playbook_dir` | playbook 所在目录（**不在 role 里时也可用**） | |

### 7.2 跨主机取值（高频实战）

```yaml
# 取另一台主机的 IP
- set_fact:
    db_ip: "{{ hostvars[groups['db'][0]].ansible_host }}"

# 取所有 web 节点的 IP 列表（做 upstream）
- set_fact:
    web_ips: "{{ groups['web'] | map('extract', hostvars, 'ansible_host') | list }}"

# 安全取（主机可能不存在）
- set_fact:
    x: "{{ hostvars.get('db1', {}).get('ansible_host', '127.0.0.1') }}"

# 判断当前主机在哪个组
- debug:
    msg: "我是主节点"
  when: inventory_hostname == groups['k8s_master'][0]
```

---

## 8. 动态清单（Dynamic Inventory）

### 8.1 三种形态

```bash
# ① 插件 + 配置文件（推荐）
# inventory/aws_ec2.yml  ← 文件名必须以 .yml/.yaml 结尾
plugin: amazon.aws.aws_ec2
regions: [cn-north-1]
filters:
  tag:Env: prod
keyed_groups:
  - key: tags.Role
    prefix: role
    separator: "_"
compose:
  ansible_host: private_ip_address
hostname_precedence: [private_dns_name, ip_address]
groups:
  web: "'web' in tags.Role"
strict: false
cache: true
cache_plugin: jsonfile
cache_timeout: 300

# ② 老的脚本式（已弃用，仅兼容）
# inventory/my_cmdb.py  需实现 --list 和 --host <name>，输出 JSON
chmod +x inventory/my_cmdb.py
ansible-inventory -i inventory/my_cmdb.py --list

# ③ constructed 插件（基于已有清单二次加工，不改原清单）
plugin: ansible.builtin.constructed
strict: false
groups:
  gpu_nodes: "'gpu' in groups and ansible_facts['processor_count'] > 32"
compose:
  node_role: "'master' if inventory_hostname.startswith('m-') else 'worker'"
keyed_groups:
  - key: ansible_facts['os_family']
    prefix: os
```

### 8.2 `[inventory] enable_plugins` 顺序很重要

```ini
[inventory]
enable_plugins = host_list, script, auto, yaml, ini, toml, constructed
```
- `auto` 插件负责识别 `plugin:` 开头的文件并转交给正确的插件
- 顺序决定尝试解析的顺序
- **`unparsed_is_failed = True`** 建议生产开启：清单没被任何插件识别时直接报错，而不是静默当成空清单（这个 bug 能让你把操作打到错误的机器集合上）

### 8.3 常用动态清单插件

| 来源 | 插件 |
|---|---|
| `ansible.builtin` | `host_list`、`script`、`auto`、`yaml`、`ini`、`toml`、`constructed` |
| `amazon.aws` | `aws_ec2`、`aws_rds`、`aws_ssm` |
| `community.vmware` | `vmware_vm_inventory` |
| `kubernetes.core` | `k8s` |
| `openstack.cloud` | `inventory` |
| `azure.azcollection` | `azure_rm` |
| `community.libvirt` | `libvirt` |
| `netbox.netbox` | `nb_inventory`（CMDB 场景最常用） |
| `community.general` | `proxmox`、`lxc`、`docker_swarm`、`kubectl`? |

---

## 9. 运行时构造清单

### 9.1 `add_host`（把新机器加进内存清单）

```yaml
- hosts: localhost
  gather_facts: false
  tasks:
    - name: 创建云主机后把它加入清单
      ansible.builtin.add_host:
        name: "{{ new_ip }}"
        groups: [web, just_created]
        ansible_host: "{{ new_ip }}"
        ansible_user: root
        http_port: 8080

- hosts: just_created        # 下一个 play 就能用了
  tasks:
    - ansible.builtin.debug: {msg: "初始化 {{ inventory_hostname }}"}
```

**注意**：`add_host` 只影响**当前运行**的内存清单；`run_once` 或 `delegate_to: localhost` 加一次即可对全局生效，但**幂等性/去重要自己管**。

### 9.2 `group_by`（按 fact 动态分组）

```yaml
- hosts: all
  tasks:
    - name: 按发行版分组
      ansible.builtin.group_by:
        key: "os_{{ ansible_facts['distribution'] | regex_replace('\\W','_') }}"
    - name: 按角色标签分组
      ansible.builtin.group_by:
        key: "role_{{ node_role }}"

- hosts: os_CentOS
  tasks: [{ansible.builtin.debug: {msg: "CentOS 机器"}}]

- hosts: role_master
  tasks: [...]
```

**坑**：`group_by` 创建的组**只在当前 playbook 运行内有效**，`ansible-inventory` 看不到；`group_by` 任务本身必须执行到（不能被 tags 跳过），否则后续 play 找不到组。

---

## 10. 清单调试 SOP

```bash
# 1) 图结构：组嵌套关系一眼看清
ansible-inventory --graph
# @all:
#   |--@prod:
#   |  |--@web:
#   |  |  |--node1
#   |  |  |--node2
#   |--@ungrouped:

# 2) 带变量的图
ansible-inventory --graph --vars

# 3) 全量 JSON / YAML
ansible-inventory --list
ansible-inventory --list --yaml
ansible-inventory --list --toml

# 4) 单台主机的最终变量（排查变量覆盖的黄金命令）
ansible-inventory --host node1
ansible-inventory --host node1 -i inventory/prod --yaml

# 5) 从主机视角看（含 facts）
ansible node1 -m debug -a "var=hostvars[inventory_hostname]"

# 6) 看某个变量在哪些地方被定义
grep -rn "http_port" inventory/ group_vars/ host_vars/ roles/ playbooks/

# 7) 确认 pattern 命中范围
ansible 'web:!stage' --list-hosts
ansible-playbook site.yml --list-hosts -l 'web[0:1]'
```

### 10.1 清单常见坑清单

| 现象 | 原因 | 解法 |
|---|---|---|
| 变量改了不生效 | 改的是 inventory/group_vars，但 playbook 同级也有一份，后者赢 | `ansible-inventory --host X` 核对；只在一处定义 |
| `version: 1.10` 变成 `1.1` | YAML 1.1 浮点解析 | 加引号 `"1.10"` |
| `mode: 0644` 权限错乱 | YAML 当成八进制数 → 420 | 写 `mode: "0644"` |
| `state: no` 不工作 | YAML 布尔 → `False` | 写 `state: "no"` 或用 `absent` |
| 组名带 `-` 报错 | 变量名/组名字符限制 | 用 `_`，或设 `force_valid_group_names` |
| pattern 在 shell 里被展开 | `*`、`!`、`&`、`[]` 被 shell 解释 | **单引号包裹** |
| `--limit` 后 `run_once` 任务少跑 | limit 缩小了主机集 | 理解语义，或改用 `delegate_to: localhost` |
| localhost 尝试走 SSH | 清单里显式定义了 localhost | 加 `ansible_connection: local` |
| 动态清单返回空但没报错 | `auto` 插件没启用/文件名后缀不对/strict=false 静默 | `enable_plugins` 加 `auto`；`unparsed_is_failed=True` |
| 同主机在多清单中变量混乱 | 合并顺序不确定 | 一台机器只在一处定义 |
| Windows 主机被 `all` 命中后 Linux 任务报错 | 混合清单 | 用组区分 + `hosts:` 精确指定，别用 `all` |

---

## 11. 实战清单片段（可直接抄）

### 11.1 多环境标准结构

```yaml
# inventory/hosts.yml  — 用 children 组织环境
all:
  vars:
    ansible_user: devops
    ansible_become: true
    ansible_python_interpreter: /usr/bin/python3
  children:
    prod:
      vars: {env_name: prod, log_level: warn}
      children:
        prod_k8s:
          children:
            prod_master:
              hosts: {p-m1: {ansible_host: 10.0.10.11}, p-m2: {ansible_host: 10.0.10.12}, p-m3: {ansible_host: 10.0.10.13}}
            prod_worker:
              hosts: {p-w1: {ansible_host: 10.0.10.21}, p-w2: {ansible_host: 10.0.10.22}}
            prod_gpu:
              hosts: {p-g1: {ansible_host: 10.0.10.31, gpu_model: A100, gpu_count: 8}}
    stage:
      vars: {env_name: stage, log_level: debug}
      hosts: {s-m1: {ansible_host: 10.1.10.11}, s-w1: {ansible_host: 10.1.10.21}}
```

```bash
ansible-playbook k8s.yml -l prod_master       # 只操作生产 master
ansible 'prod_gpu' -m ping                    # 只探 GPU 节点
```

### 11.2 通过跳板机批量纳管

```yaml
# inventory/hosts.yml
all:
  vars:
    ansible_user: root
    ansible_ssh_common_args: '-o ProxyJump=ops@203.0.113.10:20080 -o StrictHostKeyChecking=no'
    ansible_python_interpreter: /usr/bin/python3
  hosts:
    loongson1: {ansible_host: 172.16.5.11}
    loongson2: {ansible_host: 172.16.5.12}
```

### 11.3 K8s 场景：用清单描述集群拓扑 + facts 驱动

```yaml
# group_vars/prod_k8s/all.yml
k8s_version: "1.30.4"              # ← 必须加引号
cri: containerd
pod_cidr: 10.244.0.0/16
svc_cidr: 10.96.0.0/12
master_nodes: "{{ groups['prod_master'] }}"
worker_nodes: "{{ groups['prod_worker'] | default([]) }}"
etcd_members: "{{ groups['prod_master'] }}"
haproxy_vip: 10.0.10.9
```

```yaml
# tasks 里按角色分发
- name: 只在 master 上初始化
  ansible.builtin.include_tasks: init_master.yml
  when: inventory_hostname in groups['prod_master']

- name: 所有节点通用前置
  ansible.builtin.include_tasks: node_common.yml
```
