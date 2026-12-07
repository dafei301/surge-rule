# 代理 VPS 网络深度调优与 Snell v6 长期稳态方案

> 本文档完整记录从**诊断、理论计算、实测调优、抓包定位瓶颈到自动化持久化**的全过程，兼具**重装运维手册**与 **Linux/macOS TCP 网络栈学习参考**价值。文档已脱敏，不含任何真实 IP 或密钥，可直接随脚本一起归档到 GitHub。

---

## 一、环境基线与调优目标

| 维度 | 实际配置 | 关键约束 / 特点 |
|---|---|---|
| **VPS 规格** | 1 vCPU (`AES-NI + AVX2`) / 965 MiB RAM / 1 GiB Swap / 20G 磁盘 | 小内存机器，缓冲区绝不能盲抄大内存“神级参数”，防 OOM |
| **系统与内核** | Debian 13 (Trixie)，Linux 6.12 LTS，KVM 虚拟化 | 原生支持 `BBR` + `FQ`，完整 `sysctl` 与 `tc` 权限 |
| **跨境线路** | DMIT 美西洛杉矶 CMIN2，2 Gbps 端口，IPv4+IPv6 双栈 | 晚高峰稳定低抖动，存在跨境 ECMP 多路径轻度乱序 |
| **本地宽带** | 中国移动 500M 下行 / 50M 上行，到 VPS 延迟 ~145–155 ms | 开头 1–2 秒可突发 ~590M，持续稳态上限约 ~495–505M |
| **代理栈** | 服务端 `Snell v6.0.0` + 客户端 macOS `Surge` | 启用 `reuse=true`、`block-quic=on`、`mode=default` |
| **调优目标** | **单线程吃满 500M、不暴冲丢包、稳跑一年** | 不动防火墙、`tuned` 与 SSH，专注网络与代理自身稳态 |

---

## 二、核心网络原理（为什么这样调）

### 1. BDP（带宽时延积）与“双向窗口木桶效应”

单条 TCP 连接在给定往返延迟 $\text{RTT}$ 下，想要跑满带宽 $B$，网络管道里必须时刻保持足够多的“在途数据”（Bandwidth-Delay Product）：

$$\text{BDP} = \frac{B \times \text{RTT}}{8}$$

代入你的实际线路（按 500M 宽带 + 运营商冗余估算 $B \approx 600\text{ Mbps}$，$\text{RTT} \approx 160\text{ ms}$）：

$$\text{BDP} = \frac{600 \times 10^6 \times 0.16}{8} = 12\text{ MB}$$

单线程 TCP 吞吐受限于 **三者中的最小值**：

$$\text{单线程上限} = \frac{\min(\text{VPS 发送缓冲},\ \text{拥塞窗口 } cwnd,\ \text{客户端接收窗口 } rwnd)}{\text{RTT}}$$

这就是本次排查中先后撞上的**两道 4MB 天花板**：
1. **VPS 默认 `tcp_wmem` 上限仅 4 MB**：150ms 下理论极限 $\approx \frac{4\text{ MB} \times 8}{0.15\text{ s}} \approx 213\text{ Mbps}$。
   - **解法**：把 VPS `tcp_wmem / tcp_rmem / rmem_max / wmem_max` 上限提升至 **32 MB**（满足 BBR 所需的约 $2 \times \text{BDP}$ 空间），同时保持**初始默认值很小**（128KB / 64KB），日常小连接不浪费 1GB 内存。
2. **macOS 默认 `net.inet.tcp.autorcvbufmax` 仅 4 MB（`wscale=6`）**：即使 VPS 已撑开 464 Mbps 发送能力，VPS 抓包仍显示 `snd_wnd: 4194240` 与 `rwnd_limited: 42.4%`，单线程被精确卡死在 **222.1 Mbps**。
   - **解法**：将 macOS 的 `kern.ipc.maxsockbuf` 提至 32 MB、`net.inet.tcp.autorcvbufmax` 提至 **16 MB**（协商出 `wscale=8`，150ms 下单流可支撑 ~890 Mbps）。

> **为什么 iOS 设备无法突破 ~220M 单线程？**  
> iOS 系统锁定了 4MB 自动接收窗口上限，无法用 `sysctl` 修改；因此 iPhone/iPad 在 150ms 延迟下单连接上限约为 220M，但多线程下载 / 测速依然可跑满 500M。

---

### 2. 为什么 2G 口裸奔 BBRv1 会引发 13% 丢包？`fq maxrate` 如何根治？

- **问题根源**：Linux 6.12 原生 BBRv1 在启动阶段（`Startup`，`pacing_gain = 2.89×`）和探测阶段（`ProbeBW`，`1.25×`）**不以丢包作为降速信号**。你的 VPS 端口高达 **2 Gbps**，一旦放开窗口，BBR 启动期直接把发包速率推到 **2.21 Gbps**，猛撞移动 500M 宽带的限速池（Policer）：
  - 超过 ~595M 的包被运营商瞬间硬丢弃 → 重传率飙升至 **12.96%**（传 304 MB 浪费 39.4 MB 重传）；
  - 丢包空洞（SACK holes）堵死接收窗口，反而拖累真实有效吞吐。
- **精准解法（`fq maxrate`）**：用内核原生 `sch_fq` 给每条流设置平滑发包天花板（**`480mbit`**），精准卡在移动 500M 宽带持续稳态上限（~495–505M）正下方：
  - BBR 依然正常工作，但发包速率永远不冲破运营商限速池；
  - 消除丢包后，BBR 1 秒内平稳退出 Startup 进入稳态，实际有效吞吐反而比裸奔更高、抖动更小，且 `fq` 自身在 1 vCPU 上几乎零 CPU 开销（排队延迟仅 `41 µs`）。

---

### 3. VPS `sysctl` 关键参数逐项精讲

所有参数集中写入独立文件 `/etc/sysctl.d/99-z-proxy-tuning.conf`（不修改机房原有 `99-bbr-network.conf`）：

| 参数 | 设定值 | 作用与原因 |
|---|---|---|
| `net.core.default_qdisc` | `fq` | BBR 官方搭档，执行精确的 EDT 时间戳平滑发包 |
| `net.ipv4.tcp_congestion_control` | `bbr` | 基于瓶颈带宽与最小 RTT 的拥塞控制，高延迟下远胜 CUBIC |
| `net.core.rmem_max / wmem_max` | `33554432` (32M) | 放开 Socket 缓冲区上限（512MB 小鸡脚本会自动降为 16M） |
| `net.ipv4.tcp_rmem` | `4096 131072 33554432` | TCP 接收自动调优：小初始（128K）省内存，大上限（32M）不卡速 |
| `net.ipv4.tcp_wmem` | `4096 65536 33554432` | TCP 发送自动调优：64K 起步加速首屏握手，32M 满跑高 BDP |
| `net.ipv4.tcp_notsent_lowat` | `262144` (256K) | 限制“未发出的积压队列”约 ~4ms；防止大下载堵塞网页请求（队头阻塞），同时避免网传 16KB 在 1 核 KVM 跑 500M 断流 |
| `net.ipv4.tcp_slow_start_after_idle` | `0` | 配合 Surge `reuse=true`，连接空闲后不重置拥塞窗口，刷网页更跟手 |
| `net.ipv4.tcp_mtu_probing` | `1` | 检测到路径 MTU 黑洞时自动探测降 MTU，防移动 PPPoE (1492) 卡白屏 |
| `net.ipv4.tcp_fastopen` | `3` | 同时开启客户端(1)+服务端(2) TFO，让 Snell 服务端 TFO 真正生效 |
| `net.ipv4.tcp_max_reordering` | `1000` | 放宽乱序容忍上限（默认 300）。实测移动 CMIN2 ECMP 乱序在高速下会跨过 300，放宽至 1000 后 `dsack_dups` 降至 1（零误判重传） |
| `net.ipv4.tcp_ecn` | `2` | 被动支持 ECN（不主动发起），兼容 Surge `ecn=false` 并避开丢 ECN 包的中间路由 |
| `net.ipv4.tcp_tw_reuse` | `1` | 允许代理出站安全复用 `TIME_WAIT` 连接，防高频短连接耗尽端口 |
| `net.ipv4.tcp_fin_timeout` | `15` | 加快清理半关闭连接，减少 1GB 内存占用 |
| `net.ipv4.tcp_keepalive_*` | `300 / 30 / 5` | 温和探测并清理中国移动 CGNAT 侧静默超时的僵死连接 |
| *(刻意不改)* `tcp_no_metrics_save` | 保持默认 `0` | 很多网传脚本盲目设为 `1`，实际会禁用客户端 TFO Cookie 缓存，对 BBR 反而是负优化 |

---

## 三、四阶段实测调优复盘（晚高峰 22:18–22:45 实测）

| 阶段 | 单线程有效速率 | 累计重传率 | 在途丢包 `lost` | `rwnd_limited` | 抖动 `mdev` | 关键诊断 |
|---|---|---|---|---|---|---|
| **1. 初始态**（VPS 4M + Mac 4M） | 160–222 Mbps | `0.36%` | `0` | `42.4%` | `0.31 ms` | 窗口物理锁死，只跑出不到一半宽带 |
| **2. 开窗裸奔**（VPS 32M + Mac 16M） | 593 Mbps 突发（8.9s 仅到账 248MB） | **`12.96%`** | `850` 包 | `39.8%` | `0.50 ms` | BBR 卡在 Startup 暴冲 2.21G，撞移动限速池狂丢包 |
| **3. `fq maxrate 540mbit`** | 466–516 Mbps（8.9s 到账 288MB） | `3.65%` | `408` 包 | `19.6%` | `0.08 ms` | 退出 Startup，但 540M 仍略高于 ~500M 持续上限 |
| **4. `fq maxrate 480mbit`（定型）** | **454 Mbps TCP 净荷（~480M 线速）** | **`2.02%`** | **`37` 包（降 95.6%）** | **`3.8%`** | **`0.16 ms`** | **与同期 0.67M 小流本底丢包率（`2.15%`）持平，拥塞丢包归零！** |

> **关键判据**：同期另一条几乎无流量的 IPv6 连接（0.67 Mbps）重传率为 `2.15%`（晚高峰跨境移动线路的本底随机丢包），而 `480mbit` 满载大流的重传率为 `2.02%` 且 `dsack_dups = 1`。这证明 **100% 由发包过猛引发的拥塞/限速丢包已被彻底消除**。

---

## 四、配套脚本与重装 VPS 全流程手册

本目录提供两个可独立运行、也支持上传 GitHub 远程执行的脚本：
- **`tune-vps-network.sh`**：负责内核参数、`tcp_bbr` 开机预加载、`fq-pacing.service` 持久化、可选 IPv6 临时隐私地址、`journald` 日志封顶、NTP 与 Swap 巡检、实时测速抓包与一键回滚。
- **`install-snell-v6.sh`**：负责 Snell v6 安装/平滑升级/修改配置/查看 Surge 配置/日志查看/卸载，使用 `DynamicUser=yes` + `LoadCredential` 最小权限隔离、`LimitNOFILE=65535`、`OOMScoreAdjust=-500` 与 `StartLimitIntervalSec=0`。

### 1. 重装 VPS 后的标准部署步骤（约 1 分钟完成）

重装 Debian 13 后以 `root` 登录，按顺序执行两条命令：

```bash
# 第一步：应用网络调优与一年稳态护航（一路回车采用最优默认值；或前置 AUTO_YES=1 全自动）
bash <(curl -fsSL https://raw.githubusercontent.com/<用户名>/<仓库名>/main/tune-vps-network.sh) apply

# 第二步：安装 Snell v6（支持双栈、mode=default、主备 DNS 8.8.8.8/1.1.1.1）
bash <(curl -fsSL https://raw.githubusercontent.com/<用户名>/<仓库名>/main/install-snell-v6.sh) install
```

*(如果非 `root` 用户需要 `sudo`，改用管道形式：`curl -fsSL <RAW_URL> | sudo bash -s -- apply`；脚本已通过 `/dev/tty` 兼容两种运行方式。)*

### 2. 重启验收清单（确认能无人值守稳跑一年）

部署完建议立即执行一次 `reboot`，重连后核对：

```bash
# 1. 核对 BBR、32MB 窗口、FQ 480Mbit、NTP、Swap、journald 全部自动拉起
bash <(curl -fsSL https://raw.githubusercontent.com/<用户名>/<仓库名>/main/tune-vps-network.sh) status

# 2. 核对 Snell 服务状态与 Surge 节点配置
bash <(curl -fsSL https://raw.githubusercontent.com/<用户名>/<仓库名>/main/install-snell-v6.sh) show
```

需要额外确认的 3 个点：
1. **Swap 空间**：确保 `Swap` 不为 `0`（若精简系统镜像默认无 Swap，建议补建 1GB swapfile 防后续 `apt upgrade` 触发 OOM）。
2. **SSH 登录安全**：即便不配防火墙，也务必确保 root 使用**强随机密码或 SSH 公钥登录**。
3. **无异常 `E01` 日志**：运行 `journalctl -u snell.service -n 20` 确认无客户端版本/PSK 不一致引发的 `Session error E01 (decrypt failed)`。

---

## 五、macOS 客户端与 Surge 最佳实践

### 1. macOS 放开 16MB TCP 接收窗口（开机自启持久化）

在 Mac 本机终端执行（一次配置，重装 VPS 无需再动）：

```bash
sudo tee /Library/LaunchDaemons/com.local.tcp-tuning.plist >/dev/null <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.local.tcp-tuning</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/sbin/sysctl</string>
    <string>-w</string>
    <string>kern.ipc.maxsockbuf=33554432</string>
    <string>net.inet.tcp.autorcvbufmax=16777216</string>
    <string>net.inet.tcp.autosndbufmax=8388608</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
</dict>
</plist>
EOF
sudo chown root:wheel /Library/LaunchDaemons/com.local.tcp-tuning.plist
sudo chmod 644 /Library/LaunchDaemons/com.local.tcp-tuning.plist
sudo launchctl bootstrap system /Library/LaunchDaemons/com.local.tcp-tuning.plist
```

- **验证**：`sysctl kern.ipc.maxsockbuf net.inet.tcp.autorcvbufmax`
- **一键撤销**：`sudo launchctl bootout system /Library/LaunchDaemons/com.local.tcp-tuning.plist && sudo rm -f /Library/LaunchDaemons/com.local.tcp-tuning.plist`（重启恢复默认）。

### 2. Surge 推荐配置模板

```ini
[Proxy]
🇺🇸 DMIT-v4 = snell, <VPS_IPv4>, <PORT>, psk=<YOUR_PSK>, version=6, mode=default, reuse=true, hybrid=off, block-quic=on, ecn=false
🇺🇸 DMIT-v6 = snell, <VPS_IPv6>, <PORT>, psk=<YOUR_PSK>, version=6, mode=default, reuse=true, hybrid=off, block-quic=on, ecn=false

[Proxy Group]
Proxy = select, Auto-Dual, "🇺🇸 DMIT-v4", "🇺🇸 DMIT-v6", DIRECT
Auto-Dual = smart, "🇺🇸 DMIT-v4", "🇺🇸 DMIT-v6"
```

- **`reuse=true`**：复用热 TCP 隧道，消除 150ms 重复握手延迟；
- **`block-quic=on`**：强制浏览器/YouTube 从 UDP QUIC 回落到调优好的 BBR TCP 隧道，避开移动跨境 UDP QoS；
- **`mode=default`**：Snell v6 默认加密 + 基于 PSK 的流量塑形（你的 CPU 支持 AES-NI + AVX2，开销极低）；
- **`ecn=false` / `hybrid=off`**：避免跨境路由丢 ECN 包与多网并发乱序；
- **`tfo`（不开启）**：`snell-server v6` 配置本身无 `tfo` 开关（服务端自动监听 TFO），但客户端现代 PQ-TLS 1.3 + Snell v6 首包（~2215B）超出 SYN MSS（1320B）物理上限，开启 TFO 无法触发且刷日志；配合 `reuse=true` 复用热连接更稳更干净；
- **`dns-ip-preference` 技巧**：若未来遇到流媒体/AI 站点对 VPS IPv6 弹验证码或风控，只需把服务端 `snell-server.conf` 中的 `dns-ip-preference` 改为 `prefer-ipv4`——**不影响 Surge 继续走超低丢包的 `🇺🇸 DMIT-v6` 入站**。

---

## 六、IPv6 临时隐私地址（RFC 4941）说明

VPS 通过 SLAAC 获取的默认 IPv6 后缀带 `ff:fe`（EUI-64，由 KVM 虚拟网卡 MAC 派生，并非你 Mac 的物理 MAC）。若希望隐私检测全绿：
- 在 `tune-vps-network.sh apply` 时选择启用 `use_tempaddr = 2`；
- **效果**：出站访问网站自动使用每 24 小时轮换的随机临时 IPv6，入站原固定 IPv6 保留不动（Surge 节点无需修改）；
- **务必验证**：收到路由器广播（或重启 VPS）后执行：
  ```bash
  ip -6 addr show dev eth0 scope global
  curl -6 -s --max-time 5 https://api64.ipify.org; echo
  ```
  确认 `curl -6` 能通过新生成的 `temporary dynamic` 地址正常通网（排除少数机房交换机单 `/128` 过滤）。

---

## 七、进阶速查：`ss -tinp` 怎么自己看懂并调参

测速时在 VPS 运行 `bash tune-vps-network.sh check`（等价于 `ss -tinp 'sport = :<PORT>'`），只需盯紧这 **8 个字段**：

| 字段 | 健康标准 | 异常含义与排查方向 |
|---|---|---|
| `wscale:8,10` | 客户端 ≥ 8，服务端 ≥ 10 | 若客户端为 `6`，说明客户端接收窗口被锁在 4MB |
| `snd_wnd` | 跑大流时能涨到 ~16 MB | 对端通告的接收窗口；若长期卡在 `4194240` 即被客户端限死 |
| `rwnd_limited` | 接近 `0%`（< 5%） | 越高说明 VPS 越常被迫等客户端窗口，需调大客户端接收缓冲或降丢包 |
| `bbr:(bw,mrtt,pacing_gain)` | 稳态 `pacing_gain: 1` 或 `1.25` | 若长期卡在 `2.88672`（Startup），说明严重丢包或窗口阻塞 |
| `retrans / data_segs_out` | 接近线路本底（本机 < 2.5%） | 显著高于小流量连接说明撞上了宽带限速池，适当下调 `fq maxrate` |
| `dsack_dups` | 接近 `0` | 偏高说明乱序被误判为丢包，适当调高 `tcp_max_reordering` |
| `notsent` | ~256 KB 左右 | 内核积压未发数据；过大易造成网页交互卡顿 |
| `tc -s qdisc` `dropped` | `0` | 非 0 说明 `fq` 队列本身溢出，可适当调大 `flow_limit` |

### 未来升级宽带怎么快速适配？
假设以后本地宽带从 500M 升级到 **1000M**：
1. **VPS 端（3 秒）**：运行 `bash tune-vps-network.sh rate`，输入 `950mbit`（或 `920mbit`）；32MB 窗口已覆盖 1Gbps @ 150ms（BDP ≈ 18.75MB），无需改 sysctl。
2. **Mac 端**：将 `autorcvbufmax` 从 `16777216`（16M）调整为 `25165824`（24M，150ms 下可撑 ~1.3 Gbps）即可。
