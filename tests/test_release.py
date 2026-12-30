import importlib.util
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

spec = importlib.util.spec_from_file_location("release", Path(__file__).parents[1] / "scripts/release.py")
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)


class ReleaseSourceTests(unittest.TestCase):
    index = '<a href="25.12.9/"><a href="25.12.10/"><a href="25.12.11-rc1/"><a href="26.01.0/">'

    def test_latest_x86_skips_only_unpublished_target(self):
        root = 'https://downloads.immortalwrt.org/releases/'
        routes = {
            root + '25.12.10/targets/x86/64/sha256sums': 404,
            root + '25.12.10/targets/x86/64/': 404,
            root + '25.12.9/targets/x86/64/sha256sums': 200,
        }
        self.assertEqual(release.latest_x86(self.index, '25.12', routes.__getitem__), '25.12.9')
        routes[root + '25.12.10/targets/x86/64/sha256sums'] = 200
        self.assertEqual(release.latest_x86(self.index, '25.12', routes.__getitem__), '25.12.10')

    def test_release_refuses_older_upstream_before_publishing(self):
        tags = ['enhanced-25.12.10-012345abcdef', 'enhanced-25.12.9-123456abcdef', 'misc']
        for version in ('25.12.9', '25.11.15', '24.12.20'):
            with self.assertRaisesRegex(ValueError, 'downgrade'):
                release.check_version(version, tags)
        for version in ('25.12.10', '25.12.11', '26.01.0'):
            release.check_version(version, tags)
        release.check_version('25.12.1', [])

    def test_latest_x86_stops_on_incomplete_or_unreachable_target(self):
        for checksums, directory in [(404, 200), (404, 503), (403, 404), (500, 404)]:
            def probe(url):
                if '25.12.9/' in url:
                    self.fail('must not downgrade on errors')
                return directory if url.endswith('/') else checksums
            with self.subTest(checksums=checksums, directory=directory), self.assertRaises(ValueError):
                release.latest_x86(self.index, '25.12', probe)
        with self.assertRaises(ValueError):
            release.latest_x86(self.index, '25.12', lambda url: 404)

    def audit_feed_package(self, name, version, origin, label=''):
        policy = Path(__file__).parents[1] / 'config/license-exceptions.json'
        with TemporaryDirectory() as work:
            inventory = Path(work) / 'packages.json'
            inventory.write_text(json.dumps([{
                'name': name, 'version': version, 'origin': origin, 'license': label,
            }]))
            database = Path(work) / 'installed'
            database.write_text(f'C:Q2abc123\nP:{name}\nV:{version}\n\n')
            return release.audit_packages(inventory, policy, database)[0]

    def test_reviewed_feed_origins_keep_the_original_apk_metadata(self):
        for origin in ('feeds/packages/net/etherwake', 'feeds/packages/feeds/packages/net/etherwake'):
            with self.subTest(origin=origin):
                package = self.audit_feed_package('etherwake', '1.09-r5', origin)
                self.assertEqual(package['reviewed-license'], 'GPL-2.0-or-later')
                self.assertEqual(package['origin'], origin)

    def test_transitive_dependencies_cannot_reintroduce_retired_components(self):
        for name in ('kmod-br-netfilter', 'dockerd', 'mwan3', 'nlbwmon', 'unbound-daemon',
                     'https-dns-proxy', 'adguardhome', 'filebrowser', 'luci-app-openvpn',
                     'luci-i18n-mwan3-zh-cn'):
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, 'excluded package'):
                self.audit_feed_package(name, '1-r1', 'feeds/packages/net/' + name, 'MIT')

    def test_shared_network_dependencies_remain_eligible(self):
        for name in ('dnsmasq-full', 'kmod-nft-fullcone', 'kmod-nf-conntrack-netlink',
                     'smartdns', 'pbr', 'kmod-tun', 'kmod-wireguard', 'luci-app-filemanager'):
            with self.subTest(name=name):
                pkg = self.audit_feed_package(name, '1-r1', 'feeds/packages/net/' + name, 'MIT')
                self.assertEqual(pkg['name'], name)

    def test_rtp2httpd_reviews_point_to_the_corresponding_source_revision(self):
        for name in ('luci-app-rtp2httpd', 'luci-i18n-rtp2httpd-zh-cn'):
            for version, prefix, commit in (
                ('26.298.29275~c84adb9', 'feeds/luci/feeds/luci', 'c84adb975e207ae8b14982191838ec6218d632cd'),
                ('26.358.08250~5dac2a4', 'feeds/luci', '5dac2a419ba34bf1c300a7aa54e0afc09489515d'),
            ):
                with self.subTest(name=name, version=version):
                    origin = f'{prefix}/applications/luci-app-rtp2httpd'
                    package = self.audit_feed_package(name, version, origin)
                    self.assertEqual(package['reviewed-license'], 'Apache-2.0')
                    self.assertEqual(package['reviewed-source'],
                                     f'https://github.com/immortalwrt/luci/tree/{commit}/applications/luci-app-rtp2httpd')

    def test_feed_reviews_reject_unreviewed_versions_labels_and_origins(self):
        for version, origin, label in (
            ('1.09-r6', 'feeds/packages/net/etherwake', ''),
            ('1.09-r5', 'feeds/packages/net/etherwake', 'Proprietary'),
            ('1.09-r5', 'feeds/luci/feeds/packages/net/etherwake', ''),
            ('1.09-r5', 'feeds/packages/net/other', ''),
            ('1.09-r5', 'feeds/packages/feeds/packages/feeds/packages/net/etherwake', ''),
        ):
            with self.subTest(version=version, origin=origin, label=label):
                with self.assertRaisesRegex(ValueError, 'unreviewed license metadata'):
                    self.audit_feed_package('etherwake', version, origin, label)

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

    def test_public_image_rejects_mesh_credentials_and_migration_state(self):
        for name in ('etc/tailscale/tailscaled.state', 'etc/tailscale/profiles/other',
                     'etc/public-enhanced-services', 'var/lib/tailscale/tailscaled.state',
                     'lib/upgrade/keep.d/public-enhanced-services', 'etc/init.d/hs-pair',
                     'etc/rc.d/S78hs-pair', 'etc/hotplug.d/iface/97-hs-udp-gro',
                     'etc/hotplug.d/iface/98-zt-wan-guard', 'etc/zt-wan-guard/site',
                     'etc/zt-wan-guard/watch', 'etc/nftables.d/71-hs-disco.nft'):
            with self.subTest(name=name), TemporaryDirectory() as work:
                artifact = Path(work, name)
                artifact.parent.mkdir(parents=True)
                artifact.write_text('synthetic node state')
                with self.assertRaisesRegex(ValueError, 'unexpected image file'):
                    release.audit_image(work)
        self.assertIsNotNone(release.sensitive(b"option authkey 'fixture'"))
        self.assertIsNotNone(release.sensitive(b"option loginserver_authkey 'fixture'"))
        self.assertIsNotNone(release.sensitive(b"option custom_login_AuthKey 'abcd1234'"))
        self.assertIsNotNone(release.sensitive(b"export KEY=tskey-auth-abcdefghij-1234567890"))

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
