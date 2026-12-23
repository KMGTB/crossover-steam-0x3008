# test-ops — schema 2 安装/卸载模拟回归

`test-ops/run-tests.sh` → `run-tests.py`（Python stdlib unittest，无需第三方包）。

**不碰真实容器**：自建临时 CrossOver app（`clang` 编译的空 Mach-O stub 作为 `wineloader` / `wineserver`，
最小 `lib/wine` 树 + `Info.plist`）和若干临时 bottle，通过 `CROSSOVER_APP` / `CROSSOVER_BOTTLES_DIR` 指过去。
不调用 Wine、不启动 Steam、不读 `backup/`、不碰 `~/Library/.../Bottles/game`。

```sh
./test-ops/run-tests.sh            # 最新结果：test-ops/results/latest/run.log
CXFIX_TEST_KEEP=1 ./test-ops/run-tests.sh   # 保留临时 fixture 供排查
```

最近一次：**2026-12-23 21:39:38 CST，18 tests, OK**（`test-ops/results/20261223-213938/run.log`，exit_code=0）。

## 覆盖（对审核整改验收点）

| 测试 | 场景 / 断言 |
|---|---|
| 01 install_uninstall_roundtrip | 正常安装→`verify`→卸载；config 逐字节回到原样；cxfix 目录消失；manifest 覆盖 runtime 全部文件/链接/目录；两处 `wineserver.real` `codesign --verify`；预存文件哈希不变；第二次 uninstall exit 0 `already uninstalled` |
| 02 preexisting_dirs_not_deleted | 审核 P0 原复现：预放 `drive_c/lib/wine/keep`、`drive_c/bin/keep` → install 预检 exit 3，**什么都不写**，两个 keep 仍在、内容不变；移除冲突后可正常安装卸载 |
| 03 existing_wine_section_conflict | 已有非本项目 `[Wine]` 段 → exit 3，配置/树完全不变 |
| 04 comment_only_wine_is_not_a_section | `;[Wine]` / 注释里的 BinPath 不算有效设置 → 可安装；卸载还原到含注释的原文 |
| 05 path_conflicts_and_bad_names | `cxfix` 是普通文件 / 指向外部的符号链接、`drive_c` 是符号链接、state.json 是符号链接、cxbottle.conf 是符号链接 → exit 3 且不写；`../evil` / `a/b` bottle 名 → exit 2；外部目标目录不动 |
| 06 uninstall_preserves_user_config_added_after_install | 安装后追加 `[UserAddedLater]` → 卸载保留用户配置、移除 block、配置里无 cxfix 悬空路径 |
| 07 modified_block_keeps_runtime_and_fails | `[Wine]` block 被改 → uninstall exit 3，运行时/state/current 保留，config 保持用户修改；恢复 block 后重试成功 |
| 08 missing_snapshot_keeps_runtime_nonzero | 删 `config-block.txt` → uninstall exit 6，运行时/配置保留 |
| 09 added_file_preserved_and_uninstall_succeeds | 安装后在 runtime 内/`cxfix` 根新增文件 → 卸载成功、文件保留、`state.phase=uninstalled`、`preserved_paths` 记录；再次 uninstall exit 0；**有残留时仍能重装**（新版本目录）并再次卸载 |
| 10 reinstall_is_idempotent | 同 build 再装一次 → `already installed`，config/manifest/state 字节不变，block 仍恰好 1 个 |
| 11 fault_injection_rolls_back_fresh_install | `CXFIX_TEST_FAULT=copy/sign/verify`：安装非零退出，树/配置完全回滚（与安装前 snapshot 逐项相等），无锁/无 cxfix；之后正常安装仍成功 |
| 13 upgrade_with_new_build_value | 改 `Info.plist` build 后先注入 `sign` 失败 → 旧 runtime/current/config/state 不变、无 stagging 残留；再正常升级 → 新 runtime 生效、旧版本保留、`previous_runtime_ids` 含旧 id、跨版本 manifest verify OK；uninstall 清空 |
| 14 running_bottle_is_refused | 有进程 cwd 在 bottle（`lsof` 可见）→ install exit 4 / uninstall exit 4，不写/不删 |
| 15 lock_blocks_concurrent_operation | 另一进程持 `.cxfix.lock` `flock` → install exit 5；释放后(留下 stale 文件)可正常安装卸载 |
| 16 legacy_layout_detected_and_untouched | 有旧 schema 1 指纹（`drive_c/cxbin/cxfix-installed.txt`）→ install/uninstall exit 8，树完全不变 |
| 17 modified_manifest_object_refuses_uninstall | manifest 记录的文件被改一个字节 → uninstall exit 3 保留 config/state；还原字节后重试成功 |
| 18 help_and_status | install `--help` exit 0；`cxfix.py status` 对未安装 bottle 输出 not installed |
| 19 unsafe_manifest_path_rejected | 篡改 manifest 路径为 `drive_c/../outside`（并同步 state 的 manifest sha）→ uninstall exit 3 `unsafe manifest path`，不删外部文件 |

其它：退出码契约见 `README.md `2.4；`CXFIX_TEST_FAULT` 是仅测试用的故障注入钩子（生产不设置）。

**边界**：占位运行时 + 假 `lib/wine` 只验证脚本逻辑（文件操作、哈希、权限、退出码、回滚），不验证真实 Steam/Wine 是否启动成功；
“原版仍可启动” 在本套件里以“旧 current/config 未变 + 旧 runtime 目录逐项不变”间接证明，没有真的跑 Wine。
