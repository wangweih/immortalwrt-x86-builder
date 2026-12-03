"""Host-side tests for the isolated firmware test harness."""
import gzip
import io
from pathlib import Path
import tempfile
import unittest
from uuid import UUID

from vm import console_state, inflate_sparse, luci_reply, ptgen_guids, upgrade_dispatched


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


class PtgenIdentities(unittest.TestCase):
    def test_disk_and_present_partitions_share_the_ptgen_prefix(self):
        table = """
Number  Start (sector)    End (sector)  Size       Code  Name
   1             512           33279   16.0 MiB    EF00  EFI System
   2           33792         8422399   4.0 GiB     8300  Linux filesystem
 128              34             511   239.0 KiB   EF02  BIOS boot partition
"""
        guids = ptgen_guids(table, UUID("fb094072-3321-4569-b965-0e3d61b086d7"))
        self.assertEqual(guids, {
            0: "fb094072-3321-4569-b965-0e3d61b08600",
            1: "fb094072-3321-4569-b965-0e3d61b08601",
            2: "fb094072-3321-4569-b965-0e3d61b08602",
            128: "fb094072-3321-4569-b965-0e3d61b08680",
        })


class UpgradeDispatch(unittest.TestCase):
    def test_procd_disconnect_after_dispatch_continues_to_the_reboot_assertions(self):
        self.assertTrue(upgrade_dispatched(1, 'Commencing upgrade. Closing all shell sessions.', 'Command failed: Connection failed'))

    def test_early_connection_error_is_a_failed_dispatch(self):
        self.assertFalse(upgrade_dispatched(1, '', 'Command failed: Connection failed'))
