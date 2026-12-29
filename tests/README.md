# 本地回归

在仓库根目录选择一条命令执行。脚本不会安装到真机，也不会部署服务。

| 命令 | 覆盖范围 |
| --- | --- |
| `tests/check.sh` | 网页、Service Worker、管理页、订阅与缩略图服务、签名通知逻辑 |
| `tests/check.sh browser` | Chrome 多标签刷新、IndexedDB、离线升级、gzip、分段读取、长列表滚动与键盘焦点 |
| `tests/check.sh ios-unit` | iOS 模型、解析、同步、封面、播放、下载和文件预览的 XCTest |
| `tests/check.sh ios` | 全部 iOS 单元和界面测试，包括断网重启、连播、搜索、阅读和视频 |
| `tests/check.sh release` | 编译 iPhone 设备版 Release，关闭签名 |

## 依赖和隔离

- 快速测试使用 Node.js 自带的测试运行器、Python 3 与 Pillow。已用 Node.js 24 和 Python 3.14 验证。通知、上游请求和缓存写入由测试替身或临时目录接管。
- 浏览器测试使用 Node.js 24 和已安装的 Chrome 或 Chromium。macOS 默认从「应用程序」启动 Google Chrome，其他平台默认尝试 `chromium`。可通过 `CHROME_BIN` 指定可执行文件。测试仅在临时用户目录中运行，启动独立回环服务，结束后清理该目录。
- iOS 使用 Xcode、iOS Simulator 和项目锁定的 Swift 包。首次构建可能需要联网下载依赖。测试默认新建一台 iPhone 17 Pro，退出时只删除新建的模拟器。可用 `PODCAST_SIMULATOR_TYPE` 指定本机可用的机型，例如 `iPhone-SE-3rd-generation`。
- iOS 单元测试跳过常规启动刷新。界面测试按用例在回环地址启动临时服务。测试构建将默认服务地址设为回环地址并清空 SMB 预填值。界面测试串行执行，一轮约 20 分钟。
- 视频测试优先使用已有的 `ios/build/reader-bg-video.mp4`。文件缺失时，脚本用本机 FFmpeg 生成一段 24 秒的纯色静音视频。未安装 FFmpeg 且没有视频时，两条视频测试会跳过。
- 构建产物默认位于 `ios/build/checks`，可通过 `PODCAST_DERIVED_DATA` 指定其他目录。Release 命令沿用项目构建配置，不运行安装或续签脚本。

这些用例覆盖本地协议与状态切换。实际网络条件、真机后台调度、锁屏和音频中断还需要单独验证。
