# LCAdBlocker

[日本語 README →](README.md)

A dylib that gets injected into iOS apps running under LiveContainer to disable in-app ads:

- Apple's native StoreKit ad surfaces (`SKStoreProductViewController` / `SKOverlay`)
- The "show" trigger of major third-party ad SDKs, when present

It targets common OS/SDK classes rather than any specific app, so it works generically.
See [docs/TECHNICAL-EN.md](docs/TECHNICAL-EN.md) for how it works under the hood.

## Important constraints

- **Does not interfere with the app's own network traffic in any way.** Only the "present an ad"
  trigger methods are hooked — the networking layer (URLSession, etc.) and the ad SDK's
  initialization/load logic are left untouched.
- Ads that are the app's own bespoke implementation (e.g. YouTube-style embedded ads that don't
  go through a shared SDK class) are out of scope.
- No jailbreak required. Works via LiveContainer's in-process dylib injection (does not depend on
  CydiaSubstrate).

## Supported environment

- iOS 15.0+ (arm64)
- LiveContainer

## Supported ad SDKs

| Kind | Target class | Behavior |
|---|---|---|
| Apple StoreKit | `SKStoreProductViewController` | Fails the product load and blocks presentation |
| Apple StoreKit | `SKOverlay` | Ignores the present request |
| Google AdMob | `GADInterstitialAd` / `GADAppOpenAd` / `GADRewardedAd` / `GADBannerView` | No-ops the show call, hides the banner |
| Meta Audience Network | `FBInterstitialAd` / `FBRewardedVideoAd` / `FBAdView` | No-ops the show call, hides the banner |
| ironSource / LevelPlay | `ISBannerView` / `LPMBannerAdView` / `ISUnityAdsAdapter` | Hides banners; blocks Unity Ads interstitial show and notifies open/show/close |
| AppLovin MAX | `MAInterstitialAd` / `MARewardedAd` / `MAAppOpenAd` / `MAAdView` | No-ops the show call, hides the banner |
| Chartboost | `CHBInterstitial` | No-ops the show call |
| InMobi | `IMInterstitial` / `IMBanner` | No-ops the show call, hides the banner |
| AdSurgeSDK (AppLovin MAX custom mediation network, Tencent GDT-based) | `AdSurgeInterstitialAd` / `AdSurgeRewardedAd` / `AdSurgeAppOpenAd` / `AdSurgeBannerAdView` | No-ops the show call, hides the banner |
| Moloco | `PublisherFullscreenAd` (shared Interstitial/Rewarded implementation) / `MolocoBannerAdView` | No-ops the show call, hides the banner |
| Unity Ads itself (SDK 4.x) | `UADSInterstitialAd` (Swift: `_TtC8UnityAds18UADSInterstitialAd`) / `UADSRewardedAd` / `UADSBannerView` / `UADSBannerWrapperView` / `UADSBannerAd` | No-ops show/displayBanner, hides the banner |
| Unity Ads itself (legacy static API) | `UnityAds` class methods `show:placementId:showDelegate:` / `show:placementId:options:` / `show:placementId:options:showDelegate:` | No-ops the show call; via MAX, rewarded auto-close plus reward completion |
| Smaato (an Appodeal mediation destination) | `SMAInterstitial` / `SMARewardedInterstitial` / `SMABannerView` | No-ops the show call, hides the banner |
| Pangle (ByteDance/TikTok) | `PAGInterstitialAd` / `PAGLInterstitialAd` / `PAGRewardedAd` / `PAGBannerAd` | No-ops the show call, hides the banner |
| Vungle Ads SDK (new API) | `VungleAdsSDK.VungleInterstitial` / `VungleAdsSDK.VungleRewarded` / `VungleAdsSDK.VungleBannerView` | No-ops the show call, hides the banner |
| GFP (NAVER/LINE's in-house ad platform) | `GFPInterstitialAd` / `GFPRewardedAd` / `GFPBannerView` | No-ops the show call, hides the banner |
| AdGeneration (ADG) | `ADGSwift.ADGAdWebView` / `InADGNativeAdTemplateBannerView` | Hides the banner |
| Mintegral | `MTGRewardAdManager` / `MTGBidRewardAdManager` | No-ops the rewarded show call and returns reward callbacks; via MAX, auto-close plus reward completion |

Since a given app/build may not include every third-party SDK, each hook checks the class exists
via `NSClassFromString` at launch before swizzling. Statically hooking a class that isn't present
would crash the app, so this is done dynamically instead.

## Install

Download the latest `LCAdBlocker.dylib` from the [Releases](../../releases) page and add it as an
injected dylib in LiveContainer's per-app tweak settings. The latest build under verification
lives in the `dev` prerelease, which GitHub Actions rebuilds and replaces on every push to
main. Version tags mark milestone releases.

### App plugins (optional)

Things the core cannot cover, such as an app's own ad slot, are handled by an extra dylib per app
(`LCAB-*.dylib`). Unlike the core, a plugin may stop its target app's ads from loading. See
[Plugins/README-EN.md](Plugins/README-EN.md) for the supported apps and usage.

### Build from source

Requires the [Theos](https://theos.dev/) development environment.

```bash
export THEOS=~/.theos
make
```

Produces `.theos/obj/debug/LCAdBlocker.dylib`.

## Known limitations

- If an ad SDK is implemented in Swift, exposes its show API only as a protocol existential, and
  the concrete implementation class doesn't subclass NSObject (i.e. is never registered with the
  Objective-C runtime at all), it's out of scope.
- Rewarded ads disable the show call, but still report success back to the SDK as if the ad had
  been watched. This isn't about granting an unfair advantage to third parties — it's this dylib's
  own user being able to use the feature without watching an ad, which is the whole point of an ad
  blocker.
- **Some rewarded ads strictly verify that the ad was actually viewed** (confirmed with Pangle,
  Unity Ads and Moloco delivered through AppLovin MAX's mediation layer). For these, the show call
  itself is not blocked — the ad briefly displays for real for a few seconds before being closed
  automatically. It won't be fully silent/invisible; expect a brief flash of the real ad. This is
  because the SDK runs a separate timer checking whether the ad ViewController was actually
  presented, and fully blocking the show call trips that check, causing the reward to never be
  granted (and in some cases the game hangs forever waiting for a completion callback that never
  arrives).
- **The slot around a banner (a blank strip) may remain.** Space that can be confirmed as reserved
  only for the ad is collapsed automatically. If the slot contains controls, or its size or
  construction differs from a standard banner slot, it is left in place so unrelated UI is not
  affected.

See [docs/TECHNICAL-EN.md](docs/TECHNICAL-EN.md) for per-SDK implementation details and unresolved
limitations.

## Checking the diagnostic log

`Documents/lcadblocker.log` records hook install results and which hooks actually fired
(overwritten on every process launch, so it always holds only the most recent run). It starts with
the app name, bundle ID, app version and LCAdBlocker version. Useful when
investigating an ad that isn't getting blocked, or when filing an Issue.

To pull it out of a LiveContainer app:

1. In LiveContainer's "My Apps", long-press the target app and choose "Open Data Folder"
2. The Files app opens — go to `Documents` → `lcadblocker.log`

## Contributing

Even for a supported SDK, ads may still get through on a specific SDK version or a specific app's
implementation. If you find an app where an ad isn't blocked with this dylib installed, or where
installing it causes the app to misbehave (freeze, crash, etc.), please open an Issue with:

- The app's bundle ID (e.g. `com.example.app`)
- What kind of ad isn't going away / what's misbehaving (banner, interstitial, rewarded, app open,
  etc.), and the ad SDK name if you know it (AdMob, AppLovin MAX, etc.)
- The concrete symptom (ad stays visible, app won't launch, app becomes unresponsive, etc.)
