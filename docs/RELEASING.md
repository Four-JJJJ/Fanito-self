# Fanito 发布说明

Fanito 用 Sparkle 做应用内更新，更新文件放在 GitHub Releases。发布版本用 Developer ID 签名并经过 Apple 公证，用户下载后可以直接打开。

Fanito 的正式发版已全部迁移到局域网 Mac mini 上的 GitHub Self-hosted Runner（工作流见 `.github/workflows/release.yml`），**不再在主力机本地构建或公证发版**。共用发版脚本托管在私有中心仓 `Seaony/mac-release-hub`（`scripts/ci-release.sh` 与 `scripts/mac-release`），Fanito 自己的差异写在 `scripts/release-config.sh`：用 `scripts/dmg/` 的配置打 DMG，用 `scripts/validate-release.sh` 检查产物。Runner 依次完成：

1. 解锁 Mac mini 发版钥匙串，校验 `master` 分支、标签对齐、GitHub 登录、签名证书、公证凭据、Sparkle 密钥和版本是否已发布。
2. 按上一个正式 Release 的 `appcast.xml` 把 build number 加 1。
3. 构建 `arm64` + `x86_64` 通用应用，用 Developer ID 由内到外逐个签名，开启 Hardened Runtime 并带时间戳。Release 关闭代码覆盖率，产物校验会拒绝主程序或控制服务中仍带覆盖率计数器的构建。
4. 用 `dmgbuild` 打 DMG 并签名，只把 DMG 交给 Apple 公证一次，通过后给 DMG 和应用装订票据。
5. 用装订好的应用打 ZIP，生成 Release Notes 和带 EdDSA 签名的 `appcast.xml`。
6. 先建草稿 Release 上传 DMG、ZIP、`appcast.xml`，再正式发布，并核对线上更新源已指向新版本。

应用固定读取以下更新源：

```text
https://github.com/Seaony/Fanito/releases/latest/download/appcast.xml
```

## 发布新版本

发布前先把准备发布的内容 commit 并推送到 `origin/master`，确保工作区完全干净。

### 正式发版（推荐：推版本标签自动触发）

```bash
git tag -a v1.3.2 -m "Fanito 1.3.2"
git push origin v1.3.2
```

推送 `v*.*.*` 标签后，Mac mini 上的 `mac-mini-Fanito` Runner 会自动接管完整发版流程，可在 GitHub Actions 页面或用 `gh run watch` 查看实时日志。

### 试跑或附带临时更新说明

临时更新提示写进标签说明正文即可：`git tag -a v1.3.2 -m "Fanito 1.3.2" -m "临时提示"`，发版时会附在更新说明末尾。

仅试跑（`--dry-run`：完整构建、签名、DMG、公证和校验，不打标签、不发布）通过 `workflow_dispatch` 手动触发；手动正式发版只会在 `master` 最新提交上替你打标签推送（`release_note` 写进标签正文），真正的发版由这个标签触发的运行完成，要盯和重跑的都是那次标签运行：

```bash
# 仅试跑
gh workflow run release.yml --ref master -f version=1.3.2 -f dry_run=true

# 让云端打标签并附加临时更新提示
gh workflow run release.yml --ref master -f version=1.3.2 -f dry_run=false -f release_note="……"
```

### 失败重试

中途因断网或 Apple 公证排队超时中断时，直接重跑该次 GitHub Actions run（`gh run rerun <run_id>`）。Mac mini 会把产物和公证编号 `notary-id` 缓存在工作区之外的 `~/release-cache/Fanito/v<版本号>/`，重跑时会接着等原有公证编号，不会重复上传。

不要手工修改生成的 `appcast.xml`，已经发布的版本标签不能移动。

## Mac mini Runner 维护说明

Runner 作为桌面用户 `LaunchAgent` 运行在 Mac mini 上（保留 Finder 图形会话供 `dmgbuild` 使用），具备：

- Xcode、Command Line Tools、`gh`（`gh auth login` + `gh auth setup-git`）、`dmgbuild`（`uv tool install dmgbuild`）
- 登录钥匙串内的 `Developer ID Application: SHEN WANG (JJJKGPY7T7)` 证书及 Apple 中间证书、公证凭据 `notary`、以及 Sparkle EdDSA 私钥（账户名 `com.seaony.Moni`，服务名 `https://sparkle-project.org`）
- `~/.mac-release/unlock-keychain.sh`：息屏锁屏后自动解锁钥匙串，防止后台 `gh`/`codesign` 卡死

## DMG 安装窗口

DMG 的外观由 `scripts/dmg/` 决定：

- `dmg-settings.py`：窗口大小、隐藏工具栏和侧边栏、图标大小和位置、卷图标。
- `background.png` / `background@2x.png`：窗口背景，由 `render-background.swift` 按图标主色 `FD6A2C` 生成。
- `render-volume-icon.swift`：打包时自动运行，把 1024 的满版 App 图标裁成标准圆角，作为挂载后的卷图标。

改了窗口尺寸或图标位置时，两个文件里的数值要一起改，然后重新生成背景：

```bash
swift scripts/dmg/render-background.swift scripts/dmg FD6A2C
```

不发版、只看效果时，可以拿任意一个构建好的 `Fanito.app` 打一个预览：

```bash
dmgbuild -s scripts/dmg/dmg-settings.py -D app=DerivedData/Build/Products/Debug/Fanito.app Fanito /tmp/Fanito-preview.dmg
open /tmp/Fanito-preview.dmg
```
