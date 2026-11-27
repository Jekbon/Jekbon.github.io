#!/usr/bin/env python3
"""
把《Ansible 知识体系》10 个分册 + README 转成博客文章。

做五件事：
  1. 加 front matter（title / date 递增 / description 取自 README 分册目录 / tags / series）
  2. 删与 title 重复的一级标题、删指向本地相对路径的分册引用块
  3. 分册间相对链接（](0X-xx.md#锚点)）改成本博客文章 URL（锚点去掉，中文锚点不可靠）
  4. 无语言标识的代码块保守推断（认不准标 text，不开全局 guessSyntax）
  5. README 转成系列总览篇（00），并挂五幕动画链接

源文件不动。用法: python3 scripts/import-ansible.py [源目录]
"""
import datetime
import pathlib
import re
import shutil
import sys

SRC = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else \
    pathlib.Path('/Users/wangbin/devops/k8s考试题/ansible')
ROOT = pathlib.Path(__file__).resolve().parent.parent
DST = ROOT / 'content' / 'posts'
SERIES = 'Ansible 知识体系'

# 源文件 -> (slug, title, tags)
META = {
    'README.md': ('ansible-00-version-baseline',
                  'Ansible 知识体系：版本基线与知识地图',
                  ['Ansible', '版本管理']),
    '01-架构-安装-配置.md': ('ansible-01-arch-install-config',
                        'Ansible（01）：架构、安装与配置',
                        ['Ansible', '架构', '配置']),
    '02-清单Inventory.md': ('ansible-02-inventory',
                        'Ansible（02）：清单 Inventory',
                        ['Ansible', 'Inventory']),
    '03-AdHoc与模块速查.md': ('ansible-03-adhoc-modules',
                        'Ansible（03）：Ad-Hoc 与高频模块速查',
                        ['Ansible', '模块']),
    '04-Playbook语法与关键字.md': ('ansible-04-playbook',
                        'Ansible（04）：Playbook 语法与关键字',
                        ['Ansible', 'Playbook']),
    '05-变量-Facts-模板引擎.md': ('ansible-05-vars-facts-templating',
                        'Ansible（05）：变量、Facts 与模板引擎',
                        ['Ansible', 'Jinja2', '变量']),
    '06-流程控制与错误处理.md': ('ansible-06-control-flow',
                        'Ansible（06）：流程控制与错误处理',
                        ['Ansible', '错误处理']),
    '07-Roles-Collections-Vault.md': ('ansible-07-roles-collections-vault',
                        'Ansible（07）：Roles、Collections 与 Vault',
                        ['Ansible', 'Vault', 'Collections']),
    '08-连接-提权-Win-网络-性能调试.md': ('ansible-08-connection-become-debug',
                        'Ansible（08）：连接、提权、Windows 与性能调试',
                        ['Ansible', 'SSH', 'Windows', '调试']),
    '09-版本演进-考点-易错点.md': ('ansible-09-versions-pitfalls',
                        'Ansible（09）：版本演进、考点与易错点',
                        ['Ansible', '升级', 'EX294']),
    '10-自定义模块与插件开发.md': ('ansible-10-module-plugin-dev',
                        'Ansible（10）：自定义模块与插件开发',
                        ['Ansible', '开发', '插件']),
}

# description 取自 README 分册目录表的「内容」列
DESC = {
    'README.md': '版本基线快照、记忆锚点（2.16/2.19/2.20/2.22 四个分水岭）、'
                 '十个分册的知识地图与建议阅读顺序，外加一个讲执行流程的五幕交互动画。',
    '01-架构-安装-配置.md': '架构模型、安装、ansible.cfg 全量关键配置、目录结构、CLI 全家桶、EE/AAP 与连通性 SOP。',
    '02-清单Inventory.md': '静态 INI/YAML、组与嵌套、变量文件规则、主机 pattern、magic 变量、动态清单插件与 add_host/group_by。',
    '03-AdHoc与模块速查.md': 'ad-hoc 语法与全量参数、任务通用关键字、高频模块手册（参数加坑）、幂等写法对照。',
    '04-Playbook语法与关键字.md': 'play/block/task 结构、关键字全表、执行顺序、handlers、include 与 import、tags、check/diff、strategy/serial、delegate、async。',
    '05-变量-Facts-模板引擎.md': '22 级变量优先级、facts 全套与缓存、register、Jinja2 filter/lookup/test 大全、2.19+ 模板引擎重大变更与转义。',
    '06-流程控制与错误处理.md': 'when/loop、block-rescue-always、失败控制、until 重试、assert、meta 全表、幂等性与报错信息对照表。',
    '07-Roles-Collections-Vault.md': 'role 目录与变量作用域、dependencies、collections 结构与 FQCN、galaxy 命令、requirements.yml、Vault 全套、no_log 与 2.22 secret masking。',
    '08-连接-提权-Win-网络-性能调试.md': 'connection 插件、SSH 调优、become 提权、Windows/winrm、网络设备、性能优化、调试体系与 CI/CD。',
    '09-版本演进-考点-易错点.md': '版本命名史、2.19 到 2.22 变更总表、弃用移除时间线、升级 SOP、EX294 考点清单、易错点 60 条、实战片段库与面试 Q&A。',
    '10-自定义模块与插件开发.md': '何时该自己写、19 种插件类型、Python 模块完整开发、各类插件、module_utils、Collection 打包发布、ansible-test 测试体系与模块调试技巧。',
}

CJK = re.compile(r'[一-鿿]')
SHELL_FIRST = re.compile(
    r'^\s*(?:[$#]\s+\S|(?:ansible|ansible-playbook|ansible-vault|ansible-galaxy|ansible-config|'
    r'pip|pipx|dnf|yum|apt|systemctl|ssh|scp|curl|git|python3?|pytest|tox|docker|podman|'
    r'echo|cat|grep|sed|awk|chmod|chown|sudo)\b)')


def guess_lang(body: str) -> str:
    if any(c in body for c in '┌┐└┘│'):
        return 'text'
    lines = [l for l in body.split('\n') if l.strip()]
    if not lines:
        return 'text'
    first = lines[0].strip()
    if first.startswith('**') or first.startswith('###'):
        return 'text'
    if first.startswith('#') :
        return 'text' if CJK.search(first) else 'bash'
    if first.startswith('{') or first.startswith('['):
        return 'json'
    if re.match(r'^\[[\w .-]+\]$', first):
        return 'ini'
    if SHELL_FIRST.match(first):
        return 'bash'
    if re.search(r'^\s*-?\s*[A-Za-z_][\w.-]*:\s', first) or 'hosts:' in body or '- name:' in body:
        return 'yaml'
    if re.match(r'^(def |import |from |class )', first):
        return 'python'
    kv = sum(1 for l in lines if re.match(r'^[A-Za-z_][\w.-]*\s*=', l))
    if kv >= 2 and kv >= len(lines) // 3:
        return 'ini'
    return 'text'


def annotate(text: str) -> str:
    """给无标识围栏补语言。必须三态跟踪：有标识块的结束围栏同样是空标识的 ```，
    若不分 in_code 状态，结束围栏会被误当成新的无标识块开始，
    把块间正文吞成代码块、后续配对全部错位（tree 图逸出成段落就是这个症状）。"""
    lines = text.split('\n')
    out, i, n = [], 0, len(lines)
    in_code = False
    while i < n:
        line = lines[i]
        if line.startswith('```'):
            if in_code:
                in_code = False                 # 结束围栏，原样保留
                out.append(line)
                i += 1
                continue
            if line[3:].strip() == '':
                j = i + 1                       # 无标识块开始：收集到结束围栏
                body = []
                while j < n and not lines[j].startswith('```'):
                    body.append(lines[j])
                    j += 1
                out.append('```' + guess_lang('\n'.join(body)))
                out.extend(body)
                if j < n:
                    out.append(lines[j])
                i = j + 1
                continue
            in_code = True                      # 有标识块开始
            out.append(line)
            i += 1
            continue
        out.append(line)
        i += 1
    return '\n'.join(out)


def main():
    slug_of = {name: slug for name, (slug, _, _) in META.items()}
    start = datetime.date(2026, 11, 17)
    DST.mkdir(parents=True, exist_ok=True)

    # 动画入 static
    anim = SRC / 'ansible-五幕动画.html'
    if anim.exists():
        shutil.copy(anim, ROOT / 'static' / 'ansible-five-acts.html')
        print('  ✓ 动画已拷贝到 static/ansible-five-acts.html')

    for idx, (name, (slug, title, tags)) in enumerate(META.items()):
        src = SRC / name
        if not src.exists():
            print(f'  ⚠ 缺源文件 {name}')
            continue
        s = src.read_text(encoding='utf-8')

        # 删一级标题
        s = re.sub(r'^# [^\n]*\n+', '', s, count=1)
        # 删分册引用块（连续 > 行，含本分册/总目录）
        s = re.sub(r'^> [^\n]*(?:本分册|总目录)[^\n]*$(?:\n^>[^\n]*$)*\n?', '', s, flags=re.M)
        # 相对链接 -> 博客 URL（去锚点）
        def repl(m):
            target = m.group(1)
            base = target.split('#')[0]
            # 文件名前缀匹配
            for other, oslug in slug_of.items():
                if other == base or other.startswith(base.split('#')[0]):
                    return f'](/posts/{oslug}/)'
            return m.group(0)
        s = re.sub(r'\]\((0[0-9]|10|README)[^)]*\.md[^)]*\)', repl, s)

        s = annotate(s)

        if name == 'README.md':
            s = s.replace('## 1. 分册目录',
                          '交互动画版执行流程见 [Ansible 五幕动画](/ansible-five-acts.html)'
                          '（自包含单文件，新标签打开）。\n\n## 1. 分册目录', 1)

        date = start + datetime.timedelta(days=idx)
        tags_yaml = ', '.join(f'"{t}"' for t in tags)
        fm = (f'---\n'
              f'title: "{title}"\n'
              f'date: {date.isoformat()}T09:00:00+08:00\n'
              f'draft: false\n'
              f'description: "{DESC[name]}"\n'
              f'tags: [{tags_yaml}]\n'
              f'series: "{SERIES}"\n'
              f'---\n\n')
        (DST / f'{slug}.md').write_text(fm + s, encoding='utf-8')
        print(f'  ✓ {slug}.md  ({len(s)//1024} KB, {date.isoformat()})')

    print(f'\n✅ 共导入 {len(META)} 篇到 {DST}')


if __name__ == '__main__':
    main()
