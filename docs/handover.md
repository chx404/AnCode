# 交付说明（2026-12-12）

## 一句话状态

工作台核心、Agent 编排、原生 PTY、PRoot 启动器、真实 ARM64 运行时镜像、Dart 客户端与状态机**均已在本机端到端验证**；**APK 未构建、未上真机**，这一步需要 x64 主机或 CI，本机（aarch64 + PRoot）无法完成。

## 已交付并能复现

| 层 | 文件 | 证据 |
|---|---|---|
| 工作台 daemon | `daemon/*.ts` | `npm test` → 10 项（真实 Git、双 Worktree、Diff、评论、队列、适配器白名单、JSONL 日志） |
| 原生 PTY | `android/native/pty_broker.c` | `python3 tests/pty_test.py -v` → 6 项（真实 tty、二进制帧、resize、Ctrl-C、TERM→KILL） |
| Android 层 | `android/app/src/main/kotlin/dev/orcamobile/app/*.kt` | `android/scripts/test-kotlin-host.sh` → Kotlin↔C 端到端 + PRoot argv 2 组；对着 `android.jar` 全量编译通过 |
| rootfs 安装器 | `RuntimeInstaller.kt` | 构造样本 5 组 + 真实归档 14,132 项 9.9 秒装入、软链接全部重定位 |
| 运行时镜像 | `runtime/build-runtime-native.sh`（debootstrap） | Ubuntu 24.04 arm64 + Node 24.11.1，119 MB，`sha256 cc4d3af1…c9a2ea`；镜像内 `runtime-smoke.sh` 拉起引擎并通过 API |
| Dart 客户端 | `lib/core/*.dart` | `scripts/test-dart.sh` → 52 项（client 22 + workspace 30），`dart analyze` 干净 |
| 契约 | `scripts/verify-contracts.py` | 权限、`specialUse`、禁明文、通道方法、Dart↔daemon 路由与字段一致 |

代码约 3,700 行（不含运行时镜像与依赖）。许可证：项目 MIT；PRoot/BusyBox 为独立 GPL 二进制，见 `THIRD-PARTY.md`。

## 拿 APK 的两条路

1. **CI（推荐）**：推送仓库后手动触发 `.github/workflows/android.yml`。它会装 Flutter 3.35.3、NDK 27、Android 36，跑 `build-pty.sh`、`build-proot.sh`、Docker 建 rootfs、`build-apk.sh`，产出 `orca-mobile-<sha>.apk`。首次运行预计 20–40 分钟，`build-proot.sh` 可能需要调整（见下）。
2. **本机 x64 环境**：装 Flutter + Android SDK + NDK，把 `runtime/build-runtime-native.sh` 或 Docker 版产出的镜像放进 `android/app/src/main/assets/runtime/`，然后 `bash scripts/build-apk.sh`——它会逐项检查前置条件并在缺失时明确报错。

## 明确的未完成项

| 项 | 状态 | 为什么 |
|---|---|---|
| APK 装配 | 未执行 | 本机 aarch64；Flutter 官方 Linux SDK 只有 x64，`aapt2` 亦为 x64 |
| `build-proot.sh` Android 交叉编译 | 未执行 | 无 NDK；脚本先交叉编 talloc 再编 PRoot，CI 首次跑可能需要调整 |
| `libbusybox.so` | 未提供 | GPL 上游构建，缺它不影响引擎启动，只少部分 applet |
| Flutter 三视图与 xterm | 未写 | 无 Flutter SDK，写了也无法编译验证；控制器与模型已备好（`lib/core/`） |
| 真机验收 | 未做 | 保活、Doze、native 目录执行、SELinux、16 KiB 页均需设备 |

## 本机环境已知限制（复现时会遇到）

- 本机 PRoot 内 Dart VM 无法 JIT，Dart 验证走 `dart compile exe` 的 AOT 产物。
- 本机 PRoot 内无法嵌套运行 PRoot（`execve` → ENOSYS），chroot 可替代但 `git add/commit` 偶发死循环，故镜像内冒烟默认跳过 Git（`ORCA_SMOKE_GIT=1` 可开）。

## 建议的下一步顺序

1. 在 CI 上跑通 `build-proot.sh`，确认 `libproot.so` / `libproot-loader.so` 产出并具备 16 KiB 页对齐。
2. 用 CI 产物在 Android 10 与 14+ 真机上验证：首次解包、终端、resize、Ctrl-C、切后台保活、任务中断恢复。
3. 绑定 `WorkspaceController` 到 Flutter 三视图，接入 xterm 渲染与结构化 Chat。
4. 补 `libbusybox.so`、签名与发布物料（SBOM、GPL 对应源码、商标替换）。
