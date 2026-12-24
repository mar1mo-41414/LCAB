#import "ABPluginAPI.h"
#import "ABDebugLog.h"
#import "ABSwizzle.h"
#import "ABThirdPartyAdHooks.h"
#import "LCABPlugin.h"

NSString *ABAppBundleID(void) {
    NSBundle *app = NSBundle.mainBundle;
    // 「LiveContainerのバンドルIDを使う」設定ではInfo.plist自体が書き換わる。元のIDは
    // アプリ内のLCAppInfo.plistに退避されている(キーの綴りはLiveContainer側の表記)。
    NSDictionary *lcInfo = [NSDictionary dictionaryWithContentsOfFile:[app.bundlePath stringByAppendingPathComponent:@"LCAppInfo.plist"]];
    NSString *originalID = lcInfo[@"LCOrignalBundleIdentifier"];
    return [lcInfo[@"doUseLCBundleId"] boolValue] && originalID ? originalID : app.bundleIdentifier;
}

static void ABPluginLog(NSString *message) {
    ABDebugLog(@"[PLUGIN] %@", message);
}

static BOOL ABPluginHookMethod(Class cls, SEL selector, IMP replacement, IMP *original) {
    *original = NULL;
    Method method = class_getInstanceMethod(cls, selector);
    // 同じメソッドが既にフック済みの場合、ヘルパーは元の実装を返さずに成功扱いにする。
    return method && ABSwizzleInstanceMethodKeepingOriginal(cls, selector, replacement, method_getTypeEncoding(method), original) && *original;
}

__attribute__((visibility("default")))
const LCABPluginAPI *LCABGetPluginAPI(void) {
    static const LCABPluginAPI api = {
        .version = LCAB_PLUGIN_API_VERSION,
        .appBundleID = ABAppBundleID,
        .log = ABPluginLog,
        .hookMethod = ABPluginHookMethod,
        .collapseSlot = ABCollapseSlotViews,
    };
    return &api;
}

void ABAnnouncePluginAPI(void) {
    [NSNotificationCenter.defaultCenter postNotificationName:LCABPluginAPIReadyNotification object:[NSValue valueWithPointer:LCABGetPluginAPI()]];
}
