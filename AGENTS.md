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
- 改代码前先读 @LESSONS.md （以前做过又返工的事和由此得出的规则；怎么记、怎么计数和升级，写在它的开头）。
- 只修改当前需求直接涉及的代码；禁止顺手重构、格式化无关文件或增加未要求的机制。
- 不为省一点性能牺牲用户看到的结果，也不为它绕复杂逻辑。面板关着时降频采样、跳过采样、按开关走两套节奏这类做法，一律不做：它们省下的 CPU 微乎其微，换来的是打开面板时曲线只有半截、历史缺一段、读数滞后，修的时候还要再绕一圈。性能优化只做不改变显示结果的（如内容没变就不重画）；确实需要降频时，先实测能省多少，再问用户。
- 涉及面板区块时，优先复用 `Fanito/Views/Panel` 里现有区块和 `Fanito/Views/Components/Motion.swift` 中的布局与动画基线。
- 保留现有 `PreferenceKey`、`UserDefaults` 和 `@AppStorage` 的持久化兼容性；需要改变已保存数据结构时必须明确处理迁移。迁移和改默认值的测试要带着用户自己设过的值跑，确认不会被覆盖。
- 读取或解析失败就是「不知道」，不能当成 0、空或没变：温度读不到不能当成 0 度去降转速，存档解析不了不能当成空的再写回去覆盖。要么保留上一次的值，要么明确显示读取失败。
- 不得把密钥、令牌、证书、签名材料或本机凭据写入仓库。
- 除「开发流程」里已授权的步骤外，未经用户在当前任务中明确允许，不得 commit、push、创建分支或使用 Git worktree。
- 未经用户明确允许，不得使用浏览器控制或 Computer Use 做界面操作和视觉验收。

## 开发流程

写功能、修 bug 或重构时，默认在独立的 worktree 里做；只改文档这类纯文字的小改动可以直接在 master 上做。主 checkout 始终停在 master，不切换分支。

1. 开工：在主 checkout 里从 master 拉出 worktree，放在仓库外的同级目录：`git worktree add -b feat/<名字> ../Fanito-worktrees/<名字> master`。名字用简短的英文短横线格式，修 bug 用 `fix/` 前缀。
2. 开发和验收都在 worktree 里完成。「构建与验证」和「运行最新版」的命令照常在 worktree 目录下执行，`$PWD/DerivedData` 就是 worktree 自己的构建目录，首次构建会完整编译一遍。
3. 合并：验收通过后，在 worktree 里提交（一句中文大白话；一次任务里有几件互不相干的改动，就分成几个提交），先 `git rebase master`，再回到主 checkout 执行 `git merge --ff-only <分支>`，保持 master 的线性历史。如果主 checkout 里有未提交的改动和本次改到的文件冲突，就停下来问。
4. 换回主 checkout 的构建：合并后在主 checkout 重新执行 Debug 构建，按「运行最新版」关掉从 worktree 启动的实例，改为启动主 checkout 的产物。App 发现自己的路径变了，会重新注册风扇控制服务（`FanServiceManager.needsReRegistration`），所以这一步必须在删除 worktree 之前完成，否则已注册的服务会指向一个已被删除的 App。
5. 清理：`git worktree remove ../Fanito-worktrees/<名字>`，再 `git branch -d <分支>`。

在本项目里，开 worktree、在 worktree 里提交、合并回 master、清理这几步已经获得授权，验收通过后一口气做完再汇报。推送不在授权范围内，仍然等明确指示。

### 外部 PR

- 绝不在外部 PR 上点「Approve and run」。发版 Runner 所在的 Mac mini 钥匙串里有签名证书、公证凭据和 Sparkle 私钥，PR 自带的工作流一旦获准，就会在那台机器上运行并能导出它们。Fanito 没有 PR 检查，不存在需要批准的正常情况。
- 构建前先读完 diff，重点看 `.github/`、`Fanito.xcodeproj/project.pbxproj`（有没有新增构建脚本）、`Package.resolved`（依赖有没有换源）、`scripts/` 和 `FanitoHelper/`。
- 拉进 worktree 验收：`git worktree add --detach ../Fanito-worktrees/pr-<编号> master`，进去后 `gh pr checkout <编号> -b pr-<编号>`，再按「构建与验证」跑完。
- 在 GitHub 上用「Rebase and merge」合并，保持线性历史和作者署名。合并等于推送，每次都要等用户明确同意。合并后在主 checkout 执行 `git pull --ff-only`，再按上面第 4、5 步换回构建并清理，本地分支用 `git branch -D pr-<编号>` 删除。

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
- 修 Bug 补的测试，要把旧代码临时放回去跑一遍，亲眼看到它失败（断言失败才算，编译错误或被跳过不算），在汇报里写明失败信息，再恢复修复确认通过。
- 构建失败时必须保留当前运行实例，并先报告或修复构建错误，不得启动失败或过期的产物。

## 运行最新版

- 每次完成代码修改并验证构建成功后，必须关闭所有正在运行的旧 Fanito 实例，再启动刚构建的 `$PWD/DerivedData/Build/Products/Debug/Fanito.app`。
- 终止进程前必须先通过完整可执行文件路径确认 PID，只关闭 Fanito 实例，不得使用会误伤其他应用的宽泛进程匹配。
- 启动后再次检查进程列表，确保只运行一个来自当前 checkout（主 checkout 或 worktree）Debug 构建目录的 Fanito 实例，便于用户直接验收最新效果。
- 仅文档变更不要求重新构建或重启应用。

## 发布版本

- 完整发布说明以 `docs/RELEASING.md` 为准；任何发布方式都不得手工修改生成的 `appcast.xml`，不得删除或移动已经发布的版本标签。
- **重要（覆盖全局 `mac-release` 技能）**：Fanito 已全面迁移到局域网 Mac mini 的 GitHub Self-hosted Runner 自动发版（`.github/workflows/release.yml` → `Seaony/mac-release-hub`）。**绝对不要在主力机本地运行 `~/.agents/skills/mac-release/scripts/mac-release` 或手工执行构建、签名、公证**；Fanito 专属差异配置仍在 `scripts/release-config.sh`。
- 用户要求“发版 / 发布新版本”时，AI 必须按以下闭环执行：
  1. 先按 `LESSONS.md` 开头的办法，把上一个标签以来的提交扫一遍，补记漏掉的返工。再确认所有待发源码已合并到 `master`、工作区干净，并已推送到 `origin/master`（若用户未指定版本号，先用 `gh release list --limit 1` 查上一版后确定新版本号；如有手写更新说明先提交 `docs/release-notes/v<版本号>.md`）。
  2. **常规正式发版**：打注释标签并推送，自动触发 Mac mini Runner：
     ```bash
     git tag -a v<MAJOR.MINOR.PATCH> -m "Fanito <MAJOR.MINOR.PATCH>"
     git push origin v<MAJOR.MINOR.PATCH>
     ```
     需要附加临时更新提示时，写进标签说明正文：`git tag -a v<版本号> -m "Fanito <版本号>" -m "临时提示"`。试跑用手动触发（默认 `dry_run=true`，不打标签不发布）；手动触发加 `-f dry_run=false [-f release_note="……"]` 时，这次运行只在 `master` 最新提交上替你打标签推送，真正的发版仍由标签触发的那次运行完成：
     ```bash
     gh workflow run release.yml --ref master -f version=<MAJOR.MINOR.PATCH>
     ```
  3. **盯完并验收**：推标签后通过 `gh run list --workflow release.yml --limit 1` 拿到标签运行的 run ID，用 `gh run watch <run_id> --exit-status` 后台跟进直到结束；成功后核实 `gh release view v<版本号>` 已公开再向用户汇报，不要推完标签就撒手不管。
  4. **失败处理**：先用 `gh run view <run_id> --log-failed` 查清原因。若是网络或 Apple 公证排队超时，直接 `gh run rerun <run_id>`（Mac mini 会在 `~/release-cache/Fanito/v<版本号>/` 保留 `notary-id` 断点续等，绝不要回退到本地发版）。若是代码编译问题，修复并推到 `master` 后按实际情况处理。
