# Unity Ads show regression harness

On macOS with Xcode and an already booted iOS Simulator (no ad SDK required):

```sh
SDK=$(xcrun --sdk iphonesimulator --show-sdk-path)
ARCH=$(uname -m)
xcrun --sdk iphonesimulator clang -arch "$ARCH" \
  -isysroot "$SDK" -mios-simulator-version-min=15.0 -fobjc-arc \
  -ISources Tests/UnityAdsShowTests.m Sources/ABThirdPartyAdHooks.m \
  Sources/ABSwizzle.m Sources/ABDebugLog.m \
  -framework Foundation -framework UIKit -framework AVFoundation \
  -framework CoreGraphics -framework CoreMedia \
  -o /tmp/LCABUnityAdsShowTests
xcrun simctl spawn booted /tmp/LCABUnityAdsShowTests
```

Checks missing SDK / late class registration, repeated installation, interception
of the three-object-argument class method, asynchronous ordered callbacks on the
main queue, placement preservation, completed state `2`, and nil/non-conforming
delegates. This is a mock-runtime test, not proof of behavior in a real mediation SDK.

Device acceptance check (2048 v4.0.8 under LiveContainer):

1. Inject the rebuilt dylib and restart the app.
2. Check installation results for the relevant SDK show and banner hooks.
   An INSTALL OK alone does not prove interception.
3. Play until game over; verify a matching show `[BLOCKED]` entry and completion
   callbacks on the path actually used. Alternative hooks need not all fire.
4. Confirm no playable appears, the restart screen is reached, and the bottom
   banner is hidden. Repeat game overs and test refresh/rotation for wider coverage.
5. Check voluntary rewarded ads separately; game-over success does not verify them.
6. If a playable still appears, collect the new log; do not hide generic WKWebViews
   or block networking as a fallback.

The Linux development environment cannot compile or execute this Apple SDK harness.

## ironSource / LevelPlay follow-up

The same harness now registers mock `ISUnityAdsAdapter` and `LPMBannerAdView`
classes after an initial install pass. It checks adapter interception, one async
open/show/close sequence, nil/non-conforming delegates, banner re-hide after SDK
hidden/alpha writes and layout, retained superview, and unaffected sibling/parent
views (including inherited UIView method isolation).

Device acceptance additionally requires:

- `[INSTALL] ISUnityAdsAdapter.showInterstitialWithViewController:adapterConfig:delegate: -> OK`
  and the matching `[BLOCKED]` when game over occurs.
- `[CALLBACK]` entries for adapter open/show/close; playable does not appear and
  the next game starts normally, repeatedly.
- `LPMBannerAdView` banner hooks install OK; bottom banner stays hidden across
  refreshes/rotation, without losing game controls. A reserved blank slot may remain.
- Other mediated/rewarded flows still work. If the adapter hook does not fire,
  collect a fresh log rather than assuming this path is confirmed.

## Swift Unity Ads runtime-name regression

The harness also registers `_TtC8UnityAds18UADSInterstitialAd` after the first
install passes, tests interception after retries, ordered asynchronous native
callbacks carrying the actual ad object, nil/non-conforming delegates, and checks
that `_TtC8UnityAds14UADSRewardedAd` remains unchanged.

When specifically testing the Swift-class entry, expect:

- `[INSTALL] _TtC8UnityAds18UADSInterstitialAd.show:delegate: -> OK`
- `[BLOCKED] _TtC8UnityAds18UADSInterstitialAd show:delegate:` at game over
- The supplied delegate responds to `showDidStart:` / `showDidComplete:with:`;
  the game returns to normal play with no playable. Test multiple game overs.

The old unmangled-class NG is not the new hook's result. If this BLOCKED entry
does not appear, this specific path remains unconfirmed. Another show hook may
block the ad first, as in the successful final device run below.


## Completed device acceptance: 2048 v4.0.8

The user confirmed no game-over ad, direct progression to the restart screen, and
no persistent bottom banner. The supplied `lcadblocker-4.log` records:

- `ISUnityAdsAdapter showInterstitialWithViewController:adapterConfig:delegate:`
  blocked at 10:09:47.011.
- Open/show/close callbacks to `ISInterstitialAdapterBridge` at 10:09:47.030.
- `LPMBannerAdView` remaining hidden=1, alpha=0 after re-show requests.
- Swift interstitial installation OK, without that hook firing in this run.

This is a completed user/device check for the reported flows, not an executed
Simulator harness test. Repeated game overs, refresh/rotation coverage, other
mediation/rewarded flows and native Swift callbacks are not established by this log.
The earlier sections describe mock coverage and checks for individual paths; they
are not requirements for every hook to fire in one device run.

## AdMob rewarded lifecycle regression

Build `Tests/GADRewardedTests.m` instead of `Tests/UnityAdsShowTests.m` in the
Simulator command above (use a separate output name). It mocks `GADRewardedAd`
and verifies blocked presentation, idempotent installation, asynchronous main-queue
will-present → reward → will-dismiss → did-dismiss order, ad identity, one reward
per invocation, nil handler/delegate and missing optional methods. Click and
impression callbacks must not be synthesized.

On device, first confirm the failing reward action works with all Tweaks disabled.
Then reproduce with LCAB enabled. Look for the AdMob BLOCKED entry, the actual
`fullScreenContentDelegate` class, reward-handler and dismissal notifications.
Verify both reward delivery and return to normal UI, including a second reward
request. If the failure persists, collect the log immediately after the same action;
mock lifecycle success is not proof that every mediation adapter accepts it.

## AdMob banner hierarchy regression

Build `Tests/GADBannerTests.m` in place of `Tests/UnityAdsShowTests.m` in the
Simulator command above, using a separate executable output name. No ad SDK is
linked. The harness exercises window attachment with parent-owned constraints,
original didMoveToWindow delivery, hidden/alpha writes and layout, normal removal
and reattachment. It asserts LCAB never calls removeFromSuperview, banner content
stays hidden and unrelated parent/sibling views remain unchanged.

For a launch crash, compare with all Tweaks disabled, collect the LCAB log and the
matching iOS `.ips` crash report (exception, triggered thread and backtrace).
A last banner BLOCKED entry localizes activity but does not establish a crash
cause. After rebuilding, check cold launch, rotation/layout, banner refresh and
normal game controls. The banner slot may remain reserved. If the crash persists,
use the crash report rather than broadening UI hooks based only on the last log.

## AdMob app-open regression

Build `Tests/GADAppOpenTests.m` in place of the Unity harness in the Simulator
command above, with a separate output name. Covers absent SDK, delayed class
registration, repeated installation, inherited-method isolation, suppressed show,
asynchronous ordered main-queue lifecycle with actual ad identity, a second ad,
nil/non-conforming delegates and no click/impression notifications.

Device check: after confirming launch no longer crashes, expect
`[INSTALL] GADAppOpenAd.presentFromRootViewController: -> OK` and the corresponding
`[BLOCKED]` during the launch ad attempt. Confirm dismissal callbacks and normal
startup without an overlay, then relaunch/foreground again. If the hook does not
fire, the app-open hypothesis is unconfirmed: collect the new log and inspect
other SDK entry points rather than hiding generic webviews. Keep banner hierarchy
preservation enabled. This new harness has not been run in the Linux environment.

## MAX non-Unity rewarded delegate regression

Build `Tests/MAXRewardedDelegateTests.m` with `Sources/ABSwizzle.m` and
`Sources/ABDebugLog.m` using the same Simulator flags/frameworks above. **Do not
also compile ABThirdPartyAdHooks.m**: this harness includes its implementation to
check pending-state gating. Tests repeated preparation, original callback delivery,
non-reward formats, an unarmed same-class instance, duplicate callbacks, subclass
super calls, nil and missing optional callbacks. It does not run the UI timers.

On device, expect the actual rewarded delegate's didDisplayAd installation and
`[AUTOCLOSE] rewarded delegate … didDisplayAd: -> scheduling auto-dismiss` after
show passthrough. Verify short presentation/automatic closing, item reward and
normal controls, then a second reward. Check interstitial/app-open flows separately.
An unknown presented-controller diagnostic means auto-close was conservatively
skipped; attach the new log rather than dismissing arbitrary UI.

## Mintegral rewarded / Unity MAX-bridge regression

Build `Tests/MintegralRewardedTests.m` in place of `Tests/UnityAdsShowTests.m`
in the Simulator command above, using a separate executable output name. It
mocks the UnityAds class entry, an `AL`-prefixed MAX bridge delegate,
`MTGRewardAdManager` / `MTGBidRewardAdManager`, the MAX Mintegral adapter
delegate and a game-side Mintegral delegate. It verifies: Unity MAX bridge
show passes through with no fake callbacks and the adapter delegate's finish
state is forced to completed `2`; Unity direct show is blocked with ordered
start/complete callbacks; Mintegral direct show is blocked with ordered
showSuccess/playCompleted/dismissed(converted)/didClosed callbacks; MAX bridge
show passes through; the adapter delegate's `converted` flag is forced to YES;
nil delegates do not present or crash.

On device, expect `MTGVideoBaseViewController` to be auto-closed instead of
skipped as unrecognized, `[AUTOCLOSE] ... onVideoAdDismissed converted=NO ->
forcing YES` for Mintegral-served rewarded ads, and Unity-served rewarded ads
to present briefly, auto-close, and log `unityAdsShowComplete finishState=...
-> forcing Completed`. Verify reward delivery and return to normal UI for both
networks, including a second reward request.

## Banner slot collapse

`BannerSlotTests.m` is a small UIKit app (safe areas and scenes are needed, so it is not a
`simctl spawn` binary). With a booted simulator:

```sh
APP=$(Tests/build_test_app.sh /tmp BannerSlotTests lcab.tests.bannerslot Tests/BannerSlotTests.m \
  Sources/ABThirdPartyAdHooks.m Sources/ABSwizzle.m Sources/ABDebugLog.m)
xcrun simctl install booted "$APP"
xcrun simctl launch --console-pty booted lcab.tests.bannerslot
```

It prints `RESULT PASSED` when every check passes. Covered: slots reserved through
`additionalSafeAreaInsets` (sibling background and stack view variants), fixed-height wrappers,
re-reservation after an ad refresh, reappearance after a full-screen modal, an AdGeneration ad that arrives late, an app that keeps writing the inset back, bars that also
contain controls, full-size single-child ancestors, medium rectangles, reusable cells and AdMob
hierarchy retention. Pass `--no-hooks` for the control run: the first line must then report a
non-zero `reservation gap`, and the collapse checks are expected to fail. `--hold` keeps the first
screen for a screenshot.

This is a mock-view test, not proof of behavior in a real app. On a device, check the `[SLOT]`
lines in the log and that toolbars, tab bars and lists are unaffected after ad refresh and rotation.

## pixiv plugin

```sh
Tests/run_pixiv_plugin_tests.sh /tmp/lcab-pixiv <booted-simulator-udid> [second-booted-udid]
```

Builds the core and the plugin as separate dylibs and loads them with `dlopen`, as LiveContainer
does. Four runs must each print `RESULT PASSED`: core first, plugin first, plugin without the core,
and an unrelated app. The first two expect the slot to collapse even though no ad ever arrives; the
other two are the control and expect it to stay. Each run also covers the ad row in a work page: only
that row collapses, it stays collapsed when rows move or the table reloads, a same-height row that
replaces it is shown. The ad rows that repeat in lists are checked in the work page and in another
list: they collapse while other rows keep their height, also after loading more rows and after the ad
height changes. For the one-cell ads in grids, the ad count drops to zero, every work stays in order,
notifications still arrive, and unexpected values or other classes are left alone. A second simulator splits the runs and halves the time. The screens are look-alikes, so also check the
`[PLUGIN]` lines and the real app on a device after an app update.
