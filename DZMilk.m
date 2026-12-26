// DZMilk: MilkDrop (Butterchurn) visuals for Deezer's own player.
// Audio is only read into a short in-memory ring buffer for drawing; nothing is saved.
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <Security/Security.h>
#import <MediaPlayer/MediaPlayer.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <stdatomic.h>
#import <mach/mach_time.h>

#pragma mark - Log (Library/Caches/dzmilk.log)

static void DZLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *m = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[DZMilk] %@", m);
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("dzmilk.log", DISPATCH_QUEUE_SERIAL); });
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], m];
    dispatch_async(q, ^{
        NSString *p = [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject
                       stringByAppendingPathComponent:@"dzmilk.log"];
        FILE *f = fopen(p.fileSystemRepresentation, "a");
        if (f) { fputs(line.UTF8String, f); fclose(f); }
    });
}

static void Swizzle(Class c, SEL sel, id (^make)(IMP orig)) {
    Method m = class_getInstanceMethod(c, sel);
    if (!m) { DZLog(@"missing %@ %@", c, NSStringFromSelector(sel)); return; }
    IMP orig = method_getImplementation(m);
    IMP imp = imp_implementationWithBlock(make(orig));
    if (!class_addMethod(c, sel, imp, method_getTypeEncoding(m))) method_setImplementation(m, imp);
}

#pragma mark - Re-signing compatibility

// The re-signed app lacks Deezer's own keychain groups, so drop the explicit group
// and let iOS use this app's default one.
static _Atomic int gKeychainCalls;
static CFDictionaryRef CopyWithoutGroup(CFDictionaryRef q) {
    atomic_fetch_add(&gKeychainCalls, 1);
    if (!q) return NULL;
    CFMutableDictionaryRef d = CFDictionaryCreateMutableCopy(NULL, 0, q);
    CFDictionaryRemoveValue(d, kSecAttrAccessGroup);
    return d;
}
static OSStatus my_SecItemAdd(CFDictionaryRef a, CFTypeRef *r) {
    CFDictionaryRef d = CopyWithoutGroup(a); OSStatus s = SecItemAdd(d ?: a, r); if (d) CFRelease(d); return s;
}
static OSStatus my_SecItemCopyMatching(CFDictionaryRef a, CFTypeRef *r) {
    CFDictionaryRef d = CopyWithoutGroup(a); OSStatus s = SecItemCopyMatching(d ?: a, r); if (d) CFRelease(d); return s;
}
static OSStatus my_SecItemDelete(CFDictionaryRef a) {
    CFDictionaryRef d = CopyWithoutGroup(a); OSStatus s = SecItemDelete(d ?: a); if (d) CFRelease(d); return s;
}
static OSStatus my_SecItemUpdate(CFDictionaryRef a, CFDictionaryRef b) {
    CFDictionaryRef d = CopyWithoutGroup(a), e = CopyWithoutGroup(b);
    OSStatus s = SecItemUpdate(d ?: a, e ?: b);
    if (d) CFRelease(d);
    if (e) CFRelease(e);
    return s;
}
#define INTERPOSE(n, o) __attribute__((used, section("__DATA,__interpose"))) \
    static const struct { const void *a, *b; } interpose_##o = { (const void *)n, (const void *)o }
INTERPOSE(my_SecItemAdd, SecItemAdd);
INTERPOSE(my_SecItemCopyMatching, SecItemCopyMatching);
INTERPOSE(my_SecItemDelete, SecItemDelete);
INTERPOSE(my_SecItemUpdate, SecItemUpdate);

static void InstallAppGroupFallback(void) {
    SEL sel = @selector(containerURLForSecurityApplicationGroupIdentifier:);
    Swizzle(NSFileManager.class, sel, ^id(IMP orig) {
        return ^NSURL *(NSFileManager *fm, NSString *group) {
            NSURL *u = ((NSURL *(*)(id, SEL, id))orig)(fm, sel, group);
            if (u || !group.length) return u;
            NSURL *lib = [fm URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject;
            u = [[lib URLByAppendingPathComponent:@"DZMilkGroups" isDirectory:YES]
                 URLByAppendingPathComponent:group isDirectory:YES];
            [fm createDirectoryAtURL:[u URLByAppendingPathComponent:@"Library/Caches"]
                withIntermediateDirectories:YES attributes:nil error:nil];
            return u;
        };
    });
}

// Siri APIs raise an exception without the Siri entitlement. Deezer calls them at startup.
@interface DZMilkNoVocabulary : NSObject
@end
@implementation DZMilkNoVocabulary
- (void)setVocabularyStrings:(NSOrderedSet *)strings ofType:(NSInteger)type {}
- (void)setVocabulary:(NSOrderedSet *)vocabulary ofType:(NSInteger)type {}
- (void)removeAllVocabularyStrings {}
@end

static void InstallSiriStubs(void) {
    Class vocab = NSClassFromString(@"INVocabulary"), prefs = NSClassFromString(@"INPreferences");
    if (vocab) Swizzle(object_getClass(vocab), NSSelectorFromString(@"sharedVocabulary"), ^id(IMP orig) {
        static DZMilkNoVocabulary *none; none = [DZMilkNoVocabulary new];
        return ^id(id me) { return none; };
    });
    if (prefs) {
        Swizzle(object_getClass(prefs), NSSelectorFromString(@"siriAuthorizationStatus"), ^id(IMP orig) {
            return ^NSInteger(id me) { return 2; };   // denied
        });
        Swizzle(object_getClass(prefs), NSSelectorFromString(@"requestSiriAuthorization:"), ^id(IMP orig) {
            return ^(id me, void (^done)(NSInteger)) {
                if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(2); });
            };
        });
    }
}

#pragma mark - Audio

#define RING 32768u   // frames, power of two
static float gL[RING], gR[RING];
static _Atomic uint64_t gWrite;
static _Atomic(void *) gActive;       // unit currently feeding the ring
static _Atomic uint64_t gLastSound;   // mach time of its last non-silent buffer
static _Atomic uint32_t gFormatFlags, gBits;
static uint64_t gQuarterSecond;

// Runs on the realtime audio thread: no locks, allocation or Objective-C.
static OSStatus RenderNotify(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts,
                             UInt32 bus, UInt32 frames, AudioBufferList *io) {
    if (!(*flags & kAudioUnitRenderAction_PostRender) || bus != 0 || !io || !io->mNumberBuffers) return noErr;
    if (!io->mBuffers[0].mData || !frames || frames > RING / 2) return noErr;
    uint32_t ff = atomic_load_explicit(&gFormatFlags, memory_order_relaxed);
    uint32_t bits = atomic_load_explicit(&gBits, memory_order_relaxed);
    BOOL isFloat = (ff & kAudioFormatFlagIsFloat) && bits == 32;
    BOOL isInt16 = !(ff & kAudioFormatFlagIsFloat) && bits == 16;
    if (!isFloat && !isInt16) return noErr;

    UInt32 ch = io->mBuffers[0].mNumberChannels ?: 1;
    BOOL split = io->mNumberBuffers > 1 && io->mBuffers[1].mData;
    const void *a = io->mBuffers[0].mData, *b = split ? io->mBuffers[1].mData : a;
    UInt32 off = (!split && ch > 1) ? 1 : 0;
    if (io->mBuffers[0].mDataByteSize < frames * ch * (bits / 8)) return noErr;

    #define AT(p, i) (isFloat ? ((const float *)(p))[i] : ((const int16_t *)(p))[i] / 32768.0f)
    BOOL sound = NO;
    for (UInt32 i = 0; i < frames && !sound; i += 8) { float v = AT(a, i * ch); sound = v > 1e-4f || v < -1e-4f; }

    uint64_t now = mach_absolute_time();
    void *active = atomic_load(&gActive);
    if (active != ref) {   // another engine takes over only once the current one is quiet
        if (!sound || (active && now - atomic_load(&gLastSound) < gQuarterSecond)) return noErr;
        atomic_store(&gActive, ref);
    }
    if (sound) atomic_store(&gLastSound, now);

    uint64_t w = atomic_load_explicit(&gWrite, memory_order_relaxed);
    for (UInt32 i = 0; i < frames; i++) {
        gL[(w + i) & (RING - 1)] = AT(a, i * ch);
        gR[(w + i) & (RING - 1)] = AT(b, i * ch + off);
    }
    #undef AT
    atomic_store_explicit(&gWrite, w + frames, memory_order_release);
    return noErr;
}

static void AttachToEngine(AVAudioEngine *engine) {
    @try {
        AudioUnit unit = engine.outputNode.audioUnit;
        if (!unit) { DZLog(@"engine %p has no output unit", engine); return; }
        AudioStreamBasicDescription f = {0}; UInt32 size = sizeof f;
        OSStatus s = AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, &size);
        if (s == noErr) { atomic_store(&gFormatFlags, f.mFormatFlags); atomic_store(&gBits, f.mBitsPerChannel); }
        AudioUnitRemoveRenderNotify(unit, RenderNotify, unit);   // never register twice
        OSStatus r = AudioUnitAddRenderNotify(unit, RenderNotify, unit);
        DZLog(@"engine %p attached: status %d/%d, %.0f Hz, %u ch, %u bit, flags 0x%x", engine, (int)s, (int)r,
              f.mSampleRate, (unsigned)f.mChannelsPerFrame, (unsigned)f.mBitsPerChannel, (unsigned)f.mFormatFlags);
    } @catch (NSException *e) { DZLog(@"attach failed: %@", e); }
}

static void InstallAudioHook(void) {
    SEL sel = @selector(startAndReturnError:);
    Swizzle(AVAudioEngine.class, sel, ^id(IMP orig) {
        return ^BOOL(AVAudioEngine *engine, NSError **err) {
            BOOL ok = ((BOOL (*)(id, SEL, NSError **))orig)(engine, sel, err);
            if (ok) AttachToEngine(engine); else DZLog(@"engine %p failed to start", engine);
            return ok;
        };
    });
}

// Latest 1024 frames as unsigned bytes, left then right.
static NSString *LatestSamples(float *peakOut) {
    uint8_t out[2048]; float peak = 0;
    uint64_t w = atomic_load_explicit(&gWrite, memory_order_acquire);
    BOOL fresh = w >= 1024 && mach_absolute_time() - atomic_load(&gLastSound) < gQuarterSecond;
    for (int i = 0; i < 1024; i++) {
        float l = 0, r = 0;
        if (fresh) { uint64_t k = (w - 1024 + i) & (RING - 1); l = gL[k]; r = gR[k]; }
        peak = MAX(peak, MAX(fabsf(l), fabsf(r)));
        out[i] = (uint8_t)(128 + MAX(-1, MIN(1, l)) * 127);
        out[1024 + i] = (uint8_t)(128 + MAX(-1, MIN(1, r)) * 127);
    }
    *peakOut = peak;
    return [[NSData dataWithBytesNoCopy:out length:sizeof out freeWhenDone:NO] base64EncodedStringWithOptions:0];
}

#pragma mark - Playback control

// Deezer registers handlers for the lock-screen buttons. Remember them so the
// visualizer's buttons can call the same handlers.
@interface DZMilkEvent : MPRemoteCommandEvent
@property (nonatomic, strong) MPRemoteCommand *source;
@end
@implementation DZMilkEvent
- (MPRemoteCommand *)command { return self.source; }
- (NSTimeInterval)timestamp { return NSProcessInfo.processInfo.systemUptime; }
@end

typedef MPRemoteCommandHandlerStatus (^DZHandler)(MPRemoteCommandEvent *);
static const void *kHandlers = &kHandlers;

static NSMutableArray *HandlersFor(MPRemoteCommand *c) {
    @synchronized (c) {
        NSMutableArray *a = objc_getAssociatedObject(c, kHandlers);
        if (!a) { a = [NSMutableArray new]; objc_setAssociatedObject(c, kHandlers, a, OBJC_ASSOCIATION_RETAIN); }
        return a;
    }
}
static void InstallCommandHooks(void) {
    Class c = MPRemoteCommand.class;
    SEL add = @selector(addTargetWithHandler:), addAction = @selector(addTarget:action:);
    SEL rem = @selector(removeTarget:), remAction = @selector(removeTarget:action:);
    Swizzle(c, add, ^id(IMP orig) {
        return ^id(MPRemoteCommand *cmd, DZHandler h) {
            id token = ((id (*)(id, SEL, id))orig)(cmd, add, h);
            NSMutableArray *a = HandlersFor(cmd);
            if (h) @synchronized (a) { [a addObject:@{@"token": token ?: NSNull.null, @"block": [h copy]}]; }
            return token;
        };
    });
    Swizzle(c, addAction, ^id(IMP orig) {
        return ^(MPRemoteCommand *cmd, id target, SEL action) {
            ((void (*)(id, SEL, id, SEL))orig)(cmd, addAction, target, action);
            __weak id weak = target;
            DZHandler h = ^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
                id t = weak;
                if (!t) return MPRemoteCommandHandlerStatusNoSuchContent;
                return ((NSInteger (*)(id, SEL, id))objc_msgSend)(t, action, e);
            };
            NSMutableArray *a = HandlersFor(cmd);
            @synchronized (a) {
                [a addObject:@{@"token": [NSValue valueWithNonretainedObject:target], @"block": [h copy]}];
            }
        };
    });
    void (^forget)(MPRemoteCommand *, id) = ^(MPRemoteCommand *cmd, id target) {
        NSMutableArray *a = HandlersFor(cmd);
        @synchronized (a) {
            if (!target) { [a removeAllObjects]; return; }
            NSValue *v = [NSValue valueWithNonretainedObject:target];
            [a filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *d, NSDictionary *b) {
                return d[@"token"] != target && ![d[@"token"] isEqual:v];
            }]];
        }
    };
    Swizzle(c, rem, ^id(IMP orig) {
        return ^(MPRemoteCommand *cmd, id target) { ((void (*)(id, SEL, id))orig)(cmd, rem, target); forget(cmd, target); };
    });
    Swizzle(c, remAction, ^id(IMP orig) {
        return ^(MPRemoteCommand *cmd, id target, SEL action) {
            ((void (*)(id, SEL, id, SEL))orig)(cmd, remAction, target, action); forget(cmd, target);
        };
    });
}
static BOOL Send(MPRemoteCommand *c, NSString *name) {
    NSMutableArray *a = HandlersFor(c); NSArray *list;
    @synchronized (a) { list = [a copy]; }
    if (!list.count) return NO;
    @try {
        // MPRemoteCommandEvent's init always throws, so use the zero-filled instance as is.
        DZMilkEvent *e = [DZMilkEvent alloc];
        e.source = c;
        for (NSDictionary *d in list) DZLog(@"command %@: status %ld", name, (long)((DZHandler)d[@"block"])(e));
    } @catch (NSException *x) { DZLog(@"command %@ failed: %@", name, x); }
    return YES;
}
static BOOL IsPlaying(void) {
    NSNumber *rate = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate];
    if (rate) return rate.doubleValue > 0;
    return mach_absolute_time() - atomic_load(&gLastSound) < 4 * gQuarterSecond;
}

#pragma mark - Visualizer screen

@interface DZMilkViewController : UIViewController <WKScriptMessageHandler, WKNavigationDelegate>
@end

@interface DZMilkWeakHandler : NSObject <WKScriptMessageHandler>
@property (nonatomic, weak) id<WKScriptMessageHandler> target;
@end
@implementation DZMilkWeakHandler
- (void)userContentController:(WKUserContentController *)c didReceiveScriptMessage:(WKScriptMessage *)m {
    [self.target userContentController:c didReceiveScriptMessage:m];
}
@end

@implementation DZMilkViewController {
    UIView *_stage, *_controls; UIImageView *_art; UILabel *_song, *_artist; UIButton *_play, *_rate; NSInteger _target;
    NSString *_track; NSTimeInterval _hideAt;
    WKWebView *_web; CADisplayLink *_link; BOOL _busy, _ready; int _ticks; CFTimeInterval _polledAt; float _peak; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    WKWebViewConfiguration *cfg = [WKWebViewConfiguration new];
    DZMilkWeakHandler *h = [DZMilkWeakHandler new]; h.target = self;
    [cfg.userContentController addScriptMessageHandler:h name:@"dzm"];
    [self unlockFrameRate:cfg.preferences];
    _web = [[WKWebView alloc] initWithFrame:self.view.bounds configuration:cfg];
    _web.userInteractionEnabled = NO;   // gestures are handled natively
    _web.opaque = NO;
    _web.backgroundColor = UIColor.blackColor;
    _web.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    _web.navigationDelegate = self;
    _stage = [[UIView alloc] initWithFrame:self.view.bounds];
    [self.view addSubview:_stage];
    [_stage addSubview:_web];
    [self buildControls];

    NSURL *dir = [NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"DZMilk.bundle" isDirectory:YES];
    NSURLComponents *page = [NSURLComponents componentsWithURL:[dir URLByAppendingPathComponent:@"index.html"] resolvingAgainstBaseURL:NO];
    const char *bench = getenv("DZMILK_BENCH");
    if (bench) page.query = [NSString stringWithFormat:@"bench=%s", bench];
    [_web loadFileURL:page.URL allowingReadAccessToURL:dir];

    [self.view addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleControls)]];
    for (NSNumber *d in @[@(UISwipeGestureRecognizerDirectionLeft), @(UISwipeGestureRecognizerDirectionRight),
                          @(UISwipeGestureRecognizerDirectionDown), @(UISwipeGestureRecognizerDirectionUp)]) {
        UISwipeGestureRecognizer *s = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(swipe:)];
        s.direction = d.unsignedIntegerValue;
        [self.view addGestureRecognizer:s];
    }
}
// Always landscape on the portrait-locked screen: the picture's top-left corner
// sits at the bottom-left of the phone. Use +M_PI_2 to turn it the other way.
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGSize s = self.view.bounds.size;
    CGFloat w = MAX(s.width, s.height), h = MIN(s.width, s.height);
    _stage.transform = CGAffineTransformIdentity;
    _stage.bounds = CGRectMake(0, 0, w, h);
    _stage.center = CGPointMake(s.width / 2, s.height / 2);
    if (s.height > s.width) _stage.transform = CGAffineTransformMakeRotation(-M_PI_2);
    _web.frame = _controls.frame = _stage.bounds;
}

- (UIButton *)button:(NSString *)symbol size:(CGFloat)size label:(NSString *)label action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setImage:[UIImage systemImageNamed:symbol withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:size]]
       forState:UIControlStateNormal];
    b.tintColor = UIColor.whiteColor;
    b.accessibilityLabel = label;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [b.widthAnchor constraintEqualToConstant:56].active = YES;
    [b.heightAnchor constraintEqualToConstant:56].active = YES;
    return b;
}
- (UIVisualEffectView *)panelWithRadius:(CGFloat)radius {
    UIVisualEffectView *p = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark]];
    p.layer.cornerRadius = radius; p.clipsToBounds = YES;
    p.translatesAutoresizingMaskIntoConstraints = NO;
    [_controls addSubview:p];
    return p;
}
// WebKit holds pages near 60 fps by default; switch that preference off (private API).
- (void)unlockFrameRate:(WKPreferences *)prefs {
    SEL list = NSSelectorFromString(@"_features"), set = NSSelectorFromString(@"_setEnabled:forFeature:");
    BOOL found = NO;
    @try {
        if ([WKPreferences respondsToSelector:list] && [prefs respondsToSelector:set])
            for (id f in ((NSArray *(*)(id, SEL))objc_msgSend)(WKPreferences.class, list))
                if ([[f valueForKey:@"key"] isEqual:@"PreferPageRenderingUpdatesNear60FPSEnabled"]) {
                    ((void (*)(id, SEL, BOOL, id))objc_msgSend)(prefs, set, NO, f);
                    found = YES;
                }
    } @catch (NSException *e) { DZLog(@"frame rate unlock failed: %@", e); }
    DZLog(@"60 fps preference %@", found ? @"switched off" : @"not found");
}
- (void)applyRate {
    BOOL low = NSProcessInfo.processInfo.lowPowerModeEnabled;
    NSInteger max = self.view.window.screen.maximumFramesPerSecond ?: 60;
    NSInteger cap = [NSUserDefaults.standardUserDefaults integerForKey:@"DZMilkMaxFPS"];
    NSInteger rate = low ? 30 : (cap ? MIN(cap, max) : max);
    if (rate != _target) DZLog(@"target %ld fps (screen %ld, low power %d)", (long)rate, (long)max, low);
    _target = rate;
    // Also asks the display itself to run at this rate.
    _link.preferredFrameRateRange = CAFrameRateRangeMake(MIN(30, rate), rate, rate);
    if (_ready) [_web evaluateJavaScript:[NSString stringWithFormat:@"setRate(%ld)", (long)rate] completionHandler:nil];
}
- (void)powerChanged { dispatch_async(dispatch_get_main_queue(), ^{ [self applyRate]; }); }
- (void)switchRate {
    [self showControls];
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setInteger:[d integerForKey:@"DZMilkMaxFPS"] ? 0 : 60 forKey:@"DZMilkMaxFPS"];
    [self applyRate];
}
- (void)buildControls {
    _controls = [[UIView alloc] initWithFrame:self.view.bounds];
    _controls.alpha = 0;
    [_stage addSubview:_controls];

    _art = [UIImageView new];
    _art.contentMode = UIViewContentModeScaleAspectFill;
    _art.clipsToBounds = YES; _art.layer.cornerRadius = 8;
    _art.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
    [_art.widthAnchor constraintEqualToConstant:56].active = YES;
    [_art.heightAnchor constraintEqualToConstant:56].active = YES;
    _song = [UILabel new]; _song.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold]; _song.textColor = UIColor.whiteColor;
    _artist = [UILabel new]; _artist.font = [UIFont systemFontOfSize:14]; _artist.textColor = [UIColor colorWithWhite:1 alpha:0.75];
    UIStackView *text = [[UIStackView alloc] initWithArrangedSubviews:@[_song, _artist]];
    text.axis = UILayoutConstraintAxisVertical; text.spacing = 2;
    [text setContentHuggingPriority:1 forAxis:UILayoutConstraintAxisHorizontal];
    for (UILabel *l in @[_song, _artist]) [l setContentCompressionResistancePriority:1 forAxis:UILayoutConstraintAxisHorizontal];
    _play = [self button:@"play.fill" size:30 label:@"Play or pause" action:@selector(playPause)];
    _rate = [UIButton buttonWithType:UIButtonTypeSystem];
    _rate.tintColor = [UIColor colorWithWhite:1 alpha:0.8];
    _rate.titleLabel.font = [UIFont monospacedDigitSystemFontOfSize:13 weight:UIFontWeightMedium];
    [_rate setTitle:@"fps" forState:UIControlStateNormal];
    [_rate addTarget:self action:@selector(switchRate) forControlEvents:UIControlEventTouchUpInside];
    [_rate.widthAnchor constraintEqualToConstant:60].active = YES;
    [_rate.heightAnchor constraintEqualToConstant:56].active = YES;
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[_art, text,
        [self button:@"backward.fill" size:22 label:@"Previous track" action:@selector(previousTrack)], _play,
        [self button:@"forward.fill" size:22 label:@"Next track" action:@selector(nextTrack)], _rate]];
    row.alignment = UIStackViewAlignmentCenter; row.spacing = 8;
    [row setCustomSpacing:14 afterView:_art];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UIVisualEffectView *bar = [self panelWithRadius:20], *x = [self panelWithRadius:28];
    UIButton *close = [self button:@"xmark" size:20 label:@"Close visualizer" action:@selector(close)];
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [bar.contentView addSubview:row];
    [x.contentView addSubview:close];
    NSLayoutConstraint *wide = [bar.widthAnchor constraintEqualToConstant:560];
    wide.priority = UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        wide, [bar.widthAnchor constraintLessThanOrEqualToAnchor:_controls.widthAnchor constant:-140],
        [bar.centerXAnchor constraintEqualToAnchor:_controls.centerXAnchor],
        [bar.bottomAnchor constraintEqualToAnchor:_controls.bottomAnchor constant:-22],
        [row.leadingAnchor constraintEqualToAnchor:bar.contentView.leadingAnchor constant:12],
        [row.trailingAnchor constraintEqualToAnchor:bar.contentView.trailingAnchor constant:-8],
        [row.topAnchor constraintEqualToAnchor:bar.contentView.topAnchor constant:10],
        [row.bottomAnchor constraintEqualToAnchor:bar.contentView.bottomAnchor constant:-10],
        [x.leadingAnchor constraintEqualToAnchor:_controls.leadingAnchor constant:36],
        [x.topAnchor constraintEqualToAnchor:_controls.topAnchor constant:22],
        [close.leadingAnchor constraintEqualToAnchor:x.contentView.leadingAnchor],
        [close.trailingAnchor constraintEqualToAnchor:x.contentView.trailingAnchor],
        [close.topAnchor constraintEqualToAnchor:x.contentView.topAnchor],
        [close.bottomAnchor constraintEqualToAnchor:x.contentView.bottomAnchor],
    ]];
}
- (void)showControls {
    _hideAt = CACurrentMediaTime() + 5;
    [UIView animateWithDuration:0.2 delay:0 options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{ self->_controls.alpha = 1; } completion:nil];
}
- (void)hideControls {
    _hideAt = 0;
    [UIView animateWithDuration:0.3 animations:^{ self->_controls.alpha = 0; }];
}
- (void)toggleControls { if (_hideAt) [self hideControls]; else { [self refreshTrack]; [self showControls]; } }
- (void)refreshTrack {
    NSDictionary *info = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo;
    NSString *title = info[MPMediaItemPropertyTitle] ?: @"Nothing playing", *artist = info[MPMediaItemPropertyArtist] ?: @"";
    NSString *track = [NSString stringWithFormat:@"%@\n%@", title, artist];
    if (![track isEqualToString:_track]) {
        BOOL first = _track == nil;
        _track = track; _song.text = title; _artist.text = artist; _art.image = nil;
        if (!first) [self showControls];   // announce the new track
    }
    if (!_art.image) _art.image = [(MPMediaItemArtwork *)info[MPMediaItemPropertyArtwork] imageWithSize:CGSizeMake(168, 168)];
    [_play setImage:[UIImage systemImageNamed:IsPlaying() ? @"pause.fill" : @"play.fill"
                            withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:30]] forState:UIControlStateNormal];
}
- (void)playPause {
    [self showControls];
    MPRemoteCommandCenter *c = MPRemoteCommandCenter.sharedCommandCenter;
    BOOL playing = IsPlaying();
    if (!Send(playing ? c.pauseCommand : c.playCommand, playing ? @"pause" : @"play") && !Send(c.togglePlayPauseCommand, @"toggle"))
        DZLog(@"no play/pause handler");
}
- (void)nextTrack { [self showControls]; if (!Send(MPRemoteCommandCenter.sharedCommandCenter.nextTrackCommand, @"next")) DZLog(@"no next handler"); }
- (void)previousTrack { [self showControls]; if (!Send(MPRemoteCommandCenter.sharedCommandCenter.previousTrackCommand, @"previous")) DZLog(@"no previous handler"); }

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    UIApplication.sharedApplication.idleTimerDisabled = YES;
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick)];
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(powerChanged)
                                               name:NSProcessInfoPowerStateDidChangeNotification object:nil];
    [self applyRate];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [_link invalidate]; _link = nil;
    [NSNotificationCenter.defaultCenter removeObserver:self name:NSProcessInfoPowerStateDidChangeNotification object:nil];
    UIApplication.sharedApplication.idleTimerDisabled = NO;
}
- (void)tick {
    if (CACurrentMediaTime() - _polledAt > 0.33) {
        _polledAt = CACurrentMediaTime();
        [self refreshTrack];
        if (_hideAt && CACurrentMediaTime() > _hideAt) [self hideControls];
    }
    if (!_ready || _busy) return;
    float p; NSString *s = LatestSamples(&p);
    _peak = MAX(_peak, p);
    if (++_ticks % 300 == 0) {
        DZLog(@"audio: peak %.3f, frames captured %llu", _peak, atomic_load(&gWrite));
        UIScreen *sc = self.view.window.screen;
        DZLog(@"thermal %ld, scale %.2f, native scale %.2f, native %@", (long)NSProcessInfo.processInfo.thermalState,
              sc.scale, sc.nativeScale, NSStringFromCGSize(sc.nativeBounds.size));
        _peak = 0;
    }
    _busy = YES;
    __weak typeof(self) weak = self;
    [_web evaluateJavaScript:[NSString stringWithFormat:@"feed('%@')", s] completionHandler:^(id r, NSError *e) {
        typeof(self) me = weak; if (me) me->_busy = NO;
    }];
}
- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)swipe:(UISwipeGestureRecognizer *)g {
    // Screen "down" is the picture's "left" when the phone is held sideways.
    BOOL next = g.direction == UISwipeGestureRecognizerDirectionLeft || g.direction == UISwipeGestureRecognizerDirectionDown;
    [_web evaluateJavaScript:next ? @"next()" : @"prev()" completionHandler:nil];
}
- (void)webView:(WKWebView *)w didFinishNavigation:(WKNavigation *)n { _ready = YES; [self applyRate]; }
- (void)webView:(WKWebView *)w didFailProvisionalNavigation:(WKNavigation *)n withError:(NSError *)e { DZLog(@"page load failed: %@", e); }
- (void)webViewWebContentProcessDidTerminate:(WKWebView *)w { DZLog(@"web process ended, reloading"); _ready = _busy = NO; [w reload]; }
- (void)userContentController:(WKUserContentController *)c didReceiveScriptMessage:(WKScriptMessage *)m {
    if ([m.body isKindOfClass:NSDictionary.class]) {
        [UIView performWithoutAnimation:^{
            [self->_rate setTitle:[NSString stringWithFormat:@"%@ fps", m.body[@"fps"]] forState:UIControlStateNormal];
            [self->_rate layoutIfNeeded];
        }];
    } else DZLog(@"web: %@", m.body);
}
- (BOOL)prefersStatusBarHidden { return YES; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
@end

#pragma mark - Player button

@interface DZMilkButton : UIButton
@end
@implementation DZMilkButton
+ (void)addToController:(UIViewController *)vc {
    for (UIView *v in vc.view.subviews) if ([v isKindOfClass:self]) { [vc.view bringSubviewToFront:v]; return; }
    DZMilkButton *b = [self buttonWithType:UIButtonTypeSystem];
    [b setImage:[UIImage systemImageNamed:@"waveform.path.ecg"] forState:UIControlStateNormal];
    b.tintColor = UIColor.whiteColor;
    b.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45];
    b.layer.cornerRadius = 22;
    b.accessibilityLabel = @"MilkDrop visualizer";
    CGRect r = vc.view.bounds;
    NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:@"DZMilkButtonCenter"];
    CGPoint c = saved ? CGPointFromString(saved) : CGPointMake(r.size.width - 38, vc.view.safeAreaInsets.top + 88);
    b.frame = CGRectMake(0, 0, 44, 44);
    b.center = CGPointMake(MAX(22, MIN(r.size.width - 22, c.x)), MAX(22, MIN(r.size.height - 22, c.y)));
    [b addTarget:b action:@selector(open) forControlEvents:UIControlEventTouchUpInside];
    [b addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:b action:@selector(drag:)]];
    [vc.view addSubview:b];
    DZLog(@"button added to %@", vc.class);
}
+ (void)openIn:(NSSet<UIScene *> *)scenes {
    for (UIScene *s in scenes)
        if ([s isKindOfClass:UIWindowScene.class] && ((UIWindowScene *)s).keyWindow) {
            [self openFrom:((UIWindowScene *)s).keyWindow.rootViewController]; return;
        }
}
- (void)open { [DZMilkButton openFrom:self.window.rootViewController]; }
+ (void)openFrom:(UIViewController *)top {
    while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) top = top.presentedViewController;
    if (!top || [top isKindOfClass:DZMilkViewController.class]) return;
    DZMilkViewController *v = [DZMilkViewController new];
    v.modalPresentationStyle = UIModalPresentationOverFullScreen;
    v.modalPresentationCapturesStatusBarAppearance = YES;
    v.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [top presentViewController:v animated:YES completion:nil];
}
- (void)drag:(UIPanGestureRecognizer *)g {
    CGPoint p = [g locationInView:self.superview]; CGSize s = self.superview.bounds.size;
    self.center = CGPointMake(MAX(22, MIN(s.width - 22, p.x)), MAX(22, MIN(s.height - 22, p.y)));
    if (g.state == UIGestureRecognizerStateEnded)
        [NSUserDefaults.standardUserDefaults setObject:NSStringFromCGPoint(self.center) forKey:@"DZMilkButtonCenter"];
}
@end

static void InstallButtonHook(void) {
    Class c = NSClassFromString(@"DZRPlayerViewController");
    if (!c) { DZLog(@"DZRPlayerViewController not found"); return; }
    SEL sel = @selector(viewDidAppear:);
    Swizzle(c, sel, ^id(IMP orig) {
        return ^(UIViewController *vc, BOOL animated) {
            ((void (*)(id, SEL, BOOL))orig)(vc, sel, animated);
            [DZMilkButton addToController:vc];
        };
    });
}

__attribute__((constructor)) static void DZMilkInit(void) {
    @autoreleasepool {
        mach_timebase_info_data_t tb; mach_timebase_info(&tb);
        gQuarterSecond = 250000000ull * tb.denom / tb.numer;
        InstallAppGroupFallback();
        InstallSiriStubs();
        InstallCommandHooks();
        InstallAudioHook();
        InstallButtonHook();
        DZLog(@"loaded in %@", NSBundle.mainBundle.bundleIdentifier);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            DZLog(@"keychain calls redirected: %d", atomic_load(&gKeychainCalls));
            MPRemoteCommandCenter *c = MPRemoteCommandCenter.sharedCommandCenter;
            DZLog(@"handlers: play %lu, pause %lu, toggle %lu, next %lu, previous %lu", (unsigned long)HandlersFor(c.playCommand).count,
                  (unsigned long)HandlersFor(c.pauseCommand).count, (unsigned long)HandlersFor(c.togglePlayPauseCommand).count,
                  (unsigned long)HandlersFor(c.nextTrackCommand).count, (unsigned long)HandlersFor(c.previousTrackCommand).count);
            if (getenv("DZMILK_BENCH")) [DZMilkButton openIn:UIApplication.sharedApplication.connectedScenes];
        });
    }
}
