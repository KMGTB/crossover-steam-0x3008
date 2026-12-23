> **发布版说明** — 本发布不含 `test-*/results/` 原始结果（只保留了 RESULTS.md / 本文汇总）；文中 `results/...` 路径指原审计工作区；跑相应 `run-tests.sh` 会在本地重新生成。

# 测试汇总（脱敏）

环境：macOS 27.3 (26C62) / Apple Silicon + Rosetta 2 / Apple clang 21.0.0 / 系统 Python 3.9.23 /
CrossOver 26.2.0 (26.2.0.39821)（仅作为被模拟对象）。日期：2026-12-23（CST）。工作目录为仓库根。  
**这些是模拟/合成 fixture 测试，不是真实 Steam 登录、商店、游戏库或游戏启动测试。**

## 1) test-bindloopback — 142 CHECK PASS / 0 FAIL / 0 SKIP

- 结果：`test-bindloopback/results/20261223-213522/run.log`（`results/latest` 指向它）；exit_code = 0。
- 旧 run（审核前 93 项）保持：`test-bindloopback/results/20261223-195935/`。
- `dylib` 新 sha256：`0fe69dd235d6e5612c9c72822dd1c59cf8ba0312402382d0ac16485f32b88732`；universal x86_64+arm64，ad-hoc 签名。
- 覆盖：`nonblock` 基线 vs interposer（30 次）、IPv4/IPv6/IPv4-mapped loopback、非 loopback、已绑定、UDP、AF_UNIX、
  探针失败、原错误保留、bind 失败回退、并发日志、logging unset/unwritable、Rosetta x86_64。
- 本轮新增：
  - `badaddr`（18a/18b）：len 0 / 1 / NULL+0 / AF_INET len 2,8,15 / AF_INET6 len 8,27，日志开与关；不崩、无超读；
    日志开：3 `invalid-address` + 5 `address-too-short`，无 `dst=`，0 malformed。
  - 日志上限 19a/19b/19c：`CX_BINDFIX_LOG_MAX_BYTES` 2048 → 2035 字节/16 行、0 malformed、之后不增；16 → 0 字节（不写半行）；非法值回退默认。
  - wrapper 20a–20e：默认关（无 `CX_BINDFIX_LOG`、无日志文件）；`CXFIX_LOG=1` 开启（bindfix.log + invocation log）；
    显式 `CX_BINDFIX_LOG` 被保留；invocation log 256 上限。
- 合计：216 prebind / 212 prebind-result / 15 skip / 3 bind-failed / 3 bind-failed-result（449 行，0 malformed）；
  216≠212 来自 19a 上限在 prebind 与 result 之间截断（除 19a 外 206/206）。

## 2) test-ops — 18 tests OK

- 结果：`test-ops/results/20261223-213938/run.log`（`results/latest`）；`exit_code = 0`。
- 覆盖表见 `test-ops/README.md`（01 roundtrip、02 预存目录冲突、03/04 [Wine] 段、05 路径冲突、06 用户配置保留、
  07 改 block、08 缺快照、09 新增文件保留、10 幂等重装、11 故障注入、13 升级/旧版保留、14 运行中拒绝、15 锁、
  16 旧布局检测、17 改 manifest 对象、18 help/status、19 越界 manifest 路径）。
- fixture：临时 `CROSSOVER_APP`（clang 编译的空 Mach-O stub + 最小 `lib/wine` + `Info.plist`）+ 临时 bottle；
  不调用真实 Wine、不触碰 live `game` / `backup` / `CrossOver.app`。

## 3) test-proxy — 131 CHECK PASS / 0 FAIL / 0 SKIP

- 结果：`test-proxy/results/latest/run.log`（`20261223-214251`）；exit_code = 0。
- `test-proxy/run-tests.sh`（bash wrapper）+ `run_tests.py` + `stub/.../bin/wine`（stub wine 只改合成 `user.reg`）。
- 覆盖：四项原值+类型+缺失状态快照（missing3 / all4 两种 fixture）、set→unset 精确还原（缺失被删除而不是写默认值）、
  `CROSSOVER_BOTTLES_DIR` 自定义目录（`CX_BOTTLE_PATH`/`CX_BOTTLE` 一致、同名 decoy 未改）、wine 中途失败回滚、
  读回/`WINEPREFIX` 探针不符回滚、重复 unset exit 0 `already restored`、缺快照非零且不改、`user.reg` 无关行不动、
  坏 bottle 名、set while applied 拒绝、unset 后重 set 新快照等。
- 详细对照见 `test-proxy/RESULTS.md`。

## 4) test-collect — 128 CHECK PASS / 0 FAIL

- 结果：`test-collect/results/20261223-214045/run.log`（`results/latest`）。
- `scripts/collect-baseline.sh` 的参数化、动态端口（日志源端口 → lsof listener peer；listener-only；stale→all loopback；
  `--port` override）、自定义 `--app`/`--bottles-dir`/`--out`、`CX_BOTTLE_PATH` 导出、缺 wine/lsof 的降级、locale 回归。
- 另：一次真实只读采样（写 `/tmp`，未入发布）选到当前 loopback 端口 51869/51899 等（不是 64064）→ 认证动态端口可用；
  本轮没有改 live 容器。

## 5) 审核前记录（未重跑）

- 审核前 `test-bindloopback/results/20261223-195935/run.log`：93 断言通过 / 0 失败 / 0 跳过（审核已复核记录）。
- 审核时 `SHA256SUMS` 15/15 一致、7 个 shell 通过 `bash -n`；审核的独立复测使用临时目录 + 占位运行时（见审核报告第 1 节）。

## 6) 复现（干净源码）

```sh
ops/bindloopback/build.sh          # 先生成 dylib（发布不含二进制）
./test-ops/run-tests.sh
./test-proxy/run-tests.sh
./test-collect/run-tests.sh
(cd test-bindloopback && ./run-tests.sh)   # 会重建 dylib + bltest + wrapper-stub
```

## 7) 限制

- 全部是合成 fixture / 本机回环网络测试；没有真实 Wine/Steam 集成测试；
- `test-proxy` 的 `wine reg query` 输出解析与 `WINEPREFIX` 探针只经 stub 验证（按 Wine reg/query 格式写），真机仍需验证；
- `test-ops` 的“原版仍可启动”为结构性证明（旧 current/config/runtime 未变），没有启动 Wine；
- 没有重跑审核前真实 Steam 的商店/游戏库验证，也没有 schema 2 的克隆容器四轮测试。
