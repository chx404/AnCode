# 架构与发布门槛

## 进程与入口

```text
Flutter（Chat / Terminal / Diff）
  ├─ 同进程 MethodChannel → Kotlin（启动、状态、密钥托管）
  └─ loopback HTTP / 事件流 → TypeScript daemon → Git Worktree / SQLite
                            └─ 原生 PTY broker → PRoot → Agent CLI
```

- 后台任务由用户在前台主动开始。前台服务保持通知，Android 14+ 声明 `specialUse` 及用途；`dataSync` 只用于实际同步或下载，不能作为无限会话服务（较新 Android 对其有限额）。任务运行时持有可释放的 `PARTIAL_WAKE_LOCK`，空闲释放；Doze、低内存回收、OEM 电池策略和强行停止都可能终止进程，必须恢复元数据并标记 `interrupted`，不静默重跑 Agent。
- API 26+ / `arm64-v8a`。将 Android NDK 构建的 PRoot、静态 BusyBox 与 PTY broker 按 `lib*.so` 作为提取型原生库打包，使用 `applicationInfo.nativeLibraryDir` 的绝对路径启动；启用原生库提取，并验证 APK 安装后 ELF 的权限及 16 KiB 页兼容性。Ubuntu 用户态 ELF 与 Bionic launcher 是不同产物：把库改成 `.so` 是打包方式，不是任意 app 私有目录的 ELF 执行许可。由 PRoot 所需的加载机制完成兼容性验证，重点探测目标 SDK、SELinux、ptrace、Ubuntu loaders 与多进程信号行为；未通过则不宣称该设备受支持。
- PTY broker 原生创建 master/slave，子进程建立 session/controlling TTY，启动 PRoot + Agent argv；父端设置 `TIOCSWINSZ`，异步读写、限缓冲、回收子进程并处理进程组退出。分开「发送 Ctrl-C 给活动终端」与「停止整个任务」：后者逐级信号 TERM/KILL，测试孙进程回收。禁止通过 shell 字符串拼装用户名、参数或项目路径。
- 本机端口只绑定 `127.0.0.1`，每次 daemon 启动生成新 256-bit token，Kotlin 通过私有启动管道读取；不放 argv、Agent 环境、共享存储或 Android 日志。此 token 用于隔离其他客户端；PRoot 和 Git Worktree 均非安全沙箱，同 UID 的 Agent 不应视作与 App 或其他 Worktree 存在强隔离。项目与自定义 CLI 应当来自信任的来源。

## Runtime

- 私有目录：`files/runtime/<version>/`、`files/engine/`、`files/repositories/`；输入输出通过 SAF 导入/导出，避免把 Git 元数据、Unix 权限、符号链接放在共享存储。
- 单 APK 发布版本默认含 rootfs 资产与内置版本/摘要；可选镜像只分发匹配内置摘要或经签名清单验证的版本。先检查空间、分流校验压缩包，再在新 staging 目录解包，校验完整性后原子切换；维护锁防止重复安装。解包逐项做类型与路径验证，硬链接只指向镜像内部，绝对符号链接按来宾根语义处理，宿主解包时从不沿链接写入，不还原设备节点。默认仅绑定必需路径，不映射共享手机存储。
- 构建脚本支持两种模式：用校验过的 Node 24 Linux ARM64 归档 + Ubuntu 24.04（补齐 apt 包，需网络或内部快照仓库）；或者 `bash runtime/build-runtime.sh --from-image <本地预制 ARM64 镜像> runtime/out` 完全离线导出。它生成 `ubuntu-arm64.tar.gz` 与 SHA256 清单；在产物目录执行 `sha256sum -c ubuntu-arm64.tar.gz.sha256`。发行时固定 Ubuntu 镜像 digest、apt 快照与 Node 版本，记录 SBOM 和构建输入。第三方二进制仍按各自协议分发，随 release 交付 notices 和适用的对应源码/构建材料；项目 MIT 不会覆盖 Ubuntu、GNU、PRoot、BusyBox、Flutter 包等上游协议。

## Agent、审查与事件（P3 目标）

- Adapter 表版本化：允许的可执行文件、参数模板、事件解析器、权限能力映射，逐 CLI/逐版本测试。未知选项与权限模式直接禁用；不把 `auto-edit` 偷换成 `yolo`。密钥 Android Keystore 包装加密，按 adapter 白名单注入；默认 `manual`。自定义 CLI 由设备用户显式添加，默认只有终端模式。
- 每个任务最多一个交互会话，跨任务可并行，设置全局并发上限；队列状态 `queued → starting → running → exited | failed | interrupted`。幂等提交、退出码、重连 cursor、前后台切换、等待中取消与运行中中断都单独测试；同一任务运行时锁住合并/删除。
- 结构化事件与原始字节分开：SQLite 作为任务与索引主存储；版本化 JSONL 保存可恢复的消息事件；PTY 输出按字节帧记录且设置存储上限。若 CLI 仅输出终端文本，降级成 Terminal；不要把 ANSI 屏幕猜测为真实工具审批。Chat 支持 Markdown、代码块与折叠工具事件，不加载外部 HTML/脚本。
- Review 评论绑定 `diff revision + 文件 + hunk + 行号`，变更后显式提示刷新。选中评论由用户确认后打包发送至同 Worktree 的 Agent 会话；评论文本不得拼入命令行。

## 验收顺序

| 阶段 | 可交付物 | 验收门槛 |
|---|---|---|
| P1 本地核心 | daemon、数据库、集成测试 | 在两个真实 Worktree 之间验证改动隔离、过期行评论校验、保护未合并工作与鉴权 |
| P2 Android | runtime 安装器、服务、原生 PTY | API 26/29/34 及当前 Android 的 ARM64 设备：断网首次解包、启动 Git / Node / Python、交互终端、resize、信号、休眠恢复 |
| P3 工作台 | Flutter 手机三视图、横屏分栏、BYOS 多任务 | 每个 CLI 单独确认版本、登录和模式支持；双任务并行、评论回送、后台重连与历史恢复 |
| P4 发行 | 签名侧载 APK、源码材料、校验与测试报告 | 干净手机单 APK 安装验收；Android 16 KiB 页测试；远程模式如交付则另走 TLS 配对且不外放本地端口 |

独立本地运行指 CLI 与工作区均在手机；需要云模型的 CLI 仍需联网与用户自己的凭据。
