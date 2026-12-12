# 交接说明（给下一位接手的人 / 模型）

最后更新：2026-12-12。仓库：`https://github.com/chx404/AnCode`（公开，main 分支，提交 `6a33d86`）。

## 一分钟看懂现状

手机上的 APK 能装能启动，卡在**运行时解包**。刚定位并修复了一个 Android 特有的问题：app 私有目录里 `Files.createLink` 会失败（SELinux/文件系统），导致 `runtime_install_failed: …/perl5.38.2 -> …/perl`。修法是失败时退化为复制（`RuntimeInstaller.linkOrCopy`）。**这个修复已推送（`6a33d86`），但还没有经过一次 CI 构建、也没有在手机上验证。**

## 已经验证通过的

| 层 | 证据 |
|---|---|
| daemon（真实 Git + HTTP） | `npm test` → 10 项 |
| 原生 PTY broker | `python3 tests/pty_test.py -v` → 6 项 |
| Kotlin↔C + PRoot argv | `android/scripts/test-kotlin-host.sh` → 2 组 |
| rootfs 安装器（构造样本） | `tests/runtime-installer-jvm.sh` → 5 组 |
| Dart 客户端 + 控制器 | `scripts/test-dart.sh` → 52 项（需 `DART_SDK`） |
| Android 全量编译 | `kotlinc -classpath android.jar:…` → 0 error |
| CI 构建 APK | run `48968803021` / `48973874476` / `48976691055` 全绿 |
| APK 内容 | `assets/runtime/ubuntu-arm64.tar.gz.bin`（gzip 魔数正确）、`libproot.so`、`libproot-loader.so`、`liborca_pty.so`，v2 签名 |

## 未验证 / 待做（按优先级）

1. **用新提交重建 APK 并装到手机验证**：本地已装的是 `0680648`（含诊断信息），需要重装 `6a33d86` 的构建。CI 触发方式见下。
2. 装好后确认：引擎进入 `ready`、终端能开、Git 能用。错误码形如 `missing_native_*` / `runtime_*` / `daemon_boot_*`，新版本会把具体原因接在冒号后面。
3. **CI 每次生成新的 debug keystore** → 每次升级都要卸载旧版、数据全丢。应把 keystore 固化（base64 存 secret 或 `signingConfig` 指向仓库内的测试密钥）。
4. **APK 体积 124 MB**，其中 123 MB 是 rootfs。GitHub 工件存储在部分网络下只有 ~90 KB/s，传输很痛苦。可考虑：换 xz/zstd（123→约 70 MB）、或首次启动按需下载 rootfs、或从镜像里剔除 npm/corepack（约 40 MB）。
5. Flutter 三视图与 xterm 终端尚未接入；`lib/core/` 里的客户端与 `WorkspaceController` 已就绪且测试通过，只差界面绑定。
6. `libbusybox.so` 未提供（可选，不影响启动）。

## 常用命令

```sh
# 本地回归
cd orca-mobile-standalone && npm test
python3 tests/pty_test.py -v
KOTLINC=/tmp/orca-android-tools.N9TK18/kotlinc/bin/kotlinc bash android/scripts/test-kotlin-host.sh
ORCA_JVM_JARS=/tmp/orca-installer-jars ORCA_KOTLINC=/tmp/orca-android-tools.N9TK18/kotlinc/bin/kotlinc bash tests/runtime-installer-jvm.sh
DART_SDK=/tmp/orca-dart/dart-sdk bash scripts/test-dart.sh

# 触发构建（需要 GitHub token，见下）
curl -X POST -H "Authorization: Bearer $TOKEN" -H "Accept: application/vnd.github+json" \
  https://api.github.com/repos/chx404/AnCode/actions/workflows/android.yml/dispatches -d '{"ref":"main"}'

# 拉取最新 APK（工件需鉴权；公开直链可用 nightly.link）
https://nightly.link/chx404/AnCode/actions/runs/<RUN_ID>/orca-mobile-apk.zip
```

CI 工件下载走 Azure，实测 ~90 KB/s；`nodejs.org`、`storage.flutter-io.cn` 等源约 4 MB/s，选源时可参考。

## 踩过的坑（都已修在代码里，别重复踩）

- `aapt2` 会把资产文件的 `.gz` 去掉并解压 → 运行时镜像必须以 `…tar.gz.bin` 命名，安装器常量同步。参见 [SO 讨论](https://stackoverflow.com/questions/4666098/why-does-android-aapt-remove-gz-file-extension-of-assets)。
- `yes | sdkmanager --licenses` 会因 SIGPIPE 让 `pipefail` 判死 → 用 `( yes || true ) |`。
- Gradle 8 在没有 settings 文件的目录里拒绝执行任何任务。
- PRoot 的 talloc：Samba 的 waf 交叉编译太麻烦，改用 Termux 的 bionic 静态 talloc；它引用了 `rep_memset_explicit`（新 bionic 符号），需要用兼容实现补上。
- 新版 NDK clang 把隐式函数声明当错误；宿主 `objcopy` 不认 aarch64（要用 NDK 的 `llvm-objcopy`）。
- PRoot 标签是 `v5.1.107.105`（不是 `v5.1.107`）。
- 本机（aarch64 PRoot）无法嵌套运行 PRoot（`execve` ENOSYS），chroot 里 git 偶发死循环 → 真机验证不可替代。

## 环境备忘

- 本机：Android 手机内 Ubuntu 24.04 PRoot、aarch64、JDK 17、Node 24.22、Kotlin 2.2.0、Dart 3.12.1（`/tmp/orca-dart/dart-sdk`，Dart VM 在本机 PRoot 下无法 JIT，只能 `dart compile exe`）。
- JVM 依赖：`/tmp/orca-android-tools.N9TK18`（kotlinc + android.jar + 依赖）、`/tmp/orca-installer-jars`（commons-compress/io/lang3）。
- 本机构建的真实 rootfs：`/tmp/orca-rootfs`（434 MB）、产物 `/tmp/runtime-out`。
- **安全**：之前为推进 CI 使用过一个 GitHub PAT（`ghp_…`），已在对话中明文出现过，**务必撤销重发**。新 token 建议只给 `chx404/AnCode`，权限 Contents + Actions 读写。
