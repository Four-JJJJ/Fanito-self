#!/bin/bash
# 裁剪打包进 App 的 Sparkle.framework 中未使用的内容：
# 1. 非沙盒应用未启用 SUEnableDownloaderService / SUEnableInstallerLauncherService，
#    不会调用 XPCServices 里的 Downloader.xpc 与 Installer.xpc；
# 2. 只保留 Fanito 支持的语言（Base/en、zh_CN/zh-Hans、ja、ru），删除其余语言包。
# 裁剪后必须由外层流程重新对 App 由内到外签名。

set -euo pipefail

app_path="${1:?Usage: trim-sparkle.sh <app-path>}"
sparkle_dir="$app_path/Contents/Frameworks/Sparkle.framework/Versions/Current"

[[ -d "$sparkle_dir" ]] || {
    echo "Sparkle.framework not found in $app_path" >&2
    exit 1
}

rm -rf "$sparkle_dir/XPCServices"

for res_dir in "$sparkle_dir/Resources" "$sparkle_dir/Updater.app/Contents/Resources"; do
    [[ -d "$res_dir" ]] || continue
    for lproj in "$res_dir"/*.lproj; do
        [[ -d "$lproj" ]] || continue
        case "$(basename "$lproj")" in
            Base.lproj|en.lproj|zh_CN.lproj|zh-Hans.lproj|ja.lproj|ru.lproj)
                ;;
            *)
                rm -rf "$lproj"
                ;;
        esac
    done
done
