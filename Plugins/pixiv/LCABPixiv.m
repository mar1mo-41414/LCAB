#import "LCABPlugin.h"
#import <objc/runtime.h>

#pragma mark - 画面下の広告枠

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

#pragma mark - 作品ページ内の自社広告

// 行の高さはセルを作る前にまとめて計算されるため、その時点ではどれが広告か分からない。高さから
// 推測すると同じ高さの本文を消しうるので、広告専用のセルが作られてから、その行だけを畳む。
@interface LCABPixivAdRow : NSObject
@property (nonatomic, weak) UITableViewCell *cell;
@property (nonatomic, nullable) NSIndexPath *path;
@property (nonatomic) CGFloat height; // アプリが本来返す高さ。行がずれたときに別の行を畳まないための照合用
@property (nonatomic) BOOL checking;
@property (nonatomic) BOOL replaced; // 記録した位置に広告以外の行が来た
@end
@implementation LCABPixivAdRow
@end
static char kAdRowKey;

/// アプリの更新途中に計算し直すと、行数の不一致で例外になる。
static BOOL TableMatchesDataSource(UITableView *table) {
    id<UITableViewDataSource> source = table.dataSource;
    if (!source || table.hasUncommittedUpdates || table.numberOfSections != [source numberOfSectionsInTableView:table]) {
        return NO;
    }
    for (NSInteger i = 0; i < table.numberOfSections; i++) {
        if ([table numberOfRowsInSection:i] != [source tableView:table numberOfRowsInSection:i]) {
            return NO;
        }
    }
    return YES;
}

/// 広告セルの現在位置を確かめ、変わっていれば高さを計算し直す。
static void UpdateAdRow(UITableView *table, LCABPixivAdRow *row) {
    NSIndexPath *path = row.cell ? [table indexPathForCell:row.cell] : nil;
    // 画面外に出ただけなら位置は分からないので、記録を残す。捨てると余白が戻り、表示位置もずれる。
    if ((!path && !row.replaced) || (path && [path isEqual:row.path]) || !TableMatchesDataSource(table)) {
        return;
    }
    CGFloat height = path ? CGRectGetHeight([table rectForRowAtIndexPath:path]) : 0;
    if (path && height <= 0) {
        return;
    }
    row.path = path;
    row.height = height;
    row.replaced = NO;
    [UIView performWithoutAnimation:^{
        [table beginUpdates];
        [table endUpdates];
    }];
}

/// 行の増減や再読み込みが済んでから、1回だけ位置を確かめる。
static void ScheduleAdRowCheck(UITableView *table, LCABPixivAdRow *row) {
    if (!row || row.checking) {
        return;
    }
    row.checking = YES;
    __weak UITableView *weakTable = table;
    dispatch_async(dispatch_get_main_queue(), ^{
        row.checking = NO;
        if (weakTable) {
            UpdateAdRow(weakTable, row);
        }
    });
}

static void HideWorkPageAd(const LCABPluginAPI *api) {
    Class page = NSClassFromString(@"Legacy.IllustDetailsTableViewController");
    Class adCell = NSClassFromString(@"Legacy.IllustDetailsAdvertisementTableViewCell");
    if (!page || !adCell) {
        api->log(@"pixiv: work page ad not found");
        return;
    }
    SEL cellSelector = @selector(tableView:cellForRowAtIndexPath:);
    __block IMP originalCell = NULL;
    IMP cellHook = imp_implementationWithBlock(^UITableViewCell *(UIViewController *host, UITableView *table, NSIndexPath *path) {
        UITableViewCell *cell = ((UITableViewCell *(*)(id, SEL, id, id))originalCell)(host, cellSelector, table, path);
        LCABPixivAdRow *row = objc_getAssociatedObject(host, &kAdRowKey);
        if ([cell isKindOfClass:adCell]) {
            if (!row) {
                row = [LCABPixivAdRow new];
                objc_setAssociatedObject(host, &kAdRowKey, row, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            row.cell = cell;
            cell.contentView.hidden = YES;
            cell.clipsToBounds = YES;
            row.replaced = NO;
        } else if ([row.path isEqual:path]) {
            row.replaced = YES;
        }
        ScheduleAdRowCheck(table, row);
        return cell;
    });
    SEL heightSelector = @selector(tableView:heightForRowAtIndexPath:);
    __block IMP originalHeight = NULL;
    IMP heightHook = imp_implementationWithBlock(^CGFloat(UIViewController *host, UITableView *table, NSIndexPath *path) {
        CGFloat height = ((CGFloat (*)(id, SEL, id, id))originalHeight)(host, heightSelector, table, path);
        LCABPixivAdRow *row = objc_getAssociatedObject(host, &kAdRowKey);
        // 上に行が増えると、広告はセルを作り直さずに位置だけ変わる。そのときも高さは計算し直される。
        ScheduleAdRowCheck(table, row);
        return [row.path isEqual:path] && row.height == height ? 0 : height;
    });
    // 高さ側を先に差し込む。セル側だけが有効になると、空白の行が残る。
    BOOL ok = api->hookMethod(page, heightSelector, heightHook, &originalHeight) && api->hookMethod(page, cellSelector, cellHook, &originalCell);
    api->log([NSString stringWithFormat:@"pixiv: work page ad -> %@", ok ? @"OK" : @"NG"]);
}

#pragma mark - 開始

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
        HideWorkPageAd(api);
    });
}
