// Shared by the iPhone and Apple TV tweaks: log, re-signing fixes, audio tap, playback commands.
#import <UIKit/UIKit.h>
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

// The Apple TV app stops at launch if its bundle ID differs from the one in deezer.plist,
// which is always the case after re-signing. Report the current ID instead.
typedef id __attribute__((ns_returns_retained)) (*InitWithFile)(__attribute__((ns_consumed)) id, SEL, NSString *);
static InitWithFile gInitWithFile;
static id __attribute__((ns_returns_retained)) InitDictionary(__attribute__((ns_consumed)) id me, SEL sel, NSString *path) {
    NSDictionary *d = gInitWithFile(me, sel, path);
    if (![path.lastPathComponent isEqualToString:@"deezer.plist"] || !d[@"BUNDLE_ID"]) return d;
    NSMutableDictionary *m = [d mutableCopy];
    m[@"BUNDLE_ID"] = NSBundle.mainBundle.bundleIdentifier;
    return m;
}
static void InstallBundleIDFix(void) {
    Class c = object_getClass([NSDictionary alloc]);
    SEL sel = @selector(initWithContentsOfFile:);
    Method m = class_getInstanceMethod(c, sel);
    if (!m) return;
    gInitWithFile = (InitWithFile)method_getImplementation(m);
    if (!class_addMethod(c, sel, (IMP)InitDictionary, method_getTypeEncoding(m))) method_setImplementation(m, (IMP)InitDictionary);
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

// Latest 1024 frames as unsigned bytes, left then right. Returns the peak level.
static float LatestSamples(uint8_t out[2048]) {
    float peak = 0;
    uint64_t w = atomic_load_explicit(&gWrite, memory_order_acquire);
    BOOL fresh = w >= 1024 && mach_absolute_time() - atomic_load(&gLastSound) < gQuarterSecond;
    for (int i = 0; i < 1024; i++) {
        float l = 0, r = 0;
        if (fresh) { uint64_t k = (w - 1024 + i) & (RING - 1); l = gL[k]; r = gR[k]; }
        peak = MAX(peak, MAX(fabsf(l), fabsf(r)));
        out[i] = (uint8_t)(128 + MAX(-1, MIN(1, l)) * 127);
        out[1024 + i] = (uint8_t)(128 + MAX(-1, MIN(1, r)) * 127);
    }
    return peak;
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

#pragma mark - Startup

static void InstallShared(void) {
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    gQuarterSecond = 250000000ull * tb.denom / tb.numer;
    InstallAppGroupFallback();
    InstallSiriStubs();
    InstallBundleIDFix();
    InstallCommandHooks();
    InstallAudioHook();
    DZLog(@"loaded in %@", NSBundle.mainBundle.bundleIdentifier);
}

static void LogHooks(void) {
    DZLog(@"keychain calls redirected: %d", atomic_load(&gKeychainCalls));
    MPRemoteCommandCenter *c = MPRemoteCommandCenter.sharedCommandCenter;
    DZLog(@"handlers: play %lu, pause %lu, toggle %lu, next %lu, previous %lu", (unsigned long)HandlersFor(c.playCommand).count,
          (unsigned long)HandlersFor(c.pauseCommand).count, (unsigned long)HandlersFor(c.togglePlayPauseCommand).count,
          (unsigned long)HandlersFor(c.nextTrackCommand).count, (unsigned long)HandlersFor(c.previousTrackCommand).count);
}
