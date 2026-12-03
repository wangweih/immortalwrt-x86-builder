"""Exercise the iStore packaging hooks against a pinned upstream checkout."""
import os
from pathlib import Path
import subprocess
import sys
import unittest

UPSTREAM = os.environ.get("ISTORE_TEST_SOURCE")
HERE = Path(__file__).resolve().parent


@unittest.skipUnless(UPSTREAM, "set ISTORE_TEST_SOURCE to the extracted pinned archive")
class IStoreTests(unittest.TestCase):
    def setUp(self):
        self.original = (
            Path(UPSTREAM) / "luci/luci-app-store/root/bin/is-opkg"
        ).read_text()
        result = subprocess.run(
            [sys.executable, HERE / "patch_runtime.py"],
            input=self.original,
            text=True,
            capture_output=True,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.patched = result.stdout

    def test_apk_install_keeps_dependencies_out_of_world(self):
        function = self.patched.split("try_upgrade_depends() {\n", 1)[1].split("\n}", 1)[0]
        subprocess.run(
            ["bash", "-ec", "USE_APK=true\n"
             "do_install_in_mirrors() { exit 42; }\n"
             "try_upgrade_depends() {\n" + function + "\n}\n"
             "try_upgrade_depends app-meta-fixture"],
            check=True,
        )
        self.assertIn("opkg/info/$pkg.control", function)

    def test_apk_self_upgrade_stays_on_firmware_release(self):
        for action in ("check_self_upgrade()", "do_self_upgrade()"):
            function = self.patched.split(action + " {\n", 1)[1].split("\n}", 1)[0]
            sample = "USE_APK=true\nget_online_version() { exit 42; }\n"
            sample += action + " {\n" + function + "\n}\n" + action[:-2]
            result = subprocess.run(["bash", "-ec", sample], capture_output=True)
            if action.startswith("check_"):
                self.assertEqual((result.returncode, result.stdout), (0, b""))
            else:
                self.assertEqual(result.returncode, 1)

    def test_runtime_metadata_is_available_after_reboot(self):
        for target, relpath, expected, absent in (
            ("controller", "luasrc/controller/store.lua", '"/lib/apk/meta"', '"/tmp/run/istore-meta/meta"'),
            ("init", "root/etc/init.d/istore", "/proc/sys/kernel/random/uuid", "/sys/class/net/"),
        ):
            original = Path(UPSTREAM) / "luci/luci-app-store" / relpath
            result = subprocess.run(
                [sys.executable, HERE / "patch_runtime.py", target],
                input=original.read_text(),
                text=True,
                capture_output=True,
                check=True,
            )
            self.assertIn(expected, result.stdout)
            self.assertNotIn(absent, result.stdout)

    def test_store_key_stays_out_of_global_apk_trust(self):
        self.assertIn('apk --keys-dir "$key_dir" "$@"', self.patched)
        self.assertIn('/usr/share/istore/keys/istore.pem', self.patched)
        self.assertNotIn('cp -a ${IS_ROOT}/etc/istore.pem /etc/apk/keys', self.patched)
        self.assertNotIn('>> /etc/apk/arch', self.patched)


if __name__ == "__main__":
    unittest.main()
