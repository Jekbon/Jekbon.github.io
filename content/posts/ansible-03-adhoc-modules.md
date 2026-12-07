---
title: "Ansible（03）：Ad-Hoc 与高频模块速查"
date: 2026-11-20T09:00:00+08:00
draft: false
description: "ad-hoc 语法与全量参数、任务通用关键字、高频模块手册（参数加坑）、幂等写法对照。"
tags: ["Ansible", "模块"]
series: "Ansible 知识体系"
---

> **本系列（Ansible 知识体系）**：[00 版本基线与知识地图](/posts/ansible-00-version-baseline/) · [01 架构、安装与配置](/posts/ansible-01-arch-install-config/) · [02 清单 Inventory](/posts/ansible-02-inventory/) · [03 Ad-Hoc 与高频模块速查](/posts/ansible-03-adhoc-modules/) · [04 Playbook 语法与关键字](/posts/ansible-04-playbook/) · [05 变量、Facts 与模板引擎](/posts/ansible-05-vars-facts-templating/) · [06 流程控制与错误处理](/posts/ansible-06-control-flow/) · [07 Roles、Collections 与 Vault](/posts/ansible-07-roles-collections-vault/) · [08 连接、提权、Windows 与性能调试](/posts/ansible-08-connection-become-debug/) · [09 版本演进、考点与易错点](/posts/ansible-09-versions-pitfalls/) · [10 自定义模块与插件开发](/posts/ansible-10-module-plugin-dev/) · [11 自测题库](/posts/ansible-11-exam-question-bank/)


---

## 1. ad-hoc 命令语法

```bash
ansible <pattern> -m <module> -a '<args>' [options]
ansible web -m ping
ansible all -m shell -a 'uptime' -b -f 20
ansible node1 -m copy -a 'src=./x.conf dest=/tmp/x.conf mode=0644' -b
```

### 1.1 参数速查（`ansible --help`）

| 参数 | 长格式 | 作用 |
|---|---|---|
| `-i` | `--inventory` | 指定清单（可多次，会合并） |
| `-m` | `--module-name` | 模块名（默认 `command`） |
| `-a` | `--args` | 模块参数，`key=value` 空格分隔 |
| `-u` | `--user` | SSH 用户 |
| `-k` | `--ask-pass` | 询问 **SSH** 密码 |
| `-b` | `--become` | 提权（默认 sudo → root） |
| `-K` | `--ask-become-pass` | 询问 **sudo** 密码 |
| `--become-user` | | 提权到哪个用户（默认 root） |
| `--become-method` | | sudo/su/runas/doas/... |
| `--private-key` / `--key-file` | | 私钥 |
| `-f` | `--forks` | 并发（默认取 cfg，5） |
| `-l` | `--limit` | 限定主机（可用 `@file` 读列表） |
| `-C` | `--check` | 预演不落盘 |
| `-D` | `--diff` | 显示文件差异 |
| `-e` | `--extra-vars` | 额外变量（**最高优先级**） |
| `-t` | `--tags` / `--tree` | ⚠️ ad-hoc 里 `-t` 是 tree（结果落目录），playbook 里才是 tags |
| `-o` | `--one-line` | 单行输出（刷屏时用） |
| `-v/-vv/-vvv/-vvvv` | `--verbose` | 详细程度 |
| `-T` | `--timeout` | 连接超时 |
| `-c` | `--connection` | 连接插件 |
| `-M` | `--module-path` | 自定义模块路径 |
| `--vault-id` / `--ask-vault-pass` / `--vault-password-file` | | 解密 |
| `-B` | `--background` | 异步秒数 |
| `-P` | `--poll` | 轮询间隔 |
| `--list-hosts` | | 只列命中的主机 |
| `--playbook-dir` | | 指定 playbook 目录（影响相对路径） |
| `-h` | `--help` | |

**`ansible-playbook` 独有**：`--syntax-check`、`--list-tasks`、`--list-tags`、`--start-at-task`、`--start-at`、`--step`、`--tags/--skip-tags`、`--flush-cache`、`--force-handlers`、`--skip-tags`、`--task-timeout`（2.20+? 视版本）。

### 1.2 ad-hoc vs playbook 怎么选

| 用 ad-hoc | 用 playbook |
|---|---|
| 一次性查询（uptime、磁盘、版本） | 任何要**重复执行**的操作 |
| 临时应急（重启某服务、清某目录） | 有依赖顺序、有 handler、有条件 |
| 快速验证连通性 | 需要审计、评审、版本控制 |
| 单模块、参数简单 | 参数复杂（嵌套 dict/list） |

**ad-hoc 传复杂参数的技巧**：
```bash
# JSON 形式（含空格/嵌套时必须）
ansible web -m user -a '{"name":"dev","groups":["wheel","docker"],"append":true}' -b

# -a 里带引号的命令
ansible all -m shell -a "df -h | grep -v tmpfs" -o

# 用变量
ansible all -m debug -a "msg='{{ ansible_facts[\"distribution\"] }}'"
# ↑ 转义很痛苦，复杂逻辑一律写 playbook
```

### 1.3 ad-hoc 异步

```bash
ansible web -m command -a '/opt/long_job.sh' -B 3600 -P 0    # 后台跑，不等待
ansible web -m async_status -a 'jid=48732638848428.10317'    # 查状态
ansible web -m async_status -a 'jid=... mode=cleanup'         # 清理
```
> `-B` = `--background` 秒数，`-P 0` = 不轮询（fire-and-forget）。**Windows 不支持 async**。

---

## 2. 任务通用关键字（写在 task 上的，所有模块都能用）

```yaml
- name: 任务名（必写！）
  ansible.builtin.copy:               # ← 模块（推荐 FQCN 全限定名）
    src: a.txt
    dest: /tmp/a.txt
  # ↓↓↓ 以下都是通用关键字 ↓↓↓
  when: env_name == 'prod'
  loop: "{{ items }}"
  loop_control:
    loop_var: item_name
    index_var: idx
    label: "{{ item_name.name }}"
    pause: 1
  register: result
  changed_when: result.rc == 0 and 'created' in result.stdout
  failed_when: "'ERROR' in result.stderr"
  ignore_errors: true
  ignore_unreachable: false
  notify: restart nginx
  tags: [nginx, config]
  become: true
  become_user: root
  become_method: sudo
  delegate_to: localhost
  delegate_facts: false
  run_once: false
  check_mode: false
  diff: true
  environment:
    HTTP_PROXY: http://proxy:3128
  vars:
    tmp_var: x
  no_log: false
  async: 300
  poll: 10
  until: result is succeeded
  retries: 5
  delay: 10
  timeout: 60                 # 任务级超时（秒）
  throttle: 5                 # 限制该任务并发（2.9+）
  any_errors_fatal: false
  connection: ssh
  remote_user: root
  port: 22
  action: ...                 # 少用
  args: {}                    # 少用
  local_action: ...           # 已不推荐，用 delegate_to: localhost
  module_defaults: {}
  debugger: ...               # invoke_from_task 调试器（2.5+）
  notify: ...
```

**记忆口诀**：`when / loop / register / changed_when / failed_when / notify / tags / become / delegate_to / async / until / no_log` 是十二个最常用的。

---

## 3. 模块返回值通用字段

| 字段 | 含义 |
|---|---|
| `changed` | 是否发生了变更（决定 handler 是否触发） |
| `failed` | 是否失败 |
| `skipped` | 是否被跳过（when 为假） |
| `msg` | 人类可读消息 |
| `rc` | 返回码（command/shell 类） |
| `stdout` / `stderr` / `stdout_lines` / `stderr_lines` | 输出 |
| `results` | **循环时**：每个 item 的结果列表 |
| `item` / `ansible_loop_var` | 循环时的当前项 |
| `cmd` | 实际执行的命令 |
| `start` / `end` / `delta` | 时间信息 |
| `warnings` / `deprecations` | 警告/弃用提示 |
| `failed_when_result` / `changed_when_result` | 自定义判定结果 |
| `invocation` | 模块调用参数（`-v` 可见） |
| `diff` | `--diff` 时的前后对比 |
| `exception` | 异常信息；**2.20 起被 `failed_when` 抑制时改名为 `failed_when_suppressed_exception`** |

**循环结果判定**（高频坑）：
```yaml
- register: r
  loop: [a, b]
- assert:
    that:
      - r is changed                              # 任一项 changed 即 True
      - r.results | selectattr('failed') | list | length == 0
      - r.results | map(attribute='stdout') | list == ['ok','ok']
```

---

## 4. 高频模块手册

> 每个模块给：**用途 / 关键参数 / 示例 / 坑**。FQCN 一律写全（`ansible-lint` 规则 `fqcn[action]` 要求）。
> ⚠️ **2.10 起大迁移**：`mount`、`sysctl`、`selinux`、`seboolean`、`authorized_key`、`known_hosts`、`synchronize`、`firewalld`、`iptables`、`acl`、`at`、`patch`、`get_url`? 等已从 `ansible.builtin` **重定向到 `ansible.posix`**；`ufw`/`sefcontext`/`modprobe`/`alternatives`/`npm`? 在 `community.general`；`docker_*` 在 `community.docker`；`k8s` 在 `kubernetes.core`。老 playbook 里写 `mount:` 仍能用（redirect），但**新代码必须写全限定名**。

### 4.1 命令执行类

#### `ansible.builtin.command`
```yaml
- name: 执行命令（不经过 shell）
  ansible.builtin.command: /usr/bin/systemctl status nginx
  args:
    chdir: /opt
    creates: /opt/done.flag      # 文件存在则跳过 → 制造幂等
    removes: /tmp/lock           # 文件不存在则跳过
    stdin: "yes\n"
    executable: /bin/bash        # 指定解释器
    argv: [ls, -l, /tmp]         # 数组形式，避免空格转义问题
  changed_when: false            # 只读命令必须写，否则每次都报 changed
  register: out
```
**坑**：
- **不支持** shell 特性：`|`、`>`、`<`、`&&`、`||`、`$VAR`、`~`、通配符 `*`（`*` 不会被 shell 展开）→ 需要这些就用 `shell`
- **永远返回 changed=true**（无法感知状态）→ 只读命令写 `changed_when: false`，有副作用的用 `creates:`
- 环境变量不继承登录 shell → 需要时 `environment:` 或 `shell`
- 命令里有空格/引号 → 用 `argv:` 最稳

#### `ansible.builtin.shell`
```yaml
- name: 需要管道/重定向时
  ansible.builtin.shell: |
    set -o pipefail
    df -h | awk '$5+0 > 80 {print $6}'
  args:
    executable: /bin/bash        # pipefail 需要 bash，默认是 /bin/sh！
    chdir: /var/log
    creates: /tmp/marked
  changed_when: false
```
**坑**：默认 shell 是 `ansible_shell_executable`（`/bin/sh`）→ `set -o pipefail`、数组、`[[ ]]` 都不可用，必须显式 `executable: /bin/bash`。

#### `ansible.builtin.raw`
```yaml
- ansible.builtin.raw: systemctl restart docker    # 远端不需要 Python！
```
用途：被控端没有 Python（嵌入式、刚装好的机器）、网络设备。缺点：无 changed 语义、无参数校验、不返回结构化数据。

#### `ansible.builtin.script`
```yaml
- ansible.builtin.script: ./scripts/init.sh --mode full    # 脚本在【控制节点】，推到远端执行
  args:
    creates: /var/lib/init.done
    chdir: /opt
    executable: /bin/bash
```
**坑**：脚本来自控制端（和 `copy` + `command` 等价，但一步到位）；`free` strategy 下行为有差异；不适合复杂逻辑（改用 role）。

#### `ansible.builtin.setup`
```yaml
- ansible.builtin.setup:
    gather_subset: ['!all', 'min', 'hardware']    # 排除 all，只要 min+hardware
    filter: 'ansible_*ipv4*'                      # 只匹配这些 fact
    fact_path: /etc/ansible/facts.d               # 自定义 fact 目录
```
常用 subset：`min`、`hardware`、`network`、`virtual`、`local`、`facter`、`ohai`、`date_time`、`env`、`service_mgr`、`!all`、`!min`、`!hardware`。

#### `ansible.builtin.debug`
```yaml
- ansible.builtin.debug: {var: result.stdout_lines}          # 打变量（注意是 var 不是 msg）
- ansible.builtin.debug: {msg: "部署 {{ app_ver }} 到 {{ inventory_hostname }}"}
- ansible.builtin.debug:
    msg: >-
      多行消息，
      自动折行
- ansible.builtin.debug: {var: hostvars, verbosity: 2}        # 仅 -vv 时输出
```
**坑**：`var: x` **不要**写成 `var: "{{ x }}"`（会双重模板化报错）；`msg` 才用 `{{ }}`。2.22 起 **debug 无法显示已注册的 secret**（任何 verbosity 都显示不出来）。

#### `ansible.builtin.assert`
```yaml
- ansible.builtin.assert:
    that:
      - ansible_facts['distribution'] in ['CentOS','Rocky','AlmaLinux']
      - ansible_facts['distribution_major_version'] | int >= 8
      - mem_free_mb > 2048
    fail_msg: "内存不足或系统不支持，拒绝继续"      # 2.9+
    success_msg: "前置检查通过"
    quiet: true                                    # 成功时不输出
```

#### `ansible.builtin.fail`
```yaml
- ansible.builtin.fail: {msg: "不支持的架构 {{ ansible_facts['architecture'] }}"}
  when: ansible_facts['architecture'] not in ['x86_64','aarch64','loongarch64']
```

#### `ansible.builtin.pause`
```yaml
- ansible.builtin.pause: {seconds: 30}
- ansible.builtin.pause: {prompt: "确认已备份？输入 yes 继续"}      # 交互，CI 里禁用
- ansible.builtin.pause: {minutes: 5}
```
**坑**：`prompt` 模式在 `ansible-playbook` 非交互环境（CI）会挂住；`run_once` 隐含（pause 只在第一台执行一次）。

#### `ansible.builtin.set_fact`
```yaml
- ansible.builtin.set_fact:
    node_ip: "{{ ansible_facts['default_ipv4']['address'] }}"
    is_master: true                    # ← 2.19+ 必须用 YAML 布尔，写 "yes" 会得到字符串
    ports: [80, 443]
    cacheable: false                   # true 则写入 fact 缓存，跨 play 保留
```
**坑**：
- `set_fact` 优先级高于 play vars（第 19 级），会覆盖同名变量
- **2.19+ native 模板**：`set_fact: x: "{{ 3 }}"` 得到**整数 3**（以前是字符串 `"3"`）
- `set_fact: x: "yes"` → **字符串 "yes"**（以前自动转布尔 True）→ 用 `x: true` 或 `x: "{{ 'yes' | bool }}"`
- 作用域是**主机级**，只对当前主机后续任务可见

#### `ansible.builtin.meta`
```yaml
- ansible.builtin.meta: flush_handlers      # 立即执行所有已 notify 的 handler
- ansible.builtin.meta: clear_facts
- ansible.builtin.meta: clear_host_errors   # 清除 UNREACHABLE/FAILED 标记，让后续任务继续跑该主机
- ansible.builtin.meta: refresh_inventory   # 重新加载清单（add_host 后）
- ansible.builtin.meta: reset_connection    # 重置持久连接（网络设备排障）
- ansible.builtin.meta: end_play            # 结束整个 play（不报错）
- ansible.builtin.meta: end_host            # 只对当前主机结束
- ansible.builtin.meta: end_batch           # 结束当前 serial 批次
- ansible.builtin.meta: noop                # 什么都不做（占位）
```
**`end_play` 的坑**：`meta: end_play` 在 `run_once` 或 serial 批次里的行为有细微差异；`end_host` 才是「这台机器不玩了」的正确姿势。

#### `ansible.builtin.include_vars`
```yaml
- ansible.builtin.include_vars: group_vars/prod/extra.yml            # 单文件
- ansible.builtin.include_vars:                                       # 目录
    dir: vars/environments
    depth: 2
    files_matching: 'prod_.*\.yml'
    extensions: [yaml, yml, json]     # ⚠️ 2.20+ 必须是 list，字符串已弃用
    ignore_files: [README.md]         # ⚠️ 同上，必须 list
    ignore_unknown_extensions: true
    name: extra_vars                  # 塞进一个命名空间变量
```

#### `ansible.builtin.wait_for` / `wait_for_connection`
```yaml
- ansible.builtin.wait_for:
    host: "{{ db_ip }}"
    port: 5432
    timeout: 300
    delay: 10
    state: started               # started/stopped/drained/present/absent
    msg: "数据库端口未就绪"
    search_regex: 'ready to accept'   # 等日志出现某串
    path: /var/log/app.log
    exclude_hosts: [10.0.0.5]    # state=drained 时用

- ansible.builtin.wait_for_connection:      # 等 SSH 可连（重启后必备）
    timeout: 600
    delay: 30
    connect_timeout: 10
    sleep: 5
```
**区别**：`wait_for` 等**端口/文件/字符串**；`wait_for_connection` 等**Ansible 连接本身可用**（重启后 facts 需要重收）。

#### `ansible.builtin.reboot`
```yaml
- ansible.builtin.reboot:
    msg: "Ansible 触发重启"
    post_reboot_delay: 30
    pre_reboot_delay: 0
    test_command: whoami
    reboot_timeout: 600
    connect_timeout: 10
```
> 一步到位替代 `shell reboot` + `wait_for_connection`。**Windows 用 `ansible.windows.win_reboot`**。

---

### 4.2 文件与目录类

#### `ansible.builtin.copy`
```yaml
- ansible.builtin.copy:
    src: files/nginx.conf              # ① 相对 role/playbook 的 files/ 目录
    dest: /etc/nginx/nginx.conf
    owner: root
    group: root
    mode: "0644"                       # ⚠️ 必须引号
    backup: yes                        # 生成 .bak.时间戳
    force: yes                         # no 则目标存在就跳过
    validate: '/usr/sbin/nginx -t -c %s'   # 落盘前校验，%s 是临时文件路径
    remote_src: no                     # yes 表示 src 在【被控端】（变成远端拷贝）
    directory_mode: "0755"             # 递归创建目录时的权限
    follow: no                       # 是否跟随符号链接
    local_follow: yes
    unsafe_writes: no                  # 目标在不支持原子替换的文件系统（如某些挂载）时开
    decrypt: yes                       # vault 加密的 src 自动解密
    attributes: "+i"                   # 扩展属性
    seuser/setype/selevel/serole: ...  # SELinux 上下文

- ansible.builtin.copy:
    content: |                         # ② 直接给内容
      server { listen 80; }
    dest: /etc/nginx/conf.d/default.conf
    mode: "0644"

- ansible.builtin.copy:
    src: "{{ item }}"                  # ③ 拷贝整个目录：src 末尾加 /
    dest: /opt/app/
    remote_src: yes
  loop: "{{ query('fileglob', 'files/conf.d/*') }}"

- ansible.builtin.copy:
    src: files/app/                    # ④ 目录拷贝（保留结构）
    dest: /opt/app/
    mode: "u=rwX,g=rX,o=rX"            # 符号模式，避免目录/文件同权
```
**坑（超高频）**：
- `src: app/` 和 `src: app` 语义不同 —— **带斜杠拷贝目录内容，不带斜杠拷贝目录本身**（和 rsync 一致）
- `mode: 0644`（无引号）→ YAML 解析成十进制 644 → 权限变成 `-w----r-T`，**灾难**
- 未指定 `mode/owner/group` 时：**新建文件用系统默认 umask；已存在文件保持原权限** → 幂等但不可控，生产建议显式写
- `content` + 含 `{{ }}` 的字符串 → 会被模板化，需要字面量时用 `!unsafe`：`content: !unsafe "{{ not_a_template }}"`
- `validate` 里的 `%s` 必须原样保留
- 大文件建议 `remote_src: yes` + 先 `get_url` 下载，或 `synchronize`

#### `ansible.builtin.file`（**管属性/建删目录/软链，不管内容**）
```yaml
- ansible.builtin.file:
    path: /opt/app/data
    state: directory            # file/directory/link/hard/absent/touch
    owner: app
    group: app
    mode: "0755"
    recurse: yes                # ⚠️ 递归改权限，慎用（会改掉文件里的特殊权限）
    follow: yes
    force: no                   # state=link 时，yes 则覆盖已存在的目标
    src: /opt/app/releases/v1   # state=link 的目标
    state: link
    setype: httpd_sys_content_t # SELinux
```
**坑**：
- `state: touch` **每次都会更新 mtime → 永远 changed**，需要幂等就自己判 stat
- `recurse: yes` 只对 `state: directory` 有效，会改掉所有子文件权限
- `state: absent` 删目录会**递归删除**，路径写错很危险 → 加 `when` 保护
- 建软链必须 `state: link` + `src:` + `path:`

#### `ansible.builtin.template`
```yaml
- ansible.builtin.template:
    src: templates/nginx.conf.j2
    dest: /etc/nginx/nginx.conf
    owner: root
    group: root
    mode: "0644"
    backup: yes
    validate: '/usr/sbin/nginx -t -c %s'
    trim_blocks: yes            # 默认 yes：去掉块标签后的第一个换行
    lstrip_blocks: no           # 默认 no：去掉块标签前的空白
    newline_sequence: "\n"      # Windows 目标用 "\r\n"
    block_start_string / block_end_string / variable_start_string / variable_end_string / comment_start_string / comment_end_string
    force: yes                  # 不常用，会覆盖
    output_encoding: UTF-8
```
**坑**：
- 模板里想输出字面 `{{ }}`（如给 nginx 的变量、给 shell 的 `${}`）→ `{% raw %}{{ x }}{% endraw %}` 或 `{{ '{{' }}`
- `lstrip_blocks: yes` + `trim_blocks: yes` 组合是写循环模板的标配（避免缩进错乱）
- **2.19+ native 模式**：模板结果是**对象**不是字符串 → `{% for %}` 输出列表给 `loop:` 时可能得到真 list 而不是字符串，行为变了（见 05 分册）
- 模板改动会触发 `changed` → 配合 handler 重载服务
- `.j2` 后缀只是约定，不是必须

#### `ansible.builtin.lineinfile`
```yaml
- ansible.builtin.lineinfile:
    path: /etc/ssh/sshd_config
    regexp: '^#?PermitRootLogin'       # ⚠️ 匹配到的【所有】行都会被替换成 line（只保留一行）
    line: 'PermitRootLogin no'
    state: present                       # present/absent
    insertafter: '^#Port'                # BOF/EOF/正则
    insertbefore: BOF
    firstmatch: no                       # yes 则只在第一个匹配处插入
    backrefs: yes                        # ⚠️ 配合 regexp 捕获组，用 \1 引用
    create: no                           # 文件不存在时是否创建
    backup: yes
    owner: root
    group: root
    mode: "0600"
    validate: '/usr/sbin/sshd -t -f %s'
    unsafe_writes: no
```
**backrefs 用法**（改值不改行）：
```yaml
- ansible.builtin.lineinfile:
    path: /etc/sysctl.conf
    regexp: '^(net.ipv4.ip_forward\s*=\s*).*$'
    line: '\g<1>1'
    backrefs: yes
```
**坑**：
- `regexp` 匹配**多行**时会把它们全删掉只留一行 `line` → 想追加多行用 `blockinfile`
- 不带 `regexp` 只做「存在性检查」→ 幂等但无法更新已有值
- `state: absent` + `regexp` 是删除配置行的正确姿势
- 复杂配置文件建议用 `template` 整文件下发，`lineinfile` 只用于第三方软件管理的文件

#### `ansible.builtin.blockinfile`
```yaml
- ansible.builtin.blockinfile:
    path: /etc/hosts
    marker: "# {mark} ANSIBLE MANAGED - internal dns"    # {mark} 会被 BEGIN/END 替换
    block: |
      10.0.0.11 node1
      10.0.0.12 node2
    insertafter: EOF
    create: yes
    mode: "0644"
    backup: yes
    state: present
```
**坑**：`marker` 必须**唯一且稳定**，改了 marker 会残留旧块（需手动清理）；`{mark}` 占位符必须保留。

#### `ansible.builtin.replace`
```yaml
- ansible.builtin.replace:
    path: /etc/app.conf
    regexp: '^(\s*old_key\s*=).*$'
    replace: '\1 new_value'
    after: '^# START'            # 只处理这段之后
    before: '^# END'
    backup: yes
    encoding: utf-8
    validate: '/usr/bin/app -t %s'
```
**2.20 变更**：`replace` 改为**文本模式（unicode）读写和正则匹配**，不再是字节级 → 二进制文件/非 UTF-8 文件会出问题，这类场景改用 `command sed`。

#### `ansible.builtin.get_url`
```yaml
- ansible.builtin.get_url:
    url: https://repo.example.com/app-1.2.3.tar.gz
    dest: /tmp/app.tar.gz
    checksum: sha256:https://repo.example.com/app.tar.gz.sha256   # 或 sha256:<hash>
    mode: "0644"
    owner: app
    force: yes                  # yes：checksum 不同才下载（幂等关键）
    timeout: 30
    use_proxy: yes
    validate_certs: yes
    client_cert / client_key
    headers: {'Authorization': 'Bearer {{ lookup("env","TOKEN") }}'}
    url_username / url_password
    tmp_src / backup
    unredirected_headers: []
```
**坑**：`force: yes`（默认）配合 `checksum` 才是幂等的；不带 checksum 时每次都会 HEAD 校验 Last-Modified。下载到 `dest` 是**目录**时会用 URL 里的文件名。

#### `ansible.builtin.uri`（HTTP 交互，代替 curl）
```yaml
- ansible.builtin.uri:
    url: https://api.example.com/v1/deploy
    method: POST
    body_format: json                 # json/form-urlencoded/form-multipart/raw
    body: {app: "{{ app_name }}", version: "{{ ver }}"}
    headers:
      Authorization: "Bearer {{ api_token }}"
      Content-Type: application/json
    status_code: [200, 201]           # 期望的状态码，否则 failed
    return_content: yes
    validate_certs: yes
    timeout: 30
    follow_redirects: safe
    force_basic_auth: yes
    url_username: admin
    url_password: "{{ vault_admin_pw }}"
    dest: /tmp/response.json          # 保存响应体
    remote_src: no
    creates: /tmp/done                # 幂等
    use_proxy: yes
    unix_socket: /var/run/docker.sock # ⭐ 打本地 socket（K8s/docker API 场景好用）
  register: resp
- assert: {that: ["resp.json.status == 'ok'"]}
```
**坑**：
- 不加 `status_code` 时默认只接受 200
- `body_format: json` + `body:` 给 dict 会自动序列化
- **2.22 变更**：`uri` 不再从响应键里剥离 `no_log` 值（改由全局 secret masking 处理）
- K8s API 场景：`unix_socket` 或 `validate_certs: no` + `ca_path`

#### `ansible.builtin.unarchive` / `archive`
```yaml
- ansible.builtin.unarchive:
    src: files/app.tar.gz          # 控制节点的文件（会先推送）
    dest: /opt/app
    remote_src: yes                # yes：src 在被控端，不推送
    creates: /opt/app/bin/app      # 幂等：存在则跳过
    extra_opts: [--strip-components=1]
    owner: app
    group: app
    mode: "0755"
    copy: no                       # 已弃用，用 remote_src
    validate_certs: yes
    list_files: yes                # 返回解压的文件列表
    keep_newer: no
    exclude: ["*.md"]

- ansible.builtin.archive:
    path: /opt/app
    dest: /backup/app-{{ ansible_date_time.date }}.tar.gz
    format: gz                     # gz/bz2/xz/zip/tar
    remove: no                     # yes = 打包后删源（谨慎）
    exclude_path: [/opt/app/logs]
    force_archive: no
```
**坑**：`unarchive` 需要被控端有 `tar`/`unzip`/`gzip`；`dest` 目录必须已存在（否则先 `file: state=directory`）；`remote_src: no`（默认）时 src 会走 `copy` 逻辑，大文件慢。

#### `ansible.builtin.stat` / `find` / `slurp` / `fetch` / `synchronize` / `tempfile`
```yaml
- ansible.builtin.stat: {path: /etc/app.conf, checksum_algorithm: sha256, get_checksum: yes, follow: no}
  register: st
- debug: {msg: "{{ st.stat.exists }} {{ st.stat.md5 | default('') }}"}

- ansible.builtin.find:
    paths: /var/log/app
    patterns: ['*.log', '*.gz']
    age: 30d                       # 支持 s/m/h/d/w
    age_stamp: mtime
    size: 100M
    recurse: yes
    file_type: file
    contains: 'ERROR'
    exclude: True
    use_regex: no
  register: old_logs
- ansible.builtin.file: {path: "{{ item.path }}", state: absent}
  loop: "{{ old_logs.files }}"

- ansible.builtin.slurp: {src: /etc/hostname}     # 读远端小文件 → base64
  register: f
- set_fact: {remote_hostname: "{{ f.content | b64decode | trim }}"}

- ansible.builtin.fetch:                            # 拉回控制节点
    src: /var/log/messages
    dest: ./collected/
    flat: no                                        # yes 则不加主机名子目录（会覆盖！）
    fail_on_missing: yes
    validate_checksum: yes

- ansible.builtin.synchronize:                      # rsync 封装，大批量文件首选
    src: /opt/app/
    dest: /opt/app/
    mode: push                                      # push/pull
    recursive: yes
    delete: no
    checksum: yes
    compress: yes
    rsync_opts: [--exclude=.git, --bwlimit=10000]
    rsync_path: "sudo rsync"                        # 远端需 root 时
    set_remote_user: yes
    archive: yes
    perms: yes
    owner: no
    group: no
  delegate_to: "{{ inventory_hostname }}"           # ⚠️ synchronize 语义特殊

- ansible.builtin.tempfile: {state: directory, suffix: build, path: /var/tmp}
  register: tmp
```
**坑**：
- `synchronize` 是 `ansible.posix.synchronize`，**必须理解 `delegate_to`**：默认它会 delegate 到 inventory_hostname，`mode: pull` 时方向反过来
- `slurp` 只适合小文件（整个读进内存 + base64）
- `fetch` 的 `flat: yes` 多主机会互相覆盖

---

### 4.3 软件包管理

#### `ansible.builtin.dnf` / `yum` / `apt` / `package`
```yaml
# RHEL 系（core 2.20+ 推荐 dnf5 在 Fedora/RHEL10）
- ansible.builtin.dnf:
    name:
      - nginx
      - nginx-mod-stream
      - "python3-{{ ver }}"          # 变量拼版本
    state: present                    # present/absent/latest/installed/removed
    enablerepo: epel
    disablerepo: base
    exclude: kernel*
    update_cache: no
    validate_certs: yes
    allow_downgrade: no
    security: no                      # yes = 只装安全更新
    bugfix: no
    download_only: no
    installroot: /
    releasever: "9"
    lock_timeout: 30                  # ⭐ 避免 dnf 锁等待卡死
    cache_only: no
    # install_repoquery: 已在 2.20 移除

- ansible.builtin.yum:                # RHEL7/老系统
    name: "@Development Tools"        # 支持组
    state: present
    # keepcache 在 yum_repository 里已于 2.20 移除

# Debian 系
- ansible.builtin.apt:
    name: [nginx, curl]
    state: present
    update_cache: yes
    cache_valid_time: 3600            # ⭐ 缓存有效期内不重复 apt update（幂等+提速）
    autoremove: yes
    autoclean: yes
    purge: no                         # yes = 连配置一起删
    force: no
    dpkg_options: 'force-confold,force-confdef'   # 保留已有配置
    default_release: bookworm
    install_recommends: no
    allow_downgrade: no
    deb: /tmp/pkg.deb                 # 装本地 deb 包
    only_upgrade: no
    fail_on_autoremove: no

- ansible.builtin.apt_repository:
    repo: 'deb https://nginx.org/packages/debian {{ ansible_facts.distribution_release }} nginx'
    state: present
    filename: nginx
    update_cache: yes
    mode: "0644"
    validate_certs: yes

# 通用（跨发行版，按 fact 自动选后端）
- ansible.builtin.package: {name: git, state: present}
```
**坑**：
- **`state: latest` 是反模式**：每次运行都可能升级 → 不幂等、可能引入不兼容版本。生产用 `state: present` + 显式版本号，升级单独做一个 play
- `apt` 必须先 `update_cache: yes`（配合 `cache_valid_time` 才幂等）
- 并发跑 `dnf`/`apt` 会抢锁 → 用 `lock_timeout`，或 `serial` 限制并发
- `package` 模块不知道各后端特有参数（如 `enablerepo`）→ 需要时直接用具体模块

#### `ansible.builtin.pip`
```yaml
- ansible.builtin.pip:
    name:
      - requests>=2.28
      - pyyaml==6.0.1
    state: present                    # present/absent/latest/forcereinstall
    virtualenv: /opt/app/venv
    virtualenv_command: python3 -m venv
    virtualenv_site_packages: no
    executable: pip3
    extra_args: "--index-url https://mirrors.aliyun.com/pypi/simple/ --trusted-host mirrors.aliyun.com"
    requirements: /opt/app/requirements.txt
    chdir: /opt/app
    umask: "0022"
    break_system_packages: no          # ⭐ PEP668（Debian12/RHEL9+）系统 Python 保护，需要时开
```
**坑**：现代发行版系统 Python 是 externally-managed → **一律用 `virtualenv:`**，别往系统 Python 里装。

#### `ansible.builtin.yum_repository` / `rpm_key` / `snap`
```yaml
- ansible.builtin.yum_repository:
    name: epel
    description: EPEL 9
    baseurl: https://mirrors.aliyun.com/epel/$releasever/Everything/$basearch/
    gpgcheck: yes
    gpgkey: https://mirrors.aliyun.com/epel/RPM-GPG-KEY-EPEL-9
    enabled: yes
    file: epel                 # 写到 /etc/yum.repos.d/<file>.repo
    priority: 10
    # keepcache 已于 2.20 移除

- ansible.builtin.rpm_key: {key: /tmp/RPM-GPG-KEY-EPEL-9, state: present, validate_certs: yes}
- community.general.snap: {name: [code, yq], classic: no, state: present, channel: latest/stable}
```

---

### 4.4 服务与进程

#### `ansible.builtin.systemd` / `systemd_service`
```yaml
- ansible.builtin.systemd:
    name: nginx
    state: started                 # started/stopped/restarted/reloaded
    enabled: yes
    masked: no                     # yes = 屏蔽服务
    daemon_reload: yes             # ⭐ 改了 unit 文件必须 yes
    force: no
    scope: system                  # system/user
    no_block: no

- ansible.builtin.systemd:         # 下发 unit 后启用
    name: myapp.service
    daemon_reload: yes
    enabled: yes
    state: started
```
> `ansible.builtin.systemd_service` 是 2.11+ 的新名字（`systemd` 仍作为别名保留）。

**坑**：
- 只写 `state: restarted` 不写 `daemon_reload` → 改了 unit 文件不生效
- `systemd` 模块**不会**因为你改了配置文件而重启服务 → 必须配 handler + notify
- user 级服务需要 `scope: user` + `become_user` + `XDG_RUNTIME_DIR` 环境变量

#### `ansible.builtin.service`（通用，兼容 sysvinit/upstart/systemd）
```yaml
- ansible.builtin.service: {name: sshd, state: started, enabled: yes, pattern: 'sshd', arguments: '', sleep: 0}
```
**坑**：`service` 模块**不支持 daemon_reload** → systemd 系统优先用 `systemd` 模块。

#### `ansible.builtin.supervisorctl`
```yaml
- ansible.builtin.supervisorctl: {name: 'myapp:*', state: restarted, config: /etc/supervisord.conf, supervisorctl_path: /usr/bin/supervisorctl}
```

---

### 4.5 用户、组、密钥

#### `ansible.builtin.user`
```yaml
- ansible.builtin.user:
    name: devops
    comment: "Ansible 管理账号"
    uid: 2001
    group: devops                  # 主组
    groups: [wheel, docker]        # 附加组
    append: yes                    # ⭐ no(默认) 会把附加组重置为只这里列的！
    shell: /bin/bash
    home: /home/devops
    create_home: yes               # 旧名 createhome
    move_home: no
    password: "{{ 'S3cr3tP@ss' | password_hash('sha512', 65534 | random(seed=inventory_hostname) | string) }}"
    update_password: always        # always/on_create
    expires: 0                     # 0 = 永不过期
    system: no
    state: present
    generate_ssh_key: yes
    ssh_key_bits: 4096
    ssh_key_type: ed25519
    ssh_key_file: .ssh/id_ed25519
    ssh_key_comment: "ansible-managed"
    ssh_key_passphrase: null
    non_unique: no
    remove: no                     # state=absent 时是否删 home
    force: no                      # state=absent 时是否杀掉进程
    skeleton: /etc/skel
    umask: "0022"
    password_expire_max: 90
    password_lock: no
    authorization: ...
```
**坑**：
- **`groups` + `append: no`（默认）会移除用户在其他组的成员资格** → 生产必写 `append: yes`
- `password` 必须是**哈希**，不是明文（用 `password_hash` filter，且存 vault）
- `password_lock`/`update_password: on_create` 组合用于「只在创建时设密码」
- 删除用户：`state: absent` + `remove: yes`（删 home）+ `force: yes`（杀进程）

#### `ansible.builtin.group`
```yaml
- ansible.builtin.group: {name: devops, gid: 2001, state: present, system: no, non_unique: no, local: no}
```

#### `ansible.posix.authorized_key`
```yaml
- ansible.posix.authorized_key:
    user: devops
    key: "{{ lookup('file', 'files/keys/devops.pub') }}"     # 或 URL / 多行
    state: present
    exclusive: no                    # yes = 删除其他所有 key（危险）
    manage_dir: yes
    path: /home/devops/.ssh/authorized_keys
    options: ['from="10.0.0.0/8"', 'no-port-forwarding']
    key_options: ...                 # 旧名
    validate_certs: yes
    comment: "ansible-managed"

# 多 key 一次下发（推荐写法）
- ansible.posix.authorized_key:
    user: devops
    key: "{{ item }}"
  loop: "{{ query('fileglob', 'files/keys/*.pub') | map('extract', ...) }}"
```

#### `ansible.builtin.known_hosts`（现 `ansible.builtin.known_hosts`）
```yaml
- ansible.builtin.known_hosts:
    path: /home/devops/.ssh/known_hosts
    name: "{{ ansible_host }}"
    key: "{{ lookup('pipe', 'ssh-keyscan -t rsa,ed25519 ' ~ ansible_host ~ ' 2>/dev/null') }}"
    state: present
    hash_host: yes
```

---

### 4.6 系统配置

#### `ansible.builtin.hostname`
```yaml
- ansible.builtin.hostname: {name: "node1", use: systemd}   # systemd/systemctl/hostnamectl/debian/redhat/sles/openbsd/solaris
```
**坑**：改了 hostname 后 **facts 缓存里的旧值还在** → `meta: clear_facts` 或 `gather_facts` 重跑。

#### `ansible.builtin.timezone` / `cron` / `at`
```yaml
- ansible.builtin.timezone: {name: Asia/Shanghai}

- ansible.builtin.cron:
    name: "backup db"                # ⭐ 必写！name 是幂等标识，改了会产生重复条目
    user: root
    minute: "30"
    hour: "2"
    day: "*"
    month: "*"
    weekday: "1-5"
    job: "/opt/scripts/backup.sh >> /var/log/backup.log 2>&1"
    special_time: reboot             # 与 minute/hour 互斥：reboot/annually/yearly/monthly/weekly/daily/hourly
    state: present                   # present/absent
    disabled: no                     # yes = 注释掉
    cron_file: myapp                 # 写到 /etc/cron.d/myapp（系统级，推荐）
    insertafter: ...
    env: {PATH: '/usr/local/bin:/usr/bin'}   # 也可用单独任务设 env

# 设置环境变量（独立任务）
- ansible.builtin.cron: {name: PATH, env: yes, value: '/usr/local/bin:/usr/bin', user: root, cron_file: myapp}

- ansible.posix.at: {command: '/opt/scripts/x.sh', count: 5, units: minutes, unique: yes, state: present}
```
**坑**：`cron` 的 `name` 是识别已有条目的唯一手段 → 无名任务重复执行会产生重复 cron；`job` 里的 `%` 需要转义。

#### `ansible.posix.sysctl`
```yaml
- ansible.posix.sysctl:
    name: net.ipv4.ip_forward
    value: "1"                       # ⚠️ 加引号
    state: present
    sysctl_set: yes                  # ⭐ 立即生效（否则只写文件）
    sysctl_file: /etc/sysctl.d/99-ansible.conf   # 推荐独立文件，不污染 /etc/sysctl.conf
    reload: yes
    verify: yes
```

#### `ansible.posix.mount`
```yaml
- ansible.posix.mount:
    path: /data                       # 挂载点
    src: 10.0.1.100:/export/data      # 设备/NFS 路径/UUID=xxx
    fstype: nfs4
    opts: rw,_netdev,noatime,rsize=1048576,wsize=1048576,hard,intr
    state: mounted                    # present(只写 fstab)/mounted(写 fstab + 立即挂载)/absent/unmounted(卸载但留 fstab)/remounted
    boot: yes                         # no → 加 _netdev/noauto
    dump: "0"
    passno: "0"
    fstab: /etc/fstab
    backup: yes
```
**坑**：
- `state: mounted` 会尝试立即挂载 → 网络存储不可达时任务失败
- `opts` 变更后需要 `state: remounted` 才生效
- NFS 需要客户端装 `nfs-utils`/`nfs-common`
- `src` 用 UUID 更稳（设备名可能漂移）

#### `ansible.posix.selinux` / `seboolean` / `community.general.sefcontext` / `ansible.posix.acl`
```yaml
- ansible.posix.selinux: {policy: targeted, state: enforcing}   # enforcing/permissive/disabled
- ansible.posix.seboolean: {name: httpd_can_network_connect, state: yes, persistent: yes}
- community.general.sefcontext: {target: '/opt/app(/.*)?', setype: httpd_sys_content_t, state: present, reload: yes}
- ansible.posix.acl: {path: /opt/app, entity: devops, etype: user, permissions: rwx, state: present, recursive: yes}
```
**坑**：`sefcontext` 只改规则不立即生效 → 需要 `restorecon`（`reload: yes` 会做）。

---

### 4.7 防火墙

#### `ansible.posix.firewalld`
```yaml
- ansible.posix.firewalld:
    zone: public
    service: http
    permanent: yes                # ⭐ 写配置文件（重启后生效）
    immediate: yes                # ⭐ 立即生效（运行时）
    state: enabled                # enabled/disabled

- ansible.posix.firewalld:        # 端口
    port: 8080/tcp
    permanent: yes
    immediate: yes
    state: enabled

- ansible.posix.firewalld:        # 富规则
    rich_rule: 'rule family=ipv4 source address=10.0.0.0/8 port port=6443 protocol=tcp accept'
    permanent: yes
    immediate: yes
    state: enabled

- ansible.posix.firewalld: {source: 10.0.0.0/24, zone: trusted, permanent: yes, immediate: yes, state: enabled}
- ansible.posix.firewalld: {interface: eth0, zone: internal, permanent: yes, state: enabled}
- ansible.posix.firewalld: {masquerade: yes, permanent: yes, immediate: yes, state: enabled}
- ansible.posix.firewalld: {port_forward: [{port: 80, to_port: 8080, protocol: tcp}], permanent: yes, state: enabled}
```
**坑**：**`permanent` 和 `immediate` 必须同时 yes**，只写一个会导致「重启后失效」或「当前不生效」；被控端需要 `firewalld` 服务在跑；`firewalld` 与 `iptables`/`nftables` 直连规则冲突。

#### `ansible.posix.iptables` / `community.general.ufw`
```yaml
- ansible.posix.iptables:
    chain: INPUT
    source: 10.0.0.0/8
    destination_port: 6443
    protocol: tcp
    jump: ACCEPT
    comment: "k8s api from internal"
    action: insert              # insert/append
    rule_num: 1
    ip_version: ipv4
    ctstate: [NEW]
- community.general.ufw: {rule: allow, port: "22", proto: tcp, from_ip: '10.0.0.0/8', state: enabled}
```
> `iptables` 模块**不持久化** → 需要额外装 `iptables-services`/`netfilter-persistent` 并保存。生产优先 `firewalld`/`ufw`/`nftables`。

---

### 4.8 容器与 K8s（你的日常场景）

```yaml
# Docker（community.docker）
- community.docker.docker_container:
    name: minio
    image: minio/minio:latest
    state: started
    restart_policy: unless-stopped
    ports: ["12888:9000", "12889:9001"]
    volumes: ["/data/minio:/data"]
    env: {MINIO_ROOT_USER: admin, MINIO_ROOT_PASSWORD: "{{ vault_minio_pw }}"}
    command: server /data --console-address ":9001"
    recreate: no                    # 配置变了才重建
    purge_networks: no
    networks: [{name: bridge}]
    log_driver: json-file
    log_options: {'max-size': '100m', 'max-file': '3'}
    memory: 4g
    restart: no
- community.docker.docker_image: {name: minio/minio, tag: latest, source: pull, force_source: no}
- community.docker.docker_compose_v2: {project_src: /opt/stack, state: present, pull: always}
- community.docker.docker_login: {registry_url: https://harbor.local, username: "{{ u }}", password: "{{ p }}", validate_certs: no}
- community.docker.docker_prune: {images: yes, containers: yes, volumes: no, builder_cache: yes}

# Kubernetes（kubernetes.core）
- kubernetes.core.k8s:
    state: present
    definition: "{{ lookup('template', 'deploy.yaml.j2') }}"      # 直接给 YAML 定义
    namespace: default
    wait: yes
    wait_timeout: 300
    force: no
    server_side_apply: {force_conflicts: true}                   # ⭐ SSA，避免 last-applied 冲突
    validate: {strict: yes}
    kubeconfig: /etc/kubernetes/admin.conf
- kubernetes.core.k8s_info: {kind: Pod, namespace: kube-system, label_selectors: [app=coredns]}
- kubernetes.core.kubectl: {command: 'rollout status deploy/nginx', namespace: default}
- kubernetes.core.helm: {name: ingress-nginx, chart_ref: ingress-nginx/ingress-nginx, release_namespace: ingress, values: {...}}
- kubernetes.core.k8s_drain / k8s_cordon / k8s_taint / k8s_scale / k8s_exec / k8s_cp / k8s_rollback
```
**坑**：
- `kubernetes.core.k8s` 需要控制节点有 `kubectl`（部分操作）+ Python `kubernetes` 客户端库 → **装在 EE 里最省心**
- `definition:` 与 `src:` 二选一；`src` 支持多文档 YAML
- 修改已存在资源时 `force: yes` 是**替换**（delete+create），慎用
- 用 `server_side_apply` 可避免 `metadata.annotations` 冲突问题

---

## 5. 幂等性写法对照表（**核心心法**）

| ❌ 不幂等 | ✅ 幂等 |
|---|---|
| `shell: echo 'vm.max_map_count=262144' >> /etc/sysctl.conf` | `ansible.posix.sysctl: {name: vm.max_map_count, value: '262144', sysctl_set: yes}` |
| `shell: systemctl enable --now nginx` | `systemd: {name: nginx, enabled: yes, state: started}` |
| `shell: useradd devops` | `user: {name: devops, state: present}` |
| `shell: mkdir -p /opt/app && chown -R app:app /opt/app` | `file: {path: /opt/app, state: directory, owner: app, group: app, mode: "0755"}` |
| `shell: iptables -A INPUT -p tcp --dport 80 -j ACCEPT` | `firewalld: {service: http, permanent: yes, immediate: yes, state: enabled}` |
| `shell: crontab -l \| { cat; echo '...' } \| crontab -` | `cron: {name: backup, job: '...', minute: '30', hour: '2'}` |
| `command: /opt/install.sh` | `command: {argv: [/opt/install.sh], creates: /opt/.installed}` |
| `shell: sed -i 's/old/new/' /etc/x.conf` | `replace: {path: /etc/x.conf, regexp: 'old', replace: 'new'}` 或 `lineinfile` |
| `copy` 后 `shell: systemctl restart x` | `copy` + `notify: restart x`（handler 只在 changed 时触发） |
| `shell: curl -X POST http://api/deploy` | `uri: {..., creates: /var/lib/deploy_done}` 或先检查状态再决定 |
| `yum: {name: x, state: latest}` | `yum: {name: 'x-1.2.3', state: present}` + 单独的升级 play |
| 只读命令不写 `changed_when` | `changed_when: false` |

**判断幂等的三连问**：
1. 连跑两次，第二次的 `changed` 是不是全 `0`？
2. 中途 Ctrl+C 后再跑，能不能恢复到期望状态？
3. `--check --diff` 的输出，是不是只有真正需要改的部分？

---

## 6. 模块查找与自查工具

```bash
ansible-doc -l | wc -l                       # 可用模块总数（社区包约 3000+）
ansible-doc -l | grep -i k8s                 # 按关键字搜模块
ansible-doc -s ansible.builtin.file          # 参数速查片段（最实用！可直接粘贴）
ansible-doc ansible.builtin.copy             # 完整文档 + EXAMPLES
ansible-doc -t module -j ansible.builtin.uri # JSON 格式（脚本化处理）
ansible-doc -t lookup ansible.builtin.file   # 查 lookup
ansible-doc -t filter ansible.builtin.to_json# 查 filter
ansible-doc -t test ansible.builtin.defined  # 查 test
ansible-doc -t connection ansible.builtin.ssh# 查连接插件
ansible-doc -F                               # 列出所有模块的简短描述
ansible-doc -M                               # 列出 metadata

# 集合里的模块
ansible-doc kubernetes.core.k8s
ansible-doc community.general.ufw
ansible-galaxy collection list               # 已装的集合及版本
```
