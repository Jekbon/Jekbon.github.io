---
title: "Ansible（11）：自测题库 —— 84 道考题与详解"
date: 2026-11-27T10:00:00+08:00
draft: false
description: "单选、多选、判断、输出分析、改错、EX294 实操、面试问答七种题型共 84 题，每题带答案、易错点解析与对应分册索引；另附可自动判分的在线答题页。"
tags: ["Ansible", "EX294", "题库"]
series: "Ansible 知识体系"
---

> **本系列（Ansible 知识体系）**：[00 版本基线与知识地图](/posts/ansible-00-version-baseline/) · [01 架构、安装与配置](/posts/ansible-01-arch-install-config/) · [02 清单 Inventory](/posts/ansible-02-inventory/) · [03 Ad-Hoc 与高频模块速查](/posts/ansible-03-adhoc-modules/) · [04 Playbook 语法与关键字](/posts/ansible-04-playbook/) · [05 变量、Facts 与模板引擎](/posts/ansible-05-vars-facts-templating/) · [06 流程控制与错误处理](/posts/ansible-06-control-flow/) · [07 Roles、Collections 与 Vault](/posts/ansible-07-roles-collections-vault/) · [08 连接、提权、Windows 与性能调试](/posts/ansible-08-connection-become-debug/) · [09 版本演进、考点与易错点](/posts/ansible-09-versions-pitfalls/) · [10 自定义模块与插件开发](/posts/ansible-10-module-plugin-dev/) · [11 自测题库](/posts/ansible-11-exam-question-bank/)

<style>
/* 答案折叠卡：沿用主题的语义变量，明暗自适应 */
.prose details.ans{
  border:1px solid var(--border);
  border-left:3px solid var(--color-accent);
  border-radius:var(--radius-md);
  background:var(--bg-soft);
  padding:.15rem .95rem .35rem;
  margin:.55rem 0 1.5rem;
}
.prose details.ans>summary{
  cursor:pointer;list-style:none;
  font-family:var(--font-mono);font-size:.8rem;letter-spacing:.02em;
  color:var(--fg-muted);padding:.5rem 0;user-select:none;
}
.prose details.ans>summary::-webkit-details-marker{display:none}
.prose details.ans>summary::before{content:"▸ ";color:var(--color-accent)}
.prose details.ans[open]>summary::before{content:"▾ "}
.prose details.ans[open]>summary{border-bottom:1px dashed var(--border);margin-bottom:.4rem}
.prose details.ans p:first-of-type{margin-top:.2rem}
.prose details.ans .ref{
  font-size:.82rem;color:var(--fg-subtle);
  border-top:1px dashed var(--border);padding-top:.4rem;margin-top:.6rem;
}
.prose .qmeta{
  font-family:var(--font-mono);font-size:.72rem;font-weight:400;
  color:var(--fg-subtle);border:1px solid var(--border);
  border-radius:var(--radius-pill);padding:0 .45rem;margin-left:.4rem;
  white-space:nowrap;vertical-align:middle;
}
.prose table.score th,.prose table.score td{text-align:left}
.prose .wrong{color:var(--color-danger);font-weight:600}
.prose .right{color:var(--color-success);font-weight:600}
</style>

> **版本基线：2026-11-27**（对应 ansible-core 2.22 / Ansible 社区包 14.x）。题目里所有「版本敏感」结论都以这个基线为准。
> **这套题的来源**：全部考点取自本系列 [00–10 十一个分册](/posts/ansible-00-version-baseline/)，没有一道题是凭空造的。每题解析末尾都标了出处，答错直接跳回去补。
> **定位**：不是 EX294 真题（真题是纯实操、无选择题），而是**用来暴露知识盲区的自测卷**。客观题刷盲区，F 卷练手感。

---

## 0. 怎么用这套题

### 0.1 试卷结构

| 卷 | 题型 | 题数 | 每题分值 | 小计 | 考察重点 |
|---|---|---|---|---|---|
| **A** | 单选题（4 选 1） | 25 | 2 | 50 | 概念、版本、优先级、语义细节 |
| **B** | 多选题（漏选得 1 分，错选 0 分） | 12 | 3 | 36 | 知识面的完整性 |
| **C** | 判断题（错的要说出正确做法） | 15 | 2 | 30 | 破除「想当然」的错误直觉 |
| **D** | 输出分析题（看报错/RECAP 找原因） | 8 | 4 | 32 | 排障能力，最接近真实工作 |
| **E** | 改错题（YAML 里找 bug） | 8 | 5 | 40 | code review 能力 |
| **F** | EX294 实操题（写 playbook） | 6 | 10 | 60 | 动手能力，考试就是这个 |
| **G** | 面试问答 | 10 | 5 | 50 | 表达与体系化理解 |
| | | **84** | | **298** | |

### 0.2 自测规则（**别糊弄自己**）

```text
① A/B/C 卷：闭卷，不看文档，一次做完再统一对答案（40 分钟内）
② D/E 卷：允许查 ansible-doc，不允许翻本系列文档（模拟考场：有自带文档，没有笔记）
③ F 卷：必须有真实环境。起 3 个 Rocky9 容器即可：
     podman run -d --name node1 --privileged docker.io/library/rockylinux:9 /sbin/init
     ansible_connection: docker 免 SSH
④ F 卷评分铁律：连跑两次，第二次 changed 必须为 0；reboot 后配置必须还在
⑤ 做错的题，记下题号 → 按第 9 节的索引回对应分册重读那一小节
```

### 0.3 在线答题（自动判分）

A/B/C 三卷共 **52 道客观题**做成了可交互的答题页，支持按分册筛选、即时判分、最后出一张 Ansible 风格的 `PLAY RECAP` 成绩单：

**→ [打开在线自测卷](/ansible-exam.html)**（自包含单文件，新标签打开）

D/E/F/G 四卷必须动笔，网页代替不了，请直接在本文里做。

---

## 1. A 卷 · 单选题（25 题 × 2 分）

**A1.** <span class="qmeta">★☆☆</span> <span class="qmeta">版本</span>
在干净的 Linux 上执行 `pip install ansible`，装到的是什么？

- A. 只有引擎 `ansible-core`，模块需要另外装
- B. `ansible-core` 引擎 + 一批经过审核的社区 collections
- C. `ansible-core` + AAP/AWX 控制台
- D. 2.9 时代的单体大包，所有模块内建在一个 Python 包里

<details class="ans"><summary>查看答案解析</summary>

**答案：B**

2.10 起 Ansible 拆成「引擎 + collections」两部分。`pip install ansible` 装的是**社区包**（2026-11 为 **14.x**，内含 **core 2.21**），它 = `ansible-core` + 一堆固定版本的 collections（`community.general`、`ansible.posix`、各云厂商等）。只要引擎就装 `ansible-core`。

D 描述的是 2.9 及以前的形态；C 里的 AAP 是独立商业产品，AWX 是它的上游，都不随 pip 安装。

<p class="ref">出处：01 §2.1、09 §1</p>

</details>

**A2.** <span class="qmeta">★☆☆</span> <span class="qmeta">版本</span>
关于 ansible-core 的维护策略，正确的是？

- A. 只维护最新的一个版本
- B. 维护最新版 + 往前 2 个版本，**没有 LTS 版本线**
- C. 2.16 是 LTS，维护到 2029 年
- D. 每个偶数版本是 LTS

<details class="ans"><summary>查看答案解析</summary>

**答案：B**

Ansible **没有 LTS**。基线 2026-11：2.22（最新，关键修复到 2027-05、安全修复到 2027-11）、2.21、2.20 同时在维护；**2.19 已于 2026-11 EOL**，2.18 于 2026-05 EOL，2.17 早已 EOL。每 4 周一个 minor/patch。

这就是为什么本系列反复强调「抛开版本谈命令都是耍流氓」——你的笔记在 18 个月后可能整体失效。

<p class="ref">出处：00 §0</p>

</details>

**A3.** <span class="qmeta">★★☆</span> <span class="qmeta">版本</span>
被控端还有一批 CentOS 7（Python 2.7）老机器，最高能用到哪个版本线？

- A. ansible-core 2.22
- B. ansible-core 2.20
- C. ansible-core 2.16（Ansible 社区包 9）
- D. 任何版本都行，Ansible 自带 Python

<details class="ans"><summary>查看答案解析</summary>

**答案：C**

**core 2.16 / Ansible 9 是最后一个支持被控端 Python 2.7 的版本线**。往后的被控端要求：2.19 是 Python 3.8+，**2.20 起被控端不再支持 Python 3.8**（3.9+），2.22 的被控端要求 Python 3.9–3.15 / PowerShell 5.1–7。

D 是常见误解：Ansible **不打包解释器**，它把模块推到被控端用**被控端自己的 Python** 执行。所以 CentOS 7 只有两条路：留在 2.16，或者在被控端装 Python 3 并用 `ansible_python_interpreter` 指过去。

<p class="ref">出处：00 §0、09 §1</p>

</details>

**A4.** <span class="qmeta">★★☆</span> <span class="qmeta">版本</span>
一台 RHEL 8 跳板机（自带 Python 3.6，另装了 3.9）执行 `pip install ansible-core` 装最新版失败，最可能的原因是？

- A. core 2.20 起**控制节点**要求 Python 3.12+
- B. 控制节点必须是 RHEL 9
- C. pip 源没有该包
- D. 必须用 root 安装

<details class="ans"><summary>查看答案解析</summary>

**答案：A**

这是最现实的坑：**core 2.20 把控制节点的 Python 门槛提到 3.12+**，2.22 更是要求 **3.13–3.15**。RHEL8 的 3.6/3.9 直接装不上。

解法（按推荐度）：`dnf module install python3.12` 后用 `python3.12 -m pip install ansible-core`；或用 venv/pipx 隔离；或退回 core 2.18/2.19（注意 2.19 已 EOL）。装机前先 `python3 -V`。

注意区分：**控制节点**和**被控节点**的 Python 要求是两套不同的矩阵。

<p class="ref">出处：00 §0</p>

</details>

**A5.** <span class="qmeta">★☆☆</span> <span class="qmeta">配置</span>
`ansible.cfg` 的查找顺序是？

- A. `./ansible.cfg` → `~/.ansible.cfg` → `/etc/ansible/ansible.cfg` → `$ANSIBLE_CONFIG`
- B. `$ANSIBLE_CONFIG` → `./ansible.cfg` → `~/.ansible.cfg` → `/etc/ansible/ansible.cfg`，**先找到先用，不合并**
- C. 四个位置全部读取并合并，后读的覆盖先读的
- D. `/etc/ansible/ansible.cfg` 永远优先

<details class="ans"><summary>查看答案解析</summary>

**答案：B**

顺序是 `$ANSIBLE_CONFIG` → `./ansible.cfg`（**当前工作目录**）→ `~/.ansible.cfg` → `/etc/ansible/ansible.cfg`，**先找到先用，完全不合并**。

两个高频坑：
1. 第 2 级找的是**你敲命令时的 cwd**，不是 playbook 所在目录。从别的目录调用 `ansible-playbook /path/to/site.yml` 会静默用到 `~/.ansible.cfg`。
2. 排查配置来源只用一条命令：`ansible-config dump --only-changed`（每项都标了来自哪个文件），或 `ansible --version | head -2` 看 `config file =`。

<p class="ref">出处：01 §3.1</p>

</details>

**A6.** <span class="qmeta">★★★</span> <span class="qmeta">优先级</span>
play 里写了 `vars: {nginx_port: 80}`，被调用的 role 里 `roles/nginx/vars/main.yml` 写了 `nginx_port: 8080`。最终 `nginx_port` 是？

- A. 80，play vars 优先级更高
- B. 8080，role vars（第 15 级）高于 play vars（第 12 级）
- C. 报错，两处定义冲突
- D. 取决于 role 在 `roles:` 列表里的位置

<details class="ans"><summary>查看答案解析</summary>

**答案：B**

变量优先级 22 级里 **role vars 是第 15 级，play vars 是第 12 级**，role vars 赢。这是最反直觉的一条——大多数人以为「我在 play 里写的当然我说了算」。

想覆盖 role vars，只有两条路：

```yaml
roles:
  - role: nginx
    vars: {nginx_port: 8081}     # ✅ 第 20 级 role 参数
```

或者 `-e nginx_port=8081`（第 22 级 extra vars）。改 play vars **没用**。

所以 role 的正确写法是：**可调参数放 `defaults/main.yml`（第 2 级，谁都能覆盖），role 内部固定值放 `vars/main.yml`（第 15 级，故意不让随便改）**。

<p class="ref">出处：05 §2、§2.1</p>

</details>

**A7.** <span class="qmeta">★★☆</span> <span class="qmeta">优先级</span>
变量优先级 22 级中，「永远赢、无法被任何东西覆盖」的是？

- A. `set_fact` / `register`
- B. role 参数
- C. extra vars（`-e` / `--extra-vars`）
- D. `include_vars`

<details class="ans"><summary>查看答案解析</summary>

**答案：C**

第 22 级 extra vars 永远赢。**副作用**：一旦用 `-e` 传了某个变量，playbook 里针对它的 `| default(...)` 全部失效，role defaults 也压不住它。所以 extra vars 要慎用，别当常规传参手段。

排序参考（从高到低）：extra vars(22) > include/role 参数(21/20) > register/set_fact(19) > include_vars(18) > task vars(17) > block vars(16) > role vars(15) > vars_files(14) > vars_prompt(13) > play vars(12) > facts(11) > host_vars(10/9) > group_vars(7~3) > role defaults(2)。

<p class="ref">出处：05 §2</p>

</details>

**A8.** <span class="qmeta">★★★</span> <span class="qmeta">优先级</span>
`inventory/prod/group_vars/web.yml` 和 `playbooks/group_vars/web.yml` 都定义了 `http_port`，playbook 在 `playbooks/site.yml`、用 `-i inventory/prod/hosts.yml` 运行。生效的是？

- A. inventory 目录下的，因为清单是数据来源
- B. **playbook 目录下的**（第 7 级 > 第 6 级）
- C. 两个合并
- D. 随机，取决于加载顺序

<details class="ans"><summary>查看答案解析</summary>

**答案：B**

优先级表里：**playbook 目录下的 `group_vars/<组>`（#7）高于 inventory 目录下的 `group_vars/<组>`（#6）**；`group_vars/all` 同理（#5 > #4）。host_vars 也是 playbook 目录赢（#10 > #9）。

这是本系列标注的「最常踩的坑」之一：很多人把变量放在 inventory 目录，结果被 playbook 目录里一份陈年 `group_vars` 悄悄覆盖。

排查方法：`ansible-inventory --host node1 --yaml` 看最终值，`grep -rn http_port .` 看定义了几处。官方明确警告：**一个变量只在一处定义**（同层多处定义时加载顺序不稳定）。

<p class="ref">出处：05 §2.1、02 §4.2</p>

</details>

**A9.** <span class="qmeta">★★☆</span> <span class="qmeta">变量</span>
`myvar: ""`（空字符串）时，`{{ myvar | default('fallback') }}` 的结果是？

- A. `fallback`
- B. 空字符串
- C. `None`
- D. 报错

<details class="ans"><summary>查看答案解析</summary>

**答案：B**

`default()` **只处理 undefined，不处理空串/空列表/0**。要连「假值」一起兜底，必须加第二个参数：

```yaml
{{ myvar | default('fallback', true) }}    # ✅ 空串也走 fallback
```

同理 `{{ x | default([]) }}` 挡不住 `x: []` 之外的假值场景。这是模板里最容易写出「明明有 default 还是空」的原因。

<p class="ref">出处：09 §4.2 第 22 条</p>

</details>

**A10.** <span class="qmeta">★★☆</span> <span class="qmeta">facts</span>
配置了 `fact_caching = jsonfile`，但发现每次运行都重新收集 facts、缓存完全不生效。最可能的原因是？

- A. `fact_caching_timeout` 太小
- B. `gathering = implicit`（默认），**fact 缓存只在 `gathering = smart` 下生效**
- C. 缓存目录权限不对
- D. 需要装 redis

<details class="ans"><summary>查看答案解析</summary>

**答案：B**

`gathering` 的默认值是 `implicit`（每个 play 都收集、**不查缓存**）。要让缓存起作用必须显式：

```ini
[defaults]
gathering = smart
fact_caching = jsonfile
fact_caching_connection = /tmp/ansible_fact_cache
fact_caching_timeout = 3600
```

`smart` 的语义是「第一个 play 收集并写缓存，后续 play/运行在 timeout 内直接用缓存」。配套技巧：用 `meta: clear_facts` 主动清、或 `gather_subset: ['!all','min','network']` 只收需要的子集。

<p class="ref">出处：09 §4.2 第 17 条、08 §6.2</p>

</details>

**A11.** <span class="qmeta">★★★</span> <span class="qmeta">facts</span>
关于 `inject_facts_as_vars`，下列说法正确的是？

- A. 它控制是否收集 facts
- B. 它默认为 False，所以必须用 `ansible_facts['x']`
- C. 当前默认 True（`ansible_os_family` 这类顶层变量可用），但**2.24 起默认改为 False**，所以现在就该统一写 `ansible_facts['os_family']`
- D. 它已经被移除

<details class="ans"><summary>查看答案解析</summary>

**答案：C**

现在两种写法都能跑：`ansible_os_family`（注入的顶层变量）和 `ansible_facts['os_family']`（字典访问）。但**2.24 起 `inject_facts_as_vars` 默认变 False**，届时第一种写法直接 undefined。

新代码一律用 `ansible_facts['os_family']`，老 playbook 升级前批量替换。这也是为什么本系列所有示例都写字典形式。

<p class="ref">出处：05 §8.5、09 §4.2 第 18 条</p>

</details>

**A12.** <span class="qmeta">★★☆</span> <span class="qmeta">magic 变量</span>
要在 `web` 组的 playbook 里取 `db` 组第一台机器的 IP，正确写法是？

- A. `{{ groups['db'][0].ansible_host }}`
- B. `{{ hostvars[groups['db'][0]].ansible_host }}`
- C. `{{ ansible_host['db'][0] }}`
- D. `{{ vars.db[0].ansible_host }}`

<details class="ans"><summary>查看答案解析</summary>

**答案：B**

`groups['db']` 得到的是**主机名字符串列表**（如 `['db1','db2']`），字符串没有 `.ansible_host` 属性。必须用 `hostvars[<主机名>]` 把那台主机的变量字典取出来。

批量版本（生成 nginx upstream 的常用写法）：

```yaml
web_ips: "{{ groups['web'] | map('extract', hostvars, 'ansible_host') | list }}"
```

主机可能不存在时用安全写法：`hostvars.get('db1', {}).get('ansible_host', '127.0.0.1')`。

注意 `hostvars['x']` 取的是**别的主机**的变量值，但**作用域仍是当前主机**——`delegate_to`、`hostvars` 都不改变「我在为谁渲染模板」这件事。

<p class="ref">出处：02 §7.2</p>

</details>

**A13.** <span class="qmeta">★★☆</span> <span class="qmeta">handler</span>
关于 handler 的执行时机，正确的是？

- A. `notify` 之后立即执行
- B. 该 play 的**所有任务执行完之后**才统一执行，需要提前触发用 `meta: flush_handlers`
- C. 在整个 playbook 结束时执行
- D. 每个 task 结束后都执行一次

<details class="ans"><summary>查看答案解析</summary>

**答案：B**

handler 默认在 play 末尾 flush。这在「改完配置马上要健康检查」的场景里会踩坑：

```yaml
tasks:
  - template: {...}
    notify: restart nginx
  - meta: flush_handlers          # ← 强制立刻执行已 notify 的 handler
  - uri: {url: "http://localhost/health", status_code: 200}
```

补充：配 `serial` 滚动时，handler 是**每批结束时**都 flush，不是整个 play 结束。

<p class="ref">出处：04 §4.2、§4.3</p>

</details>

**A14.** <span class="qmeta">★★☆</span> <span class="qmeta">handler</span>
handler 被 notify 的条件是？

- A. 任务执行成功（`ok`）
- B. 任务返回 `changed=true`
- C. 只要写了 notify 就触发
- D. 任务返回 `changed=true` 或 `failed=true`

<details class="ans"><summary>查看答案解析</summary>

**答案：B**

**只有 `changed` 才触发**。`ok`（状态已符合预期）和 `skipped` 都不触发；`failed` 更不触发（任务失败默认整个 play 就中止了）。

这正是 handler 实现幂等的关键：第二次跑 `template` 内容没变 → `ok` → 不重启服务。同一个 handler 被多个任务 notify 也**只执行一次**（去重）。

反例：用 `command: systemctl restart nginx` 代替 handler，每次运行都重启，既慢又会造成服务抖动。

<p class="ref">出处：04 §4.2、03 §5</p>

</details>

**A15.** <span class="qmeta">★★★</span> <span class="qmeta">handler</span>
同一个 play 里定义了两次 `name: restart nginx` 的 handler（一个在 role 里，一个在 play 的 `handlers:` 里），notify 它时会发生什么？

- A. 两个都执行
- B. 报错，提示 handler 重名
- C. **只保留最后定义的那个，静默覆盖，不报警告**
- D. 执行第一个定义的

<details class="ans"><summary>查看答案解析</summary>

**答案：C**

同名 handler **后者覆盖前者，且完全静默**。play 里的 handler 会盖掉 role 里的同名 handler——你以为在重启 nginx，实际执行的是另一段逻辑。

同类静默陷阱还有一个：**`notify` 的名字拼错不会报错**，只是永远不触发。这两个是「配置改了服务没重启」类故障的头号原因。

防御手段：handler 名加 role 前缀（`nginx: restart`）；用 `listen` 做一对多；CI 里跑 `ansible-lint`（有对应规则）。

<p class="ref">出处：04 §4.2、09 §4.4 第 35/36 条</p>

</details>

**A16.** <span class="qmeta">★★☆</span> <span class="qmeta">handler</span>
play 里第 3 个任务 notify 了 handler，第 5 个任务失败导致 play 中止。该 handler 会执行吗？

- A. 会，已经 notify 了就一定执行
- B. 不会，**`force_handlers` 默认是 False**
- C. 会，但只在失败的那台主机上
- D. 取决于 `ignore_errors`

<details class="ans"><summary>查看答案解析</summary>

**答案：B**

`force_handlers` **默认 False**（2026-11 现行文档确认），play 失败时未执行的 handler 直接丢弃。想让「配置已经改了一半」的主机至少把服务重启到一致状态，需要显式开启：

```yaml
- hosts: web
  force_handlers: true       # 或 ansible.cfg 里 force_handlers = True，或 --force-handlers
```

典型场景：滚动更新中某台失败，前面已改配置的主机需要重启服务才不会处于「配置新、进程旧」的状态。

<p class="ref">出处：04 §4.2、06 §5.4</p>

</details>

**A17.** <span class="qmeta">★★★</span> <span class="qmeta">handler</span>
用 `ansible-playbook site.yml --tags config` 运行，改配置的任务正常执行且 `changed`，但标了 `tags: [service]` 的 restart handler 没执行。原因是？

- A. handler 不支持 tags
- B. **`--tags` 会过滤 handler**：当前运行只允许 `config`，handler 的 `service` 不在其中
- C. 需要加 `--force-handlers`
- D. handler 在 `--tags` 模式下从不执行

<details class="ans"><summary>查看答案解析</summary>

**答案：B**

tag 过滤同样作用于 handler，于是出现「配置文件已经改了，服务却没重启」的隐蔽故障。

修法两种：

```yaml
handlers:
  - name: restart nginx
    ansible.builtin.systemd: {name: nginx, state: restarted}
    tags: always            # ✅ 无论 --tags 指定什么都执行
```

或者在改配置的任务后面显式 `meta: flush_handlers`（flush 这个动作本身不受 tag 过滤影响）。

顺带记住特殊 tag：`always`（总执行）、`never`（默认不执行，需显式 `--tags never`）、`tagged`、`untagged`。facts 收集任务隐式带 `always`。

<p class="ref">出处：04 §4.2 第 8 条、§6.2</p>

</details>

**A18.** <span class="qmeta">★★☆</span> <span class="qmeta">include/import</span>
下列哪种写法是**合法**的？

- A. `import_tasks: "{{ item }}.yml"` + `loop: [a, b]`
- B. `include_tasks: "{{ item }}.yml"` + `loop: [a, b]`
- C. `import_playbook` 写在 `tasks:` 下面
- D. `include_tasks` 的文件名里用变量会报语法错误

<details class="ans"><summary>查看答案解析</summary>

**答案：B**

`import_*` 是**静态**的（playbook 加载时就展开），因此：不能用 `loop`、文件名里的变量行为怪异、能被 `--tags`/`--start-at-task` 精确定位到子任务。
`include_*` 是**动态**的（运行到那一行才加载），因此：可以循环、文件名可以用变量，但 `--tags` **不会继承到子任务**（要用 `apply: {tags: [...]}`）。

C 错在 `import_playbook` 只能写在 playbook 顶层列表，不能在 `tasks:` 里。

一句话记忆：**要循环/变量文件名 → include；要 `--tags`、`--start-at-task` 精确控制 → import**。

<p class="ref">出处：04 §5、09 §4.5</p>

</details>

**A19.** <span class="qmeta">★★★</span> <span class="qmeta">include/import</span>
`when` 写在 `include_tasks` 上，与写在 `import_tasks` 上，语义差别是？

- A. 没有差别
- B. `include_*`：只判定 include 这一行，为假则整个文件不加载；`import_*`：条件**下发到子文件里每个任务**逐个判定
- C. `import_*` 不支持 `when`
- D. 两者都只作用于第一行任务

<details class="ans"><summary>查看答案解析</summary>

**答案：B**

这是 include/import 差异里最容易考也最容易踩的一条。

```yaml
- include_tasks: debian.yml
  when: ansible_facts['os_family'] == 'Debian'   # 为假 → 文件根本不加载，输出里一行 SKIPPED
```

`import_tasks` 因为静态展开，条件被复制到子文件每个任务上，输出里会看到子文件所有任务逐个 SKIPPED（`--list-tasks` 里也能看到它们）。

配套的另一条差异：**tags 对 `include_*` 不继承**，需要 `include_tasks: {file: x.yml, apply: {tags: [config]}}`。

<p class="ref">出处：04 §5.1、06 §1.3、09 §4.5 第 41/42 条</p>

</details>

**A20.** <span class="qmeta">★★★</span> <span class="qmeta">include/import</span>
关于 `public` 参数，默认值正确的是？

- A. `include_role` 默认 `public: true`
- B. `include_role` 默认 `public: false`，`import_role` 和 `roles:` 默认 `public: true`
- C. 三者都默认 `false`
- D. 三者都默认 `true`

<details class="ans"><summary>查看答案解析</summary>

**答案：B**

`public` 控制 role 的变量/ handler 是否**泄露到 play 的全局作用域**。

- `roles:` 和 `import_role` → 默认 `public: true`（静态加载，变量在外面可见）
- `include_role` → 默认 `public: false`（动态加载，变量出了 role 就没了）

踩坑现象：在 `include_role` 之后想用该 role `defaults/main.yml` 里的变量，结果 undefined。解法：`include_role: {name: x, public: true}`，或者在 role 外自己 `set_fact`，或者用 `vars` 显式传参。

<p class="ref">出处：07 §1.4、09 §4.5 第 44 条</p>

</details>

**A21.** <span class="qmeta">★★☆</span> <span class="qmeta">循环</span>
`nested: [[1,2],[3,4]]`，下面两种写法分别输出几个 item？

```yaml
- debug: {msg: "{{ item }}"}
  loop: "{{ nested }}"          # ①
- debug: {msg: "{{ item }}"}
  with_items: "{{ nested }}"    # ②
```

- A. ① 2 个，② 4 个
- B. ① 4 个，② 2 个
- C. 都是 2 个
- D. 都是 4 个

<details class="ans"><summary>查看答案解析</summary>

**答案：A**

`with_items` 会**扁平化一层**（① 得到 `[1,2]` 和 `[3,4]`；② 得到 1、2、3、4），`loop` 不扁平。

结论：**一律用 `loop`**，需要扁平化时显式写 `loop: "{{ nested | flatten }}"`。这样行为可预测，也符合 `ansible-lint` 的建议。

`with_*` 全家族等价于对应 lookup：`with_dict` → `loop: "{{ d | dict2items }}"`、`with_fileglob` → `query('fileglob', ...)`、`with_together` → `zip`、`with_subelements` → `subelements` filter。

<p class="ref">出处：06 §2.2、§2.3</p>

</details>

**A22.** <span class="qmeta">★★★</span> <span class="qmeta">循环</span>
`loop: "{{ lookup('fileglob', 'files/*.conf') }}"` 运行报错或只循环一次，正确修法是？

- A. 改成 `with_fileglob`，其余不变
- B. 改成 `loop: "{{ query('fileglob', 'files/*.conf') }}"`
- C. 在 lookup 外面套 `| list`就够了
- D. lookup 不能用于 loop

<details class="ans"><summary>查看答案解析</summary>

**答案：B**

`lookup()` 返回**字符串**（多值时用逗号连接），`query()`（简写 `q()`）返回**列表**。循环需要列表，所以必须用 `query`。

```yaml
loop: "{{ query('fileglob', 'files/*.conf') }}"     # ✅
loop: "{{ q('lines', 'cat /etc/hosts') }}"          # ✅ 简写
```

C 不对：`"...a,b" | list` 会把**字符串拆成字符**，得到 `['f','i','l',...]`。这是 lookup/query 混用时最诡异的一种错法。

另一个高频配套项：lookup **在控制节点执行**（`file` 读的是控制机的文件，不是被控机的），要在被控端读文件用 `slurp` 模块。

<p class="ref">出处：06 §2.2、09 §4.3 第 24 条、05 §7.3</p>

</details>

**A23.** <span class="qmeta">★★★</span> <span class="qmeta">2.19 变更</span>
core 2.19 起，关于 `when` 条件的硬性要求是？

- A. 必须用 `{{ }}` 包起来
- B. **必须返回布尔值**，非布尔（如非空字符串）直接报错
- C. 只能是简单变量，不能写表达式
- D. 必须配 `| bool`

<details class="ans"><summary>查看答案解析</summary>

**答案：B**

2.19 模板引擎重写的五大变更之一就是「**条件表达式必须返回布尔**」。2.18 及以前是 truthy 判断（非空字符串即为真），2.19+ 直接报错。

```yaml
when: my_flag              # my_flag = "yes" → 2.18 通过，2.19+ 报错
when: my_flag | bool       # ✅ 显式转换，跨版本安全
```

过渡开关：`allow_broken_conditionals = True` 可把报错降级成警告（**将来会移除**，只用于升级排障期）。

顺带：A 选项恰恰是最常见的错误写法——`when: "{{ x }}"` 是双重模板化，`ansible-lint` 会报，任何版本都不该这么写。

<p class="ref">出处：05 §8.1、06 §1.1、09 §4.3 第 29 条</p>

</details>

**A24.** <span class="qmeta">★★★</span> <span class="qmeta">模板</span>
Jinja2 模板 `{% if "false" %}YES{% else %}NO{% endif %}` 的输出是？

- A. NO，因为字符串 "false" 表示假
- B. **YES**，非空字符串在 Jinja2 里恒为真
- C. 报错
- D. 空输出

<details class="ans"><summary>查看答案解析</summary>

**答案：B**

Jinja2 判断真假看的是「是否为空」，`"false"`、`"no"`、`"0"` 都是**非空字符串 → 真**。这是从 shell/Python 习惯带过来的经典错误。

```yaml
{% if feature_flag | bool %}     # ✅ 用 bool filter 把 "yes"/"true"/"1" 解析成布尔
```

相关一条：`{% set %}` 在循环里**不生效**（Jinja2 作用域问题），要累加得用 `namespace`：

```jinja
{% set ns = namespace(total=0) %}
{% for i in list %}{% set ns.total = ns.total + i %}{% endfor %}
{{ ns.total }}
```

还有：字符串拼接用 `~` 不用 `+`（`+` 要求两边同类型）。

<p class="ref">出处：09 §4.3 第 30/31/32 条、05 §6.2</p>

</details>

**A25.** <span class="qmeta">★★★</span> <span class="qmeta">模块</span>
用 `lineinfile` 的 `regexp` 去改一个配置文件，结果发现**原本匹配到的 5 行只剩 1 行**。原因是？

- A. `lineinfile` 只能处理单行文件
- B. `lineinfile` 的语义就是「保证**只有一行**匹配 regexp」，多余匹配行会被删除
- C. 缺少 `backup: yes`
- D. regexp 写错了

<details class="ans"><summary>查看答案解析</summary>

**答案：B**

`lineinfile` 的设计目标是「确保文件里有且只有一行满足条件」，所以它会**删掉所有匹配行，只留最后一行**。想批量替换多行用 `replace` 模块，想插入/维护一个**多行块**用 `blockinfile`（带 BEGIN/END 标记）：

```yaml
- ansible.builtin.blockinfile:
    path: /etc/hosts
    marker: "# {mark} ANSIBLE MANAGED - cluster hosts"
    block: "{{ host_entries }}"
```

同类必记的模块细节：`copy` 的 `src` 带不带尾部 `/` 语义不同（同 rsync）；`unarchive` 的 `dest` 目录**必须已存在**；`file: state: touch` 每次运行都 `changed`；`state: latest` 是反模式（每次都可能升级 → 不幂等且有变更风险），应该 `present` + 钉版本。

<p class="ref">出处：09 §4.7 第 55–59 条、03 §4.2</p>

</details>

---

## 2. B 卷 · 多选题（12 题 × 3 分，漏选 1 分，错选 0 分）

**B1.** <span class="qmeta">★★☆</span> <span class="qmeta">EX294</span>
EX294 的核心要求是「**所有配置必须在重启后依然生效，无需人工干预**」。下列哪些写法满足持久化要求？（多选）

- A. `ansible.builtin.systemd: {name: nginx, enabled: yes, state: started}`
- B. `ansible.posix.firewalld: {service: http, permanent: yes, immediate: yes, state: enabled}`
- C. `ansible.posix.sysctl: {name: vm.max_map_count, value: '262144', sysctl_set: yes}`
- D. `ansible.builtin.command: sysctl -w vm.max_map_count=262144`
- E. `ansible.posix.mount: {path: /data, src: /dev/vdb1, fstype: xfs, state: mounted}`
- F. `ansible.builtin.shell: echo 'vm.max_map_count=262144' >> /etc/sysctl.conf`

<details class="ans"><summary>查看答案解析</summary>

**答案：A、B、C、E**

- **A** ✅ `enabled: yes` 写 systemd 符号链接，重启后自启。
- **B** ✅ 两个参数缺一不可：`permanent: yes` 写规则文件（重启后生效）、`immediate: yes` 让当前运行时立刻生效。**只写 `permanent` 是考试第一失分点**（当前不生效），只写 `immediate` 则重启丢失。
- **C** ✅ `sysctl` 模块默认会写 `/etc/sysctl.conf`（持久），`sysctl_set: yes` 让它同时立刻生效。
- **E** ✅ `state: mounted` = 写 `/etc/fstab` **并且**立即挂载；`state: present` 只写 fstab 不挂载。
- **D** ❌ `sysctl -w` 只改运行时，重启丢失。
- **F** ❌ 虽然写进了文件（持久），但①当前不生效（没 `sysctl -p`）②`shell` 追加不幂等，跑两次会有两行。

同类持久化清单：改了 systemd unit 文件必须 `daemon_reload: yes`；`cron` 必写 `name`（否则重复条目）。

<p class="ref">出处：09 §3.5、03 §5</p>

</details>

**B2.** <span class="qmeta">★★☆</span> <span class="qmeta">tags</span>
下列关于特殊 tag 的说法，正确的有？（多选）

- A. `always`：无论 `--tags` 指定什么都执行，除非显式 `--skip-tags always`
- B. `never`：默认不执行，必须显式 `--tags never` 才跑
- C. `tagged`：只运行已经打了 tag 的任务
- D. `untagged`：只运行没有打 tag 的任务，常用来找漏标的任务
- E. tag 名可以用变量，如 `tags: "{{ my_tag }}"`
- F. facts 收集任务隐式带 `always`，不会被 `--tags` 过滤掉

<details class="ans"><summary>查看答案解析</summary>

**答案：A、B、C、D、F**

E 错：**tag 名不能用变量**（tag 在静态解析阶段就要确定），`tags: "{{ t }}"` 在 `import_*` 场景不生效。

实用命令组合：`--tags config,nginx`（并集）、`--skip-tags slow`（排除）、`--list-tags`、`--list-tasks --tags config`（预演）。

<p class="ref">出处：04 §6.2、§6.3</p>

</details>

**B3.** <span class="qmeta">★★★</span> <span class="qmeta">2.19 变更</span>
core 2.19（Ansible 12）模板引擎重写包含下列哪些变更？（多选）

- A. Jinja2 native 模式强制启用，`jinja2_native` 配置项弃用且无效
- B. Data Tagging：变量携带来源标记，报错带文件路径 + 行列号
- C. 信任模型反转：只有标记为可信来源的字符串才会被模板化
- D. 移除多趟模板化（模板里套模板不再支持）
- E. 条件表达式必须返回布尔
- F. `with_items` 被移除

<details class="ans"><summary>查看答案解析</summary>

**答案：A、B、C、D、E**（即官方总结的「五大变更」）

F 错：`with_*` 仍然可用（只是不推荐，建议统一 `loop`）。

升级时最常炸的三个具体表现：
1. 列表传给字符串 filter 后不再「自动解析回 list」（要用 `map('replace',...)` 而不是 `| replace`）
2. 模板结果为 `None` **不再变成空串**，写进文件就是字面量 `None`
3. `range()` 不能直接从模板返回（`Type 'range' is unsupported for variable storage` → 加 `| list`）

<p class="ref">出处：05 §8.1、§8.2</p>

</details>

**B4.** <span class="qmeta">★★☆</span> <span class="qmeta">性能</span>
下列哪些是**连接层/执行层**的有效提速手段？（多选）

- A. `forks = 50`（默认只有 5）
- B. `pipelining = True`（需 sudoers 配 `!requiretty`）
- C. `ssh_args = -o ControlMaster=auto -o ControlPersist=600s`
- D. `gather_facts: false` 或 `gather_subset: ['!all','min']`
- E. `strategy: free`（任务间无依赖时）
- F. 把 1000 次 `copy` 循环换成 1 次 `synchronize`
- G. 调大 `internal_poll_interval` 到 60

<details class="ans"><summary>查看答案解析</summary>

**答案：A、B、C、D、E、F**

G 错得离谱：`internal_poll_interval` 默认 0.001 秒，调到 60 会让 async 任务的轮询延迟到分钟级。它只是「调大省一点 CPU」的微调项。

收益排序（实测经验）：**代码层（F 这类，减少任务数）> 连接层（A/B/C）> facts 层（D）> 执行层（E）**。F 属于最容易被忽视但收益最大的一类：循环 1000 次 `copy` = 1000 次模块打包传输，一次 `synchronize`（rsync）就搞定。

补充：`forks` 不是越大越好——每个 fork 约 30–60MB 内存，还受控制节点 CPU/带宽和目标端 `sshd MaxStartups` 限制；>500 台建议分组 + 多控制节点（或 AAP 的 execution node 横向扩展）。

<p class="ref">出处：08 §6.1–6.4</p>

</details>

**B5.** <span class="qmeta">★★☆</span> <span class="qmeta">vault</span>
关于 `ansible-vault`，下列说法正确的有？（多选）

- A. `ansible-vault encrypt_string 'P@ss' --name 'vault_pw'` 可以只加密一个变量，明文文件里保留引用
- B. `ansible-vault rekey secret.yml` 用来更换加密密码
- C. `ansible-vault view` 不解密到磁盘，比 `decrypt` 更安全
- D. Vault ID（`--vault-id dev@prompt`）支持多环境用不同密码
- E. vault 只能加密整个文件，不能加密单个字符串
- F. 运行时需要 `--ask-vault-pass` 或 `vault_password_file` 提供密码

<details class="ans"><summary>查看答案解析</summary>

**答案：A、B、C、D、F**

E 错：`encrypt_string` 就是干这个的，也是**生产标准做法**——把明文变量文件和 vault 变量文件分开：

```yaml
# group_vars/prod/main.yml（明文，可提交 git，可 review）
db_password: "{{ vault_db_password }}"
# group_vars/prod/vault.yml（密文，提交 git）
vault_db_password: "S3cr3t"
```

这样明文变量文件仍能正常 diff/review，只有真正敏感的值被加密。

密码提供方式优先级：`--vault-id` 命令行 > `ANSIBLE_VAULT_PASSWORD_FILE` 环境变量 > `vault_password_file` 配置项。密码文件务必 `chmod 600`。

<p class="ref">出处：07 §4.2、§4.4、§4.5</p>

</details>

**B6.** <span class="qmeta">★★★</span> <span class="qmeta">2.22 变更</span>
core 2.22 的 Secret Masking 机制下，下列说法正确的有？（多选）

- A. 已注册为 secret 的值在所有输出边界统一替换为 `$REDACTED$`
- B. `debug` 模块**无法**显示已注册的 secret，任何 verbosity 都不行
- C. `--ask-pass`、`--ask-vault-pass` 输入的密码会自动注册为 secret
- D. `vars_prompt` 中 `private: true` 的输入会自动注册为 secret
- E. 新增 `register_secret` 和 `mask_secrets` 两个 Jinja filter 供用户使用
- F. 网络设备的 `persistent_log_messages` 也在遮蔽范围内，可以放心
- G. 真实值仍留在 result 数据结构里，只是在输出时被遮蔽

<details class="ans"><summary>查看答案解析</summary>

**答案：A、B、C、D、E、G**

F 错，而且是**重要安全提示**：`ansible-connection` 进程拿不到控制节点的 secret 注册表，所以网络设备的持久连接日志**不在遮蔽范围内**，敏感数据可能明文出现在 `~/.ansible/pc/` 下的日志里。管网络设备时要单独检查。

G 是理解这套机制的关键：与 2.22 之前不同——以前 `no_log` 会把参数值直接替换成 `VALUE_SPECIFIED_IN_NO_LOG_PARAMETER` 占位符（真实值丢失），现在**真实值保留在结果里**，只在输出边界（屏幕、日志、callback、模块日志）遮蔽。副作用：callback 插件拿到的是已遮蔽的值，**数字型 secret 会变成字符串 `$REDACTED$`**（类型都变了）。

移除计划：`heuristic_log_sanitize()`、`remove_values()`/`sanitize_keys()`、`run_cmd()` 的 `live` 参数都在 **2.25** 移除。

<p class="ref">出处：07 §5.3</p>

</details>

**B7.** <span class="qmeta">★★☆</span> <span class="qmeta">role</span>
一个 role 目录里，下列哪些是**可选**的？（多选）

- A. `tasks/main.yml`
- B. `defaults/main.yml`
- C. `vars/main.yml`
- D. `handlers/main.yml`
- E. `meta/main.yml`
- F. `templates/`、`files/`
- G. `library/`、`module_utils/`、`filter_plugins/`

<details class="ans"><summary>查看答案解析</summary>

**答案：B、C、D、E、F、G**

**只有 `tasks/main.yml` 是必需的**（A 不选），其余全部可选。这是 EX294「创建 role」类题目的判分点：结构不对（比如把任务写进 `tasks/tasks.yml`、缺 `main.yml`）会直接导致 role 加载失败。

自动查找规则（写 role 必须记住）：

| 在 `tasks/main.yml` 里写 | 实际查找路径 |
|---|---|
| `copy: src=x.conf` | `roles/<role>/files/x.conf` → `roles/<role>/x.conf` → playbook 目录 |
| `template: src=n.conf.j2` | `roles/<role>/templates/n.conf.j2` |
| `template: src=n.conf`（省后缀） | `roles/<role>/templates/n.conf.j2` ✅ 会自动补 `.j2` |
| `include_tasks: sub.yml` | `roles/<role>/tasks/sub.yml` |
| `vars_files: x.yml` | 相对 **playbook**，不是 role |

`library/`、`module_utils/`、`lookup_plugins/`、`filter_plugins/` 是 role 的**私有插件目录**，只有该 role 内可用。

<p class="ref">出处：07 §1.2</p>

</details>

**B8.** <span class="qmeta">★★☆</span> <span class="qmeta">插件</span>
下列关于插件的说法正确的有？（多选）

- A. 19 种插件类型里，只有 **modules**（和 module_utils）在**被控端**执行，其余都在控制端
- B. `template` 模块能渲染 Jinja2，是因为背后有 **action plugin** 在控制端先渲染再调 `copy`
- C. `package` 是 action plugin，会按 facts 自动分发到 `yum`/`apt`
- D. lookup 插件在**被控端**执行，读的是被控机的文件
- E. `strategy` 插件（`linear`/`free`）决定任务调度顺序
- F. 查 lookup 插件文档用 `ansible-doc -t lookup ansible.builtin.file`
- G. connection 插件包括 `ssh`、`paramiko`、`local`、`winrm`、`psrp`、`network_cli`、`docker`、`kubectl`

<details class="ans"><summary>查看答案解析</summary>

**答案：A、B、C、E、F、G**

D 错：**lookup 在控制节点执行**。`lookup('file','/etc/x')` 读的是**控制机**的文件，不是目标机的。要在被控端读文件用 `slurp` 模块，或 `copy` 的 `remote_src: yes`。

这条区别很要命：`loop: "{{ lookup('file', 'users.txt') }}"` 在 CI 容器里跑得好好的，换台机器执行就找不到文件了。

<p class="ref">出处：10 §1.1、§2、05 §7.3</p>

</details>

**B9.** <span class="qmeta">★★☆</span> <span class="qmeta">幂等</span>
下列「不幂等 → 幂等」的改造，正确的有？（多选）

- A. `shell: systemctl enable --now nginx` → `systemd: {name: nginx, enabled: yes, state: started}`
- B. `shell: useradd devops` → `user: {name: devops, state: present}`
- C. `command: /opt/install.sh` → `command: {argv: [/opt/install.sh], creates: /opt/.installed}`
- D. `shell: sed -i 's/old/new/' /etc/x.conf` → `replace: {path: /etc/x.conf, regexp: 'old', replace: 'new'}`
- E. `yum: {name: x, state: latest}` → `yum: {name: 'x-1.2.3', state: present}` + 单独的升级 play
- F. 只读命令 → 加 `changed_when: false`
- G. `copy` 后 `shell: systemctl restart x` → `copy` + `notify: restart x`

<details class="ans"><summary>查看答案解析</summary>

**答案：A、B、C、D、E、F、G（全对）**

这七条就是幂等性心法的完整清单。补充两条：

- `command`/`shell` **默认不幂等**（每次都报 changed），三种收口方式：`creates:`、`removes:`、`changed_when: false`。
- `command` 不支持 `|`、`>`、`&&`、`$VAR`、`*`，需要 shell 特性时用 `shell` 且指定 `executable: /bin/bash`。

幂等三连问（自测用）：① 连跑两次第二次 `changed` 是不是全 0？② 中途 Ctrl+C 再跑能不能恢复到期望状态？③ `--check --diff` 的输出是不是只有真正需要改的部分？

<p class="ref">出处：03 §5、06 §7</p>

</details>

**B10.** <span class="qmeta">★★★</span> <span class="qmeta">执行控制</span>
关于 `serial`、`run_once`、`throttle`，下列说法正确的有？（多选）

- A. `serial: ["1","5","20%"]` 是金丝雀写法：第 1 批 1 台，第 2 批 5 台，之后每批 20%
- B. `max_fail_percentage` 是**按批**计算的，默认 0（一台失败即中止整批）
- C. `serial: 10` + `forks: 5` → 每批 10 台，但同时只有 5 台真正并行
- D. `run_once: true` 的任务，其 `register` 变量在**所有主机**上都可用
- E. `throttle: 3` 限制单个任务最多 3 台并行，适合打限速 API
- F. `serial` 下 `run_once` 只在第一批的第一台执行
- G. `serial` 下 handler 在每批结束时都会 flush

<details class="ans"><summary>查看答案解析</summary>

**答案：A、B、C、E、F、G**

D 错，这是 `run_once` 的**头号坑**：register 的变量**只存在于实际执行的那台主机**，其他主机访问会 undefined。而且 `--limit` 会改变「第一台是谁」，`serial` 下只在第一批执行。

变通做法：`run_once` + `delegate_to: localhost`，然后其他主机通过 `hostvars[groups['x'][0]]` 去读；或者把结果写成文件再 `slurp`。

<p class="ref">出处：04 §8.2、§8.3、09 §4.6 第 52 条</p>

</details>

**B11.** <span class="qmeta">★★☆</span> <span class="qmeta">调试</span>
「变量值不对/是 undefined」时，下列哪些是有效的排查命令？（多选）

- A. `ansible node1 -m debug -a "var=hostvars[inventory_hostname]"`
- B. `ansible-inventory --host node1 --yaml`
- C. `ansible-config dump --only-changed`
- D. `ansible-playbook site.yml --syntax-check`
- E. `grep -rn '\bmy_var\b' inventory/ group_vars/ host_vars/ roles/`
- F. `ansible-inventory --graph`
- G. `ansible-playbook site.yml -vvvv`

<details class="ans"><summary>查看答案解析</summary>

**答案：A、B、C、E、F、G**

D 不合适：`--syntax-check` 只查 **YAML/结构语法**，不解析变量值，对「变量为什么是这个值」毫无帮助（虽然它仍是你每次改完 playbook 该跑的第一条命令）。

「救急四命令」（背下来）：

```bash
ansible-config dump --only-changed                              # 配置从哪来、改了什么
ansible-inventory --host X --yaml                               # 这台机器最终的变量
ansible X -m debug -a "var=hostvars[inventory_hostname]"        # 运行时视角的全部变量
ansible-playbook x.yml --syntax-check && ansible-playbook x.yml -CD -v   # 语法 + check + diff
```

`--graph` 看分组拓扑（排查 pattern 匹配问题），`-vvvv` 看模块传输与原始 JSON 返回（排查模块行为问题）。

<p class="ref">出处：05 §9、08 §7、09 §7</p>

</details>

**B12.** <span class="qmeta">★★☆</span> <span class="qmeta">EX294</span>
相比老题库，2026 现行 EX294 考纲**新增**了哪些内容？（多选）

- A. `ansible-navigator`（TUI 运行 playbook、浏览 inventory、查文档、生成 artifact）
- B. 基础 Git 操作（clone、add、commit、push）
- C. VS Code + Ansible 扩展，在 dev container 里运行 playbook
- D. 编写自定义 Python 模块并发布到 Galaxy
- E. 编辑 `ansible-navigator.yml`
- F. Ansible Lightspeed 提示词工程

<details class="ans"><summary>查看答案解析</summary>

**答案：A、B、C、E**

D 错：EX294 **不要求**写 Python 模块（那是本系列 10 分册的内容，属于工程化进阶）。F 不在考纲里。

老资料完全没有、必须专门练的四件事：

```bash
ansible-navigator run site.yml --pae false   # pae = playbook artifact enable
ansible-navigator inventory -i hosts.yml
ansible-navigator doc ansible.builtin.copy --mode stdout
ansible-navigator replay artifact.json
```

以及编辑 `ansible-navigator.yml`（`mode: stdout`/`interactive`、EE 镜像、`volumeMounts`、`playbook-artifact.save-as`）。

考试形式要点：**完全实操、无选择题、无外网**，但产品自带文档可查（`ansible-doc`、`ansible-navigator doc`、`/usr/share/doc/`）。前置要求 RHCSA 水平。

<p class="ref">出处：09 §3.1–3.3</p>

</details>

---

## 3. C 卷 · 判断题（15 题 × 2 分，**错的要写出正确做法**）

**C1.** `when: "{{ ansible_facts['os_family'] == 'RedHat' }}"` 是推荐写法。

<details class="ans"><summary>查看答案解析</summary>

**<span class="wrong">错</span>。** `when` 后面**直接写 Jinja2 表达式，不加 `{{ }}`**：

```yaml
when: ansible_facts['os_family'] == 'RedHat'    # ✅
```

`when` 本身就是表达式上下文，再加 `{{ }}` 是双重模板化，`ansible-lint` 会报 `jinja[syntax]`。

同类错误：`debug: var="{{ x }}"` ❌ → `debug: var=x` ✅（`var` 要变量名，`msg` 才要模板）。

<p class="ref">出处：06 §1.1、09 §4.2 第 11/12 条</p>

</details>

**C2.** `transport = smart` 是 ansible-core 2.22 里 `ansible.cfg` 的合法配置。

<details class="ans"><summary>查看答案解析</summary>

**<span class="wrong">错</span>。** `transport = smart` **在 core 2.20 已被移除**，现在直接写具体插件名：

```ini
[defaults]
transport = ssh        # ✅（或 paramiko / local / winrm ...）
```

老配置文件照抄过来会报错或被忽略。查当前版本支持哪些连接插件：`ansible-doc -t connection -l`。

<p class="ref">出处：09 §4.6 第 49 条、08 §1</p>

</details>

**C3.** `ansible.posix.sysctl` 加上 `sysctl_set: yes` 后，参数既立即生效，也会写入 sysctl 配置文件从而在重启后保留。

<details class="ans"><summary>查看答案解析</summary>

**<span class="right">对</span>。** `sysctl` 模块默认会写 `/etc/sysctl.conf`（持久），`sysctl_set: yes` 让它**同时**立刻生效，`reload: yes` 触发重载。这是「持久 + 立即」两个要求一次满足的标准写法。

两个反例（都只在 EX294 里丢过分）：

```yaml
# ❌ 只改运行时，重启丢失
- ansible.builtin.command: sysctl -w vm.max_map_count=262144
# ❌ 只改文件，当前不生效，而且不幂等（跑两次追加两行）
- ansible.builtin.shell: echo 'vm.max_map_count=262144' >> /etc/sysctl.conf
```

顺带记住同类持久化要求：`systemd` 要 `enabled: yes`、`firewalld` 要 `permanent: yes` + `immediate: yes`、`mount` 要 `state: mounted`（写 fstab 且立即挂载）。

<p class="ref">出处：03 §5、09 §3.5</p>

</details>

**C4.** `package: {name: nginx, state: latest}` 是生产推荐写法，能保证版本最新。

<details class="ans"><summary>查看答案解析</summary>

**<span class="wrong">错</span>。** `state: latest` 是**反模式**：

1. **不幂等**——上游一发新版，你的运行就 changed，配置管理系统变成了「随机变更发生器」
2. **不可控**——生产环境的软件版本应该由你决定，不是由仓库决定
3. 每次都查最新版本，**慢**

正确做法：`state: present` + 钉版本（`name: 'nginx-1.24.0'`），升级走**单独的、有审批的升级 play**。

`state: absent` 卸载、`state: present` 保证存在，这两个是常规值。

<p class="ref">出处：09 §4.7 第 58 条、03 §4.3</p>

</details>

**C5.** `unarchive` 的 `remote_src: yes` 表示源文件已经在**被控端**，不会再从控制节点传输过去。

<details class="ans"><summary>查看答案解析</summary>

**<span class="right">对</span>。** `remote_src` 默认是 `no`（src 在控制端，会先传输到被控端再解压）；设 `yes` 则直接使用被控端已有的文件（比如前一步用 `get_url` 下载的包）。

```yaml
- ansible.builtin.get_url: {url: "...", dest: /tmp/app.tar.gz, mode: "0640"}
- ansible.builtin.unarchive:
    src: /tmp/app.tar.gz
    dest: /opt/app
    remote_src: yes
    creates: /opt/app/VERSION      # 让解压幂等
```

两个配套坑：① `dest` 目录**必须已存在**，`unarchive` 不会自动创建，前面要先 `file: state: directory`；② 不加 `creates`/`list_files` 之类的收口，解压每次都报 changed。

<p class="ref">出处：09 §4.7 第 59 条、03 §4.2</p>

</details>

**C6.** `hash_behavior = merge` 是官方推荐的字典合并方式。

<details class="ans"><summary>查看答案解析</summary>

**<span class="wrong">错</span>。** 默认是 `replace`（字典整体替换），**官方不推荐 merge**：它是全局开关，影响所有字典合并行为，容易出诡异 bug，还会让「变量到底哪来的」更难排查。

需要合并就用 `combine` filter，显式、局部、可读：

```yaml
merged: "{{ base | combine(override, recursive=true) }}"
# base={a:1,b:{x:1}} + override={b:{y:2},c:3} → {a:1,b:{x:1,y:2},c:3}
```

<p class="ref">出处：05 §2.2</p>

</details>

**C7.** `serial: 10` 表示同时有 10 台机器并行执行任务。

<details class="ans"><summary>查看答案解析</summary>

**<span class="wrong">错</span>。** `serial` 和 `forks` 是**两个独立维度**：

- `serial` = **每批多少台主机**（批次控制，为滚动发布服务）
- `forks` = **同时并行的 SSH 连接数**（并发控制，默认 5）

`serial: 10` + `forks: 5` → 每批 10 台，但同时只有 5 台真在跑。要真并行 10 台，两个都得 ≥10。

<p class="ref">出处：04 §8.2、08 §6.1</p>

</details>

**C8.** `ansible-doc -s ansible.builtin.user` 会输出该模块的**参数速查片段**，可以直接抄进 playbook。

<details class="ans"><summary>查看答案解析</summary>

**<span class="right">对</span>。** `-s`（snippet）是**考试和日常最实用的一条命令**：输出一段带注释的 YAML 骨架，参数名一目了然。

```bash
ansible-doc -s ansible.builtin.user          # 参数速查（最常用）
ansible-doc ansible.builtin.firewalld        # 完整文档 + EXAMPLES
ansible-doc -l | grep -i firewall            # 按关键字找模块
ansible-doc -t lookup ansible.builtin.file   # 查非模块插件
```

EX294 考场无外网，`ansible-doc` 就是你的文档来源，务必练熟。

<p class="ref">出处：09 §3.4、03 §6</p>

</details>

**C9.** `synchronize` 底层调用 rsync，所以 `src` 结尾带不带 `/` 会改变语义，`mode: pull` 会反转传输方向。

<details class="ans"><summary>查看答案解析</summary>

**<span class="right">对</span>。** rsync 语义：

- `src: files/app/`（**带**斜杠）→ 把 app **里面的内容**铺到 dest
- `src: files/app`（**不带**）→ 把 app **这个目录本身**放进 dest，得到 `dest/app/...`

`copy` 模块的 `src` 也遵循同样规则（很多人以为 copy 不带这个语义，实际带）。

`mode: pull` 表示「从远端拉到控制节点」，方向反转；而且 `synchronize` 内部是用 `delegate_to` 实现的，所以要理解委托语义才能判断谁连谁。

<p class="ref">出处：09 §4.7 第 55/60 条、03 §4.2</p>

</details>

**C10.** core 2.19+ 里，`{{ maybe_undefined_var }}` 在变量未定义时会渲染成空字符串。

<details class="ans"><summary>查看答案解析</summary>

**<span class="wrong">错</span>。** 这是 2.19 模板重写的破坏性变更之一：**结果为 `None` 不再自动变成空串**，写进文件就是字面量 `None`。

```yaml
value: "{{ x | default('', true) }}"                                   # ✅ 显式给空串
value: "{% if x is defined %}{{ x }}{% else %}{{ '' }}{% endif %}"     # ✅ 条件写法
```

升级 2.19 时，模板文件里所有「靠 undefined 渲染成空」的地方都要排查一遍。

<p class="ref">出处：05 §8.2 ②</p>

</details>

**C11.** `set_fact` 设置的变量会自动广播到本次 play 的所有主机。

<details class="ans"><summary>查看答案解析</summary>

**<span class="wrong">错</span>。** `set_fact` 是**主机级**的：只给当前正在处理的那台主机设置，其他主机看不到。

要让所有主机都拿到某个值，常见做法：

```yaml
- name: 在一台机器上算出来
  ansible.builtin.command: cat /opt/cluster.conf
  run_once: true
  delegate_to: localhost
  register: cluster_conf

- name: 广播到所有主机
  ansible.builtin.set_fact:
    conf: "{{ hostvars['localhost'].cluster_conf.stdout }}"
```

（或者用 `add_host` 把值塞进一个临时主机的变量里再读。）

另外记住：`set_fact`/`register` 是第 19 级，**高于 play vars**，会「粘住」，后续 play 也看得到。

<p class="ref">出处：09 §4.2 第 20 条、05 §5.2</p>

</details>

**C12.** 开启 `pipelining = True` 需要被控端 sudoers 配置 `Defaults !requiretty`。

<details class="ans"><summary>查看答案解析</summary>

**<span class="right">对</span>。** pipelining 通过 SSH 管道直接把模块喂给远端 Python，省掉「写临时文件 → 执行 → 删除」的往返，**性能收益明显**。但 sudo 默认要求 tty，会导致失败，所以老系统上必须：

```
Defaults:%wheel !requiretty
```

（RHEL7/CentOS7 时代尤其常见；新系统的 sudo 默认不要求 tty，但配置里留着也无害。）

配套的另一个坑：`control_path` 路径超过 **104 字符**会导致 ControlMaster socket 创建失败——主机名很长时用 `control_path = ~/.ansible/cp/%%h-%%r`（短哈希）而不是完整路径。

<p class="ref">出处：08 §2.3、09 §4.6 第 46/47 条</p>

</details>

**C13.** `delegate_to` 只改变任务**在哪台机器上执行**，任务里引用的变量仍然来自 inventory 中的当前主机。

<details class="ans"><summary>查看答案解析</summary>

**<span class="right">对</span>。** 这是 `delegate_to` 最反直觉的一点：委托改变的是执行位置，**变量作用域不变**——模板仍然用「当前主机」的 vars 渲染。

想真正拿到控制节点的数据，得显式做：

```yaml
- ansible.builtin.set_fact:
    ctrl_ip: "{{ ansible_facts['default_ipv4']['address'] }}"
  delegate_to: localhost
  delegate_facts: true        # ← 收集的是 localhost 的 facts，而不是当前主机的
```

或者用 `hostvars['localhost']` 去读。配套的两个坑：① `delegate_to: localhost` + `gather_facts` 收到的是**控制节点**的 facts；② `run_once` + `delegate_to: localhost` + `register` 的结果，其他主机要用 `hostvars['localhost']` 才读得到（见 E6）。

<p class="ref">出处：09 §4.6 第 50/51/52 条、04 §9</p>

</details>

**C14.** `until` 可以和 `loop` 一起使用，实现「每个 item 独立重试直到成功」。

<details class="ans"><summary>查看答案解析</summary>

**<span class="wrong">错</span>。** `until` + `loop` 是**整个循环一起重试**，不是单个 item 重试。已经成功的 item 会被**重复执行**——如果任务不幂等就出事了。

正确姿势：

```yaml
# ① 需要单 item 独立重试 → 拆成 include_tasks + loop，把 until 放在被 include 的任务里
- ansible.builtin.include_tasks: wait_one.yml
  loop: "{{ services }}"

# wait_one.yml
- ansible.builtin.uri: {url: "http://{{ item }}/health"}
  register: r
  until: r.status == 200
  retries: 30
  delay: 5
```

另外：`until` **必须配 `register`**（条件要读注册变量的字段）；三件套是 `retries` + `delay` + `until`。

<p class="ref">出处：06 §3、09 §4.3 第 27/28 条</p>

</details>

**C15.** `lookup('file', '/etc/app.conf')` 读的是**控制节点**上的文件，不是被控节点的。

<details class="ans"><summary>查看答案解析</summary>

**<span class="right">对</span>。** 所有 lookup 插件都在**控制端**执行（`file`/`env`/`pipe`/`vault`/`password`/`first_found` 都是）。所以 `loop: "{{ query('fileglob','files/*') }}"` 匹配的是控制机上的 `files/` 目录——CI 容器里跑得好好的，换台机器执行就找不到文件，就是这个原因。

要在被控端读文件：

```yaml
- ansible.builtin.slurp: {src: /etc/app.conf}
  register: f
- ansible.builtin.set_fact:
    content: "{{ f.content | b64decode }}"      # slurp 返回 base64
```

顺带记住 `command` 模块的边界：它**不经过 shell**，不支持 `|`、`>`、`<`、`&&`、`$VAR`、`*`。需要 shell 特性时换 `shell` 并指定 `executable: /bin/bash`，只读命令记得加 `changed_when: false`。

<p class="ref">出处：05 §7.3、09 §4.7 第 53 条、03 §4.1</p>

</details>

---

## 4. D 卷 · 输出分析题（8 题 × 4 分）

> 规则：给出真实输出，**先说结论（哪里错了），再说修法**。可以查 `ansible-doc`，不许翻本系列文档。

**D1.** 配置变更后 nginx 没有重启，输出如下，没有任何报错：

```text
TASK [nginx : 下发配置文件] ****************************
changed: [web1]

TASK [nginx : 健康检查] ********************************
ok: [web1]

PLAY RECAP *********************************************
web1  : ok=6    changed=1    unreachable=0    failed=0    skipped=2
```

playbook 片段：

```yaml
tasks:
  - name: 下发配置文件
    ansible.builtin.template:
      src: nginx.conf.j2
      dest: /etc/nginx/nginx.conf
    notify: restart nginx service

handlers:
  - name: restart nginx
    ansible.builtin.systemd: {name: nginx, state: restarted}
```

<details class="ans"><summary>查看答案解析</summary>

**结论：`notify` 的名字和 handler 的 `name` 不一致**（`restart nginx service` vs `restart nginx`）。

Ansible 对这种情况**完全静默**——不报错、不警告，handler 永远不触发。`PLAY RECAP` 里 `changed=1` 但看不到 handler 那一行，就是这个信号。

修法（任选）：

1. 名字逐字对齐（复制粘贴，别手打）
2. 用 `listen` 解耦：

```yaml
handlers:
  - name: nginx: restart service
    ansible.builtin.systemd: {name: nginx, state: restarted}
    listen: "reload nginx"        # 任务里 notify: reload nginx
    tags: always                  # 顺手防住 --tags 过滤问题
```

排查同类问题的通用手段：`ansible-playbook site.yml --list-handlers`、`ansible-playbook site.yml --list-tasks`。

<p class="ref">出处：04 §4.2、09 §3.5、§4.4 第 36 条</p>

</details>

**D2.** 升级到 core 2.19 之后，原本正常的 playbook 报错：

```text
fatal: [web1]: FAILED! => {"msg": "Conditional is not a boolean: {{ feature_enabled }}"}
```

inventory 里：`feature_enabled: "yes"`

<details class="ans"><summary>查看答案解析</summary>

**结论：2.19 的「条件表达式必须返回布尔」变更。** `feature_enabled` 是字符串 `"yes"`，2.18 及以前按 truthy 处理（非空字符串为真）能通过，2.19+ 直接报错。

修法（按推荐度）：

```yaml
when: feature_enabled | bool              # ✅ 代码里显式转换（跨版本安全）
```

或者从源头修数据：inventory 里写 `feature_enabled: true`（YAML 布尔，不带引号）。

临时过渡（只为升级排障期，**将来会移除**）：`allow_broken_conditionals = True` 把报错降级为警告。

注意反向陷阱：YAML 1.1 里 `yes`/`no`/`on`/`off` **本身就是布尔**，所以 `feature_enabled: yes`（不加引号）其实是 True；加了引号 `"yes"` 才是字符串。这正是「变量加了引号反而坏了」的原因。

<p class="ref">出处：05 §8.1、09 §4.3 第 29 条、§4.1 第 5 条</p>

</details>

**D3.** become 场景下任务失败，但 `ignore_errors: true` 没兜住：

```text
fatal: [db1]: UNREACHABLE! => {"changed": false, "msg": "Failed to connect to the host via ssh: sudo: unable to resolve host db1", "unreachable": true}
```

<details class="ans"><summary>查看答案解析</summary>

**结论：这是 `UNREACHABLE` 不是 `FAILED`，`ignore_errors` 只管 failed，管不了 unreachable。**

2.19 起 **become 相关的失败被归类为 UNREACHABLE**（连接层问题），所以：

```yaml
- name: 需要提权的任务
  ansible.builtin.systemd: {name: postgresql, state: restarted}
  become: true
  ignore_errors: true            # ❌ 兜不住 UNREACHABLE
  ignore_unreachable: true       # ✅ 要单独加这个
```

至于这条具体报错的根因：被控端 `/etc/hosts` 里没有自己的主机名，sudo 解析失败。修被控端（`lineinfile` 加一条 `127.0.0.1 db1`）比在 playbook 里兜异常更对。

辨析：`unreachable=true` = 连不上/连接层失败；`failed=true` = 连上了但任务执行失败。`PLAY RECAP` 里分开统计，`rescue` 块两者都能捕获。

<p class="ref">出处：09 §4.6 第 48 条、06 §5、08 §2.6</p>

</details>

**D4.** 下发文件后权限不对：

```yaml
- ansible.builtin.copy:
    src: app.conf
    dest: /etc/app.conf
    mode: 0644
```

```text
TASK [copy config] *****************
changed: [web1]
--- before
+++ after
@@ -1,4 +1,4 @@
 {
-    "mode": "01204",
+    "mode": "0644",
```

而且第二次运行仍然 `changed`。

<details class="ans"><summary>查看答案解析</summary>

**结论：`mode: 0644` 没加引号，被 YAML 当十进制整数 644 解析，644 转成八进制就是 `01204`。**

因为实际权限永远不等于「期望的 644」，所以**每次运行都 changed，永远不幂等**。

```yaml
mode: "0644"      # ✅ 加引号，当字符串处理
```

同类的 YAML 类型陷阱（全部要加引号）：

| 写法 | 被解析成 | 正确写法 |
|---|---|---|
| `version: 1.10` | 浮点 `1.1` | `version: "1.10"` |
| `mode: 0644` | 整数 `644` → 01204 | `mode: "0644"` |
| `state: no` | 布尔 `False` | `state: "no"` 或干脆用 `absent` |
| `zip: 0100` | 整数 100 | `zip: "0100"` |

<p class="ref">出处：09 §4.1 第 2/3/4 条、§3.5</p>

</details>

**D5.** 第二次运行 playbook，`PLAY RECAP` 依然是 `changed=3`：

```text
PLAY RECAP *********************************************
web1  : ok=12   changed=3    unreachable=0    failed=0    skipped=1
```

相关任务：

```yaml
- name: 确保日志文件存在
  ansible.builtin.file: {path: /var/log/app.log, state: touch}

- name: 检查内核参数
  ansible.builtin.command: sysctl vm.max_map_count

- name: 更新软件包
  ansible.builtin.yum: {name: nginx, state: latest}
```

<details class="ans"><summary>查看答案解析</summary>

**结论：三个任务全部不幂等，每个贡献一个 changed。**

| 任务 | 问题 | 修法 |
|---|---|---|
| `file: state: touch` | touch 每次都更新 mtime → 永远 changed | `copy: {content: "", force: no, mode: "0644"}` |
| `command: sysctl ...` | `command`/`shell` 默认 changed=true | 只读命令加 `changed_when: false` |
| `yum: state: latest` | 上游有新版就升级 → 不可控的 changed | `state: present` + 钉版本 |

正确的内核参数写法（幂等 + 持久）：

```yaml
- name: 设置 vm.max_map_count
  ansible.posix.sysctl:
    name: vm.max_map_count
    value: '262144'
    sysctl_set: yes          # 立即生效
    state: present
    reload: yes
```

**幂等判定的铁律**：任何 playbook 连跑两次，第二次的 `changed` 必须是 **0**。不是 0 就说明有任务在「无意义地改变系统」，这在生产上等于每次运行都在制造变更风险。

<p class="ref">出处：03 §5、09 §4.7、06 §7</p>

</details>

**D6.** 变量明明定义了，却报 undefined：

```text
fatal: [web1]: FAILED! => {"msg": "The task includes an option with an undefined variable.
The error was: 'db_password' is undefined\n\n
db_password: {{ vault_db_password }}"}
```

`group_vars/all/vault.yml` 里确实有 `vault_db_password`，文件是 vault 加密的。

<details class="ans"><summary>查看答案解析</summary>

**结论：vault 文件没有被解密——运行时没提供 vault 密码。**

注意报错的细节：它显示的是**间接引用的那一层**（`db_password`  undefined），而不是真正的源头（`vault_db_password` 取不到），这是 vault 场景最迷惑人的地方。

排查顺序：

```bash
# 1) 密码提供了吗？
ansible-playbook site.yml --ask-vault-pass
ansible-playbook site.yml --vault-password-file ~/.vault_pass
ansible-playbook site.yml --vault-id prod@~/.vault_pass_prod    # 多 Vault ID 时

# 2) vault 文件本身能解开吗？
ansible-vault view group_vars/all/vault.yml

# 3) 变量到底加载了没有？
ansible-inventory --host web1 --yaml | grep -A2 vault_db

# 4) 文件名/目录对不对？group_vars 必须在 inventory 目录或 playbook 目录下，
#    且文件名 = 组名（group_vars/all/ 下的所有文件都会加载）
```

其他会导致同样报错的原因：① `gather_facts: false` 却引用了 facts；② 变量定义在 `include_role`（`public: false`）里，出了 role 就不可见；③ 变量名含 `-`（`vars['a-b']` 才行）；④ `--limit` 让主机脱离了定义变量的组。

<p class="ref">出处：07 §4.3、§4.6、05 §9.1</p>

</details>

**D7.** 用 `--tags config` 做灰度时，配置文件改了但服务没重启，且**没有任何报错**：

```bash
ansible-playbook site.yml --tags config
```

```text
TASK [nginx : 下发配置] ***************
changed: [web1]

PLAY RECAP ****************************
web1 : ok=4  changed=1  unreachable=0  failed=0  skipped=3
```

handler 定义：

```yaml
handlers:
  - name: restart nginx
    tags: [service]
    ansible.builtin.systemd: {name: nginx, state: restarted}
```

<details class="ans"><summary>查看答案解析</summary>

**结论：`--tags` 过滤把 handler 也过滤掉了。** 当前运行只允许 `config`，handler 标的是 `service`，于是它被 skip——`skipped=3` 里就有它，但没人会去数。

这是「配置与进程不一致」的经典成因，比 D1 更隐蔽（名字是对的）。

修法：

```yaml
handlers:
  - name: restart nginx
    tags: always                # ✅ 任何 --tags 组合下都执行
    ansible.builtin.systemd: {name: nginx, state: restarted}
```

或者在改配置的任务后显式 flush：

```yaml
- name: 下发配置
  ansible.builtin.template: {...}
  notify: restart nginx
  tags: config
- ansible.builtin.meta: flush_handlers
  tags: config
```

预演手段：`ansible-playbook site.yml --tags config --list-tasks`（能看到哪些任务/handler 会被执行）。

<p class="ref">出处：04 §4.2 第 8 条、§6.3</p>

</details>

**D8.** SSH 连接失败，报错信息很奇怪：

```text
fatal: [very-long-hostname.prod.internal.example.com]: UNREACHABLE! =>
{"msg": "Failed to connect to the host via ssh: bind: No such file or directory",
 "unreachable": true}
```

同一台机器用 `ssh` 命令手工登录完全正常。

<details class="ans"><summary>查看答案解析</summary>

**结论：`ControlPath` 路径超过 Unix socket 的 104 字符上限**，ControlMaster 的 socket 文件创建失败。

默认配置类似 `~/.ansible/cp/%h-%p-%r`，主机名一长就爆了。手工 `ssh` 正常是因为你没开 ControlMaster。

修法：

```ini
[ssh_connection]
control_path = ~/.ansible/cp/%%h-%%r        # 用短哈希，别拼完整路径
# 或干脆缩短目录
control_path_dir = ~/.ansible/cp
```

（注意 `ansible.cfg` 里要写 `%%`，因为 `%` 是配置文件的转义符。）

排查连接层的标准流程：

```bash
ansible web1 -m ping -vvvv 2>&1 | grep -E 'ESTABLISH SSH|CONTROL|bind|EXEC'
ls -l ~/.ansible/cp/ | head                # 看 socket 路径实际多长
ssh -o ControlMaster=auto -o ControlPath=~/.ansible/cp/%h-%r web1 true   # 手工验证 ControlMaster
```

顺带：ControlPersist 建议 `600s`（连接复用窗口），太长会积累僵尸 socket；`ServerAliveInterval=30` 防长任务被中间设备断连。

<p class="ref">出处：08 §2.1、§2.2、§2.6、09 §4.6 第 47 条</p>

</details>

---

## 5. E 卷 · 改错题（8 题 × 5 分）

> 每段 YAML 里**至少有 2 处**问题。先自己找，再看答案。

**E1.**

```yaml
- hosts: web
  become: yes
  tasks:
	- name: install nginx 1.10
	  ansible.builtin.yum:
	    name: nginx
	    state: latest
	  notify: restart_nginx

  handlers:
    - name: restart nginx
      ansible.builtin.service: {name: nginx, state: restarted}
```

<details class="ans"><summary>查看答案解析</summary>

**问题清单（6 处）：**

1. <span class="wrong">Tab 缩进</span>：`tasks` 下面用了 Tab。**YAML 禁止 Tab**，只能空格。
2. <span class="wrong">`state: latest`</span>：反模式，不幂等且版本不可控 → `state: present`，要钉版本就 `name: 'nginx-1.10.0'`（顺带：题目想装 1.10，但 `name: nginx` 根本没指定版本；而 `version: 1.10` 这类值必须加引号 `"1.10"`，否则变 1.1）。
3. <span class="wrong">notify 名字不匹配</span>：`restart_nginx` ≠ `restart nginx` → 静默不触发。
4. <span class="wrong">handler 缺 `enabled`/持久化</span>：只 restart 不保证开机自启 → `systemd: {name: nginx, state: started, enabled: yes}`。
5. <span class="wrong">用 `service` 而非 `systemd`</span>：RHEL7+ 应该用 `ansible.builtin.systemd_service`（`service` 是兼容层，改 unit 后还需要 `daemon_reload`）。
6. <span class="wrong">handler 缺 `tags: always`</span>：`--tags` 过滤时会漏执行（见 D7）。

修正版：

```yaml
- name: 部署 nginx
  hosts: web
  become: true
  tasks:
    - name: 安装 nginx
      ansible.builtin.yum:
        name: nginx
        state: present
      notify: nginx: restart

    - name: 确保开机自启（不依赖 handler）
      ansible.builtin.systemd:
        name: nginx
        enabled: yes
  handlers:
    - name: nginx: restart
      ansible.builtin.systemd_service:
        name: nginx
        state: restarted
        daemon_reload: yes
      tags: always
```

<p class="ref">出处：09 §4.1/§4.4/§3.5、03 §4.4</p>

</details>

**E2.**

```yaml
- hosts: all
  gather_facts: no
  tasks:
    - name: 只在 RHEL 系执行
      ansible.builtin.debug:
        msg: "{{ ansible_facts['os_family'] }}"
      when: "{{ ansible_facts['os_family'] == 'RedHat' }}"

    - name: 下发所有配置
      ansible.builtin.copy:
        src: "{{ item }}"
        dest: /etc/
      loop: "{{ lookup('fileglob', 'files/*.conf') }}"
```

<details class="ans"><summary>查看答案解析</summary>

**问题清单（4 处）：**

1. <span class="wrong">`gather_facts: no` 却用 `ansible_facts`</span> → facts 为空字典，`ansible_facts['os_family']` 直接 undefined。要么 `gather_facts: yes`，要么改用 `gather_subset: ['min']` 只收必要项。
2. <span class="wrong">`when: "{{ ... }}"`</span> → 双重模板化。`when` 后面直接写表达式：`when: ansible_facts['os_family'] == 'RedHat'`。
3. <span class="wrong">`lookup('fileglob', ...)` 返回字符串</span> → 循环要用 `query('fileglob', 'files/*.conf')`。
4. <span class="wrong">循环里的 `copy` 没有 `mode`</span> → 权限不可控（且 lint 会报）；`fileglob` 匹配为空时任务静默什么都不做，最好加个 `fail_when`/`assert` 兜底。

修正版：

```yaml
- hosts: all
  gather_subset: ['min']            # 只收必要 facts，省 1-5 秒/主机
  tasks:
    - name: 显示发行版（仅 RHEL 系）
      ansible.builtin.debug:
        msg: "{{ ansible_facts['os_family'] }}"
      when: ansible_facts['os_family'] == 'RedHat'

    - name: 找到待下发的配置文件
      ansible.builtin.set_fact:
        conf_files: "{{ query('fileglob', 'files/*.conf') }}"

    - name: 断言至少有一个配置文件
      ansible.builtin.assert:
        that: conf_files | length > 0
        fail_msg: "files/ 下没有 .conf 文件，检查打包"

    - name: 下发所有配置
      ansible.builtin.copy:
        src: "{{ item }}"
        dest: "/etc/{{ item | basename }}"
        mode: "0644"
      loop: "{{ conf_files }}"
      loop_control:
        label: "{{ item | basename }}"   # 日志只打文件名，不刷整个路径
```

<p class="ref">出处：06 §1.1、§2.2、§2.4、05 §7.3、09 §4.2 第 16 条</p>

</details>

**E3.**

```yaml
- hosts: k8s_master
  become: true
  tasks:
    - name: 设置内核参数
      ansible.builtin.shell: echo 'net.ipv4.ip_forward = 1' >> /etc/sysctl.conf

    - name: 加载参数
      ansible.builtin.command: sysctl -p

    - name: 关闭 swap
      ansible.builtin.command: swapoff -a

    - name: 修改 fstab
      ansible.builtin.lineinfile:
        path: /etc/fstab
        regexp: 'swap'
        line: '# swap disabled by ansible'
```

<details class="ans"><summary>查看答案解析</summary>

**问题清单（5 处）：**

1. <span class="wrong">`shell: echo ... >>`</span>：① 不幂等，跑 N 次追加 N 行 ② 用 shell 干模块能干的活。应该用 `ansible.posix.sysctl`。
2. <span class="wrong">`command: sysctl -p`</span>：多余（`sysctl` 模块自带 `reload`），且不幂等（每次 changed）。
3. <span class="wrong">`command: swapoff -a`</span>：不持久！重启后 swap 又回来了。EX294 判分点就是「重启后依然生效」，必须同时改 fstab。
4. <span class="wrong">`lineinfile` 的 `regexp: 'swap'`</span>：会**删掉所有含 swap 的行**只留你给的那一行注释——语义完全错了（见 A25）。改 fstab 注释行应该用 `replace` 或精确 regexp + `state: absent`。
5. <span class="wrong">缺 `changed_when` / 缺幂等收口</span>：所有 command/shell 都在无意义报 changed。

修正版（K8s 节点前置准备的正确姿势）：

```yaml
- hosts: k8s_master
  become: true
  tasks:
    - name: 开启 IP 转发（持久 + 立即生效）
      ansible.posix.sysctl:
        name: net.ipv4.ip_forward
        value: '1'
        sysctl_set: yes
        state: present
        reload: yes

    - name: 注释掉 fstab 里的 swap 行（持久）
      ansible.builtin.replace:
        path: /etc/fstab
        regexp: '^([^#].*?\sswap\s+.*)$'
        replace: '# \1'

    - name: 立即关闭 swap（幂等收口）
      ansible.builtin.command: swapoff -a
      when: ansible_facts['swaptotal_mb'] | default(0) > 0
      changed_when: true
```

（第三个任务用 `when` 判断「当前确实有 swap 在跑」，这样第二次运行时条件为假 → skipped → 整体幂等。）

<p class="ref">出处：03 §5、09 §3.5、§4.7、09 §5.2</p>

</details>

**E4.**

```yaml
- hosts: web
  tasks:
    - name: 创建用户
      ansible.builtin.user:
        name: "{{ item.name }}"
        groups: docker,wheel
        shell: /bin/bash
      loop: "{{ users }}"

    - name: 开放 8080 端口
      ansible.posix.firewalld:
        port: 8080/tcp
        permanent: yes
        state: enabled
```

<details class="ans"><summary>查看答案解析</summary>

**问题清单（4 处）：**

1. <span class="wrong">`groups` 没有 `append: yes`</span>：**最危险的一条**——`user` 模块的 `groups` 是「设置为这些组」而不是「追加」，用户会被**踢出所有其他附加组**（包括可能已有的 sudo 相关组）。必须写 `append: yes`。
2. <span class="wrong">缺 `become: true`</span>：创建用户需要 root，普通用户跑会 permission denied。
3. <span class="wrong">firewalld 只有 `permanent: yes`</span>：当前运行时不生效，考试直接失分 → 加 `immediate: yes`。
4. <span class="wrong">`users` 变量没有默认值</span>：未定义时整个 play 崩 → `loop: "{{ users | default([]) }}"`，或者前面加 `assert`。

修正版：

```yaml
- hosts: web
  become: true
  tasks:
    - name: 创建用户
      ansible.builtin.user:
        name: "{{ item.name }}"
        groups: docker,wheel
        append: yes                 # ✅ 关键
        shell: /bin/bash
        state: present
      loop: "{{ users | default([]) }}"
      loop_control:
        label: "{{ item.name }}"
      no_log: true                  # 用户列表含敏感信息时

    - name: 开放 8080 端口
      ansible.posix.firewalld:
        port: 8080/tcp
        permanent: yes              # 重启后生效
        immediate: yes              # 当前立刻生效
        state: enabled
```

<p class="ref">出处：09 §3.5、03 §4.5/§4.7、07 §5</p>

</details>

**E5.**

```yaml
- hosts: all
  tasks:
    - name: 按环境加载不同任务
      ansible.builtin.import_tasks: "{{ env }}.yml"
      loop:
        - dev
        - prod

    - name: 包含公共任务
      ansible.builtin.include_tasks: common.yml
      tags: base
```

<details class="ans"><summary>查看答案解析</summary>

**问题清单（3 处）：**

1. <span class="wrong">`import_tasks` 配 `loop`</span>：**非法**。静态导入不能用循环（playbook 加载时就要展开，无法按 item 展开）。要么改 `include_tasks`，要么去掉 loop。
2. <span class="wrong">`import_tasks` 的文件名用变量</span>：即使不配 loop 也是坑——变量在静态展开阶段可能还没有值，且 `--tags`/`--start-at-task` 行为怪异。文件名带变量**一律用 `include_tasks`**。
3. <span class="wrong">`include_tasks` + `tags` 不继承</span>：`tags: base` 只打在 include 这一行，`common.yml` 里的子任务**没有 base 标签**。用 `--tags base` 时子任务会被跳过。修法用 `apply`：

```yaml
- name: 包含公共任务
  ansible.builtin.include_tasks:
    file: common.yml
    apply:
      tags: base            # ✅ 标签下发到子任务
  tags: base                # include 这一行也要打，否则 --tags base 连这行都进不来
```

选择决策树：**要循环/变量文件名 → `include_tasks`；要 `--tags`、`--start-at-task` 精确定位子任务 → `import_tasks`**。拿不准就用 `include_tasks` + `apply`。

<p class="ref">出处：04 §5.1/§5.2/§5.3、09 §4.5</p>

</details>

**E6.**

```yaml
- hosts: all
  tasks:
    - name: 读取集群配置
      ansible.builtin.command: cat /opt/cluster.conf
      run_once: true
      register: cluster_conf
      changed_when: false

    - name: 所有主机使用配置
      ansible.builtin.debug:
        msg: "集群名：{{ cluster_conf.stdout }}"
```

<details class="ans"><summary>查看答案解析</summary>

**问题清单（2 处，但第 2 处会让一半主机直接失败）：**

1. <span class="wrong">`run_once` + `register` 的变量只在执行的那台主机上有</span>：第二个任务在**其他所有主机**上会报 `'cluster_conf' is undefined`。
2. <span class="wrong">没有指定 `delegate_to`</span>：`run_once` 默认在「第一台」执行，而「第一台」受 `--limit`、`order`、`serial` 影响，**不确定**。

修法一（推荐：显式 delegate + hostvars 读取）：

```yaml
- name: 读取集群配置（在控制节点执行）
  ansible.builtin.command: cat /opt/cluster.conf
  run_once: true
  delegate_to: localhost
  register: cluster_conf
  changed_when: false

- name: 所有主机使用配置
  ansible.builtin.debug:
    msg: "集群名：{{ hostvars['localhost'].cluster_conf.stdout }}"
```

修法二（不用 run_once，每台各读一次，简单可靠）：

```yaml
- name: 读取集群配置
  ansible.builtin.slurp: {src: /opt/cluster.conf}
  register: f
- set_fact: {cluster_conf: "{{ f.content | b64decode }}"}
```

（`slurp` 读的是**被控端**的文件，`lookup('file',...)` 读的是**控制端**的——这个区别也常考。）

<p class="ref">出处：04 §8.3、09 §4.6 第 52 条、05 §7.3</p>

</details>

**E7.**

```yaml
- hosts: db
  vars:
    db_password: "P@ssw0rd123"
  tasks:
    - name: 创建数据库用户
      community.postgresql.postgresql_user:
        name: app
        password: "{{ db_password }}"
      become: true
      become_user: postgres

    - name: 写入连接串
      ansible.builtin.copy:
        content: "postgresql://app:{{ db_password }}@db/app"
        dest: /etc/app/db.conf
        mode: "0644"
```

<details class="ans"><summary>查看答案解析</summary>

**问题清单（4 处）：**

1. <span class="wrong">密码明文写在 playbook 里</span>：会进 git、会进 CI 日志。必须用 vault：

```bash
ansible-vault encrypt_string 'P@ssw0rd123' --name 'vault_db_password'
```

```yaml
# group_vars/db/main.yml（明文）
db_password: "{{ vault_db_password }}"
# group_vars/db/vault.yml（密文）
vault_db_password: "P@ssw0rd123"
```

2. <span class="wrong">`become_user: postgres` 但缺 `become: true` 的配套语义</span>：这里虽然写了 `become: true`，但**顺序/位置**要注意——`become_user` 单独出现是无效的（`ansible-lint` 的 `partial-become` 规则）。本例写法本身没问题，真正的问题是下一条。
3. <span class="wrong">缺 `no_log: true`</span>：任务参数（含密码）会明文出现在输出和日志里。2.22+ 有 secret masking 兜底，但**跨版本安全的做法仍是显式 `no_log`**：

```yaml
    - name: 创建数据库用户
      community.postgresql.postgresql_user: {...}
      no_log: true
```

注意 `no_log` 的副作用：它会把**整个任务的输出**都藏掉（包括报错细节），排障时很痛苦——所以只打在真正敏感的任务上，别全局开。2.22 起可以用 `register_secret`/`mask_secrets` 做更精细的遮蔽。

4. <span class="wrong">`mode: "0644"` 太宽</span>：含密码的文件应该 `mode: "0600"` + 明确的 `owner`/`group`。

<p class="ref">出处：07 §4.5、§5.1、§5.3、09 §4.6 第 45 条</p>

</details>

**E8.**

```yaml
- hosts: web
  serial: 1
  max_fail_percentage: 25
  tasks:
    - block:
        - name: 更新代码
          ansible.builtin.git: {repo: "...", dest: /opt/app, version: main}
        - name: 重启服务
          ansible.builtin.systemd: {name: app, state: restarted}
        - name: 健康检查
          ansible.builtin.uri: {url: "http://localhost:8080/health"}
      rescue:
        - name: 回滚
          ansible.builtin.debug: {msg: "回滚 {{ inventory_hostname }}"}
```

<details class="ans"><summary>查看答案解析</summary>

**问题清单（4 处）：**

1. <span class="wrong">`serial: 1` 配 `max_fail_percentage: 25` 没意义</span>：`max_fail_percentage` 是**按批**计算的，每批只有 1 台时，1 台失败 = 100% > 25%，直接中止。要么把 serial 调大（如 `serial: ["1","5","20%"]` 做金丝雀），要么去掉百分比限制。
2. <span class="wrong">健康检查没有重试</span>：服务重启后端口不会立刻就绪，一次 `uri` 必然失败 → 误触发 rescue。必须 `register` + `until` + `retries` + `delay`。
3. <span class="wrong">rescue 里只 debug，没有真的回滚</span>：而且 rescue 执行后 play 会**继续**（除非显式 `fail`），失败的主机会被当成「已处理」。真实回滚 + 明确失败语义缺一不可。
4. <span class="wrong">没有 `force_handlers` / 没有失败即停策略</span>：滚动发布里一台失败应该停下来让人介入，而不是继续推下一台。

修正版（金丝雀 + 健康检查 + 真回滚）：

```yaml
- name: 滚动发布
  hosts: web
  serial: ["1", "5", "20%"]        # 金丝雀 → 小批 → 大批
  max_fail_percentage: 0           # 任一台失败立即中止
  force_handlers: true
  tasks:
    - name: 记录当前版本（用于回滚）
      ansible.builtin.command: git -C /opt/app rev-parse HEAD
      register: prev_version
      changed_when: false

    - block:
        - name: 更新代码
          ansible.builtin.git:
            repo: "https://git.example.com/app.git"
            dest: /opt/app
            version: main
          register: deploy

        - name: 重启服务
          ansible.builtin.systemd: {name: app, state: restarted, daemon_reload: yes}
          when: deploy.changed

        - name: 健康检查（带重试）
          ansible.builtin.uri: {url: "http://localhost:8080/health", status_code: 200}
          register: health
          until: health.status == 200
          retries: 12
          delay: 5
      rescue:
        - name: 回滚到上一版本
          ansible.builtin.git:
            repo: "https://git.example.com/app.git"
            dest: /opt/app
            version: "{{ prev_version.stdout }}"
            force: yes

        - name: 重启服务
          ansible.builtin.systemd: {name: app, state: restarted}

        - name: 回滚后仍然失败，明确中止
          ansible.builtin.fail:
            msg: "{{ inventory_hostname }} 发布失败且已回滚，中止滚动"
          when: ansible_failed_result is not defined or true
```

要点：`ansible_failed_task` / `ansible_failed_result` 这两个 magic 变量在 rescue 里能拿到失败的原始信息，用来判断「回滚了没」。`always` 块适合放「无论成败都要做的清理」。

<p class="ref">出处：06 §4、04 §8.2、09 §5.3</p>

</details>

---

## 6. F 卷 · EX294 实操题（6 题 × 10 分）

> **评分铁律**（每题都适用，占该题分数的 40%）：
> ① 连跑两次，第二次 `changed=0`；② `reboot` 后配置依然生效；③ 每个 play/task 都有 `name`；④ 用专用模块不用 shell；⑤ 提交前过 `--syntax-check` 和 `ansible-lint`。

### F1. 项目骨架（10 分）

**任务书**：在 `/home/devops/project` 下建立 Ansible 项目，要求：

1. `ansible.cfg`：inventory 指向 `inventory/hosts.yml`；remote_user 为 `devops`；开启 host key checking；`forks = 20`；开启 pipelining；日志写到 `./ansible.log`
2. `inventory/hosts.yml`：三台机器 `node1`(192.168.1.11)、`node2`(.12)、`node3`(.13)；组 `web` 含 node1/node2，组 `db` 含 node3；组 `web` 的变量 `http_port: 8080`，组 `db` 的变量 `db_port: 5432`；所有主机用 `ansible_connection: docker`（实验环境免 SSH）
3. 验证：`ansible-inventory --graph` 输出正确分组；`ansible all -m ping` 全绿

<details class="ans"><summary>查看答案解析</summary>

**评分点**：cfg 用了相对路径 inventory（8 分里最容易丢的是写成绝对路径导致换机器就崩）、`host_key_checking = True`（**考试环境要求开启，生产也推荐开启**，很多人习惯性写 False）、pipelining 与 `!requiretty` 的关系（能说出来加分）。

**参考答案**：

```ini
# ansible.cfg
[defaults]
inventory = ./inventory/hosts.yml
remote_user = devops
host_key_checking = True
forks = 20
log_path = ./ansible.log
stdout_callback = default
deprecation_warnings = True
interpreter_python = auto_silent
retry_files_enabled = False

[ssh_connection]
pipelining = True
ssh_args = -o ControlMaster=auto -o ControlPersist=600s -o ServerAliveInterval=30
control_path = ~/.ansible/cp/%%h-%%r
```

```yaml
# inventory/hosts.yml
all:
  vars:
    ansible_connection: docker
    ansible_python_interpreter: /usr/bin/python3
  children:
    web:
      hosts:
        node1: {ansible_host: 192.168.1.11}
        node2: {ansible_host: 192.168.1.12}
      vars:
        http_port: 8080
    db:
      hosts:
        node3: {ansible_host: 192.168.1.13}
      vars:
        db_port: 5432
```

```bash
# 验证
ansible-inventory --graph
ansible-inventory --host node1 --yaml
ansible all -m ping
ansible-config dump --only-changed     # 确认 cfg 真的被读到了
```

**加分项**：把敏感变量拆到 `inventory/group_vars/web/vault.yml`；用 `ansible-config init --disabled` 生成带注释的模板再裁剪。

<p class="ref">出处：01 §3.2、02 §3、02 §10</p>

</details>

### F2. SSH 密钥与免密 sudo（10 分）

**任务书**：以 `devops` 用户连接三台节点，要求：

1. 把控制节点的公钥分发到所有节点的 `devops` 用户
2. 配置 `devops` 用户**免密 sudo**（NOPASSWD），且配置**重启后依然存在**
3. 后续所有 playbook 用 `become: true` 无需输入密码

<details class="ans"><summary>查看答案解析</summary>

**评分点**：用 `authorized_key` 模块而不是 `shell: ssh-copy-id`（幂等）；sudoers 用 `copy` + `validate` 或 `lineinfile`，**必须带 `validate`**（sudoers 写错会把自己锁在门外，这是真实事故）；权限 `0440`。

**参考答案**：

```yaml
- name: 分发 SSH 密钥与配置免密 sudo
  hosts: all
  become: true
  vars:
    sudo_user: devops
  tasks:
    - name: 读取控制节点公钥（lookup 在控制端执行）
      ansible.builtin.set_fact:
        ctrl_pubkey: "{{ lookup('file', '~/.ssh/id_ed25519.pub') }}"
      run_once: true
      delegate_to: localhost
      become: false

    - name: 分发公钥到 {{ sudo_user }}
      ansible.posix.authorized_key:
        user: "{{ sudo_user }}"
        key: "{{ hostvars['localhost'].ctrl_pubkey }}"
        state: present
        exclusive: no

    - name: 配置免密 sudo（带语法校验）
      ansible.builtin.copy:
        dest: /etc/sudoers.d/90-{{ sudo_user }}
        owner: root
        group: root
        mode: "0440"
        validate: 'visudo -cf %s'        # ← 关键：写坏就直接失败，不会锁死系统
        content: |
          # Managed by Ansible
          {{ sudo_user }} ALL=(ALL) NOPASSWD: ALL
          Defaults:{{ sudo_user }} !requiretty

    - name: 验证免密 sudo 生效
      ansible.builtin.command: sudo -n true
      changed_when: false
```

**踩坑提示**：

- `!requiretty` 是给 pipelining 用的，一起写上省得后面排查
- `exclusive: no`（默认）表示追加而不覆盖已有 key
- 若被控端连 `python3` 都没有，第一步只能用 `raw` 模块：`ansible all -m raw -a 'dnf install -y python3'`

<p class="ref">出处：08 §2、§3.3、09 §3.7、§5.1</p>

</details>

### F3. Vault + Template + Handler（10 分）

**任务书**：

1. 用 vault 加密保存数据库密码 `S3cr3t#2026`，明文 playbook 里只能看到间接引用
2. 用 Jinja2 模板下发 `/etc/app/config.yml`，内容包含：主机名、所属组列表、`http_port`（来自组变量）、数据库连接串（含 vault 密码）
3. 模板里用**循环**输出 web 组所有主机的 IP（upstream 列表）
4. 配置变更后重启 `app` 服务（用 handler），且 `--tags config` 运行时 handler 也要生效
5. 敏感任务不得在输出里泄露密码

<details class="ans"><summary>查看答案解析</summary>

**评分点**：vault 分层（明文引用 + 密文值）；模板里 `groups` / `hostvars` 的正确用法；handler 名字对齐 + `tags: always`；`no_log: true`；文件权限。

**参考答案**：

```bash
# ① 生成 vault 变量（贴进 group_vars/all/vault.yml）
ansible-vault encrypt_string 'S3cr3t#2026' --name 'vault_db_password'
```

```yaml
# group_vars/all/main.yml（明文，可 review）
db_user: app
db_password: "{{ vault_db_password }}"
app_port: "{{ http_port | default(8080) }}"

# group_vars/all/vault.yml（密文，$ANSIBLE_VAULT;1.1;AES256 开头）
```

```jinja
{# templates/config.yml.j2 #}
# Managed by Ansible - DO NOT EDIT
hostname: {{ inventory_hostname }}
groups: {{ group_names | join(', ') }}
listen_port: {{ app_port }}

database:
  url: postgresql://{{ db_user }}@{{ groups['db'][0] }}:{{ db_port }}/appdb

upstream:
{% for h in groups['web'] %}
  - {{ hostvars[h]['ansible_host'] | default(h) }}:{{ hostvars[h]['app_port'] | default(app_port) }}
{% endfor %}
```

```yaml
- name: 下发应用配置
  hosts: web
  become: true
  tasks:
    - name: 确保配置目录存在
      ansible.builtin.file:
        path: /etc/app
        state: directory
        owner: app
        group: app
        mode: "0750"

    - name: 下发 config.yml
      ansible.builtin.template:
        src: config.yml.j2
        dest: /etc/app/config.yml
        owner: app
        group: app
        mode: "0640"
        validate: 'python3 -c "import yaml,sys; yaml.safe_load(open(sys.argv[1]))" %s'
      notify: app: restart
      no_log: true              # 渲染结果含密码，不要打进日志
      tags: [config, always]

  handlers:
    - name: app: restart
      ansible.builtin.systemd_service:
        name: app
        state: restarted
        daemon_reload: yes
      tags: always              # ✅ 防住 --tags config 过滤掉 handler
```

```bash
# 运行
ansible-playbook site.yml --ask-vault-pass
ansible-playbook site.yml --vault-password-file ~/.vault_pass   # CI 场景
ansible-playbook site.yml --tags config                         # handler 依然会执行
```

**加分项**：用 Vault ID 区分环境（`--vault-id dev@prompt` / `prod@prompt`）；2.22+ 用 `| register_secret` 精细遮蔽而不是整个任务 `no_log`；模板里加 `# {{ ansible_date_time.iso8601 }}` 之类的生成时间（**注意：这会让模板每次都 changed，破坏幂等，考试别加**）。

<p class="ref">出处：07 §4.5、§5、05 §6.2、04 §4.2</p>

</details>

### F4. 用户与权限（10 分）

**任务书**：在 web 组主机上：

1. 创建组 `deploy`（gid 2000）
2. 创建三个用户 `alice`/`bob`/`carol`，uid 分别 2001/2002/2003，附加组 `deploy`，shell `/bin/bash`，**不能移除他们已有的其他组**
3. `alice` 额外获得免密 sudo
4. 为每个用户创建 `~/.ssh` 并设置正确权限
5. 所有操作幂等，重启后依然有效

<details class="ans"><summary>查看答案解析</summary>

**评分点**：`loop` + `loop_control.label`；`append: yes`（**最容易丢的 3 分**）；`~/.ssh` 权限 0700；sudoers 带 `validate`；用 `user`/`group` 模块而不是 `shell: useradd`。

**参考答案**：

```yaml
- name: 用户与权限管理
  hosts: web
  become: true
  vars:
    app_users:
      - {name: alice, uid: 2001, sudo: true}
      - {name: bob,   uid: 2002, sudo: false}
      - {name: carol, uid: 2003, sudo: false}
  tasks:
    - name: 创建 deploy 组
      ansible.builtin.group:
        name: deploy
        gid: 2000
        state: present

    - name: 创建用户
      ansible.builtin.user:
        name: "{{ item.name }}"
        uid: "{{ item.uid }}"
        groups: deploy
        append: yes                 # ✅ 不 append 会把用户踢出其他组
        shell: /bin/bash
        create_home: yes
        state: present
      loop: "{{ app_users }}"
      loop_control:
        label: "{{ item.name }} (uid={{ item.uid }})"

    - name: 确保 ~/.ssh 存在且权限正确
      ansible.builtin.file:
        path: "/home/{{ item.name }}/.ssh"
        state: directory
        owner: "{{ item.name }}"
        group: "{{ item.name }}"
        mode: "0700"
      loop: "{{ app_users }}"
      loop_control: {label: "{{ item.name }}"}

    - name: 为 alice 配置免密 sudo
      ansible.builtin.copy:
        dest: /etc/sudoers.d/90-alice
        mode: "0440"
        owner: root
        group: root
        validate: 'visudo -cf %s'
        content: |
          # Managed by Ansible
          alice ALL=(ALL) NOPASSWD: ALL
      when: item.sudo | default(false)
      loop: "{{ app_users }}"
      loop_control: {label: "{{ item.name }}"}

    - name: 校验结果
      ansible.builtin.command: "id {{ item.name }}"
      loop: "{{ app_users }}"
      loop_control: {label: "{{ item.name }}"}
      register: id_out
      changed_when: false
      failed_when: id_out.rc != 0

    - name: 显示用户信息
      ansible.builtin.debug:
        msg: "{{ item.stdout }}"
      loop: "{{ id_out.results }}"
      loop_control: {label: "{{ item.item.name }}"}
```

**注意最后两段**：`register` 在 loop 下产生的是 `results` **列表**，每项要 `.item` 才能拿回原始循环变量（`item.item.name`）。这是循环 + register 组合的经典考点。

<p class="ref">出处：03 §4.5、06 §2.4、09 §3.5</p>

</details>

### F5. 滚动发布与错误处理（10 分）

**任务书**：对 web 组（假设 6 台）做滚动发布：

1. 金丝雀策略：先 1 台，再 2 台，之后每批 50%
2. 每台：拉取代码 → 重启服务 → 健康检查（最多等 60 秒）
3. 健康检查失败：自动回滚到发布前版本并重启，然后**中止整个发布**
4. 发布前检查磁盘空间，剩余不足 1GB 直接失败
5. 任一批次失败，已改配置的主机要把服务重启到一致状态

<details class="ans"><summary>查看答案解析</summary>

**评分点**：`serial: ["1","2","50%"]`；`block/rescue`；`until`+`retries`+`delay`（60 秒 = `retries: 12` × `delay: 5`）；`force_handlers: true`；`max_fail_percentage: 0`；发布前 `assert`。

**参考答案**：

```yaml
- name: 滚动发布
  hosts: web
  become: true
  serial: ["1", "2", "50%"]      # 金丝雀 → 小批 → 半批
  max_fail_percentage: 0         # 任一台失败即中止
  force_handlers: true           # 失败时仍 flush handler，保证已改配置的主机状态一致
  vars:
    app_repo: https://git.example.com/app.git
    app_dir: /opt/app
    min_free_mb: 1024
  tasks:
    - name: 前置检查 - 磁盘空间
      ansible.builtin.assert:
        that:
          - ansible_facts['mounts'] | selectattr('mount','equalto','/') | map(attribute='size_available') | first | int > (min_free_mb * 1024 * 1024)
        fail_msg: "/ 剩余空间不足 {{ min_free_mb }}MB，中止发布"
        success_msg: "磁盘空间检查通过"

    - name: 记录发布前版本
      ansible.builtin.command: git -C {{ app_dir }} rev-parse HEAD
      register: prev
      changed_when: false
      failed_when: prev.rc != 0

    - block:
        - name: 拉取最新代码
          ansible.builtin.git:
            repo: "{{ app_repo }}"
            dest: "{{ app_dir }}"
            version: main
            force: yes
          register: deploy

        - name: 重启服务
          ansible.builtin.systemd_service:
            name: app
            state: restarted
            daemon_reload: yes
          when: deploy.changed

        - name: 健康检查（最多 60 秒）
          ansible.builtin.uri:
            url: "http://localhost:8080/health"
            status_code: 200
          register: health
          until: health.status == 200
          retries: 12
          delay: 5

      rescue:
        - name: 回滚代码
          ansible.builtin.git:
            repo: "{{ app_repo }}"
            dest: "{{ app_dir }}"
            version: "{{ prev.stdout }}"
            force: yes

        - name: 重启服务（回滚后）
          ansible.builtin.systemd_service: {name: app, state: restarted}

        - name: 报告失败并中止整个 play
          ansible.builtin.fail:
            msg: >-
              {{ inventory_hostname }} 发布失败，已回滚到 {{ prev.stdout[:8] }}。
              失败任务：{{ ansible_failed_task.name }}；
              原因：{{ ansible_failed_result.msg | default('见上一条') }}

      always:
        - name: 记录发布结果（审计）
          ansible.builtin.debug:
            msg: "{{ inventory_hostname }}: prev={{ prev.stdout[:8] }} health={{ health.status | default('N/A') }}"
```

**关键点解释**：

- `rescue` 里如果不 `fail`，play 会**继续跑下一批**——发布失败却继续推是事故，所以必须显式失败
- `ansible_failed_task` / `ansible_failed_result` 只在 rescue 块内可用，用来定位「哪一步挂了」
- `always` 块无论成败都执行，适合审计/清理
- `serial` + handler：handler 在**每批结束时** flush，不是整个 play 结束

<p class="ref">出处：06 §4、§9.3、04 §8.2、09 §5.3</p>

</details>

### F6. Role 与 Collection（10 分）

**任务书**：

1. 用 `ansible-galaxy init` 创建 role `myrole/nginx`，实现：安装 nginx → 用模板下发配置（含 `nginx_port` 变量，默认 80）→ handler 重启 → 防火墙放行该端口 → 开机自启
2. `nginx_port` 必须能被 play 覆盖（放对目录）
3. 从 Galaxy 安装 `ansible.posix` collection 并在 playbook 中用 **FQCN** 调用其模块
4. 用 `requirements.yml` 钉住 collection 版本
5. 用 `ansible-navigator` 跑通整个 playbook 并生成 artifact

<details class="ans"><summary>查看答案解析</summary>

**评分点**：role 目录结构正确（`tasks/main.yml` 必需）；默认值放 `defaults/main.yml`（不是 `vars/`）；FQCN 写法；`requirements.yml` 带版本；navigator 命令。

**参考答案**：

```bash
mkdir -p myrole && cd myrole
ansible-galaxy init nginx
# 生成 nginx/{tasks,handlers,defaults,vars,meta,files,templates,tests}/
```

```yaml
# nginx/defaults/main.yml   ← 第 2 级，可被 play/环境覆盖
nginx_port: 80
nginx_worker_connections: 1024
nginx_server_name: "_"

# nginx/handlers/main.yml
- name: nginx: restart
  ansible.builtin.systemd_service:
    name: nginx
    state: restarted
    daemon_reload: yes
  tags: always

# nginx/tasks/main.yml
- name: 安装 nginx
  ansible.builtin.package:
    name: nginx
    state: present

- name: 下发配置
  ansible.builtin.template:
    src: nginx.conf.j2          # 自动到 templates/ 找，.j2 可省略
    dest: /etc/nginx/nginx.conf
    owner: root
    group: root
    mode: "0644"
    validate: 'nginx -t -c %s'
  notify: nginx: restart

- name: 放行端口（持久 + 立即）
  ansible.posix.firewalld:      # ← FQCN，来自 collection
    port: "{{ nginx_port }}/tcp"
    permanent: yes
    immediate: yes
    state: enabled

- name: 开机自启并运行
  ansible.builtin.systemd_service:
    name: nginx
    enabled: yes
    state: started

# nginx/meta/main.yml
galaxy_info:
  role_name: nginx
  namespace: myrole
  author: devops
  license: MIT
  min_ansible_version: "2.16"
  platforms:
    - name: EL
      versions: ["9"]
dependencies: []
```

```yaml
# requirements.yml（钉版本，生产必备）
collections:
  - name: ansible.posix
    version: ">=1.5.0,<2.0.0"
roles: []
```

```yaml
# site.yml
- name: 部署 nginx
  hosts: web
  become: true
  roles:
    - role: myrole.nginx
      vars:
        nginx_port: 8080          # 第 20 级 role 参数，能覆盖 defaults 和 role vars
```

```bash
# 安装依赖
ansible-galaxy collection install -r requirements.yml
ansible-galaxy collection list | grep posix

# 静态检查
ansible-playbook site.yml --syntax-check
ansible-lint site.yml

# 用 navigator 跑（考试要求）
ansible-navigator run site.yml --pae false
ansible-navigator run site.yml                    # 生成 artifact json
ansible-navigator replay nginx-artifact-*.json    # 回放
ansible-navigator inventory -i inventory/hosts.yml
ansible-navigator doc ansible.posix.firewalld --mode stdout
```

**为什么用 FQCN**：`firewalld` 这种短名在 `ansible.builtin` 和 collection 里可能同时存在，短名解析依赖 `collections:` 关键字和搜索路径，**FQCN（`namespace.collection.module`）永远无歧义**，也是 `ansible-lint` 的推荐规则。

<p class="ref">出处：07 §1、§2.3、§3.3、09 §3.3</p>

</details>

---

## 7. G 卷 · 面试问答（10 题 × 5 分）

> 答题要求：**结论先行 → 关键机制 → 一个具体例子/踩坑**。不要背概念清单。

**G1.** 描述一次 `ansible web -m copy -a "src=x dest=/tmp/x"` 从敲回车到任务完成，中间发生了什么。

<details class="ans"><summary>查看答案解析</summary>

**答题骨架（五步）**：

1. **解析配置与清单**：按 `$ANSIBLE_CONFIG → ./ansible.cfg → ~/.ansible.cfg → /etc/ansible/ansible.cfg` 找配置（先找到先用，不合并）；加载 inventory，用 pattern `web` 匹配出目标主机列表。
2. **准备模块**：把 `copy` 模块的 Python 代码 + 你传的参数（JSON）+ `module_utils` 依赖打包成一个**自包含的临时 Python 文件**。
3. **建立连接并传输**：按 `forks`（默认 5）并发，通过 connection 插件（默认 `ssh`）连上每台主机；开了 `pipelining` 就直接通过 SSH 管道喂给远端解释器，否则先 SFTP/SCP 写到远端临时目录（`~/.ansible/tmp/`）。需要提权时通过 become 插件包一层 `sudo`。
4. **在被控端执行**：用**被控端自己的 Python**（`ansible_python_interpreter`）跑那个临时文件。`copy` 这类文件模块会先比对（checksum/mtime/权限）判断是否需要变更 → 决定 `changed` 还是 `ok`。**模板渲染、lookup 这类发生在控制端**（action plugin 阶段），不在这里。
5. **返回并清理**：模块把结果打成**一行 JSON** 从 stdout 返回，控制端解析、交给 callback 插件渲染输出（`ok`/`changed`/`failed`），删除远端临时文件，最后汇总 `PLAY RECAP`。

**加分点**：

- 被控端**不需要装 Ansible**，只要有 Python（Windows 是 PowerShell）+ SSH
- 这是 **push 模型**，所以控制节点必须能主动连到所有被控节点（这也是它不适合「被控端在 NAT 后面」场景的原因）
- 想看全过程：`-vvvv` 能看到完整 SSH 命令、模块传输和原始 JSON 返回
- 排障时保留现场：`ANSIBLE_KEEP_REMOTE_FILES=1`

<p class="ref">出处：01 §1.2、§1.3、08 §7、10 §1.1</p>

</details>

**G2.** 你怎么保证一个 playbook 是幂等的？举例说明你踩过的坑。

<details class="ans"><summary>查看答案解析</summary>

**答题骨架**：

**定义**：同一 playbook 在已达期望状态的机器上重复运行，**不产生任何变更**（`changed=0`），且结果与运行一次相同。

**七条设计原则**：

1. **用专用模块，不用 `shell`/`command`**——模块内建状态比对（`yum`/`user`/`file`/`sysctl`/`firewalld`）
2. **必须用 command/shell 时收口**：`creates:` / `removes:` / `changed_when: false`（只读命令）/ `changed_when: "'xxx' in result.stdout"`（按输出判定）
3. **`state: present` 而不是 `latest`**，版本钉死
4. **配置变更 → 服务重启用 handler**（只在 changed 时触发），不要在 task 里直接 restart
5. **模板不要放时间戳/随机数**（`{{ now() }}`、`{{ 99999 | random }}` 会让每次渲染都不同 → 永远 changed）
6. **多行内容用 `blockinfile`/`replace`，不用 `lineinfile` 硬怼**（后者会删多余匹配行）
7. **`file: state: touch` 换成 `copy: {content: "", force: no}`**

**验证方法**：连跑两次看 `changed`；`--check --diff` 看预期变更是否只有该改的部分；CI 里跑幂等性测试（molecule 的 idempotence 场景）。

**踩坑例子（挑一个讲）**：

> 我在 K8s 节点初始化 playbook 里用 `shell: echo 'vm.max_map_count=262144' >> /etc/sysctl.conf`，跑一次没事，配 Ansible Tower 定时巡检后，`/etc/sysctl.conf` 一周被追加了 168 行同样的内容。换成 `ansible.posix.sysctl` 模块后问题消失——它自带「查 → 有就跳过 → 没有才加」的逻辑，而且 `sysctl_set: yes` 保证立即生效。

<p class="ref">出处：06 §7、03 §5、09 §4.7</p>

</details>

**G3.** Ansible 的变量优先级说前 5 名，并说明「为什么 role 里的变量改不动」。

<details class="ans"><summary>查看答案解析</summary>

**答题骨架**：

**从高到低前 5 名**：

1. **extra vars**（`-e` / `--extra-vars`）——永远赢，无法被覆盖
2. **include 参数**（`include_tasks: {file: x, vars: {...}}`）
3. **role 参数**（`roles: [{role: x, vars: {...}}]`）
4. **`register` / `set_fact`**（第 19 级，高于 play vars，会「粘住」）
5. **`include_vars`**

（再往下：task vars → block vars → **role vars（15）** → vars_files → vars_prompt → **play vars（12）** → facts → host_vars → group_vars → **role defaults（2，最低）**）

**为什么 role 变量改不动**：

因为 **role vars 是第 15 级，play vars 只有第 12 级**。在 play 里写 `vars: {nginx_port: 8080}` 想覆盖 role 的 `vars/main.yml`，是**覆盖不了**的，而且**不报错**，静默用 role 的值。

**三个正解**：

```yaml
roles:
  - role: nginx
    vars: {nginx_port: 8080}      # ✅ role 参数，第 20 级
```

或者 `-e nginx_port=8080`（第 22 级）；或者从设计上修——**role 作者应该把可调参数放 `defaults/main.yml`（第 2 级）**，这样任何一层都能覆盖。看到 role 把可调参数放 `vars/main.yml` 就知道它没打算让你改。

**加分点**：`group_vars` 在 playbook 目录和 inventory 目录各有一份时，**playbook 目录的赢**；同级多处定义时加载顺序不稳定，官方要求「一个变量只在一处定义」。

<p class="ref">出处：05 §2、§2.1</p>

</details>

**G4.** `include_tasks` 和 `import_tasks` 怎么选？各自有什么坑？

<details class="ans"><summary>查看答案解析</summary>

**答题骨架**：

| 维度 | `import_*`（静态） | `include_*`（动态） |
|---|---|---|
| 解析时机 | playbook 加载时展开 | 运行到那一行才加载 |
| 能配 `loop` | ❌ | ✅ |
| 文件名用变量 | ⚠️ 行为怪异 | ✅ |
| `when` 语义 | **下发到子文件每个任务** | **只判定 include 这一行**（为假则整个文件不加载） |
| `tags` 继承 | ✅ 自动继承到子任务 | ❌ 不继承，需 `apply: {tags: [...]}` |
| `--tags` / `--start-at-task` 定位子任务 | ✅ 可以 | ❌ 不行 |
| `--list-tasks` 能看到子任务 | ✅ | ❌（只显示 include 那一行） |

**选择原则**：

- 文件名固定、想被 `--tags`/`--start-at-task` 精确控制、想让 `--list-tasks` 展示细节 → **`import_tasks`**
- 需要循环、文件名带变量、按 OS 分支加载不同文件 → **`include_tasks`**
- 拿不准 → `include_tasks` + `apply`（补上 tags/become 的继承）

**三个真实坑**：

1. `import_tasks` 配 `loop` 直接不合法（静态展开做不到）
2. `include_tasks` 忘写 `apply`，`--tags config` 时子任务全被跳过，看起来「任务没执行」却毫无报错
3. `when` 写在 `include_tasks` 上时，`--check` 模式下无法预知子文件内容，`--list-tasks` 也看不到，排查困难

role 版本同理：`include_role` 默认 `public: false`（变量不外泄），`import_role`/`roles:` 默认 `public: true`。

<p class="ref">出处：04 §5、06 §1.3、07 §1.4</p>

</details>

**G5.** 1000+ 台机器，Ansible 跑得越来越慢，你怎么优化？

<details class="ans"><summary>查看答案解析</summary>

**答题骨架（按收益从大到小，分层说）**：

**① 代码层（收益最大，最常被忽视）**

- 减少任务数：1000 次 `copy` 循环 → 1 次 `synchronize`（rsync）或打 tar 包 + `unarchive`
- 合并同类操作：100 个 `command: test -f x` → 1 个 `find`/`stat`
- `become` 放 play 级而不是每个 task
- 避免深层嵌套变量和大量 `hostvars` 交叉引用，提前 `set_fact` 一次

**② 连接层**

```ini
forks = 50~100                  # 默认才 5
[ssh_connection]
pipelining = True               # 省一次 SSH 往返 + 磁盘写（需 sudoers !requiretty）
ssh_args = -o ControlMaster=auto -o ControlPersist=600s -o ServerAliveInterval=30
control_path = ~/.ansible/cp/%%h-%%r    # 防 104 字符上限
```

**③ Facts 层**

- 不需要 facts 的 play 直接 `gather_facts: false`（省 1–5 秒/主机，1000 台就是几十分钟）
- `gather_subset: ['!all','min','network']` 只收必要项
- `gathering = smart` + `fact_caching = jsonfile/redis` + `fact_caching_timeout`
- 静态信息（机架、角色标签）写进 inventory 变量，别当 facts 收集

**④ 执行层**

- `strategy: free`（任务间无依赖时，不等齐）
- `throttle: N` 保护下游（API 限速、数据库）
- 慢任务用 `async` + `poll: 0` 甩后台
- `serial` 只用于滚动发布，不要当性能手段

**⑤ 架构层**

- 分组 + **多控制节点**并行（每个控制节点管一片）
- 上 **AAP/Controller 的 execution node** 做横向扩展
- 或用 **Mitogen** 第三方加速器（把「传模块文件」换成「常驻 Python 进程」，实测 2–5 倍提升，但要注意版本兼容与维护状态）

**⑥ 测量先行**

```ini
callback_whitelist = profile_tasks, timer    # 2.x 写法；新版用 callbacks_enabled
```

`profile_tasks` 会打出每个任务的耗时排序——**先测再优化，别凭感觉**。

<p class="ref">出处：08 §6.1–6.7</p>

</details>

**G6.** Ansible 里怎么管理敏感信息？说说你知道的所有层次。

<details class="ans"><summary>查看答案解析</summary>

**答题骨架（存储 → 传输 → 输出 → 流程）**：

**① 存储：Vault 分层**

```bash
ansible-vault encrypt_string 'P@ss' --name 'vault_db_password'
```

```yaml
# group_vars/prod/main.yml（明文，可 review、可 diff）
db_password: "{{ vault_db_password }}"
# group_vars/prod/vault.yml（密文，提交 git）
vault_db_password: "P@ss"
```

多环境用 **Vault ID**：`ansible-vault create --vault-id prod@prompt`，运行时 `--vault-id prod@~/.vault_pass_prod`。密码文件 `chmod 600`，定期 `ansible-vault rekey`。

**② 输出：`no_log`**

```yaml
- name: 创建数据库用户
  community.postgresql.postgresql_user: {...}
  no_log: true          # task 级；也能写在 play 级或 cfg 全局（不推荐全局，排障会瞎）
```

副作用：**整个任务的输出都被藏掉**，包括报错细节，排障极其痛苦。所以只打在真正敏感的任务上。

**③ core 2.22+：Secret Masking（更精细）**

新机制会**注册已知密钥值**，在所有输出边界（屏幕、日志、callback、模块日志）统一替换成 `$REDACTED$`：

```yaml
- set_fact:
    token: "{{ raw_token | ansible.builtin.register_secret }}"
- debug:
    msg: "{{ conn_str | ansible.builtin.mask_secrets }}"
```

自动注册为 secret 的来源：`--ask-pass`/`--ask-become-pass`/`--ask-vault-pass` 的输入、`vars_prompt` 里 `private: true`、插件声明 `secret: true` 的配置、`no_log: true` 的参数值。

变化点：`no_log` 不再产生 `VALUE_SPECIFIED_IN_NO_LOG_PARAMETER` 占位符（**真实值留在 result 里**，只在输出时遮蔽）；`debug` 模块**任何 verbosity 都无法显示**已注册的 secret；callback 拿到的是遮蔽后的值（**数字型 secret 会变成字符串 `$REDACTED$`**，类型都变了）。

**④ 传输与流程**

- CI 里密码从 Vault/KMS/GitHub Secrets 动态取，任务结束删临时文件
- pre-commit 跑 `gitleaks`/`detect-secrets` 拦截误提交
- 集中执行用 AAP/Controller，credential 不下发到执行者
- ⚠️ **网络设备的 `persistent_log_messages` 不在遮蔽范围内**（`ansible-connection` 进程拿不到控制节点的 secret 注册表），检查 `~/.ansible/pc/` 下的日志

**⑤ 弃用计划**：`heuristic_log_sanitize()`、`remove_values()`/`sanitize_keys()`、`run_cmd()` 的 `live` 参数都在 **2.25** 移除。

<p class="ref">出处：07 §4、§5.1–5.4</p>

</details>

**G7.** Role 和 Collection 有什么区别？什么时候该写自己的 Collection？

<details class="ans"><summary>查看答案解析</summary>

**答题骨架**：

**本质区别**：

| | Role | Collection |
|---|---|---|
| 粒度 | **一个功能单元**（部署 nginx、初始化节点） | **一个内容包**，可含 roles + modules + plugins + docs |
| 分发 | Galaxy role / git / tar | Galaxy collection / Automation Hub / git |
| 命名 | `namespace.role_name` | `namespace.collection`，内部用 **FQCN** `ns.coll.module` |
| 版本 | `requirements.yml` 里钉 | `requirements.yml` + `galaxy.yml`，语义化版本 |
| 内容 | tasks/handlers/defaults/vars/templates/files/meta | `plugins/`（modules、filter、lookup、inventory、callback、connection...）、`roles/`、`playbooks/`、`docs/`、`meta/runtime.yml` |

**为什么 2.10 之后主推 collection**：Ansible 拆分成「引擎 + collections」后，**所有非 builtin 的内容都走 collection 分发**（`community.general` 就是几千个模块的集合）。role 无法承载自定义模块/插件的分发，collection 可以。

**什么时候写自己的 collection**：

1. 有**自定义模块/插件**要跨项目复用（role 的 `library/` 只在该 role 内可见）
2. 想把一组 roles + 模块 + 文档作为**一个带版本的产品**发布给多个团队
3. 要提交到 Ansible 社区包（必须走 collection）
4. 内部有统一的 filter/test/lookup 工具集

**只是复用几个任务模板 → 写 role 就够了，别过度设计。**

**加分点**：

- `meta/runtime.yml` 做**重定向与弃用**（模块改名后老名字仍可用）
- collection 里改代码要写 **changelog fragments**（`changelogs/fragments/*.yml`），否则 `ansible-test sanity` 报错
- play 级 `collections:` 关键字可以让短名生效，但**生产代码建议一律写 FQCN**（无歧义、lint 友好）
- 测试体系：`ansible-test sanity`（规范）/ `units`（单元）/ `integration`（集成，可用 targets + aliases）

<p class="ref">出处：07 §1、§2、10 §7、§8</p>

</details>

**G8.** 团队要从 core 2.17 升到 2.22，你怎么做？

<details class="ans"><summary>查看答案解析</summary>

**答题骨架**：

**先说风险**：2.17 → 2.22 跨了**两个分水岭**——2.19 的模板引擎重写（Data Tagging + native Jinja2 + 条件必须布尔 + 移除多趟模板化）和 2.20 的控制节点 Python 3.12+ 门槛。这不是小版本升级，是**破坏性升级**。而且 Ansible **没有 LTS**，2.17 早已 EOL（2.19 也在 2026-11 EOL），不升没有安全修复。

**升级 SOP（照做，别跳步）**：

1. **盘现状**：`ansible --version`、`ansible-galaxy collection list`、`pip freeze | grep -i ansible`，记录当前 core 版本、社区包版本、所有 collection 版本、控制节点 Python 版本
2. **查环境门槛**：2.22 控制节点要 Python **3.13–3.15**，被控端 **3.9–3.15**。RHEL8 跳板机大概率要装新 Python 或改 venv/pipx
3. **读 porting guide**：2.18 / 2.19 / 2.20 / 2.21 / 2.22 五份都要读，重点是 2.19（模板）和 2.22（secret masking）
4. **隔离环境验证**：venv 里装目标版本，**别在生产控制节点上直接 `pip install -U`**
5. **跑静态检查**：`ansible-playbook --syntax-check` 全量 + `ansible-lint`（新版本会报出 2.19 不兼容的写法）
6. **扫高危模式**（grep 一遍代码库）：
   - `when: "{{ ... }}"`（双重模板化）
   - `when: <字符串变量>`（2.19+ 需 `| bool`）
   - `| replace(...)` 作用在列表上（不再自动往返）
   - 依赖 undefined 渲染成空串的模板（2.19+ 变 `None`）
   - `range()` 直接返回（需 `| list`）
   - `transport = smart`（2.20 已移除）
   - `ansible_os_family` 这类注入变量（2.24 起失效，顺手改成 `ansible_facts['os_family']`）
7. **分级灰度**：先在 dev 环境跑全量 → staging → 生产用 `--limit` 挑 1–2 台金丝雀 → 分批推
8. **回归验证幂等**：升级后连跑两次，`changed` 必须还是 0（模板变更最容易在这里暴露）
9. **钉版本**：`requirements.yml` 固定 collection 版本，`requirements.txt` 固定 `ansible-core==2.22.x`，CI 里锁死
10. **回滚预案**：venv 切换/容器镜像 tag 回退，保留旧版本环境至少一个迭代周期

**过渡开关**（只在排障期用，将来都会移除）：`allow_broken_conditionals`、`_ANSIBLE_TEMPLAR_UNTRUSTED_TEMPLATE_BEHAVIOR`。

**加分点**：升级不只是 core，**collections 也要一起升**（`ansible-galaxy collection install -r requirements.yml --force`），而且 collection 有自己的兼容性声明（`meta/runtime.yml` 的 `requires_ansible`）。

<p class="ref">出处：09 §2、§2.6、05 §8.4、00 §0</p>

</details>

**G9.** `--check` 模式有什么局限？哪些场景下它会给出错误结论？

<details class="ans"><summary>查看答案解析</summary>

**答题骨架**：

**check 模式的原理**：模块收到 `check_mode=True`，**自己决定**要不要真的改系统，只报告「预计会不会 changed」。所以它的准确性**完全取决于模块实现**。

**五类局限**：

1. **不支持 check 的模块直接跳过**：很多 `command`/`shell`、部分第三方模块会返回 `skipped`，你看不到任何预期变更。用 `supports_check_mode: false` 标识（模块开发里能看到）。
2. **级联失真**：前一个任务「预计 changed」但没真做，后一个任务依赖它的结果（`register` 的值是假的/空的）→ 后续判断全错。典型：`git clone` 在 check 模式下不会真的拉代码，后面读该目录的任务必然报错或误判。
3. **`command`/`shell` 的 `creates:`/`removes:` 判断仍会执行**（要 stat 文件），但命令本身不跑，`register` 到的是空结果。
4. **handler 的行为**：check 模式下若任务「预计 changed」，handler 也会被标记并执行（handler 自己是否真执行取决于模块的 check 支持）。
5. **`--diff` 不是万能**：只有部分模块支持 diff（`copy`/`template`/`lineinfile`/`replace`/`file` 等），不支持的模块你只知道「会变」不知道「怎么变」。

**实践建议**：

```bash
ansible-playbook site.yml --check --diff -v      # 标准三件套
```

- check 模式是**必要不充分**的验证手段：过了不代表真跑没问题
- 关键 playbook 应该在**一次性容器/VM** 里真跑一遍（molecule 的 converge + idempotence 场景）
- 代码里显式处理：`when: not ansible_check_mode`（跳过只在真跑时有意义的任务）、`ansible.builtin.meta: noop`
- 用 `ansible_check_mode` / `ansible_diff_mode` 这两个 magic 变量做分支

**加分点**：`--check` + `--limit canary` + `--diff` 是生产变更前的标准动作；CI 里把 `--syntax-check` 和 `ansible-lint` 做成强制门禁，check 模式做成可选（因为它会因级联失真而误报）。

<p class="ref">出处：04 §7、02 §7.1、06 §8</p>

</details>

**G10.** Ansible 和 Terraform / SaltStack 比，各自的边界在哪？

<details class="ans"><summary>查看答案解析</summary>

**答题骨架（不要贬低任何一方，讲清适用边界）**：

**vs Terraform**：

| | Ansible | Terraform |
|---|---|---|
| 模型 | **过程式为主**（描述怎么做，模块自带状态比对实现幂等） | **声明式**（描述期望状态，plan/apply 求差量） |
| 状态 | **无状态文件**（靠读目标系统当前状态判断） | 有 **state file**（必须管理好后端与锁） |
| 强项 | 操作系统**内部**配置、软件部署、应用编排、ad-hoc 运维 | **云资源的创建与生命周期**（VPC、IAM、K8s 集群本身） |
| 弱项 | 云资源的依赖图与销毁（没有 state，drift 检测靠模块） | 装软件、改配置文件、跑命令（`local-exec` 是逃生舱不是正道） |
| 销毁 | 不擅长 | `terraform destroy` 原生支持 |

**实践中的分工**：**Terraform 建机器，Ansible 配机器**。这是最主流的组合，也是我认为唯一合理的答案。

**vs SaltStack**：

| | Ansible | SaltStack |
|---|---|---|
| 架构 | **push**，SSH，被控端**无 agent** | 传统是 **agent（minion）+ 长连接 ZeroMQ**，也支持 SSH 模式（较慢） |
| 速度 | 大规模偏慢（SSH + 传模块），靠 forks/pipelining/Mitogen 优化 | **长连接 + 消息总线，大规模下快得多** |
| 实时性 | 无常驻通道，做不了「秒级下发到万台」 | minion 常驻，适合高频、实时、事件驱动 |
| 上手 | **极低**（有 SSH 就能跑，YAML 即可） | 需要部署 master/minion、管 key、学 pillar/grains |
| 生态 | Galaxy collections 极丰富，Red Hat 背书（AAP） | 生态较小，VMware 收购后走向不确定 |

**选型结论**：

- 几十到几百台、以配置管理和应用部署为主、团队不想维护 agent → **Ansible**
- 万台以上、需要秒级实时下发/事件驱动、已有专职团队 → **SaltStack**
- 云原生基础设施的生命周期 → **Terraform**（+ Ansible 做机器内配置）
- K8s 内部的资源管理 → 都不如 **kubectl/Helm/ArgoCD**，Ansible 只适合「K8s 集群外的节点准备」和「调用 k8s API 做一次性编排」

**加分点**：Ansible 的 push 模型意味着控制节点必须能直连所有目标（NAT 后面的机器要开反向通道或用 `network_cli` 持久连接）；无 state 的好处是**不会有 state 文件损坏/锁冲突这类事故**，坏处是**无法可靠检测 drift**（要靠定期重跑 playbook 收敛）。

<p class="ref">出处：01 §1.3、08 §5.3、06 §7</p>

</details>

---

## 8. 答题卡与评分标准

### 8.1 记分表

| 卷 | 得分 | 满分 | 正确率 |
|---|---|---|---|
| A 单选（25×2） | | 50 | |
| B 多选（12×3） | | 36 | |
| C 判断（15×2） | | 30 | |
| D 输出分析（8×4） | | 32 | |
| E 改错（8×5） | | 40 | |
| F 实操（6×10） | | 60 | |
| G 面试（10×5） | | 50 | |
| **合计** | | **298** | |

### 8.2 等级判定

| 正确率 | 判定 | 建议 |
|---|---|---|
| **< 50%** | 基础未成型 | 从 [01 分册](/posts/ansible-01-arch-install-config/) 顺序重读，别做题了，先把 F1 跑通 |
| **50–65%** | 会用但不成体系 | A/B/C 卷错题对应的分册重读，重点补 05（变量）和 04（playbook） |
| **65–80%** | 工作够用 | 主攻 D/E 卷（排障与 review 能力），这是区分「能写」和「能扛事」的分水岭 |
| **80–90%** | 可上生产 | F 卷必须全部真机跑通，重点练幂等与持久化 |
| **> 90%** | 可以报名 EX294 | 但要确认 F 卷是在**真实环境**里做的，且用 `ansible-navigator` 跑过（考试要求） |

**分卷解读**：

- **A/B 卷低**：知识面有洞 → 按第 9 节索引补
- **C 卷低**：有根深蒂固的错误直觉（最危险，因为线上会出事）→ 逐条抄写正确做法
- **D 卷低**：没见过真实故障 → 去读 06 §8.3 报错对照表 + 08 §2.6 SSH 排障
- **E 卷低**：没做过 code review → 拿团队现有 playbook 逐条对照 09 §4 易错点 60 条
- **F 卷低**：手上功夫不足 → 起 3 个容器，把 09 §5 实战片段库全部敲一遍
- **G 卷低**：会做不会讲 → 对着 01 §1.2 执行流程 + 09 §6 面试 20 问答练口述

### 8.3 客观题在线判分

A/B/C 三卷（52 题）已做成自动判分的答题页：**→ [打开在线自测卷](/ansible-exam.html)**

---

## 9. 高频失分点 Top 10 → 复习索引

按「真实工作与考试中的出现频率 × 后果严重度」排序。做题错了就按这个表回去补。

| # | 失分点 | 后果 | 正确做法 | 回去读 |
|---|---|---|---|---|
| 1 | 配置**重启后丢失** | EX294 该题 0 分 | `systemd: enabled: yes`、`firewalld: permanent+immediate`、`sysctl: sysctl_set: yes`、`mount: state: mounted` | [09 §3.5](/posts/ansible-09-versions-pitfalls/) |
| 2 | handler 名不匹配 / 被 `--tags` 过滤 | 配置改了服务没重启，**静默无报错** | 名字逐字对齐；handler 加 `tags: always`；用 `listen` | [04 §4.2](/posts/ansible-04-playbook/) |
| 3 | `user` 的 `groups` 缺 `append: yes` | 用户被踢出其他组，可能锁死 sudo | 永远写 `append: yes` | [03 §4.5](/posts/ansible-03-adhoc-modules/) |
| 4 | role vars（15）压过 play vars（12） | 变量「改不动」，静默用错值 | 用 role 参数（20）或 extra vars（22）；可调参数放 `defaults` | [05 §2](/posts/ansible-05-vars-facts-templating/) |
| 5 | `when: "{{ x }}"` / 2.19+ 条件非布尔 | 语法错误或升级后直接 FAILED | `when: x`；字符串加 `\| bool` | [06 §1.1](/posts/ansible-06-control-flow/) |
| 6 | `import_tasks` 配 loop / `include_tasks` 缺 `apply` | 不合法，或 `--tags` 时子任务被跳过 | 要循环用 include；tags 用 `apply` 下发 | [04 §5](/posts/ansible-04-playbook/) |
| 7 | `mode: 0644`、`version: 1.10` 不加引号 | 权限变 01204、版本变 1.1，且永不幂等 | 一律加引号 `"0644"`、`"1.10"` | [09 §4.1](/posts/ansible-09-versions-pitfalls/) |
| 8 | `run_once` + `register` 跨主机引用 | 其他主机 undefined，play 崩 | `hostvars['localhost']` 读，或改用 `slurp` 每台各读 | [04 §8.3](/posts/ansible-04-playbook/) |
| 9 | 用 shell 干模块的活 / `state: latest` | 不幂等，每次运行都在制造变更 | 专用模块 + `state: present` + `changed_when` | [03 §5](/posts/ansible-03-adhoc-modules/) |
| 10 | 敏感信息明文 / 只靠 `no_log` | 密码进 git、进 CI 日志 | vault 分层 + `no_log`；2.22+ 用 `register_secret` | [07 §4–5](/posts/ansible-07-roles-collections-vault/) |

**版本相关的三条（新代码必须知道）**：

| 版本 | 变更 | 影响 |
|---|---|---|
| **2.19** | 模板引擎重写（native Jinja2 + Data Tagging + 条件必须布尔 + 移除多趟模板化） | 2024 年前的教程有一半结论失效 |
| **2.20** | 控制节点 Python **3.12+**；`transport = smart` 移除；Register Projections | 老跳板机装不上 |
| **2.22** | Secret Masking（`$REDACTED$`）、新增 `register_secret`/`mask_secrets` filter | `debug` 再也打不出 secret；`no_log` 行为变了 |

**2.24 预告**：`inject_facts_as_vars` 默认改 False → 现在就把 `ansible_os_family` 全改成 `ansible_facts['os_family']`。

---

## 10. 收工清单

```text
□ A/B/C 三卷做完（闭卷，40 分钟内）→ 在线判分：/ansible-exam.html
□ D/E 两卷做完（可查 ansible-doc）
□ F 卷至少真机跑通 F1、F2、F3、F5 四题
□ F 卷每题验证：连跑两次 changed=0；reboot 后配置还在
□ G 卷挑 3 题口述（录音回放，看有没有「结论先行」）
□ 把错题号记下来，按第 9 节索引回对应分册重读那一小节
□ 两周后重做一遍 A/B/C，正确率应该 > 90%
```

**实验环境一键起**（F 卷必备）：

```bash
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

# 容器里没 python3 时，只能用 raw 模块装（模块本身需要 Python）
ansible all -i hosts.yml -m raw -a 'dnf install -y python3'
ansible all -i hosts.yml -m ping
```

---

**本系列其他分册**：[00 版本基线](/posts/ansible-00-version-baseline/) · [01 架构与安装配置](/posts/ansible-01-arch-install-config/) · [02 清单](/posts/ansible-02-inventory/) · [03 ad-hoc 与模块](/posts/ansible-03-adhoc-modules/) · [04 Playbook](/posts/ansible-04-playbook/) · [05 变量与模板](/posts/ansible-05-vars-facts-templating/) · [06 控制流](/posts/ansible-06-control-flow/) · [07 Roles/Collections/Vault](/posts/ansible-07-roles-collections-vault/) · [08 连接与调试](/posts/ansible-08-connection-become-debug/) · [09 版本与易错点](/posts/ansible-09-versions-pitfalls/) · [10 模块与插件开发](/posts/ansible-10-module-plugin-dev/)
