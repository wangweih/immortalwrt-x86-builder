import importlib.util
import json
from pathlib import Path
from tempfile import TemporaryDirectory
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


    def test_package_ledger_uses_package_identity_from_signed_install(self):
        with TemporaryDirectory() as work:
            directory = Path(work)
            inventory = directory / 'packages.json'
            inventory.write_text(json.dumps([{'name': 'dnsmasq-full', 'version': '2.92-r1', 'license': 'GPL-2.0-only'}]))
            exceptions = directory / 'licenses.json'
            exceptions.write_text('{}')
            database = directory / 'installed'
            database.write_text('C:Q2abc123\nP:dnsmasq-full\nV:2.92-r1\nF:etc\nR:dnsmasq.conf\n\n')
            result = release.audit_packages(inventory, exceptions, database)
            self.assertEqual(result[0]['apk-package-id'], 'Q2abc123')
            database.write_text('P:dnsmasq-full\nV:2.92-r1\n\n')
            with self.assertRaisesRegex(ValueError, 'package identity missing'):
                release.audit_packages(inventory, exceptions, database)

    def test_image_audit_rejects_bundled_dashboard(self):
        with TemporaryDirectory() as work:
            asset = Path(work) / 'usr/share/openclash/ui/metacubexd/asset.js'
            asset.parent.mkdir(parents=True)
            asset.write_text('Compiled dashboard bundle')
            with self.assertRaisesRegex(ValueError, 'unexpected image file'):
                release.audit_image(work)

    def test_rpcd_shadow_reference_is_not_a_preset_password(self):
        with TemporaryDirectory() as work:
            tree = Path(work)
            config = tree / 'etc/config/rpcd'
            config.parent.mkdir(parents=True)
            (tree / 'etc/shadow').write_text('root::0:0:99999:7:::\n')
            bind = "option username 'root'\n"
            config.write_text(bind + "option password '$p$root'\n")
            release.audit_image(tree)
            config.write_text(bind + "option password 'fixture-secret'\n")
            with self.assertRaisesRegex(ValueError, 'possible private value in etc/config/rpcd'):
                release.audit_image(tree)

if __name__ == "__main__":
    unittest.main()
