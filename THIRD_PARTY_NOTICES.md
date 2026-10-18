# 第三方测试夹具

下列文件仅供开发测试，不进入 `.run` 安装包：

- `istore-plugin/tests/fixtures/jshn.sh`：OpenWrt libubox 的 jshn Shell 辅助脚本，保留上游内容与来源标注。上游：https://github.com/openwrt/libubox ，许可见上游源码树各文件声明。
- `istore-plugin/tests/fixtures/luci-dom-25.12.js`：LuCI DOM 代码摘录，Apache-2.0，版权归 LuCI 贡献者。来源见文件头。
- `istore-plugin/tests/fixtures/openwrt-config-get-25.12.sh`：OpenWrt base-files 的 config_get 摘录，GPL-2.0，版权归 OpenWrt 贡献者。来源见文件头。
- `istore-plugin/tests/fixtures/openwrt-25.12.5-dependencies.json`：用于离线校验的软件包名称元数据。

本项目 MIT 许可不改变第三方文件各自的许可。
