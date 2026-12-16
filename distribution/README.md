# 全能签订阅和应用内更新

[全能签订阅地址](../README.md#全能签在线源)共用 `source.json`。官方地址直接请求 GitHub Raw，两条加速地址分别添加 `https://gh-proxy.com/` 和 `https://ghfast.top/` 前缀。源内的图标和 IPA 使用 GitHub 官方链接，第三方加速服务的可用性取决于网络。

- `source.json` 的 `apps` 列表包含最新正式版和所有尚未转正的公开 Beta 版。所有条目按 `build` 数值从大到小排列，构建号最大的版本排在最前。每个条目有自己的下载地址、build、字节数和 SHA-256。
- 例如正式版为 `v0.2.1` 时，`v0.2.2-beta.2` 和 `v0.2.2-beta.1` 可同时下载。发布 `v0.2.2` 后，两项从订阅移除，原有文件仍保留在 GitHub Releases。
- `update.json` 只供应用默认检查正式版更新。启用测试更新的客户端会另行读取 Beta Release 的 `update.json`。Release 附带的 `source.json` 描述该次发布的包，多版本列表请订阅 main 分支上的源。

## 校验与恢复

版本信息来自各标签的 `Configuration/Release.json` 和实际发布的无签名 IPA。请按[发布流程](../RELEASING.md)更新，避免手改清单。

在已登录 GitHub CLI 的仓库中，可用以下命令核对当前订阅。把标签替换为最新正式版或列表中的任一 Beta 版。

```sh
git fetch origin --tags
python3 scripts/test-feeds.py
python3 scripts/generate-feeds.py --subscriptions --tag v0.2.2 --check
```

若 Release 已公开而订阅同步失败，运行 `bash scripts/release-sync-feeds.sh v0.2.2 --from-release` 或在 release 工作流中选择 `recover_feeds_only`。脚本会重新下载并核验各版本的 IPA 和清单，确认无误后基于最新 main 提交。发布 Beta 时保留正式版更新清单。若有其他提交先推到 main，会重新计算订阅并重试，最多三次。

若上传只留下草稿，请先检查附件和失败日志。脚本不会用草稿生成订阅，也不会覆盖已有发布包。
