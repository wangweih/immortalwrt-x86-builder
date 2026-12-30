'use strict';
'require view';
'require form';
'require tools.widgets as widgets';

return view.extend({
    render() {
        const map = new form.Map('mesh_tuning', _('组网优化'),
            _('请先在服务页配置 Tailscale 或 ZeroTier。启用直连探测或隧道隔离会重载防火墙。升级后若保留了旧版双隧道隔离、UDP 转发合并或 ZeroTier 重拨恢复脚本，对应功能仍由旧脚本管理。请保持对应开关关闭。可运行 router-check 查看。'));
        const section = map.section(form.NamedSection, 'main', 'tuning');
        const uplink = section.option(widgets.NetworkSelect, 'uplink', _('上联网口'),
            _('选择用于上网的逻辑接口，拨号重连后会重新识别实际设备。'));
        uplink.nocreate = true;
        uplink.rmempty = false;
        uplink.exclude = 'loopback';
        for (const [key, label, help] of [
            ['discovery', _('Tailscale 直连探测'), _('仅在 WAN 防火墙区域接收最近 60 秒内主动探测过的 IPv4 地址发回的发现包。')],
            ['udp_gro', _('UDP 转发合并'), _('在支持该功能的默认出口网卡上调整 GRO，适用于子网路由器或出口节点。')],
            ['openclash', _('Tailscale 直连优先'), _('让本机带有 Tailscale 标记且使用其监听端口的 UDP 流量跳过 OpenClash 代理。')],
            ['isolate', _('双隧道隔离'), _('阻止本机 Tailscale 和 ZeroTier 的主端口通过对方的虚拟网卡发送隧道数据。')],
            ['zerotier_rebind', _('ZeroTier 重拨恢复'), _('上联网口重连后，若重复确认进程仍绑定已消失的接口，才重启该进程。')]
        ]) {
            const option = section.option(form.Flag, key, label, help);
            option.rmempty = false;
        }
        return map.render();
    }
});
