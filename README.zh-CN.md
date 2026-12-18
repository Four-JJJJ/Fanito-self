<p align="center">
  <a href="https://fanito.mameya.app/zh/">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/assets/icon-512-dark.png">
      <img src="docs/assets/icon-512.png" width="96" alt="Fanito">
    </picture>
  </a>
</p>

<h1 align="center">Fanito</h1>

<p align="center">
  <strong>风扇突然响了，看看刚才哪儿热了。</strong><br>
  点开 Mac 菜单栏，对照温度曲线和风扇转速。支持调速的机型还可以自定义风扇曲线。
</p>

<p align="center">
  <a href="https://github.com/Seaony/Fanito/releases/latest"><strong>下载 Mac 版</strong></a> ·
  <a href="https://fanito.mameya.app/zh/">官网</a> ·
  <a href="README.md">English</a><br>
  <sub>macOS 15 及以上 · 支持 Apple 芯片和 Intel 芯片 · 已签名并通过 Apple 公证</sub>
</p>

<p align="center">
  <img src="docs/assets/promo/fanito-demo-zh.webp" width="400" alt="Fanito 菜单栏面板，展示风扇转速、温度曲线和系统负载的变化">
  <br><sub>菜单栏面板演示，使用示例数据</sub>
</p>

## 第一次打开 Fanito

1. 从[最新版本](https://github.com/Seaony/Fanito/releases/latest)下载 DMG，打开后把 `Fanito.app` 拖进「应用程序」。启动后在菜单栏里找它，默认显示风扇图标和芯片温度，不显示 Dock 图标。
2. 点开 Fanito，回看最近 **10 分钟、30 分钟或 1 小时** 的温度曲线和风扇转速柱状图。鼠标停在图上就能看当时的读数，按 **⌘R** 立即刷新。再点一次菜单栏图标或按 **Esc** 收起面板。
3. 点面板底部的齿轮或按 **⌘,**，打开「设置 → 显示」。默认只列出已开启的指标，顺序与菜单栏一致。点「展开更多」查看其余指标。新开启的指标排在已开启项的末尾，拖动左侧手柄可以调整顺序，点指标行可以选择样式。

只看读数无需安装风扇控制服务。能读到哪些温度、功耗和转速数据，取决于 Mac 机型。具体采集方式见[数据源说明](docs/DATA_SOURCE_AUDIT.md)。

## 哪些信息值得常看

| 位置 | 可以看到什么 |
| --- | --- |
| 菜单栏 | 可组合风扇转速、温度、整机功耗、CPU 和 GPU 占用、内存、网络速度、启动卷空间、磁盘读写。温度取 CPU 和 GPU 中较高的可用读数。多风扇可选最高、最低或平均转速。内存和存储可选已用、可用或使用率。已开启的指标可同时展开，对比显示样式。网速可选「双层网速」，上行显示上传、下行显示下载。光点随各自速率向上或向下流动，空闲时静止。磁盘图标上的箭头向外表示读取，向内表示写入。两项都能单独显示一个方向。全关时保留风扇图标。升级后沿用原来的指标和样式。菜单栏数字每 5 秒取这段采样的平均，变化不大时保持不动，位数变化也不挤动旁边的图标；面板和提醒仍用原始读数。 |
| 面板 | 对照 CPU、GPU、SSD 和电池的温度变化。温度标题旁的圆点显示 macOS 有没有因为发热而降频：中度标橙，重度及以上标红，降频时圆点向外扩散。CPU 区块显示占用率和最快那类核心的实际频率（仅 Apple 芯片），把指针移到核心柱上可查看所在簇的频率和最高频率。电源区块把电脑画成一个黑洞：盘转得越快、粒子越多，整机功耗越高；适配器送来的电像物质一样被吸进盘里，充电时一束绿色喷流射向电池。把指针移到电源图上，可查看电池健康度（系统报告提供的最大容量）和循环次数，上下移动指针还能换个角度看。下方的 CPU、内存、GPU、网络、存储和电源区块可以拖动排序，不常看的在「显示」里隐藏，温度图和「CPU 占用排行」也能在那里关掉。最下面的「CPU 占用排行」显示哪些应用占了最多 CPU，指针移到份额条上能看每一段是谁、占多少，常见的系统进程会附一句说明；展开能看前 5 名，指针移到普通应用上可以直接退出它。 |
| 通知 | 在「提醒」里设置 CPU 占用率、CPU 温度、内存使用率和启动卷使用率的阈值。读数连续 30 秒达到或超过阈值才会通知，还可以开启提示音和每 5 分钟重复提醒。 |

在「通用」里可以切换浅色或深色外观、让界面语言跟随系统（默认），也可以指定英语、简体中文、日语或俄语、开启登录时启动，或把刷新间隔设为 0.3 到 5 秒。

设置页的强调色跟随 macOS。菜单栏和设置页使用无框的单色五叶图标。只有面板里的转速读数旁保留圆框。菜单栏和面板里的叶片随实测转速旋转，轴心保持固定。风扇转速条在深色模式下为柔白色，浅色模式下为深灰色。填充显示实测转速，手动模式下的小竖条表示目标。

在「通用 → 外观 → 温度单位」选择摄氏度（默认）或华氏度。切换单位后，菜单栏、面板、风扇曲线和提醒会同步换算，实际调速和提醒温度保持不变。曲线控制点按 1°C 调整，输入华氏度后会显示最接近的可用值。

在「通用 → 外观 → 字体」里选择 Mac 上已安装的文字字体，菜单栏读数、面板和设置页会一起切换。选「系统字体」即可恢复默认。macOS 的系统菜单和对话框保留系统字体。

## 想自己调节风扇时

选「自动」就由 macOS 管理风扇。如果机型支持调速，在「设置 → 风扇」里安装控制服务即可自己调节。若 macOS 提示需要批准，请到「系统设置」的「登录项」里允许 Fanito。

更新后，如果已启用的旧服务拒绝连接，Fanito 会尝试自动重新注册一次。若仍提示「控制服务不可用」，可在「设置 → 风扇」里点「重新安装」。

- **按温度调速。** 在面板里选「安静」「均衡」或「强冷」。想让风扇早一点加速，可以在「风扇」设置里拖动曲线上的控制点；点曲线可以加点，点控制点可以输入精确数值。也可以新建一个自定义预设。
- **手动调速。** 选「手动」后直接拖动上方转速条，风扇名称旁会显示目标百分比，松手后生效。三个短刻度分别标出 25%、50%、75%，仍可按 1% 调节，0% 对应最低转速。点两条之间的锁切换联动。锁上时一起调，解锁后分开调，再次联动时沿用左侧百分比。在「设置 → 风扇 → 交还 macOS」中选择 15 分钟、30 分钟、1 小时或「不自动交还」。

即使把面板刷新间隔设为 5 秒，Fanito 仍会约每 2 秒根据当前温度和预设曲线计算一次目标转速。

## 数据存在本机

Fanito 无需账号，不收集使用统计。设置保存在 macOS 偏好设置里。为方便重启后接着看图表，Fanito 约每分钟保存一次最近一小时的温度和风扇转速记录，退出时有变化会再保存。文件位于 `~/Library/Application Support/com.seaony.Fanito/thermal-history.json`。应用通过 [Sparkle](https://sparkle-project.org/) 从 GitHub Releases 检查和下载更新。

在「设置 → 关于」里选择「导出日志」，可以把文本文件存到指定位置。分享前请先检查内容。报告里的家目录和路径中的用户名会换成 `~` 和 `<user>`，不包含电脑名称。内容有：应用、系统和芯片信息，应用的安装位置和代码签名是否有效，温度传感器和风扇读数，这颗芯片能提供哪些温度来源，风扇控制服务状态，Fanito 的偏好设置，最近的 Fanito 崩溃报告摘要，最近 24 小时 Fanito 自己的日志和导出时间。如果应用打不开，可以在终端运行 `/Applications/Fanito.app/Contents/MacOS/Fanito --export-diagnostics ~/Desktop/fanito-diagnostics.txt`，导出不依赖应用窗口的那部分内容，外加控制服务的注册状态和 `launchctl` 里的运行状态。Fanito 运行时再次打开它（比如在访达或启动台里），会弹出设置窗口，菜单栏图标被挤掉时也能用。

## 构建与测试

Fanito 使用 AppKit 和 Core Animation，读数、按钮反馈、分段切换和内容展开收起使用 SwiftUI 原生动画。这些过渡遵循 macOS 的「减少动态效果」设置。使用 Xcode 26.6 或更新版本构建。

```sh
git clone https://github.com/Seaony/Fanito.git
cd Fanito
xcodebuild -project Fanito.xcodeproj -scheme Fanito -configuration Debug \
  -derivedDataPath "$PWD/DerivedData" build
```

要运行 Debug 版，先退出已打开的 Fanito，再执行 `open DerivedData/Build/Products/Debug/Fanito.app`。

```sh
xcodebuild test -project Fanito.xcodeproj -scheme Fanito -destination 'platform=macOS' \
  -derivedDataPath "$PWD/DerivedData" -enableCodeCoverage YES
scripts/test-helper-shutdown.sh
```

控制器测试使用假服务和独立的偏好域。控制服务测试用内存中的假驱动验证转速限制、回滚、断连、睡眠和退出，不改动真实硬件设置。

[关键行为覆盖清单](docs/testing/关键行为覆盖.md) · [发版说明](docs/RELEASING.md)
