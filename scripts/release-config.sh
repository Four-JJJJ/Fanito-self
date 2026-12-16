# 发版配置，由私有发版中心 Seaony/mac-release-hub 的 scripts/mac-release 读取，由 Mac mini Runner 执行。
# 默认用 Developer ID 签名并公证，Sparkle 私钥和 CodeEdge、Diskit 共用钥匙串里的 com.seaony.Moni。
APP_NAME=Fanito
release_validate() { scripts/validate-release.sh "$1" "${2:-}"; }
# 带背景图和固定图标布局的安装窗口，配置见 scripts/dmg/
DMG_SETTINGS=scripts/dmg/dmg-settings.py
