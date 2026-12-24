// iOS Simulator regression app: collapsing the space an app reserves for a banner.
// Mock SDK views only. Build/run steps are in Tests/README.md.
#import <UIKit/UIKit.h>
#import "ABThirdPartyAdHooks.h"

@interface MAAdView : UIView
@end
@implementation MAAdView
@end
@interface GADBannerView : UIView
@end
@implementation GADBannerView
@end

// AdGeneration adds this view to its own plain container once an ad arrives.
__attribute__((objc_runtime_name("_TtC8ADGSwift12ADGAdWebView")))
@interface MockADGAdWebView : UIView
@end
@implementation MockADGAdWebView
@end

// AdGeneration's native banner: this wrapper holds the creative and a tappable information icon.
@interface InADGNativeAdTemplateBannerView : UIView
@end
@implementation InADGNativeAdTemplateBannerView
@end

static NSInteger failures;
static void Check(BOOL ok, NSString *label) {
    printf("%s %s\n", ok ? "PASS" : "FAIL", label.UTF8String);
    fflush(stdout);
    failures += ok ? 0 : 1;
}
static void Pin(UIView *v, UIView *to) {
    v.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [v.topAnchor constraintEqualToAnchor:to.topAnchor], [v.bottomAnchor constraintEqualToAnchor:to.bottomAnchor],
        [v.leadingAnchor constraintEqualToAnchor:to.leadingAnchor], [v.trailingAnchor constraintEqualToAnchor:to.trailingAnchor]]];
}
static UIView *Box(UIColor *color) {
    UIView *v = [UIView new];
    v.backgroundColor = color;
    v.translatesAutoresizingMaskIntoConstraints = NO;
    return v;
}

static UIViewController *AdPage(Class bannerClass) {
    UIViewController *page = [UIViewController new];
    UIView *banner = [bannerClass new];
    banner.backgroundColor = UIColor.orangeColor;
    [page.view addSubview:banner];
    Pin(banner, page.view);
    return page;
}

// Safe-area reservation: content above a background sibling, ad navigation controller on top of it.
@interface InsetHost : UIViewController
@property UITabBarController *content;
@property UIView *background;
@property NSLayoutConstraint *backgroundHeight;
@property UINavigationController *ads;
@property UILabel *label;
@property CGFloat reserved;
@property BOOL rewritesInsets;
@property NSUInteger layouts;
@end
@implementation InsetHost
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.whiteColor;
    UITableViewController *list = [UITableViewController new];
    list.title = @"content";
    list.view.backgroundColor = [UIColor colorWithRed:0.8 green:0.9 blue:1 alpha:1];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:list];
    nav.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"Home" image:[UIImage systemImageNamed:@"house"] tag:0];
    UIViewController *other = [UIViewController new];
    other.tabBarItem = [[UITabBarItem alloc] initWithTitle:@"Search" image:[UIImage systemImageNamed:@"magnifyingglass"] tag:1];
    self.content = [UITabBarController new];
    self.content.viewControllers = @[nav, other];
    self.background = Box(UIColor.lightGrayColor);
    self.ads = [[UINavigationController alloc] initWithRootViewController:[UIViewController new]];
    self.ads.navigationBar.hidden = YES;
    [self addChildViewController:self.content];
    [self.view addSubview:self.content.view];
    [self.content didMoveToParentViewController:self];
    [self.view addSubview:self.background];
    [self addChildViewController:self.ads];
    [self.view addSubview:self.ads.view];
    [self.ads didMoveToParentViewController:self];
    self.label = [UILabel new];
    self.label.text = @"PR";
    self.label.backgroundColor = UIColor.redColor;
    self.label.translatesAutoresizingMaskIntoConstraints = NO;
    [self.ads.view addSubview:self.label];
    UIView *c = self.content.view, *b = self.background, *a = self.ads.view, *v = self.view;
    c.translatesAutoresizingMaskIntoConstraints = a.translatesAutoresizingMaskIntoConstraints = NO;
    self.backgroundHeight = [b.heightAnchor constraintEqualToConstant:50];
    [NSLayoutConstraint activateConstraints:@[
        [c.topAnchor constraintEqualToAnchor:v.topAnchor], [c.leadingAnchor constraintEqualToAnchor:v.leadingAnchor],
        [c.trailingAnchor constraintEqualToAnchor:v.trailingAnchor], [c.bottomAnchor constraintEqualToAnchor:b.topAnchor],
        [b.leadingAnchor constraintEqualToAnchor:v.leadingAnchor], [b.trailingAnchor constraintEqualToAnchor:v.trailingAnchor],
        [b.bottomAnchor constraintEqualToAnchor:v.bottomAnchor], self.backgroundHeight,
        [a.topAnchor constraintEqualToAnchor:b.topAnchor], [a.centerXAnchor constraintEqualToAnchor:v.centerXAnchor],
        [a.widthAnchor constraintEqualToConstant:320], [a.heightAnchor constraintEqualToConstant:50],
        [self.label.topAnchor constraintEqualToAnchor:a.topAnchor], [self.label.rightAnchor constraintEqualToAnchor:a.rightAnchor]]];
    [self showAdSpace];
}
- (void)showAdSpace {
    self.background.hidden = NO;
    self.additionalSafeAreaInsets = UIEdgeInsetsMake(0, 0, self.reserved, 0);
}
- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    self.layouts++;
    self.backgroundHeight.constant = self.background.hidden ? 0 : self.view.safeAreaInsets.bottom;
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (self.rewritesInsets) {
        self.additionalSafeAreaInsets = UIEdgeInsetsMake(0, 0, self.reserved, 0);
    }
}
- (void)rotateAd {
    [self.ads popToRootViewControllerAnimated:NO];
    [self.ads pushViewController:AdPage(MAAdView.class) animated:NO];
}
@end

// Same reservation, but the background is an arranged UIControl that contains the ad container.
@interface StackHost : UIViewController
@property UIView *content;
@property UIControl *background;
@property NSLayoutConstraint *backgroundHeight;
@property BOOL withoutBanner;
@property UINavigationController *ads;
@end
@implementation StackHost
- (void)viewDidLoad {
    [super viewDidLoad];
    self.content = Box(UIColor.cyanColor);
    self.background = [UIControl new];
    self.background.backgroundColor = UIColor.lightGrayColor;
    UIView *slot = Box(UIColor.clearColor);
    [self.background addSubview:slot];
    UINavigationController *ads = [[UINavigationController alloc] initWithRootViewController:self.withoutBanner ? [UIViewController new] : AdPage(MAAdView.class)];
    ads.navigationBar.hidden = YES;
    self.ads = ads;
    [self addChildViewController:ads];
    [slot addSubview:ads.view];
    Pin(ads.view, slot);
    [ads didMoveToParentViewController:self];
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[self.content, self.background]];
    stack.axis = UILayoutConstraintAxisVertical;
    [self.view addSubview:stack];
    Pin(stack, self.view);
    self.backgroundHeight = [self.background.heightAnchor constraintEqualToConstant:50];
    [NSLayoutConstraint activateConstraints:@[
        self.backgroundHeight, [slot.widthAnchor constraintEqualToConstant:320], [slot.heightAnchor constraintEqualToConstant:50],
        [slot.topAnchor constraintEqualToAnchor:self.background.topAnchor], [slot.centerXAnchor constraintEqualToAnchor:self.background.centerXAnchor]]];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.additionalSafeAreaInsets = UIEdgeInsetsMake(0, 0, 50, 0); // reserved again on every appearance
}
- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    self.backgroundHeight.constant = 50 + self.view.window.safeAreaInsets.bottom;
}
@end

@interface SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic) UIWindow *window;
@end
@implementation SceneDelegate
- (void)wait:(double)seconds then:(dispatch_block_t)block {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
}
- (InsetHost *)showInsetHost:(CGFloat)reserved {
    InsetHost *host = [InsetHost new];
    host.reserved = reserved;
    self.window.rootViewController = host;
    [host loadViewIfNeeded];
    [host rotateAd];
    [self.window layoutIfNeeded];
    return host;
}

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)options {
    BOOL hooks = ![NSProcessInfo.processInfo.arguments containsObject:@"--no-hooks"];
    if (hooks) {
        ABInstallThirdPartyAdHooks();
    }
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    [self showInsetHost:50];
    [self.window makeKeyAndVisible];
    if ([NSProcessInfo.processInfo.arguments containsObject:@"--hold"]) {
        return;
    }
    [self wait:0.5 then:^{ [self testInsetReservation]; }];
}

- (void)testInsetReservation {
    InsetHost *host = [self showInsetHost:50];
    [self wait:1.3 then:^{
        CGFloat gap = CGRectGetHeight(host.view.bounds) - CGRectGetMaxY(host.content.view.frame);
        printf("INFO reservation gap=%.1f inset=%.1f safeBottom=%.1f\n", gap, host.additionalSafeAreaInsets.bottom, host.view.safeAreaInsets.bottom);
        Check(gap == 0, @"inset: content reaches the bottom edge");
        Check(host.additionalSafeAreaInsets.bottom == 0, @"inset: reserved 50pt released");
        Check(host.ads.view.hidden && host.background.hidden, @"inset: ad container and background hidden");
        Check(!host.content.view.hidden && !host.content.tabBar.hidden && !host.view.hidden, @"inset: content and tab bar untouched");
        Check(host.content.view.safeAreaInsets.bottom == self.window.safeAreaInsets.bottom, @"inset: content keeps the system safe area only");
        [host showAdSpace]; // the app re-reserves the slot, then a refreshed ad arrives
        [self wait:0.2 then:^{
            [host rotateAd];
            [self wait:1.3 then:^{
                Check(host.additionalSafeAreaInsets.bottom == 0 && host.background.hidden && CGRectGetMaxY(host.content.view.frame) == CGRectGetHeight(host.view.bounds), @"inset: collapses again after re-reservation");
                [self testGuards];
            }];
        }];
    }];
}

- (void)testGuards {
    InsetHost *host = [self showInsetHost:44]; // not the banner height
    [self wait:1.3 then:^{
        Check(host.additionalSafeAreaInsets.bottom == 44, @"guard: non-matching inset is kept");
        InsetHost *fighter = [self showInsetHost:50];
        fighter.rewritesInsets = YES;
        [self wait:1.5 then:^{
            printf("INFO layouts while app rewrites=%lu\n", (unsigned long)fighter.layouts);
            Check(fighter.layouts < 60, @"guard: no layout loop when the app writes the inset back");
            StackHost *stacked = [StackHost new];
            self.window.rootViewController = stacked;
            [self wait:1.3 then:^{
                Check(stacked.background.hidden && !stacked.content.hidden && CGRectGetMaxY(stacked.content.frame) == CGRectGetHeight(stacked.view.bounds), @"stack: arranged ad background collapses");
                Check(stacked.additionalSafeAreaInsets.bottom == 0, @"stack: reserved 50pt released");
                [self testReappearance:stacked];
            }];
        }];
    }];
}

// Closing a full-screen modal reserves the slot again, and no supported banner may follow.
- (void)testReappearance:(StackHost *)host {
    UIViewController *modal = [UIViewController new];
    modal.modalPresentationStyle = UIModalPresentationFullScreen;
    [host presentViewController:modal animated:NO completion:^{
        [host dismissViewControllerAnimated:NO completion:^{
            [self wait:0.3 then:^{
                printf("INFO inset after reappearing=%.1f\n", host.additionalSafeAreaInsets.bottom);
                Check(host.additionalSafeAreaInsets.bottom == 0, @"reappear: released space is not reserved again");
                host.additionalSafeAreaInsets = UIEdgeInsetsMake(0, 0, 20, 0);
                Check(host.additionalSafeAreaInsets.bottom == 20, @"reappear: other inset values still work");
                StackHost *other = [StackHost new];
                other.withoutBanner = YES;
                self.window.rootViewController = other;
                [self wait:0.3 then:^{
                    Check(other.additionalSafeAreaInsets.bottom == 50 && !other.background.hidden, @"reappear: other instances of the class are unaffected");
                    [self testLateAdGenerationAd:other];
                }];
            }];
        }];
    }];
}

// The page is empty until the ad response arrives, then the SDK adds container > web view.
- (void)testLateAdGenerationAd:(StackHost *)host {
    UIView *page = host.ads.topViewController.view;
    UIView *sdkContainer = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 50)];
    [page addSubview:sdkContainer];
    MockADGAdWebView *ad = [[MockADGAdWebView alloc] initWithFrame:sdkContainer.bounds];
    [ad addSubview:[[UIScrollView alloc] initWithFrame:ad.bounds]];
    [sdkContainer addSubview:ad];
    [self wait:1.3 then:^{
        Check(ad.hidden && ad.superview == sdkContainer, @"AdGeneration: ad hidden, kept in its hierarchy");
        Check(host.background.hidden && host.additionalSafeAreaInsets.bottom == 0 && CGRectGetMaxY(host.content.frame) == CGRectGetHeight(host.view.bounds), @"AdGeneration: slot collapses");
        [self testHierarchies];
    }];
}

- (void)testHierarchies {
    // Built off-window: MAAdView is detached as soon as it reaches a window, so pin it first.
    UIViewController *plain = [UIViewController new];
    UIView *page = plain.view;
    page.backgroundColor = UIColor.whiteColor;
    // Fixed-height wrapper under the content (constraint reservation), one per banner policy.
    UIView *content = Box(UIColor.cyanColor), *outer = Box(UIColor.clearColor), *wrapper = Box(UIColor.grayColor);
    [page addSubview:content];
    [page addSubview:outer];
    [outer addSubview:wrapper];
    Pin(wrapper, outer);
    [NSLayoutConstraint activateConstraints:@[
        [content.topAnchor constraintEqualToAnchor:page.topAnchor], [content.leadingAnchor constraintEqualToAnchor:page.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:page.trailingAnchor], [content.bottomAnchor constraintEqualToAnchor:outer.topAnchor],
        [outer.leadingAnchor constraintEqualToAnchor:page.leadingAnchor], [outer.trailingAnchor constraintEqualToAnchor:page.trailingAnchor],
        [outer.bottomAnchor constraintEqualToAnchor:page.safeAreaLayoutGuide.bottomAnchor], [outer.heightAnchor constraintEqualToConstant:60]]];
    MAAdView *banner = [MAAdView new];
    [wrapper addSubview:banner];
    Pin(banner, wrapper);

    // Toolbar with real controls next to the banner wrapper, inside single-child full-size containers.
    UIView *shell = Box(UIColor.clearColor), *shell2 = Box(UIColor.clearColor), *toolbar = Box(UIColor.yellowColor), *slot = Box(UIColor.grayColor);
    [page addSubview:shell];
    Pin(shell, page);
    [shell addSubview:shell2];
    Pin(shell2, shell);
    [shell2 addSubview:toolbar];
    [toolbar addSubview:slot];
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.frame = CGRectMake(0, 0, 60, 50);
    [toolbar addSubview:button];
    [NSLayoutConstraint activateConstraints:@[
        [toolbar.leadingAnchor constraintEqualToAnchor:shell2.leadingAnchor], [toolbar.trailingAnchor constraintEqualToAnchor:shell2.trailingAnchor],
        [toolbar.centerYAnchor constraintEqualToAnchor:shell2.centerYAnchor], [toolbar.heightAnchor constraintEqualToConstant:60],
        [slot.leadingAnchor constraintEqualToAnchor:toolbar.leadingAnchor constant:80], [slot.trailingAnchor constraintEqualToAnchor:toolbar.trailingAnchor],
        [slot.topAnchor constraintEqualToAnchor:toolbar.topAnchor], [slot.bottomAnchor constraintEqualToAnchor:toolbar.bottomAnchor]]];
    MAAdView *banner2 = [MAAdView new];
    [slot addSubview:banner2];
    Pin(banner2, slot);

    // Banners placed directly in bars that also hold controls (detached and in-place policies).
    NSMutableArray<UIView *> *bars = [NSMutableArray array];
    for (Class cls in @[MAAdView.class, GADBannerView.class]) {
        UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(0, 560 + 60 * bars.count, 320, 50)];
        UIButton *action = [UIButton buttonWithType:UIButtonTypeSystem];
        action.frame = CGRectMake(0, 0, 60, 50);
        [bar addSubview:action];
        [bar addSubview:[[cls alloc] initWithFrame:CGRectMake(60, 0, 260, 50)]];
        [page addSubview:bar];
        [bars addObject:bar];
    }

    // Medium rectangle, a reusable cell, a banner straight on a full-size view, and a banner that owns its height.
    UIView *mrec = [[UIView alloc] initWithFrame:CGRectMake(20, 120, 300, 250)];
    [page addSubview:mrec];
    [mrec addSubview:[[MAAdView alloc] initWithFrame:mrec.bounds]];
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.frame = CGRectMake(0, 400, 320, 50);
    [page addSubview:cell];
    [cell.contentView addSubview:[[MAAdView alloc] initWithFrame:cell.bounds]];
    [page addSubview:[[MAAdView alloc] initWithFrame:CGRectMake(0, 0, 320, 50)]];
    UIView *nativeSlot = [[UIView alloc] initWithFrame:CGRectMake(0, 440, 320, 50)];
    InADGNativeAdTemplateBannerView *native = [[InADGNativeAdTemplateBannerView alloc] initWithFrame:nativeSlot.bounds];
    [native addSubview:[[UIView alloc] initWithFrame:native.bounds]];
    UIView *icon = [[UIView alloc] initWithFrame:CGRectMake(272, 0, 48, 15)];
    [icon addGestureRecognizer:[UITapGestureRecognizer new]];
    [native addSubview:icon];
    [nativeSlot addSubview:native];
    [page addSubview:nativeSlot];
    UIView *adMobSlot = [[UIView alloc] initWithFrame:CGRectMake(0, 500, 320, 50)];
    [page addSubview:adMobSlot];
    GADBannerView *adMob = [[GADBannerView alloc] initWithFrame:adMobSlot.bounds];
    [adMobSlot addSubview:adMob];
    self.window.rootViewController = plain;

    [self wait:1.3 then:^{
        CGFloat bottom = CGRectGetHeight(page.bounds) - page.safeAreaInsets.bottom;
        Check(outer.hidden && fabs(CGRectGetMaxY(content.frame) - bottom) < 1, @"constraint: wrapper collapses and content extends");
        Check(slot.hidden && !toolbar.hidden && !button.hidden && CGRectGetHeight(toolbar.frame) == 60, @"guard: toolbar with controls is kept");
        Check(!bars[0].hidden && !bars[0].subviews[0].hidden, @"guard: bar with controls is kept (detached banner)");
        Check(!bars[1].hidden && !bars[1].subviews[0].hidden, @"guard: bar with controls is kept (banner in place)");
        Check(!shell.hidden && !shell2.hidden && !page.hidden, @"guard: full-size single-child ancestors are kept");
        Check(!mrec.hidden, @"guard: medium rectangle is out of scope");
        Check(!cell.hidden && !cell.contentView.hidden, @"guard: reusable cells are kept");
        Check(native.hidden && icon.hidden && nativeSlot.hidden, @"AdGeneration: native banner, its icon and slot hidden");
        Check(adMobSlot.hidden && adMob.superview == adMobSlot, @"AdMob: slot hidden, banner stays in its hierarchy");
        printf("%s failures=%ld\n", failures ? "RESULT FAILED" : "RESULT PASSED", (long)failures);
        fflush(stdout);
        exit(failures ? 1 : 0);
    }];
}
@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation AppDelegate
@end
int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, @"AppDelegate");
    }
}
