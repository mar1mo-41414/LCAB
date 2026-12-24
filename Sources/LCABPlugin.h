#import <UIKit/UIKit.h>
#import <dlfcn.h>

NS_ASSUME_NONNULL_BEGIN

/// LCAdBlocker本体とアプリ別プラグイン(LCAB-*.dylib)の境界。
/// 本体とプラグインは別々に更新されるため、構造体は末尾への追加だけにし、追加時に版を上げる。
#define LCAB_PLUGIN_API_VERSION 1

typedef struct {
    uint32_t version;
    /// アプリ本来のバンドルID。LiveContainerのIDで動かす設定でも元のIDを返す。
    NSString *_Nullable (*_Nonnull appBundleID)(void);
    /// lcadblocker.logへ[PLUGIN]付きで書く。
    void (*_Nonnull log)(NSString *message);
    /// clsだけに差し込み、継承元は変更しない。元の実装を取得できなければNO。
    BOOL (*_Nonnull hookMethod)(Class _Nullable cls, SEL selector, IMP replacement, IMP _Nullable *_Nonnull original);
    /// viewsを隠し、hostがそのために追加したreservedHeight分のセーフエリアを返す。
    /// viewsが隠れたままの間、同じ量の再予約も受け付けない。
    void (*_Nonnull collapseSlot)(UIViewController *host, NSArray<UIView *> *views, CGFloat reservedHeight);
} LCABPluginAPI;

/// 本体が読み込まれたときに通知される。objectはLCABPluginAPIを指すNSValue。
static NSString *const LCABPluginAPIReadyNotification = @"LCABPluginAPIReady";

/// 本体が使えるようになったらstartを1回呼ぶ。読み込み順はどちらが先でもよく、
/// 本体が無い、または古い場合は何もしない。
static inline void LCABPluginStart(uint32_t requiredVersion, void (^start)(const LCABPluginAPI *api)) {
    const LCABPluginAPI *(*getAPI)(void) = (const LCABPluginAPI *(*)(void))dlsym(RTLD_DEFAULT, "LCABGetPluginAPI");
    if (getAPI) {
        if (getAPI()->version >= requiredVersion) {
            start(getAPI());
        }
        return;
    }
    __block id observer = [NSNotificationCenter.defaultCenter addObserverForName:LCABPluginAPIReadyNotification object:nil queue:nil usingBlock:^(NSNotification *note) {
        const LCABPluginAPI *api = ((NSValue *)note.object).pointerValue;
        [NSNotificationCenter.defaultCenter removeObserver:observer];
        observer = nil;
        if (api->version >= requiredVersion) {
            start(api);
        }
    }];
}

NS_ASSUME_NONNULL_END
