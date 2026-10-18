# 开发与测试

从仓库根目录执行。构建仅需要 Python 3.10+ 标准库：

```sh
python istore-plugin/build.py
```

输出位于 `istore-plugin/dist/`。构建固定归档顺序、时间戳和权限，安装器校验载荷与文件摘要。显示名称为“好爸爸坏爸爸”；内部服务、UCI 配置和 LuCI 路径沿用 `network-stability`，保留升级兼容性。

离线检查需要 Python、Bash 与 Node.js。Windows 默认使用 Git for Windows 的 Bash：

```sh
python istore-plugin/tests/test_plugin.py
python istore-plugin/tests/test_installer.py
```

浏览器检查使用 Playwright，只有开发环境需要这些依赖：

```sh
npm ci
npx playwright install chromium
```

Linux / macOS：

```sh
NST_BROWSER_CHANNEL=bundled npm run test:ui
```

PowerShell：

```powershell
$env:NST_BROWSER_CHANNEL='bundled'
npm run test:ui
```

不设置变量时使用本机 Chrome。浏览器用模拟 RPC 和上游 LuCI DOM 夹具验证交互，生成 `docs/images/desktop.png`、`mobile.png`。

`test_router_*.sh`、`test_router_packets.py` 与 `vm_*.py` 面向已配置好的隔离 OpenWrt 虚拟机，需要原生内核模块、tc、设备与串口服务；它们不属于普通离线测试。不要直接在正在使用的路由器上运行故障注入脚本。大体积 VM 镜像、下载缓存与串口传输文件放在已忽略的 `istore-plugin/tests/runtime/`，未纳入仓库。

历史验证记录描述对应版本当时的实验，原安装包文件名和旧路径仅供追溯；仓库只分发当前安装包。
