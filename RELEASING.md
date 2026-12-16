# 发布流程

[AGENTS.md](AGENTS.md) 记录了持续约定：只打无签名 IPA，iOS 代码单独托管，每次发布新版本都必须同步全能签订阅和应用内更新清单。

## 常规发布

1. 在 `Configuration/Release.json` 中递增 `version` 和 `build`，填写应用内更新摘要 `releaseNotes` 和 GitHub 发布说明 `releaseNotesSections`，再运行 `python3 scripts/generate_project.py`。Release 标题只写版本标签。正文按「新增」「优化」「修复」顺序使用三级标题，每条更新独占一个列表项，省略空分类。
2. 提交源码并推送到 `main`。
3. 为该提交创建与配置一致的标签并推送：

   ```sh
   git tag v0.1.16
   git push origin v0.1.16
   ```

4. GitHub Actions（`.github/workflows/release.yml`，`xcode-27` runner）依次运行离线测试、构建无签名设备包、校验 IPA 的版本、部署目标、SDK 与签名状态，从实际 IPA 生成大小、SHA-256 和两份清单，上传 Release，最后把清单同步回 `main` 的 `distribution/`。
5. 核对 Release 附件、三条线路共用的 `source.json` 及应用内 `update.json` 的版本、字节数和 SHA-256。订阅内所有版本统一按 `build` 数值降序排列。核对正式版时按版本号查找对应条目，首项可能是 Beta。

普通源码提交不会触发发布。仓库需允许 Actions 写入内容。请勿手工填写包哈希或覆盖已发布的 IPA。

## 测试版

在 `Configuration/Release.json` 中保留目标数字版本并递增 build。提交到 main，推送 `vX.Y.Z-beta.N` 标签。Beta 标签工作流只检查配置、提交归属和测试，实际打包及预发布在本机执行。

```sh
bash scripts/release.sh v0.2.2-beta.2
bash scripts/release-publish.sh v0.2.2-beta.2
```

示例中的 IPA 名为 `Hongguo-iOS-0.2.2-beta.2-unsigned.ipa`。源码包和校验文件同样包含 Beta 序号。若已用 `bash scripts/build-unsigned.sh v0.2.2-beta.2` 构建并核验该标签的包，可以在准备步骤加 `--skip-build`。

发布脚本会核对草稿中的六个附件，公开为预发布版，随后自动同步 `distribution/source.json`。常用订阅展示最新正式版和所有尚未转正的 Beta。默认应用内更新仍指向正式版，测试更新清单随对应预发布版提供。发布正式版后，已转正版本的 Beta 会自动从列表移除。

## 本机发布正式版

GitHub 排不到 macOS runner 时，可在本机完成同样的步骤。先准备并检查发布材料：

```sh
bash scripts/release.sh v0.1.16
python3 scripts/generate-feeds.py --tag v0.1.16 --check
```

确认标签指向对应代码后，用已登录的 GitHub CLI 发布并同步源：

```sh
bash scripts/release-publish.sh v0.1.16
bash scripts/release-sync-feeds.sh v0.1.16
```

本机构建同样必须使用 iOS 27.1 或更新的 SDK；`build-unsigned.sh` 与 `verify-ipa.py` 会拒绝更旧的 SDK。若工作流已经排队，先取消，避免两边同时发布。

## 故障恢复

Release 已经公开但源同步失败时，先取回标签，再从已发布的实际安装包恢复源：

```sh
git fetch origin --tags
bash scripts/release-sync-feeds.sh v0.1.16 --from-release
```

恢复流程会重新下载远程 IPA 并核对版本、大小和 SHA-256，再同步源，不会覆盖已发布的资产。也可以在 Actions 中手动运行发布工作流，并勾选 `recover_feeds_only`。若发布停在草稿状态，应先解决草稿发布失败的原因，不要把草稿当作稳定更新源。

清单字段与线路说明见 [distribution/README.md](distribution/README.md)。
