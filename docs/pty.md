# 原生 PTY 管道协议 v1

`pty-broker ROWS COLS -- PROGRAM [ARG...]` 是由受信任的 App 或 daemon 启动的本地子进程，不监听 socket。程序路径和参数各占独立 argv 项；Android 配置中 `PROGRAM` 是从 `applicationInfo.nativeLibraryDir` 取得的 PRoot ELF 路径。Android 构建产物暂定 `liborca_pty.so`，它是 PIE 可执行文件，不是 JNI 动态库，不调用 `System.loadLibrary`。

双向帧都是 `type:u8 + payloadLength:u32(be) + payload`，不做文本或 base64 转码。单帧负载最多 16,384 字节；多字节整数使用网络序，帧头/负载允许在任意字节处分段。

| 方向 | 字节 | 消息体 |
|---|---|---|
| 客户端 → broker | `I` | 非空终端输入字节（Ctrl-C 是 `03`，由当前终端行规处理） |
| 客户端 → broker | `R` | `rows:u16 + cols:u16`，两者非零 |
| 客户端 → broker | `Q` | 空；停止当前任务的 PTY 会话 |
| broker → 客户端 | `O` | 原始终端字节，包含 stdout/stderr 合并流，可能拆开 UTF-8 字符 |
| broker → 客户端 | `E` | UTF-8 协议错误文本 |
| broker → 客户端 | `X` | `status:u32`；普通退出码或 `128 + signal`，是最后一帧 |

客户端应并发消费 stdout 和诊断 stderr。退出先发 `Q`，持续读到 `X` 再关管道；stdin EOF 也会请求退出。broker 处理外部 `SIGTERM`、`SIGINT`、`SIGHUP`，先给子进程和可见的终端进程组发 TERM，1 秒后发 KILL。主动脱离会话的进程不在该机制的保证范围内。正常退出后最多等待 400 ms 排空 PTY，避免仍持有 slave 的后代使会话一直停留；高延迟读取场景可能丢失尾部输出。只有 pipe 帧中的 `X` 是子程序退出结果：broker 在 `X` 后以 0 退出；无 `X` 即 broker 或传输失败。终端尺寸变化通过 `TIOCSWINSZ` 驱动 `SIGWINCH`。

## 验证与构建

```sh
python3 tests/pty_test.py -v
bash android/scripts/build-pty.sh "$ANDROID_NDK_HOME" \
  android/app/src/main/jniLibs/arm64-v8a
```

第一条由 POSIX 宿主 C 编译器测试 Linux PTY、控制终端、二进制流、分段帧、尺寸变更、Ctrl-C 和退出。第二条要求宿主上能执行 Android NDK Clang，目标 `aarch64-linux-android26`，构建时声明 16 KiB ELF 页对齐。APK 必须保留该可执行文件并配置提取；仍需用 Android 真机确认原生库目录执行、系统设备节点及 SELinux 行为。宿主 PRoot 内的测试不是 APK 测试。
