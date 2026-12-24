#!/bin/sh
# Usage: Tests/run_pixiv_plugin_tests.sh <output-dir> <booted-simulator-udid> [second-booted-udid]
# Run from the repository root. With a second simulator, the runs are split between the two.
set -eu
OUT=$1 FIRST=$2 SECOND=${3:-$2}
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
  for DEVICE in $(printf '%s\n' "$FIRST" "$SECOND" | sort -u); do
    xcrun simctl install "$DEVICE" "$OUT/$NAME.app"
  done
done
run() { # device, label, app, load order, expectation
  echo "== $2"
  SIMCTL_CHILD_LCAB_TEST_LOAD=$4 SIMCTL_CHILD_LCAB_TEST_EXPECT=$5 \
    xcrun simctl launch --console-pty --terminate-running-process "$1" "lcab.tests.pixiv.$3" | grep -E "^(PASS|FAIL|RESULT)|xception" | tr -d '\r'
}
first() {
  run "$FIRST" "core, then plugin" target core.dylib:plugin.dylib collapsed
  run "$FIRST" "plugin without core" target plugin.dylib untouched
}
second() {
  run "$SECOND" "plugin, then core" target plugin.dylib:core.dylib collapsed
  run "$SECOND" "another app" other core.dylib:plugin.dylib untouched
}
if [ "$FIRST" = "$SECOND" ]; then
  first
  second
else
  first >"$OUT/first.txt" 2>&1 & second >"$OUT/second.txt" 2>&1 &
  wait
  cat "$OUT/first.txt" "$OUT/second.txt"
fi
