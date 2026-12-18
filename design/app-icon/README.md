# App 图标和 Logo

## 现在用的

- App 图标：风扇 logo「透色玻璃圈」，工程里的 `Fanito/AppIcon.icon/Assets/` 使用按原图 1:1 矢量化重绘的 `AppIcon-light.svg` 和 `AppIcon-dark.svg`（大幅减小 `Assets.car` 体积），位图参考原图保留在 `正式资源/AppIcon-light-1024.png` 和 `正式资源/AppIcon-dark-1024.png`。
  - 画面：整张浅灰（暗色为午夜蓝）平底板，中间一个深色圆形开口，外圈是一道黑内环加一圈透出叶片颜色的半透明玻璃环；圆里是四片叶的风扇，配色依次为天蓝（左上）、湛蓝（右上）、蓝紫（右下）、珊瑚（左下），白色中心轴。
- 工程用 Icon Composer 格式的 `Fanito/AppIcon.icon`：只有一个图层，默认外观用亮色图，深色外观（`image-name-specializations` 里的 `dark`）用暗色图，不开液态玻璃。macOS 26 以前的系统，由 Xcode 构建时从它自动生成普通图标。
- 换图时记得同步检查 `Fanito/AppIcon.icon/Assets/` 里的图（DMG 卷图标默认也取这里）。可以用 Icon Composer 自带的 `ictool` 先渲染检查亮、暗外观：

```sh
"/Applications/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool" Fanito/AppIcon.icon \
  --export-image --output-file /tmp/fanito-dark.png --platform macOS --rendition Dark --width 1024 --height 1024 --scale 1
```

- DMG 卷图标默认取 `Fanito/AppIcon.icon/Assets/AppIcon-light.svg`（见 `scripts/dmg/dmg-settings.py`）。
- DMG 安装窗口背景还是按改名前旧图标的主色 `FD6A2C` 生成的，没有跟着新图标换。

## 抽卡记录

- 第1批（改名前，20 张，图和提示词在 `第1批/`）：当时选了 L3（会笑的仪表盘，橙到珊瑚红渐变底），改名 Fanito 后已换掉。
- Fanito logo（14 轮，候选没有进仓库）：
  - 液态玻璃、风扇加小动物、拟人形象几轮都被否：元素多、不干净，风扇和动物揉在一起显得怪。
  - 「macOS 工具图标质感」那轮的机箱风扇定下方向：冷暖配色、深夜蓝、带一点 3D。之后在这个风格里换造型，选中「厚边框小扇」。
  - 金属拉丝、香槟、深橙这类写实质感被否，logo 不是风扇渲染图。
  - 定稿前参考一款系统监控菜单栏工具图标的结构：去掉外框和 3D 倒角，整张是平底板加圆形开口；又嫌太平，加了外圈厚度、叶片体积和微凸的中心轴，5 种外圈里选了「透色玻璃圈」。
  - 之后嫌风扇太小、四周底板留得多：整个圆形风扇从占画布约 75% 放大到约 87%，每边留白从约 125px 缩到约 60px，其余不变，亮暗两张一起换。

对比图不进仓库，需要时重新生成：

```sh
swift ~/.agents/skills/icon-logo/scripts/contact-sheet.swift design/app-icon/第1批
```
