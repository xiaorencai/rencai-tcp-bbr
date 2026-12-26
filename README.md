# rencai-tcp-bbr

> Adaptive Linux TCP/BBR + FQ pacing tuner & `iperf3` auto-calibration script (zero external dependencies, pure POSIX `sh`, supports **systemd** & **OpenRC**).

一个通用、轻量的 Linux TCP/BBR + FQ 调优与 `iperf3` 自动校准脚本，针对不同内存规格、RTT、带宽及 init 系统生成差异化参数，解决“一套通用参数走天下”导致的突发重传、小内存 OOM 以及开启 IPv6 转发后丢失默认路由等常见问题。

## 核心特性

- **硬件与 BDP 自适应防 OOM**：根据实际内存（Tiny ≤600 MB / Small ≤1.5 GB / Medium ≤4 GB / Large >4 GB）、带宽与 RTT（`BDP = Mbps × 125 × RTT`）自动计算 `rmem_max` / `wmem_max` / `tcp_mem` / 连接队列上限。
- **`fq maxrate` 抑制 BBRv1 突发重传**：支持通过 `--iperf` 实测单流与四流吞吐、重传率及 `ss -tin` 信息，自动迭代搜索最佳 `fq maxrate`，在跑满带宽的同时尽量压低 STARTUP 重传。
- **云主机 IPv6 RA 断网防护**：在开启 `forwarding=1` 且检测到 IPv6 默认路由来自 RA / 链路本地网关时，自动写入 `net.ipv6.conf.{all,default,<nic>}.accept_ra = 2`，避免重启后丢失 IPv6。
- **内核键存在性过滤**：仅写入当前 `/proc/sys/` 实际存在的参数，避免 `tcp_fack` 等已移除键或关闭 IPv6 的主机报错。
- **多队列（`mq`）与单队列自动识别**：多 TX 队列网卡优先启用 `mq` + 每队列 `fq`，不支持时平滑回退到根队列 `fq`。
- **双 init 系统持久化**：自动识别并支持 **systemd**（`rencai-tcp-fq.service`）和 **OpenRC**（`/etc/local.d/50-rencai-tcp-fq.start`）。
- **零依赖纯 POSIX `sh`**：兼容 Debian / Ubuntu / RHEL / Rocky / Alma / Arch / Alpine（BusyBox `ash`、`dash`、`bash`），无需 Python 或 `jq`。
- **安全可回滚**：写入前自动备份至 `/var/lib/rencai-tcp-bbr/`，提供 `--dry-run` 预览、`--status` 只读巡检和 `--rollback` 一键回滚。

## 为什么不用一套通用网传参数？

1. **盲目把缓冲区设成 64 MB 会拖垮小内存 VPS**：512 MB 内存机器在高并发下容易触发 TCP 内存压力或 OOM。本脚本会按内存分档并按需设置 `tcp_mem`。
2. **BBRv1 STARTUP 阶段易突发过冲**：在高带宽到有界瓶颈链路（如千兆家宽）的传输中，BBRv1 探测速率可能短时远超接收端容量，产生大量丢包重传。配合 `fq` 单流 `maxrate` 限速平滑发包，通常能在保持满速的同时将单流重传降到接近 0%。
3. **开启 `net.ipv6.conf.all.forwarding=1` 会覆盖默认 `accept_ra=1`**：依赖 RA 下发 IPv6 默认路由的云主机重启后容易失去 IPv6 连通性，脚本会自动补齐 `accept_ra = 2`。
4. **过时的参数引发 `sysctl` 报错**：如 Linux 4.15+ 已移除 `tcp_fack`；脚本按 `/proc/sys/` 实时检测后输出。

## 快速开始

### 1. 先预览计划改动（只读，无需 root）

```sh
curl -fsSL https://raw.githubusercontent.com/xiaorencai/rencai-tcp-bbr/main/tcp-tune.sh | sh -s -- --dry-run
```

### 2. 自动检测硬件并一键应用

```sh
curl -fsSL https://raw.githubusercontent.com/xiaorencai/rencai-tcp-bbr/main/tcp-tune.sh | sudo sh
```

也可以指定预估带宽（Mbps）与往返延迟（ms）：

```sh
curl -fsSL https://raw.githubusercontent.com/xiaorencai/rencai-tcp-bbr/main/tcp-tune.sh | sudo sh -s -- --bw 1000 --rtt 80
```

### 3. `iperf3` 实测自动校准 `fq maxrate`

在你的目标接收端启动 `iperf3 -s -p 5201` 后，在待调优机器上运行：

```sh
curl -fsSL https://raw.githubusercontent.com/xiaorencai/rencai-tcp-bbr/main/tcp-tune.sh | sudo sh -s -- \
  --iperf example.com:5201 \
  --duration 6 \
  --max-trials 3 \
  --install-iperf \
  --cleanup-iperf \
  -y
```

> 校准完成后记得关闭测试端的 `iperf3 -s` 服务及临时端口转发。

### 4. 手动指定单流 `fq maxrate`

```sh
sudo sh tcp-tune.sh --bw 1000 --rtt 50 --maxrate 1050
```

### 5. 查看当前状态 / 一键回滚

```sh
sh tcp-tune.sh --status
sudo sh tcp-tune.sh --rollback
```

## 参数说明

| 参数 | 默认值 | 说明 |
|---|---|---|
| `--iperf HOST[:PORT]` | — | 连接 `iperf3` 服务端执行基线测速 + `fq maxrate` 自适应校准（默认端口 `5201`） |
| `--status` | — | 只读查看当前系统、内核、内存、网卡队列、sysctl、`qdisc` 及持久化状态 |
| `--dry-run` | — | 仅打印即将生成的 sysctl、`tc` 命令与持久化方案，不修改系统 |
| `--rollback` | — | 删除本脚本管理的文件、恢复最近一次备份、重置根队列并重载 sysctl |
| `--bw MBPS` | `1000` | 目标瓶颈带宽（Mbps），用于计算 BDP |
| `--rtt MS` | `80` | 预估 RTT（ms），用于计算 BDP |
| `--maxrate MBPS` | `0`（不限） | 手动设置 `fq` 单流 `maxrate`（Mbps），`0` 表示不启用限速 |
| `--duration SEC` | `6` | 单次 `iperf3` 测速时长（秒） |
| `--max-trials N` | `3` | `--iperf` 模式下最多自适应迭代次数 |
| `--forward` / `--no-forward` | 保持当前值 | 显式开启或关闭 IPv4/IPv6 转发（开启且存在 IPv6 RA 时自动保护 `accept_ra=2`） |
| `--swap [SIZE_MB]` | 关闭 | 若当前无 Swap 且内存 ≤2048 MB，自动创建持久化 `/swapfile`（根目录剩余空间不足 `SIZE_MB + 1024 MB` 时自动跳过） |
| `--install-iperf` | 关闭 | `--iperf` 模式下缺少 `iperf3` 时自动安装 |
| `--cleanup-iperf` | 关闭 | `--iperf` 校准完成后自动卸载由本脚本临时安装的 `iperf3` |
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

## 兼容系统

- **要求**：Linux 内核 `≥ 4.9`（支持 `tcp_bbr` 与 `sch_fq`）、`iproute2`（`ip` / `tc`）。
- **已覆盖 init 系统**：
  - `systemd`：Debian、Ubuntu、RHEL / Rocky / Alma / CentOS、Arch Linux 等。
  - `OpenRC`：Alpine Linux（兼容极小根分区，不强行建 Swap；`--cleanup-iperf` 自动清理包缓存）。
- **容器环境**：检测到非特权容器且 `/proc/sys/net/ipv4/tcp_congestion_control` 不可写时会自动提示并安全退出。

## 管理的文件路径

- `/etc/sysctl.d/99-rencai-tcp-bbr.conf`
- `/etc/modules-load.d/rencai-tcp-bbr.conf`
- systemd：`/usr/local/sbin/rencai-tcp-fq.sh`、`/etc/systemd/system/rencai-tcp-fq.service`
- OpenRC：`/etc/local.d/50-rencai-tcp-fq.start`
- 备份目录：`/var/lib/rencai-tcp-bbr/`

执行 `sudo sh tcp-tune.sh --rollback` 即可完整移除并恢复最近一次备份。

## 开发与测试

```sh
sh -n tcp-tune.sh
bash -n tcp-tune.sh
sh tests/test_tcp_tune.sh
```

## License

[MIT](./LICENSE)
