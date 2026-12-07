---
title: "Ansible（10）：自定义模块与插件开发"
date: 2026-11-27T09:00:00+08:00
draft: false
description: "何时该自己写、19 种插件类型、Python 模块完整开发、各类插件、module_utils、Collection 打包发布、ansible-test 测试体系与模块调试技巧。"
tags: ["Ansible", "开发", "插件"]
series: "Ansible 知识体系"
---

> **本系列（Ansible 知识体系）**：[00 版本基线与知识地图](/posts/ansible-00-version-baseline/) · [01 架构、安装与配置](/posts/ansible-01-arch-install-config/) · [02 清单 Inventory](/posts/ansible-02-inventory/) · [03 Ad-Hoc 与高频模块速查](/posts/ansible-03-adhoc-modules/) · [04 Playbook 语法与关键字](/posts/ansible-04-playbook/) · [05 变量、Facts 与模板引擎](/posts/ansible-05-vars-facts-templating/) · [06 流程控制与错误处理](/posts/ansible-06-control-flow/) · [07 Roles、Collections 与 Vault](/posts/ansible-07-roles-collections-vault/) · [08 连接、提权、Windows 与性能调试](/posts/ansible-08-connection-become-debug/) · [09 版本演进、考点与易错点](/posts/ansible-09-versions-pitfalls/) · [10 自定义模块与插件开发](/posts/ansible-10-module-plugin-dev/) · [11 自测题库](/posts/ansible-11-exam-question-bank/)


---

## 1. 先别急着写模块（决策树）

```text
需求：我要自动化 X
   │
   ├─ ① 已有模块能做吗？
   │     ansible-doc -l | grep -i <关键字>
   │     ansible-galaxy search <关键字>
   │     → 90% 的运维需求 community.general / ansible.posix / 各云厂商 collection 已覆盖
   │
   ├─ ② 能用 shell/command + 护栏做幂等吗？
   │     command: {argv: [...], creates: /var/lib/x.done}
   │     + changed_when / failed_when
   │     → 一次性脚本、无复杂参数的场景足够，别过度设计
   │
   ├─ ③ 需要复杂参数校验 / 结构化返回 / 真正的状态比对？
   │     → 写【模块】（在被控端执行）
   │
   ├─ ④ 需要在【控制端】预处理、读本地文件、模板化、按平台分发到不同模块？
   │     → 写【action plugin】
   │
   ├─ ⑤ 需要从外部数据源取值填进 playbook？
   │     → 写【lookup plugin】
   │
   ├─ ⑥ 需要新的数据转换 / 判断？
   │     → 写【filter / test plugin】（最轻量，几十行搞定）
   │
   ├─ ⑦ 机器列表来自内部 CMDB / 自研平台？
   │     → 写【inventory plugin】
   │
   └─ ⑧ 需要改变输出格式 / 上报到监控 / 自定义执行顺序？
         → 写【callback / strategy plugin】
```

**成本判断**：一个能过 `ansible-test sanity` 的合格模块 ≈ 300-600 行（含文档、check mode、diff、错误处理、测试）。**低于这个投入的场景，用 shell + `changed_when` 更划算**。

### 1.1 模块 vs 插件 vs action plugin（**最容易混**）

| | 运行位置 | 语言 | 打包方式 | 通信 |
|---|---|---|---|---|
| **Module（模块）** | **被控节点**（推过去执行） | 任意（Python/PowerShell 才能进 Ansible 官方） | `plugins/modules/` | 返回 JSON 到 stdout |
| **Module utils** | 被控节点（随模块一起打包） | Python/PS | `plugins/module_utils/` | 被模块 import |
| **Action plugin** | **控制节点** | Python | `plugins/action/` | 可调用模块，可纯控制端完成 |
| 其他 17 类插件 | **控制节点** | Python | `plugins/<type>/` | 引擎内部 API |

> **注意**：模块虽然叫「module」，但在插件体系里也被归为一类（官方列出 19 类，其中包含 modules 和 module utilities）。

**执行链**：`task → action plugin（控制端）→ 若需要则推送 module（被控端）→ module 返回 JSON → action plugin 后处理 → callback 输出`

大多数模块**没有对应的 action plugin**，引擎用默认的 `ansible.legacy.<module>` / `ansible.builtin.<module>` action 处理。

---

## 2. 19 种插件类型全表

来源：官方 [Working with plugins](https://docs.ansible.com/projects/ansible/latest/plugins/plugins.html)

| # | 类型 | 运行位置 | 作用 | 典型例子 |
|---|---|---|---|---|
| 1 | **action** | 控制端 | 任务执行的前后处理，可决定是否/如何调用模块 | `template`（控制端渲染再调 copy）、`assemble`、`package`（按 fact 分发到 yum/apt） |
| 2 | **become** | 控制端 | 定义特权提升方式 | `sudo`、`su`、`runas`、`doas`、`enable` |
| 3 | **cache** | 控制端 | facts / inventory 缓存后端 | `jsonfile`、`redis`、`memcached` |
| 4 | **callback** | 控制端 | 响应事件，改输出/写日志/上报 | `default`、`yaml`、`json`、`profile_tasks`、`junit`、`log_plays` |
| 5 | **cliconf** | 控制端 | 网络设备 CLI 交互适配 | `ansible.netcommon.cli_config`? → `cisco.ios.ios`、`arista.eos.eos` |
| 6 | **connection** | 控制端 | 怎么连到目标 | `ssh`、`paramiko`、`local`、`winrm`、`psrp`、`network_cli`、`docker`、`kubectl` |
| 7 | **docs fragments** | 控制端 | 文档片段复用（`extends_documentation_fragment`） | `action_common_attributes`、`files` |
| 8 | **filter** | 控制端 | Jinja2 filter | `to_json`、`regex_replace`、`combine`、`2.22 新增 register_secret/mask_secrets` |
| 9 | **httpapi** | 控制端 | REST API 类网络设备 | `cisco.nxos.nxos`、`fortinet.fortios` |
| 10 | **inventory** | 控制端 | 提供主机与变量 | `ini`、`yaml`、`auto`、`constructed`、`aws_ec2`、`k8s` |
| 11 | **lookup** | 控制端 | 从外部源取数据 | `file`、`env`、`pipe`、`first_found`、`vault`、`password` |
| 12 | **modules** | **被控端** | 实际干活 | `copy`、`file`、`systemd`、`uri` |
| 13 | **module utilities** | 被控端 | 模块共享代码 | `ansible.module_utils.basic`、`_urls`、`common` |
| 14 | **netconf** | 控制端 | NETCONF 设备适配 | `junipernetworks.junos`、`ansible.netcommon` |
| 15 | **shell** | 控制端 | 目标 shell 语法适配 | `sh`、`csh`、`fish`、`powershell` |
| 16 | **strategy** | 控制端 | 任务调度顺序 | `linear`、`free`、`debug` |
| 17 | **terminal** | 控制端 | 网络设备终端交互（提示符、分页） | `cisco.ios`、`vyos` |
| 18 | **test** | 控制端 | Jinja2 test | `defined`、`version`、`succeeded`、`match` |
| 19 | **vars** | 控制端 | 给主机/组注入变量 | `host_group_vars`（读 group_vars/host_vars）、`include_vars`? |

**查文档**：
```bash
ansible-doc -t action -l
ansible-doc -t lookup ansible.builtin.file
ansible-doc -t filter ansible.builtin.to_json
ansible-doc -t inventory ansible.builtin.ini
ansible-doc -t callback ansible.builtin.default
```

---

## 3. Python 模块开发全流程

### 3.1 文件放哪

| 场景 | 路径 |
|---|---|
| 项目内自用 | `<playbook_dir>/library/my_module.py` |
| 全局自用 | `~/.ansible/plugins/modules/` 或 `library = ` 配置项 |
| role 内 | `roles/<role>/library/my_module.py` |
| collection 内 | `ansible_collections/<ns>/<col>/plugins/modules/my_module.py` |

```ini
# ansible.cfg 可加多个路径（冒号分隔）
[defaults]
library = ./library:~/.ansible/plugins/modules:/usr/share/ansible/plugins/modules
```

### 3.2 完整可运行示例（**生产级模板，直接抄**）

一个真实场景：**幂等管理 nginx vhost**（含 check mode、diff、backup、文件属性、参数校验）。

```python
#!/usr/bin/python
# -*- coding: utf-8 -*-

# Copyright: (c) 2026, Your Name <you@example.com>
# GNU General Public License v3.0+ (see COPYING or https://www.gnu.org/licenses/gpl-3.0.txt)

from __future__ import absolute_import, division, print_function
__metaclass__ = type

DOCUMENTATION = r'''
---
module: nginx_vhost
short_description: 管理 nginx 虚拟主机配置文件
version_added: "1.0.0"
description:
  - 在 nginx 的 conf.d 目录下创建、更新或删除一个虚拟主机配置文件。
  - 支持 check mode、diff、backup，以及标准的文件属性参数。
  - 该模块是幂等的：内容一致时不做任何变更。
options:
  name:
    description:
      - 虚拟主机名称，同时作为配置文件名（C(<name>.conf)）。
    required: true
    type: str
  server_name:
    description:
      - 该虚拟主机响应的域名列表。
    type: list
    elements: str
    default: []
  listen:
    description:
      - 监听端口。
    type: int
    default: 80
    choices: [80, 443, 8080, 8443]
  root:
    description:
      - 站点根目录。与 I(proxy_pass) 互斥。
    type: path
  proxy_pass:
    description:
      - 反向代理目标。与 I(root) 互斥。
    type: str
  ssl_cert:
    description:
      - SSL 证书路径。指定时必须同时指定 I(ssl_key)。
    type: path
  ssl_key:
    description:
      - SSL 私钥路径。
    type: path
  state:
    description:
      - 目标状态。
    type: str
    choices: [present, absent]
    default: present
  conf_dir:
    description:
      - nginx 配置目录。
    type: path
    default: /etc/nginx/conf.d
  backup:
    description:
      - 修改前是否备份原文件。
    type: bool
    default: false
  validate:
    description:
      - 落盘前的校验命令，C(%s) 会被替换为临时文件路径。
    type: str
    default: 'nginx -t -c /etc/nginx/nginx.conf'
  # 标准文件属性（owner/group/mode/secontext/attributes）
  # 由 add_file_common_args=True 自动注入
author:
  - Your Name (@yourgithub)
extends_documentation_fragment:
  - action_common_attributes
  - action_common_attributes.files
  - files
attributes:
  check_mode:
    support: full
  diff_mode:
    support: full
  platform:
    platforms: posix
notes:
  - 需要被控端已安装 nginx（用于 validate）。
seealso:
  - module: ansible.builtin.template
  - module: ansible.builtin.copy
'''

EXAMPLES = r'''
- name: 创建一个静态站点
  mycompany.nginx.nginx_vhost:
    name: www
    server_name: [www.example.com, example.com]
    root: /var/www/html
    owner: nginx
    group: nginx
    mode: "0644"
    state: present
  notify: reload nginx

- name: 创建反向代理站点
  mycompany.nginx.nginx_vhost:
    name: api
    server_name: [api.example.com]
    listen: 443
    proxy_pass: http://127.0.0.1:8080
    ssl_cert: /etc/pki/tls/certs/api.crt
    ssl_key: /etc/pki/tls/private/api.key
    backup: true

- name: 删除站点
  mycompany.nginx.nginx_vhost:
    name: legacy
    state: absent
'''

RETURN = r'''
path:
  description: 被管理的配置文件路径。
  returned: always
  type: str
  sample: /etc/nginx/conf.d/www.conf
backup_file:
  description: 备份文件路径，未备份时不返回。
  returned: changed and backup is true
  type: str
  sample: /etc/nginx/conf.d/www.conf.12345.2026-11-27@14:30:00~
diff:
  description: 文件前后差异（--diff 时）。
  returned: changed and diff mode
  type: dict
  sample: {"before": "...", "after": "..."}
'''

import os
import shutil
import tempfile

from ansible.module_utils.basic import AnsibleModule, atomic_move
from ansible.module_utils.common.text.converters import to_bytes, to_native


def build_config(params):
    """生成期望的配置文件内容（纯函数，便于单元测试）。"""
    lines = ['server {']
    lines.append('    listen %d;' % params['listen'])
    if params['server_name']:
        lines.append('    server_name %s;' % ' '.join(params['server_name']))
    if params['root']:
        lines.append('    root %s;' % params['root'])
        lines.append('    index index.html index.htm;')
        lines.append('    location / {')
        lines.append('        try_files $uri $uri/ =404;')
        lines.append('    }')
    if params['proxy_pass']:
        lines.append('    location / {')
        lines.append('        proxy_pass %s;' % params['proxy_pass'])
        lines.append('        proxy_set_header Host $host;')
        lines.append('        proxy_set_header X-Real-IP $remote_addr;')
        lines.append('        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;')
        lines.append('    }')
    if params['ssl_cert']:
        lines.append('    ssl_certificate %s;' % params['ssl_cert'])
        lines.append('    ssl_certificate_key %s;' % params['ssl_key'])
    lines.append('}')
    return '\n'.join(lines) + '\n'


def run_module():
    module_args = dict(
        name=dict(type='str', required=True),
        server_name=dict(type='list', elements='str', default=[]),
        listen=dict(type='int', default=80, choices=[80, 443, 8080, 8443]),
        root=dict(type='path'),
        proxy_pass=dict(type='str'),
        ssl_cert=dict(type='path'),
        ssl_key=dict(type='path'),
        state=dict(type='str', default='present', choices=['present', 'absent']),
        conf_dir=dict(type='path', default='/etc/nginx/conf.d'),
        backup=dict(type='bool', default=False),
        validate=dict(type='str', default='nginx -t -c /etc/nginx/nginx.conf'),
    )

    result = dict(changed=False, path='', diff={})

    module = AnsibleModule(
        argument_spec=module_args,
        supports_check_mode=True,
        add_file_common_args=True,          # ⭐ 自动注入 owner/group/mode/seuser/setype/...
        mutually_exclusive=[
            ('root', 'proxy_pass'),
        ],
        required_together=[
            ('ssl_cert', 'ssl_key'),
        ],
        required_one_of=[],
        required_if=[
            # (依赖字段, 依赖值, [必填字段列表], 是否只需其中一个)
            ('listen', 443, ['ssl_cert']),
        ],
        required_by={},
    )

    name = module.params['name']
    conf_dir = module.params['conf_dir']
    state = module.params['state']
    path = os.path.join(conf_dir, '%s.conf' % name)
    result['path'] = path

    # ---------- state: absent ----------
    if state == 'absent':
        if os.path.exists(path):
            result['changed'] = True
            if module.check_mode:
                module.exit_json(**result)
            if module.params['backup']:
                result['backup_file'] = module.backup_local(path)
            try:
                os.unlink(to_bytes(path, errors='surrogate_or_strict'))
            except OSError as e:
                module.fail_json(msg='删除 %s 失败: %s' % (path, to_native(e)), **result)
        module.exit_json(**result)

    # ---------- state: present ----------
    desired = build_config(module.params)

    # 读现有内容
    before = ''
    exists = os.path.exists(path)
    if exists:
        try:
            with open(to_bytes(path, errors='surrogate_or_strict'), 'rb') as f:
                before = to_native(f.read(), errors='surrogate_or_strict')
        except (IOError, OSError) as e:
            module.fail_json(msg='读取 %s 失败: %s' % (path, to_native(e)), **result)

    # 幂等判断
    if exists and before == desired:
        # 内容一致，只需检查文件属性
        file_args = module.load_file_common_arguments(module.params, path=path)
        changed = module.set_fs_attributes_if_different(file_args, False, expand=False)
        result['changed'] = changed
        module.exit_json(**result)

    result['changed'] = True

    # diff 支持
    if module._diff:
        result['diff'] = dict(
            before_header=path,
            before=before,
            after_header='%s (content)' % path,
            after=desired,
        )

    # ⭐ check mode：到此为止，不写任何东西
    if module.check_mode:
        module.exit_json(**result)

    # 确保目录存在
    if not os.path.isdir(conf_dir):
        try:
            os.makedirs(to_bytes(conf_dir, errors='surrogate_or_strict'))
        except OSError as e:
            module.fail_json(msg='创建目录 %s 失败: %s' % (conf_dir, to_native(e)), **result)

    # 备份
    if exists and module.params['backup']:
        result['backup_file'] = module.backup_local(path)

    # 写临时文件 → validate → 原子移动（官方推荐模式）
    tmp_fd, tmp_path = tempfile.mkstemp(dir=conf_dir)
    try:
        with os.fdopen(tmp_fd, 'wb') as tmp:
            tmp.write(to_bytes(desired, errors='surrogate_or_strict'))

        # validate
        validate_cmd = module.params['validate']
        if validate_cmd:
            if '%s' not in validate_cmd:
                module.fail_json(msg="validate 参数必须包含 '%s' 占位符", **result)
            cmd = validate_cmd.replace('%s', tmp_path)
            rc, out, err = module.run_command(cmd, use_unsafe_shell=True)
            if rc != 0:
                module.fail_json(
                    msg='配置校验失败，未做任何修改。rc=%d' % rc,
                    stdout=out, stderr=err, **result
                )

        # 应用文件属性到临时文件，再原子移动
        file_args = module.load_file_common_arguments(module.params, path=path)
        module.set_fs_attributes_if_different(file_args, False, tmp_path, expand=False)
        atomic_move(tmp_path, path)          # ⭐ 官方推荐：不要直接写目标文件
    except Exception as e:
        module.fail_json(msg='写入 %s 失败: %s' % (path, to_native(e)), **result)
    finally:
        if os.path.exists(tmp_path):
            try:
                os.unlink(tmp_path)
            except OSError:
                pass

    module.exit_json(**result)


def main():
    run_module()


if __name__ == '__main__':
    main()
```

**这个模板覆盖了所有 sanity 检查要点**：
- ✅ shebang `#!/usr/bin/python` + `# -*- coding: utf-8 -*-`
- ✅ `from __future__ import absolute_import, division, print_function` + `__metaclass__ = type`（Py2/3 兼容遗留要求，sanity 会检查）
- ✅ `DOCUMENTATION` / `EXAMPLES` / `RETURN` 三个 docstring，且用 `r'''`
- ✅ `version_added` 是**字符串**
- ✅ 每个 option 有 `description`（列表形式，句末有句号）
- ✅ `author` 是**列表**，格式 `Name (@githubhandle)`
- ✅ `supports_check_mode=True` + 真正实现了 check mode
- ✅ 实现了 diff
- ✅ 用 `atomic_move` 而非直接写目标
- ✅ 用 `to_bytes`/`to_native` 处理文本（sanity 的 `pylint` 规则要求）
- ✅ 失败走 `fail_json`，成功走 `exit_json`
- ✅ `attributes:` 段声明 check_mode/diff_mode/platform

### 3.3 `type` 取值表（**argument_spec 核心**）

| type | 说明 | 转换行为 |
|---|---|---|
| `str` | 字符串（**默认**） | ⚠️ **2.20 起：`None` 被当作空串处理** |
| `list` | 列表，配 `elements` | 字符串会按逗号切分 |
| `dict` | 字典，配 `options` | YAML/JSON 字符串会解析 |
| `bool` | 布尔 | `yes/no/true/false/1/0/on/off` → bool；**无法识别的输入在 2.19+ 弃用警告，2.23 起报错** |
| `int` | 整数 | |
| `float` | 浮点 | |
| `path` | 路径 | 自动 `expanduser` + `expandvars` |
| `raw` | **不做任何类型校验和转换** | 用于「可能是 str 也可能是 list」的参数 |
| `jsonarg` | JSON 字符串 → 对象 | |
| `json` | JSON 字符串 | |
| `bytes` | 字节数（`10M` → 10485760） | |
| `bits` | 比特数 | |
| `sid`? | ❌ 不存在 | |

### 3.4 argument_spec 全部 validator

```python
module_args = dict(
    # ---- 单参数级 ----
    name=dict(
        type='str',                      # 见上表
        required=True,                   # 必填（⚠️ 不要和 default 同时用）
        default=None,                    # 默认值
        choices=['a', 'b'],              # 枚举（类型要和 type 匹配）
        aliases=['nm', 'host_name'],     # 别名
        no_log=False,                    # ⭐ 敏感值遮蔽
        elements='str',                  # type='list' 时的元素类型
        options={...},                   # type='dict' 时的子 argument_spec
        apply_defaults=True,             # 配合 options：父参数未传时也填充子默认值
        fallback=(env_fallback, ['MY_TOKEN']),   # 回退策略（最常用：环境变量）
        removed_in_version='2.0.0',      # 弃用元数据
        removed_at_date='2026-12-31',
        removed_from_collection='mycompany.nginx',
        deprecated_aliases=[dict(name='old_name', version='2.0.0',
                                 collection_name='mycompany.nginx')],
        context=dict(custom='x'),        # 2.17+：自定义元数据，引擎不校验不使用
    ),

    # ---- 子参数里也能写依赖约束 ----
    conn=dict(
        type='dict',
        options=dict(
            host=dict(type='str', required=True),
            port=dict(type='int', default=5432),
            user=dict(type='str'),
            password=dict(type='str', no_log=True),
            ssl=dict(type='bool', default=False),
            ca_cert=dict(type='path'),
            # ⭐ 子参数级约束
            required_together=[('user', 'password')],
            required_if=[('ssl', True, ['ca_cert'])],
            mutually_exclusive=[('password', 'ssl_cert')],
        ),
    ),
)
```

### 3.5 AnsibleModule 顶层 validator

```python
module = AnsibleModule(
    argument_spec=module_args,
    supports_check_mode=True,          # ⭐ 不设则 --check 时任务被 skip
    add_file_common_args=True,         # 注入 owner/group/mode/seuser/setype/selevel/serole/attributes/unsafe_writes
    bypass_module_locale=False,        # 不强制 LC_ALL=C（保留本地化输出时用 True）

    # ---- 跨参数约束 ----
    mutually_exclusive=[               # 互斥：不能同时给
        ('root', 'proxy_pass'),
    ],
    required_together=[                # 同给同不给
        ('ssl_cert', 'ssl_key'),
    ],
    required_one_of=[                  # 至少给一个
        ('root', 'proxy_pass'),
    ],
    required_unless_one_of=[           # 除非给了其中之一，否则必填
        ('name', ['state_absent_marker']),
    ],
    required_if=[                      # 条件必填：(字段, 值, [必填列表], 是否只需其一)
        ('state', 'present', ('root', 'proxy_pass')),
        ('listen', 443, ('ssl_cert', 'ssl_key'), True),   # True = 只需其中一个
    ],
    required_by={                      # 给了 A 就必须给 B
        'ssl_key': ('ssl_cert',),
    },
)
```

**报错信息自动生成**：约束失败时 Ansible 会返回清晰错误，无需自己写校验逻辑。

### 3.6 `module` 对象常用 API

```python
# ---- 参数与模式 ----
module.params                        # dict：所有参数
module.check_mode                    # bool：是否 --check
module._diff                         # bool：是否 --diff
module._verbosity                    # int：-v 级别
module._no_log                       # bool
module._ansible_version
module.tmpdir                        # 远端临时目录（2.8+）

# ---- 结束（互斥，只能调一个）----
module.exit_json(changed=True, msg='ok', **extra)
module.fail_json(msg='出错了', **extra)         # 退出码非 0，任务 failed

# ---- 警告与弃用 ----
module.warn('这个用法以后会变')                  # 出现在 warnings 里
module.deprecate('参数 X 将在 2.0 移除',
                 version='2.0.0',
                 collection_name='mycompany.nginx')

# ---- 执行命令 ----
rc, stdout, stderr = module.run_command(
    ['/usr/bin/systemctl', 'status', 'nginx'],  # ⭐ 优先用列表，避免 shell 注入
    use_unsafe_shell=False,                     # True 才走 shell
    cwd='/opt',
    environ_update={'LANG': 'C'},
    expand_user_and_vars=True,
    umask=None,
    encoding='utf-8',
    errors='surrogate_or_strict',
    ignore_invalid_lines=False,
)
# ⚠️ 2.22：run_command 不再把密码样式参数改写成 ********
# ⚠️ 2.22：live 参数已弃用（2.25 移除）

# ---- 文件操作 ----
module.backup_local(path)                       # 返回备份文件路径
module.atomic_move(src, dest, unsafe=False)     # 或 from ansible.module_utils.basic import atomic_move
module.load_file_common_arguments(params, path=path)   # 返回 file_args dict
module.set_fs_attributes_if_different(file_args, changed, path=None, expand=True)
module.is_special_selinux_path(path)
module.run_command(...)

# ---- 便捷判断 ----
module.boolean(value)                           # 字符串 → bool
module.jsonify(data)
module.get_bin_path('nginx', required=True, opt_dirs=['/usr/sbin'])
module.md5(path)
```

### 3.7 check mode / diff / 幂等的标准写法

```python
# ① check mode：所有「写」操作前必须返回
if need_change:
    result['changed'] = True
    if module._diff:
        result['diff'] = {'before': before, 'after': after}
    if module.check_mode:
        module.exit_json(**result)          # ← 提前退出，不落盘
    do_the_write()

# ② diff 的标准结构
result['diff'] = {
    'before': old_content,                  # 或 before_header/before
    'after': new_content,
    'before_header': '/etc/app.conf',       # 可选，显示在 diff 头
    'after_header': '/etc/app.conf (desired)',
    'prepared': None,                        # 可选：额外说明
}

# ③ 幂等：先比对再动手
current = read_current_state()
desired = compute_desired(module.params)
if current == desired:
    module.exit_json(changed=False, msg='已是期望状态')   # ← 关键

# ④ 原子写（官方最佳实践：不要直接写目标文件）
from ansible.module_utils.basic import atomic_move
tmp = write_temp_file(desired)
validate(tmp)
atomic_move(tmp, target)

# ⑤ 失败时不留半成品
try:
    ...
except Exception as e:
    module.fail_json(msg=to_native(e), **result)
finally:
    cleanup(tmp)
```

### 3.8 特殊模块类型

#### facts 模块（返回 `ansible_facts`）
```python
# 命名必须是 *_facts
DOCUMENTATION = '''
module: myapp_facts
short_description: 收集 myapp 的 facts
'''
def main():
    module = AnsibleModule(argument_spec=dict(), supports_check_mode=True)
    facts = dict(
        myapp_version=detect_version(),
        myapp_config_path=find_config(),
    )
    # ⭐ 必须通过 ansible_facts 返回，且 changed=False
    module.exit_json(changed=False, ansible_facts=facts)
```
使用：`- mycompany.x.myapp_facts:` → 之后可用 `ansible_facts['myapp_version']`

**要求**（官方规定）：`*_facts` 和 `*_info` 模块**必须支持 check_mode**，**必须不修改系统**。

#### info 模块（返回结构化数据，不注入 facts）
```python
# 命名 *_info
module.exit_json(changed=False, instances=[...], total=3)
```
使用：`register: r` → `r.instances`

### 3.9 ⚠️ 2.19+ 模块开发的行为变更

| 变更 | 影响 |
|---|---|
| **必须显式设置 `failed: true`** | 2.21 起「从非零 rc 推断失败」被弃用，2.22 开始运行时警告，**2.24 移除** → 自定义模块必须自己 `fail_json()`，不能只返回 `rc != 0` |
| **`str` 类型把 `None` 当空串**（2.20） | arg spec 校验行为变化 |
| **`failed_when` 抑制的异常改名**（2.20） | `exception` → `failed_when_suppressed_exception` |
| **`passlib_or_crypt` 已移除**（2.20） | 用 `ansible.module_utils.common.text` / libcrypt |
| **`utils.encrypt` 依赖 libcrypt/libxcrypt**（2.21） | `password_hash` 输出串与 passlib 时代不同 |
| **vars plugin 必须继承 `BaseVarsPlugin`**（2.20） | 不再回退 `get_host_vars`/`get_group_vars` |
| **`DataLoader.get_basedir` 返回绝对路径**（2.20） | action plugin 里注意路径拼接 |
| **secret masking API**（2.22） | `from ansible.module_utils.secrets import register_secret, mask_secrets`；插件配置项可声明 `secret: true` |
| **data tagging API**（2.19） | `from ansible.template import trust_as_template, is_trusted_as_template`（旧的 `isinstance(obj, AnsibleUnsafe)` 失效）；`from ansible.module_utils.datatag import deprecate_value` |
| **`run_command()` 不改写密码参数**（2.22） | 需要遮蔽自己调 `mask_secrets` |
| **PowerShell 模块工具不再剥离路径引号**（2.20） | Windows 模块注意 |

---

## 4. 本地测试模块（5 种方法）

### 4.1 ad-hoc 直接调

```bash
# library/ 在 playbook 同级
ANSIBLE_LIBRARY=./library ansible localhost -m nginx_vhost \
  -a 'name=www root=/var/www/html state=present' -c local

# 或写进 ansible.cfg
[defaults]
library = ./library
```

### 4.2 直接 python 跑（**调试模块逻辑最快**）

```bash
# 构造参数文件
cat > /tmp/args.json <<'EOF'
{"ANSIBLE_MODULE_ARGS": {
    "name": "www",
    "root": "/var/www/html",
    "state": "present",
    "_ansible_check_mode": true,
    "_ansible_diff": true,
    "_ansible_no_log": false,
    "_ansible_verbosity": 2,
    "_ansible_debug": false,
    "_ansible_remote_tmp": "/tmp",
    "_ansible_keep_remote_files": false,
    "_ansible_module_name": "nginx_vhost",
    "_ansible_version": "2.22.0"
}}
EOF

python3 library/nginx_vhost.py /tmp/args.json | python3 -m json.tool
```
> ⚠️ `_ansible_*` 是引擎注入的**魔术参数**，手工跑时必须提供，否则可能报 KeyError。

### 4.3 playbook 测试

```yaml
# testmod.yml
- hosts: localhost
  connection: local
  gather_facts: false
  tasks:
    - mycompany.nginx.nginx_vhost:
        name: test
        root: /tmp/testroot
      register: r
    - debug: {var: r}
    - assert: {that: [r.path is defined]}
```
```bash
ansible-playbook testmod.yml -vv
```

### 4.4 在**远端真实机器**调试（保留模块文件）

```bash
# ① 让 Ansible 不清理远端临时文件
ANSIBLE_KEEP_REMOTE_FILES=1 ansible node1 -m nginx_vhost -a 'name=x root=/tmp' -vvv

# ② 输出里会有远端文件路径，ssh 上去
ssh node1
ls ~/.ansible/tmp/ansible-tmp-1764223456.78-12345-67890/
# AnsiballZ_nginx_vhost.py

# ③ explode：把模块解开成可编辑的目录
cd ~/.ansible/tmp/ansible-tmp-*/
python AnsiballZ_nginx_vhost.py explode
# → 生成 ./debug-dir/，里面是 module + module_utils 源码

# ④ 直接改 debug-dir/nginx_vhost.py 然后运行
python AnsiballZ_nginx_vhost.py execute      # 用原参数重跑
cd debug-dir && python nginx_vhost.py args  # 带断点/print 调试

# ⑤ 或在 debug 模式跑
python AnsiballZ_nginx_vhost.py debug        # 进入 pdb 风格输出
```
**这是排查「本地能跑远端报错」的唯一可靠手段**（通常是远端 Python 版本、编码、locale、缺依赖）。

### 4.5 `ansible-test`（正式测试，见第 8 节）

```bash
cd ansible_collections/mycompany/nginx
ansible-test sanity --test validate-modules plugins/modules/nginx_vhost.py
ansible-test units --python 3.13
ansible-test integration nginx_vhost --docker rockylinux9
```

---

## 5. 各类插件开发

### 5.1 Filter 插件（**最轻量，最常写**）

```python
# filter_plugins/my_filters.py  （或 plugins/filter/my_filters.py）
from __future__ import absolute_import, division, print_function
__metaclass__ = type

from ansible.errors import AnsibleFilterError


def k8s_label(value):
    """把任意字符串转成合法的 K8s label 值。"""
    import re
    if not isinstance(value, str):
        raise AnsibleFilterError('k8s_label 需要字符串，收到 %s' % type(value))
    out = re.sub(r'[^a-zA-Z0-9._-]', '-', value).strip('-._')
    return out[:63] or 'x'


def human_duration(seconds):
    """秒 → '1h23m45s'。"""
    try:
        s = int(seconds)
    except (TypeError, ValueError):
        raise AnsibleFilterError('human_duration 需要数字')
    h, rem = divmod(s, 3600)
    m, sec = divmod(rem, 60)
    parts = []
    if h: parts.append('%dh' % h)
    if m: parts.append('%dm' % m)
    parts.append('%ds' % sec)
    return ''.join(parts)


class FilterModule(object):
    '''自定义 filter'''

    def filters(self):
        return {
            'k8s_label': k8s_label,
            'human_duration': human_duration,
        }
```
```yaml
# 用法
- debug: {msg: "{{ 'My App / Prod' | k8s_label }}"}     # → My-App-Prod
- debug: {msg: "{{ 4245 | human_duration }}"}           # → 1h10m45s
```
```ini
[defaults]
filter_plugins = ./filter_plugins:~/.ansible/plugins/filter
```

### 5.2 Test 插件

```python
# test_plugins/my_tests.py
from __future__ import absolute_import, division, print_function
__metaclass__ = type


def is_semver(value):
    import re
    return bool(re.match(r'^\d+\.\d+\.\d+([-+].*)?$', str(value)))


class TestModule(object):
    def tests(self):
        return {'semver': is_semver}
```
```yaml
- assert: {that: ["app_version is semver"]}
```

### 5.3 Lookup 插件

```python
# plugins/lookup/cmdb.py
from __future__ import absolute_import, division, print_function
__metaclass__ = type

DOCUMENTATION = r'''
---
name: cmdb
author: Your Name (@you)
version_added: "1.0.0"
short_description: 从内部 CMDB 查询主机信息
description:
  - 通过内部 CMDB API 按主机名查询属性。
options:
  _terms:
    description: 主机名列表。
    required: true
    type: list
    elements: str
  field:
    description: 要返回的字段名。
    type: str
    default: ip
  base_url:
    description: CMDB API 地址。
    type: str
    default: https://cmdb.internal/api
    env:
      - name: CMDB_URL
    ini:
      - section: cmdb_lookup
        key: url
requirements:
  - requests
'''

EXAMPLES = r'''
- debug: {msg: "{{ lookup('mycompany.tools.cmdb', 'node1', field='ip') }}"}
- debug: {msg: "{{ query('mycompany.tools.cmdb', 'node1', 'node2', field='rack') }}"}
'''

RETURN = r'''
_raw:
  description: 查询结果列表。
  type: list
  elements: str
'''

from ansible.errors import AnsibleError, AnsibleLookupError
from ansible.plugins.lookup import LookupBase
from ansible.utils.display import Display

display = Display()

try:
    import requests
except ImportError:
    raise AnsibleError('cmdb lookup 需要 requests 库')


class LookupModule(LookupBase):

    def run(self, terms, variables=None, **kwargs):
        self.set_options(var_options=variables, direct=kwargs)
        field = self.get_option('field')
        base_url = self.get_option('base_url')

        results = []
        for term in terms:
            display.vvv(u'CMDB 查询 %s' % term)
            try:
                resp = requests.get('%s/hosts/%s' % (base_url, term), timeout=10)
                resp.raise_for_status()
                data = resp.json()
            except Exception as e:
                raise AnsibleLookupError(u'查询 %s 失败: %s' % (term, e))
            if field not in data:
                raise AnsibleLookupError(u'主机 %s 没有字段 %s' % (term, field))
            results.append(data[field])
        return results
```
**Lookup 插件要点**：
- 必须返回**列表**（`lookup()` 取第一个，`query()` 返回全部）
- 通过 `self.set_options()` + `self.get_option()` 读配置（支持 `env`/`ini`/`vars`）
- `_terms` 是位置参数的约定名
- 抛 `AnsibleLookupError` 而不是通用异常
- **2.19+**：lookup 返回的字符串**默认不可信**，不会被二次模板化（安全改进）；如果你确实要返回模板字符串，需 `trust_as_template()`

### 5.4 Inventory 插件

```python
# plugins/inventory/cmdb.py
from __future__ import absolute_import, division, print_function
__metaclass__ = type

DOCUMENTATION = r'''
---
name: cmdb
plugin_type: inventory
author: Your Name (@you)
version_added: "1.0.0"
short_description: 从内部 CMDB 生成清单
description: 查询 CMDB 并按环境/角色分组。
extends_documentation_fragment:
  - constructed
  - inventory_cache
options:
  plugin:
    description: 必须填 C(mycompany.tools.cmdb)，用于识别本插件。
    required: true
    choices: ['mycompany.tools.cmdb']
  environment:
    description: 只拉取指定环境的主机。
    type: str
    default: all
  base_url:
    type: str
    default: https://cmdb.internal/api
'''

EXAMPLES = r'''
# inventory/cmdb.yml （文件名必须以 .yml/.yaml 结尾）
plugin: mycompany.tools.cmdb
environment: prod
keyed_groups:
  - key: tags.role
    prefix: role
compose:
  ansible_host: private_ip
'''

from ansible.errors import AnsibleParserError
from ansible.plugins.inventory import BaseInventoryPlugin, Constructable, Cacheable

try:
    import requests
except ImportError:
    raise AnsibleParserError('cmdb inventory 需要 requests')


class InventoryModule(BaseInventoryPlugin, Constructable, Cacheable):

    NAME = 'mycompany.tools.cmdb'      # ⭐ 必须与 galaxy 里的 collection + 文件名对应

    def verify_file(self, path):
        '''只有返回 True 的文件才会被本插件解析'''
        valid = False
        if super(InventoryModule, self).verify_file(path):
            if path.endswith(('cmdb.yml', 'cmdb.yaml')):
                valid = True
            else:
                self.display.vvv('跳过 %s：文件名不是 cmdb.yml/yaml' % path)
        return valid

    def parse(self, inventory, loader, path, cache=True):
        super(InventoryModule, self).parse(inventory, loader, path, cache)
        self._read_config_data(path)      # ⭐ 读配置 + 处理 cache

        # 缓存处理
        cache_key = self.get_cache_key(path)
        use_cache = self.get_option('cache') and cache
        update_cache = self.get_option('cache') and not cache
        results = None
        if use_cache:
            try:
                results = self._cache[cache_key]
            except KeyError:
                update_cache = True
        if results is None:
            results = self._fetch()
        if update_cache:
            self._cache[cache_key] = results

        self._populate(results)

    def _fetch(self):
        base_url = self.get_option('base_url')
        env = self.get_option('environment')
        try:
            r = requests.get('%s/hosts' % base_url, params={'env': env}, timeout=30)
            r.raise_for_status()
            return r.json()
        except Exception as e:
            raise AnsibleParserError('CMDB 查询失败: %s' % e)

    def _populate(self, hosts):
        strict = self.get_option('strict')
        for h in hosts:
            name = h['name']
            self.inventory.add_host(name)
            for g in h.get('groups', []):
                self.inventory.add_group(g)
                self.inventory.add_child(g, name)
            for k, v in h.items():
                self.inventory.set_variable(name, k, v)
            # Constructable：支持 compose / keyed_groups / groups
            self._set_composite_vars(self.get_option('compose'), h, name, strict)
            self._add_host_to_composed_groups(self.get_option('groups'), h, name, strict)
            self._add_host_to_keyed_groups(self.get_option('keyed_groups'), h, name, strict)
```
```ini
[inventory]
enable_plugins = host_list, script, auto, yaml, ini, toml, mycompany.tools.cmdb
unparsed_is_failed = True
```

### 5.5 Callback 插件

```python
# plugins/callback/slack_notify.py
from __future__ import absolute_import, division, print_function
__metaclass__ = type

DOCUMENTATION = r'''
---
name: slack_notify
type: notification
author: Your Name (@you)
version_added: "1.0.0"
short_description: 把 playbook 结果发到 Slack
description: 在 playbook 结束时向 Slack webhook 发送汇总。
requirements:
  - requests
options:
  webhook_url:
    description: Slack incoming webhook 地址。
    type: str
    required: true
    env: [{name: SLACK_WEBHOOK_URL}]
    ini: [{section: callback_slack_notify, key: webhook_url}]
    secret: true                    # ⭐ 2.22+：自动注册为密钥，输出时被遮蔽
'''

import json
from datetime import datetime
from ansible.plugins.callback import CallbackBase

try:
    import requests
except ImportError:
    requests = None


class CallbackModule(CallbackBase):
    CALLBACK_VERSION = 2.0
    CALLBACK_TYPE = 'notification'          # 'notification' 需显式启用；'stdout' 只能有一个
    CALLBACK_NAME = 'mycompany.tools.slack_notify'
    CALLBACK_NEEDS_ENABLED = True            # 需在 callbacks_enabled 里列出

    def __init__(self, *args, **kwargs):
        super(CallbackModule, self).__init__(*args, **kwargs)
        self.failures = []
        self.changes = []
        self.started = None

    def set_options(self, **kwargs):
        super(CallbackModule, self).set_options(**kwargs)
        self.webhook = self.get_option('webhook_url')

    def v2_playbook_on_start(self, playbook):
        self.started = datetime.now()
        self.playbook_name = playbook._file_name

    def v2_runner_on_failed(self, result, ignore_errors=False):
        if not ignore_errors:
            self.failures.append('%s: %s' % (result._host.get_name(),
                                             result._task.get_name()))

    def v2_runner_on_ok(self, result):
        if result._result.get('changed'):
            self.changes.append('%s: %s' % (result._host.get_name(),
                                            result._task.get_name()))

    def v2_runner_on_unreachable(self, result):
        self.failures.append('%s UNREACHABLE' % result._host.get_name())

    def v2_playbook_on_stats(self, stats):
        hosts = sorted(stats.processed.keys())
        summary = {h: stats.summarize(h) for h in hosts}
        # ⚠️ 这里刻意不用三反引号包裹 summary，否则会截断本 Markdown 代码块；
        #    实际写 Slack 时可以自己换成 markdown 代码块语法
        emoji = ('❌ 失败 %d' % len(self.failures)) if self.failures else '✅ 成功'
        text = (
            'Playbook `%s`\n耗时 %s\n%s\n汇总:\n%s'
            % (self.playbook_name,
               datetime.now() - self.started if self.started else '?',
               emoji,
               json.dumps(summary, indent=2))
        )
        if requests:
            try:
                requests.post(self.webhook, json={'text': text}, timeout=10)
            except Exception as e:
                self._display.warning('Slack 通知失败: %s' % e)
```
```ini
[defaults]
callbacks_enabled = mycompany.tools.slack_notify, profile_tasks
```

**callback 类型**：
| `CALLBACK_TYPE` | 说明 |
|---|---|
| `stdout` | 输出型，**同一时刻只能启用一个**（通过 `stdout_callback` 指定） |
| `notification` | 通知型，可多个（通过 `callbacks_enabled`） |
| `aggregate` | 聚合型，可多个 |

**常用钩子**：`v2_playbook_on_start`、`v2_playbook_on_play_start`、`v2_playbook_on_task_start`、`v2_runner_on_ok/failed/skipped/unreachable`、`v2_runner_on_async_poll/ok/failed`、`v2_playbook_on_handler_task_start`、`v2_playbook_on_stats`、`v2_runner_item_on_ok/failed/skipped`、`v2_playbook_on_include`、`v2_runner_retry`

### 5.6 Action Plugin（控制端预处理）

```python
# plugins/action/my_render.py
from __future__ import absolute_import, division, print_function
__metaclass__ = type

from ansible.plugins.action import ActionBase
from ansible.errors import AnsibleAction, AnsibleActionFail


class ActionModule(ActionBase):

    TRANSFERS_FILES = True          # 需要传文件时设 True

    def run(self, tmp=None, task_vars=None):
        # ⭐ 必须先调 super().run() 初始化
        result = super(ActionModule, self).run(tmp, task_vars)
        if result.get('skipped'):
            return result
        del tmp    # 不再使用

        try:
            # ① 在控制端做逻辑（读本地文件、算参数）
            local_conf = self._loader.get_from_file_or_search(
                self._task.args.get('src'))

            # ② 渲染模板（控制端）
            content = self._templar.template(local_conf)

            # ③ 委托给真正的模块（在被控端执行）
            new_module_args = dict(
                content=content,
                dest=self._task.args['dest'],
                mode=self._task.args.get('mode', '0644'),
            )
            result.update(
                self._execute_module(
                    module_name='ansible.builtin.copy',
                    module_args=new_module_args,
                    task_vars=task_vars,
                )
            )
        except AnsibleAction as e:
            result.update(e.result)
        except Exception as e:
            raise AnsibleActionFail('渲染失败: %s' % e)

        return result
```
**什么时候必须写 action plugin**：
1. 需要在**控制端**读文件/渲染模板后再传给被控端（`template`、`assemble`）
2. 需要按目标平台**分发到不同模块**（`package` → yum/apt/zypper）
3. 需要在**同一任务里做多次模块调用**
4. 需要操作 `task_vars`、`hostvars` 做复杂逻辑
5. 需要 `TRANSFERS_FILES` 控制文件传输

### 5.7 Vars Plugin（**2.20 起必须继承 BaseVarsPlugin**）

```python
# plugins/vars/from_cmdb.py
from __future__ import absolute_import, division, print_function
__metaclass__ = type

DOCUMENTATION = r'''
---
name: from_cmdb
author: You (@you)
version_added: "1.0.0"
short_description: 从 CMDB 注入变量
description: 为每个主机从 CMDB 拉取额外变量。
options:
  stage:
    description: 何时注入。
    type: str
    choices: ['all', 'inventory', 'task']
    default: inventory
    ini: [{section: vars_from_cmdb, key: stage}]
    env: [{name: ANSIBLE_VARS_PLUGIN_STAGE}]
requirements: []
'''

from ansible.plugins.vars import BaseVarsPlugin     # ⭐ 2.20 起强制


class VarsModule(BaseVarsPlugin):

    requires_enabled = True       # True 则需在 vars_plugins_enabled 里显式启用

    def get_vars(self, loader, path, entities, cache=True):
        '''path: 当前 playbook/inventory 路径; entities: hosts 或 groups'''
        if not isinstance(entities, list):
            entities = [entities]
        data = {}
        for entity in entities:
            name = getattr(entity, 'name', str(entity))
            data['cmdb_%s_extra' % name] = fetch(name)
        return data

    # 也可以实现 get_host_vars / get_group_vars，但 2.20 起【不再有回退】，
    # 不继承 BaseVarsPlugin 的插件会直接失效
```
```ini
[defaults]
vars_plugins = ./vars_plugins
vars_plugins_enabled = host_group_vars, mycompany.tools.from_cmdb
```

### 5.8 Cache / Strategy / Connection / Become 插件（概览）

| 插件 | 基类 | 必须实现 |
|---|---|---|
| **cache** | `BaseCacheModule` | `get`/`set`/`keys`/`contains`/`delete`/`flush`/`copy` |
| **strategy** | `StrategyBase` | `run(iterator, play_context)` |
| **connection** | `ConnectionBase` | `_connect`/`exec_command`/`put_file`/`fetch_file`/`close`；类属性 `has_pipelining`、`has_native_async`、`always_pipeline_modules`、`supports_executable` |
| **become** | `BecomeBase` | `build_become_command`；属性 `name`、`prompt` |
| **shell** | `ShellBase` | `join`/`quote`/`checksum`/`build_module_command` 等 |
| **cliconf/netconf/httpapi/terminal** | 各自基类 | 设备特定方法 |

```python
# 最小 cache plugin 骨架
from ansible.plugins.cache import BaseCacheModule

class CacheModule(BaseCacheModule):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        self._store = {}
    def get(self, key): return self._store[key]
    def set(self, key, value): self._store[key] = value
    def keys(self): return list(self._store.keys())
    def contains(self, key): return key in self._store
    def delete(self, key): del self._store[key]
    def flush(self): self._store = {}
    def copy(self): return dict(self._store)
```

---

## 6. module_utils（共享代码）

```text
plugins/module_utils/
├── myapi.py          # HTTP 客户端封装
├── validators.py     # 参数校验
└── _vendor/          # 第三方库 vendoring（sanity 有特殊规则）
```

```python
# plugins/module_utils/myapi.py
from __future__ import absolute_import, division, print_function
__metaclass__ = type

from ansible.module_utils.urls import fetch_url, ConnectionError, SSLValidationError
from ansible.module_utils.six.moves.urllib.parse import urlencode


class CmdbClient(object):
    def __init__(self, module, base_url, token):
        self.module = module
        self.base_url = base_url
        self.headers = {'Authorization': 'Bearer %s' % token,
                        'Content-Type': 'application/json'}

    def get(self, path, params=None):
        url = '%s%s' % (self.base_url, path)
        if params:
            url += '?' + urlencode(params)
        resp, info = fetch_url(self.module, url, headers=self.headers,
                               method='GET', timeout=30)
        status = info['status']
        if status != 200:
            self.module.fail_json(msg='CMDB 请求失败 %s: %s' % (status, info.get('msg')))
        return self.module.from_json(resp.read())
```
```python
# 模块里引用（collection 内用 FQCN 导入路径）
from ansible_collections.mycompany.tools.plugins.module_utils.myapi import CmdbClient

# 同一 collection 内的模块也可用相对导入风格：
# from ..module_utils.myapi import CmdbClient   ← sanity 不允许，必须用上面的完整路径
```

**常用官方 module_utils**：
| 模块 | 提供 |
|---|---|
| `ansible.module_utils.basic` | `AnsibleModule`、`atomic_move`、`env_fallback`、`missing_required_lib` |
| `ansible.module_utils.urls` | `fetch_url`、`Request`、`ConnectionError` |
| `ansible.module_utils.common.text.converters` | `to_bytes`、`to_text`、`to_native` |
| `ansible.module_utils.six` | Py2/3 兼容（`six.moves`、`iteritems`…） |
| `ansible.module_utils.common.dict_transformations` | `dict_merge`、`camel_dict_to_snake_dict` |
| `ansible.module_utils.common.parameters` | 参数处理 |
| `ansible.module_utils.common.validation` | `check_type_*`、`check_mutually_exclusive` |
| `ansible.module_utils.common.process` | `get_bin_path` |
| `ansible.module_utils.common.file` | 文件权限/SELinux 辅助 |
| `ansible.module_utils.backup`? | 实际是 `module.backup_local()` |
| `ansible.module_utils.secrets`（**2.22+**） | `register_secret`、`mask_secrets` |
| `ansible.module_utils.datatag`（**2.19+**） | `deprecate_value` |

```bash
ansible-doc -t <type> ...        # 官方 module_utils 参考
# https://docs.ansible.com/projects/ansible/latest/reference_appendices/module_utils.html
```

---

## 7. Collection 打包与发布

### 7.1 `galaxy.yml` 全字段

```yaml
---
### 必需
namespace: mycompany            # 小写字母数字下划线，不能以 _ 开头
name: tools                     # 同上；最终 FQCN = mycompany.tools
version: 1.2.0                  # ⭐ 语义化版本，字符串，每次发布必须递增
readme: README.md
authors:
  - DevOps Team <devops@example.com>

### 强烈建议
description: 内部运维工具集合（CMDB 集成、nginx 管理、自定义 filter）
license:
  - GPL-3.0-or-later
# 或用文件（与 license 二选一）
# license_file: LICENSE
tags:
  - tools
  - infrastructure
  - nginx
  - cmdb
dependencies:
  ansible.posix: '>=1.5.0'
  community.general: '>=9.0.0'
repository: https://gitlab.internal/devops/ansible-tools
documentation: https://wiki.internal/ansible-tools
homepage: https://wiki.internal/ansible-tools
issues: https://gitlab.internal/devops/ansible-tools/-/issues

### 构建控制
build_ignore:
  - '*.tar.gz'
  - .git
  - .gitignore
  - tests/output
  - molecule
  - '*.venv'
  - .github
  - docs/_build

### 可选
# meta: runtime.yml 里配 requires_ansible 和 plugin_routing
# signatures / manifest 由 build 自动生成
```

**tag 规则**：全小写、数字、下划线；不能用保留 tag（`application`、`database`、`infrastructure`、`linux`、`monitoring`、`networking`、`security`、`storage`、`tools`、`windows` 是允许的分类 tag）。

### 7.2 版本号规则（语义化）

| 变更类型 | 版本位 |
|---|---|
| 不兼容的 API 变更（删模块、改参数语义、删插件） | **major** |
| 新增功能且向后兼容（新模块、新参数、新插件） | **minor** |
| bug 修复 | **patch** |

**Ansible 社区包的额外约束**：被打包进 `ansible` 的 collection，**minor/patch 版本更新不能包含不兼容变更**，否则会被拒。

### 7.3 Changelog fragments（**必须做，否则 sanity 报错**）

```bash
pip install antsibull-changelog
cd ansible_collections/mycompany/tools
antsibull-changelog init            # 生成 changelogs/ 目录
```

```yaml
# changelogs/fragments/123-fix-nginx-vhost-check-mode.yml
# 文件名建议带 issue 号，发布后会被自动删除合并
bugfixes:
  - nginx_vhost - 修复 check mode 下仍会创建目录的问题（https://gitlab.internal/x/-/issues/123）。
```

**fragment 类别（固定枚举，写错 sanity 报错）**：
| 类别 | 用途 |
|---|---|
| `release_summary` | 发布摘要（YAML 字符串，用 `|`） |
| `major_changes` | 重大新功能 |
| `minor_changes` | 小功能 |
| `breaking_changes` | 不兼容变更 |
| `bugfixes` | bug 修复 |
| `known_issues` | 已知问题 |
| `deprecated_features` | 弃用预告 |
| `removed_features` | 已移除 |
| `security_fixes` | 安全修复 |
| `trivial` | 内部改动（不进 changelog 主体） |

```bash
antsibull-changelog release --version 1.2.0     # 发布时合并 fragments → CHANGELOG.rst
```

**条目书写规范**：`模块/插件名 - 描述（结尾句号）`，例：
```yaml
minor_changes:
  - cmdb lookup - 新增 ``field`` 参数支持查询任意字段。
```

### 7.4 `meta/runtime.yml`

```yaml
---
requires_ansible: '>=2.17.0'
plugin_routing:
  modules:
    old_nginx_vhost:
      redirect: mycompany.tools.nginx_vhost
    legacy_tool:
      deprecation:
        removal_version: 3.0.0
        warning_text: legacy_tool 将在 3.0 移除，请改用 nginx_vhost。
    gone_tool:
      tombstone:
        removal_version: 1.0.0
        warning_text: gone_tool 已移除，请改用 xxx。
  lookup:
    old_cmdb: {redirect: mycompany.tools.cmdb}
  filter:
    old_filter: {redirect: mycompany.tools.new_filter}
action_groups:
  tools:
    - nginx_vhost
    - cmdb_host
```

### 7.5 构建与发布

```bash
# 构建
cd ansible_collections/mycompany/tools    # 或任意位置，只要有 galaxy.yml
ansible-galaxy collection build
# → mycompany-tools-1.2.0.tar.gz
ansible-galaxy collection build --force

# 本地安装测试
ansible-galaxy collection install ./mycompany-tools-1.2.0.tar.gz -p ./test-collections --force
ANSIBLE_COLLECTIONS_PATH=./test-collections ansible-doc mycompany.tools.nginx_vhost

# 发布到 Galaxy
ansible-galaxy collection publish ./mycompany-tools-1.2.0.tar.gz \
  --server https://galaxy.ansible.com \
  --token <your_token>

# 发布到私有 Automation Hub
ansible-galaxy collection publish ./mycompany-tools-1.2.0.tar.gz \
  --server my_hub                          # 用 ansible.cfg 的 [galaxy_server.my_hub]

# 校验
ansible-galaxy collection verify mycompany.tools
```

### 7.6 进入 Ansible 社区包的路径

1. 在 Galaxy 发布 collection（namespace 需已注册）
2. 提交到 `ansible-community/package-configurations` 或 `ansible/ansible` 的 `requirements.yml` 申请
3. 需要：完整的 changelog、通过 `ansible-test sanity`、有集成测试、许可证兼容（GPLv3+）、活跃维护
4. 由 Ansible 社区评审 → 纳入下一个 `ansible` 大版本

---

## 8. `ansible-test` 测试体系

### 8.1 三种测试

```bash
cd ansible_collections/mycompany/tools

# ① sanity：静态检查（代码规范、文档、schema）—— 必过
ansible-test sanity                              # 全部
ansible-test sanity --test validate-modules      # 单项
ansible-test sanity --test pep8
ansible-test sanity --test pylint
ansible-test sanity --list-tests                 # 所有可用测试
ansible-test sanity --list-targets
ansible-test sanity plugins/modules/nginx_vhost.py --python 3.13
ansible-test sanity --docker rockylinux9         # 在容器里跑（版本隔离）
ansible-test sanity --venv --python 3.13
ansible-test sanity --local                      # 用当前环境（不推荐）
ansible-test sanity --color yes -v

# ② units：单元测试（pytest）
ansible-test units                               # 全部
ansible-test units tests/unit/plugins/modules/test_nginx_vhost.py
ansible-test units --python 3.13 -v
ansible-test units --collect-only

# ③ integration：集成测试（真实环境）
ansible-test integration                         # 全部 target
ansible-test integration nginx_vhost             # 单个 target
ansible-test integration nginx_vhost --docker rockylinux9
ansible-test integration nginx_vhost --docker fedora39 --python 3.13
ansible-test integration nginx_vhost --venv
ansible-test integration nginx_vhost --requirements   # 先装依赖
ansible-test integration --list-targets
ansible-test network-integration                 # 网络设备专用
ansible-test shell --docker rockylinux9          # 进容器手工调试
```

### 8.2 目录结构

```text
ansible_collections/mycompany/tools/
├── galaxy.yml
├── meta/runtime.yml
├── changelogs/
│   ├── config.yaml
│   └── fragments/
├── plugins/
│   ├── modules/nginx_vhost.py
│   ├── lookup/cmdb.py
│   ├── filter/my_filters.py
│   ├── inventory/cmdb.py
│   ├── callback/slack_notify.py
│   └── module_utils/myapi.py
├── roles/
├── playbooks/
├── docs/
└── tests/
    ├── sanity/
    │   ├── ignore-2.22.txt          # ⭐ 已知问题的忽略清单（按 core 版本）
    │   └── ignore-2.21.txt
    ├── unit/
    │   ├── requirements.txt
    │   └── plugins/
    │       ├── modules/
    │       │   └── test_nginx_vhost.py
    │       └── lookup/
    │           └── test_cmdb.py
    └── integration/
        ├── requirements.txt
        └── targets/
            └── nginx_vhost/
                ├── aliases            # 分组/依赖声明
                ├── runme.sh           # 或 tasks/main.yml
                └── tasks/
                    └── main.yml
```

### 8.3 单元测试示例

```python
# tests/unit/plugins/modules/test_nginx_vlist.py
from __future__ import absolute_import, division, print_function
__metaclass__ = type

import json
import pytest

from ansible.module_utils import basic
from ansible.module_utils.common.text.converters import to_bytes
from ansible_collections.mycompany.tools.plugins.modules import nginx_vhost


def set_module_args(args):
    args = json.dumps({'ANSIBLE_MODULE_ARGS': args})
    basic._ANSIBLE_ARGS = to_bytes(args)


class AnsibleExitJson(Exception):
    pass


class AnsibleFailJson(Exception):
    pass


def exit_json(*args, **kwargs):
    kwargs['changed'] = kwargs.get('changed', False)
    raise AnsibleExitJson(kwargs)


def fail_json(*args, **kwargs):
    kwargs['failed'] = True
    raise AnsibleFailJson(kwargs)


@pytest.fixture(autouse=True)
def patch_module(monkeypatch):
    monkeypatch.setattr(basic.AnsibleModule, 'exit_json', exit_json)
    monkeypatch.setattr(basic.AnsibleModule, 'fail_json', fail_json)


def test_build_config_static():
    cfg = nginx_vhost.build_config({
        'listen': 80, 'server_name': ['a.com'], 'root': '/var/www',
        'proxy_pass': None, 'ssl_cert': None, 'ssl_key': None,
    })
    assert 'listen 80;' in cfg
    assert 'server_name a.com;' in cfg
    assert 'root /var/www;' in cfg
    assert 'proxy_pass' not in cfg


def test_mutually_exclusive():
    set_module_args({'name': 'x', 'root': '/a', 'proxy_pass': 'http://b'})
    with pytest.raises(AnsibleFailJson) as e:
        nginx_vhost.main()
    assert 'parameters are mutually exclusive' in str(e.value)


def test_required_together_ssl():
    set_module_args({'name': 'x', 'root': '/a', 'ssl_cert': '/c.pem'})
    with pytest.raises(AnsibleFailJson):
        nginx_vhost.main()


def test_check_mode_no_change(tmp_path, monkeypatch):
    monkeypatch.setattr(nginx_vhost.os.path, 'exists', lambda p: False)
    set_module_args({'name': 'x', 'root': '/a', '_ansible_check_mode': True})
    with pytest.raises(AnsibleExitJson) as e:
        nginx_vhost.main()
    assert e.value.args[0]['changed'] is True    # 预计会改
```

### 8.4 集成测试示例

```bash
# tests/integration/targets/nginx_vhost/aliases
posix
destructive           # 会改系统
needs/root            # 需要 root
shippable/containers/group1
```

```yaml
# tests/integration/targets/nginx_vhost/tasks/main.yml
---
- name: 创建站点
  mycompany.tools.nginx_vhost:
    name: test1
    server_name: [test.example.com]
    root: /var/www/test1
    state: present
  register: r

- assert:
    that:
      - r is changed
      - r.path == '/etc/nginx/conf.d/test1.conf'

- name: 再跑一次应该幂等
  mycompany.tools.nginx_vhost:
    name: test1
    server_name: [test.example.com]
    root: /var/www/test1
  register: r2

- assert:
    that:
      - r2 is not changed

- name: check mode 不该改动
  mycompany.tools.nginx_vhost:
    name: test2
    root: /var/www/test2
  check_mode: true
  register: r3
- assert: {that: [r3 is changed]}

- stat: {path: /etc/nginx/conf.d/test2.conf}
  register: st
- assert: {that: [not st.stat.exists]}     # ⭐ check mode 真的没落盘

- name: 删除
  mycompany.tools.nginx_vhost: {name: test1, state: absent}
  register: r4
- assert: {that: [r4 is changed]}
```

### 8.5 sanity 常见报错与修法（**高频**）

| sanity 测试 | 报错 | 修法 |
|---|---|---|
| `validate-modules` | `missing-documentation` | 补 `DOCUMENTATION` |
| `validate-modules` | `option-missing-documentation` | 每个 option 都要 `description` |
| `validate-modules` | `doc-missing-type` | 每个 option 补 `type` |
| `validate-modules` | `return-incorrect-documented` | `RETURN` 与实际返回不符 |
| `validate-modules` | `version-added-must-be-major-or-minor` | `version_added` 必须是 major/minor 版本 |
| `validate-modules` | `invalid-version-added` | 必须字符串如 `"1.0.0"` |
| `validate-modules` | `doc-choices-do-not-match-spec` | DOCUMENTATION 的 choices 和 argument_spec 不一致 |
| `validate-modules` | `doc-default-does-not-match-spec` | 同上，default |
| `validate-modules` | `parameter-type-not-in-doc` | |
| `validate-modules` | `undocumented-parameter` | |
| `validate-modules` | `missing-module-documentation` | 缺 `author` |
| `validate-modules` | `invalid-documentation-markup` | `C()`/`I()`/`M()`/`L()`/`E()` 用法错 |
| `pep8` / `pylint` | `E501 line too long` | 拆行（上限 160） |
| `pylint` | `unused-import` | 删掉 |
| `pylint` | `ansible-bad-function` | 禁用 `open()`? → 用 `to_bytes` 包装 |
| `pylint` | `subprocess-popen` | 用 `module.run_command` 而非 subprocess |
| `pylint` | `ansible-bad-import` | 必须 `from __future__` 在最前 |
| `shebang` | 缺 shebang | 加 `#!/usr/bin/python` |
| `metaclass` | 缺 `__metaclass__ = type` | 加上 |
| `no-unwanted-files` | 目录里有不该有的文件 | 加进 `build_ignore` 或删掉 |
| `import` | 导入失败 | 检查相对导入路径 |
| `yamllint` | YAML 格式 | 修缩进/引号 |
| `ansible-doc` | 文档无法渲染 | 检查 YAML 缩进与特殊字符 |
| `pslint` / `psvalidate-modules` | PowerShell 模块 | |
| `runtime-metadata` | `meta/runtime.yml` 格式错 | |
| `changelog` | 缺 changelog fragment | 加 fragment 或标 `trivial` |
| `use-argspec-type-path` | `type='str'` 但语义是路径 | 改 `type='path'` |
| `no-bool-literals-compare`? | | |
| `futures` | 缺 `from __future__` | 加 |

**忽略清单**（临时手段，不要滥用）：
```bash
# tests/sanity/ignore-2.22.txt
plugins/modules/legacy.py validate-modules:missing-gplv3-header
plugins/lookup/old.py pylint:unused-import
```
> 文件名必须匹配 core 版本；`ansible-test sanity` 会自动读取对应版本的文件。**新版本发布时 ignore 文件里失效的条目会报错**（提醒清理）。

---

## 9. 调试模块的技巧

```bash
# ① 保留远端模块文件（最重要的调试手段）
ANSIBLE_KEEP_REMOTE_FILES=1 ansible node1 -m my_module -a 'x=1' -vvv

# ② 在远端 explode + execute
ssh node1
cd ~/.ansible/tmp/ansible-tmp-*/
python AnsiballZ_my_module.py explode     # 解包到 debug-dir/
python AnsiballZ_my_module.py execute     # 用原参数重跑
cd debug-dir
python -m pdb my_module.py args           # pdb 断点调试
# 或直接编辑 debug-dir/my_module.py 加 print，再 execute

# ③ 控制端调试 action plugin
python -m pdb $(which ansible-playbook) site.yml
ANSIBLE_DEBUG=1 ansible-playbook site.yml -vvvv

# ④ 看模块收到的原始参数
ansible node1 -m my_module -a 'x=1' -vvvv 2>&1 | grep -A30 'invocation'

# ⑤ 模块内输出调试信息
module.warn('调试信息')                    # → warnings 字段
display = Display(); display.vvv('...')    # action plugin 里用
import sys; print('x', file=sys.stderr)    # ⚠️ 会污染 JSON？不会，stderr 单独收集

# ⑥ 远端 Python 版本不对
ansible node1 -m raw -a 'python3 -V'
ansible-config dump --only-changed | grep -i interpreter
# inventory 里设：ansible_python_interpreter=/usr/bin/python3.11

# ⑦ 编码问题（非 UTF-8 环境）
# 所有文本处理走 to_bytes/to_native/to_text，别裸 str
```

**AnsiballZ 是什么**：Ansible 把模块代码 + 依赖的 module_utils + 参数打包成一个自解压 zip 脚本（`AnsiballZ_<module>.py`），推到远端用目标 Python 执行。`explode` 命令把它解开成可读的目录结构。

---

## 10. Python API（程序化调用 Ansible）

```python
# ⚠️ 官方声明：Python API 不是稳定公开 API，跨版本可能变。
# 生产集成优先用：ansible-playbook CLI / AWX-API / AAP / ansible-runner
```

### 10.1 推荐：`ansible-runner`（AAP 用的底层库）

```bash
pip install ansible-runner
```
```python
import ansible_runner

r = ansible_runner.run(
    private_data_dir='/tmp/demo',
    playbook='site.yml',                 # 或 playbook 定义 dict
    inventory='/tmp/demo/inventory',
    extravars={'app_version': '1.2.3'},
    verbosity=2,
    envvars={'ANSIBLE_FORKS': '20'},
    quiet=False,
    rotate_artifacts=10,
)
print(r.status)        # successful / failed / timeout / canceled
print(r.rc)
print(r.stats)         # 每主机的 ok/changed/failed/skipped/unreachable
for event in r.events:
    if event['event'] == 'runner_on_failed':
        print(event['event_data'])

# 异步/事件回调
def event_handler(event):
    print(event['event'], event.get('event_data', {}).get('task'))
    return True

ansible_runner.run_async(private_data_dir='/tmp/demo', playbook='site.yml',
                         event_handler=event_handler)

# 直接跑模块
ansible_runner.run(private_data_dir='/tmp/demo',
                   module='ping', module_args='', host_pattern='all',
                   inventory='/tmp/demo/inventory')
```
**目录约定**（private_data_dir）：
```text
/tmp/demo/
├── project/          # playbook、roles
├── inventory/        # hosts
├── env/              # 环境变量、ssh_key、passwords、settings
├── artifacts/        # 每次运行的产物（JSON 事件流）
└── args / cmd
```

### 10.2 原生 API（了解即可，不推荐生产用）

```python
from collections import namedtuple
from ansible.parsing.dataloader import DataLoader
from ansible.vars.manager import VariableManager
from ansible.inventory.manager import InventoryManager
from ansible.playbook.play import Play
from ansible.executor.task_queue_manager import TaskQueueManager
from ansible import context

context.CLIARGS = dict(
    connection='ssh', remote_user='devops', become=True, become_method='sudo',
    become_user='root', check=False, diff=False, forks=20, verbosity=0,
    tags=['all'], skip_tags=[], start_at_task=None,
)

loader = DataLoader()
inventory = InventoryManager(loader=loader, sources=['inventory/hosts.yml'])
variable_manager = VariableManager(loader=loader, inventory=inventory)

play_source = dict(
    name="API Play",
    hosts=['web'],
    gather_facts=False,
    tasks=[dict(action=dict(module='ping'))],
)
play = Play().load(play_source, variable_manager=variable_manager, loader=loader)

tqm = TaskQueueManager(
    inventory=inventory,
    variable_manager=variable_manager,
    loader=loader,
    passwords=dict(vault_pass='secret'),
)
try:
    result = tqm.run(play)
finally:
    tqm.cleanup()
    if loader:
        loader.cleanup_all_tmp_files()
```

**其他集成方式对比**：
| 方式 | 稳定性 | 适用 |
|---|---|---|
| `ansible-playbook` CLI + 解析退出码 | ⭐⭐⭐⭐⭐ | 最简单可靠，CI 首选 |
| **`ansible-runner`** | ⭐⭐⭐⭐ | 需要结构化事件流、异步、artifact |
| AWX/AAP REST API | ⭐⭐⭐⭐⭐ | 企业级，有审计/RBAC/凭据管理 |
| 原生 Python API | ⭐⭐ | 官方明示不保证稳定 |
| `ansible-navigator` + artifact JSON | ⭐⭐⭐⭐ | 需要 EE 环境 + 可回放记录 |

---

## 11. 模块开发最佳实践清单

```text
□ 先搜现成模块（ansible-doc -l | grep / galaxy search）
□ 文件头：shebang + coding + copyright + license + from __future__ + __metaclass__
□ DOCUMENTATION / EXAMPLES / RETURN 三个 docstring 齐全，用 r'''
□ 每个 option 有 description（列表 + 句号）、type、default/required/choices
□ author 是列表，格式 "Name (@github)"
□ version_added 是字符串
□ 用 FQCN 在 seealso / M() 引用其他模块
□ supports_check_mode=True 并【真正实现】check mode（所有写操作前 return）
□ 实现 diff（module._diff + result['diff']）
□ 幂等：先读当前状态，与期望比对，一致就 changed=False
□ 原子写：临时文件 + validate + atomic_move
□ 备份：module.backup_local()
□ 文件属性：add_file_common_args=True + load_file_common_arguments + set_fs_attributes_if_different
□ 敏感参数标 no_log=True（2.22+ 会自动注册为 secret）
□ 用 module.run_command(list) 而非字符串 + shell
□ 用 to_bytes / to_native 处理所有路径和文本
□ 缺依赖时用 missing_required_lib('xxx') 给出清晰提示
□ 显式 fail_json()，不要只依赖 rc != 0（2.24 起 rc 推断被移除）
□ 复杂逻辑拆成纯函数（便于单元测试）
□ 写单元测试 + 集成测试（含幂等性和 check mode 断言）
□ ansible-test sanity 全绿
□ 加 changelog fragment
□ 命名规范：*_facts 返回 ansible_facts，*_info 返回结构化数据，两者必须支持 check mode 且不修改系统
□ 不在模块里写死路径/版本，做成参数
□ 不在模块里 print() 到 stdout（会污染 JSON）
```

---

## 12. 快速起步命令

```bash
# ① 建 collection 骨架
mkdir -p ~/dev && cd ~/dev
ansible-galaxy collection init mycompany.tools
cd mycompany/tools

# ② 建角色骨架（放 collection 里）
ansible-galaxy init --init-path ./roles nginx

# ③ 写第一个 filter（最快见效）
mkdir -p plugins/filter
cat > plugins/filter/my_filters.py <<'PYEOF'
from __future__ import absolute_import, division, print_function
__metaclass__ = type

class FilterModule(object):
    def filters(self):
        return {'shout': lambda s: str(s).upper() + '!'}
PYEOF

# ④ 测
cat > test.yml <<'YEOF'
- hosts: localhost
  connection: local
  gather_facts: false
  tasks:
    - debug: {msg: "{{ 'hello' | mycompany.tools.shout }}"}
YEOF
ANSIBLE_COLLECTIONS_PATH=$HOME/dev ansible-playbook test.yml

# ⑤ 建模块
mkdir -p plugins/modules
cp /path/to/上面的模板 plugins/modules/my_module.py

# ⑥ 建测试
mkdir -p tests/{sanity,unit/plugins/modules,integration/targets}
touch tests/sanity/ignore-2.22.txt

# ⑦ 跑测试
pip install ansible-core antsibull-changelog pytest
ansible-test sanity --docker rockylinux9
ansible-test units --python 3.13

# ⑧ 构建 + 本地装
ansible-galaxy collection build --force
ansible-galaxy collection install ./mycompany-tools-1.0.0.tar.gz -p ./local --force
ANSIBLE_COLLECTIONS_PATH=./local ansible-doc mycompany.tools.my_module
```

**参考链接**：
| 主题 | URL |
|---|---|
| 模块开发总览 | https://docs.ansible.com/projects/ansible/latest/dev_guide/developing_modules_general.html |
| 模块架构与 argument_spec | https://docs.ansible.com/projects/ansible/latest/dev_guide/developing_program_flow_modules.html |
| 模块最佳实践（atomic_move 等） | https://docs.ansible.com/projects/ansible/latest/dev_guide/developing_modules_best_practices.html |
| module_utils 参考 | https://docs.ansible.com/projects/ansible/latest/reference_appendices/module_utils.html |
| 插件总览（19 类） | https://docs.ansible.com/projects/ansible/latest/plugins/plugins.html |
| Collection 开发 | https://docs.ansible.com/projects/ansible/latest/dev_guide/developing_collections.html |
| Collection 测试 | https://docs.ansible.com/projects/ansible/latest/dev_guide/testing.html |
| check mode / diff | https://docs.ansible.com/projects/ansible/latest/playbook_guide/playbooks_checkmode.html |
| ansible-runner | https://ansible-runner.readthedocs.io/ |
| antsibull-changelog | https://github.com/ansible/antsibull-changelog |
