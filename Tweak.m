// AirPodsAutoNoise 1.1.0 (optimized rewrite)
//
// Design notes vs. 1.0.0:
//  * No Logos hooks and no UIKit/libc++ link dependency: a constructor plus
//    MediaRemote notifications only, so SpringBoard load cost stays minimal.
//  * MediaRemote is dlopen'ed and every symbol is optional. A missing symbol
//    degrades one feature instead of failing to load the whole tweak.
//  * Events are coalesced and generation-guarded; stale async callbacks can
//    never apply an out-of-date mode.
//  * Now-playing metadata (title/artist/album) is never read or logged. Only
//    rate/duration/elapsed are consulted, and only to avoid mistaking a
//    track transition for a pause.
//  * A manual mode change by the user is respected for a configurable
//    period instead of being fought by the next reconcile.
//  * Listening modes are resolved from the device's own available-modes
//    list (substring match), which also makes Adaptive work on models that
//    report it, without hard-coding a guessed constant string.

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#include <dlfcn.h>
#include <stdarg.h>
#include <stdio.h>
#include <sys/stat.h>
#include <time.h>

static NSString *const kPrefsDomain = @"ayao.airpodsautonoise";
static NSString *const kPrefsChanged = @"ayao.airpodsautonoise/preferences.changed";
static NSString *const kLogPath = @"/var/mobile/Library/Logs/AirPodsAutoNoise.log";

#pragma mark - Preferences

typedef NS_ENUM(NSInteger, AANBehavior) {
    AANBehaviorNone = 0,
    AANBehaviorANC,
    AANBehaviorTransparency,
    AANBehaviorAdaptive,
    AANBehaviorNormal,
};

typedef struct {
    BOOL enabled;
    AANBehavior playBehavior;
    AANBehavior postPauseBehavior;
    AANBehavior connectBehavior;
    NSTimeInterval playDelay;
    NSTimeInterval pauseDelay;
    BOOL respectManualChange;
    NSTimeInterval manualOverrideDuration;
    BOOL debugLogs;
} AANPrefs;

static AANPrefs gPrefs;

static AANBehavior AANBehaviorFromString(NSString *value, AANBehavior fallback) {
    if (![value isKindOfClass:[NSString class]]) return fallback;
    NSString *v = value.lowercaseString;
    if ([v isEqualToString:@"anc"] || [v isEqualToString:@"activenoisecancellation"]) return AANBehaviorANC;
    if ([v isEqualToString:@"transparency"] || [v isEqualToString:@"audiotransparency"]) return AANBehaviorTransparency;
    if ([v isEqualToString:@"adaptive"] || [v isEqualToString:@"automatic"]) return AANBehaviorAdaptive;
    if ([v isEqualToString:@"normal"] || [v isEqualToString:@"off"]) return AANBehaviorNormal;
    if ([v isEqualToString:@"none"]) return AANBehaviorNone;
    return fallback;
}

static id AANPrefValue(NSString *key) {
    CFPropertyListRef value = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                          (__bridge CFStringRef)kPrefsDomain);
    return value ? CFBridgingRelease(value) : nil;
}

static BOOL AANPrefBool(NSString *key, BOOL fallback) {
    id value = AANPrefValue(key);
    return [value respondsToSelector:@selector(boolValue)] ? [value boolValue] : fallback;
}

static NSTimeInterval AANPrefInterval(NSString *key, NSTimeInterval fallback,
                                      NSTimeInterval min, NSTimeInterval max) {
    id value = AANPrefValue(key);
    if (![value respondsToSelector:@selector(doubleValue)]) return fallback;
    NSTimeInterval v = [value doubleValue];
    if (v < min) v = min;
    if (v > max) v = max;
    return v;
}

static void AANLoadPrefs(void) {
    CFPreferencesAppSynchronize((__bridge CFStringRef)kPrefsDomain);
    AANPrefs p;
    p.enabled = AANPrefBool(@"enabled", YES);
    p.playBehavior = AANBehaviorFromString(AANPrefValue(@"playBehavior"), AANBehaviorANC);
    p.postPauseBehavior = AANBehaviorFromString(AANPrefValue(@"postPauseBehavior"),
                                                AANBehaviorTransparency);
    // Backward compatibility with the hidden 1.0.0 preference.
    AANBehavior connectFallback = AANPrefBool(@"autoANCOnConnect", NO)
        ? AANBehaviorANC : AANBehaviorNone;
    p.connectBehavior = AANBehaviorFromString(AANPrefValue(@"connectBehavior"), connectFallback);
    p.playDelay = AANPrefInterval(@"playDelay", 0, 0, 30);
    p.pauseDelay = AANPrefInterval(@"pauseDelay", 0, 0, 120);
    p.respectManualChange = AANPrefBool(@"respectManualChange", YES);
    p.manualOverrideDuration = AANPrefInterval(@"manualOverrideMinutes", 15, 1, 240) * 60.0;
    p.debugLogs = AANPrefBool(@"debugLogs", NO);
    gPrefs = p;
}

#pragma mark - Logging (debug only, size-capped, no media metadata)

static void AANLog(BOOL debugOnly, NSString *format, ...) {
    if (debugOnly && !gPrefs.debugLogs) return;
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    struct stat st;
    if (stat(kLogPath.fileSystemRepresentation, &st) == 0 && st.st_size > 256 * 1024) {
        NSString *old = [kLogPath stringByAppendingString:@".1"];
        remove(old.fileSystemRepresentation);
        rename(kLogPath.fileSystemRepresentation, old.fileSystemRepresentation);
    }
    FILE *fp = fopen(kLogPath.fileSystemRepresentation, "a");
    if (!fp) return;
    char stamp[16];
    time_t now = time(NULL);
    struct tm tmv;
    localtime_r(&now, &tmv);
    strftime(stamp, sizeof(stamp), "%H:%M:%S", &tmv);
    fprintf(fp, "[%s] %s\n", stamp, message.UTF8String);
    fclose(fp);
}

#pragma mark - MediaRemote (all symbols optional)

typedef void (*AANRegisterFn)(dispatch_queue_t);
typedef void (*AANBeginRouteDiscoveryFn)(void);
typedef void (*AANIsPlayingFn)(dispatch_queue_t, void (^)(BOOL));
typedef void (*AANPlaybackStateFn)(dispatch_queue_t, void (^)(unsigned int));
typedef void (*AANNowPlayingInfoFn)(dispatch_queue_t, void (^)(CFDictionaryRef));
typedef CFTypeRef (*AANGetContextFn)(void);
typedef CFArrayRef (*AANCopyDevicesFn)(CFTypeRef);
typedef CFStringRef (*AANCopyDeviceStringFn)(CFTypeRef);
typedef CFArrayRef (*AANCopyModesFn)(CFTypeRef);
typedef BOOL (*AANSetModeFn)(CFTypeRef, CFStringRef, CFErrorRef *);

static AANRegisterFn gRegister;
static AANBeginRouteDiscoveryFn gBeginRouteDiscovery;
static AANIsPlayingFn gGetIsPlaying;
static AANIsPlayingFn gGetAnyIsPlaying;
static AANPlaybackStateFn gGetPlaybackState;
static AANNowPlayingInfoFn gGetNowPlayingInfo;
static AANGetContextFn gGetContext;
static AANCopyDevicesFn gCopyDevices;
static AANCopyDeviceStringFn gCopyName;
static AANCopyDeviceStringFn gCopyModelID;
static AANCopyModesFn gCopyAvailableModes;
static AANCopyDeviceStringFn gCopyCurrentMode;
static AANSetModeFn gSetMode;
static void *gMediaRemoteHandle;
static BOOL gRouteDiscoveryStarted;

static void *AANDLSym(void *handle, const char *name) {
    void *sym = dlsym(handle, name);
    if (!sym) AANLog(YES, @"missing symbol %s", name);
    return sym;
}

// MediaRemote notification/key constants are CFStringRef variables; dlsym
// returns their address. Fall back to the constant's own name, which is the
// literal value for the now-playing notification names.
static NSString *AANConstantString(void *handle, const char *name) {
    CFStringRef *ptr = (CFStringRef *)dlsym(handle, name);
    if (ptr && *ptr) return (__bridge NSString *)*ptr;
    return [NSString stringWithUTF8String:name];
}

static BOOL AANLoadMediaRemote(void) {
    if (gMediaRemoteHandle) return gGetContext && gCopyDevices && gSetMode;
    gMediaRemoteHandle = dlopen(
        "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote",
        RTLD_LAZY | RTLD_LOCAL);
    if (!gMediaRemoteHandle) {
        AANLog(NO, @"dlopen MediaRemote failed: %s", dlerror());
        return NO;
    }
    void *h = gMediaRemoteHandle;
    gRegister = (AANRegisterFn)AANDLSym(h, "MRMediaRemoteRegisterForNowPlayingNotifications");
    gBeginRouteDiscovery = (AANBeginRouteDiscoveryFn)AANDLSym(h, "MRMediaRemoteBeginRouteDiscovery");
    gGetIsPlaying = (AANIsPlayingFn)AANDLSym(h, "MRMediaRemoteGetNowPlayingApplicationIsPlaying");
    gGetAnyIsPlaying = (AANIsPlayingFn)AANDLSym(h, "MRMediaRemoteGetAnyApplicationIsPlaying");
    gGetPlaybackState = (AANPlaybackStateFn)AANDLSym(h, "MRMediaRemoteGetNowPlayingApplicationPlaybackState");
    gGetNowPlayingInfo = (AANNowPlayingInfoFn)AANDLSym(h, "MRMediaRemoteGetNowPlayingInfo");
    gGetContext = (AANGetContextFn)AANDLSym(h, "MRAVOutputContextGetSharedSystemAudioContext");
    gCopyDevices = (AANCopyDevicesFn)AANDLSym(h, "MRAVOutputContextCopyOutputDevices");
    gCopyName = (AANCopyDeviceStringFn)AANDLSym(h, "MRAVOutputDeviceCopyName");
    gCopyModelID = (AANCopyDeviceStringFn)AANDLSym(h, "MRAVOutputDeviceCopyModelID");
    gCopyAvailableModes = (AANCopyModesFn)AANDLSym(h, "MRAVOutputDeviceCopyAvailableBluetoothListeningMode");
    gCopyCurrentMode = (AANCopyDeviceStringFn)AANDLSym(h, "MRAVOutputDeviceCopyCurrentBluetoothListeningMode");
    gSetMode = (AANSetModeFn)AANDLSym(h, "MRAVOutputDeviceSetCurrentBluetoothListeningMode");
    return gGetContext && gCopyDevices && gSetMode;
}

#pragma mark - State

typedef NS_ENUM(NSInteger, AANPlayback) {
    AANPlaybackUnknown = 0,
    AANPlaybackPlaying,
    AANPlaybackStopped,
};

static AANPlayback gPlayback = AANPlaybackUnknown;
static NSUInteger gGeneration;          // invalidates pending async work
static NSString *gDeviceKey;            // name|model of last seen target
static BOOL gDeviceObserved;            // first observation is not a "connect"
static NSString *gLastAppliedMode;      // mode string we last applied/saw desired
static NSString *gLastAppliedDeviceKey;
static NSTimeInterval gLastAppliedAt;
static NSTimeInterval gLastSetAt;
static NSTimeInterval gSuppressUntil;    // after a failed set
static NSTimeInterval gManualOverrideUntil;
static BOOL gStopDeferUsed;             // one track-transition defer per stop

static NSTimeInterval AANNow(void) { return [NSDate date].timeIntervalSince1970; }

static void AANSchedule(NSTimeInterval delay, NSUInteger generation, void (^block)(void)) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation == gGeneration) block();
    });
}

#pragma mark - Target device

@interface AANTarget : NSObject
@property (nonatomic, strong) id device; // opaque MRAVOutputDevice (CF type)
@property (nonatomic, copy) NSString *key;
@property (nonatomic, copy) NSArray<NSString *> *availableModes;
@property (nonatomic, copy) NSString *currentMode;
@end
@implementation AANTarget
@end

static NSString *AANNormalizedMode(NSString *mode) {
    NSString *m = mode.lowercaseString;
    NSString *prefix = @"avoutputdevicebluetoothlisteningmode";
    if ([m hasPrefix:prefix]) m = [m substringFromIndex:prefix.length];
    return m;
}

static NSString *AANResolveMode(NSArray<NSString *> *available, AANBehavior behavior) {
    NSArray<NSString *> *needles;
    switch (behavior) {
        case AANBehaviorANC:
            needles = @[@"activenoisecancellation", @"noisecancellation"]; break;
        case AANBehaviorTransparency:
            needles = @[@"audiotransparency", @"transparency"]; break;
        case AANBehaviorAdaptive:
            needles = @[@"adaptive", @"automatic"]; break;
        case AANBehaviorNormal:
            needles = @[@"normal", @"off"]; break;
        default:
            return nil;
    }
    for (NSString *needle in needles) {
        for (NSString *mode in available) {
            if ([AANNormalizedMode(mode) isEqualToString:needle]) return mode;
        }
    }
    for (NSString *needle in needles) {
        for (NSString *mode in available) {
            if ([AANNormalizedMode(mode) containsString:needle]) return mode;
        }
    }
    return nil;
}

static AANTarget *AANFindTarget(void) {
    if (!gGetContext || !gCopyDevices || !gCopyAvailableModes) return nil;
    AANTarget *fallback = nil;
    @try {
        CFTypeRef context = gGetContext();
        if (!context) return nil;
        NSArray *devices = CFBridgingRelease(gCopyDevices(context));
        for (id device in devices) {
            CFArrayRef modesRef = gCopyAvailableModes((__bridge CFTypeRef)device);
            if (!modesRef) continue;
            NSArray<NSString *> *modes = CFBridgingRelease(modesRef);
            // Capable = reports both ANC and transparency. This excludes
            // speakers, AirPlay targets and plain Bluetooth headphones.
            if (!AANResolveMode(modes, AANBehaviorANC) ||
                !AANResolveMode(modes, AANBehaviorTransparency)) {
                continue;
            }
            NSString *name = gCopyName
                ? CFBridgingRelease(gCopyName((__bridge CFTypeRef)device)) : @"";
            NSString *model = gCopyModelID
                ? CFBridgingRelease(gCopyModelID((__bridge CFTypeRef)device)) : @"";
            AANTarget *target = [AANTarget new];
            target.device = device;
            target.key = [NSString stringWithFormat:@"%@|%@", name ?: @"", model ?: @""];
            target.availableModes = modes;
            target.currentMode = gCopyCurrentMode
                ? CFBridgingRelease(gCopyCurrentMode((__bridge CFTypeRef)device)) : nil;

            NSString *identity = [NSString stringWithFormat:@"%@ %@", name, model].lowercaseString;
            if ([identity containsString:@"airpods"] || [identity containsString:@"beats"]) {
                return target; // preferred class of device; stop searching
            }
            if (!fallback) fallback = target;
        }
    } @catch (NSException *e) {
        AANLog(YES, @"find target exception=%@", e);
        return nil;
    }
    return fallback;
}

#pragma mark - Applying a mode

static void AANApplyBehavior(AANBehavior behavior, AANBehavior adaptiveFallback,
                             NSString *reason, NSUInteger generation, NSUInteger attempt);

static void AANVerifyApplied(NSString *desiredMode, NSString *modeBefore,
                             AANBehavior behavior, AANBehavior adaptiveFallback,
                             NSString *reason, NSUInteger generation, NSUInteger attempt) {
    AANSchedule(0.9, generation, ^{
        if (!gPrefs.enabled) return;
        AANTarget *target = AANFindTarget();
        if (!target || !target.currentMode) return;
        if ([target.currentMode isEqualToString:desiredMode]) {
            AANLog(YES, @"verify ok mode=%@ reason=%@", desiredMode, reason);
            return;
        }
        if (modeBefore && ![target.currentMode isEqualToString:modeBefore]) {
            // Neither the old nor the desired mode: the user (or the system)
            // changed it in between. Do not fight it.
            if (gPrefs.respectManualChange) {
                gManualOverrideUntil = AANNow() + gPrefs.manualOverrideDuration;
                AANLog(YES, @"external change to %@; manual override %.0fs",
                       target.currentMode, gPrefs.manualOverrideDuration);
            }
            return;
        }
        if (attempt < 1) {
            AANLog(YES, @"verify mismatch current=%@ desired=%@; retrying",
                   target.currentMode, desiredMode);
            AANApplyBehavior(behavior, adaptiveFallback, reason, generation, attempt + 1);
        }
    });
}

static void AANApplyBehavior(AANBehavior behavior, AANBehavior adaptiveFallback,
                             NSString *reason, NSUInteger generation, NSUInteger attempt) {
    if (!gPrefs.enabled || behavior == AANBehaviorNone) return;
    if (generation != gGeneration) return;

    AANTarget *target = AANFindTarget();
    if (!target) {
        AANLog(YES, @"no capable target reason=%@", reason);
        return;
    }

    NSString *desired = AANResolveMode(target.availableModes, behavior);
    if (!desired && behavior == AANBehaviorAdaptive && adaptiveFallback != AANBehaviorNone) {
        // Older AirPods have no Adaptive; fall back instead of doing nothing.
        desired = AANResolveMode(target.availableModes, adaptiveFallback);
        AANLog(YES, @"adaptive unavailable; fallback mode=%@", desired);
    }
    if (!desired) {
        AANLog(YES, @"desired behavior %ld unavailable modes=%@",
               (long)behavior, target.availableModes);
        return;
    }

    NSTimeInterval now = AANNow();
    NSString *current = target.currentMode;

    if (current && [current isEqualToString:desired]) {
        gLastAppliedMode = desired;
        gLastAppliedDeviceKey = target.key;
        if (gLastAppliedAt == 0) gLastAppliedAt = now;
        AANLog(YES, @"already %@ reason=%@", desired, reason);
        return;
    }

    if (now < gManualOverrideUntil) {
        AANLog(YES, @"manual override active %.0fs reason=%@",
               gManualOverrideUntil - now, reason);
        return;
    }

    // We previously applied exactly this mode on this device, it settled,
    // and now it is something else with no playback transition in between
    // (a transition clears gLastAppliedMode): the user changed it manually.
    if (gPrefs.respectManualChange && attempt == 0 && current &&
        gLastAppliedMode && [gLastAppliedMode isEqualToString:desired] &&
        [gLastAppliedDeviceKey isEqualToString:target.key] &&
        now - gLastAppliedAt > 4.0) {
        gManualOverrideUntil = now + gPrefs.manualOverrideDuration;
        AANLog(YES, @"manual change detected current=%@; override %.0fs",
               current, gPrefs.manualOverrideDuration);
        NSUInteger gen = gGeneration;
        AANSchedule(gPrefs.manualOverrideDuration + 0.1, gen, ^{
            // Re-apply once the override expires if still relevant.
            if (gPlayback == AANPlaybackPlaying) {
                AANApplyBehavior(gPrefs.playBehavior, AANBehaviorANC,
                                 @"override-expired", gGeneration, 0);
            }
        });
        return;
    }

    if (now < gSuppressUntil) {
        AANLog(YES, @"suppressed after failure %.0fs reason=%@",
               gSuppressUntil - now, reason);
        return;
    }
    if (attempt == 0 && now - gLastSetAt < 1.2) {
        AANLog(YES, @"cooldown reason=%@", reason);
        return;
    }

    BOOL ok = NO;
    CFErrorRef error = NULL;
    @try {
        ok = gSetMode((__bridge CFTypeRef)target.device,
                      (__bridge CFStringRef)desired, &error);
    } @catch (NSException *e) {
        AANLog(NO, @"set %@ exception=%@ reason=%@", desired, e, reason);
    }
    gLastSetAt = now;
    if (ok) {
        gLastAppliedMode = desired;
        gLastAppliedDeviceKey = target.key;
        gLastAppliedAt = now;
        AANLog(YES, @"set %@ ok reason=%@ before=%@", desired, reason, current);
        AANVerifyApplied(desired, current, behavior, adaptiveFallback,
                         reason, generation, attempt);
    } else {
        NSError *nsError = error ? CFBridgingRelease(error) : nil;
        gSuppressUntil = now + 20.0;
        AANLog(NO, @"set %@ failed reason=%@ error=%@", desired, reason, nsError);
    }
    if (error && ok) CFRelease(error);
}

#pragma mark - Playback query (voting, with timeout)

static void AANQueryPlayback(NSUInteger generation,
                             void (^completion)(AANPlayback)) {
    __block NSInteger votesFor = 0, votesAgainst = 0, pending = 0;
    __block BOOL finished = NO;
    void (^finishIfReady)(void) = ^{
        if (finished || pending > 0) return;
        finished = YES;
        AANPlayback result = AANPlaybackUnknown;
        if (votesFor > votesAgainst) result = AANPlaybackPlaying;
        else if (votesAgainst > votesFor) result = AANPlaybackStopped;
        if (generation == gGeneration) completion(result);
    };
    void (^vote)(BOOL) = ^(BOOL playing) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (finished) return;
            if (playing) votesFor++; else votesAgainst++;
            pending--;
            finishIfReady();
        });
    };

    dispatch_queue_t main = dispatch_get_main_queue();
    if (gGetIsPlaying) { pending++; gGetIsPlaying(main, vote); }
    if (gGetAnyIsPlaying) { pending++; gGetAnyIsPlaying(main, vote); }
    if (gGetPlaybackState) {
        pending++;
        gGetPlaybackState(main, ^(unsigned int state) {
            // MPNowPlayingPlaybackState: 1 playing, 2 paused, 3 stopped,
            // 4 interrupted (no vote), 5/6 seeking (counts as playing).
            if (state == 4 || state == 0) {
                dispatch_async(main, ^{
                    if (finished) return;
                    pending--;
                    finishIfReady();
                });
            } else {
                vote(state == 1 || state == 5 || state == 6);
            }
        });
    }
    if (pending == 0) {
        completion(AANPlaybackUnknown);
        return;
    }
    // A callback that never arrives must not stall the state machine.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   main, ^{
        if (finished) return;
        finished = YES;
        AANPlayback result = AANPlaybackUnknown;
        if (votesFor > votesAgainst) result = AANPlaybackPlaying;
        else if (votesAgainst > votesFor) result = AANPlaybackStopped;
        if (generation == gGeneration) completion(result);
    });
}

// Only rate/duration/elapsed are read; never title/artist/album.
static void AANCheckTrackTransition(NSUInteger generation,
                                    void (^completion)(BOOL likelyTransition)) {
    if (!gGetNowPlayingInfo) { completion(NO); return; }
    __block BOOL done = NO;
    gGetNowPlayingInfo(dispatch_get_main_queue(), ^(CFDictionaryRef infoRef) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (done) return;
            done = YES;
            if (generation != gGeneration) return;
            NSDictionary *info = infoRef ? (__bridge NSDictionary *)infoRef : nil;
            if (!info) { completion(NO); return; }
            NSString *rateKey = AANConstantString(gMediaRemoteHandle,
                "kMRMediaRemoteNowPlayingInfoPlaybackRate");
            NSString *durationKey = AANConstantString(gMediaRemoteHandle,
                "kMRMediaRemoteNowPlayingInfoDuration");
            NSString *elapsedKey = AANConstantString(gMediaRemoteHandle,
                "kMRMediaRemoteNowPlayingInfoElapsedTime");
            double rate = [info[rateKey] doubleValue];
            double duration = [info[durationKey] doubleValue];
            double elapsed = [info[elapsedKey] doubleValue];
            BOOL tail = duration > 0 && elapsed > 0 && (duration - elapsed) < 2.5;
            completion(rate > 0.01 || tail);
        });
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (done) return;
        done = YES;
        if (generation == gGeneration) completion(NO);
    });
}

#pragma mark - Reconcile

static void AANHandlePlayback(AANPlayback playback, NSString *reason) {
    if (!gPrefs.enabled || playback == AANPlaybackUnknown) return;
    BOOL transition = (playback != gPlayback);
    gPlayback = playback;
    NSUInteger generation = ++gGeneration;

    if (playback == AANPlaybackPlaying) {
        gStopDeferUsed = NO;
        if (transition) {
            // A new playback session ends any manual override from the last.
            gManualOverrideUntil = 0;
            gLastAppliedMode = nil;
        }
        AANSchedule(gPrefs.playDelay, generation, ^{
            // Re-check: a short preview/notification sound should not flip ANC.
            AANQueryPlayback(generation, ^(AANPlayback now) {
                if (now == AANPlaybackPlaying) {
                    AANApplyBehavior(gPrefs.playBehavior, AANBehaviorANC,
                                     reason, generation, 0);
                }
            });
        });
        return;
    }

    // Stopped/paused: confirm first, so track changes and brief
    // interruptions do not bounce the listening mode.
    if (transition) {
        gManualOverrideUntil = 0;
        gLastAppliedMode = nil;
    }
    // 0.5s is enough to ride out a track-change blip (the re-check and
    // transition check below catch the rest); 1.0.0's longer confirmation
    // made pause -> transparency feel laggy.
    AANSchedule(0.5 + gPrefs.pauseDelay, generation, ^{
        AANQueryPlayback(generation, ^(AANPlayback now) {
            if (now != AANPlaybackStopped) {
                if (now == AANPlaybackPlaying) AANHandlePlayback(now, @"stop-recheck");
                return;
            }
            void (^applyPause)(void) = ^{
                AANApplyBehavior(gPrefs.postPauseBehavior, AANBehaviorTransparency,
                                 reason, generation, 0);
            };
            if (gStopDeferUsed) { applyPause(); return; }
            AANCheckTrackTransition(generation, ^(BOOL likelyTransition) {
                if (!likelyTransition) { applyPause(); return; }
                gStopDeferUsed = YES;
                AANLog(YES, @"deferring pause behavior: likely track transition");
                AANSchedule(1.2, generation, ^{
                    AANQueryPlayback(generation, ^(AANPlayback later) {
                        if (later == AANPlaybackStopped) applyPause();
                        else if (later == AANPlaybackPlaying) {
                            AANHandlePlayback(later, @"transition-resumed");
                        }
                    });
                });
            });
        });
    });
}

static void AANReconcile(NSString *reason) {
    if (!gPrefs.enabled) return;
    NSUInteger generation = gGeneration;
    AANQueryPlayback(generation, ^(AANPlayback playback) {
        if (playback == AANPlaybackUnknown) {
            // Fall back to the last known state rather than doing nothing.
            if (gPlayback == AANPlaybackPlaying) {
                AANApplyBehavior(gPrefs.playBehavior, AANBehaviorANC,
                                 reason, generation, 0);
            }
            return;
        }
        if (playback != gPlayback) {
            AANHandlePlayback(playback, reason);
        } else if (playback == AANPlaybackPlaying) {
            AANApplyBehavior(gPrefs.playBehavior, AANBehaviorANC,
                             reason, generation, 0);
        }
        // Already stopped: pause behavior was applied on the transition;
        // re-applying on every route event would fight manual changes.
    });
}

static void AANHandleRouteChange(NSString *reason) {
    if (!gPrefs.enabled) return;
    AANTarget *target = AANFindTarget();
    NSString *key = target.key;
    BOOL wasObserved = gDeviceObserved;
    NSString *previousKey = gDeviceKey;
    gDeviceObserved = YES;
    gDeviceKey = key;

    if (!key) {
        if (previousKey) {
            AANLog(YES, @"target gone reason=%@", reason);
            gManualOverrideUntil = 0;
            gLastAppliedMode = nil;
            gGeneration++;
        }
        return;
    }
    if (wasObserved && !previousKey) {
        // Fresh connection (not the state we first observed at startup).
        AANLog(YES, @"target connected key=%@ reason=%@", key, reason);
        gManualOverrideUntil = 0;
        gLastAppliedMode = nil;
        if (gPlayback == AANPlaybackPlaying) {
            AANApplyBehavior(gPrefs.playBehavior, AANBehaviorANC,
                             @"connect-playing", gGeneration, 0);
        } else if (gPrefs.connectBehavior != AANBehaviorNone) {
            NSUInteger generation = gGeneration;
            AANSchedule(0.8, generation, ^{
                AANApplyBehavior(gPrefs.connectBehavior, AANBehaviorTransparency,
                                 @"connect", generation, 0);
            });
        }
        return;
    }
    AANReconcile(reason);
}

// Coalesce bursts of notifications into one reconcile.
static void AANScheduleRouteChange(NSString *reason, NSTimeInterval delay) {
    static NSUInteger routeGeneration;
    NSUInteger generation = ++routeGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation == routeGeneration) AANHandleRouteChange(reason);
    });
}

static void AANSchedulePlaybackCheck(NSString *reason) {
    static NSUInteger checkGeneration;
    NSUInteger generation = ++checkGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation != checkGeneration || !gPrefs.enabled) return;
        AANQueryPlayback(gGeneration, ^(AANPlayback playback) {
            if (playback == AANPlaybackUnknown) return;
            if (playback != gPlayback) AANHandlePlayback(playback, reason);
            else if (playback == AANPlaybackPlaying) {
                AANApplyBehavior(gPrefs.playBehavior, AANBehaviorANC,
                                 reason, gGeneration, 0);
            }
        });
    });
}

#pragma mark - Registration

static void AANStartRouteDiscoveryIfNeeded(void) {
    if (gPrefs.enabled && !gRouteDiscoveryStarted && gBeginRouteDiscovery) {
        gRouteDiscoveryStarted = YES;
        gBeginRouteDiscovery();
        AANLog(YES, @"route discovery started");
    }
}

static void AANPrefsChangedCallback(CFNotificationCenterRef center, void *observer,
                                    CFStringRef name, const void *object,
                                    CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        AANLoadPrefs();
        gGeneration++;
        gManualOverrideUntil = 0;
        gLastAppliedMode = nil;
        AANLog(YES, @"prefs enabled=%d play=%ld pause=%ld connect=%ld",
               gPrefs.enabled, (long)gPrefs.playBehavior,
               (long)gPrefs.postPauseBehavior, (long)gPrefs.connectBehavior);
        if (gPrefs.enabled) {
            AANStartRouteDiscoveryIfNeeded();
            AANScheduleRouteChange(@"prefs-changed", 0.2);
        }
    });
}

static void AANDarwinPlaybackCallback(CFNotificationCenterRef center, void *observer,
                                      CFStringRef name, const void *object,
                                      CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        AANSchedulePlaybackCheck(@"darwin-playback");
    });
}

static void AANStart(void) {
    AANLoadPrefs();
    if (!AANLoadMediaRemote()) {
        AANLog(NO, @"MediaRemote unavailable; tweak inactive");
        return;
    }
    AANLog(YES, @"AirPodsAutoNoise 1.1.0 started enabled=%d", gPrefs.enabled);

    if (gRegister) gRegister(dispatch_get_main_queue());

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    NSArray<NSString *> *playbackNames = @[
        AANConstantString(gMediaRemoteHandle,
            "kMRMediaRemoteNowPlayingApplicationIsPlayingDidChangeNotification"),
        AANConstantString(gMediaRemoteHandle,
            "kMRMediaRemoteNowPlayingApplicationPlaybackStateDidChangeNotification"),
    ];
    for (NSString *name in playbackNames) {
        [center addObserverForName:name object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
            AANSchedulePlaybackCheck(@"now-playing");
        }];
    }
    NSArray<NSString *> *routeNames = @[
        AANConstantString(gMediaRemoteHandle,
            "kMRMediaRemoteRouteStatusDidChangeNotification"),
        AANConstantString(gMediaRemoteHandle,
            "kMRMediaRemotePickableRoutesDidChangeNotification"),
    ];
    for (NSString *name in routeNames) {
        [center addObserverForName:name object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
            AANScheduleRouteChange(@"route", 0.35);
        }];
    }

    CFNotificationCenterRef darwin = CFNotificationCenterGetDarwinNotifyCenter();
    CFNotificationCenterAddObserver(darwin, NULL, AANPrefsChangedCallback,
                                    (__bridge CFStringRef)kPrefsChanged,
                                    NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    for (NSString *constant in @[@"kMRNowPlayingAppIsPlayingDidChangeDistributedNotificationName",
                                 @"kMRNowPlayingActivePlayersIsPlayingDidChangeDistributedNotificationName"]) {
        CFStringRef *ptr = (CFStringRef *)dlsym(gMediaRemoteHandle, constant.UTF8String);
        if (ptr && *ptr) {
            CFNotificationCenterAddObserver(darwin, NULL, AANDarwinPlaybackCallback,
                                            *ptr, NULL,
                                            CFNotificationSuspensionBehaviorDeliverImmediately);
        }
    }

    AANStartRouteDiscoveryIfNeeded();
    AANScheduleRouteChange(@"startup", 0.2);
    // A couple of early retries only, in case SpringBoard/MediaRemote were
    // not ready; after that everything is event-driven (1.0.0 polled at
    // 1.5/5/10/20s regardless).
    for (NSNumber *delay in @[@3.0, @8.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (gPrefs.enabled && (!gDeviceKey || gPlayback == AANPlaybackUnknown)) {
                AANScheduleRouteChange(@"startup-retry", 0);
            }
        });
    }
}

__attribute__((constructor))
static void AANInit(void) {
    // Let SpringBoard finish launching before touching MediaRemote.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool { AANStart(); }
    });
}
