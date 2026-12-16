# AGENTS.md

## 项目概览

- Fanito 是使用 SwiftUI 与 AppKit 开发的 macOS 菜单栏应用。程序入口是 `Fanito/FanitoMain.swift`：平时启动 `Fanito/FanitoApp.swift`，跑单元测试时只起空壳。
- 工程文件为 `Fanito.xcodeproj`，应用 Target 与主 Scheme 均为 `Fanito`。
- 当前 Swift 版本为 5.0，最低系统版本由工程中的 `MACOSX_DEPLOYMENT_TARGET` 定义。
- Swift Package 依赖包括 Sparkle。
- `Fanito/Models` 存放数据模型与偏好键，`Fanito/Services` 存放采样和系统服务，`Fanito/Views` 存放页面，`Fanito/Views/Components` 存放共用组件。
- 发布流程以 `docs/RELEASING.md` 为准，不得手工修改生成的 appcast。

## 修改原则

- 修改前先搜索并完整阅读最相近的现有实现，复用现有组件、颜色、动画、布局和状态管理方式。
- 只修改当前需求直接涉及的代码；禁止顺手重构、格式化无关文件或增加未要求的机制。
- 涉及首页卡片时，优先复用 `DashboardGrid.swift`、`SummaryView.swift` 和 `Motion.swift` 中的布局与动画基线。
- 保留现有 `PreferenceKey`、`UserDefaults` 和 `@AppStorage` 的持久化兼容性；需要改变已保存数据结构时必须明确处理迁移。
- 不得把密钥、令牌、证书、签名材料或本机凭据写入仓库。
- 除「开发流程」里已授权的步骤外，未经用户在当前任务中明确允许，不得 commit、push、创建分支或使用 Git worktree。
- 未经用户明确允许，不得使用浏览器控制或 Computer Use 做界面操作和视觉验收。

## 开发流程

写功能、修 bug 或重构时，默认在独立的 worktree 里做；只改文档这类纯文字的小改动可以直接在 master 上做。主 checkout 始终停在 master，不切换分支。

1. 开工：在主 checkout 里从 master 拉出 worktree，放在仓库外的同级目录：`git worktree add -b feat/<名字> ../Fanito-worktrees/<名字> master`。名字用简短的英文短横线格式，修 bug 用 `fix/` 前缀。
2. 开发和验收都在 worktree 里完成。「构建与验证」和「运行最新版」的命令照常在 worktree 目录下执行，`$PWD/DerivedData` 就是 worktree 自己的构建目录，首次构建会完整编译一遍。
3. 合并：验收通过后，在 worktree 里提交（一句中文大白话），先 `git rebase master`，再回到主 checkout 执行 `git merge --ff-only <分支>`，保持 master 的线性历史。如果主 checkout 里有未提交的改动和本次改到的文件冲突，就停下来问。
4. 换回主 checkout 的构建：合并后在主 checkout 重新执行 Debug 构建，按「运行最新版」关掉从 worktree 启动的实例，改为启动主 checkout 的产物。App 发现自己的路径变了，会重新注册风扇控制服务（`FanServiceManager.needsReRegistration`），所以这一步必须在删除 worktree 之前完成，否则已注册的服务会指向一个已被删除的 App。
5. 清理：`git worktree remove ../Fanito-worktrees/<名字>`，再 `git branch -d <分支>`。

在本项目里，开 worktree、在 worktree 里提交、合并回 master、清理这几步已经获得授权，验收通过后一口气做完再汇报。推送不在授权范围内，仍然等明确指示。

## 构建与验证

- 每次新增关键功能或修复 Bug 时，根据回归风险和现有测试覆盖情况判断是否需要补测。需要时同步新增或完善单元测试，验证关键行为或复现原问题。已有测试足够或新增用例没有实际验证价值时，可以不加，不为凑覆盖率写测试。
- 单元测试在 `FanitoTests` Target，挂在 App 上跑；跑测试时 App 只起空壳，不建风扇控制器、不连控制服务。代码修改后至少执行差异检查、Debug 构建和单元测试：

```bash
git diff --check
xcodebuild -project Fanito.xcodeproj -scheme Fanito -configuration Debug -derivedDataPath "$PWD/DerivedData" build
xcodebuild test -project Fanito.xcodeproj -scheme Fanito -destination 'platform=macOS' -derivedDataPath "$PWD/DerivedData"
```

- 控制器测试用 `FanitoTests/Support` 里的假服务和测试专用的偏好域，不得连真实控制服务、写用户的偏好或碰风扇。
- 风扇控制的审查意见要先写成会失败的测试再修。
- 构建失败时必须保留当前运行实例，并先报告或修复构建错误，不得启动失败或过期的产物。

## 运行最新版

- 每次完成代码修改并验证构建成功后，必须关闭所有正在运行的旧 Fanito 实例，再启动刚构建的 `$PWD/DerivedData/Build/Products/Debug/Fanito.app`。
- 终止进程前必须先通过完整可执行文件路径确认 PID，只关闭 Fanito 实例，不得使用会误伤其他应用的宽泛进程匹配。
- 启动后再次检查进程列表，确保只运行一个来自当前 checkout（主 checkout 或 worktree）Debug 构建目录的 Fanito 实例，便于用户直接验收最新效果。
- 仅文档变更不要求重新构建或重启应用。

## 发布版本

- 完整发布说明以 `docs/RELEASING.md` 为准；任何发布方式都不得手工修改生成的 `appcast.xml`，不得移动已经发布的版本标签。
- 发版必须按全局技能 `mac-release` 使用共用脚本 `~/.agents/skills/mac-release/scripts/mac-release <MAJOR.MINOR.PATCH>`（Fanito 的配置在 `scripts/release-config.sh`），不得手工重复脚本中的构建、签名、公证、打包、签名 appcast、打标签和创建 GitHub Release 步骤。
- 运行发布脚本前，必须确认当前位于 `master`、工作区干净、`HEAD` 已推送并与 `origin/master` 完全一致，`gh auth status` 有效，登录钥匙串内有 Developer ID Application 证书、名为 `notary` 的公证凭据，以及账户名为 `com.seaony.Moni` 的 Sparkle 私钥（和 CodeEdge、Diskit 共用）。
- 发布脚本会从最新 appcast 推导递增的 bundle build number，构建 `arm64` 与 `x86_64` 通用应用，用 Developer ID 签名并开启 Hardened Runtime，公证并装订 DMG，生成 ZIP 和带 EdDSA 签名的 appcast，完成验证后推送注释标签并创建 GitHub Release；产物保存在 `build/releases/vMAJOR.MINOR.PATCH/`。
- 发布脚本不会替代源码的 commit 与 `master` push。用户要求“发版本”时，应先完成并推送当前源码提交，再运行发布脚本；脚本中途失败时，修复已确认的失败原因后以同一条命令重跑，它会接着上次的进度。
