#import "ABThirdPartyAdHooks.h"
#import "ABSwizzle.h"
#import "ABDebugLog.h"
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - Objective-C型エンコーディング(全て "v@:" + 引数の並び。voidメソッドのみ扱う)

static const char *const kTypesVoid = "v@:";
static const char *const kTypesArg = "v@:@";
static const char *const kTypesArgArg = "v@:@@";
static const char *const kTypesArgBool = "v@:@B";
static const char *const kTypesArgArgArg = "v@:@@@";
static const char *const kTypesArgArgArgArg = "v@:@@@@";
static const char *const kTypesBool = "v@:B";
static const char *const kTypesDouble = "v@:d"; // CGFloatはarm64ではdouble(64bit)
static const char *const kTypesIdArgArg = "@@:@@"; // initWithX:andY:のようなid返り値のinitializer用
static const char *const kTypesArgArgBoolArg = "v@:@@B@"; // Mintegral delegateのonVideoAdDismissed:unitId:withConverted:withRewardInfo:用
static const char *const kTypesSixArgs = "v@:@@@@@@"; // Mintegral showVideoWithPlacementId:...(オブジェクト引数6個)用
static const char *const kTypesArgInteger = "v@:@q"; // Unity Ads delegateの完了通知(placementId/ad + finishState)用

// 診断ヘルパー(定義は本ファイル後方)。実機でクラス構造が未知のSDKを調査する際に使う。
static void ABLogAllMethods(NSString *className);
static void ABLogAllProperties(NSString *className);
static void ABLogAllIvars(NSString *className);
static void ABLogSwizzle(NSString *label, BOOL ok);
static void ABLogClassesContainingSubstringNow(NSString *substring);
static UIView *_Nullable ABFindSubviewClassNameContaining(UIView *root, NSString *substring);
static void ABMAXTryForceUnityAdsRewardedDelegateCompletion(void);
static void ABInstallMintegralMAXRewardedHooks(void);

/// 同じ内容のインストールログを繰り返し出さないようにする。dyldの新規イメージロードのたびに
/// インストール処理全体が再実行される(ABConstructor.m参照)ため、素朴に毎回ログを出すと
/// ファイルI/Oだけで無視できないコストになる。ラベルごとに「最後に記録した結果」を覚えておき、
/// 結果が変化した場合(NG→OK、あるいは未記録)のときだけ実際にログへ書き込む。
static BOOL ABShouldLogInstallResult(NSString *label, BOOL ok) {
    static NSMutableDictionary<NSString *, NSNumber *> *lastResults;
    static dispatch_once_t token;
    dispatch_once(&token, ^{
        lastResults = [NSMutableDictionary dictionary];
    });
    @synchronized (lastResults) {
        NSNumber *last = lastResults[label];
        if (last && last.boolValue == ok) {
            return NO;
        }
        lastResults[label] = @(ok);
        return YES;
    }
}

#pragma mark - 汎用no-op実装

/// 呼ばれたクラス名・セレクタを診断ログに残す。self=インスタンスならそのクラス、
/// self=Class(クラスメソッド呼び出し)ならそのメタクラスの名前が取れる。
static void ABLogBlocked(id self, SEL _cmd) {
    ABDebugLog(@"[BLOCKED] %@ %@", NSStringFromClass(object_getClass(self)), NSStringFromSelector(_cmd));
}

/// 引数なしの表示トリガー(例: AppLovin MAInterstitialAd showAd, Chartboost show)をno-op化する。
static void AB_NoOp_Void(id self, SEL _cmd) {
    ABLogBlocked(self, _cmd);
}

/// 1引数(rootViewController等)の表示トリガーをno-op化する。
static void AB_NoOp_WithArg(id self, SEL _cmd, id arg) {
    ABLogBlocked(self, _cmd);
}

/// 2引数(placement, customData等の文字列)の表示トリガーをno-op化する。
static void AB_NoOp_WithArgArg(id self, SEL _cmd, id arg1, id arg2) {
    ABLogBlocked(self, _cmd);
}

/// 3引数(id, id, id)の表示トリガーをno-op化する。
static void AB_NoOp_WithArgArgArg(id self, SEL _cmd, id arg1, id arg2, id arg3) {
    ABLogBlocked(self, _cmd);
}

#pragma mark - リワード付与ヘルパー(広告を見た体でSDKに結果を通知し、ゲーム側の続行を可能にする)
#pragma mark   ユーザー自身が遊ぶための広告ブロッカーであり、広告を見ずに機能を使えることが目的のため、
#pragma mark   報酬は成功扱いにする(不正な第三者への報酬付与ではなく、自分自身の環境のみに閉じる)。

/// delegateの実クラス名から、それがアプリ自身の実装ではなくAppLovin MAX自前の
/// メディエーションアダプタ用ブリッジクラスかどうかを判定する。実機確認済みの例:
/// ALByteDanceRewardedVideoAdDelegate(Pangle)、ALUnityAdsRewardedDelegate(Unity Ads)、
/// AppLovinMediationMolocoAdapter.MolocoRewardedAdapterDelegate(Moloco)。これらは
/// 各SDK公式ドキュメント通りのdelegateプロトコル名を一切実装していないことが実機で
/// 判明しており、ブロック+偽delegate通知では報酬はおろかゲームが広告完了コールバックを
/// 待ち続けてフリーズする(tokyo.plott.tesのMolocoで実機確認)。この場合はブロックせず
/// 元の実装に任せ、MAUnityAdManager.didDisplayAd:フックに処理を委ねる必要がある。
static BOOL ABDelegateLooksLikeMAXBridge(id delegate) {
    if (!delegate) {
        return NO;
    }
    NSString *className = NSStringFromClass([delegate class]);
    return [className hasPrefix:@"AL"] || [className rangeOfString:@"AppLovin"].location != NSNotFound;
}

/// self.delegateを安全に取得する(delegateの型はSDKごとに異なるため素朴にrespondsToSelector:で
/// チェックしてから呼ぶ)。取得の成否・delegateの実クラス名を診断ログに残す。
static id ABGetDelegate(id self) {
    if (![self respondsToSelector:@selector(delegate)]) {
        ABDebugLog(@"[REWARD]   %@ has no -delegate accessor", NSStringFromClass([self class]));
        return nil;
    }
    id delegate = ((id (*)(id, SEL))objc_msgSend)(self, @selector(delegate));
    ABDebugLog(@"[REWARD]   %@.delegate = %@", NSStringFromClass([self class]), delegate ? NSStringFromClass([delegate class]) : @"nil");
    return delegate;
}

/// 1引数のdelegateコールバックを、存在すれば呼ぶ。引数はnil(Objective-Cのnilへのメッセージ送信は
/// プロパティアクセス程度なら安全にゼロ値を返すため、型不一致のオブジェクトを渡うより安全)。
static void ABCallDelegate1(id delegate, SEL sel, id arg) {
    if (!delegate) {
        return;
    }
    BOOL responds = [delegate respondsToSelector:sel];
    ABDebugLog(@"[REWARD]   %@ respondsTo %@ -> %@", NSStringFromClass([delegate class]), NSStringFromSelector(sel), responds ? @"YES, calling" : @"NO");
    if (responds) {
        ((void (*)(id, SEL, id))objc_msgSend)(delegate, sel, arg);
    }
}

/// 2引数のdelegateコールバックを、存在すれば呼ぶ。
static void ABCallDelegate2(id delegate, SEL sel, id arg1, id arg2) {
    if (!delegate) {
        return;
    }
    BOOL responds = [delegate respondsToSelector:sel];
    ABDebugLog(@"[REWARD]   %@ respondsTo %@ -> %@", NSStringFromClass([delegate class]), NSStringFromSelector(sel), responds ? @"YES, calling" : @"NO");
    if (responds) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, sel, arg1, arg2);
    }
}

/// (id, NSInteger)のdelegateコールバックを、存在すれば呼ぶ。第2引数がenumなどの整数型の場合、
/// objc_msgSendへの単純キャストでは正しく渡せない(idとして渡すとnil=0以外の値を表現できない)ため
/// NSInvocationを使う。
static void ABCallDelegate1ThenInteger(id delegate, SEL sel, id arg1, NSInteger arg2) {
    if (!delegate) {
        return;
    }
    BOOL responds = [delegate respondsToSelector:sel];
    ABDebugLog(@"[REWARD]   %@ respondsTo %@ -> %@", NSStringFromClass([delegate class]), NSStringFromSelector(sel), responds ? @"YES, calling" : @"NO");
    if (!responds) {
        return;
    }
    NSMethodSignature *sig = [delegate methodSignatureForSelector:sel];
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    inv.selector = sel;
    inv.target = delegate;
    [inv setArgument:&arg1 atIndex:2];
    [inv setArgument:&arg2 atIndex:3];
    [inv invoke];
}

/// (id, BOOL)のdelegateコールバックを、存在すれば呼ぶ(例: Pangleの
/// `rewardedAd:userEarnedReward:`)。BOOLもNSIntegerと同様、objc_msgSendへの単純キャストでは
/// 正しく渡せないためNSInvocationを使う。
static void ABCallDelegate1ThenBool(id delegate, SEL sel, id arg1, BOOL arg2) {
    if (!delegate) {
        return;
    }
    BOOL responds = [delegate respondsToSelector:sel];
    ABDebugLog(@"[REWARD]   %@ respondsTo %@ -> %@", NSStringFromClass([delegate class]), NSStringFromSelector(sel), responds ? @"YES, calling" : @"NO");
    if (!responds) {
        return;
    }
    NSMethodSignature *sig = [delegate methodSignatureForSelector:sel];
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    inv.selector = sel;
    inv.target = delegate;
    [inv setArgument:&arg1 atIndex:2];
    [inv setArgument:&arg2 atIndex:3];
    [inv invoke];
}

/// 引数の意味・個数は分かっているが型が不明なセレクタを、実行時のメソッド型エンコーディング
/// (methodSignatureForSelector:)に従って全引数nil/0で埋めて安全に呼ぶ。objc_msgSendへの
/// 単純キャストは引数の実際の型(BOOL/NSInteger/構造体等)を事前に知らないと正しく呼べないが、
/// NSInvocationを使えば実行時に取得した型に従って正しくレジスタへ値を積めるため、AppLovin内部の
/// 非公開API(ALUnityAdsRewardedDelegateのshowDidStart:等)のような、ドキュメント化されていない
/// メソッドでも引数の型を推測せずに安全に叩ける。構造体のように8バイトを超える引数が来た場合は
/// ゼロ埋め用バッファを超えて読み取られる危険があるため、呼び出し自体を中止する。
static void ABCallSelectorWithZeroFilledArgs(id delegate, SEL sel) {
    if (!delegate) {
        return;
    }
    if (![delegate respondsToSelector:sel]) {
        ABDebugLog(@"[AUTOCLOSE] %@ does not respond to %@", NSStringFromClass([delegate class]), NSStringFromSelector(sel));
        return;
    }
    NSMethodSignature *sig = [delegate methodSignatureForSelector:sel];
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    inv.selector = sel;
    inv.target = delegate;
    NSUInteger argCount = sig.numberOfArguments;
    id nilObj = nil;
    SEL nilSel = nil;
    long long zero = 0;
    for (NSUInteger i = 2; i < argCount; i++) {
        const char *argType = [sig getArgumentTypeAtIndex:i];
        char firstChar = argType[0];
        if (firstChar == '@' || firstChar == '#') {
            [inv setArgument:&nilObj atIndex:(NSInteger)i];
        } else if (firstChar == ':') {
            [inv setArgument:&nilSel atIndex:(NSInteger)i];
        } else {
            NSUInteger size = 0;
            NSGetSizeAndAlignment(argType, &size, NULL);
            if (size > sizeof(zero)) {
                ABDebugLog(@"[AUTOCLOSE] %@ arg %lu type \"%s\" too large (%lu bytes) to zero-fill safely, skipping call", NSStringFromSelector(sel), (unsigned long)i, argType, (unsigned long)size);
                return;
            }
            [inv setArgument:&zero atIndex:(NSInteger)i];
        }
    }
    ABDebugLog(@"[AUTOCLOSE] calling %@ on %@ (zero/nil-filled args)", NSStringFromSelector(sel), NSStringFromClass([delegate class]));
    [inv invoke];
}

#pragma mark - AppLovin MAX: ロード済みMAAdのキャプチャ
#pragma mark   MAUnityAdManager(AppLovin公式Unityプラグインのdelegate実装、GitHub上のソースで確認済み)は
#pragma mark   didDisplayAd:/didHideAd:/didRewardUserForAd:withReward:の冒頭で必ずad.formatを参照し、
#pragma mark   nilなら即return、その先のadInfoForAd:ではad.adUnitIdentifier等をNSDictionaryリテラルに
#pragma mark   直接詰めるため値がnilだとクラッシュする。ad引数を安全な偽オブジェクトで代用するのは
#pragma mark   現実的でないため、事前にdidLoadAd:を横取りして本物のMAAdインスタンスを保存しておき、
#pragma mark   show断念時にそれを使い回す。

static NSMapTable<NSString *, id> *ABMAXLastLoadedAdByFormatKey = nil;

/// ad.formatを見て "REWARDED" / "INTERSTITIAL" / "APPOPEN" のいずれかに分類する。
static NSString *_Nullable ABMAXFormatKeyForAd(id ad) {
    if (!ad || ![ad respondsToSelector:@selector(format)]) {
        return nil;
    }
    id format = ((id (*)(id, SEL))objc_msgSend)(ad, @selector(format));
    if (!format) {
        return nil;
    }
    NSString *desc = [format description] ?: @"";
    // "REWARDED_INTERSTITIAL"は"REWARD"にも"INTER"にも部分一致するため、
    // 汎用の"REWARDED"/"INTERSTITIAL"より先に判定する。
    if ([desc rangeOfString:@"REWARDED_INTERSTITIAL" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        return @"REWARDED_INTERSTITIAL";
    }
    if ([desc rangeOfString:@"REWARD" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        return @"REWARDED";
    }
    if ([desc rangeOfString:@"APP_OPEN" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [desc rangeOfString:@"APPOPEN" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        return @"APPOPEN";
    }
    if ([desc rangeOfString:@"INTER" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        return @"INTERSTITIAL";
    }
    return nil;
}

static NSString *_Nullable ABMAXFormatKeyForInstance(id self) {
    NSString *className = NSStringFromClass([self class]);
    if ([className isEqualToString:@"MARewardedAd"]) return @"REWARDED";
    if ([className isEqualToString:@"MARewardedInterstitialAd"]) return @"REWARDED_INTERSTITIAL";
    if ([className isEqualToString:@"MAInterstitialAd"]) return @"INTERSTITIAL";
    if ([className isEqualToString:@"MAAppOpenAd"]) return @"APPOPEN";
    return nil;
}

static IMP ABOriginalMAUnityAdManagerDidLoadAdIMP = NULL;
static void AB_MAUnityAdManager_didLoadAd(id self, SEL _cmd, id ad) {
    NSString *key = ABMAXFormatKeyForAd(ad);
    if (key) {
        if (!ABMAXLastLoadedAdByFormatKey) {
            ABMAXLastLoadedAdByFormatKey = [NSMapTable strongToStrongObjectsMapTable];
        }
        [ABMAXLastLoadedAdByFormatKey setObject:ad forKey:key];
        ABDebugLog(@"[REWARD]   captured loaded MAAd for format=%@", key);
    }
    // 元の実装(Unity C#へのイベント転送、バナーのpositioning等)は必ず継続させる。
    if (ABOriginalMAUnityAdManagerDidLoadAdIMP) {
        ((void (*)(id, SEL, id))ABOriginalMAUnityAdManagerDidLoadAdIMP)(self, _cmd, ad);
    }
}

/// MAUnityAdManagerクラス名を直接対象にdidLoadAd:をフックする。show呼び出し時点で
/// delegateから遡ってフックしようとすると、その広告のdidLoadAd:は既に発火した後で
/// 手遅れになるため、dylibロード時(他のフックと同じタイミング)に前もってインストールする。
static BOOL ABMAUnityAdManagerHookInstalled = NO;
static void ABInstallMAUnityAdManagerCaptureHook(void) {
    if (ABMAUnityAdManagerHookInstalled) {
        return;
    }
    Class cls = NSClassFromString(@"MAUnityAdManager");
    if (!cls) {
        if (ABShouldLogInstallResult(@"MAUnityAdManager.didLoadAd:", NO)) {
            ABDebugLog(@"[INSTALL] MAUnityAdManager.didLoadAd: -> NG (class not found)");
        }
        return;
    }
    BOOL ok = ABSwizzleInstanceMethodKeepingOriginal(cls, NSSelectorFromString(@"didLoadAd:"), (IMP)AB_MAUnityAdManager_didLoadAd, kTypesArg, &ABOriginalMAUnityAdManagerDidLoadAdIMP);
    if (ok) {
        ABMAUnityAdManagerHookInstalled = YES;
    }
    if (ABShouldLogInstallResult(@"MAUnityAdManager.didLoadAd:", ok)) {
        ABDebugLog(@"[INSTALL] MAUnityAdManager.didLoadAd: -> %@", ok ? @"OK" : @"NG");
    }
}

/// `didRewardUserForAd:withReward:`のreward引数用に、AppLovin MAX公式ヘッダ上の
/// `MAReward`(実体は`MALabeledValue`のtypedef、label/amountのreadonlyプロパティのみを
/// 持つ素のValueオブジェクト)の空インスタンスを生成する。これまでnilを渡していたが、
/// tokyo.plott.tesで「見た体」の報酬がゲーム側に反映されない不具合が見つかった。
/// MAUnityAdManagerの実装がUnity C#側へreward.amount/reward.labelを転送しており、
/// ゲーム側がamount==0(nilへのメッセージ送信で安全に返るデフォルト値)を「無効な報酬」
/// として無視している可能性が高い。レシーバがnilではなく実在のオブジェクトであれば
/// 読み取られる値自体は0のままでも、"rewardがnilかどうか"のチェックだけは通過できる
/// ことを期待した対策。designated initializerの制約でクラッシュする可能性があるため
/// @try/@catchで保護し、失敗時はnilにフォールバックする(従来の挙動のまま)。
static id ABMAXMakeFallbackReward(void) {
    NSArray<NSString *> *candidateClassNames = @[@"MAReward", @"MALabeledValue"];
    for (NSString *className in candidateClassNames) {
        Class cls = NSClassFromString(className);
        if (!cls) {
            continue;
        }
        @try {
            id instance = [[cls alloc] init];
            if (instance) {
                ABDebugLog(@"[REWARD]   fallback reward instance: %@", className);
                return instance;
            }
        } @catch (NSException *exception) {
            ABDebugLog(@"[REWARD]   %@ alloc/init threw %@: %@", className, exception.name, exception.reason);
        }
    }
    return nil;
}

/// capturedAd(実クラスALMediatedFullscreenAd)が保持する`ALAtomicBoolean`型のフラグ
/// (didRewardUserCalled/cancelRewardTask/didReportUserNotRewarded等)を強制的にセットする。
/// `-set:`(BOOL)を実機のメソッドダンプで確認済み。SDK内部が`didRewardUserForAd:withReward:`
/// 呼び出し前にこれらのフラグの整合性を検証している可能性があるため、delegateへの通知前に
/// 「視聴完了・キャンセルなし・未報告」の状態を明示的に作る。
static void ABMAXForceAtomicFlag(id capturedAd, SEL propertySelector, BOOL value) {
    if (!capturedAd || ![capturedAd respondsToSelector:propertySelector]) {
        return;
    }
    id flag = ((id (*)(id, SEL))objc_msgSend)(capturedAd, propertySelector);
    if (!flag || ![flag respondsToSelector:@selector(set:)]) {
        return;
    }
    ((void (*)(id, SEL, BOOL))objc_msgSend)(flag, @selector(set:), value);
    ABDebugLog(@"[REWARD]   forced %@.set:%@", NSStringFromSelector(propertySelector), value ? @"YES" : @"NO");
}

/// AppLovin MAX系(MAAdDelegate/MARewardedAdDelegate)。表示成功→(報酬)→非表示を順に通知する。
/// ad引数は可能な限り本物のMAAdインスタンス(事前にロード済みならキャプチャ済み)を使う。
static void ABNotifyMAXDelegate(id self, BOOL grantReward) {
    id delegate = ABGetDelegate(self);
    NSString *formatKey = ABMAXFormatKeyForInstance(self);
    id capturedAd = (formatKey && ABMAXLastLoadedAdByFormatKey) ? [ABMAXLastLoadedAdByFormatKey objectForKey:formatKey] : nil;
    ABDebugLog(@"[REWARD]   formatKey=%@ capturedAd=%@", formatKey, capturedAd ? @"found" : @"nil(fallback)");
    if (grantReward && delegate) {
        // tokyo.plott.tes調査用: didDisplayAd:/didRewardUserForAd:withReward:/didHideAd:を
        // 全てrespondsToSelector:=YESで呼べているのに報酬がゲーム側に反映されない不具合が
        // あったため、delegate(MAUnityAdManager)・capturedAdの実クラス・MARewardの構造を
        // 1回だけ詳細ダンプする。capturedAdの実クラスはALMediatedFullscreenAdで、
        // pendingReward(ALPendingReward型)/cancelRewardTask・didRewardUserCalled・
        // cancelRewardValidationTask(いずれもALAtomicBoolean型)という、非同期のリワード
        // 検証タスクを示唆するプロパティを持っていることが判明したため、それらの構造も調べる。
        static dispatch_once_t maxIntrospectionOnceToken;
        dispatch_once(&maxIntrospectionOnceToken, ^{
            ABLogAllMethods(NSStringFromClass([delegate class]));
            ABLogAllProperties(NSStringFromClass([delegate class]));
            ABLogAllIvars(NSStringFromClass([delegate class]));
            if (capturedAd) {
                ABLogAllProperties(NSStringFromClass([capturedAd class]));
                if ([capturedAd respondsToSelector:@selector(pendingReward)]) {
                    id pendingReward = ((id (*)(id, SEL))objc_msgSend)(capturedAd, @selector(pendingReward));
                    ABDebugLog(@"[REWARD]   capturedAd.pendingReward = %@", pendingReward ? NSStringFromClass([pendingReward class]) : @"nil");
                    if (pendingReward) {
                        ABLogAllMethods(NSStringFromClass([pendingReward class]));
                        ABLogAllProperties(NSStringFromClass([pendingReward class]));
                    }
                }
                if ([capturedAd respondsToSelector:@selector(didRewardUserCalled)]) {
                    id flag = ((id (*)(id, SEL))objc_msgSend)(capturedAd, @selector(didRewardUserCalled));
                    ABDebugLog(@"[REWARD]   capturedAd.didRewardUserCalled = %@", flag ? NSStringFromClass([flag class]) : @"nil");
                    if (flag) {
                        ABLogAllMethods(NSStringFromClass([flag class]));
                    }
                }
                if ([capturedAd respondsToSelector:@selector(cancelRewardTask)]) {
                    id flag = ((id (*)(id, SEL))objc_msgSend)(capturedAd, @selector(cancelRewardTask));
                    ABDebugLog(@"[REWARD]   capturedAd.cancelRewardTask = %@", flag ? NSStringFromClass([flag class]) : @"nil");
                }
            }
        });
    }
    ABCallDelegate1(delegate, NSSelectorFromString(@"didDisplayAd:"), capturedAd);
    if (grantReward) {
        // tokyo.plott.tesで本物の広告再生をパススルーして実機観察した結果、本物のフローは
        // 常にdidDisplayAd: -> didClickAd: -> didRewardUserForAd:withReward: -> didHideAd:
        // の順だった(reward.label/amountは本物でも空・0で、我々の偽装値と一致していたため
        // reward引数自体は原因ではなかった)。didClickAd:を一切呼んでいなかったのが欠けていた
        // 可能性が高いため追加する。
        ABCallDelegate1(delegate, NSSelectorFromString(@"didClickAd:"), capturedAd);
        id reward = ABMAXMakeFallbackReward();
        // capturedAdがSDK内部に「本物の」pendingReward(ALPendingReward)を保持している場合、
        // 空のMARewardより先にこちらを優先して使う(label/amountが実際の値を持つ可能性が
        // 高いため)。pendingRewardがMAReward/MALabeledValue互換のプロトコルを実装していると
        // は限らないが、didRewardUserForAd:withReward:の型チェックが緩ければ通る可能性がある。
        if (capturedAd && [capturedAd respondsToSelector:@selector(pendingReward)]) {
            id realPendingReward = ((id (*)(id, SEL))objc_msgSend)(capturedAd, @selector(pendingReward));
            if (realPendingReward) {
                reward = realPendingReward;
            }
        }
        // SDK内部のリワード検証タスク関連フラグを「視聴完了・キャンセルなし・未報告」の
        // 状態に強制してからdelegateへ通知する。capturedAdがALMediatedFullscreenAdでない
        // 場合やこれらのプロパティを持たない場合はrespondsToSelector:チェックで安全に無視される。
        ABMAXForceAtomicFlag(capturedAd, @selector(cancelRewardTask), NO);
        ABMAXForceAtomicFlag(capturedAd, @selector(didReportUserNotRewarded), NO);
        ABMAXForceAtomicFlag(capturedAd, @selector(didRewardUserCalled), YES);
        ABCallDelegate2(delegate, NSSelectorFromString(@"didRewardUserForAd:withReward:"), capturedAd, reward);
    }
    ABCallDelegate1(delegate, NSSelectorFromString(@"didHideAd:"), capturedAd);
}

static void AB_MAX_ShowAd_Reward(id self, SEL _cmd) {
    ABLogBlocked(self, _cmd);
    ABNotifyMAXDelegate(self, YES);
}
static void AB_MAX_ShowAdForPlacement_Reward(id self, SEL _cmd, id placement) {
    ABLogBlocked(self, _cmd);
    ABNotifyMAXDelegate(self, YES);
}
static void AB_MAX_ShowAdForPlacementCustomData_Reward(id self, SEL _cmd, id placement, id customData) {
    ABLogBlocked(self, _cmd);
    ABNotifyMAXDelegate(self, YES);
}
static void AB_MAX_ShowAd_NoReward(id self, SEL _cmd) {
    ABLogBlocked(self, _cmd);
    ABNotifyMAXDelegate(self, NO);
}
static void AB_MAX_ShowAdForPlacement_NoReward(id self, SEL _cmd, id placement) {
    ABLogBlocked(self, _cmd);
    ABNotifyMAXDelegate(self, NO);
}
static void AB_MAX_ShowAdForPlacementCustomData_NoReward(id self, SEL _cmd, id placement, id customData) {
    ABLogBlocked(self, _cmd);
    ABNotifyMAXDelegate(self, NO);
}

#pragma mark - AppLovin MAX MARewardedAd: 表示→自動クローズ方式(tokyo.plott.tes対応)
#pragma mark   ALMediatedFullscreenAdが持つadViewControllerObserverDelaySeconds等のプロパティ
#pragma mark   から、SDKはshow呼び出し後「実際に広告ViewControllerが画面に現れたか」を別途
#pragma mark   タイマーで監視しており、show自体を完全にブロックしてしまうとこの監視に
#pragma mark   引っかかり、一定時間後に「広告の取得に失敗しました」という表示とともに
#pragma mark   didFailToDisplayAd:withError:相当の失敗処理に倒れ、報酬も付与されないことが
#pragma mark   実機で判明した(delegateへの偽装通知だけでは通らない)。そのためMARewardedAdに
#pragma mark   限り、showはブロックせず元の実装に任せ、SDK自身がdidDisplayAd:を呼んだ直後に
#pragma mark   広告ViewControllerを自動で閉じる方式に切り替える。

/// Mintegral(MAX経由)のアダプタdelegate捕捉と、dismissed通知の到達確認。
/// 捕捉自体はABInstallMintegralMAXRewardedHooks側のinitializerフックで行う。
static id ABCapturedMintegralRewardedDelegate = nil;
static BOOL ABMintegralDismissedCallbackSeen = NO;

/// 自動クローズでMintegralのVCを閉じた後、SDKからアダプタdelegateへ
/// onVideoAdDismissed:...が来ていなければ、こちらからdismissed(converted=YES)と
/// onVideoAdDidClosed:を送って報酬・終了通知を成立させる。placementId/unitIdは
/// アダプタ側では報酬判定に使われない想定のためnilで送る。
static void ABMAXTryForceMintegralRewardedDelegateCompletion(void) {
    if (ABMintegralDismissedCallbackSeen) {
        ABDebugLog(@"[AUTOCLOSE] Mintegral dismissed callback already seen, no force needed");
        return;
    }
    if (!ABCapturedMintegralRewardedDelegate) {
        ABDebugLog(@"[AUTOCLOSE] no captured ALMintegralMediationAdapterRewardedDelegate instance to force-complete");
        return;
    }
    ABDebugLog(@"[AUTOCLOSE] forcing Mintegral dismissed/closed callbacks to adapter delegate");
    SEL dismissedSel = NSSelectorFromString(@"onVideoAdDismissed:unitId:withConverted:withRewardInfo:");
    if ([ABCapturedMintegralRewardedDelegate respondsToSelector:dismissedSel]) {
        ((void (*)(id, SEL, id, id, BOOL, id))objc_msgSend)(ABCapturedMintegralRewardedDelegate, dismissedSel, nil, nil, YES, nil);
    }
    ABCallDelegate2(ABCapturedMintegralRewardedDelegate,
                    NSSelectorFromString(@"onVideoAdDidClosed:unitId:"), nil, nil);
}

/// handleCloseButtonに応答すればそれを呼び(SDK正規の「閉じるボタンが押された」ハンドラ)、
/// なければdismissViewControllerAnimated:にフォールバックする。既に画面から外れていれば
/// (view.windowがnil)何もしない。AVPlayerシークが使えないクラス(プレイアブル等)や、
/// シーク後のフォールバックとして使う。
static void ABMAXCloseIfStillPresented(UIViewController *top) {
    if (!top.isViewLoaded || !top.view.window) {
        ABDebugLog(@"[AUTOCLOSE] %@ already dismissed, nothing to do", NSStringFromClass([top class]));
        return;
    }
    SEL closeButtonSel = NSSelectorFromString(@"handleCloseButton");
    if ([top respondsToSelector:closeButtonSel]) {
        ABDebugLog(@"[AUTOCLOSE] calling handleCloseButton on %@", NSStringFromClass([top class]));
        ((void (*)(id, SEL))objc_msgSend)(top, closeButtonSel);
    } else {
        ABDebugLog(@"[AUTOCLOSE] dismissing %@", NSStringFromClass([top class]));
        [top dismissViewControllerAnimated:NO completion:^{
            ABDebugLog(@"[AUTOCLOSE] dismiss completion called");
        }];
    }
}

/// ALBaseVideoViewControllerの実機ダンプ(tokyo.plott.tes)で、SDK自身が「完全視聴」を
/// 表すフラグ群(wasPlayedToEnd/adViewFullyWatched/treatAdAsFullyWatched)と、それらを
/// もとに実際に報酬報告処理をスケジュールする-scheduleReportRewardTaskIfNeededを発見した。
/// handleCloseButton/強制dismiss/AVPlayerシークは全て「外側から閉じる・再生させる」操作に
/// 過ぎず、SDK自身の報酬報告ロジック(ALMediatedFullscreenAdのcancelRewardTask等と対になる
/// 内部実装)を一度も直接起動していなかった可能性がある。そこでこれらのフラグを強制し、
/// scheduleReportRewardTaskIfNeededを直接呼んで、SDKに「視聴完了」と判断させる。
/// avPlayer経由のシークはtokyo.plott.tesの広告(HTML/MRAIDテンプレート内の<video>タグを
/// WKWebViewが再生しており、ALBaseVideoViewController自身のavPlayerは毎回nil)では
/// 機能しなかったため、この方式に置き換えた。
static void ABMAXForceRewardCompletionIfPossible(UIViewController *top) {
    SEL setWasPlayedToEndSel = NSSelectorFromString(@"setWasPlayedToEnd:");
    SEL setAdViewFullyWatchedSel = NSSelectorFromString(@"setAdViewFullyWatched:");
    SEL setTreatAdAsFullyWatchedSel = NSSelectorFromString(@"setTreatAdAsFullyWatched:");
    SEL scheduleReportRewardSel = NSSelectorFromString(@"scheduleReportRewardTaskIfNeeded");

    if ([top respondsToSelector:setWasPlayedToEndSel]) {
        ABDebugLog(@"[AUTOCLOSE] setWasPlayedToEnd:YES on %@", NSStringFromClass([top class]));
        ((void (*)(id, SEL, BOOL))objc_msgSend)(top, setWasPlayedToEndSel, YES);
    }
    if ([top respondsToSelector:setAdViewFullyWatchedSel]) {
        ABDebugLog(@"[AUTOCLOSE] setAdViewFullyWatched:YES on %@", NSStringFromClass([top class]));
        ((void (*)(id, SEL, BOOL))objc_msgSend)(top, setAdViewFullyWatchedSel, YES);
    }
    if ([top respondsToSelector:setTreatAdAsFullyWatchedSel]) {
        ABDebugLog(@"[AUTOCLOSE] setTreatAdAsFullyWatched:YES on %@", NSStringFromClass([top class]));
        ((void (*)(id, SEL, BOOL))objc_msgSend)(top, setTreatAdAsFullyWatchedSel, YES);
    }
    if ([top respondsToSelector:scheduleReportRewardSel]) {
        ABDebugLog(@"[AUTOCLOSE] calling scheduleReportRewardTaskIfNeeded on %@", NSStringFromClass([top class]));
        ((void (*)(id, SEL))objc_msgSend)(top, scheduleReportRewardSel);
    } else {
        ABDebugLog(@"[AUTOCLOSE] %@ does not respond to scheduleReportRewardTaskIfNeeded", NSStringFromClass([top class]));
    }
}

/// View階層からAVPlayerを探す。Unity AdsのUADSViewControllerは薄いコンテナで、
/// 動画ViewはcurrentViews配下にぶら下がるため、VC自身のavPlayerでは届かない。
static AVPlayer *_Nullable ABFindAVPlayerInView(UIView *view) {
    if (!view) {
        return nil;
    }
    if ([view.layer isKindOfClass:[AVPlayerLayer class]]) {
        AVPlayer *player = ((AVPlayerLayer *)view.layer).player;
        if (player) {
            return player;
        }
    }
    for (CALayer *sublayer in view.layer.sublayers) {
        if ([sublayer isKindOfClass:[AVPlayerLayer class]] && ((AVPlayerLayer *)sublayer).player) {
            return ((AVPlayerLayer *)sublayer).player;
        }
    }
    for (NSString *getterName in @[@"avPlayer", @"player"]) {
        SEL getter = NSSelectorFromString(getterName);
        if ([view respondsToSelector:getter]) {
            id playerObj = ((id (*)(id, SEL))objc_msgSend)(view, getter);
            if ([playerObj isKindOfClass:[AVPlayer class]]) {
                return (AVPlayer *)playerObj;
            }
        }
    }
    for (UIView *subview in view.subviews) {
        AVPlayer *found = ABFindAVPlayerInView(subview);
        if (found) {
            return found;
        }
    }
    return nil;
}

static void ABMAXSeekPlayerNearEnd(AVPlayer *player, UIViewController *top, NSInteger attempt) {
    AVPlayerItem *item = player.currentItem;
    CMTime duration = item ? item.duration : kCMTimeInvalid;
    // CMTIME_IS_VALID はkCMTimeIndefinite(長さ未確定でまだバッファ中)にもYESを返し、
    // そのままCMTimeGetSeconds()に渡すとNaNになる。NaN <= 0は常にfalseなので、この
    // チェックをCMTIME_IS_VALIDのままにしているとindefinite durationがすり抜けて
    // 後続のCMTime計算が全てNaN/不正値になり、seekToTime:に渡した瞬間に
    // 「Seeking is not possible to time {INVALID}」でクラッシュする(実機確認: Will it
    // Crush)。indefinite/±infinityを確実に弾くCMTIME_IS_NUMERICを使い、保険として
    // isnan/isinfも明示的にチェックする。
    double durationSeconds = CMTIME_IS_NUMERIC(duration) ? CMTimeGetSeconds(duration) : NAN;
    if (!item || isnan(durationSeconds) || isinf(durationSeconds) || durationSeconds <= 0) {
        if (attempt < 3) {
            ABDebugLog(@"[AUTOCLOSE] avPlayer.currentItem.duration not ready yet, retry %ld", (long)attempt);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                ABMAXSeekPlayerNearEnd(player, top, attempt + 1);
            });
        } else {
            ABDebugLog(@"[AUTOCLOSE] avPlayer duration never became ready, closing as fallback");
            ABMAXCloseIfStillPresented(top);
        }
        return;
    }
    double backOffSeconds = MIN(0.3, durationSeconds * 0.1);
    CMTime nearEnd = CMTimeSubtract(duration, CMTimeMakeWithSeconds(backOffSeconds, duration.timescale));
    ABDebugLog(@"[AUTOCLOSE] seeking AVPlayer to near end (duration=%.2fs)", durationSeconds);
    [player seekToTime:nearEnd toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero completionHandler:^(BOOL finished) {
        ABDebugLog(@"[AUTOCLOSE] seek finished=%@, resuming playback", finished ? @"YES" : @"NO");
        [player play];
        // 動画終了検知・報酬タイマーが走る時間を見込んで少し待ってから、まだ広告が
        // 画面に残っていればフォールバックでhandleCloseButton/dismissを呼ぶ。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            ABMAXCloseIfStillPresented(top);
        });
    }];
}

/// 本物のAVPlayerにアクセスできる場合の追加施策。VC自身のavPlayer
/// (ALBaseVideoViewController系)か、View階層内のAVPlayerLayer(Unity Ads等)から探す。
/// 動画を終端近くまでシークしてSDK自身に視聴完了と判断させる。状態強制だけでは
/// 報酬が通らないケース(視聴時間・サーバー検証)への対策。成功すればYESを返す。
static BOOL ABMAXTrySeekVideoNearEndAndClose(UIViewController *top) {
    AVPlayer *player = nil;
    if ([top respondsToSelector:@selector(avPlayer)]) {
        id playerObj = ((id (*)(id, SEL))objc_msgSend)(top, @selector(avPlayer));
        if ([playerObj isKindOfClass:[AVPlayer class]]) {
            player = (AVPlayer *)playerObj;
        }
    }
    if (!player) {
        player = ABFindAVPlayerInView(top.view);
    }
    if (!player) {
        ABDebugLog(@"[AUTOCLOSE] no AVPlayer found under %@", NSStringFromClass([top class]));
        return NO;
    }
    ABDebugLog(@"[AUTOCLOSE] found AVPlayer under %@", NSStringFromClass([top class]));
    ABMAXSeekPlayerNearEnd(player, top, 0);
    // シークが効かず広告が残り続ける場合の最終フォールバック。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        ABMAXCloseIfStillPresented(top);
    });
    return YES;
}

/// キーウィンドウの最前面にpresentされているViewControllerを探して閉じる。
/// 広告show直後というタイミングの前提で、通常はそれが広告のViewControllerのはず。
static void ABMAXAutoDismissPresentedViewController(void) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSArray<UIWindow *> *windows = [UIApplication sharedApplication].windows;
#pragma clang diagnostic pop
    UIWindow *keyWindow = nil;
    for (UIWindow *window in windows) {
        if (window.isKeyWindow) {
            keyWindow = window;
            break;
        }
    }
    if (!keyWindow) {
        keyWindow = windows.firstObject;
    }
    UIViewController *root = keyWindow.rootViewController;
    UIViewController *top = root;
    while (top.presentedViewController) {
        top = top.presentedViewController;
    }
    if (top && top != root) {
        // didDisplay後の遅延中に別画面へ進んだ場合、その画面を閉じない。
        NSString *name = NSStringFromClass([top class]);
        // MTGはMintegral(MTGVideoBaseViewController等)。MAX経由で配信されると
        // このVCが最前面にpresentされるため、既知の広告VCとして自動クローズ対象にする。
        // 報酬はALMintegralMediationAdapterRewardedDelegate側のconverted強制で成立させる
        // (ABInstallMintegralMAXRewardedHooks参照)。
        // UADSはUnity AdsのObjCブリッジ名(UADSViewControllerを実機で確認)。
        // UnityAds.接頭辞だけでは当たらず未知VCとして素通りしたため追加した。
        BOOL knownAdController = [name hasPrefix:@"AL"] || [name hasPrefix:@"PAG"] ||
            [name hasPrefix:@"UnityAds."] || [name hasPrefix:@"_TtC8UnityAds"] ||
            [name hasPrefix:@"UADS"] ||
            [name hasPrefix:@"Moloco"] || [name hasPrefix:@"MTG"];
        if (!knownAdController) {
            ABDebugLog(@"[AUTOCLOSE] skipping unrecognized presented controller %@", name);
            // 未知ネットワークの広告VCだった場合に備え、クラス構造を1回だけダンプして
            // 次回ログから対応可否を判断できるようにする(閉じはしない)。
            static NSMutableSet<NSString *> *dumpedUnrecognizedClassNames;
            static dispatch_once_t dumpedUnrecognizedOnceToken;
            dispatch_once(&dumpedUnrecognizedOnceToken, ^{
                dumpedUnrecognizedClassNames = [NSMutableSet set];
            });
            BOOL alreadyDumped;
            @synchronized (dumpedUnrecognizedClassNames) {
                alreadyDumped = [dumpedUnrecognizedClassNames containsObject:name];
                if (!alreadyDumped) {
                    [dumpedUnrecognizedClassNames addObject:name];
                }
            }
            if (!alreadyDumped) {
                ABLogAllMethods(name);
                ABLogAllProperties(name);
                ABLogAllIvars(name);
            }
            return;
        }
        // tokyo.plott.tes調査用: 強制dismissだけでは「早期スキップ」とみなされ報酬が付与
        // されないと実機で判明したため、まずdismiss対象のViewController(映像広告なら
        // ALAppLovinVideoViewController)の内部構造を1回だけダンプし、AVPlayer等を
        // 直接操作して動画終端までシークする手段がないか調査する。
        // dispatch_onceだと最初に表示された広告フォーマット(プレイアブル等)のクラスでしか
        // 診断が走らず、2回目以降の別フォーマット(映像広告のALAppLovinVideoViewController等)
        // を取りこぼすと判明したため、クラス名ごとに1回だけ診断する方式に変更する。
        static NSMutableSet<NSString *> *introspectedClassNames;
        static dispatch_once_t introspectedSetOnceToken;
        dispatch_once(&introspectedSetOnceToken, ^{
            introspectedClassNames = [NSMutableSet set];
        });
        NSString *topClassName = NSStringFromClass([top class]);
        BOOL alreadyIntrospected;
        @synchronized (introspectedClassNames) {
            alreadyIntrospected = [introspectedClassNames containsObject:topClassName];
            if (!alreadyIntrospected) {
                [introspectedClassNames addObject:topClassName];
            }
        }
        if (!alreadyIntrospected) {
            ABLogAllMethods(topClassName);
            ABLogAllProperties(topClassName);
            ABLogAllIvars(topClassName);
            // handleCloseButtonを呼んでも報酬が付与されなかったため、動画再生の実体を
            // 持っていそうな継承元クラスとcurrentAd(ALAdServerAd、広告データ本体)の構造も
            // 追加で調べる。
            Class superCls = class_getSuperclass([top class]);
            if (superCls) {
                NSString *superName = NSStringFromClass(superCls);
                ABDebugLog(@"[SCAN] %@ superclass = %@", topClassName, superName);
                ABLogAllMethods(superName);
                ABLogAllProperties(superName);
                ABLogAllIvars(superName);
            }
            if ([top respondsToSelector:@selector(currentAd)]) {
                id currentAd = ((id (*)(id, SEL))objc_msgSend)(top, @selector(currentAd));
                if (currentAd) {
                    NSString *adClassName = NSStringFromClass([currentAd class]);
                    ABDebugLog(@"[SCAN] currentAd class = %@", adClassName);
                    ABLogAllMethods(adClassName);
                    ABLogAllProperties(adClassName);
                }
            }
            // プレイアブル広告(UnityAds.WebViewContainerViewController)はそれ自体が
            // ほぼ空の薄いコンテナで、scheduleReportRewardTaskIfNeeded相当のメソッドを
            // 持たない。実際のWebView(VIEWDUMPで確認済みのUnityAds.ViewStateObservableWebView)
            // と、その時点でロード済みのUnityAds関連クラス一式を追加で調べ、報酬報告の
            // 実体(ブリッジ/リスナー等)がどこにあるか手がかりを探す。
            if ([topClassName rangeOfString:@"WebViewContainer"].location != NSNotFound) {
                ABLogClassesContainingSubstringNow(@"UnityAds");
                UIView *webView = ABFindSubviewClassNameContaining(top.view, @"WebView");
                if (webView) {
                    NSString *webViewClassName = NSStringFromClass([webView class]);
                    ABDebugLog(@"[SCAN] playable webview instance class = %@", webViewClassName);
                    ABLogAllMethods(webViewClassName);
                    ABLogAllProperties(webViewClassName);
                    ABLogAllIvars(webViewClassName);
                } else {
                    ABDebugLog(@"[SCAN] no WebView-named subview found under %@", topClassName);
                }
            }
        }
        // まずSDK自身の「完全視聴」フラグ群を強制し、scheduleReportRewardTaskIfNeededを
        // 直接呼んで報酬報告処理そのものを起動する(上記ABMAXForceRewardCompletionIfPossible
        // 参照)。avPlayerが使える広告フォーマットならシークも追加で試す。
        ABMAXForceRewardCompletionIfPossible(top);
        // プレイアブル(UnityAds.WebViewContainerViewController)は上記のVC自身の
        // フラグ・メソッドを持たないため、代わりにinitializerフックで捕まえておいた
        // ALUnityAdsRewardedDelegateへ直接完了通知を送り込む。
        // 動画VC(UADSViewController等)では早期に完了通知を送ると、表示直後の終了扱いで
        // MAX側の報酬報告が取り消され再生失敗になるケースを実機で確認したため送らない。
        // dismiss時にSDK自身が送る完了通知(エラー/スキップ状態)を状態強制フックで
        // 「完了」に寄せる形に委ねる。
        if ([topClassName rangeOfString:@"WebViewContainer"].location != NSNotFound) {
            ABMAXTryForceUnityAdsRewardedDelegateCompletion();
        }
        // Mintegralは外部dismissだとアダプタdelegateへdismissed/closed通知が来ず、
        // MAXからゲームへ終了通知が届かないままUIがフリーズするケースを実機で確認した。
        // 閉じた後に通知が来ていなければ、こちらからdismissed(converted=YES)→closedを送る。
        if ([topClassName hasPrefix:@"MTG"]) {
            ABMintegralDismissedCallbackSeen = NO;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                ABMAXTryForceMintegralRewardedDelegateCompletion();
            });
        }
        if (!ABMAXTrySeekVideoNearEndAndClose(top)) {
            // scheduleReportRewardTaskIfNeededが内部でタイマー(reportRewardTimer)を
            // 使っている可能性があるため、即座に閉じず少し待つ。早すぎるcloseは
            // ALMediatedFullscreenAd側のcancelRewardTaskを誘発し、せっかく起動した
            // 報酬報告を取り消してしまう懸念がある。
            ABDebugLog(@"[AUTOCLOSE] waiting for reward report to settle before closing %@", NSStringFromClass([top class]));
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                ABMAXCloseIfStillPresented(top);
            });
        }
    } else {
        ABDebugLog(@"[AUTOCLOSE] no presented view controller found to dismiss");
    }
}

static void ABMAXScheduleRewardedAutoClose(id ad) {
    // プレイアブル(UnityAds.WebViewContainerViewController)は映像広告のALBaseVideoViewController
    // と違い、報酬報告メソッドを自分自身で持っていない。実機のクラス一覧スキャンで
    // ALUnityAdsRewardedDelegate(AppLovin MAX自前のUnity Adsメディエーションアダプタ
    // delegate、Pangle用のALByteDanceRewardedVideoAdDelegateと同系統)を発見したため、
    // その構造(本物のUnityAdsShowDelegateプロトコルメソッド名)を調べる。あわせて
    // ad引数(ALMediatedFullscreenAd)自体がこのdelegateへの参照をivarとして保持して
    // いないかも1回だけ調べ、保持していれば直接completion系メソッドを呼べないか探る。
    ABLogAllMethods(@"ALUnityAdsRewardedDelegate");
    ABLogAllProperties(@"ALUnityAdsRewardedDelegate");
    ABLogAllIvars(@"ALUnityAdsRewardedDelegate");
    if (ad) {
        static NSMutableSet<NSString *> *introspectedAdClassNames;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            introspectedAdClassNames = [NSMutableSet set];
        });
        NSString *adClassName = NSStringFromClass([ad class]);
        BOOL already;
        @synchronized (introspectedAdClassNames) {
            already = [introspectedAdClassNames containsObject:adClassName];
            if (!already) {
                [introspectedAdClassNames addObject:adClassName];
            }
        }
        if (!already) {
            ABDebugLog(@"[SCAN] ad (didDisplayAd: argument) class = %@", adClassName);
            ABLogAllIvars(adClassName);
            ABLogAllProperties(adClassName);
        }
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        ABMAXAutoDismissPresentedViewController();
    });
}

static IMP ABOriginalMAUnityAdManagerDidDisplayAdForAutoCloseIMP = NULL;
/// MAUnityAdManager(アプリ側=Unity Plugin自身が実装するdelegate)のdidDisplayAd:を横取りし、
/// SDK自身が「表示開始」を認識した直後に自動クローズをスケジュールする。SDK自身の表示処理
/// (ViewControllerのpresent)は妨げないため、タイミング監視には正しく捕捉される。
static void AB_MAUnityAdManager_didDisplayAd_AutoClose(id self, SEL _cmd, id ad) {
    ABDebugLog(@"[AUTOCLOSE] MAUnityAdManager didDisplayAd: ad=%@ -> scheduling auto-dismiss", ad ? NSStringFromClass([ad class]) : @"nil");
    if (ABOriginalMAUnityAdManagerDidDisplayAdForAutoCloseIMP) {
        ((void (*)(id, SEL, id))ABOriginalMAUnityAdManagerDidDisplayAdForAutoCloseIMP)(self, _cmd, ad);
    }
    ABMAXScheduleRewardedAutoClose(ad);
}

// 実際にMARewardedAd.delegateとして渡されたクラスだけを観測する。
// クラス名でアプリを識別せず、元IMPをクラスごとのblockに閉じ込めて継承時の再帰を防ぐ。
static char ABMAXRewardedDisplayPendingKey;
static void ABMAXPrepareRewardedDelegate(id rewardedAd) {
    id delegate = ABGetDelegate(rewardedAd);
    if (!delegate) return;
    Class unity = NSClassFromString(@"MAUnityAdManager");
    if (unity && [delegate isKindOfClass:unity]) return; // 既存のUnity経路と二重予約しない
    SEL selector = NSSelectorFromString(@"didDisplayAd:");
    Class cls = object_getClass(delegate);
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return; // 任意通知を新規追加しない
    static NSMutableSet<NSValue *> *installed;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ installed = [NSMutableSet set]; });
    @synchronized (installed) {
        NSValue *key = [NSValue valueWithPointer:(__bridge const void *)cls];
        if (![installed containsObject:key]) {
            IMP original = method_getImplementation(method);
            IMP replacement = imp_implementationWithBlock(^(id receiver, id ad) {
                BOOL shouldClose = [ABMAXFormatKeyForAd(ad) isEqualToString:@"REWARDED"] &&
                    [objc_getAssociatedObject(receiver, &ABMAXRewardedDisplayPendingKey) boolValue];
                if (shouldClose) {
                    // showの多段委譲や同じ通知の再送でも一度だけ予約する。
                    objc_setAssociatedObject(receiver, &ABMAXRewardedDisplayPendingKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
                ((void (*)(id, SEL, id))original)(receiver, selector, ad);
                if (shouldClose) {
                    ABDebugLog(@"[AUTOCLOSE] rewarded delegate %@ didDisplayAd: -> scheduling auto-dismiss", NSStringFromClass([receiver class]));
                    ABMAXScheduleRewardedAutoClose(ad);
                }
            });
            const char *types = method_getTypeEncoding(method);
            if (!class_addMethod(cls, selector, replacement, types)) {
                method_setImplementation(class_getInstanceMethod(cls, selector), replacement);
            }
            [installed addObject:key];
            ABDebugLog(@"[INSTALL] %@.didDisplayAd: (rewarded delegate auto-close) -> OK", NSStringFromClass(cls));
        }
    }
    objc_setAssociatedObject(delegate, &ABMAXRewardedDisplayPendingKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static IMP ABOriginalMARewardedAdShowAdIMP = NULL;
static IMP ABOriginalMARewardedAdShowAdForPlacementIMP = NULL;
static IMP ABOriginalMARewardedAdShowAdForPlacementCustomDataIMP = NULL;
static void AB_MARewardedAd_ShowAd_Passthrough(id self, SEL _cmd) {
    ABMAXPrepareRewardedDelegate(self);
    ABDebugLog(@"[AUTOCLOSE] MARewardedAd showAd PASSTHROUGH(表示後に自動クローズ)");
    if (ABOriginalMARewardedAdShowAdIMP) {
        ((void (*)(id, SEL))ABOriginalMARewardedAdShowAdIMP)(self, _cmd);
    }
}
static void AB_MARewardedAd_ShowAdForPlacement_Passthrough(id self, SEL _cmd, id placement) {
    ABMAXPrepareRewardedDelegate(self);
    ABDebugLog(@"[AUTOCLOSE] MARewardedAd showAdForPlacement: PASSTHROUGH placement=%@", placement);
    if (ABOriginalMARewardedAdShowAdForPlacementIMP) {
        ((void (*)(id, SEL, id))ABOriginalMARewardedAdShowAdForPlacementIMP)(self, _cmd, placement);
    }
}
static void AB_MARewardedAd_ShowAdForPlacementCustomData_Passthrough(id self, SEL _cmd, id placement, id customData) {
    ABMAXPrepareRewardedDelegate(self);
    ABDebugLog(@"[AUTOCLOSE] MARewardedAd showAdForPlacement:customData: PASSTHROUGH placement=%@ customData=%@", placement, customData);
    if (ABOriginalMARewardedAdShowAdForPlacementCustomDataIMP) {
        ((void (*)(id, SEL, id, id))ABOriginalMARewardedAdShowAdForPlacementCustomDataIMP)(self, _cmd, placement, customData);
    }
}

/// ALUnityAdsRewardedDelegate(AppLovin MAX自前のUnity Adsメディエーションアダプタ用delegate、
/// 実機ダンプで-showDidStart:/-showDidClick:/-showDidReceiveReward:/-showDidComplete:with:/
/// -showDidFail:error:を発見済み)の生きたインスタンスを、initializer
/// -initWithParentAdapter:andNotify:をフックして捕まえておく。プレイアブル広告
/// (UnityAds.WebViewContainerViewController)はALBaseVideoViewControllerのような
/// 自前の報酬報告メソッドを持たないため、代わりにこのdelegateへ直接showDidReceiveReward:等を
/// 送り込んで報酬を成立させる。1個の広告フローにつき1個のインスタンスという前提で、
/// 直近1個だけを強参照で保持する(複数の広告が同時に飛ぶことは想定していない)。
static id ABCapturedUnityAdsRewardedDelegate = nil;
/// レガシー静的APIをパススルーした際のplacementId。delegateへ完了を強制送信する際に使う。
static id ABCapturedUnityAdsPlacementId = nil;

static IMP ABOriginalALUnityAdsRewardedDelegateInitIMP = NULL;
static id AB_ALUnityAdsRewardedDelegate_initWithParentAdapter_andNotify(id self, SEL _cmd, id parentAdapter, id notify) {
    id result = self;
    if (ABOriginalALUnityAdsRewardedDelegateInitIMP) {
        result = ((id (*)(id, SEL, id, id))ABOriginalALUnityAdsRewardedDelegateInitIMP)(self, _cmd, parentAdapter, notify);
    }
    ABDebugLog(@"[AUTOCLOSE] captured ALUnityAdsRewardedDelegate instance (parentAdapter=%@)", parentAdapter ? NSStringFromClass([parentAdapter class]) : @"nil");
    ABCapturedUnityAdsRewardedDelegate = result;
    return result;
}

/// 直前に捕まえたALUnityAdsRewardedDelegateに対し、showDidStart:→showDidReceiveReward:→
/// showDidComplete:with:の順で送る。各セレクタの引数の実際の型は不明だが
/// ABCallSelectorWithZeroFilledArgsが実行時のメソッド型エンコーディングに従って安全に
/// nil/0埋めするため、構造体のような想定外の大きい型でない限り安全に呼べる。
/// showDidClick:(クリックイベント)は、実際にクリックしていないのに広告ネットワーク側の
/// クリック計測を汚すことになるため、意図的に呼ばない。
static void ABMAXTryForceUnityAdsRewardedDelegateCompletion(void) {
    if (!ABCapturedUnityAdsRewardedDelegate) {
        ABDebugLog(@"[AUTOCLOSE] no captured ALUnityAdsRewardedDelegate instance to force-complete");
        return;
    }
    ABCallSelectorWithZeroFilledArgs(ABCapturedUnityAdsRewardedDelegate, NSSelectorFromString(@"showDidStart:"));
    ABCallSelectorWithZeroFilledArgs(ABCapturedUnityAdsRewardedDelegate, NSSelectorFromString(@"showDidReceiveReward:"));
    ABCallSelectorWithZeroFilledArgs(ABCapturedUnityAdsRewardedDelegate, NSSelectorFromString(@"showDidComplete:with:"));
    // 旧プロトコル(unityAdsShowComplete:withFinishState:)のアダプタ向け。自動クローズの
    // dismissでSDK自身が完了通知を送らない場合の保険として、捕捉済みplacementIdで送る。
    // SDK側の通知と重なった場合はアダプタ/MAX側の二重付与抑止に委ねる(ログで確認する)。
    ABCallDelegate1ThenInteger(ABCapturedUnityAdsRewardedDelegate,
                               NSSelectorFromString(@"unityAdsShowComplete:withFinishState:"),
                               ABCapturedUnityAdsPlacementId, 2 /* kUnityAdsFinishStateCompleted */);
}

/// MAX経由Unity Adsの報酬成立。表示はパススルーして実表示させ、自動クローズで早期に
/// dismissするとSDKは完了状態「スキップ」で通知してくるため、アダプタdelegateの完了通知を
/// 横取りして状態を常に「完了」に強制する(Mintegralのconverted強制と同じ考え方)。
/// 表示自体をブロックして偽通知する方式は、完了通知を遅らせてもゲーム側で再生失敗扱いに
/// なるケースを実機で確認したため、MAX経由では採用しない。
static IMP ABOriginalALUnityAdsShowCompleteLegacyIMP = NULL;
static void AB_ALUnityAdsRewardedDelegate_unityAdsShowComplete(id self, SEL _cmd, id placementId, NSInteger finishState) {
    ABDebugLog(@"[AUTOCLOSE] ALUnityAdsRewardedDelegate unityAdsShowComplete finishState=%ld -> forcing Completed", (long)finishState);
    if (ABOriginalALUnityAdsShowCompleteLegacyIMP) {
        ((void (*)(id, SEL, id, NSInteger))ABOriginalALUnityAdsShowCompleteLegacyIMP)(self, _cmd, placementId, 2 /* kUnityAdsFinishStateCompleted */);
    }
}
/// unityAdsShowStart:は素通ししつつ、SDK自身の表示開始タイミングをログに残す。
static IMP ABOriginalALUnityAdsShowStartIMP = NULL;
static void AB_ALUnityAdsRewardedDelegate_unityAdsShowStart(id self, SEL _cmd, id placementId) {
    ABDebugLog(@"[AUTOCLOSE] ALUnityAdsRewardedDelegate unityAdsShowStart placementId=%@", placementId);
    if (ABOriginalALUnityAdsShowStartIMP) {
        ((void (*)(id, SEL, id))ABOriginalALUnityAdsShowStartIMP)(self, _cmd, placementId);
    }
}
/// unityAdsShowFailed:...も素通ししつつログに残す。dismiss時にSDKが完了と失敗の
/// どちらを送ってくるかで切り分けが変わるため。
static IMP ABOriginalALUnityAdsShowFailedIMP = NULL;
static void AB_ALUnityAdsRewardedDelegate_unityAdsShowFailed(id self, SEL _cmd, id placementId, id error, id message) {
    ABDebugLog(@"[AUTOCLOSE] ALUnityAdsRewardedDelegate unityAdsShowFailed placementId=%@ error=%@ message=%@", placementId, error, message);
    if (ABOriginalALUnityAdsShowFailedIMP) {
        ((void (*)(id, SEL, id, id, id))ABOriginalALUnityAdsShowFailedIMP)(self, _cmd, placementId, error, message);
    }
}
static IMP ABOriginalALUnityAdsShowDidCompleteIMP = NULL;
static void AB_ALUnityAdsRewardedDelegate_showDidComplete(id self, SEL _cmd, id ad, NSInteger finishState) {
    ABDebugLog(@"[AUTOCLOSE] ALUnityAdsRewardedDelegate showDidComplete finishState=%ld -> forcing Completed", (long)finishState);
    if (ABOriginalALUnityAdsShowDidCompleteIMP) {
        ((void (*)(id, SEL, id, NSInteger))ABOriginalALUnityAdsShowDidCompleteIMP)(self, _cmd, ad, 2 /* UADSShowFinishStateCompleted */);
    }
}

static void ABInstallMAXRewardedAutoClose(void) {
    Class rewardedCls = NSClassFromString(@"MARewardedAd");
    ABLogSwizzle(@"MARewardedAd.showAd (auto-close mode)",
                 ABSwizzleInstanceMethodKeepingOriginal(rewardedCls, NSSelectorFromString(@"showAd"), (IMP)AB_MARewardedAd_ShowAd_Passthrough, kTypesVoid, &ABOriginalMARewardedAdShowAdIMP));
    ABLogSwizzle(@"MARewardedAd.showAdForPlacement: (auto-close mode)",
                 ABSwizzleInstanceMethodKeepingOriginal(rewardedCls, NSSelectorFromString(@"showAdForPlacement:"), (IMP)AB_MARewardedAd_ShowAdForPlacement_Passthrough, kTypesArg, &ABOriginalMARewardedAdShowAdForPlacementIMP));
    ABLogSwizzle(@"MARewardedAd.showAdForPlacement:customData: (auto-close mode)",
                 ABSwizzleInstanceMethodKeepingOriginal(rewardedCls, NSSelectorFromString(@"showAdForPlacement:customData:"), (IMP)AB_MARewardedAd_ShowAdForPlacementCustomData_Passthrough, kTypesArgArg, &ABOriginalMARewardedAdShowAdForPlacementCustomDataIMP));

    Class delegateCls = NSClassFromString(@"MAUnityAdManager");
    if (delegateCls) {
        ABLogSwizzle(@"MAUnityAdManager.didDisplayAd: (auto-close hook)",
                     ABSwizzleInstanceMethodKeepingOriginal(delegateCls, NSSelectorFromString(@"didDisplayAd:"), (IMP)AB_MAUnityAdManager_didDisplayAd_AutoClose, kTypesArg, &ABOriginalMAUnityAdManagerDidDisplayAdForAutoCloseIMP));
    }

    // プレイアブル広告のUnity Ads経路用。-initWithParentAdapter:andNotify:はshow呼び出しより
    // 前に実行される(リスナーのセットアップ)ため、ここで早めにフックしておく必要がある
    // (didDisplayAd:が発火してから初めてフックしても、そのインスタンスはもう作られた後で遅い)。
    Class unityDelegateCls = NSClassFromString(@"ALUnityAdsRewardedDelegate");
    if (unityDelegateCls) {
        ABLogSwizzle(@"ALUnityAdsRewardedDelegate.initWithParentAdapter:andNotify: (capture)",
                     ABSwizzleInstanceMethodKeepingOriginal(unityDelegateCls, NSSelectorFromString(@"initWithParentAdapter:andNotify:"), (IMP)AB_ALUnityAdsRewardedDelegate_initWithParentAdapter_andNotify, kTypesIdArgArg, &ABOriginalALUnityAdsRewardedDelegateInitIMP));
        // 完了状態の強制。アダプタの世代で旧/新どちらのプロトコルか変わるため、
        // 実装している方だけをフックする(無い方を試みるとNGログが毎回出る)。
        SEL legacyStartSel = NSSelectorFromString(@"unityAdsShowStart:");
        if ([unityDelegateCls instancesRespondToSelector:legacyStartSel]) {
            ABLogSwizzle(@"ALUnityAdsRewardedDelegate.unityAdsShowStart: (log)",
                         ABSwizzleInstanceMethodKeepingOriginal(unityDelegateCls, legacyStartSel, (IMP)AB_ALUnityAdsRewardedDelegate_unityAdsShowStart, kTypesArg, &ABOriginalALUnityAdsShowStartIMP));
        }
        SEL legacyFailedSel = NSSelectorFromString(@"unityAdsShowFailed:withError:withMessage:");
        if ([unityDelegateCls instancesRespondToSelector:legacyFailedSel]) {
            ABLogSwizzle(@"ALUnityAdsRewardedDelegate.unityAdsShowFailed:withError:withMessage: (log)",
                         ABSwizzleInstanceMethodKeepingOriginal(unityDelegateCls, legacyFailedSel, (IMP)AB_ALUnityAdsRewardedDelegate_unityAdsShowFailed, kTypesArgArgArg, &ABOriginalALUnityAdsShowFailedIMP));
        }
        SEL legacyCompleteSel = NSSelectorFromString(@"unityAdsShowComplete:withFinishState:");
        if ([unityDelegateCls instancesRespondToSelector:legacyCompleteSel]) {
            ABLogSwizzle(@"ALUnityAdsRewardedDelegate.unityAdsShowComplete:withFinishState: (force Completed)",
                         ABSwizzleInstanceMethodKeepingOriginal(unityDelegateCls, legacyCompleteSel, (IMP)AB_ALUnityAdsRewardedDelegate_unityAdsShowComplete, kTypesArgInteger, &ABOriginalALUnityAdsShowCompleteLegacyIMP));
        }
        SEL newCompleteSel = NSSelectorFromString(@"showDidComplete:with:");
        if ([unityDelegateCls instancesRespondToSelector:newCompleteSel]) {
            ABLogSwizzle(@"ALUnityAdsRewardedDelegate.showDidComplete:with: (force Completed)",
                         ABSwizzleInstanceMethodKeepingOriginal(unityDelegateCls, newCompleteSel, (IMP)AB_ALUnityAdsRewardedDelegate_showDidComplete, kTypesArgInteger, &ABOriginalALUnityAdsShowDidCompleteIMP));
        }
    }

    // Mintegral経由のMAXリワード用。delegate生成より前にフックしておく必要があるため、
    // Unity用キャプチャと同じタイミング(インストールパス毎)で試みる。
    ABInstallMintegralMAXRewardedHooks();
}

/// AdMob起動時広告。表示を止めた後も終了通知を返し、起動画面の待機を解除する。
/// GADInterstitialAdとは別クラスなので個別にフックする。
static void AB_GADAppOpenAd_present(id self, SEL _cmd, id viewController) {
    ABLogBlocked(self, _cmd);
    SEL getter = NSSelectorFromString(@"fullScreenContentDelegate");
    id delegate = [self respondsToSelector:getter] ? ((id (*)(id, SEL))objc_msgSend)(self, getter) : nil;
    ABDebugLog(@"[CALLBACK] GADAppOpenAd.fullScreenContentDelegate = %@", delegate ? NSStringFromClass([delegate class]) : @"nil");
    dispatch_async(dispatch_get_main_queue(), ^{
        ABCallDelegate1(delegate, NSSelectorFromString(@"adWillPresentFullScreenContent:"), self);
        ABCallDelegate1(delegate, NSSelectorFromString(@"adWillDismissFullScreenContent:"), self);
        ABCallDelegate1(delegate, NSSelectorFromString(@"adDidDismissFullScreenContent:"), self);
    });
}

/// AdMobの報酬ハンドラだけではメディエーション側の表示/終了状態が更新されない。
/// fullScreenContentDelegateへ表示→報酬→終了を通知する。SDKのロードや通信には触れない。
static void AB_GADRewardedAd_present(id self, SEL _cmd, id viewController, void (^handler)(void)) {
    ABLogBlocked(self, _cmd);
    SEL getter = NSSelectorFromString(@"fullScreenContentDelegate");
    id delegate = [self respondsToSelector:getter] ? ((id (*)(id, SEL))objc_msgSend)(self, getter) : nil;
    ABDebugLog(@"[REWARD]   GADRewardedAd.fullScreenContentDelegate = %@", delegate ? NSStringFromClass([delegate class]) : @"nil");
    // 実際のpresent同様、show呼出しから戻ってからメインキューで通知する。
    // 広告・delegate・報酬ハンドラは通知が終わるまでブロックで保持する。
    dispatch_async(dispatch_get_main_queue(), ^{
        ABCallDelegate1(delegate, NSSelectorFromString(@"adWillPresentFullScreenContent:"), self);
        if (handler) {
            ABDebugLog(@"[REWARD]   GADRewardedAd invoking reward handler");
            handler();
        }
        ABCallDelegate1(delegate, NSSelectorFromString(@"adWillDismissFullScreenContent:"), self);
        ABCallDelegate1(delegate, NSSelectorFromString(@"adDidDismissFullScreenContent:"), self);
    });
}

/// Meta Audience Network FBRewardedVideoAd。
static void ABNotifyFBRewardDelegate(id self) {
    id delegate = ABGetDelegate(self);
    ABCallDelegate1(delegate, NSSelectorFromString(@"rewardedVideoAdVideoComplete:"), nil);
    ABCallDelegate1(delegate, NSSelectorFromString(@"rewardedVideoAdDidClose:"), nil);
}
static void AB_FBRewardedVideoAd_showAdFromRootViewController(id self, SEL _cmd, id vc) {
    ABLogBlocked(self, _cmd);
    ABNotifyFBRewardDelegate(self);
}
static void AB_FBRewardedVideoAd_showAdFromRootViewController_animated(id self, SEL _cmd, id vc, BOOL animated) {
    ABLogBlocked(self, _cmd);
    ABNotifyFBRewardDelegate(self);
}

/// 新しいUnity Adsのインタースティシャル。delegateはUnityAdsShowDelegateではなく
/// UADSInterstitialShowDelegate。第1引数は広告オブジェクト自身で、placementIdではない。
/// ISUADSInterstitialShowDelegateの実装では完了状態はログ用で、終了処理は状態によらない。
static void AB_UADSInterstitialAd_show_delegate(id self, SEL _cmd, id viewController, id delegate) {
    ABLogBlocked(self, _cmd);
    dispatch_async(dispatch_get_main_queue(), ^{
        ABCallDelegate1(delegate, NSSelectorFromString(@"showDidStart:"), self);
        ABCallDelegate1ThenInteger(delegate, NSSelectorFromString(@"showDidComplete:with:"), self, 2);
    });
}

/// Unity Ads本体(UADSRewardedAd)。show:delegate:の第2引数にそのままdelegateが渡ってくるので、
/// self.delegateを探す必要はない。新APIのUADSRewardedShowDelegateは
/// showDidStart:/showDidReceiveReward:/showDidComplete:with:で、MAXアダプタの
/// ALUnityAdsRewardedDelegateもこれを実装する(AppLovin公式アダプタの公開ソースで確認)。
/// MAXブリッジ経由では表示を止めずパススルーし、自動クローズ+完了状態強制に委ねる
/// (ブロック+偽通知では再生失敗扱いになるケースを実機で確認)。直接利用では
/// showDidReceiveReward:とshowDidComplete:with:の両方を送る(どちらで報酬を送るかは
/// 受け手側設定で切り替わるため)。旧プロトコルしか実装しないdelegateには候補通知を使う。
static IMP ABOriginalUADSRewardedAdShowDelegateIMP = NULL;
static void AB_UADSRewardedAd_show_delegate(id self, SEL _cmd, id viewController, id delegate) {
    if (ABDelegateLooksLikeMAXBridge(delegate)) {
        ABDebugLog(@"[AUTOCLOSE] UADSRewardedAd show:delegate: PASSTHROUGH (MAX bridging delegate %@)", NSStringFromClass([delegate class]));
        if (ABOriginalUADSRewardedAdShowDelegateIMP) {
            ((void (*)(id, SEL, id, id))ABOriginalUADSRewardedAdShowDelegateIMP)(self, _cmd, viewController, delegate);
        }
        return;
    }
    ABLogBlocked(self, _cmd);
    if ([delegate respondsToSelector:NSSelectorFromString(@"showDidStart:")]) {
        ABCallDelegate1(delegate, NSSelectorFromString(@"showDidStart:"), self);
        dispatch_async(dispatch_get_main_queue(), ^{
            ABCallDelegate1(delegate, NSSelectorFromString(@"showDidReceiveReward:"), self);
            ABCallDelegate1ThenInteger(delegate, NSSelectorFromString(@"showDidComplete:with:"), self, 2 /* UADSShowFinishStateCompleted */);
        });
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        ABCallDelegate1(delegate, NSSelectorFromString(@"unityAdsShowStart:"), nil);
        ABCallDelegate1ThenInteger(delegate, NSSelectorFromString(@"unityAdsShowComplete:withFinishState:"), nil, 2 /* kUnityAdsFinishStateCompleted */);
        ABCallDelegate1(delegate, NSSelectorFromString(@"unityAdsShowComplete:"), nil);
    });
}

/// ironSourceのUnity Adsアダプタ。Swift内部の表示呼出しはUnityAdsのObjC入口を
/// 経由しない場合があるため、メディエーションの表示トリガーを直接止める。
/// IPA内のISInterstitialAdapterDelegateで確認した引数なしの通知だけを送る。
static void AB_ISUnityAdsAdapter_showInterstitial(id self, SEL _cmd, id vc, id config, id delegate) {
    ABLogBlocked(self, _cmd);
    dispatch_async(dispatch_get_main_queue(), ^{
        for (NSString *name in @[@"adapterInterstitialDidOpen", @"adapterInterstitialDidShow", @"adapterInterstitialDidClose"]) {
            SEL callback = NSSelectorFromString(name);
            if ([delegate respondsToSelector:callback]) {
                ABDebugLog(@"[CALLBACK] %@ %@", NSStringFromClass([delegate class]), name);
                ((void (*)(id, SEL))objc_msgSend)(delegate, callback);
            }
        }
    });
}

/// optionsを省略するUnity Ads静的API。2048 v4.0.8のUnityFramework内で
/// +show:placementId:showDelegate: (v40@0:8@16@24@32)を確認。
/// Swift内部で別のshowへ直接委譲される場合、options付きのObjC入口のフックだけでは
/// 捕捉できない。ロード/初期化には触れず、この表示入口自体を止める。
static IMP ABOriginalUnityAdsShowPlacementShowDelegateIMP = NULL;
static void AB_UnityAdsClass_show_placementId_showDelegate(id self, SEL _cmd, id viewController, id placementId, id showDelegate) {
    if (ABDelegateLooksLikeMAXBridge(showDelegate)) {
        // MAXアダプタ(ALUnityAdsRewardedDelegate)経由。表示をブロックして偽通知する方式は、
        // 完了通知を遅らせて表示登録の後にしてもゲーム側で「再生失敗」扱いになるケースを
        // 実機で確認したため、表示はパススルーして自動クローズ+完了状態強制に委ねる。
        ABDebugLog(@"[AUTOCLOSE] UnityAds show:placementId:showDelegate: PASSTHROUGH (MAX bridging delegate %@)", NSStringFromClass([showDelegate class]));
        ABCapturedUnityAdsPlacementId = placementId;
        if (ABOriginalUnityAdsShowPlacementShowDelegateIMP) {
            ((void (*)(id, SEL, id, id, id))ABOriginalUnityAdsShowPlacementShowDelegateIMP)(self, _cmd, viewController, placementId, showDelegate);
        }
        return;
    }
    ABLogBlocked(self, _cmd);
    // showから戻った後、メインキューで正規の開始→完了を一度ずつ通知する。
    // placementIdとdelegateはブロックで保持する。クリック/ロード完了は捏造しない。
    dispatch_async(dispatch_get_main_queue(), ^{
        ABCallDelegate1(showDelegate, NSSelectorFromString(@"unityAdsShowStart:"), placementId);
        ABCallDelegate1ThenInteger(showDelegate, NSSelectorFromString(@"unityAdsShowComplete:withFinishState:"), placementId, 2 /* kUnityAdsShowCompletionStateCompleted */);
    });
}

/// Unity Ads本体のレガシー静的API `+[UnityAds show:placementId:options:showDelegate:]`。
/// 第4引数がdelegate。素のUnityAdsShowDelegateプロトコル(unityAdsShowStart:/
/// unityAdsShowComplete:withState:、Unity公式ドキュメントに基づく)を第一候補として試すが、
/// Godusでは実際に渡ってくるdelegateがゲーム自身の実装ではなく、ironSourceのAdQuality計測
/// レイヤー(実測クラス名`SMLDelegate`、`ISAdQualityAdDelegate`のサブクラス)だった。
/// SMLDelegate自身への通知だけでは報酬が付与されず、実機診断の結果、ivar `_strongDelegate`が
/// 実際のメディエーションアダプタ本体(実測: `ISUnityAdsRewardedVideoDelegate`)を保持して
/// いることが判明。これに対しunityAdsAdLoaded:(ロード完了)→unityAdsShowStart:(表示開始)→
/// unityAdsShowComplete:withFinishState:(表示完了)の順で送ることで実機での報酬付与を確認した。
/// finishStateの正しい値(UnityAdsFinishStateのenum)は未確証のため、候補値0/1/2を順に送る。
/// ivar名`_strongDelegate`はSDKバージョン依存の可能性があるため存在確認してから使う。
static IMP ABOriginalUnityAdsShowPlacementOptionsShowDelegateIMP = NULL;
static void AB_UnityAdsClass_show_placementId_options_showDelegate(id self, SEL _cmd, id viewController, id placementId, id options, id showDelegate) {
    if (ABDelegateLooksLikeMAXBridge(showDelegate)) {
        // MAXアダプタ(ALUnityAdsRewardedDelegate)経由。optionsなし版と同理由で表示は
        // パススルーし、自動クローズ+完了状態強制に委ねる。候補セレクタの総当たりや
        // _strongDelegate経路はこのdelegateには不要なため行わない。
        ABDebugLog(@"[AUTOCLOSE] UnityAds show:placementId:options:showDelegate: PASSTHROUGH (MAX bridging delegate %@)", NSStringFromClass([showDelegate class]));
        ABCapturedUnityAdsPlacementId = placementId;
        if (ABOriginalUnityAdsShowPlacementOptionsShowDelegateIMP) {
            ((void (*)(id, SEL, id, id, id, id))ABOriginalUnityAdsShowPlacementOptionsShowDelegateIMP)(self, _cmd, viewController, placementId, options, showDelegate);
        }
        return;
    }
    ABLogBlocked(self, _cmd);
    ABCallDelegate1(showDelegate, NSSelectorFromString(@"unityAdsShowStart:"), placementId);
    ABCallDelegate1ThenInteger(showDelegate, NSSelectorFromString(@"unityAdsShowComplete:withState:"), placementId, 2 /* kUnityShowCompletionStateCompleted */);
    ABCallDelegate1(showDelegate, NSSelectorFromString(@"unityAdsShowComplete:"), placementId);
    ABCallDelegate1ThenInteger(showDelegate, NSSelectorFromString(@"unityAdsShowComplete:withFinishState:"), placementId, 2 /* kUnityAdsFinishStateCompleted */);
    ABCallDelegate1ThenInteger(showDelegate, NSSelectorFromString(@"unityAdsDidFinish:withFinishState:"), placementId, 2 /* kUnityAdsFinishStateCompleted */);

    Ivar strongDelegateIvar = class_getInstanceVariable([showDelegate class], "_strongDelegate");
    if (strongDelegateIvar) {
        id strongDelegate = object_getIvar(showDelegate, strongDelegateIvar);
        if (strongDelegate) {
            ABCallDelegate1(strongDelegate, NSSelectorFromString(@"unityAdsAdLoaded:"), placementId);
            ABCallDelegate1(strongDelegate, NSSelectorFromString(@"unityAdsShowStart:"), placementId);
            for (NSInteger state = 0; state <= 2; state++) {
                ABCallDelegate1ThenInteger(strongDelegate, NSSelectorFromString(@"unityAdsShowComplete:withFinishState:"), placementId, state);
            }
        }
    }
}

/// MolocoSDK PublisherFullscreenAd。rewardedDelegate/interstitialDelegateのivarを直接読む。
/// プロトコルの正確なメソッド名は確証が薄いため、名前の異なりうる複数候補を試す。
static void ABNotifyMolocoDelegate(id self) {
    id rewardedDelegate = nil;
    if ([self respondsToSelector:@selector(rewardedDelegate)]) {
        rewardedDelegate = ((id (*)(id, SEL))objc_msgSend)(self, @selector(rewardedDelegate));
    }
    id interstitialDelegate = nil;
    if ([self respondsToSelector:@selector(interstitialDelegate)]) {
        interstitialDelegate = ((id (*)(id, SEL))objc_msgSend)(self, @selector(interstitialDelegate));
    }
    ABDebugLog(@"[REWARD]   Moloco rewardedDelegate=%@ interstitialDelegate=%@",
               rewardedDelegate ? NSStringFromClass([rewardedDelegate class]) : @"nil",
               interstitialDelegate ? NSStringFromClass([interstitialDelegate class]) : @"nil");
    ABCallDelegate1(rewardedDelegate, NSSelectorFromString(@"didRewardUser:"), nil);
    ABCallDelegate1(rewardedDelegate, NSSelectorFromString(@"didHide:"), nil);
    ABCallDelegate1(interstitialDelegate, NSSelectorFromString(@"didHide:"), nil);
}
/// tokyo.plott.tesの実機検証で、MolocoSDK.PublisherFullscreenAdがAppLovin MAXの
/// Molocoメディエーションアダプタ経由で使われているケース(rewardedDelegateの実クラスが
/// "AppLovinMediationMolocoAdapter.MolocoRewardedAdapterDelegate")を確認した。この場合
/// Moloco公式ドキュメント通りのdelegateプロトコル名(didRewardUser:/didHide:)を一切
/// 実装しておらず、ブロック+偽delegate通知では報酬が付与されないどころか、実際の広告が
/// 一切表示されないままゲーム側が広告完了コールバックを待ち続け、UIがフリーズする不具合が
/// 実機で発生した(BGMは鳴り続けるがタップに無反応になる症状と一致)。この場合はブロック
/// せず元の実装に任せ、MAUnityAdManager.didDisplayAd:フックに処理を委ねる。それ以外
/// (アプリ自身のMoloco SDK直接利用)は従来通りブロック+偽delegate通知を使う。
static BOOL ABMolocoShouldPassthrough(id self) {
    id rewardedDelegate = nil;
    if ([self respondsToSelector:@selector(rewardedDelegate)]) {
        rewardedDelegate = ((id (*)(id, SEL))objc_msgSend)(self, @selector(rewardedDelegate));
    }
    id interstitialDelegate = nil;
    if ([self respondsToSelector:@selector(interstitialDelegate)]) {
        interstitialDelegate = ((id (*)(id, SEL))objc_msgSend)(self, @selector(interstitialDelegate));
    }
    return ABDelegateLooksLikeMAXBridge(rewardedDelegate) || ABDelegateLooksLikeMAXBridge(interstitialDelegate);
}

static IMP ABOriginalMolocoShowFromIMP = NULL;
static IMP ABOriginalMolocoShowFromMutedIMP = NULL;
static void AB_Moloco_showFrom(id self, SEL _cmd, id vc) {
    if (ABMolocoShouldPassthrough(self)) {
        ABDebugLog(@"[AUTOCLOSE] MolocoSDK.PublisherFullscreenAd showFrom: PASSTHROUGH (MAX bridging delegate)");
        if (ABOriginalMolocoShowFromIMP) {
            ((void (*)(id, SEL, id))ABOriginalMolocoShowFromIMP)(self, _cmd, vc);
        }
        return;
    }
    ABLogBlocked(self, _cmd);
    ABNotifyMolocoDelegate(self);
}
static void AB_Moloco_showFrom_muted(id self, SEL _cmd, id vc, BOOL muted) {
    if (ABMolocoShouldPassthrough(self)) {
        ABDebugLog(@"[AUTOCLOSE] MolocoSDK.PublisherFullscreenAd showFrom:muted: PASSTHROUGH (MAX bridging delegate)");
        if (ABOriginalMolocoShowFromMutedIMP) {
            ((void (*)(id, SEL, id, BOOL))ABOriginalMolocoShowFromMutedIMP)(self, _cmd, vc, muted);
        }
        return;
    }
    ABLogBlocked(self, _cmd);
    ABNotifyMolocoDelegate(self);
}

/// AdSurgeSDK。プロトコルの正確なメソッド名は確証が薄いため、AppLovin MAXと同様の
/// MAAdDelegate風の命名パターンを想定してベストエフォートで試す。
static void ABNotifyAdSurgeDelegate(id self, BOOL grantReward) {
    id delegate = ABGetDelegate(self);
    ABCallDelegate1(delegate, NSSelectorFromString(@"didDisplayAd:"), nil);
    if (grantReward) {
        ABCallDelegate2(delegate, NSSelectorFromString(@"didRewardUserForAd:withReward:"), nil, nil);
    }
    ABCallDelegate1(delegate, NSSelectorFromString(@"didHideAd:"), nil);
}
static void AB_AdSurge_showAdFromRootViewController_Reward(id self, SEL _cmd, id vc) {
    ABLogBlocked(self, _cmd);
    ABNotifyAdSurgeDelegate(self, YES);
}
static void AB_AdSurge_showAdFromRootViewController_customData_Reward(id self, SEL _cmd, id vc, id customData) {
    ABLogBlocked(self, _cmd);
    ABNotifyAdSurgeDelegate(self, YES);
}
static void AB_AdSurge_showAdFromRootViewController_NoReward(id self, SEL _cmd, id vc) {
    ABLogBlocked(self, _cmd);
    ABNotifyAdSurgeDelegate(self, NO);
}
static void AB_AdSurge_showAdFromRootViewController_customData_NoReward(id self, SEL _cmd, id vc, id customData) {
    ABLogBlocked(self, _cmd);
    ABNotifyAdSurgeDelegate(self, NO);
}

/// Smaato(SmaatoSDKInterstitial/SmaatoSDKRewardedAds、Appodealのメディエーション先の一つ)。
/// SMAInterstitial/SMARewardedInterstitialとも表示トリガーはshowFromViewController:で共通。
/// リワードのdelegateコールバック名はrewardedVideoPresenterDidComplete:と推測(確証はベストエフォート)。
static void AB_Smaato_showFromViewController_NoReward(id self, SEL _cmd, id vc) {
    ABLogBlocked(self, _cmd);
    id delegate = ABGetDelegate(self);
    ABCallDelegate1(delegate, NSSelectorFromString(@"adPresenterDisplayed:"), nil);
    ABCallDelegate1(delegate, NSSelectorFromString(@"adPresenterCompleted:"), nil);
}
static void AB_Smaato_showFromViewController_Reward(id self, SEL _cmd, id vc) {
    ABLogBlocked(self, _cmd);
    id delegate = ABGetDelegate(self);
    ABCallDelegate1(delegate, NSSelectorFromString(@"rewardedVideoPresenterWillAppear:"), nil);
    ABCallDelegate1(delegate, NSSelectorFromString(@"rewardedVideoPresenterDidAppear:"), nil);
    ABCallDelegate1(delegate, NSSelectorFromString(@"rewardedVideoPresenterDidComplete:"), nil);
    ABCallDelegate1(delegate, NSSelectorFromString(@"adPresenterCompleted:"), nil);
}

/// Pangle(ByteDance/TikTok系、Snowで実機確認)。表示トリガーはPAGInterstitialAd/PAGRewardedAd
/// 共通で`presentFromRootViewController:`(Pangle公式ドキュメントに基づく)。Snowでは
/// インタースティシャルのクラス名が現行の`PAGInterstitialAd`ではなく旧世代命名の
/// `PAGLInterstitialAd`("L"付き)だったため両方を対象にする。delegateプロトコル名
/// (`adDidPresentFullScreen:`/`adDidDismissFullScreen:`/`rewardedAd:userEarnedReward:`)は
/// 公式ドキュメントに基づくが確証はベストエフォート。
static void AB_Pangle_presentFromRootViewController_NoReward(id self, SEL _cmd, id vc) {
    ABLogBlocked(self, _cmd);
    id delegate = ABGetDelegate(self);
    ABCallDelegate1(delegate, NSSelectorFromString(@"adDidPresentFullScreen:"), self);
    ABCallDelegate1(delegate, NSSelectorFromString(@"adDidDismissFullScreen:"), self);
}
static void AB_Pangle_presentFromRootViewController_Reward(id self, SEL _cmd, id vc) {
    ABLogBlocked(self, _cmd);
    id delegate = ABGetDelegate(self);
    ABCallDelegate1(delegate, NSSelectorFromString(@"adDidPresentFullScreen:"), self);
    ABCallDelegate1ThenBool(delegate, NSSelectorFromString(@"rewardedAd:userEarnedReward:"), self, YES);
    ABCallDelegate1(delegate, NSSelectorFromString(@"adDidDismissFullScreen:"), self);
}

/// tokyo.plott.tesの実機検証で、PAGRewardedAdがアプリ自身のPangle SDK直接利用ではなく
/// AppLovin MAXのPangleメディエーションアダプタ経由で使われているケースを確認した。この
/// 場合delegateの実クラスは"ALByteDanceRewardedVideoAdDelegate"のようなAppLovin自前の
/// ブリッジクラス("AL"プレフィックス)で、Pangle公式ドキュメント通りのdelegateプロトコル名
/// (adDidPresentFullScreen:等)を一切実装しておらず、上のAB_Pangle_presentFromRootViewController_Reward
/// (ブロック+偽delegate通知)では報酬が付与されない。この場合はブロックせず元の実装に
/// 任せ、MAUnityAdManager.didDisplayAd:フック(ABMAXAutoDismissPresentedViewController、
/// MARewardedAd用に実装済み)に処理を委ねる。delegateが"AL"プレフィックスでない場合
/// (Snowで確認したような、アプリ自身のPangle SDK直接利用)は従来通りブロック+偽delegate
/// 通知を使う。
static IMP ABOriginalPAGRewardedAdPresentFromRootViewControllerIMP = NULL;
static void AB_PAGRewardedAd_presentFromRootViewController_Conditional(id self, SEL _cmd, id vc) {
    id delegate = ABGetDelegate(self);
    if (ABDelegateLooksLikeMAXBridge(delegate)) {
        ABDebugLog(@"[AUTOCLOSE] PAGRewardedAd presentFromRootViewController: PASSTHROUGH (MAX bridging delegate %@)", NSStringFromClass([delegate class]));
        if (ABOriginalPAGRewardedAdPresentFromRootViewControllerIMP) {
            ((void (*)(id, SEL, id))ABOriginalPAGRewardedAdPresentFromRootViewControllerIMP)(self, _cmd, vc);
        }
        return;
    }
    AB_Pangle_presentFromRootViewController_Reward(self, _cmd, vc);
}

/// Vungle Ads SDK(新API、名前空間`VungleAdsSDK`、Snowで実機確認)。Swift実装で
/// `func present(with viewController: UIViewController)`のObjective-Cブリッジ名は
/// Swiftの命名規則から`presentWith:`と推測されるが確証は薄いため、`present:`も併せて
/// 試す。delegateの報酬通知(`rewardedAdDidRewardUser:`)はVungle公式ドキュメントに基づく。
static void AB_VungleAdsSDK_presentWith_NoReward(id self, SEL _cmd, id vc) {
    ABLogBlocked(self, _cmd);
    id delegate = ABGetDelegate(self);
    ABCallDelegate1(delegate, NSSelectorFromString(@"interstitialAdDidPresent:"), self);
    ABCallDelegate1(delegate, NSSelectorFromString(@"interstitialAdDidClose:"), self);
}
static void AB_VungleAdsSDK_presentWith_Reward(id self, SEL _cmd, id vc) {
    ABLogBlocked(self, _cmd);
    id delegate = ABGetDelegate(self);
    ABCallDelegate1(delegate, NSSelectorFromString(@"rewardedAdDidPresent:"), self);
    ABCallDelegate1(delegate, NSSelectorFromString(@"rewardedAdDidRewardUser:"), self);
    ABCallDelegate1(delegate, NSSelectorFromString(@"rewardedAdDidClose:"), self);
}

/// GFP(NAVER/LINE系列の自社広告プラットフォーム"Global Fit Platform"、Snowで実機確認。
/// iマークのリンク先がterms.line.meだったことから正体を特定)。実機でのメソッド一覧ダンプにより
/// 表示トリガーは`show:`(showFromRootViewController:ではない)、delegate通知は
/// interstitialAdDidStart:/interstitialAdDidComplete:/interstitialAdDidClose:、
/// rewardedAdDidStart:/rewardedAdAdaptor:didCompleteWithReward:/rewardedAdDidClose:と
/// 確認済み(確度は高い)。
static void AB_GFPInterstitialAd_show(id self, SEL _cmd, id vc) {
    ABLogBlocked(self, _cmd);
    id delegate = ABGetDelegate(self);
    ABCallDelegate1(delegate, NSSelectorFromString(@"interstitialAdDidStart:"), self);
    ABCallDelegate1(delegate, NSSelectorFromString(@"interstitialAdDidComplete:"), self);
    ABCallDelegate1(delegate, NSSelectorFromString(@"interstitialAdDidClose:"), self);
}
static void AB_GFPRewardedAd_show(id self, SEL _cmd, id vc) {
    ABLogBlocked(self, _cmd);
    id delegate = ABGetDelegate(self);
    ABCallDelegate1(delegate, NSSelectorFromString(@"rewardedAdDidStart:"), self);
    ABCallDelegate2(delegate, NSSelectorFromString(@"rewardedAdAdaptor:didCompleteWithReward:"), self, nil);
    ABCallDelegate1(delegate, NSSelectorFromString(@"rewardedAdDidClose:"), self);
}

/// Mintegral(汇量科技)。MAXメディエーション経由では
/// ALMintegralMediationAdapterRewardedDelegateがMTGRewardAdShowDelegateを受け、
/// onVideoAdDismissed:unitId:withConverted:withRewardInfo:のconvertedを
/// grantedRewardに保存し、onVideoAdDidClosed:unitId:でgrantedRewardがYESの場合だけ
/// didRewardUserWithReward:を送る(AppLovin公式アダプタの公開ソースで確認)。
/// 自動クローズで早期にdismissするとconverted=NOで上書きされ報酬が付かないため、
/// このdelegateメソッドを横取りしてconvertedを常にYESに強制する。表示VC自体は
/// MTGプレフィックスで既知の広告VCとして自動クローズ対象にしている
/// (ABMAXAutoDismissPresentedViewController参照)。
static IMP ABOriginalALMintegralRewardedDelegateInitIMP = NULL;
static id AB_ALMintegralRewardedDelegate_initWithParentAdapter_andNotify(id self, SEL _cmd, id parentAdapter, id notify) {
    id result = self;
    if (ABOriginalALMintegralRewardedDelegateInitIMP) {
        result = ((id (*)(id, SEL, id, id))ABOriginalALMintegralRewardedDelegateInitIMP)(self, _cmd, parentAdapter, notify);
    }
    ABDebugLog(@"[AUTOCLOSE] captured ALMintegralMediationAdapterRewardedDelegate instance (parentAdapter=%@)", parentAdapter ? NSStringFromClass([parentAdapter class]) : @"nil");
    ABCapturedMintegralRewardedDelegate = result;
    return result;
}

static IMP ABOriginalALMintegralOnVideoAdDismissedIMP = NULL;
static void AB_ALMintegral_onVideoAdDismissed(id self, SEL _cmd, id placementId, id unitId, BOOL converted, id rewardInfo) {
    ABMintegralDismissedCallbackSeen = YES;
    ABDebugLog(@"[AUTOCLOSE] ALMintegralMediationAdapterRewardedDelegate onVideoAdDismissed converted=%@ -> forcing YES", converted ? @"YES" : @"NO");
    if (ABOriginalALMintegralOnVideoAdDismissedIMP) {
        ((void (*)(id, SEL, id, id, BOOL, id))ABOriginalALMintegralOnVideoAdDismissedIMP)(self, _cmd, placementId, unitId, YES, rewardInfo);
    }
}

/// onVideoAdDidClosed:は報酬・終了通知の発火点。外部dismissで呼ばれるかどうかの
/// 確認用に、素通ししつつログだけ残す。
static IMP ABOriginalALMintegralOnVideoAdDidClosedIMP = NULL;
static void AB_ALMintegral_onVideoAdDidClosed(id self, SEL _cmd, id placementId, id unitId) {
    ABDebugLog(@"[AUTOCLOSE] ALMintegralMediationAdapterRewardedDelegate onVideoAdDidClosed");
    if (ABOriginalALMintegralOnVideoAdDidClosedIMP) {
        ((void (*)(id, SEL, id, id))ABOriginalALMintegralOnVideoAdDidClosedIMP)(self, _cmd, placementId, unitId);
    }
}

static void ABInstallMintegralMAXRewardedHooks(void) {
    Class delegateCls = NSClassFromString(@"ALMintegralMediationAdapterRewardedDelegate");
    ABLogSwizzle(@"ALMintegralMediationAdapterRewardedDelegate.initWithParentAdapter:andNotify: (capture)",
                 ABSwizzleInstanceMethodKeepingOriginal(delegateCls, NSSelectorFromString(@"initWithParentAdapter:andNotify:"), (IMP)AB_ALMintegralRewardedDelegate_initWithParentAdapter_andNotify, kTypesIdArgArg, &ABOriginalALMintegralRewardedDelegateInitIMP));
    ABLogSwizzle(@"ALMintegralMediationAdapterRewardedDelegate.onVideoAdDismissed:unitId:withConverted:withRewardInfo: (force converted)",
                 ABSwizzleInstanceMethodKeepingOriginal(delegateCls, NSSelectorFromString(@"onVideoAdDismissed:unitId:withConverted:withRewardInfo:"), (IMP)AB_ALMintegral_onVideoAdDismissed, kTypesArgArgBoolArg, &ABOriginalALMintegralOnVideoAdDismissedIMP));
    ABLogSwizzle(@"ALMintegralMediationAdapterRewardedDelegate.onVideoAdDidClosed:unitId: (log)",
                 ABSwizzleInstanceMethodKeepingOriginal(delegateCls, NSSelectorFromString(@"onVideoAdDidClosed:unitId:"), (IMP)AB_ALMintegral_onVideoAdDidClosed, kTypesArgArg, &ABOriginalALMintegralOnVideoAdDidClosedIMP));
}

/// Mintegral本体の表示入口。MTGRewardAdManager(ウォーターフォール)と
/// MTGBidRewardAdManager(ビディング)の両方に同じshowVideo...がある(公式アダプタ
/// ソースで確認)。delegateがMAXブリッジ(AL*)なら表示を止めず自動クローズに委ね、
/// アプリ直接利用ならブロックしてdelegateへ表示→完了→終了を順に通知する。
static IMP ABOriginalMTGRewardShowVideoIMP = NULL;
static IMP ABOriginalMTGBidRewardShowVideoIMP = NULL;
static void AB_MTGReward_showVideoCommon(id self, SEL _cmd, id placementId, id unitId, id rewardId, id userId, id delegate, id viewController, IMP originalIMP) {
    if (ABDelegateLooksLikeMAXBridge(delegate)) {
        ABDebugLog(@"[AUTOCLOSE] %@ showVideoWithPlacementId:... PASSTHROUGH (MAX bridging delegate %@)", NSStringFromClass([self class]), NSStringFromClass([delegate class]));
        if (originalIMP) {
            ((void (*)(id, SEL, id, id, id, id, id, id))originalIMP)(self, _cmd, placementId, unitId, rewardId, userId, delegate, viewController);
        }
        return;
    }
    ABLogBlocked(self, _cmd);
    dispatch_async(dispatch_get_main_queue(), ^{
        ABCallDelegate2(delegate, NSSelectorFromString(@"onVideoAdShowSuccess:unitId:"), placementId, unitId);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        ABCallDelegate2(delegate, NSSelectorFromString(@"onVideoPlayCompleted:unitId:"), placementId, unitId);
        SEL dismissedSel = NSSelectorFromString(@"onVideoAdDismissed:unitId:withConverted:withRewardInfo:");
        if ([delegate respondsToSelector:dismissedSel]) {
            ABDebugLog(@"[REWARD]   %@ respondsTo %@ -> YES, calling", NSStringFromClass([delegate class]), NSStringFromSelector(dismissedSel));
            ((void (*)(id, SEL, id, id, BOOL, id))objc_msgSend)(delegate, dismissedSel, placementId, unitId, YES, nil);
        }
        ABCallDelegate2(delegate, NSSelectorFromString(@"onVideoAdDidClosed:unitId:"), placementId, unitId);
    });
}
static void AB_MTGRewardAdManager_showVideo(id self, SEL _cmd, id placementId, id unitId, id rewardId, id userId, id delegate, id viewController) {
    AB_MTGReward_showVideoCommon(self, _cmd, placementId, unitId, rewardId, userId, delegate, viewController, ABOriginalMTGRewardShowVideoIMP);
}
static void AB_MTGBidRewardAdManager_showVideo(id self, SEL _cmd, id placementId, id unitId, id rewardId, id userId, id delegate, id viewController) {
    AB_MTGReward_showVideoCommon(self, _cmd, placementId, unitId, rewardId, userId, delegate, viewController, ABOriginalMTGBidRewardShowVideoIMP);
}

#pragma mark - バナー系(表示トリガーがなく、window追加時に自動的に見えるようになるもの)

/// バナーViewをwindowに追加させつつ即座に隠す。SDKによってはdidMoveToWindow後に自動リフレッシュ
/// 等の非同期処理が改めてhiddenを書き戻してくることがあるため(AppLovin MAXのMAAdViewで実際に
/// 確認)、didMoveToWindow単発では不十分。setHidden:を乗っ取って常にYESを強制することで、
/// SDK側が何度書き戻しても最終的に非表示状態を維持する。
///
/// frameを直接CGRectZeroに書き換える方式は試したが、Auto Layout制約下のView
/// (InMobiのIMBannerで確認)ではframe変更→制約違反→再レイアウト要求→layoutSubviews再呼び出し→
/// SDK側がframeを書き戻す→……という循環でメインスレッドがフリーズしたため廃止した。
/// hiddenだけで画面上には表示されなくなるので、frameはSDK/Auto Layoutの管理に委ねる。
///
/// MAAdViewはsetAlpha:を独自オーバーライドしており(自動リフレッシュ時にalphaを明示的に
/// 1.0へ戻すコードが、副作用としてhiddenも書き戻していると推測される)、setHidden:だけでは
/// 不十分でバナーが消えないケースを実際に確認した。setAlpha:も乗っ取り、渡された値に関わらず
/// 常に0を強制しつつ、その直後にhiddenも再度強制する。
static void ABForceHidden(UIView *view) {
    if (!view.hidden) {
        view.hidden = YES;
    }
    // UIViewのhiddenプロパティ(=layer.hidden経由の通常のコンポジット制御)を再帰的に
    // 子孫までYESにしても、Unity統合特有の描画パスではまだ画面に見え続けるケースを実際に
    // 確認した(StoneGrassのMAAdView: View階層上はhidden=1が子まで正しく伝播しているのに
    // バナーが消えなかった)。CALayerを直接操作すれば、UIViewのプロパティ経由の同期を
    // バイパスしている場合でも効く可能性があるため、layer.hidden/opacityも直接強制する。
    view.layer.hidden = YES;
    if (view.layer.opacity != 0.0f) {
        view.layer.opacity = 0.0f;
    }
}

/// MAAdViewのようなSDKは、自身は正しくhidden=YESにしても、子ビュー(独自のUIViewインスタンス)が
/// hidden=NOのまま残り、かつ何らかの独自レンダリングパス(Unity統合でのMetal直接描画等、
/// UIKitのhiddenプロパティを無視して描画されるパス)で表示され続けるケースを実際に確認した
/// (StoneGrassのMAAdView: 自身はhidden=1なのに子のUIViewがhidden=0のままバナーが見え続けた)。
/// UIViewクラス自体をフックするのは危険(継承元=UIView全体を壊す既知のバグ)なので、代わりに
/// 「このバナーコンテナの子孫」という特定インスタンス単位でhiddenを再帰的に強制する
/// (クラスの実装を変えるのではなくプロパティ値を設定するだけなので安全)。
static void ABForceHiddenRecursive(UIView *view) {
    ABForceHidden(view);
    for (UIView *subview in view.subviews) {
        ABForceHiddenRecursive(subview);
    }
}

#pragma mark - バナー枠(アプリが予約した余白)の折りたたみ
#pragma mark   hiddenは高さを消さないため、アプリが確保した余白は別に畳む必要がある。
#pragma mark   過去に「子が1つの祖先を再帰的に隠す」方式で無関係なUIまで消したため、
#pragma mark   大きさ・位置・中身・予約値の全てが広告枠と一致するものだけを対象にし、
#pragma mark   一つでも外れたら何もしない。詳細はdocs/TECHNICAL.mdの「バナー枠の折りたたみ」。

// 標準バナーは50/60/90pt、ラージバナーは100pt。300x250等のMRECは一覧の途中に置かれるため対象外。
static const CGFloat kABSlotMinHeight = 30.0;
static const CGFloat kABSlotMaxHeight = 100.0;

static void ABLogSlotOnce(NSString *message) {
    static NSMutableSet<NSString *> *logged;
    static dispatch_once_t token;
    dispatch_once(&token, ^{
        logged = [NSMutableSet set];
    });
    if (![logged containsObject:message]) {
        [logged addObject:message];
        ABDebugLog(@"[SLOT] %@", message);
    }
}

/// 操作可能なUIやスクロール領域を含むか。含む枠は広告専用ではないとみなす。
static BOOL ABViewHasForeignContent(UIView *view) {
    if (view.hidden || view.alpha < 0.01) {
        return NO;
    }
    if ([view isKindOfClass:[UIControl class]] || [view isKindOfClass:[UIScrollView class]] ||
        [view isKindOfClass:[UITabBar class]] || [view isKindOfClass:[UIToolbar class]] ||
        [view isKindOfClass:[UINavigationBar class]] || [view conformsToProtocol:@protocol(UITextInput)] ||
        view.gestureRecognizers.count > 0) {
        return YES;
    }
    for (UIView *subview in view.subviews) {
        if (ABViewHasForeignContent(subview)) {
            return YES;
        }
    }
    return NO;
}

/// 再利用セルの中では畳まない。隠したセルが別の内容に再利用されると、本文が消えてしまう。
static BOOL ABViewIsInsideReusableCell(UIView *view) {
    for (UIView *v = view; v; v = v.superview) {
        if ([v isKindOfClass:[UITableViewCell class]] || [v isKindOfClass:[UICollectionReusableView class]] ||
            [v isKindOfClass:[UITableViewHeaderFooterView class]]) {
            return YES;
        }
    }
    return NO;
}

static UIViewController *_Nullable ABHostViewController(UIView *view) {
    for (UIResponder *r = view; r; r = r.nextResponder) {
        if ([r isKindOfClass:[UIViewController class]]) {
            return (UIViewController *)r;
        }
    }
    return nil;
}

/// parentの中で、slot以外に広告と無関係なUIがあるか。
static BOOL ABSlotHasForeignSibling(UIView *parent, UIView *_Nullable slot) {
    UINavigationController *nav = nil;
    if ([parent.nextResponder isKindOfClass:[UINavigationController class]]) {
        nav = (UINavigationController *)parent.nextResponder;
    }
    // ナビゲーションコントローラ自身の戻るジェスチャーは、枠の中身ではないので数えない。
    if (nav ? !nav.toolbarHidden : parent.gestureRecognizers.count > 0) {
        return YES;
    }
    for (UIView *sibling in parent.subviews) {
        // iOS 26以降は空の_UIFloatingBarContainerView(ジェスチャー付き)が必ず入る。
        BOOL systemPart = nav && [NSStringFromClass([sibling class]) hasPrefix:@"_UI"];
        if (sibling != slot && !systemPart && ABViewHasForeignContent(sibling)) {
            return YES;
        }
    }
    return NO;
}

/// アプリが設定した固定高さ制約のうち、現在の高さを決めているもの。UIKitが生成する制約
/// (UIView-Encapsulated-Layout-Height等)は書いても戻されるだけなので触らない。
static NSLayoutConstraint *_Nullable ABFixedHeightConstraint(UIView *view) {
    if (view.translatesAutoresizingMaskIntoConstraints) {
        return nil;
    }
    for (NSLayoutConstraint *c in view.constraints) {
        if ([c isMemberOfClass:[NSLayoutConstraint class]] && ![c.identifier hasPrefix:@"UIView-Encapsulated"] &&
            c.active && c.firstItem == view && !c.secondItem &&
            c.firstAttribute == NSLayoutAttributeHeight && c.relation != NSLayoutRelationLessThanOrEqual &&
            c.constant >= kABSlotMinHeight && fabs(c.constant - CGRectGetHeight(view.bounds)) <= 1.0) {
            return c;
        }
    }
    return nil;
}

/// 畳んだ枠の記録。ホストVCに関連付け、同じ余白の再予約かどうかの判定に使う。
@interface ABReleasedSlot : NSObject
@property (nonatomic) UIEdgeInsets released;
@property (nonatomic, strong) NSHashTable<UIView *> *hiddenViews;
@end
@implementation ABReleasedSlot
@end
static char kABReleasedSlotKey;

/// アプリは画面が再表示されるたびに同じ余白を予約し直すことがある。次のバナーが来ない限り畳み直す
/// 機会が無いため、隠した枠が隠れたままの間は、返したのと同じ量の予約だけを受け付けない。
/// UIViewController全体ではなく、ホストの実クラスだけに差し込み、記録のあるインスタンスにだけ効く。
static void ABKeepInsetsReleased(UIViewController *host) {
    static NSMutableSet<Class> *hookedClasses;
    static dispatch_once_t token;
    dispatch_once(&token, ^{
        hookedClasses = [NSMutableSet set];
    });
    Class cls = [host class];
    if ([hookedClasses containsObject:cls]) {
        return;
    }
    [hookedClasses addObject:cls];
    SEL sel = @selector(setAdditionalSafeAreaInsets:);
    __block IMP original = NULL;
    IMP replacement = imp_implementationWithBlock(^(UIViewController *self, UIEdgeInsets insets) {
        ABReleasedSlot *slot = objc_getAssociatedObject(self, &kABReleasedSlotKey);
        BOOL stillHidden = slot.hiddenViews.anyObject != nil;
        for (UIView *view in slot.hiddenViews) {
            stillHidden = stillHidden && view.hidden;
        }
        if (stillHidden) {
            if (slot.released.bottom > 0 && fabs(insets.bottom - slot.released.bottom) <= 0.5) {
                insets.bottom = 0;
            }
            if (slot.released.top > 0 && fabs(insets.top - slot.released.top) <= 0.5) {
                insets.top = 0;
            }
        }
        ((void (*)(id, SEL, UIEdgeInsets))original)(self, sel, insets);
    });
    ABLogSwizzle([NSString stringWithFormat:@"%@.setAdditionalSafeAreaInsets: (keep released)", NSStringFromClass(cls)],
                 ABSwizzleInstanceMethodKeepingOriginal(cls, sel, replacement, method_getTypeEncoding(class_getInstanceMethod(cls, sel)), &original));
}

static void ABReleaseInsets(UIViewController *host, UIEdgeInsets insets, NSArray<UIView *> *hiddenViews) {
    UIEdgeInsets before = host.additionalSafeAreaInsets;
    ABDebugLog(@"[SLOT] release additionalSafeAreaInsets %@ -> %@ on %@", NSStringFromUIEdgeInsets(before),
               NSStringFromUIEdgeInsets(insets), NSStringFromClass([host class]));
    ABReleasedSlot *record = [ABReleasedSlot new];
    record.released = UIEdgeInsetsMake(before.top - insets.top, 0, before.bottom - insets.bottom, 0);
    record.hiddenViews = [NSHashTable weakObjectsHashTable];
    for (UIView *view in hiddenViews) {
        [record.hiddenViews addObject:view];
    }
    objc_setAssociatedObject(host, &kABReleasedSlotKey, record, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    ABKeepInsetsReleased(host);
    host.additionalSafeAreaInsets = insets;
}

void ABCollapseSlotViews(UIViewController *host, NSArray<UIView *> *views, CGFloat reservedHeight) {
    BOOL changed = NO;
    for (UIView *view in views) {
        changed = changed || !view.hidden;
        view.hidden = YES;
    }
    UIEdgeInsets insets = host.additionalSafeAreaInsets;
    if (reservedHeight > 0 && fabs(insets.bottom - reservedHeight) <= 0.5) {
        insets.bottom = 0;
    }
    if (reservedHeight > 0 && fabs(insets.top - reservedHeight) <= 0.5) {
        insets.top = 0;
    }
    if (!UIEdgeInsetsEqualToEdgeInsets(insets, host.additionalSafeAreaInsets)) {
        ABReleaseInsets(host, insets, views);
        changed = YES;
    }
    if (changed) {
        [host.viewIfLoaded setNeedsLayout];
    }
}

static void ABCollapseBannerSlot(UIView *container, UIView *banner) {
    UIWindow *window = container.window;
    if (!window || ABViewIsInsideReusableCell(container)) {
        return;
    }
    BOOL bannerInPlace = banner && banner.superview == container;
    UIView *slot = bannerInPlace ? banner : container;
    CGFloat baseHeight = CGRectGetHeight(slot.bounds);
    if (baseHeight < kABSlotMinHeight || baseHeight > kABSlotMaxHeight) {
        ABLogSlotOnce([NSString stringWithFormat:@"skip: %@ height=%.1f is not banner sized", NSStringFromClass([slot class]), (double)baseHeight]);
        return;
    }

    // バナーがボタン等と同じバーに直接置かれている場合は、そのバーを枠とみなさない。
    if (!bannerInPlace && ABSlotHasForeignSibling(container, nil)) {
        ABLogSlotOnce([NSString stringWithFormat:@"skip: %@ contains non-ad UI", NSStringFromClass([container class])]);
        return;
    }

    // 広告枠の外周を求める。バナーと同じ高さ(画面端ではセーフエリア分まで許容)の間だけ辿る。
    NSMutableArray<UIView *> *chain = [NSMutableArray arrayWithObject:slot];
    CGFloat maxHeight = baseHeight + MAX(window.safeAreaInsets.top, window.safeAreaInsets.bottom) + 1.0;
    while (slot.superview && slot.superview != window && slot.superview != window.rootViewController.view &&
           CGRectGetHeight(slot.superview.bounds) <= maxHeight) {
        UIView *parent = slot.superview;
        if (ABSlotHasForeignSibling(parent, slot)) {
            ABLogSlotOnce([NSString stringWithFormat:@"stop below %@: contains non-ad UI", NSStringFromClass([parent class])]);
            break;
        }
        slot = parent;
        [chain addObject:slot];
    }
    UIView *parent = slot.superview;
    UIViewController *host = parent ? ABHostViewController(parent) : nil;
    if (!host.viewIfLoaded) {
        return;
    }
    CGRect slotInHost = [slot convertRect:slot.bounds toView:host.view];
    BOOL atBottom = CGRectGetHeight(host.view.bounds) - CGRectGetMaxY(slotInHost) <= host.view.safeAreaInsets.bottom + 1.0;
    BOOL atTop = CGRectGetMinY(slotInHost) <= host.view.safeAreaInsets.top + 1.0;

    // 枠の背後に敷かれた、中身の無い全幅の背景View。
    NSMutableArray<UIView *> *collapsing = [NSMutableArray array];
    for (UIView *view in chain) {
        if (view != banner) {
            [collapsing addObject:view];
        }
    }
    if (atBottom || atTop) {
        for (UIView *sibling in parent.subviews) {
            CGRect f = sibling.frame;
            if (sibling != slot && [sibling isMemberOfClass:[UIView class]] && !sibling.hidden &&
                sibling.subviews.count == 0 && sibling.gestureRecognizers.count == 0 &&
                CGRectGetWidth(f) >= CGRectGetWidth(parent.bounds) - 1.0 && CGRectGetHeight(f) <= maxHeight &&
                CGRectGetMinY(f) <= CGRectGetMinY(slot.frame) + 1.0 && CGRectGetMaxY(f) >= CGRectGetMaxY(slot.frame) - 1.0) {
                [collapsing addObject:sibling];
            }
        }
    }

    // アプリが追加したセーフエリアのうち、バナーの高さと一致する分。
    UIEdgeInsets insets = host.additionalSafeAreaInsets;
    for (UIView *view in chain) {
        CGFloat h = CGRectGetHeight(view.bounds);
        if (atBottom && insets.bottom > 0 && fabs(insets.bottom - h) <= 0.5) {
            insets.bottom = 0;
        }
        if (atTop && insets.top > 0 && fabs(insets.top - h) <= 0.5) {
            insets.top = 0;
        }
    }
    BOOL reservedByInset = !UIEdgeInsetsEqualToEdgeInsets(insets, host.additionalSafeAreaInsets);

    // 枠自体の高さは、それが余白の原因のときだけ0にする。セーフエリアで予約されている場合に
    // 0にすると、アプリが枠を出し直したときにバナー枠だと認識できなくなる。バナーが枠に残り
    // 固有の高さ制約を持つ場合も、枠だけ0にすると制約が矛盾するため触らない。
    BOOL keepSlotHeight = reservedByInset || (bannerInPlace && ABFixedHeightConstraint(banner));
    BOOL changed = NO;
    for (UIView *view in collapsing) {
        if (view.hidden) {
            continue;
        }
        NSLayoutConstraint *height = keepSlotHeight && [chain containsObject:view] ? nil : ABFixedHeightConstraint(view);
        ABDebugLog(@"[SLOT] collapse %@ frame=%@ heightConstraint=%.1f", NSStringFromClass([view class]),
                   NSStringFromCGRect(view.frame), height ? (double)height.constant : -1.0);
        view.hidden = YES;
        height.constant = 0;
        changed = YES;
    }
    if (reservedByInset) {
        ABReleaseInsets(host, insets, collapsing);
        changed = YES;
    }
    if (changed) {
        [host.view setNeedsLayout];
    }
}

/// window追加時点ではレイアウトが未確定なので、確定後に少しだけ試す。アプリが値を書き戻しても
/// 追いかけない(レイアウトのたびに上書きし合うとフリーズする)。
static void ABScheduleBannerSlotCollapse(UIView *banner) {
    __weak UIView *weakContainer = banner.superview;
    __weak UIView *weakBanner = banner;
    if (!banner.window || !weakContainer) {
        return;
    }
    for (NSNumber *delay in @[@0.0, @0.3, @1.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UIView *container = weakContainer;
            if (container) {
                ABCollapseBannerSlot(container, weakBanner);
            }
        });
    }
}

#define AB_DEFINE_HIDE_BANNER_HOOK_SET_IMPL(prefix, didMoveVar, setHiddenVar, layoutVar, setAlphaVar, doRemove) \
    static IMP didMoveVar = NULL; \
    static IMP setHiddenVar = NULL; \
    static IMP layoutVar = NULL; \
    static IMP setAlphaVar = NULL; \
    static void prefix##_didMoveToWindow(UIView *self, SEL _cmd) { \
        ABLogBlocked(self, _cmd); \
        if (didMoveVar) { \
            ((void (*)(id, SEL))didMoveVar)(self, _cmd); \
        } \
        ABForceHiddenRecursive(self); \
        ABScheduleBannerSlotCollapse(self); /* 切り離すと親が分からなくなるため先に行う */ \
        /* hidden=YES/layer.opacity=0まで再帰的に強制してもUnity統合特有の描画パスでは */ \
        /* まだ画面に見え続けるケースを実際に確認した(StoneGrassのMAAdView)。最終手段として */ \
        /* View階層そのものから切り離す。子孫ではなくこのバナーコンテナ自身のみ親から外す */ \
        /* (子孫を外すとSDK内部の参照が壊れてクラッシュしうるため対象を最小限にする)。 */ \
        /* ただしremoveFromSuperview自体が、このViewと別のView(兄弟や無関係な階層)を跨いで */ \
        /* 張られたAuto Layout制約を「共通の祖先を持たない」不正な状態にすることがあり、 */ \
        /* しかもその不整合はremoveFromSuperviewを呼んだ場では例外にならず、次のUIKit */ \
        /* レイアウトサイクル(呼び出し元のスタックの外)で例外を投げてクラッシュする */ \
        /* (SnowのGFPネイティブ広告FADCustomLayoutBaseViewで実機確認: centerX制約が */ \
        /* FADAdViewCustomLayoutという別Viewと結ばれており、@try/@catchでも防げなかった)。 */ \
        /* このため危険なクラスではdoRemove=NOにしてremoveFromSuperview自体を行わず、 */ \
        /* hidden化のみに留める(AB_DEFINE_HIDE_BANNER_HOOK_SET_NO_REMOVE参照)。 */ \
        if ((doRemove) && self.superview) { \
            @try { \
                [self removeFromSuperview]; \
            } @catch (NSException *exception) { \
                ABDebugLog(@"[BLOCKED] %@ removeFromSuperview threw %@: %@", NSStringFromClass([self class]), exception.name, exception.reason); \
            } \
        } \
    } \
    static void prefix##_setHidden(UIView *self, SEL _cmd, BOOL hidden) { \
        ABDebugLog(@"[BLOCKED] %@ setHidden:%@", NSStringFromClass([self class]), hidden ? @"YES" : @"NO"); \
        if (setHiddenVar) { \
            ((void (*)(id, SEL, BOOL))setHiddenVar)(self, _cmd, YES); \
        } \
        ABForceHiddenRecursive(self); \
    } \
    static void prefix##_layoutSubviews(UIView *self, SEL _cmd) { \
        if (layoutVar) { \
            ((void (*)(id, SEL))layoutVar)(self, _cmd); \
        } \
        ABForceHiddenRecursive(self); \
    } \
    static void prefix##_setAlpha(UIView *self, SEL _cmd, CGFloat alpha) { \
        ABDebugLog(@"[BLOCKED] %@ setAlpha:%.2f", NSStringFromClass([self class]), (double)alpha); \
        if (setAlphaVar) { \
            ((void (*)(id, SEL, CGFloat))setAlphaVar)(self, _cmd, 0.0); \
        } \
        ABForceHiddenRecursive(self); \
    }

#define AB_DEFINE_HIDE_BANNER_HOOK_SET(prefix, didMoveVar, setHiddenVar, layoutVar, setAlphaVar) \
    AB_DEFINE_HIDE_BANNER_HOOK_SET_IMPL(prefix, didMoveVar, setHiddenVar, layoutVar, setAlphaVar, YES)

/// removeFromSuperviewが外部のAuto Layout制約と衝突してクラッシュしうると判明したクラス用。
/// hidden化のみに留め、View階層からの切り離しは行わない。
#define AB_DEFINE_HIDE_BANNER_HOOK_SET_NO_REMOVE(prefix, didMoveVar, setHiddenVar, layoutVar, setAlphaVar) \
    AB_DEFINE_HIDE_BANNER_HOOK_SET_IMPL(prefix, didMoveVar, setHiddenVar, layoutVar, setAlphaVar, NO)

// AdMobのビュー所有権と外部制約を維持する。window移動通知中の切り離しは行わない。
AB_DEFINE_HIDE_BANNER_HOOK_SET_NO_REMOVE(AB_GADBannerView, ABOriginalGADBannerViewDidMoveToWindowIMP, ABOriginalGADBannerViewSetHiddenIMP, ABOriginalGADBannerViewLayoutSubviewsIMP, ABOriginalGADBannerViewSetAlphaIMP)
AB_DEFINE_HIDE_BANNER_HOOK_SET(AB_FBAdView, ABOriginalFBAdViewDidMoveToWindowIMP, ABOriginalFBAdViewSetHiddenIMP, ABOriginalFBAdViewLayoutSubviewsIMP, ABOriginalFBAdViewSetAlphaIMP)
// LevelPlayの新バナー。外部制約を壊さないよう階層からは外さない。
AB_DEFINE_HIDE_BANNER_HOOK_SET_NO_REMOVE(AB_LPMBannerAdView, ABOriginalLPMBannerAdViewDidMoveToWindowIMP, ABOriginalLPMBannerAdViewSetHiddenIMP, ABOriginalLPMBannerAdViewLayoutSubviewsIMP, ABOriginalLPMBannerAdViewSetAlphaIMP)
// AdGeneration(ADG)。SDKが追加後にframeを設定し直すため、階層からは外さない。
AB_DEFINE_HIDE_BANNER_HOOK_SET_NO_REMOVE(AB_ADGAdWebView, ABOriginalADGAdWebViewDidMoveToWindowIMP, ABOriginalADGAdWebViewSetHiddenIMP, ABOriginalADGAdWebViewLayoutSubviewsIMP, ABOriginalADGAdWebViewSetAlphaIMP)
AB_DEFINE_HIDE_BANNER_HOOK_SET_NO_REMOVE(AB_InADGNativeAdTemplateBannerView, ABOriginalInADGNativeAdTemplateBannerViewDidMoveToWindowIMP, ABOriginalInADGNativeAdTemplateBannerViewSetHiddenIMP, ABOriginalInADGNativeAdTemplateBannerViewLayoutSubviewsIMP, ABOriginalInADGNativeAdTemplateBannerViewSetAlphaIMP)
AB_DEFINE_HIDE_BANNER_HOOK_SET(AB_ISBannerView, ABOriginalISBannerViewDidMoveToWindowIMP, ABOriginalISBannerViewSetHiddenIMP, ABOriginalISBannerViewLayoutSubviewsIMP, ABOriginalISBannerViewSetAlphaIMP)
AB_DEFINE_HIDE_BANNER_HOOK_SET(AB_MAAdView, ABOriginalMAAdViewDidMoveToWindowIMP, ABOriginalMAAdViewSetHiddenIMP, ABOriginalMAAdViewLayoutSubviewsIMP, ABOriginalMAAdViewSetAlphaIMP)
AB_DEFINE_HIDE_BANNER_HOOK_SET(AB_IMBanner, ABOriginalIMBannerDidMoveToWindowIMP, ABOriginalIMBannerSetHiddenIMP, ABOriginalIMBannerLayoutSubviewsIMP, ABOriginalIMBannerSetAlphaIMP)
AB_DEFINE_HIDE_BANNER_HOOK_SET(AB_AdSurgeBannerAdView, ABOriginalAdSurgeBannerAdViewDidMoveToWindowIMP, ABOriginalAdSurgeBannerAdViewSetHiddenIMP, ABOriginalAdSurgeBannerAdViewLayoutSubviewsIMP, ABOriginalAdSurgeBannerAdViewSetAlphaIMP)
AB_DEFINE_HIDE_BANNER_HOOK_SET(AB_MolocoBannerAdView, ABOriginalMolocoBannerAdViewDidMoveToWindowIMP, ABOriginalMolocoBannerAdViewSetHiddenIMP, ABOriginalMolocoBannerAdViewLayoutSubviewsIMP, ABOriginalMolocoBannerAdViewSetAlphaIMP)
AB_DEFINE_HIDE_BANNER_HOOK_SET(AB_UADSBannerView, ABOriginalUADSBannerViewDidMoveToWindowIMP, ABOriginalUADSBannerViewSetHiddenIMP, ABOriginalUADSBannerViewLayoutSubviewsIMP, ABOriginalUADSBannerViewSetAlphaIMP)
AB_DEFINE_HIDE_BANNER_HOOK_SET(AB_UADSBannerWrapperView, ABOriginalUADSBannerWrapperViewDidMoveToWindowIMP, ABOriginalUADSBannerWrapperViewSetHiddenIMP, ABOriginalUADSBannerWrapperViewLayoutSubviewsIMP, ABOriginalUADSBannerWrapperViewSetAlphaIMP)
AB_DEFINE_HIDE_BANNER_HOOK_SET(AB_SMABannerView, ABOriginalSMABannerViewDidMoveToWindowIMP, ABOriginalSMABannerViewSetHiddenIMP, ABOriginalSMABannerViewLayoutSubviewsIMP, ABOriginalSMABannerViewSetAlphaIMP)
AB_DEFINE_HIDE_BANNER_HOOK_SET(AB_PAGBannerAd, ABOriginalPAGBannerAdDidMoveToWindowIMP, ABOriginalPAGBannerAdSetHiddenIMP, ABOriginalPAGBannerAdLayoutSubviewsIMP, ABOriginalPAGBannerAdSetAlphaIMP)
AB_DEFINE_HIDE_BANNER_HOOK_SET(AB_VungleAdsSDKBannerView, ABOriginalVungleAdsSDKBannerViewDidMoveToWindowIMP, ABOriginalVungleAdsSDKBannerViewSetHiddenIMP, ABOriginalVungleAdsSDKBannerViewLayoutSubviewsIMP, ABOriginalVungleAdsSDKBannerViewSetAlphaIMP)
AB_DEFINE_HIDE_BANNER_HOOK_SET(AB_GFPBannerView, ABOriginalGFPBannerViewDidMoveToWindowIMP, ABOriginalGFPBannerViewSetHiddenIMP, ABOriginalGFPBannerViewLayoutSubviewsIMP, ABOriginalGFPBannerViewSetAlphaIMP)
AB_DEFINE_HIDE_BANNER_HOOK_SET_NO_REMOVE(AB_FADCustomLayoutBaseView, ABOriginalFADCustomLayoutBaseViewDidMoveToWindowIMP, ABOriginalFADCustomLayoutBaseViewSetHiddenIMP, ABOriginalFADCustomLayoutBaseViewLayoutSubviewsIMP, ABOriginalFADCustomLayoutBaseViewSetAlphaIMP)
AB_DEFINE_HIDE_BANNER_HOOK_SET_NO_REMOVE(AB_FADAdViewCustomLayout, ABOriginalFADAdViewCustomLayoutDidMoveToWindowIMP, ABOriginalFADAdViewCustomLayoutSetHiddenIMP, ABOriginalFADAdViewCustomLayoutLayoutSubviewsIMP, ABOriginalFADAdViewCustomLayoutSetAlphaIMP)

/// 対象クラス自身がメソッドをオーバーライドしていない場合でも、継承元(UIViewなど)を
/// 巻き込まずそのクラス専用の実装として安全に差し込む(ABSwizzleInstanceMethodKeepingOriginal参照)。
/// didMoveToWindow/setHidden:/layoutSubviewsの3点セットをまとめてインストールする。
static void ABInstallHideBannerHookSet(NSString *className,
                                        IMP didMoveImp, IMP *didMoveOriginal,
                                        IMP setHiddenImp, IMP *setHiddenOriginal,
                                        IMP layoutImp, IMP *layoutOriginal,
                                        IMP setAlphaImp, IMP *setAlphaOriginal) {
    Class cls = NSClassFromString(className);
    if (!cls) {
        if (ABShouldLogInstallResult(className, NO)) {
            ABDebugLog(@"[INSTALL] %@ banner hooks -> NG (class not found)", className);
        }
        return;
    }
    BOOL ok1 = ABSwizzleInstanceMethodKeepingOriginal(cls, @selector(didMoveToWindow), didMoveImp, kTypesVoid, didMoveOriginal);
    BOOL ok2 = ABSwizzleInstanceMethodKeepingOriginal(cls, @selector(setHidden:), setHiddenImp, kTypesBool, setHiddenOriginal);
    BOOL ok3 = ABSwizzleInstanceMethodKeepingOriginal(cls, @selector(layoutSubviews), layoutImp, kTypesVoid, layoutOriginal);
    BOOL ok4 = ABSwizzleInstanceMethodKeepingOriginal(cls, @selector(setAlpha:), setAlphaImp, kTypesDouble, setAlphaOriginal);
    BOOL allOk = ok1 && ok2 && ok3 && ok4;
    if (ABShouldLogInstallResult(className, allOk)) {
        ABDebugLog(@"[INSTALL] %@ didMoveToWindow=%@ setHidden:=%@ layoutSubviews=%@ setAlpha:=%@", className,
                   ok1 ? @"OK" : @"NG", ok2 ? @"OK" : @"NG", ok3 ? @"OK" : @"NG", ok4 ? @"OK" : @"NG");
    }
}

static void ABInstallHideBannerHookSetBySuffix(NSString *classNameSuffix,
                                                IMP didMoveImp, IMP *didMoveOriginal,
                                                IMP setHiddenImp, IMP *setHiddenOriginal,
                                                IMP layoutImp, IMP *layoutOriginal,
                                                IMP setAlphaImp, IMP *setAlphaOriginal) {
    Class cls = ABFindClassBySuffix(classNameSuffix);
    if (!cls) {
        if (ABShouldLogInstallResult(classNameSuffix, NO)) {
            ABDebugLog(@"[INSTALL] *%@ banner hooks -> NG (class not found)", classNameSuffix);
        }
        return;
    }
    BOOL ok1 = ABSwizzleInstanceMethodKeepingOriginal(cls, @selector(didMoveToWindow), didMoveImp, kTypesVoid, didMoveOriginal);
    BOOL ok2 = ABSwizzleInstanceMethodKeepingOriginal(cls, @selector(setHidden:), setHiddenImp, kTypesBool, setHiddenOriginal);
    BOOL ok3 = ABSwizzleInstanceMethodKeepingOriginal(cls, @selector(layoutSubviews), layoutImp, kTypesVoid, layoutOriginal);
    BOOL ok4 = ABSwizzleInstanceMethodKeepingOriginal(cls, @selector(setAlpha:), setAlphaImp, kTypesDouble, setAlphaOriginal);
    BOOL allOk = ok1 && ok2 && ok3 && ok4;
    if (ABShouldLogInstallResult(classNameSuffix, allOk)) {
        ABDebugLog(@"[INSTALL] %@ (matched *%@) didMoveToWindow=%@ setHidden:=%@ layoutSubviews=%@ setAlpha:=%@", NSStringFromClass(cls), classNameSuffix,
                   ok1 ? @"OK" : @"NG", ok2 ? @"OK" : @"NG", ok3 ? @"OK" : @"NG", ok4 ? @"OK" : @"NG");
    }
}

static void ABLogSwizzle(NSString *label, BOOL ok) {
    if (ABShouldLogInstallResult(label, ok)) {
        ABDebugLog(@"[INSTALL] %@ -> %@", label, ok ? @"OK" : @"NG");
    }
}

#pragma mark - AppLovin MAX (MAInterstitialAd/MARewardedAd/MAAppOpenAdは同じshow系APIを共有)

static void ABInstallMAXFullscreenAdHooks(NSString *className, BOOL grantReward) {
    IMP showAdImp = grantReward ? (IMP)AB_MAX_ShowAd_Reward : (IMP)AB_MAX_ShowAd_NoReward;
    IMP showAdForPlacementImp = grantReward ? (IMP)AB_MAX_ShowAdForPlacement_Reward : (IMP)AB_MAX_ShowAdForPlacement_NoReward;
    IMP showAdForPlacementCustomDataImp = grantReward ? (IMP)AB_MAX_ShowAdForPlacementCustomData_Reward : (IMP)AB_MAX_ShowAdForPlacementCustomData_NoReward;
    ABLogSwizzle([NSString stringWithFormat:@"%@.showAd", className],
                 ABSwizzleInstanceMethod(className, NSSelectorFromString(@"showAd"), showAdImp, kTypesVoid));
    ABLogSwizzle([NSString stringWithFormat:@"%@.showAdForPlacement:", className],
                 ABSwizzleInstanceMethod(className, NSSelectorFromString(@"showAdForPlacement:"), showAdForPlacementImp, kTypesArg));
    ABLogSwizzle([NSString stringWithFormat:@"%@.showAdForPlacement:customData:", className],
                 ABSwizzleInstanceMethod(className, NSSelectorFromString(@"showAdForPlacement:customData:"), showAdForPlacementCustomDataImp, kTypesArgArg));
}

#pragma mark - AdSurgeSDK (AppLovin MAXのカスタムメディエーションアダプタ経由、Tencent GDTベース。
#pragma mark   インタースティシャル/リワード/アプリ起動時オープン広告でプレイアブル広告クリエイティブを配信する)

static void ABInstallAdSurgeFullscreenAdHooks(NSString *className, BOOL grantReward) {
    IMP showImp = grantReward ? (IMP)AB_AdSurge_showAdFromRootViewController_Reward : (IMP)AB_AdSurge_showAdFromRootViewController_NoReward;
    IMP showCustomDataImp = grantReward ? (IMP)AB_AdSurge_showAdFromRootViewController_customData_Reward : (IMP)AB_AdSurge_showAdFromRootViewController_customData_NoReward;
    ABLogSwizzle([NSString stringWithFormat:@"%@.showAdFromRootViewController:", className],
                 ABSwizzleInstanceMethod(className, NSSelectorFromString(@"showAdFromRootViewController:"), showImp, kTypesArg));
    ABLogSwizzle([NSString stringWithFormat:@"%@.showAdFromRootViewController:customData:", className],
                 ABSwizzleInstanceMethod(className, NSSelectorFromString(@"showAdFromRootViewController:customData:"), showCustomDataImp, kTypesArgArg));
}

#pragma mark - 診断: 画面下部に実際に見えているViewをダンプする
#pragma mark   非表示化フックが本当に対象クラスを捉えているのか、それとも全く別のクラスが
#pragma mark   表示の実体なのかを直接特定するための最終手段。

static void ABDumpViewIfBottomVisible(UIView *view, CGRect screenBounds, NSInteger depth) {
    CGRect frameInWindow = [view convertRect:view.bounds toView:nil];
    // hiddenの値に関わらず、画面下部の領域に関わる全Viewを親子関係(インデント)付きで出す。
    // MAAdView自体はhidden=YESになっているはずなので、それがこの階層のどこにいて、
    // 実際に見えているプレーンなUIViewとどういう親子関係にあるかを特定するのが目的。
    BOOL isBottomArea = CGRectGetMaxY(frameInWindow) > screenBounds.size.height * 0.6 && frameInWindow.size.height > 3;
    if (isBottomArea) {
        NSString *indent = [@"" stringByPaddingToLength:(NSUInteger)(depth * 2) withString:@" " startingAtIndex:0];
        ABDebugLog(@"[VIEWDUMP] %@%@(super=%@) frame=%@ hidden=%d alpha=%.2f subviews=%lu", indent,
                   NSStringFromClass([view class]), NSStringFromClass([view superclass]),
                   NSStringFromCGRect(frameInWindow), view.hidden, (double)view.alpha,
                   (unsigned long)view.subviews.count);
    }
    for (UIView *subview in view.subviews) {
        ABDumpViewIfBottomVisible(subview, screenBounds, depth + 1);
    }
}

void ABDumpVisibleBottomViews(void) {
    CGRect screenBounds = [UIScreen mainScreen].bounds;
    ABDebugLog(@"[VIEWDUMP] === scan start ===");
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    NSArray<UIWindow *> *windows = [UIApplication sharedApplication].windows;
#pragma clang diagnostic pop
    for (UIWindow *window in windows) {
        ABDumpViewIfBottomVisible(window, screenBounds, 0);
    }
    ABDebugLog(@"[VIEWDUMP] === scan end ===");
}

#pragma mark - 診断: ロード済みの広告関連クラスを洗い出す

/// 実行時に登録されている全クラスのうち、広告SDKらしい名前(キーワードを含む)のものを
/// 診断ログに列挙する。「そもそもクラスが見つからずフックが失敗している」のか
/// 「クラス名の想定が間違っている」のかを切り分けるための保険。
static void ABLogSuspiciousAdClasses(void) {
    // GFPはNAVER(Snowの親会社系列)の自社広告プラットフォーム"Global Fit Platform"の
    // 疑いがある(Snowでバナー広告未対応・iマークがterms.line.meへ飛ぶことから判明)。
    // Bannerを含めるとGFPBannerAdView等のバナークラスも拾えるようにする。
    // "FAD"はSnowの画面下部にFADInformationIconView(=iマーク本体)を含む未知のネイティブ広告
    // レンダラーとして実機確認できたため追加。正体・全容はまだ不明。
    //
    // キーワードは大文字小文字を区別する部分一致。汎用フォーマット語(Splash/AppOpen/
    // NativeAd/Fullscreen)を併用すると、SDK固有の接頭辞が付いたクラス(例: BUSplashAd、
    // GDTNativeAd)もブランド名なしで拾える。ブランド名は、フォーマット語を含まない
    // 管理クラス(SDK本体・ローダー等)を拾うために入れる。短すぎる汎用文字列は誤検出が
    // 増えるため避け、接頭辞は原則3文字以上の固有な形にする(診断用途なので多少の
    // 誤検出は許容する)。
    NSArray<NSString *> *keywords = @[
        // 汎用フォーマット語・既知の手がかり
        @"Interstitial", @"Rewarded", @"Banner", @"Splash", @"AppOpen", @"NativeAd",
        @"Fullscreen", @"UnityAds", @"UADS", @"Playable", @"GFP", @"FAD",
        // 中国系(いずれも未対応SDKの発見用)。穿山甲の国内版CSJはBUAdSDK(BU*系)で、
        // 対応済みの海外版Pangle(PAG*)とは別SDK。优量汇=GDT*、百度百青藤=BaiduMobAd*、
        // 快手联盟=KSAd*、Mintegral=MTG*。聚合(メディエーション)側はGroMore・
        // AnyThink(TopOn)・TradPlus・WindMill(ToBid/Sigmob)。
        @"BUAd", @"GDT", @"BaiduMobAd", @"KSAd", @"MTG", @"GroMore", @"ABUAd",
        @"AnyThink", @"TradPlus", @"WindMill", @"Sigmob",
        // 日本系。アドフリくん=Adfurikun/ADF*、i-mobile=Imobile*、maio=Maio*、
        // Zucks=Zucks*/ZADN*、AMoAd、AdGeneration=ADG*、Geniee=GNAd*、nend=NAD*
        // (サービス終了済みだが旧アプリに残る)、Five=FiveAd*、fluct、AdStir。
        @"Adfurikun", @"ADF", @"Imobile", @"Maio", @"Zucks", @"ZADN", @"AMoAd",
        @"AdGeneration", @"ADG", @"Geniee", @"GNAd", @"Nend", @"NAD", @"FiveAd",
        @"Fluct", @"AdStir", @"MicroAd",
        // 英語圏・その他。AdColony、Fyber(旧Inneractive)、Tapjoy、Ogury、
        // Amazon APS=DTBAd*、Verve/HyBid、Start.io=StartApp*、Yandex、
        // VK広告(旧myTarget)=MTRG*、Bigo Ads、BidMachine、MobileFuse。
        @"AdColony", @"Fyber", @"Inneractive", @"Tapjoy", @"Ogury", @"DTBAd",
        @"HyBid", @"StartApp", @"Yandex", @"MTRG", @"Bigo", @"BidMachine", @"MobileFuse",
    ];
    int bufferCount = objc_getClassList(NULL, 0);
    if (bufferCount <= 0) {
        return;
    }
    Class *classes = (Class *)malloc(sizeof(Class) * (unsigned long)bufferCount);
    if (!classes) {
        return;
    }
    // ABFindClassBySuffixと同じ理由で、実際にバッファへ書き込まれた数にクランプする。
    int actualCount = objc_getClassList(classes, bufferCount);
    int limit = actualCount < bufferCount ? actualCount : bufferCount;
    NSMutableArray<NSString *> *matched = [NSMutableArray array];
    for (int i = 0; i < limit; i++) {
        const char *cName = class_getName(classes[i]);
        if (!cName) {
            continue;
        }
        NSString *name = @(cName);
        for (NSString *keyword in keywords) {
            if ([name rangeOfString:keyword].location != NSNotFound) {
                [matched addObject:name];
                break;
            }
        }
    }
    free(classes);
    ABDebugLog(@"[SCAN] %lu ad-like classes found:", (unsigned long)matched.count);
    for (NSString *name in matched) {
        ABDebugLog(@"[SCAN]   %@", name);
    }
}

/// ABLogSuspiciousAdClassesの汎用版。起動時の1回だけでなく、プレイアブル広告の
/// ViewController提示直後など任意のタイミングで呼び出し、その時点でロード済みの
/// クラスをキーワードで絞り込んで列挙する。Unity Adsのプレイアブル広告本体
/// (UnityAds.WebViewContainerViewController)はメソッドがほぼ無い薄いコンテナに過ぎず、
/// 報酬報告ロジックを持つ本体クラス(ブリッジ/リスナー等)は広告がロードされるまで
/// クラスローダーに現れない可能性があるため、起動時スキャンでは取りこぼす。
static void ABLogClassesContainingSubstringNow(NSString *substring) {
    int bufferCount = objc_getClassList(NULL, 0);
    if (bufferCount <= 0) {
        return;
    }
    Class *classes = (Class *)malloc(sizeof(Class) * (unsigned long)bufferCount);
    if (!classes) {
        return;
    }
    int actualCount = objc_getClassList(classes, bufferCount);
    int limit = actualCount < bufferCount ? actualCount : bufferCount;
    NSMutableArray<NSString *> *matched = [NSMutableArray array];
    for (int i = 0; i < limit; i++) {
        const char *cName = class_getName(classes[i]);
        if (!cName) {
            continue;
        }
        NSString *name = @(cName);
        if ([name rangeOfString:substring].location != NSNotFound) {
            [matched addObject:name];
        }
    }
    free(classes);
    ABDebugLog(@"[SCAN] %lu classes containing \"%@\" found (live scan):", (unsigned long)matched.count, substring);
    for (NSString *name in matched) {
        ABDebugLog(@"[SCAN]   %@", name);
    }
}

/// root自身、または子孫のうちクラス名にsubstringを含む最初のUIViewを探す。プレイアブル
/// 広告のViewController(UnityAds.WebViewContainerViewController)自体は実体を持たず、
/// 実際のWebView(VIEWDUMPで確認済みのUnityAds.ViewStateObservableWebView)が
/// 真の広告ロジックを保持している可能性が高いため、そちらを直接introspectする。
static UIView *_Nullable ABFindSubviewClassNameContaining(UIView *root, NSString *substring) {
    if (!root) {
        return nil;
    }
    if ([NSStringFromClass([root class]) rangeOfString:substring].location != NSNotFound) {
        return root;
    }
    for (UIView *subview in root.subviews) {
        UIView *found = ABFindSubviewClassNameContaining(subview, substring);
        if (found) {
            return found;
        }
    }
    return nil;
}

/// 指定クラス(インスタンスメソッド+クラスメソッド)の全メソッド名を診断ログに残す。
/// GFPInterstitialAd/GFPRewardedAdのshowFromRootViewController:フックがNGだったため、
/// 正しいメソッド名を実機で特定するための保険(Snow調査用)。
static void ABLogAllMethods(NSString *className) {
    Class cls = NSClassFromString(className);
    if (!cls) {
        ABDebugLog(@"[SCAN] class not found: %@", className);
        return;
    }
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    ABDebugLog(@"[SCAN] %@ instance methods (%u):", className, count);
    for (unsigned int i = 0; i < count; i++) {
        ABDebugLog(@"[SCAN]   -%@", NSStringFromSelector(method_getName(methods[i])));
    }
    free(methods);

    Class metaCls = object_getClass(cls);
    unsigned int classCount = 0;
    Method *classMethods = class_copyMethodList(metaCls, &classCount);
    ABDebugLog(@"[SCAN] %@ class methods (%u):", className, classCount);
    for (unsigned int i = 0; i < classCount; i++) {
        ABDebugLog(@"[SCAN]   +%@", NSStringFromSelector(method_getName(classMethods[i])));
    }
    free(classMethods);
}

/// 指定クラスの全プロパティ名と型エンコーディングを診断ログに残す。GFPBannerViewの
/// didMoveToWindowフックが発火しなかったため、YRKBannerGFPAdが実際に保持している
/// バナーView(bannerAdView等)の実クラスがGFPBannerViewとは別物である疑いがある。
static void ABLogAllProperties(NSString *className) {
    Class cls = NSClassFromString(className);
    if (!cls) {
        ABDebugLog(@"[SCAN] class not found: %@", className);
        return;
    }
    unsigned int count = 0;
    objc_property_t *props = class_copyPropertyList(cls, &count);
    ABDebugLog(@"[SCAN] %@ properties (%u):", className, count);
    for (unsigned int i = 0; i < count; i++) {
        const char *name = property_getName(props[i]);
        const char *attrs = property_getAttributes(props[i]);
        ABDebugLog(@"[SCAN]   %s : %s", name ?: "?", attrs ?: "?");
    }
    free(props);
}

/// 指定クラスの全ivar名と型エンコーディングを診断ログに残す。プロパティとして公開されて
/// いない内部状態(S2S検証フラグ、UnitySendMessage送信先のGameObject名など)を推測する
/// 手がかりにする(tokyo.plott.tes調査用)。
static void ABLogAllIvars(NSString *className) {
    Class cls = NSClassFromString(className);
    if (!cls) {
        ABDebugLog(@"[SCAN] class not found: %@", className);
        return;
    }
    unsigned int count = 0;
    Ivar *ivars = class_copyIvarList(cls, &count);
    ABDebugLog(@"[SCAN] %@ ivars (%u):", className, count);
    for (unsigned int i = 0; i < count; i++) {
        const char *name = ivar_getName(ivars[i]);
        const char *type = ivar_getTypeEncoding(ivars[i]);
        ABDebugLog(@"[SCAN]   %s : %s", name ?: "?", type ?: "?");
    }
    free(ivars);
}

#pragma mark - Install

void ABInstallThirdPartyAdHooks(void) {
    // Google AdMob
    ABLogSwizzle(@"GADInterstitialAd.presentFromRootViewController:",
                 ABSwizzleInstanceMethod(@"GADInterstitialAd", @selector(presentFromRootViewController:), (IMP)AB_NoOp_WithArg, kTypesArg));
    ABLogSwizzle(@"GADAppOpenAd.presentFromRootViewController:",
                 ABSwizzleInstanceMethod(@"GADAppOpenAd", @selector(presentFromRootViewController:), (IMP)AB_GADAppOpenAd_present, kTypesArg));
    ABLogSwizzle(@"GADRewardedAd.presentFromRootViewController:userDidEarnRewardHandler:",
                 ABSwizzleInstanceMethod(@"GADRewardedAd", @selector(presentFromRootViewController:userDidEarnRewardHandler:), (IMP)AB_GADRewardedAd_present, kTypesArgArg));
    ABInstallHideBannerHookSet(@"GADBannerView",
                               (IMP)AB_GADBannerView_didMoveToWindow, &ABOriginalGADBannerViewDidMoveToWindowIMP,
                               (IMP)AB_GADBannerView_setHidden, &ABOriginalGADBannerViewSetHiddenIMP,
                               (IMP)AB_GADBannerView_layoutSubviews, &ABOriginalGADBannerViewLayoutSubviewsIMP,
                               (IMP)AB_GADBannerView_setAlpha, &ABOriginalGADBannerViewSetAlphaIMP);

    // Meta Audience Network
    ABLogSwizzle(@"FBInterstitialAd.showAdFromRootViewController:",
                 ABSwizzleInstanceMethod(@"FBInterstitialAd", @selector(showAdFromRootViewController:), (IMP)AB_NoOp_WithArg, kTypesArg));
    ABLogSwizzle(@"FBRewardedVideoAd.showAdFromRootViewController:",
                 ABSwizzleInstanceMethod(@"FBRewardedVideoAd", NSSelectorFromString(@"showAdFromRootViewController:"), (IMP)AB_FBRewardedVideoAd_showAdFromRootViewController, kTypesArg));
    ABLogSwizzle(@"FBRewardedVideoAd.showAdFromRootViewController:animated:",
                 ABSwizzleInstanceMethod(@"FBRewardedVideoAd", NSSelectorFromString(@"showAdFromRootViewController:animated:"), (IMP)AB_FBRewardedVideoAd_showAdFromRootViewController_animated, kTypesArgBool));
    ABInstallHideBannerHookSet(@"FBAdView",
                               (IMP)AB_FBAdView_didMoveToWindow, &ABOriginalFBAdViewDidMoveToWindowIMP,
                               (IMP)AB_FBAdView_setHidden, &ABOriginalFBAdViewSetHiddenIMP,
                               (IMP)AB_FBAdView_layoutSubviews, &ABOriginalFBAdViewLayoutSubviewsIMP,
                               (IMP)AB_FBAdView_setAlpha, &ABOriginalFBAdViewSetAlphaIMP);

    // ironSource
    ABLogSwizzle(@"ISUnityAdsAdapter.showInterstitialWithViewController:adapterConfig:delegate:",
                 ABSwizzleInstanceMethod(@"ISUnityAdsAdapter", NSSelectorFromString(@"showInterstitialWithViewController:adapterConfig:delegate:"), (IMP)AB_ISUnityAdsAdapter_showInterstitial, kTypesArgArgArg));
    ABInstallHideBannerHookSet(@"LPMBannerAdView",
                               (IMP)AB_LPMBannerAdView_didMoveToWindow, &ABOriginalLPMBannerAdViewDidMoveToWindowIMP,
                               (IMP)AB_LPMBannerAdView_setHidden, &ABOriginalLPMBannerAdViewSetHiddenIMP,
                               (IMP)AB_LPMBannerAdView_layoutSubviews, &ABOriginalLPMBannerAdViewLayoutSubviewsIMP,
                               (IMP)AB_LPMBannerAdView_setAlpha, &ABOriginalLPMBannerAdViewSetAlphaIMP);

    // AdGeneration(ADG): Web広告の本体はSwift実装。ネイティブ型バナーは、広告本体と
    // 情報アイコンをまとめる外側のViewを対象にする(内側だけ隠すとアイコンと枠が残る)。
    ABInstallHideBannerHookSet(@"ADGSwift.ADGAdWebView",
                               (IMP)AB_ADGAdWebView_didMoveToWindow, &ABOriginalADGAdWebViewDidMoveToWindowIMP,
                               (IMP)AB_ADGAdWebView_setHidden, &ABOriginalADGAdWebViewSetHiddenIMP,
                               (IMP)AB_ADGAdWebView_layoutSubviews, &ABOriginalADGAdWebViewLayoutSubviewsIMP,
                               (IMP)AB_ADGAdWebView_setAlpha, &ABOriginalADGAdWebViewSetAlphaIMP);
    ABInstallHideBannerHookSet(@"InADGNativeAdTemplateBannerView",
                               (IMP)AB_InADGNativeAdTemplateBannerView_didMoveToWindow, &ABOriginalInADGNativeAdTemplateBannerViewDidMoveToWindowIMP,
                               (IMP)AB_InADGNativeAdTemplateBannerView_setHidden, &ABOriginalInADGNativeAdTemplateBannerViewSetHiddenIMP,
                               (IMP)AB_InADGNativeAdTemplateBannerView_layoutSubviews, &ABOriginalInADGNativeAdTemplateBannerViewLayoutSubviewsIMP,
                               (IMP)AB_InADGNativeAdTemplateBannerView_setAlpha, &ABOriginalInADGNativeAdTemplateBannerViewSetAlphaIMP);

    ABInstallHideBannerHookSet(@"ISBannerView",
                               (IMP)AB_ISBannerView_didMoveToWindow, &ABOriginalISBannerViewDidMoveToWindowIMP,
                               (IMP)AB_ISBannerView_setHidden, &ABOriginalISBannerViewSetHiddenIMP,
                               (IMP)AB_ISBannerView_layoutSubviews, &ABOriginalISBannerViewLayoutSubviewsIMP,
                               (IMP)AB_ISBannerView_setAlpha, &ABOriginalISBannerViewSetAlphaIMP);

    // AppLovin MAX: インタースティシャル・リワード・アプリ起動時オープン広告は同じshow系APIを共有
    ABInstallMAXFullscreenAdHooks(@"MAInterstitialAd", NO);
    // MARewardedAdはdelegate偽装(ABNotifyMAXDelegate、didClickAd:追加・ALAtomicBooleanフラグ
    // 強制まで試した)では「広告の取得に失敗しました」表示とともに報酬が付与されない問題が
    // tokyo.plott.tesの実機検証で確定した。ALMediatedFullscreenAdのadViewControllerObserver
    // DelaySeconds等のプロパティから、SDKがshow後に実際のViewController提示を別タイマーで
    // 監視しており、show自体を完全にブロックするとこの監視に失敗することが原因と判断。
    // showはブロックせず元の実装に任せ、表示直後に自動で閉じる方式に切り替えた
    // (ABInstallMAXRewardedAutoClose、上記参照)。
    ABInstallMAXRewardedAutoClose();
    // MARewardedInterstitialAd(リワード付きインタースティシャル、プレイアブルクリエイティブが
    // 配信されることもある)はREADME公開時点で対応漏れだった。Godusの実機テストで、対応済みの
    // MARewardedAd/MAInterstitialAdはブロックできているのに別の広告(AppLovinのプレイアブル)が
    // 素通りする不具合として発覚した。show系APIはMARewardedAdと共通のため同じ汎用フックで足りる。
    ABInstallMAXFullscreenAdHooks(@"MARewardedInterstitialAd", YES);
    ABInstallMAXFullscreenAdHooks(@"MAAppOpenAd", NO);
    ABInstallHideBannerHookSet(@"MAAdView",
                               (IMP)AB_MAAdView_didMoveToWindow, &ABOriginalMAAdViewDidMoveToWindowIMP,
                               (IMP)AB_MAAdView_setHidden, &ABOriginalMAAdViewSetHiddenIMP,
                               (IMP)AB_MAAdView_layoutSubviews, &ABOriginalMAAdViewLayoutSubviewsIMP,
                               (IMP)AB_MAAdView_setAlpha, &ABOriginalMAAdViewSetAlphaIMP);
    // Unity統合ではMAUnityAdManagerがロード済み広告のMAAdインスタンスを保持しているため、
    // その受け渡し口(didLoadAd:)を横取りしてキャプチャしておく(ABNotifyMAXDelegateが使う)。
    ABInstallMAUnityAdManagerCaptureHook();

    // Chartboost
    ABLogSwizzle(@"CHBInterstitial.showFromViewController:",
                 ABSwizzleInstanceMethod(@"CHBInterstitial", NSSelectorFromString(@"showFromViewController:"), (IMP)AB_NoOp_WithArg, kTypesArg));
    ABLogSwizzle(@"CHBInterstitial.show",
                 ABSwizzleInstanceMethod(@"CHBInterstitial", NSSelectorFromString(@"show"), (IMP)AB_NoOp_Void, kTypesVoid));

    // InMobi: Swift実装のためObjective-Cランタイム上のクラス名は
    // `_TtC9InMobiSDK14IMInterstitial`のようにモジュール名を含む形にマングルされ、
    // SDKバージョンで変わりうるためサフィックス一致で解決する。
    ABLogSwizzle(@"*IMInterstitial.showFrom:",
                 ABSwizzleInstanceMethodBySuffix(@"IMInterstitial", NSSelectorFromString(@"showFrom:"), (IMP)AB_NoOp_WithArg, kTypesArg));
    ABInstallHideBannerHookSetBySuffix(@"IMBanner",
                                       (IMP)AB_IMBanner_didMoveToWindow, &ABOriginalIMBannerDidMoveToWindowIMP,
                                       (IMP)AB_IMBanner_setHidden, &ABOriginalIMBannerSetHiddenIMP,
                                       (IMP)AB_IMBanner_layoutSubviews, &ABOriginalIMBannerLayoutSubviewsIMP,
                                       (IMP)AB_IMBanner_setAlpha, &ABOriginalIMBannerSetAlphaIMP);

    // AdSurgeSDK (AppLovin MAXのカスタムメディエーションネットワーク、Tencent GDTベース)
    ABInstallAdSurgeFullscreenAdHooks(@"AdSurgeInterstitialAd", NO);
    ABInstallAdSurgeFullscreenAdHooks(@"AdSurgeRewardedAd", YES);
    ABInstallAdSurgeFullscreenAdHooks(@"AdSurgeAppOpenAd", NO);
    ABInstallHideBannerHookSet(@"AdSurgeBannerAdView",
                               (IMP)AB_AdSurgeBannerAdView_didMoveToWindow, &ABOriginalAdSurgeBannerAdViewDidMoveToWindowIMP,
                               (IMP)AB_AdSurgeBannerAdView_setHidden, &ABOriginalAdSurgeBannerAdViewSetHiddenIMP,
                               (IMP)AB_AdSurgeBannerAdView_layoutSubviews, &ABOriginalAdSurgeBannerAdViewLayoutSubviewsIMP,
                               (IMP)AB_AdSurgeBannerAdView_setAlpha, &ABOriginalAdSurgeBannerAdViewSetAlphaIMP);

    // MolocoSDK: インタースティシャル/リワード共用の実体クラスPublisherFullscreenAdは
    // NSObjectを継承したSwiftクラス。ランタイム上の名前はSDKバージョンで
    // マングルされうるためサフィックス一致で解決する。MAX経由(delegateがAppLovin自前の
    // ブリッジクラス)の場合は元の実装に任せる必要があるため、original IMPを保持できる
    // KeepingOriginal版を使う(ABFindClassBySuffixでクラス自体は解決してから渡す)。
    Class molocoCls = ABFindClassBySuffix(@"PublisherFullscreenAd");
    ABLogSwizzle(@"*PublisherFullscreenAd.showFrom: (MAX-aware)",
                 ABSwizzleInstanceMethodKeepingOriginal(molocoCls, NSSelectorFromString(@"showFrom:"), (IMP)AB_Moloco_showFrom, kTypesArg, &ABOriginalMolocoShowFromIMP));
    ABLogSwizzle(@"*PublisherFullscreenAd.showFrom:muted: (MAX-aware)",
                 ABSwizzleInstanceMethodKeepingOriginal(molocoCls, NSSelectorFromString(@"showFrom:muted:"), (IMP)AB_Moloco_showFrom_muted, kTypesArgBool, &ABOriginalMolocoShowFromMutedIMP));
    ABInstallHideBannerHookSet(@"MolocoBannerAdView",
                               (IMP)AB_MolocoBannerAdView_didMoveToWindow, &ABOriginalMolocoBannerAdViewDidMoveToWindowIMP,
                               (IMP)AB_MolocoBannerAdView_setHidden, &ABOriginalMolocoBannerAdViewSetHiddenIMP,
                               (IMP)AB_MolocoBannerAdView_layoutSubviews, &ABOriginalMolocoBannerAdViewLayoutSubviewsIMP,
                               (IMP)AB_MolocoBannerAdView_setAlpha, &ABOriginalMolocoBannerAdViewSetAlphaIMP);

    // Unity Ads本体(SDK 4.x系の新API)。UADSInterstitialAd/UADSRewardedAd/UADSBannerViewは
    // "UADS"プレフィックスでObjective-Cブリッジされたクラスで、実際の表示エントリポイント。
    // AppLovin MAXのALUnityAdsMediationAdapter経由でも、結局この2クラスのshow:delegate:が呼ばれる。
    ABLogSwizzle(@"UADSInterstitialAd.show:delegate:",
                 ABSwizzleInstanceMethod(@"UADSInterstitialAd", NSSelectorFromString(@"show:delegate:"), (IMP)AB_NoOp_WithArgArg, kTypesArgArg));
    // 2048 v4.0.8で確認したSwiftの実ランタイム名。旧名とは別にインストールする。
    // サフィックス探索で別の同名クラスを先に拾って成功キャッシュに入れる問題も避ける。
    ABLogSwizzle(@"_TtC8UnityAds18UADSInterstitialAd.show:delegate:",
                 ABSwizzleInstanceMethod(@"_TtC8UnityAds18UADSInterstitialAd", NSSelectorFromString(@"show:delegate:"), (IMP)AB_UADSInterstitialAd_show_delegate, kTypesArgArg));
    // MAXブリッジ経由では元のshowへパススルーするため、元IMPを保持する版を使う。
    ABLogSwizzle(@"UADSRewardedAd.show:delegate:",
                 ABSwizzleInstanceMethodKeepingOriginal(NSClassFromString(@"UADSRewardedAd"), NSSelectorFromString(@"show:delegate:"), (IMP)AB_UADSRewardedAd_show_delegate, kTypesArgArg, &ABOriginalUADSRewardedAdShowDelegateIMP));
    ABInstallHideBannerHookSet(@"UADSBannerView",
                               (IMP)AB_UADSBannerView_didMoveToWindow, &ABOriginalUADSBannerViewDidMoveToWindowIMP,
                               (IMP)AB_UADSBannerView_setHidden, &ABOriginalUADSBannerViewSetHiddenIMP,
                               (IMP)AB_UADSBannerView_layoutSubviews, &ABOriginalUADSBannerViewLayoutSubviewsIMP,
                               (IMP)AB_UADSBannerView_setAlpha, &ABOriginalUADSBannerViewSetAlphaIMP);
    // UADSBannerViewを包む中間View(SDKバージョンによって存在)。バナー自体を隠す保険として両方叩く。
    ABInstallHideBannerHookSet(@"UADSBannerWrapperView",
                               (IMP)AB_UADSBannerWrapperView_didMoveToWindow, &ABOriginalUADSBannerWrapperViewDidMoveToWindowIMP,
                               (IMP)AB_UADSBannerWrapperView_setHidden, &ABOriginalUADSBannerWrapperViewSetHiddenIMP,
                               (IMP)AB_UADSBannerWrapperView_layoutSubviews, &ABOriginalUADSBannerWrapperViewLayoutSubviewsIMP,
                               (IMP)AB_UADSBannerWrapperView_setAlpha, &ABOriginalUADSBannerWrapperViewSetAlphaIMP);
    // UADSBannerAdはロード管理を担うクラスで、displayBannerが実際の表示トリガー。
    ABLogSwizzle(@"UADSBannerAd.displayBanner",
                 ABSwizzleInstanceMethod(@"UADSBannerAd", NSSelectorFromString(@"displayBanner"), (IMP)AB_NoOp_Void, kTypesVoid));

    // Unity Ads本体のレガシー静的API。`+[UnityAds show:placementId:options:]` /
    // `+[UnityAds show:placementId:options:showDelegate:]`というクラスメソッド(インスタンスではない)。
    // UnityAdsクラス自体はSwift実装のためランタイム上の名前がSDKバージョンでマングルされうる
    // (実測値: `_TtC8UnityAds8UnityAds`)ためサフィックス一致で解決する。
    // optionsなしの入口も個別にフックする(Swift内部呼出しはObjCの別入口を通るとは限らない)。
    // MAXブリッジ経由では元のshowへパススルーするため、メタクラスに対して元IMP保持版を使う。
    Class unityAdsCls = ABFindClassBySuffix(@"UnityAds");
    Class unityAdsMetaCls = unityAdsCls ? object_getClass(unityAdsCls) : nil;
    ABLogSwizzle(@"*UnityAds(class).show:placementId:showDelegate:",
                 ABSwizzleInstanceMethodKeepingOriginal(unityAdsMetaCls, NSSelectorFromString(@"show:placementId:showDelegate:"), (IMP)AB_UnityAdsClass_show_placementId_showDelegate, kTypesArgArgArg, &ABOriginalUnityAdsShowPlacementShowDelegateIMP));
    ABLogSwizzle(@"*UnityAds(class).show:placementId:options:",
                 ABSwizzleClassMethodBySuffix(@"UnityAds", NSSelectorFromString(@"show:placementId:options:"), (IMP)AB_NoOp_WithArgArgArg, kTypesArgArgArg));
    ABLogSwizzle(@"*UnityAds(class).show:placementId:options:showDelegate:",
                 ABSwizzleInstanceMethodKeepingOriginal(unityAdsMetaCls, NSSelectorFromString(@"show:placementId:options:showDelegate:"), (IMP)AB_UnityAdsClass_show_placementId_options_showDelegate, kTypesArgArgArgArg, &ABOriginalUnityAdsShowPlacementOptionsShowDelegateIMP));

    // Smaato (Appodealのメディエーション先の一つ)
    ABLogSwizzle(@"SMAInterstitial.showFromViewController:",
                 ABSwizzleInstanceMethod(@"SMAInterstitial", NSSelectorFromString(@"showFromViewController:"), (IMP)AB_Smaato_showFromViewController_NoReward, kTypesArg));
    ABLogSwizzle(@"SMARewardedInterstitial.showFromViewController:",
                 ABSwizzleInstanceMethod(@"SMARewardedInterstitial", NSSelectorFromString(@"showFromViewController:"), (IMP)AB_Smaato_showFromViewController_Reward, kTypesArg));
    ABInstallHideBannerHookSet(@"SMABannerView",
                               (IMP)AB_SMABannerView_didMoveToWindow, &ABOriginalSMABannerViewDidMoveToWindowIMP,
                               (IMP)AB_SMABannerView_setHidden, &ABOriginalSMABannerViewSetHiddenIMP,
                               (IMP)AB_SMABannerView_layoutSubviews, &ABOriginalSMABannerViewLayoutSubviewsIMP,
                               (IMP)AB_SMABannerView_setAlpha, &ABOriginalSMABannerViewSetAlphaIMP);

    // Pangle (ByteDance/TikTok系。Snowで実機確認: Interstitialは現行名PAGInterstitialAdでは
    // なく旧世代命名PAGLInterstitialAdだったため両方フックする)
    ABLogSwizzle(@"PAGInterstitialAd.presentFromRootViewController:",
                 ABSwizzleInstanceMethod(@"PAGInterstitialAd", NSSelectorFromString(@"presentFromRootViewController:"), (IMP)AB_Pangle_presentFromRootViewController_NoReward, kTypesArg));
    ABLogSwizzle(@"PAGLInterstitialAd.presentFromRootViewController:",
                 ABSwizzleInstanceMethod(@"PAGLInterstitialAd", NSSelectorFromString(@"presentFromRootViewController:"), (IMP)AB_Pangle_presentFromRootViewController_NoReward, kTypesArg));
    // PAGRewardedAdはアプリ自身のPangle SDK直接利用とAppLovin MAXのPangleメディエーション
    // アダプタ経由の両方があり得るため、delegateの実クラス名で分岐する(上記
    // AB_PAGRewardedAd_presentFromRootViewController_Conditional参照)。
    ABLogSwizzle(@"PAGRewardedAd.presentFromRootViewController: (MAX-aware)",
                 ABSwizzleInstanceMethodKeepingOriginal(NSClassFromString(@"PAGRewardedAd"), NSSelectorFromString(@"presentFromRootViewController:"), (IMP)AB_PAGRewardedAd_presentFromRootViewController_Conditional, kTypesArg, &ABOriginalPAGRewardedAdPresentFromRootViewControllerIMP));
    ABInstallHideBannerHookSet(@"PAGBannerAd",
                               (IMP)AB_PAGBannerAd_didMoveToWindow, &ABOriginalPAGBannerAdDidMoveToWindowIMP,
                               (IMP)AB_PAGBannerAd_setHidden, &ABOriginalPAGBannerAdSetHiddenIMP,
                               (IMP)AB_PAGBannerAd_layoutSubviews, &ABOriginalPAGBannerAdLayoutSubviewsIMP,
                               (IMP)AB_PAGBannerAd_setAlpha, &ABOriginalPAGBannerAdSetAlphaIMP);

    // Vungle Ads SDK(新API、名前空間VungleAdsSDK。Snowで実機確認)
    ABLogSwizzle(@"VungleAdsSDK.VungleInterstitial.presentWith:",
                 ABSwizzleInstanceMethod(@"VungleAdsSDK.VungleInterstitial", NSSelectorFromString(@"presentWith:"), (IMP)AB_VungleAdsSDK_presentWith_NoReward, kTypesArg));
    ABLogSwizzle(@"VungleAdsSDK.VungleRewarded.presentWith:",
                 ABSwizzleInstanceMethod(@"VungleAdsSDK.VungleRewarded", NSSelectorFromString(@"presentWith:"), (IMP)AB_VungleAdsSDK_presentWith_Reward, kTypesArg));
    ABInstallHideBannerHookSet(@"VungleAdsSDK.VungleBannerView",
                               (IMP)AB_VungleAdsSDKBannerView_didMoveToWindow, &ABOriginalVungleAdsSDKBannerViewDidMoveToWindowIMP,
                               (IMP)AB_VungleAdsSDKBannerView_setHidden, &ABOriginalVungleAdsSDKBannerViewSetHiddenIMP,
                               (IMP)AB_VungleAdsSDKBannerView_layoutSubviews, &ABOriginalVungleAdsSDKBannerViewLayoutSubviewsIMP,
                               (IMP)AB_VungleAdsSDKBannerView_setAlpha, &ABOriginalVungleAdsSDKBannerViewSetAlphaIMP);

    // GFP (NAVER/LINE系列の自社広告プラットフォーム"Global Fit Platform"。Snowで実機確認)
    ABLogSwizzle(@"GFPInterstitialAd.show:",
                 ABSwizzleInstanceMethod(@"GFPInterstitialAd", NSSelectorFromString(@"show:"), (IMP)AB_GFPInterstitialAd_show, kTypesArg));
    ABLogSwizzle(@"GFPRewardedAd.show:",
                 ABSwizzleInstanceMethod(@"GFPRewardedAd", NSSelectorFromString(@"show:"), (IMP)AB_GFPRewardedAd_show, kTypesArg));
    ABInstallHideBannerHookSet(@"GFPBannerView",
                               (IMP)AB_GFPBannerView_didMoveToWindow, &ABOriginalGFPBannerViewDidMoveToWindowIMP,
                               (IMP)AB_GFPBannerView_setHidden, &ABOriginalGFPBannerViewSetHiddenIMP,
                               (IMP)AB_GFPBannerView_layoutSubviews, &ABOriginalGFPBannerViewLayoutSubviewsIMP,
                               (IMP)AB_GFPBannerView_setAlpha, &ABOriginalGFPBannerViewSetAlphaIMP);

    // Mintegral (MAX経由は自動クローズ+converted強制、直接利用は表示入口でブロック)
    ABLogSwizzle(@"MTGRewardAdManager.showVideoWithPlacementId:unitId:withRewardId:userId:delegate:viewController: (MAX-aware)",
                 ABSwizzleInstanceMethodKeepingOriginal(NSClassFromString(@"MTGRewardAdManager"), NSSelectorFromString(@"showVideoWithPlacementId:unitId:withRewardId:userId:delegate:viewController:"), (IMP)AB_MTGRewardAdManager_showVideo, kTypesSixArgs, &ABOriginalMTGRewardShowVideoIMP));
    ABLogSwizzle(@"MTGBidRewardAdManager.showVideoWithPlacementId:unitId:withRewardId:userId:delegate:viewController: (MAX-aware)",
                 ABSwizzleInstanceMethodKeepingOriginal(NSClassFromString(@"MTGBidRewardAdManager"), NSSelectorFromString(@"showVideoWithPlacementId:unitId:withRewardId:userId:delegate:viewController:"), (IMP)AB_MTGBidRewardAdManager_showVideo, kTypesSixArgs, &ABOriginalMTGBidRewardShowVideoIMP));

    // FAD(正体不明、Snowの画面下部に実機VIEWDUMPでFADInformationIconView=iマーク本体を含む
    // ネイティブ広告レイアウトとして確認。GFPBannerViewのdidMoveToWindowが発火しなかった
    // ことから、GFPBannerViewではなくこちらが実際に使われているバナー広告の実体と推測)。
    ABInstallHideBannerHookSet(@"FADCustomLayoutBaseView",
                               (IMP)AB_FADCustomLayoutBaseView_didMoveToWindow, &ABOriginalFADCustomLayoutBaseViewDidMoveToWindowIMP,
                               (IMP)AB_FADCustomLayoutBaseView_setHidden, &ABOriginalFADCustomLayoutBaseViewSetHiddenIMP,
                               (IMP)AB_FADCustomLayoutBaseView_layoutSubviews, &ABOriginalFADCustomLayoutBaseViewLayoutSubviewsIMP,
                               (IMP)AB_FADCustomLayoutBaseView_setAlpha, &ABOriginalFADCustomLayoutBaseViewSetAlphaIMP);
    // FADCustomLayoutBaseView自身はhidden化に成功しても、その親であるFADAdViewCustomLayoutが
    // 高さ64pt分のレイアウトスペースを確保したまま画面に残り、白い帯として見え続けることを
    // 実機で確認した(Snow)。親コンテナ自体も非表示化する。
    ABInstallHideBannerHookSet(@"FADAdViewCustomLayout",
                               (IMP)AB_FADAdViewCustomLayout_didMoveToWindow, &ABOriginalFADAdViewCustomLayoutDidMoveToWindowIMP,
                               (IMP)AB_FADAdViewCustomLayout_setHidden, &ABOriginalFADAdViewCustomLayoutSetHiddenIMP,
                               (IMP)AB_FADAdViewCustomLayout_layoutSubviews, &ABOriginalFADAdViewCustomLayoutLayoutSubviewsIMP,
                               (IMP)AB_FADAdViewCustomLayout_setAlpha, &ABOriginalFADAdViewCustomLayoutSetAlphaIMP);

    // 診断: 広告関連クラスの登録状況をログに残す。ABInstallThirdPartyAdHooks自体は
    // dyldの新規イメージロード通知のたびに何度も呼ばれうる(ABConstructor.m参照)ため、
    // 全クラスを毎回スキャンするこの処理はdispatch_onceで1回だけに制限する。
    static dispatch_once_t scanOnceToken;
    dispatch_once(&scanOnceToken, ^{
        ABLogSuspiciousAdClasses();
        // Snow調査用: GFPInterstitialAd/GFPRewardedAdのshowFromRootViewController:フックが
        // NGだったため、正しいメソッド名と、Snowアプリ自身のGFPラッパー(YRInterstitialPopupGFPAd
        // 等、実際の表示エントリーポイントである可能性)のメソッド名を確認する。
        ABLogAllMethods(@"GFPInterstitialAd");
        ABLogAllMethods(@"GFPRewardedAd");
        ABLogAllMethods(@"YRInterstitialPopupGFPAd");
        ABLogAllMethods(@"YRInterstitialRewardGFPAd");
        ABLogAllMethods(@"YRInterstitialDaroAd");
        ABLogAllMethods(@"YRKBannerGFPAd");
        ABLogAllProperties(@"YRKBannerGFPAd");
        // GFPInterstitialAd.show:/GFPRewardedAd.show:はフックできているのに発火しなかった。
        // YRInterstitialPopupGFPAd/YRInterstitialRewardGFPAdのメソッド名(interstitialAdManager:
        // didXXX:)から、実際の表示要求はGFPInterstitialAdManager/GFPRewardedAdManager経由で
        // 行われ、show:はそこから内部的に呼ばれる別の経路の可能性がある。Managerクラス自体の
        // メソッド一覧を調べる。
        ABLogAllMethods(@"GFPInterstitialAdManager");
        ABLogAllMethods(@"GFPRewardedAdManager");
    });
}
