# Orca Mobile Standalone

独立的 Android 多 Agent 编程工作台（ARM64，Android 8.0+，免 root）。项目代码原创，MIT。当前状态：**本地核心 + Agent 编排 + 原生 PTY + PRoot 启动器 + 真实 ARM64 运行时镜像均已验证；APK 尚未构建、未上真机。** 产品工作流独立实现，不复制参考项目源码、素材或商标；公开发布前需替换工作名并完成商标检索。

## 目录

```text
daemon/                headless 工作台（Node 24 + TS，零运行时依赖）
  main.ts              loopback HTTP、一次性 Bearer、串行化 Git 操作
  workspace.ts         Worktree 生命周期、Diff 解析、行级评论
  agents.ts            BYOS 适配表、权限模式、环境白名单
  sessions.ts          会话状态机、并发准入、评论回送提示词
  pty.ts               broker 帧编解码（协议见 docs/pty.md）
  journal.ts           每任务 JSONL 会话日志（8 MiB 轮转）
  store.ts             SQLite 任务/事件/会话索引
android/native/        pty_broker.c（PIE，经管道说帧协议）
android/app/…/app/     Kotlin：前台服务、终端会话、rootfs 安装器、PRoot argv
runtime/               build-runtime.sh（Docker）与 build-runtime-native.sh（debootstrap）
lib/main.dart          Flutter 入口（引擎启停；三视图在 P3）
lib/core/              纯 Dart 客户端、模型与工作台控制器（无 Flutter 依赖）
tests/                 宿主可执行的回归测试
docs/                  架构、PTY 协议、验证记录
scripts/               契约检查与 APK 构建前置检查
```

## 已实现

- **Worktree**：每个任务独立分支与目录；脏工作区需显式确认；仅快进合并；清理前校验已合并并保留分支。
- **Diff 审查**：结构化 hunk 与新旧行号；评论绑定 Diff 版本，过期拒绝；未跟踪文件列出文件名。
- **本地服务**：仅监听 `127.0.0.1` 动态端口，每次启动生成 256-bit token，拒绝带 `Origin` 的请求。
- **PTY broker**：真实 `openpty`/`forkpty` 语义（`setsid`+`TIOCSCTTY`）、二进制帧、`TIOCSWINSZ`、TERM→KILL 升级、退出码回传。
- **Kotlin 集成**：`specialUse` 前台服务 + 限时 `PARTIAL_WAKE_LOCK`；`PtySession` 帧编解码与增量快照；`GuestCommand` 生成 PRoot argv；`RuntimeInstaller` 校验、预检、staging 原子发布。
- **Agent 编排**：BYOS 适配表（claude/codex/gemini/opencode + 自定义），权限模式逐项校验，环境变量按白名单注入并剔除 loader/Git 钩子；`verifiedAgainst` 为空即表示该 CLI 版本尚未验证，不可宣称支持。
- **会话队列**：全局并发上限（默认 2）、单任务单会话、`queued→starting→running→exited/failed/interrupted/cancelled` 状态机、排队可取消、运行可中断。
- **Diff 审查回送**：评论绑定 Diff 版本，按 id 打包成结构化提示词，超长或多选越界直接拒绝。
- **双份会话日志**：事件同时写 SQLite（游标索引）与 JSONL（可离线读取、断尾容忍、轮转），`/events?source=journal` 可读取。
- **Dart 客户端与控制器**：`lib/core/` 纯 Dart（HTTP、模型、Chat 折叠、`WorkspaceController` 状态机、通道载荷解析），52 项端到端检查。
- **运行时镜像**：`debootstrap` 构建的 Ubuntu 24.04 arm64 rootfs（git/curl/rg/python3/Node 24.11.1），119 MB，SHA256 固定；镜像内经 chroot 拉起 headless 引擎并通过 API 冒烟。安装器对真实归档 9.6 秒装入 14,132 项、软链接全部重定位。
- **Flutter**：引擎状态、启停；通道契约由脚本核对。

## 运行验证

```sh
npm test                                             # 工作台核心（真实 git）
python3 tests/pty_test.py -v                         # C broker（真实 tty）
KOTLINC=… bash android/scripts/test-kotlin-host.sh   # Kotlin↔C 端到端 + PRoot argv
ORCA_JVM_JARS=… bash tests/runtime-installer-jvm.sh  # rootfs 安装器
DART_SDK=… bash scripts/test-dart.sh                 # Dart 客户端 + 控制器（52 项）
bash tests/real-runtime-check.sh /tmp/runtime-out     # 真实镜像装入安装器
bash tests/runtime-smoke.sh /tmp/orca-rootfs          # 镜像内启动引擎
python3 scripts/verify-contracts.py                  # 清单/通道/路由契约
bash scripts/build-apk.sh                            # 前置检查，缺依赖会明确指出
```

逐项结果与未验证范围见[验证记录](docs/verification.md)。

## 构建 APK 需要自备

1. Flutter SDK（x64 Linux/macOS/Windows 主机）与 Android SDK。
2. Android NDK r27+：`android/scripts/build-pty.sh` 产出 `liborca_pty.so`。
3. PRoot 与静态 BusyBox 的 arm64 构建（GPL，独立二进制，见 [THIRD-PARTY](THIRD-PARTY.md)）。
4. `runtime/build-runtime.sh` 产出的 `ubuntu-arm64.tar.gz` 与 `.sha256`，放入 `android/app/src/main/assets/runtime/`。
5. `android/gradlew`（`gradle wrapper --gradle-version 8.14.3`）。
6. PRoot：`android/scripts/build-proot.sh` 会先交叉编译 talloc 再构建 `termux/proot`（GPL）。该脚本尚未在本机执行过，CI 首次运行可能仍需调整。

## 阶段

- **P1 完成**：本地 daemon、Worktree、Diff 审查、SQLite 事件。
- **P2 进行中**：PTY broker 与 PRoot 启动器已接入服务并宿主验证；待 NDK 构建、真实 rootfs、真机保活与 native 目录执行验证。
- **P3 进行中**：daemon 侧适配表、队列、评论回送与 Dart 客户端已完成并验证；Flutter 三视图与 xterm 终端待做。
- **P4 待做**：签名侧载 APK、真机矩阵、可选远程模式。APK 装配见 `.github/workflows/android.yml`（x64 runner）。

架构与验收门槛见[架构说明](docs/architecture.md)，终端协议见[PTY 协议](docs/pty.md)，当前交付状态与拿 APK 的步骤见[交付说明](docs/handover.md)。
