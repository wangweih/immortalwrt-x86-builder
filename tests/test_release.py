import importlib.util
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location("release", Path(__file__).parents[1] / "scripts/release.py")
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)


class ReleaseSourceTests(unittest.TestCase):
    def test_selects_numerically_latest_stable_patch_in_tracking_series(self):
        html = ''.join(f'<a href="{v}/">download</a>' for v in [
            '25.12-SNAPSHOT', '25.12.1', '25.12.9', '25.12.10',
            '25.12.11-rc1', '26.01.1',
        ])
        self.assertEqual(release.latest_stable(html, '25.12'), '25.12.10')

    def test_missing_release_is_an_error(self):
        with self.assertRaises(ValueError):
            release.latest_stable('<a href="25.12-SNAPSHOT/">SNAPSHOT</a>', '25.12')

    def test_digest_depends_on_inputs_not_index_order(self):
        self.assertEqual(release.build_id({'a': 1, 'b': 2}), release.build_id({'b': 2, 'a': 1}))
        self.assertNotEqual(release.build_id({'a': 1}), release.build_id({'a': 2}))

    def test_lan_markers_and_credentials(self):
        self.assertIsNone(release.sensitive(b"option ipaddr '192.168.1.1'\n"))
        self.assertIsNotNone(release.sensitive(b"option password 'generated-test-value'\n"))
        self.assertIsNotNone(release.sensitive(b'-----BEGIN RSA PRIVATE KEY-----'))


if __name__ == "__main__":
    unittest.main()
