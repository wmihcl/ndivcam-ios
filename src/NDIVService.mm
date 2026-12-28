//
//  NDIVService.mm
//  NDIVCam
//
//  Shared reading of the tweak state. The settings UI (Preferences app) and the
//  receiver daemon both go through this class, so "virtual camera" is a single
//  global switch: the official Settings app writes it, the daemon applies it.
//  No SpringBoard UI is involved any more.
//

#import "NDIVCam.h"
#import "NDIVService.h"
#include <sys/stat.h>
#include <notify.h>

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>

@implementation NDIVService {
    NDIVBridge *_bridge;
    BOOL _enabled;
    BOOL _mirror;
    NSString *_sourceName;
    NSString *_sourceURL;
    NSString *_extraIPs;
    int64_t _pendingSearchSeq;
    int64_t _lastSearchSeq;
}

+ (instancetype)shared {
    static NDIVService *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[NDIVService alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _bridge = [NDIVBridge shared];
        _sourceName = @"";
        _sourceURL = @"";
    }
    return self;
}

#pragma mark - Lifecycle

- (void)start {
    [self reloadPreferences];
    NDIVTrace(@"service start: bridge=%@ (%@) enabled=%d source='%@'",
              _bridge.mapped ? @"ok" : @"none", _bridge.transportDescription, _enabled, _sourceName);
}

#pragma mark - State

- (BOOL)enabled {
    [self reloadPreferences];
    return _enabled;
}

- (BOOL)mirror {
    [self reloadPreferences];
    return _mirror;
}

- (NSString *)selectedSourceName {
    [self reloadPreferences];
    return _sourceName ?: @"";
}

- (void)setEnabled:(BOOL)enabled {
    _enabled = enabled;
    [self savePreferences];
    [_bridge setEnabled:enabled mirror:_mirror];
    [self notifyDaemon];
    NDIVTrace(@"virtual camera %@", enabled ? @"enabled" : @"disabled");
}

- (void)setMirror:(BOOL)mirror {
    _mirror = mirror;
    [self savePreferences];
    [_bridge setEnabled:_enabled mirror:mirror];
    [self notifyDaemon];
}

/// Wakes the daemon out of its poll sleep. The daemon also polls the plist mtime,
/// so this is a latency optimisation, not the single source of truth.
- (void)notifyDaemon {
    notify_post(NDIVNotifyPrefs);
}


- (void)selectSourceWithName:(NSString *)name url:(NSString *)url {
    _sourceName = [name copy] ?: @"";
    _sourceURL = [url copy] ?: @"";
    [self savePreferences];
    [self notifyDaemon];
    NDIVTrace(@"source selected: '%@'", _sourceName);
}

- (void)disconnect {
    _enabled = NO;
    [self savePreferences];
    [_bridge setEnabled:NO mirror:_mirror];
    [self notifyDaemon];
    NDIVTrace(@"virtual camera disabled (disconnect)");
}

#pragma mark - Manual discovery

- (NSString *)extraIPs {
    [self reloadPreferences];
    return _extraIPs ?: @"";
}

- (void)setExtraIPs:(NSString *)extraIPs {
    [self reloadPreferences];
    _extraIPs = [extraIPs copy] ?: @"";
    [self savePreferences];
    [self notifyDaemon];
    NDIVTrace(@"extra IPs set: '%@'", _extraIPs);
}

#pragma mark - Status

- (NSString *)statusText {
    NDIVBridgeHeader *header = _bridge.header;
    NSMutableString *text = [NSMutableString string];

    if (!header) {
        uint8_t *frame = [_bridge latestFrameWidth:NULL height:NULL stride:NULL];
        [text appendString:frame ? @"bridge active" : @"bridge not connected — is ndivcamrecv running?"];
    } else {
        NSString *message = @(header->message);
        if (message.length == 0) {
            message = @"idle";
        }
        [text appendString:message];
        [text appendFormat:@"\nbridge: %@", _bridge.transportDescription];

        int32_t index = header->readyIndex;
        if (index >= 0 && index < NDIVSlotCount) {
            int32_t width = header->slotWidth[index];
            int32_t height = header->slotHeight[index];
            if (width > 0 && height > 0) {
                [text appendFormat:@"\nframe: %dx%d", width, height];
            }
        }
        [text appendFormat:@"\nfps: %d, frames: %d", header->fps, header->frames];
    }

    NSString *source = [self selectedSourceName];
    [text appendFormat:@"\nsource: %@", source.length ? source : @"—"];
    return text;
}

#pragma mark - Preview

- (UIImage *)previewImage {
    int32_t width = 0;
    int32_t height = 0;
    int32_t stride = 0;
    uint8_t *data = [_bridge latestFrameWidth:&width height:&height stride:&stride];
    if (!data || width <= 1 || height <= 1) {
        return nil;
    }

    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    if (!colorSpace) {
        return nil;
    }
    CGContextRef context = CGBitmapContextCreate(data, (size_t)width, (size_t)height, 8, (size_t)stride,
                                                 colorSpace,
                                                 kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
    CGColorSpaceRelease(colorSpace);
    if (!context) {
        return nil;
    }
    CGImageRef imageRef = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    if (!imageRef) {
        return nil;
    }
    UIImage *image = [UIImage imageWithCGImage:imageRef
                                         scale:1.0
                                   orientation:([self mirror] ? UIImageOrientationUpMirrored : UIImageOrientationUp)];
    CGImageRelease(imageRef);
    return image;
}

#pragma mark - Search relay

- (void)startSearch {
    int64_t seq = (int64_t)([[NSDate date] timeIntervalSince1970] * 1000.0);
    if (seq <= _lastSearchSeq) {
        // Two taps inside the same millisecond would otherwise be no-ops for the daemon.
        seq = _lastSearchSeq + 1;
    }
    _pendingSearchSeq = seq;
    _lastSearchSeq = seq;
    NSMutableDictionary *preferences = [[self loadedPreferences] mutableCopy];
    preferences[@NDIVKeySearchSeq] = @(seq);
    [self writePreferences:preferences];
    [self notifyDaemon];
    NDIVTrace(@"requested search #%lld", seq);
}

- (NSArray<NSDictionary *> *)pollSearchResults {
    if (_pendingSearchSeq == 0) {
        return nil;
    }
    NSDictionary *payload = [NSDictionary dictionaryWithContentsOfFile:@NDIVSourcesPath];
    if (!payload) {
        return nil;
    }
    int64_t sequence = [payload[@NDIVKeySourcesSeq] longLongValue];
    if (sequence < _pendingSearchSeq) {
        return nil;
    }
    NSArray *sources = payload[@NDIVKeySources];
    if (![sources isKindOfClass:[NSArray class]]) {
        sources = @[];
    }
    _pendingSearchSeq = 0;
    NDIVTrace(@"search results received: %lu source(s)", (unsigned long)sources.count);
    return sources;
}

#pragma mark - Preferences

- (NSDictionary *)loadedPreferences {
    NSDictionary *preferences = [NSDictionary dictionaryWithContentsOfFile:NDIVPreferencesPath()];
    return preferences ?: @{};
}

- (void)reloadPreferences {
    NSDictionary *preferences = [self loadedPreferences];
    _enabled = [preferences[@NDIVKeyEnabled] boolValue];
    _mirror = [preferences[@NDIVKeyMirror] boolValue];
    _sourceName = [preferences[@NDIVKeySourceName] copy] ?: @"";
    _sourceURL = [preferences[@NDIVKeySourceURL] copy] ?: @"";
    _extraIPs = [preferences[@NDIVKeyExtraIPs] copy] ?: @"";
}

- (void)savePreferences {
    NSMutableDictionary *preferences = [[self loadedPreferences] mutableCopy];
    preferences[@NDIVKeyEnabled] = @(_enabled);
    preferences[@NDIVKeyMirror] = @(_mirror);
    preferences[@NDIVKeySourceName] = _sourceName ?: @"";
    preferences[@NDIVKeySourceURL] = _sourceURL ?: @"";
    if (_extraIPs.length) {
        preferences[@NDIVKeyExtraIPs] = _extraIPs;
    }
    [self writePreferences:preferences];
}

/// Single writer for the plist. atomic:YES renames a temp file into place, so the
/// daemon never observes a half-written plist, and 0666 keeps a root-owned file
/// writable by the Settings bundle (which runs as mobile).
- (void)writePreferences:(NSDictionary *)preferences {
    NSString *path = NDIVPreferencesPath();
    [preferences writeToFile:path atomically:YES];
    chmod(path.fileSystemRepresentation, 0666);
}

@end
