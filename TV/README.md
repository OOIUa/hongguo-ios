# 有个果 · Apple TV

使用 Xcode 打开根目录的 `Hongguo.xcodeproj`，选择 `HongguoTV` 和 tvOS 17 或更高版本的模拟器或设备。构建整个仓库建议采用满足 iOS 目标要求的 Xcode 27.1 或更新版本。电视端独立运行。

## 本地运行

- 离线体验时在 Scheme 的 Run → Arguments 中勾选 `-Demo`，运行后选「开始播放」。取消勾选后恢复在线首页。
- 在 Xcode 中配对 Apple TV，在 HongguoTV 的 Signing & Capabilities 中选择本地 Team，并按需替换占位标识符 `com.example.HongguoTV`。不要提交个人签名设置。
- 使用遥控器浏览首页、榜单和搜索结果。详情页每页 30 集，支持续播和选集。播放控制栏可切换清晰度、倍速及定时暂停。设置里可选择竖屏画面的显示方式。
- 在详情页选择「刷新目录」可跳过本机目录缓存。主目录不完整时只展示已知集数，可用「重试完整目录」再次获取。官网开放的前几集会单独标注。刷新不会用缺集的列表覆盖已有分集，集数不变时仍会更新标题等信息。
- 在「设置 → 红果账号」获取二维码。有效期以服务端为准，过期需换码。进度上传默认关闭。共用电视上的其他人也能看到登录账号的片单，离开共用设备前请退出。tvOS 清理缓存后可能需要重新登录。

## 验证与维护

在仓库根目录执行离线检查。

```sh
python3 TV/scripts/check-project.py
python3 TV/scripts/test-contrast.py
bash TV/scripts/test-core.sh
python3 TV/scripts/test-verify-ipa.py
```

在装有 Apple SDK 的 Mac 上运行以下检查。模拟器测试会安装电视端 Debug 应用并验证内置样片的播放和切集。添加 `--live` 会匿名检查线上搜索、封面和目录。设备构建使用无签名配置，不会安装到真机。

```sh
bash TV/scripts/verify-build.sh --both
bash TV/scripts/test-tv.sh
bash scripts/test-account-rules.sh
bash scripts/test-network.sh
```

`Configuration/Release.json` 的 `tvOS` 子项单独控制电视版本。增删源码或资源后运行 `python3 scripts/generate_project.py`，重新生成工程会覆盖本地 Xcode 配置。无签名打包命令是 `bash TV/scripts/build-unsigned.sh`。

电视端使用原工程图标。资源生成脚本见 `TV/scripts/prepare-assets.sh` 和 `TV/scripts/generate-demos.cjs`。沿用 [GPL-3.0-only](../LICENSE) 与[第三方声明](../Resources/ThirdPartyNotices.txt)。
