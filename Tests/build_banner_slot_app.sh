#!/bin/sh
# Usage: Tests/build_banner_slot_app.sh <output-dir>   (run from the repository root)
set -eu
APP="$1/BannerSlotTests.app"
mkdir -p "$APP"
cat > "$APP/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>lcab.tests.bannerslot</string>
<key>CFBundleExecutable</key><string>BannerSlotTests</string>
<key>CFBundleName</key><string>BannerSlotTests</string>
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
  -ISources Tests/BannerSlotTests.m Sources/ABThirdPartyAdHooks.m Sources/ABSwizzle.m Sources/ABDebugLog.m \
  -framework Foundation -framework UIKit -framework AVFoundation -framework CoreGraphics -framework CoreMedia \
  -o "$APP/BannerSlotTests"
codesign -s - --force "$APP" >/dev/null 2>&1
echo "$APP"
