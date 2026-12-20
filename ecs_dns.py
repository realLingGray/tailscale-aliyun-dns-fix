#!/usr/bin/env python3
"""Maintain narrow DNS reply exceptions for Alibaba Cloud ECS and Tailscale."""
import argparse
import os
from pathlib import Path
import re
import subprocess
import sys

DNS = ("100.100.2.136", "100.100.2.138")
TAG = "ecs-ts-dns-v1"
BASE = "ecs-ts-dns"
SCRIPT = Path("/usr/local/sbin/ecs-ts-dns.py")
UNITS = Path("/etc/systemd/system")
IPT = ["iptables", "-w", "5"]
MARK = "# Managed by ecs-ts-dns v1"
TIMER = MARK + """
[Unit]
Description=Recheck ECS DNS exceptions

[Timer]
OnBootSec=10s
OnUnitActiveSec=30s
AccuracySec=1s

[Install]
WantedBy=timers.target
"""


def run(*args):
    subprocess.run(args, check=True)


def output(*args):
    return subprocess.check_output(args, universal_newlines=True)


def rules(dev):
    for ip in DNS:
        for proto in ("udp", "tcp"):
            yield ["-i", dev, "-s", ip + "/32", "-p", proto, "--sport", "53",
                   "-m", "conntrack", "--ctstate", "ESTABLISHED", "--ctdir", "REPLY",
                   "-m", "comment", "--comment", TAG, "-j", "RETURN"]


def preflight(dev):
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]{0,14}", dev):
        raise ValueError("Invalid interface")
    for ip in DNS:
        route = output("ip", "-4", "route", "get", ip).split()
        if "dev" not in route or route[route.index("dev")+1] != dev:
            raise ValueError("Unexpected route to " + ip)
    chain = output(*IPT, "-S", "ts-input")
    if not any("-s 100.64.0.0/10" in line and "-j DROP" in line
               and "! -i tailscale0" in line for line in chain.splitlines()):
        raise ValueError("Expected ts-input DROP missing; inspect firewall backend")
    if "aliyun-dns-fix" in chain:
        raise ValueError("Earlier aliyun-dns-fix detected; do not stack fixes")


def exists(rule):
    status = subprocess.call(IPT + ["-C", "ts-input"] + rule)
    if status not in (0, 1):
        raise RuntimeError("iptables check failed")
    return status == 0


def apply(dev):
    preflight(dev)
    for rule in rules(dev):
        if not exists(rule):
            run(*IPT, "-I", "ts-input", "1", *rule)


def service(dev):
    return MARK + """
[Unit]
Description=Allow tracked ECS DNS replies through ts-input
After=tailscaled.service network-online.target

[Service]
Type=oneshot
ExecStart=/usr/bin/python3 -I {} apply --interface {}
""".format(SCRIPT, dev)


def install(dev):
    preflight(dev)
    if not Path("/usr/bin/python3").is_file():
        raise ValueError("Need /usr/bin/python3")
    src = Path(__file__).read_bytes()
    files = [(SCRIPT, src), (UNITS / (BASE + ".service"), service(dev).encode()),
             (UNITS / (BASE + ".timer"), TIMER.encode())]
    for path, data in files:
        if path.is_symlink() or (path.exists() and path.read_bytes() != data):
            raise ValueError("Existing file differs; inspect before replacing " + str(path))
    SCRIPT.parent.mkdir(parents=True, exist_ok=True)
    for path, data in files:
        if not path.exists():
            with path.open("xb") as f:
                f.write(data)
            path.chmod(0o644)
    run("systemctl", "daemon-reload")
    run("systemctl", "start", BASE + ".service")
    run("systemctl", "enable", "--now", BASE + ".timer")


def uninstall(dev):
    files = [(SCRIPT, Path(__file__).read_bytes()),
             (UNITS / (BASE + ".service"), service(dev).encode()),
             (UNITS / (BASE + ".timer"), TIMER.encode())]
    for path, data in files:
        if path.is_symlink() or (path.exists() and path.read_bytes() != data):
            raise ValueError("Check version and --interface before deleting " + str(path))
    if files[2][0].exists():
        run("systemctl", "disable", "--now", BASE + ".timer")
    if files[1][0].exists():
        run("systemctl", "stop", BASE + ".service")
    if "-N ts-input" in output(*IPT, "-S").splitlines():
        for rule in rules(dev):
            if exists(rule):
                run(*IPT, "-D", "ts-input", *rule)
    for path, _ in files:
        if path.exists():
            path.unlink()
    run("systemctl", "daemon-reload")


def check(dev):
    for ip in DNS:
        run("ip", "-4", "route", "get", ip)
    run(*IPT, "-nvL", "ts-input", "--line-numbers")
    failed = False
    for host in ("mirrors.cloud.aliyuncs.com", "controlplane.tailscale.com"):
        try:
            result = subprocess.check_output(["getent", "ahostsv4", host],
                                             timeout=8, universal_newlines=True)
            print(host, result.split()[0], flush=True)
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired, IndexError):
            print(host, "FAILED", flush=True)
            failed = True
    run(*IPT, "-nvL", "ts-input", "--line-numbers")
    if failed:
        raise RuntimeError("DNS check failed")


if __name__ == "__main__":
    actions = dict(check=check, apply=apply, install=install, uninstall=uninstall)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=actions)
    parser.add_argument("--interface", default="eth0")
    args = parser.parse_args()
    if os.geteuid() != 0:
        sys.exit("Run with sudo")
    try:
        actions[args.action](args.interface)
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
        sys.exit(str(exc))
