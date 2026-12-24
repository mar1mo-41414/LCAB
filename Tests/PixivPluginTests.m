// iOS Simulator regression app for Plugins/pixiv. It contains only look-alike screens; the core and
// the plugin are loaded as separate dylibs, in the order given by LCAB_TEST_LOAD.
#import <UIKit/UIKit.h>
#import <dlfcn.h>

static NSInteger failures;
static BOOL expectCollapsed;
static void Check(BOOL ok, NSString *label) {
    printf("%s %s\n", ok ? "PASS" : "FAIL", label.UTF8String);
    fflush(stdout);
    failures += ok ? 0 : 1;
}
static UIView *Box(UIView *v, UIColor *color, UIView *parent) {
    v.backgroundColor = color;
    v.translatesAutoresizingMaskIntoConstraints = NO;
    [parent addSubview:v];
    return v;
}
static UINavigationController *PendingAds(UIViewController *host) {
    UIViewController *page = [UIViewController new]; // the page shown while no ad information is available
    page.view.backgroundColor = [UIColor colorWithWhite:245 / 255.0 alpha:1];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:page];
    nav.navigationBar.hidden = YES;
    [host addChildViewController:nav];
    nav.view.translatesAutoresizingMaskIntoConstraints = NO;
    return nav;
}

@protocol AdHost <NSObject>
@property (readonly) UIView *content;
@property (readonly) UIView *background;
- (void)updateAdVisibility;
@end

__attribute__((objc_runtime_name("_TtC6Legacy26AdContainingViewController")))
@interface LegacyHost : UIViewController <AdHost> {
    UIView *adBackgroundView;
    UINavigationController *adNavigationController;
    NSLayoutConstraint *height;
}
@property UIView *content;
@end
@implementation LegacyHost
- (UIView *)background {
    return adBackgroundView;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    Box(stack, nil, self.view);
    self.content = Box([UIView new], UIColor.cyanColor, stack);
    adBackgroundView = Box([UIControl new], UIColor.lightGrayColor, stack);
    [stack addArrangedSubview:self.content];
    [stack addArrangedSubview:adBackgroundView];
    adNavigationController = PendingAds(self);
    UIView *ads = adNavigationController.view, *v = self.view;
    [adBackgroundView addSubview:ads];
    height = [adBackgroundView.heightAnchor constraintEqualToConstant:50];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:v.topAnchor], [stack.bottomAnchor constraintEqualToAnchor:v.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:v.leadingAnchor], [stack.trailingAnchor constraintEqualToAnchor:v.trailingAnchor],
        height, [ads.topAnchor constraintEqualToAnchor:adBackgroundView.topAnchor], [ads.centerXAnchor constraintEqualToAnchor:adBackgroundView.centerXAnchor],
        [ads.widthAnchor constraintEqualToConstant:320], [ads.heightAnchor constraintEqualToConstant:50]]];
    adBackgroundView.hidden = NO;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.additionalSafeAreaInsets = UIEdgeInsetsMake(0, 0, 50, 0);
}
- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    height.constant = 50 + self.view.window.safeAreaInsets.bottom;
}
- (void)updateAdVisibility {
    adBackgroundView.hidden = NO;
}
@end

__attribute__((objc_runtime_name("_TtC3Ads26AdContainingViewController")))
@interface AdsHost : UIViewController <AdHost> {
    UIView *adBackgroundView;
    UINavigationController *adNavigationController;
    NSLayoutConstraint *height;
}
@property UIView *content;
@end
@implementation AdsHost
- (UIView *)background {
    return adBackgroundView;
}
static void ShowAdSpace(AdsHost *host) { // called directly from viewDidLoad, not through objc_msgSend
    host->adBackgroundView.hidden = NO;
    host.additionalSafeAreaInsets = UIEdgeInsetsMake(0, 0, 50, 0);
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.content = Box([UIView new], UIColor.cyanColor, self.view);
    adBackgroundView = Box([UIView new], UIColor.lightGrayColor, self.view);
    adNavigationController = PendingAds(self);
    UIView *ads = adNavigationController.view, *v = self.view, *b = adBackgroundView;
    [v addSubview:ads];
    height = [b.heightAnchor constraintEqualToConstant:50];
    [NSLayoutConstraint activateConstraints:@[
        [self.content.topAnchor constraintEqualToAnchor:v.topAnchor], [self.content.bottomAnchor constraintEqualToAnchor:b.topAnchor],
        [self.content.leadingAnchor constraintEqualToAnchor:v.leadingAnchor], [self.content.trailingAnchor constraintEqualToAnchor:v.trailingAnchor],
        [b.bottomAnchor constraintEqualToAnchor:v.bottomAnchor], [b.leadingAnchor constraintEqualToAnchor:v.leadingAnchor],
        [b.trailingAnchor constraintEqualToAnchor:v.trailingAnchor], height,
        [ads.topAnchor constraintEqualToAnchor:b.topAnchor], [ads.centerXAnchor constraintEqualToAnchor:v.centerXAnchor],
        [ads.widthAnchor constraintEqualToConstant:320], [ads.heightAnchor constraintEqualToConstant:50]]];
    ShowAdSpace(self);
}
- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    height.constant = adBackgroundView.hidden ? 0 : self.view.safeAreaInsets.bottom;
}
- (void)updateAdVisibility {
    ShowAdSpace(self);
}
@end

// Work page: static rows with fixed heights, computed up front (no estimates), as in the app.
__attribute__((objc_runtime_name("_TtC6Legacy39IllustDetailsAdvertisementTableViewCell")))
@interface WorkAdCell : UITableViewCell
@end
@implementation WorkAdCell
@end
__attribute__((objc_runtime_name("_TtC3Ads24RectangleAdTableViewCell")))
@interface ListAdCell : UITableViewCell
@end
@implementation ListAdCell
@end
__attribute__((objc_runtime_name("_TtC6Legacy33TableViewModelTableViewController")))
@interface ModelPage : UITableViewController
@property NSMutableArray<NSArray *> *sections; // @[kind, height]
@property NSInteger listRows; // the "list" section: every 18th row is an ad, as in the app
@property CGFloat listAdHeight;
@end
static BOOL IsListAd(NSInteger row) {
    return (row + 1) % 18 == 0;
}
@implementation ModelPage
- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.estimatedRowHeight = self.tableView.estimatedSectionHeaderHeight = self.tableView.estimatedSectionFooterHeight = 0;
    self.tableView.sectionHeaderTopPadding = 0;
    self.tableView.separatorStyle = UITableViewCellSeparatorStyleNone;
    [self.tableView registerClass:UITableViewCell.class forCellReuseIdentifier:@"text"];
    [self.tableView registerClass:WorkAdCell.class forCellReuseIdentifier:@"ad"];
    [self.tableView registerClass:ListAdCell.class forCellReuseIdentifier:@"listAd"];
    self.listRows = 36;
    self.listAdHeight = 430.0 * 250 / 300 + 38; // 396.33..., as on the device
    // The caption has the same height as the ad on purpose.
    self.sections = [@[@[@"image", @600], @[@"caption", @345], @[@"comments", @64], @[@"ad", @345], @[@"related", @50]] mutableCopy];
    [self.sections addObject:@[@"list", @201.5]];
}
- (BOOL)isList:(NSInteger)section {
    return [self.sections[(NSUInteger)section][0] isEqualToString:@"list"];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)table {
    return (NSInteger)self.sections.count;
}
- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    return [self isList:section] ? self.listRows : 1;
}
- (CGFloat)tableView:(UITableView *)table heightForRowAtIndexPath:(NSIndexPath *)path {
    if ([self isList:path.section] && IsListAd(path.row)) {
        return self.listAdHeight;
    }
    return [self.sections[(NSUInteger)path.section][1] doubleValue];
}
- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    NSString *kind = self.sections[(NSUInteger)path.section][0];
    if ([self isList:path.section] && IsListAd(path.row)) {
        return [table dequeueReusableCellWithIdentifier:@"listAd" forIndexPath:path];
    }
    UITableViewCell *cell = [table dequeueReusableCellWithIdentifier:[kind isEqualToString:@"ad"] ? @"ad" : @"text" forIndexPath:path];
    cell.textLabel.text = kind;
    return cell;
}
@end
__attribute__((objc_runtime_name("_TtC6Legacy32IllustDetailsTableViewController")))
@interface WorkPage : ModelPage
@end
@implementation WorkPage
@end

// Inserts a one-cell ad into a grid of works. As in the app, the initializer stores the values and
// then registers for the premium notification. The formulas are the ones found in the app.
__attribute__((objc_runtime_name("_TtC6Legacy33AdCollectionTableViewSectionModel")))
@interface GridModel : NSObject {
    @public
    NSInteger works;
    NSInteger itemsPerAd;
    NSInteger adStartingIndex;
    NSInteger notified;
}
@end
@implementation GridModel
- (instancetype)initWithWorks:(NSInteger)count start:(NSInteger)start {
    if ((self = [super init])) {
        works = count;
        itemsPerAd = 20;
        adStartingIndex = start;
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(updateAdVisibility) name:@"PremiumStateChanged" object:nil];
    }
    return self;
}
- (void)updateAdVisibility {
    notified++;
}
- (NSInteger)numberOfItems {
    return works + MAX((works - adStartingIndex) / itemsPerAd, 0) + MIN(works / adStartingIndex, 1);
}
- (NSInteger)workAtItem:(NSInteger)item { // -1 is an ad
    NSInteger past = item - adStartingIndex;
    if (past < 0) {
        return item;
    }
    return past % (itemsPerAd + 1) == 0 ? -1 : item - past / (itemsPerAd + 1) - 1;
}
@end
// Another observer of the same notification, with the same field name.
@interface OtherObserver : GridModel
@end
@implementation OtherObserver
@end

@interface SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic) UIWindow *window;
@end
@implementation SceneDelegate
- (void)after:(dispatch_block_t)block {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
}
- (void)soon:(dispatch_block_t)block {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
}
- (void)check:(UIViewController<AdHost> *)host label:(NSString *)label {
    CGFloat gap = CGRectGetHeight(host.view.bounds) - CGRectGetMaxY(host.content.frame);
    BOOL collapsed = gap == 0 && host.background.hidden && host.additionalSafeAreaInsets.bottom == 0;
    BOOL untouched = gap >= 50 && !host.background.hidden && host.additionalSafeAreaInsets.bottom == 50;
    Check((expectCollapsed ? collapsed : untouched) && !host.content.hidden,
          [NSString stringWithFormat:@"%@ %@ (gap=%.0f)", NSStringFromClass(host.class), label, gap]);
}
- (void)run:(NSArray<Class> *)classes {
    if (classes.count == 0) {
        [self testGrid];
        [self testWorkPage];
        return;
    }
    UIViewController<AdHost> *host = [classes.firstObject new];
    self.window.rootViewController = host;
    [self after:^{
        [self check:host label:@"no ad ever arrives"];
        UIViewController *modal = [UIViewController new];
        modal.modalPresentationStyle = UIModalPresentationFullScreen;
        [host presentViewController:modal animated:NO completion:^{
            [host dismissViewControllerAnimated:NO completion:^{
                [self after:^{
                    [self check:host label:@"after a full-screen modal"];
                    [host updateAdVisibility];
                    [self after:^{
                        [self check:host label:@"after the app shows the slot again"];
                        [self run:[classes subarrayWithRange:NSMakeRange(1, classes.count - 1)]];
                    }];
                }];
            }];
        }];
    }];
}
- (void)testGrid {
    NSInteger ads = 0;
    BOOL inOrder = YES;
    for (NSNumber *works in @[@0, @1, @19, @20, @21, @40, @61, @300]) {
        GridModel *model = [[GridModel alloc] initWithWorks:works.integerValue start:20];
        NSInteger next = 0;
        for (NSInteger i = 0; i < model.numberOfItems; i++) {
            NSInteger work = [model workAtItem:i];
            ads += work < 0;
            inOrder = inOrder && (work < 0 || work == next++);
        }
        inOrder = inOrder && next == works.integerValue;
    }
    Check(expectCollapsed ? ads == 0 : ads == 22, [NSString stringWithFormat:@"grid: one-cell ads (count=%ld)", (long)ads]);
    Check(inOrder, @"grid: every work is shown once, in order");
    GridModel *model = [[GridModel alloc] initWithWorks:40 start:20], *odd = [[GridModel alloc] initWithWorks:40 start:-7];
    OtherObserver *other = [[OtherObserver alloc] initWithWorks:40 start:20];
    [NSNotificationCenter.defaultCenter postNotificationName:@"PremiumStateChanged" object:nil];
    Check(model->notified == 1 && other->notified == 1, @"grid: notifications still arrive");
    Check(other->adStartingIndex == 20 && model->itemsPerAd == 20 && model->works == 40, @"grid: other classes and fields are unchanged");
    Check(odd->adStartingIndex == -7, @"grid: an unexpected value is left alone");
}
- (CGRect)row:(NSString *)kind in:(ModelPage *)page {
    NSUInteger i = [page.sections indexOfObjectPassingTest:^BOOL(NSArray *s, NSUInteger n, BOOL *stop) { return [s[0] isEqualToString:kind]; }];
    return [page.tableView rectForRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:(NSInteger)i]];
}
- (void)scroll:(ModelPage *)page to:(NSString *)kind then:(dispatch_block_t)block {
    [page.tableView setContentOffset:CGPointMake(0, MAX(0, CGRectGetMinY([self row:kind in:page]) - 200)) animated:NO];
    [self after:block];
}
- (void)checkPage:(ModelPage *)page label:(NSString *)label {
    [page.tableView layoutIfNeeded];
    CGFloat ad = CGRectGetHeight([self row:@"ad" in:page]);
    BOOL joined = CGRectGetMinY([self row:@"related" in:page]) == CGRectGetMaxY([self row:@"comments" in:page]);
    Check(expectCollapsed ? ad == 0 && joined : ad == 345 && !joined, [NSString stringWithFormat:@"work page %@: ad row (height=%.0f)", label, ad]);
    Check(CGRectGetHeight([self row:@"caption" in:page]) == 345 && CGRectGetHeight([self row:@"comments" in:page]) == 64, [NSString stringWithFormat:@"work page %@: other rows keep their height", label]);
    BOOL adVisible = NO, textHidden = NO;
    for (UITableViewCell *cell in page.tableView.visibleCells) {
        BOOL shown = !cell.hidden && !cell.contentView.hidden && CGRectGetHeight(cell.frame) > 0;
        adVisible = adVisible || ([cell isKindOfClass:WorkAdCell.class] && shown);
        textHidden = textHidden || (![cell isKindOfClass:WorkAdCell.class] && !shown);
    }
    Check(adVisible == !expectCollapsed && !textHidden, [NSString stringWithFormat:@"work page %@: only the ad is hidden", label]);
}
- (void)testWorkPage {
    ModelPage *page = [WorkPage new];
    self.window.rootViewController = page;
    [self after:^{
        [self scroll:page to:@"comments" then:^{
            [self checkPage:page label:@"first appearance"];
            [page.sections insertObject:@[@"series", @80] atIndex:1]; // everything below moves by one section
            [page.tableView insertSections:[NSIndexSet indexSetWithIndex:1] withRowAnimation:UITableViewRowAnimationNone];
            [self after:^{
                [self scroll:page to:@"comments" then:^{
                    [self checkPage:page label:@"after rows move"];
                    [page.tableView reloadData];
                    [self scroll:page to:@"caption" then:^{
                        [self scroll:page to:@"comments" then:^{
                            [self checkPage:page label:@"after reload"];
                            [self testReplacedAd:page];
                        }];
                    }];
                }];
            }];
        }];
    }];
}
// The ad goes away and a row of the same height takes its place.
- (void)testReplacedAd:(ModelPage *)page {
    NSUInteger i = [page.sections indexOfObjectPassingTest:^BOOL(NSArray *s, NSUInteger n, BOOL *stop) { return [s[0] isEqualToString:@"ad"]; }];
    page.sections[i] = @[@"notice", @345];
    [page.tableView reloadData];
    [self after:^{
        CGFloat height = CGRectGetHeight([self row:@"notice" in:page]);
        Check(height == 345, [NSString stringWithFormat:@"work page: a row that replaces the ad is shown (height=%.0f)", height]);
        [self testList:@[WorkPage.class, ModelPage.class]];
    }];
}
// Ads repeat down the list, including in rows that are loaded later. Other screens share this list.
- (CGRect)listRow:(NSInteger)row in:(ModelPage *)page {
    return [page.tableView rectForRowAtIndexPath:[NSIndexPath indexPathForRow:row inSection:(NSInteger)page.sections.count - 1]];
}
- (void)visitListAds:(NSArray<NSNumber *> *)rows in:(ModelPage *)page then:(dispatch_block_t)block {
    if (rows.count == 0) {
        block();
        return;
    }
    // Stop short of the ad first, so that it comes in from the bottom as when scrolling.
    CGFloat top = CGRectGetMinY([self listRow:rows.firstObject.integerValue in:page]);
    [page.tableView setContentOffset:CGPointMake(0, top - CGRectGetHeight(page.tableView.bounds) + 60) animated:NO];
    [self soon:^{
        [page.tableView setContentOffset:CGPointMake(0, top - 300) animated:NO];
        [self soon:^{ [self visitListAds:[rows subarrayWithRange:NSMakeRange(1, rows.count - 1)] in:page then:block]; }];
    }];
}
- (void)checkList:(ModelPage *)page label:(NSString *)label {
    [page.tableView layoutIfNeeded];
    NSMutableArray *ads = [NSMutableArray array];
    BOOL adsOK = YES, othersOK = YES;
    for (NSInteger row = 0; row < page.listRows; row++) {
        CGFloat height = CGRectGetHeight([self listRow:row in:page]);
        if (IsListAd(row)) {
            adsOK = adsOK && fabs(height - (expectCollapsed ? 0 : page.listAdHeight)) < 0.1;
            [ads addObject:[NSString stringWithFormat:@"%.1f", height]];
        } else {
            othersOK = othersOK && fabs(height - 201.5) < 0.1;
        }
    }
    for (UITableViewCell *cell in page.tableView.visibleCells) {
        BOOL hidden = cell.hidden || cell.contentView.hidden;
        adsOK = adsOK && (![cell isKindOfClass:ListAdCell.class] || hidden == expectCollapsed);
        othersOK = othersOK && ([cell isKindOfClass:ListAdCell.class] || !hidden);
    }
    Check(adsOK, [NSString stringWithFormat:@"%@: ad rows (heights=%@)", label, [ads componentsJoinedByString:@","]]);
    Check(othersOK, [NSString stringWithFormat:@"%@: other rows are unchanged", label]);
}
- (void)testList:(NSArray<Class> *)classes {
    if (classes.count == 0) {
        printf("%s failures=%ld\n", failures ? "RESULT FAILED" : "RESULT PASSED", (long)failures);
        fflush(stdout);
        exit(failures ? 1 : 0);
    }
    ModelPage *page = [classes.firstObject new];
    NSString *name = classes.firstObject == WorkPage.class ? @"work page list" : @"other list";
    self.window.rootViewController = page;
    [self after:^{
        [self visitListAds:@[@17, @35] in:page then:^{
            [self checkList:page label:name];
            NSMutableArray *added = [NSMutableArray array];
            for (NSInteger row = page.listRows; row < 54; row++) {
                [added addObject:[NSIndexPath indexPathForRow:row inSection:(NSInteger)page.sections.count - 1]];
            }
            page.listRows = 54;
            [page.tableView insertRowsAtIndexPaths:added withRowAnimation:UITableViewRowAnimationNone];
            [self visitListAds:@[@53] in:page then:^{
                [self checkList:page label:[name stringByAppendingString:@" after loading more"]];
                page.listAdHeight += 100.0 / 3; // the ad height follows the width, e.g. on rotation
                [page.tableView reloadData];
                [self visitListAds:@[@17, @35, @53] in:page then:^{
                    [self checkList:page label:[name stringByAppendingString:@" after the ad height changes"]];
                    [self testList:[classes subarrayWithRange:NSMakeRange(1, classes.count - 1)]];
                }];
            }];
        }];
    }];
}
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [UIViewController new];
    [self.window makeKeyAndVisible];
    [self after:^{ [self run:@[LegacyHost.class, AdsHost.class]]; }];
}
@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation AppDelegate
@end
int main(int argc, char *argv[]) {
    @autoreleasepool {
        NSDictionary *env = NSProcessInfo.processInfo.environment;
        expectCollapsed = [env[@"LCAB_TEST_EXPECT"] isEqualToString:@"collapsed"];
        for (NSString *name in [env[@"LCAB_TEST_LOAD"] componentsSeparatedByString:@":"]) {
            NSString *path = [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:name];
            Check(dlopen(path.UTF8String, RTLD_LAZY | RTLD_GLOBAL) != NULL, [NSString stringWithFormat:@"load %@", name]); // same flags as LiveContainer
        }
        return UIApplicationMain(argc, argv, nil, @"AppDelegate");
    }
}
