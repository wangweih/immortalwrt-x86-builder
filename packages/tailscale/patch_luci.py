"""Adapt ImmortalWrt's Apache-2.0 luci-app-tailscale-community (c84adb9)."""
from pathlib import Path
import sys


def replace_block(source, start, end, replacement):
    if source.count(start) != 1 or source.count(end) != 1:
        raise ValueError(f'unsupported Tailscale LuCI layout at {start!r}')
    first = source.index(start)
    last = source.index(end, first)
    return source[:first] + replacement + source[last:]


# Use only the active profile. Never return the raw preferences, a login key
# or the contents of tailscaled.state over ubus.
RPC = r"""
methods.get_settings = {
    call: function() {
        let result = exec('tailscale debug prefs 2>/dev/null');
        if (result.code != 0) return {};
        try {
            let p = json(join('', result.stdout));
            if (type(p.RouteAll) != 'bool' || type(p.CorpDNS) != 'bool') return {};
            uci.load('tailscale');
            return {
                fw_mode: uci.get('tailscale', 'settings', 'fw_mode') || 'nftables',
                accept_routes: p.RouteAll, disable_magic_dns: !p.CorpDNS,
                advertise_routes: p.AdvertiseRoutes || [],
                exit_node_id: p.ExitNodeID || '', exit_node_ip: p.ExitNodeIP || '',
                exit_node_allow_lan_access: !!p.ExitNodeAllowLANAccess,
                ssh: !!p.RunSSH, shields_up: !!p.ShieldsUp,
                runwebclient: !!p.RunWebClient, nosnat: !!p.NoSNAT
            };
        } catch (e) { return {}; }
    }
};

methods.set_settings = {
    args: { form_data: {} },
    call: function(request) {
        let data = request.args.form_data;
        let flags = {
            accept_routes: 'accept-routes', advertise_exit_node: 'advertise-exit-node',
            exit_node_allow_lan_access: 'exit-node-allow-lan-access',
            ssh: 'ssh', shields_up: 'shields-up', runwebclient: 'webclient',
            disable_magic_dns: 'accept-dns', nosnat: 'snat-subnet-routes'
        };
        let args = [];
        for (let key in flags) {
            if (data[key] == null) continue;
            if (data[key] !== '0' && data[key] !== '1') return { error: 'Invalid flag' };
            let invert = (key == 'disable_magic_dns' || key == 'nosnat');
            push(args, '--' + flags[key] + '=' + ((data[key] == '1') != invert));
        }
        if (data.advertise_routes != null) {
            if (type(data.advertise_routes) != 'array') return { error: 'Invalid route list' };
            push(args, '--advertise-routes=' + shell_quote(join(',', data.advertise_routes)));
        }
        if (data.exit_node != null)
            push(args, '--exit-node=' + shell_quote(data.exit_node));
        if (data.fw_mode != null && data.fw_mode != 'iptables' && data.fw_mode != 'nftables')
            return { error: 'Invalid firewall mode' };
        if (length(args) && exec('tailscale set ' + join(' ', args)).code != 0)
            return { error: 'Tailscale could not apply these settings' };
        if (data.fw_mode != null) {
            uci.load('tailscale');
            uci.set('tailscale', 'settings', 'fw_mode', data.fw_mode);
            if (!uci.commit('tailscale')) return { error: 'Unable to save firewall mode' };
        }
        return { success: true };
    }
};

"""


# JSONMap keeps the form separate from daemon UCI and unrelated pending
# LuCI edits. Only deltas go to tailscale set. A failed read has no defaults
# that could silently clear existing routing or DNS choices on save.
VIEW = r"""
let original;
return view.extend({
    load() {
        return Promise.all([
            L.resolveDefault(callGetStatus(), {}),
            L.resolveDefault(callGetSettings(), {}),
            L.resolveDefault(callGetSubroutes(), {routes: []})
        ]);
    },
    render([status, settings, subroutes_obj]) {
        const subroutes = subroutes_obj.routes || [];
        const routes = settings.advertise_routes || [];
        const exit = status.peers?.[settings.exit_node_id];
        const values = {
            fw_mode: settings.fw_mode || 'nftables',
            exit_node: exit?.ip?.split('<br>')[0] || settings.exit_node_ip || '',
            advertise_routes: routes.filter(route => route !== '0.0.0.0/0' && route !== '::/0'),
            advertise_exit_node: routes.includes('0.0.0.0/0') && routes.includes('::/0') ? '1' : '0'
        };
        for (const key of ['accept_routes', 'exit_node_allow_lan_access', 'ssh', 'shields_up',
                           'runwebclient', 'nosnat', 'disable_magic_dns'])
            values[key] = settings[key] ? '1' : '0';
        original = status.status === 'running' && typeof settings.accept_routes === 'boolean'
            ? JSON.parse(JSON.stringify(values)) : null;
        let s;
        map = new form.JSONMap({settings: values},
"""


SAVE = r"""
handleSaveApply() {
    if (!original) {
        ui.addNotification(null, E('p', _('Refresh this page after starting and signing in to Tailscale.')), 'warning');
        return Promise.resolve();
    }
    return map.save().then(async function() {
        const values = map.data.get('json', 'settings');
        const changes = {};
        for (const key of Object.keys(original)) {
            const value = values[key] ?? (key === 'advertise_routes' ? [] : '');
            if (JSON.stringify(value) !== JSON.stringify(original[key]))
                changes[key] = value;
        }
        if (Object.keys(changes).length === 0) return;
        const response = await callSetSettings(changes);
        if (!response.success) throw new Error(response.error);
        Object.assign(original, JSON.parse(JSON.stringify(changes)));
        ui.addTimeLimitedNotification(null, [E('p', _('Tailscale settings applied successfully.'))], 5000, 'info');
    }).catch(function(err) {
        ui.addNotification(null, E('p', _('Failed to save settings: %s').format(err.message)), 'error');
    });
},
"""


def patch_view(source):
    source = replace_block(source, 'return view.extend({load()', "_('Tailscale is a mesh VPN solution",
                           VIEW + "_('Tailscale'),")
    # Keep the selected address available if the exit node goes offline.
    source = replace_block(source, 'en.rmempty=true;en.cfgvalue=', "const o=s.taboption('general',form.DynamicList",
                           """en.rmempty=true;
        if (values.exit_node && !Object.values(status.peers || {}).some(
                p => p.exit_node_option && p.ip.split('<br>')[0] === values.exit_node))
            en.value(values.exit_node, values.exit_node);
        """)
    source = replace_block(source, 'handleSaveApply(ev){', 'handleSave:null', SAVE)
    # Use the daemon's region code without contacting an external map service.
    source = source.replace('if(Object.keys(regionCodeMap).length===0){initializeRegionMap();}', '')
    source = source.replace('Select an exit node from the list. If enabled, Allow LAN Access is enabled implicitly.',
                            '选择出口节点。如需保留本地网络访问，请单独勾选允许访问局域网。')
    # The login button uses a DOM lookup. Keep the key transient in that field.
    if source.count('widget.cbid.tailscale.settings.') != 2:
        raise ValueError('unsupported Tailscale LuCI login form')
    source = source.replace('widget.cbid.tailscale.settings.', 'widget.cbid.json.settings.')
    return replace_block(source, "customLoginAuthKey.placeholder='';", 'const logoutBtn=',
                         'customLoginAuthKey.password=true;customLoginAuthKey.write=function(){};')


def main(root):
    view = root / 'www/luci-static/resources/view/tailscale.js'
    rpc = root / 'usr/share/rpcd/ucode/tailscale.uc'
    patched_view = patch_view(view.read_text())
    patched_rpc = replace_block(rpc.read_text(), 'methods.get_settings =', 'methods.do_login =', RPC)
    view.write_text(patched_view)
    rpc.write_text(patched_rpc)


if __name__ == '__main__':
    main(Path(sys.argv[1]))
