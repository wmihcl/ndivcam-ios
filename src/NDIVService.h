//
//  NDIVService.h
//  NDIVCam
//
//  Shared state for the settings UI and the receiver daemon:
//  a single global "virtual camera" switch + selected NDI source.
//

#pragma once

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface NDIVService : NSObject

+ (instancetype)shared;

- (void)start;

@property (nonatomic, readonly) BOOL enabled;
@property (nonatomic, readonly) BOOL mirror;
@property (nonatomic, readonly, nullable) NSString *selectedSourceName;
@property (nonatomic, readonly) NSString *extraIPs;
@property (nonatomic, readonly) NSString *statusText;
@property (nonatomic, readonly, nullable) UIImage *previewImage;

- (void)setEnabled:(BOOL)enabled;
- (void)setMirror:(BOOL)mirror;
- (void)setExtraIPs:(NSString *)extraIPs;
- (void)selectSourceWithName:(NSString *)name url:(NSString *)url;
- (void)disconnect;

/// Asks the receiver daemon to scan the network; -pollSearchResults returns nil
/// until the daemon answers (or fails to).
- (void)startSearch;
- (nullable NSArray<NSDictionary *> *)pollSearchResults;

@end

NSString *NDIVLocalized(NSString *key);

NS_ASSUME_NONNULL_END
