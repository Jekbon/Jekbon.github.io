---
title: "Ansible（04）：Playbook 语法与关键字"
date: 2026-11-21T09:00:00+08:00
draft: false
description: "play/block/task 结构、关键字全表、执行顺序、handlers、include 与 import、tags、check/diff、strategy/serial、delegate、async。"
tags: ["Ansible", "Playbook"]
series: "Ansible 知识体系"
---

> **本系列（Ansible 知识体系）**：[00 版本基线与知识地图](/posts/ansible-00-version-baseline/) · [01 架构、安装与配置](/posts/ansible-01-arch-install-config/) · [02 清单 Inventory](/posts/ansible-02-inventory/) · [03 Ad-Hoc 与高频模块速查](/posts/ansible-03-adhoc-modules/) · [04 Playbook 语法与关键字](/posts/ansible-04-playbook/) · [05 变量、Facts 与模板引擎](/posts/ansible-05-vars-facts-templating/) · [06 流程控制与错误处理](/posts/ansible-06-control-flow/) · [07 Roles、Collections 与 Vault](/posts/ansible-07-roles-collections-vault/) · [08 连接、提权、Windows 与性能调试](/posts/ansible-08-connection-become-debug/) · [09 版本演进、考点与易错点](/posts/ansible-09-versions-pitfalls/) · [10 自定义模块与插件开发](/posts/ansible-10-module-plugin-dev/) · [11 自测题库](/posts/ansible-11-exam-question-bank/)


---

## 1. 三层结构

```text
Playbook（一个 YAML 文件，是 play 的列表）
└── Play（一个「谁 + 变成谁 + 干什么」的单元）
    ├── pre_tasks
    ├── roles:
    ├── tasks:
    │   └── Task（一个模块调用）
    │       └── Block（任务组，支持 rescue/always）
    ├── post_tasks
    └── handlers:
```

```yaml
---
- name: Play 1 - 基础初始化          # name 必写
  hosts: web                         # 必需字段
  become: true
  gather_facts: true
  vars:
    app_port: 8080
  pre_tasks:
    - name: 前置
      ansible.builtin.debug: {msg: "pre"}
  roles:
    - role: common
    - role: nginx
      vars: {nginx_port: 80}
  tasks:
    - name: 主任务
      ansible.builtin.debug: {msg: "task"}
  post_tasks:
    - name: 后置
      ansible.builtin.debug: {msg: "post"}
  handlers:
    - name: restart nginx
      ansible.builtin.systemd: {name: nginx, state: restarted}

- name: Play 2 - 另一批机器          # 一个文件可以有多个 play
  hosts: db
  serial: 1
  tasks: [...]
```

**执行顺序（重要，考点）**：
```text
Play 开始
 → 收集 facts（若 gather_facts: true）
 → pre_tasks  →  flush handlers（pre_tasks 触发的）
 → roles:（按声明顺序，任务被插入到 tasks 之前）
 → tasks:     →  flush handlers
 → post_tasks →  flush handlers
 → Play 结束前最后一次 flush handlers（兜底）
```
> **纠正一个常见误解**：`roles:` 里定义的任务**不是在 pre_tasks 之前**执行。实际顺序是 `pre_tasks` → `roles` → `tasks` → `post_tasks`，每一段结束后都会 flush 一次 handlers。

---

## 2. Play 关键字全表

| 关键字 | 作用 | 备注 |
|---|---|---|
| `name` | play 名 | 强烈建议写，输出可读 |
| `hosts` | 目标（pattern） | **必需** |
| `remote_user` | SSH 用户 | 旧名 `user` |
| `become` / `become_method` / `become_user` / `become_flags` / `become_exe` | 提权 | |
| `gather_facts` | 是否收集 facts | 默认 true |
| `gather_subset` | facts 子集 | `['!all','min','hardware']` |
| `gather_timeout` | facts 超时秒数 | 默认 10 |
| `vars` | play 级变量 | |
| `vars_files` | 外部变量文件列表 | 支持 `{{ }}` 插值路径 |
| `vars_prompt` | 交互输入 | `private`/`default`/`encrypt`/`salt_size`/`confirm` |
| `fact_path` | 自定义 facts 目录 | 默认 `/etc/ansible/facts.d` |
| `environment` | 环境变量字典 | |
| `collections` | 本 play 的模块搜索命名空间 | 见 07 分册 |
| `module_defaults` | 模块默认参数 | 支持 `group/xxx` |
| `tasks` / `pre_tasks` / `post_tasks` / `handlers` / `roles` | 任务体 | |
| `connection` | 连接插件 | |
| `port` | 端口 | |
| `strategy` | linear / free / debug | |
| `serial` | 批次数 | 数字/百分比/列表 |
| `max_fail_percentage` | 批次失败容忍度 | 默认 0（一台失败即中止整 play） |
| `any_errors_fatal` | 任一失败即全体中止 | |
| `force_handlers` | play 失败仍执行 handler | 默认 **False**（需显式开） |
| `throttle` | 限制并发 | |
| `order` | 主机执行顺序 | `inventory`/`sorted`/`reverse_sorted`/`shuffle`/`random`/自定义 pattern |
| `timeout` | 连接超时 | |
| `check_mode` / `diff` | 模式 | |
| `tags` | play 级标签（**会继承到所有任务**） | |
| `debugger` | 调试器 | |
| `ignore_errors` / `ignore_unreachable` | play 级容错 | |

### 2.1 `vars_files` 与 `vars_prompt`

```yaml
- hosts: all
  vars_files:
    - vars/common.yml
    - "vars/{{ env_name }}.yml"            # ⚠️ 插值用的变量必须在【更早的优先级】里已定义
                                            #    只能用 extra vars(-e)/命令行/清单变量，不能用 vars_files 自己的
  vars_prompt:
    - name: release_version
      prompt: "输入发布版本号"
      default: "1.0.0"
      private: no                            # yes = 输入不回显（密码用）
      confirm: yes                           # 二次确认
      encrypt: sha512                        # 输入后自动哈希（配合 user 模块）
      salt_size: 16
```

---

## 3. Task / Block / Role 关键字

### 3.1 Task 关键字（完整）

见 [03 分册第 2 节](/posts/ansible-03-adhoc-modules/)。补充几个易忽略的：

| 关键字 | 说明 |
|---|---|
| `action` | `{module: xxx, module_args: {...}}` 的老写法，仍支持 |
| `args` | 与 `action` 搭配传参 |
| `debugger` | `always`/`never`/`on_failed`/`on_unreachable`/`on_skipped` |
| `delay` | 与 `until`/`retries` 搭配的间隔秒数；也可用于 handler 延迟 |
| `local_action` | 本地执行（等价 `delegate_to: localhost`，但**不推荐**：变量作用域容易混） |
| `loop_control` | `loop_var`/`index_var`/`label`/`pause`/`extended` |
| `poll` | async 轮询间隔，0 = 不等待 |
| `timeout` | 任务级超时（秒），默认取 `TASK_TIMEOUT`(300) |
| `throttle` | 该任务的并发上限 |
| `until` | 配合 `retries` 做重试判定 |
| `with_*` | 老式循环（`with_items`/`with_dict`/`with_fileglob`/...） |

### 3.2 Block 关键字

```yaml
- name: 带异常处理的部署块
  block:
    - name: 步骤1
      ansible.builtin.copy: {...}
    - name: 步骤2
      ansible.builtin.systemd: {...}
  rescue:
    - name: 失败回滚
      ansible.builtin.debug:
        msg: "{{ ansible_failed_task.name }} 失败：{{ ansible_failed_result.msg | default('未知') }}"
    - name: 恢复旧版本
      ansible.builtin.command: {...}
  always:
    - name: 无论如何都执行（清理/摘流量/通知）
      ansible.builtin.file: {path: "{{ tmp_dir }}", state: absent}
  # ↓ block 级关键字（对块内所有任务生效）
  when: env_name == 'prod'
  become: true
  become_user: root
  tags: [deploy]
  vars: {app_ver: "1.2.3"}
  environment: {FOO: bar}
  ignore_errors: false
  any_errors_fatal: true
  delegate_to: localhost
  run_once: false
  check_mode: false
  notify: reload svc
  module_defaults: {}
  throttle: 2
  timeout: 600
  connection: ssh
```

**Block 特性**：
- `when`/`become`/`tags` 等写在 block 层会**下发到块内每个任务**（比逐个写省事）
- `rescue` 里如果**再次失败**，整个 play 失败，`always` 仍会执行
- `always` **一定执行**（除非被 Ctrl+C / unreachable 中断整个 play）
- block **不能嵌套在 block 里再写 rescue**？→ 可以嵌套，但语义容易混乱，不推荐
- `ansible_failed_task` / `ansible_failed_result` **只在 rescue 里可用**

### 3.3 Role 关键字（在 `roles:` 列表里）

```yaml
roles:
  - role: nginx                       # 简写
  - role: nginx
    vars: {nginx_port: 80}            # role 参数（优先级第 20 级，很高）
    when: env_name == 'prod'
    tags: [web, nginx]
    become: true
    delegate_to: localhost
    ignore_errors: true
    notify: reload all
    environment: {}
    module_defaults: {}
    collections: [community.general]
    throttle: 1
    timeout: 600
    version: 1.2.0                    # 仅对 galaxy 装的 role 有意义
```

---

## 4. Handlers（事件处理器）

### 4.1 基本用法

```yaml
- hosts: web
  become: true
  tasks:
    - name: 下发 nginx 配置
      ansible.builtin.template:
        src: nginx.conf.j2
        dest: /etc/nginx/nginx.conf
        validate: '/usr/sbin/nginx -t -c %s'
      notify: restart nginx              # ① 字符串形式

    - name: 下发站点配置
      ansible.builtin.copy: {src: default.conf, dest: /etc/nginx/conf.d/}
      notify: [reload nginx, restart nginx]   # ② 列表形式，按声明顺序去重执行

    - name: 触发但用 listen（多 handler 同响应一个事件）
      ansible.builtin.debug: {msg: x}
      notify: "app config changed"

  handlers:
    - name: restart nginx
      ansible.builtin.systemd: {name: nginx, state: restarted}

    - name: reload nginx
      ansible.builtin.systemd: {name: nginx, state: reloaded}

    - name: flush logs
      listen: "app config changed"       # ③ listen 形式：多个 handler 监听同一事件
      ansible.builtin.command: logrotate -f /etc/logrotate.d/app

    - name: restart app
      listen: ["app config changed", "app binary changed"]   # listen 可以是列表
      ansible.builtin.systemd: {name: app, state: restarted}
```

### 4.2 Handler 规则（**全是考点**）

1. **只有任务 `changed=true` 才触发** notify；`ok`/`skipped` 不触发
2. **默认在 play 所有任务执行完之后才运行**（不是立即）→ 需要立即执行用 `meta: flush_handlers`
3. **同名 handler 只保留最后定义的那个**（同一 play 内），会覆盖 role 里的同名 handler → **handler 名字要唯一**，建议加前缀
4. **去重**：同一个 handler 被 notify 多次，只执行一次
5. **play 失败时默认不执行 handler** → `force_handlers: True`（play/cfg/`--force-handlers`）可强制执行
   - ⚠️ **默认值是 False**，必须显式开启（2026-11 现行文档确认）
6. `--check` 模式下：任务若「预计会 changed」，handler 也会被标记并执行（handler 自己的 check 行为取决于模块）
7. **handler 里可以用 `when`/`tags`/`listen`**，但 handler 里的 `notify`（嵌套）**不允许**（2.2+ 支持 handler notify handler？实际上不支持，会报错）
8. **`--tags` 过滤会影响 handler**：若用 `--tags config` 跑，而 handler 只标了 `service`，handler **不会执行** → 解决：handler 加 `tags: always`，或用 `meta: flush_handlers` 在带 tag 的任务后
9. handler 在 role 里定义时，**只能被同 role 内的任务 notify**（除非用 `include_role` 且 handler 已加载）；跨 role 触发用 `listen` 或 `meta: flush_handlers` + 全局 handler
10. `meta: flush_handlers` 会执行**当前已 notify 但未运行**的所有 handler

### 4.3 立即执行 handler 的模式

```yaml
tasks:
  - name: 改配置
    ansible.builtin.template: {...}
    notify: restart nginx

  - name: 立即重启（不等 play 结束）
    ansible.builtin.meta: flush_handlers

  - name: 重启后才能做健康检查
    ansible.builtin.uri: {url: "http://localhost/health", status_code: 200}
```

### 4.4 handler 替代方案（什么时候不用 handler）

| 场景 | 做法 |
|---|---|
| 需要立即生效并做后续校验 | `meta: flush_handlers` |
| 滚动重启（一台一台来） | `serial: 1` + 直接在 task 里 `systemd: state=restarted`（不用 handler） |
| 条件复杂 | `when` + 直接任务（handler 的触发条件只有 changed，不够灵活） |
| 跨 play 通知 | 不支持，用 `set_fact` + 后续 play 判断 |

---

## 5. include vs import（**最高频考点**）

| 维度 | `import_*`（静态） | `include_*`（动态） |
|---|---|---|
| 解析时机 | **playbook 加载时**就展开 | **运行到那一行**才加载 |
| 可用对象 | `import_playbook`、`import_tasks`、`import_role` | `include_tasks`、`include_role`、`include_vars`、`include_handlers`? |
| 能否配合 `loop` | ❌ `import_tasks` 不能循环（循环会重复展开每个 item，文件名不能含变量） | ✅ 可以循环 |
| 文件名能否用变量 | ⚠️ 可以但会被展开多次，且 `--tags`/`--start-at-task` 行为怪异 | ✅ 正常 |
| `when` 的作用 | 会**下发到子文件的每个任务** | 只作用于 include 任务本身（子任务不再判断） |
| `tags` 的作用 | 下发到子任务 | 只作用于 include 任务（子任务**继承**不到，需 `apply: {tags: [...]}`） |
| `--tags` / `--skip-tags` 过滤子任务 | ✅ 可以精确过滤到子任务 | ❌ 只能过滤 include 任务本身 |
| `--start-at-task` / `--step` 定位子任务 | ✅ | ❌ |
| `notify` 子文件里的 handler | ✅ 可用 | ⚠️ handler 只在 include 执行后才注册，之前的任务无法 notify 它 |
| `--list-tasks` 能看到子任务 | ✅ 展开显示 | ❌ 只显示 include 这一行 |
| 性能 | 快（预解析） | 略慢（运行时 IO） |
| `vars` 传递 | `import_role: vars: {...}`（优先级第 20 级） | `include_role: vars: {...}`（同上） |

### 5.1 语法对照

```yaml
# 静态导入
- import_playbook: other.yml           # 只能在 playbook 顶层
- import_tasks: tasks/common.yml
- import_role:
    name: nginx
    tasks_from: install.yml            # 指定 tasks/<file>.yml
    handlers_from: main.yml
    defaults_from: main.yml
    vars_from: main.yml
    allow_duplicates: true
    public: true                       # 让角色变量对外可见
    apply: {tags: [nginx], become: true}   # 把关键字应用到角色所有任务

# 动态包含
- include_tasks: tasks/{{ os_family }}.yml     # 文件名可以用变量！
  loop: "{{ ['base','extra'] }}"               # 可以循环！
- include_tasks: deploy.yml
  when: deploy_enabled                          # when 只管 include 这一行
- include_tasks:
    file: tasks/db.yml
    apply:
      tags: [db]                                # ⭐ apply 是 include 继承关键字的正确方式
      become: true
      when: true
      delegate_to: localhost
- include_role:
    name: nginx
    tasks_from: config
    public: false                               # 默认 false：角色变量不外泄
- include_vars: vars/prod.yml
```

### 5.2 `apply` 关键字（2.7+，解决 include 不继承 tags/become 的问题）

```yaml
- include_tasks: secure.yml
  apply:
    tags: [security]
    become: true
    no_log: true
    environment: {HTTPS_PROXY: 'http://proxy:3128'}
  tags: [security]      # ⚠️ 仍然要在 include 任务上也标 tags，否则 --tags 过滤不到
```

### 5.3 选择决策树

```text
需要循环包含不同文件？        → include_tasks
文件名/角色名含变量？          → include_tasks / include_role
需要 --tags 精确控制子任务？    → import_tasks + tags，或 include + apply
需要 --list-tasks 看到细节？    → import_*
需要 --start-at-task 定位？     → import_*
只是复用一段固定逻辑？          → 都行，团队统一即可（推荐 import_，行为可预测）
需要 public 变量隔离？          → include_role public: false
```

**2.x 历史包袱**：`include:`（老写法）在 2.16 已彻底移除；`include: static: yes/no` 参数早已废弃。看到老教程写 `include:` 一律换成 `include_tasks:`/`import_tasks:`。

---

## 6. Tags 体系

### 6.1 继承规则

```yaml
- hosts: all
  tags: [play_tag]                    # ① play 级 tags → 继承到 play 内所有任务/角色
  roles:
    - role: nginx
      tags: [web, nginx]              # ② 角色级 tags → 继承到该角色所有任务
  tasks:
    - name: t1
      tags: [t1_tag]                  # ③ 任务级 → 最终 tags = play_tag + t1_tag
      ...
    - include_tasks: x.yml
      tags: [inc]
      apply: {tags: [inner]}          # ④ include 内部任务的 tags = play_tag + inc + inner
```

**要点**：tags 是**并集**，不是覆盖。

### 6.2 特殊 tag（**必背**）

| tag | 含义 |
|---|---|
| `all` | 所有任务（隐式） |
| `always` | **无论 `--tags` 指定什么都执行**（除非显式 `--skip-tags always`） |
| `never` | **默认不执行**，必须显式 `--tags never` 才跑（用于一次性/危险任务） |
| `tagged` | 只跑已打 tag 的任务 |
| `untagged` | 只跑没打 tag 的任务 |

```bash
ansible-playbook site.yml --tags config              # 只跑 config
ansible-playbook site.yml --tags config,nginx        # 并集
ansible-playbook site.yml --skip-tags slow           # 排除
ansible-playbook site.yml --tags untagged            # 只跑没标签的（找漏标任务）
ansible-playbook site.yml --list-tags                # 列出所有 tag
ansible-playbook site.yml --list-tasks --tags config
```

### 6.3 tags 的坑

1. **handler 受 `--tags` 影响**（见 4.2 第 8 条）→ 关键 handler 加 `tags: always`
2. **`--tags` 与 `gather_facts`**：facts 收集任务隐式带 `always` tag，不会被过滤掉
3. **`include_*` 不加 `apply` 时，子任务没有 tag** → `--tags x` 会跳过整个 include（因为 include 任务本身没 x tag）→ 双重影响
4. **`tags` 与 `when` 组合**：tag 过滤发生在 when 判断之前（被 tag 跳过的任务显示 SKIPPED 且不执行 when）
5. **tag 名不能用变量**（静态解析）；`tags: "{{ t }}"` 在 `import_*` 场景不生效

---

## 7. Check 模式与 Diff

```bash
ansible-playbook site.yml --check                    # -C，预演
ansible-playbook site.yml --check --diff -v          # 预演 + 显示文件差异
ansible-playbook site.yml -CD                        # 简写
```

```yaml
- name: 无论如何都执行（如查询类）
  ansible.builtin.command: cat /etc/redhat-release
  check_mode: no                     # 2.10+ 的关键字（旧名 always_run）
  changed_when: false

- name: 强制显示 diff
  ansible.builtin.template: {...}
  diff: yes

- name: 提供 check 模式下的假返回值
  ansible.builtin.command: /opt/tool status
  register: r
  changed_when: false
  check_mode: no

- name: 用 when 感知 check 模式
  ansible.builtin.debug: {msg: "这是预演"}
  when: ansible_check_mode
```

**check 模式限制（重要）**：
- `command`/`shell`/`raw`/`script` **默认在 check 模式下不执行**（跳过）→ 依赖其 register 结果的后续任务会因变量未定义失败
- 很多模块**不支持 check mode**（文档里有 `Supports Check Mode: yes/no`），会直接 skip 并提示
- `--check` 下 handler 仍可能被触发（因为 copy/template 会「预计 changed」）
- **check 模式不是事务**：不会回滚，只是「预测」
- 变量插值：`--check` 时 facts 仍会收集，但 `register` 的变量可能是 `skipped` → 用 `| default({})` 兜底

**最佳实践**：所有 playbook 必须能 `--check --diff` 通过；CI 里对每个 PR 跑一次 check。

---

## 8. 执行策略与批次控制

### 8.1 `strategy`

| 策略 | 行为 | 场景 |
|---|---|---|
| `linear`（默认） | 所有主机执行完任务 N，才一起进任务 N+1 | 需要严格顺序、输出整齐 |
| `free` | 每台主机独立推进，不等别人 | 无依赖的批量操作，**大幅提速** |
| `debug` | 进入交互式调试器 | 排障 |

```yaml
- hosts: all
  strategy: free            # 或 ansible.builtin.free / ansible.legacy.free
  tasks: [...]
```
```ini
[defaults]
strategy = free             # 全局
```
**坑**：`free` 模式下 `run_once`、`meta: flush_handlers`、`serial` 的语义会变；`add_host` 在 free 下可能不及时生效；日志顺序错乱。生产谨慎使用。

### 8.2 `serial`（滚动）

```yaml
- hosts: web
  serial: 2                    # 每批 2 台
  max_fail_percentage: 25      # 单批失败超过 25% 就中止（默认 0 = 一台失败即停）

- hosts: web
  serial: ["1", "5", "20%"]    # ⭐ 金丝雀：第1批1台，第2批5台，之后每批20%

- hosts: web
  serial: 50%                  # 百分比
```
**坑**：
- `serial` 与 `forks` 独立：`serial: 10` + `forks: 5` → 每批 10 台，但只有 5 台真正并行
- `max_fail_percentage` 是**按批**计算的
- `serial` 下 `run_once` 只在**第一批的第一台**执行
- handlers 在**每批结束时**都会 flush

### 8.3 `throttle` / `run_once` / `order`

```yaml
- hosts: all
  order: sorted                  # inventory/sorted/reverse_sorted/shuffle/random
  tasks:
    - name: 限制并发（打 API 限速场景）
      ansible.builtin.uri: {...}
      throttle: 3                # 该任务最多 3 台并行（也可写在 play/block 级）

    - name: 只跑一次（如查数据库、生成配置）
      ansible.builtin.command: cat /opt/cluster.conf
      run_once: true
      register: cluster_conf     # ⚠️ 只有第一台有这个变量！其他主机没有

    - name: 只跑一次且本地执行（标准姿势）
      ansible.builtin.setup:
      delegate_to: localhost
      run_once: true
```
**`run_once` 三大坑**：
1. register 的变量**只存在于执行的那台主机** → 其他主机访问会 undefined。解决：`run_once` + `delegate_to: localhost` + 用 `set_fact` 广播？也不行。正确做法：`run_once` 后用 `add_host`/`set_fact` 配合 `hostvars` 读取，或者用 `run_once` 结果写文件再 `slurp`
2. `--limit` 会改变「第一台」是谁
3. `serial` 下只在第一批执行

---

## 9. 委托与本地执行

```yaml
# ① delegate_to（推荐）
- name: 在负载均衡上摘掉本节点
  ansible.builtin.lineinfile: {path: /etc/haproxy/haproxy.cfg, ...}
  delegate_to: "{{ groups['lb'][0] }}"

# ② delegate_to + delegate_facts（收集被委托主机的 facts 并存到它名下）
- name: 收集 LB 的 facts
  ansible.builtin.setup:
  delegate_to: lb1
  delegate_facts: true            # facts 存到 lb1 名下，而不是当前主机

# ③ local_action（老写法，不推荐）
- local_action: ansible.builtin.command echo hi
- local_action:
    module: ansible.builtin.copy
    src: local.txt
    dest: /tmp/

# ④ 本地主机清单
- hosts: localhost
  connection: local
  gather_facts: yes               # localhost 的 facts = 控制节点的 facts
```

**关键区别**：
- `delegate_to: X` → **变量作用域仍是当前主机**（用当前主机的 vars 渲染），只是执行位置在 X
- `delegate_facts: true` → 收集的 facts 归到 X 名下
- `local_action` → 变量作用域也是当前主机，但语法容易写错；且不能配 `become` 到远端用户

**典型场景：维护模式滚动发布**
```yaml
- hosts: web
  serial: 1
  pre_tasks:
    - name: 从 LB 摘除
      ansible.builtin.uri: {url: "http://lb/api/disable/{{ inventory_hostname }}", method: POST}
      delegate_to: localhost
    - name: 等连接排空
      ansible.builtin.wait_for: {host: "{{ ansible_host }}", port: 80, state: drained, timeout: 300}
      delegate_to: localhost
  roles: [app_deploy]
  post_tasks:
    - name: 健康检查
      ansible.builtin.uri: {url: "http://{{ ansible_host }}/health", status_code: 200}
      delegate_to: localhost
      register: hc
      until: hc is succeeded
      retries: 10
      delay: 5
    - name: 挂回 LB
      ansible.builtin.uri: {url: "http://lb/api/enable/{{ inventory_hostname }}", method: POST}
      delegate_to: localhost
```

---

## 10. 异步任务（async / poll）

```yaml
- name: 启动长时间任务并等待
  ansible.builtin.command: /opt/scripts/big_migration.sh
  async: 3600              # 最长运行秒数
  poll: 15                 # 每 15 秒查一次状态；0 = 不等（fire-and-forget）
  register: job

- name: 不等待，后台跑（并发做慢操作）
  ansible.builtin.command: /opt/backup.sh
  async: 1800
  poll: 0
  register: bg_job

- name: 稍后统一检查
  ansible.builtin.async_status:
    jid: "{{ item.ansible_job_id }}"
  register: job_result
  until: job_result.finished
  retries: 60
  delay: 10
  loop: "{{ bg_jobs.results }}"

- name: 清理异步状态文件
  ansible.builtin.async_status: {jid: "{{ jid }}", mode: cleanup}
```

**async 规则**：
- 异步状态文件在远端 `~/.ansible_async/`（`ansible_async_dir` fact）
- `poll: 0` 时任务立即返回 `ansible_job_id`，**不检查成功与否** → 必须后续用 `async_status` 查
- **不支持 async 的模块**：需要 poll 的循环？实际上 async 不能与 `loop` 用在**同一个任务**上做并行（`poll: 0` + loop 可以，但每个 item 都是独立 job）
- **Windows 不支持 async**
- async 任务**不能带 `become`**？→ 可以，但 become 的密码交互会有问题
- `serial` + async 组合可以实现「一批机器同时后台跑」
- 超时后 async 任务会被 kill

**并发跑慢任务的经典模式**：
```yaml
- name: 全部后台启动
  ansible.builtin.command: /opt/slow.sh
  async: 3600
  poll: 0
  register: jobs

- name: 等待全部完成
  ansible.builtin.async_status: {jid: "{{ item.ansible_job_id }}"}
  register: results
  until: results.finished
  retries: 120
  delay: 30
  loop: "{{ jobs.results }}"
  loop_control: {label: "{{ item.item }}"}
```

---

## 11. `module_defaults`（批量设模块默认参数）

```yaml
- hosts: k8s_nodes
  module_defaults:
    ansible.builtin.uri:
      validate_certs: no
      timeout: 30
    kubernetes.core.k8s:
      kubeconfig: /etc/kubernetes/admin.conf
      namespace: kube-system
    group/kubernetes.core.k8s:      # ⭐ 按集合的 action group 批量设
      wait: true
    group/aws:                       # amazon.aws / community.aws 定义的组
      region: cn-north-1
    group/ansible.posix:
      # ...
    ansible.builtin.copy:
      owner: root
      group: root
  tasks:
    - ansible.builtin.uri: {url: https://x}    # 自动带上 validate_certs/timeout
```

**要点**：
- `group/<action_group>` 是集合在 `meta/runtime.yml` 里定义的 `action_groups`
- `module_defaults` 可以写在 play / block / task 三级，task 级覆盖 block 级覆盖 play 级
- **不能覆盖任务里显式写的参数**（任务参数优先）
- 常见 group：`group/aws`、`group/k8s`、`group/docker`、`group/clusters`、`group/virtualbox`、`group/libvirt`、`group/acme`、`group/all`（所有模块）
- 查某集合有哪些 group：`ansible-doc -t <collection>.<...>` 或看集合的 `meta/runtime.yml`

---

## 12. 完整生产级 playbook 骨架（可直接抄改）

```yaml
---
# playbooks/deploy_app.yml
- name: 部署应用（滚动 + 健康检查 + 失败回滚）
  hosts: app_servers
  become: true
  gather_facts: true
  gather_subset: ['!all', 'min', 'hardware', 'network']
  serial: "20%"
  max_fail_percentage: 0
  order: inventory
  strategy: linear
  any_errors_fatal: true
  force_handlers: true
  collections:
    - community.general
  module_defaults:
    ansible.builtin.copy: {owner: root, group: root, mode: "0644"}
    ansible.builtin.template: {owner: root, group: root, backup: true}
  environment:
    ANSIBLE_MANAGED: "true"
    HTTPS_PROXY: "{{ proxy_url | default(omit) }}"
  vars:
    app_name: myapp
    app_user: myapp
    release_dir: /opt/{{ app_name }}/releases
    current_link: /opt/{{ app_name }}/current
  vars_files:
    - ../vars/common.yml
  pre_tasks:
    - name: 前置校验
      ansible.builtin.assert:
        that:
          - app_version is defined
          - app_version is version('0.0.1', '>=')
          - ansible_facts['distribution'] in ['Rocky', 'AlmaLinux', 'CentOS', 'Ubuntu']
        fail_msg: "app_version 未定义或系统不支持"
        quiet: true
      tags: [always]

    - name: 备份当前配置
      ansible.builtin.copy:
        src: /etc/{{ app_name }}/app.conf
        dest: /backup/app.conf.{{ ansible_date_time.epoch }}
        remote_src: true
        mode: preserve
      tags: [backup]
      changed_when: false

  roles:
    - role: app_common
    - role: app_deploy
      vars:
        deploy_version: "{{ app_version }}"

  tasks:
    - name: 部署主流程
      block:
        - name: 下载新版本
          ansible.builtin.get_url:
            url: "https://repo/{{ app_name }}-{{ app_version }}.tar.gz"
            dest: "/tmp/{{ app_name }}.tar.gz"
            checksum: "sha256:{{ app_checksum }}"
            mode: "0644"
          register: dl

        - name: 解压到 releases
          ansible.builtin.unarchive:
            src: "/tmp/{{ app_name }}.tar.gz"
            dest: "{{ release_dir }}/{{ app_version }}"
            remote_src: true
            creates: "{{ release_dir }}/{{ app_version }}/bin/app"

        - name: 切换 current 软链
          ansible.builtin.file:
            src: "{{ release_dir }}/{{ app_version }}"
            dest: "{{ current_link }}"
            state: link
            force: true

        - name: 渲染配置
          ansible.builtin.template:
            src: app.conf.j2
            dest: /etc/{{ app_name }}/app.conf
            mode: "0640"
            validate: "{{ current_link }}/bin/app -t -c %s"
          notify: restart app

        - name: 立即应用 handler
          ansible.builtin.meta: flush_handlers

        - name: 健康检查
          ansible.builtin.uri:
            url: "http://127.0.0.1:{{ app_port }}/healthz"
            status_code: 200
            timeout: 5
          register: hc
          until: hc.status == 200
          retries: 12
          delay: 5
          changed_when: false
      rescue:
        - name: 回滚软链
          ansible.builtin.file:
            src: "{{ release_dir }}/{{ rollback_version }}"
            dest: "{{ current_link }}"
            state: link
            force: true
          when: rollback_version is defined

        - name: 重启并告警
          ansible.builtin.systemd: {name: "{{ app_name }}", state: restarted}

        - name: 通知失败
          ansible.builtin.uri:
            url: "{{ alert_webhook }}"
            method: POST
            body_format: json
            body:
              text: "❌ {{ inventory_hostname }} 部署 {{ app_version }} 失败：{{ ansible_failed_result.msg | default('unknown') }}"
          delegate_to: localhost
          ignore_errors: true

        - name: 抛出失败
          ansible.builtin.fail:
            msg: "部署失败并已回滚：{{ ansible_failed_task.name }}"
      always:
        - name: 清理临时文件
          ansible.builtin.file: {path: "/tmp/{{ app_name }}.tar.gz", state: absent}
      tags: [deploy]

  post_tasks:
    - name: 清理旧版本（保留最近 5 个）
      ansible.builtin.shell: |
        ls -1dt {{ release_dir }}/* | tail -n +6 | xargs -r rm -rf
      args:
        executable: /bin/bash
      changed_when: false
      tags: [cleanup, never]     # never：只在显式 --tags cleanup 时才跑

  handlers:
    - name: restart app
      ansible.builtin.systemd:
        name: "{{ app_name }}"
        state: restarted
        daemon_reload: true
      tags: [always]
```

---

## 13. Playbook 语法坑速查

| 坑 | 说明 |
|---|---|
| 忘记 `---` 开头 | 单文档可以不写，多文档必须写 |
| `hosts:` 拼错成 `host:` | 报 "the field 'hosts' is required" |
| `name:` 缺失 | 能跑但输出无法定位，`ansible-lint` 报 `name[play]` |
| 模块名不缩进对齐 | YAML 报错 |
| `- name: x` 下面直接跟 `command: echo hi` 但**又**跟了 `when:`，缩进错位 | `when` 被当成 command 的参数 → 报错或静默失效 |
| 用 Tab 缩进 | YAML **禁止 Tab** |
| `with_items: "{{ list }}"` 与 `loop:` 混用 | 一个任务只能用一种循环 |
| `notify` 的 handler 名拼错 | **静默不触发**（不报错！）→ 用 `ansible-lint` 的 `name[casing]`/`handler` 规则 |
| `become: yes` 但 sudoers 没配 | sudo: a password is required |
| `serial` + `run_once` 期望全局只跑一次 | 实际第一批跑一次 |
| `gather_facts: false` 后用了 `ansible_facts` | undefined |
| `tags: always` 加在 play 上 | 该 play 永远执行，可能不是本意 |
| `vars_files` 里用了 `vars_files` 自己定义的变量 | 优先级不够，只能用 extra vars/清单变量插值 |
