// DZMilk for Apple TV: MilkDrop (Butterchurn) visuals for Deezer's own player.
// Hold Play/Pause on the remote to open. Audio is only read into a short in-memory
// ring buffer for drawing; nothing is saved.
#import "../DZShared.h"
#import "DZRender.h"
#import <Metal/Metal.h>

static BOOL gResume;   // the opening press paused a playing song; start it again

static NSString *CachePath(NSString *name) {
    return [NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:name];
}
// The TV's own resolution on an A15 or newer, 1080p on older models.
static int RenderWidth(void) {
    const char *forced = getenv("DZMILK_WIDTH");
    if (forced) return atoi(forced);
    BOOL fast = [MTLCreateSystemDefaultDevice() supportsFamily:MTLGPUFamilyApple8];
    return fast ? MAX(1920, MIN(3840, (int)UIScreen.mainScreen.nativeBounds.size.width)) : 1920;
}
static UIVisualEffectView *Panel(CGFloat radius) {
    UIVisualEffectView *p = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleDark]];
    p.layer.cornerRadius = radius; p.clipsToBounds = YES;
    p.translatesAutoresizingMaskIntoConstraints = NO;
    return p;
}
static void Pin(UIView *v, UIView *to, CGFloat x, CGFloat y) {
    v.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [v.leadingAnchor constraintEqualToAnchor:to.leadingAnchor constant:x], [v.trailingAnchor constraintEqualToAnchor:to.trailingAnchor constant:-x],
        [v.topAnchor constraintEqualToAnchor:to.topAnchor constant:y], [v.bottomAnchor constraintEqualToAnchor:to.bottomAnchor constant:-y]]];
}
static UIVisualEffectView *HintPanel(NSString *text) {
    UILabel *l = [UILabel new];
    l.text = text; l.font = [UIFont systemFontOfSize:27 weight:UIFontWeightMedium]; l.textColor = UIColor.whiteColor;
    UIVisualEffectView *p = Panel(22);
    [p.contentView addSubview:l]; Pin(l, p.contentView, 30, 18);
    return p;
}

#pragma mark - Visualizer screen

// Holds the remote's focus while the controls are hidden, so its presses reach the screen.
@interface DZMilkCatcher : UIView
@property (nonatomic) BOOL active;
@end
@implementation DZMilkCatcher
- (BOOL)canBecomeFocused { return self.active; }
@end

@interface DZMilkTVController : UIViewController
@end
@implementation DZMilkTVController {
    DZRenderView *_render; DZMilkCatcher *_catcher; UIView *_bar, *_hint; UIImageView *_art; UILabel *_song, *_artist;
    UIButton *_play, *_moon; BOOL _dim; NSArray<UIButton *> *_buttons; NSTimer *_timer; NSString *_track; CFTimeInterval _hideAt; BOOL _focusBar;
}

- (UIButton *)button:(NSString *)symbol label:(NSString *)label action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    b.accessibilityLabel = label;
    [b addTarget:self action:action forControlEvents:UIControlEventPrimaryActionTriggered];
    [b.widthAnchor constraintEqualToConstant:100].active = YES;
    [b.heightAnchor constraintEqualToConstant:76].active = YES;
    return b;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    NSBundle *files = [NSBundle bundleWithURL:[NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"DZMilk.bundle" isDirectory:YES]];
    int w = RenderWidth();
    _render = [[DZRenderView alloc] initWithFrame:self.view.bounds bundle:files size:CGSizeMake(w, w * 9 / 16)];
    _render.onLog = ^(NSString *m) { DZLog(@"%@", m); };
    _render.onSamples = ^(uint8_t samples[2048]) { LatestSamples(samples); };
    [self.view addSubview:_render];
    _catcher = [[DZMilkCatcher alloc] initWithFrame:self.view.bounds];
    _catcher.active = YES;
    [self.view addSubview:_catcher];
    for (NSNumber *d in @[@(UISwipeGestureRecognizerDirectionLeft), @(UISwipeGestureRecognizerDirectionRight)]) {
        UISwipeGestureRecognizer *s = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(swipe:)];
        s.direction = d.unsignedIntegerValue;
        [_catcher addGestureRecognizer:s];
    }
    [self buildBar];
    _hint = HintPanel(@"◀ ▶  Change visual      Press  Controls      Back  Close");
    [self.view addSubview:_hint];
    [NSLayoutConstraint activateConstraints:@[
        [_hint.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_hint.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:-60]]];
    [self applyDim];
}
- (void)buildBar {
    _art = [UIImageView new];
    _art.contentMode = UIViewContentModeScaleAspectFill; _art.clipsToBounds = YES; _art.layer.cornerRadius = 12;
    _art.backgroundColor = [UIColor colorWithWhite:1 alpha:0.12];
    [_art.widthAnchor constraintEqualToConstant:110].active = YES;
    [_art.heightAnchor constraintEqualToConstant:110].active = YES;
    _song = [UILabel new]; _song.font = [UIFont systemFontOfSize:34 weight:UIFontWeightSemibold]; _song.textColor = UIColor.whiteColor;
    _artist = [UILabel new]; _artist.font = [UIFont systemFontOfSize:27]; _artist.textColor = [UIColor colorWithWhite:1 alpha:0.75];
    UIStackView *text = [[UIStackView alloc] initWithArrangedSubviews:@[_song, _artist]];
    text.axis = UILayoutConstraintAxisVertical; text.spacing = 4;
    [text setContentHuggingPriority:1 forAxis:UILayoutConstraintAxisHorizontal];
    for (UILabel *l in @[_song, _artist]) [l setContentCompressionResistancePriority:1 forAxis:UILayoutConstraintAxisHorizontal];
    _play = [self button:@"pause.fill" label:@"Play or pause" action:@selector(playPause)];
    _buttons = @[[self button:@"backward.fill" label:@"Previous track" action:@selector(previousTrack)], _play,
                 [self button:@"forward.fill" label:@"Next track" action:@selector(nextTrack)],
                 _moon = [self button:@"moon" label:@"Dim the picture" action:@selector(toggleDim)]];
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:[@[_art, text] arrayByAddingObjectsFromArray:_buttons]];
    row.alignment = UIStackViewAlignmentCenter; row.spacing = 24;
    UIVisualEffectView *bar = Panel(32);
    [bar.contentView addSubview:row]; Pin(row, bar.contentView, 28, 24);
    _bar = bar; _bar.alpha = 0;
    [self.view addSubview:_bar];
    for (UIButton *b in _buttons) b.enabled = NO;
    [NSLayoutConstraint activateConstraints:@[
        [_bar.widthAnchor constraintEqualToConstant:1160],
        [_bar.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [_bar.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor constant:-60]]];
}
- (NSArray<id<UIFocusEnvironment>> *)preferredFocusEnvironments { return @[_focusBar ? _play : _catcher]; }

// The bar takes the focus when opened with a press, but not when it only announces a song.
- (void)showBarWithFocus:(BOOL)focus {
    _hideAt = CACurrentMediaTime() + (focus ? 8 : 5);
    [self hideHint];
    if (focus && !_focusBar) {
        _focusBar = YES; _catcher.active = NO;
        for (UIButton *b in _buttons) b.enabled = YES;
        [self setNeedsFocusUpdate]; [self updateFocusIfNeeded];
    }
    [UIView animateWithDuration:0.2 animations:^{ self->_bar.alpha = self->_dim ? 0.6 : 1; }];
}
- (void)hideBar {
    _hideAt = 0; _catcher.active = YES; _focusBar = NO;
    [self setNeedsFocusUpdate]; [self updateFocusIfNeeded];
    for (UIButton *b in _buttons) b.enabled = NO;
    [UIView animateWithDuration:0.3 animations:^{ self->_bar.alpha = 0; }];
}
// Dim mode: about an eighth of the light, for background use and OLED screens. Remembered between launches.
- (void)applyDim {
    _dim = [NSUserDefaults.standardUserDefaults boolForKey:@"DZMilkDim"];
    [_moon setImage:[UIImage systemImageNamed:_dim ? @"moon.fill" : @"moon"] forState:UIControlStateNormal];
    [_render evaluate:_dim ? @"setDim(true)" : @"setDim(false)"];
    _moon.accessibilityValue = _dim ? @"On" : @"Off";
    [UIView animateWithDuration:0.5 animations:^{   // fades into the black background
        self->_render.alpha = self->_dim ? 0.4 : 1;
        self->_hint.alpha = self->_hint.alpha > 0 ? (self->_dim ? 0.5 : 1) : 0;
        if (self->_hideAt) self->_bar.alpha = self->_dim ? 0.6 : 1;
    }];
}
- (void)toggleDim {
    [NSUserDefaults.standardUserDefaults setBool:!_dim forKey:@"DZMilkDim"];
    _hideAt = CACurrentMediaTime() + 8;
    [self applyDim];
    DZLog(@"dim mode %@", _dim ? @"on" : @"off");
}
- (void)thermalChanged {
    NSInteger state = NSProcessInfo.processInfo.thermalState;
    DZLog(@"thermal state %ld", (long)state);
    [_render evaluate:[NSString stringWithFormat:@"setHeat(%ld)", (long)state]];
}
- (void)hideHint { [UIView animateWithDuration:0.4 animations:^{ self->_hint.alpha = 0; }]; }
- (void)didUpdateFocusInContext:(UIFocusUpdateContext *)c withAnimationCoordinator:(UIFocusAnimationCoordinator *)a {
    [super didUpdateFocusInContext:c withAnimationCoordinator:a];
    if (_focusBar) _hideAt = CACurrentMediaTime() + 8;   // still in use
}

- (void)refreshTrack {
    NSDictionary *info = MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo;
    NSString *title = info[MPMediaItemPropertyTitle] ?: @"Nothing playing", *artist = info[MPMediaItemPropertyArtist] ?: @"";
    NSString *track = [NSString stringWithFormat:@"%@\n%@", title, artist];
    if (![track isEqualToString:_track]) {
        BOOL first = _track == nil;
        _track = track; _song.text = title; _artist.text = artist; _art.image = nil;
        if (!first && !_dim) [self showBarWithFocus:NO];   // announce the new song, unless kept in the background
    }
    if (!_art.image) _art.image = [(MPMediaItemArtwork *)info[MPMediaItemPropertyArtwork] imageWithSize:CGSizeMake(220, 220)];
    BOOL playing = IsPlaying();
    [_play setImage:[UIImage systemImageNamed:playing ? @"pause.fill" : @"play.fill"] forState:UIControlStateNormal];
    UIApplication.sharedApplication.idleTimerDisabled = playing;   // let the TV sleep when paused
    if (_hideAt && CACurrentMediaTime() > _hideAt) [self hideBar];
}
- (void)playPause {
    gResume = NO;   // from here on the user decides
    MPRemoteCommandCenter *c = MPRemoteCommandCenter.sharedCommandCenter;
    BOOL playing = IsPlaying();
    if (_hideAt) _hideAt = CACurrentMediaTime() + 8;
    if (!Send(playing ? c.pauseCommand : c.playCommand, playing ? @"pause" : @"play") && !Send(c.togglePlayPauseCommand, @"toggle"))
        DZLog(@"no play/pause handler");
}
- (void)nextTrack { _hideAt = CACurrentMediaTime() + 8; if (!Send(MPRemoteCommandCenter.sharedCommandCenter.nextTrackCommand, @"next")) DZLog(@"no next handler"); }
- (void)previousTrack { _hideAt = CACurrentMediaTime() + 8; if (!Send(MPRemoteCommandCenter.sharedCommandCenter.previousTrackCommand, @"previous")) DZLog(@"no previous handler"); }

- (void)swipe:(UISwipeGestureRecognizer *)g {
    [self hideHint];
    [_render evaluate:g.direction == UISwipeGestureRecognizerDirectionLeft ? @"next()" : @"prev()"];
}
- (BOOL)handle:(UIPressType)type {
    switch (type) {
        case UIPressTypeMenu:
            if (_focusBar) [self hideBar]; else [self dismissViewControllerAnimated:YES completion:nil];
            return YES;
        case UIPressTypePlayPause: [self playPause]; return YES;
        case UIPressTypeSelect: if (_focusBar) return NO; [self refreshTrack]; [self showBarWithFocus:YES]; return YES;
        case UIPressTypeLeftArrow: if (_focusBar) return NO; [self hideHint]; [_render evaluate:@"prev()"]; return YES;
        case UIPressTypeRightArrow: if (_focusBar) return NO; [self hideHint]; [_render evaluate:@"next()"]; return YES;
        default: return NO;
    }
}
// Act on release, and swallow every phase of a press handled here so Deezer does not react too.
- (BOOL)handles:(UIPressType)t {
    return t == UIPressTypeMenu || t == UIPressTypePlayPause || (!_focusBar && (t == UIPressTypeSelect || t == UIPressTypeLeftArrow || t == UIPressTypeRightArrow));
}
- (void)pressesBegan:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { if (![self handles:p.anyObject.type]) [super pressesBegan:p withEvent:e]; }
- (void)pressesCancelled:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { if (![self handles:p.anyObject.type]) [super pressesCancelled:p withEvent:e]; }
- (void)pressesEnded:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { if (![self handle:p.anyObject.type]) [super pressesEnded:p withEvent:e]; }

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [_render start];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(thermalChanged) name:NSProcessInfoThermalStateDidChangeNotification object:nil];
    [self thermalChanged];
    [_render evaluate:_dim ? @"setDim(true)" : @"setDim(false)"];
    const char *setup = getenv("DZMILK_JS");
    if (setup) [_render evaluate:@(setup)];
    __weak typeof(self) weak = self;
    _timer = [NSTimer scheduledTimerWithTimeInterval:0.33 repeats:YES block:^(NSTimer *t) { [weak refreshTrack]; }];
    if (getenv("DZMILK_BENCH")) [NSTimer scheduledTimerWithTimeInterval:30 repeats:YES block:^(NSTimer *t) {
        DZLog(@"thermal state %ld", (long)NSProcessInfo.processInfo.thermalState);
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [weak hideHint]; });
    if (getenv("DZMILK_SHOTS")) {
        __block int n = 0;
        [NSTimer scheduledTimerWithTimeInterval:atof(getenv("DZMILK_SHOTS")) repeats:YES block:^(NSTimer *t) {
            typeof(self) me = weak; if (!me || n >= 12) { [t invalidate]; return; }
            [me->_render saveFrameTo:CachePath([NSString stringWithFormat:@"dzshot%d.png", n++])];
        }];
    }
    DZLog(@"visualizer opened, thermal state %ld", (long)NSProcessInfo.processInfo.thermalState);
}
- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [_timer invalidate]; _timer = nil;
    [NSNotificationCenter.defaultCenter removeObserver:self name:NSProcessInfoThermalStateDidChangeNotification object:nil];
    UIApplication.sharedApplication.idleTimerDisabled = NO;
    [_render stop];
    DZLog(@"visualizer closed");
}
@end

#pragma mark - Opening it

static UIWindow *KeyWindow(void) {
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if ([s isKindOfClass:UIWindowScene.class] && ((UIWindowScene *)s).keyWindow) return ((UIWindowScene *)s).keyWindow;
    return nil;
}
static void OpenVisualizer(void) {
    UIViewController *top = KeyWindow().rootViewController;
    while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) top = top.presentedViewController;
    if (!top || [top isKindOfClass:DZMilkTVController.class]) return;
    DZMilkTVController *v = [DZMilkTVController new];
    v.modalPresentationStyle = UIModalPresentationOverFullScreen;
    v.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [top presentViewController:v animated:YES completion:nil];
}

@interface DZMilkOpener : NSObject <UIGestureRecognizerDelegate>
@end
@implementation DZMilkOpener { BOOL _wasPlaying; }
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceivePress:(UIPress *)press { _wasPlaying = IsPlaying(); return YES; }
- (void)held:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    DZLog(@"play/pause held, was playing %d, now %d", _wasPlaying, IsPlaying());
    gResume = _wasPlaying;
    OpenVisualizer();
    [self resume:10];
}
// Deezer also sees the press and pauses, either when it starts or when it ends.
- (void)resume:(int)tries {
    if (!gResume || !tries) { gResume = NO; return; }
    if (!IsPlaying()) { gResume = NO; DZLog(@"resuming the song"); Send(MPRemoteCommandCenter.sharedCommandCenter.playCommand, @"play"); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [self resume:tries - 1]; });
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)b { return NO; }
- (void)watch:(UIWindow *)w {
    static const void *kDone = &kDone;
    if (!w || objc_getAssociatedObject(w, kDone)) return;
    UILongPressGestureRecognizer *g = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(held:)];
    g.allowedPressTypes = @[@(UIPressTypePlayPause)]; g.minimumPressDuration = 0.6; g.delegate = self;
    [w addGestureRecognizer:g];
    objc_setAssociatedObject(w, kDone, @YES, OBJC_ASSOCIATION_RETAIN);
    DZLog(@"watching %@", w.class);
}
// Shown when music starts, for the first few launches only.
- (void)hint {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSInteger seen = [d integerForKey:@"DZMilkHints"];
    UIWindow *w = KeyWindow();
    if (seen >= 3 || !w) return;
    [d setInteger:seen + 1 forKey:@"DZMilkHints"];
    UIView *p = HintPanel(@"Hold Play/Pause for MilkDrop visuals");
    p.alpha = 0; p.userInteractionEnabled = NO;
    [w addSubview:p];
    [NSLayoutConstraint activateConstraints:@[[p.centerXAnchor constraintEqualToAnchor:w.centerXAnchor], [p.topAnchor constraintEqualToAnchor:w.topAnchor constant:50]]];
    [UIView animateWithDuration:0.4 animations:^{ p.alpha = 1; }];
    [UIView animateWithDuration:0.4 delay:7 options:0 animations:^{ p.alpha = 0; } completion:^(BOOL f) { [p removeFromSuperview]; }];
}
@end

__attribute__((constructor)) static void DZMilkTVInit(void) {
    @autoreleasepool {
        InstallShared();
        static DZMilkOpener *opener; opener = [DZMilkOpener new];
        [NSNotificationCenter.defaultCenter addObserverForName:UIWindowDidBecomeKeyNotification object:nil queue:nil
                                                    usingBlock:^(NSNotification *n) { [opener watch:n.object]; }];
        __block int ticks = 0;
        [NSTimer scheduledTimerWithTimeInterval:2 repeats:YES block:^(NSTimer *t) {
            [opener watch:KeyWindow()];
            if (++ticks == 4) { LogHooks(); if (getenv("DZMILK_BENCH")) OpenVisualizer(); }
            if (atomic_load(&gActive) && ticks > 4) { [opener hint]; [t invalidate]; }
        }];
    }
}
