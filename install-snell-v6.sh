#!/usr/bin/env bash
# Snell v6 精简全功能一键安装/管理脚本（适配 Debian / Ubuntu systemd）
# 用法:
#   bash install-snell-v6.sh            # 交互菜单
#   bash install-snell-v6.sh install    # 安装 / 重装
#   bash install-snell-v6.sh update     # 保留配置升级/切换版本
#   bash install-snell-v6.sh config     # 修改配置并重载
#   bash install-snell-v6.sh show       # 查看状态与 Surge 配置
#   bash install-snell-v6.sh restart    # 重启服务
#   bash install-snell-v6.sh logs       # 查看最近日志
#   bash install-snell-v6.sh uninstall  # 彻底卸载
set -euo pipefail

SNELL_VERSION="${SNELL_VERSION:-6.0.0}"
AUTO_YES="${AUTO_YES:-0}"
BIN_PATH="/usr/local/bin/snell-server"
CONF_DIR="/etc/snell"
CONF_FILE="${CONF_DIR}/snell-server.conf"
SERVICE_FILE="/etc/systemd/system/snell.service"
TMP_DIR=""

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

cleanup() {
  if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT

require_root() {
  [[ "${EUID}" -eq 0 ]] || err "请使用 root 权限运行（例如先 sudo -i，或使用 curl -fsSL <URL> | sudo bash）"
  command -v systemctl >/dev/null 2>&1 || err "当前系统不支持 systemd"
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64)   echo "amd64" ;;
    aarch64|arm64)  echo "aarch64" ;;
    i386|i686)      echo "i386" ;;
    *) err "不支持的 CPU 架构: $(uname -m)" ;;
  esac
}

ensure_deps() {
  local missing=()
  command -v curl  >/dev/null 2>&1 || missing+=(curl)
  command -v unzip >/dev/null 2>&1 || missing+=(unzip)
  if (( ${#missing[@]} > 0 )); then
    info "安装缺失依赖: ${missing[*]}"
    apt-get update -qq && apt-get install -y -qq "${missing[@]}"
  fi
}

gen_psk() {
  head -c 24 /dev/urandom | base64 | tr '+/' 'AB' | tr -d '=\n'
}

gen_port() {
  shuf -i 10000-60000 -n 1
}

get_ipv4() {
  curl -4 -fsS --max-time 4 https://api.ipify.org 2>/dev/null \
    || ip -4 -o addr show scope global 2>/dev/null | awk '{sub(/\/.*/, "", $4); print $4; exit}' \
    || true
}

# 优先读取非临时/非弃用的固定公网 IPv6（兼容 RFC 4941 临时隐私地址）
get_ipv6() {
  ip -6 -o addr show scope global 2>/dev/null \
    | awk '!/temporary/ && !/deprecated/ {sub(/\/.*/, "", $4); print $4; exit}' \
    || true
}

read_conf_val() {
  local key="$1"
  [[ -f "$CONF_FILE" ]] || return 0
  awk -v k="$key" '
    $0 ~ "^[[:space:]]*" k "[[:space:]]*=" {
      sub(/^[^=]*=/, "")
      gsub(/^[[:space:]]+|[[:space:]]+$/, "")
      print
      exit
    }
  ' "$CONF_FILE"
}

download_binary() {
  local ver="$1" arch url
  arch="$(detect_arch)"
  url="https://dl.nssurge.com/snell/snell-server-v${ver}-linux-${arch}.zip"
  TMP_DIR="$(mktemp -d)"

  info "下载 Snell v${ver} (${arch}) ..."
  curl -fL --progress-bar "$url" -o "${TMP_DIR}/snell.zip" \
    || err "下载失败，请检查版本号 (${ver}) 或网络: ${url}"

  unzip -qo "${TMP_DIR}/snell.zip" -d "$TMP_DIR"
  [[ -f "${TMP_DIR}/snell-server" ]] || err "压缩包中未找到 snell-server 二进制文件"

  install -m 0755 "${TMP_DIR}/snell-server" "${BIN_PATH}.new"
  mv -f "${BIN_PATH}.new" "$BIN_PATH"
  ok "已安装二进制至 ${BIN_PATH}"
}

write_service() {
  local ver="$1"
  cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Snell v${ver} Proxy Server
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
DynamicUser=yes
LoadCredential=snell-server.conf:${CONF_FILE}
ExecStart=${BIN_PATH} -c \${CREDENTIALS_DIRECTORY}/snell-server.conf
LimitNOFILE=65535
OOMScoreAdjust=-500
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable snell.service >/dev/null 2>&1
}

show_startup_log() {
  echo -e "\n${CYAN}--- Snell 启动自检日志 ---${NC}"
  journalctl -u snell.service -n 8 --no-pager 2>/dev/null || true
}

prompt_and_write_conf() {
  local cur_listen cur_port cur_psk cur_mode cur_pref cur_dns cur_tfo
  local def_dual="n" port psk dual listen mode pref dns tfo

  cur_listen="$(read_conf_val listen)"
  if [[ -n "${SNELL_PORT:-}" ]]; then
    cur_port="$SNELL_PORT"
  elif [[ -n "$cur_listen" ]]; then
    cur_port="${cur_listen%%,*}"
    cur_port="${cur_port##*:}"
  else
    cur_port="$(gen_port)"
  fi
  cur_psk="${SNELL_PSK:-$(read_conf_val psk)}"; [[ -n "$cur_psk" ]] || cur_psk="$(gen_psk)"
  cur_mode="${SNELL_MODE:-$(read_conf_val mode)}"; [[ -n "$cur_mode" ]] || cur_mode="default"
  cur_pref="${SNELL_PREF:-$(read_conf_val dns-ip-preference)}"; [[ -n "$cur_pref" ]] || cur_pref="default"
  cur_dns="${SNELL_DNS:-$(read_conf_val dns)}"
  if [[ -z "$cur_dns" ]]; then
    if [[ -f "$CONF_FILE" ]]; then
      cur_dns="none"
    else
      cur_dns="8.8.8.8, 1.1.1.1"
    fi
  fi
  cur_tfo="${SNELL_TFO:-$(read_conf_val tfo)}"; [[ -n "$cur_tfo" ]] || cur_tfo="true"

  if [[ -n "${SNELL_DUAL:-}" ]]; then
    def_dual="$SNELL_DUAL"
  else
    if [[ -n "$(get_ipv6)" ]]; then
      def_dual="y"
    fi
    if [[ -n "$cur_listen" ]]; then
      if [[ "$cur_listen" == *"::"* ]]; then
        def_dual="y"
      else
        def_dual="n"
      fi
    fi
  fi

  echo
  ask "监听端口 [${cur_port}]: " port
  port="${port:-$cur_port}"
  [[ "$port" =~ ^[0-9]+$ ]] && (( port >= 1 && port <= 65535 )) || err "无效端口: ${port}"

  ask "PSK 密钥 [${cur_psk}]: " psk
  psk="${psk:-$cur_psk}"

  ask "启用 IPv4+IPv6 双栈监听? (y/n) [${def_dual}]: " dual
  dual="${dual:-$def_dual}"
  if [[ "$dual" =~ ^[Yy]$ ]]; then
    listen="0.0.0.0:${port},[::]:${port}"
  else
    listen="0.0.0.0:${port}"
  fi

  ask "传输模式 mode (default / unshaped / unsafe-raw) [${cur_mode}]: " mode
  mode="${mode:-$cur_mode}"
  case "$mode" in
    default|unshaped|unsafe-raw) ;;
    *) err "无效 mode: ${mode}" ;;
  esac

  ask "DNS 解析偏好 (default / prefer-ipv4 / prefer-ipv6 / ipv4-only / ipv6-only) [${cur_pref}]: " pref
  pref="${pref:-$cur_pref}"
  case "$pref" in
    default|prefer-ipv4|prefer-ipv6|ipv4-only|ipv6-only) ;;
    *) err "无效 dns-ip-preference: ${pref}" ;;
  esac

  ask "上游 DNS（输入 none 留空使用默认）[${cur_dns}]: " dns
  dns="${dns:-$cur_dns}"

  ask "服务端开启 TCP Fast Open (true/false) [${cur_tfo}]: " tfo
  tfo="${tfo:-$cur_tfo}"
  case "$tfo" in
    true|false) ;;
    *) err "无效 tfo: ${tfo}" ;;
  esac

  mkdir -p "$CONF_DIR"
  chmod 700 "$CONF_DIR"
  if [[ -f "$CONF_FILE" ]]; then
    cp -a "$CONF_FILE" "${CONF_FILE}.bak"
  fi

  {
    echo "[snell-server]"
    echo "listen = ${listen}"
    echo "psk = ${psk}"
    echo "mode = ${mode}"
    echo "dns-ip-preference = ${pref}"
    echo "tfo = ${tfo}"
    if [[ "$dns" != "none" && -n "$dns" ]]; then
      echo "dns = ${dns}"
    fi
  } > "$CONF_FILE"
  chmod 600 "$CONF_FILE"
  ok "配置已写入 ${CONF_FILE}（权限 600）"

  if [[ "$tfo" == "true" ]]; then
    local cur_ktfo
    cur_ktfo="$(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null || echo 0)"
    if [[ "$cur_ktfo" != "3" ]]; then
      warn "内核当前 net.ipv4.tcp_fastopen=${cur_ktfo}（需为 3 服务端 TFO 才真正生效）"
    fi
  fi
}

show_info() {
  [[ -f "$CONF_FILE" ]] || err "未找到配置文件 ${CONF_FILE}，请先安装"
  local listen port psk mode pref dns tfo ipv4 ipv6 status

  listen="$(read_conf_val listen)"
  port="${listen%%,*}"; port="${port##*:}"
  psk="$(read_conf_val psk)"
  mode="$(read_conf_val mode)"; [[ -n "$mode" ]] || mode="default"
  pref="$(read_conf_val dns-ip-preference)"; [[ -n "$pref" ]] || pref="default"
  dns="$(read_conf_val dns)"
  tfo="$(read_conf_val tfo)"; [[ -n "$tfo" ]] || tfo="false"
  status="$(systemctl is-active snell.service 2>/dev/null || true)"
  status="${status:-unknown}"
  ipv4="$(get_ipv4)"
  ipv6="$(get_ipv6)"

  echo
  echo -e "${CYAN}================ Snell v6 状态与配置 ================${NC}"
  echo "服务状态 : ${status}"
  echo "监听地址 : ${listen}"
  echo "加密模式 : ${mode} | DNS 偏好: ${pref} | DNS: ${dns:-默认} | TFO: ${tfo}"
  echo
  echo -e "${GREEN}[Proxy]（可直接复制到 Surge）${NC}"
  if [[ -n "$ipv4" ]]; then
    echo "Snell-v4 = snell, ${ipv4}, ${port}, psk=${psk}, version=6, mode=${mode}, reuse=true, hybrid=off, block-quic=on, ecn=false"
  fi
  if [[ "$listen" == *"::"* && -n "$ipv6" ]]; then
    echo "Snell-v6 = snell, ${ipv6}, ${port}, psk=${psk}, version=6, mode=${mode}, reuse=true, hybrid=off, block-quic=on, ecn=false"
    echo
    echo -e "${GREEN}[Proxy Group]（可选双栈智能组）${NC}"
    echo 'Auto-Dual = smart, "Snell-v4", "Snell-v6"'
  fi
  echo -e "${CYAN}=====================================================${NC}"
}

cmd_install() {
  require_root
  ensure_deps
  local ver
  ask "安装版本 [${SNELL_VERSION}]: " ver
  ver="${ver:-$SNELL_VERSION}"

  if [[ -f "$CONF_FILE" ]]; then
    warn "检测到已有配置 ${CONF_FILE}（继续将会备份为 .bak 并重写配置）"
    ask "确认继续安装? (y/N): " ans
    if [[ "$AUTO_YES" != "1" && ! "$ans" =~ ^[Yy]$ ]]; then
      info "已取消"
      exit 0
    fi
  fi

  download_binary "$ver"
  prompt_and_write_conf
  write_service "$ver"
  systemctl restart snell.service
  sleep 1
  systemctl is-active --quiet snell.service || err "服务启动失败，请运行: journalctl -u snell.service -n 20"
  ok "Snell v${ver} 安装并启动成功！"
  show_startup_log
  show_info
}

cmd_update() {
  require_root
  ensure_deps
  [[ -f "$CONF_FILE" ]] || err "尚未安装 Snell，请先执行 install"
  local ver
  ask "目标版本 [${SNELL_VERSION}]: " ver
  ver="${ver:-$SNELL_VERSION}"

  download_binary "$ver"
  write_service "$ver"
  systemctl restart snell.service
  sleep 1
  systemctl is-active --quiet snell.service || err "重启失败，请检查日志: journalctl -u snell.service -n 20"
  ok "已更新至 Snell v${ver} 并保留原配置重启成功"
  show_startup_log
}

cmd_config() {
  require_root
  [[ -f "$CONF_FILE" ]] || err "尚未安装 Snell，请先执行 install"
  prompt_and_write_conf
  systemctl restart snell.service
  sleep 1
  systemctl is-active --quiet snell.service || err "重启失败，请检查日志: journalctl -u snell.service -n 20"
  ok "配置已生效并重启服务"
  show_startup_log
  show_info
}

cmd_uninstall() {
  require_root
  ask "确认彻底卸载 Snell 及配置 ${CONF_DIR}? (y/N): " ans
  [[ "$ans" =~ ^[Yy]$ ]] || { info "已取消"; exit 0; }
  systemctl disable --now snell.service 2>/dev/null || true
  rm -f "$SERVICE_FILE" "$BIN_PATH"
  rm -rf "$CONF_DIR"
  systemctl daemon-reload
  ok "Snell 已彻底卸载（未改动系统 sysctl 与 fq 调优）"
}

menu() {
  echo -e "${CYAN}=== Snell v6 精简管理脚本 ===${NC}"
  echo "1) 安装 / 重装 Snell v6"
  echo "2) 升级 / 切换版本（保留配置）"
  echo "3) 修改配置"
  echo "4) 查看状态与 Surge 配置"
  echo "5) 重启服务"
  echo "6) 查看日志"
  echo "7) 彻底卸载"
  echo "0) 退出"
  ask "请选择 [0-7]: " choice
  case "$choice" in
    1) cmd_install ;;
    2) cmd_update ;;
    3) cmd_config ;;
    4) require_root; show_info ;;
    5) require_root; systemctl restart snell.service && ok "已重启 snell.service" ;;
    6) require_root; journalctl -u snell.service -n 30 --no-pager ;;
    7) cmd_uninstall ;;
    0) exit 0 ;;
    *) err "无效选项: ${choice}" ;;
  esac
}

case "${1:-}" in
  install)   cmd_install ;;
  update)    cmd_update ;;
  config)    cmd_config ;;
  show)      require_root; show_info ;;
  restart)   require_root; systemctl restart snell.service && ok "已重启 snell.service" ;;
  logs)      require_root; journalctl -u snell.service -n 30 --no-pager ;;
  uninstall) cmd_uninstall ;;
  "")        menu ;;
  *) echo "用法: [install|update|config|show|restart|logs|uninstall]"; exit 1 ;;
esac
