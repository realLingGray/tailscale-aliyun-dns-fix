#!/usr/bin/env python3
"""Switch Alibaba Cloud Ubuntu archive URIs. Python 3.10+, Ubuntu 24.04."""
import argparse
from datetime import datetime, timezone
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path("/etc/apt")
BACKUPS = Path("/var/backups/ecs-ts-apt")
HOST = re.compile(rb"(?<!\S)https?://mirrors\.cloud\.aliyuncs\.com(?=/ubuntu/?(?:\s|$))", re.I)


def rewrite(data, deb822):
    out = []
    field = False
    for line in data.splitlines(keepends=True):
        if not line.lstrip().startswith(b"#"):
            if deb822:
                if not line.strip() or not line.startswith((b" ", b"\t")):
                    field = line.lower().startswith(b"uris:")
                active = field
            else:
                active = re.match(rb"^\s*deb(?:-src)?\s+", line) is not None
            if active:
                part, mark, comment = line.partition(b"#")
                line = HOST.sub(b"https://mirrors.aliyun.com", part) + mark + comment
        out.append(line)
    return b"".join(out)


def sources(base):
    folder = base / "sources.list.d"
    if folder.is_symlink():
        raise ValueError("Refusing symlink directory")
    for p in [base / "sources.list", *sorted(folder.glob("*.list")),
              *sorted(folder.glob("*.sources"))]:
        if p.is_symlink():
            raise ValueError(f"Refusing symlink: {p}")
        if p.is_file():
            yield p


def atomic(p, expected, content):
    if p.is_symlink() or p.read_bytes() != expected:
        raise ValueError(f"File changed, stopped: {p}")
    stat = p.stat()
    with tempfile.NamedTemporaryFile(dir=p.parent, delete=False) as f:
        tmp = Path(f.name)
    try:
        tmp.write_bytes(content)
        os.chown(tmp, stat.st_uid, stat.st_gid)
        shutil.copystat(p, tmp)
        os.utime(tmp, None)
        os.replace(tmp, p)
    finally:
        tmp.unlink(missing_ok=True)


def switch(action, stamp=None):
    entries = []
    if action == "restore":
        if not re.fullmatch(r"\d{8}T\d{12}Z", stamp or ""):
            raise ValueError("Pass the backup ID printed by apply")
        base = BACKUPS / stamp
        if not base.is_dir() or base.is_symlink() or (ROOT/"sources.list.d").is_symlink():
            raise ValueError("Check backup directory and source paths")
    else:
        base = ROOT
    for source in sources(base):
        original = source.read_bytes()
        new = rewrite(original, source.suffix == ".sources")
        if new == original:
            continue
        path = ROOT / source.relative_to(base)
        if action == "restore":
            if path.is_symlink() or path.read_bytes() not in (original, new):
                raise ValueError(f"Refusing to overwrite subsequent edits: {path}")
            if path.read_bytes() == original:
                continue
            original, new = new, original
        entries.append((path, original, new))
        print(path, flush=True)
    if not entries:
        print("No matching changes")
        return
    if action == "check":
        return
    if action == "apply":
        for suite in ("noble", "noble-security"):
            subprocess.run(["curl", "-4fsS", "--max-time", "15", "-o", "/dev/null",
                            f"https://mirrors.aliyun.com/ubuntu/dists/{suite}/InRelease"],
                           check=True)
        folder = BACKUPS / datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")
        folder.mkdir(parents=True, mode=0o700)
        for p, old, _ in entries:
            dst = folder / p.relative_to(ROOT)
            dst.parent.mkdir(exist_ok=True)
            dst.write_bytes(old)
        print("Backup ID:", folder.name, flush=True)
    for p, old, new in entries:
        atomic(p, old, new)
    print("Sources written. Run: sudo apt-get update --error-on=any")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("action", choices=["check", "apply", "restore"])
    cli.add_argument("backup_id", nargs="?")
    args = cli.parse_args()
    if args.action != "check" and os.geteuid() != 0:
        cli.error("Run with sudo")
    if (args.action == "restore") != bool(args.backup_id):
        cli.error("Supply the backup ID only for restore")
    try:
        switch(args.action, args.backup_id)
    except (ValueError, OSError, subprocess.CalledProcessError) as exc:
        cli.exit(1, f"{exc}\n")
