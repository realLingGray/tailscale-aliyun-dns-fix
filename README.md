# Tailscale × 阿里云 ECS · DNS 与软件源修复

在阿里云 Linux 服务器上排查两个连续但独立的故障：安装 Tailscale 后域名解析超时，以及 DNS 恢复后仍然连不上内网软件源。一个 Bash 文件就可以离线启动，无需 Python、Git 或在线安装器。

**已用旧版修好的服务器**：选 5 查看状态即可。旧版定时器仍在运行时，本版拒绝重复安装 DNS 规则。若只需处理软件源，可直接选 3。

## 快速开始

下载并检查 [install.sh](install.sh)，在目标 Linux 服务器执行：

```bash
sudo bash install.sh
```

菜单每次处理一项，完成后退出。首次使用建议选 **4**。检测会发起网络请求，每个写入步骤都需输入 `y`。直接回车默认跳过。

| 菜单 | 直接运行 | 功能 |
| --- | --- | --- |
| 1 | `sudo bash install.sh check` | 查看 DNS、路由、解析结果与丢包计数 |
| 2 | `sudo bash install.sh dns` | 确认后安装 DNS 例外及开机维护服务 |
| 3 | `sudo bash install.sh mirror` | 检查仓库、备份、切换 HTTPS 公网镜像并刷新索引 |
| 4 | `sudo bash install.sh auto` | 先检查 DNS，再判断是否需要换源 |
| 5 | `sudo bash install.sh status` | 查看新旧定时器和防火墙规则 |
| 6 | `sudo bash install.sh uninstall` | 移除本版 DNS 服务及例外，保留软件源 |
| 7 | `sudo bash install.sh restore` | 按备份 ID 恢复软件源并刷新索引 |
| 0 | — | 退出 |

辅助入口 `check.sh`、`fix-dns.sh`、`fix-mirror.sh`、`uninstall.sh` 依赖同目录下的 install.sh。只下载主文件就能使用全部功能。

### DNS 已经坏了，无法访问 GitHub

在联网电脑下载脚本。在文件所在目录打开 PowerShell，把下面的地址和用户名换成目标服务器的实际值，优先使用能直连的 IP。

```powershell
scp .\install.sh user@100.x.y.z:~/
ssh user@100.x.y.z
```

登录 Linux 后执行 `sudo bash ~/install.sh`。若 SSH 也不可用，改用云控制台。请保留备用登录通道，不要关闭当前 SSH 会话。不要通过管道直接执行未经检查的远程脚本。

## 环境与范围

- 目标系统包括 Ubuntu 24.04、Debian 12/13、Alibaba Cloud Linux 3。需要 Bash 4.4+、systemd、iproute2、getent、GNU coreutils、awk、grep 和常用系统工具。换源另需 curl、有效 CA 证书和 apt-get 或 dnf。
- DNS 修复要求 iptables 能看到 Tailscale 的 `ts-input` 链，且具有预期的 CGNAT 丢弃规则。支持 iptables-nft 兼容接口，不改原生 nftables 专用链。只针对阿里云默认 IPv4 DNS。
- 工具不重启 Tailscale，不改 ACL、Peer Relay、SSH、反向路径过滤或软件包签名策略。不会自动切换 MagicDNS 偏好。公网下载可能计入流量费用。
- 这是从实机排障步骤整理的 Bash 版。发布前应在有控制台的测试机验证，尤其是 Tailscale 重启、网卡变化和主机重启后的行为。

## 案例一 · DNS 查询超时

**症状**包括 Curl error (6)、Could not resolve host、多个域名解析超时。SSH 通过 IP 仍能登录。Ubuntu 的 127.0.0.53 是本地入口，可通过 `resolvectl dns` 确认上游。

阿里云默认 DNS 为 `100.100.2.136`、`100.100.2.138`，均处于 `100.64.0.0/10`。Tailscale 的防伪造规则可能丢弃从云网卡返回的响应：

```text
-A ts-input -s 100.64.0.0/10 ! -i tailscale0 -j DROP
```

系统路由正确也不能排除回包被过滤。先选 1，确认两台 DNS 的路由都走相同的云网卡，且确实使用这两个上游。有 dig 时可以直接验证：

```bash
sudo iptables -nvL ts-input --line-numbers
for dns in 100.100.2.136 100.100.2.138; do
    dig +time=2 +tries=1 @"$dns" mirrors.cloud.aliyuncs.com A
done
sudo iptables -nvL ts-input --line-numbers
```

计数包含其他流量。若直查成功而系统失败，优先排查 DNS 转发和分流。若使用自定义 DNS、出口节点或复杂策略路由，请先人工核对。**菜单 4** 仅当两个镜像域名均无法解析时才尝试引导安装。网卡由路由推断，用户须确认接口和上游。遇到旧版保护时，先检查其服务状态。

### 修复与验证

选 2 后，将四条例外放在 ts-input 顶部，限定网卡、两个 DNS 源地址、TCP/UDP 源端口 53、已建立连接及回复方向。RETURN 让响应继续接受调用链后面的检查。不会放行整个 CGNAT 网段。

```bash
sudo bash install.sh status
sudo journalctl -u ecs-ts-dns-bash.service -n 30 --no-pager
getent ahostsv4 mirrors.cloud.aliyuncs.com
getent ahostsv4 controlplane.tailscale.com
```

期望定时器为 enabled、active，查询返回地址，带 ecs-ts-dns-bash-v2 标记的规则在 DROP 前并有命中。缓存可能导致计数不变。服务是 oneshot，完成后 inactive 正常。

如果直查恢复但系统查询仍失败，且确认 Tailscale 正在接管 DNS，可先记下原偏好，再单独尝试：

```bash
sudo tailscale set --accept-dns=false
sudo bash install.sh check
```

这可能影响 MagicDNS 和分流域名。原来启用时，可用 `sudo tailscale set --accept-dns=true` 恢复。不要手工覆盖自动生成的 resolv.conf。

### 服务维护和卸载

- 脚本副本位于 `/usr/local/sbin/ecs-ts-dns-bash`，网卡记录位于 `/var/lib/ecs-ts-dns-bash/device`，服务及定时器位于 `/etc/systemd/system/ecs-ts-dns-bash.{service,timer}`。
- 每约 30 秒检查缺失条目，链重建后可能短暂中断。工具不会重新排列已存在的规则。网卡、规则顺序或防火墙后端变化后需重新检查。
- 选 6 会移除本版维护服务和匹配的规则，DNS 故障可能复现。旧版 aliyun-dns-fix.timer 和 ecs-ts-dns.timer 不会被移除。若已删除下载文件，可用 `sudo bash /usr/local/sbin/ecs-ts-dns-bash uninstall`。

## 案例二 · DNS 已恢复，但内网镜像连接超时

Ubuntu 24.04 案例中，APT 已解析出 `100.100.2.148`，但 TCP 80 超时。Alibaba Cloud Linux 3 上也可能出现 DNF Curl error (7)。DNS 例外不会放行 HTTP 回包。

```bash
getent ahostsv4 mirrors.cloud.aliyuncs.com
ip route get 100.100.2.148  # 请换成当前实际地址
for base in http://mirrors.cloud.aliyuncs.com https://mirrors.aliyun.com; do
    curl -4fsS --max-time 12 -o /dev/null -w '%{remote_ip} HTTP %{http_code}\\n' \
      "$base/ubuntu/dists/noble-security/InRelease"
done
```

若出口是 tailscale0，检查已接受的子网路由。若走 eth0 或 ens3，仍需检查回包过滤、云网络策略及镜像服务。地址重叠本身无法证明故障原因。两边都失败时先排查网络、证书和 DNS。

### 选 3 切换公网镜像

仅将匹配的内网地址换成 `https://mirrors.aliyun.com`。公网样例探测失败会停止。菜单 4 在内网样例正常时跳过换源。样例无法覆盖所有仓库，最终以索引刷新为准。

| 平台 | 检查范围 | 样例索引 |
| --- | --- | --- |
| Ubuntu | sources.list、sources.list.d 下 .list 和 .sources | 当前代号的安全更新 InRelease |
| Debian | 同上，支持 debian 与 debian-security | 当前代号的基础源 InRelease |
| Alibaba Cloud Linux 3 | /etc/yum.repos.d/*.repo 中的 alinux 路径 baseurl | 对应架构的 os 仓库 repomd.xml |

工具保留注释、套件、签名设置和其他域名。匹配的禁用仓库地址也会更换，但不会被启用。仅适配标准格式与 LF 换行，软链接和自定义源请手工核对。多文件逐一替换，发生中断时可按备份恢复。

### 确认更新完成

Ubuntu 或 Debian 可重复执行 `sudo apt-get -o APT::Update::Error-Mode=any update`。确认命令返回 0，原先启用的套件都能获取索引。Ubuntu Noble 尤其要检查 noble-security。看到 47 packages can be upgraded 或 Reading package lists... Done 仍可能在使用旧缓存。若有 Failed to fetch，继续检查对应仓库。

APT 遇到锁冲突，用 `ps -p <PID> -o pid,etime,cmd` 查看进程并等待。不要删除锁文件。DNF 自动验证仅覆盖 alinux3-*，可另运行 `sudo dnf --refresh makecache` 检查其他仓库。工具只更新索引，不升级软件包。

### 选 7 回滚

备份位于 `/var/backups/ecs-ts-dns-bash/<ID>/`。before 保存原内容，after 保存换源内容。选择对应 ID 恢复。检测到后续手动修改会停止，需人工比对。恢复后内网镜像仍可能超时。菜单 6 不删除这些备份。

## 测试和提交

```bash
for script in *.sh; do bash -n "$script"; done
bash test.sh
```

离线测试使用临时配置和模拟 iptables，不需要 sudo。仓库包含 [.github/workflows/check.yml](.github/workflows/check.yml)，提交后可在 Actions 查看结果。网页上传时请保留隐藏目录和 .gitattributes，README.md 与 install.sh 放在仓库根目录。

## 参考

- [Tailscale 防火墙模式](https://tailscale.com/docs/reference/netfilter-modes)
- [Tailscale CGNAT 兼容与安全影响](https://tailscale.com/docs/reference/cgnat-interoperability)
- [阿里云 DNS 故障讨论](https://github.com/tailscale/tailscale/issues/21249)
- [阿里云 ECS 默认 DNS](https://help.aliyun.com/zh/ecs/how-do-i-customize-the-dns-settings-of-a-linux-instance)
- [阿里云 Ubuntu 镜像](https://developer.aliyun.com/mirror/ubuntu)
- [Ubuntu apt-get 文档](https://manpages.ubuntu.com/manpages/noble/man8/apt-get.8.html)
