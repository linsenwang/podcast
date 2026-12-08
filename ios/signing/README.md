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
- 任务会使用设置时保存的 Git 快照。手动安装其他版本后，用新的签名构建和对应提交重新运行设置命令。安装路径变化时，旧任务会停止覆盖安装。

配置、设备标识、签名到期记录和日志保存在 `~/Library/Application Support/PodcastSigning/`。设备上的 App 数据由覆盖安装保留。

```sh
launchctl kickstart "gui/$(id -u)/com.yangqian.podcast-signing"
tail -n 20 "$HOME/Library/Application Support/PodcastSigning/renewal.log"
```

可测试签名并跳过手机安装。

```sh
/usr/bin/python3 "$HOME/Library/Application Support/PodcastSigning/renew.py" --prepare-only
```

暂停定时任务。

```sh
launchctl bootout "gui/$(id -u)/com.yangqian.podcast-signing"
launchctl disable "gui/$(id -u)/com.yangqian.podcast-signing"
```
