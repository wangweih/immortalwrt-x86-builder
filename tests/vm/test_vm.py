"""Host-side tests for the isolated firmware test harness."""
import gzip
import io
from pathlib import Path
import tempfile
import unittest

from vm import inflate_sparse


class InflateSparse(unittest.TestCase):
    def test_reproduces_bytes_and_preserves_the_logical_tail(self):
        contents = bytes(16 * 1024 * 1024) + b'x' + bytes(16 * 1024 * 1024)
        with tempfile.TemporaryDirectory() as temporary:
            disk = Path(temporary, 'disk.raw')
            inflate_sparse(io.BytesIO(gzip.compress(contents)), disk)
            self.assertEqual(disk.read_bytes(), contents)
            if hasattr(disk.stat(), 'st_blocks'):
                self.assertLess(disk.stat().st_blocks * 512, len(contents))
