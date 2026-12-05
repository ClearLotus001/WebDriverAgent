/**
 * Copyright (c) 2026-present, AITestKit Custom WDA.
 * All rights reserved.
 */

#import <TargetConditionals.h>
#if TARGET_OS_IOS

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@class XCUIApplication;

NS_ASSUME_NONNULL_BEGIN

/**
 * Zero global-state-mutation, deadline-bounded hierarchy & binary screenshot helpers.
 */
@interface FBAITKFastHierarchy : NSObject

+ (nullable NSDictionary<NSString *, id> *)captureHierarchyForApplication:(nullable XCUIApplication *)app
                                                               maxDepth:(NSUInteger)maxDepth
                                                            maxChildren:(NSUInteger)maxChildren
                                                            visibleOnly:(BOOL)visibleOnly
                                                             deadlineMs:(NSUInteger)deadlineMs
                                                           outTruncated:(nullable BOOL *)outTruncated
                                                                  error:(NSError **)error;

+ (nullable NSData *)captureScreenshotWithFormat:(NSString *)format
                                         maxSize:(NSUInteger)maxSize
                                         quality:(double)quality
                                     orientation:(NSInteger)orientation
                                    outPixelSize:(nullable CGSize *)outPixelSize
                                           error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END

#endif
