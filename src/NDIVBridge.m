//
//  NDIVBridge.m
//  NDIVCam
//
//  Cross process transport between SpringBoard (producer) and mediaserverd
//  (consumer). POSIX shared memory is preferred, plain files are used as a
//  fallback in case the daemon sandbox refuses shm_open().
//

#import "NDIVCam.h"

#import <fcntl.h>
#import <stdio.h>
#import <sys/mman.h>
#import <sys/stat.h>
#import <unistd.h>
#import <notify.h>

NSString *NDIVProcessName(void) {
    return [[NSProcessInfo processInfo] processName] ?: @"";
}

void NDIVTrace(NSString *format, ...) {
    va_list arguments;
    va_start(arguments, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:arguments];
    va_end(arguments);
    if (!message) {
        return;
    }

    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"MM-dd HH:mm:ss.SSS";
    NSString *line = [NSString stringWithFormat:@"%@ [%@:%d] %@\n",
                      [formatter stringFromDate:[NSDate date]],
                      NDIVProcessName(), (int)getpid(), message];

    // open(O_CREAT) works under the default-deny sandbox of SpringBoard/mediaserverd,
    // plain fopen("a") does not.
    NDIVEnsureStateDir();
    int fd = open(NDIVTracePath, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        const char *bytes = line.UTF8String;
        write(fd, bytes, strlen(bytes));
        close(fd);
    }
    NSLog(@"[NDIVCam] %@", message);
}

BOOL NDIVIsMediaserverd(void) {
    return [NDIVProcessName() isEqualToString:@"mediaserverd"];
}

void NDIVEnsureStateDir(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:@NDIVStateDir]) {
            // 0x1FF == 0777: every participant (root daemon, Settings bundle running
            // as mobile, mediaserverd) must be able to add files here.
            [fm createDirectoryAtPath:@NDIVStateDir
          withIntermediateDirectories:YES
                           attributes:@{ NSFilePosixPermissions: @0777 }
                                error:NULL];
        }
        chmod(NDIVStateDir, 0777);
    });
}

/// Path of the preferences plist used by the *Settings bundle*.
///
/// On rootless/roothide the jailbreak root is a randomised per-process mount point:
/// the Settings app (a containerised process) writes the plist into its AppGroup
/// container under
///   /private/var/mobile/Containers/Shared/AppGroup/.jbroot-XXXX/var/mobile/Library/Preferences/
/// while a launchd daemon opening /private/var/mobile/Library/Preferences lands in
/// plain /private/var/... — two different files. Enumerating the AppGroup directory
/// and picking the .jbroot-* child makes both processes agree whichever way each of
/// them is mounted.
NSString *NDIVPreferencesPath(void) {
    static NSString *cached = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *roots[] = {
            @"/private/var/mobile/Containers/Shared/AppGroup",
            @"/var/mobile/Containers/Shared/AppGroup",
        };
        for (size_t r = 0; r < sizeof(roots) / sizeof(roots[0]); r++) {
            NSString *appGroup = roots[r];
            if (![fm fileExistsAtPath:appGroup]) {
                continue;
            }
            NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:appGroup error:NULL];
            for (NSString *entry in entries) {
                if (![entry hasPrefix:@".jbroot-"]) {
                    continue;
                }
                NSString *candidate = [[appGroup stringByAppendingPathComponent:entry]
                    stringByAppendingPathComponent:@"var/mobile/Library/Preferences/com.ndivcam.tweak.plist"];
                if ([fm fileExistsAtPath:candidate]) {
                    cached = candidate;
                    NDIVTrace(@"prefs resolved via AppGroup: %@", cached);
                    return;
                }
            }
        }
        cached = @NDIVPrefsPath;
        NDIVTrace(@"prefs resolved via default path: %@", cached);
    });
    return cached;
}

@interface NDIVBridge () {
    void *_map;
    size_t _mapSize;
    int _fd;
    int _transport;
    int _writeCursor;
    char _lastPreviewStamp[32];
}
@end

@implementation NDIVBridge

+ (instancetype)shared {
    static NDIVBridge *instance;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        instance = [[NDIVBridge alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _fd = -1;
        _transport = -1;
        _writeCursor = -1;
    }
    return self;
}

#pragma mark - Transport helpers

static const char *NDIVCandidatePath(int index) {
    switch (index) {
        case 0: return NDIVFilePathA;
        case 1: return NDIVFilePathB;
        default: return NULL;
    }
}

static int NDIVOpenCandidate(int index, BOOL create) {
    const char *path = NDIVCandidatePath(index);
    if (!path) {
        return -1;
    }
    if (create) {
        NDIVEnsureStateDir();
    }
    return open(path, O_RDWR | (create ? O_CREAT : 0), 0666);
}

- (BOOL)_mapCandidate:(int)index create:(BOOL)create {
    size_t need = NDIVTotalSize();
    int fd = NDIVOpenCandidate(index, create);
    if (fd < 0) {
        NDIVTrace(@"bridge open failed (index %d, create %d): errno %d", index, create, errno);
        return NO;
    }

    if (create) {
        if (ftruncate(fd, (off_t)need) != 0) {
            NDIVTrace(@"bridge ftruncate failed: errno %d", errno);
            close(fd);
            return NO;
        }
        fchmod(fd, 0666);
    }

    struct stat st;
    if (fstat(fd, &st) != 0 || (size_t)st.st_size < need) {
        NDIVTrace(@"bridge fstat/size failed: size %lld, need %zu", (long long)st.st_size, need);
        close(fd);
        return NO;
    }

    // The file is created by root but mapped by root-owned processes here;
    // /var/tmp is 1777 so the daemon creates it. No extra perms needed.
    void *map = mmap(NULL, need, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        NDIVTrace(@"bridge mmap failed: errno %d", errno);
        close(fd);
        return NO;
    }

    _map = map;
    _mapSize = need;
    _fd = fd;
    _transport = index;

    NDIVBridgeHeader *header = (NDIVBridgeHeader *)map;
    if (create || header->magic != NDIVMagic) {
        memset(map, 0, need);
        header->magic = NDIVMagic;
        header->version = NDIVVersion;
        header->transport = index;
        header->readyIndex = -1;
    }
    return YES;
}

- (BOOL)attachExisting {
    if (_map) {
        return YES;
    }
    if ([self _mapCandidate:0 create:NO]) {
        return YES;
    }
    return [self _mapCandidate:1 create:NO];
}

- (BOOL)createOrAttach {
    if (_map) {
        return YES;
    }
    if ([self attachExisting]) {
        return YES;
    }
    if ([self _mapCandidate:0 create:YES]) {
        return YES;
    }
    // Second candidate: the legacy bare /private/var/tmp path.
    return [self _mapCandidate:1 create:YES];
}

- (void)detach {
    if (_map) {
        munmap(_map, _mapSize);
        _map = NULL;
        _mapSize = 0;
    }
    if (_fd >= 0) {
        close(_fd);
        _fd = -1;
    }
    _transport = -1;
}

- (BOOL)mapped {
    return _map != NULL;
}

- (NDIVBridgeHeader *)header {
    return (NDIVBridgeHeader *)_map;
}

- (NSString *)transportDescription {
    const char *path = NDIVCandidatePath(_transport);
    return path ? [NSString stringWithFormat:@"file:%s", path] : @"none";
}

#pragma mark - Producer

- (uint8_t *)beginWrite {
    if (!_map) {
        return NULL;
    }
    _writeCursor = (_writeCursor + 1) % NDIVSlotCount;
    return (uint8_t *)_map + NDIVPayloadOffset() + (size_t)_writeCursor * NDIVSlotBytes;
}

- (void)commitFrameWidth:(int32_t)width height:(int32_t)height stride:(int32_t)stride {
    NDIVBridgeHeader *header = [self header];
    if (!header || _writeCursor < 0) {
        return;
    }
    header->slotWidth[_writeCursor] = width;
    header->slotHeight[_writeCursor] = height;
    header->slotStride[_writeCursor] = stride;

    __atomic_add_fetch(&header->frames, 1, __ATOMIC_RELAXED);
    __atomic_add_fetch(&header->seq, 1, __ATOMIC_RELEASE);
    __atomic_store_n(&header->readyIndex, _writeCursor, __ATOMIC_RELEASE);
}

#pragma mark - Consumer

- (uint8_t *)latestFrameWidth:(int32_t *)width height:(int32_t *)height stride:(int32_t *)stride {
    NDIVBridgeHeader *header = [self header];
    if (!header) {
        return NULL;
    }
    int32_t index = __atomic_load_n(&header->readyIndex, __ATOMIC_ACQUIRE);
    if (index < 0 || index >= NDIVSlotCount) {
        return NULL;
    }
    int32_t slotW = header->slotWidth[index];
    int32_t slotH = header->slotHeight[index];
    int32_t slotS = header->slotStride[index];
    if (slotW <= 0 || slotH <= 0 || slotS <= 0) {
        return NULL;
    }
    if (width) *width = slotW;
    if (height) *height = slotH;
    if (stride) *stride = slotS;
    return (uint8_t *)_map + NDIVPayloadOffset() + (size_t)index * NDIVSlotBytes;
}

#pragma mark - State

- (void)setEnabled:(BOOL)enabled mirror:(BOOL)mirror {
    NDIVBridgeHeader *header = [self header];
    if (!header) {
        return;
    }
    __atomic_store_n(&header->mirror, mirror ? 1 : 0, __ATOMIC_RELAXED);
    __atomic_store_n(&header->enabled, enabled ? 1 : 0, __ATOMIC_RELEASE);

    notify_post(NDIVNotifyReload);
}

- (void)setSourceName:(NSString *)name {
    NDIVBridgeHeader *header = [self header];
    if (!header) {
        return;
    }
    const char *utf8 = name.UTF8String ?: "";
    strlcpy(header->sourceName, utf8, sizeof(header->sourceName));
}

- (void)setStatus:(NSString *)message connected:(BOOL)connected {
    NDIVBridgeHeader *header = [self header];
    if (!header) {
        return;
    }
    const char *utf8 = message.UTF8String ?: "";
    strlcpy(header->message, utf8, sizeof(header->message));
    __atomic_store_n(&header->connected, connected ? 1 : 0, __ATOMIC_RELEASE);
}

- (void)setFrameRate:(int32_t)fps {
    NDIVBridgeHeader *header = [self header];
    if (!header) {
        return;
    }
    __atomic_store_n(&header->fps, fps, __ATOMIC_RELAXED);
}

@end
