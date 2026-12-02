#!/usr/bin/env python3
"""
把 /Users/wangbin/devops/hadoop 下的三份 Hadoop 3.5.0 文档 + 探测脚本转成博客文章。

做七件事：
  1. 加 front matter（title / date 同日递增小时 / description / tags / series）
  2. 删与 title 重复的一级标题
  3. 头部「配套文档：xxx.md」引用块 → 改写成站内链接的系列导航块（保留整理日期与来源标注）
  4. 正文里对 .md / scripts/*.sh 的引用 → 站内链接（代码块内不动）
  5. 内网 IP 脱敏：10.240.x → 10.0.x（public 站点硬门槛）
  6. 无语言标识的代码块保守推断（认不准标 text，不开全局 guessSyntax）
  7. 探测脚本拷到 static/scripts/ 供下载；文末补系列导航

规范化逻辑复用 import-ansible.py / import-gpu-ops.py。源文件不动。
用法: python3 scripts/import-hadoop.py [源目录]
"""
import datetime
import pathlib
import re
import shutil
import sys

SRC = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else \
    pathlib.Path('/Users/wangbin/devops/hadoop')
ROOT = pathlib.Path(__file__).resolve().parent.parent
DST = ROOT / 'content' / 'posts'
SERIES = 'Hadoop 3.5.0 运维'
PUBDATE = datetime.date(2026, 12, 2)

# 源文件 -> (slug, title, tags, description, 头部说明)
META = {
    'hadoop-3.5.0-部署运维知识梳理.md': (
        'hadoop-01-deploy-ops',
        'Hadoop 3.5.0（01）：部署、HA 与运维',
        ['Hadoop', 'HDFS', 'YARN'],
        '版本与环境要求、节点角色与集群规划、配置文件体系、安装部署流程、'
        'HDFS QJM 高可用、YARN HA、滚动升级与回滚、DataNode 下线维护、'
        '运维命令速查、监控与安全要点、部署检查清单。',
        '整理自官网文档（docs/r3.5.0 为主，Cluster Setup 页来自 docs/stable，'
        '部署流程与 3.5.0 一致），整理日期 2026-07-28。',
    ),
    'hadoop-3.5.0-网络端口与防火墙矩阵.md': (
        'hadoop-02-network-firewall',
        'Hadoop 3.5.0（02）：网络端口与防火墙矩阵',
        ['Hadoop', '防火墙', '网络'],
        '主动/被动方向定义、官网默认端口总表、随机端口治理、服务间调用链、'
        '按角色的防火墙策略、可直接提交的申请单模板与五元组 CSV、'
        'firewalld/iptables/云安全组落地、Kerberos 下的端口变化、连通性探测脚本与实战案例。',
        '端口默认值全部抓取自官网 r3.5.0 的 hdfs-default.xml / yarn-default.xml / '
        'mapred-default.xml，整理日期 2026-07-28；外部组件（ZooKeeper / Kerberos / '
        '生态组件）端口已单独标注来源，落地前请核对各自文档。',
    ),
    'hadoop-3.5.0-K8s部署可行性与挑战.md': (
        'hadoop-03-kubernetes',
        'Hadoop 上 Kubernetes：可行性、挑战与业界实践',
        ['Hadoop', 'Kubernetes', '容器化'],
        '官方支持边界（为什么方向是反的）、业界三种主流形态、DevOps 视角的挑战清单'
        '（按杀伤力排序）、公开案例、最小可行清单与决策建议。',
        '整理日期 2026-07-28。来源标注：【官方】= hadoop.apache.org 或 ASF 官方资产；'
        '【案例】= 公开工程博客/会议分享；【实践】= 通用工程经验判断，非官方结论。',
    ),
}

SLUG = {
    'hadoop-3.5.0-部署运维知识梳理.md': 'hadoop-01-deploy-ops',
    'hadoop-3.5.0-网络端口与防火墙矩阵.md': 'hadoop-02-network-firewall',
    'hadoop-3.5.0-K8s部署可行性与挑战.md': 'hadoop-03-kubernetes',
}
# 正文里对配套文档的短称呼（用于链接文字）
LABEL = {
    'hadoop-3.5.0-部署运维知识梳理.md': '部署与运维知识梳理',
    'hadoop-3.5.0-网络端口与防火墙矩阵.md': '网络端口与防火墙矩阵',
    'hadoop-3.5.0-K8s部署可行性与挑战.md': 'K8s 部署可行性与挑战',
}
NAV = ('**本系列**：[01 部署、HA 与运维](/posts/hadoop-01-deploy-ops/) · '
       '[02 网络端口与防火墙矩阵](/posts/hadoop-02-network-firewall/) · '
       '[03 上 Kubernetes](/posts/hadoop-03-kubernetes/) · '
       '配套脚本 [hadoop-port-probe.sh](/scripts/hadoop-port-probe.sh)')

# ── 脱敏：公司内网网段 → 通用示例段（保留网段间相对关系，便于读者套用） ──
REDACT = [('10.240.', '10.0.')]

CJK = re.compile(r'[一-鿿]')
SHELL_FIRST = re.compile(
    r'^\s*(?:[$#]\s+\S|(?:hdfs|yarn|mapred|hadoop|kinit|klist|kadmin|ktutil|'
    r'firewall-cmd|iptables|nft|systemctl|service|ss|netstat|nc|ncat|telnet|curl|wget|'
    r'tar|gzip|useradd|groupadd|usermod|chage|mount|umount|mkfs|lsblk|df|du|'
    r'zkServer\.sh|zkCli\.sh|java|javac|export|source|set|cd|mkdir|cp|mv|rm|ls|cat|'
    r'grep|egrep|awk|sed|echo|printf|sort|uniq|xargs|tee|watch|journalctl|'
    r'docker|podman|kubectl|helm|spark-submit|flink|./scripts|bash|sh|python3?)\b)')


def guess_lang(body: str) -> str:
    """保守推断：只有高把握才标语言，其余一律 text（skill 第 2 节第 4 条）。"""
    if any(c in body for c in '┌┐└┘│'):
        return 'text'
    lines = [l for l in body.split('\n') if l.strip()]
    if not lines:
        return 'text'
    first = lines[0].strip()
    # XML / Hadoop 配置
    if first.startswith('<?xml') or '<configuration>' in body or '<property>' in body:
        return 'xml'
    if first.startswith('{') or first.startswith('['):
        # JSON 还是 ini？ini 的 section 行是 [xxx] 且后面是 k=v
        if first.startswith('[') and re.match(r'^\[[\w .:/-]+\]$', first):
            return 'ini'
        return 'json'
    if first.startswith('**') or first.startswith('#') and CJK.search(first):
        return 'text'
    if SHELL_FIRST.match(first):
        return 'bash'
    # properties / cfg：k=v 占多数
    kv = sum(1 for l in lines if re.match(r'^[A-Za-z_][\w.-]*\s*=', l))
    if kv >= 2 and kv >= len(lines) // 2:
        return 'properties' if '.' in lines[0].split('=')[0] else 'ini'
    # YAML
    if re.search(r'^\s*-?\s*[A-Za-z_][\w.-]*:\s', first) or '- name:' in body:
        return 'yaml'
    if re.match(r'^(def |import |from |class )', first):
        return 'python'
    # 表格型速查卡 / 调用链 / CSV：一律 text
    return 'text'


def annotate(text: str) -> str:
    """给无标识围栏补语言。必须三态跟踪：有标识块的结束围栏同样是空标识的 ```。"""
    lines = text.split('\n')
    out, i, n = [], 0, len(lines)
    in_code = False
    while i < n:
        line = lines[i]
        if line.startswith('```'):
            if in_code:
                in_code = False
                out.append(line)
                i += 1
                continue
            if line[3:].strip() == '':
                j = i + 1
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
            in_code = True
            out.append(line)
            i += 1
            continue
        out.append(line)
        i += 1
    return '\n'.join(out)


def linkify_outside_code(text: str) -> str:
    """代码块外的 .md / 脚本引用改成站内链接；代码块内原样保留（读者要能直接跑）。"""
    out, in_code = [], False
    for line in text.split('\n'):
        if line.lstrip().startswith('```'):
            in_code = not in_code
            out.append(line)
            continue
        if in_code:
            out.append(line)
            continue
        for fname, slug in SLUG.items():
            # `xxx.md` 或裸 xxx.md
            line = re.sub(r'`?' + re.escape(fname) + r'`?',
                          f'[{LABEL[fname]}](/posts/{slug}/)', line)
        # 单条 re.sub 一次扫描：替换结果不会被重新扫描，避免生成嵌套链接
        line = re.sub(r'`?scripts/hadoop-port-probe\.sh`?',
                      '[hadoop-port-probe.sh](/scripts/hadoop-port-probe.sh)', line)
        out.append(line)
    return '\n'.join(out)


def strip_head_quotes(text: str, note: str) -> str:
    """删掉文首的连续 > 引用块（整理日期/配套文档/来源标注），换成站内导航块。"""
    lines = text.split('\n')
    i = 0
    while i < len(lines) and not lines[i].startswith('>'):
        i += 1
    j = i
    while j < len(lines) and (lines[j].startswith('>') or lines[j].strip() == ''):
        # 引用块中间允许空行，但遇到正文（非 > 非空）就停
        if lines[j].strip() == '' and j + 1 < len(lines) and not lines[j + 1].startswith('>'):
            break
        j += 1
    block = (f'> {note}\n'
             f'>\n'
             f'> {NAV}')
    return '\n'.join(lines[:i]) + ('\n' if i else '') + block + '\n' + '\n'.join(lines[j:])


def main():
    DST.mkdir(parents=True, exist_ok=True)

    # 探测脚本入 static（脱敏后）
    probe = SRC / 'scripts' / 'hadoop-port-probe.sh'
    if probe.exists():
        s = probe.read_text(encoding='utf-8')
        for a, b in REDACT:
            s = s.replace(a, b)
        dst = ROOT / 'static' / 'scripts'
        dst.mkdir(parents=True, exist_ok=True)
        (dst / 'hadoop-port-probe.sh').write_text(s, encoding='utf-8')
        (dst / 'hadoop-port-probe.sh').chmod(0o755)
        print('  ✓ 探测脚本已脱敏并拷到 static/scripts/hadoop-port-probe.sh')

    for idx, (name, (slug, title, tags, desc, note)) in enumerate(META.items()):
        src = SRC / name
        if not src.exists():
            print(f'  ⚠ 缺源文件 {name}')
            continue
        s = src.read_text(encoding='utf-8')

        for a, b in REDACT:                       # 脱敏
            s = s.replace(a, b)
        s = re.sub(r'^# [^\n]*\n+', '', s, count=1)   # 删一级标题
        s = linkify_outside_code(s)                    # 正文引用 → 站内链接
        s = strip_head_quotes(s, note)                 # 头部引用块 → 系列导航（在 linkify 之后，NAV 不被二次处理）
        s = annotate(s)                                # 代码块语言
        s = s.rstrip() + f'\n\n---\n\n{NAV}\n'          # 文末导航

        date = f'{PUBDATE.isoformat()}T{9 + idx}:00:00+08:00'
        tags_yaml = ', '.join(f'"{t}"' for t in tags)
        fm = (f'---\n'
              f'title: "{title}"\n'
              f'date: {date}\n'
              f'draft: false\n'
              f'description: "{desc}"\n'
              f'tags: [{tags_yaml}]\n'
              f'series: "{SERIES}"\n'
              f'---\n\n')
        (DST / f'{slug}.md').write_text(fm + s, encoding='utf-8')
        print(f'  ✓ {slug}.md  ({len(s)//1024} KB, {date})')

    print(f'\n✅ 共导入 {len(META)} 篇到 {DST}')


if __name__ == '__main__':
    main()
