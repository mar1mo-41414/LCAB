# LCAdBlocker 技術詳細

[English version →](TECHNICAL-EN.md)

このドキュメントは実装の仕組みを説明する開発者向け資料です。導入・使い方は
[README.md](../README.md) を参照してください。

## ソース構成

| ファイル | 役割 |
|---|---|
| `Sources/ABSwizzle.{h,m}` | クラス・セレクタの実行時存在確認付きでIMPを差し替える共通ヘルパー |
| `Sources/ABStoreKitHooks.{h,m}` | Apple純正StoreKit機構のフック |
| `Sources/ABThirdPartyAdHooks.{h,m}` | サードパーティ広告SDKのフック |
| `Sources/ABDebugLog.{h,m}` | 診断用の簡易ロガー(`Documents/lcadblocker.log`) |
| `Sources/ABConstructor.m` | エントリポイント(`__attribute__((constructor))`) |

## なぜCydiaSubstrateを使わないのか

LiveContainerのin-process注入環境ではCydiaSubstrateの存在が前提にできないため、
Logos(`%hook`)ではなく素のObjective-Cランタイムでmethod swizzlingを行っています。
姉妹プロジェクトの[LCME (iOS_LC_MemEditor)](https://github.com/mar1mo-41414/LCME)
と同じ方式です。

## フックインストールのタイミング

`__attribute__((constructor))`でdylibロード時に自動的にフックをインストールし、
`UIApplicationDidFinishLaunchingNotification`後にもう一度同じインストール処理を実行します
(UnityFrameworkのような追加dylibが、constructor実行時点ではまだロード・クラス登録されていない
ことがあるため)。さらに`_dyld_register_func_for_add_image`で、以後にロードされる
全ての共有ライブラリ/フレームワークに対しても再インストールを試みます。

Appodealのようなメディエーションプラットフォームでは、個々の広告ネットワークSDK
(`AppLovinSDK.framework`など)がアプリ起動時ではなくメディエーション側の初期化タイミング
(Unity C#コード実行後など、`didFinishLaunching`よりずっと後)まで実際にロードされないことが
あり、前述の2点キャプチャだけでは取りこぼします。

ただし、アプリ起動時には数百の共有ライブラリ(システムライブラリ含む)がロードされることが
あるため、素朴に「毎回全フックを最初から試し直す」実装にすると、そのタスクの山でメイン
スレッドが埋め尽くされ、アプリが実質フリーズしたまま起動できなくなる不具合を実際に踏みました。
これを避けるため2段構えの対策を入れています。

1. `ABSwizzle`側で「一度成功したフックは二度と試みない」成功キャッシュを持ち、
   `NSClassFromString`の再実行やクラス一覧の再スキャンを省略する
2. dyldコールバック自体も「既にメインキューに再インストールタスクが積まれている間は
   新たに積まない」コアレッシングを行う

この2つを組み合わせることで、イメージロードのたびに実行される処理は時間とともに軽くなります。

## `class_addMethod`優先の安全策

`class_getInstanceMethod`+`method_setImplementation`をそのまま使うと、対象クラス自身が
そのセレクタを独自実装していない場合(継承しているだけの場合)に継承元(`UIView`など多数の
クラスが継承する共通基底クラス)のメソッドテーブルごと書き換えてしまいます(実際に発生し、
アプリ全体のUI描画が壊れる重大な不具合を起こしました)。

これを避けるため、まず`class_addMethod`で対象クラス自身への新規追加を試み、追加できた場合は
それで完了、既にそのクラス自身がオーバーライド済みで追加できない場合のみ
`method_setImplementation`で直接差し替えます。

## バナー広告の非表示化

バナー広告Viewは表示トリガーとなるメソッド呼び出しがなく、window階層に追加された時点で
自動的に画面に見えるようになります。`didMoveToWindow`だけをフックしても、SDK側が自動リフレッシュ
のタイミングなどで非同期に`hidden`を書き戻してくることがある(AppLovin MAXの`MAAdView`で実際に
発生)ため、`setHidden:`も乗っ取って渡された値に関わらず常に`YES`を強制します。

`frame`を`CGRectZero`に直接書き換える案も試しましたが、Auto Layout制約下のView(InMobiの
`IMBanner`で実際に発生)では「frame変更→制約違反→再レイアウト要求→`layoutSubviews`再呼び出し→
SDK側がframeを書き戻す→……」という循環でメインスレッドがフリーズしたため撤廃しました。
`hidden`の強制だけで画面上には表示されなくなるので、`frame`はSDK/Auto Layoutの管理に委ねています。

`didMoveToWindow`+`setHidden:`の2点でもまだ不十分なケースがありました。`MAAdView`は
`setAlpha:`を独自オーバーライドしており、自動リフレッシュ時に`alpha`を明示的に1.0へ
書き戻すコードが副作用として`hidden`も`NO`に戻していると見て`setAlpha:`も乗っ取りましたが、
それでもバナーが消えないケースが残りました(後述の既知の制約を参照)。画面下部のViewツリーを
実際にダンプして特定したところ、`MAAdView`自身は正しく`hidden=1`になっているのに、
その**子ビュー**(SDKが追加する無名の`UIView`インスタンス)が`hidden=0`のまま残っており、
Unity統合特有の描画パス(推測)でUIKitの`hidden`を無視して表示され続けていました。`UIView`
クラス自体をフックするのは危険(継承元=`UIView`全体を壊す上記の既知のバグと同種)なので、
代わりに対象バナーコンテナの子孫を**特定インスタンス単位**で再帰的に`hidden=YES`にする
(`ABForceHiddenRecursive`)ようにしました。バナー系フックは全SDK共通で
`didMoveToWindow`/`setHidden:`/`layoutSubviews`/`setAlpha:`の4点セットにし、いずれも
自身だけでなく子孫全体に再帰的に`hidden`を強制します。

## バナー枠の折りたたみ

`hidden=YES`は描画を止めるだけで、レイアウト上の高さは消しません。そのため広告が消えても、
アプリが広告用に確保した余白は帯として残ります。

### 撤回した方式

以前「祖先を辿り、その祖先が唯一の子しか持たない限り再帰的に`hidden`を強制する」方式を
試しましたが、中間コンテナが一時的に子1つになる構造は広告以外でも頻繁にあり、画面下部の
ツールバー全体まで消えたため撤回しました。大きさも、余白が何によって作られているかも
見ていなかったことが原因です。この方式は再導入しないでください。

### 余白の作られ方

実アプリのバイナリ(ObjCメタデータ・逆アセンブル・storyboard)を調べたところ、余白は次の
2つで作られていました。どちらも祖先を隠すだけでは消えません。

- 親ViewControllerの`additionalSafeAreaInsets`にバナーの高さ(50pt)を加算する。広告枠の
  背後には、中身の無い全幅の背景Viewが**兄弟として**敷かれる(祖先を辿っても見つからない)。
  背景の高さは`viewWillLayoutSubviews`のたびに`safeAreaInsets.bottom`へ書き直されるため、
  高さ制約だけを0にしても元に戻る
- 広告枠自身の固定高さ制約

### 現在の方式(`ABCollapseBannerSlot`)

バナーがwindowに追加された後、レイアウト確定を待って最大3回だけ試します。次の条件を
すべて満たすものだけを「広告枠」とみなし、外れた場合は何もしません。

- 高さが30〜100ptで、画面端のセーフエリア分を除いてバナーと同じ高さの範囲にある
- ボタン、スクロール領域、テキスト入力、表示中のバー類、ジェスチャーを持つViewを含まない
- テーブルやコレクションの再利用セルの中ではない(隠したセルが本文に再利用されると消えるため)

枠と背景Viewを隠し、`additionalSafeAreaInsets`は**バナーの高さと0.5pt以内で一致する分だけ**
0に戻します。セーフエリアで予約されていない場合は、アプリが設定した固定高さ制約を0にします。

アプリによっては、全画面表示を閉じるなど画面が再表示されるたびに(`viewWillAppear`)同じ余白を
予約し直します。次に対応済みのバナーが来なければ畳み直す機会が無いため、セーフエリアを返した
画面では、隠した枠が隠れたままの間だけ、返したのと同じ量の再予約を受け付けません
(`ABKeepInsetsReleased`)。差し込むのはその画面の実クラスだけで、`UIViewController`全体や、
同じクラスの別インスタンスには影響しません。アプリが枠自体を再表示した場合は予約を通します。

実装上の注意点:

- 上記以外で、アプリが値を書き戻しても追いかけません。レイアウトのたびに上書きし合うとフリーズします
- UIKitが生成する`UIView-Encapsulated-Layout-Height`も`NSLayoutConstraint`そのもののクラスで
  現れます。書いても戻されるだけなので、`translatesAutoresizingMaskIntoConstraints`が`NO`の
  Viewだけを対象にします
- iOS 26以降の`UINavigationController`のViewには、空でもジェスチャーを持つ
  `_UIFloatingBarContainerView`が入ります。広告以外のUIと誤認しないよう除外します

### 残る制約

- 300x250などの大きい枠、再利用セル内の枠は対象外です
- 余白をframe計算で直接作っているアプリ、バナー自身の固有の高さ制約で枠が決まるアプリでは
  余白が残ります

### 広告が届かない枠は、アプリ別プラグインで扱う

広告情報の取得に失敗すると、SDKのViewが一つも作られないまま空の枠だけを残すアプリがあります。
本体には畳むきっかけが無く、寸法だけで推測すると別のUIを消すおそれがあるため、本体では扱いません。
広告枠のクラスを直接指定できるアプリ別プラグイン(`Plugins/`)が、受け口の`collapseSlot`を呼びます。

本体は`LCABGetPluginAPI`を公開し、初期化後に`LCABPluginAPIReady`通知を出します。プラグインは
関数が見つかればすぐ、無ければ通知を待って始まるため、読み込み順はどちらでも構いません。
`Tests/run_pixiv_plugin_tests.sh`は両方を別々のdylibとして読み込み、順序の入れ替え、本体なし、
対象外アプリの4通りを確認します。

### 一覧(UITableView)に差し込まれた広告の行

広告が一覧の1行になっている場合、セルを隠しても行の高さが余白として残ります。`LCAB-pixiv.dylib`は、
一覧画面に共通の親クラスへ`tableView:heightForRowAtIndexPath:`と`tableView:cellForRowAtIndexPath:`を
差し込み、広告の行の高さを0にします。同じ広告が複数の画面で使われるため親クラスで扱いますが、
対象は広告専用のセルが使われた行だけなので、広告の無い画面には影響しません。

- 高さはセルより先に計算されるので、その時点では広告の行を見分けられません。高さの値で推測すると
  同じ高さの本文を消すおそれがあるため、広告専用のセルが作られてから、その行だけを計算し直します
- 上に行が増えると、セルは作り直されずに位置だけが変わります。高さの計算し直しを合図に、毎回
  セルの現在位置を確かめます
- 広告は一定の行数ごとに繰り返し入るため、読み込みが進むたびに増えます。行ごとに記録します
- 照合に使う高さは、アプリのメソッドが返す値です。表の座標から求めた高さには端数の誤差が出るため、
  396.33ptのような行では一致しません
- 同じ位置に広告以外の行が来た場合は、記録を捨てて元の高さに戻します
- アプリの更新途中に計算し直すと行数の不一致で例外になるため、行数が一致しているときだけ行います

作品ページの自社広告(1行)は、実機で消えたことを利用者が確認しました。一覧に繰り返し入る広告の行も、
実機で約4分使用して枠が出ず、表示の崩れも無いことを利用者が確認しました。これらの広告の取得自体は、アプリ側でこれまでどおり行われます。

### 作品の間に1マスだけ入る広告は、一覧の計算から外す

格子状の一覧に1マスだけ入る広告は、隠すと穴が残り、行ごと畳むと隣の作品まで消えます。pixivの一覧は
`Legacy.AdCollectionTableViewSectionModel`が「`adStartingIndex`件目の後から`itemsPerAd`件ごと」
(どちらも20)に広告を差し込み、マスの数・並び・タップ先をこの2つの値から計算しています。

`LCAB-pixiv.dylib`は、このクラスの初期化直後に`adStartingIndex`を届かない大きさへ変えます。広告の
無い一覧をアプリ自身が計算するため、後ろの作品をプラグインがずらす必要はありません。

- Swiftの初期化は直接フックできないため、初期化の最後に行う`addObserver:selector:name:object:`を
  合図にします。一覧の件数が計算される前なので、途中で行数が食い違うこともありません
- 変数は名前で探し、値が1〜1000の範囲に無ければ何もしません。アプリの更新で意味が変わった場合に
  別の値を壊さないためです
- 広告のマスが作られないので、その広告の読み込みも行われません。本体では行わない扱いで、
  プラグインに限って認めています。会員状態の判定は変更しません

実機で数十件の作品を表示して、広告のマスが出ないことを利用者が確認しました。ログにも
`grid ads start=20 -> removed`があり、約2分・24回の記録に広告のマスは一度も現れていません。

### 広告が届く前の枠と、AdGeneration(ADG)

枠を畳むきっかけは対応済みバナーがwindowに追加されることなので、広告が届く前や、届いた広告が
未対応SDKのものだった場合は、枠がそのまま残ります。同じアプリの同じ枠でも、サーバーの指定に
より毎回違うSDKの広告が入ることがあります。1台で成功しても、別の端末では別の経路を通ります。

ADG 2.43.0は`ADGManagerViewController`のViewをアプリのコンテナに追加し、広告の受信後に
その中へ`ADGSwift.ADGAdWebView`を追加します。Amazonの入札(TAM)を先に行う構成では、応答まで
ページは空のままです。Web広告の本体と、ネイティブ型バナーの外側のView(`InADGNativeAdTemplateBannerView`)を
NO_REMOVE版でフックします。実機では、同じ枠がADGのネイティブ型 → AppLovin → ADGのWeb広告と
切り替わり、各広告へのフックが発火したことをログで確認しました。ただしプラグインで枠ごと隠した状態
での記録なので、本体だけで枠まで畳めることの確認はSimulatorのみです。

### 確認範囲

- 実機: AppLovin MAXのバナーをStackView内の`UIControl`で囲み、`additionalSafeAreaInsets`で
  50ptを予約する実アプリで、枠が消え、タブ移動後も復活せず、他のUIにも影響がないことを
  利用者が確認しました。ログにも`collapse`と`release`が記録されています
- 同じアプリを約2分間表示し続けた場合と、作品の全画面表示を何度か開閉した場合も、枠は
  畳まれたままでした。どちらのログにも、広告の再読み込みは記録されていません
- Simulatorのみ: 画面の再表示後も余白が戻らないこと、背景Viewが兄弟の構造、固定高さ制約の枠、広告の切り替わり後の再折りたたみ、
  iPad(`Tests/BannerSlotTests.m`)
- 実機: `LCAB-pixiv.dylib`を併用した3回の起動(各約2分)で、広告が届く前に枠が畳まれ、全71回の
  記録で隠れたままでした
- ログの`[SLOT]`行で、何を畳んだか・なぜ見送ったかを確認できます

## delegate引数が計測・中継レイヤーを経由するケース

リワード報酬の通知先として渡ってくる`delegate`引数が、ゲーム自身の実装ではなく、
メディエーションSDKが用意する**計測・中継用のラッパーオブジェクト**であることがあります
(Godus: Unity Ads本体のレガシー静的API`show:placementId:options:showDelegate:`の
`showDelegate`引数が、実際にはironSourceのAdQuality計測レイヤー`SMLDelegate`
(`ISAdQualityAdDelegate`のサブクラス)だった)。このラッパーは`respondsToSelector:`に
YESと答え、呼び出し自体も成功しますが、内部で追加の状態検証(広告のライフサイクル管理、
在庫の実在性チェック等)を行っていることがあり、単純にプロトコルメソッドを呼ぶだけでは
効果が出ないことがあります。

このケースでは、`respondsToSelector:`の結果だけで判断せず、delegateの実クラス名・
クラス階層(`class_getSuperclass`を辿る)・ivar一覧(`class_copyIvarList`+
`ivar_getTypeEncoding`+`object_getIvar`)を診断ログに出して、本物のdelegateを別のivarとして
保持していないか確認するのが有効でした。Godusでは`SMLDelegate`のivar`_strongDelegate`が
実際のメディエーションアダプタ本体(`ISUnityAdsRewardedVideoDelegate`)への参照を保持して
おり、そちらに直接`unityAdsAdLoaded:`(ロード完了)→`unityAdsShowStart:`(表示開始)→
`unityAdsShowComplete:withFinishState:`(表示完了)の順で通知することで報酬付与に成功しました。
また、報酬付与系のコールバックはSDKによっては「ロード完了→表示開始→表示完了」という
ライフサイクル順序を内部で検証していることがあるため、表示完了だけでなくロード完了の通知も
先に送っておくと通りやすいです。enumの正確な値(`finishState`等)に確証が持てない場合は、
候補値を複数(0/1/2等)順に送ってしまうのも実用上有効です。

## `removeFromSuperview`の遅延クラッシュ

バナー非表示化フックの最終手段として`removeFromSuperview`でView階層から切り離す実装
(前述)が、Snowの実機で新種のクラッシュを引き起こしました。GFPネイティブ広告の
`FADCustomLayoutBaseView`と、兄弟でも祖先関係でもない別View(`FADAdViewCustomLayout`)の
`centerX`を結ぶAuto Layout制約が外部で張られており、`removeFromSuperview`でView階層から
切り離すと、その制約が「共通の祖先を持たない」不正な状態のまま残りました。

クラッシュ(`NSInternalInconsistencyException`: "because they have no common ancestor")は
`removeFromSuperview`を呼んだその場では起きず、**次のUIKitレイアウトサイクル**
(`UpdateCycle`→`QuartzCore`→`UIKitCore`、コールスタック上は完全に別の非同期タイミング)で、
その残存制約が再評価された際に発生しました。そのため、`removeFromSuperview`の呼び出し自体を
`@try`/`@catch`で囲んでも(実際に試しました)クラッシュを防げませんでした
(例外の発生元が呼び出し元のスタックの外にあるため)。

これは`removeFromSuperview`がView階層からの切り離しのみを行い、そのViewを参照する
「外部から明示的に保持されたNSLayoutConstraintインスタンス」までは自動的に非アクティブ化
しないために起こります。対策として、クラッシュリスクのあるクラス向けに`removeFromSuperview`
自体をスキップする専用バリアント(`AB_DEFINE_HIDE_BANNER_HOOK_SET_NO_REMOVE`)を用意し、
`hidden`化のみに留めるようにしました。

## リワード広告の報酬付与とMAAdのキャプチャ

リワード広告のshowをブロックした後、広告を見た体でSDK側のdelegateに成功を通知することで
ゲーム側の処理を続行させています。AppLovin MAXについては、delegateの実装(公式Unity Pluginの
`MAUnityAdManager`、ソースはGitHubで公開)が`ad.adUnitIdentifier`等をNSDictionaryリテラルに
直接詰めるため、`ad`引数にnilや偽装オブジェクトを渡すとクラッシュしうることが判明しました。
そのため`didLoadAd:`を横取りして実際にロードされた本物の`MAAd`インスタンスをフォーマット別
(interstitial/rewarded/appOpen)にキャプチャしておき、show断念時にそれを使い回しています。

## AppLovin MAXメディエーション: delegateがSDK公式プロトコルに従わないケース

AppLovin MAXは複数の広告ネットワーク(Pangle、Unity Ads、Moloco等)を単一のAPI
(`MARewardedAd`)の裏で切り替えるメディエーションプラットフォームです。各ネットワークの
実SDK(`PAGRewardedAd`、`UADSRewardedAd`、`MolocoSDK.PublisherFullscreenAd`等)を
直接フックする実装は、**そのSDKがアプリから直接(スタンドアロンで)使われている場合**には
機能しますが、**MAXのメディエーションアダプタ経由で使われている場合**は、delegateの実体が
各SDK公式ドキュメント通りのプロトコルを実装しない、AppLovin自前のブリッジクラス
(`ALByteDanceRewardedVideoAdDelegate`、`ALUnityAdsRewardedDelegate`、
`AppLovinMediationMolocoAdapter.MolocoRewardedAdapterDelegate`等、クラス名が`AL`
プレフィックスまたは`AppLovin`を含む)になっていることが実機で判明しました。

この場合に厄介なのは、単に「偽装通知が効かず報酬が付かない」だけでなく、**show自体を
完全ブロックしたまま偽装delegate通知も失敗する(delegateが想定のセレクタに応答しない)と、
広告が一切表示されないままゲーム側が広告完了コールバックを待ち続け、UIがフリーズする**
ケースがあることです(tokyo.plott.tes: Molocoメディエーションで実機確認。BGMは鳴り続ける
が操作不能になる症状)。

対策として、各SDKのshowフック内でdelegateの実クラス名を調べ、AppLovinのブリッジクラスと
判定できた場合はブロックせず元の実装(`ABSwizzleInstanceMethodKeepingOriginal`で保持した
original IMP)に任せてパススルーし、広告自体は実際に表示させます。その上で、MAX公式の
Unity Pluginが実装する`MAUnityAdManager.didDisplayAd:`(ネットワークを問わず、MAXが
「広告ViewControllerの表示を認識した」タイミングで必ず呼ばれる)をフックし、そこから後述の
自動クローズ・報酬強制ロジックに処理を委ねます。判定ロジックは次の通りシンプルです。

```objc
static BOOL ABDelegateLooksLikeMAXBridge(id delegate) {
    NSString *className = NSStringFromClass([delegate class]);
    return [className hasPrefix:@"AL"] || [className rangeOfString:@"AppLovin"].location != NSNotFound;
}
```

delegateがアプリ自身の実装(スタンドアロンSDK利用)の場合はこの判定がNOになるため、
従来通りのブロック+偽装delegate通知にフォールバックします。

## リワード広告の自動クローズと報酬強制(MARewardedAd/MAX共通)

`MARewardedAd`のshow系APIをブロックして偽装delegate通知する従来方式は、tokyo.plott.tesの
実機検証で「広告の取得に失敗しました」という表示とともに失敗することが判明しました。
`ALMediatedFullscreenAd`が持つ`adViewControllerObserverDelaySeconds`等のプロパティから、
MAX SDKはshow呼び出し後に「実際に広告ViewControllerが画面に現れたか」を別タイマーで監視して
おり、show自体を完全にブロックするとこの監視に引っかかると見ています。

そのため`MARewardedAd`のshow系APIは**ブロックせずパススルー**し、`MAUnityAdManager.
didDisplayAd:`が発火した直後(0.6秒後)に、画面最前面のpresentされたViewControllerを探して
自動的に閉じる方式に切り替えました。閉じる際の具体的な報酬成立手段は、広告のクリエイティブ
種別によって異なります。

### 動画広告(`ALBaseVideoViewController`系)

実機のクラス構造ダンプで、SDK自身が「完全視聴」を表すフラグ群(`wasPlayedToEnd`/
`adViewFullyWatched`/`treatAdAsFullyWatched`)と、それらをもとに実際に報酬報告処理を
起動する`-scheduleReportRewardTaskIfNeeded`を発見しました。単に`handleCloseButton`を
呼ぶ、あるいは`dismissViewControllerAnimated:`で強制的に閉じるだけでは「早期スキップ」と
みなされ報酬が付与されませんでしたが、これらのフラグを強制しつつ
`scheduleReportRewardTaskIfNeeded`を直接呼ぶことで報酬付与に成功しました(実機で安定して
再現)。

`-avPlayer`プロパティ経由で本物の`AVPlayer`に直接アクセスし、動画終端近くまでシークして
再生を再開させることでSDK自身の正規の終了検知を自然に発火させる案も試しましたが、
tokyo.plott.tesの広告は実際にはHTML/MRAIDテンプレート内の`<video>`タグをWKWebViewが
再生する形式で、`avPlayer`は毎回`nil`だったため機能しませんでした(動画広告でも
クリエイティブの配信形式によって`avPlayer`が使えるとは限らない)。現在はこのAVPlayerシークは
「使えれば使う」追加施策として残しつつ、主力は上記のフラグ強制+`scheduleReportRewardTaskIfNeeded`
直接呼び出しです。

`scheduleReportRewardTaskIfNeeded`が内部でタイマー(`reportRewardTimer`)を使っている
可能性を考慮し、即座に閉じず2.5秒待ってから`handleCloseButton`/`dismissViewControllerAnimated:`
で閉じます。早すぎるcloseは`ALMediatedFullscreenAd`側の`cancelRewardTask`(ivarとして存在を
確認済み)を誘発し、せっかく起動した報酬報告を取り消してしまう懸念があるためです。

### プレイアブル広告(`UnityAds.WebViewContainerViewController`)

プレイアブル広告のViewController自体はメソッド8個だけの薄いコンテナで、上記のような
自前の報酬報告メソッドを一切持ちません。実機のクラス一覧スキャン(`objc_getClassList`で
特定キーワードを含む全クラスを列挙)から、AppLovin MAX自前のUnity Adsメディエーション
アダプタ用delegateクラス`ALUnityAdsRewardedDelegate`を発見しました。これは
`-showDidStart:`/`-showDidClick:`/`-showDidReceiveReward:`/`-showDidComplete:with:`/
`-showDidFail:error:`という、Unity Ads SDKからの通知を受けてMAX公式のアダプタ用delegate
プロトコル(`MARewardedAdapterDelegate`、ivar`_delegate`)へ転送する独自の内部メソッド群を
持っています。

このインスタンスを直接操作できれば、Unity Ads SDKの実際の視聴完了を待たずに報酬を
成立させられます。生きたインスタンスを捕まえるため、初期化メソッド
`-initWithParentAdapter:andNotify:`を`ABSwizzleInstanceMethodKeepingOriginal`で
フックし(このメソッドはshow呼び出しより前、リスナーのセットアップ段階で実行されるため、
`didDisplayAd:`発火後に初めてフックしても遅い。起動時の通常インストールパスで事前に
仕込んでおく必要がある)、生成された`self`を静的変数に保持しておきます。広告が表示された
タイミングで、このインスタンスへ`showDidStart:`→`showDidReceiveReward:`→
`showDidComplete:with:`の順で直接送信することで報酬付与に成功しました
(`showDidClick:`は実際にクリックしていないのに広告ネットワーク側のクリック計測を汚すため
意図的に送っていません)。

これらのメソッドの引数の実際の型(オブジェクトなのかプリミティブなのか)はドキュメント化
されていないため、`objc_msgSend`への単純なキャストでは安全に呼べません。代わりに
`methodSignatureForSelector:`で実行時に取得した型エンコーディングに従い、オブジェクト型の
引数には`nil`、それ以外のプリミティブ型には0をバイト幅を確認した上で埋める汎用ヘルパー
(`ABCallSelectorWithZeroFilledArgs`)を使って安全に呼び出しています。8バイトを超える型
(構造体等)が来た場合はゼロ埋め用バッファを超えて読み取られる危険があるため、呼び出し
自体を中止するガードも入れています。これはドキュメント化されていないSDK内部APIを
実機のメソッド一覧ダンプだけを頼りに安全に叩くための汎用パターンとして、他のSDKの
同様の調査にも応用できます。

## 診断ログとView階層ダンプ

`ABDebugLog`がフックのインストール成否・実際に発火したフック・リワード付与時のdelegate通知
結果をファイルログに記録します。未知の広告SDKやSDKバージョン差異による対応漏れを調査する際に、
静的解析だけで手探りするよりも問題の切り分けが速くなります。ログはプロセス起動のたびに
上書きされるため、常に直近1回分の起動ログのみが残ります(以前は追記方式で複数起動分の
ログが混ざり、調査を混乱させていました)。

実装上の注意点として、`ABDebugLog`は当初「1行出力するたびにファイルをopen/seek/write/close
する」実装になっており、診断用のクラスダンプ機能(後述、600個超のクラス名を1行ずつ出力)と
組み合わさると、メインスレッドを長時間ブロックして起動ウォッチドッグにkillされる重大な
クラッシュを引き起こしました(Godus)。プロセス起動時に一度だけファイルハンドルを作成して
使い回す方式に変更して解決しています。ログ出力のような一見軽い処理でも、大量出力する
経路がある場合はI/Oコストを見積もる必要があります。

View階層ダンプ機能(`ABDumpVisibleBottomViews`)は、画面下部のView階層を`hidden`状態を
無視して出力するデバッグ用の仕組みです。「Objective-Cランタイム上は完全に非表示・切り離し
済みなのに画面には見え続ける」という症状の切り分けに使います。アプリによっては広告が
出るタイミングが起動直後ではなく、特定の画面遷移後(数十秒〜数分後)になることがあるため、
監視期間は決め打ちせず、症状に応じて調整が必要です(実際に30秒→2分に延長したケースがあります)。

## 未知の広告SDKの発見方法

対応済みのSDKを全てフックしても広告が消えない場合、`ABInstallThirdPartyAdHooks`内の
`ABLogSuspiciousAdClasses`が使う診断用キーワードリスト(`Interstitial`/`Rewarded`/`GFP`等)に
一致するクラス名を実行時に列挙してログへ出力する仕組みが有効です。キーワードは2026-11に拡充し、汎用フォーマット語(`Splash`/`AppOpen`/`NativeAd`/`Fullscreen`)に加えて、中国系(穿山甲国内版`BUAd`・优量汇`GDT`・Mintegral`MTG`等)、日本系(アドフリくん・i-mobile・maio・Zucks・AMoAd等)、英語圏(AdColony・Fyber・Tapjoy・Amazon APS等)のSDKブランド名・接頭辞も拾うようにしました。ただし、キーワードに
含まれない命名のSDKは最初は見えません。実際にSnowでは"FAD"という未知のプレフィックスの
クラスが最初は一切見えておらず、VIEWDUMPで偶然「iマーク本体」に対応するクラス名
(`FADInformationIconView`)を発見してから、キーワードリストに`FAD`を追加して初めて
全容(`FADCustomLayoutBaseView`等の階層)が判明しました。

有力な手がかりとしては次のようなものがあります。

- 広告に表示される「なぜこの広告が出るか」を説明するアイコン(いわゆるAdChoices/iマーク)の
  リンク先URL。SnowではこれがLINEの広告最適化規約ページ(`terms.line.me`)だったことから、
  正体がNAVER/LINE系列の自社広告プラットフォーム「GFP」だと判明しました。
- View階層ダンプで見えるクラス名のプレフィックス・命名パターン。アプリ自身が実装した薄い
  ラッパークラス(Snowの`YRInterstitialPopupGFPAd`のような命名)は、内部で本命のSDKクラスへの
  参照を持っていることが多く、そのプロパティ型(`class_copyPropertyList`+
  `property_getAttributes`)を調べると正しいクラス名が分かります。
- クラスが見つかっても正しいメソッド名が分からない場合、`class_copyMethodList`で
  インスタンスメソッド・クラスメソッドの全一覧を診断ログにダンプするのが確実です
  (推測を重ねるより、実機で確認したメソッド名を直接使う方が速く正確でした)。

## 未解決の既知の制約

### StoneGrassのMAAdViewバナー

StoneGrass(Unity統合アプリ)の`MAAdView`バナー1件は、上記の再帰的hiddenを
`view.layer.hidden`/`view.layer.opacity=0`というCALayerレベルの直接操作にまで広げても、
さらに`didMoveToWindow`時に対象View自体を`removeFromSuperview`でView階層から完全に
切り離しても、なお画面にバナーが表示され続けました。View階層ダンプ上は完全に非表示・
切り離し済みであることを確認しているため、これはコード上のバグではなく、LiveContainerの
描画パイプライン(Unity統合特有の可能性が高い)に起因する、Objective-Cランタイム層の対策では
手が届かない制約と判断しています。同様の症状に遭遇した場合は、まずView階層ダンプで
`hidden`状態を確認し、「View階層上は正しく非表示なのに画面に見える」場合はこの既知の
制約に該当する可能性があります。

### バナー枠(帯)が残る場合

「バナー枠の折りたたみ」の「残る制約」を参照してください。Snowで確認していた帯が新方式で
畳まれるかは未確認です。

## ソースからのビルド

```bash
export THEOS=~/.theos
make
```

成果物は`.theos/obj/debug/LCAdBlocker.dylib`。リリースビルドは`make FINALPACKAGE=1`。

## Unity Adsのoptions省略show入口

2048 (`com.ketchapp.2048` v4.0.8) のIPAに含まれるUnityFrameworkのObjective-C
メタデータで、`_TtC8UnityAds8UnityAds` のクラスメソッド
`show:placementId:showDelegate:` (型 `v40@0:8@16@24@32`) を確認しました。
既存のoptions付き入口とは別に、この入口も存在確認付きでフックします。
Swift内部からの委譲が別のObjective-C入口を通るとは限らないためです。

表示を止め、メインキューへ非同期で `unityAdsShowStart:` →
`unityAdsShowComplete:withFinishState:` (completed = 2) を一度ずつ通知します。
placementIdを保持し、nil/未実装delegateはスキップします。既存のoptions付き経路の
互換処理は変更せず、新経路ではロード完了やクリックの通知、複数の完了状態の試行はしません。
アプリ固有の分岐、通信・初期化・ロードへの介入、汎用WebViewの非表示化は追加していません。

添付ログはプレイアブルの表示を示しますが、この入口の実際の呼出しとブロック後の
ゲーム進行は実機で再確認が必要です。回帰ハーネスと確認手順は
[Tests/README.md](../Tests/README.md) を参照してください。

## ironSource / LevelPlay経由のUnity Adsと新バナー

2048 v4.0.8の追試ログでは、UnityAdsクラスメソッドのフックはOKでもBLOCKEDがなく、
プレイアブルが表示されました。したがって前項の入口の追加だけでは不十分です。
IPAのUnityFrameworkに含まれる以下のObjective-Cメタデータを確認しました。

- `ISUnityAdsAdapter` の `showInterstitialWithViewController:adapterConfig:delegate:`
  (`v40@0:8@16@24@32`)
- `ISInterstitialAdapterDelegate` の引数なしメソッド
  `adapterInterstitialDidOpen` / `adapterInterstitialDidShow` / `adapterInterstitialDidClose`
- `LPMBannerAdView` (追試ログでもhidden=0、子ビューありの状態を確認)

UnityAds本体のObjC入口を通らない表示にも対応するため、アダプタの上記表示メソッドを
フックし、メインキューでopen→show→closeを一度ずつ通知します。ロード・クリック・報酬の
通知は追加せず、リワードの表示APIも変更しません。このアダプタ入口の発火とゲーム再開画面への遷移は、
後述の最終実機確認で確認できました。他の配信経路・内部状態全般の検証ではありません。

新バナーには既存のdidMoveToWindow/setHidden:/layoutSubviews/setAlpha:フックを使用し、
自身と子孫を非表示にします。外部Auto Layout制約との衝突を避けるためNO_REMOVE版を使い、
親・兄弟の変更やframeの変更はしません。広告枠だけが残る既知の制約は引き続きあります。
通信・初期化・ロード、アプリ固有クラス、汎用WKWebViewの実装には触れていません。

### Unity Ads Swift実クラス名の取りこぼし

3回目のログでは、バナーのBLOCKEDは発火する一方、UnityAds静的APIと
ISUnityAdsAdapterのshowは発火していませんでした。また、既存の
`UADSInterstitialAd.show:delegate:`はNGのままです。IPAのクラスリストを再確認すると、
実際は `_TtC8UnityAds18UADSInterstitialAd` (`show:delegate:` / `v32@0:8@16@24`)
として登録されていました。従来の非マングル名とは独立して、この名前にもフックを追加します。

delegateのプロトコルは `UADSInterstitialShowDelegate` で、旧静的APIの
`unityAdsShowStart:`ではなく `showDidStart:` / `showDidComplete:with:` です。
メインキューで広告自身を渡して開始→終了を一度ずつ通知します。完了引数は既存の
Unity通知と同じ整数2を使用します。IPA内の `ISUADSInterstitialShowDelegate` の
逆アセンブルでは、第1引数は使われず、状態はログ出力だけに使われ、終了処理は
状態によらず実行されることを確認しました。他のdelegateの状態解釈は実機確認が必要です。

この修正ではSwiftリワードクラスに同じフックを拡大しません。初期化・ロード・通信、
バナーや汎用WebViewの処理にも変更はありません。クラス名とABIの静的確認はできましたが、
実際のBLOCKED発火と複数回のゲーム進行は新ビルドで確認する必要があります。


### 実機確認結果：2048 v4.0.8

最終ログ `lcadblocker-4.log` と利用者の報告により、今回の対応は完了とします。
利用者は「広告は表示されず、そのままゲーム再開画面に行った」「バナー表示もなし」と
確認しています。ログ上の根拠は次のとおりです。

- 10:09:47.011: `[BLOCKED] ISUnityAdsAdapter showInterstitialWithViewController:adapterConfig:delegate:`
- 10:09:47.030: `ISInterstitialAdapterBridge` に
  `adapterInterstitialDidOpen` → `adapterInterstitialDidShow` → `adapterInterstitialDidClose`
  の順で `[CALLBACK]` が記録されています。
- `LPMBannerAdView` は `[BLOCKED]` が発火し、`setHidden:NO` の要求後も
  VIEWDUMPでhidden=1・alpha=0を維持しています。
- `_TtC8UnityAds18UADSInterstitialAd.show:delegate:` の登録はOKですが、このログには
  そのBLOCKEDはありません。今回の成功をSwift実クラス側のフック発火の証拠とはしません。
  以前のログでアダプタが未発火だった理由も、この結果だけでは断定できません。

前節までの未確認事項は調査時点の履歴です。今回確認できたのはゲームオーバー時の
広告抑止・再開画面への遷移・下部バナー非表示であり、複数回連続のゲームオーバー、
他のメディエーション経路やリワード全般の動作、Swift入口の発火は別途確認対象です。
Simulator用mockハーネスは実機確認とは別で、この開発環境では未実行です。
実装・ビルド設定への追加変更はなく、本更新は確認結果の文書化のみです。

## AdMobリワードの表示・終了通知

全Tweak無効時には動作する報酬操作について、有効時の失敗直後のログ末尾に
`GADRewardedAd.presentFromRootViewController:userDidEarnRewardHandler:` のBLOCKEDを確認しました。
従来は報酬ハンドラだけを同期呼出ししており、メディエーション側に表示・終了が伝わらない
可能性がありました。取得失敗という画面表示だけで通信障害とは判断しません。

`fullScreenContentDelegate` を取得し、メインキューで非同期に
`adWillPresentFullScreenContent:` → 報酬ハンドラ →
`adWillDismissFullScreenContent:` → `adDidDismissFullScreenContent:` を通知します。
広告自身を引数に渡し、未実装の任意メソッド・nilはスキップします。クリック・インプレッション・
ロード成功は捏造しません。初期化・ロード・通信・他SDKの表示処理は変更しません。

セレクタは[GoogleのGADFullScreenContentDelegate仕様](https://developers.google.com/admob/ios/api/reference/Protocols/GADFullScreenContentDelegate)
に基づきます。will-dismissは非推奨ですが、旧SDKの互換用に存在する場合のみ通知します。
これは状態通知の欠落に対する修正であり、今回の症状の解消・報酬付与・再試行は実機で要確認です。

## AdMobバナーの階層維持

Tweak無効時には起動できるケースで、起動クラッシュ直前のLCABログが
`GADBannerView didMoveToWindow` → `setHidden:YES` → 再度の`didMoveToWindow`
で終わっていました。従来のフックは表示通知中に `removeFromSuperview` を呼ぶため、
この並びはLCAB自身の切り離しでも発生します。例外情報がないためクラッシュ原因の確定では
ありませんが、SDKのビュー所有権・外部制約と衝突するリスクを避け、AdMobも既存の
NO_REMOVE版へ切り替えます。

自身と子孫のhidden/layer opacity、hidden/alphaの書戻し抑止は維持します。
親・兄弟やframeは変更せず、通常のSDK/アプリ側の追加・削除は妨げません。
通信・ロード・全画面広告・報酬通知に変更はありません。空白枠が残る可能性はあります。
この起動クラッシュの解消は実機未確認です。再発時は同じ起動の `.ips` を取得し、
例外・クラッシュスレッド・スタックを確認してください。最終ログだけで原因を断定しません。

### 起動クラッシュの解析データによる照合

後から提供された `.ips` は、起動・終了時刻が先のLCABログと一致し、ロード済みイメージに
対象実行ファイルとLCABを含んでいました。ホストのプロセス名がLiveContainerでも、
ゲストアプリの起動クラッシュである可能性を除外しないでください。

例外は `EXC_CRASH / SIGABRT` で、`lastExceptionBacktrace` には
`objc_exception_throw` → CoreAutoLayoutの
`+[NSLayoutConstraint _addOrRemoveConstraints:activate:]` と、メインキュー上の
アプリバイナリ内の未シンボル化フレームが記録されています。これは制約変更中の例外を
示し、バナー階層維持の安全策と整合します。ただし例外理由文がなく、アプリ内フレームの
シンボルも未確認のため、「共通祖先がない制約」等の具体的な例外やLCABの直接呼出しは
確定していません。LCABが例外スタックに現れなくても、先行するビュー変更の影響は
否定できません。

追加のシンボル化では `.ips` のusedImagesにあるUUIDと、解析バイナリのLC_UUIDを
照合し、ASLR適用後の絶対アドレスではなくimageOffsetを用います。この解析データは
前回の実行に対応するため、それ自体をNO_REMOVE修正後の再発証拠とは扱いません。
修正後の起動結果を確認し、再発する場合は新しいログと同じ実行の `.ips` を取得します。

## AdMob起動時広告の表示入口

バナー階層維持後に起動可能となっても、全画面の `GADWebAdView` が残るログがありました。
バナーはhidden=1・alpha=0で、既存の全画面showフックにBLOCKEDはありません。
`GADWebAdView` は複数フォーマットの描画に使われるため、この名前だけで広告形式は断定しません。

未対応だった `GADAppOpenAd.presentFromRootViewController:` を、
[Googleの公開仕様](https://developers.google.com/admob/ios/api/reference/Classes/GADAppOpenAd)
に基づいて追加します。実行時にクラス・メソッドの存在を確認し、表示を止め、
`fullScreenContentDelegate` にメインキューで非同期にwill-present→will-dismiss→did-dismissを
一度ずつ通知します。広告自身を渡し、任意メソッド未実装はスキップします。報酬・クリック・
インプレッションは通知しません。通信・初期化・ロード・バナー・他の全画面入口は変更しません。

追試ログ `lcadblocker-9.log` では、この入口のINSTALL成功とBLOCKED発火を確認しました。
`fullScreenContentDelegate` の `RootViewController` はwill-present/will-dismissを実装せず、
`adDidDismissFullScreenContent:` のみ実装しており、その呼出しが記録されています。
利用者からも「広告は出なくなった」と確認を得ました。これにより今回の表示入口の特定と
広告抑止を確認できました。再フォアグラウンドや複数回連続の動作はこの報告だけでは
確認済みとしません。汎用WebViewの非表示や画面の無条件dismissは行っていません。

## MAXの非Unityリワードdelegate

AppLovinのリワードが残るログでは、MARewardedAdのshow各入口はPASSTHROUGHでしたが、
自動終了予約がありませんでした。既存の表示通知フックはMAUnityAdManager限定であり、
ネイティブ側delegateでは実際のdidDisplayAdを受け取れない可能性があります。

各MARewardedAdのshow直前に実際のdelegateを取得し、存在するdidDisplayAd:だけを動的に
ラップします。アプリ名やクラス名を固定せず、元IMPをクラスごとのblockへ保持します。
元通知は維持し、そのインスタンスでshow待機中かつMAAd.formatがREWARDEDの場合のみ、
既存の報酬完了・シーク・終了処理を予約します。待機状態は一度消費し、同じdelegateクラスの
非対象インスタンスや他フォーマットの通知では予約しません。Unity経路は既存処理を維持します。

遅延実行時は、既知の広告SDKプレフィックスを持つ提示中VCだけを処理し、不明なVCは
診断ログを残してスキップします。showは引き続き通すため数秒表示されることがあります。
通信・初期化・ロード・バナーは変更しません。実際の自動終了と新規アイテムの報酬付与は
実機未確認です。delegate差替えがshow後に起こるSDK等では再調査が必要です。

## Mintegralリワードと、Unity Ads(MAX経由)の完了通知タイミング

MAXメディエーションのリワードで、配信ネットワークによって「広告が最後まで流れる」
場合と「再生失敗」になる場合が混在するログを確認しました。切り分け結果は次の通りです。

- **Mintegral配信時**: 表示VCは`MTGVideoBaseViewController`で、自動クローズの既知
  プレフィックスに`MTG`が無かったため`skipping unrecognized presented controller`で
  素通りし、最後まで再生されていました。AppLovin公式アダプタの公開ソースでは、
  `ALMintegralMediationAdapterRewardedDelegate`が
  `onVideoAdDismissed:unitId:withConverted:withRewardInfo:`の`converted`を
  `grantedReward`に保存し、`onVideoAdDidClosed:unitId:`で`grantedReward`がYESの
  場合だけ`didRewardUserWithReward:`を送ります。早期dismissでは`converted=NO`で
  上書きされるため、単にVCを閉じるだけでは報酬が付きません。対策として`MTG`を
  既知プレフィックスに追加し、上記delegateメソッドを横取りして`converted`を常に
  YESに強制します。あわせて、アプリがMintegralを直接使う場合の表示入口
  (`MTGRewardAdManager` / `MTGBidRewardAdManager`の
  `showVideoWithPlacementId:unitId:withRewardId:userId:delegate:viewController:`)も
  MAXブリッジデリゲートで分岐し、直接利用時はブロックして
  `onVideoAdShowSuccess:`→`onVideoPlayCompleted:`→
  `onVideoAdDismissed:...withConverted:YES`→`onVideoAdDidClosed:`を順に通知します。
- **Unity Ads配信時**: レガシー静的APIのshowをブロックし、MAXアダプタdelegateへ
  開始・完了を偽通知していましたが、完了通知を表示登録(`didDisplayAd:`)の後まで
  遅らせてもゲーム側で再生失敗扱いになることを実機で確認しました。表示自体を
  止める方式がこの経路では成立しないため、delegateがMAXブリッジ(`AL`
  プレフィックス等)の場合は表示をパススルーして実表示させ、自動クローズで閉じます。
  早期dismissではSDKが完了状態「スキップ」で通知してくるため、アダプタdelegateの
  `unityAdsShowComplete:withFinishState:`(旧プロトコル)と`showDidComplete:with:`
  (新プロトコル)を横取りして状態を常に「完了」に強制します。新APIの
  `UADSRewardedAd`もMAXブリッジ経由ではパススルーし、直接利用では従来通り
  ブロックして`showDidReceiveReward:`と`showDidComplete:with:`を送ります。

実機確認で、Unity Adsの表示VCはObjCブリッジ名`UADSViewController`であり、
`UnityAds.`接頭辞では未知VCとして素通りすることが分かりました。既知プレフィックスに
`UADS`を追加しています。またMintegralは自動クローズの外部dismissではアダプタdelegateへ
`onVideoAdDismissed:...`が来ず、終了通知が届かないままゲームUIがフリーズするケースを
確認したため、閉じた後に通知が来ていなければこちらから
`onVideoAdDismissed:...withConverted:YES`と`onVideoAdDidClosed:unitId:`を送る保険を
追加しました。

未知の提示中VCについては、閉じずにクラス構造(メソッド/プロパティ/ivar)を1回だけ
ダンプするよう診断を追加しました。Simulatorハーネス
(`Tests/MintegralRewardedTests.m`)で、Unity MAXブリッジのパススルーと完了状態強制、
Unity直接利用のブロック、Mintegral直接利用のブロックと通知順序、MAXブリッジの
パススルー、`converted`強制を確認済みです。実機での自動終了と報酬付与は未確認です。
