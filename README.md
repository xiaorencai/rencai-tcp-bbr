# rencai-tcp-bbr

> Adaptive Linux TCP/BBR + FQ pacing tuner & integrated `iperf3` auto-calibration tool (interactive Chinese menu + CLI, pure POSIX `sh`, supports **systemd** & **OpenRC**).

一个通用、轻量的 Linux TCP/BBR + FQ 调优与 `iperf3` 集成测速/自动校准脚本。启动即进入交互式中文菜单（支持**自动 / 手动 / 主动连接 `iperf3` / 家里 NAT 反向监听 `iperf3` / 只读测速体检 / 预览 / 状态 / 回滚**），也支持全参数命令行调用。

## 核心特性

- **交互式中文菜单（开箱即用）**：终端无参数运行（包括 `curl ... | sudo sh`）自动弹出菜单，支持自选 **IP / 域名 / `[IPv6]:端口`** 与测速时长；非交互管道或带参数则直接按 CLI 模式执行。
- **内置 NAT 反向监听测速/校准**：针对家里宽带处于 NAT / CGNAT、没有公网 IP 且无法端口映射的场景，VPS 端临时监听 `iperf3 -s`，家里设备加 `-R` 反向连接即可完成实测与自动寻优，测完自动停用监听。
- **自动检测客户端漏加 `-R`**：反向监听模式下若家里设备忘记加 `-R`，脚本会自动提示方向相反并重新等待，不会浪费校准轮次。
- **硬件与 BDP 自适应防 OOM**：根据实际内存（Tiny ≤600 MB / Small ≤1.5 GB / Medium ≤4 GB / Large >4 GB）、带宽与 RTT（`BDP = Mbps × 125 × RTT`）自动计算 `rmem_max` / `wmem_max` / `tcp_mem` / 连接队列上限。
- **`fq maxrate` 抑制 BBRv1 突发重传**：结合 `iperf3` 实测与 `ss -tin` 快照（`minrtt`、`cwnd`、`bbr bw`、`delivery_rate`、`reordering`），自动迭代搜索最优 `fq maxrate`。
- **云主机 IPv6 RA 断网防护**：在开启 `forwarding=1` 且检测到 IPv6 默认路由来自 RA / 链路本地网关时，自动写入 `net.ipv6.conf.{all,default,<nic>}.accept_ra = 2`。
- **多队列（`mq`）与单队列自动识别**：多 TX 队列网卡优先启用 `mq` + 每队列 `fq`，不支持时回退至根队列 `fq`。
- **双 init 系统持久化 + 安全回滚**：自动识别 **systemd** 与 **OpenRC**，修改前备份至 `/var/lib/rencai-tcp-bbr/`，支持 `--rollback` 一键回滚。
- **零依赖纯 POSIX `sh`**：兼容 Debian / Ubuntu / RHEL / Rocky / Alma / Arch / Alpine（`dash`、BusyBox `ash`、`bash`），无需 Python 或 `jq`。

## 快速开始（推荐：交互式菜单）

在任意 Linux VPS 上直接运行，即可打开中文菜单（内部通过 `/dev/tty` 读取输入，兼容 `curl | sudo sh`）：

```sh
curl -fsSL https://raw.githubusercontent.com/xiaorencai/rencai-tcp-bbr/main/tcp-tune.sh | sudo sh
```

菜单功能一览：

1. **自动模式**：自动检测硬件与网络，应用通用 BBR + FQ 调优（小内存无 Swap 时询问是否安全创建 Swap）。
2. **手动模式**：自定义目标带宽、RTT、`fq maxrate`、转发开关、Swap 与是否开机持久化。
3. **`iperf3` 实测校准（VPS 主动连接测试端）**：自选 IP / 域名 / `[IPv6]:端口`，自动迭代搜索最优 `fq maxrate`。
4. **`iperf3` 反向监听校准（家里是 NAT / 无公网 IP 专用）**：VPS 临时监听指定端口，家里设备加 `-R` 反向连接即可实测并校准。
5. **仅运行 `iperf3` 测速体检（不修改系统配置）**：支持主动连接与 NAT 反向监听两种方式，输出吞吐、重传、RTT、`cwnd` 与乱序信息。
6. **预览模式（Dry-Run）**：仅打印计划生成的 sysctl / `tc` / 持久化配置，不做任何修改。
7. **查看当前 TCP / BBR / FQ 状态**。
8. **一键回滚**：移除本脚本管理的文件、恢复备份并重置根队列。

## 家里是 NAT / 无公网 IP 怎么测试与校准？

家用宽带常见处于多层 NAT 或运营商 CGNAT 后，没有公网 IPv4、无法做端口映射，这时 VPS **无法主动连回**家里。推荐以下 3 种方式：

### 方案 1（最推荐）：NAT 反向监听模式（`--iperf-listen` / 菜单选项 4）

由 **VPS 临时监听端口**，由**家里电脑 / NAS / 路由器主动向外连接 VPS** 并加上 `-R`（反向测试：VPS 发包、家里收包）：

1. 确保云厂商安全组与本机防火墙临时放行 TCP 端口（默认 `5201`，可自定义）。
2. 在 VPS 上运行菜单选 `4`，或直接执行：
   ```sh
   curl -fsSL https://raw.githubusercontent.com/xiaorencai/rencai-tcp-bbr/main/tcp-tune.sh | sudo sh -s -- \
     --iperf-listen 5201 --install-iperf --cleanup-iperf
   ```
3. 在家里设备（Linux / macOS / Windows / NAS / 路由器）上执行脚本提示的命令（**务必带 `-R`**）：
   ```sh
   iperf3 -c <VPS公网IP或域名> -p 5201 -R -t 6 -P 1
   ```
4. 脚本会在 VPS 端自动采集发包速率、重传包数、重传率及 `ss -tin` 中的 `minrtt` / `cwnd` / `bbr bw`，并提示你配合重新执行相同命令完成最多 N 轮 `fq maxrate` 自动寻优。
5. 完成后监听会自动停止，**记得及时关闭云安全组/防火墙上临时放行的端口**。

> **为什么反向模式也能精准调优 VPS？** BBR 的拥塞控制、pacing 速率、`fq maxrate` 及 TCP 重传计数全部发生在**发送端（VPS）**；`-R` 让 VPS 成为真正的 TCP 发送方，因此穿透任何 NAT 都能精准校准 VPS 的发包行为。若误忘加 `-R`，脚本会自动检测并提醒重试。

### 方案 2：公网 IPv6 直连

如果家里宽带已分配公网 IPv6，可在路由器防火墙放行目标设备 IPv6 的 `5201/TCP`，然后在 VPS 上使用带方括号的 IPv6 地址主动测试：

```sh
sudo sh tcp-tune.sh --iperf "[2001:db8::1]:5201" --install-iperf --cleanup-iperf -y
```

### 方案 3：虚拟局域网隧道直连（Tailscale / ZeroTier / WireGuard）

若家里与 VPS 同处于 Tailscale / ZeroTier / WireGuard 等组网中，可直接用 `--iperf <虚拟IP>:5201` 发起测速；注意隧道存在封装开销与加密成本，实测带宽上限通常比公网直连略保守，且建议留意 MTU（如 1280/1420）对吞吐的影响。

## 命令行常用用法

```sh
# 显式打开交互式菜单
sudo sh tcp-tune.sh --menu

# 非交互自动调优
sudo sh tcp-tune.sh --auto

# 只读预览计划改动（无需 root）
sh tcp-tune.sh --dry-run

# 指定带宽 / RTT / 单流 maxrate 手动调优
sudo sh tcp-tune.sh --bw 1000 --rtt 50 --maxrate 1050

# 主动连接 iperf3 服务端自动校准（支持 IPv4 / 域名 / [IPv6]:端口）
sudo sh tcp-tune.sh --iperf example.com:5201 --duration 6 --max-trials 3 --install-iperf --cleanup-iperf -y

# NAT 反向监听校准（VPS 监听，家里加 -R 连接）
sudo sh tcp-tune.sh --iperf-listen 5201 --duration 6 --max-trials 3 --install-iperf --cleanup-iperf

# 只读测速体检（不修改任何 sysctl / qdisc）
sh tcp-tune.sh --test 203.0.113.10:5201
sh tcp-tune.sh --test-listen 5201

# 查看当前状态 / 一键回滚
sh tcp-tune.sh --status
sudo sh tcp-tune.sh --rollback
```

## 参数说明

| 参数 | 默认值 | 说明 |
|---|---|---|
| `--menu` | TTY 无参时自动启用 | 显式进入交互式中文菜单 |
| `--auto` | — | 非交互自动检测硬件并应用调优 |
| `--iperf HOST[:PORT]` | — | 主动连接 `iperf3` 服务端执行基线测速 + `fq maxrate` 自适应校准（默认端口 `5201`，支持 `[IPv6]:端口`） |
| `--iperf-listen [PORT]` | `5201` | NAT 反向监听校准模式（VPS 监听，家里设备带 `-R` 连接） |
| `--test HOST[:PORT]` | — | 只读主动 `iperf3` 测速体检（不修改任何配置） |
| `--test-listen [PORT]` | `5201` | 只读 NAT 反向监听 `iperf3` 测速体检（不修改任何配置） |
| `--listen-timeout SEC` | `180` | 监听模式下每轮等待家里连接的超时秒数 |
| `--no-p4` | 关闭 | 跳过校准结束后的 `-P 4` 多流复测（或跳过 `--test` 的四流加测） |
| `--bw MBPS` | `1000` | 目标瓶颈带宽（Mbps），用于计算 BDP |
| `--rtt MS` | `80` | 预估 RTT（ms），用于计算 BDP |
| `--maxrate MBPS` | `0`（不限） | 手动设置 `fq` 单流 `maxrate`（Mbps），`0` 表示不启用限速 |
| `--duration SEC` | `6` | 单次 `iperf3` 测速时长（秒） |
| `--max-trials N` | `3` | 校准模式下最多自适应迭代次数 |
| `--forward` / `--no-forward` | 保持当前值 | 显式开启或关闭 IPv4/IPv6 转发（开启且存在 IPv6 RA 时自动保护 `accept_ra=2`） |
| `--swap [SIZE_MB]` | 关闭 | 若无 Swap 且内存 ≤2048 MB，自动创建持久化 `/swapfile`（根目录剩余空间不足 `SIZE_MB + 1024 MB` 时自动跳过） |
| `--install-iperf` | 关闭 | `iperf3` 模式下缺少 `iperf3` 时自动安装 |
| `--cleanup-iperf` | 关闭 | 结束后自动卸载由本脚本临时安装的 `iperf3` |
| `--nic IFACE` | 自动检测 | 手动指定主网卡名称 |
| `--no-persist` | 持久化 | 仅运行时生效，不写入 `/etc/sysctl.d` 或开机服务 |
| `-y, --yes` | 关闭 | 跳过交互式确认 |
| `-h, --help` | — | 显示帮助信息 |
| `-v, --version` | — | 显示版本号 |

## 内存与 BDP 分档规则

| 档位 | 内存范围 | `rmem_max` 上限 | `wmem_max` 上限 | `tcp_mem`（页） | `somaxconn` | `file-max` |
|---|---|---|---|---|---|---|
| Tiny | `≤ 600 MB`（且带宽 `≤ 300M`） | `8 MiB` | `16 MiB` | `12288 18432 24576` | `4096` | `262144` |
| Tiny | `≤ 600 MB`（带宽 `> 300M`） | `16 MiB` | `32 MiB` | `16384 24576 32768` | `4096` | `262144` |
| Small | `601–1536 MB` | `32 MiB` | `64 MiB` | `32768 49152 65536` | `8192` | `524288` |
| Medium | `1537–4096 MB` | `32 MiB`（`>3G` 为 `64 MiB`） | `64 MiB` | 内核默认自适应 | `16384` | `1048576` |
| Large | `> 4096 MB` | `64 MiB` | `64 MiB`（`≥2.5G` 为 `128 MiB`） | 内核默认自适应 | `32768` | `2097152` |

脚本按 `wmem_max ≈ 4 × BDP`、`rmem_max ≈ 3 × BDP` 向上取整至 `{8, 16, 32, 64, 128} MiB` 并受上述档位上限约束。

## 管理的文件路径

- `/etc/sysctl.d/99-rencai-tcp-bbr.conf`
- `/etc/modules-load.d/rencai-tcp-bbr.conf`
- systemd：`/usr/local/sbin/rencai-tcp-fq.sh`、`/etc/systemd/system/rencai-tcp-fq.service`
- OpenRC：`/etc/local.d/50-rencai-tcp-fq.start`
- 备份目录：`/var/lib/rencai-tcp-bbr/`

执行 `sudo sh tcp-tune.sh --rollback` 或在菜单选择 `8` 即可完整移除并恢复最近一次备份。

## 开发与测试

```sh
sh -n tcp-tune.sh
bash -n tcp-tune.sh
shellcheck -s sh tcp-tune.sh tests/test_tcp_tune.sh
sh tests/test_tcp_tune.sh
```

## License

[MIT](./LICENSE)
