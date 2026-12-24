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

@interface SceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic) UIWindow *window;
@end
@implementation SceneDelegate
- (void)after:(dispatch_block_t)block {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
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
        printf("%s failures=%ld\n", failures ? "RESULT FAILED" : "RESULT PASSED", (long)failures);
        fflush(stdout);
        exit(failures ? 1 : 0);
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
