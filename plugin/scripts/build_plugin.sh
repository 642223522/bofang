#!/usr/bin/env bash
# 构建小视频扩展插件包 dist/XiaoShiPinPlugin.fhgplugin（zip：manifest.json + 动态库 + 资源）
# 前置：macOS + Xcode 27.2 + xcodegen。产物未签名，导入时宿主用同 Team 证书重签。
set -euo pipefail
cd "$(dirname "$0")/.."

xcodegen generate
set +e
xcodebuild build \
  -project XiaoShiPinPlugin.xcodeproj \
  -scheme XiaoShiPinPlugin \
  -sdk iphoneos -arch arm64 \
  -configuration Release \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO > build.log 2>&1
RC=$?
set -e
tail -50 build.log
if [ $RC -ne 0 ]; then
  grep -E "error:|BUILD FAILED|The following build commands failed" build.log | head -40 | while IFS= read -r line; do echo "::error::$line"; done
  exit $RC
fi

FW="build/DerivedData/Build/Products/Release-iphoneos/XiaoShiPinPlugin.framework"
test -d "$FW" || { echo "FAIL: framework not found: $FW"; exit 1; }

# 门禁：arm64 / 入口类符号 / 5 个 .js.txt 资源 / 包内 0 个 .js / 不含 GnoixPluginKit 本体
file "$FW/XiaoShiPinPlugin" | grep -q "arm64" || { echo "FAIL: not arm64"; exit 1; }
nm -gU "$FW/XiaoShiPinPlugin" | grep -q "XiaoShiPinPluginEntry" || { echo "FAIL: entry class symbol missing"; exit 1; }
for t in hls.min dash.min cheerio.min WidgetHTML WidgetCrypto; do
  find "$FW" -name "$t.js.txt" | grep -q . || { echo "FAIL: missing resource $t.js.txt"; exit 1; }
done
test -z "$(find "$FW" -name '*.js' -print -quit)" || { echo "FAIL: .js file in package"; exit 1; }
test ! -e "$FW/Frameworks/GnoixPluginKit.framework" || { echo "FAIL: GnoixPluginKit embedded"; exit 1; }
otool -L "$FW/XiaoShiPinPlugin" | grep -q "GnoixPluginKit" || { echo "FAIL: not linked to GnoixPluginKit"; exit 1; }

rm -rf dist/XiaoShiPinPlugin.fhgplugin dist/XiaoShiPinPlugin.fhgplugin.zip
mkdir -p dist/XiaoShiPinPlugin.fhgplugin
cp manifest.json dist/XiaoShiPinPlugin.fhgplugin/
# manifest.binaryPath = XiaoShiPinPlugin.framework/XiaoShiPinPlugin（宿主 locateBinary
# 支持子路径）；整 framework 入包，.js.txt 资源在 framework 内，Bundle(for:) 可达。
# 不另放裸库副本，避免宿主私有依赖预载时同名双载。
cp -R "$FW" dist/XiaoShiPinPlugin.fhgplugin/XiaoShiPinPlugin.framework
(cd dist && zip -r XiaoShiPinPlugin.fhgplugin.zip XiaoShiPinPlugin.fhgplugin >/dev/null)
echo "OK: dist/XiaoShiPinPlugin.fhgplugin (+ .zip)"
ls -la dist/XiaoShiPinPlugin.fhgplugin
