# LCAdBlocker Technical Details

[日本語版 →](TECHNICAL.md)

This document explains the implementation for developers. For installation and usage, see
[README.md](../README-EN.md).

## Source layout

| File | Role |
|---|---|
| `Sources/ABSwizzle.{h,m}` | shared helper that swaps an IMP only after confirming the class/selector exist at runtime |
| `Sources/ABStoreKitHooks.{h,m}` | hooks for Apple's native StoreKit mechanisms |
| `Sources/ABThirdPartyAdHooks.{h,m}` | hooks for third-party ad SDKs |
| `Sources/ABDebugLog.{h,m}` | lightweight diagnostic logger (`Documents/lcadblocker.log`) |
| `Sources/ABConstructor.m` | entry point (`__attribute__((constructor))`) |

## Why not CydiaSubstrate

LiveContainer's in-process injection environment can't assume CydiaSubstrate is available, so
this uses plain Objective-C runtime method swizzling instead of Logos (`%hook`). Same approach as
the sister project [LCME (iOS_LC_MemEditor)](https://github.com/mar1mo-41414/LCME).

## Hook installation timing

Hooks are installed automatically on dylib load via `__attribute__((constructor))`, and the same
install pass runs a second time after `UIApplicationDidFinishLaunchingNotification` (an extra
dylib like UnityFramework may not have loaded/registered its classes yet at constructor time). On
top of that, `_dyld_register_func_for_add_image` re-runs the install pass for every shared
library/framework loaded afterward.

On mediation platforms like Appodeal, individual ad network SDKs (e.g. `AppLovinSDK.framework`)
may not actually get loaded at app launch at all — only once the mediation layer initializes them,
which can happen well after `didFinishLaunching` (e.g. after Unity's own C# code starts running) —
so the two earlier capture points alone miss them.

That said, an app launch can load hundreds of shared libraries (including system ones), and a
naive "re-try every hook from scratch every time" implementation actually caused the app to hang
and never finish launching, buried under a pile of queued reinstall tasks. Two mitigations fix
this:

1. `ABSwizzle` keeps a success cache — a hook that already succeeded is never retried, so repeated
   `NSClassFromString` lookups and class-list rescans are skipped
2. The dyld callback itself is coalesced — while a reinstall task is already queued on the main
   queue, new image-load events don't queue another one

Together, the work done per image load gets lighter over time.

## Preferring `class_addMethod` over a direct swap

Using `class_getInstanceMethod`+`method_setImplementation` directly is dangerous when the target
class doesn't implement the selector itself (i.e. it's only inherited) — the swap lands on the
shared base class (e.g. `UIView`, inherited by countless classes) instead, which actually happened
once and broke UI rendering across the whole app.

To avoid this, the helper first tries `class_addMethod` to add a class-specific implementation;
only when that fails (the class already overrides the selector itself) does it fall back to
`method_setImplementation`.

## Hiding banner ads

Banner ad views have no explicit "show" trigger — they become visible automatically once added to
the window hierarchy. Hooking `didMoveToWindow` alone isn't enough, since some SDKs asynchronously
write `hidden` back to `NO` later (observed with AppLovin MAX's `MAAdView` during auto-refresh), so
`setHidden:` is also hijacked to always force `YES` regardless of the value passed in.

An earlier version also forced `frame` to `CGRectZero` directly, but this caused a hang on views
under Auto Layout constraints (observed with InMobi's `IMBanner`): frame change → constraint
violation → re-layout request → `layoutSubviews` fires again → the SDK writes the frame back →
… — the main thread got stuck in this cycle. Forcing `hidden` alone is enough to make the view
invisible, so `frame` is now left to the SDK/Auto Layout.

Even `didMoveToWindow` + `setHidden:` turned out insufficient in one case: `MAAdView` overrides
`setAlpha:`, and its auto-refresh logic appears to explicitly reset `alpha` back to 1.0 — with the
side effect of also resetting `hidden` back to `NO`. Hijacking `setAlpha:` too was tried, but the
banner still stayed visible in one case (see the known limitation below). Dumping the actual view
tree showed why: the banner view itself was correctly `hidden = 1`, but its **child view** (an
anonymous `UIView` instance added by the SDK) stayed `hidden = 0` and kept rendering anyway —
likely through a Unity-integration-specific drawing path (assumed) that ignores UIKit's `hidden`.
Hooking `UIView` itself would be dangerous (same known bug as above — it would corrupt the shared
base class every `UIView` inherits from), so instead the banner container's descendants are forced
to `hidden = YES` recursively at the **specific instance** level (`ABForceHiddenRecursive`). Every
banner hook now uses a common four-method set — `didMoveToWindow`/`setHidden:`/`layoutSubviews`/
`setAlpha:` — and each one recursively forces `hidden` on itself and all of its descendants.

## Collapsing the banner slot

`hidden=YES` stops drawing but does not remove layout height, so the space an app reserved for the
banner stays behind as a strip after the ad itself is gone.

### The reverted approach

An earlier heuristic walked up the ancestors and forced `hidden` as long as each ancestor had
exactly one child. Containers often have a single child for reasons unrelated to ads, so it ended
up hiding an entire bottom toolbar and was reverted. It looked at neither size nor what actually
created the space. Do not reintroduce it.

### How the space is created

Inspecting real app binaries (Objective-C metadata, disassembly, storyboards) showed two
mechanisms. Hiding ancestors removes neither.

- The parent view controller adds the banner height (50pt) to `additionalSafeAreaInsets`. An
  empty full-width background view sits behind the ad slot **as a sibling**, so an ancestor walk
  never finds it. Its height is rewritten to `safeAreaInsets.bottom` in every
  `viewWillLayoutSubviews`, so zeroing the height constraint alone does not last.
- A fixed height constraint on the slot itself.

### Current approach (`ABCollapseBannerSlot`)

After a banner is added to a window, up to three attempts are made once layout has settled. A view
counts as an ad slot only if all of the following hold; otherwise nothing is changed.

- It is 30–100pt tall and matches the banner height, apart from the safe area at a screen edge
- It contains no controls, scrolling areas, text input, visible bars or views with gestures
- It is not inside a reusable table or collection cell (a hidden cell could be reused for content)

The slot and its background are hidden, and `additionalSafeAreaInsets` is reset to 0 **only where
it matches the banner height within 0.5pt**. If the space is not reserved through the safe area,
the app's fixed height constraint is set to 0.

Some apps reserve the same space again every time the screen reappears (`viewWillAppear`), for
example after a full-screen view is closed. Unless another supported banner follows, there is no
later chance to collapse it. So on a screen whose safe area was released, a new reservation of the
same amount is refused while the hidden slot stays hidden (`ABKeepInsetsReleased`). Only that
screen's concrete class is hooked; `UIViewController` as a whole and other instances of the class
are unaffected. If the app shows the slot again itself, the reservation goes through.

Implementation notes:

- Otherwise, if the app writes a value back, it is not chased. Overwriting on every layout pass would freeze
- UIKit's own `UIView-Encapsulated-Layout-Height` is a plain `NSLayoutConstraint` instance. It is
  restored whenever it is changed, so only views whose
  `translatesAutoresizingMaskIntoConstraints` is `NO` are considered
- Since iOS 26, a `UINavigationController` view contains a `_UIFloatingBarContainerView` that has
  gestures even when empty. It is excluded so it is not mistaken for non-ad UI

### Remaining limitations

- Large slots such as 300x250 and slots inside reusable cells are out of scope
- Space remains in apps that compute frames by hand, or whose slot height comes from the banner's
  own height constraint

### Slots that never receive an ad are left to app plugins

When an ad information request fails, some apps leave an empty slot without creating any SDK view.
The core has nothing to trigger on, and guessing from size alone could hide other UI, so the core
does not handle it. An app plugin (`Plugins/`) knows the slot's class and calls `collapseSlot`.

The core exports `LCABGetPluginAPI` and posts `LCABPluginAPIReady` after it is set up. A plugin
starts at once if the function is found, otherwise it waits for the notification, so load order
does not matter. `Tests/run_pixiv_plugin_tests.sh` loads both as separate dylibs and checks both
orders, a missing core, and an unrelated app.

### Ad rows inside a list (UITableView)

When an ad is one row of a list, hiding its cell leaves the row height behind as blank space.
`LCAB-pixiv.dylib` hooks `tableView:heightForRowAtIndexPath:` and
`tableView:cellForRowAtIndexPath:` on the parent class shared by the list screens, and makes the ad
row 0pt high. The parent is used because several screens insert the same ad. Only rows that use a
dedicated ad cell are touched, so screens without ads are unaffected.

- Heights are computed before cells exist, so the ad row cannot be identified at that point.
  Guessing from the height could hide content of the same height, so the row is recomputed only
  after the ad's own cell class has been created
- When rows are added above, the cell only moves and is not created again. Each height
  recomputation therefore triggers a check of where the cell is now
- Ads repeat every fixed number of rows, so more appear as the list loads. Each row is tracked
- The height used for matching is the value the app's method returns. A height derived from table
  coordinates carries rounding error and does not match for rows such as 396.33pt
- If another kind of row takes the ad's position, the record is dropped and its height restored
- Recomputing in the middle of an app update would throw because of mismatched row counts, so it
  only runs when the counts agree

The user confirmed on a device that the single ad row in work pages disappears. For the repeating
ad rows in lists, the user also confirmed about four minutes of use on a device with no leftover
space and no broken layout. The app still requests these ads as before.

### One-cell ads between works are removed from the grid's own calculation

Hiding an ad that takes one cell of a grid leaves a hole, and collapsing its row would remove the work
next to it. In pixiv, `Legacy.AdCollectionTableViewSectionModel` inserts ads "after
`adStartingIndex` items, then every `itemsPerAd` items" (both 20) and derives the number of cells,
their order and tap targets from those two values.

`LCAB-pixiv.dylib` changes `adStartingIndex` to an unreachable value right after the object is
initialized. The app then calculates a grid without ads by itself, so the plugin does not have to
shift any works.

- A Swift initializer cannot be hooked directly, so the `addObserver:selector:name:object:` call at
  its end is used as the signal. This is before any cell is counted, so counts cannot disagree
- The variable is looked up by name, and nothing is changed unless its value is between 1 and 1000,
  in case an app update gives it another meaning
- The ad cell is never created, so that ad is not loaded either. This is allowed only in plugins,
  never in the core. The membership check is not changed

The user scrolled through dozens of works on a device and confirmed that no ad cell appears. The log
shows `grid ads start=20 -> removed`, and none of its 24 view dumps over about two minutes contains
an ad cell.

### Before an ad arrives, and AdGeneration (ADG)

Collapsing is triggered when a supported banner is added to a window. Before an ad arrives, or when
it comes from an unsupported SDK, the slot stays. The server can assign a different SDK to the same
slot each time, so success on one device does not cover the path another device takes.

ADG 2.43.0 adds the view of `ADGManagerViewController` to the app's container and adds
`ADGSwift.ADGAdWebView` inside it once an ad is received. When Amazon bidding (TAM) runs first, the
page stays empty until the response. The web ad view and the native banner template
(`InADGNativeAdTemplateBannerView`, the outer view that also holds the information icon) are
hooked with the NO_REMOVE variant. On a device, the log shows one slot switching from an ADG native
ad to AppLovin and then to an ADG web ad, with the hook for each firing. A plugin was hiding the
whole slot at the time, so collapsing it with the core alone has only been checked in the simulator.

### Verification scope

- Device: in a real app that wraps an AppLovin MAX banner in a `UIControl` inside a stack view and
  reserves 50pt through `additionalSafeAreaInsets`, the user confirmed that the slot disappears,
  does not return after switching tabs, and leaves other UI unaffected. The log shows the matching
  `collapse` and `release` entries
- The slot also stayed collapsed when the same app was left open for about two minutes, and when
  full-screen images were opened and closed several times. Neither log shows an ad reload
- Simulator only: the space staying released after a screen reappears, the sibling-background
  structure, fixed-height slots, collapsing again after an
  ad refresh, and iPad (`Tests/BannerSlotTests.m`)
- Device: in three launches of about two minutes each with `LCAB-pixiv.dylib`, the slot collapsed
  before any ad arrived and stayed hidden in all 71 view dumps
- The `[SLOT]` log lines show what was collapsed or why it was skipped

## When the delegate argument is a measurement/relay layer, not the real one

The `delegate` passed in for reward notification can turn out to be, not the game's own
implementation, but a **measurement/relay wrapper object** supplied by the mediation SDK (Godus:
the `showDelegate` argument of Unity Ads' legacy static API
`show:placementId:options:showDelegate:` turned out to be ironSource's AdQuality measurement
layer, `SMLDelegate`, a subclass of `ISAdQualityAdDelegate`). This wrapper answers YES to
`respondsToSelector:` and the call itself succeeds, but it can perform additional internal
validation (ad lifecycle state tracking, inventory-existence checks, etc.), so simply calling the
protocol method doesn't always take effect.

In this situation, don't trust `respondsToSelector:` alone — dump the delegate's actual class
name, class chain (walk `class_getSuperclass`), and ivar list (`class_copyIvarList` +
`ivar_getTypeEncoding` + `object_getIvar`) to a diagnostic log, and check whether it's holding the
real delegate in a separate ivar. On Godus, `SMLDelegate`'s `_strongDelegate` ivar held a
reference to the actual mediation adapter (`ISUnityAdsRewardedVideoDelegate`); notifying that
object directly — `unityAdsAdLoaded:` (load complete) → `unityAdsShowStart:` (show start) →
`unityAdsShowComplete:withFinishState:` (show complete), in that order — got the reward granted.
Some SDKs also internally validate a "load complete → show start → show complete" lifecycle order
for reward callbacks, so sending the load-complete notification first (not just show-complete)
tends to help it go through. When you're not confident about the exact enum value (e.g.
`finishState`), sending several candidate values (0/1/2, etc.) in sequence is a practical,
if inelegant, way to land on the one that works.

## `removeFromSuperview` can crash on a delay

The "last resort" of detaching a banner container from the view hierarchy via `removeFromSuperview`
(described above) triggered a new kind of crash on Snow. `FADCustomLayoutBaseView` (a GFP native
ad) had an Auto Layout constraint tying its `centerX` to another, unrelated View's
(`FADAdViewCustomLayout`) `centerX` — not a sibling, not an ancestor. Detaching it with
`removeFromSuperview` left that constraint in an invalid state ("no common ancestor").

The crash (`NSInternalInconsistencyException`: "because they have no common ancestor") didn't
happen at the point `removeFromSuperview` was called — it happened on the **next UIKit layout
cycle** (`UpdateCycle` → `QuartzCore` → `UIKitCore`, a completely separate, asynchronous point in
the call stack) when the leftover constraint got re-evaluated. Because of this, wrapping the
`removeFromSuperview` call itself in `@try`/`@catch` (which was tried) did not prevent the crash —
the exception's origin was outside the calling stack frame that could catch it.

This happens because `removeFromSuperview` only detaches the view from the hierarchy; it doesn't
automatically deactivate an `NSLayoutConstraint` instance that some other, external code is
holding a reference to and that still references the removed view. The fix was to add a dedicated
variant (`AB_DEFINE_HIDE_BANNER_HOOK_SET_NO_REMOVE`) that skips `removeFromSuperview` entirely for
classes known to carry this crash risk, settling for `hidden` alone.

## Reward granting and capturing a real MAAd

After blocking a rewarded ad's show call, the SDK's delegate is notified of success as if the ad
had actually been watched, so the game's own logic can proceed. For AppLovin MAX specifically, the
delegate implementation (`MAUnityAdManager` from the official Unity Plugin, source available on
GitHub) packs `ad.adUnitIdentifier` and other properties directly into an NSDictionary literal, so
passing `nil` or a fake object as `ad` can crash. To work around this, `didLoadAd:` is hijacked to
capture the real `MAAd` instance the SDK actually loaded (keyed by format:
interstitial/rewarded/appOpen), and that captured instance is reused when notifying the delegate
after a blocked show call.

## AppLovin MAX mediation: when the delegate doesn't follow the network's official protocol

AppLovin MAX is a mediation platform that switches between several ad networks (Pangle, Unity
Ads, Moloco, etc.) behind a single API (`MARewardedAd`). Hooking each network's real SDK directly
(`PAGRewardedAd`, `UADSRewardedAd`, `MolocoSDK.PublisherFullscreenAd`, etc.) works when that SDK is
used standalone by the app, but when it's used **through MAX's mediation adapter**, the real
delegate turns out to be an AppLovin-authored bridging class that does not implement the network's
officially documented protocol at all. Confirmed on-device: `ALByteDanceRewardedVideoAdDelegate`,
`ALUnityAdsRewardedDelegate`, `AppLovinMediationMolocoAdapter.MolocoRewardedAdapterDelegate` — the
class name either starts with `AL` or contains `AppLovin`.

What makes this nasty is that it's not just "the fake notification silently fails to grant a
reward." If the show call is fully blocked and the fake delegate notification also fails (because
the delegate doesn't respond to the guessed selectors), the ad never displays at all, and the
game's own code keeps waiting forever for an ad-completion callback that will never arrive —
freezing the UI (confirmed on-device with tokyo.plott.tes's Moloco mediation: background music
kept playing but all input stopped responding).

The fix is to check the delegate's real class name inside each SDK's show hook; if it looks like
an AppLovin bridging class, don't block — pass through to the original implementation (the
original IMP kept via `ABSwizzleInstanceMethodKeepingOriginal`) and let the ad actually display.
From there, hook `MAUnityAdManager.didDisplayAd:` (called by MAX's official Unity Plugin
regardless of which underlying network delivered the ad, the moment MAX recognizes the ad
ViewController was presented) and hand off to the auto-close/forced-reward logic described below.
The detection itself is a simple heuristic:

```objc
static BOOL ABDelegateLooksLikeMAXBridge(id delegate) {
    NSString *className = NSStringFromClass([delegate class]);
    return [className hasPrefix:@"AL"] || [className rangeOfString:@"AppLovin"].location != NSNotFound;
}
```

When the delegate is the app's own implementation (standalone SDK usage), this returns NO and the
code falls back to the original block-and-fake-notify approach.

## Auto-close and forced reward completion for rewarded ads (MARewardedAd/MAX)

The traditional approach of blocking `MARewardedAd`'s show APIs and faking a delegate notification
turned out to fail on-device with tokyo.plott.tes, surfacing an in-game "Failed to load ad" error.
Properties on `ALMediatedFullscreenAd` such as `adViewControllerObserverDelaySeconds` suggest the
MAX SDK runs a separate timer after `show` is called to check whether the ad ViewController was
actually presented — fully blocking the show call appears to trip this watchdog.

So `MARewardedAd`'s show APIs are now **passed through, not blocked**. Shortly after
`MAUnityAdManager.didDisplayAd:` fires (0.6s later), the code finds whatever ViewController is
currently presented at the top of the key window and closes it automatically. The exact mechanism
for making the reward "count" depends on the creative format.

### Video ads (`ALBaseVideoViewController` subclasses)

An on-device runtime class-structure dump revealed a set of flags the SDK itself uses to mean
"fully watched" (`wasPlayedToEnd`, `adViewFullyWatched`, `treatAdAsFullyWatched`), plus
`-scheduleReportRewardTaskIfNeeded`, the method that actually kicks off reward reporting based on
those flags. Simply calling `handleCloseButton` or force-dismissing was treated as an early skip
and granted no reward, but forcing these flags and then calling
`scheduleReportRewardTaskIfNeeded` directly reliably granted the reward on-device.

An alternative approach — reaching the real `AVPlayer` through the `-avPlayer` property, seeking
near the end of the video, and resuming playback so the SDK's own end-of-playback detection fires
naturally — was also tried, but tokyo.plott.tes's ads turned out to be HTML/MRAID-template ads
with the video played by a `<video>` tag inside a WKWebView, so `avPlayer` was `nil` every single
time (a video-format ad doesn't guarantee `avPlayer` is usable — it depends on how the creative is
actually delivered). This AVPlayer-seek path is kept as a best-effort extra when it happens to be
available, but the primary mechanism is forcing the flags and calling
`scheduleReportRewardTaskIfNeeded` directly.

Because `scheduleReportRewardTaskIfNeeded` may internally use a timer (`reportRewardTimer`), the
code waits 2.5 seconds before calling `handleCloseButton`/`dismissViewControllerAnimated:` instead
of closing immediately — closing too early risks triggering `ALMediatedFullscreenAd`'s own
`cancelRewardTask` (confirmed to exist as an ivar), which would cancel the reward report that was
just kicked off.

### Playable ads (`UnityAds.WebViewContainerViewController`)

The playable ad's own ViewController is a thin container with only 8 methods and none of the
self-contained reward-reporting machinery seen above. A runtime scan of loaded classes (filtering
`objc_getClassList` by keyword) turned up `ALUnityAdsRewardedDelegate`, AppLovin MAX's own Unity
Ads mediation adapter delegate class. It implements custom internal methods —
`-showDidStart:`, `-showDidClick:`, `-showDidReceiveReward:`, `-showDidComplete:with:`,
`-showDidFail:error:` — that receive notifications from the Unity Ads SDK and forward them to
MAX's official adapter delegate protocol (`MARewardedAdapterDelegate`, held in ivar `_delegate`).

If this instance can be driven directly, the reward can be granted without ever waiting for Unity
Ads' real playback completion. To capture a live instance, the initializer
`-initWithParentAdapter:andNotify:` is hooked via `ABSwizzleInstanceMethodKeepingOriginal` (this
runs before the show call, during listener setup — hooking it only after `didDisplayAd:` fires
would already be too late, so it has to be installed ahead of time during the normal install
pass), stashing the resulting `self` in a static variable. Once the ad is displayed, sending
`showDidStart:` → `showDidReceiveReward:` → `showDidComplete:with:` directly to that captured
instance reliably granted the reward (`showDidClick:` is deliberately never sent, since that would
pollute the ad network's click-attribution stats for a click that never happened).

The real argument types for these methods aren't documented, so a naive `objc_msgSend` cast isn't
safe. Instead, a generic helper (`ABCallSelectorWithZeroFilledArgs`) reads the real type encoding
at runtime via `methodSignatureForSelector:` and fills object-typed arguments with `nil` and
everything else with zero (after checking the type's byte width fits). If an argument type is
larger than 8 bytes (e.g. a struct), the call is skipped entirely rather than risk an
out-of-bounds read. This pattern generalizes to safely driving any undocumented SDK-internal API
discovered only through an on-device method-list dump.

## Diagnostic logging and view tree dumps

`ABDebugLog` records whether each hook installed successfully, which hooks actually fired, and the
outcome of delegate notifications for reward granting. When investigating an unknown ad SDK or an
SDK-version API difference, this narrows the problem down much faster than static analysis alone.
The log is overwritten on every process launch, so it always holds only the most recent run
(it used to append, which mixed up multiple launches and made investigation confusing).

One implementation pitfall: `ABDebugLog` originally opened/seeked/wrote/closed the file on every
single line. Combined with a diagnostic class-dump feature (below) that can emit 600+ lines in one
go, this blocked the main thread long enough to get killed by the launch watchdog — a real crash
observed on Godus. The fix was to open the file handle once at process start and reuse it. Even
logging, which looks cheap, needs its I/O cost estimated once there's a code path that can emit a
lot of it.

The view tree dump (`ABDumpVisibleBottomViews`) prints the view hierarchy near the bottom of the
screen while ignoring `hidden` state — useful for confirming whether a view that's still visible on
screen is actually hidden/detached at the runtime level. Since some apps only show ads after a
specific screen transition (tens of seconds to minutes after launch) rather than immediately at
launch, don't hard-code the monitoring window — tune it to the symptom (one case needed extending
it from 30 seconds to 2 minutes).

## Discovering an unknown ad SDK

When every supported SDK is hooked but an ad still won't go away, `ABLogSuspiciousAdClasses` (used
inside `ABInstallThirdPartyAdHooks`) enumerates runtime-registered classes matching a diagnostic
keyword list (`Interstitial`/`Rewarded`/`GFP`/etc.) and logs them. The list was expanded in
2026-11 with generic format words (`Splash`/`AppOpen`/`NativeAd`/`Fullscreen`) plus SDK brand
names and prefixes from China (domestic CSJ `BUAd`, GDT, Mintegral `MTG`, etc.), Japan
(Adfurikun, i-mobile, maio, Zucks, AMoAd, etc.), and English-speaking markets (AdColony,
Fyber, Tapjoy, Amazon APS, etc.). Classes with a naming scheme not
in that list won't show up at first, though. On Snow, an unknown prefix "FAD" was completely
invisible at first; only after the view tree dump happened to reveal a class name that mapped
directly to the "i" info icon itself (`FADInformationIconView`) — and after adding `FAD` to the
keyword list — did the full picture (the `FADCustomLayoutBaseView` hierarchy, etc.) emerge.

Useful leads:

- The link target of the "why this ad" / AdChoices-style info icon shown on the ad. On Snow this
  turned out to be LINE's ad-optimization terms page (`terms.line.me`), which is what identified
  the SDK as NAVER/LINE's in-house ad platform "GFP".
- Class name prefixes/patterns visible in a view tree dump. A thin wrapper class the app itself
  implements (Snow's `YRInterstitialPopupGFPAd`-style naming) often holds a reference to the real
  SDK class internally; dumping its property types (`class_copyPropertyList` +
  `property_getAttributes`) reveals the actual class name.
- When a class is found but the right method name isn't obvious, dumping the full instance- and
  class-method list with `class_copyMethodList` is the reliable route — using method names
  confirmed on-device beats stacking up guesses, and is faster.

## Unresolved known limitations

### StoneGrass's `MAAdView` banner

On one app (StoneGrass, a Unity-integrated title), even extending the recursive hiding described
above to direct `CALayer` manipulation (`view.layer.hidden` / `view.layer.opacity = 0`), and even
detaching the view entirely from the view hierarchy with `removeFromSuperview`, the banner still
stayed visible. The view tree dump confirmed the view was fully hidden/detached at the Objective-C
runtime level, so this was judged to be a constraint of LiveContainer's rendering pipeline (likely
something specific to the Unity integration) that's out of reach of runtime-level fixes. If you hit
the same symptom, dump the view tree first — if it's fully hidden there but still visible on
screen, it matches this known limitation.

### When a banner strip stays behind

See "Remaining limitations" under "Collapsing the banner slot". Whether the strip previously seen
in Snow is collapsed by the new approach has not been verified.

## Build from source

```bash
export THEOS=~/.theos
make
```

Produces `.theos/obj/debug/LCAdBlocker.dylib`. Release build: `make FINALPACKAGE=1`.

## Unity Ads show overload without options

Objective-C metadata in the UnityFramework bundled with 2048
(`com.ketchapp.2048` v4.0.8) confirms the class method
`+[_TtC8UnityAds8UnityAds show:placementId:showDelegate:]`, encoded as
`v40@0:8@16@24@32`. Hook this entry separately, with runtime existence checks:
Swift delegation need not pass through the options overload's Objective-C entry.

The hook blocks presentation and asynchronously notifies the supplied delegate on
the main queue: `unityAdsShowStart:`, then
`unityAdsShowComplete:withFinishState:` with completed state `2`, once each.
It preserves the placement ID and skips nil/non-conforming delegates. Existing
options-overload compatibility handling is unchanged. The new path does not fake
load/click events or try multiple finish states. No app-specific condition,
network/init/load interception, or generic WebView hiding is introduced.

The supplied log shows a playable presentation, but invocation of this overload
and game continuation after blocking still need device verification. See
[Tests/README.md](../Tests/README.md) for the regression harness and acceptance checks.

## Unity Ads through ironSource / LevelPlay and the new banner

The follow-up 2048 v4.0.8 log shows successful UnityAds hook installation but no
BLOCKED calls while a playable is visible. The previous overload alone is therefore
insufficient. Objective-C metadata in the supplied UnityFramework confirms:

- `ISUnityAdsAdapter.showInterstitialWithViewController:adapterConfig:delegate:`
  (`v40@0:8@16@24@32`)
- No-argument `ISInterstitialAdapterDelegate` callbacks
  `adapterInterstitialDidOpen`, `adapterInterstitialDidShow`, `adapterInterstitialDidClose`
- `LPMBannerAdView`, also seen visible with a child in the follow-up log.

Block the adapter's show trigger and asynchronously notify open/show/close once
each on the main queue, covering presentation that bypasses UnityAds ObjC entry
points. No load, click, or reward callbacks are added; rewarded show is unchanged.
The final device verification below confirms this adapter entry firing and
progression to the restart screen, not all internal state or delivery paths.

The banner uses the existing didMoveToWindow/setHidden:/layoutSubviews/setAlpha:
hook set, hiding itself and descendants. Use NO_REMOVE to avoid breaking external
Auto Layout constraints; leave ancestors, siblings and frames untouched. The known
limitation of a reserved empty banner slot still applies. Networking, initialization,
loading, app-specific classes and generic WKWebView implementations are untouched.

### Missed Swift runtime name for Unity Ads interstitials

The third device log confirms banner interception, but neither the UnityAds static
show nor the ironSource adapter show fires. The old `UADSInterstitialAd.show:delegate:`
installation stays NG. Rechecking the IPA class list identifies the actual runtime
name `_TtC8UnityAds18UADSInterstitialAd`, with `show:delegate:` encoded as
`v32@0:8@16@24`. Install a separate hook for that exact name, independently of the
unmangled legacy class.

Its `UADSInterstitialShowDelegate` uses `showDidStart:` and
`showDidComplete:with:`, not the legacy `unityAdsShowStart:` selectors. Notify once
in order on the main queue, passing the ad itself. The completion argument uses
integer 2, as in the existing Unity notifications. Disassembly of the IPA's
`ISUADSInterstitialShowDelegate` confirms the first argument is unused and the
state is logged but does not gate close handling. Other delegates' interpretation
of that state still requires device testing.

Do not extend this fix to the Swift rewarded class. Initialization, load, network,
banner and generic WebView behavior are unchanged. Runtime name and ABI have been
statically checked; hook firing and repeated game continuation still need testing
with a rebuilt dylib.


### Device verification result: 2048 v4.0.8

The final `lcadblocker-4.log` and user report close this investigation. The user
confirmed no game-over ad, direct progression to the restart screen, and no bottom
banner. Evidence in the log:

- 10:09:47.011: `[BLOCKED] ISUnityAdsAdapter showInterstitialWithViewController:adapterConfig:delegate:`
- 10:09:47.030: `[CALLBACK]` to `ISInterstitialAdapterBridge`, ordered
  `adapterInterstitialDidOpen`, `adapterInterstitialDidShow`, `adapterInterstitialDidClose`.
- `LPMBannerAdView` hooks fire; VIEWDUMP retains hidden=1 and alpha=0 even after
  `setHidden:NO` requests.
- `_TtC8UnityAds18UADSInterstitialAd.show:delegate:` installs OK but has no BLOCKED
  entry here. This successful run does not prove the Swift-class hook fired, nor
  explain why the adapter did not fire in the earlier logs.

Earlier pending-verification statements describe the investigation at those stages.
The confirmed scope is game-over ad suppression, restart-screen progression and
bottom-banner hiding. Repeated game overs, other mediation paths, rewarded flows
and the Swift entry firing remain separate verification items. The Simulator mock
harness has not been executed in this development environment. This update only
documents the outcome; implementation and build settings are unchanged.

## AdMob rewarded presentation and dismissal lifecycle

For a reward action that works with all Tweaks disabled, the supplied failure log
ends at `GADRewardedAd.presentFromRootViewController:userDidEarnRewardHandler:`
BLOCKED. Previously only the reward handler ran synchronously; mediation may not
have received the presentation/dismissal lifecycle. An on-screen acquisition error
alone does not establish a network failure.

Read `fullScreenContentDelegate` and asynchronously notify on the main queue:
`adWillPresentFullScreenContent:` → reward handler →
`adWillDismissFullScreenContent:` → `adDidDismissFullScreenContent:`.
Pass the actual ad and skip nil/missing optional methods. Do not synthesize clicks,
impressions or loads. Initialization, loading, networking and other SDKs are unchanged.

Selectors follow [Google's delegate reference](https://developers.google.com/admob/ios/api/reference/Protocols/GADFullScreenContentDelegate).
Will-dismiss is deprecated but is sent when implemented for older SDK compatibility.
This addresses missing lifecycle notifications; resolution of the reported error,
reward delivery and subsequent attempts still require device verification.

## Preserving the AdMob banner hierarchy

A launch-crash log from a run that works without Tweaks ends with
`GADBannerView didMoveToWindow`, `setHidden:YES`, then another `didMoveToWindow`.
The old hook removes the banner during the window notification, so LCAB's own
removal can produce that sequence. Without an exception/backtrace this is not
proof of the crash cause. As a conservative safety change, use the existing
NO_REMOVE variant for AdMob to avoid disrupting SDK ownership and external constraints.

Keep recursive hidden/layer opacity enforcement and hidden/alpha write protection.
Do not alter parents, siblings or frames; normal SDK/app attachment and removal
remain available. Networking, loading, fullscreen ads and reward callbacks are
unchanged. A reserved blank slot may remain. Resolution of the reported crash is
not yet device-verified; if it persists, obtain the matching `.ips` and inspect the
exception, triggered thread and backtrace rather than inferring cause from the last log.

### Correlating the launch crash report

A subsequently supplied `.ips` matches the earlier LCAB log's launch/crash times
and lists both the guest executable and LCAB in loaded images. A LiveContainer
process name does not rule out a guest-app launch crash.

The exception is `EXC_CRASH / SIGABRT`. `lastExceptionBacktrace` records
`objc_exception_throw`, CoreAutoLayout's
`+[NSLayoutConstraint _addOrRemoveConstraints:activate:]`, and an unsymbolicated
app-binary frame on the main queue. This establishes an exception during constraint
modification and is consistent with preserving the banner hierarchy. It does not
establish a specific missing-common-ancestor exception or direct LCAB call: the
exception reason and app-frame symbol are unavailable. LCAB's absence from this
stack also does not exclude effects of an earlier view change.

For symbolication, match the usedImages UUID to the binary's LC_UUID and use
imageOffset, not an ASLR-adjusted absolute address. This report corresponds to the
earlier run, not evidence of recurrence after NO_REMOVE. Verify launch with the
fix; if it still fails, collect a new LCAB log and `.ips` from the same run.

## AdMob app-open presentation entry

After banner hierarchy preservation allowed startup, a follow-up log still shows
a fullscreen `GADWebAdView`; the banner is hidden=1, alpha=0 and no existing
fullscreen show hook fires. The rendering class is shared by ad formats and alone
does not identify which API presented it.

Add the previously unsupported `GADAppOpenAd.presentFromRootViewController:`
using [Google's public specification](https://developers.google.com/admob/ios/api/reference/Classes/GADAppOpenAd).
Check class/method existence, suppress presentation and asynchronously send
will-present → will-dismiss → did-dismiss to `fullScreenContentDelegate` on the
main queue, passing the actual ad and skipping absent optional methods. Do not
emit reward, click or impression events. Networking, initialization, loading,
banners and other fullscreen entry points are unchanged.

The follow-up `lcadblocker-9.log` confirms both installation and BLOCKED firing
for this entry. Its `fullScreenContentDelegate`, `RootViewController`, does not
implement will-present/will-dismiss but does implement did-dismiss; the log records
`adDidDismissFullScreenContent:` being called. The user also confirmed the ad no
longer appears. This establishes the entry used and suppression for the reported
flow, not repeated launches or subsequent foregrounding. No generic webviews
were hidden and no arbitrary screens were dismissed.

## MAX rewarded delegates outside Unity

A persistent AppLovin rewarded-ad log shows passthrough at each MARewardedAd show
entry but no auto-close scheduling. Previously the display callback hook only
covered MAUnityAdManager, potentially missing native delegates.

Before each rewarded show, obtain the actual delegate and wrap its existing
didDisplayAd: method. Do not hardcode app identities. Capture each class's original
IMP in its own block. Preserve original delivery, then schedule existing reward/
seek/close logic only for a pending instance and REWARDED MAAd.format, consuming
the pending state once. Other formats and unarmed instances of the same class do
not schedule closing. The Unity path remains unchanged.

At delayed execution, process only presented VCs with known ad-SDK prefixes;
log and skip unknown controllers. Show still passes through, so an ad may be
visible briefly. Networking, initialization, loading and banners are unchanged.
Actual auto-close and item reward still need device verification. SDKs changing
the delegate after show may need further investigation.

## Mintegral rewarded ads and Unity Ads (via MAX) completion timing

A MAX mediation rewarded log showed two outcomes depending on the serving
network: the ad playing through to the end, or a playback-failure result.

- **Mintegral**: the presented controller was `MTGVideoBaseViewController`,
  which was not in the auto-close known-prefix list, so it was skipped as an
  unrecognized controller and played in full. In AppLovin's open-source
  adapter, `ALMintegralMediationAdapterRewardedDelegate` stores the
  `converted` flag from
  `onVideoAdDismissed:unitId:withConverted:withRewardInfo:` into
  `grantedReward`, and only sends `didRewardUserWithReward:` from
  `onVideoAdDidClosed:unitId:` when `grantedReward` is YES. An early dismiss
  overwrites it with NO, so merely closing the VC grants no reward. The fix
  adds `MTG` to the known prefixes and intercepts that delegate method to
  force `converted` to YES. For direct Mintegral use, the show entry points
  (`MTGRewardAdManager` / `MTGBidRewardAdManager`
  `showVideoWithPlacementId:unitId:withRewardId:userId:delegate:viewController:`)
  branch on a MAX bridge delegate: passthrough for MAX, otherwise block and
  notify `onVideoAdShowSuccess:` -> `onVideoPlayCompleted:` ->
  `onVideoAdDismissed:...withConverted:YES` -> `onVideoAdDidClosed:`.
- **Unity Ads**: the legacy static show API was blocked with fake start/
  completion callbacks to the MAX adapter delegate, but the game still
  treated it as a playback failure even when completion was delayed until
  after MAX registered the display (`didDisplayAd:`), as confirmed on
  device. Blocking the presentation itself does not work on this path, so
  when the delegate is a MAX bridge (`AL` prefix etc.) the show now passes
  through for a real presentation and auto-close dismisses it. An early
  dismiss reports finish state "skipped", so the adapter delegate's
  `unityAdsShowComplete:withFinishState:` (legacy protocol) and
  `showDidComplete:with:` (new protocol) are intercepted to always force
  "completed". The new-API `UADSRewardedAd` likewise passes through for MAX
  bridges; direct use still blocks and sends `showDidReceiveReward:` plus
  `showDidComplete:with:`.

Device testing showed the Unity Ads presented controller is the ObjC-bridged
`UADSViewController`, which the `UnityAds.` prefix missed and left unclosed;
`UADS` is now a known prefix. Mintegral also does not call the adapter
delegate's `onVideoAdDismissed:...` on an external dismiss, leaving the game
UI frozen without a hide notification, so if no dismissed callback arrives
after auto-close, LCAB now sends `onVideoAdDismissed:...withConverted:YES`
and `onVideoAdDidClosed:unitId:` itself.

Unknown presented controllers are now dumped once (methods/properties/ivars)
without being dismissed, to identify future networks from logs. The Simulator
harness (`Tests/MintegralRewardedTests.m`) covers Unity MAX-bridge passthrough
and finish-state forcing, Unity direct blocking, Mintegral direct blocking and
callback order, MAX bridge passthrough, and converted forcing. Device
auto-close and reward delivery still need verification.
