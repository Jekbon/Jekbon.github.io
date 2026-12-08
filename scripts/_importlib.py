"""共享导入/规范化 helper（issue #16：三个 import-*.py 曾逐行复制约 150 行）。

新批次脚本 import:

    from _importlib import guess_lang, reattach_orphan_table_rows, \
        separate_quote_and_table, fix_table_delimiters, annotate_code_blocks

脱敏规则：真实值一律从环境变量读取（见 import-gpu-ops.py 的 SANITIZE），
禁止把真实凭据/IP/域名写进任何被 git 跟踪的文件。
"""

import re
def guess_lang(body: str) -> str:
    if any(c in body for c in BOX_CHARS):
        return 'text'
    lines = [l for l in body.split('\n') if l.strip()]
    if not lines:
        return 'text'
    first = lines[0].strip()
    if first.startswith('**'):
        return 'text'                       # 误入代码块的 markdown 正文
    if first.startswith('#'):
        return 'text' if CJK.search(first) else 'bash'
    if first.startswith('###') or first.startswith('> '):
        return 'text'
    if SHELL_FIRST.match(first):
        return 'bash'
    if first.startswith('{') or first.startswith('['):
        return 'json'
    if re.match(r'^\[[\w.-]+\]$', first):
        return 'ini'
    kv = sum(1 for l in lines if re.match(r'^\s*-?\s*[A-Za-z_][\w.-]*:\s', l))
    if kv >= 2 and kv >= len(lines) // 3:
        return 'yaml'
    if first == '---' and kv >= 1:
        return 'yaml'
    return 'text'


# ---- Markdown 表格修复 ----
# GFM 要求分隔行列数 == 表头列数，否则整张表退化成段落
# （退化后 smart typography 还会把 --- 变成 —，看起来更糟）。
# 源文档有多张表分隔行少写一列。注意字符类里 - 必须放最后，
# 写成 [\s:-|] 会被解析成 ASCII 范围 58-124，反而不含连字符。
DELIM_ROW = re.compile(r'^\|[\s:|-]+\|$')


def reattach_orphan_table_rows(text: str):
    """把被引用块打断的表格行移回表格末尾。

    Markdown 表格被空行或引用块打断后无法延续。源文档 08 篇 1.1 节的
    「层级/入口命令/日志源」表写到硬件层后插了一段「版本说明」引用块，
    网络层/存储层两行落在引用块之后，既无表头也无分隔行，沦为孤儿段落。
    规则：引用块后紧跟的 | 行块若没有分隔行跟随（即不是完整表格），
    且引用块前刚结束一张表，则把这些行接回那张表末尾，引用块留在表后。
    """
    lines = text.split('\n')
    out, i, n = [], 0, len(lines)
    in_code = False
    moved = 0
    while i < n:
        l = lines[i]
        if l.startswith('```'):
            in_code = not in_code
            out.append(l)
            i += 1
            continue
        if not in_code and l.strip().startswith('>'):
            quote, j = [l], i + 1
            while j < n and lines[j].strip().startswith('>'):
                quote.append(lines[j])
                j += 1
            orphan, k = [], j
            while k < n and lines[k].strip().startswith('|'):
                orphan.append(lines[k])
                k += 1
            has_delim = k < n and DELIM_ROW.match(lines[k].strip())
            if orphan and not has_delim:
                idx = len(out) - 1
                while idx >= 0 and not out[idx].strip():
                    idx -= 1                     # 跳过表与引用块之间的空行
                if idx >= 0 and out[idx].strip().startswith('|'):
                    out[idx + 1:idx + 1] = orphan   # 接回表格末尾
                    moved += len(orphan)
                    out.extend(quote)
                    i = k
                    continue
            out.extend(quote)
            i = j
            continue
        out.append(l)
        i += 1
    return '\n'.join(out), moved


def separate_quote_and_table(text: str):
    """引用块后紧跟表格行时插入空行。

    Markdown 的 lazy continuation 会把引用块后第一个非空、非 > 的行
    吸收进引用块本身，表格因此整张消失（行变成引用里的纯文本）。
    源文档 08 篇「版本说明」引用块后直接跟了一张表，中招。
    """
    lines = text.split('\n')
    out = []
    in_code = False
    for i, l in enumerate(lines):
        if l.startswith('```'):
            in_code = not in_code
        out.append(l)
        if (not in_code and l.strip().startswith('>')
                and i + 1 < len(lines)
                and lines[i + 1].strip().startswith('|')):
            out.append('')
    return '\n'.join(out)


def fix_table_delimiters(text: str):
    """把分隔行列数重写成与表头一致。代码块内的 | 行不动。"""
    lines = text.split('\n')
    in_code = False
    fixed = 0
    for i, l in enumerate(lines):
        if l.startswith('```'):
            in_code = not in_code
            continue
        if in_code:
            continue
        if l.strip().startswith('|') and i + 1 < len(lines):
            nxt = lines[i + 1].strip()
            if DELIM_ROW.match(nxt) and '-' in nxt:
                h = l.strip()
                ncols = h.count('|') - 1 if h.endswith('|') else h.count('|')
                if ncols > 0 and nxt.count('|') - 1 != ncols:
                    # 注意是 '|' + '---|' * n，写成 '|---|' * n 会拼出双竖线空单元格
                    lines[i + 1] = '|' + '---|' * ncols
                    fixed += 1
    return '\n'.join(lines), fixed


def annotate_code_blocks(text: str) -> str:
    """给无语言标识的围栏补一个保守的语言标记。

    围栏必须正确配对：有标识块的结束围栏同样是空标识的 ```，
    若不分状态跟踪，结束围栏会被误当成新的无标识块开始，
    把块间正文吞成代码块、并把真正的代码块错位。
    源文档无四反引号嵌套，简单配对即可。
    """
    lines = text.split('\n')
    out, i, n = [], 0, len(lines)
    while i < n:
        m = FENCE.match(lines[i])
        if m and m.group(1).strip() == '':
            # 无标识围栏开始：收集到下一个围栏行（即它的结束围栏）
            j = i + 1
            body = []
            while j < n and not lines[j].startswith('```'):
                body.append(lines[j])
                j += 1
            out.append('```' + guess_lang('\n'.join(body)))
            out.extend(body)
            if j < n:
                out.append(lines[j])          # 结束围栏
            i = j + 1
        elif m:
            # 有标识围栏开始：原样保留整块，跳到它的结束围栏
            out.append(lines[i])
            i += 1
            while i < n and not lines[i].startswith('```'):
                out.append(lines[i])
                i += 1
            if i < n:
                out.append(lines[i])          # 结束围栏
                i += 1
        else:
            out.append(lines[i])
            i += 1
    return '\n'.join(out)

