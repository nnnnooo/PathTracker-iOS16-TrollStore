#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
# 本脚本位于仓库根目录，因此 REPO_ROOT 就是 SCRIPT_DIR 本身。
# 旧实现写成 "$SCRIPT_DIR/.." 会指向仓库父目录，导致默认 IPA 输出到仓库外、且三个 RecordPath 兜底路径全部失效。
REPO_ROOT="$SCRIPT_DIR"
BUNDLE_ID="${BUNDLE_ID:-com.waytrace.ios16}"
if [ -z "${APP_NAME:-}" ]; then
    if [[ "$BUNDLE_ID" == *.test ]]; then
        APP_NAME="漫迹16测试"
    else
        APP_NAME="漫迹16"
    fi
fi
APP_VERSION="${APP_VERSION:-1.9.30}"
BUILD_NUMBER="${BUILD_NUMBER:-$(date +%y%m%d%H%M)}"
if [ -z "${IPA_NAME:-}" ]; then
    if [[ "$BUNDLE_ID" == *.test ]]; then
        IPA_NAME="漫迹16测试-v${APP_VERSION}.ipa"
    else
        IPA_NAME="漫迹-v${APP_VERSION}.ipa"
    fi
fi
# IPA 统一输出到与仓库同级的 ../IPAs/ 目录（/Users/forste/Documents/Lab/footprints/ios/IPAs）
# IPA 统一输出到 ios/IPAs/（仓库外层，与历史产物放在一起）
OUTPUT_DIR="${OUTPUT_DIR:-$REPO_ROOT/../IPAs}"
mkdir -p "$OUTPUT_DIR"
OUTPUT_IPA="$OUTPUT_DIR/$IPA_NAME"
if [ -z "${URL_SCHEME:-}" ]; then
    if [[ "$BUNDLE_ID" == *.test ]]; then
        URL_SCHEME="waytrace16test"
    else
        URL_SCHEME="waytrace16"
    fi
fi
if [ -z "${ENABLE_DEBUG:-}" ]; then
    if [[ "$BUNDLE_ID" == *.test ]]; then
        ENABLE_DEBUG="1"
    else
        ENABLE_DEBUG="0"
    fi
fi

echo "=========================================="
echo "🚀 开始本地编译 ${APP_NAME} v${APP_VERSION} (${BUILD_NUMBER}) [${BUNDLE_ID}] IPA..."
echo "=========================================="

# 1. 自动探测可用的 iPhoneOS SDK（优先使用当前 DEVELOPER_DIR / xcode-select）
SDK_PATH=""
if SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null)" && [ -n "$SDK_PATH" ]; then
    :
else
    for CANDIDATE in /Applications/Xcode*.app "$HOME"/Applications/Xcode*.app /Volumes/*/Xcode*.app; do
        if [ -d "$CANDIDATE/Contents/Developer" ]; then
            export DEVELOPER_DIR="$CANDIDATE/Contents/Developer"
            if SDK_PATH="$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null)" && [ -n "$SDK_PATH" ]; then
                echo "🔎 已自动定位 Xcode: $CANDIDATE"
                break
            fi
        fi
    done
fi

if [ -z "$SDK_PATH" ] || [ ! -d "$SDK_PATH" ]; then
    echo "❌ 未找到 iPhoneOS SDK！"
    echo ""
    echo "原因：当前环境仅检测到 macOS Command Line Tools（不含 iPhoneOS.sdk），"
    echo "      本地编译 iOS 应用必须依赖 Xcode 内置的 iPhoneOS.sdk。"
    echo ""
    echo "解决方法："
    echo "  1. 如果你的 Xcode 装在其他目录，请指定路径后重跑："
    echo "     DEVELOPER_DIR=/你的路径/Xcode.app/Contents/Developer bash \"$0\""
    echo "  2. 如果本机尚未安装 Xcode，请先从 App Store 或 Apple Developer 安装 Xcode，"
    echo "     然后执行：sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
    exit 1
fi

echo "📱 使用 iOS SDK: $SDK_PATH"

# 2. 自动补全 AppIcon.png（复用原版高清图标）
APPICON_DST="$SCRIPT_DIR/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
APPICON_SRC="$REPO_ROOT/RecordPath/Assets.xcassets/AppIcon.appiconset/AppIcon-light.png"
if [ ! -f "$APPICON_DST" ] && [ -f "$APPICON_SRC" ]; then
    cp "$APPICON_SRC" "$APPICON_DST"
    echo "🎨 已同步原版应用图标 AppIcon.png"
fi

# 3. 在 /tmp 准备干净的临时构建目录（避免 ~/Documents 附带 com.apple.provenance 导致 codesign 失败）
WORK_DIR="/tmp/Waytrace16_build_$(date +%s)"
APP_DIR="$WORK_DIR/Payload/Waytrace16.app"
mkdir -p "$APP_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

# 3.5 编译前静态代码门禁（设置 SKIP_AUDIT=1 可应急跳过）
if [ "${SKIP_AUDIT:-0}" != "1" ] && [ -f "$SCRIPT_DIR/scripts/audit_static.sh" ]; then
    bash "$SCRIPT_DIR/scripts/audit_static.sh"
fi

# 4. 收集全部 Swift 源文件并编译 Release 二进制
SWIFT_FILES=()
while IFS= read -r file; do
    SWIFT_FILES+=("$file")
done < <(find "$SCRIPT_DIR/Sources" -name "*.swift" | sort)

if [ "${#SWIFT_FILES[@]}" -eq 0 ]; then
    echo "❌ 未在 $SCRIPT_DIR/Sources 下找到任何 .swift 文件"
    exit 1
fi

SWIFT_EXTRA_FLAGS=()
BUILD_MODE_LABEL="Release"
if [ "$ENABLE_DEBUG" = "1" ]; then
    SWIFT_EXTRA_FLAGS+=("-D" "DEBUG")
    BUILD_MODE_LABEL="Release + DEBUG 调试工具"
fi
echo "📦 正在编译 ${#SWIFT_FILES[@]} 个 Swift 源文件 (arm64-apple-ios16.0, ${BUILD_MODE_LABEL})..."
xcrun --sdk iphoneos swiftc \
    -O \
    "${SWIFT_EXTRA_FLAGS[@]+"${SWIFT_EXTRA_FLAGS[@]}"}" \
    -swift-version 5 \
    -target arm64-apple-ios16.0 \
    -sdk "$SDK_PATH" \
    -parse-as-library \
    -module-name Waytrace16 \
    -lsqlite3 \
    "${SWIFT_FILES[@]}" \
    -o "$APP_DIR/Waytrace16"

# 4.2 提取并编译 AppIntents 元数据（使 iOS 16 系统「快捷指令」原生识别 锁定当前停留点 / 恢复定位记录）
INTENTS_SWIFT="$SCRIPT_DIR/Sources/Services/WaytraceIntents.swift"
if [ -f "$INTENTS_SWIFT" ] && xcrun --find appintentsmetadataprocessor >/dev/null 2>&1; then
    echo "⚡️ 正在编译 AppIntents 快捷指令元数据..."
    CONST_VALS_PATH="$WORK_DIR/WaytraceIntents.swiftconstvalues"
    PROTOCOLS_JSON="$WORK_DIR/const_protocols.json"
    printf '["AppIntent","AppShortcutsProvider","AppEntity","AppEnum"]\n' > "$PROTOCOLS_JSON"
    OTHER_SWIFT_FILES=()
    for f in "${SWIFT_FILES[@]}"; do
        if [ "$f" != "$INTENTS_SWIFT" ]; then
            OTHER_SWIFT_FILES+=("$f")
        fi
    done
    xcrun --sdk iphoneos swiftc \
        -frontend -typecheck \
        "${SWIFT_EXTRA_FLAGS[@]+"${SWIFT_EXTRA_FLAGS[@]}"}" \
        -swift-version 5 \
        -target arm64-apple-ios16.0 \
        -sdk "$SDK_PATH" \
        -parse-as-library \
        -module-name Waytrace16 \
        -const-gather-protocols-file "$PROTOCOLS_JSON" \
        -emit-const-values-path "$CONST_VALS_PATH" \
        -primary-file "$INTENTS_SWIFT" \
        "${OTHER_SWIFT_FILES[@]}" || true

    if [ -f "$CONST_VALS_PATH" ]; then
        SRC_LIST="$WORK_DIR/sources.list"
        CONST_LIST="$WORK_DIR/constvals.list"
        printf '%s\n' "$INTENTS_SWIFT" > "$SRC_LIST"
        printf '%s\n' "$CONST_VALS_PATH" > "$CONST_LIST"
        TOOLCHAIN_DIR="$(dirname "$(dirname "$(xcrun --find appintentsmetadataprocessor)")")"
        XCODE_VER="$(xcodebuild -version 2>/dev/null | awk '/Build version/{print $3}' || echo '16F6')"
        xcrun appintentsmetadataprocessor \
            --output "$APP_DIR" \
            --toolchain-dir "$TOOLCHAIN_DIR" \
            --module-name Waytrace16 \
            --sdk-root "$SDK_PATH" \
            --xcode-version "${XCODE_VER:-16F6}" \
            --platform-family iOS \
            --deployment-target 16.0 \
            --target-triple arm64-apple-ios16.0 \
            --source-file-list "$SRC_LIST" \
            --swift-const-vals-list "$CONST_LIST" \
            --no-app-shortcuts-localization \
            --force || echo "⚠️ AppIntents 元数据提取警告（已保留 URL Scheme 兜底）"
    fi
fi

# 4.5 编译锁屏实时活动小组件扩展（Waytrace16Widgets.appex）
WIDGET_SWIFT="$SCRIPT_DIR/Widgets/WaytraceLiveActivityWidget.swift"
SHARED_ATTRS="$SCRIPT_DIR/Sources/Shared/TrackingActivityAttributes.swift"
WIDGET_PLIST="$SCRIPT_DIR/Widgets/Info.plist"
APPEX_DIR="$APP_DIR/PlugIns/Waytrace16Widgets.appex"
if [ -f "$WIDGET_SWIFT" ] && [ -f "$SHARED_ATTRS" ] && [ -f "$WIDGET_PLIST" ]; then
    echo "🧩 正在编译锁屏实时活动扩展 Waytrace16Widgets.appex (arm64-apple-ios16.1)..."
    mkdir -p "$APPEX_DIR"
    xcrun --sdk iphoneos swiftc \
        -O \
        -swift-version 5 \
        -target arm64-apple-ios16.1 \
        -sdk "$SDK_PATH" \
        -application-extension \
        -parse-as-library \
        -module-name Waytrace16Widgets \
        -Xlinker -e -Xlinker _NSExtensionMain \
        -framework WidgetKit \
        -framework SwiftUI \
        -framework ActivityKit \
        "$SHARED_ATTRS" \
        "$WIDGET_SWIFT" \
        -o "$APPEX_DIR/Waytrace16Widgets"

    sed \
        -e 's/\$(EXECUTABLE_NAME)/Waytrace16Widgets/g' \
        -e "s/\$(PRODUCT_BUNDLE_IDENTIFIER)/${BUNDLE_ID}.widgets/g" \
        -e 's/\$(PRODUCT_NAME)/Waytrace16Widgets/g' \
        -e "s/\$(MARKETING_VERSION)/$APP_VERSION/g" \
        -e "s/\$(CURRENT_PROJECT_VERSION)/$BUILD_NUMBER/g" \
        "$WIDGET_PLIST" > "$APPEX_DIR/Info.plist"

    /usr/libexec/PlistBuddy -c "Delete :CFBundleSupportedPlatforms" "$APPEX_DIR/Info.plist" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Add :CFBundleSupportedPlatforms array" "$APPEX_DIR/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :CFBundleSupportedPlatforms:0 string iPhoneOS" "$APPEX_DIR/Info.plist"
    /usr/libexec/PlistBuddy -c "Delete :UIDeviceFamily" "$APPEX_DIR/Info.plist" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Add :UIDeviceFamily array" "$APPEX_DIR/Info.plist"
    /usr/libexec/PlistBuddy -c "Add :UIDeviceFamily:0 integer 1" "$APPEX_DIR/Info.plist"
fi

# 5. 生成替换完构建变量的 Info.plist 与 PkgInfo
echo "📝 正在写入 Info.plist..."
sed \
    -e 's/\$(EXECUTABLE_NAME)/Waytrace16/g' \
    -e "s/\$(PRODUCT_BUNDLE_IDENTIFIER)/$BUNDLE_ID/g" \
    -e 's/\$(PRODUCT_NAME)/Waytrace16/g' \
    -e "s/\$(MARKETING_VERSION)/$APP_VERSION/g" \
    -e "s/\$(CURRENT_PROJECT_VERSION)/$BUILD_NUMBER/g" \
    "$SCRIPT_DIR/Sources/Info.plist" > "$APP_DIR/Info.plist"

/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $APP_NAME" "$APP_DIR/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Set :CFBundleURLTypes:0:CFBundleURLName $BUNDLE_ID" "$APP_DIR/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Set :CFBundleURLTypes:0:CFBundleURLSchemes:0 $URL_SCHEME" "$APP_DIR/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Delete :MinimumOSVersion" "$APP_DIR/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :MinimumOSVersion string 16.0" "$APP_DIR/Info.plist"
/usr/libexec/PlistBuddy -c "Delete :CFBundleSupportedPlatforms" "$APP_DIR/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :CFBundleSupportedPlatforms array" "$APP_DIR/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleSupportedPlatforms:0 string iPhoneOS" "$APP_DIR/Info.plist"
/usr/libexec/PlistBuddy -c "Delete :UIDeviceFamily" "$APP_DIR/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :UIDeviceFamily array" "$APP_DIR/Info.plist"
/usr/libexec/PlistBuddy -c "Add :UIDeviceFamily:0 integer 1" "$APP_DIR/Info.plist"

printf "APPL????" > "$APP_DIR/PkgInfo"

# 5.5 仅 DEBUG 测试包：注入「局域网性能日志直传」地址，配合 scripts/perf_log_server.py。
# 正式包（ENABLE_DEBUG=0）不会写入任何相关键，App 侧也编译为空，不会有任何网络行为。
# PERF_LOG_ENDPOINT=0 可显式关闭；PERF_LOG_ENDPOINT=http://... 可手动指定（换网络时用）。
if [ "$ENABLE_DEBUG" = "1" ]; then
    PERF_LOG_ENDPOINT="${PERF_LOG_ENDPOINT:-auto}"
    if [ "$PERF_LOG_ENDPOINT" = "auto" ]; then
        LAN_IP="$(ipconfig getifaddr en0 2>/dev/null || ipconfig getifaddr en1 2>/dev/null || true)"
        if [ -n "$LAN_IP" ]; then
            PERF_LOG_ENDPOINT="http://${LAN_IP}:${PERF_LOG_PORT:-8787}/wtperf"
        else
            PERF_LOG_ENDPOINT=""
        fi
    fi
    if [ -n "$PERF_LOG_ENDPOINT" ] && [ "$PERF_LOG_ENDPOINT" != "0" ]; then
        /usr/libexec/PlistBuddy -c "Add :WTPerfLogEndpoint string $PERF_LOG_ENDPOINT" "$APP_DIR/Info.plist"
        /usr/libexec/PlistBuddy -c "Add :NSAppTransportSecurity dict" "$APP_DIR/Info.plist" 2>/dev/null || true
        /usr/libexec/PlistBuddy -c "Add :NSAppTransportSecurity:NSAllowsLocalNetworking bool true" "$APP_DIR/Info.plist" 2>/dev/null || true
        /usr/libexec/PlistBuddy -c "Add :NSAppTransportSecurity:NSAllowsArbitraryLoads bool true" "$APP_DIR/Info.plist" 2>/dev/null || true
        echo "📡 已注入性能日志直传: $PERF_LOG_ENDPOINT （Mac 上需运行 python3 scripts/perf_log_server.py）"
    else
        echo "📡 未注入性能日志直传（PERF_LOG_ENDPOINT=0 或未探测到局域网 IP）"
    fi
fi

# 6. 编译 Assets.xcassets 并将生成的 CFBundleIcons 合并进 Info.plist
PARTIAL_PLIST="$WORK_DIR/assetcatalog_generated_info.plist"
if [ -d "$SCRIPT_DIR/Resources/Assets.xcassets" ] && xcrun --find actool >/dev/null 2>&1; then
    echo "🎨 正在编译 Assets.xcassets 与 AppIcon..."
    if xcrun actool "$SCRIPT_DIR/Resources/Assets.xcassets" \
        --compile "$APP_DIR" \
        --platform iphoneos \
        --minimum-deployment-target 16.0 \
        --app-icon AppIcon \
        --output-partial-info-plist "$PARTIAL_PLIST" >/dev/null 2>&1; then
        if [ -f "$PARTIAL_PLIST" ]; then
            /usr/libexec/PlistBuddy -c "Merge $PARTIAL_PLIST" "$APP_DIR/Info.plist" 2>/dev/null || true
        fi
    fi
fi

# 兜底：若 actool 未生成图标声明，则手动生成 AppIcon60x60@2x/3x 并写入 CFBundleIcons
if ! /usr/libexec/PlistBuddy -c "Print :CFBundleIcons" "$APP_DIR/Info.plist" >/dev/null 2>&1; then
    if [ -f "$APPICON_DST" ]; then
        echo "🎨 使用 sips 生成桌面图标兜底..."
        sips -z 120 120 "$APPICON_DST" --out "$APP_DIR/AppIcon60x60@2x.png" >/dev/null 2>&1 || true
        sips -z 180 180 "$APPICON_DST" --out "$APP_DIR/AppIcon60x60@3x.png" >/dev/null 2>&1 || true
        /usr/libexec/PlistBuddy -c "Add :CFBundleIcons dict" "$APP_DIR/Info.plist" 2>/dev/null || true
        /usr/libexec/PlistBuddy -c "Add :CFBundleIcons:CFBundlePrimaryIcon dict" "$APP_DIR/Info.plist" 2>/dev/null || true
        /usr/libexec/PlistBuddy -c "Add :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconFiles array" "$APP_DIR/Info.plist" 2>/dev/null || true
        /usr/libexec/PlistBuddy -c "Add :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconFiles:0 string AppIcon60x60" "$APP_DIR/Info.plist" 2>/dev/null || true
        /usr/libexec/PlistBuddy -c "Add :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconName string AppIcon" "$APP_DIR/Info.plist" 2>/dev/null || true
    fi
fi

# 7. 打包国家边界矢量轮廓 CountryBorders.json（自包含在 Waytrace16/Resources）
BORDERS_SRC="$SCRIPT_DIR/Resources/CountryBorders.json"
if [ ! -f "$BORDERS_SRC" ]; then
    BORDERS_SRC="$REPO_ROOT/RecordPath/Resources/CountryBorders.json"
fi
if [ -f "$BORDERS_SRC" ]; then
    cp -X "$BORDERS_SRC" "$APP_DIR/CountryBorders.json" 2>/dev/null || cp "$BORDERS_SRC" "$APP_DIR/CountryBorders.json"
    echo "🗺️ 已打包 CountryBorders.json 国家轮廓数据"
fi

# 7.5 打包中国省市县 GeoJSON 与历史 visited_areas.json（自包含在 Waytrace16/Resources/ChinaGeoJSON）
CHINA_GEO_SRC="$SCRIPT_DIR/Resources/ChinaGeoJSON"
if [ -d "$CHINA_GEO_SRC" ]; then
    mkdir -p "$APP_DIR/ChinaGeoJSON"
    cp -X "$CHINA_GEO_SRC/"*.json "$APP_DIR/ChinaGeoJSON/" 2>/dev/null || cp "$CHINA_GEO_SRC/"*.json "$APP_DIR/ChinaGeoJSON/"
    echo "🇨🇳 已打包中国省市县 GeoJSON 轮廓与预置历史记录 visited_areas.json"
else
    CHINA_WEB_ASSETS="$REPO_ROOT/../MyTravelsChina/MyTravelsChina/WebAssets"
    if [ -d "$CHINA_WEB_ASSETS/data" ]; then
        mkdir -p "$APP_DIR/ChinaGeoJSON"
        cp -X "$CHINA_WEB_ASSETS/data/"*.json "$APP_DIR/ChinaGeoJSON/" 2>/dev/null || cp "$CHINA_WEB_ASSETS/data/"*.json "$APP_DIR/ChinaGeoJSON/"
        if [ -f "$CHINA_WEB_ASSETS/visited_areas.json" ]; then
            cp -X "$CHINA_WEB_ASSETS/visited_areas.json" "$APP_DIR/ChinaGeoJSON/visited_areas.json" 2>/dev/null || cp "$CHINA_WEB_ASSETS/visited_areas.json" "$APP_DIR/ChinaGeoJSON/visited_areas.json"
        fi
        echo "🇨🇳 已打包中国省市县 GeoJSON 轮廓与预置历史记录 visited_areas.json"
    fi
fi

# 7.6 打包此生必去 200 处实景照片（mustsee-*.heic）
MUSTSEE_SRC="$SCRIPT_DIR/Resources/MustSee"
if [ -d "$MUSTSEE_SRC" ]; then
    cp -X "$MUSTSEE_SRC/"*.heic "$APP_DIR/" 2>/dev/null || cp "$MUSTSEE_SRC/"*.heic "$APP_DIR/"
    echo "📸 已打包此生必去实景图（$(ls "$MUSTSEE_SRC"/*.heic 2>/dev/null | wc -l | tr -d ' ') 张）"
fi

find "$APP_DIR" -name ".DS_Store" -delete 2>/dev/null || true

# 8. Ad-Hoc 伪签名（TrollStore 兼容：先签 .appex 扩展再签主 App）
echo "🔏 正在进行 Ad-Hoc 伪签名..."
if [ -d "$APPEX_DIR" ]; then
    codesign --force --sign - "$APPEX_DIR"
fi
ENTITLEMENTS_PLIST="$SCRIPT_DIR/Sources/Waytrace16.entitlements"
if [ -f "$ENTITLEMENTS_PLIST" ]; then
    codesign --force --sign - --entitlements "$ENTITLEMENTS_PLIST" "$APP_DIR"
else
    codesign --force --deep --sign - "$APP_DIR"
fi

# 9. 打包为 IPA
echo "📦 正在打包 IPA..."
rm -f "$OUTPUT_IPA"
(cd "$WORK_DIR" && zip -qr "$OUTPUT_IPA" Payload)

echo "=========================================="
echo "🎉 本地编译成功！"
echo "📍 IPA 路径: $OUTPUT_IPA"
echo "📦 文件大小: $(du -h "$OUTPUT_IPA" | cut -f1)"
echo "💡 可直接传到 iPhone 用 TrollStore 安装。"
echo "=========================================="
