import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
import ubuntu_mirror as m


class MirrorTests(unittest.TestCase):
    def test_formats(self):
        uri = b"http://mirrors.cloud.aliyuncs.com/ubuntu"
        for data, fmt in [(b"deb [arch=amd64] "+uri+b" noble main\n", False),
                          (b"URIs:\n "+uri+b"/\nSigned-By: /keys/key.gpg\n", True)]:
            updated = m.rewrite(data, fmt)
            self.assertEqual(updated, data.replace(uri, b"https://mirrors.aliyun.com/ubuntu"))
            self.assertEqual(updated, m.rewrite(updated, fmt))
        for line in [b"# deb "+uri, b"deb "+uri+b"-ports noble main",
                     b"deb "+uri.replace(b".com/", b".com.example/"), b"deb https://other/ # "+uri]:
            self.assertEqual(m.rewrite(line, False), line)

    def test_roundtrip(self):
        with tempfile.TemporaryDirectory() as tmp, patch.multiple(
            m, ROOT=Path(tmp)/"apt", BACKUPS=Path(tmp)/"backups"
        ), patch.object(m.subprocess, "run"), patch.object(m.os, "chown", create=True):
            folder = m.ROOT / "sources.list.d"
            folder.mkdir(parents=True)
            p = folder / "ubuntu.sources"
            old = b"URIs: https://mirrors.cloud.aliyuncs.com/ubuntu/\nSuites: noble noble-security\n"
            p.write_bytes(old)
            m.switch("check")
            self.assertEqual(p.read_bytes(), old)
            m.switch("apply")
            stamp = next(m.BACKUPS.iterdir()).name
            current = p.read_bytes()
            self.assertNotEqual(current, old)
            m.switch("apply")
            self.assertEqual(len(list(m.BACKUPS.iterdir())), 1)
            p.write_bytes(current + b"# later edit\n")
            with self.assertRaises(ValueError):
                m.switch("restore", stamp)
            p.write_bytes(current)
            m.switch("restore", stamp)
            self.assertEqual(p.read_bytes(), old)
