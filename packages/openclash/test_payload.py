import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SOURCE = os.environ.get("OPENCLASH_TEST_SOURCE")
HERE = Path(__file__).resolve().parent


@unittest.skipUnless(SOURCE, "set OPENCLASH_TEST_SOURCE to the pinned LuCI source")
class OpenClashTests(unittest.TestCase):
    def test_public_payload_omits_dashboards_and_unverified_compiled_data(self):
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp)
            subprocess.run(
                [sys.executable, HERE / "prepare_payload.py", SOURCE, target],
                check=True,
            )
            for relative in (
                "usr/share/openclash/ui",
                "etc/openclash/Country.mmdb",
                "etc/openclash/GeoSite.dat",
                "etc/openclash/rule_provider/oc-cn-domain.mrs",
            ):
                self.assertFalse((target / relative).exists(), relative)
            self.assertTrue((target / "usr/lib/lua/luci/controller/openclash.lua").is_file())
            self.assertTrue((target / "www/luci-static/resources/openclash/js/status.js").is_file())
            self.assertIn("option enable '0'", (target / "etc/config/openclash").read_text())
            self.assertNotIn(
                "openclash_download_dashboard.sh",
                (target / "etc/init.d/openclash").read_text(),
            )


if __name__ == "__main__":
    unittest.main()
