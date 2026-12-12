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

可测试签名并跳过手机安装。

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
