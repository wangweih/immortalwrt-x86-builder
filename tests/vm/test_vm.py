"""Host-side tests for the isolated firmware test harness."""
import gzip
import io
from pathlib import Path
import tempfile
import unittest

from vm import inflate_sparse, luci_reply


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
