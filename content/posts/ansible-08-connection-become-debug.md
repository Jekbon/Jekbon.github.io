---
title: "Ansible（08）：连接、提权、Windows 与性能调试"
date: 2026-11-25T09:00:00+08:00
draft: false
description: "connection 插件、SSH 调优、become 提权、Windows/winrm、网络设备、性能优化、调试体系与 CI/CD。"
tags: ["Ansible", "SSH", "Windows", "调试"]
series: "Ansible 知识体系"
---

> **本系列（Ansible 知识体系）**：[00 版本基线与知识地图](/posts/ansible-00-version-baseline/) · [01 架构、安装与配置](/posts/ansible-01-arch-install-config/) · [02 清单 Inventory](/posts/ansible-02-inventory/) · [03 Ad-Hoc 与高频模块速查](/posts/ansible-03-adhoc-modules/) · [04 Playbook 语法与关键字](/posts/ansible-04-playbook/) · [05 变量、Facts 与模板引擎](/posts/ansible-05-vars-facts-templating/) · [06 流程控制与错误处理](/posts/ansible-06-control-flow/) · [07 Roles、Collections 与 Vault](/posts/ansible-07-roles-collections-vault/) · [08 连接、提权、Windows 与性能调试](/posts/ansible-08-connection-become-debug/) · [09 版本演进、考点与易错点](/posts/ansible-09-versions-pitfalls/) · [10 自定义模块与插件开发](/posts/ansible-10-module-plugin-dev/) · [11 自测题库](/posts/ansible-11-exam-question-bank/)


---

## 1. Connection 插件全表

| 插件 | 用途 | 关键变量 |
|---|---|---|
| `ansible.builtin.ssh` | **Linux 默认**（走系统 OpenSSH） | `ansible_ssh_*`、`ansible_host`、`ansible_port`、`ansible_user` |
| `ansible.builtin.paramiko` | 纯 Python SSH 实现（不依赖 OpenSSH 客户端） | 同上；Windows 控制节点用 |
| `ansible.builtin.local` | 本地执行（控制节点自己） | 无 |
| `ansible.builtin.winrm` | Windows（老） | `ansible_winrm_*` |
| `ansible.builtin.psrp` | Windows（PowerShell Remoting，2.14+ 推荐） | `ansible_psrp_*` |
| `ansible.netcommon.network_cli` | 网络设备 SSH CLI | `ansible_network_os`、`ansible_become_method: enable` |
| `ansible.netcommon.netconf` | NETCONF 协议 | `ansible_network_os`、`ansible_netconf_ssh_config` |
| `ansible.netcommon.httpapi` | REST API 类设备（NX-API、Arista eAPI） | `ansible_httpapi_*` |
| `ansible.netcommon.libssh` | libssh 实现 | |
| `community.docker.docker_container` / `docker_api` | 进容器执行 | `ansible_docker_extra_args` |
| `containers.podman.podman` | Podman 容器 | |
| `kubernetes.core.kubectl` / `community.okd.oc` | 进 K8s Pod | `ansible_kubectl_*` |
| `amazon.aws.aws_ssm` | 通过 SSM 连 EC2（无需 SSH） | `ansible_aws_ssm_*` |
| `community.vmware.vmware_tools` | 通过 VMware Tools | |
| `ansible.builtin.worker`? | 内部 | |
| `local` + `delegate_to` | 常用组合 | |

**⚠️ core 2.20 变更**：`DEFAULT_TRANSPORT`（即 `[defaults] transport`）**不再接受 `smart`** 值。以前 `transport = smart` 会自动在 ssh/paramiko 间选择，现在必须显式写 `ssh` 或 `paramiko`。

```ini
# ansible.cfg
[defaults]
transport = ssh          # 或直接不写（默认 ssh）；写 smart 会报错
```

### 1.1 连接插件的查看与指定

```bash
ansible-doc -t connection -l                  # 列出所有连接插件
ansible-doc -t connection ansible.builtin.ssh # 看文档与配置项
```
```yaml
- hosts: all
  connection: ansible.builtin.ssh     # play 级
  tasks:
    - command: x
      connection: local               # task 级
```
```bash
ansible all -m ping -c local          # 命令行
```

---

## 2. SSH 连接深度调优（**性能第一优先级**）

### 2.1 关键配置

```ini
[ssh_connection]
# ① 连接复用（最重要的优化）
ssh_args = -o ControlMaster=auto -o ControlPersist=600s -o ServerAliveInterval=30 -o ServerAliveCountMax=6
control_path = /tmp/ansible-ssh-%%h-%%p-%%r     # %%h/%%p/%%r 是字面量转义；路径太长会报错
control_path_dir = ~/.ansible/cp                # 推荐用目录 + 默认命名

# ② Pipelining（减少 SSH 往返，第二重要）
pipelining = True                                # 通过 stdin 传模块，不落地临时文件

# ③ 传输方式
transfer_method = smart                          # smart/scp/sftp/pscp/psftp
retries = 3                                      # 传输失败重试

# ④ 附加参数
scp_extra_args = -o StrictHostKeyChecking=no
sftp_extra_args =
ssh_common_args = -o ProxyJump=bastion           # 也可写在 inventory 的 ansible_ssh_common_args
```

### 2.2 `ControlPersist` 详解

```text
-o ControlMaster=auto    第一个连接建立 master socket，后续复用
-o ControlPersist=600s   master 在最后一个连接关闭后再保持 600 秒
```
**默认值 `ControlPersist=60s` 太短**：任务间隔超过 60s 就要重连（每次重连 ~0.3-1s）。大批量操作建议 **600s ~ 3600s**。

```bash
# 查看/管理 master 连接
ls -l ~/.ansible/cp/                       # 每个目标一个 socket
ssh -O check user@host                     # 检查 master 是否活着
ssh -O stop user@host                      # 关闭 master
ssh -O exit user@host
rm -rf ~/.ansible/cp/*                     # 全部清掉（socket 损坏时救急）
```

**坑**：
- `control_path` 路径**超过 104 字符**会导致 socket 创建失败（Unix socket 路径长度限制）→ 用短路径如 `/tmp/a-%%h-%%p` 或用 `control_path_dir`
- socket 文件损坏 → 连接随机失败，重跑又好 → 清理 socket 目录
- **跳板机场景**下 ControlPersist 可能失效，需要在 ProxyCommand 里也配

### 2.3 `pipelining` 详解

**原理**：不用 SCP/SFTP 先把模块文件传到远端，而是通过 SSH stdin 直接把模块代码喂给远端 Python 解释器。

**收益**：每个任务**少一次 SSH 往返 + 少一次磁盘写入** → 大量任务时提速 30-50%

**代价与坑**：
1. **必须关闭 sudo 的 `requiretty`**：
   ```
   # /etc/sudoers.d/ansible
   Defaults:devops !requiretty
   ```
   否则报 `sudo: sorry, you must have a tty to run sudo`
2. 某些模块**强制禁用 pipelining**（需要写文件的场景，如 `synchronize`、部分 Windows 模块）
3. 远端 shell 如果输出 banner/MOTD 到 stdout → 会污染模块的 JSON 输出 → 报 `MODULE FAILURE` + JSON 解析错误
   - 解法：清理 `/etc/profile.d/*.sh` 里的 echo；或 `ansible_shell_executable` 用非登录 shell
4. 与 `become` 组合时，密码交互可能出问题

### 2.4 Host Key Checking

```ini
[defaults]
host_key_checking = False      # 快速但不安全（中间人风险）
```
```bash
export ANSIBLE_HOST_KEY_CHECKING=False      # 环境变量
```

**安全的做法（生产推荐）**：预置 known_hosts
```yaml
- name: 收集并预置 host key（在控制节点执行一次）
  ansible.builtin.known_hosts:
    path: "{{ lookup('env','HOME') }}/.ssh/known_hosts"
    name: "{{ ansible_host }}"
    key: "{{ lookup('pipe', 'ssh-keyscan -T 5 -t rsa,ecdsa,ed25519 ' ~ ansible_host ~ ' 2>/dev/null') }}"
    state: present
    hash_host: yes
  delegate_to: localhost
  run_once: false
```
```bash
# 命令行批量预置
for h in $(ansible all --list-hosts | tail -n +2 | tr -d ' '); do
  ssh-keyscan -H "$h" >> ~/.ssh/known_hosts 2>/dev/null
done
sort -u ~/.ssh/known_hosts -o ~/.ssh/known_hosts
```

### 2.5 跳板机（Bastion）三种方式

```yaml
# ① ProxyJump（OpenSSH 7.3+，最简洁）
all:
  vars:
    ansible_ssh_common_args: '-o ProxyJump=ops@bastion.example.com:20080'

# ② ProxyCommand（兼容性最好）
all:
  vars:
    ansible_ssh_common_args: >-
      -o ProxyCommand="ssh -q -W %h:%p -p 20080 ops@bastion.example.com"

# ③ ~/.ssh/config（Ansible 透明使用，推荐长期使用）
```
```bash
# ~/.ssh/config
Host bastion
    HostName 203.0.113.10
    Port 20080
    User ops
    IdentityFile ~/.ssh/id_ed25519
    ControlMaster auto
    ControlPath ~/.ssh/cm-%r@%h:%p
    ControlPersist 3600

Host 172.16.*
    ProxyJump bastion
    User root
    StrictHostKeyChecking accept-new
    ServerAliveInterval 30
```

### 2.6 SSH 排障流程

```bash
# ① 手工复现 Ansible 的连接
ssh -vvv -o ControlMaster=no -o ControlPersist=no \
    -i ~/.ssh/id_ed25519 -p 22 devops@10.0.0.11 'echo ok'

# ② 看 Ansible 实际用的命令
ansible node1 -m ping -vvvv 2>&1 | grep -E 'ESTABLISH SSH|EXEC'

# ③ 端口连通性
nc -vz 10.0.0.11 22
timeout 5 bash -c '</dev/tcp/10.0.0.11/22' && echo open

# ④ 密钥问题
ssh-add -l                                  # agent 里有什么
ssh -o IdentitiesOnly=yes -i key user@host  # 强制只用指定密钥

# ⑤ 超时/丢包
mtr -rwzbc 20 10.0.0.11
```

| 现象 | 排查 |
|---|---|
| 偶发 `Connection reset by peer` | MaxStartups/sshd 并发限制；降 `forks`；调 sshd `MaxStartups 100:30:200` |
| 第一次很慢，之后快 | 正常（DNS 反解）→ sshd 配 `UseDNS no` |
| `mux_client_hello_exchange: read from master failed` | ControlPersist socket 坏了 → 清 `~/.ansible/cp/` |
| 大量主机时控制节点 CPU 100% | `forks` 过高；降并发或用 EE + 多控制节点 |
| 传输大文件慢 | `transfer_method = sftp` 通常比 scp 快；或用 `synchronize`（rsync 增量） |
| `Bad owner or permissions on ~/.ssh/config` | `chmod 600 ~/.ssh/config` |

---

## 3. 特权提升（Become）

### 3.1 全部 become_method

| method | 平台 | 说明 |
|---|---|---|
| `sudo` | Linux/macOS | **默认**，最常用 |
| `su` | Unix | `su -` |
| `pbrun` | PowerBroker | 企业环境 |
| `pfexec` | Solaris | |
| `doas` | OpenBSD/FreeBSD | |
| `ksu` | Kerberos | |
| `dzdo` | Centrify DirectAuthorize | |
| `machinectl` | systemd-nspawn | |
| `pmrun` | Privilege Manager | |
| `runas` | Windows | WinRM 下的提权 |
| `sesbecome` | BeyondTrust | |
| `enable` | 网络设备 | 进 enable 模式（配合 network_cli） |

### 3.2 配置与用法

```ini
# ansible.cfg
[privilege_escalation]
become = False                 # 全局默认
become_method = sudo
become_user = root
become_ask_pass = False
become_flags = -H -S -n        # -H 设 HOME，-S 从 stdin 读密码，-n 非交互
become_exe = /usr/bin/sudo
# become_allow_same_user = False   # 已是目标用户时是否仍执行 become
# become_plugin = 
```

```yaml
# play 级
- hosts: web
  become: true
  become_user: root

# task 级（推荐：最小权限）
  tasks:
    - name: 需要 root
      ansible.builtin.systemd: {name: nginx, state: restarted}
      become: true
    - name: 不需要提权
      ansible.builtin.stat: {path: /tmp/x}

# block 级
  - block:
      - ...
    become: true
    become_user: postgres

# 切换到特定用户
    - name: 以 postgres 身份执行
      community.postgresql.postgresql_db: {name: app}
      become: true
      become_user: postgres
      become_method: sudo
      become_flags: "-i -H"        # postgres 需要登录 shell 环境
```

```bash
# 命令行
ansible-playbook site.yml -b                        # --become
ansible-playbook site.yml -b -K                     # --ask-become-pass
ansible-playbook site.yml --become-user postgres -b
ansible all -m command -a whoami -b --become-method su -k -K
```

### 3.3 sudoers 配置（生产标准）

```bash
# /etc/sudoers.d/90-ansible  （chmod 440，用 visudo -c 校验）

# ① 最省事：完全免密（内网/测试环境）
devops ALL=(ALL) NOPASSWD: ALL

# ② 最小权限：只放开需要的命令（生产推荐）
Cmnd_Alias ANSIBLE_CMDS = /usr/bin/systemctl, /usr/bin/dnf, /usr/bin/yum, \
                          /usr/sbin/firewall-cmd, /usr/sbin/useradd, /usr/sbin/usermod, \
                          /bin/mount, /bin/umount, /usr/sbin/semanage, /sbin/restorecon

devops ALL=(ALL) NOPASSWD: ANSIBLE_CMDS

# ③ 必须关闭 requiretty（用 pipelining 时）
Defaults:devops !requiretty

# ④ 可选：日志审计
Defaults:devops log_output, logfile="/var/log/sudo-ansible.log"

# ⑤ 可选：允许切换到特定用户
devops ALL=(postgres) NOPASSWD: ALL
```
**校验**：`visudo -cf /etc/sudoers.d/90-ansible`

### 3.4 become 的坑

| 坑 | 说明 |
|---|---|
| `sudo: a password is required` | `-K` 或 `ansible_become_password`（**存 vault**）或配 NOPASSWD |
| `Timeout (12s) waiting for privilege escalation prompt` | **2.19+ 报 UNREACHABLE 而非 failed** → 用 `ignore_unreachable` |
| `sudo: sorry, you must have a tty to run sudo` | `requiretty` + pipelining → `Defaults:user !requiretty` |
| become 后 `$HOME` 不对 | `become_flags` 里的 `-H` 会设 HOME；某些工具（如 `~/.kube/config`）依赖 HOME |
| become 到非 root 用户后环境变量丢失 | 用 `become_flags: "-i"`（登录 shell）或显式 `environment:` |
| `become: true` + `delegate_to` | **delegate 目标主机上做 become**，用 delegate 主机的用户/密码配置 |
| become 密码写在明文清单 | 必须 vault：`ansible_become_password: "{{ vault_become_pw }}"` |
| `-K` 每次都要输 | `become_ask_pass = True` in cfg，或用 NOPASSWD |
| become 与 SELinux | 某些操作需要 `become_flags` 保留上下文 |
| 嵌套 become（root → postgres） | 需要 sudoers 允许 `devops ALL=(postgres)` |

---

## 4. Windows 管理

### 4.1 前置条件

```powershell
# 被控端（Windows）：启用 WinRM
# 官方脚本（PowerShell）
wget https://raw.githubusercontent.com/ansible/ansible/devel/examples/scripts/ConfigureRemotingForAnsible.ps1
powershell -ExecutionPolicy Bypass -File ConfigureRemotingForAnsible.ps1
# 或手工
winrm quickconfig -q
winrm set winrm/config/service '@{AllowUnencrypted="false"}'
winrm set winrm/config/service/auth '@{Negotiate="true"}'
winrm set winrm/config/listener?Address=*+Transport=HTTPS '@{Hostname="node1";CertificateThumbprint="XXX"}'
netsh advfirewall firewall add rule name="WinRM HTTPS" dir=in action=allow protocol=TCP localport=5986
```

**控制节点需要 pywinrm**：
```bash
pip install "pywinrm>=0.4.3"
# Kerberos 认证额外需要
pip install pywinrm[kerberos]      # pykerberos / gssapi
pip install pywinrm[credssp]       # requests-credssp
pip install pywinrm[ntlm]
```

### 4.2 Inventory 配置

```yaml
windows:
  hosts:
    win1:
      ansible_host: 10.0.2.11
      ansible_user: Administrator
      ansible_password: "{{ vault_win_password }}"
      ansible_connection: winrm            # 或 psrp
      ansible_port: 5986                   # 5985=HTTP, 5986=HTTPS
      ansible_winrm_transport: ntlm        # ntlm/kerberos/basic/credssp/certificate/ssl
      ansible_winrm_server_cert_validation: ignore    # ignore/validate
      ansible_winrm_scheme: https
      ansible_winrm_path: /wsman
      ansible_winrm_read_timeout_sec: 120
      ansible_winrm_operation_timeout_sec: 60
      ansible_winrm_message_encryption: auto
      ansible_winrm_ca_pem: /path/ca.crt
      ansible_winrm_kerberos_delegation: false
      # psrp 专用
      ansible_psrp_transport: ntlm
      ansible_psrp_cert_validation: ignore
```

**transport 选择**：
| transport | 场景 | 安全性 |
|---|---|---|
| `ntlm` | 工作组/无域，最省事 | 中（配 HTTPS） |
| `kerberos` | 域环境，**推荐** | 高 |
| `credssp` | 需要二次跳（CredSSP） | 中（有风险） |
| `basic` | 仅测试 | **低，必须 HTTPS** |
| `certificate` | 客户端证书 | 高 |
| `ssl`/`negotiate` | 自动协商 | |

### 4.3 常用 Windows 模块（`ansible.windows.*`）

| 模块 | 用途 |
|---|---|
| `win_ping` | 探活（**不是** icmp） |
| `win_shell` / `win_command` | 执行命令（PowerShell/CMD） |
| `win_copy` / `win_template` / `win_file` / `win_lineinfile` / `win_replace`? | 文件 |
| `win_stat` / `win_find` / `win_slurp` / `win_get_url` | 文件信息/下载 |
| `win_service` | 服务（`state`/`start_mode`/`dependencies`） |
| `win_feature` | Windows 角色/功能（`include_sub_features`/`include_management_tools`） |
| `win_package` | 安装包（msi/exe/msix） |
| `win_reboot` | 重启并等待 |
| `win_updates` | Windows Update |
| `win_user` / `win_group` / `win_group_membership` | 用户组 |
| `win_reg` / `win_regedit` / `win_registry`? | 注册表 |
| `win_dns_client` / `win_hostname` / `win_domain` / `win_domain_controller` | 网络/域 |
| `win_firewall` / `win_firewall_rule` | 防火墙 |
| `win_scheduled_task` | 计划任务 |
| `win_disk_image` / `win_partition` / `win_format` / `win_drive_letter` | 磁盘 |
| `win_share` / `win_smb_mapping`? | 共享 |
| `win_powershell` | **直接跑 PowerShell 脚本（推荐，比 win_shell 结构化）** |
| `win_wait_for` / `win_wait_for_process` | 等待 |
| `win_defrag` / `win_pagefile` / `win_power_plan` / `win_timezone` | 系统 |
| `win_certificate_store` / `win_crypto`? | 证书 |
| `win_shortcut` / `win_owner`? / `win_acl` / `win_acl_inheritance` | 权限 |
| `win_unzip` / `win_tempfile` / `win_path` / `win_environment` | 其他 |
| `setup`（`ansible.builtin.setup`） | facts **可用**（`ansible_os_name`、`ansible_windows_domain`...） |
| `community.windows.*` | 更多（`win_disk_facts`、`win_hotfix`、`win_robocopy`、`win_iis_*`、`win_sql_*`、`win_chocolatey`...） |

### 4.4 Windows 关键差异与坑

| 差异 | 说明 |
|---|---|
| **不需要 Python** | 模块是 PowerShell 写的 |
| **不支持 async** | `async`/`poll` 无效 → 用 `win_shell` + `Start-Job`？受限 |
| **路径分隔符** | 用 `\` 或 `/` 都行，但 YAML 里 `\` 要转义或用单引号 |
| **大小写** | 路径不敏感，但 Ansible 参数敏感 |
| **换行符** | template 需 `newline_sequence: "\r\n"` |
| **幂等性** | 多数 win_* 模块幂等；`win_shell`/`win_command` 不幂等 |
| **facts 键名不同** | `ansible_os_name`、`ansible_os_family = 'Windows'`、`ansible_distribution` 不存在 |
| **become → runas** | `become: true` + `become_method: runas` + `become_user`；需要密码 |
| **长路径** | 需注册表开启 LongPathsEnabled |
| **执行策略** | Ansible 自己绕过，但手工跑脚本要注意 |
| **`win_reboot` vs `reboot`** | Windows 用 `ansible.windows.win_reboot` |
| **PSRP 推荐** | core 2.14+ 推荐 `psrp` 而非 `winrm`（更快、更稳） |
| **PowerShell 版本** | 5.1 最低；core 2.21+ 支持 PS7 LTS |
| **2.20 变更** | PowerShell 模块工具**不再从路径中剥离引号** → 检查 playbook 里手工加引号的路径 |

### 4.5 `win_powershell` 推荐写法

```yaml
- name: 用结构化 PowerShell 模块
  ansible.windows.win_powershell:
    script: |
      [CmdletBinding()]
      param()
      $svc = Get-Service -Name MyService -ErrorAction SilentlyContinue
      if ($svc.Status -ne 'Running') {
          Start-Service -Name MyService
          $Ansible.Changed = $true
      } else {
          $Ansible.Changed = $false
      }
      $Ansible.Facts.service_status = $svc.Status
    creates: C:\ProgramData\myservice_initialized
    parameters:
      Version: 2
  register: ps_result
- debug: {var: ps_result.output}
```

---

## 5. 网络设备管理

### 5.1 三种连接方式

| 连接 | 协议 | 典型设备 | 模块后缀 |
|---|---|---|---|
| `network_cli` | SSH + CLI | Cisco IOS/IOS-XE、Arista EOS、Junos（CLI）、华为 VRP | `*_command`、`*_config` |
| `netconf` | NETCONF over SSH | Junos、Cisco IOS-XR、部分华为 | `*_netconf`、`netconf_config` |
| `httpapi` | REST API | Cisco NX-OS(NX-API)、Arista(eAPI)、FortiOS | `*_httpapi` |

### 5.2 Inventory 配置

```yaml
all:
  vars:
    ansible_user: netadmin
    ansible_password: "{{ vault_net_password }}"
    ansible_become: true
    ansible_become_method: enable
    ansible_become_password: "{{ vault_enable_password }}"
  children:
    ios:
      vars:
        ansible_connection: ansible.netcommon.network_cli
        ansible_network_os: cisco.ios.ios
        ansible_port: 22
      hosts:
        sw1: {ansible_host: 10.0.0.1}
        sw2: {ansible_host: 10.0.0.2}
    eos:
      vars:
        ansible_connection: ansible.netcommon.network_cli
        ansible_network_os: arista.eos.eos
      hosts: {spine1: {ansible_host: 10.0.0.3}}
    junos:
      vars:
        ansible_connection: ansible.netcommon.netconf
        ansible_network_os: junipernetworks.junos.junos
      hosts: {mx1: {ansible_host: 10.0.0.4}}
    nxos:
      vars:
        ansible_connection: ansible.netcommon.httpapi
        ansible_network_os: cisco.nxos.nxos
        ansible_httpapi_use_ssl: true
        ansible_httpapi_validate_certs: false
        ansible_httpapi_port: 443
      hosts: {n9k1: {ansible_host: 10.0.0.5}}
    huawei:
      vars:
        ansible_connection: ansible.netcommon.network_cli
        ansible_network_os: community.network.ce      # CloudEngine
      hosts: {hw1: {ansible_host: 10.0.0.6}}
```

### 5.3 持久连接（Persistent Connection）

网络设备连接慢（CLI 交互、banner），所以 Ansible 用**本地常驻进程** `ansible-connection` 保持会话：

```ini
[persistent_connection]
connect_timeout = 120          # 建立连接超时（秒）
command_timeout = 30           # 单条命令超时（秒）
control_path_dir = ~/.ansible/pc     # socket 目录
log_messages = False           # ⚠️ True 会记录 CLI 交互，含敏感信息，且 2.22 的 secret masking 不覆盖它
buffer_read_timeout = 10
```

```bash
ls -l ~/.ansible/pc/           # 持久连接 socket
rm -rf ~/.ansible/pc/*         # 清掉（连接卡死时救急）
ps aux | grep ansible-connection
```

**排障**：
```bash
# 打开持久连接日志
ANSIBLE_PERSISTENT_LOG_MESSAGES=True ansible-playbook net.yml -vvvv
# ⚠️ 2.22：这些日志【不受 secret masking 保护】，可能明文记录密码
```

### 5.4 平台无关 vs 平台相关模块

```yaml
# ① 平台无关（ansible.netcommon，配合 ansible_network_os 自动适配）
- name: 执行 CLI 命令
  ansible.netcommon.cli_command:
    command: show version
  register: ver

- name: 下发配置（幂等）
  ansible.netcommon.cli_config:
    config: |
      interface GigabitEthernet0/1
       description uplink
       switchport mode trunk
    backup: true
    diff_match: line
    diff_ignore_lines: ['!.*']
  register: cfg

- name: 备份配置
  ansible.netcommon.cli_config:
    backup: true
    backup_options:
      dir_path: ./backups/
      filename: "{{ inventory_hostname }}.cfg"

- name: NETCONF 配置
  ansible.netcommon.netconf_config:
    content: "{{ lookup('template', 'netconf.xml.j2') }}"
    format: xml
    lock: always
    default_operation: merge
    save: true
    backup: true
    confirm: 0
    validate: true

- name: RESTCONF
  ansible.netcommon.restconf_get:
    path: /data/network-instances
    output: json

# ② 平台相关（更强大，有专属参数）
- cisco.ios.ios_command: {commands: [show version, show ip int brief]}
- cisco.ios.ios_config: {src: ios_base.cfg, save_when: changed, backup: true}
- cisco.ios.ios_facts: {gather_subset: hardware}
- cisco.ios.ios_system / ios_interface / ios_l2_interface / ios_vlan / ios_acls / ios_bgp / ios_ospf / ios_ntp / ios_snmp_server / ios_user / ios_static_route / ios_vrf / ios_logging_global
- arista.eos.eos_config / eos_command / eos_facts / eos_l3_interfaces / eos_bgp / eos_vlans
- junipernetworks.junos.junos_config / junos_command / junos_facts / junos_netconf
- cisco.nxos.nxos_config / nxos_command / nxos_facts / nxos_interfaces / nxos_bgp
- community.network.ce_config / ce_command（华为 CE）
```

### 5.5 网络场景的坑

| 坑 | 说明 |
|---|---|
| **不支持 facts 完整收集** | `setup` 不可用；用 `<platform>_facts` 模块 |
| **check mode 支持有限** | `*_config` 支持 diff，`*_command` 不支持 |
| **不能 become 到 root** | 用 `become_method: enable` 进特权模式 |
| **无 Python** | 模块在控制节点执行（`network_cli` 是**控制端驱动**的） |
| **超时短** | 大配置下发要调 `command_timeout` |
| **banner/交互提示** | 登录 banner 会干扰解析；配 `terminal_initial_prompt` |
| **配置备份必须做** | `backup: true` + `backup_options` |
| **`save_when`** | `always`/`never`/`changed`/`modified`；不保存重启丢失 |
| **持久连接卡死** | `meta: reset_connection` 或删 `~/.ansible/pc/` |
| **`log_messages` 泄漏密码** | 2.22 的 masking 不覆盖 → 生产别开 |
| **串行操作** | 交换机配置有依赖时用 `serial: 1` + `order: inventory` |

---

## 6. 性能优化（**分层优化清单**）

### 6.1 连接层（收益最大）

```ini
[defaults]
forks = 50                    # ① 默认 5！50-100 常见，受控制节点 CPU/内存/带宽限制
transport = ssh

[ssh_connection]
pipelining = True             # ② 减少一次 SSH 往返 + 磁盘写入
ssh_args = -o ControlMaster=auto -o ControlPersist=3600s -o ServerAliveInterval=30
control_path_dir = ~/.ansible/cp
transfer_method = smart
retries = 3
```

**`forks` 怎么调**：
- 每个 fork 是一个 worker 进程，约 30-60MB 内存
- 100 台机器 / `forks=50` → 2 轮
- 受限于：控制节点 CPU 核数、内存、到目标的网络带宽、**目标端 sshd 的 MaxStartups**
- 大规模（>500 台）建议**分组 + 多控制节点**，或用 AAP 的 execution node 横向扩展

### 6.2 Facts 层

```yaml
# ① 不需要 facts 就别收集（省 1-5 秒/主机）
- hosts: all
  gather_facts: false

# ② 只收集需要的子集
  gather_subset: ['!all', 'min', 'network']

# ③ 用缓存（必须 gathering = smart）
```
```ini
[defaults]
gathering = smart
fact_caching = jsonfile
fact_caching_connection = /tmp/ansible_fact_cache
fact_caching_timeout = 3600
```

### 6.3 执行层

```yaml
# ① free 策略（无依赖任务大幅提速）
- hosts: all
  strategy: free

# ② 限制单任务并发（防止打爆下游）
  tasks:
    - uri: {...}
      throttle: 5

# ③ 异步执行慢任务
    - command: /opt/slow.sh
      async: 3600
      poll: 0

# ④ run_once + delegate 避免重复收集
    - setup: {}
      run_once: true
      delegate_to: "{{ groups['all'][0] }}"
```
```ini
[defaults]
internal_poll_interval = 0.001     # async 轮询间隔（默认 0.001，调大省 CPU）
```

### 6.4 代码层（**最容易被忽视，收益最大**）

| ❌ 慢 | ✅ 快 |
|---|---|
| 100 个 `command: test -f x` | 1 个 `find`/`stat` + 循环，或 `file: state=touch` 批量 |
| 循环 1000 次 `copy` | 1 次 `synchronize`（rsync）或 `unarchive` |
| 每个任务都 `become: true` | play 级设一次，或只在需要的任务设 |
| 每个 play 都 `gather_facts: true` | 第一个 play 收集，后续 `gather_facts: false` |
| 深层嵌套变量 + 大量 `hostvars` 交叉引用 | 提前 `set_fact` 一次（2.19+ lazy templating 已改善很多） |
| `shell: for i in $(seq 100); do ...; done` | 用 `loop` 让 Ansible 并行？不 —— **循环是串行的**，用 async 或拆到多主机 |
| `with_items` + 复杂 filter 每次重算 | 先 `set_fact` 算好再循环 |
| `serial: 1` 全量滚动 | `serial: ["1","20%","50%"]` 金丝雀后放开 |
| `ansible-lint` 在每次运行前跑 | 放 CI，不放执行路径 |

**循环是串行的**：Ansible 的 `loop` 在同一主机上**顺序执行**，不并行。需要并行用：
- `async: N` + `poll: 0`（后台并发）
- `throttle` 反向控制（限速）
- 拆成多主机（`forks` 才并行）
- `strategy: free`（不同主机间并行，同主机内仍串行）

### 6.5 输出层

```ini
[defaults]
display_skipped_hosts = False      # 不打印 SKIPPED（大量条件任务时输出量减半）
display_ok_hosts = False           # 激进：不打印成功任务
stdout_callback = ansible.builtin.default
callbacks_enabled = profile_tasks  # 看哪个任务最慢
# 注意：callback 插件本身有开销，profile_tasks 会增加内存
```

### 6.6 Mitogen（第三方加速器）

```ini
# 原理：用单条持久 SSH 连接 + Python 解释器复用，替代每任务一次连接
strategy_plugins = ~/mitogen/ansible_mitogen/plugins/strategy
strategy = mitogen_linear
```
**⚠️ 现实情况（2026）**：
- Mitogen for Ansible 是社区项目，**对新 ansible-core 版本的支持经常滞后**
- 2.19 的模板引擎重写后需要确认 mitogen 版本兼容性
- 生产使用前**必须在测试环境验证**，出问题会很难排（引擎被替换）
- 收益：小任务多的场景可提速 2-10 倍；大文件传输场景收益小
- **替代方案**：优先把 `pipelining`/`ControlPersist`/`forks`/fact 缓存调好，通常已够

### 6.7 性能测量方法

```bash
# ① 找出最慢的任务
# ansible.cfg: callbacks_enabled = profile_tasks
ansible-playbook site.yml
# TASK [copy config]  ------ 45.23s

# ② 总耗时
callbacks_enabled = timer
# Playbook run took 0 days, 0 hours, 3 minutes, 21 seconds

# ③ 分段计时
time ansible-playbook site.yml -l node1

# ④ 隔离变量：关掉 facts 看差多少
time ansible-playbook site.yml --tags xxx -e ansible_gathering=false

# ⑤ 看是不是连接慢
ansible all -m ping -vvvv 2>&1 | grep -E 'ESTABLISH|EXEC' | head

# ⑥ CPU/内存瓶颈
top -p $(pgrep -d, -f ansible-playbook)
```

**基准参考**（100 台机器，千兆内网）：
| 操作 | 优化前 | 优化后 |
|---|---|---|
| `ping` 全量 | ~15s（forks=5） | ~2s（forks=50 + ControlPersist） |
| `setup` 全量 | ~60s | ~5s（fact cache 命中） |
| 10 任务 playbook | ~8min | ~1.5min |

---

## 7. 调试体系

### 7.1 调试工具全景

| 工具 | 用途 | 命令 |
|---|---|---|
| **verbosity** | 看内部细节 | `-v` ~ `-vvvv` |
| **`--syntax-check`** | YAML/结构语法 | `ansible-playbook x.yml --syntax-check` |
| **`--check --diff`** | 预演 + 差异 | `ansible-playbook x.yml -CD -v` |
| **`--list-*`** | 看会跑什么 | `--list-hosts/--list-tasks/--list-tags` |
| **`--start-at-task`** | 从中间开始 | `--start-at-task="任务名"` |
| **`--step`** | 每步确认 | `ansible-playbook x.yml --step` |
| **`ansible-doc`** | 离线文档 | `ansible-doc -s <module>` |
| **`ansible-config`** | 配置真相 | `dump --only-changed` / `view` / `list` |
| **`ansible-inventory`** | 清单真相 | `--graph --vars` / `--host X` / `--list` |
| **`debug` 模块** | 打变量 | 三种用法见下 |
| **`assert` 模块** | 断言 | |
| **debugger** | 交互式调试 | `debugger: on_failed` |
| **callback** | 输出/计时/日志 | `profile_tasks`/`timer`/`junit`/`log_plays` |
| **`log_path`** | 落盘日志 | |
| **`ansible-lint`** | 静态检查 | |
| **`ANSIBLE_DISPLAY_TRACEBACK`** | 显示 Python traceback | `=error,warning,deprecated` |
| **`ANSIBLE_DEBUG=1`** | 引擎级调试（海量输出） | |

### 7.2 `debug` 模块三种用法

```yaml
# ① var：打印变量（不加 {{ }}）
- debug: {var: result}
- debug: {var: ansible_facts['mounts']}
- debug: {var: hostvars[inventory_hostname]}
- debug: {var: groups}
- debug: {var: omit}

# ② msg：字符串（加 {{ }}）
- debug: {msg: "主机 {{ inventory_hostname }}，系统 {{ ansible_facts['distribution'] }}"}

# ③ msg_template：结构化
- debug:
    msg_template: "主机 {{ inventory_hostname }} 有 {{ disks | length }} 块盘"

# ④ verbosity 控制
- debug: {var: big_data, verbosity: 2}     # 只有 -vv 才显示

# ⑤ 循环调试
- debug: {msg: "{{ item }}"}
  loop: "{{ results.results }}"
  loop_control: {label: "{{ item.item }}"}
```

### 7.3 交互式 debugger（2.5+，排障神器）

```yaml
- name: 这个任务会失败
  ansible.builtin.command: /opt/nonexistent.sh
  debugger: on_failed          # always/never/on_failed/on_unreachable/on_skipped
```
```ini
[defaults]
enable_task_debugger = True    # 全局开启
```
```bash
ansible-playbook site.yml --debugger   # 命令行开启
```
**debugger 命令**：
| 命令 | 作用 |
|---|---|
| `p <expr>` / `pp <expr>` | 打印表达式（pp 美化） |
| `p task.args` | 打印任务参数 |
| `p result` | 打印结果 |
| `task.args['x'] = 'y'` | **修改参数** |
| `task_vars['x'] = 'y'` | **修改变量** |
| `update_task` | 应用修改 |
| `redo` | **重跑该任务** |
| `continue` | 继续执行 |
| `quit` | 退出 |

**典型用法**：
```text
TASK [部署] ***
fatal: [node1]: FAILED! => {"msg": "..."}
[node1] TASK: 部署 (debug)> p task.args
{'src': 'app.conf.j2', 'dest': '/etc/app/app.conf'}
[debug]> task_vars['app_port'] = 8080
[debug]> update_task
[debug]> redo
```

### 7.4 Callback 插件

```ini
[defaults]
stdout_callback = ansible.builtin.default     # 或 yaml / minimal / json / skippy / actionable
callbacks_enabled = profile_tasks, timer, log_plays, junit
```

| Callback | 作用 |
|---|---|
| `ansible.builtin.default` | 默认输出 |
| `ansible.builtin.yaml` | 输出 YAML 格式（可读性最好） |
| `ansible.builtin.json` | 机器可读（配合 jq） |
| `ansible.builtin.minimal` | 极简（脚本里用） |
| `ansible.builtin.skippy` | 不显示 skipped |
| `ansible.builtin.actionable` | 只显示有动作的 |
| `ansible.posix.profile_tasks` | **每任务耗时** ⭐ |
| `ansible.posix.profile_roles` | 每角色耗时 |
| `ansible.posix.timer` | 总耗时 |
| `ansible.posix.log_plays` | 结果写 `/var/log/ansible/hosts/<host>` |
| `community.general.junit`? → `ansible.builtin.junit` | JUnit XML（CI 集成） |
| `community.general.say`? | 语音播报（玩） |
| `awx.awx.awx_display` / `awx.awx.job_info` | AWX/AAP 集成 |
| `community.general.counter_enabled` | 计数 |
| `community.general.logdna`? | 日志服务 |

```bash
# JSON 输出 + jq 分析
ANSIBLE_STDOUT_CALLBACK=json ansible-playbook site.yml > result.json
jq '.plays[].tasks[].hosts | to_entries[] | select(.value.failed==true)' result.json

# 每任务耗时排序
ANSIBLE_CALLBACKS_ENABLED=profile_tasks ansible-playbook site.yml 2>&1 | \
  awk '/-----.*s$/ {print $NF, $0}' | sort -rn | head -20
```

### 7.5 日志与追踪

```ini
[defaults]
log_path = /var/log/ansible.log
# log_filter = password, token, secret       # 正则，匹配的键值在日志里被替换
```
```bash
export ANSIBLE_DISPLAY_TRACEBACK=error,warning,deprecated   # 2.19+
export ANSIBLE_DEBUG=1                                       # 海量引擎调试信息
ansible-playbook site.yml -vvvv 2>&1 | tee run.log

# 从日志提取关键信息
grep -E 'TASK \[|fatal:|ok:|changed:|skipping:' run.log
grep -A20 'fatal:' run.log
grep 'MODULE FAILURE' -A30 run.log
```

### 7.6 CI/CD 集成

```yaml
# .gitlab-ci.yml
stages: [lint, check, deploy]

variables:
  ANSIBLE_FORCE_COLOR: "true"
  ANSIBLE_CONFIG: $CI_PROJECT_DIR/ansible.cfg

lint:
  stage: lint
  image: python:3.13-slim
  before_script:
    - pip install -q ansible-core ansible-lint
    - ansible-galaxy collection install -r requirements.yml -p ./collections
  script:
    - ansible-lint -v
    - ansible-playbook playbooks/site.yml --syntax-check

check:
  stage: check
  script:
    - ansible-playbook playbooks/site.yml --check --diff -v
  allow_failure: true        # check 模式某些模块不支持，允许失败

deploy:
  stage: deploy
  when: manual
  environment: production
  script:
    - echo "$VAULT_PASSWORD" > /tmp/.vault_pass && chmod 600 /tmp/.vault_pass
    - ansible-playbook playbooks/site.yml --vault-password-file /tmp/.vault_pass -l "$DEPLOY_LIMIT"
  after_script:
    - rm -f /tmp/.vault_pass
```

```yaml
# GitHub Actions
- uses: actions/checkout@v4
- uses: ansible/ansible-lint@v24
- name: Run playbook
  run: |
    echo "${{ secrets.VAULT_PASS }}" > .vault_pass
    ansible-playbook site.yml --vault-password-file .vault_pass --check
```

**CI 里的最佳实践**：
1. **lint + syntax-check 必跑**（快，秒级）
2. **`--check --diff` 在 PR 阶段跑**（暴露意外变更）
3. **部署阶段 manual trigger**（生产）
4. **vault 密码用 CI secret**，写到临时文件后删除，或用 `ANSIBLE_VAULT_PASSWORD_FILE` + process substitution
5. **幂等性回归**：定时跑两次，第二次必须零 changed
6. **junit callback** 输出报告，接入 CI 可视化
