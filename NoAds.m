// libNoAds.m — runtime neutraliser for third-party ad SDKs.
//
// Design rules, in order of importance:
//   1. Never delete SDK code. Ads are stopped by making the *display* entry
//      points harmless, so the SDK still initialises and nothing dangles.
//   2. Only touch classes that clearly belong to an ad network (a hard token),
//      or generic ones (AdManager/AdHelper...) restricted to selectors whose
//      own name says ad/splash/banner/reward/interstitial/native/launch.
//   3. Return values follow the method's own type encoding, so an object
//      getter gets nil, a BOOL gets NO, a void stays void. Struct returns are
//      left untouched (a generic zeroed struct can be worse than an ad).
//   4. Scan again a few times after launch: SDK frameworks that load later
//      register their classes after our constructor has run.
//
// Build (macOS runner):
//   xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=13.0 \
//       -dynamiclib -fobjc-arc -O2 -o libNoAds.dylib NoAds.m \
//       -framework Foundation -framework UIKit

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - return stubs

static id    stubNil(id self, SEL _cmd)  { return nil; }
static BOOL  stubNO(id self, SEL _cmd)   { return NO; }
static BOOL  stubYES(id self, SEL _cmd)  { return YES; }
static void  stubVoid(id self, SEL _cmd) { }
static long  stubZero(id self, SEL _cmd) { return 0; }
static double stubZeroF(id self, SEL _cmd) { return 0.0; }

static IMP impForEncoding(const char *enc) {
    if (enc == NULL || enc[0] == '\0') return (IMP)stubVoid;
    switch (enc[0]) {
        case '@': case '#':                       return (IMP)stubNil;      // object / Class
        case 'B':                                 return (IMP)stubNO;       // BOOL
        case 'c': case 'C':                       return (IMP)stubNO;       // char
        case 'v':                                 return (IMP)stubVoid;
        case 'q': case 'Q': case 'i': case 'I':
        case 'l': case 'L': case 's': case 'S':   return (IMP)stubZero;
        case 'd': case 'f':                       return (IMP)stubZeroF;
        default:                                  return NULL;              // structs, unions, function pointers
    }
}

#pragma mark - recognition

// Class-name fragments that can only belong to an ad network. Every method
// whose selector looks like a trigger is neutralised on these classes.
static NSArray<NSString *> *hardTokens(void) {
    static NSArray *tokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tokens = @[
            // 中国区
            @"GDT", @"BUNative", @"BUAd", @"CSJAd", @"Pangle", @"GMAd", @"GroMore",
            @"KSAd", @"Sigmob", @"Mintegral", @"MTGAd", @"MTGSDK",
            @"BaiduMobAd", @"BMSplash", @"UMAdSDK", @"MeishuAd", @"MSAdSDK",
            @"TradPlus", @"AnyThink", @"TopOn", @"MiAd", @"HiAd", @"HwAds",
            // 海外
            @"AppLovin", @"ALSdk", @"IronSource", @"LevelPlay",
            @"UnityAds", @"UADS", @"Vungle", @"Liftoff",
            @"GAD", @"GoogleMobileAds", @"FBAd", @"FBAudienceNetwork",
            @"InMobi", @"IMInterstitial", @"Chartboost", @"CHBInterstitial",
            @"Tapjoy", @"TJPlacement", @"MoPub", @"MPInterstitial"
        ];
    });
    return tokens;
}

// Generic names that are usually ads but could be something else. On these the
// selector itself must also mention an ad unit.
static NSArray<NSString *> *softTokens(void) {
    static NSArray *tokens;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        tokens = @[ @"AdManager", @"AdHelper", @"AdConfig", @"AdSDK", @"AdLoader",
                    @"AdRequest", @"AdLoader", @"AdProvider", @"AdService",
                    @"SplashAd", @"LaunchAd", @"AdSplash", @"InterstitialAd",
                    @"RewardedVideoAd", @"NativeAd", @"BannerAd" ];
    });
    return tokens;
}

static BOOL containsAny(NSString *haystack, NSArray<NSString *> *needles) {
    for (NSString *n in needles) {
        if ([haystack rangeOfString:n].location != NSNotFound) return YES;
    }
    return NO;
}

static BOOL selectorLooksLikeTrigger(NSString *sel) {
    // Initialisation is deliberately absent: killing `+startWithAppID:` leaves
    // the SDK half-built and some apps then touch a nil manager. Let it init,
    // only stop the ad slots from being filled and shown.
    static NSArray *prefixes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        prefixes = @[ @"load", @"request", @"fetch", @"preload", @"cache",
                      @"present", @"show", @"display", @"play", @"render", @"attach" ];
    });
    // Rewarded video is a feature, not an interruption: apps hand out coins,
    // revives and unlocks through it. Neutralising it looks like a broken
    // button, so those selectors are left working.
    if ([sel rangeOfString:@"eward"].location != NSNotFound) return NO;
    if ([sel hasPrefix:@"will"] || [sel hasPrefix:@"did"]) return NO;
    for (NSString *p in prefixes) {
        if ([sel hasPrefix:p]) return YES;
    }
    return NO;
}

static BOOL selectorMentionsAdUnit(NSString *sel) {
    static NSArray *words;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        words = @[ @"Ad", @"Splash", @"Banner", @"Reward", @"Interstitial",
                   @"Native", @"Launch", @"Promote", @"Insert" ];
    });
    return containsAny(sel, words);
}

#pragma mark - patching

static NSUInteger gPatchedMethods = 0;
static NSUInteger gPatchedClasses = 0;

static void patchMethod(Method m, NSString *clsName, NSString *selName) {
    const char *enc = method_getTypeEncoding(m);
    IMP imp = impForEncoding(enc);
    if (imp == NULL) return;                       // struct return: leave alone
    IMP previous = method_setImplementation(m, imp);
    if (previous != imp) {
        gPatchedMethods += 1;
    }
}

static void patchClass(Class cls, BOOL hard) {
    NSString *clsName = NSStringFromClass(cls);
    if (clsName.length == 0) return;
    BOOL changed = NO;

    for (int pass = 0; pass < 2; pass++) {
        Class target = (pass == 0) ? cls : object_getClass(cls);   // instances, then class methods
        if (target == Nil) continue;
        unsigned int count = 0;
        Method *methods = class_copyMethodList(target, &count);
        if (methods == NULL) continue;
        for (unsigned int i = 0; i < count; i++) {
            NSString *selName = NSStringFromSelector(method_getName(methods[i]));
            if (!selectorLooksLikeTrigger(selName)) continue;
            if (!hard && !selectorMentionsAdUnit(selName)) continue;
            patchMethod(methods[i], clsName, selName);
            changed = YES;
        }
        free(methods);
    }
    if (changed) gPatchedClasses += 1;
}

static void scanOnce(NSString *tag) {
    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return;
    Class *classes = (Class *)calloc((size_t)count, sizeof(Class));
    if (classes == NULL) return;
    count = objc_getClassList(classes, count);

    NSArray *hard = hardTokens();
    NSArray *soft = softTokens();
    NSUInteger before = gPatchedMethods;

    for (int i = 0; i < count; i++) {
        NSString *name = NSStringFromClass(classes[i]);
        if (name.length == 0) continue;
        if (containsAny(name, hard)) {
            patchClass(classes[i], YES);
        } else if (containsAny(name, soft)) {
            patchClass(classes[i], NO);
        }
    }
    free(classes);

    if (gPatchedMethods != before) {
        NSLog(@"[NoAds] %@: %lu methods in %lu classes neutralised (total %lu)",
              tag, (unsigned long)(gPatchedMethods - before),
              (unsigned long)gPatchedClasses, (unsigned long)gPatchedMethods);
    }
}

__attribute__((constructor))
static void noads_ctor(void) {
    @autoreleasepool {
        scanOnce(@"constructor");
        // Ad frameworks that load lazily register classes after we run, and a
        // few SDKs create their manager object on the first runloop turn.
        NSArray<NSNumber *> *delays = @[ @0.15, @0.6, @2.0, @6.0 ];
        for (NSNumber *d in delays) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(d.doubleValue * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                @autoreleasepool { scanOnce([NSString stringWithFormat:@"+%.2fs", d.doubleValue]); }
            });
        }
    }
}
