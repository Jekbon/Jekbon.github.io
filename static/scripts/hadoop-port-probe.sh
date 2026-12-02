#!/usr/bin/env bash
#
# hadoop-port-probe.sh — Apache Hadoop 3.5.0 端口连通性矩阵探测
#
# 用途：
#   1) 防火墙申请单批完后，从指定角色节点验证"应该能连到的"全部目的端口
#   2) 扩容/升级后比对实际监听端口与基线，防止端口漂移
#   3) --emit-request-csv 直接生成防火墙申请单的五元组行（源角色→目的:端口/协议/用途）
#
# 端口默认值来源：hadoop.apache.org/docs/r3.5.0 的 hdfs-default.xml / yarn-default.xml / mapred-default.xml
# 依赖：bash 4+、timeout；nc(可选，用于 UDP 探测)；无其他外部依赖
#
# 用法示例：
#   ./hadoop-port-probe.sh --role worker --nn nn1,nn2 --rm rm1,rm2 --dn dn1,dn2,dn3 --zk zk1,zk2,zk3
#   ./hadoop-port-probe.sh --role client --nn nn1,nn2 --rm rm1,rm2 --dn dn1,dn2,dn3 --jhs jhs1 --ats ats1
#   ./hadoop-port-probe.sh --role mgmt --all-hosts nn1,nn2,rm1,rm2,dn1,dn2,dn3,jhs1,ats1,zk1,zk2,zk3
#   ./hadoop-port-probe.sh --role worker --emit-request-csv > fw-request-worker.csv
#   ./hadoop-port-probe.sh --list-ports            # 打印本脚本内置的端口基线
#
set -uo pipefail

VERSION="1.0.0"
TIMEOUT=3                       # 单端口探测超时（秒）
CSV_OUT=""
EMIT_REQUEST=0
LIST_PORTS=0
ROLE=""

# ---- 主机列表（逗号分隔）----
NN_HOSTS=""; RM_HOSTS=""; DN_HOSTS=""; ZK_HOSTS=""; JN_HOSTS=""
JHS_HOSTS=""; ATS_HOSTS=""; KDC_HOSTS=""; DNS_HOSTS=""; NTP_HOSTS=""
ALL_HOSTS=""; PEER_NN=""; SSH_ALLOWED=""

# ---- 端口基线（可用环境变量覆盖，与集群 site.xml 保持一致）----
# HDFS
NN_RPC="${NN_RPC:-8020}"                     # dfs.namenode.rpc-address（默认空，描述默认 8020）
NN_SERVICERPC="${NN_SERVICERPC-8022}"   # 用 ${VAR-default} 而非 ${VAR:-default}：显式置空(NN_SERVICERPC=)才能跳过该项       # dfs.namenode.servicerpc-address：官方【无默认端口】，未配置时回退到 NN_RPC(8020)。
                                             # 8022 只是本文自选示例（网传 9820 在 Hadoop 源码/default.xml 中不存在）。
                                             # 请改成你集群实际配置值；设为空字符串 NN_SERVICERPC= 则跳过该项。
NN_HTTP="${NN_HTTP:-9870}"                   # dfs.namenode.http-address
NN_HTTPS="${NN_HTTPS:-9871}"                 # dfs.namenode.https-address
DN_DATA="${DN_DATA:-9866}"                   # dfs.datanode.address ★数据面
DN_IPC="${DN_IPC:-9867}"                     # dfs.datanode.ipc.address
DN_HTTP="${DN_HTTP:-9864}"                   # dfs.datanode.http.address
DN_HTTPS="${DN_HTTPS:-9865}"                 # dfs.datanode.https.address
DN_PROXY="${DN_PROXY:-9863}"                 # dfs.datanode.http.internal-proxy.port（默认 0=随机，需固定）
JN_RPC="${JN_RPC:-8485}"                     # dfs.journalnode.rpc-address
JN_HTTP="${JN_HTTP:-8480}"                   # dfs.journalnode.http-address
ZKFC_RPC="${ZKFC_RPC:-8019}"                 # dfs.ha.zkfc.port
SNN_HTTP="${SNN_HTTP:-9868}"                 # dfs.namenode.secondary.http-address
BAL_HTTP="${BAL_HTTP:-8590}"                 # dfs.balancer.http-address
# YARN
RM_SUBMIT="${RM_SUBMIT:-8032}"               # yarn.resourcemanager.address ★
RM_SCHED="${RM_SCHED:-8030}"                 # yarn.resourcemanager.scheduler.address ★
RM_TRACKER="${RM_TRACKER:-8031}"             # yarn.resourcemanager.resource-tracker.address ★
RM_ADMIN="${RM_ADMIN:-8033}"                 # yarn.resourcemanager.admin.address
RM_HTTP="${RM_HTTP:-8088}"                   # yarn.resourcemanager.webapp.address
RM_HTTPS="${RM_HTTPS:-8090}"                 # yarn.resourcemanager.webapp.https.address
NM_ADDR="${NM_ADDR:-45454}"                  # yarn.nodemanager.address（默认 :0 随机，必须固定）★
NM_LOCALIZER="${NM_LOCALIZER:-8040}"         # yarn.nodemanager.localizer.address
NM_HTTP="${NM_HTTP:-8042}"                   # yarn.nodemanager.webapp.address
NM_HTTPS="${NM_HTTPS:-8044}"                 # yarn.nodemanager.webapp.https.address
NM_SHUFFLE="${NM_SHUFFLE:-13562}"            # mapreduce.shuffle.port（ShuffleHandler 跑在 NM 上）★
NM_COLLECTOR="${NM_COLLECTOR:-8048}"         # yarn.nodemanager.collector-service.address（ATS v2）
ATS_RPC="${ATS_RPC:-10200}"                  # yarn.timeline-service.address
ATS_HTTP="${ATS_HTTP:-8188}"                 # yarn.timeline-service.webapp.address
ATS_HTTPS="${ATS_HTTPS:-8190}"               # yarn.timeline-service.webapp.https.address
# MapReduce JobHistory
JHS_RPC="${JHS_RPC:-10020}"                  # mapreduce.jobhistory.address
JHS_HTTP="${JHS_HTTP:-19888}"                # mapreduce.jobhistory.webapp.address
JHS_ADMIN="${JHS_ADMIN:-10033}"              # mapreduce.jobhistory.admin.address
# 外部组件
ZK_CLIENT="${ZK_CLIENT:-2181}"               # ZooKeeper client
ZK_PEER="${ZK_PEER:-2888}"                   # ZooKeeper follower->leader
ZK_ELECTION="${ZK_ELECTION:-3888}"           # ZooKeeper leader election
KDC_PORT="${KDC_PORT:-88}"                   # Kerberos KDC (TCP+UDP)
KPASSWD_PORT="${KPASSWD_PORT:-464}"          # kpasswd (TCP+UDP)
KADMIN_PORT="${KADMIN_PORT:-749}"            # kadmin
DNS_PORT="${DNS_PORT:-53}"                   # DNS (TCP+UDP)
NTP_PORT="${NTP_PORT:-123}"                  # NTP (UDP)
SSH_PORT="${SSH_PORT:-22}"                   # SSH（含 sshfence）

# ---- 统计 ----
TOTAL=0; OK=0; FAIL=0; SKIP=0; WARN=0
WARN_LIST=()
FAIL_LIST=()

usage() {
  cat <<USAGE
hadoop-port-probe.sh v${VERSION} — Hadoop 3.5.0 端口连通性矩阵探测

角色（--role，必选，除 --list-ports/--emit-request-csv 外）：
  client   客户端/网关机：NN RPC、DN 数据面、RM 提交、Web UI
  worker   DataNode+NodeManager：NN/RM/DN 互访、shuffle、容器管理、ZK、基础依赖
  nn       NameNode(含 ZKFC)：DN IPC、JN、ZK、对端 NN、fencing SSH
  rm       ResourceManager：NN、ZK、ATS
  jhs      JobHistory Server：NN RPC + DN 数据面
  ats      Timeline Server：NN RPC + DN 数据面
  mgmt     监控/堡垒机：所有节点的 Web UI + SSH

主机列表（逗号分隔，按角色需要）：
  --nn HOSTS        NameNode（HA 填全部）        --rm HOSTS        ResourceManager（HA 填全部）
  --dn HOSTS        DataNode（可填网段代表节点）  --zk HOSTS        ZooKeeper
  --jn HOSTS        JournalNode                  --jhs HOSTS       JobHistory Server
  --ats HOSTS       Timeline Server              --kdc HOSTS       Kerberos KDC
  --dns HOSTS       DNS 服务器                   --ntp HOSTS       NTP 源
  --all-hosts HOSTS mgmt 角色：所有需采集 Web UI 的节点
  --peer-nn HOSTS   nn 角色：对端 NameNode（fencing/SSH 探测）

选项：
  --timeout SEC     单端口超时（默认 ${TIMEOUT}s）
  --csv FILE        结果另存 CSV（留档/变更闭环证据）
  --emit-request-csv 不探测，输出防火墙申请单五元组行到 stdout
  --list-ports      打印内置端口基线后退出
  -h|--help         本帮助

退出码：0=全部 OK  1=存在 FAIL  2=参数错误

探测后端（自动选择，可用环境变量 PROBE_MODE=nc|timeout|bash 强制）：
  nc       优先（macOS 自带；Linux 装了 netcat/nmap-ncat 时同样优先）
  timeout  Linux coreutils 的 timeout + bash /dev/tcp
  bash     纯 bash TMOUT 兜底。注意：DROP 型防火墙下 TMOUT 未必能截断 connect，
           可能挂到 OS 默认连接超时（约 75s）；Linux 上建议确保 nc 或 timeout 至少有一个
  （curl 不可用作探测后端：telnet:// 对开放端口也会因 -m 超时返回 28）

注意：UDP 探测需要 nc；无 nc 时 UDP 项标记 SKIP（NTP/DNS/KDC-UDP 请用 ntpdate/dig/kinit 单独验证）。
USAGE
}

list_ports() {
  cat <<PORTS
Hadoop 3.5.0 端口基线（官网 r3.5.0 default.xml；可用同名环境变量覆盖）

HDFS
  ${NN_RPC}/tcp    NN RPC 客户端            dfs.namenode.rpc-address
  ${NN_SERVICERPC}/tcp    NN servicerpc(可选项:官方无默认端口,未配则回退 ${NN_RPC})  dfs.namenode.servicerpc-address
  ${NN_HTTP}/tcp    NN Web UI/JMX            dfs.namenode.http-address
  ${NN_HTTPS}/tcp    NN Web UI(HTTPS)         dfs.namenode.https-address
  ${DN_DATA}/tcp  ★ DN 数据传输              dfs.datanode.address
  ${DN_IPC}/tcp    DN IPC(块恢复/dfsadmin/短路读)  dfs.datanode.ipc.address
  ${DN_HTTP}/tcp    DN Web UI/JMX            dfs.datanode.http.address
  ${DN_HTTPS}/tcp    DN Web UI(HTTPS)         dfs.datanode.https.address
  ${DN_PROXY}/tcp    DN 内部HTTP代理(默认0随机,需固定)  dfs.datanode.http.internal-proxy.port
  ${JN_RPC}/tcp    JournalNode RPC(HA命脉)   dfs.journalnode.rpc-address
  ${JN_HTTP}/tcp    JournalNode Web UI       dfs.journalnode.http-address
  ${ZKFC_RPC}/tcp    ZKFC RPC(haadmin)        dfs.ha.zkfc.port
  ${SNN_HTTP}/tcp    SecondaryNN Web UI(非HA)  dfs.namenode.secondary.http-address
  ${BAL_HTTP}/tcp    Balancer Web UI(asService) dfs.balancer.http-address

YARN
  ${RM_SUBMIT}/tcp  ★ RM 作业提交(客户端)     yarn.resourcemanager.address
  ${RM_SCHED}/tcp  ★ RM 调度(AM->RM)         yarn.resourcemanager.scheduler.address
  ${RM_TRACKER}/tcp  ★ RM 资源心跳(NM->RM)     yarn.resourcemanager.resource-tracker.address
  ${RM_ADMIN}/tcp    RM admin(rmadmin)        yarn.resourcemanager.admin.address
  ${RM_HTTP}/tcp    RM Web UI/REST           yarn.resourcemanager.webapp.address
  ${RM_HTTPS}/tcp    RM Web UI(HTTPS)         yarn.resourcemanager.webapp.https.address
  ${NM_ADDR}/tcp  ★ NM 容器管理(默认:0随机,必须固定)  yarn.nodemanager.address
  ${NM_LOCALIZER}/tcp    NM localizer(本机容器)  yarn.nodemanager.localizer.address
  ${NM_HTTP}/tcp    NM Web UI/容器日志        yarn.nodemanager.webapp.address
  ${NM_HTTPS}/tcp    NM Web UI(HTTPS)         yarn.nodemanager.webapp.https.address
  ${NM_SHUFFLE}/tcp  ★ MR shuffle(跨节点拉map输出)  mapreduce.shuffle.port
  ${NM_COLLECTOR}/tcp    NM ATSv2 collector     yarn.nodemanager.collector-service.address
  ${ATS_RPC}/tcp    Timeline Server RPC      yarn.timeline-service.address
  ${ATS_HTTP}/tcp    Timeline Server Web UI   yarn.timeline-service.webapp.address
  ${ATS_HTTPS}/tcp    Timeline Server HTTPS    yarn.timeline-service.webapp.https.address

MapReduce JobHistory
  ${JHS_RPC}/tcp    JHS IPC                  mapreduce.jobhistory.address
  ${JHS_HTTP}/tcp    JHS Web UI               mapreduce.jobhistory.webapp.address
  ${JHS_ADMIN}/tcp    JHS admin                mapreduce.jobhistory.admin.address

外部组件（非 Hadoop 官网，标准默认值）
  ${ZK_CLIENT}/tcp    ZooKeeper client         2181
  ${ZK_PEER}/tcp    ZooKeeper follower->leader 2888
  ${ZK_ELECTION}/tcp    ZooKeeper leader election 3888
  ${KDC_PORT}/tcp+udp  Kerberos KDC            88
  ${KPASSWD_PORT}/tcp+udp  kpasswd             464
  ${KADMIN_PORT}/tcp    kadmin                 749
  ${DNS_PORT}/tcp+udp  DNS                     53
  ${NTP_PORT}/udp    NTP                       123
  ${SSH_PORT}/tcp    SSH（含 ZKFC sshfence）    22
PORTS
}

# ---- 探测原语（多后端自适应，避免 macOS 无 timeout 导致误判 FAIL）----
# 优先级：nc(-z -w) > timeout+bash /dev/tcp > 纯 bash TMOUT
# 可用环境变量 PROBE_MODE=nc|timeout|bash 强制指定后端
# nc 能力检测：BSD nc 的 -z 挤在参数簇里（usage 形如 [-46AacCDdEFhklMnOortUuvz]），
# 无法靠正则识别，改为功能性探测——不支持 -z 时 nc 会打印 usage。
nc_supports_z() {
  command -v nc >/dev/null 2>&1 || return 1
  local out
  out="$(nc -z -w 1 127.0.0.1 1 2>&1)"   # 端口 1 几乎必然关闭，只看是否报 usage
  [[ "${out}" != *[Uu]sage* ]]
}

# 注意：curl telnet:// 对"开放端口"也会因 -m 超时返回 28，无法用作连通性探测，故不纳入后端链。
detect_probe_mode() {
  if [[ -n "${PROBE_MODE:-}" ]]; then echo "${PROBE_MODE}"; return; fi
  if nc_supports_z; then echo nc; return; fi
  if command -v timeout >/dev/null 2>&1; then echo timeout; return; fi
  echo bash
}
PROBE_MODE="$(detect_probe_mode)"

# 强制指定的后端若在本机不可用，必须回退并告警：
# 否则每个端口都会因 "command not found"(rc=127) 被判为 FAIL，
# 让运维误以为防火墙规则缺失（假阴性比漏测更危险）。
fallback_mode() {   # 排除 $1 后的次优后端
  local skip="${1:-}"
  if [[ "$skip" != nc && "$skip" != bash ]] && nc_supports_z; then echo nc; return; fi
  if [[ "$skip" != nc ]] && nc_supports_z; then echo nc; return; fi
  if [[ "$skip" != timeout ]] && command -v timeout >/dev/null 2>&1; then echo timeout; return; fi
  echo bash
}

validate_probe_mode() {
  local fb
  case "${PROBE_MODE}" in
    nc)
      if ! nc_supports_z; then
        fb="$(fallback_mode nc)"
        echo "警告：PROBE_MODE=nc 但本机 nc 不支持 -z，已回退到 ${fb}" >&2
        PROBE_MODE="${fb}"
      fi ;;
    timeout)
      if ! command -v timeout >/dev/null 2>&1; then
        fb="$(fallback_mode timeout)"
        echo "警告：PROBE_MODE=timeout 但本机无 timeout 命令（macOS 默认不带），已回退到 ${fb}" >&2
        PROBE_MODE="${fb}"
      fi ;;
    bash) : ;;
    *)
      local bad="${PROBE_MODE}"
      PROBE_MODE=""                 # 先清空，否则 detect_probe_mode 会把这个非法值又读回来
      fb="$(detect_probe_mode)"
      echo "警告：未知 PROBE_MODE='${bad}'，已重新自动检测为 ${fb}" >&2
      PROBE_MODE="${fb}" ;;
  esac
}

probe_tcp() {  # $1=host $2=port  -> 0 通 / 1 不通
  local h=$1 p=$2
  case "${PROBE_MODE}" in
    nc)      nc -z -w "${TIMEOUT}" "${h}" "${p}" >/dev/null 2>&1 ;;
    timeout) timeout "${TIMEOUT}" bash -c "exec 3<>/dev/tcp/${h}/${p}" 2>/dev/null ;;
    *)       TMOUT="${TIMEOUT}" bash -c "exec 3<>/dev/tcp/${h}/${p}" 2>/dev/null ;;
  esac
}

probe_udp() {  # $1=host $2=port  -> 0 通 / 1 不通 / 2 无法探测(无 nc)
  local h=$1 p=$2
  command -v nc >/dev/null 2>&1 || return 2
  # UDP 无连接：nc -z 对 UDP 只能判断"未收到 ICMP 不可达"，结果偏乐观，仅作参考
  timeout "${TIMEOUT}" nc -u -z -w "${TIMEOUT}" "${h}" "${p}" >/dev/null 2>&1
  return $?
}

# ---- 金丝雀预检：识别"连不存在的主机都能连通"的假阳性环境 ----
# 真实网络里同样会踩：通配 DNS、强制门户(captive portal)、透明代理、某些容器网络。
# 一旦命中，TCP 探测的 OK 结果不可信，必须改用具体 IP 复测或做应用层校验。
SANITY_WARN=0
preflight_sanity() {
  local canary="hadoop-probe-canary-${RANDOM}${RANDOM}.invalid"
  if probe_tcp "${canary}" 9 2>/dev/null; then
    SANITY_WARN=1
    cat >&2 <<WARN

⚠ 金丝雀预检未通过：不存在的主机 ${canary}:9 竟然"连通"。
  说明当前网络存在通配 DNS / 透明代理 / 强制门户，TCP 探测会产生**假阳性**。
  本次所有 [ OK ] 结果均不可信，请改用以下方式复测：
    1) 用具体 IP 而非主机名（绕过通配 DNS）：--nn 10.0.30.11 --dn 10.0.20.21
    2) 在目标网段内的真实节点上执行本脚本（不要在跳板机/容器/沙箱里跑）
    3) 对 HTTP 端口做应用层校验：curl -s http://<nn>:9870/jmx | grep -q Hadoop
WARN
  fi
}

now_ms() { python3 -c 'import time;print(int(time.time()*1000))' 2>/dev/null || date +%s000; }

# ---- 结果记录 ----
record() {  # $1=target $2=port $3=proto $4=service $5=result $6=latency_ms $7=direction
  local target=$1 port=$2 proto=$3 svc=$4 res=$5 lat=$6 dir=$7
  TOTAL=$((TOTAL+1))
  case "$res" in
    OK)   OK=$((OK+1));   printf '  \033[32m[ OK ]\033[0m %-28s %-6s/%-4s %-42s %sms\n' "$target" "$port" "$proto" "$svc" "$lat" ;;
    FAIL) FAIL=$((FAIL+1)); FAIL_LIST+=("${dir} ${target}:${port}/${proto} (${svc})")
          printf '  \033[31m[FAIL]\033[0m %-28s %-6s/%-4s %-42s %sms\n' "$target" "$port" "$proto" "$svc" "$lat" ;;
    SKIP) SKIP=$((SKIP+1)); printf '  \033[33m[SKIP]\033[0m %-28s %-6s/%-4s %-42s (无 nc，UDP 未探测)\n' "$target" "$port" "$proto" "$svc" ;;
    WARN) WARN=$((WARN+1)); WARN_LIST+=("${dir} ${target}:${port}/${proto} (${svc})")
          printf '  \033[35m[WARN]\033[0m %-28s %-6s/%-4s %-42s %sms (可选项未连通，不影响退出码)\n' "$target" "$port" "$proto" "$svc" "$lat" ;;
  esac
  if [[ -n "$CSV_OUT" ]]; then
    printf '%s,%s,%s,%s,%s,%s,%s,%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${ROLE}" "$(hostname -f 2>/dev/null || hostname)" "$target" "$port" "$proto" "$res" "$lat" >> "$CSV_OUT"
  fi
}

check_tcp() {  # $1=host $2=port $3=service $4=direction
  local h=$1 p=$2 svc=$3 dir=${4:-egress}
  local t0 t1 lat res
  t0=$(now_ms)
  if probe_tcp "$h" "$p"; then res=OK; else res=FAIL; fi
  t1=$(now_ms); lat=$((t1-t0))
  record "$h" "$p" "tcp" "$svc" "$res" "$lat" "$dir"
}

check_udp() {  # $1=host $2=port $3=service
  local h=$1 p=$2 svc=$3
  local t0 t1 lat res
  t0=$(now_ms)
  probe_udp "$h" "$p"; local rc=$?
  t1=$(now_ms); lat=$((t1-t0))
  case $rc in 0) res=OK ;; 2) res=SKIP ;; *) res=FAIL ;; esac
  record "$h" "$p" "udp" "$svc" "$res" "$lat" "egress"
}

check_tcp_opt() {  # 可选项：不通记 WARN（不计入退出码）。用于"未配置就不该通"的端口
  local h=$1 p=$2 svc=$3 dir=${4:-egress}
  local t0 t1 lat res
  t0=$(now_ms)
  if probe_tcp "$h" "$p"; then res=OK; else res=WARN; fi
  t1=$(now_ms); lat=$((t1-t0))
  record "$h" "$p" "tcp" "$svc" "$res" "$lat" "$dir"
}

split_hosts() { echo "$1" | tr ',' ' ' | xargs -n1 2>/dev/null | sed '/^$/d'; }

require_hosts() {  # $1=var值 $2=参数名
  if [[ -z "$1" ]]; then
    echo "错误：角色 '${ROLE}' 需要 --$2 参数" >&2
    echo "用 --help 查看各角色所需的主机列表" >&2
    exit 2
  fi
}

# ---- 各角色探测矩阵 ----
probe_client() {
  require_hosts "$NN_HOSTS" nn; require_hosts "$RM_HOSTS" rm; require_hosts "$DN_HOSTS" dn
  echo "== [client] HDFS 元数据面：CLIENT -> NN:${NN_RPC} =="
  for h in $(split_hosts "$NN_HOSTS"); do check_tcp "$h" "$NN_RPC" "NN RPC 元数据(fs.defaultFS)"; done
  echo "== [client] HDFS 数据面：CLIENT -> DN:${DN_DATA} ★最常被漏批 =="
  for h in $(split_hosts "$DN_HOSTS"); do check_tcp "$h" "$DN_DATA" "DN 数据传输(读写块)"; done
  echo "== [client] YARN 提交：CLIENT -> RM:${RM_SUBMIT} =="
  for h in $(split_hosts "$RM_HOSTS"); do check_tcp "$h" "$RM_SUBMIT" "RM 作业提交"; done
  echo "== [client] Web UI（浏览器直达，非反向代理）=="
  for h in $(split_hosts "$NN_HOSTS"); do check_tcp "$h" "$NN_HTTP" "NN Web UI"; done
  for h in $(split_hosts "$RM_HOSTS"); do check_tcp "$h" "$RM_HTTP" "RM Web UI"; done
  for h in $(split_hosts "$DN_HOSTS"); do check_tcp "$h" "$DN_HTTP" "DN Web UI(NN UI 跳转)"; done
  [[ -n "$JHS_HOSTS" ]] && for h in $(split_hosts "$JHS_HOSTS"); do check_tcp "$h" "$JHS_HTTP" "JobHistory Web UI"; done
  [[ -n "$ATS_HOSTS" ]] && for h in $(split_hosts "$ATS_HOSTS"); do check_tcp "$h" "$ATS_HTTP" "Timeline Server Web UI"; done
  probe_common_deps
}

probe_worker() {
  require_hosts "$NN_HOSTS" nn; require_hosts "$RM_HOSTS" rm; require_hosts "$DN_HOSTS" dn
  echo "== [worker] DN -> NN：心跳/块报告（HA 下需连每一个 NN）=="
  for h in $(split_hosts "$NN_HOSTS"); do
    check_tcp "$h" "$NN_RPC" "NN RPC(心跳/块报告;未配 servicerpc 时也走这里)"
    if [[ -n "$NN_SERVICERPC" ]]; then
      check_tcp_opt "$h" "$NN_SERVICERPC" "NN servicerpc(可选项:仅当集群显式配置了独立端口)"
    fi
  done
  echo "== [worker] NM -> RM：资源心跳 ${RM_TRACKER}；AM -> RM：调度 ${RM_SCHED} =="
  for h in $(split_hosts "$RM_HOSTS"); do
    check_tcp "$h" "$RM_TRACKER" "NM->RM resource-tracker 心跳"
    check_tcp "$h" "$RM_SCHED"   "AM->RM scheduler 资源协商"
    check_tcp "$h" "$RM_SUBMIT"  "本机客户端->RM 提交(如有)"
  done
  echo "== [worker] 东西向：DN<->DN 数据面 ${DN_DATA}（复制/balancer/decommission）=="
  for h in $(split_hosts "$DN_HOSTS"); do check_tcp "$h" "$DN_DATA" "DN 数据传输(节点间复制)"; done
  echo "== [worker] 东西向：shuffle ${NM_SHUFFLE} + 容器管理 ${NM_ADDR}（需已固定端口）=="
  for h in $(split_hosts "$DN_HOSTS"); do
    check_tcp "$h" "$NM_SHUFFLE" "MR shuffle(跨节点拉 map 输出)"
    check_tcp "$h" "$NM_ADDR"    "NM ContainerManager(yarn.nodemanager.address)"
  done
  echo "== [worker] 日志聚合：NM -> NN/DN 写 HDFS =="
  for h in $(split_hosts "$NN_HOSTS"); do check_tcp "$h" "$NN_RPC" "日志聚合->NN 元数据"; done
  echo "== [worker] ATS 事件上报 =="
  [[ -n "$ATS_HOSTS" ]] && for h in $(split_hosts "$ATS_HOSTS"); do check_tcp "$h" "$ATS_RPC" "Timeline Server RPC"; done
  echo "== [worker] ZooKeeper（若本机有 ZK 客户端需求）=="
  [[ -n "$ZK_HOSTS" ]] && for h in $(split_hosts "$ZK_HOSTS"); do check_tcp "$h" "$ZK_CLIENT" "ZooKeeper client"; done
  probe_common_deps
}

probe_nn() {
  require_hosts "$DN_HOSTS" dn
  echo "== [nn] NN -> DN：块恢复 / reconfig / shutdownDatanode 指令 =="
  for h in $(split_hosts "$DN_HOSTS"); do check_tcp "$h" "$DN_IPC" "DN IPC(块恢复/dfsadmin DN级命令)"; done
  echo "== [nn] ZKFC -> ZooKeeper：会话与选举（HA 命脉）=="
  if [[ -n "$ZK_HOSTS" ]]; then for h in $(split_hosts "$ZK_HOSTS"); do check_tcp "$h" "$ZK_CLIENT" "ZooKeeper client(ZKFC 会话)"; done
  else echo "  (未提供 --zk，跳过)"; fi
  echo "== [nn] NN -> JournalNode：写/tail edits（需多数派可达）=="
  if [[ -n "$JN_HOSTS" ]]; then for h in $(split_hosts "$JN_HOSTS"); do check_tcp "$h" "$JN_RPC" "JournalNode RPC(edits 同步)"; done
  else echo "  (未提供 --jn，跳过)"; fi
  echo "== [nn] NN <-> 对端 NN：bootstrapStandby / failover 探测 / fencing SSH =="
  if [[ -n "$PEER_NN" ]]; then
    for h in $(split_hosts "$PEER_NN"); do
      check_tcp "$h" "$NN_RPC"  "对端 NN RPC(状态探测)"
      check_tcp "$h" "$ZKFC_RPC" "对端 ZKFC RPC(haadmin)"
      check_tcp "$h" "$SSH_PORT" "SSH(sshfence 隔离旧 Active；改用 IPMI fencing 可删)"
    done
  else echo "  (未提供 --peer-nn，跳过)"; fi
  echo "== [nn] NN -> DN 数据面（balancer/mover 协调、fsck 校验）=="
  for h in $(split_hosts "$DN_HOSTS"); do check_tcp "$h" "$DN_DATA" "DN 数据传输"; done
  probe_common_deps
}

probe_rm() {
  echo "== [rm] RM -> ZooKeeper：HA 选举 + ZKRMStateStore =="
  if [[ -n "$ZK_HOSTS" ]]; then for h in $(split_hosts "$ZK_HOSTS"); do check_tcp "$h" "$ZK_CLIENT" "ZooKeeper client"; done
  else echo "  (未提供 --zk，跳过)"; fi
  echo "== [rm] RM -> HDFS：状态存储 / 日志聚合目录 =="
  if [[ -n "$NN_HOSTS" ]]; then for h in $(split_hosts "$NN_HOSTS"); do check_tcp "$h" "$NN_RPC" "NN RPC"; done; fi
  if [[ -n "$DN_HOSTS" ]]; then for h in $(split_hosts "$DN_HOSTS"); do check_tcp "$h" "$DN_DATA" "DN 数据传输"; done; fi
  echo "== [rm] RM -> ATS：事件发布 =="
  [[ -n "$ATS_HOSTS" ]] && for h in $(split_hosts "$ATS_HOSTS"); do check_tcp "$h" "$ATS_RPC" "Timeline Server RPC"; done
  echo "== [rm] RM <-> 对端 RM：HA 状态查询 / Web 重定向 =="
  if [[ -n "$RM_HOSTS" ]]; then
    for h in $(split_hosts "$RM_HOSTS"); do
      check_tcp "$h" "$RM_ADMIN" "对端 RM admin(rmadmin -getServiceState)"
      check_tcp "$h" "$RM_HTTP"  "对端 RM Web(standby 302 到 active)"
    done
  fi
  probe_common_deps
}

probe_jhs_or_ats() {  # JHS 与 ATS 都只需读 HDFS
  require_hosts "$NN_HOSTS" nn; require_hosts "$DN_HOSTS" dn
  echo "== [${ROLE}] -> HDFS：读历史/事件文件（NN 元数据 + DN 数据面）=="
  for h in $(split_hosts "$NN_HOSTS"); do check_tcp "$h" "$NN_RPC" "NN RPC(元数据)"; done
  for h in $(split_hosts "$DN_HOSTS"); do check_tcp "$h" "$DN_DATA" "DN 数据传输(读文件)"; done
  probe_common_deps
}

probe_mgmt() {
  require_hosts "$ALL_HOSTS" all-hosts
  echo "== [mgmt] SSH 运维通道 =="
  for h in $(split_hosts "$ALL_HOSTS"); do check_tcp "$h" "$SSH_PORT" "SSH 运维登录/配置分发"; done
  echo "== [mgmt] Web UI / JMX 采集（HTTP）=="
  for h in $(split_hosts "$ALL_HOSTS"); do
    for p in "$NN_HTTP" "$DN_HTTP" "$JN_HTTP" "$RM_HTTP" "$NM_HTTP" "$JHS_HTTP" "$ATS_HTTP" "$SNN_HTTP" "$BAL_HTTP"; do
      check_tcp "$h" "$p" "Web UI/JMX 采集"
    done
  done
  echo "== [mgmt] 管理端口（巡检脚本）=="
  for h in $(split_hosts "$ALL_HOSTS"); do
    check_tcp "$h" "$NN_RPC"  "dfsadmin 巡检(-report/fsck)"
    check_tcp "$h" "$RM_ADMIN" "yarn rmadmin 巡检/HA 切换"
    check_tcp "$h" "$ZKFC_RPC" "hdfs haadmin 巡检"
  done
  probe_common_deps
}

probe_common_deps() {
  echo "== [common] 基础依赖：DNS / NTP / Kerberos（全链路前提）=="
  if [[ -n "$DNS_HOSTS" ]]; then
    for h in $(split_hosts "$DNS_HOSTS"); do check_tcp "$h" "$DNS_PORT" "DNS(FQDN 解析)"; check_udp "$h" "$DNS_PORT" "DNS(FQDN 解析)"; done
  else echo "  (未提供 --dns，跳过；Hadoop 全链路依赖 FQDN，务必单独验证)"; fi
  if [[ -n "$NTP_HOSTS" ]]; then
    for h in $(split_hosts "$NTP_HOSTS"); do check_udp "$h" "$NTP_PORT" "NTP(Kerberos 强依赖时钟同步)"; done
  else echo "  (未提供 --ntp，跳过；Kerberos 环境时钟偏差>5min 直接认证失败)"; fi
  if [[ -n "$KDC_HOSTS" ]]; then
    for h in $(split_hosts "$KDC_HOSTS"); do
      check_tcp "$h" "$KDC_PORT" "Kerberos KDC(票据)"
      check_udp "$h" "$KDC_PORT" "Kerberos KDC(票据)"
      check_tcp "$h" "$KPASSWD_PORT" "kpasswd(改密)"
    done
  else echo "  (未提供 --kdc，跳过；非 Kerberos 环境可忽略)"; fi
}

# ---- 生成防火墙申请单五元组行 ----
emit_request_csv() {
  echo "src_role,dst_role,dst_host_or_cidr,dst_port,proto,direction,service_or_property,reason,necessity"
  local rows=(
    # HDFS 核心
    "client,namenode,\${NN_CIDR},${NN_RPC},tcp,egress,dfs.namenode.rpc-address,HDFS 元数据 RPC(fs.defaultFS),必须"
    "client,datanode,\${DN_CIDR},${DN_DATA},tcp,egress,dfs.datanode.address,HDFS 数据面直连 DN 读写(NN 不经手数据),必须"
    "datanode,namenode,\${NN_CIDR},${NN_RPC},tcp,egress,dfs.namenode.rpc-address,DN 心跳与块报告(HA 下需连每个 NN),必须"
    "datanode,namenode,\${NN_CIDR},${NN_SERVICERPC},tcp,egress,dfs.namenode.servicerpc-address,DN 专用 servicerpc(官方无默认端口、未配置则回退 8020；此处 8022 为自选示例，需与实际配置一致),建议(仅当显式配置)"
    "datanode,datanode,\${DN_CIDR},${DN_DATA},tcp,双向,dfs.datanode.address,副本 pipeline 复制/balancer/decommission 重复制(东西向网状),必须"
    "namenode,datanode,\${DN_CIDR},${DN_IPC},tcp,egress,dfs.datanode.ipc.address,块恢复/reconfig/shutdownDatanode 指令,必须"
    "namenode,datanode,\${DN_CIDR},${DN_DATA},tcp,egress,dfs.datanode.address,balancer/mover 协调与 fsck 校验,必须"
    "namenode,journalnode,\${JN_CIDR},${JN_RPC},tcp,egress,dfs.journalnode.rpc-address,Active 写 edits / Standby tail edits(需多数派),必须(HA)"
    "namenode,zookeeper,\${ZK_CIDR},${ZK_CLIENT},tcp,egress,ZooKeeper client,ZKFC 会话保持与 Active 选举,必须(HA)"
    "namenode,namenode,\${PEER_NN},${SSH_PORT},tcp,egress,dfs.ha.fencing.methods=sshfence,ZKFC 隔离故障 Active(fuser 杀端口进程);改用 shell/IPMI 可删,必须(HA+sshfence)"
    "namenode,namenode,\${PEER_NN},${ZKFC_RPC},tcp,egress,dfs.ha.zkfc.port,hdfs haadmin 状态查询与手动 failover,必须(HA)"
    "namenode,namenode,\${PEER_NN},${NN_RPC},tcp,egress,dfs.namenode.rpc-address,bootstrapStandby 与对端状态探测,必须(HA)"
    "zookeeper,zookeeper,\${ZK_CIDR},${ZK_PEER},tcp,双向,ZooKeeper peer,ZK 集群内数据同步(follower->leader),必须(HA)"
    "zookeeper,zookeeper,\${ZK_CIDR},${ZK_ELECTION},tcp,双向,ZooKeeper election,ZK leader 选举,必须(HA)"
    # YARN 核心
    "client,resourcemanager,\${RM_CIDR},${RM_SUBMIT},tcp,egress,yarn.resourcemanager.address,作业提交(HA 需覆盖所有 RM),必须"
    "nodemanager,resourcemanager,\${RM_CIDR},${RM_TRACKER},tcp,egress,yarn.resourcemanager.resource-tracker.address,NM 资源心跳上报并拉取容器调度指令(pull 模型),必须"
    "appmaster,resourcemanager,\${RM_CIDR},${RM_SCHED},tcp,egress,yarn.resourcemanager.scheduler.address,AM 申请/释放容器资源,必须"
    "nodemanager,nodemanager,\${DN_CIDR},${NM_ADDR},tcp,双向,yarn.nodemanager.address,AM 跨节点管理容器(默认:0随机，必须固定后申请),必须"
    "nodemanager,nodemanager,\${DN_CIDR},${NM_SHUFFLE},tcp,双向,mapreduce.shuffle.port,MapReduce shuffle 跨节点拉取 map 输出,必须(MR)"
    "appmaster,nodemanager,\${LOCAL},${NM_LOCALIZER},tcp,egress,yarn.nodemanager.localizer.address,容器资源本地化(下载 jar/依赖),必须"
    "ops,resourcemanager,\${MGMT_CIDR},${RM_ADMIN},tcp,egress,yarn.resourcemanager.admin.address,yarn rmadmin 巡检与 HA 切换,必须"
    "resourcemanager,zookeeper,\${ZK_CIDR},${ZK_CLIENT},tcp,egress,ZooKeeper client,RM HA 内嵌选举 + ZKRMStateStore 状态存储,必须(HA)"
    "resourcemanager,resourcemanager,\${RM_CIDR},${RM_ADMIN},tcp,双向,yarn.resourcemanager.admin.address,RM HA 对端状态查询,必须(HA)"
    "nodemanager,timeline,\${ATS_CIDR},${ATS_RPC},tcp,egress,yarn.timeline-service.address,AM/NM 上报应用事件(ATS v1),必须(启用ATS)"
    # 日志聚合与历史
    "nodemanager,namenode,\${NN_CIDR},${NN_RPC},tcp,egress,dfs.namenode.rpc-address,容器日志聚合写 HDFS(remote-app-log-dir),必须"
    "nodemanager,datanode,\${DN_CIDR},${DN_DATA},tcp,egress,dfs.datanode.address,容器日志聚合数据面,必须"
    "jobhistory,namenode,\${NN_CIDR},${NN_RPC},tcp,egress,dfs.namenode.rpc-address,JHS 读 /mr-history 历史文件,必须"
    "jobhistory,datanode,\${DN_CIDR},${DN_DATA},tcp,egress,dfs.datanode.address,JHS 读历史文件数据面,必须"
    "client,jobhistory,\${JHS_CIDR},${JHS_HTTP},tcp,egress,mapreduce.jobhistory.webapp.address,用户查询作业历史(RM UI 跳转),建议"
    "client,nodemanager,\${DN_CIDR},${NM_HTTP},tcp,egress,yarn.nodemanager.webapp.address,容器日志页(RM UI 跳转为超链接，非反代),建议"
    # 监控与运维
    "mgmt,all,\${ALL_CIDR},${SSH_PORT},tcp,egress,sshd,运维登录与配置分发,必须"
    "mgmt,namenode,\${NN_CIDR},${NN_HTTP},tcp,egress,dfs.namenode.http-address,Web UI 浏览 + Prometheus JMX 采集,必须"
    "mgmt,datanode,\${DN_CIDR},${DN_HTTP},tcp,egress,dfs.datanode.http.address,Web UI 浏览 + JMX 采集,必须"
    "mgmt,journalnode,\${JN_CIDR},${JN_HTTP},tcp,egress,dfs.journalnode.http-address,JN Web UI/JMX 采集,必须(HA)"
    "mgmt,resourcemanager,\${RM_CIDR},${RM_HTTP},tcp,egress,yarn.resourcemanager.webapp.address,RM Web UI/REST 采集,必须"
    "mgmt,nodemanager,\${DN_CIDR},${NM_HTTP},tcp,egress,yarn.nodemanager.webapp.address,NM Web UI/JMX 采集,必须"
    "mgmt,jobhistory,\${JHS_CIDR},${JHS_HTTP},tcp,egress,mapreduce.jobhistory.webapp.address,JHS Web UI 采集,建议"
    "mgmt,timeline,\${ATS_CIDR},${ATS_HTTP},tcp,egress,yarn.timeline-service.webapp.address,ATS Web UI 采集,建议"
    "mgmt,namenode,\${NN_CIDR},${NN_RPC},tcp,egress,dfs.namenode.rpc-address,dfsadmin 巡检(-report/fsck/-refreshNodes),必须"
    "loadbalancer,resourcemanager,\${RM_CIDR},${RM_HTTP},tcp,egress,/isActive 健康探测,RM HA 负载均衡健康检查(Active 200/其他 405),必须(有LB)"
    # 基础依赖
    "all,dns,\${DNS_CIDR},${DNS_PORT},tcp+udp,egress,resolver,FQDN 解析(Hadoop 全链路依赖),必须"
    "all,ntp,\${NTP_CIDR},${NTP_PORT},udp,egress,ntpd/chrony,时钟同步(Kerberos 偏差>5min 认证失败),必须"
    "all,kdc,\${KDC_CIDR},${KDC_PORT},tcp+udp,egress,Kerberos KDC,票据获取(TGT/服务票),必须(安全模式)"
    "all,kdc,\${KDC_CIDR},${KPASSWD_PORT},tcp+udp,egress,kpasswd,修改密码,必须(安全模式)"
    "ops,kdc,\${KDC_CIDR},${KADMIN_PORT},tcp,egress,kadmin,Kerberos 管理操作,必须(安全模式)"
    # ephemeral（必须固定或限定区间）
    "worker,worker,\${DN_CIDR},50100-50200,tcp,双向,yarn.app.mapreduce.am.job.client.port-range,MR task<->AM umbilical 心跳与领任务 + client 查作业状态(AM 落点随机、端口默认随机，必须固定区间),必须(MR)"
    "client,appmaster,\${DN_CIDR},50100-50200,tcp,egress,yarn.app.mapreduce.am.job.client.port-range,提交端查询 MR 作业状态(与 umbilical 共用区间),必须(MR)"
    "browser,appmaster,\${DN_CIDR},50200-50300,tcp,egress,yarn.app.mapreduce.am.webapp.port-range,MR AM 进度页(默认空=全 ephemeral，必须固定区间),建议(MR)"
    "namenode,datanode,\${DN_CIDR},${DN_PROXY},tcp,egress,dfs.datanode.http.internal-proxy.port,NN UI 内嵌代理 DN 页面(默认0随机，需固定),建议"
    "worker,worker,\${DN_CIDR},30000-65535,tcp,双向,容器/Spark BlockManager 等 ephemeral,容器与生态组件随机端口(仅限集群内部网段，勿对 CLIENT/MGMT 开放),必须"
  )
  printf '%s\n' "${rows[@]}"
}

# ---- 参数解析 ----
while [[ $# -gt 0 ]]; do
  case "$1" in
    --role) ROLE="${2:-}"; shift 2 ;;
    --nn) NN_HOSTS="${2:-}"; shift 2 ;;
    --rm) RM_HOSTS="${2:-}"; shift 2 ;;
    --dn) DN_HOSTS="${2:-}"; shift 2 ;;
    --zk) ZK_HOSTS="${2:-}"; shift 2 ;;
    --jn) JN_HOSTS="${2:-}"; shift 2 ;;
    --jhs) JHS_HOSTS="${2:-}"; shift 2 ;;
    --ats) ATS_HOSTS="${2:-}"; shift 2 ;;
    --kdc) KDC_HOSTS="${2:-}"; shift 2 ;;
    --dns) DNS_HOSTS="${2:-}"; shift 2 ;;
    --ntp) NTP_HOSTS="${2:-}"; shift 2 ;;
    --all-hosts) ALL_HOSTS="${2:-}"; shift 2 ;;
    --peer-nn) PEER_NN="${2:-}"; shift 2 ;;
    --timeout) TIMEOUT="${2:-3}"; shift 2 ;;
    --csv) CSV_OUT="${2:-}"; shift 2 ;;
    --emit-request-csv) EMIT_REQUEST=1; shift ;;
    --list-ports) LIST_PORTS=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ $LIST_PORTS -eq 1 ]]; then list_ports; exit 0; fi
if [[ $EMIT_REQUEST -eq 1 ]]; then emit_request_csv; exit 0; fi

if [[ -z "$ROLE" ]]; then echo "错误：必须指定 --role" >&2; usage >&2; exit 2; fi

case "$ROLE" in
  nn|namenode) ROLE=nn ;;
  rm|resourcemanager) ROLE=rm ;;
  jhs|jobhistory) ROLE=jhs ;;
  ats|timeline) ROLE=ats ;;
  mgmt|monitor) ROLE=mgmt ;;
  client|worker) : ;;
  *) echo "错误：未知角色 '${ROLE}'（可选：client/worker/nn/rm/jhs/ats/mgmt）" >&2; exit 2 ;;
esac
validate_probe_mode
preflight_sanity

if [[ -n "$CSV_OUT" ]]; then
  echo "timestamp,role,src_host,dst_host,dst_port,proto,result,latency_ms" > "$CSV_OUT"
fi

echo "======================================================================"
echo " Hadoop 3.5.0 端口连通性探测  role=${ROLE}  timeout=${TIMEOUT}s"
echo " 源主机: $(hostname -f 2>/dev/null || hostname)   时间: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo " 探测后端: ${PROBE_MODE}（nc / timeout / bash 自动选择，可用 PROBE_MODE=xxx 强制）"
echo "======================================================================"

case "$ROLE" in
  client)      probe_client ;;
  worker)      probe_worker ;;
  nn|namenode) ROLE=nn; probe_nn ;;
  rm|resourcemanager) ROLE=rm; probe_rm ;;
  jhs|jobhistory) ROLE=jhs; probe_jhs_or_ats ;;
  ats|timeline) ROLE=ats; probe_jhs_or_ats ;;
  mgmt|monitor) ROLE=mgmt; probe_mgmt ;;
  *) echo "错误：未知角色 '${ROLE}'（可选：client/worker/nn/rm/jhs/ats/mgmt）" >&2; exit 2 ;;
esac

echo "----------------------------------------------------------------------"
printf ' 汇总: 总计 %d  |  \033[32mOK %d\033[0m  |  \033[31mFAIL %d\033[0m  |  \033[35mWARN %d\033[0m  |  \033[33mSKIP %d\033[0m\n' "$TOTAL" "$OK" "$FAIL" "$WARN" "$SKIP"
if [[ ${#WARN_LIST[@]} -gt 0 ]]; then
  echo " 以下为可选项未连通（不计入退出码，若集群未显式配置可忽略）："
  for w in "${WARN_LIST[@]}"; do echo "   - $w"; done
fi
if [[ ${SANITY_WARN} -eq 1 ]]; then
  printf '\033[33m 注意：金丝雀预检未通过，上述 OK 可能为假阳性（通配 DNS/透明代理），请用具体 IP 在目标网段内复测。\033[0m\n'
fi
if [[ ${#FAIL_LIST[@]} -gt 0 ]]; then
  echo
  echo " 以下链路不通，对应防火墙申请单中缺失或被拒的规则："
  for f in "${FAIL_LIST[@]}"; do echo "   - $f"; done
  echo
  echo " 排错提示："
  echo "   1) 防火墙策略优先用 REJECT 而非 DROP（DROP 会走满 dfs.client.socket-timeout=60s，表现为卡死）"
  echo "   2) 确认目的端确实在监听：ssh 到目的机执行  ss -tlnp | grep <port>"
  echo "   3) 确认随机端口已固定（yarn.nodemanager.address 默认 :0，见文档 §2）"
  echo "   4) 安全模式下 Web 端口走 HTTPS（NN 9871 / DN 9865 / RM 8090 / NM 8044 / JHS 19890 / ATS 8190）"
  [[ -n "$CSV_OUT" ]] && echo "   5) 完整结果已存: $CSV_OUT"
  exit 1
fi
[[ -n "$CSV_OUT" ]] && echo " 完整结果已存: $CSV_OUT"
echo " 全部链路连通。"
exit 0
