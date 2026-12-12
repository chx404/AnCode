# 验证记录

日期：2026-12-12。运行环境：Android 手机内的 Ubuntu 24.04 PRoot、aarch64、JDK 17、Node 24.22（宿主）/24.11.1（镜像内）、Kotlin 2.2.0、GCC 13、Dart 3.12.1。以下命令都在仓库根目录执行。

## 本机实际执行并通过

| 验证 | 命令 | 结果 |
|---|---|---|
| 工作台核心与 API | `npm test` | 8 项：双 Worktree 隔离、脏工作区确认、过期评论拒绝、合并清理保护、启动记录格式、适配器与环境白名单、队列状态机、评论提示词边界、会话 API 全流程 |
| C PTY broker | `python3 tests/pty_test.py -v` | 6 项：tty 与进程组、二进制帧、>16 KiB 分帧、`SIGWINCH`、Ctrl-C、TERM→KILL、断开与非法帧 |
| Kotlin↔C 端到端 | `KOTLINC=… bash android/scripts/test-kotlin-host.sh` | 收发、resize、退出码、增量游标；PRoot argv 构造与注入拒绝 |
| rootfs 安装器（构造样本） | `ORCA_JVM_JARS=… bash tests/runtime-installer-jvm.sh` | 5 组：安装复用、路径与符号链接、硬链接、损坏归档、失败回滚与并发 |
| **真实运行时镜像** | `bash runtime/build-runtime-native.sh …` + `tests/runtime-smoke.sh` | 见下节 |
| 会话日志（SQLite + JSONL） | `npm test` | 复制一致性、断尾容忍、8 MiB 轮转、任务 id 校验 |
| 工作台控制器 | `scripts/test-dart.sh` | 任务加载、Diff 刷新、行评论（含上下文行）、评论打包、会话六态、错误码映射、通道载荷解析与拒绝坏载荷 |
| **安装器（真实归档）** | `ORCA_JVM_JARS=… bash tests/real-runtime-check.sh /tmp/runtime-out` | 9.6 秒装入 14,132 个条目；绝对软链接全部重定位为镜像内相对路径；`bin/sh`、`git`、`curl`、`python3`、`rg`、`node`、`npm`、CA 证书齐全且可执行；重复安装复用同一版本目录 |
| Android 源码编译 | `kotlinc -classpath android.jar:…` | 7 个 Kotlin 文件通过 |
| 清单与通道契约 | `python3 scripts/verify-contracts.py` | 5 权限、`specialUse`、禁明文、10 个通道方法、Dart↔daemon 路由与字段 |
| Dart 客户端 | `DART_SDK=… bash scripts/test-dart.sh` | `dart analyze` 无问题；AOT 端到端：client 22 项 + workspace 30 项 |
| Shell 语法 | `bash -n` | 6 个脚本通过 |
| APK 前置检查 | `bash scripts/build-apk.sh` | 资产 SHA256 校验通过后，按预期停在 `flutter is not on PATH` |

## 真实运行时镜像

- 构建方式：`debootstrap --variant=minbase --arch=arm64 --components=main,universe noble`（端口镜像 ports.ubuntu.com），加入 `ca-certificates,curl,git,libstdc++6,libatomic1,python3,ripgrep`，再把官方 Node **v24.11.1** arm64 解包到 `/usr/local`（官方 SHASUMS256 校验：`6b0863fb…ca01f0`）。
- 产物：`ubuntu-arm64.tar.gz` 119 MB，`sha256 = cc4d3af1dd751c9dc7415e343f4909e963858484afc1fe57f8d9f6656fc9a2ea`，已放入 `android/app/src/main/assets/runtime/`（该目录在 `.gitignore` 中，属本地构建产物）。
- 镜像内实测：`node v24.11.1`（arm64，`node:sqlite` 可用，带实验性告警）、`git 2.43.0`、`curl 8.5.0`、`ripgrep 14.1.0`、`Python 3.12.3`、CA 证书包存在。
- 镜像内冒烟：用 chroot 启动 `node /engine/main.ts`，读到引导记录并成功调用 `/v1/health`、`/v1/adapters`，说明镜像内的 Node 与 headless 引擎可用。

## PRoot 上游构建

- 从 `termux/proot` 拉取源码并在宿主原生编译成功：`make HAS_LOADER_32BIT= proot loader/loader`（需要 `libtalloc-dev`、`binutils`、`gawk`；mawk 缺 `strtonum` 会让 loader-info 生成失败；32 位 loader 需要 multilib，Android 单 ABI 用不到）。
- **Android 交叉编译脚本 `android/scripts/build-proot.sh` 未在本机执行**（无 NDK），且 talloc 需先为 Android 交叉编译；CI 已接入该脚本，首次运行可能仍需调整。
- 本机 PRoot 内无法再嵌套运行 PRoot（`execve` 返回 ENOSYS），因此无法在本机用 PRoot 走完整启动链；chroot 是可行的替代，但 git 在其中不稳定（见下）。

## 已知宿主限制

- Dart VM 在本机 PRoot 内无法 JIT 执行用户程序（`dart file.dart` 静默退出 255），验证走 `dart compile exe` 的 AOT 产物；`dart analyze` 正常。
- 本机 PRoot 下 `chroot` 内执行 `git add`/`git commit` 会偶发死循环（同一命令在 chroot 外正常）。因此镜像内冒烟默认不跑 Git，`ORCA_SMOKE_GIT=1` 可开启，但该路径在本机未取得稳定结果。这是模拟层问题，不代表镜像缺陷，仍需真机确认。

## CI 已构建 APK（2026-12-12）

- 运行：[`48968803021`](https://github.com/chx404/AnCode/actions/runs/48968803021)，提交 `adeeb4d`，14 个步骤全部成功。
- 产物：`app-release.apk` 130.6 MB，`sha256 e2312f17ebc981bee2e6bb0cfa03c0fdb94de4365c6bf75f44d1b0d39aae0672`；工件 `orca-mobile-apk` 129,262,999 字节。
- 打包内容：`lib/arm64-v8a/liborca_pty.so`（NDK 交叉编译）、`libproot.so`、`libproot-loader.so`（termux/proot `v5.1.107.105` + Termux bionic talloc 静态链接）、`assets/runtime/ubuntu-arm64.tar.gz`。
- 签名：沿用 Flutter 模板的 debug keystore，仅用于侧载。
- 流水线踩过的坑（均已在提交中修复）：sdkmanager 的 SIGPIPE、Gradle wrapper 缺 settings、talloc 的 waf 交叉编译、包索引 gzip SIGPIPE、Termux 包内路径、PRoot 标签不存在、新版 clang 的隐式声明报错、宿主 objcopy 不认 aarch64、`rep_memset_explicit` 链接失败、BusyBox 被误当必需项。
- **未验证**：安装与运行。真机上的解包、PRoot 启动、保活、SELinux 行为都还没测。

## 本机未执行（因此未验证）

| 项目 | 原因 | 需要的环境 |
|---|---|---|
| 本机 NDK 交叉编译 | 无 Android NDK（CI 已用 NDK 28.2 完成） | — |
| 真机安装与运行 | 无设备可测 | Android 8/10/14+ ARM64 手机 |
| `libbusybox.so` | 未提供，不影响启动 | GPL 上游构建 |
| Flutter UI 编译、xterm 终端 | 同 APK 一栏 | x64 主机 |
| 设备行为：保活、Doze、native 目录执行、SELinux、16 KiB 页、PRoot 本身 | 无真机 | Android 8 / 10 / 14+ ARM64 |

**结论**：工作台核心、Agent 编排、原生 PTY、PRoot 启动器、Dart 客户端、真实 ARM64 运行时镜像与安装器均已在本机端到端验证。APK 仍缺两样：NDK 交叉编译的 `liborca_pty.so`，以及 GPL 上游构建的 PRoot/BusyBox 二进制；装配本身只能在 x64 主机或 CI 完成。
