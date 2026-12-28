//
//  NDIVCam.h
//  NDIVCam — virtual camera for iOS driven by an NDI network stream.
//
//  Shared definitions used by:
//    * the tweak injected into mediaserverd (camera frame substitution),
//    * the ndivcamrecv daemon (NDI receiver + finder),
//    * the settings bundle shown in the Settings app.
//

#pragma once

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

// ---------------------------------------------------------------------------
// Frame transport limits. A 1280x720 BGRA slot is 3.7 MB, two slots are kept so
// the consumer can read while the producer writes. Kept small on purpose: iPhone XR
// has little free memory and the daemon gets jetsam-killed with bigger buffers.
// Bigger NDI sources are downscaled by the receiver before publishing.
// ---------------------------------------------------------------------------
#define NDIVMaxWidth        1280
#define NDIVMaxHeight       720
#define NDIVSlotCount       2
#define NDIVSlotBytes       (NDIVMaxWidth * NDIVMaxHeight * 4)
#define NDIVPayloadBytes    (NDIVSlotCount * NDIVSlotBytes)

// ---------------------------------------------------------------------------
// IPC paths.
//
// On Dopamine/roothide the jailbreak root is a redirected mount, so /var/tmp and
// /var/mobile can resolve differently depending on the process that opens them:
// a launchd daemon and an SSH shell have already been observed to land in two
// different directories. Every process therefore uses the canonical /private/...
// spelling and, on top, NDIVStateDir is created world-writable by postinst, so any
// process (root daemon, Settings bundle, mediaserverd tweak) can create/append its
// own files there without relying on the parent /var/tmp permissions.
// ---------------------------------------------------------------------------
#define NDIVStateDir        "/private/var/tmp/ndivcam"
#define NDIVBridgeName      ".ndivcam_bridge"

// Transport candidates, tried in this order by both processes.
#define NDIVShmName         "/ndivcam_bridge_v1"
#define NDIVFilePathA       "/private/var/tmp/ndivcam/.ndivcam_bridge"
#define NDIVFilePathB       "/private/var/tmp/.ndivcam_bridge"

#define NDIVNotifyReload    "com.ndivcam.tweak/reload"
#define NDIVNotifyPrefs     "com.ndivcam.tweak/prefs"

// The prefs plist is written by the Settings bundle (ProcessType Application, sees
// the real /private/var/mobile) and is only ever *read* by the daemon. Both spell it
// canonically so a roothide redirect cannot split them apart.
#define NDIVPrefsPath       "/private/var/mobile/Library/Preferences/com.ndivcam.tweak.plist"
#define NDIVPrefsDomain     "com.ndivcam.tweak"

// Search results live next to the frame bridge, in the world-writable state dir.
#define NDIVSourcesPath     "/private/var/tmp/ndivcam/.ndivcam_sources.plist"
#define NDIVPreviewPath     "/private/var/tmp/ndivcam/ndivcam_preview.jpg"
#define NDIVTracePath       "/private/var/tmp/ndivcam/ndivcam.log"
#define NDIVMagic           0x5649444E  // 'NDIV'
#define NDIVVersion         2

// Preferences keys shared by the settings UI and the receiver daemon.
#define NDIVKeyEnabled      "enabled"
#define NDIVKeyMirror       "mirror"
#define NDIVKeySourceName   "sourceName"
#define NDIVKeySourceURL    "sourceURL"
#define NDIVKeySearchSeq    "searchSeq"
#define NDIVKeyExtraIPs     "extraIPs"   // manual discovery IPs, comma separated
#define NDIVKeyManualName   "manualName" // source name typed by hand
#define NDIVKeySourcesSeq   "sourcesSeq"
#define NDIVKeySources      "sources"

// Shared header followed by NDIVSlotCount raw BGRA frames.
typedef struct {
    int32_t magic;
    int32_t version;
    int32_t enabled;        // 1 = mediaserverd must substitute camera frames
    int32_t mirror;         // 1 = mirror the incoming stream horizontally
    int32_t connected;      // 1 = NDI receiver is receiving
    int32_t fps;            // measured receiver frame rate
    int32_t frames;         // total received frames
    int32_t readyIndex;     // slot index of the newest complete frame
    int32_t seq;            // incremented on every published frame
    int32_t transport;      // which transport candidate is in use (debug)
    int32_t slotWidth[NDIVSlotCount];
    int32_t slotHeight[NDIVSlotCount];
    int32_t slotStride[NDIVSlotCount];
    char sourceName[192];   // currently selected NDI source
    char message[192];      // human readable receiver state
} NDIVBridgeHeader;

// Offset where the pixel slots start (header is padded to a page).
static inline size_t NDIVPayloadOffset(void) {
    return (sizeof(NDIVBridgeHeader) + 0xFFF) & ~(size_t)0xFFF;
}

static inline size_t NDIVTotalSize(void) {
    return NDIVPayloadOffset() + NDIVPayloadBytes;
}

// ---------------------------------------------------------------------------
// Cross process frame/state bridge (POSIX shared memory with file fallbacks).
// ---------------------------------------------------------------------------
NS_ASSUME_NONNULL_BEGIN

@interface NDIVBridge : NSObject

+ (instancetype)shared;

@property (nonatomic, readonly) BOOL mapped;
@property (nonatomic, readonly, nullable) NDIVBridgeHeader *header;
@property (nonatomic, readonly) NSString *transportDescription;

/// Attach to an already existing segment (used by mediaserverd).
- (BOOL)attachExisting;
/// Create the segment if needed and attach (used by the daemon / settings).
- (BOOL)createOrAttach;
- (void)detach;

/// Producer side.
- (uint8_t *_Nullable)beginWrite;
- (void)commitFrameWidth:(int32_t)width height:(int32_t)height stride:(int32_t)stride;

/// Consumer side.
- (uint8_t *_Nullable)latestFrameWidth:(int32_t *_Nullable)width
                                height:(int32_t *_Nullable)height
                                stride:(int32_t *_Nullable)stride;

- (void)setEnabled:(BOOL)enabled mirror:(BOOL)mirror;
- (void)setSourceName:(NSString *_Nullable)name;
- (void)setStatus:(NSString *_Nullable)message connected:(BOOL)connected;
- (void)setFrameRate:(int32_t)fps;

@end

NS_ASSUME_NONNULL_END

#ifdef __cplusplus
extern "C" {
#endif

NSString * _Nonnull NDIVProcessName(void);
BOOL NDIVIsMediaserverd(void);

/// Creates NDIVStateDir (0777) if it is missing. Safe to call from every process
/// and on every thread; the work happens exactly once per process.
void NDIVEnsureStateDir(void);

/// Resolved path of the tweak preferences plist. On rootless/roothide the Settings
/// bundle and a launchd daemon see different mount points for the same plist, so the
/// AppGroup container is searched for the .jbroot-* child first. Cached per process.
NSString * _Nonnull NDIVPreferencesPath(void);

/// Appends a line to /var/tmp/ndivcam.log (readable from every involved process)
/// and mirrors it to the system log.
void NDIVTrace(NSString * _Nonnull format, ...) NS_FORMAT_FUNCTION(1, 2);

#ifdef __cplusplus
}
#endif
