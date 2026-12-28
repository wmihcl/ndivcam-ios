//
//  NDIVHook.xm
//  NDIVCam
//
//  Camera pipeline side: replaces the pixel buffer of every outgoing camera
//  frame with the newest frame received over NDI.
//

#import "NDIVCam.h"

#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>

static CIContext *g_ciContext = nil;
static dispatch_once_t g_ciOnce;
static CGColorSpaceRef g_rgbColorSpace = NULL;
static NSLock *g_sourceLock = nil;

static CVPixelBufferRef g_sourceBuffer = NULL;
static CIImage *g_sourceImage = nil;
static uint8_t *g_sourcePointer = NULL;
static int32_t g_sourceWidth = 0;
static int32_t g_sourceHeight = 0;
static int32_t g_sourceStride = 0;
static int32_t g_sourceMirror = -1;
static NSTimeInterval g_lastBridgeAttempt = 0;

static int32_t g_currentOrientation = 1; // kCGImagePropertyOrientationUp

#pragma mark - Bridge

static NDIVBridge *NDIVActiveBridge(void) {
    NDIVBridge *bridge = [NDIVBridge shared];
    if (!bridge.mapped) {
        NSTimeInterval now = CACurrentMediaTime();
        if (now - g_lastBridgeAttempt > 1.0) {
            g_lastBridgeAttempt = now;
            if ([bridge attachExisting]) {
                NDIVTrace(@"attached to bridge (%@)", bridge.transportDescription);
            }
        }
    }
    return bridge;
}

static BOOL NDIVIsTweakEnabled(NDIVBridgeHeader *header) {
    if (header) {
        return __atomic_load_n(&header->enabled, __ATOMIC_ACQUIRE) != 0;
    }
    static NSTimeInterval lastRead = 0;
    static BOOL cachedEnabled = NO;
    NSTimeInterval now = CACurrentMediaTime();
    if (now - lastRead > 1.0) {
        lastRead = now;
        NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:@NDIVPrefsPath];
        cachedEnabled = [prefs[@NDIVKeyEnabled] boolValue];
    }
    return cachedEnabled;
}

#pragma mark - Helpers

static BOOL NDIVTargetFormatIsSupported(OSType format) {
    switch (format) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
        case kCVPixelFormatType_420YpCbCr8Planar:
        case kCVPixelFormatType_420YpCbCr8PlanarFullRange:
        case kCVPixelFormatType_422YpCbCr8:
        case kCVPixelFormatType_422YpCbCr8_yuvs:
        case kCVPixelFormatType_422YpCbCr8FullRange:
        case kCVPixelFormatType_422YpCbCr10:
        case kCVPixelFormatType_32BGRA:
        case kCVPixelFormatType_32ARGB:
        case kCVPixelFormatType_32RGBA:
            return YES;
        default:
            return format == 0x78343230 || format == 0x78323634 ||
                   format == 0x78343232 || format == 0x5B387630 || format == 0x5B386630;
    }
}

static NSString *NDIVFormatName(OSType format) {
    return [NSString stringWithFormat:@"%c%c%c%c",
            (char)(format >> 24), (char)(format >> 16), (char)(format >> 8), (char)format];
}

static void NDIVReleaseSourceBuffer(void) {
    g_sourceImage = nil;
    g_sourcePointer = NULL;
    g_sourceWidth = 0;
    g_sourceHeight = 0;
    g_sourceStride = 0;
    g_sourceMirror = -1;
    if (g_sourceBuffer) {
        CVPixelBufferRelease(g_sourceBuffer);
        g_sourceBuffer = NULL;
    }
}

static void NDIVFillBuffer(CVPixelBufferRef target, uint8_t yValue, uint8_t chroma) {
    if (!target) return;
    CVPixelBufferLockBaseAddress(target, 0);
    if (CVPixelBufferIsPlanar(target)) {
        size_t planes = CVPixelBufferGetPlaneCount(target);
        for (size_t plane = 0; plane < planes; plane++) {
            void *base = CVPixelBufferGetBaseAddressOfPlane(target, plane);
            size_t bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(target, plane);
            size_t height = CVPixelBufferGetHeightOfPlane(target, plane);
            if (base) memset(base, plane == 0 ? yValue : chroma, bytesPerRow * height);
        }
    } else {
        void *base = CVPixelBufferGetBaseAddress(target);
        size_t bytesPerRow = CVPixelBufferGetBytesPerRow(target);
        size_t height = CVPixelBufferGetHeight(target);
        if (base) memset(base, yValue, bytesPerRow * height);
    }
    CVPixelBufferUnlockBaseAddress(target, 0);
}

static int32_t NDIVRotationForAttachment(id attachment) {
    if (![attachment isKindOfClass:[NSNumber class]]) return 0;
    switch ([attachment intValue]) {
        case 1:  return 0;   // Up
        case 3:  return 180; // Down
        case 6:  return 90;  // Right
        case 8:  return 270; // Left (was 90 in buggy version, but this handles actual orientation logic below)
        default: return 0;
    }
}

static int NDIVCGImageOrientation(int32_t rotation, BOOL mirror) {
    // If the sensor is portrait but image is landscape, we will rotate it explicitly, 
    // so here we only map pre-determined rotations.
    switch (rotation) {
        case 90:  return mirror ? kCGImagePropertyOrientationLeftMirrored  : kCGImagePropertyOrientationLeft;
        case 180: return mirror ? kCGImagePropertyOrientationDownMirrored  : kCGImagePropertyOrientationDown;
        case 270: return mirror ? kCGImagePropertyOrientationRightMirrored : kCGImagePropertyOrientationRight;
        default:  return mirror ? kCGImagePropertyOrientationUpMirrored    : kCGImagePropertyOrientationUp;
    }
}

static CIImage *NDIVNewestFrameImage(NDIVBridge *bridge, int32_t mirror) {
    int32_t width = 0, height = 0, stride = 0;
    uint8_t *data = [bridge latestFrameWidth:&width height:&height stride:&stride];
    if (!data || width <= 0 || height <= 0 || stride <= 0) return nil;

    [g_sourceLock lock];

    if (g_sourceBuffer && g_sourcePointer == data && g_sourceWidth == width &&
        g_sourceHeight == height && g_sourceStride == stride && g_sourceMirror == mirror) {
        CIImage *cached = g_sourceImage;
        [g_sourceLock unlock];
        return cached;
    }

    NDIVReleaseSourceBuffer();

    NSDictionary *attributes = @{
        (id)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES,
        (id)kCVPixelBufferCGImageCompatibilityKey: @YES,
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    CVReturn status = CVPixelBufferCreateWithBytes(kCFAllocatorDefault, width, height,
                                                   kCVPixelFormatType_32BGRA, data, stride,
                                                   NULL, NULL, (__bridge CFDictionaryRef)attributes, &g_sourceBuffer);
    if (status != kCVReturnSuccess || !g_sourceBuffer) {
        g_sourceBuffer = NULL;
        [g_sourceLock unlock];
        return nil;
    }

    g_sourcePointer = data;
    g_sourceWidth = width;
    g_sourceHeight = height;
    g_sourceStride = stride;
    g_sourceMirror = mirror;

    g_sourceImage = [CIImage imageWithCVPixelBuffer:g_sourceBuffer];
    CIImage *result = g_sourceImage;

    [g_sourceLock unlock];
    return result;
}

#pragma mark - Substitution

static void NDIVSubstituteFrame(CVPixelBufferRef target) {
    if (!target) return;

    NDIVBridge *bridge = NDIVActiveBridge();
    NDIVBridgeHeader *header = bridge.header;

    if (!NDIVIsTweakEnabled(header)) {
        return; // Switch is OFF: passthrough real camera frames
    }

    OSType format = CVPixelBufferGetPixelFormatType(target);
    if (!NDIVTargetFormatIsSupported(format)) {
        static BOOL loggedFormat = NO;
        if (!loggedFormat) {
            loggedFormat = YES;
            NDIVTrace(@"unsupported camera pixel format '%@', painting black", NDIVFormatName(format));
        }
        NDIVFillBuffer(target, 0, 128); // Never leak real camera when enabled
        return;
    }

    dispatch_once(&g_ciOnce, ^{
        g_ciContext = [CIContext contextWithOptions:@{
            kCIContextCacheIntermediates: @NO,
            kCIContextUseSoftwareRenderer: @YES, // CRITICAL: Fixes GPU IOFence deadlocks in Selfie/Video!
        }];
        g_rgbColorSpace = CGColorSpaceCreateDeviceRGB();
        g_sourceLock = [[NSLock alloc] init];
    });

    if (!g_ciContext || !header) {
        NDIVFillBuffer(target, 0, 128);
        return;
    }

    const size_t targetWidth = CVPixelBufferGetWidth(target);
    const size_t targetHeight = CVPixelBufferGetHeight(target);
    if (targetWidth == 0 || targetHeight == 0) return;
    
    const CGRect targetRect = CGRectMake(0, 0, (CGFloat)targetWidth, (CGFloat)targetHeight);
    const int32_t mirror = __atomic_load_n(&header->mirror, __ATOMIC_RELAXED);
    CIImage *image = NDIVNewestFrameImage(bridge, mirror);

    if (!image || image.extent.size.width <= 0 || image.extent.size.height <= 0) {
        static BOOL loggedPlaceholder = NO;
        if (!loggedPlaceholder) {
            loggedPlaceholder = YES;
            NDIVTrace(@"no NDI frame yet, drawing placeholder");
        }
        image = [[CIImage imageWithColor:[CIColor blackColor]] imageByCroppingToRect:targetRect];
    } else {
        int32_t rotation = g_currentOrientation;
        BOOL imageIsLandscape = image.extent.size.width > image.extent.size.height;
        BOOL targetIsLandscape = targetWidth > targetHeight;
        
        if (rotation == 0 && imageIsLandscape != targetIsLandscape) {
            rotation = 90; // Fixes upside down portrait: 90 deg mapped to kCGImagePropertyOrientationLeft
        }
        int cgOrientation = NDIVCGImageOrientation(rotation, mirror != 0);
        if (cgOrientation != kCGImagePropertyOrientationUp) {
            image = [image imageByApplyingOrientation:cgOrientation];
        } else if (mirror) {
            image = [image imageByApplyingOrientation:kCGImagePropertyOrientationUpMirrored];
        }

        const CGFloat sourceWidth = image.extent.size.width;
        const CGFloat sourceHeight = image.extent.size.height;
        const CGFloat scale = MAX((CGFloat)targetWidth / sourceWidth, (CGFloat)targetHeight / sourceHeight);
        
        image = [image imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];

        const CGFloat scaledWidth = sourceWidth * scale;
        const CGFloat scaledHeight = sourceHeight * scale;
        const CGFloat dx = (scaledWidth - (CGFloat)targetWidth) / 2.0;
        const CGFloat dy = (scaledHeight - (CGFloat)targetHeight) / 2.0;
        image = [image imageByCroppingToRect:CGRectMake(dx, dy, (CGFloat)targetWidth, (CGFloat)targetHeight)];
        image = [image imageByApplyingTransform:CGAffineTransformMakeTranslation(-dx, -dy)];

        static BOOL loggedFirstFrame = NO;
        if (!loggedFirstFrame) {
            loggedFirstFrame = YES;
            NDIVTrace(@"first frame substituted: source %.0fx%.0f -> target %zux%zu (%@)",
                      sourceWidth, sourceHeight, targetWidth, targetHeight, NDIVFormatName(format));
        }
    }

    @try {
        CVPixelBufferLockBaseAddress(target, 0); // Safe due to CPU renderer
        [g_ciContext render:image
            toCVPixelBuffer:target
                     bounds:targetRect
                 colorSpace:g_rgbColorSpace];
        CVPixelBufferUnlockBaseAddress(target, 0);
    } @catch (NSException *exception) {
        NDIVTrace(@"CIContext render failed: %@", exception);
    }
}

#pragma mark - Hooks

%group NDIVMediaHooks

%hook BWNodeOutput

- (void)emitSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    if (sampleBuffer) {
        @try {
            unsigned int mediaType = ((unsigned int (*)(id, SEL))objc_msgSend)(self, sel_registerName("mediaType"));
            if (mediaType == 'vide') {
                CVPixelBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
                if (pixelBuffer) {
                    id orientation = (__bridge id)CMGetAttachment(sampleBuffer, kCGImagePropertyOrientation, NULL);
                    g_currentOrientation = NDIVRotationForAttachment(orientation);
                    NDIVSubstituteFrame(pixelBuffer);
                }
            }
        } @catch (NSException *exception) {
            NDIVTrace(@"frame substitution failed: %@", exception);
        }
    }
    %orig;
}

%end

%end  // NDIVMediaHooks

static void NDIVInstallMediaHooksIfNeeded(void) {
    static BOOL installed = NO;
    if (installed) return;
    if (!objc_getClass("BWNodeOutput")) return;
    installed = YES;
    %init(NDIVMediaHooks);
    NDIVTrace(@"camera hooks installed in %@", NDIVProcessName() ?: @"unknown");
}

%ctor {
    @autoreleasepool {
        NSString *name = NDIVProcessName() ?: @"";
        BOOL isCameraProcess = [name isEqualToString:@"mediaserverd"] ||
                               [name isEqualToString:@"applecamerad"] ||
                               [name isEqualToString:@"Camera"];
        BOOL isClient = [name isEqualToString:@"MobileSMS"] ||
                        [name isEqualToString:@"FaceTime"] ||
                        [name isEqualToString:@"MobileSlideShow"] ||
                        [name isEqualToString:@"InCallService"];

        if (!isCameraProcess && !isClient) return;

        NDIVTrace(@"dylib loaded in %@", name);

        for (int attempt = 0; attempt < 20; attempt++) {
            NDIVInstallMediaHooksIfNeeded();
            if (objc_getClass("BWNodeOutput")) break;
            usleep(100 * 1000);
        }
    }
}
