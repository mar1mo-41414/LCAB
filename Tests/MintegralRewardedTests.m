// iOS Simulator regression harness; see Tests/README.md.
// Covers Mintegral rewarded (direct + MAX adapter converted forcing) and
// Unity Ads legacy show (MAX bridge passthrough + finish-state forcing,
// direct use blocked with callbacks).
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "ABThirdPartyAdHooks.h"

static NSUInteger originalUnityCalls;
static NSUInteger originalMTGCalls;
static NSUInteger originalMTGBidCalls;

// Suffix-matched by the UnityAds class-method hooks.
@interface MockUnityAds : NSObject
+ (void)show:(id)vc placementId:(id)placementId options:(id)options showDelegate:(id)delegate;
+ (void)show:(id)vc placementId:(id)placementId showDelegate:(id)delegate;
@end
@implementation MockUnityAds
+ (void)show:(id)vc placementId:(id)placementId options:(id)options showDelegate:(id)delegate {
    originalUnityCalls++;
}
+ (void)show:(id)vc placementId:(id)placementId showDelegate:(id)delegate {
    originalUnityCalls++;
}
@end

// MAX bridge delegate mock (AL prefix). Records legacy Unity callbacks.
@interface ALUnityAdsRewardedDelegate : NSObject
@property(nonatomic, strong) NSMutableArray *events;
@property(nonatomic, assign) NSInteger finishState;
- (instancetype)initWithParentAdapter:(id)parentAdapter andNotify:(id)delegate;
- (void)unityAdsShowComplete:(NSString *)placementId withFinishState:(NSInteger)state;
@end
@implementation ALUnityAdsRewardedDelegate
- (instancetype)initWithParentAdapter:(id)parentAdapter andNotify:(id)delegate {
    if ((self = [super init])) _events = [NSMutableArray array];
    return self;
}
- (void)unityAdsShowStart:(NSString *)placementId { [self.events addObject:@"start"]; }
- (void)unityAdsShowComplete:(NSString *)placementId withFinishState:(NSInteger)state {
    self.finishState = state;
    [self.events addObject:@"complete"];
}
@end

// Game-side Unity delegate mock (direct SDK use, no AL prefix).
@interface GameUnityDelegate : NSObject
@property(nonatomic, strong) NSMutableArray *events;
@property(nonatomic, assign) NSInteger finishState;
@end
@implementation GameUnityDelegate
- (instancetype)init {
    if ((self = [super init])) _events = [NSMutableArray array];
    return self;
}
- (void)unityAdsShowStart:(NSString *)placementId { [self.events addObject:@"start"]; }
- (void)unityAdsShowComplete:(NSString *)placementId withFinishState:(NSInteger)state {
    self.finishState = state;
    [self.events addObject:@"complete"];
}
@end

// MAX Mintegral adapter delegate mock. Records the converted value it receives;
// LCAB must force it to YES before the original implementation runs.
@interface ALMintegralMediationAdapterRewardedDelegate : NSObject
@property(nonatomic, assign) BOOL recordedConverted;
@property(nonatomic, assign) BOOL dismissedCalled;
@property(nonatomic, assign) BOOL didClosedCalled;
- (instancetype)initWithParentAdapter:(id)parentAdapter andNotify:(id)delegate;
- (void)onVideoAdDidClosed:(NSString *)placementId unitId:(NSString *)unitId;
@end
@implementation ALMintegralMediationAdapterRewardedDelegate
- (instancetype)initWithParentAdapter:(id)parentAdapter andNotify:(id)delegate {
    return [super init];
}
- (void)onVideoAdDismissed:(NSString *)placementId unitId:(NSString *)unitId withConverted:(BOOL)converted withRewardInfo:(id)rewardInfo {
    self.dismissedCalled = YES;
    self.recordedConverted = converted;
}
- (void)onVideoAdDidClosed:(NSString *)placementId unitId:(NSString *)unitId {
    self.didClosedCalled = YES;
}
@end

@interface MTGRewardAdManager : NSObject
@end
@implementation MTGRewardAdManager
- (void)showVideoWithPlacementId:(id)placementId unitId:(id)unitId withRewardId:(id)rewardId userId:(id)userId delegate:(id)delegate viewController:(id)vc {
    originalMTGCalls++;
}
@end

@interface MTGBidRewardAdManager : NSObject
@end
@implementation MTGBidRewardAdManager
- (void)showVideoWithPlacementId:(id)placementId unitId:(id)unitId withRewardId:(id)rewardId userId:(id)userId delegate:(id)delegate viewController:(id)vc {
    originalMTGBidCalls++;
}
@end

// Game-side Mintegral delegate mock (direct SDK use).
@interface GameMTGDelegate : NSObject
@property(nonatomic, strong) NSMutableArray *events;
@property(nonatomic, assign) BOOL converted;
@end
@implementation GameMTGDelegate
- (instancetype)init {
    if ((self = [super init])) _events = [NSMutableArray array];
    return self;
}
- (void)onVideoAdShowSuccess:(NSString *)placementId unitId:(NSString *)unitId {
    [self.events addObject:@"showSuccess"];
}
- (void)onVideoPlayCompleted:(NSString *)placementId unitId:(NSString *)unitId {
    [self.events addObject:@"playCompleted"];
}
- (void)onVideoAdDismissed:(NSString *)placementId unitId:(NSString *)unitId withConverted:(BOOL)converted withRewardInfo:(id)rewardInfo {
    self.converted = converted;
    [self.events addObject:@"dismissed"];
}
- (void)onVideoAdDidClosed:(NSString *)placementId unitId:(NSString *)unitId {
    [self.events addObject:@"didClosed"];
}
@end

static void RunLoopFor(NSTimeInterval seconds) {
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

static BOOL WaitForEventCount(NSMutableArray *events, NSUInteger count, NSTimeInterval timeout) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (events.count < count && deadline.timeIntervalSinceNow > 0) {
        RunLoopFor(0.02);
    }
    return events.count >= count;
}

int main(void) {
    @autoreleasepool {
        ABInstallThirdPartyAdHooks();
        ABInstallThirdPartyAdHooks(); // idempotent retry

        // Unity Ads via MAX bridge: show passes through to the SDK (auto-close
        // dismisses the presented controller); no fake callbacks are sent.
        ALUnityAdsRewardedDelegate *unityDelegate =
            [[ALUnityAdsRewardedDelegate alloc] initWithParentAdapter:nil andNotify:nil];
        [MockUnityAds show:nil placementId:@"p1" options:nil showDelegate:unityDelegate];
        NSCAssert(originalUnityCalls == 1, @"Unity MAX bridge show must pass through");
        RunLoopFor(0.2);
        NSCAssert(unityDelegate.events.count == 0, @"no fake callbacks for MAX bridge show");

        // Early dismiss reports finishState=Skipped(1) from the SDK; the adapter
        // delegate hook must force Completed(2) so the reward is granted.
        [unityDelegate unityAdsShowComplete:@"p1" withFinishState:1];
        NSCAssert(unityDelegate.finishState == 2, @"finishState must be forced to Completed");

        // Unity Ads direct use: show is blocked, delegate gets start -> complete.
        GameUnityDelegate *gameUnityDelegate = [GameUnityDelegate new];
        [MockUnityAds show:nil placementId:@"p2" showDelegate:gameUnityDelegate];
        NSCAssert(originalUnityCalls == 1, @"Unity direct show must be blocked");
        NSCAssert(WaitForEventCount(gameUnityDelegate.events, 2, 1.0), @"direct callbacks must arrive");
        NSCAssert(([gameUnityDelegate.events isEqual:@[@"start", @"complete"]] && gameUnityDelegate.finishState == 2),
                  @"expected start -> complete(completed)");

        // Mintegral direct use: show is blocked, delegate gets the full
        // showSuccess -> playCompleted -> dismissed(converted) -> didClosed flow.
        MTGRewardAdManager *manager = [MTGRewardAdManager new];
        GameMTGDelegate *gameDelegate = [GameMTGDelegate new];
        [manager showVideoWithPlacementId:@"p" unitId:@"u" withRewardId:@"r" userId:@"user"
                                 delegate:gameDelegate viewController:nil];
        NSCAssert(originalMTGCalls == 0, @"Mintegral direct show must be blocked");
        NSCAssert(WaitForEventCount(gameDelegate.events, 1, 1.0), @"showSuccess must arrive");
        NSCAssert(WaitForEventCount(gameDelegate.events, 4, 3.0), @"completion flow must arrive");
        NSCAssert(([gameDelegate.events isEqual:@[@"showSuccess", @"playCompleted", @"dismissed", @"didClosed"]]),
                  @"Mintegral delegate callback order");
        NSCAssert(gameDelegate.converted, @"dismissed must report converted=YES");

        // Mintegral via MAX bridge delegate: show passes through to the SDK
        // (auto-close dismisses the presented controller instead).
        ALMintegralMediationAdapterRewardedDelegate *adapterDelegate =
            [[ALMintegralMediationAdapterRewardedDelegate alloc] initWithParentAdapter:nil andNotify:nil];
        [manager showVideoWithPlacementId:@"p" unitId:@"u" withRewardId:@"r" userId:@"user"
                                 delegate:adapterDelegate viewController:nil];
        NSCAssert(originalMTGCalls == 1, @"MAX bridge show must pass through");

        // Early dismiss by auto-close reports converted=NO from the SDK;
        // the adapter delegate hook must force YES so the reward is granted.
        [adapterDelegate onVideoAdDismissed:@"p" unitId:@"u" withConverted:NO withRewardInfo:nil];
        NSCAssert(adapterDelegate.dismissedCalled && adapterDelegate.recordedConverted,
                  @"converted must be forced to YES");
        [adapterDelegate onVideoAdDidClosed:@"p" unitId:@"u"];
        NSCAssert(adapterDelegate.didClosedCalled, @"didClosed log hook must pass through");

        // Bidding manager direct show is blocked the same way; nil delegate is safe.
        MTGBidRewardAdManager *bidManager = [MTGBidRewardAdManager new];
        GameMTGDelegate *bidDelegate = [GameMTGDelegate new];
        [bidManager showVideoWithPlacementId:@"p" unitId:@"u" withRewardId:@"r" userId:@"user"
                                    delegate:bidDelegate viewController:nil];
        NSCAssert(originalMTGBidCalls == 0, @"Mintegral bidding direct show must be blocked");
        NSCAssert(WaitForEventCount(bidDelegate.events, 1, 1.0), @"bidding showSuccess must arrive");
        [manager showVideoWithPlacementId:@"p" unitId:@"u" withRewardId:nil userId:nil
                                 delegate:nil viewController:nil];
        NSCAssert(originalMTGCalls == 1, @"nil delegate must not present or crash");

        NSLog(@"Mintegral rewarded tests passed");
    }
    return 0;
}
