# CrossOver Steam 0x3008 修复记录（2026-12-23，审核整改后 schema 2）

> **公开仓库 · 源码发布（已脱敏）** — <https://github.com/KMGTB/crossover-steam-0x3008>
> 本仓库只含可公开的源码、测试与文档；原审计工作区中的 `evidence/`、`backup/`、`snapshots/`、`logs/`、`test-*/results/` 等原始记录不在仓库中。
> 不含可执行 dylib：先跑 `ops/bindloopback/build.sh` 再按第 4 节使用。

**English summary** — A bottle-local macOS 27.3 workaround for Steam's 0x3008 “unexpected transport error”: an ad-hoc-signed `wineserver` wrapper plus a DYLD interposer that pre-binds eligible loopback TCP stream sockets before `connect()`. Source, tests and docs only — no binaries, evidence or logs.


环境：macOS 27.3 (26C62) / Apple Silicon / CrossOver 26.2.0 (26.2.0.39821) / 容器 `game` / Steam for Windows 1797911173。

**状态（按 2026-12-23 审核整改后）**

- 昨天/本轮之前的工作把 `game` 修到可用；**本机 `game` 容器现在仍运行审核前（schema 1）的安装，未改动、未重启**；`backup/` 未动。原验证证据支持“本机版本组合下功能验收通过”。
- 本次按审核重写了安装/卸载为 **schema 2**：版本目录 + manifest 清单 + 精确配置块回滚 + 分阶段切换 + 互斥锁/停容器检查。
  schema 2 只在临时假容器（占位运行时、本地编译的 Mach-O stub）上通过自动回归，**尚未在真实 Wine/Steam 容器复测，也未迁移 live `game`**。
- **本仓库是公开的源码发布**（不含安装包/二进制）；内容范围与不包含的原始记录见第 5 节。
- 逐条审核回复：`docs/REVIEW-RESPONSE.md`（摘要见第 7 节）。

## 1. 现象、观察与推断（证据边界）

### 1.1 直接观察（证据）

- 登录成功（`connection_log` 有 `[Logged On`）后，Steam 弹 `意外传输错误 (0x3008)`；`transport_client.txt` 里 `Connection rejected` 反复出现。
- 同一采样轮（`evidence/baseline-netstat-lsof-v2.txt`）：
  - 宿主 `lsof`：`TCP 127.0.0.1:52908->127.0.0.1:64064 (ESTABLISHED)`（steamwebhelper 的真实连接源端口）；
  - 容器内 Wine `netstat -ano`：`TCP 127.0.0.1:0 127.0.0.1:64064 ESTABLISHED` —— 同一目标，Wine 把本端端口记为 0。
- 修复后 `evidence/round2-netstat.txt`、`evidence/game-migrated-netstat.txt` 里不再出现 loopback 源端口 `:0`；
  `evidence/game-migrated-bindfix.log` 有 2 次预绑定记录；`Connection rejected` 消失（见第 3.1 节）。
- `Connection status: connected`、商店页/游戏库截图等为原项目记录；本轮没有操作真实 Steam，也没有验证游戏启动、下载和长时间运行。
  `Connection accepted` 不是成功依据，正常样本也没有该标记。

### 1.2 推断的机制（不是直接观测）

- 推断：macOS 27.3 下非阻塞 `connect()` 可能在内核分配临时端口之前就返回 `EINPROGRESS`；wineserver 只读一次 `getsockname()`，
  把 port 0 写进 TCP 表；Steam 通过 `GetExtendedTcpTable` 用它核对 loopback 连接的属主/PID，找不到自己的 webhelper 连接，于是拒绝（0x3008）。
  依据：CodeWeavers 论坛 msg=363588、Wine 11 `dlls/ntdll/unix/loader.c`；WineHQ bug 60704。
- **证据边界**：具体的内核分配顺序、Steam 内部如何判定 PID 均属推断；没有“同一套私有运行时仅关闭预绑定”的对照，
  不能完全排除运行时切换（wineloader / lib/wine 副本）本身的影响。本修复有效有直接依据（端口 0 消失 + 拒绝消失），但机制不是被隔离证明的。
- Wine 的 `exec_wineserver()` 先找 `bin_dir/wineserver`、再才看 `$WINESERVER`；`bin_dir` 由 ntdll.so 所在位置推导
  （`dll_dir = .../lib/wine` → `bin_dir = .../bin`，`data_dir = .../share/wine`）。这条来自 Wine 源码与 `evidence/route-audit.md` 的实测：
  **只改 `[Wine] BinPath` 无法重定向 wineserver**（20:04:01 的中间尝试仍 20 rejected）。

## 2. 修复方式（schema 2，全部在该容器内，CrossOver.app 未改动）

### 2.1 布局

所有本项目拥有的东西都在 `<bottle>/drive_c/cxfix/` 下：

```text
drive_c/cxfix/
  state.json          安装状态：phase / CrossOver build / runtime_id / 各校验和
  manifest.json       本项目创建的每个文件、符号链接、目录（含 sha256 / target）
  config-block.txt     追加到 cxbottle.conf 的精确文本（回滚用）
  journal.log          安装/卸载阶段日志
  versions/<id>/       每个 CrossOver build 一套不可变运行时：
      cxbin/wineloader
      cxbin/{wineserver, wineserver.real, bindloopback.dylib}
      bin/{wineserver, wineserver.real, bindloopback.dylib}
      lib/wine/...     $CX_ROOT/lib/wine 的 APFS clone 副本（284MB，CoW）
      lib64 -> $CX_ROOT/lib64
      share -> $CX_ROOT/share
  current -> versions/<id>      唯一的活动指针（原子切换；上一版本保留）
```

`cxbottle.conf` 只追加一个固定块（之前安装的 【Wine】 BinPath 固定写法被替换为）：

```ini
;;--- cxfix CrossOver Steam 0x3008 loopback-prebind fix (bottle-local) ---
;; managed by ops/install-bottle-fix.sh; do not edit this block
[Wine]
"BinPath" = "${WINEPREFIX}/drive_c/cxfix/current/cxbin:${CX_ROOT}/bin"
```

路径推导不变：`wineloader` 的 realpath 决定 `lib/wine`；`ntdll.so` 决定 `bin_dir`/`data_dir`；
`lib64`/`share` 是 rpath 与 `l_intl.nls` 要的符号链接。`current` 解析后落到 `versions/<id>`，所以版本切换不需要改 BinPath。
旧布局的 `drive_c/cxbin`、`drive_c/bin`、`drive_c/lib/wine`、`drive_c/lib64`、`drive_c/share` **完全不再使用**。

### 2.2 安装流程（全事务：失败回滚）

1. **只读预检**（在任何持久化写入之前）：bottle 名不得含 `/`；`cxbottle.conf` / `drive_c` 不得是符号链接、属主必须是当前用户；
   旧布局保留路径若存在即冲突（见下）；已有一个不是本项目的 `[Wine]` 段即冲突；未结束的 Steam/wineserver 进程则拒绝；
   已有 cxfix 目录而无 state 也算冲突。
2. **互斥锁**：`<bottle>/.cxfix.lock` 上的 `flock(LOCK_EX|LOCK_NB)`；拿不到 → exit 5。
3. **暂存区**：在 `drive_c/cxfix/versions/.staging-<pid>-<rand>` 里复制 wineloader、clone lib/wine、建 lib64/share 链接，
   复制 wrapper（改名 `wineserver`）、ad-hoc 签名 `wineserver.real`，然后验证（必需文件、链接目标、哈希、`codesign --verify`）。
   此时还没切换，旧运行时/原版仍可用。
4. **发布版本**：暂存目录 rename 成 `versions/<id>`；随后原子替换 `current` 符号链接（切换点）。
5. **写配置**：把上述固定块追加到 `cxbottle.conf`（同目录临时文件 + fsync + `os.replace`），再读回校验；此前从未动过配置文件。
6. **写 manifest / state**：manifest 合并旧版本条目并记录 `current`；state `phase` 从 `staging → switching → installed`，并记录 CrossOver build。
7. **失败回滚**：复制/签名/验证失败、以及升级过程失败时，清掉临时与新建的版本目录，
   恢复旧 state / manifest / config / current 指针（全新安装失败则删掉自建的 `drive_c/cxfix` 并恢复配置）。
   测试钩子 `CXFIX_TEST_FAULT=copy|sign|verify` 用于模拟三处失败（只用于 test-ops）。

### 2.3 卸载流程（只撤销自己且未变化的东西）

1. 只读校验：state 必须存在；`config-block.txt` 必须存在且 sha256 与 state 记录一致；manifest 的 sha256 也必须与 state 一致。
2. 配置：只有在 `cxbottle.conf` 中**恰好出现一次**那段**逐字节相同**的 block 才接受；
   0 次（已手工删掉）→ 视为已回滚配置、继续清理；出现但被改过 → **保留运行时并 exit 3**。
3. manifest 校验：每个 file 的 sha256、每个 symlink 的 target 必须与记录相同；有改动/类型变了 → **exit 3，什么都不删**（保留 config）。
   文件已不存在（上次中断留下）→ 视为已删，继续。
4. 用同目录临时文件 + `os.replace` 原子移除配置块（不是恢复整个配置快照）；
   然后按 manifest 删 file/symlink，再按深度倒序 `rmdir` 目录（**只删空目录**）。
5. 剩余在 `drive_c/cxfix` 下的非清单内容（安装后新增的文件）**保留**，打印列表，退出 0；state 记为 `phase=uninstalled`。
6. 完全清干净时删掉 state / manifest / config-block / journal 与空的 `drive_c/cxfix`；再次运行 uninstall 输出 `already uninstalled` 并返回 0。
7. 任何成功退出后 `cxbottle.conf` 不再含 `cxfix` 路径（没有悬空 BinPath）。

### 2.4 冲突与退出码

| 退出码 | 含义 |
|---:|---|
| 0 | 成功（已安装/已卸载/已是最新） |
| 1 | 一般失败（如暂存复制/签名失败，已回滚） |
| 2 | 用法错误（含非法 bottle 名） |
| 3 | 预检冲突：保留路径/类型/属主/符号链接/[Wine] 段、修改过的 block、修改过的 manifest 对象 |
| 4 | 目标容器疑似仍在运行（`pgrep` 命中 bottle 路径，或 `lsof` 有进程打开 bottle） |
| 5 | 另一个 cxfix 操作持有该 bottle 的锁 |
| 6 | state / 配置快照 / manifest 缺失或校验和不一致（**保留运行时**） |
| 7 | 安装后校验失败 |
| 8 | 检测到审核前（schema 1）旧布局：**不碰它**，直接拒绝 |

### 2.5 日志（默认关闭、按需短时开启、有上限）

- 详细日志（interposer 的 `bindfix.log` 与 wrapper 的 `wrapper-invocations.log`）**默认关闭**：
  wrapper 不再默认设置 `CX_BINDFIX_LOG`。
- 短时开启：启动 Steam 的环境里设 `CXFIX_LOG=1` → wrapper 设 `CX_BINDFIX_LOG=<版本目录>/bin/bindfix.log` 并写 invocation log；
  也可以显式设 `CX_BINDFIX_LOG=/abs/path.log`。日志会包含目标地址（包括被跳过、未预绑定的非回环连接），**视为敏感**，用完删掉。
- 大小上限：`CX_BINDFIX_LOG_MAX_BYTES`（默认 `1048576`）；C 侧在 `flock` 下 `fstat` 后只写完整行，到上限不再追加；wrapper 的 invocation log 同样受限。
- 作用域措辞：预绑定作用于**该容器 wineserver 的所有合格 loopback SOCK_STREAM 连接**，不是“只对 Steam”。

### 2.6 Wine 代理（独立可选功能）

代理与 0x3008 修复**互相独立**：主安装/卸载不碰代理设置。

- `ops/set-wine-proxy.sh <bottle> [host:port]`：先记录四项原值（`ProxyEnable` REG_DWORD、`ProxyServer` REG_SZ、`ProxyOverride` REG_SZ、
  `DefaultConnectionSettings` REG_BINARY）的**类型、值和缺失状态**到 `<bottle>/cxfix-proxy-snapshot.json`，再写注册表；
  调用 CrossOver 的 wine 时设 `CX_BOTTLE_PATH=$BOTTLES` 与 `CX_BOTTLE=$BOTTLE`，保证 `CROSSOVER_BOTTLES_DIR` 指向的自定义容器就是 wine 实际选中的那个。
  任何一步失败 → 用刚才的前态回滚四项并 exit 非零。
- `ops/unset-wine-proxy.sh <bottle>`：按快照恢复四项原值（原来是“缺失”的用 `reg delete` 删掉，不写默认值）；
  失败则回滚到恢复前；成功后 state 标 `restored`，再次运行是 `already restored` 且 exit 0；快照缺失 → 非零且不改。
- 不覆盖整个 `user.reg`（只改这四个 registry value）；无关行 / 其他键不受影响。
- 商店外网访问依赖代理服务本身；退出代理服务后依赖它的应用可能无法联网。原值里 `ProxyEnable=0`、其余三项缺失。
- Wine 缓存注册表、延迟落盘（可达 ~30s；退出 wineserver 时也会写）；脚本写后最多轮询 `CX_PROXY_VERIFY_TIMEOUT`（默认 60s）解析 `user.reg` 校验。运行前先退出 Steam。
- 恢复后可能残留一个空的 `…\Internet Settings\Connections` 键（reg import 创建；`reg delete` 只删值）——无害，四项值已精确还原。
- **live `game` 的当前代理是旧脚本设的，没有新的 `cxfix-proxy-snapshot.json`**：新 `unset-wine-proxy.sh game` 会（正确地）报 no proxy snapshot 并拒绝猜测。
  要恢复只能按 `backup/game-bottle-original/user.reg` 的原值手工还原这四项：`ProxyEnable=0`（dword）；`ProxyServer`、`ProxyOverride`、`DefaultConnectionSettings` 删除。
  **不要整文件覆盖 user.reg**（会丢新增数据）。当前不动它，以保证商店可访问。
- 详见 `ops/set-wine-proxy.sh` 头部与 `test-proxy/`（131 checks PASS）。

### 2.7 基线采集

`scripts/collect-baseline.sh` 已参数化（`--bottle` / `--app` / `--bottles-dir` / `--outdir` / `--samples` / `--interval` / `--port`），
不再写死个人路径、`game`、`64064`；端口从 Steam 日志 / lsof 的 steamwebhelper loopback 监听动态获取，取不到则采集全部 loopback 行。
调用 wine 时同样设 `CX_BOTTLE_PATH`。见 `test-collect/`。

## 3. 验证

### 3.1 本机真实 Steam 验证（审核前，schema 1 安装；按完整窗口复算）

下表按 `bootstrap_log.txt` 相邻启动时间重新分段，对 `transport_client.txt` / `transport_steamui.txt` 统计完整窗口
（审核报告第 1 节的复算结果；此前 README 的 24/24、13/13 是 diagnose 快照时点值，不代表完整窗口）。时间为 12 月 23 日当地时间。

| 容器与阶段 | 启动 | 回环来源记录 (`Connection from`) | 拒绝 (`Connection rejected`) | 传输失败 (`ReportTransportFailure`) |
|---|---|---:|---:|---:|
| game-test 基线 | 19:56:58 | 31 | 31 | 1 |
| game-test 再次失败（只加 BinPath） | 20:04:01 | 20 | 20 | 1 |
| 首次生效 | 20:14:27 | 1 | 0 | 0 |
| 卸载后 | 20:22:58 | 14 | 14 | 1 |
| 重装后连续三次 | 20:24:20 / 20:26:07 / 20:27:20 | 各 1 | 0 | 0 |
| `game` 正式容器五次 | 20:33:09 至 21:05:56 | 各 1 | 0 | 0 |

- 来源：`evidence/game-test-final-logs/`、`evidence/` 下 round1/2/3 与 cold2/3 文件、以及本机 `game` 容器 Steam/logs（当时）。
- 第三次冷启动（20:27:20）之后 5 分 15 秒的单次观察见 `evidence/cold3-5min-check.txt`；**不能外推为每次都观察五分钟**。
- 夜间 20:33:09 之后 `game` 容器连续启动五次均 1/0/0（审核报告复算）；其后状态见 “当前状态”。
- 商店/游戏库加载依据当时截图与记录（`evidence/*.png`），不是本轮重新验证。`Connection accepted` 不是成功依据（正常样本没有该标记）。
- 更早的 `evidence/baseline-netstat-lsof.txt` / `baseline-netstat-lsof-v2.txt` 记录了 “Wine 本端 0 端口 vs 宿主真实源端口 52908”；
  修复后的 `round2-netstat.txt`、`game-migrated-netstat.txt` 无 loopback `:0`；非 loopback 行仍有 `:0` ——按设计只处理 loopback。
- 复核范围：`evidence/independent-review.md` 是审核前独立复核（PASS + 低优先级问题）；**本轮审核** `CrossOver-Steam-0x3008-Review-20261223.md` 给出 P0/P1/P2 整改项；本文件第 7 节与 `docs/REVIEW-RESPONSE.md` 是逐条回复。
- 当前 `game` 的 `cxbottle.conf` 与安装前副本仅相差新增的 Wine 配置块；两处 wrapper/dylib 与项目文件逐字节一致；
  `backup/` 为修复前完整快照（`game-bottle-original` 2.2G、`CrossOver.app-original`）。本轮没有改动这些。

### 3.2 自动测试（本轮跑过）

- **bindloopback**：`test-bindloopback/results/20261223-213522/run.log` → **142 CHECK PASS / 0 FAIL / 0 SKIP，OVERALL PASS**（旧 93 断言 run 仍保留在 `results/20261223-195935/`）。
  - 新增 `badaddr` 边界测试（0 字节、1 字节、截断 sockaddr；日志开/关；不崩溃、不越界读 family）；
  - 新增日志上限（`CX_BINDFIX_LOG_MAX_BYTES`）、wrapper 默认关闭/`CXFIX_LOG=1` 选择加入/显式 `CX_BINDFIX_LOG`/invocation log 上限等测试；
  - dylib 新 sha256：`0fe69dd235d6e5612c9c72822dd1c59cf8ba0312402382d0ac16485f32b88732`（universal + ad-hoc 签名，`build.sh` 可重现）。
- **schema 2 安装/卸载模拟回归**：`test-ops/run-tests.sh`（**18 个测试全过**，`test-ops/results/20261223-213938/run.log`；临时假 CrossOver app：本地编译的 Mach-O stub + 假 lib/wine）。
  覆盖：正常安装→卸载、预存 `drive_c/lib/wine/keep` / `drive_c/bin/keep` 冲突不动、重复安装幂等、路径/符号链接冲突、
  注释里的 `[Wine]` 不算段、默认配置追加 [Wine] 冲突、安装后追加用户配置保留、修改 block/删除快照/修改 manifest 对象 → 非零且保留运行时、
  安装后新增文件保留且卸载成功、`copy`/`sign`/`verify` 失败注入回滚、升级失败保留旧版本/成功切换保留上一版本、
  运行中的容器被拒绝（exit 4）、锁竞争（exit 5）、旧布局检测（exit 8）、越界 manifest 路径、状态/verify/help。
- **代理**：`test-proxy/run-tests.sh` → **131 CHECK PASS / 0 FAIL / 0 SKIP**（`test-proxy/results/20261223-214251/`）。
- **基线采集**：`test-collect/run-tests.sh` → **128 CHECK PASS / 0 FAIL**（`test-collect/results/20261223-214045/`）。
- 这些是**临时目录 + 占位运行时**的模拟（审核要求同样做法），不能替代真实 Wine 集成测试。
- 绑定层测试是网络本机回环测试（同机 loopback，不发外网；非回环用 TEST-NET 文档地址），非真实 Steam 流量。

### 3.3 尚未验证 / 明确边界

- **没有**用 schema 2 在克隆容器跑真实“原版 → 安装 → 卸载 → 重装”四轮 + 商店/游戏库；也没有把 schema 2 应用到 live `game`。
  （审核建议执行顺序第 3 步）→ 目前 schema 2 的结论只到 “模拟通过 + 代码审查”；
- 真实 `game` 仍为 schema 1 安装（审核前），其可用性来自第 3.1 节的证据；本轮没有重启 Steam；没有主动改容器文件（只做过只读采样；运行中的 Steam/wine 自身会写 system.reg 等）、backup、CrossOver.app；
- 没验证跨版本兼容性、长时间稳定性、完整游戏功能；“仅一次 5 分钟观察”；
- `drive_c/lib/wine` 是 284MB 的 clone 副本，CrossOver 升级后必须重新装（见第 4.3 节）。

## 4. 操作指南

### 4.1 安装 / 升级（schema 2）

```sh
# 先退出 Steam 与容器内所有程序
ops/install-bottle-fix.sh game                 # 安装 / 重装 / 升级到当前 CrossOver build
/usr/bin/python3 ops/cxfix.py status game      # 查看 phase / runtime_id / build
/usr/bin/python3 ops/cxfix.py verify game      # 用 manifest 校验当前 runtime
```

- 需要 `ops/bindloopback/bindloopback.dylib` 在场（源码发布版先跑 `ops/bindloopback/build.sh` 构建；见第 5 节）。
- 重复安装同一 build：检测到已安装且 manifest 验证通过 → 直接 `already installed`、exit 0。
- 换 CrossOver build：在同一 `drive_c/cxfix/versions/` 里生成新版本目录，原子切换 `current`，**保留上一版本**（`previous_runtime_ids`）。

### 4.2 卸载

```sh
ops/uninstall-bottle-fix.sh game
```

只删 manifest 里仍与记录一致的对象；安装后新增的文件会保留并列出；config block 只有逐字节未改时才会被移除。
如果 block 改过 / 快照缺失 / manifest 对象改过 → 非零退出并**保留运行时与配置**（修好后可重试）。

### 4.3 CrossOver 升级

1. 退出 Steam / 容器内程序；2. `ops/uninstall-bottle-fix.sh game` 卸载当前 schema 2 安装；
3. 升级 CrossOver；4. 重新 `ops/install-bottle-fix.sh game`（重建与新 build 匹配的 `lib/wine` 副本与签名副本）；
5. `status`/`verify`，再启动 Steam 按 `3` 做真实验证。
升级前另存当前状态（至少保留 `cxbottle.conf`、`state.json`、当前版本哈希清单），**不要用旧的 `backup/game-bottle-original` 覆盖升级后的容器**（会丢新数据）。

**从审核前 schema 1 迁移到 schema 2**：新的 install/uninstall 遇到旧布局会 `exit 8` 并不改动（不是误报 already uninstalled）。
要迁移：停 Steam → 确认 `drive_c/{cxbin,bin,lib/wine,lib64,share}` 只含补丁文件、`cxbottle.conf` 自安装后只多那个块 →
用 `snapshots/pre-audit-20261223/ops/uninstall-bottle-fix.sh game`（审核前卸载脚本）还原 → 再 `ops/install-bottle-fix.sh game`。
审核已确认当前 `game` 满足这些前提（README 原文第 85–98 行）。**其它容器先逐项核对**；不确定就保持现状。

### 4.4 代理（见第 2.6 节）

```sh
ops/set-wine-proxy.sh game 127.0.0.1:7890         # 独立记录四项原值并设置；退出 Steam 后运行
ops/unset-wine-proxy.sh game                      # 按快照恢复四项原值（缺失就删除）
```

### 4.5 基线采集

```sh
scripts/collect-baseline.sh --bottle game --outdir /tmp/baseline
scripts/collect-baseline.sh --help
```

### 4.6 短时日志

```sh
CXFIX_LOG=1 <正常启动 Steam 的命令>     # 临时打开 bindfix.log + wrapper-invocations.log
# 用完删除版本目录内的 bindfix.log / wrapper-invocations.log；日志含目标地址，属敏感数据
```

### 4.7 运行自动回归

```sh
(cd test-bindloopback && ./run-tests.sh)   # 重建 dylib + bltest + wrapper-stub，142 checks
./test-ops/run-tests.sh                    # 18 个安装/卸载模拟测试（不碰真实容器）
./test-proxy/run-tests.sh
./test-collect/run-tests.sh
```

## 5. 仓库内容 / 不包含的内容

- 公开仓库：<https://github.com/KMGTB/crossover-steam-0x3008> —— 从审核后的工作目录按白名单导出的**脱敏源码**（不是把原工作目录整体上传）。
- **只含**：经审查的源码（`ops/*.sh`、`cxfix.py`、`bindloopback.c`、`build.sh`）、测试源码（`test-bindloopback/*.c`、`run-tests.sh`、`test-ops/*.py`、`test-proxy/`、`test-collect/`）、
  脱敏文档（`README.md`、`docs/`、`NOTICE.md`）、`LICENSE`、`SHA256SUMS.txt`。
- **不含**：`backup/`、`evidence/` 原件（含个人登录日志/截图/网络端点）、`logs/`、`test-*/results/` 原始结果、`bltest` / `wrapper-stub` 二进制、
  `bindloopback.dylib`、注册表、个人路径、商业程序（CrossOver.app / Steam 本体）、审核前源码快照。
- 校验：`git ls-files` 即白名单；`SHA256SUMS.txt` 是文件级校验清单；导出后在干净目录（`/tmp` 的 clone）里
  从源码重建 `bindloopback.dylib` 并跑完四套测试（142 / 18 / 131 / 128 全过）。测试原始结果不入库（由各 `run-tests.sh` 本地生成）。
- 仓库只含**源码**：先 `ops/bindloopback/build.sh` 生成 dylib；没有可执行安装包。

## 6. 关键文件

- `ops/install-bottle-fix.sh`、`ops/uninstall-bottle-fix.sh` → `ops/cxfix.py`（schema 2 管理核心）
- `ops/wineserver-wrapper`、`ops/bindloopback/bindloopback.c` / `build.sh` / `README.md`
- `ops/set-wine-proxy.sh`、`ops/unset-wine-proxy.sh`
- `test-bindloopback/`（`bltest.c`、`wrapper-stub.c`、`run-tests.sh`、`RESULTS.md`）
- `test-ops/run-tests.py`（+ `run-tests.sh`）、`test-proxy/`、`test-collect/`
- `scripts/collect-baseline.sh`
- `docs/REVIEW-RESPONSE.md`（逐条整改回复）、`docs/TEST-SUMMARY.md`（测试汇总）、`docs/NOTICE.md`
- `LICENSE`、`SHA256SUMS.txt`
- 原审计工作区的 `evidence/`、`backup/`、`snapshots/`、`CONTEXT.md` 不在本仓库。

## 7. 审核整改摘要（详见 docs/REVIEW-RESPONSE.md）

| 审核项 | 整改 | 验证 |
|---|---|---|
| P0 安装/卸载可能删无关文件 | schema 2：`drive_c/cxfix/versions/<id>` 独立版本目录；预检类型/路径/属主/符号链接；manifest 记录所有自建文件与链接；卸载只删未变化项、只删空目录、保留新增内容；旧固定路径不再触碰 | test-ops 02/05/09/10/17；原文件哈希不变（01） |
| P0 缺少发布隔离 | 白名单导出到公开仓库（脱敏）+ `git ls-files` / `SHA256SUMS.txt` 核对 + 干净目录重建校验；排除 backup/evidence/logs/results/dylib | 第 5 节 |
| P1 回滚丢后续配置 / 快照缺失误报成功 | 只按精确块撤销（不再整文件快照恢复）；缺失/篡改 → 保留运行时 exit 非零；原子 temp+replace；无悬空路径 | test-ops 06/07/08/01 |
| P1 安装中断无恢复路径 | 停容器检查、flock、暂存区复制/签名/验证后切换、保留上一版本、记录 phase + build、失败回滚 | test-ops 11/13/14/15 |
| P1 代理独立持久化 / 卸载范围 | `set/unset-wine-proxy.sh`：四项原值（类型+缺失）、快照、独立恢复、失败回滚；`CX_BOTTLE_PATH` 对齐；覆盖整个 user.reg | test-proxy；`2.6` |
| P2 边界检查 | `cxbl_sa_family()` 统一按 `offsetof(sa_family)+sizeof`；0/1/截断地址日志开/关测试 | test-bindloopback 18a/18b，142 pass |
| P2 日志默认开 & 无上限 | 默认关闭，`CXFIX_LOG=1` 短时开启，`CX_BINDFIX_LOG_MAX_BYTES` 上限；作用域措辞 | test-bindloopback 19/20 |
| P2 基线脚本写死 | 参数化 + 动态端口 + `CX_BOTTLE_PATH` | test-collect |
| README 数据/措辞 | 完整窗口计数、快照时点另注、loopback-only `:0`、5min 只一次、推断 vs 观察 | 本文件 `1/`3 |
| 审核前安装的说明 | live `game` 仍 schema 1、未迁移；schema 2 未真实复测；发布暂停 | 本文件顶部、第 3.3 节 |

## 8. 引用

- CodeWeavers forum Steam thread msg=363588（macOS 27.3 端口 0 讨论 + wineserver.real/DYLD 先例）：https://www.codeweavers.com/compatibility/crossover/forum/steam?msg=363588
- WineHQ bug 60704
- Wine 11 源码 `dlls/ntdll/unix/loader.c`（`init_paths()` / `exec_wineserver()`）
- ZomkaDEV/bindslop（仅参考思路；bindfix.c 未限制 loopback，本修复未使用其 install.sh）：https://github.com/ZomkaDEV/bindslop
- 审核报告：`CrossOver-Steam-0x3008-Review-20261223.md`（内部审核文档，未随仓库发布）
