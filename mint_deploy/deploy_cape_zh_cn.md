# CAPE v2 部署手册（Windows 10 分析机 + 已标注恶意样本）

> 目标主机：当前这台 Linux Mint 21.3（Ubuntu 22.04 `jammy` 基底），KVM 已开启，62 GB 内存，1.1 TB 可用磁盘。
> 目标：CAPE 主机 + 1 台 Windows 10 分析 VM（完全隔离、无外网），批量提交已标注样本，产出行为报告。
> 原则：**先跑通一台 VM、一个良性样本，再上真实恶意样本。**

---

## 0. 开始前必读

### 0.1 安全边界

这是**活体恶意软件**分析环境，按以下红线执行：

- CAPE 主机尽量专用；至少不要在存放重要资料的机器上直接跑。
- Windows VM **只能**接 `hostonly`（`virbr1`）隔离网络，不能有 NAT/桥接网卡。
- VM 内**不要**挂载宿主机共享目录，不要启用共享剪贴板/USB 透传。
- 样本只放在 `/opt/cape_samples`，权限 `700`，不要在宿主机上双击运行。
- 当前主机在校园网 `<HOST_IP>`。CAPE Web 默认监听 `0.0.0.0:8000` 且默认关闭登录认证，本文会把它改成只监听 `127.0.0.1`。远程访问请走 SSH 隧道。
- CAPE 安装脚本会把 QEMU 进程配置为以 `root` 运行（上游默认）。KVM 逃逸即主机 root，务必保持主机补丁更新、VM 无外网。
- 本机有 3 个 host-network 容器（见 0.6）。本方案**不重装系统**；第 4 节官方 `all` 需要一次重启，容器是 `restart=unless-stopped`，重启后 Docker 会自动拉起。已确认这些容器不使用 KVM/libvirt，替换 qemu/libvirt 包不影响它们。

### 0.2 当前主机的两个已知兼容性问题

CAPE 官方只支持 Ubuntu 22.04/24.04。当前是 Linux Mint 21.3，本文用**不重装系统**的方式适配（第 4 节官方 `all` + 一次重启，容器可自动恢复）：

1. Mint 的 `lsb_release -cs` 返回 `virginia`，而 CAPE 安装脚本会拿它拼 MongoDB / PostgreSQL / Tor 的 APT 源，导致源 404。本文会放一个 `cape-config.sh`，只在安装脚本内部把 `-cs` 映射成 `jammy`。
2. 当前网络访问 `deb.torproject.org` 会 TLS 失败，导致 Tor 那行 `apt-get install` 整体失败。本文会打一个小补丁，把 Tor 改为从 Ubuntu/Mint 源安装；本部署使用 `route = none`，不依赖 Tor。

> 如果你愿意重装系统，**推荐直接装 Ubuntu 24.04 LTS 或 22.04 LTS**，可以跳过 0.2 的所有适配，后续步骤完全一样。是否重装由你决定；下面按“保留当前 Mint”写。

### 0.3 时间预估

| 阶段 | 预计耗时 |
|---|---|
| KVM/QEMU 源码编译 | 20–40 分钟 |
| CAPE + 依赖安装 | 30–60 分钟 |
| Windows 10 安装与配置 | 30–60 分钟 |
| 冒烟测试 | 10 分钟 |

长时间命令建议放在 `tmux` 里跑：

```bash
tmux new -s cape
# 断开：Ctrl-b 然后按 d；回来：tmux attach -t cape
```

### 0.4 执行顺序速查

| 顺序 | 做什么 | 检查点 |
|---|---|---|
| 1 | 环境检查 | A |
| 2 | 装基础工具 | — |
| 3 | 复制 CAPE 到 `/opt/CAPEv2`、Mint shim、Tor 补丁 | B |
| 4 | 装 KVM/QEMU/libvirt（官方 `all` + 重启） | C |
| 5 | 装 CAPE（`base`） | D |
| 6 | 建隔离网络 `virbr1` | E |
| 7 | 装 Windows 10、配静态 IP/agent、拍快照 | F、G |
| 8 | 配 CAPE 指向 `win10`，启服务 | H |
| 9 | 良性样本冒烟测试 | I |
| 10 | 提交 1 个真实标注样本，再批量 | J |

> **迁移到另一台 Linux Mint 21.3**：先看 **附录 C**（必须复制/必须重做/不能照搬/验收顺序/安全边界）。下面的检查点 A–J 是**当前这台机器的历史验收记录**，新机器不能照搬状态，要按附录 C 的顺序重新走一遍，再对照 A–J 的标准验收。

### 0.5 安装范围与“污染”审计

CAPE 部署是有意的系统级改动，不是包管理器污染。需要知道边界：

- **会改**：源码替换 qemu/libvirt；安装 MongoDB/PostgreSQL 等 apt 包；`/opt/CAPEv2`；`/usr/local/share/uv/python`（自包含 Python 3.14）；systemd 单元；sysctl/GRUB。YARA 的 Python 绑定由 `uv sync` 安装 `yara-x`，不是 apt 包。
- **不会改**：系统 Python（仍是 `/usr/bin/python3.10`）；用户级 `~/.local/bin/uv`；Docker 容器；SSH。

uv 的情况：

- `/usr/local/bin/uv` 是系统级 uv（CAPE 的 systemd 服务固定用它）。如果它**在 CAPE 安装前已存在**，`cape2.sh` 会直接复用，不会覆盖；如果不存在才会安装。
- 用户自己的 `~/.local/bin/uv` 不受影响；`PATH` 里 `~/.local/bin` 通常在前，所以日常 `uv` 仍走用户级版本。
- 两套 uv 并存是正常的，不要删 `/usr/local/bin/uv`（删了 CAPE 服务起不来）。
- 如果确实想只保留系统级 uv，不要直接 `rm`，先备份移走用户级二进制（可逆）：

```bash
mkdir -p /home/<user>/uv-0.11.21-backup
mv /home/<user>/.local/bin/uv /home/<user>/.local/bin/uvx /home/<user>/uv-0.11.21-backup/
hash -r
which -a uv          # 应只剩 /usr/local/bin/uv
uv --version         # 应为系统级 0.13.10
```

  用户级缓存/工具链 `~/.local/share/uv`、`~/.cache/uv` 可以保留，不会和系统 uv 冲突。要回退就把备份的两个文件移回 `~/.local/bin/` 再 `hash -r`。

审计命令（只读）：

```bash
which -a uv
/usr/local/bin/uv --version
/home/<user>/.local/bin/uv --version
python3 --version
python3 -c 'import django' 2>&1 | tail -1     # 应报 ModuleNotFoundError
dpkg --audit                                   # 应无输出
sudo apt-get check                             # 应无依赖错误
systemctl --failed --no-pager
docker ps
```

预期 failed 服务只有：`cape-processor`（配置完成前/旧失败状态）、`suricata`（可选组件）、`casper-md5check`（Mint 自带，和 CAPE 无关）。`cape` 在 Stage 8 配置 VM 前失败也是预期的。

### 0.6 本机容器情况（已核对）

当前有 3 个运行中的容器：

| 容器 | 镜像 | 网络 | 重启策略 | 使用 KVM/libvirt？ |
|---|---|---|---|---|
| `fvp-ubuntu-ssh-expose` | `aemfvp-builder:rme` | host | unless-stopped | 否 |
| `Qwen3_Embedding_8B_FP8_DYNAMIC_open_webui_front` | `ghcr.io/open-webui/open-webui:main` | host | unless-stopped | 否 |
| `Qwen3_Embedding_8B_FP8_DYNAMIC_container` | `vllm/vllm-openai:latest` | host | unless-stopped | 否 |

CAPE 需要的端口 `5432`、`27017`、`8000`、`2042`、`5900` 当前都空闲；`3000`、`8001`、`7890` 等是其他服务，CAPE 不使用。

结论：

- **不重装系统**；第 4 节用官方 `all` + 一次重启，重启后固定为 modular libvirt。容器由 docker-compose 管理、`restart=unless-stopped`，重启后 Docker 会自动拉起；必要时在 compose 目录执行 `docker compose up -d` 或 `docker start <容器名>`。
- 第 3.4 节保留主机时区、IPv6、Docker 的 bridge-nf 设置，避免 CAPE 安装脚本改动容器依赖的网络/时间配置。
- 安装过程会重启 libvirt 相关服务、替换 qemu/libvirt 包；这 3 个容器不使用它们，不会受影响。
- 建议安装前留一份容器快照，方便出问题时对照：

```bash
docker ps --format 'table {{.Names}}\t{{.Image}}\t{{.Ports}}\t{{.Status}}' \
  | tee /home/<user>/docker-before-cape.txt
docker ps -q | xargs -r docker inspect \
  --format '{{.Name}} restart={{.HostConfig.RestartPolicy.Name}} net={{.HostConfig.NetworkMode}}' \
  | tee -a /home/<user>/docker-before-cape.txt
ss -ltnp | grep -E ':(5432|27017|8000|2042|5900)\b' || true
```

---

## 1. 环境检查（只读）

先确认底层条件，避免装到一半才发现问题：

```bash
LC_ALL=C lsb_release -a
uname -r
LC_ALL=C lscpu | grep -E 'Model name|Virtualization'
grep -cE 'vmx|svm' /proc/cpuinfo
free -h
df -h /
ls -l /dev/kvm
systemd-detect-virt
ip -br a
ip route | head
virsh net-list --all
```

**预期**：

- `systemd-detect-virt` 输出 `none`（说明是裸机，不是嵌套虚拟化）。
- `grep -cE 'vmx|svm'` 大于 0，`/dev/kvm` 存在。
- 根分区可用空间 ≥ 200 GB（Windows VM + 样本 + 报告）。
- 默认路由走 `enp4s0`，`virsh net-list` 里当前只有 `default`。

> ✅ **检查点 A**：把上面整段输出发给我，确认没有异常后再继续。

---

## 2. 安装基础工具

```bash
sudo apt update
sudo apt install -y \
  aptitude software-properties-common ca-certificates \
  curl wget git jq unzip tar xz-utils \
  build-essential pkg-config libssl-dev python3-dev python3-pip python3-venv python3-tomli \
  genisoimage tigervnc-viewer mingw-w64 \
  libgtk-3-dev libvte-2.91-dev
```

说明：

- `aptitude` 是 CAPE 的 KVM 安装脚本强依赖，Mint 默认没装，必须先装。
- `tigervnc-viewer` 用来连 VM 控制台。CAPE 的 KVM 脚本会清理发行版 QEMU/libvirt 相关包，`virt-manager`/`virt-viewer` 可能会被一并移除，所以不要依赖它们。
- `mingw-w64` 用来编译后面的良性测试样本。
- `genisoimage` 用来给 Windows VM 做一个“工具光盘”。
- `libgtk-3-dev`、`libvte-2.91-dev` 是 QEMU `--enable-gtk` 的编译依赖；CAPE 的 KVM 脚本依赖列表里没有显式包含它们，提前装好可以避免 QEMU configure 阶段失败。
- `python3-tomli` 是 Python 3.10 下 QEMU `mkvenv` 的硬依赖（Python 3.11+ 才内置 `tomllib`）；缺它会直接报 `found no usable tomli, please install it`。

> 如果 `apt update` 有报错，先解决源的问题再继续。

---

## 3. 准备 CAPE 代码和 Mint 适配

### 3.1 复制到 `/opt/CAPEv2`

不要把现有克隆留在 `/home/<user>` 下直接跑：`/home/<user>` 权限是 `750`，CAPE 的 `cape` 用户无法穿过；而且安装脚本默认根目录是 `/opt/CAPEv2`。

```bash
if [ ! -d /opt/CAPEv2 ]; then
  sudo cp -a /home/<user>/cape_deployment/CAPEv2 /opt/CAPEv2
fi
sudo chown -R <user>:<user> /opt/CAPEv2
ls -ld /opt/CAPEv2
```

**源码归档版本（迁移前先确认）**：`/home/<user>/cape_deployment/CAPEv2` 的 `master` 基于 `db4071979`（Mint 补丁与镜像锁），其后还有 `mint_deploy/` 文档提交；已推送到本项目的 Mint 下游仓库：

```text
https://github.com/Oldmemory1/CAPEv2-For-LinuxMint-213Virginia.git
```

该分支包含三个本地提交（最后一个只增加 `mint_deploy/` 文档）：`e02bcaffd`（镜像版 `pyproject.toml`/`uv.lock`）和 `db4071979`（`cape2.sh`/`kvm-qemu.sh` 的 Mint 补丁 + 纳入版本管理的 `cape-config.sh`）。用 `cp -a` 复制整个目录会连同这些文件一起带走；新机器也可以直接 `git clone` 这个下游仓库（而不是上游 `kevoreilly/CAPEv2`）。如果新机器重新 clone 上游，则拿不到镜像锁和 Mint 补丁，必须按 §3.2/§3.3/§3.4 重新打 shim 与安装器补丁，并按 §5.1 重新生成镜像版 `pyproject.toml`/`uv.lock`。

> 迁移时把命令里的 `<user>` 换成新机器实际用户名（仅用于复制/预置文件）；`cape2.sh` 内部固定使用 `cape` 用户（`USER="cape"`），安装时会创建该用户并把 `/opt/CAPEv2` chown 给 `cape`。运行环境 `/opt/CAPEv2` 本机仍是旧 HEAD `76ea2a63c`（2026-11-28，带旧 yara-python 补丁），不能拿它判断归档源码的行为；版本分界见 §5.3。

### 3.2 添加 Mint codename / release 兼容 shim

宿主机 `lsb_release` 暴露的是 Mint 自己的值：`-cs` 返回 `virginia`、`-rs` 返回 `21.3`。第三方 APT 源只认 Ubuntu base 的 `jammy`；CAPE 可选组件的下载 URL 还会用这两个值拼 `Ubuntu-jammy-22.04.tar.xz`、`die_3.10_Ubuntu_22.04_amd64.deb` 这类资产名。安装脚本通过 source 同一个 shim，在**运行安装脚本的 shell 内**替换 `lsb_release`。

副本关系（迁移时至少保留前两份）：

- **源仓库（版本化）**：`/home/<user>/cape_deployment/CAPEv2/cape-config.sh`，下面是权威内容；
- **安装目录**：`/opt/CAPEv2/cape-config.sh`，由源仓库复制过去；`cape2.sh` / `kvm-qemu.sh` 从 CWD=`/opt/CAPEv2` source 它（`kvm-qemu.sh` 需先按 §3.4 打钩子；上游只 source `kvm-config.sh`）；
- **项目根归档**：`/home/<user>/cape_deployment/cape-config.sh`，内容与上面一致。
- **迁移到新机器**：至少复制“源仓库副本 + `deploy_cape.md`”；项目根归档副本只是本机留档，可选。三份内容应一致（§11.7 有 `diff -q` 核对命令）。

> shim 注释里写 `cape2.sh and kvm-qemu.sh do`，是指在 §3.4 给 `kvm-qemu.sh` 打上钩子之后；上游原版 `kvm-qemu.sh` 只有 `kvm-config.sh` 钩子。

```bash
cat > /home/<user>/cape_deployment/CAPEv2/cape-config.sh <<'EOF'
# Linux Mint compatibility shim for the CAPEv2 installer scripts.
#
# Mint reports its own codename and release through lsb_release
# (e.g. virginia / 21.3), while third-party APT repositories and CAPE's
# optional download URLs only know the Ubuntu base values. Source this
# file in the shell that runs the installer (CWD must be /opt/CAPEv2):
#
#     cd /opt/CAPEv2
#     . ./cape-config.sh
#
# It replaces `lsb_release` with a shell function in the sourcing shell:
#
#     lsb_release -cs / -sc / --codename --short    virginia -> jammy
#     lsb_release -rs / -sr / --release --short     jammy -> 22.04
#                                                   noble -> 24.04
#                                                   focal -> 20.04
#
# Unknown Ubuntu codenames fall back to the real release value, and every
# other option (-a, -d, -i, -v, ...) is passed through unchanged, so
# `lsb_release -a` still reports the real Linux Mint identity.
#
# Scope and limitations:
#   - Only shells that explicitly source this file are affected. The
#     installers must source it themselves (cape2.sh and kvm-qemu.sh do).
#   - External processes such as add-apt-repository, apt or Python tools
#     are NOT affected: they still see virginia / 21.3.
#   - Active only when /etc/os-release has ID=linuxmint and a non-empty
#     UBUNTU_CODENAME; on Ubuntu and other distributions it is a no-op.
#   - POSIX sh / bash compatible; prints nothing when sourced.
if [ -r /etc/os-release ] && (
    . /etc/os-release 2>/dev/null
    [ "${ID:-}" = "linuxmint" ] && [ -n "${UBUNTU_CODENAME:-}" ]
); then
    # Import os-release values for the mappings below (Mint only).
    . /etc/os-release 2>/dev/null

    lsb_release() {
        case "${1:-}" in
            -cs|-sc)
                printf '%s\n' "$UBUNTU_CODENAME"
                ;;
            -rs|-sr)
                case "$UBUNTU_CODENAME" in
                    jammy) printf '%s\n' "22.04" ;;
                    noble) printf '%s\n' "24.04" ;;
                    focal) printf '%s\n' "20.04" ;;
                    *)     command lsb_release "$@" ;;
                esac
                ;;
            --codename)
                if [ "${2:-}" = "--short" ] && [ "$#" -eq 2 ]; then
                    printf '%s\n' "$UBUNTU_CODENAME"
                else
                    command lsb_release "$@"
                fi
                ;;
            --release)
                if [ "${2:-}" = "--short" ] && [ "$#" -eq 2 ]; then
                    case "$UBUNTU_CODENAME" in
                        jammy) printf '%s\n' "22.04" ;;
                        noble) printf '%s\n' "24.04" ;;
                        focal) printf '%s\n' "20.04" ;;
                        *)     command lsb_release "$@" ;;
                    esac
                else
                    command lsb_release "$@"
                fi
                ;;
            *)
                command lsb_release "$@"
                ;;
        esac
    }
fi
EOF

# 安装脚本从 CWD=/opt/CAPEv2 读取 ./cape-config.sh
sudo cp -a /home/<user>/cape_deployment/CAPEv2/cape-config.sh /opt/CAPEv2/cape-config.sh

cd /opt/CAPEv2
bash -c '. ./cape-config.sh; echo "cs=$(lsb_release -cs) sc=$(lsb_release -sc) rs=$(lsb_release -rs) sr=$(lsb_release -sr)"'
bash -c '. ./cape-config.sh; lsb_release -a' | head -5
```

**预期输出**：

- `cs=jammy sc=jammy rs=22.04 sr=22.04`
- `lsb_release -a` 仍显示 `Distributor ID: Linuxmint`、`Description: Linux Mint 21.3`、`Release: 21.3`、`Codename: virginia`（`-a` 原样透传）。

说明：

- codename 映射沿用原行为：`-cs/-sc` 取 `UBUNTU_CODENAME`（`virginia → jammy`）；`-rs/-sr` 映射为 `jammy → 22.04`、`noble → 24.04`、`focal → 20.04`，未知 codename 回退真实 `lsb_release`。shim 只在 `/etc/os-release` 的 `ID=linuxmint` 且 `UBUNTU_CODENAME` 非空时生效；Ubuntu 上是 no-op。
- shim 只影响 source 它的 shell。`add-apt-repository` 等外部进程仍看到 `virginia`；本部署的 Suricata 7.0 PPA 是手工取 key + 写 `.list` 绕过的（§5.2），不依赖 shim。以后加别的 PPA 仍需单独处理 codename。
- `-rs` 供 `install_DIE`（`die_3.10_Ubuntu_22.04_amd64.deb`，已验证存在）和 `install_IntroVirt` 等**可选**路径使用；`base` 流程不依赖它（`UBUNTU_VERSION` 只被 `install_DIE` 使用）。
- `install_IntroVirt` 仍可能失败：上游 v0.57.5 已把资产改名为 `introvirt_ubuntu-22.04_Release.zip`，`/latest/download/Ubuntu-jammy-22.04.tar.xz` 现在 404；它是可选模块，`base` 不调用，需要时单独修。

> **上游态度（2026-11-30）**：CAPE 维护者明确表示不维护 Linux Mint（部分包名/行为与 Ubuntu 不同），Mint issue 不再推进上游。`cape-config.sh` + `kvm-qemu.sh` source 钩子是**长期本地方案**；每台新 Mint 机器都要重新复制 shim 并打钩子，不能指望上游合并。

### 3.3 规避不可达的 Tor 源

当前网络访问 `deb.torproject.org` 会报 `SSL routines::unexpected eof while reading`。CAPE 默认会从那装 `deb.torproject.org-keyring`，导致整行 apt 失败。打一个小补丁，让 Tor 用 Ubuntu/Mint 自带包：

```bash
sudo sed -i \
  's#sudo apt-get install -y tor deb.torproject.org-keyring libzstd1#sudo apt-get install -y tor libzstd1 || true#' \
  /opt/CAPEv2/installer/cape2.sh

grep -n "apt-get install -y tor" /opt/CAPEv2/installer/cape2.sh
```

**预期**：看到 `sudo apt-get install -y tor libzstd1 || true`。

> 实测备注（2026-11-29）：本次 `cape-install.log` 里的表现是 `gpg: no valid OpenPGP data found` 和 `Could not resolve 'deb.torproject.org'`，属于同一类“源不可达”；下面的补丁同样适用。`difference.md` §6 记录了这处手册与实际日志的差异。

### 3.4 容器友好：不改主机时区 / IPv6 / bridge-nf

本机容器走 host 网络，改主机时区或禁用 IPv6 可能影响它们。CAPE 不依赖这些改动，所以在安装前把 `cape2.sh` 里对应行改成“保持现状”：

```bash
# 保留主机时区（Asia/Shanghai）；CAPE 分析不依赖主机时区
sudo sed -i 's/^    timedatectl set-timezone UTC/    # timedatectl set-timezone UTC/' \
  /opt/CAPEv2/installer/cape2.sh

# 不禁用 IPv6
sudo sed -i \
  -e 's/net.ipv6.conf.all.disable_ipv6 = 1/net.ipv6.conf.all.disable_ipv6 = 0/' \
  -e 's/net.ipv6.conf.default.disable_ipv6 = 1/net.ipv6.conf.default.disable_ipv6 = 0/' \
  /opt/CAPEv2/installer/cape2.sh

# 不把 Docker 使用的 bridge-nf 关掉（保持 1）
sudo sed -i \
  -e 's/net.bridge.bridge-nf-call-ip6tables = 0/net.bridge.bridge-nf-call-ip6tables = 1/' \
  -e 's/net.bridge.bridge-nf-call-iptables = 0/net.bridge.bridge-nf-call-iptables = 1/' \
  -e 's/net.bridge.bridge-nf-call-arptables = 0/net.bridge.bridge-nf-call-arptables = 1/' \
  /opt/CAPEv2/installer/cape2.sh

# 用 dnsmasq-base（只提供 libvirt 需要的二进制）代替 dnsmasq 服务，避免它去抢 53 端口
sudo sed -i 's/ dnsmasq / dnsmasq-base /' /opt/CAPEv2/installer/kvm-qemu.sh

# 上游 kvm-qemu.sh 只有 kvm-config.sh 钩子，没有 cape-config.sh；
# 新机器复制源码后必须重新执行下面这段，否则 Mint 上仍走“非 jammy”分支。
# 给 kvm-qemu.sh 加与 cape2.sh 相同的 shim source 钩子（Mint 适配），
# 放在变量定义之后、第一次使用 lsb_release 之前：否则第 675 行
# if [ $(lsb_release -sc) != "jammy" ] 在 Mint 上会走“非 jammy”分支，
# 尝试安装 22.04 已不提供的包。
if ! grep -q 'cape-config.sh' /opt/CAPEv2/installer/kvm-qemu.sh; then
sudo sed -i '/^systemctl mask sleep.target/i\
# Mint compatibility: source the cape2.sh shim (virginia -> jammy); requires CWD=/opt/CAPEv2.\
if [ -f "./cape-config.sh" ]; then\
    . ./cape-config.sh\
fi\
' /opt/CAPEv2/installer/kvm-qemu.sh
fi

grep -nE 'timedatectl set-timezone|disable_ipv6 =|bridge-nf-call' /opt/CAPEv2/installer/cape2.sh | head -20
grep -n ' dnsmasq' /opt/CAPEv2/installer/kvm-qemu.sh | head
grep -n -B3 -A3 'cape-config.sh' /opt/CAPEv2/installer/kvm-qemu.sh
```

**预期**：

- `timedatectl set-timezone UTC` 那一行被注释掉。
- `net.ipv6.conf.all.disable_ipv6 = 0`、`net.ipv6.conf.default.disable_ipv6 = 0`。
- `net.bridge.bridge-nf-call-* = 1`。
- `kvm-qemu.sh` 的依赖列表里是 `dnsmasq-base`，不是 `dnsmasq`。

> **如果你更希望全量安装 `dnsmasq`**：可以装，但系统服务必须保持 disabled/inactive。当前 53 端口已经被 `systemd-resolved`（127.0.0.53）和 libvirt 的两个网络实例（192.168.1.1、192.168.122.1）占用；系统级 dnsmasq 再启动会冲突。
>
> ```bash
> printf 'ENABLED=0\n' | sudo tee /etc/default/dnsmasq
> sudo apt install -y -o Dpkg::Options::="--force-confold" dnsmasq
> sudo systemctl disable --now dnsmasq 2>/dev/null || true
>
> dpkg-query -W -f='${Package} ${Version}\n' dnsmasq dnsmasq-base
> systemctl is-enabled dnsmasq; systemctl is-active dnsmasq
> ss -ltn | grep ':53'
> ```
>
> 预期：`dnsmasq` 和 `dnsmasq-base` 都已安装；`dnsmasq.service` 为 `disabled`/`inactive`；53 端口仍然只显示 `127.0.0.53`、`192.168.1.1`、`192.168.122.1`。`kvm-qemu.sh` 的 `dnsmasq-base` 补丁可以保留，不影响你手动装全量包。详见 `difference.md` D8。
- `kvm-qemu.sh` 顶部（`DNS_SECONDARY` 之后、`systemctl mask sleep.target` 之前）出现 source `./cape-config.sh` 的钩子，与 `cape2.sh` 的钩子一致。

> 钩子使用相对路径 `./cape-config.sh`，所以必须像 §4.1 那样从 `/opt/CAPEv2` 运行 `sudo bash installer/kvm-qemu.sh ...`；从其它目录运行会静默跳过（`[ -f ]` 不成立），第 675 行又会走“非 jammy”分支。

> 这个钩子**不在上游 `kvm-qemu.sh` 里**（上游只 source `kvm-config.sh`），但已包含在本项目源码归档的下游提交 `db4071979` 中。新机器复制归档或 clone 下游仓库后无需再手工添加；只有重新 clone 上游时才必须执行本段。执行安装器时 CWD 必须是 `/opt/CAPEv2`。

> **实测备注（2026-11-30）**：第 4 节 `kvm-qemu.sh` 会先运行并把 `bridge-nf-call-* = 0` 写进 `/etc/sysctl.conf`；第 5 节 `cape2.sh` 的三条 `if ! grep -q` 发现键已存在，直接跳过本节改成 1 的行。**所以本机实测仍是 0/0/0，不是上面预期的 1**。当前 `route = none` 不影响分析；若要让 1 生效，需在第 4 节之后显式修正 `/etc/sysctl.conf` 并 `sysctl --system`，或在启用路由时按官方 `routing.rst` 的 Docker 修复方案处理。详见 `difference.md` §6。

> 如果以后要启用 CAPE 的 `internet`/`tor` 路由，再按 CAPE 文档处理 bridge-nf 与 Docker iptables。

> ✅ **检查点 B**：把 3.2 的 codename 输出、3.3 的 Tor grep、3.4 的 grep 输出一起发给我。

---

## 4. 安装 KVM / QEMU / libvirt

> ⚠️ 这一步会**卸载发行版 qemu/libvirt 并源码编译替换**，可能移除 `virt-manager`/`virt-install`。后面的 VM 创建全部用 `virsh` + `vncviewer`，不依赖它们。
>
> 本机有 3 个运行中的容器（host 网络、`restart=unless-stopped`、由 docker-compose 管理、不使用 KVM/libvirt）。本机可以接受一次重启，因此使用官方 `all` + 重启；libvirt 只保留 **modular** 模式（`virtqemud`），不再使用 monolithic `libvirtd`。

### 4.1 安装（官方 `all`）

```bash
cd /opt/CAPEv2
sudo bash installer/kvm-qemu.sh all <user> 2>&1 | tee /home/<user>/kvm-qemu.log
```

这个脚本会：

- 从源码编译 QEMU 9.2.2、SeaBIOS 1.16.3；
- 编译 libvirt 11.1.0；
- 打反 VM 检测字符串补丁；
- 给 GRUB 加 `intel_iommu=on`、启用 TCP BBR 和 sysrq。

> 日志开头可能出现 `language-pack-UTF-8` 找不到的报错；这是 Mint 包名差异，Stage 2 已经装好 `python3-pip`，不影响后续编译。

**安装日志里的“红字”哪些不用管**：

| 日志 | 含义 | 是否致命 |
|---|---|---|
| `[!] ONLY for UBUNTU 24.04`、`[!] NEVER ...` | 上游脚本的版本/使用警告 | 否 |
| `sed: 无法读取 /etc/needrestart/needrestart.conf` | Mint 没装 `needrestart` | 否 |
| `无法找到 ... language-pack-UTF-8` | Mint 包名差异 | 否，`python3-pip` 已装 |
| `无法应用某些操作，但 Aptitude::CmdLine::Fix-Broken (-f) 已启用` | purge 发行版 qemu 后 aptitude 自动修复依赖 | 否，继续 |
| `Created symlink ... sleep.target → /dev/null` | 屏蔽休眠/挂起/apt 自动升级 | 否，故意的 |
| `E: 因为软件包 libvirt-bin 没有已安装或候选的版本` / `E: 无法定位软件包 libvirt` | 清理旧发行版 libvirt 包名；源码版 11.1.0 已装好 | 否 |
| `[-] Compilling failed` / `Failed. Read the installation log` / `make: *** Error` / `meson.build: ERROR` | 真正的编译失败 | **是，停下来发日志** |

### 4.2 重启并固定 libvirt 为 modular

```bash
sudo reboot
```

重启后 Docker 会自动拉起 `restart=unless-stopped` 的容器；如果个别没起来，用 compose 目录里的 `docker compose up -d`，或直接 `docker start <容器名>`。vLLM 容器重新加载模型可能需要几分钟。

然后停用 monolithic，只保留 modular：

```bash
sudo systemctl disable --now libvirtd.service libvirtd.socket \
  libvirtd-ro.socket libvirtd-admin.socket 2>/dev/null || true

sudo systemctl enable --now virtqemud.socket virtqemud-ro.socket \
  virtqemud-admin.socket virtnetworkd.socket virtstoraged.socket \
  virtlogd.socket virtqemud.service

systemctl is-enabled libvirtd.service virtqemud.socket
ls -la /var/run/libvirt/
virsh -c qemu:///system list --all
```

**预期**：

- `libvirtd.service` 为 `disabled`，`libvirtd` inactive 是正常的（本部署不用它）。
- `virtqemud.socket` 为 `enabled` 且 active。
- `/var/run/libvirt/virtqemud-sock` 存在。
- `virsh list --all` 正常输出（可能为空）。

### 4.3 安装后检查（检查点 C）

```bash
qemu-system-x86_64 --version | head -1
virsh --version
lsmod | grep -E '^kvm'
ls -l /dev/kvm
for u in virtqemud.socket virtqemud.service virtnetworkd.socket \
         virtstoraged.socket virtlogd.socket libvirtd.service; do
  printf "%-24s %s/%s\n" "$u" "$(systemctl is-active $u 2>/dev/null)" "$(systemctl is-enabled $u 2>/dev/null)"
done
ls -l /var/run/libvirt/virtqemud-sock
virsh -c qemu:///system list --all
```

**预期**：

- `QEMU emulator version 9.2.2`
- `virsh` 11.1.0
- `virtqemud.*`、`virtnetworkd.socket`、`virtstoraged.socket`、`virtlogd.socket` 为 `active/enabled`
- `libvirtd.service` 为 `inactive/disabled`
- `virtqemud-sock` 存在，`virsh list --all` 正常输出（可能为空）

> ✅ **检查点 C**：把以上输出发我。如果 QEMU 编译失败、或 `virsh` 找不到 `virtqemud-sock`，**先停在这里**，把 `kvm-qemu.log` 最后 100 行发我，不要继续。

### 4.4 仅在编译失败时参考

正常部署不会用到这一节。如果源码编译 QEMU 失败且你不想排查，可以退回发行版 QEMU 后继续第 5 节。注意：`cape2.sh` **不会**编译 libvirt，它只安装匹配宿主 libvirt 的 `libvirt-python`，所以 libvirt 本体必须存在。

> 走到“发行版 libvirt”回退时，libvirt 是 jammy 的 8.0，只有 monolithic `libvirtd`；此时第 4.2 节的 modular 固定步骤不适用，CAPE 仍能工作，但不要混用两套模式。

- 如果失败发生在 QEMU 编译阶段（libvirt 还没被动过），直接装发行版 QEMU：

```bash
sudo dpkg -r qemu 2>/dev/null || true
sudo apt install -y -o Dpkg::Options::="--force-overwrite" qemu-system-x86 qemu-utils
```

- 如果失败发生在 libvirt 编译阶段，先单独重跑 libvirt 编译：

```bash
cd /opt/CAPEv2
sudo bash installer/kvm-qemu.sh libvirt 2>&1 | tee /home/<user>/kvm-libvirt.log
```

- 如果 libvirt 源码编译反复失败，可以退回发行版 libvirt（CAPE 的 `_version_check` 要求 libvirt >= 8.0，jammy 的 8.0 满足）：

```bash
sudo rm -f /etc/apt/preferences.d/cape
sudo apt-mark unhold libvirt libvirt0 libvirt-bin qemu qemu-system-x86 2>/dev/null || true
sudo dpkg -r qemu 2>/dev/null || true
sudo apt install -y -o Dpkg::Options::="--force-overwrite" \
  libvirt-daemon-system libvirt-clients libvirt-dev qemu-system-x86 qemu-utils
```

---

## 5. 安装 CAPE

确保当前目录是 `/opt/CAPEv2`（这样 `cape-config.sh` 才会被安装脚本读到）：

```bash
cd /opt/CAPEv2
sudo bash installer/cape2.sh base 192.168.1.1 2>&1 | tee /home/<user>/cape-install.log
```

说明：

- 第二个参数 `192.168.1.1` 是给安装脚本的 `IFACE_IP`（Tor / rooter / 结果回传都用这个地址）。不要按旧文档传用户名。
- 用 `base` 而不是 `all`：`base` 已包含 MongoDB、PostgreSQL、systemd 服务；`all` 还会装 Volatility3、mitmproxy、LibreNMS 等，首轮部署不需要。YARA 的 Python 绑定不再在 `base` 里单独编译：上游 #3524（`ed6d682e0`）起，`base`/`install_CAPE` 由 `uv sync` 按 `pyproject.toml` 安装 `yara-x`（见 §5.1、§5.3）。
- `base` 会尝试装 Suricata；Mint 的 `add-apt-repository` 来自 `mintsources`，会卡在 `launchpad.net/api/1.0` 的 10s 超时和 gpg HKPS 取 key 失败，导致 PPA 加不上。本机首轮只移除 PPA 源，保留 jammy 的 `suricata 6.0.4` 包；后续已按 §5.2 手工升级到 7.0.17 并修好 `cape.yaml`。不删除/禁用 CAPE 模块。已实测可拉到 `1:7.0.17-0ubuntu2`。
- 安装脚本最后会尝试启动 CAPE 服务。此时 `kvm.conf` 还指向不存在的 `cuckoo1`，`cape.service` 大概率会失败，**这是预期的**，下一步先停掉再配置。

> **YARA 版本分界（重要）**：本手册配套源码归档的 `master` 已包含上游 `ed6d682e0`（#3524）。从该提交起，安装器**不再有** `install_yara` / `install_yara_python`，也**不再有任何 `--no-binary`**；`cape2.sh yara` 和 `cape2.sh yara-x` 都改为 `install_yara_x`（Rust 编译 CLI + PyPI wheel）。新机器不要找旧补丁分支、不要再打 `--no-binary yara-python` 补丁。如果新机器用的是 `ed6d682e0` **之前**的旧源码，旧问题仍在（`cape2.sh yara` 会走 `install_yara --replace-yara-x`，会卸载 yara-x；yara-python 可能报 `--enable-cuckoo not recognized`）；此时也不要运行它，按 §5.3 的 Python wheel 方案即可。

安装完成后，删掉不可达的 Tor 源和不可用的 Suricata PPA，避免后续 `apt update` 报错（只删源，**不删 Suricata 包、不禁用 CAPE 模块**）：

```bash
sudo rm -f /etc/apt/sources.list.d/tor.list
sudo rm -f /etc/apt/sources.list.d/oisf-suricata-7_0-jammy.list
sudo rm -f /etc/apt/keyrings/121504ADE276E141AD704A75AC10378CF205C960.keyring
sudo apt-get update
```

> 如果你按 §5.2 手工加入了 Suricata 7.0 PPA 并想保留，**不要执行**上面删 `oisf-suricata-7_0-jammy.list` 和空 keyring 的两行；只删 `tor.list` 即可。空的 `121504...keyring` 删掉没有影响（它不是 `.list` 引用的 keyring）。

### 5.1 修复 `uv sync`：binGraph 镜像 + 锁文件镜像

`cape2.sh` 的 `uv sync` 会因 `binGraph` 的 GitHub 直链超时而整体中止，服务随后报 `No module named 'django'/'bson'/'setproctitle'`。不要删模块；改走镜像并**成对**重新生成 `pyproject.toml` + `uv.lock`。

> 新装（#3524 起）`install_CAPE` 不再预装 `yara-x`，`uv sync` 失败时 venv 可能只有 `libvirt-python`，不再有旧版的 `yara-x` 兜底；所以下面的镜像同步必须成功。

```bash
cd /opt/CAPEv2

# 备份（迁移时也建议保留这一对文件）
sudo -u cape cp -a pyproject.toml pyproject.toml.bak-$(date +%F)
sudo -u cape cp -a uv.lock uv.lock.bak-$(date +%F)

# 1) 把 binGraph 直链换成本机已验证可达的 gitproxy 镜像
sudo -u cape sed -i \
  's#https://github.com/CAPESandbox/binGraph/archive/refs/tags/4.0.tar.gz#https://api.gitproxy.dev/github.com/CAPESandbox/binGraph/archive/refs/tags/4.0.tar.gz#' \
  /opt/CAPEv2/pyproject.toml

grep -n "binGraph @" /opt/CAPEv2/pyproject.toml
# 如果 gitproxy 仍失败，可替换为下面任一已验证可达的地址：
#   https://ghproxy.net/https://github.com/CAPESandbox/binGraph/archive/refs/tags/4.0.tar.gz
#   https://codeload.github.com/CAPESandbox/binGraph/tar.gz/refs/tags/4.0

# 2) 用清华 PyPI 源重新生成锁文件（必须与上一步的 pyproject 成对）
sudo -u cape env UV_DEFAULT_INDEX=https://pypi.tuna.tsinghua.edu.cn/simple \
  UV_HTTP_TIMEOUT=300 \
  /usr/local/bin/uv --directory /opt/CAPEv2 lock --python 3.14

# 3) 按锁文件完整同步；--locked 校验 pyproject/uv.lock 一致，
#    --inexact 保留已装的 libvirt-python（以及旧环境可能已有的 yara-x）
sudo -u cape env UV_DEFAULT_INDEX=https://pypi.tuna.tsinghua.edu.cn/simple \
  UV_HTTP_TIMEOUT=300 \
  /usr/local/bin/uv --directory /opt/CAPEv2 sync \
  --locked --no-install-project --inexact --python 3.14
```

验证锁文件与依赖（不删任何模块）：

```bash
# 锁文件自检：应通过并显示 291 packages
/usr/local/bin/uv --directory /opt/CAPEv2 lock --check --python 3.14

# 锁文件里不应再有上游 URL；binGraph 应是 gitproxy
grep -Ec 'pypi\.org|files\.pythonhosted\.org' /opt/CAPEv2/uv.lock   # 期望 0
grep -c 'pypi.tuna.tsinghua.edu.cn' /opt/CAPEv2/uv.lock             # 期望 > 0
grep -n 'api.gitproxy.dev' /opt/CAPEv2/uv.lock | head

sudo -u cape /usr/local/bin/uv --directory /opt/CAPEv2 run --no-sync \
  python -c 'import django, pymongo, setproctitle, urllib3, binGraph; print("deps ok")'
```

**为什么必须成对**：

- `pyproject.toml` 里的直接 URL 依赖（binGraph）会写进锁文件。只换 `uv.lock`、或只改 `pyproject.toml`，都会让 `uv lock --check` / `uv sync --locked` 失败，或重新访问不可达地址。注意 `uv lock --check` 只校验锁文件与 `pyproject.toml` 一致，不校验 URL 是否可达；所以还要看下面的 grep。
- 上游原始 `uv.lock` 不能直接用于本网络：实测包含 307 处 `pypi.org`、1940 处 `files.pythonhosted.org` 以及 GitHub 直链 binGraph；本机镜像版是 0 处上游 URL、全部 registry 指向清华源、binGraph 指向 gitproxy。
- 本归档源码 `master`（`db4071979`）已包含这对镜像文件（来自 `e02bcaffd`），新机器整体复制 `/home/<user>/cape_deployment/CAPEv2` 或 clone 下游仓库即可直接用；如果上游以后更新依赖，按本节 1–3 步重新生成，**不要手改锁文件里的 URL**。

然后停服务，并重启 libvirt，让第 4 节编译的 daemon/库干净地加载：

```bash
sudo systemctl stop cape cape-processor cape-web cape-rooter 2>/dev/null || true
sudo systemctl daemon-reload
sudo systemctl restart virtqemud
virsh -c qemu:///system list --all
```

检查安装结果：

```bash
cd /opt/CAPEv2
sudo -u cape env UV_PYTHON_INSTALL_DIR=/usr/local/share/uv/python \
  /usr/local/bin/uv --directory /opt/CAPEv2 run --no-sync python --version

sudo -u cape env UV_PYTHON_INSTALL_DIR=/usr/local/share/uv/python \
  /usr/local/bin/uv --directory /opt/CAPEv2 run --no-sync python -c \
  'import libvirt; print("libvirt", libvirt.getVersion())'

systemctl is-active mongodb postgresql
df -h /
```

**预期**：

- Python `3.14.x`
- `libvirt` 11001000（即 11.1.0 的版本编码；如果走了发行版回退则是 8000000 左右）
- `mongodb`、`postgresql` 为 `active`
- 根分区仍有充足空间

常见非致命错误：

- **YARA / yara-x**：新上游的 `base` 不再单独安装系统 YARA，也没有 `install_yara`；Python 绑定由 §5.1 的 `uv sync` 从锁文件安装。只有显式运行 `cape2.sh yara`/`yara-x` 才会走 Rust + GitHub 编译，受限网络可能失败；这**不影响**核心行为分析，按 §5.3 用 `uv pip install yara-x` 补 Python 包即可。旧版（`ed6d682e0` 之前）的 yara-python 构建失败与 `--no-binary` 补丁属于历史问题，新机器不要再用。
- **Tor 安装失败**：已打补丁，若仍失败，不影响 `route = none` 的分析。
- **Suricata**：首轮若没加 PPA，会保留 jammy 的 `suricata 6.0.4`；本机后来已按 §5.2 手工升级到 7.0.17 并把 `cape.yaml` 的 `rule-files` 改成列表（53,600 条规则）。服务启动失败不影响行为日志，CAPE 的 `[suricata]` 模块保持默认，不删除/禁用。需要 7.0 时按 §5.2 手工加入 PPA。

### 5.2 可选：手工加入 Suricata 7.0 PPA（Mint）

Mint 21.3 的 `/usr/bin/add-apt-repository` 来自 `mintsources` 包，不是 Ubuntu 的 `software-properties`。它有两个独立的失败点：

1. **元数据取不到**：`mintsources.py` 用 `requests.get("https://launchpad.net/api/1.0/~oisf/+archive/suricata-7.0", timeout=10)` 取 PPA 信息；`launchpad.net` 在当前网络下经常 >10s，报 `Failed to download the PPA ... Read timed out (read timeout=10)`。可达的是 `api.launchpad.net/1.0`（实测 3.1s），但 Mint 不用它。
2. **密钥导不进**：`add_remote_key()` 用 `gpg --keyserver hkps://keyserver.ubuntu.com:443 --recv-keys <fingerprint>`；本机 GnuPG 报 `从公钥服务器接收失败：服务器故障`，而 `curl https://keyserver.ubuntu.com/pks/lookup?...` 是通的。

PPA 的包仓库 `ppa.launchpadcontent.net` 本身可达。绕过 `add-apt-repository`，直接用 key 和源文件：

```bash
# 1) 取 OISF PPA 公钥（指纹 1215 04AD E276 E141 AD70 4A75 AC10 378C F205 C960）
sudo install -d -m0755 /etc/apt/keyrings
curl -fsSL 'https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x121504ADE276E141AD704A75AC10378CF205C960' \
  | sudo gpg --dearmor --yes -o /etc/apt/keyrings/oisf-suricata-7_0-jammy.gpg
sudo chmod 0644 /etc/apt/keyrings/oisf-suricata-7_0-jammy.gpg

# 2) 确认源文件引用了这个 keyring
cat /etc/apt/sources.list.d/oisf-suricata-7_0-jammy.list
# deb [signed-by=/etc/apt/keyrings/oisf-suricata-7_0-jammy.gpg] https://ppa.launchpadcontent.net/oisf/suricata-7.0/ubuntu jammy main

# 3) 更新并确认候选版本
sudo apt update
apt-cache policy suricata     # 期望候选：1:7.0.17-0ubuntu2

# 4) 可选：安装 7.0（会替换 6.0.4）
sudo apt install -y suricata
```

如果 `.list` 不存在：

```bash
echo 'deb [signed-by=/etc/apt/keyrings/oisf-suricata-7_0-jammy.gpg] https://ppa.launchpadcontent.net/oisf/suricata-7.0/ubuntu jammy main' \
  | sudo tee /etc/apt/sources.list.d/oisf-suricata-7_0-jammy.list
```

**升级 6.0.4 → 7.0 时遇到 `/etc/suricata/suricata.yaml` 的 conffile 提示**：选 **Y/I**（安装维护者提供的 7.0 版本）。本机旧 yaml 相对 6.0.4 原版只多了 CAPE 追加的 3 行：

```yaml
include:
  - cape.yaml
```

CAPE 的实际配置在 `/etc/suricata/cape.yaml`，不会被动。装完 7.0 的 yaml 后把 include 补回去并验证：

```bash
printf '\ninclude:\n  - cape.yaml\n' | sudo tee -a /etc/suricata/suricata.yaml
sudo suricata -T -c /etc/suricata/suricata.yaml -v
sudo systemctl restart suricata
```

如果 `suricata -T` 报找不到 `suricata.rules`，先 `sudo suricata-update` 或 `sudo touch /etc/suricata/rules/suricata.rules` 再测。

如果报的是 `No signatures supplied`（0 条规则），不是规则文件缺失，而是 CAPE 的 `/etc/suricata/cape.yaml` 里 `rule-files: suricata.rules` 是**标量**；Suricata 7 要求 YAML 列表。改成：

```yaml
# /etc/suricata/cape.yaml
rule-files:
  - suricata.rules
```

```bash
sudo cp /etc/suricata/cape.yaml /etc/suricata/cape.yaml.bak-$(date +%F)
sudo sed -i 's/^rule-files: suricata.rules$/rule-files:\n  - suricata.rules/' /etc/suricata/cape.yaml
sudo suricata -T -c /etc/suricata/suricata.yaml -v   # 期望 53600 rules successfully loaded
sudo systemctl restart suricata
```

实测 53,600 条规则全部加载、0 条失败（配置测试约 12s）。

**2026-11-30 实测结果（已归档）**：

```text
Info: detect: 1 rule files processed. 53600 rules successfully loaded, 0 rules failed, 0
Info: threshold-config: Threshold config parsed: 0 rule(s) found
Info: detect: 53605 signatures processed. 1262 are IP-only rules, 4545 are inspecting packet payload, 47564 inspect application layer, 109 are decoder event only
Notice: suricata: Configuration provided was successfully loaded. Exiting.
```

- `systemctl is-active suricata` → `active`
- `/var/log/suricata/suricata.log` 里 09:17:47/48 的记录同样是 `53600 rules successfully loaded` / `53605 signatures processed`；09:14:19 的旧记录是 `0 signatures processed`，是修复前的对照。
- 修改前的配置备份：`/etc/suricata/cape.yaml.bak-2026-11-30`。

说明：

- 不想装 7.0 时，只做取 key + `apt update` 即可让 PPA 可用；保留 6.0.4 作为已安装版本。
- CAPE 的 `[suricata]` 模块在 `conf/processing.conf` 中默认 `enabled = no`，装不装 7.0 都不影响行为日志。
- 如果 `apt update` 还报 `dl.cloudsmith.io` / `task-task.list`，那是 Mint 自带源，和 PPA 无关。
- 想让 `add-apt-repository` 本身可用，需要改 `mintsources.py` 的 API 地址和 GnuPG 取 key 方式；不建议改系统脚本，手工取 key 更稳。
- 更完整的诊断见 `difference.md` D3。

### 5.3 YARA：上游 #3524 起使用 `yara-x`

**先确认源码版本**：

| 源码版本 | 安装器行为 | 新机器怎么做 |
|---|---|---|
| `ed6d682e0`（#3524）及之后，含本归档 `master` `db4071979` | `pyproject.toml` 依赖 `yara-x>=1.0.0`；`base`/`install_CAPE` 由 `uv sync` 安装 wheel；`installer/cape2.sh` 已删除 `install_yara`/`install_yara_python`，`yara` 与 `yara-x` 子命令统一走 `install_yara_x`；**没有任何 `--no-binary`** | 正常按 §5.1 `uv sync` 即可；不要打旧补丁。需要系统 CLI 时再单独跑 `cape2.sh yara` |
| `ed6d682e0` 之前（例如本机运行环境 `/opt/CAPEv2` 的 `76ea2a63c`） | `cape2.sh yara` = `install_yara --replace-yara-x`，会用 `--no-binary :all:` 构建 yara-python，并**卸载 yara-x**；setuptools 84 下可能报 `option --enable-cuckoo not recognized` | **不要运行 `cape2.sh yara`，不要使用旧 `--no-binary` 补丁分支**；直接用下面的 Python wheel 方案 |

**Python 绑定（CAPE 行为分析真正需要的部分）**：

`ed6d682e0` 起 `uv sync` 会从锁文件安装 `yara-x==1.25.0`（清华源 wheel）。如果同步被中断，单独补装：

```bash
sudo -u cape env UV_DEFAULT_INDEX=https://pypi.tuna.tsinghua.edu.cn/simple \
  UV_HTTP_TIMEOUT=300 \
  /usr/local/bin/uv pip install \
  --python /opt/CAPEv2/.venv/bin/python yara-x
```

验证：

```bash
sudo -u cape env UV_PYTHON_INSTALL_DIR=/usr/local/share/uv/python \
  /usr/local/bin/uv --directory /opt/CAPEv2 run --no-sync python -c \
  'import importlib.metadata as m; import yara_x; print("yara-x", m.version("yara-x"))'
```

预期输出 `yara-x 1.25.0`。CAPE 的 `lib/cuckoo/common/objects.py` 与 `web/apiv2/views.py` 优先 `yara_x`，只有导入失败才回退 legacy `yara`；所以 `import yara_x` 成功即可，不要求 venv 里还有 `yara-python`。

> 上游 `requirements.txt` / `uv.lock` 仍保留 `yara-python==4.5.4` 作为 legacy 回退（供 try/except 使用），但新装的直接依赖是 `yara-x>=1.0.0`；不要为了它去跑旧构建。

**系统 CLI（可选，`cape2.sh yara`）**：

新版 `cape2.sh yara` / `cape2.sh yara-x` 都调用 `install_yara_x`：

1. 没有 cargo 时执行 `curl https://sh.rustup.rs -sSf | sh -s -- -y`；
2. `git clone https://github.com/VirusTotal/yara-x` 到 `/tmp/yara-x`；
3. `cargo install --path cli`（从 crates.io 拉依赖并编译）；
4. 再执行 `uv pip install ... yara-x`。

这条路径依赖 `sh.rustup.rs`、GitHub、crates.io 三者都可达；在受限网络下任一步都可能失败。**它只影响 yara-x 的命令行工具（`cargo install --path cli` 安装的 CLI），不影响 CAPE 的行为分析**（CAPE 用 Python 的 `yara_x`）。失败时不要反复重试，直接跳过；确有 CLI 需求再换网络或手工编译。

> 旧版 `cape2.sh yara` 的 `--replace-yara-x` 会卸载 `yara-x`，让 `objects.py` 回退到 yara-python；新上游已删除该路径。迁移时如果看到旧文档/旧分支提到 `--no-binary yara-python`、`install_yara_python`、`--replace-yara-x`，一律视为**历史版本说明**，不要在新机器执行。

### 5.4 社区签名（建议补装）

`base` 不会自动拉社区签名；GitHub 直连很慢。用 `gh-proxy.com` 镜像跑 `community.py`：

```bash
sudo -Hu cape env UV_PYTHON_INSTALL_DIR=/usr/local/share/uv/python \
  /usr/local/bin/uv --directory /opt/CAPEv2 run --no-sync \
  python utils/community.py -waf \
  --url 'https://gh-proxy.com/https://github.com/kevoreilly/community/archive/master.tar.gz'
```

- `-waf` = `--rewrite --all --force`；会下载并合并社区签名到 `modules/signatures`、`data/yara` 等。
- 没有加 `-cr`，避免额外拉 capa rules/flare signatures；需要时再单独加。
- 实测结果：`modules/signatures` 从 12 个文件增加到 611 个，`data/yara` 从 122 个增加到 664 个。

验证：

```bash
find /opt/CAPEv2/modules/signatures -type f | wc -l   # 期望 611 左右
find /opt/CAPEv2/data/yara -type f | wc -l            # 期望 664 左右
```

脚本会输出 11 个因 CAPEv2 自带同名路径而跳过的文件（`modules/*/__init__.py`、`data/7zz`、`data/yara/CAPE/DarkCloud.yar` 等），这是**设计行为，不是失败**。一般保留 core 版本；只有确认要用 community 版本替换时才加 `--shadow-core`，或把路径写进 `utils/community_blocklist.py`。

> ✅ **检查点 D**：把 `cape-install.log` 最后 80 行、上面 Python/libvirt 版本、`systemctl is-active` 输出、以及 §5.3 的 `yara-x` 版本发我。

---

## 6. 创建隔离网络 `virbr1`

CAPE 默认使用 `virbr1` + `192.168.1.1/24`。创建 libvirt 网络 `hostonly`（隔离、无 NAT、无 DHCP）。

先固定用 system URI，避免非 root shell 默认连到 `qemu:///session`：

```bash
export LIBVIRT_DEFAULT_URI=qemu:///system
virsh uri
```

预期：`qemu:///system`。

网络 XML 已预置在 `/home/<user>/cape_deployment/libvirt/hostonly.xml`（内容如下，供核对；不要再往 `/tmp` 写）：

```xml
<network>
  <name>hostonly</name>
  <forward mode='none'/>
  <bridge name='virbr1' stp='on' delay='0'/>
  <ip address='192.168.1.1' netmask='255.255.255.0'/>
</network>
```

直接定义这个持久文件：

```bash
sudo virsh net-define /home/<user>/cape_deployment/libvirt/hostonly.xml
sudo virsh net-start hostonly
sudo virsh net-autostart hostonly
virsh net-info hostonly
virsh net-list --all
ip -br a show virbr1
```

> 当前机器上 `hostonly` 已经定义过；如果 `net-define` 提示 already exists，跳过它，直接看 `virsh net-info hostonly` 即可，不要 destroy。

**预期**：

- `hostonly` 为 `active`，`Autostart` 为 `yes`。
- `virbr1` 地址为 `192.168.1.1/24`。
- `ip -br a` 里 `virbr1` 可能显示 `DOWN`/`NO-CARRIER`：还没有 guest 挂上来时这是正常的；IP、dnsmasq 和 `bind 192.168.1.1:2042` 都可用，VM 启动接上 tap 后会自动 UP。
- `virsh net-info hostonly` 能看到 `Active: yes`、`Persistent: yes`、`Autostart: yes`、`Bridge: virbr1`。

如果提示网络已存在，先清理再重建：

```bash
sudo virsh net-destroy hostonly 2>/dev/null || true
sudo virsh net-undefine hostonly 2>/dev/null || true
```

确认 IP 转发已开启（CAPE 安装脚本会写进 sysctl）：

```bash
sysctl net.ipv4.ip_forward
```

**预期**：`net.ipv4.ip_forward = 1`。

**必须放行 resultserver 2042。** libvirt 的隔离网络默认只允许 guest→host 的 DHCP/DNS，其他 TCP 到宿主机的端口会被挡；analyzer 连不上 `192.168.1.1:2042` 就会一直 running，CAPE 最后硬超时。

本机 **UFW 已启用**（`INPUT` 默认 DROP），所以优先用 ufw（规则会自动持久化）：

```bash
sudo ufw allow in on virbr1 to 192.168.1.1 port 2042 proto tcp
sudo ufw status verbose | grep 2042
```

如果 UFW 没有启用，才用临时 iptables（重启会丢）：

```bash
sudo iptables -I INPUT 1 -i virbr1 -p tcp --dport 2042 -j ACCEPT
sudo iptables -S INPUT | head -20
```

只放行 2042，不要放行 22 等管理端口。

> UFW 规则会自动持久化，不需要 `iptables-persistent`；只有走上面的临时 `iptables -I` 时，才需要：
> ```bash
> sudo DEBIAN_FRONTEND=noninteractive apt install -y iptables-persistent
> sudo netfilter-persistent save
> ```

验证（主机上）：

```bash
ss -ltnp | grep 2042
```

预期 `192.168.1.1:2042` 在监听；guest 侧应能连上。若启用了 `ufw`，则改用：

```bash
sudo ufw allow in on virbr1 to 192.168.1.1 port 2042 proto tcp
```

> ✅ **检查点 E**：把 `virsh net-list --all`、`ip -br a show virbr1`、`iptables -S INPUT | head` 发我。

---

## 7. 创建 Windows 10 分析 VM

```bash
# 所有 virsh 命令统一用 system URI
export LIBVIRT_DEFAULT_URI=qemu:///system
virsh uri
```

### 7.1 准备 Windows ISO

从微软官方渠道获取 **Windows 10 22H2 English x64** ISO。本机使用英文版，放到：

```text
/var/lib/libvirt/images/Win10_22H2_English_x64v1.iso
```

检查：

```bash
ls -lh /var/lib/libvirt/images/Win10_22H2_English_x64v1.iso
sha256sum /var/lib/libvirt/images/Win10_22H2_English_x64v1.iso
```

> 英文版是首选，减少系统语言/区域对样本行为的影响。
> 本部署采用“做法 B”：不建 symlink，后面 7.3 的 XML 直接写实际 ISO 文件名。
> 不建议首轮用 Windows 11：需要 TPM + 联网 OOBE，离线配置更麻烦。

### 7.2 准备“工具光盘”

VM 从始至终不接外网，所以 Python、7-Zip、agent 都通过一个只读 ISO 送进去。

**源文件统一放项目目录** `~/cape_deployment/cape-tools/`。构建产物统一叫 **`cape-tools-v4.iso`**，放在项目目录；再复制到 `/var/lib/libvirt/images/cape-tools.iso` 作为 VM XML 使用的稳定路径。这样既保留可复现的版本化构建产物，又满足 libvirt/AppArmor 对 VM 介质路径的白名单要求。

> 当前 v4 已包含：`agent.pyw`、Pillow wheel、Python 3.14.3 安装包、7-Zip 25.00、spice-guest-tools，以及一键配置脚本 `cape_setup.ps1` / `run_cape_setup.cmd`、`README.txt`、`deploy_cape.md`。以后增删文件时请递增版本号（v5/v6…），不要覆盖 v4。

在宿主机上下载：

- Python 3.14.x Windows 64-bit 安装包
- 7-Zip Windows x64 安装包

```bash
mkdir -p /home/<user>/cape_deployment/cape-tools
cd /home/<user>/cape_deployment/cape-tools
cp /opt/CAPEv2/agent/agent.py ./agent.pyw

# 下载 Python 3.14 amd64 和 7-Zip x64（版本可按需调整）
curl -fL -o python-3.14.3-amd64.exe \
  https://www.python.org/ftp/python/3.14.3/python-3.14.3-amd64.exe
curl -fL -o 7z2500-x64.exe \
  https://www.7-zip.org/a/7z2500-x64.exe

# QXL/SPICE 驱动（解决 Windows 图形界面卡顿）
curl -fL -o spice-guest-tools-latest.exe \
  https://www.spice-space.org/download/windows/spice-guest-tools/spice-guest-tools-latest.exe

# 可选但推荐：下载 Pillow 的 cp314 Windows wheel，用于分析时的截图
python3 -m pip download --only-binary=:all: \
  --platform win_amd64 --python-version 3.14 --implementation cp --abi cp314 \
  "Pillow" -d /home/<user>/cape_deployment/cape-tools

ls -lh

# 生成版本化构建产物
genisoimage -o /home/<user>/cape_deployment/cape-tools-v4.iso \
  -J -R /home/<user>/cape_deployment/cape-tools
ls -lh /home/<user>/cape_deployment/cape-tools-v4.iso

# 复制到 VM XML 使用的稳定路径
sudo cp /home/<user>/cape_deployment/cape-tools-v4.iso \
        /var/lib/libvirt/images/cape-tools.iso
ls -lh /var/lib/libvirt/images/cape-tools.iso
```

**预期大小**：`agent.pyw` ~47K、Pillow wheel ~7M、Python 安装包 ~29M、7-Zip ~1.6M、spice-guest-tools ~9.7M；`cape-tools-v4.iso` 和 `/var/lib/libvirt/images/cape-tools.iso` 都应约 **48M**。如果只有 7M 左右，说明 Python/7-Zip/SPICE 没打进去。

> 如果 v4 已生成但缺文件：补文件后生成新版本（例如 `cape-tools-v5.iso`），再 `sudo cp` 到 `/var/lib/libvirt/images/cape-tools.iso`；不要覆盖 v4。VM 正在运行时才需要 `change-media` eject/insert，关机时直接复制即可。

### 7.3 创建磁盘和 VM 定义

VM XML 已预置在 `/home/<user>/cape_deployment/libvirt/win10.xml`（内容如下，供核对；不要再往 `/tmp` 写）：

```xml
<domain type='kvm' xmlns:qemu='http://libvirt.org/schemas/domain/qemu/1.0'>
  <name>win10</name>
  <memory unit='MiB'>4096</memory>
  <vcpu placement='static'>4</vcpu>
  <os>
    <type arch='x86_64' machine='q35'>hvm</type>
    <boot dev='cdrom'/>
    <boot dev='hd'/>
  </os>
  <features>
    <acpi/>
    <apic/>
  </features>
  <cpu mode='host-passthrough' check='none'>
    <feature policy='disable' name='hypervisor'/>
  </cpu>
  <clock offset='localtime'/>
  <on_poweroff>destroy</on_poweroff>
  <on_reboot>restart</on_reboot>
  <on_crash>destroy</on_crash>
  <devices>
    <disk type='file' device='disk'>
      <driver name='qemu' type='qcow2' cache='none' io='native'/>
      <source file='/var/lib/libvirt/images/win10.qcow2'/>
      <target dev='sda' bus='sata'/>
    </disk>
    <disk type='file' device='cdrom'>
      <driver name='qemu' type='raw'/>
      <source file='/var/lib/libvirt/images/Win10_22H2_English_x64v1.iso'/>
      <target dev='sdb' bus='sata'/>
      <readonly/>
    </disk>
    <disk type='file' device='cdrom'>
      <driver name='qemu' type='raw'/>
      <source file='/var/lib/libvirt/images/cape-tools.iso'/>
      <target dev='sdc' bus='sata'/>
      <readonly/>
    </disk>
    <interface type='network'>
      <source network='hostonly'/>
      <model type='e1000'/>
    </interface>
    <graphics type='vnc' port='-1' autoport='yes' listen='127.0.0.1'/>
    <video>
      <model type='qxl' ram='65536' vram='65536' vgamem='16384' heads='1' primary='yes'/>
    </video>
    <input type='tablet' bus='usb'/>
    <input type='mouse' bus='ps2'/>
    <input type='keyboard' bus='ps2'/>
    <controller type='usb' index='0' model='qemu-xhci'/>
  </devices>
</domain>
```

创建磁盘并直接定义这个持久文件：

```bash
sudo qemu-img create -f qcow2 /var/lib/libvirt/images/win10.qcow2 80G

# 源码 libvirt 以 root 跑 QEMU；libvirt-qemu 用户可能不存在，存在才 chown
if id libvirt-qemu >/dev/null 2>&1; then
  sudo chown libvirt-qemu:kvm /var/lib/libvirt/images/win10.qcow2
fi
sudo chmod 660 /var/lib/libvirt/images/win10.qcow2

sudo virsh define /home/<user>/cape_deployment/libvirt/win10.xml
sudo virsh start win10
virsh vncdisplay win10
```

> 如果 `chown` 报 `invalid user "libvirt-qemu"`，可以忽略：QEMU 进程以 root 运行，磁盘 root 所有也能读写，VM 能正常启动。

连接控制台。VNC 只监听主机 `127.0.0.1`。

**方式 A（本机推荐：RustDesk/远程桌面到主机 GUI）**

已经用 RustDesk/TeamViewer 连到主机桌面时，直接在主机桌面的终端里执行，**不需要 SSH 隧道**：

```bash
export LIBVIRT_DEFAULT_URI=qemu:///system
virsh start win10
virsh vncdisplay win10
vncviewer 127.0.0.1:5900
```

**方式 B（VS Code 内置端口转发）**：

1. 在 VS Code 的 Remote SSH 窗口里打开 **Ports / 端口** 面板。
2. 选择 **Forward a Port / 转发端口**，填 `5900`。
3. 在笔记本上装 TigerVNC/RealVNC Viewer，连接 `localhost:5900`。

**方式 C（笔记本本地终端做 SSH 隧道）**：

```bash
# 在笔记本自己的终端里执行，不要在 VS Code 的远程终端里执行：
ssh -L 5900:127.0.0.1:5900 -p <SSH_PORT> <user>@<HOST_IP>

# 保持这个终端不关，然后在笔记本上：
vncviewer localhost:5900
```

**方式 D（不装 VNC 客户端，浏览器 noVNC）**：

```bash
sudo apt install -y novnc websockify
websockify --web=/usr/share/novnc 6080 localhost:5900
```

然后在 VS Code 的 Ports 面板转发 `6080`，在笔记本浏览器打开 `http://localhost:6080/vnc.html`。

如果 `virsh vncdisplay win10` 显示 `127.0.0.1:0`，端口就是 5900；显示 `:1` 就是 5901，以此类推。

> 如果 VNC 黑屏，先把 XML 里的 `qxl` 改成 `vga`（`<model type='vga' vram='16384' heads='1'/>`），`virsh define` 后重开。

### 7.3.1 从当前中断状态恢复（本机）

本机若处于“VM 已定义、磁盘已创建、还没装 Windows 或 VM 已停止”的中断状态：`cape-tools.iso` 必须是 **48M 的 v4**。**不要重复 `qemu-img create` 或 `virsh define`**，直接恢复：

```bash
export LIBVIRT_DEFAULT_URI=qemu:///system

# 1) VM 已关机，直接复制 v4 到 VM 使用的稳定路径
sudo cp /home/<user>/cape_deployment/cape-tools-v4.iso \
        /var/lib/libvirt/images/cape-tools.iso
ls -lh /var/lib/libvirt/images/cape-tools.iso   # 应约 48M

# 2) 启动并确认
virsh domstate win10
virsh start win10
virsh domstate win10
virsh vncdisplay win10
```

然后用方式 A 在主机桌面打开 `vncviewer 127.0.0.1:5900`，继续 7.4。

> 如果 Windows 已经安装完成且 VM 正在运行，**跳过本节**；只需确认 `/var/lib/libvirt/images/cape-tools.iso` 是 48M v4。若正在运行但工具盘还是旧的，按 7.2 末尾的 `change-media` 方法替换。

### 7.4 安装 Windows 10

在 VNC 里：

1. 正常安装 Windows 10：选 **Custom: Install Windows only (advanced)**，选 80 GB 磁盘；不要选 Upgrade。
2. 到 OOBE 时选择“我没有 Internet 连接”/“继续执行受限设置”，创建本地管理员账号（例如 `cape`）。
3. 进入桌面后，打开“此电脑”，找到工具光盘（通常是 D: 或 E:）。
4. **先安装 `spice-guest-tools-latest.exe`（QXL 驱动）**，装完重启。这是解决 VNC 卡顿的关键。
5. 重启后确认设备管理器 → 显示适配器里不再是 “Microsoft Basic Display Adapter”，而是 QXL/Red Hat QXL controller。
6. 安装 Python 3.14：
   - 勾选 **Add python.exe to PATH**；
   - 选择 **Install for all users**（路径通常是 `C:\Program Files\Python314`）。
   - 安装完成后打开新的 PowerShell，执行 `python --version` 确认。
7. 安装 7-Zip，保持默认路径 `C:\Program Files\7-Zip`（CAPE 的 archive 包依赖 `7z.exe`）。
8. 可选：安装 Pillow（分析时截图用）：

```powershell
python -m pip install (Get-ChildItem "<光盘盘符>:\Pillow-*.whl").FullName
```

9. 把工具光盘里的 `agent.pyw` 复制到 `C:\agent\agent.pyw`：

```powershell
mkdir C:\agent
Copy-Item "<光盘盘符>:\agent.pyw" C:\agent\agent.pyw
```

### 7.4.1 QEMU 图形界面为什么卡

QXL 是半虚拟化显卡，Windows 必须装驱动（spice-guest-tools）才能用好；没驱动时 Windows 退回 Microsoft Basic Display Adapter，QEMU 再用 VNC 传整屏原始画面，外面还套了一层 RustDesk，所以双重编码、非常卡。装完 spice-guest-tools 后 QXL 驱动生效，会明显改善。

额外优化：

- 分辨率降到 1024×768 或 1280×800；不要开 4K。
- Windows 设置 → 系统 → 高级系统设置 → 性能 → 调整为最佳性能（关闭动画/透明）。
- TigerVNC 连接参数可试：
  ```bash
  vncviewer -PreferredEncoding=Tight -QualityLevel=7 127.0.0.1:5900
  ```
- 如果 RustDesk 本身也卡，先看主机桌面是否流畅；若主机桌面就卡，是 RustDesk 网络问题，不是 QEMU。
- 需要更流畅的本地控制台，可给 VM 增加 SPICE 图形设备并用 `remote-viewer`，或装好静态 IP 后临时用 RDP；CAPE 的分析/快照仍走 VNC。

如果 VNC 卡到难以点击，可以直接在 Windows 里用**管理员 PowerShell** 静默安装（盘符按实际改）：

```powershell
Start-Process "E:\spice-guest-tools-latest.exe" -ArgumentList "/S" -Wait
Restart-Computer
```

重启后再装 Python/7-Zip：

```powershell
Start-Process "E:\python-3.14.3-amd64.exe" -ArgumentList "/quiet InstallAllUsers=1 PrependPath=1" -Wait
Start-Process "E:\7z2500-x64.exe" -ArgumentList "/S" -Wait
```

### 7.4.2 一键配置（推荐，替代 7.5–7.7 的手工命令）

v4 工具盘里带 `run_cape_setup.cmd` / `cape_setup.ps1`，在 Windows 里双击即可自动完成：防火墙关闭、UAC 关闭、Windows Update 关闭、Teredo 关闭、Defender 偏好、静态 IP、Python/7-Zip/Pillow 安装、agent 复制、计划任务创建。`deploy_cape.md` 也在盘里。

先把 VM 的 `sdc` 换成 v4（主机终端执行）：

```bash
export LIBVIRT_DEFAULT_URI=qemu:///system
sudo virsh change-media win10 sdc --eject --live --config --force
sudo cp /home/<user>/cape_deployment/cape-tools-v4.iso \
        /var/lib/libvirt/images/cape-tools.iso
sudo virsh change-media win10 sdc /var/lib/libvirt/images/cape-tools.iso \
  --insert --live --config
virsh domblklist win10
```

然后在 Windows 里：

1. 打开工具光盘（D:/E:）。
2. 双击 **`run_cape_setup.cmd`**，UAC 选“是”。
3. 脚本会打印每一步，最后问你是否重启；选 `y`。
4. 日志在 `C:\cape_setup.log`。

前置条件：Defender 的“篡改防护”要先手动关闭；否则脚本会警告 `Set-MpPreference` 失败，关掉后重跑即可。脚本是幂等的，已经做过的步骤可以重复执行。

重启后主机验证：

```bash
ping -c 2 192.168.1.101
curl -s http://192.168.1.101:8000/ | head -c 300; echo
```

如果脚本某步失败，再按 7.5–7.7 的手工命令处理；正常情况不需要逐条敲。

### 7.5 配置静态 IP（无 DHCP）

先确认网卡名：

```powershell
Get-NetAdapter
```

常见是 `Ethernet` 或 `Ethernet0`。设置静态 IP：

```powershell
# 把 "Ethernet" 换成实际网卡名
netsh interface ipv4 set address name="Ethernet" static 192.168.1.101 255.255.255.0 192.168.1.1
netsh interface ipv4 set dns name="Ethernet" static 192.168.1.1
ipconfig /all
```

如果 `netsh` 报“找不到接口”，先用 `Get-NetAdapter` 确认名称；也可以完全用图形界面设置。

> 配好后在主机上 `ping 192.168.1.101` 可能还不通：先用 `ip neigh show dev virbr1` 看是否有 MAC。如果 ARP 能解析（例如 `52:54:00:...`）但 ICMP 不通，通常是 Windows 防火墙，等 7.6 关闭后再测。

图形界面等价操作：设置 → 网络和 Internet → 以太网 → 更改适配器选项 → 以太网 → 属性 → IPv4：
- IP：`192.168.1.101`
- 掩码：`255.255.255.0`
- 网关：`192.168.1.1`
- DNS：`192.168.1.1`

### 7.6 关闭 Windows 的干扰项

在 **管理员 PowerShell** 中执行。

防火墙：

```powershell
netsh advfirewall set allprofiles state off
```

UAC（需要重启生效）：

```powershell
reg add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System" /v EnableLUA /t REG_DWORD /d 0 /f
```

Windows Update：

```powershell
sc.exe config wuauserv start= disabled
sc.exe stop wuauserv
sc.exe config UsoSvc start= disabled
sc.exe stop UsoSvc
```

Teredo：

```powershell
netsh interface teredo set state disabled
```

Defender：先手动打开 **Windows 安全中心 → 病毒和威胁防护 → 管理设置 → 关闭“篡改防护”**，然后：

```powershell
Set-MpPreference -DisableRealtimeMonitoring $true
Set-MpPreference -DisableIOAVProtection $true
Set-MpPreference -DisableScriptScanning $true
Set-MpPreference -DisableArchiveScanning $true
Set-MpPreference -DisableBehaviorMonitoring $true
Set-MpPreference -DisableBlockAtFirstSeen $true
Set-MpPreference -SubmitSamplesConsent 2
New-Item -Path "HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender" -Force | Out-Null
New-ItemProperty -Path "HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender" `
  -Name "DisableAntiSpyware" -Value 1 -PropertyType DWord -Force
```

> Windows 10 22H2 的 Defender 可能受保护策略影响。重启后务必再确认实时保护是关闭的；否则样本可能被直接删除，报告里什么都看不到。

### 7.7 启动 agent 并设为开机任务

在 **管理员 PowerShell** 中：

```powershell
$pyw = (Get-Command pythonw.exe -ErrorAction SilentlyContinue).Source
if (-not $pyw) { $pyw = "C:\Program Files\Python314\pythonw.exe" }

$action = New-ScheduledTaskAction -Execute $pyw -Argument "C:\agent\agent.pyw"
$trigger = New-ScheduledTaskTrigger -AtLogOn
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -RunLevel Highest
Register-ScheduledTask -TaskName "WindowsUpdateHelper" -Action $action -Trigger $trigger -Principal $principal -Force
Start-ScheduledTask -TaskName "WindowsUpdateHelper"
```

确认 agent 在监听：

```powershell
netstat -ano | findstr :8000
```

在**宿主机**上验证：

```bash
curl -s http://192.168.1.101:8000/ | head -c 300; echo
```

**预期**：返回一段 JSON（包含 agent 版本、features 等）。

如果连不上，依次检查：

```bash
ping -c 2 192.168.1.101
virsh domiflist win10
```

- `domiflist` 必须只显示 `hostonly` 网络，不能有 `default`。
- VM 内 `netstat` 必须有 `0.0.0.0:8000`。
- Windows 防火墙必须关闭。
- agent 必须以管理员权限运行。

> ✅ **检查点 F**：把 `curl http://192.168.1.101:8000/` 的返回、`virsh domiflist win10` 发我。**agent 不通就不要往下做。**

### 7.8 卸载安装介质并拍快照

先卸载两个 ISO（避免快照里还挂着安装盘）：

```bash
virsh domblklist win10
sudo virsh change-media win10 sdb --eject --live --config
sudo virsh change-media win10 sdc --eject --live --config
virsh domblklist win10
```

> 如果 `change-media` 报设备忙，先跳过弹出。分析时多一个只读光驱不影响行为采集，只是快照里会保留安装介质。

重启一次 Windows（在 VNC 里登录桌面；如果没有配置自动登录，任务要等到登录后才触发），确认开机后 agent 自动起来，再验证一次：

```bash
curl -s http://192.168.1.101:8000/ | head -c 200; echo
```

现在拍**运行中**的内存快照（CAPE 强制要求快照状态为 `running`）：

```bash
sudo virsh snapshot-create-as --domain win10 --name clean \
  --description "CAPE clean baseline $(date +%F)"
sudo virsh snapshot-info win10 clean
```

**预期**：`State: running`。

然后关机：

```bash
sudo virsh shutdown win10
# 等待 1-2 分钟；如果还在运行：
sudo virsh destroy win10
virsh domstate win10
```

**预期**：`shut off`。

> 如果 `snapshot-info` 显示 `State: shutoff`，删掉快照，启动 VM、等 agent 起来后重拍：
> ```bash
> sudo virsh snapshot-delete win10 clean
> sudo virsh start win10
> # 等 Windows 完全启动、agent 可用后
> sudo virsh snapshot-create-as --domain win10 --name clean --description "CAPE clean baseline"
> sudo virsh snapshot-info win10 clean
> sudo virsh shutdown win10
> ```

> ✅ **检查点 G**：把 `snapshot-info` 的 `State` 和 `virsh domstate win10` 发我。

---

## 8. 配置 CAPE 指向 `win10`

CAPE 支持 `custom/conf/` 覆盖默认配置，不需要改 `conf/kvm.conf` 本体。

### 8.1 一键配置（推荐）

脚本已预置在项目里，主机上执行一次：

```bash
sudo bash /home/<user>/cape_deployment/apply_cape_config.sh
```

它会：

- 写 `custom/conf/kvm.conf`（`win10`、`virbr1`、`.101`、`snapshot=clean`、`tags=win10`）
- 写 `custom/conf/cape-web.env`（Web 只听 `127.0.0.1:8000`）
- 检查 `auxiliary.conf` 的 tcpdump 接口和 `resultserver`
- 跑 Django migrate
- 重启 `cape-rooter` / `cape` / `cape-processor` / `cape-web`
- 打印服务状态、Web HTTP 状态码和 `cuckoo.log` 尾部

把脚本最后输出的状态、`web: xxx` 和日志尾部发我。如果 migrate 失败，脚本会停下并提示，不会继续重启。

### 8.2 手工步骤（脚本等价，供排查）

```bash
sudo -u cape mkdir -p /opt/CAPEv2/custom/conf

sudo -u cape tee /opt/CAPEv2/custom/conf/kvm.conf >/dev/null <<'EOF'
[kvm]
machines = win10
interface = virbr1
dsn = qemu:///system

[win10]
label = win10
platform = windows
ip = 192.168.1.101
arch = x64
snapshot = clean
tags = win10
EOF
```

检查安装脚本写的 tcpdump 接口和结果回传地址：

```bash
grep -n '^interface' /opt/CAPEv2/conf/auxiliary.conf
sed -n '/^\[resultserver\]/,/^\[/p' /opt/CAPEv2/conf/cuckoo.conf | grep -E '^(ip|port)'
```

**预期**：

- `auxiliary.conf` 里 `interface = virbr1`
- `resultserver` 的 `ip = 192.168.1.1`、`port = 2042`

如果不是，用覆盖文件修正：

```bash
sudo -u cape tee /opt/CAPEv2/custom/conf/auxiliary.conf >/dev/null <<'EOF'
[sniffer]
enabled = yes
interface = virbr1
EOF

sudo -u cape tee /opt/CAPEv2/custom/conf/cuckoo.conf >/dev/null <<'EOF'
[resultserver]
ip = 192.168.1.1
port = 2042
EOF
```

把 Web UI 限制在本机：

```bash
sudo -u cape tee /opt/CAPEv2/custom/conf/cape-web.env >/dev/null <<'EOF'
GRANIAN_HOST=127.0.0.1
GRANIAN_PORT=8000
EOF
```

初始化 Web 数据库：

```bash
sudo -u cape /usr/local/bin/uv --directory /opt/CAPEv2/web run --no-sync \
  python manage.py migrate --noinput
```

启动服务：

```bash
sudo systemctl daemon-reload
sudo systemctl restart cape-rooter cape cape-processor cape-web
sleep 5
systemctl status --no-pager cape cape-processor cape-web cape-rooter
```

看日志：

```bash
sudo -u cape tail -n 80 /opt/CAPEv2/log/cuckoo.log
curl -s -o /dev/null -w 'web: %{http_code}\n' http://127.0.0.1:8000/
```

**预期**：

- 四个服务都是 `active (running)`。
- `cuckoo.log` 里能看到加载 `win10`、连接 libvirt 成功，没有 snapshot 错误。
- Web 返回 `200` 或 `302`。

> 如果 `cape.service` 报 `Failed to connect socket to '/var/run/libvirt/virtqemud-sock'`，见第 11.1 节恢复 modular 模式。

> ✅ **检查点 H**：把四个服务的 status、`cuckoo.log` 最后 80 行、Web HTTP 状态码发我。

---

## 9. 冒烟测试：良性样本

一键脚本（推荐）：

```bash
bash /home/<user>/cape_deployment/run_smoke_test.sh
```

它会编译 `smoke/cape_smoke.exe` 并以 `cape` 用户提交到 `win10`，最后打印任务信息。下面是等价的手工步骤。

源码已预置在 `/home/<user>/cape_deployment/smoke/cape_smoke.c`（内容如下，供核对）：

```c
#include <windows.h>

int WINAPI WinMain(HINSTANCE h, HINSTANCE p, LPSTR cmd, int show) {
    HANDLE f = CreateFileA("C:\\cape_smoke_test.txt", GENERIC_WRITE, 0, NULL,
                           CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (f != INVALID_HANDLE_VALUE) {
        DWORD written = 0;
        WriteFile(f, "CAPE smoke test\r\n", 17, &written, NULL);
        CloseHandle(f);
    }
    Sleep(3000);
    return 0;
}
```

编译到同目录：

```bash
x86_64-w64-mingw32-gcc -O2 \
  -o /home/<user>/cape_deployment/smoke/cape_smoke.exe \
  /home/<user>/cape_deployment/smoke/cape_smoke.c -mwindows
ls -lh /home/<user>/cape_deployment/smoke/cape_smoke.exe
```

`cape` 用户无法穿过 `/home/<user>`（`750`），所以先把样本放到 `cape` 可访问的 `/opt/cape_samples`，再提交：

```bash
sudo install -d -m 700 -o cape -g cape /opt/cape_samples
sudo chown cape:cape /opt/cape_samples
sudo cp /home/<user>/cape_deployment/smoke/cape_smoke.exe /opt/cape_samples/cape_smoke.exe
sudo chown cape:cape /opt/cape_samples/cape_smoke.exe

sudo -u cape /usr/local/bin/uv --directory /opt/CAPEv2 run --no-sync \
  python utils/submit.py \
  --machine win10 --timeout 120 \
  --custom "smoke-test,label=benign" \
  /opt/cape_samples/cape_smoke.exe
```

观察：

```bash
sudo -u cape tail -f /opt/CAPEv2/log/cuckoo.log
```

大约 1–3 分钟后，用 Web UI 查看（本机直接打开，或 SSH 隧道）：

```bash
# 远程访问时在你自己电脑上执行：
ssh -L 8000:127.0.0.1:8000 <user>@<HOST_IP>
# 然后浏览器打开 http://127.0.0.1:8000
```

也可以直接看 JSON 报告：

```bash
sudo -u cape ls -lt /opt/CAPEv2/storage/analyses/ | head
# 用上面的任务 ID 替换 <ID>
sudo -u cape jq '.info, .behavior.summary, .dropped' \
  /opt/CAPEv2/storage/analyses/<ID>/reports/report.json | head -80
```

**验收标准**：

- 任务完成，报告里能看到进程行为。
- `dropped` 里有 `cape_smoke_test.txt`（或行为日志里能看到文件创建）。
- 有截图（如果启用了截图）。
- VM 在分析结束后被关闭，快照恢复成功。

> ✅ **检查点 I**：把任务 ID、`report.json` 里 `.info` 和 `.behavior.summary` 的片段发我。**良性样本跑不通之前，不要提交真实恶意样本。**

---

## 10. 提交已标注样本

### 10.0 样本来源与目录

**本仓库不包含样本、样本哈希或远端样本库地址。** 样本由使用者自行准备：从你有权限的样本库、实验室数据集或本地收集获取，并遵守相应的使用与隔离要求。

建议在部署项目下按 family 分目录暂存（不要提交到 Git）：

```text
/home/<user>/cape_deployment/malware_samples/<family>/
```

每个 `<family>` 一个子目录，里面放该家族的样本文件。`stage_samples.sh` 会复制并生成清单，`make_manifest.sh` 会扫描 `/opt/cape_samples/<family>/` 生成 `manifest.csv`。

注意：

- 本仓库（`mint_deploy/`）不保存样本清单、SHA256 或样本本身；不要 `git add` `malware_samples/` 或 `/opt/cape_samples/`。
- `cape` 用户不能穿过 `/home/<user>`（权限 750），所以样本必须复制到 `/opt/cape_samples/<family>/` 再提交。
- 样本只在 `hostonly` 网络的 Windows guest 中运行，**绝不在宿主机执行**。
- 如果样本是 DLL 但扩展名是 `.exe`，`make_manifest.sh` 会用 `file` 自动识别并标成 `package=dll`。

推荐用一键脚本：

```bash
# 复制全部样本并生成清单
sudo bash /home/<user>/cape_deployment/stage_samples.sh

# 只复制可执行文件，先不碰 DLL
sudo bash /home/<user>/cape_deployment/stage_samples.sh --exclude-dll
```

脚本只复制文件、改权限并重建 `/opt/cape_samples/manifest.csv`，不执行样本。如果之前已经复制过全部样本，`--exclude-dll` 只跳过复制，不会删除目标目录里已有的 DLL；请先删除对应的 DLL 或直接编辑 manifest。也可以手工复制：

```bash
sudo install -d -m 700 -o cape -g cape /opt/cape_samples/<family>
sudo install -m 600 -o cape -g cape \
  /home/<user>/cape_deployment/malware_samples/<family>/*.exe \
  /opt/cape_samples/<family>/
sudo bash /home/<user>/cape_deployment/make_manifest.sh
```

### 10.1 生成清单并提交（两步）

先理解三个脚本的分工，它们不是互相替代的关系：

| 脚本 | 谁执行 | 做什么 | 不做什么 |
|---|---|---|---|
| `stage_samples.sh` | root | 把 `~/malware_samples` 复制到 `/opt/cape_samples/<family>`，chown 给 `cape`，然后调用 `make_manifest.sh` | 不提交、不运行样本 |
| `make_manifest.sh` | root（通常由 `stage_samples.sh` 调用） | 扫描 `/opt/cape_samples/<family>/`，生成 `manifest.csv` | 不复制样本、不提交 |
| `run_labeled_batch.sh` | root，内部切到 `cape` | 按 `manifest.csv` 逐行调用 `submit.py` | 不复制样本、不生成清单 |

所以暂存的样本（在 `/home/<user>` 下，`cape` 读不到）的完整流程是：

```bash
# 1. 搬运 + 生成清单（stage 内部已经调用 make_manifest，不需要再跑一次）
sudo bash /home/<user>/cape_deployment/stage_samples.sh --exclude-dll

# 2. 先看清单，确认只有 4 个可执行文件
cat /opt/cape_samples/manifest.csv

# 3. 按清单提交（只做提交）
sudo bash /home/<user>/cape_deployment/run_labeled_batch.sh
```

如果样本**已经**在 `/opt/cape_samples/<family>/` 下（例如手工复制过去的），才需要单独跑 `make_manifest.sh`：

```bash
sudo bash /home/<user>/cape_deployment/make_manifest.sh
sudo bash /home/<user>/cape_deployment/run_labeled_batch.sh
```

目录布局：`/opt/cape_samples/<family>/<sample files>`，例如：

```text
/opt/cape_samples/Emotet/a.exe
/opt/cape_samples/Emotet/b.exe
/opt/cape_samples/AgentTesla/c.exe
```

- `make_manifest.sh` 会 chown `/opt/cape_samples` 给 `cape`，生成 `manifest.csv`（`path,family,label,package`，默认 `label=malicious`）；它根据 `file` 的输出自动给 DLL 填 `package=dll`，其余留空，交给 CAPE 自动判断
- 旧的三列清单 `path,family,label` 仍然兼容；第四列 `package` 为空时不传 `--package`
- `run_labeled_batch.sh` 逐行提交，统一带 `--machine win10 --timeout 300 --custom "family=...,label=..."`；清单有 `package` 列时自动带 `--package`
- 提交日志：`/opt/cape_samples/submit.log`
- 需要跳过重复哈希时：`sudo UNIQUE=1 bash /home/<user>/cape_deployment/run_labeled_batch.sh`
- 已有自己的 manifest 时：`sudo bash /home/<user>/cape_deployment/run_labeled_batch.sh /path/to/manifest.csv`，但样本路径必须对 `cape` 可读

当前只有 1 台 VM，任务会串行执行；300 秒超时下，100 个样本大约 8–10 小时。先提交 1–3 个真实样本验证报告质量，再放全量。

### 10.2 样本目录

```bash
sudo install -d -m 700 -o cape -g cape /opt/cape_samples
sudo install -d -m 700 -o cape -g cape /opt/cape_samples/Emotet
# 把样本放进去（把 Emotet 换成你的 family 名）：
# sudo cp /path/to/sample.exe /opt/cape_samples/Emotet/
# sudo chown cape:cape /opt/cape_samples/Emotet/sample.exe
```

### 10.3 单个样本

```bash
sudo -u cape /usr/local/bin/uv --directory /opt/CAPEv2 run --no-sync \
  python utils/submit.py \
  --machine win10 \
  --timeout 300 \
  --package exe \
  --custom "family=<family>,label=malicious" \
  --unique \
  /opt/cape_samples/<family>/<sample1>.exe
```

把路径和 `family` 换成实际样本即可；`--package exe` 可省略，CAPE 会按扩展名判断，但显式写出更稳。DLL 样本见 10.5。

说明：

- `--custom` 是**样本标签**的载体，会出现在报告的 `info.custom` 里。CAPE 提交参数里的 `--tags` 是“选择哪台分析机”，不是样本标签；不要把 family 塞进 `--tags`。
- `--machine win10` 强制用这台 VM。
- `--timeout 300` 比默认 120 秒长，适合大多数样本；可按需调整。
- `--unique` 会跳过数据库中已存在的同哈希样本；同一份样本要重复分析时不要加。

### 10.4 批量提交（按清单）

以 `cape` 用户创建清单（因为 `/opt/cape_samples` 是 `700 cape` 权限），每行 `path,family,label,package`；`package` 可以留空，交给 CAPE 自动判断：

```bash
sudo -u cape tee /opt/cape_samples/manifest.csv >/dev/null <<'EOF'
样本路径,family,label,package
/opt/cape_samples/<family>/<sample1>.exe,<family>,malicious,exe
/opt/cape_samples/<family>/<sample2>.exe,<family>,malicious,dll
EOF

# 如果清单来自 Windows，先去掉换行里的 \r：
sudo -u cape sed -i 's/\r$//' /opt/cape_samples/manifest.csv
```

整段循环必须以 `cape` 用户执行，否则读不到 `700` 权限的样本目录；第四列没有时 `pkg_args` 为空，不会传 `--package`：

```bash
sudo -u cape bash -c '
while IFS=, read -r path family label package; do
  [ -z "$path" ] && continue
  case "$path" in path|样本路径) continue ;; esac
  [ -z "$family" ] && family="unknown"
  [ -z "$label" ] && label="malicious"
  [ -f "$path" ] || { echo "missing: $path"; continue; }
  pkg_args=()
  [ -n "$package" ] && pkg_args=(--package "$package")
  echo "[+] submit: $path ($family / $label / ${package:-auto})"
  /usr/local/bin/uv --directory /opt/CAPEv2 run --no-sync python utils/submit.py \
    --machine win10 \
    --timeout 300 \
    --custom "family=$family,label=$label" \
    "${pkg_args[@]}" \
    --unique \
    "$path"
done < /opt/cape_samples/manifest.csv
'
```

注意：

- 当前只有 1 台 VM，任务会排队串行执行；300 秒超时下，100 个样本大约需要 8–10 小时。
- 先小批量（3–5 个）验证流程和报告质量，再放全量。
- 每个分析会占几十到几百 MB（pcap、内存转储未开时较小），留意 `df -h /opt/CAPEv2`。
- 报告 JSON 在 `/opt/CAPEv2/storage/analyses/<ID>/reports/report.json`；Web 数据在 MongoDB。

### 10.5 DLL 样本

`<sample-dll>.exe` 是 DLL，虽然扩展名是 `.exe`。CAPE 的 `dll` 包会自动把文件改成 `.dll`，用 `rundll32.exe` 执行导出函数；默认执行第一个导出 `#1`。不要直接用默认 `exe` 包，也不用手工改扩展名：

```bash
sudo -u cape /usr/local/bin/uv --directory /opt/CAPEv2 run --no-sync \
  python utils/submit.py \
  --machine win10 \
  --timeout 300 \
  --package dll \
  --custom "family=<family>,label=malicious" \
  /opt/cape_samples/<family>/<sample2>.exe
```

批量清单里把该行的 `package` 写成 `dll` 即可。DLL 的默认导出可能没有明显行为；如果报告为空，先检查导出表，再用 `--options "function=#1"` 或 `enable_multi` 等 dll 包选项调整。

> ✅ **检查点 J**：先提交 1 个 PE 可执行样本，把任务 ID 和报告摘要发我，确认行为采集、网络隔离、标签字段都正常；DLL 样本再单独验证。

---

## 11. 常见问题排查

### 11.1 `cape.service` 报找不到 libvirt socket

```bash
ls -la /var/run/libvirt/
sudo journalctl -u virtqemud -u virtnetworkd -n 50 --no-pager
```

本部署固定使用 **modular** 模式：`virtqemud.socket` 等 modular unit active，`libvirtd` disabled。如果 `virtqemud-sock` 不存在或 `virsh` 连不上，恢复 modular：

```bash
sudo systemctl disable --now libvirtd.service libvirtd.socket \
  libvirtd-ro.socket libvirtd-admin.socket 2>/dev/null || true

sudo systemctl enable --now virtqemud.socket virtqemud-ro.socket \
  virtqemud-admin.socket virtnetworkd.socket virtstoraged.socket \
  virtlogd.socket virtqemud.service

ls -la /var/run/libvirt/
virsh -c qemu:///system list --all
sudo systemctl restart cape
```

### 11.2 `No snapshot found` / `snapshot MUST BE in running state`

```bash
sudo virsh snapshot-list win10
sudo virsh snapshot-info win10 clean
```

必须是 `State: running`。不是的话，按 7.8 节重拍（VM 运行、agent 可用时拍）。

### 11.3 VM 起不来

```bash
sudo virsh start win10
sudo journalctl -u virtqemud -n 80 --no-pager
sudo tail -n 80 /var/log/libvirt/qemu/win10.log
```

常见原因：ISO/磁盘路径权限、XML 里 `hostonly` 网络不存在、AppArmor 拦截、内存不足。

### 11.4 agent 连不上

```bash
curl -v http://192.168.1.101:8000/
virsh domiflist win10
ping -c 2 192.168.1.101
```

- `domiflist` 必须只有 `hostonly`。
- Windows 防火墙关闭。
- agent 以管理员权限运行。
- 静态 IP 与 `custom/conf/kvm.conf` 里的 `ip` 一致。

### 11.5 有任务但没有行为日志

```bash
sudo ss -ltnp | grep 2042
grep -n '^interface' /opt/CAPEv2/conf/auxiliary.conf
sudo -u cape tail -n 100 /opt/CAPEv2/log/cuckoo.log
```

- 结果服务器必须监听 `192.168.1.1:2042`。
- guest 必须能访问 `192.168.1.1:2042`（隔离网络默认允许 host-guest 通信）。
- tcpdump 权限：CAPE 安装脚本会写 `/etc/sudoers.d/tcpdump`。
- 如果启用了 `ufw`，放行结果端口：

```bash
sudo ufw status verbose
sudo ufw allow in on virbr1 to 192.168.1.1 port 2042 proto tcp
```

### 11.6 样本不执行 / 报告为空

- Defender 实时保护没关干净：重启后重新检查。
- 样本架构不匹配（x64 VM 跑 32 位样本一般没问题；16 位 DOS 程序不行）。
- 换 `--package exe` 明确指定包。
- 看 VM 内是否有崩溃/拦截；用 VNC 连上去观察。

### 11.7 MongoDB 没装上（Mint codename 相关）

```bash
lsb_release -cs                     # 宿主机会返回 virginia
lsb_release -rs                     # 宿主机会返回 21.3
cd /opt/CAPEv2 && bash -c '. ./cape-config.sh; echo "cs=$(lsb_release -cs) rs=$(lsb_release -rs)"'   # 应为 cs=jammy rs=22.04
systemctl status mongodb --no-pager
apt-cache policy mongodb-org
```

归档副本应与安装副本一致（源仓库 + 项目根目录各一份）：

```bash
diff -q /home/<user>/cape_deployment/CAPEv2/cape-config.sh /opt/CAPEv2/cape-config.sh
diff -q /home/<user>/cape_deployment/cape-config.sh /opt/CAPEv2/cape-config.sh
```

如果 `mongodb` 没装，确认 3.2 的 shim 存在，并在 `/opt/CAPEv2` 目录下重跑：

```bash
cd /opt/CAPEv2
sudo bash installer/cape2.sh mongo 2>&1 | tee /home/<user>/cape-mongo.log
```

### 11.8 Docker 与 iptables

本机装了 Docker。CAPE 在 `route = none` 下不依赖 rooter 的转发规则；如果以后启用 `internet`/`tor` 路由，Docker 的 iptables 可能干扰，需要按 CAPE 文档修 iptables。首轮不要启用这些路由。

### 11.9 日志位置

```bash
sudo journalctl -u cape -n 100 --no-pager
sudo journalctl -u cape-processor -n 100 --no-pager
sudo journalctl -u cape-web -n 100 --no-pager
sudo -u cape tail -n 100 /opt/CAPEv2/log/cuckoo.log
```

---

## 12. 日常运维

### 12.1 启停

```bash
sudo systemctl restart cape-rooter cape cape-processor cape-web
sudo systemctl stop cape-rooter cape cape-processor cape-web
sudo systemctl status --no-pager cape cape-processor cape-web cape-rooter
```

### 12.2 更新 CAPE

CAPE 是滚动更新，更新前先备份自定义配置和本机的镜像版依赖文件：

```bash
sudo cp -a /opt/CAPEv2/custom /root/cape-custom-backup-$(date +%F)
sudo cp -a /opt/CAPEv2/pyproject.toml /root/pyproject.toml.bak-$(date +%F)
sudo cp -a /opt/CAPEv2/uv.lock /root/uv.lock.bak-$(date +%F)
sudo -u cape git -C /opt/CAPEv2 log --oneline -1
cd /opt/CAPEv2
sudo bash installer/cape2.sh update 2>&1 | tee /home/<user>/cape-update.log
```

注意：

- 安装脚本会重新复制 `conf/default/*.conf.default` 到 `conf/`，但不会覆盖 `custom/conf/`；所以自定义配置都放 `custom/conf/`。
- `cape2.sh update` 内部使用 `uv sync --locked`。本机 `uv.lock` 是清华源 + gitproxy 的镜像版，与上游锁文件不同：直接更新可能因 `--locked` 校验失败或重新访问 GitHub。保留本机 `pyproject.toml`/`uv.lock` 这一对；如果上游改了依赖，按 §5.1 重新 lock，**不要只替换 `uv.lock`**。
- `git pull` / 更新会覆盖本机对 `installer/cape2.sh`（Tor/时区/IPv6/bridge-nf）和 `installer/kvm-qemu.sh`（dnsmasq-base、`cape-config.sh` 钩子）的修改。更新后按 §3.3、§3.4 重新打补丁；重跑 `kvm-qemu.sh` 后还要按 §4.2 重新固定 modular libvirt。
- 上游 `ed6d682e0`（#3524）起 YARA 走 `yara-x`，安装器已无 `install_yara_python`/`--no-binary`。**不要重新应用旧的 yara-python 补丁或 `--replace-yara-x`**；更新后按 §5.3 验证 `import yara_x`。

### 12.3 清理旧分析

```bash
sudo -u cape /usr/local/bin/uv --directory /opt/CAPEv2 run --no-sync \
  python utils/cleaners.py --delete-unused-file-data-in-mongo
```

### 12.4 扩展更多 VM

后续如果要提高吞吐，可以基于 `win10.qcow2` 克隆（CAPE 的 `installer/kvm-qemu.sh clone`），并在 `custom/conf/kvm.conf` 里增加 `[win10_2]` 等 section，分配不同的静态 IP（192.168.1.102、.103…）。首轮不建议。

### 12.5 可选：限制 guest 访问宿主机端口

`virbr1` 是隔离网络，但 guest 仍能访问宿主机在 `192.168.1.1` 上监听的服务（例如 SSH）。如果 `ufw` 没有启用，可以加一组最小 iptables 规则，只允许 CAPE 所需的流量：

```bash
# 允许 host->guest 的 agent 连接的回包，以及 guest->host 的 resultserver
sudo iptables -I INPUT 1 -i virbr1 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
sudo iptables -I INPUT 2 -i virbr1 -p tcp --dport 2042 -j ACCEPT
# 其余从 virbr1 进入宿主机的流量全部丢弃
sudo iptables -A INPUT -i virbr1 -j DROP

# 持久化（可选）
sudo DEBIAN_FRONTEND=noninteractive apt install -y iptables-persistent
sudo netfilter-persistent save
```

如果 `ufw` 已启用，就不要混用这套规则，改用：

```bash
sudo ufw allow in on virbr1 to 192.168.1.1 port 2042 proto tcp
```

> 以后如果启用 CAPE 的 `internet`/`tor` 路由，需要重新评估这些规则。

---

## 13. 最小验收清单

全部打勾才算部署完成：

- [ ] `qemu-system-x86_64 --version` 为 9.2.2（或发行版 QEMU，且 `virsh` 正常）
- [ ] `virsh net-list --all` 中 `hostonly` 为 active/autostart
- [ ] `virsh domiflist win10` 只有 `hostonly`
- [ ] `virsh snapshot-info win10 clean` 的 `State` 为 `running`
- [ ] `curl http://192.168.1.101:8000/` 返回 agent JSON
- [ ] `systemctl is-active cape cape-processor cape-web cape-rooter` 全为 active
- [ ] `curl -o /dev/null -w '%{http_code}' http://127.0.0.1:8000/` 返回 200/302
- [ ] `import yara_x` 成功（`yara-x 1.25.0`）；不要求 venv 里有 `yara-python`
- [ ] （可选）社区签名已补装：`modules/signatures` 约 611 个文件、`data/yara` 约 664 个文件
- [ ] 良性样本报告里有进程行为 + `cape_smoke_test.txt` 落地
- [ ] 真实样本的 `report.json` 中 `info.custom` 能看到 `family=...`
- [ ] 主机 `ss -ltnp` 中没有 CAPE Web 监听在 `0.0.0.0:8000`

---

## 14. 每个检查点需要发回的内容

| 检查点 | 阶段 | 发回内容 |
|---|---|---|
| A | 环境检查 | 第 1 节整段输出 |
| B | Mint 适配 | codename 输出、Tor 补丁 grep、`kvm-qemu.sh` 钩子 grep |
| C | KVM 安装 | QEMU/virsh 版本、`virsh list`、virtqemud 状态 |
| D | CAPE 安装 | `cape-install.log` 最后 80 行、Python/libvirt 版本、`yara-x` 版本、服务状态 |
| E | 隔离网络 | `virsh net-list --all`、`virbr1` 地址 |
| F | Windows/agent | agent curl 返回、`domiflist` |
| G | 快照 | `snapshot-info` 的 State、`domstate` |
| H | CAPE 服务 | 四个服务 status、cuckoo.log 尾部、Web 状态码 |
| I | 冒烟测试 | 任务 ID、报告 `.info`/`.behavior.summary` 片段 |
| J | 真实样本 | 1 个真实样本的任务 ID 和报告摘要 |

---

## 附录 A：如果改用 Ubuntu 22.04/24.04

跳过第 3.2 节的 Mint codename shim；如果 Ubuntu 下访问 `deb.torproject.org` 也失败，第 3.3 节的 Tor 补丁仍然建议打。其余完全一样。

```bash
sudo apt update
sudo apt install -y aptitude software-properties-common curl wget git jq unzip tar xz-utils \
  build-essential pkg-config libssl-dev python3-dev python3-pip python3-venv python3-tomli \
  genisoimage tigervnc-viewer mingw-w64 libgtk-3-dev libvte-2.91-dev
```

然后从第 4 节继续。

## 附录 B：本部署用到的关键路径

| 内容 | 路径 |
|---|---|
| CAPE 根目录 | `/opt/CAPEv2` |
| CAPE 配置覆盖 | `/opt/CAPEv2/custom/conf/` |
| CAPE 日志 | `/opt/CAPEv2/log/cuckoo.log` |
| 分析报告 JSON | `/opt/CAPEv2/storage/analyses/<ID>/reports/report.json` |
| 样本目录 | `/opt/cape_samples` |
| 项目/部署目录 | `/home/<user>/cape_deployment` |
| libvirt XML（持久文件） | `/home/<user>/cape_deployment/libvirt/hostonly.xml`、`win10.xml` |
| 工具源文件（Python/7-Zip/agent/Pillow） | `/home/<user>/cape_deployment/cape-tools/` |
| 冒烟测试源码/程序 | `/home/<user>/cape_deployment/smoke/` |
| Windows 磁盘 | `/var/lib/libvirt/images/win10.qcow2` |
| Windows ISO | `/var/lib/libvirt/images/Win10_22H2_English_x64v1.iso` |
| 工具 ISO 构建产物（版本化） | `/home/<user>/cape_deployment/cape-tools-v4.iso` |
| 工具 ISO（VM 使用的稳定路径） | `/var/lib/libvirt/images/cape-tools.iso` |
| 安装日志 | `/home/<user>/kvm-qemu.log`、`/home/<user>/cape-install.log` |

---

## 附录 C：迁移到另一台 Linux Mint 21.3

本附录回答“把当前部署搬到另一台 Mint 21.3 要做什么”。**检查点 A–J 是当前这台机器的历史验收记录，不是可照搬的机器状态**；新机器按本附录的顺序重新走一遍，到对应阶段再回看检查点 A–J 的验收标准。

> 命令中的 `<user>` 替换为新机器实际用户名，`<新主机>` 替换为新机器地址。`cape2.sh` 内部固定使用 `cape` 用户（`USER="cape"`）并在安装时创建它；后面所有 `sudo -u cape`、`/opt/CAPEv2` 所有者、样本目录权限都按 `cape` 处理。

### C.1 必须复制的项目资产

从当前主机 `/home/<user>/cape_deployment/` 复制（保留目录结构）：

| 资产 | 说明 |
|---|---|
| `CAPEv2/` | 源码归档。`master` 基于 `db4071979`（含上游 `ed6d682e0`/#3524、镜像版 `pyproject.toml`/`uv.lock`，以及 `cape2.sh`/`kvm-qemu.sh` 的 Mint 补丁和已纳入版本管理的 `cape-config.sh`）；已推送到 `https://github.com/Oldmemory1/CAPEv2-For-LinuxMint-213Virginia.git`。建议连同 `.git` 一起复制，保留提交历史 |
| `deploy_cape.md` | 本手册（含本附录） |
| `cape-config.sh` | 项目根归档副本（可选，便于核对；权威副本在 `CAPEv2/cape-config.sh`） |
| `daily_maintenance/` | 启停、体检（`check_ready.py`）、清理（`clean_results.py`）等脚本 |
| `run_cape_on_samples/` | 样本准备/提交辅助（`prepare.py` 等） |
| `libvirt/hostonly.xml`、`libvirt/win10.xml` | 隔离网络与 VM 定义模板 |
| `smoke/` | `cape_smoke.c` / `cape_smoke.exe` 良性样本 |
| `cape-tools/`、`cape-tools-v4.iso` | Windows 工具盘源文件与约 48M 构建产物 |
| `apply_cape_config.sh`、`run_smoke_test.sh`、`stage_samples.sh`、`make_manifest.sh`、`run_labeled_batch.sh` | 一键配置、冒烟、样本搬运/批量提交脚本 |

**不要整体复制**：

- `daily_maintenance/.venv`、`run_cape_on_samples/.venv`、`__pycache__/`：带绝对路径，到了新机器用 `uv sync` 重建。
- `malware_samples/`、`analyses_output/`、`/opt/cape_samples/`：恶意样本和分析结果，按需另行安全传输，不要混在普通迁移包里。
- `<凭据文件>`：敏感凭据，**不要打印、不要放进共享归档**；确实需要时单独安全传输并保持 `600`。
- `yara-python/`、`uv-sync-2026-11-30/`：旧补丁/临时目录，不属于部署资产，不要带到新机器。

传输示例（`rsync` 在两端都可用时；先加 `--dry-run` 核对）：

```bash
rsync -a --info=progress2 --dry-run \
  --exclude '.venv' --exclude '__pycache__' \
  --exclude 'malware_samples' --exclude 'analyses_output' \
  --exclude '<凭据文件>' \
  --exclude 'yara-python' --exclude 'uv-sync-2026-11-30' \
  /home/<user>/cape_deployment/ <user>@<新主机>:/home/<user>/cape_deployment/
```

确认无误后去掉 `--dry-run` 再执行一次。

### C.2 必须在新机器重做的

按顺序：

1. **环境检查（对应检查点 A）**：`lsb_release -a` 应为 Linux Mint 21.3；`/dev/kvm` 存在；根分区可用 ≥ 200 GB；`systemd-detect-virt` 为 `none`。
2. **基础工具（§2）**：`aptitude`、`libgtk-3-dev`、`libvte-2.91-dev`、`python3-tomli`、`genisoimage`、`tigervnc-viewer`、`mingw-w64` 等；Mint 缺这些会导致 KVM/CAPE 安装失败。
3. **复制到 `/opt/CAPEv2`（§3.1）**：

   ```bash
   if [ ! -d /opt/CAPEv2 ]; then
     sudo cp -a /home/<user>/cape_deployment/CAPEv2 /opt/CAPEv2
   fi
   sudo chown -R <user>:<user> /opt/CAPEv2
   ls -ld /opt/CAPEv2
   ```

   `cape2.sh` 安装时会创建 `cape` 用户，并把它 chown 给 `cape:cape`；这一步只是先让复制操作有权限。

4. **Mint shim 与钩子（§3.2、§3.4）**：本归档 `db4071979` 已包含 `cape-config.sh`（已版本化）和 `kvm-qemu.sh` 的 source 钩子，**复制归档或 clone 下游仓库时无需重加**；只有重新 clone 上游时才需要补钩子。确认 shim 只在 `ID=linuxmint` 时生效，映射为 `-cs/-sc`→`jammy`、`-rs/-sr`→`22.04`（`noble`→`24.04`、`focal`→`20.04`）。执行任何安装器时 **CWD 必须是 `/opt/CAPEv2`**：

   ```bash
   cd /opt/CAPEv2
   bash -c '. ./cape-config.sh; echo "cs=$(lsb_release -cs) rs=$(lsb_release -rs)"'   # cs=jammy rs=22.04
   grep -n 'cape-config.sh' installer/cape2.sh installer/kvm-qemu.sh
   ```

5. **Tor 补丁（§3.3）**：本归档 `db4071979` 已把该行改为 `sudo apt-get install -y tor libzstd1 || true`，复制归档/ clone 下游仓库时无需重打；只有 clone 上游时才需要。新网络若仍访问不了 `deb.torproject.org`，装完删 `tor.list`；`route=none` 下不影响分析。
6. **容器友好项（§3.4）**：按新机器是否保留 Docker/时区/IPv6 决定是否注释 UTC、改 IPv6/bridge-nf；`dnsmasq-base` 补丁保留。
7. **KVM/QEMU/libvirt（§4）**：新机器若没有可用的 KVM/libvirt，执行 `sudo bash installer/kvm-qemu.sh all <user>`，重启，然后按 §4.2 固定 modular（`virtqemud`/`virtnetworkd` 等，`libvirtd` disabled）。已有可用的 QEMU/libvirt 时不要重复源码编译，但仍要确认 `virsh` 与 `virtqemud-sock`。
8. **CAPE 安装（§5）**：`cd /opt/CAPEv2 && sudo bash installer/cape2.sh base 192.168.1.1`。第二参数是 `IFACE_IP`，不是用户名。
9. **uv 镜像 lock/sync（§5.1）**：**不能只复制 `uv.lock`**。先确认源码归档是否已带 `db4071979` 的镜像版 `pyproject.toml`/`uv.lock`：如果是，直接跑 `uv lock --check`（应显示 291 packages）再 `uv sync --locked --no-install-project --inexact --python 3.14`；如果不是（例如重新 clone 上游），按 §5.1 先把 binGraph 换成 `api.gitproxy.dev`，用清华源 `uv lock` 重新生成，再执行同样的 `uv sync --locked ...`。
10. **YARA（§5.3）**：验证 `import yara_x` 成功。源码是 `ed6d682e0` 之前的旧版时，不要跑 `cape2.sh yara`，也不要打 `--no-binary yara-python` 补丁；新版可按 §5.3 可选跑 `cape2.sh yara`（受限网络可能失败，只影响系统 CLI）。
11. **社区签名（§5.4）**：用 gh-proxy 镜像跑 `community.py -waf`，确认 `modules/signatures` 约 611、`data/yara` 约 664；11 个 core 路径按设计跳过。
12. **隔离网络（§6）**：`virsh net-define libvirt/hostonly.xml`、`net-start`、`net-autostart`；`virbr1=192.168.1.1/24`，无 NAT/DHCP。
13. **UFW 2042（§6）**：`sudo ufw allow in on virbr1 to 192.168.1.1 port 2042 proto tcp`；只放行 2042，不放行 SSH。
14. **CAPE 配置（§8）**：`apply_cape_config.sh` 或手工写 `custom/conf/kvm.conf`（`win10`/`virbr1`/`192.168.1.101`/`snapshot=clean`/`tags=win10`）、`custom/conf/cape-web.env`（`127.0.0.1:8000`）；检查 `auxiliary.conf` 的 `interface` 与 `resultserver`；跑 Django migrate；重启四个服务。
15. **Windows guest（§7）**：在新机器安装 Win10 22H2 英文版，使用 `cape-tools-v4.iso` 一键配置，静态 IP `192.168.1.101`，agent 计划任务；开机、agent 可用时拍 **running** 快照 `clean`。
16. **（可选）Suricata 7.0（§5.2）**：手工取 OISF key、装 7.0、conffile 选 Y/I、把 `include: - cape.yaml` 加回、把 `cape.yaml` 的 `rule-files` 改为列表；`suricata -T` 期望 53,600 条规则。
17. **systemd 自定义项**：CAPE 安装器会创建服务；`custom/conf/cape-web.env` 等覆盖文件要重新写。若当前主机对 unit 做过手工修改（Web 监听、环境变量等），在新机器逐项重做。

### C.3 不能照搬的

| 内容 | 原因 / 新机器做法 |
|---|---|
| 主机名、IP、网卡名（本机 `<HOST_IP>`、`enp4s0`） | 新机器重新 `ip -br a`、`ip route`；`conf/auxiliary.conf` 的 tcpdump 接口应改成新机器的 `virbr1`（不是物理网卡） |
| VM 磁盘路径、domain UUID、MAC | `/var/lib/libvirt/images/win10.qcow2` 和快照不要复制；`win10.xml` 可作模板，但要在新机器重新 `qemu-img create`、核对 ISO/磁盘路径，让 libvirt 生成新 UUID/MAC |
| `/var/lib/libvirt/images` 内容 | 包括旧 Win10 qcow2、内部快照、中文 ISO 残留；全部重新安装/生成。Windows ISO 和 `cape-tools.iso` 可以另行复制或重新下载 |
| MongoDB / PostgreSQL 数据 | 新装空库；用 Django migrate 建表。不要复制 `/var/lib/mongodb`、`/var/lib/postgresql` |
| `/opt/cape_samples` 内容 | 样本目录 `700 cape`，不随迁移包走；按需重新 stage，**不要在宿主机执行样本** |
| `/opt/CAPEv2/.venv`、`/usr/local/share/uv/python` | 带绝对路径和本机编译产物；新机器用 `uv` 重新创建/同步 |
| `/opt/CAPEv2/custom/` 的旧内容 | 可能含旧 IP/路径/密钥；按 §8 重新生成，不要整体覆盖 |
| systemd 服务自定义项 | 重新按本手册配置；不要复制旧 unit 文件里的绝对路径/环境变量 |
| 旧 shell 历史、日志、`analyses_output/` | 不是部署资产 |

**权限注意**：本机 `/home/<user>` 是 `750`，`cape` 用户无法穿透，所以样本必须放 `/opt/cape_samples`（`700 cape:cape`）。新机器如果家目录也是 `750`（Mint 常见默认），同样处理；提交命令里的路径要用 `/opt/cape_samples/...`，不要用 `~/...`。

### C.4 新机器验收顺序（检查点 A–J 精简版）

按顺序做，前一步不通过不要往下：

1. **环境（A）**：`lsb_release -a`、`/dev/kvm`、`free -h`、`df -h /`、`virsh net-list --all`。
2. **依赖与安装（B–D）**：shim 输出 `cs=jammy rs=22.04`；`kvm-qemu.sh` 日志无真正编译错误；`qemu-system-x86_64 --version`、`virsh --version`、`virtqemud-sock`；`uv lock --check` 291 packages；`import django, pymongo, setproctitle, urllib3, binGraph` 全部成功；§5.3 的 `import yara_x` 成功。
3. **隔离网络（E）**：`hostonly` active/autostart，`virbr1=192.168.1.1/24`，`ufw status` 有 2042。
4. **Windows/agent（F–G）**：`curl http://192.168.1.101:8000/` 返回 JSON；`virsh domiflist win10` 只有 `hostonly`；`snapshot-info win10 clean` 的 `State: running`。
5. **服务与 Web（H）**：`systemctl is-active cape cape-processor cape-web cape-rooter` 全 active；`curl -o /dev/null -w '%{http_code}' http://127.0.0.1:8000/` 为 200/302；`cuckoo.log` 无 snapshot/libvirt 错误。
6. **冒烟（I）**：提交 `cape_smoke.exe`，报告有进程行为 + `cape_smoke_test.txt`。
7. **真实样本（J）**：先 1 个 PE，再批量；`report.json` 的 `info.custom` 有 `family=...`。

### C.5 安全边界（迁移时同样有效）

- 恶意样本只在 `hostonly`/`virbr1` 隔离网络分析；VM 不得有 NAT/桥接网卡，不得挂载宿主机目录。
- **绝不在宿主机上执行样本**；只复制到 `/opt/cape_samples`（`700 cape:cape`）供 CAPE 读取。
- `<凭据文件>` 是敏感凭据：不打印、不 `cat`、不放进共享归档/聊天记录；需要时单独安全传输并保持 `600`。
- Web 只监听 `127.0.0.1:8000`；远程访问走 SSH 隧道，不要为图方便改 `GRANIAN_HOST=0.0.0.0`。
- UFW 只针对 `virbr1` 放行 2042；不要给 guest 放行 22/8000/5900。公网 SSH 按主机原有策略单独管理。
- 主机补丁保持更新；KVM 逃逸等于主机 root，VM 无外网是底线。
