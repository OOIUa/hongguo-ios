# 有个果 · Apple TV

使用 Xcode 打开根目录的 `Hongguo.xcodeproj`，选择 `HongguoTV` 和 tvOS 17 或更高版本的模拟器或设备。构建整个仓库建议采用满足 iOS 目标要求的 Xcode 27.1 或更新版本。电视端独立运行。

## 本地运行

- 离线体验时在 Scheme 的 Run → Arguments 中勾选 `-Demo`，运行后选「开始播放」。取消勾选后恢复在线首页。
- 在 Xcode 中配对 Apple TV，在 HongguoTV 的 Signing & Capabilities 中选择本地 Team，并按需替换占位标识符 `com.example.HongguoTV`。不要提交个人签名设置。
- 使用遥控器浏览首页、榜单和搜索结果。详情页每页 30 集，支持续播和选集。播放控制栏可切换清晰度、倍速及定时暂停。设置里可选择竖屏画面的显示方式。
- 在详情页选择「刷新目录」可跳过本机目录缓存。主目录不完整时只展示已知集数，可用「重试完整目录」再次获取。官网开放的前几集会单独标注。刷新不会用缺集的列表覆盖已有分集，集数不变时仍会更新标题等信息。
- 在「设置 → 红果账号」获取二维码。有效期以服务端为准，过期需换码。进度上传默认关闭。共用电视上的其他人也能看到登录账号的片单，离开共用设备前请退出。tvOS 清理缓存后可能需要重新登录。

## 提前缓存与播放恢复

电视端在「设置 → 提前缓存」依次切换关闭和后续 1–5 集，默认 4 集。手机端在播放设置中调整，默认 2 集。关闭预加载后停止后续整集任务。优先保障当前集的播放，空闲时依次预取后续整集。缓存目标不保证全部就绪，蜂窝网络会增加流量。临时缓存不能代替离线下载。

网络中断后，播放器只在仍有播放意图时恢复。手动暂停、换集或离开播放页应阻止过期的恢复操作。

电视端手动暂停并停留在播放页时，可继续缓存本集和已设置的后续分集。恢复播放会沿用已开始的任务。定时暂停、系统中断、进入后台和关闭提前缓存会停止相应的预取。

## 可选的画质增强

- 默认保留原画。在电视「设置 → 画质增强」选择 AI 超分，然后选择实时或提前处理。低延迟超分要求 tvOS 26 或 iOS 26 及相应设备支持。清晰增强与智能补帧属于其他可选处理方式，补帧只支持提前处理。
- 提前处理需要开启整集缓存。优先尝试单路，双路仅供实验。后续集准备好才切换到处理后的文件，未完成、硬件不支持或处理失败时保留原画。在播放器「画质与缓存」查看实际处理状态。预加载集数与同时处理的任务数相互独立。
- 选择「提前处理」后，手动暂停时已缓存的后续集可继续处理。恢复播放不会重启同一集的任务。打开「增强状态」可查看各集的处理进度，任务完成不会触发播放。
- 「本机 AI 超分能力」按横竖屏输入分别查询系统倍率。输出限制在相应方向的 UHD 画幅以内。系统不支持整帧放大时，提前处理可以尝试重叠分块。4K 输出能力不保证指定分辨率能直接进行 4K 超分。
- 「增强测速」使用本地无声样片。单路、双路的吞吐和首个文件完成时间都要满足播放速度。测试时达到 Critical 会停止。短时测速不能预测连续播放的温控表现。

## 验证与维护

在仓库根目录执行离线检查。

```sh
python3 TV/scripts/check-project.py
python3 TV/scripts/test-contrast.py
bash TV/scripts/test-core.sh
python3 TV/Tests/Pause/test.py
python3 TV/scripts/test-verify-ipa.py
```

在装有 Apple SDK 的 Mac 上运行以下检查。模拟器测试会安装电视端 Debug 应用并验证内置样片的播放和切集。添加 `--live` 会匿名检查线上搜索、封面和目录。设备构建使用无签名配置，不会安装到真机。

```sh
bash TV/scripts/verify-build.sh --both
bash TV/scripts/test-tv.sh
bash scripts/test-account-rules.sh
bash scripts/test-network.sh
```

验证整集缓存和断网恢复需要在 Mac 上运行会话及播放测试。`python3 TV/scripts/test-stall.py --self-test` 只检查本地 HTTP 服务。

```sh
bash scripts/test-player-session.sh
bash scripts/test-progressive.sh
python3 TV/scripts/test-stall.py
```

媒体处理代码可在 macOS 26 或更新系统单独验证。以下命令不包含 Mac 播放器界面，也不能代表 Apple TV 的运行性能。

```sh
bash TV/scripts/test-upscale.sh
bash TV/scripts/test-enhancement-export.sh ai 1
bash TV/scripts/test-enhancement-export.sh ai 2
bash TV/scripts/test-metal-clarity.sh
python3 TV/scripts/test-clarity-reference.py
```

`Configuration/Release.json` 的 `tvOS` 子项单独控制电视版本。增删源码或资源后运行 `python3 scripts/generate_project.py`，重新生成工程会覆盖本地 Xcode 配置。无签名打包命令是 `bash TV/scripts/build-unsigned.sh`。

电视端使用原工程图标。资源生成脚本见 `TV/scripts/prepare-assets.sh` 和 `TV/scripts/generate-demos.cjs`。沿用 [GPL-3.0-only](../LICENSE) 与[第三方声明](../Resources/ThirdPartyNotices.txt)。
