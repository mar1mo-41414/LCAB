# LCAdBlocker アプリ別プラグイン

[English README →](README-EN.md)

LCAdBlocker本体(`LCAdBlocker.dylib`)は、広告SDKに共通する仕組みだけを扱う汎用ブロッカーです。
アプリ独自の広告枠など、本体では対応できないものを、アプリごとの追加dylibで補います。

## 使い方

1. [Releases](../../../releases)から、本体と対象アプリ用の`LCAB-*.dylib`をダウンロードします
2. LiveContainerの対象アプリのTweak設定に、**本体とプラグインの両方**を追加します
3. アプリを起動し直します

プラグインだけを入れても動きません。対象以外のアプリに入れた場合は何もしません。

## プラグイン一覧

| ファイル | 対象アプリ | 内容 |
|---|---|---|
| `LCAB-pixiv.dylib` | pixiv (`net.pxv.iphone`) | 画面下の広告枠を畳む。広告が届かず空の枠だけが残る場合や、pixivの自社広告にも効く。作品ページの自社広告と、関連作品などの一覧に挟まる広告の行も、余白ごと隠す |

## 動作の確認

`Documents/lcadblocker.log`の`[PLUGIN]`行に、プラグインのバージョンと対象への接続結果が出ます。
`OK`なら接続済み、`not found`や`NG`ならアプリの更新で対象が変わった可能性があります。
`[PLUGIN]`行が1つも無い場合は、プラグインが入っていないか、本体が対応前のバージョンです。

## 作る人向け

- `Plugins/<アプリ名>/`にソースを置き、`Makefile`の`LIBRARY_NAME`へ`LCAB-<アプリ名>`を追加します
- [`Sources/LCABPlugin.h`](../Sources/LCABPlugin.h)の`LCABPluginStart`から始めます。本体との読み込み順は問いません
- 最初にバンドルIDを確認し、対象外なら何もしないでください
- 扱うのは広告の非表示だけです。会員状態の偽装、課金の回避、通信の遮断や改変は入れません
