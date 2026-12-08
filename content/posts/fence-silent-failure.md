---
title: "代码围栏的静默失败：305 行正文是怎么被吞掉的"
date: 2026-12-08T11:40:00+08:00
draft: false
description: "CommonMark 围栏规则的一个反直觉角落：带 info string 的围栏行永远不能闭合。一次真实事故（305 行正文被吞成巨型代码块）的完整复盘、Goldmark 静默失败的机制分析、一个 92 文件全量跑通的状态机 linter 实现。"
tags: ["Markdown", "CommonMark", "Hugo", "工程实践", "工具"]
series: "博客工程手记"
weight: 10
---

> 起因：审计自己的博客时发现一篇 1700 行的 GPU 运维手册，8.4 CDI 和 8.5 验证命令两个整节约 305 行在网页上渲染成了一块巨大的灰色代码。Markdown 源文件本身"看起来完全正常"——每一行围栏都写了，只是写错了方向。
>
> 这篇是完整复盘：规则为什么反直觉、静默失败的机制、怎么用一个 80 行的状态机脚本让它永远不再发生。工具已进 CI，文章里的每条结论都有可复现的验证命令。

---

## 1. 事故现场

先看最小复现。以下 Markdown 你觉得会渲染出几段代码、几段正文？

````markdown
```bash
# 环境说明
nvidia-ctk runtime configure --runtime=docker
```text

### 8.4 CDI 模式简介

CDI（Container Device Interface）是一种标准化的设备注入规范……
````

直觉答案："一个 bash 块、一个 text 块、然后一段 h3 标题加正文。"

真实答案：**一个从 ```bash 开始、一直吞到文件尾的巨型代码块**。"### 8.4 CDI 模式简介"和后面所有正文都成了代码块里的文本。我的 305 行正文就是这么消失的。

对照渲染结果（真实产物里的片段）：

```html
<pre tabindex="0" class="chroma"><code class="language-text">
<span class="line"><span class="cl">### 8.4 CDI 模式简介</span></span>
<span class="line"><span class="cl"></span></span>
<span class="line"><span class="cl">**CDI（Container Device Interface）** 是一种标准化的设备注入规范…</span></span>
```

注意 `### 8.4` 的标题标记原样躺在 `<code>` 里。**Goldmark（Hugo 的渲染器）从头到尾没有报任何错**，构建绿灯，部署成功，页面正常访问——只是内容错了，而且是"看起来排版还挺整齐"的那种错。

## 2. 规则：带 info string 的围栏行永远是 opener

翻 [CommonMark Spec §4.5](https://spec.commonmark.org/0.31.2/#fenced-code-blocks)，闭合围栏的定义只有一句话：

> The closing code fence may be preceded by up to three spaces of indentation, and **may be followed only by spaces or tabs, which are ignored**.

翻译成判定逻辑：

```
一行能不能闭合围栏 = 反引号长度 ≥ 开行长度 && 后面除空格外什么都没有
```

**`​```text` 永远不满足这个条件**——它后面有 `text`，所以它永远是 opener。这条规则反过来读更有意思：在块内写一个 `​```text`，效果不是"切到新代码块"，而是**被当作当前块的内容**……不，等等，真正发生的事更绕一层，值得单独说清楚。

### 2.1 CommonMark 说的是一回事，Goldmark 做的是另一回事

严格按 CommonMark，块内的 `​```text`（反引号长度 ≥ 开行）带 info string：

- 它**不能**闭合当前块；
- 它也**不能**在块内开启新块（fenced code block 内部不解析任何 Markdown）；
- 所以它是**当前块的一行内容**。

但我的实测（Goldmark v1.7 via Hugo 0.170.1）产物里，`​```text` 之后的内容确实全部进了同一个块——这说明 Goldmark 的行为和"当作内容"一致吗？我构造了一个更尖锐的用例验证：

````markdown
```bash
echo A
```text
echo B
```
echo C
````

实测渲染：`echo A`、`​```text`、`echo B` 都在第一个块里（`​```text` 成为内容行），`echo C` **落在了块外的正文**。也就是说 Goldmark 的行为是自洽的 CommonMark：`​```text` 只是内容，下一个裸 `​``` 才真正闭合。

那 305 行事故里发生了什么？回去看事故源文件的结构：

````markdown
```bash
（8.3 节的 Docker 配置命令）
```text          ← 第 986 行：想闭合 8.3 的 bash 块，写成了 opener → 变成内容行

### 8.4 CDI 模式简介    ← 全是 bash 块的内容
…
```bash          ← 又一个内容行
…
```text          ← 想闭合，又失败
…
（文件尾：整个文件只有一个真正的 bash opener，后面 305 行全部被吞）
````

关键链条：8.3 节**缺了一个真正的 opener**（那 4 行 shell 注释后来裸露成 h1 标题的根因），后面的 `​```text` 全部在给一个不存在的闭合点上寻找匹配。错误的 opener + 错误的 closer 长度 + 零报错 = 一场完美风暴。

### 2.2 为什么这种错误"看起来正常"

人在写 Markdown 时的心智模型是："``` 开，``` 关，后面跟个语言名只是标注"。这个模型里 `​```text` 是合法的闭合。但规范模型里闭合围栏必须**裸**。两个模型的偏差只在一种情况下暴露：**恰好在该闭合的位置写了带标注的行**。

而运维文档里这个位置极其常见——因为有一种广泛流传的写法是给 bash 块里的小节结尾标注类型：

```bash
# …命令…
```text
```

写这个模式的人（包括几周前的我）想表达的是"这块以文本结尾"，但实际打出的每个 `​```text` 都在让块继续延伸。只要下一行恰好又是一个 ```bash opener，错误就会被"续上"，一路滚到文件尾或下一个真正的裸闭合。

## 3. 为什么没有工具能兜住

我查了一圈现有工具，结论是：**这个 bug 类别正好落在所有 linter 的盲区**。

| 工具 | 行为 |
|---|---|
| markdownlint | `MD040` 检查裸 opener，但**不管闭合**；`MD047` 检查文件尾换行，与此无关 |
| Hugo/Goldmark | 未闭合的围栏渲染为"到 EOF 的代码块"，**无告警**（我翻过 issue，这是 by design：EOF 未闭合是合法的） |
| vale / textlint | 散文检查，不解析块结构 |
| 编辑器预览 | VS Code 预览同样静默吞，**你在编辑器里看到的和线上一样错**——预览帮不了你 |

静默失败的本质：**围栏错误不产生"无效文档"，只产生"含义完全不同的有效文档"**。这类错误无法靠"渲染时报错"拦截，只能靠主动检查。

## 4. 解决方案：80 行的状态机 linter

既然没有现成工具，写一个。核心洞察：**围栏解析本质上是栈深度为 1 的状态机**（Markdown 代码块不可嵌套——4 反引号外层是唯一例外，但那只是"长度 > 开行"的特例，状态机同样覆盖）。规则如下：

```
状态：块外 / 块内(开行长度 n)
读入一行围栏 F(长度 k, info i)：
  块外 → 进入块内，记录 k
  块内：
    k ≥ n && i 为空   → 闭合（正常路径）
    k ≥ n && i 非空   → 记录"可疑闭合"（事故信号，继续吞）
    k < n             → 内容行（4 反引号模板的内层围栏，合法）
EOF 且仍在块内 → E1（未闭合，报首个可疑闭合位置）
闭合时块长 > max_block 且存在可疑闭合 → E2a（报第一个可疑闭合行号）
```

E2a 是这个工具的灵魂：**"该闭合的位置写了带 info 的围栏行"** 这个模式一旦在超长块里出现，几乎必是事故。报错时直接给出"块从第 N 行吞到第 M 行（共 X 行）"和第一个事故点，修复动作一目了然。

完整实现（`scripts/fence-lint.py`，约 80 行）：

```python
FENCE = re.compile(r'^ {0,3}(`{3,})(.*)$')

def lint_file(path, max_block):
    errors, open_len, suspicious = [], None, []
    for ln, raw in enumerate(lines, 1):
        m = FENCE.match(raw)
        if not m:
            continue
        ticks, info = m.group(1), m.group(2).strip()
        if open_len is not None:
            if len(ticks) >= open_len and not info:
                close(ln)                       # 合法闭合
            elif len(ticks) >= open_len and info:
                suspicious.append((ln, info))   # 想闭合却写成了 opener
        else:
            open_len = len(ticks)               # 进入块内
    if open_len is not None:                    # EOF 仍在块内
        errors.append(f'{path}: E1 围栏未闭合')
    return errors
```

（完整版含 E2b 长度上限、统计输出、目录递归，见仓库 `scripts/fence-lint.py`。）

三个设计决策值得交代：

**决策 1：E2b 阈值不设 120，设 320。** 我本来按直觉设了 120，结果全库报了 10 个"超长块"——人工逐一核验（渲染产物交叉验证块内是否混入标题）后确认全部是真实内容：最长的 316 行是一份完整的 Ansible module 模板，完整闭合、结构正确。**阈值该跟着仓库的真实分布走**，最终用全站实测最大合法块 316 行 + 余量定在 320。教训：linter 的默认值如果来自"感觉"，第一次跑就会教会你"感觉"错在哪。

**决策 2：可疑闭合进可疑池而不是立即报错。** 块内出现 `​```text` 本身不能定罪——4 反引号 Runbook 模板里合法存在这样的行（我的 gpu-ops-07 就有）。只有当它**导致超长或 EOF 未闭合**时才升级为事故。误报是 linter 的死刑，宁可池化观察。

**决策 3：报错信息里带"修复动作"。** `E2a` 的输出直接是"第 3 行的 `​```text` 应改为裸 `​``` `"，而不只是"检测到可疑围栏"。事故复盘要人读，CI 报错要人改。

### 4.1 回归验证

工具的验收标准：**必须能抓住曾发生的真实事故**。我把 git 历史里事故版本的 gpu-ops-02 提出来喂给它：

```console
$ python3 scripts/fence-lint.py gpu-ops-02-broken.md
gpu-ops-02-broken.md:986: E1 围栏未闭合（EOF 时仍在块内，后续正文全被吞）；
                          首个可疑闭合在第 992 行（```bash）
fence-lint: 1 files, 25 labeled + 0 bare blocks, 1 errors   ← exit 1
```

再喂一个构造的最小 E2a 用例（`--max-block 2`）：

```console
$ python3 scripts/fence-lint.py e2a-test.md --max-block 2
e2a-test.md:3: E2a 该闭合的位置写了带 info 的围栏（```text），
               块从第 1 行一路吞到 5（共 5 行）
```

两条路径（E1/E2a）都命中，事故版本 exit 1——回归闭环。

## 5. 接进 CI

```yaml
# .github/workflows/hugo.yaml，draft 防线之后
- name: Fence lint
  run: python3 scripts/fence-lint.py content/
```

CI runner 自带 python3，零依赖（只用了 stdlib 的 `re`/`pathlib`），这个检查的边际成本是毫秒级。现在的发布链路四道闸门：

```
sanitize check（真实标识扫描）→ draft 防线 → fence lint → hugo build
```

## 6. 全库体检结果

对 92 个 Markdown 文件、1718 个围栏块全量跑一遍：

| 指标 | 数值 |
|---|---|
| 带语言标注块 | 1622（94.4%） |
| 裸块 | 96（5.6%，多为 ASCII 架构图） |
| E1（未闭合） | **0** |
| E2a（可疑闭合致巨块） | **0** |
| E2b（超 320 行） | **0** |

事故修完后的全库是干净的。这个结果本身就是价值：**从"每次写完靠肉眼"变成"每次 push 机器兜底"**，我可以在任何一篇文章里继续犯那个错误，CI 会在 30 秒内把它按住。

## 7. 三个可迁移的结论

1. **"有效但错误"比"报错"更危险。** 渲染器对未闭合围栏的宽容是 spec 合法行为，不是 bug——所以任何指望"构建时暴露"的想法都落空。审查你的工具链：还有多少环节在产出"含义不同的有效产物"？（HTML 未闭合标签被浏览器救、YAML 缩进歧义被解析器猜、SQL 隐式类型转换……都是同族。）

2. **linter 默认值要来自实测分布。** 我用"感觉"的 120 误伤了 10 个真实长块；改成全站实测 max+余量的 320 后才安静。给工具定阈值前，先花五分钟量一下真实数据的长尾。

3. **报错信息带修复动作。** "检测到问题"和"把第 N 行的 X 改成 Y"之间隔着一个排查来回。CI 是给三周后的自己看的，那时候你不会记得上下文。

---

> 本篇属于《博客工程手记》系列：记录这个站点的工程决策与工具沉淀。相关代码：`scripts/fence-lint.py`（本文工具的完整实现，含 E1/E2a/E2b 三条路径与回归用例说明）。
