# 第三方组件

项目自身代码为 MIT。单 APK 或镜像分发时会同时包含下列组件，它们各自的协议独立生效；本项目不复制其代码，但分发者必须履行各自的署名与源码义务。

| 组件 | 用途 | 协议 | 分发义务 |
|---|---|---|---|
| PRoot | 无 root 的 `chroot`/`bind` 用户态实现 | GPL-2.0-or-later | 随包提供许可证与**对应源码**（含你使用的版本与构建脚本），或书面 offer |
| BusyBox（静态） | `ash`、`tar` 等基础工具 | GPL-2.0 | 同上；注意其部分 applet 为单独协议 |
| Ubuntu 24.04 base rootfs | 来宾用户态 | 多协议（GPL/LGPL/Apache/…） | 保留 `/usr/share/doc/*/copyright`，随包提供镜像 SBOM |
| Node.js 24 LTS | 运行 headless daemon | MIT | 保留 LICENSE |
| Flutter / Dart | 客户端框架 | BSD-3-Clause | 应用内 “Licenses” 页面（Flutter 自带 `showLicensePage`） |
| xterm（Flutter 包，P3 引入） | 终端渲染 | MIT | 保留 LICENSE |
| Apache Commons Compress / IO / Lang | rootfs 解包 | Apache-2.0 | 保留 NOTICE |
| AndroidX / Kotlin 运行时 | 平台库 | Apache-2.0 | 随依赖传递 |

## 构建要求

- PRoot 与 BusyBox 作为独立 ELF 放在 `android/app/src/main/jniLibs/arm64-v8a/`，文件名分别改为 `libproot.so`、`libproot-loader.so`、`libbusybox.so` 以匹配 Android 打包规则；它们不是 JNI 库，不通过 `System.loadLibrary` 加载。
- 构建脚本与补丁必须一并保留，否则 GPL 源码义务未满足。
- 商标：仓库与发行名不得使用上游产品名或其图标；“Orca” 作为工作名在公开发布前需完成商标检索并替换为自有名称。
