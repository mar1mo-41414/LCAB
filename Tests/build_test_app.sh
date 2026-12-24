#!/bin/sh
# Usage: Tests/build_test_app.sh <output-dir> <name> <bundle-id> <source>...   (run from the repository root)
set -eu
OUT=$1 NAME=$2 ID=$3
shift 3
APP="$OUT/$NAME.app"
mkdir -p "$APP"
cat > "$APP/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$ID</string>
<key>CFBundleExecutable</key><string>$NAME</string>
<key>CFBundleName</key><string>$NAME</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>MinimumOSVersion</key><string>15.0</string>
<key>UIDeviceFamily</key><array><integer>1</integer><integer>2</integer></array>
<key>UILaunchScreen</key><dict/>
<key>UIApplicationSceneManifest</key><dict>
<key>UIApplicationSupportsMultipleScenes</key><false/>
<key>UISceneConfigurations</key><dict><key>UIWindowSceneSessionRoleApplication</key><array><dict>
<key>UISceneConfigurationName</key><string>Default</string>
<key>UISceneDelegateClassName</key><string>SceneDelegate</string>
</dict></array></dict></dict>
</dict></plist>
PLIST
xcrun --sdk iphonesimulator clang -arch "$(uname -m)" \
  -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" -mios-simulator-version-min=15.0 -fobjc-arc \
  -ISources "$@" \
  -framework Foundation -framework UIKit -framework AVFoundation -framework CoreGraphics -framework CoreMedia \
  -o "$APP/$NAME"
codesign -s - --force "$APP" >/dev/null 2>&1
echo "$APP"
