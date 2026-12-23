> **说明** — 本仓库不含 `test-*/results/` 原始结果（只保留 RESULTS.md / 本文汇总）；文中 `results/...` 路径指原审计工作区；跑相应 `run-tests.sh` 会在本地重新生成。

# 审核整改回复 — CrossOver Steam 0x3008 审核（2026-12-23）

对应审核：`CrossOver-Steam-0x3008-Review-20261223.md`（内部审核文档，未随仓库发布）
整改对象：审核后的工作目录（导出的公开仓库：<https://github.com/KMGTB/crossover-steam-0x3008>）
审核前基线：`snapshots/pre-audit-20261223/`（审核前源码快照，未随仓库发布）

## 0. 结果速览

- **没动的**：本机 `~/Library/Application Support/CrossOver/Bottles/game`（仍为审核前 schema 1 安装、正在运行）、
  `backup/`（`game-bottle-original` / `CrossOver.app-original`）、`CrossOver.app`、`evidence/` 原件（这些原始记录不在公开仓库）。
- **已完成整改**：P0-1（误删）、P0-2（发布隔离）、P1-1（配置回滚）、P1-2（安装中断恢复）、P1-3（代理独立）、
  P2（边界/日志/基线脚本）、README 事实校正。
- **验证**：`test-bindloopback` 142/142；`test-ops` 18 tests OK；`test-collect` 128/128；`test-proxy`（见第 4 节）；
  详见第 3 节。
- **未做 / 仍为限制**（审核“建议执行顺序”3–4）：没有用 schema 2 在克隆容器跑真实“原版→安装→卸载→重装”四轮，
  没有把 schema 2 迁移到 live `game`，没有重新操作真实 Steam/游戏库/商店；**对外发布可执行安装包仍暂停**。
  schema 2 的结论目前是“模拟通过 + 代码审查”，不是新的真实 Wine 验收。

## 1. P0 · 安装和卸载可能删除无关文件

**审核依据**：旧 `install-bottle-fix.sh` 48–75 行 / 旧 `uninstall-bottle-fix.sh` 13–34 行；
模拟预放 `drive_c/lib/wine/keep` 安装时消失、`drive_c/bin/keep` 卸载时消失；`lib64`/`share` 若本来是实体目录也进递归删除范围。

**整改**（`ops/cxfix.py`、`ops/install-bottle-fix.sh`、`ops/uninstall-bottle-fix.sh` 全量重写，schema 2）：

1. **独立版本目录承载运行时**：全部运行时放在 `<bottle>/drive_c/cxfix/versions/<build>-<digest12>/`（每 build 一份，不可变）。
   活动指针只有 `cxfix/current` 符号链接；配置只有 `[Wine] BinPath` 一个块。
   旧固定路径 `drive_c/cxbin`、`drive_c/bin`、`drive_c/lib/wine`、`drive_c/lib64`、`drive_c/share` **完全不用**。
2. **首次写入前预检类型/路径/所有权**（`preflight_common` / `_preflight_install` / `preflight_app`）：
   - bottle 名拒绝 `/`、`.`、`..`；解析后必须仍在 `CROSSOVER_BOTTLES_DIR` 内（`is_within`）。
   - `cxbottle.conf` 必须是普通文件非符号链接、属主为当前 uid、可读写；`drive_c` / `cxfix` 必须是普通目录、非符号链接、属主为当前 uid。
   - `drive_c/cxfix/state.json`、`manifest.json` 若存在不得是符号链接。
   - 任何旧布局保留路径已存在 → 在首次写入前拒绝：有旧安装指纹（`drive_c/cxbin/cxfix-installed.txt` 或三件套齐全）→ **exit 8**；
     仅有无主保留路径 → **exit 3**（两者都不写任何东西）。
   - 已有 `[Wine]` 段（只认 CXConfig 会解析的行，注释 `;[Wine]` 不算）不是本项目的 → exit 3；已有 `cxfix` 目录但无 state → exit 3。
   - manifest 里的每个路径必须是相对 `drive_c/cxfix/` 的安全路径（`_manifest_rel_ok`，拒绝绝对路径 / `..` / 空组件）。
   - 所有 lstat/open 不跟随符号链接；`current`、`lib64`、`share` 是唯一被记录并核对 target 的 symlink。
3. **manifest 记录每个自建对象**（`scan_tree_entries` → `manifest.json`）：每个目录 `dir`、每个文件 `file+sha256+size`、
   每个 symlink `symlink+target`。测试 01 校验 manifest 与 `drive_c/cxfix` 下实际对象**一一对应**（除 state 四件套）。
4. **卸载只删清单内未变化的对象**（`cmd_uninstall` → `_verify_manifest`）：
   - 文件 sha256 不符 / 类型变了 / symlink target 变了 → **exit 3，什么都不删、config 也不动**；
   - 文件已缺失（上次中断）→ 跳过；目录只在**空**时 `rmdir`（自底向上）；
   - 不在 manifest 里的新增文件 → 保留并列出（`preserved_paths`），exit 0、state `phase=uninstalled`；
     再次 uninstall 是 `already uninstalled` 成功；有残留时也能再次安装（选新的 `versions/<id>-N` 目录，不覆盖残留）。
5. “原文件散列必须不变”：测试 01 对安装前后除 `cxbottle.conf`/`drive_c/cxfix` 之外的全部对象做 snapshot 对比（逐文件 sha256）并相等；
   测试 02 冲突拒绝前后 snapshot 全等。

**验收（`test-ops`，2026-12-23 21:39:38，18 tests OK）**：
- 预存目录 02（审核原复现 `drive_c/lib/wine/keep` + `drive_c/bin/keep` → exit 3、内容不变、无 cxfix 目录）；
- 安装后新增文件 09（runtime 内与 cxfix 根各新增一个，uninstall 保留并成功）；
- 重复安装 10（`already installed`，state/manifest/config 字节不变，block 唯一）；
- 路径冲突 05、19（文件/符号链接/越界 manifest 路径等）；
- 原文件散列 01、02 的 snapshot 对比；
- 改过的 manifest 对象 17 → exit 3 可重试。

## 2. P0 · 缺少发布隔离

**审核依据**：现场 `backup/` 3.2GB、`evidence/` 15MB 含登录日志/端点/截图；没有 `.gitignore`；风险是误公开，未发现已上传证据。

**整改**：

- 不从工作目录直接“清理/忽略”，而是**白名单导出到独立的公开仓库** <https://github.com/KMGTB/crossover-steam-0x3008>（脱敏；不是把原工作目录整体上传）。
- **只含**：经审查的源码（`ops` 脚本 / `cxfix.py` / `bindloopback.c` / `build.sh`）、测试源码（`test-bindloopback` 的 `.c` 与 `run-tests.sh`、
  `test-ops`、`test-proxy`、`test-collect`）、脱敏文档（`README.md`、`docs/`、`NOTICE.md`）、`LICENSE`、`SHA256SUMS.txt`。
- **排除**：`backup/`、`evidence/` 原件、`logs/`、`test-*/results/` 原始结果、`bltest`/`wrapper-stub` 二进制、`bindloopback.dylib`、
  注册表、个人路径、商业程序（CrossOver.app / Steam 本体）、`snapshots/`、`CONTEXT.md`。
- 导出前用 `grep` 扫个人路径（`/Users/<name>`、用户名等），命中即失败；文档中的个人路径改为通用写法。
- 导出后在干净目录（`/tmp` clone）**从源码重建 dylib，重跑四套测试**（142 / 18 / 131 / 128）；`git ls-files`、`SHA256SUMS.txt` 与导出清单一致。
- 仓库只含**源码**（dylib 需 `ops/bindloopback/build.sh` 构建）；不发布可执行安装包。

## 3. P1 · 回滚丢失后续配置，快照缺失时误报成功

**审核依据**：旧 `uninstall-bottle-fix.sh` 23–35 行：安装后追加配置再卸载会消失；移走快照仍返回 0，BinPath 悬空。

**整改**（`cmd_uninstall` / `_append_recipe` / `atomic_write`）：

- 不再“恢复整个 `cxbottle.conf` 快照”。安装时把**实际追加的那段字节**存进 `cxfix/config-block.txt`，
  其 sha256 记入 `state.json` 的 `config_block_sha256`。
- 卸载时只做**精确文本删除**：`conf_text.count(block_text) == 1` 才删；删完校验；读回。
  - 0 次且无 block 标记（用户手工删了）→ 视为配置已回滚，继续清理；
  - 有 block 标记但非逐字节相同（用户改过）→ **exit 3，保留运行时与配置**；
  - `config-block.txt` 缺失 / sha 不符 → **exit 6，保留运行时**；
  - `manifest.json` 缺失 / sha 不符 → exit 6，保留运行时。
- 配置写入一律：同目录临时文件 → `fsync` → `chmod` 原 mode → `os.replace` 原子替换 → 读回校验。
- 用户之后追加的配置不动（只删我们的精确块）；成功后 `cxbottle.conf` 不含 `cxfix` 路径（无悬空 BinPath）。
- 可重试：把改过的 block 改回原样再 uninstall 即成功（测试 07）；快照恢复后重试 ~（测试 08 明确保留 state 可再试）。

**验收**：test-ops 06（保留用户追加配置、无 `cxfix` 残留）、07（block 被改 → 非零 + 保留 + 修好后重试成功）、
08（快照缺失 → exit 6 + 保留）、01（卸载后 config 与安装前逐字节相同）。

## 4. P1 · 安装中断缺乏恢复路径

**审核依据**：旧 `install-bottle-fix.sh` 43–91 行：运行中只提示、直接替换旧文件、最后写标记；中断留下半套运行时；注释里的配置字符串可能被误判。

**整改**：

- **先确认容器已停止**：`check_not_running` 用 `pgrep -f "$B/"` + `lsof -t "$B"`；命中 → exit 4（安装、卸载都检查）。
- **互斥锁**：`<bottle>/.cxfix.lock` 上 `fcntl.flock(LOCK_EX|LOCK_NB)`（`BottleLock`）；拿不到 → exit 5；
  stale 锁文件不阻塞（flock 随进程退出释放）。锁文件是固定名、预检类型。
- **暂存区复制 → 签名 → 验证 → 最后切换**：`_populate_staging` / `_verify_staging` 在 `versions/.staging-…` 完成；
  验证通过才 `os.replace` 成 `versions/<id>`，再原子切换 `current`，最后才追加 config block。
  旧版本目录保留（`previous_runtime_ids`）；失败时 `_rollback_install` 恢复旧 state/manifest/config/current 并清掉新目录。
- **记录安装阶段 + CrossOver 构建号**：`state.json` 的 `phase`（`staging` → `switching` → `installed`；失败回滚）/`cross_over_build` /
  `cross_over_version` / `runtime_id` / `installed_at` / `updated_at`；`journal.log` 记录各阶段（含 FAILED）。
  build 由 `Info.plist` 的 `CFBundleVersion`（26.2.0.39821）+ `CFBundleShortVersionString`（26.2）读出。
- **故障注入**：`CXFIX_TEST_FAULT=copy|sign|verify`（仅测试用）——测试 11 / 13。

**验收**：test-ops 11（copy / sign / verify 三种失败：回滚到安装前 snapshot 全等，无 cxfix/锁残留，之后正常安装成功）、
13（升级 sign 失败 → 旧 runtime/current/config/state 不变、无 staging 残留；正常升级 → 新 runtime 生效、旧版本保留、verify OK）、
14（有进程使用 bottle → exit 4）、15（flock 竞争 → exit 5）。
**限制**：“原版仍可启动”只用“旧 current / config / 运行时目录逐字节未变”间接证明，没有真的启动 Wine/Steam（见第 6 节）。

## 5. P1 · 代理独立持久化，卸载范围描述不完整

**审核依据**：`set-wine-proxy.sh` 26–45 行改写了 `ProxyEnable`/`ProxyServer`/`ProxyOverride`/`DefaultConnectionSettings`；
主卸载不恢复；不能把商店外网访问与 loopback 修复混为一谈。

**整改**（`ops/set-wine-proxy.sh` 重写 + 新 `ops/unset-wine-proxy.sh` + `test-proxy/`）：

- 代理是**显式独立可选功能**，快照独立存 `<bottle>/cxfix-proxy-snapshot.json`（与 `drive_c/cxfix` 的状态无关）；
  主 install/uninstall 不碰代理，README 明确要单独 `unset-wine-proxy.sh` 还原。
- **四项原值 + 类型 + 缺失状态**：`ProxyEnable` (`REG_DWORD`)、`ProxyServer` (`REG_SZ`)、`ProxyOverride` (`REG_SZ`)、
  `DefaultConnectionSettings` (`REG_BINARY`，Connections 子键)。备份的原始状态是 `ProxyEnable=0`、其余三项缺失 → 记录 `present:false`，
  恢复时用 `reg delete` 删除，绝不写默认值。
- 写注册表只能通过 CrossOver 的 wine（`reg add/import/delete`），不直接改 `user.reg`、不整体覆盖；
  调用时设 `CX_BOTTLE_PATH=$BOTTLES`、`CX_BOTTLE=$BOTTLE`，使 `CROSSOVER_BOTTLES_DIR` 指定的自定义容器就是 CrossOver `CXBottle.pm` 的 `find_bottle()` 选中的那个。
  写入后读回（`reg query` + `WINEPREFIX` 探针 + 重新解析目标 `user.reg`）校验。
- **失败回滚**：任何 wine 命令失败、读回不符、超时 → 恢复调用前四项并 exit 非零；不留下半套设置。
- **独立恢复**：`unset-wine-proxy.sh` 按快照恢复（缺失项删除）；失败则回滚到恢复前；成功后标 `restored`；再跑是 `already restored` 且 exit 0；
  快照缺失 → 非零且不改；重复 set（已 applied）拒绝并提示先 unset；unset 后重 set 取新快照。
- 商店访问依赖代理本身，与 0x3008 修复独立；代理服务退出后依赖它的应用可能无法联网 —— 文档已分开写（README 第 2.6 节）。

**验收**：`test-proxy/run-tests.sh` → **131 CHECK PASS / 0 FAIL / 0 SKIP**（`test-proxy/results/20261223-214251/`）。
覆盖：四项原值/缺失、set→unset 还原、自定义容器路径（同名 decoy bottle 不被改）、wine 中途失败回滚、重复 unset、缺快照、
`user.reg` 无关内容不变、坏 bottle 名、set-while-applied 拒绝、unset 后重 set 新快照。

## 6. P2 · 连接边界、日志和可复现性

### 6.1 sockaddr 边界（`bindloopback.c` 123–135、179–180、321 行）

- 新增 `cxbl_sa_family(sa, len)`：只有 `len >= offsetof(struct sockaddr, sa_family) + sizeof(sa_family_t)`（Darwin 上 = 2）才返回 family，否则 `-1`；
  **所有**读取 `sa_family` 的地方统一走它：`cxbl_connect` 过滤、`cxbl_log_dst`、`cxbl_log_skip/prebind/bind_failed/result`、`cxbl_format_sa`、
  `getsockname` 结果比较。不再有“先读字段再检查长度”；IP 地址仍要求完整 `sockaddr_in/in6` 长度。
- 新 `bltest badaddr`：len 0、len 1、NULL+0、AF_INET len 2/8/15、AF_INET6 len 8/27 共 8 例；
  日志开：8 条 skip（3 `invalid-address`、5 `address-too-short`，无 `dst=`）；日志关：同样不崩、日志 0 字节。
  日志完整性检查（`count_bad_lines`）通过。
- 结果：`test-bindloopback/results/20261223-213522/run.log` → **142 CHECK PASS / 0 FAIL / 0 SKIP**（原 93 项 run 保留）。
  dylib 新 sha256 `0fe69dd235d6e5612c9c72822dd1c59cf8ba0312402382d0ac16485f32b88732`（universal + adhoc）。

### 6.2 日志默认开 / 无上限 / 范围措辞

- `wineserver-wrapper` 默认**不再**设 `CX_BINDFIX_LOG`、不再默认写 `wrapper-invocations.log`；
  短时开启：`CXFIX_LOG=1`（→ `$here/bindfix.log` + invocation log）或显式 `CX_BINDFIX_LOG=…`（也被尊重，且同样打开 invocation log）。
- `CX_BINDFIX_LOG_MAX_BYTES`（默认 `1048576`）：C 侧 `flock` 内 `fstat` 后只写完整行，达到上限不再追加；wrapper 的 invocation log 同样受限。
  测试：2048 cap 下 80 次连接 → 2035 字节 16 行、0 畸形、之后不增；16 cap → 0 字节（不写半行）；非法值回退默认；wrapper 256 cap。
- 文档已注明日志含目标地址（包括被跳过的非回环），属敏感数据，短时开启后删除；作用域改为
  **该容器 wineserver 的所有合格 loopback SOCK_STREAM 连接（不只 Steam）**。
- 代码/注释/README 同步（`ops/bindloopback/README.md`、`ops/wineserver-wrapper`）。

### 6.3 基线脚本 / 自动回归

- `scripts/collect-baseline.sh` 重写：`--bottle`（必填/`CX_BOTTLE`）、`--app`、`--bottles-dir`、`--logdir`、`--out`/`--outdir`、
  `--port`、`--samples`、`--interval`、`--wine-timeout`、`--help`；不再有 `~`、`game`、`64064`。
  动态端口：读 Steam 日志的最新 `Connection from: 127.0.0.1:PORT` → lsof 找 listener peer；没有日志则从 steam*/wine* loopback LISTEN 找；
  取不到或过期 → 采集**全部** loopback 行（不回退 64064）。wine 调用设 `CX_BOTTLE_PATH`。`test-collect` 128 PASS。
- 临时容器安装/卸载测试纳入自动回归：`test-ops/run-tests.sh`（18 tests，`test-ops/results/latest/run.log`）+
  `test-bindloopback/run-tests.sh`（142 checks，`test-bindloopback/results/latest`）+ `test-collect` + `test-proxy`。
  “保留版本”：结果目录带时间戳（未覆盖旧 run）；dylib 哈希、CrossOver build 记在 RESULTS/state。

## 7. README 事实校正

- `1` 把 **观察**（基线 netstat/lsof 的 `:0` vs 源端口 52908；修复后无 `:0`、有 prebind、rejected 消失）与
  **推断**（macOS 非阻塞 connect 提前 EINPROGRESS → wineserver 写 0 → Steam GetExtendedTcpTable/PID 匹配失败）分开写；
  明确“内核分配顺序、Steam 如何判定 PID 属推断；没有同一套私有运行时只关预绑定的对照，不能完全排除运行时切换影响”。
- 验证表改用**完整窗口**复算值（基线 31/31、20:04 20/20、首次生效 1/0、卸载后 14/14、重装 3 次各 1/0、game 5 次各 1/0），
  并注明旧 24/24、13/13 是 diagnose 快照时点值；说明 `cold3-5min-check.txt` 是**一次** 5m15s 观察，不能外推为每次都看 5 分钟；
  `Connection accepted` 不作成功依据。
- “`:0` 消失”限定为 **loopback** 条目；非 loopback 仍有 `:0`（设计如此）。
- uninstall 幂等：新 schema 2 第二次 uninstall exit 0 `already uninstalled`。
- 新增：schema 2 布局/流程/退出码/日志/代理/基线/发布隔离/迁移说明；当前 live `game` 仍 schema 1 未迁移、schema 2 未经真实 Steam 复测；发布暂停。

## 8. 未做 / 剩余风险（明确）

1. **没有**用最终版本在克隆容器重复“原版→安装→卸载→重装”四轮的真实 Steam 测试（审核建议执行顺序 3）。
   本轮只做了 `test-ops` 临时假容器模拟 + `test-bindloopback` 网络本机回环测试；不替代真实 Wine 集成。
2. **没有**把 schema 2 应用到 live `game`；它仍运行审核前 schema 1 安装（保持可用、未重启）；`backup/` 未动。
   新 install/uninstall 遇到旧布局会 exit 8 并不改动。迁移步骤见 `README.md` 第 4.3 节（先确认前提，再用审核前卸载脚本）。
3. 跨版本兼容、长时间稳定性、游戏启动/下载/完整功能未验；5 分钟连续观察只有一次。
4. “原版仍可启动”在模拟测试里是“旧 current/config/旧 runtime 逐字节不变”的结构性证明（无真实 Wine 启动）。
5. 只测试了 macOS 27.3 / Apple Silicon / CrossOver 26.2.0.39821；其它版本不保证。
6. 对外发布可执行安装包仍暂停；release 是白名单源码，未上传任何地方。
