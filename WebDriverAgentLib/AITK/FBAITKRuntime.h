/**
 * Copyright (c) 2026-present, AITestKit Custom WDA.
 * All rights reserved.
 */

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#if !TARGET_OS_WATCH
#import <UIKit/UIKit.h>
#endif

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT BOOL FBAITKRunOnMainThreadSync(NSTimeInterval timeoutSeconds, dispatch_block_t block);

@protocol FBAITKVideoStreamControl <NSObject>
- (void)updateStreamConfigWithMaxSize:(nullable NSNumber *)maxSize
                                  fps:(nullable NSNumber *)fps
                              bitrate:(nullable NSNumber *)bitrate
                              quality:(nullable NSNumber *)quality
                        forceKeyframe:(BOOL)forceKeyframe;
@end

@class XCUIApplication;

@interface FBAITKRuntime : NSObject

@property (class, nonatomic, readonly) FBAITKRuntime *sharedRuntime;

@property (nonatomic, readonly) dispatch_queue_t controlQueue;
@property (nonatomic, readonly) dispatch_queue_t metaQueue;
@property (nonatomic, readonly) dispatch_queue_t axQueue;

@property (nonatomic, copy, readonly) NSString *deviceModel;
@property (nonatomic, copy, readonly) NSString *deviceName;
@property (nonatomic, copy, readonly) NSString *systemName;
@property (nonatomic, copy, readonly) NSString *systemVersion;
@property (nonatomic, copy, readonly) NSString *vendorUUID;
@property (nonatomic, assign, readonly) BOOL isPad;
@property (nonatomic, assign, readonly) CGFloat screenScale;
@property (nonatomic, assign, readonly) CGRect nativeScreenBounds;
@property (nonatomic, assign, readonly) NSInteger maximumFramesPerSecond;
@property (nonatomic, assign, readonly) long long mainDisplayID;
@property (nonatomic, assign, readonly) unsigned long long physicalMemoryBytes;
@property (nonatomic, assign) UInt16 httpPort;

@property (atomic, assign, readonly) BOOL keepAwakeEnabled;
@property (atomic, assign) NSUInteger mjpegClientsCount;
@property (atomic, assign) NSUInteger h264ClientsCount;
@property (atomic, assign) NSUInteger touchClientsCount;
@property (atomic, assign) NSUInteger activeTouchServerPort;
@property (nonatomic, weak, nullable) id<FBAITKVideoStreamControl> activeH264StreamServer;

/** Must be invoked once on the main thread during server startup to cache UIKit constants. */
- (void)warmUpOnMainThread;

- (uint64_t)currentPhysFootprintBytes;
- (uint64_t)jetsamSoftLimitBytes;
- (BOOL)isUnderMemoryPressure;
- (NSUInteger)effectiveMaxPixelSizeForRequested:(NSUInteger)requestedMaxSize;
- (NSUInteger)effectiveMaxFpsForRequested:(NSUInteger)requestedFps;

- (void)recordControlLatencyMs:(double)latencyMs;
- (void)recordMjpegFramesSent:(NSUInteger)frames bytes:(NSUInteger)bytes dropped:(NSUInteger)dropped;
- (void)recordH264FrameEncodedBytes:(NSUInteger)bytes dropped:(NSUInteger)dropped isKeyframe:(BOOL)isKeyframe;
- (NSDictionary<NSString *, id> *)diagnosticsDictionary;

- (void)updateStreamConfigWithMaxSize:(nullable NSNumber *)maxSize
                                  fps:(nullable NSNumber *)fps
                              bitrate:(nullable NSNumber *)bitrate
                              quality:(nullable NSNumber *)quality
                        forceKeyframe:(BOOL)forceKeyframe;

#if TARGET_OS_IOS
- (UIInterfaceOrientation)currentInterfaceOrientationWithApp:(nullable XCUIApplication *)app;
- (NSString *)orientationNameForInterfaceOrientation:(UIInterfaceOrientation)orientation;
- (BOOL)setKeepAwakeEnabled:(BOOL)enabled error:(NSError **)error;
- (NSDictionary<NSString *, id> *)collectDeviceMetricsDictionary;
- (NSDictionary<NSString *, id> *)buildMetaDictionaryIncludingActiveApp:(BOOL)includeActiveApp;
- (NSDictionary<NSString *, id> *)buildMetaDictionaryWithActiveApp:(nullable XCUIApplication *)activeApp
                                                  includeActiveApp:(BOOL)includeActiveApp;
- (NSArray<NSString *> *)capabilitiesList;
#endif

@end

NS_ASSUME_NONNULL_END
