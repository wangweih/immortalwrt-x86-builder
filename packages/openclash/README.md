# OpenClash 增强版 APK

`scripts/build-openclash.sh SDK_DIR OUT_DIR` 从 ImmortalWrt 的固定 LuCI 源码构建
`luci-app-openclash`。APK 保留 LuCI 配置页、状态页和 OpenClash 服务。内置界面
使用的 CodeMirror、js-yaml、Marked、highlight.js 和主题依赖版本可从
[OpenClash 前端构建文件](https://github.com/vernesong/OpenClash/blob/e553e82e01c697aefbe1555261a503f425e00ccd/luci-app-openclash/tools/codemirror/package.json)
查到。状态页图表使用 [Chart.js 4.5.1](https://github.com/chartjs/Chart.js/tree/v4.5.1)。

固件初次启动时 OpenClash 处于关闭状态。使用外部仪表盘、GeoIP、GeoSite 或
MRS 规则集时，请从相应开源项目取得所需数据，再按 OpenClash 的配置要求导入。
本包交由固件本身更新，APK 版本锁定用于保留公开版的文件清单。
