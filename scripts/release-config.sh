# 发版配置，由私有发版中心 Seaony/mac-release-hub 的 scripts/mac-release 读取，在 Mac mini Runner 上执行。
# 默认用 Developer ID 签名并公证，Sparkle 私钥在发版钥匙串里，账户名见 docs/RELEASING.md。
APP_NAME=Fanito
# 带背景图和固定图标布局的安装窗口，配置见 scripts/dmg/
DMG_SETTINGS=scripts/dmg/dmg-settings.py

# 发版前必跑：名字检查、两套 XCTest、控制服务的独立测试。测试用本地签名，不依赖开发证书。
# 函数体用子 shell：发版中心开着 set -u，函数里设的 RETURN trap 会一直挂着，之后别的函数返回时就会报变量未定义
release_test() (
    derived="$(mktemp -d)"
    trap 'rm -rf "$derived"' EXIT
    git diff --check "$(git hash-object -t tree /dev/null)" HEAD
    scripts/check-forbidden-names.sh
    xcodebuild test -project Fanito.xcodeproj -scheme Fanito -destination 'platform=macOS' \
        -derivedDataPath "$derived" CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=
    scripts/test-helper-shutdown.sh
)

# 发版中心先做无签名构建再补签，这里先裁剪非沙盒用不到的 Sparkle 组件并重签。
# codesign 按文件名推断标识时会去掉 .helper，把服务签成 com.seaony.Fanito，
# 所以按工程里的标识单独重签服务，再重封外层 App。
release_build() {
    default_build
    scripts/trim-sparkle.sh "$APP_PATH"
    if [[ "$SIGNING" == adhoc ]]; then
        codesign --force --deep --sign - "$APP_PATH"
        return 0
    fi
    [[ "$SIGNING" == developer-id ]] || return 0
    sign_inside_out "$APP_PATH"
    codesign --force --sign "$SIGN_IDENTITY" --options runtime --timestamp \
        --identifier com.seaony.Fanito.helper "$APP_PATH/Contents/Library/LaunchServices/com.seaony.Fanito.helper"
    codesign --force --sign "$SIGN_IDENTITY" --options runtime --timestamp \
        --preserve-metadata=identifier,entitlements "$APP_PATH"
}

release_validate() { scripts/validate-release.sh "$@"; }
