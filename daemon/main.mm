//
//  ndivcamrecv — NDI receiver daemon.
//
//  Runs as a standalone arm64 process (launchd LaunchDaemon) because the NDI SDK
//  static library only ships an arm64 slice, while SpringBoard/mediaserverd on
//  arm64e devices cannot load arm64 images at all.
//
//  Responsibilities:
//    * read the shared preferences written by the SpringBoard panel;
//    * discover NDI sources on request and publish the result as a plist;
//    * receive the selected stream and publish frames into the shared memory
//      bridge consumed by the mediaserverd tweak.
//

#import <Foundation/Foundation.h>
#import <CoreImage/CoreImage.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <Accelerate/Accelerate.h>
#import <QuartzCore/QuartzCore.h>


// iOS 15 compatibility: objc_claimAutoreleasedReturnValue was introduced in iOS 16.
// The compiler emits it for ARC-returned values; on iOS 15 it is absent from libobjc.
// ---- iOS 15 ARC runtime shims ----
// Newer clang emits these entry points; on iOS 15 some of them are missing
// from libobjc.A.dylib (e.g. objc_claimAutoreleasedReturnValue, objc_release_xN).
extern "C" void objc_release(id obj);
extern "C" id   objc_retain(id obj);
extern "C" id objc_claimAutoreleasedReturnValue(id obj) {
    if (!obj) return nil;
    return objc_retain(obj);
}
extern "C" void objc_release_x8(id o)  { objc_release(o); }
extern "C" void objc_release_x9(id o)  { objc_release(o); }
extern "C" void objc_release_x19(id o) { objc_release(o); }
extern "C" void objc_release_x20(id o) { objc_release(o); }
extern "C" void objc_release_x21(id o) { objc_release(o); }
extern "C" void objc_release_x22(id o) { objc_release(o); }
extern "C" void objc_release_x23(id o) { objc_release(o); }

#include <math.h>
#include <sys/stat.h>
#include <unistd.h>
#include <notify.h>

#import "NDIVCam.h"
#include "Processing.NDI.Lib.h"

#pragma mark - NDI helpers

static BOOL NDIVNDIInit(void) {
    static dispatch_once_t once;
    static BOOL ready = NO;
    dispatch_once(&once, ^{
        ready = NDIlib_initialize();
        NDIVTrace(@"NDI initialize=%d version=%s supported_cpu=%d",
                  ready, ready ? NDIlib_version() : "-", ready ? NDIlib_is_supported_CPU() : 0);
    });
    return ready;
}

// The finder is created once, as soon as NDI is initialized, and lives for the whole
// lifetime of the daemon. A finder needs a couple of seconds of background mDNS work
// before it knows about the sources on the network; creating it on demand inside a
// search request and querying it a moment later (see NDIlib_find_wait_for_sources
// below) is what made the first "Search Network" tap come back empty.
static NDIlib_find_instance_t g_finder = NULL;
static dispatch_queue_t g_finderQueue = NULL;
// Kept alive for the lifetime of the finder: NDIlib_find_create_t only stores the
// pointer, it does not copy the string.
static char g_extraIPs[512] = {0};

static dispatch_queue_t NDIVFinderQueue(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_finderQueue = dispatch_queue_create("com.ndivcam.finder", DISPATCH_QUEUE_SERIAL);
    });
    return g_finderQueue;
}

static void NDIVNDICreateFinderLocked(NSString *extraIPs) {
    if (g_finder) {
        NDIlib_find_destroy(g_finder);
        g_finder = NULL;
    }

    strlcpy(g_extraIPs, extraIPs.UTF8String ?: "", sizeof(g_extraIPs));

    NDIlib_find_create_t settings = {};
    settings.show_local_sources = true;
    settings.p_groups = NULL;
    // A Personal Hotspot isolates its clients, so mDNS never reaches us. Passing the
    // sender IP(s) explicitly makes NDI query that host directly instead of
    // discovering it, which is the only way to find a source in that setup.
    settings.p_extra_ips = g_extraIPs[0] ? g_extraIPs : NULL;

    g_finder = NDIlib_find_create_v2(&settings);
    NDIVTrace(@"NDI finder created: %s extra_ips='%s'",
              g_finder ? "ok" : "failed", g_extraIPs[0] ? g_extraIPs : "<none>");
}

/// Creates the finder on first use. Runs on the finder queue, so it is safe to
/// call from both the global bootstrap and a search.
static void NDIVNDIEnsureFinder(void) {
    dispatch_sync(NDIVFinderQueue(), ^{
        if (!g_finder) {
            NDIVNDICreateFinderLocked(@"");
        }
    });
}

// NDIlib_find_wait_for_sources() only blocks until the *number* of sources changes, so it
// returns immediately (or after the whole timeout) while a freshly created finder still
// reports zero sources. Poll on a short slice instead and stop as soon as anything shows up.
//
// Body runs on the finder queue only; callers must NOT already hold it (dispatch_sync
// on a serial queue from inside itself deadlocks the daemon).
static NSArray<NSDictionary *> *NDIVNDIFindLocked(uint32_t timeoutMs) {
    if (!g_finder) {
        return @[];
    }

    const uint32_t sliceMs = 250;
    uint32_t waited = 0;
    for (;;) {
        uint32_t count = 0;
        NDIlib_find_get_current_sources(g_finder, &count);
        if (count > 0 || waited >= timeoutMs) {
            break;
        }
        NDIlib_find_wait_for_sources(g_finder, sliceMs);
        waited += sliceMs;
    }

    uint32_t count = 0;
    const NDIlib_source_t *sources = NDIlib_find_get_current_sources(g_finder, &count);
    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];
    for (uint32_t i = 0; i < count; i++) {
        NSString *name = sources[i].p_ndi_name ? @(sources[i].p_ndi_name) : @"";
        NSString *url = sources[i].p_url_address ? @(sources[i].p_url_address) : @"";
        if (name.length == 0 && url.length == 0) {
            continue;
        }
        [result addObject:@{ @"name": name, @"url": url }];
    }
    NDIVTrace(@"find: %u source(s) reported after %ums", count,
              waited > timeoutMs ? timeoutMs : waited);
    return result;
}

/// Drops the current finder and builds a new one, optionally with manual IPs.
/// Called whenever the extraIPs preference changes and before every fresh search.
static void NDIVNDIRebuildFinder(NSString *extraIPs) {
    dispatch_sync(NDIVFinderQueue(), ^{
        NDIVNDICreateFinderLocked(extraIPs ?: @"");
    });
}

static NSArray<NSDictionary *> *NDIVNDIFind(uint32_t timeoutMs) {
    if (!NDIVNDIInit()) {
        return @[];
    }
    __block NSArray<NSDictionary *> *result = @[];
    dispatch_sync(NDIVFinderQueue(), ^{
        if (!g_finder) {
            NDIVNDICreateFinderLocked(@"");
        }
        result = NDIVNDIFindLocked(timeoutMs);
    });
    return result;
}

#pragma mark - Daemon

@interface NDIVDaemon : NSObject
- (void)run;
@end

@implementation NDIVDaemon {
    NDIVBridge *_bridge;
    BOOL _enabled;
    BOOL _mirror;
    NSString *_sourceName;
    NSString *_sourceURL;
    NSString *_extraIPs;
    int64_t _searchSeq;
    time_t _prefsMtime;

    NSThread *_captureThread;
    dispatch_semaphore_t _captureStopped;
    BOOL _running;
    NSString *_lastMessage;

    NSTimeInterval _lastPreviewSave;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _bridge = [NDIVBridge shared];
        _sourceName = @"";
        _sourceURL = @"";
        _extraIPs = @"";
        _searchSeq = -1;
        _prefsMtime = 0;
        _lastPreviewSave = 0;
    }
    return self;
}

- (void)dealloc {
    [self stopReceiver];
}

- (void)run {
    NDIVEnsureStateDir();
    chmod(NDIVStateDir, 0777);
    NDIVTrace(@"daemon started (pid %d), state dir %s", (int)getpid(), NDIVStateDir);

    [self startPreferencesObserver];

    if (![_bridge createOrAttach]) {
        NDIVTrace(@"frame bridge unavailable");
    } else {
        NDIVTrace(@"frame bridge ready (%@)", _bridge.transportDescription);
    }
    if (!NDIVNDIInit()) {
        NDIVTrace(@"NDI init failed, receiver disabled");
    } else {
        // Warm the finder up right away so that the first "Search Network" tap does not
        // pay for the initial mDNS discovery.
        NDIVNDIEnsureFinder();
    }

    [self reloadFromPreferences];
    // Adopt the current searchSeq without searching, so a daemon restart does not
    // replay the last request the user made before it died.
    _searchSeq = [[NSDictionary dictionaryWithContentsOfFile:NDIVPreferencesPath()][@NDIVKeySearchSeq] longLongValue];
    [self applyState];

    while (YES) {
        @autoreleasepool {
            [self tick];
            usleep(300 * 1000);
        }
    }
}

/// Darwin notifications make the daemon react instantly to a settings change.
/// They are not reliable on their own (a post issued before the daemon registers,
/// or one lost to a sandbox transition, is dropped silently), so tick also checks
/// the plist mtime and reloads when it changed.
- (void)startPreferencesObserver {
    int token = 0;
    uint32_t status = notify_register_dispatch(NDIVNotifyPrefs,
                                               &token,
                                               dispatch_get_main_queue(),
                                               ^(int t) {
        (void)t;
        [self reloadPreferencesIfChanged];
    });
    if (status != NOTIFY_STATUS_OK) {
        NDIVTrace(@"notify_register_dispatch(%s) failed: %u", NDIVNotifyPrefs, status);
    }
}

- (void)tick {
    // Cheap stat() so an edited plist is picked up even if no notification arrived.
    [self reloadPreferencesIfChanged];

    NSDictionary *preferences = [NSDictionary dictionaryWithContentsOfFile:NDIVPreferencesPath()];
    if (!preferences) {
        return;
    }

    BOOL enabled = [preferences[@NDIVKeyEnabled] boolValue];
    BOOL mirror = [preferences[@NDIVKeyMirror] boolValue];
    NSString *name = preferences[@NDIVKeySourceName] ?: @"";
    NSString *url = preferences[@NDIVKeySourceURL] ?: @"";
    NSString *extraIPs = preferences[@NDIVKeyExtraIPs] ?: @"";
    int64_t searchSeq = [preferences[@NDIVKeySearchSeq] longLongValue];

    BOOL stateChanged = (enabled != _enabled) || (mirror != _mirror) ||
                        ![name isEqualToString:_sourceName] || ![url isEqualToString:_sourceURL];
    BOOL extraIPsChanged = ![extraIPs isEqualToString:_extraIPs];

    _enabled = enabled;
    _mirror = mirror;
    _sourceName = [name copy];
    _sourceURL = [url copy];
    _extraIPs = [extraIPs copy];

    if (extraIPsChanged) {
        NDIVTrace(@"extra IPs: '%@'", extraIPs);
        [self rebuildFinder];
    }

    if (stateChanged) {
        NDIVTrace(@"state changed: enabled=%d mirror=%d source='%@'", enabled, mirror, name);
        [self applyState];
    }

    if (searchSeq != _searchSeq) {
        _searchSeq = searchSeq;
        [self performSearchWithSeq:searchSeq];
    }
}

/// Re-reads the plist only when its modification time moved.
- (void)reloadPreferencesIfChanged {
    struct stat st;
    if (stat(NDIVPreferencesPath().fileSystemRepresentation, &st) != 0) {
        return;
    }
    if (st.st_mtime == _prefsMtime) {
        return;
    }
    if (_prefsMtime != 0) {
        NDIVTrace(@"prefs changed on disk");
    }
    // Only the timestamp is updated here. The values are applied by tick, which owns
    // the comparison against _enabled/_sourceName/_searchSeq. Doing it here would make
    // every comparison see "no change" and silently drop the update.
    _prefsMtime = st.st_mtime;
}

- (void)reloadFromPreferences {
    NSDictionary *preferences = [NSDictionary dictionaryWithContentsOfFile:NDIVPreferencesPath()];
    if (!preferences) {
        return;
    }
    _enabled = [preferences[@NDIVKeyEnabled] boolValue];
    _mirror = [preferences[@NDIVKeyMirror] boolValue];
    _sourceName = [preferences[@NDIVKeySourceName] copy] ?: @"";
    _sourceURL = [preferences[@NDIVKeySourceURL] copy] ?: @"";
    _extraIPs = [preferences[@NDIVKeyExtraIPs] copy] ?: @"";
    // _searchSeq is deliberately NOT touched here: tick compares the plist value with
    // _searchSeq to decide whether to run a search, so consuming it during a reload
    // would make every search a no-op. It is assigned in tick only.
}

- (NSString *)extraIPs {
    NSDictionary *preferences = [NSDictionary dictionaryWithContentsOfFile:NDIVPreferencesPath()];
    NSString *value = preferences[@NDIVKeyExtraIPs];
    return [value isKindOfClass:[NSString class]] ? value : @"";
}

- (void)applyState {
    [_bridge setEnabled:_enabled mirror:_mirror];
    [_bridge setSourceName:_sourceName];

    if (_enabled && _sourceName.length > 0) {
        [self startReceiver];
    } else {
        [self stopReceiver];
        if (!_enabled) {
            [self setStatus:@"disabled" connected:NO];
        } else {
            [self setStatus:@"no stream selected" connected:NO];
        }
    }
}

#pragma mark - Search

- (void)rebuildFinder {
    NDIVNDIRebuildFinder([self extraIPs]);
}

- (void)performSearchWithSeq:(int64_t)seq {
    // Re-create the finder first: a Personal Hotspot (and most APs with client
    // isolation) silently blocks mDNS between joiners, in which case only the manual
    // extraIPs list can produce results, while a stale finder keeps the old, empty view.
    [self rebuildFinder];

    // 5 s: mDNS discovery routinely needs a few seconds on Wi-Fi power save, and the old
    // 2 s budget expired before the SDK had heard anything at all.
    NSArray<NSDictionary *> *sources = NDIVNDIFind(5000);
    NSDictionary *payload = @{
        @NDIVKeySourcesSeq: @(seq),
        @NDIVKeySources: sources,
    };
    [payload writeToFile:@NDIVSourcesPath atomically:YES];
    chmod(NDIVStateDir, 0777);
    chmod(NDIVSourcesPath, 0666);
    NDIVTrace(@"search #%lld finished: %lu source(s)", seq, (unsigned long)sources.count);
    for (NSDictionary *source in sources) {
        NDIVTrace(@"  • %@", source[@"name"] ?: @"?");
    }
}

#pragma mark - Receiver

- (void)startReceiver {
    [self stopReceiver];
    if (!NDIVNDIInit()) {
        [self setStatus:@"NDI init failed" connected:NO];
        return;
    }

    _running = YES;
    _captureStopped = dispatch_semaphore_create(0);
    NSString *name = _sourceName;
    NSString *url = _sourceURL;

    __weak NDIVDaemon *weakSelf = self;
    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        [weakSelf captureLoopWithName:name url:url];
    }];
    thread.name = @"NDIVCam.receiver";
    thread.qualityOfService = NSQualityOfServiceUserInitiated;
    _captureThread = thread;
    [thread start];

    [self setStatus:@"connecting…" connected:NO];
}

- (void)stopReceiver {
    if (!_running) {
        return;
    }
    _running = NO;
    dispatch_semaphore_t semaphore = _captureStopped;
    if (semaphore) {
        dispatch_semaphore_wait(semaphore, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)));
    }
    _captureThread = nil;
    _captureStopped = nil;
}

- (void)captureLoopWithName:(NSString *)name url:(NSString *)url {
    @autoreleasepool {
        NDIlib_source_t source(name.UTF8String, url.length ? url.UTF8String : NULL);
        NDIlib_recv_create_v3_t settings(source,
                                         NDIlib_recv_color_format_BGRX_BGRA,
                                         NDIlib_recv_bandwidth_highest,
                                         false,
                                         "NDI Virtual Camera");
        NDIlib_recv_instance_t receiver = NDIlib_recv_create_v3(&settings);
        if (!receiver) {
            [self setStatus:@"cannot create NDI receiver" connected:NO];
            if (_captureStopped) {
                dispatch_semaphore_signal(_captureStopped);
            }
            return;
        }

        NDIlib_recv_connect(receiver, &source);
        [self setStatus:@"waiting for stream…" connected:NO];
        NDIVTrace(@"connecting: name='%s' url='%s'",
                  source.p_ndi_name ?: "<null>", source.p_url_address ?: "<null>");

        NSDate *fpsWindow = [NSDate date];
        int framesInWindow = 0;
        BOOL sawVideo = NO;

        while (_running) {
            @autoreleasepool {
                NDIlib_video_frame_v2_t frame = {};
                NDIlib_frame_type_e type = NDIlib_recv_capture_v3(receiver, &frame, NULL, NULL, 200);

                switch (type) {
                    case NDIlib_frame_type_video: {
                        [self publishFrame:&frame];
                        NDIlib_recv_free_video_v2(receiver, &frame);
                        framesInWindow++;
                        if (!sawVideo) {
                            sawVideo = YES;
                            [self setStatus:@"receiving" connected:YES];
                        }
                        break;
                    }
                    case NDIlib_frame_type_status_change: {
                        int connections = NDIlib_recv_get_no_connections(receiver);
                        [self setStatus:(connections > 0 ? @"receiving" : @"waiting for stream…")
                              connected:connections > 0];
                        break;
                    }
                    case NDIlib_frame_type_error: {
                        [self setStatus:@"stream error" connected:NO];
                        break;
                    }
                    default:
                        break;
                }

                NSTimeInterval elapsed = -[fpsWindow timeIntervalSinceNow];
                if (elapsed >= 1.0) {
                    [_bridge setFrameRate:(int32_t)llround(framesInWindow / elapsed)];
                    framesInWindow = 0;
                    fpsWindow = [NSDate date];
                }
            }
        }

        NDIlib_recv_destroy(receiver);
        if (_captureStopped) {
            dispatch_semaphore_signal(_captureStopped);
        }
    }
}

- (void)publishFrame:(NDIlib_video_frame_v2_t *)frame {
    if (!frame || !frame->p_data || frame->xres <= 0 || frame->yres <= 0) {
        return;
    }
    if (frame->FourCC != NDIlib_FourCC_video_type_BGRA &&
        frame->FourCC != NDIlib_FourCC_video_type_BGRX) {
        static int32_t loggedFourCC = 0;
        if (loggedFourCC != (int32_t)frame->FourCC) {
            loggedFourCC = (int32_t)frame->FourCC;
            NDIVTrace(@"unexpected NDI frame format '%c%c%c%c', skipping",
                      (char)(frame->FourCC & 0xFF), (char)((frame->FourCC >> 8) & 0xFF),
                      (char)((frame->FourCC >> 16) & 0xFF), (char)((frame->FourCC >> 24) & 0xFF));
        }
        return;
    }

    int32_t width = frame->xres;
    int32_t height = frame->yres;
    int32_t inStride = frame->line_stride_in_bytes > 0 ? frame->line_stride_in_bytes : width * 4;

    uint8_t *dst = [_bridge beginWrite];
    if (!dst) {
        return;
    }

    int32_t outWidth = width;
    int32_t outHeight = height;
    int32_t outStride = width * 4;

    if ((int64_t)width * height * 4 <= NDIVSlotBytes) {
        if (inStride == outStride) {
            memcpy(dst, frame->p_data, (size_t)outStride * (size_t)height);
        } else {
            for (int32_t y = 0; y < height; y++) {
                memcpy(dst + (size_t)y * (size_t)outStride,
                       frame->p_data + (size_t)y * (size_t)inStride,
                       (size_t)outStride);
            }
        }
    } else {
        vImage_Buffer src = { frame->p_data, (vImagePixelCount)height, (vImagePixelCount)width, (size_t)inStride };
        double scale = MIN((double)NDIVMaxWidth / (double)width, (double)NDIVMaxHeight / (double)height);
        int32_t scaledWidth = ((int32_t)(width * scale)) & ~1;
        int32_t scaledHeight = ((int32_t)(height * scale)) & ~1;
        if (scaledWidth < 2 || scaledHeight < 2) {
            return;
        }
        outWidth = scaledWidth;
        outHeight = scaledHeight;
        outStride = scaledWidth * 4;
        vImage_Buffer dstBuffer = { dst, (vImagePixelCount)scaledHeight, (vImagePixelCount)scaledWidth, (size_t)outStride };
        if (vImageScale_ARGB8888(&src, &dstBuffer, NULL, kvImageNoFlags) != kvImageNoError) {
            return;
        }
    }

    [_bridge commitFrameWidth:outWidth height:outHeight stride:outStride];
    [self savePreviewWithData:dst width:outWidth height:outHeight stride:outStride];
}

#pragma mark - Preview

/// The panel screenshot of a SpringBoard overlay is not available over SSH, so the
/// daemon also drops a JPEG of the incoming frame for quick inspection.
/// CoreImage is not usable here: a daemon has no EAGL context and CIContext
/// segfaults while creating its GL context, so plain CGBitmapContext is used.
- (void)savePreviewWithData:(uint8_t *)data width:(int32_t)width height:(int32_t)height stride:(int32_t)stride {
    NSTimeInterval now = CACurrentMediaTime();
    if (now - _lastPreviewSave < 1.0) {
        return;
    }
    _lastPreviewSave = now;

    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    if (!colorSpace) {
        return;
    }
    CGContextRef context = CGBitmapContextCreate(data, (size_t)width, (size_t)height, 8, (size_t)stride,
                                                 colorSpace,
                                                 kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(colorSpace);
    if (!context) {
        return;
    }
    CGImageRef image = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    if (!image) {
        return;
    }

    CFURLRef url = (__bridge CFURLRef)[NSURL fileURLWithPath:@NDIVPreviewPath];
    CGImageDestinationRef destination = CGImageDestinationCreateWithURL(url, CFSTR("public.jpeg"), 1, NULL);
    if (destination) {
        NSDictionary *options = @{ (id)kCGImageDestinationLossyCompressionQuality: @0.7 };
        CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)options);
        CGImageDestinationFinalize(destination);
        CFRelease(destination);
        chmod(NDIVPreviewPath, 0644);
    }
    CGImageRelease(image);
}

- (void)setStatus:(NSString *)message connected:(BOOL)connected {
    if (![message isEqualToString:_lastMessage ?: @""]) {
        _lastMessage = [message copy];
        NDIVTrace(@"state: %@", message);
    }
    [_bridge setStatus:message connected:connected];
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        [[NSThread currentThread] setName:@"NDIVCam.daemon"];
        [[NDIVDaemon new] run];
    }
    return 0;
}
