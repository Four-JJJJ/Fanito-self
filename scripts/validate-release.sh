#!/bin/bash
# 发版产物校验。发版中心构建签名后只传 App 调用一次，生成 appcast 后再把 App、appcast、ZIP、Sparkle 工具目录一起传进来调用一次。
# 更新签名默认用 App 内置的 SUPublicEDKey 验证；换密钥的过渡版用 UPDATE_SIGNING_PUBLIC_KEY 指定已装版本里的旧公钥。

set -euo pipefail

app_path="${1:?Usage: validate-release.sh <app-path> [appcast-path] [zip-path] [sparkle-bin]}"
appcast_path="${2:-}"
zip_path="${3:-}"
info_path="$app_path/Contents/Info.plist"
helper_path="$app_path/Contents/Library/LaunchServices/com.seaony.Fanito.helper"
verifier="$(cd "$(dirname "$0")" && pwd)/verify-ed25519.swift"

fail() {
    echo "$1" >&2
    exit 1
}

[[ -d "$app_path" && -f "$info_path" ]] || fail "Application bundle is missing or invalid: $app_path"
[[ -f "$helper_path" ]] || fail "Fan control helper is missing: $helper_path"

plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$2"; }
feed_url="$(plist SUFeedURL "$info_path")"
public_key="$(plist SUPublicEDKey "$info_path")"
bundle_version="$(plist CFBundleVersion "$info_path")"
short_version="$(plist CFBundleShortVersionString "$info_path")"
minimum_system="$(plist LSMinimumSystemVersion "$info_path")"
update_key="${UPDATE_SIGNING_PUBLIC_KEY:-$public_key}"

[[ "$feed_url" == https://* ]] || fail "SUFeedURL must use HTTPS."
[[ -n "$bundle_version" && -n "$short_version" ]] || fail "Bundle versions must not be empty."
for key in "$public_key" "$update_key"; do
    key_length="$(printf '%s' "$key" | base64 --decode | wc -c | tr -d ' ')"
    [[ "$key_length" == "32" ]] || fail "Sparkle public keys must decode to 32 bytes."
done
[[ -d "$app_path/Contents/Frameworks/Sparkle.framework" ]] || fail "Sparkle.framework is missing from the application bundle."
for notice in LICENSE NOTICE; do
    [[ -s "$app_path/Contents/Resources/$notice" ]] || fail "$notice is missing from the application bundle."
done

for executable in "$app_path/Contents/MacOS/Fanito" "$helper_path"; do
    sections="$(xcrun size -arch all -m "$executable")"
    if grep -Eq '__llvm_(covmap|prf_cnts)' <<< "$sections"; then
        fail "Code coverage is enabled in the release executable: $executable"
    fi
done

# 控制服务和主程序必须同架构，否则另一种芯片的 Mac 上服务起不来
app_archs="$(lipo -archs "$app_path/Contents/MacOS/Fanito" | tr ' ' '\n' | sort | xargs)"
helper_archs="$(lipo -archs "$helper_path" | tr ' ' '\n' | sort | xargs)"
[[ "$app_archs" == "$helper_archs" ]] || fail "Helper architectures ($helper_archs) differ from the app ($app_archs)."

codesign --verify --deep --strict --verbose=2 "$app_path"

# 服务只接受同团队、Developer ID 签名的 App，两边签名身份必须对得上
signing_detail() { codesign -dvv "$1" 2>&1; }
app_signing="$(signing_detail "$app_path")"
helper_signing="$(signing_detail "$helper_path")"
team="$(sed -n 's/^TeamIdentifier=//p' <<< "$app_signing")"
[[ -n "$team" && "$team" != "not set" ]] || fail "The app has no signing team."
for detail in "$app_signing" "$helper_signing"; do
    grep -q '^Authority=Developer ID Application:' <<< "$detail" || fail "Release binaries must be signed with Developer ID Application."
    grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' <<< "$detail" || fail "Release binaries must use the hardened runtime."
done
grep -q '^Identifier=com\.seaony\.Fanito\.helper$' <<< "$helper_signing" || fail "Helper signing identifier is not com.seaony.Fanito.helper."
[[ "$(sed -n 's/^TeamIdentifier=//p' <<< "$helper_signing")" == "$team" ]] || fail "Helper signing team differs from the app."

verify_signature() {
    xcrun swift "$verifier" "$update_key" "$@" || fail "Sparkle signature does not verify with the installed update key: $2"
}

if [[ -n "$appcast_path" ]]; then
    [[ -f "$appcast_path" ]] || fail "Appcast is missing: $appcast_path"
    xmllint --noout "$appcast_path"
    xpath() { xmllint --xpath "$1" "$appcast_path" 2>/dev/null || true; }
    item="//*[local-name()='item'][*[local-name()='version']='$bundle_version']"
    enclosure="$item/*[local-name()='enclosure']"
    [[ "$(xpath "count($item)")" == "1" ]] || fail "Appcast must contain exactly one item for build $bundle_version."
    [[ "$(xpath "string($item/*[local-name()='shortVersionString'])")" == "$short_version" ]] \
        || fail "Appcast item version does not match $short_version."
    [[ "$(xpath "string($item/*[local-name()='minimumSystemVersion'])")" == "$minimum_system" ]] \
        || fail "Appcast minimum system version does not match $minimum_system."
    enclosure_url="$(xpath "string($enclosure/@url)")"
    enclosure_length="$(xpath "string($enclosure/@length)")"
    enclosure_signature="$(xpath "string($enclosure/@*[local-name()='edSignature'])")"
    [[ "$enclosure_url" =~ ^https://github\.com/.+/releases/download/ ]] || fail "Appcast does not point to a GitHub release asset."
    [[ -n "$enclosure_signature" ]] || fail "Appcast does not contain an EdDSA archive signature."

    # 签名注释里记着被签的长度，已装版本按这段内容校验整个 appcast
    feed_signature="$(sed -n 's/^edSignature: //p' "$appcast_path")"
    feed_length="$(sed -n 's/^length: //p' "$appcast_path")"
    [[ -n "$feed_signature" && -n "$feed_length" ]] || fail "Appcast is not signed; SURequireSignedFeed would reject it."
    verify_signature "$feed_signature" "$appcast_path" "$feed_length"

    if [[ -n "$zip_path" ]]; then
        [[ -f "$zip_path" ]] || fail "Update archive is missing: $zip_path"
        [[ "$(basename "$enclosure_url")" == "$(basename "$zip_path")" ]] || fail "Appcast URL does not name $(basename "$zip_path")."
        [[ "$(stat -f %z "$zip_path")" == "$enclosure_length" ]] || fail "Appcast length does not match the update archive."
        verify_signature "$enclosure_signature" "$zip_path"
        # 解开 ZIP 再查一遍，确认装上去的就是这次构建
        unpacked="$(mktemp -d)"
        trap 'rm -rf "$unpacked"' EXIT
        ditto -x -k "$zip_path" "$unpacked"
        unpacked_app="$unpacked/$(basename "$app_path")"
        [[ "$(plist CFBundleVersion "$unpacked_app/Contents/Info.plist")" == "$bundle_version" ]] \
            || fail "The update archive contains a different build."
        codesign --verify --deep --strict "$unpacked_app"
    fi
fi

echo "Validated $short_version ($bundle_version)"
