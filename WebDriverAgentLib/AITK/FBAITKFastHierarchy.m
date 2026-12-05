/**
 * Copyright (c) 2026-present, AITestKit Custom WDA.
 * All rights reserved.
 */

#import "FBAITKFastHierarchy.h"

#if TARGET_OS_IOS

#import <mach/mach_time.h>
#import <XCTest/XCTest.h>
@import UniformTypeIdentifiers;

#import "FBAITKFastImageProcessor.h"
#import "FBElementTypeTransformer.h"
#import "FBErrorBuilder.h"
#import "FBMacros.h"
#import "FBScreen.h"
#import "FBScreenshot.h"
#import "FBXCAXClientProxy.h"
#import "FBXCElementSnapshot.h"
#import "FBXCElementSnapshotWrapper.h"
#import "FBXCElementSnapshotWrapper+Helpers.h"
#import "XCAXClient_iOS+FBSnapshotReqParams.h"
#import "XCUIApplication+FBHelpers.h"
#import "XCUIElement+FBWebDriverAttributes.h"
#import "XCUIScreen.h"

@implementation FBAITKFastHierarchy

+ (nullable NSDictionary<NSString *, id> *)serializeSnapshot:(id<FBXCElementSnapshot>)snapshot
                                                       depth:(NSUInteger)depth
                                                    maxDepth:(NSUInteger)maxDepth
                                                 maxChildren:(NSUInteger)maxChildren
                                                 visibleOnly:(BOOL)visibleOnly
                                                  deadlineNs:(uint64_t)deadlineNs
                                                   truncated:(BOOL *)truncated
{
  if (depth > maxDepth) {
    if (truncated) {
      *truncated = YES;
    }
    return nil;
  }
  if (deadlineNs > 0 && clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) >= deadlineNs) {
    if (truncated) {
      *truncated = YES;
    }
    return nil;
  }

  FBXCElementSnapshotWrapper *wrapped = [FBXCElementSnapshotWrapper ensureWrapped:snapshot];
  if (nil == wrapped) {
    return nil;
  }

  BOOL isVisible = [wrapped isWDVisible];
  if (visibleOnly && depth > 0 && !isVisible) {
    return nil;
  }

  NSString *typeStr = [FBElementTypeTransformer shortStringWithElementType:snapshot.elementType] ?: @"Other";
  NSMutableDictionary<NSString *, id> *node = [NSMutableDictionary dictionaryWithCapacity:11];
  node[@"type"] = typeStr;
  node[@"rawIdentifier"] = FBValueOrNull([snapshot.identifier isEqual:@""] ? nil : snapshot.identifier);
  node[@"name"] = FBValueOrNull(wrapped.wdName);
  node[@"value"] = FBValueOrNull(wrapped.wdValue);
  node[@"label"] = FBValueOrNull(wrapped.wdLabel);
  node[@"rect"] = wrapped.wdRect ?: @{ @"x": @0, @"y": @0, @"width": @0, @"height": @0 };
  node[@"isEnabled"] = @([wrapped isWDEnabled]);
  node[@"isVisible"] = @(isVisible);
  node[@"visible"] = @(isVisible);
  node[@"isAccessible"] = @([wrapped isWDAccessible]);

  NSArray *rawChildren = snapshot.children;
  if (nil != rawChildren && rawChildren.count > 0 && depth < maxDepth) {
    NSMutableArray<NSDictionary<NSString *, id> *> *childrenOut = [NSMutableArray arrayWithCapacity:MIN(rawChildren.count, maxChildren)];
    NSUInteger emitted = 0;
    for (id<FBXCElementSnapshot> childSnapshot in rawChildren) {
      if (emitted >= maxChildren) {
        if (truncated) {
          *truncated = YES;
        }
        break;
      }
      @autoreleasepool {
        NSDictionary<NSString *, id> *childDict = [self serializeSnapshot:childSnapshot
                                                                    depth:(depth + 1)
                                                                 maxDepth:maxDepth
                                                              maxChildren:maxChildren
                                                              visibleOnly:visibleOnly
                                                               deadlineNs:deadlineNs
                                                                truncated:truncated];
        if (nil != childDict) {
          [childrenOut addObject:childDict];
          emitted++;
        }
      }
      if (NULL != truncated && *truncated && deadlineNs > 0 && clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) >= deadlineNs) {
        break;
      }
    }
    if (childrenOut.count > 0) {
      node[@"children"] = childrenOut;
    }
  }
  return node;
}

+ (nullable NSDictionary<NSString *, id> *)captureHierarchyForApplication:(nullable XCUIApplication *)app
                                                               maxDepth:(NSUInteger)maxDepth
                                                            maxChildren:(NSUInteger)maxChildren
                                                            visibleOnly:(BOOL)visibleOnly
                                                             deadlineMs:(NSUInteger)deadlineMs
                                                           outTruncated:(nullable BOOL *)outTruncated
                                                                  error:(NSError **)error
{
  XCUIApplication *targetApp = app ?: XCUIApplication.fb_activeApplication;
  if (nil == targetApp) {
    if (error) {
      *error = [[[FBErrorBuilder builder] withDescription:@"No active application available for hierarchy capture"] build];
    }
    return nil;
  }

  NSUInteger boundedDepth = maxDepth > 0 ? MIN(maxDepth, (NSUInteger)128) : 50;
  NSUInteger boundedChildren = maxChildren > 0 ? MIN(maxChildren, (NSUInteger)5000) : 500;
  uint64_t deadlineNs = deadlineMs > 0
    ? clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) + ((uint64_t)MIN(deadlineMs, (NSUInteger)60000) * NSEC_PER_MSEC)
    : 0;

  id axElem = [targetApp valueForKey:@"accessibilityElement"];
  if (nil == axElem) {
    if (error) {
      *error = [[[FBErrorBuilder builder] withDescription:@"Target application has no accessibilityElement"] build];
    }
    return nil;
  }

  NSDictionary<NSString *, id> *reqParams = @{
    FBSnapshotMaxDepthKey: @(boundedDepth),
    FBSnapshotMaxChildrenKey: @(boundedChildren),
  };
  id<FBXCElementSnapshot> rootSnapshot = [[FBXCAXClientProxy sharedClient] snapshotForElement:axElem
                                                                                   attributes:nil
                                                                                   parameters:reqParams
                                                                                        error:error];
  if (nil == rootSnapshot) {
    return nil;
  }

  BOOL truncated = NO;
  NSDictionary<NSString *, id> *tree = [self serializeSnapshot:rootSnapshot
                                                         depth:0
                                                      maxDepth:boundedDepth
                                                   maxChildren:boundedChildren
                                                   visibleOnly:visibleOnly
                                                    deadlineNs:deadlineNs
                                                     truncated:&truncated];
  if (NULL != outTruncated) {
    *outTruncated = truncated;
  }
  return tree;
}

+ (nullable NSData *)captureScreenshotWithFormat:(NSString *)format
                                         maxSize:(NSUInteger)maxSize
                                         quality:(double)quality
                                     orientation:(NSInteger)orientation
                                    outPixelSize:(nullable CGSize *)outPixelSize
                                           error:(NSError **)error
{
  BOOL wantsJpeg = [format.lowercaseString isEqualToString:@"jpg"] || [format.lowercaseString isEqualToString:@"jpeg"];
  XCUIScreen *screen = [FBScreen currentScreenWithError:error] ?: XCUIScreen.mainScreen;
  double clampedQuality = MAX(0.05, MIN(1.0, quality > 0.0 ? quality : (wantsJpeg ? 0.85 : 1.0)));

  NSData *rawData = [FBScreenshot takeInOriginalResolutionWithScreenID:screen.displayID
                                                    compressionQuality:wantsJpeg ? clampedQuality : 1.0
                                                                   uti:wantsJpeg ? UTTypeJPEG : UTTypePNG
                                                               timeout:8.0
                                                                 error:error];
  if (nil == rawData || 0 == rawData.length) {
    return nil;
  }

  if (!wantsJpeg && 0 == maxSize && 0 == orientation) {
    if (NULL != outPixelSize) {
      (void)[FBAITKFastImageProcessor processedImageDataFromData:rawData
                                                         maxSize:0
                                                  fixOrientation:YES
                                             desiredOrientation:0
                                                         asJPEG:NO
                                                        quality:1.0
                                                   outPixelSize:outPixelSize];
    }
    return rawData;
  }

  CGSize pixelSize = CGSizeZero;
  NSData *processed = [FBAITKFastImageProcessor processedImageDataFromData:rawData
                                                                   maxSize:maxSize
                                                            fixOrientation:YES
                                                       desiredOrientation:orientation
                                                                   asJPEG:wantsJpeg
                                                                  quality:clampedQuality
                                                             outPixelSize:&pixelSize];
  if (NULL != outPixelSize) {
    *outPixelSize = pixelSize;
  }
  return processed ?: rawData;
}

@end

#endif
