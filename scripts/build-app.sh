#!/usr/bin/env bash
# 编出 Universal（arm64 + x86_64）release 二进制，组装 dist/Safarier.app 并做本机 ad-hoc 签名。
# Apple 芯片和 Intel 的 Mac 都能用。只在 Mac mini 上跑（需要 Xcode 工具链：多架构 swift build 和 lipo）。
# 环境变量：SAFARIER_VERSION 覆盖版本号（默认 1.5.28），SAFARIER_BUILD 覆盖构建号（默认 git 提交数），
#           SINGBOX_DIR 覆盖自带 sing-box 的目录（默认 .build/sing-box，由 scripts/build-singbox.sh 在编译机上编出来）。
# scripts/build-app.sh --info-plist PATH：只生成 Info.plist 到 PATH（测试用），不编译、不组装。
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"
VERSION="${SAFARIER_VERSION:-1.5.28}"
BUILD="${SAFARIER_BUILD:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
TARGET_ARCH="${SAFARIER_ARCH:-universal}"
BUNDLE_ID="sh.safarier.app"
APP="${SAFARIER_APP_OUT:-$ROOT/dist/Safarier.app}"
SINGBOX_DIR="${SINGBOX_DIR:-$ROOT/.build/sing-box}"
MIERU_DIR="${MIERU_DIR:-$ROOT/.build/mieru}"

# App 声明支持的语言：覆盖 /Applications/Safari.app/Contents/Resources 下的 .lproj，另加 zh-Hans、zh-Hant。
# 只写开发区域时 CFBundle 把本 App 的本地化锁成 zh-Hans，WebKit / WebCore 跟着主 Bundle 走：不管环境语言是什么，
# 网页读到的 navigator.mimeTypes 描述、表单校验提示（validationMessage）都是简体中文，和真 Safari 对不上（检测脚本会读）。
LOCALIZATIONS=(
  ar ca cs da de el en en_AU en_CA en_GB en_IN en_PH es es_419 es_US fi fr fr_CA he hi hr hu id it ja ko ms nl no pl pt pt_PT ro ru sk sl sv th tr uk vi
  zh-Hans zh-Hant zh_CN zh_HK zh_TW
)

# 界面文案是简体中文，开发区域仍是 zh-Hans；CFBundleAllowMixedLocalizations 让系统框架（WebKit、AppKit）
# 按进程语言（Runner 的 -AppleLanguages 就是环境语言）本地化，不再跟着主 Bundle 固定成简体中文。
# macOS refuses plain http in an app without NSAllowsArbitraryLoads. A browser has to open such pages, and users also give
# it http addresses for userscript requests and subscriptions. The updater insists on https by itself (UpdateChecker).
# There is no description for speech recognition or location on purpose: WebKit then refuses both to pages, and either
# would tell a site or Apple more than the environment should.
write_info_plist() {
  local path="$1"
  mkdir -p "$(dirname "$path")"
  cat > "$path" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleAllowMixedLocalizations</key>
	<true/>
	<key>CFBundleDevelopmentRegion</key>
	<string>zh-Hans</string>
	<key>CFBundleDisplayName</key>
	<string>Safarier</string>
	<key>CFBundleExecutable</key>
	<string>Safarier</string>
	<key>CFBundleIconFile</key>
	<string>AppIcon</string>
	<key>CFBundleIdentifier</key>
	<string>${BUNDLE_ID}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleLocalizations</key>
	<array>
$(printf '\t\t<string>%s</string>\n' "${LOCALIZATIONS[@]}")
	</array>
	<key>CFBundleName</key>
	<string>Safarier</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>${VERSION}</string>
	<key>CFBundleVersion</key>
	<string>${BUILD}</string>
	<key>LSApplicationCategoryType</key>
	<string>public.app-category.productivity</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>NSAppTransportSecurity</key>
	<dict>
		<key>NSAllowsArbitraryLoads</key>
		<true/>
	</dict>
	<key>NSCameraUsageDescription</key>
	<string>网页请求使用摄像头时（例如视频会议），Safarier 会先询问你。</string>
	<key>NSMicrophoneUsageDescription</key>
	<string>网页请求使用麦克风时（例如视频会议），Safarier 会先询问你。</string>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>NSHumanReadableCopyright</key>
	<string>Safarier</string>
	<key>NSPrincipalClass</key>
	<string>NSApplication</string>
	<key>NSSupportsAutomaticTermination</key>
	<false/>
	<key>NSSupportsSuddenTermination</key>
	<false/>
</dict>
</plist>
PLIST
  plutil -lint "$path" >/dev/null
}

if [ "${1:-}" = "--info-plist" ]; then
  [ -n "${2:-}" ] || { echo "用法：scripts/build-app.sh --info-plist PATH" >&2; exit 2; }
  write_info_plist "$2"
  exit 0
fi

ARCHS_EXPECTED="arm64 x86_64"
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"

# lipo -archs 的输出同时有 arm64 和 x86_64。
is_universal() {
  local archs
  archs=" $(lipo -archs "$1" 2>/dev/null || true) "
  [[ "$archs" == *" arm64 "* && "$archs" == *" x86_64 "* ]]
}

# 校验 Mach-O LC_BUILD_VERSION 元数据，防范 Xcode 26 交叉编译时 minos/sdk 偏移或丢失切片。
verify_vtool() {
  local bin="$1"
  local expected_slices="$2"
  local out
  out="$(xcrun vtool -show-build "$bin")"
  if ! awk -v expected_slices="$expected_slices" -v expected_sdk="$SDK_VERSION" '
    function normalized(v) { sub(/(\.0)+$/, "", v); return v }
    $1 == "minos" {
      minos_count++
      if (normalized($2) != "14") bad_minos = bad_minos " " $2
    }
    $1 == "sdk" {
      sdk_count++
      if (normalized($2) != normalized(expected_sdk)) bad_sdk = bad_sdk " " $2
    }
    END {
      if (minos_count != expected_slices || sdk_count != expected_slices || bad_minos != "" || bad_sdk != "") {
        exit 1
      }
    }
  ' <<< "$out"; then
    echo "vtool 校验失败：$bin（期望 slices=${expected_slices}, minos=14, sdk=${SDK_VERSION}）" >&2
    echo "$out" >&2
    exit 1
  fi
}

# 编译机交回的是两个单架构切片（Linux 上没有 lipo），在这里合并成 Universal。
if ! { [ -f "$SINGBOX_DIR/sing-box" ] && is_universal "$SINGBOX_DIR/sing-box"; } \
   && [ -f "$SINGBOX_DIR/sing-box-arm64" ] && [ -f "$SINGBOX_DIR/sing-box-amd64" ]; then
  echo "==> 合并 sing-box 切片：lipo -create"
  lipo -create -output "$SINGBOX_DIR/sing-box" "$SINGBOX_DIR/sing-box-arm64" "$SINGBOX_DIR/sing-box-amd64"
  chmod 755 "$SINGBOX_DIR/sing-box"
fi
for file in sing-box LICENSE COPYING SOURCE; do
  if [ ! -f "$SINGBOX_DIR/$file" ]; then
    echo "缺少 $SINGBOX_DIR/$file。先在编译机上编自带的 sing-box：" >&2
    echo "  remote-build --fetch out/sing-box:.build -- scripts/build-singbox.sh" >&2
    exit 1
  fi
done
is_universal "$SINGBOX_DIR/sing-box" \
  || { echo "$SINGBOX_DIR/sing-box 不是 Universal（需要 $ARCHS_EXPECTED，实际：$(lipo -archs "$SINGBOX_DIR/sing-box" 2>/dev/null || echo 不是 Mach-O)）" >&2; exit 1; }
# Hysteria2 requires QUIC; refuse stale helpers that would import successfully but fail at launch.
if ! "$SINGBOX_DIR/sing-box" version | grep -q 'with_quic'; then
  echo "缺少 with_quic：请重新运行 scripts/build-singbox.sh 构建支持 Hysteria2 的引擎" >&2
  exit 1
fi
# VLESS Reality 和 fp 指纹要 uTLS；不带 with_utls 编的 sing-box 遇到这类节点会启动失败。
if ! "$SINGBOX_DIR/sing-box" version | grep -q 'with_utls'; then
  echo "警告：$SINGBOX_DIR/sing-box 没有编进 with_utls，VLESS Reality 节点会连不上" >&2
fi

if [ -f "$MIERU_DIR/mieru-arm64" ] && [ -f "$MIERU_DIR/mieru-amd64" ]; then
  lipo -create -output "$MIERU_DIR/mieru" "$MIERU_DIR/mieru-arm64" "$MIERU_DIR/mieru-amd64"
fi
for file in mieru LICENSE SOURCE; do
  [ -f "$MIERU_DIR/$file" ] || { echo "缺少 $MIERU_DIR/$file，请先运行 scripts/build-mieru.sh" >&2; exit 1; }
done
is_universal "$MIERU_DIR/mieru" || { echo "Mieru 需要 arm64 + x86_64 两个架构" >&2; exit 1; }

# 与 dev.sh 同一处方：本地 SwiftPM 可能把部署目标误记成 SDK 版本（本机实测 sdk 落成 14.0，
# verify_vtool 期望 SDK 版本），显式钉住 minos=14 与 sdk=SDK_VERSION，CI 工具链下取值不变。
BUILD_ARGS=(-c release --arch arm64 --arch x86_64 --sdk "$SDK_PATH"
  -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker "$SDK_VERSION")
echo "==> swift build ${BUILD_ARGS[*]} --product Safarier (SDK ${SDK_VERSION})"
swift build "${BUILD_ARGS[@]}" --product Safarier
BIN="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)/Safarier"
is_universal "$BIN" || { echo "$BIN 不是 Universal：$(lipo -archs "$BIN")" >&2; exit 1; }
verify_vtool "$BIN" 2

echo "==> 组装 $APP ($TARGET_ARCH)"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
mkdir -p "$APP/Contents/Helpers" "$APP/Contents/Resources/ThirdParty/sing-box"
mkdir -p "$APP/Contents/Resources/ThirdParty/mieru"
case "$TARGET_ARCH" in
  universal)
    cp "$BIN" "$APP/Contents/MacOS/Safarier"
    cp "$SINGBOX_DIR/sing-box" "$APP/Contents/Helpers/sing-box"
    cp "$MIERU_DIR/mieru" "$APP/Contents/Helpers/mieru"
    ;;
  arm64|x86_64)
    lipo "$BIN" -thin "$TARGET_ARCH" -output "$APP/Contents/MacOS/Safarier"
    lipo "$SINGBOX_DIR/sing-box" -thin "$TARGET_ARCH" -output "$APP/Contents/Helpers/sing-box"
    lipo "$MIERU_DIR/mieru" -thin "$TARGET_ARCH" -output "$APP/Contents/Helpers/mieru"
    ;;
  *)
    echo "未知 SAFARIER_ARCH=$TARGET_ARCH（支持 universal、arm64、x86_64）" >&2
    exit 1
    ;;
esac
chmod 755 "$APP/Contents/MacOS/Safarier" "$APP/Contents/Helpers/sing-box" "$APP/Contents/Helpers/mieru"
printf 'APPL????' > "$APP/Contents/PkgInfo"
cp "$SINGBOX_DIR/LICENSE" "$SINGBOX_DIR/COPYING" "$SINGBOX_DIR/SOURCE" "$APP/Contents/Resources/ThirdParty/sing-box/"
cp "$MIERU_DIR/LICENSE" "$MIERU_DIR/SOURCE" "$APP/Contents/Resources/ThirdParty/mieru/"
mkdir -p "$APP/Contents/Resources/ThirdParty/Yams"
cp "$ROOT/.build/checkouts/Yams/LICENSE" "$APP/Contents/Resources/ThirdParty/Yams/"

# 界面翻译：主 Bundle 的 Resources 下按语言放 .lproj，没写的语言回落到开发区域 zh-Hans。
for lproj in "$ROOT"/Resources/*.lproj; do
  [ -d "$lproj" ] || continue
  cp -R "$lproj" "$APP/Contents/Resources/"
done
# 开发区域是简体中文：从英文表的键生成中文表（键就是中文原文），不往仓库里放副本。
mkdir -p "$APP/Contents/Resources/zh-Hans.lproj"
swift "$ROOT/scripts/make-zh-strings.swift" "$ROOT/Resources/en.lproj/Localizable.strings" "$APP/Contents/Resources/zh-Hans.lproj/Localizable.strings"

echo "==> 生成图标"
ICON_WORK="$(mktemp -d)"
trap 'rm -rf "$ICON_WORK"' EXIT
swift "$ROOT/scripts/make-icon.swift" "$ICON_WORK/icon.png"
ICONSET="$ICON_WORK/AppIcon.iconset"
mkdir -p "$ICONSET"
for spec in 16:16x16 32:16x16@2x 32:32x32 64:32x32@2x 128:128x128 256:128x128@2x 256:256x256 512:256x256@2x 512:512x512 1024:512x512@2x; do
  sips -z "${spec%%:*}" "${spec%%:*}" "$ICON_WORK/icon.png" --out "$ICONSET/icon_${spec#*:}.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

write_info_plist "$APP/Contents/Info.plist"

# Older updaters remove quarantine recursively before installing the bundle.
chmod -R u+w "$APP"

echo "==> ad-hoc 签名"
# 由内向外签：先签里面的 sing-box，再签整个 App（App 的签名把它封进去）。不用 --deep，否则会把 sing-box 重签掉。
codesign -s - --force --identifier sh.safarier.sing-box "$APP/Contents/Helpers/sing-box"
codesign -s - --force --identifier sh.safarier.mieru "$APP/Contents/Helpers/mieru"
codesign -s - --force "$APP"
codesign --verify --deep --strict "$APP"
for binary in "$APP/Contents/MacOS/Safarier" "$APP/Contents/Helpers/sing-box" "$APP/Contents/Helpers/mieru"; do
  if [ "$TARGET_ARCH" = "universal" ]; then
    is_universal "$binary" || { echo "$binary 不是 Universal：$(lipo -archs "$binary")" >&2; exit 1; }
  else
    [ "$(lipo -archs "$binary")" = "$TARGET_ARCH" ] || { echo "$binary 架构不是 $TARGET_ARCH：$(lipo -archs "$binary")" >&2; exit 1; }
  fi
  echo "    ${binary#"$APP/"}：$(lipo -archs "$binary")"
done
if [ "$TARGET_ARCH" = "universal" ]; then
  verify_vtool "$APP/Contents/MacOS/Safarier" 2
else
  verify_vtool "$APP/Contents/MacOS/Safarier" 1
fi

EXPECTED_SLICES=2
[ "$TARGET_ARCH" != "universal" ] && EXPECTED_SLICES=1
verify_vtool "$APP/Contents/MacOS/Safarier" "$EXPECTED_SLICES"

echo "==> 完成：${APP}（${VERSION} build ${BUILD}，arch：${TARGET_ARCH}）"
codesign -dv "$APP" 2>&1 | grep -E '^(Identifier|Format|Signature)=' || true
