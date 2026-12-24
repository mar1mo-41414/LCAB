# LCAdBlocker app plugins

[日本語 README →](README.md)

The LCAdBlocker core (`LCAdBlocker.dylib`) is a generic blocker that only deals with mechanisms
shared by ad SDKs. Things it cannot cover, such as an app's own ad slot, are handled by an extra
dylib per app.

## Usage

1. Download the core and the `LCAB-*.dylib` for your app from [Releases](../../../releases)
2. Add **both the core and the plugin** in LiveContainer's tweak settings for that app
3. Restart the app

A plugin does nothing without the core, and does nothing in any other app.

## Plugins

| File | App | What it does |
|---|---|---|
| `LCAB-pixiv.dylib` | pixiv (`net.pxv.iphone`) | Collapses the ad slot at the bottom, including an empty slot left when no ad arrives and pixiv's own ads. Also hides pixiv's own ad inside work pages and the ad rows inserted into lists such as related works, together with their space. One-cell PR images in grids of works are never created, so the works close up (these ads are not loaded) |

## Checking that it works

`[PLUGIN]` lines in `Documents/lcadblocker.log` show the plugin version and whether it attached.
`OK` means attached. `not found` or `NG` suggests that an app update changed the target. If there
are no `[PLUGIN]` lines, the plugin is not installed or the core predates plugin support.

## Writing a plugin

- Put the source in `Plugins/<app>/` and add `LCAB-<app>` to `LIBRARY_NAME` in the `Makefile`
- Start from `LCABPluginStart` in [`Sources/LCABPlugin.h`](../Sources/LCABPlugin.h). Load order does not matter
- Check the bundle ID first and do nothing in other apps
- Plugins only deal with the target app's ads. Besides hiding them, a plugin may stop them from
  loading (the core never does)
- They do not fake membership, bypass purchases, interfere with traffic other than ads, or alter
  any traffic
