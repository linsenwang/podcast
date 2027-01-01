# iPhone 开发签名续签

在已登录 Xcode 的 Mac 上，为已安装在配对 iPhone 上的开发版「播客」启用自动续签。需要 iPhone 的硬件 UDID，以及安装时使用的、带 `embedded.mobileprovision` 的 `Podcast.app`。Git 版本须对应手机上已安装的构建。

```sh
/usr/bin/python3 ios/signing/setup.py \
  --device-udid "<Xcode 中的 iPhone UDID>" \
  --installed-build "/path/to/Podcast.app" \
  --revision "<已安装版本的 Git commit>"
```

任务在 Mac 用户登录时运行，也在每天 06:00 至 22:00 每两小时检查一次。当天已经成功覆盖安装时，其余检查会跳过。

- App 进程退出后尝试续签，安装前再查一次进程。暂停播放、切到后台或被系统挂起时，进程仍可能存在。
- 签名剩余不超过 24 小时且当天尚未成功时，即使进程还在也会覆盖安装，可能中断播放。
- 只安装有效期超过六天、且比手机上记录的到期日更晚的签名。手机暂时连不上或 Xcode 需要登录时，下次检查重试。
- 普通更新无需重跑设置。

配置、设备标识、签名到期记录和日志保存在 `~/Library/Application Support/PodcastSigning/`。设备上的 App 数据由覆盖安装保留。

```sh
launchctl kickstart "gui/$(id -u)/com.yangqian.podcast-signing"
tail -n 20 "$HOME/Library/Application Support/PodcastSigning/renewal.log"
```

## 需要手动处理时的通知

自动续签时，如果 Xcode 明确要求重新登录、确认开发者协议，或脚本发现手机上缺少开发版、签名权限变更，Mac 会发送「Feed 自动续签」通知。同一问题每天最多提醒一次，对应检查通过后恢复提醒。手机暂时断连、网络超时等情况会等待重试，临近到期时也会提醒。手动运行 `--prepare-only` 或 `--record` 不发送通知。

通知使用 Homebrew 的 `terminal-notifier`（可用 `brew install terminal-notifier` 安装），需在 macOS 的「系统设置 → 通知」中允许它发送通知。通知失败不影响后续续签，下次遇到该问题会再尝试提醒。

如果 `xcodebuild.log` 中出现 `No Accounts`，点击登录提醒打开 Xcode，在 Settings → Apple Accounts 登录原开发团队的账号。确认 iPhone 已连接后，运行上面的 `kickstart` 命令，或等下次定时检查。看到 `Renewed and installed Podcast` 才表示已完成覆盖安装。无需卸载手机上的 App。

申请签名时，Xcode 会以配置中的 iPhone 为目标，必要时向 Apple 重新登记这台设备。测试签名时也请连接该设备，以下命令会跳过安装。

```sh
/usr/bin/python3 "$HOME/Library/Application Support/PodcastSigning/renew.py" --prepare-only
```

暂停定时任务。

```sh
launchctl bootout "gui/$(id -u)/com.yangqian.podcast-signing"
launchctl disable "gui/$(id -u)/com.yangqian.podcast-signing"
```

## 日常更新

安装本次修改后的 Debug 版后，打开一次 App。它会在自己的 Library/Caches/DevelopmentSigning 中按安装目录 UUID 缓存当前应用包。配对 Mac 下次检查时取回并验证该包，后续只替换签名和描述文件。Xcode 项目快照仅用来申请签名。不会自动发布工作区的代码。

若手机不可达、缓存被清理或验签失败，任务会停止覆盖并在下次检查重试。缓存被清理后可重新启动 App。若签名权限、开发团队或扩展结构发生变化，需更新签名项目及配置。旧版没有缓存功能，可用上面的设置命令重新登记。

## 锁屏保护和续签时机

任务仅在当前 Mac 用户已解锁时运行。遇到锁屏或无法识别会话时，定时任务每 30 秒复查一次，解锁后排队访问 iPhone。签名构建期间暂时阻止自动休眠，不改变系统锁屏设置。手动锁屏和合盖仍会生效。手工运行默认在锁屏时直接退出。

每次检查会核对手机上的安装记录。现有签名剩余不超过 72 小时才自动申请新签名。App 在运行时会延后，最后 24 小时内允许覆盖安装。手动使用 `--prepare-only` 可跳过时间限制测试签名，不会安装。

最近一次构建日志在 `xcodebuild.log`，上次构建的日志会转存到 `build-logs/`，保留 30 份。运行记录在 `renewal.log`。账号或协议问题每天最多提醒一次。剩余不超过 24 小时且检查失败时也会提醒。Mac 需允许 terminal-notifier 发送通知。
