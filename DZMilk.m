// DZMilk: MilkDrop (Butterchurn) visuals for Deezer's own player on iPhone.
// Audio is only read into a short in-memory ring buffer for drawing; nothing is saved.
#import "DZShared.h"
#import <WebKit/WebKit.h>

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
    UIView *_stage, *_controls; UIImageView *_art; UILabel *_song, *_artist; UIButton *_play; NSInteger _target;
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
    NSInteger rate = low ? 30 : max;
    if (rate != _target) DZLog(@"target %ld fps (screen %ld, low power %d)", (long)rate, (long)max, low);
    _target = rate;
    // Also asks the display itself to run at this rate.
    _link.preferredFrameRateRange = CAFrameRateRangeMake(MIN(30, rate), rate, rate);
    if (_ready) [_web evaluateJavaScript:[NSString stringWithFormat:@"setRate(%ld)", (long)rate] completionHandler:nil];
}
- (void)powerChanged { dispatch_async(dispatch_get_main_queue(), ^{ [self applyRate]; }); }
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
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[_art, text,
        [self button:@"backward.fill" size:22 label:@"Previous track" action:@selector(previousTrack)], _play,
        [self button:@"forward.fill" size:22 label:@"Next track" action:@selector(nextTrack)]]];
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
    uint8_t raw[2048]; float p = LatestSamples(raw);
    NSString *s = [[NSData dataWithBytesNoCopy:raw length:sizeof raw freeWhenDone:NO] base64EncodedStringWithOptions:0];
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
    DZLog(@"web: %@", m.body);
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
        InstallShared();
        InstallButtonHook();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            LogHooks();
            if (getenv("DZMILK_BENCH")) [DZMilkButton openIn:UIApplication.sharedApplication.connectedScenes];
        });
    }
}
