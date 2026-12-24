#import "LCABPlugin.h"
#import <objc/runtime.h>

// pixivは画面下に広告用の枠(50pt)を常設し、広告情報を取得できなくても空のまま残す。
// 本体は対応SDKのバナーが届いたときに枠を畳むため、広告が届かない場合と自社広告の場合は
// ここで枠そのものを畳む。会員状態や通信には触れない。
static const CGFloat kAdSlotHeight = 50.0;

static id StoredObject(id owner, const char *name) {
    Ivar ivar = class_getInstanceVariable([owner class], name);
    return ivar ? object_getIvar(owner, ivar) : nil;
}

static void CollapseAdSlot(const LCABPluginAPI *api, UIViewController *host) {
    NSMutableArray<UIView *> *views = [NSMutableArray array];
    id background = StoredObject(host, "adBackgroundView");
    if ([background isKindOfClass:[UIView class]]) {
        [views addObject:background];
    }
    // 新しい画面では、広告は背景の中ではなく隣に置かれる。
    id ads = StoredObject(host, "adNavigationController");
    if ([ads isKindOfClass:[UIViewController class]] && [ads viewIfLoaded]) {
        [views addObject:[ads view]];
    }
    if (views.count > 0) {
        api->collapseSlot(host, views, kAdSlotHeight);
    }
}

/// アプリが枠を表示・予約する処理の直後に畳み直す。
static void CollapseAfter(const LCABPluginAPI *api, Class cls, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    __block IMP original = NULL;
    IMP hook = [name hasSuffix:@":"]
        ? imp_implementationWithBlock(^(UIViewController *host, BOOL animated) {
            ((void (*)(id, SEL, BOOL))original)(host, selector, animated);
            CollapseAdSlot(api, host);
        })
        : imp_implementationWithBlock(^(UIViewController *host) {
            ((void (*)(id, SEL))original)(host, selector);
            CollapseAdSlot(api, host);
        });
    BOOL ok = api->hookMethod(cls, selector, hook, &original);
    api->log([NSString stringWithFormat:@"pixiv: %@.%@ -> %@", NSStringFromClass(cls), name, ok ? @"OK" : @"NG"]);
}

__attribute__((constructor))
static void LCABPixivEntry(void) {
    LCABPluginStart(1, ^(const LCABPluginAPI *api) {
        if (![api->appBundleID() isEqualToString:@"net.pxv.iphone"]) {
            return;
        }
        api->log(@"pixiv plugin " AB_TWEAK_VERSION);
        for (NSString *className in @[@"Legacy.AdContainingViewController", @"Ads.AdContainingViewController"]) {
            Class cls = NSClassFromString(className);
            if (!cls) {
                api->log([NSString stringWithFormat:@"pixiv: %@ not found", className]);
                continue;
            }
            for (NSString *name in @[@"viewDidLoad", @"viewWillAppear:", @"updateAdVisibility"]) {
                CollapseAfter(api, cls, name);
            }
        }
    });
}
