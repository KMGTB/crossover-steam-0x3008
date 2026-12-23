# 来源与授权说明（NOTICE）

公开仓库：<https://github.com/KMGTB/crossover-steam-0x3008>

本发布包含 2026-12-23 为 macOS 27.3 / Apple Silicon / CrossOver 26.2.0 (26.2.0.39821) /
Steam for Windows 1797911173 上 Steam 0x3008 问题所做的本地修复工作（审核整改后 schema 2）。

## 原创部分

- `ops/` 下的安装/卸载管理（`cxfix.py`、`install-bottle-fix.sh`、`uninstall-bottle-fix.sh`）、`wineserver-wrapper`、
  `bindloopback/bindloopback.c` / `build.sh`、代理设置/恢复脚本；`test-bindloopback/`、`test-ops/`、`test-proxy/`、`test-collect/` 的测试源码；
  `scripts/collect-baseline.sh`；`docs/` 与 README —— 本项目原创。
- 本发布**未复制**任何第三方源代码。Wine 源码只用于确认路径推导与 `exec_wineserver()` 的调用顺序（事实引用）。

## 参考资料（链接 / 事实引用，不是代码来源）

- CodeWeavers 论坛 Steam 主题 msg=363588（macOS 27.3 端口 0 讨论；wineserver.real + ad-hoc 重新签名 + wrapper 的既有做法）：
  https://www.codeweavers.com/compatibility/crossover/forum/steam?msg=363588
- WineHQ Bug 60704（server/sock.c 本地地址刷新 / prebind 讨论）。
- Wine 11 源码 `dlls/ntdll/unix/loader.c`（`init_paths()`、`exec_wineserver()`）与 `loader/main.c`（ntdll.so 路径推导）；
  Wine 是 LGPL-2.1-or-later；本发布没有包含或修改 Wine 代码。
- ZomkaDEV/bindslop：https://github.com/ZomkaDEV/bindslop —— 仅参考“bind-before-connect”思路；
  它的 bindfix.c 不限制 loopback，本发布没有使用其代码或 install.sh。

## 没有包含的东西

- 没有 CrossOver.app、Steam、wineserver、wineloader、lib/wine 等商品/第三方二进制；
- 没有注册表（user.reg）、用户数据、backup、evidence 原件、日志、测试结果原件、个人路径；
- 没有可执行安装包：发布是源码，需先按 README `4` 构建 `bindloopback.dylib`（`ops/bindloopback/build.sh`）。

## 授权与商标

- 本项目以 **MIT License** 发布，见仓库根目录的 `LICENSE`。
- CrossOver 是 CodeWeavers 的商标；Steam 是 Valve 的商标；Wine 是 WineHQ 的商标。本发布与这些公司/项目无隶属或背书关系。
- 本修复是实验性的本机 workaround，不带任何担保；使用前请阅读 README `3.3` 的已知限制。
