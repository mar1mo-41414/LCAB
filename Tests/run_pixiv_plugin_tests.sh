#!/bin/sh
# Usage: Tests/run_pixiv_plugin_tests.sh <output-dir> <booted-simulator-udid>   (run from the repository root)
set -eu
OUT=$1 DEVICE=$2
dylib() {
  xcrun --sdk iphonesimulator clang -arch "$(uname -m)" -dynamiclib \
    -isysroot "$(xcrun --sdk iphonesimulator --show-sdk-path)" -mios-simulator-version-min=15.0 -fobjc-arc \
    -ISources -DAB_TWEAK_VERSION=\"test\" -Werror=nullability-completeness -o "$@" \
    -framework Foundation -framework UIKit -framework StoreKit -framework AVFoundation -framework CoreGraphics -framework CoreMedia
}
mkdir -p "$OUT"
dylib "$OUT/core.dylib" Sources/*.m & dylib "$OUT/plugin.dylib" Plugins/pixiv/*.m &
# target: runs under another bundle ID but keeps the original one, like LiveContainer's own-ID mode.
for NAME in target other; do
  Tests/build_test_app.sh "$OUT" "$NAME" "lcab.tests.pixiv.$NAME" Tests/PixivPluginTests.m >/dev/null &
done
wait
plutil -create xml1 "$OUT/target.app/LCAppInfo.plist"
plutil -insert doUseLCBundleId -bool true "$OUT/target.app/LCAppInfo.plist"
plutil -insert LCOrignalBundleIdentifier -string net.pxv.iphone "$OUT/target.app/LCAppInfo.plist"
for NAME in target other; do
  cp "$OUT/core.dylib" "$OUT/plugin.dylib" "$OUT/$NAME.app/"
  codesign -s - --force "$OUT/$NAME.app/core.dylib" "$OUT/$NAME.app/plugin.dylib" "$OUT/$NAME.app" 2>/dev/null
  xcrun simctl install "$DEVICE" "$OUT/$NAME.app"
done
run() { # label, app, load order, expectation
  echo "== $1"
  SIMCTL_CHILD_LCAB_TEST_LOAD=$3 SIMCTL_CHILD_LCAB_TEST_EXPECT=$4 \
    xcrun simctl launch --console-pty --terminate-running-process "$DEVICE" "lcab.tests.pixiv.$2" | grep -E "^(PASS|FAIL|RESULT)|xception" | tr -d '\r'
}
run "core, then plugin" target core.dylib:plugin.dylib collapsed
run "plugin, then core" target plugin.dylib:core.dylib collapsed
run "plugin without core" target plugin.dylib untouched
run "another app" other core.dylib:plugin.dylib untouched
