---
title: "Ansible（07）：Roles、Collections 与 Vault"
date: 2026-11-24T09:00:00+08:00
draft: false
description: "role 目录与变量作用域、dependencies、collections 结构与 FQCN、galaxy 命令、requirements.yml、Vault 全套、no_log 与 2.22 secret masking。"
tags: ["Ansible", "Vault", "Collections"]
series: "Ansible 知识体系"
---

> **本系列（Ansible 知识体系）**：[00 版本基线与知识地图](/posts/ansible-00-version-baseline/) · [01 架构、安装与配置](/posts/ansible-01-arch-install-config/) · [02 清单 Inventory](/posts/ansible-02-inventory/) · [03 Ad-Hoc 与高频模块速查](/posts/ansible-03-adhoc-modules/) · [04 Playbook 语法与关键字](/posts/ansible-04-playbook/) · [05 变量、Facts 与模板引擎](/posts/ansible-05-vars-facts-templating/) · [06 流程控制与错误处理](/posts/ansible-06-control-flow/) · [07 Roles、Collections 与 Vault](/posts/ansible-07-roles-collections-vault/) · [08 连接、提权、Windows 与性能调试](/posts/ansible-08-connection-become-debug/) · [09 版本演进、考点与易错点](/posts/ansible-09-versions-pitfalls/) · [10 自定义模块与插件开发](/posts/ansible-10-module-plugin-dev/) · [11 自测题库](/posts/ansible-11-exam-question-bank/)


---

## 1. Role（角色）

### 1.1 为什么用 role

- **约定优于配置**：目录名固定，Ansible 自动加载对应文件
- **自动变量加载**：`defaults/`、`vars/` 不需要 `vars_files`
- **自动路径解析**：`files/`、`templates/` 里的相对路径自动生效
- **可复用、可分享**：galaxy 一键安装
- **依赖管理**：`meta/main.yml` 声明前置角色

### 1.2 目录结构（**必背**）

```text
roles/
└── nginx/
    ├── tasks/main.yml          # ← 必需（其他都可选）。任务主体
    ├── handlers/main.yml       # 处理器
    ├── defaults/main.yml       # 默认变量（优先级最低，#2）
    ├── vars/main.yml           # 角色变量（优先级高，#15）
    ├── files/                  # copy 模块的 src 自动从这里找
    │   ├── nginx.conf
    │   └── certs/server.crt
    ├── templates/              # template 模块的 src 自动从这里找（可省 .j2 后缀）
    │   └── nginx.conf.j2
    ├── meta/main.yml           # 依赖声明 + galaxy 元数据
    ├── library/                # 角色私有模块
    ├── module_utils/           # 角色私有模块工具
    ├── lookup_plugins/         # 角色私有 lookup
    ├── filter_plugins/         # 角色私有 filter
    ├── tests/
    │   ├── test.yml            # 测试 playbook
    │   └── inventory
    └── README.md
```

**自动加载规则**：
| 引用 | 自动查找路径 |
|---|---|
| `tasks/main.yml` 里 `copy: src=x.conf` | `roles/nginx/files/x.conf` → `roles/nginx/x.conf` → playbook 目录 |
| `template: src=nginx.conf.j2` | `roles/nginx/templates/nginx.conf.j2` → `roles/nginx/nginx.conf.j2` |
| `template: src=nginx.conf`（省后缀） | `roles/nginx/templates/nginx.conf.j2` ✅ 会自动补 `.j2` |
| `include_tasks: sub.yml` | `roles/nginx/tasks/sub.yml` |
| `vars_files: x.yml` | 相对于 playbook，不是 role |

**特殊变量**：
- `role_path` = 当前角色的绝对路径（`{{ role_path }}/files/x`）
- `ansible_role_name` = `nginx`（含 namespace 时是 `ns.nginx`）
- `role_name` = 同上（老名）

### 1.3 调用 role 的四种方式

```yaml
# ① roles: 关键字（静态，play 加载时展开）
- hosts: web
  roles:
    - common                      # 简写
    - role: nginx                 # 完整写法
      vars: {nginx_port: 8080}
      when: env_name == 'prod'
      tags: [web]
      become: true
    - name: nginx                 # 也可用 name 代替 role
    - src: nginx
      version: 1.2.0              # 仅对 galaxy 装的有意义
    - {role: nginx, nginx_port: 80}   # 老写法：参数直接平铺（不推荐）

# ② import_role（静态）
  tasks:
    - import_role:
        name: nginx
        tasks_from: install       # 执行 tasks/install.yml（不是 main.yml）
        handlers_from: main
        defaults_from: main
        vars_from: main
        apply: {tags: [nginx], become: true}
        allow_duplicates: false
        public: true

# ③ include_role（动态，可循环、可用变量名）
  tasks:
    - include_role:
        name: "{{ item }}"
      loop: [common, nginx, app]
    - include_role:
        name: nginx
        tasks_from: config
        public: false             # 默认：角色变量不外泄到 play

# ④ 依赖（meta/main.yml）—— 自动加载
```

### 1.4 `public` 参数的作用（易忽略）

```yaml
# roles/nginx/vars/main.yml
nginx_conf_dir: /etc/nginx

- include_role: {name: nginx, public: false}    # 默认
- debug: {var: nginx_conf_dir}                   # ❌ undefined（变量封闭在角色内）

- include_role: {name: nginx, public: true}
- debug: {var: nginx_conf_dir}                   # ✅ 可用
```
> `roles:` 关键字和 `import_role` **默认 public: true**；`include_role` **默认 public: false**。这是历史包袱，容易踩。

### 1.5 role 变量作用域与命名（最佳实践）

```yaml
# roles/nginx/defaults/main.yml  ← 所有「可被外部覆盖」的参数
---
nginx_version: "1.24.0"
nginx_port: 80
nginx_worker_processes: "{{ ansible_facts['processor_vcpus'] | default(2) }}"
nginx_user: nginx
nginx_enable_ssl: false
nginx_upstreams: []
nginx_extra_configs: {}

# roles/nginx/vars/main.yml  ← 角色内部固定值（不希望被 play vars 覆盖）
---
nginx_conf_dir: /etc/nginx
nginx_pkg_name: "{{ 'nginx' if ansible_facts['os_family'] == 'RedHat' else 'nginx' }}"
nginx_service_name: nginx
```

**变量命名规范**：`ansible-lint` 的 `var-naming[no-role-prefix]` 规则建议**所有 role 变量加角色名前缀**：
```yaml
# ✅ 推荐（避免多角色变量冲突）
nginx_port: 80
nginx_worker_processes: 4
# ❌ 容易冲突
port: 80
worker_processes: 4
```

### 1.6 `tasks_from`：把一个 role 拆成多个入口

```text
roles/nginx/tasks/
├── main.yml         # 默认入口
├── install.yml
├── config.yml
└── ssl.yml
```
```yaml
# main.yml 里编排
---
- import_tasks: install.yml
  tags: [nginx, install]
- import_tasks: config.yml
  tags: [nginx, config]
- import_tasks: ssl.yml
  tags: [nginx, ssl]
  when: nginx_enable_ssl | bool
```
```yaml
# 只想跑配置部分
- include_role: {name: nginx, tasks_from: config}
```

### 1.7 `meta/main.yml`（依赖与 galaxy 元数据）

```yaml
---
galaxy_info:
  role_name: nginx                # 可选，默认取目录名
  namespace: mycompany            # collection 风格命名
  author: devops team
  description: Nginx 部署与配置管理
  company: ACME
  license: MIT
  min_ansible_version: "2.15"
  platforms:
    - name: EL
      versions: [8, 9]
    - name: Ubuntu
      versions: [focal, jammy]
  galaxy_tags: [web, nginx, reverse_proxy]

dependencies:
  - common                                    # 简写
  - role: firewall                            # 完整写法
    vars:
      firewall_allowed_ports: "{{ nginx_ports }}"
    when: manage_firewall | default(true) | bool
  - role: selinux
    allow_duplicates: false                   # 默认 false：同名依赖只加载一次
  - src: geerlingguy.docker                   # galaxy 依赖
    version: 7.1.0

# ⚠️ dependencies 里的 role 在【当前 role 的 tasks 之前】执行
```

**依赖的坑**：
1. **依赖默认只加载一次**（`allow_duplicates: false`）→ 如果两个 role 依赖同一个基础 role 但传不同参数，第二次会被跳过
2. 依赖的执行顺序是**深度优先**：A 依赖 B，B 依赖 C → C → B → A
3. 依赖里的 `vars` 优先级是第 20 级（role 参数），很高
4. 循环依赖会报错
5. `dependencies` **不支持** `include_role` 那种动态性（是静态解析的）

---

## 2. Collections（集合）

### 2.1 为什么要 collection

- 2.10 起，**模块从 ansible-core 移出**，独立版本化发布
- 一个 collection = 模块 + 插件 + 角色 + playbook + 文档 + 测试，**独立版本号**
- 通过 Galaxy 分发，`requirements.yml` 钉版本
- 不同项目可以用不同版本的 collection（EE 里隔离）

### 2.2 目录结构

```text
mycompany/mytools/                    # namespace/collection_name
├── galaxy.yml                        # ← 必需：元数据
├── README.md
├── LICENSE
├── meta/
│   └── runtime.yml                   # ← plugin_routing / action_groups / requires_ansible
├── plugins/
│   ├── modules/                      # 模块（.py）
│   │   └── my_module.py
│   ├── module_utils/
│   ├── action/
│   ├── become/
│   ├── cache/
│   ├── callback/
│   ├── cliconf/
│   ├── connection/
│   ├── doc_fragments/
│   ├── filter/                       # Jinja2 filter
│   ├── httpapi/
│   ├── inventory/                    # 动态清单插件
│   ├── lookup/
│   ├── netconf/
│   ├── shell/
│   ├── strategy/
│   ├── terminal/
│   ├── test/                         # Jinja2 test
│   └── vars/
├── roles/
│   └── my_role/
├── playbooks/
├── docs/
├── extensions/                       # 额外内容（如 molecule 场景）
└── tests/
```

### 2.3 FQCN（全限定集合名）

```yaml
# 格式：<namespace>.<collection>.<plugin>
- ansible.builtin.copy: {...}                    # 核心模块
- community.general.ufw: {...}
- ansible.posix.firewalld: {...}
- community.docker.docker_container: {...}
- kubernetes.core.k8s: {...}
- amazon.aws.ec2_instance: {...}
- ansible.windows.win_service: {...}
- ansible.netcommon.cli_command: {...}
- cisco.ios.ios_config: {...}

# 模板里也用 FQCN
"{{ lookup('ansible.builtin.file', '/etc/x') }}"
"{{ 'yes' | ansible.builtin.bool }}"             # 一般不需要全限定 filter
```

**为什么必须写 FQCN**（`ansible-lint` 的 `fqcn[action]` 规则）：
1. 避免命名冲突（`community.general.docker_container` vs `community.docker.docker_container`）
2. 明确依赖来源，`ansible-lint`/`ansible-builder` 能自动扫描出需要哪些 collection
3. **redirect 机制**：老名字 `mount` 实际会 redirect 到 `ansible.posix.mount`，写全名跳过这层解析（更快、更明确）

### 2.4 `meta/runtime.yml`（重定向与弃用）

```yaml
---
requires_ansible: '>=2.15.0'
plugin_routing:
  modules:
    old_module_name:
      redirect: mycompany.mytools.new_module_name
    deprecated_module:
      deprecation:
        removal_version: 3.0.0
        warning_text: 该模块将在 3.0 移除，请用 xxx
    removed_module:
      tombstone:
        removal_version: 2.0.0
        warning_text: 已移除，请用 yyy
  action:
    old_action: {redirect: mycompany.mytools.new_action}
  module_utils:
    old_util: {redirect: mycompany.mytools.new_util}

action_groups:                     # 供 module_defaults 的 group/ 使用
  mygroup:
    - my_module
    - my_other_module
```

### 2.5 play 级 `collections:` 关键字

```yaml
- hosts: all
  collections:
    - community.general          # 本 play 里可省略前缀写 ufw
    - community.docker
  tasks:
    - ufw: {state: enabled}      # 等价于 community.general.ufw
```
**解析顺序**：先查 `collections:` 列出的命名空间，再查 `ansible.builtin`/`ansible.legacy`。
> ⚠️ `collections:` **不影响**已经写了 FQCN 的任务，也**不影响** role 内部的解析（role 有自己的 `collections` 元数据）。

### 2.6 常用 collection 速查

| Collection | 内容 |
|---|---|
| `ansible.builtin` | 核心模块（copy/file/template/yum/apt/service/user/...）——**随 ansible-core 安装，不能单独升级** |
| `ansible.posix` | mount/sysctl/selinux/seboolean/authorized_key/known_hosts/firewalld/iptables/acl/at/patch/synchronize |
| `ansible.windows` | win_* 全家桶 |
| `ansible.netcommon` | cli_command/cli_config/netconf_config/restconf_* + network_cli/netconf/httpapi 连接插件 |
| `ansible.utils` | 数据校验（validate）、fact 工具、ipaddr filter |
| `ansible.netconf`? | 不存在（是 `ansible.netcommon`） |
| `community.general` | **超大杂烩**（~1000 个模块）：ufw/npm/lvol/lvg/filesystem/modprobe/alternatives/sefcontext/json_query/dig/... |
| `community.docker` | docker_container/docker_image/docker_compose_v2/docker_login/docker_prune |
| `community.mysql` / `community.postgresql` | 数据库管理 |
| `community.crypto` | 证书/密钥（openssl_certificate、x509_crl、acme_certificate） |
| `community.libvirt` | KVM/libvirt |
| `kubernetes.core` | k8s/k8s_info/kubectl/helm/k8s_drain/k8s_cordon/k8s_taint |
| `amazon.aws` + `community.aws` | AWS |
| `azure.azcollection` | Azure |
| `google.cloud` | GCP |
| `cisco.ios` / `cisco.nxos` / `arista.eos` / `junipernetworks.junos` | 网络设备 |
| `netbox.netbox` | NetBox CMDB + 动态清单 |
| `ansible.utils` / `ansible.legacy` | |
| `community.vmware` | vSphere |
| `openstack.cloud` | OpenStack |
| `community.hashi_vault` | Vault 密钥管理集成 |
| `grafana.grafana` / `prometheus.community`? | 监控 |
| `middleware_automation.*` | 中间件 |

---

## 3. `ansible-galaxy` 命令全解

### 3.1 Collection 操作

```bash
# 搜索 / 查看
ansible-galaxy collection list                          # 已装的（含路径与版本）
ansible-galaxy collection list community.general        # 指定集合
ansible-doc -l | wc -l                                  # 装完后的模块总数

# 安装
ansible-galaxy collection install community.general
ansible-galaxy collection install community.general:==9.5.0     # 精确版本
ansible-galaxy collection install 'community.general:>=9.0,<10' # 范围
ansible-galaxy collection install kubernetes.core amazon.aws community.docker

# 从 requirements.yml 安装（生产标准做法）
ansible-galaxy collection install -r requirements.yml
ansible-galaxy collection install -r requirements.yml -p ./collections    # 装到项目内
ansible-galaxy collection install -r requirements.yml --force             # 强制重装
ansible-galaxy collection install -r requirements.yml --upgrade           # 升级
ansible-galaxy collection install -r requirements.yml -U --force-with-deps

# 离线 / 本地
ansible-galaxy collection install ./mycompany-mytools-1.0.0.tar.gz
ansible-galaxy collection install ./my_dir/ -p ./collections              # 从目录

# 构建与发布
ansible-galaxy collection init mycompany.mytools         # 生成骨架
ansible-galaxy collection build                          # 打成 .tar.gz
ansible-galaxy collection publish ./x.tar.gz --token=xxx
ansible-galaxy collection verify mycompany.mytools       # 校验签名/完整性

# 下载（离线打包）
ansible-galaxy collection download -r requirements.yml -p ./offline/
```

**默认安装路径**：`~/.ansible/collections/ansible_collections/<ns>/<col>/`
**其他搜索路径**：`/usr/share/ansible/collections/`、项目内 `./collections/`（需 `collections_path` 配置）

### 3.2 Role 操作

```bash
ansible-galaxy init myrole                          # 生成 role 骨架
ansible-galaxy init --offline --init-path ./roles myrole
ansible-galaxy role list                            # 已装的
ansible-galaxy role info geerlingguy.nginx          # 查信息
ansible-galaxy search nginx --platforms EL          # 搜索
ansible-galaxy install geerlingguy.nginx            # 装单个
ansible-galaxy install geerlingguy.nginx,6.0.0      # 指定版本
ansible-galaxy install -r requirements.yml          # 从文件
ansible-galaxy install -r requirements.yml -p ./roles --force
ansible-galaxy remove geerlingguy.nginx
ansible-galaxy import <github_user> <repo>          # 导入到 galaxy（已弱化）
```

### 3.3 `requirements.yml`（**版本钉死，生产必备**）

```yaml
---
# 角色
roles:
  - src: geerlingguy.nginx
    version: "7.0.0"
  - src: geerlingguy.docker
    version: "7.1.0"
  - src: https://github.com/myorg/myrole.git
    scm: git
    version: main
    name: myrole
  - src: git+https://gitlab.internal/ops/roles.git
    scm: git
    version: v1.2.0
    name: internal_roles

# 集合
collections:
  - name: community.general
    version: "9.5.0"                    # 精确版本（推荐）
  - name: ansible.posix
    version: ">=1.5.0,<2.0.0"
  - name: kubernetes.core
    version: "3.1.0"
    source: https://galaxy.ansible.com   # 可指定私有源
  - name: community.docker
    version: "3.12.1"
  - name: mycompany.mytools
    version: "1.0.0"
    source: https://hub.internal/api/galaxy/content/ah-api/
    type: galaxy
  - name: ./local_collections/mytools    # 本地路径
    type: dir
  - name: https://example.com/x.tar.gz   # URL
    type: url
```

**版本约束语法**：`==1.2.3`、`>=1.2`、`>1.0,<2.0`、`!=1.5`、`*`（任意）、`1.2.*`
> ⚠️ **`version: 1.0` 会被 YAML 解析成浮点数** → 一律加引号 `version: "1.0"`

**最佳实践**：
```bash
# 项目内锁定，提交 git
ansible-galaxy collection install -r requirements.yml -p ./collections
ansible-galaxy role install -r requirements.yml -p ./roles
echo "collections/ansible_collections/" >> .gitignore     # 装出来的不提交
git add requirements.yml ansible.cfg                       # 配置提交
```
```ini
# ansible.cfg 指向项目内路径
[defaults]
collections_path = ./collections
roles_path = ./roles
```

### 3.4 私有 Galaxy / Automation Hub

```ini
# ansible.cfg
[galaxy]
server_list = my_hub, galaxy
galaxy_ignore_certs = False

[galaxy_server.my_hub]
url = https://hub.internal/api/galaxy/
token = <your_token>              # 或用 auth_url + username/password（Keycloak）
username = devops
# validate_certs = True

[galaxy_server.galaxy]
url = https://galaxy.ansible.com/
```
```bash
# 生成 token：Automation Hub → Token management
ansible-galaxy token init         # 写到 ~/.ansible/galaxy_token
```

---

## 4. Vault（加密）

### 4.1 原理

- 加密算法：**AES-256-CTR + HMAC-SHA256**
- 文件头：`$ANSIBLE_VAULT;1.1;AES256`（后面是 vault-id 时变成 `;1.2;AES256;<id>`）
- 内容整体加密后 hex 编码，每 80 字符换行
- 密码派生：PBKDF2 + SHA256（10000 轮）
- **加密是全文的**，运行时在内存中解密，用完即弃

### 4.2 命令全表

```bash
# 创建/编辑/查看
ansible-vault create secrets.yml              # 新建加密文件（进编辑器）
ansible-vault edit secrets.yml                # 解密→编辑→重新加密（原子）
ansible-vault view secrets.yml                # 只读查看
ansible-vault encrypt plaintext.yml           # 加密已有文件
ansible-vault decrypt secrets.yml             # 解密（⚠️ 变成明文，记得再 encrypt）
ansible-vault rekey secrets.yml               # 换密码

# 加密单个字符串（写进 YAML）
ansible-vault encrypt_string 'S3cr3tP@ss' --name 'vault_db_password'
# 输出：
# vault_db_password: !vault |
#           $ANSIBLE_VAULT;1.1;AES256
#           3331346139666435...
# Encryption successful

# 多文件操作
ansible-vault encrypt secrets1.yml secrets2.yml
ansible-vault view *.yml

# 从 stdin / 到 stdout
echo 'mysecret' | ansible-vault encrypt_string --stdin-name 'vault_api_key'
ansible-vault view - < secrets.yml

# 运行 playbook
ansible-playbook site.yml --ask-vault-pass                    # 交互输入
ansible-playbook site.yml --vault-password-file ~/.vault_pass # 文件（明文或脚本）
ansible-playbook site.yml --vault-id dev@~/.vault_dev         # 指定身份
ansible-playbook site.yml --vault-id prod@prompt              # 交互输入某身份
ansible-playbook site.yml --vault-id dev@pass1 --vault-id prod@pass2   # 多身份

# 其他
ansible-vault --help
ansible-vault encrypt --vault-id myid@file x.yml
```

### 4.3 密码提供方式（优先级与安全性）

| 方式 | 命令/配置 | 安全性 |
|---|---|---|
| 交互输入 | `--ask-vault-pass` | ⭐⭐⭐⭐⭐ 最安全，但不能自动化 |
| 密码文件（明文） | `--vault-password-file ~/.vault_pass` | ⭐⭐ 文件权限必须 600 |
| 密码脚本 | `--vault-password-file ~/.vault_pass.sh` | ⭐⭐⭐⭐ 可从密钥系统动态取 |
| 环境变量 | `ANSIBLE_VAULT_PASSWORD_FILE` | ⭐⭐⭐ |
| ansible.cfg | `vault_password_file = ~/.vault_pass.sh` | ⭐⭐⭐ |
| CI 变量注入 | 生成临时文件 | ⭐⭐⭐ 需确保 CI 日志不泄漏 |

**密码脚本标准写法**：
```bash
#!/bin/bash
# ~/.ansible/vault_pass.sh  （chmod 700）
set -euo pipefail
# 方式1：从密钥文件读
cat ~/.ansible/.vault_secret
# 方式2：从环境变量读
# echo "$VAULT_PASSWORD"
# 方式3：从 HashiCorp Vault 取
# vault kv get -field=ansible secret/ansible/vault_password
# 方式4：从 macOS Keychain 取
# security find-generic-password -s ansible-vault -w
```

### 4.4 Vault ID（多身份，**多环境必备**）

```bash
# 用不同身份加密不同环境
ansible-vault encrypt --vault-id dev@~/.vault_dev   inventory/dev/group_vars/all/vault.yml
ansible-vault encrypt --vault-id prod@~/.vault_prod inventory/prod/group_vars/all/vault.yml

# 运行时只需提供对应身份
ansible-playbook site.yml -i inventory/dev --vault-id dev@~/.vault_dev
ansible-playbook site.yml -i inventory/prod --vault-id prod@prompt
```

```ini
# ansible.cfg
[vault]
vault_identity = dev@~/.vault_dev                 # 默认加密身份
vault_identity_list = dev@~/.vault_dev, prod@~/.vault_prod   # 解密时尝试的身份列表
vault_encrypt_identity = prod                      # 加密用哪个
default_vault_id = dev
```

**规则**：
- vault-id 只是**标签**，用于告诉 Ansible「用哪个密码试」
- 加密文件头会记录 id：`$ANSIBLE_VAULT;1.2;AES256;prod`
- 没有 id 的文件（`;1.1;`）会用**所有**提供的密码尝试解密
- **id 不提供任何额外安全**（不是访问控制），只是便利性
- ⚠️ 2.20 起 `vault`/`unvault` filter **移除了 `vaultid` 参数**

### 4.5 生产标准模式：明文 + vault 分层

```yaml
# inventory/prod/group_vars/all/main.yml  （明文，提交 git）
---
db_host: db1.internal
db_port: 5432
db_user: appuser
api_endpoint: https://api.internal

# 明文变量指向 vault 变量（间接层）
db_password: "{{ vault_db_password }}"
api_token: "{{ vault_api_token }}"
```

```yaml
# inventory/prod/group_vars/all/vault.yml  （ansible-vault encrypt，提交 git）
---
vault_db_password: "R3alP@ssw0rd!"
vault_api_token: "ghp_xxxxxxxxxxxx"
```

**为什么加间接层**：
1. 任务里只写 `db_password`，语义清晰，不暴露加密细节
2. 换密钥/迁移环境时只改 vault.yml
3. `--diff` 输出里显示 `{{ vault_db_password }}` 而不是明文
4. 代码审查时能看到「这里用了密钥」

**加密 vault.yml**：
```bash
ansible-vault encrypt inventory/prod/group_vars/all/vault.yml --vault-id prod@~/.vault_prod
git add inventory/prod/group_vars/all/vault.yml       # 密文可以提交
```

### 4.6 Vault 的坑

| 坑 | 说明 |
|---|---|
| `--diff` 泄漏明文 | template/copy 的 diff 会显示解密后的内容 → 敏感文件加 `no_log: true` 或避免 diff |
| `-vvvv` 泄漏 | 完整 verbosity 会打印模块参数（含解密后的密码）→ 敏感任务加 `no_log: true` |
| `log_path` 泄漏 | 日志文件可能记录变量 → 配 `log_filter` 正则 |
| `.retry` 文件 | 失败重试文件可能含主机信息，一般不含密码 |
| 忘记备份密码 | vault 密码丢了**无法恢复**（无后门） |
| `ansible-vault decrypt` 后忘了 encrypt | 明文提交到 git → 用 pre-commit hook 检查 |
| 编辑加密文件用普通编辑器 | 会保存成密文的乱码 → 必须用 `ansible-vault edit` |
| vault 加密整个 playbook | 可以，但不利于评审；推荐只加密变量文件 |
| CI 里用明文密码文件 | 需确保 CI secret 机制 + 任务结束清理 |
| `encrypt_string` 的输出缩进 | 粘贴时要保持 YAML 缩进（`!vault \|` 后面的内容缩进） |
| 多个 vault 文件用不同密码 | 需要 `vault_identity_list` 或多次 `--vault-id` |

**pre-commit 防泄漏**：
```yaml
# .pre-commit-config.yaml
repos:
  - repo: https://github.com/pre-commit/pre-commit-hooks
    rev: v4.6.0
    hooks:
      - id: detect-private-key
      - id: check-added-large-files
  - repo: https://github.com/gitleaks/gitleaks
    rev: v8.18.0
    hooks: [{id: gitleaks}]
  - repo: https://github.com/ansible/ansible-lint
    rev: v6.30.0
    hooks: [{id: ansible-lint}]
```

---

## 5. `no_log` 与密钥保护

### 5.1 `no_log` 的三个层级

```yaml
# ① 任务级（最常用）
- name: 创建数据库用户
  community.mysql.mysql_user:
    name: app
    password: "{{ vault_db_password }}"
    priv: 'app_db.*:ALL'
    state: present
  no_log: true                    # 该任务的参数与返回值都不打印

# ② play 级（影响所有任务，慎用——排障会很痛苦）
- hosts: db
  no_log: true

# ③ 模块参数级（部分模块支持）
- uri:
    url: "{{ u }}"
    url_password: "{{ p }}"       # 模块内部对该参数标了 no_log
```

### 5.2 `no_log` 的行为与副作用

| 行为 | 说明 |
|---|---|
| 任务输出 | 显示 `"censored": "the output has been hidden due to the fact that 'no_log=true' was specified for this result"` |
| 参数（`-v`） | 不显示 `invocation` |
| `--diff` | 不显示 diff |
| **错误信息也被隐藏** | ⚠️ **最大副作用**：任务失败时你看不到原因 |
| 循环中的 `no_log` | 整个循环输出被隐藏 |

**解决「no_log 让排障变瞎」的标准技巧**：
```yaml
- name: 敏感操作（可控输出）
  community.mysql.mysql_user: {...}
  no_log: true
  register: result
  failed_when: result is failed

- name: 失败时才输出（不含密码）
  ansible.builtin.debug:
    msg: "数据库用户创建失败：rc={{ result.rc | default('n/a') }}"
  when: result is failed
```

**`display_args_to_stdout`**：
```ini
[defaults]
display_args_to_stdout = True    # 在任务名后显示参数（配合 no_log 时会显示 "***"）
```

### 5.3 ⚠️ core 2.22 的重大变更：Secret Masking

来源：官方 [core 2.22 Porting Guide](https://docs.ansible.com/projects/ansible/latest/porting_guides/porting_guide_core_2.22.html)

**新机制**：Ansible 现在会**注册已知密钥值**，在所有输出边界（屏幕、日志、callback、模块日志）统一替换为 **`$REDACTED$`**。

| 变更 | 说明 |
|---|---|
| `no_log` 参数不再产生 `VALUE_SPECIFIED_IN_NO_LOG_PARAMETER` 占位符 | 真实值**留在结果里**，只在输出时被遮蔽 |
| `debug` 模块**无法显示已注册的 secret** | 任何 verbosity 都不行 |
| Callback 插件收到的是**已遮蔽**的 `result.result` | 数字型 secret 会变成字符串 `$REDACTED$` |
| 模块日志占位符 `NOT_LOGGING_PARAMETER`/`NOT_LOGGING_PASSWORD` | 统一改为 `$REDACTED$` |
| `AnsibleModule.run_command()` | 不再把密码样式的 CLI 参数改写成 `********` |
| `uri` 模块 | 不再从响应键里剥离 `no_log` 值 |
| `heuristic_log_sanitize()` 启发式（如改写 `user:password@host`） | 不再应用；**2.25 移除** |

**新增的用户侧工具**：
```yaml
# ① 自定义 Jinja filter 注册 secret
- set_fact:
    my_token: "{{ some_value | ansible.builtin.register_secret }}"
# 之后 my_token 的值在任何输出里都会变成 $REDACTED$

# ② 遮蔽模板输出
- debug:
    msg: "{{ '连接串：postgres://user:' ~ pw ~ '@host/db' | ansible.builtin.mask_secrets }}"
```

**自动注册为 secret 的来源**：
- CLI 密码参数：`--ask-pass`、`--ask-become-pass`、`--ask-vault-pass` 输入的值
- `vars_prompt` 中 `private: true` 的输入
- 插件配置项声明 `secret: true` 的值
- `no_log: true` 的参数值

**插件开发者**：
```python
# Python
from ansible.module_utils.secrets import register_secret, mask_secrets
# PowerShell / C#
# Ansible.Secrets
```

**未覆盖的场景（重要安全提示）**：
> 网络设备的 `persistent_log_messages` **不在**遮蔽范围内 —— `ansible-connection` 进程拿不到控制节点的 secret 注册表，敏感数据可能**以明文出现在这些日志里**。管理网络设备时注意检查 `~/.ansible/pc/` 下的日志。

**2.25 移除计划**：
| 项 | 移除版本 |
|---|---|
| `heuristic_log_sanitize()` | 2.25 |
| `remove_values()` / `sanitize_keys()` | 2.25 |
| `run_cmd()` 的 `live` 参数（绕过遮蔽） | 2.25 |

### 5.4 密钥管理最佳实践（分层）

| 层级 | 做法 |
|---|---|
| 存储 | vault 加密的 `group_vars/<env>/vault.yml`，明文变量间接引用 |
| 版本控制 | 密文提交 git，明文永不提交；pre-commit 跑 gitleaks |
| 传输 | `no_log: true` 在敏感任务上；2.22+ 依赖 secret masking |
| 日志 | `log_path` + `log_filter`；CI 日志脱敏 |
| CI/CD | 密码脚本从 Vault/KMS/CI secret 动态取，任务结束删除临时文件 |
| 权限 | vault 密码文件 `chmod 600`；缓存目录 `chmod 700` |
| 轮换 | 定期 `ansible-vault rekey`；密码泄漏立即轮换 |
| 审计 | 用 AAP/Controller 集中执行，credential 不下发到执行者 |
| 升级 | 2.22 前用 `no_log`，2.22+ 优先用 `register_secret`/`mask_secrets` 做精细控制 |
| 网络日志 | 注意 `persistent_log_messages` 不脱敏 |

### 5.5 更进阶：外部密钥系统

```yaml
# HashiCorp Vault 集成（community.hashi_vault）
- name: 从 Vault 取密钥
  set_fact:
    db_password: "{{ lookup('community.hashi_vault.vault_kv2_get', 'secret/data/db',
                            url='https://vault.internal:8200',
                            auth_method='approle',
                            role_id=role_id, secret_id=secret_id).secret.password }}"
  no_log: true

# 或用 ansible.builtin.pipe + vault CLI
- set_fact:
    token: "{{ lookup('pipe', 'vault kv get -field=token secret/app') }}"
  no_log: true
```
> ⚠️ lookup 在**控制节点**执行，需要控制节点能访问 Vault 且有凭据。生产建议走 AAP credential 或 EE 注入。
