# 播客

iOS 客户端和网页播放器共用订阅目录与听播记录。iOS 还支持离线下载、RSS 阅读、FreshRSS 同步和 SMB 文件预览。网页可以作为 PWA 使用，支持键盘播放、置顶和批量标记完播。

iOS 每次进入「文件」都需要通过触控 ID 或面容 ID 验证。多任务卡片会模糊显示文件页面。切换到其他标签或将应用移至后台会重新上锁，关闭当前目录和预览。未设置生物识别时无法进入，应用内不接受设备密码代替验证。

## 本地开发

在仓库根目录运行快速回归。需要 Node.js、Python 3 和 Pillow。

```sh
tests/check.sh
```

网页联调可运行 `tests/check.sh browser`。脚本启动临时 HTTP 服务和独立的 Chrome，自动验证多标签刷新、长列表播放和离线恢复。直接打开 `www/index.html` 缺少同源接口和 Service Worker 环境。

iOS 工程位于 [ios/Podcast.xcodeproj](ios/Podcast.xcodeproj)。安装 Xcode 和模拟器运行时后，用 `tests/check.sh ios-unit` 跑单元测试，或用 `tests/check.sh ios` 同时跑界面测试。测试使用临时模拟器与回环地址。依赖、可选配置和无签名构建见[本地回归说明](tests/README.md)。

## 数据流

| 功能 | 代码与接口 | 发生故障时 |
| --- | --- | --- |
| 节目和单集 | [feeds/app.py](feeds/app.py) 汇总 OPML、TTS 和外部源，提供 `/api/feeds.json` | 单源失败时沿用上次结果。如果启动时没有可用目录，服务返回 503，客户端可继续读本地目录。 |
| 封面 | [thumbs/app.py](thumbs/app.py) 通过 `/thumb` 返回长边至多 600 像素的 JPEG | 同一地址的并发请求共享一次抓取。失败时返回不缓存的占位图。 |
| 播放和同步 | [www/app.js](www/app.js) 和 [Sync.swift](ios/Podcast/Sync.swift) 通过 `/sync/` 交换每台设备的 JSON 文件 | 按单集合并进度与置顶。网页恢复本机备份时，完整读回前暂停覆盖该文件。 |
| 订阅管理 | [www/manage.js](www/manage.js) 和 [Management.swift](ios/Podcast/Management.swift) 使用 `/feeds/api/dashboard` | 读取失败时保留上一次状态。提交超时后不自动重复发出命令。 |

[nginx.conf](nginx.conf) 定义这些同源路径。网页离线缓存保留应用资源与订阅目录，音频离线下载由 iOS 客户端提供。`sync/*.json` 是收听记录，和可重新生成的 `feeds/cache/`、`thumbs/cache/` 分开保存。测试请使用临时目录。

## 资源上限

- 订阅服务默认缓存 300 秒，最多并发抓取 8 个源，每次响应上限为 16 MiB。可通过 `TTL`、`FETCH_POOL`、`FETCH_MAX_BYTES` 调整，单位分别为秒、任务数和字节。
- 缩略图服务最多并发抓取 4 张原图。原图限制为 12 MiB 和 33,554,432 像素，压缩体积或解码尺寸任一超限都会回退到占位图。
- iOS 阅读器单次订阅请求和封面文件各限 8 MiB。封面磁盘缓存按 7 天和 128 MiB 清理。下载续传信息超过 256 KiB 时重新下载音频。
