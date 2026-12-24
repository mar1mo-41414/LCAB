#import "LCABPlugin.h"
#import <objc/runtime.h>

#pragma mark - 画面下の広告枠

// pixivは画面下に広告用の枠(50pt)を常設し、広告情報を取得できなくても空のまま残す。
// 本体は対応SDKのバナーが届いたときに枠を畳むため、広告が届かない場合と自社広告の場合は
// ここで枠そのものを畳む。会員状態には触れない。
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

#pragma mark - 一覧に挟まる広告の行

// 作品ページの自社広告(1行)と、関連作品などの一覧に18行ごとに入る広告を、行ごと畳む。
// 行の高さはセルを作る前にまとめて計算されるため、その時点ではどれが広告か分からない。高さから
// 推測すると同じ高さの本文を消しうるので、広告専用のセルが作られてから、その行だけを畳む。
@interface LCABPixivAdRows : NSObject
@property (nonatomic, readonly) NSHashTable<UITableViewCell *> *cells; // 作られた広告セル(弱参照)
// 畳む行と、アプリが本来返す高さ。行がずれたときに別の行を畳まないよう、高さも照合する。
@property (nonatomic, readonly) NSMutableDictionary<NSIndexPath *, NSNumber *> *heights;
@property (nonatomic) BOOL checking;
@property (nonatomic) BOOL replaced; // 畳んだ位置に広告以外の行が来た
@end
@implementation LCABPixivAdRows
- (instancetype)init {
    if ((self = [super init])) {
        _cells = [NSHashTable weakObjectsHashTable];
        _heights = [NSMutableDictionary dictionary];
    }
    return self;
}
@end
static char kAdRowsKey;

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

/// 広告セルの現在位置を確かめ、まだ畳んでいない行があれば高さを計算し直す。
/// 画面外のセルは位置が分からないので、記録を残す。捨てると余白が戻り、表示位置もずれる。
static void UpdateAdRows(UITableView *table, LCABPixivAdRows *rows, CGFloat (^appHeight)(NSIndexPath *)) {
    if (!TableMatchesDataSource(table)) {
        return;
    }
    BOOL changed = rows.replaced;
    for (UITableViewCell *cell in rows.cells.allObjects) {
        NSIndexPath *path = [table indexPathForCell:cell];
        if (!path || CGRectGetHeight([table rectForRowAtIndexPath:path]) <= 0) {
            continue;
        }
        // 表の座標から求めた高さには端数の誤差が出るため、照合用にはアプリの返す値を覚える。
        NSNumber *height = @(appHeight(path));
        if (![rows.heights[path] isEqual:height]) {
            rows.heights[path] = height;
            changed = YES;
        }
    }
    rows.replaced = NO;
    if (changed) {
        [UIView performWithoutAnimation:^{
            [table beginUpdates];
            [table endUpdates];
        }];
    }
}

/// 行の増減や再読み込みが済んでから、1回だけ位置を確かめる。
static void ScheduleAdRowsCheck(UITableView *table, LCABPixivAdRows *rows, CGFloat (^appHeight)(NSIndexPath *)) {
    if (!rows || rows.checking) {
        return;
    }
    rows.checking = YES;
    __weak UITableView *weakTable = table;
    dispatch_async(dispatch_get_main_queue(), ^{
        rows.checking = NO;
        if (weakTable) {
            UpdateAdRows(weakTable, rows, appHeight);
        }
    });
}

static void HideAdRows(const LCABPluginAPI *api) {
    // 作品ページ、ランキング、検索結果などの一覧に共通の親クラス。
    Class page = NSClassFromString(@"Legacy.TableViewModelTableViewController");
    NSMutableArray<Class> *adCells = [NSMutableArray array];
    for (NSString *name in @[@"Legacy.IllustDetailsAdvertisementTableViewCell", @"Ads.RectangleAdTableViewCell", @"Ads.NativeAdTableViewCell"]) {
        Class cls = NSClassFromString(name);
        if (cls) {
            [adCells addObject:cls];
        } else {
            api->log([NSString stringWithFormat:@"pixiv: %@ not found", name]);
        }
    }
    if (!page || adCells.count == 0) {
        api->log(@"pixiv: ad rows not found");
        return;
    }
    SEL heightSelector = @selector(tableView:heightForRowAtIndexPath:);
    __block IMP originalHeight = NULL;
    CGFloat (^appHeight)(UIViewController *, UITableView *, NSIndexPath *) = ^CGFloat(UIViewController *host, UITableView *table, NSIndexPath *path) {
        return ((CGFloat (*)(id, SEL, id, id))originalHeight)(host, heightSelector, table, path);
    };
    void (^scheduleCheck)(UIViewController *, UITableView *) = ^(UIViewController *host, UITableView *table) {
        __weak UIViewController *weakHost = host;
        __weak UITableView *weakTable = table;
        ScheduleAdRowsCheck(table, objc_getAssociatedObject(host, &kAdRowsKey), ^CGFloat(NSIndexPath *path) {
            UIViewController *strongHost = weakHost;
            UITableView *strongTable = weakTable;
            return strongHost && strongTable ? appHeight(strongHost, strongTable, path) : 0;
        });
    };
    IMP heightHook = imp_implementationWithBlock(^CGFloat(UIViewController *host, UITableView *table, NSIndexPath *path) {
        CGFloat height = appHeight(host, table, path);
        LCABPixivAdRows *rows = objc_getAssociatedObject(host, &kAdRowsKey);
        if (!rows) {
            return height;
        }
        // 上に行が増えると、広告はセルを作り直さずに位置だけ変わる。そのときも高さは計算し直される。
        if (!rows.checking) {
            scheduleCheck(host, table);
        }
        NSNumber *adHeight = rows.heights[path];
        return adHeight && adHeight.doubleValue == height ? 0 : height;
    });

    SEL cellSelector = @selector(tableView:cellForRowAtIndexPath:);
    __block IMP originalCell = NULL;
    IMP cellHook = imp_implementationWithBlock(^UITableViewCell *(UIViewController *host, UITableView *table, NSIndexPath *path) {
        UITableViewCell *cell = ((UITableViewCell *(*)(id, SEL, id, id))originalCell)(host, cellSelector, table, path);
        LCABPixivAdRows *rows = objc_getAssociatedObject(host, &kAdRowsKey);
        BOOL isAd = NO;
        for (Class cls in adCells) {
            isAd = isAd || [cell isKindOfClass:cls];
        }
        if (isAd) {
            if (!rows) {
                rows = [LCABPixivAdRows new];
                objc_setAssociatedObject(host, &kAdRowsKey, rows, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            [rows.cells addObject:cell];
            cell.contentView.hidden = YES;
            cell.clipsToBounds = YES;
        } else if (rows.heights[path]) {
            [rows.heights removeObjectForKey:path];
            rows.replaced = YES;
        }
        if (rows && !rows.checking) {
            scheduleCheck(host, table);
        }
        return cell;
    });
    // 高さ側を先に差し込む。セル側だけが有効になると、空白の行が残る。
    BOOL ok = api->hookMethod(page, heightSelector, heightHook, &originalHeight) && api->hookMethod(page, cellSelector, cellHook, &originalCell);
    api->log([NSString stringWithFormat:@"pixiv: ad rows (%lu cell types) -> %@", (unsigned long)adCells.count, ok ? @"OK" : @"NG"]);
}

#pragma mark - 作品一覧に1マスだけ入る広告

// 作品の一覧は「adStartingIndex件目の後から、itemsPerAd件ごと」に広告のマスを差し込み、マスの数と
// 並びをその値から計算する。隠すだけでは穴が残るため、開始位置を届かない値にして、広告のマスが
// 無い一覧をアプリ自身に組ませる。マスが作られないので、この広告の読み込みも行われない。
// 会員状態の判定には触れない。
//
// Swiftのクラスで初期化を直接フックできないため、初期化の最後に行う通知の登録を合図にする。
// 値は登録より先に設定され、一覧の計算はその後なので、途中で件数が変わって食い違うことはない。
static void RemoveGridAds(const LCABPluginAPI *api) {
    Class model = NSClassFromString(@"Legacy.AdCollectionTableViewSectionModel");
    Ivar start = model ? class_getInstanceVariable(model, "adStartingIndex") : NULL;
    ptrdiff_t offset = start ? ivar_getOffset(start) : 0;
    if (!start || offset <= 0 || (size_t)offset + sizeof(NSInteger) > class_getInstanceSize(model)) {
        api->log(@"pixiv: grid ads not found");
        return;
    }
    SEL trigger = NSSelectorFromString(@"updateAdVisibility");
    SEL selector = @selector(addObserver:selector:name:object:);
    __block IMP original = NULL;
    // 解放中のオブジェクトが渡されることもあるため、引数は保持しない。
    IMP hook = imp_implementationWithBlock(^(__unsafe_unretained id center, __unsafe_unretained id observer, SEL action, __unsafe_unretained id name, __unsafe_unretained id object) {
        if (action == trigger && observer && object_getClass(observer) == model) {
            NSInteger *value = (NSInteger *)((uint8_t *)(__bridge void *)observer + offset);
            // 想定外の値なら、アプリの更新で意味が変わった可能性があるので触らない。
            BOOL expected = *value > 0 && *value <= 1000;
            static dispatch_once_t once;
            NSInteger found = *value;
            dispatch_once(&once, ^{
                api->log([NSString stringWithFormat:@"pixiv: grid ads start=%ld -> %@", (long)found, expected ? @"removed" : @"unexpected, left alone"]);
            });
            if (expected) {
                *value = NSIntegerMax / 2;
            }
        }
        ((void (*)(id, SEL, id, SEL, id, id))original)(center, selector, observer, action, name, object);
    });
    BOOL ok = api->hookMethod(NSNotificationCenter.class, selector, hook, &original);
    api->log([NSString stringWithFormat:@"pixiv: grid ads -> %@", ok ? @"OK" : @"NG"]);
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
        HideAdRows(api);
        RemoveGridAds(api);
    });
}
