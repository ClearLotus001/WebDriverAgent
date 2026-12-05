/**
 * Copyright (c) 2026-present, AITestKit Custom WDA.
 * All rights reserved.
 */

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#if TARGET_OS_IOS
#import <UIKit/UIKit.h>
#endif

NS_ASSUME_NONNULL_BEGIN

#if TARGET_OS_IOS

@interface FBAITKFastTouchEngine : NSObject

@property (class, nonatomic, readonly) FBAITKFastTouchEngine *sharedEngine;
@property (atomic, assign, readonly) BOOL persistentTouchSupported;

/**
 Executes either W3C-like `actions` (pointer chains using raw screen points, zero AX lookups)
 or high-level shorthand `op` payloads (`tap`, `doubleTap`, `longPress`, `swipe`, `pressButton`,
 `typeText`, `homescreen`, `lock`, `unlock`).
 */
- (BOOL)executePayload:(NSDictionary<NSString *, id> *)payload
            outDetails:(NSDictionary<NSString *, id> * _Nullable * _Nullable)outDetails
                 error:(NSError **)error;

/**
 Executes a single streaming touch frame (`down`, `move`, `up`, `cancel`) for `pointerId`
 using persistent event synthesis state when supported by the iOS XCTest runtime.
 */
- (BOOL)executeStreamingTouchForClientID:(NSUInteger)clientID
                               pointerId:(NSInteger)pointerId
                                  action:(NSString *)action
                                   point:(CGPoint)point
                             orientation:(UIInterfaceOrientation)orientation
                               displayID:(long long)displayID
                          outPersistent:(BOOL *)outPersistent
                                   error:(NSError **)error;

/** Releases any active persistent touches owned by a disconnected TCP streaming client. */
- (void)releaseAllTouchesForClientID:(NSUInteger)clientID;

@end

#endif

NS_ASSUME_NONNULL_END
