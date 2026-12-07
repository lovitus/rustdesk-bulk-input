# 性能优化补丁（`perf_ext`）排查与剥离手册

本仓库的 Rust 性能优化补丁（`PATCH_REV = 11`，初始引入 commit `87266a6`）采用**与原 Dart 批量输入 / 多会话切换补丁完全隔离的架构**：

- 不触碰 `*.proto`、`src/flutter_ffi.rs`、`Cargo.toml` / `Cargo.lock` 与任何 `flutter/**` Dart 文件；
- 所有核心逻辑集中在独立目录 `overlay/rust/` 与独立脚本 `scripts/apply_perf.py`；
- 与原 `bulk-input` / `multi-session` 补丁零耦合，支持**秒级热关停、按模块关闭、一键 `git revert` 或手工彻底剥离**。

---

## 一、零重编热回退（环境变量实时开关）

如果实测发现某项优化导致卡顿、拖拽异常、兼容性问题或意外重启，**无需重新编译**，先通过环境变量关闭对应模块做二分排查：

| 环境变量 | 作用 | 默认值 |
|---|---|---|
| `RD_PERF_DISABLE=1` | **总开关**：一键关闭全部 `perf_ext` 与 `TCP_NOTSENT_LOWAT` 与软编 AV1 禁用，100% 退回上游行为 | 未设置（开启优化） |
| `RD_PERF_NO_COALESCE=1` | 关闭客户端/被控端/macOS GCD 全部鼠标采样合并与悬停整形 | 未设置 |
| `RD_HOVER_COALESCE_MS=0` | 仅关闭 4ms（250Hz）悬停尾沿整形，保留拥堵积压合并（拖拽与游戏相对模式本身恒为 0ms） | `4`（范围 `0..=16`） |
| `RD_PERF_NO_PRIO=1` | 关闭控制面优先队列（恢复与剪贴板/文件同 FIFO） | 未设置 |
| `RD_PERF_NO_POST_SEND_NOTIFY=1` | 将 `notify_video_frame_fetched` 退回上游写前通知 | 未设置 |
| `RD_NOTSENT_LOWAT=0` | 关闭 macOS/Android/Linux 的 `TCP_NOTSENT_LOWAT`（可设为 `32768..=262144`） | `65536` |
| `RD_PERF_NO_IDLE_PARK=1` | 关闭 `ServiceTmpl` Condvar 空闲挂起（退回上游固定轮询睡眠） | 未设置 |
| `RD_PERF_NO_WIN_BOOST=1` | 关闭 Windows `timeBeginPeriod(1)`、EcoQoS 禁用与 DXGI 点击唤醒 | 未设置 |
| `RD_PERF_NO_REAPER=1` | 关闭 `--server` 空闲 RSS 自动退出重启 | 未设置 |
| `RD_ALLOW_SW_AV1=1` | 重新允许软件 libaom AV1 编解码 | 未设置（默认禁用软编 AV1） |

**常见生效方式**：
- **Windows（PowerShell 临时验证）**：`$env:RD_PERF_DISABLE="1"; .\rustdesk.exe`（若为系统服务，在“系统环境变量”中添加后重启 RustDesk 服务）。
- **macOS（终端临时验证）**：`RD_PERF_DISABLE=1 /Applications/RustDesk.app/Contents/MacOS/RustDesk`。

---

## 二、按模块局部剥离（保留其余有效优化）

如果只需移除**某一个**子优化，直接编辑 [`scripts/apply_perf.py`](../scripts/apply_perf.py) 的 `apply_perf_patches(up)` 函数，注释掉对应调用，并把 [`PATCH_REV`](../PATCH_REV) 加 1 推送即可：

| 想关闭的模块 | 在 `scripts/apply_perf.py` 中对应位置 |
|---|---|
| TCP `TCP_NOTSENT_LOWAT=64KB` | 注释 `patch_hbb_common(up)`、`patch_rendezvous_mediator_rs(up)` 及 `patch_server_rs` 第 1 段 |
| 空闲服务 Condvar 挂起 | 注释 `patch_service_rs(up)` |
| 60Hz 光标 & macOS GCD 单在途合并 | 注释 `patch_input_service_rs(up)` |
| 被控端优先队列 + 写后背压 + 输入合并 | 注释 `patch_connection_rs(up)`（或只注释其中某一段 `patch_once`） |
| Windows 1ms 定时器 / EcoQoS / DXGI 唤醒 | 注释 `patch_video_service_rs(up)` |
| 客户端鼠标合并与控制面优先 | 注释 `patch_client_io_loop_rs(up)` |
| 软件 AV1 禁用 | 注释 `patch_scrap_codec_rs(up)` |
| 空闲 RSS 自重启 | 注释 `patch_server_rs` 第 3 段（`idle_reaper::start_if_eligible`）及 `patch_connection_rs` 第 1 段（`ActiveConnGuard`） |

---

## 三、彻底剥离全部性能优化补丁（恢复纯 `bulk-input` + `multi-session`）

### 方式 A：推荐——一键 `git revert`（最干净）

由于全部性能优化补丁均落在单个原子 commit `87266a6` 中，与 Dart 补丁零冲突：

```bash
git checkout main
git pull --ff-only origin main

# 1. 回滚性能优化补丁（若后续有额外 perf 修复 commit，按倒序一并 revert）
git revert --no-commit 87266a6

# 2. 若 PATCH_REV 被回退到了旧版本号（如 10），务必改为比当前线上更大的新版本号
#    否则 build.yml 检测到同名 Release 已存在会 skip 构建！
NEW_REV=$(( $(cat PATCH_REV) + 2 ))   # 例如当前已发过 bulk11，则设为 12
echo "$NEW_REV" > PATCH_REV

git add PATCH_REV
git commit -m "revert: remove Rust perf_ext overlay and bump PATCH_REV to $NEW_REV"
git push origin main
```

### 方式 B：手工精准剥离清单（若后续已有其他改动不便直接 revert）

按以下 5 步即可将仓库 100% 还原为纯 Dart 补丁状态：

1. **删除隔离目录与脚本**：
   ```bash
   git rm -rf overlay/rust/ scripts/apply_perf.py tests/perf_ext/
   ```
2. **移除 `scripts/apply.py` 末尾挂载（第 7 节）**：
   删除 [`scripts/apply.py`](../scripts/apply.py) 末尾的：
   ```python
   # ==============================================================================
   # 7. Apply isolated Rust low-latency / CPU / memory performance overlay patches
   # ==============================================================================
   from apply_perf import apply_perf_patches

   apply_perf_patches(up)
   ```
3. **清理 `.github/workflows/build.yml` 中的 Rust 测试步骤**：
   - 删除 `test` job 下的 `- name: Rust perf_ext unit tests` 步骤（`submodules: recursive` 保留无害，也可删掉）；
   - （可选）将顶部 `push.paths` 中的 `tests/**` 移除。
4. **递增 `PATCH_REV`（必须大于已发布过的最大 rev，如 `11 -> 12`）**：
   ```bash
   echo 12 > PATCH_REV
   ```
5. **本地回归校验后推送**：
   ```bash
   # 验证 Dart 补丁仍可对上游幂等应用
   python3 scripts/apply.py <upstream-rustdesk-dir>
   python3 scripts/apply.py <upstream-rustdesk-dir>
   git commit -am "chore: detach Rust perf_ext overlay (PATCH_REV 12)"
   git push origin main
   ```

---

## 四、上游升级导致 `[perf] anchor ... matched 0 times` 时的应急止血

当 RustDesk 上游重构某段 Rust 代码导致每日自动构建在 `test` 门禁报 `[perf] anchor ... matched 0 times` 时：

- **若想先立刻放出最新版本的 `bulk-input` 安装包**：只需临时注释掉 [`scripts/apply.py`](../scripts/apply.py) 末尾的 `apply_perf_patches(up)`（或注释掉 `scripts/apply_perf.py` 中漂移的那一个 `patch_*` 函数），保留其他优化并推送即可；
- 等有空时再对照上游新代码更新 `scripts/apply_perf.py` 中对应的单个锚点字符串即可恢复。

---

## 五、本性能优化补丁触及的完整文件清单（便于审计）

### 仓库内新增文件
- `overlay/rust/hbb_common/perf_ext_net.rs`
- `overlay/rust/perf_ext/mod.rs`
- `overlay/rust/perf_ext/idle_park.rs`
- `overlay/rust/perf_ext/input_coalesce.rs`
- `overlay/rust/perf_ext/prio_rx.rs`
- `overlay/rust/perf_ext/win_boost.rs`
- `overlay/rust/perf_ext/idle_reaper.rs`
- `scripts/apply_perf.py`
- `tests/perf_ext/{mock_base.rs,mock_hbb_common.rs,standalone_tests.rs,net_test.rs}`

### 仓库内修改文件
- `scripts/apply.py`（末尾追加调用 `apply_perf_patches(up)`）
- `.github/workflows/build.yml`（`test` job 增加 `submodules: recursive` 与 Rust 单元测试步骤）
- `PATCH_REV`（`10 -> 11`）
- `README.md`

### 应用到上游 `rustdesk/rustdesk` 的极简钩子文件（共 12 个 `.rs`，0 个 `.proto` / `.dart` / `Cargo.toml`）
- `libs/hbb_common/src/{lib.rs,tcp.rs,proxy.rs}`
- `libs/scrap/src/common/codec.rs`
- `src/{lib.rs,server.rs,rendezvous_mediator.rs}`
- `src/server/{service.rs,input_service.rs,connection.rs,video_service.rs}`
- `src/client/io_loop.rs`
