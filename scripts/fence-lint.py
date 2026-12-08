#!/usr/bin/env python3
"""fence-lint —— Markdown 围栏状态机检查（博客工程手记之一：代码围栏的静默失败）

背景：```text 这类"带 info string 的围栏行"在 CommonMark 里永远是 opener，
永远不能闭合。误用它会让后续正文被吞进代码块直到文件尾，且 Goldmark（Hugo
渲染器）对 EOF 未闭合不报任何错——纯静默失败。本站 gpu-ops-02 分册曾因
13 处 ```text 误用 + 1 处漏写 opener，把 8.4/8.5 两节约 305 行正文吞成
全站最长的一个巨型代码块。

检查项（命中即非零退出，可接 CI）：
  E1  围栏未闭合（EOF 时仍在块内）
  E2a 该闭合的位置写了带 info 的围栏行，导致巨块（位置即事故点）
  E2b 单个代码块超过 --max-block 行（默认 120，全站最长合法块 96 行）

刻意不报的（合法写法）：
  - 裸 ``` 开块（无语言标注是合法 opener）
  - 4 反引号外层模板技巧（内层 ```bash/```text 长度小于开行，属内容）
  - 块内带 info 的围栏行本身：只有当它导致块超长或未闭合时才升级为 E2a

统计输出：带语言标注块数 / 裸块数（不报错）。

用法：
  python3 scripts/fence-lint.py content/            # 目录（递归）
  python3 scripts/fence-lint.py content/posts/x.md  # 单文件
  python3 scripts/fence-lint.py content/ --max-block 150
"""
import re
import sys
from pathlib import Path

FENCE = re.compile(r'^ {0,3}(`{3,})(.*)$')


def lint_file(path: Path, max_block: int):
    errors = []
    labeled = bare = 0
    open_len = None          # 当前开行的反引号长度；None=块外
    open_line = 0
    suspicious = []          # 块内出现的"长度≥开行且带 info"的行（可疑闭合）

    def close(end_ln: int):
        nonlocal open_len, suspicious
        size = end_ln - open_line + 1
        if size > max_block:
            if suspicious:
                ln, info = suspicious[0]
                errors.append(
                    f'{path}:{ln}: E2a 该闭合的位置写了带 info 的围栏（```{info}），'
                    f'块从第 {open_line} 行一路吞到 {end_ln}（共 {size} 行）')
            else:
                errors.append(
                    f'{path}:{open_line}: E2b 单个代码块 {size} 行，超过上限 {max_block}')
        open_len = None
        suspicious = []

    for ln, raw in enumerate(path.read_text(encoding='utf-8').splitlines(), 1):
        m = FENCE.match(raw)
        if not m:
            continue
        ticks, info = m.group(1), m.group(2).strip()
        if open_len is not None:
            if len(ticks) >= open_len and not info:
                close(ln)                      # 合法闭合
            elif len(ticks) >= open_len and info:
                suspicious.append((ln, info))  # 想闭合却写成了 opener —— 事故信号
            # 其余（长度不足开行）：纯内容行，如 4 反引号模板里的 ```bash
        else:
            open_len = len(ticks)
            open_line = ln
            if info:
                labeled += 1
            else:
                bare += 1

    if open_len is not None:
        msg = f'{path}:{open_line}: E1 围栏未闭合（EOF 时仍在块内，后续正文全被吞）'
        if suspicious:
            ln, info = suspicious[0]
            msg += f'；首个可疑闭合在第 {ln} 行（```{info}）'
        errors.append(msg)

    return errors, labeled, bare


def main():
    args = sys.argv[1:]
    max_block = 320   # 本站实测最长合法块 316 行（完整 module 模板）；调低可抓更多
    if '--max-block' in args:
        i = args.index('--max-block')
        max_block = int(args[i + 1])
        del args[i:i + 2]
    root = Path(args[0] if args else 'content')
    files = sorted(root.rglob('*.md')) if root.is_dir() else [root]

    all_errors, total_labeled, total_bare = [], 0, 0
    for f in files:
        errs, labeled, bare = lint_file(f, max_block)
        all_errors += errs
        total_labeled += labeled
        total_bare += bare

    for e in all_errors:
        print(e)
    print(f'fence-lint: {len(files)} files, '
          f'{total_labeled} labeled + {total_bare} bare blocks, {len(all_errors)} errors')
    sys.exit(1 if all_errors else 0)


if __name__ == '__main__':
    main()
