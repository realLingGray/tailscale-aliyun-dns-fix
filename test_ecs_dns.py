"""No root privileges or real firewall required."""
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
import ecs_dns as m


class Tests(unittest.TestCase):
    def setUp(self):
        self.chain = "-A ts-input -s 100.64.0.0/10 ! -i tailscale0 -j DROP"
        self.table = {("unrelated",)}
        self.dev = "eth0"

    def read(self, *cmd):
        if cmd[0] == "ip":
            return "via 172.16.0.1 dev " + self.dev
        if cmd[-1] == "-S":
            return "-N ts-input\n"
        return self.chain

    def change(self, *cmd):
        if "-I" in cmd:
            rule = cmd[cmd.index("-I")+3:]
            self.assertNotIn(rule, self.table)
            self.assertIn("REPLY", rule)
            self.assertIn("ESTABLISHED", rule)
            self.assertEqual(rule[-1], "RETURN")
            self.table.add(rule)
        elif "-D" in cmd:
            self.table.remove(cmd[cmd.index("-D")+2:])
        elif cmd[:2] == ("systemctl", "start"):
            m.apply("eth0")

    def test_install_repair_remove(self):
        with tempfile.TemporaryDirectory() as tmp, patch.multiple(
                m, output=self.read, run=self.change, UNITS=Path(tmp),
                SCRIPT=Path(tmp)/"script.py", exists=lambda r: tuple(r) in self.table
        ), patch.object(Path, "is_file", return_value=True):
            m.install("eth0")
            m.install("eth0")
            self.assertEqual(len(self.table), 5)
            self.table.remove(tuple(next(m.rules("eth0"))))
            m.apply("eth0")
            self.assertEqual(len(self.table), 5)
            m.uninstall("eth0")
            self.assertEqual(self.table, {("unrelated",)})
            self.assertFalse(list(Path(tmp).iterdir()))

    def test_guard(self):
        with patch.object(m, "output", self.read):
            for dev in ("ens3", "eth0\nInjected", "eth0;"):
                with self.assertRaises(ValueError):
                    m.preflight(dev)
            self.chain += "\n-A ts-input -m comment --comment aliyun-dns-fix"
            with self.assertRaises(ValueError):
                m.preflight("eth0")
            self.chain = ""
            with self.assertRaises(ValueError):
                m.preflight("eth0")


if __name__ == "__main__":
    unittest.main()
