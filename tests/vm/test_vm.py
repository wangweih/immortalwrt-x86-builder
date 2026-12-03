"""Host-side tests for the isolated firmware test harness."""
import gzip
import io
from pathlib import Path
import tempfile
import unittest

from vm import console_state, inflate_sparse, luci_reply


class InflateSparse(unittest.TestCase):
    def test_reproduces_bytes_and_preserves_the_logical_tail(self):
        contents = bytes(16 * 1024 * 1024) + b'x' + bytes(16 * 1024 * 1024)
        with tempfile.TemporaryDirectory() as temporary:
            disk = Path(temporary, 'disk.raw')
            inflate_sparse(io.BytesIO(gzip.compress(contents)), disk)
            self.assertEqual(disk.read_bytes(), contents)
            if hasattr(disk.stat(), 'st_blocks'):
                self.assertLess(disk.stat().st_blocks * 512, len(contents))


class LuCILogin(unittest.TestCase):
    def test_authentication_required_is_a_functional_login_page(self):
        page = "HTTP/1.1 403 Forbidden\nx-luci-login-required: yes\n\nLuCI login\n403"
        self.assertTrue(luci_reply(page, "luci"))

    def test_unrelated_forbidden_response_does_not_pass(self):
        page = "HTTP/1.1 403 Forbidden\n\nLuCI unavailable\n403"
        self.assertFalse(luci_reply(page, "luci"))


class SerialConsole(unittest.TestCase):
    def test_grub_prompt_does_not_activate_a_serial_shell(self):
        transcript = b"\x1b[31;04Hgrub> \r\nerror: linux.mod not found\r\n> "
        self.assertEqual(console_state(transcript), "booting")

    def test_linux_askfirst_can_be_activated_with_enter(self):
        transcript = b"\r\nPlease press Enter to activate this console.\r\n"
        self.assertEqual(console_state(transcript), "activate")

    def test_root_shell_takes_priority_over_previous_askfirst(self):
        transcript = (
            b"Please press Enter to activate this console.\r\n"
            b"\x1b[32mroot@ImmortalWrt:~# \x1b[0m"
        )
        self.assertEqual(console_state(transcript), "shell")
