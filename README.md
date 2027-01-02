<div align="center">

<img src="distribution/icon.png" width="112" alt="有个果 logo">

# 有个果 iOS

**在 iPhone 和 iPad 上发现好剧，随时接着看。**

基于 SwiftUI 与 AVFoundation 构建的原生 iOS 短剧客户端。<br>请求签名、媒体解密、缓存与播放均在本机完成，无需部署服务器或配置 API key。

[![Release](https://img.shields.io/github/v/release/OOIUa/hongguo-ios?label=Release&color=F15A2B)](https://github.com/OOIUa/hongguo-ios/releases/latest) [![iOS](https://img.shields.io/badge/iOS-16.0%2B-000000?logo=apple&logoColor=white)](#下载与安装) [![UI](https://img.shields.io/badge/UI-SwiftUI-F05138?logo=swift&logoColor=white)](#功能一览) [![License](https://img.shields.io/badge/License-GPL--3.0--only-blue)](LICENSE)

[**添加全能签源**](#全能签在线源) · [下载 IPA](https://github.com/OOIUa/hongguo-ios/releases/latest) · [功能一览](#功能一览) · [源码构建](#源码构建) · [反馈问题](https://github.com/OOIUa/hongguo-ios/issues)

</div>

## Apple TV

本适配版新增 **HongguoTV** 目标，支持 tvOS 17 及以上。打开 `Hongguo.xcodeproj`，选择 `HongguoTV` 和 Apple TV 设备或模拟器，按 ⌘R。详见 [Apple TV 安装、验证与打包说明](TV/README.md)。下文的下载链接和发布说明针对上游 iOS 版本。

## 下载与安装

发布的是 **无签名 IPA**（iPhoneOS arm64），需要用你自己的签名工具签名后安装。v0.2.0 起支持 iOS 16.0 及以上，旧版需要 iOS 17.0 及以上。

### 全能签在线源

推荐方式：在全能签的「软件源」中添加下面任一地址，之后有新版本会在源里直接显示。三条线路共用一份 `source.json`，加速线路仅为订阅请求添加代理前缀。已使用旧加速地址的用户请重新添加下方地址。

软件源将最新正式版和等待转正的所有 Beta 版放在一起，按构建号（build）从大到小排列，首项可能是 Beta 版。应用内默认只检查正式版。正式版发布后，对应的 Beta 版会从列表移除，仍可在 [GitHub Releases](https://github.com/OOIUa/hongguo-ios/releases) 下载。

| 线路 | 软件源地址 |
| --- | --- |
| 官方 GitHub | `https://raw.githubusercontent.com/OOIUa/hongguo-ios/main/distribution/source.json` |
| 加速一 gh-proxy | `https://gh-proxy.com/https://raw.githubusercontent.com/OOIUa/hongguo-ios/main/distribution/source.json` |
| 加速二 ghfast | `https://ghfast.top/https://raw.githubusercontent.com/OOIUa/hongguo-ios/main/distribution/source.json` |

加速线路由第三方提供，可用性取决于当地网络；连不上时换一条，或切回官方直连。源格式参考[全能签官方源](https://qnq.nuosike.cn/)。

### 手动下载

[v0.2.3-beta.4](https://github.com/OOIUa/hongguo-ios/releases/tag/v0.2.3-beta.4) 为最新测试版，支持单剧追更同步、已看分集标记和缓冲进度显示，修复详情页评分跳变及剧评数量偏少的问题。全能签订阅中可按版本选择，默认应用内更新仍指向正式版。

在 [GitHub Releases](https://github.com/OOIUa/hongguo-ios/releases/latest) 下载 `Hongguo-iOS-<版本>-unsigned.ipa`，同页附有 SHA-256 校验文件和对应源码。

> **已安装旧版？** 覆盖安装即可保留收藏、历史与续播位置。签名时保持相同的 Bundle ID 和兼容的签名配置，否则系统会当成新应用，本机数据和账号登录无法恢复。

应用内「我的 → 关于软件 → 检查更新与全能签源」也能检查新版本：可切换官方与加速线路，下载后核对版本、大小和 SHA-256，再导出给你的签名工具。应用无法自行安装无签名包。

## 功能一览

| 功能 | 说明 |
| --- | --- |
| 首页与推荐 | 首页提供「真人剧」「漫剧」「推荐」三个频道，默认打开推荐。支持本机最近观看一键续播。沉浸暗场首页按观看历史试看，回滑恢复画面和进度，点剧名直达详情。首页下一部预加载默认开启，可在播放设置中关闭 |
| 试看画幅 | 播放设置中的「首页画幅」可选自动适配、完整显示或等比铺满。默认自动适配，竖屏裁切超过 12% 时显示完整画面。正片画幅可在播放器「更多」中单独选择 |
| 发现与搜索 | 左右滑动切换短剧、漫剧和 AI 剧，标题原地缩放。支持按条件筛选、按剧名或关键词搜索 |
| 榜单与作品资料 | 首页和榜单有评分时显示剧评分。演员榜可切换剧星榜、星光榜，点演员即可搜索作品。详情可查看分类标签和演员，点制作方可浏览其其他作品 |
| 剧评 | 从榜单进入详情后，详情页和剧评面板沿用榜单评分。列表和总数来自红果官网的整剧剧评，分集评论单独显示 |
| 剧集详情 | 柔焦头图、左侧完整竖版海报（支持点开看原图）与右侧热度/收藏/剧评数据卡、简介、支持正/倒序切换的选集、相关作品与预约。宽屏并排显示资料与选集，旋转时保留选集位置 |
| 创作者合集 | 搜索合集名称即可打开完整选集。收藏和历史保留合集名称，播放进度按分集记录 |
| 选集标记 | 当前集高亮，观看历史中播过的其他集显示为灰色，跳过的集数不标记。旧版记录只能标记其中保存的分集 |
| 多季选集 | 在详情、播放器和片单的选集面板切换已上线的剧季。开启自动连播后，首页试看和正片播完末集时可按下一季的进度续播。待上线的季可预约，无法确认相邻季号时不会自动跳季 |
| 本机预约 | 未登录时可在预约榜、详情或选季面板预约。登录后合并查看本机与云端预约，各自独立取消。片单概览的「预约已上线」汇总已可观看的预约 |
| 竖屏播放 | 顶部显示当前集数，点底部剧名可查看详情。进度条下方依次为选集、弹幕开关和倍速，弹幕和倍速按钮等宽等高。原始比例下用模糊背景填充上下留白 |
| 画面比例 | 在「更多」中分别设置横屏和竖屏的画面比例，切集和重启后保留各自的选择。「原始比例」显示完整画面，「等比铺满」可能裁切边缘，「拉伸填充」可能改变人物比例。升级后旧设置用于横屏，竖屏默认使用原始比例。打开评论、侧栏或画中画时暂时按原始比例显示 |
| 下载管理 | 从详情页或播放页「更多 → 下载」选择集数和清晰度，在「我的 → 下载管理」播放、重试或删除 |
| 电视投屏 | 播放页「更多」提供 AirPlay 入口和 DLNA 电视控制。投屏期间请保持应用在前台 |
| 边下边播 | 读取视频索引后即可起播，不等整集下完；拖动时按需补齐目标片段，已校验的分块缓存复用 |
| 播放手势 | 轻点显示或隐藏控件，双击暂停或继续，双指外拉清屏。竖屏上下滑动切集，直接横滑不会跳转。长按后左右拖动画面预览时间，松手跳转。拖动竖屏底部进度条时画面实时跟随，松手保留原来的播放或暂停状态 |
| 倍速锁定 | 播放时长按画面临时加速到至少 2×。竖屏长按后下滑锁定，再次长按下滑解除。暂停、旋转和同剧切集保留锁定，手动选速、换剧或退出播放器时解除 |
| 视频默认静音 | 在「我的 → 软件设置 → 播放设置」开启后，每次启动应用时，首页试看和正片都默认静音。点视频顶部的喇叭可切换声音，调高系统音量也能临时开声。切集、切剧和返回首页都会保留本次选择。音量已满时请点喇叭开声 |
| 与其他应用同时播放 | 在播放设置中开启后，首页试看和正片可与其他应用的音频一起播放。默认关闭，是否能同时出声还取决于系统和对方应用 |
| 横屏手势 | 默认左侧上下滑动调亮度、右侧调音量，左右滑动调进度。可在播放设置中将任一侧改为上滑下一集、下滑上一集，或关闭对应手势。轻点画面可查看时间和电量 |
| 横屏菜单 | 顶部可点剧名查看详情或点「选集」切换剧集。底部进度条下方可暂停、播放下一集、开关和设置弹幕、切换清晰度、调倍速或退出全屏。侧栏展开时点左侧画面收起 |
| 播放控制 | 清晰度切换与默认清晰度设置（自动 / 480p / 720p / 1080p，缺档就近回退）、选集面板、无缝自动连播、可选下一集预加载。横竖屏进度条的已播放部分均为橙色，浅色区表示缓冲进度 |
| 播放倍速 | 0.5× 到 3× 无级调节，支持 0.01× 微调和五个常用倍速。拖动时实时预览，松手保存。「我的 → 软件设置 → 外观设置」可选悬浮玻璃卡（默认）、滚动刻度尺或单手竖滑 |
| 播放恢复 | 在线播放遇到临时错误时，按 3、6、12 秒依次尝试恢复。可立即重试或取消。手动暂停、退出播放、定时暂停后停止重试 |
| 分集评论 | 首页试看和正片均可边看边读评论。手机竖屏从底部展开，横屏或宽屏窗口从右侧展开，轻点视频收起 |
| 播放弹幕 | 支持官方表情与文字混排，可调密度、覆盖范围、字号、透明度与速度。20 赞起展示高赞角标。默认将 3 秒内的相同弹幕合并为一条并显示次数，可在弹幕设置中关闭 |
| 全屏与小窗 | 横屏播放可锁定防误触，轻点亮度或音量按钮可展开滑杆，长按或上下拖动可直接调节。播放页支持手动小窗。「我的 → 软件设置 → 播放设置」可开启离开应用自动画中画，默认关闭。与后台播放同时开启时优先尝试画中画 |
| 片单与历史 | 登录后按剧集合并展示本机与当前账号的收藏和历史。单集看完可从下一集续看，末集标记为已看完。在片单中移除历史只影响这台设备 |
| 连载追更（实验性） | 登录并验证账号后，可在详情和选集面板追更单剧或取消追更。未登录时和观看合集时，追更只保存在本机 |
| 账号收藏夹（实验性） | 在「片单 → 收藏」「我的收藏」和账号页的「收藏」按云端收藏夹筛选短剧。分组仅供查看和播放，取消收藏请切回「全部收藏」 |
| 观看统计 | 在「我的」查看今日、本周、近 730 天的观看时长及连续观看天数。可在近 16 周热力图上按天查看。首页试看、全屏播放和画中画均按实际观看时间计入，数据保存在本机，可在存储设置中单独清空 |
| 红果账号 | 支持扫码、手机验证码或官网登录。可粘贴以 + 或 00 开头的国际号码，支持 18 个常用区号及自定义区号。账号收藏写入后回读核对，云进度上报默认关闭 |
| 界面风格 | 暖白精修、沉浸暗场、内容卡片三种布局，浅色、深色或跟随系统 |
| iPad | 同一安装包支持 iPad 原生尺寸。宽屏竖放时，详情页并排显示作品资料和选集，「我的」分栏显示账号和常用入口，播放菜单从右侧展开。片单海报随可用宽度调整列数 |
| iPhone Duo | 用 iOS 27.1 以上 SDK 构建，展开后按内屏尺寸运行；海报网格随屏幕宽度增加列数 |

## 快速上手

1. 从「首页」「发现」或搜索选剧，进入详情后选择集数开始播放。
2. 播放中轻点画面呼出控件，双击暂停或继续。竖屏长按后左右拖动调整进度，长按后下滑锁定或解除倍速。
3. 退出播放器后，在首页或「我的」继续上次的集数与位置。
4. 「我的 → 软件设置」按外观、播放、账号、存储分组，可切换主题样式与外观模式、调整默认清晰度/倍速/弹幕、管理云进度同步，以及按类别查看并清理视频、图片与更新安装包缓存。
5. 「我的」顶部的账号卡片进入红果账号登录。官网会话和手机业务身份分别验证，云账号确认后才开放账号收藏、历史与预约。

### 下载、投屏与上线提醒

- 下载时请保持应用在前台。暂停后继续会重新下载当前集，已完成的分集保留。下载管理仅播放已保存的分集，左滑删除单集，也可删除整剧。下载文件独立于播放缓存，清理缓存不影响下载，卸载会移除本机文件。
- AirPlay 使用系统设备选择器，实际播放能力取决于设备和片源。使用 DLNA 时请将电视和手机接入同一个可信局域网，开启电视的 DLNA 接收功能。下载的剧集也可投屏，控制页可以暂停、调进度、切集和结束投屏。
- 自动搜索 DLNA 设备需要本地网络权限和最终签名支持的[组播权限](https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy#Multicast-operations)。搜索不到时，可输入同一子网内电视提供的 HTTP 设备描述地址。只向选定设备提供当前集的临时局域网 HTTP 地址，切集或结束投屏后旧地址失效。请保持投屏控制页在前台。
- 「我的 → 我的预约」可开启本机预约上线提醒。允许通知后，应用打开或回到前台时检查排期，核实正片已上线才会通知。应用关闭时不定时轮询，本机预约不会自动上传。
- 账号暂时无法读取时会保留原资料。设备解锁、受保护的数据恢复可用后会自动重试，也可手动重新读取。网络恢复后会重新验证之前因断网验证失败的账号。观看进度上报开关按账号保存。

## 当前版本边界

- 支持 HTTP 分段读取的普通 MP4 与全样本 CENC 视频，按需下载并解密；索引位于文件尾部也能先读索引再起播。碎片化 MP4、子样本或模式加密暂不支持。
- 当前集的完整分块校验后缓存，退出时保留已完成分块并取消未完成的请求。下一集预加载默认开启（可在播放设置中关闭）：边下边播期间在当前集起播后提前解析下一集索引并预热开头两个分块，手动上滑可直接复用，临近结尾且开启自动连播时自动入队衔接。
- 只在前台播放（小窗除外）。三种风格按 iOS 原生控件适配，共用同一个播放器。
- 本机收藏与历史各最多 200 部，与账号数据分开管理。账号历史读取最近 50 部，预约读取 20 部，收藏展示已读取的批次；不提供完整的云端备份。
- 登录后在「片单 → 收藏」或「我的收藏」下拉刷新，可同步账号收藏夹、核对已发布集数，并保留原有续播位置。分组只展示当前账号已同步的收藏，未读全时标注可见数量。刷新失败会尽量保留上次记录。
- 推荐、真人剧、漫剧三个频道各自记住最近 540 部作品，刷新或重开应用后继续去重；匿名与不同账号分别保存，不上传推荐浏览记录。超过窗口的旧作品仍可能再次出现。
- 本机片单读取失败时保留原文件并暂停写入，可在片单页面重试读取，避免空记录覆盖原数据。
- 账号收藏响应不确定时保留「待核对」状态，不会自动重发收藏请求。
- 打开连载剧详情或选集时会核对这部剧的账号追更状态。本机原有追更不会自动上传，点「已追更」可选择「同步到红果账号」。只在官方追更过的剧也可选「在本机也追更」。片单中的批量移除只清除本机追更。
- 追更操作只提交一次，写入后回读账号列表。出现「核对追更」时可重新读取，或停止核对并在官方 App 检查。停止核对无法撤回已提交的操作。
- 云进度上报需主动开启，只上报开启后实际观看的内容。待发送记录按账号隔离并加密保存，上报失败时可在账号页或设置里查看原因并重试。

## 源码构建

需要完整 Xcode 及 **iOS 27.1 或更新的 SDK**（`Configuration/Release.json` 的 `minimumBuildSDK`），旧 SDK 构建的包在 iPhone Duo 展开后会按普通 iPhone 尺寸加黑边显示，构建脚本会直接拒绝。部署最低版本 iOS 16.0，无外部 Swift Package 依赖。

```sh
bash scripts/build-unsigned.sh
```

脚本会生成 Xcode 工程、编译 Release 设备目标（关闭代码签名）、打包标准 `Payload/Hongguo.app` 结构，并把 IPA 和 SHA-256 输出到 `dist/`。

在 Xcode 中开发：

```sh
python3 scripts/generate_project.py
open Hongguo.xcodeproj
```

版本号、build、最低系统与更新说明统一在 `Configuration/Release.json` 维护，工程由脚本从中生成。

## 验证

离线测试：

```sh
bash scripts/test-account-rules.sh
bash scripts/test-progress-uploads.sh
bash scripts/test-library.sh
bash scripts/test-watch-stats.sh
bash scripts/test-network.sh
bash scripts/test-media.sh
bash scripts/test-progressive.sh
bash scripts/test-catalog-loader.sh
bash scripts/test-player-session.sh
bash scripts/test-recent-frames.sh
bash scripts/test-level-controls.sh
bash scripts/test-updates.sh
python3 scripts/test-feeds.py
```

实网测试会访问内容源并下载视频，需要显式加 `--live`：

```sh
bash scripts/test-network-live.sh --live
bash scripts/test-media-live.sh --live
bash scripts/test-progressive-live.sh --live
```

测试不需要本人账号，也不会打印设备身份、Cookie、媒体密钥或完整媒体 URL。各版本的验证记录与尚未验证的部分见 [VALIDATION.md](VALIDATION.md)。

## 发布

推送 `v<版本>` 标签后，GitHub Actions 会构建并校验无签名 IPA，上传 Release，再同步全能签软件源与应用内更新清单。完整流程、本机发布与故障恢复见 [RELEASING.md](RELEASING.md)。

## 开源与来源

最初移植自 [OOIUa/hongguo-android](https://github.com/OOIUa/hongguo-android) 0.7.5（`72d5531`），此后随 Android 版本同步功能。应用图标与应用内标识来自 Android 0.7.8（`69c1d5a`）的矢量素材，重新生成方式见 [Branding/README.md](Branding/README.md)。

项目按 GPL-3.0-only 分发，许可证和原作者通知保留在 `Resources/`。签名算法来自 `jackotom/hongguo-drama` 的开源实现，在本机由 JavaScriptCore 执行；设备注册、账号与媒体处理参考 Android 版及其列出的 GPL / MIT 来源。详见 `Resources/ThirdPartyNotices.txt`、`Sources/Networking/PureSign.js` 与各源文件注释。分发安装包时应同时提供对应源码及构建脚本，每个 Release 都附有源码 ZIP。

## Star History

<a href="https://www.star-history.com/#OOIUa/hongguo-ios&Date">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=OOIUa/hongguo-ios&type=Date&theme=dark" />
    <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=OOIUa/hongguo-ios&type=Date" />
    <img alt="Star History Chart" src="https://api.star-history.com/svg?repos=OOIUa/hongguo-ios&type=Date" />
  </picture>
</a>
