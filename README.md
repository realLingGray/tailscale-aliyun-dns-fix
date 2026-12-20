# 阿里云 ECS 与 Tailscale 共存指南 · DNS 超时和软件源连接失败

当 SSH 还能通过 IP 登录，但 `apt`、`dnf` 和 `getent` 都解析不了域名时，先检查阿里云内网 DNS 的回包有没有被 Tailscale 的 `ts-input` 规则丢弃。

本文整理自 Alibaba Cloud Linux 3 和 Ubuntu 24.04 的两次排障。附带的 Python 工具把手工操作整理为可检查、可卸载的 systemd 服务。**已运行旧版 `aliyun-dns-fix.timer` 且解析正常的机器，无需重新安装。**

**快速入口**  DNS 查询超时见第 1–3 节。域名已有 IP 但连接超时，Ubuntu 用户直接看第 4 节，Alibaba Cloud Linux 用户看第 5 节。两项修复相互独立。

## 先判断是否适用

| 现象 | 下一步 |
| --- | --- |
| `Curl error (6)`、`Could not resolve host`、多个域名查询超时 | 检查上游 DNS、路由和防火墙计数 |
| `Curl error (7)`、已解析出 IP 但连接 80 端口超时 | 单独测试软件源的 TCP 连接 |
| `Could not get lock /var/lib/apt/lists/lock` | 查看占锁进程并等待更新完成，不要删除锁文件 |
| 仅一台设备在 Tailscale 中离线 | 单独检查这台设备的连接，不能据此判断 DNS 故障 |

阿里云 VPC 默认 DNS 为 `100.100.2.136` 和 `100.100.2.138`，都属于 `100.64.0.0/10`。Tailscale 在 Linux 上可能通过以下规则防止其他接口伪造组网来源地址。

```text
-A ts-input -s 100.64.0.0/10 ! -i tailscale0 -j DROP
```

即使查询从正确的网卡发出，响应仍可能在返回时被丢弃。规则累计计数包含其他流量，需要结合查询前后的计数变化、例外命中和解析结果判断。

### 1. 只读检查

要求 Linux、systemd、`/usr/bin/python3`（3.6+）、iproute2、getent 和能看到 `ts-input` 的 iptables。支持 iptables-nft 兼容层，不处理原生 nftables 专用链。通过云控制台保留备用登录方式。先阅读脚本，再在项目目录运行。

```bash
cat /etc/resolv.conf
command -v resolvectl >/dev/null && resolvectl dns
sudo systemctl is-active aliyun-dns-fix.timer
sudo /usr/bin/python3 -I ecs_dns.py check
```

Ubuntu 中的 `127.0.0.53` 是本机解析入口，实际 DNS 看 `resolvectl dns`。确认两台阿里云 DNS 都经同一张物理网卡访问，并且上游确实使用它们。若有 dig，可直接查询以排除本地缓存和转发器的影响。

```bash
for dns in 100.100.2.136 100.100.2.138; do
  dig +time=2 +tries=1 @"$dns" mirrors.cloud.aliyuncs.com A
done
sudo iptables -nvL ts-input --line-numbers
```

若直查正常而系统查询失败，先检查 DNS 转发和分流策略。若没有目标 DROP 规则、路由走错网卡或 DNS 使用其他地址，停止安装并按实际环境排查。

### 2. 安装与验证

仅在确认需要例外时执行。默认网卡为 `eth0`，其他网卡在安装和卸载时都追加同一参数，例如 `--interface ens3`。

```bash
sudo /usr/bin/python3 -I ecs_dns.py install
sudo /usr/bin/python3 -I ecs_dns.py check
systemctl is-enabled ecs-ts-dns.timer
systemctl is-active ecs-ts-dns.timer
```

预期两个域名均返回 IPv4，定时器显示 `enabled`、`active`。检查带 `ecs-ts-dns-v1` 标记的规则是否在 DROP 之前。一次普通查询往往只命中一条 UDP 规则。缓存命中时计数可能不变，可用上面的 dig 复测。

**仅当直查已恢复、系统仍由 Tailscale 接管且解析失败时**，记录原偏好后尝试以下命令。脚本不会自动更改此设置。

```bash
sudo tailscale set --accept-dns=false
command -v resolvectl >/dev/null && sudo resolvectl flush-caches
sudo /usr/bin/python3 -I ecs_dns.py check
```

该操作可能影响 MagicDNS 和分流域名。不要直接改写自动生成的 resolv.conf。若原来接受 Tailscale DNS，可用 `sudo tailscale set --accept-dns=true` 恢复。

### 3. 规则如何生效

- 每个 DNS 地址分别匹配 UDP 和 TCP。仅处理指定接口上源端口 53、连接跟踪状态为 ESTABLISHED、方向为 REPLY 的包。
- `RETURN` 让包回到调用链，继续经过其余防火墙策略。工具不清空防火墙，不对外开放端口，不改 ACL、Peer Relay、软件源或反向路径过滤。
- 安装时立即执行一次，开机后由定时器每约 30 秒检查一次。只补缺失条目，重建链后可能短暂中断。若外部工具只改变规则顺序，需人工核实。Tailscale 升级更换后端后需重新排查。
- 工具写入 `/usr/local/sbin/ecs-ts-dns.py` 和 `/etc/systemd/system/ecs-ts-dns.{service,timer}`。旧版标记或文件内容冲突会阻止安装。服务为 oneshot，完成后 inactive 属正常现象。
- 失败时检查 `sudo journalctl -u ecs-ts-dns.service -n 30 --no-pager`。安装中途失败可能留下文件或部分规则，可使用同一版本卸载。

### 4. 杭州案例 · DNS 恢复后，Ubuntu 24.04 仍无法更新

这台实例随后出现了第二个故障。APT 已经把镜像域名解析为 `100.100.2.148`，但 TCP 80 端口连接超时。失败的索引包括 `noble`、`noble-updates`、`noble-backports` 和 **`noble-security`**。即使出现 `47 packages can be upgraded` 或 `Reading package lists... Done`，APT 也可能还在使用旧索引。

#### 先区分路由和回包过滤

```bash
getent ahostsv4 mirrors.cloud.aliyuncs.com
ip route get 100.100.2.148     # 换成你实际解析到的地址
sudo iptables -nvL ts-input --line-numbers
for base in http://mirrors.cloud.aliyuncs.com https://mirrors.aliyun.com; do
  curl -4 -fsS --connect-timeout 5 --max-time 12 -o /dev/null \
    -w '%{remote_ip} HTTP %{http_code}\n' "$base/ubuntu/dists/noble-security/InRelease"
done
sudo iptables -nvL ts-input --line-numbers
```

| 观察结果 | 如何判断 |
| --- | --- |
| 路由为 `dev tailscale0` | 该次查询选择了隧道出口，检查已接受的子网路由和策略路由 |
| 路由为 `eth0` 或 `ens3` | 出站走云网卡，仍需检查回包过滤、云网络策略和镜像服务 |
| 内网超时、公网 HTTPS 成功 | 可切换到公网镜像以恢复更新。仅凭地址重叠不能确认是 Tailscale 导致超时 |
| 两边都失败 | 先检查 DNS、公网出口、代理和 TLS 证书，暂缓换源 |

这次的镜像 IP 属于 `100.64.0.0/10`。上一节的 DNS 例外只处理源端口 53 的响应，无法解决镜像服务器的 HTTP 连接问题。无需为此放行整个地址段。

#### 切换到阿里云公网 HTTPS 镜像

适用于 Ubuntu 24.04 的标准 `/ubuntu` 仓库，需 Python 3.10+ 和 curl。仅遇到软件源问题可以直接从这里开始，无需安装 DNS 定时器。先确认允许使用公网流量，费用和流量额度取决于套餐。

```bash
# 预览涉及的文件，不写盘
python3 -I ubuntu_mirror.py check

# 探测公网基础源和安全源，备份后换源。请保留输出中的 Backup ID
sudo /usr/bin/python3 -I ubuntu_mirror.py apply

# 单独刷新索引，任一仓库获取错误均视为失败
sudo apt-get update --error-on=any
```

工具处理 `/etc/apt/sources.list` 和 `/etc/apt/sources.list.d/` 下的 `.list`、`.sources`。仅替换指向 `mirrors.cloud.aliyuncs.com/ubuntu` 的 HTTP 或 HTTPS 仓库地址，保留套件、组件、签名设置和注释。禁用的 deb822 段也会更新匹配的 URI，但不会启用该段。不改第三方域名、`ubuntu-ports`、Tailscale、SSH 或防火墙。遇到软链接请手工核对。

**验证标准**是更新命令退出码为 0，且原先启用的四个套件都能看到公网源的 Hit 或 Get，尤其要检查安全源。若输出还有 Failed to fetch，按具体仓库继续排查。脚本不安装或升级任何软件包。

```text
Hit:1 https://mirrors.aliyun.com/ubuntu noble InRelease
Hit:2 https://mirrors.aliyun.com/ubuntu noble-updates InRelease
Hit:3 https://mirrors.aliyun.com/ubuntu noble-backports InRelease
Hit:4 https://mirrors.aliyun.com/ubuntu noble-security InRelease
```

上面是示例，序号、语言和顺序可能不同。若遇到 APT 锁，用 `ps -p <PID> -o pid,etime,cmd` 查看占锁进程，等待结束后重试，不要删除锁文件。

#### 回滚 Ubuntu 软件源

备份位于 `/var/backups/ecs-ts-apt/<Backup ID>/`。脚本按文件原子替换，多文件操作中断时可使用本次备份恢复。若之后有人修改了配置，脚本会拒绝覆盖，请先手工比对。

```bash
sudo ls /var/backups/ecs-ts-apt/
sudo /usr/bin/python3 -I ubuntu_mirror.py restore 你的备份ID
sudo apt-get update --error-on=any
```

### 5. 北京案例 · Alibaba Cloud Linux 3 的 DNF 镜像

用真实的仓库索引做对照。以下路径适用于 Alibaba Cloud Linux 3 x86_64。

```bash
for base in http://mirrors.cloud.aliyuncs.com https://mirrors.aliyun.com; do
  curl -4 -fsS --connect-timeout 5 --max-time 12 -o /dev/null \
    -w '%{remote_ip} HTTP %{http_code}\n' "$base/alinux/3/os/x86_64/repodata/repomd.xml"
done
```

仅当内网失败、公网成功且允许公网流量时，备份受影响的源文件，将对应的 `http://mirrors.cloud.aliyuncs.com` 前缀改成 `https://mirrors.aliyun.com`。保留原路径、发行版及签名校验。公网访问可能计费。其他内网服务需分别检查。

| 系统 | 查找配置 | 验证 |
| --- | --- | --- |
| Alibaba Cloud Linux 3 | `grep -nF mirrors.cloud.aliyuncs.com /etc/yum.repos.d/*.repo` | `sudo dnf --refresh makecache` |

### 6. 卸载 DNS 维护服务

```bash
sudo /usr/bin/python3 -I /usr/local/sbin/ecs-ts-dns.py uninstall
```

使用安装时的网卡参数。该操作停止定时器并删除本工具的规则和文件，原来的 DNS 故障可能重现。手动改过的 DNS 偏好和软件源需分别恢复。此命令不卸载旧版脚本。

## 测试与参考

使用 Python 3.10+ 运行 `python3 -m unittest -v`。测试通过模拟路由、防火墙和 systemd 检查重复安装、缺失规则恢复、卸载及异常环境拦截。换源测试使用临时目录，覆盖两种格式、重复执行、恢复及后续编辑保护。发布前请在有备用控制台的测试实例上验证实际回包和重启后的行为。

- [阿里云 ECS 默认 DNS](https://help.aliyun.com/zh/ecs/how-do-i-customize-the-dns-settings-of-a-linux-instance)
- [Tailscale Linux 防火墙模式](https://tailscale.com/docs/reference/netfilter-modes)
- [Tailscale CGNAT 兼容选项及安全影响](https://tailscale.com/docs/reference/cgnat-interoperability)
- [阿里云 ECS DNS 故障讨论 #21249](https://github.com/tailscale/tailscale/issues/21249)
- [阿里云内网镜像与公网镜像](https://help.aliyun.com/zh/ecs/known-issues-of-public-images)
- [Ubuntu 24.04 apt-get 参数](https://manpages.ubuntu.com/manpages/noble/man8/apt-get.8.html)
- [阿里云 Ubuntu 镜像](https://developer.aliyun.com/mirror/ubuntu)
- [Noble 安全更新索引](https://mirrors.aliyun.com/ubuntu/dists/noble-security/)
