"""Run the actual installed LuCI view with an isolated form and RPC transport."""
import os
from pathlib import Path
import subprocess
import unittest


ROOT = os.environ.get('TAILSCALE_TEST_ROOT')
VIEW = 'www/luci-static/resources/view/tailscale.js'


@unittest.skipUnless(ROOT, 'set TAILSCALE_TEST_ROOT to the patched ImageBuilder rootfs')
class TailscaleViewTests(unittest.TestCase):
    def test_existing_daemon_options_do_not_mask_active_preferences(self):
        subprocess.run(['node', '-', str(Path(ROOT) / VIEW)], input=TEST, text=True, check=True)


TEST = r"""
const assert = require('node:assert/strict');
const source = require('node:fs').readFileSync(process.argv[2], 'utf8');
assert(!source.includes('initializeRegionMap();'));
assert(!source.includes('Allow LAN Access is enabled implicitly'));
const calls = [];
const exitChoices = [];
let values;
let prefs = {
    fw_mode: 'nftables', accept_routes: true, nosnat: true, disable_magic_dns: true,
    exit_node_id: 'peer', exit_node_allow_lan_access: false, ssh: false, shields_up: false,
    runwebclient: false, advertise_routes: ['192.0.2.0/24', '2001:db8::/64']
};
const status = { status: 'running', peers: {
    peer: { exit_node: true, exit_node_option: true, ip: '192.0.2.4', hostname: 'gateway' }
} };
const rpc = { declare: ({method}) => async data => {
    if (method === 'get_status') return status;
    if (method === 'get_settings') return prefs;
    if (method === 'get_subroutes') return {routes: []};
    calls.push([method, data]);
    return {success: true};
} };
const uci = { load: async () => {}, get: () => ({fw_mode:'nftables', port:'41641'}) };
class Form {
    constructor(data) {
        values = typeof data === 'string' ? uci.get() : data.settings;
        this.data = { get: () => values };
    }
    section() {
        return { tab() {}, taboption: (tab, type, name) => ({
            value(v) { if (name === 'exit_node') exitChoices.push(v); }
        }) };
    }
    render() {}
    async save() {}
}
String.prototype.format = function() { return String(this); };
const context = {
    view: {extend: v => v}, form: {Map: Form, JSONMap: Form}, rpc, uci,
    ui: {showModal() {}, hideModal() {}, addTimeLimitedNotification() {}, addNotification() {}},
    L: {resolveDefault: (result, fallback) => result.catch(() => fallback)},
    _: s => s, E: () => ({}), setTimeout() {}
};
const page = new Function(...Object.keys(context), source)(...Object.values(context));
(async () => {
    page.render(await page.load());
    assert.equal(values.accept_routes, '1');
    assert.equal(values.disable_magic_dns, '1');
    assert.equal(values.nosnat, '1');
    assert.equal(values.exit_node, '192.0.2.4');
    assert.equal(values.exit_node_allow_lan_access, '0');
    assert.deepEqual(values.advertise_routes, prefs.advertise_routes);
    await page.handleSaveApply();
    assert.deepEqual(calls, []);
    values.custom_login_AuthKey = 'ephemeral-test-value';
    values.shields_up = '1';
    await page.handleSaveApply();
    assert.deepEqual(calls, [['set_settings', {shields_up: '1'}]]);
    await page.handleSaveApply();
    assert.equal(calls.length, 1);
    values.advertise_routes = [];
    await page.handleSaveApply();
    assert.deepEqual(calls.pop(), ['set_settings', {advertise_routes: []}]);
    prefs.advertise_routes = ['0.0.0.0/0', '::/0', '192.0.2.0/24'];
    prefs.exit_node_id = '';
    status.peers = {};
    page.render(await page.load());
    assert.equal(values.advertise_exit_node, '1');
    assert.deepEqual(values.advertise_routes, ['192.0.2.0/24']);
    prefs.exit_node_ip = '192.0.2.10';
    prefs.advertise_routes = [];
    page.render(await page.load());
    assert.ok(exitChoices.includes('192.0.2.10'));
    await page.handleSaveApply();
    assert.equal(calls.length, 1);
    prefs = {};
    page.render(await page.load());
    values.accept_routes = '1';
    await page.handleSaveApply();
    assert.equal(calls.length, 1);
})().catch(e => { console.error(e); process.exitCode = 1; });
"""


if __name__ == '__main__':
    unittest.main()
