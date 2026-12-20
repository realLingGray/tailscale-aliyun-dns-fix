#!/usr/bin/env bash
# Tailscale + Alibaba Cloud ECS | Bash 4.4+
set -Eeuo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C
umask 077
shopt -s nullglob
name=ecs-ts-dns-bash
tag=ecs-ts-dns-bash-v2
unit=/etc/systemd/system/$name
bin=/usr/local/sbin/$name
state=/var/lib/$name
backup=/var/backups/$name
dns=(100.100.2.136 100.100.2.138)
ipt=(iptables -w 5)
mirror=mirrors.cloud.aliyuncs.com
die() { echo "停止：$*" >&2; exit 1; }
ask() {
    local answer
    read -r -p "$1 [y/N] " answer || return 1
    [[ $answer == y || $answer == Y ]]
}
device() {
    ip -4 route get "$1" | awk 'NR==1 {for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}'
}
resolved() { timeout 8 getent ahostsv4 "$1" | awk 'NR==1{print $1} END{exit !NR}'; }
probe() { curl -4fsS --connect-timeout 4 --max-time 12 -o /dev/null "$1"; }
chain() { "${ipt[@]}" -S ts-input; }
legacy() {
    local svc
    for svc in aliyun-dns-fix ecs-ts-dns; do
        if [[ -e /etc/systemd/system/$svc.timer ]] || systemctl is-active --quiet "$svc.timer"; then
            echo "已检测到旧版 $svc.timer，请保留它，避免重复安装。"
            return 0
        fi
    done
    [[ $1 == *aliyun-dns-fix* || $1 == *ecs-ts-dns-v1* ]]
}
check() {
    local host d addr
    echo "系统：$ID  ${VERSION_ID:-unknown}"
    cat /etc/resolv.conf || :
    if command -v resolvectl >/dev/null; then resolvectl dns || :; fi
    for d in "${dns[@]}"; do ip -4 route get "$d" || :; done
    "${ipt[@]}" -nvL ts-input --line-numbers || :
    for host in "$mirror" mirrors.aliyun.com controlplane.tailscale.com; do
        if addr=$(resolved "$host"); then
            echo "$host -> $addr"
            ip -4 route get "$addr" || :
        else
            echo "解析失败或超时：$host"
        fi
    done
    "${ipt[@]}" -nvL ts-input --line-numbers || :
}
status() {
    local s
    for s in "$name" aliyun-dns-fix ecs-ts-dns; do
        echo "$s.timer"
        systemctl is-enabled "$s.timer" 2>/dev/null || :
        systemctl is-active "$s.timer" || :
    done
    "${ipt[@]}" -nvL ts-input --line-numbers || :
}
preflight() {
    local listing
    listing=$(chain) || die "找不到 iptables ts-input 链"
    if legacy "$listing"; then die "发现旧版，请使用菜单 5 查看状态"; fi
    grep -Eq '(^| )-s 100\.64\.0\.0/10 .*![ ]+-i tailscale0 .*-[j] DROP' <<<"$listing" ||
        die "未发现预期的 CGNAT DROP 规则"
    dev=$(device "${dns[0]}")
    [[ $dev =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,14}$ && $dev != tailscale* && $dev != lo &&
       $dev == "$(device "${dns[1]}")" ]] || die "请核对 DNS 路由，未找到一致的非隧道出口"
    echo "DNS 回包接口：$dev"
}
rules() {
    local op=$1 d proto rc
    local -a rule
    for d in "${dns[@]}"; do
        for proto in udp tcp; do
            rule=(-i "$dev" -s "$d/32" -p "$proto" --sport 53 -m conntrack
                  --ctstate ESTABLISHED --ctdir REPLY -m comment --comment "$tag" -j RETURN)
            if "${ipt[@]}" -C ts-input "${rule[@]}" 2>/dev/null; then
                if [[ $op == remove ]]; then "${ipt[@]}" -D ts-input "${rule[@]}"; fi
            else
                rc=$?
                [[ $rc == 1 ]] || die "iptables 检查失败"
                if [[ $op == add ]]; then "${ipt[@]}" -I ts-input 1 "${rule[@]}"; fi
            fi
        done
    done
}
maintain() {
    preflight
    [[ $dev == "$(cat "$state/device")" ]] || die "网卡已变更，请人工复核"
    rules add
}
install_dns() {
    preflight
    if [[ -f $state/device ]]; then
        systemctl start "$name.service"
        systemctl enable --now "$name.timer"
        return
    fi
    local f
    for f in "$bin" "$unit.service" "$unit.timer" "$state"; do
        [[ ! -e $f && ! -L $f ]] || die "文件已存在，请检查 $f"
    done
    echo "仅允许 $dev 上来自 ${dns[*]} 的已跟踪 DNS 回包。"
    ask "已确认使用这两个 DNS，且查询失败？安装开机维护服务？" || return 0
    mkdir -p /usr/local/sbin
    mkdir "$state"
    echo "$dev" > "$state/device"
    install -m 0755 -- "$0" "$bin"
    cat > "$unit.service" <<EOF
[Unit]
Description=Maintain tracked Aliyun DNS reply exceptions
After=tailscaled.service network-online.target

[Service]
Type=oneshot
ExecStart=/bin/bash $bin maintain
EOF
    cat > "$unit.timer" <<EOF
[Unit]
Description=Recheck Aliyun DNS rules
[Timer]
OnBootSec=10s
OnUnitActiveSec=30s
AccuracySec=1s
[Install]
WantedBy=timers.target
EOF
    chmod 644 "$unit.service" "$unit.timer"
    systemctl daemon-reload
    systemctl enable --now "$name.timer"
    systemctl start "$name.service"
    if command -v resolvectl >/dev/null; then resolvectl flush-caches || :; fi
    check
}
uninstall() {
    [[ -f $state/device ]] || die "未找到本版 DNS 服务。旧版不受影响"
    read -r dev < "$state/device"
    ask "移除本版定时器和 DNS 例外？DNS 可能再次中断" || return 0
    if [[ -f $unit.timer ]]; then systemctl disable --now "$name.timer"; fi
    if [[ -f $unit.service ]]; then systemctl stop "$name.service"; fi
    local listing
    listing=$("${ipt[@]}" -S)
    if grep -qx -- '-N ts-input' <<<"$listing"; then rules remove; fi
    rm -f -- "$unit.timer" "$unit.service" "$bin" "$state/device"
    rmdir "$state"
    systemctl daemon-reload
    echo "已卸载本版 DNS 服务。软件源如需恢复，使用菜单 7。"
}

# Only edit exact repository hosts and recognized archive paths.
rewrite() {
    local kind=$1
    awk -v kind="$kind" '
    /^[[:space:]]*[#;]/ {print; next}
    {
        if ($0 !~ /^[ \t]/ || $0 ~ /^[ \t]*$/) uri=(tolower($0) ~ /^uris:/)
        apt=(kind=="sources" && uri) || (kind=="list" && $0 ~ /^[ \t]*deb(-src)?[ \t]+/)
        rpm=(kind=="repo" && $0 ~ /^[ \t]*baseurl[ \t]*=/)
        if (apt || rpm) {
            p=index($0,"#")
            a=p ? substr($0,1,p-1) : $0
            b=p ? substr($0,p) : ""
            if (apt) {
                n=split(a,v,/[ \t]+/)
                for(i=1;i<=n;i++) {
                    if (v[i] ~ /^https?:\/\/mirrors\.cloud\.aliyuncs\.com\/(ubuntu|ubuntu-ports|debian|debian-security)\/?$/) {
                        # Replace the next matching archive URI, preserving whitespace.
                        if (match(a,/[ \t]https?:\/\/mirrors\.cloud\.aliyuncs\.com\/(ubuntu|ubuntu-ports|debian|debian-security)\/?([ \t]|$)/)) {
                            x=substr(a,RSTART,RLENGTH)
                            left=substr(a,1,RSTART-1)
                            right=substr(a,RSTART+RLENGTH)
                            sub(/https?:\/\/mirrors\.cloud\.aliyuncs\.com/,"https://mirrors.aliyun.com",x)
                            a=left x right
                        }
                    }
                }
            } else if (a ~ /^[ \t]*baseurl[ \t]*=[ \t]*https?:\/\/mirrors\.cloud\.aliyuncs\.com\/alinux\//)
                sub(/https?:\/\/mirrors\.cloud\.aliyuncs\.com/,"https://mirrors.aliyun.com",a)
            print a b
        } else print
    }' "$2"
}
plan() {
    local f
    local -a candidates
    changes=()
    case "$ID" in
        ubuntu|debian)
            [[ ! -L /etc/apt/sources.list.d ]] || die "源目录是符号链接"
            candidates=(/etc/apt/sources.list /etc/apt/sources.list.d/*.{list,sources})
            if [[ $ID == ubuntu ]]; then
                archive=ubuntu
                if [[ $(dpkg --print-architecture) != amd64 ]]; then archive=ubuntu-ports; fi
                url="$archive/dists/${VERSION_CODENAME:?}-security/InRelease"
            else
                url="debian/dists/${VERSION_CODENAME:?}/InRelease"
            fi ;;
        alinux)
            [[ $VERSION_ID == 3 && ! -L /etc/yum.repos.d ]] || die "仅支持 Alibaba Cloud Linux 3 常规目录"
            candidates=(/etc/yum.repos.d/*.repo)
            url="alinux/3/os/$(uname -m)/repodata/repomd.xml" ;;
        *) die "暂不支持 $ID 自动换源" ;;
    esac
    for f in "${candidates[@]}"; do
        [[ ! -L $f ]] || die "请手工处理符号链接 $f"
        [[ -f $f ]] || continue
        grep -qF "$mirror/" "$f" || continue
        [[ $(tail -c 1 "$f" | wc -l) -eq 1 ]] || die "文件缺少末尾换行，先手工检查：$f"
        rewrite "${f##*.}" "$f" > "$scratch/preview"
        if ! cmp -s "$scratch/preview" "$f" && grep -qF 'https://mirrors.aliyun.com/' "$scratch/preview"; then
            changes+=("$f")
            echo "候选文件：$f"
        fi
    done
}
replace_file() {
    local f=$1 content=$2 old=$3
    [[ -f $f && ! -L $f ]] && cmp -s "$old" "$f" || die "文件已变化：$f"
    pending=$(mktemp "${f}.ecs.XXXXXXXX")
    cp --preserve=all -- "$f" "$pending"
    cat "$content" > "$pending"
    mv -fT -- "$pending" "$f"
    pending=
}
refresh() {
    if [[ $ID == alinux ]]; then
        dnf --refresh --disablerepo='*' --enablerepo='alinux3-*' --setopt='alinux3-*.skip_if_unavailable=False' makecache
    else
        apt-get -o APT::Update::Error-Mode=any update
    fi
}
switch_mirror() {
    local f folder
    plan
    if (( ${#changes[@]} == 0 )); then echo "无匹配的内网源"; return 0; fi
    echo "探测样例：$url"
    if probe "http://$mirror/$url"; then
        echo "内网样例可用，建议保留。"
        if [[ ${1:-} == auto ]]; then return 0; fi
    else
        echo "内网样例不可用，请结合实际仓库判断。"
    fi
    probe "https://mirrors.aliyun.com/$url" || die "公网样例不可用，未修改"
    ask "将候选文件里的匹配地址改用公网 HTTPS？可能产生公网流量费" || return 0
    mkdir -p "$backup"
    folder=$(mktemp -d "$backup/$(date -u +%Y%m%dT%H%M%SZ)-XXXXXXXX")
    echo "备份目录：$folder"
    for f in "${changes[@]}"; do
        mkdir -p "$folder/before$(dirname "$f")" "$folder/after$(dirname "$f")"
        cp -p -- "$f" "$folder/before$f"
        rewrite "${f##*.}" "$folder/before$f" > "$folder/after$f"
    done
    for f in "${changes[@]}"; do replace_file "$f" "$folder/after$f" "$folder/before$f"; done
    echo "已换源，接下来刷新索引。刷新失败不会自动回滚，见菜单 7。"
    refresh
}
restore() {
    local id folder path f
    local -a targets=()
    [[ -d $backup ]] || die "没有本版备份"
    ls -1 "$backup"
    read -r -p '输入要恢复的备份目录名：' id
    [[ $id =~ ^[0-9]{8}T[0-9]{6}Z-[a-zA-Z0-9]{8}$ ]] || die "备份 ID 无效"
    folder=$backup/$id
    [[ -d $folder && ! -L $folder ]] || die "找不到该备份"
    for path in "$folder"/before/etc/{apt/sources.list,apt/sources.list.d/*.{list,sources},yum.repos.d/*.repo}; do
        [[ -f $path ]] || continue
        f=${path#"$folder/before"}
        [[ -f $f && ! -L $f && ! -L $(dirname "$f") ]] || die "路径变化：$f"
        if cmp -s "$path" "$f"; then continue; fi
        cmp -s "$folder/after$f" "$f" || die "发现后续修改，拒绝覆盖：$f"
        targets+=("$f")
        echo "待恢复：$f"
    done
    if (( ${#targets[@]} == 0 )); then echo "没有需要恢复的文件"; return 0; fi
    ask "恢复上述文件？" || return 0
    for f in "${targets[@]}"; do replace_file "$f" "$folder/before$f" "$folder/after$f"; done
    echo "已恢复。若内网仍不可用，刷新索引可能再次失败。"
    refresh
}
auto_fix() {
    check
    if ! resolved "$mirror" && ! resolved mirrors.aliyun.com; then
        install_dns
    fi
    resolved mirrors.aliyun.com || die "公网 DNS 仍未恢复。请检查上游 DNS 及 README 中的 DNS 接管说明"
    switch_mirror auto
}
main() {
    [[ $EUID == 0 ]] || die "请执行 sudo bash install.sh"
    source /etc/os-release
    scratch=$(mktemp -d /tmp/ecs-ts.XXXXXXXX)
    pending=
    trap 'if [[ -n $pending ]]; then rm -f -- "$pending"; fi; rm -f -- "$scratch/preview"; rmdir "$scratch"' EXIT
    local choice=${1:-menu}
    if [[ $choice == menu ]]; then
        cat <<'MENU'
Tailscale × 阿里云 ECS  |  v2.0
  1  检测路由、DNS 与防火墙
  2  安装 DNS 回包例外和自动维护
  3  备份并切换公网软件源
  4  自动检测并引导修复
  5  查看新旧服务状态
  6  卸载本版 DNS 维护服务
  7  恢复软件源备份
  0  退出
MENU
        read -r -p '请选择：' choice
    fi
    case $choice in
        1|check) check ;;
        2|dns) install_dns ;;
        3|mirror) switch_mirror ;;
        4|auto) auto_fix ;;
        5|status) status ;;
        6|uninstall) uninstall ;;
        7|restore) restore ;;
        maintain) maintain ;;
        0) exit 0 ;;
        *) die "未知选项" ;;
    esac
}
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
