//
//  NDIVPaths.h
//  NDIVCam
//
//  Jailbreak-agnostic path helpers.
//
//  The tweak is installed inside the jailbreak prefix (rootless /var/jb on
//  Dopamine, /private/preboot/... on roothide). The daemon simply resolves its
//  own path relative to its executable, so the same binary works on every
//  scheme. Clients look the daemon up in the known prefixes.
//
//  Writable, sandbox-visible locations (log, frame bridge, preview) stay in
//  /var/tmp and /var/mobile/Library/Preferences, which are identical on all
//  schemes.
//

#pragma once

#import <Foundation/Foundation.h>
#include <limits.h>
#include <string.h>
#include <unistd.h>
#include <mach-o/dyld.h>

/// Directory of the running executable (e.g. "<jbroot>/usr/libexec").
static inline NSString *NDIVExecutableDirectory(void) {
    static NSString *cached = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        char buffer[PATH_MAX] = {0};
        uint32_t size = sizeof(buffer);
        if (_NSGetExecutablePath(buffer, &size) == 0) {
            NSString *path = [NSString stringWithUTF8String:buffer];
            cached = [path stringByDeletingLastPathComponent];
        }
    });
    return cached;
}

/// Full path of the NDI receiver daemon, resolved at runtime.
static inline NSString *NDIVDaemonPath(void) {
    static NSString *cached = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *result = nil;

        // 1. Same prefix as the caller.
        NSString *exeDir = NDIVExecutableDirectory();
        if (exeDir.length) {
            NSString *candidate = [exeDir stringByAppendingPathComponent:@"ndivcamrecv"];
            if ([fm isExecutableFileAtPath:candidate]) {
                result = candidate;
            }
        }

        // 2. Known jailbreak prefixes.
        if (!result) {
            NSArray<NSString *> *prefixes = @[
                @"/var/jb",
                @"/private/preboot/jb",
            ];
            for (NSString *prefix in prefixes) {
                NSString *candidate = [prefix stringByAppendingPathComponent:@"usr/libexec/ndivcamrecv"];
                if ([fm isExecutableFileAtPath:candidate]) {
                    result = candidate;
                    break;
                }
            }
        }

        // 3. Last resort: let launchd resolve it through PATH.
        cached = result ?: @"ndivcamrecv";
    });
    return cached;
}
