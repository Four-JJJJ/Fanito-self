<p align="center">
  <a href="https://fanito.mameya.app/">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/assets/icon-512-dark.png">
      <img src="docs/assets/icon-512.png" width="96" alt="Fanito">
    </picture>
  </a>
</p>

<h1 align="center">Fanito</h1>

<p align="center">
  <strong>See when your Mac heats up and how its fans respond.</strong><br>
  Compare temperatures and fan speeds from the menu bar. On supported Macs, tune the fan curves yourself.
</p>

<p align="center">
  <a href="https://github.com/Seaony/Fanito/releases/latest"><strong>Download for Mac</strong></a> ·
  <a href="https://fanito.mameya.app/">Website</a> ·
  <a href="README.zh-CN.md">简体中文</a><br>
  <sub>macOS 15 or later · Apple silicon and Intel · Signed and notarized</sub>
</p>

<p align="center">
  <img src="docs/assets/promo/fanito-demo.webp" width="400" alt="Fanito panel showing fan speeds, temperature history and system load over time">
  <br><sub>Menu bar panel with sample readings</sub>
</p>

## Your first look

1. Open the DMG from the [latest release](https://github.com/Seaony/Fanito/releases/latest), drag `Fanito.app` into Applications and launch it. Look in the menu bar for a fan icon and the chip temperature. The Dock icon is off by default.
2. Click Fanito and choose **10 min**, **30 min** or **1 h**. Follow the temperature lines and fan speed bars over the same period. Hover over either chart for readings or press **⌘R** to refresh. Click the menu bar icon again or press **Esc** to close the panel.
3. Click the gear or press **⌘,** to open **Settings → Display**. The list shows your enabled metrics in menu bar order. Choose **Show more** to see the rest. Newly enabled metrics appear after the ones already on. Drag the handles to change the order or click a row to adjust its style.

Monitoring works without the fan control service. Temperature, power and fan speed readings vary by Mac. See [how Fanito measures them](docs/DATA_SOURCE_AUDIT.md) (in Chinese).

## What to keep in view

| Where | What you can see |
| --- | --- |
| Menu bar | Combine fan speed, temperature, power draw, CPU and GPU usage, memory, network speed, startup disk space and disk activity. Temperature shows the higher available CPU or GPU reading. Choose fastest, slowest or average fan speed, used or available capacity or percent used, and one or both transfer directions. Expand multiple enabled metrics to compare styles. Stacked rates show uploads above downloads in one column. Dots move up for uploads and down for downloads. Each direction smoothly follows its transfer rate and stops when idle. An arrow pointing out of a drive means read, and an arrow pointing into it means write. Turning every reading off leaves the fan icon. Upgrades keep your existing reading and style. Menu bar readings average over 5 seconds and hold still when the change is small, and a wider number does not push neighboring icons. The panel and alerts keep the raw readings. |
| Panel | Compare CPU, GPU, SSD and battery temperatures. The dot next to the temperature title shows whether macOS is throttling because of heat: orange for moderate, red for heavy or worse, with a ripple while throttling. The CPU block shows usage and the current frequency of the fastest cores (Apple silicon only). Hover over a core to see its cluster’s frequency and maximum. The power block draws your Mac as a black hole: the faster its disk spins and the more particles it carries, the more power the Mac draws. Power from the adapter falls in like matter, and a green jet flows to the battery while charging. Hover over the power diagram to see battery health (maximum capacity) and cycle count when available, and move the pointer up or down to change the viewing angle. Drag the CPU, memory, GPU, network, storage and power blocks into place. Hide the temperature chart, Top CPU Apps or unused blocks in **Display**. At the bottom, **Top CPU Apps** shows which apps take the biggest share of the CPU. Hover over the bar to see who each part is, with a short note for busy system processes. Expand it to see the top five, and hover over an app to quit it. |
| Notifications | In **Alerts**, set limits for CPU usage, CPU temperature, memory usage and startup disk usage. A reading must stay at or above its limit for 30 seconds. Sound and five-minute reminders are optional. |

In **General**, choose light or dark mode, follow the system language (default) or select English, Simplified Chinese, Japanese or Russian, launch at login or set the refresh interval from 0.3 to 5 seconds.

Settings use the macOS accent color. The menu bar and settings use a monochrome five-blade fan without a rim. Only the fans next to the panel’s RPM readings have a rim. In the menu bar and panel, the blades spin with the measured fan speed while the hub stays still. Fan speed bars appear soft white in dark mode and dark gray in light mode. The fill shows measured speed. In Manual mode, the vertical marker shows the target.

In **General → Appearance → Temperature unit**, choose Celsius (default) or Fahrenheit. The menu bar, panel, fan curves and alerts update together. Switching units preserves the underlying fan and alert thresholds. Curve points use 1°C increments, so Fahrenheit entries snap to the nearest available value.

In **General → Appearance → Font**, choose an installed text font for the menu bar reading, panel and settings pages. Choose **System font** to return to the default. macOS menus and dialogs keep their system font.

## Fan control on supported Macs

Choose **Auto** to let macOS run the fans. To change fan speeds yourself, install the control service in **Settings → Fans**. If macOS requests approval, enable Fanito under **Login Items** in System Settings.

If the previous service is enabled but refuses the connection after an update, Fanito tries to register the new service once. If the service remains unavailable, click **Reinstall** in **Settings → Fans**.

- **Temperature curves.** Choose **Quiet**, **Balanced** or **Strong Cooling** in the panel. In **Fans**, drag points on a curve to change how quickly the fans speed up as temperatures rise. Click the curve to add a point, or click a point to enter exact values. You can also create one custom preset.
- **Manual control.** Select Manual, drag a fan speed bar and release to apply the percentage shown beside the fan name. Ticks mark 25%, 50% and 75%, with 1% adjustments down to the fan’s minimum speed at 0%. Click the lock between the bars to switch between linked and independent adjustments. Closing the lock applies the left fan’s percentage to both. In **Settings → Fans → Hand back to macOS**, choose 15 minutes, 30 minutes, 1 hour or Never.

Fanito checks the active curve roughly every two seconds, even with a five-second panel refresh interval.

## What stays on your Mac

Fanito needs no account and collects no usage analytics. It stores preferences in macOS user defaults. To restore charts after a restart, it saves the last hour of temperature and fan readings about once a minute and on quit in `~/Library/Application Support/com.seaony.Fanito/thermal-history.json`. [Sparkle](https://sparkle-project.org/) checks for and downloads updates from GitHub Releases.

**Settings → About → Export logs** saves a text file where you choose. Review it before sharing. Your home folder and the user name in file paths are replaced with `~` and `<user>`, and the computer name is not included. It contains app, macOS, and chip details, where the app is installed and whether its code signature is valid, temperature sensor and fan readings, which temperature sources your chip exposes, the fan control service state, Fanito's preference values, a summary of recent Fanito crash reports, the last 24 hours of Fanito's own logs, and the export time. If the app won't open, run `/Applications/Fanito.app/Contents/MacOS/Fanito --export-diagnostics ~/Desktop/fanito-diagnostics.txt` in Terminal to get the parts that don't need the app window, plus the control service's registration status and its `launchctl` state. Opening Fanito again while it runs, for example from Finder or Launchpad, brings up Settings, which helps when the menu bar icon is hidden.

## Build and test

Use Xcode 26.6 or later. Fanito uses AppKit and Core Animation, with native SwiftUI animations for numeric readings, button feedback, segment selection, and expanding or collapsing content. These transitions respect the macOS Reduce Motion setting.

```sh
git clone https://github.com/Seaony/Fanito.git
cd Fanito
xcodebuild -project Fanito.xcodeproj -scheme Fanito -configuration Debug \
  -derivedDataPath "$PWD/DerivedData" build
```

Quit any running copy before launching the Debug build with `open DerivedData/Build/Products/Debug/Fanito.app`.

```sh
xcodebuild test -project Fanito.xcodeproj -scheme Fanito -destination 'platform=macOS' \
  -derivedDataPath "$PWD/DerivedData" -enableCodeCoverage YES
scripts/test-helper-shutdown.sh
```

Controller tests use a fake service and isolated preferences. The helper suite uses an in-memory driver to test speed limits, rollback, disconnects, sleep and shutdown without changing hardware settings.

[Behavior checklist](docs/testing/关键行为覆盖.md) · [Release guide](docs/RELEASING.md) (both in Chinese)
