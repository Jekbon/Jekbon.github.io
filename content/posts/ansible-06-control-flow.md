---
title: "Ansible（06）：流程控制与错误处理"
date: 2026-11-23T09:00:00+08:00
draft: false
description: "when/loop、block-rescue-always、失败控制、until 重试、assert、meta 全表、幂等性与报错信息对照表。"
tags: ["Ansible", "错误处理"]
series: "Ansible 知识体系"
---

> **本系列（Ansible 知识体系）**：[00 版本基线与知识地图](/posts/ansible-00-version-baseline/) · [01 架构、安装与配置](/posts/ansible-01-arch-install-config/) · [02 清单 Inventory](/posts/ansible-02-inventory/) · [03 Ad-Hoc 与高频模块速查](/posts/ansible-03-adhoc-modules/) · [04 Playbook 语法与关键字](/posts/ansible-04-playbook/) · [05 变量、Facts 与模板引擎](/posts/ansible-05-vars-facts-templating/) · [06 流程控制与错误处理](/posts/ansible-06-control-flow/) · [07 Roles、Collections 与 Vault](/posts/ansible-07-roles-collections-vault/) · [08 连接、提权、Windows 与性能调试](/posts/ansible-08-connection-become-debug/) · [09 版本演进、考点与易错点](/posts/ansible-09-versions-pitfalls/) · [10 自定义模块与插件开发](/posts/ansible-10-module-plugin-dev/) · [11 自测题库](/posts/ansible-11-exam-question-bank/)


---

## 1. 条件判断 `when`

### 1.1 语法规则（**第一条就是最多人错的**）

```yaml
# ✅ 正确：when 后面直接写 Jinja2 表达式，不加 {{ }}
when: ansible_facts['os_family'] == 'RedHat'

# ❌ 错误：双重模板化，ansible-lint 报 jinja[spacing]/syntax
when: "{{ ansible_facts['os_family'] == 'RedHat' }}"
```
> 唯一例外：**纯字符串变量**（不含表达式）时写 `when: my_flag` 也可以，但**2.19+ 要求结果是布尔**，字符串会报错。

### 1.2 逻辑与比较

```yaml
when: a == 1 and b == 2
when: a == 1 or a == 2
when: not (a and b)
when: (a or b) and c                 # 括号控制优先级
when: a in [1, 2, 3]
when: a not in [1, 2]
when: "'web' in group_names"
when: x is defined and x | length > 0
when: x is undefined or x | default(false)
when: version is version('2.0', '>=')
when: result.rc == 0 and 'ok' in result.stdout
when: inventory_hostname in groups['master']
when: ansible_facts['distribution_major_version'] | int >= 8
when: >-                             # 长条件用 YAML 折行
  ansible_facts['os_family'] == 'RedHat'
  and ansible_facts['distribution_major_version'] | int >= 9
  and gpu_count | default(0) > 0
```

### 1.3 `when` 与各结构的交互（**高频考点**）

| 结构 | `when` 的行为 |
|---|---|
| **单个 task** | 只判定该任务 |
| **block** | 块级 `when` **下发到块内每个任务**，逐个判定 |
| **loop** | `when` 对**每个 item** 判定，不满足的 item 显示 SKIPPED（任务整体不算 skipped） |
| **`import_tasks`**（静态） | `when` **下发到子文件每个任务** |
| **`include_tasks`**（动态） | `when` **只判定 include 这一行**；为假则子任务完全不加载 |
| **handler** | 支持 `when`；且只有 notify + when 都为真才执行 |
| **role** | `roles: [{role: x, when: ...}]` → 下发到角色所有任务 |

```yaml
# loop + when：每个 item 独立判断
- name: 只启用存在的服务
  ansible.builtin.systemd: {name: "{{ item }}", state: started, enabled: true}
  loop: [nginx, docker, kubelet]
  when: item in services_installed.stdout_lines

# include + when：整个文件加载与否
- include_tasks: debian.yml
  when: ansible_facts['os_family'] == 'Debian'
- include_tasks: redhat.yml
  when: ansible_facts['os_family'] == 'RedHat'
```

### 1.4 条件的最佳实践

```yaml
# ① 把复杂条件抽成变量（可读 + 可复用 + 可测试）
vars:
  is_supported_os: "{{ ansible_facts['os_family'] in ['RedHat','Debian'] }}"
  has_enough_mem: "{{ ansible_facts['memtotal_mb'] | int >= 4096 }}"
  should_deploy: "{{ is_supported_os and has_enough_mem and not ansible_check_mode }}"
tasks:
  - fail: {msg: "前置条件不满足"}
    when: not should_deploy | bool

# ② 用 assert 代替一堆 when（更早失败，信息更清楚）
- assert:
    that:
      - is_supported_os | bool
      - has_enough_mem | bool
    fail_msg: "系统或内存不满足要求：{{ ansible_facts['distribution'] }} / {{ ansible_facts['memtotal_mb'] }}MB"
    quiet: true

# ③ 变量可能未定义时的安全判断
when: (my_var | default('')) | length > 0
when: my_var is defined and my_var | bool
when: hostvars.get(other_host, {}).get('ready', false)

# ④ 判断任务结果
when: result is changed
when: result is failed
when: result.results | selectattr('failed') | list | length > 0
```

---

## 2. 循环 `loop`

### 2.1 循环的三种写法

```yaml
# ① loop（推荐，2.5+）
- debug: {msg: "{{ item }}"}
  loop: [a, b, c]
- debug: {msg: "{{ item.name }}"}
  loop:
    - {name: alice, uid: 1001}
    - {name: bob, uid: 1002}
- debug: {msg: "{{ item }}"}
  loop: "{{ query('fileglob', 'files/*.conf') }}"     # ⭐ 动态数据必须用 query/q

# ② loop + 变量
- debug: {msg: "{{ item }}"}
  loop: "{{ port_list }}"

# ③ with_*（老写法，仍支持但不推荐）
- debug: {msg: "{{ item }}"}
  with_items: "{{ my_list }}"       # ⚠️ 会【扁平化一层】嵌套列表
```

### 2.2 `loop` vs `with_items` 的关键区别（**易错**）

```yaml
nested: [[1, 2], [3, 4]]

- debug: {msg: "{{ item }}"}
  loop: "{{ nested }}"
# 输出：[1,2] 和 [3,4]           ← 不扁平化

- debug: {msg: "{{ item }}"}
  with_items: "{{ nested }}"
# 输出：1 2 3 4                   ← 扁平化一层！
```
**结论**：**一律用 `loop`**。需要扁平化时显式 `loop: "{{ nested | flatten }}"`。

### 2.3 其他 `with_*`（等价 lookup）

| 老写法 | 等价 loop |
|---|---|
| `with_items: "{{ x }}"` | `loop: "{{ x \| flatten }}"` |
| `with_dict: "{{ d }}"` | `loop: "{{ d \| dict2items }}"`（item.key / item.value） |
| `with_list: "{{ x }}"` | `loop: "{{ x }}"` |
| `with_fileglob: 'files/*'` | `loop: "{{ query('fileglob', 'files/*') }}"` |
| `with_file: x.txt` | `loop: "{{ [lookup('file','x.txt')] }}"` |
| `with_lines: 'cat /etc/hosts'` | `loop: "{{ lookup('lines','cat /etc/hosts') }}"` |
| `with_sequence: start=1 end=10 stride=2 format=node%02d` | `loop: "{{ range(1,11,2) \| map('format','node%02d')? }}"` 或直接 `query('sequence', ...)` |
| `with_together: [a, b]` | `loop: "{{ a \| zip(b) }}"` |
| `with_subelements: [users, groups]` | `loop: "{{ users \| subelements('groups') }}"` |
| `with_nested: [a, b]` | `loop: "{{ query('community.general.cartesian', a, b) }}"` |
| `with_random_choice: [...]` | `loop: "{{ [ x \| random ] }}"` |
| `with_inventory_hostnames: web` | `loop: "{{ query('inventory_hostnames', 'web') }}"` |
| `with_cartesian` | `query('community.general.cartesian', ...)` |

### 2.4 `loop_control`（**生产必备**）

```yaml
- name: 部署多个服务
  ansible.builtin.template:
    src: "{{ item.template }}"
    dest: "{{ item.dest }}"
    mode: "0644"
  loop:
    - {name: nginx, template: nginx.conf.j2, dest: /etc/nginx/nginx.conf}
    - {name: app, template: app.conf.j2, dest: /etc/app/app.conf}
  loop_control:
    loop_var: svc                    # ⭐ 改变循环变量名（避免嵌套循环变量冲突）
    index_var: idx                   # 当前索引（从 0）
    label: "{{ svc.name }}"          # ⭐⭐ 输出只显示 name，不刷整个 dict（日志清爽 10 倍）
    pause: 2                         # 每个 item 之间停 2 秒（限速）
    extended: true                   # 暴露 ansible_loop 完整信息
```

**`extended: true` 提供的变量**：`ansible_loop.index`、`.index0`、`.revindex`、`.first`、`.last`、`.length`、`.previtem`、`.nextitem`

```yaml
- debug: {msg: "{{ ansible_loop.index }}/{{ ansible_loop.length }} - {{ ansible_loop.nextitem | default('END') }}"}
  loop: [a,b,c]
  loop_control: {extended: true}
```

### 2.5 嵌套循环

```yaml
# ① 变量名冲突问题
- name: 外层用 item，内层必须改名
  debug: {msg: "{{ item }} - {{ inner_item }}"}
  loop: [a, b]
  loop_control: {loop_var: outer_item}      # ← 其实应该改外层，内层用 item
```
**正确做法**：把外层改名，内层保持 `item`
```yaml
- name: 双层循环
  debug: {msg: "{{ outer.name }} → {{ item }}"}
  loop: "{{ outer.groups }}"
  loop_control: {loop_var: inner}           # 内层改名
  # 外层怎么循环？Ansible 不支持嵌套 loop 关键字
```
**Ansible 不支持真正的嵌套 loop**，解决方案：
```yaml
# 方案 A：include_tasks 实现外层循环（推荐）
- include_tasks: inner.yml
  loop: "{{ clusters }}"
  loop_control: {loop_var: cluster, label: "{{ cluster.name }}"}
# inner.yml 里再 loop cluster.nodes

# 方案 B：用 subelements 展开嵌套
- debug: {msg: "{{ item.0.name }} → {{ item.1 }}"}
  loop: "{{ users | subelements('groups') }}"

# 方案 C：笛卡尔积
- debug: {msg: "{{ item.0 }}-{{ item.1 }}"}
  loop: "{{ query('community.general.cartesian', envs, apps) }}"

# 方案 D：flatten + 组合键
- set_fact:
    pairs: "{{ [] }}"
- debug: {msg: "{{ item }}"}
  loop: "{{ envs | product(apps) | list }}"     # Jinja2 内置 product
```

### 2.6 循环的坑

| 坑 | 说明 |
|---|---|
| `loop: "{{ lookup(...) }}"` | lookup 返回字符串，多元素会被逗号拼接 → 必须用 `query`/`q` |
| 循环里的 `register` | 结果是 `results` 列表，不是单个 |
| 循环 + `async` | `poll: 0` 时每个 item 一个 jid，需循环 `async_status` 检查 |
| 循环 + `run_once` | 只在一台主机上循环执行 |
| 循环 + `until/retries` | **整个循环**一起重试，不是单个 item 重试（Ansible 没有 per-item retry） |
| 循环 + `changed_when` | 可用 `item` 引用当前项 |
| 循环 + `notify` | 一个 handler 被多次 notify 只执行一次 |
| 大列表循环 | 每个 item 一次模块调用 → 慢；能用批量参数就批量（如 `user` 一次建一个 vs 循环） |
| 循环变量名冲突 | 嵌套时用 `loop_var` |
| `label` 不写 | 日志里刷整个 dict，几千行看不清 |
| 循环里改 facts | `set_fact` 每次覆盖，需累积要自己拼列表 |

**累积列表的标准写法**：
```yaml
- name: 初始化
  set_fact: {all_ips: []}
  run_once: true

- name: 循环累积
  set_fact:
    all_ips: "{{ all_ips + [item.ip] }}"
  loop: "{{ servers }}"

# 或者更好：不用循环，直接 map
- set_fact:
    all_ips: "{{ servers | map(attribute='ip') | list }}"
```

---

## 3. `until` / `retries` / `delay`（轮询重试）

```yaml
- name: 等服务起来
  ansible.builtin.uri:
    url: "http://127.0.0.1:{{ port }}/health"
    status_code: 200
    timeout: 5
  register: health
  until: health.status == 200          # 也可写 health is succeeded
  retries: 30                          # 最多重试 30 次
  delay: 10                            # 每次间隔 10 秒
  ignore_errors: false                 # 重试期间要容忍失败
```

**关键规则**：
1. `until` **必须配 `register`**（判定的是注册变量）
2. **重试期间任务失败不会立即中止**，会一直重试到 `retries` 用尽
3. 用尽后仍不满足 → 任务 **failed**
4. `delay` 默认 5 秒，`retries` 默认 3
5. **循环 + until**：整个循环一起重试（每次重跑所有 item）
6. 重试时 `changed` 状态：最终结果取决于**最后一次**尝试

```yaml
# 典型：等 SSH 恢复（重启后）
- reboot:
- wait_for_connection: {timeout: 600, delay: 30}

# 典型：等 K8s 节点 Ready
- name: 等节点 Ready
  ansible.builtin.command: kubectl get node {{ item }} -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'
  register: node_status
  until: node_status.stdout == 'True'
  retries: 60
  delay: 10
  changed_when: false
  loop: "{{ groups['k8s_worker'] }}"

# 典型：等异步任务完成
- async_status: {jid: "{{ job.ansible_job_id }}"}
  register: jr
  until: jr.finished
  retries: 100
  delay: 30
```

---

## 4. `block` / `rescue` / `always`（异常处理）

### 4.1 完整结构

```yaml
- name: 部署（带回滚）
  block:
    - name: 主流程步骤1
      ansible.builtin.template: {...}
    - name: 主流程步骤2
      ansible.builtin.systemd: {...}
  rescue:
    - name: 打印失败详情
      ansible.builtin.debug:
        msg: |
          失败任务：{{ ansible_failed_task.name }}
          失败动作：{{ ansible_failed_task.action }}
          失败参数：{{ ansible_failed_task.args }}
          错误信息：{{ ansible_failed_result.msg | default('无 msg') }}
          标准错误：{{ ansible_failed_result.stderr | default('无') }}
    - name: 回滚
      ansible.builtin.copy: {src: "{{ backup_path }}", dest: "{{ target }}", remote_src: true}
    - name: 发告警
      ansible.builtin.uri:
        url: "{{ webhook }}"
        method: POST
        body_format: json
        body: {text: "{{ inventory_hostname }} 部署失败"}
      delegate_to: localhost
      ignore_errors: true          # ⭐ 告警失败不能掩盖原始错误
    - name: 重新抛出失败
      ansible.builtin.fail:
        msg: "部署失败已回滚：{{ ansible_failed_result.msg }}"
  always:
    - name: 清理临时文件
      ansible.builtin.file: {path: "{{ tmp }}", state: absent}
    - name: 恢复流量
      ansible.builtin.command: ...
  # block 级关键字
  become: true
  when: env_name == 'prod'
  tags: [deploy]
  vars: {app_ver: "1.0"}
  any_errors_fatal: false
```

### 4.2 语义规则

| 规则 | 说明 |
|---|---|
| `block` | 顺序执行；任一任务失败 → 跳过剩余 block 任务，进 `rescue` |
| `rescue` | 只在 block **失败**时执行；**成功时不执行** |
| `always` | **无论成功失败都执行** |
| `rescue` 内再失败 | 整个任务失败，但 `always` **仍执行** |
| `ansible_failed_task` / `ansible_failed_result` | **只在 rescue 内可用** |
| block 级 `when` | 下发到每个子任务 |
| block 级 `become`/`tags` | 继承到子任务 |
| `ignore_errors` 在 block 内 | 该任务失败不会触发 rescue |
| unreachable 主机 | **不触发 rescue**（主机直接掉出 play）→ 用 `ignore_unreachable` |

### 4.3 实战模式：金丝雀 + 自动回滚

```yaml
- hosts: web
  serial: ["1", "25%", "100%"]
  max_fail_percentage: 0
  force_handlers: true
  pre_tasks:
    - name: 记录当前版本
      ansible.builtin.stat: {path: /opt/app/current}
      register: cur_link
    - name: 保存回滚点
      ansible.builtin.set_fact:
        rollback_target: "{{ cur_link.stat.lnk_target | default('/opt/app/releases/previous') }}"
  tasks:
    - block:
        - include_tasks: deploy.yml
        - name: 健康检查
          ansible.builtin.uri: {url: "http://127.0.0.1:8080/healthz", status_code: 200}
          register: hc
          until: hc.status == 200
          retries: 10
          delay: 6
      rescue:
        - name: 回滚软链
          ansible.builtin.file: {src: "{{ rollback_target }}", dest: /opt/app/current, state: link, force: true}
        - name: 重启服务
          ansible.builtin.systemd: {name: app, state: restarted}
        - name: 通知并中止整个 play（防止继续滚到下一批）
          ansible.builtin.fail:
            msg: "❌ {{ inventory_hostname }} 部署失败，已回滚到 {{ rollback_target }}。中止后续批次。"
      always:
        - name: 上报部署结果
          ansible.builtin.uri: {...}
          delegate_to: localhost
          ignore_errors: true
```

---

## 5. 失败控制全套

| 机制 | 作用范围 | 行为 |
|---|---|---|
| `ignore_errors: true` | task/block/play | 任务失败**不中止**，继续跑（结果仍标 failed，但 play 继续） |
| `ignore_unreachable: true` | task/block/play | 主机不可达时**不移除该主机**，继续尝试后续任务（2.10+） |
| `failed_when: <expr>` | task | **自定义失败判定**，可让「本来失败的」变成功，或反之 |
| `changed_when: <expr>` | task | 自定义 changed 判定（影响 handler 触发和幂等报告） |
| `any_errors_fatal: true` | task/block/play | **任一主机失败 → 所有主机立即中止** |
| `max_fail_percentage: N` | play | 配合 `serial`，单批失败超过 N% 才中止 |
| `force_handlers: true` | play/cfg/CLI | play 失败后**仍执行已 notify 的 handler**（默认 **False**） |
| `block/rescue` | 任务组 | 精细的失败处理与回滚 |
| `meta: clear_host_errors` | task | 清除主机的 failed/unreachable 标记，让它继续参与后续任务 |

### 5.1 `failed_when` 详解

```yaml
# ① 基于 rc
- command: /opt/tool check
  register: r
  failed_when: r.rc != 0 and r.rc != 2       # rc=2 视为正常

# ② 基于 stderr/stdout
- command: systemctl status nginx
  register: r
  failed_when: "'could not be found' in r.stderr"
  changed_when: false

# ③ 组合条件
- shell: /opt/deploy.sh
  register: r
  failed_when: >
    r.rc != 0
    or 'FATAL' in r.stderr
    or (r.stdout | length == 0)

# ④ 基于变量
- uri: {url: "{{ u }}"}
  register: r
  failed_when: r.status not in [200, 201, 409]

# ⑤ 永远成功（只关心不抛异常）
- command: rm -f /tmp/x
  failed_when: false
```
**2.20 变更**：被 `failed_when` 抑制的异常，结果键从 `exception` 改名为 **`failed_when_suppressed_exception`**。

### 5.2 `changed_when` 详解（幂等性的灵魂）

```yaml
# ① 只读命令：永远不 changed
- command: cat /etc/hostname
  register: r
  changed_when: false

# ② 基于输出判断是否真的改了
- shell: /opt/sync.sh
  register: r
  changed_when: "'synced' in r.stdout"
  # 或 changed_when: r.rc == 0 and 'nothing to do' not in r.stdout

# ③ 强制 changed（触发 handler）
- copy: {...}
  changed_when: true

# ④ 基于 diff
- template: {...}
  register: r
  changed_when: r is changed      # 保持模块默认判定
```

### 5.3 `any_errors_fatal` vs `max_fail_percentage`

```yaml
# any_errors_fatal：一台挂，全体停（默认 False）
- hosts: all
  any_errors_fatal: true

# max_fail_percentage：配合 serial 的批次容忍度
- hosts: web
  serial: 10
  max_fail_percentage: 20        # 每批 10 台，允许 2 台失败；第 3 台失败则中止
```
**默认行为**：`max_fail_percentage = 0` → **任何一台失败就中止整个 play**（但已在跑的其他主机的当前任务会跑完）。
> 注意：默认**不是**「一台失败其他继续」，而是「一台失败整个 play 中止」。想让其他主机继续，用 `ignore_errors` 或调高 `max_fail_percentage`。

### 5.4 `force_handlers`（默认 False，容易踩）

```yaml
- hosts: web
  force_handlers: true          # play 级
  handlers:
    - name: restart nginx
      systemd: {name: nginx, state: restarted}
  tasks:
    - template: {...}
      notify: restart nginx
    - command: /opt/might_fail.sh     # ← 这里失败了
```
- **默认（False）**：上面的 `command` 失败后，play 中止，**nginx 不会被重启** → 配置文件已下发但服务还是旧的（**危险的不一致状态**）
- **True**：即使后续任务失败，**已 notify 的 handler 仍会执行** → 保持配置与服务一致
- 全局开启：`ansible.cfg` 里 `force_handlers = True`；命令行 `--force-handlers`
- ⚠️ **默认值是 False**，需要显式开启

---

## 6. `meta` 任务全表

```yaml
- ansible.builtin.meta: flush_handlers      # 立即执行所有待处理 handler
- ansible.builtin.meta: clear_facts         # 清空当前主机 facts（下次访问会重收）
- ansible.builtin.meta: clear_host_errors   # 清除 failed/unreachable 标记
- ansible.builtin.meta: refresh_inventory   # 重新加载清单（add_host 之后）
- ansible.builtin.meta: reset_connection    # 重置持久连接（网络设备/卡死的 SSH）
- ansible.builtin.meta: end_play            # 结束当前 play（**不算失败**，退出码 0）
- ansible.builtin.meta: end_host            # 只对当前主机结束（2.8+）
- ansible.builtin.meta: end_batch           # 结束当前 serial 批次（2.16+）
- ansible.builtin.meta: noop                # 空操作（占位/条件跳过整个 play 的技巧）
```

**`end_play` 的典型用法（条件跳过整个 play）**：
```yaml
- hosts: all
  gather_facts: false
  tasks:
    - name: 变量没定义就跳过后续所有内容
      ansible.builtin.meta: end_play
      when: deploy_enabled is not defined or not (deploy_enabled | bool)
    - name: 真正的任务
      ...
```
> **坑**：`end_play` 会结束**整个 play**（所有主机），不是单台。单台用 `end_host`。在 `serial` 批次里 `end_play` 会跳过**所有后续批次**。

**`clear_host_errors` 用法**（容错继续）：
```yaml
- name: 可能失败的任务
  command: /opt/risky.sh
  ignore_errors: true
  register: r

- name: 清除错误标记，让后续任务继续
  ansible.builtin.meta: clear_host_errors
  when: r is failed
```

---

## 7. 幂等性设计（**Ansible 的灵魂**）

### 7.1 幂等的定义

> **同样的 playbook，在同样的目标状态下重复执行任意多次，结果都是「无变更」且系统状态不变。**

### 7.2 幂等设计七原则

1. **优先用专用模块，不用 `command`/`shell`**（模块自带状态检测）
2. **必须用 shell 时加护栏**：`creates:`、`removes:`、`chdir:`、`changed_when:`
3. **配置变更走 `template` + `notify` handler**，不要「改完就重启」
4. **`state: present` 而非 `state: latest`**（版本显式钉死）
5. **所有只读命令写 `changed_when: false`**
6. **文件操作用 `file`/`copy` 的 owner/group/mode，不用 shell chmod/chown**
7. **CI 里跑两次，第二次必须全 `ok` 零 `changed`**

### 7.3 幂等性自测脚本

```bash
#!/usr/bin/env bash
# idempotency-check.sh
set -euo pipefail
PLAYBOOK="${1:-site.yml}"
LIMIT="${2:-}"

run() { ansible-playbook "$PLAYBOOK" ${LIMIT:+-l "$LIMIT"} "$@"; }

echo "=== Pass 1 ==="; run
echo "=== Pass 2 (should be zero changed) ==="
run | tee /tmp/pass2.log

if grep -qE 'changed=[1-9]' /tmp/pass2.log; then
  echo "❌ 不幂等！以下任务产生了变更："
  grep -B2 -A2 'changed:' /tmp/pass2.log | head -60
  exit 1
fi
echo "✅ 幂等性通过"
```

### 7.4 不幂等场景的合规处理

```yaml
# 场景：必须执行的一次性命令（如数据库迁移）
- name: 执行迁移
  ansible.builtin.command: /opt/app/manage.py migrate
  args:
    creates: /var/lib/app/.migrated_{{ app_version }}    # 版本化的标记文件
  register: mig

- name: 写迁移标记
  ansible.builtin.copy:
    content: "migrated at {{ ansible_date_time.iso8601 }}\n"
    dest: /var/lib/app/.migrated_{{ app_version }}
    mode: "0644"
  when: mig is changed
```

---

## 8. 错误排查完整流程

### 8.1 三层定位法

```bash
# 第一层：语法与结构（不连机器）
ansible-playbook site.yml --syntax-check
ansible-playbook site.yml --list-tasks
ansible-playbook site.yml --list-hosts
ansible-playbook site.yml --list-tags
ansible-lint site.yml

# 第二层：预演（连机器但不改）
ansible-playbook site.yml --check --diff -v
ansible-playbook site.yml --check --diff -vvvv 2>&1 | tee check.log

# 第三层：真跑 + 定位
ansible-playbook site.yml -vvvv --start-at-task="出问题的那个任务名"
ansible-playbook site.yml --step                     # 每步询问确认
ansible-playbook site.yml --limit node1              # 只在一台上试
ansible-playbook site.yml -e ANSIBLE_DEBUG=1
```

### 8.2 verbosity 各级别看到什么

| 级别 | 输出内容 |
|---|---|
| `-v` | 任务参数（invocation）、SSH 命令概要 |
| `-vv` | + 更详细的 SSH 连接过程 |
| `-vvv` | + 完整 SSH 命令行、连接协商、更多内部状态 |
| `-vvvv` | + **完整的模块代码传输、远端执行命令、原始 JSON 返回值** ← 排障终极武器 |

```bash
# 从 -vvvv 输出里提取有用信息
ansible-playbook site.yml -vvvv 2>&1 | grep -E 'ESTABLISH SSH|EXEC |MODULE FAILURE|fatal:|"msg"'

# 只看某台机器
ansible-playbook site.yml -vvvv -l node1
```

### 8.3 报错信息对照表（**排障速查**）

| 报错关键字 | 根因 | 解法 |
|---|---|---|
| `UNREACHABLE!` + `Failed to connect to the host via ssh` | SSH 不通 | `ssh -v` 手工验证；查防火墙/密钥/用户 |
| `UNREACHABLE!` + `Timeout waiting for privilege escalation prompt` | become 密码交互超时（**2.19+ 从 failed 变 unreachable**） | 配 NOPASSWD，或 `ignore_unreachable: true` |
| `Permission denied (publickey,password)` | 认证失败 | 检查 `ansible_user`/`private_key_file`/agent |
| `Host key verification failed` | known_hosts 不匹配 | `ssh-keygen -R <host>`；`host_key_checking=False` |
| `sudo: a password is required` | become 需要密码 | `-K`；`ansible_become_password`（vault）；NOPASSWD |
| `sudo: sorry, you must have a tty to run sudo` | sudoers 有 `requiretty` + pipelining | `Defaults:user !requiretty`，或关 pipelining |
| `MODULE FAILURE` + `/usr/bin/python: No such file or directory` | 远端无 Python 或路径错 | `ansible_python_interpreter`；`raw` 先装 Python |
| `MODULE FAILURE` + `SyntaxError` | 远端 Python 版本太低（2.7 跑 py3 模块） | 降 core 版本或升级远端 Python |
| `MODULE FAILURE` + `No space left on device` | 远端 `~/.ansible/tmp` 所在分区满 | 清理；改 `ansible_remote_tmp` |
| `MODULE FAILURE` + `Operation not permitted` (tmp noexec) | `/tmp` 挂 noexec | `allow_world_readable_tmpfiles` 或改 remote_tmp |
| `'x' is undefined` | 变量未定义 | 见 [05 分册 9.1](/posts/ansible-05-vars-facts-templating/) |
| `Conditional result was 'x' of type 'str'` | **2.19+** 条件非布尔 | 加 `| bool` |
| `Type 'range' is unsupported` | **2.19+** | `| list` |
| `template error while templating` | Jinja2 语法错 | `-vvvv` 看完整模板；检查 `{% %}` |
| `recursive loop detected in template string` | 变量自引用 | 改名 |
| `The field 'hosts' is required` | play 缺 hosts | 补 `hosts:` |
| `couldn't resolve module/action 'x'` | 模块名错/collection 未装 | `ansible-doc -l | grep x`；`ansible-galaxy collection install` |
| `'x' is not a valid attribute of ...` | argument spec 校验失败 | `ansible-doc -s x` 核对参数名 |
| `Syntax Error while loading YAML` | YAML 缩进/Tab/引号 | `yamllint`；检查 Tab、`{{` 未加引号 |
| `found a tab character that violates indentation` | 用了 Tab | 全部换空格 |
| `could not find expected ':'` | 缺冒号或缩进错 | 检查 |
| `async task did not complete within the requested time` | async 超时 | 加大 `async`；检查远端负载 |
| `Failed to get information on remote host` | facts 收集失败 | `gather_facts: false` 隔离问题 |
| `Detected value conflict for 'x'` | 同名 handler / role 冲突 | 改名 |
| `Role 'x' was not found` | roles_path 不对 | `ansible-config dump --only-changed | grep roles` |
| `No file was found when using path` | template/copy 的 src 找不到 | 相对路径基于 role/playbook 目录 |
| `value of state must be one of: ...` | 参数值非法 | 查 `ansible-doc -s` |
| `AnsibleVaultError: Decryption failed` | vault 密码错 | `--vault-id` 指定正确身份 |
| `The vault-ids ... are not available` | vault-id 不匹配 | `ansible-vault view --vault-id x@pass` |
| `Attempting to use 'x' callback ... not enabled` | callback 未启用 | `callbacks_enabled = x` |

### 8.4 常用排障命令组合

```bash
# YAML 语法检查（比 Ansible 的报错更精确）
python3 -c "import yaml,sys; yaml.safe_load(open(sys.argv[1]))" site.yml
yamllint -d "{extends: relaxed, rules: {line-length: disable}}" site.yml

# 看某个模块到底收到什么参数
ansible-playbook site.yml -vvvv 2>&1 | grep -A5 'invocation'

# 看远端实际执行的命令
ansible-playbook site.yml -vvvv 2>&1 | grep -E '^<.*> ESTABLISH|EXEC'

# 单任务隔离测试
ansible node1 -m copy -a 'src=/tmp/a dest=/tmp/b' -vvvv

# 手动复现 SSH 问题
ssh -vvv -o ControlMaster=no -o ControlPersist=no devops@node1 'echo ok'

# 清理卡死的连接复用 socket
rm -rf ~/.ansible/cp/*
ls -l ~/.ansible/cp/          # 每个连接一个 socket 文件

# 清理 fact 缓存
rm -rf /tmp/ansible_fact_cache/*
ansible-playbook site.yml --flush-cache

# 清理异步任务残留
ansible all -m file -a 'path=~/.ansible_async state=absent'

# 网络设备持久连接
rm -rf ~/.ansible/pc/*
ansible-playbook net.yml -e 'ansible_command_timeout=120'
```

### 8.5 `ansible-lint`（静态检查，CI 必装）

```bash
pip install ansible-lint
ansible-lint                      # 检查当前目录
ansible-lint -v playbooks/        # 详细
ansible-lint --list-rules         # 所有规则
ansible-lint --list-tags
ansible-lint -f rich              # 富文本输出
ansible-lint --write              # 自动修复部分问题
ansible-lint --offline            # 不联网查 collection
```

**高频规则**：
| 规则 | 说明 |
|---|---|
| `fqcn[action]` | 模块必须写全限定名（`ansible.builtin.copy`） |
| `name[play]` / `name[casing]` / `name[missing]` | 必须有 name，首字母大写 |
| `yaml[truthy]` | 用 `true`/`false` 而非 `yes`/`no` |
| `yaml[line-length]` | 行太长 |
| `no-changed-when` | command/shell 缺 `changed_when` |
| `risky-file-permissions` | file/copy 未指定 mode |
| `risky-shell-pipe` | shell 里的管道缺 `set -o pipefail` |
| `no-handler` | 该用 handler 却用了 when+changed |
| `jinja[spacing]` | `{{x}}` 应为 `{{ x }}` |
| `var-naming[no-role-prefix]` | role 变量应加 role 名前缀 |
| `ignore-errors` | 用了 `ignore_errors`（建议 block/rescue） |
| `partial-become` | 只写了 `become_user` 没写 `become: true` |
| `package-latest` | 用了 `state: latest` |
| `run-once[usage]` | `run_once` 缺 `delegate_to` |
| `template-instead-of-copy` | 该用 template 却用 copy |
| `key-order` | 任务关键字顺序（name 第一） |
| `meta-no-info` | meta/main.yml 缺 galaxy_info |
| `schema[meta]` | meta 结构不符合 schema |

**.ansible-lint 配置**：
```yaml
# .ansible-lint
profile: production            # min/basic/moderate/safety/shared/production
exclude_paths:
  - .cache/
  - collections/
  - tests/fixtures/
skip_list:
  - yaml[line-length]
  - var-naming[no-role-prefix]
warn_list:                     # 只警告不失败
  - experimental
enable_list:
  - no-log-password
strict: false
offline: true
kinds:
  - playbook: "playbooks/**.yml"
```

### 8.6 测试工具

| 工具 | 用途 |
|---|---|
| `ansible-lint` | 静态检查（最常用） |
| `ansible-test sanity` | collection 开发：代码规范、schema、validate-modules |
| `ansible-test units` | 单元测试（pytest） |
| `ansible-test integration` | 集成测试（真实/容器环境跑） |
| **molecule** | role 测试框架：创建容器/VM → 跑 role → 验证 → 销毁；`molecule test`、`molecule converge`、`molecule verify` |
| `testinfra` / `pytest` | 系统状态断言 |
| `--check --diff` | 最轻量的验证 |

**molecule 骨架**：
```text
roles/myrole/
├── molecule/
│   └── default/
│       ├── molecule.yml        # 驱动、平台、provisioner、verifier
│       ├── converge.yml
│       ├── verify.yml
│       └── prepare.yml
├── tasks/main.yml
└── ...
```
```yaml
# molecule.yml
driver: {name: docker}
platforms:
  - name: rocky9
    image: docker.io/library/rockylinux:9
    command: /sbin/init
    pre_build_image: true
    privileged: true
provisioner: {name: ansible, log: true}
verifier: {name: ansible}
```

---

## 9. 实战错误处理片段库

### 9.1 带超时与重试的通用「等就绪」模式
```yaml
- name: 等待服务就绪
  ansible.builtin.uri:
    url: "http://{{ host }}:{{ port }}{{ health_path | default('/health') }}"
    status_code: [200, 204]
    timeout: "{{ timeout | default(5) }}"
    validate_certs: false
  register: probe
  until: probe.status | default(0) in [200, 204]
  retries: "{{ retries | default(30) }}"
  delay: "{{ delay | default(10) }}"
  delegate_to: localhost
  changed_when: false
  failed_when: false
```

### 9.2 前置条件校验（fail-fast）
```yaml
- name: 前置校验（一次说清所有问题）
  ansible.builtin.assert:
    that:
      - app_version is defined
      - app_version is match('^\d+\.\d+\.\d+$')
      - groups['db'] | default([]) | length > 0
      - ansible_facts['memtotal_mb'] | int >= min_mem_mb | default(2048)
      - not (ansible_check_mode and force_deploy | default(false) | bool)
    fail_msg: >-
      前置校验失败：app_version={{ app_version | default('<未定义>') }}
      mem={{ ansible_facts['memtotal_mb'] | default('?') }}MB
      db组={{ groups['db'] | default([]) }}
    success_msg: "前置校验通过"
    quiet: true
  tags: [always]
```

### 9.3 磁盘空间守卫
```yaml
- name: 检查磁盘空间
  ansible.builtin.assert:
    that:
      - item.size_available | int > (min_free_gb | default(5) | int * 1024**3)
    fail_msg: "{{ item.mount }} 剩余 {{ (item.size_available / 1024**3) | round(2) }}GB 不足"
    quiet: true
  loop: "{{ ansible_facts['mounts'] }}"
  loop_control: {label: "{{ item.mount }}"}
  when: item.mount in ['/var', '/opt', '/']
```

### 9.4 维护窗口守卫（时间检查）
```yaml
- name: 确认在维护窗口内
  ansible.builtin.assert:
    that:
      - ansible_date_time.hour | int >= 22 or ansible_date_time.hour | int < 6
        or skip_window_check | default(false) | bool
    fail_msg: "当前 {{ ansible_date_time.time }} 不在维护窗口（22:00-06:00）"
  tags: [always]
```

### 9.5 全局错误兜底（site.yml 级别）
```yaml
# playbooks/site.yml
- import_playbook: preflight.yml
- import_playbook: deploy.yml
- name: 失败时统一通知
  hosts: localhost
  gather_facts: false
  tasks:
    - name: 检查是否有主机失败
      ansible.builtin.debug:
        msg: "部署失败主机：{{ groups['failed_hosts'] | default([]) }}"
      when: groups['failed_hosts'] | default([]) | length > 0
```
> 更实用的做法：在 CI 里根据 `ansible-playbook` 退出码决定后续动作；或用 callback 插件（`junit`/自定义）收集失败信息。
