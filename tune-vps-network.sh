#!/usr/bin/env bash
# 代理 VPS 网络精简一键调优脚本（BBR + FQ Maxrate 精准限速防丢包 + BDP 窗口优化）
# 适配: Debian 12/13, Ubuntu 22.04/24.04 (KVM + systemd)
# 特点: 只调优网络栈与队列，不动防火墙、tuned、SSH 或机房原生 sysctl 配置
#
# 用法:
#   bash tune-vps-network.sh           # 交互菜单
#   bash tune-vps-network.sh apply     # 应用 / 更新网络调优
#   bash tune-vps-network.sh rate      # 快速修改 fq maxrate 限速值
#   bash tune-vps-network.sh status    # 查看当前生效参数与队列统计
#   bash tune-vps-network.sh check     # 查看 Snell 大流实时丢包与窗口状态
#   bash tune-vps-network.sh rollback  # 一键回滚全部改动
#
# 无交互快捷用法（全用默认值）:
#   AUTO_YES=1 FQ_MAXRATE=480mbit IPV6_PRIVACY=n bash <(curl -fsSL <RAW_URL>) apply
set -euo pipefail

SYSCTL_FILE="/etc/sysctl.d/99-z-proxy-tuning.conf"
BBR_MODULE_FILE="/etc/modules-load.d/99-z-bbr.conf"
FQ_SERVICE="/etc/systemd/system/fq-pacing.service"
JOURNALD_CONF="/etc/systemd/journald.conf.d/99-limit.conf"
SNELL_CONF="/etc/snell/snell-server.conf"

FQ_MAXRATE="${FQ_MAXRATE:-480mbit}"
FQ_FLOW_LIMIT="${FQ_FLOW_LIMIT:-1000}"
IPV6_PRIVACY="${IPV6_PRIVACY:-n}"
AUTO_YES="${AUTO_YES:-0}"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info() { echo -e "${CYAN}[INFO]${NC} $*"; }
ok()   { echo -e "${GREEN}[ OK ]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()  { echo -e "${RED}[ERR ]${NC} $*" >&2; exit 1; }

# 兼容 bash <(curl ...) 与 curl ... | sudo bash 两种远程运行方式
ask() {
  local _prompt="$1" _var="$2"
  if [[ "$AUTO_YES" == "1" ]]; then
    printf -v "$_var" '%s' ""
    return 0
  fi
  if [[ -r /dev/tty ]]; then
    read -rp "$_prompt" "$_var" </dev/tty
  else
    read -rp "$_prompt" "$_var"
  fi
}

require_root() {
  [[ "${EUID}" -eq 0 ]] || err "请使用 root 权限运行（例如先 sudo -i，或使用 curl -fsSL <URL> | sudo bash）"
  command -v systemctl >/dev/null 2>&1 || err "当前系统不支持 systemd"
}

detect_iface() {
  local iface
  iface="$(ip -o route show to default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true)"
  if [[ -z "$iface" ]]; then
    iface="$(ip -6 -o route show to default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}' || true)"
  fi
  iface="${iface:-eth0}"
  ip link show "$iface" >/dev/null 2>&1 || err "未找到默认出口网卡: ${iface}"
  echo "$iface"
}

ensure_tc() {
  if ! command -v tc >/dev/null 2>&1; then
    info "安装缺失依赖: iproute2"
    apt-get update -qq && apt-get install -y -qq iproute2
  fi
}

ensure_bbr() {
  modprobe tcp_bbr 2>/dev/null || true
  local avail
  avail="$(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true)"
  if [[ "$avail" != *"bbr"* ]]; then
    err "当前内核不支持 BBR（可用算法: ${avail:-未知}），请检查虚拟化类型或内核版本"
  fi
}

calc_buf_max() {
  local mem_mb
  mem_mb="$(awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo)"
  if (( mem_mb >= 768 )); then
    echo "33554432"   # 32 MiB（1GB+ RAM 安全上限，满足高延迟 500M-1G 单线程 BDP）
  else
    echo "16777216"   # 16 MiB（512MB 小内存安全上限，防 OOM）
  fi
}

normalize_rate() {
  local rate="$1"
  if [[ "$rate" == "none" || "$rate" == "0" ]]; then
    echo "none"
    return 0
  fi
  if [[ "$rate" =~ ^[1-9][0-9]*(\.[0-9]+)?$ ]]; then
    rate="${rate}mbit"
  fi
  [[ "$rate" =~ ^[0-9]+(\.[0-9]+)?(kbit|mbit|gbit|Kbit|Mbit|Gbit|kbps|mbps|gbps)$ ]] \
    || err "无效限速格式: ${rate}（示例: 480 / 480mbit / 950mbit / none）"
  echo "$rate"
}

write_sysctl_conf() {
  local iface="$1" ipv6_priv="$2" buf_max
  buf_max="$(calc_buf_max)"

  {
    cat <<EOF
# Proxy VPS Network Tuning (Managed by tune-vps-network.sh)
# Interface: ${iface} | Max TCP/Socket Buffer: $((buf_max / 1048576)) MiB

# 1. 拥塞控制与队列调度（FQ 平滑 pacing + 原生 BBR）
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# 2. 按 BDP 匹配的网络缓冲区（高上限 + 小默认值，满速同时防小内存 OOM）
net.core.rmem_default = 262144
net.core.wmem_default = 262144
net.core.rmem_max = ${buf_max}
net.core.wmem_max = ${buf_max}
net.ipv4.tcp_rmem = 4096 131072 ${buf_max}
net.ipv4.tcp_wmem = 4096 65536 ${buf_max}
net.core.optmem_max = 65536

# 3. 稳延迟、防黑洞丢包、防乱序误判与队头阻塞
net.ipv4.tcp_notsent_lowat = 262144
net.ipv4.tcp_slow_start_after_idle = 0
net.ipv4.tcp_mtu_probing = 1
net.ipv4.tcp_fastopen = 3
net.ipv4.tcp_ecn = 2
net.ipv4.tcp_max_reordering = 1000
net.ipv4.tcp_window_scaling = 1
net.ipv4.tcp_timestamps = 1
net.ipv4.tcp_sack = 1
net.ipv4.tcp_dsack = 1
net.ipv4.tcp_frto = 2

# 4. 连接队列、复用与防运营商 CGNAT 死连接
net.core.netdev_max_backlog = 4096
net.core.somaxconn = 4096
net.ipv4.tcp_max_syn_backlog = 4096
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_fin_timeout = 15
net.ipv4.tcp_max_orphans = 16384
net.ipv4.ip_local_port_range = 10240 65535
net.ipv4.tcp_keepalive_time = 300
net.ipv4.tcp_keepalive_intvl = 30
net.ipv4.tcp_keepalive_probes = 5
EOF
    if [[ "$ipv6_priv" =~ ^[Yy]$ ]]; then
      if [[ -d "/proc/sys/net/ipv6/conf/${iface}" ]]; then
        cat <<EOF

# 5. IPv6 隐私扩展（RFC 4941）：出站使用定期轮换的随机临时 IPv6，入站原固定 IPv6 保持不变
net.ipv6.conf.all.use_tempaddr = 2
net.ipv6.conf.default.use_tempaddr = 2
net.ipv6.conf.${iface}.use_tempaddr = 2
EOF
      else
        warn "系统未启用 IPv6 协议栈，跳过 use_tempaddr 配置"
      fi
    fi
  } > "$SYSCTL_FILE"

  mkdir -p /etc/modules-load.d
  printf 'tcp_bbr\n' > "$BBR_MODULE_FILE"

  sysctl --system >/dev/null
  ok "已写入并生效 ${SYSCTL_FILE}（单连接窗口上限 $((buf_max / 1048576)) MiB，已配置 tcp_bbr 开机预加载）"
}

configure_runtime_stability() {
  mkdir -p /etc/systemd/journald.conf.d
  cat > "$JOURNALD_CONF" <<'EOF'
[Journal]
SystemMaxUse=100M
RuntimeMaxUse=32M
MaxRetentionSec=14day
EOF
  systemctl restart systemd-journald 2>/dev/null || true
  ok "已限制 journald 日志上限（磁盘 100M / 内存 32M / 保留 14 天）"

  if command -v timedatectl >/dev/null 2>&1; then
    local ntp_on
    ntp_on="$(timedatectl show -p NTP --value 2>/dev/null || true)"
    if [[ "$ntp_on" != "yes" ]]; then
      timedatectl set-ntp true 2>/dev/null || true
      ntp_on="$(timedatectl show -p NTP --value 2>/dev/null || true)"
    fi
    if [[ "$ntp_on" == "yes" ]]; then
      ok "系统 NTP 时间同步已开启"
    else
      warn "未能自动开启 NTP，请确认已安装 systemd-timesyncd 或 chrony（防止时钟漂移导致 Snell 解密失败）"
    fi
  fi

  local mem_mb swap_mb
  mem_mb="$(awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo)"
  swap_mb="$(awk '/^SwapTotal:/ {printf "%d", $2/1024}' /proc/meminfo)"
  if (( mem_mb < 1536 && swap_mb == 0 )); then
    warn "检测到小内存（${mem_mb} MiB）且当前无 Swap，建议创建 1GB Swap 防止后续系统更新触发 OOM"
  else
    ok "内存/Swap 检查通过（RAM: ${mem_mb} MiB / Swap: ${swap_mb} MiB）"
  fi
}

apply_fq_service() {
  local iface="$1" rate="$2" tc_bin exec_cmd
  tc_bin="$(command -v tc)"

  if [[ "$rate" == "none" || "$rate" == "0" ]]; then
    exec_cmd="${tc_bin} qdisc replace dev ${iface} root fq flow_limit ${FQ_FLOW_LIMIT}"
  else
    exec_cmd="${tc_bin} qdisc replace dev ${iface} root fq maxrate ${rate} flow_limit ${FQ_FLOW_LIMIT}"
  fi

  cat > "$FQ_SERVICE" <<EOF
[Unit]
Description=Configure FQ pacing on ${iface}
After=network-online.target systemd-sysctl.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${exec_cmd}
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable fq-pacing.service >/dev/null 2>&1
  systemctl restart fq-pacing.service
  if [[ "$rate" == "none" || "$rate" == "0" ]]; then
    ok "已启用无上限 FQ（flow_limit=${FQ_FLOW_LIMIT}）并配置开机自启"
  else
    ok "已启用 FQ 平滑限速（${iface}: maxrate=${rate}, flow_limit=${FQ_FLOW_LIMIT}）并配置开机自启"
  fi
}

cmd_apply() {
  require_root
  ensure_tc
  ensure_bbr

  local iface rate ipv6_priv
  iface="$(detect_iface)"
  info "检测到出口网卡: ${iface}，内存: $(awk '/^MemTotal:/ {printf "%d MiB", $2/1024}' /proc/meminfo)"

  echo
  ask "FQ 单流平滑限速 maxrate（防 2G 口撞宽带限速池丢包；可填 480 / 480mbit / none）[${FQ_MAXRATE}]: " rate
  rate="$(normalize_rate "${rate:-$FQ_MAXRATE}")"

  ask "启用 IPv6 临时隐私地址 (RFC 4941 use_tempaddr=2)? (y/n) [${IPV6_PRIVACY}]: " ipv6_priv
  ipv6_priv="${ipv6_priv:-$IPV6_PRIVACY}"

  write_sysctl_conf "$iface" "$ipv6_priv"
  apply_fq_service "$iface" "$rate"
  configure_runtime_stability

  if [[ "$ipv6_priv" =~ ^[Yy]$ ]]; then
    warn "已启用 IPv6 隐私扩展：待收到路由广播（或重启后）请执行 curl -6 https://api64.ipify.org 确认机房放行临时地址出站"
  fi
  echo
  cmd_status
}

cmd_rate() {
  require_root
  ensure_tc
  local iface rate
  iface="$(detect_iface)"

  ask "新的 FQ 单流限速 maxrate（如 480 / 500mbit / 950mbit / none）[${FQ_MAXRATE}]: " rate
  rate="$(normalize_rate "${rate:-$FQ_MAXRATE}")"

  apply_fq_service "$iface" "$rate"
  tc qdisc show dev "$iface"
}

cmd_status() {
  local iface svc_en svc_act ntp_on mem_mb swap_mb j_state bbr_mod
  iface="$(detect_iface)"
  svc_en="$(systemctl is-enabled fq-pacing.service 2>/dev/null || true)"; svc_en="${svc_en:-not-installed}"
  svc_act="$(systemctl is-active fq-pacing.service 2>/dev/null || true)"; svc_act="${svc_act:-inactive}"
  ntp_on="$(timedatectl show -p NTP --value 2>/dev/null || echo unknown)"
  mem_mb="$(awk '/^MemTotal:/ {printf "%d", $2/1024}' /proc/meminfo)"
  swap_mb="$(awk '/^SwapTotal:/ {printf "%d", $2/1024}' /proc/meminfo)"
  [[ -f "$JOURNALD_CONF" ]] && j_state="enabled (100M/32M/14d)" || j_state="default"
  [[ -f "$BBR_MODULE_FILE" ]] && bbr_mod="preloaded" || bbr_mod="default"

  echo -e "${CYAN}================ VPS 网络调优状态 ================${NC}"
  echo "内核版本 : $(uname -r) | 出口网卡: ${iface}"
  echo "内存/Swap: RAM ${mem_mb} MiB / Swap ${swap_mb} MiB | NTP: ${ntp_on}"
  echo "长期稳态 : BBR模块=${bbr_mod} | journald=${j_state}"
  sysctl \
    net.core.default_qdisc \
    net.ipv4.tcp_congestion_control \
    net.core.rmem_max \
    net.core.wmem_max \
    net.ipv4.tcp_rmem \
    net.ipv4.tcp_wmem \
    net.ipv4.tcp_notsent_lowat \
    net.ipv4.tcp_slow_start_after_idle \
    net.ipv4.tcp_mtu_probing \
    net.ipv4.tcp_fastopen \
    net.ipv4.tcp_max_reordering \
    "net.ipv6.conf.${iface}.use_tempaddr" 2>/dev/null || true

  echo -e "\n${CYAN}--- FQ 队列统计 (${iface}) ---${NC}"
  tc -s qdisc show dev "$iface" 2>/dev/null || true
  echo -e "\n${CYAN}--- 开机自启服务 ---${NC}"
  echo "fq-pacing.service: ${svc_en} / ${svc_act}"
  echo -e "${CYAN}==================================================${NC}"
}

cmd_check() {
  local iface port=""
  iface="$(detect_iface)"
  if [[ -f "$SNELL_CONF" ]]; then
    port="$(awk -F= '/^[[:space:]]*listen[[:space:]]*=/{sub(/^[^=]*=/,""); sub(/,.*/,""); sub(/.*:/,""); gsub(/[[:space:]]/,""); print; exit}' "$SNELL_CONF" || true)"
  fi
  if [[ -n "$port" ]]; then
    info "抓取端口 :${port} 上已传输 >= 1MB 的连接状态..."
    ss -tinp "sport = :${port}" | grep -B1 -E 'bytes_sent:[0-9]{7,}' || warn "当前未检测到传输 >= 1MB 的活跃连接（请在测速进行中执行）"
  else
    info "抓取全部已传输 >= 1MB 的连接状态..."
    ss -tinp | grep -B1 -E 'bytes_sent:[0-9]{7,}' || warn "当前未检测到传输 >= 1MB 的活跃连接（请在测速进行中执行）"
  fi
  echo -e "\n${CYAN}--- FQ 队列统计 (${iface}) ---${NC}"
  tc -s qdisc show dev "$iface" 2>/dev/null || true
}

cmd_rollback() {
  require_root
  local iface ans
  iface="$(detect_iface)"
  ask "确认回滚全部网络调优（移除 sysctl / BBR 预加载 / journald 限制 / fq-pacing.service）? (y/N): " ans
  if [[ "$AUTO_YES" != "1" && ! "$ans" =~ ^[Yy]$ ]]; then
    info "已取消"
    exit 0
  fi

  systemctl disable --now fq-pacing.service 2>/dev/null || true
  rm -f "$FQ_SERVICE" "$SYSCTL_FILE" "$BBR_MODULE_FILE" "$JOURNALD_CONF"
  systemctl daemon-reload
  systemctl restart systemd-journald 2>/dev/null || true
  sysctl --system >/dev/null
  if command -v tc >/dev/null 2>&1; then
    tc qdisc replace dev "$iface" root fq 2>/dev/null || true
  fi
  ok "已回滚完成（建议重启一次 VPS 以完全恢复内核未覆写的默认参数）"
}

menu() {
  echo -e "${CYAN}=== VPS 网络精简调优脚本 ===${NC}"
  echo "1) 应用 / 更新网络调优（BBR + BDP 窗口 + FQ 限速）"
  echo "2) 快速调整 FQ maxrate 限速值"
  echo "3) 查看当前调优状态与 FQ 统计"
  echo "4) 实时检测代理大流（ss -tinp）"
  echo "5) 一键回滚全部调优"
  echo "0) 退出"
  local choice
  ask "请选择 [0-5]: " choice
  case "$choice" in
    1) cmd_apply ;;
    2) cmd_rate ;;
    3) cmd_status ;;
    4) cmd_check ;;
    5) cmd_rollback ;;
    0) exit 0 ;;
    *) err "无效选项: ${choice}" ;;
  esac
}

case "${1:-}" in
  apply)    cmd_apply ;;
  rate)     cmd_rate ;;
  status)   cmd_status ;;
  check)    cmd_check ;;
  rollback) cmd_rollback ;;
  "")       menu ;;
  *) echo "用法: [apply|rate|status|check|rollback]"; exit 1 ;;
esac
