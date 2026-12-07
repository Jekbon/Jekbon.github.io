---
title: "Ansible（05）：变量、Facts 与模板引擎"
date: 2026-11-22T09:00:00+08:00
draft: false
description: "22 级变量优先级、facts 全套与缓存、register、Jinja2 filter/lookup/test 大全、2.19+ 模板引擎重大变更与转义。"
tags: ["Ansible", "Jinja2", "变量"]
series: "Ansible 知识体系"
---

> **本系列（Ansible 知识体系）**：[00 版本基线与知识地图](/posts/ansible-00-version-baseline/) · [01 架构、安装与配置](/posts/ansible-01-arch-install-config/) · [02 清单 Inventory](/posts/ansible-02-inventory/) · [03 Ad-Hoc 与高频模块速查](/posts/ansible-03-adhoc-modules/) · [04 Playbook 语法与关键字](/posts/ansible-04-playbook/) · [05 变量、Facts 与模板引擎](/posts/ansible-05-vars-facts-templating/) · [06 流程控制与错误处理](/posts/ansible-06-control-flow/) · [07 Roles、Collections 与 Vault](/posts/ansible-07-roles-collections-vault/) · [08 连接、提权、Windows 与性能调试](/posts/ansible-08-connection-become-debug/) · [09 版本演进、考点与易错点](/posts/ansible-09-versions-pitfalls/) · [10 自定义模块与插件开发](/posts/ansible-10-module-plugin-dev/) · [11 自测题库](/posts/ansible-11-exam-question-bank/)


---

## 1. 变量命名与作用域

### 1.1 命名规则

- 只能包含 **字母、数字、下划线**，必须以字母开头
- **不能用 `-`、`.`、空格**（`http-port` ❌ → `http_port` ✅）
- 不能与 **magic 变量**、**Python 关键字**、**facts 名**冲突
- 大小写敏感
- 访问含特殊字符的键：`vars['key-with-dash']`、`hostvars['node-1']`

### 1.2 三种作用域

| 作用域 | 来源 | 生命周期 |
|---|---|---|
| **Global（全局）** | 命令行 `-e`、环境变量、ansible.cfg | 整个运行 |
| **Play（剧本）** | play 的 `vars`/`vars_files`/`vars_prompt`、role defaults/vars、`include_vars`、block/task vars | 当前 play（task/block vars 更短） |
| **Host（主机）** | inventory 变量、facts、`set_fact`、`register` | 当前主机的后续任务 |

---

## 2. 变量优先级 22 级（**必背，考点第一名**）

来源：官方 [Using variables](https://docs.ansible.com/projects/ansible/latest/playbook_guide/playbooks_variables.html)。**从小到大，后面的覆盖前面的**：

| # | 来源 | 说明 |
|---|---|---|
| 1 | 命令行值（如 `-u my_user`） | 严格说这不是变量，是连接参数 |
| 2 | **role defaults**（`roles/x/defaults/main.yml`） | **最低优先级**，最容易被覆盖 → 适合放「可被环境覆盖的默认值」 |
| 3 | inventory 文件或脚本里的 **group vars** | `[web:vars]` / `all: vars:` |
| 4 | inventory 目录下 **group_vars/all** | |
| 5 | playbook 目录下 **group_vars/all** | |
| 6 | inventory 目录下 **group_vars/\<组\>** | |
| 7 | playbook 目录下 **group_vars/\<组\>** | |
| 8 | inventory 文件或脚本里的 **host vars** | `node1 ansible_x=1` |
| 9 | inventory 目录下 **host_vars/\<主机\>** | |
| 10 | playbook 目录下 **host_vars/\<主机\>** | |
| 11 | **host facts / 缓存的 set_facts** | |
| 12 | **play vars** | |
| 13 | **play vars_prompt** | |
| 14 | **play vars_files** | |
| 15 | **role vars**（`roles/x/vars/main.yml`） | 比 play vars **高**！ |
| 16 | **block vars**（仅块内任务） | |
| 17 | **task vars**（仅该任务） | |
| 18 | **include_vars** | |
| 19 | **register 变量 / set_fact** | 高于 role vars |
| 20 | **role 参数 / include_role 参数** | `roles: [{role: x, vars: {...}}]` |
| 21 | **include 参数** | `include_tasks: {file: x, vars: {...}}`? 实际是 `include_tasks: x.yml` + `vars:` |
| 22 | **extra vars（`-e` / `--extra-vars`）** | **永远赢**，无法被任何东西覆盖 |

### 2.1 关键推论（考试与实战都爱考）

1. **role defaults（#2）< role vars（#15）** → 同一个 role 里，`vars/main.yml` 会压过 play vars，`defaults/main.yml` 不会
   - **最佳实践**：role 的「可调参数」放 `defaults`，「role 内部固定值」放 `vars`
2. **play vars（#12）< role vars（#15）** → 想从 play 覆盖 role 的值，必须走 **role 参数（#20）** 或 **extra vars（#22）**，改 play vars 没用！
   ```yaml
   roles:
     - role: nginx
       vars: {nginx_port: 8080}      # ✅ 第 20 级，能覆盖 role vars
   # 而这样不行：
   vars: {nginx_port: 8080}          # ❌ 第 12 级，被 role vars（15）覆盖
   ```
3. **extra vars（#22）无法被覆盖** → 慎用；用了之后 role/play 里的 `default()` 全部失效
4. **`set_fact`/`register`（#19）高于 play vars** → 循环里 set_fact 会「粘住」，后续 play 也看得到（主机级作用域）
5. **inventory host_vars（#9/#10）高于 group_vars** → 想给单机特例就用 host_vars
6. **playbook 目录的 group_vars 高于 inventory 目录的** → 这是最常踩的坑
7. **同级冲突**：同一层里定义两次 → **后定义的赢**；多个组定义同名变量 → **最后加载的赢，且加载顺序不稳定**（官方明确警告：一个变量只在一处定义）

### 2.2 `hash_behavior`

```ini
[defaults]
hash_behavior = replace    # 默认：字典整体替换
# hash_behavior = merge    # 字典深度合并
```
**官方不推荐 merge**：它是全局的，影响所有字典合并行为，容易出诡异 bug。需要合并用 `combine` filter：
```yaml
base: {a: 1, b: {x: 1}}
override: {b: {y: 2}, c: 3}
merged: "{{ base | combine(override, recursive=true) }}"
# → {a: 1, b: {x: 1, y: 2}, c: 3}
```

### 2.3 变量与配置/关键字的冲突

同一个行为参数可能同时存在为：**变量**（`ansible_become_user`）、**配置项**（`become_user` in cfg）、**CLI 选项**（`--become-user`）、**playbook 关键字**（`become_user`）。
→ **变量的优先级最高**，会覆盖其他三者。

---

## 3. 变量定义的所有位置（速查）

```yaml
# ① inventory inline
node1 ansible_http_port=8080

# ② inventory group_vars / host_vars（文件或目录）
# inventory/group_vars/web.yml
http_port: 80

# ③ play vars
- hosts: web
  vars:
    http_port: 80
    users:
      - {name: alice, groups: [wheel]}
      - {name: bob, groups: []}
    config:
      server: {listen: 80, root: /var/www}

# ④ vars_files
  vars_files: [vars/common.yml, "vars/{{ env }}.yml"]

# ⑤ vars_prompt（交互式）

# ⑥ role defaults / vars

# ⑦ include_vars（运行时加载）

# ⑧ set_fact（运行时计算）
- set_fact: {now: "{{ ansible_date_time.iso8601 }}"}

# ⑨ register（任务输出）

# ⑩ extra vars（命令行，最高优先级）
#    -e 'a=1 b=2'
#    -e '{"a":1,"b":[2,3]}'          ← JSON 形式，复杂结构必须用这个
#    -e @vars/prod.yml               ← 从文件
#    -e @vault.yml --ask-vault-pass

# ⑪ add_host（新主机的变量）
# ⑫ module_defaults（不是变量，是模块默认参数）
# ⑬ environment（是变量也是环境变量）
```

### 3.1 YAML 数据结构写法（三种等价形式）

```yaml
# 字典
config:
  key1: value1
  key2: value2
# 或
config: {key1: value1, key2: value2}
# 或（JSON 字符串，会被自动解析）
config: '{"key1": "value1"}'

# 列表
ports:
  - 80
  - 443
# 或
ports: [80, 443]

# 嵌套
servers:
  - name: web1
    ip: 10.0.0.1
    tags: [prod, web]
    disks:
      - {dev: /dev/sdb, size: 100G}
```

**取值方式**：
```yaml
"{{ config.key1 }}"
"{{ config['key1'] }}"
"{{ servers[0].name }}"
"{{ servers | map(attribute='name') | list }}"
"{{ servers[0].disks[0].size }}"
"{{ config.get('missing', 'default') }}"        # ⚠️ Jinja2 里 dict 没有 .get()？有的，可以用
"{{ config['missing'] | default('fallback') }}"  # ✅ 推荐
```

---

## 4. Facts（事实）

### 4.1 收集控制

```yaml
- hosts: all
  gather_facts: true              # false 可大幅提速（但 ansible_facts 为空）
  gather_subset:                  # 只收集需要的子集
    - '!all'
    - min                         # 基础：distribution, os_family, arch, python...
    - hardware                    # CPU/内存/磁盘
    - network                     # 网卡/IP/路由
    - virtual                     # 虚拟化类型
    - local                       # /etc/ansible/facts.d 自定义 fact
  gather_timeout: 10
  fact_path: /etc/ansible/facts.d
```

```bash
ansible all -m setup                                      # 全量
ansible all -m setup -a 'gather_subset=!all,min'          # 最小集
ansible all -m setup -a 'filter=ansible_*ipv4*'           # 按名过滤
ansible all -m setup -a 'filter=ansible_distribution'
ansible node1 -m setup --tree /tmp/facts/                 # 落盘
```

### 4.2 常用 facts 键速查

> ⚠️ **`inject_facts_as_vars` 默认为 True 时**，可以直接写 `ansible_distribution`；**2.24 起默认改为 False**，届时**必须**写 `ansible_facts['distribution']`。**现在就应该统一用 `ansible_facts['x']` 写法**（去掉前缀 `ansible_`）。

| 类别 | 键（在 `ansible_facts` 下） |
|---|---|
| 系统 | `distribution`、`distribution_major_version`、`distribution_version`、`distribution_release`、`os_family`（RedHat/Debian/Suse）、`system`（Linux）、`kernel`、`kernel_version`、`architecture`、`machine`、`processor`、`processor_count`、`processor_vcpus`、`processor_cores`、`processor_threads_per_core` |
| 主机 | `hostname`、`nodename`、`fqdn`、`domain`、`effective_hostname`、`machine_id`、`product_name`、`product_serial`、`bios_version`、`vendor` |
| 内存 | `memtotal_mb`、`memfree_mb`、`swaptotal_mb`、`swapfree_mb`、`memorystate`? |
| 时间 | `date_time.date`、`.time`、`.epoch`、`.iso8601`、`.tz`、`.year`、`.hour`、`.weekday` |
| 网络 | `default_ipv4.address`、`.gateway`、`.interface`、`.macaddress`、`.netmask`、`interfaces`（列表）、`all_ipv4_addresses`、`dns.nameservers`、`hostname`、`fqdn`、`eth0.ipv4.address` |
| 磁盘 | `mounts`（列表，含 mount/device/fstype/size_total/size_available）、`devices`、`lsblk`? |
| 用户 | `user_id`、`user_uid`、`user_gid`、`user_shell`、`user_dir`、`user_gecos`、`effective_uid`、`effective_gid`、`env`（环境变量字典） |
| Python | `python.version`、`.executable`、`.has_ssl`、`python_version` |
| 虚拟化 | `virtualization_type`（kvm/vmware/docker/lxc/none）、`virtualization_role`（guest/host）、`is_chroot`、`container`? |
| SELinux | `selinux.status`（enabled/disabled）、`.mode`（enforcing/permissive）、`.policyvers` |
| SSH host key | `ssh_host_key_rsa_public`、`ssh_host_key_ecdsa_public`、`ssh_host_key_ed25519_public` |
| 服务管理 | `service_mgr`（systemd/upstart/sysvinit） |
| 其他 | `cmd`、`pkg_mgr`（yum/dnf/apt）、`fips`、`lvm.vgs/lvs/pvs`、`apparmor.status`、`caps`、`discovered_interpreter_python`、`local`（自定义 facts）、`processor`、`uptime_seconds`? |

### 4.3 自定义 facts（`/etc/ansible/facts.d/`）

```bash
# ① INI 格式：/etc/ansible/facts.d/app.fact
[general]
version = 1.2.3
env = prod

# ② JSON 格式：/etc/ansible/facts.d/db.fact
{"cluster": {"name": "pg-main", "role": "primary"}}

# ③ 可执行脚本（必须可执行 + 输出 JSON）：/etc/ansible/facts.d/gpu.fact
#!/bin/bash
echo "{\"count\": $(nvidia-smi -L | wc -l)}"
```
访问：
```yaml
"{{ ansible_facts['ansible_local']['app']['general']['version'] }}"
"{{ ansible_facts['ansible_local']['db']['cluster']['role'] }}"
```
**要求**：`gather_subset` 必须包含 `local`（`all` 默认包含）；文件名后缀必须是 `.fact`；脚本要有执行权限。

**用 Ansible 下发 facts.d**：
```yaml
- name: 确保 facts.d 目录存在
  ansible.builtin.file: {path: /etc/ansible/facts.d, state: directory, mode: "0755"}
- name: 下发自定义 fact
  ansible.builtin.copy: {src: files/app.fact, dest: /etc/ansible/facts.d/app.fact, mode: "0644"}
- name: 重新加载 facts（否则本次运行看不到）
  ansible.builtin.setup:
```

### 4.4 Fact 缓存

```ini
[defaults]
gathering = smart                  # ⭐ 必须是 smart 才用缓存；implicit 每次都收集
fact_caching = jsonfile            # jsonfile / redis / memcached
fact_caching_connection = /tmp/ansible_fact_cache
fact_caching_timeout = 3600        # 秒，默认 86400
fact_caching_prefix = ansible_facts_
```

```yaml
# redis 示例
fact_caching = redis
fact_caching_connection = localhost:6379:0
fact_caching_timeout = 86400
```

```bash
ansible-playbook site.yml --flush-cache     # 忽略缓存，强制重收
```
```yaml
- ansible.builtin.meta: clear_facts          # 清空某主机的 facts
```

**坑**：
- `gathering: implicit`（默认）+ `fact_caching` → **缓存不生效**！必须 `smart`
- 缓存过期前的机器变更（换 IP、改 hostname）看不到 → `--flush-cache`
- `redis` 缓存需要控制节点装 `redis-py`
- jsonfile 缓存目录权限要能写，**多用户共享时要注意泄漏**（缓存文件是明文，可能含敏感 fact）→ 目录权限 700

### 4.5 facts 的性能与技巧

```yaml
# ① 大部分 play 不需要 facts
- hosts: all
  gather_facts: false
  tasks:
    - ansible.builtin.systemd: {name: nginx, state: restarted}

# ② 只在需要时收一次，然后广播（run_once + delegate）
- hosts: all
  gather_facts: false
  tasks:
    - name: 收集一次集群信息
      ansible.builtin.setup: {gather_subset: ['!all','min']}
      run_once: true
      delegate_to: "{{ groups['all'][0] }}"

# ③ 只收需要的 subset
  gather_subset: ['!all', 'min', 'network']

# ④ facts 太多刷屏 → filter
- ansible.builtin.setup: {filter: 'ansible_*mounts*'}
```

---

## 5. `register` 与任务输出

```yaml
- name: 执行命令并保存结果
  ansible.builtin.command: cat /etc/redhat-release
  register: release
  changed_when: false

- ansible.builtin.debug:
    msg: "{{ release.stdout }}"

- name: 循环时的 register
  ansible.builtin.command: "echo {{ item }}"
  loop: [a, b, c]
  register: loop_result

- ansible.builtin.debug:
    var: loop_result.results            # ← 列表！每个元素是一个 item 的结果
- ansible.builtin.assert:
    that:
      - loop_result.results | length == 3
      - loop_result.results[0].stdout == 'a'
      - loop_result.results | map(attribute='stdout') | list == ['a','b','c']
      - loop_result.results | selectattr('changed') | list | length == 3
```

### 5.1 结果测试（Jinja2 test）

| 测试 | 等价 |
|---|---|
| `result is succeeded` / `is success` / `is successful` | `result.failed == false and result.skipped != true` |
| `result is failed` | |
| `result is skipped` | |
| `result is changed` | |

```yaml
- until: job_result is succeeded
  retries: 5
- when: r is failed or r is skipped
- failed_when: r is changed      # 少见但合法
```

### 5.2 `register` vs `set_fact`

| | `register` | `set_fact` |
|---|---|---|
| 来源 | 任务返回值 | 表达式计算 |
| 作用域 | 主机级 | 主机级 |
| 优先级 | 19 | 19 |
| 能否 cacheable | ❌ | ✅（`cacheable: true` 写入 fact 缓存，**跨 play 保留**） |
| 循环 | 得到 `results` 列表 | 逐个覆盖（需要自己累积） |

**跨 play 传递变量的正确姿势**：
```yaml
- hosts: builder
  tasks:
    - command: cat /opt/artifact.sha256
      register: sha
      changed_when: false
    - set_fact:
        artifact_sha: "{{ sha.stdout | trim }}"
        cacheable: true              # ⭐ 才能在下一个 play 通过 hostvars 读到

- hosts: deployers
  tasks:
    - debug:
        msg: "{{ hostvars[groups['builder'][0]].artifact_sha }}"
```
> 注意：不加 `cacheable: true` 时，`set_fact` 的值在**同一次运行内**通过 `hostvars` 也能读到（因为 hostvars 是内存态）。`cacheable: true` 的作用是写进 **fact 缓存**，让**下次运行**也能用。

### 5.3 Register Projections（core 2.20 新特性）

2.20 引入了「注册投影」，允许**只注册任务结果的部分字段**，减少内存占用（大 `results` 列表场景明显）：
```yaml
- name: 只保留需要的字段
  ansible.builtin.command: "{{ item }}"
  loop: "{{ big_list }}"
  register: out
  # 具体语法随版本，参考 ansible-doc / 2.20 release notes
```
> 版本敏感：这是 2.20 的新能力，细节以 `ansible-doc` 和官方 2.20 release notes 为准；2.19 及以前没有。

---

## 6. Jinja2 模板基础

### 6.1 三种标记

| 标记 | 用途 | 示例 |
|---|---|---|
| `{{ ... }}` | 表达式/变量输出 | `{{ http_port }}` |
| `{% ... %}` | 语句/控制流 | `{% if x %}...{% endif %}` |
| `{# ... #}` | 注释（**不会出现在输出里**） | `{# 这是注释 #}` |
| YAML `#` | 注释（模板层面不可见） | |

**空白控制**（写配置文件必备）：
```jinja
{%- if x -%}     ← 去掉前后的空白/换行
{{- value -}}
```

### 6.2 控制结构

```jinja
{# if / elif / else #}
{% if ansible_facts['os_family'] == 'RedHat' %}
  dnf
{% elif ansible_facts['os_family'] == 'Debian' %}
  apt
{% else %}
  unknown
{% endif %}

{# for + loop 变量 #}
{% for s in servers %}
server {{ s.name }} {{ s.ip }}        {# loop.index(从1) loop.index0 loop.first loop.last loop.length loop.revindex #}
{% endfor %}

{% for k, v in config.items() %}
{{ k }}={{ v }}
{% endfor %}

{% for i in range(1, 4) %}node{{ i }}{% endfor %}

{# 循环里的条件 #}
{% for item in list if item.enabled %}...{% endfor %}

{# set（模板内局部变量）#}
{% set full_name = first ~ '-' ~ last %}
{% set ns = namespace(count=0) %}          {# ⭐ 循环内累加必须用 namespace #}
{% for x in items %}{% set ns.count = ns.count + 1 %}{% endfor %}
{{ ns.count }}

{# filter block #}
{% filter upper %}this becomes uppercase{% endfilter %}

{# macro（可复用片段）#}
{% macro listen_block(port) -%}
listen {{ port }};
{%- endmacro %}
{{ listen_block(80) }}

{# raw：完全不解析 #}
{% raw %}{{ this.is.not.templated }}{% endraw %}

{# 字符串拼接用 ~ 而不是 + #}
{{ 'v' ~ version ~ '-build' ~ build }}
```

**Jinja2 坑**：
- 循环里 `{% set count = count + 1 %}` **无效**（作用域隔离）→ 用 `namespace`
- `+` 对字符串可能报类型错 → 用 `~` 拼接
- `{% if x %}` 中 `x` 是字符串 `"false"` → **真值**！要用 `x | bool`
- 空列表/空字符串/None/0 → 假值
- 模板里访问不存在的属性 → 报错；用 `default()` 或 `.get()`

### 6.3 转义（让 Ansible 不去模板化）

```yaml
# ① YAML 标签 !unsafe（推荐）
- copy:
    content: !unsafe "{{ 这不会被模板化 }}"
    dest: /tmp/x

# ② Jinja2 raw 块（模板文件里）
{% raw %}
${SHELL_VAR}   {{ vue_interpolation }}
{% endraw %}

# ③ 双花括号转义
- debug: {msg: "{{ '{{' }} not a template {{ '}}' }}"}
- debug: {msg: "{{ '{{ vue_var }}' }}"}

# ④ 变量拼接
- set_fact: {literal: "{{ '{' }}% raw %{{ '}' }}"}
```

> **2.19+ 变化**：信任模型反转后，来自 lookup / inventory plugin 的字符串**默认不可信**，不会被二次模板化。`!unsafe` 仍然有效，但很多以前必须加 `!unsafe` 的场景现在天然安全了（反之，以前能工作的「模板套模板」现在**不工作**了，见第 8 节）。

---

## 7. Filter / Test / Lookup 大全

### 7.1 高频 Filter（按用途分类）

#### 默认值与强制
| Filter | 作用 |
|---|---|
| `default(v)` / `d(v)` | 未定义时用 v；**加第二参数 `true` 时，空串/false 也用默认值** |
| `mandatory` | 未定义则报错（强制必填） |
| `omit` | 配合 `default(omit)` 表示「不传这个参数」 |

```yaml
dest: "{{ target | default('/tmp/x') }}"
dest: "{{ target | default('/tmp/x', true) }}"      # 空串也走默认
port: "{{ p | default(omit) }}"                      # p 未定义则不传 port 参数
name: "{{ n | mandatory }}"                          # n 必须有
```

#### 类型转换
`bool`、`int(default=0, base=10)`、`float(default=0.0)`、`string`、`list`、`first`、`last`、`to_json`、`to_nice_json(indent=4)`、`from_json`、`to_yaml`、`to_nice_yaml`、`from_yaml`、`from_yaml_all`、`to_yaml_all`、`dict`、`items2dict`、`dict2items`

```yaml
count: "{{ '8' | int }}"                  # → 8（整数）
enabled: "{{ 'yes' | bool }}"             # → True（2.19+ 严格化，见第 8 节）
data: "{{ my_dict | to_nice_json }}"
cfg: "{{ lookup('file','x.json') | from_json }}"
list_of_dicts: "{{ my_dict | dict2items }}"        # → [{key: k, value: v}, ...]
my_dict2: "{{ list_of_dicts | items2dict }}"       # 反向（默认 key_name='key', value_name='value'）
```

#### 列表/集合操作
`map`、`select`、`reject`、`selectattr`、`rejectattr`、`attr`、`unique`、`sort`、`reverse`、`flatten`、`zip`、`zip_longest`、`join`、`split`、`difference`、`intersect`、`union`、`symmetric_difference`、`min`、`max`、`sum`、`random`、`shuffle`、`length`/`count`、`first`、`last`、`list`、`batch`?（`|batch(3)` 分批，Jinja2 内置）、`slice`、`groupby`

```yaml
names: "{{ users | map(attribute='name') | list }}"           # ⭐ 必须加 | list
active: "{{ users | selectattr('enabled') | list }}"
admins: "{{ users | selectattr('groups', 'contains', 'wheel') | list }}"
big: "{{ servers | rejectattr('size', 'lt', 100) | list }}"
ips: "{{ groups['web'] | map('extract', hostvars, ['ansible_host']) | list }}"
uniq: "{{ list1 | union(list2) | unique | sort }}"
common: "{{ a | intersect(b) }}"
extra: "{{ a | difference(b) }}"
flat: "{{ [[1,2],[3,[4]]] | flatten }}"           # → [1,2,3,4]
flat1: "{{ [[1,2],[3]] | flatten(levels=1) }}"
csv: "{{ names | join(',') }}"
parts: "{{ 'a,b,c' | split(',') }}"               # 2.11+
batches: "{{ hosts | batch(3) | list }}"          # 每 3 个一组
total: "{{ sizes | sum }}"
picked: "{{ list | random }}"
sorted_by_name: "{{ users | sort(attribute='name') }}"
grouped: "{{ items | groupby('category') }}"
```

**`selectattr` 的比较运算符**：`==`/`eq`、`!=`、`>`/`gt`、`>=`/`ge`、`<`/`lt`、`<=`/`le`、`in`、`contains`、`match`、`search`、`regex`、`divisibleby`、`defined`、`undefined`、`none`、`string`、`number`、`sequence`、`mapping`、`even`、`odd`、`true`、`false`、`iterable`、`callable`、`sameas`、`version`

#### 字符串处理
`lower`、`upper`、`capitalize`、`title`、`trim`、`replace`、`regex_replace`、`regex_search`、`regex_findall`、`regex_escape`、`regex_sub`?、`match`、`search`、`truncate`、`wordwrap`、`indent(width, first=false, blank=false)`、`split`、`list`、`string`、`b64encode`、`b64decode`、`urlencode`、`quote`、`expanduser`、`basename`、`dirname`、`realpath`、`relpath`、`path_join`、`splitext`、`checksum`、`md5`、`sha1`、`hash`、`password_hash`、`human_to_bytes`、`bytes_to_human`、`human_readable`、`to_uuid`、`mandatory`、`combine`、`urlsplit`、`version`、`mandatory`、`ansible.builtin.path_join`

```yaml
safe_name: "{{ hostname | regex_replace('[^a-zA-Z0-9-]', '-') }}"
major: "{{ '1.20.4' | regex_search('^(\\d+)') }}"           # → '1'
found: "{{ log | regex_search('error (?P<code>\\d+)', '\\g<code>') }}"
all: "{{ text | regex_findall('\\d+') }}"
b64: "{{ 'secret' | b64encode }}"                            # → c2VjcmV0
pw: "{{ vault_pw | password_hash('sha512', 65534 | random(seed=inventory_hostname) | string) }}"
path: "{{ [base_dir, 'sub', 'file.txt'] | path_join }}"      # → /base/sub/file.txt
size: "{{ '1.5G' | human_to_bytes }}"                        # → 1610612736
human: "{{ 1610612736 | human_readable }}"                   # → 1.50 GB
url: "{{ 'https://u:p@h:8080/path?q=1' | urlsplit('hostname') }}"
```

#### 字典操作
`combine`、`dict2items`、`items2dict`、`zip`、`subelements`、`community.general.dict_kv`、`ansible.builtin.dict`

```yaml
merged: "{{ base | combine(override, recursive=true) }}"
multi: "{{ a | combine(b, c, d) }}"
# subelements：遍历嵌套列表
- debug: {msg: "{{ item.0.name }} - {{ item.1 }}"}
  loop: "{{ users | subelements('groups') }}"
# users = [{name: alice, groups: [wheel, docker]}, ...]
```

#### 版本比较
```yaml
when: app_version is version('2.0.0', '>=')
when: ansible_facts['ansible_version'].full is version('2.19', '>=')     # ❌ 错
when: ansible_version.full is version('2.19', '>=')                        # ✅
"{{ '1.10' is version('1.9', '>') | ternary('new','old') }}"
# version(v, operator, version_type='semantic', strict=False)
# operator: <, <=, >, >=, ==, !=, in, not in
# version_type: semantic / loose / strict / rpm / dpkg / hexver
```

#### 三元与流程
```yaml
state: "{{ (is_prod) | ternary('started', 'stopped') }}"
mode: "{{ (x is defined and x) | ternary('0644', '0600') }}"
```

#### 社区常用
`community.general.json_query`（需 `pip install jmespath`）、`community.general.from_xml`、`community.general.mongodb`?、`ansible.builtin.password_hash`、`ansible.builtin.to_uuid`

```yaml
# json_query（JMESPath，处理复杂 JSON 神器）
- set_fact:
    pod_ips: "{{ pods | community.general.json_query('items[?status.phase==`Running`].status.podIP') }}"
    names: "{{ data | community.general.json_query('servers[*].name') }}"
```

### 7.2 常用 Test

| Test | 作用 |
|---|---|
| `defined` / `undefined` | 是否已定义 |
| `none` | 是否为 None |
| `true` / `false` | 布尔真/假（2.19+ 更严格） |
| `boolean` | 是否为布尔类型 |
| `equalto` / `eq` / `==` | 相等 |
| `in` | 在序列里 |
| `string` / `number` / `integer` / `float` / `mapping` / `iterable` / `sequence` / `callable` | 类型判断 |
| `version(v, op)` | 版本比较 |
| `file` / `directory` / `link` / `exists` / `absent`? / `mount`? | 文件类型（**作用于控制节点**！） |
| `abspath` / `relpath` | 路径 |
| `sameas` | 同一对象 |
| `subset` / `superset` | 集合关系 |
| `divisibleby(n)` | 整除 |
| `even` / `odd` | 奇偶 |
| `gt` / `ge` / `lt` / `le` | 数值比较 |
| `match` / `search` / `regex` | 正则（match 从头，search 任意位置） |
| `succeeded` / `failed` / `skipped` / `changed` | 任务结果 |

```yaml
when: my_var is defined
when: my_var is not defined
when: path is exists                     # ⚠️ 判断的是【控制节点】的路径
when: "'a' in my_list"
when: x is version('1.2', '>=')
when: result is succeeded and 'ok' in result.stdout
when: item.name is match('web\d+')
```

### 7.3 Lookup 大全（**在控制节点执行**）

| Lookup | 作用 |
|---|---|
| `file` | 读控制端文件（字符串） |
| `fileglob` | 通配匹配控制端文件列表 |
| `first_found` | 返回第一个存在的文件内容（多候选） |
| `template` | 渲染控制端模板并返回字符串 |
| `env` | 读控制端环境变量 |
| `var` / `vars` | 读变量（名字可以是动态的） |
| `query` / `q` | **返回列表**（其他 lookup 返回字符串/首元素） |
| `list` | 把逗号分隔串转列表 |
| `lines` | 在控制端执行命令，按行返回列表 |
| `pipe` | 在控制端执行命令，返回 stdout 字符串 |
| `password` | 生成/读取随机密码（自动存文件） |
| `vault` / `unvault` | 加解密 |
| `ini` | 读 INI 文件 |
| `csv`? | 社区提供 |
| `dict` | 字典转 items 列表 |
| `subelements` | 嵌套列表展开 |
| `together` / `zip`? | 组合多列表 |
| `sequence` | 生成序列 |
| `random_choice` | 随机选 |
| `dnstxt` / `dig`? | DNS 查询（`community.general.dig`） |
| `etcd3` / `redis` / `mongodb`? | 社区提供 |
| `file` + `flatten` | |
| `community.general.cartesian` | 笛卡尔积 |
| `ansible.builtin.getent`? | ❌ 不是 lookup |
| `url`? | `community.general.` |

```yaml
# ① 读文件
key: "{{ lookup('file', '/etc/ssh/id_ed25519.pub') }}"
content: "{{ lookup('file', 'templates/x.j2') }}"

# ② 渲染模板到变量（不落盘）
nginx_conf: "{{ lookup('template', 'nginx.conf.j2') }}"

# ③ 环境变量
token: "{{ lookup('env', 'GITHUB_TOKEN') }}"

# ④ query 返回列表（关键区别！）
files: "{{ query('fileglob', 'files/*.conf') }}"        # → ['files/a.conf','files/b.conf']
files2: "{{ lookup('fileglob', 'files/*.conf', wantlist=true) }}"   # 等价
hosts_list: "{{ query('inventory_hostnames', 'web') }}"  # 清单里的主机名
ips: "{{ query('hostnames', ...) }}"

# ⑤ first_found（多环境模板回退）
- template:
    src: "{{ lookup('first_found', candidates) }}"
    dest: /etc/app.conf
  vars:
    candidates:
      - "{{ ansible_facts['distribution'] }}-{{ ansible_facts['distribution_major_version'] }}.conf.j2"
      - "{{ ansible_facts['os_family'] }}.conf.j2"
      - default.conf.j2
# 更完整的 first_found 形式（带 paths / skip / errors）
  vars:
    params:
      files: ['a.conf', 'b.conf']
      paths: ['templates', '/tmp']
      skip: true          # 都找不到就跳过而不报错
      errors: ignore      # ignore/wkip/strict

# ⑥ 控制端执行命令
build_id: "{{ lookup('pipe', 'git rev-parse --short HEAD') }}"
lines: "{{ lookup('lines', 'cat /etc/hosts') }}"

# ⑦ 生成随机密码（存到控制端文件，幂等）
pw: "{{ lookup('password', '/tmp/secretfile chars=ascii_letters,digits,punctuation length=20 seed=inventory_hostname') }}"

# ⑧ 动态变量名
- debug: {msg: "{{ lookup('vars', 'port_' ~ item) }}" }
  loop: [web, db]

# ⑨ ini
val: "{{ lookup('ini', 'key section=sec file=/etc/x.ini') }}"

# ⑩ 解密 vault 串
plain: "{{ lookup('ansible.builtin.unvault', '/path/to/enc') }}"
```

**Lookup 关键坑**：
1. **lookup 在控制节点执行**，不是被控端（`lookup('file','/etc/x')` 读的是控制节点的 /etc/x）
2. `lookup` 默认返回**字符串**（多值会用逗号拼接）；要列表用 `query`/`q` 或 `wantlist=true`
3. lookup 每次被求值都会**重新执行**（2.19+ lazy templating 有缓存优化）→ `lookup('pipe','date')` 在同一任务里多次调用可能得到不同值 → 先 `set_fact`
4. lookup 返回的值在 2.19+ **默认不可信**（不会被当模板二次解析），这是安全改进

---

## 8. ⚠️ 核心 2.19+ 模板引擎重大变更（**升级必读**）

> 来源：官方 [Ansible 12 / core 2.19 Porting Guide](https://docs.ansible.com/projects/ansible/latest/porting_guides/porting_guide_core_2.19.html)
> 这是 Ansible 近年来**最大的一次不兼容变更**，2019-2024 的所有教程在这一节都不适用。

### 8.1 五大变更总览

| # | 变更 | 影响 |
|---|---|---|
| 1 | **Jinja2 native 模式强制启用**，`jinja2_native` 配置项**弃用且无效** | 模板结果**保留原始类型**，不再自动转字符串 |
| 2 | **Data Tagging（数据标记）** | 变量携带来源标记（可信/不可信/unsafe/converted），报错信息带文件路径+行号+列 |
| 3 | **信任模型反转** | 以前：所有字符串默认可作模板，用 `unsafe` 标记不可信；现在：**只有标记为可信来源的字符串才会被模板化**，不可信字符串原样透传 |
| 4 | **移除多趟模板化（multi-pass templating）** | `that: 1 + {{ value }} == 2` 这种「模板里套模板」**不再支持** |
| 5 | **条件表达式必须返回布尔** | 非布尔条件**直接报错**（以前是 truthy 判断） |

### 8.2 具体破坏性案例与修法

#### ① 列表传给字符串 filter 不再「自动往返」
```yaml
# ❌ 2.18 及以前：结果是字符串 "['prod1','prod2']"，但引擎会再解析回 list
# ✅ 2.19+：结果就是字符串，不会再变成 list
- name: 错误写法
  set_fact: {names: "{{ servers | map(attribute='name') | replace('test','prod') }}"}

# ✅ 正确：用 map 作用到每个元素
- name: 正确写法
  set_fact: {names: "{{ servers | map(attribute='name') | map('replace','test','prod') | list }}"}
```

#### ② 模板结果为 `None` 不再变空串
```yaml
# ❌ 2.19+：得到真正的 None，写进文件是 "None"
value: "{{ maybe_undefined_var }}"

# ✅ 显式给空串
value: "{% if x is defined %}{{ x }}{% else %}{{ '' }}{% endif %}"
value: "{{ x | default('', true) }}"
```

#### ③ `range()` 不能直接从模板返回
```yaml
# ❌ 报错：Type 'range' is unsupported for variable storage
nums: "{{ range(0, 5) }}"

# ✅ 转成 list
nums: "{{ range(0, 5) | list }}"
```

#### ④ 条件必须布尔（**最常见的升级报错**）
```yaml
# ❌ 报错：Conditional result was 'localhost' of type 'str'
- assert: {that: inventory_hostname}
- debug: {msg: x}
  when: some_string_var
- debug: {msg: x}
  when: "{{ flag }}"          # ❌ 双重错误：when 里不该用 {{ }}

# ✅ 改成布尔表达式
- assert: {that: "inventory_hostname | length > 0"}
- debug: {msg: x}
  when: some_string_var | bool
- debug: {msg: x}
  when: some_string_var | length > 0
- debug: {msg: x}
  when: flag                  # ✅ when 里直接写表达式，不要 {{ }}
```
**临时降级**（过渡期用，不要长期依赖）：
```ini
[defaults]
allow_broken_conditionals = True    # 或环境变量 ANSIBLE_ALLOW_BROKEN_CONDITIONALS=True
```
→ 报错降级为警告，**将来会移除**。

#### ⑤ `set_fact` 不再自动把 "yes"/"no" 转布尔
```yaml
# ❌ 2.19+：得到字符串 "yes"，不是 True
- set_fact: {enabled: "yes"}

# ✅ 明确写
- set_fact: {enabled: true}                        # YAML 布尔
- set_fact: {enabled: "{{ 'yes' | bool }}"}        # 显式转换
```

#### ⑥ `bool` filter 收紧
```yaml
# "maybe" 这种无法识别的输入：2.19 起给弃用警告，2.23 起直接报错
- when: some_var | bool
# ✅ 只喂 "true"/"false"/"yes"/"no"/"1"/"0"/"on"/"off" 或真布尔
```

#### ⑦ omit 占位符不再泄漏
```yaml
# ❌ 2.19+：loop item 模板化时，值为 omit 的会被丢掉
- include_tasks: x.yml
  loop: "{{ items }}"
  vars: {p: "{{ item.p | default(omit) }}"}

# ✅ 在任务侧恢复
  vars: {p: "{{ item.p | default(omit) }}"}      # 任务模板化时用 default(omit)
```

#### ⑧ 多趟模板化被移除（安全修复）
```yaml
# ❌ 不再支持
- assert: {that: "1 + {{ value }} == 2"}
- set_fact: {x: "{{ '{{ y }}' }}"}              # 二次求值

# ✅ 直接引用变量
- assert: {that: "1 + value == 2"}
```
**为什么移除**：以前不可信的模板字符串会被执行，存在**模板注入漏洞**（比如从 CMDB/云标签读到的字符串里含 `{{ lookup('pipe','rm -rf /') }}`）。

#### ⑨ become 超时变成 UNREACHABLE
```yaml
# 2.19+：等待提权提示超时 → 报 UNREACHABLE，不是 task failed
# ❌ 旧写法失效
- command: x
  become: true
  ignore_errors: true

# ✅
- command: x
  become: true
  ignore_unreachable: true
```

#### ⑩ 自定义插件 API 变更（写 collection 的人关心）
```python
# 旧：isinstance(obj, AnsibleUnsafe) 判断是否 unsafe
# 新：
from ansible.template import trust_as_template, is_trusted_as_template
trust_as_template(s)            # 标记字符串为可信模板
is_trusted_as_template(obj)      # 判断是否可信
# trust_value 已改名并移到 ansible.template
from ansible.module_utils.datatag import deprecate_value   # 标记返回值为已弃用
```

### 8.3 性能改进（好消息）

- **Lazy templating（惰性模板化）**：递归求值延迟到真正访问时，中间结果**缓存** → 复杂嵌套模板有「指数级」性能提升
- 2.19+ 大型 playbook（大量 `hostvars` 交叉引用、深层嵌套变量）明显变快

### 8.4 升级到 2.19+ 的自查清单

```bash
# ① 打开全部弃用/警告
# ansible.cfg: deprecation_warnings = True
export ANSIBLE_DISPLAY_TRACEBACK=deprecated,warning,error

# ② 先用过渡开关跑一遍，收集所有非布尔条件
ANSIBLE_ALLOW_BROKEN_CONDITIONALS=True ansible-playbook site.yml --check 2>&1 | tee upgrade.log

# ③ grep 危险模式
grep -rn 'when: *{{' playbooks/ roles/            # when 里用 {{ }} —— 一直就是错的
grep -rn 'when: *[a-z_]*$' playbooks/ roles/      # when 后面是裸变量（可能非布尔）
grep -rn '{{ *range(' playbooks/ roles/           # range 未加 | list
grep -rn '| *map(.*| *replace' roles/             # 列表误用 replace
grep -rn 'set_fact:.*"\(yes\|no\|true\|false\)"' roles/   # 字符串布尔
grep -rn '{{ *{{' playbooks/                      # 多趟模板化
grep -rn 'ignore_errors' roles/                   # 提权超时需改 ignore_unreachable

# ④ ansible-lint（新版规则会报大量模板问题）
ansible-lint -v playbooks/ roles/

# ⑤ 全量 --check --diff 对比行为
ansible-playbook site.yml --check --diff -v > check-2.19.log
```

### 8.5 版本敏感的过渡开关一览

| 开关 | 默认 | 作用 | 未来 |
|---|---|---|---|
| `jinja2_native` | 弃用无效 | 曾经的 native 模式开关 | 已失效 |
| `allow_broken_conditionals` | False | 非布尔条件报错→警告 | 将移除 |
| `_ANSIBLE_TEMPLAR_UNTRUSTED_TEMPLATE_BEHAVIOR` | `ignore` | 不可信模板的处理：`ignore`/`warning`/`error` | 可能改默认 |
| `ANSIBLE_DISPLAY_TRACEBACK` | 未设 | `always`/`never`/`error`/`warning`/`deprecated`（逗号组合） | |
| `inject_facts_as_vars` | **True** | facts 注入为顶层变量（`ansible_os_family`） | **2.24 起默认 False** → 现在就用 `ansible_facts['os_family']` |
| `hash_behavior` | replace | 字典合并策略 | |

---

## 9. 变量调试 SOP（**排障标准流程**）

```bash
# 1) 这台主机最终的所有变量是什么？
ansible node1 -m debug -a "var=hostvars[inventory_hostname]" | less
ansible-inventory --host node1 --yaml

# 2) 某个变量到底哪来的？
grep -rn '\bmy_var\b' inventory/ group_vars/ host_vars/ roles/ playbooks/ *.yml
ansible-config dump --only-changed | grep -i var

# 3) 变量是不是 undefined？
- debug: {msg: "{{ my_var | default('<<UNDEFINED>>') }}" }
- assert: {that: my_var is defined, fail_msg: "my_var 没定义，检查 group_vars"}

# 4) 类型对不对？（2.19+ 尤其重要）
- debug: {msg: "{{ my_var }} | type={{ my_var | type_debug }} | bool={{ my_var | bool }}" }
# type_debug 会输出 str/int/list/dict/bool/NoneType

# 5) playbook 运行时打印
- name: 打印所有 group
  debug: {var: groups}
- name: 打印当前主机所属组
  debug: {var: group_names}
- name: 打印某个 facts
  debug: {var: ansible_facts['mounts']}
- name: 打印优先级验证
  debug: {msg: "http_port={{ http_port }} 来源自查见 22 级表"}

# 6) 交互式调试（2.5+ debugger）
- name: 会失败的任务
  command: /nonexistent
  debugger: on_failed
# 进入后：
#   p result          打印结果
#   p task.args       打印参数
#   task.args['cmd'] = 'ls'   修改参数
#   redo              重跑
#   continue          继续

# 7) -vvvv 看完整模板化过程
ansible-playbook site.yml -vvvv 2>&1 | grep -A20 'TASK \['
```

### 9.1 变量相关报错对照表

| 报错 | 原因 | 解法 |
|---|---|---|
| `'x' is undefined` | 变量没定义/作用域不对 | `default()`、检查定义位置、`vars_files` 是否加载 |
| `Conditional result was 'xxx' of type 'str'` | **2.19+** 条件非布尔 | 加 `| bool` 或改成比较表达式 |
| `Type 'range' is unsupported for variable storage` | **2.19+** range 未转 list | `| list` |
| `template error while templating ... unexpected '` | Jinja2 语法错 | 检查 `{% %}` 闭合、引号 |
| `Unexpected templating type error occurred ...` | 类型不匹配（如对 None 用 filter） | 先 `default()` |
| `could not find required variable` | `mandatory` filter 触发 | 补上变量 |
| `dict object has no attribute 'x'` | 字典键不存在 | `.get('x', default)` 或 `default()` |
| `'list object' has no attribute 'x'` | 拿 `results` 当单个结果用 | `result.results[0].stdout` 或 `map(attribute=...)` |
| `Unexpected value of type 'AnsibleUnsafeText'` | unsafe 值参与了运算 | `| string` 或去掉来源的 unsafe |
| `recursive loop detected in template string` | 变量自引用 | 改名，别 `x: "{{ x }}-suffix"` |
| `AnsibleUndefinedVariable: 'ansible_facts' is undefined` | `gather_facts: false` | 开启收集或改用别的变量 |
| `The value is not a valid boolean` | bool filter 收紧 | 用合法布尔字面量 |
| `Failed to template ... 'None' has no attribute ...` | 链式取值中间为 None | 每层加 `default({})` |
